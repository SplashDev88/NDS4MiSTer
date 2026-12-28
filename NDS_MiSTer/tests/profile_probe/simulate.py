# SPDX-License-Identifier: GPL-3.0-or-later
"""Connect the standalone game bench to the actual settings and SPI bridge."""
from pathlib import Path
import os
import subprocess

root = Path(__file__).resolve().parents[2]
os.chdir(root)
out = Path("build/profile-probe")
out.mkdir(parents=True, exist_ok=True)
tb = Path("tests/tb_core.sv").read_text()
start = tb.index("        .ds_calendar(")
end = tb.index(".nand_changed_addr()", start)
tb = tb[:start] + tb[end:]  # use the ports from the profile bridge via .*
start = tb.index('    `include "tests/game.svh"')
tb = tb[:start] + Path("tests/game.svh").read_text().split("endtask")[0] + "endtask\n" + \
    '    `include "tests/profile_probe/sim.svh"\n`endif\nendmodule\n`default_nettype wire\n'
(out / "tb_probe.sv").write_text(tb)
args = [os.getenv("VERILATOR", "verilator"), "--binary", "--timing", "--assert",
        "--x-initial", "0", "-j", os.getenv("JOBS", "4"), "--top-module", "tb_core",
        "-GDIRTY=0", "-DGAME_TEST", "--Mdir", str(out / "sim"),
        "-Wno-fatal", "-Wno-PINMISSING", "-Wno-TIMESCALEMOD", "-f", "guardian.f"]
with (out / "compile.log").open("w") as log:
    subprocess.run([*args, *map(str, sorted(Path("rtl").glob("guardian_*.sv"))),
                    "tests/altddio_out.sv", "tests/sdram_chip_model.sv",
                    out / "tb_probe.sv"], stdout=log, stderr=log, check=True)
subprocess.run([out / "sim/Vtb_core"], check=True)
subprocess.run([out / "sim/Vtb_core", "+restore"], check=True)
