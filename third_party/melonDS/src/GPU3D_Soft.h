/*
    Copyright 2016-2026 melonDS team

    This file is part of melonDS.

    melonDS is free software: you can redistribute it and/or modify it under
    the terms of the GNU General Public License as published by the Free
    Software Foundation, either version 3 of the License, or (at your option)
    any later version.

    melonDS is distributed in the hope that it will be useful, but WITHOUT ANY
    WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
    FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.

    You should have received a copy of the GNU General Public License along
    with melonDS. If not, see http://www.gnu.org/licenses/.
*/

#pragma once

#include "GPU.h"
#include "GPU3D.h"
#include "GPU3D_Texcache.h"
#include "NDS4MiSTer_FastDivide.h"
#include "Platform.h"
#include "../../../tools/fpga3d/transport.h"
#include "../../../tools/fpga3d/compact_producer.h"
#include "../../../src/common/GraphicsControl.h"
#include <algorithm>
#include <thread>
#include <atomic>
#if defined(__arm__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

namespace fpga3d { struct CompactRenderer; }

namespace melonDS
{

// All zero entries guarantee zero fog density for every depth and shift.
[[gnu::always_inline, gnu::hot]] inline bool NDS4MiSTerFogDensityTableIsZero(const u8* table)
{
#if defined(__arm__) && defined(__ARM_NEON)
    const auto bits = vreinterpretq_u32_u8(vorrq_u8(
        vld1q_u8(table), vld1q_u8(table + 16)));
    const auto pair = vorr_u32(vget_low_u32(bits), vget_high_u32(bits));
    return (vget_lane_u32(pair, 0) | vget_lane_u32(pair, 1) |
            table[32] | table[33]) == 0;
#else
    return std::all_of(table, table + 34, [](u8 value) { return value == 0; });
#endif
}

[[gnu::always_inline, gnu::hot]] inline void NDS4MiSTerApplyZeroFogScanline(
    u32* colors, const u32* attributes, u32 layerOffset,
    bool lowerLayer, u32 count)
{
    // Density zero leaves channel values unchanged, but the ordinary fog
    // equations still discard unused bits in every fog-enabled pixel.
    constexpr u32 ChannelMask = 0x1f3f3f3fu;
    u32 x = 0;
#if defined(__arm__) && defined(__ARM_NEON)
    const auto fog = vdupq_n_u32(1u << 15);
    const auto edge = vdupq_n_u32(0xFu);
    const auto invalid = vdupq_n_u32(~ChannelMask);
    for (; x + 4 <= count; x += 4)
    {
        const auto attrs = vld1q_u32(attributes + x);
        const auto clear = vandq_u32(vtstq_u32(attrs, fog), invalid);
        vst1q_u32(colors + x, vbicq_u32(vld1q_u32(colors + x), clear));
        if (lowerLayer)
        {
            const auto bottomAttrs = vld1q_u32(attributes + layerOffset + x);
            const auto selected = vandq_u32(vtstq_u32(attrs, edge),
                vtstq_u32(bottomAttrs, fog));
            u32* bottom = colors + layerOffset + x;
            vst1q_u32(bottom, vbicq_u32(vld1q_u32(bottom),
                vandq_u32(selected, invalid)));
        }
    }
#endif
    for (; x < count; ++x)
    {
        const u32 attr = attributes[x];
        if (attr & (1u << 15)) colors[x] &= ChannelMask;
        if (lowerLayer && (attr & 0xFu) &&
            (attributes[layerOffset + x] & (1u << 15)))
            colors[layerOffset + x] &= ChannelMask;
    }
}


// One exact DS linear color recurrence. A descending span rounds toward its
// lower endpoint, so its initial numerator includes width-1. Advancing every
// pixel also keeps clipped or depth-rejected pixels in the same sequence.
class NDS4MiSTerGraySpan
{
public:
    NDS4MiSTerGraySpan(s32 left, s32 right, u32 width, u32 firstX) noexcept
        : Sign(left < right ? 1 : -1), Width(width)
    {
        assert(width > 0 && firstX <= width);
        const u32 delta = left < right ? right - left : left - right;
        const u32 numerator = delta * firstX + (left < right ? 0 : width - 1);
        const u32 progress = NDS4MiSTerDivideU32Exact(numerator, width);
        Value = left + Sign * static_cast<s32>(progress);
        Remainder = numerator - progress * width;
        Quotient = NDS4MiSTerDivideU32Exact(delta, width);
        StepRemainder = delta - Quotient * width;
    }

