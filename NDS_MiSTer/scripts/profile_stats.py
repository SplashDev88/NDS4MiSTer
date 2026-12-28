# SPDX-License-Identifier: GPL-3.0-or-later
"""Recompute the GuardianDS hardware measurements from the captured JSON logs."""
import argparse
import json
from pathlib import Path
import statistics


def summary(data):
    # The initial poll contains three buffers of different ages. Use only
    # subsequent observations. Simultaneous polls need not be in time order
    # across buffers, so unwrap each 3-bit counter independently.
    tracks = [
        [r for r in data["frames"] if r[0] > 0.015 and r[1] == slot]
        for slot in range(3)
    ]
    rates, gaps, unexpected = [], [], 0
    for track in tracks:
        if len(track) < 2:
            raise ValueError("Three active scaler buffers required")
        ticks = 0
        for prev, cur in zip(track, track[1:]):
            gap = cur[0] - prev[0]
            if not 0 < gap < 0.13:
                raise ValueError("Counter wrap is ambiguous in this interval")
            delta = (cur[2] - prev[2]) % 8
            ticks += delta
            unexpected += delta != 3
            gaps.append(gap)
        rates.append(ticks / (track[-1][0] - track[0][0]))

    # Two complete display windows remove pre-input activity. The '--'
    # idle symbol represents three successive zero windows after startup.
    readings = [r[1:] for r in data["hud"] if r[0] >= 2.05]
    if not readings:
        raise ValueError("No steady HUD readings")
    mean = [
        round(statistics.mean(row[i] or 0 for row in readings), 1)
        for i in range(3)
    ]
    return dict(
        activity=mean,
        rate=round(statistics.median(rates), 2),
        interval=round(tracks[0][-1][0] - tracks[0][0][0], 2),
        max_gap=round(max(gaps), 4),
        skips=unexpected,
        tracks=[round(r, 2) for r in rates],
        samples=len(readings),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", type=Path, nargs="+")
    for path in parser.parse_args().files:
        data = json.loads(path.read_text(encoding="utf-8"))
        if "capacity" in data and "frames" not in data:
            print(path.name, "capacity check", data["size"], "bytes")
            continue
        result = summary(data)
        if "summary" in data and result != data["summary"]:
            raise SystemExit(f"Summary mismatch in {path}")
        print(path.name, result)


if __name__ == "__main__":
    main()
