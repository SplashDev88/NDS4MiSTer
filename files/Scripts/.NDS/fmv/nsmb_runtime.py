# SPDX-License-Identifier: GPL-3.0-only
"""Experimental, revision-guarded NSMB fast paths.

ROMs and saves stay unchanged. A qualified virtual image may be cached locally.
The original local input packet, active connection and sequencer paths remain.
Bone-read reduction deliberately retains stale transforms for six body parts;
it is an optional compatibility tradeoff, not a proven equivalent shortcut.
"""
import hashlib
import os
import struct
import zlib
import json
from pathlib import Path
from ndspy import code, _common
from prepare import VirtualRom, digest, require
from hook_guard import select_profile, verify_target

SOURCE_SHA256 = '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354'
ARM9_SHA256 = '72a43c39fa4ab0e233519d5ecbcd90813117fdd2c330cbebd864331817ff695a'
LOOKUP_SHA256 = 'd77ee1ce2b479ab985749ed886b2165b0d59a62f4583617c0536b1e931700fcb'
# Generated from nsmb_runtime.S at the addresses in nsmb_runtime.ld.
LOOKUP = bytes.fromhex('58109fe50010d1e5000051e30d00000a080051e30b00000a090051e30900000a10402de90040a0e10008a0e12008a0e12cc09fe53cff2fe1000050e31080bd180400a0e11040bde818109fe50010d1e5010050e110009f050000a0131eff2fe1fc870802986e0402f0870802e0880802')
SKIP_CLIENTS = bytes.fromhex('40009fe50000d0e5000050e30b00001a34009fe50000d0e500005ae10700000a28009fe50a00d0e7000050e30300001a1c009fe50010a0e30a1180e714f09fe50a00a0e110f09fe5fc870802f0870802548a0802848a080264150102e0140102')

# Generated from nsmb_bones.S; runtime overlay checks remain in the ARM stub.
BONE_READS = bytes.fromhex('b0c09fe50c005ee11f00003aa8c09fe50c005ee11c00002aa0c09fe500309ce59cc09fe50c0053e11700001a94c09fe500309ce590c09fe50c0053e11200001a88c09fe500309ce584c09fe50c0053e10d00001a7cc09fe500309ce578c09fe50c0053e10800001a30c08fe20630a0e304302de504309ce403005ee104309de40400000a013053e2f8ffff1a580090e5400080e244f09fe50100a0e31eff2fe1e4c91202f8c912020cca120234ca120248ca12025cca1202c0c9120270ca12028cc9120230402de990c9120204d04de294c912020050a0e198c91202030c85e240970102')
MODES = {
    "lookup": {"packet_lookup"}, "skip": {"idle_clients"},
    "both": {"packet_lookup", "idle_clients"},
    "bones": {"bone_reads"}, "lookup+bones": {"packet_lookup", "bone_reads"},
    "skip+bones": {"idle_clients", "bone_reads"},
    "both+bones": {"packet_lookup", "idle_clients", "bone_reads"},
}


# Generated from nsmb_four.S for the US ARM9. The other editions move
# two call targets as well as the player overlay's literal addresses.
PLAYER_READS = bytes.fromhex(
    'b4c19fe50c005ee10b0051036800001af74f2de90240a0e1583090e5403083e2b610d3e1011083e0b000d1e1'
    '8c519fe5ff6005e290162ce004c09ce5bcc093e1ac0556e15900001a2554b0e1f7ffff1a60d04de20b30a0e3'
    '0fe0a0e1460000ea5c719fe55c819fe5008087e5045087e5145087e50d00a0e1ff8501eb000050e3fbffff1a'
    '3c609de52889a0e1260958e12b00001a3c008de2e58501eb000050e3fbffff1a0fe0a0e13b0000ea304044e2'
    '14519fe50d80a0e1ff0005e200a184e024908ae203b0a0e306e0a0e10300b8e88028a0e1c228a0e10031a0e1'
    'c338a0e181c8a0e1ccc8a0e10c10aae8a127a0e1201fa0e1022181e10e3da0e1432482e0042089e42ee3a0e1'
    '01b05be2eeffff1a365c01eb0010a0e124004ae20020a0e18eebffeb2554b0e1e2ffff1a0630a0e30fe0a0e1'
    '100000ea90009fe58c008de5090000ea0fe0a0e1130000ea0d00a0e10410a0e112edffeb245c01eb0010a0e1'
    '0400a0e10420a0e17cebffeb60d08de2f74fbde80100a0e31eff2fe10e90a0e11400a0e300308de50d10a0e1'
    '0120a0e3e2dfffeb1de0ffeb19ff2fe10100a0e3080087e50200a0e3000087e51eff2fe1f74fbde818c09fe5'
    '6bffffeac0c912020b0e0f06400400040000344e0c00306c70ca1202a00d0002'
)
# Retail profile SHA-256 -> overlay RAM, offset, original function digest,
# regional BL words, and digest of the final relocated reader.
PLAYER_LAYOUTS = {
    '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (  # A2DE
        0x0212b160, 0x182c,
        'bef286ceb953372389d262d0b1b45eaf76bcc063ff35c0b0fe423cb4aed4e8c4',
        {},
        '5fadbb5253b9b5fea9ea1f165840d64d957b410f670d1593b15932243f56703c'),
    'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (  # A2DP
        0x02139f20, 0x172c,
        '3068ef9b12946416a4494df89c2582862d3d962d4ec6aa20db9cc401e0f3f0a9',
        {120: 0xeb0145f9, 152: 0xeb0145df, 272: 0xeb011c30, 344: 0xeb011c1e},
        'bf9a3e909468fe134e26352fc3aec645b78f57ab50d958baf3f036938cc7b6fa'),
    '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (  # A2DJ
        0x02126780, 0x172c,
        '2f437bc0dc188db2c1c32e64367b9109cfea198b93ed2a4990c3f3f5be5dba6c',
        {120: 0xeb01838e, 152: 0xeb018374, 272: 0xeb0159c5, 344: 0xeb0159b3},
        'c49315407258b0199db1c2378c7673e1c837aec4ac07088b2d0cf0ccd06d6cec'),
    '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (  # A2DK
        0x02127ea0, 0x172c,
        '8da6bbdc842989f63d758566da341e0a472519f8ea819b0cba4b64c64cc35063',
        {120: 0xeb018b71, 152: 0xeb018b57, 272: 0xeb0161a8, 344: 0xeb016196},
        '3b1c5a4fd41a0cea7d5d5e10432acefba67ab680aefd0ed5d1540f79897f9071'),
}


def player_reader(source, header, profile, relocated):
    from prepare import read_overlay
    layout = PLAYER_LAYOUTS.get(profile['source_sha256'])
    if layout is None:
        return None
    ram, pos, expected, calls, result = layout
    try:
        player = read_overlay(source, header, 11, ram)['decoded']
    except ValueError:
        return None
    if digest(player[pos:pos+236]) != expected:
        return None
    reader = bytearray(relocated(PLAYER_READS))
    for at, word in calls.items():
        struct.pack_into('<I', reader, at, word)
    require(digest(reader) == result, 'NSMB player reader relocation differs')
    return reader


def matches_image(source, profile, progress):
    if source.size != profile['source_size']:
        return False
    if 'wii_u_vc_sha1' not in profile:
        identity = source.sha256(progress)
        return identity == profile['source_sha256'] or identity == profile.get('wii_u_vc_sha256')

    # For the European and Japanese Wii U releases the catalog gives SHA-1
    # and CRC32. Check both in the same read as the retail SHA-256. The ARM9
    # layout, SHA-256 and hook sites must still match the regional cartridge.
    vc_hash = hashlib.sha1()
    crc = 0

    def observe(offset, block):
        nonlocal crc
        vc_hash.update(block)
        crc = zlib.crc32(block, crc)

    identity = source.sha256(progress, on_block=observe)
    return identity == profile['source_sha256'] or (
        vc_hash.hexdigest() == profile['wii_u_vc_sha1'] and
        f'{crc:08x}' == profile['wii_u_vc_crc32'])


def _encode_rows(s, pos, stop, allow_partial, progress=None):
    # A backwards LZ reference can use 3..18 bytes at distances 3..4098.
    # Start with the shortest match so literals cost one search. Extend
    # the nearest match in place, searching earlier only if it stops.
    start = pos
    report = start + 2048
    encoded = bytearray()
    while pos < stop:
        index = len(encoded)
        encoded.append(0)
        mask = 0
        for bit in range(7, -1, -1):
            if pos == stop and allow_partial:
                break
            require(pos < stop, 'NSMB partial cell block')
            left = max(0, pos - 4098)
            maximum = min(18, len(s) - pos)
            found = s.rfind(s[pos:pos+3], left, pos) if maximum >= 3 else -1
            if found >= 0:
                best = 3
                while best < maximum:
                    if found + best == pos or s[found+best] != s[pos+best]:
                        # Any longer match must be earlier. Keep the
                        # original no-overlap rule and rightmost tie break.
                        earlier = s.rfind(s[pos:pos+best+1], left, found+best)
                        if earlier < 0:
                            break
                        found = earlier
                    best += 1
                mask |= 1 << bit
                token = ((best - 3) << 12) | (pos - found - 3)
                encoded.extend((token >> 8, token & 255))
                pos += best
            else:
                encoded.append(s[pos])
                pos += 1
        encoded[index] = mask
        if progress is not None and pos >= report and pos < stop:
            progress(pos - start, stop - start)
            report += 2048
    require(pos == stop, 'NSMB cell boundary differs')
    if progress is not None and stop > start:
        progress(stop - start, stop - start)
    return encoded


def repack_cell_rows(raw, stored, limits, progress=None):
    # Rebuild only the flags and tokens touching the changed branch.
    lo, hi, begin, end, delta = limits
    s = bytes(raw[max(0,lo-18):hi+4098][::-1])
    pos = min(len(raw) - hi, 4098)
    encoded = _encode_rows(s, pos, pos + hi - lo, lo == 0, progress)
    require(len(encoded) == end-begin+delta,
            'NSMB cell block differs')
    header = stored[-5] - delta
    require(8 <= header <= 255, 'NSMB cell padding differs')
    result = (stored[:begin] + bytes(reversed(encoded)) +
              stored[end:len(stored)-stored[-5]] + b'\xff'*(header-8) +
              stored[-8:-5] + bytes([header]) + stored[-4:])
    require(len(result) == len(stored), 'NSMB cell layout differs')
    return result

# A prepared NSMB cartridge is about 33 MiB. Use the existing bounded,
# checksummed store. Its key includes the open file's canonical path and
# identity, all paired loader code, and the selected speed settings.
_CACHE_LIMIT = 36 * 1024**2


def _read_prepared(source, entry, progress, work):
    from prepare import CHUNK
    from prepared_cache import stat_identity
    f, meta = entry
    before = os.fstat(f.fileno())
    require(source.size < meta['bytes'] <= _CACHE_LIMIT, 'invalid NSMB cache length')
    checksum = hashlib.sha256()
    offset = 0
    image = None
    # Verify the complete entry before announcing a size to the host.
    # Retaining these bounded chunks avoids a second read and permits
    # rebuilding a damaged entry on this same launch, still under reset.
    while f.tell() < meta['bytes']:
        header = f.read(12)
        require(len(header) == 12, 'short NSMB cache record')
        at, n = struct.unpack('<QI', header)
        require(at == offset and 0 < n <= CHUNK and n <= meta['bytes'] - f.tell(),
                'invalid NSMB cache span')
        data = f.read(n)
        require(len(data) == n, 'short NSMB cache block')
        checksum.update(header)
        checksum.update(data)
        if image is None:
            require(n == 512, 'invalid cached NSMB header')
            size, = struct.unpack_from('<I', data, 0x80)
            require(source.size < size <= _CACHE_LIMIT, 'invalid cached NSMB size')
            image = VirtualRom(source, size)
        image.add(at, data)
        offset += n
        progress(min(offset, source.size))
        if work is not None:
            work.update(0, 5800, offset, size)
    require(image is not None and offset == image.size and not f.read(1)
            and stat_identity(before) == stat_identity(os.fstat(f.fileno()))
            and checksum.hexdigest() == meta['sha256'], 'NSMB cache verification failed')
    return image.finish()


class _PreparedNSMB(VirtualRom):
    def __init__(self, image, root, key):
        super().__init__(image.source, image.size)
        self.patches = image.patches
        self.root, self.key = root, key

    def blocks(self, start=0, end=None):
        # Only the complete forward transfer may create an entry. The
        # original loader also probes the empty tail before that transfer.
        if start or end not in (None, self.size):
            yield from super().blocks(start, end)
            return
        from prepare import CHUNK
        from prepared_cache import Store, Writer, log
        store = writer = None
        try:
            try:
                store = Store(self.root, self.key)
                store.invalidate()
                writer = Writer(store, self.size + 4096, buffer_size=4 * CHUNK)
            except (OSError, ValueError) as error:
                log('NSMB cache disabled for this load: ' + str(error))
            at = 0
            for block in super().blocks():
                if writer:
                    writer.append(at, block)
                at += len(block)
                yield block
            if writer and at == self.size:
                self.source.unchanged()
                writer.commit()
        finally:
            if writer:
                writer.abort()
            if store:
                store.close()


