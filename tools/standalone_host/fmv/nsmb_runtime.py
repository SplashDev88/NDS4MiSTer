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
    progress(source.size)
    # The DS loader accepts an uncompressed ARM9 (as used by our FMV profiles).
    # Recompressing this small executable in Python costs tens of seconds on
    # HPS, only to make the guest decompress it again at boot. save(False)
    # clears the SDK compressed-end marker and preserves all autoload sections.
    packed = arm.save(compress=False)
    # The SDK footer and overlay table immediately follow the original ARM9.
    # Append a virtual ARM9 image instead of treating that region as padding.
    # Every original asset, overlay, file table and ARM7 byte keeps its offset.
    require(len(packed) <= 1024*1024, 'NSMB ARM9 unexpectedly large')
    new_offset = source.size
    new_size = new_offset + len(packed)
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
    progress(source.size)
    return image.finish()
