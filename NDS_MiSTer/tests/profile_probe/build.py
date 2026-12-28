# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a disposable DS image for testing generated profile persistence."""
import hashlib
from pathlib import Path
import struct
import sys

source = Path(__file__).resolve().parent
root = source.parents[1]
sys.path.insert(0, str(root / "scripts"))
from auto_probe import assemble
from nitro_firmware import build_firmware
from settings_disk import new_image

out = root / "build/profile-probe"
out.mkdir(parents=True, exist_ok=True)
arm9 = assemble(source / "arm9.s", out / "arm9.o")
arm7 = assemble(source / "arm7.s", out / "arm7.o")
# Two exact reference records follow the ARM7 code. The boot copy must
# match all bytes, including the unmodified calibration and language flags.
initial = build_firmware()[0x1fe00:0x1fe70]
edited = bytearray(initial)
edited[2:5] = bytes([9, 6, 17])
edited[6:26] = "NDSFPGA".encode("utf-16le").ljust(20, b"\0")
edited[26:28] = bytes([7, 0])
edited[100] = (edited[100] & 0xf8) | 2
arm7 += initial + edited
assert len(arm9) <= 512 and len(arm7) <= 3072
image = bytearray(4096)
image[:16] = b"PROFILEPROBE0PR2"
struct.pack_into("<8I", image, 32, 512, 0x02000400, 0x02000400, len(arm9),
                 1024, 0x03800400, 0x03800400, len(arm7))
image[512:512+len(arm9)] = arm9
image[1024:1024+len(arm7)] = arm7
rom = out / "ProfileProbe.nds"
rom.write_bytes(image)
template = out / "boot1.vhd"
if not template.exists():
    with template.open("xb") as f:
        f.write(new_image())
if template.read_bytes() != new_image():
    raise SystemExit("Unexpected settings file. Refusing to overwrite.")
for f in (rom, template):
    print(hashlib.sha256(f.read_bytes()).hexdigest(), f.relative_to(root))
