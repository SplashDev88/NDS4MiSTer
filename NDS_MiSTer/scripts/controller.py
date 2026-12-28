"""Emit a 4 KiB DS controller test with an original ARM9 game and idle ARM7."""
from pathlib import Path
import struct
import subprocess
root = Path(__file__).resolve().parents[1]
out = root/'build'
out.mkdir(exist_ok=True)
subprocess.run(['clang','-target','armv5te-none-eabi','-c',root/'tests/controller/catch.s',
                '-o',out/'catch.o'],check=True)
obj = (out/'catch.o').read_bytes()
assert obj[:6]==b'\x7fELF\x01\x01'
off, = struct.unpack_from('<I',obj,32)
stride, count, names = struct.unpack_from('<3H',obj,46)
sections = [struct.unpack_from('<10I',obj,off+i*stride) for i in range(count)]
def section(i):
    start,size = sections[i][4:6]
    return obj[start:start+size]
labels = [section(names)[row[0]:].split(b'\0',1)[0] for row in sections]
text = labels.index(b'.text')
code = bytearray(section(text))
# Resolve local ARM BL references when emitted as ELF relocations.
for idx, row in enumerate(sections):
    if row[1]!=9 or row[7]!=text:
        continue
    symbols=section(row[6])
    for loc,info in struct.iter_unpack('<II',section(idx)):
        assert info&255 == 28
        _,value,_,_,_,seg = struct.unpack_from('<IIIBBH',symbols,16*(info>>8))
        assert seg == text
        struct.pack_into('<I',code,loc,0xeb000000|(((value-loc-8)//4)&0xffffff))
assert len(code)<0x600
image = bytearray(4096)
image[:16]=b'CATCH       CTCH'
struct.pack_into('<8I',image,32,512,0x02000400,0x02000400,len(code),
                 0x800,0x03800400,0x03800400,8)
image[512:512+len(code)] = code
# ARM7 enables FIQ before idling so it can enter the state program too.
struct.pack_into('<II',image,0x800,0xe321f09f,0xeafffffe)
(out/'Catch.nds').write_bytes(image)
