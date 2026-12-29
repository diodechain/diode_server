#include "merkletree.hpp"
#include <chrono>
#include <cstdio>
#include <iostream>
#include <map>
#include <thread>

int test0() {
    bits_t bits;

    bits.push_back(true);
    if (bits.byte(0) != 128) {
        std::cout << "test0[1]: bits.value()[0] != 128" << std::endl;
        std::cout << "bits.value()[0]: " << (int)bits.byte(0) << std::endl;
        return 1;
    }
    bits.push_back(true);
    if (bits.byte(0) != 192) {
        std::cout << "test0[2]: bits.value[0] != 192" << std::endl;
        std::cout << "bits.value()[0]: " << (int)bits.byte(0) << std::endl;
        return 1;
    }

    bits.push_back(false);
    if (bits.byte(0) != 192) {
        std::cout << "test0[3]: bits.value[0] != 192" << std::endl;
        std::cout << "bits.value()[0]: " << (int)bits.byte(0) << std::endl;
        return 1;
    }

    bits.push_back(true);
    if (bits.byte(0) != 208) {
        std::cout << "test0[4]: bits.value[0] != 208" << std::endl;
        return 1;
    }

    return 0;
}

int test_assert(Tree &tree, size_t size, std::string ref) {
    if (tree.size() != size) {
        std::cout << "tree.size() != size: " << tree.size() << " != " << size << std::endl;
        return 1;
    }

    auto root_hash = tree.root_hash();
    if (root_hash.hex() != ref) {
        std::cout << "root_hash(" << std::dec << size << ") != ref: " << root_hash.hex() << " != " << ref << std::endl;
        return 1;
    }

    std::cout << "root_hash(" << std::dec << size << ") == ref" << std::endl;
    return 0;
}

std::vector<uint256_t> test_data(int size, const char *format = "!%d!") {
    std::vector<uint256_t> testdata;
    testdata.reserve(size);
    bin_t buffer;

    for (int i = 0; i < size; i++) {
        buffer.resize(128);
        sprintf((char*)buffer.data(), format, i+1);
        auto len = strlen((char*)buffer.data());
        buffer.resize(len);
        uint256_t key = hash(buffer);
        testdata.push_back(key);
    }

    return testdata;
}


int test2(int size, std::string ref) {
    Tree tree;
    auto testdata = test_data(size);

    for (uint256_t &key : testdata) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        tree.insert_item(bkey, key);
    }

    return test_assert(tree, size, ref);
}

int test4(int size) {
    Tree tree;
    auto testdata = test_data(size);

    for (uint256_t &key : testdata) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        tree.insert_item(bkey, key);
    }

    for (uint256_t &key : testdata) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        auto proofs = tree.get_proofs(bkey);
        if (proofs.type > 3) {
            std::cout << "tree.get_proofs(" << key.hex() << ") is empty" << std::endl;
            return 1;
        }
    }

    return 0;
}

int test3(int size, std::string ref, int change_size) {
    Tree tree;
    auto testdata = test_data(size);
    auto changes = test_data(change_size, "x%dx");

    for (uint256_t &key : testdata) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        tree.insert_item(bkey, key);
    }

    for (uint256_t &key : changes) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        tree.insert_item(bkey, key);
    }

    auto root_hash = tree.root_hash();
    if (root_hash.hex() == ref) {
        std::cout << "root_hash + changes(" << std::dec << size << ") == ref" << std::endl;
        return 0;
    }

    if (tree.size() != size_t(size + change_size)) {
        std::cout << "tree.size() != size + change_size: " << tree.size() << " != " << size + change_size << std::endl;
        return 1;
    }

    for (uint256_t &key : changes) {
        auto bkey = bin_t(key.data(), key.data() + 32);
        pair_t* ret = tree.get_item(std::move(bkey));
        if (ret == nullptr || ret->key != bkey) {
            std::cout << "tree.get_item(" << key.hex() << ") != " << key.hex() << std::endl;
            return 1;
        }
        tree.delete_item(bkey);
    }

    return test_assert(tree, size, ref);
}

