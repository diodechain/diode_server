#ifdef __linux__
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#endif

extern "C" {
#include <erl_nif.h>
#include "sha.h"
}

#include "merkletree.hpp"
#include "rlp.hpp"
#include <algorithm>
#include <cstring>
#include <cstdio>
#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <memory>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

static constexpr size_t kNifTimesliceInterval = 512;

static void nif_loop_progress(ErlNifEnv *env, size_t i)
{
    if (env && i > 0 && (i % kNifTimesliceInterval) == 0) {
        (void)enif_consume_timeslice(env, 1);
    }
}

static void print(const char *msg);
static ErlNifResourceType *merkletree_type = NULL;
static ErlNifResourceType *accountmap_type = NULL;
static ErlNifMutex *stats_mutex = NULL;
static uint256_t empty_code_hash;
static uint256_t empty_storage_root;
static ERL_NIF_TERM make_atom(ErlNifEnv *env, const char *atom_name);
static ERL_NIF_TERM make_binary(ErlNifEnv *env, uint8_t *data, size_t size);
static volatile int shared_states = 0;
static volatile int resources = 0;

// Pre-interned atoms initialized once in on_load (valid across all envs/threads).
static ERL_NIF_TERM atom_nil;
static ERL_NIF_TERM atom_false;
static ERL_NIF_TERM atom_struct;
static ERL_NIF_TERM atom_chain_account;
static ERL_NIF_TERM atom_map_merkle_tree;
static ERL_NIF_TERM atom_nonce;
static ERL_NIF_TERM atom_balance;
static ERL_NIF_TERM atom_storage_root;
static ERL_NIF_TERM atom_code;
static ERL_NIF_TERM atom_map_backed;
static ERL_NIF_TERM atom_root_hash;
static ERL_NIF_TERM atom_code_hash;
static ERL_NIF_TERM atom_state;

#ifdef DEBUG
#define STAT(cmd) { enif_mutex_lock(stats_mutex); cmd; enif_mutex_unlock(stats_mutex); }
static void print(const char *msg) {
    static int ops = 0;
    
    if (ops++ % 10000 == 0) {
        fprintf(stderr, "%s [shared_states=%d] [resources=%d]\n", msg, shared_states, resources); fflush(stderr);
    }
}
#else
#define STAT(cmd) {}
static void print(const char */*msg*/) {}
#endif

class SharedState {
public:
    ErlNifMutex *mtx;
    int has_clone;
    Tree tree;
    SharedState() : tree() {
        mtx = enif_mutex_create((char*)"merkletree_mutex");
        has_clone = 0;
        enif_mutex_lock(stats_mutex);
        shared_states++;
        enif_mutex_unlock(stats_mutex);
        print("CREATE");
    }

    SharedState(SharedState &other) : tree(other.tree) {
        mtx = enif_mutex_create((char*)"merkletree_mutex");
        has_clone = 0;
        enif_mutex_lock(stats_mutex);
        shared_states++;
        enif_mutex_unlock(stats_mutex);
        print("CLONE");
    }

    ~SharedState() {
        enif_mutex_lock(stats_mutex);
        shared_states--;
        enif_mutex_unlock(stats_mutex);
        print("DESTROY");
        enif_mutex_destroy(mtx);
    }
};

struct  merkletree {
    SharedState *shared_state;
};

static merkletree *empty_storage_tree = nullptr;

static merkletree *alloc_merkletree_resource();
static bool term_is_nil(ErlNifEnv *env, ERL_NIF_TERM term);
static bool term_is_atom_named(ErlNifEnv *env, ERL_NIF_TERM term, const char *name);
static ERL_NIF_TERM make_tree_roots_blob(ErlNifEnv *env, Tree &tree);
static merkletree *storage_from_kv_list(ErlNifEnv *env, ERL_NIF_TERM list);

class Lock {
    ErlNifMutex *mtx;
public:
    Lock(merkletree *mt) : mtx(mt->shared_state->mtx) {
        enif_mutex_lock(mtx);
    }

    void swap_to(ErlNifMutex *new_mtx) {
        unlock();
        mtx = new_mtx;
        if (mtx) {
            enif_mutex_lock(mtx);
        }
    }

    void unlock() {
        if (mtx) {
            enif_mutex_unlock(mtx);
            mtx = 0;
        }
    }

    ~Lock() {
        unlock();
    }
};

struct MapIteratorGuard {
    ErlNifEnv *env;
    ErlNifMapIterator iter;
    bool active = false;

    explicit MapIteratorGuard(ErlNifEnv *e) : env(e) {}

    bool create(ERL_NIF_TERM map, ErlNifMapIteratorEntry pos) {
        active = enif_map_iterator_create(env, map, &iter, pos) != 0;
        return active;
    }

    void destroy() {
        if (active) {
            enif_map_iterator_destroy(env, &iter);
            active = false;
        }
    }

    ~MapIteratorGuard() {
        destroy();
    }
};

template <typename T>
struct ResourceGuard {
    T *ptr = nullptr;

    explicit ResourceGuard(T *p = nullptr) : ptr(p) {}

    T *get() const { return ptr; }

    T *release() {
        T *out = ptr;
        ptr = nullptr;
        return out;
    }

    void reset(T *p = nullptr) {
        if (ptr) {
            enif_release_resource(ptr);
        }
        ptr = p;
    }

    ~ResourceGuard() {
        reset();
    }
};

/* Lock one or two SharedState mutexes in a fixed address order. */
class SharedStateLock {
    SharedState *first;
    SharedState *second;
    bool dual;

public:
    SharedStateLock(SharedState *s1, SharedState *s2) {
        if (s1 == s2) {
            first = s1;
            second = nullptr;
            dual = false;
            enif_mutex_lock(first->mtx);
        } else if (s1 < s2) {
            first = s1;
            second = s2;
            dual = true;
            enif_mutex_lock(s1->mtx);
            enif_mutex_lock(s2->mtx);
        } else {
            first = s2;
            second = s1;
            dual = true;
            enif_mutex_lock(s2->mtx);
            enif_mutex_lock(s1->mtx);
        }
    }

    void unlock() {
        if (!first) {
            return;
        }
        if (dual) {
            enif_mutex_unlock(second->mtx);
        }
        enif_mutex_unlock(first->mtx);
        first = nullptr;
        second = nullptr;
        dual = false;
    }

    ~SharedStateLock() {
        unlock();
    }
};

static void keep_storage_in_map(merkletree *mt);
static void release_storage_from_map(merkletree *mt);
static merkletree *clone_merkletree_locked(merkletree *mt);

struct uint160_t {
    uint8_t value[20];

    uint160_t() : value{0} {}

    uint160_t(const uint8_t *data) {
        memcpy(value, data, sizeof(value));
    }

    bool operator==(const uint160_t &other) const {
        return memcmp(value, other.value, sizeof(value)) == 0;
    }

    bool operator<(const uint160_t &other) const {
        return memcmp(value, other.value, sizeof(value)) < 0;
    }
};

namespace std {
template<>
struct hash<uint160_t> {
    std::size_t operator()(const uint160_t &k) const {
        uint64_t a, b;
        uint32_t c;
        memcpy(&a, k.value, 8);
        memcpy(&b, k.value + 8, 8);
        memcpy(&c, k.value + 16, 4);
        uint64_t h = a ^ (b * 0x9e3779b97f4a7c15ULL) ^
            (static_cast<uint64_t>(c) * 0xbf58476d1ce4e5b9ULL);
        h ^= h >> 30;
        h *= 0xbf58476d1ce4e5b9ULL;
        h ^= h >> 27;
        return static_cast<std::size_t>(sizeof(std::size_t) < 8 ? (h ^ (h >> 32)) : h);
    }
};
}

struct StorageSlot {
    uint256_t key;
    uint256_t value;
};

struct CompactStorage {
    // Kept sorted ascending by key, deduplicated (last-write-wins), with zero values dropped.
    std::vector<StorageSlot> slots;
    // Cached storage root; filled on uncompact seed or first hash. Writes materialize
    // into a live trie and drop this shared_ptr (parent clones keep a valid cache).
    // Guarded by root_mtx so concurrent readers on shared immutable BaseAccounts never race.
    mutable std::mutex root_mtx;
    mutable uint256_t root_hash;
    mutable bool has_root = false;
    mutable uint8_t roots_blob[32 + 32 * 16] = {0};
    mutable bool has_roots_blob = false;
    // Lazily built on first proof request against a frozen compact account so
    // repeated EdgeV2 getaccountvalues proofs avoid O(K * M) full trie rebuilds.
    mutable std::shared_ptr<Tree> cached_tree;

    CompactStorage() = default;

    CompactStorage(const CompactStorage &other) : slots(other.slots) {
        std::lock_guard<std::mutex> lock(other.root_mtx);
        root_hash = other.root_hash;
        has_root = other.has_root;
        memcpy(roots_blob, other.roots_blob, sizeof(roots_blob));
        has_roots_blob = other.has_roots_blob;
        cached_tree = other.cached_tree;
    }

    CompactStorage &operator=(const CompactStorage &other) {
        if (this != &other) {
            std::scoped_lock lock(root_mtx, other.root_mtx);
            slots = other.slots;
            root_hash = other.root_hash;
            has_root = other.has_root;
            memcpy(roots_blob, other.roots_blob, sizeof(roots_blob));
            has_roots_blob = other.has_roots_blob;
            cached_tree = other.cached_tree;
        }
        return *this;
    }
};

struct AccountEntry {
    uint64_t nonce;
    uint256_t balance;
    merkletree *storage;
    // Phase D: shared across forks until materialize / replace; no deep slot copy on clone.
    std::shared_ptr<CompactStorage> compact_storage;
    bin_t code;

    AccountEntry()
        : nonce(0), balance(), storage(nullptr), compact_storage(nullptr), code() {}

    AccountEntry(const AccountEntry &other)
        : nonce(other.nonce), balance(other.balance), storage(other.storage),
          compact_storage(other.compact_storage), code(other.code)
    {
    }

    AccountEntry(AccountEntry &&other) noexcept
        : nonce(other.nonce), balance(other.balance), storage(other.storage),
          compact_storage(std::move(other.compact_storage)), code(std::move(other.code))
    {
        other.storage = nullptr;
    }

    AccountEntry &operator=(const AccountEntry &other)
    {
        if (this != &other) {
            nonce = other.nonce;
            balance = other.balance;
            storage = other.storage;
            code = other.code;
            compact_storage = other.compact_storage;
        }
        return *this;
    }

    AccountEntry &operator=(AccountEntry &&other) noexcept
    {
        if (this != &other) {
            nonce = other.nonce;
            balance = other.balance;
            storage = other.storage;
            compact_storage = std::move(other.compact_storage);
            code = std::move(other.code);
            other.storage = nullptr;
        }
        return *this;
    }
};

// Phase D: deep-copy before in-place slot / has_root mutation when shared.
// Hot-path writes use materialize_storage + drop instead (read shared slots, then
// reset this entry's pointer so parents keep the shared CompactStorage).
static void __attribute__((unused)) ensure_unique_compact(AccountEntry &entry)
{
    if (!entry.compact_storage) {
        return;
    }
    if (entry.compact_storage.use_count() > 1) {
        entry.compact_storage = std::make_shared<CompactStorage>(*entry.compact_storage);
    }
}

static void __attribute__((unused)) invalidate_compact_root(AccountEntry &entry)
{
    if (!entry.compact_storage) {
        return;
    }
    ensure_unique_compact(entry);
    std::lock_guard<std::mutex> lock(entry.compact_storage->root_mtx);
    entry.compact_storage->has_root = false;
    entry.compact_storage->has_roots_blob = false;
    entry.compact_storage->cached_tree.reset();
}

static void release_entry_storage(AccountEntry &entry);
static merkletree *materialize_storage(AccountEntry &entry);
static bool storage_root_hash_for_entry(ErlNifEnv *env, const AccountEntry &entry,
        uint256_t &out, size_t progress_base);
static ERL_NIF_TERM account_entry_to_term(ErlNifEnv *env, const AccountEntry &entry);

struct OverlayEntry {
    bool deleted = false;
    AccountEntry entry;
};

struct BaseAccounts {
    std::unordered_map<uint160_t, AccountEntry> map;

    ~BaseAccounts() {
        for (auto &kv : map) {
            release_entry_storage(kv.second);
        }
    }
};

class SharedAccountMap {
public:
    ErlNifMutex *mtx;
    bool frozen;
    merkletree *state_trie;
    // Immutable snapshot shared across clones (O(1) refcount bump on fork).
    std::shared_ptr<const BaseAccounts> base;
    // Per-map writable delta overlay (only touched/deleted accounts since fork).
    std::unordered_map<uint160_t, OverlayEntry> overlay;
    size_t logical_size;

    SharedAccountMap() : frozen(false), state_trie(nullptr), base(nullptr), logical_size(0) {
        mtx = enif_mutex_create((char*)"accountmap_mutex");
        // alloc_merkletree_resource starts at refcount 1 — that ref is map-owned.
        state_trie = alloc_merkletree_resource();
    }

