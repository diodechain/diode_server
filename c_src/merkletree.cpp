#include "merkletree.hpp"
#include <cassert>
#include <iostream>
#include <chrono>

extern "C" {
#include "sha.h"
}

void to_erl(bin_t &binary, uint256_t &value);
void to_erl(bin_t &binary, bin_t &value);
void to_erl(bin_t &binary, const SmallKey &value);
void to_erl(bin_t &binary, const uint8_t *begin, const uint8_t *end);

uint256_t hash(bin_t &input) {
    uint256_t output;
    sha(&input[0], input.size(), output.data());
    return output;
}

uint256_t hash(uint256_t &input) {
    uint256_t output;
    sha(input.data(), 32, output.data());
    return output;
}

pair_list_t *clone_pair_list(const pair_list_t *src, Tree &tree) {
    if (!src) {
        return nullptr;
    }
    auto *d = new pair_list_t(tree);
    for (pair_t *p : *const_cast<pair_list_t *>(src)) {
        d->push_back(*p);
    }
    return d;
}

struct Leaf {
    int num;
    bits_t *prefix;
    pair_list_t *bucket;

    Leaf(Tree &tree) : num(0), prefix(nullptr), bucket(new pair_list_t(tree)) {}

    ~Leaf() {
        delete bucket;
    }

    void to_erl_ext(bin_t &binary) {
        binary.reserve(bucket->size() * 60 + 100);
        binary.push_back(131);
        binary.push_back(108);
        binary.push_back(0);
        binary.push_back(0);
        binary.push_back(0);
        binary.push_back(bucket->size() + 2);

        int overflow = prefix->size() % 8;
        int prefix_size = prefix->size() / 8;
        if (overflow > 0) {
            prefix_size += 1;
            binary.push_back(77);
            binary.push_back(0);
            binary.push_back(0);
            binary.push_back(0);
            binary.push_back(prefix_size);
            binary.push_back(overflow);
            binary.insert(binary.end(), prefix->begin(), prefix->end());
        } else {
            to_erl(binary, prefix->begin(), prefix->end());
        }

        binary.push_back(97);
        binary.push_back(num);

        for (pair_t *pair : *bucket) {
            binary.push_back(104);
            binary.push_back(2);
            to_erl(binary, pair->key);
            to_erl(binary, pair->value);
        }

        binary.push_back(106);
    }
};

void to_erl(bin_t &binary, uint256_t &value) {
    to_erl(binary, value.data(), value.data() + 32);
}

void to_erl(bin_t &binary, bin_t &value) {
    to_erl(binary, value.data(), value.data() + value.size());
}

void to_erl(bin_t &binary, const SmallKey &value) {
    to_erl(binary, value.data(), value.data() + value.size());
}

void to_erl(bin_t &binary, const uint8_t *begin, const uint8_t *end) {
    uint32_t len = static_cast<uint32_t>(end - begin);
    binary.push_back(109);
    binary.push_back(static_cast<uint8_t>((len >> 24) & 0xFF));
    binary.push_back(static_cast<uint8_t>((len >> 16) & 0xFF));
    binary.push_back(static_cast<uint8_t>((len >> 8) & 0xFF));
    binary.push_back(static_cast<uint8_t>(len & 0xFF));
    binary.insert(binary.end(), begin, end);
}

void to_erl_ext(bin_t &binary, uint256_t &left, uint256_t &right) {
    binary.reserve(100);
    binary.push_back(131);
    binary.push_back(108);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(2);
    to_erl(binary, left);
    to_erl(binary, right);
    binary.push_back(106);
}

void to_erl_ext(bin_t &binary, uint256_t *values, int n) {
    binary.reserve(10 + n * 40);
    binary.push_back(131);
    binary.push_back(108);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(n);
    for (int i = 0; i < n; i++) {
        to_erl(binary, values[i]);
    }
    binary.push_back(106);
}

uint256_t signature(Leaf &leaf, bin_t &binary_buffer) {
    binary_buffer.clear();
    leaf.to_erl_ext(binary_buffer);
    return hash(binary_buffer);
}

