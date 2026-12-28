#!/usr/bin/env python3
"""Generate the fixed Q15 NDS 32.728-kHz to 48-kHz FIR coefficient ROM."""

from __future__ import annotations

import argparse
import math
from pathlib import Path


TAPS = 32
PHASES = 32
Q15_ONE = 1 << 15


def blackman_window(distance: float) -> float:
    """Symmetric Blackman window with support spanning the 32-tap kernel."""
    if abs(distance) > TAPS / 2:
        return 0.0
    return (
        0.42
        + 0.50 * math.cos(2.0 * math.pi * distance / TAPS)
        + 0.08 * math.cos(4.0 * math.pi * distance / TAPS)
    )


def sinc(value: float) -> float:
    if value == 0.0:
        return 1.0
    return math.sin(math.pi * value) / (math.pi * value)


def quantize_phase(phase: int) -> list[int]:
    fraction = phase / PHASES
    # For an even-length kernel, offsets -15..+16 cover the samples around
    # floor(source_position).  Windowing is centered on the fractional point.
    offsets = range(-(TAPS // 2 - 1), TAPS // 2 + 1)
    coefficients = [
        sinc(fraction - offset) * blackman_window(fraction - offset)
        for offset in offsets
    ]
    total = sum(coefficients)
    coefficients = [coefficient / total for coefficient in coefficients]
    quantized = [
        max(-Q15_ONE, min(Q15_ONE - 1, round(coefficient * Q15_ONE)))
        for coefficient in coefficients
    ]

    # Preserve unity DC gain exactly despite signed Q15's +0.999969 ceiling.
    residual = Q15_ONE - sum(quantized)
    candidates = sorted(
        range(TAPS), key=lambda index: abs(coefficients[index]), reverse=True
    )
    while residual:
        step = 1 if residual > 0 else -1
        changed = False
        for index in candidates:
            candidate = quantized[index] + step
            if -Q15_ONE <= candidate < Q15_ONE:
                quantized[index] = candidate
                residual -= step
                changed = True
                if residual == 0:
                    break
        if not changed:
            raise RuntimeError("unable to normalize signed Q15 coefficient phase")

    assert len(quantized) == TAPS
    assert sum(quantized) == Q15_ONE
    assert all(-Q15_ONE <= value < Q15_ONE for value in quantized)
    return quantized


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    args = parser.parse_args()

    values = [value for phase in range(PHASES) for value in quantize_phase(phase)]
    args.output.write_text(
        "\n".join(f"{value & 0xFFFF:04x}" for value in values) + "\n"
    )
    print(
        f"generated={args.output} phases={PHASES} taps={TAPS} "
        f"words={len(values)} dc_sum={Q15_ONE}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
