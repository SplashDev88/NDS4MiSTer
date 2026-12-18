# SPDX-License-Identifier: GPL-3.0-only
"""Guarded, same-size patches delivered by the existing virtual cartridge.

This extends the existing VirtualRom preparation path. It never writes a ROM
file. Supports uncompressed ARM9 main/overlay, explicitly selected compressed
overlay relocation, and pinned ARM7 WRAM autoload sections, with no scratch allocation.
Bytes follow the normal load path; lifecycle
qualification remains per-game. A mismatch falls back atomically to the original stream.
Game identities, addresses and bytes belong in the supplied manifest.
"""
import base64
import hashlib
import json
from pathlib import Path
import struct
import zlib

from ndspy import code, codeCompression, _common
from hook_guard import select_profile, verify_target
from prepare import assemble as assemble_movie
from prepare import VirtualRom, read_overlay, require, LIMIT


def append_decoded_overlays(source, header, manifest, requested, report):
    """Reuse the FMV overlay relocation path, leaving both CPU images intact.

    This explicit delivery mode accepts only pinned compressed overlay files.
    It either appends decoded bodies or repacks them inside their original
    cartridge sectors, according to the qualified delivery mode. There is no main-code reconstruction, scratch
    allocation, persistent ROM output or runtime service. Even identical-byte
    controls change load timing/metadata and require separate qualification.
    """
    require(manifest['delivery'] in ('append-decoded-overlays-v1', 'repack-compressed-overlays-v1'),
            'Unknown delivery mode')
    patches = {p['id']: p for p in manifest['patches']}
    require(len(patches) == len(manifest['patches']) and requested <= patches.keys(),
            'Duplicate or unknown patch IDs')
    overlays = {}
    fat, _ = struct.unpack_from('<II', header, 0x48)
    table, table_bytes = struct.unpack_from('<II', header, 0x50)
    for ident in sorted(requested):
        patch = patches[ident]
        require(patch['cpu'] == 'arm9' and patch['target'] == 'arm9.overlay',
                'Append delivery supports ARM9 overlays only')
        require(patch.get('hook') is None and patch.get('scratch_bytes', 0) == 0,
                'Hook or scratch requires a separately qualified mechanism')
        loaded = read_overlay(source, header, patch['overlay'], int(patch['overlay_ram'], 0))
        info, region = loaded['info'], loaded['decoded']
        require(type(patch['overlay_file_id']) is int and info[6] == patch['overlay_file_id'],
                'Overlay file identity differs')
        require(info[7] == (0x01000000 | len(loaded['stored'])) and len(loaded['stored']) < len(region),
                'Expected a compressed overlay with no other flags')
        require(hashlib.sha256(loaded['stored']).hexdigest() == patch['overlay_stored_sha256'] and
                hashlib.sha256(region).hexdigest() == patch['overlay_sha256'],
                'Stored or decoded overlay identity differs')
        base = info[1]
        require(base % 4 == 0 and len(region) % 4 == 0 and info[3] % 4 == 0 and
                0x02000000 <= base < base + len(region) <= base + len(region) + info[3] <= 0x02400000,
                'Overlay extent is outside canonical ARM9 RAM')
        require(all(struct.unpack('<I', source.read(row + 24, 4))[0] != info[6]
                    for row in range(table, table + table_bytes, 32) if row != loaded['row']),
                'Another overlay shares the selected file ID')
        if info[0] not in overlays:
            overlays[info[0]] = dict(loaded=loaded, output=bytearray(region), ranges=[], guards=[], applied=[])
        item = overlays[info[0]]
        mode = patch['mode']; require(mode in ('arm', 'thumb'), 'Unknown instruction mode')
        at = int(patch['addr'], 0); before, after = map(bytes.fromhex, (patch['expect'], patch['replace']))
        alignment = 4 if mode == 'arm' else 2
        first, last = at-base, at-base+len(before)
        require(at % alignment == 0 and len(before) % alignment == 0 and
                8 <= len(before) <= 4096 and len(before) == len(after), 'Invalid same-size instruction patch')
        require(0 <= first < last <= len(region) and region[first:last] == before,
                'Original instruction bytes or extent differ')
        require(all(last <= lo or first >= hi for lo, hi in item['ranges']), 'Overlapping overlay patches')
        item['ranges'].append((first, last)); item['output'][first:last] = after
        for guard in patch.get('data_guards', []):
            start = int(guard['addr'], 0)-base; value = bytes.fromhex(guard['expect'])
            require(0 < len(value) <= 4096 and 0 <= start and start+len(value) <= len(region) and
                    region[start:start+len(value)] == value, 'Original data invariant differs')
            item['guards'].append((start, value))
        item['applied'].append(dict(id=ident, address=at, relative_offset=first, bytes=len(after),
            original_sha256=hashlib.sha256(before).hexdigest(), replacement_sha256=hashlib.sha256(after).hexdigest()))
    for item in overlays.values():
        require(all(item['output'][at:at+len(value)] == value for at, value in item['guards']),
                'Selected patch changes a protected data invariant')
    if manifest['delivery'] == 'repack-compressed-overlays-v1':
        return repack_compressed_overlays(source, header, manifest, overlays, report)
    end = (source.size+511) & ~511
    for item in overlays.values():
        item['offset'] = end; end = (end+len(item['output'])+511) & ~511
    require(end <= LIMIT, 'Appended overlays exceed cartridge memory')
    image = VirtualRom(source, end)
    changed_header = bytearray(header)
    struct.pack_into('<I', changed_header, 0x80, end)
    capacity = 0
    while (128*1024 << capacity) < end:
        capacity += 1
    changed_header[0x14] = capacity
    struct.pack_into('<H', changed_header, 0x15e, _common.crc16(changed_header[:0x15e]))
    image.add(0, changed_header)
    report['overlays'] = []
    for overlay_id, item in overlays.items():
        loaded, output, first = item['loaded'], item['output'], item['offset']
        info = loaded['info']
        image.add(first, output)
        image.add(fat+info[6]*8, struct.pack('<II', first, first+len(output)))
        image.add(loaded['row']+28, struct.pack('<I', 0))
        for applied in item['applied']:
            applied['cartridge_offset'] = first+applied.pop('relative_offset'); report['applied'].append(applied)
        report['overlays'].append(dict(id=overlay_id, file_id=info[6], ram=info[1], bytes=len(output),
            cartridge_offset=first, original_sha256=hashlib.sha256(loaded['decoded']).hexdigest(),
            output_sha256=hashlib.sha256(output).hexdigest(), delivery='appended decoded overlay; normal file loading'))
    # Optional display lists use verified padding below the existing appended overlays.
    # Skip them on partial patch selection and on every other cartridge.
    if 'johto_models' in manifest and requested == set(manifest['johto_models']['patch_ids']):
        # The requested patches and full image digest are already verified.
        # Check the header again before processing the per-release offsets.
        code = header[12:16].decode('ascii')
        revision = header[30]
        require(code == manifest['game_code'] and revision == manifest['revision'] and
                code[:3] in ('IPG','IPK') and
                ((revision == 0 and code[3] in 'DEFIJKS') or
                 (revision == 10 and code[3] == 'E')), 'Unknown Johto model cartridge')
        spec = manifest['johto_models']
        table, edits = make_field_table(source, spec, True)
        require(hashlib.sha256(table).hexdigest() == spec['table_sha256'], 'Johto model table mismatch')
        image.add(0x07f00000, table)
        for address, replacement in edits:
            image.add(address, replacement)
        report['johto_lists'] = len(spec['shapes'])
    image.finish()
    # Verify the stream retains all original ARM9/ARM7 bytes, including their
    # stored compression format. Metadata collisions must fail atomically.
    for at in (0x20, 0x30):
        first, _, _, size = struct.unpack_from('<4I', header, at)
        require(b''.join(image.blocks(first, first+size)) == source.read(first, size),
                'Overlay metadata overlaps a CPU image')
    report.update(state='applied_to_virtual_image', delivery=manifest['delivery'], virtual_bytes=end,
                  header_sha256=hashlib.sha256(changed_header).hexdigest())
    return image, report


