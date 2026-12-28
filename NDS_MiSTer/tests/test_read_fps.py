# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the dependency-free profiler against glyphs from the live RTL."""
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from read_fps import decode, decode_audio

rtl = (ROOT / "rtl/guardian_overlay.sv").read_text()
digits = {key: int(bits, 2) for key, bits in
          re.findall(r"(\d|default): digit = 15'b([01_]+);", rtl)}
labels = {int(x): int(bits, 2) for x, bits in
          re.findall(r"(\d+):\s+glyph = 15'b([01_]+);", rtl)}
labels[19] = digits["3"]


def strip(main, touch, swaps, stride=832):
    glyphs = labels.copy()
    for column, number in ((7, main), (16, touch), (22, swaps)):
        if number is None:
            glyphs[column] = glyphs[column + 1] = digits["default"]
        else:
            glyphs[column] = digits[str(number // 10)] if number >= 10 else 0
            glyphs[column + 1] = digits[str(number % 10)]
    buf = bytearray(12 * stride)
    for column, glyph in glyphs.items():
        for y in range(10):
            for x in range(3):
                if glyph & (1 << (14 - (y // 2) * 3 - x)):
                    offset = y * stride + (column * 4 + x) * 3
                    buf[offset:offset+3] = b"\xff" * 3
    return buf


class TestFPS(unittest.TestCase):
    def test_counters(self):
        for n in range(100):
            values = (n % 61, 60 - (n % 61), n)
            self.assertEqual(decode(strip(*values), 832), values)
        for values in ((None, None, None), (None, 0, 60), (1, None, 0), (60, 5, None)):
            self.assertEqual(decode(strip(*values, stride=288), 288), values)

    def test_audio(self):
        fields = {int(n):int(pattern,2) for n,pattern in
                  re.findall(r"(\d+): audio_label = 15'b([01_]+);",rtl)}
        self.assertEqual(len(fields),8)
        for n in range(100):
            buf = bytearray(12*768)
            values = [(n+17*i)%100 for i in range(8)]
            for i, v in enumerate(values):
                for k, g in enumerate((fields[i],digits[str(v//10)],digits[str(v%10)])):
                    for y in range(10):
                        for x in range(3):
                            pos = 768*y + 3*(16*i + 4*k + x)
                            if g & (1 << (14-(y//2)*3-x)):
                                buf[pos:pos+3] = bytes([255]*3)
            self.assertEqual(decode_audio(buf,768), dict(zip('QUOCPALW',values)))
        buf[768] ^= 255
        for bad in (buf, bytes(768*12), strip(60,30,60)):
            with self.assertRaises(ValueError):
                decode_audio(bad,768)

    def test_invalid_strip(self):
        simple = strip(60, 30, 60)
        for y in range(12):
            simple[y * 832 + 216:y * 832 + 288] = bytes(72)
        torn = strip(60, 30, 60)
        torn[832 + 28 * 3] ^= 255
        for buf in (simple, torn, bytes(832 * 12), bytes(832 * 11), strip(61, 0, 0)):
            with self.assertRaises(ValueError):
                decode(buf, 832)


if __name__ == "__main__":
    unittest.main()