int bench(int size, std::string ref) {
    auto testdata = test_data(size);

    for (int i = 0; i < 3; i++) {
        auto start = std::chrono::steady_clock::now();
        auto ops = 1000000/size;

        for (int j = 0; j < ops; j++) {
            Tree tree;

            for (uint256_t &key : testdata) {
                auto bkey = bin_t(key.data(), key.data() + 32);
                tree.insert_item(bkey, key);
            }

            auto root_hash = tree.root_hash();
            if (root_hash.hex() != ref) {
                std::cout << "root_hash(" << std::dec << size << ") != ref: " << root_hash.hex() << " != " << ref << std::endl;
                return 1;
            }
        }

        auto end = std::chrono::steady_clock::now();
        auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(end - start);
        std::cout << "Run(" << size << " inserts / " << ops << " ops) " << i << ": " << ms.count() << "ms " << std::endl;
    }

    std::cout << "bench done!" << std::endl;
    return 0;
}

/**
 * Mirrors c_src/nif.cpp merkletree_difference: bidirectional Tree::difference into a third tree.
 * Asserts merged trie size matches the number of keys that differ between a and b.
 */
int test_difference_stress() {
    for (int round = 0; round < 30; round++) {
        char fmt[48];
        std::snprintf(fmt, sizeof fmt, "ds%d_!%%d!", round);
        auto keys = test_data(500, fmt);

        Tree a;
        Tree b;
        const int n_a = 80 + (round % 200);
        const int n_b = n_a + 40 + (round % 100);

        for (int i = 0; i < n_a && i < (int)keys.size(); i++) {
            auto bkey = bin_t(keys[i].data(), keys[i].data() + 32);
            a.insert_item(bkey, keys[i]);
        }
        for (int i = 0; i < n_b && i < (int)keys.size(); i++) {
            uint256_t val = keys[i];
            if (i < n_a && (i % 17 == 0 || i % 31 == 0)) {
                val = keys[(i + 13 + round) % keys.size()];
            }
            auto bkey = bin_t(keys[i].data(), keys[i].data() + 32);
            b.insert_item(bkey, val);
        }

        size_t expected = 0;
        a.each([&](pair_t &p) {
            pair_t *pb = b.get_item(p);
            if (!pb || p.value != pb->value) {
                expected++;
            }
        });
        b.each([&](pair_t &p) {
            pair_t *pa = a.get_item(p);
            if (!pa) {
                expected++;
            }
        });

        Tree merged;
        a.difference(b, merged);
        b.difference(a, merged);

        if (merged.size() != expected) {
            std::cout << "difference_stress: merged.size " << merged.size() << " != expected "
                      << expected << " (round " << round << ")" << std::endl;
            return 1;
        }
    }
    std::cout << "difference_stress ok (30 rounds)" << std::endl;
    return 0;
}

