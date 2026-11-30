// SPDX-License-Identifier: GPL-3.0-or-later
#include "NDS4MiSTer_GXClipMath.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <limits>

namespace {
std::uint64_t checks = 0;
void check(const melonDS::NDS4MiSTerGXSharedExponentDivider& divider,
           std::int64_t n, std::int32_t d)
{
    const auto expected = d == 0 ? 0 :
        (n == INT64_MIN && d == -1) ? 0 : static_cast<std::int32_t>(n / d);
    const auto actual = divider.divide(n);
    ++checks;
    if (actual != expected)
    {
        std::fprintf(stderr, "FAIL n=%lld d=%d expected=%d actual=%d\n",
            static_cast<long long>(n), d, expected, actual);
        std::exit(1);
    }
}

void denominator(std::int32_t d)
{
    const melonDS::NDS4MiSTerGXSharedExponentDivider divider(d);
    const std::uint32_t magnitude = d < 0 ? -std::int64_t(d) : d;
    if (!magnitude) { check(divider, 0, d); check(divider, INT64_MAX, d); return; }
    // Quotient transitions stress reciprocal rounding, signed truncation and
    // the full unsigned difference between two signed attribute endpoints.
    for (std::uint32_t q : {0u, 1u, 255u, 16384u, 0x7fffffffu, 0x80000000u, 0xffffffffu})
    {
        const std::int64_t base = std::uint64_t(q) * magnitude;
        for (const auto n : {base, base + (magnitude - 1)})
        {
            check(divider, n, d);
            check(divider, -n, d);
        }
        if (base) { check(divider, base - 1, d); check(divider, 1 - base, d); }
    }
    // Also check the fallback beyond a u32 quotient and INT64_MIN's magnitude.
    check(divider, INT64_MIN, d);
    check(divider, INT64_MAX, d);
}
}

int main()
{
    denominator(0);
    // Every small denominator, with both signs and all power-of-two cases.
    for (std::int32_t d = 1; d < 65536; ++d) { denominator(d); denominator(-d); }
    // Every normalized table bucket at each scale, including either edge and
    // the final bucket (1024 reciprocal), without relying on random coverage.
    for (unsigned shift = 0; shift <= 22; ++shift)
        for (std::uint64_t bucket = 512; bucket <= 1023; ++bucket)
            for (const auto d : {bucket << shift, (bucket << shift) + 1,
                                 ((bucket + 1) << shift) - 1})
                if (d <= INT32_MAX) { denominator(d); denominator(-std::int32_t(d)); }
    denominator(INT32_MIN);
    denominator(INT32_MAX);
    denominator(-INT32_MAX);

    std::uint32_t state = 0x18454a37u;
    const auto random = [&]() {
        state ^= state << 13; state ^= state >> 17; state ^= state << 5;
        return state;
    };
    for (unsigned i = 0; i < 1000000; ++i)
    {
        auto d = static_cast<std::int32_t>(random());
        if (!d) d = 1;
        const melonDS::NDS4MiSTerGXSharedExponentDivider divider(d);
        const std::int64_t a = static_cast<std::int32_t>(random());
        const std::int64_t b = static_cast<std::int32_t>(random());
        check(divider, a * b, d);
        // Actual interpolation: retain a full 33-bit endpoint difference,
        // multiply by a signed plane-distance numerator and divide once.
        const std::int64_t delta = a - b;
        const auto factor = static_cast<std::int32_t>(random());
        check(divider, delta * factor, d);
    }
    std::printf("PASS: shared-exponent clip divider %llu signed-division oracle cases\n",
                static_cast<unsigned long long>(checks));
}
