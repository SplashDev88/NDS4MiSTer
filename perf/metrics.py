#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Strict native qualification; never treat publication counters as displayed FPS."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path


class Invalid(ValueError):
    pass


def require(value, message):
    if not value:
        raise Invalid(message)


def read_csv(path):
    with Path(path).open(newline='') as stream:
        reader = csv.DictReader(stream)
        require(reader.fieldnames and len(reader.fieldnames) == len(set(reader.fieldnames)), 'Missing/duplicate CSV columns')
        rows = list(reader)
        require(rows and all(None not in row and None not in row.values() for row in rows), 'Empty or malformed CSV')
        return rows


def integer(row, key):
    try:
        value = int(row[key])
    except (KeyError, ValueError, TypeError) as exc:
        raise Invalid('Missing/invalid ' + key) from exc
    require(value >= 0, 'Negative ' + key)
    return value


def ordered(rows, sequence, timestamp='timestamp_ns'):
    require(len(rows) >= 2, 'At least two events required')
    session = integer(rows[0], 'session')
    require(session != 0, 'Zero session')
    for i, row in enumerate(rows):
        require(integer(row, 'session') == session, 'Session changed')
        integer(row, sequence)
        integer(row, timestamp)
        require(integer(row, 'recorder_lost') == 0, 'Recorder lost events')
        if i:
            require(integer(row, sequence) == integer(rows[i-1], sequence) + 1, 'Event sequence gap/repeat/wrap')
            require(integer(row, timestamp) > integer(rows[i-1], timestamp), 'Nonmonotonic timestamp')
    return session


def frame_rates(rows):
    times = [integer(r, 'timestamp_ns') for r in rows]
    intervals = [b-a for a,b in zip(times, times[1:])]
    slow = sorted(intervals, reverse=True)[:max(1, math.ceil(len(intervals)*.01))]
    return {'frames': len(intervals), 'seconds': (times[-1]-times[0])/1e9,
            'average_fps': len(intervals)*1e9/(times[-1]-times[0]),
            'one_percent_low_fps': len(slow)*1e9/sum(slow),
            'worst_interval_ms': max(intervals)/1e6}


def pixel_hash(row, name):
    value = row.get(name, '')
    # At least 64 bits; the recorder declares its actual algorithm in run.json.
    require(len(value) in (16, 32, 64) and all(c in '0123456789abcdef' for c in value), 'Invalid framebuffer hash: ' + name)
    return value


def summarize(logic, display):
    session = ordered(logic, 'logic_frame_id')
    require(ordered(display, 'vblank_id') == session, 'Logic/display session differs')
    require(integer(logic[0], 'timestamp_ns') <= integer(display[0], 'timestamp_ns') and
            integer(logic[-1], 'timestamp_ns') >= integer(display[-1], 'timestamp_ns'),
            'Logic events do not cover display window')
    start, end = (integer(display[i], 'timestamp_ns') for i in (0, -1))
    window_logic = [r for r in logic if start <= integer(r, 'timestamp_ns') <= end]
    require(len(window_logic) >= 2, 'No complete logic interval in window')
    logic_times = {integer(r, 'logic_frame_id'): integer(r, 'timestamp_ns') for r in logic}
    hashes = [(pixel_hash(r, 'top_hash'), pixel_hash(r, 'bottom_hash')) for r in display]
    unique = top_unique = bottom_unique = 0
    misses = []
    for i, row in enumerate(display):
        ident = integer(row, 'displayed_logic_frame_id')
        require(ident in logic_times, 'Displayed identity has no logic event')
        require(logic_times[ident] <= integer(row, 'timestamp_ns'), 'Frame displayed before logic completion')
        require(integer(row, 'fifo_underflows') == 0, 'FIFO underflow')
        if not i:
            continue
        prev = integer(display[i-1], 'displayed_logic_frame_id')
        require(ident >= prev, 'Displayed logic regressed')
        fresh_logic = ident != prev
        changed_top = hashes[i][0] != hashes[i-1][0]
        changed_bottom = hashes[i][1] != hashes[i-1][1]
        fresh = fresh_logic and (changed_top or changed_bottom)
        unique += fresh
        top_unique += fresh_logic and changed_top
        bottom_unique += fresh_logic and changed_bottom
        misses.append(int(not fresh))
    # Every rolling 600-slot window, including a strict partial-window report.
    rolling = total = 0
    for i, missed in enumerate(misses):
        total += missed
        if i >= 600:
            total -= misses[i-600]
        rolling = max(rolling, total)
    duration = (end-start)/1e9
    return {'logic': frame_rates(window_logic), 'display': {
        'seconds': duration, 'vblanks': len(misses), 'unique_frames': unique,
        'unique_fps': unique/duration, 'top_unique_fps': top_unique/duration,
        'bottom_unique_fps': bottom_unique/duration,
        'missed_vblanks': sum(misses), 'worst_rolling_600_misses': rolling,
        'physical_vblank_hz': len(misses)/duration}}