def repack_compressed_overlays(source, header, manifest, overlays, report):
    """Fit a qualified compressed replacement in its original cartridge sector."""
    fat, fat_size = struct.unpack_from('<II', header, 0x48)
    extents = list(struct.iter_unpack('<II', source.read(fat, fat_size)))
    image = VirtualRom(source, source.size)
    details = []
    for overlay_id, item in overlays.items():
        loaded = item['loaded']
        file_id = loaded['info'][6]
        first, old_end = extents[file_id]
        encoded = codeCompression.compress(bytes(item['output']), False)
        expected = manifest['repacked_overlay_sha256'][str(overlay_id)]
        require(hashlib.sha256(encoded).hexdigest() == expected and
                codeCompression.decompress(encoded) == item['output'], 'Repacked overlay differs')
        end = first + len(encoded)
        require(512 <= first < end <= min(source.size, (old_end + 511) & ~511),
                'Repacked overlay exceeds its allocated sector')
        if end > old_end:
            require(source.read(old_end, end-old_end) == b'\xff' * (end-old_end),
                    'Repacked overlay would overwrite cartridge data')
        require(all(i == file_id or lo == hi or end <= lo or first >= hi
                    for i, (lo, hi) in enumerate(extents)), 'Repacked overlay overlaps another file')
        image.add(first, encoded)
        image.add(fat + file_id*8 + 4, struct.pack('<I', end))
        image.add(loaded['row'] + 28, struct.pack('<I', len(encoded) | 0x01000000))
        details.append(dict(id=overlay_id, file_id=file_id, cartridge_offset=first,
                            stored_bytes=len(encoded), stored_sha256=expected))
    image.finish()
    report.update(state='applied_to_virtual_image', delivery=manifest['delivery'],
                  virtual_bytes=image.size, overlays=details,
                  applied=[patch for item in overlays.values() for patch in item['applied']])
    return image, report


def read_arm7_autoload(source, header, manifest, target):
    """Resolve an unchanged-layout copy-table payload, not a live-memory hook.

    The explicit settings offset and complete image identity are mandatory.
    MainCodeFile remains the shared decoder, but its heuristic alone cannot
    authorize a source offset. Restrict this path to a final, contiguous copy
    table and a selected section in the last shared-WRAM alias/private WRAM.
    Actual boot copy, mapping, execution and reset are per-game replay gates.
    """
    prefix = 'arm7.bin/autoload:'
    require(isinstance(target, str) and target.startswith(prefix), 'Unsupported ARM7 target')
    index = int(target[len(prefix):], 10)
    require(target == prefix + str(index) and index > 0, 'Invalid autoload section index')
    offset, entry, address, length = struct.unpack_from('<4I', header, 0x30)
    require(length > 0 and offset >= 512, 'Invalid ARM7 image extent')
    raw = source.read(offset, length)
    require(hashlib.sha256(raw).hexdigest() == manifest['arm7_sha256'] and
            zlib.crc32(raw) == int(manifest['arm7_crc32'], 16), 'ARM7 identity differs')
    require(codeCompression.decompress(raw) == raw, 'Compressed ARM7 is unsupported by this byte-patch path')
    settings = int(manifest['arm7_code_settings_offset'], 0)
    require(settings % 4 == 0 and 0 <= settings <= len(raw)-20, 'Invalid ARM7 code settings offset')
    begin, end, payload = (value-address for value in struct.unpack_from('<3I', raw, settings))
    require(all(n % 4 == 0 for n in (begin, end, payload)) and
            settings+20 <= payload <= begin < end == len(raw) and
            (end-begin) % 12 == 0 and (end-begin)//12 <= 64,
            'Unsupported ARM7 autoload table layout')
    # Validate raw extents before invoking the shared decoder on the image.
    cursor = payload
    entries = []
    for at in range(begin, end, 12):
        base, size, bss = struct.unpack_from('<3I', raw, at)
        require(all(n % 4 == 0 for n in (base, size, bss)) and
                cursor+size <= begin and base+size+bss <= 0x100000000,
                'Invalid ARM7 autoload entry')
        entries.append((base, size, bss, cursor)); cursor += size
    require(cursor == begin and index <= len(entries), 'ARM7 payload/table mapping differs')
    arm = code.MainCodeFile(raw, address)
    require(arm.codeSettingsOffs == settings and len(arm.sections) == len(entries)+1 and
            arm.sections[0].implicit and arm.sections[0].ramAddress == address and
            bytes(arm.sections[0].data) == raw[:payload], 'ARM7 decoded settings/main mapping differs')
    for section, (base, size, bss, first) in zip(arm.sections[1:], entries):
        require(not section.implicit and section.ramAddress == base and
                len(section.data) == size and section.bssSize == bss and
                bytes(section.data) == raw[first:first+size], 'ARM7 decoded autoload mapping differs')
    base, size, bss, first = entries[index-1]
    require(0x037f8000 <= base < base+size <= base+size+bss <= 0x03810000,
            'ARM7 section is outside supported WRAM autoload range')
    return dict(index=index, base=base, size=size, bss=bss, data=raw[first:first+size],
                file_offset=offset+first, image_offset=offset, raw=raw,
                prefix_bytes=payload, table_offset=begin, settings_offset=settings)