    ~SharedAccountMap() {
        for (auto &kv : overlay) {
            if (!kv.second.deleted) {
                release_entry_storage(kv.second.entry);
            }
        }
        base.reset();
        if (state_trie != nullptr) {
            release_storage_from_map(state_trie);
            state_trie = nullptr;
        }
        enif_mutex_destroy(mtx);
    }
};

struct accountmap {
    SharedAccountMap *shared;
};

static const AccountEntry *find_account_ro(const SharedAccountMap *shared, const uint160_t &addr);
static AccountEntry &ensure_account_entry(SharedAccountMap *shared, const uint160_t &addr);
static bool delete_account_entry(SharedAccountMap *shared, const uint160_t &addr);
static void promote_overlay_to_base(SharedAccountMap *shared);

template <typename Fn>
static void for_each_account_ro(const SharedAccountMap *shared, Fn &&fn)
{
    for (const auto &kv : shared->overlay) {
        if (!kv.second.deleted) {
            fn(kv.first, kv.second.entry);
        }
    }
    if (shared->base) {
        for (const auto &kv : shared->base->map) {
            if (shared->overlay.find(kv.first) == shared->overlay.end()) {
                fn(kv.first, kv.second);
            }
        }
    }
}

class AccountMapLock {
    ErlNifMutex *mtx;
public:
    AccountMapLock(accountmap *am) : mtx(am->shared->mtx) {
        enif_mutex_lock(mtx);
    }

    void unlock() {
        if (mtx) {
            enif_mutex_unlock(mtx);
            mtx = 0;
        }
    }

    ~AccountMapLock() {
        unlock();
    }
};

class DualAccountMapLock {
    ErlNifMutex *first_mtx;
    ErlNifMutex *second_mtx;
    bool dual;

public:
    DualAccountMapLock(SharedAccountMap *s1, SharedAccountMap *s2)
        : first_mtx(nullptr), second_mtx(nullptr), dual(false) {
        if (s1 == s2) {
            first_mtx = s1->mtx;
            enif_mutex_lock(first_mtx);
        } else if (s1 < s2) {
            dual = true;
            first_mtx = s1->mtx;
            second_mtx = s2->mtx;
            enif_mutex_lock(s1->mtx);
            enif_mutex_lock(s2->mtx);
        } else {
            dual = true;
            first_mtx = s2->mtx;
            second_mtx = s1->mtx;
            enif_mutex_lock(s2->mtx);
            enif_mutex_lock(s1->mtx);
        }
    }

    ~DualAccountMapLock() {
        if (!first_mtx) {
            return;
        }
        if (dual) {
            enif_mutex_unlock(second_mtx);
        }
        enif_mutex_unlock(first_mtx);
    }
};

static void keep_storage_in_map(merkletree *mt)
{
    if (mt != nullptr) {
        enif_keep_resource(mt);
    }
}

static void release_storage_from_map(merkletree *mt)
{
    if (mt != nullptr) {
        enif_release_resource(mt);
    }
}

static void release_entry_storage(AccountEntry &entry)
{
    if (entry.storage != nullptr && entry.storage != empty_storage_tree) {
        release_storage_from_map(entry.storage);
    }
    entry.storage = nullptr;
    entry.compact_storage.reset();
}

// Allocates a new merkletree resource sharing mt's SharedState (has_clone += 1).
// Returns a resource with refcount 1 for C-side ownership (keep/release as needed).
static merkletree *clone_merkletree_locked(merkletree *mt)
{
    Lock lock(mt);
    merkletree *clone = (merkletree*)enif_alloc_resource(merkletree_type, sizeof(merkletree));
    STAT(resources++);
    clone->shared_state = mt->shared_state;
    clone->shared_state->has_clone += 1;
    return clone;
}

// New SharedAccountMap with cloned state_trie + distinct storage wrappers that share
// SharedState until first write. Caller owns the returned pointer.
static SharedAccountMap *fork_shared_accountmap(ErlNifEnv *env, SharedAccountMap *src)
{
    SharedAccountMap *new_shared = new SharedAccountMap();
    new_shared->base = src->base;
    new_shared->overlay = src->overlay;
    new_shared->logical_size = src->logical_size;
    release_storage_from_map(new_shared->state_trie);
    {
        merkletree *st = clone_merkletree_locked(src->state_trie);
        new_shared->state_trie = st;
        keep_storage_in_map(st);
        enif_release_resource(st);
    }

    // Only clone live storage wrappers for entries in the small delta overlay;
    // base entries stay immutable and are cloned lazily when written.
    std::unordered_map<merkletree*, merkletree*> storage_clones;
    size_t i = 0;
    for (auto &kv : new_shared->overlay) {
        i++;
        if (kv.second.deleted || kv.second.entry.compact_storage) {
            nif_loop_progress(env, i);
            continue;
        }
        merkletree *orig = kv.second.entry.storage;
        if (orig == nullptr) {
            continue;
        }
        auto it = storage_clones.find(orig);
        if (it == storage_clones.end()) {
            merkletree *storage_clone = clone_merkletree_locked(orig);
            it = storage_clones.insert({orig, storage_clone}).first;
        }
        enif_keep_resource(it->second);
        kv.second.entry.storage = it->second;
        nif_loop_progress(env, i);
    }
    for (auto &kv : storage_clones) {
        enif_release_resource(kv.second);
    }
    return new_shared;
}

static bool get_address(ErlNifEnv *env, ERL_NIF_TERM term, uint160_t &out)
{
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, term, &bin) || bin.size != 20) {
        return false;
    }
    out = uint160_t(bin.data);
    return true;
}

static bool decode_ext_uint256(const uint8_t *data, size_t size, uint256_t &out)
{
    static constexpr uint8_t kExtTermVersion = 131;
    static constexpr uint8_t kExtSmallInteger = 'a';
    static constexpr uint8_t kExtInteger = 'b';
    static constexpr uint8_t kExtSmallBig = 'n';
    static constexpr uint8_t kExtLargeBig = 'o';

    memset(out.value, 0, sizeof(out.value));
    if (size < 2) {
        return false;
    }
    const uint8_t *p = data;
    if (*p++ != kExtTermVersion) {
        return false;
    }
    if (p >= data + size) {
        return false;
    }
    uint8_t tag = *p++;
    switch (tag) {
    case kExtSmallInteger: {
        if (p >= data + size) {
            return false;
        }
        out.value[31] = *p;
        return true;
    }
    case kExtInteger: {
        if (p + 4 > data + size) {
            return false;
        }
        int32_t val = static_cast<int32_t>(
            (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16) |
            (static_cast<uint32_t>(p[2]) << 8) | static_cast<uint32_t>(p[3]));
        if (val < 0) {
            return false;
        }
        for (int i = 0; i < 4; i++) {
            out.value[31 - i] = (uint8_t)((val >> (8 * i)) & 0xFF);
        }
        return true;
    }
    case kExtSmallBig: {
        if (p + 2 > data + size) {
            return false;
        }
        uint8_t n = *p++;
        uint8_t sign = *p++;
        if (sign != 0 || n > 32) {
            return false;
        }
        if (p + n > data + size) {
            return false;
        }
        for (uint8_t i = 0; i < n; i++) {
            out.value[31 - i] = p[i];
        }
        return true;
    }
    case kExtLargeBig: {
        if (p + 5 > data + size) {
            return false;
        }
        uint32_t n = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
            ((uint32_t)p[2] << 8) | (uint32_t)p[3];
        p += 4;
        uint8_t sign = *p++;
        if (sign != 0 || n > 32) {
            return false;
        }
        if (p + n > data + size) {
            return false;
        }
        for (uint32_t i = 0; i < n; i++) {
            out.value[31 - i] = p[i];
        }
        return true;
    }
    default:
        return false;
    }
}

static bool get_balance_uint256(ErlNifEnv *env, ERL_NIF_TERM term, uint256_t &out)
{
    memset(out.value, 0, sizeof(out.value));
    ErlNifUInt64 u64;
    if (enif_get_uint64(env, term, &u64)) {
        for (int i = 0; i < 8; i++) {
            out.value[31 - i] = (uint8_t)((u64 >> (8 * i)) & 0xFF);
        }
        return true;
    }
    ErlNifSInt64 s64;
    if (enif_get_int64(env, term, &s64) && s64 >= 0) {
        uint64_t val = (uint64_t)s64;
        for (int i = 0; i < 8; i++) {
            out.value[31 - i] = (uint8_t)((val >> (8 * i)) & 0xFF);
        }
        return true;
    }
    ErlNifBinary bin;
    if (enif_inspect_binary(env, term, &bin) && bin.size > 0 && bin.size <= 32) {
        memcpy(out.value + (32 - bin.size), bin.data, bin.size);
        return true;
    }
    ErlNifBinary ext;
    if (!enif_term_to_binary(env, term, &ext)) {
        return false;
    }
    return decode_ext_uint256(ext.data, ext.size, out);
}

static ERL_NIF_TERM balance_to_term(ErlNifEnv *env, const uint256_t &balance)
{
    int start = 0;
    while (start < 32 && balance.value[start] == 0) {
        start++;
    }
    if (start == 32) {
        return enif_make_uint(env, 0);
    }
    size_t len = (size_t)(32 - start);
    if (len <= 8) {
        uint64_t val = 0;
        for (size_t i = 0; i < len; i++) {
            val = (val << 8) | balance.value[start + i];
        }
        return enif_make_uint64(env, val);
    }
    unsigned char *blob;
    ERL_NIF_TERM term;
    blob = enif_make_new_binary(env, len, &term);
    if (!blob) {
        return make_atom(env, "error");
    }
    memcpy(blob, balance.value + start, len);
    return term;
}

static bool get_code(ErlNifEnv *env, ERL_NIF_TERM term, bin_t &out)
{
    out.clear();
    if (enif_is_atom(env, term)) {
        char atom[16];
        if (enif_get_atom(env, term, atom, sizeof(atom), ERL_NIF_LATIN1) &&
            strcmp(atom, "nil") == 0) {
            return true;
        }
        return false;
    }
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, term, &bin)) {
        return false;
    }
    out.insert(out.end(), bin.data, bin.data + bin.size);
    return true;
}

static ERL_NIF_TERM code_to_term(ErlNifEnv *env, const bin_t &code)
{
    if (code.empty()) {
        unsigned char *blob;
        ERL_NIF_TERM term;
        blob = enif_make_new_binary(env, 0, &term);
        if (!blob) {
            return make_atom(env, "error");
        }
        return term;
    }
    return make_binary(env, (uint8_t*)code.data(), code.size());
}

static bool make_writeable_accountmap(accountmap *am)
{
    return !am->shared->frozen;
}

static void destroy_shared_accountmap(accountmap *am, AccountMapLock &lock)
{
    lock.unlock();
    delete am->shared;
    am->shared = NULL;
}

/* Release map-owned merkletree resource SharedState (destructor path). */
static void release_merkletree_shared(merkletree *mt)
{
    SharedState *state = mt->shared_state;
    if (state == nullptr) {
        return;
    }

    SharedState *to_delete = nullptr;
    enif_mutex_lock(state->mtx);
    if (state->has_clone == 0) {
        to_delete = state;
        mt->shared_state = nullptr;
    } else {
        state->has_clone -= 1;
        mt->shared_state = nullptr;
    }
    enif_mutex_unlock(state->mtx);

    if (to_delete != nullptr) {
        delete to_delete;
    }
}


static ERL_NIF_TERM
make_atom(ErlNifEnv *env, const char *atom_name)
{
    ERL_NIF_TERM atom;
    if(enif_make_existing_atom(env, atom_name, &atom, ERL_NIF_LATIN1)) return atom;
    return enif_make_atom(env, atom_name);
}

static ERL_NIF_TERM
make_binary(ErlNifEnv *env, uint8_t *data, size_t size)
{
    ERL_NIF_TERM term;
    unsigned char *blob = enif_make_new_binary(env, size, &term);
    if (!blob) {
        return make_atom(env, "error");
    }
    memcpy(blob, data, size);
    return term;
}

/* In-place COW: when SharedState is shared (has_clone > 0), detach this resource onto a
 * privately-owned SharedState copy. Caller must hold mt->shared_state->mtx. */
static void make_writeable_locked(merkletree *mt, Lock &lock)
{
    SharedState *state = mt->shared_state;
    if (state->has_clone > 0) {
        SharedState *copy = new SharedState(*state);
        state->has_clone -= 1;
        mt->shared_state = copy;
        lock.swap_to(copy->mtx);
        print("CREATING (UNCLONING)");
    }
}

static bool decode_storage_slot(const ErlNifBinary &key_binary,
        const ErlNifBinary &value_binary, StorageSlot &out)
{
    if (key_binary.size != 32 || value_binary.size != 32) {
        return false;
    }
    memcpy(out.key.value, key_binary.data, 32);
    memcpy(out.value.value, value_binary.data, 32);
    return true;
}

static bool insert_binary_pair(Tree &tree, const ErlNifBinary &key_binary,
        const ErlNifBinary &value_binary, bin_t &key_scratch)
{
    if (value_binary.size != 32) {
        return false;
    }
    uint256_t value;
    memcpy(value.value, value_binary.data, 32);
    key_scratch.assign(key_binary.data, key_binary.data + key_binary.size);
    tree.insert_item(key_scratch, value);
    return true;
}