def verified_json(root, entry):
    require(isinstance(entry, dict), 'Missing evidence entry')
    name = entry.get('path')
    require(isinstance(name, str) and name, 'Missing evidence path')
    path = (root/name).resolve(strict=True)
    require(path.is_relative_to(root.resolve()), 'Evidence escapes run directory')
    data = path.read_bytes()
    require(hashlib.sha256(data).hexdigest() == entry.get('sha256'), 'Evidence hash mismatch: '+name)
    return json.loads(data)


def qualify(root):
    root = Path(root)
    manifest = json.loads((root/'run.json').read_text())
    reasons = []
    metrics = None
    try:
        require(manifest.get('schema') == 1, 'Unsupported run schema')
        require(manifest.get('capture_kind') == 'native', 'Synthetic/offline data cannot qualify native FPS')
        require(manifest.get('logic_origin') == 'verified_game_logic_completion', 'Unverified logic counter origin')
        require(manifest.get('display_origin') == 'physical_vblank_actual_scanout', 'Publication/ACK is not physical scanout')
        require(manifest.get('pixel_hash_scope') == 'visible_rgb_both_screens_without_instrumentation_overlay', 'Hash scope is not visible game pixels')
        require(manifest.get('hash_algorithm') in ('sha256', 'xxh3-128', 'crc64-ecma'), 'Unspecified/unsupported hash algorithm')
        require(manifest.get('game_code') in ('AMCE','AMCP','AMCJ'), 'Outside mission game identities')
        for name in ('rom_sha256','core_sha256','host_sha256','helper_sha256','checkpoint_sha256','input_sha256','source_commit'):
            value = manifest.get(name, '')
            require(len(value) == (40 if name == 'source_commit' else 64) and all(x in '0123456789abcdef' for x in value), 'Missing exact identity: '+name)
        require(isinstance(manifest.get('rom_crc32'), str) and len(manifest['rom_crc32']) == 8 and all(c in '0123456789abcdef' for c in manifest['rom_crc32']), 'Missing ROM CRC32')
        require(manifest.get('scene') in ('menus_kart_select','tt_figure8','gp150_waluigi_pinball','gp150_rainbow_road','gp150_delfino_square','gp150_airship_fortress','balloon_battle','replay_ghost'), 'Unknown benchmark scene')
        for name in ('logic.csv','vblank.csv'):
            require(hashlib.sha256((root/name).read_bytes()).hexdigest() == manifest.get('files',{}).get(name), 'Unpinned CSV: '+name)
        metrics = summarize(read_csv(root/'logic.csv'), read_csv(root/'vblank.csv'))
        if metrics['display']['seconds'] < 180 or metrics['logic']['seconds'] < 180:
            reasons.append('Window shorter than 180 seconds')
        if metrics['logic']['average_fps'] < 59.5:
            reasons.append('Logic average below 59.5 FPS')
        if metrics['logic']['one_percent_low_fps'] < 58:
            reasons.append('Logic 1% low below 58 FPS')
        if metrics['display']['unique_fps'] < 59.5:
            reasons.append('Unique presented average below 59.5 FPS')
        if metrics['display']['worst_rolling_600_misses'] > 1:
            reasons.append('More than one missed VBlank in a rolling 600-frame window')
        for name in ('scene','checkpoint_determinism','input_playback','counter_mapping','observer_overhead','audio','input_latency','visuals','functional_lifetime','nsmb_regression','dawn_regression'):
            receipt = verified_json(root, manifest.get('validation',{}).get(name))
            require(receipt.get('schema') == 1 and receipt.get('gate') == name and receipt.get('run_id') == manifest.get('run_id') and receipt.get('passed') is True,
                    'Missing/failed validation: '+name)
    except (Invalid, OSError, ValueError, TypeError) as exc:
        reasons.append(str(exc))
    return {'status': 'PASS' if not reasons else 'NOT_QUALIFIED', 'reasons': reasons,
            'metrics': metrics, 'claim': 'Native 60 FPS gates passed for this exact run only' if not reasons else 'No native 60 FPS claim'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path)
    args = parser.parse_args()
    result = qualify(args.run)
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['status'] == 'PASS' else 2)
