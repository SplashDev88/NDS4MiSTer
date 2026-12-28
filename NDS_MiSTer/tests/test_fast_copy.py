# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise all 512 positions with smaller blocks in place of real games."""
import hashlib
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import fast_copy as fc


class LaunchCopy(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.name = Path(td.name) / 'Game.nds'
        self.out = self.name.parent / 'Fast'
        self.out.mkdir()
        self.copy = self.out / self.name.name
        size = 4096
        small = patch.multiple(fc, MIB=size, DIRECT=384*size, FULL=512*size,
                               FILL=b'\xff'*size, MIN_KEEP=257*size)
        small.start()
        self.addCleanup(small.stop)

    def image(self, last):
        raw = bytearray(b'\xff'*fc.FULL)
        raw[:4] = b'TEST'
        raw[last-1] = 0x33
        self.name.write_bytes(raw)
        return raw

    def test_identity(self):
        raw = self.image(280*fc.MIB+3)
        record = fc.prepare(self.name, self.out)
        self.assertEqual(record['copy_bytes'], 281*fc.MIB)
        self.assertEqual(self.name.read_bytes(), raw)
        self.assertEqual(self.copy.read_bytes()+fc.FILL*(512-281), raw)
        self.assertEqual(hashlib.sha256(raw).hexdigest(), record['source_sha256'])

    def test_capacity_threshold(self):
        self.image(fc.DIRECT)
        self.assertEqual(fc.prepare(self.name, self.out)['copy_bytes'],fc.DIRECT)

    def test_minimum_keeps_chip_id(self):
        self.image(17*fc.MIB)
        self.assertEqual(fc.prepare(self.name,self.out)['copy_bytes'],257*fc.MIB)

    def test_any_byte_beyond_window_refuses(self):
        for last in (fc.DIRECT+1, fc.FULL):
            self.image(last)
            with self.assertRaises(ValueError):
                fc.prepare(self.name,self.out)
            self.assertEqual(list(self.out.iterdir()),[])

    def test_refuse_unexpected_source(self):
        self.name.write_bytes(b'wrong size')
        with self.assertRaises(ValueError):
            fc.prepare(self.name,self.out)
        self.image(290*fc.MIB)
        with self.assertRaises(ValueError):
            fc.prepare(self.name,self.out,'mismatched')
        self.assertEqual(list(self.out.iterdir()),[])

    def test_conflict(self):
        self.image(281*fc.MIB)
        self.copy.write_bytes(b'existing')
        with self.assertRaises(FileExistsError):
            fc.prepare(self.name,self.out)
        self.assertEqual(self.copy.read_bytes(),b'existing')

    def test_short_write_leaves_no_destination(self):
        raw = self.image(281*fc.MIB)
        with patch.object(fc, 'verify', side_effect=IOError('bad readback')):
            with self.assertRaises(IOError):
                fc.prepare(self.name, self.out)
        self.assertEqual(list(self.out.iterdir()),[])
        self.assertEqual(self.name.read_bytes(),raw)

    def test_verify_damaged_copy(self):
        self.image(281*fc.MIB)
        r = fc.prepare(self.name, self.out)
        with self.copy.open('r+b') as f:
            f.write(b'z')
        with self.assertRaises(ValueError):
            fc.verify(self.copy,r['copy_bytes'],r['source_sha256'])
