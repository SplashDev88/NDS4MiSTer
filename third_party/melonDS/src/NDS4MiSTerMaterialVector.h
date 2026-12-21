// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstdint>
namespace melonDS {
inline bool ResolveMaterialVector(bool enabled, const std::int32_t* args,
                                  const std::int32_t* direction, std::int32_t* result)
{
    if (!enabled || static_cast<std::uint32_t>(args[0]) != 0x4e335600u) return false;
    for (unsigned i = 1; i < 9; ++i)
        if (static_cast<std::uint32_t>(args[i]) != 0x4e335600u + i) return false;
    for (unsigned row = 0; row < 3; ++row)
        for (unsigned col = 0; col < 3; ++col)
            result[row * 3 + col] = direction[row * 4 + col];
    return true;
}
}

namespace melonDS {
// A prepared NSMB map can request the hammer transform using slot 3
// and the current inverse view. Resolve both position and lighting from
// the same matrix, with the game's signed 20.12 truncation at each step.
inline bool ResolveMapHand(bool enabled, std::int32_t* args, const std::int32_t* slot)
{
    if (!enabled || args[0] != 0x4e485233 || args[1] || args[2]) return false;
    std::int32_t result[12];
    for (unsigned j=0; j<3; ++j) {
        std::int64_t v[4];
        for (unsigned i=0; i<4; ++i) {
            const auto* m = slot+4*i;
            v[i] = (std::int64_t(m[0])*(j==0 ? 4096 : 0) +
                    std::int64_t(m[1])*args[3+j] + std::int64_t(m[2])*args[6+j]) >> 12;
        }
        result[j] = static_cast<std::int32_t>(-v[0]);
        result[3+j] = static_cast<std::int32_t>(-v[2]);
        result[6+j] = static_cast<std::int32_t>(-v[1]);
        result[9+j] = static_cast<std::int32_t>(v[3]+args[9+j]-5*v[2]);
    }
    for (unsigned i=0; i<12; ++i) args[i]=result[i];
    return true;
}
}
