# SPDX-License-Identifier: GPL-3.0-only
"""Experimental, revision-guarded NSMB fast paths.

Only a virtual load image is changed. No ROM, save or cache file is written.
The original local input packet, active connection and sequencer paths remain.
Bone-read reduction deliberately retains stale transforms for six body parts;
it is an optional compatibility tradeoff, not a proven equivalent shortcut.
"""
import hashlib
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


def repack_cell_rows(raw, stored, limits):
    # Backwards LZ. Rebuild only the flags and tokens touching the
    # changed branch. The preceding dictionary and both ends are fixed.
    lo, hi, begin, end, delta = limits
    s = bytes(raw[max(0,lo-18):hi+4098][::-1])
    pos = min(len(raw) - hi, 4098)
    stop = pos + hi - lo
    encoded = bytearray()
    while pos < stop:
        index = len(encoded)
        encoded.append(0)
        mask = 0
        for bit in range(7, -1, -1):
            if pos == stop and lo == 0: break
            require(pos < stop, 'NSMB partial cell block')
            left = max(0, pos-4098)
            for width in range(min(18, len(s)-pos), 2, -1):
                found = s.rfind(s[pos:pos+width], left, pos)
                if found >= 0:
                    mask |= 1 << bit
                    code = ((width-3) << 12) | (pos-found-3)
                    encoded.extend((code >> 8, code & 255))
                    pos += width
                    break
            else:
                encoded.append(s[pos])
                pos += 1
        encoded[index] = mask
    require(pos == stop and len(encoded) == end-begin+delta,
            'NSMB cell block differs')
    header = stored[-5] - delta
    require(8 <= header <= 255, 'NSMB cell padding differs')
    result = (stored[:begin] + bytes(reversed(encoded)) +
              stored[end:len(stored)-stored[-5]] + b'\xff'*(header-8) +
              stored[-8:-5] + bytes([header]) + stored[-4:])
    require(len(result) == len(stored), 'NSMB cell layout differs')
    return result