def assemble_for_host(source, mode, work):
    # Keep the original byte-count messages separate from the work bar.
    # Older hosts negotiate no work records and see the same stream.
    def verified(n):
        work.emit(struct.pack('<Qii', n, 0, 7))
    return assemble(source, mode, verified, work=work)


def assemble(source, mode, progress=lambda n: None, *, work=None):
    if (os.environ.get('NDS_ROM_STREAM_PATCHES') != '1' or
            os.environ.get('NDS_ROM_CACHE_DIR') in ('', 'off') or
            source.size != 32 * 1024**2 or mode not in MODES):
        return _assemble(source, mode, progress, work)
    from prepared_cache import DEFAULT_ROOT, Store, cache_key, loader_identity, log
    root = os.environ.get('NDS_ROM_CACHE_DIR', str(DEFAULT_ROOT))
    store = None
    try:
        source.unchanged()
        # Also distinguish cartridge/header changes on network mounts with
        # coarse timestamps. A miss always runs the full retail/VC checks.
        identity = ['nsmb-v1', mode, digest(source.read(0, 512))]
        key = cache_key(source, identity, loader_identity())
        store = Store(root, key)
        entry = store.entry()
        if entry:
            with entry[0]:
                try:
                    image = _read_prepared(source, entry, progress, work)
                except (OSError, ValueError) as error:
                    log('NSMB invalid entry, rebuilding: ' + str(error))
                    if work is not None:
                        work.recovery()
                    store.invalidate()
                else:
                    try:
                        os.utime(store.path('.json'), None)
                    except OSError:
                        pass
                    log('NSMB hit verified, ' + mode)
                    return image
    except (OSError, ValueError, MemoryError) as error:
        log('NSMB cache unavailable: ' + str(error))
        return _assemble(source, mode, progress, work)
    finally:
        if store:
            store.close()
    image = _assemble(source, mode, progress, work)
    return _PreparedNSMB(image, root, key) if image.size + 4096 <= _CACHE_LIMIT else image


