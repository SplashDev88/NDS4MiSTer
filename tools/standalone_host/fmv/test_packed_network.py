# SPDX-License-Identifier: GPL-3.0-or-later
import io
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch
import zlib

from load_progress import LoadProgress
from prepare import CHUNK, Source, VirtualRom
from prepared_cache import PACKED, pack_network_block, unpack_network_block
from stream import transfer_network


class PackedNetworkTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.cache = root / 'cache'
        self.raw = b'K'*CHUNK + os.urandom(CHUNK) + b'2'*2013
        file = (root/'cart.nds').open('w+b')
        self.addCleanup(file.close)
        file.write(self.raw)
        file.truncate(256 << 20)
        file.flush()
        self.source = Source(file.fileno())
        self.image = VirtualRom(self.source, self.source.size).finish()
        # Exercise the large-ROM path with two full blocks and a short tail.
        for module in ('stream_load', 'prepared_cache'):
            mock = patch(module+'.transfer_limit', return_value=len(self.raw))
            mock.start()
            self.addCleanup(mock.stop)

    def load(self, hit):
        buf = io.BytesIO()
        work = LoadProgress(buf.write)
        work.enabled = False
        transfer_network(self.source, self.image, ['test'], buf.write, work, self.cache, 'loader')
        buf.seek(0)

        def record():
            return struct.unpack('<Qii', buf.read(16))

        self.assertEqual(record(), (self.source.size, 0, 9 if hit else 0))
        if not hit:
            self.assertEqual(buf.read(len(self.raw)), self.raw)
            self.assertEqual(record(), (len(self.raw), 0, 8))
        else:
            result = bytearray(len(self.raw))
            while True:
                off, n, op = record()
                if op == 10:
                    self.assertTrue(0 < n <= CHUNK and off + n <= len(result))
                    result[off:off+n] = buf.read(n)
                elif op == 8:
                    self.assertEqual((off, n), (len(result), 0))
                    break
                else:
                    self.assertIn(op, (7, 11))
            self.assertEqual(result, self.raw)
        self.assertFalse(buf.read())

    def test_mixed_records_replay_without_rom_body(self):
        self.load(False)
        data, = self.cache.glob('*.data')
        with data.open('rb') as f:
            for expected, flag in [(0, True), (CHUNK, False), (2*CHUNK, True)]:
                at, size = struct.unpack('<QI', f.read(12))
                self.assertEqual((at, bool(size & PACKED)), (expected, flag))
                f.seek(size & ~PACKED, 1)
            self.assertFalse(f.read())
        with patch.object(self.source, 'read', side_effect=AssertionError('reread source')):
            self.load(True)

    def test_excess_truncated_and_trailing_input_rejected(self):
        z = zlib.compress(b'X'*CHUNK)
        for value in (zlib.compress(b'X'*(CHUNK+1)), z[:-1], z+b'!', z+z, b'bad'):
            with self.assertRaises(ValueError):
                unpack_network_block(value, CHUNK)

    def test_damaged_packed_record_and_valid_but_wrong_contents_recover(self):
        self.load(False)
        data, = self.cache.glob('*.data')
        good = data.read_bytes()
        n = struct.unpack_from('<I', good, 8)[0] & ~PACKED
        bad = pack_network_block(b'L'*CHUNK)
        self.assertEqual(len(bad), n)
        for substitute in (bytes(n), bad):
            data.write_bytes(good[:12]+substitute+good[12+n:])
            self.load(True)
            self.assertEqual(data.read_bytes(), good)
        with patch.object(self.source, 'read', side_effect=AssertionError('reread source')):
            self.load(True)

    def test_compressor_queue_failure_still_delivers_the_original(self):
        with patch('concurrent.futures.ThreadPoolExecutor.submit', side_effect=RuntimeError):
            self.load(False)
        self.assertFalse(list(self.cache.glob('*.data')))
        self.assertFalse(list(self.cache.glob('*.tmp')))

    def test_worker_unavailable_during_replay(self):
        self.load(False)
        with patch('concurrent.futures.ThreadPoolExecutor.submit', side_effect=RuntimeError):
            with patch.object(self.source, 'read', side_effect=AssertionError('reread source')):
                self.load(True)

    def test_failed_compression_stores_unpacked_data(self):
        with patch('prepared_cache.zlib.compressobj', side_effect=zlib.error):
            self.load(False)
        with patch.object(self.source, 'read', side_effect=AssertionError('reread source')):
            self.load(True)

    def test_host_disconnect_during_replay(self):
        self.load(False)

        def disconnect(data):
            if len(data) > 16:
                raise BrokenPipeError

        with self.assertRaises(BrokenPipeError):
            transfer_network(self.source, self.image, ['test'], disconnect, LoadProgress(disconnect),
                             self.cache, 'loader')
        self.load(True)


class CacheCPUTests(unittest.TestCase):
    def test_only_arm_worker_inheriting_cpu_zero_moves(self):
        from prepared_cache import cache_cpu_worker
        for arch, count, cpus, move in [
            ('armv7l', 2, {0}, True), ('armv7l', 2, {0, 1}, False),
            ('armv7l', 1, {0}, False), ('armv7l', 2, {1}, False),
            ('aarch64', 2, {0}, False),
        ]:
            with patch('os.uname') as uname, patch('os.cpu_count', return_value=count), \
                    patch('os.sched_getaffinity', return_value=cpus, create=True), \
                    patch('os.sched_setaffinity', create=True) as assign:
                uname.return_value.machine = arch
                cache_cpu_worker()
                if move:
                    assign.assert_called_once_with(0, {1})
                else:
                    assign.assert_not_called()

    def test_restricted_affinity_does_not_break_cache(self):
        from prepared_cache import cache_cpu_worker
        with patch('os.uname') as uname, patch('os.cpu_count', return_value=2), \
                patch('os.sched_getaffinity', return_value={0}, create=True), \
                patch('os.sched_setaffinity', side_effect=OSError, create=True) as assign:
            uname.return_value.machine = 'armv7l'
            cache_cpu_worker()
            assign.assert_called_once_with(0, {1})
