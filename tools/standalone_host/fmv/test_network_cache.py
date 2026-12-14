# SPDX-License-Identifier: GPL-3.0-or-later
import hashlib
import io
import json
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
from prepare import CHUNK, Source, VirtualRom
from load_progress import LoadProgress
from stream import is_cifs, network_plan, transfer_network


class NetworkCacheTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.rom = Path(self.folder.name)/'game.nds'
        self.root = self.rom.parent/'prepared'
        self.raw = bytes(range(256)) * 2099
        self.rom.write_bytes(self.raw)
        self.file = self.rom.open('rb')
        self.addCleanup(self.file.close)
        self.source = Source(self.file.fileno())
        self.image = VirtualRom(self.source, self.source.size).finish()

    def transfer(self, loader='fixture', emit=None):
        dest = io.BytesIO()
        put = emit or dest.write
        work = LoadProgress(put)
        work.enabled = False
        transfer_network(self.source, self.image, ['fixture'], put, work, self.root, loader)
        return dest.getvalue()

    def check_replay(self):
        data = io.BytesIO(self.transfer())
        self.assertEqual(struct.unpack('<Qii', data.read(16)), (len(self.raw), 0, 9))
        result = bytearray(b'\xff' * len(self.raw))
        checked = 0
        prepared = False
        while True:
            at, length, kind = struct.unpack('<Qii', data.read(16))
            if kind == 10:
                self.assertLessEqual(at + length, len(self.raw))
                self.assertTrue(0 < length <= CHUNK)
                result[at:at+length] = data.read(length)
            elif kind == 7:
                self.assertTrue(checked <= at <= len(self.raw))
                checked = at
            elif kind == 11:
                self.assertEqual(checked, len(self.raw))
                self.assertFalse(prepared)
                prepared = True
            else:
                self.assertTrue(prepared)
                self.assertEqual((at, length, kind), (len(self.raw), 0, 8))
                self.assertFalse(data.read())
                break
        self.assertEqual(result, self.raw)

    def check_first(self):
        header = lambda op: struct.pack('<Qii', len(self.raw), 0, op)
        self.assertEqual(self.transfer(), header(0) + self.raw + header(8))

    def test_cold_warm_and_loader_change(self):
        self.check_first()
        with patch.object(self.source, 'read', side_effect=AssertionError('reloaded')):
            self.check_replay()
        self.assertEqual(self.transfer('other')[16:-16], self.raw)
        self.assertEqual(len(list(self.root.glob('*.data'))), 2)

    def test_corruption_and_malformed_offsets_are_overwritten(self):
        self.check_first()
        data, = self.root.glob('*.data')
        for offset in (21, 12 + CHUNK, -4):
            content = bytearray(data.read_bytes())
            content[offset] ^= 0x40
            data.write_bytes(content)
            if offset == 12 + CHUNK:
                meta = data.with_suffix('.json')
                info = json.loads(meta.read_text())
                info['sha256'] = hashlib.sha256(content).hexdigest()
                meta.write_text(json.dumps(info))
            self.check_replay()
            with patch.object(self.source, 'read', side_effect=AssertionError('reloaded')):
                self.check_replay()

    def test_disabled_write_and_interruption(self):
        with patch('prepared_cache.Store.reserve', return_value=False):
            self.check_first()
        with patch('prepared_cache.os.fsync', side_effect=OSError('no space')):
            self.check_first()
        def interrupted(data):
            if len(data) > 16:
                raise BrokenPipeError
        with self.assertRaises(BrokenPipeError):
            self.transfer(emit=interrupted)
        self.assertFalse(list(self.root.glob('*.data')))
        self.assertFalse(list(self.root.glob('*.tmp')))

    def test_change_during_read(self):
        def update(data):
            if len(data) > 16:
                os.utime(self.rom, (31337, 31337))
        with self.assertRaises(ValueError):
            self.transfer(emit=update)
        self.assertFalse(list(self.root.glob('*.data')))

    def test_network_game_revision_and_original_only(self):
        env = dict(NDS_ROM_STREAM_PATCHES='1')
        with self.rom.open('r+b') as file:
            file.truncate(32 << 20)
            def plan(code, rev, settings=env, modified=False):
                file.seek(12)
                file.write(code)
                file.seek(30)
                file.write(bytes([rev]))
                file.flush()
                source = Source(file.fileno())
                image = VirtualRom(source, source.size)
                if modified:
                    image.add(23, b'x')
                return network_plan(source, image.finish(), settings)
            with patch('stream.is_cifs', return_value=False):
                self.assertIsNone(plan(b'YIVE', 0))
            with patch('stream.is_cifs', return_value=True):
                self.assertTrue(plan(b'YIVE', 0))
                self.assertTrue(plan(b'ADGJ', 1))
                self.assertIsNone(plan(b'ADGJ', 2))
                self.assertIsNone(plan(b'A2DE', 0))
                self.assertIsNone(plan(b'YIVE', 0, modified=True))
                self.assertIsNone(plan(b'YIVE', 0, {}))
                self.assertIsNone(plan(b'YIVE', 0, dict(env, NDS_ROM_CACHE_DIR='off')))

    def test_mount_identity(self):
        dev = self.source.stat.st_dev
        row = f'1 0 {os.major(dev)}:{os.minor(dev)} / /mnt rw - cifs share rw'
        with patch('builtins.open', return_value=io.BytesIO(row.encode())):
            self.assertTrue(is_cifs(self.source))
        with patch('builtins.open', return_value=io.BytesIO(row.replace('cifs', 'vfat').encode())):
            self.assertFalse(is_cifs(self.source))

    def test_missing_worker_falls_back_to_normal_transfer(self):
        with patch('concurrent.futures.ThreadPoolExecutor.submit', side_effect=RuntimeError):
            self.check_first()
        self.assertFalse(list(self.root.glob('*.data')))
        self.assertFalse(list(self.root.glob('*.tmp')))

    def test_queued_write_and_interrupted_replay(self):
        from prepared_cache import Writer
        import threading
        original = Writer.append
        sent = threading.Event()
        overlap = []
        def append(writer, at, data):
            if at == 0:
                overlap.append(sent.wait(2))
            original(writer, at, data)
        chunks = []
        def read(data):
            if len(data) > 16:
                chunks.append(data)
                if len(chunks) == 2:
                    sent.set()
        with patch.object(Writer, 'append', append):
            self.transfer(emit=read)
        self.assertEqual(overlap, [True])
        self.assertEqual(b''.join(chunks), self.raw)
        def stop(data):
            if len(data) > 16:
                raise BrokenPipeError()
        with self.assertRaises(BrokenPipeError):
            self.transfer(emit=stop)
        self.check_replay()