uint256_t signature(uint256_t &left, uint256_t &right, bin_t &binary_buffer) {
    binary_buffer.clear();
    to_erl_ext(binary_buffer, left, right);
    return hash(binary_buffer);
}

void map_delete(pair_list_t &map, const SmallKey &key) {
    for (unsigned i = 0; i < map.size(); i++) {
        if (map[i].key == key) {
            map.erase(i);
            return;
        }
    }
}

bool map_contains(pair_list_t &map, const SmallKey &key) {
    for (pair_t *pair : map) {
        if (pair->key == key) {
            return true;
        }
    }
    return false;
}

pair_t* map_get(pair_list_t &map, const SmallKey &key) {
    for (pair_t *pair : map) {
        if (pair->key == key) {
            return pair;
        }
    }
    return nullptr;
}

void map_put(pair_list_t &map, pair_t &new_pair) {
    for (unsigned i = 0; i < map.size(); i++) {
        if (map[i].key == new_pair.key) {
            map[i].value = new_pair.value;
            return;
        } else if (map[i].key > new_pair.key) {
            map.insert(i, new_pair);
            return;
        }
    }
    map.push_back(new_pair);
}

bool decide(pair_t &pair, size_t prefix_len) {
    return pair.key_hash.bit(prefix_len) == LEFT;
}

Item::Item(Tree &tree, bool with_bucket)
    : m_tree(&tree),
      is_leaf(with_bucket),
      dirty(true),
      hash_values(nullptr),
      hash_count(0),
      prefix(),
      leaf_bucket(with_bucket ? new pair_list_t(tree) : nullptr),
      left_id(kItemNull),
      right_id(kItemNull) { }

Item::~Item() {
    delete[] hash_values;
    hash_values = nullptr;
    if (leaf_bucket) {
        delete leaf_bucket;
        leaf_bucket = nullptr;
    }
}

uint256_t *Item::ensure_hashes() {
    if (!hash_values) {
        hash_values = new uint256_t[LEAF_SIZE]();
    }
    return hash_values;
}

ItemId Tree::fork_for_write_nolock(ItemId id) {
    if (id == kItemNull) {
        return id;
    }
    if (pool->is_unique_nolock(id)) {
        return id;
    }
    return pool->clone_for_fork_nolock(id, *this);
}

ItemId Tree::fork_for_write(ItemId id) {
    auto lock = pool->lock_pool();
    return fork_for_write_nolock(id);
}

static void item_each_nolock(const ItemPool *pool, const Item *item, std::function<void(pair_t &)> &func) {
    if (item->is_leaf) {
        for (pair_t *pair : *item->leaf_bucket) {
            func(*pair);
        }
    } else {
        item_each_nolock(pool, pool->get_nolock(item->left_id), func);
        item_each_nolock(pool, pool->get_nolock(item->right_id), func);
    }
}

void Item::each(Tree &tree, std::function<void(pair_t &)> func) {
    auto lock = tree.pool->lock_pool();
    item_each_nolock(tree.pool.get(), this, func);
}

Tree::Tree()
    : m_pair_allocator(std::make_shared<PreAllocator<pair_t>>(*this)),
      pool(ItemPool::make()),
      root_id(pool->create_root(*this)) {}

Tree::Tree(const Tree &other)
    : m_pair_allocator(other.m_pair_allocator),
      pool(other.pool),
      root_id(other.root_id) {
    pool->incr_ref(root_id);
}

Tree::~Tree() {
    pool->decr_ref(root_id);
}

