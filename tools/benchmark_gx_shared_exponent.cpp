// SPDX-License-Identifier: GPL-3.0-or-later
// Compare the previous VFP divider with the shared integer reciprocal, including
// setup and all attribute divisions. Synthetic CPU timings are not game FPS.
#include "NDS4MiSTer_GXClipMath.h"
#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

namespace {
// Frozen pre-change implementation from c9c128d, retained only as a benchmark.
class LegacyClipDivider
{
public:
    explicit LegacyClipDivider(std::int32_t denominator) noexcept
        : Denominator(denominator),
          Magnitude(denominator < 0
              ? static_cast<std::uint32_t>(
                    -static_cast<std::int64_t>(denominator))
              : static_cast<std::uint32_t>(denominator)),
          Reciprocal(1.0 / static_cast<double>(Magnitude))
    {
    }

    std::int32_t divide(std::int64_t numerator) const noexcept
    {
        const bool negative = (numerator < 0) != (Denominator < 0);
        const std::uint64_t magnitude = numerator < 0
            ? static_cast<std::uint64_t>(-(numerator + 1)) + 1
            : static_cast<std::uint64_t>(numerator);
        const double magnitudeAsDouble =
            static_cast<double>(static_cast<std::uint32_t>(magnitude >> 32)) *
                4294967296.0 +
            static_cast<double>(static_cast<std::uint32_t>(magnitude));
        const double estimate = magnitudeAsDouble * Reciprocal;

        // Valid clipped interpolation is bounded by its two s32 endpoints.
        // Retain the original general operation for malformed state outside
        // that architectural range.
        if (estimate > 2147483648.0)
            return static_cast<std::int32_t>(numerator / Denominator);

        std::uint32_t quotient = static_cast<std::uint32_t>(estimate);
        std::uint64_t product =
            static_cast<std::uint64_t>(quotient) * Magnitude;
        while (product > magnitude)
        {
            --quotient;
            product -= Magnitude;
        }
        while (magnitude - product >= Magnitude)
        {
            ++quotient;
            product += Magnitude;
        }
        const std::int64_t signedQuotient = negative
            ? -static_cast<std::int64_t>(quotient)
            : static_cast<std::int64_t>(quotient);
        return static_cast<std::int32_t>(signedQuotient);
    }

private:
    std::int32_t Denominator;
    std::uint32_t Magnitude;
    double Reciprocal;
};

struct Edge { std::int32_t denominator; std::array<std::int64_t, 8> numerators; };
constexpr unsigned Count = 8192, Passes = 32;
std::array<Edge, Count> edges;
volatile std::uint64_t sink;

extern "C" __attribute__((noinline)) std::uint32_t oldClip(const Edge& edge, unsigned attributes)
{
    const LegacyClipDivider divider(edge.denominator);
    std::uint32_t sum = 0;
    for (unsigned i = 0; i < attributes; ++i) sum += divider.divide(edge.numerators[i]);
    return sum;
}
extern "C" __attribute__((noinline)) std::uint32_t sharedClip(const Edge& edge, unsigned attributes)
{
    const melonDS::NDS4MiSTerGXSharedExponentDivider divider(edge.denominator);
    std::uint32_t sum = 0;
    for (unsigned i = 0; i < attributes; ++i) sum += divider.divide(edge.numerators[i]);
    return sum;
}
// Expose the per-attribute hot path separately for ARM disassembly checks.
extern "C" __attribute__((noinline)) std::int32_t sharedAttribute(
    const melonDS::NDS4MiSTerGXSharedExponentDivider& divider, std::int64_t numerator)
{
    return divider.divide(numerator);
}

template<typename F> std::uint64_t measure(F fn, unsigned attributes)
{
    std::uint64_t sum = 0;
    const auto start = std::chrono::steady_clock::now();
    for (unsigned pass = 0; pass < Passes; ++pass)
        for (const auto& edge : edges) sum += fn(edge, attributes);
    sink = sum;
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - start).count();
}
}
int main()
{
    std::uint32_t state = 0x48a19837u;
    const auto random = [&]() { state ^= state << 13; state ^= state >> 17;
                                state ^= state << 5; return state; };
    for (const auto bits : {12u, 24u, 31u})
    {
        for (auto& edge : edges)
        {
            const std::uint32_t magnitude = 1 + (random() & ((1u << bits) - 2u));
            edge.denominator = random() & 1 ? magnitude : -std::int32_t(magnitude);
            const std::int64_t factor = random() % magnitude;
            for (unsigned i = 0; i < 8; ++i)
            {
                // Position, color and texture endpoint differences. Keep the
                // ordinary benchmark in the legacy s32 interpolation range.
                const unsigned attributeBits = i < 3 ? bits - 1 : i < 6 ? 21 : 16;
                const std::int64_t delta = std::int64_t(random() & ((1u << attributeBits) - 1)) -
                                          (std::int64_t{1} << (attributeBits - 1));
                edge.numerators[i] = delta * factor;
            }
        }
        for (unsigned attributes : {3u, 8u})
        {
            for (const auto& edge : edges)
            {
                std::uint32_t expected = 0;
                for (unsigned i = 0; i < attributes; ++i)
                    expected += std::int32_t(edge.numerators[i] / edge.denominator);
                if (oldClip(edge, attributes) != expected || sharedClip(edge, attributes) != expected)
                    return 1;
            }
            measure(oldClip, attributes); const auto oldSum = sink;
            measure(sharedClip, attributes); if (sink != oldSum) return 2;
            std::array<std::uint64_t, 7> oldTimes{}, sharedTimes{};
            for (unsigned trial = 0; trial < 7; ++trial)
            {
                if (trial & 1) {
                    sharedTimes[trial] = measure(sharedClip, attributes);
                    oldTimes[trial] = measure(oldClip, attributes);
                } else {
                    oldTimes[trial] = measure(oldClip, attributes);
                    sharedTimes[trial] = measure(sharedClip, attributes);
                }
            }
            std::sort(oldTimes.begin(), oldTimes.end());
            std::sort(sharedTimes.begin(), sharedTimes.end());
            std::printf("clip_group bits=%u attributes=%u groups=%u old_median_ns=%llu shared_median_ns=%llu speedup=%.3f checksum=%llu\n",
                bits, attributes, Count * Passes,
                static_cast<unsigned long long>(oldTimes[3]),
                static_cast<unsigned long long>(sharedTimes[3]),
                double(oldTimes[3]) / sharedTimes[3], static_cast<unsigned long long>(sink));
        }
    }
}
