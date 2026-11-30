# Exact shared-exponent clipping on Cortex-A9

The ARM renderer shares one integer reciprocal and binary scale across the
attributes of a clipped edge. This adapts the block/group-exponent idea discussed
for DreamSTer to NDS4MiSTer's existing integer clipping pipeline. It is not a
replacement of the renderer with DreamSTer's 55-bit format: NDS attribute
products keep their full 64-bit precision, and the reciprocal uses 32 bits.

For denominator magnitude `D`, let `s = floor(log2(D))`. Setup computes
`r = floor(2^(32+s) / D)` once per edge. Each attribute uses
`q = floor(N*r / 2^(32+s))`, with two bounded integer remainder corrections.
The result is identical to signed integer division, including truncation toward
zero. Coordinates, colour, texture coordinates, clipping planes and raster
precision are unchanged.

For a quotient below `2^32`, the reciprocal truncation error is less than
`N / 2^(32+s) < D / 2^s < 2`, so at most two corrections are required.
Power-of-two denominators use a shift. Larger quotients retain general signed
division. Zero is handled defensively, and magnitude extraction is defined for
`INT64_MIN`. The final conversion retains the renderer's 32-bit result semantics.

Setup uses one binary64 division followed by exact integer correction. Keeping
this one floating-point operation was faster on the physical Cortex-A9 than
integer Newton setup. The per-attribute path uses integer multiplies only.
Desktop builds retain the previous implementation because it is faster there.

## Validation and measurement

Run `bash tools/test_gx_shared_exponent.sh` for the integer oracle, sanitizers,
ARM compilation/execution and disassembly checks, and complete polygon/strip
clipping comparisons. The capacity test includes a deliberately unbounded
negative control that must fail under AddressSanitizer.

Run `bash tools/benchmark_gx_shared_exponent.sh OUTPUT_DIRECTORY` for synthetic
divider timings. Its ARM binary can also be copied to a MiSTer and run while
idle. The benchmark includes edge setup, checks results, alternates seven
trials, and reports medians for three and eight attributes. Denominators are
pseudorandom odd values in the indicated bit ranges. These timings are not FPS.

Physical Cortex-A9 measurements on 2026-11-29 found approximately 1.15x
throughput for eight attributes and no meaningful change for three. Real-game
benefit depends on how much frame time is spent clipping. Do not apply the
microbenchmark ratio to whole-game FPS.

For matched ARM A/B builds, define `NDS4MISTER_DISABLE_GX_SHARED_EXPONENT=1`
to select the prior divider. `NDS4MISTER_FORCE_GX_SHARED_EXPONENT` selects the
new divider on desktop for functional testing. Use identical production flags,
profile data, FPGA, host, game/save identity and graphics settings for both
builds. Count completed framebuffer publications over wall time; the DS LCD
clock and HDMI refresh rate are separate measurements. Pixel changes also
depend on a game's animation cadence and whether the camera is moving.