ItemId Tree::insert_path(ItemId node_id, pair_t &pair) {
    ItemId orig_id = node_id;
    node_id = fork_for_write_nolock(node_id);
    bool cloned = (node_id != orig_id);
    try {
        Item *node = pool->get_nolock(node_id);
        if (node->is_leaf) {
            if (pair.value.is_null()) {
                map_delete(*node->leaf_bucket, pair.key);
            } else {
                bool existed = (map_get(*node->leaf_bucket, pair.key) != nullptr);
                map_put(*node->leaf_bucket, pair);
                try {
                    split_node_nolock(node_id);
                } catch (...) {
                    if (!cloned && !existed) {
                        map_delete(*node->leaf_bucket, pair.key);
                    }
                    throw;
                }
            }
            node->dirty = true;
            return node_id;
        }
        if (decide(pair, node->prefix.size())) {
            ItemId newL = insert_path(node->left_id, pair);
            pool->set_left_nolock(node_id, newL);
            pool->get_nolock(node_id)->dirty = true;
            return node_id;
        }
        ItemId newR = insert_path(node->right_id, pair);
        pool->set_right_nolock(node_id, newR);
        pool->get_nolock(node_id)->dirty = true;
        return node_id;
    } catch (...) {
        if (cloned) {
            pool->incr_ref_nolock(node_id);
            pool->decr_ref_nolock(node_id);
        }
        throw;
    }
}

void Tree::split_node_nolock(ItemId tree_id) {
    Item *t = pool->get_nolock(tree_id);
    if (t->leaf_bucket->size() <= LEAF_SIZE) {
        return;
    }

    ItemId L = pool->alloc_leaf_nolock(*this);
    ItemId R = kItemNull;
    try {
        R = pool->alloc_leaf_nolock(*this);
        Item *tl = pool->get_nolock(L);
        Item *tr = pool->get_nolock(R);
        tl->prefix = t->prefix;
        tl->prefix.push_back(LEFT);
        tr->prefix = t->prefix;
        tr->prefix.push_back(RIGHT);

        for (pair_t *pair : *t->leaf_bucket) {
            if (decide(*pair, t->prefix.size())) {
                tl->leaf_bucket->push_back_no_delete(pair);
            } else {
                tr->leaf_bucket->push_back_no_delete(pair);
            }
        }

        split_node_nolock(L);
        split_node_nolock(R);
    } catch (...) {
        // Clear borrowed pair pointers before freeing unlinked subtrees so
        // t->leaf_bucket remains sole owner and no double-free occurs.
        auto detach_pairs = [this](auto &self, ItemId id) -> void {
            Item *node = pool->get_nolock(id);
            if (!node) {
                return;
            }
            if (node->is_leaf) {
                if (node->leaf_bucket) {
                    node->leaf_bucket->clear_no_delete();
                }
            } else {
                self(self, node->left_id);
                self(self, node->right_id);
            }
        };
        detach_pairs(detach_pairs, L);
        pool->incr_ref_nolock(L);
        pool->decr_ref_nolock(L);
        if (R != kItemNull) {
            detach_pairs(detach_pairs, R);
            pool->incr_ref_nolock(R);
            pool->decr_ref_nolock(R);
        }
        throw;
    }

    t->leaf_bucket->clear_no_delete();
    delete t->leaf_bucket;
    t->leaf_bucket = nullptr;
    t->is_leaf = false;
    t->dirty = true;

    pool->set_left_nolock(tree_id, L);
    pool->set_right_nolock(tree_id, R);
}

void Tree::split_node(ItemId tree_id) {
    auto lock = pool->lock_pool();
    split_node_nolock(tree_id);
}

void Tree::insert_item(bin_t &key, uint256_t &value) {
    pair_t pair(key, value);
    insert_item(pair);
}

void Tree::insert_item(pair_t &pair) {
    auto lock = pool->lock_pool();
    ItemId old_root = root_id;
    ItemId new_root = insert_path(root_id, pair);
    if (new_root != old_root) {
        pool->decr_ref_nolock(old_root);
        root_id = new_root;
        pool->incr_ref_nolock(root_id);
    }
}

int hash_to_leafindex(pair_t &pair) {
    return pair.key_hash.last_byte() % LEAF_SIZE;
}

