#!/usr/bin/env python3
"""Measure the focused RTL FIR tone/image result without third-party modules."""

from __future__ import annotations

import cmath
import math
import sys
from pathlib import Path


OUTPUT_RATE = 48_000.0
NATIVE_RATE = 33_513_982.0 / 1024.0
TONE_HZ = 14_000.0
IMAGE_HZ = NATIVE_RATE - TONE_HZ


def projection(samples: list[float], frequency: float) -> float:
    total = 0j
    for index, sample in enumerate(samples):
        total += sample * cmath.exp(
            -2j * math.pi * frequency * index / OUTPUT_RATE
        )
    return 2.0 * abs(total) / len(samples)


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit("usage: analyze_nds_audio_fir_capture.py capture.txt")
    samples = [float(line) for line in Path(sys.argv[1]).read_text().splitlines()]
    if len(samples) != 24_000:
        raise SystemExit(f"FAIL: expected 24000 samples, got {len(samples)}")
    fundamental = projection(samples, TONE_HZ)
    image = projection(samples, IMAGE_HZ)
    image_dbc = 20.0 * math.log10(image / fundamental)
    peak = max(abs(sample) for sample in samples)
    print(
        f"GREEN_SPECTRUM samples={len(samples)} tone_hz={TONE_HZ:.3f} "
        f"image_hz={IMAGE_HZ:.6f} image_dbc={image_dbc:.2f} peak={peak:.0f}"
    )
    if fundamental < 8_000:
        raise SystemExit(f"FAIL: unexpected pass-band loss: {fundamental:.2f}")
    if image_dbc > -30.0:
        raise SystemExit(f"FAIL: image rejection missed -30 dBc: {image_dbc:.2f}")
    if peak > 16_384:
        raise SystemExit(f"FAIL: headroom was not preserved: {peak:.0f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