def replace_blz_windows(raw, decoded, windows):
    """Keep retail compression outside the edited windows. Read literal bytes from the verified image."""
    value, extra = struct.unpack_from('<II', raw, len(raw) - 8)
    header_size = value >> 24
    prefix_size = len(raw) - (value & 0xffffff)
    require(8 <= header_size <= 11 and 0 <= prefix_size <= len(raw) - header_size
            and len(raw) + extra == len(decoded), 'Unexpected BLZ layout')
    packed = raw[prefix_size:len(raw) - header_size][::-1]
    output = decoded[::-1]
    rebuilt = bytearray()
    previous = 0
    for window in windows:
        start, end = window['start'], window['end']
        position, limit = window['decoded_start'], window['decoded_end']
        require(previous <= start < end <= len(packed) and 0 <= position < limit <= len(output),
                'Invalid BLZ window')
        rebuilt.extend(packed[previous:start])
        previous = end
        commands = base64.b64decode(window['controls'], validate=True)
        cursor = 0
        while cursor < len(commands):
            flags = commands[cursor]
            cursor += 1
            rebuilt.append(flags)
            for bit in range(7, -1, -1):
                require(position < limit, 'BLZ window exceeds decoded extent')
                if flags & (1 << bit):
                    require(cursor + 2 <= len(commands), 'Truncated BLZ copy')
                    rebuilt.extend(commands[cursor:cursor + 2])
                    position += (commands[cursor] >> 4) + 3
                    cursor += 2
                else:
                    rebuilt.append(output[position])
                    position += 1
        require(position == limit, 'Incomplete BLZ window')
    rebuilt.extend(packed[previous:])
    encoded = bytearray(raw[:prefix_size]) + rebuilt[::-1]
    padding = (-len(encoded)) % 4
    size = len(encoded) + padding + 8
    encoded.extend(b'\xff' * padding)
    encoded.extend(struct.pack('<II', ((8 + padding) << 24) | (size - prefix_size), len(decoded) - size))
    return encoded


