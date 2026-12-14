# SPDX-License-Identifier: GPL-3.0-only
"""NSMB loader regression tests using synthetic data only."""
import os
import random
import struct
import unittest
from unittest.mock import patch

import nsmb_runtime as nsmb
from load_progress import LoadProgress
from ndspy import codeCompression


def reference_encode(data, pos):
    """Original exhaustive longest match, with the nearest match winning ties."""
    encoded = bytearray()
    while pos < len(data):
        flags = len(encoded)
        encoded.append(0)
        for bit in range(7, -1, -1):
            if pos == len(data):
                break
            for width in range(min(18, len(data) - pos), 2, -1):
                at = data.rfind(data[pos:pos+width], max(0, pos-4098), pos)
                if at >= 0:
                    encoded[flags] |= 1 << bit
                    encoded.extend(struct.pack('>H', ((width-3) << 12) | (pos-at-3)))
                    pos += width
                    break
            else:
                encoded.append(data[pos])
                pos += 1
    return encoded


class NSMBProgressTests(unittest.TestCase):
    def test_backwards_lz_matches_reference(self):
        rng = random.Random(42)
        cases = [(b'\x00' * 11000, 0), (b'abcabcdabcdefabcdefg' * 540, 4098),
                 (b'abcdefgabcxabcdefg', 11), (b'abcabcabc', 3),
                 (b'abcdefg' + b'x' * 4091 + b'abcdefg', 4098)]
        for alphabet in (3, 12, 256):
            cases.append((bytes(rng.randrange(alphabet) for _ in range(11570)), 139))
        for data, start in cases:
            with self.subTest(size=len(data), prefix=data[:12]):
                marks = []
                def report(done, total):
                    self.assertEqual(total, len(data) - start)
                    marks.append(done)
                actual = nsmb._encode_rows(data, start, len(data), True, report)
                self.assertEqual(actual, reference_encode(data, start))
                self.assertEqual(marks, sorted(set(marks)))
                self.assertEqual(marks[-1], len(data) - start)
                if len(data) - start > 4096:
                    self.assertGreater(len(marks), 2)

    def test_partial_and_crossing_groups_rejected(self):
        with self.assertRaisesRegex(ValueError, 'partial cell block'):
            nsmb._encode_rows(b'abcd', 0, 4, False)
        with self.assertRaisesRegex(ValueError, 'boundary differs'):
            nsmb._encode_rows(b'1234567123', 0, 9, True)

    def test_decompression_progress(self):
        raw = b'stage-cell' * 8100
        packed = codeCompression.compress(raw)
        marks = []
        result = codeCompression.decompress(packed, progress=lambda n, total: marks.append((n, total)))
        self.assertEqual(result, raw)
        self.assertEqual(result, codeCompression.decompress(packed))
        self.assertGreater(len(marks), 3)
        total = marks[-1][1]
        self.assertEqual(marks[-1][0], total)
        self.assertTrue(all(0 < n <= t == total for n, t in marks))
        self.assertEqual(marks, sorted(set(marks)))

    def test_host_keeps_legacy_byte_counts(self):
        def assemble(source, mode, progress, *, work):
            progress(4096)
            work.update(0, 4000)
        for enabled in ('0', '1'):
            messages = []
            with patch.dict(os.environ, NDS_ROM_LOAD_PROGRESS=enabled), \
                    patch.object(nsmb, 'assemble', assemble):
                nsmb.assemble_for_host(None, 'lookup+bones', LoadProgress(messages.append))
            expected = [(4096, 0, 7)]
            if enabled == '1':
                expected = [(0, 0, 13)] + expected + [(4000, 0, 13)]
            self.assertEqual([struct.unpack('<Qii', m) for m in messages], expected)
