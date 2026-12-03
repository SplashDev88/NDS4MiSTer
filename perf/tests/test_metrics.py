# SPDX-License-Identifier: GPL-3.0-or-later
import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from metrics import Invalid, summarize, qualify


def data(n=1201, period=16715114):
    logic=[dict(session=7,logic_frame_id=i,timestamp_ns=i*period,recorder_lost=0) for i in range(n+1)]
    display=[dict(session=7,vblank_id=i,timestamp_ns=i*period,displayed_logic_frame_id=i,
        recorder_lost=0,fifo_underflows=0,top_hash=f'{i:016x}',bottom_hash=f'{i*2:016x}') for i in range(n)]
    return logic,display


class Metrics(unittest.TestCase):
    def test_true_native_rate(self):
        r=summarize(*data());self.assertAlmostEqual(r['logic']['average_fps'],59.826,places=3)
        self.assertEqual(r['display']['unique_frames'],1200)
        self.assertEqual(r['display']['missed_vblanks'],0)
    def test_hash_changes_cannot_hide_held_logic(self):
        a,b=data();b[10]['displayed_logic_frame_id']=9
        r=summarize(a,b);self.assertEqual(r['display']['missed_vblanks'],1)
    def test_new_counter_cannot_hide_held_picture(self):
        a,b=data();b[10]['top_hash']=b[9]['top_hash'];b[10]['bottom_hash']=b[9]['bottom_hash']
        r=summarize(a,b);self.assertEqual(r['display']['missed_vblanks'],1)
    def test_per_screen_stall_is_visible(self):
        a,b=data()
        for row in b:row['top_hash']='0'*16
        r=summarize(a,b);self.assertEqual(r['display']['top_unique_fps'],0)
        self.assertGreater(r['display']['bottom_unique_fps'],59.5)
    def test_clustered_misses_do_not_pass_aggregate(self):
        a,b=data(2401)
        for i in (600,601):b[i]['displayed_logic_frame_id']=599
        r=summarize(a,b);self.assertEqual(r['display']['worst_rolling_600_misses'],2)
    def test_distant_single_misses(self):
        a,b=data(2401)
        for i in (600,1200):b[i]['displayed_logic_frame_id']=i-1
        self.assertEqual(summarize(a,b)['display']['worst_rolling_600_misses'],1)
    def test_gaps_reset_underflow_future(self):
        for failure in ('gap','session','lost','underflow','future','time'):
            a,b=data()
            if failure=='gap':b.pop(2)
            if failure=='session':b[2]['session']=8
            if failure=='lost':b[2]['recorder_lost']=1
            if failure=='underflow':b[2]['fifo_underflows']=1
            if failure=='future':b[2]['displayed_logic_frame_id']=3
            if failure=='time':b[2]['timestamp_ns']=b[1]['timestamp_ns']
            with self.subTest(failure=failure),self.assertRaises(Invalid):summarize(a,b)
    def test_static_menu_does_not_fabricate_fps(self):
        a,b=data()
        for row in b:row['top_hash']=row['bottom_hash']='0'*16
        self.assertEqual(summarize(a,b)['display']['unique_fps'],0)
    def test_one_percent_low_uses_slowest_intervals(self):
        a,b=data(101)
        for row in a[50:]:row['timestamp_ns']+=100000000
        b=b[:40]
        # Independent frame-rate utility covers exact logic event intervals.
        from metrics import frame_rates
        r=frame_rates(a);self.assertLess(r['one_percent_low_fps'],20)
    def test_synthetic_cannot_qualify(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d,'run.json').write_text(json.dumps(dict(schema=1,capture_kind='synthetic')))
            r=qualify(d);self.assertEqual(r['status'],'NOT_QUALIFIED');self.assertIn('Synthetic',r['reasons'][0])
    def test_publication_origin_cannot_qualify(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d,'run.json').write_text(json.dumps(dict(schema=1,capture_kind='native',logic_origin='verified_game_logic_completion',display_origin='publication')))
            r=qualify(d);self.assertEqual(r['status'],'NOT_QUALIFIED');self.assertIn('physical scanout',r['reasons'][0])


if __name__=='__main__':unittest.main()