def unpack_lz40(data):
    """Decode a Nintendo type-40 stream, including overlapping references."""
    require(len(data) >= 4 and data[0] == 0x40, 'Unexpected model compression')
    size = int.from_bytes(data[1:4], 'little')
    require(0 < size <= 1024 * 1024, 'Unexpected model size')
    result = bytearray()
    cursor = 4
    while len(result) < size:
        flags = -data[cursor] & 255
        cursor += 1
        for bit in range(7, -1, -1):
            if len(result) == size:
                break
            if not flags & (1 << bit):
                result.append(data[cursor])
                cursor += 1
                continue
            word = struct.unpack_from('<H', data, cursor)[0]
            cursor += 2
            distance, length = divmod(word, 16)
            if length == 0:
                length = 16 + data[cursor]
                cursor += 1
            elif length == 1:
                length = 272 + struct.unpack_from('<H', data, cursor)[0]
                cursor += 2
            require(0 < distance <= len(result) and length <= size - len(result), 'Invalid model reference')
            pattern = result[-distance:] if length > distance else result[len(result)-distance:len(result)-distance+length]
            result.extend((pattern * ((length + len(pattern) - 1) // len(pattern)))[:length])
    return result


def pack_lz40(data):
    """Emit literal or back-reference tokens and the game's end-of-stream token."""
    src = bytes(data)
    result = bytearray(struct.pack('<I', len(src) << 8 | 0x40))
    pos = 0
    while True:
        control = len(result)
        result.append(0)
        flags = 0
        for bit in range(7, -1, -1):
            if pos == len(src):
                result[control] = -(flags | 1 << bit) & 255
                result.extend(b'\0\0')
                return result
            key = src[pos:pos+3]
            older = src.rfind(key, max(0, pos-4095), pos+2) if len(key) == 3 else -1
            if older < 0:
                result.append(src[pos])
                pos += 1
                continue
            distance = pos - older
            limit = min(65807, len(src) - pos)
            length = 3
            step = 4
            while length + step <= limit and src[older+length:older+length+step] == src[pos+length:pos+length+step]:
                length += step
                step *= 2
            while length < limit and src[older+length] == src[pos+length]:
                length += 1
            flags |= 1 << bit
            kind = length if length < 16 else int(length >= 272)
            result.extend(struct.pack('<H', distance << 4 | kind))
            if length >= 272:
                result.extend(struct.pack('<H', length - 272))
            elif length >= 16:
                result.append(length - 16)
            pos += length
        result[control] = -flags & 255


def model_commands(source):
    words = struct.unpack('<%dI' % (len(source) // 4), source)
    pos = 0
    while pos < len(words):
        commands = words[pos].to_bytes(4, 'little')
        pos += 1
        for command in commands:
            if command == 0:
                continue
            require(command in (0x40, 0x41) or 0x20 <= command <= 0x28, 'Unexpected title model command')
            count = 0 if command == 0x41 else 2 if command == 0x23 else 1
            require(pos + count <= len(words), 'Incomplete title model command')
            yield command, words[pos:pos+count]
            pos += count


def prune_model_groups(source, hidden):
    """Preserve vertex coordinates and state when whole invisible primitives are removed."""
    output = []
    group = -1
    keep = True
    coords = [None, None, None]
    state = {}
    dirty = set()
    restore_position = False
    for cmd, args in model_commands(source):
        if cmd == 0x40:
            group += 1
            keep = group not in hidden
        elif cmd == 0x41:
            if keep:
                output.append((cmd, args))
            keep = True
            continue
        elif cmd in (0x20, 0x21, 0x22):
            state[cmd] = args
            if keep:
                dirty.discard(cmd)
            else:
                dirty.add(cmd)
        else:
            word = args[0]
            if cmd == 0x23:
                coords = [word & 65535, word >> 16, args[1] & 65535]
            elif cmd == 0x24:
                coords = [((word >> (10*i)) & 1023) << 6 for i in range(3)]
            elif cmd == 0x28:
                for i in range(3):
                    delta = (word >> (10*i)) & 1023
                    if coords[i] is not None:
                        coords[i] = (coords[i] + (delta if delta < 512 else delta-1024)) & 65535
            else:
                i, j = {0x25: (0, 1), 0x26: (0, 2), 0x27: (1, 2)}[cmd]
                coords[i], coords[j] = word & 65535, word >> 16
            if not keep:
                restore_position = True
            elif restore_position:
                output.extend((reg, state[reg]) for reg in sorted(dirty))
                dirty.clear()
                require(None not in coords, 'Missing initial model coordinates')
                cmd, args = 0x23, (coords[0] | coords[1] << 16, coords[2])
                restore_position = False
        if keep:
            output.append((cmd, args))
    require(all(i <= group for i in hidden), 'Invalid primitive selection')
    if len(hidden) == group + 1:
        return b''
    output.extend((reg, state[reg]) for reg in sorted(dirty))
    blob = bytearray()
    for i in range(0, len(output), 4):
        block = output[i:i+4]
        blob.extend(bytes(cmd for cmd, _ in block).ljust(4, b'\0'))
        for _, args in block:
            for word in args:
                blob.extend(struct.pack('<I', word))
    return blob


def install_title_model(image, source, header, profile):
    """Keep every original list and attach the title camera's shorter version to it."""
    fat, fat_size = struct.unpack_from('<II', header, 0x48)
    entry = profile['fat_index'] * 8
    require(0 <= entry <= fat_size - 8, 'Invalid model file index')
    start, end = struct.unpack('<II', source.read(fat + entry, 8))
    require(0 < end - start <= 1024 * 1024, 'Unexpected stored model size')
    asset = source.read(start, end - start)
    require(hashlib.sha256(asset).hexdigest() == profile['input_sha256'], 'Original title model differs')
    model = unpack_lz40(asset)
    # This one BMD contains a contiguous array of 82 shape lists up to the texture section.
    table, first, last = 0x257c, 0x2a9c, 0x48778
    rebuilt = bytearray(model[:first])
    cursor = first
    for i, encoded in enumerate(profile['hidden']):
        at = table + i * 16
        offset, size = struct.unpack_from('<II', model, at + 8)
        require(at + offset == cursor and cursor + size <= last, 'Original shape layout differs')
        original = model[cursor:cursor+size]
        cursor += size
        mask = bytes.fromhex(encoded)
        hidden = {8*j+k for j, value in enumerate(mask) for k in range(8) if value & (1 << k)}
        alternate = prune_model_groups(original, hidden) if hidden else original
        struct.pack_into('<I', rebuilt, at + 8, len(rebuilt) - at)
        rebuilt.extend(original)
        amount = len(alternate) if len(alternate) < size else 0x800000
        rebuilt.extend(struct.pack('<II', 0x31534347, i << 24 | amount))
        if 0 < amount < 0x800000:
            rebuilt.extend(alternate)
    require(cursor == last, 'Incomplete title model')
    delta = len(rebuilt) - last
    # File/block/model sizes and offsets to the following subresources.
    fields = (0x28, 0x34, 0x3c, 0x68, 0x78, 8, 12, 16, 20, 24, 28)
    for at in fields:
        value = struct.unpack_from('<I', rebuilt, at)[0]
        struct.pack_into('<I', rebuilt, at, value + delta)
    rebuilt.extend(model[last:])
    packed = pack_lz40(rebuilt)
    require(hashlib.sha256(packed).hexdigest() == profile['output_sha256'], 'Rebuilt title model differs')
    dest = profile['padding_offset']
    used = struct.unpack_from('<I', header, 0x80)[0]
    require(used <= dest <= source.size - len(packed) and
            source.read(dest, len(packed)) == b'\xff' * len(packed), 'Cartridge padding differs')
    image.add(fat + entry, struct.pack('<II', dest, dest + len(packed)))
    image.add(dest, bytes(packed))


def extend_itcm(source, header, raw, recipe):
    """Grow the existing first ARM9 autoload and reserve its private matrix in BSS."""
    offset, _, address, length = struct.unpack_from('<4I', header, 0x20)
    decoded = bytearray(raw)
    settings = code.MainCodeFile(raw, address).codeSettingsOffs
    require(settings is not None and settings == recipe['settings_offset'], 'ARM9 settings differ')
    table, end, blob = struct.unpack_from('<3I', raw, settings)
    require(0 <= blob - address < table - address <= len(raw) - 24 and
            end == table + 24 == address + length, 'Unexpected ARM9 autoload layout')
    itcm, size, bss = struct.unpack_from('<3I', raw, table - address)
    extension = bytes.fromhex(recipe['text'])
    reserve = recipe['bss_size']
    require(itcm == 0x01ff8000 and itcm + size == recipe['entry_address'] and bss == 0 and
            len(extension) > 0 and len(extension) % 4 == 0 and 0 < reserve <= 32768 and
            size + len(extension) + reserve <= 32768, 'Extension exceeds instruction TCM')
    insert = blob - address + size
    require(insert <= table - address, 'Invalid ITCM initializer')
    arena = recipe['arena_offset']
    require(0 <= arena <= blob - address - 4 and struct.unpack_from('<I', raw, arena)[0] == itcm + size,
            'ITCM arena limit differs')
    for edit in recipe['edits']:
        at = edit['offset']
        before, after = bytes.fromhex(edit['before']), bytes.fromhex(edit['after'])
        require(before and len(before) == len(after) and 0 <= at <= blob-address-len(before)
                and decoded[at:at+len(before)] == before, 'Original instruction bytes differ')
        decoded[at:at+len(before)] = after
    growth = len(extension)
    struct.pack_into('<I', decoded, arena, itcm + size + growth + reserve)
    struct.pack_into('<II', decoded, settings, table + growth, end + growth)
    struct.pack_into('<II', decoded, table - address + 4, size + growth, reserve)
    decoded[insert:insert] = extension
    require(hashlib.sha256(decoded).hexdigest() == recipe['output_arm9_sha256'], 'Rebuilt ARM9 differs')
    tail = offset + length
    arm7 = struct.unpack_from('<I', header, 0x30)[0]
    require(tail + 12 + growth <= min(arm7, source.size), 'No room for the extended ARM9')
    footer = source.read(tail, 12)
    require(footer[:4] == bytes.fromhex('2106c0de') and
            source.read(tail + 12, growth) == b'\xff' * growth, 'Unexpected ARM9 footer or padding')
    patched_header = bytearray(header)
    struct.pack_into('<I', patched_header, 0x2c, len(decoded))
    struct.pack_into('<H', patched_header, 0x15e, _common.crc16(patched_header[:0x15e]))
    image = VirtualRom(source, source.size)
    image.add(0, patched_header)
    image.add(offset, decoded + footer)
    return image.finish()


# A translated release can move the model archives. Never share raw addresses
# between editions. Each pinned entry supplies its own table and placements.
CENTER_REVISIONS = {'IRDD': 0, 'IRDF': 0, 'IRDI': 0, 'IRDJ': 1, 'IRDK': 0, 'IRDO': 0, 'IRDS': 0}
OUTDOOR_REVISIONS = {prefix + k[-1]: rev for prefix in ('IRD', 'IRE')
                     for k, rev in CENTER_REVISIONS.items()}
OUTDOOR_IDS = frozenset(code.lower() + '-outdoor-v1' for code in OUTDOOR_REVISIONS)
UNOVA_CODES = frozenset(prefix + region for prefix in ('IRA', 'IRB') for region in 'DFIJKOS')


def center_identity(manifest, ids):
    game = manifest.get('game_code')
    if manifest.get('delivery') == 'aspertia_outdoor_v1':
        return (game in OUTDOOR_REVISIONS and manifest['revision'] == OUTDOOR_REVISIONS[game] and
                set(ids) == {game.lower() + '-outdoor-v1'})
    return (game in CENTER_REVISIONS and manifest['revision'] == CENTER_REVISIONS[game] and
            set(ids) == {game.lower() + '-center-v1'} and manifest.get('delivery') == 'aspertia_shapes_v1')


def center_table_address(spec):
    # Keep the English cartridge layout. Some other editions have live files
    # at 288 MiB. Use a verified empty range inside the 464 MiB aperture.
    return 0x12000000 if spec['id'] in ('irdo-center-v1', 'ireo-outdoor-v1', 'irdo-outdoor-v1') else 0x18000000


def make_field_table(source, spec, johto=False, center=False):
    # Build packed replay records only from this user's verified virtual cartridge.
    # Shape offsets and sizes are the only model information in the catalog.
    records = []
    edits = []
    rows = spec['shapes']
    outdoor = center and spec.get('id') in OUTDOOR_IDS
    if outdoor:
        # One entry per distinct static shape. Locations, payloads and the
        # packed table are independently checked before publishing any edits.
        require(not johto and 1 <= len(rows) <= 192 and source.size == 512*1024*1024,
                'Unexpected outdoor model set')
        used = struct.unpack('<I', source.read(0x80, 4))[0]
        require(used == spec['used_size'] and 0x00400000 < used <= center_table_address(spec),
                'Outdoor cartridge layout')
        lo, hi, limit, count = 0x00400000, used, 12288, spec['edit_count']
        require(0 < count <= 4096, 'Too many model edits')
    elif center:
        require(not johto and len(rows) == 27 and source.size == 512*1024*1024, 'Unexpected Center model set')
        used = struct.unpack('<I', source.read(0x80, 4))[0]
        require(used == spec.get('used_size', 0x117dd400) and 0x00400000 < used <= center_table_address(spec),
                'Center cartridge layout')
        lo, hi, limit, count = 0x00400000, used, 8192, 54
    elif johto:
        require(len(rows) == 41 and source.size == 128*1024*1024, 'Unexpected Johto model set')
        lo, hi, limit, count = 0x00e60000, 0x07000000, 8000, 162
    else:
        require(len(rows) == 97 and source.size == 256*1024*1024, 'Unexpected model set')
        lo, hi, limit, count = 0x04000000, 0x0c400000, 4608, 884
    for index, (size, digest, spans) in enumerate(rows):
        require(256 <= size <= limit and not size % 4 and 0 < len(spans) <= 160, 'Shape length')
        original = source.read(spans[0][1], size)
        require(hashlib.sha256(original).hexdigest() == digest, 'Unknown shape data')
        for shape, addr in spans:
            require(lo <= shape < addr and addr + size < hi and (shape | addr) & 3 == 0, 'Invalid model area')
            info = source.read(shape, 16)
            require(struct.unpack_from('<HH', info) == (0, 16) and
                    struct.unpack_from('<II', info, 8) == (addr-shape, size) and
                    source.read(addr, size) == original, 'Different shape descriptor or stream')
            edits.append((shape+12, struct.pack('<I', 8)))
            edits.append((addr, struct.pack('<II', 0x20, 0xd549a500 | index)))
        words = struct.unpack('<%dI' % (size//4), original)
        i = 0
        flat = []
        inside = False
        while i < len(words):
            group = words[i]
            i += 1
            if not group:
                flat.append((0,0))
            for code in group.to_bytes(4, 'little'):
                if not code:
                    continue
                require(code in (0x40,0x41) or 0x21 <= code <= 0x28 or
                        (center and code == 0x20 and i < len(words) and words[i] <= 0x7fff), 'Unexpected state command')
                if code == 0x40:
                    require(not inside and i < len(words) and words[i] <= 3, 'Bad primitive')
                    inside = True
                require(inside, 'Not in primitive')
                if code == 0x41:
                    flat.append((code,0))
                    inside = False
                else:
                    for unused in range(2 if code == 0x23 else 1):
                        require(i < len(words), 'Incomplete vertex')
                        flat.append((code, words[i]))
                        i += 1
        require(not inside and 0 < len(flat) <= (2560 if outdoor else 1400), 'Bad primitive boundary')
        data = bytearray()
        j = 0
        while j+3 <= len(flat):
            (a,x),(b,y),(c,z) = flat[j:j+3]
            data.extend(struct.pack('<4I', 9 | (a<<8) | (b<<16) | (c<<24), x,y,z))
            j += 3
        for tag, arg in flat[j:]:
            data.extend(struct.pack('<4I', 1 | (tag<<8), 0, arg, 0))
        records.append(struct.pack('<I', len(data)//16) + data)
    payload = b''.join(records)
    table = struct.pack('<4I', 0x314c4755, len(rows), len(payload), zlib.crc32(payload)) + payload
    base = center_table_address(spec) if center else 0x07f00000 if johto else 0x0d000000
    require(len(table) <= (320 if outdoor else 128)*1024 and len(edits)==count and
            source.read(base,len(table)) == b'\xff'*len(table), 'Missing cartridge padding')
    return table, edits


def field_image(source, spec, center=False):
    table, edits = make_field_table(source, spec, center=center)
    require(hashlib.sha256(table).hexdigest() == spec['table_sha256'], 'Different table')
    image = VirtualRom(source, source.size)
    image.add(center_table_address(spec) if center else 0x0d000000, table)
    for address, replacement in edits:
        image.add(address, replacement)
    return image.finish()


def decode_arm9(raw, manifest):
    # Only called after the ROM and ARM9 have passed the catalog hashes.
    # Keep the portable reader available to older kits and desktop tests.
    if (manifest.get('delivery') == 'relocated_arm9' and
            manifest.get('game_code') in ('AMCE', 'AMCP', 'AMCJ', 'AMCK')):
        import subprocess
        host = Path(__file__).resolve().parents[1] / 'nds_standalone_host'
        try:
            return subprocess.run([str(host), '--expand-kart-arm9'], input=raw,
                                  stdout=subprocess.PIPE, check=True, timeout=5).stdout
        except (OSError, subprocess.SubprocessError):
            pass
    return codeCompression.decompress(raw)


def assemble(source, manifest, patch_ids=(), progress=lambda n: None):
    requested = set(patch_ids)
    report = {'state': 'unchanged', 'requested': sorted(requested), 'applied': [], 'reason': None}

    def original(reason):
        report.update(state='skipped' if requested else 'unchanged', reason=reason, applied=[])
        return VirtualRom(source, source.size).finish(), report

    if not requested:
        return original('No patch enabled')
    try:
        require(manifest['schema_version'] == 1, 'Unknown manifest schema')
        if manifest.get('atomic_selection', False):
            require(requested == {patch['id'] for patch in manifest['patches']},
                    'This profile requires its complete patch set')
        header = source.read(0, 512)
        require(manifest['header_bytes'] == 352, 'Unsupported identity header extent')
        require(hashlib.sha1(header[:352]).hexdigest() == manifest['header_sha1'], 'Header identity differs')
        require(source.sha256(progress) == manifest['rom_sha256'], 'Cartridge identity differs')
        offset, entry, address, length = struct.unpack_from('<4I', header, 0x20)
        raw = source.read(offset, length)
        require(hashlib.sha256(raw).hexdigest() == manifest['arm9_sha256'], 'ARM9 identity differs')
        registry = {'version': 1, 'profiles': [{'game_code': manifest['game_code'],
                    'revision': manifest['revision'], 'arm9_crc32': manifest['arm9_crc32']}]}
        require(select_profile(registry, header, raw) is not None, 'Game/revision/ARM9 profile differs')
        if manifest.get('delivery') in ('aspertia_shapes_v1', 'aspertia_outdoor_v1'):
            specs = manifest['patches']
            require(len(specs) == 1 and requested == {specs[0]['id']} and
                    center_identity(manifest, requested), 'Center identity')
            image = field_image(source, specs[0], center=True)
            report.update(state='applied_to_virtual_image',
                          applied=[dict(id=specs[0]['id'], shapes=len(specs[0]['shapes']))])
            return image, report
        if manifest.get('delivery') == 'unova_shapes_v1':
            specs = manifest['patches']
            require(len(specs) == 1 and requested == {specs[0]['id']} and
                    manifest['game_code'] in UNOVA_CODES and manifest['revision'] == 0 and
                    requested == {manifest['game_code'].lower() + '-field-lists-v1'}, 'Field identity')
            image = field_image(source, specs[0])
            report.update(state='applied_to_virtual_image', applied=[dict(id=specs[0]['id'], shapes=97)])
            return image, report
        if manifest.get('delivery') == 'native_movie_color':
            # Relocating ARM9 for the converter must carry the qualified gameplay
            # edits into that same image. The original movie streams stay intact.
            specs = manifest['patches']
            require(requested == {p['id'] for p in specs} and all(
                p['target'] == 'arm9.bin/main_loaded' and p['mode'] == 'arm' and
                p['cpu'] == 'arm9' and not p.get('hook') and not p.get('scratch_bytes')
                for p in specs), 'Expected the complete ARM9 gameplay patch set')
            edits = [dict(pc=int(p['addr'], 16), overlay=None, before=p['expect'],
                          after=p['replace']) for p in specs]
            movie = manifest['movie_color']
            profile = dict(movie, source_sha256=manifest['rom_sha256'], output_size=source.size,
                           movies=[], overlays=[], code_patches=edits + [movie['converter_branch']])
            image = assemble_movie(source, profile, progress=progress)
            report.update(state='applied_to_virtual_image', movie_color=True, applied=[
                dict(id=p['id'], address=e['pc'], bytes=len(e['after']) // 2)
                for p, e in zip(specs, edits)])
            return image, report
        if manifest.get('delivery') == 'extend_itcm':
            recipes = manifest['patches']
            require(len(recipes) == 1 and requested == {recipes[0]['id']}, 'Incomplete ITCM patch set')
            image = extend_itcm(source, header, raw, recipes[0])
            report.update(state='applied_to_virtual_image', applied=[dict(id=recipes[0]['id'])])
            return image, report
        if manifest.get('delivery') in ('qualified_arm9_blz', 'relocated_arm9'):
            recipe = manifest['patches'][0]
            require(len(manifest['patches']) == 1 and requested == {recipe['id']}, 'Incomplete BLZ profile')
            decoded = bytearray(decode_arm9(raw, manifest))
            for edit in recipe['edits']:
                at = edit['offset']
                old, new = bytes.fromhex(edit['before']), bytes.fromhex(edit['after'])
                require(len(old) == len(new) and 0 <= at <= len(decoded)-len(old)
                        and decoded[at:at+len(old)] == old, 'Original decoded instructions differ')
                decoded[at:at+len(old)] = new
            settings = recipe['settings_word']
            require(0 <= settings <= len(decoded) - 4 and
                    struct.unpack_from('<I', decoded, settings)[0] == address + length,
                    'Module settings differ')
            if manifest['delivery'] == 'relocated_arm9':
                # The SDK loader receives the expanded image and skips its boot-time decompressor.
                struct.pack_into('<I', decoded, settings, 0)
                require(hashlib.sha256(decoded).hexdigest() == recipe['output_sha256'],
                        'Expanded ARM9 differs')
                used = struct.unpack_from('<I', header, 0x80)[0]
                dest = (used + 4095) & ~4095
                end = (dest + len(decoded) + 511) & ~511
                require(used >= offset + length and end <= source.size and
                        source.read(dest, end - dest) == b'\xff' * (end - dest),
                        'No reserved cartridge space for the expanded ARM9')
                changed = bytearray(header)
                struct.pack_into('<I', changed, 0x20, dest)
                struct.pack_into('<I', changed, 0x2c, len(decoded))
                struct.pack_into('<I', changed, 0x80, end)
                struct.pack_into('<H', changed, 0x15e, _common.crc16(changed[:0x15e]))
                image = VirtualRom(source, source.size)
                image.add(0, changed)
                image.add(dest, decoded)
                report.update(state='applied_to_virtual_image', applied=[dict(
                    id=recipe['id'], bytes=sum(len(edit['after']) // 2 for edit in recipe['edits']))])
                return image.finish(), report
            encoded = replace_blz_windows(raw, decoded, recipe['windows'])
            require(8 <= len(encoded) <= length and len(encoded) == recipe['stored_size'], 'Rebuilt ARM9 does not fit')
            struct.pack_into('<I',encoded,settings,address+len(encoded))
            struct.pack_into('<I',decoded,settings,address+len(encoded))
            require(codeCompression.decompress(bytes(encoded)) == decoded, 'Unexpected decoded instruction changes')
            changed = bytes(encoded).ljust(length, b'\0')
            require(hashlib.sha256(changed).hexdigest() == recipe['output_sha256'], 'Rebuilt ARM9 differs')
            image = VirtualRom(source, source.size)
            image.add(offset, changed)
            if 'title_model' in recipe:
                install_title_model(image, source, header, recipe['title_model'])
            image.finish()
            report.update(state='applied_to_virtual_image',applied=[dict(id=recipe['id'],bytes=length)])
            return image, report
        if manifest.get('delivery') is not None:
            return append_decoded_overlays(source, header, manifest, requested, report)
        require(codeCompression.decompress(raw) == raw, 'Compressed ARM9 is unsupported by this byte-patch path')
        arm = code.MainCodeFile(raw, address)
        main = arm.sections[0]
        require(main.implicit and main.ramAddress == address and bytes(main.data) == raw[:len(main.data)],
                'Initial main-code mapping differs')
        patches = {p['id']: p for p in manifest['patches']}
        require(len(patches) == len(manifest['patches']), 'Duplicate patch IDs')
        require(requested <= patches.keys(), 'Unknown patch ID')
        image = VirtualRom(source, source.size)
        data_guards = []
        overlay_files = {}
        arm7_sections = {}
        for patch_id in sorted(requested):
            patch = patches[patch_id]
            arm7 = patch['cpu'] == 'arm7' and isinstance(patch['target'], str) and patch['target'].startswith('arm7.bin/autoload:')
            require(arm7 or (patch['cpu'] == 'arm9' and patch['target'] in ('arm9.bin/main_loaded', 'arm9.overlay')),
                    'Unsupported CPU/target')
            require(patch.get('hook') is None and patch.get('scratch_bytes', 0) == 0,
                    'Hook or scratch requires a separately qualified mechanism')
            overlay = None
            if arm7:
                require(patch.get('overlay') is None, 'Overlay ID on ARM7 autoload target')
                loaded = read_arm7_autoload(source, header, manifest, patch['target'])
                require(offset+length <= loaded['image_offset'] or
                        loaded['image_offset']+len(loaded['raw']) <= offset, 'CPU source images overlap')
                require(int(patch['section_base'], 0) == loaded['base'] and
                        type(patch['section_bss_bytes']) is int and patch['section_bss_bytes'] == loaded['bss'] and
                        hashlib.sha256(loaded['data']).hexdigest() == patch['section_sha256'],
                        'ARM7 section identity differs')
                region, base, cartridge = loaded['data'], loaded['base'], loaded['file_offset']
                arm7_sections[loaded['index']] = loaded
            elif patch['target'] == 'arm9.overlay':
                overlay = read_overlay(source, header, patch['overlay'], int(patch['overlay_ram'], 0))
                info = overlay['info']
                require(type(patch['overlay_file_id']) is int and info[6] == patch['overlay_file_id'],
                        'Overlay file identity differs')
                require(info[7] == 0 and overlay['decoded'] == overlay['stored'],
                        'Compressed or flagged overlay is unsupported by this byte-patch path')
                require(hashlib.sha256(overlay['decoded']).hexdigest() == patch['overlay_sha256'],
                        'Overlay content identity differs')
                region, base, cartridge = overlay['decoded'], info[1], overlay['file_offset']
                require(0x02000000 <= base < base + len(region) <= 0x02400000,
                        'Overlay code is outside canonical ARM9 main RAM')
                overlay_files[info[0]] = (overlay, patch['overlay_sha256'])
            else:
                require(patch.get('overlay') is None, 'Overlay ID on initial main target')
                region, base, cartridge = raw[:len(main.data)], address, offset
            mode = patch['mode']
            require(mode in ('arm', 'thumb'), 'Unknown instruction mode')
            at = int(patch['addr'], 0)
            before, after = bytes.fromhex(patch['expect']), bytes.fromhex(patch['replace'])
            alignment = 4 if mode == 'arm' else 2
            require(at % alignment == 0 and len(before) % alignment == 0, 'Unaligned instruction patch')
            require(8 <= len(before) <= 4096 and len(before) == len(after), 'Invalid same-size patch extent')
            require(base <= at and at + len(before) <= base + len(region), 'Patch is outside declared code')
            require(region[at-base:at-base+len(before)] == before, 'Original instruction bytes differ')
            for data_guard in patch.get('data_guards', []):
                guard_at = int(data_guard['addr'], 0)
                guard_bytes = bytes.fromhex(data_guard['expect'])
                require(0 < len(guard_bytes) <= 4096 and base <= guard_at and
                        guard_at + len(guard_bytes) <= base + len(region),
                        'Data invariant is outside declared code/data')
                require(region[guard_at-base:guard_at-base+len(guard_bytes)] == guard_bytes,
                        'Original data invariant differs')
                data_guards.append((cartridge + guard_at - base, guard_bytes))
            if overlay is None and not arm7:
                guard = dict(address=at, guard_bytes=min(16, len(before)), phase='main_loaded',
                             guard_sha256=hashlib.sha256(before[:min(16, len(before))]).hexdigest())
                ok, reason = verify_target(guard, lambda a, n: raw[a-address:a-address+n])
                require(ok, reason)
            image.add(cartridge + at - base, after)
            report['applied'].append(dict(id=patch_id, address=at, cartridge_offset=cartridge+at-base,
                                          bytes=len(after), original_sha256=hashlib.sha256(before).hexdigest(),
                                          replacement_sha256=hashlib.sha256(after).hexdigest()))
        image.finish()
        for guard_offset, guard_bytes in data_guards:
            require(b''.join(image.blocks(guard_offset, guard_offset + len(guard_bytes))) == guard_bytes,
                    'Selected patch changes a protected data invariant')
        require(b''.join(image.blocks(0, 512)) == header, 'Header changed')
        if arm7_sections:
            report['arm7_autoloads'] = []
            for index, loaded in sorted(arm7_sections.items()):
                first = loaded['image_offset']
                for lo, hi in ((0, loaded['prefix_bytes']), (loaded['table_offset'], len(loaded['raw']))):
                    require(b''.join(image.blocks(first+lo, first+hi)) == loaded['raw'][lo:hi],
                            'ARM7 boot prefix or autoload metadata changed')
                output = b''.join(image.blocks(loaded['file_offset'], loaded['file_offset']+loaded['size']))
                report['arm7_autoloads'].append(dict(index=index, ram=loaded['base'], bytes=loaded['size'],
                    bss_bytes=loaded['bss'], cartridge_offset=loaded['file_offset'],
                    code_settings_offset=loaded['settings_offset'],
                    original_sha256=hashlib.sha256(loaded['data']).hexdigest(),
                    output_sha256=hashlib.sha256(output).hexdigest(),
                    delivery='unchanged-layout ARM7 autoload source; runtime qualification required'))
        if overlay_files:
            fat, fat_size = struct.unpack_from('<II', header, 0x48)
            oe, osize = struct.unpack_from('<II', header, 0x50)
            for first, length in ((fat, fat_size), (oe, osize)):
                require(b''.join(image.blocks(first, first + length)) == source.read(first, length),
                        'Overlay delivery metadata changed')
            report['overlays'] = []
            for overlay_id, (loaded, original_hash) in sorted(overlay_files.items()):
                first, length = loaded['file_offset'], len(loaded['stored'])
                output = b''.join(image.blocks(first, first + length))
                report['overlays'].append(dict(id=overlay_id, file_id=loaded['info'][6],
                    ram=loaded['info'][1], bytes=length, original_sha256=original_hash,
                    output_sha256=hashlib.sha256(output).hexdigest(),
                    delivery='unchanged-layout uncompressed overlay file'))
        report['state'] = 'applied_to_virtual_image'
        return image, report
    except (ValueError, KeyError, TypeError, IndexError, struct.error) as error:
        return original(str(error))


SELECTION_KEYS = ('NDS_GUEST_PATCH_MANIFEST', 'NDS_GUEST_PATCH_SHA256', 'NDS_GUEST_PATCH_IDS')


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Duplicate JSON key')
        result[key] = value
    return result


def catalog_selection(source, catalog):
    """Select one embedded manifest; its complete admission still runs below.

    The outer file pin covers every manifest and explicit patch selection.
    Validate all entries before selecting, including ambiguity and unknown IDs.
    Header matching only routes admission; it never substitutes for ROM hashes.
    """
    require(type(catalog.get('catalog_version')) is int and catalog['catalog_version'] == 1 and
            set(catalog) == {'catalog_version', 'entries'}, 'Unknown guest catalog schema')
    entries = catalog['entries']
    require(isinstance(entries, list) and 1 <= len(entries) <= 80, 'Invalid guest catalog entries')
    seen = set(); matches = []
    header = source.read(0, 512)
    identity = (header[12:16].decode('ascii', errors='replace'), header[30],
                hashlib.sha1(header[:352]).hexdigest())
    for entry in entries:
        require(isinstance(entry, dict) and set(entry) == {'manifest', 'patch_ids'},
                'Invalid guest catalog entry')
        manifest, ids = entry['manifest'], entry['patch_ids']
        require(isinstance(manifest, dict) and type(manifest.get('schema_version')) is int and
                manifest['schema_version'] == 1 and manifest.get('header_bytes') == 352,
                'Invalid catalog manifest schema')
        game, revision, digest = (manifest[key] for key in ('game_code', 'revision', 'header_sha1'))
        require(isinstance(game, str) and len(game) == 4 and game.isascii() and
                type(revision) is int and 0 <= revision <= 255 and
                isinstance(digest, str) and len(digest) == 40 and
                all(c in '0123456789abcdef' for c in digest), 'Invalid catalog identity')
        for name, length in [('rom_sha256', 64), ('arm9_sha256', 64), ('arm9_crc32', 8)]:
            value = manifest[name]
            require(isinstance(value, str) and len(value) == length and
                    all(c in '0123456789abcdef' for c in value), 'Invalid catalog hash')
        key = (game, revision, digest, manifest['rom_sha256'])
        require(key not in seen, 'Ambiguous catalog identity'); seen.add(key)
        require(isinstance(ids, list) and ids and
                all(isinstance(p, str) and p and p.strip() == p and ',' not in p and p != '@catalog'
                    for p in ids) and len(ids) == len(set(ids)), 'Invalid catalog patch selection')
        patches = manifest['patches']
        require(isinstance(patches, list) and all(isinstance(p, dict) and
                isinstance(p.get('id'), str) for p in patches), 'Invalid catalog patch definitions')
        defined = [p['id'] for p in patches]
        require(len(defined) == len(set(defined)) and set(ids) <= set(defined),
                'Duplicate or unknown catalog patch IDs')
        if key[:3] == identity:
            matches.append((manifest, ids))
    # Reissues may retain the retail header and ARM9. Resolve them by the
    # complete cartridge identity, never catalog order or a relaxed byte guard.
    if len(matches) > 1:
        rom_digest = source.sha256()
        matches = [item for item in matches if item[0]['rom_sha256'] == rom_digest]
    selected = matches[0] if len(matches) == 1 else None
    require(selected is not None, 'No matching guest catalog identity')
    return selected


def select_environment(source, environment):
    """Authenticate the selected manifest and resolve its cartridge entry."""
    path, expected, selection = (environment.get(key, '') for key in SELECTION_KEYS)
    require(path and expected and selection, 'Incomplete guest patch selection')
    require(len(expected) == 64 and all(c in '0123456789abcdef' for c in expected),
            'Invalid guest manifest SHA256')
    patches = selection.split(',')
    require(all(p and p.strip() == p for p in patches) and len(patches) == len(set(patches)),
            'Invalid or duplicate guest patch IDs')
    with Path(path).open('rb') as stream:
        raw = stream.read(1024*1024+1)
    require(len(raw) <= 1024*1024, 'Guest manifest is too large')
    require(hashlib.sha256(raw).hexdigest() == expected, 'Guest manifest identity differs')
    manifest = json.loads(raw, object_pairs_hook=unique_object)
    require(isinstance(manifest, dict), 'Guest manifest must be an object')
    catalog = 'catalog_version' in manifest
    require(catalog == (selection == '@catalog'), 'Catalog requires explicit @catalog selection')
    if catalog:
        manifest, patches = catalog_selection(source, manifest)
    return manifest, patches, expected, catalog


def from_environment(source, environment, progress=lambda n: None):
    try:
        manifest, patches, expected, catalog = select_environment(source, environment)
        image, report = assemble(source, manifest, patches, progress)
        report['manifest_sha256'] = expected
        if catalog:
            report['catalog_version'] = 1
            report['selected_identity'] = {key: manifest[key] for key in
                ('game_code', 'revision', 'header_sha1')}
        return image, report
    except (ValueError, KeyError, TypeError, IndexError, struct.error, OSError) as error:
        return VirtualRom(source, source.size).finish(), dict(
            state='skipped', requested=[], applied=[], reason=str(error))
