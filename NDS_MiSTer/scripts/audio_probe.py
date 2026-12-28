# SPDX-License-Identifier: GPL-3.0-or-later
"""Build a disposable two-tone DS cartridge for HDMI measurements."""
from pathlib import Path
import hashlib
import math
import struct
from auto_probe import assemble

def main():
    root = Path(__file__).resolve().parents[1]
    dest = root/'build/audio-probe'
    dest.mkdir(parents=True, exist_ok=True)
    image = bytearray(65536)
    # Two solid panels so a blank or failed boot cannot count as a test.
    screen = [0xe3a00301,0xe3a01801,0xe5801000,0xe2802a01,0xe5821000,
              0xe3a02405,0xe3a0101f,0xe5821000,0xe3a01e3e,0xe5821400,0xeafffffe]
    arm7 = assemble(root/'tests/controller/audio_probe.s',dest/'audio_probe.o')
    assert 0 < len(arm7) <= 512
    image[:16] = b'NDSAUDIO201 0AU1'
    struct.pack_into('<8I',image,32,0x200,0x02000400,0x02000400,0x1400,
                     0x1600,0x03800400,0x03800400,len(arm7))
    struct.pack_into('<11I',image,0x200,*screen)
    image[0x1600:0x1600+len(arm7)] = arm7
    for index,(cycles,peak) in enumerate([(31,9000),(438,3000)]):
        for i in range(1024):
            v = round(peak*math.sin(math.tau*cycles*i/1024))
            struct.pack_into('<h',image,0x600+index*2048+2*i,v)
    name = dest/'NDS_AudioProbe_201.nds'
    name.write_bytes(image)
    print(hashlib.sha256(image).hexdigest(),name.name)

if __name__ == '__main__':
    main()
