// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "types.h"
#include <array>
#include <cstring>

namespace melonDS {
class NDS4MiSTerBoxHistory {
public:
    template<typename Compute>
    bool result(const s32* matrix, const void* params, bool farClip, Compute compute)
    {
        // A scene often tests the same actors in draw order each frame.
        // Start with the entry after the last hit and compare all inputs.
        for (unsigned distance = 0; distance < size_; ++distance) {
            unsigned index = next_ + distance;
            if (index >= size_) index -= size_;
            const Entry& entry = entries_[index];
            if (entry.farClip == farClip && entry.matrix[12] == matrix[12] &&
                std::memcmp(entry.params.data(), params, sizeof(entry.params)) == 0 &&
                std::memcmp(entry.matrix.data(), matrix, sizeof(entry.matrix)) == 0) {
                next_ = index + 1 == size_ ? 0 : index + 1;
                return entry.visible;
            }
        }
        const bool visible = compute();
        const unsigned index = size_ < entries_.size() ? size_++ : replace_;
        Entry& entry = entries_[index];
        std::memcpy(entry.matrix.data(), matrix, sizeof(entry.matrix));
        std::memcpy(entry.params.data(), params, sizeof(entry.params));
        entry.farClip = farClip;
        entry.visible = visible;
        replace_ = (index + 1) % entries_.size();
        next_ = index + 1 == size_ ? 0 : index + 1;
        return visible;
    }
private:
    struct Entry {
        std::array<s32,16> matrix;
        std::array<u32,3> params;
        bool farClip, visible;
    };
    std::array<Entry,16> entries_;
    unsigned size_ = 0, next_ = 0, replace_ = 0;
};
}
