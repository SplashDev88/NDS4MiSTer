# SPDX-License-Identifier: GPL-3.0-only
"""Synthetic admission and real disposable-worker protocol checks."""
import copy
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

from guest_byte_patch import assemble, from_environment, replace_blz_windows, SELECTION_KEYS, extend_relocated_itcm
from prepare import Source, VirtualRom, read_overlay


class TitleModelTests(unittest.TestCase):
    def test_type40_roundtrip(self):
        from guest_byte_patch import pack_lz40, unpack_lz40
        for data in (b'x', bytes(range(256)), b'xy' * 50000, bytes(range(33)) * 777):
            self.assertEqual(unpack_lz40(pack_lz40(data)), data)

    def test_pruned_group_restores_coordinates(self):
        from guest_byte_patch import prune_model_groups, model_commands
        # A removed vertex sets (10, 20, 30). The following group uses a delta of +1 X.
        data = struct.pack('<12I', 0x40412340, 0, 10 | 20 << 16, 30, 0,
                           0x00004128, 1, 0, 0, 0, 0, 0)
        commands = list(model_commands(prune_model_groups(data, {0})))
        self.assertEqual(commands, [(0x40, (0,)), (0x23, (11 | 20 << 16, 30)), (0x41, ())])
        self.assertEqual(prune_model_groups(data, {0, 1}), b'')


class BlzWindowTests(unittest.TestCase):
    def test_literals_are_read_from_the_edited_image(self):
        # A synthetic literal group plus header padding. The eight bytes
        # retain the original backwards decoding order.
        import base64
        prefix = b'HEADER!!'
        stored = b'abcdefgh'[::-1] + b'\x00'
        raw = prefix + stored + b'\xff' * 3 + struct.pack('<II', (11 << 24) | 20, 8)
        decoded = prefix + b'x' * 20 + b'12345678'
        window = dict(start=0, end=9, decoded_start=0, decoded_end=8,
                      controls=base64.b64encode(b'\x00').decode())
        encoded = replace_blz_windows(raw, decoded, [window])
        self.assertEqual(encoded[:8], prefix)
        self.assertEqual(encoded[8:17], b'12345678' + b'\x00')
        with self.assertRaises(ValueError):
            replace_blz_windows(raw, decoded, [window, window])


class RelocatedArm9Tests(unittest.TestCase):
    def test_expanded_stream_and_occupied_padding(self):
        from ndspy import codeCompression, _common
        address = 0x02000000
        settings, edit_at = 64, 0x4010
        decoded = bytearray(0x4840)
        decoded[edit_at:edit_at+4] = b'orig'
        length = len(codeCompression.compress(decoded, isArm9=True))
        struct.pack_into('<I', decoded, settings, address + length)
        stored = codeCompression.compress(decoded, isArm9=True)
        self.assertEqual(len(stored), length)
        updated = decoded.copy()
        updated[edit_at:edit_at+4] = b'edit'
        struct.pack_into('<I', updated, settings, 0)
        used = 512 + len(stored)
        dest = (used + 4095) & ~4095
        end = (dest + len(updated) + 511) & ~511
        rom = bytearray(b'\xff' * (end + 512))
        header = bytearray(512)
        header[12:16] = b'TEST'
        struct.pack_into('<4I', header, 0x20, 512, address, address, length)
        struct.pack_into('<I', header, 0x80, used)
        rom[:512] = header
        rom[512:used] = stored
        recipe = dict(id='expand', settings_word=settings,
                      output_sha256=hashlib.sha256(updated).hexdigest(),
                      edits=[dict(offset=edit_at, before=b'orig'.hex(), after=b'edit'.hex())])
        manifest = dict(schema_version=1, game_code='TEST', revision=0, header_bytes=352,
                        header_sha1=hashlib.sha1(header[:352]).hexdigest(),
                        arm9_sha256=hashlib.sha256(stored).hexdigest(),
                        arm9_crc32=f'{zlib.crc32(stored):08x}', delivery='relocated_arm9',
                        patches=[recipe])
        for occupied in (False, True):
            with self.subTest(occupied=occupied), tempfile.TemporaryFile() as f:
                if occupied:
                    rom[dest+len(updated)] = 0x75
                f.write(rom)
                f.flush()
                manifest['rom_sha256'] = hashlib.sha256(rom).hexdigest()
                image, report = assemble(Source(f.fileno()), manifest, ['expand'])
                actual = b''.join(image.blocks())
                if occupied:
                    self.assertEqual(report['state'], 'skipped')
                    self.assertEqual(actual, bytes(rom))
                else:
                    self.assertEqual(report['state'], 'applied_to_virtual_image')
                    expected = rom.copy()
                    struct.pack_into('<I', expected, 0x20, dest)
                    struct.pack_into('<I', expected, 0x2c, len(updated))
                    struct.pack_into('<I', expected, 0x80, end)
                    struct.pack_into('<H', expected, 0x15e, _common.crc16(expected[:0x15e]))
                    expected[dest:dest+len(updated)] = updated
                    self.assertEqual(actual, bytes(expected))