static void leaf_bucket_to_erl_ext(bin_t &binary, bits_t *prefix, int num,
        pair_t *const *pairs, size_t count) {
    binary.reserve(count * 72 + 100);
    binary.push_back(131);
    binary.push_back(108);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(0);
    binary.push_back(static_cast<uint8_t>(count + 2));

    int overflow = prefix->size() % 8;
    int prefix_size = prefix->size() / 8;
    if (overflow > 0) {
        prefix_size += 1;
        binary.push_back(77);
        binary.push_back(0);
        binary.push_back(0);
        binary.push_back(0);
        binary.push_back(prefix_size);
        binary.push_back(overflow);
        binary.insert(binary.end(), prefix->begin(), prefix->end());
    } else {
        to_erl(binary, prefix->begin(), prefix->end());
    }

    binary.push_back(97);
    binary.push_back(static_cast<uint8_t>(num));

    for (size_t i = 0; i < count; i++) {
        binary.push_back(104);
        binary.push_back(2);
        to_erl(binary, pairs[i]->key);
        to_erl(binary, pairs[i]->value);
    }

    binary.push_back(106);
}

void bucket_to_leaf(Item &item, Leaf& leaf, int i) {
    leaf.prefix = &item.prefix;
    leaf.num = i;
    leaf.bucket->clear();

    for (pair_t *pair : *item.leaf_bucket) {
        int index = hash_to_leafindex(*pair);
        if (index == i) {
            leaf.bucket->push_back(*pair);
        }
    }
}

void Tree::bucket_to_leafes(Item &item, bin_t &binary_buffer) {
    // Single-pass pointer partition avoids 16x PreAllocator new/destroy churn per leaf.
    assert(item.leaf_bucket->size() <= LEAF_SIZE);
    pair_t *buckets[LEAF_SIZE][LEAF_SIZE];
    size_t counts[LEAF_SIZE] = {0};

    for (pair_t *pair : *item.leaf_bucket) {
        int idx = hash_to_leafindex(*pair);
        assert(counts[idx] < LEAF_SIZE);
        buckets[idx][counts[idx]++] = pair;
    }

    uint256_t *hv = item.ensure_hashes();
    for (int i = 0; i < LEAF_SIZE; i++) {
        binary_buffer.clear();
        leaf_bucket_to_erl_ext(binary_buffer, &item.prefix, i, buckets[i], counts[i]);
        hv[i] = hash(binary_buffer);
    }
}

ItemId Tree::update_merkle_hash_count_nolock(ItemId item_id, bin_t &binary_buffer) {
    if (item_id == kItemNull) {
        return kItemNull;
    }
    Item *item = pool->get_nolock(item_id);
    if (!item->dirty) {
        return item_id;
    }
    // Never mutate shared nodes in place (e.g., collapsing an internal node into a leaf
    // or writing dirty hash_values across concurrently hashed forked trees).
    bool cloned = false;
    if (!pool->is_unique_nolock(item_id)) {
        ItemId new_id = fork_for_write_nolock(item_id);
        cloned = (new_id != item_id);
        item_id = new_id;
        item = pool->get_nolock(item_id);
    }
    try {
        Item &it = *item;
        if (it.is_leaf) {
            if (it.leaf_bucket->size() > LEAF_SIZE) {
                split_node_nolock(item_id);
                return update_merkle_hash_count_nolock(item_id, binary_buffer);
            } else {
                bucket_to_leafes(it, binary_buffer);
                it.hash_count = it.leaf_bucket->size();
            }
        } else {
            ItemId new_left = update_merkle_hash_count_nolock(it.left_id, binary_buffer);
            if (new_left != it.left_id) {
                pool->set_left_nolock(item_id, new_left);
            }
            ItemId new_right = update_merkle_hash_count_nolock(it.right_id, binary_buffer);
            if (new_right != it.right_id) {
                pool->set_right_nolock(item_id, new_right);
            }
            Item *left = pool->get_nolock(it.left_id);
            Item *right = pool->get_nolock(it.right_id);
            it.hash_count = left->hash_count + right->hash_count;
            uint256_t *hv = it.ensure_hashes();
            if (it.hash_count <= LEAF_SIZE) {
                if (!it.leaf_bucket) {
                    it.leaf_bucket = new pair_list_t(*this);
                }
                std::function<void(pair_t &)> copy_fn = [&it](pair_t &pair) {
                    map_put(*it.leaf_bucket, pair);
                };
                item_each_nolock(pool.get(), left, copy_fn);
                item_each_nolock(pool.get(), right, copy_fn);
                pool->set_left_nolock(item_id, kItemNull);
                pool->set_right_nolock(item_id, kItemNull);
                it.is_leaf = true;
                bucket_to_leafes(it, binary_buffer);
            } else {
                uint256_t *lh = left->ensure_hashes();
                uint256_t *rh = right->ensure_hashes();
                for (int i = 0; i < LEAF_SIZE; i++) {
                    hv[i] = signature(lh[i], rh[i], binary_buffer);
                }
            }
        }
        it.dirty = false;
        return item_id;
    } catch (...) {
        if (cloned) {
            pool->incr_ref_nolock(item_id);
            pool->decr_ref_nolock(item_id);
        }
        throw;
    }
}

