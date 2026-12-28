// 3D in the integrated DS system (docs/phase2-integration.md, "3D").
// gpu3d_geom (rtl/gpu3d) takes the ARM9's GX writes at 0x400-0x7FF and
// produces polygon records and, at each swap, their render order;
// gpu3d_raster draws lines from a per-line polygon stream. This wrapper
// holds what lies between them:
//   - the render registers 0x320-0x3BF (edge colours, alpha-test
//     reference, clear colour/depth, fog colour/offset/table, toon table),
//     latched at VBlank like GPU3D::VBlank and copied into the raster's
//     tables;
//   - the polygon store: headers, vertices, the render order and a Y table,
//     double-buffered by bank (geom fills one while the raster reads the
//     other; the banks change at the swap). Capacity is 2^PW polygons and
//     2^VW vertices per bank; past it, polygons are dropped. (The full
//     2048/6144 needs ~2 Mbit and moves to PSRAM later, docs/memory-replay.md.)
//   - the per-line fetcher: for line y it walks the render order, tests each
//     polygon's Y range and streams the covering ones (header, vertices) and
//     an end-of-line beat;
//   - texture and texture-palette caches of 32-byte blocks in front of the
//     VRAM block port (spaces SP_TEX/SP_TPAL), cleared on any VRAM write;
//   - a ring of 2^RB finished 3D lines that the 2D engine reads as BG0.
//     The raster starts at line 215 (GPU::StartScanline) and may run up to
//     2^RB - 2 lines ahead of the line the 2D engine composes.
`include "rtl/guardian_resolution.svh"
module nds_gpu3d
    import gpu2d_pkg::*;
#(
    parameter bit RING3 = 0,        // RING: nds_g3d_ring RING3, three read slots (line mod 3), the line after the needed one read early
    parameter int RAM_MOVE = 0,     // core_top_ds RAM_MOVE: 4 GX spill, 8 raster queues, 16 cache queues to M10K
    parameter int PW = 10,      // log2 polygons per bank (HG title: 626)
    parameter int VW = 11,      // log2 vertices per bank (HG title: 1,679)
    parameter int RB = 3,       // log2 lines in the 3D ring
    parameter int TL = 6,       // log2 texture cache lines
    parameter int PL = 4,       // log2 palette cache lines
    parameter int EXT_STORE = 1, // 1: polygon store in PSRAM (full capacity); 0: on chip (PW, VW)
    // texture/palette caches: one lookup per clock (TC_FAST), two blocks in
    // flight (TC_MIF2). Answers stay in order, so pixels are unchanged
    parameter bit TC_FAST = 0,
    parameter bit TC_MIF2 = 0,
    parameter int TC_WAYS = 1,  // texture cache ways (1 or 2: 2^TL sets each)
    parameter int TC_V2W = 1,   // TC_V2: nds_g3d_cache2 WAYS (1, 2, 4) at the same size (2^TL lines); 3: 2^(TL-2) sets of 3
    // TC_V2: nds_g3d_cache2 for both (direct mapped; scanner, two blocks in
    // flight; TC_FAST / TC_MIF2 / TC_WAYS unused). Pixels unchanged
    parameter bit TC_V2 = 0,
    parameter bit TC_PSCAN = 1,
    parameter bit TC_CWF = 0,    // TC_V2: the texture cache asks for a block from its texel's beat and answers the waiting head from it (nds_g3d_cache2 CWF; nds_vram G2D_CWF and the SDRAM port's wrap with it)
    parameter bit RFGI = 0,      // the line ring: a frame start in its idle clock cancels what begins there (nds_g3d_ring FGI)
    parameter bit RAHD = 0,      // the line ring: the display line's read asks for its next block while the last one still comes (nds_g3d_ring RA; not with GX_SPILL)
    parameter bit RFENCE = 0,    // the line ring: a line is in SDRAM once its own words have left the write FIFO (nds_g3d_ring FENCE)
    parameter bit TC_SK = 0,     // TC_V2: a miss the caches' scanners cannot ask for yet waits, instead of being left to the queue's head (nds_g3d_cache2 SKEEP)
    parameter bit TC_NRU = 0,    // TC_V2W 3: not-recently-used victims (nds_g3d_cache2 NRU)
    parameter bit TC_HB = 0,     // TC_V2: the texture cache's blocks 16 bytes, not 32 (nds_g3d_cache2 HB): the same size in twice the lines
    parameter bit PC_HB = 0,     // TC_V2: the palette cache's likewise
    parameter int TC_NF = 2,     // TC_V2: blocks on the way per cache and on the block port (texture misses overlap)  // TC_V2: the palette cache's scanner (0: none; MKDS race +1.4% clocks, KH unchanged)
    // TCP: nds_g3d_tcp for both, which looks a request up once, as it comes (24 KiB and 8 KiB, 16-byte blocks: TL 10, PL 8;
    // the TC_* above unused). Pixels unchanged
    parameter bit TCP = 0,
    parameter bit TCP2 = 0,     // TCP: the 8 KiB palette cache in 2 ways of 256 sets (nds_g3d_tcp P2)
    parameter bit TCPF = 0,     // TCP: with a block of each kind to ask for, the palette's first (nds_g3d_tcp PF)
    parameter int TXD = 0,      // gpu3d_raster TXD: texel request-to-use stages added (timing only)
    parameter bit TSP = 1'b0,          // 3D: three paths cut by registers and nearer decodes, timing only (gpu3d_front, gpu3d_gxeng, gpu3d_gxfin TSP)
    parameter int TSR = 0,      // gpu3d_raster TSR: two paths cut, timing only
    parameter bit TSP3 = 1'b0,       // timing only: gpu3d_geom TSP3
    parameter bit TSP2 = 1'b0,       // timing only: gpu3d_geom TSP2, and with GX_GLD the g_* word's load by registers near it (ng_cond, g_* below)
    parameter bit NP5 = 0,      // gpu3d_raster NP5: the two-palette stall without the format test
    parameter int EQT = 0,      // gpu3d_raster EQT: texture requests run up to EQT pixels ahead of their use (0: TXD / PXD stages)
    parameter int EQP = 16,     // gpu3d_raster EQP: ... the palette's
    parameter int EQW = 6,      // gpu3d_raster EQW: log2 words asked for ahead
    parameter int EQWP = 0,     // the palette's alone, and its cache's queue (0: as EQW)
    parameter int PXD = 0,      // gpu3d_raster PXD: palette request-to-use stages added (timing only)
    parameter bit FPSKIP = 0,   // gpu3d_raster FPSKIP: the final pass skips the fog steps a frame does not use
    parameter bit TRU = 0,      // gpu3d_raster TRU: a texture read of one of the last two halfwords is reused
    parameter bit TRUL = 0,     // gpu3d_raster TRUL: TRU with one entry per read slot
    parameter bit FPCLR = 0,    // gpu3d_raster FPCLR: the final pass's clear waits for a free write clock from F_3 on
    // YLIM2 (RING): the store may stream two lines further past the ring's
    // writes (the final pass is two lines behind the store at least); the
    // final pass holds while its line's staging slot is still full
    parameter bit YLIM2 = 0,
    // LLR (RING, the four slot RAMs): a late line the raster has started shows
    // the polygons drawn so far over the clear colour (the DS rule, hwref run
    // 33), copied from the raster's line buffer, instead of the rear plane
    parameter bit LLR = 0,
    // RPRI (RING): nds_g3d_ring RPRI, the needed line's read before a staged line's write
    parameter bit RPRI = 0,
    // NDQ (RING): nds_g3d_ring NDQ, timing only (nds_top TSP_2D bit 2)
    parameter bit NDQ = 0,
    // WYLD (RING, RPRI): nds_g3d_ring WYLD, a line's write gives way to the needed line's read at each block
    parameter bit WYLD = 0,
    // NX2 (RING): nds_g3d_ring NX2, line dline+2 fetched once the composed line is swept
    parameter bit NX2 = 0,
    // RH_AT (RING): nds_g3d_ring RH_AT, the needed line's read urgent that many clocks into a line (0: never)
    parameter int RH_AT = 0,
    // TR3: gpu3d_raster / nds_g3d_ring TR3 (three line-buffer slots), on
    // only without edge marking (it needs the fourth slot's line above)
    parameter bit TR3 = 1,
    parameter bit NXB = 0,      // gpu3d_raster NXB: no next-span register (timing only)
    parameter bit VREG = 0,     // gpu3d_raster VREG: the edge unit's vertex RAM output registered (timing only)
    parameter bit DSHARE = 0,   // gpu3d_raster DSHARE: one divider for the edge unit and the AA coverage start
    parameter bit LB2 = 0,      // gpu3d_raster LB2: line buffers as two RAMs per layer (2:1 read muxes)
    parameter int LB1 = 0,      // gpu3d_raster LB1: the top line buffer as one RAM, one read a clock (1: 1024 deep; 2: 40 bits a slot + the rest, one M10K fewer; 3 / 4: the top / the lower layer as 1, the other as 2)
    parameter bit EDEPTH = 0,   // gpu3d_raster EDEPTH: early depth (2 M10K)
    parameter bit LOV = 0,      // gpu3d_raster LOV: the next line starts while this one's pixels drain
    parameter bit EDIV4 = 0,    // gpu3d_raster EDIV4: the edge's perspective divider four bits a clock
    parameter bit SPO = 0,      // gpu3d_raster SPO: the walker loads a span without waiting for P0-P13 to empty
    parameter int SPO_SL = 4,   // ... its descriptor slots (gpu3d_raster SPO_SL)
    parameter bit SPOG = 0,     // ... or its descriptor through registers per pair of stages (gpu3d_raster SPOG)
    parameter int SPOG_N = 2,   // ... stages per group (gpu3d_raster SPOG_N)
    parameter bit EDGE2 = 0,    // gpu3d_raster EDGE2: a second edge unit (a polygon's two edges at once)
    parameter bit EP2 = 0,      // gpu3d_raster EP2: the edge unit as two stages (two edges at once)
    parameter bit FDB = 0,      // gpu3d_raster FDB (EP2): the input stage one polygon ahead of stage 1
    // RING: the 3D line ring in SDRAM (nds_g3d_ring on the rg_* ports, a 46-line
    // lead) instead of the 8 lines on chip (u_ring)
    parameter bit RING = 0,
    // RESTART: a frame starts at line 215 even when the raster is still on
    // the last one (DS, run 24: the renderer starts every frame on time); the
    // raster restarts and the old frame's texel answers are dropped. 0: the
    // frame start is skipped and the raster carries on with the old frame
    parameter bit RESTART = 0,
    // switchable 3D features (docs/budget-3d.md, options table rows 7-9, 14):
    // 1 as the DS; 0 falls back to the DS's behaviour with the feature off
    // (gpu3d_raster FEAT_*): no AA = hard edges, no toon/highlight = the
    // polygon colour as in modulate mode, no fog, no alpha test (alpha 0
    // only), no edge marking, no shadow polygons (mode 3 skipped), no lower
    // layer (AA edges, shadows and translucent edges against the clear plane)
    parameter bit FEAT_AA = 1,
    parameter bit FEAT_TOON = 1,
    parameter bit FEAT_FOG = 1,
    parameter bit FEAT_ATEST = 1,
    parameter bit FEAT_EDGE = 1,
    parameter bit FEAT_REAR = 0,        // gpu3d_raster FEAT_REAR: the rear-plane bitmap
    parameter bit FEAT_SHADOW = 1,
    parameter bit FEAT_LOWER = 1,
    parameter bit GX_USORT = 1'b1, // gpu3d_geom USORT: the polygon sort in the geometry microcode (0: gpu3d_gxsort)
    parameter bit GX_LUNIT = 1'b0, // gpu3d_geom LUNIT: the lighting unit
    parameter int GX_VFIN  = 0,    // gpu3d_geom VFIN (2: VFIN-lite)
    parameter bit GX_FF    = 1'b0, // gpu3d_geom FF: the geometry redesign (with GX_USORT, GX_LUNIT, GX_VFIN 1)
    parameter int GX_PAR = 0,      // gpu3d_geom GX_PAR: the number of GX_PAR steps, cumulative (docs/geometry-engine-par.md); 0: today's engine
    // STORE_SD (with GX_SPILL): the polygon store's records in SDRAM at word 0x0F0000 (byte 0x3C0000, 256 KiB; the GX spill ends at 0x380000) through the
    // rg_* ports, not in PSRAM: 4 word writes a record into the write chain, reads as 8-word blocks (the 4 words of the
    // record kept). The PSRAM goes to the CPUs and DMA: ~23K word writes and ~5.7K 4-word reads less a game frame on mkds-pack
    parameter bit STORE_SD = 1'b0,
    parameter bit GX_SPILL = 1'b0, // gpu3d_geom SPILL: GX entries beyond the on-chip 512 spill to SDRAM (shares the rg_* ports)
    parameter bit GX_SPLEAN = 1'b0, // gpu3d_gxfront SP_LEAN (with GX_SPILL)
    parameter bit GX_GATH16 = 1'b0, // gpu3d_gxfront GATH16: the spill's gather 16 entries deep
    parameter bit GX_FFVTX = 1'b0,  // gpu3d_geom FF_VTX: vertex commands decoded in hardware (with GX_FF; docs/gx-speed-study.md C1)
    parameter int GX_EAW = 9,       // gpu3d_geom EAW: the GX entry RAM's address bits (11: 2,048 entries, the Burnout dev card)
    parameter bit GX_TC1 = 1'b0,    // gpu3d_geom FF_TC1: TEXCOORD texture mode 1 on the vector MAC lanes (with GX_FF; docs/gx-speed-study.md C2)
    parameter bit GX_RF_PUMP = 1'b0,   // GX register file with related 2x write phase
    parameter bit GX_BEGF = 1'b0,      // gpu3d_geom BEGF: a BEGIN of separate polygons in the vertex front
    parameter bit GX_FBS = 1'b0,       // gpu3d_geom FBS: the finish unit's words in its beat store alone
    parameter bit GX_LPIPE = 1'b0,     // GX: NORMALs and their lights overlapped (gpu3d_geom LPIPE)
    parameter bit GX_LSTATE = 1'b0,      // GX: the light and material commands from the front to the lighting unit (gpu3d_gxeng LSTATE)
    parameter bit GX_MXF = 1'b0,      // GX: matrix commands and clip-matrix rebuilds before the queued polygon jobs (gpu3d_gxeng MXF)
    parameter bit GX_BEGS = 1'b0,      // GX: a strip's BEGIN, and the one after a strip, from the front too (gpu3d_gxeng BEGS; needs BEGF)
    parameter bit GX_VMM = 1'b0,      // GX: matrix products on the vector lanes, in place, and mode 2's copies in pairs (gpu3d_gxeng VMM; needs FBS)
    parameter bit GX_CLU = 1'b0,      // GX: the clip in a unit of its own (gpu3d_gxclip, gpu3d_gxrom_up3ml)
    parameter bit GX_DSCOST = 1'b0,     // GX: the front's matrix command and test costs as the DS's, by matrix mode (R205, R206), not mode 2's in every mode
    parameter bit GX_DSCNT = 1'b0,      // GX: RAM_COUNT past the RAMs and the overflow flag at the 2,048th polygon, as the DS (R218)
    parameter bit GX_CULU = 1'b0,      // GX: the polygons' facing from a unit of its own, beside the microcode (gpu3d_gxcull, gpu3d_gxrom_up3mu; needs CLU)
    parameter bit GX_TG3 = 1'b0,      // GX: texture coordinates from the vertex (mode 3) by the front as well (needs TGN and CULU)
    parameter bit GX_LFU = 1'b0,      // GX: the finish unit gpu3d_gxfin (one divider for X, Y and Z; two M10K), step A's image alone so far (needs EPV and FBS)
    parameter bit GX_M32 = 1'b0,      // GX: every matrix product and the clip matrix on lanes of 32-bit words, lane 0 no scalar MAC (gpu3d_gxeng M32, gpu3d_gxrom_up3mx; needs VMM, CLU, CULU, TG3 and LFU)
    parameter bit GX_CUL1 = 1'b0,      // GX: the cull unit on one multiplier (gpu3d_gxcull1; needs CULU and TG3)
    parameter bit GX_CLU1 = 1'b0,      // GX: the clip unit in less room (gpu3d_gxclip1; with CLU)
    parameter bit GX_LVO = 1'b0,       // GX: LSTATE: LIGHT_VECTORs overlapped, 12 clocks each for 20 (gpu3d_gxlight3 LVO)
    parameter bit GX_SRCH1 = 1'b0,     // GX: one search for a packed command word's next command, a clock after the word is taken (gpu3d_gxfront SRCH1); the same clocks
    parameter bit GX_TXW = 1'b0,       // GX: a TEXIMAGE_PARAM token writes three words, not five: 4 clocks for 6
    parameter bit GX_MTF = 1'b0,       // GX: with MPC, LFU: a matrix command and the polygon behind it 9 to 12 clocks shorter: the finish unit's key goes before the collected parameters
    parameter bit GX_NALU = 1'b0,      // GX: the microcode's ALU of 17 bits, all matrix products on the lanes (gpu3d_gxeng NALU, gpu3d_gxrom_up3my; needs M32 and CUL1)
    parameter bit GX_DSA = 1'b0,      // GX: with NALU, the lanes' sums down two chains of four DSP blocks (gpu3d_gxeng DSA, gpu3d_gxrom_up3mz)
    parameter bit GX_TGN = 1'b0,      // GX: texture coordinates from the normal (mode 2) by the front's TEXCOORD sequence, not the microcode (needs CMX, FF_TC1)
    parameter bit GX_MXH = 1'b0,      // GX: the polygon jobs also wait while a matrix command runs, so that the clip-matrix rebuild goes first and the job runs beside the vertex (needs MXF)
    parameter bit GX_MPC = 1'b0,      // GX: the front collects a matrix command's parameters but the last, beside the last vertex's transform and the polygon jobs (needs MXF)
    parameter bit GX_FWT = 1'b0,       // GX: the front's word register without its late enable (gpu3d_gxeng FWT); the same clocks
    parameter bit GX_HC0R = 1'b0,       // GX: no vertex in transform, in a register (gpu3d_gxeng HC0R); the same clocks
    parameter bit GX_VPE = 1'b0,        // GX: VTX_16's first word loads while the count is 0 (gpu3d_gxeng VPE); the same clocks
    parameter bit GX_CWR = 1'b0,        // GX: the divider's busy flag -> the clip unit's next write, one cell (gpu3d_gxclip1 CWR); the same clocks
    parameter bit GX_PWS = 1'b0,        // GX: which word the first write takes, without whether it goes (gpu3d_gxeng PWS); the same clocks
    parameter bit GX_APA = 1'b0,        // GX: POLYGON_ATTR's bits while it is the head (gpu3d_gxeng APA); the same clocks
    parameter bit GX_CWN = 1'b0,        // GX: the clip unit's next write without the outcodes (gpu3d_gxclip1 CWN); the same clocks
    parameter bit GX_LTM = 1'b0,        // GX: two shorter waits in the lighting unit (gpu3d_gxlight3 LTM); the same clocks
    parameter bit GX_LFP = 1'b0,       // GX: the lighting unit's start from the front's own waits (gpu3d_gxeng LFP); the same clocks
    parameter bit GX_C0R = 1'b0,       // GX: a chain's first step in a register (gpu3d_gxeng C0R); the same clocks
    parameter bit GX_RFA2 = 1'b0,      // GX: the register file's port A select and address twice (gpu3d_gxeng RFA2); the same clocks
    parameter bit GX_BSYE = 1'b0,      // GX: GXSTAT busy also while the engine still works on entries the timing model has charged for (I18)
    parameter bit GX_PFM = 1'b0,       // GX: the 16-bit tests of the projection's and position matrix's words taken from the microcode's write, the only one those words have (gpu3d_gxeng PFM)
    parameter bit GX_EPV = 1'b0,       // gpu3d_geom EPV: with GX_RF_W2 and GX_PAR 3, the finish unit's phase 0 per vertex, early
    parameter bit GX_RF_W2 = 1'b0,     // gpu3d_geom RF_W2: with GX_RF_PUMP and GX_SPLIT, the front's vertex words on a second write
    parameter bit GX_FUSD = 1'b0,   // gpu3d_geom FU_SHDIV: with GX_PAR 3, the finish unit's divisions on the engine's divider (docs/gx-speed-study.md §10)
    parameter bit GX_FUZS = 1'b0,   // gpu3d_geom FU_ZSH: with GX_PAR 3 and not GX_FUSD, the finish unit's Z on the engine's divider, X and Y on two own
    parameter bit GX_FUBG = 1'b0,   // gpu3d_geom FU_BG: with GX_PAR 3, the finish unit's phase 1 (header and beats) in the background
    parameter bit GX_MS = 1'b0,     // gpu3d_geom MS: with GX_PAR 3, the clip-matrix rebuild on the vector MAC (docs/gx-speed-study.md §9)
    parameter bit GX_SPLIT = 1'b0,  // gpu3d_geom SPLIT: with GX_PAR 3 and GX_FUBG, the hardwired vertex front (engine31 step 2)
    parameter bit GX_ENGM10K = 1'b1, // gpu3d_geom ENG_TM10K: the engine's VC and VOC tables in M10K (0: MLAB, -2 M10K)
    parameter bit VYS_M10K = 1'b1,   // gpu3d_front VYS_M10K: the vertex y table in an M10K (0: MLAB, -1 M10K)
    parameter int GX_SPAW = 12,     // gpu3d_gxfront SP_AW: the spill ring 2^GX_SPAW entries (8 bytes each) in SDRAM
    // GX_NOGAP: a posted word (dx_valid) is taken in the clock the posted word before it completes (g_wait low), not a
    // clock after g_* empties: the empty clock made a one-entry GX FIFO word 5.3 clk_sys (2.65 system cycles) against
    // the DS's 2.08 (R130; Burnout wt6: the DMA waited for the port, docs/results/burnout-gx-intake-20261203). Writes only
    // (a read, io_req, still waits for g_* to empty)
    parameter bit GX_NOGAP = 1'b0,
    // GX_EFLOOR: posted words are taken no closer than the DS's cost of the word before, by the FIFO entries it made
    // (R130, hwref gxwords v1 on the DS 2026-12-04: 1 + entries system cycles a word, 2.00 / 3.00 / 4.00 / 5.00 for 1-4
    // entries; 2.08 with one in run 37): 4 / 6 / 8 / 10 clk_sys from one take to the next (1 entry: DMA_PACE_GX's 4.25 sets the rest)
    parameter bit GX_EFLOOR = 1'b0,
    // GX_SKID2: one skid word between the fabric and g_*: the fabric hands a posted word over whenever the skid is
    // empty (dx_ready = !sk_v, a register) and goes on to its next unit; g_* takes from the skid (in order) when it is
    // free (GX_NOGAP: in the clock its word completes) and GX_EFLOOR allows. Without it the fabric's 4-clk unit loop
    // and the front's 4-5 clk intake (counted at step B, every second clock) waited on each other through one word:
    // Burnout wt6 5.35 clk a one-entry word against the DS's 4.16 (R130). DX_SKID (the earlier skid) stays 0
    parameter bit GX_SKID2 = 1'b0,
    // GX_GLD (with GX_SKID2): g_*'s address, data and decode load whenever g_* is empty, without the I/O decode of the
    // address; only g_req, g_busy, g_rd and g_dx say that a word is there. Timing only (#4394: fabric addr -> g_wpre -0.453 ns)
    parameter bit GX_GLD = 1'b0,
    parameter bit IO_CR = 1'b0,      // timing only: the clear, fog and alpha registers (0x340-35F) are written on io_cr (nds_fabric IOHQ), not io_req && own
    parameter bit DX_SKID = 1'b0,  // a second posted DMA_GX word waits in a skid register while g_* waits for the front
    // the texture and palette caches' tag stores double-pumped on clk_2x (nds_lcache PUMP: 2 -> 1 M10K each)
    parameter bit PUMP = 1'b0,
    // SWHOLD: a swap the engine reaches late (after SWIN, up to line 215) still sorts, and the frame start waits
    // for its sort output (at most SWM clocks) instead of the swap waiting for the next VBlank (below)
    parameter bit SWHOLD = 1'b0,
    parameter bit SWPC = 1'b0,      // SWHOLD: a late sort runs once the started frame is drawn, not at the next VBlank
    // LMARK (debug cards only): a late 3D line shows an opaque colour by cause instead of the rear plane: red, the
    // raster not done and the frame start held (SWHOLD); yellow, the raster not done, the frame started at line
    // 215; green, the raster done but the ring could not deliver it (RING); magenta, a skipped frame (RESTART 0)
    parameter bit LMARK = 1'b0,
    // SSL: nds_g3d_store SL, log2 pool slots (the most polygons on one line: MKDS race intro 252-260)
    parameter int SSL = 8,
    parameter int SCL = 10,     // nds_g3d_store CL, log2 pool vertex chunks (ff4-newgame: 1,084 vertices on one line)
    parameter int SWQAW = 4,    // nds_g3d_store WQ_AW, log2 write-queue records (plan-next §24 A)
    parameter bit SURG = 0,     // nds_g3d_store URG: p_urg to nds_mr_arb (plan-next §24 B)
    // nds_g3d_store's PSRAM blocks (core_top_ds STORE_BW, plan-next §26 a): bit 0 the writer's records as block writes
    // (WBLK), bit 1 the loader's vertex pairs as 8-word reads (LBLK); the PSRAM store only (not STORE_SD)
    parameter int SBW = 0,
    parameter bit SORDX = 0,    // nds_g3d_store ORDX: the order's bit 10 in the link RAM (nds_top MEM_CUT bit 1)
    parameter bit SFLINK = 0,   // nds_g3d_store FLINK: the free slots and chunks as chains in the link RAMs, no free-list RAMs
    parameter bit SDROP = 0,    // nds_g3d_store DROP: a line's arrival the pool can't hold is dropped, not the frame (item 16)
    // RLEAD (RING): nds_g3d_ring LEAD, the lines the raster may run ahead of the composed line (the DS's 48-line buffer: 46)
    parameter int RLEAD = 46
) (
    input  logic        clk,
    input  logic        clk_2x,         // PUMP: 2 x clk, phase 0
    input  logic [6:0]  ss_gxpage,      // save states: the register window's page of the engine's register file (0: the DS's own registers)
    input  logic        rst,
    input  logic        tick,
    input  logic        geom_en,        // POWCNT1 bit 3
    input  logic        rend_en,        // POWCNT1 bit 2
    input  logic        vblank,         // pulse: line 192 starts
    input  logic        line215,        // pulse: line 215 starts
    input  logic        sw_close,       // SWHOLD pulse: the late-swap window closes (line 215 + G3D_SWL)
    input  logic        sw_lim,         // SWHOLD pulse: the frame start waits no longer (7 lines later)
    input  wire  [2:0]  resolution,
    input  logic [15:0] disp3dcnt,
    // I/O 0x320-0x7FF (ARM9): io_req for one cycle, io_ack when done
    input  logic        io_req,
    input  logic        io_cr,          // io_req on 0x340-0x35F, straight from nds_fabric
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [11:2] io_addr,
    input  logic [31:0] io_wdata,
    output logic        io_ack,
    output logic [31:0] io_rdata,
    // a DMA unit's word to the GX FIFO or a command port, posted (nds_fabric
    // DMA_GX): io_addr/io_wdata with dx_valid instead of io_req, no io_ack;
    // dx_ready while no word waits for the engine (the fabric holds other
    // GX accesses until then)
    input  logic        dx_valid,
    output logic        dx_ready,
    output logic        dx_idle,        // no posted word waits (g_* and the skid empty): the ARM9's 3D accesses may go
    output logic        irq_gxfifo,
    output logic        dma_gx_low,
    output logic        ovf_set,
    output logic        udf_set,        // DISP3DCNT bit 12: a 3D line composed before the raster finished it or the ring delivered it
    // PSRAM for the polygon store (main-RAM words, through nds_mr_arb)
    output logic        p_req,
    output logic        p_we,
    output logic        p_urg,          // the store's write queue is nearly full (nds_mr_arb b_urg; SURG)
    output logic [22:2] p_addr,
    output logic [31:0] p_wdata,
    output logic        p_n8,           // SBW: a block (nds_mr_arb b_n8), 4 words with p_w4
    output logic        p_w4,
    input  logic        p_wnext,
    input  logic        p_ack,
    input  logic        p_rvalid,
    input  logic [31:0] p_rdata,
    // VRAM block reads (through nds_blk_arb)
    input  logic        vram_wr,
    output logic        t_req,
    output blk_t        t_blk,
    output logic        t_half,         // TC_HB, PC_HB: the block is 16 bytes, two beats from t_word
    output logic [1:0]  t_word,         // TC_CWF: the texture block's first 64-bit beat (0 for palette blocks)
    input  logic        t_ack,
    input  logic        t_rvalid,
    input  logic [63:0] t_rdata,
    // 3D layer for the 2D engine
    input  logic        l3d_go,         // engine A's BG job for line l3d_line starts
    input  logic [7:0]  l3d_line,
    input  logic [7:0]  l3d_raddr,
    output logic [31:0] l3d_rdata,
    // the 3D line ring's SDRAM ports (core_top_ds RING; docs/phase2-integration.md
    // "3D line ring in SDRAM"): block writes, 8 consecutive words (rg_wack per
    // word), and 32-byte block reads (rg_rack, then 8 rg_rvalid). Not used yet.
    output logic        rg_wreq,
    output logic [23:0] rg_waddr,           // SDRAM word address
    output logic        rg_wlast,           // STORE_SD: this write ends a block shorter than 8 words
    output logic [31:0] rg_wdata,
    input  logic        rg_wack,
    output logic        rg_rreq,
    output logic        rg_hurry,       // RH_AT: the ring's needed-line read is late (the SDRAM bus serves port 6 first)
    output logic [23:0] rg_raddr,
    input  logic        rg_rack,
    input  logic        rg_rvalid,
    input  logic [31:0] rg_rdata,
    input  logic [8:0]  rg_wfill, rg_wpcnt, // RFENCE: the shared write FIFO's fill and pop count (nds_g3d_ring FENCE)
    input  logic        rg_wdrained,        // all ring writes so far are in the SDRAM controller: a line written before
                                            // this rose may be read (the write FIFO drains in <= ~130 clk_sys)
    // geometry diagnostics (docs/diag.md, events 11-18, value words 1-2, latency histogram 1); unconnected
    // in a release build, so pruned
    output logic [7:0]  diag_g_ev,      // per clock: engine busy, GX stall DS-full, GX stall engine-behind,
                                        // engine held by the store, swap built, entry executed, fetcher
                                        // waiting for the loader, loader waiting for the PSRAM grant
    output logic [31:0] diag_g_val,     // {polygons, vertices} at the last swap built
    // the swap's display path (nds_top G3D_SWROUTE): the DS model takes a swap at the VBlank, the engine's sort of a
    // swap ends (the store builds that bank), a frame starts (it draws the newest bank)
    output logic        ev_swtake,
    output logic        ev_swdone,
    output logic        ev_frgo,
    output logic [15:0] diag_g_used,    // most entry-RAM entries in use in the last frame
    output logic        diag_s_start,   // the store's PSRAM read granted
    output logic        diag_s_stop,    // its first beat
    // raster diagnostics (docs/diag.md events 0-10, value word 0, latency
    // histogram 0, line histogram 0); unconnected in a release build, so pruned
    output logic [10:0] diag_r_ev,      // per clock: phase stream, edge, pixel, final; late line; restart;
                                        // texture block, palette block; pixel; texel request; ring underrun
    output logic [31:0] diag_r_val,     // {first late line (FFFF: none), minimum ring lead (signed)} of the last frame
    output logic        diag_t_start,   // a texture/palette block accepted
    output logic        diag_t_stop,    // the first beat of the oldest block in flight
    output logic        diag_l3d_v,     // a late line (as diag_r_ev[4]) ...
    output logic [8:0]  diag_l3d_line   // ... and which
);
    // ------------------------------------------------------------------ I/O
    // 0x320-0x3BF here (answered the next cycle); 0x400-0x7FF to the geometry
    // engine: writes are held while it signals io_wait, reads wait for its ack
    wire        own   = io_addr[11:10] == 2'b00;               // 0x000-0x3FF
    logic       g_req, g_we, g_busy, g_rd;
    logic       g_dx;           // the word in g_* is a posted DMA word (dx_valid): no io_ack
    // DX_SKID: a posted word arriving while g_* holds another posted word waits in sk_*; it moves to g_*
    // the clock after g_* completes, the clock a word from the fabric would have arrived (the front's PRE
    // needs a clock between a write's completion and the next word)
    logic       sk_v;
    logic [3:0] sk_be;
    logic [9:2] sk_addr;
    logic [31:0] sk_wdata;
    logic [20:0] sk_pre;
    // GX_EFLOOR: clocks since the last posted word was taken (saturating), and the entries the posted word in g_* made
    // (its completing clock's wr_ents, then held)
    logic [3:0] fl_t;
    logic [2:0] fl_n;
    logic [2:0] g_wents;
    logic       g_wait;
    wire        g_cmpl = g_busy && !g_rd && !g_wait;               // the write in g_* completes this clock
    wire  [2:0] fl_ne  = g_cmpl ? g_wents : fl_n;
`ifdef GX_EFLOOR_MUT
    wire  [3:0] fl_lim = fl_ne == 3'd4 ? 4'd7 : fl_ne == 3'd3 ? 4'd8 : fl_ne == 3'd2 ? 4'd6 : 4'd4;   // (mutant: 4 entries 7)