namespace {

struct RangeEntry {
    bin_t key;
    uint256_t value;
};

static bool uint256_increment(uint8_t key[32])
{
    for (int i = 31; i >= 0; i--) {
        if (key[i] != 0xFF) {
            key[i]++;
            return true;
        }
        key[i] = 0;
    }
    return false;
}

static size_t get_range_entries(Tree &tree, const bin_t &base_key, size_t count, RangeEntry *out)
{
    if (count == 0 || base_key.size() != 32) {
        return 0;
    }

    uint8_t key_bytes[32];
    memcpy(key_bytes, base_key.data(), 32);

    size_t written = 0;
    for (size_t i = 0; i < count; i++) {
        bin_t key(key_bytes, key_bytes + 32);
        pair_t lookup(std::move(key));
        pair_t *pair = tree.get_item(lookup);

        out[written].key = lookup.key;
        out[written].value = pair == nullptr ? uint256_t() : pair->value;
        written++;

        if (i + 1 < count && !uint256_increment(key_bytes)) {
            break;
        }
    }

    return written;
}

} // namespace

static ERL_NIF_TERM
make_proof(ErlNifEnv *env, proof_t& proof)
{
    switch (proof.type) {
        case 0:
            return enif_make_tuple2(env, make_proof(env, *proof.left), make_proof(env, *proof.right));
        case 1:
            return make_binary(env, proof.hash.data(), 32);
        case 2:
        {
            ERL_NIF_TERM ret;
            if (!enif_binary_to_term(env, proof.term.data(), proof.term.size(), &ret,
                    ERL_NIF_BIN2TERM_SAFE)) {
                return make_atom(env, "error");
            }
            return ret;
        }
        default:
            return make_atom(env, "error");
    }
}

static ERL_NIF_TERM
merkletree_nif_stats(ErlNifEnv *env, int argc, const ERL_NIF_TERM /*argv*/[])
{
    if (argc != 0) {
        return enif_make_badarg(env);
    }

    int shared = 0;
    int res = 0;

    enif_mutex_lock(stats_mutex);
    shared = shared_states;
    res = resources;
    enif_mutex_unlock(stats_mutex);

    /* locked/orphan counters retired with bare-tree lock NIFs; keep tuple shape. */
    ERL_NIF_TERM locked_term = enif_make_int(env, 0);
    ERL_NIF_TERM orphans_term = enif_make_int(env, 0);
    ERL_NIF_TERM shared_term = enif_make_int(env, shared);
    ERL_NIF_TERM resources_term = enif_make_int(env, res);
    return enif_make_tuple4(env, locked_term, orphans_term, shared_term, resources_term);
}

static ERL_NIF_TERM
merkletree_malloc_trim(ErlNifEnv *env, int argc, const ERL_NIF_TERM /*argv*/[])
{
    if (argc != 0) {
        return enif_make_badarg(env);
    }
#ifdef __GLIBC__
    return enif_make_int(env, malloc_trim(0));
#else
    return enif_make_int(env, 0);
#endif
}

static ERL_NIF_TERM
merkletree_count_zeros(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    ErlNifBinary bin;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_inspect_binary(env, argv[0], &bin)) return enif_make_badarg(env);

    uint64_t count = 0;
    for (size_t i = 0; i < bin.size; i++) {
        if (bin.data[i] == 0) count++;
        nif_loop_progress(env, i + 1);
    }
    return enif_make_uint64(env, count);
}

static ERL_NIF_TERM
account_map_new(ErlNifEnv *env, int argc, const ERL_NIF_TERM[] /*argv[]*/)
{
    if (argc != 0) return enif_make_badarg(env);
    accountmap *am = (accountmap*)enif_alloc_resource(accountmap_type, sizeof(accountmap));
    am->shared = new SharedAccountMap();
    ERL_NIF_TERM res = enif_make_resource(env, am);
    enif_release_resource(am);
    return res;
}

static ERL_NIF_TERM
account_map_clone(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    AccountMapLock lock(am);

    // Eagerly fork so the clone is writable while a frozen parent stays immutable.
    // Distinct merkletree wrappers share SharedState until first write.
    SharedAccountMap *new_shared = fork_shared_accountmap(env, am->shared);

    accountmap *clone = (accountmap*)enif_alloc_resource(accountmap_type, sizeof(accountmap));
    clone->shared = new_shared;
    ERL_NIF_TERM res = enif_make_resource(env, clone);
    enif_release_resource(clone);
    return res;
}

static ERL_NIF_TERM
account_map_lock(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;

    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    {
        AccountMapLock lock(am);
        // Move overlay into immutable base on first lock (O(1) pointer move) so
        // subsequent clones share all accounts with zero hash-node or wrapper copies.
        promote_overlay_to_base(am->shared);
        am->shared->frozen = true;
    }

    return argv[0];
}

static ERL_NIF_TERM account_entry_to_term(ErlNifEnv *env, const AccountEntry &entry)
{
    uint256_t storage_root;
    // Prefer hash without materializing compact slots into a live trie.
    if (!storage_root_hash_for_entry(env, entry, storage_root, 0)) {
        return enif_make_badarg(env);
    }
    ERL_NIF_TERM nonce = enif_make_uint64(env, entry.nonce);
    ERL_NIF_TERM balance = balance_to_term(env, entry.balance);
    ERL_NIF_TERM storage_hash = make_binary(env, storage_root.data(), 32);
    ERL_NIF_TERM code = code_to_term(env, entry.code);
    return enif_make_tuple4(env, nonce, balance, storage_hash, code);
}

struct AccountHashCtx {
    std::vector<uint8_t> nonce_rlp;
    std::vector<uint8_t> balance_rlp;
    std::vector<uint8_t> root_rlp;
    std::vector<uint8_t> code_rlp;
    std::vector<uint8_t> list_rlp;
    std::vector<uint8_t> list_payload;

    bool compute(const AccountEntry &entry, const uint256_t *storage_root_override,
            const uint256_t *code_hash_override, uint256_t &out)
    {
        uint256_t storage_root;
        if (storage_root_override != nullptr) {
            storage_root = *storage_root_override;
        } else if (entry.storage != nullptr) {
            Lock lock(entry.storage);
            storage_root = entry.storage->shared_state->tree.root_hash();
        } else if (!storage_root_hash_for_entry(nullptr, entry, storage_root, 0)) {
            return false;
        }

        uint256_t code_hash;
        if (code_hash_override != nullptr) {
            code_hash = *code_hash_override;
        } else if (entry.code.empty()) {
            code_hash = empty_code_hash;
        } else {
            sha(entry.code.data(), entry.code.size(), code_hash.data());
        }

        nonce_rlp.clear();
        balance_rlp.clear();
        root_rlp.clear();
        code_rlp.clear();
        list_rlp.clear();

        rlp_encode_uint64(entry.nonce, nonce_rlp);
        rlp_encode_uint256(entry.balance.value, balance_rlp);
        rlp_encode_bytes(storage_root.data(), 32, root_rlp);
        rlp_encode_bytes(code_hash.data(), 32, code_rlp);

        rlp_encode_list(nonce_rlp, balance_rlp, root_rlp, code_rlp, list_payload, list_rlp);
        sha(list_rlp.data(), list_rlp.size(), out.data());
        return true;
    }
};

static void insert_state_trie_hash(SharedAccountMap *shared, const uint160_t &addr, const uint256_t &hash)
{
    bin_t key(addr.value, addr.value + 20);
    merkletree *mt = shared->state_trie;
    Lock lock(mt);
    make_writeable_locked(mt, lock);
    uint256_t hash_value = hash;
    mt->shared_state->tree.insert_item(key, hash_value);
}

static void update_state_trie_for_entry(SharedAccountMap *shared, const uint160_t &addr,
        AccountEntry &entry, AccountHashCtx &ctx)
{
    uint256_t storage_root;
    const uint256_t *root_override = nullptr;
    if (entry.storage == nullptr) {
        if (entry.compact_storage) {
            if (!storage_root_hash_for_entry(nullptr, entry, storage_root, 0)) {
                return;
            }
            root_override = &storage_root;
        } else {
            root_override = &empty_storage_root;
        }
    }
    uint256_t account_hash;
    if (!ctx.compute(entry, root_override, nullptr, account_hash)) {
        return;
    }
    insert_state_trie_hash(shared, addr, account_hash);
}

static void remove_state_trie_entry(SharedAccountMap *shared, const uint160_t &addr)
{
    uint256_t zero;
    insert_state_trie_hash(shared, addr, zero);
}

static void
fill_tree_roots_blob(Tree &tree, uint8_t buf[32 + 32 * 16], uint256_t *root_out = nullptr)
{
    // root_hashes updates the tree once; root_hash then reuses clean hashes.
    uint256_t *hashes = tree.root_hashes();
    uint256_t root = tree.root_hash();
    if (root_out != nullptr) {
        *root_out = root;
    }
    memcpy(buf, root.data(), 32);
    memcpy(buf + 32, hashes, 32 * 16);
}

static ERL_NIF_TERM
make_tree_roots_blob(ErlNifEnv *env, Tree &tree)
{
    uint8_t buf[32 + 32 * 16];
    fill_tree_roots_blob(tree, buf);
    return make_binary(env, buf, sizeof(buf));
}

static merkletree *
storage_from_kv_list(ErlNifEnv *env, ERL_NIF_TERM list)
{
    ResourceGuard<merkletree> mt_guard(alloc_merkletree_resource());
    merkletree *mt = mt_guard.get();
    bin_t key_scratch;
    size_t i = 0;
    ERL_NIF_TERM head, tail = list;
    bool ok = true;

    {
        Lock lock(mt);
        while (ok && enif_get_list_cell(env, tail, &head, &tail)) {
            i++;
            const ERL_NIF_TERM *elems;
            int arity;
            if (!enif_get_tuple(env, head, &arity, &elems) || arity != 2) {
                ok = false;
                break;
            }

            ErlNifBinary key_bin, value_bin;
            if (!enif_inspect_binary(env, elems[0], &key_bin) ||
                !enif_inspect_binary(env, elems[1], &value_bin) || value_bin.size != 32 ||
                !insert_binary_pair(mt->shared_state->tree, key_bin, value_bin, key_scratch)) {
                ok = false;
                break;
            }
            nif_loop_progress(env, i);
        }
    }

    if (!ok) {
        return nullptr;
    }
    return mt_guard.release();
}

static ERL_NIF_TERM
account_map_state_roots(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    Lock tree_lock(am->shared->state_trie);
    return make_tree_roots_blob(env, am->shared->state_trie->shared_state->tree);
}

static ERL_NIF_TERM
account_map_get(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;

    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    const AccountEntry *entry = find_account_ro(am->shared, addr);
    if (entry == nullptr) {
        return make_atom(env, "undefined");
    }

    return account_entry_to_term(env, *entry);
}

static ERL_NIF_TERM
account_map_put(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;
    ErlNifUInt64 nonce;
    uint256_t balance;
    bin_t code;

    if (argc != 6) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);
    if (!enif_get_uint64(env, argv[2], &nonce)) return enif_make_badarg(env);
    if (!get_balance_uint256(env, argv[3], balance)) return enif_make_badarg(env);
    if (!get_code(env, argv[5], code)) return enif_make_badarg(env);

    bool keep_meta = false;
    bool allocated = false;
    merkletree *storage = nullptr;
    ERL_NIF_TERM storage_term = argv[4];

    if (term_is_atom_named(env, storage_term, "keep")) {
        keep_meta = true;
    } else if (term_is_nil(env, storage_term) ||
               (enif_is_list(env, storage_term) && enif_is_empty_list(env, storage_term))) {
        storage = nullptr;
    } else if (enif_is_list(env, storage_term)) {
        storage = storage_from_kv_list(env, storage_term);
        if (storage == nullptr) return enif_make_badarg(env);
        allocated = true;
    } else {
        return enif_make_badarg(env);
    }

    AccountMapLock lock(am);
    if (!make_writeable_accountmap(am)) {
        if (allocated) enif_release_resource(storage);
        return enif_make_badarg(env);
    }

    if (keep_meta) {
        AccountEntry &entry = ensure_account_entry(am->shared, addr);
        entry.nonce = (uint64_t)nonce;
        entry.balance = balance;
        entry.code = code;

        AccountHashCtx hash_ctx;
        update_state_trie_for_entry(am->shared, addr, entry, hash_ctx);
        return argv[0];
    }

    // keep_meta == false: insert/update overlay directly without allocating/cloning
    // a throwaway storage trie just to discard it.
    bool in_base = am->shared->base &&
        (am->shared->base->map.find(addr) != am->shared->base->map.end());
    auto ov = am->shared->overlay.find(addr);
    AccountEntry *target = nullptr;
    if (ov != am->shared->overlay.end()) {
        if (ov->second.deleted) {
            ov->second.deleted = false;
            ov->second.entry = AccountEntry();
            am->shared->logical_size++;
        } else {
            release_entry_storage(ov->second.entry);
        }
        target = &ov->second.entry;
    } else {
        OverlayEntry oe;
        oe.deleted = false;
        auto inserted = am->shared->overlay.emplace(addr, std::move(oe)).first;
        if (!in_base) {
            am->shared->logical_size++;
        }
        target = &inserted->second.entry;
    }
    keep_storage_in_map(storage);
    if (allocated) enif_release_resource(storage);
    target->nonce = (uint64_t)nonce;
    target->balance = balance;
    target->storage = storage;
    target->compact_storage.reset();
    target->code = code;

    AccountHashCtx hash_ctx;
    update_state_trie_for_entry(am->shared, addr, *target, hash_ctx);
    return argv[0];
}

