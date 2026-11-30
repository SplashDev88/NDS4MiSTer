// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "NDS4MiSTer_FastDivide.h"
#include <cstdint>

namespace melonDS
{

// A clipped edge shares one denominator across up to eight attributes. Keep
// its reciprocal as a 32-bit mantissa with a shared binary scale, rather than
// converting every 64-bit attribute product to VFP. Attribute products retain
// all 64 bits; only the reciprocal is approximated, then corrected exactly.
class NDS4MiSTerGXSharedExponentDivider
{
public:
    explicit NDS4MiSTerGXSharedExponentDivider(std::int32_t denominator) noexcept
        : Denominator(denominator),
          Magnitude(denominator < 0
              ? static_cast<std::uint32_t>(
                    -static_cast<std::int64_t>(denominator))
              : static_cast<std::uint32_t>(denominator))
    {
        // ClipSegment resolves wrapped zero distances before constructing us.
        // Keep zero defined defensively, including the otherwise invalid CLZ.
        if (Magnitude == 0) return;
        Shift = 31u - static_cast<std::uint32_t>(__builtin_clz(Magnitude));
        if ((Magnitude & (Magnitude - 1u)) == 0) return;

        const std::uint32_t normalized = Magnitude << (31u - Shift);
        // One floating-point setup operation per EDGE, shared by all attributes.
        // Binary64 represents normalized and 2^63 exactly. Its quotient is
        // within one integer of the true 32-bit reciprocal; correct it before
        // entering the integer-only per-attribute loop. Integer Newton setup
        // costs more on Cortex-A9, especially for three-coordinate box tests.
        constexpr std::uint64_t scale = std::uint64_t{1} << 63;
        std::uint32_t reciprocal = static_cast<std::uint32_t>(
            9223372036854775808.0 / static_cast<double>(normalized));
        const std::uint64_t product =
            static_cast<std::uint64_t>(normalized) * reciprocal;
        if (product > scale) --reciprocal;
        else if (scale - product >= normalized) ++reciprocal;
        Reciprocal = reciprocal; // floor(2^(32 + Shift) / Magnitude)
    }

    std::int32_t divide(std::int64_t numerator) const noexcept
    {
        const bool negative = (numerator < 0) != (Denominator < 0);
        const std::uint64_t magnitude = numerator < 0
            ? static_cast<std::uint64_t>(-(numerator + 1)) + 1
            : static_cast<std::uint64_t>(numerator);
        if (Magnitude == 0) return 0;
        std::uint32_t quotient;
        if (Reciprocal == 0) // Power-of-two denominator, including +/-1.
        {
            quotient = static_cast<std::uint32_t>(magnitude >> Shift);
        }
        else
        {
            // A difference between s32 endpoints can use all 32 unsigned
            // bits. Retain general division only beyond that range.
            if (__builtin_expect((magnitude >> 32) >= Magnitude, false))
                return static_cast<std::int32_t>(numerator / Denominator);

            const std::uint64_t scaled = MultiplyHigh32(magnitude, Reciprocal);
            // A non-power-of-two s32 magnitude has Shift in 1..30. Spell out
            // the two-word shift so ARM need not handle shifts >=32 here.
            quotient = (static_cast<std::uint32_t>(scaled) >> Shift) |
                (static_cast<std::uint32_t>(scaled >> 32) << (32u - Shift));
            // Rounding the reciprocal down underestimates a u32 quotient by
            // at most two: magnitude / 2^(32 + Shift) < 2. Correct against
            // the original product, never against normalized attributes.
            std::uint64_t remainder = magnitude -
                static_cast<std::uint64_t>(quotient) * Magnitude;
            if (remainder >= Magnitude)
            {
                ++quotient;
                remainder -= Magnitude;
                quotient += remainder >= Magnitude;
            }
        }
        return static_cast<std::int32_t>(negative ? 0u - quotient : quotient);
    }

private:
    // floor(a*b/2^32), using two 32x32 multiplies available on Cortex-A9.
    // No ARM __int128 or 64x64 multiply helper is required.
    static std::uint64_t MultiplyHigh32(
        std::uint64_t a, std::uint32_t b) noexcept
    {
        return (a >> 32) * b +
            ((static_cast<std::uint64_t>(static_cast<std::uint32_t>(a)) * b)
                >> 32);
    }

    std::int32_t Denominator;
    std::uint32_t Magnitude;
    std::uint32_t Shift = 0;
    std::uint32_t Reciprocal = 0;
};

} // namespace melonDS