int test_small_key() {
    auto make_bin = [](size_t len, uint8_t seed) {
        bin_t b(len);
        for (size_t i = 0; i < len; i++) {
            b[i] = static_cast<uint8_t>((seed + i * 37) & 0xFF);
        }
        return b;
    };

    const size_t lens[] = {0, 20, 32, 33, 128};
    for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
        size_t len = lens[li];
        bin_t raw = make_bin(len, static_cast<uint8_t>(li + 1));
        SmallKey k1(raw);
        if (k1.size() != len || k1 != raw) {
            std::cout << "test_small_key: ctor mismatch len=" << len << std::endl;
            return 1;
        }
        // Copy ctor
        SmallKey k2(k1);
        if (k2 != k1 || k2.size() != len) {
            std::cout << "test_small_key: copy ctor mismatch len=" << len << std::endl;
            return 1;
        }
        // Move ctor
        SmallKey k3(std::move(k2));
        if (k3 != k1 || k3.size() != len || k2.size() != 0) {
            std::cout << "test_small_key: move ctor mismatch len=" << len << std::endl;
            return 1;
        }
        // Cross-boundary copy/move assign (inline <-> heap)
        SmallKey small(make_bin(20, 99));
        SmallKey big(make_bin(64, 77));
        small = k1;
        big = k1;
        if (small != k1 || big != k1) {
            std::cout << "test_small_key: copy assign mismatch len=" << len << std::endl;
            return 1;
        }
        SmallKey moved_into_big(make_bin(128, 55));
        moved_into_big = std::move(small);
        SmallKey moved_into_small(make_bin(12, 44));
        moved_into_small = std::move(big);
        if (moved_into_big != k1 || moved_into_small != k1) {
            std::cout << "test_small_key: move assign mismatch len=" << len << std::endl;
            return 1;
        }
        // Self-assign
        SmallKey &self_ref = moved_into_big;
        moved_into_big = self_ref;
        if (moved_into_big != k1) {
            std::cout << "test_small_key: self assign mismatch len=" << len << std::endl;
            return 1;
        }
    }

    // Compare ordering across inline/heap boundary
    SmallKey a20(make_bin(20, 1));
    SmallKey a32(make_bin(32, 1));
    SmallKey a33(make_bin(33, 1));
    SmallKey a128(make_bin(128, 1));
    if (!(a20 < a32 && a32 < a33 && a33 < a128 && a128 > a20)) {
        std::cout << "test_small_key: compare order mismatch" << std::endl;
        return 1;
    }

    // Tree insert / get / delete with 33B and 128B heap-backed keys
    Tree tree;
    bin_t k33 = make_bin(33, 10);
    bin_t k128 = make_bin(128, 20);
    uint256_t v33 = hash(k33);
    uint256_t v128 = hash(k128);
    tree.insert_item(k33, v33);
    tree.insert_item(k128, v128);
    if (tree.size() != 2) {
        std::cout << "test_small_key: tree size != 2" << std::endl;
        return 1;
    }
    pair_t *p33 = tree.get_item(bin_t(k33));
    pair_t *p128 = tree.get_item(bin_t(k128));
    if (!p33 || p33->value != v33 || !p128 || p128->value != v128) {
        std::cout << "test_small_key: tree get mismatch" << std::endl;
        return 1;
    }
    tree.delete_item(k33);
    if (tree.size() != 1 || tree.get_item(bin_t(k33)) != nullptr) {
        std::cout << "test_small_key: tree delete mismatch" << std::endl;
        return 1;
    }
    std::cout << "small_key ok" << std::endl;
    return 0;
}