static ERL_NIF_TERM
account_map_delete(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;

    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    if (!make_writeable_accountmap(am)) return enif_make_badarg(env);

    if (delete_account_entry(am->shared, addr)) {
        remove_state_trie_entry(am->shared, addr);
    }
    return argv[0];
}

static ERL_NIF_TERM
account_map_root_hash(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    Lock tree_lock(am->shared->state_trie);
    uint256_t root = am->shared->state_trie->shared_state->tree.root_hash();
    return make_binary(env, root.data(), 32);
}

static ERL_NIF_TERM
account_map_size(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    return enif_make_uint(env, (unsigned)am->shared->logical_size);
}

static ERL_NIF_TERM
account_map_to_list(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    ERL_NIF_TERM list = enif_make_list(env, 0);
    size_t i = 0;
    for_each_account_ro(am->shared, [&](const uint160_t &addr_key, const AccountEntry &entry) {
        i++;
        ERL_NIF_TERM addr = make_binary(env, (uint8_t*)addr_key.value, 20);
        ERL_NIF_TERM account = account_entry_to_term(env, entry);
        ERL_NIF_TERM exc;
        if (enif_has_pending_exception(env, &exc)) {
            return;
        }
        ERL_NIF_TERM pair = enif_make_tuple2(env, addr, account);
        list = enif_make_list_cell(env, pair, list);
        nif_loop_progress(env, i);
    });
    return list;
}

static merkletree *alloc_merkletree_resource()
{
    merkletree *mt = (merkletree*)enif_alloc_resource(merkletree_type, sizeof(merkletree));
    STAT(resources++);
    mt->shared_state = new SharedState();
    return mt;
}

static merkletree *materialize_storage(AccountEntry &entry)
{
    if (entry.storage != nullptr) {
        return entry.storage;
    }
    if (!entry.compact_storage || entry.compact_storage->slots.empty()) {
        // Fresh empty tree — never share empty_storage_tree as a writable map entry
        // (in-place COW would mutate the singleton for every account).
        // alloc refcount 1 is owned by the map entry (same as ensure_account_entry).
        merkletree *mt = alloc_merkletree_resource();
        entry.storage = mt;
        entry.compact_storage.reset();
        return entry.storage;
    }
    ResourceGuard<merkletree> mt_guard(alloc_merkletree_resource());
    merkletree *mt = mt_guard.get();
    {
        Lock lock(mt);
        bin_t key_scratch;
        for (auto &slot : entry.compact_storage->slots) {
            key_scratch.assign(slot.key.value, slot.key.value + 32);
            mt->shared_state->tree.insert_item(key_scratch, slot.value);
        }
    }
    entry.storage = mt_guard.release();
    entry.compact_storage.reset();
    return entry.storage;
}

static bool storage_root_hash_for_entry(ErlNifEnv *env, const AccountEntry &entry,
        uint256_t &out, size_t progress_base)
{
    if (entry.storage != nullptr) {
        Lock lock(entry.storage);
        out = entry.storage->shared_state->tree.root_hash();
        return true;
    }
    if (!entry.compact_storage || entry.compact_storage->slots.empty()) {
        out = empty_storage_root;
        if (entry.compact_storage) {
            std::lock_guard<std::mutex> root_lock(entry.compact_storage->root_mtx);
            entry.compact_storage->root_hash = out;
            entry.compact_storage->has_root = true;
        }
        return true;
    }
    {
        std::lock_guard<std::mutex> root_lock(entry.compact_storage->root_mtx);
        if (entry.compact_storage->has_root) {
            out = entry.compact_storage->root_hash;
            return true;
        }
    }
    Tree temp;
    bin_t key_scratch;
    size_t i = 0;
    for (auto &slot : entry.compact_storage->slots) {
        i++;
        key_scratch.assign(slot.key.value, slot.key.value + 32);
        temp.insert_item(key_scratch, slot.value);
        nif_loop_progress(env, progress_base + i);
    }
    out = temp.root_hash();
    {
        std::lock_guard<std::mutex> root_lock(entry.compact_storage->root_mtx);
        entry.compact_storage->root_hash = out;
        entry.compact_storage->has_root = true;
    }
    return true;
}

struct DiffAccountSide {
    bool present;
    uint64_t nonce;
    uint256_t balance;
    bin_t code;
    merkletree *storage;
    std::shared_ptr<CompactStorage> compact_storage;

    DiffAccountSide()
        : present(false), nonce(0), balance(), storage(nullptr), compact_storage(nullptr) {}
};

static void release_snapshot_side(DiffAccountSide &side)
{
    if (side.present && side.storage != nullptr) {
        enif_release_resource(side.storage);
        side.storage = nullptr;
    }
    side.compact_storage.reset();
    side.present = false;
}

static void snapshot_side(const AccountEntry &src, DiffAccountSide &out)
{
    out.present = true;
    out.nonce = src.nonce;
    out.balance = src.balance;
    out.code = src.code;
    out.storage = src.storage;
    out.compact_storage = src.compact_storage;
    if (src.storage != nullptr) {
        enif_keep_resource(src.storage);
    }
}

static bool entries_equal(ErlNifEnv *env, const AccountEntry &a, const AccountEntry &b, size_t progress_base)
{
    if (a.nonce != b.nonce || a.balance != b.balance || a.code != b.code) {
        return false;
    }
    if (a.storage == nullptr && !a.compact_storage && b.storage == nullptr && !b.compact_storage) {
        return true;
    }
    if (a.storage != nullptr && b.storage != nullptr &&
        a.storage->shared_state == b.storage->shared_state) {
        return true;
    }
    if (a.storage != nullptr && a.storage == b.storage) {
        return true;
    }
    if (a.compact_storage && a.compact_storage == b.compact_storage) {
        return true;
    }
    uint256_t root_a, root_b;
    storage_root_hash_for_entry(env, a, root_a, progress_base);
    storage_root_hash_for_entry(env, b, root_b, progress_base + 1);
    return root_a == root_b;
}

struct DiffItem {
    uint160_t addr;
    DiffAccountSide a;
    DiffAccountSide b;
};

static ERL_NIF_TERM diff_side_fields_to_term(ErlNifEnv *env, DiffAccountSide &side)
{
    if (!side.present) {
        return make_atom(env, "nil");
    }
    ERL_NIF_TERM nonce = enif_make_uint64(env, side.nonce);
    ERL_NIF_TERM balance = balance_to_term(env, side.balance);
    ERL_NIF_TERM code = code_to_term(env, side.code);
    return enif_make_tuple3(env, nonce, balance, code);
}

static merkletree *storage_for_diff_side(DiffAccountSide &side, merkletree **temp_out)
{
    *temp_out = nullptr;
    if (!side.present) {
        return empty_storage_tree;
    }
    if (side.storage != nullptr) {
        return side.storage;
    }
    if (!side.compact_storage || side.compact_storage->slots.empty()) {
        return empty_storage_tree;
    }
    ResourceGuard<merkletree> mt_guard(alloc_merkletree_resource());
    merkletree *mt = mt_guard.get();
    {
        Lock lock(mt);
        bin_t key_scratch;
        for (auto &slot : side.compact_storage->slots) {
            key_scratch.assign(slot.key.value, slot.key.value + 32);
            mt->shared_state->tree.insert_item(key_scratch, slot.value);
        }
    }
    *temp_out = mt_guard.release();
    return mt;
}

static ERL_NIF_TERM build_storage_diff_list(ErlNifEnv *env, DiffAccountSide &side_a,
        DiffAccountSide &side_b, size_t progress_base)
{
    merkletree *temp_a = nullptr;
    merkletree *temp_b = nullptr;
    merkletree *mt_a = storage_for_diff_side(side_a, &temp_a);
    ResourceGuard<merkletree> guard_a(temp_a);
    merkletree *mt_b = storage_for_diff_side(side_b, &temp_b);
    ResourceGuard<merkletree> guard_b(temp_b);

    if (mt_a == mt_b) {
        return enif_make_list(env, 0);
    }

    SharedState *s1 = mt_a->shared_state;
    SharedState *s2 = mt_b->shared_state;
    if (s1 == s2) {
        return enif_make_list(env, 0);
    }

    SharedStateLock state_lock(s1, s2);

    ERL_NIF_TERM list = enif_make_list(env, 0);
    size_t i = 0;
    s1->tree.diff_visit(s2->tree, [&](const pair_t *pair1, const pair_t *pair2) {
        i++;
        const pair_t *key_pair = pair1 ? pair1 : pair2;
        ERL_NIF_TERM key_term =
            make_binary(env, const_cast<uint8_t *>(key_pair->key.data()), key_pair->key.size());
        ERL_NIF_TERM value1_term = pair1 == nullptr ? make_atom(env, "nil") :
            make_binary(env, const_cast<uint8_t *>(pair1->value.value), 32);
        ERL_NIF_TERM value2_term = pair2 == nullptr ? make_atom(env, "nil") :
            make_binary(env, const_cast<uint8_t *>(pair2->value.value), 32);
        ERL_NIF_TERM values = enif_make_tuple2(env, value1_term, value2_term);
        ERL_NIF_TERM item = enif_make_tuple2(env, key_term, values);
        list = enif_make_list_cell(env, item, list);
        nif_loop_progress(env, progress_base + i);
    });

    return list;
}

static ERL_NIF_TERM root_term_for_diff_side(ErlNifEnv *env, DiffAccountSide &side,
        size_t progress_base)
{
    if (!side.present) {
        return make_atom(env, "nil");
    }
    AccountEntry tmp;
    tmp.storage = side.storage;
    tmp.compact_storage = side.compact_storage;
    uint256_t root;
    if (!storage_root_hash_for_entry(env, tmp, root, progress_base)) {
        return make_atom(env, "nil");
    }
    return make_binary(env, root.data(), 32);
}

static ERL_NIF_TERM
account_map_difference_full(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am_a;
    accountmap *am_b;

    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am_a)) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[1], accountmap_type, (void **)&am_b)) return enif_make_badarg(env);

    if (am_a->shared == am_b->shared) {
        return enif_make_list(env, 0);
    }

    struct DiffSnapshotGuard {
        std::vector<DiffItem> &items;
        explicit DiffSnapshotGuard(std::vector<DiffItem> &d) : items(d) {}
        ~DiffSnapshotGuard() {
            for (auto &it : items) {
                release_snapshot_side(it.a);
                release_snapshot_side(it.b);
            }
        }
    };

    std::vector<DiffItem> diffs;
    DiffSnapshotGuard diffs_guard(diffs);

    {
        DualAccountMapLock map_lock(am_a->shared, am_b->shared);

        SharedState *trie_a = am_a->shared->state_trie->shared_state;
        SharedState *trie_b = am_b->shared->state_trie->shared_state;
        if (trie_a == trie_b) {
            return enif_make_list(env, 0);
        }

        std::vector<uint160_t> keys;
        {
            SharedStateLock trie_lock(trie_a, trie_b);
            trie_a->tree.diff_visit(trie_b->tree, [&](const pair_t *a, const pair_t *b) {
                const pair_t *p = a ? a : b;
                if (p->key.size() != 20) {
                    return;
                }
                keys.push_back(uint160_t(p->key.data()));
            });
        }
        std::sort(keys.begin(), keys.end());
        keys.erase(std::unique(keys.begin(), keys.end()), keys.end());

        size_t i = 0;
        for (auto &addr : keys) {
            i++;
            const AccountEntry *ent_a = find_account_ro(am_a->shared, addr);
            const AccountEntry *ent_b = find_account_ro(am_b->shared, addr);
            bool in_a = ent_a != nullptr;
            bool in_b = ent_b != nullptr;

            if (!in_a && !in_b) {
                nif_loop_progress(env, i);
                continue;
            }

            if (in_a && in_b && entries_equal(env, *ent_a, *ent_b, i)) {
                nif_loop_progress(env, i);
                continue;
            }

            diffs.emplace_back();
            DiffItem &item = diffs.back();
            item.addr = addr;
            if (in_a) {
                snapshot_side(*ent_a, item.a);
            }
            if (in_b) {
                snapshot_side(*ent_b, item.b);
            }
            nif_loop_progress(env, i);
        }
    }

    ERL_NIF_TERM list = enif_make_list(env, 0);
    size_t j = 0;
    for (auto &item : diffs) {
        j++;
        ERL_NIF_TERM addr_term = make_binary(env, (uint8_t *)item.addr.value, 20);
        ERL_NIF_TERM side_a = diff_side_fields_to_term(env, item.a);
        ERL_NIF_TERM side_b = diff_side_fields_to_term(env, item.b);
        ERL_NIF_TERM storage_diff = build_storage_diff_list(env, item.a, item.b, j * 1000);
        ERL_NIF_TERM root_a = root_term_for_diff_side(env, item.a, j * 1000 + 500);
        ERL_NIF_TERM root_b = root_term_for_diff_side(env, item.b, j * 1000 + 750);
        ERL_NIF_TERM sextuple =
            enif_make_tuple6(env, addr_term, side_a, side_b, storage_diff, root_a, root_b);
        list = enif_make_list_cell(env, sextuple, list);
        release_snapshot_side(item.a);
        release_snapshot_side(item.b);
        nif_loop_progress(env, j);
    }

    return list;
}


