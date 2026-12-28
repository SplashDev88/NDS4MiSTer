"""Convert the upstream direct-boot program to Quartus and simulator images."""
import struct
from pathlib import Path

root = Path(__file__).resolve().parents[1]
image = (root/'vendor/GuardianSoul/sw/boot/bootrom.bin').read_bytes()
# The Pocket image calls its optional cheat loader in external SRAM.
# Equivalent to changing the BL at label 7 in boot9.s to "mov r0,r0".
if image[0x360:0x364] != bytes.fromhex("a6fbffeb"):
    raise ValueError("unexpected boot9 hook, check upstream revision")
image = image[:0x360] + bytes.fromhex("0000a0e1") + image[0x364:]
words = struct.unpack('<2048I', image.ljust(8192, b'\0'))
(root/'bootrom.mif').write_text('DEPTH = 2048;\nWIDTH = 32;\nADDRESS_RADIX = HEX;\nDATA_RADIX = HEX;\nCONTENT\nBEGIN\n'
    + ''.join(f'{i:03X} : {w:08X};\n' for i,w in enumerate(words)) + 'END;\n')
(root/'bootrom.hex').write_text(''.join(f'{w:08x}\n' for w in words))