static int verify_diff_visit_exact(const char *label, Tree &a, Tree &b) {
    std::map<bin_t, uint256_t> map_a;
    std::map<bin_t, uint256_t> map_b;
    a.each([&](pair_t &p) { map_a[p.key] = p.value; });
    b.each([&](pair_t &p) { map_b[p.key] = p.value; });

    using SideVal = std::pair<bool, uint256_t>;
    std::map<bin_t, std::pair<SideVal, SideVal>> expected;
    for (auto &kv : map_a) {
        auto it = map_b.find(kv.first);
        if (it == map_b.end()) {
            expected[kv.first] = {{true, kv.second}, {false, uint256_t()}};
        } else if (it->second != kv.second) {
            expected[kv.first] = {{true, kv.second}, {true, it->second}};
        }
    }
    for (auto &kv : map_b) {
        if (map_a.find(kv.first) == map_a.end()) {
            expected[kv.first] = {{false, uint256_t()}, {true, kv.second}};
        }
    }

    std::map<bin_t, std::pair<SideVal, SideVal>> actual;
    int duplicates = 0;
    a.diff_visit(b, [&](const pair_t *pa, const pair_t *pb) {
        const pair_t *kp = pa ? pa : pb;
        if (!actual.emplace(kp->key, std::make_pair(
                pa ? SideVal{true, pa->value} : SideVal{false, uint256_t()},
                pb ? SideVal{true, pb->value} : SideVal{false, uint256_t()})).second) {
            duplicates++;
        }
    });

    if (duplicates != 0) {
        std::cout << "diff_visit_exact[" << label << "]: " << duplicates << " duplicate callbacks" << std::endl;
        return 1;
    }
    if (actual != expected) {
        std::cout << "diff_visit_exact[" << label << "]: actual size " << actual.size()
                  << " != expected size " << expected.size() << std::endl;
        return 1;
    }

    // Also verify one-way Tree::difference contract: only keys in `a` differing from `b`.
    Tree one_way;
    a.difference(b, one_way);
    std::map<bin_t, uint256_t> ow_actual;
    one_way.each([&](pair_t &p) { ow_actual[p.key] = p.value; });
    std::map<bin_t, uint256_t> ow_expected;
    for (auto &kv : expected) {
        if (kv.second.first.first) {
            ow_expected[kv.first] = kv.second.first.second;
        }
    }
    if (ow_actual != ow_expected) {
        std::cout << "diff_one_way[" << label << "]: actual size " << ow_actual.size()
                  << " != expected size " << ow_expected.size() << std::endl;
        return 1;
    }
    return 0;
}

int test_diff_visit_exact() {
    auto keys = test_data(200, "dve_!%d!");
    auto vals = test_data(200, "dvv_!%d!");

    // 1. Cross-pool clean trees (both root_hash()ed) with shared subtrees, edit+revert, and delete-collapse.
    {
        Tree a;
        Tree b;
        for (int i = 0; i < 120; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            a.insert_item(bk, keys[i]);
            b.insert_item(bk, keys[i]);
        }
        // Edit and revert a key in b so subtree stays clean after root_hash
        {
            auto bk = bin_t(keys[5].data(), keys[5].data() + 32);
            b.insert_item(bk, vals[5]);
            b.insert_item(bk, keys[5]);
        }
        // Real modifications and adds/deletes
        {
            auto bk10 = bin_t(keys[10].data(), keys[10].data() + 32);
            b.insert_item(bk10, vals[10]);
            auto bk20 = bin_t(keys[20].data(), keys[20].data() + 32);
            b.delete_item(bk20);
            auto bk150 = bin_t(keys[150].data(), keys[150].data() + 32);
            b.insert_item(bk150, vals[150]);
        }
        (void)a.root_hash();
        (void)b.root_hash();
        if (verify_diff_visit_exact("cross_pool_clean", a, b)) return 1;
        if (verify_diff_visit_exact("cross_pool_clean_rev", b, a)) return 1;
    }

    // 2. Delete-collapse from >16 down to <=16 keys vs clean tree.
    {
        Tree a;
        Tree b;
        for (int i = 0; i < 32; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            a.insert_item(bk, keys[i]);
        }
        for (int i = 0; i < 12; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            b.insert_item(bk, i == 3 ? vals[3] : keys[i]);
        }
        for (int i = 12; i < 32; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            a.delete_item(bk);
        }
        (void)a.root_hash();
        (void)b.root_hash();
        if (verify_diff_visit_exact("delete_collapse_clean", a, b)) return 1;
        if (verify_diff_visit_exact("delete_collapse_clean_rev", b, a)) return 1;
    }

    // 3. Same-pool COW forks with partial mutations and reverts.
    {
        Tree base;
        for (int i = 0; i < 128; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            base.insert_item(bk, keys[i]);
        }
        (void)base.root_hash();
        Tree fork(base);
        {
            auto bk1 = bin_t(keys[1].data(), keys[1].data() + 32);
            fork.insert_item(bk1, vals[1]);
            fork.insert_item(bk1, keys[1]); // revert
            auto bk7 = bin_t(keys[7].data(), keys[7].data() + 32);
            fork.insert_item(bk7, vals[7]);
            auto bk9 = bin_t(keys[9].data(), keys[9].data() + 32);
            fork.delete_item(bk9);
            auto bk180 = bin_t(keys[180].data(), keys[180].data() + 32);
            fork.insert_item(bk180, vals[180]);
        }
        if (verify_diff_visit_exact("cow_fork_dirty", base, fork)) return 1;
        (void)fork.root_hash();
        if (verify_diff_visit_exact("cow_fork_clean", base, fork)) return 1;
        if (verify_diff_visit_exact("cow_fork_clean_rev", fork, base)) return 1;
    }

    // 4. Mixed leaf (<=16) vs internal (>16) and internal vs leaf.
    {
        Tree small;
        Tree big;
        for (int i = 0; i < 10; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            small.insert_item(bk, keys[i]);
        }
        // Small-only keys (not in big)
        for (int i = 180; i < 183; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            small.insert_item(bk, vals[i]);
        }
        for (int i = 0; i < 64; i++) {
            auto bk = bin_t(keys[i].data(), keys[i].data() + 32);
            uint256_t v = (i == 2 || i == 5) ? vals[i] : keys[i];
            big.insert_item(bk, v);
        }
        if (verify_diff_visit_exact("leaf_vs_internal_dirty", small, big)) return 1;
        if (verify_diff_visit_exact("internal_vs_leaf_dirty", big, small)) return 1;
        (void)small.root_hash();
        (void)big.root_hash();
        if (verify_diff_visit_exact("leaf_vs_internal_clean", small, big)) return 1;
        if (verify_diff_visit_exact("internal_vs_leaf_clean", big, small)) return 1;
    }

    std::cout << "diff_visit_exact ok" << std::endl;
    return 0;
}