static bool term_is_atom_named(ErlNifEnv *env, ERL_NIF_TERM term, const char *name)
{
    if (!enif_is_atom(env, term)) {
        return false;
    }
    char atom[64];
    return enif_get_atom(env, term, atom, sizeof(atom), ERL_NIF_LATIN1) &&
        strcmp(atom, name) == 0;
}

static bool term_is_nil(ErlNifEnv *env, ERL_NIF_TERM term)
{
    return term_is_atom_named(env, term, "nil");
}

static bool balance_equals_term(ErlNifEnv *env, const uint256_t &actual, ERL_NIF_TERM term)
{
    uint256_t expected;
    if (!get_balance_uint256(env, term, expected)) {
        return false;
    }
    return expected == actual;
}

static bool code_equals_term(ErlNifEnv *env, const bin_t &actual, ERL_NIF_TERM term)
{
    bin_t expected;
    if (!get_code(env, term, expected)) {
        return false;
    }
    return expected == actual;
}

static bool get_storage_value_from_term(ErlNifEnv *env, ERL_NIF_TERM term, uint256_t &out)
{
    memset(out.value, 0, sizeof(out.value));
    if (term_is_nil(env, term)) {
        return true;
    }
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, term, &bin) || bin.size != 32) {
        return false;
    }
    memcpy(out.value, bin.data, 32);
    return true;
}

static bool storage_values_equal(ErlNifEnv *env, ERL_NIF_TERM expected_term, const uint256_t &actual)
{
    uint256_t expected;
    if (!get_storage_value_from_term(env, expected_term, expected)) {
        return false;
    }
    return expected == actual;
}

static uint256_t read_storage_slot(merkletree *mt, const bin_t &key)
{
    Lock lock(mt);
    bin_t lookup = key;
    pair_t *pair = mt->shared_state->tree.get_item(std::move(lookup));
    return pair == nullptr ? uint256_t() : pair->value;
}

static ERL_NIF_TERM make_apply_error(ErlNifEnv *env, const char *reason)
{
    return enif_make_tuple2(env, make_atom(env, "error"), make_atom(env, reason));
}

static const AccountEntry *find_account_ro(const SharedAccountMap *shared, const uint160_t &addr)
{
    auto ov = shared->overlay.find(addr);
    if (ov != shared->overlay.end()) {
        return ov->second.deleted ? nullptr : &ov->second.entry;
    }
    if (shared->base) {
        auto bi = shared->base->map.find(addr);
        if (bi != shared->base->map.end()) {
            return &bi->second;
        }
    }
    return nullptr;
}

static AccountEntry &ensure_account_entry(SharedAccountMap *shared, const uint160_t &addr)
{
    auto ov = shared->overlay.find(addr);
    if (ov != shared->overlay.end()) {
        if (ov->second.deleted) {
            ov->second.deleted = false;
            ov->second.entry = AccountEntry();
            // Leave storage nullptr (lazy empty trie — zero SharedState/mutex/Tree alloc).
            shared->logical_size++;
        }
        return ov->second.entry;
    }

    if (shared->base) {
        auto bi = shared->base->map.find(addr);
        if (bi != shared->base->map.end()) {
            OverlayEntry oe;
            oe.deleted = false;
            oe.entry = bi->second;
            if (oe.entry.storage != nullptr && !oe.entry.compact_storage) {
                // Fork live wrapper so parent/sibling base stays untouched on write.
                merkletree *cloned = clone_merkletree_locked(oe.entry.storage);
                enif_keep_resource(cloned);
                enif_release_resource(cloned);
                oe.entry.storage = cloned;
            }
            auto inserted = shared->overlay.emplace(addr, std::move(oe)).first;
            return inserted->second.entry;
        }
    }

    OverlayEntry oe;
    oe.deleted = false;
    // Leave storage nullptr (lazy empty trie — zero SharedState/mutex/Tree alloc).
    auto inserted = shared->overlay.emplace(addr, std::move(oe)).first;
    shared->logical_size++;
    return inserted->second.entry;
}

static bool delete_account_entry(SharedAccountMap *shared, const uint160_t &addr)
{
    bool in_base = shared->base && (shared->base->map.find(addr) != shared->base->map.end());
    auto ov = shared->overlay.find(addr);
    if (ov != shared->overlay.end()) {
        if (ov->second.deleted) {
            return false;
        }
        release_entry_storage(ov->second.entry);
        shared->logical_size--;
        if (in_base) {
            ov->second.deleted = true;
        } else {
            shared->overlay.erase(ov);
        }
        return true;
    }
    if (in_base) {
        OverlayEntry oe;
        oe.deleted = true;
        shared->overlay.emplace(addr, std::move(oe));
        shared->logical_size--;
        return true;
    }
    return false;
}

static constexpr size_t kOverlayCompactMin = 256;
static constexpr size_t kOverlayCompactMax = 1024;

static void promote_overlay_to_base(SharedAccountMap *shared)
{
    if (shared->overlay.empty()) {
        return;
    }
    if (!shared->base) {
        auto new_base = std::make_shared<BaseAccounts>();
        new_base->map.reserve(shared->overlay.size());
        for (auto &kv : shared->overlay) {
            if (!kv.second.deleted) {
                new_base->map.emplace(kv.first, std::move(kv.second.entry));
            }
        }
        shared->overlay.clear();
        shared->logical_size = new_base->map.size();
        shared->base = std::move(new_base);
        return;
    }

    size_t ov_size = shared->overlay.size();
    size_t base_size = shared->base->map.size();
    bool should_compact =
        ov_size >= kOverlayCompactMax ||
        (ov_size >= kOverlayCompactMin && ov_size * 4 >= base_size);
    if (!should_compact) {
        return;
    }

    auto new_base = std::make_shared<BaseAccounts>();
    new_base->map.reserve(shared->logical_size);
    for (const auto &kv : shared->base->map) {
        if (shared->overlay.find(kv.first) != shared->overlay.end()) {
            continue;
        }
        AccountEntry copied = kv.second;
        if (copied.storage != nullptr && copied.storage != empty_storage_tree) {
            // Both old_base and new_base are immutable; share wrapper with its own ref.
            keep_storage_in_map(copied.storage);
        }
        new_base->map.emplace(kv.first, std::move(copied));
    }
    for (auto &kv : shared->overlay) {
        if (!kv.second.deleted) {
            new_base->map.emplace(kv.first, std::move(kv.second.entry));
        }
    }
    shared->overlay.clear();
    shared->logical_size = new_base->map.size();
    shared->base = std::move(new_base);
}

static bool apply_field_delta(ErlNifEnv *env, AccountEntry &entry, const char *field,
        ERL_NIF_TERM delta_term)
{
    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, delta_term, &arity, &elems) || arity != 2) {
        return false;
    }

    if (strcmp(field, "nonce") == 0) {
        ErlNifUInt64 expected, new_val;
        if (!enif_get_uint64(env, elems[0], &expected) ||
            !enif_get_uint64(env, elems[1], &new_val)) {
            return false;
        }
        if (entry.nonce != (uint64_t)expected) {
            return false;
        }
        entry.nonce = (uint64_t)new_val;
        return true;
    }

    if (strcmp(field, "balance") == 0) {
        if (!balance_equals_term(env, entry.balance, elems[0])) {
            return false;
        }
        if (!get_balance_uint256(env, elems[1], entry.balance)) {
            return false;
        }
        return true;
    }

    if (strcmp(field, "code") == 0) {
        if (!code_equals_term(env, entry.code, elems[0])) {
            return false;
        }
        if (!get_code(env, elems[1], entry.code)) {
            return false;
        }
        return true;
    }

    return true;
}

static bool apply_storage_delta(ErlNifEnv *env, AccountEntry &entry, ERL_NIF_TERM state_map)
{
    if (!enif_is_map(env, state_map)) {
        return false;
    }

    size_t map_sz = 0;
    if (!enif_get_map_size(env, state_map, &map_sz) || map_sz == 0) {
        return true;
    }

    MapIteratorGuard iter_guard(env);
    if (!iter_guard.create(state_map, ERL_NIF_MAP_ITERATOR_FIRST)) {
        return false;
    }

    merkletree *mt = materialize_storage(entry);
    Lock tree_lock(mt);
    bool made_writable = false;

    ERL_NIF_TERM slot_key, slot_delta;
    while (enif_map_iterator_get_pair(env, &iter_guard.iter, &slot_key, &slot_delta)) {
        ErlNifBinary key_bin;
        if (!enif_inspect_binary(env, slot_key, &key_bin)) {
            return false;
        }

        const ERL_NIF_TERM *delta_elems;
        int delta_arity;
        if (!enif_get_tuple(env, slot_delta, &delta_arity, &delta_elems) || delta_arity != 2) {
            return false;
        }

        bin_t key(key_bin.data, key_bin.data + key_bin.size);
        pair_t lookup(std::move(key));
        pair_t *pair = mt->shared_state->tree.get_item(lookup);
        uint256_t current = pair == nullptr ? uint256_t() : pair->value;
        if (!storage_values_equal(env, delta_elems[0], current)) {
            return false;
        }

        uint256_t new_value;
        if (!get_storage_value_from_term(env, delta_elems[1], new_value)) {
            return false;
        }

        if (!made_writable) {
            make_writeable_locked(mt, tree_lock);
            made_writable = true;
        }
        lookup.value = new_value;
        mt->shared_state->tree.insert_item(lookup);

        enif_map_iterator_next(env, &iter_guard.iter);
    }

    entry.compact_storage.reset();
    return true;
}

static ERL_NIF_TERM
account_map_apply_difference(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!enif_is_list(env, argv[1])) return enif_make_badarg(env);

    AccountMapLock lock(am);
    if (!make_writeable_accountmap(am)) return enif_make_badarg(env);

    AccountHashCtx hash_ctx;
    size_t i = 0;
    ERL_NIF_TERM head, tail = argv[1];

    while (enif_get_list_cell(env, tail, &head, &tail)) {
        i++;
        const ERL_NIF_TERM *elems;
        int arity;
        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 2) {
            return enif_make_badarg(env);
        }

        uint160_t addr;
        if (!get_address(env, elems[0], addr)) {
            return enif_make_badarg(env);
        }
        if (!enif_is_map(env, elems[1])) {
            return enif_make_badarg(env);
        }

        AccountEntry &entry = ensure_account_entry(am->shared, addr);
        ERL_NIF_TERM report = elems[1];

        ERL_NIF_TERM state_term;
        if (enif_get_map_value(env, report, atom_state, &state_term)) {
            if (!apply_storage_delta(env, entry, state_term)) {
                return make_apply_error(env, "mismatch");
            }
        }

        ERL_NIF_TERM delta_term;
        if (enif_get_map_value(env, report, atom_nonce, &delta_term)) {
            if (!apply_field_delta(env, entry, "nonce", delta_term)) {
                return make_apply_error(env, "mismatch");
            }
        }
        if (enif_get_map_value(env, report, atom_balance, &delta_term)) {
            if (!apply_field_delta(env, entry, "balance", delta_term)) {
                return make_apply_error(env, "mismatch");
            }
        }
        if (enif_get_map_value(env, report, atom_code, &delta_term)) {
            if (!apply_field_delta(env, entry, "code", delta_term)) {
                return make_apply_error(env, "mismatch");
            }
        }

        update_state_trie_for_entry(am->shared, addr, entry, hash_ctx);
        nif_loop_progress(env, i);
    }

    return argv[0];
}

