"""Check the compiled DS hierarchy and the release parameters used for simulation."""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
prefix = root/"output_files"/"GuardianDS"
summary = prefix.with_suffix(".map.summary").read_text()
report = prefix.with_suffix(".map.rpt").read_text(errors="replace")
profile = (root/"rtl/profile.svh").read_text()
if "Status : Successful" not in summary or "Top-level Entity Name : sys_top" not in summary:
    raise SystemExit("Missing successful MiSTer synthesis")
for name, expected in dict(SOUND=1, GPU3D=1, G2D_CAPTURE=1, G2D_THASH=5, G2D_MOSAIC=1, SND_CAPTURE=1,
                            ARM7_CACHE=1, A9_ITCLK=1, G3D_PUMP=1, GX_RF_PUMP=1, DMA_PAIR=1,
                            G3D_RING=1, BOOT_SRAM=0, RTC_FW=0, CPU_FAST=0, KEY1=0).items():
    if f".{name}({expected})," not in profile:
        raise SystemExit(f"Unexpected parameter {name}")
if not re.search(r";\s*G2D_THASH\s*;\s*5\s*;",report):
    raise SystemExit("The synthesized BG cache mapping does not match the port")
print("Synthesis hierarchy                   ALUTs   Registers   Block bits   DSP")
for entity in ["guardian_core:console", "arm9_core:g_a9c.u_core9", "arm7_ds:g_a7ds.u_a7",
               "nds_fabric:u_fab","sys_dma:u_dma","nds_cart:u_cart","nds_rtc:g_rtc.u_rtc",
               "nds_spi:u_spi","gpu2d:u_gpu2d","gpu3d_geom:u_geom","gpu3d_raster:u_raster",
               "sound:g_snd.u_snd","guardian_audio:audio","nds_audio_polyphase_fir:fir","guardian_ddram:ddr","guardian_fram:fast_ram",
               "guardian_sdram:sdr","guardian_cart_map:cartridge_map","nds_sdram_xport:x_cart","guardian_loader:loader","guardian_display:video",
               "guardian_video:analog_video","guardian_framebuffer:framebuffer","guardian_state:states",
               "guardian_overlay:overlay","guardian_load_blank:load_blank",
               "guardian_footer:footer","guardian_startup:open_menu","guardian_input:controls","guardian_save:saves",
               "nds_cart_nand:u_nand","guardian_storage:storage","guardian_profile:settings",
               "guardian_calendar:calendar","guardian_identity:identity"]:
    row = re.search(r'^; +\|' + re.escape(entity) + r'\| *; (.*)$', report, re.M)
    if not row:
        raise SystemExit(f"No synthesized entity {entity}")
    aluts, regs, bits, dsps = [int(f.strip().split()[0].replace(",",""))
                               for f in row.group(1).split(";")[:4]]
    if not (aluts and regs):
        raise SystemExit(f"Empty logic for {entity}")
    if entity == "guardian_fram:fast_ram" and bits != 128 * 1024 * 8:
        raise SystemExit("Unexpected ARM7 block RAM size")
    print(f"{entity:<36} {aluts:6,d} {regs:11,d} {bits:12,d} {dsps:5d}")
print("PASS expected DS hardware blocks present in Quartus synthesis")