extern void to_erl(bin_t &binary, bin_t &value);

int test_security_hardening() {
    // 1. Forked tree collapse must not corrupt parent sharing ItemPool
    Tree a;
    std::vector<bin_t> keys;
    for (int i = 0; i < 17; i++) {
        bin_t k(32, 0);
        k[31] = static_cast<uint8_t>(i);
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        a.insert_item(k, v);
        keys.push_back(k);
    }
    uint256_t a_hash_before = a.root_hash();

    Tree b(a);
    b.delete_item(keys[0]);
    uint256_t b_hash = b.root_hash();
    uint256_t a_hash_after = a.root_hash();

    if (a_hash_before != a_hash_after || a.size() != 17 || b.size() != 16) {
        std::cout << "security: forked collapse corrupted parent tree!" << std::endl;
        return 1;
    }

    Tree fresh;
    for (int i = 1; i < 17; i++) {
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        fresh.insert_item(keys[i], v);
    }
    if (b_hash != fresh.root_hash()) {
        std::cout << "security: forked collapsed root mismatch!" << std::endl;
        return 1;
    }

    // 2. bits_t supports 256 bits and rejects bit 257 cleanly
    bits_t bits;
    for (int i = 0; i < 256; i++) {
        bits.push_back((i % 2) == 1);
    }
    bool threw = false;
    try {
        bits.push_back(true);
    } catch (const std::length_error &) {
        threw = true;
    }
    if (!threw) {
        std::cout << "security: bits_t did not reject bit 257!" << std::endl;
        return 1;
    }

    // 3. Long key (>255 bytes) ETF encoding must not truncate length byte
    bin_t out;
    bin_t long_key(300, 0xAB);
    to_erl(out, long_key);
    if (out.size() != 5 + 300 || out[0] != 109 ||
        out[1] != 0 || out[2] != 0 || out[3] != 1 || out[4] != 44) {
        std::cout << "security: to_erl truncated >255-byte key length!" << std::endl;
        return 1;
    }

    // 4. Forked dirty root_hash consistency across sibling forks (concurrent)
    Tree parent;
    for (int i = 0; i < 32; i++) {
        bin_t k(32, 0);
        k[30] = static_cast<uint8_t>(i);
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        parent.insert_item(k, v);
    }
    Tree c1(parent);
    Tree c2(parent);
    uint256_t h1, h2;
    std::thread t1([&]() { h1 = c1.root_hash(); });
    std::thread t2([&]() { h2 = c2.root_hash(); });
    t1.join();
    t2.join();
    if (h1 != h2 || parent.root_hash() != h1) {
        std::cout << "security: concurrent dirty fork root_hash mismatch!" << std::endl;
        return 1;
    }

    // 5. F1 regression: parent destroyed before child collapses internal node (no dangling m_tree UAF)
    Tree *heap_parent = new Tree();
    for (int i = 0; i < 17; i++) {
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        heap_parent->insert_item(keys[i], v);
    }
    Tree orphan(*heap_parent);
    delete heap_parent;
    orphan.delete_item(keys[0]);
    uint256_t orphan_hash = orphan.root_hash();
    if (orphan_hash != fresh.root_hash() || orphan.size() != 16) {
        std::cout << "security: orphan collapse after parent destroy mismatch!" << std::endl;
        return 1;
    }

    // 6. Dirty shared internal node collapsed directly by root_hash() without delete_item on child
    Tree dirty_parent;
    for (int i = 0; i < 17; i++) {
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        dirty_parent.insert_item(keys[i], v);
    }
    dirty_parent.delete_item(keys[0]);
    Tree dirty_child(dirty_parent);
    uint256_t dc_hash = dirty_child.root_hash();
    uint256_t dp_hash = dirty_parent.root_hash();
    if (dc_hash != dp_hash || dc_hash != fresh.root_hash() || dirty_parent.size() != 16 || dirty_child.size() != 16) {
        std::cout << "security: dirty shared collapse mismatch!" << std::endl;
        return 1;
    }

    // 7. bits_t bounds checks (byte(32), bit(-1), bit(256)) and uint256_t::bit(256)
    auto expect_oor = [](auto fn, const char *label) -> bool {
        try {
            fn();
        } catch (const std::out_of_range &) {
            return true;
        }
        std::cout << "security: expected out_of_range for " << label << std::endl;
        return false;
    };
    if (!expect_oor([&]() { (void)bits.byte(32); }, "bits_t::byte(32)")) return 1;
    if (!expect_oor([&]() { (void)bits.bit(-1); }, "bits_t::bit(-1)")) return 1;
    if (!expect_oor([&]() { (void)bits.bit(256); }, "bits_t::bit(256)")) return 1;
    uint256_t u;
    if (!expect_oor([&]() { (void)u.bit(256); }, "uint256_t::bit(256)")) return 1;

    // 8. pair_list_t overflow guards (push_back, push_back_no_delete, insert)
    Tree pl_tree;
    pair_list_t pl(pl_tree);
    pair_t dummy_pair;
    for (int i = 0; i < LEAF_SIZE + 1; i++) {
        pl.push_back(dummy_pair);
    }
    auto expect_len_err = [](auto fn, const char *label) -> bool {
        try {
            fn();
        } catch (const std::length_error &) {
            return true;
        }
        std::cout << "security: expected length_error for " << label << std::endl;
        return false;
    };
    if (!expect_len_err([&]() { pl.push_back(dummy_pair); }, "pair_list_t::push_back")) return 1;
    if (!expect_len_err([&]() { pl.push_back_no_delete(&dummy_pair); }, "pair_list_t::push_back_no_delete")) return 1;
    if (!expect_len_err([&]() { pl.insert(0, dummy_pair); }, "pair_list_t::insert")) return 1;

    // 9. split_node exception cleanup: forcing depth 256 overflow must not leak L/R nodes or double-free
    Tree split_tree;
    Item *root_item = split_tree.pool->get(split_tree.root_id);
    for (int i = 0; i < 256; i++) {
        root_item->prefix.push_back(false);
    }
    for (int i = 0; i < LEAF_SIZE + 1; i++) {
        bin_t k(32, 0);
        k[31] = static_cast<uint8_t>(i);
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        pair_t p(k, v);
        root_item->leaf_bucket->push_back(p);
    }
    size_t live_before = split_tree.pool->live_nodes();
    bool split_threw = false;
    try {
        split_tree.split_node(split_tree.root_id);
    } catch (const std::length_error &) {
        split_threw = true;
    }
    size_t live_after = split_tree.pool->live_nodes();
    if (!split_threw || live_after != live_before) {
        std::cout << "security: split_node cleanup failed (threw=" << split_threw
                  << " live_before=" << live_before << " live_after=" << live_after << ")" << std::endl;
        return 1;
    }

    // 10. F8 regression: insert_item throwing in split_node must roll back the 17th item
    // and never leak unlinked clones on unique OR forked trees.
    Tree rollback_tree;
    Item *rb_root = rollback_tree.pool->get(rollback_tree.root_id);
    for (int i = 0; i < 256; i++) {
        rb_root->prefix.push_back(false);
    }
    for (int i = 0; i < LEAF_SIZE; i++) {
        bin_t k(32, 0);
        k[31] = static_cast<uint8_t>(i);
        uint256_t v;
        v.value[31] = static_cast<uint8_t>(i + 1);
        pair_t p(k, v);
        rb_root->leaf_bucket->push_back(p);
    }
    uint256_t rb_hash_before = rollback_tree.root_hash();
    size_t rb_live_before = rollback_tree.pool->live_nodes();

    bin_t extra_key(32, 0);
    extra_key[31] = static_cast<uint8_t>(LEAF_SIZE);
    uint256_t extra_val;
    extra_val.value[31] = 99;

    // 10a. Unique tree rollback
    bool rb_threw = false;
    try {
        rollback_tree.insert_item(extra_key, extra_val);
    } catch (const std::length_error &) {
        rb_threw = true;
    }
    if (!rb_threw || rollback_tree.size() != LEAF_SIZE ||
        rollback_tree.root_hash() != rb_hash_before ||
        rollback_tree.pool->live_nodes() != rb_live_before) {
        std::cout << "security: unique insert_item rollback failed!" << std::endl;
        return 1;
    }

    // 10b. Forked tree clone cleanup
    Tree rollback_fork(rollback_tree);
    bool fork_threw = false;
    try {
        rollback_fork.insert_item(extra_key, extra_val);
    } catch (const std::length_error &) {
        fork_threw = true;
    }
    if (!fork_threw || rollback_fork.size() != LEAF_SIZE ||
        rollback_tree.size() != LEAF_SIZE ||
        rollback_fork.pool->live_nodes() != rb_live_before) {
        std::cout << "security: forked insert_item clone cleanup failed!" << std::endl;
        return 1;
    }

    // 10c. update_merkle_hash_count clone cleanup when split_node throws on dirty shared leaf
    Item *dp_root = rollback_tree.pool->get(rollback_tree.root_id);
    pair_t extra_pair(extra_key, extra_val);
    dp_root->leaf_bucket->push_back(extra_pair);
    dp_root->dirty = true;
    bool umh_threw = false;
    try {
        rollback_fork.root_hash();
    } catch (const std::length_error &) {
        umh_threw = true;
    }
    if (!umh_threw || rollback_tree.pool->live_nodes() != rb_live_before) {
        std::cout << "security: update_merkle_hash_count clone cleanup failed!" << std::endl;
        return 1;
    }

    std::cout << "security_hardening ok" << std::endl;
    return 0;
}