    [[gnu::always_inline]] s32 Get() const noexcept { return Value; }
    [[gnu::always_inline]] void Advance() noexcept
    {
        Remainder += StepRemainder;
        const u32 carry = Remainder >= Width;
        Remainder -= carry * Width;
        Value += Sign * static_cast<s32>(Quotient + carry);
    }

private:
    s32 Value, Sign;
    u32 Width, Remainder, Quotient, StepRemainder;
};

#if defined(__arm__) && defined(__ARM_NEON)
// Power-of-two widths permit one exact fixed-point numerator recurrence.
// For descending shades floor((left*width + delta*x)/width) is exactly the
// original ceil-subtraction rule. Combining the gray >>3 loses no bits.
class NDS4MiSTerGrayPowerOfTwoSpan
{
public:
    NDS4MiSTerGrayPowerOfTwoSpan(s32 left, s32 right, u32 width, u32 first) noexcept
    {
        assert(width && !(width & (width - 1)));
        const s32 positions[4] = {s32(first), s32(first+1), s32(first+2), s32(first+3)};
        Numerator = vmlaq_n_s32(vdupq_n_s32(left * s32(width)), vld1q_s32(positions), right-left);
        Shift = vdupq_n_s32(-s32(__builtin_ctz(width) + 3));
        Step = vdupq_n_s32((right-left) * 4);
    }
    [[gnu::always_inline]] uint32x4_t Get() const noexcept
    { return vshlq_u32(vreinterpretq_u32_s32(Numerator), Shift); }
    [[gnu::always_inline]] void Advance() noexcept
    { Numerator = vaddq_s32(Numerator, Step); }
private:
    int32x4_t Numerator, Shift, Step;
};
#endif

// Equal signed vertical deltas preserve the horizontal difference after
// either direction of DS linear rounding. An integral horizontal difference
// can therefore be prepared once, even when vertical steps are fractional.
inline bool NDS4MiSTerPrepareRectangleTextureStep(
    s16 topLeft, s16 bottomLeft, s16 topRight, s16 bottomRight,
    s32 width, s32& step) noexcept
{
    const s32 delta = s32(topRight) - topLeft;
    if (width <= 0 || delta != s32(bottomRight) - bottomLeft)
        return false;
    const u32 magnitude = static_cast<u32>(delta < 0 ? -delta : delta);
    const u32 quotient = NDS4MiSTerDivideU32Exact(magnitude, width);
    if (quotient * static_cast<u32>(width) != magnitude)
        return false;
    step = delta < 0 ? -static_cast<s32>(quotient) : static_cast<s32>(quotient);
    return true;
}

// Four disjoint, nonempty jobs, balanced by projected pixel work rather than
// fixed height. Keep the established job count and fall back to equal heights
// for empty frames. The sums are widened for adversarial estimator inputs.
template<size_t Count>
inline void NDS4MiSTerBalancedRasterBands(
    const u32 (&lineWork)[Count], s32 (&boundaries)[5]) noexcept
{
    static_assert(Count >= 4 && Count % 4 == 0);
    u64 total = 0;
    for (u32 work : lineWork) total += work;
    boundaries[0] = 0;
    boundaries[4] = Count;
    if (!total)
    {
        for (int band = 1; band < 4; ++band) boundaries[band] = band * (Count / 4);
        return;
    }
    int line = 0;
    u64 prefix = 0;
    for (int band = 1; band < 4; ++band)
    {
        const u64 target = (total * band + 3) / 4;
        const int minimum = boundaries[band - 1] + 1;
        const int maximum = Count - (4 - band);
        while (line < maximum && (line < minimum || prefix < target))
            prefix += lineWork[line++];
        boundaries[band] = line;
    }
}

// Final-pass antialiasing touches only pixels whose raster attributes retain
// an edge flag.  Inspect four consecutive attributes together so the common
// edge-free interior can bypass four coverage tests and all color traffic.
// Keep this scalar: the Cortex-A9 can satisfy these cached loads in its core
// register bank without paying a NEON-to-core reduction transfer.
[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerAntiAliasBlockHasEdge(const u32* attributes) noexcept
{
    return ((attributes[0] | attributes[1] |
             attributes[2] | attributes[3]) & 0xFu) != 0;
}

[[gnu::noinline, gnu::hot]] inline void
NDS4MiSTerApplyAntiAliasPixel(
    u32* top, const u32* bottom, u32 attr) noexcept
{
    if (!(attr & 0xFu)) return;

    u32 coverage = (attr >> 8) & 0x1Fu;
    if (coverage == 0x1Fu) return;
    if (coverage == 0)
    {
        *top = *bottom;
        return;
    }

    const u32 topcolor = *top;
    u32 topR = topcolor & 0x3Fu;
    u32 topG = (topcolor >> 8) & 0x3Fu;
    u32 topB = (topcolor >> 16) & 0x3Fu;
    u32 topA = (topcolor >> 24) & 0x1Fu;

    const u32 botcolor = *bottom;
    const u32 botR = botcolor & 0x3Fu;
    const u32 botG = (botcolor >> 8) & 0x3Fu;
    const u32 botB = (botcolor >> 16) & 0x3Fu;
    const u32 botA = (botcolor >> 24) & 0x1Fu;

    ++coverage;
    const u32 inverseCoverage = 32 - coverage;
    if (botA > 0)
    {
        topR = ((topR * coverage) +
                (botR * inverseCoverage)) >> 5;
        topG = ((topG * coverage) +
                (botG * inverseCoverage)) >> 5;
        topB = ((topB * coverage) +
                (botB * inverseCoverage)) >> 5;
    }
    topA = ((topA * coverage) +
            (botA * inverseCoverage)) >> 5;

    *top = topR | (topG << 8) | (topB << 16) | (topA << 24);
}

// Edge marking and fog make the final pass depend on neighboring attributes
// or depth.  When antialiasing is the only enabled effect, the pass is just
// the independent scan below and can stay out of the much larger general
// final-pass function on instruction-cache constrained ARM cores.
[[gnu::always_inline]] inline bool
NDS4MiSTerUseAntiAliasOnlyFinalPass(u32 dispCnt) noexcept
{
    constexpr u32 AntiAlias = 1u << 4;
    constexpr u32 EdgeMarking = 1u << 5;
    constexpr u32 Fog = 1u << 7;
    return (dispCnt & (AntiAlias | EdgeMarking | Fog)) == AntiAlias;
}

[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerApplyAntiAliasScanline(
    u32* top, const u32* bottom, const u32* attributes,
    int count) noexcept
{
    while (count >= 4)
    {
        if (NDS4MiSTerAntiAliasBlockHasEdge(attributes))
        {
            NDS4MiSTerApplyAntiAliasPixel(
                top, bottom, attributes[0]);
            NDS4MiSTerApplyAntiAliasPixel(
                top + 1, bottom + 1, attributes[1]);
            NDS4MiSTerApplyAntiAliasPixel(
                top + 2, bottom + 2, attributes[2]);
            NDS4MiSTerApplyAntiAliasPixel(
                top + 3, bottom + 3, attributes[3]);
        }
        top += 4;
        bottom += 4;
        attributes += 4;
        count -= 4;
    }
    while (count-- > 0)
    {
        NDS4MiSTerApplyAntiAliasPixel(top, bottom, *attributes);
        ++top;
        ++bottom;
        ++attributes;
    }
}

// SetupPolygon guarantees that highlight mode is only active for blend mode
// 2.  With texturing disabled, every other blend mode reaches RenderPixel's
// short path unchanged: preserve the interpolated vertex color and select
// either the polygon alpha or the DS wireframe alpha.  Keeping this tiny,
// exact operation visible at the raster call site avoids entering the large
// generic texture/toon shader for an untextured pixel.
inline constexpr bool NDS4MiSTerUsePlainUntexturedPixel(
    bool textureEnabled, u32 blendMode) noexcept
{
    return !textureEnabled && blendMode != 2;
}

inline constexpr u32 NDS4MiSTerRenderPlainUntexturedPixel(
    u8 vr, u8 vg, u8 vb, u8 polyAlpha, bool wireframe) noexcept
{
    const u32 alpha = wireframe ? 31u : polyAlpha;
    return static_cast<u32>(vr) |
        (static_cast<u32>(vg) << 8) |
        (static_cast<u32>(vb) << 16) |
        (alpha << 24);
}

[[gnu::hot, gnu::noinline]] inline void
NDS4MiSTerNormalizePerspectiveFactorWide(
    u32& factor, s32 denominator, s32& remainder) noexcept
{
    const s32 original = remainder;
    const u32 divisor = static_cast<u32>(denominator);
    const u32 magnitude = original < 0 ? 0u - static_cast<u32>(original) :
                                        static_cast<u32>(original);
    u32 quotient;
    u32 residual;
    // Most wide corrections in city scenes advance by two to seven units.
    // Binary subtraction returns both the quotient and its exact remainder.
    if (original >= 0 && (magnitude >> 3) < divisor)
    {
        residual = magnitude;
        quotient = 0;
        if ((residual >> 2) >= divisor)
        {
            residual -= divisor * 4;
            quotient += 4;
        }
        if ((residual >> 1) >= divisor)
        {
            residual -= divisor * 2;
            quotient += 2;
        }
        if (residual >= divisor)
        {
            residual -= divisor;
            ++quotient;
        }
    }
    else
    {
        // Clipping can produce a correction exceeding the reciprocal table's
        // proven quotient range. Keep that uncommon case exact as well.
        quotient = (magnitude >> 8) < divisor ?
            NDS4MiSTerDivideFactorDeltaExact(magnitude, divisor) :
            magnitude / divisor;
        residual = magnitude - quotient * divisor;
    }
    if (original >= 0)
    {
        factor += quotient;
        remainder = static_cast<s32>(residual);
        return;
    }
    const u32 steps = quotient + (residual != 0);
    if (steps <= factor)
    {
        factor -= steps;
        remainder = residual ? static_cast<s32>(divisor - residual) : 0;
    }
    else
    {
        // Clamping at zero can leave a negative remainder.
        remainder = static_cast<s32>(static_cast<s64>(original) +
                                     static_cast<s64>(factor) * denominator);
        factor = 0;
    }
}

inline constexpr bool
NDS4MiSTerAdvancePerspectiveFactor(
    u32& factor, s32& denominator, s32& remainder,
    s32 numeratorStep, s32 denominatorStep) noexcept
{
    denominator += denominatorStep;
    // A degenerate edge can bring the perspective denominator to exactly
    // zero. Stock melonDS defines that pixel's factor as zero. Return before
    // the quotient-correction loops: subtracting a zero denominator can never
    // make progress and would permanently stall the ARM raster thread.
    if (denominator == 0)
    {
        factor = 0;
        remainder = 0;
        return false;
    }

    remainder += numeratorStep -
        static_cast<s32>(factor) * denominatorStep;

    if (remainder >= denominator &&
        remainder - denominator >= denominator)
    {
        NDS4MiSTerNormalizePerspectiveFactorWide(
            factor, denominator, remainder);
        return true;
    }
    if (remainder < 0 && factor != 0 &&
        static_cast<u32>(-static_cast<s64>(remainder)) >
            static_cast<u32>(denominator))
    {
        NDS4MiSTerNormalizePerspectiveFactorWide(
            factor, denominator, remainder);
        return true;
    }

    while (remainder >= denominator)
    {
        ++factor;
        remainder -= denominator;
    }
    while (remainder < 0 && factor != 0)
    {
        --factor;
        remainder += denominator;
    }
    return true;
}

[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerAdvancePerspectiveFactorFast(
    u32& factor, s32& denominator, s32& remainder,
    s32 numeratorStep, s32 denominatorStep) noexcept
{
    denominator += denominatorStep;
    if (denominator == 0)
    {
        factor = 0;
        remainder = 0;
        return false;
    }

    remainder += numeratorStep -
        static_cast<s32>(factor) * denominatorStep;
    if (remainder >= denominator)
    {
        if (remainder - denominator < denominator)
        {
            ++factor;
            remainder -= denominator;
        }
        else if (remainder - denominator - denominator < denominator)
        {
            // The measured synthetic raster census is dominated by positive
            // two-step corrections. Both subtractions are nonnegative here;
            // preserve the exact quotient/remainder without the wide helper.
            factor += 2;
            remainder -= denominator;
            remainder -= denominator;
        }
        else
            NDS4MiSTerNormalizePerspectiveFactorWide(
                factor, denominator, remainder);
    }
    else if (remainder < 0 && factor != 0)
    {
        const u32 magnitude = static_cast<u32>(
            -static_cast<s64>(remainder));
        if (magnitude <= static_cast<u32>(denominator))
        {
            --factor;
            remainder += denominator;
        }
        else
            NDS4MiSTerNormalizePerspectiveFactorWide(
                factor, denominator, remainder);
    }
    return true;
}

#if defined(__arm__) && defined(__ARM_NEON)
// Four independent native-X perspective factors, using only integer SIMD.
// Preconditions: 0 <= firstX <= firstX+3 <= width <= 256; W is unsigned16.
// Normalize each nonzero denominator to [512,1023]. For small denominators
// normalization is a lossless left shift; for larger ones the existing
// ceil-magic proof bounds the quotient overestimate to at most one. Every
// lane receives the same exact product correction as the scalar divider.
[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerPerspectiveFactors4(
    u32 firstX, u32 width, u32 w0, u32 w1, u32* output) noexcept
{
    assert(firstX + 3 <= width && width <= 256 && w0 <= 65535 && w1 <= 65535);
    alignas(16) static const u32 laneOffsets[4] = {0, 1, 2, 3};
    const uint32x4_t x = vaddq_u32(vdupq_n_u32(firstX), vld1q_u32(laneOffsets));
    const uint32x4_t left = vmulq_n_u32(x, w0);
    const uint32x4_t den = vmlaq_n_u32(
        left, vsubq_u32(vdupq_n_u32(width), x), w1);
    const uint32x4_t num = vshlq_n_u32(left, 8);
    const uint32x4_t safeDen = vmaxq_u32(den, vdupq_n_u32(1));
    const int32x4_t shift = vsubq_s32(
        vreinterpretq_s32_u32(vclzq_u32(safeDen)), vdupq_n_s32(22));
    const uint32x4_t normalizedDen = vshlq_u32(safeDen, shift);
    const uint32x4_t normalizedNum = vshlq_u32(num, shift);
    u32 indices[4];
    vst1q_u32(indices, vsubq_u32(normalizedDen, vdupq_n_u32(512)));
    // Load table data directly into NEON lanes. The temporary scalar array
    // compiled into two additional stack copies per batch on Cortex-A9.
    // Indices still cross to core registers for addressing; table values do
    // not need to round-trip through core registers and a second stack array.
    uint32x2_t magicLow = vdup_n_u32(0), magicHigh = vdup_n_u32(0);
    magicLow = vld1_lane_u32(&NDS4MiSTerPerspectiveCeilMagic[indices[0]], magicLow, 0);
    magicLow = vld1_lane_u32(&NDS4MiSTerPerspectiveCeilMagic[indices[1]], magicLow, 1);
    magicHigh = vld1_lane_u32(&NDS4MiSTerPerspectiveCeilMagic[indices[2]], magicHigh, 0);
    magicHigh = vld1_lane_u32(&NDS4MiSTerPerspectiveCeilMagic[indices[3]], magicHigh, 1);
    const uint32x4_t magic = vcombine_u32(magicLow, magicHigh);
    const uint32x4_t estimate = vcombine_u32(
        vshrn_n_u64(vmull_u32(vget_low_u32(normalizedNum), vget_low_u32(magic)), 32),
        vshrn_n_u64(vmull_u32(vget_high_u32(normalizedNum), vget_high_u32(magic)), 32));
    // Both the exact quotient and normalized estimate are <=256. Thus
    // estimate*den fits u32: den<=256*65535 and 256*den<=0xFFFF0000.
    const uint32x4_t correction = vandq_u32(
        vcgtq_u32(vmulq_u32(estimate, den), num), vdupq_n_u32(1));
    vst1q_u32(output, vsubq_u32(estimate, correction));
}
#endif

// Exact recurrence for the dir=0 Z-buffer interpolation formula used by the
// software rasterizer.  A visible span may begin after clipping or contain
// holes from stencil rejection, so a discontinuity initializes from the
// original 64-bit product.  Consecutive pixels advance only its quotient and
// 13-bit remainder, avoiding one 64-bit multiply per covered pixel.
class NDS4MiSTerZSpanInterpolator
{
public:
    // The DS divides the native span depth by 8192 after multiplying.
    // Keeping that numerator across adjacent pixels preserves all 13 low bits.
    struct FixedStep
    {
        u64 value;
        u64 step;
        s32 Next() noexcept
        {
            const s32 result = static_cast<s32>(value >> 13);
            value += step;
            return result;
        }
    };

    constexpr FixedStep StartFixedStep(s32 x, s32 width) const noexcept
    {
        if (Constant) return {static_cast<u64>(Z0) << 13, 0};
        const u32 factor = static_cast<u32>(Ascending ? x : width - x);
        return {(static_cast<u64>(Base) << 13) + StepNumerator * factor,
                Ascending ? StepNumerator : 0u - StepNumerator};
    }
    constexpr NDS4MiSTerZSpanInterpolator() = default;

    constexpr NDS4MiSTerZSpanInterpolator(
        s32 z0, s32 z1, s32 xdiff, s32 xrecipZ) noexcept
    {
        Setup(z0, z1, xdiff, xrecipZ);
    }

    constexpr void Setup(
        s32 z0, s32 z1, s32 xdiff, s32 xrecipZ) noexcept
    {
        Z0 = z0;
        Constant = xdiff == 0 || z0 == z1;
        Ascending = z0 < z1;
        Base = Ascending ? z0 : z1;
        const u32 displacement = static_cast<u32>(
            Ascending ? z1 - z0 : z0 - z1) >> 9;
        StepNumerator = static_cast<u64>(displacement) *
            static_cast<u32>(xrecipZ);
        StepQuotient = static_cast<u32>(StepNumerator >> 13);
        StepRemainder = static_cast<u32>(StepNumerator) & 0x1FFFu;
        LastX = 0;
        Current = Z0;
        Remainder = 0;
        Valid = false;
    }

    [[gnu::always_inline, gnu::hot]] constexpr inline s32
    Interpolate(s32 x, s32 xdiff) noexcept
    {
        if (Constant) return Z0;

        if (Valid && x == LastX + 1)
        {
            if (Ascending)
            {
                Current += static_cast<s32>(StepQuotient);
                Remainder += StepRemainder;
                if (Remainder >= 0x2000u)
                {
                    ++Current;
                    Remainder -= 0x2000u;
                }
            }
            else
            {
                Current -= static_cast<s32>(StepQuotient);
                if (Remainder < StepRemainder)
                {
                    --Current;
                    Remainder += 0x2000u;
                }
                Remainder -= StepRemainder;
            }
        }
        else
        {
            const u32 factor = static_cast<u32>(
                Ascending ? x : xdiff - x);
            const u64 numerator = StepNumerator * factor;
            Current = Base + static_cast<s32>(numerator >> 13);
            Remainder = static_cast<u32>(numerator) & 0x1FFFu;
        }

        LastX = x;
        Valid = true;
        return Current;
    }

#if defined(__arm__) && defined(__ARM_NEON)
    // Exact Z-only counterpart of four independent scalar resynchronizations.
    // StepNumerator = StepQuotient * 8192 + StepRemainder.
    // The remainder times the largest in-span factor fits in 21 bits.
    [[gnu::always_inline]] inline void InterpolateFour(s32 x, s32 width, s32* depths) const noexcept
    {
        if (Constant)
        {
            vst1q_s32(depths, vdupq_n_s32(Z0));
            return;
        }
        const uint32x4_t lane = {0, 1, 2, 3};
        uint32x4_t factor = vaddq_u32(vdupq_n_u32(x), lane);
        if (!Ascending)
            factor = vsubq_u32(vdupq_n_u32(width), factor);
        const uint32x4_t rounded = vshrq_n_u32(vmulq_n_u32(factor, StepRemainder), 13);
        const uint32x4_t values = vmlaq_n_u32(vaddq_u32(vdupq_n_u32(Base), rounded),
                                              factor, StepQuotient);
        vst1q_s32(depths, vreinterpretq_s32_u32(values));
    }
#endif

private:
    u64 StepNumerator = 0;
    s32 Z0 = 0;
    s32 Base = 0;
    s32 LastX = 0;
    s32 Current = 0;
    u32 StepQuotient = 0;
    u32 StepRemainder = 0;
    u32 Remainder = 0;
    bool Ascending = false;
    bool Constant = true;
    bool Valid = false;
};

inline u32 NDS4MiSTerScalePermilleCeil(u32 value, u32 permille) noexcept
{
    // Keep the intermediate in u32 without overflowing and let the compiler
    // lower both constant /1000 operations to multiply/shift on Cortex-A9.
    const u32 thousands = value / 1000u;
    const u32 remainder = value - thousands * 1000u;
    return thousands * permille +
        (remainder * permille + 999u) / 1000u;
}

// Compose the destination-dependent attribute written by a translucent
// polygon. The low halfword takes disjoint fields from the polygon and the
// existing pixel, so applying their XOR delta is exactly the original pair of
// masked operands with fewer Cortex-A9 instructions.
[[gnu::always_inline, gnu::hot]] inline u32
NDS4MiSTerComposeTranslucentAttr(u32 polyattr, u32 dstattr) noexcept
{
    const u32 lowattrdelta = (polyattr ^ dstattr) & 0xE0F0u;
    u32 attr = dstattr ^ lowattrdelta;
    const u32 polygonbyte = polyattr >> 24;
#if defined(__arm__) && (__ARM_ARCH >= 7)
    // BFI replaces bits 16..23 directly. Expressing the same operation with
    // masks costs three instructions in the production Thumb-2 build.
    __asm__("bfi %0, %1, #16, #8" : "+r"(attr) : "r"(polygonbyte));
#else
    attr = (attr & 0xFF00FFFFu) | (polygonbyte << 16);
#endif
    attr |= (1u << 22);
    return attr;
}

[[gnu::always_inline, gnu::hot]] inline u32
NDS4MiSTerModulateCachedOpaquePixel(
    u32 texel, u32 vertexColor) noexcept
{
    const u32 tr = texel & 0x3F;
    const u32 tg = (texel >> 8) & 0x3F;
    const u32 tb = (texel >> 16) & 0x3F;
    const u32 vr = vertexColor & 0x3F;
    const u32 vg = (vertexColor >> 8) & 0x3F;
    const u32 vb = (vertexColor >> 16) & 0x3F;
    const u32 r = ((tr + 1) * (vr + 1) - 1) >> 6;
    const u32 g = ((tg + 1) * (vg + 1) - 1) >> 6;
    const u32 b = ((tb + 1) * (vb + 1) - 1) >> 6;
    return r | (g << 8) | (b << 16) | (texel & 0xFF000000u);
}

#if defined(__arm__) && defined(__ARM_NEON)
// Keep decoded texels in the vector register bank between gather, modulation
// and final publication. Each address is the same scalar texture lookup.
[[gnu::always_inline, gnu::hot]] inline uint32x4_t
NDS4MiSTerGatherCachedTexels4(const u32* texture, const u32* indices) noexcept
{
    uint32x4_t texels = vdupq_n_u32(0);
    texels = vld1q_lane_u32(texture + indices[0], texels, 0);
    texels = vld1q_lane_u32(texture + indices[1], texels, 1);
    texels = vld1q_lane_u32(texture + indices[2], texels, 2);
    return vld1q_lane_u32(texture + indices[3], texels, 3);
}

[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerAllCachedTexelsOpaque4(uint32x4_t texels) noexcept
{
    const uint32x4_t difference = veorq_u32(texels, vdupq_n_u32(0x1f000000u));
    uint32x2_t any = vorr_u32(vget_low_u32(difference), vget_high_u32(difference));
    any = vorr_u32(any, vrev64_u32(any));
    return !(vget_lane_u32(any, 0) & 0xff000000u);
}

[[gnu::always_inline, gnu::hot]] inline uint32x4_t
NDS4MiSTerModulateCachedOpaqueVector4(
    uint32x4_t original, uint32x4_t vertices) noexcept
{
    const uint8x16_t mask = vdupq_n_u8(63);
    const uint8x16_t one = vdupq_n_u8(1);
    const uint8x16_t t = vaddq_u8(
        vandq_u8(vreinterpretq_u8_u32(original), mask), one);
    const uint8x16_t v = vaddq_u8(
        vandq_u8(vreinterpretq_u8_u32(vertices), mask), one);
    const uint16x8_t low = vsubq_u16(
        vmull_u8(vget_low_u8(t), vget_low_u8(v)), vdupq_n_u16(1));
    const uint16x8_t high = vsubq_u16(
        vmull_u8(vget_high_u8(t), vget_high_u8(v)), vdupq_n_u16(1));
    const uint32x4_t rgb = vreinterpretq_u32_u8(vcombine_u8(
        vshrn_n_u16(low, 6), vshrn_n_u16(high, 6)));
    return vbslq_u32(vdupq_n_u32(0xff000000u), original, rgb);
}

// Native texture alpha is0..31. Encode twice the polygon-alpha factor in
// its byte so RGB's /64 kernel also gives the exact DS /32 alpha result:
// floor((2*n-1)/64) == floor((n-1)/32), for integer n>=1.
// Blending is still performed in original pixel order by the caller.
[[gnu::always_inline, gnu::hot]] inline uint32x4_t
NDS4MiSTerModulateCachedTranslucentVector4(
    uint32x4_t original, uint32x4_t vertices, u32 polyAlpha) noexcept
{
    assert(polyAlpha <= 30);
    const uint8x16_t mask = vdupq_n_u8(63);
    const uint8x16_t one = vdupq_n_u8(1);
    const uint8x16_t t = vaddq_u8(
        vandq_u8(vreinterpretq_u8_u32(original), mask), one);
    vertices = vbslq_u32(vdupq_n_u32(0xff000000u),
        vdupq_n_u32((polyAlpha * 2 + 1) << 24), vertices);
    const uint8x16_t v = vaddq_u8(
        vandq_u8(vreinterpretq_u8_u32(vertices), mask), one);
    const uint16x8_t low = vsubq_u16(
        vmull_u8(vget_low_u8(t), vget_low_u8(v)), vdupq_n_u16(1));
    const uint16x8_t high = vsubq_u16(
        vmull_u8(vget_high_u8(t), vget_high_u8(v)), vdupq_n_u16(1));
    return vreinterpretq_u32_u8(vcombine_u8(
        vshrn_n_u16(low, 6), vshrn_n_u16(high, 6)));
}
#endif

// Four independent opaque-polygon pixels. Native RGB components occupy the
// low six bits of each byte. Widened byte products hold 64*64 exactly; subtract
// before truncating to preserve the DS equation. Alpha is copied unchanged.
// Inputs are loaded before output, so in-place texel output is supported.
[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerModulateCachedOpaquePixels4(
    const u32* texels, const u32* vertexColors, u32* colors) noexcept
{
#if defined(__arm__) && defined(__ARM_NEON)
    vst1q_u32(colors, NDS4MiSTerModulateCachedOpaqueVector4(
        vld1q_u32(texels), vld1q_u32(vertexColors)));
#else
    const u32 result[4] = {
        NDS4MiSTerModulateCachedOpaquePixel(texels[0], vertexColors[0]),
        NDS4MiSTerModulateCachedOpaquePixel(texels[1], vertexColors[1]),
        NDS4MiSTerModulateCachedOpaquePixel(texels[2], vertexColors[2]),
        NDS4MiSTerModulateCachedOpaquePixel(texels[3], vertexColors[3])};
    for (unsigned i=0; i<4; ++i) colors[i]=result[i];
#endif
}

// Exact cached-texture implementation of the DS modulate equation.  Keeping
// this independent of renderer state lets the exhaustive host/ARM oracle
// prove every texture-alpha/polygon-alpha combination used by translucent
// interior spans.
[[gnu::always_inline, gnu::hot]] inline u32
NDS4MiSTerModulateCachedPixel(
    u32 texel, u32 vertexColor, u32 polyAlpha) noexcept
{
    if (polyAlpha == 31)
        return NDS4MiSTerModulateCachedOpaquePixel(texel, vertexColor);

    const u32 tr = texel & 0x3F;
    const u32 tg = (texel >> 8) & 0x3F;
    const u32 tb = (texel >> 16) & 0x3F;
    const u32 textureAlpha = texel >> 24;
    const u32 vr = vertexColor & 0x3F;
    const u32 vg = (vertexColor >> 8) & 0x3F;
    const u32 vb = (vertexColor >> 16) & 0x3F;
    const u32 r = ((tr + 1) * (vr + 1) - 1) >> 6;
    const u32 g = ((tg + 1) * (vg + 1) - 1) >> 6;
    const u32 b = ((tb + 1) * (vb + 1) - 1) >> 6;
    const u32 alpha =
        ((textureAlpha + 1) * (polyAlpha + 1) - 1) >> 5;
    return r | (g << 8) | (b << 16) | (alpha << 24);
}

// The alpha test discards the RGB result for rejected pixels.  Resolve alpha
// first so transparent cached texels do not pay for the three channel
// multiplies.  A passing pixel is assembled with the identical integer
// equations used by NDS4MiSTerModulateCachedPixel above.
[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerModulateVisibleCachedPixel(
    u32 texel, u32 vertexColor, u32 polyAlpha, u32 alphaRef,
    u32& color) noexcept
{
    const u32 textureAlpha = texel >> 24;
    const u32 alpha = polyAlpha == 31 ? textureAlpha :
        ((textureAlpha + 1) * (polyAlpha + 1) - 1) >> 5;
    if (alpha <= alphaRef)
        return false;

    const u32 tr = texel & 0x3F;
    const u32 tg = (texel >> 8) & 0x3F;
    const u32 tb = (texel >> 16) & 0x3F;
    const u32 vr = vertexColor & 0x3F;
    const u32 vg = (vertexColor >> 8) & 0x3F;
    const u32 vb = (vertexColor >> 16) & 0x3F;
    const u32 r = ((tr + 1) * (vr + 1) - 1) >> 6;
    const u32 g = ((tg + 1) * (vg + 1) - 1) >> 6;
    const u32 b = ((tb + 1) * (vb + 1) - 1) >> 6;
    color = r | (g << 8) | (b << 16) | (alpha << 24);
    return true;
}

inline constexpr bool NDS4MiSTerUseCachedModulateInterior(
    int yEdge, bool cachedModulate, u32 polyAlpha,
    bool isShadow, bool isShadowMask,
    bool frontFacingLessThan) noexcept
{
    return yEdge == 0 && cachedModulate &&
        polyAlpha >= 1 && polyAlpha <= 31 &&
        !isShadow && !isShadowMask && frontFacingLessThan;
}

// A constant white vertex color and polygon alpha 31 are the identity for
// the DS modulate equations. Texture alpha still controls rejection and
// blending; clear unused RGB bits just as the generic channel packing does.
[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerNeutralOpaqueCachedPixel(u32 texel, u32 alphaRef, u32& color) noexcept
{
    if ((texel >> 24) <= alphaRef)
        return false;
    color = texel & 0xff3f3f3fu;
    return true;
}

// A texture-cache lookup is entered only for enabled, nonzero formats.  That
// makes TexParam nonzero, while the frame-local binding starts with a zero
// TexParam.  Every installed binding comes from GetTexture(), whose new[]
// allocation either returns a non-null pixel plane or throws.  The raw keys
// are therefore the complete validity test; rechecking the cached pointer on
// every polygon only adds a hot Cortex-A9 compare.
[[gnu::always_inline, gnu::hot]] inline constexpr bool
NDS4MiSTerTextureBindingMatches(
    u32 cachedTexParam, u32 cachedTexPalette,
    u32 texParam, u32 texPalette) noexcept
{
    return (cachedTexParam == texParam) &
        (cachedTexPalette == texPalette);
}

// Resolve the exact front-facing less-than depth rule used by cached
// modulation spans. A strictly nearer source passes without consulting the
// destination attributes; only equal/farther depths need them for the DS's
// equal-Z back-face exception and lower-layer fallback. Keeping that ordering
// explicit avoids one AttrBuffer load for the overwhelmingly common nearer
// path while preserving both framebuffer layers exactly.
[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerSelectCachedDepthPixel(
    const u32* depthBuffer, const u32* attrBuffer, u32 bufferSize,
    s32 sourceZ, u32& pixelAddress) noexcept
{
    const s32 destinationZ = static_cast<s32>(depthBuffer[pixelAddress]);
    if (sourceZ < destinationZ)
        return true;

    const u32 destinationAttr = attrBuffer[pixelAddress];
    if (sourceZ == destinationZ &&
        (destinationAttr & 0x00400010u) == 0x00000010u)
        return true;

    if (!(destinationAttr & 0xFu) || pixelAddress >= bufferSize)
        return false;

    pixelAddress += bufferSize;
    const s32 lowerZ = static_cast<s32>(depthBuffer[pixelAddress]);
    if (sourceZ < lowerZ)
        return true;

    const u32 lowerAttr = attrBuffer[pixelAddress];
    return sourceZ == lowerZ &&
        (lowerAttr & 0x00400010u) == 0x00000010u;
}

template<bool FrontFacing>
[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerSelectIntegralDepthPixel(
    const u32* depthBuffer, const u32* attrBuffer, u32 bufferSize,
    s32 sourceZ, u32& pixelAddress) noexcept
{
    if constexpr (FrontFacing)
        return NDS4MiSTerSelectCachedDepthPixel(
            depthBuffer, attrBuffer, bufferSize, sourceZ, pixelAddress);

    // Back faces never use the front face's equal-Z exception, including
    // when falling through an antialiased edge to the lower pixel layer.
    if (sourceZ < static_cast<s32>(depthBuffer[pixelAddress]))
        return true;
    if (pixelAddress >= bufferSize || !(attrBuffer[pixelAddress] & 0xFu))
        return false;
    pixelAddress += bufferSize;
    return sourceZ < static_cast<s32>(depthBuffer[pixelAddress]);
}

[[gnu::always_inline, gnu::hot]] inline bool
NDS4MiSTerCachedPixelHasLowerLayer(
    const u32* attrBuffer, u32 bufferSize, u32 pixelAddress) noexcept
{
    return pixelAddress < bufferSize &&
        (attrBuffer[pixelAddress] & 0xFu) != 0;
}

// Exact channel form of
//   (source * alpha + destination * (32 - alpha)) >> 5
// for the DS renderer's 6-bit channels and 1..32 blend factor.  Expressing
// the weighted sum around destination removes one dependent multiply per
// channel on Cortex-A9 while preserving floor rounding for negative deltas.
[[gnu::always_inline, gnu::hot]] inline u32 NDS4MiSTerAlphaBlendChannel(
    u32 source, u32 destination, u32 alpha) noexcept
{
    const s32 delta = static_cast<s32>(source) -
        static_cast<s32>(destination);
    return static_cast<u32>(
        static_cast<s32>(destination) +
        ((delta * static_cast<s32>(alpha)) >> 5));
}

// Exact enabled-alpha blend for a proven 6-bit gray source. Red and blue
// occupy separate 16-bit lanes: each weighted sum is at most 63*32, so
// neither multiplication nor addition can carry into the other lane.
// Keep the transparent-destination bypass and maximum-alpha rule intact.
[[gnu::always_inline, gnu::hot]] inline u32 NDS4MiSTerBlendGrayPixel(
    u32 gray, u32 destination, u32 alpha) noexcept
{
    const u32 destinationAlpha = destination >> 24;
    if (destinationAlpha == 0)
        return gray * 0x010101u | (alpha << 24);

    const u32 sourceWeight = gray * (alpha + 1);
    const u32 destinationWeight = 31 - alpha;
    const u32 redBlue = (destination & 0x003F003Fu) * destinationWeight +
        sourceWeight * 0x00010001u;
    const u32 green = ((destination >> 8) & 0x3Fu) * destinationWeight +
        sourceWeight;
    const u32 resultAlpha = std::max(alpha, destinationAlpha);
    return ((redBlue >> 5) & 0x003F003Fu) |
        ((green >> 5) << 8) | (resultAlpha << 24);
}

#if defined(__arm__) && defined(__ARM_NEON)
// Same independent 6-bit gray blends as the scalar path, four pixels at a
// time. Packed red/blue products remain below 2^11 in each 16-bit lane.
[[gnu::always_inline]] inline uint32x4_t NDS4MiSTerBlendGrayPixels4(
    uint32x4_t gray, uint32x4_t destination, u32 alpha) noexcept
{
    // Each RGBA byte is an independent lane. RGB products fit in 11 bits.
    // Replicating gray keeps each pixel contiguous through the widening MAC.
    const uint32x4_t rgb = vmulq_n_u32(gray, 0x00010101u);
    const uint8x16_t src = vreinterpretq_u8_u32(rgb);
    const uint8x16_t dst = vandq_u8(vreinterpretq_u8_u32(destination), vdupq_n_u8(63));
    const uint8x8_t sw = vdup_n_u8(alpha + 1);
    const uint8x8_t dw = vdup_n_u8(31 - alpha);
    const auto mix = [&](uint8x8_t s, uint8x8_t d) {
        return vshrn_n_u16(vmlal_u8(vmull_u8(s, sw), d, dw), 5);
    };
    const uint8x16_t mixed = vcombine_u8(mix(vget_low_u8(src), vget_low_u8(dst)),
                                         mix(vget_high_u8(src), vget_high_u8(dst)));
    const uint32x4_t dstAlpha = vandq_u32(destination, vdupq_n_u32(0xFF000000u));
    const uint32x4_t color = vbslq_u32(vceqq_u32(dstAlpha, vdupq_n_u32(0)),
                                      rgb, vreinterpretq_u32_u8(mixed));
    return vorrq_u32(vandq_u32(color, vdupq_n_u32(0x00FFFFFFu)),
                     vmaxq_u32(dstAlpha, vdupq_n_u32(alpha << 24)));
}
#endif

[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerPackCachedSpanValues(
    const s32* values, u32& vertexColor,
    s16& textureS, s16& textureT) noexcept
{
    vertexColor =
        (static_cast<u32>(values[0]) >> 3) |
        ((static_cast<u32>(values[1]) >> 3) << 8) |
        ((static_cast<u32>(values[2]) >> 3) << 16);
    textureS = static_cast<s16>(values[3]);
    textureT = static_cast<s16>(values[4]);
}

// Return the cached-texture offset for one interpolated DS texture
// coordinate pair. A concrete mode removes all wrap-mode decisions from a
// span-specialized pixel loop; 0xFF retains the exact generic behavior for
// mixed and flip modes.
template<u8 WrapMode>
[[gnu::always_inline, gnu::hot]] inline u32
NDS4MiSTerCachedTextureIndexForMode(
    s16 textureS, s16 textureT,
    s32 width, s32 height, s32 widthMask, s32 heightMask,
    u8 wrapFlags, u32 widthShift) noexcept
{
    static_assert(WrapMode == 0x0u || WrapMode == 0x3u ||
        WrapMode == 0xFFu);

    s32 s = textureS >> 4;
    s32 t = textureT >> 4;

    if constexpr (WrapMode == 0x3u)
    {
        s &= widthMask;
        t &= heightMask;
    }
    else if constexpr (WrapMode == 0x0u)
    {
        s = std::min(std::max(s, 0), widthMask);
        t = std::min(std::max(t, 0), heightMask);
    }
    else
    {
        const u32 mode = wrapFlags;
        if (mode & 0x1u)
        {
            if (mode & 0x4u)
                s = (s & width) ? widthMask - (s & widthMask) :
                    (s & widthMask);
            else
                s &= widthMask;
        }
        else
            s = std::min(std::max(s, 0), widthMask);

        if (mode & 0x2u)
        {
            if (mode & 0x8u)
                t = (t & height) ? heightMask - (t & heightMask) :
                    (t & heightMask);
            else
                t &= heightMask;
        }
        else
            t = std::min(std::max(t, 0), heightMask);
    }

    return (static_cast<u32>(t) << widthShift) + static_cast<u32>(s);
}

// Edge and fallback callers do not dispatch at span granularity. Preserve
// their compact call site while still recognizing the two dominant modes.
[[gnu::always_inline, gnu::hot]] inline u32
NDS4MiSTerCachedTextureIndex(
    s16 textureS, s16 textureT,
    s32 width, s32 height, s32 widthMask, s32 heightMask,
    u8 wrapFlags, u32 widthShift) noexcept
{
    if (wrapFlags == 0x3u)
        return NDS4MiSTerCachedTextureIndexForMode<0x3u>(
            textureS, textureT, width, height, widthMask, heightMask,
            wrapFlags, widthShift);
    if (wrapFlags == 0x0u)
        return NDS4MiSTerCachedTextureIndexForMode<0x0u>(
            textureS, textureT, width, height, widthMask, heightMask,
            wrapFlags, widthShift);
    return NDS4MiSTerCachedTextureIndexForMode<0xFFu>(
        textureS, textureT, width, height, widthMask, heightMask,
        wrapFlags, widthShift);
}

#if defined(__arm__) && defined(__ARM_NEON)
// Prepare repeat-both, no-flip texture coordinates once per span. The
// signed 12.4 coordinates keep their original shift and mask semantics.
struct NDS4MiSTerRepeatTextureCoordinates4 {
    uint16x4_t maskS, maskT;
    int32x4_t widthShift;
    const u32* texture;
};
[[gnu::always_inline]] static inline NDS4MiSTerRepeatTextureCoordinates4
NDS4MiSTerPrepareRepeatTextureCoordinates4(const u32* texture, u32 maskS, u32 maskT, u32 shift)
{
    return {vdup_n_u16(u16(maskS)),vdup_n_u16(u16(maskT)),
        vdupq_n_s32(s32(shift)),texture};
}
[[gnu::always_inline]] static inline void NDS4MiSTerRepeatTextureIndices4(
    const NDS4MiSTerRepeatTextureCoordinates4& p, const s16* s, const s16* t, u32* indices)
{
    const auto ss=vand_u16(vreinterpret_u16_s16(vshr_n_s16(vld1_s16(s),4)),p.maskS);
    const auto tt=vand_u16(vreinterpret_u16_s16(vshr_n_s16(vld1_s16(t),4)),p.maskT);
    vst1q_u32(indices,vaddq_u32(vmovl_u16(ss),vshlq_u32(vmovl_u16(tt),p.widthShift)));
}
[[gnu::always_inline]] static inline uint32x4_t NDS4MiSTerRepeatTextureLookup4(
    const NDS4MiSTerRepeatTextureCoordinates4& p, const s16* s, const s16* t)
{
    alignas(16) u32 indices[4];NDS4MiSTerRepeatTextureIndices4(p,s,t,indices);
    return NDS4MiSTerGatherCachedTexels4(p.texture,indices);
}
#endif

// Normalize four interpolated texture coordinates with one branch decision
// per polygon dimension rather than one per pixel. Texture fetches remain
// scalar because Cortex-A9 NEON has no gather operation.
[[gnu::always_inline, gnu::hot]] inline void
NDS4MiSTerTextureIndices4(
    const s16* textureS, const s16* textureT,
    s32 width, s32 height, s32 widthMask, s32 heightMask,
    u32 wrapFlags, u32 widthShift, u32* indices) noexcept
{
#if defined(__arm__) && defined(__ARM_NEON)
    const auto normalize = [](int16x4_t coordinates, s32 size, s32 mask,
                              bool wrap, bool flip) {
        const int16x4_t shifted = vshr_n_s16(coordinates, 4);
        if (!wrap)
        {
            return vreinterpret_u16_s16(vmin_s16(
                vmax_s16(shifted, vdup_n_s16(0)),
                vdup_n_s16(static_cast<s16>(mask))));
        }

        const uint16x4_t unsignedCoordinates =
            vreinterpret_u16_s16(shifted);
        const uint16x4_t maskVector =
            vdup_n_u16(static_cast<u16>(mask));
        const uint16x4_t base = vand_u16(
            unsignedCoordinates, maskVector);
        if (!flip)
            return base;

        const uint16x4_t flipLanes = vtst_u16(
            unsignedCoordinates, vdup_n_u16(static_cast<u16>(size)));
        return vbsl_u16(
            flipLanes, vsub_u16(maskVector, base), base);
    };

    const uint16x4_t normalizedS = normalize(
        vld1_s16(textureS), width, widthMask,
        wrapFlags & 0x1u, wrapFlags & 0x4u);
    const uint16x4_t normalizedT = normalize(
        vld1_s16(textureT), height, heightMask,
        wrapFlags & 0x2u, wrapFlags & 0x8u);
    const uint32x4_t offsets = vaddq_u32(
        vmovl_u16(normalizedS),
        vshlq_u32(vmovl_u16(normalizedT),
                  vdupq_n_s32(static_cast<s32>(widthShift))));
    vst1q_u32(indices, offsets);
#else
    for (unsigned lane = 0; lane < 4; ++lane)
    {
        s32 s = textureS[lane] >> 4;
        s32 t = textureT[lane] >> 4;
        if (wrapFlags & 0x1u)
        {
            if (wrapFlags & 0x4u)
                s = (s & width) ? widthMask - (s & widthMask) :
                    (s & widthMask);
            else
                s &= widthMask;
        }
        else
            s = std::min(std::max(s, 0), widthMask);

        if (wrapFlags & 0x2u)
        {
            if (wrapFlags & 0x8u)
                t = (t & height) ? heightMask - (t & heightMask) :
                    (t & heightMask);
            else
                t &= heightMask;
        }
        else
            t = std::min(std::max(t, 0), heightMask);

        indices[lane] =
            (static_cast<u32>(t) << widthShift) + static_cast<u32>(s);
    }
#endif
}

// Slowly correct the estimated upper/lower raster split from observed wall
// time. The controller is intentionally independent of renderer state so its
// behavior can be regression-tested on both the host and Cortex-A9 target.
class NDS4MiSTerRasterBalanceController
{
public:
    // The first heavy-scene board profile measured 3.27 ms on the primary
    // band versus 2.81 ms on the secondary band at the former 48% floor.
    // Scaling those observed throughputs puts the balanced boundary at 44.4%.
    // Start near the measured all-scene average and leave enough lower range
    // for the controller to reach the heavy-scene balance point.
    static constexpr u32 DefaultPrimaryPermille = 500;
    static constexpr u32 MinimumPrimaryPermille = 440;
    static constexpr u32 CastlevaniaMinimumPrimaryPermille = 400;
    static constexpr u32 MaximumPrimaryPermille = 800;
    static constexpr u32 MaximumCorrectionPermille = 16;
    static constexpr u64 MinimumSampleNs = 200000;

    // Live Castlevania cave/combat traces reach the ordinary 44% floor while
    // the primary worker still finishes later. Permit the matched cartridge
    // to seek a lower share. A profile change discards the previous game's
    // timing history before the next frame plan is published.
    void SetCastlevaniaProfile(bool enabled) noexcept
    {
        const u32 minimum = enabled ?
            CastlevaniaMinimumPrimaryPermille : MinimumPrimaryPermille;
        if (MinimumPrimaryPermille_ != minimum)
        {
            MinimumPrimaryPermille_ = minimum;
            Reset();
        }
    }

    void Reset() noexcept
    {
        PrimaryPermille_ = DefaultPrimaryPermille;
        PrimaryEmaNs_ = 0;
        SecondaryEmaNs_ = 0;
        Samples_ = 0;
        DawnLag_ = 0;
    }

    [[nodiscard]] u32 PrimaryPermille() const noexcept
    {
        return PrimaryPermille_;
    }

    // Completion times share the same start point, so CPU1 wake/scheduling
    // latency is included. Return true only when the target changed.
    bool Observe(u64 primaryCompletionNs, u64 secondaryCompletionNs, bool dawn = false) noexcept
    {
        const u64 slowerSample = primaryCompletionNs > secondaryCompletionNs ?
            primaryCompletionNs : secondaryCompletionNs;
        if (slowerSample < MinimumSampleNs)
            return false;

        // Four bits per completion difference keep eight samples in the
        // controller's existing tail padding. Zero means no sample, 7 a tie.
        u32 minimum = MinimumPrimaryPermille_;
        if (dawn && minimum == CastlevaniaMinimumPrimaryPermille)
        {
            const bool late = primaryCompletionNs >= secondaryCompletionNs;
            const u64 lag = late ? primaryCompletionNs-secondaryCompletionNs :
                                   secondaryCompletionNs-primaryCompletionNs;
            const u32 ms = (std::min<u64>(lag, 6000000) + 500000) / 1000000;
            DawnLag_ = (DawnLag_ << 4) | (late ? 7 + ms : 7 - ms);
            if (DawnLag_ >> 28)
            {
                const u32 pairs = (DawnLag_ & 0x0f0f0f0fu) + ((DawnLag_ >> 4) & 0x0f0f0f0fu);
                const u32 sum = (pairs * 0x01010101u) >> 24;
                // Widen after >1.5 ms average lag. Release on reversal.
                if (sum > 56 + 12 || (PrimaryPermille_ < minimum && sum >= 56))
                    minimum = 340;
            }
        }
        else DawnLag_ = 0;

        if (Samples_ == 0)
        {
            PrimaryEmaNs_ = primaryCompletionNs;
            SecondaryEmaNs_ = secondaryCompletionNs;
            Samples_ = 1;
            return false;
        }

        PrimaryEmaNs_ = Smooth(PrimaryEmaNs_, primaryCompletionNs);
        SecondaryEmaNs_ = Smooth(SecondaryEmaNs_, secondaryCompletionNs);
        if (Samples_ != 0xFFFFFFFFu)
            ++Samples_;

        const bool secondarySlower = SecondaryEmaNs_ > PrimaryEmaNs_;
        const u64 difference = secondarySlower ?
            SecondaryEmaNs_ - PrimaryEmaNs_ :
            PrimaryEmaNs_ - SecondaryEmaNs_;
        const u64 slower = secondarySlower ? SecondaryEmaNs_ : PrimaryEmaNs_;

        // Four-percent hysteresis rejects scheduler noise. For a real
        // imbalance, estimate each core's throughput from the work share it
        // just received and its measured completion time. The balanced share
        // is then:
        //
        //   p' = p*Tsecondary /
        //        (p*Tsecondary + (1-p)*Tprimary)
        //
        // This reaches a moving scene's useful split much faster than nudging
        // by one to four permille, while the EMA and 1.6%-per-frame bound keep
        // completion cadence stable.
        if (difference * 1000u <= slower * 40u && PrimaryPermille_ >= minimum)
            return false;
        const u32 previous = PrimaryPermille_;
        const u64 primaryWeighted =
            static_cast<u64>(previous) * SecondaryEmaNs_;
        const u64 secondaryWeighted =
            static_cast<u64>(1000u - previous) * PrimaryEmaNs_;
        const u64 totalWeighted = primaryWeighted + secondaryWeighted;
        if (totalWeighted == 0)
            return false;
        u32 target = static_cast<u32>(
            (primaryWeighted * 1000u + totalWeighted / 2u) /
            totalWeighted);
        if (target < minimum)
            target = minimum;
        else if (target > MaximumPrimaryPermille)
            target = MaximumPrimaryPermille;

        if (target > previous)
        {
            const u32 step = std::min(
                target - previous, MaximumCorrectionPermille);
            PrimaryPermille_ = previous + step;
        }
        else
        {
            const u32 step = std::min(
                previous - target, MaximumCorrectionPermille);
            PrimaryPermille_ = previous - step;
        }
        return PrimaryPermille_ != previous;
    }

private:
    static u64 Smooth(u64 current, u64 sample) noexcept
    {
        return sample >= current ?
            current + ((sample - current) >> 2) :
            current - ((current - sample) >> 2);
    }

    u32 PrimaryPermille_ = DefaultPrimaryPermille;
    u32 MinimumPrimaryPermille_ = MinimumPrimaryPermille;
    u64 PrimaryEmaNs_ = 0;
    u64 SecondaryEmaNs_ = 0;
    u32 Samples_ = 0;
    u32 DawnLag_ = 0;
};

class SoftRenderer;

class SoftTexcacheLoader
{
public:
    bool TrackOpacity = false;
    bool TrackCells = false;
    size_t CellWords(u32 width, u32 height) const noexcept
    {
        // Only 128-wide textures fit exactly in 32 columns of four.
        return TrackCells && TrackOpacity && width == 128 && height >= 2 &&
               height <= 256 && !(height & (height - 1)) ? height / 2 : 0;
    }
    bool CacheTileTints = false;
    static constexpr size_t TileTintWords = 16 * 16 + 1;
    size_t LayerStride(u32 width, u32 height) const noexcept
    {
        const size_t original = size_t(width) * height + height + unsigned(TrackOpacity);
        return original + CellWords(width, height) + ((CacheTileTints && width == 16 && height == 16) ? TileTintWords : 0u);
    }
    const u32* PrepareTinted16(const u32* pixels, u32 tint) const;
    u64 DecodedRevision() const noexcept { return Revision; }
private:
    // At wrap, zero selects byte comparisons for the remainder of this loader's life.
    void InvalidateRevision() noexcept { if (Revision) ++Revision; }
    u64 Revision = 1;
public:
    u32* GenerateTexture(u32 width, u32 height, u32 layers);
    void UploadTexture(
        u32* handle, u32 width, u32 height, u32 layer, void* data);
    void DeleteTexture(u32* handle);
};

using SoftTexcache = Texcache<SoftTexcacheLoader, u32*>;

class NDS4MiSTerBackgroundRowCache;
class NDS4MiSTerBackgroundSpanCache;

class SoftRenderer3D : public Renderer3D
{
    friend struct fpga3d::CompactRenderer;
public:
    bool DumpCompletedInputs(const char* path) const;
    void RecordPalettePhase215();
    SoftRenderer3D(melonDS::GPU3D& gpu3D, SoftRenderer& parent) noexcept;
    ~SoftRenderer3D() override;
    void Reset() override;

    void SetThreaded(bool threaded) noexcept;
    void SetFullFrameCompletion(bool fullFrame) noexcept
    {
        FullFrameCompletion = fullFrame;
    }
    [[nodiscard]] bool IsThreaded() const noexcept { return Threaded; }
    bool RequestFrameCancellation() noexcept;
    [[nodiscard]] bool WasFrameCanceled() const noexcept
    {
        // Sema_RenderDone is the completion fence; this atomic carries only
        // a control bit and needs no additional ARM memory barrier.
        return RenderFrameCanceled.load(std::memory_order_relaxed);
    }

    void RenderFrame() override;
    void FinishRendering() override;
    void RestartFrame() override;

    u32* GetLine(int line) override;
    // The completed software frame already records every possibly written
    // pixel for the next sparse clear. A raw row with transparent clear can
    // limit 2D composition to the eight-pixel groups touching that interval.
    void LimitComposition(u32 y, const u32* row, int& begin, int& end) const noexcept
    {
        if (!FullFrameCompletion || !RenderFrameFinished || !TransparentBorderReady ||
            WasFrameCanceled() || y >= VisibleScanlines ||
            row != &ColorBuffer[FirstPixelOffset + y * ScanlineWidth])
            return;
        begin = FinalPassMinX[y] & ~7;
        end = FinalPassMaxX[y];
    }
    [[nodiscard]] bool IsFrameIdentical() const noexcept
    {
        return FrameIdentical;
    }
    void GetNativeBufferHashes(u64 hashes[3]) const noexcept;

    void SetupRenderThread();
    void EnableRenderThread();
    void StopRenderThread();

private:
    SoftRenderer& Parent;
    bool PreserveUploadSnapshot = false;
    struct PaletteDiagnostic
    {
        bool Valid = false;
        u8 Banks[9] {};
        u32 Mapping[8] {};
        unsigned PhysicalGNonzero = 0;
        unsigned FlatNonzero = 0;
    } PaletteAt215, PaletteAtStart;
    void RecordPaletteDiagnostic(PaletteDiagnostic& destination);

    friend void GPU3D::DoSavestate(Savestate* file) noexcept;

    // Notes on the interpolator:
    //
    // This is a theory on how the DS hardware interpolates values. It matches hardware output
    // in the tests I did, but the hardware may be doing it differently. You never know.
    //
    // Assuming you want to perspective-correctly interpolate a variable named A across two points
    // in a typical rasterizer, you would calculate A/W and 1/W at each point, interpolate linearly,
    // then divide A/W by 1/W to recover the correct A value.
    //
    // The DS GPU approximates interpolation by calculating a perspective-correct interpolation
    // between 0 and 1, then using the result as a factor to linearly interpolate the actual
    // vertex attributes. The factor has 9 bits of precision when interpolating along Y and
    // 8 bits along X.
    //
    // There's a special path for when the two W values are equal: it directly does linear
    // interpolation, avoiding precision loss from the aforementioned approximation.
    // Which is desirable when using the GPU to draw 2D graphics.

    template<int dir>
    class Interpolator
    {
    public:
        constexpr Interpolator() {}
        constexpr Interpolator(s32 x0, s32 x1, s32 w0, s32 w1, bool wbuffer)
        {
            Setup(x0, x1, w0, w1, wbuffer);
        }

        constexpr void Setup(s32 x0, s32 x1, s32 w0, s32 w1, bool wbuffer)
        {
            this->x0 = x0;
            this->x1 = x1;
            this->xdiff = x1 - x0;
            this->wbuffer = wbuffer;

            // calculate reciprocal for Z interpolation
            // TODO eventually: use a faster reciprocal function?
            if (this->xdiff > 0 &&
                this->xdiff <=
                    static_cast<s32>(NDS4MiSTerRasterReciprocalLimit))
                this->xrecip_z = static_cast<s32>(
                    NDS4MiSTerRasterReciprocal22[this->xdiff]);
            else if (this->xdiff != 0)
                this->xrecip_z = (1<<22) / this->xdiff;
            else
                this->xrecip_z = 0;

            // linear mode is used if both W values are equal and have
            // low-order bits cleared (0-6 along X, 1-6 along Y)
            u32 mask = dir ? 0x7E : 0x7F;
            if ((w0 == w1) && !(w0 & mask) && !(w1 & mask))
                this->linear = true;
            else
                this->linear = false;

            // Linear interpolation reuses xdiff for every attribute and
            // pixel on this edge/scanline. Precompute floor(2^32/xdiff)
            // once so the hot path can use UMULL plus an exact remainder
            // correction instead of Cortex-A9 software division.
            this->linear_reciprocal = 0;
            if (this->linear && this->xdiff > 1)
            {
                if (this->xdiff <=
                    static_cast<s32>(NDS4MiSTerRasterReciprocalLimit))
                    this->linear_reciprocal =
                        NDS4MiSTerRasterMagic[this->xdiff];
                else
                {
                    const u32 divisor = static_cast<u32>(this->xdiff);
                    const u32 quotient = 0xFFFFFFFFu / divisor;
                    const u32 remainder = 0xFFFFFFFFu - quotient * divisor;
                    this->linear_reciprocal =
                        quotient + (remainder == divisor - 1);
                }
            }

            if (dir)
            {
                // along Y

                this->w0n = w0 >> 1;
                this->w0d = (w0 + ((w0 & ~w1) & 1)) >> 1;
                this->w1d = w1 >> 1;

                this->shift = 9;
            }
            else
            {
                // along X

                this->w0n = w0;
                this->w0d = w0;
                this->w1d = w1;

                this->shift = 8;
            }
            // FinalW is normalized to 16 bits before rasterization. With a
            // maximum 256-pixel X span or 192-pixel Y span, the recurrence
            // numerator, denominator, and remainder are therefore bounded
            // well inside signed 32-bit range. Cache both constant steps so
            // the per-pixel path does not repeat a subtract and shift or use
            // Cortex-A9's more expensive 64-bit bookkeeping.
            this->factor_numerator_step = this->w0n << this->shift;
            this->factor_denominator_step = this->w0d - this->w1d;
            this->factor_valid = false;
        }

        // Only for a linear span whose depth is invariant. Neither its
        // attributes nor its depth consumes yfactor. Invalidate the cached
        // factor so a later generic edge pixel resynchronizes normally.
        [[gnu::always_inline]] inline void SetLinearX(s32 x)
        {
            assert(linear);
            this->x = x - x0;
            factor_valid = false;
        }

        // Within an active map edge the nine-bit weight is at most
        // 512. Compute floor(n / (2d)) with the bounded eight-bit
        // divider and recover the low bit from its exact remainder.
        // With normalized 16-bit W and at most 192 display rows, the
        // positive divisor is at most 192*32768. The perspective ratio
        // never exceeds 512. Round the divisor down to its high ten bits.
        // This can raise the quotient by at most one. The normalized
        // numerator is below 524288 so the upward reciprocal error stays
        // below 1/1023. One product test restores the exact result.
        [[gnu::always_inline]] static inline u32 ModelRowWeight(u32 num, u32 den)
        {
            const u32 shift = 22u - __builtin_clz(den);
            const u32 index = (den >> shift) - NDS4MiSTerPerspectiveMagicBase;
            const u32 q = (u64(num >> shift) * NDS4MiSTerPerspectiveCeilMagic[index]) >> 32;
            return q - (q * den > num);
        }

        template<bool Dense = false>
        [[gnu::always_inline]] inline void SetMapRow(s32 row)
        {
            static_assert(dir == 1);
            const u32 pos = u32(row - x0);
            if (xdiff <= 0 || pos >= u32(xdiff) || (linear && !wbuffer))
                return SetX(row);
            const u32 den = pos * u32(w0d) + (u32(xdiff)-pos)*u32(w1d);
            if (den == 0 || den > 0x00ffff00u) return SetX(row);
            const u32 num = pos * u32(factor_numerator_step);
            if constexpr (Dense)
            {
                if (den >= 512 && den <= 192u*32768u)
                {
                    x = s32(pos);
                    yfactor = ModelRowWeight(num, den);
                    factor_valid = false;
                    return;
                }
            }
            const u32 even = NDS4MiSTerDivideFactorDeltaExact(num >> 1, den) << 1;
            x = s32(pos);
            yfactor = even + (num - even*den >= den);
            factor_valid = false;
        }

        constexpr void SetX(s32 x)
        {
            x -= x0;
            this->x = x;
            if ((xdiff != 0) && ((!linear) || wbuffer))
            {
                if (factor_valid && x == factor_x + 1)
                {
                    if (!NDS4MiSTerAdvancePerspectiveFactor(
                        yfactor, factor_denominator, factor_remainder,
                        factor_numerator_step, factor_denominator_step))
                    {
                        factor_valid = false;
                        return;
                    }
                }
                else
                {
                    u32 num = (x * w0n) << shift;
                    u32 den = (x * w0d) + ((xdiff-x) * w1d);

                    // The first pixel, or a nonconsecutive visible pixel,
                    // retains the exact division. Consecutive pixels update
                    // its quotient and remainder incrementally above.
                    if (den == 0)
                    {
                        yfactor = 0;
                        factor_valid = false;
                        return;
                    }
                    yfactor = NDS4MiSTerDivideU32Exact(num, den);
                    factor_denominator = den;
                    factor_remainder = static_cast<s32>(
                        num - yfactor * den);
                }
                factor_x = x;
                factor_valid = true;
            }
        }

        // A clipped span or a stencil hole occasionally resumes at a
        // nonconsecutive pixel. Keep that exact setup out of the interior
        // pixel loop: its bounded divide is substantially larger than the
        // ordinary one-pixel recurrence and inlining both paths raises ARM32
        // register pressure enough to risk spilling the live span state.
        [[gnu::noinline]] void SetPerspectiveXResync(s32 x)
        {
            const u32 num = (x * w0n) << shift;
            const u32 den = (x * w0d) + ((xdiff-x) * w1d);
            if (den == 0)
            {
                yfactor = 0;
                factor_valid = false;
                return;
            }
            // Along X, x is within the polygon span, so this perspective
            // factor is mathematically bounded to 0..256. Use the exact
            // binary32 estimate/correction path here too; the generic
            // interpolator retains the unrestricted divide.
            yfactor = NDS4MiSTerDivideFactorDeltaExact(num, den);
            factor_denominator = den;
            factor_remainder = static_cast<s32>(num - yfactor * den);
            factor_x = x;
            factor_valid = true;
        }

        template<bool KnownPerspective = false>
        [[gnu::always_inline, gnu::hot]] inline void SetXFast(s32 x)
        {
            x -= x0;
            this->x = x;
            // The opaque batch is entered only after IsPerspective(). Its
            // noinline boundary otherwise hides that invariant from ARM's
            // optimizer, leaving mode loads/branches in every pixel lane.
            if constexpr (!KnownPerspective)
            {
                if (xdiff == 0 || (linear && !wbuffer)) return;
            }
            else
            {
                assert(xdiff > 0 && !linear);
            }

            // Interior pixels overwhelmingly advance by one X coordinate.
            // Expose that small exact recurrence directly to the raster loop
            // while leaving the uncommon resynchronization divide out of
            // line. NDS4MiSTerNormalizePerspectiveFactorWide remains
            // separately noinline for corrections larger than one step.
            if (__builtin_expect(factor_valid && x == factor_x + 1, 1))
            {
                if (!NDS4MiSTerAdvancePerspectiveFactorFast(
                    yfactor, factor_denominator, factor_remainder,
                    factor_numerator_step, factor_denominator_step))
                {
                    factor_valid = false;
                    return;
                }
                factor_x = x;
                return;
            }

            SetPerspectiveXResync(x);
        }

        [[gnu::always_inline, gnu::hot]] inline u32
        PerspectiveFactor() const noexcept
        {
            return yfactor;
        }

#if defined(__arm__) && defined(__ARM_NEON)
        // For X in (0,256), F = X + floor(X*(256-X)*(W0-W1)/D),
        // D = X*W0 + (256-X)*W1. X*(256-X) <= 16384 and D >=
        // 256*min(W0,W1). Under the strict bound below the correction
        // is -1 on descending W, and zero otherwise. Exclude both ends.
        inline bool UnitWSpan(s32 firstX, s32 endX) const noexcept
        {
            static_assert(dir == 0);
            if (xdiff != 256 || linear || firstX <= x0 || endX > x1 ||
                u32(w0n) > 65535u || u32(w1d) > 65535u) return false;
            const s32 lo = std::min(w0n, w1d);
            return 64 * (std::max(w0n, w1d) - lo) < lo;
        }
        inline u32 UnitWFactor(s32 absoluteX) const noexcept
        {
            return u32(absoluteX - x0 - (w0n < w1d));
        }
        inline bool CanBatchPerspectiveFactors(s32 firstX, s32 endX) const noexcept
        {
            static_assert(dir == 0);
            return xdiff >= 3 && xdiff <= 256 && !linear &&
                firstX >= x0 && endX <= x1 + 1 &&
                u32(w0n) <= 65535 && u32(w1d) <= 65535;
        }

        [[gnu::always_inline, gnu::hot]] inline void
        GetPerspectiveFactors4(s32 firstX, u32* factors) const noexcept
        {
            static_assert(dir == 0);
            NDS4MiSTerPerspectiveFactors4(firstX - x0, xdiff, w0n, w1d, factors);
        }

        [[gnu::always_inline]] inline void
        GetApproximateFactors4(s32 firstX, u32* factors) const noexcept;

        [[gnu::always_inline]] inline void
        GetCorrectedFactors4(s32 firstX, u32* factors) const noexcept;

        inline void RestoreExactPerspectiveX(s32 absoluteX) noexcept
        {
            this->x = absoluteX - x0;
            SetPerspectiveXResync(this->x);
        }

        [[gnu::always_inline, gnu::hot]] inline void
        SetPerspectiveBatchX(s32 x, u32 factor) noexcept
        {
            this->x = x - x0;
            yfactor = factor;
        }

        inline void FinishPerspectiveBatch() noexcept
        {
            // Rebuild the exact recurrence state once at the batch's end so
            // scalar tail pixels continue without a new divide. No caller
            // reads this state between SetPerspectiveBatchX and this fence.
            const u32 numerator = static_cast<u32>(x * w0n) << shift;
            const u32 denominator = x * w0d + (xdiff - x) * w1d;
            factor_denominator = denominator;
            factor_remainder = numerator - yfactor * denominator;
            factor_x = x;
            factor_valid = denominator != 0;
        }
#endif

        [[gnu::always_inline]] inline bool LinearTriangleScale(s32& q) const
        {
            if (!xdiff) { q = 0; return true; }
            if (!linear || u32(xdiff) > 255 || u32(x) > u32(xdiff)) return false;
            q = x == xdiff ? 0x7fffffff : s32((u32(x) * linear_reciprocal + 128u) >> 1);
            return true;
        }

        // RenderPolygonScanline evaluates five attributes at both polygon
        // edges, so leaving this helper out of line costs ten calls for every
        // polygon scanline.  Keep the exact DS interpolation math, but expose
        // the already-prepared mode/reciprocal state to the caller so ARM can
        // specialize those repeated edge evaluations in place.
        [[gnu::always_inline, gnu::hot]] constexpr inline s32
        Interpolate(s32 y0, s32 y1) const
        {
            // A perspective Y edge uses nine fractional bits. The floor of a
            // signed delta gives the DS descending-endpoint rounding directly.
            if constexpr (dir == 1)
                if (!linear && xdiff && yfactor <= 512)
                    return y0 + (((y1 - y0) * static_cast<s32>(yfactor)) >> 9);
            if (xdiff == 0 || y0 == y1) return y0;

            if (!linear)
            {
                // perspective-correct approx. interpolation
                if (y0 < y1)
                    return y0 + (((y1-y0) * yfactor) >> shift);
                else
                    return y1 + (((y0-y1) * ((1<<shift)-yfactor)) >> shift);
            }
            else
            {
                // linear interpolation
                // Native DS raster coordinates span at most 512 steps and
                // every value passed here is 16-bit (W, color, or texture
                // coordinate). Use the reciprocal prepared by Setup; the
                // correction preserves integer division exactly.
                if (y0 < y1)
                    return y0 + divideLinear(
                        static_cast<s64>(y1-y0) * x, xdiff);
                else
                    return y1 + divideLinear(
                        static_cast<s64>(y0-y1) * (xdiff - x), xdiff);
            }
        }

        // A qualified map edge uses one nine-bit perspective fraction
        // for the color channels and both signed texture coordinates.
        [[gnu::always_inline]] inline bool MapFraction(s32& f) const noexcept
        {
            static_assert(dir == 1);
            if (linear || !xdiff || yfactor > 512) return false;
            f = s32(yfactor);
            return true;
        }

        [[gnu::always_inline]] static inline void MapAttributes(
            s32 f, const Vertex& a, const Vertex& b,
            s32& r, s32& g, s32& blue, s32& s, s32& t) noexcept
        {
            // The delta between two signed 16-bit values times 512
            // fits in 26 bits. Arithmetic shift preserves descending ties.
            const auto mix = [f](s32 x, s32 y) { return x + (((y - x) * f) >> 9); };
            r = mix(a.FinalColor[0], b.FinalColor[0]);
            g = mix(a.FinalColor[1], b.FinalColor[1]);
            blue = mix(a.FinalColor[2], b.FinalColor[2]);
            s = mix(a.TexCoords[0], b.TexCoords[0]);
            t = mix(a.TexCoords[1], b.TexCoords[1]);
        }

        constexpr s32 InterpolateZ(s32 z0, s32 z1) const
        {
            if (xdiff == 0 || z0 == z1) return z0;

            if (wbuffer)
            {
                // W-buffering: perspective-correct approx. interpolation
                if (z0 < z1)
                    return z0 + (((s64)(z1-z0) * yfactor) >> shift);
                else
                    return z1 + (((s64)(z0-z1) * ((1<<shift)-yfactor)) >> shift);
            }
            else
            {
                // Z-buffering: linear interpolation
                // still doesn't quite match hardware...
                s32 base = 0, disp = 0, factor = 0;

                if (z0 < z1)
                {
                    base = z0;
                    disp = z1 - z0;
                    factor = x;
                }
                else
                {
                    base = z1;
                    disp = z0 - z1,
                    factor = xdiff - x;
                }

                if (dir)
                {
                    // Keep the leading ten bits of this positive depth difference.
                    // The low-bit mask gives differences below 1024 a zero shift.
                    const int shift = 22 - __builtin_clz(static_cast<u32>(disp) | 0x3FFu);
                    disp >>= shift;
                    return base + ((((s64)disp * factor * xrecip_z) >> 22) << shift);
                }
                else
                {
                    disp >>= 9;
                    return base + (((s64)disp * factor * xrecip_z) >> 13);
                }
            }
        }

        class SpanDepthInterpolator
        {
        public:
            constexpr SpanDepthInterpolator(
                const Interpolator& parent, s32 z0, s32 z1) noexcept
                : Parent(parent), Z0(z0), Z1(z1),
                  ZRecurrence(z0, z1, parent.xdiff, parent.xrecip_z)
            {
            }

            [[gnu::always_inline]] inline bool
            StartLinearDepth(s32 x, NDS4MiSTerZSpanInterpolator::FixedStep& state) const noexcept
            {
                if (Parent.wbuffer) return false;
                state = ZRecurrence.StartFixedStep(x - Parent.x0, Parent.xdiff);
                return true;
            }

            [[gnu::always_inline]] inline bool
            GetLinearConstantDepth(s32& depth) const noexcept
            {
                if (!Parent.linear || Parent.xdiff <= 0 || Z0 != Z1)
                    return false;
                depth = Z0;
                return true;
            }

            [[gnu::always_inline, gnu::hot]] constexpr inline s32
            Interpolate() noexcept
            {
                // W-buffering follows the perspective factor maintained by
                // SetX and remains on the existing reference path.  Native
                // Z-buffer spans use the exact quotient/remainder recurrence.
                if (Parent.wbuffer)
                    return Parent.InterpolateZ(Z0, Z1);
                return ZRecurrence.Interpolate(Parent.x, Parent.xdiff);
            }

#if defined(__arm__) && defined(__ARM_NEON)
            [[gnu::always_inline]] inline bool GetNativeZFour(s32 firstX, s32* depths) const noexcept
            {
                if (Parent.wbuffer) return false;
                ZRecurrence.InterpolateFour(firstX - Parent.x0, Parent.xdiff, depths);
                return true;
            }

            inline uint32x4_t BeginDepthRun(u32 first, uint32x4_t& increment) const noexcept
            {
                // Interpolate Z as an unsigned numerator. Valid values always
                // lie in [0, 0xffffff00]. Descending deltas wrap modulo 2^32.
                const u32 dz = u32(Z1)-u32(Z0);
                const u32 start = u32(Z0)*256u + dz*first;
                const uint32x4_t lanes = {start,start+dz,start+2*dz,start+3*dz};
                increment = vdupq_n_u32(4u*dz);
                return lanes;
            }

            inline bool CanBatchPerspectiveDepth4() const noexcept
            {
                return Parent.wbuffer && Parent.xdiff > 0 && !Parent.linear &&
                    Parent.shift == 8 && (u32(Z0) | u32(Z1)) <= 0xFFFFFFu;
            }

            [[gnu::always_inline, gnu::hot]] inline void
            InterpolatePerspectiveDepthBatch4(const u32* factors, s32* depths) const noexcept
            {
                assert(CanBatchPerspectiveDepth4());
                const bool ascending = Z0 < Z1;
                const u32 base = ascending ? Z0 : Z1;
                const u32 delta = ascending ? Z1 - Z0 : Z0 - Z1;
                uint32x4_t selected = vld1q_u32(factors);
                if (!ascending)
                    selected = vsubq_u32(vdupq_n_u32(256), selected);
                // Factors<=256 and depth endpoints<=0xFFFFFF: the product
                // fits unsigned32 exactly, including the maximum boundary.
                // This is the existing s64 W-depth formula, four lanes at once.
                const uint32x4_t z = vaddq_u32(vdupq_n_u32(base),
                    vshrq_n_u32(vmulq_n_u32(selected, delta), 8));
                vst1q_s32(depths, vreinterpretq_s32_u32(z));
            }
#endif

        private:
            const Interpolator& Parent;
            s32 Z0;
            s32 Z1;
            NDS4MiSTerZSpanInterpolator ZRecurrence;
        };

        class SpanInterpolator
        {
        public:
            constexpr SpanInterpolator(
                const Interpolator& parent,
                s32 r0, s32 r1, s32 g0, s32 g1, s32 b0, s32 b1,
                s32 s0, s32 s1, s32 t0, s32 t1, bool primeShort = false)
                : Parent(parent)
            {
                const s32 first[5] = {r0, g0, b0, s0, t0};
                const s32 second[5] = {r1, g1, b1, s1, t1};
                // A one- or two-pixel linear span has divisor 1 or 2. Seed
                // the recurrence one position before the left endpoint so
                // its first sample takes the ordinary one-step path. The
                // first descending numerator carries the bias width - 1.
                // Clipped or revisited samples use the normal exact resync.
                const u32 shift = static_cast<u32>(Parent.xdiff) - 1;
                if (primeShort && Parent.linear && shift <= 1)
                {
                    for (int i = 0; i < 5; ++i)
                    {
                        const bool up = first[i] < second[i];
                        const u32 delta = up ? u32(second[i] - first[i]) : u32(first[i] - second[i]);
                        const s32 q = static_cast<s32>(delta >> shift);
                        const u32 rem = delta & shift;
                        Ascending[i] = up;
                        Base[i] = up ? first[i] : second[i];
                        Delta[i] = delta;
                        StepQuotient[i] = up ? q : -q;
                        StepRemainder[i] = rem;
                        StepSign[i] = up ? 1 : -1;
                        Current[i] = up ? first[i] - q - s32(rem) : first[i] + q;
                        Remainder[i] = up ? rem : shift - rem;
                    }
                    LastX = -1;
                    Valid = true;
                    return;
                }
                for (int i = 0; i < 5; ++i)
                {
                    Ascending[i] = first[i] < second[i];
                    Base[i] = Ascending[i] ? first[i] : second[i];
                    Delta[i] = static_cast<u32>(
                        Ascending[i] ? second[i] - first[i] :
                            first[i] - second[i]);
                }
                // SetX changes position/factor, never the parent's mode.
                // Perspective spans only read Base/Delta/Ascending. Avoid
                // constructing five unused linear quotient/remainder states.
                if (Parent.linear)
                {
                    for (int i = 0; i < 5; ++i)
                    {
                        StepQuotient[i] = 0;
                        StepRemainder[i] = 0;
                        StepSign[i] = Ascending[i] ? 1 : -1;
                        Current[i] = Base[i];
                        Remainder[i] = 0;
                        if (Parent.xdiff > 0 && Delta[i] != 0)
                        {
                            const s32 stepQuotient = static_cast<s32>(
                                Parent.divideSpanLinear(Delta[i]));
                            const s32 stepRemainder = static_cast<s32>(Delta[i]) -
                                stepQuotient * Parent.xdiff;
                            StepQuotient[i] = Ascending[i] ? stepQuotient :
                                -stepQuotient;
                            StepRemainder[i] = static_cast<u32>(stepRemainder);
                        }
                    }
                }
                LastX = 0;
                Valid = false;
            }

            [[gnu::always_inline, gnu::hot]] inline bool
            IsPerspective() const noexcept
            {
                return Parent.xdiff > 0 && !Parent.linear;
            }

            // An integral step has no quotient/remainder rounding at any X.
            // Keep coordinates in registers across depth-rejected pixels;
            // the following generic edge must recompute its own recurrence.
            [[gnu::always_inline]] inline bool
            PrepareIntegralTextureSpan(
                s32 firstX, s32& s, s32& t, s32& stepS, s32& stepT) noexcept
            {
                if (!Parent.linear || Parent.xdiff <= 0 ||
                    StepRemainder[3] || StepRemainder[4])
                    return false;
                const s32 relativeX = firstX - Parent.x0;
                stepS = StepQuotient[3];
                stepT = StepQuotient[4];
                s = Base[3] + (Ascending[3] ? 0 : static_cast<s32>(Delta[3])) + stepS * relativeX;
                t = Base[4] + (Ascending[4] ? 0 : static_cast<s32>(Delta[4])) + stepT * relativeX;
                Valid = false;
                return true;
            }

            struct LinearTexture
            {
                u32 S, T, StepS, StepT;
            };

            // For d <= 256, rounding the signed 16.16 step upward introduces
            // less than d/65536 <= 1/d error over the whole span. Every exact
            // fraction is a multiple of 1/d, so its floor cannot change.
            // Unsigned wrap preserves the signed 16-bit texture coordinate.
            bool PrepareLinearTexture(s32 firstX, s32 endX, LinearTexture& out)
            {
                const s32 d = Parent.xdiff;
                if (!Parent.linear || d <= 0 || d > 256 ||
                    firstX < Parent.x0 || endX - 1 > Parent.x1)
                    return false;
                PrepareLinearAttribute(3, firstX, out.S, out.StepS);
                PrepareLinearAttribute(4, firstX, out.T, out.StepT);
                Valid = false;
                return true;
            }

            struct LinearColorTexture {
                u32 value[5], step[5];
            };

            bool PrepareLinearColorTexture(s32 firstX, s32 endX, LinearColorTexture& out)
            {
                if (!Parent.linear || Parent.xdiff <= 0 || Parent.xdiff > 256 ||
                    firstX < Parent.x0 || endX - 1 > Parent.x1)
                    return false;
                for (unsigned i = 0; i < 3; ++i)
                    if (Base[i] < 0 || static_cast<u32>(Base[i]) + Delta[i] > 511)
                        return false;
                for (unsigned i = 0; i < 5; ++i)
                    PrepareLinearAttribute(i, firstX, out.value[i], out.step[i]);
                Valid = false;
                return true;
            }

            struct PerspectiveBatchCoefficients
            {
                s32 Origin256[5];
                s32 SignedDelta[5];
            };

            [[gnu::always_inline]] inline PerspectiveBatchCoefficients
            PreparePerspectiveBatch() const noexcept
            {
                assert(Parent.shift == 8);
                PerspectiveBatchCoefficients result;
                for (int i = 0; i < 5; ++i)
                {
                    const s32 delta = static_cast<s32>(Delta[i]);
                    const s32 origin = Base[i] + (Ascending[i] ? 0 : delta);
                    result.Origin256[i] = origin * 256;
                    result.SignedDelta[i] = Ascending[i] ? delta : -delta;
                }
                return result;
            }

            [[gnu::always_inline]] inline bool
            GetConstantColor(u32& packedColor) const noexcept
            {
                if (Delta[0] | Delta[1] | Delta[2])
                    return false;
                packedColor = (static_cast<u32>(Base[0]) >> 3) |
                    ((static_cast<u32>(Base[1]) >> 3) << 8) |
                    ((static_cast<u32>(Base[2]) >> 3) << 16);
                return true;
            }

            // Raw texture coordinates are in sixteenths of a texel. Keep the
            // eight extra factor bits until the final integer address step.
            inline bool ColumnStep(u32 f, s32& s, s32& t, s32& dt) const noexcept
            {
                if (Base[3] < -32768 || Base[3] > 32767 ||
                    Base[4] < -32768 || Base[4] > 32767 ||
                    Delta[3] > 15u-(u32(Base[3])&15u) ||
                    Delta[4] > u32(32767-Base[4])) return false;
                s = Base[3] >> 4;
                dt = Ascending[4] ? s32(Delta[4]) : -s32(Delta[4]);
                t = Base[4]*256 + s32(Delta[4])*s32(Ascending[4]?f:256-f);
                return true;
            }

            [[gnu::always_inline]] inline bool
            GetConstantTextureT(s16& coordinate) const noexcept
            {
                if (Delta[4]) return false;
                coordinate = static_cast<s16>(Base[4]);
                return true;
            }

#if defined(__arm__) && defined(__ARM_NEON)
            [[gnu::always_inline, gnu::hot]] inline void
            InterpolatePerspectiveBatch4(
                const u32* factors, u32* vertexColors,
                s16* textureS, s16* textureT,
                bool constantColor, u32 packedSpanColor,
                const PerspectiveBatchCoefficients& coefficients) const noexcept
            {
                const int32x4_t ascendingFactors =
                    vreinterpretq_s32_u32(vld1q_u32(factors));

                uint32x4_t packedColor;
                if (constantColor)
                    packedColor = vdupq_n_u32(packedSpanColor);
                else
                {
                    const int32x4_t red = InterpolatePerspectiveAttribute4(
                        0, ascendingFactors, coefficients);
                    const int32x4_t green = InterpolatePerspectiveAttribute4(
                        1, ascendingFactors, coefficients);
                    const int32x4_t blue = InterpolatePerspectiveAttribute4(
                        2, ascendingFactors, coefficients);
                    packedColor = vorrq_u32(
                        vshrq_n_u32(vreinterpretq_u32_s32(red), 3),
                        vorrq_u32(
                            vshlq_n_u32(vshrq_n_u32(
                                vreinterpretq_u32_s32(green), 3), 8),
                            vshlq_n_u32(vshrq_n_u32(
                                vreinterpretq_u32_s32(blue), 3), 16)));
                }
                const int32x4_t texS = InterpolatePerspectiveAttribute4(
                    3, ascendingFactors, coefficients);
                const int32x4_t texT = InterpolatePerspectiveAttribute4(
                    4, ascendingFactors, coefficients);

                vst1q_u32(vertexColors, packedColor);
                vst1_s16(textureS, vmovn_s32(texS));
                vst1_s16(textureT, vmovn_s32(texT));
            }
#endif

            template<int FirstAttribute = 0, bool KnownLinear = false, bool ConstantTextureT = false>
            constexpr void Interpolate(s32* values)
            {
                static_assert(FirstAttribute == 0 || FirstAttribute == 3);
                static_assert(!ConstantTextureT || (FirstAttribute == 3 && KnownLinear));
                constexpr int EndAttribute = ConstantTextureT ? 4 : 5;
                if constexpr (ConstantTextureT)
                {
                    assert(Delta[4] == 0);
                    // T remains at its exact base while S advances shared
                    // LastX/Valid. A later generic edge can resume T safely:
                    // its zero step and bounded remainder cannot change it.
                    values[4] = Base[4];
                }
                // The constant-depth interior dispatcher already proved a
                // positive-width linear span. Carry that proof into this
                // loop instead of rechecking its mode for every texel.
                assert(!KnownLinear || (Parent.linear && Parent.xdiff > 0));
                // FirstAttribute=3 is only used after exact RGB equality was
                // established for the whole span. Its RGB Current state is
                // invariant (Base), so sharing LastX with a later generic
                // edge pixel is safe even when depth rejection skipped pixels.
                if (!KnownLinear && Parent.xdiff == 0)
                {
                    for (int i = FirstAttribute; i < EndAttribute; ++i)
                        values[i] = Base[i];
                    return;
                }

                if (!KnownLinear && !Parent.linear)
                {
                    // The span constructor has already reduced every
                    // attribute pair to Base/Delta/Ascending.  Rebuilding
                    // both endpoints and re-entering generic Interpolate for
                    // all five values repeats its equality, mode, and order
                    // decisions for every pixel.  Select the same DS
                    // perspective factor directly; native 16-bit attributes
                    // keep Delta*factor well within u32.
                    const u32 ascendingFactor = Parent.yfactor;
                    const u32 descendingFactor =
                        (1u << Parent.shift) - ascendingFactor;
                    for (int i = FirstAttribute; i < EndAttribute; ++i)
                    {
                        const u32 factor = Ascending[i] ?
                            ascendingFactor : descendingFactor;
                        values[i] = Base[i] + static_cast<s32>(
                            (Delta[i] * factor) >> Parent.shift);
                    }
                    return;
                }

                const s32 currentX = Parent.x;
                if (Valid && currentX == LastX + 1)
                {
                    for (int i = FirstAttribute; i < EndAttribute; ++i)
                    {
                        Current[i] += StepQuotient[i];
                        Remainder[i] += StepRemainder[i];
                        if (Remainder[i] >=
                            static_cast<u32>(Parent.xdiff))
                        {
                            Current[i] += StepSign[i];
                            Remainder[i] -= Parent.xdiff;
                        }
                    }
                }
                else
                {
                    for (int i = FirstAttribute; i < EndAttribute; ++i)
                    {
                        // This span is clipped inside a native 256-pixel row:
                        // Delta is a 16-bit attribute difference and currentX
                        // is 0..xdiff, so the complete numerator fits in u32.
                        const u32 numerator =
                            Delta[i] * static_cast<u32>(currentX) +
                            (Ascending[i] ? 0u :
                                static_cast<u32>(Parent.xdiff - 1));
                        const s32 progress = static_cast<s32>(
                            Parent.divideSpanLinear(numerator));
                        Remainder[i] = numerator -
                            static_cast<u32>(progress) *
                                static_cast<u32>(Parent.xdiff);
                        Current[i] = Ascending[i] ?
                            Base[i] + progress :
                            Base[i] + static_cast<s32>(Delta[i]) - progress;
                    }
                }

                LastX = currentX;
                Valid = true;
                for (int i = FirstAttribute; i < EndAttribute; ++i)
                    values[i] = Current[i];
            }

            // The cached raster path consumes the five interpolated values
            // immediately. Give its compiler-visible local temporary a
            // non-aliasing lifetime so LTO can keep the values in registers
            // instead of copying them through the caller-owned spanValues
            // array and loading them back for packing.
            template<bool ConstantColor = false, bool KnownLinear = false, bool ConstantTextureT = false>
            [[gnu::always_inline, gnu::hot]] inline void
            InterpolateCachedPixel(
                u32& vertexColor, s16& textureS, s16& textureT,
                u32 packedSpanColor = 0)
            {
                static_assert(!ConstantTextureT || (ConstantColor && KnownLinear));
                s32 values[5];
                if constexpr (ConstantColor)
                {
                    assert((Delta[0] | Delta[1] | Delta[2]) == 0);
                    Interpolate<3, KnownLinear, ConstantTextureT>(values);
                    vertexColor = packedSpanColor;
                    textureS = static_cast<s16>(values[3]);
                    textureT = static_cast<s16>(values[4]);
                }
                else
                {
                    Interpolate<0, KnownLinear>(values);
                    NDS4MiSTerPackCachedSpanValues(
                        values, vertexColor, textureS, textureT);
                }
            }

        private:
            void PrepareLinearAttribute(unsigned i, s32 firstX, u32& value, u32& step)
            {
                const s32 d = Parent.xdiff;
                const u32 origin = static_cast<u32>(Base[i]) +
                    (Ascending[i] ? 0u : Delta[i]);
                const u32 fraction = StepRemainder[i] << 16;
                step = static_cast<u32>(StepQuotient[i]) << 16;
                if (Ascending[i])
                    step += Parent.divideSpanLinear(fraction + d - 1);
                else
                    step -= Parent.divideSpanLinear(fraction);
                value = (origin << 16) + step * static_cast<u32>(firstX - Parent.x0);
            }

#if defined(__arm__) && defined(__ARM_NEON)
            [[gnu::always_inline, gnu::hot]] inline int32x4_t
            InterpolatePerspectiveAttribute4(
                int index, int32x4_t factors,
                const PerspectiveBatchCoefficients& coefficients) const noexcept
            {
                // floor((a*256 + (b-a)*f)/256) is exactly the existing
                // lower-endpoint formula for either direction, including
                // descending negative texture coordinates. Native signed16
                // attributes and f in [0,256] keep every intermediate in s32.
                // Prepare origin/direction once per span, not per four pixels.
                return vshrq_n_s32(vmlaq_n_s32(
                    vdupq_n_s32(coefficients.Origin256[index]), factors,
                    coefficients.SignedDelta[index]), 8);
            }
#endif

            const Interpolator& Parent;
            s32 Base[5];
            u32 Delta[5];
            s32 StepQuotient[5];
            u32 StepRemainder[5];
            s32 StepSign[5];
            s32 Current[5];
            u32 Remainder[5];
            bool Ascending[5];
            s32 LastX;
            bool Valid;
        };

    private:
        constexpr s32 divideSpanLinear(u32 numerator) const
        {
            return static_cast<s32>(NDS4MiSTerDividePreparedU32(
                numerator, static_cast<u32>(xdiff), linear_reciprocal));
        }

        constexpr s32 divideLinear(s64 numerator, s32 denominator) const
        {
            if (denominator == 1) return static_cast<s32>(numerator);
            if (denominator > 1 && numerator >= 0 &&
                numerator <= 0xFFFFFFFFLL)
            {
                return static_cast<s32>(NDS4MiSTerDividePreparedU32(
                    static_cast<u32>(numerator),
                    static_cast<u32>(denominator), linear_reciprocal));
            }
            return static_cast<s32>(numerator / denominator);
        }

        s32 x0, x1, xdiff, x;

        int shift;
        bool linear;
        bool wbuffer;

        s32 xrecip_z;
        s32 w0n, w0d, w1d;
        u32 linear_reciprocal;

        u32 yfactor;
        s32 factor_x;
        s32 factor_numerator_step;
        s32 factor_denominator_step;
        s32 factor_denominator;
        s32 factor_remainder;
        bool factor_valid;
    };


    template<int side>
    class Slope
    {
    public:
        constexpr Slope() {}

        constexpr s32 SetupDummy(s32 x0, bool wbuffer)
        {
            dx = 0;

            this->x0 = x0;
            this->xmin = x0;
            this->xmax = x0;

            Increment = 0;
            XMajor = false;

            Interp.Setup(0, 0, 0, 0, wbuffer);
            Interp.SetX(0);

            xcov_incr = 0;

            return x0;
        }

        constexpr s32 Setup(s32 x0, s32 x1, s32 y0, s32 y1, s32 w0, s32 w1, s32 y, bool wbuffer)
        {
            this->x0 = x0;
            this->y = y;

            if (x1 > x0)
            {
                this->xmin = x0;
                this->xmax = x1-1;
                this->Negative = false;
            }
            else if (x1 < x0)
            {
                this->xmin = x1;
                this->xmax = x0-1;
                this->Negative = true;
            }
            else
            {
                this->xmin = x0;
                this->xmax = this->xmin;
                this->Negative = false;
            }

            xlen = xmax+1 - xmin;
            ylen = y1 - y0;

            // slope increment has a 18-bit fractional part
            // note: for some reason, x/y isn't calculated directly,
            // instead, 1/y is calculated and then multiplied by x
            // TODO: this is still not perfect (see for example x=169 y=33)
            if (ylen == 0)
                Increment = 0;
            else if (ylen == xlen && xlen != 1)
                Increment = 0x40000;
            else
            {
                const s32 yrecip = ylen > 0 &&
                    ylen <= static_cast<s32>(NDS4MiSTerRasterReciprocalLimit)
                    ? static_cast<s32>(NDS4MiSTerRasterReciprocal18[ylen])
                    : (1<<18) / ylen;
                Increment = (x1-x0) * yrecip;
                if (Increment < 0) Increment = -Increment;
            }

            XMajor = (Increment > 0x40000);

            if constexpr (side)
            {
                // right

                if (XMajor)              dx = Negative ? (0x20000 + 0x40000) : (Increment - 0x20000);
                else if (Increment != 0) dx = Negative ? 0x40000 : 0;
                else                     dx = 0;
            }
            else
            {
                // left

                if (XMajor)              dx = Negative ? ((Increment - 0x20000) + 0x40000) : 0x20000;
                else if (Increment != 0) dx = Negative ? 0x40000 : 0;
                else                     dx = 0;
            }

            dx += (y - y0) * Increment;

            s32 x = XVal();

            int interpoffset = (Increment >= 0x40000) && (side ^ Negative);
            Interp.Setup(y0-interpoffset, y1-interpoffset, w0, w1, wbuffer);
            Interp.SetX(y);

            // used for calculating AA coverage
            xlen_reciprocal = 0;
            if (XMajor)
            {
                if (xlen > 1)
                {
                    if (xlen <=
                        static_cast<s32>(NDS4MiSTerRasterReciprocalLimit))
                        xlen_reciprocal = NDS4MiSTerRasterMagic[xlen];
                    else
                    {
                        const u32 divisor = static_cast<u32>(xlen);
                        const u32 quotient = 0xFFFFFFFFu / divisor;
                        const u32 remainder = 0xFFFFFFFFu - quotient * divisor;
                        xlen_reciprocal =
                            quotient + (remainder == divisor - 1);
                    }
                }
                xcov_incr = DivideByXLen(ylen << 10);
            }

            return x;
        }

        void AdvanceVerticalTo(s32 row)
        {
            assert(Increment == 0 && row == y + 8);
            y = row;
            Interp.SetX(row);
        }

        template<bool Dense = false>
        [[gnu::always_inline]] inline s32 StepMap()
        {
            dx += Increment;
            Interp.SetMapRow<Dense>(++y);
            return XVal();
        }

        constexpr s32 Step()
        {
            dx += Increment;
            y++;

            s32 x = XVal();
            Interp.SetX(y);
            return x;
        }

        constexpr s32 XVal() const
        {
            s32 ret = 0;
            if (Negative) ret = x0 - (dx >> 18);
            else          ret = x0 + (dx >> 18);

            if (ret < xmin) ret = xmin;
            else if (ret > xmax) ret = xmax;
            return ret;
        }

        // Non-AA rows still need the exact coverage interval. Only the
        // coverage weights themselves are unused.
        inline s32 OpaqueEdgeLength() const noexcept
        {
            if (!XMajor) return 1;
            return side ^ Negative ? (dx >> 18) - ((dx-Increment) >> 18) :
                   ((dx+Increment) >> 18) - (dx >> 18);
        }

        template<bool swapped>
        constexpr void EdgeParams_XMajor(s32* length, s32* coverage) const
        {
            // only do length calc for right side when swapped as it's
            // only needed for aa calcs, as actual line spans are broken
            if constexpr (!swapped || side)
            {
                if (side ^ Negative)
                    *length = (dx >> 18) - ((dx-Increment) >> 18);
                else
                    *length = ((dx+Increment) >> 18) - (dx >> 18);
            }

            // for X-major edges, we return the coverage
            // for the first pixel, and the increment for
            // further pixels on the same scanline
            s32 startx = dx >> 18;
            if (Negative) startx = xlen - startx;
            if (side)     startx = startx - *length + 1;

            s32 startcov = DivideByXLen(
                ((startx << 10) + 0x1FF) * ylen);
            *coverage = (1<<31) | ((startcov & 0x3FF) << 12) | (xcov_incr & 0x3FF);

            if constexpr (swapped) *length = 1;
        }

        template<bool swapped>
        constexpr void EdgeParams_YMajor(s32* length, s32* coverage) const
        {
            *length = 1;

            if (Increment == 0)
            {
                // for some reason vertical edges' aa values
                // are inverted too when the edges are swapped
                if constexpr (swapped)
                    *coverage = 0;
                else
                    *coverage = 31;
            }
            else
            {
                s32 cov = ((dx >> 9) + (Increment >> 10)) >> 4;
                if ((cov >> 5) != (dx >> 18)) cov = 31;
                cov &= 0x1F;
                if constexpr (swapped)
                {
                    if (side ^ Negative) cov = 0x1F - cov;
                }
                else
                {
                    if (!(side ^ Negative)) cov = 0x1F - cov;
                }

                *coverage = cov;
            }
        }

        template<bool swapped>
        constexpr void EdgeParams(s32* length, s32* coverage) const
        {
            if (XMajor)
                return EdgeParams_XMajor<swapped>(length, coverage);
            else
                return EdgeParams_YMajor<swapped>(length, coverage);
        }

        s32 Increment;
        bool Negative;
        bool XMajor;
        Interpolator<1> Interp;

    private:
        constexpr s32 DivideByXLen(s32 numerator) const
        {
            if (xlen == 1) return numerator;
            if (numerator >= 0)
            {
                const u32 dividend = static_cast<u32>(numerator);
                u32 quotient = static_cast<u32>(
                    (static_cast<u64>(dividend) * xlen_reciprocal) >> 32);
                const u32 remainder =
                    dividend - quotient * static_cast<u32>(xlen);
                quotient += remainder >= static_cast<u32>(xlen);
                return static_cast<s32>(quotient);
            }
            return numerator / xlen;
        }

        s32 x0, xmin, xmax;
        s32 xlen, ylen;
        s32 dx;
        s32 y;

        s32 xcov_incr;
        u32 xlen_reciprocal;
        s32 ycoverage, ycov_incr;
    };

    u32 AlphaBlend(u32 srccolor, u32 dstcolor, u32 alpha) const noexcept;

    struct RendererPolygon
    {
        struct PixelShaderState
        {
            u32 TextureBase;
            u32 TexturePaletteBase;
            const u32* TexturePixels;
            s32 TextureWidth;
            s32 TextureHeight;
            s32 TextureWidthMask;
            s32 TextureHeightMask;
            u8 TextureWidthShift;
            u8 TextureFormat;
            u8 TextureWrapFlags;
            u8 BlendMode;
            u8 PolyAlpha;
            u8 Alpha0;
            bool TextureEnabled;
            bool Highlight;
            bool Wireframe;
            bool CachedModulate;
            bool ConstantVertexColor;
            bool VerticalPair;
            bool LinearTriangle;
            const u16* RectangleTextureX;
            bool FlatRectangle;
            bool PreparedRectangle;
            bool GrayRectangle;
            bool TileColorsPrepared;
            u8 TileRunLength;
            u16 OverlayRowBase;
        };

        Polygon* PolyData;
        PixelShaderState PixelState;
        u32 PolyAttr;
        bool (*DepthTest)(s32 dstz, s32 z, u32 dstattr);

        Slope<0> SlopeL;
        Slope<1> SlopeR;
        s32 XL, XR;
        u32 CurVL, CurVR;
        // Clipped polygons have at most ten vertices. Signed indices preserve
        // the temporary -1 used when walking backwards around the polygon.
        s16 NextVL, NextVR;
        s32 NextEdgeY;
        s32 RectangleStepS, RectangleStepT;
        const u32* TileFirstRow;
        const u32* TintedTileRow;
        const u32* TileFirstAlphaRow;
        s32 TileRowStride;

    };

    struct TextureBindingCache
    {
        const u32* Pixels = nullptr;
        u32 TexParam = 0;
        u32 TexPalette = 0;
    };

    static constexpr int VisibleScanlines = 192;
    static constexpr int MaxRendererPolygons = 2048;
    static constexpr int PolygonMaskWords = MaxRendererPolygons / 32;
    static constexpr int ScheduledPolygonThreshold = 8;
    // Four jobs leave each Cortex-A9 roughly two substantial pieces of work.
    // The former six 32-line jobs improved peak throughput but made completion
    // cadence visibly less even in NSMB despite a 60 FPS average.
    static constexpr int RasterBandLines = 48;
    static constexpr int RasterBandCount =
        VisibleScanlines / RasterBandLines;
    static_assert(RasterBandCount * RasterBandLines == VisibleScanlines);
    static constexpr int RasterBandPolygonThreshold = 24;
    static constexpr int RasterBandEnterFrames = 2;
    static constexpr int RasterBandExitFrames = 8;
    s32 RasterBandBoundaries[RasterBandCount + 1] {0, 48, 96, 144, 192};
    bool WeightedRasterBands = false;
    static constexpr int RasterWorkTileLines = 12;
    static constexpr int RasterWorkTileCount = VisibleScanlines / RasterWorkTileLines;
    u32 RasterTileCosts[RasterWorkTileCount] {};
    u32 RasterTileHistory[RasterWorkTileCount] {};
    bool RasterTileHistoryValid = false;
    bool CollectRasterTileCosts = false;

    struct RasterBandResult
    {
        u64 RenderNs = 0;
        u32 Jobs = 0;
        u32 AdvancedScanlines = 0;
    };

    // Bounded per-frame coordinate tables; overflow keeps the old raster path.
    // Worker polygon copies share immutable tables until both workers finish.
    static constexpr unsigned MaxRectangleTextureXRows = 128;
    std::unique_ptr<std::array<u16, 256>[]> RectangleTextureXRows;
    unsigned RectangleTextureXCount = 0;
    void PrepareRectangleTextureX(RendererPolygon* rp);
    template<bool FrontFacing>
    void RenderRectangleTextureXSpan(RendererPolygon* rp, s32 y,
        s32 firstX, s32 endX, s16 textureT);

    RendererPolygon PolygonList[MaxRendererPolygons];
    u8 PolygonFirstScanline[MaxRendererPolygons];
    u8 PolygonEndScanline[MaxRendererPolygons];
    u16 ScanlineStartOffsets[VisibleScanlines + 1];
    u16 ScanlineEndOffsets[VisibleScanlines + 1];
    u16 ScanlineStartPolygonIndices[MaxRendererPolygons];
    u16 ScanlineEndPolygonIndices[MaxRendererPolygons];
    u16 FinalPassMinX[VisibleScanlines];
    u16 FinalPassMaxX[VisibleScanlines];
    // A constant clear leaves every pixel outside the rendered spans at the
    // same clear value.  Preserve that invariant across frames so the next
    // clear only has to restore spans which the previous raster/final pass
    // could have changed.  Clear-image mode and any clear-state transition
    // deliberately fall back to the original full-buffer path.
    struct PendingClearSpan {
        u16 first, end;
    };
    PendingClearSpan PendingClearRows[VisibleScanlines] {};
    bool OmitEmptyOverlayDamage = false;
    bool TransparentBorderReady = false;
    bool ClearAtRaster = false;
    u32 RasterClearColor = 0;
    u32 RasterClearDepth = 0;
    u32 RasterClearAttr = 0;
    void ClearRasterRow(s32 y, s32 clipStartX, s32 clipEndX);
    bool FpgaKeptClearMetadata = false;
    bool FpgaColorClearPending = false;
    u32 FpgaClearColor = 0;
    bool SparseClearEnabled = true;
    bool SparseClearStateValid = false;
    u32 SparseClearAttr1 = 0;
    u32 SparseClearAttr2 = 0;
    u32 ActivePolygonMask[PolygonMaskWords];
    int ActivePolygonMaskWords;
    int CurrentPolygonCount;
    bool UseScanlinePolygonLists;
    void TextureLookup(const RendererPolygon::PixelShaderState& state,
                       s16 s, s16 t, u16* color, u8* alpha) const;
    [[gnu::always_inline, gnu::hot]] inline u32
    RenderPixel(const RendererPolygon::PixelShaderState& state,
                u8 vr, u8 vg, u8 vb, s16 s, s16 t) const
    {
        if (__builtin_expect(NDS4MiSTerUsePlainUntexturedPixel(
                state.TextureEnabled, state.BlendMode), 1))
        {
            // SetupPolygon derives Wireframe from PolyAlpha == 0.  Reuse the
            // alpha byte already needed for the result instead of loading the
            // redundant boolean in this per-pixel path.
            const u8 polyAlpha = state.PolyAlpha;
            return NDS4MiSTerRenderPlainUntexturedPixel(
                vr, vg, vb, polyAlpha, polyAlpha == 0);
        }

        return RenderPixelSlow(state, vr, vg, vb, s, t);
    }
    [[gnu::hot, gnu::noinline]] u32
    RenderPixelSlow(const RendererPolygon::PixelShaderState& state,
                    u8 vr, u8 vg, u8 vb, s16 s, s16 t) const;
    [[gnu::always_inline, gnu::hot]] static inline u32
    LookupCachedTexel(
        const RendererPolygon::PixelShaderState& state,
        s16 s, s16 t);
    [[gnu::always_inline, gnu::hot]] static inline u32
    RenderPixelCachedModulate(
        const RendererPolygon::PixelShaderState& state,
        u32 vertexColor, s16 s, s16 t);
#if defined(__arm__) && defined(__ARM_NEON)
    [[gnu::always_inline, gnu::hot]] static inline uint32x4_t
    LookupCachedTexels4(
        const RendererPolygon::PixelShaderState& state,
        const s16* textureS, const s16* textureT);
#endif
    [[gnu::hot, gnu::noinline]] void RenderDawnEffectSpan(
        const RendererPolygon* rp, s32 y, s32 firstX, s32 endX, s32 depth,
        u32 tint, Interpolator<0>::SpanInterpolator::LinearTexture uv);
    [[gnu::hot, gnu::noinline]] void RenderCachedModulateInteriorSpan(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        Interpolator<0>& interpX,
        Interpolator<0>::SpanDepthInterpolator& spanDepth,
        Interpolator<0>::SpanInterpolator& spanAttributes);
    template<u8 WrapMode, bool ConstantColor = false, bool ConstantLinearDepth = false, bool NeutralOpaque = false, bool ConstantTextureT = false>
    [[gnu::hot, gnu::noinline]] void
    RenderCachedModulateInteriorSpanMode(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        Interpolator<0>& interpX,
        Interpolator<0>::SpanDepthInterpolator& spanDepth,
        Interpolator<0>::SpanInterpolator& spanAttributes,
        u32 packedSpanColor = 0, s32 constantSpanDepth = 0);
#if defined(__arm__) && defined(__ARM_NEON)
    template<bool Mirror> s32 DrawColumnRun(RendererPolygon*,s32,s32,s32,Interpolator<0>&,
        Interpolator<0>::SpanDepthInterpolator&,u32,s32,s32,s32);
    template<bool BatchWDepth, bool OpaquePolygon = true, bool Approximate = false, bool Corrected = false, bool DirectZ = false>
    [[gnu::hot, gnu::noinline]] s32
    RenderCachedModulatePerspectiveInteriorBatch4(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        Interpolator<0>& interpX,
        Interpolator<0>::SpanDepthInterpolator& spanDepth,
        Interpolator<0>::SpanInterpolator& spanAttributes);
#endif
    template<bool FrontFacing = true>
    [[gnu::hot, gnu::noinline]] void
    RenderCachedContiguousTextureSpan(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        const u32* texture, s32 constantSpanDepth);
    template<u8 WrapMode>
    [[gnu::hot, gnu::noinline]] void
    RenderCachedModulateIntegralTextureDispatch(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        Interpolator<0>& interpX,
        Interpolator<0>::SpanDepthInterpolator& spanDepth,
        Interpolator<0>::SpanInterpolator& spanAttributes,
        u32 packedSpanColor, s32 constantSpanDepth);
    template<u8 WrapMode, bool FrontFacing = true>
    [[gnu::hot, gnu::noinline]] void
    RenderCachedModulateIntegralTextureSpan(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        s32 textureS, s32 textureT, s32 stepS, s32 stepT,
        s32 constantSpanDepth);
    [[gnu::hot, gnu::noinline]] bool
    TryRenderBackfaceRectangleInterior(
        RendererPolygon* rp, s32 y, s32 firstX, s32 endX,
        Interpolator<0>::SpanInterpolator& spanAttributes);
    void PlotTranslucentPixel(u32 pixeladdr, u32 color, u32 z, u32 polyattr, u32 shadow);
    void AdvancePolygonEdges(RendererPolygon* rp, s32 y) const;
    // Move to the next scanline without interpolating an edge that will
    // be replaced at that row. A continuing edge still takes one step.
    template<bool Dense = false>
    inline void AdvanceMapRow(RendererPolygon* rp, s32 next) const
    {
        if (next < rp->NextEdgeY)
        {
            rp->XL = rp->SlopeL.StepMap<Dense>();
            rp->XR = rp->SlopeR.StepMap<Dense>();
            return;
        }
        const auto* p = rp->PolyData;
        if (rp->CurVL != p->VBottom && next >= p->Vertices[rp->NextVL]->FinalPosition[1])
            SetupPolygonLeftEdge(rp, next);
        else
            rp->XL = rp->SlopeL.StepMap<Dense>();
        if (rp->CurVR != p->VBottom && next >= p->Vertices[rp->NextVR]->FinalPosition[1])
            SetupPolygonRightEdge(rp, next);
        else
            rp->XR = rp->SlopeR.StepMap<Dense>();
        SetNextEdgeY(rp);
    }

    static void SetNextEdgeY(RendererPolygon* rp);
    void SetupPolygonLeftEdge(RendererPolygon* rp, s32 y) const;
    void SetupPolygonRightEdge(RendererPolygon* rp, s32 y) const;
    void SetupPolygon(
        RendererPolygon* rp, Polygon* polygon,
        TextureBindingCache& textureBinding);
    void RenderShadowMaskScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        u8* stencilBuffer, s32 clipStartX, s32 clipEndX);
#if defined(__arm__) && defined(__ARM_NEON)
    template<bool FrontFacing>
    void RenderGrayPowerOfTwoScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
#endif
    template<bool FrontFacing>
    void RenderGrayRectangleScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    template<bool FrontFacing>
    void RenderPreparedRectangleScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    template<bool FrontFacing>
    void RenderFlatRectangleScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    bool RenderLinearTriangle(
        RendererPolygon* rp, s32 y, s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    void RenderPolygonScanline(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    template<bool EmitFpga, bool Grouped = false, bool Dawn = false>
    void RenderPolygonScanlineImpl(
        RendererPolygon* rp, s32 y, bool& prevIsShadowMask,
        u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX,
        std::vector<fpga3d::PackedCommand>* stripRow = nullptr, u8* zBounds = nullptr);
    bool DirectRasterOrder = false;
    bool SoftwareScheduleCulled = false;
    u32 BuildScanlinePolygonLists(int npolys, bool omitCoveredTiles = false);
    void RenderScanline(
        s32 y, RendererPolygon* polygonList, u32* activePolygonMask,
        bool& prevIsShadowMask, u8* stencilBuffer,
        s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    u32 CalculateFogDensity(u32 pixeladdr) const;
    [[gnu::always_inline, gnu::hot]] inline void
    ScanlineFinalPassAntiAlias(s32 y);
    void ScanlineFinalPass(s32 y);
    void ClearBuffers(bool allowDeferredColor = false);
    void FinishDeferredColorClear();
    void RenderPolygons(bool threaded, Polygon** polygons, int npolys);
    void RenderPolygonsDualCore(bool threaded, Polygon** polygons, int npolys,
        bool overlapClear = false);
    void FinalPassRows(s32 firstLine, s32 endLine, bool antiAliasOnly);
    int SetupRenderPolygons(Polygon** polygons, int npolys, bool clearedFrame = false,
        bool* fogSource = nullptr);
#if defined(__ARM_NEON)
    void PrepareCoveredTileRows(int count);
    void PrepareTileRuns(int count, bool findOverlay);
    void PrepareFrontOverlay(int index);
    const Polygon* FrontOverlay = nullptr;
    s32 FrontOverlayRiskFirst = 0, FrontOverlayRiskEnd = 0;
    template<bool FrontFacing, bool Reverse>
    void DrawTileRun(const RendererPolygon* first, int index, s32 y, bool fullRow);
#endif
    u64 RenderScanlineBand(
        s32 firstLine, s32 endLine, RendererPolygon* polygonList,
        u32* activePolygonMask, bool& prevIsShadowMask,
        u8* stencilBuffer, s32 clipStartX, s32 clipEndX,
        u16* finalPassMinX, u16* finalPassMaxX);
    RasterBandResult RenderRasterBandJobs(
        int initialBand, RendererPolygon* polygonList,
        u32* activePolygonMask, bool& prevIsShadowMask,
        u8* stencilBuffer);
    bool RasterBandQueueSafe(int npolys) const;
    void RebaseRasterContext(
        s32 firstLine, RendererPolygon* polygonList,
        u32* activePolygonMask, bool& prevIsShadowMask);
    void PrepareParallelRasterBand(
        int npolys, s32 firstLine, bool preserveShadowState);
    u32 BuildRasterScanlineWork(int npolys, u32* lineWork) const;
    bool IsFpgaLightScene(int npolys) const;
    s32 ChooseParallelRasterSplitLine(int npolys) const;
    s32 ChooseParallelRasterSplitX(int npolys) const;

    void RenderThreadFunc();
    void ParallelRasterThreadFunc();
    bool CancelRasterIfRequested() noexcept;

    // buffer dimensions are 258x194 to add a offscreen 1px border
    // which simplifies edge marking tests
    // buffer is duplicated to keep track of the two topmost pixels
    // TODO: check if the hardware can accidentally plot pixels
    // offscreen in that border

    static constexpr int ScanlineWidth = 258;
    static constexpr int NumScanlines = 194;
    static constexpr int BufferSize = ScanlineWidth * NumScanlines;
    static constexpr int FirstPixelOffset = ScanlineWidth + 1;

    SoftTexcache TextureCache;
    bool UploadTraceEnabled = false;
    SoftTexcache::UploadTrace UploadAtStart;
    u8 UploadBanksAtStart[9] {};
    u32 UploadTextureMapping[4] {}, UploadPaletteMapping[8] {};
    bool UseTextureCache;
    // This index lives only for one frame. Slots refer to the ordered
    // list, so vector growth cannot invalidate a match. Compare the
    // complete pixel pointer even when the address hashes collide.
    struct MapTextureIndex
    {
        std::array<u8,128> slots{};
        // Keep one small index per textured polygon. Resolve it only after
        // the final upload layout, including format flags, has been chosen.
        std::array<u8,MaxRendererPolygons> use;
        std::array<u32,64> address;
        bool resolve(const std::vector<fpga3d::Frame::TextureUse>& uses,
                     const std::map<const u32*,u32>& bindings)
        {
            if (uses.size()>address.size()) return false;
            for (size_t j=0;j<uses.size();++j)
            {
                const auto it=bindings.find(uses[j].pixels);
                if (it==bindings.end()) return false;
                address[j]=it->second;
            }
            return true;
        }
        u32 bound(int i) const { return address[use[i]]; }

        // Collect bindings during feature validation. Adjacent polygons
        // often share a texture. Accumulate their clipped row counts
        // directly and probe the small table only when the pointer changes.
        // Slots and the last-use index only live for one submission.
        bool addRun(std::vector<fpga3d::Frame::TextureUse>& uses, int i,
                    const u32* pixels, size_t count, unsigned rows)
        {
            if (!uses.empty() && uses[lastUse].pixels == pixels)
            {
                uses[lastUse].rows += rows;
                use[i] = lastUse;
                return true;
            }
            if (!add(uses, pixels, count, rows, &lastUse)) return false;
            use[i] = lastUse;
            return true;
        }
        u8 lastUse=0;
        size_t bytes=0;
        bool add(std::vector<fpga3d::Frame::TextureUse>& uses,
                 const u32* pixels, size_t count, unsigned rows, u8* out=nullptr)
        {
            unsigned h=(u32(reinterpret_cast<uintptr_t>(pixels)>>5)*2654435761u)>>25;
            while (slots[h])
            {
                auto& entry=uses[slots[h]-1];
                if (entry.pixels==pixels)
                {
                    if (out) *out=slots[h]-1;
                    entry.rows+=rows;
                    return true;
                }
                h=(h+1)&127;
            }
            if (uses.size()>=64) return false;
            uses.push_back({pixels,count,rows});
            slots[h]=u8(uses.size());
            if (out) *out=slots[h]-1;
            bytes+=count*4;
            return true;
        }
    };
    fpga3d::FieldWords FieldCommands[MaxRendererPolygons];
    bool FieldCommandsActive=false;
    bool MapEdgesActive=false;
    std::array<u8,192> FieldFilledRows{};
    fpga3d::Frame FpgaFrame;
    static constexpr int StripHeight = 8;
    static constexpr int ModelStripHeight = 2 * StripHeight;
    std::array<std::vector<fpga3d::PackedCommand>, ModelStripHeight> StripRows;
    void EmitPolygonStrip(int first, int height, bool split, bool edgeBands, bool zCover, bool shadowRows);
    template<bool Cull, bool Dense=false, bool Outdoor=false> int EmitInteriorRows(RendererPolygon*, int y, int limit, int first, u8* depthBounds);
    fpga3d::CompactProducer FpgaCompact;
    fpga3d::Admission FpgaAdmission;
    fpga3d::Profile FpgaProfile;
    bool FpgaEmitting = false;
    bool TryFpgaFrame();
    // Only exact, fully generated polygon rows may survive between frames.
    // Texture data is uploaded afresh; reused commands receive its current binding.
    struct FpgaPolygonSpans
    {
        std::array<u32,128> Key {};
        std::vector<fpga3d::Command> Commands;
        std::vector<fpga3d::PackedCommand> PackedCommands;
        std::vector<u16> RowEnds;
        std::vector<u32> RowBounds;
        s32 FirstLine=0, EndLine=0;
        u32 Hash=0, KeyWords=0, TextureAddress=0;
        u32 RecordedTexture=0, PackedRebind=0;
        bool Ready=false, Hit=false, Record=false;
    };
    std::vector<FpgaPolygonSpans> FpgaSpanCache;
    std::vector<FpgaPolygonSpans> FpgaSpanCacheScratch;
    bool FpgaSpanCacheEnabled=true;
    std::array<u32,128> MapGeometryBuckets {};
    u32 FpgaSpanCacheHits=0, FpgaSpanCacheCommands=0;
    void PrepareFpgaSpanCache(bool mapFrame = false, const MapTextureIndex* bindings = nullptr);
    void RenderFpgaPolygonScanline(RendererPolygon* rp, s32 y,
        bool& prevIsShadowMask, u8* stencilBuffer, s32 clipStartX,
        s32 clipEndX, u16* finalPassMinX, u16* finalPassMaxX);
    bool TextureHistoryEnabled=false;
    u64 TextureHistoryFrames=0;

    u32 ColorBuffer[BufferSize * 2];
    u32 DepthBuffer[BufferSize * 2];
    u32 AttrBuffer[BufferSize * 2];

    // attribute buffer:
    // bit0-3: edge flags (left/right/top/bottom)
    // bit4: backfacing flag
    // bit8-12: antialiasing alpha
    // bit15: fog enable
    // bit16-21: polygon ID for translucent pixels
    // bit22: translucent flag
    // bit24-29: polygon ID for opaque pixels

    u8 StencilBuffer[256*2];
    bool PrevIsShadowMask;

    bool Enabled;

    bool FrameIdentical = false;

    u32 ScrolledLine[256];

    // threading

    bool Threaded = false;
    bool DualCoreRaster = false;
    // Private, independently controlled experiments. Legacy scanline consumers
    // retain serial phases even when these options are enabled.
    bool ParallelClear = false;
    bool ParallelFinalPass = false;
    bool AdaptiveRasterSplit = false;
    bool RasterBandQueue = false;
    bool RasterXPartition = false;
    bool RasterBandQueueTestDelayWorker = false;
    bool RasterBandQueueActive = false;
    u8 RasterBandHeavyFrames = 0;
    u8 RasterBandLightFrames = 0;
    bool FullFrameCompletion = false;
    Platform::Thread* RenderThread;
    Platform::Thread* ParallelRasterThread;
    std::atomic_bool RenderThreadRunning;
    std::atomic_bool RenderThreadRendering;
    std::atomic_bool RenderCancelRequested {false};
    std::atomic_bool RenderFrameCanceled {false};
    std::atomic_bool RenderForceNextFrame {false};
    std::atomic_bool ParallelRasterThreadRunning;
    // Owned by the frontend thread. Once FinishRendering has consumed the
    // frame-done fence and drained the per-line tokens, completed scanlines
    // can be read without taking the same 192 semaphore locks again.
    bool RenderFrameFinished = false;
    bool DeferredWhiteRaster = false;
    bool KartCameraPair = false;
    bool DisplayHides3D() const noexcept;

    // Used by the main thread to tell the render thread to start rendering a frame
    Platform::Semaphore* Sema_RenderStart;

    // Used by the render thread to tell the main thread that it's done rendering a frame
    Platform::Semaphore* Sema_RenderDone;

    // Used to allow the main thread to read some scanlines
    // before (the 3D portion of) the entire frame is rasterized.
    Platform::Semaphore* Sema_ScanlineCount;

    // The stock melonDS option pipelines one complete software-rendered
    // frame on a single worker. MiSTer's dual-core Cortex-A9 needs the raster
    // work itself split: CPU0 draws the upper band while CPU1 draws the lower
    // band from an independent copy of the mutable polygon-edge state. Pixel,
    // depth, attribute, and stencil ownership is disjoint until both bands
    // join for the final pass, preserving deterministic polygon order.
    Platform::Semaphore* Sema_ParallelRasterStart;
    Platform::Semaphore* Sema_ParallelRasterDone;
    enum class ParallelJob { Raster, Clear, FinalPass };
    std::atomic<ParallelJob> ParallelJob_ {ParallelJob::Raster};
    // Primary writes before posting Start; secondary reads until Done.
    s32 ParallelFinalFirstLine = 96;
    bool ParallelFinalAntiAliasOnly = false;
    std::unique_ptr<RendererPolygon[]> ParallelPolygonList;
    u32 ParallelActivePolygonMask[PolygonMaskWords] {};
    u8 ParallelStencilBuffer[256 * 2] {};
    bool ParallelPrevIsShadowMask = false;
    u16 ParallelFinalPassMinX[VisibleScanlines] {};
    u16 ParallelFinalPassMaxX[VisibleScanlines] {};
    std::atomic<s32> ParallelRasterSplitLine_ {112};
    std::atomic<s32> ParallelRasterSplitX_ {128};
    std::atomic_bool ParallelRasterBandQueueFrame_ {false};
    std::atomic_bool ParallelRasterXPartitionFrame_ {false};
    std::atomic<int> ParallelRasterNextBand_ {RasterBandCount};
    std::atomic<u64> ParallelRasterNs {0};
    std::atomic<u32> ParallelRasterJobs {0};
    std::atomic<u32> ParallelRasterAdvancedScanlines {0};
    std::atomic<u64> ParallelRasterCompletionNs {0};
    NDS4MiSTerRasterBalanceController RasterBalance;

    // Keep experimental controls after the existing arrays so their cache
    // alignment and every pre-existing renderer member offset stay unchanged.
    u32 DisabledEffectBits = 0;
    u32 EffectiveDispCnt = 0;
    // Zero prevents access to the invisible AA backing layer. A frame with
    // AA retains the original physical layer offset. Shadow geometry does too
    // unless the experimental native shadow single-layer path is built in.
    bool SingleLayerAAOff = true;
    u32 LowerLayerBufferSize = BufferSize;
    bool AlternateRowsRequested = false;
    bool AlternateRows = false;
    bool QuarterRequested = false;
    bool Quarter = false;
    bool TinyRequested = false;
    bool Tiny = false;
    s32 RowStep() const noexcept { return Tiny ? 4 : 2; }
    [[gnu::always_inline]] s32 RasterX(const Vertex* vertex) const noexcept
    {
        // One shift selects native or half-width raster coordinates without
        // duplicating guest geometry or widening the working set.
        return vertex->FinalPosition[0] >> (Tiny ? 2u : static_cast<unsigned>(Quarter));
    }
    void ExpandQuarterColumns();
    void UpdateAlternateRows() noexcept;
    void SkipPolygonRow(RendererPolygon* rp, s32 y, bool& prevIsShadowMask);
    void DuplicateAlternateRows(bool attributes);
    bool DropShadows = false;
    bool DropShadowsRequested = false;
    nds4mister::GraphicsControl GraphicsControl;
    u32 CurrentEffectMask() noexcept;
    bool RenderOff = false;
    void Blank3DFrame();
    int TextureRangeHashOverride = -1;
    int NColor8PaletteOverride = -1;
    int RectangleTextureXOverride = -1;
    bool UseRectangleTextureX = false;
    std::unique_ptr<NDS4MiSTerBackgroundRowCache> BackgroundRows;
    std::unique_ptr<NDS4MiSTerBackgroundSpanCache> BackgroundSpans;
    bool AvoidEmptyPerspectiveBatches = true; // Scalar tails need no empty SIMD batch.
    bool UseBackgroundSpans = true; // The existing exact-header background policy scopes this path.
    bool PositionalDamageProbe = false;
    bool BackgroundSpanFrame = false;
    bool BackgroundSpansActive = false;
    s16 BackgroundDirtyStart[192] {};
    s16 BackgroundDirtyEnd[192] {};
    bool BackgroundReuse[192] {};
    bool BackgroundRowsPrepared = false;
    bool BackgroundSoftwareFrame = false;
    bool LayeredSoftwareFrame = false;
    bool OverworldFrame = false;
    u64 BackgroundRowFrames = 0;
    u64 BackgroundCachedRows = 0;
    void InvalidateBackgroundRows() noexcept;
    void PrepareBackgroundRows(bool textureChanged, bool forceRecovery);
    void FinishBackgroundRows() noexcept;
    bool IsFpgaLightFrameGeometry() const;

    int SolidSpansOverride = -1;
    bool SolidSpans = false;
    bool ApproximateFactors = false;
    bool NeutralWhite = false;
    bool UseSpriteRasterSpans = false;
    bool UseSpriteTiles = false;
    int NeutralWhiteOverride = -1;
    int ApproximateFactorsOverride = -1;
#if defined(__ARM_NEON)
    struct TileSource {
        const u32* FirstRow;
        s32 RowStride;
        u32 HiddenRows;
    };
    // Both raster workers read these contiguous descriptors after setup.
    TileSource TileSources[MaxRendererPolygons];
#endif
};
}
