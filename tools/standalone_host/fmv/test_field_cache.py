# SPDX-License-Identifier: GPL-3.0-or-later
"""Small synthetic images exercise the release reader without game data."""
import hashlib
import io
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

from prepare import CHUNK, Source, VirtualRom
from load_progress import LoadProgress
from stream import field_plan, field_window, transfer_field


class FieldCacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.rom = self.folder / 'fixture.nds'
        self.original = bytes(range(256)) * (CHUNK // 256) + b'\xff' * CHUNK + b'z' * 512
        self.rom.write_bytes(self.original)
        self.cache = self.folder / 'prepared'
        self.env = dict(NDS_ROM_CACHE_DIR=str(self.cache), NDS_ROM_STREAM_PATCHES='1',
                        NDS_GUEST_PATCH_IDS='@catalog', NDS_GUEST_PATCH_FALLBACK_FMV='1')
        self.plan = (None, [], '', len(self.original), hashlib.sha256(self.original[:512]).hexdigest())

    def run_load(self, plan=None, network=True):
        out = io.BytesIO()
        work = LoadProgress(out.write)
        work.enabled = False
        with self.rom.open('rb') as f, patch('stream.is_cifs', return_value=network), \
                patch('prepared_cache.loader_identity', return_value='test'):
            result = transfer_field(Source(f.fileno()), plan or self.plan, self.env, out.write, work)
        if not result:
            self.assertEqual(out.tell(), 0)
            return None
        out.seek(0)
        size, n, op = struct.unpack('<Qii', out.read(16))
        self.assertEqual((n, op), (0, 9))
        got = bytearray(b'\xff' * size)
        checked, prepared = 0, False
        while True:
            at, n, op = struct.unpack('<Qii', out.read(16))
            if op == 10:
                self.assertTrue(0 < n <= CHUNK and at + n <= size)
                got[at:at+n] = out.read(n)
            elif op == 7:
                self.assertTrue(checked <= at <= size)
                checked = at
            elif op == 11:
                self.assertFalse(prepared)
                self.assertEqual(checked, size)
                prepared = True
            else:
                self.assertEqual((at, n, op), (size, 0, 8))
                self.assertTrue(prepared)
                self.assertFalse(out.read())
                return bytes(got)

    def test_sparse_cache_and_damaged_record(self):
        self.assertEqual(self.run_load(), self.original)
        data, = self.cache.glob('*.data')
        self.assertLess(data.stat().st_size, 128)
        with patch('prepared_cache.Writer.append', side_effect=AssertionError('unexpected cache miss')):
            self.assertEqual(self.run_load(), self.original)
        with data.open('r+b') as f:
            f.write(struct.pack('<Q', CHUNK))
        self.assertEqual(self.run_load(), self.original)

    def test_source_and_catalog_change(self):
        self.assertEqual(self.run_load(), self.original)
        self.rom.write_bytes(self.original[:-1]+b'a')
        os.utime(self.rom, (1000, 1000))
        self.assertEqual(self.run_load(), self.rom.read_bytes())
        new = (*self.plan[:2], 'another-catalog', *self.plan[3:])
        self.assertEqual(self.run_load(new), self.rom.read_bytes())
        self.assertEqual(len(list(self.cache.glob('*.data'))), 3)

    def test_patch_and_bad_identity(self):
        def overlay(source, manifest, ids):
            image = VirtualRom(source, source.size)
            image.add(CHUNK, b'hello')
            return image.finish(), dict(state='applied_to_virtual_image')
        args = (dict(game_code='TEST', revision=0, header_sha1='0'*40, patches=[{}]), ['test'], 'catalog',
                *self.plan[3:])
        wanted = self.original[:CHUNK]+b'hello'+self.original[CHUNK+5:]
        with patch('guest_byte_patch.assemble', side_effect=overlay):
            self.assertEqual(self.run_load(args), wanted)
        with patch('guest_byte_patch.assemble', side_effect=AssertionError('unexpected reassembly')):
            self.assertEqual(self.run_load(args), wanted)
        # Simulate a server returning different populated bytes without
        # changing its file metadata. Never commit an edit to that image.
        real_read = os.pread
        def changed(fd, n, at):
            data = real_read(fd, n, at)
            return b'?' + data[1:] if at == 0 and n == CHUNK else data
        with patch('stream.os.pread', side_effect=changed):
            with self.assertRaisesRegex(ValueError, 'changed since field'):
                self.run_load(args)
        self.assertFalse(list(self.cache.glob('*.data')))
        with self.rom.open('rb') as f:
            self.assertIsNone(field_plan(Source(f.fileno()), self.env))

    def test_read_ahead_preserves_order_and_propagates_failure(self):
        def records():
            yield from range(35)
            raise OSError('CIFS read failed')
        self.assertEqual(list(field_window(iter(range(70)))), list(range(70)))
        with patch('concurrent.futures.ThreadPoolExecutor', side_effect=RuntimeError):
            self.assertEqual(list(field_window(iter(range(70)))), list(range(70)))
        with self.assertRaisesRegex(OSError, 'CIFS read failed'):
            list(field_window(records()))
        stream = field_window(records())
        self.assertEqual(next(stream), 0)
        stream.close()

    def test_local_raw_images_and_disabled_cache_keep_existing_reader(self):
        self.assertIsNone(self.run_load(network=False))
        with patch('prepared_cache.Store', side_effect=OSError('read-only')):
            self.assertIsNone(self.run_load())
        self.env['NDS_ROM_CACHE_DIR'] = 'off'
        self.assertIsNone(self.run_load())
        self.assertFalse(self.cache.exists())

    def test_kart_revisions_and_catalog_selection(self):
        from stream import KART_CATALOG
        catalog = Path(__file__).resolve().with_name('guest_catalog.json')
        self.env.update(NDS_GUEST_PATCH_MANIFEST=str(catalog), NDS_GUEST_PATCH_SHA256='0' * 64)
        with self.rom.open('wb') as f:
            f.truncate(32 << 20)

        def select(code, revision=0):
            with self.rom.open('r+b') as f:
                f.seek(12)
                f.write(code)
                f.seek(30)
                f.write(bytes([revision]))
                f.flush()
                return field_plan(Source(f.fileno()), self.env)

        for code in (b'AMCE', b'AMCP', b'AMCJ', b'AMCK'):
            self.assertIs(select(code)[0], KART_CATALOG)
            self.assertIsNone(select(code, 1))
        for code in (b'AM3P', b'A39E', b'A39J', b'AMCX'):
            self.assertIsNone(select(code))
        self.env['NDS_GUEST_PATCH_MANIFEST'] = str(self.folder / catalog.name)
        self.assertIsNone(select(b'AMCE'))

    def test_expanded_arm9_cache_and_recovery(self):
        from stream import KART_CATALOG
        # An expanded program crosses the normal 1 MiB cache bound and
        # requires multiple writes to the reset-held cartridge.
        data = b'x' * (4 * CHUNK + 88)
        self.rom.write_bytes(self.original[:CHUNK] + b'\xff' * (5 * CHUNK))
        plan = (KART_CATALOG, ['guest_catalog.json'], 'pinned', 6 * CHUNK, 'header')
        expected = b'HEAD' + self.original[4:CHUNK] + data + b'\xff' * (5 * CHUNK - len(data))

        def prepare(source, env):
            self.assertEqual(source.sha256(), hashlib.sha256(self.rom.read_bytes()).hexdigest())
            img = VirtualRom(source, source.size)
            img.add(0, b'HEAD')
            img.add(CHUNK, data)
            return img.finish(), {'state': 'applied_to_virtual_image'}

        with patch('guest_byte_patch.from_environment', side_effect=prepare) as prepare_call:
            self.assertEqual(self.run_load(plan), expected)
            self.assertEqual(self.run_load(plan), expected)
            self.assertEqual(prepare_call.call_count, 1)
            cache, = self.cache.glob('*.data')
            cache.write_bytes(cache.read_bytes()[:-1])
            self.assertEqual(self.run_load(plan), expected)
            self.assertEqual(prepare_call.call_count, 2)
            self.assertEqual(self.run_load(plan, network=False), expected)
