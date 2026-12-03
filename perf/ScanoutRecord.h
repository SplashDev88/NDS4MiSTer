// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <array>
#include <cstdint>
#include <stdexcept>

namespace nds4mister::perf {
constexpr std::size_t ScanoutRingOffset=0x1000, ScanoutSlots=512, ScanoutRecordBytes=64;
constexpr std::size_t ScanoutMappingBytes=ScanoutRingOffset+ScanoutSlots*ScanoutRecordBytes;
struct ScanoutRecord {
    std::uint32_t session, sequence;
    std::uint64_t cycles, top_crc, bottom_crc;
    std::uint32_t top_pixels, bottom_pixels, invalid_pixels, dropped;
    std::uint16_t metadata;
    bool protocol_error;
};
// A stable commit must be read before and after the fourteen payload words.
// Zero or changing commits mean "retry", never a partly valid frame.
inline bool decode_scanout(const std::array<std::uint32_t,14>& words,
                           std::uint64_t before, std::uint64_t after,
                           std::uint32_t session, std::size_t slot,
                           ScanoutRecord& result) {
    if(before!=after || !std::uint32_t(before) || (before>>32)!=session) return false;
    if((words[1]>>16)!=0xc301 || words[0]!=std::uint32_t(before) ||
       words[0]%ScanoutSlots!=slot || words[13] || words[12]>1)
        throw std::runtime_error("malformed committed scanout record");
    const auto u64=[&](std::size_t offset) {
        return std::uint64_t(words[offset]) | (std::uint64_t(words[offset+1])<<32);
    };
    result={session,words[0],u64(2),u64(4),u64(6),words[8],words[9],words[10],words[11],
            std::uint16_t(words[1]),bool(words[12])};
    return true;
}
} // namespace nds4mister::perf
