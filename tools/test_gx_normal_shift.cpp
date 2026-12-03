// SPDX-License-Identifier: GPL-3.0-only
#include "NDS4MiSTer_GXClipMath.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <limits>

bool check(std::array<std::int64_t, 3> values)
{
    auto reference = values;
    unsigned expected = 0;
    while (((reference[0] >> 31) ^ (reference[0] >> 63)) ||
           ((reference[1] >> 31) ^ (reference[1] >> 63)) ||
           ((reference[2] >> 31) ^ (reference[2] >> 63))) {
        for (auto& value : reference) value >>= 4;
        expected += 4;
    }
    const auto shift = melonDS::NDS4MiSTerGXNormalShift(values[0], values[1], values[2]);
    for (unsigned i = 0; i < 3; ++i)
        if (shift != expected || (values[i] >> shift) != reference[i]) return false;
    return true;
}

int main()
{
    unsigned count = 0;
    for (unsigned bit = 0; bit < 63; ++bit)
    for (int delta = -1; delta <= 1; ++delta)
    for (unsigned lane = 0; lane < 3; ++lane) {
        const auto value = (std::int64_t{1} << bit) + delta;
        for (int sign : {-1, 1}) {
            std::array<std::int64_t, 3> values = {-17, 0, 18};
            values[lane] = value * sign;
            if (!check(values)) return 1;
            ++count;
        }
    }
    if (!check({std::numeric_limits<std::int64_t>::min(), 0, std::numeric_limits<std::int64_t>::max()})) return 1;
    std::uint64_t state = 0xa75d98b3ca1245f1ull;
    const auto next = [&]() { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return static_cast<std::int64_t>(state); };
    for (unsigned i = 0; i < 1000000; ++i) {
        if (!check({next(), next(), next()})) return 1;
        ++count;
    }
    std::printf("GX_NORMAL_SHIFT_PASS cases=%u\n", count + 1);
}