def assemble(source, mode, progress=lambda n: None):
    require(mode in MODES, 'unknown NSMB experiment mode')
    header = bytearray(source.read(0, 512))
    offset, entry, address, length = struct.unpack_from('<4I', header, 0x20)
    raw = source.read(offset, length)
    registry = json.loads((Path(__file__).parent/'nsmb_hooks.json').read_text())
    profile = select_profile(registry, header, raw)
    require(profile is not None, 'no game-code/ARM9-CRC32 hook profile')
    require([offset, entry, address, length] == profile['arm9_layout'] and
            digest(raw) == profile['arm9_sha256'], 'unexpected NSMB ARM9 code/layout')
    require(matches_image(source, profile, progress), 'unqualified NSMB cartridge identity')
    arm = code.MainCodeFile(raw, address)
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
    stage_overlay = None
    cell_overlay = None
    scroll = scroll_profiles.get(profile['source_sha256'])
    if 'packet_lookup' in requested and scroll is not None:
        from prepare import read_overlay
        base, site, instruction, original, changed, program = scroll
        stage_overlay = read_overlay(source, header, 0, base)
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
        data[0x2e00:0x2e00+len(helper)] = helper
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
                0 <= off <= size-0x228 and digest(itcm.data[off:off+0x228]) == expected,
                'NSMB stage tile lookup differs')
        scan_code = bytes.fromhex(scan_hex)
        itcm.data[off:off+len(scan_code)] = scan_code
        # Inspect the 28 entries of a drawing row in four block reads.
        # All non-empty rows still take the original drawing path. The
        # helper fits in the unused tail of the verified ITCM replacement.
        draw_rows = {
            '9f67fef1b4c73e966767f6153431ada3751dc1b0da2c70f386c14a5e3017f354': (
                0x20cc2e0, 0x20f4428, 0x1fffef8, 22, 'b22efcea',
                '0cece5e7449bbef1da3e69f6bc235f122c12c5925f68c60e52258bfea8e18f07',
                'f4467c82cae1dbb6322c84756e60b261cfb2401b31277d1e8581d1ea9858737f',
                (163457, 164175, 84520, 85020, 1),
                '71d7a164e7157f0823ab5ca5ab6224a7dfc8f7c5d9fc278f1772502c236b019a',
                'd1c1cef3818e9c20b54fa3a304507dd2ce44f49759a3e5ca8f03cd64796d1890',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e35ad103ea0f57bde82ed103ea'
            ),
            'dd2e519a9e46134e213e6e63dd2b478d9a258627769b777baddb2316dc21b81d': (
                0x20de360, 0x2103e98, 0x1fffe78, 24, 'f6effbea',
                '92d47a43130c8ad851d794162630ff400044553cdcb143d103f9f1edb6bf9036',
                'bec6138efd86b0c138d657bb0101d50560f64ac001fb87e4d9d83689e3b057c5',
                (0, 154428, 0, 79114, 0),
                'c7e0ddbebe172b21a80f44b508c381eec1957f951aedb64edd5260f0106ab9fb',
                '4f9e7c4252c4cb2ddc6532333dc9dcd921a9a128585656c4324c5fb79fbea49c',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e3161004ea0f57bde8ea0f04ea'
            ),
            '331e7e9d3f409e5b47f4c56b977dbd5b51cc2fa014855042cbaaf823580f47d1': (
                0x20caca0, 0x20f07f4, 0x1fffe78, 22, '9f3dfcea',
                'bb3a81d722044e7251eddb9329c5814a76c938397a36856654d30953393af4a6',
                '5315413b933540428344a7c17026051880833410e2ba92831a5ff09ac943e64a',
                (0, 154468, 0, 79200, 0),
                'cb2f804205eca645c37a0a009e91151731110d5fd706781ed3c2e083d02f57c7',
                '0907ac232e34d7a6bebe0b6eb2447002bf4c2eb9597f1006bc962f4d18433311',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e36dc203ea0f57bde841c203ea'
            ),
            '86ef4b05ba8057a6e21015948221db9a3c26bf4df4c67c038acf794589b7cfc2': (
                0x20cc380, 0x20f1f14, 0x1fffe78, 22, 'd737fcea',
                '9234588d21ac923279ee891d2020650496dcb6ff7722ae7231afa83925f8340e',
                'd4f5c13078daec91f3fe625ed045c9d53ca5fa6941f4979266a0266d6c2ed88f',
                (0, 154532, 0, 79263, 0),
                '847533f70fc9f3a6821dce0deb1d9468aa18d8dff56db8b4404f3a6506a1060a',
                'b5fa4a35b1b415577e2f6a3bb662da27ba9fee5fe3c8c97a78d348cd627bfc5c',
                '018b80e2000059e303001a031800001a0f572de96f108ae22a2ba0e1080052e3212ba00108005203'
                '1000001a04e0a0e30f13bae8010080e1032082e1098088e1020080e10c8088e1080090e10700001a'
                '01e05ee2f5ffff1a0f57bde870a08ae2079aa0e30702a0e3070a59e335c803ea0f57bde809c803ea'
            ),
        }
        draw = draw_rows.get(profile['source_sha256'])
        if draw is not None and stage_overlay is not None:
            base, site, dest, file_id, patch, original, changed, limits, old, new, program = draw
            cell_overlay = read_overlay(source, header, 10, base)
            raw, stored = cell_overlay['decoded'], cell_overlay['stored']
            at = site - base
            helper = bytes.fromhex(program)
            pos = dest - itcm.ramAddress
            require(cell_overlay['info'][6] == file_id and digest(raw) == original and
                    digest(stored) == old and 0 <= at <= len(raw) - 4 and
                    raw[at:at+4] == bytes.fromhex('018b80e2') and
                    pos == off + len(scan_code) and pos + len(helper) <= off + 0x228,
                    'NSMB drawing row layout differs')
            raw[at:at+4] = bytes.fromhex(patch)
            require(digest(raw) == changed, 'NSMB drawing helper differs')
            repacked = repack_cell_rows(raw, stored, limits)
            require(digest(repacked) == new, 'NSMB drawing overlay differs')
            itcm.data[pos:pos+len(helper)] = helper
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
    return image.finish()
