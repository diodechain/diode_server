#include "merkletree.hpp"
#include <chrono>
#include <cstdio>
#include <iostream>
#include <map>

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

int main(int argc, char *argv[]) {
    if (argc > 1 && argv[1] == std::string("diffstress")) {
        return test_diff_visit_exact() || test_difference_stress();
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
    if (test_diff_visit_exact()) return 1;
    if (test_difference_stress()) return 1;
    return 0;
}