`elsif GX_EFLOOR2_MUT
    wire  [3:0] fl_lim = fl_ne == 3'd4 ? 4'd10 : fl_ne == 3'd3 ? 4'd8 : fl_ne == 3'd2 ? 4'd5 : 4'd4;  // (mutant: 2 entries 5, the old interpolation)
`else
    wire  [3:0] fl_lim = fl_ne == 3'd4 ? 4'd10 : fl_ne == 3'd3 ? 4'd8 : fl_ne == 3'd2 ? 4'd6 : 4'd4;
`endif
    wire        fl_ok  = !GX_EFLOOR || fl_t >= fl_lim;
    // GX_NOGAP: take the next posted word now, after a word that staged entries (a packed word with none completes in
    // its own accepting clock, and the front's registered decode of it, pk_upb, needs the clock after: the old gap)
    // TSP2: g_dx && g_busy says already that a write waits in g_* (g_req, g_we), and a word being staged that it is a FIFO write
    localparam bit GLS = TSP2 && GX_GLD && GX_SKID2 && !DX_SKID;
    wire        g_wngo;
    wire        ng_old  = GX_NOGAP && g_dx && g_cmpl && g_wents != 3'd0;
    wire        ng_cond = GLS ? GX_NOGAP && g_dx && g_busy && g_wngo : ng_old;
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && GLS && ng_cond != ng_old) $error("nds_gpu3d TSP2: the word completes with entries: %b, from the staging alone %b", ng_old, ng_cond);
    // synthesis translate_on
    wire        ng_take = !DX_SKID && !GX_SKID2 && ng_cond;
    // GX_SKID2: g_* takes a posted word this clock (from the skid first, else straight from the fabric)
    wire        s2_load = GX_SKID2 && (!g_busy || ng_cond) && fl_ok;
`ifdef GX_SKID2_MUT
    wire        s2_fromsk = 1'b0;                                       // (mutant: the skid's word overtaken)
`else
    wire        s2_fromsk = s2_load && sk_v;
`endif
    wire        s2_fromfab = s2_load && !s2_fromsk && dx_valid;
`ifdef GX_GLD_MUT
    wire        g_ld = 1'b1;                                            // (mutant: loads over a word that is still being taken)
`else
    wire        g_ld = !g_busy;                                         // GX_GLD: nothing in g_*
`endif
    // a posted word loaded into g_* (GX_EFLOOR counts from it)
    wire        g_pload = GX_SKID2 ? s2_fromsk || s2_fromfab : dx_valid && dx_ready;
    assign dx_ready = GX_SKID2 ? !sk_v : DX_SKID ? !sk_v && (!g_busy || g_dx && !g_rd) : (!g_busy || ng_take) && fl_ok;
`ifndef ALTERA_RESERVED_QIS
    // the port's contract (gpu3d review of GX_NOGAP / GX_SKID2): the fabric offers a posted word only with dx_ready
    // (nds_fabric dx_valid = S_GO && ugw && dx_ready), which the paths with every option off rely on; NOGAP only with
    // SKID2 (alone its dx_ready takes the front's wr_wait into the fabric), and the two skids not together (both write sk_*)
    always_ff @(posedge clk) if (!rst && dx_valid && !dx_ready) $error("nds_gpu3d: a posted GX word offered without dx_ready");
    initial if (GX_NOGAP && !GX_SKID2) $error("nds_gpu3d: GX_NOGAP needs GX_SKID2 (dx_ready a register)");
    // GX_GLD: an I/O request to the engine finds g_* and the skid empty (the fabric's gx_hold and pk_hold, and its wait for io_ack)
    always_ff @(posedge clk) if (!rst && GX_GLD && io_req && !own && (g_busy || sk_v)) $error("nds_gpu3d: GX_GLD: an I/O request over a word in g_*");
    initial if (GX_GLD && (!GX_SKID2 || DX_SKID)) $error("nds_gpu3d: GX_GLD needs GX_SKID2 without DX_SKID");
    initial if (DX_SKID && GX_SKID2) $error("nds_gpu3d: DX_SKID and GX_SKID2 both write the skid");
`endif
    assign dx_idle  = !g_busy && !((DX_SKID || GX_SKID2) && sk_v);
    logic [3:0] g_be;
    logic [9:2] g_addr;
    logic [31:0] g_wdata, g_rdata;
    // the GX front's decode of a packed command word, registered with g_wdata (a timing path, #454/#455)
    logic [20:0] g_wpre, io_pre;
    gpu3d_gxpre #(.SRCH1(GX_SRCH1)) u_gxpre (.d(io_wdata), .pre(io_pre));
    logic       g_ack;
    logic [15:0] edge_tab [0:7];
    logic [31:0] clear_attr1, clear_attr2, fog_color;
    logic [14:0] fog_offset;
    logic [4:0]  alpharef_val;
    // table words (edge 0x330-0x33F, fog 0x360-0x37F, toon 0x380-0x3BF) in a
    // byte-enabled RAM at index addr[7:2]; copied at VBlank
    logic [3:0]  tw_we;
    logic [5:0]  tr_a;
    logic [31:0] tr_q;
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && IO_CR && io_cr !== (io_req && io_addr[11:5] == 7'b0011010))
        $error("nds_gpu3d IO_CR: io_cr %b, io_req %b, address %h", io_cr, io_req, {io_addr, 2'b00});
`endif
    assign tw_we = (io_req && io_we && own && io_addr[9:8] == 2'b11 &&
                    (io_addr[7:4] == 4'h3 || io_addr[7:5] == 3'b011 || io_addr[7:6] == 2'b10)) ? io_be : 4'd0;
    nds_sdp_ram #(.AW(6)) u_tab (.clk, .we(tw_we), .waddr(io_addr[7:2]), .wdata(io_wdata), .raddr(tr_a), .rdata(tr_q));

    always_ff @(posedge clk) begin
        io_ack <= 1'b0;
        if (rst) begin
            g_busy <= 1'b0; g_req <= 1'b0; g_dx <= 1'b0; sk_v <= 1'b0; fl_t <= 4'd15; fl_n <= 3'd0;
            clear_attr1 <= 32'd0; clear_attr2 <= 32'd0; fog_color <= 32'd0; fog_offset <= 15'd0; alpharef_val <= 5'd0;
        end else begin
            if (IO_CR && io_cr && io_we) case (io_addr[4:2])         // (the same registers as below)
                3'd0: if (io_be[0]) alpharef_val <= io_wdata[4:0];
                3'd4: for (int b = 0; b < 4; b++) if (io_be[b]) clear_attr1[b*8 +: 8] <= io_wdata[b*8 +: 8];
                3'd5: for (int b = 0; b < 4; b++) if (io_be[b]) clear_attr2[b*8 +: 8] <= io_wdata[b*8 +: 8];
                3'd6: for (int b = 0; b < 4; b++) if (io_be[b]) fog_color[b*8 +: 8] <= io_wdata[b*8 +: 8];
                3'd7: begin
                    if (io_be[0]) fog_offset[7:0]  <= io_wdata[7:0];
                    if (io_be[1]) fog_offset[14:8] <= io_wdata[14:8];
                end
                default: ;
            endcase
            if (io_req && own) begin
                io_ack <= 1'b1;
                io_rdata <= io_addr[9:2] == 8'hC8 ? {26'd0, rdl} : 32'd0;   // 0x320 RDLINES_COUNT: the last frame's minimum lead (rdl)
                if (io_we && !IO_CR) begin
                    case (io_addr[9:2])
                        8'hD0: if (io_be[0]) alpharef_val <= io_wdata[4:0];                       // 0x340
                        8'hD4: for (int b = 0; b < 4; b++) if (io_be[b]) clear_attr1[b*8 +: 8] <= io_wdata[b*8 +: 8];
                        8'hD5: for (int b = 0; b < 4; b++) if (io_be[b]) clear_attr2[b*8 +: 8] <= io_wdata[b*8 +: 8];
                        8'hD6: for (int b = 0; b < 4; b++) if (io_be[b]) fog_color[b*8 +: 8] <= io_wdata[b*8 +: 8];
                        8'hD7: begin
                            if (io_be[0]) fog_offset[7:0]  <= io_wdata[7:0];
                            if (io_be[1]) fog_offset[14:8] <= io_wdata[14:8];
                        end
                        default: ;
                    endcase
                end
            end else if (DX_SKID && !g_busy && sk_v) begin
                g_busy <= 1'b1; g_req <= 1'b1; g_rd <= 1'b0; g_dx <= 1'b1; sk_v <= 1'b0;
                g_we <= 1'b1; g_be <= sk_be; g_addr <= sk_addr; g_wdata <= sk_wdata; g_wpre <= sk_pre;
            end else if (DX_SKID && g_busy && dx_valid) begin
                sk_v <= 1'b1; sk_be <= io_be; sk_addr <= io_addr[9:2]; sk_wdata <= io_wdata; sk_pre <= io_pre;
            end else if (io_req || (dx_valid && !g_busy && !GX_SKID2)) begin
                g_busy <= 1'b1; g_req <= 1'b1; g_rd <= !io_we; g_dx <= dx_valid;
                if (!GX_GLD) begin g_we <= io_we; g_be <= io_be; g_addr <= io_addr[9:2]; g_wdata <= io_wdata; g_wpre <= io_pre; end
            end
            if (g_busy) begin
                if (g_rd) begin
                    g_req <= 1'b0;
                    if (g_ack) begin g_busy <= 1'b0; io_ack <= 1'b1; io_rdata <= g_rdata; end
                end else if (!g_wait) begin
                    g_req <= 1'b0; g_busy <= 1'b0; io_ack <= !g_dx; io_rdata <= 32'd0;
                end
            end
            // GX_NOGAP: the next posted word, taken in the clock this one completes
            if (ng_take && dx_valid) begin
                g_busy <= 1'b1; g_req <= 1'b1; g_rd <= 1'b0; g_dx <= 1'b1;
`ifdef GX_NOGAP_MUT
                g_we <= io_we; g_be <= io_be; g_addr <= io_addr[9:2]; g_wpre <= io_pre;   // (mutant: the word before's data kept)
`else
                g_we <= io_we; g_be <= io_be; g_addr <= io_addr[9:2]; g_wdata <= io_wdata; g_wpre <= io_pre;
`endif
            end
            // GX_EFLOOR
            // GX_SKID2: the skid's word, or the fabric's straight, into g_*; else the fabric's into the skid
            if (s2_fromsk) begin
                g_busy <= 1'b1; g_req <= 1'b1; g_rd <= 1'b0; g_dx <= 1'b1;
                if (!GLS) begin g_we <= 1'b1; g_be <= sk_be; g_addr <= sk_addr; g_wdata <= sk_wdata; g_wpre <= sk_pre; end
                sk_v <= 1'b0;
            end else if (s2_fromfab) begin
                g_busy <= 1'b1; g_req <= 1'b1; g_rd <= 1'b0; g_dx <= 1'b1;
                if (!GLS) begin g_we <= io_we; g_be <= io_be; g_addr <= io_addr[9:2]; g_wdata <= io_wdata; g_wpre <= io_pre; end
            end else if (GX_GLD && !GLS && g_ld) begin
                g_we <= io_we; g_be <= io_be; g_addr <= io_addr[9:2]; g_wdata <= io_wdata; g_wpre <= io_pre;
            end
            // TSP2: the word by the skid's own flag, loaded whenever g_* is empty or empties: the late signals are left as one enable. A
            // load with no word behind it is not marked (g_req, g_busy)
            if (GLS && (!g_busy || ng_cond && fl_ok)) begin
`ifdef GX_GLS_MUT
                g_we <= 1'b1; g_be <= io_be; g_addr <= io_addr[9:2]; g_wdata <= io_wdata; g_wpre <= io_pre;     // (mutant: past the skid's word)
`else
                g_we <= sk_v || io_we; g_be <= sk_v ? sk_be : io_be; g_addr <= sk_v ? sk_addr : io_addr[9:2];
                g_wdata <= sk_v ? sk_wdata : io_wdata; g_wpre <= sk_v ? sk_pre : io_pre;
`endif
            end
            if (GX_SKID2 && dx_valid && !s2_fromfab) sk_v <= 1'b1;
            // the skid's word loads in every clock without one in it: it is read only with sk_v, and the fabric hands a word over only while the skid
            // is empty (dx_ready). So the front's late answer (g_wait: powcnt1 -> wr_wait -> fl_ne -> s2_load) isn't its enable (#4511: -0.645 ns, 48 ends)
`ifdef GX_SKLD_MUT
            if (GX_SKID2) begin sk_be <= io_be; sk_addr <= io_addr[9:2]; sk_wdata <= io_wdata; sk_pre <= io_pre; end           // (mutant: over a word that waits)
`else
            if (GX_SKID2 && !sk_v) begin sk_be <= io_be; sk_addr <= io_addr[9:2]; sk_wdata <= io_wdata; sk_pre <= io_pre; end
