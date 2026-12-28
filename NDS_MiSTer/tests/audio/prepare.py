# SPDX-License-Identifier: GPL-3.0-or-later
"""Translate NDS4MiSTer's synthetic melonDS pre-resampler traces for the real SPU."""
from pathlib import Path
import base64
import gzip
import struct
import zlib

def prepare(path, dest):
    fmt = path.name.split('-')[2]
    data = base64.b64decode(path.read_bytes())
    if '.gz.' in path.name:
        data = gzip.decompress(data)
    magic, version, hdr, size, flags, count, crc, seed_crc, nsamp, end = struct.unpack_from('<8sHHHHIIIIQ', data)
    assert (magic, version, hdr, size, flags) == (
        {'pcm8':b'NDSRAW1','pcm16':b'NDSR161','adpcm':b'NDSADP1',
         'psg':b'NDSPSG1','noise':b'NDSNOI1'}[fmt]+b'\0',1,40,24,7)
    assert len(data)==hdr+count*size and zlib.crc32(data[hdr:])==crc
    ops, words = [], {}
    sample = 0
    for kind, flag, reserved, cycle, a, b, c in struct.iter_unpack('<BBHQIII',data[hdr:]):
        assert not reserved
        if kind == 1:
            # Power is enabled in the bench. HALTCNT belongs to the ARM7.
            if a in [0x04000304,0x04000301]:
                continue
            assert 0x04000400 <= a < 0x04000520 and cycle == sample*1024
            ops.append(f'1 {flag:x} {a-0x04000400:x} {b << (8*(a&3)):x}')
        elif kind == (3 if fmt=='psg' else 4):
            assert cycle == (sample+1)*1024 and a==sample
            # melonDS SPU::Reset schedules its first Mix with zero cycles.
            # It publishes silence without advancing channel timers. Every
            # later Mix gets 512 cycles, the equivalent of one RTL tick.
            if sample == 0:
                assert (b,c) == (0,0)
            else:
                ops.append(f'2 {sample-1:x} {b & 65535:x} {c & 65535:x}')
            sample += 1
        elif kind==3:
            assert a%4==0 and words.setdefault(a,b)==b
    assert sample==nsamp and end==nsamp*1024
    lines=[f'0 0 {addr//4:x} {data:x}' for addr,data in sorted(words.items())]
    (dest/(fmt+'.txt')).write_text('\n'.join(lines+ops)+'\n')

if __name__=='__main__':
    dest=Path('build/sound')
    dest.mkdir(exist_ok=True,parents=True)
    for path in Path(__file__).parent.glob('melonds-raw-*.b64'):
        prepare(path,dest)
