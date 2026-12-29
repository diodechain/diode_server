#include "merkletree.hpp"
#include <chrono>
#include <cstdio>
#include <iostream>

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

int main(int argc, char *argv[]) {
    if (argc > 1 && argv[1] == std::string("diffstress")) {
        return test_difference_stress();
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
    if (test_difference_stress()) return 1;
    return 0;
}