ItemId Tree::update_merkle_hash_count(ItemId item_id, bin_t &binary_buffer) {
    auto lock = pool->lock_pool();
    return update_merkle_hash_count_nolock(item_id, binary_buffer);
}

uint256_t Tree::root_hash() {
    auto lock = pool->lock_pool();
    bin_t binary_buffer;
    ItemId new_root = update_merkle_hash_count_nolock(root_id, binary_buffer);
    if (new_root != root_id) {
        pool->decr_ref_nolock(root_id);
        root_id = new_root;
        pool->incr_ref_nolock(root_id);
    }

    binary_buffer.clear();
    uint256_t *hv = pool->get_nolock(root_id)->ensure_hashes();
    to_erl_ext(binary_buffer, hv, LEAF_SIZE);
    return hash(binary_buffer);
}

uint256_t* Tree::root_hashes() {
    auto lock = pool->lock_pool();
    bin_t binary_buffer;
    ItemId new_root = update_merkle_hash_count_nolock(root_id, binary_buffer);
    if (new_root != root_id) {
        pool->decr_ref_nolock(root_id);
        root_id = new_root;
        pool->incr_ref_nolock(root_id);
    }
    return pool->get_nolock(root_id)->ensure_hashes();
}

static size_t count_items_nolock(const ItemPool *pool, ItemId item_id) {
    if (item_id == kItemNull) {
        return 0;
    }
    const Item *item = pool->get_nolock(item_id);
    if (item->is_leaf) {
        return item->leaf_bucket->size();
    }
    return count_items_nolock(pool, item->left_id) + count_items_nolock(pool, item->right_id);
}

size_t Tree::size() {
    auto lock = pool->lock_pool();
    return count_items_nolock(pool.get(), root_id);
}

static size_t count_nodes(const ItemPool *pool, ItemId item_id) {
    if (item_id == kItemNull) {
        return 0;
    }
    const Item *item = pool->get_nolock(item_id);
    if (item->is_leaf) {
        return 1;
    }
    return 1 + count_nodes(pool, item->left_id) + count_nodes(pool, item->right_id);
}

size_t Tree::node_count() const {
    auto lock = pool->lock_pool();
    return count_nodes(pool.get(), root_id);
}

proof_t make_hash_proof(uint256_t &hash) {
    proof_t ret;
    ret.type = 1;
    ret.hash = hash;
    return ret;
}