static ERL_NIF_TERM
account_map_storage_put_map(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;

    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!enif_is_list(env, argv[1])) return enif_make_badarg(env);

    AccountMapLock lock(am);
    if (!make_writeable_accountmap(am)) return enif_make_badarg(env);

    AccountHashCtx hash_ctx;
    size_t i = 0;
    ERL_NIF_TERM head, tail = argv[1];

    while (enif_get_list_cell(env, tail, &head, &tail)) {
        i++;
        const ERL_NIF_TERM *elems;
        int arity;
        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 2) {
            return enif_make_badarg(env);
        }

        uint160_t addr;
        if (!get_address(env, elems[0], addr)) {
            return enif_make_badarg(env);
        }
        if (!enif_is_list(env, elems[1])) {
            return enif_make_badarg(env);
        }

        AccountEntry &entry = ensure_account_entry(am->shared, addr);
        ERL_NIF_TERM kv_head, kv_tail = elems[1];
        if (!enif_is_empty_list(env, kv_tail)) {
            merkletree *mt = nullptr;
            std::unique_ptr<Lock> tree_lock;
            size_t j = 0;
            while (enif_get_list_cell(env, kv_tail, &kv_head, &kv_tail)) {
                j++;
                const ERL_NIF_TERM *kv_elems;
                int kv_arity;
                if (!enif_get_tuple(env, kv_head, &kv_arity, &kv_elems) || kv_arity != 2) {
                    return enif_make_badarg(env);
                }

                ErlNifBinary key_bin, value_bin;
                if (!enif_inspect_binary(env, kv_elems[0], &key_bin) || key_bin.size != 32) {
                    return enif_make_badarg(env);
                }
                if (!enif_inspect_binary(env, kv_elems[1], &value_bin) || value_bin.size != 32) {
                    return enif_make_badarg(env);
                }

                if (mt == nullptr) {
                    mt = materialize_storage(entry);
                    tree_lock = std::make_unique<Lock>(mt);
                    make_writeable_locked(mt, *tree_lock);
                }

                bin_t key(key_bin.data, key_bin.data + key_bin.size);
                uint256_t value((const char *)value_bin.data);
                mt->shared_state->tree.insert_item(key, value);
                nif_loop_progress(env, j);
            }
            if (mt != nullptr) {
                entry.compact_storage.reset();
            }
        }

        update_state_trie_for_entry(am->shared, addr, entry, hash_ctx);
        nif_loop_progress(env, i);
    }

    return argv[0];
}

static void normalize_compact_slots(std::vector<StorageSlot> &slots)
{
    if (slots.empty()) {
        return;
    }
    // Stable sort keeps last-write-wins order for duplicate keys from legacy slot lists.
    std::stable_sort(slots.begin(), slots.end(), [](const StorageSlot &a, const StorageSlot &b) {
        return memcmp(a.key.value, b.key.value, 32) < 0;
    });
    size_t out = 0;
    for (size_t i = 0; i < slots.size(); i++) {
        // Keep only the last entry for each equal-key run.
        if (i + 1 < slots.size() && memcmp(slots[i].key.value, slots[i + 1].key.value, 32) == 0) {
            continue;
        }
        // Drop zero tombstones to match Tree::insert_path delete semantics.
        if (slots[i].value.is_null()) {
            continue;
        }
        if (out != i) {
            slots[out] = slots[i];
        }
        out++;
    }
    slots.resize(out);
}

static size_t lower_bound_compact_slot(const CompactStorage &cs, const uint8_t key[32])
{
    auto it = std::lower_bound(cs.slots.begin(), cs.slots.end(), key,
            [](const StorageSlot &slot, const uint8_t k[32]) {
                return memcmp(slot.key.value, k, 32) < 0;
            });
    return static_cast<size_t>(it - cs.slots.begin());
}

static bool lookup_compact_slot(const CompactStorage &cs, const uint8_t key[32], uint256_t &out)
{
    size_t idx = lower_bound_compact_slot(cs, key);
    if (idx < cs.slots.size() && memcmp(cs.slots[idx].key.value, key, 32) == 0) {
        out = cs.slots[idx].value;
        return true;
    }
    return false;
}

static const CompactStorage *compact_storage_for_read(SharedAccountMap *shared,
        const uint160_t &addr)
{
    const AccountEntry *ro = find_account_ro(shared, addr);
    if (ro == nullptr || ro->storage != nullptr) {
        return nullptr;
    }
    if (!ro->compact_storage || ro->compact_storage->slots.empty()) {
        return nullptr;
    }
    return ro->compact_storage.get();
}

static merkletree *storage_for_read(ErlNifEnv *env, SharedAccountMap *shared, const uint160_t &addr,
        Tree &temp_tree, bool &use_temp)
{
    use_temp = false;
    const AccountEntry *ro = find_account_ro(shared, addr);
    if (ro == nullptr) {
        return nullptr;
    }
    if (ro->storage != nullptr) {
        return ro->storage;
    }
    if (!ro->compact_storage || ro->compact_storage->slots.empty()) {
        return empty_storage_tree;
    }
    if (!shared->frozen) {
        AccountEntry &rw = ensure_account_entry(shared, addr);
        return materialize_storage(rw);
    }
    bin_t key_scratch;
    size_t i = 0;
    for (const auto &slot : ro->compact_storage->slots) {
        i++;
        key_scratch.assign(slot.key.value, slot.key.value + 32);
        uint256_t v = slot.value;
        temp_tree.insert_item(key_scratch, v);
        nif_loop_progress(env, i);
    }
    use_temp = true;
    return nullptr;
}
static ERL_NIF_TERM
account_map_storage_get_helper(ErlNifEnv *env, accountmap *am, const uint160_t &addr,
        const ErlNifBinary &key_binary)
{
    if (const CompactStorage *cs = compact_storage_for_read(am->shared, addr)) {
        uint256_t value;
        if (!lookup_compact_slot(*cs, key_binary.data, value) || value.is_null()) {
            return make_atom(env, "nil");
        }
        return make_binary(env, value.data(), 32);
    }

    Tree temp;
    bool use_temp = false;
    merkletree *mt = storage_for_read(env, am->shared, addr, temp, use_temp);
    if (mt == nullptr && !use_temp) {
        return make_atom(env, "nil");
    }

    bin_t key(key_binary.data, key_binary.data + key_binary.size);
    uint256_t value;
    if (use_temp) {
        pair_t *pair = temp.get_item(std::move(key));
        value = pair == nullptr ? uint256_t() : pair->value;
    } else {
        value = read_storage_slot(mt, key);
    }
    if (value.is_null()) {
        return make_atom(env, "nil");
    }
    return make_binary(env, value.data(), 32);
}

static ERL_NIF_TERM
account_map_storage_get_range_helper(ErlNifEnv *env, accountmap *am, const uint160_t &addr,
        const ErlNifBinary &key_binary, unsigned count)
{
    const AccountEntry *ro = find_account_ro(am->shared, addr);
    std::vector<RangeEntry> entries(count);
    size_t n = 0;

    if (ro == nullptr ||
        (ro->storage == nullptr &&
         (!ro->compact_storage || ro->compact_storage->slots.empty()))) {
        uint8_t key_bytes[32];
        memcpy(key_bytes, key_binary.data, 32);
        for (size_t i = 0; i < count; i++) {
            entries[n].key.assign(key_bytes, key_bytes + 32);
            entries[n].value = uint256_t();
            n++;
            if (i + 1 < count && !uint256_increment(key_bytes)) {
                break;
            }
        }
    } else if (ro->storage == nullptr) {
        uint8_t key_bytes[32];
        memcpy(key_bytes, key_binary.data, 32);
        const CompactStorage &cs = *ro->compact_storage;
        size_t idx = lower_bound_compact_slot(cs, key_bytes);
        for (size_t i = 0; i < count; i++) {
            entries[n].key.assign(key_bytes, key_bytes + 32);
            while (idx < cs.slots.size() && memcmp(cs.slots[idx].key.value, key_bytes, 32) < 0) {
                idx++;
            }
            if (idx < cs.slots.size() && memcmp(cs.slots[idx].key.value, key_bytes, 32) == 0) {
                entries[n].value = cs.slots[idx].value;
                idx++;
            } else {
                entries[n].value = uint256_t();
            }
            n++;
            nif_loop_progress(env, i + 1);
            if (i + 1 < count && !uint256_increment(key_bytes)) {
                break;
            }
        }
    } else {
        bin_t key(key_binary.data, key_binary.data + key_binary.size);
        Lock tree_lock(ro->storage);
        n = get_range_entries(ro->storage->shared_state->tree, key, count, entries.data());
    }

    ERL_NIF_TERM list = enif_make_list(env, 0);
    for (size_t i = n; i > 0; i--) {
        RangeEntry &entry = entries[i - 1];
        ERL_NIF_TERM key_term = make_binary(env, entry.key.data(), entry.key.size());
        ERL_NIF_TERM value_term = make_binary(env, entry.value.data(), 32);
        ERL_NIF_TERM pair = enif_make_tuple2(env, key_term, value_term);
        list = enif_make_list_cell(env, pair, list);
    }
    return list;
}

static ERL_NIF_TERM
account_map_storage_to_list_helper(ErlNifEnv *env, accountmap *am, const uint160_t &addr)
{
    if (const CompactStorage *cs = compact_storage_for_read(am->shared, addr)) {
        ERL_NIF_TERM list = enif_make_list(env, 0);
        size_t i = 0;
        for (const auto &slot : cs->slots) {
            i++;
            ERL_NIF_TERM key_term = make_binary(env, (uint8_t *)slot.key.value, 32);
            ERL_NIF_TERM value_term = make_binary(env, (uint8_t *)slot.value.value, 32);
            ERL_NIF_TERM tuple = enif_make_tuple2(env, key_term, value_term);
            list = enif_make_list_cell(env, tuple, list);
            nif_loop_progress(env, i);
        }
        return list;
    }

    Tree temp;
    bool use_temp = false;
    merkletree *mt = storage_for_read(env, am->shared, addr, temp, use_temp);
    if (mt == nullptr && !use_temp) {
        return enif_make_list(env, 0);
    }

    ERL_NIF_TERM list = enif_make_list(env, 0);
    size_t i = 0;
    auto visit = [&](pair_t &pair) {
        i++;
        ERL_NIF_TERM key_term = make_binary(env, pair.key.data(), pair.key.size());
        ERL_NIF_TERM value_term = make_binary(env, pair.value.data(), 32);
        ERL_NIF_TERM tuple = enif_make_tuple2(env, key_term, value_term);
        list = enif_make_list_cell(env, tuple, list);
        nif_loop_progress(env, i);
    };
    if (use_temp) {
        temp.each(visit);
    } else {
        Lock tree_lock(mt);
        mt->shared_state->tree.each(visit);
    }
    return list;
}

static ERL_NIF_TERM
account_map_storage_size_helper(ErlNifEnv *env, accountmap *am, const uint160_t &addr)
{
    if (const CompactStorage *cs = compact_storage_for_read(am->shared, addr)) {
        return enif_make_uint(env, (unsigned)cs->slots.size());
    }

    Tree temp;
    bool use_temp = false;
    merkletree *mt = storage_for_read(env, am->shared, addr, temp, use_temp);
    if (mt == nullptr && !use_temp) {
        return enif_make_uint(env, 0);
    }
    if (use_temp) {
        return enif_make_uint(env, (unsigned)temp.size());
    }
    Lock tree_lock(mt);
    return enif_make_uint(env, (unsigned)mt->shared_state->tree.size());
}

static ERL_NIF_TERM
account_map_storage(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;

    if (argc != 3) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);

    ERL_NIF_TERM spec = argv[2];
    AccountMapLock lock(am);

    if (term_is_atom_named(env, spec, "list")) {
        return account_map_storage_to_list_helper(env, am, addr);
    }
    if (term_is_atom_named(env, spec, "size")) {
        return account_map_storage_size_helper(env, am, addr);
    }

    const ERL_NIF_TERM *elems;
    int arity;
    if (!enif_get_tuple(env, spec, &arity, &elems)) {
        return enif_make_badarg(env);
    }

    if (arity == 2 && term_is_atom_named(env, elems[0], "get")) {
        ErlNifBinary key_binary;
        if (!enif_inspect_binary(env, elems[1], &key_binary) || key_binary.size != 32) {
            return enif_make_badarg(env);
        }
        return account_map_storage_get_helper(env, am, addr, key_binary);
    }

    if (arity == 3 && term_is_atom_named(env, elems[0], "range")) {
        ErlNifBinary key_binary;
        unsigned count;
        if (!enif_inspect_binary(env, elems[1], &key_binary) || key_binary.size != 32) {
            return enif_make_badarg(env);
        }
        if (!enif_get_uint(env, elems[2], &count)) return enif_make_badarg(env);
        if (count < 1 || count > 256) return enif_make_badarg(env);
        return account_map_storage_get_range_helper(env, am, addr, key_binary, count);
    }

    return enif_make_badarg(env);
}