class ItcmExtensionTests(unittest.TestCase):
    def test_relocated_extension_reserves_arena_and_preserves_other_initializers(self):
        address, itcm, blob, table, settings = 0x02000000, 0x01ff8000, 128, 144, 32
        data = bytearray(table + 24)
        struct.pack_into('<I', data, 8, itcm+8)
        struct.pack_into('<3I', data, settings, address+table, address+len(data), address+blob)
        data[blob:table] = b'ITCMcodeDTCMdata'
        struct.pack_into('<6I', data, table, itcm, 8, 0, 0x027e0000, 8, 16)
        recipe = dict(settings_offset=settings, arena_offset=8, entry_address=itcm+8,
                      table_before=data[table:].hex(), text=b'new!'.hex())
        result = extend_relocated_itcm(data, address, recipe)
        self.assertEqual(len(result), len(data)+4)
        self.assertEqual(result[blob:table+4], b'ITCMcodenew!DTCMdata')
        self.assertEqual(struct.unpack_from('<3I', result, settings),
                         (address+table+4, address+len(data)+4, address+blob))
        self.assertEqual(struct.unpack_from('<I', result, 8)[0], itcm+12)
        self.assertEqual(struct.unpack_from('<6I', result, table+4),
                         (itcm, 12, 0, 0x027e0000, 8, 16))
        self.assertEqual(data[blob:table], b'ITCMcodeDTCMdata')
        for field, value in [('arena_offset', settings), ('entry_address', itcm+12),
                             ('table_before', '00'*24), ('text', '00'),
                             ('text', '00'*32768)]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                extend_relocated_itcm(data, address, dict(recipe, **{field: value}))

    def test_preserves_second_initializer_and_rejects_occupied_footer_space(self):
        from ndspy import _common
        base, itcm, dtcm = 0x02000000, 0x01ff8000, 0x027e0000
        settings, arena, blob, table = 32, 8, 128, 144
        raw = bytearray(table + 24)
        struct.pack_into('<I', raw, arena, itcm + 8)
        struct.pack_into('<3I', raw, settings, base + table, base + len(raw), base + blob)
        struct.pack_into('<II', raw, settings + 28, 0xdec00621, 0x2106c0de)
        raw[blob:table] = b'ITCMcodeDTCMdata'
        struct.pack_into('<6I', raw, table, itcm, 8, 0, dtcm, 8, 16)
        extra = b'code'
        expected = raw.copy()
        struct.pack_into('<I', expected, arena, itcm + 8 + len(extra) + 64)
        struct.pack_into('<II', expected, settings, base + table + 4, base + len(raw) + 4)
        struct.pack_into('<II', expected, table + 4, 12, 64)
        expected[blob+8:blob+8] = extra

        header = bytearray(512)
        header[12:16] = b'TEST'
        struct.pack_into('<4I', header, 0x20, 512, base, base, len(raw))
        struct.pack_into('<I', header, 0x30, 1024)
        footer = struct.pack('<3I', 0xdec00621, settings, 0)
        image = header + raw + footer + bytearray(b'\xff' * 512)
        recipe = dict(id='camera', settings_offset=settings, arena_offset=arena,
                      entry_address=itcm+8, bss_size=64, text=extra.hex(), edits=[],
                      output_arm9_sha256=hashlib.sha256(expected).hexdigest())
        manifest = dict(schema_version=1, game_code='TEST', revision=0, header_bytes=352,
                        header_sha1=hashlib.sha1(header[:352]).hexdigest(),
                        arm9_sha256=hashlib.sha256(raw).hexdigest(), arm9_crc32='%08x'%zlib.crc32(raw),
                        delivery='extend_itcm', patches=[recipe])
        for occupied in (False, True):
            with self.subTest(occupied=occupied), tempfile.TemporaryFile() as f:
                if occupied:
                    image[512+len(raw)+len(footer)] = 0x3a
                f.write(image)
                f.flush()
                manifest['rom_sha256'] = hashlib.sha256(image).hexdigest()
                result, report = assemble(Source(f.fileno()), manifest, ['camera'])
                actual = b''.join(result.blocks())
                if occupied:
                    self.assertEqual(report['state'], 'skipped')
                    self.assertEqual(actual, image)
                else:
                    self.assertEqual(report['state'], 'applied_to_virtual_image')
                    self.assertEqual(len(actual), len(image))
                    self.assertEqual(actual[512:512+len(expected)+len(footer)], expected+footer)
                    self.assertEqual(struct.unpack_from('<I', actual, 0x2c)[0], len(expected))
                    self.assertEqual(struct.unpack_from('<H', actual, 0x15e)[0], _common.crc16(actual[:0x15e]))


class GuestPatchTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.rom = self.root/'original.nds'
        self.manifest_path = self.root/'manifest.json'
        raw = bytearray(1024)
        raw[12:16] = b'TEST'
        struct.pack_into('<4I', raw, 0x20, 512, 0x02000000, 0x02000000, 512)
        raw[512:] = bytes.fromhex('0000a0e1')*128
        self.raw = bytes(raw)
        self.rom.write_bytes(raw)
        self.fd = os.open(self.rom, os.O_RDONLY)
        self.source = Source(self.fd)
        self.manifest = dict(schema_version=1, header_bytes=352,
            header_sha1=hashlib.sha1(raw[:352]).hexdigest(), rom_sha256=hashlib.sha256(raw).hexdigest(),
            arm9_sha256=hashlib.sha256(raw[512:]).hexdigest(), game_code='TEST', revision=0,
            arm9_crc32=f'{zlib.crc32(raw[512:]):08x}', patches=[dict(
                id='one', cpu='arm9', target='arm9.bin/main_loaded', addr='0x02000020', mode='arm',
                expect=raw[544:552].hex(), replace='0100a0e30200a0e3', enabled=False,
                data_guards=[dict(addr='0x02000080', expect=raw[640:648].hex())])])

    def tearDown(self):
        os.close(self.fd)
        self.temp.cleanup()

    def environment(self, manifest=None, selection='one'):
        raw = json.dumps(self.manifest if manifest is None else manifest).encode()
        self.manifest_path.write_bytes(raw)
        return dict(zip(SELECTION_KEYS, [str(self.manifest_path), hashlib.sha256(raw).hexdigest(), selection]))

    def result(self, env):
        image, report = from_environment(self.source, env)
        return b''.join(image.blocks()), report

    def expected(self):
        raw = bytearray(self.raw)
        raw[544:552] = bytes.fromhex(self.manifest['patches'][0]['replace'])
        return bytes(raw)

    def test_explicit_disabled_candidate_changes_only_guarded_bytes(self):
        got, report = self.result(self.environment())
        self.assertEqual(got, self.expected())
        self.assertEqual(report['state'], 'applied_to_virtual_image')
        self.assertFalse(self.manifest['patches'][0]['enabled'])
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_manifest_pin_partial_missing_and_invalid_selection_fall_back(self):
        good = self.environment()
        cases = [{}, dict(good, NDS_GUEST_PATCH_SHA256='0'*64),
                 dict(good, NDS_GUEST_PATCH_MANIFEST=str(self.root/'missing'))]
        cases += [{k:v for k,v in good.items() if k != missing} for missing in SELECTION_KEYS]
        cases += [dict(good, NDS_GUEST_PATCH_IDS=s) for s in ['', 'unknown', 'one,one', 'one,', ' one']]
        for env in cases:
            with self.subTest(env=env):
                got, report = self.result(env)
                self.assertEqual(got, self.raw)
                self.assertEqual(report['state'], 'skipped')

    def test_identity_and_original_guards_fail_atomically(self):
        cases = []
        for field in ['header_sha1','rom_sha256','arm9_sha256','game_code','arm9_crc32']:
            m = copy.deepcopy(self.manifest); m[field] = 'wrong'; cases.append(m)
        m = copy.deepcopy(self.manifest); m['revision'] = 1; cases.append(m)
        for field, value in [('expect','00'*8), ('cpu','arm7'), ('target','overlay:12'),
                             ('addr','0x02000021'), ('hook','new-service'), ('scratch_bytes',8),
                             ('overlay',12), ('replace','00'*4)]:
            m = copy.deepcopy(self.manifest); m['patches'][0][field] = value; cases.append(m)
        m = copy.deepcopy(self.manifest); m['patches'][0]['data_guards'][0]['expect'] = '00'*8; cases.append(m)
        for m in cases:
            got, report = self.result(self.environment(m))
            self.assertEqual(got, self.raw)
            self.assertEqual(report['state'], 'skipped')

    def test_interdependent_instructions_require_all_patches(self):
        profile = copy.deepcopy(self.manifest)
        more = dict(profile['patches'][0], id='two', addr='0x02000040')
        profile['patches'].append(more)
        profile['atomic_selection'] = True
        image, report = assemble(self.source, profile, ['one'])
        self.assertEqual(report['state'], 'skipped')
        self.assertFalse(image.patches)

    def test_native_color_prepares_gameplay_and_converter_together(self):
        manifest = copy.deepcopy(self.manifest)
        manifest.update(delivery='native_movie_color', atomic_selection=True,
                        movie_color={'converter_branch': {'pc': 0x01ffdcf0}})
        manifest['patches'] = [p for p in manifest['patches'] if p['id'] == 'one']
        with patch('guest_byte_patch.assemble_movie') as prepare:
            image, report = assemble(self.source, manifest, ['one'])
            self.assertIs(image, prepare.return_value)
            self.assertTrue(report['movie_color'])
            prepared = prepare.call_args.args[1]
            self.assertEqual(prepared['source_sha256'], manifest['rom_sha256'])
            self.assertEqual(prepared['movies'], [])
            self.assertEqual(prepared['overlays'], [])
            self.assertEqual([p['pc'] for p in prepared['code_patches']],
                             [0x02000020, 0x01ffdcf0])
            prepare.side_effect = ValueError('converter identity differs')
            unchanged, report = assemble(self.source, manifest, ['one'])
            self.assertEqual(report['state'], 'skipped')
            self.assertEqual(report['applied'], [])
            self.assertEqual(b''.join(unchanged.blocks()), self.raw)

    def test_multiple_selection_and_overlap_fall_back_as_one_transaction(self):
        m = copy.deepcopy(self.manifest)
        second = dict(m['patches'][0], id='two', addr='0x02000040')
        m['patches'].append(second)
        got, report = self.result(self.environment(m, 'one,two'))
        expected = bytearray(self.expected()); expected[576:584] = bytes.fromhex(second['replace'])
        self.assertEqual(got, expected); self.assertEqual(len(report['applied']), 2)
        for address in ['0x02000020','0x02000080']:
            second['addr'] = address
            got, report = self.result(self.environment(m, 'one,two'))
            self.assertEqual(got, self.raw); self.assertEqual(report['applied'], [])

    def test_source_change_is_not_a_successful_fallback(self):
        env = self.environment()
        self.rom.write_bytes(b'short')
        with self.assertRaises(ValueError): self.result(env)

    def worker(self, env):
        environment = {k:v for k,v in os.environ.items() if not k.startswith('NDS_')}
        environment.update(env, NDS_ROM_LOAD_PROGRESS='1', NDS_ROM_STREAM_PATCHES='1')
        return subprocess.run([sys.executable, '-E', '-s', '-B',
            str(Path(__file__).with_name('stream.py')), str(self.fd), '1', str(os.getpid())],
            env=environment, pass_fds=(self.fd,), capture_output=True, timeout=10)

    def decode(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        data = result.stdout; at = 0; last_work = -1
        while True:
            size, error, op = struct.unpack_from('<Qii', data, at); at += 16
            self.assertEqual(error, 0)
            if op == 0: break
            self.assertIn(op, [7,13])
            if op == 13:
                self.assertGreaterEqual(size, last_work); last_work = size
        self.assertEqual(size, len(self.raw))
        image = data[at:at+size]; at += size
        self.assertEqual(struct.unpack_from('<Qii', data, at), (size,0,8))
        self.assertEqual(len(data), at+16)
        return image

    def test_real_worker_validated_completion_and_original_file(self):
        result = self.worker(self.environment())
        self.assertEqual(self.decode(result), self.expected())
        self.assertIn(b'GUEST_PATCH_RESULT', result.stderr)
        self.assertNotIn(b'FMV_AUTO_APPLIED', result.stderr)
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def preparation_progress(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        values = []
        at = 0
        while True:
            size, error, op = struct.unpack_from('<Qii', result.stdout, at)
            at += 16
            self.assertEqual(error, 0)
            if op == 0:
                break
            self.assertIn(op, [7, 13])
            if op == 13:
                values.append(size)
        self.assertEqual(values, sorted(values))
        return values

    def test_guest_hash_progress_has_no_halfway_jump(self):
        # A realistic multi-block source, with the same small guarded patch.
        # Only metadata may change: decoded output and source bytes still match.
        self.raw += b'\xff' * (8 * 1024**2 - len(self.raw))
        self.rom.write_bytes(self.raw)
        self.manifest['rom_sha256'] = hashlib.sha256(self.raw).hexdigest()
        result = self.worker(self.environment())
        self.assertEqual(self.decode(result), self.expected())
        values = self.preparation_progress(result)
        self.assertEqual((values[0], values[-1]), (0, 5000))
        self.assertGreater(len(values), 20)
        self.assertLessEqual(max(b-a for a, b in zip(values, values[1:])), 200)
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_skipped_preparation_does_not_reserve_half_the_bar(self):
        for fallback in ['0', '1']:
            env = self.environment()
            env.update(NDS_GUEST_PATCH_SHA256='0'*64, NDS_GUEST_PATCH_FALLBACK_FMV=fallback)
            result = self.worker(env)
            self.assertEqual(self.decode(result), self.raw)
            self.assertEqual(self.preparation_progress(result), [0])

    def test_real_worker_wrong_pin_and_no_selection_preserve_original(self):
        env = self.environment(); env['NDS_GUEST_PATCH_SHA256'] = '0'*64
        self.assertEqual(self.decode(self.worker(env)), self.raw)
        self.assertEqual(self.decode(self.worker({})), self.raw)

    def test_cumulative_worker_keeps_admitted_patch_exclusive(self):
        env = self.environment()
        env['NDS_GUEST_PATCH_FALLBACK_FMV'] = '1'
        result = self.worker(env)
        self.assertEqual(self.decode(result), self.expected())
        self.assertNotIn(b'FMV_AUTO_', result.stderr)

    def test_opt_in_skip_retains_legacy_and_streaming_movie_paths(self):
        import stream
        # Exercise both existing dispatch branches. Their actual assembly and
        # framed-transfer contracts are covered by the prepare/cache tests.
        env = self.environment()
        env.update(NDS_GUEST_PATCH_SHA256='0'*64, NDS_GUEST_PATCH_FALLBACK_FMV='1')
        movie_image = VirtualRom(self.source, len(self.raw))
        movie_image.add(600, b'movie'); movie_image.finish()
        expected = bytearray(self.raw); expected[600:605] = b'movie'
        for framed in [False, True]:
            pieces = []
            environment = dict(env, NDS_ROM_STREAM_PATCHES='1' if framed else '0')
            def transfer(source, plan, send, **kwargs):
                self.assertEqual(plan, 'qualified-plan')
                send(b'existing-framed-path')
            with patch.dict(os.environ, environment, clear=True), \
                    patch.object(sys, 'argv', ['stream', str(self.fd), '1', str(os.getppid())]), \
                    patch.object(stream, 'send', lambda fd, data: pieces.append(bytes(data))), \
                    patch.object(stream, 'profile_for', return_value={'key':'qualified'}) as profile, \
                    patch.object(stream, 'assemble', return_value=movie_image) as assemble_movie, \
                    patch('stream_load.select_plan', return_value='qualified-plan') as plan, \
                    patch('prepared_cache.cached_transfer', side_effect=transfer) as cached:
                self.assertEqual(stream.main(), 0)
            if framed:
                self.assertEqual(b''.join(pieces), b'existing-framed-path')
                cached.assert_called_once(); plan.assert_called_once()
                assemble_movie.assert_not_called(); profile.assert_not_called()
            else:
                result = subprocess.CompletedProcess([], 0, b''.join(pieces), b'')
                self.assertEqual(self.decode(result), bytes(expected))
                profile.assert_called_once(); assemble_movie.assert_called_once()
                cached.assert_not_called(); plan.assert_not_called()
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_post_hash_guard_failure_keeps_fallback_progress_monotonic(self):
        manifest = copy.deepcopy(self.manifest)
        manifest['patches'][0]['expect'] = '00'*8
        env = self.environment(manifest)
        env['NDS_GUEST_PATCH_FALLBACK_FMV'] = '1'
        self.assertEqual(self.decode(self.worker(env)), self.raw)

    def test_cumulative_fallback_preserves_existing_nsmb_selector(self):
        import stream
        raw = bytearray(self.raw); raw[12:16] = b'A2DE'
        self.rom.write_bytes(raw)
        source = Source(self.fd)
        replacement = VirtualRom(source, len(raw)); replacement.add(600, b'nsmb!'); replacement.finish()
        expected = bytearray(raw); expected[600:605] = b'nsmb!'
        env = self.environment()
        env.update(NDS_GUEST_PATCH_FALLBACK_FMV='1', NDS_NSMB_PATCH='both')
        pieces = []
        with patch.dict(os.environ, env, clear=True), \
                patch.object(sys, 'argv', ['stream', str(self.fd), '1', str(os.getppid())]), \
                patch.object(stream, 'send', lambda fd, data: pieces.append(bytes(data))), \
                patch('nsmb_runtime.assemble', return_value=replacement) as nsmb, \
                patch.object(stream, 'profile_for') as movie:
            self.assertEqual(stream.main(), 0)
        nsmb.assert_called_once(); self.assertEqual(nsmb.call_args.args[1], 'both')
        movie.assert_not_called()
        self.assertEqual(self.decode(subprocess.CompletedProcess([], 0, b''.join(pieces), b'')), bytes(expected))
        self.assertEqual(self.rom.read_bytes(), bytes(raw))


class OverlayPatchTests(GuestPatchTests):
    def setUp(self):
        super().setUp()
        raw = bytearray(self.raw + bytes(1024))
        struct.pack_into('<II', raw, 0x48, 1024, 16)
        struct.pack_into('<II', raw, 0x50, 1056, 64)
        # Two distinct overlay IDs reuse the same RAM address. Selecting one
        # must never patch the other's file merely because its bytes match.
        for index, first in enumerate((1280, 1536)):
            struct.pack_into('<II', raw, 1024 + index*8, first, first+64)
            struct.pack_into('<8I', raw, 1056 + index*32,
                             index, 0x02100000, 64, 32, 0, 0, index, 0)
            raw[first:first+64] = bytes.fromhex('c046')*32
        self.raw = bytes(raw)
        self.rom.write_bytes(raw)
        self.source = Source(self.fd)
        self.manifest.update(header_sha1=hashlib.sha1(raw[:352]).hexdigest(),
                             rom_sha256=hashlib.sha256(raw).hexdigest())
        self.overlay_patch = dict(id='overlay-one', cpu='arm9', target='arm9.overlay',
            overlay=1, overlay_ram='0x02100000', overlay_file_id=1,
            overlay_sha256=hashlib.sha256(raw[1536:1600]).hexdigest(),
            addr='0x02100010', mode='thumb', expect=raw[1552:1560].hex(),
            replace='0120022103220423', enabled=False,
            data_guards=[dict(addr='0x02100030', expect=raw[1584:1592].hex())])
        self.manifest['patches'].append(self.overlay_patch)

    def test_overlay_only_and_mixed_selection_preserve_other_files_and_metadata(self):
        for selection in ['overlay-one', 'one,overlay-one']:
            with self.subTest(selection=selection):
                got, report = self.result(self.environment(selection=selection))
                expected = bytearray(self.expected() if 'one,' in selection else self.raw)
                expected[1552:1560] = bytes.fromhex(self.overlay_patch['replace'])
                self.assertEqual(got, expected)
                self.assertEqual(report['overlays'][0]['id'], 1)
                self.assertEqual(report['overlays'][0]['output_sha256'],
                                 hashlib.sha256(expected[1536:1600]).hexdigest())
                self.assertEqual(got[1280:1344], self.raw[1280:1344])
                self.assertEqual(got[:512], self.raw[:512])
                self.assertEqual(got[1024:1120], self.raw[1024:1120])
                self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_noop_overlay_is_full_image_identical_and_repeat_reads_are_stable(self):
        manifest = copy.deepcopy(self.manifest)
        manifest['patches'][1]['replace'] = self.overlay_patch['expect']
        image, report = assemble(self.source, manifest, ['overlay-one'])
        self.assertEqual(report['state'], 'applied_to_virtual_image')
        self.assertEqual(b''.join(image.blocks()), self.raw)
        image, _ = assemble(self.source, self.manifest, ['overlay-one'])
        first = b''.join(image.blocks(1536, 1600))
        self.assertEqual(b''.join(image.blocks(1536, 1600)), first)
        self.assertEqual(b''.join(image.blocks(1280, 1344)), self.raw[1280:1344])
        # Repeat source reads are not a substitute for a game's reload test.

    def test_overlay_identity_mode_span_and_guard_failures_are_atomic(self):
        cases = [('overlay', 0), ('overlay', 2), ('overlay', -1), ('overlay', True),
                 ('overlay_file_id', 0), ('overlay_ram', '0x02100004'),
                 ('overlay_sha256', '0'*64), ('cpu', 'arm7'),
                 ('addr', '0x02100011'), ('addr', '0x0210003c'),
                 ('addr', '0x02100040'), ('expect', '00'*8),
                 ('mode', 'unknown'), ('scratch_bytes', 8), ('hook', 'service')]
        for field, value in cases:
            with self.subTest(field=field, value=value):
                m = copy.deepcopy(self.manifest); m['patches'][1][field] = value
                got, report = self.result(self.environment(m, 'one,overlay-one'))
                self.assertEqual(got, self.raw)
                self.assertEqual(report['state'], 'skipped')
                self.assertEqual(report['applied'], [])
        m = copy.deepcopy(self.manifest)
        m['patches'][1]['data_guards'][0]['expect'] = '00'*8
        self.assertEqual(self.result(self.environment(m, 'overlay-one'))[0], self.raw)
        m = copy.deepcopy(self.manifest)
        m['patches'][1]['addr'] = '0x02100030'
        self.assertEqual(self.result(self.environment(m, 'overlay-one'))[0], self.raw)

    def test_overlay_metadata_and_compression_flags_reject(self):
        changes = [(1088, '<I', 9), (1088+8, '<I', 68),
                   (1088+24, '<I', 2), (1088+28, '<I', 0x01000040),
                   (1088+28, '<I', 0x02000000), (1036, '<I', 1535),
                   (1036, '<I', len(self.raw)+4), (0x54, '<I', 63),
                   (0x4c, '<I', 15)]
        original = self.raw
        for offset, fmt, value in changes:
            with self.subTest(offset=offset, value=value):
                raw = bytearray(original); struct.pack_into(fmt, raw, offset, value)
                self.rom.write_bytes(raw); self.source = Source(self.fd)
                m = copy.deepcopy(self.manifest)
                m.update(header_sha1=hashlib.sha1(raw[:352]).hexdigest(),
                         rom_sha256=hashlib.sha256(raw).hexdigest())
                got, report = self.result(self.environment(m, 'one,overlay-one'))
                self.assertEqual(got, raw)
                self.assertEqual(report['state'], 'skipped')

    def test_shared_reader_preserves_compressed_fmv_overlay_support(self):
        from ndspy import codeCompression
        decoded = bytes.fromhex('0000a0e1')*1024
        compressed = codeCompression.compress(decoded, isArm9=False)
        self.assertLess(len(compressed), len(decoded))
        raw = bytearray(self.raw)
        raw.extend(bytes(max(0, 1536+len(compressed)-len(raw))))
        raw[1536:1536+len(compressed)] = compressed
        struct.pack_into('<II', raw, 1032, 1536, 1536+len(compressed))
        struct.pack_into('<I', raw, 1088+8, len(decoded))
        struct.pack_into('<I', raw, 1088+28, 0x01000000 | len(compressed))
        self.rom.write_bytes(raw); self.source = Source(self.fd)
        loaded = read_overlay(self.source, raw[:512], 1, 0x02100000)
        self.assertEqual(loaded['stored'], compressed)
        self.assertEqual(loaded['decoded'], decoded)

    def test_uncompressed_overlay_footer_is_not_guessed_as_compression(self):
        raw = bytearray(self.raw)
        # A plausible BLZ footer with invalid padding is still ordinary data
        # when the overlay table says uncompressed.
        raw[1592:1600] = struct.pack('<II', 0x10000010, 32)
        self.rom.write_bytes(raw); self.source = Source(self.fd)
        loaded = read_overlay(self.source, raw[:512], 1, 0x02100000)
        self.assertEqual(loaded['decoded'], raw[1536:1600])

    def compressed_append_fixture(self):
        from ndspy import codeCompression
        decoded = bytes.fromhex('c046')*2048
        compressed = codeCompression.compress(decoded, isArm9=False)
        raw = bytearray(self.raw)
        raw[1536:1536+len(compressed)] = compressed
        struct.pack_into('<II', raw, 1032, 1536, 1536+len(compressed))
        struct.pack_into('<I', raw, 1088+8, len(decoded))
        struct.pack_into('<I', raw, 1088+28, 0x01000000 | len(compressed))
        # Preserve a genuinely compressed main image without reconstructing it.
        main = codeCompression.compress(bytes.fromhex('0000a0e1')*1024, isArm9=False)
        raw.extend(bytes(max(0, 2048+len(main)-len(raw))))
        raw[2048:2048+len(main)] = main
        struct.pack_into('<4I', raw, 0x20, 2048, 0x02000000, 0x02000000, len(main))
        self.raw = bytes(raw); self.rom.write_bytes(raw); self.source = Source(self.fd)
        self.manifest.update(delivery='append-decoded-overlays-v1',
            header_sha1=hashlib.sha1(raw[:352]).hexdigest(), rom_sha256=hashlib.sha256(raw).hexdigest(),
            arm9_sha256=hashlib.sha256(main).hexdigest(), arm9_crc32=f'{zlib.crc32(main):08x}')
        self.manifest['patches'][1].update(overlay_sha256=hashlib.sha256(decoded).hexdigest(),
            overlay_stored_sha256=hashlib.sha256(compressed).hexdigest())
        return decoded

    def test_repacked_overlay_preserves_cartridge_layout_and_checks_output_digest(self):
        from ndspy import codeCompression
        decoded = self.compressed_append_fixture()
        patch = self.manifest['patches'][1]
        patch['replace'] = patch['expect']
        expected = codeCompression.compress(decoded, isArm9=False)
        self.manifest.update(delivery='repack-compressed-overlays-v1',
                             repacked_overlay_sha256={'1': hashlib.sha256(expected).hexdigest()})
        image, report = assemble(self.source, self.manifest, ['overlay-one'])
        self.assertEqual(report['state'], 'applied_to_virtual_image')
        self.assertEqual(b''.join(image.blocks()), self.raw)
        self.manifest['repacked_overlay_sha256']['1'] = '0' * 64
        image, report = assemble(self.source, self.manifest, ['overlay-one'])
        self.assertEqual(report['state'], 'skipped')
        self.assertFalse(image.patches)

    def test_appended_compressed_overlay_changes_only_declared_metadata_and_body(self):
        from ndspy import _common
        decoded = self.compressed_append_fixture()
        image, report = assemble(self.source, self.manifest, ['overlay-one'])
        self.assertEqual(report['state'], 'applied_to_virtual_image')
        got = b''.join(image.blocks()); first, last = struct.unpack_from('<II', got, 1032)
        expected = bytearray(decoded); expected[16:24] = bytes.fromhex(self.overlay_patch['replace'])
        self.assertEqual(got[first:last], expected)
        self.assertEqual(b''.join(image.blocks(first,last)), expected)
        self.assertEqual(struct.unpack_from('<I',got,1088+28)[0], 0)
        self.assertEqual(struct.unpack_from('<I',got,0x80)[0], len(got))
        self.assertEqual(struct.unpack_from('<H',got,0x15e)[0], _common.crc16(got[:0x15e]))
        self.assertGreaterEqual(128*1024 << got[0x14], len(got))
        permitted = [(0x14,0x15),(0x80,0x84),(0x15e,0x160),(1032,1040),(1116,1120)]
        self.assertTrue(all(a==b or any(lo<=i<hi for lo,hi in permitted)
                            for i,(a,b) in enumerate(zip(self.raw,got))))
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_appended_identical_byte_control_preserves_decoded_code(self):
        decoded = self.compressed_append_fixture()
        self.manifest['patches'][1]['replace'] = self.overlay_patch['expect']
        got, report = self.result(self.environment(selection='overlay-one'))
        first,last = struct.unpack_from('<II',got,1032)
        self.assertEqual(got[first:last], decoded)
        self.assertNotEqual(got,self.raw)  # Load metadata/timing require qualification.
        self.assertEqual(report['overlays'][0]['original_sha256'],report['overlays'][0]['output_sha256'])

    def test_appended_overlay_guards_and_mixed_targets_fail_atomically(self):
        self.compressed_append_fixture()
        for field,value in [('overlay_stored_sha256','0'*64),('overlay_sha256','0'*64),
                            ('expect','00'*8),('addr','0x02100011'),('scratch_bytes',4),
                            ('overlay_file_id',0),('mode','other')]:
            m=copy.deepcopy(self.manifest);m['patches'][1][field]=value
            got,report=self.result(self.environment(m,'overlay-one'))
            self.assertEqual(got,self.raw);self.assertEqual(report['state'],'skipped')
        for selection in ['one,overlay-one','unknown']:
            self.assertEqual(self.result(self.environment(selection=selection))[0],self.raw)
        m=copy.deepcopy(self.manifest);del m['delivery']
        self.assertEqual(self.result(self.environment(m,'overlay-one'))[0],self.raw)
        m=copy.deepcopy(self.manifest);m['delivery']='unknown'
        self.assertEqual(self.result(self.environment(m,'overlay-one'))[0],self.raw)
        for addr in ['0x02100010','0x02100030']:
            m=copy.deepcopy(self.manifest);m['patches'].append(dict(m['patches'][1],id='two',addr=addr))
            self.assertEqual(self.result(self.environment(m,'overlay-one,two'))[0],self.raw)

    def test_appended_worker_transfers_expanded_image_and_finishes(self):
        self.compressed_append_fixture()
        expected,_ = self.result(self.environment(selection='overlay-one'))
        self.assertGreater(len(expected),len(self.raw))
        result = self.worker(self.environment(selection='overlay-one'))
        self.assertEqual(result.returncode,0,result.stderr)
        at=0
        while True:
            size,error,op=struct.unpack_from('<Qii',result.stdout,at);at+=16
            self.assertEqual(error,0)
            if op==0:break
            self.assertIn(op,[7,13])
        self.assertEqual(size,len(expected))
        self.assertEqual(result.stdout[at:at+size],expected);at+=size
        self.assertEqual(result.stdout[at:],struct.pack('<Qii',size,0,8))
        self.assertEqual(self.rom.read_bytes(),self.raw)

    def test_appended_metadata_alias_flags_and_cpu_collision_reject(self):
        self.compressed_append_fixture(); original=self.raw
        for at,value in [(1088+28,0x03000000),(1056+24,1),(0x48,2048)]:
            raw=bytearray(original);struct.pack_into('<I',raw,at,value)
            self.rom.write_bytes(raw);self.source=Source(self.fd)
            m=copy.deepcopy(self.manifest)
            m.update(header_sha1=hashlib.sha1(raw[:352]).hexdigest(),rom_sha256=hashlib.sha256(raw).hexdigest())
            got,report=self.result(self.environment(m,'overlay-one'))
            self.assertEqual(got,raw);self.assertEqual(report['state'],'skipped')

    def test_real_overlay_worker_uses_existing_stream_protocol(self):
        expected = bytearray(self.raw)
        expected[1552:1560] = bytes.fromhex(self.overlay_patch['replace'])
        result = self.worker(self.environment(selection='overlay-one'))
        self.assertEqual(self.decode(result), expected)
        self.assertEqual(self.rom.read_bytes(), self.raw)


class Arm7AutoloadPatchTests(GuestPatchTests):
    def setUp(self):
        super().setUp()
        # Separate implicit boot prefix, two copy payloads, then final table.
        # The first section is main RAM; only section two is a supported WRAM target.
        arm7 = bytearray(bytes.fromhex('0000a0e1')*70)
        struct.pack_into('<5I', arm7, 0x20,
                         0x02380100, 0x02380118, 0x02380080, 0x02380080, 0x02380080)
        struct.pack_into('<6I', arm7, 0x100,
                         0x027e0000, 32, 0, 0x037f8000, 96, 32)
        raw = bytearray(self.raw + arm7)
        struct.pack_into('<4I', raw, 0x30, 1024, 0x02380000, 0x02380000, len(arm7))
        self.raw = bytes(raw)
        self.rom.write_bytes(raw); self.source = Source(self.fd)
        self.repin(self.manifest, raw)
        self.manifest['arm7_code_settings_offset'] = '0x20'
        self.autoload_patch = dict(id='autoload-two', cpu='arm7', target='arm7.bin/autoload:2',
            section_base='0x037f8000', section_bss_bytes=32,
            section_sha256=hashlib.sha256(arm7[0xa0:0x100]).hexdigest(),
            addr='0x037f8010', mode='arm', expect=arm7[0xb0:0xb8].hex(),
            replace='0100a0e30200a0e3', enabled=False,
            data_guards=[dict(addr='0x037f8050', expect=arm7[0xf0:0xf8].hex())])
        self.manifest['patches'].append(self.autoload_patch)

    def repin(self, manifest, raw):
        first, _, _, size = struct.unpack_from('<4I', raw, 0x30)
        manifest.update(header_sha1=hashlib.sha1(raw[:352]).hexdigest(),
            rom_sha256=hashlib.sha256(raw).hexdigest(),
            arm7_sha256=hashlib.sha256(raw[first:first+size]).hexdigest(),
            arm7_crc32=f'{zlib.crc32(raw[first:first+size]):08x}')

    def test_autoload_only_and_mixed_selection_preserve_prefix_table_and_other_section(self):
        for selection in ['autoload-two', 'one,autoload-two']:
            with self.subTest(selection=selection):
                got, report = self.result(self.environment(selection=selection))
                expected = bytearray(self.expected() if selection.startswith('one,') else self.raw)
                expected[1200:1208] = bytes.fromhex(self.autoload_patch['replace'])
                self.assertEqual(got, expected)
                self.assertEqual(report['state'], 'applied_to_virtual_image')
                self.assertEqual(report['arm7_autoloads'][0]['index'], 2)
                self.assertEqual(report['arm7_autoloads'][0]['cartridge_offset'], 1184)
                self.assertEqual(report['arm7_autoloads'][0]['bss_bytes'], 32)
                self.assertEqual(got[1024:1184], self.raw[1024:1184])
                self.assertEqual(got[1280:], self.raw[1280:])
                self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_autoload_noop_control_and_repeated_reads(self):
        m = copy.deepcopy(self.manifest); m['patches'][1]['replace'] = self.autoload_patch['expect']
        image, report = assemble(self.source, m, ['autoload-two'])
        self.assertEqual(report['state'], 'applied_to_virtual_image')
        self.assertEqual(b''.join(image.blocks()), self.raw)
        image, report = assemble(self.source, self.manifest, ['autoload-two'])
        self.assertEqual(b''.join(image.blocks(1184, 1280)), b''.join(image.blocks(1184, 1280)))
        self.assertEqual(self.rom.read_bytes(), self.raw)

    def test_autoload_identity_and_boundaries_fail_atomically(self):
        cases = [('target', 'arm7.bin/autoload:0'), ('target', 'arm7.bin/autoload:1'),
                 ('target', 'arm7.bin/autoload:3'), ('target', 'arm7.bin/autoload:-1'),
                 ('target', 'arm7.bin/autoload:02'), ('target', 'arm7.bin/autoload:x'),
                 ('section_base', '0x03800000'), ('section_bss_bytes', 0),
                 ('section_bss_bytes', True), ('section_sha256', '0'*64),
                 ('addr', '0x037f8011'), ('addr', '0x037f805c'), ('addr', '0x037f8060'),
                 ('expect', '00'*8), ('cpu', 'arm9'), ('overlay', 1),
                 ('hook', 'new-service'), ('scratch_bytes', 8)]
        for field, value in cases:
            with self.subTest(field=field, value=value):
                m = copy.deepcopy(self.manifest); m['patches'][1][field] = value
                got, report = self.result(self.environment(m, 'one,autoload-two'))
                self.assertEqual(got, self.raw); self.assertEqual(report['applied'], [])
                self.assertEqual(report['state'], 'skipped')
        for field, value in [('arm7_sha256', '0'*64), ('arm7_crc32', '00000000'),
                             ('arm7_code_settings_offset', '0x24'),
                             ('arm7_code_settings_offset', '-4')]:
            m = copy.deepcopy(self.manifest); m[field] = value
            self.assertEqual(self.result(self.environment(m, 'autoload-two'))[0], self.raw)
        for field in ['arm7_sha256', 'arm7_crc32', 'arm7_code_settings_offset']:
            m = copy.deepcopy(self.manifest); del m[field]
            self.assertEqual(self.result(self.environment(m, 'autoload-two'))[0], self.raw)
        m = copy.deepcopy(self.manifest); m['patches'][1]['addr'] = '0x037f8050'
        self.assertEqual(self.result(self.environment(m, 'autoload-two'))[0], self.raw)

    def test_malformed_raw_table_is_not_authorized_by_rehashed_identity(self):
        # Each corruption is repinned, so the table/mapping checks must reject it.
        changes = [(0x20, 0x02380104), (0x24, 0x02380114), (0x28, 0x02380084),
                   (0x28, 0x02380030), (0x104, 0xfffffffc), (0x104, 28),
                   (0x10c, 0x037f8001), (0x10c, 0x036f8000),
                   (0x10c, 0x03810000), (0x110, 100), (0x110, 92),
                   (0x114, 0xfffffff0), (0x114, 31)]
        for at, value in changes:
            with self.subTest(at=at, value=hex(value)):
                raw = bytearray(self.raw); struct.pack_into('<I', raw, 1024+at, value)
                self.rom.write_bytes(raw); self.source = Source(self.fd)
                m = copy.deepcopy(self.manifest); self.repin(m, raw)
                got, report = self.result(self.environment(m, 'one,autoload-two'))
                self.assertEqual(got, raw); self.assertEqual(report['state'], 'skipped')
                self.assertEqual(report['applied'], [])

    def test_real_autoload_worker_uses_existing_protocol(self):
        expected = bytearray(self.raw); expected[1200:1208] = bytes.fromhex(self.autoload_patch['replace'])
        self.assertEqual(self.decode(self.worker(self.environment(selection='autoload-two'))), expected)
        self.assertEqual(self.rom.read_bytes(), self.raw)


class CatalogTests(GuestPatchTests):
    def catalog(self):
        other = copy.deepcopy(self.manifest)
        other.update(game_code='OTHR', header_sha1='0'*40)
        return dict(catalog_version=1, entries=[
            dict(manifest=other, patch_ids=['one']),
            dict(manifest=copy.deepcopy(self.manifest), patch_ids=['one'])])

    def test_catalog_routes_only_one_manifest_and_preserves_legacy_image(self):
        catalog = self.catalog()
        for entries in [catalog['entries'], list(reversed(catalog['entries']))]:
            catalog['entries'] = entries
            env = self.environment(catalog, '@catalog')
            image, report = self.result(env)
            self.assertEqual(image, self.expected())
            self.assertEqual(report['requested'], ['one'])
            self.assertEqual(report['selected_identity']['game_code'], 'TEST')
            self.assertEqual(report['manifest_sha256'], env['NDS_GUEST_PATCH_SHA256'])
            self.assertEqual(self.decode(self.worker(env)), self.expected())

    def test_catalog_requires_explicit_selection_and_pin(self):
        for manifest, selection in [(self.catalog(), 'one'), (self.manifest, '@catalog')]:
            got, report = self.result(self.environment(manifest, selection))
            self.assertEqual(got, self.raw); self.assertEqual(report['state'], 'skipped')
        env = self.environment(self.catalog(), '@catalog'); env['NDS_GUEST_PATCH_SHA256'] = '0'*64
        self.assertEqual(self.result(env)[0], self.raw)

    def test_same_header_reissues_select_by_full_rom_in_either_order(self):
        retail = self.catalog()['entries'][1]
        reissue = copy.deepcopy(retail)
        reissue['manifest']['rom_sha256'] = 'f'*64
        reissue['manifest']['patches'][0]['expect'] = '00'*8
        for entries in ([retail, reissue], [reissue, retail]):
            env = self.environment(dict(catalog_version=1, entries=entries), '@catalog')
            self.assertEqual(self.result(env)[0], self.expected())
            self.assertEqual(self.decode(self.worker(env)), self.expected())
        retail['manifest']['rom_sha256'] = 'e'*64
        got, report = self.result(self.environment(dict(catalog_version=1, entries=[retail, reissue]), '@catalog'))
        self.assertEqual(got, self.raw)
        self.assertEqual(report['state'], 'skipped')

    def test_catalog_accepts_64_unique_identities_but_rejects_65(self):
        entries = [self.catalog()['entries'][1]]
        for n in range(1, 65):
            entry = copy.deepcopy(entries[0])
            entry['manifest']['header_sha1'] = f'{n:040x}'
            entries.append(entry)
        self.assertEqual(self.result(self.environment(dict(catalog_version=1, entries=entries[:64]), '@catalog'))[0], self.expected())
        got, report = self.result(self.environment(dict(catalog_version=1, entries=entries), '@catalog'))
        self.assertEqual(got, self.raw)
        self.assertEqual(report['reason'], 'Invalid guest catalog entries')

    def test_unmatched_wrong_revision_and_changed_rom_fall_back(self):
        for field, value in [('game_code', 'NOPE'), ('revision', 1),
                             ('header_sha1', 'f'*40), ('rom_sha256', 'f'*64)]:
            catalog = self.catalog(); catalog['entries'][1]['manifest'][field] = value
            env = self.environment(catalog, '@catalog')
            got, report = self.result(env)
            self.assertEqual(got, self.raw); self.assertEqual(report['state'], 'skipped')
            self.assertEqual(report['applied'], [])
            self.assertEqual(self.decode(self.worker(env)), self.raw)

    def test_malformed_or_ambiguous_catalog_rejects_even_after_matching_entry(self):
        cases = []
        for key, value in [('catalog_version', 2), ('catalog_version', True),
                           ('entries', []), ('entries', 'bad'), ('extra', 1)]:
            c = self.catalog(); c[key] = value; cases.append(c)
        c = self.catalog(); c['entries'] *= 33; cases.append(c)
        c = self.catalog(); c['entries'].append(copy.deepcopy(c['entries'][1])); cases.append(c)
        c = self.catalog(); c['entries'].append(None); cases.append(c)
        for ids in [[], ['one', 'one'], ['unknown'], [' one'], [None], 'one']:
            c = self.catalog(); c['entries'][0]['patch_ids'] = ids; cases.append(c)
        for field, value in [('revision', True), ('header_sha1', 'bad'), ('rom_sha256', None),
                             ('patches', None), ('patches', [{'id':'one'}, {'id':'one'}])]:
            c = self.catalog(); c['entries'][0]['manifest'][field] = value; cases.append(c)
        for c in cases:
            with self.subTest(catalog=c):
                got, report = self.result(self.environment(c, '@catalog'))
                self.assertEqual(got, self.raw); self.assertEqual(report['state'], 'skipped')

    def test_selected_original_byte_failure_is_atomic(self):
        catalog = self.catalog()
        catalog['entries'][1]['manifest']['patches'][0]['expect'] = '00'*8
        env = self.environment(catalog, '@catalog')
        env['NDS_GUEST_PATCH_FALLBACK_FMV'] = '1'
        got, report = self.result(env)
        self.assertEqual(got, self.raw); self.assertEqual(report['applied'], [])
        self.assertEqual(self.decode(self.worker(env)), self.raw)

    def test_duplicate_json_keys_are_not_silently_overridden(self):
        env = self.environment(self.catalog(), '@catalog')
        raw = self.manifest_path.read_bytes().replace(b'"catalog_version": 1',
                                                    b'"catalog_version": 2, "catalog_version": 1')
        self.manifest_path.write_bytes(raw)
        env['NDS_GUEST_PATCH_SHA256'] = hashlib.sha256(raw).hexdigest()
        got, report = self.result(env)
        self.assertEqual(got, self.raw); self.assertEqual(report['reason'], 'Duplicate JSON key')

    def test_unknown_catalog_identity_retains_movie_fallback(self):
        catalog = self.catalog(); catalog['entries'] = catalog['entries'][:1]
        env = self.environment(catalog, '@catalog'); env['NDS_GUEST_PATCH_FALLBACK_FMV'] = '1'
        result = self.worker(env)
        self.assertEqual(self.decode(result), self.raw)
        self.assertIn(b'No matching guest catalog identity', result.stderr)
        self.assertIn(b'FMV_AUTO_FALLBACK', result.stderr)


if __name__ == '__main__': unittest.main()