static proof_t do_get_proofs(Tree &tree, ItemId item_id, pair_t &pair) {
    proof_t ret;
    Item *item_ptr = tree.pool->get_nolock(item_id);
    assert(!item_ptr->dirty);
    if (item_ptr->is_leaf) {
        Leaf leaf(tree);
        bucket_to_leaf(*item_ptr, leaf, hash_to_leafindex(pair));

        ret.type = 2;
        leaf.to_erl_ext(ret.term);
        return ret;
    }

    ret.type = 0;
    Item *left = tree.pool->get_nolock(item_ptr->left_id);
    Item *right = tree.pool->get_nolock(item_ptr->right_id);
    assert(!left->dirty && !right->dirty);
    uint256_t *rl = right->ensure_hashes();
    uint256_t *ll = left->ensure_hashes();
    int idx = hash_to_leafindex(pair);
    if (decide(pair, item_ptr->prefix.size())) {
        ret.left = std::make_unique<proof_t>(do_get_proofs(tree, item_ptr->left_id, pair));
        ret.right = std::make_unique<proof_t>(make_hash_proof(rl[idx]));
    } else {
        ret.left = std::make_unique<proof_t>(make_hash_proof(ll[idx]));
        ret.right = std::make_unique<proof_t>(do_get_proofs(tree, item_ptr->right_id, pair));
    }

    return ret;
}

proof_t Tree::get_proofs(bin_t& key) {
    pair_t pair(key);
    auto lock = pool->lock_pool();
    bin_t binary_buffer;
    ItemId new_root = update_merkle_hash_count_nolock(root_id, binary_buffer);
    if (new_root != root_id) {
        pool->decr_ref_nolock(root_id);
        root_id = new_root;
        pool->incr_ref_nolock(root_id);
    }
    return do_get_proofs(*this, root_id, pair);
}

pair_t* Tree::get_item(bin_t &&key) {
    pair_t pair(std::move(key));
    return get_item(pair);
}

pair_t* Tree::get_item(const bin_t &key) {
    bin_t copy = key;
    pair_t pair(std::move(copy));
    return get_item(pair);
}

static const Item *get_bucket_nolock(const ItemPool *pool, ItemId item_id, pair_t &pair) {
    const Item *item = pool->get_nolock(item_id);
    if (item->is_leaf) {
        return item;
    }
    if (decide(pair, item->prefix.size())) {
        return get_bucket_nolock(pool, item->left_id, pair);
    }
    return get_bucket_nolock(pool, item->right_id, pair);
}

pair_t* Tree::get_item(pair_t &pair) {
    auto lock = pool->lock_pool();
    const Item *leaf = get_bucket_nolock(pool.get(), root_id, pair);
    return map_get(*leaf->leaf_bucket, pair.key);
}

static const pair_t *map_get_ro(const pair_list_t &map, const bin_t &key) {
    for (size_t i = 0; i < map.m_size; i++) {
        if (map.m_pairs[i]->key == key) {
            return map.m_pairs[i];
        }
    }
    return nullptr;
}

static void emit_subtree_not_in_leaf(const ItemPool *pool, ItemId id, const pair_list_t &leaf,
        bool subtree_is_a, const std::function<void(const pair_t *, const pair_t *)> &cb) {
    const Item *node = pool->get_nolock(id);
    if (node->is_leaf) {
        for (size_t i = 0; i < node->leaf_bucket->m_size; i++) {
            const pair_t *p = node->leaf_bucket->m_pairs[i];
            if (!map_get_ro(leaf, p->key)) {
                if (subtree_is_a) {
                    cb(p, nullptr);
                } else {
                    cb(nullptr, p);
                }
            }
        }
        return;
    }
    emit_subtree_not_in_leaf(pool, node->left_id, leaf, subtree_is_a, cb);
    emit_subtree_not_in_leaf(pool, node->right_id, leaf, subtree_is_a, cb);
}

