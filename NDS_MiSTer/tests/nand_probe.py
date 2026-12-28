# SPDX-License-Identifier: GPL-3.0-or-later
"""Build two disposable NAND cartridge tests using the in-tree ARM assembler."""
import hashlib
from pathlib import Path
import struct
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
from auto_probe import assemble


def crc16(data):
    crc = 0xffff
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0xa001 if crc & 1 else 0)
    return crc


def main():
    out = ROOT / 'build' / 'nand-probes'
    out.mkdir(parents=True, exist_ok=True)
    body = assemble(ROOT / 'tests/controller/nand_probe.s', out / 'nand_probe.o')
    assert 0 < len(body) <= 0x800 and not len(body) % 4
    cart = bytearray(0x9000)
    cart[:12] = b'NANDPROBE   '
    cart[0x14] = 10
    struct.pack_into('<8I', cart, 0x20, 0x8000, 0x02000400, 0x02000400, len(body),
                     0x8800, 0x03800400, 0x03800400, 8)
    struct.pack_into('<II', cart, 0x80, len(cart), 0x200)
    struct.pack_into('<HH', cart, 0x94, 0x350, 0x350)
    cart[0x8000:0x8000 + len(body)] = body
    struct.pack_into('<II', cart, 0x8800, 0xe321f09f, 0xeafffffe)
    cart.extend(b'\xff' * ((128 << 20) - len(cart)))
    for size, code in ((8, b'UXBP'), (16, b'UORE')):
        cart[12:16] = code
        struct.pack_into('<H', cart, 0x15e, crc16(cart[:0x15e]))
        path = out / f'NDS_NANDProbe_{size}M.nds'
        path.write_bytes(cart)
        save = bytearray(b'\xff' * (size << 20))
        for page, offset in enumerate((0x100000, len(save) - 0x20800)):
            for i in range(512):
                struct.pack_into('<I', save, offset + i*4, 0xa5c36987 ^ i*0x10001 ^ page*0x19283746)
        print(f'{path.name}   expected save SHA-256 {hashlib.sha256(save).hexdigest()}')


if __name__ == '__main__':
    main()
