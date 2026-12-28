"""Import the synthesis subset of a local GuardianSoul v0.6.0 checkout."""
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
if (root / "vendor/GuardianSoul/rtl").exists():
    sys.exit("Import requires an empty staging tree. An import would overwrite the port's modified RTL.")
source = Path(sys.argv[1]).resolve()
if subprocess.check_output(['git', '-C', source, 'rev-parse', 'HEAD'], text=True).strip() != 'c26752804b66c9aaed18e8001d91191139a29ad4':
    sys.exit("Expected GuardianSoul v0.6.0")
script = (source/'scripts/build_ds.sh').read_text()
files = re.findall(r'[a-z0-9_]+/\w+\.sv', script[script.index('for f in arm/'):].split('; do', 1)[0])
files += ['pocket/nds_' + s + '.sv' for s in ['cdc','sdram_bus','sdram_mc','x2b','ss','audio_interp']]
out = root/'vendor/GuardianSoul/rtl'
for f in files:
    (out/f).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source/'rtl'/f, out/f)
# always @* misses time zero in Icarus when the Gray pointer starts at
# zero, leaving the write count unknown until the first pop. The logic
# stays combinational. Keep this local edit reproducible on re-import.
cdc = out/'pocket/nds_cdc.sv'
cdc.write_text(cdc.read_text().replace(
    '    always @* begin\n        pbin_w[A]',
    '    // Also decode the initial pointer before the first pop in four-state simulation.\n'
    '    always_comb begin\n        pbin_w[A]'))
(root/'guardian.f').write_text(''.join(f'vendor/GuardianSoul/rtl/{name}\n' for name in files))

# Preserve the release parameters. Replace the APF services and boot mechanism.
params = subprocess.check_output([sys.executable, source/'tools/ds/pocket_params.py',
    'PWR_RESTART=0', 'SHELL_CPU=0', 'FW_BOOT=0', 'BOOT_SRAM=0', 'CHEATS=0', 'GBA_CART=0', 'GBA_SLOT=0'], text=True)
knobs = dict(DS_SOUND="SOUND", DS_3D="GPU3D", DS_FAST="CPU_FAST", DS_A7C="ARM7_CACHE", DS_USORT="GX_USORT")
settings = {}
for line in params.splitlines():
    key, value = line.split('=',1)
    if key in knobs:
        settings[knobs[key]] = value
    if key == 'DS_G':
        for arg in shlex.split(value):
            name, setting = arg[2:].split('=',1)
            settings[name] = setting
settings['SS_BOOT'] = '0'  # Require the DS to accept a state before reporting success.
header = '// Generated from the v0.6.0 Pocket nds_top instance by scripts/import_rtl.py.\n'
(root/'rtl/profile.svh').write_text(header + ''.join(f'    .{k}({v}),\n' for k, v in sorted(settings.items())))

from platform_patch import patch as apply_platform_ports
from graphics_patch import patch as apply_graphics_options
from sdram_patch import patch as apply_sdram_ranks
apply_platform_ports(out)
apply_graphics_options(out)
apply_sdram_ranks(out)
