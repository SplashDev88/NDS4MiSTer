# SPDX-License-Identifier: GPL-3.0-or-later
"""Check the generated flash as seen by DS software on NDS4MiSTer v1.1.5."""
from hashlib import sha256
from pathlib import Path
from struct import unpack_from
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from nitro_firmware import build_firmware, expand_mif


def crc16(data, seed):
    """Independent bit-serial check, least significant bit first."""
    crc = seed
    for byte in data:
        for bit in range(8):
            feedback = (crc ^ (byte >> bit)) & 1
            crc >>= 1
            if feedback:
                crc ^= 0xA001
    return crc


class NitroFirmwareTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.image = expand_mif()

    def test_rtl_image(self):
        # Reference generated with the release's melonDS Firmware(0), runtime
        # defaults and nds_nitro_firmware.vhd address decoder.
        self.assertIsInstance(self.image, bytes)
        self.assertEqual(len(self.image), 0x20000)
        self.assertEqual(sha256(self.image).hexdigest(),
                         'e8a5637a6abc0f1cdb039e3041e1e390d65ca4e63e6ec6c2378b19c07c8c775a')

    def test_flash_regions(self):
        # The 512 MIF words cover two disjoint ranges. In particular, the
        # original generator's boot flag at 0x2ff is outside both ranges.
        self.assertEqual(self.image[0x200:0x1FA00], b'\xff' * (0x1FA00 - 0x200))
        self.assertEqual(self.image[0x1FD00:0x1FE00], b'\xff' * 256)
        packed = self.image[:0x200] + self.image[0x1FA00:]
        self.assertEqual(sha256(packed).hexdigest(),
                         '5020a99fbf451d328bd5ef1fde0f91a2404af7a63508097ca42ce49675dd3831')

    def test_guardian_offline_profile(self):
        final = build_firmware()
        self.assertEqual(sha256(final).hexdigest(),
                         'da6a5793f3dba805ba6b30f822cbc63b7ea4159b1718170386c5f2650f0a8ba7')
        self.assertEqual(final[:0x1FA00], self.image[:0x1FA00])
        self.assertEqual(final[0x1FE00:], self.image[0x1FE00:])
        for base in range(0x1FA00, 0x1FE00, 256):
            page = final[base:base + 256]
            self.assertEqual(crc16(page[:254], 0), unpack_from('<H', page, 254)[0])
            if base < 0x1FC00:
                self.assertEqual(page[:240], self.image[base:base + 240])
                self.assertEqual(page[240:246], bytes.fromhex('11 22 33 44 55 01'))
                self.assertEqual(page[246:254], self.image[base + 246:base + 254])
            elif base == 0x1FC00:
                self.assertEqual(page, self.image[base:base + 256])
            else:
                self.assertEqual(page, bytes(256))

    def test_direct_boot_header(self):
        self.assertEqual(self.image[8:12], b'MELN')
        self.assertEqual(unpack_from('<H', self.image, 0x20)[0] * 8, 0x1FE00)
        self.assertEqual(self.image[4:6] + self.image[0x26:0x28], bytes(4))

    def test_wifi_calibration_and_access_points(self):
        checksum, length = unpack_from('<HH', self.image, 0x2A)
        self.assertEqual(length, 0x138)
        self.assertEqual(crc16(self.image[0x2C:0x2C + length], 0), checksum)
        self.assertEqual(self.image[0x36:0x3C], bytes.fromhex('00 09 bf 11 22 33'))
        for slot in range(3):
            with self.subTest(slot=slot):
                base = 0x1FA00 + slot * 256
                page = self.image[base:base + 256]
                self.assertEqual(page[0x40:0x60].rstrip(b'\0'), b'melonAP' if slot == 0 else b'')
                self.assertEqual(page[0xE7], 0 if slot == 0 else 0xFF)
                self.assertEqual(crc16(page[:0xFE], 0), unpack_from('<H', page, 0xFE)[0])

    def test_user_pages_and_touch_calibration(self):
        self.assertEqual(self.image[0x1FE00:0x1FF00], self.image[0x1FF00:])
        for base in (0x1FE00, 0x1FF00):
            with self.subTest(base=hex(base)):
                page = self.image[base:base + 256]
                self.assertEqual(page[:5], bytes((5, 0, 0, 1, 1)))  # version, color, Jan 1
                self.assertEqual(page[6:0x1A], 'MiSTer'.encode('utf-16le').ljust(20, b'\0'))
                self.assertEqual(unpack_from('<H', page, 0x1A)[0], 6)
                self.assertEqual(unpack_from('<HHBBHHBB', page, 0x58),
                                 (0, 0, 0, 0, 255 << 4, 191 << 4, 255, 191))
                self.assertEqual(unpack_from('<H', page, 0x64)[0], 0x31)  # English, max backlight
                counter, checksum = unpack_from('<HH', page, 0x70)
                self.assertEqual((counter, checksum), (0, 0x4C4C))
                self.assertEqual(crc16(page[:0x70], 0xFFFF), checksum)


if __name__ == '__main__':
    unittest.main()
