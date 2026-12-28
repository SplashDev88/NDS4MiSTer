"""Build optional open BIOS images and direct-boot settings for GuardianDS."""
from pathlib import Path
import re
from nitro_firmware import build_firmware
from prepare_bios import with_vector

root = Path(__file__).resolve().parents[1]
out = root/'build/free_boot'
out.mkdir(exist_ok=True, parents=True)
data = (root/'vendor/FreeBIOS/ntr.h').read_text()
for slot, cpu, size, used in [(0,9,4096,1876), (1,7,16384,8240)]:
    blob = data.split(f'bios_ntr_arm{cpu}[] = {{',1)[1].split('}',1)[0]
    code = bytes(int(b,16) for b in re.findall('0x([a-fA-F0-9]{2})',blob))
    if len(code) != used:
        raise ValueError(f'Unexpected FreeBIOS image length for ARM{cpu}')
    # The Pocket cache service installs these exception branches before boot
    # (sw/scpu/cache.c). Here the packaged files already contain the branches.
    # The two FPGA CPUs run the handlers at 0xFFFF4000 and 0x0000E000.
    (out/f'boot{slot}.rom').write_bytes(with_vector(code.ljust(size,b'\0'),cpu))
handler = (root/'vendor/GuardianSoul/sw/savestate/ss.bin').read_bytes()
if len(handler)!=16384:
    raise ValueError('Unexpected state handler length')
(out/'boot3.rom').write_bytes(handler)

(out/'boot2.rom').write_bytes(build_firmware())
