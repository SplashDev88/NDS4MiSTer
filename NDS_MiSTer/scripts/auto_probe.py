# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the disposable AUXSPI writeback probe. See tests/controller/auto_probe.md."""
import hashlib
from pathlib import Path
import struct
import subprocess


def assemble(source, obj):
    """Extract .text and resolve local ARM BL calls, as in controller.py."""
    subprocess.run(['clang', '-target', 'armv5te-none-eabi', '-c', source, '-o', obj],
                   check=True)
    raw = obj.read_bytes()
    assert raw[:6] == b'\x7fELF\x01\x01'
    offset, = struct.unpack_from('<I', raw, 32)
    stride, count, names = struct.unpack_from('<3H', raw, 46)
    rows = [struct.unpack_from('<10I', raw, offset+stride*i) for i in range(count)]

    def section(index):
        start, size = rows[index][4:6]
        return raw[start:start+size]

    labels = [section(names)[row[0]:].split(b'\0', 1)[0] for row in rows]
    text = labels.index(b'.text')
    code = bytearray(section(text))
    for index, row in enumerate(rows):
        if row[1] != 9 or row[7] != text:
            continue
        symbols = section(row[6])
        for location, info in struct.iter_unpack('<II', section(index)):
            assert info & 255 == 28 and code[location+3] == 0xeb
            _, value, _, _, _, segment = struct.unpack_from(
                '<IIIBBH', symbols, 16*(info >> 8))
            assert segment == text
            branch = 0xeb000000 | (((value-location-8)//4) & 0xffffff)
            struct.pack_into('<I', code, location, branch)
    return code


def main():
    root = Path(__file__).resolve().parents[1]
    out = root / 'build' / 'auto-probe'
    out.mkdir(parents=True, exist_ok=True)
    code = assemble(root / 'tests/controller/auto_probe.s', out / 'auto_probe.o')
    assert 0 < len(code) <= 0x800 and not len(code) % 4
    image = bytearray(65536)
    image[:16] = b'AUTOPROBE   0SV1'
    # The boot ROM treats an ARM9 offset below 0x4000 as a no-save cartridge.
    # Original game code 0SV1 uses its fallback 8 KiB serial EEPROM.
    struct.pack_into('<8I', image, 32, 0x8000, 0x02000400, 0x02000400, len(code),
                     0x8800, 0x03800400, 0x03800400, 8)
    image[0x8000:0x8000+len(code)] = code
    struct.pack_into('<II', image, 0x8800, 0xe321f09f, 0xeafffffe)
    files = {'NDS_AutoProbe_7D42.nds': image}
    for generation, name in enumerate(('blank.bin', 'generation1.bin', 'generation2.bin')):
        data = bytearray(b'\xff' * 8192)
        if generation:
            for sector in range(16):
                end = (sector+1)*512
                data[end-4:end] = b'NDS' + bytes([16*generation+sector])
        files[name] = data
    for name, data in files.items():
        (out / name).write_bytes(data)
        print(hashlib.sha256(data).hexdigest(), name)


if __name__ == '__main__':
    main()
