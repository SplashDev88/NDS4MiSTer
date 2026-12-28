// The integrated DS system (docs/phase2-integration.md): both CPUs, the
// system blocks, memories, VRAM banks, display and 2D engine, card, SPI,
// RTC and the boot program, on one clock (clk = 67.03 MHz = 2 x the DS bus
// clock). The Pocket shell (rtl/pocket/core_top_ds.sv) provides the
// external memories through the ports below; the simulation (sim/ds)
// provides models of them.
//
// Start-up: after rst the BIOS loader copies BIOS9 and BIOS7 from the boot
// image port into their RAMs once `go` is high (the shell raises it when the
// slots are loaded and the ROM cache is ready). Then both CPUs start in the
// boot ROM (sw/boot): ARM9 at 0xFFFF8000, ARM7 at 0x00008004. The boot
// program direct-boots the cartridge the way melonDS's SetupDirectBoot does.
module nds_top #(
    parameter BOOTROM = "build/boot/bootrom.hex",
    // 1: the boot ROM (8 KiB) is loaded with the BIOS from the boot image port (sel 3) into the external SRAM
    // (byte 0x1E000) and read there like the BIOS, instead of an M10K ROM (7 M10K); 0: the M10K ROM (BOOTROM)
    parameter integer BOOT_SRAM = 0,
    // 1: CPU OAM reads through the 2D engine's OAM read port while the OBJ engine is idle (nds_fabric OAM_SHARE,
    // gpu2d OAM_CPU): frees the fabric's OAM copy (2 M10K); 0: the copy
    parameter integer OAM_SHARE = 0,
    parameter bit RTC_FW = 1'b0,        // the DS clock's calendar in SERV's firmware (nds_rtc_fw), not in logic (nds_rtc)
    parameter bit FWR = 1'b0,           // the firmware's user settings pages can be written (nds_spi FWR)
    parameter bit PWR = 1'b0,           // the DS can restart without the core being loaded again (core_top_ds PWR_RESTART)
    parameter bit KEY1 = 1'b0,          // the card's KEY1 start answered by SERV (nds_cart KEY1; the firmware start-up, Core Setting "Skip Firmware" Off)
    parameter bit SND_CAPTURE = 1'b1,   // sound CAPTURE (0: temporary, docs/ds-rules.md)
    parameter bit SND_CAP_DS = 1'b0,    // sound CAP_DS: the capture's channel source and rounding as the DS's (R196, R297, R258, R260)
    parameter integer SND_HOLD_DS = 0,  // sound HOLD_DS: SOUNDxCNT bit 15 keeps the last sample of an ended one-shot (1, R416), of any stop (2, assumed)
    parameter integer SND_TM = 0,       // sound TM: five of its paths shortened, one bit each (exact, timing only; 8 and 16 new, #4422)
    parameter bit SND_PAN_W0 = 1'b0,    // sound PAN_W0: the mixer's pan from registers, not the register RAM (exact, timing only)
    parameter integer SOUND = 0,        // 1: rtl/sound (16 channels, capture); 0: a register stub
    parameter integer GPU3D = 0,        // 1: rtl/gpu3d (geometry engine, rasterizer: nds_gpu3d); 0: a register stub
    parameter integer GX_USORT = 1,     // GPU3D=1: the polygon sort in the geometry microcode (gpu3d_geom USORT; 0: gpu3d_gxsort)
    parameter integer GX_LUNIT = 1,     // GPU3D=1: gpu3d_geom LUNIT, the lighting unit (mkds-heavy: with VFIN 2, engine −17.2%)
    parameter integer GX_VFIN = 2,      // GPU3D=1: gpu3d_geom VFIN (2: VFIN-lite)
    parameter integer GX_FF = 1,        // GPU3D=1: gpu3d_geom FF, the geometry redesign (with GX_USORT, GX_LUNIT, GX_VFIN 1)
    parameter integer GX_PAR = 2,       // GPU3D=1: gpu3d_geom GX_PAR, the number of the per-vertex parallel engine's steps, cumulative (docs/geometry-engine-par.md); 0: today's
    parameter integer RAM_MOVE = 0,     // core_top_ds RAM_MOVE (MLAB arrays to M10K)
    parameter integer GX_GATH16 = 0,    // gpu3d_gxfront GATH16: the GX spill's gather 16 entries deep
    parameter integer GX_NOGAP = 0,     // nds_gpu3d GX_NOGAP: a posted GX word taken in the clock the one before completes (R130; only with GX_SKID2)
    parameter integer GX_EFLOOR = 0,     // nds_gpu3d GX_EFLOOR: posted GX words no closer than the DS's cost of the word before, 1 + its FIFO entries system cycles (R130)
    parameter integer GX_SKID2 = 0,     // nds_gpu3d GX_SKID2: one skid word between the fabric and the GX port, so dx_ready is a register (R130)
    parameter integer GX_FFVTX = 0,     // nds_gpu3d GX_FFVTX: the geometry engine's hardware vertex decode (with GX_FF)
    parameter integer GX_EAW = 9,       // nds_gpu3d GX_EAW: the GX entry RAM's address bits (docs/results/burnout-gx-intake-20261203)
    parameter integer GX_TC1 = 0,       // nds_gpu3d GX_TC1: TEXCOORD texture mode 1 on the vector MAC lanes (docs/gx-speed-study.md C2)
    parameter integer GX_RF_PUMP = 0,   // GX register file with related 2x write phase
    parameter integer GX_BEGF = 0,      // GX: a BEGIN of separate polygons in the vertex front (nds_gpu3d GX_BEGF)
    parameter integer GX_FBS = 0,       // GX: the finish unit's words in its beat store alone (nds_gpu3d GX_FBS)
    parameter integer GX_LPIPE = 0,     // GX: NORMALs and their lights overlapped (gpu3d_geom LPIPE)
    parameter integer GX_LSTATE = 0,      // GX: the light and material commands from the front to the lighting unit (gpu3d_gxeng LSTATE)
    parameter integer GX_MXF = 0,      // GX: matrix commands and clip-matrix rebuilds before the queued polygon jobs (gpu3d_gxeng MXF)
    parameter integer GX_BEGS = 0,      // GX: a strip's BEGIN, and the one after a strip, from the front too (gpu3d_gxeng BEGS; needs BEGF)
    parameter integer GX_VMM = 0,      // GX: matrix products on the vector lanes, in place, and mode 2's copies in pairs (gpu3d_gxeng VMM; needs FBS)
    parameter integer GX_CLU = 0,      // GX: the clip in a unit of its own (gpu3d_gxclip, gpu3d_gxrom_up3ml)
    parameter integer GX_DSCOST = 0,     // GX: the front's matrix command and test costs as the DS's, by matrix mode (R205, R206), not mode 2's in every mode
    parameter integer GX_DSCNT = 0,      // GX: RAM_COUNT past the RAMs and the overflow flag at the 2,048th polygon, as the DS (R218)
    parameter integer GX_CULU = 0,      // GX: the polygons' facing from a unit of its own, beside the microcode (gpu3d_gxcull, gpu3d_gxrom_up3mu; needs CLU)
    parameter integer GX_TG3 = 0,      // GX: texture coordinates from the vertex (mode 3) by the front as well (needs TGN and CULU)
    parameter integer GX_LFU = 0,      // GX: the finish unit gpu3d_gxfin (one divider for X, Y and Z; two M10K), step A's image alone so far (needs EPV and FBS)
    parameter integer GX_M32 = 0,      // GX: every matrix product and the clip matrix on lanes of 32-bit words, lane 0 no scalar MAC (gpu3d_gxeng M32, gpu3d_gxrom_up3mx; needs VMM, CLU, CULU, TG3 and LFU)
    parameter integer GX_CUL1 = 0,      // GX: the cull unit on one multiplier (gpu3d_gxcull1; needs CULU and TG3)
    parameter integer GX_CLU1 = 0,      // GX: the clip unit in less room (gpu3d_gxclip1; with CLU)
    parameter integer GX_LVO = 0,       // GX: LSTATE: LIGHT_VECTORs overlapped, 12 clocks each for 20 (gpu3d_gxlight3 LVO)
    parameter integer GX_SRCH1 = 0,     // GX: one search for a packed command word's next command, a clock after the word is taken (gpu3d_gxfront SRCH1); the same clocks
    parameter integer GX_TXW = 0,       // GX: a TEXIMAGE_PARAM token writes three words, not five: 4 clocks for 6
    parameter integer GX_MTF = 0,       // GX: with MPC, LFU: a matrix command and the polygon behind it 9 to 12 clocks shorter: the finish unit's key goes before the collected parameters
    parameter integer GX_NALU = 0,      // GX: the microcode's ALU of 17 bits, all matrix products on the lanes (gpu3d_gxeng NALU, gpu3d_gxrom_up3my; needs M32 and CUL1)
    parameter integer GX_DSA = 0,      // GX: with NALU, the lanes' sums down two chains of four DSP blocks (gpu3d_gxeng DSA, gpu3d_gxrom_up3mz)
    parameter integer GX_TGN = 0,      // GX: texture coordinates from the normal (mode 2) by the front's TEXCOORD sequence, not the microcode (needs CMX, FF_TC1)
    parameter integer GX_MXH = 0,      // GX: the polygon jobs also wait while a matrix command runs, so that the clip-matrix rebuild goes first and the job runs beside the vertex (needs MXF)
    parameter integer GX_MPC = 0,      // GX: the front collects a matrix command's parameters but the last, beside the last vertex's transform and the polygon jobs (needs MXF)
    parameter integer GX_FWT = 0,       // GX: the front's word register without its late enable (gpu3d_gxeng FWT); the same clocks
    parameter integer GX_HC0R = 0,      // GX: no vertex in transform, in a register (gpu3d_gxeng HC0R); the same clocks
    parameter integer GX_VPE = 0,       // GX: VTX_16's first word loads while the count is 0 (gpu3d_gxeng VPE); the same clocks
    parameter integer GX_CWR = 0,       // GX: the divider's busy flag -> the clip unit's next write, one cell (gpu3d_gxclip1 CWR); the same clocks
    parameter integer GX_PWS = 0,       // GX: which word the first write takes, without whether it goes (gpu3d_gxeng PWS); the same clocks
    parameter integer GX_APA = 0,       // GX: POLYGON_ATTR's bits while it is the head (gpu3d_gxeng APA); the same clocks
    parameter integer GX_CWN = 0,       // GX: the clip unit's next write without the outcodes (gpu3d_gxclip1 CWN); the same clocks
    parameter integer GX_LTM = 0,       // GX: two shorter waits in the lighting unit (gpu3d_gxlight3 LTM); the same clocks
    parameter integer GX_LFP = 0,       // GX: the lighting unit's start from the front's own waits (gpu3d_gxeng LFP); the same clocks
    parameter integer GX_C0R = 0,       // GX: a chain's first step in a register (gpu3d_gxeng C0R); the same clocks
    parameter integer GX_RFA2 = 0,      // GX: the register file's port A select and address twice (gpu3d_gxeng RFA2); the same clocks
    parameter integer GX_BSYE = 0,      // GX: GXSTAT busy also while the engine still works on entries the timing model has charged for (I18)
    parameter integer GX_PFM = 0,       // GX: the 16-bit tests of the projection's and position matrix's words taken from the microcode's write, the only one those words have (gpu3d_gxeng PFM)
    parameter integer GX_EPV = 0,       // GX: the finish unit's phase 0 per vertex, early (nds_gpu3d GX_EPV)
    parameter integer GX_RF_W2 = 0,     // GX register file: the front's vertex words on a second write (nds_gpu3d GX_RF_W2)
    parameter integer GX_FUSD = 0,      // nds_gpu3d GX_FUSD: with GX_PAR 3, the finish unit's divisions on the engine's divider
    parameter integer GX_FUBG = 0,      // nds_gpu3d GX_FUBG: with GX_PAR 3, the finish unit's phase 1 in the background (engine31 step 1)
    parameter integer GX_MS = 0,        // nds_gpu3d GX_MS: with GX_PAR 3, the clip-matrix rebuild on the vector MAC (docs/gx-speed-study.md §9)
    parameter integer GX_SPLIT = 0,     // nds_gpu3d GX_SPLIT: with GX_FUBG, the hardwired vertex front (engine31 step 2)
    parameter integer GX_FUZS = 0,      // nds_gpu3d GX_FUZS (G-C): with GX_FUSD 0, the finish unit's X/Y on own dividers, Z on the engine's
    parameter integer GX_ENGM10K = 1,   // nds_gpu3d GX_ENGM10K: the engine's VC and VOC tables in M10K (0: MLAB, -2 M10K)
    parameter integer G3D_VYSM10K = 1,  // nds_gpu3d VYS_M10K: the raster front's vertex y table in M10K (0: MLAB, -1 M10K)
    parameter integer GX_SPAW = 12,     // gpu3d_gxfront SP_AW: the GX spill ring, 2^GX_SPAW entries at SDRAM byte 0x300000 (14: 128 KiB)
    parameter integer GX_SPILL = 1,     // GPU3D=1: the GX entries beyond the on-chip 512 spill to SDRAM (with RING's ports)
    parameter integer GX_SPLEAN = 0,    // nds_gpu3d GX_SPLEAN: the spill's decisions from two counters (gpu3d_gxfront SP_LEAN)
    parameter integer ARM7_CACHE = 1,   // 1: ARM7 port caches in front of the SRAM; 0: none (nds_arm7_port_min)
    // with ARM7_CACHE: log2 fetch and data cache lines (16 bytes each); with 3D
    // the small ones, as core_top_ds (512 B / 256 B, nds-fit #198)
    parameter integer A7_IL = GPU3D != 0 ? 5 : 7,
    parameter integer A7_DL = GPU3D != 0 ? 4 : 6,
    parameter integer A7_TPUMP = 0,
    parameter integer A7_IW = 1,       // cpu_domain A7_IW (the ARM7 fetch cache's ways)
    parameter integer A9_ITCLK = 0,     // cpu_domain A9_ITCLK: the ARM9 I-tag RAM's fetch port on clk_sys_e
    parameter integer A7_ER = 0,        // cpu_domain A7_ER: the ARM7 port's critical word first + early restart
    parameter integer A7_XB = 0,        // cpu_domain A7_XB: the ARM7 port's line fills as SRAM bursts
    parameter integer A7_ITD = 0,       // cpu_domain A7_ITD
    parameter integer GL_CUT = 0,       // exact area cuts outside the CPUs (docs/results/room-cuts-20261223), a bit each: 1 nds_io NO_ID, 2 nds_fabric RA_ADD1, 8 sound BUSY_RAM,
                                        // 32 nds_fabric SQ_M10K (two blocks), 64 nds_fabric PWSD (4 and 16 are core_top_ds's),
                                        // 256 the IPC FIFOs and nds_io's mirror in nds_sys's register RAM (nds_sys RG1, nds_io MR_X: two blocks less),
                                        // 512 the divider's dividend and quotient through RAMs a bit a clock (nds_sys MA1: two blocks more)
                                        // 1024 the I/O words are 0 outside their answers and meet in an OR (RDZ: docs/results/room-io-rdz-20261224)
    parameter integer A9_CUT = 0,       // cpu_domain A9_CUT: exact area cuts of the ARM9, a bit each
    parameter integer CPU_TM = 0,       // cpu_domain CPU_TM: timing only, a bit each: 1 arm9_core, 2 arm9_mem, 4 arm7_ds; 8-128 arm_cpu's list (32 nds_fabric ACKQ too)
    parameter integer A7_CUT = 0,       // cpu_domain A7_CUT: exact area cuts of the ARM7, a bit each
    parameter integer A7_DW = 1,        // cpu_domain A7_DW: the ARM7 data cache's ways
    parameter integer A7_HS = 0,        // nds_fr_arb HS + cpu_domain A7_HS: the ARM7 port keeps the SRAM between its accesses
    parameter         A9_RF = "MLAB",  // cpu_domain A9_RF     // the ARM7 port's tag stores double-pumped on clk_2x (cpu_domain A7_TPUMP)
    parameter integer DISP_AR_RAM = 1,  // nds_disp: 2D engine registers in MLAB (AR_RAM)
    parameter integer G2D_WST_RF = 1,   // gpu2d: per-pass state words from its register file (WST_RF)
    parameter integer G3D_PLANE = 1,    // GPU3D=0: the 3D layer shows the clear colour / rear-plane bitmap (nds_g3d_plane)
    // gpu2d's BG texel cache: 512 blocks without 3D (M10K to spare: KSSU's
    // five text layers need ~165 blocks a line pair), 128 with 3D. With the
    // hashed index 128 keeps NSMB 1-1 and KH's menu free of late lines under
    // the calibrated and a harsher VRAM model (docs/2d-engine.md); the maintainer's #557
    // (256, hashed) showed KH's menu clean on hardware
    parameter integer G2D_TEX_IDXW = GPU3D != 0 ? 7 : 9,
    parameter integer G2D_THASH = 0,       // gpu2d_bg THASH: the 2D BG texel cache's index: 0: c0 ^ c1; 4 (G2D_TEX_IDXW 8): fewer conflicts between layers (gpu2d_cache HASH 4)
    parameter integer G2D_EHASH = 0,       // nds_disp EHASH: 1: the 2D BG ext-palette cache keeps two layers' palettes of any two slots apart (gpu2d_cache HASH 3)
    parameter integer G2D_TXF = 0,          // nds_blk_arb TXF: 3D texture blocks before 2D blocks unless the 2D line is hurried (hurry2d)
    // G2D_WSPLIT: a CPU/DMA write through a BG view restarts only the 2D BG side's caches, one through an OBJ view only
    // the OBJ side's (LCDC and ARM7 writes and VRAMCNT changes both); 0: any write both (nds_disp WSPLIT);
    // 2: also one BG cache generation per engine, a write through one engine's BG view restarts only its;
    // 3: instead, an engine whose BG view is written turns volatile (its BG blocks job-local, gpu2d_bg VOL), the other's persist
    parameter integer G2D_WSPLIT = 0,
    parameter integer G2D_CFL = 0,          // nds_disp CFL: a capture write does not start the 2D caches over (LCDC blocks tagged by job)
    parameter integer G2D_OPFT = 0,         // nds_disp OPFT: the OBJ prefetch queues only blocks its texel cache misses (the 2D block-read fix)
    parameter integer G2D_OTEX_IDXW = 6,    // nds_disp OTEX_IDXW: the OBJ texel cache, log2 blocks (7: 128, both engines' OBJ tiles of a line stay in)
    // BG/OBJ mosaic (1); 0 drops it (~90 ALMs) when the fit needs room: no census run of
    // the maintainer's games uses it (docs/2d-engine.md)
    parameter integer G2D_MOSAIC = 1,
    parameter integer G2D_CAPTURE = 1,  // nds_disp CAPTURE: 0 no display capture (temporary fit setting)
    // the ext-palette caches' tag RAMs in MLAB with 3D: 2 M10K for ~8 LABs
    parameter integer G2D_TAG_MLAB = GPU3D != 0 ? 1 : 0,
    parameter integer WIFI = 1,         // the WiFi block: 1 nds_wifi (memory at VRAM-port 0x0F0000);
                                        // 2 external on the wx_* ports (tb_ds's C++ model); 0 absent
    parameter integer SYS_PUMP = 0,     // nds_sys PUMP: sys_math u_res written on clk_2x (2 -> 1 M10K) and its sqrt on clk_2x
    parameter integer WIFI_MC = 1,      // WIFI = 1: 1 the microcoded nds_wifi_mc, 0 nds_wifi's state machine
    parameter integer WIFI_PORT = 1,    // WIFI = 3: W_TXBufDataWrite (0x070) and W_RXBufDataRead (0x060) reach the WiFi RAM (the firmware's
                                        // Download Play tests the RAM through them and stops for good when it fails); 0 plain registers
    // GPU3D=1: switchable 3D features (nds_gpu3d FEAT_*; 1 = as the DS)
    parameter integer G3D_AA = 1,       // anti-aliasing
    parameter integer G3D_TOON = 1,     // toon and highlight shading
    parameter integer G3D_FOG = 1,      // fog
    parameter integer G3D_ATEST = 1,    // the alpha test
    parameter integer G3D_EDGE = 1,     // edge marking
    parameter integer G3D_SHADOW = 1,   // shadow polygons
    parameter integer G3D_REAR = 1,     // the rear-plane bitmap (DISP3DCNT bit 14)
    parameter integer G3D_LOWER = 1,    // the lower 3D layer (AA, shadows, translucent edges blend with it)
    parameter integer G3D_TCV2 = 0,     // ... nds_g3d_cache2: a scanner prefetches ahead of the head (timing only)
    parameter integer G3D_TXD = 0,      // gpu3d_raster TXD: texel misses overlap the pixels behind (timing only)
    parameter integer G3D_PXD = 0,      // gpu3d_raster PXD: palette request-to-use stages added (timing only)
    parameter integer G3D_TSP = 0,                  // 3D, bits: 1 three paths cut by registers and nearer decodes, timing only (gpu3d_front, gpu3d_gxeng, gpu3d_gxfin TSP); 2 four more (nds_gpu3d, gpu3d_gxeng, gpu3d_gxlight2, gpu3d_gxfin TSP2); 4 the finish unit's rows (gpu3d_gxfin TSP3)
    parameter integer G3D_TSR = 0,                  // 3D raster: bit 0 the late descriptor's load without the pipeline's stall, bit 1 the shade weights' tests before their register, bit 2 the final pass's fog product registered (timing only, gpu3d_raster TSR)
    parameter integer G3D_NP5 = 0,                  // 3D raster: the two-palette stall without the format test (timing only)
    parameter integer G3D_EQT = 0,                  // 3D raster: texture requests up to this many pixels ahead of their use, in place of TXD / PXD (0: off)
    parameter integer G3D_EQP = 16,                 // 3D raster: with G3D_EQT, palette requests ahead (pixels)
    parameter integer G3D_EQW = 6,                  // 3D raster: with G3D_EQT, log2 texture / palette words asked for ahead
    parameter integer G3D_EQWP = 0,                 // 3D raster: the same for the palette's alone (0: as G3D_EQW; 5: one MLAB deep)
    parameter integer G3D_TCP2 = 0,                 // 3D raster: with G3D_TCP, the palette cache in 2 ways of 256 sets, still 8 KiB (nds_g3d_tcp P2)
    parameter integer G3D_TCPF = 0,                 // 3D raster: with G3D_TCP, the palette's blocks asked for before the texture's (nds_g3d_tcp PF)
    parameter integer G3D_TCP = 0,                  // 3D raster: both texel caches as one that looks a request up once (nds_g3d_tcp; for G3D_TCV2 and its options; 16-byte blocks, four on the way: VR_BF 4)
    parameter integer G3D_FPSKIP = 0,   // gpu3d_raster FPSKIP: the final pass skips unused fog steps
    parameter integer G3D_TRU = 0,      // gpu3d_raster TRU: texture reads of the last two halfwords reused
    parameter integer G3D_FPCLR = 0,    // gpu3d_raster FPCLR: the final pass's clear waits from F_3 on
    parameter integer G3D_YLIM2 = 0,    // nds_gpu3d YLIM2: the store two lines further past the ring's writes
    parameter integer G2D_ER = 0,       // nds_disp ER: the 2D caches hit a block's word as it arrives (early restart)
    parameter integer G2D_CBD = 0,      // nds_disp CBD: display-mode-2 capture source B from the display's own texel lookup
    parameter integer G2D_HURRY = 0,    // nds_disp HURRY_AT: the BG job's blocks urgent after that many clocks (hurry2d; 0: never)
    parameter integer G3D_RH_AT = 0,    // nds_gpu3d RH_AT: the ring's needed-line read urgent after that many clocks (rg_hurry; 0: never)
    parameter integer G3D_WYLD = 0,     // nds_gpu3d WYLD: with RPRI, the needed line's read also between a line write's blocks
    parameter integer G3D_RPRI = 0,     // nds_gpu3d RPRI: the 3D ring reads the needed line before writing a staged one
    parameter integer G3D_LLR = 0,      // nds_gpu3d LLR: a late line shows the polygons drawn so far over the clear colour (DS rule)
    parameter integer CAP_CHAIN = 0,    // nds_vram CAP_CHAIN: capture word pairs through cw_* (core_top_ds)
    parameter integer CAP_DB = 0,       // nds_vram CAP_DB: an even capture halfword taken while the previous word waits
    parameter integer VR_POST = 0,      // nds_vram VR_POST: CPU and DMA word writes through cw_* too
    parameter integer VR_RDB = 0,       // nds_vram VR_RDB: reads through an 8-word line
    parameter integer VR_PASS = 0,      // nds_vram VR_PASS: 2D reads wait only for posted words in their lines
    parameter integer VR_WB = 0,
    parameter integer VR_WBQ = 0,
    parameter integer VR_HITB = 0,
    parameter integer VR_HPAIR = 0,     // nds_vram VR_HPAIR: posted halfword pairs merged into one word      // nds_vram VR_HITB: CPU/DMA read-line hits while 2D block words drain       // nds_vram VR_WBQ: full-word VRAM writes queued behind VR_WB's buffer
    parameter integer VR_CWF = 0,
    parameter integer VR_PF = 0,        // nds_vram VR_PF: next-line prefetch for DMA reads
    parameter integer VR_PFS = 0,       // nds_vram VR_PFS: the prefetch's lines in sets by line bit 5, the read line in its M10K
    parameter integer VR_PH = 0,
    parameter integer RB_M10K = 0,      // nds_vram RB_M10K: the read line in an M10K (read a clock early)        // nds_vram VR_PH: halfword VRAM writes posted (cw_he)
    parameter integer VR_YIELD = 0,     // nds_vram VR_YIELD: CPU waits give way to a 2D block request       // nds_vram VR_HIT: a read-line hit answered from S_IDLE       // nds_vram VR_CWF: a line fill acks the read with its word        // nds_vram VR_WB: a full-word write is acked from a one-word buffer
    parameter integer G3D_RING3 = 0,    // nds_gpu3d RING3 (core_top_ds G3D_RING3)
    parameter integer G3D_RING = 0,     // nds_gpu3d RING: the 3D line ring in SDRAM (core_top_ds RING)
    parameter integer G3D_DSHARE = 0,   // gpu3d_raster DSHARE: one front divider (edge + AA coverage)
    parameter integer G3D_LB2 = 0,      // gpu3d_raster LB2: line buffers as two RAMs per layer (2:1 read muxes)
    parameter integer G3D_LB1 = 0,      // gpu3d_raster LB1: the top line buffer as one RAM, one read a clock (the final pass in the pipeline's free clocks)
    parameter integer G3D_EDEPTH = 0,   // gpu3d_raster EDEPTH: early depth (plan-next §14 4a; 2 M10K)
    parameter integer G3D_LOV = 0,      // gpu3d_raster LOV: the next line starts while this one's pixels drain
    parameter integer G3D_EDIV4 = 0,    // gpu3d_raster EDIV4: the edge's perspective divider four bits a clock
    parameter integer G3D_SPO = 0,      // gpu3d_raster SPO: span overlap (four descriptor slots)
    parameter integer G3D_EDGE2 = 0,    // gpu3d_raster EDGE2: a second edge unit (a polygon's two edges at once)
    parameter integer G3D_EP2 = 0,      // gpu3d_raster EP2: the edge unit as two stages (two edges at once)
    parameter integer G3D_FDB = 0,      // gpu3d_raster FDB (EP2): the input stage one polygon ahead of stage 1
    parameter integer G3D_VREG = 0,     // gpu3d_edge VREG: vertex RAM output registered (timing only; nds-fit #589)
    parameter integer G3D_NXB = 0,      // gpu3d_raster NXB: no next-span register, ~500 flops (timing only)
    parameter integer G3D_TL = 6,       // log2 texture cache sets
    parameter integer G3D_PL = 4,       // log2 palette cache lines
    parameter integer G3D_PUMP = 0,     // nds_gpu3d PUMP: the 3D caches' tag stores double-pumped on clk_2x (needs clk_2x)
    parameter integer G3D_RESTART = 1,  // 3D frame starts at line 215 even when the raster is busy (DS, run 24)
    parameter integer G3D_SWHOLD = 1,   // 3D: a swap the engine reaches by line 215 is drawn, the frame start waits for its sort (nds_gpu3d SWHOLD)
    parameter integer G3D_SWPC = 1,     // 3D: a late sort runs once the started frame is drawn (nds_gpu3d SWPC)
    parameter integer G3D_TCV2W = 1,    // 3D: texture cache ways at the same size (nds_gpu3d TC_V2W)
    parameter integer G3D_RFGI = 0,     // 3D: a frame start in the line ring's idle clock cancels what begins there (nds_gpu3d RFGI)
    parameter integer G3D_RAHD = 0,     // 3D: the line ring's read asks one block ahead (nds_gpu3d RAHD)
    parameter integer G3D_RFENCE = 0,   // 3D: a ring line is in SDRAM once its own words have left the write FIFO (nds_gpu3d RFENCE)
    parameter integer G3D_TCSK = 0,     // 3D: the texture caches' scanners keep a miss they cannot ask for yet (nds_gpu3d TC_SK)
    parameter integer G3D_TCNRU = 0,    // 3D: the 3-way texture cache's victims not recently used (nds_gpu3d TC_NRU)
    parameter integer G3D_TCHB = 0,     // 3D: 16-byte texture (bit 0) and palette (bit 1) cache blocks (nds_gpu3d TC_HB, PC_HB; nds_vram VR_HB)
    parameter integer G3D_TCWF = 0,     // 3D: the texture cache's critical beat first and its waiting head answered from it (nds_gpu3d TC_CWF; nds_vram G2D_CWF; core_top_ds's SDRAM port 2 WRAP)
    parameter integer G3D_TCNF = 2,     // 3D: texture/palette blocks on the way (nds_gpu3d TC_NF; 4 with VR_BF 4)
    parameter integer VR_BF = 2,        // nds_vram VR_BF: blocks in flight on the VRAM port (2 or 4)
    parameter integer G3D_LMARK = 0,    // 3D (debug cards): late lines in colours by cause (nds_gpu3d LMARK)
    parameter integer G3D_SWL = 15,     // 3D: the late-swap window stays open this many lines past line 215 (nds_gpu3d SWHOLD; at most 40)
    // 3D: a 3D frame shown late (the engine behind the DS model's swap: SWHOLD/SWPC) is shown with the POWCNT1 bit 15
    // of the frame the DS shows it in, not the live one (disp_swap; docs/ds-rules.md, a known difference)
    parameter integer G3D_SWROUTE = 0,
    parameter integer G3D_LEAD = 46,    // 3D: the lines the raster may run ahead of the display (nds_gpu3d RLEAD, RING)
    parameter integer G3D_CL = 10,      // 3D: log2 polygon-store pool vertex chunks (nds_g3d_store CL)
    parameter integer G3D_WQAW = 4,     // nds_g3d_store WQ_AW: log2 write-queue records (plan-next §24 A)
    parameter integer G3D_URG = 0,      // nds_g3d_store URG + nds_mr_arb b_urg: the store alternates with the fabric when its queue is 3/4 full (§24 B)
    parameter integer G3D_BW = 0,       // the 3D store's PSRAM blocks (core_top_ds STORE_BW bits 1:0; nds_gpu3d SBW, nds_mr_arb B_BLK; plan-next §26 a)
    parameter integer G3D_DROP = 0,     // nds_g3d_store DROP (item 16): drop what the pool can't hold, not the frame
    parameter integer G3D_FLINK = 0,    // 3D: polygon store's free lists as chains in its link RAMs (nds_g3d_store FLINK; -2 M10K)
    parameter integer G3D_SL = 8,       // 3D: log2 polygon-store pool slots (nds_g3d_store SL)
    parameter integer CPU_FAST = 0,     // 1: the CPUs on clk_cpu (rtl/arm/cpu_domain.sv)
    // 1: the ARM9 keeps running during its DMA (the DS, hwref run 22 dmacpu): TCM, cache hits and
    // buffered work go on, any ARM9 bus request waits until the DMA ends; 0: it halts (melonDS)
    parameter integer DMA9_RUN = 1,
    // 1: ARM9 line fills as one request (arm9_mem BURST): with CPU_FAST it crosses to clk_sys once
    // per line, not once per word
    parameter integer A9_BURST = 1,
    parameter integer A9_EVB = 0,    // 1: the ARM9's dirty fill victim goes to an eviction buffer, the fill starts at once (arm9_mem EVB)
    parameter integer A9_XD = 0,      // ARM9 cache sets: 2^XD (D) / 2^XI (I) times the DS's
    parameter integer A9_XI = 0,
    parameter integer A9_IWAYS = 0,     // the ARM9 I-cache's ways (0: as the D-cache's)
    parameter integer A9_OPT = 0,     // ARM9 speed options (arm_core / arm9_mem bitmask)
    parameter integer A9_RDP = 0,    // cpu_domain A9_RDP: bit 0 the refused uncached read sent again as its answer comes, bit 1 an LDM's main-RAM words as a burst, 3:2 a block transfer's first word with its address step, 7:4 DS pacing; bit 9 an LDM's VRAM, palette and OAM words as one request
    parameter integer A9_EARLYD = 0, // 1: a refused D access's fetch hold ends with the fill's last word (arm9_mem EARLYD)
    // 1: solo mode (arm_core A9_SOLO): the ARM9 issues every cycle while the ARM7 is halted
    parameter integer A9_SOLO = 0,
    parameter integer MR_FG = 0,     // 1: nds_mr_arb FG, a main RAM request goes out in the clock it is granted
    parameter integer MR_B16 = 0,    // 1: the fabric's main-RAM block reads may be 64 bytes (nds_psram B16, nds_fabric DMA_B16)
    parameter integer MR_BLOCK = 1,  // 1: the ARM9's 32-byte main-RAM blocks (mr_n8/mr_wnext; nds_fabric); on with 3D off (KH speed set)
    parameter integer A7_IO = 0,     // 1: an ARM7 request goes before an ARM9 DMA unit (nds_fabric A7_IO; the DS's ARM7 bus)
    parameter integer DMA_FILL1 = 0, // 1: a DMA run from a fill word reads it once (sys_dma FILL1)
    parameter integer VR_PDRAIN = 0, // 1: a 2D block or CPU read waits for nds_vram's own words in the shared write FIFO, not for all of it (nds_vram)
    parameter integer SS_DEFER = 0,          // nds_ss DEFER (core_top_ds LINK_FIX 2048)
    parameter integer SS_BOOT = 0,           // nds_ss BOOT (core_top_ds LINK_FIX 4096)
    parameter integer CHEATS = 0,    // 1: the Cheat Manager's codes, by a program on the ARM7 once a frame (nds_ss, sw/cheats)
    parameter integer SS_IF = 0,     // 1: a save state's load puts every pending IRQ back (sys_irq PUT; 0: only the timers', by the program), and a program with its own exception vectors gets no trap: the request fails (nds_ss hv)
    parameter integer SS_Q = 0,      // 1: the save states' SRAM copy of register writes goes out from a queue (nds_fabric)
    parameter integer SS_FRO = 0,    // 1: a save state's request waits for the end of the SRAM access under way (nds_fabric)
    parameter integer FAB_TM = 0,    // timing only, bit 0: nds_fabric SQ_T (the register copy queue's address tests from registers); bits 2-4: nds_fabric GSEL, UGO, IOHQ (with nds_gpu3d IO_CR); bit 5 (with 2-4): nds_fabric FQ3; bit 6: nds_io A7P, nds_spi TCQ; bit 7: nds_fabric UGA (core_top_ds: nds_sram AFREE); bit 9: nds_fabric PWL; bit 1: nds_gpu3d GX_GLD
    parameter integer BLK_ST = 0,    // ARM9 block reads outside main RAM: bit 0 palette/OAM (nds_fabric), bit 1 VRAM (nds_fabric, nds_vram VR_CBLK)
    parameter integer DMA_WG = 0,    // nds_fabric DMA_WG: a DMA's writes into main RAM gathered into 8-word blocks
    parameter integer A9_WG = 0,     // nds_fabric A9_WG: 1 the ARM9's word stores into main RAM (write buffer, evictions) in the same blocks; 3 also 4-word ones
    parameter integer DMA_PCR = 0,   // nds_fabric DMA_PCR: clocks of a late unit's lateness the next units may make up
    parameter integer VR_EP = 0,     // nds_vram VR_EP: the posted words' lines in this many groups (4), each done on its own
    parameter integer VR_RUP = 0,    // nds_vram VR_RUP: a posted write into the read line updates it instead of emptying it
    parameter integer VR_PFR = 0,    // nds_vram VR_PFR: the DMA's prefetch passes posted words outside its line
    parameter integer DMA_PAIR = 0,  // 1 (with DMA_UALL): two word-aligned 16-bit units of an ARM9 DMA run travel as one word (sys_dma PAIR)
    parameter integer DMA_RDL = 0,   // 1: the DMA count's decrement in logic, one DSP block less (sys_dma RDL)
    parameter integer DMA_UALL = 0,  // 1 (with DMA_UNIT): every ARM9 unit with a DS route in one fabric grant (plan-next 16.15)
    parameter integer VR_RFIX = 0,   // nds_vram VR_RFIX: bit 0 address-checked line invalidation, bit 1 reads wait on pr_hit
    parameter integer DMA_UNIT = 0,  // 1: an ARM9 DMA unit from main RAM is one fabric request (sys_dma FAST, nds_fabric DMA_FAST)
    parameter integer DMA_RA = 0,    // 1 (with DMA_UNIT): a unit's write reads the next source quad ahead (nds_fabric DMA_RA)
    parameter integer DMA_B8 = 0,    // nds_fabric DMA_B8: DMA lines of 32 bytes, one PSRAM burst
    parameter integer DMA_PACE = 0,  // nonzero: DMA units no faster than the DS per route (nds_fabric DMA_PACE; 0 off)
    parameter integer DMA_RAW = 0,   // nds_fabric DMA_RAW: the read-ahead also after a unit's palette/OAM/I/O/GX-port write
    parameter integer DMA_VRP = 0,   // nds_fabric DMA_VRP: a DMA unit's VRAM write taken in S_GO, 2: the ARM9's, 4: the ARM9's reads asked for there
    parameter integer DMA_PACE_GX = 80, // nds_fabric DMA_PACE_GX: the GX FIFO route's floor, eighths of a clk_sys
    parameter integer DMA_PW = 0,         // nds_fabric DMA_PW: a DMA's main-RAM word write posted
    parameter integer PO_WD = 0,          // nds_fabric PO_WD: palette/OAM writes skip S_RAM
    parameter integer DMA_IOF = 0,
    parameter integer G2D_HBD = 1,        // nds_disp HBD: the HBlank DMA after the line's BG jobs (ds-rules R396)
    parameter integer G2D_HBE = 0,        // nds_disp HBE: a line's HBlank DMA is not started by the late line before it
    parameter integer G2D_HBA = 0,        // sys_dma HBA: the held HBlank DMA starts only channels that were enabled at its HBlank (not the table armed since)
    parameter integer TSP_2D = 0,         // timing only, same outputs: 1 gpu2d_bg SZR, 2 nds_io PWC (nds_disp's copy of the 2D enables), 4 nds_g3d_ring NDQ, 8 gpu2d_bg PFN, 32 gpu2d_bg CBQ, 64 sr_bh without the reset, 128 nds_disp PRQ, 256 gpu2d_obj OMQ (16: core_top_ds, nds_sdram_bus W0)
    // memory blocks saved, each exact and without a clock moved (docs/results/room-m10k-20261223): 1 the 2D line buffer's 7 bits over 40 in the
    // free lane of the OBJ line buffers (gpu2d LBX, -1 M10K), 2 the polygon order's 11th bit in the link RAM (nds_g3d_store ORDX, -1 M10K)
    parameter integer MEM_CUT = 0,
    parameter integer G2D_L3X = 0,        // nds_l3d_xscroll LN: the 3D layer's scroll taken once per line, as the line's other registers (R166)
    parameter integer GX_REL = 1,         // nds_fabric GX_REL: an ARM9 waiting on the geometry engine releases the bus
    parameter integer A7_FIRST = 1,       // nds_fabric A7_FIRST: an ARM7 main-RAM request before an ARM9 one (0: the CPUs take turns)
    parameter integer DMA_PMM = 0,        // nds_fabric DMA_PMM: main->main DMA reads paced to the DS (36)        // nds_fabric DMA_IOF: DMA I/O / GX-port writes acked without S_DONE
    parameter integer DMA_GX = 0,    // 1 (with DMA_UNIT, GPU3D): a unit's GX FIFO/command word posted to the geometry engine (nds_fabric DMA_GX); 3: the ARM9's too
    // 1: the GBA slot (slot 2) with a .gba file in it (nds_gbaslot; docs/results/gba-slot-20261219); without gba_on the
    // slot is empty as with 0 (all ones, ds-rules R127)
    parameter integer GBA_SLOT = 0,
    // 1 (with GBA_SLOT): gba_ext puts a real cartridge in the slot instead (core_top_ds nds_gba_cart): its ROM through
    // the cache port (byte addresses with bit 29), its save through gbx_* (the byte read back on cr_rdata)
    parameter integer GBA_CART = 0
) (
    input  logic        clk,
    input  wire         aa_enable,  // MiSTer: allow game-selected AA
    input  wire  [2:0]  resolution, // MiSTer: native, half rows, 128x96, 64x48, off
    input  logic        clk_cpu,        // CPU_FAST: the CPUs' clock (unused otherwise)
    input  logic        clk_2x,         // 2 x clk_sys, phase 0 (double-pumped RAMs: G3D_PUMP)
    input  logic        clk_sys_e,      // A9_ITCLK: clk_sys 1 ns early (cpu_domain)
    input  logic        rst,
    input  logic        rst_3d,         // rst's own synchroniser copy for nds_gpu3d (core_top_ds rst_3d_s: the same value every clock)
    input  logic        go,
    input  logic [31:0] rom_size,
    input  logic        fw_half,        // firmware.bin is 128 KiB (a DSi/3DS DS-mode dump): nds_spi mirrors it
    input  logic        mem_dirty,      // 1: memories power up random (the Pocket); 0: zero (the simulation models)
    input  logic [7:0]  save_info,      // the shell's save types for the boot program (docs/saves.md), static
    input  logic [20:0] sv_loaded,      // bytes of the loaded save file, static
    output logic        gba_dirty,      // the DS has written the GBA slot's flash since the reset (GBA_SLOT)
    output logic        sv_wr,          // one clock per word the cart writes to its save memory (the shell's save flush, NDS Plus)
    output logic [2:0]  save_type,      // BOOTCTL[6:4], the boot program's save type (static after boot)
    // MiSTer NAND backing store. Addresses are relative to the cartridge save.
    input  wire   [1:0] nand_kind,
    input  wire  [31:0] nand_base,
    output wire         nand_req, nand_we,
    output wire  [23:2] nand_addr,
    output wire  [31:0] nand_wdata,
    input  wire         nand_ack, nand_rvalid,
    input  wire  [31:0] nand_rdata,
    // the WiFi block's bus, ARM7 0x04800000+: requests out always; with WIFI = 2 the
    // answer (wx_ack any later cycle, wx_rdata) and IRQ pulses (wx_irq, the ARM7's IF
    // bit 24) come in; with WIFI = 1 nds_wifi's answers go out on wx_rtl_* (lockstep checks)
    output logic        wx_req,
    output logic        wx_we,
    output logic [3:0]  wx_be,
    output logic [23:2] wx_addr,
    output logic [31:0] wx_wdata,
    input  logic        wx_ack,
    input  logic [31:0] wx_rdata,
    input  logic        wx_irq,
    output logic        wx_power,       // POWCNT2 bit 1 (WiFi enabled)
    output logic        wx_rtl_ack,
    output logic [31:0] wx_rtl_rdata,
    output logic        wx_rtl_irq,
    // player
    input  logic        clk_74a, ss_start, ss_load,
    // (clk_74a, nds_ss) the bridge's reset_n and its other host commands; the save flush's target command (in flight,
    // taken up by the Pocket) and its start, the Pocket's own slot read (0x0080); no new flush, the flush's run again
    input  logic        ss_rn, ss_other, ss_tsv, ss_tack, ss_fls, ss_prq, ss_gone,
    input  logic        ss_svw,                 // (clk) nds_ss svw
    output logic        ss_blk, ss_rerun,
    output logic        sst_ack, sst_busy, sst_ok, sst_err, ss_run, ss_prog, ss_took,
    output logic [11:0] ss_pages,
    output logic [3:0]  ss_page,
    input  logic        lid,            // the lid is closed (EXTKEYIN bit 7); opening it raises the ARM7's IF 22
    input  logic [11:0] keys,           // DS order: A B Sel Start Right Left Up Down R L X Y
    input  logic        mic, pen,
    input  logic [7:0]  pen_x,
    input  logic [7:0]  pen_y,
    input  logic        rtc_fw_we,       // (RTC_FW: the firmware's port, clk_bus)
    input  logic [15:0] rtc_fw_d,
    output logic [8:0]  rtc_fw_r,
    // KEY1 (nds_cart): the same port's write, its high half the card's answer; the command's bytes for SERV
    input  logic [15:0] k1_dh,
    output logic        k1_q,
    input  logic [2:0]  k1_sel,
    output logic [7:0]  k1_byte,
    input  logic        chen,           // CHEATS: Core Setting "Enable Cheats" On (static, nds_ss)
    input  logic        fw_boot,        // the firmware start-up, Core Setting "Skip Firmware" Off (static), the boot program's 0xF18 bit 1
    input  wire [2:0] weekday_delta,
    output wire [47:0] rtc_fields,
    output wire [2:0] rtc_weekday,
    output wire rtc_edit,
    input  logic        rtc_valid,
    input  logic [31:0] rtc_date,
    input  logic [31:0] rtc_time,
    // main RAM (4 MiB) and, from 0x400000, the 3D polygon store
    output logic        mr_req,
    output logic        mr_we,
    output logic [22:2] mr_addr,
    output logic [3:0]  mr_be,
    output logic [31:0] mr_wdata,
    input  logic        mr_ack,
    output logic        mr_n8,              // MR_BLOCK: a 32-byte block (8 read words; writes on mr_wnext)
    output logic        mr_n16,             // MR_B16: ... 64 bytes (nds_psram s_n16)
    output logic        mr_w4,              // G3D_BW: the 3D store's 4-word block write (nds_psram s_w4)
    input  logic        mr_wnext,
    // the 3D line ring's SDRAM ports (nds_gpu3d; core_top_ds RING)
    output logic        cw_valid,       // the display capture's word pairs for the SDRAM write FIFO (nds_vram CAP_CHAIN)
    output logic        cw_cap,             // CAP_CHAIN with CAP_DB 0: cw_valid is a captured pair, not a post (nds_vram cw_pair = cap_v = !cap_ready)
    output logic [23:0] cw_addr,
    output logic [31:0] cw_data,
    output logic [1:0]  cw_he,              // VR_PH: the word's halves to write
    input  logic        cw_ack,
    output logic        rg_wreq,
    output logic [23:0] rg_waddr,
    output logic [31:0] rg_wdata,
    input  logic        rg_wack,
    output logic        rg_rreq,
    output logic [23:0] rg_raddr,
    input  logic        rg_rack,
    input  logic        rg_rvalid,
    input  logic [31:0] rg_rdata,
    input  logic        rg_wdrained,        // every ring write so far has reached the SDRAM controller (core_top_ds bw_empty)
    input  logic [8:0]  rg_wfill,           // that FIFO's fill and pop count, mod 512 (nds_vram VR_PDRAIN, nds_g3d_ring FENCE; core_top_ds XA <= 8)
    input  logic [8:0]  rg_wpcnt,
    input  logic        mr_rvalid,
    input  logic [31:0] mr_rdata,
    // VRAM (656 KiB physical)
    output logic        vm_req,
    output logic        vm_we,
    output logic        vm_blk,
    output logic        vm_half,            // nds_vram VR_HB: the block request is 4 words, not 8
    output logic        vm_tex,             // nds_vram: the block request is a 3D texture/palette block (TX_HURRY)
    output logic [20:2] vm_addr,
    output logic [3:0]  vm_be,
    output logic [31:0] vm_wdata,
    input  logic        vm_ack,
    input  logic        vm_rvalid,
    input  logic [31:0] vm_rdata,
    // the external SRAM (256 KiB): ARM7 WRAM, shared WRAM, BIOS7
    // (nds_arm7_port); request held until done, read data with done
    output logic        fr_req,
    output logic        fr_pre,         // nds_fr_arb's owner: nds_sram AFREE
    output logic        fr_we,
    output logic [17:2] fr_addr,
    output logic [3:0]  fr_be,
    output logic [31:0] fr_wdata,
    input  logic        fr_done,
    input  logic        fr_last,        // nds_sram last (the burst's 4th word; 1 otherwise)
    output logic        fr_burst,       // nds_sram burst (the ARM7 port's fill: A7_XB)
    input  logic [31:0] fr_rdata,
    // boot images: 0 BIOS9, 1 BIOS7, 2 firmware; word reads
    output logic        sr_req,
    output logic [1:0]  sr_sel,
    output logic [19:2] sr_addr,
    input  logic        sr_ack,
    input  logic [31:0] sr_rdata,
    output wire         sr_we,          // (FWR) a byte write: sr_wd at sr_be
    output wire  [7:0]  sr_wd,
    output wire  [3:0]  sr_be,
    input  logic        gba_on,         // GBA_SLOT: a .gba is in the slot (static while the DS runs; clk_bus's, synchronous)
    input  logic        gba_ext,        // GBA_CART: the slot is the Pocket's cartridge (gba_on: it answered)
    output logic        gbx_req,        // GBA_CART: the cartridge's save byte at gbx_addr, held until gbx_ack
    output logic        gbx_we,
    output logic [15:0] gbx_addr,
    output logic [7:0]  gbx_wd,
    input  logic        gbx_ack,
    // cartridge ROM (16-byte reads; GBA_SLOT: the .gba's at 0x20000000 + its byte address too)
    output logic        cr_req,
    output logic [31:4] cr_addr,
    input  logic        cr_ack,
    input  logic        cr_rvalid,
    input  logic [31:0] cr_rdata,
    // video
    output logic        px_valid,
    output logic        px_eng,
    output logic [7:0]  px_line,
    output logic [7:0]  px_x,
    output logic [17:0] px_rgb,
    output logic        line_start,
    output logic [8:0]  vcount,
    output logic [15:0] powcnt1,
    output logic        disp_swap,       // the screens' POWCNT1 bit 15 for nds_video (G3D_SWROUTE: a late 3D frame's own)
    // sound: one stereo sample per output step (32,768 Hz), melonDS's 16-bit values
    output logic        aud_valid,
    output logic        aud_pre,        // the clock before aud_l/aud_r load (sound out_pre)
    output logic [31:0] snd_late,       // sound steps that started late (since reset)
    output logic [15:0] snd_wait_max,   // longest sound memory access, clk_sys cycles
    output logic [15:0] aud_l,
    output logic [15:0] aud_r,
    // status and debug
    input  logic        rs_pend,            // core_top_ds PWR_RESTART: switched off, the restart follows (no save state starts; 0: none)
    output logic        ss_busy,            // the save program is at work
    output logic        pwr_off,            // one clock: the game or the firmware switched the DS off (the power manager's register 0 bit 6)
    output logic        running,
    output logic        dbg_retire,
    output logic        dbg_tid,
    output logic [31:0] dbg_pc,
    output logic [31:0] dbg_cpsr,
    // diagnostics (docs/diag.md; NDSDiag connects them, the release build leaves them
    // unconnected): per clk_sys clock [0] ARM9 retire, [1] ARM9 halted, [2] ARM9 bus wait
    // main RAM, [3] DMA9 busy, [4] I fill start, [5] D fill start, [6] ARM9 bus wait GX
    // (0x04000400-7FF), [7] ARM9 bus wait other, [8] ARM7 retire, [9] ARM7 halted;
    // a block (n8) request rising, and its ack
    output wire  [9:0]  diag_c_ev,
    output wire         diag_f_start,
    output wire         diag_f_stop,
    output logic        dbg_wen,
    output logic [5:0]  dbg_wa,
    output logic [31:0] dbg_wd,
    output logic        mon_we,
    output logic [1:0]  mon_master,
    output logic        mon_cpu,
    output logic [31:0] mon_addr,
    output logic [3:0]  mon_be,
    output logic [31:0] mon_wdata,
    output logic        stat_late,
    output logic        hurry2d,        // nds_disp HURRY_AT (G2D_HURRY): the 2D engine's VRAM blocks are urgent
    output logic        rg_wlast,       // nds_gpu3d rg_wlast
    output logic        rg_hurry,       // nds_g3d_ring RH_AT (G3D_RH_AT): the ring's read is urgent
    // NDSDiag 2D (docs/diag.md; nds_disp): pruned when unconnected
    output wire  [4:0]  diag_d_ev,
    output wire  [15:0] diag_d_bgmax,
    output wire         diag_v_start,
    output wire         diag_v_stop,
    output wire         diag_l2d_v,
    output wire  [8:0]  diag_l2d_line,
    // NDSDiag geometry (docs/diag.md; nds_gpu3d): pruned when unconnected, 0 without 3D
    output wire  [7:0]  diag_g_ev,
    output wire  [31:0] diag_g_val,
    output wire  [15:0] diag_g_used,
    // NDSDiag raster (nds_gpu3d): 0 without 3D
    output wire  [10:0] diag_r_ev,
    output wire  [31:0] diag_r_val,
    output wire         diag_t_start,
    output wire         diag_t_stop,
    output wire         diag_l3d_v,
    output wire  [8:0]  diag_l3d_line
);
    // ---------------------------------------------------------------- clock phase
    logic tick;                         // the 33.51 MHz half of each pair of cycles
    always_ff @(posedge clk) tick <= rst ? 1'b0 : !tick;

    // ---------------------------------------------------------------- BIOS loader
    // BIOS9: 1K words, BIOS7: 4K words (BOOT_SRAM: then the boot ROM, 2K words, sel 3), from the boot image port
    logic        ld_busy, ld_done, ld_sel, ld_bt, ld_ss;      // ld_ss: the save states' program, 4K words at the image's 32 KiB
    logic [11:0] ld_a;
    logic        ld_we;
    logic [31:0] ld_d;
    logic        fw_req, fw_ack;
    logic [17:2] fw_addr;
    always_ff @(posedge clk) begin
        ld_we <= 1'b0;
        if (rst) begin
            ld_busy <= 1'b0; ld_done <= 1'b0; ld_sel <= 1'b0; ld_bt <= 1'b0; ld_ss <= 1'b0; ld_a <= 12'd0;
        end else if (!ld_done) begin
            if (!ld_busy) begin if (go) ld_busy <= 1'b1; end
            else if (sr_ack) begin ld_we <= 1'b1; ld_d <= sr_rdata; end
            else if (lw_done) begin
                if (!ld_sel && ld_a == 12'd1023) begin ld_sel <= 1'b1; ld_a <= 12'd0; end
                else if (BOOT_SRAM != 0 && ld_sel && !ld_bt && ld_a == 12'd4095) begin ld_bt <= 1'b1; ld_a <= 12'd0; end
                else if (BOOT_SRAM != 0 && ld_bt && !ld_ss && ld_a == 12'd2047) begin ld_ss <= 1'b1; ld_a <= 12'd0; end
                else if (BOOT_SRAM == 0 ? ld_sel && ld_a == 12'd4095 : ld_ss && ld_a == 12'd4095) begin ld_done <= 1'b1; ld_busy <= 1'b0; end
                else ld_a <= ld_a + 12'd1;
            end
        end
    end
    // BIOS9 and BIOS7 go to the SRAM: the next word waits for the last one's write
    logic        lw_v, lw_done;
    always_ff @(posedge clk)
        if (rst) lw_v <= 1'b0;
        else if (ld_we) lw_v <= 1'b1;
        else if (lw_done) lw_v <= 1'b0;
    wire ld_fin = ld_done && !lw_v && !ld_we;
    assign sr_req  = ld_busy ? !lw_v && !ld_we : fw_req;
    assign sr_sel  = ld_busy ? (ld_bt ? 2'd3 : {1'b0, ld_sel}) : 2'd2;
    assign sr_addr = ld_busy ? {4'd0, ld_ss, 1'b0, ld_a} : {2'd0, fw_addr};
    assign fw_ack  = !ld_busy && sr_ack;
    wire   fw_we;
    assign sr_we   = !ld_busy && fw_we;
    // Use enables, keeping memory completions, IRQs, input and the RTC live.
    // The board mutes and flushes the output filter while running is low.
    logic console_sleep = 1'b0;
    assign running = ld_fin && !console_sleep;

    // clk_2x's keeper while no double-pumped RAM uses it: one flop so the PLL output and its timing exist
    generate if (GPU3D == 0 || G3D_PUMP == 0) begin : g_c2keep
        (* preserve *) logic c2_keep = 1'b0;
        always_ff @(posedge clk_2x) c2_keep <= !c2_keep;
    end endgenerate

    // ---------------------------------------------------------------- CPUs
    logic        b9_req, b9_we, b9_ack;
    logic [31:0] b9_addr, b9_wdata, b9_rdata;
    logic [3:0]  b9_be, b9_tmr;
    logic        b9_gx;
    logic        a7_i_req, a7_i_ok, a7_d_req, a7_d_we, a7_d_ok;
    logic [31:0] a7_i_addr, a7_i_rdata, a7_d_addr, a7_d_wdata, a7_d_rdata;
    logic [3:0]  a7_d_be;
    logic        irq9, irq7, wake7;             // ARM7 HALTCNT: halt until IE & IF (melonDS HaltInterrupted)
    logic [1:0]  dma_busy;
    logic [1:0]  dg_halt, dg_fill;              // {ARM7, ARM9} halted; ARM9 {I, D} fill starts

    // ---------------------------------------------------------------- memories
    logic        exmem_o7;
    logic        exmem_g7;      // EXMEMCNT bit 7 (the GBA slot's owner) and bits 4:0 (its times)
    logic [4:0]  exmem_tm;
    // the GBA slot (GBA_SLOT): the fabric's request, nds_gbaslot's answer
    logic        gb_req, gb_ack, gb_dv, gb_rom;
    logic [25:0] gb_addr;
    logic [1:0]  wramcnt;
    // ARM7 fetch (port A), ARM7 data or fabric (port B)
    logic [10:0] p7_ib, p7_db;
    logic        p7_dboot;
    logic [10:0] f_boot_a;
    logic [31:0] f_wd;
    logic [31:0] boot_qa, boot_qb;
    wire         use_d = p7_dboot;          // port B to the ARM7 data side this cycle

    generate if (BOOT_SRAM == 0) begin : g_boot
        nds_tdp_ram #(.AW(11), .INIT(BOOTROM)) u_boot (.clk,
            .a_addr(p7_ib), .a_we(4'd0), .a_d(32'd0), .a_q(boot_qa),
            .b_addr(use_d ? p7_db : f_boot_a), .b_astall(1'b0), .b_we(4'd0), .b_d(32'd0), .b_q(boot_qb));
    end else begin : g_noboot
        assign boot_qa = 32'd0; assign boot_qb = 32'd0;     // (the ARM7 and the fabric read the SRAM copy)
    end endgenerate

    // the SRAM's clients
    // save states (nds_ss)
    logic        ss_trap, ss_mode, ss_ctrap, hv9;
    logic [6:0]  ss_rd;
    logic [6:0]  ss_gxpage;
    logic        ss_lid;
    // nds_ss decodes the ARM7's 0xC0 HALTCNT write, separately from
    // ordinary Halt (0x80). Its synthetic snapshot lid needs the next
    // VBlank for the FIQ trap, so leave that handshake free to progress.
    // wake7 = |(IE & IF) works even with IME off, also on the entry edge.
    always_ff @(posedge clk)
        console_sleep <= !rst && ss_rd[2] && !wake7 && !ss_lid &&
                         !ss_trap && !(|ss_rd[1:0]);
    logic [31:0] bootctl;
    logic        post9;                 // nds_io: the ARM9's POSTFLG
    logic        cart_k1;               // nds_cart: the card's KEY1 start-up still runs

    logic        x7_req, x7_we, x7_done, x7_stores, x7_burst, fx_req, fx_we, fx_done, fr_inv;
    logic [17:2] x7_addr, fx_addr, fr_inv_a;
    logic [3:0]  x7_be, fx_be;
    logic [31:0] x7_wdata, fx_wdata;
    nds_fr_arb #(.HS(A7_HS != 0 && CPU_FAST == 0)) u_frarb (.clk, .rst,
        .l_req(lw_v), .l_addr(ld_ss ? {4'b1001, ld_a} : ld_bt ? {5'b01111, ld_a[10:0]} : ld_sel ? {4'b0110, ld_a} : {6'b011100, ld_a[9:0]}), .l_wdata(ld_d), .l_done(lw_done),
        .a_req(x7_req), .a_we(x7_we), .a_addr(x7_addr), .a_be(x7_be), .a_wdata(x7_wdata), .a_stores(x7_stores), .a_burst(x7_burst),
        .a_done(x7_done),
        .f_req(fx_req), .f_we(fx_we), .f_addr(fx_addr), .f_be(fx_be), .f_wdata(fx_wdata), .f_done(fx_done),
        .inv(fr_inv), .inv_addr(fr_inv_a),
        .fr_req, .fr_pre, .fr_we, .fr_addr, .fr_be, .fr_wdata, .fr_done, .fr_last, .fr_burst);

    logic        f7_req, f7_we, f7_ack;
    logic [31:0] f7_addr, f7_wdata, f7_rdata;
    logic [3:0]  f7_be;
    generate if (ARM7_CACHE != 0 && CPU_FAST == 0) begin : g_a7mon
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation (+a7dbg): the ARM7's surroundings once it has retired
    // nothing for 2M cycles
    integer a7_quiet = 0;
    logic   a7_dbg = 1'b0, a7_said = 1'b0;
    initial a7_dbg = $test$plusargs("a7dbg");
    always_ff @(posedge clk) begin
        a7_quiet <= (dbg_retire && dbg_tid) ? 0 : a7_quiet + 1;
        if (a7_dbg && !a7_said && a7_quiet == 2000000) begin
            a7_said <= 1'b1;
            $display("a7dbg top: dma_busy %b fab st %0d tgt %0d mst %0d addr %h we %b | frarb own %0d a_req %b a_stores %b f_req %b fr_req %b",
                     dma_busy, u_fab.st, u_fab.tgt_q, u_fab.mst, u_fab.addr, u_fab.we, u_frarb.own, x7_req, x7_stores, fx_req, fr_req);
            $display("a7dbg top: a7 i_req %b i_ok %b i_addr %h d_req %b d_ok %b d_addr %h | p7 fl_v %b sf_n %0d xs_busy %b rp_v %b wb_v %b busy %b",
                     a7_i_req, a7_i_ok, a7_i_addr, a7_d_req, a7_d_ok, a7_d_addr, u_cpud.g_a7c.u_p7.fl_v, u_cpud.g_a7c.u_p7.sf_n, u_cpud.g_a7c.u_p7.xs_busy, u_cpud.g_a7c.u_p7.rp_v, u_cpud.g_a7c.u_p7.wb_v, u_cpud.g_a7c.u_p7.busy);
        end
    end
`endif
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation (+a7chk): a shadow of the SRAM, written by every writer
    // (ARM7 stores as the port accepts them, the others as they complete);
    // every cached ARM7 load and fetch must return its word. A byte nobody
    // has written since the start (a state import loads the SRAM directly)
    // is learnt from its first read; the known bytes are checked.
    logic [31:0] a7sh [0:65535];
    logic [3:0]  a7sk [0:65535];        // the shadow's known bytes
    logic        a7chk = 1'b0;
    integer      a7bad = 0;
    initial begin
        a7chk = $test$plusargs("a7chk");
        for (int i = 0; i < 65536; i++) begin a7sh[i] = 32'd0; a7sk[i] = 4'd0; end
    end
    // (re-read now and then: a loaded checkpoint brings the saving run's)
    logic [19:0] a7_rd = '0;
    always_ff @(posedge clk) begin
        a7_rd <= a7_rd + 1'b1;
        if (a7_rd == 20'd0) begin a7chk <= $test$plusargs("a7chk"); a7_dbg <= $test$plusargs("a7dbg"); end
    end
    function automatic logic [31:0] a7k_mask(input logic [3:0] k);
        return {{8{k[3]}}, {8{k[2]}}, {8{k[1]}}, {8{k[0]}}};
    endfunction
    wire [15:0] a7c_da = u_cpud.g_a7c.u_p7.da_xa[17:2], a7c_ia = u_cpud.g_a7c.u_p7.ia_xa[17:2];
    wire        a7c_d = a7_d_ok && u_cpud.g_a7c.u_p7.da_r == 2'd2 && !u_cpud.g_a7c.u_p7.da_w && !u_cpud.g_a7c.u_p7.prot_q;
    wire        a7c_i = a7_i_ok && u_cpud.g_a7c.u_p7.ia_r == 2'd2;
    always_ff @(posedge clk) if (a7chk) begin
        // reads first: learn the unknown bytes (writes this cycle land after them)
        if (a7c_d) begin
            if (((a7_d_rdata ^ a7sh[a7c_da]) & a7k_mask(a7sk[a7c_da])) != 0) begin
                a7bad <= a7bad + 1;
                if (a7bad < 8) $display("a7chk: load %h (SRAM %h) = %h, expected %h (known bytes %b)", a7_d_addr_q, u_cpud.g_a7c.u_p7.da_xa, a7_d_rdata, a7sh[a7c_da], a7sk[a7c_da]);
            end
            a7sh[a7c_da] <= a7_d_rdata; a7sk[a7c_da] <= 4'hF;
        end
        if (a7c_i) begin
            if (((a7_i_rdata ^ a7sh[a7c_ia]) & a7k_mask(a7sk[a7c_ia])) != 0) begin
                a7bad <= a7bad + 1;
                if (a7bad < 8) $display("a7chk: fetch SRAM %h = %h, expected %h (known bytes %b)", u_cpud.g_a7c.u_p7.ia_xa, a7_i_rdata, a7sh[a7c_ia], a7sk[a7c_ia]);
            end
            if (!(a7c_d && a7c_da == a7c_ia)) begin a7sh[a7c_ia] <= a7_i_rdata; a7sk[a7c_ia] <= 4'hF; end
        end
        if (u_cpud.g_a7c.u_p7.su_v && u_cpud.g_a7c.u_p7.da_xa[17:14] != 4'b0110)
            for (int b = 0; b < 4; b++) if (u_cpud.g_a7c.u_p7.su_be[b]) begin
                a7sh[u_cpud.g_a7c.u_p7.da_xa[17:2]][b*8 +: 8] <= u_cpud.g_a7c.u_p7.su_d[b*8 +: 8]; a7sk[u_cpud.g_a7c.u_p7.da_xa[17:2]][b] <= 1'b1;
            end
        if (fr_done && fr_we && u_frarb.own != 2'd2)
            for (int b = 0; b < 4; b++) if (fr_be[b]) begin a7sh[fr_addr][b*8 +: 8] <= fr_wdata[b*8 +: 8]; a7sk[fr_addr][b] <= 1'b1; end
    end
    logic [31:0] a7_d_addr_q;
    always_ff @(posedge clk) a7_d_addr_q <= a7_d_addr;
`endif
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation (+a7prof): the ARM7's port answers per access type, cumulative, every
    // 1,117,170 clocks (a 60 Hz frame): ok / refused (a refused request is replayed: one
    // waiting cycle). Types: fetch {SRAM-cached, main RAM, other}, data {SRAM-cached,
    // main RAM, sound I/O 0x04000400-5FF, other I/O, VRAM, other}; SRAM-cached split
    // into ARM7 WRAM, shared WRAM, BIOS7. Plus retired instructions and idle cycles.
    logic        a7p_on = 1'b0;
    initial a7p_on = $test$plusargs("a7prof");
    longint      a7p_ok [0:11], a7p_no [0:11], a7p_ret = 0, a7p_idle = 0, a7p_t = 0;
    initial for (int k = 0; k < 12; k++) begin a7p_ok[k] = 0; a7p_no[k] = 0; end
    logic        a7p_iv = 1'b0, a7p_dv = 1'b0, a7p_dw = 1'b0;
    logic [31:0] a7p_ia = '0, a7p_da = '0, a7p_lia = '0;
    integer      a7p_fd = 0;
    string       a7p_fn;
    initial if ($value$plusargs("a7trace=%s", a7p_fn)) begin a7p_fd = $fopen(a7p_fn, "w"); a7p_on = 1'b1; end
    function automatic int a7p_sram(input logic [31:0] a);   // 0 WRAM, 1 shared, 2 BIOS, -1 not cached
        if (a[31:14] == 18'd0) return 2;
        if (a[31:24] == 8'h03) return a[23] ? 0 : 1;
        return -1;
    endfunction
    function automatic int a7p_fk(input logic [31:0] a);
        int s = a7p_sram(a);
        if (s >= 0) return s;                                  // 0-2
        return a[31:24] == 8'h02 ? 3 : 4;
    endfunction
    function automatic int a7p_dk(input logic [31:0] a);
        int s = a7p_sram(a);
        if (s >= 0) return 5 + s;                              // 5-7
        if (a[31:24] == 8'h02) return 8;
        if (a[31:24] == 8'h04) return (a[23:0] >= 24'h400 && a[23:0] < 24'h600) ? 9 : 10;
        return 11;                                             // VRAM and the rest
    endfunction
    always_ff @(posedge clk) if (a7p_on) begin
        a7p_iv <= a7_i_req; a7p_ia <= a7_i_addr;
        a7p_dv <= a7_d_req; a7p_da <= a7_d_addr; a7p_dw <= a7_d_we;
        if (a7p_iv) begin if (a7_i_ok) a7p_ok[a7p_fk(a7p_ia)]++; else a7p_no[a7p_fk(a7p_ia)]++; end
        if (a7p_dv) begin if (a7_d_ok) a7p_ok[a7p_dk(a7p_da)]++; else a7p_no[a7p_dk(a7p_da)]++; end
        if (dbg_retire && dbg_tid) a7p_ret++;
        if (!a7_i_req && !a7_d_req) a7p_idle++;
        a7p_t++;
        // +a7trace=FILE: each answered access, "clock I|R|W address" (a fetch only when its word changes)
        if (a7p_fd != 0 && a7p_iv && a7_i_ok && a7p_ia != a7p_lia) begin
            $fdisplay(a7p_fd, "%0d I %h", a7p_t, a7p_ia); a7p_lia <= a7p_ia;
        end
        if (a7p_fd != 0 && a7p_dv && a7_d_ok) $fdisplay(a7p_fd, "%0d %s %h", a7p_t, a7p_dw ? "W" : "R", a7p_da);
        if (a7p_t % 1117170 == 0) begin
            $write("a7prof t=%0d ret=%0d idle=%0d", a7p_t, a7p_ret, a7p_idle);
            if (a7chk) $write(" a7chk_bad=%0d", a7bad);
            for (int k = 0; k < 12; k++) $write(" %0d/%0d", a7p_ok[k], a7p_no[k]);
            $write("\n");
        end
    end
`endif
    end endgenerate
`ifndef ALTERA_RESERVED_QIS
    // +vcmon: each VRAMCNT change (the 3D caches' flush) with the line it lands on and the new banks A-G
    bit vc_on;
    initial vc_on = $test$plusargs("vcmon");
    always_ff @(posedge clk) if (vc_on && vramcnt_chg) $display("vcmon: VRAMCNT change at line %0d: A-D %h E-G %h", vcount, vramcnt[31:0], vramcnt[55:32]);
    // +g3dmon: per frame, GX register writes, geometry output and swaps
    bit gm_on;
    integer gm_gx = 0, gm_po = 0, gm_pv = 0, gm_sw = 0;
    initial gm_on = $test$plusargs("g3dmon");
    if (GPU3D != 0) begin : g_gmon
        always_ff @(posedge clk) if (gm_on) begin
            if (gx_req && io_we && gx_ack) gm_gx++;
            if (g_3d.u_gpu3d.po_valid && g_3d.u_gpu3d.po_ready) begin if (g_3d.u_gpu3d.po_type) gm_pv++; else gm_po++; end
            if (g_3d.u_gpu3d.so_done) gm_sw++;
            if (line_start && vcount == 9'd0) begin
                $display("g3dmon gx_writes %0d polys %0d verts %0d swaps %0d powcnt1 %h", gm_gx, gm_po, gm_pv, gm_sw, powcnt1);
                gm_gx = 0; gm_po = 0; gm_pv = 0; gm_sw = 0;
            end
        end
    end
`endif
`ifndef ALTERA_RESERVED_QIS
`ifndef SYNTHESIS
    // +a9prof: per frame (clk_sys cycles), where the ARM9's time goes, from diag_c_ev: retired
    // instructions; halted (WFI / IntrWait); its own DMA busy; waiting on its bus by target
    // (main RAM, VRAM, GX registers and FIFO, other); the rest runs. Each cycle counts once,
    // in that order.
    bit a9p_on;
    wire a9p_stall, a9p_full, a9p_gbx, a9p_gbw;     // the GX front's stall, its 256 entries, the port's DMA word, not taken
    generate if (GPU3D != 0) begin : g_a9p
        assign a9p_stall = g_3d.u_gpu3d.u_geom.u_front.gx_stall, a9p_full = g_3d.u_gpu3d.u_geom.u_front.f == 9'd256;
        assign a9p_gbx = g_3d.u_gpu3d.g_busy && g_3d.u_gpu3d.g_dx, a9p_gbw = a9p_gbx && g_3d.u_gpu3d.g_wait;
    end else begin : g_a9p_no
        assign {a9p_stall, a9p_full, a9p_gbx, a9p_gbw} = '0;
    end endgenerate
    integer a9p_ret = 0, a9p_halt = 0, a9p_dma = 0, a9p_gx = 0, a9p_mr = 0, a9p_vr = 0, a9p_io = 0, a9p_cyc = 0;
    integer a9f [0:13];
    integer a9r [0:13];
    logic [1:0] a9_lastop = 0;     // the last op PSRAM accepted: 0 store write, 1 store read, 2 fabric write, 3 fabric read
    initial foreach (a9r[i]) a9r[i] = 0;
    initial foreach (a9f[i]) a9f[i] = 0;
    integer a9p_spin = 0, a9p_dmar = 0, a9p_div = 0, a9p_fl = 0, a9p_gxs = 0, a9p_dgxs = 0, a9p_f256 = 0, a9p_dxw = 0, a9p_dxn = 0, a9p_gdx = 0, a9p_gdw = 0;
    logic [31:0] a9p_pc = 0;
    initial a9p_on = $test$plusargs("a9prof");
    always_ff @(posedge clk) if (a9p_on) begin
        a9p_cyc++;
        if (diag_c_ev[0]) a9p_ret++;
        if (diag_c_ev[1]) a9p_halt++;
        else if (diag_c_ev[3]) a9p_dma++;
        else if (diag_c_ev[2]) a9p_mr++;
        else if (dg_wait && b9_addr[27:24] == 4'h6) a9p_vr++;
        else if (diag_c_ev[6]) a9p_gx++;
        else if (diag_c_ev[7]) a9p_io++;
        // +a9prof (Burnout study, docs/results/diag-storec-20261202): the not-halted cycles by the ARM9's last retired PC:
        // Burnout's ITCM DMA-to-GXFIFO routine's busy-waits (0x01FF8344-4F, 0x01FF8390-9B) and the rest of it
        // (0x01FF82B8-0x01FF83A7), the divide/sqrt helpers (0x02065900-0x02065BFF), the D-cache flush loop
        // (0x02060A70-0x02060A87)
        if (dbg_retire && !dbg_tid) a9p_pc = dbg_pc;
        // the GX front's stall (any cause: 256 entries, or the 511-entry store full) and the ARM9 DMA running through it
        if (a9p_stall) a9p_gxs++;
        if (a9p_stall && diag_c_ev[3]) a9p_dgxs++;
        if (a9p_full) a9p_f256++;
        // a DMA unit's GX word posted to the engine's port (DMA_GX) and waiting for it in S_GO (dx_ready low); the words
        // taken; the engine's port holding a posted word while the GX front is not taking it (g_wait)
        if (u_fab.gx_wait && u_fab.ugw) a9p_dxw++;
        if (a9p_gbx) a9p_gdx++;
        if (a9p_gbw) a9p_gdw++;
        if (u_fab.dx_valid && u_fab.dx_ready) a9p_dxn++;
        // the DMA read-ahead: starts, clocks waiting for main RAM (RA_MAIN), clocks streaming (RA_FILL), the fill's beats,
        // and the clocks from the first beat to the last
        if (u_fab.ra_start) a9r[0]++;
        if (u_fab.ra_st == 2'd1) a9r[1]++;
        if (u_fab.ra_st == 2'd2) a9r[2]++;
        if (u_fab.ra_st == 2'd2 && u_fab.mr_rvalid) a9r[3]++;
        if (u_fab.ra_st == 2'd2 && u_fab.fw != 3'd0) a9r[4]++;
        // the read-ahead waiting for main RAM (RA_MAIN) while the port is with the 3D store (O_B), with the fabric itself
        // (O_A: the PSRAM serving the request), or idle (O_NONE); the store's port time and urgent turns, whole frame
        if (u_fab.ra_st == 2'd1 && u_mrarb.own == 2'd2) a9r[5]++;
        if (u_fab.ra_st == 2'd1 && u_mrarb.own == 2'd1) a9r[6]++;
        if (u_fab.ra_st == 2'd1 && u_mrarb.own == 2'd0) a9r[7]++;
        if (u_mrarb.own == 2'd2) a9r[8]++;
        if (u_mrarb.b_req && u_mrarb.b_urg) a9r[9]++;
        if (u_mrarb.mr_req && u_mrarb.mr_ack) a9_lastop <= {u_mrarb.own == 2'd1, !u_mrarb.mr_we};
        if (u_fab.ra_st == 2'd1 && u_mrarb.own == 2'd1) a9r[10 + 32'(a9_lastop)]++;
        // the ARM9 DMA requesting (dm_req, not the ARM7's): granted in S_IDLE; held in S_IDLE by the sound side path, a
        // read-ahead it doesn't hit, the pace, another master's grant, or else; the fabric serving it by state (1-7);
        // the fabric serving another master
        if (u_fab.dm_req && !u_fab.dm_cpu) begin
            if (u_fab.st == 3'd0) begin
                if (u_fab.grant[0]) a9f[0]++;
                else if (u_fab.sd_busy) a9f[1]++;
                else if (u_fab.ra_busy && !u_fab.dm_hit) a9f[2]++;
                else if (u_fab.pc_hold) a9f[3]++;
                else if (u_fab.grant != 4'd0) a9f[4]++;
                else a9f[5]++;
            end else if (u_fab.mst == 2'd0) a9f[5 + 32'(u_fab.st)]++;
            else a9f[13]++;
        end
        if (!diag_c_ev[1]) begin
            if ((a9p_pc >= 32'h01FF8344 && a9p_pc <= 32'h01FF834F) || (a9p_pc >= 32'h01FF8390 && a9p_pc <= 32'h01FF839B)) a9p_spin++;
            else if (a9p_pc >= 32'h01FF82B8 && a9p_pc <= 32'h01FF83A7) a9p_dmar++;
            else if (a9p_pc >= 32'h02065900 && a9p_pc <= 32'h02065BFF) a9p_div++;
            else if (a9p_pc >= 32'h02060A70 && a9p_pc <= 32'h02060A87) a9p_fl++;
        end
        if (line_start && vcount == 9'd0) begin
            $display("a9prof cyc %0d retired %0d halt %0d dma %0d bus_gx %0d bus_mainram %0d bus_vram %0d bus_other %0d run %0d pc_dmaspin %0d pc_dmaroutine %0d pc_div %0d pc_flush %0d gx_stall %0d dma_in_gx_stall %0d fifo256 %0d dx_wait %0d dx_words %0d port_busy %0d port_wait %0d",
                     a9p_cyc, a9p_ret, a9p_halt, a9p_dma, a9p_gx, a9p_mr, a9p_vr, a9p_io,
                     a9p_cyc - a9p_halt - a9p_dma - a9p_gx - a9p_mr - a9p_vr - a9p_io, a9p_spin, a9p_dmar, a9p_div, a9p_fl, a9p_gxs, a9p_dgxs, a9p_f256, a9p_dxw, a9p_dxn, a9p_gdx, a9p_gdw);
            $display("a9fab grant %0d hold_snd %0d hold_ra %0d hold_pace %0d hold_other %0d hold_else %0d go %0d ram %0d main %0d fill %0d wait %0d done %0d fr %0d other_master %0d",
                     a9f[0], a9f[1], a9f[2], a9f[3], a9f[4], a9f[5], a9f[6], a9f[7], a9f[8], a9f[9], a9f[10], a9f[11], a9f[12], a9f[13]);
            foreach (a9f[i]) a9f[i] = 0;
            $display("a9ra starts %0d main_wait %0d fill %0d beats %0d first_to_last %0d wait_store %0d wait_own %0d wait_idle %0d store_port %0d store_urg %0d own_after_store_wr %0d own_after_store_rd %0d own_after_fab_wr %0d own_after_fab_rd %0d", a9r[0], a9r[1], a9r[2], a9r[3], a9r[4], a9r[5], a9r[6], a9r[7], a9r[8], a9r[9], a9r[10], a9r[11], a9r[12], a9r[13]);
            foreach (a9r[i]) a9r[i] = 0;
            a9p_ret = 0; a9p_halt = 0; a9p_dma = 0; a9p_gx = 0; a9p_mr = 0; a9p_vr = 0; a9p_io = 0; a9p_cyc = 0;
            a9p_spin = 0; a9p_dmar = 0; a9p_div = 0; a9p_fl = 0; a9p_gxs = 0; a9p_dgxs = 0; a9p_f256 = 0; a9p_dxw = 0; a9p_dxn = 0; a9p_gdx = 0; a9p_gdw = 0;
        end
    end
`endif
`endif
    // the CPUs and the ARM7's port (caches with ARM7_CACHE=1), on clk_cpu with CPU_FAST
    // the CPU reset as a register so it can go on a global line (one LAB input
    // freed in every LAB it reaches, #817): the CPUs leave reset one clk after
    // ld_fin instead of with it, the loader's handover only
    reg cpu_rst_q = 1'b1;
    always_ff @(posedge clk) cpu_rst_q <= rst || !ld_fin;
    // the same reset, two more copies kept apart so the fitter places each by its own CPU (#2309: cpu_rst_q -> arm9_core
    // eu.imm -0.240 ns, a reset register far from the execute stage; -> arm7_ds -> the ARM7 port's rp_a +0.215 ns)
    (* preserve, dont_merge *) reg cpu_rst9_q = 1'b1;
    (* preserve, dont_merge *) reg cpu_rst7_q = 1'b1;
    always_ff @(posedge clk) begin cpu_rst9_q <= rst || !ld_fin; cpu_rst7_q <= rst || !ld_fin; end
    cpu_domain #(.CPU_TM(CPU_TM), .A9_CUT(A9_CUT), .A7_CUT(A7_CUT), .A7_ER(A7_ER), .A7_XB(A7_XB), .A7_HS(A7_HS), .A7_DW(A7_DW), .A7_ITD(A7_ITD), .A9_ITCLK(A9_ITCLK), .CPU_FAST(CPU_FAST), .ARM9_WAYS(GPU3D ? 2 : 4), .ARM9_IWAYS(A9_IWAYS), .ARM7_CACHE(ARM7_CACHE),
                 .A7_IL(A7_IL), .A7_DL(A7_DL), .A7_TPUMP(A7_TPUMP), .A7_IW(A7_IW), .A9_RF(A9_RF), .A9_BURST(A9_BURST), .A9_EVB(A9_EVB), .A9_EARLYD(A9_EARLYD), .A9_RDP(A9_RDP), .A7_BOOTF(BOOT_SRAM), .A9_OPT(A9_OPT), .A9_XD(A9_XD), .A9_XI(A9_XI), .MR_BLOCK(MR_BLOCK), .A9_SOLO(A9_SOLO)
`ifdef FAB_BW_MUT
                 , .A9_EVBW(1)   // (mutant: the ARM9 drains its evictions as block writes; nds_fabric's check fires)
`else
                 , .A9_EVBW(0)
`endif
                 ) u_cpud (
        .clk, .clk_cpu, .clk_2x, .clk_sys_e, .rst, .cpu_rst(cpu_rst_q), .cpu_rst9(cpu_rst9_q), .cpu_rst7(cpu_rst7_q),
        .run({!dma_busy[1], !console_sleep && (DMA9_RUN != 0 || !dma_busy[0])}), .irq({irq7, irq9}), .fiq({ss_trap || CHEATS != 0 && ss_ctrap, ss_trap}), .hivecs9(hv9), .wake7, .wramcnt,
        .b9_n8, .b9_rvalid, .b9_wnext, .b9_req, .b9_we, .b9_addr, .b9_wdata, .b9_be, .b9_tmr, .b9_gx, .b9_ack, .b9_pre, .b9_rdata,
        .p7_ib, .boot_qa, .p7_db, .p7_dboot, .boot_qb,
        .x7_req, .x7_we, .x7_addr, .x7_be, .x7_wdata, .x7_stores, .x7_burst, .x7_done, .x7_rdata(fr_rdata),
        .fr_inv, .fr_inv_a,
        .f7_req, .f7_we, .f7_addr, .f7_be, .f7_wdata, .f7_ack, .f7_rdata,
        .mon_we, .mon_addr,
        .dbg_wen, .dbg_wa, .dbg_wd, .dbg_retire, .dbg_tid, .dbg_pc, .dbg_cpsr, .dbg_halt(dg_halt), .dg_fill(dg_fill));
`ifndef ALTERA_RESERVED_QIS
    // (the ARM7 port's pipeline side, for the simulation monitors below)
    assign a7_i_req = u_cpud.a7_i_req; assign a7_i_ok = u_cpud.a7_i_ok; assign a7_i_addr = u_cpud.a7_i_addr;
    assign a7_i_rdata = u_cpud.a7_i_rdata; assign a7_d_req = u_cpud.a7_d_req; assign a7_d_ok = u_cpud.a7_d_ok;
    assign a7_d_addr = u_cpud.a7_d_addr; assign a7_d_rdata = u_cpud.a7_d_rdata;
`endif

    // ---------------------------------------------------------------- fabric
    logic        sn_req, sn_we, sn_ack;
    logic [31:0] sn_addr, sn_wdata, sn_rdata;
    logic        snd_ack;
    logic [31:0] snd_rdata;
    logic        dm_req, dm_we, dm_cpu, dm_size32, dm_ack, dm_pair;
    logic [31:0] dm_addr, dm_wdata, dm_rdata, dm_dst, dm_src;
    logic        dm_unit, dm_more;
    logic        dx_valid, dx_ready, dx_idle;     // DMA_GX: a unit's word posted to the geometry engine
    logic        io_cr;          // nds_fabric IOHQ
    logic        io_req, io_pre, io_tmr, io_cpu, io_we, io_ack;
    logic        gx_park, gxp_done;                 // nds_fabric GX_REL: the parked geometry read
    logic [31:0] gxp_rdata;
    logic [3:0]  io_be;
    logic [23:2] io_addr;
    logic [31:0] io_wdata, io_rdata;
    logic        vc_req, vc_cpu, vc_we, vc_ack, vc_dma, vc_wack, vc_wpost, vc_n8, vc_rv;
    logic [23:2] vc_addr;
    logic [3:0]  vc_be;
    logic [31:0] vc_wdata, vc_rdata;
    logic        pal_we, oam_we;
    // main RAM: the fabric and the 3D polygon store
    logic        fm_req, fm_we, fm_ack, fm_rvalid, g3_req, g3_we, g3_ack, g3_rvalid, g3_urg;
    logic        g3_n8, g3_w4, g3_wnext;          // G3D_BW: the store's blocks
    logic        fm_n8, fm_wnext;
    // the ARM9's block requests (MR_BLOCK; arm9_mem's side connects b9_n8)
    logic        b9_n8, b9_rvalid, b9_wnext, b9_pre;

    // diagnostics (outputs diag_*, docs/diag.md): plain wires, pruned when unconnected
    logic        dg_b9q;
    wire         dg_wait = b9_req && !b9_ack;
    wire         dg_mr   = b9_addr[27:24] == 4'h2;
    wire         dg_gx   = b9_addr[27:24] == 4'h4 && b9_addr[23:12] == 12'h000 && b9_addr[11:10] == 2'b01;
    always_ff @(posedge clk) dg_b9q <= b9_req && b9_n8;
    assign diag_c_ev = {dg_halt[1], dbg_retire && dbg_tid, dg_wait && !dg_mr && !dg_gx, dg_wait && dg_gx,
                        dg_fill[0], dg_fill[1], dma_busy[0], dg_wait && dg_mr, dg_halt[0], dbg_retire && !dbg_tid};
    assign diag_f_start = b9_req && b9_n8 && !dg_b9q;
    assign diag_f_stop  = b9_ack && b9_n8;
    logic [21:2] fm_addr;
    wire         fm_w4;                  // A9_WG: a 4-word block write
    wire         fm_n16;                 // MR_B16: nds_fabric DMA_B16's 64-byte read-ahead
    wire  [1:0]  dm_ln;
    logic [22:2] g3_addr;
    logic [3:0]  fm_be;
    logic [31:0] fm_wdata, g3_wdata;
    nds_mr_arb #(.B_BLK(GPU3D != 0 && (G3D_BW & 3) != 0), .A_N16(MR_B16 != 0), .FG(MR_FG != 0)) u_mrarb (.clk, .rst,
        .a_req(fm_req), .a_we(fm_we), .a_addr(fm_addr), .a_be(fm_be), .a_wdata(fm_wdata), .a_ack(fm_ack), .a_rvalid(fm_rvalid), .a_n8(fm_n8), .a_w4(fm_w4), .a_n16(fm_n16), .a_wnext(fm_wnext),
        .b_req(g3_req), .b_we(g3_we), .b_addr(g3_addr), .b_wdata(g3_wdata), .b_urg(g3_urg), .b_n8(g3_n8), .b_w4(g3_w4),
        .b_ack(g3_ack), .b_rvalid(g3_rvalid), .b_wnext(g3_wnext),
        .mr_req, .mr_we, .mr_addr, .mr_be, .mr_wdata, .mr_ack, .mr_rvalid, .mr_n8, .mr_n16, .mr_w4, .mr_wnext);
    logic [8:0]  po_waddr;
    logic [31:0] po_wdata;
    logic [3:0]  po_be;
    logic [31:0] pal_cq, oam_cq;
    logic        oam_cre, oam_cgnt;
    logic [7:0] io_tmr_oh;               // timer writes, decoded by the fabric on its grant edge
    logic io_cart_hit;
    logic [2:0] io_cart_reg;
    assign ss_busy = ss_mode;
    assign ss_took = ss_lid;
    nds_ss #(.CHEATS(CHEATS), .DEFER(SS_DEFER != 0), .BOOT(SS_BOOT != 0)) u_ss (.st(!post9 || bootctl[0] || cart_k1), .clk, .rst, .io_req, .io_we, .io_cpu, .io_be, .io_addr, .io_wdata, .rd_bits(ss_rd), .vbl(line_start && vcount == 9'd192), .wake7, .k1(cart_k1), .off(rs_pend), .hv(SS_IF == 0 || hv9), .svw(ss_svw), .c9rst(cpu_rst_q), .rn(ss_rn), .other(ss_other), .tsv(ss_tsv), .tack(ss_tack), .fls(ss_fls), .prq(ss_prq), .gone(ss_gone), .blk(ss_blk), .rerun(ss_rerun), .lid(ss_lid), .trap(ss_trap), .chen, .ctrap(ss_ctrap), .mode(ss_mode), .page(ss_page),
        .gxpage(ss_gxpage),
        .clk_74a, .start(ss_start), .load(ss_load), .ack(sst_ack), .busy(sst_busy), .ok(sst_ok), .err(sst_err), .pages(ss_pages), .prog(ss_prog), .rd_run(ss_run));
    // A9_BW 0: cpu_domain's A9_EVBW is 0 (above), so the ARM9's blocks are line fills only (arm9_mem b_n8 in S_FILL /
    // S_IFILL, b_we 0 there): the fabric's block-write path is not built (aa-grind 2026-12-19)
    wire  [1:0]  wf_vr;           // RDZ: a WiFi read's halves that are nds_vram's word (WIFI 3)
    logic        gx_on;           // RDZ: the 3D engine's answer (its word is gxp_rdata)
    logic [15:0] io_rdlo;         // RDZ: the I/O words of the lower half that are not in io_rdata
    nds_fabric #(.PWL((FAB_TM & 512) != 0), .RDZ((GL_CUT & 1024) != 0), .BLK_ST(BLK_ST), .DMA_WG(DMA_WG), .A9_WG(A9_WG), .SS_FRO(SS_FRO), .UGA((FAB_TM & 128) != 0 ? 1 : 0), .FQ3((FAB_TM & 32) != 0 ? 1 : 0), .GSEL((FAB_TM & 4) != 0 ? 1 : 0), .UGO((FAB_TM & 8) != 0 ? 1 : 0), .IOHQ((FAB_TM & 16) != 0 ? 1 : 0), .ACKQ((CPU_TM & 32) != 0 ? 1 : 0), .RA_ADD1((GL_CUT & 2) != 0 ? 1 : 0), .SQ_M10K((GL_CUT & 32) != 0 ? 1 : 0), .PWSD((GL_CUT & 64) != 0 ? 1 : 0), .CHEATS(CHEATS), .DMA_B16(MR_B16), .SS_Q(SS_Q), .SQ_T(FAB_TM & 1), .DMA_PCR(DMA_PCR), .A9_CWF((A9_OPT >> 30) & 1), .MR_BLOCK(MR_BLOCK), .A9_BW(0), .BOOT_SRAM(BOOT_SRAM), .OAM_SHARE(OAM_SHARE), .A7_IO(A7_IO), .DMA_FAST(DMA_UNIT != 0), .DMA_RA(DMA_RA), .DMA_B8(DMA_B8), .DMA_PACE(DMA_PACE), .DMA_RAW(DMA_RAW), .DMA_VRP(DMA_VRP), .DMA_PACE_GX(DMA_PACE_GX), .DMA_GX(GPU3D != 0 ? DMA_GX : 0), .DMA_PW(DMA_PW), .PO_WD(PO_WD), .DMA_IOF(DMA_IOF), .GX_REL(GX_REL), .DMA_PMM(DMA_PMM), .A7_FIRST(A7_FIRST), .DMA_UALL(DMA_UNIT != 0 && DMA_UALL != 0 ? 1 : 0), .GBA_SLOT(GBA_SLOT)) u_fab (.clk, .rst, .wramcnt, .pb_busy(use_d),
        .dm_req, .dm_we, .dm_cpu, .dm_size32, .dm_addr, .dm_src, .dm_pair, .dm_unit, .dm_ln, .dm_more, .dm_dst, .dx_valid, .dx_ready, .dx_idle, .dm_wdata, .dm_ack, .dm_rdata,
        .a9_req(b9_req && !(DMA9_RUN != 0 && dma_busy[0])), .a9_we(b9_we), .a9_addr(b9_addr), .a9_be(b9_be), .a9_tmr(b9_tmr), .a9_gx(b9_gx), .a9_wdata(b9_wdata),
        .a9_ack(b9_ack), .a9_pre(b9_pre), .a9_rdata(b9_rdata), .a9_n8(b9_n8), .a9_rvalid(b9_rvalid), .a9_wnext(b9_wnext),
        .a7_req(f7_req), .a7_we(f7_we), .a7_addr(f7_addr), .a7_be(f7_be), .a7_wdata(f7_wdata),
        .a7_ack(f7_ack), .a7_rdata(f7_rdata),
        .sn_req(sn_req), .sn_we(sn_we), .sn_addr(sn_addr), .sn_wdata(sn_wdata), .sn_ack(sn_ack), .sn_rdata(sn_rdata),
        .mr_req(fm_req), .mr_we(fm_we), .mr_addr(fm_addr), .mr_be(fm_be), .mr_wdata(fm_wdata),
        .mr_ack(fm_ack), .mr_rvalid(fm_rvalid), .mr_rdata, .mr_n8(fm_n8), .mr_w4(fm_w4), .mr_n16(fm_n16), .mr_wnext(fm_wnext),
        .ss_mode, .ss_win(|ss_rd[1:0]), .ch_win(ss_ctrap), .fx_req, .fx_we, .fx_addr, .fx_be, .fx_wdata, .fx_done, .fx_rdata(fr_rdata),
        .boot_addr(f_boot_a), .boot_q(boot_qb), .ram_wdata(f_wd),
        .io_cart_hit, .io_cart_reg, .io_req, .io_cr, .io_pre, .io_tmr, .io_cpu, .io_we, .io_be, .io_addr, .io_wdata, .io_ack, .io_rdata, .gx_park, .gxp_done, .gxp_rdata,
        .vr_req(vc_req), .vr_cpu(vc_cpu), .vr_dma(vc_dma), .vr_we(vc_we), .vr_addr(vc_addr), .vr_be(vc_be),
        .vr_wdata(vc_wdata), .vr_ack(vc_ack), .vr_wack(vc_wack), .vr_wpost(vc_wpost), .vr_n8(vc_n8), .vr_rv(vc_rv), .vr_rdata(vc_rdata),
        .gb_on(GBA_SLOT != 0 && gba_on), .gb_own7(exmem_g7), .gb_req, .gb_addr, .gb_ack, .gb_dv, .gb_rom, .gb_rdata(cr_rdata), .wf_vr, .gx_on, .io_rdlo,
        .pal_we, .oam_we, .po_waddr, .po_wdata, .po_be, .pal_cq, .oam_cre, .oam_cgnt, .oam_cq,
        .mon_we, .mon_master, .mon_cpu, .mon_addr, .mon_be, .mon_wdata, .io_tmr_oh);

    // ---------------------------------------------------------------- I/O
    logic        sys_req, disp_req, cart_req, spi_req, rtc_req, snd_req;
    logic [2:0]  cart_reg;
    logic [31:0] sys_rdata, disp_rdata, cart_rdata, spi_rdata, rtc_rdata;
    logic [1:0]  powcnt2, vramstat;
    logic [71:0] vramcnt;
    logic        irq_key9, irq_key7, gx_irq_stub, pen_down;
    logic [1:0]  pow2d;           // POWCNT1 bits 9 and 1 for nds_disp (nds_io PWC)
    logic        gx_req, gx_ack, gx_ovf, gx_udf, gx_irq, gx_dma_low;
    logic        wf_req, wf_ack, wf_irq;
    logic [31:0] wf_rdata;
    logic [31:0] gx_rdata;
    logic [15:0] disp3dcnt;
    logic [13:0] tsc_kx, tsc_ky, tsc_ox, tsc_oy;   // touch calibration (nds_io 0xF08/0xF0C) for nds_spi
    logic        vr_wb_busy;      // nds_vram: acked VRAM writes still wait (nds_io holds a VRAMCNT write)
    logic        mrx_sel, mrx_req;        // GL_CUT 256: nds_io's mirror words lie in nds_sys's register RAM
    logic [3:0]  mrx_i, mrx_be;
    logic [31:0] mrx_mk, mrx_or;
    localparam bit RDZ = (GL_CUT & 1024) != 0;    // the I/O words are 0 outside their answers (nds_io, nds_sys, nds_spi, nds_fabric RDZ; the sound word below)
    logic        sys_rd, wf_on;
    // synthesis translate_off
    initial if (RDZ && WIFI != 3 && WIFI != 0) $fatal(1, "nds_top: RDZ takes WiFi reads as WIFI 3 gives them");
    // synthesis translate_on
    nds_io #(.RDZ(RDZ), .A7P((FAB_TM & 64) != 0), .MR_X((GL_CUT & 256) != 0), .PWC((TSP_2D & 2) != 0), .NO_ID((GL_CUT & 1) != 0), .CART_EARLY(1), .DISP_EARLY(1)) u_io (.clk, .rst, .io_pre, .io_cart_hit, .io_cart_reg,
        .mrs_o(mrx_sel), .mrr_o(mrx_req), .mri_o(mrx_i), .mrb_o(mrx_be), .mrm_o(mrx_mk), .mrv_o(mrx_or),
        .io_req, .io_cpu, .io_we, .io_be, .io_addr, .io_wdata, .io_ack, .io_rdata,
        .sys_rd, .wf_on, .gx_on, .io_rdlo, .sys_req, .sys_rdata, .disp_req, .disp_rdata, .cart_req, .cart_reg, .cart_rdata,
        .spi_req, .spi_rdata, .rtc_req, .rtc_rdata,
        .snd_req, .snd_ack, .snd_rdata, .snd_real(SOUND != 0),
        .gx_req, .gx_ack, .gx_rdata, .gx_real(GPU3D != 0), .gx_park, .gxp_done, .gxp_rdata, .gx_ovf, .gx_udf, .disp3dcnt_o(disp3dcnt), .tsc_kx, .tsc_ky, .tsc_ox, .tsc_oy,
        .wf_req, .wf_ack, .wf_rdata,
        .keys, .pen_down, .ss_rd, .lid_closed(lid || ss_lid), .rom_size, .mem_dirty, .fw_boot, .save_info, .rtc_valid, .rtc_date, .rtc_time, .vramstat, .vr_busy(vr_wb_busy),
        .powcnt1, .pow2d, .powcnt2, .exmem_o(exmem_o7), .exmem_g7, .exmem_tm, .wramcnt, .vramcnt, .vramcnt_chg, .bootctl, .post9,
        .halt7(), .irq_key9, .irq_key7, .gx_irq(gx_irq_stub));

    // display
    logic [1:0]  irq_vbl, irq_hbl, irq_vct;
    logic        dma_hbw;
    logic        dma_vbl, dma_hbl, dma_dst, dma_dstop, dma_mmstop, frame_start;
    logic        g_req, g_ack, g_rvalid, d_req, d_ack, d_rvalid, t_req, t_ack, t_rvalid;
    logic        t_half, g_half;     // G3D_TCHB: the texture block is 16 bytes
    logic [1:0]  t_word;             // G3D_TCWF: the texture block's first 64-bit beat
    gpu2d_pkg::blk_t g_blk, d_blk, t_blk;
    logic [1:0]  d_word, g_word;      // the 2D block's first 64-bit word (0: the removed G2D_CWF)
    logic        l3d_go;
    logic [7:0]  l3d_line, l3d_raddr;
    logic [31:0] l3d_rdata;
    logic [63:0] g_rdata;
    logic        cap_we, cap_ready;
    assign cw_cap = CAP_CHAIN != 0 && CAP_DB == 0 && !cap_ready;
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk) if (CAP_CHAIN != 0 && CAP_DB == 0 && !rst && cw_cap !== u_vram.cw_pair) $error("nds_top: cw_cap %b is not nds_vram's cw_pair", cw_cap);
`endif
    logic [17:0] cap_addr;
    logic [15:0] cap_data;
    wire  [3:0]  lcdc_ab = {vramcnt[31] && vramcnt[26:24] == 3'd0, vramcnt[23] && vramcnt[18:16] == 3'd0,
                            vramcnt[15] && vramcnt[9:8] == 2'd0, vramcnt[7] && vramcnt[1:0] == 2'd0};
    // a VRAM write (CPU or DMA) or a VRAMCNT change: the 2D engine's caches start over
    logic        vramcnt_chg;
    // G2D_WSPLIT: the BG views are 0x06000000-0x063FFFFF (vc_addr[23:22] 0), the OBJ views 0x06400000-0x067FFFFF (1);
    // a write through one reaches only banks mapped there, which the other side never reads
    wire vc_wr = (vc_req && vc_we && vc_ack) || vc_wpost;   // (DMA_VRP: a write taken in the fabric's S_GO)
    // G2D_WSPLIT: the decode of which 2D caches a write restarts is gpu2d_wdec (rtl/gpu2d/gpu2d.sv); G2D_WSPLIT 3: only
    // a write in the visible lines makes an engine volatile, a BG-view write in VBlank restarts the BG caches once
    // (Golden Sun on the Pocket: NDSDiagGS2, docs/results/gsdd-stats-wsplit-20261127)
    wire vram_wr = vc_wr || vramcnt_chg;     // G2D_WSPLIT 0
    wire vc_vbl = vcount >= 9'd192;
    // the 3D caches start over only on a VRAMCNT change: the CPU port (and
    // DMA) reaches the ARM7, BG, OBJ and LCDC views only (nds_vram), so no
    // write lands in a bank mapped as texture or texture palette
    wire g3d_flush = vramcnt_chg;
    // G2D_ABL_BLK (simulation only, never synthesized; rc7-ablate 578b5c883 ported): the 2D engine's 32-byte block
    // reads free: acked when asked, never on the VRAM port, the four beats in the next four clocks from the SDRAM
    // model at the VRAMCNT mapping now (the 3D blocks keep the port)
`ifdef G2D_ABL_BLK
    logic        ab_d_rv = 1'b0;
    logic [63:0] ab_d_rd;
    logic [63:0] ab_dq [$];
    always @(posedge clk) begin
        if (d_req) begin
            logic [23:0] vo; logic [20:0] r; logic [31:0] w [0:7];
            vo = u_vram.abl_gvo(d_blk);
            for (int k = 0; k < 8; k++) begin
                r = u_vram.resolve(vramcnt, vo[23:20], vo[19:0] + 20'(4 * k));
                w[k] = r[20] ? $root.tb_ds_pocket.sd_peek32(24'(r[19:2])) : 32'd0;
            end
            for (int k = 0; k < 4; k++) ab_dq.push_back({w[2 * k + 1], w[2 * k]});
        end
        if (ab_dq.size() != 0) begin ab_d_rv <= 1'b1; ab_d_rd <= ab_dq.pop_front(); end
        else ab_d_rv <= 1'b0;
    end
  `define ABL_AREQ 1'b0
  `define ABL_DACK d_req
  `define ABL_DRV ab_d_rv
  `define ABL_VRD ab_d_rd
`else
  `define ABL_AREQ d_req
  `define ABL_DACK d_ack
  `define ABL_DRV d_rvalid
  `define ABL_VRD g_rdata
`endif
    logic [1:0] bl_off, eng_dark;       // the screens' backlights off {upper, lower}; the same by engine {B, A}
    wire hurry2d_a;                 // hurry2d's own register for the block arbiter
    nds_disp #(.RDZ(RDZ), .LBX((MEM_CUT & 1) != 0), .OMQ((TSP_2D & 256) != 0), .PRQ((TSP_2D & 128) != 0), .HBD(G2D_HBD != 0), .HBE(G2D_HBE != 0), .REFS_FE((RAM_MOVE & 64) != 0), .REFS_FE_S((RAM_MOVE & 128) != 0), .AR_RAM(DISP_AR_RAM != 0), .OAM_CPU(OAM_SHARE != 0), .WST_RF(G2D_WST_RF != 0), .TEX_IDXW(G2D_TEX_IDXW), .MOSAIC(G2D_MOSAIC != 0), .CAPTURE(G2D_CAPTURE != 0), .TAG_MLAB(G2D_TAG_MLAB != 0), .HURRY_AT(G2D_HURRY), .CBD(G2D_CBD != 0), .SZR((TSP_2D & 1) != 0), .CBQ((TSP_2D & 32) != 0), .PFN((TSP_2D & 8) != 0), .ER(G2D_ER != 0), .OTEX_IDXW(G2D_OTEX_IDXW), .OPFT(G2D_OPFT != 0), .CWF(0 != 0), .CFL(G2D_CFL != 0), .THASH(G2D_THASH), .EHASH(G2D_EHASH != 0), .AMF(0 >= 2 ? 0 - 1 : 0), .WSPLIT(G2D_WSPLIT)) u_disp (.hurry2d, .hurry2d_a, .clk, .rst, .vram_wr, .w_v(vc_wr), .w_arm7(vc_cpu), .w_view(vc_addr[23:21]), .w_vbl(vc_vbl), .w_chg(vramcnt_chg),
        .console_sleep, .io_req(disp_req), .io_cpu, .io_we, .io_be, .io_addr(io_addr[12:2]), .io_wdata, .io_rdata(disp_rdata),
        .powcnt1({powcnt1[15:10], pow2d[1], powcnt1[8:2], pow2d[0], powcnt1[0]}), .lcdc_ab, .vcount, .line_start,
        .irq_vblank(irq_vbl), .irq_hblank(irq_hbl), .irq_vcount(irq_vct),
        .dma_vblank(dma_vbl), .dma_hblank(dma_hbl), .dma_hb_wait(dma_hbw), .dma_dstart(dma_dst), .dma_dstop, .dma_mmstop, .frame_start,
        .vr_req(d_req), .vr_blk(d_blk), .vr_word(d_word), .vr_ack(`ABL_DACK), .vr_rvalid(`ABL_DRV), .vr_rdata(`ABL_VRD),
        .l3d_go, .l3d_line, .l3d_raddr, .l3d_rdata,
        .cap_we, .cap_addr, .cap_data, .cap_ready,
        .pal_we, .oam_we, .po_waddr, .po_wdata, .po_be, .pal_cq, .oam_cre, .oam_cgnt, .oam_cq,
        .px_valid, .px_eng, .px_line, .px_x, .px_rgb, .eng_dark, .stat_late,
        .diag_d_ev, .diag_d_bgmax, .diag_v_start, .diag_v_stop, .diag_l2d_v, .diag_l2d_line);

    // G3D_SWROUTE: the screens of a 3D frame shown late. Dual-screen 3D games flip POWCNT1 bit 15 every frame and
    // pair each 3D frame with the flip of the frame the DS shows it in (the one after the VBlank that takes its swap).
    // When the engine sorts a swap after the DS model took it (SWHOLD, SWPC: the engine behind) its frame shows a
    // frame late, and with the live bit on the other screen (GS title, MKDS intro: the views swap screens). So a
    // swap the model takes at a VBlank is tagged with its DS display frame (fc + 1); the tag moves to the bank when
    // the engine's sort ends, to the frame that draws it at its start; at line 0 a frame whose shown 3D is older
    // than the model's newest swap takes its tag's bit 15 (bh) instead of the live one. On time (the shown tag the
    // newest), with no 3D frame started, or with nothing taken: the live bit, as before. nds_video takes the bit per
    // line (the DS's rule), so the frame's choice is made at line 0 and held for its lines (sr_fl, sr_fb)
    logic       g3_swtake, g3_swdone, g3_frgo;
    logic [2:0] sr_fc;                   // frames, counted at line 0
    logic [7:0] sr_bh;                   // POWCNT1 bit 15 at each frame's line 0, by sr_fc
    logic [2:0] sr_q [0:3];              // swaps the model took, the engine's sort not ended: their display frames
    logic [2:0] sr_n;
    logic       sr_ovf;                  // more than 4 (until the queue drains: the live bit)
    logic [2:0] sr_rt, sr_st, sr_dt;     // the newest sorted bank's tag, the shown frame's, the model's newest
    logic       sr_rv, sr_sv, sr_dv, sr_fg;
    logic       sr_fl, sr_fb;            // this frame shows a late 3D frame, and that frame's bit 15
    wire        sr_l0 = line_start && vcount == 9'd0;
    wire  [2:0] sr_lag = sr_dt - sr_st;
    wire        sr_late = G3D_SWROUTE != 0 && sr_fg && sr_sv && sr_dv && !sr_ovf && sr_lag != 3'd0 && sr_lag < 3'd4;
    // the backlights: engine A is the upper screen's while the swap bit is set. POWCNT1 bit 0 clear (the LCDs
    // unpowered: the BIOS's start-up until the firmware powers them, ~80 frames) darkens both screens as a backlight
    // off does: the DS shows nothing there, not the white of a display that is off (DISPCNT mode 0)
`ifdef LCD_OFF_MUT
    always_ff @(posedge clk) eng_dark <= disp_swap ? {bl_off[0], bl_off[1]} : bl_off;    // (mutant: the LCD bit ignored)
`else
    always_ff @(posedge clk) eng_dark <= (disp_swap ? {bl_off[0], bl_off[1]} : bl_off) | {2{!powcnt1[0]}};
`endif
    assign disp_swap = sr_fl ? sr_fb : powcnt1[15];
    always_ff @(posedge clk) begin
        if (rst || G3D_SWROUTE == 0) begin
            sr_fc <= 3'd0; sr_n <= 3'd0; sr_ovf <= 1'b0; sr_rv <= 1'b0; sr_sv <= 1'b0; sr_dv <= 1'b0; sr_fg <= 1'b0; sr_fl <= 1'b0;
        end else begin
            if (sr_l0) begin
                sr_fc <= sr_fc + 3'd1; sr_fg <= 1'b0;
                if ((TSP_2D & 64) == 0) sr_bh[sr_fc + 3'd1] <= powcnt1[15];
                sr_fl <= sr_late;
`ifdef G3D_SWROUTE_MUT
                sr_fb <= sr_bh[sr_st + 3'd1];   // (mutation: the frame after its own, the old pairing)
`else
                sr_fb <= sr_bh[sr_st];
`endif
            end
            if (g3_swtake) begin sr_dt <= sr_fc + 3'd1; sr_dv <= 1'b1; end
            // the queue: a take pushes, a sort's end pops (never both in one clock: a sort ends long after its take)
            if (g3_swtake) begin
                if (sr_n == 3'd4) sr_ovf <= 1'b1;
                else begin sr_q[sr_n[1:0]] <= sr_fc + 3'd1; sr_n <= sr_n + 3'd1; end
            end else if (g3_swdone && sr_n != 3'd0) begin
                sr_rt <= sr_q[0]; sr_rv <= 1'b1;
                sr_q[0] <= sr_q[1]; sr_q[1] <= sr_q[2]; sr_q[2] <= sr_q[3];
                sr_n <= sr_n - 3'd1;
                if (sr_n == 3'd1) sr_ovf <= 1'b0;
            end
            if (g3_frgo) begin sr_st <= sr_rt; sr_sv <= sr_rv; sr_fg <= 1'b1; end
        end
        // TSP_2D 64 (#4419: rst_ds_s -> sr_bh -1.204 ns): no reset: a shown frame's tag names a frame whose line 0 came after the
        // reset, as an older take's is always followed by one before the next take, so its bit is written before it is read
`ifdef SRB_MUT
        if (G3D_SWROUTE != 0 && (TSP_2D & 64) != 0 && sr_l0 && !g3_frgo && !sr_fg) sr_bh[sr_fc + 3'd1] <= powcnt1[15];   // (mutant: not kept after a new 3D frame)
`else
        if (G3D_SWROUTE != 0 && (TSP_2D & 64) != 0 && sr_l0) sr_bh[sr_fc + 3'd1] <= powcnt1[15];
`endif
    end
`ifndef ALTERA_RESERVED_QIS
    // +srmon: a frame shown with a late 3D frame's bit
    bit sr_mon;
    initial sr_mon = $test$plusargs("srmon");
    always_ff @(posedge clk) if (sr_mon && sr_l0 && G3D_SWROUTE != 0)
        if (sr_late) $display("srmon: frame %0d shows a 3D frame %0d late: bit 15 %0d (its frame's) for %0d (live)", sr_fc + 3'd1, sr_lag, sr_bh[sr_st], powcnt1[15]);
`endif

    // 3D: the geometry engine and rasterizer; their texture caches share the
    // VRAM block port with the 2D engine (which goes first)
    wire g_bsel;                    // the block port's request is the 3D side's (nds_vram VR_GSPL)
    generate if (GPU3D != 0) begin : g_3d
        logic [7:0]  g3_ra;           // the 3D line read after the X scroll
        logic [31:0] g3_rd;
        nds_blk_arb #(.TXF(G2D_TXF != 0)) u_arb (.clk, .rst,
            .a_req(`ABL_AREQ), .a_hurry(hurry2d_a), .a_blk(d_blk), .a_word(d_word), .a_ack(d_ack), .a_rvalid(d_rvalid),
            .b_req(t_req), .b_blk(t_blk), .b_half(t_half), .b_word(t_word), .b_ack(t_ack), .b_rvalid(t_rvalid),
            .g_req, .g_blk, .g_half, .g_word, .b_sel(g_bsel), .g_ack, .g_rvalid);
        nds_gpu3d #(.IO_CR((FAB_TM & 16) != 0), .GX_M32(GX_M32 != 0), .GX_CUL1(GX_CUL1 != 0), .GX_CLU1(GX_CLU1 != 0), .GX_LVO(GX_LVO != 0), .GX_TXW(GX_TXW != 0), .GX_SRCH1(GX_SRCH1 != 0), .GX_MTF(GX_MTF != 0), .GX_NALU(GX_NALU != 0), .GX_DSA(GX_DSA != 0), .GX_GLD((FAB_TM & 2) != 0 && GX_SKID2 != 0), .GX_SKID2(GX_SKID2 != 0), .GX_EFLOOR(GX_EFLOOR != 0), .GX_NOGAP(GX_NOGAP != 0), .RAM_MOVE(RAM_MOVE), .RING3(G3D_RING3 != 0), .FEAT_AA(G3D_AA != 0), .FEAT_TOON(G3D_TOON != 0), .FEAT_FOG(G3D_FOG != 0), .FEAT_ATEST(G3D_ATEST != 0),
            .FEAT_EDGE(G3D_EDGE != 0), .FEAT_SHADOW(G3D_SHADOW != 0), .FEAT_REAR(G3D_REAR != 0), .FEAT_LOWER(G3D_LOWER != 0), .GX_BEGF(GX_BEGF != 0), .GX_FBS(GX_FBS != 0), .GX_LPIPE(GX_LPIPE != 0), .GX_LSTATE(GX_LSTATE != 0), .GX_MXF(GX_MXF != 0), .GX_BEGS(GX_BEGS != 0), .GX_VMM(GX_VMM != 0), .GX_CLU(GX_CLU != 0), .GX_DSCNT(GX_DSCNT != 0), .GX_DSCOST(GX_DSCOST != 0), .GX_CULU(GX_CULU != 0), .GX_TGN(GX_TGN != 0), .GX_TG3(GX_TG3 != 0), .GX_LFU(GX_LFU != 0), .GX_MXH(GX_MXH != 0), .GX_MPC(GX_MPC != 0), .GX_BSYE(GX_BSYE != 0), .GX_FWT(GX_FWT != 0), .GX_RFA2(GX_RFA2 != 0), .GX_LFP(GX_LFP != 0), .GX_C0R(GX_C0R != 0), .GX_HC0R(GX_HC0R != 0), .GX_VPE(GX_VPE != 0), .GX_LTM(GX_LTM != 0), .GX_CWN(GX_CWN != 0), .GX_CWR(GX_CWR != 0), .GX_PWS(GX_PWS != 0), .GX_APA(GX_APA != 0), .GX_PFM(GX_PFM != 0), .TSP((G3D_TSP & 1) != 0), .TSP2((G3D_TSP & 2) != 0), .TSP3((G3D_TSP & 4) != 0), .GX_EPV(GX_EPV != 0), .GX_USORT(GX_USORT != 0), .GX_LUNIT(GX_LUNIT != 0), .GX_VFIN(GX_VFIN), .GX_FF(GX_FF != 0), .GX_FFVTX(GX_FFVTX != 0), .GX_TC1(GX_TC1 != 0), .GX_EAW(GX_EAW), .GX_FUSD(GX_FUSD != 0), .GX_FUZS(GX_FUZS != 0), .GX_FUBG(GX_FUBG != 0), .GX_MS(GX_MS != 0), .GX_SPLIT(GX_SPLIT != 0), .GX_PAR(GX_PAR), .GX_SPILL(GX_SPILL != 0), .GX_SPLEAN(GX_SPLEAN != 0), .STORE_SD(0 != 0), .GX_GATH16(GX_GATH16 != 0), .GX_ENGM10K(GX_ENGM10K != 0), .GX_RF_PUMP(GX_RF_PUMP != 0), .GX_RF_W2(GX_RF_W2 != 0), .GX_SPAW(GX_SPAW), .DX_SKID(0 != 0),
            .TC_FAST(0 != 0), .VYS_M10K(G3D_VYSM10K != 0), .EDEPTH(G3D_EDEPTH != 0), .TC_MIF2(0 != 0), .TC_V2(G3D_TCV2 != 0), .TC_WAYS(1), .TC_V2W(G3D_TCV2W), .TC_NF(G3D_TCNF), .TC_CWF(G3D_TCWF != 0), .TC_HB((G3D_TCHB & 1) != 0), .PC_HB((G3D_TCHB & 2) != 0), .TC_NRU(G3D_TCNRU != 0), .SFLINK(G3D_FLINK != 0), .SORDX((MEM_CUT & 2) != 0), .RAHD(G3D_RAHD != 0), .RFGI(G3D_RFGI != 0), .TC_SK(G3D_TCSK != 0), .RFENCE(G3D_RFENCE != 0), .SPO(G3D_SPO != 0), .SPO_SL(3), .SPOG(G3D_SPO != 0 && 1 != 0), .SPOG_N(2), .TXD(G3D_TXD), .PXD(G3D_PXD), .EQT(G3D_EQT), .NP5(G3D_NP5 != 0), .TSR(G3D_TSR), .EQP(G3D_EQP), .EQW(G3D_EQW), .EQWP(G3D_EQWP), .TCP(G3D_TCP != 0), .TCPF(G3D_TCPF != 0), .TCP2(G3D_TCP2 != 0), .FPSKIP(G3D_FPSKIP != 0), .TRU(G3D_TRU != 0), .TRUL(1 != 0), .FPCLR(G3D_FPCLR != 0), .YLIM2(G3D_YLIM2 != 0), .LLR(G3D_LLR != 0), .RPRI(G3D_RPRI != 0), .NDQ((TSP_2D & 4) != 0), .WYLD(G3D_WYLD != 0), .NX2(0 != 0), .RH_AT(G3D_RH_AT), .NXB(G3D_NXB != 0), .VREG(G3D_VREG != 0), .DSHARE(G3D_DSHARE != 0), .LB2(G3D_LB2 != 0), .LB1(G3D_LB1), .LOV(G3D_LOV != 0), .EDIV4(G3D_EDIV4 != 0), .EDGE2(G3D_EDGE2 != 0), .EP2(G3D_EP2 != 0), .FDB(G3D_FDB != 0), .RING(G3D_RING != 0), .TL(G3D_TL), .PL(G3D_PL), .RESTART(G3D_RESTART != 0), .PUMP(G3D_PUMP != 0), .SWHOLD(G3D_SWHOLD != 0), .SWPC(G3D_SWPC != 0), .LMARK(G3D_LMARK != 0), .RLEAD(G3D_LEAD), .SSL(G3D_SL), .SCL(G3D_CL), .SDROP(G3D_DROP != 0), .SWQAW(G3D_WQAW), .SURG(G3D_URG != 0), .SBW(G3D_BW & 3)) u_gpu3d (.clk, .clk_2x, .rst(rst_3d), .tick, .geom_en(powcnt1[3]), .rend_en(powcnt1[2]),
            .vblank(line_start && vcount == 9'd192), .line215(line_start && vcount == 9'd215), .sw_close(line_start && vcount == 9'(215 + G3D_SWL)), .sw_lim(line_start && vcount == 9'(222 + G3D_SWL)),
            .disp3dcnt(disp3dcnt & (aa_enable ? 16'hffff : 16'hffef)), .resolution,
            .io_req(gx_req), .io_cr, .io_we, .io_be, .io_addr(io_addr[11:2]), .io_wdata, .io_ack(gx_ack), .io_rdata(gx_rdata), .dx_valid, .dx_ready, .dx_idle,
            .irq_gxfifo(gx_irq), .dma_gx_low(gx_dma_low), .ovf_set(gx_ovf), .udf_set(gx_udf),
            .p_req(g3_req), .p_we(g3_we), .p_urg(g3_urg), .p_addr(g3_addr), .p_wdata(g3_wdata), .p_n8(g3_n8), .p_w4(g3_w4), .p_wnext(g3_wnext), .p_ack(g3_ack),
            .p_rvalid(g3_rvalid), .p_rdata(mr_rdata),
            .ss_gxpage, .vram_wr(g3d_flush), .t_req, .t_blk, .t_half, .t_word, .t_ack, .t_rvalid, .t_rdata(g_rdata),
            .l3d_go, .l3d_line, .l3d_raddr(g3_ra), .l3d_rdata(g3_rd),
            .rg_wlast, .rg_wreq, .rg_waddr, .rg_wdata, .rg_wack, .rg_rreq, .rg_hurry, .rg_raddr, .rg_rack, .rg_rvalid, .rg_rdata, .rg_wdrained, .rg_wfill, .rg_wpcnt,
            .diag_g_ev, .diag_g_val, .diag_g_used, .diag_s_start(), .diag_s_stop(),
            .ev_swtake(g3_swtake), .ev_swdone(g3_swdone), .ev_frgo(g3_frgo),
            .diag_r_ev, .diag_r_val, .diag_t_start, .diag_t_stop, .diag_l3d_v, .diag_l3d_line);
        // engine A's BG0HOFS scrolls the 3D layer (as nds_g3d_plane does without 3D)
        nds_l3d_xscroll #(.LN(G2D_L3X != 0)) u_xscroll (.clk, .rst, .go(l3d_go), .rend_en(powcnt1[2]),
            .io_req, .io_cpu, .io_we, .io_be, .io_addr, .io_wdata,
            .raddr(l3d_raddr), .rdata(l3d_rdata), .l3d_raddr(g3_ra), .l3d_rdata(g3_rd));
    end else if (G3D_PLANE != 0) begin : g_plane
        // no 3D engine: the 3D layer is the clear plane (its bitmap rows share
        // the block port behind the 2D engine)
        nds_blk_arb #(.TXF(G2D_TXF != 0)) u_arb (.clk, .rst,
            .a_req(`ABL_AREQ), .a_hurry(hurry2d_a), .a_blk(d_blk), .a_word(d_word), .a_ack(d_ack), .a_rvalid(d_rvalid),
            .b_req(t_req), .b_blk(t_blk), .b_half(t_half), .b_word(t_word), .b_ack(t_ack), .b_rvalid(t_rvalid),
            .g_req, .g_blk, .g_half, .g_word, .b_sel(g_bsel), .g_ack, .g_rvalid);
        nds_g3d_plane u_plane (.clk, .rst, .powcnt1(powcnt1[3:2]), .disp3dcnt,
            .io_req, .io_cpu, .io_we, .io_be, .io_addr, .io_wdata,
            .line_start, .vcount,
            .t_req, .t_blk, .t_ack, .t_rvalid, .t_rdata(g_rdata),
            .l3d_go, .l3d_line, .l3d_raddr, .l3d_rdata);
        assign t_word = 2'd0; assign t_half = 1'b0;
        assign gx_ack = 1'b0; assign gx_rdata = 32'd0; assign gx_ovf = 1'b0; assign gx_udf = 1'b0; assign dx_ready = 1'b1; assign dx_idle = 1'b1;
        assign gx_irq = gx_irq_stub; assign gx_dma_low = 1'b1;
        assign g3_req = 1'b0; assign g3_we = 1'b0; assign g3_urg = 1'b0; assign g3_addr = '0; assign g3_wdata = 32'd0; assign g3_n8 = 1'b0; assign g3_w4 = 1'b0;
        assign rg_wlast = 1'b0; assign rg_wreq = 1'b0; assign rg_waddr = '0; assign rg_wdata = 32'd0; assign rg_rreq = 1'b0; assign rg_hurry = 1'b0; assign rg_raddr = '0;
        assign diag_g_ev = 8'd0; assign diag_g_val = 32'd0; assign diag_g_used = 16'd0;
        assign g3_swtake = 1'b0; assign g3_swdone = 1'b0; assign g3_frgo = 1'b0;
        assign diag_r_ev = 11'd0; assign diag_r_val = 32'd0; assign diag_t_start = 1'b0; assign diag_t_stop = 1'b0;
        assign diag_l3d_v = 1'b0; assign diag_l3d_line = 9'd0;
    end else begin : g_no3d
        assign g_bsel = 1'b0; assign g_req = d_req; assign g_blk = d_blk; assign g_word = d_word; assign g_half = 1'b0; assign t_half = 1'b0; assign d_ack = g_ack; assign d_rvalid = g_rvalid;
        assign t_req = 1'b0; assign t_blk = '0; assign t_ack = 1'b0; assign t_rvalid = 1'b0;
        assign gx_ack = 1'b0; assign gx_rdata = 32'd0; assign gx_ovf = 1'b0; assign gx_udf = 1'b0; assign dx_ready = 1'b1; assign dx_idle = 1'b1;
        assign gx_irq = gx_irq_stub; assign gx_dma_low = 1'b1; assign l3d_rdata = 32'd0;
        assign g3_req = 1'b0; assign g3_we = 1'b0; assign g3_urg = 1'b0; assign g3_addr = '0; assign g3_wdata = 32'd0; assign g3_n8 = 1'b0; assign g3_w4 = 1'b0;
        assign rg_wlast = 1'b0; assign rg_wreq = 1'b0; assign rg_waddr = '0; assign rg_wdata = 32'd0; assign rg_rreq = 1'b0; assign rg_hurry = 1'b0; assign rg_raddr = '0;
        assign diag_g_ev = 8'd0; assign diag_g_val = 32'd0; assign diag_g_used = 16'd0;
        assign g3_swtake = 1'b0; assign g3_swdone = 1'b0; assign g3_frgo = 1'b0;
        assign diag_r_ev = 11'd0; assign diag_r_val = 32'd0; assign diag_t_start = 1'b0; assign diag_t_stop = 1'b0;
        assign diag_l3d_v = 1'b0; assign diag_l3d_line = 9'd0;
    end endgenerate

    nds_vram #(.VR_CBLK((BLK_ST & 2) != 0), .VR_RUP(VR_RUP != 0), .VR_GSPL(1'b1), .VR_PFR(VR_PFR != 0), .VR_EP(VR_EP), .WQ_FE((RAM_MOVE & 256) != 0), .CAP_CHAIN(CAP_CHAIN != 0), .VR_POST(VR_POST != 0), .VR_RDB(VR_RDB != 0), .VR_PASS(VR_PASS != 0), .VR_WB(VR_WB != 0), .VR_WBQ(VR_WBQ), .VR_HITB(VR_HITB != 0), .VR_HPAIR(VR_HPAIR != 0), .VR_CWF(VR_CWF != 0), .VR_HIT(0 != 0), .VR_YIELD(VR_YIELD != 0), .VR_PDRAIN(VR_PDRAIN != 0), .PDW(VR_PDRAIN != 0 ? 9 : 7), .VR_PF(VR_PF != 0), .VR_PFS(VR_PFS != 0), .VR_PH(VR_PH != 0), .RB_M10K(RB_M10K != 0), .CAP_DB(CAP_DB != 0), .G2D_CWF(G3D_TCWF != 0), .VR_RFIX(VR_RFIX), .VR_BF(VR_BF), .VR_HB(G3D_TCHB != 0 || G3D_TCP != 0)) u_vram (.clk, .rst, .vramcnt,
        .c_req(vc_req), .c_cpu(vc_cpu), .c_dma(vc_dma), .c_we(vc_we), .c_addr(vc_addr), .c_be(vc_be), .c_wdata(vc_wdata),
        .c_ack(vc_ack), .c_wack(vc_wack), .c_n8(vc_n8), .c_rv(vc_rv), .c_rdata(vc_rdata),
        .g_req, .g_blk, .g_half, .g_word, .g_a(`ABL_AREQ), .g_b(g_bsel), .g_ablk(d_blk), .g_bblk(t_blk), .g_ack, .g_rvalid, .g_rdata,
        .cap_we, .cap_addr, .cap_data, .cap_ready, .cw_valid, .cw_addr, .cw_data, .cw_he, .cw_ack, .cw_drained(rg_wdrained), .cw_fill(rg_wfill[(VR_PDRAIN != 0 ? 9 : 7)-1:0]), .cw_pcnt(rg_wpcnt[(VR_PDRAIN != 0 ? 9 : 7)-1:0]),
        .sv_req(vs_req), .sv_we(vs_we), .sv_addr(vs_addr), .sv_be(vs_be), .sv_wdata(vs_wdata),
        .sv_ack(vs_ack), .sv_rdata(vs_rdata),
        .vm_req, .vm_we, .vm_blk, .vm_half, .vm_tex, .vm_addr, .vm_be, .vm_wdata, .vm_ack, .vm_rvalid, .vm_rdata,
        .vramstat, .wb_busy(vr_wb_busy));

    // card
    logic cart_irq, cart_drq;
    logic        sv_req, sv_we, sv_ack;
    logic [19:2] sv_addr;
    logic        sv_gba;        // the request is the GBA slot's (VRAM-port {0, sv_addr}), not the card's ({1, sv_addr})
    // the card's own save requests (nds_cart sv_*) and ROM requests (cr_*), before the GBA slot shares the ports
    logic        k_sv_req, k_sv_we, k_sv_ack;
    logic [19:2] k_sv_addr;
    logic [3:0]  k_sv_be;
    logic [31:0] k_sv_wdata;
    logic        k_cr_req, k_cr_ack, k_cr_rvalid;
    logic [31:4] k_cr_addr;
    assign sv_wr = sv_req && sv_we && sv_ack;       // (the card's writes and the GBA slot's)
    always_ff @(posedge clk) gba_dirty <= (PWR || !rst) && (gba_dirty || GBA_SLOT != 0 && sv_wr && sv_gba);
    // nds_vram's lowest-priority port: the cart's save memory (VRAM-port 0x100000+)
    // and the WiFi block's memory, one owner from grant to ack
    logic        wm_req, wm_we, wm_ack;
    logic [20:2] wm_addr;
    logic [3:0]  wm_be;
    logic [31:0] wm_wdata;
    logic        vs_busy, vs_wifi, vs_ack;
    logic [31:0] vs_rdata;
    always_ff @(posedge clk)
        if (rst) begin vs_busy <= 1'b0; vs_wifi <= 1'b0; end
        else if (!vs_busy) begin
            if (sv_req) begin vs_busy <= 1'b1; vs_wifi <= 1'b0; end
            else if (wm_req) begin vs_busy <= 1'b1; vs_wifi <= 1'b1; end
        end else if (vs_ack) vs_busy <= 1'b0;
    wire         vs_req   = vs_busy && (vs_wifi ? wm_req : sv_req);
    wire         vs_we    = vs_wifi ? wm_we : sv_we;
    wire  [20:2] vs_addr  = vs_wifi ? wm_addr : {!sv_gba, sv_addr};
    wire  [3:0]  vs_be    = vs_wifi ? wm_be : sv_be;
    wire  [31:0] vs_wdata = vs_wifi ? wm_wdata : sv_wdata;
    assign sv_ack = vs_ack && !vs_wifi, wm_ack = vs_ack && vs_wifi, sv_rdata = vs_rdata;
    logic [3:0]  sv_be;
    logic [31:0] sv_wdata, sv_rdata;
    // The stand-alone system menu sees an empty cartridge slot.
    assign save_type = fw_boot ? 3'd0 : bootctl[6:4];
    nds_cart #(.QFE((RAM_MOVE & 2) != 0), .KEY1(KEY1), .WARM(PWR)) u_cart (.clk, .rst, .tick, .owner7(exmem_o7), .raw(bootctl[0]), .ir(bootctl[1]), .dsi(bootctl[7]),
        .save_type, .sv_loaded, .rom_size,
        .nand_kind, .nand_base, .nand_req, .nand_we, .nand_addr, .nand_wdata, .nand_ack, .nand_rvalid, .nand_rdata,
        .key1(bootctl[8]), .k1_q, .k1_wt(cart_k1), .k1_sel, .k1_byte, .k1_we(rtc_fw_we), .k1_d({k1_dh, rtc_fw_d}),
        .io_req(cart_req), .io_cpu, .io_we, .io_be, .io_reg(cart_reg), .io_wdata, .io_rdata(cart_rdata),
        .irq(cart_irq), .drq(cart_drq),
        .cr_req(k_cr_req), .cr_addr(k_cr_addr), .cr_ack(k_cr_ack), .cr_rvalid(k_cr_rvalid), .cr_rdata,
        .sv_req(k_sv_req), .sv_we(k_sv_we), .sv_addr(k_sv_addr), .sv_be(k_sv_be), .sv_wdata(k_sv_wdata), .sv_ack(k_sv_ack), .sv_rdata);
    generate if (GBA_SLOT != 0) begin : g_gba
        nds_gbaslot #(.CART(GBA_CART)) u_gba (.clk, .rst, .tick, .tm(exmem_tm), .ext(GBA_CART != 0 && gba_ext), .x_req(gbx_req), .x_ack(gbx_ack),
            .req(gb_req), .we(vc_we), .addr(gb_addr), .be(vc_be), .wd(vc_wdata[7:0]), .ack(gb_ack), .dv(gb_dv), .rom(gb_rom),
            .c_req(k_cr_req), .c_addr(k_cr_addr), .c_ack(k_cr_ack), .c_rvalid(k_cr_rvalid),
            .p_req(cr_req), .p_addr(cr_addr), .p_ack(cr_ack), .p_rvalid(cr_rvalid),
            .cs_req(k_sv_req), .cs_we(k_sv_we), .cs_addr(k_sv_addr), .cs_be(k_sv_be), .cs_wdata(k_sv_wdata), .cs_ack(k_sv_ack),
            .s_req(sv_req), .s_we(sv_we), .s_gba(sv_gba), .s_addr(sv_addr), .s_be(sv_be), .s_wdata(sv_wdata), .s_ack(sv_ack));
        assign gbx_we = vc_we, gbx_addr = gb_addr[15:0], gbx_wd = vc_wdata[7:0];
    end else begin : g_nogba
        assign gb_ack = 1'b0, gb_dv = 1'b0, gb_rom = 1'b0;
        assign gbx_req = 1'b0, gbx_we = 1'b0, gbx_addr = 16'd0, gbx_wd = 8'd0;
        assign cr_req = k_cr_req, cr_addr = k_cr_addr, k_cr_ack = cr_ack, k_cr_rvalid = cr_rvalid;
        assign sv_req = k_sv_req, sv_we = k_sv_we, sv_gba = 1'b0, sv_addr = k_sv_addr, sv_be = k_sv_be, sv_wdata = k_sv_wdata,
               k_sv_ack = sv_ack;
    end endgenerate

    // SPI (firmware, touchscreen, power management) and RTC
    logic spi_irq;
    nds_spi #(.RDZ(RDZ), .FWR(FWR), .TCQ((FAB_TM & 64) != 0)) u_spi (.clk, .rst, .tick,
        .io_req(spi_req), .io_we, .io_be, .io_wdata, .io_rdata(spi_rdata), .irq(spi_irq), .pwr_off, .bl_off(bl_off),
        .fw_req, .fw_addr, .fw_half, .fw_ack, .fw_rdata(sr_rdata), .fw_we, .fw_wd(sr_wd), .fw_be(sr_be),
        .mic, .pen, .tx(pen_x), .ty(pen_y), .kx(tsc_kx), .ky(tsc_ky), .ox(tsc_ox), .oy(tsc_oy), .pen_down);
    generate if (RTC_FW != 0) begin : g_rtcfw           // the calendar in SERV's firmware (sw/scpu/rtc.h)
        nds_rtc_fw u_rtc (.clk, .rst, .io_req(rtc_req), .io_we, .io_be, .io_wdata, .io_rdata(rtc_rdata),
            .fw_we(rtc_fw_we), .fw_d(rtc_fw_d), .fw_r(rtc_fw_r));
    end else begin : g_rtc
        nds_rtc u_rtc (.clk, .rst, .tick, .weekday_delta, .rtc_fields, .rtc_weekday, .rtc_edit,
            .io_req(rtc_req), .io_we, .io_be, .io_wdata, .io_rdata(rtc_rdata));
        assign rtc_fw_r = 9'd0;
    end endgenerate

    // ---------------------------------------------------------------- sound
    logic        sys_f1024;
    // rtl/sound runs on every clk_sys cycle (ce = 1, 67.03 MHz); its output
    // step is every 2,048 of them (1,024 system cycles, 32,768 Hz).
    generate if (SOUND != 0) begin : g_snd
        logic        step;
        always_ff @(posedge clk) step <= !rst && sys_f1024;     // one clk (the timers' divider)
        // registers: hold the request until the engine answers (its ack lasts one
        // clock); the fabric holds io_we/io_be/io_addr/io_wdata in S_WAIT until then
        logic        r_busy;
        logic        reg_ack;
        logic [31:0] reg_rdata;
        always_ff @(posedge clk) begin
            snd_ack <= 1'b0;
            if (rst) begin
                r_busy <= 1'b0;
`ifndef SND_RST_MUT                                                             // (mutant: a reset between snd_ack and io_ack leaves the word on)
                if (RDZ) snd_rdata <= 32'd0;
`endif
            end
            else if (snd_req) r_busy <= 1'b1;
            else if (r_busy && reg_ack) begin
                r_busy <= 1'b0; snd_ack <= 1'b1; snd_rdata <= reg_rdata;
            end
`ifdef SND_RDZ_MUT
            else if (RDZ && snd_ack) snd_rdata <= 32'd0;                // (mutant: gone a clock too early)
`else
            else if (RDZ && io_ack) snd_rdata <= 32'd0;                 // (its answer's clock is over)
`endif
        end
        wire [1:0]   r_size = io_be == 4'hF ? 2'd2 : (io_be == 4'b0011 || io_be == 4'b1100) ? 2'd1 : 2'd0;
        wire [8:0]   r_addr = {io_addr[8:2], io_be[0] ? 2'd0 : io_be[1] ? 2'd1 : io_be[2] ? 2'd2 : 2'd3};
        // memory: one access at a time. The engine holds its request, write data
        // and address until the fabric's answer, which is its ack and read data.
        logic        mem_req, mem_we, m_pend;
        logic [24:0] mem_addr;
        logic [31:0] mem_wdata;
        wire         mem_ack = m_pend && sn_ack;
        wire         mem_rvalid = mem_ack && !mem_we;
        always_ff @(posedge clk) begin
            if (rst) m_pend <= 1'b0;
            else if (mem_ack) m_pend <= 1'b0;
            else if (mem_req && !m_pend) begin m_pend <= 1'b1; sn_addr <= {5'd0, mem_addr, 2'b00}; end
        end
        assign sn_req = m_pend;
        assign sn_we  = mem_we;
        assign sn_wdata = mem_wdata;
        logic        late_p;
        sound #(.TM(SND_TM), .BUSY_RAM((GL_CUT & 8) != 0), .CAPTURE(SND_CAPTURE), .CAP_DS(SND_CAP_DS), .HOLD_DS(SND_HOLD_DS), .PAN_W0(SND_PAN_W0)) u_snd (.clk, .ce(1'b1), .rst, .tick(step), .power(powcnt2[0]),
            .reg_req(r_busy), .reg_we(io_we), .reg_size(r_size), .reg_addr(r_addr), .reg_wdata(io_wdata),
            .reg_ack, .reg_rdata,
            .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_ack, .mem_rvalid, .mem_rdata(sn_rdata),
            .out_valid(aud_valid), .out_pre(aud_pre), .out_l(aud_l), .out_r(aud_r), .dac_l(), .dac_r(), .overrun(), .late(late_p));
        // diagnostics: late steps and the longest memory access (#95: buzzy at times)
        logic [15:0] wait_n;
        always_ff @(posedge clk) begin
            if (rst) begin snd_late <= 32'd0; snd_wait_max <= 16'd0; wait_n <= 16'd0; end
            else begin
                if (late_p) snd_late <= snd_late + 32'd1;
                if (m_pend) begin
                    wait_n <= wait_n + 16'd1;
                    if (wait_n >= snd_wait_max) snd_wait_max <= wait_n + 16'd1;
                end else wait_n <= 16'd0;
            end
        end
    end else begin : g_nosnd
        assign sn_req = 1'b0; assign sn_we = 1'b0; assign sn_addr = 32'd0; assign sn_wdata = 32'd0;
        assign snd_ack = 1'b0; assign snd_rdata = 32'd0;
        assign aud_valid = 1'b0; assign aud_pre = 1'b0; assign aud_l = 16'd0; assign aud_r = 16'd0;
        assign snd_late = 32'd0; assign snd_wait_max = 16'd0;
    end endgenerate

    // ---------------------------------------------------------------- system blocks
    wire [31:0] ext9 = {10'd0, gx_irq, 1'b0, cart_irq && !exmem_o7, 6'd0, irq_key9, 9'd0,
                        irq_vct[0], irq_hbl[0], irq_vbl[0]};
    // the WiFi block
    assign wx_req = wf_req;
    assign wx_we = io_we, wx_be = io_be, wx_addr = io_addr, wx_wdata = io_wdata, wx_power = powcnt2[1];
    assign wx_rtl_ack = wf_ack, wx_rtl_rdata = wf_rdata, wx_rtl_irq = wf_irq;
    generate if (WIFI == 2) begin : g_wifi_ext
        assign wf_ack = wx_ack, wf_rdata = wx_rdata, wf_irq = wx_irq, wf_vr = 2'd0;
        assign wm_req = 1'b0, wm_we = 1'b0, wm_addr = '0, wm_be = 4'd0, wm_wdata = 32'd0;
    end else if (WIFI == 1 && WIFI_MC != 0) begin : g_wifi_mc
        assign wf_vr = 2'd0;
        nds_wifi_mc u_wifi (.clk, .rst, .tick, .power(powcnt2[1]), .id_lite(1'b1),
            .wf_req, .wf_we(io_we), .wf_be(io_be), .wf_addr(io_addr), .wf_wdata(io_wdata),
            .wf_ack, .wf_rdata, .irq(wf_irq),
            .wm_req, .wm_we, .wm_addr, .wm_be, .wm_wdata, .wm_ack, .wm_rdata(vs_rdata));
    end else if (WIFI == 1) begin : g_wifi
        assign wf_vr = 2'd0;
        nds_wifi u_wifi (.clk, .rst, .tick, .power(powcnt2[1]), .id_lite(1'b1),
            .wf_req, .wf_we(io_we), .wf_be(io_be), .wf_addr(io_addr), .wf_wdata(io_wdata),
            .wf_ack, .wf_rdata, .irq(wf_irq),
            .wm_req, .wm_we, .wm_addr, .wm_be, .wm_wdata, .wm_ack, .wm_rdata(vs_rdata));
    end else if (WIFI == 3) begin : g_wifi_store
        // pocket-now: no radio, no timers, no interrupts: just what a game's WiFi start reads back (docs/wifi.md,
        // HeartGold's "communication error": the register self-test, the WiFi RAM test, the RF and baseband polls).
        // Registers, baseband registers and RAM are plain words in SDRAM on nds_vram's lowest-priority port.
        // W_BBBusy and W_RFBusy read 0, W_PowerState 0x200 and W_RFStatus 9 (Pokemon's WiFi start waits for them
        // after CONTINUE; the WiFi stays "on" for good).
        logic       wl_busy, wl_ack, wl_zl, wl_zh, wl_on, wl_rfs;
        logic [7:0] wl_bbv, wl_bbi;                                             // W_BBWrite, W_BBCnt's register
        wire  wl_ram = io_addr[14];
        wire  wl_rd  = !wl_ram && io_addr[11:2] == 10'h057;                     // 0x15C, 0x15E
        wire  wl_rf  = !wl_ram && io_addr[11:2] == 10'h060;                     // 0x180
        wire  wl_ps  = !wl_ram && io_addr[11:2] == 10'h00F;                     // 0x03C
        wire  wl_st  = !wl_ram && io_addr[11:2] == 10'h085;                     // 0x214
        wire  wl_w15 = !wl_ram && io_addr[11:2] == 10'h056 && io_we;            // 0x158, 0x15A
        // the RAM's data ports: 0x070 writes and 0x060 reads the halfword at W_TXBufWriteAddr (0x068) / W_RXBufReadAddr (0x058),
        // which then steps on. One counter for both: the last address written counts, and reading the address back gives the
        // value written, not the step; the DS's end, gap and count registers (0x050-0x05C, 0x06C-0x076) do nothing here.
        logic [12:1] wl_pa;
        logic        wl_prt, wl_hi;
        wire  wl_port = WIFI_PORT != 0 && !wl_ram && io_be[0] && (io_we ? io_addr[11:2] == 10'h01C : io_addr[11:2] == 10'h018);  // (io_be[0]: not 0x062, 0x072)
        wire  wl_pal  = WIFI_PORT != 0 && !wl_ram && io_we && io_be[0] && (io_addr[11:2] == 10'h016 || io_addr[11:2] == 10'h01A);
        wire  wl_bwr = wl_w15 && io_be[0] && io_wdata[15:12] == 4'h5;           // W_BBCnt: write wl_bbv to the register
        always_ff @(posedge clk) begin
            wl_ack <= wm_ack || (wf_req && wl_rf);
            if (rst || wm_ack) wl_busy <= 1'b0;
            else if (wf_req && !wl_rf) wl_busy <= 1'b1;
            if (wf_req) begin wl_zl <= wl_rf || wl_ps || wl_st; wl_zh <= wl_rf || wl_rd; wl_on <= wl_ps; wl_rfs <= wl_st; end
            if (wf_req) begin wl_prt <= wl_port; wl_hi <= wl_port && wl_pa[1]; end
            if (wf_req && wl_pal) wl_pa <= io_wdata[12:1];
            else if (wm_ack && wl_prt) wl_pa <= wl_pa + 12'd1;
            if (wf_req && wl_w15 && io_be[2]) wl_bbv <= io_wdata[23:16];
            if (wf_req && wl_w15 && io_be[0]) wl_bbi <= io_wdata[7:0];
        end
        assign wf_ack = wl_ack, wf_irq = 1'b0;
        // RDZ: the halves that are nds_vram's word as it is come to the CPU through the fabric's gate of that word (wf_vr)
        assign wf_vr    = {2{wf_on}} & {!wl_zh, !wl_zl && !wl_hi};
        // and the rest is 0 but in wf_on's clock
        wire  [15:0] wl_c   = {6'd0, wl_on, 5'd0, wl_rfs, 2'd0, wl_rfs};
        assign wf_rdata = RDZ ? {16'd0, ({16{wf_on && wl_zl}} & wl_c) | ({16{wf_on && !wl_zl && wl_hi}} & vs_rdata[31:16])} :
                          {wl_zh ? 16'd0 : vs_rdata[31:16], wl_zl ? wl_c : wl_hi ? vs_rdata[31:16] : vs_rdata[15:0]};
        assign wm_req = wl_busy, wm_we = io_we, wm_be = wl_prt ? {{2{wl_hi}}, {2{!wl_hi}}} : io_be;   // (the CPU puts a halfword on both halves)
        assign wm_wdata = wl_bwr ? {24'd0, wl_bbv} : io_wdata;
        // baseband register r: the word at 0x800 + 4r in the register block (nothing else is there)
        assign wm_addr = {7'h3C, !wl_ram && !wl_prt, wl_prt ? wl_pa[12:2] : wl_ram ? io_addr[12:2] :
                                          wl_bwr ? {3'b100, io_wdata[7:0]} : (wl_rd && !io_we) ? {3'b100, wl_bbi} : {1'b0, io_addr[11:2]}};
    end else begin : g_wifi_none
        always_ff @(posedge clk) wf_ack <= wf_req;
        assign wf_rdata = 32'd0, wf_irq = 1'b0, wf_vr = 2'd0;
        assign wm_req = 1'b0, wm_we = 1'b0, wm_addr = '0, wm_be = 4'd0, wm_wdata = 32'd0;
    end endgenerate
    logic lid_q = 1'b0, lid_irq = 1'b0;
    always_ff @(posedge clk) begin lid_q <= lid || ss_lid; lid_irq <= lid_q && !(lid || ss_lid); end
    wire [31:0] ext7 = {7'd0, wf_irq, spi_irq, lid_irq, 2'd0, cart_irq && exmem_o7, 6'd0, irq_key7, 9'd0,
                        irq_vct[1], irq_hbl[1], irq_vbl[1]};
    // (the IRQs with a source, by CPU: VBlank, HBlank, VCount, timers, DMA, keys, IPC, card; the ARM9's GX FIFO, the ARM7's
    // lid, SPI and WiFi)
    localparam logic [31:0] IF_SRC9 = 32'h002F_1F7F, IF_SRC7 = WIFI == 1 || WIFI == 2 ? 32'h01CF_1F7F : 32'h00CF_1F7F;
    nds_sys #(.RDZ(RDZ), .DMA_RDL(DMA_RDL != 0), .DMA_HBA(G2D_HBA != 0), .IF_PUT9(SS_IF != 0 ? IF_SRC9 : 32'd0), .IF_PUT7(SS_IF != 0 ? IF_SRC7 : 32'd0), .DMA_FAST(DMA_UNIT != 0), .DMA_FILL1(DMA_FILL1 != 0), .DMA_UALL(DMA_UNIT != 0 && DMA_UALL != 0), .DMA_PAIR(DMA_UNIT != 0 && DMA_UALL != 0 && DMA_PAIR != 0), .PUMP(SYS_PUMP != 0), .RG1((GL_CUT & 256) != 0), .MA1((GL_CUT & 512) != 0)) u_sys (.clk, .clk2(clk_2x), .rst,
        .tick(tick && !console_sleep), .f1024(sys_f1024),
        .mx_sel(mrx_sel), .mx_req(mrx_req), .mx_i(mrx_i), .mx_be(mrx_be), .mx_mk(mrx_mk), .mx_or(mrx_or),
        .io_req(sys_req), .io_pre, .sys_rd, .io_tmr, .tmr_oh(io_tmr_oh), .io_cpu, .io_we, .io_be, .io_addr(io_addr[20:2]), .io_wdata,
        .io_rdata(sys_rdata), .io_hit(),
        .dma_trig9({1'b0, 1'b0, cart_drq && !exmem_o7, 1'b0, dma_dst, dma_hbl, dma_vbl}),
        .dma_hb_wait(dma_hbw), .dma_gx_low(gx_dma_low),
        .dma_stop9({3'b000, dma_mmstop, dma_dstop, 2'b00}),
        .dma_trig7({1'b0, cart_drq && exmem_o7, dma_vbl}),
        .m_req(dm_req), .m_we(dm_we), .m_cpu(dm_cpu), .m_size32(dm_size32), .m_addr(dm_addr), .m_src(dm_src), .m_pair(dm_pair), .m_unit(dm_unit), .m_ln(dm_ln), .m_more(dm_more), .m_dst(dm_dst),
        .m_wdata(dm_wdata), .m_ack(dm_ack), .m_rdata(dm_rdata), .dma_busy,
        .irq_ext9(ext9), .irq_ext7(ext7), .if_put(SS_IF != 0 && ss_mode), .irq9, .irq7, .wake7,
        .math_late(), .dbg_dma_run(), .dma_lat_lost());
`ifndef ALTERA_RESERVED_QIS
  // simulation: the 3D engine's reset copy is rst on every clock (same release cycle)
  always @(posedge clk)
    if (rst_3d !== rst) $display("nds_top: ERROR: rst_3d %b, rst %b at %0t", rst_3d, rst, $time);
`endif
endmodule