def _assemble(source, mode, progress=lambda n: None, work=None):
    require(mode in MODES, 'unknown NSMB experiment mode')
    header = bytearray(source.read(0, 512))
    offset, entry, address, length = struct.unpack_from('<4I', header, 0x20)
    raw = source.read(offset, length)
    registry = json.loads((Path(__file__).parent/'nsmb_hooks.json').read_text())
    profile = select_profile(registry, header, raw)
    require(profile is not None, 'no game-code/ARM9-CRC32 hook profile')
    require([offset, entry, address, length] == profile['arm9_layout'] and
            digest(raw) == profile['arm9_sha256'], 'unexpected NSMB ARM9 code/layout')
    # Measured preparation phases on MiSTer. The host owns the remaining
    # bar during transfer and only completes it once the game has started.
    def phase(first, last):
        if work is not None and work.enabled:
            return lambda done, total: work.update(first, last, done, total)
        return None

    if work is not None:
        work.update(0, 250)

    def verified(n):
        progress(n)
        if work is not None:
            work.update(250, 2350, n, source.size)

    require(matches_image(source, profile, verified), 'unqualified NSMB cartridge identity')
    arm = code.MainCodeFile(raw, address, progress=phase(2350, 3650))
    require(arm.codeSettingsOffs == profile['code_settings'] and
            len(arm.sections) == profile['section_count'], 'unexpected NSMB autoload table')
    section = arm.sections[0]
    require(section.ramAddress == address and section.implicit and
            len(section.data) == profile['main_bytes'], 'unexpected NSMB main section')
    relocations = {int(k, 16): int(v, 16) for k, v in profile['relocations'].items()}
    def relocated(blob):
        out = bytearray(blob)
        for at in range(0, len(blob), 4):
            value = struct.unpack_from('<I', blob, at)[0]
            if value in relocations:
                struct.pack_into('<I', out, at, relocations[value])
        return bytes(out)
    lookup, skip, bones = map(relocated, (LOOKUP, SKIP_CLIENTS, BONE_READS))
    sites = {h['flag']: h['address'] - address for h in profile['hooks']}
    data = bytearray(section.data)
    requested = MODES[mode]
    def main_memory(at, size):
        require(address <= at and at+size <= address+len(data),
                'hook is not in initial main RAM')
        return data[at-address:at-address+size]
    qualified = set()
    for hook in profile['hooks']:
        if hook['flag'] not in requested:
            continue
        ok, reason = verify_target(hook, main_memory)
        require(ok, hook['flag']+': '+reason)
        qualified.add(hook['flag'])
    require(qualified == requested, 'missing requested hook guard')
    lookup_at, idle_at, bone_at = (sites[k] for k in ('packet_lookup', 'idle_clients', 'bone_reads'))
    require(digest(data[lookup_at:lookup_at+0x90]) == profile['lookup_sha256'] and
            data[idle_at:idle_at+4] == bytes.fromhex('0a00a0e1') and
            data[0xc00:0xc00+len(skip)] == bytes(len(skip)), 'NSMB patch sites differ')
    if 'packet_lookup' in requested:
        data[lookup_at:lookup_at+len(lookup)] = lookup
        # Subscreen sprites. Pack clipped attributes in registers and
        # preserve the original layer heads and front/back allocation.
        sprite_writers = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0xc32c, '1dfa7eadf7857c6551f2d38d442c85d60aac8067acfeab630353f6bef72a46e6',
                'f04f2de92cd04de28c419fe58c519fe58c619fe58c719fe554c0dde58c5185e0080013e384819f057c819f1502508512'
                'ff3003e2c0a003e203b003e20aa2a0e10bae8ae100a08de558a0dde501001ae3013c831350a0dde530b003e20a3e83e1'
                '0b3b83e1b090d7e1000059e34400000a06a0d0e501005ae33900000a009090e503c909e22cc6a0e129cf8ce18ce084e0'
                '00c0dee589a3a0e1010013e3caab8100caab41100ca04a100c007ae12c0000ba010c5ae32a0000aad0b0d0e101c0dee5'
                '020013e30bb082000bb042100cb04b100c007be1220000bac0005be3200000aab0c09fe50c9009e000c09de50c9029e0'
                '8aaba0e1aa9389e1ffb00be20b9089e1b4a0d0e104b090e53fabcae30fba0be20ba08ae123a88ae0b0b0d5e1b0c0d8e1'
                '8ce186e00aa8a0e12aa8a0e10ba88ae100068ee8b0c0c5e1b4b0d5e101b08be2b4b0c5e1b0c0d8e1080013e301c08c02'
                '01c04c12b0c0c8e1b090d7e1019049e2b090c7e1b690d0e1020919e30200001a010c13e308008002b9ffff0a0100a0e3'
                '000000ea0000a0e30430a0e154c0dde52cd08de2f08fbde800f000f014630202a0770802e0830802ec760802e0760802'
                'f0760802'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0xc8e8, 'f687252aef37fd2397db78bbdaa8a415bee3914615d36b0ca4daa6c5c0841928',
                'f04f2de92cd04de28c419fe58c519fe58c619fe58c719fe554c0dde58c5185e0080013e384819f057c819f1502508512'
                'ff3003e2c0a003e203b003e20aa2a0e10bae8ae100a08de558a0dde501001ae3013c831350a0dde530b003e20a3e83e1'
                '0b3b83e1b090d7e1000059e34400000a06a0d0e501005ae33900000a009090e503c909e22cc6a0e129cf8ce18ce084e0'
                '00c0dee589a3a0e1010013e3caab8100caab41100ca04a100c007ae12c0000ba010c5ae32a0000aad0b0d0e101c0dee5'
                '020013e30bb082000bb042100cb04b100c007be1220000bac0005be3200000aab0c09fe50c9009e000c09de50c9029e0'
                '8aaba0e1aa9389e1ffb00be20b9089e1b4a0d0e104b090e53fabcae30fba0be20ba08ae123a88ae0b0b0d5e1b0c0d8e1'
                '8ce186e00aa8a0e12aa8a0e10ba88ae100068ee8b0c0c5e1b4b0d5e101b08be2b4b0c5e1b0c0d8e1080013e301c08c02'
                '01c04c12b0c0c8e1b090d7e1019049e2b090c7e1b690d0e1020919e30200001a010c13e308008002b9ffff0a0100a0e3'
                '000000ea0000a0e30430a0e154c0dde52cd08de2f08fbde800f000f094630202009e090240aa0902509d0902449d0902'
                '549d0902'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0xc228, '2abfc1b8b4c1dc8b152ec4b48aa2f1941b22c2b1fa0ea1e716737337dbc9421e',
                'f04f2de92cd04de28c419fe58c519fe58c619fe58c719fe554c0dde58c5185e0080013e384819f057c819f1502508512'
                'ff3003e2c0a003e203b003e20aa2a0e10bae8ae100a08de558a0dde501001ae3013c831350a0dde530b003e20a3e83e1'
                '0b3b83e1b090d7e1000059e34400000a06a0d0e501005ae33900000a009090e503c909e22cc6a0e129cf8ce18ce084e0'
                '00c0dee589a3a0e1010013e3caab8100caab41100ca04a100c007ae12c0000ba010c5ae32a0000aad0b0d0e101c0dee5'
                '020013e30bb082000bb042100cb04b100c007be1220000bac0005be3200000aab0c09fe50c9009e000c09de50c9029e0'
                '8aaba0e1aa9389e1ffb00be20b9089e1b4a0d0e104b090e53fabcae30fba0be20ba08ae123a88ae0b0b0d5e1b0c0d8e1'
                '8ce186e00aa8a0e12aa8a0e10ba88ae100068ee8b0c0c5e1b4b0d5e101b08be2b4b0c5e1b0c0d8e1080013e301c08c02'
                '01c04c12b0c0c8e1b090d7e1019049e2b090c7e1b690d0e1020919e30200001a010c13e308008002b9ffff0a0100a0e3'
                '000000ea0000a0e30430a0e154c0dde52cd08de2f08fbde800f000f0c45b0202c06d0802007a08022c6d0802206d0802'
                '306d0802'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0xc924, 'b72a773423d4b4cbac280b1d32cd3274354bffed66ad2cdaeb7afeb06533c30e',
                'f04f2de92cd04de28c419fe58c519fe58c619fe58c719fe554c0dde58c5185e0080013e384819f057c819f1502508512'
                'ff3003e2c0a003e203b003e20aa2a0e10bae8ae100a08de558a0dde501001ae3013c831350a0dde530b003e20a3e83e1'
                '0b3b83e1b090d7e1000059e34400000a06a0d0e501005ae33900000a009090e503c909e22cc6a0e129cf8ce18ce084e0'
                '00c0dee589a3a0e1010013e3caab8100caab41100ca04a100c007ae12c0000ba010c5ae32a0000aad0b0d0e101c0dee5'
                '020013e30bb082000bb042100cb04b100c007be1220000bac0005be3200000aab0c09fe50c9009e000c09de50c9029e0'
                '8aaba0e1aa9389e1ffb00be20b9089e1b4a0d0e104b090e53fabcae30fba0be20ba08ae123a88ae0b0b0d5e1b0c0d8e1'
                '8ce186e00aa8a0e12aa8a0e10ba88ae100068ee8b0c0c5e1b4b0d5e101b08be2b4b0c5e1b0c0d8e1080013e301c08c02'
                '01c04c12b0c0c8e1b090d7e1019049e2b090c7e1b690d0e1020919e30200001a010c13e308008002b9ffff0a0100a0e3'
                '000000ea0000a0e30430a0e154c0dde52cd08de2f08fbde800f000f024630202a0830802e08f0802f0820802e4820802'
                'f4820802'
            ),
        }
        sprite = sprite_writers.get(profile['source_sha256'])
        if sprite is not None:
            offset, original_writer, writer_hex = sprite
            writer = bytes.fromhex(writer_hex)
            require(address == 0x02000000 and 0x4000 <= offset <= len(data) - 0x2d4 and
                    len(writer) <= 0x2b0 and digest(data[offset:offset+0x2d4]) == original_writer,
                    'NSMB subscreen sprite routine differs')
            data[offset:offset+len(writer)] = writer
    if 'idle_clients' in requested:
        data[0xc00:0xc00+len(skip)] = skip
        branch = 0xea000000 | (((0xc00-idle_at-8)//4) & 0xffffff)
        struct.pack_into('<I', data, idle_at, branch)
    if 'bone_reads' in requested:
        require(data[0xd00:0xd00+len(bones)] == bytes(len(bones)),
                'bone-read scratch space differs')
        data[0xd00:0xd00+len(bones)] = bones
        branch = 0xea000000 | (((0xd00-bone_at-8)//4) & 0xffffff)
        struct.pack_into('<I', data, bone_at, branch)
        # The verified player routine can read four matrices in one request.
        # Keep ordinary clip reads if the overlay or the reply does not match.
        reader = player_reader(source, header, profile, relocated)
        if reader is not None:
            require(address == 0x02000000 and data[0xd68:0xd6c] == bytes.fromhex('30c08fe2')
                    and len(reader) <= 0x200 and not any(data[0xe00:0x1000]),
                    'NSMB player hook differs')
            data[0xe00:0xe00+len(reader)] = reader
            struct.pack_into('<I', data, 0xd68, 0xea000024)

        # Dry Bones uses the head matrix on release and reassembly.
        # Skip only attached walking/turning or the detached part of a
        # verified collapse (animation frames 8 through 49) and its hold.
        # Unknown callers, poses and states still run the original method.
        if 'packet_lookup' in requested and sprite is not None:
            from prepare import read_overlay
            walking = {
                '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                    0x196dc, 0x213bf00, '47a4ffea',
                    '40f578cc53e080bf33c30aad89d622651d57f2dc5eb973d643dbb03a5b240511',
                    'bc1b4f71c6a9c72fca694777b78157002eb5e23fde397c2e0837a6897b7e00e5',
                    'c0c09fe50c005ee1030051032b00001a1cc01ee5b0309fe503005ce104c01e05a8309f0503005c0167ce8402'
                    '0c0052012200001a9cc694e594309fe503005ce10830431203005c110400001ac1c6d4e500005ce31900001a'
                    '0100a0e31eff2fe1083043e203005ce10b00000a183043e203005ce11100001a06cc84e2b0cbdce102005ce3'
                    '0d00003a88c494e544309fe503005ce10900001a030000ea88c494e502c94ce22a0a5ce30400002ac1c6d4e5'
                    '01005ce30100001a0100a0e31eff2fe110402de910f09fe5a8c0130270402de98c75fbeb88fa1302ff1f0300'
                    'e0960102'
                ),
                'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                    0x19cb0, 0x214a420, 'd2a2ffea',
                    '31d09f7c4434e9252eaa2e909a2d79c122472c1587402074a51c9eefc90a9398',
                    '459fbc462b79f6e73df557379ef778e77f8ab98686d5b72e774cc751c71ac737',
                    'c4c09fe50c005ee1030051032c00001a20c01ee5b4309fe503005ce104c01e05ac309f0503005c01a8c09f05'
                    '0cc084000c0052012200001a0cc694e598309fe503005ce10830431203005c110400001a31c6d4e500005ce3'
                    '1900001a0100a0e31eff2fe1083043e203005ce10b00000a183043e203005ce11100001a06cc84e2b0c2dce1'
                    '02005ce30d00003a24c494e548309fe503005ce10900001a030000ea24c494e502c94ce22a0a5ce30400002a'
                    '31c6d4e501005ce30100001a0100a0e31eff2fe110402de914f09fe574a5140230402de9ce3dfbebec050000'
                    '88dc1402ff1f0300b49c0102'
                ),
                '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                    0x1952c, 0x2136c60, 'b3a4ffea',
                    '541784241f6e37ed6366bdde7ab8898603b1e5990bde1c9d8c3bdaaa7492609a',
                    '459fbc462b79f6e73df557379ef778e77f8ab98686d5b72e774cc751c71ac737',
                    'c4c09fe50c005ee1030051032c00001a20c01ee5b4309fe503005ce104c01e05ac309f0503005c01a8c09f05'
                    '0cc084000c0052012200001a0cc694e598309fe503005ce10830431203005c110400001a31c6d4e500005ce3'
                    '1900001a0100a0e31eff2fe1083043e203005ce10b00000a183043e203005ce11100001a06cc84e2b0c2dce1'
                    '02005ce30d00003a24c494e548309fe503005ce10900001a030000ea24c494e502c94ce22a0a5ce30400002a'
                    '31c6d4e501005ce30100001a0100a0e31eff2fe110402de914f09fe5b46d130230402de9dd89fbebec050000'
                    'c8a41302ff1f030030950102'
                ),
                '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                    0x19cf8, 0x2138380, 'c0a2ffea',
                    'a715973bb0ffe8069e6945ebed2b16593da2b10cb4f35ad7bd55c56cf0154df1',
                    '459fbc462b79f6e73df557379ef778e77f8ab98686d5b72e774cc751c71ac737',
                    'c4c09fe50c005ee1030051032c00001a20c01ee5b4309fe503005ce104c01e05ac309f0503005c01a8c09f05'
                    '0cc084000c0052012200001a0cc694e598309fe503005ce10830431203005c110400001a31c6d4e500005ce3'
                    '1900001a0100a0e31eff2fe1083043e203005ce10b00000a183043e203005ce11100001a06cc84e2b0c2dce1'
                    '02005ce30d00003a24c494e548309fe503005ce10900001a030000ea24c494e502c94ce22a0a5ce30400002a'
                    '31c6d4e501005ce30100001a0100a0e31eff2fe110402de914f09fe5d484130230402de90886fbebec050000'
                    'c8bb1302ff1f0300fc9c0102'
                ),

            }
            layout = walking.get(profile['source_sha256'])
            if layout is not None:
                pos, ram, jump, overlay_sha, method_sha, program = layout
                dry = read_overlay(source, header, 24, ram)['decoded']
                guard = bytes.fromhex(program)
                # Use the free page before the geometry DMA helper. The
                # expanded check would overlap the tile copy in the writer.
                dry_at = 0x2800
                require(address == 0x02000000 and digest(dry) == overlay_sha and
                        0x4000 <= pos <= len(data) - 0x50 and
                        digest(data[pos:pos+0x50]) == method_sha and
                        len(guard) <= 0x100 and not any(data[dry_at:dry_at+0x100]),
                        'NSMB Dry Bones layout differs')
                data[dry_at:dry_at+len(guard)] = guard
                data[pos:pos+4] = bytes.fromhex(jump)
    # For this material callback, send a request for the live vector matrix
    # as the texture multiply argument. The paired renderer resolves it in order.
    materials = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0x20589f8, 0x2059df0, '98a0feeb',
            'b643c67d6250addec8830a5af532ac216ae9cb1b14a596a185b4ca8357091130',
            'f5fd26947ca914dbb0d0b9fd54ddec4ef6d24a04cad1041c7f0a0fee71cba184',
            '10402de90140a0e10010a0e35f6401eb14009fe50910a0e3040084e4010080e2011051e2fbffff1a1080bde80056334e'),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0x20489e0, 0x2049dd8, '9ee0feeb',
            '2d5d87b6cd64c2cd12d52fa64d29f8ad28bedbcc184b2cfd60b9702a8a4c1d06',
            '2d949e632a8adab3ca6d337dbf1b4216ee2b9f6961486e90c6b1f9d8701701c2',
            '10402de90140a0e10010a0e3592401eb14009fe50910a0e3040084e4010080e2011051e2fbffff1a1080bde80056334e'),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0x2058034, 0x205942c, '09a3feeb',
            '51ad85a9c43853bce6d2ea7b5c6a127cb8a65c0581d0f77a72d2ecf9b60681db',
            '6a9f044d6359f6ec2ab76d4608a5cffba9b3fe0ee96e1601f0bb7b075e26197a',
            '10402de90140a0e10010a0e3ee6101eb14009fe50910a0e3040084e4010080e2011051e2fbffff1a1080bde80056334e'),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0x2059fc0, 0x205b3b8, '269bfeeb',
            '952eeb54591cf400820673733227923cd38cd8cd013c144151a7f061065cee53',
            '8de90ec67a3277464923fc6ed59bd5991a249b00dfcf1aaea462c54f19d95198',
            '10402de90140a0e10010a0e3d16901eb14009fe50910a0e3040084e4010080e2011051e2fbffff1a1080bde80056334e'),
    }.get(profile['source_sha256'])
    if 'packet_lookup' in requested and materials is not None:
        address_bl, target, patch, expected, callee, stub = materials
        text = arm.sections[3]
        pos = address_bl - text.ramAddress
        helper = target - text.ramAddress
        require(address == 0x02000000 and text.ramAddress == address + len(data) and
                32 <= pos <= len(text.data)-200 and 0 <= helper <= len(text.data)-160 and
                digest(text.data[pos-32:pos+200]) == expected and
                digest(text.data[helper:helper+160]) == callee and
                len(stub) == 96 and not any(data[0xc60:0xc90]), 'NSMB texture callback differs')
        text.data[pos:pos+4] = bytes.fromhex(patch)
        data[0xc60:0xc90] = bytes.fromhex(stub)
    # Adjacent background lines with stable X and Y values share
    # their calculations. Each boundary still runs the normal logic.
    # The tall Pokey's segments face the camera. For this one active
    # caller with an unrotated camera, the ARM9 already has the exact
    # rotation, scale and translation sent to the geometry engine.
    # Keep the original billboard and draw commands, including the
    # scale extraction. Other callers retain hardware matrix readback.
    pokey_rows = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
            0x20596dc, '07a5feea', '0af45e94e75515c6107f7bd8c51a55c46aaa60661f5a6fd081d7901478cabd6b',
            'ff532de90cc19fe50c004de008119fe5010050e13c00008ad4029de5fc109fe5010050e13800001a02144ae2'
            '010551e33500002a03001ae33300001a00109ae5dc209fe5020051e100209005d4309f05030052012c00001a'
            'c8c08ce2fc009ce5080050e32800001a4c008ce2fe03b0e8010a51e3010a5503010a59032200001a032082e1'
            '064084e1087087e1042082e1072092e11c00001abc108ce2ec208ce238308de20340a0e3045092e4c001b1e8'
            '9695cee02966a0e10e6a86e19795cee02976a0e10e7a87e19895cee02986a0e10e8a88e10090a0e3c003a3e8'
            '014054e2f0ffff1a700090e8800391e8074084e0085085e0096086e0017aa0e3f00083e8ff53bde808a08de2'
            'cd5a01eaff53bde808a08de2b15a01ea00007e02283d00007cc6130204ec1302f90fdae5'
        ),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
            0x20496c4, '0de5feea', '4fe863923526ffff3575f0a644ab49952e3ed6778e7e48b16d329d8b95a9f83c',
            'ff532de90cc19fe50c004de008119fe5010050e13c00008ad4029de5fc109fe5010050e13800001a02144ae2'
            '010551e33500002a03001ae33300001a00109ae5dc209fe5020051e100209005d4309f05030052012c00001a'
            'c8c08ce2fc009ce5080050e32800001a4c008ce2fe03b0e8010a51e3010a5503010a59032200001a032082e1'
            '064084e1087087e1042082e1072092e11c00001abc108ce2ec208ce238308de20340a0e3045092e4c001b1e8'
            '9695cee02966a0e10e6a86e19795cee02976a0e10e7a87e19895cee02986a0e10e8a88e10090a0e3c003a3e8'
            '014054e2f0ffff1a700090e8800391e8074084e0085085e0096086e0017aa0e3f00083e8ff53bde808a08de2'
            'c71a01eaff53bde808a08de2ab1a01ea00007e02283d0000c4aa1402e4cd14024d0fdae5'
        ),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
            0x2058d18, '78a7feea', '9d2b4c16898598cbf3dfa4039e387593359f1768a74e1685b540c412a4afc25e',
            'ff532de90cc19fe50c004de008119fe5010050e13c00008ad4029de5fc109fe5010050e13800001a02144ae2'
            '010551e33500002a03001ae33300001a00109ae5dc209fe5020051e100209005d4309f05030052012c00001a'
            'c8c08ce2fc009ce5080050e32800001a4c008ce2fe03b0e8010a51e3010a5503010a59032200001a032082e1'
            '064084e1087087e1042082e1072092e11c00001abc108ce2ec208ce238308de20340a0e3045092e4c001b1e8'
            '9695cee02966a0e10e6a86e19795cee02976a0e10e7a87e19895cee02986a0e10e8a88e10090a0e3c003a3e8'
            '014054e2f0ffff1a700090e8800391e8074084e0085085e0096086e0017aa0e3f00083e8ff53bde808a08de2'
            '5c5801eaff53bde808a08de2405801ea00007e02283d000004731302049613024d0fdae5'
        ),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
            0x205aca4, '959ffeea', 'a7a3191d63680047f9c351b3070a4ddbe1cbfed4b277407c25acb903abfe7394',
            'ff532de90cc19fe50c004de008119fe5010050e13c00008ad4029de5fc109fe5010050e13800001a02144ae2'
            '010551e33500002a03001ae33300001a00109ae5dc209fe5020051e100209005d4309f05030052012c00001a'
            'c8c08ce2fc009ce5080050e32800001a4c008ce2fe03b0e8010a51e3010a5503010a59032200001a032082e1'
            '064084e1087087e1042082e1072092e11c00001abc108ce2ec208ce238308de20340a0e3045092e4c001b1e8'
            '9695cee02966a0e10e6a86e19795cee02976a0e10e7a87e19895cee02986a0e10e8a88e10090a0e3c003a3e8'
            '014054e2f0ffff1a700090e8800391e8074084e0085085e0096086e0017aa0e3f00083e8ff53bde808a08de2'
            '3f6001eaff53bde808a08de2236001ea00007e02283d0000248a130244ad13024d0fdae5'
        ),
    }
    pokey = pokey_rows.get(profile['source_sha256'])
    if 'packet_lookup' in requested and pokey is not None:
        site, patch, expected, code_hex = pokey
        text = arm.sections[3]
        off = site - text.ramAddress
        code_bytes = bytes.fromhex(code_hex)
        require(address == 0x2000000 and text.ramAddress == address + len(data) and
                24 <= off <= len(text.data) - 0x1ec and
                digest(text.data[off-24:off+0x1ec]) == expected and
                len(code_bytes) <= 0x300 and not any(data[0x2b00:0x2e00]),
                'NSMB Pokey billboard layout differs')
        text.data[off:off+4] = bytes.fromhex(patch)
        data[0x2b00:0x2b00+len(code_bytes)] = code_bytes
        # Keep the local matrix for the two World Map actor draw sites.
        # A single slot-zero store and its matching read must follow a
        # single unscaled transform. All other reads use the original GPU.
        map_draws = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                (0, 0x2019518, '1b2afcc8b042dfb485c0d86dc3a679a1816b9b34fdc93f4b310635c352335bec',
                 'f8a3ffea'
                ),
                (1, 0x1ff9cb0, 'fc2f4fafd331f76b1f7cd9b614350f696a249a43e721212ebbf227e8c24b59fd',
                 '402200eb'
                ),
                (3, 0x205bf30, '2402c76b64ab38faa7fa3600be17b6065371d936fe25839a1fcf14e95324623e',
                 '8a99feeb'
                ),
                (3, 0x2059e20, '004d493959d22d24db435a4270b71147d3d48d06b00d9da4f3f25c8377b895c8',
                 'fda1feea'
                ),
                (0, 0x2002500, '6fccf64883a8a1239c04e92532142750460e412d3e8d93bbe5f2d83b82f5e145',
                 'd4c08fe20030a0e300308ce5d4319fe503005ee110309e05d0219f050200530114308e020600000abc319fe503005ee1'
                 '0c309e05b8219f05020053010400001a10308ee204308ce508d08ce50130a0e300308ce5943090e5ef5b00ea0000a0e1'
                 '74c08fe200309ce5000053e30f00000a010053e30030940507300302010053030030a01300308c150800001af0032de9'
                 '0230a0e30c308ce40130a0e1f003b3e8f003ace8f00393e8f0038ce8f003bde85adaffea0000a0e11cc08fe200309ce5'
                 '020053e300309105000053030330a0030030a01300308ce550daffea0000000000000000000000000000000000000000'
                 '000000000000000000000000000000000000000000000000000000000000000000000000000000000000a0e148c04fe2'
                 '00009ce50010a0e300108ce5030050e300005503bc009f05000056014c009d05b4109f050100500150009d0500005003'
                 '5c009d0504109c050100500108009c0560108d02010050010d00001a8c109fe5702081e230308fe20f00a0e304c092e4'
                 '044093e404005ce10500001a010050e2f9ffff1ab4004fe20620a0e1afe5ffebe85d01ea000056e3dd5d01ea00100000'
                 '000000000000000000000000001000000000000000000000000000000010000000000000000000000000000000100000'
                 '0010000000100000b4770d02f87a0d02d807fdeb0807fdebe8b608029c97010214017e02'
                ),
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                (0, 0x2019aec, '1b2afcc8b042dfb485c0d86dc3a679a1816b9b34fdc93f4b310635c352335bec',
                 '83a2ffea'
                ),
                (1, 0x1ff9cb0, 'fc2f4fafd331f76b1f7cd9b614350f696a249a43e721212ebbf227e8c24b59fd',
                 '402200eb'
                ),
                (3, 0x204bf18, 'bd71a2f1c6f6ad2fb8b0a0d8309d99c47aa4a8ef94b94e348aad8d2dfcdd6d0b',
                 '90d9feeb'
                ),
                (3, 0x2049e08, '004d493959d22d24db435a4270b71147d3d48d06b00d9da4f3f25c8377b895c8',
                 '03e2feea'
                ),
                (0, 0x2002500, '6fccf64883a8a1239c04e92532142750460e412d3e8d93bbe5f2d83b82f5e145',
                 'd4c08fe20030a0e300308ce5d4319fe503005ee110309e05d0219f050200530114308e020600000abc319fe503005ee1'
                 '0c309e05b8219f05020053010400001a10308ee204308ce508d08ce50130a0e300308ce5943090e5645d00ea0000a0e1'
                 '74c08fe200309ce5000053e30f00000a010053e30030940507300302010053030030a01300308c150800001af0032de9'
                 '0230a0e30c308ce40130a0e1f003b3e8f003ace8f00393e8f0038ce8f003bde85adaffea0000a0e11cc08fe200309ce5'
                 '020053e300309105000053030330a0030030a01300308ce550daffea0000000000000000000000000000000000000000'
                 '000000000000000000000000000000000000000000000000000000000000000000000000000000000000a0e148c04fe2'
                 '00009ce50010a0e300108ce5030050e300005503bc009f05000056014c009d05b4109f050100500150009d0500005003'
                 '5c009d0504109c050100500108009c0560108d02010050010d00001a8c109fe5702081e230308fe20f00a0e304c092e4'
                 '044093e404005ce10500001a010050e2f9ffff1ab4004fe20620a0e1afe5ffebe21d01ea000056e3d71d01ea00100000'
                 '000000000000000000000000001000000000000000000000000000000010000000000000000000000000000000100000'
                 '001000000010000018970e02789a0e0274c1fceb9dc0fceb80df0902709d010214017e02'
                ),
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                (0, 0x2019368, '1b2afcc8b042dfb485c0d86dc3a679a1816b9b34fdc93f4b310635c352335bec',
                 '64a4ffea'
                ),
                (1, 0x1ff9cb0, 'fc2f4fafd331f76b1f7cd9b614350f696a249a43e721212ebbf227e8c24b59fd',
                 '402200eb'
                ),
                (3, 0x205b56c, 'ad5aff7b436f097c3bfc6732b3fd410da888782f7a9c288e18132637d26a8ce5',
                 'fb9bfeeb'
                ),
                (3, 0x205945c, '004d493959d22d24db435a4270b71147d3d48d06b00d9da4f3f25c8377b895c8',
                 '6ea4feea'
                ),
                (0, 0x2002500, '6fccf64883a8a1239c04e92532142750460e412d3e8d93bbe5f2d83b82f5e145',
                 'd4c08fe20030a0e300308ce5d4319fe503005ee110309e05d0219f050200530114308e020600000abc319fe503005ee1'
                 '0c309e05b8219f05020053010400001a10308ee204308ce508d08ce50130a0e300308ce5943090e5835b00ea0000a0e1'
                 '74c08fe200309ce5000053e30f00000a010053e30030940507300302010053030030a01300308c150800001af0032de9'
                 '0230a0e30c308ce40130a0e1f003b3e8f003ace8f00393e8f0038ce8f003bde85adaffea0000a0e11cc08fe200309ce5'
                 '020053e300309105000053030330a0030030a01300308ce550daffea0000000000000000000000000000000000000000'
                 '000000000000000000000000000000000000000000000000000000000000000000000000000000000000a0e148c04fe2'
                 '00009ce50010a0e300108ce5030050e300005503bc009f05000056014c009d05b4109f050100500150009d0500005003'
                 '5c009d0504109c050100500108009c0560108d02010050010d00001a8c109fe5702081e230308fe20f00a0e304c092e4'
                 '044093e404005ce10500001a010050e2f9ffff1ab4004fe20620a0e1afe5ffeb775b01ea000056e36c5b01ea00100000'
                 '000000000000000000000000001000000000000000000000000000000010000000000000000000000000000000100000'
                 '00100000001000006c5f0d02bc620d027e0dfdebab0cfdebfcac0802ec95010214017e02'
                ),
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                (0, 0x2019b34, '1b2afcc8b042dfb485c0d86dc3a679a1816b9b34fdc93f4b310635c352335bec',
                 '71a2ffea'
                ),
                (1, 0x1ff9cb0, 'fc2f4fafd331f76b1f7cd9b614350f696a249a43e721212ebbf227e8c24b59fd',
                 '402200eb'
                ),
                (3, 0x205d4f8, '254b34105e12e6a279a701ea48a333c9fe5a6ceb43f54b5eb093a2558bc27900',
                 '1894feeb'
                ),
                (3, 0x205b3e8, '004d493959d22d24db435a4270b71147d3d48d06b00d9da4f3f25c8377b895c8',
                 '8b9cfeea'
                ),
                (0, 0x2002500, '6fccf64883a8a1239c04e92532142750460e412d3e8d93bbe5f2d83b82f5e145',
                 'd4c08fe20030a0e300308ce5d4319fe503005ee110309e05d0219f050200530114308e020600000abc319fe503005ee1'
                 '0c309e05b8219f05020053010400001a10308ee204308ce508d08ce50130a0e300308ce5943090e5765d00ea0000a0e1'
                 '74c08fe200309ce5000053e30f00000a010053e30030940507300302010053030030a01300308c150800001af0032de9'
                 '0230a0e30c308ce40130a0e1f003b3e8f003ace8f00393e8f0038ce8f003bde85adaffea0000a0e11cc08fe200309ce5'
                 '020053e300309105000053030330a0030030a01300308ce550daffea0000000000000000000000000000000000000000'
                 '000000000000000000000000000000000000000000000000000000000000000000000000000000000000a0e148c04fe2'
                 '00009ce50010a0e300108ce5030050e300005503bc009f05000056014c009d05b4109f050100500150009d0500005003'
                 '5c009d0504109c050100500108009c0560108d02010050010d00001a8c109fe5702081e230308fe20f00a0e304c092e4'
                 '044093e404005ce10500001a010050e2f9ffff1ab4004fe20620a0e1afe5ffeb5a6301ea000056e34f6301ea00100000'
                 '000000000000000000000000001000000000000000000000000000000010000000000000000000000000000000100000'
                 '0010000000100000ec760d024c7a0d029109fdebba08fdebe0c20802b89d010214017e02'
                ),
            ),
        }
        for joint_section, pc, original, joint_hex in map_draws[profile['source_sha256']]:
            part = arm.sections[joint_section]
            joint_buffer = data if joint_section == 0 else part.data
            start = pc - part.ramAddress
            patch = bytes.fromhex(joint_hex)
            end = start + len(patch)
            require(0 <= start < end <= len(joint_buffer) and
                    digest(joint_buffer[start:end]) == original,
                    'NSMB map draw sequence differs')
            joint_buffer[start:end] = patch
        # The map animation updates the same 24 material IDs at
        # four call sites. Resolve their dictionary once per call,
        # preserving every attribute write in the original order.
        # Other callers and sizes continue through the SDK loop.
        id_sites = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                0x2059f10, '47a3feea', 'ae5c011a', 0x20d243c,
                '77133f431d5e12dd850002c0d3d4e0fecbe3a7a699d604dc8c5eae9976e1d260'),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                0x2049ef8, '4de3feea', 'a81c011a', 0x20e431c,
                '77133f431d5e12dd850002c0d3d4e0fecbe3a7a699d604dc8c5eae9976e1d260'),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                0x205954c, 'b8a5feea', '3d5a011a', 0x20d0b70,
                '77133f431d5e12dd850002c0d3d4e0fecbe3a7a699d604dc8c5eae9976e1d260'),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                0x205b4d8, 'd59dfeea', '2062011a', 0x20d22f0,
                '77133f431d5e12dd850002c0d3d4e0fecbe3a7a699d604dc8c5eae9976e1d260'),
        }
        site, jump_id, fallback, first_lr, prior = id_sites[profile['source_sha256']]
        text = arm.sections[3]
        ix = site - text.ramAddress
        scratch = 0x2c40
        ids = bytes.fromhex(
            '0150a0e15cc09fe50cc04ee000005ce324005c1340005c1368005c1318005003' + fallback +
            '082096e5022086e0ba30d2e104c082e203408ce0b430d4e0031094e6011082e00c6091e53f64c6e3056c86e10c6081e5010050e2f7ffff1a1800a0e30520a0e17080bde8'
        ) + struct.pack('<I', first_lr)
        require(0 <= ix <= len(text.data)-0x20c and
                digest(text.data[ix:ix+64]) == '416122fca00beaa127d7348086b332e77fbf13082babb93524ecebf8a82da730' and
                digest(text.data[ix+0x1c8:ix+0x20c]) == 'fdd093cd6370eae29569379d292821b1ed95dfb9834eb0593278206aec533442' and
                0x2b00 + len(code_bytes) <= scratch and len(ids) == 108 and
                digest(data[scratch:scratch+108]) == prior,
                'NSMB map material code differs')
        data[scratch:scratch+108] = ids
        text.data[ix+12:ix+16] = bytes.fromhex(jump_id)
        # Recognized scenery and landmarks, including the desert route.
        # The original draw runs whenever the camera, model or bounds differ.
        map_props = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                (0, 0x2019864, 'cb2450f37bd96fdbd6b5ca0da7f783e6a195e37f754014852618c0f6593e4d89',
                 '65a2ffea'
                ),
                (0, 0x2002200, 'cb92b2277c7e07535d3df05479d7f0fa8a2f5f920ba92ed4acbcbc58a7b14227',
                 '70402de908429fe5040051e17f00001a28429fe504005ee10500001a14409de51c529fe5050054e17800001a044014e5'
                 '090000eadc419fe504005ee1d8419f1504005e11d4419f1504005e11d0419f1504005e116d00001a04401ee5c4519fe5'
                 '050054e16900001abcc19fe500409ce5245091e5056094e0006066420e0856e36200003a224884e2360854e309578592'
                 '120755935d00008a2c4091e5064884e2030754e35900008a284091e5000054e35600001a000052e35400000a004092e5'
                 '045092e5086092e5010a54e3010a5503010a560300409105010a54034b00001a68401ce544519fe5050054e124401c05'
                 '010a540304401c0534519f050500540104409c052c519f050500540108409c0524519f05050054013c00001a584090e5'
                 '025444e23f0855e33800008a005094e5246094e52c4094e500c19fe50c005ee11b00001a24c091e522085ce30800000a'
                 '02085ce30d00001a2cc091e502087ce32a00001a0f002de9150e8fe20110a0e31b0000ea2cc091e52d0a7ce32300001a'
                 '0f002de9530f8fe20210a0e3140000ea0a085ce31d00001a2cc091e5220a7ce31a00001a0f002de9470f8fe20110a0e3'
                 '0b0000ea0f002de988008fe25cc09fe50c005ee158c09f150c005e1110c09105010a5c0320c09105010a5c030610a013'
                 '0a10a0030c10b0e8050052e10600530104005c010300000a011051e2f8ffff1a0f00bde8010000ea0f00bde87080bde8'
                 '145d00eae8b60802007e0d02907e0d02407f0d02d47f0d0233ff2fe138017e02ee240000730a0000f5a1ffffaf92eaff'
                 '10950102f4800d02980100000400010000ce0014ac0200001a000700c6c36cf35004000036001400dfcf00002c070000'
                 '570033006bcccc14680700005c00360018d75e0aac0700005c0034006bcccc14a404000032001400dfcfb8fff4070000'
                 '5c003200c3dfcd060c0800005c003200c3dfcd068808000066003700deccc306d00900006e0024002aeb22fe60090000'
                 '6e0024002aeb22fe281100000601650098df00f1301100000601650098df00f1'
                ),
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                (0, 0x2019e38, 'cb2450f37bd96fdbd6b5ca0da7f783e6a195e37f754014852618c0f6593e4d89',
                 'f0a0ffea'
                ),
                (0, 0x2002200, 'cb92b2277c7e07535d3df05479d7f0fa8a2f5f920ba92ed4acbcbc58a7b14227',
                 '70402de908429fe5040051e17f00001a28429fe504005ee10500001a14409de51c529fe5050054e17800001a044014e5'
                 '090000eadc419fe504005ee1d8419f1504005e11d4419f1504005e11d0419f1504005e116d00001a04401ee5c4519fe5'
                 '050054e16900001abcc19fe500409ce5245091e5056094e0006066420e0856e36200003a224884e2360854e309578592'
                 '120755935d00008a2c4091e5064884e2030754e35900008a284091e5000054e35600001a000052e35400000a004092e5'
                 '045092e5086092e5010a54e3010a5503010a560300409105010a54034b00001a68401ce544519fe5050054e124401c05'
                 '010a540304401c0534519f050500540104409c052c519f050500540108409c0524519f05050054013c00001a584090e5'
                 '025444e23f0855e33800008a005094e5246094e52c4094e500c19fe50c005ee11b00001a24c091e522085ce30800000a'
                 '02085ce30d00001a2cc091e502087ce32a00001a0f002de9150e8fe20110a0e31b0000ea2cc091e52d0a7ce32300001a'
                 '0f002de9530f8fe20210a0e3140000ea0a085ce31d00001a2cc091e5220a7ce31a00001a0f002de9470f8fe20110a0e3'
                 '0b0000ea0f002de988008fe25cc09fe50c005ee158c09f150c005e1110c09105010a5c0320c09105010a5c030610a013'
                 '0a10a0030c10b0e8050052e10600530104005c010300000a011051e2f8ffff1a0f00bde8010000ea0f00bde87080bde8'
                 '895e00ea80df0902849d0e02149e0e02c09e0e02589f0e0233ff2fe138017e02ee240000730a0000f5a1ffffaf92eaff'
                 'e49a010280a00e02980100000400010000ce0014ac0200001a000700c6c36cf35004000036001400dfcf00002c070000'
                 '570033006bcccc14680700005c00360018d75e0aac0700005c0034006bcccc14a404000032001400dfcfb8fff4070000'
                 '5c003200c3dfcd060c0800005c003200c3dfcd068808000066003700deccc306d00900006e0024002aeb22fe60090000'
                 '6e0024002aeb22fe281100000601650098df00f1301100000601650098df00f1'
                ),
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                (0, 0x20196b4, 'cb2450f37bd96fdbd6b5ca0da7f783e6a195e37f754014852618c0f6593e4d89',
                 'd1a2ffea'
                ),
                (0, 0x2002200, 'cb92b2277c7e07535d3df05479d7f0fa8a2f5f920ba92ed4acbcbc58a7b14227',
                 '70402de908429fe5040051e17f00001a28429fe504005ee10500001a14409de51c529fe5050054e17800001a044014e5'
                 '090000eadc419fe504005ee1d8419f1504005e11d4419f1504005e11d0419f1504005e116d00001a04401ee5c4519fe5'
                 '050054e16900001abcc19fe500409ce5245091e5056094e0006066420e0856e36200003a224884e2360854e309578592'
                 '120755935d00008a2c4091e5064884e2030754e35900008a284091e5000054e35600001a000052e35400000a004092e5'
                 '045092e5086092e5010a54e3010a5503010a560300409105010a54034b00001a68401ce544519fe5050054e124401c05'
                 '010a540304401c0534519f050500540104409c052c519f050500540108409c0524519f05050054013c00001a584090e5'
                 '025444e23f0855e33800008a005094e5246094e52c4094e500c19fe50c005ee11b00001a24c091e522085ce30800000a'
                 '02085ce30d00001a2cc091e502087ce32a00001a0f002de9150e8fe20110a0e31b0000ea2cc091e52d0a7ce32300001a'
                 '0f002de9530f8fe20210a0e3140000ea0a085ce31d00001a2cc091e5220a7ce31a00001a0f002de9470f8fe20110a0e3'
                 '0b0000ea0f002de988008fe25cc09fe50c005ee158c09f150c005e1110c09105010a5c0320c09105010a5c030610a013'
                 '0a10a0030c10b0e8050052e10600530104005c010300000a011051e2f8ffff1a0f00bde8010000ea0f00bde87080bde8'
                 'a85c00eafcac0802c8650d0258660d0204670d029c670d0233ff2fe138017e02ee240000730a0000f5a1ffffaf92eaff'
                 '60930102c4680d02980100000400010000ce0014ac0200001a000700c6c36cf35004000036001400dfcf00002c070000'
                 '570033006bcccc14680700005c00360018d75e0aac0700005c0034006bcccc14a404000032001400dfcfb8fff4070000'
                 '5c003200c3dfcd060c0800005c003200c3dfcd068808000066003700deccc306d00900006e0024002aeb22fe60090000'
                 '6e0024002aeb22fe281100000601650098df00f1301100000601650098df00f1'
                ),
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                (0, 0x2019e80, 'cb2450f37bd96fdbd6b5ca0da7f783e6a195e37f754014852618c0f6593e4d89',
                 'dea0ffea'
                ),
                (0, 0x2002200, 'cb92b2277c7e07535d3df05479d7f0fa8a2f5f920ba92ed4acbcbc58a7b14227',
                 '70402de908429fe5040051e17f00001a28429fe504005ee10500001a14409de51c529fe5050054e17800001a044014e5'
                 '090000eadc419fe504005ee1d8419f1504005e11d4419f1504005e11d0419f1504005e116d00001a04401ee5c4519fe5'
                 '050054e16900001abcc19fe500409ce5245091e5056094e0006066420e0856e36200003a224884e2360854e309578592'
                 '120755935d00008a2c4091e5064884e2030754e35900008a284091e5000054e35600001a000052e35400000a004092e5'
                 '045092e5086092e5010a54e3010a5503010a560300409105010a54034b00001a68401ce544519fe5050054e124401c05'
                 '010a540304401c0534519f050500540104409c052c519f050500540108409c0524519f05050054013c00001a584090e5'
                 '025444e23f0855e33800008a005094e5246094e52c4094e500c19fe50c005ee11b00001a24c091e522085ce30800000a'
                 '02085ce30d00001a2cc091e502087ce32a00001a0f002de9150e8fe20110a0e31b0000ea2cc091e52d0a7ce32300001a'
                 '0f002de9530f8fe20210a0e3140000ea0a085ce31d00001a2cc091e5220a7ce31a00001a0f002de9470f8fe20110a0e3'
                 '0b0000ea0f002de988008fe25cc09fe50c005ee158c09f150c005e1110c09105010a5c0320c09105010a5c030610a013'
                 '0a10a0030c10b0e8050052e10600530104005c010300000a011051e2f8ffff1a0f00bde8010000ea0f00bde87080bde8'
                 '9b5e00eae0c20802587d0d02e87d0d02947e0d022c7f0d0233ff2fe138017e02ee240000730a0000f5a1ffffaf92eaff'
                 '2c9b010254800d02980100000400010000ce0014ac0200001a000700c6c36cf35004000036001400dfcf00002c070000'
                 '570033006bcccc14680700005c00360018d75e0aac0700005c0034006bcccc14a404000032001400dfcfb8fff4070000'
                 '5c003200c3dfcd060c0800005c003200c3dfcd068808000066003700deccc306d00900006e0024002aeb22fe60090000'
                 '6e0024002aeb22fe281100000601650098df00f1301100000601650098df00f1'
                ),
            ),
        }
        for prop_section, pc, original, prop_hex in map_props[profile['source_sha256']]:
            part = arm.sections[prop_section]
            prop_buffer = data if prop_section == 0 else part.data
            start = pc - part.ramAddress
            patch = bytes.fromhex(prop_hex)
            end = start + len(patch)
            require(0 <= start < end <= len(prop_buffer) and
                    digest(prop_buffer[start:end]) == original,
                    'NSMB map draw sequence differs')
            prop_buffer[start:end] = patch
    # An unrotated platform has two horizontal endpoints. Use their
    # integer offsets when the original callback has no rider to move.
    # Other angles, contacts and callback types follow the retail path.
    platforms = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
            0x1ba18, 0x1bef8, 'f89bffea',
            '1c9b9a8ff1e8f0eb0a5e6dda37a61508bed417027fe38acf3b740ff3343387e5',
            'f0432de9bc44d0e1105090e5054094e12e00001a005090e5b4609fe50c5095e5060055e12900001aa8609fe5'
            '006096e5010256e32500001a045090e5246090e5287090e53c6080e5407080e588809fe5604095e5008098e5'
            '5c9090e5084004e0681090e5094084e0011084e0181080e5603090e5645095e5648090e56c9090e5035085e0'
            '085085e0094084e01c5080e5244080e5285080e5041041e000c0a0e3301080e534c080e554c0c0e5062044e0'
            '071045e0013aa0e320e09fe5481080e500005ce30100a0e10510a0e1f083bde8d16300ea9cbe010204030802'
            'a45a0802b8bb0102'
        ),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
            0x1bec8, 0x1c39c, 'cc9affea',
            '2bdefbfe2e79cf0ca846f179797684010e54d0109e8875865c7271eee59a7ec6',
            'f0432de9bc43d0e1105090e5054094e12e00001a005090e5b4609fe50c5095e5060055e12900001aa8609fe5'
            '006096e5010256e32500001a045090e51c6090e5207090e52c6080e5307080e588809fe55c4095e5008098e5'
            '489090e5084004e0541090e5094084e0011084e0141080e54c3090e5605095e5508090e5589090e5035085e0'
            '085085e0094084e0185080e51c4080e5205080e5041041e000c0a0e3241080e528c080e544c0c0e5062044e0'
            '071045e0013aa0e320e09fe5381080e500005ce30100a0e10510a0e1f083bde8fd6400ea40c30102c8f80602'
            'e480090268c00102'
        ),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
            0x1b744, 0x1bc18, 'ad9cffea',
            'cbe904174aa90de39d177c7fdf3ae4d59e640a2ae046b1e1bbb721298d832fb4',
            'f0432de9bc43d0e1105090e5054094e12e00001a005090e5b4609fe50c5095e5060055e12900001aa8609fe5'
            '006096e5010256e32500001a045090e51c6090e5207090e52c6080e5307080e588809fe55c4095e5008098e5'
            '489090e5084004e0541090e5094084e0011084e0141080e54c3090e5605095e5508090e5589090e5035085e0'
            '085085e0094084e0185080e51c4080e5205080e5041041e000c0a0e3241080e528c080e544c0c0e5062044e0'
            '071045e0013aa0e320e09fe5381080e500005ce30100a0e10510a0e1f083bde81c6300eabcbb010240f90702'
            'e4500802e4b80102'
        ),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
            0x1bf10, 0x1c3e4, 'ba9affea',
            '92ab82c62ac8ff0ce4be74c16b9e473f479cedf6b60810bb4d00ed04d689eb3b',
            'f0432de9bc43d0e1105090e5054094e12e00001a005090e5b4609fe50c5095e5060055e12900001aa8609fe5'
            '006096e5010256e32500001a045090e51c6090e5207090e52c6080e5307080e588809fe55c4095e5008098e5'
            '489090e5084004e0541090e5094084e0011084e0141080e54c3090e5605095e5508090e5589090e5035085e0'
            '085085e0094084e0185080e51c4080e5205080e5041041e000c0a0e3241080e528c080e544c0c0e5062044e0'
            '071045e0013aa0e320e09fe5381080e500005ce30100a0e10510a0e1f083bde80f6500ea88c30102100f0802'
            'a8660802b0c00102'
        ),
    }
    platform = platforms.get(profile['source_sha256'])
    if 'packet_lookup' in requested and platform is not None:
        start, end, branch_hex, expected, program_hex = platform
        program = bytes.fromhex(program_hex)
        require(address == 0x2000000 and 0x4000 <= start < end <= len(data) and
                digest(data[start:end]) == expected and 0 < len(program) <= 0x100 and
                not any(data[0x2a00:0x2b00]), 'NSMB platform layout differs')
        data[start:start+4] = bytes.fromhex(branch_hex)
        data[0x2a00:0x2a00+len(program)] = program
    # Only the geometry sender at this call site restores r4-r6 on
    # return. Group aligned source reads and preserve each individual
    # write to GXFIFO. Other transfers still use the SDK routine.
    fifo_layout = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
            0x2066ec4, '1f5bad32f0f7a0e8d42fb2a88c341d6bb872fba704869b9f7e39a49f2968d188', '339101ea'),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
            0x2056eac, '71603b14cd6679dfc93904f23d0467256b99b6f75c9c5e05a397db72b72b517c', '2d5101ea'),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
            0x2066500, '12bc612c7afb015e562bc197983bd66f05fd3edcb5ab038e5981680970ce541b', 'c28e01ea'),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
            0x20684f4, 'ef3beefec1e764e8b1dd76c102f82fe91f5af2beec92e9c2beea0041f4ea06ee', 'bf9601ea'),
    }.get(profile['source_sha256'])
    if 'packet_lookup' in requested and fifo_layout is not None:
        send_pc, expected, tail = fifo_layout
        itcm, text = arm.sections[1], arm.sections[3]
        offset = send_pc - text.ramAddress
        program = bytes.fromhex(
            '040052e30400b0080020810500c0a0011eff2f01030010e33400001a010c52e33200008a0c0052e33000003a'
            '02c080e0274640e20e4844e2025084e0055084e1010955e30400003a024440e2025084e0055084e1010555e3'
            '2400002a300052e31300003a7000b0e8004081e5005081e5006081e57000b0e8004081e5005081e5006081e5'
            '7000b0e8004081e5005081e5006081e57000b0e8004081e5005081e5006081e5302052e20900000a300052e3'
            'ebffff2a0c0052e30700003a7000b0e8004081e5005081e5006081e50c2052e2f7ffff1a0620a0e11eff2fe1'
            '042090e4002081e50c0050e1fbffff3a1eff2fe1'
            + tail)
        require(address == 0x2000000 and itcm.ramAddress == 0x1ff8000 and
                digest(itcm.data[0xfec:0x1010]) == expected and
                0 <= offset <= len(text.data)-24 and
                text.data[offset:offset+24] == bytes.fromhex('02c080e00c0050e10400b0b8002081b5fbffffba1eff2fe1') and
                not any(data[0x2900:0x2a00]) and len(program) <= 0x100,
                'NSMB geometry sender layout differs')
        itcm.data[0xffc:0x1000] = bytes.fromhex('3f2600eb')
        data[0x2900:0x2900+len(program)] = program
        # Inline the SDK transfer setup only in the geometry FIFO
        # callback. Retain the same data count, final callback, IRQ
        # protection, source, destination and control register order.
        transfer = bytes.fromhex(
            '30402de904d04de2a8009fe50c4090e5000054e32000000a085090e50420a0e1760f54e3764fa023041085e0'
            '042052e00c2080e5081080e50700001a040090e574109fe50020a0e3900000eb64009fe56c309fe5013183e3'
            '000000ea60309fe5040090e5800080e00001a0e1010380e248209fe5243183e100c00fe180108ce301f021e1'
            'b05080e5b42080e5b83080e50cf021e10206a0e303f7ffeb04d08de23040bde81eff2fe10000000000000000'
            '0000000000000000'
        )
        require(digest(itcm.data[0x24ac:0x25d8]) == '5d7b76de868657cf1b6905ce921d40976cfca8d37503fe9241613b145375a968' and
                digest(itcm.data[0x26c0:0x26d8]) == '46b5111b6fad094dfff177dca974d33b477cb72772ecfe95b74b1c7f656bc4fd' and
                len(transfer) == 0xb8, 'NSMB geometry transfer code differs')
        itcm.data[0x24fc:0x25b4] = transfer
    scroll_profiles = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
            0x20986e0, 0x20b1af0, 'c244fdea',
            'd33c47d78cbd50e4b314031c1777596b116ec829d77dba2e522c0deefc240c59',
            '2d59453c825d616921b56922326bff3b496a08d3a0bef02b54b1410890b049a9',
            '7f0c54e37f0c5e334600002ab820d7e1000052e30400000a022042e2030052e34000008a00005be33e00000a'
            'fc209fe5812082e0b020d2e1000052e33900000ab820d6e1000052e30400000a022042e2030052e33300008a'
            '00005ce33100000a20042de9013280e0063c83e2b020d7e1b254d3e1052082e0042052e02800009ab050d6e1'
            'b236d3e1053083e00e3053e02300009a030052e10320a08110509de5bf3065e2030052e10320a081000052e3'
            '1b00000a025085e010508de5024084e002e08ee068309fe5013283e00c3093e5b850d6e1000055e30600001a'
            '045096e593a5c5e0023b9ae20050a5e22336a0e1053a83e1040000ea025045e201a280e005518ae0985695e5'
            '053083e04332a0e1b050d9e1043088e4b250e9e1012052e2fbffff1a2004bde8012084e2f0ba02ea50ad0c02'
            '18af0c02'
        ),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
            0x20aaf80, 0x20c3974, '21fdfcea',
            'be33b9d6f378e6479fc735e7f8c69927876ca2d3e29b4267c0180899967090cb',
            'e6a366683b00142abfaed05df780f59e57020c0a9403d03de06d2a792db25047',
            '7f0c54e37f0c5e334600002ab820d7e1000052e30400000a022042e2030052e34000008a00005be33e00000a'
            'fc209fe5812082e0b020d2e1000052e33900000ab820d6e1000052e30400000a022042e2030052e33300008a'
            '00005ce33100000a20042de9013280e0063c83e2b020d7e1b254d3e1052082e0042052e02800009ab050d6e1'
            'b236d3e1053083e00e3053e02300009a030052e10320a08110509de5bf3065e2030052e10320a081000052e3'
            '1b00000a025085e010508de5024084e002e08ee068309fe5013283e00c3093e5b850d6e1000055e30600001a'
            '045096e593a5c5e0023b9ae20050a5e22336a0e1053a83e1040000ea025045e201a280e005518ae0985695e5'
            '053083e04332a0e1b050d9e1043088e4b250e9e1012052e2fbffff1a2004bde8012084e2910203eae0cd0d02'
            '94cf0d02'
        ),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
            0x2097ce0, 0x20b0620, 'f649fdea',
            'f1891340a666461a5ee73ac3eccfe95d9dc3e8b4f2fab6e6765bedec4d610628',
            '30b5bd2ae3374ca61c8f187ce7e673be2a7365bc5d1b3292226de715229c2981',
            '7f0c54e37f0c5e334600002ab820d7e1000052e30400000a022042e2030052e34000008a00005be33e00000a'
            'fc209fe5812082e0b020d2e1000052e33900000ab820d6e1000052e30400000a022042e2030052e33300008a'
            '00005ce33100000a20042de9013280e0063c83e2b020d7e1b254d3e1052082e0042052e02800009ab050d6e1'
            'b236d3e1053083e00e3053e02300009a030052e10320a08110509de5bf3065e2030052e10320a081000052e3'
            '1b00000a025085e010508de5024084e002e08ee068309fe5013283e00c3093e5b850d6e1000055e30600001a'
            '045096e593a5c5e0023b9ae20050a5e22336a0e1053a83e1040000ea025045e201a280e005518ae0985695e5'
            '053083e04332a0e1b050d9e1043088e4b250e9e1012052e2fbffff1a2004bde8012084e2bcb502ea34970c02'
            'f0980c02'
        ),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
            0x20992e0, 0x20b1cdc, '4744fdea',
            'bda19e872a5c4fba2b4f2e27c66c52e343b4004ae3427d4f212e3199040332be',
            '918b75706d755fc1c482e89d7f7e073cd86b9e51e252dba1edc1e4f761a4a92e',
            '7f0c54e37f0c5e334600002ab820d7e1000052e30400000a022042e2030052e34000008a00005be33e00000a'
            'fc209fe5812082e0b020d2e1000052e33900000ab820d6e1000052e30400000a022042e2030052e33300008a'
            '00005ce33100000a20042de9013280e0063c83e2b020d7e1b254d3e1052082e0042052e02800009ab050d6e1'
            'b236d3e1053083e00e3053e02300009a030052e10320a08110509de5bf3065e2030052e10320a081000052e3'
            '1b00000a025085e010508de5024084e002e08ee068309fe5013283e00c3093e5b850d6e1000055e30600001a'
            '045096e593a5c5e0023b9ae20050a5e22336a0e1053a83e1040000ea025045e201a280e005518ae0985695e5'
            '053083e04332a0e1b050d9e1043088e4b250e9e1012052e2fbffff1a2004bde8012084e26bbb02ea00ae0c02'
            'b4af0c02'
        ),
    }
    # Castle lava uses fixed-point samples and heights in multiples
    # of 4096. The strip keeps every FIFO write. The two wave loops
    # multiply signed halfwords, so their rounded products fit in 32 bits.
    lava_overlay = None
    water = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
            0x2152840, 109, (79920, 81404, 81560),
            '030c0a3f0bf1c85e481a0b942475b6d89049568b3ab8ea00ff93d23bbe1a7fb4',
            'c07307470ec2b9f117d243ab67243bf11cecaa7c853fde44a430cf4bf80d84e2',
            'd1c895f21ff7632295fecdfda2468c54aec9f26453d7ad51c83b801548873677',
            '94ccf95170c925bedaad9992cdef5fa7daabf0aeb7fee8c52fbd611ebb250bc1', (0, 81637, 0, 50379, -64)),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
            0x215fc20, 110, (75280, 76716, 76872),
            'e57c71a507f85e9dbbe0371dab830791f0a04aa0e0ae621046dbcfa1d84f1c14',
            '2420081a97cc60a24a60794acfdde50811552ac4ba55da4572887e6e1ccbed9a',
            '61fd55390f2ea67caed047fe903b97473f5d6c5a4932d231008c14d63ade2ee6',
            '1b1a3edbc3cdedd5f1a050ebf333a64a0c5c0a34d1bc0bfffdbbd1ac37d24f1f', (0, 76966, 0, 47612, -65)),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
            0x214c380, 109, (75308, 76744, 76900),
            'ade08b19061e8610e6135d069bec7c64bbe4086b5e69adeb90a196d17f096db3',
            '9209d87fe878909d87d3fd9f36ae32d5d2a9569c64cbb4f1f6f26cb3c7882449',
            'a483d1bab86e50b1383fd7f31ea5264529b08a55f0ba526bb8499a67489ce3f3',
            '72da117c7a23062222a9a7f4a1baa0bc5c288fd060e8ddb6ccf5f690cfaf9db2', (0, 76978, 0, 47641, -65)),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
            0x214daa0, 109, (75308, 76744, 76900),
            '7c7c087174898cdad51c6095914dfa90ae7c8066ce956ff8c085a015b8e34fa2',
            '1cf432db666791ae77fa6a7b5c189bf6efd0e2de0f6096198b900f339c74fbd3',
            '8e8ae8df5679180af52603126cc30aea03ee8ea40a174b88c15761773c5d66c5',
            '595d5865a4d5983307dc8ca36f8712b65e1bc83e78ccaa60e0cb95c318ac50c8', (0, 76994, 0, 47652, -65)),
    }.get(profile['source_sha256'])
    if 'packet_lookup' in requested and water is not None:
        from prepare import read_overlay
        base, file_id, positions, old_raw, new_raw, old_lz, new_lz, limits = water
        lava_overlay = read_overlay(source, header, 54, base, progress=phase(3750, 4050))
        raw, stored = lava_overlay['decoded'], lava_overlay['stored']
        require(lava_overlay['info'][6] == file_id and digest(raw) == old_raw and
                digest(stored) == old_lz, 'NSMB lava overlay differs')
        fragments = (
            (
                '047096e4027b87e22786a0e10886a0e11e7888e24776a0e1950709e000c082e508758ee1007081e52994'
                'a0e109088ce1000082e522838ee3008081e5040056e180e08ee220c08ce2ecffff3a0070a0e3160000ea'
                '000000000000000000000000000000000000000000000000000000000000000000000000000000000000'
                '000000000000000000000000000000000000000000000000000000000000000000000000000000000000'
                '0000000000000000'
            ),
            (
                '0778a0e1023ba0e3278aa0e10881a0e1f8909ee1f880d2e100c096e599382ae04a868ce0048086e4ba80'
                'd2e1050056e1087887e0f3ffff3a00c0a0e3040000ea0000000000000000000000000000000000000000'
            ),
            (
                '0ee8a0e12e6aa0e10661a0e1f66097e1fc50d2e1000094e5963528e0480680e0040084e4be00d2e10100'
                '54e100e88ee0f3ffff3a0e00a0e12ee8a0e1020000ea000000000000000000000000'
            ),
        )
        for pos, text in zip(positions, fragments):
            patch = bytes.fromhex(text)
            require(0 <= pos <= len(raw)-len(patch), 'NSMB lava code position differs')
            raw[pos:pos+len(patch)] = patch
        require(digest(raw) == new_raw, 'NSMB lava routine differs')
        lava_data = repack_cell_rows(raw, stored, limits, phase(4050, 4750))
        require(digest(lava_data) == new_lz, 'NSMB lava encoding differs')
    stage_overlay = None
    cell_overlay = None
    scroll = scroll_profiles.get(profile['source_sha256'])
    if 'packet_lookup' in requested and scroll is not None:
        from prepare import read_overlay
        base, site, instruction, original, changed, program = scroll
        stage_overlay = read_overlay(source, header, 0, base, progress=phase(4750, 5200))
        stage_bytes = stage_overlay['decoded']
        at = site - base
        require(stage_overlay['info'][6] == 0 and digest(stage_bytes) == original and
                0 <= at <= len(stage_bytes)-4 and stage_bytes[at:at+4] == bytes.fromhex('012084e2'),
                'NSMB scroll routine differs')
        stage_bytes[at:at+4] = bytes.fromhex(instruction)
        require(digest(stage_bytes) == changed, 'NSMB scroll update differs')
        helper = bytes.fromhex(program)
        require(address == 0x2000000 and len(helper) <= 0x200 and
                data[0x2e00:0x2e00+len(helper)] == bytes(len(helper)),
                'NSMB scroll helper location differs')
        scroll_size = len(helper)
        data[0x2e00:0x2e00+scroll_size] = helper
        # The side contact check rejects objects beyond one tile, then
        # checks the original flags and layer. All bounds checks, contact
        # effects and callbacks stay in the original handler.
        side_checks = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0x20abe2c, 0x364,
                'd37dcbdd289ba833ff14579fca8fa4a5727137c530229aef51a850f2afcd842a',
                '68009de578109de50c209de5010080e0020040e0000059e328109505341095150110400000104110010851e3c900008a'
                '6a00d5e5860010e3c600001a6b00d5e5010010e31c009d1500005013c100001a6930d5e5b710dae5030051e1ff005113'
                'ff005313bb00001a602095e574139fe5001091e5000051e307071213b500001a04109ae5000095e5000051e1b100000a'
                '68309de578009de5000083e058008de56c109de570609de57c009de5001081e0000086e060008de55c108de5'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0x20bde14, 0x354,
                '8a8ee954ddbf9436df7372cef91e0a4409c16e0b86882e70e20f73bcdf14c9c2',
                '60009de56c109de50c209de5010080e0020040e0000059e3241095052c1095150110400000104110010851e3c500008a'
                '5600d5e5860010e3c200001a5700d5e5010010e31c009d1500005013bd00001a5530d5e5ab10dae5030051e1ff005113'
                'ff005313b700001a4c2095e550139fe5001091e5000051e307071213b100001a04109ae5000095e5000051e1ad00000a'
                '60309de56c009de5000083e054008de564109de568609de570009de5001081e0000086e05c008de558108de5'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0x20aaa9c, 0x354,
                '9f39fdee35f2dd504617e3da6dc5d6d4a1a5daf7ba7fb5f72b4f19782c747fa9',
                '60009de56c109de50c209de5010080e0020040e0000059e3241095052c1095150110400000104110010851e3c500008a'
                '5600d5e5860010e3c200001a5700d5e5010010e31c009d1500005013bd00001a5530d5e5ab10dae5030051e1ff005113'
                'ff005313b700001a4c2095e550139fe5001091e5000051e307071213b100001a04109ae5000095e5000051e1ad00000a'
                '60309de56c009de5000083e054008de564109de568609de570009de5001081e0000086e05c008de558108de5'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0x20ac128, 0x354,
                '3475f71ee1ba3377e26dd160532cab1382551db631d02778d02997b672383926',
                '60009de56c109de50c209de5010080e0020040e0000059e3241095052c1095150110400000104110010851e3c500008a'
                '5600d5e5860010e3c200001a5700d5e5010010e31c009d1500005013bd00001a5530d5e5ab10dae5030051e1ff005113'
                'ff005313b700001a4c2095e550139fe5001091e5000051e307071213b100001a04109ae5000095e5000051e1ad00000a'
                '60309de56c009de5000083e054008de564109de568609de570009de5001081e0000086e05c008de558108de5'
            ),
        }
        route = side_checks.get(profile['source_sha256'])
        if route is not None:
            side_pc, side_size, expected_side, contact_code = route
            pos = side_pc - stage_overlay['info'][1]
            code_bytes = bytes.fromhex(contact_code)
            require(len(code_bytes) == 188 and 0 <= pos <= len(stage_bytes) - side_size and
                    digest(stage_bytes[pos:pos+side_size]) == expected_side,
                    'NSMB side collision code differs')
            stage_bytes[pos:pos+len(code_bytes)] = code_bytes
        # A rising sensor cannot hit a collider outside its vertical span.
        # Keep the original signed bounds, contact handling and callbacks.
        ceiling_checks = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0x141f4, 820,
                '53bde93a66000b786baf580a20526c7636557ba79d06ece324ed78755738c1e5',
                '6c209de578009de52c6097e5002082e0060052e1c30000ca380097e5000052e1c00000ba6a00d7e5260010e3bd00001a'
                '6b10d7e5010011e31c109d1500005113b800001a6910d7e5b730dae5030051e1ff005113ff005313b200001a04109ae5'
                '003097e5030051e1ae00000a100010e37c109a15010c1113aa00001a64109de568009de574309de5031081e0030080e0'
                '0c309de5288097e5088083e0080050e1a00000ba340097e5003083e0030051e19c0000ca54108de568009de574109de5'
                '010080e058008de55c208de518308de5380097e538008de5000052e1060000ea'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0x13848, 804,
                '2173af63d8b634005101808c4125fa234cd67bd5c9be56e9ac9c0199eb35b390',
                '64209de56c009de5286097e5002082e0060052e1bf0000ca300097e5000052e1bc0000ba5600d7e5260010e3b900001a'
                '5710d7e5010011e31c109d1500005113b400001a5510d7e5ab30dae5030051e1ff005113ff005313ae00001a04109ae5'
                '003097e5030051e1aa00000a100010e370109a15010c1113a600001a5c109de560009de568309de5031081e0030080e0'
                '0c309de5248097e5088083e0080050e19c0000ba2c0097e5003083e0030051e1980000ca50108de560009de568109de5'
                '010080e054008de558208de518308de5300097e538008de5000052e1060000ea'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0x137c4, 804,
                '8062f1e5091fa7296f067c9af1e8ddf75b42fc8a59aabd0bdc628dc697934a23',
                '64209de56c009de5286097e5002082e0060052e1bf0000ca300097e5000052e1bc0000ba5600d7e5260010e3b900001a'
                '5710d7e5010011e31c109d1500005113b400001a5510d7e5ab30dae5030051e1ff005113ff005313ae00001a04109ae5'
                '003097e5030051e1aa00000a100010e370109a15010c1113a600001a5c109de560009de568309de5031081e0030080e0'
                '0c309de5248097e5088083e0080050e19c0000ba2c0097e5003083e0030051e1980000ca50108de560009de568109de5'
                '010080e054008de558208de518308de5300097e538008de5000052e1060000ea'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0x13850, 804,
                'c9eead77ffff8d4cb9ce0af51515658ac41372402858eaa0a1aa664f52234e76',
                '64209de56c009de5286097e5002082e0060052e1bf0000ca300097e5000052e1bc0000ba5600d7e5260010e3b900001a'
                '5710d7e5010011e31c109d1500005113b400001a5510d7e5ab30dae5030051e1ff005113ff005313ae00001a04109ae5'
                '003097e5030051e1aa00000a100010e370109a15010c1113a600001a5c109de560009de568309de5031081e0030080e0'
                '0c309de5248097e5088083e0080050e19c0000ba2c0097e5003083e0030051e1980000ca50108de560009de568109de5'
                '010080e054008de558208de518308de5300097e538008de5000052e1060000ea'
            ),
        }
        ceiling = ceiling_checks.get(profile['source_sha256'])
        if ceiling is not None:
            offset, span, expected, ceiling_code = ceiling
            replacement = bytes.fromhex(ceiling_code)
            require(len(replacement) == 224 and 0 <= offset <= len(stage_bytes)-span and
                    digest(stage_bytes[offset:offset+span]) == expected,
                    'NSMB ceiling collision code differs')
            stage_bytes[offset:offset+len(replacement)] = replacement
        # Copy full aligned background tile rows from main RAM in 32-byte
        # bursts. The original halfword loop handles every other layout.
        # Only the 32 calls in the stage animation are redirected.
        tiled = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0x1f528, 0x2066e7c),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0x1eaf4, 0x2056e64),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0x1ea40, 0x20664b8),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0x1eb00, 0x20684ac),
        }.get(profile['source_sha256'])
        if tiled is not None and sprite is not None:
            center, copy16 = tiled
            begin = sprite[0] + 0x244
            burst = bytes.fromhex(
                '400052e3800052131500001a01c080e103001ce31200001a02c440e2013562e203005ce10e00008a06c441e2'
                '023862e203005ce10a00008af7032de902c0a0e1fc03b0e8fc03a1e820c05ce2fbffff1a2938a0e1f703bde8'
                '02c0a0e102005ce11eff2fe1'
            )
            text = arm.sections[3]
            copy_off = copy16 - text.ramAddress
            require(0 <= copy_off <= len(text.data)-28 and
                    text.data[copy_off:copy_off+28] == bytes.fromhex('00c0a0e302005ce1bc3090b1bc3081b102c08cb2faffffba1eff2fe1') and
                    len(writer) <= 0x1c0 and len(burst) == 100 and
                    ('bone_reads' not in requested or dry_at + len(guard) <= begin),
                    'NSMB tile copy layout differs')
            def tile_branch(src, dst, op):
                delta = dst - src - 8
                require(delta % 4 == 0 and -(1<<25) <= delta < (1<<25),
                        'NSMB tile copy branch out of range')
                return struct.pack('<I', op | ((delta >> 2) & 0xffffff))
            data[begin:begin+104] = burst + tile_branch(address+begin+100, copy16, 0xea000000)
            for delta in (
                -0x238, -0x21c, -0x204, -0x1e8, -0x1c8, -0x1ac, -0x194, -0x178,
                -0x154, -0x138, -0x118, -0xf8, -0xc4, -0xa8, -0x88, -0x68,
                0x24, 0x3c, 0x58, 0x74, 0x94, 0xac, 0xc8, 0xe4,
                0x108, 0x124, 0x144, 0x164, 0x198, 0x1b4, 0x1d4, 0x1f4,
            ):
                pos = center + delta
                pc = stage_overlay['info'][1] + pos
                require(0 <= pos <= len(stage_bytes)-4 and
                        stage_bytes[pos:pos+4] == tile_branch(pc, copy16, 0xeb000000),
                        'NSMB tile copy call differs')
                stage_bytes[pos:pos+4] = tile_branch(pc, address+begin, 0xeb000000)
    section.data = data
    # Advance horizontal sensors across confirmed empty spans, while
    # retaining each boundary and detailed terrain check. Only recognized
    # source hashes qualify after the cartridge and executable checks.
    stage_scans = {
        '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (0x1fffd5c, 32672, 'f974ec50c7859740caefa10defd36993aac04b8bdfb4f7f2ecd9630aa13c089c',
            'f0472de900a0a0e10190a0e10280a0e10360a0e120709de50050a0e3240000eb05c050e00400000af087bdb80150a0e3'
            '0680a0e124709de51a0000eaf421d9e1f631d9e1bcc1d9e105c09ce1000057031000001a100058e3100078130d00001a'
            '000058e3f0c1d9b1f2c1d9a101c04ca202c04ca00cc042b00240e0a10240a0b1ff4004e204005ce104c0a081f0c00ce2'
            '2cc2a0e1982c22e0082082e0073083e0b421c9e1b631c9e10a00a0e10910a0e1d9ffffea00c0a0e3bac1c1e1bcc1c1e1'
            'f421d1e1f031d1e1030052e1f231d1a1020053a1050000daf631d1e1fcc0d1e10c0053e1fec0d1a103005ca1020000ca'
            '0100a0e31eff2fe168b108020cc01fe500c09ce5b2c0dce120001ce301cb8012b0c7dc110c200210ff2c02e2ff3c03e2'
            '832282e022c480e06422dce5bc21c1e1010052e30200a0911eff2f9170402de90150a0e10060a0e1c8409fe5004094e5'
            'c4c09fe502219ce7f431d5e1f611d5e1f03003e2f01001e2231281e08110a0e1b12092e1ba21c5e1b811d5e1020001e0'
            '0f0a10e30000a0037080bd080200c1e1800010e30000a0137080bd18'
        ),
        'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (0x1fffcdc, 32544, 'bc3730bf576c23ef718dcf0b2f14f187b7eeaddcdcacaf62725783cc0ab4501f',
            'f0472de900a0a0e10190a0e10280a0e10360a0e120709de50050a0e3240000eb05c050e00400000af087bdb80150a0e3'
            '0680a0e124709de51a0000eaf021d9e1f231d9e1b8c1d9e105c09ce1000057031000001a100058e3100078130d00001a'
            '000058e3fcc0d9b1fec0d9a101c04ca202c04ca00cc042b00240e0a10240a0b1ff4004e204005ce104c0a081f0c00ce2'
            '2cc2a0e1982c22e0082082e0073083e0b021c9e1b231c9e10a00a0e10910a0e1d9ffffea00c0a0e3b6c1c1e1b8c1c1e1'
            'f021d1e1fc30d1e1030052e1fe30d1a1020053a1050000daf231d1e1f8c0d1e10c0053e1fac0d1a103005ca1020000ca'
            '0100a0e31eff2fe104da09020cc01fe500c09ce5b2c0dce120001ce301cb8012b0c7dc110c200210ff2c02e2ff3c03e2'
            '832282e022c480e06422dce5b821c1e1010052e30200a0911eff2f9170402de90150a0e10060a0e1c8409fe5004094e5'
            'c4c09fe502219ce7f031d5e1f211d5e1f03003e2f01001e2231281e08110a0e1b12092e1b621c5e1b411d5e1020001e0'
            '0f0a10e30000a0037080bd080200c1e1800010e30000a0137080bd18'
        ),
        '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (0x1fffcdc, 32544, '9928d5c90a6d5d23b939f8366733b85a4a8591c3138955bdb6d6f5c6eb2913b7',
            'f0472de900a0a0e10190a0e10280a0e10360a0e120709de50050a0e3240000eb05c050e00400000af087bdb80150a0e3'
            '0680a0e124709de51a0000eaf021d9e1f231d9e1b8c1d9e105c09ce1000057031000001a100058e3100078130d00001a'
            '000058e3fcc0d9b1fec0d9a101c04ca202c04ca00cc042b00240e0a10240a0b1ff4004e204005ce104c0a081f0c00ce2'
            '2cc2a0e1982c22e0082082e0073083e0b021c9e1b231c9e10a00a0e10910a0e1d9ffffea00c0a0e3b6c1c1e1b8c1c1e1'
            'f021d1e1fc30d1e1030052e1fe30d1a1020053a1050000daf231d1e1f8c0d1e10c0053e1fac0d1a103005ca1020000ca'
            '0100a0e31eff2fe180a708020cc01fe500c09ce5b2c0dce120001ce301cb8012b0c7dc110c200210ff2c02e2ff3c03e2'
            '832282e022c480e06422dce5b821c1e1010052e30200a0911eff2f9170402de90150a0e10060a0e1c8409fe5004094e5'
            'c4c09fe502219ce7f031d5e1f211d5e1f03003e2f01001e2231281e08110a0e1b12092e1b621c5e1b411d5e1020001e0'
            '0f0a10e30000a0037080bd080200c1e1800010e30000a0137080bd18'
        ),
        '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (0x1fffcdc, 32544, 'af01957aac286258f66f2a1b755ac92c343d98ca8e74e5e353f361e5ccef5954',
            'f0472de900a0a0e10190a0e10280a0e10360a0e120709de50050a0e3240000eb05c050e00400000af087bdb80150a0e3'
            '0680a0e124709de51a0000eaf021d9e1f231d9e1b8c1d9e105c09ce1000057031000001a100058e3100078130d00001a'
            '000058e3fcc0d9b1fec0d9a101c04ca202c04ca00cc042b00240e0a10240a0b1ff4004e204005ce104c0a081f0c00ce2'
            '2cc2a0e1982c22e0082082e0073083e0b021c9e1b231c9e10a00a0e10910a0e1d9ffffea00c0a0e3b6c1c1e1b8c1c1e1'
            'f021d1e1fc30d1e1030052e1fe30d1a1020053a1050000daf231d1e1f8c0d1e10c0053e1fac0d1a103005ca1020000ca'
            '0100a0e31eff2fe164bd08020cc01fe500c09ce5b2c0dce120001ce301cb8012b0c7dc110c200210ff2c02e2ff3c03e2'
            '832282e022c480e06422dce5b821c1e1010052e30200a0911eff2f9170402de90150a0e10060a0e1c8409fe5004094e5'
            'c4c09fe502219ce7f031d5e1f211d5e1f03003e2f01001e2231281e08110a0e1b12092e1b621c5e1b411d5e1020001e0'
            '0f0a10e30000a0037080bd080200c1e1800010e30000a0137080bd18'
        ),
    }
    scan = stage_scans.get(profile['source_sha256'])
    if 'packet_lookup' in requested and scan is not None:
        start, size, expected, scan_hex = scan
        itcm = arm.sections[1]
        off = start - itcm.ramAddress
        require(itcm.ramAddress == 0x1ff8000 and len(itcm.data) == size and
                0 <= off <= size-0x228 and len(scan_hex) == 2*412 and
                digest(itcm.data[off:off+0x228]) == expected,
                'NSMB stage tile lookup differs')
        scan_code = bytes.fromhex(scan_hex)
        itcm.data[off:off+len(scan_code)] = scan_code
        # A horizontal probe can cross multiple cells in a populated chunk
        # if none of their high mask bits intersect the active sensor.
        # Stop before any possible hit, the chunk edge or the level bound.
        # Original terrain handling resolves that point and every reverse step.
        lead, row = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': ('d50b00ea',
                '01005ce30100008a05c09ce125f4ffea054097e11f00001a100058e3100078131c00001a000058e3f041d9b1'
                'f241d9a1014044a2024044a0044042b00200a0b10200e0a1ff0000e2000054e10040a0812442b0e10f00000a'
                '3c009fe50c0190e7f01003e2f0c002e2810080e0ac0180e0b811d9e10f1a01e2c8c1a0e10c0080e0b0e0d0e1'
                '01001ee10200001a082082e0014054e2f8ffff1a15f4ffea'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': ('f50b00ea',
                '01005ce30100008a05c09ce105f4ffea054097e11f00001a100058e3100078131c00001a000058e3fc40d9b1'
                'fe40d9a1014044a2024044a0044042b00200a0b10200e0a1ff0000e2000054e10040a0812442b0e10f00000a'
                '3c009fe50c0190e7f01003e2f0c002e2810080e0ac0180e0b411d9e10f1a01e2c8c1a0e10c0080e0b0e0d0e1'
                '01001ee10200001a082082e0014054e2f8ffff1af5f3ffea'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': ('f50b00ea',
                '01005ce30100008a05c09ce105f4ffea054097e11f00001a100058e3100078131c00001a000058e3fc40d9b1'
                'fe40d9a1014044a2024044a0044042b00200a0b10200e0a1ff0000e2000054e10040a0812442b0e10f00000a'
                '3c009fe50c0190e7f01003e2f0c002e2810080e0ac0180e0b411d9e10f1a01e2c8c1a0e10c0080e0b0e0d0e1'
                '01001ee10200001a082082e0014054e2f8ffff1af5f3ffea'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': ('f50b00ea',
                '01005ce30100008a05c09ce105f4ffea054097e11f00001a100058e3100078131c00001a000058e3fc40d9b1'
                'fe40d9a1014044a2024044a0044042b00200a0b10200e0a1ff0000e2000054e10040a0812442b0e10f00000a'
                '3c009fe50c0190e7f01003e2f0c002e2810080e0ac0180e0b411d9e10f1a01e2c8c1a0e10c0080e0b0e0d0e1'
                '01001ee10200001a082082e0014054e2f8ffff1af5f3ffea'
            ),
        }[profile['source_sha256']]
        row_code = bytes.fromhex(row) + bytes(itcm.data[off+0x21c:off+0x220])
        require(address == 0x2000000 and len(row_code) <= 0x100 and
                not any(data[0x2d00:0x2e00]) and
                scan_code[0x48:0x4c] == bytes.fromhex('05c09ce1'),
                'NSMB terrain sweep layout differs')
        data[0x2d00:0x2d00+len(row_code)] = row_code
        itcm.data[off+0x48:off+0x4c] = bytes.fromhex(lead)
        # Inspect 28 cells in four block reads. The scan above falls
        # through into the original tile mask test in ITCM. Never use
        # that code as padding. Place this routine after the scroll
        # helper in the same verified, empty ARM9 page instead.
        draw_rows = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                0x20cc2e0, 0x20f4428, 0x2002f80, 22, 'd43afcea',
                '0cece5e7449bbef1da3e69f6bc235f122c12c5925f68c60e52258bfea8e18f07',
                '2ed14ef1b4911559bc1498cf0aed5a7253ea16fa93435917197519a56a1efd2e',
                (163457, 164175, 84520, 85020, 1),
                '71d7a164e7157f0823ab5ca5ab6224a7dfc8f7c5d9fc278f1772502c236b019a',
                'c55a3a453aa5524be9ed30a6c1bf95d0658f8079fe71b5032ceaf116a9246a17',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e338c503ea0f57bde80cc503ea'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                0x20de360, 0x2103e98, 0x2002f80, 24, '38fcfbea',
                '92d47a43130c8ad851d794162630ff400044553cdcb143d103f9f1edb6bf9036',
                '61e5a31938cba981e4f4135692cdb5c65071c8dd252b69d1904d87776d34edee',
                (0, 154428, 0, 79114, 0),
                'c7e0ddbebe172b21a80f44b508c381eec1957f951aedb64edd5260f0106ab9fb',
                '8c11d22c8295b99773e6f0afbd1cccbe9b24c7b3b29f8b785fec343e8af00bb9',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e3d40304ea0f57bde8a80304ea'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                0x20caca0, 0x20f07f4, 0x2002f80, 22, 'e149fcea',
                'bb3a81d722044e7251eddb9329c5814a76c938397a36856654d30953393af4a6',
                'c26f29e5084dc7c9997627dbb3f749c4525232b8d6441dc30b00cdd9c60db727',
                (0, 154468, 0, 79200, 0),
                'cb2f804205eca645c37a0a009e91151731110d5fd706781ed3c2e083d02f57c7',
                '91cdc4940b0b2c2ea4d10e5aef2f61a8384b25d4ad7ac5c18d66652064a68ae3',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e32bb603ea0f57bde8ffb503ea'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                0x20cc380, 0x20f1f14, 0x2002f80, 22, '1944fcea',
                '9234588d21ac923279ee891d2020650496dcb6ff7722ae7231afa83925f8340e',
                '62bc4fa4ca1c488db208ec5ddbab038bc5cbf24930765662a61455405963a4af',
                (0, 154532, 0, 79263, 0),
                '847533f70fc9f3a6821dce0deb1d9468aa18d8dff56db8b4404f3a6506a1060a',
                '00ee6afc4ff6e93ab22cd1212174d25a52e6088d1909e7f77dc7bd623fd92a4f',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e3f3bb03ea0f57bde8c7bb03ea'
            ),
        }
        draw = draw_rows.get(profile['source_sha256'])
        if draw is not None and stage_overlay is not None:
            base, site, dest, file_id, patch, original, changed, limits, old, new, program = draw
            cell_overlay = read_overlay(source, header, 10, base, progress=phase(5200, 6050))
            raw, stored = cell_overlay['decoded'], cell_overlay['stored']
            at = site - base
            helper = bytes.fromhex(program)
            pos = dest - address
            require(cell_overlay['info'][6] == file_id and digest(raw) == original and
                    digest(stored) == old and 0 <= at <= len(raw) - 4 and
                    raw[at:at+4] == bytes.fromhex('018b80e2') and
                    pos == 0x2f80 and len(helper) == 120 and
                    0x2e00 + scroll_size <= pos and
                    pos + len(helper) <= 0x3000 and not any(data[pos:pos+len(helper)]),
                    'NSMB drawing row layout differs')
            raw[at:at+4] = bytes.fromhex(patch)
            require(digest(raw) == changed, 'NSMB drawing helper differs')
            repacked = repack_cell_rows(raw, stored, limits, phase(6050, 6100))
            require(digest(repacked) == new, 'NSMB drawing overlay differs')
            data[pos:pos+len(helper)] = helper
    progress(source.size)
    # The DS loader accepts an uncompressed ARM9 (as used by our FMV profiles).
    # Recompressing this small executable in Python costs tens of seconds on
    # HPS, only to make the guest decompress it again at boot. save(False)
    # clears the SDK compressed-end marker and preserves all autoload sections.
    packed = arm.save(compress=False)
    # The SDK footer and overlay table immediately follow the original ARM9.
    # Append a virtual ARM9 image instead of treating that region as padding.
    # Retain original file positions. The prepared stage overlay follows the new ARM9.
    require(len(packed) <= 1024*1024, 'NSMB ARM9 unexpectedly large')
    new_offset = source.size
    new_size = new_offset + len(packed)
    if stage_overlay is not None:
        overlay_offset = (new_size + 511) & ~511
        new_size = overlay_offset + len(stage_bytes)
    struct.pack_into('<I', header, 0x20, new_offset)
    struct.pack_into('<I', header, 0x2c, len(packed))
    struct.pack_into('<I', header, 0x80, new_size)
    capacity = 0
    while (128*1024 << capacity) < new_size:
        capacity += 1
    header[0x14] = capacity
    struct.pack_into('<H', header, 0x6c, _common.crc16(packed[:0x4000]))
    struct.pack_into('<H', header, 0x15e, _common.crc16(header[:0x15e]))
    image = VirtualRom(source, new_size)
    image.add(0, header)
    image.add(new_offset, packed)
    if lava_overlay is not None:
        image.add(lava_overlay['file_offset'], lava_data)
    if cell_overlay is not None:
        image.add(cell_overlay['file_offset'], repacked)
    if stage_overlay is not None:
        # The existing loader accepts uncompressed overlays. Any alignment
        # padding belongs to the new virtual file, outside the original ROM.
        first = new_offset + len(packed)
        if first < overlay_offset:
            image.add(first, bytes(overlay_offset-first))
        image.add(overlay_offset, stage_bytes)
        fat, = struct.unpack_from('<I', header, 0x48)
        image.add(fat, struct.pack('<II', overlay_offset, new_size))
        image.add(stage_overlay['row']+28, bytes(4))
    progress(source.size)
    image.finish()
    if work is not None:
        work.update(0, 6200 if stage_overlay is not None else 3850)
    return image
