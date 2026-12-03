// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "replay/Hybrid3DFramePacket.h"
#include <array>
#include <cstdint>

namespace nds4mister::replay {
// Private, opt-in AMCE display shortcut. The observed racing update is a full
// 1 KiB OAM upload followed by eight affine words, two unchanged DISPCNT writes
// and BLDCNT/BLDALPHA. Only complete matching updates become visible at blank.
// Guest execution and FPGA registers are unaffected; no picture is fabricated.
class MkdsBUpdateBatch {
    using Record = h3d::frame_packet::Record;
    static constexpr unsigned Count = 267;
    std::array<Record, Count> pending_{}, ready_{};
    unsigned size_ = 0, age_ = 0;
    bool ready_valid_ = false;
    static bool expected(const Record& r, unsigned i) {
        const auto address = i < 256 ? 0x07000400u + 4u * i :
            i < 264 ? 0x04001020u + 4u * (i - 256) :
            i < 266 ? 0x04001000u : 0x04001050u;
        const auto metadata = i < 256 ? 0x000f0207u : 0x000f0205u;
        return (r.metadata & 0x000fffffu) == metadata &&
            r.address_or_aux == address && !(r.data >> 32) &&
            (i < 264 || i >= 266 || r.data == RaceDisplay);
    }
public:
    static constexpr std::uint32_t RaceDisplay = 0x40011c05u;
    std::uint64_t completed = 0, committed = 0, coalesced = 0, fallbacks = 0;
    static bool selected(const Record& r) {
        const auto kind = r.metadata & 255u;
        return (kind == 7 && r.address_or_aux >= 0x07000400u &&
                r.address_or_aux < 0x07000800u) ||
            (kind == 5 && r.address_or_aux >= 0x04001000u &&
                r.address_or_aux < 0x04001070u);
    }
    template<class Apply> bool commit(Apply&& apply) {
        if (!ready_valid_) return true;
        ready_valid_ = false;
        for (const auto& r : ready_) if (!apply(r)) return false;
        ++committed;
        return true;
    }
    template<class Apply> bool flush(Apply&& apply) {
        if (!commit(apply)) return false;
        if (size_) {
            ++fallbacks;
            const auto count = size_;
            size_ = age_ = 0;
            for (unsigned i = 0; i < count; ++i)
                if (!apply(pending_[i])) return false;
        }
        return true;
    }
    template<class Apply> bool blank(Apply&& apply) {
        if (!commit(apply)) return false;
        // A known upload spans only a few lines, sometimes across line zero.
        // Never retain an incomplete/unrecognized update indefinitely.
        if (size_ && ++age_ > 1) return flush(apply);
        return true;
    }
    template<class Apply> bool write(const Record& r, bool race, unsigned line, Apply&& apply) {
        if (!size_ && (!race || !expected(r, 0))) {
            if (!flush(apply)) return false;
            return apply(r);
        }
        if (!expected(r, size_)) {
            if (!flush(apply)) return false;
            return apply(r);
        }
        pending_[size_++] = r;
        if (size_ == Count) {
            if (ready_valid_) ++coalesced;
            ready_ = pending_;
            ready_valid_ = true;
            size_ = age_ = 0;
            ++completed;
            // Line 262 already primes sprites for line zero; late completion
            // waits for the next blank rather than mixing two OAM generations.
            if (line >= 192 && line < 262) return commit(apply);
        }
        return true;
    }
};
} // namespace nds4mister::replay