static void diff_nodes_nolock(const ItemPool *pool_a, ItemId id_a,
        const ItemPool *pool_b, ItemId id_b, bool same_pool,
        const std::function<void(const pair_t *, const pair_t *)> &cb) {
    if (id_a == kItemNull && id_b == kItemNull) {
        return;
    }
    if (same_pool && id_a == id_b) {
        return;
    }
    const Item *a = pool_a->get_nolock(id_a);
    const Item *b = pool_b->get_nolock(id_b);

    // Fast path: identical clean subtree hashes skip the entire subtree in O(1).
    if (!a->dirty && !b->dirty && a->hash_values && b->hash_values &&
        std::memcmp(a->hash_values, b->hash_values, LEAF_SIZE * sizeof(uint256_t)) == 0) {
        return;
    }

    if (a->is_leaf && b->is_leaf) {
        // pair_list_t is maintained sorted ascending by key in map_put.
        const pair_list_t &la = *a->leaf_bucket;
        const pair_list_t &lb = *b->leaf_bucket;
        size_t ia = 0, ib = 0;
        while (ia < la.m_size && ib < lb.m_size) {
            const pair_t *pa = la.m_pairs[ia];
            const pair_t *pb = lb.m_pairs[ib];
            if (pa->key < pb->key) {
                cb(pa, nullptr);
                ia++;
            } else if (pb->key < pa->key) {
                cb(nullptr, pb);
                ib++;
            } else {
                if (pa->value != pb->value) {
                    cb(pa, pb);
                }
                ia++;
                ib++;
            }
        }
        while (ia < la.m_size) {
            cb(la.m_pairs[ia++], nullptr);
        }
        while (ib < lb.m_size) {
            cb(nullptr, lb.m_pairs[ib++]);
        }
        return;
    }

    if (!a->is_leaf && !b->is_leaf) {
        diff_nodes_nolock(pool_a, a->left_id, pool_b, b->left_id, same_pool, cb);
        diff_nodes_nolock(pool_a, a->right_id, pool_b, b->right_id, same_pool, cb);
        return;
    }

    if (a->is_leaf && !b->is_leaf) {
        const pair_list_t &la = *a->leaf_bucket;
        for (size_t i = 0; i < la.m_size; i++) {
            pair_t *pa = la.m_pairs[i];
            const Item *leaf_b = get_bucket_nolock(pool_b, id_b, *pa);
            const pair_t *pb = map_get_ro(*leaf_b->leaf_bucket, pa->key);
            if (!pb) {
                cb(pa, nullptr);
            } else if (pa->value != pb->value) {
                cb(pa, pb);
            }
        }
        emit_subtree_not_in_leaf(pool_b, id_b, la, false, cb);
        return;
    }

    // !a->is_leaf && b->is_leaf
    const pair_list_t &lb = *b->leaf_bucket;
    for (size_t i = 0; i < lb.m_size; i++) {
        pair_t *pb = lb.m_pairs[i];
        const Item *leaf_a = get_bucket_nolock(pool_a, id_a, *pb);
        const pair_t *pa = map_get_ro(*leaf_a->leaf_bucket, pb->key);
        if (!pa) {
            cb(nullptr, pb);
        } else if (pa->value != pb->value) {
            cb(pa, pb);
        }
    }
    emit_subtree_not_in_leaf(pool_a, id_a, lb, true, cb);
}

void Tree::diff_visit(const Tree &other,
        const std::function<void(const pair_t *, const pair_t *)> &cb) const {
    const ItemPool *pa = pool.get();
    const ItemPool *pb = other.pool.get();
    if (pa == pb) {
        auto lock = pa->lock_pool();
        diff_nodes_nolock(pa, root_id, pb, other.root_id, true, cb);
        return;
    }
    if (pa < pb) {
        auto lock_a = pa->lock_pool();
        auto lock_b = pb->lock_pool();
        diff_nodes_nolock(pa, root_id, pb, other.root_id, false, cb);
    } else {
        auto lock_b = pb->lock_pool();
        auto lock_a = pa->lock_pool();
        diff_nodes_nolock(pa, root_id, pb, other.root_id, false, cb);
    }
}

void Tree::difference(Tree &other, Tree &into) {
    // Preserve one-way semantics (this \ other plus differing entries from this).
    // Collect under the pair of pool locks, then insert into `into` without holding
    // three ItemPool locks simultaneously.
    std::vector<pair_t> changed;
    diff_visit(other, [&changed](const pair_t *a, const pair_t * /*b*/) {
        if (a != nullptr) {
            changed.push_back(*a);
        }
    });
    for (pair_t &pair : changed) {
        into.insert_item(pair);
    }
}

pair_list_t::pair_list_t(Tree &tree) : m_allocator(*tree.m_pair_allocator), m_size(0) {}