int test_preallocator_stripes() {
    Tree tree;
    struct Dummy {
        size_t value;
        explicit Dummy(Tree &) : value(42) {}
    };
    PreAllocator<Dummy> alloc(tree);
    constexpr size_t total = MERKLE_STRIPE_SIZE * 4 + 3;
    std::vector<Dummy *> items;
    items.reserve(total);
    for (size_t i = 0; i < total; i++) {
        Dummy *d = alloc.new_item();
        d->value = i + 1;
        items.push_back(d);
    }
    // Destroy the back half and verify LIFO reuse from m_backbuffer.
    size_t half = total / 2;
    std::vector<Dummy *> freed;
    for (size_t i = half; i < total; i++) {
        freed.push_back(items[i]);
        alloc.destroy_item(items[i]);
    }
    for (size_t i = freed.size(); i > 0; i--) {
        Dummy *reused = alloc.new_item();
        if (reused != freed[i - 1]) {
            std::cout << "test_preallocator_stripes: expected LIFO reuse" << std::endl;
            return 1;
        }
    }
    // Allocate extra items to force additional stripe growth after reuse.
    for (size_t i = 0; i < MERKLE_STRIPE_SIZE * 2; i++) {
        Dummy *d = alloc.new_item();
        d->value = 1000 + i;
    }
    std::cout << "preallocator_stripes ok" << std::endl;
    return 0;
}

