# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline checks for wrapped scaler counters and FPGA activity units."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from profile_stats import summary


def capture():
    # Observe every frame. A single poll may read updates in buffer
    # order instead of chronological order across the three buffers.
    observations = [[n / 60, (2 - n) % 3, n % 8] for n in range(1, 245)]
    observations[3], observations[4] = observations[4], observations[3]
    return dict(frames=observations,
                hud=[[1, 0, 0, None], [2, 1, 2, None],
                     [2.1, 60, None, 30], [3.1, 30, 0, 30]])


class ProfileTests(unittest.TestCase):
    def test_frame_wrap_and_boot_samples(self):
        result = summary(capture())
        self.assertEqual(result['tracks'], [60, 60, 60])
        self.assertEqual(result['skips'], 0)
        self.assertEqual(result['activity'], [45, 0, 30])
        self.assertEqual(result['samples'], 2)

    def test_ambiguous_gap(self):
        data = capture()
        del data['frames'][45:57]
        with self.assertRaisesRegex(ValueError, 'ambiguous'):
            summary(data)

    def test_empty_hud(self):
        data = capture()
        data['hud'] = []
        with self.assertRaisesRegex(ValueError, 'No steady'):
            summary(data)

    def test_still_screen_and_live_clock(self):
        data = capture()
        data['hud'] = [[3.2, None, None, None]]
        result = summary(data)
        self.assertEqual(result['activity'], [0, 0, 0])
        self.assertEqual(result['rate'], 60)


if __name__ == '__main__':
    unittest.main()