static ERL_NIF_TERM
account_map_storage_roots(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;

    if (argc != 2) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);

    AccountMapLock lock(am);
    const AccountEntry *ro = find_account_ro(am->shared, addr);
    if (ro == nullptr) {
        Lock tree_lock(empty_storage_tree);
        return make_tree_roots_blob(env, empty_storage_tree->shared_state->tree);
    }

    const AccountEntry &entry = *ro;
    if (entry.storage != nullptr) {
        Lock tree_lock(entry.storage);
        return make_tree_roots_blob(env, entry.storage->shared_state->tree);
    }

    // Compact: never materialize solely to read roots; build a temp tree when needed.
    if (!entry.compact_storage || entry.compact_storage->slots.empty()) {
        if (entry.compact_storage) {
            uint256_t root;
            storage_root_hash_for_entry(env, entry, root, 0);
        }
        Lock tree_lock(empty_storage_tree);
        return make_tree_roots_blob(env, empty_storage_tree->shared_state->tree);
    }
    const CompactStorage &cs = *entry.compact_storage;
    uint8_t buf[32 + 32 * 16];
    {
        std::lock_guard<std::mutex> root_lock(cs.root_mtx);
        if (cs.has_roots_blob) {
            memcpy(buf, cs.roots_blob, sizeof(buf));
            return make_binary(env, buf, sizeof(buf));
        }
        if (cs.cached_tree) {
            uint256_t root;
            fill_tree_roots_blob(*cs.cached_tree, buf, &root);
            if (!cs.has_root) {
                cs.root_hash = root;
                cs.has_root = true;
            }
            memcpy(cs.roots_blob, buf, sizeof(buf));
            cs.has_roots_blob = true;
            return make_binary(env, buf, sizeof(buf));
        }
    }

    // Build outside root_mtx so concurrent readers do not block on hashing.
    Tree temp;
    bin_t key_scratch;
    size_t i = 0;
    for (const auto &slot : cs.slots) {
        i++;
        key_scratch.assign(slot.key.value, slot.key.value + 32);
        uint256_t v = slot.value;
        temp.insert_item(key_scratch, v);
        nif_loop_progress(env, i);
    }
    uint256_t root;
    fill_tree_roots_blob(temp, buf, &root);
    {
        std::lock_guard<std::mutex> root_lock(cs.root_mtx);
        if (!cs.has_root) {
            cs.root_hash = root;
            cs.has_root = true;
        }
        if (!cs.has_roots_blob) {
            memcpy(cs.roots_blob, buf, sizeof(buf));
            cs.has_roots_blob = true;
        }
    }
    return make_binary(env, buf, sizeof(buf));
}

static ERL_NIF_TERM
account_map_proof(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    uint160_t addr;

    if (argc != 2 && argc != 3) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) return enif_make_badarg(env);
    if (!get_address(env, argv[1], addr)) return enif_make_badarg(env);

    AccountMapLock lock(am);

    if (argc == 2) {
        bin_t key(addr.value, addr.value + 20);
        Lock tree_lock(am->shared->state_trie);
        proof_t proof = am->shared->state_trie->shared_state->tree.get_proofs(key);
        return make_proof(env, proof);
    }

    ErlNifBinary key_binary;
    if (!enif_inspect_binary(env, argv[2], &key_binary)) return enif_make_badarg(env);

    // Compact account (frozen or unlocked): build & cache a read-only Tree once so
    // repeated EdgeV2 getaccountvalues proofs avoid O(K * M) rebuilds AND never
    // materialize a SharedState on read-only ops. Writes drop compact_storage via
    // materialize_storage(rw).
    if (const CompactStorage *cs = compact_storage_for_read(am->shared, addr)) {
        std::shared_ptr<Tree> tree;
        {
            std::lock_guard<std::mutex> root_lock(cs->root_mtx);
            tree = cs->cached_tree;
        }
        if (!tree) {
            auto built = std::make_shared<Tree>();
            bin_t key_scratch;
            size_t i = 0;
            for (const auto &slot : cs->slots) {
                i++;
                key_scratch.assign(slot.key.value, slot.key.value + 32);
                uint256_t v = slot.value;
                built->insert_item(key_scratch, v);
                nif_loop_progress(env, i);
            }
            uint8_t buf[32 + 32 * 16];
            uint256_t root;
            fill_tree_roots_blob(*built, buf, &root);
            std::lock_guard<std::mutex> root_lock(cs->root_mtx);
            if (!cs->cached_tree) {
                cs->cached_tree = std::move(built);
            }
            if (!cs->has_root) {
                cs->root_hash = root;
                cs->has_root = true;
            }
            if (!cs->has_roots_blob) {
                memcpy(cs->roots_blob, buf, sizeof(buf));
                cs->has_roots_blob = true;
            }
            tree = cs->cached_tree;
        }
        bin_t key(key_binary.data, key_binary.data + key_binary.size);
        proof_t proof;
        {
            std::lock_guard<std::mutex> root_lock(cs->root_mtx);
            proof = tree->get_proofs(key);
        }
        return make_proof(env, proof);
    }

    Tree temp;
    bool use_temp = false;
    merkletree *mt = storage_for_read(env, am->shared, addr, temp, use_temp);
    if (mt == nullptr && !use_temp) {
        mt = empty_storage_tree;
    }

    bin_t key(key_binary.data, key_binary.data + key_binary.size);
    proof_t proof;
    if (use_temp) {
        proof = temp.get_proofs(key);
    } else {
        Lock tree_lock(mt);
        proof = mt->shared_state->tree.get_proofs(key);
    }
    return make_proof(env, proof);
}

struct UncompactLoopScratch {
    AccountHashCtx hash_ctx;
    bin_t code_buf;
};

struct ParsedCompactAccount {
    AccountEntry entry;
    bool has_compact_root_hash;
    uint256_t compact_root_hash;
    bool has_compact_code_hash;
    uint256_t compact_code_hash;
};

struct PendingStateItem {
    uint160_t addr;
    uint256_t hash;
};

static bool parse_compact_storage(ErlNifEnv *env, ERL_NIF_TERM storage_term,
        AccountEntry &entry)
{
    entry.storage = nullptr;
    entry.compact_storage.reset();

    if (enif_is_atom(env, storage_term)) {
        char atom[16];
        if (enif_get_atom(env, storage_term, atom, sizeof(atom), ERL_NIF_LATIN1) &&
            strcmp(atom, "nil") == 0) {
            return true;
        }
        return false;
    }

    entry.compact_storage = std::make_shared<CompactStorage>();

    const ERL_NIF_TERM *elems;
    int arity;
    if (enif_get_tuple(env, storage_term, &arity, &elems) && arity == 3) {
        char atom[64];
        if (enif_get_atom(env, elems[0], atom, sizeof(atom), ERL_NIF_LATIN1) &&
            (strcmp(atom, "MapMerkleTree") == 0 ||
             strcmp(atom, "Elixir.MapMerkleTree") == 0)) {
            size_t map_sz = 0;
            if (!enif_get_map_size(env, elems[2], &map_sz)) {
                return false;
            }
            entry.compact_storage->slots.reserve(map_sz);
            ERL_NIF_TERM key, value;
            MapIteratorGuard iter_guard(env);
            if (!iter_guard.create(elems[2], ERL_NIF_MAP_ITERATOR_FIRST)) {
                return false;
            }

            while (enif_map_iterator_get_pair(env, &iter_guard.iter, &key, &value)) {
                ErlNifBinary key_binary, value_binary;
                if (!enif_inspect_binary(env, key, &key_binary) ||
                    !enif_inspect_binary(env, value, &value_binary)) {
                    return false;
                }
                StorageSlot slot;
                if (!decode_storage_slot(key_binary, value_binary, slot)) {
                    return false;
                }
                entry.compact_storage->slots.push_back(std::move(slot));
                enif_map_iterator_next(env, &iter_guard.iter);
            }
            normalize_compact_slots(entry.compact_storage->slots);
            return true;
        }
    }

    if (enif_is_list(env, storage_term)) {
        ERL_NIF_TERM head, tail = storage_term;

        while (enif_get_list_cell(env, tail, &head, &tail)) {
            const ERL_NIF_TERM *pair_elems;
            int pair_arity;
            if (!enif_get_tuple(env, head, &pair_arity, &pair_elems) || pair_arity != 2) {
                return false;
            }
            ErlNifBinary key_binary, value_binary;
            if (!enif_inspect_binary(env, pair_elems[0], &key_binary) ||
                !enif_inspect_binary(env, pair_elems[1], &value_binary)) {
                return false;
            }
            StorageSlot slot;
            if (!decode_storage_slot(key_binary, value_binary, slot)) {
                return false;
            }
            entry.compact_storage->slots.push_back(std::move(slot));
        }
        normalize_compact_slots(entry.compact_storage->slots);
        return true;
    }

    return false;
}

static bool parse_compact_account(ErlNifEnv *env, ERL_NIF_TERM account_term,
        ParsedCompactAccount &out, bin_t &code_buf)
{
    out.has_compact_root_hash = false;
    out.has_compact_code_hash = false;
    if (!enif_is_map(env, account_term)) {
        return false;
    }

    ERL_NIF_TERM nonce_term, balance_term, storage_term, code_term;
    if (!enif_get_map_value(env, account_term, atom_nonce, &nonce_term) ||
        !enif_get_map_value(env, account_term, atom_balance, &balance_term) ||
        !enif_get_map_value(env, account_term, atom_storage_root, &storage_term) ||
        !enif_get_map_value(env, account_term, atom_code, &code_term)) {
        return false;
    }

    ERL_NIF_TERM root_hash_term;
    if (enif_get_map_value(env, account_term, atom_root_hash, &root_hash_term)) {
        if (!enif_is_atom(env, root_hash_term)) {
            ErlNifBinary root_bin;
            if (!enif_inspect_binary(env, root_hash_term, &root_bin) || root_bin.size != 32) {
                return false;
            }
            out.compact_root_hash = (char*)root_bin.data;
            out.has_compact_root_hash = true;
        }
    }

    ERL_NIF_TERM code_hash_term;
    if (enif_get_map_value(env, account_term, atom_code_hash, &code_hash_term)) {
        if (!enif_is_atom(env, code_hash_term)) {
            ErlNifBinary code_hash_bin;
            if (!enif_inspect_binary(env, code_hash_term, &code_hash_bin) ||
                code_hash_bin.size != 32) {
                return false;
            }
            out.compact_code_hash = (char*)code_hash_bin.data;
            out.has_compact_code_hash = true;
        }
    }

    ErlNifUInt64 nonce;
    if (!enif_get_uint64(env, nonce_term, &nonce)) {
        return false;
    }
    if (!get_balance_uint256(env, balance_term, out.entry.balance)) {
        return false;
    }
    if (!get_code(env, code_term, code_buf)) {
        return false;
    }
    out.entry.code = std::move(code_buf);

    out.entry.nonce = (uint64_t)nonce;
    return parse_compact_storage(env, storage_term, out.entry);
}

static void batch_insert_state_items(merkletree *state_store, std::vector<PendingStateItem> &items)
{
    if (items.empty()) {
        return;
    }
    std::sort(items.begin(), items.end(), [](const PendingStateItem &a, const PendingStateItem &b) {
        return memcmp(a.addr.value, b.addr.value, 20) < 0;
    });
    Lock lock(state_store);
    bin_t addr_key;
    for (auto &item : items) {
        addr_key.assign(item.addr.value, item.addr.value + 20);
        state_store->shared_state->tree.insert_item(addr_key, item.hash);
    }
}

static bool append_uncompacted_account(ErlNifEnv *env, BaseAccounts &base_out, AccountHashCtx &hash_ctx,
        std::vector<PendingStateItem> &pending_state, const uint160_t &addr, AccountEntry &entry,
        const uint256_t *storage_root_override, const uint256_t *code_hash_override, size_t i,
        bool clone_live_storage = false)
{
    if (entry.storage == nullptr) {
        // Keep empty and compact accounts lazy; hash_ctx.compute hashes via
        // empty_storage_root or CompactStorage cache without allocating a SharedState.
    } else if (entry.storage != empty_storage_tree) {
        if (clone_live_storage) {
            // Clone wrapper so immutable BaseAccounts never aliases a writable source map's
            // merkletree* resource (which would corrupt base or race on make_writeable_locked).
            entry.storage = clone_merkletree_locked(entry.storage);
        } else if (entry.compact_storage == nullptr) {
            // Shared/copied pointer from another map entry: take a map ref.
            keep_storage_in_map(entry.storage);
        }
    }
    uint256_t account_hash;
    if (!hash_ctx.compute(entry, storage_root_override, code_hash_override, account_hash)) {
        if (clone_live_storage && entry.storage != nullptr && entry.storage != empty_storage_tree) {
            release_entry_storage(entry);
        }
        return false;
    }
    base_out.map[addr] = std::move(entry);
    pending_state.push_back({addr, account_hash});
    nif_loop_progress(env, i);
    return true;
}

// Build storage items map for compact export without materializing compact_storage
// into a live trie when possible.
static bool build_compact_storage_items(ErlNifEnv *env, const AccountEntry &entry,
        ERL_NIF_TERM &out_map, size_t &out_size, size_t progress_base,
        std::vector<ERL_NIF_TERM> &tmp_keys, std::vector<ERL_NIF_TERM> &tmp_vals)
{
    out_size = 0;
    tmp_keys.clear();
    tmp_vals.clear();

    if (entry.storage != nullptr) {
        Lock lock(entry.storage);
        size_t i = 0;
        entry.storage->shared_state->tree.each([&](pair_t &pair) {
            i++;
            tmp_keys.push_back(make_binary(env, pair.key.data(), pair.key.size()));
            tmp_vals.push_back(make_binary(env, pair.value.data(), 32));
            nif_loop_progress(env, progress_base + i);
        });
        out_size = i;
        if (i == 0) {
            out_map = enif_make_new_map(env);
            return true;
        }
        return enif_make_map_from_arrays(env, tmp_keys.data(), tmp_vals.data(), i, &out_map) != 0;
    }

    if (entry.compact_storage && !entry.compact_storage->slots.empty()) {
        const auto &slots = entry.compact_storage->slots;
        tmp_keys.reserve(slots.size());
        tmp_vals.reserve(slots.size());
        size_t i = 0;
        for (const auto &slot : slots) {
            i++;
            tmp_keys.push_back(make_binary(env, (uint8_t *)slot.key.value, 32));
            tmp_vals.push_back(make_binary(env, (uint8_t *)slot.value.value, 32));
            nif_loop_progress(env, progress_base + i);
        }
        out_size = i;
        if (enif_make_map_from_arrays(env, tmp_keys.data(), tmp_vals.data(), i, &out_map) != 0) {
            return true;
        }
        // Fallback if a legacy raw slot list contained duplicate keys.
        out_map = enif_make_new_map(env);
        for (size_t k = 0; k < i; k++) {
            ERL_NIF_TERM new_map;
            if (!enif_make_map_put(env, out_map, tmp_keys[k], tmp_vals[k], &new_map)) {
                return false;
            }
            out_map = new_map;
            nif_loop_progress(env, progress_base + i + k + 1);
        }
        return true;
    }

    out_map = enif_make_new_map(env);
    return true;
}

