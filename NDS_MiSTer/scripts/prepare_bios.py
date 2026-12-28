"""Prepare private copies of two DS BIOS dumps with GuardianSoul's FIQ vectors."""
import argparse
from pathlib import Path
import struct


def with_vector(data, cpu):
    # At 0x1c the ARM PC points at 0x24. The state-handler program lives
    # at 0xffff4000 on ARM9 and 0xe000 on ARM7, as in upstream sw/scpu/cache.c.
    size, target = {9: (4096, 0x4000), 7: (16384, 0xe000)}[cpu]
    if len(data) != size:
        raise ValueError(f'Expected exactly {size} bytes for ARM{cpu}')
    branch = 0xea000000 | ((target - 0x24) >> 2)
    return data[:0x1c] + struct.pack('<I', branch) + data[0x20:]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arm9", type=Path)
    parser.add_argument("arm7", type=Path)
    parser.add_argument("out", type=Path, help="a new output directory")
    args = parser.parse_args()
    images = [with_vector(path.read_bytes(), cpu)
              for path, cpu in ((args.arm9, 9), (args.arm7, 7))]
    args.out.mkdir(parents=True, exist_ok=False)
    for slot, image in enumerate(images):
        with (args.out / f'boot{slot}.rom').open("xb") as out:
            out.write(image)