`endif
            if (g_pload) fl_t <= 4'd1; else if (fl_t != 4'd15) fl_t <= fl_t + 4'd1;
            if (g_cmpl) fl_n <= g_wents;
        end
    end

    // ------------------------------------------------------------- geometry
    logic         po_valid, po_ready, po_type, so_we, so_done;
    logic         s_draw;               // a swap's sort output must wait: it could not finish before frame_go
    logic         st_draw;              // nds_g3d_store f_live
    // the sort output (first SOW to SOD: <= 12.7K clk in sm64-castle, 7.3K mkds-heavy) starts only within SWIN
    // clocks of the VBlank, so it ends before line 215's frame_go (23 lines of 4,260 clk, ~98K); a later swap waits for
    // the next VBlank, as the DS applies a late SWAP_BUFFERS there
    localparam int SWIN = 70000;        // ~28K clk (twice the longest sort seen) before frame_go
    logic [16:0]  sw_vb;                // clocks since the VBlank (saturating)
    always_ff @(posedge clk) sw_vb <= (rst || vblank) ? 17'd0 : (&sw_vb ? sw_vb : sw_vb + 17'd1);
    // (a frame still drawn at the VBlank is already late: its remaining lines have been displayed, so the
    // sort may replace its tables; a frame started after the VBlank (frame_go) must not be cut: the window
    // closes 23 lines before it)
    // SWHOLD: the window stays open from the VBlank until sw_close (nds_top: line 215 + G3D_SWL) or the frame
    // start, whichever comes first, and the frame start waits while the engine owes a swap or sorts (sw_busy),
    // until sw_lim (7 lines, ~30K clk, later) at most: a sort that passed the window has ended by then (the 28K
    // margin SWIN keeps). MKDS's race intro, startline: the engine, busy all frame at the camera cut, reached
    // the sort 83.7K clk after the VBlank (later 102K); the frame was shown a frame late, which swapped the two
    // screens for good. It also waits while the store builds the swap's lists (192 clk, the write queue's
    // drain and 4 clk a polygon after SOD): a frame started then finds no lists and draws its first lines empty
    // (the window's 28K margin used to cover that; startline: the sky's top 38 lines). Without a late swap
    // frame_go comes at line 215 as before
    logic         sw_busy;              // gpu3d_geom: a swap the engine owes or sorts
    logic         st_bld;               // nds_g3d_store: the swap's lists are being built (the fetcher would find none)
    logic         sw_open, sw_hok;      // SWHOLD: the window is open; the frame start may still wait
    always_ff @(posedge clk) begin
        sw_open <= !rst && (vblank || (sw_open && !sw_close));
        sw_hok  <= !rst && (vblank || (sw_hok && !sw_lim));
    end
    logic         fg_vb;                // a frame started since the VBlank (frame_go, below)
    logic         fg_pend;              // line 215 has come, the frame start waits for sw_busy
    wire          fg_req = (line215 || fg_pend) && rend_en && geom_en;
`ifndef ALTERA_RESERVED_QIS
    // +fgdelay=N (simulation): every frame start waits N lines (4,260 clk) past line 215, as a held one would
    int fgd_n; logic [20:0] fgd_c;
    initial if (!$value$plusargs("fgdelay=%d", fgd_n)) fgd_n = 0;
    always_ff @(posedge clk) fgd_c <= line215 ? 21'd0 : fgd_c + (fgd_c[20] ? 21'd0 : 21'd1);
    wire          fg_simhold = fgd_n != 0 && (line215 || 32'(fgd_c) < fgd_n * 4260);   // (the count restarts after line215)
`else
    wire          fg_simhold = 1'b0;
`endif
    wire          fg_hold = (SWHOLD && (sw_busy || st_bld) && sw_hok) || fg_simhold;
    wire          fg_now = fg_req && !fg_hold;     // the frame starts (line215 && rend_en && geom_en without SWHOLD)
    always_ff @(posedge clk) fg_pend <= !rst && fg_req && fg_hold;
    // SWPC: once the frame has started, a late sort may run as soon as the store has drawn that frame (st_draw
    // low) rather than at the next VBlank: its frame is shown a frame late (or skipped by the next swap), but the
    // engine does not idle a frame at SDRAW, which kept it a frame behind for good once busy (MKDS intro on the
    // Pocket, NDSPlay8: the 3D on the wrong screen for many frames)
    assign s_draw = SWHOLD ? (fg_vb ? (SWPC ? st_draw : 1'b1) : !sw_open) : sw_vb >= 17'(SWIN);
    logic [127:0] po_data;
    logic [10:0]  po_index, so_pos, so_idx;
    logic         po_wv;
    logic [1:0]   po_wk;
    logic [31:0]  po_wd;
    logic [11:0]  so_count;
    logic         g_idle;
    logic [11:0]  g_npoly;
    logic [12:0]  g_nvert;
    logic [2:0]   g_dev;
    logic [12:0]  g_dused;
    logic [3:0]   st_diag;              // nds_g3d_store's diag_ld (0 with the on-chip store)
    // the GX spill's SDRAM ports and the ring's, arbitrated onto rg_* below
    logic        s_wreq, s_wack, s_rreq, s_rack, s_rvalid;
    logic [23:0] s_waddr, s_raddr;
    logic [31:0] s_wdata;
    logic        q_wreq, q_wack, q_rreq, q_rack, q_rvalid;
    // the polygon store's memory port: PSRAM (p_*), or STORE_SD's rg_*
    logic        sm_req, sm_we, sm_ack, sm_rvalid, sm_wack, sm_rack, sm_rv, sm_urg, sm_n8, sm_w4, sm_wnext;
    logic [22:2] sm_addr;
    logic [31:0] sm_wdata, sm_rdata;
    generate if (STORE_SD) begin : g_tsd
        assign p_req = 1'b0; assign p_we = 1'b0; assign p_addr = '0; assign p_wdata = 32'd0; assign p_urg = 1'b0;
        assign p_n8 = 1'b0; assign p_w4 = 1'b0; assign sm_wnext = 1'b0;
        assign sm_ack = sm_we ? sm_wack : sm_rack; assign sm_rvalid = sm_rv; assign sm_rdata = rg_rdata;
    end else begin : g_tp
        assign p_req = sm_req; assign p_we = sm_we; assign p_addr = sm_addr; assign p_wdata = sm_wdata; assign p_urg = sm_urg;
        assign p_n8 = sm_n8; assign p_w4 = sm_w4; assign sm_wnext = p_wnext;
        assign sm_ack = p_ack; assign sm_rvalid = p_rvalid; assign sm_rdata = p_rdata;
    end endgenerate
    logic [23:0] q_waddr, q_raddr;
    logic [31:0] q_wdata;
    // the divider on clk_2x where clk_2x runs (PUMP)
    gpu3d_geom #(.EAW(GX_EAW), .FWT(GX_FWT), .RFA2(GX_RFA2), .LFP(GX_LFP), .C0R(GX_C0R), .HC0R(GX_HC0R), .VPE(GX_VPE), .LTM(GX_LTM), .CWN(GX_CWN), .CWR(GX_CWR), .PWS(GX_PWS), .APA(GX_APA), .M32(GX_M32), .CUL1(GX_CUL1), .CLU1(GX_CLU1), .LVO(GX_LVO), .TXW(GX_TXW), .SRCH1(GX_SRCH1), .MTF(GX_MTF), .NALU(GX_NALU), .DSA(GX_DSA), .GAT_FE((RAM_MOVE & 4) != 0), .USORT(GX_USORT), .LUNIT(GX_LUNIT), .VFIN(GX_VFIN), .FF(GX_FF), .FF_VTX(GX_FFVTX), .FF_TC1(GX_TC1), .FU_SHDIV(GX_FUSD), .FU_ZSH(GX_FUZS), .FU_BG(GX_FUBG), .MS(GX_MS), .SPLIT(GX_SPLIT), .GX_PAR(GX_PAR), .GX_PRE(1'b1), .DIV_P2X(1'b0), .SPILL(GX_SPILL), .SP_LEAN(GX_SPLEAN), .GATH16(GX_GATH16), .SP_AW(GX_SPAW), .ENG_TM10K(GX_ENGM10K), .RF_PUMP(GX_RF_PUMP), .RF_W2(GX_RF_W2), .EPV(GX_EPV), .FBS(GX_FBS), .LPIPE(GX_LPIPE), .LSTATE(GX_LSTATE), .MXF(GX_MXF), .BEGS(GX_BEGS), .VMM(GX_VMM), .CLU(GX_CLU), .DSCNT(GX_DSCNT), .DSCOST(GX_DSCOST), .CULU(GX_CULU), .TGN(GX_TGN), .TG3(GX_TG3), .LFU(GX_LFU), .FDIV(GX_LFU), .MXH(GX_MXH), .MPC(GX_MPC), .BSYE(GX_BSYE), .PFM(GX_PFM), .TSP(TSP), .TSP2(TSP2), .TSP3(TSP3), .BEGF(GX_BEGF)) u_geom (
        .ss_gxpage, .clk, .clk_2x, .rst, .tick, .geom_en, .vblank,
        .io_req(g_req), .io_we(g_we), .io_be(g_be), .io_addr(g_addr), .io_wdata(g_wdata), .io_wpre(g_wpre),
        .io_rdata(g_rdata), .io_ack(g_ack), .io_wait(g_wait), .io_wngo(g_wngo), .io_wents(g_wents),
        .irq_gxfifo, .dma_gx_low, .gx_stall(), .ovf_set,
        .po_valid, .po_ready, .s_draw, .po_type, .po_data, .po_index, .po_wv, .po_wk, .po_wd,
        .so_we, .so_pos, .so_idx, .so_done, .so_count, .sw_busy, .sw_take(ev_swtake),
        .dbg_stall(), .dbg_apply(), .dbg_upc(), .dbg_flush(), .dbg_idle(g_idle), .dbg_gxstat(),
        .dbg_npoly(g_npoly), .dbg_nvert(g_nvert), .dbg_ncp(), .dbg_ncv(), .dbg_eq_bad(), .diag_ev(g_dev), .diag_used(g_dused),
        .sp_wreq(s_wreq), .sp_waddr(s_waddr), .sp_wdata(s_wdata), .sp_wack(s_wack), .sp_wdrained(rg_wdrained), .sp_rreq(s_rreq), .sp_raddr(s_raddr),
        .sp_rack(s_rack), .sp_rvalid(s_rvalid), .sp_rdata(rg_rdata));

    // ------------------------------------------------- polygon store, fetcher
    logic         ps_line_req, ps_valid, ps_ready;
    logic [7:0]   ps_line_y;
    logic [1:0]   ps_type;
    logic [127:0] ps_data, ps_vdata;     // header beats' data, vertex beats' data (nds_g3d_store: own ports)
    // the 3D ring: line y may be streamed once it is at most 2^RB - 2 lines
    // ahead of the line the 2D engine composes
    logic [7:0]   dline;
    always_ff @(posedge clk) begin
        if (rst || line215) dline <= 8'd0;
        else if (l3d_go) dline <= l3d_line;
    end
    wire  [8:0]   y_lim_rg;
    wire  [8:0]   y_lim = RING ? y_lim_rg : 9'(dline) + 9'((1 << RB) - 2);
    logic         frame_go;
    logic         r_busy;
    // RESTART: a frame start that finds the raster busy restarts it (and
    // the store, which drops the old frame); below
    wire          r_abort = RESTART && fg_now && r_busy;
`ifdef ALTERA_RESERVED_QIS
    // (the on-chip store reads po_data, which gpu3d_gxfin's records leave out in synthesis: a wrong combination stops the build)
    generate if (GX_LFU && EXT_STORE == 0) begin : g_lfu_bad nds_gpu3d_GX_LFU_needs_EXT_STORE u_stop (); end endgenerate
`endif
    generate if (EXT_STORE != 0) begin : g_ext
        // full capacity, in PSRAM (nds_g3d_store)
        nds_g3d_store #(.SL(SSL), .CL(SCL), .DROP(SDROP), .FLINK(SFLINK), .ORDX(SORDX), .WQ_AW(SWQAW), .URG(SURG), .VTX_RGB_PACK(GX_FF && GX_VFIN == 2), .VTX_FIN(GX_LFU),
                        .WBLK(!STORE_SD && (SBW & 1) != 0), .LBLK(!STORE_SD && (SBW & 2) != 0)) u_store (.clk, .rst,
            .po_valid, .po_ready, .po_type, .po_data, .po_index, .po_wv, .po_wk, .po_wd,
            .so_we, .so_pos, .so_idx, .so_done, .so_count, .drawing(st_draw), .lists_bld(st_bld),
            .frame_go, .abort(r_abort), .diag_ld(st_diag), .ps_line_req, .ps_line_y, .y_lim, .ps_valid, .ps_ready, .ps_type, .ps_data, .ps_vdata,
            .p_req(sm_req), .p_we(sm_we), .p_addr(sm_addr), .p_wdata(sm_wdata), .p_n8(sm_n8), .p_w4(sm_w4), .p_wnext(sm_wnext),
            .p_ack(sm_ack), .p_rvalid(sm_rvalid), .p_rdata(sm_rdata),
            .p_wdrained(!STORE_SD || rg_wdrained), .p_urg(sm_urg));
`ifdef G3D_EQ
        // equivalence check (simulation only): the on-chip store at full
        // capacity on the same records and line requests; its beats must be
        // the store's beats, in order (end-of-line data aside)
        logic         r_valid;
        logic [1:0]   r_type;
        logic [127:0] r_data;
        nds_g3d_onchip #(.PW(11), .VW(13)) u_ref (.clk, .rst,
            .po_valid(po_valid && po_ready), .po_ready(), .po_type, .po_data, .po_index,
            .so_we, .so_pos, .so_idx, .so_done, .so_count,
            .ps_line_req, .ps_line_y, .y_lim(9'd511), .ps_valid(r_valid), .ps_ready(1'b1), .ps_type(r_type), .ps_data(r_data));
        logic [129:0] rq [0:8191];
        logic [12:0]  rq_rp = '0, rq_wp = '0;
        integer eq_beats = 0, eq_bad = 0;
        always_ff @(posedge clk) if (!rst) begin
            if (r_valid) begin rq[rq_wp] <= {r_type, r_type == 2'd3 ? 128'd0 : r_data}; rq_wp <= rq_wp + 13'd1; end
            if (ps_valid && ps_ready) begin
                logic [129:0] e;
                eq_beats <= eq_beats + 1;
                if (rq_rp == rq_wp) begin
                    eq_bad <= eq_bad + 1;
                    if (eq_bad < 5) $display("G3D_EQ: beat %0d (line %0d) with no reference beat", eq_beats, ps_line_y);
                end else begin
                    e = rq[rq_rp]; rq_rp <= rq_rp + 13'd1;
                    if (e != {ps_type, ps_type == 2'd3 ? 128'd0 : ps_type == 2'd1 ? ps_vdata : ps_data}) begin
                        eq_bad <= eq_bad + 1;
                        if (eq_bad < 5) $display("G3D_EQ: beat %0d differs: type %0d %h, reference type %0d %h",
                                                 eq_beats, ps_type, ps_type == 2'd1 ? ps_vdata : ps_data, e[129:128], e[127:0]);
                    end
                end
            end
        end
        final $display("G3D_EQ: %0d beats, %0d differ, %0d reference beats left", eq_beats, eq_bad, rq_wp - rq_rp);
`endif
    end else begin : g_onchip
        assign st_bld = 1'b0;
        assign st_diag = 4'd0; assign st_draw = 1'b0;
        assign sm_req = 1'b0; assign sm_we = 1'b0; assign sm_addr = '0; assign sm_wdata = '0; assign sm_urg = 1'b0; assign sm_n8 = 1'b0; assign sm_w4 = 1'b0;
        nds_g3d_onchip #(.PW(PW), .VW(VW)) u_store (.clk, .rst,
            .po_valid, .po_ready, .po_type, .po_data, .po_index,
            .so_we, .so_pos, .so_idx, .so_done, .so_count,
            .ps_line_req, .ps_line_y, .y_lim, .ps_valid, .ps_ready, .ps_type, .ps_data);
        assign ps_vdata = ps_data;
    end endgenerate

    // ---------------------------------------------- render state and tables
    logic [15:0] r_dispcnt;
    logic [4:0]  r_alpharef;
    logic [31:0] r_clear_attr1;
    logic [14:0] r_clear_depth;
    logic [15:0] r_clear_off;           // FEAT_REAR
    logic [20:0] r_fog_color;
    logic [14:0] r_fog_offset;
    logic        tbl_we;
    logic [1:0]  tbl_sel;
    logic [4:0]  tbl_addr;
    logic [14:0] tbl_data;
    // copy: words 12-15 (edge), 24-47 (fog, toon); four steps per word
    logic        cp_on, cp_v;
    logic [5:0]  cp_w, cp_wq;
    logic [1:0]  cp_k, cp_kq;
    assign tr_a = cp_w;
    always_ff @(posedge clk) begin
        tbl_we <= 1'b0;
        if (rst) begin
            cp_on <= 1'b0; cp_v <= 1'b0;
            r_dispcnt <= 16'd0; r_alpharef <= 5'd0; r_clear_attr1 <= 32'd0; r_clear_depth <= 15'd0; r_clear_off <= 16'd0;
            r_fog_color <= 21'd0; r_fog_offset <= 15'd0;
        end else begin
            if (vblank && geom_en && rend_en) begin
                r_dispcnt <= disp3dcnt; r_alpharef <= disp3dcnt[2] ? alpharef_val : 5'd0;
                r_clear_attr1 <= clear_attr1; r_clear_depth <= clear_attr2[14:0]; r_clear_off <= FEAT_REAR ? clear_attr2[31:16] : 16'd0;
                r_fog_color <= fog_color[20:0]; r_fog_offset <= fog_offset;
                cp_on <= 1'b1; cp_w <= 6'd12; cp_k <= 2'd0;
            end else if (cp_on) begin
                cp_k <= cp_k + 2'd1;
                if (cp_k == 2'd3) begin
                    cp_w <= cp_w == 6'd15 ? 6'd24 : cp_w + 6'd1;
                    if (cp_w == 6'd47) cp_on <= 1'b0;
                end
            end
            // the RAM answers a cycle later
            cp_v <= cp_on; cp_wq <= cp_w; cp_kq <= cp_k;
            if (cp_v) begin
                if (cp_wq < 6'd24) begin                           // edge: two entries per word
                    tbl_we <= !cp_kq[1]; tbl_sel <= 2'd1; tbl_addr <= {2'd0, cp_wq[1:0], cp_kq[0]};
                    tbl_data <= cp_kq[0] ? tr_q[30:16] : tr_q[14:0];
                end else if (cp_wq < 6'd32) begin                  // fog density: four per word
                    tbl_we <= 1'b1; tbl_sel <= 2'd2; tbl_addr <= {cp_wq[2:0], cp_kq};
                    tbl_data <= {8'd0, tr_q[cp_kq*8 +: 7]};
                end else begin                                     // toon: two per word
                    tbl_we <= !cp_kq[1]; tbl_sel <= 2'd0; tbl_addr <= {cp_wq[3:0], cp_kq[0]};
                    tbl_data <= cp_kq[0] ? tr_q[30:16] : tr_q[14:0];
                end
            end
        end
    end

    // ------------------------------------------------------------ rasterizer
    logic        tex_req, tex_valid, pal_req, pal_valid;
    logic [18:0] tex_addr;
    logic [16:0] pal_addr;
    logic [15:0] tex_data, pal_data;
    logic        px_valid;
    logic [7:0]  px_x, px_y;
    logic [22:0] px_color;
    logic [2:0]  r_phase;
    logic        r_span, r_pixel;
    // ---- diagnostics (docs/diag.md)
    assign diag_g_ev = {st_diag[1], st_diag[0], g_dev[2], so_done, po_valid && !po_ready, g_dev[1], g_dev[0], !g_idle};
    logic [12:0] dg_max;
    logic       dg_rd;                  // a PSRAM read granted, its first beat not yet seen
    always_ff @(posedge clk) begin
        if (so_done) diag_g_val <= {4'd0, g_npoly, 3'd0, g_nvert};
        if (frame_go) begin diag_g_used <= {3'd0, dg_max}; dg_max <= g_dused; end
        else if (g_dused > dg_max) dg_max <= g_dused;
        if (st_diag[2]) dg_rd <= 1'b1;
        else if (st_diag[3]) dg_rd <= 1'b0;
        if (rst) begin diag_g_val <= '0; diag_g_used <= '0; dg_max <= '0; dg_rd <= 1'b0; end
    end
    assign diag_s_start = st_diag[2];
    assign diag_s_stop  = st_diag[3] && dg_rd;
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // +g3ddiag: the diagnostic outputs summed per frame and over the run (checks them against +gxmon/+g3dsmon)
    bit          dd_on;
    initial dd_on = $test$plusargs("g3ddiag");
    longint      dd_n [8], dd_t [8], dd_lat, dd_lc, dd_c0;
    always_ff @(posedge clk) if (dd_on && !rst) begin
        for (int k = 0; k < 8; k++) if (diag_g_ev[k]) begin dd_n[k] <= dd_n[k] + 1; dd_t[k] <= dd_t[k] + 1; end
        if (diag_s_start) dd_c0 <= 0; else dd_c0 <= dd_c0 + 1;
        if (diag_s_stop) begin dd_lat <= dd_lat + dd_c0 + 1; dd_lc <= dd_lc + 1; end
        if (frame_go) begin
            $display("g3ddiag: busy %0d stall-ds %0d stall-eng %0d store-held %0d swaps %0d exec %0d fetch-wait %0d grant-wait %0d | val %08x used %0d | reads %0d lat-sum %0d",
                     dd_n[0], dd_n[1], dd_n[2], dd_n[3], dd_n[4], dd_n[5], dd_n[6], dd_n[7], diag_g_val, diag_g_used, dd_lc, dd_lat);
            for (int k = 0; k < 8; k++) dd_n[k] <= diag_g_ev[k] ? 1 : 0;
        end
    end
    final if (dd_on) $display("g3ddiag total: busy %0d stall-ds %0d stall-eng %0d store-held %0d swaps %0d exec %0d fetch-wait %0d grant-wait %0d",
                              dd_t[0], dd_t[1], dd_t[2], dd_t[3], dd_t[4], dd_t[5], dd_t[6], dd_t[7]);
`endif
    always_ff @(posedge clk) frame_go <= !rst && fg_now && (RESTART || !r_busy);
    assign ev_swdone = so_done;
    assign ev_frgo = frame_go;
    always_ff @(posedge clk) fg_vb <= !rst && !vblank && (fg_vb || frame_go);
    // the caches answer in order: those for requests made before a restart
    // (outstanding when it comes) go nowhere
    logic        tc_v, pc_v;
    logic [5:0]  t_out, t_drop, p_out, p_drop;
    // the counts after this clock: +1, 0 or -1 as one addend ({-1 when only answered, the parity}), one carry chain
    // each where an add and a subtract were
`ifdef G3D_OUTCNT_MUT
    wire  [5:0]  t_outn = t_out + {{5{tc_v}}, tex_req ^ tc_v};                  // (mutant: a request and an answer at once count -2)
`else
    wire  [5:0]  t_outn = t_out + {{5{tc_v && !tex_req}}, tex_req ^ tc_v};
`endif
    wire  [5:0]  p_outn = p_out + {{5{pc_v && !pal_req}}, pal_req ^ pc_v};
    always_ff @(posedge clk) begin
        if (rst) begin t_out <= '0; t_drop <= '0; p_out <= '0; p_drop <= '0; end
        else begin
            t_out <= t_outn;
            p_out <= p_outn;
            if (r_abort) begin t_drop <= t_outn; p_drop <= p_outn; end
            else begin
                if (tc_v && t_drop != '0) t_drop <= t_drop - 6'd1;
                if (pc_v && p_drop != '0) p_drop <= p_drop - 6'd1;
            end
        end
    end
    // TCP: instead, a raster restarted in the middle of a frame stays in reset, and its frame start waits, until the caches
    // have answered the requests of the frame it gave up (nds_g3d_tcp hold)
    logic        r_hold, r_fs;
    wire         r_start = (frame_go || r_fs) && !r_hold;
    always_ff @(posedge clk) r_fs <= !rst && r_hold && (frame_go || r_fs);
    assign tex_valid = tc_v && (TCP || t_drop == '0);
    // G3D_ABL_TLAT1 (simulation ablation): every texel answer reaches the raster a clock later (a tag-then-data
    // cache's extra hit clock)
    logic        tex_valid_r;
    logic [15:0] tex_data_r;
`ifdef G3D_ABL_TLAT1
    logic        tv_q;
    logic [15:0] td_q;
    always_ff @(posedge clk) begin tv_q <= !(rst || r_abort) && tex_valid; td_q <= tex_data; end
    assign tex_valid_r = tv_q && !r_abort; assign tex_data_r = td_q;
`else
    assign tex_valid_r = tex_valid; assign tex_data_r = tex_data;
`endif
    assign pal_valid = pc_v && (TCP || p_drop == '0);
    // G3D_STALL (simulation only): a pseudo-random enable on the store -> raster handshake, so the
    // store sees the raster stall often (its beats must not change)
    logic r_ps_valid, r_ps_ready;
`ifdef G3D_STALL
    logic [15:0] stall_lfsr = 16'hACE1;
    always_ff @(posedge clk) stall_lfsr <= {stall_lfsr[14:0], stall_lfsr[15] ^ stall_lfsr[13] ^ stall_lfsr[12] ^ stall_lfsr[10]};
    wire stall_en = stall_lfsr[0] | stall_lfsr[3];
`else
    wire stall_en = 1'b1;
`endif
    // The store still walks all polygon lists and releases all slots.
    // On repeated rows only the end marker goes to the rasterizer.
    wire skip_polygons, hidden;
    wire [22:0] raw_color;
    guardian_resolution u_resolution (
        .clk, .rst, .frame_go, .resolution, .edge_marking(r_dispcnt[5]),
        .ps_line_y, .skip_polygons, .hidden, .px_valid, .px_x, .px_y, .raw_color, .px_color);
    assign r_ps_valid = ps_valid && stall_en && (!skip_polygons || ps_type == 2'd3);
    assign ps_ready   = r_ps_ready && stall_en;
    // three line-buffer slots; with edge marking only as gpu3d_raster's EDL (the lean final pass; with AA and the
    // lower layer together, LBA)
    localparam bit TR3L = TR3 && !LB2 && (!FEAT_EDGE || (LB1 != 0 && FEAT_LOWER == FEAT_AA));
    // AREA=0: full rate; the half-rate option measured no area gain (#187)
    gpu3d_raster #(.QFE((RAM_MOVE & 8) != 0), .AREA(0), .TXD(EQT > 0 ? 0 : TXD), .PXD(EQT > 0 ? 0 : PXD), .EQT(EQT), .NP5(NP5), .TSP(TSP), .TSR(TSR), .EQP(EQP), .EQW(EQW), .EQWP(EQWP > 0 ? EQWP : EQW), .FPSKIP(FPSKIP), .LLR(LLR), .TRU(TRU), .TRUL(TRUL), .FPCLR(FPCLR), .NXB(NXB), .VREG(VREG), .DSHARE(DSHARE), .LB2(LB2), .EDEPTH(EDEPTH), .LOV(LOV), .EDIV4(EDIV4), .EDGE2(EDGE2), .EP2(EP2), .FDB(FDB), .SPO(SPO), .SPO_SL(SPO_SL), .SPOG(SPOG), .SPOG_N(SPOG_N), .FEAT_AA(FEAT_AA), .FEAT_FOG(FEAT_FOG), .FEAT_ATEST(FEAT_ATEST), .FEAT_TOON(FEAT_TOON),
                   .FEAT_EDGE(FEAT_EDGE), .FEAT_SHADOW(FEAT_SHADOW), .FEAT_REAR(FEAT_REAR), .FEAT_LOWER(FEAT_LOWER), .TR3(TR3L), .LB1(LB1), .VYS_M10K(VYS_M10K),
                   .EDGE_W_PACK(EXT_STORE != 0 && GX_FF && GX_VFIN == 2)) u_raster (
        .clk, .rst(rst || r_abort || r_hold),
        .dispcnt(r_dispcnt), .alpharef(r_alpharef), .clear_attr1(r_clear_attr1), .clear_depth(r_clear_depth), .clear_off(r_clear_off),
        .fog_color(r_fog_color), .fog_offset(r_fog_offset),
        .tbl_we, .tbl_sel, .tbl_addr, .tbl_data,
        .frame_start(r_start), .busy(r_busy), .frame_done(), .px_hold(fp_hold), .fp_line, .fp_act(r_fp_act), .r_go(r_front_go),
        .ll_rd, .ll_slot, .ll_x, .ll_ack, .ll_q,
        .ps_line_req, .ps_line_y, .ps_valid(r_ps_valid), .ps_ready(r_ps_ready), .ps_type, .ps_data, .ps_vdata,
        .tex_req, .tex_addr, .tex_inval(vram_wr), .tex_valid(tex_valid_r), .tex_data(tex_data_r),
        .pal_req, .pal_addr, .pal_valid, .pal_data,
        .px_valid, .px_x, .px_y, .px_color(raw_color),
        .dbg_phase(r_phase), .dbg_span(r_span), .dbg_pixel(r_pixel));

    // ---------------------------------------------- texture/palette caches
    logic        tc_req, pc_req, tc_ack, pc_ack, tc_rv, pc_rv;
    logic [13:0] tc_blk, pc_blk;
    logic [1:0]  tc_word, pc_word;
    localparam int CQL = EQT > 0 ? EQW : TXD == 0 || 2 * (TXD + 3) <= 16 ? 4 : 5;
    localparam int CQLP = EQT > 0 && EQWP > 0 ? EQWP : CQL;    // the palette cache's
    logic        tp_req, tp_pal;        // TCP: a block asked for, a palette one
    logic [14:0] tp_blk;
    generate if (TCP) begin : g_tcp
        // (their queues hold one request fewer than 2^QL)
        nds_g3d_tcp #(.TQL(CQL > 5 ? CQL : 5), .PQL(CQLP > 5 ? CQLP : 5), .PF(TCPF), .P2(TCP2)) u_tcp (.clk, .rst, .flush(vram_wr), .restart(r_abort), .hold(r_hold),
            .t_req(tex_req), .t_addr(tex_addr), .t_valid(tc_v), .t_data(tex_data), .p_req(pal_req), .p_addr(pal_addr), .p_valid(pc_v), .p_data(pal_data),
            .b_req(tp_req), .b_pal(tp_pal), .b_blk(tp_blk), .b_ack(t_ack), .b_rvalid(t_rvalid), .b_rdata(t_rdata));
        assign tc_req = tp_req && !tp_pal; assign tc_blk = tp_blk[14:1]; assign tc_word = {tp_blk[0], 1'b0};
        assign pc_req = tp_req && tp_pal;  assign pc_blk = tp_blk[14:1]; assign pc_word = {tp_blk[0], 1'b0};
`ifndef SYNTHESIS
        initial if (TL != 10 || PL != 8) $error("nds_gpu3d TCP: 24 KiB and 8 KiB only (TL 10, PL 8)");
`endif
    end else if (TC_V2) begin : g_c2
        assign r_hold = 1'b0; assign tp_req = 1'b0; assign tp_pal = 1'b0; assign tp_blk = '0;
        nds_g3d_cache2 #(.QFE((RAM_MOVE & 16) != 0), .AW(19), .LW(TL + (TC_HB ? 1 : 0)), .HB(TC_HB), .QL(CQL), .NF(TC_NF), .PUMP(PUMP), .WAYS(TC_V2W), .TAG_TDP(TC_V2W == 2), .CWF(TC_CWF), .NRU(TC_NRU), .SKEEP(TC_SK)) u_tc (.clk, .clk2(clk_2x), .rst, .flush(vram_wr), .pf_v(1'b0), .pf_a('0),
            .req(tex_req), .addr(tex_addr), .valid(tc_v), .data(tex_data),
            .b_req(tc_req), .b_blk(tc_blk), .b_word(tc_word), .b_ack(tc_ack), .b_rvalid(tc_rv), .b_rdata(t_rdata));
        nds_g3d_cache2 #(.QFE((RAM_MOVE & 16) != 0), .AW(17), .LW(PL + (PC_HB ? 1 : 0)), .HB(PC_HB), .QL(CQLP), .SCAN(TC_PSCAN), .PUMP(PUMP), .SKEEP(TC_SK)) u_pc (.clk, .clk2(clk_2x), .rst, .flush(vram_wr), .pf_v(1'b0), .pf_a('0),
            .req(pal_req), .addr(pal_addr), .valid(pc_v), .data(pal_data),
            .b_req(pc_req), .b_blk(pc_blk), .b_word(pc_word), .b_ack(pc_ack), .b_rvalid(pc_rv), .b_rdata(t_rdata));
    end else begin : g_c1
        assign r_hold = 1'b0; assign tp_req = 1'b0; assign tp_pal = 1'b0; assign tp_blk = '0;
        assign tc_word = 2'd0; assign pc_word = 2'd0;
        nds_g3d_cache #(.AW(19), .LW(TL), .FAST(TC_FAST), .MIF2(TC_MIF2), .WAYS(TC_WAYS), .QL(CQL)) u_tc (.clk, .rst, .flush(vram_wr),
            .req(tex_req), .addr(tex_addr), .valid(tc_v), .data(tex_data),
            .b_req(tc_req), .b_blk(tc_blk), .b_ack(tc_ack), .b_rvalid(tc_rv), .b_rdata(t_rdata));
        nds_g3d_cache #(.AW(17), .LW(PL), .FAST(TC_FAST), .MIF2(TC_MIF2), .QL(CQLP)) u_pc (.clk, .rst, .flush(vram_wr),
            .req(pal_req), .addr(pal_addr), .valid(pc_v), .data(pal_data),
            .b_req(pc_req), .b_blk(pc_blk), .b_ack(pc_ack), .b_rvalid(pc_rv), .b_rdata(t_rdata));
    end endgenerate
    // one block port: a cache's request is held until ack; its four beats
    // come back in acknowledge order. One block in flight, or two with
    // TC_MIF2, TC_NF with TC_V2 (an owner queue routes the beats). TCP keeps to four and tells its blocks apart itself
    localparam int TNF = TCP ? 4 : TC_V2 ? (TC_NF > 2 ? TC_NF : 2) : TC_MIF2 ? 2 : 1;
    logic [3:0] t_n;                   // blocks in flight
    logic [TNF > 1 ? TNF - 1 : 1:0] t_ownq;   // their owners, [0] the oldest (1 = palette)
    logic [1:0] t_beat;
    localparam bit THB = TCP || (TC_V2 && TC_HB), PHB = TCP || (TC_V2 && PC_HB);
    wire  t_pick = TCP ? tp_pal : tc_req ? 1'b0 : 1'b1;
    wire  t_last = t_rvalid && (t_beat == 2'd3 || t_beat == 2'd1 && (t_ownq[0] ? PHB : THB));
`ifdef G3D_TLAT
    // G3D_TLAT (simulation only, +tlat=N): each texture / palette block request waits N clocks before the VRAM port sees
    // it (adds N to every block's latency). Car select's edge is +2 (docs/results/texpath-design-20261121): the gate's
    // texture-heavy scenes also run at +tlat=2 (scenes.py --gate-tlat2), the Pocket's measured workload gap
    int tl_n = 0, tl_c = 0;
    initial void'($value$plusargs("tlat=%d", tl_n));
    initial $display("G3D_TLAT: +%0d clocks a texture block", tl_n);
    always_ff @(posedge clk) if (rst || t_ack || !(tc_req || pc_req)) tl_c <= 0; else if (t_n < 4'(TNF) && tl_c < tl_n) tl_c <= tl_c + 1;
    assign t_req  = (TCP || t_n < 4'(TNF)) && (tc_req || pc_req) && tl_c >= tl_n;
`else
    assign t_req  = (TCP || t_n < 4'(TNF)) && (tc_req || pc_req);
`endif
    assign t_blk  = t_pick ? {SP_TPAL, 1'b0, pc_blk} : {SP_TEX, 1'b0, tc_blk};
    assign t_word = t_pick ? pc_word : tc_word;
    assign t_half = t_pick ? PHB : THB;
    assign tc_ack = t_ack && !t_pick;
    assign pc_ack = t_ack && t_pick;
    assign tc_rv  = t_rvalid && !t_ownq[0];
    assign pc_rv  = t_rvalid && t_ownq[0];
    always_ff @(posedge clk) begin
        if (rst) begin t_n <= 4'd0; t_beat <= 2'd0; end
        else begin
            if (t_last) t_beat <= 2'd0; else if (t_rvalid) t_beat <= t_beat + 2'd1;
            t_n <= t_n + {{3{t_last && !t_ack}}, t_ack ^ t_last};      // (+1, 0 or -1 as one addend)
            // push at the next free slot (t_n, less the one popped), pop the oldest at its last beat
            if (t_last) t_ownq <= t_ownq >> 1;
            if (ow_v) t_ownq[ow_i - 4'(t_last)] <= ow_p;
        end
    end
    // the owner is written a clock after t_ack (#879: fabric cpu -> blk_arb t_ack -> t_ownq -0.221 ns): its
    // slot as taken then (t_n less a pop that clock), less a pop in the clock it is written. A block's
    // first beat comes two or more clocks after its ack (checked below), so t_ownq[0] is in place by then
    logic       ow_v, ow_p;
    logic [3:0] ow_i;
    always_ff @(posedge clk) begin
        ow_v <= !rst && t_ack; ow_p <= t_pick; ow_i <= t_n - 4'(t_last);
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && t_rvalid && t_n == 4'd0) $error("nds_gpu3d: a block beat with no block in flight");
    always_ff @(posedge clk) if (!rst && t_ack && t_n - 4'(t_last) >= 4'(TNF)) $error("nds_gpu3d: %0d blocks in flight", t_n + 1);
    int tx_n = 0, tx_m = 0;            // TCP: the raster's requests on the way, none as its frame starts
    always_ff @(posedge clk) if (TCP) begin
        tx_n <= rst || r_abort || r_hold ? 0 : tx_n + int'(tex_req) - int'(tex_valid);
        tx_m <= rst || r_abort || r_hold ? 0 : tx_m + int'(pal_req) - int'(pal_valid);
        if (!rst && !r_abort && !r_hold && (tx_n + int'(tex_req) < int'(tex_valid) || tx_m + int'(pal_req) < int'(pal_valid))) $error("nds_gpu3d TCP: an answer nobody asked for");
    end
    always_ff @(posedge clk) if (!rst && t_rvalid && ow_v && ow_i == 4'd0)
        $error("nds_gpu3d: a block beat before its owner is written (t_ack one clock earlier)");
`endif

    // ---------------------------------------------------------- 3D line ring
    logic [22:0] ring_q;
    logic [3:0]  st_busy;
    logic [7:0]  fp_line;
    logic        r_fp_act;
    logic [8:0]  r_front_go;
    logic        ll_rd, ll_ack;
    logic [1:0]  ll_slot;
    logic [7:0]  ll_x;
    logic [22:0] ll_q;
    // the final pass holds a line's pixels while its staging slot still has
    // a line not yet in SDRAM: always with the ring (YLIM2 relies on it; and
    // without YLIM2 y_lim does not cover a store streaming while its lists
    // build, nds_g3d_store's !ready: gsdd-title overran staging there,
    // slot 3 line 187 under line 191)
    wire         fp_hold = RING && st_busy[fp_line[1:0]];
`ifndef SYNTHESIS
    int fh_n = 0;
    always_ff @(posedge clk)
        if (rst || !fp_hold) fh_n <= 0;
        else begin
            fh_n <= fh_n + 1;
            if (fh_n == 100000) $error("nds_gpu3d: the final pass held 100K clocks on staging slot %0d (the ring's writes stuck?)", fp_line[1:0]);
        end
`endif
    generate if (RING) begin : g_ring
        nds_g3d_ring #(.RA(RAHD), .FGI(RFGI), .NDQ(NDQ), .FENCE(RFENCE), .YLAG(YLIM2 ? 2 : 0), .LLR(LLR), .COPY_SHARE(1'b1), .RING3(RING3), .RPRI(RPRI), .WYLD(WYLD), .NX2(NX2), .RH_AT(RH_AT), .TR3(TR3L), .LEAD(RLEAD)) u_ringx (.rg_hurry, .clk, .rst, .frame_go, .l3d_go, .l3d_line, .l3d_raddr, .l3d_rdata(ring_q),
            .y_lim(y_lim_rg), .px_valid, .px_x, .px_y, .px_color,
            .rg_wreq(q_wreq), .rg_waddr(q_waddr), .rg_wdata(q_wdata), .rg_wack(q_wack), .rg_rreq(q_rreq), .rg_raddr(q_raddr),
            .rg_rack(q_rack), .rg_rvalid(q_rvalid), .rg_rdata, .rg_wdrained, .rg_wfill, .rg_wpcnt,
            .l3d_have(ring_have), .st_busy,
            .r_go(r_front_go), .fp_line, .fp_act(r_fp_act), .ll_rd, .ll_slot, .ll_x, .ll_ack, .ll_q);
    end else begin : g_oring
        assign rg_hurry = 1'b0;
        gpu3d_ram #(.W(23), .AW(RB + 8)) u_ring (.clk, .we(px_valid), .waddr({px_y[RB-1:0], px_x}), .wdata(px_color),
            .raddr({l3d_line[RB-1:0], l3d_raddr}), .rdata(ring_q));
        assign y_lim_rg = '0; assign ring_have = 1'b1; assign st_busy = '0;
        assign ll_rd = 1'b0; assign ll_slot = '0; assign ll_x = '0;
        assign q_wreq = 1'b0; assign q_waddr = 24'd0; assign q_wdata = 32'd0;
        assign q_rreq = 1'b0; assign q_raddr = 24'd0;
    end endgenerate
    initial if (RAHD && (GX_SPILL || !RING)) $error("nds_gpu3d: RAHD needs RING and no GX_SPILL (g_sparb takes one block at a time)");
    // GX_SPILL: the ring (q_*) and the GX spill (s_*) share the SDRAM ports: a block write (8 words) or a
    // block read (rack, then 8 rvalid) is one client's until done; the ring first (its lines have deadlines)
    generate if (GX_SPILL) begin : g_sparb
        logic       wr, ws, rr, rs, wt, rt; // the write/read port's owner: ring, spill, STORE_SD's store (none: free)
        logic [2:0] wc, rc;
        logic       ta4;                    // the read's record is the block's second half
        logic       tp;                     // the block's read was taken: the store's next read waits for its last word
        wire  tw = STORE_SD && sm_req && sm_we;
        wire  tr = STORE_SD && sm_req && !sm_we;
        wire  w_r = wr || (!ws && !wt && q_wreq);
        wire  w_t = STORE_SD && (wt || (!wr && !ws && !q_wreq && tw));
        wire  w_s = ws || (!wr && !wt && !q_wreq && !tw && s_wreq);
        wire  r_r = rr || (!rs && !rt && q_rreq);
        wire  r_t = STORE_SD && (rt || (!rr && !rs && !q_rreq && tr));
        wire  r_s = rs || (!rr && !rt && !q_rreq && !tr && s_rreq);
        wire  [23:0] t_sda = 24'h0F0000 + 24'({sm_addr[20], sm_addr[16:2]});   // two banks of 128 KiB
        assign rg_wreq  = (w_r && q_wreq) || (w_s && s_wreq) || (w_t && tw);
        assign rg_waddr = w_t ? t_sda : w_s ? s_waddr : q_waddr;
        assign rg_wdata = w_t ? sm_wdata : w_s ? s_wdata : q_wdata;
        assign rg_wlast = w_t && wc == 3'd3;
        assign sm_wack = w_t && rg_wack;
        assign q_wack = w_r && rg_wack;
        assign s_wack = w_s && rg_wack;
        // the read owner is fixed from the clock its request is presented (the SDRAM latches the address
        // then and acks a clock later) through its rack and 8 rvalids
        assign rg_rreq  = (r_r && q_rreq) || (r_s && s_rreq) || (r_t && tr && !tp);
        assign rg_raddr = r_t ? {t_sda[23:3], 3'd0} : r_s ? s_raddr : q_raddr;
        assign sm_rack = r_t && rg_rack && tr && !tp;
        assign sm_rv = rt && rg_rvalid && rc[2] == ta4;
        assign q_rack = r_r && rg_rack;
        assign s_rack = r_s && rg_rack;
        assign q_rvalid = rr && rg_rvalid;
        assign s_rvalid = rs && rg_rvalid;
        always_ff @(posedge clk) begin
            if (rst) begin wr <= 1'b0; ws <= 1'b0; rr <= 1'b0; rs <= 1'b0; wc <= '0; rc <= '0; wt <= 1'b0; rt <= 1'b0; tp <= 1'b0; end
            else begin
                wr <= w_r; ws <= w_s; wt <= w_t;
                if (rg_wack && (w_r || w_s || w_t)) begin
                    wc <= wc + 3'd1;
                    if (wc == 3'd7) begin wr <= 1'b0; ws <= 1'b0; end
                    if (rg_wlast) begin wc <= '0; wt <= 1'b0; end
                end
                if (!rr && !rs && !rt) begin rr <= r_r; rs <= r_s; rt <= r_t; ta4 <= sm_addr[4]; end
                else if (rg_rvalid) begin rc <= rc + 3'd1; if (rc == 3'd7) begin rr <= 1'b0; rs <= 1'b0; rt <= 1'b0; tp <= 1'b0; end end
                if (sm_rack) tp <= 1'b1;
            end
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        logic rq_r, rq_s;                   // the owner whose request the SDRAM saw last clock
        always_ff @(posedge clk) begin
            rq_r <= !rst && rg_rreq && r_r; rq_s <= !rst && rg_rreq && r_s;
            if (!rst && rg_rack && (r_r != rq_r || r_s != rq_s)) $error("nds_gpu3d g_sparb: rack to ring %0d spill %0d, address presented by ring %0d spill %0d", r_r, r_s, rq_r, rq_s);
            if (!rst && STORE_SD && sm_req && (sm_addr[22:21] != 2'b10 || sm_addr[19:17] != 3'd0)) $error("nds_gpu3d STORE_SD: address %h outside the store", sm_addr);
        end
        // synthesis translate_on
`endif
    end else begin : g_nosparb
        assign rg_wreq = q_wreq; assign rg_waddr = q_waddr; assign rg_wdata = q_wdata; assign q_wack = rg_wack;
        assign rg_rreq = q_rreq; assign rg_raddr = q_raddr; assign q_rack = rg_rack; assign q_rvalid = rg_rvalid;
        assign s_wack = 1'b0; assign s_rack = 1'b0; assign s_rvalid = 1'b0;
        assign rg_wlast = 1'b0; assign sm_wack = 1'b0; assign sm_rack = 1'b0; assign sm_rv = 1'b0;
    end endgenerate
    // r6 g6 b6 a5 -> the 2D engine's {a[28:24], b[21:16], g[13:8], r[5:0]}
    // A late line (the 2D engine starts a 3D line the raster hasn't finished,
    // or RING: one the ring can't deliver) shows the rear plane, the clear
    // colour and alpha, for the whole line, never an older line's slot. The DS
    // shows the polygons drawn so far on top of it (ds-rules, run 24); this
    // core's lines reach the ring only at the final pass.
    logic [8:0]  lv_fin;              // lines of the current frame finished (all 256 pixels out)
    // RESTART=0: a frame start skipped (the raster still on the last frame):
    // every line of this display frame shows the rear plane (lv_lo past the
    // last line), including the old frame's lines the raster finishes now;
    // the DS restarts instead and draws none of the old frame
    logic [8:0]  lv_lo;
    logic        lv_skip;
    always_ff @(posedge clk) lv_skip <= !rst && fg_now && !(RESTART || !r_busy);
    logic        lv_on, lv_go, l3d_rear;
    wire         ring_have;
    // LMARK: the frame start was held past line 215; the composed line's cause (2'b00: on time)
    logic        lm_held;
    logic [2:0]  lm_why;              // 1 yellow, 2 red, 3 green, 4 magenta
    always_ff @(posedge clk) begin
        lv_go <= !rst && l3d_go;
        if (rst) begin lv_fin <= 9'd0; lv_lo <= 9'd0; lv_on <= 1'b0; l3d_rear <= 1'b0; end
        else begin
            if (frame_go) begin lv_fin <= 9'd0; lv_lo <= 9'd0; lv_on <= 1'b1; end
            if (lv_skip) lv_lo <= 9'h1FF;
            if (px_valid && px_x == 8'hFF) lv_fin <= {1'b0, px_y} + 9'd1;
            if (lv_go) l3d_rear <= lv_on && ({1'b0, l3d_line} < lv_lo ||
                                             (RING ? !ring_have
                                                   : {1'b0, l3d_line} >= lv_fin && !(px_valid && px_x == 8'hFF && px_y == l3d_line)));
        end
        if (LMARK) begin
            if (rst) begin lm_held <= 1'b0; lm_why <= 3'd0; end
            else begin
                if (fg_now) lm_held <= fg_pend;
                if (lv_go) lm_why <= {1'b0, l3d_line} < lv_lo ? 3'd4 :
                                     {1'b0, l3d_line} >= lv_fin && !(px_valid && px_x == 8'hFF && px_y == l3d_line) ?
                                         (lm_held ? 3'd2 : 3'd1) : 3'd3;
            end
        end else begin lm_held <= 1'b0; lm_why <= 3'd0; end
    end
    function automatic [5:0] cexp5(input [4:0] c);   // as gpu3d_raster's exp5
        cexp5 = (c != 0) ? {c, 1'b1} : 6'd0;
    endfunction
    // LMARK: {a5, b6, g6, r6}
    wire  [22:0] lm_q = lm_why == 3'd4 ? {5'd31, 6'd63, 6'd0, 6'd63} :     // magenta
                        lm_why == 3'd1 ? {5'd31, 6'd0, 6'd63, 6'd63} :     // yellow
                        lm_why == 3'd2 ? {5'd31, 6'd0, 6'd0, 6'd63} :      // red
                                         {5'd31, 6'd0, 6'd63, 6'd0};       // green
    wire  [22:0] rear_q = LMARK ? lm_q : {r_clear_attr1[20:16], cexp5(r_clear_attr1[14:10]), cexp5(r_clear_attr1[9:5]), cexp5(r_clear_attr1[4:0])};
`ifdef G3D_NOREAR
    wire  [22:0] l3d_q = ring_q;           // (simulation mutant: late lines show the stale slot)
`else
    wire  [22:0] l3d_q = l3d_rear ? rear_q : ring_q;
`endif
    assign l3d_rdata = hidden ? 32'd0 : {3'd0, l3d_q[22:18], 2'd0, l3d_q[17:12], 2'd0, l3d_q[11:6], 2'd0, l3d_q[5:0]};

    // ---- raster diagnostics (docs/diag.md)
    // (l3d_line >= lv_fin is u_rdl's lead lv_fin - l3d_line at or below 0: its subtract, not a second compare)
    logic        rd_le0;
    wire         lv_late  = lv_go && lv_on && rd_le0 && !(px_valid && px_x == 8'hFF && px_y == l3d_line);
    wire         lv_under = lv_go && lv_on && RING && !ring_have;
`ifndef ALTERA_RESERVED_QIS
    // Late-line census (simulation only): per frame, composed 3D lines the raster had not finished (render-late,
    // lv_late) and lines it had finished that the ring had not delivered (delivery-late: lv_under, not lv_late)
    integer lc_r = 0, lc_d = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (frame_go) begin
            if (lc_r != 0 || lc_d != 0) $display("g3d LATECOUNT: render-late %0d delivery-late %0d in the last frame", lc_r, lc_d);
            lc_r = 0; lc_d = 0;
        end
        if (lv_late) lc_r = lc_r + 1;
        else if (lv_under) lc_d = lc_d + 1;
    end
`endif
    assign diag_r_ev = {lv_under, tex_req, r_pixel, pc_ack, tc_ack, r_abort, lv_late,
                        r_phase == 3'd6, r_phase == 3'd5, r_phase == 3'd3, r_phase == 3'd2};
    assign diag_t_start  = t_req && t_ack;
    assign diag_t_stop   = t_rvalid && t_beat == 2'd0;
    assign diag_l3d_v    = lv_late;
    assign diag_l3d_line = {1'b0, l3d_line};
    // RDLINES_COUNT (0x320) and DISP3DCNT bit 12 (DS: stress3d fill16/fill32/combo underflow, RDLINES 0;
    // docs/results/stress3d-20261127): rdl is the smallest lead of the last frame (lines the raster had finished ahead
    // of the composed one, 0-46, as GBATEK's 'minimum number of buffered lines during the last frame'), latched at the
    // frame start (46 for a frame without composed 3D lines); udf_set pulses for a late (lv_late) or undelivered
    // (lv_under) line. The core's lead is its own (a whole-frame lead, core-vs-ds J19), not the DS's 48-line buffer's
    logic [5:0] rdl;
    g3d_rdlines u_rdl (.clk, .rst, .frame_go, .lv_go, .lv_on, .lv_fin(10'(lv_fin)), .l3d_line(10'(l3d_line)),
        .lv_late, .lv_under, .rdl, .udf_set, .ld_le0(rd_le0));
    logic [15:0] dr_first, dr_lead;
    wire  [15:0] dr_ld = 16'(lv_fin) - 16'(l3d_line);   // lines finished ahead of the one composed
    always_ff @(posedge clk) begin
        if (rst) begin diag_r_val <= 32'hFFFF_7FFF; dr_first <= 16'hFFFF; dr_lead <= 16'h7FFF; end
        else if (frame_go) begin diag_r_val <= {dr_first, dr_lead}; dr_first <= 16'hFFFF; dr_lead <= 16'h7FFF; end
        else begin
            if (lv_late && dr_first == 16'hFFFF) dr_first <= 16'(l3d_line);
            if (lv_go && lv_on && $signed(dr_ld) < $signed(dr_lead)) dr_lead <= dr_ld;
        end
    end
`ifndef ALTERA_RESERVED_QIS
    // +g3dperf: per rendered frame, the raster's cycles by phase (1 clear,
    // 2 stream/store, 3 edge, 4 span, 5 pixel, 6 final pass, 0 idle), spans
    // and pixels, texture/palette requests, cache misses (block requests)
    // and flushes (VRAM writes / VRAMCNT changes), from frame start to done
    bit pf_on;
    initial pf_on = $test$plusargs("g3dperf");
    longint pf_ph [0:7];
    longint pf_spans, pf_px, pf_treq, pf_preq, pf_tmiss, pf_pmiss, pf_flush, pf_cyc;
    // ... and the diagnostic outputs summed alike (all clocks): they must match
    longint pd_n [0:10];
    always_ff @(posedge clk) if (pf_on && !rst) begin
        if (frame_go) begin
            if (pd_n[0] != pf_ph[2] || pd_n[1] != pf_ph[3] || pd_n[2] != pf_ph[5] || pd_n[3] != pf_ph[6] || pd_n[6] != pf_tmiss ||
                pd_n[7] != pf_pmiss || pd_n[8] != pf_px || pd_n[9] != pf_treq)
                $error("nds_gpu3d: diag_r_ev sums %0d %0d %0d %0d %0d %0d %0d %0d differ from g3dperf", pd_n[0], pd_n[1], pd_n[2], pd_n[3],
                       pd_n[6], pd_n[7], pd_n[8], pd_n[9]);
            $display("g3ddiag raster: stream %0d edge %0d pixel %0d final %0d late %0d restart %0d tmiss %0d pmiss %0d px %0d treq %0d underrun %0d | val %08x",
                     pd_n[0], pd_n[1], pd_n[2], pd_n[3], pd_n[4], pd_n[5], pd_n[6], pd_n[7], pd_n[8], pd_n[9], pd_n[10], diag_r_val);
            for (int i = 0; i <= 10; i++) pd_n[i] = 0;
        end else for (int i = 0; i <= 10; i++) if (diag_r_ev[i]) pd_n[i]++;
        if (frame_go) begin
            $display("g3dperf cyc %0d idle %0d clear %0d stream %0d edge %0d span %0d pixel %0d final %0d spans %0d px %0d treq %0d tmiss %0d preq %0d pmiss %0d flush %0d",
                     pf_cyc, pf_ph[0], pf_ph[1], pf_ph[2], pf_ph[3], pf_ph[4], pf_ph[5], pf_ph[6], pf_spans, pf_px,
                     pf_treq, pf_tmiss, pf_preq, pf_pmiss, pf_flush);
            for (int i = 0; i < 8; i++) pf_ph[i] = 0;
            pf_spans = 0; pf_px = 0; pf_treq = 0; pf_preq = 0; pf_tmiss = 0; pf_pmiss = 0; pf_flush = 0; pf_cyc = 0;
        end else if (r_busy) begin
            pf_cyc++; pf_ph[r_phase]++;
            if (r_span) pf_spans++;
            if (r_pixel) pf_px++;
            if (tex_req) pf_treq++;
            if (pal_req) pf_preq++;
            if (tc_ack) pf_tmiss++;
            if (pc_ack) pf_pmiss++;
            if (vram_wr) pf_flush++;
        end
    end
    // +g3dsmon: the polygon store's wait on the PSRAM a frame (the hardware recorder's ps_wait_3d, docs/diag.md 51)
    bit     pw_on;
    longint pw_n, pw_r;
    initial begin pw_on = $test$plusargs("g3dsmon"); pw_n = 0; pw_r = 0; end
    always_ff @(posedge clk) if (pw_on && !rst) begin
        if (frame_go) begin $display("g3dsmon ps_wait_3d %0d requests %0d", pw_n, pw_r); pw_n = 0; pw_r = 0; end
        else begin if (p_req && !p_ack) pw_n++; if (p_req && p_ack) pw_r++; end
    end
    // +g3dperf: where the pixel phase's clocks go (each clock one cause, in this order: the texel queue empty, the palette
    // queue empty, a format's second reads, line-buffer hazards, a pixel starts, none: span starts, drains), and the
    // worst line's margin: from a line finished (its last pixel; in the ring's read buffer) to the clock it is composed;
    // a late line's lateness is the clock it finishes less the clock it was due
    longint sp_n [0:5], mg_now, mg_fin [0:255], mg_due [0:255], mg_r, mg_l, mg_d;
    int     mg_ry, mg_ly, mg_dy;
    initial begin mg_now = 0; mg_r = 64'h7FFFFFFF; mg_d = 64'h7FFFFFFF; mg_l = 0; mg_ry = 0; mg_ly = 0; mg_dy = 0;
        for (int i = 0; i < 6; i++) sp_n[i] = 0; for (int i = 0; i < 256; i++) begin mg_fin[i] = 0; mg_due[i] = 0; end end
    always_ff @(posedge clk) begin
        mg_now++;
        if (pf_on && !rst) begin
            if (frame_go) begin
                $display("g3dsplit pixel-phase clocks: texel-wait %0d palette-wait %0d second-read %0d hazard %0d pixel %0d no-pixel %0d",
                         sp_n[0], sp_n[1], sp_n[2], sp_n[3], sp_n[4], sp_n[5]);
                $display("g3dmargin clk: render worst %0d (line %0d), latest late line %0d after its deadline (line %0d)",
                         mg_r == 64'h7FFFFFFF ? -1 : mg_r, mg_ry, mg_l, mg_ly);
                for (int i = 0; i < 6; i++) sp_n[i] = 0;
                for (int i = 0; i < 256; i++) begin mg_fin[i] = 0; mg_due[i] = 0; end
                mg_r = 64'h7FFFFFFF; mg_l = 0;
            end else if (r_busy && r_phase == 3'd5)
                sp_n[u_raster.wait17 ? 0 : u_raster.wait19 ? 1 : u_raster.hold15 || u_raster.take17 || u_raster.hold17 || u_raster.take19 ? 2 :
                     u_raster.hz20 || u_raster.ll20 || u_raster.lb20 ? 3 : r_pixel ? 4 : 5]++;
            if (px_valid && px_x == 8'hFF) begin
                mg_fin[px_y] = mg_now;
                if (mg_due[px_y] != 0 && mg_now - mg_due[px_y] > mg_l) begin mg_l = mg_now - mg_due[px_y]; mg_ly = int'(px_y); end
            end
            if (lv_go && lv_on) begin
                if (lv_late) begin if (mg_due[l3d_line] == 0) mg_due[l3d_line] = mg_now; end
                else if (mg_fin[l3d_line] != 0 && mg_now - mg_fin[l3d_line] < mg_r) begin mg_r = mg_now - mg_fin[l3d_line]; mg_ry = int'(l3d_line); end
            end
        end
    end
    generate if (RING) begin : g_mgd
        longint rb_t [0:3];
        // (a delivery-late line: is the needed line in SDRAM by the ring's account (wsafe), read, or waiting for its block)
        int     md_n = 0, md_st = 0;           // printed; clocks wsafe has been behind wdone
        always_ff @(posedge clk) if (pf_on && !rst) begin
            md_st <= g_ring.u_ringx.wsafe == g_ring.u_ringx.wdone ? 0 : md_st + 1;
            if (frame_go) md_n = 0;
            else if (lv_under && !lv_late && md_n < 40) begin md_n = md_n + 1;
                $display("g3dlate line %0d: wdone %0d wsafe %0d (behind for %0d clk) est %0d rd_on %0d rd_y %0d rblk %0d st_full %b hurry %0d", l3d_line, g_ring.u_ringx.wdone,
                         g_ring.u_ringx.wsafe, md_st, g_ring.u_ringx.est, g_ring.u_ringx.rd_on, g_ring.u_ringx.rd_y, g_ring.u_ringx.rblk, g_ring.u_ringx.st_full, g_ring.u_ringx.rg_hurry); end
        end
        always_ff @(posedge clk) if (pf_on && !rst) begin
            for (int s = 0; s < $size(g_ring.u_ringx.rb_v); s++) if (!g_ring.u_ringx.rb_v[s]) rb_t[s] = mg_now;
            if (frame_go) begin
                $display("g3dmargin clk: delivery worst %0d (line %0d)", mg_d == 64'h7FFFFFFF ? -1 : mg_d, mg_dy);
                mg_d = 64'h7FFFFFFF;
            end
            if (lv_go && lv_on && ring_have)
                for (int s = 0; s < $size(g_ring.u_ringx.rb_v); s++)
                    if (g_ring.u_ringx.rb_v[s] && g_ring.u_ringx.rb_y[s] == l3d_line && mg_now - rb_t[s] < mg_d) begin
                        mg_d = mg_now - rb_t[s]; mg_dy = int'(l3d_line);
                    end
        end
    end endgenerate
    // +texans=FILE: each texel answer in order, "address data" (the texture cache's requests queued, popped at its
    // answers), and "F" at each frame start: two runs that differ only in the cache's timing must match (sim only)
    int    ta_fd;
    string ta_fn;
    logic [18:0] ta_q [$];
    initial ta_fd = $value$plusargs("texans=%s", ta_fn) ? $fopen(ta_fn, "w") : 0;
    always_ff @(posedge clk) if (ta_fd != 0) begin
        if (rst || r_abort) ta_q.delete();
        else begin
            if (frame_go) $fwrite(ta_fd, "F\n");
            if (tc_v && ta_q.size() != 0) begin $fwrite(ta_fd, "%05x %04x\n", ta_q[0], tex_data); void'(ta_q.pop_front()); end
            if (tex_req) ta_q.push_back(tex_addr);
        end
    end
    // +textrace=FILE (simulation only): each texel request's byte address ("T addr clk"), palette request's ("P addr clk"),
    // frame start ("F clk") and VRAM write run ("W": the caches' flush), for an offline model
    int    tt_fd;
    string tt_fn;
    bit    tt_w;
    longint tt_c = 0;
    initial tt_fd = $value$plusargs("textrace=%s", tt_fn) ? $fopen(tt_fn, "w") : 0;
    always_ff @(posedge clk) if (tt_fd != 0 && !rst) begin
        tt_c <= tt_c + 1;
        if (frame_go) $fwrite(tt_fd, "F %0d\n", tt_c);
        if (vram_wr && !tt_w) $fwrite(tt_fd, "W\n");
        tt_w <= vram_wr;
        if (tex_req) $fwrite(tt_fd, "T %05x %0d\n", tex_addr, tt_c);
        if (pal_req) $fwrite(tt_fd, "P %05x %0d\n", pal_addr, tt_c);
    end
    // ... and the texture/palette block port's latency: request to accept
    // (wait) and accept to first beat (lat), mean / max and log2 bins of lat
    longint pl_n, pl_w, pl_l, pl_wmax, pl_lmax, pl_rq, pl_bin [0:9];
    longint pl_at [0:7];    // accept times of the blocks in flight
    int     pl_q, pl_b;
    longint pl_d, pl_clk;
    longint tw_at [0:63], tw_n, tw_sum, tw_max;  // texel requests: tex_req to tex_valid (in order)
    int     tw_h, tw_t;
    always_ff @(posedge clk) if (pf_on && !rst) begin
        pl_clk++;
        if (frame_go) begin
            if (pl_n != 0)
                $display("g3dlat blocks %0d wait %0.1f (max %0d) lat %0.1f (max %0d) bins <16 %0d <32 %0d <64 %0d <128 %0d <256 %0d <512 %0d >=512 %0d texel wait %0.2f (max %0d) over %0d",
                         pl_n, real'(pl_w) / pl_n, pl_wmax, real'(pl_l) / pl_n, pl_lmax,
                         pl_bin[0] + pl_bin[1] + pl_bin[2] + pl_bin[3], pl_bin[4], pl_bin[5], pl_bin[6], pl_bin[7], pl_bin[8], pl_bin[9],
                         tw_n ? real'(tw_sum) / tw_n : 0.0, tw_max, tw_n);
            pl_n = 0; pl_w = 0; pl_l = 0; pl_wmax = 0; pl_lmax = 0;
            for (int i = 0; i < 10; i++) pl_bin[i] = 0;
            tw_n = 0; tw_sum = 0; tw_max = 0;
        end
        if (r_abort) tw_t = tw_h;
        else begin
            if (tex_valid) begin pl_d = pl_clk - tw_at[tw_t[5:0]]; tw_t++; tw_n++; tw_sum += pl_d; if (pl_d > tw_max) tw_max = pl_d; end
            if (tex_req) begin tw_at[tw_h[5:0]] = pl_clk; tw_h++; end
        end
        if (t_req && !t_ack) pl_rq++;
        if (t_ack) begin
            pl_w += pl_rq; if (pl_rq > pl_wmax) pl_wmax = pl_rq; pl_rq = 0;
            pl_at[pl_q & 7] = pl_clk; pl_q++;
        end
        if (t_rvalid && t_beat == 2'd0 && pl_q != 0) begin
            pl_d = pl_clk - pl_at[0];
            for (int i = 0; i < 7; i++) pl_at[i] = pl_at[i + 1]; pl_q--;
            pl_b = 0;
            while (pl_b < 9 && (64'd1 << (pl_b + 1)) <= pl_d) pl_b++;
            pl_n++; pl_l += pl_d; if (pl_d > pl_lmax) pl_lmax = pl_d; pl_bin[pl_b]++;
        end
    end
    // Simulation check: a 3D line the 2D engine starts composing before the
    // raster has finished it (the ring slot still holds an older line), and a
    // frame start skipped because the raster is still busy. Late lines are
    // counted per frame and reported at the next frame start; the first few
    // are listed (docs/budget-3d.md, "Cycle budget").
    logic [8:0] lt_fin;               // lines of the current frame finished (all 256 pixels out)
    logic       lt_on;                // a frame has started: its lines are checked
    integer     lt_n = 0, lt_tot = 0, lt_first = -1, ld_n = 0;
    logic       lt_go;                // l3d_go a cycle late: nds_disp registers l3d_line with it
    always_ff @(posedge clk) begin
        lt_go <= !rst && l3d_go;
        if (rst) begin lt_fin <= 9'd0; lt_on <= 1'b0; end
        else begin
            if (frame_go) begin
                if (lt_n != 0) $display("g3d LATE: %0d 3D lines late in the last frame (first: line %0d), %0d so far", lt_n, lt_first, lt_tot);
                if (ld_n != lt_n)
                    $error("nds_gpu3d: %0d late events on diag_r_ev[4], the monitor %0d", ld_n, lt_n);
                ld_n = 0;
                lt_n = 0; lt_first = -1;
                lt_fin <= 9'd0; lt_on <= 1'b1;
            end
            if (line215 && rend_en && geom_en && r_busy)
                $display("g3d LATE: frame %s, the raster is still on line %0d of the last frame", RESTART ? "restarted" : "start skipped", lt_fin);
            if (px_valid && px_x == 8'hFF) lt_fin <= {1'b0, px_y} + 9'd1;
            if (diag_r_ev[4]) ld_n++;
            if (lt_go && lt_on && {1'b0, l3d_line} >= lt_fin && !(px_valid && px_x == 8'hFF && px_y == l3d_line)) begin
                if (lt_n == 0) begin
                    lt_first = l3d_line;
                    if (lt_tot < 3) $display("g3d LATE: line %0d composed with %0d lines finished, raster lines_done %0d, final pass done %0d",
                                             l3d_line, lt_fin, u_raster.lines_done, u_raster.fp_done);
                end
                lt_n = lt_n + 1; lt_tot = lt_tot + 1;
            end
        end
    end
`endif
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    // +swhmon: per frame, when the swap's sort output ended and the frame started (clocks after the VBlank)
    bit swh_on;
    initial swh_on = $test$plusargs("swhmon");
    always_ff @(posedge clk) if (swh_on && !rst) begin
        if (so_done) $display("swhmon: sort output ended at %0d", sw_vb);
        if (frame_go) $display("swhmon: frame start at %0d%s", sw_vb, sw_busy ? " (swap still owed)" : "");
    end
    always_ff @(posedge clk) begin
        if (!rst && (so_we || so_done) && st_draw && fg_vb)
            $error("nds_gpu3d: a swap's sort output while the frame started after the VBlank is drawn (the SWIN window failed)");
    end
    // SWHOLD: a frame never starts while the store builds the swap's lists (its first lines would be fetched empty),
    // unless the hold ran out (sw_hok)
    always_ff @(posedge clk)
        if (SWHOLD && !rst && frame_go && st_bld && sw_hok)
            $error("nds_gpu3d: a frame start while the store builds its lists (SWHOLD)");
    // synthesis translate_on
`endif
endmodule

// The polygon store on chip, 2^PW polygons and 2^VW vertices per bank,
// with a fetcher that scans the whole render order for every line: the
// first integration (91bf297), kept as nds_g3d_store's reference (G3D_EQ,
// at PW=11, VW=13 the DS's full capacity).
module nds_g3d_onchip #(
    parameter int PW = 10,
    parameter int VW = 11
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         po_valid,
    output logic         po_ready,
    input  logic         po_type,
    input  logic [127:0] po_data,
    input  logic [10:0]  po_index,
    input  logic         so_we,
    input  logic [10:0]  so_pos,
    input  logic [10:0]  so_idx,
    input  logic         so_done,
    input  logic [11:0]  so_count,
    input  logic         ps_line_req,
    input  logic [7:0]   ps_line_y,
    input  logic [8:0]   y_lim,
    output logic         ps_valid,
    input  logic         ps_ready,
    output logic [1:0]   ps_type,
    output logic [127:0] ps_data
);
    localparam int CAP = 1 << PW;
    localparam logic [PW:0] CAPN = CAP;
    assign po_ready = 1'b1;
// ------------------------------------------------------- polygon store
    // header: {vertex start, header bits 106:0}; Y table: {skip, ytop, ybot}
    localparam int HW = 107 + VW;
    logic          wb, rb;                 // bank geom writes / the raster reads
    logic [PW:0]   rcount;                 // polygons in the render bank (order entries)
    logic [VW:0]   vptr;                   // next free vertex (VW+1: full flag)
    logic [PW-1:0] cur;                    // polygon receiving vertices
    logic          cur_ok;
    wire           h_in  = po_valid && !po_type && po_index < 11'(CAP) && vptr + 13'(po_data[80:77]) <= 13'(1 << VW);
    wire           v_in  = po_valid && po_type && cur_ok;
    logic          h_we, v_we, y_we, o_we;
    logic [PW:0]   h_wa, y_wa, h_ra, y_ra, o_wa, o_ra;
    logic [HW-1:0] h_q;
    logic [VW:0]   v_wa, v_ra;
    logic [115:0]  v_q;
    logic [16:0]   y_wd, y_q;
    logic [PW-1:0] o_q;
    logic          o_skip;
    assign h_we = h_in;
    assign h_wa = {wb, po_index[PW-1:0]};
    assign v_we = v_in;
    assign v_wa = {wb, vptr[VW-1:0]};
    assign y_we = po_valid && !po_type && po_index < 11'(CAP);
    assign y_wa = {wb, po_index[PW-1:0]};
    assign y_wd = {po_data[107] || !h_in, po_data[96:89], po_data[104:97]};
    assign o_we = so_we && so_pos < 11'(CAP);
    assign o_wa = {wb, so_pos[PW-1:0]};
    gpu3d_ram #(.W(HW),  .AW(PW + 1)) u_hdr (.clk, .we(h_we), .waddr(h_wa), .wdata({vptr[VW-1:0], po_data[106:0]}), .raddr(h_ra), .rdata(h_q));
    gpu3d_ram #(.W(116), .AW(VW + 1)) u_vtx (.clk, .we(v_we), .waddr(v_wa), .wdata(po_data[115:0]), .raddr(v_ra), .rdata(v_q));
    gpu3d_ram #(.W(17),  .AW(PW + 1)) u_ytab (.clk, .we(y_we), .waddr(y_wa), .wdata(y_wd), .raddr(y_ra), .rdata(y_q));
    // order entries whose polygon was not stored point past the capacity
    gpu3d_ram #(.W(PW + 1), .AW(PW + 1)) u_ord (.clk, .we(o_we), .waddr(o_wa),
        .wdata({so_idx >= 11'(CAP), so_idx[PW-1:0]}), .raddr(o_ra), .rdata({o_skip, o_q}));
    always_ff @(posedge clk) begin
        if (rst) begin
            wb <= 1'b0; rb <= 1'b1; rcount <= '0; vptr <= '0; cur_ok <= 1'b0;
        end else begin
            if (po_valid && !po_type) begin
                cur <= po_index[PW-1:0]; cur_ok <= h_in;
                // vertices of a polygon that does not fit are not kept
            end
            if (v_in) vptr <= vptr + 1'b1;
            if (so_done) begin
                wb <= !wb; rb <= wb; vptr <= '0; cur_ok <= 1'b0;
                rcount <= so_count > 12'(CAP) ? CAPN : so_count[PW:0];
            end
        end
    end

`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation: what each swap hands the raster (+g3d_stats)
    integer st_drop = 0;
    logic   st_on = 1'b0;
    initial st_on = $test$plusargs("g3d_stats");
    always_ff @(posedge clk) begin
        if (po_valid && !po_type && !h_in) st_drop <= st_drop + 1;
        if (so_done) begin
            if (st_on) $display("g3d swap: %0d polygons, %0d vertices stored, %0d polygons dropped", so_count, vptr, st_drop);
            st_drop <= 0;
        end
    end
    // simulation: each polygon's header Y range and top/bottom vertices
    // against its vertex records, by melonDS's rule (GPU3D::SubmitPolygon:
    // top = first vertex of the smallest y, bottom = largest y, then
    // largest x); the raster's edge walk relies on them
    logic [106:0] ck_h;
    logic [3:0]   ck_n, ck_i, ck_vt, ck_vb;
    logic [7:0]   ck_yt, ck_yb;
    logic [8:0]   ck_xb;
    logic         ck_on;
    integer       ck_bad = 0;
    always_ff @(posedge clk) begin
        if (rst) ck_on <= 1'b0;
        else if (po_valid && !po_type) begin
            ck_h <= po_data[106:0]; ck_n <= po_data[80:77]; ck_i <= 4'd0; ck_on <= !po_data[107];
            ck_yt <= 8'hFF; ck_yb <= 8'h00; ck_xb <= 9'd0; ck_vt <= 4'd0; ck_vb <= 4'd0;
        end else if (po_valid && po_type && ck_on) begin
            logic [7:0] yy; logic [8:0] xx;
            logic [7:0] yt, yb; logic [8:0] xb; logic [3:0] vt, vb;
            xx = po_data[8:0]; yy = po_data[16:9];
            yt = ck_yt; yb = ck_yb; xb = ck_xb; vt = ck_vt; vb = ck_vb;
            if (ck_i == 0 || yy < yt) begin yt = yy; vt = ck_i; end
            if (ck_i == 0 || yy > yb || (yy == yb && xx > xb)) begin yb = yy; xb = xx; vb = ck_i; end
            ck_yt <= yt; ck_yb <= yb; ck_xb <= xb; ck_vt <= vt; ck_vb <= vb;
            ck_i <= ck_i + 4'd1;
            if (ck_i + 4'd1 == ck_n) begin
                ck_on <= 1'b0;
                if ((yt != ck_h[96:89] || yb != ck_h[104:97] || vt != ck_h[84:81] || vb != ck_h[88:85]) && ck_bad < 20) begin
                    ck_bad <= ck_bad + 1;
                    $display("g3d check: polygon header ytop %0d ybot %0d vtop %0d vbot %0d nv %0d, vertices give ytop %0d ybot %0d vtop %0d vbot %0d",
                             ck_h[96:89], ck_h[104:97], ck_h[84:81], ck_h[88:85], ck_n, yt, yb, vt, vb);
                end
            end
        end
    end
`endif

    // -------------------------------------------------------------- fetcher
    logic         l_pend, l_act;           // a line requested / being streamed
    logic [7:0]   l_y;
    logic [PW:0]  pos;
    logic         s1, s2;                  // scan pipeline: order read, Y-table read
    logic [PW-1:0] s2_idx;
    logic          s2_skip;
    // covering polygons, in order
    logic [PW-1:0] cf [0:15];
    logic [3:0]    cf_rp, cf_wp;
    logic [4:0]    cf_n;
    wire           cf_push, cf_pop;
    wire           y_ok  = 9'(l_y) <= y_lim;
    wire           s_go  = l_act && y_ok && pos != rcount && 5'(cf_n) + 5'(s1) + 5'(s2) < 5'd15;
    wire  [7:0]    yt = y_q[15:8], yb = y_q[7:0];
    assign cf_push = s2 && !s2_skip && !y_q[16] && l_y >= yt && (l_y < yb || (l_y == yt && yb == yt));
    assign o_ra = {rb, pos[PW-1:0]};
    assign y_ra = {rb, o_q};

    typedef enum logic [2:0] { B_IDLE, B_H1, B_H2, B_V0, B_V1, B_V2 } bst_t;
    bst_t        bst;
    logic [HW-1:0] hq;
    logic [115:0]  vq;
    logic [3:0]    vcnt;
    logic [VW-1:0] vp;
    wire           out_free = !ps_valid || ps_ready;
    wire           scan_done = pos == rcount && !s1 && !s2;
    assign cf_pop = bst == B_IDLE && cf_n != 5'd0;
    assign h_ra = {rb, cf[cf_rp]};
    assign v_ra = {rb, vp};

    always_ff @(posedge clk) begin
        if (ps_valid && ps_ready) ps_valid <= 1'b0;
        if (rst) begin
            l_pend <= 1'b0; l_act <= 1'b0; s1 <= 1'b0; s2 <= 1'b0; ps_valid <= 1'b0;
            cf_rp <= 4'd0; cf_wp <= 4'd0; cf_n <= 5'd0; bst <= B_IDLE;
        end else begin
            if (ps_line_req) begin l_y <= ps_line_y; l_act <= 1'b1; pos <= '0; end
            // scan
            s1 <= s_go;
            if (s_go) pos <= pos + 1'b1;
            s2 <= s1; s2_skip <= o_skip; s2_idx <= o_q;
            if (cf_push) begin cf[cf_wp] <= s2_idx; cf_wp <= cf_wp + 4'd1; end
            if (cf_pop) cf_rp <= cf_rp + 4'd1;
            cf_n <= cf_n + (cf_push ? 5'd1 : 5'd0) - (cf_pop ? 5'd1 : 5'd0);
            // stream
            case (bst)
                B_IDLE: if (cf_pop) bst <= B_H1;
                        else if (l_act && scan_done && cf_n == 5'd0 && out_free && !ps_line_req) begin
                            ps_valid <= 1'b1; ps_type <= 2'd3; l_act <= 1'b0;
                        end
                B_H1: begin hq <= h_q; bst <= B_H2; end
                B_H2: if (out_free) begin
                    ps_valid <= 1'b1; ps_type <= 2'd0; ps_data <= {21'd0, hq[106:0]};
                    vcnt <= hq[80:77]; vp <= hq[HW-1:107];
                    bst <= hq[80:77] != 4'd0 ? B_V0 : B_IDLE;
                end
                B_V0: bst <= B_V1;
                B_V1: begin vq <= v_q; vp <= vp + 1'b1; vcnt <= vcnt - 4'd1; bst <= B_V2; end
                default: if (out_free) begin
                    ps_valid <= 1'b1; ps_type <= 2'd1; ps_data <= {12'd0, vq};
                    bst <= vcnt != 4'd0 ? B_V0 : B_IDLE;
                end
            endcase
        end
    end
    // (pipeline: s_go reads order[pos]; in s1 its index o_q reads the Y
    // table and is kept as s2_idx; in s2 the Y range y_q decides)

endmodule

// 16-bit reads through a cache of 2^LW sets of WAYS 32-byte blocks
// (WAYS 1: direct mapped; 2: two ways, the one used least recently refilled).
// Requests (one-cycle pulses) queue up and are answered in order, any
// latency. A miss reads the block through the block port. The tags and
// valid state are in nds_lcache (M3): a flush (any VRAM write) moves its
// generation on; while it waits for its scrubber (busy), no lookup starts.
module nds_g3d_cache #(
    parameter int AW = 19,
    parameter int LW = 6,
    // FAST: a hit with another request queued reads the next one's tag and
    // data in the same cycle (one lookup per clock instead of two)
    parameter bit FAST = 0,
    // MIF2: while the head's block fills, the next request's block is looked
    // up and, if it misses into another line, requested too (two blocks in
    // flight; the port returns them in order). Answers stay in order.
    parameter bit MIF2 = 0,
    parameter int WAYS = 1,
    parameter int QL = 4                // log2 request queue entries
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          flush,
    input  logic          req,
    input  logic [AW-1:0] addr,
    output logic          valid,
    output logic [15:0]   data,
    output logic          b_req,
    output logic [13:0]   b_blk,
    input  logic          b_ack,
    input  logic          b_rvalid,
    input  logic [63:0]   b_rdata
);
    localparam int TW = AW - 5 - LW;
    localparam int QN = QL + 1;         // request count bits
    logic [AW-1:1] q [0:(1<<QL)-1];
    logic [QL-1:0] rp, wp;
    logic [QL:0]   n;
    logic          vld_q, tc_busy;
    logic [TW-1:0] tag_q;
    logic [63:0]   d_q;
    // WAYS 2: way 1's tag and data beside way 0's (vld_q/tag_q/d_q), the way
    // a fill goes to (fway: the head's, pway: the prefetch's) and per set the
    // way used last (mru)
    logic          vld1_q, busy1;
    logic [TW-1:0] tag1_q;
    logic [63:0]   d1_q;
    logic          fway, pway;
    logic [(1<<LW)-1:0] mru;
    logic          d_we, t_we;
    logic [LW+1:0] d_wa;
    logic [1:0]    beat;
    logic          stale;          // VRAM written while this block was read
    typedef enum logic [2:0] { C_IDLE, C_LOOK, C_REQ, C_FILL, C_PFW } cst_t;
    cst_t st;
    wire  [AW-1:1] h = q[rp];
    wire  [AW-1:1] h1 = q[QL'(rp + 1'b1)];
    wire  [LW-1:0] line = h[LW+4:5];
    wire hit0 = vld_q && tag_q == h[AW-1:LW+5];
    wire hit1 = WAYS > 1 && vld1_q && tag1_q == h[AW-1:LW+5];
    wire hit = hit0 || hit1;
    // the way a miss refills: an invalid one, else the one not used last
    wire vict = WAYS > 1 && (vld_q ? (!vld1_q || !mru[h[LW+4:5]]) : 1'b0);
    // FAST: the next lookup starts in the cycle the head hits
    wire           nxt = FAST && st == C_LOOK && hit && n >= QN'(2) && !tc_busy;
    wire  [AW-1:1] ha = nxt ? h1 : h;            // what the RAMs and tags read
    // MIF2: the next request's block, looked up during the head's fill
    typedef enum logic [2:0] { P_NONE, P_CHK, P_REQ, P_WAIT, P_SKIP } pst_t;
    pst_t          pst;
    logic [AW-1:1] pa;             // its address
    logic [1:0]    pbeat;
    logic          pstale;
    wire  [LW-1:0] pline = pa[LW+4:5];
    wire           p_look = MIF2 && st == C_FILL && pst == P_NONE && n >= QN'(2) && !tc_busy;
    wire           p_beat = MIF2 && b_rvalid && st != C_FILL;   // the head's beats come first
    wire           p_end  = p_beat && pbeat == 2'd3;
    wire           w_way = p_beat ? pway : fway;    // the way the fill (data, tag) goes to
    wire           l_en  = (st == C_IDLE && n != '0 && !tc_busy) || nxt || p_look;
    wire  [LW-1:0] l_idx = p_look ? h1[LW+4:5] : ha[LW+4:5];
    logic          busy0;
    gpu3d_ram #(.W(64), .AW(LW + 2)) u_d (.clk, .we(d_we && !w_way), .waddr(d_wa), .wdata(b_rdata),
        .raddr({ha[LW+4:5], ha[4:3]}), .rdata(d_q));
    nds_lcache #(.LB(LW), .TW(TW), .G(3)) u_t (.clk, .clk2(1'b0), .rst,
        .l_en, .l_idx, .l_v(), .l_vn(vld_q), .l_tag(tag_q),
        .c_idx('0), .c_v(), .c_tag(),
        .f_busy(1'b0), .f_idx(p_end ? pline : line), .f_end((t_we || p_end) && !w_way), .f_ok(p_end ? !pstale : !stale),
        .f_tag(p_end ? pa[AW-1:LW+5] : h[AW-1:LW+5]),
        .inv(1'b0), .inv_idx('0), .inv_all(flush), .busy(busy0));
    generate if (WAYS > 1) begin : g_w1
        gpu3d_ram #(.W(64), .AW(LW + 2)) u_d1 (.clk, .we(d_we && w_way), .waddr(d_wa), .wdata(b_rdata),
            .raddr({ha[LW+4:5], ha[4:3]}), .rdata(d1_q));
        nds_lcache #(.LB(LW), .TW(TW), .G(3)) u_t1 (.clk, .rst,
            .l_en, .l_idx, .l_v(), .l_vn(vld1_q), .l_tag(tag1_q),
            .c_idx('0), .c_v(), .c_tag(),
            .f_busy(1'b0), .f_idx(p_end ? pline : line), .f_end((t_we || p_end) && w_way), .f_ok(p_end ? !pstale : !stale),
            .f_tag(p_end ? pa[AW-1:LW+5] : h[AW-1:LW+5]),
            .inv(1'b0), .inv_idx('0), .inv_all(flush), .busy(busy1));
    end else begin : g_w0
        assign d1_q = '0; assign vld1_q = 1'b0; assign tag1_q = '0; assign busy1 = 1'b0;
    end endgenerate
    assign tc_busy = busy0 || busy1;
    wire  [63:0]   d_sel = hit1 ? d1_q : d_q;
    assign d_we  = (st == C_FILL && b_rvalid) || p_beat;
    assign d_wa  = p_beat ? {pline, pbeat} : {line, beat};
    assign t_we  = st == C_FILL && b_rvalid && beat == 2'd3;
    assign b_req = st == C_REQ || (pst == P_REQ && st != C_REQ);
    assign b_blk = st == C_REQ ? 14'(h[AW-1:5]) : 14'(pa[AW-1:5]);
    always_ff @(posedge clk) begin
        valid <= 1'b0;
        if (rst) begin
            rp <= '0; wp <= '0; n <= '0; st <= C_IDLE; beat <= 2'd0; pst <= P_NONE; pbeat <= 2'd0;
            mru <= '0; fway <= 1'b0; pway <= 1'b0;
        end else begin
            if (req) begin q[wp] <= addr[AW-1:1]; wp <= wp + 1'b1; end
            n <= n + QN'(req) - QN'(st == C_LOOK && hit);
            case (st)
                C_IDLE: if (n != '0 && !tc_busy) st <= C_LOOK;   // RAMs read the head this cycle
                C_LOOK: if (hit) begin
                    valid <= 1'b1; data <= d_sel[h[2:1]*16 +: 16]; rp <= rp + 1'b1;
                    st <= nxt ? C_LOOK : C_IDLE;
                end else if (MIF2 && (pst == P_REQ || pst == P_WAIT))
                    st <= C_PFW;                                    // a prefetched block is on the way (its own, as the
                                                                    // prefetch is always the next request): wait for it
                else begin st <= C_REQ; fway <= vict; end
                C_REQ: if (b_ack) begin st <= C_FILL; beat <= 2'd0; stale <= 1'b0; end
                C_PFW: if (pst == P_NONE) st <= C_IDLE;             // filled: look it up again
                default: if (b_rvalid) begin
                    beat <= beat + 2'd1;
                    if (beat == 2'd3) st <= C_IDLE;               // (valid unless stale: u_t)
                end
            endcase
            if (flush) stale <= 1'b1;
            if (WAYS > 1) begin
                if (st == C_LOOK && hit) mru[line] <= hit1;
                if (t_we) mru[line] <= fway;
                if (p_end) mru[pline] <= pway;
            end
            if (MIF2) begin
                if (p_beat) pbeat <= pbeat + 2'd1;
                case (pst)
                    P_NONE: if (p_look) begin pa <= h1; pst <= P_CHK; end
                    // the next request misses into another line than the head's
                    P_CHK: begin
                        pst <= (!(vld_q && tag_q == pa[AW-1:LW+5]) && !(WAYS > 1 && vld1_q && tag1_q == pa[AW-1:LW+5]) &&
                                pa[AW-1:5] != h[AW-1:5] && pline != line) ? P_REQ : P_SKIP;
                        pway <= WAYS > 1 && (vld_q ? (!vld1_q || !mru[pline]) : 1'b0);
                    end
                    P_REQ: if (b_ack && st != C_REQ) begin pst <= P_WAIT; pbeat <= 2'd0; pstale <= 1'b0; end
                    P_WAIT: if (p_end) pst <= P_NONE;
                    default: if (st != C_FILL) pst <= P_NONE;       // P_SKIP: until the head's fill is over
                endcase
                if (flush) pstale <= 1'b1;
            end
        end
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && req && n == QN'(1 << QL)) $error("nds_g3d_cache: request queue overflow");
`endif
endmodule

// nds_g3d_cache's interface and answers (in order, any latency) with a block
// port kept busy ahead of the head (direct mapped only):
//   - blocks in flight (up to 2, oldest first) and the one asked for (r) are
//     one queue; a fill writes its line as its beats come, the tag at the
//     last; a lookup of a line whose beats are being written misses;
//   - a head miss asks for its block (first) unless it is on the way, and
//     waits for it to land;
//   - a scanner looks up the queued requests behind the head, one a clock,
//     on a second tag copy (nds_lcache CHECK), and asks for the first block
//     that misses into a line no block on the way or the head uses;
//   - lookups: one a clock while requests are queued (FAST), and a request
//     with none queued before it is looked up (from addr) as it comes.
module nds_g3d_cache2 #(
    parameter bit QFE = 1'b0,          // the request queue copies in M10K, read on the falling edge (RAM_MOVE 16)
    parameter int AW = 19,
    parameter int LW = 6,
    parameter int QL = 4,               // log2 request queue entries
    parameter bit SCAN = 1,             // 0: no scanner (and no second tag copy): only head misses ask for blocks
    parameter int NF = 2,               // blocks on the way at most (in flight and the one asked for)
    // PF: prefetch hints (pf_v, pf_a: a texel the raster will ask for later) in
    // a 4-entry FIFO, each looked up on the scanner's tag port when the
    // scanner has nothing to look up, its block asked for on a miss
    parameter bit PF = 0,
    // PUMP: the tag store's two copies as one block double-pumped on clk2 (nds_lcache PUMP)
    parameter bit PUMP = 0,
    // WAYS (1, 2, 4): set-associative at the same size (2^LW lines): a tag store and a data RAM per way, looked
    // up in parallel; a new block goes into an invalid way of its set, else a pseudo-random one (an LFSR: as
    // good as LRU on the bench's texel traces, and no state per set). 1: direct mapped as before.
    // WAYS 3 (TC3W, plan-next §20): 2^(LW-2) sets of three ways (LW 10: 24 KiB); the victim is the LFSR's pair
    // of bits taken mod 3 by rejection of 3 (to the LFSR's bit 2: ways 0 / 1); the tag store unpumped and packed
    // (three 10-bit lanes of one M10K a copy), the data in gpu3d_ram_w6line as for 2 and 4
    parameter int WAYS = 1,
    // TSHARE (WAYS > 1): one tag store controller for every way (nds_lcache_n: generation, scrubber, masks shared;
    // synthesis #1711: four nds_lcache repeat ~90 ALUTs and ~80 registers each); 0: an nds_lcache a way
    parameter bit TSHARE = 1,
    // Both pumped tag ways share one 20-bit RAM with independent write lanes.
    parameter bit TAG_TDP = 0,
    // CWF: a block is asked for from the 64-bit beat its texel is in (b_word; nds_vram and the SDRAM read wrap in
    // the block), and the head waiting for its block takes its halfword from that beat as it arrives instead of after
    // the block's last beat and a lookup (C.O.P. title pan: a miss ~35 -> ~24 clocks)
    parameter bit CWF = 0,
    // NRU (WAYS 3, TSHARE, SCAN, the packed tag store): the victim is the set's first way not used since its bits
    // were last cleared (a bit a way in the tag store's spare lane), the LFSR's only when none is; a head hit on a
    // way whose bit is clear sets it (all three set: only the hit way's), a fill leaves the new way's clear, so a
    // block used once goes first (C.O.P. v1880 texel trace: 48 KiB 3-way misses -13 %, 24 KiB -8 % against the LFSR)
    parameter bit NRU = 0,
    // SKEEP: a miss the scanner cannot ask for yet (another block being asked for, no slot, its set being filled) waits and is
    // looked up again, instead of being left to the head
    parameter bit SKEEP = 0,
    // HB: 16-byte blocks (two beats; b_word[1] is the block's address bit 4): with LW one more, the same data RAM in twice
    // the lines. A miss costs half the SDRAM bus, and a texel walk down a texture leaves less unread
    parameter bit HB = 0
) (
    input  logic          clk,
    input  logic          clk2,         // PUMP: 2 x clk, phase 0
    input  logic          rst,
    input  logic          flush,
    input  logic          req,
    input  logic [AW-1:0] addr,
    output logic          valid,
    output logic [15:0]   data,
    output logic          b_req,
    output logic [13:0]   b_blk,
    output logic [1:0]    b_word,       // the 32-byte block's first 64-bit beat
    input  logic          b_ack,
    input  logic          b_rvalid,
    input  logic [63:0]   b_rdata,
    input  logic          pf_v,
    input  logic [AW-1:0] pf_a
);
    localparam int WB = WAYS > 1 ? $clog2(WAYS) : 0;
    localparam int WN = WB > 0 ? WB : 1;
    localparam int SB = LW - WB;        // set index bits
    localparam int OB = HB ? 4 : 5;     // byte offset bits in a block
    localparam int BB = OB - 3;         // 64-bit beat bits in a block
    localparam int TW = AW - OB - SB;
    localparam int BW = AW - OB;        // block address bits
    localparam int QN = QL + 1;
    logic [QL-1:0] rp, wp;
    logic [QL:0]   n;
    typedef enum logic [1:0] { C_IDLE, C_LOOK, C_NEED, C_WAIT } cst_t;
    cst_t st;
    // the request queue, one MLAB copy per read: the head, the one behind it,
    // the scanner's (a register file read at three addresses costs a mux each)
    logic [AW-1:1] h, h1, hs;
    gpu3d_lram #(.W(AW - 1), .AW(QL), .FE(QFE)) u_q0 (.clk, .we(req && !rst), .waddr(wp), .wdata(addr[AW-1:1]), .raddr(rp), .rdata(h));
    gpu3d_lram #(.W(AW - 1), .AW(QL), .FE(QFE)) u_q1 (.clk, .we(req && !rst), .waddr(wp), .wdata(addr[AW-1:1]), .raddr(QL'(rp + 1'b1)), .rdata(h1));
    wire  [BW-1:0] hb = h[AW-1:OB];
    wire  [SB-1:0] line = h[SB+OB-1:OB];    // the head's set
    logic [WAYS-1:0] vld_q, tc_bw, mk_q, s_vw, hit_w;   // per way: valid, tag store busy, being filled
    logic [WAYS-1:0] l_nru, c_nru;     // NRU: the lookup's and the check's NRU bits
    wire           tc_busy = |tc_bw;
    logic [TW-1:0] tag_q [0:WAYS-1];
    logic [TW-1:0] s_tagw [0:WAYS-1];
    logic [63:0]   d_w [0:WAYS-1];
    logic [1:0][15:0] d_direct;
    logic [31:0] d_half;
    // the head's halfword: each way's from its row first (h is a register), then the hit way's (WAYS > 1: a
    // 16-bit select after the tag compares, not a 64-bit one)
    logic [15:0]   d_q;
    always_comb
        for (int w = 0; w < WAYS; w++)
            hit_w[w] = vld_q[w] && !mk_q[w] && tag_q[w] == h[AW-1:SB+OB];

    generate if (WAYS == 3) begin : g_half_sel
        // Preserve the last-hit priority, also when aliases temporarily give
        // several ways the same tag. Select the group together with the way.
        wire [2:0] pick = {hit_w[2], hit_w[1] && !hit_w[2], hit_w[0] && !(|hit_w[2:1])};
        always_comb begin
            d_q = ({16{pick[0]}} & d_direct[0]) |
                  ({16{pick[1]}} & d_direct[1]) |
                  ({16{pick[2] && !h[2]}} & d_half[15:0]) |
                  ({16{pick[2] && h[2]}} & d_half[31:16]);
        end
    end else begin : g_word_sel
        always_comb begin
            d_q = '0;
            for (int w = 0; w < WAYS; w++)
                if (hit_w[w]) d_q = d_w[w][h[2:1]*16 +: 16];
        end
    end endgenerate
    wire           hit = |hit_w;
    wire           nxt  = st == C_LOOK && hit && n >= QN'(2) && !tc_busy;
    wire           b_go = req && !tc_busy && ((st == C_IDLE && n == '0) || (st == C_LOOK && hit && n == QN'(1)));
    wire  [AW-1:1] ha   = nxt ? h1 : b_go ? addr[AW-1:1] : h;
    wire           l_en = (st == C_IDLE && n != '0 && !tc_busy) || nxt || b_go;

    // blocks on the way: f (in flight, [0] the oldest, a FIFO filled from
    // [0] up; its beats fb) and r (asked for); NF of them at most
    logic [NF-1:0] f_v, f_st;       // valid, VRAM written since it was asked for
    logic [BW-1:0] f_a [0:NF-1];
    logic [WN-1:0] f_w [0:NF-1];    // its way
    logic [WN-1:0] r_w;
    logic [BB-1:0] r_wd;           // CWF: the asked-for block's first beat
    logic [BB-1:0] f_wd [0:NF-1];  // CWF: each block's first beat (its beats arrive from it, wrapping)
    logic [BB-1:0] fb;
    logic          r_v;
    logic [BW-1:0] r_a;
    wire           slot = !f_v[NF-1] && !(r_v && f_v[NF-2]);
    function automatic logic onway(input logic [BW-1:0] b);
        logic o;
        o = r_v && r_a == b;
        for (int i = 0; i < NF; i++) o |= f_v[i] && f_a[i] == b;
        return o;
    endfunction
    // a block on the way holds line l (WAYS > 1: any way of the set). Its only user, the scanner's s_req, asks
    // only when s_free: no block asked for (!r_v) and a free slot (slot: !f_v[NF-1]), so the asked-for block's
    // line (r_a) and the last slot's (f_a[NF-1]) are not compared here
    function automatic logic lbusy(input logic [SB-1:0] l);
        logic o;
        o = 1'b0;
`ifdef G3D_LBUSY_MUT
        for (int i = 1; i < NF - 1; i++) o |= f_v[i] && f_a[i][SB-1:0] == l;   // (mutant: the oldest block not checked)
`else
        for (int i = 0; i < NF - 1; i++) o |= f_v[i] && f_a[i][SB-1:0] == l;
`endif
        return o;
    endfunction
    wire           f_last = b_rvalid && fb == '1;
    wire  [NF-1:0] fv_a = f_last ? f_v >> 1 : f_v;         // after this cycle's pop
    wire  [SB-1:0] f_line = f_a[0][SB-1:0];
    wire  [BB-1:0] fbw    = CWF ? fb + f_wd[0] : fb;   // the arriving beat's place in its block
    // a new block's way: the first invalid way of its set (by the lookup's or the check's valid bits), else
    // the LFSR's; the head's is taken at its lookup (C_NEED asks later)
    logic [15:0]   lfsr;
    always_ff @(posedge clk) lfsr <= rst ? 16'hACE1 : {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
    function automatic logic [WN-1:0] victim(input logic [WAYS-1:0] v, input logic [WAYS-1:0] u);
        logic [WN-1:0] o;
        o = WN'(lfsr);
`ifndef G3D_TC3_MUT
        if (WAYS == 3 && lfsr[1:0] == 2'd3) o = WN'(lfsr[2]);     // (mutant: way 3 kept, which does not exist)
`endif
        if (NRU) for (int w = WAYS - 1; w >= 0; w--) if (!u[w]) o = WN'(w);
        for (int w = WAYS - 1; w >= 0; w--) if (!v[w]) o = WN'(w);
        return o;
    endfunction
    logic [WN-1:0] h_w;             // the head's way to fill, from its last lookup
    wire           filling = f_v[0] && (b_rvalid || fb != '0);

    // the scanner: sq the next entry to look up (rp < sq <= wp), sa the one
    // looked up last cycle (s_q)
    logic [QL-1:0] sq;
    logic          s_q;
    logic [AW-1:1] sa;
    generate if (SCAN) begin : g_qs
        gpu3d_lram #(.W(AW - 1), .AW(QL), .FE(QFE)) u_q2 (.clk, .we(req && !rst), .waddr(wp), .wdata(addr[AW-1:1]), .raddr(sq), .rdata(hs));
    end else begin : g_nqs
        assign hs = '0;
    end endgenerate
    logic          s_hit;           // the scanned block is in some way
    // the head asks first (its miss now, or waiting for room)
    wire           s_free = !r_v && slot && st != C_NEED && !(st == C_LOOK && !hit);
    // its distance from the head: 1 to 2^QL (SKEEP: 0 is a full queue all looked up, not the head's own entry)
    wire  [QL-1:0] s_dl = sq - rp;
    wire  [QN-1:0] s_d  = {SKEEP && s_dl == '0, s_dl};
    wire           s_go  = SCAN && s_free && s_d < n && !tc_busy;
    // PF: the hint FIFO (block addresses), one looked up when the scanner is idle
    logic [AW-1:OB] pq [0:3];
    logic [2:0]    pq_n;
    wire           p_go  = PF && SCAN && s_free && !s_go && pq_n != 3'd0 && !tc_busy;
    wire  [AW-1:1] s_in  = p_go ? {pq[0], (OB-1)'(0)} : hs;
    // (a block on the way holds its line, so !lbusy and s_free (!r_v, !f_v[NF-1]) cover !onway for sa)
    // WAYS > 1: the check's words (PUMP: taken half a clock late) go into registers at this edge and are
    // compared the next clock, so the scanner asks a clock later (#1723: hb -> r_a -0.872 ns with four compares
    // and the victim in half a clock); a block that lands meanwhile may be asked for again into another way
    // (both copies hold its data). WAYS 1: as before
    logic          s_q2;
    logic [AW-1:1] sa2;
    logic [WAYS-1:0] s_vw2, s_nru2;
    logic [TW-1:0] s_tagw2 [0:WAYS-1];
    always_ff @(posedge clk) begin
        s_q2 <= !rst && s_q && !s_back; sa2 <= sa; s_vw2 <= s_vw; s_nru2 <= c_nru;
        for (int w = 0; w < WAYS; w++) s_tagw2[w] <= s_tagw[w];
    end
    wire           s_qx = WAYS > 1 ? s_q2 : s_q;
    wire  [AW-1:1] sx   = WAYS > 1 ? sa2 : sa;
    wire  [WAYS-1:0] s_vx = WAYS > 1 ? s_vw2 : s_vw;
    always_comb begin
        s_hit = 1'b0;
        for (int w = 0; w < WAYS; w++) s_hit |= s_vx[w] && (WAYS > 1 ? s_tagw2[w] : s_tagw[w]) == sx[AW-1:SB+OB];
    end
    wire           s_req = s_qx && s_free && !s_hit &&
                           sx[SB+OB-1:OB] != line && !lbusy(sx[SB+OB-1:OB]);
    // SKEEP: the entry looked up is a miss, nothing on the way brings it and it cannot be asked for now: back to it (the
    // lookups behind it are dropped), unless the head has reached it. si, si2: the entries of sa, sa2
    logic [QL-1:0] si, si2;
    always_ff @(posedge clk) begin si <= sq; si2 <= si; end
    wire  [QL-1:0] sx_i = WAYS > 1 ? si2 : si;
    logic          s_pop;                      // the head answers this clock (below: fwd)
`ifdef G3D_SKEEP_MUT
    wire           s_back = SKEEP && !PF && s_qx && !s_hit && !s_req && !onway(sx[AW-1:OB]);   // (mutant: back to an entry the head has passed)
`else
    wire           s_back = SKEEP && !PF && s_qx && !s_hit && !s_req && !onway(sx[AW-1:OB]) &&
                            s_d > QN'(QL'(sq - sx_i)) + QN'(s_pop);
`endif

    // Pack each way's high nibbles into one line word. The lower bits
    // retain their original beat address and all ways are read in parallel.
    localparam bit PACK_DATA = WAYS == 2 || WAYS == 3 || WAYS == 4;
    logic [WAYS-1:0] d_we;
    genvar direct_way;
    generate if (WAYS == 3) begin : g_dw_half
        // The first two ways return complete halfwords from their read
        // ports. The last way still uses the packed high plane.
        for (direct_way = 0; direct_way < 2; direct_way++) begin : g_direct
            gpu3d_ram_w64r16 #(.AW(SB + BB)) u_d (.clk, .we(d_we[direct_way]), .waddr({f_line, fbw}), .wdata(b_rdata),
                .raddr(ha[SB+OB-1:1]), .rdata(d_direct[direct_way]));
        end
        gpu3d_ram_w6line #(.N(1), .AW(SB + BB), .HALF_READ(1), .FIN(CWF), .HB(HB)) u_d (.clk, .fin(f_last), .we(d_we[2]),
            .waddr({f_line, fbw}), .wdata(b_rdata), .raddr(ha[SB+OB-1:3]), .rhalf(ha[1]), .rdata(d_half));
    end else if (PACK_DATA) begin : g_dw7
        logic [WAYS-1:0][63:0] q;
        gpu3d_ram_w6line #(.N(WAYS), .AW(SB + BB), .FIN(CWF)) u_d (.clk, .fin(f_last), .we(d_we), .waddr({f_line, fbw}), .wdata(b_rdata),
            .raddr(ha[SB+OB-1:3]), .rhalf(1'b0), .rdata(q));
        always_comb for (int w = 0; w < WAYS; w++) d_w[w] = q[w];
    end endgenerate
    genvar gw;
    generate for (gw = 0; gw < WAYS; gw = gw + 1) begin : g_way
        wire mine = WAYS == 1 || f_w[0] == WN'(gw);     // the block being filled goes into this way
`ifdef G3D_TC2_MUT
        // (mutant: a fill's data goes into the next way, its tag into the right one)
        wire dmine = WAYS == 1 || f_w[0] == WN'((gw + 1) % WAYS);
`else
        wire dmine = mine;
`endif
        assign d_we[gw] = b_rvalid && dmine;
        if (!PACK_DATA) begin : g_d
            gpu3d_ram #(.W(64), .AW(SB + BB)) u_d (.clk, .we(d_we[gw]), .waddr({f_line, fbw}), .wdata(b_rdata),
                .raddr(ha[SB+OB-1:3]), .rdata(d_w[gw]));
        end
        if (!(WAYS > 1 && TSHARE && SCAN)) begin : g_t
        nds_lcache #(.LB(SB), .TW(TW), .G(3), .CHECK(SCAN ? 1 : 0), .PUMP(PUMP && SCAN)) u_t (.clk, .clk2, .rst,
            .l_en, .l_idx(ha[SB+OB-1:OB]), .l_v(), .l_vn(vld_q[gw]), .l_tag(tag_q[gw]),
            .c_idx(s_in[SB+OB-1:OB]), .c_v(s_vw[gw]), .c_tag(s_tagw[gw]),
            .f_busy(1'b0), .f_idx(f_line), .f_end(f_last && mine), .f_ok(!f_st[0]), .f_tag(f_a[0][BW-1:SB]),
            .inv(1'b0), .inv_idx('0), .inv_all(flush), .busy(tc_bw[gw]));
        end
        always_ff @(posedge clk) mk_q[gw] <= filling && mine && f_line == ha[SB+OB-1:OB];
    end endgenerate
    // NRU: a head hit on a way whose bit is clear sets it, the clock after (all set: only the hit way's)
    logic            nu_v;
    logic [SB-1:0]   nu_a;
    logic [WAYS-1:0] nu_b;
    wire  [WAYS-1:0] nu_s = l_nru | hit_w;
    always_ff @(posedge clk) begin
        nu_v <= NRU && !rst && st == C_LOOK && hit && (hit_w & ~l_nru) != '0;
        nu_a <= line;
        nu_b <= &nu_s ? hit_w : nu_s;
    end
`ifndef ALTERA_RESERVED_QIS
    initial if (NRU && !(WAYS == 3 && TSHARE && SCAN)) $error("nds_g3d_cache2: NRU needs WAYS 3, TSHARE and SCAN");
`endif
    generate if (WAYS > 1 && TSHARE && SCAN) begin : g_tsh
        logic tb;
        nds_lcache_n #(.LB(SB), .TW(TW), .G(3), .WAYS(WAYS), .PUMP(WAYS == 3 && !HB ? 0 : PUMP), .PACK_PUMP(WAYS == 3 ? HB : TAG_TDP), .NRU(NRU)) u_t (.clk, .clk2, .rst,
            .l_en, .l_idx(ha[SB+OB-1:OB]), .l_vn(vld_q), .l_tag(tag_q),
            .c_idx(s_in[SB+OB-1:OB]), .c_v(s_vw), .c_tag(s_tagw),
            .f_idx(f_line), .f_end(f_last), .f_way(f_w[0][$clog2(WAYS)-1:0]), .f_ok(!f_st[0]), .f_tag(f_a[0][BW-1:SB]),
            .inv_all(flush), .busy(tb), .u_en(nu_v), .u_idx(nu_a), .u_bits(nu_b), .l_nru, .c_nru);
        assign tc_bw = {WAYS{tb}};
    end else begin : g_nnru
        assign l_nru = '0; assign c_nru = '0;
    end endgenerate
    assign b_req = r_v;
    assign b_blk = 14'(r_a >> (5 - OB));
    assign b_word = HB ? {r_a[0], 1'b0} : CWF ? 2'(r_wd) : 2'd0;
`ifndef ALTERA_RESERVED_QIS
    initial if (HB && CWF) $error("nds_g3d_cache2: HB has no critical word first (the SDRAM port wraps in 32 bytes)");
    initial if (HB && WAYS != 1 && WAYS != 3) $error("nds_g3d_cache2: HB with 1 or 3 ways only (gpu3d_ram_w6line HB)");
`endif
    // CWF: the head waits (C_WAIT) for the oldest block in flight, and this beat holds its texel: answer now (a
    // block asked for before a VRAM write, f_st, or one arriving with a flush, is not used: the head asks again)
`ifdef G3D_CWF_MUT
    wire fwd = CWF && st == C_WAIT && b_rvalid && f_v[0] && f_a[0] == hb && fbw == h[OB-1:3] && !flush;   // (mutant: f_st not checked)
`else
    wire fwd = CWF && st == C_WAIT && b_rvalid && f_v[0] && f_a[0] == hb && fbw == h[OB-1:3] && !f_st[0] && !flush;
`endif
    assign s_pop = (st == C_LOOK && hit) || fwd;
    wire [15:0] fwd_d = b_rdata[h[2:1]*16 +: 16];
    always_ff @(posedge clk) begin
        valid <= 1'b0;
        if (rst) begin
            rp <= '0; wp <= '0; n <= '0; st <= C_IDLE; f_v <= '0; fb <= '0; r_v <= 1'b0;
            sq <= QL'(1); s_q <= 1'b0;
        end else begin
            if (req) wp <= wp + 1'b1;
            n <= n + QN'(req) - QN'((st == C_LOOK && hit) || fwd);
            case (st)
                C_IDLE: if ((n != '0 && !tc_busy) || b_go) st <= C_LOOK;   // RAMs read the head this cycle
                C_LOOK: if (hit) begin
                    valid <= 1'b1; data <= d_q; rp <= rp + 1'b1;
                    st <= nxt || b_go ? C_LOOK : C_IDLE;
                end else if (onway(hb)) st <= C_WAIT;
                else if (!r_v && slot) begin r_v <= 1'b1; r_a <= hb; r_w <= victim(vld_q, l_nru); r_wd <= h[OB-1:3]; st <= C_WAIT; end
                else begin h_w <= victim(vld_q, l_nru); st <= C_NEED; end
                C_NEED: if (onway(hb)) st <= C_WAIT;
                        else if (!r_v && slot) begin r_v <= 1'b1; r_a <= hb; r_w <= h_w; r_wd <= h[OB-1:3]; st <= C_WAIT; end
                default: if (fwd) begin valid <= 1'b1; data <= fwd_d; rp <= rp + 1'b1; st <= C_IDLE; end   // C_WAIT
                         else if (!onway(hb)) st <= C_IDLE;                 // C_WAIT: landed, look it up again
            endcase
            // the scan stays behind the head
            s_q <= s_go || p_go;
            if (s_go) begin sa <= hs; sq <= sq + 1'b1; end
            if (p_go) sa <= s_in;
            if (((st == C_LOOK && hit) || fwd) && sq == QL'(rp + 1'b1) && !s_go) sq <= sq + 1'b1;
            if (s_back) begin sq <= sx_i; s_q <= 1'b0; end
            if (s_req) begin r_v <= 1'b1; r_a <= sx[AW-1:OB]; r_w <= victim(s_vx, s_nru2); r_wd <= sx[OB-1:3]; end
            // in flight: pop the oldest at its last beat, push r at its ack
            if (b_rvalid) fb <= fb + 1'b1;
            if (b_ack) r_v <= 1'b0;
            if (f_last) for (int i = 0; i < NF - 1; i++) begin f_a[i] <= f_a[i + 1]; f_w[i] <= f_w[i + 1]; f_st[i] <= f_st[i + 1]; f_wd[i] <= f_wd[i + 1]; end
            // the asked-for block goes into the next free slot every clock it is
            // asked for, not only at its ack: the slot is not valid until f_v
            // takes it at the ack, and r_a holds meanwhile, so the ack (late:
            // the block port's arbiter, 2D first) only sets f_v (timing)
            if (r_v)
                for (int i = 0; i < NF; i++)
                    if (!fv_a[i] && (i == 0 || fv_a[(i == 0) ? 0 : i - 1])) begin f_a[i] <= r_a; f_w[i] <= r_w; f_st[i] <= flush; f_wd[i] <= r_wd; end
            f_v <= b_ack ? (fv_a << 1) | NF'(1) : fv_a;
            if (flush) f_st <= '1;
        end
    end
    // the hint FIFO: push (dropped when full), pop on its lookup
    always_ff @(posedge clk)
        if (rst || !PF) pq_n <= 3'd0;
        else begin
            if (p_go) for (int i = 0; i < 3; i++) pq[i] <= pq[i + 1];
            if (pf_v && pq_n - 3'(p_go) < 3'd4) pq[2'(pq_n - 3'(p_go))] <= pf_a[AW-1:OB];
            pq_n <= pq_n - 3'(p_go) + 3'(pf_v && pq_n - 3'(p_go) < 3'd4);
        end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && req && n == QN'(1 << QL)) $error("nds_g3d_cache2: request queue overflow");
    always_ff @(posedge clk) if (!rst && b_rvalid && !f_v[0]) $error("nds_g3d_cache2: a beat with no block in flight");
    // the scanner's place: the entry behind the head at the least, the next free one at the most
    always_ff @(posedge clk) if (!rst && SCAN && SKEEP && s_d > n + QN'(1))
        $error("nds_g3d_cache2 SKEEP: the scanner at %0d entries from the head of %0d", s_d, n);
`endif
endmodule

// g3d_rdlines: RDLINES_COUNT (the last frame's smallest lead, 0-46, latched at frame_go; 46 for a frame without
// composed 3D lines) and the DISP3DCNT bit 12 set pulse (a late or undelivered composed line); see nds_gpu3d.
// ld_le0: the lead is at or below 0 (l3d_line >= lv_fin, the composed line not finished: nds_gpu3d's lv_late), from
// the lead's own subtract (lv_fin < 2^9 and l3d_line < 2^8: lv_fin - l3d_line fits 10 signed bits)
module g3d_rdlines (
    input  logic       clk, rst, frame_go, lv_go, lv_on,
    input  logic [9:0] lv_fin, l3d_line,
    input  logic       lv_late, lv_under,
    output logic [5:0] rdl,
    output logic       udf_set,
    output logic       ld_le0
);
    logic [5:0] rd_min;
    wire  [9:0] rd_ld = lv_fin - l3d_line;
`ifdef G3D_LDLE0_MUT
    assign ld_le0 = rd_ld == 10'd0;                 // (mutant: a negative lead not counted)
`else
    assign ld_le0 = rd_ld[9] || rd_ld == 10'd0;
`endif
    wire  [5:0] rd_ld6 = rd_ld[9] ? 6'd0 : rd_ld > 10'd46 ? 6'd46 : rd_ld[5:0];
    assign udf_set = lv_late || lv_under;
    always_ff @(posedge clk)
        if (rst) begin rdl <= 6'd46; rd_min <= 6'd46; end
`ifndef G3D_RDL_MUT
        else if (frame_go) begin rdl <= rd_min; rd_min <= 6'd46; end
`else   // mutant (simulation): the minimum not started over at the frame (the smallest lead since reset)
        else if (frame_go) rdl <= rd_min;
`endif
        else if (lv_go && lv_on && rd_ld6 < rd_min) rd_min <= rd_ld6;
endmodule

// The texture and the palette cache with each request looked up once, as it comes (nds_gpu3d TCP; as in Igehy, Eldridge,
// Proudfoot, "Prefetching in a Texture Cache Architecture", 1998). 24 KiB in three ways and 8 KiB in one, blocks of 16
// bytes: two beats of 64 bits, in order.
//   - A miss takes its way at once, so every later request finds its block there: no block on the way is compared with, none
//     is asked for twice, and the tags are looked at once.
//   - The request then waits its turn in u_rq (its place in the data RAM, and whether it missed) and its block's address in
//     u_aq. The blocks of both caches are asked for one after the other, a texture block first, while one of four places is
//     free, and wait there (u_bb). The oldest goes into the data RAM once the request that missed is the oldest one left in
//     its cache: two clocks, and the requests before it have read what the way held.
//   - So a cache's data RAM is written or read in a clock, never both, and in one way only (nds_g3d_tcd).
//   - flush (VRAMCNT written) clears the tags, a set in each clock without a request. A request in the flush's clock or
//     later never gets a block that was asked for before it: until the tags are clear every one asks anew, but for one that
//     wants the same block as the request a clock before.
// A request may come while fewer than 2^QL - 1 are on the way (the raster counts them). A raster that gives its frame up
// (restart) stays in reset while hold: until its requests are answered, a few hundred clocks at most.
module nds_g3d_tcp #(
    parameter int TQL = 5,              // log2 texture requests on the way
    parameter int PQL = 5,              // and palette requests
    parameter int SB  = 9,              // log2 sets
    // PF: with a block of each kind to ask for, the palette's goes first. Its request comes after its texel's answer, so it is used
    // sooner than a texture block, which the raster asks for EQT pixels ahead. 0: the texture's first
    parameter bit PF  = 1'b0,
    // P2: the palette cache's 512 blocks in 2 ways of 256 sets (the way is the data RAM's lowest set bit); 0: 1 way of 512
    parameter bit P2  = 1'b0
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          flush,
    input  logic          restart,
    output logic          hold,
    input  logic          t_req,
    input  logic [18:0]   t_addr,
    output logic          t_valid,
    output logic [15:0]   t_data,
    input  logic          p_req,
    input  logic [16:0]   p_addr,
    output logic          p_valid,
    output logic [15:0]   p_data,
    // the block port: a request held until its ack, two beats back in ack order
    output logic          b_req,
    output logic          b_pal,        // a palette block
    output logic [14:0]   b_blk,        // 16-byte block
    input  logic          b_ack,
    input  logic          b_rvalid,
    input  logic [63:0]   b_rdata
);
    // ---- the tags' clearing (the sets in a shift register's order)
    logic          sw;
    logic [SB-1:0] sw_a;
    localparam int ST = SB == 9 ? 4 : SB == 10 ? 6 : 2;     // (4 and 5: the bench's small ones)
    wire           sweep = sw && !t_req && !p_req;
    wire           sw_z  = sw_a[SB-2:0] == '0;
    always_ff @(posedge clk)
        if (rst || flush) begin sw <= 1'b1; sw_a <= '0; end
        else if (sweep) begin
            sw_a <= {sw_a[SB-2:0], sw_a[SB-1] ^ sw_a[ST] ^ sw_z};
`ifdef G3D_TCP_SWEEP_MUT
            if (sw_a[SB-1] && sw_a[SB-3:0] == '0) sw <= 1'b0;          // (mutant: the last set keeps its tags)
`else
            if (sw_z && sw_a[SB-1]) sw <= 1'b0;                         // (10..0 is the last, before 0)
`endif
        end
    // ---- the two caches' requests
    logic          t_av, p_av, t_take, p_take, t_wait, p_wait, t_in, p_in, t_go, p_go, t_b, p_b, t_busy, p_busy;
    logic [14:0]   t_blk;
    logic [12:0]   p_blk;
    logic [1:0]    t_way, t_h, p_h;
    logic [SB-1:0] t_s, p_s;
    nds_g3d_tcq #(.AW(19), .SB(SB), .WAYS(3), .QL(TQL)) u_t (.clk, .rst, .flush, .sw, .sweep, .sw_a, .req(t_req), .addr(t_addr),
        .av(t_av), .blk(t_blk), .take(t_take), .waits(t_wait), .in(t_in), .go(t_go), .way(t_way), .set(t_s), .b(t_b), .h(t_h), .busy(t_busy));
    generate if (P2) begin : g_p2
        logic [1:0]    w;
        logic [SB-2:0] s;
        nds_g3d_tcq #(.AW(17), .SB(SB - 1), .WAYS(2), .QL(PQL)) u_p (.clk, .rst, .flush, .sw, .sweep, .sw_a(sw_a[SB-2:0]), .req(p_req), .addr(p_addr),
            .av(p_av), .blk(p_blk), .take(p_take), .waits(p_wait), .in(p_in), .go(p_go), .way(w), .set(s), .b(p_b), .h(p_h), .busy(p_busy));
`ifdef G3D_TCP_P2_MUT
        assign p_s = {s, 1'b0};                                         // (mutant: both ways in one place)
`else
        assign p_s = {s, w[0]};
`endif
    end else begin : g_p1
        nds_g3d_tcq #(.AW(17), .SB(SB), .WAYS(1), .QL(PQL)) u_p (.clk, .rst, .flush, .sw, .sweep, .sw_a, .req(p_req), .addr(p_addr),
            .av(p_av), .blk(p_blk), .take(p_take), .waits(p_wait), .in(p_in), .go(p_go), .way(), .set(p_s), .b(p_b), .h(p_h), .busy(p_busy));
    end endgenerate
    // ---- the blocks' ring of four places: asked for (n_a), here (n_w), in the data RAM (n_r); whose each is. A beat goes into
    // the data RAM from the clock after it comes
    logic [2:0]  n_a, n_w, n_r;
    logic [3:0]  own;
    logic        beat, k;               // of the block that comes, of the one that goes into the data RAM
    logic [63:0] bb_q;
`ifdef G3D_TCP_FULL_MUT
    wire         full = 1'b0;                                           // (mutant: a fifth block has the first one's place)
`else
    wire         full = n_a == {!n_r[2], n_r[1:0]};
`endif
    wire         ld   = (!b_req || b_ack) && (t_av || p_av) && !full;
    wire         pal  = PF ? p_av : !t_av;                              // the next block asked for is the palette's
    assign t_take = ld && !pal;
    assign p_take = ld && pal;
`ifdef G3D_TCP_OWN_MUT
    wire         o    = own[0];                                         // (mutant)
`else
    wire         o    = own[n_r[1:0]];
`endif
    wire         here = {n_w, beat} != {n_r, k};
    wire         t_wr = here && !o && t_wait;
    wire         p_wr = here && o && p_wait;
    wire         wr   = t_wr || p_wr;
    always_ff @(posedge clk) begin
        if (ld) begin b_pal <= pal; b_blk <= pal ? {2'b00, p_blk} : t_blk;
`ifdef G3D_TCP_PF_MUT
            own[n_a[1:0]] <= !t_av;                                     // (mutant: a palette block that went first noted as a texture's)
`else
            own[n_a[1:0]] <= pal;
`endif
        end
        if (rst) begin b_req <= 1'b0; n_a <= '0; n_w <= '0; n_r <= '0; beat <= 1'b0; k <= 1'b0; t_in <= 1'b0; p_in <= 1'b0; end
        else begin
            b_req <= ld || (b_req && !b_ack);
            if (ld) n_a <= n_a + 3'd1;
            beat <= beat ^ b_rvalid;
            if (b_rvalid && beat) n_w <= n_w + 3'd1;
            k <= k ^ wr;
            if (wr && k) n_r <= n_r + 3'd1;
            t_in <= t_wr && k;
            p_in <= p_wr && k;
        end
    end
    gpu3d_lram #(.W(64), .AW(3)) u_bb (.clk, .we(b_rvalid), .waddr({n_w[1:0], beat}), .wdata(b_rdata), .raddr({n_r[1:0], k}), .rdata(bb_q));
    // ---- the data RAMs and the answers, the clock after their reads
    nds_g3d_tcd #(.SB(SB)) u_d (.clk, .d(bb_q), .k, .t_wr, .t_way, .t_s, .t_b, .t_h, .t_q(t_data), .p_wr, .p_s, .p_b, .p_h, .p_q(p_data));
    always_ff @(posedge clk) {p_valid, t_valid} <= rst ? 2'b00 : {p_go, t_go};
`ifdef G3D_TCP_HOLD_MUT
    always_ff @(posedge clk) hold <= !rst && (restart || (hold && t_busy));             // (mutant: until the texture queue is empty)
`else
    always_ff @(posedge clk) hold <= !rst && (restart || (hold && (t_busy || p_busy || t_valid || p_valid)));
`endif
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst) begin
        if (b_rvalid && n_w == n_a) $error("nds_g3d_tcp: a block nobody asked for");
        if (here && !(o ? p_busy : t_busy)) $error("nds_g3d_tcp: a block nobody waits for");
    end
`endif
endmodule

// the requests of one of the two: looked up, their blocks to ask for, and the data RAM's reads in their order
module nds_g3d_tcq #(
    parameter int AW   = 19,
    parameter int SB   = 9,
    parameter int WAYS = 3,             // 3, 2 or 1
    parameter int QL   = 5              // 4 to 6
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          flush,
    input  logic          sw,           // the tags are being cleared,
    input  logic          sweep,        // now those of set sw_a (no request comes in that clock)
    input  logic [SB-1:0] sw_a,
    input  logic          req,
    input  logic [AW-1:0] addr,
    output logic          av,           // a block to ask for
    output logic [AW-5:0] blk,
    input  logic          take,         // it is
    output logic          waits,        // the oldest request missed and its block is not in the data RAM yet
    input  logic          in,           // it is from this clock
    output logic          go,           // the oldest request reads the data RAM and is done
    output logic [1:0]    way,
    output logic [SB-1:0] set,
    output logic          b,
    output logic [1:0]    h,
    output logic          busy
);
    localparam int TW = AW - 4 - SB;
    // the queues' pointers step as shift registers through all 2^QL values: a gate each where a counter has an adder
    localparam int QT = QL == 6 ? 4 : 2;
    function automatic logic [QL-1:0] step(input logic [QL-1:0] q);
        return {q[QL-2:0], q[QL-1] ^ q[QT] ^ (q[QL-2:0] == '0)};
    endfunction
    // ---- the lookup, the clock after the request
    logic          v1, x1;              // a request; a set to clear
    logic          n1;                  // the tags read may be older than the last flush
    logic [AW-1:1] a1;
    wire  [SB-1:0] s1 = a1[SB+3:4];
    wire  [TW-1:0] t1 = a1[AW-1:SB+4];
    logic          f_set, f_tag, pm;    // the request a clock before went to this set, had this tag, missed (its tag write came
    logic [1:0]    pw;                  // too late for the word read here); its way
    logic          hit;
    logic [1:0]    w1;
    wire           miss = v1 && !hit;
    always_ff @(posedge clk) begin
        v1 <= !rst && req;
        x1 <= sweep;
`ifdef G3D_TCP_X1_MUT
        n1 <= flush || sw;                                              // (mutant: the last set cleared as a request reads it)
`else
        n1 <= flush || sw || x1;
`endif
        a1 <= addr[AW-1:1];
        if (sweep) a1[SB+3:4] <= sw_a;
`ifdef G3D_TCP_SAME_MUT
        f_set <= v1 && addr[SB+3:4] == s1;                              // (mutant: over a flush too)
`else
        f_set <= v1 && !flush && addr[SB+3:4] == s1;
`endif
        f_tag <= addr[AW-1:SB+4] == t1;
        pm <= miss;
        pw <= w1;
    end
    wire           same = f_set && f_tag;
    generate if (WAYS == 3) begin : g_t3
        // A set's word is one M10K's: the way that goes next and the three tags. A new block's way stays the next to go until
        // a request comes back to it. nx 3: an empty set; its first block's tag goes into all three, and the first way with a
        // tag counts, so the word needs no valid bits: the other two are replaced before the first.
        // The word read lacks the write of the request a clock before. If that one missed (stale), a miss here starts the
        // set anew, with this block alone; if it hit, at most its step to the next way is lost.
        logic [1:0]         nx, wn, ws;
        logic [2:0][TW-1:0] t, wt;
        logic [2:0]         m;
        logic               any, use1;
`ifdef G3D_TCP_STALE_MUT
        wire                stale = 1'b0;                               // (mutant)
`else
        wire                stale = f_set && pm;
`endif
        wire                fill = nx == 2'd3 || stale || n1;
        gpu3d_ram #(.W(2 + 3 * TW), .AW(SB), .STYLE("M10K")) u_tag (.clk, .we(x1 || miss || use1), .waddr(s1), .wdata({wn, wt}),
            .raddr(addr[SB+3:4]), .rdata({nx, t}));
        always_comb begin
            for (int w = 0; w < 3; w++) m[w] = t[w] == t1;
            ws   = m[0] ? 2'd0 : m[1] ? 2'd1 : 2'd2;
            any  = (|m) && nx != 2'd3 && !n1 && !(stale && ws == pw);
            hit  = same || any;
            w1   = same ? pw : any ? ws : fill ? 2'd0 : nx;
            use1 = v1 && any && !f_set && ws == nx;
            for (int w = 0; w < 3; w++) wt[w] = !any && (fill || nx == 2'(w)) ? t1 : t[w];
            wn   = x1 ? 2'd3 : any ? (nx == 2'd2 ? 2'd0 : nx + 2'd1) : fill ? 2'd1 : nx;
        end
    end else if (WAYS == 2) begin : g_t2
        // as three ways: a set's word has the way that goes next (3: an empty set) and the two tags
        logic [1:0]         nx, wn;
        logic [1:0][TW-1:0] t, wt;
        logic [1:0]         m;
        logic               any, ws, use1;
`ifdef G3D_TCP_STALE_MUT
        wire                stale = 1'b0;                               // (mutant)
`else
        wire                stale = f_set && pm;
`endif
        wire                fill = nx[1] || stale || n1;
        gpu3d_ram #(.W(2 + 2 * TW), .AW(SB), .STYLE("M10K")) u_tag (.clk, .we(x1 || miss || use1), .waddr(s1), .wdata({wn, wt}),
            .raddr(addr[SB+3:4]), .rdata({nx, t}));
        always_comb begin
            for (int w = 0; w < 2; w++) m[w] = t[w] == t1;
            ws   = !m[0];
            any  = (|m) && !nx[1] && !n1 && !(stale && ws == pw[0]);
            hit  = same || any;
            w1   = same ? pw : {1'b0, any ? ws : !fill && nx[0]};
            use1 = v1 && any && !f_set && ws == nx[0];
            for (int w = 0; w < 2; w++) wt[w] = !any && (fill || nx[0] == 1'(w)) ? t1 : t[w];
            wn   = x1 ? 2'd3 : {1'b0, any ? !nx[0] : fill || nx[0]};
        end
    end else begin : g_t1
        logic          va;
        logic [TW-1:0] t;
        gpu3d_ram #(.W(TW + 1), .AW(SB), .STYLE("M10K")) u_tag (.clk, .we(x1 || miss), .waddr(s1), .wdata({v1, t1}),
            .raddr(addr[SB+3:4]), .rdata({va, t}));
`ifdef G3D_TCP_STALE_MUT
        assign hit = same || (va && t == t1 && !n1);
`else
        assign hit = same || (va && t == t1 && !n1 && !(f_set && pm));
`endif
        assign w1  = 2'd0;
    end endgenerate
    // ---- the blocks to ask for, and the requests on the way
    logic [QL-1:0] aw, ar, qw, qr;
    logic          e_m;                 // the oldest one missed
    wire           some = qw != qr;
    gpu3d_lram #(.W(AW - 4), .AW(QL)) u_aq (.clk, .we(miss), .waddr(aw), .wdata(a1[AW-1:4]), .raddr(ar), .rdata(blk));
    generate if (WAYS == 3) begin : g_q3
        gpu3d_lram #(.W(SB + 6), .AW(QL)) u_rq (.clk, .we(v1), .waddr(qw), .wdata({!hit, w1, a1[SB+3:1]}), .raddr(qr), .rdata({e_m, way, set, b, h}));
    end else if (WAYS == 2) begin : g_q2
        gpu3d_lram #(.W(SB + 5), .AW(QL)) u_rq (.clk, .we(v1), .waddr(qw), .wdata({!hit, w1[0], a1[SB+3:1]}), .raddr(qr), .rdata({e_m, way[0], set, b, h}));
        assign way[1] = 1'b0;
    end else begin : g_q1
        gpu3d_lram #(.W(SB + 4), .AW(QL)) u_rq (.clk, .we(v1), .waddr(qw), .wdata({!hit, a1[SB+3:1]}), .raddr(qr), .rdata({e_m, set, b, h}));
        assign way = 2'd0;
    end endgenerate
    assign av    = aw != ar;
    assign waits = some && e_m && !in;
    assign go    = some && (!e_m || in);
    assign busy  = v1 || some;
    always_ff @(posedge clk)
        if (rst) begin aw <= '0; ar <= '0; qw <= '0; qr <= '0; end
        else begin
            if (miss) aw <= step(aw);
            if (take) ar <= step(ar);
            if (v1)   qw <= step(qw);
            if (go)   qr <= step(qr);
        end
`ifndef SYNTHESIS
    initial if (WAYS < 1 || WAYS > 3 || QL < 4 || QL > 6) $error("nds_g3d_tcq: 1 to 3 ways, QL 4 to 6");
    always_ff @(posedge clk) if (!rst) begin
        if (v1 && step(qw) == qr) $error("nds_g3d_tcq: request queue overflow");
        if (x1 && v1) $error("nds_g3d_tcq: a set cleared and a request at once");
    end
`endif
endmodule

// the data RAMs of nds_g3d_tcp: three ways of 2^SB blocks for textures, one for palettes. In a clock each cache writes a beat
// (d, beat k of block t_s) or reads a halfword (beat t_b, halfword t_h; its word a clock later). 15 bits of a halfword are in
// six M10Ks a way, written as six times ten bits and read as six times five (halfwords h and h + 2), 10,240 bits in each; the
// top bits are in two more: ways 0 and 1 in one, way 2 and the palettes' in the other, a port each. 26 M10Ks for 32 KiB
module nds_g3d_tcd #(
    parameter int SB = 9
) (
    input  logic          clk,
    input  logic [63:0]   d,
    input  logic          k,
    input  logic          t_wr,
    input  logic [1:0]    t_way,
    input  logic [SB-1:0] t_s,
    input  logic          t_b,
    input  logic [1:0]    t_h,
    output logic [15:0]   t_q,
    input  logic          p_wr,
    input  logic [SB-1:0] p_s,
    input  logic          p_b,
    input  logic [1:0]    p_h,
    output logic [15:0]   p_q
);
    logic [3:0][1:0][14:0] lo;          // {way (3: palettes), halfword 2 or 3}
    genvar w, p, l;
    generate for (w = 0; w < 4; w++) begin : g_w
        wire          we = w == 3 ? p_wr : t_wr && t_way == 2'(w);
        wire [SB:0]   wa = {w == 3 ? p_s : t_s, k};
        wire [SB+1:0] ra = w == 3 ? {p_s, p_b, p_h[0]} : {t_s, t_b, t_h[0]};
        for (p = 0; p < 2; p++) begin : g_p
            for (l = 0; l < 3; l++) begin : g_l
                wire [9:0] wd = {d[32*p+16+5*l +: 5], d[32*p+5*l +: 5]};
                nds_g3d_tcr #(.WW(10), .RW(5), .WA(SB + 1), .RA(SB + 2)) u_m (.clk, .we, .wa, .wd, .ra, .rd(lo[w][p][5*l +: 5]));
            end
        end
    end endgenerate
    // the top bits
    wire  [3:0]  dh = {d[63], d[47], d[31], d[15]};
    logic        h01;
    logic [3:0]  h2, h3;
    nds_g3d_tcr #(.WW(4), .RW(1), .WA(SB + 2), .RA(SB + 4)) u_h01 (.clk, .we(t_wr && !t_way[1]), .wa({t_way[0], t_s, k}), .wd(dh),
        .ra({t_way[0], t_s, t_b, t_h}), .rd(h01));
    nds_g3d_tch #(.AW(SB + 2)) u_h23 (.clk, .d(dh), .a_we(t_wr && t_way[1]), .a_a({1'b0, t_s, t_wr ? k : t_b}), .a_q(h2),
        .b_we(p_wr), .b_a({1'b1, p_s, p_wr ? k : p_b}), .b_q(h3));
    // the halfword
    logic [1:0] tw_q, th_q, ph_q;
    always_ff @(posedge clk) begin tw_q <= t_way; th_q <= t_h; ph_q <= p_h; end
    always_comb begin
        case ({tw_q, th_q[1]})
            3'b000:  t_q[14:0] = lo[0][0];
            3'b001:  t_q[14:0] = lo[0][1];
            3'b010:  t_q[14:0] = lo[1][0];
            3'b011:  t_q[14:0] = lo[1][1];
            3'b100:  t_q[14:0] = lo[2][0];
            3'b101:  t_q[14:0] = lo[2][1];
            default: t_q[14:0] = 'x;
        endcase
        t_q[15]   = tw_q[1] ? h2[th_q] : h01;
        p_q[14:0] = ph_q[1] ? lo[3][1] : lo[3][0];
        p_q[15]   = h3[ph_q];
    end
endmodule

// one M10K, written WW bits and read RW bits wide (the lowest address reads the lowest bits)
module nds_g3d_tcr #(
    parameter int WW = 10,
    parameter int RW = 5,
    parameter int WA = 10,
    parameter int RA = 11
) (
    input  logic          clk,
    input  logic          we,
    input  logic [WA-1:0] wa,
    input  logic [WW-1:0] wd,
    input  logic [RA-1:0] ra,
    output logic [RW-1:0] rd
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode("DUAL_PORT"), .ram_block_type("M10K"), .intended_device_family("Cyclone V"),
        .width_a(WW), .widthad_a(WA), .numwords_a(1 << WA), .width_b(RW), .widthad_b(RA), .numwords_b(1 << RA),
        .outdata_reg_b("UNREGISTERED"), .address_reg_b("CLOCK0"), .read_during_write_mode_mixed_ports("DONT_CARE"),
        .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
    ) u_ram (.clock0(clk), .wren_a(we), .address_a(wa), .data_a(wd), .address_b(ra), .q_b(rd));
`else
    logic [(1<<(RA-WA))-1:0][RW-1:0] mem [0:(1 << WA)-1];
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= wd;
        // (a word written and read in one clock: not relied on, so not what it held)
        rd <= we && wa == ra[RA-1:RA-WA] ? ~mem[wa][ra[RA-WA-1:0]] : mem[ra[RA-1:RA-WA]][ra[RA-WA-1:0]];
    end
`endif
endmodule

// one M10K of 2^AW words of 4 bits, two ports that write or read
module nds_g3d_tch #(
    parameter int AW = 11
) (
    input  logic          clk,
    input  logic [3:0]    d,
    input  logic          a_we,
    input  logic [AW-1:0] a_a,
    output logic [3:0]    a_q,
    input  logic          b_we,
    input  logic [AW-1:0] b_a,
    output logic [3:0]    b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode("BIDIR_DUAL_PORT"), .ram_block_type("M10K"), .intended_device_family("Cyclone V"),
        .width_a(4), .widthad_a(AW), .numwords_a(1 << AW), .width_b(4), .widthad_b(AW), .numwords_b(1 << AW),
        .outdata_reg_a("UNREGISTERED"), .outdata_reg_b("UNREGISTERED"), .address_reg_b("CLOCK0"), .indata_reg_b("CLOCK0"),
        .wrcontrol_wraddress_reg_b("CLOCK0"), .read_during_write_mode_port_a("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_port_b("NEW_DATA_NO_NBE_READ"), .read_during_write_mode_mixed_ports("DONT_CARE"),
        .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
    ) u_ram (.clock0(clk), .wren_a(a_we), .address_a(a_a), .data_a(d), .q_a(a_q), .wren_b(b_we), .address_b(b_a), .data_b(d), .q_b(b_q));
`else
    logic [3:0] mem [0:(1 << AW)-1];
    always_ff @(posedge clk) begin
        if (a_we) mem[a_a] <= d;
        if (b_we) mem[b_a] <= d;
        a_q <= a_we ? d : mem[a_a];
        b_q <= b_we ? d : mem[b_a];
    end
`endif
endmodule