static bool make_compact_account_term(ErlNifEnv *env, const AccountEntry &entry,
        size_t progress_base, ERL_NIF_TERM &out,
        std::vector<ERL_NIF_TERM> &tmp_keys, std::vector<ERL_NIF_TERM> &tmp_vals)
{
    uint256_t storage_root;
    if (!storage_root_hash_for_entry(env, entry, storage_root, progress_base)) {
        return false;
    }

    ERL_NIF_TERM items_map;
    size_t item_count = 0;
    if (!build_compact_storage_items(env, entry, items_map, item_count, progress_base,
            tmp_keys, tmp_vals)) {
        return false;
    }

    ERL_NIF_TERM storage_root_term;
    if (item_count == 0) {
        storage_root_term = atom_nil;
    } else {
        // Match Elixir `{MapMerkleTree, [], items}` (module atom Elixir.MapMerkleTree).
        storage_root_term = enif_make_tuple3(env,
                atom_map_merkle_tree,
                enif_make_list(env, 0),
                items_map);
    }

    ERL_NIF_TERM code_term =
        entry.code.empty() ? atom_nil
                           : make_binary(env, (uint8_t *)entry.code.data(), entry.code.size());

    uint256_t code_hash;
    if (entry.code.empty()) {
        code_hash = empty_code_hash;
    } else {
        sha(entry.code.data(), entry.code.size(), code_hash.data());
    }

    // Shape matches Chain.State.compact / CAccountMap.compact and parse_compact_account:
    // %Chain.Account{nonce, balance, storage_root, code, map_backed: false}
    // plus :root_hash and :code_hash.
    ERL_NIF_TERM keys[8] = {
        atom_struct,
        atom_nonce,
        atom_balance,
        atom_storage_root,
        atom_code,
        atom_map_backed,
        atom_root_hash,
        atom_code_hash
    };
    ERL_NIF_TERM values[8] = {
        atom_chain_account,
        enif_make_uint64(env, entry.nonce),
        balance_to_term(env, entry.balance),
        storage_root_term,
        code_term,
        atom_false,
        make_binary(env, storage_root.data(), 32),
        make_binary(env, code_hash.data(), 32)
    };

    return enif_make_map_from_arrays(env, keys, values, 8, &out) != 0;
}

static ERL_NIF_TERM
account_map_compact(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    accountmap *am;
    if (argc != 1) return enif_make_badarg(env);
    if (!enif_get_resource(env, argv[0], accountmap_type, (void **)&am)) {
        return enif_make_badarg(env);
    }

    // Read-only: OK on frozen maps; do not require writable.
    AccountMapLock lock(am);

    const size_t n = am->shared->logical_size;
    std::vector<ERL_NIF_TERM> out_keys;
    std::vector<ERL_NIF_TERM> out_vals;
    std::vector<ERL_NIF_TERM> tmp_keys;
    std::vector<ERL_NIF_TERM> tmp_vals;
    out_keys.reserve(n);
    out_vals.reserve(n);

    size_t i = 0;
    bool compact_ok = true;
    for_each_account_ro(am->shared, [&](const uint160_t &addr_key, const AccountEntry &entry) {
        if (!compact_ok) {
            return;
        }
        i++;
        ERL_NIF_TERM addr = make_binary(env, (uint8_t *)addr_key.value, 20);
        ERL_NIF_TERM account;
        if (!make_compact_account_term(env, entry, i * kNifTimesliceInterval, account,
                tmp_keys, tmp_vals)) {
            compact_ok = false;
            return;
        }
        out_keys.push_back(addr);
        out_vals.push_back(account);
        nif_loop_progress(env, i);
    });
    if (!compact_ok) {
        return enif_make_badarg(env);
    }

    ERL_NIF_TERM result;
    if (n == 0) {
        return enif_make_new_map(env);
    }
    if (!enif_make_map_from_arrays(env, out_keys.data(), out_vals.data(), out_keys.size(), &result)) {
        return enif_make_badarg(env);
    }
    return result;
}

static ERL_NIF_TERM
account_map_uncompact_state(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    if (argc != 1) return enif_make_badarg(env);

    accountmap *input_am = nullptr;
    bool from_resource = enif_get_resource(env, argv[0], accountmap_type, (void **)&input_am);

    accountmap *am = (accountmap*)enif_alloc_resource(accountmap_type, sizeof(accountmap));
    am->shared = nullptr;
    ResourceGuard<accountmap> am_guard(am);
    am->shared = new SharedAccountMap();

    size_t expected = 0;
    if (from_resource) {
        AccountMapLock lock(input_am);
        expected = input_am->shared->logical_size;
    } else if (enif_is_map(env, argv[0])) {
        if (!enif_get_map_size(env, argv[0], &expected)) {
            return enif_make_badarg(env);
        }
    } else {
        return enif_make_badarg(env);
    }

    auto new_base = std::make_shared<BaseAccounts>();
    new_base->map.reserve(expected);
    std::vector<PendingStateItem> pending_state;
    pending_state.reserve(expected);
    UncompactLoopScratch scratch;

    size_t i = 0;

    if (from_resource) {
        AccountMapLock lock(input_am);
        bool ok = true;
        for_each_account_ro(input_am->shared, [&](const uint160_t &addr_key, const AccountEntry &src_entry) {
            if (!ok) {
                return;
            }
            i++;
            AccountEntry entry = src_entry;
            if (!append_uncompacted_account(env, *new_base, scratch.hash_ctx, pending_state, addr_key, entry,
                    nullptr, nullptr, i, true)) {
                ok = false;
            }
        });
        if (!ok) {
            return enif_make_badarg(env);
        }
    } else {
        ERL_NIF_TERM key, value;
        MapIteratorGuard iter_guard(env);
        if (!iter_guard.create(argv[0], ERL_NIF_MAP_ITERATOR_FIRST)) {
            return enif_make_badarg(env);
        }

        while (enif_map_iterator_get_pair(env, &iter_guard.iter, &key, &value)) {
            i++;
            uint160_t addr;
            if (!get_address(env, key, addr)) {
                return enif_make_badarg(env);
            }

            ParsedCompactAccount parsed;
            if (!parse_compact_account(env, value, parsed, scratch.code_buf)) {
                return enif_make_badarg(env);
            }

            if (parsed.has_compact_root_hash && parsed.entry.compact_storage) {
                std::lock_guard<std::mutex> root_lock(parsed.entry.compact_storage->root_mtx);
                parsed.entry.compact_storage->root_hash = parsed.compact_root_hash;
                parsed.entry.compact_storage->has_root = true;
            }

            const uint256_t *storage_root_override =
                parsed.has_compact_root_hash ? &parsed.compact_root_hash : nullptr;
            const uint256_t *code_hash_override =
                parsed.has_compact_code_hash ? &parsed.compact_code_hash : nullptr;
            if (!append_uncompacted_account(env, *new_base, scratch.hash_ctx, pending_state, addr,
                    parsed.entry, storage_root_override, code_hash_override, i)) {
                return enif_make_badarg(env);
            }

            enif_map_iterator_next(env, &iter_guard.iter);
        }
    }

    am->shared->logical_size = new_base->map.size();
    am->shared->base = std::move(new_base);

    batch_insert_state_items(am->shared->state_trie, pending_state);

    uint256_t state_root;
    {
        Lock lock(am->shared->state_trie);
        state_root = am->shared->state_trie->shared_state->tree.root_hash();
    }

    ERL_NIF_TERM am_term = enif_make_resource(env, am);
    am_guard.reset();
    ERL_NIF_TERM hash_term = make_binary(env, state_root.data(), 32);
    return enif_make_tuple2(env, am_term, hash_term);
}

static void
destruct_accountmap_type(ErlNifEnv* /*env*/, void *arg)
{
    accountmap *am = (accountmap *)arg;
    if (am->shared) {
        AccountMapLock lock(am);
        destroy_shared_accountmap(am, lock);
    }
}

static void
destruct_merkletree_type(ErlNifEnv* /*env*/, void *arg)
{
    merkletree *mt = (merkletree *) arg;
    STAT(resources--);
    release_merkletree_shared(mt);
}


static int
on_load(ErlNifEnv* env, void** /*priv*/, ERL_NIF_TERM /*info*/)
{
    ErlNifResourceType *rt;

    rt = enif_open_resource_type(env, "merkletree_nif", "merkletree_type",
            destruct_merkletree_type, ERL_NIF_RT_CREATE, NULL);
    if(!rt) return -1;
    merkletree_type = rt;

    rt = enif_open_resource_type(env, "merkletree_nif", "accountmap_type",
            destruct_accountmap_type, ERL_NIF_RT_CREATE, NULL);
    if(!rt) return -1;
    accountmap_type = rt;

    stats_mutex = enif_mutex_create((char*)"stats_mutex");
    sha((const uint8_t*)"", 0, empty_code_hash.value);
    empty_storage_tree = alloc_merkletree_resource();
    enif_keep_resource(empty_storage_tree);
    {
        Lock lock(empty_storage_tree);
        empty_storage_root = empty_storage_tree->shared_state->tree.root_hash();
    }

    atom_nil = make_atom(env, "nil");
    atom_false = make_atom(env, "false");
    atom_struct = make_atom(env, "__struct__");
    atom_chain_account = make_atom(env, "Elixir.Chain.Account");
    atom_map_merkle_tree = make_atom(env, "Elixir.MapMerkleTree");
    atom_nonce = make_atom(env, "nonce");
    atom_balance = make_atom(env, "balance");
    atom_storage_root = make_atom(env, "storage_root");
    atom_code = make_atom(env, "code");
    atom_map_backed = make_atom(env, "map_backed");
    atom_root_hash = make_atom(env, "root_hash");
    atom_code_hash = make_atom(env, "code_hash");
    atom_state = make_atom(env, "state");
    return 0;
}

static int on_reload(ErlNifEnv* /*env*/, void** /*priv_data*/, ERL_NIF_TERM /*load_info*/)
{
    return 0;
}

static int on_upgrade(ErlNifEnv* /*env*/, void** /*priv*/, void** /*old_priv_data*/, ERL_NIF_TERM /*load_info*/)
{
    return 0;
}

template <ERL_NIF_TERM (*Fn)(ErlNifEnv *, int, const ERL_NIF_TERM[])>
static ERL_NIF_TERM nif_guard(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    try {
        return Fn(env, argc, argv);
    } catch (const std::exception &) {
        return enif_make_badarg(env);
    }
}

static ErlNifFunc nif_funcs[] = {
    {"count_zeros", 1, merkletree_count_zeros, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"malloc_trim_raw", 0, merkletree_malloc_trim, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"nif_stats_raw", 0, merkletree_nif_stats, 0},
    {"account_map_new", 0, nif_guard<account_map_new>, 0},
    {"account_map_clone", 1, nif_guard<account_map_clone>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_lock", 1, nif_guard<account_map_lock>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_get", 2, nif_guard<account_map_get>, 0},
    {"account_map_put", 6, nif_guard<account_map_put>, 0},
    {"account_map_delete", 2, nif_guard<account_map_delete>, 0},
    {"account_map_root_hash", 1, nif_guard<account_map_root_hash>, 0},
    {"account_map_state_roots", 1, nif_guard<account_map_state_roots>, 0},
    {"account_map_size", 1, nif_guard<account_map_size>, 0},
    {"account_map_to_list", 1, nif_guard<account_map_to_list>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_difference_full", 2, nif_guard<account_map_difference_full>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_apply_difference", 2, nif_guard<account_map_apply_difference>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_compact", 1, nif_guard<account_map_compact>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_uncompact_state", 1, nif_guard<account_map_uncompact_state>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_storage_put_map", 2, nif_guard<account_map_storage_put_map>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_storage", 3, nif_guard<account_map_storage>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_storage_roots", 2, nif_guard<account_map_storage_roots>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_proof", 2, nif_guard<account_map_proof>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"account_map_proof", 3, nif_guard<account_map_proof>, ERL_NIF_DIRTY_JOB_CPU_BOUND},
};

ERL_NIF_INIT(Elixir.CMerkleTree, nif_funcs, on_load, on_reload, on_upgrade, NULL)