int main(int argc, char *argv[]) {
    if (argc > 1 && argv[1] == std::string("diffstress")) {
        return test_diff_visit_exact() || test_difference_stress();
    }
    if (argc > 1 && argv[1] == std::string("security")) {
        return test_security_hardening();
    }

    if (argc > 1 && argv[1] == std::string("bench")) {
        // bench(10000, "0x96c2b5d03aa8e52230e74d9a08359c38c7608e5d9aba18773f3c90baf3806ccb");
        bench(2, "0x11a6cda360858987ff9def01a2f8ab3dd66013a871a1e51c7c64ffadee460e15");
        bench(100, "0x784330a04291e879b7893ce55534d390931e6047bdf8b7fdc56e0d0f8a5b4c52");
        bench(100000, "0x3b99d56aa16278d50e85a8ea0939e62180c4f0305b773775f1844c3303a41897");
        return 0;
    }

    if (test0()) return 1;
    if (test2(0, "0x438a90405daa876539082cd0baf6cddaa3bf880f1c8af0c0381f0042db93088a")) return 1;
    if (test2(16, "0x9fec182245843e74cfa3f567d3b4aa050f7f7c632170bc2f5e7d3f98d6d0894c")) return 1;
    if (test2(20, "0x946d279e3fb07bd2824981c07a04889487c878d6b57a2edef69546ecf3a7b00d")) return 1;
    if (test2(128, "0x4366a22bf46f821e5693d1835f0a863415d23910f9cffa54a65776f1b79ea8ae")) return 1;
    if (test2(1024, "0xcad280c10f8529ad36bce8e3b03a464987c6d4286c21bfcba0a76acd237e9025")) return 1;
    if (test3(1024, "0xcad280c10f8529ad36bce8e3b03a464987c6d4286c21bfcba0a76acd237e9025", 18)) return 1;
    if (test3(1024, "0xcad280c10f8529ad36bce8e3b03a464987c6d4286c21bfcba0a76acd237e9025", 128)) return 1;
    if (test3(1024, "0xcad280c10f8529ad36bce8e3b03a464987c6d4286c21bfcba0a76acd237e9025", 129)) return 1;
    if (test3(1025, "0x23afa4dc1f603f310cda771d74b8ed1e52fb9ab244df44eea057a202f774bb62", 129)) return 1;
    if (test3(1024, "0xcad280c10f8529ad36bce8e3b03a464987c6d4286c21bfcba0a76acd237e9025", 512)) return 1;
    if (test2(1000000, "0x3f7fc2e10181d3936167cf16dbb8efd40f9d8703402c630a95eb1182bd0dcc70")) return 1;
    if (test4(1024)) return 1;
    if (test_small_key()) return 1;
    if (test_diff_visit_exact()) return 1;
    if (test_preallocator_stripes()) return 1;
    if (test_difference_stress()) return 1;
    if (test_security_hardening()) return 1;
    return 0;
}

