#ifndef PREALLOCATOR_HPP
#define PREALLOCATOR_HPP

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <new>
#include <vector>

class Tree;

#ifndef MERKLE_STRIPE_SIZE
#define MERKLE_STRIPE_SIZE 8
#endif

template<typename T>
class PreAllocator {
    static constexpr size_t STRIPE_SIZE = MERKLE_STRIPE_SIZE;
    Tree &m_tree;
    mutable std::recursive_mutex mtx;
    std::vector<uint8_t*> m_stripes;
    size_t m_item_count;
    std::vector<T*> m_backbuffer;

public:
    PreAllocator(Tree &tree) : m_tree(tree), m_item_count(0) { }
    ~PreAllocator() {
        std::lock_guard<std::recursive_mutex> lock(mtx);
        for (uint8_t *stripe : m_stripes) {
            auto len = std::min(STRIPE_SIZE, m_item_count);
            for (size_t i = 0; i < len; i++) {
                T* item = reinterpret_cast<T*>(&stripe[i * sizeof(T)]);
                item->~T();
            }
            m_item_count -= len;
            std::free(stripe);
        }
    }

    T* new_item() {
        std::lock_guard<std::recursive_mutex> lock(mtx);
        if (!m_backbuffer.empty()) {
            T* item = m_backbuffer.back();
            m_backbuffer.pop_back();
            return item;
        }

        if (m_item_count + 1 > m_stripes.size() * STRIPE_SIZE) {
            uint8_t *block = static_cast<uint8_t *>(std::malloc(STRIPE_SIZE * sizeof(T)));
            if (!block) {
                throw std::bad_alloc();
            }
            try {
                m_stripes.push_back(block);
            } catch (...) {
                std::free(block);
                throw;
            }
        }

        T* item = reinterpret_cast<T*>(&m_stripes.back()[(m_item_count % STRIPE_SIZE) * sizeof(T)]);
        m_item_count++;
        return new (item) T(m_tree);
    }

    void destroy_item(T* item) {
        std::lock_guard<std::recursive_mutex> lock(mtx);
        item->~T();
        new (item) T(m_tree);
        try {
            m_backbuffer.push_back(item);
        } catch (...) {
            // Never throw out of destructors; item stays validly constructed
            // in m_stripes and will be destroyed by ~PreAllocator().
        }
    }
};

#endif