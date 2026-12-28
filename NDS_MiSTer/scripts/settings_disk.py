# SPDX-License-Identifier: GPL-3.0-or-later
"""Create a fresh profile image for the stock Main second disk slot."""
from pathlib import Path
import struct


def new_image():
    header = b'NDS2PRF1' + bytes(34)
    crc = 0xffff
    for b in header:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0xa001 if crc & 1 else 0)
    return (header + struct.pack('<H', crc)).ljust(512, b'\0') * 2


if __name__ == '__main__':
    out = Path(__file__).resolve().parents[1] / 'build' / 'fresh' / 'boot1.vhd'
    out.parent.mkdir(exist_ok=True, parents=True)
    if not out.exists():
        with out.open('xb') as stream:
            stream.write(new_image())
    if out.read_bytes() != new_image():
        raise SystemExit('Refusing to replace a non-empty settings image')
