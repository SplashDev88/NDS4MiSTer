# SPDX-License-Identifier: GPL-3.0-or-later
"""Measure a 48 kHz interleaved stereo float32 capture of the Dev probe."""
import json
import sys

import numpy as np


def measure(x):
    if x.ndim != 2 or x.shape[1] != 2 or len(x) < 7*48000 or not np.isfinite(x).all():
        raise ValueError("Need at least seven seconds of finite stereo samples")
    out = {'frames': len(x)}
    freqs = np.fft.rfftfreq(48000, 1/48000)
    for i, (label, cycles) in enumerate([('left',31), ('right',438)]):
        segments = x[48000:7*48000,i].reshape(6,-1)
        power = np.abs(np.fft.rfft(segments*np.hanning(48000), axis=1))**2
        power[:,0] = 0
        target = cycles*(67027964/2048)/1024
        total = power.sum(axis=1)
        if np.any(total <= 0):
            raise ValueError(f"Silent interval on {label}")
        frac = power[:,np.abs(freqs-target)<20].sum(axis=1)/total
        out[label] = dict(target_hz=round(target,2),
                          peaks_hz=np.argmax(power,axis=1).tolist(),
                          target_power_pct=round(float(100*np.mean(frac)),4),
                          rms_dbfs=round(float(10*np.log10(np.mean(segments**2))),3),
                          peak=float(np.max(abs(segments))),
                          bad_frames=int((abs(segments)>=1).sum()))
    return out


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit("Usage: measure_audio_probe.py capture.f32")
    print(json.dumps(measure(np.fromfile(sys.argv[1],'<f4').reshape(-1,2)),indent=2))
