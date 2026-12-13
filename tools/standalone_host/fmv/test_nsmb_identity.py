# SPDX-License-Identifier: GPL-3.0-only
import hashlib
import tempfile
import unittest
import zlib
from nsmb_runtime import matches_image
from prepare import Source


class CartridgeTests(unittest.TestCase):
    def test_full_image_guards(self):
        data = b'reissue test image' * 160000
        profile = dict(source_size=len(data), source_sha256='0' * 64,
                       wii_u_vc_sha1=hashlib.sha1(data).hexdigest(),
                       wii_u_vc_crc32=f'{zlib.crc32(data):08x}')
        with tempfile.TemporaryFile() as f:
            f.write(data)
            f.flush()
            source = Source(f.fileno())
            progress = []
            self.assertTrue(matches_image(source, profile, progress.append))
            self.assertEqual(progress[-1], len(data))
            for field in ('wii_u_vc_sha1', 'wii_u_vc_crc32', 'source_size'):
                changed = dict(profile, **{field: 0})
                self.assertFalse(matches_image(source, changed, progress.append))
            digest = hashlib.sha256(data).hexdigest()
            retail = dict(profile, source_sha256=digest, wii_u_vc_sha1='invalid')
            self.assertTrue(matches_image(source, retail, progress.append))
            us = dict(source_size=len(data), source_sha256='0' * 64)
            self.assertFalse(matches_image(source, us, progress.append))
            us['wii_u_vc_sha256'] = digest
            self.assertTrue(matches_image(source, us, progress.append))


if __name__ == '__main__':
    unittest.main()
