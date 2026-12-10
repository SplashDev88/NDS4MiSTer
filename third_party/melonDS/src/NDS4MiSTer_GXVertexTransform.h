#pragma once

#include <cstdint>

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#endif

namespace melonDS
{

inline void NDS4MiSTerGXTransformVertex4Scalar(
    const std::int32_t* vertex,
    const std::int32_t* matrix,
    std::int32_t* output) noexcept
{
    for (unsigned column = 0; column < 4; ++column)
    {
        const std::int64_t sum =
            static_cast<std::int64_t>(vertex[0]) * matrix[column] +
            static_cast<std::int64_t>(vertex[1]) * matrix[4 + column] +
            static_cast<std::int64_t>(vertex[2]) * matrix[8 + column] +
            static_cast<std::int64_t>(vertex[3]) * matrix[12 + column];
        output[column] = static_cast<std::int32_t>(sum >> 12);
    }
}

inline void NDS4MiSTerGXTransformVertex4(
    const std::int32_t* vertex,
    const std::int32_t* matrix,
    std::int32_t* output) noexcept
{
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    // The matrix is stored as four consecutive rows. Accumulate two result
    // columns per NEON register so each instruction advances two of the four
    // clip-space dot products while retaining the original signed 64-bit
    // intermediate precision and arithmetic >> 12 result.
    const int32x4_t row0 = vld1q_s32(matrix);
    int64x2_t low = vmull_n_s32(vget_low_s32(row0), vertex[0]);
    int64x2_t high = vmull_n_s32(vget_high_s32(row0), vertex[0]);

    const int32x4_t row1 = vld1q_s32(matrix + 4);
    low = vmlal_n_s32(low, vget_low_s32(row1), vertex[1]);
    high = vmlal_n_s32(high, vget_high_s32(row1), vertex[1]);

    const int32x4_t row2 = vld1q_s32(matrix + 8);
    low = vmlal_n_s32(low, vget_low_s32(row2), vertex[2]);
    high = vmlal_n_s32(high, vget_high_s32(row2), vertex[2]);

    const int32x4_t row3 = vld1q_s32(matrix + 12);
    low = vmlal_n_s32(low, vget_low_s32(row3), vertex[3]);
    high = vmlal_n_s32(high, vget_high_s32(row3), vertex[3]);

    const int32x2_t resultLow = vshrn_n_s64(low, 12);
    const int32x2_t resultHigh = vshrn_n_s64(high, 12);
    vst1q_s32(output, vcombine_s32(resultLow, resultHigh));
#else
    NDS4MiSTerGXTransformVertex4Scalar(vertex, matrix, output);
#endif
}

// At Z=0, separated X/Y axes with integer 20.12 scales reduce to two
// multiply-adds. Unsigned arithmetic preserves the DS low 32 result bits.
inline void NDS4MiSTerGXTransformIntegralXY(
    const std::int32_t* point, const std::int32_t* matrix, std::int32_t* output) noexcept
{
    output[0] = static_cast<std::int32_t>(static_cast<std::uint32_t>(point[0]) *
        static_cast<std::uint32_t>(matrix[0] >> 12) + static_cast<std::uint32_t>(matrix[12]));
    output[1] = static_cast<std::int32_t>(static_cast<std::uint32_t>(point[1]) *
        static_cast<std::uint32_t>(matrix[5] >> 12) + static_cast<std::uint32_t>(matrix[13]));
    output[2] = matrix[14];
    output[3] = matrix[15];
}

// SubmitVertex supplies signed-16-bit XYZ and the fixed homogeneous input W
// 4096. Keep every output component, including the projected W. The three
// widened products fit s64 even with full-range s32 matrix coefficients.
inline void NDS4MiSTerGXTransformPoint3(
    const std::int32_t* point,
    const std::int32_t* matrix,
    std::int32_t* output) noexcept
{
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    const int32x4_t row0 = vld1q_s32(matrix);
    int64x2_t low = vmull_n_s32(vget_low_s32(row0), point[0]);
    int64x2_t high = vmull_n_s32(vget_high_s32(row0), point[0]);
    const int32x4_t row1 = vld1q_s32(matrix + 4);
    low = vmlal_n_s32(low, vget_low_s32(row1), point[1]);
    high = vmlal_n_s32(high, vget_high_s32(row1), point[1]);
    const int32x4_t row2 = vld1q_s32(matrix + 8);
    low = vmlal_n_s32(low, vget_low_s32(row2), point[2]);
    high = vmlal_n_s32(high, vget_high_s32(row2), point[2]);
    // floor((A + 4096*T)/4096) == floor(A/4096) + T. Narrowing and
    // the nonsaturating add retain the original low 32 result bits.
    const int32x4_t xyz = vcombine_s32(
        vshrn_n_s64(low, 12), vshrn_n_s64(high, 12));
    vst1q_s32(output, vaddq_s32(xyz, vld1q_s32(matrix + 12)));
#else
    const std::int32_t vertex[4] = {point[0], point[1], point[2], 4096};
    NDS4MiSTerGXTransformVertex4Scalar(vertex, matrix, output);
#endif
}

}
