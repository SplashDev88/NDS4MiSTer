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
