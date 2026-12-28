// NDS geometry engine datapath (docs/geometry-engine.md): a scalar
// microcoded engine that runs the GX entries the timing model
// (gpu3d_gxfront) has executed, bit-exact against melonDS's GPU3D.cpp.
// All command state (matrices, stacks, lights, vertices, clip lists,
// polygon state) lives in the register file; the logic is one ALU, one
// multiply-accumulate unit and the divider.
//
// Pipeline, one microinstruction per cycle:
//   I  issue    sequencer; register-file read addresses (base + index
//               register) for ports A and B; write address; index and loop
//               counter operations (control slice A)
//   O  operand  operand selection, ALU -> R, MAC operands, divider start
//               (control slice B)
//   M           R -> register file and outputs; 32x32 product
//   A           64-bit accumulator
// Latencies: tools/gxasm/isa.py (the assembler enforces them).
//
// Register file: 2048 x 32, two copies for two read ports. Layout:
// tools/gxasm/ucode.py.
module gpu3d_gxeng #(
    parameter int EAW = 9,             // gpu3d_gxfront's entry RAM address bits (e_addr, dp, mx)
    // Area/speed trades of the geometry engine, switchable back (docs/geometry-engine.md, "SMALL"):
    // 0: the first version, 1: the smaller one (cycle-equivalent unless a trade states otherwise)
    parameter bit SMALL = 1'b1,
    // The DS's clipper rules R213-R215 (hwref runs 15-21), all on. They were melonDS's (0) from the plan-next section 18
    // relax to geo8; sm64-title and mkds-intro-startline show R215 (red up to 2 of 63 steps high on clipped polygons),
    // and the three cost 0.02 % engine clocks. The microcode keeps both paths (DSR conditions)
    // 1: the DS's strip rule, no vertex sharing after a clipped polygon (hwref runs 15-19, R213); 0: melonDS's
    parameter bit DS_STRIPCLIP = 1'b1,
    // 1: the DS's far plane, a strip polygon reusing two vertices is rejected too (hwref rand3d, R214); 0: melonDS's,
    // which keeps the reused pair as a polygon of 2 vertices
    parameter bit DS_FARREJ = 1'b1,
    // 1: the DS's clipper interpolates red without the colour fill (hwref rules3d clip_col, R215); 0: melonDS's
    parameter bit DS_CLIPRED = 1'b1,
    // 1: the polygon sort in microcode with the sort tables here (so_*; ucode.py USORT, the control store
    // gpu3d_gxrom_us); 0: gpu3d_gxsort beside the engine (ks_*, sort_*)
    parameter bit USORT = 1'b0,
    // 1 (with USORT): the lighting unit gpu3d_gxlight computes NORMAL's colour beside the engine
    // (the control store gpu3d_gxrom_ul); while it works the engine dispatches only LU_SAFE commands
    parameter bit LUNIT = 1'b0,
    // 1: the vertex-finish unit gpu3d_gxvfin (with LUNIT): VPV's final colour, beat words and bounds beside the
    // engine (docs/geometry-engine.md, item D; the control store gpu3d_gxrom_uv)
    parameter int VFIN = 0,          // 2: VFIN-lite (gpu3d_gxvfin BOUNDS = 0; the control store gpu3d_gxrom_uw)
    parameter bit DIV_R4 = 1'b0,        // the divider takes two quotient bits per clock (gpu3d_gxdiv R4)
    parameter bit DIV_P2X = 1'b0,       // with DIV_R4: from one subtractor on clk_2x (gpu3d_gxdiv P2X)
    // 1 (with USORT, LUNIT and VFIN 1): the geometry redesign (docs/geometry-redesign.md): attribute latches, the
    // dispatcher's COLOR / TEXCOORD / vertex commands, the vector MAC, the polygon unit (PU below; the control store
    // gpu3d_gxrom_uf)
    parameter bit FF = 1'b0,
    parameter bit FF_VTX = 1'b0,       // FF: a vertex command is decoded into CurVertex's latch in the DISP clock and goes straight to
    // FU_SHDIV (PAR 3): the finish unit's three divisions per vertex (FZ, FX, FY) one after another on this
    // engine's divider, which the microcode leaves idle while it waits at jc FRUN, instead of on three of its own
    parameter bit FU_SHDIV = 1'b0,
    parameter bit FU_ZSH = 1'b0,
    parameter bit FU_XY1 = 1'b0,       // (FU_ZSH) the finish unit's X and Y on one own divider (gpu3d_gxfu XY1)
    // FU_A4 (PAR 3 with a4): the finish unit's two products a vertex on a4's three DSP blocks (the scalar MAC, idle while
    // the microcode waits at jc FRUN) instead of a 32x9 multiplier of its own (-2 DSP); same clocks
    parameter bit FU_A4 = 1'b1,       // (PAR 3, not FU_SHDIV) the finish unit's X and Y on two own dividers, its Z on this engine's divider
    parameter bit MFIRST = 1'b1,       // SPLIT: matrix commands before the tokens that wait
    parameter bit LCOL = 1'b1,         // SPLIT: a lit vertex's transform beside the lighting unit
    parameter bit LU2X = 1'b1,         // SPLIT, CMX, RF_PUMP: the lighting unit on clk_2x (gpu3d_gxlight2)
    parameter bit LPIPE = 1'b0,        // LU2X, LCOL: NORMALs and their lights overlapped (gpu3d_gxlight3)
    parameter bit LSTATE = 1'b0,       // LPIPE: DIF_AMB, SPE_EMI, LIGHT_VECTOR and LIGHT_COLOR go from the front to the lighting unit
    parameter bit VMM = 1'b0,          // FBS: matrix products on the vector lanes, in place, and mode 2's loads in pairs (gpu3d_gxrom_up3mv)
    parameter bit CLU = 1'b0,          // VMM: the clip in a unit of its own, gpu3d_gxclip (gpu3d_gxrom_up3ml: no clip in microcode)
    parameter bit CLU1 = 1'b0,         // CLU: that unit in less room (gpu3d_gxclip1: one adder and one M10K in place of three adders and two MLABs, no waiting job)
    parameter bit LVO = 1'b0,          // LSTATE: LIGHT_VECTORs overlapped, 12 clocks each for 20 (gpu3d_gxlight3 LVO)
    parameter bit TXW = 1'b0,          // a TEXIMAGE_PARAM token writes three words, not five: 4 clocks for 6 (tools/gxasm/texpw.py)
    parameter bit MTF = 1'b0,          // MPC, LFU: a matrix command and the polygon behind it 9 to 12 clocks shorter: the finish unit's key goes before the collected parameters,
                                       // and the vertex asks for the clip matrix in the command's own DISP (tools/gxasm/mtxclk.py)
    parameter bit DSCNT = 1'b0,        // CLU: RAM_COUNT counts on past the RAMs and the overflow flag comes with the 2,048th polygon (R218)
    parameter bit CULU = 1'b0,         // CLU: the polygons' facing from a unit of its own, beside the microcode (gpu3d_gxcull, gpu3d_gxrom_up3mu)
    parameter bit TGN = 1'b0,         // texture coordinates from the normal (mode 2) by the front's TEXCOORD sequence, not the microcode (needs CMX, FF_TC1)
    parameter bit TG3 = 1'b0,          // texture coordinates from the vertex (mode 3) by the same sequence, before the vertex's transform (needs TGN, CULU, SPLIT)
    parameter bit MXH = 1'b0,          // MXF: ... and while a matrix command runs: a job that slipped in at its end ran before the clip-matrix rebuild, not beside the vertex
    parameter bit MPC = 1'b0,          // MXF: the front collects a matrix command's parameters but the last, beside the last vertex's transform and the polygon jobs
    parameter bit BEGS = 1'b0,         // BEGF: also a BEGIN of a strip or after one, with no vertex left over that no polygon used
    parameter bit MXF = 1'b0,          // SPLIT, CMX: a matrix command at the head, and the clip matrix a vertex behind it needs, before
                                       // the queued tokens (the vertices then transform beside the polygon jobs)
    parameter bit CUP = 1'b1,          // SPLIT: a vertex behind a matrix command waits for CLIPUPD alone, then takes the front's path
    parameter bit FF_TC1 = 1'b0,       // FF: a TEXCOORD in texture mode 1 is taken in the DISP clock (as mode 0) and its
                                       // texture-matrix product runs on lanes 0-1 (rows 4, 5, 6 and 8 = T12) in four steps
                                       // while the dispatcher holds; TexCoords' latch takes the result 7 clocks after
                                       // the pop, as the microcode's handler wrote it (docs/gx-speed-study.md C2)       // FF: a vertex command is decoded into CurVertex's latch in the DISP clock and goes straight to
                                       // the transform (SV1 with PU, else SUBV), without its microcode handler (docs/gx-speed-study.md C1)
    // VC_M10K (SMALL): the outcode unit's x, y, z (u_vc, 2 MLAB LABs in #886) in an M10K read two clocks
    // ahead (the stepper's position two clocks on, from the word in M) into its output register; 0: MLAB
    parameter bit VC_M10K = 1'b1,
    // STK_M10K (SMALL): the return stack (u_stk, 1 MLAB LAB in #886) in an M10K read at the top the next
    // clock has (ssp after this clock's CALL or RET); 0: MLAB
    parameter bit STK_M10K = 1'b1,
    // VOC_M10K: the outcode table u_voc (1 MLAB LAB in #886) in an M10K: the same registered read at xr1
    // (old data on a same-address write, which the MLAB left undefined); 0: MLAB
    parameter bit VOC_M10K = 1'b1,
    // GX_PAR (docs/geometry-engine-par.md "Step order"; with FF): the number of GX_PAR steps, cumulative; N runs the
    // control store gpu3d_gxrom_up<N>. 0: today's engine. 1 VREF: a strip's reused pair are references to the slot
    // groups that hold them instead of copies (the PU's list words for them are SLOT 4 and 5 as COMMIT writes them).
    // 2 TEST: POS_TEST on the vector MAC, POS/VEC_TEST results shadowed for gpu3d_geom (tst_res).
    // 3 FU: the polygon finish unit gpu3d_gxfu (VPORT to the vertex beats; replaces gpu3d_gxvfin)
    parameter bit RF_PUMP = 1'b0,     // one copy with the related 2x clock's intervening write
    // RF_W2 (RF_PUMP with SPLIT; engine31 gap section 5): the front's vertex words (its write queue, fgo) on a second
    // register-file write, port A pumped as port B is (gpu3d_gxrf W2): the front no longer waits for the microcode's or
    // the lighting unit's write slot, and the finish unit not for the front's. Its TEXIMAGE_PARAM words and PARAM
    // collects stay on the first (they can meet the microcode's temporaries). The two writes never meet one word: the
    // microcode writes a slot group's words in a stop (the front drained) or in a job whose groups the front cannot be
    // given, and nothing but the register file reads the vertex words as they are written
    parameter bit RF_W2 = 1'b0,
    // FU_BG (PAR 3, engine31 step 1, docs/plan-next.md §27): the finish unit's phase 1 (header and beats) in the
    // background for a polygon whose list is in the slot groups (gpu3d_gxfu BG); the microcode goes on after the
    // header's reads. Records keep the index of their phase 1 (COMMIT moves NP meanwhile), and the swap waits for it
    parameter bit FU_BG = 1'b0,
    // MS (PAR 3, docs/gx-speed-study.md §9): the clip-matrix rebuild on the vector MAC. Lane r keeps the position matrix's
    // row r in rows 8-11 (snooped from the register-file writes; FF_TC1's T12 moves to row 13) and takes the writes to
    // FF_A_S12 + r into row 12 (Pos[r][3] << 16, which CLIPL writes first when the translation row is beyond 16 bits);
    // while the projection fits (PFIT: its rows 0-2 within 16 bits, its translation row as hi << 16 + lo with both
    // halves within 16 bits, and the position matrix's column 3 within 16 bits unless the translation row is) CLIPUPD
    // runs CLIPL, 20 lane steps with MB the projection's word (control store gpu3d_gxrom_up3m); else MROWS as before
    parameter bit MS = 1'b0,
    // PFM: MS's 16-bit tests take the microcode's write alone (we_m, wa_m, R). No other writer has an address below 0x020
    // (checked; proven the same, sim/gpu3d/gxeng_pfm_eq.sh), and the tests behind the write port's whole data mux were its slowest reader (#4375: f_p2 -> pfit -0.194 ns)
    parameter bit PFM = 1'b0,
    parameter bit TSP = 1'b0,          // timing only: CurVertex's latches from the microcode's own write, the one those words have; gpu3d_gxfin TSP
    parameter bit TSP3 = 1'b0,         // timing only: gpu3d_gxfin TSP3
    parameter bit TSP2 = 1'b0,         // timing only: the freed groups from a register, the lighting unit's normal without its start, the finish unit's first rows' select a clock early
    // SPLIT (PAR 3 with PU, C1, C2, LUNIT; engine31 step 2, docs/plan-next.md §27): a hardwired vertex front beside the
    // microcode. The front pops COLOR, TEXCOORD (modes 0, 1), NORMAL (the lighting unit), the vertex commands of separate
    // polygons, END and NOP itself; it transforms a vertex on the lanes (lane 0' its own), writes its group through a
    // write queue in free write slots, and hands completed polygons to the microcode as tokens, in order with
    // TEXIMAGE_PARAM and PLTT_BASE (tokens too). Its groups alternate between two sets of four (0-3, 4-7), a set reused
    // once the microcode's job for its polygon has ended. Everything else (matrices, lights, tests, BEGIN, strips, a
    // vertex needing CLIPUPD or texture mode 3, ...) stops the front; the microcode pops it once the front and the
    // token queue are drained. The microcode's DISP takes tokens first: a polygon goes to SUBP with X1..X3 from it
    parameter bit SPLIT = 1'b0,
    // PU_CM (SPLIT with MS; engine31 gap roadmap step 2, the commit in the polygon unit): COMMIT is one instruction (out
    // NPNV with xsh 1, control store gpu3d_gxrom_up3mc) and the polygon unit counts the polygon and its vertices
    // (NumPolygons, NumVertices: np_r, nv_r) and chooses the next strip polygon's reused pair (LSREUSE, SLOT 4/5: lr,
    // r45) from its snoops of LA, LN, CS and POOL, at the instruction's stage O; the overflow tests and the swap read NP
    // and NV + LN from it. 0: COMMIT in microcode (gpu3d_gxrom_up3m). SPLIT 0 and MS 0 ignore it
    parameter bit PU_CM = 1'b1,
    // BEGF (SPLIT with PU_CM and the clk_2x lighting unit; geo-speed 2026-12-19): a BEGIN of separate triangles or quads, after
    // separate polygons and with no polygon open, is the front's: it sets the polygon unit's mode, gives the lighting unit the
    // light mask (POLYGON_ATTR's bits 0-3 as the front popped them), and queues a token whose handler (39, BEGT) writes CATTR and
    // TRA in order with the polygon jobs; each job keeps its own quad flag (from its token). Any other BEGIN stops the front, as
    // before. 0: every BEGIN stops the front
    parameter bit BEGF = 1'b0,
    // EPV (VFU with SPLIT and RF_W2, the up3mc image; geo-speed 2026-12-19): the finish unit's phase 0 per vertex, early
    // (gpu3d_gxfu EP): as the front writes a vertex's last word its group waits for an early run, which the unit makes
    // whenever no phase 0 is asked for (beside a phase 1 whose list does not hold the group), from its own copy of the
    // vertex words (the second write port's), on a multiplier and a Z divider of its own (no FU_A4, no FU_ZSH), its words
    // on either write port (the front's vertex words keep the second first); a polygon's phase 0 then reads such a vertex
    // as a reused one. 0: phase 0 at the polygon's VPORT
    parameter bit EPV = 1'b0,
    // FBS (VFU with FU_BG and PU_CM's split; geo-speed 2026-12-22): the finish unit's words live in its beat store alone, not
    // in the register file (gpu3d_gxfu FBS): it never waits for a write port. Its own image, gpu3d_gxrom_up3mf (ucode.py FBS)
    parameter bit FBS = 1'b0,
    // LFU (FBS with EPV; room 2026-12-22): the finish unit with a vertex store of its own in place of gpu3d_gxfu (gpu3d_gxfin: two
    // M10K, one DSP, three divider rows). It takes the vertex words from the second write port's pins, so the lighting unit's
    // CURCOL words, which nothing reads with FF, no longer go there, and the front's words yield to the microcode's group words.
    // Its images are the others' with VIEWPORT's words as the unit takes them (vp0, vp3 + vp5, vp4, -vp5; ucode.py GX_LFU)
    parameter bit LFU = 1'b0,
    // LHLD (LFU; NALU has it always): the finish unit keeps the front's vertex words back for a running phase 1 from the second job behind it on,
    // not from the first (gpu3d_gxfin HLD2)
    parameter bit LHLD = 1'b0,
    // FWT (MPC or LSTATE, with RF_W2; #4435 f_w -> f_wd -0.099 ns, #4422 -0.683, #4394 -0.354): the front's word register without its late
    // enable, and the wait for the outcode unit from registers of its own instead of the second write port's address; the same clocks
    parameter bit FWT = 1'b0,
    // RFA2 (RF_W2; #4435 mid_a -> the register file's RAM -0.251 ns, #4420 -0.348): port A's select and address a second time for bits 20-31
    parameter bit RFA2 = 1'b0,
    // LFP (SPLIT, LSTATE, TGX; #4437 the entry RAM -> the lighting unit's busy, nr, nfl, start_j -0.679 ns): the pops of a NORMAL, a LIGHT_VECTOR and
    // a material from what the front waits for with each (go_*) and the head's kind, not from e_pop: the microcode never pops one. The same clocks
    parameter bit LFP = 1'b0,
    // C0R (DSA; #4437 hc -> a chain RAM's address -0.427 ns): a chain's start by the front or the texture sequence is in a register of its own,
    // and so is the sequence's first step, both set a clock ahead with hc and tx_k. The same clocks
    parameter bit C0R = 1'b0,
    // HC0R (SPLIT, TVX): "no vertex in transform" in a register, set with hc and t3_w: it opens nearly every pop of the front (#4420 hc -> the
    // group's busy -1.337 ns, -> vp0 -1.223, -> pc_i -0.289). The same clocks
    parameter bit HC0R = 1'b0,
    // VPE (PU): VTX_16's first word loads while the count is 0, not with the pop (the same fit's vp0): its one reader is the clock behind the pop of
    // the command's last word, and the word that is popped at count 0 is the last one loaded. The same clocks
    parameter bit VPE = 1'b0,
    // LTM: gpu3d_gxlight3's LTM (#4437 sl -> rm 0.100 ns, -> mdc, msc, mac 0.6)
    parameter bit LTM = 1'b0,
    // CWN: gpu3d_gxclip1's CWN (#4438 om -> the token queue's address, -1.043 ns)
    parameter bit CWN = 1'b0,
    // CWR: gpu3d_gxclip1's CWR (the divider's busy flag -> the clip unit's next write), with CWN
    parameter bit CWR = 1'b0,
    // PWS (#4444 the finish unit's dvb -> pw_d -0.829 ns, 31 ends, -> pw_a -0.093; #4442 om -> pw_d -0.729): which word the first write's register
    // takes comes from who waits; whether it may go (the microcode's write, the clip unit's) is pw_w's alone. The same clocks
    parameter bit PWS = 1'b0,
    // APA (#4438 the microcode ROM -> f_pa, pa67, 0.483 ns to spare): POLYGON_ATTR's bits are taken while it is the head, not at its pop. Only a
    // BEGIN's pop reads them, and that is a later head. The same clocks at every reader
    parameter bit APA = 1'b0,
    // FDIV (LFU): no divider of the engine's own: the microcode's divisions (the clip's, LIGHT_VECTOR's) and the clip unit's take the finish
    // unit's three rows between two vertices, 11 clocks for the 32 quotient bits (LFU's images ask for the divider before they use it)
    parameter bit FDIV = 1'b0,
    // M32 (the whole engine: VMM CLU CULU TG3, with LFU and FDIV): the four lanes take 32-bit words on both sides. With v = vh 2^27 + vl
    // and w = wh 2^27 + wl (vl, wl unsigned) the product modulo 2^44 is vl wl + (((vh wl + vl wh) mod 2^17) << 27): a 27x27 block and
    // a sum of two 18x18 a lane, each with its accumulator, the eight blocks the lanes had. So every matrix command and the clip matrix
    // run on the lanes whatever their words are: no scalar forms beside them and no flags of what fits 16 bits; lane 0's blocks serve
    // the microcode as well, and the scalar MAC keeps the clip unit's, BOX_TEST's and VEC_TEST's products. Its own image, up3mx
    parameter bit M32 = 1'b0,
    parameter bit CUL1 = 1'b0,         // CULU, TG3 (every position word is the front's): the cull unit on one multiplier (gpu3d_gxcull1: 3 DSP blocks and most of its ALMs less, 3 M10K more; the verdict 36 clocks after a polygon's last word, not 17; exact, 110 clocks, with a word past 25 bits)
    // NALU (M32, CUL1): the microcode's ALU cut down to what is left to it: addresses, counts, bytes and flags of 17 bits in one adder with
    // four operations, wider words only copied (from port A, a lane's sum or P); no shifter, no flags (conditions are single bits), no scalar
    // products (the multiplier is the clip unit's alone, two blocks), no immediate table. Its own image, up3my (tools/gxasm/narrow.py)
    parameter bit NALU = 1'b0,
    // DSA (NALU): a lane sum's four products stand one behind the other in a chain of DSP blocks, each adding its own to the sum it gets from
    // the block before (gpu3d_lchain). Block k keeps factor k for four clocks and takes a word of its own RAM a clock, result by result, so
    // the results leave the last block one a clock, in the clocks the lanes' sums were read one after the other: no select between four
    // lanes, no registers for sums that wait. The last block alone serves the steps of a single lane. Its own image, up3mz (narrow.py -dsa)
    parameter bit DSA = 1'b0,
    parameter int PAR = 0
) (
    input  logic         clk,
    input  logic         clk_2x,        // DIV_P2X: 2 x clk, rising with it
    input  logic         rst,
    // entries
    output logic [EAW-1:0] e_addr,
    input  logic [39:0]  e_data,
    input  logic [EAW-1:0] mx,
    input  logic         e_avail,       // gpu3d_gxfront: an entry the model executed is ready (dp != mx, or SPILL's)
    output logic         e_pop,         // the engine pops an entry this clock (gpu3d_gxfront SPILL counts it)
    input  logic         e_more,        // gpu3d_gxfront: entries the model executed are not all popped (idle needs none)
    output logic [EAW-1:0] dp,
    input  logic [23:0]  zerodot,
    input  logic         zdw,           // LFU: DISP_1DOT_DEPTH is written
    input  logic         swap_go,       // VBlank with a flush pending
    output logic         swap_ack,
    // polygon outcomes to the timing model
    output logic         oc_valid,
    output logic         oc_rej,
    output logic         oc_quad,
    // GXSTAT, RAM counts, DISP3DCNT overflow
    output logic         boxres,
    output logic         test_done,     // a test command's results are in
    output logic [11:0]  npoly,
    output logic [12:0]  nvert,
    output logic [11:0]  ncp,            // RAM_COUNT: npoly, nvert, or with DSCNT every committed polygon's
    output logic [12:0]  ncv,
    output logic         ovf_set,
    // register-file-backed reads (clip/vector matrix, test results)
    input  logic         mrd_req,
    input  logic [10:0]  mrd_sel,
    output logic         mrd_ack,
    output logic [31:0]  mrd_data,      // R: the result in the clock mrd_cap is high (gpu3d_geom captures it)
    output logic         mrd_cap,
    input  logic [2:0]   tst_ra,        // GX_PAR TEST: the POS_TEST / VEC_TEST result word (POSTEST + tst_ra) to read
    output logic [31:0]  tst_q,         //   as written (combinational: an MLAB)
    // polygon records: header beat then vertex beats (gpu3d_raster ps_* format)
    output logic         po_valid,
    input  logic         po_ready,
    input  logic         s_draw,        // the polygon store draws a frame from its on-chip lists: a swap's sort output waits
    output logic         po_type,       // 0 header, 1 vertex
    output logic [127:0] po_data,
    output logic [10:0]  po_index,
    output logic         po_wv,         // the output word po_wk (0..3 of po_data) is written with po_wd
    output logic [1:0]   po_wk,
    output logic [31:0]  po_wd,
    // sort keys and start
    output logic         ks_we,
    output logic [10:0]  ks_idx,
    output logic [16:0]  ks_key,        // {translucent, ybot, ytop}
    output logic         sort_go,
    output logic         sort_manual,
    output logic [11:0]  sort_n,
    input  logic         sort_busy,
    // USORT: the sorted order, as gpu3d_gxsort's
    output logic         so_we,
    output logic [10:0]  so_pos,
    output logic [10:0]  so_idx,
    output logic         so_done,
    // test bench
    output logic [10:0]  dbg_upc,
    output logic         idle           // waiting for an entry, nothing in flight
);
    import gpu3d_gxu_pkg::*;

    // ------------------------------------------------------------------
    // control store
    // ------------------------------------------------------------------
    logic [10:0]     upc, upc_n;
    // upc + 1, once: the fall-through of upc_n and the return address a CALL pushes were two adders (Quartus
    // does not merge them: room review 2026-12-19, the post-map duplicate census)
    wire  [10:0]     upc_p1;
    logic [A_W-1:0]  ua;
    logic [B_W-1:0]  ub;
    // slice B is read one cycle early and registered: the operand stage gets
    // its fields from flip-flops (the same cycle as reading it at upc); SMALL:
    // that register is the M10K's output register (gpu3d_gxrom B2)
    logic [B_W-1:0]  ub_q, ub_p;
    // slice B stores its immediate, with its mode applied, as an index (B_IMI) into the image's table of
    // distinct 32-bit operands (tools/gxasm emit, which checks every word): the control store reads the
    // table, an M10K ROM, at ub_n's index, so t_imm is ub's operand (the mode mux and a register gone)
    logic [B_IMI_W-1:0] imi_n;
    logic [IMX_W-1:0]   t_imm;
    // DICT (FF, SMALL, STK_M10K; docs/space-gxdict.md): the control store as an index ROM plus dictionaries
    // (gpu3d_gxrom_ufd: index 4 + dictionaries 8 + 1 M10K for A 14 + B 7; the fields grouped by how they vary together,
    // not by slice: docs/geom-area-2.md; DX_W must be the image's, tools/gxasm checks it). dx_n, the indices of the word at upc_n, is selected
    // as upc_n is (below): dx_s is the index ROM's (read at upc_n: the indices of the word at upc + 1),
    // dx_t the A word's target's, dx_k the return stack's, dx_h DISP handler e_hidx's, k_* the fixed entry
    // points'; a hold (the DISP stays) reads nothing: dre 0 keeps the dictionaries' current word, so no copy of its
    // indices is kept. The dictionaries are read at the old ROM's clock: ua, ub_q, ub_p and t_imm are
    // gpu3d_gxrom_uf's at every clock
    localparam bit DICT = FF && SMALL && STK_M10K;
    localparam bit PAR_ON = FF && PAR != 0;
    localparam bit VREF = PAR_ON && PAR >= 1;
    localparam bit PTEST = PAR_ON && PAR >= 2;
    localparam bit VFU = PAR_ON && PAR >= 3;
    localparam bit FUA4 = VFU && FU_A4 && SMALL && FF && LUNIT && !EPV;   // (a4's condition, below; EPV: the unit's own multiplier)
    localparam bit MSX = VFU && PAR == 3 && MS;                    // MS: its control store and lanes (PAR 3 only)
    // D5 (docs/geom-area-2.md): MS's image gpu3d_gxrom_up3md in three dictionaries (12 M10K where two took 14, 26 index
    // bits); the other images keep two. tools/gxasm checks each image's width against its line here
    localparam int DXW_UP3M = 26;
    localparam int DXW_UP3MC = 25;      // (PU_CM's image, the same groups)
    localparam int DXW_DEF = 18;
    localparam bit CMX = PU_CM && MSX && SPLIT && FF && LUNIT && RF_PUMP && RF_W2;      // PU_CM: the commit in the polygon unit (the split only)
    localparam bit FBSX = FBS && CMX && FU_BG;
    localparam int DXW_UP3MF = 25;      // (FBS's image, the same groups)
    localparam bit LFX = LFU && FBSX && EPV;
    localparam int DXW_UP3MFN = 25;     // (LFU's image, the same groups)
    localparam bit VMX = VMM && FBSX;
    localparam int DXW_UP3MV = 27;      // (VMM's image, the same groups)
    localparam bit CLX = CLU && VMX;
    localparam bit DSCX = DSCNT && CLX;
    // the clip unit's images (up3ml, up3mu) never select R as Y or as MB, nor LCR and the DS-rule condition (counted over all 2,048 words;
    // up3mc does): those legs are left out with them. The check below reports a word that selects one
    localparam bit RLEG = !CLX;
    localparam bit CUX  = CULU && CLX;
    localparam bit TGX  = TGN && CMX && FF_TC1;
    localparam bit TVX  = TG3 && TGX && CUX && CUP;
    localparam int DXW_UP3ML = 25;      // (CLU's image, the same groups)
    localparam int DXW_UP3MU = 25;      // (CULU's image, the same groups)
    // TG3's image has no vertex path (no handler, transform, polygon step or cull): the words its entries reach, equal ones once, in
    // 1,024 addresses (tools/gxasm compact, proved there word by word), in 6 M10K instead of 11
    localparam int DXW_UP3MT = 20;
    localparam int DXW_UP3MTN = 20;     // (LFU's words in it, the same groups)
`ifdef GXENG_TG3_UP3MU
    localparam bit TVI = 1'b0;                                               // (a test: TG3 with the cull unit's image)
`else
    localparam bit TVI = TVX;
`endif
    // (its VIEWPORT words are in two images so far, step A's and the whole engine's with TG3: the others' would be read as the old
    // unit's. A wrong combination stops the build)
    localparam bit LFU_BAD = LFU && (!LFX || (VMM || CLU || CULU || TG3) && !TVI);
`ifdef ALTERA_RESERVED_QIS
    generate if (LFU_BAD) begin : g_lfu_bad gpu3d_gxeng_LFU_needs_EPV_FBS_and_VMM_CLU_CULU_TG3_all_or_none u_stop (); end endgenerate
`else
    initial if (LFU_BAD) $fatal(1, "gpu3d_gxeng LFU: needs EPV and FBS, and VMM, CLU, CULU and TG3 all on or all off");
`endif
    localparam bit FDX = FDIV && LFX;
    localparam bit M3X = M32 && TVI && FDX;
    localparam int DXW_UP3MX = 20;      // (its image, TG3's groups)
    localparam int DXW_UP3MY = 20;      // (NALU's image: narrow.py)
    localparam int DXW_UP3MZ = 20;      // (DSA's: narrow.py -dsa)
    localparam bit M32_BAD = M32 && !M3X;
`ifdef ALTERA_RESERVED_QIS
    generate if (M32_BAD) begin : g_m32_bad gpu3d_gxeng_M32_needs_VMM_CLU_CULU_TG3_LFU_FDIV u_stop (); end endgenerate
`else
    initial if (M32_BAD) $fatal(1, "gpu3d_gxeng M32: needs VMM, CLU, CULU, TG3, LFU and FDIV");
`endif
    localparam bit CUL1_BAD = CUL1 && !TVX;
`ifdef ALTERA_RESERVED_QIS
    generate if (CUL1_BAD) begin : g_cul1_bad gpu3d_gxeng_CUL1_needs_CULU_TG3 u_stop (); end endgenerate
`else
    initial if (CUL1_BAD) $fatal(1, "gpu3d_gxeng CUL1: needs CULU and TG3");
`endif
    localparam bit NX = NALU && M3X && CUL1 && DICT;
    localparam bit NALU_BAD = NALU && !NX;
`ifdef ALTERA_RESERVED_QIS
    generate if (NALU_BAD) begin : g_nalu_bad gpu3d_gxeng_NALU_needs_M32_CUL1 u_stop (); end endgenerate
`else
    initial if (NALU_BAD) $fatal(1, "gpu3d_gxeng NALU: needs M32 and CUL1");
`endif
    localparam bit DSX = DSA && NX;
    localparam bit DSA_BAD = DSA && !DSX;
`ifdef ALTERA_RESERVED_QIS
    generate if (DSA_BAD) begin : g_dsa_bad gpu3d_gxeng_DSA_needs_NALU u_stop (); end endgenerate
`else
    initial if (DSA_BAD) $fatal(1, "gpu3d_gxeng DSA: needs NALU");
`endif
    // NALU's word: slice N, and the fields it shares with slice B (the lanes' step, the select of a lane's sum or of a sort-table operation, the
    // output) as a slice-B word whose operand fields are 0, for everything below that reads them there
    logic [N_W-1:0]  nw_q, nw_p;        // in stage O, and the next clock's
    function automatic [B_W-1:0] n2b(input [N_W-1:0] n);
        n2b = '0;
        n2b[B_ACC_LO +: B_ACC_W] = n[N_ACC_LO +: N_ACC_W];
        n2b[B_MB_LO  +: B_MB_W]  = n[N_MB_LO] ? B_MB_W'(MB_MB3) : B_MB_W'(MB_QB);
        n2b[B_XSH_LO +: B_XSH_W] = n[N_XSH_LO +: N_XSH_W];
        n2b[B_OUT_LO +: B_OUT_W] = n[N_OUT_LO +: N_OUT_W];
    endfunction
    wire [1:0]  n_xl = nw_q[N_XL_LO +: N_XL_W], n_md = nw_q[N_MD_LO +: N_MD_W], n_uh = nw_q[N_UH_LO +: N_UH_W];
    wire [3:0]  n_ps = nw_q[N_PS_LO +: N_PS_W];
    wire [16:0] n_y  = nw_q[N_Y_LO +: N_Y_W];
    localparam bit MDV = !TVI;                                               // (the whole engine's image with TG3 divides nothing: the clip unit does)
`ifdef GX_UPC1_MUT
    assign upc_p1 = upc + 11'd2;                                             // (mutant)
`else
    assign upc_p1 = TVI ? {1'b0, upc[9:0] + 10'd1} : upc + 11'd1;            // (TG3's image: 1,024 words)
`endif
    localparam logic [10:0] RESET   = TVI ? TV_A_RESET  : 11'd40;            // the entries (ucode.py): reset,
    localparam logic [10:0] DPARAM  = TVI ? TV_A_DPARAM : 11'd38;            // a plain DISP,
    localparam logic [10:0] A_SUBPC = TVI ? TV_A_SUBPC  : PU_A_SUBPC;        // a polygon token's job
    localparam logic [10:0] A_SUBPR = TVI ? TV_A_SUBPR  : PU_A_SUBP + 11'd1; // and its return,
    function automatic [10:0] h_at(input [5:0] h);                           // a handler's
        h_at = TVI ? tv_h(h) : {5'd0, h};
    endfunction
    localparam int DX_W = DSX ? DXW_UP3MZ : NX ? DXW_UP3MY : M3X ? DXW_UP3MX : TVI ? (LFX ? DXW_UP3MTN : DXW_UP3MT) : CUX ? DXW_UP3MU : CLX ? DXW_UP3ML : VMX ? DXW_UP3MV : LFX ? DXW_UP3MFN : FBSX ? DXW_UP3MF : CMX ? DXW_UP3MC : MSX ? DXW_UP3M : DXW_DEF;
    wire [DX_W-1:0] dx_n;
    wire dre;                           // the dictionaries read at dx_n (0: a hold, they keep the current word)
    logic [DX_W-1:0] dx_s, dx_t, dx_k, dx_h, k_reset, k_dparam, k_subv, k_sv1, k_subp, k_subpc, k_subpr;
    logic stp_jf;                       // SPLIT: a polygon token's DISP (it enters the job at SUBPC, pushing SUBP + 1)
    logic [5:0] h_in;                   // the handler index the dictionaries look up (SPLIT: a state token's, while one waits)
    generate if (DICT && PAR_ON) begin : g_romdp
        // the GX_PAR images, one per step count (ucode.py PAR_MAX)
        if (PAR == 1) begin : g_p1
            gpu3d_gxrom_up1d #(.B2(SMALL)) u_rom (.clk, .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                  .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                  .h(e_data[37:32]), .h_dx(dx_h), .k_reset, .k_dparam, .k_subv, .k_sv1, .k_subp(), .k_subpc(), .k_subpr());
        end else if (PAR == 2) begin : g_p2
            gpu3d_gxrom_up2d #(.B2(SMALL)) u_rom (.clk, .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                  .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                  .h(e_data[37:32]), .h_dx(dx_h), .k_reset, .k_dparam, .k_subv, .k_sv1, .k_subp(), .k_subpc(), .k_subpr());
        end else if (TVI) begin : g_p3mt
            if (DSX) begin : g_z
            gpu3d_gxrom_up3mzd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n[9:0]), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(nw_q), .b_p(nw_p),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam),
                                                    .k_subpr(k_subpr), .k_subpc(k_subpc));
            assign ub_q = n2b(nw_q); assign ub_p = n2b(nw_p); assign t_imm = '0;
            end else if (NX) begin : g_y
            gpu3d_gxrom_up3myd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n[9:0]), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(nw_q), .b_p(nw_p),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam),
                                                    .k_subpr(k_subpr), .k_subpc(k_subpc));
            assign ub_q = n2b(nw_q); assign ub_p = n2b(nw_p); assign t_imm = '0;
            end else if (M3X) begin : g_x
            gpu3d_gxrom_up3mxd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n[9:0]), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam),
                                                    .k_subpr(k_subpr), .k_subpc(k_subpc));
            end else if (LFX) begin : g_n
            gpu3d_gxrom_up3mtnd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n[9:0]), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam),
                                                    .k_subpr(k_subpr), .k_subpc(k_subpc));
            end else begin : g_o
            gpu3d_gxrom_up3mtd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n[9:0]), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam),
                                                    .k_subpr(k_subpr), .k_subpc(k_subpc));
            end
            assign {k_subv, k_sv1, k_subp} = '0;
`ifndef SYNTHESIS
            // synthesis translate_off
            // the image alone knows the handlers in TV_HS: a DISP to another, or a vertex left to the microcode, has no words here
            always_ff @(posedge clk) if (!rst && (s_v || (s_h || s_th) && !TV_HS[s_th ? tk_hidx : e_hidx]))
                $error("gpu3d_gxeng TG3: a DISP to handler %0d (token %b), which the image does not have", s_th ? tk_hidx : e_hidx, s_th);
            // the words themselves (gpu3d_gxrom_up3mt) beside the dictionaries: every output equal at every clock after the first reset
            // (NALU's words exist in dictionaries alone: narrow.py checks those against the program)
            if (!NX) begin : g_twin
            logic [A_W-1:0] o_ua; logic [B_W-1:0] o_ubq, o_ubp; logic [IMX_W-1:0] o_timm; logic o_seen = 1'b0;
            if (M3X) begin : g_nx
            gpu3d_gxrom_up3mx #(.B2(SMALL)) u_old (.clk(clk), .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                                  .t_idx(imi_n), .t_imm(o_timm));
            end else if (LFX) begin : g_no
            gpu3d_gxrom_up3mtn #(.B2(SMALL)) u_old (.clk(clk), .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                                  .t_idx(imi_n), .t_imm(o_timm));
            end else begin : g_oo
            gpu3d_gxrom_up3mt #(.B2(SMALL)) u_old (.clk(clk), .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                                  .t_idx(imi_n), .t_imm(o_timm));
            end
            always_ff @(posedge clk) begin
                if (rst) o_seen <= 1'b1;
                if (o_seen && (ua != o_ua || ub_q != o_ubq || ub_p != o_ubp || t_imm != o_timm))
                    $error("gpu3d_gxeng DICT: upc %03x: ua %018x/%018x ub_q %09x/%09x ub_p %09x/%09x t_imm %08x/%08x",
                           upc, ua, o_ua, ub_q, o_ubq, ub_p, o_ubp, t_imm, o_timm);
            end
            end
            // synthesis translate_on
`endif
        end else if (CUX) begin : g_p3mu
            gpu3d_gxrom_up3mud #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end else if (CLX) begin : g_p3ml
            gpu3d_gxrom_up3mld #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end else if (VMX) begin : g_p3mv
            gpu3d_gxrom_up3mvd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end else if (LFX) begin : g_p3mfn
            gpu3d_gxrom_up3mfnd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end else if (FBSX) begin : g_p3mf
            gpu3d_gxrom_up3mfd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end else if (CMX) begin : g_p3mc
            gpu3d_gxrom_up3mcd #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                    .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                    .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                    .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
`ifndef SYNTHESIS
            // synthesis translate_off
            // D5: the old control store (the plain up3m ROM) beside the three dictionaries: every output equal at
            // every clock after the first reset (as g_romd's check)
            logic [A_W-1:0] o_ua; logic [B_W-1:0] o_ubq, o_ubp; logic [IMX_W-1:0] o_timm; logic o_seen = 1'b0;
            gpu3d_gxrom_up3mc #(.B2(SMALL)) u_old (.clk(clk), .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                                  .t_idx(imi_n), .t_imm(o_timm));
            always_ff @(posedge clk) begin
                if (rst) o_seen <= 1'b1;
                if (o_seen && (ua != o_ua || ub_q != o_ubq || ub_p != o_ubp || t_imm != o_timm))
                    $error("gpu3d_gxeng DICT: upc %03x: ua %018x/%018x ub_q %09x/%09x ub_p %09x/%09x t_imm %08x/%08x",
                           upc, ua, o_ua, ub_q, o_ubq, ub_p, o_ubp, t_imm, o_timm);
            end
            // synthesis translate_on
`endif
        end else if (MSX) begin : g_p3m
            gpu3d_gxrom_up3md #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                   .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                   .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                   .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
`ifndef SYNTHESIS
            // synthesis translate_off
            // D5: the old control store (the plain up3m ROM) beside the three dictionaries: every output equal at
            // every clock after the first reset (as g_romd's check)
            logic [A_W-1:0] o_ua; logic [B_W-1:0] o_ubq, o_ubp; logic [IMX_W-1:0] o_timm; logic o_seen = 1'b0;
            gpu3d_gxrom_up3m #(.B2(SMALL)) u_old (.clk(clk), .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                                  .t_idx(imi_n), .t_imm(o_timm));
            always_ff @(posedge clk) begin
                if (rst) o_seen <= 1'b1;
                if (o_seen && (ua != o_ua || ub_q != o_ubq || ub_p != o_ubp || t_imm != o_timm))
                    $error("gpu3d_gxeng DICT: upc %03x: ua %018x/%018x ub_q %09x/%09x ub_p %09x/%09x t_imm %08x/%08x",
                           upc, ua, o_ua, ub_q, o_ubq, ub_p, o_ubp, t_imm, o_timm);
            end
            // synthesis translate_on
`endif
        end else begin : g_p3
            gpu3d_gxrom_up3d #(.B2(SMALL)) u_rom (.clk(clk), .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                                  .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                                  .h(h_in), .h_dx(dx_h), .k_reset(k_reset), .k_dparam(k_dparam), .k_subv(k_subv), .k_sv1(k_sv1),
                                                  .k_subp(k_subp), .k_subpc(k_subpc), .k_subpr(k_subpr));
        end
    end else if (DICT) begin : g_romd
        gpu3d_gxrom_ufd #(.B2(SMALL)) u_rom (.clk, .s_addr(upc_n), .s_dx(dx_s), .dx(dx_n), .dre, .a_q(ua), .a_tdx(dx_t),
                                             .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm),
                                             .h(e_data[37:32]), .h_dx(dx_h), .k_reset, .k_dparam, .k_subv, .k_sv1, .k_subp(), .k_subpc(), .k_subpr());
`ifndef SYNTHESIS
        // synthesis translate_off
        // the old control store beside it: every output equal at every clock after the first reset
        logic [A_W-1:0] o_ua; logic [B_W-1:0] o_ubq, o_ubp; logic [IMX_W-1:0] o_timm; logic o_seen = 1'b0;
        gpu3d_gxrom_uf #(.B2(SMALL)) u_old (.clk, .a_addr(upc_n), .a_q(o_ua), .b_addr(upc_n), .b_q(o_ubq), .b_p(o_ubp),
                                            .t_idx(imi_n), .t_imm(o_timm));
        always_ff @(posedge clk) begin
            if (rst) o_seen <= 1'b1;
            if (o_seen && (ua != o_ua || ub_q != o_ubq || ub_p != o_ubp || t_imm != o_timm))
                $error("gpu3d_gxeng DICT: upc %03x: ua %018x/%018x ub_q %09x/%09x ub_p %09x/%09x t_imm %08x/%08x",
                       upc, ua, o_ua, ub_q, o_ubq, ub_p, o_ubp, t_imm, o_timm);
        end
        // synthesis translate_on
`endif
    end else if (PAR_ON && PAR == 1) begin : g_romp1
        gpu3d_gxrom_up1 #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && PAR == 2) begin : g_romp2
        gpu3d_gxrom_up2 #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && M3X) begin : g_romp3mx
        gpu3d_gxrom_up3mx #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && TVI && LFX) begin : g_romp3mtn
        gpu3d_gxrom_up3mtn #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && TVI) begin : g_romp3mt
        gpu3d_gxrom_up3mt #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && CUX) begin : g_romp3mu
        gpu3d_gxrom_up3mu #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && CLX) begin : g_romp3ml
        gpu3d_gxrom_up3ml #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && VMX) begin : g_romp3mv
        gpu3d_gxrom_up3mv #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && LFX) begin : g_romp3mfn
        gpu3d_gxrom_up3mfn #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && FBSX) begin : g_romp3mf
        gpu3d_gxrom_up3mf #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && CMX) begin : g_romp3mc
        gpu3d_gxrom_up3mc #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON && MSX) begin : g_romp3m
        gpu3d_gxrom_up3m #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (PAR_ON) begin : g_romp3
        gpu3d_gxrom_up3 #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (FF) begin : g_romf
        gpu3d_gxrom_uf #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (VFIN == 2) begin : g_romw
        gpu3d_gxrom_uw #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (VFIN != 0) begin : g_romv
        gpu3d_gxrom_uv #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (LUNIT) begin : g_roml
        gpu3d_gxrom_ul #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else if (USORT) begin : g_romu
        gpu3d_gxrom_us #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end else begin : g_rom
        gpu3d_gxrom #(.B2(SMALL)) u_rom (.clk, .a_addr(upc_n), .a_q(ua), .b_addr(upc_n), .b_q(ub_q), .b_p(ub_p), .t_idx(imi_n), .t_imm(t_imm));
    end endgenerate
    generate if (!NX) begin : g_non
        assign nw_q = '0; assign nw_p = '0;
    end endgenerate
    generate if (!DICT) begin : g_nodict
        assign {dx_s, dx_t, dx_h, k_reset, k_dparam, k_subv, k_sv1} = '0;
    end endgenerate
    // ub_n: the word ub takes at the next clock (the operand-stage decodes below are registered from it)
    wire [B_W-1:0] ub_n = SMALL ? ub_p : ub_q;
    assign imi_n = B_IMI_W'((ub_n >> B_IMI_LO) & ((B_W'(1) << B_IMI_W) - 1));
    generate if (SMALL) begin : g_ub
        assign ub = ub_q;
    end else begin : g_ubr
        always_ff @(posedge clk) ub <= ub_q;
    end endgenerate
    assign dbg_upc = upc;

    function automatic [31:0] fa(input [A_W-1:0] w, input int lo, input int wd);
        fa = 32'((w >> lo) & ((64'd1 << wd) - 1));
    endfunction
    function automatic [31:0] fb(input [B_W-1:0] w, input int lo, input int wd);
        fb = 32'((w >> lo) & ((64'd1 << wd) - 1));
    endfunction

    wire [2:0]  a_nx   = fa(ua, A_NX_LO, A_NX_W);
    wire [10:0] a_tgt  = fa(ua, A_TGT_LO, A_TGT_W);
    wire [4:0]  a_cond = fa(ua, A_COND_LO, A_COND_W);
    wire [10:0] a_ra   = fa(ua, A_RA_LO, A_RA_W);
    wire [1:0]  a_rax  = fa(ua, A_RAX_LO, A_RAX_W);
    wire [10:0] a_rb   = fa(ua, A_RB_LO, A_RB_W);
    wire [1:0]  a_rbx  = fa(ua, A_RBX_LO, A_RBX_W);
    wire [10:0] a_wa   = fa(ua, A_WA_LO, A_WA_W);
    wire [1:0]  a_wx   = fa(ua, A_WX_LO, A_WX_W);
    wire        a_we   = fa(ua, A_WE_LO, A_WE_W);
    wire [2:0]  a_xop  = fa(ua, A_XOP_LO, A_XOP_W);
    wire [7:0]  a_xarg = fa(ua, A_XARG_LO, A_XARG_W);

    wire [3:0]  b_xs   = fb(ub, B_XS_LO, B_XS_W);
    wire [1:0]  b_ys   = fb(ub, B_YS_LO, B_YS_W);
    wire [4:0]  b_aop  = fb(ub, B_AOP_LO, B_AOP_W);
    wire        b_fl   = fb(ub, B_FL_LO, B_FL_W);
    wire        b_ma   = fb(ub, B_MA_LO, B_MA_W);
    wire [1:0]  b_mb   = fb(ub, B_MB_LO, B_MB_W);
    wire [2:0]  b_acc  = fb(ub, B_ACC_LO, B_ACC_W);
    wire [2:0]  b_xsh  = fb(ub, B_XSH_LO, B_XSH_W);
    wire [3:0]  b_out  = fb(ub, B_OUT_LO, B_OUT_W);
    // the divider's operation and quotient width as one code (isa.DV): 0 none, 1..4 D64 with 10/16/32/64
    // quotient bits, 5..7 D32 with 10/16/32
    wire [2:0]  b_dv   = fb(ub, B_DV_LO, B_DV_W);
    wire [1:0]  b_div  = b_dv == 3'd0 ? 2'(DIV_NONE) : b_dv >= 3'd5 ? 2'(DIV_D32) : 2'(DIV_D64);
    wire [1:0]  b_dqb  = b_dv >= 3'd5 ? 2'(b_dv - 3'd5) : 2'(b_dv - 3'd1);

    // Operand-stage decodes, registered from ub_n beside ub (so always the decode of ub): the X and Y
    // operand selects and the ALU operation one-hot, so ub's fields reach the ALU and R without a
    // decode (#491/#492: ROM b_q -> R, fzb). A sim check below holds od == odec(ub).
    // RO_LG: the logic unit, one LUT a bit: bit {x, y} of the truth table lgt (AND, OR, XOR, BIC, and PASSX with
    // the unused codes as x)
    localparam int RO_SUM = 0, RO_LG = 1, RO_SH = 2, RO_SX16 = 3, RO_SX11 = 4, RO_MAX = 5, RO_MIN = 6,
                   RO_SLT = 7, RO_MABS = 8, RO_K4 = 9;
    typedef struct packed {
        logic [15:0] xs;               // one-hot XS (ZERO and the unused codes: none)
        logic [2:0]  ys;               // one-hot YS (ZERO: none)
        logic        sub, rsub, shl, sar, fsh;
        logic        fls;              // fl_sort (below)
        logic [9:0]  ro;               // one-hot result select (RO_*)
        logic [3:0]  lgt;              // RO_LG's truth table, indexed {x, y}
        // the xsh-named sources of X, folded with their XS one-hot (#2276 1asR -0.460 ns: ROM b_q's xsh ->
        // the accx / at_q / vx_q selects -> xo -> the shifter -> R; registered here, X is one AND-OR level):
        // xa: ACCX's acc[31:0], acc[40:9], acc[43:12], acc[63:32] (xsh 0, bits 0-2: ORed, as accx was), and
        // (CLIPF, xsh 7) acc[62:31] with the clip interpolation's toward-zero carry (plan-next §21 option C);
        // xt (FF): ATR's at_c[0..2], at_t[0], at_t[1], pu_q; xv (FF): VXR's vx_l, acc[39:24] sign-extended, acc[43:12]
        logic [4:0]  xa;
        logic [5:0]  xt;
        logic [2:0]  xv;
    } odec_t;
    function automatic odec_t odec(input [B_W-1:0] w);
        logic [3:0] xs;
        logic [1:0] ys;
        logic [4:0] op;
        logic [2:0] xh;
        xs = fb(w, B_XS_LO, B_XS_W);
        ys = fb(w, B_YS_LO, B_YS_W);
        op = fb(w, B_AOP_LO, B_AOP_W);
        odec = '0;
        for (int k = 0; k < 16; k++) odec.xs[k] = xs == 4'(k) && k != XS_ZERO;
        for (int k = 0; k < 3; k++) odec.ys[k] = ys == 2'(k);
        odec.sub  = op != 5'(AOP_ADD);
        odec.rsub = op == 5'(AOP_RSUB);
        odec.shl  = op == 5'(AOP_SHL);
        odec.sar  = op == 5'(AOP_SAR);
        odec.fsh  = !CMX && op == 5'(AOP_FSH);           // (CMX: no FSH, MABS or K4 in up3mc; ucode.py CULLBIG)
        odec.fls  = USORT && (xs == 4'(XS_SBL) || xs == 4'(XS_SCT) || xs == 4'(XS_SNX) || xs == 4'(XS_SYB));
        xh = fb(w, B_XSH_LO, B_XSH_W);
        odec.xa = {5{xs == 4'(XS_ACCX)}} & {xh == 3'd7, xh[2] && xh != 3'd7, xh[1] && xh != 3'd7, xh[0] && xh != 3'd7, xh == 3'd0};
        if (FF) begin
            odec.xt = {6{xs == 4'(XS_ATR)}} & {PU && xh == 3'd7, xh == 3'd4 || xh == 3'd5 || xh == 3'd6 || (!PU && xh == 3'd7),
                                               xh == 3'd3, xh == 3'd2, xh == 3'd1, xh == 3'd0};
            odec.xv = M3X ? {2'b00, xs == 4'(XS_VXR)} :      // (M32: lane 0 as the others, from its own blocks)
                      {3{xs == 4'(XS_VXR)}} & {xh[1:0] == 2'd0 && !xh[2], xh[1:0] == 2'd0 && xh[2], xh[1:0] != 2'd0};
            // VXR's acc[43:12] (xv[2]) is ACCX's xa[2] source: folded into xa[2] here, in the registered decode, so xo has one
            // acc[43:12] term and od.xv[2] no fan-out (RC15f #2785 / #2757: od.xv[2] -> xo -> adder -> R, -0.088 ns)
`ifndef GXENG_XV_MUT
            odec.xa[2] = odec.xa[2] | odec.xv[2];
`endif
            odec.xv[2] = 1'b0;
        end
        case (op)
            5'(AOP_ADD), 5'(AOP_SUB), 5'(AOP_RSUB): odec.ro[RO_SUM] = 1'b1;
            5'(AOP_AND):  begin odec.ro[RO_LG] = 1'b1; odec.lgt = 4'b1000; end
            5'(AOP_OR):   begin odec.ro[RO_LG] = 1'b1; odec.lgt = 4'b1110; end
            5'(AOP_XOR):  begin odec.ro[RO_LG] = 1'b1; odec.lgt = 4'b0110; end
            5'(AOP_BIC):  begin odec.ro[RO_LG] = 1'b1; odec.lgt = 4'b0100; end
            5'(AOP_SHL), 5'(AOP_SHR), 5'(AOP_SAR), 5'(AOP_FSH): odec.ro[RO_SH] = 1'b1;
            5'(AOP_SX16): odec.ro[RO_SX16] = 1'b1;
            5'(AOP_SX11): odec.ro[RO_SX11] = !CMX;
            5'(AOP_MAX):  odec.ro[RO_MAX] = !CMX;
            5'(AOP_MIN):  odec.ro[RO_MIN] = !CMX;
            5'(AOP_SLT):  odec.ro[RO_SLT] = 1'b1;
            5'(AOP_MABS): odec.ro[RO_MABS] = !CMX;
            5'(AOP_K4):   odec.ro[RO_K4] = !CMX;
            default:      begin odec.ro[RO_LG] = 1'b1; odec.lgt = 4'b1100; end
        endcase
    endfunction
    odec_t od;
    always_ff @(posedge clk) od <= NX ? '0 : odec(ub_n);                      // (NALU: no operand of the wide ALU)

    // ------------------------------------------------------------------
    // state
    // ------------------------------------------------------------------
    logic [31:0] P;                    // param of the last popped entry
    logic [4:0]  pi;                   // ExecParamCount (parameters collected): below 32 (it grows only while pi + 1 < hnp <= 32)
    logic [10:0] xr1, xr2, xr3;        // index registers
    logic [5:0]  lc;
    logic [10:0] stk [8];
    logic [2:0]  ssp;
    logic        dirty;                // the clip matrix needs updating
    logic [EAW-1:0] dp_r;
    logic [31:0] R;                    // ALU result
    logic        fz, fn, fc, flt;      // ALU flags
    // Z is not registered from the ALU: fl_p marks R as the result of the last flag-setting
    // instruction, and Z is then R == 0 (fz_h holds it after) (#491/#492: ROM b_q -> fzb)
    logic        fl_p, fz_h;
    assign fz = fl_p ? R == 32'd0 : fz_h;
    logic signed [63:0] acc;
    logic        a63, az, nfit;        // accumulator flags (registered)
    logic        div_busy, rw_busy;
    logic [31:0] div_q, rw_q;
    wire         dv_poll = a_nx == NX_JC && a_cond == C_DBUSY;               // the microcode waits for a quotient, or (LFU) asks for the divider
    logic [11:0] np_r;
    logic [12:0] nv_r;
    logic        box_r;
    logic [10:0] wa_o, wa_m;           // write address in O, M
    logic        we_o, we_m;
    logic [3:0]  out_m;
    logic [2:0]  sm_m;                 // USORT: the sort-table operation (xsh with out = KEY) in M
    logic [31:0] qa, qb;               // register-file read data (O)
    logic [31:0] at_q;                 // FF: the attribute latch named by xsh (O)
    logic [1:0]  at_m;                 // FF: TEXM's latch (the dispatcher's texture-mode test)
    logic [31:0] vx_q;                 // FF: the vector MAC lane named by xsh (O)
    logic [31:0] x_c0, x_c1, x_c2, x_t0, x_t1, x_vl;   // FF: at_q's and vx_q's sources for xo's folded selects (od.xt, od.xv)
    logic [15:0] at_v [3];             // FF: CurVertex's latch (x, y, z)
    logic [2:0]  v_row;                // FF: the vector MAC's row of the instruction in O
    logic [1:0]  ds_k;                 // DSA: the factor a chain takes this clock (0..3)
    logic        fl_nrm, fl_lv, fl_mat; // LFP: the front pops a NORMAL, a LIGHT_VECTOR, a material
    logic        f_hs1;                // C0R: f_hs is due in the next clock
    logic        f_hs;                 // DSA: the front's transform starts its chain (hc 2)
    logic        v_opo;                // FF: a vector MAC step in O
    logic [31:0] vm0_q;                // FF: lane 0's row (the scalar MAC is lane 0)
    // SPLIT (below, g_sp)
    localparam bit SP = SPLIT && FF && LUNIT && FF_VTX && FF_TC1 && SMALL && VFU;
    logic        fpop;                  // the front pops the head entry
    logic        fp_tx1, fp_vs;         // ... a mode 1 TEXCOORD, a vertex's last word (the same pop, by a shorter way)
    logic        sp_mf;                 // MFIRST: the microcode takes the head (or the CLIPUPD request) before the tokens
    logic        sp_fpm;                // MPC: the front collects a matrix command's parameter
    logic        sp_creq;               // the front asks for CLIPUPD (a vertex at the head, the clip matrix dirty)
    logic        sp_bar;                // the head stops the front, which is drained, and no token waits: the microcode pops it
    logic        q_ne;                  // a token waits for the microcode
    logic        cu_push, cu_land, cu_job, cu_got, cu_jrej, cu_jfac, cu_mm2;
    logic [1:0]  cu_mm;                 // CULU: MTX_MODE as its command went by (up3mu's conditions: CLW 7 mode 2, DSR its bit 0 or 1)    // CULU: a polygon token is queued, its last word written; verdicts
    logic [8:0]  cu_pg;
    logic        tk_hold;               // MXF: it waits until the head's matrix work is done
    logic        q_rdy;                 // ... and the head token may go (a polygon token once its vertex is in)
    logic        tk_poly;               // the token at the head is a polygon
    logic [5:0]  tk_hidx;               // a state token's handler
    logic [31:0] tk_par;                // its parameter
    logic [11:0] tk_grp;                // a polygon token's groups (3 bits each, list entries 0..3)
    logic        tk_nc;                 // ... and its strip parity (NumConsecutivePolygons' once it stepped)
    logic        sp_drained;            // the front has nothing in flight (no vertex, write, TEXCOORD sequence, lighting)
    logic        f_w;                   // the front writes the register file this clock
    logic [10:0] f_wa;
    logic [31:0] f_wd;
    // MPC: the front's words for the first write (collected parameters, TEXIMAGE_PARAM's) in a register of their own, beside a
    // vertex word on the second; without it f_w carries both
    logic        pw_w;
    logic [10:0] pw_a, f1_a;
    logic [31:0] pw_d, f1_d;
    logic        f_vp, f_vp_o;          // that write is a position word (the outcode unit takes it); the same a clock ahead
    logic        f_w3;                  // FWT: that write is a position's w word
    logic        f_vend;                // that write is a vertex's last word (EPV: its finish-unit run may start)
    logic        f_p2;                  // RF_W2: that write is a vertex word, on the second write
    logic [1:0]  f_vp_oa;               //   and its word a clock ahead
    logic        f_lo, f_lm;            // a front lane step in O, in M
    logic [3:0]  f_row;                 // its row
    logic [15:0] f_mb;                  // its MB operand
    logic        f_ldm;                 // in M: a load (VLD)
    logic [3:0]  f_enm;                 // in M: the lanes it steps (0' .. 3)
    logic        lu_fin;                // the lighting unit's CURCOL writes are due
    logic [31:0] Pf;                    // SPLIT: the entry the dispatcher (front or microcode) popped last; P stays the microcode's
    logic [1:0]  f_rl;                  // the lane the front reads this clock
    logic        f_rd;                  // ... it reads one (the transform's hc 7..10)
    logic [43:0] f_rsum;                // its sum (lane 0': the front's own)
    logic [2:0]  hs_row;                // the front transform's row (its lane step)
    logic        pu_strip;              // the primitive is a strip (the microcode transforms its vertices)
    logic        pu_set_ok;             // a vertex may go to the front's current set (a polygon is open in it, or it is free)
    logic [11:0] pu_tok;                // the groups of the polygon the front's vertex completes
    logic        pu_tnc;                // ... and its strip parity
    logic        pu_q4;                 // ... and its kind (quads), for its job (BEGF)
    logic        pu_vn0;                // no polygon is open (VertexNumInPoly 0)
    logic        pu_bok;                // BEGS: ... or only a strip's last two vertices, which its last polygon used
    logic [7:0]  pu_opn;                // BEGS: their groups (freed when the BEGIN's token is taken: that polygon's job has ended)
    logic        pu_fst;                // BEGS: no polygon since the BEGIN
    logic        fp_beg;                // BEGF: the front pops a BEGIN (its parameter in e_data)
    logic        lm_we;                 // BEGF: a BEGIN is popped (the front or the microcode): the light mask
    logic [3:0]  lm_d;
    logic [2:0]  pu_fg;                 // the group of the front's next vertex
    // FF_TC1: the mode-1 TEXCOORD sequence: tx_k 1-4 the lane steps (in O), 7 the capture; pops wait for 1-6
    logic [2:0]  tx_k;
    wire         tx_on   = FF && FF_TC1 && tx_k != 3'd0 && tx_k <= 3'd4;
    wire         tx_hold = FF && FF_TC1 && tx_k != 3'd0 && tx_k != 3'd7;
    // TGN: the same steps for a NORMAL in texture mode 2: TexCoords = Raw + ((N.x T0 + N.y T4 + N.z T8) >> 21) as s16: rows 4, 5, 6
    // times the normal, row 7 (Raw << 12) times 512, the lanes' bits 21..36
    logic        tx_n;
    // TG3: and for a vertex in mode 3, before its own transform: TexCoords = Raw + ((V.x T0 + V.y T4 + V.z T8) >> 24): the rows of
    // mode 2, MB as the transform's (CurVertex by row, then 0x1000), the lanes' bits 24..39. The vertex is popped with no sequence at
    // work; t3_d the clock after (its CurVertex is being written), then tx_k 1..7; its transform (hc 1) begins after tx_k 4, as a
    // vertex's that is popped there behind a TEXCOORD. t3_w: popped, hc still 0. TexCoords stay what the last TEXCOORD or NORMAL
    // made them (a vertex in another mode may follow without either): the sequence's words change places with them (t3_c, at hc 3)
    // and go back once the vertex's two are queued (t3_r, hc 6); between, the dispatcher's parameter latch keeps them (t3_h)
    logic        tx_v, t3_d, t3_w;
    logic        t3_h, t3_r;
    wire         t3_s    = TVX && tx_v && tx_k == 3'd4;
    // (DSA: a chain gives s at tx_k 6 and t at 7: s goes to its latch, and the old words out of its way, a clock earlier; t3_h from hc 3)
    localparam logic [2:0] TX_S = DSX ? 3'd6 : 3'd7;
    wire         t3_c    = TVX && tx_v && tx_k == TX_S;
    logic [9:0]  tx_nz;                 // (its z: the parameter's latch may hold the next entry's by then)
`ifdef GXENG_TGN_MUT
    wire [31:0]  tx_mb   = tx_n ? (tx_k == 3'd1 ? 32'(signed'(Pf[9:0])) : tx_k == 3'd2 ? 32'(signed'(Pf[19:10])) : tx_k == 3'd3 ? 32'(signed'(Pf[29:20])) : 32'd512) :   // (mutant: z late)
`else
    wire [31:0]  tx_mb   = tx_n ? (tx_k == 3'd1 ? 32'(signed'(Pf[9:0])) : tx_k == 3'd2 ? 32'(signed'(Pf[19:10])) : tx_k == 3'd3 ? 32'(signed'(tx_nz)) : 32'd512) :
`endif
                           tx_k == 3'd1 ? 32'(signed'(SP ? Pf[15:0] : P[15:0])) : tx_k == 3'd2 ? 32'(signed'(SP ? Pf[31:16] : P[31:16])) : 32'd1;
    logic [15:0] tx_t0f;               // SPLIT: lane 0''s bits 12..27 (the TEXCOORD sequence's s)
    logic [15:0] tx_t1;                // lane 1's bits 12..27 (lane 0's are acc's)
    logic [11:0] mpfit, mvfit;          // VMM: the position and the vector matrix's rows 0-2, each word within 16 bits
    logic        s_aff, s_m12;          // VMM: the parameter matrix: a 4x4 with column 3 (0, 0, 0, 0x1000); a 4x3 or 3x3
    logic        s_seq;                 // VMM: the lanes hold every parameter so far (else the scalar products, from the register file)
    logic [15:0] pfit;                 // MS: each projection word within 16 bits (sign-extended), from its register-file writes
    logic [3:0]  phfit;                // MS: the translation row's words (12-15) as hi << 16 + lo, both within 16 bits
    logic [3:0]  pcfit;                // MS: the position matrix's column 3 (words 3, 7, 11, 15) within 16 bits
    logic [1:0]  ms_sp;                // MS: this lane step is CLIPL's row 11 (MB the word's lo) / row 12 (its hi)
    logic        ffw_m, fft_m, ffv_m;  // FF: the dispatcher's latch write in M (TEXCOORD, vertex; else COLOR)
    logic        fft_o;                // FF: ... a TEXCOORD's a clock before, in O
    logic [31:0] ffd_m;
    logic [15:0] ffv_d [3];
    logic [31:0] s_bl, s_ct, s_nx, s_yb;   // USORT: sort-table read data as XS operands (below)
    wire         fl_sort = od.fls;
    // (by od's registered one-hots, ub's xs decoded, not by compares of ub's field: ub's xs bits have no other use)
    wire         s_sign  = od.xs[XS_SBL] ? s_bl[31] : od.xs[XS_SNX] ? s_nx[31] : od.xs[XS_SYB] ? s_yb[31] : s_ct[31];

    assign dp = dp_r;
    assign npoly = np_r;
    assign nvert = nv_r;
    // DSCNT: RAM_COUNT's own counters: every committed polygon, stored or not (cm_ovr: an out OVF since the last commit)
    logic [11:0] cnp;
    logic [12:0] cnv;
    logic        cm_ovr;
    assign ncp = DSCX ? cnp : np_r;
    assign ncv = DSCX ? cnv : nv_r;
    assign boxres = box_r;
    wire ev_q = e_avail;
    logic lu_busy;                     // LUNIT: the lighting unit is busy
    logic vf_busy;                     // VFIN: the vertex-finish unit is busy
    // PU (FF with LUNIT): the polygon unit (below, g_pu)
    localparam bit PU = FF && LUNIT;
    logic        pu_done;               // the vertex at PSTEP completes a polygon
    logic        pu_triv;               // PTRIV: the polygon is wholly outside one plane (clipstart 0)
    logic [10:0] pu_cur;                // the group of the vertex the next vertex command transforms
    logic [10:0] pu_x1, pu_x2, pu_x3;   // a completed polygon's slots 0..2 (its groups), for X1..X3
    logic [31:0] pu_q;                  // the unit's register named by the immediate (XS = ATR, xsh 7)
    wire  [3:0]  pu_sel = NX ? {1'b0, n_ps[3], n_ps[1:0]} : t_imm[3:0];                                 // (NALU: by ps, 4 to 11)
    wire         pu_rd  = NX ? n_xl == 2'd0 && n_ps[3] != n_ps[2] : od.xt[5];
    logic        cm_o;                  // PU_CM: the commit instruction is in stage O (np_r, nv_r step; lr, r45 below)
    logic [3:0]  cm_inc;                // ... the polygon's vertices for NumVertices
    // VFU (GX_PAR FU): the finish unit (below, g_fu): its jc condition, read ports, write requests, MAC operands and
    // polygon record words
    logic        fu_kreq;               // LFU: the finish unit's key waits for the first write port
    logic        fu_cond, fu_rd, fu_cw, fu_w, fu_mo, fu_ow, fu_push, fu_pt;
    logic        fu_hold;               // LFU: the finish unit keeps the front's vertex words and the stops back
    logic        fu_bgb, fu_hcap;       // FU_BG: phase 1 in the background; its header's first word (the index taken)
    logic [10:0] fu_ra, fu_cwa;
    logic [9:0]  fu_rb;
    logic [31:0] fu_cwd, fu_ma, fu_owd;
    logic [8:0]  fu_mb;
    logic [31:0] a4_fpr;               // FUA4: the low word of a4's product, the finish unit's pr
    logic        a4_fq;                // FUA4: a4's blocks hold a finish-unit product (a4_fpr is it)
    logic [1:0]  fu_owk;
    logic        fu_ds;
    // CLU: the clip unit (g_clu): its read addresses, writes, MAC operands and division
    logic        cl_fin, cl_none, cl_ovf, cl_rd, cl_cw, cl_cwn, cl_mo, cl_ds, cl_dr, cl_dt;
    logic [10:0] cl_ra, cl_cwa;
    logic [9:0]  cl_rb;
    logic [31:0] cl_cwd, cl_ma, cl_mb, cl_dden;
    logic [63:0] cl_dnum;
    logic [19:0] fu_lla;                // the finish unit's list words (PU_CM's commit reads them)
    logic [3:0]  fu_lln;
    logic [1:0]  fu_lcs;
    logic [1:0]  fu_dqb;
    logic [63:0] fu_dnum;
    logic [31:0] fu_dden;

    // ------------------------------------------------------------------
    // I: sequencer
    // ------------------------------------------------------------------
    logic cond;
    // VFU: the up3 control store tests no C (fc has no reader: not built) and C_BIT only bits 0-7, 12, 13 and 31 of R
    // (r_bit: those bits by the argument's low bits; the sim checks below hold the image to it)
`ifdef GXENG_ROMT_MUT
    wire r_bit = a_xarg[4] ? R[31] : a_xarg[3] ? R[{3'b110, a_xarg[0]} + 4'd1] : R[{2'b00, a_xarg[2:0]}];   // (mutant: 13, 14)
`else
    wire r_bit = a_xarg[4] ? R[31] : a_xarg[3] ? R[{3'b110, a_xarg[0]}] : R[{2'b00, a_xarg[2:0]}];
`endif
    // NALU: the matrix read's selector by bits (5: past the matrices), no 1-dot test in force, and a list full: 2,048 polygons, or more than
    // 6,144 vertices with this polygon's (at most ten)
    logic pu_ocmz, fu_zdr, n_zdc, n_pvf, n_simp;
    wire  n_sel = a_xarg[4] ? (a_xarg[2] ? |mrd_sel[10:5] : mrd_sel[4]) : mrd_sel[{1'b0, a_xarg[3:2]}];
    always_ff @(posedge clk) n_zdc <= &zerodot;
    always_comb begin
        case (a_cond)
            // (NALU: single bits at the codes its image tests no longer, isa.NCOND)
            C_Z:        cond = NX ? R[0] : fz;                             // NC_R0
            C_N:        cond = NX ? R[12] : fn;                            // NC_R12
            C_C:        cond = NX ? R[13] : !VFU && fc;                    // NC_R13
            C_LT:       cond = NX ? R[16] : flt;                           // NC_R16
            C_BIT:      cond = NX ? n_sel : VFU ? r_bit : R[a_xarg[4:0]];  // NC_SEL
            C_A63:      cond = NX ? cu_mm[0] : M3X || a63;                 // NC_MB0   (M3X: a condition its image never tests is 1, as the unused codes)
            C_AZ:       cond = NX ? cu_mm[1] : M3X || az;                  // NC_MB1
            C_NFIT:     cond = NX ? s_nx[31] : M3X || nfit;                // NC_SEND
            C_DBUSY:    cond = NX ? pu_ocmz : M3X || div_busy;             // NC_OCMZ
            C_OBUSY:    cond = NX ? n_zdc : !VFU && po_valid && !po_ready; // NC_ZDC   (VFU: up3 never waits on it; the unit writes the records)
            // a matrix or test read is served at NOENT only with no entry waiting: NOENT is also where a waiting
            // entry's hold sends the engine (FF's CurVertex hazard, LUNIT's busy unit), and a read served there
            // overtakes the commands before it (GXSTAT, the DS timing model, already reads idle): NSMB and HG
            // read the clip matrix mid-sequence after polling GXSTAT bit 27. !e_more, not !ev_q: with SPILL, ev_q (e_avail)
            // is 0 while executed entries still wait in the gather or SDRAM ring or were written < 2 clocks ago
            C_MREQ:     cond = mrd_req && !mrd_ack && !e_more && !(SP && (!sp_drained || q_ne)) || sp_creq;   // (SPLIT: all executed)
            // (sp_creq: the front's head is a vertex and the clip matrix is dirty: NOENT's service runs CLIPUPD alone)
            C_SWAPGO:   cond = swap_go && !(VFU && FU_BG && fu_bgb);   // (FU_BG: the last records out first)
            C_SORTBUSY: cond = NX ? fu_zdr : M3X || sort_busy;             // NC_ZDR
            C_DIRTY:    cond = dirty;
`ifndef GXENG_DSR_MUT
            C_DSR:      cond = NX ? n_pvf : CUX ? cu_mm[a_xarg[0]] : RLEG && (a_xarg[1] ? DS_CLIPRED : a_xarg[0] ? DS_FARREJ : DS_STRIPCLIP);   // (CUX: the matrix mode's bit)   // the DS rule named by the bit argument
`else
            C_DSR:      cond = CUX ? cu_mm[a_xarg[0]] : a_xarg[1] ? DS_CLIPRED : a_xarg[0] ? DS_FARREJ : 1'b1;           // (mutant: the DS's strip rule on)
`endif
            C_LBUSY:    cond = NX ? n_simp : M3X || lu_busy;                // NC_SIMP
            C_SDRAW:    cond = s_draw;
            C_PSTEP:    cond = M3X || PU && pu_done;
            C_PTRIV:    cond = PU && pu_triv;
            C_TEX3:     cond = M3X || at_m == 2'd3;
            C_VBUSY, C_VARM: cond = M3X || vf_busy;
            C_FRUN:     cond = VFU && fu_cond;
`ifdef GXENG_M32_SEQ_MUT
            C_MFIT:     cond = M3X || !VMX || (a_xarg[3] ? s_m12 : a_xarg[2] ? s_aff && s_seq : s_seq && (a_xarg[1:0] == 2'd0 ? &pfit[11:0] : (!a_xarg[0] || &mpfit) && (!a_xarg[1] || &mvfit)));        // (mutant: the lanes taken whatever came before)
`else
            C_MFIT:     cond = M3X ? s_seq : !VMX || (a_xarg[3] ? s_m12 : a_xarg[2] ? s_aff && s_seq : s_seq && (a_xarg[1:0] == 2'd0 ? &pfit[11:0] : (!a_xarg[0] || &mpfit) && (!a_xarg[1] || &mvfit)));      // (M32: only whether the lanes hold every parameter)
`endif
            C_DSC:      cond = DSCX;
            C_CLW:      cond = CUX && a_xarg[2] ? (&a_xarg[1:0] ? cu_mm2 : cu_job && (a_xarg[1:0] == 2'd0 || cu_got && cu_jrej == a_xarg[0])) : CLX && (!a_xarg[0] ? !cl_fin : a_xarg[1] ? cl_ovf : cl_none || cl_ovf);
            C_PFIT:     cond = !MSX || M3X || (&pfit[11:0] && &phfit && (&pfit[15:12] || &pcfit));   // (MS 0: as default)
`ifdef GXENG_S12_MUT
            C_PTF:      cond = 1'b1;                                                // (mutant: row 12 never written first)
`else
            C_PTF:      cond = !MSX || M3X || &pfit[15:12];
`endif
            default:    cond = 1'b1;
        endcase
    end

    // DISP pops the head entry. A parameter of a multi-parameter command goes
    // to PARAM + pi through this instruction's own write slot (R = P); only
    // the entry that completes the command (ExecParamCount >= CmdNumParams)
    // reaches its handler, with all its parameters in place.
    // the entry's command byte is gx_ecode (gpu3d_gxu_pkg): {multi-parameter, vertex, handler entry}, so no
    // command decode lies between the entry RAM and the control-store address (#519)
    wire [5:0] e_hidx  = e_data[37:32];
    wire [5:0] hnp     = gx_np(e_hidx);
    wire       mp      = e_data[39];
    // (pi + 1 >= hnp as pi >= hnp - 1, the decrement in the handler's table: pi stays below 32, as hnp <= 32, so no
    // register of pi + 1)
    wire [5:0] hnpm    = hnp == 6'd0 ? 6'd0 : hnp - 6'd1;
`ifdef GXENG_PI_MUT
    wire       mp_last = {1'b0, pi} >= hnp;                                                     // (mutant: one parameter late)
`elsif GXENG_PI5_MUT
    wire       mp_last = {1'b0, pi[3:0]} >= hnpm;                                               // (mutant: pi's bit 4 lost)
`else
    wire       mp_last = {1'b0, pi} >= hnpm;
`endif
    // ... for a vertex entry: the only multi-parameter vertex command is VTX_16 (hnp 2, gx_ecode's bit 39 is hnp != 0),
    // so with mp its last word is pi >= 1: pi alone, a register, instead of the handler's table and the compare behind
    // the entry RAM's read (NDSPlay058 #4184: u_ent -> gx_np -> mp_last -> fpop -> e_pop -> pi, dp_r, -0.243 ns)
`ifdef GXENG_MPV_MUT
    wire       mp_lv   = 1'b1;                                                                   // (mutant: VTX_16's first word its last)
`elsif GXENG_PI_MUT
    wire       mp_lv   = mp_last;
`elsif GXENG_PI5_MUT
    wire       mp_lv   = mp_last;
`else
    wire       mp_lv   = pi != 5'd0;
`endif
    // LUNIT: an entry waits while the lighting unit works, unless its command cannot change what it reads
    // FF: a vertex command waits while a register-file write to CurVertex is in flight (POS_TEST): the
    // dispatcher decodes it against CurVertex's latch
    // the vertex commands' kind is the entry's bit 38 (gx_ecode, decoded before the entry RAM's write): the head's
    // decode is off the paths from the RAM's read (NDSPlay058 #4184 / #4185: u_ent -> the kind -> pop -> e_pop, ff_vtx
    // -> upc_n, -0.243 / -1.228 ns)
    wire ff_isv_d = e_hidx == FF_HV16 || e_hidx == FF_HV10 || e_hidx == FF_HVXY || e_hidx == FF_HVXZ ||
                    e_hidx == FF_HVYZ || e_hidx == FF_HVDF;
`ifdef GXENG_ISV_MUT
    wire ff_isv = e_data[38] && e_hidx != FF_HVDF;                                              // (mutant: VTX_DIFF not a vertex)
`else
    wire ff_isv = e_data[38];
`endif
`ifndef SYNTHESIS
`ifndef GXENG_ISV_MUT   // (the mutant is judged by the lockstep, not by this check)
    always_ff @(posedge clk) if (!rst && ev_q && ff_isv !== ff_isv_d) $error("gpu3d_gxeng: entry kind bit %b, its handler %0d's %b", ff_isv, e_hidx, ff_isv_d);
`endif
`endif
    // the write tests of M are O's a clock on (we_m, wa_m are we_o, wa_o registered): registered from O's tests
    // (ff_cvb_m, ff_tm_m below), not computed again from wa_m
    wire ff_cvb_o = we_o && wa_o >= FF_A_CURV && wa_o < FF_A_CURV + 11'd3;
    logic ff_cvb_m, ff_tm_m;
    // (CMX: only POS_TEST writes CurVertex in the register file, long before its end, and the front waits for that: checked)
    wire ff_cvb = !CMX && (ff_cvb_o || ff_cvb_m);
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && CMX && popu && ff_isv && (ff_cvb_o || ff_cvb_m)) $error("gpu3d_gxeng: a vertex popped on a CurVertex write");
    // synthesis translate_on
`endif
    // LUNIT early start: a NORMAL the lighting unit already took (lu_pre) dispatches while it works
    // (a speculative one once confirmed, the clock after the check: the check's compare stays off this path);
    // lu_pk_q: e_data is the peeked entry, not the head
    logic lu_pre, lu_pk_q;
    wire ev_o = ev_q && !(LUNIT && lu_busy && !LU_SAFE[e_hidx] && !lu_pre) && !(FF && ff_isv && ff_cvb) &&
              !(LUNIT && lu_pk_q) && !tx_hold;
    // SPLIT: the microcode pops only an entry the front stopped at, once everything before it is done
    wire ev = SP ? ev_q && sp_bar && !(FF && ff_isv && ff_cvb) : ev_o;
    localparam logic [10:0] PARAM  = 11'h080;  // collected parameters (ucode.py)
    // SMALL: the return stack in an MLAB, read combinationally as the registers were
    wire [10:0] stk_top;
    // ssp's next value: the register takes it too (no +1 / -1 of its own)
`ifdef GXENG_NXT_MUT
    wire [2:0] ssp_n = rst ? 3'd0 : ssp + 3'(a_nx == NX_CALL);                                  // (mutant: RET does not pop)
`else
    wire [2:0] ssp_n = rst ? 3'd0 : ssp + 3'(a_nx == NX_CALL || stp_jf) - 3'(a_nx == NX_RET);
`endif
    generate if (SMALL && STK_M10K) begin : g_stkm
        // a CALL writes ssp and a RET pops in the same clock as the MLAB's read; ssp only moves by them,
        // so the top a RET reads is the entry below ssp as this clock leaves it. A RET right after its
        // CALL would read the entry being written (no_rw_check: the simulation returns garbage)
        // DICT: with the return address's dictionary indices (dx_s: the index ROM's, of upc + 1)
        localparam int KW = DICT ? 11 + DX_W : 11;
        wire [KW-1:0] stk_rd;
        gpu3d_ram #(.W(KW), .AW(3), .STYLE("M10K, no_rw_check")) u_stk (.clk, .we(!rst && (a_nx == NX_CALL || stp_jf)), .waddr(ssp),
                                            .wdata(stp_jf ? KW'({k_subpr, A_SUBPR}) : KW'({dx_s, upc_p1})),
                                            .raddr(ssp_n - 3'd1), .rdata(stk_rd));
        assign stk_top = stk_rd[10:0];
        if (DICT) begin : g_stkd
            assign dx_k = stk_rd[KW-1:11];
        end else begin : g_stkn
            assign dx_k = '0;
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        logic [10:0] stk_s;
        gpu3d_lram #(.W(11), .AW(3)) s_stk (.clk, .we(!rst && (a_nx == NX_CALL || stp_jf)), .waddr(ssp),
                                            .wdata(stp_jf ? A_SUBPR : upc_p1), .raddr(ssp - 3'd1), .rdata(stk_s));
        always_ff @(posedge clk)
            if (!rst && a_nx == NX_RET && stk_top != stk_s)
                $error("gpu3d_gxeng STK_M10K: RET at ssp %0d: M10K %03x, MLAB %03x", ssp, stk_top, stk_s);
        // synthesis translate_on
`endif
    end else if (SMALL) begin : g_stk
        assign dx_k = '0;
        gpu3d_lram #(.W(11), .AW(3)) u_stk (.clk, .we(!rst && (a_nx == NX_CALL || stp_jf)), .waddr(ssp),
                                            .wdata(stp_jf ? A_SUBPR : upc_p1), .raddr(ssp - 3'd1), .rdata(stk_top));
    end else begin : g_stkr
        assign dx_k = '0;
        assign stk_top = stk[ssp - 3'd1];
    end endgenerate
    wire pop     = a_nx == NX_DISP && ev;
    wire popu    = pop || (SP && fpop);   // either dispatcher pops the head (SPLIT: the front, or the microcode at a stop)
    assign e_pop = popu;
    // SPLIT: the microcode's DISP takes a waiting token (tokens come before the entry the front stopped at)
    // (MFIRST: a matrix command, or a vertex's CLIPUPD, goes before the waiting tokens: no polygon job reads a matrix)
    wire tk      = SP && a_nx == NX_DISP && q_rdy && !sp_mf && !sp_creq && !tk_hold;
    // SPLIT: a TEXIMAGE_PARAM token is taken by the front's write path (TEXPARAM's five words, below), not dispatched
    wire tk_hw   = tk && !tk_poly && tk_hidx == 6'd24;
    wire tkd     = tk && !tk_hw;
    // FF: COLOR, and TEXCOORD in texture mode 0, go to the attribute latches in the DISP clock; the DISP stays
    // (no handler). TEXCOORD waits for its handler while a TEXM write is still in flight
    wire ff_tm_o = we_o && wa_o == FF_A_TEXM;
    wire ff_tm_busy = !SP && (ff_tm_o || ff_tm_m);   // (SPLIT: TEXM's latch is the front's, decoded from the entries)
    always_ff @(posedge clk) begin
        ff_cvb_m <= !rst && ff_cvb_o;
`ifdef GXENG_DEC_MUT
        ff_tm_m <= !rst && we_o && wa_o == FF_A_TEXM + 11'd1;                                       // (mutant: the next word)
`else
        ff_tm_m <= !rst && ff_tm_o;
`endif
    end
    // (LSTATE: a DIF_AMB with bit 15 is a COLOR too, its low 15 bits)
    wire ff_col = FF && popu && !mp && (e_hidx == FF_HCOLOR || LSX && e_hidx == LS_HDIF && e_data[15]);
    wire ff_tex0 = FF && popu && !mp && e_hidx == FF_HTEXC && (at_m == 2'd0 || TGX && at_m[1]) && !ff_tm_busy;
    // FF_TC1: mode 1 too, when the DISP word itself issues no MAC step (the sequence takes the MAC next)
    wire ff_tx1 = FF && FF_TC1 && (SP ? fp_tx1 : popu && !mp && e_hidx == FF_HTEXC && at_m == 2'd1 && b_acc == 3'(ACC_NONE)) && !ff_tm_busy;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && SP && fp_tx1 !== (popu && !mp && e_hidx == FF_HTEXC && at_m == 2'd1)) $error("gpu3d_gxeng SPLIT: a mode 1 TEXCOORD popped by the microcode");
`endif
    wire ff_tex = ff_tex0 || ff_tx1;
    always_ff @(posedge clk)
        if (rst || !(FF && FF_TC1)) tx_k <= 3'd0;
        else if (ff_tx1 || fp_txn || t3_d) tx_k <= 3'd1;
        else if (tx_k != 3'd0) tx_k <= tx_k == 3'd7 ? 3'd0 : tx_k + 3'd1;
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && tx_on && !SP && b_acc != 3'(ACC_NONE)) $error("gpu3d_gxeng FF_TC1: a MAC step at upc %03x during the TEXCOORD sequence", upc);
    // synthesis translate_on
`endif
    localparam bit LFQ = LFP && SP && LSX && TGX;
    wire fp_txn = TGX && SP && (LFQ ? fl_nrm : fpop && !mp && e_hidx == LU_HNORMAL) && at_m == 2'd2;
    always_ff @(posedge clk) begin
        if (rst || ff_tx1 || fp_txn || t3_d || t3_r) begin tx_n <= !rst && fp_txn; tx_v <= !rst && t3_d; end
        if (tx_k == 3'd1) tx_nz <= Pf[29:20];
    end
    wire fp_t3 = TVX && fp_vs && at_m == 2'd3;                          // the pop of a vertex in mode 3
    always_ff @(posedge clk) begin
        t3_d <= !rst && fp_t3;
        t3_w <= !rst && (fp_t3 || t3_w && !t3_s);
    end
    // FF: a NORMAL outside texture mode 2 only starts the lighting unit: the DISP stays (no handler)
    wire ff_nrm = FF && popu && !mp && e_hidx == LU_HNORMAL && (at_m != 2'd2 || TGX) && !ff_tm_busy;
    // FF: a vertex command (VTX_16 at its second parameter) is decoded into CurVertex's latch and goes
    // straight to SubmitVertex (SUBV)
    // ffv_h: the head is a vertex command's last word (ff_vtx without the pop). Where a pop is already implied (the DISP
    // leg of upc_n and dx_n under ev, xr1 under pop, the front's transform under fpop) ffv_h is used, so those paths do
    // not go through popu (pop or fpop) a second time (NDSPlay058 #4185: u_ent -> sp_bar -> pop -> ff_vtx -> upc_n)
    wire ffv_h  = FF && FF_VTX && ff_isv && (!mp || mp_lv);
    wire ff_vtx = popu && ffv_h;
`ifndef SYNTHESIS
`ifndef GXENG_MPV_MUT   // (the mutants are judged by the lockstep, not by this check)
`ifndef GXENG_ISV_MUT
    always_ff @(posedge clk) if (!rst && ev_q && ffv_h !== (FF && FF_VTX && ff_isv_d && (!mp || mp_last))) $error("gpu3d_gxeng: a vertex's last word %b, not the handler table's (hidx %0d, pi %0d)", ffv_h, e_hidx, pi);
`endif
`endif
`endif
    wire ff_hw  = ff_col || ff_tex || ff_vtx;
    // PU: a vertex command goes straight to the transform (SV1) with X1 set to its slot group, unless it must
    // wait for the lighting unit or the clip matrix, or a TEXM write is in flight (the transform tests TEXM's
    // latch): then to SUBV
    // A vertex the DISP of the instruction that sets dirty takes (DIRTYD: dirty(1) with its DISP, ending a matrix command in
    // modes 0-2) sees it set: it goes through SUBV's CLIPUPD, as on the DS (the clip matrix is updated before the vertex),
    // not the fast path with the clip matrix from before the command (engine31 step 2's identity, packgaps1-3)
`ifdef GXENG_DIRTYNOW_MUT
    wire dirty_now = 1'b0;                                                                      // (mutant: the old fast path)
`else
    wire dirty_now = a_xop == X_DIRTY && a_xarg[0] && !(LUNIT && a_xarg[1]);
`endif
    // (CUP: the microcode takes only TEXCOORD mode 3's vertices, always by SUBV, which tests)
    wire pu_fast = !(CUP && CMX) && !lu_busy && !dirty && !dirty_now && !ff_tm_busy;
    wire pu_step = PU && !TVI && a_nx == NX_JC && a_cond == C_PSTEP;
    wire collect = popu && mp;
    // (SPLIT: the microcode pops only a stop, never a COLOR, a TEXCOORD the hardware takes or a NORMAL the lighting
    // unit takes: those are the front's, so its DISP never holds)
`ifdef GXENG_SP_HOLD_MUT
    wire d_hold = SP ? ff_col || ff_tex || ff_nrm || mp : ff_col || ff_tex || ff_nrm;   // (mutant: a stop's parameter held)
`else
    wire d_hold = !SP && (ff_col || ff_tex || ff_nrm);
`endif
    always_comb begin
        case (a_nx)
            NX_JMP:  upc_n = a_tgt;
            NX_JC:   upc_n = cond ? a_tgt : upc_p1;
            NX_JNC:  upc_n = cond ? upc_p1 : a_tgt;
            NX_CALL: upc_n = a_tgt;
            NX_RET:  upc_n = stk_top;
`ifdef GXENG_SP_TQ_MUT
            NX_DISP: upc_n = tkd ? (tk_hidx != 6'd0 ? h_at(tk_hidx) : A_SUBPC) :               // (mutant: a polygon token by its handler 0)
`else
            NX_DISP: upc_n = tkd ? (tk_poly ? A_SUBPC : h_at(tk_hidx)) :
`endif
                             !ev ? a_tgt : ffv_h && !TVI ? (PU && pu_fast ? PU_A_SV1 : FF_A_SUBV) : d_hold ? upc :      // (TG3: no vertex)
                             (mp && !mp_last) ? DPARAM : h_at(e_hidx);
            NX_DJNZ: upc_n = (lc != 6'd1) ? a_tgt : upc_p1;
            default: upc_n = upc_p1;
        endcase
        if (rst) upc_n = RESET;
    end
    // DICT: the dictionary indices of the word at upc_n, selected as upc_n is (the same legs, one-hot AND-OR:
    // cond reaches each bit through s_t or s_s, one LUT each, then the bit's AND-OR)
    wire d_jc = a_nx == NX_JC, d_jnc = a_nx == NX_JNC, d_dj = a_nx == NX_DJNZ, d_ds = a_nx == NX_DISP;
    wire d_dj1 = lc == 6'd1;
    wire d_par = mp && !mp_last;
    wire s_t = a_nx == NX_JMP || a_nx == NX_CALL || (d_jc && cond) || (d_jnc && !cond) || (d_dj && !d_dj1) || (d_ds && !ev && !tkd);
    wire s_tp = tk && tk_poly, s_th = tkd && !tk_poly;   // SPLIT: a polygon token (SUBPC, as SUBP's call), a state token (its handler)
    assign stp_jf = s_tp;
    assign h_in = (SP && q_ne && !sp_mf) ? tk_hidx : e_data[37:32];
    wire s_s = a_nx == NX_NEXT || (d_jc && !cond) || (d_jnc && cond) || (d_dj && d_dj1);
    wire s_k = a_nx == NX_RET;
    // (d_ds && ev is a pop: ffv_h, not ff_vtx)
    wire s_v = d_ds && ev && ffv_h;
    wire d_nv = !ffv_h || TVI;                                    // (TG3: never a vertex; the image checks s_v)
    wire s_q = d_ds && ev && d_nv && d_hold;
    wire s_p = d_ds && ev && d_nv && !d_hold && d_par;
    wire s_h = d_ds && ev && d_nv && !d_hold && !d_par;
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && SP && d_ds && ev && (ff_col || ff_tex || ff_nrm))
        $error("gpu3d_gxeng SPLIT: the microcode popped a COLOR, TEXCOORD or NORMAL the hardware takes (hidx %0d)", e_hidx);
    // synthesis translate_on
`endif
    // (a hold, s_q, reads nothing: dre 0, and dx_n is free then)
    assign dx_n = rst ? k_reset : ({DX_W{s_t}} & dx_t) | ({DX_W{s_s}} & dx_s) | ({DX_W{s_k}} & dx_k) |
                  ({DX_W{s_h || s_th}} & dx_h) | ({DX_W{s_p}} & k_dparam) | ({DX_W{s_v && !TVI}} & (PU && pu_fast ? k_sv1 : k_subv)) |
                  ({DX_W{s_tp}} & k_subpc);
`ifdef GXENG_DRE_MUT
    assign dre = 1'b1;                                                                           // (mutant: no hold)
`else
    assign dre = rst || !s_q;
`endif
    logic lu_peek;                      // LUNIT: read the entry after the head (below)
    assign e_addr = dp_r + ((popu || lu_peek) ? 9'd1 : 9'd0);

    // register-file addresses: base + index register
    function automatic [10:0] xv(input [1:0] k);
        case (k)
            2'd1: xv = xr1;
            2'd2: xv = xr2;
            2'd3: xv = M3X ? 11'd0 : xr3;                       // (M32's image uses X1 and X2)
            default: xv = 11'd0;
        endcase
    endfunction
    // VFU: the finish unit's registered addresses while it runs (the microcode waits at jc FRUN)
    // (its address is the adder's base operand while it reads, the index term 0: no select after the adder)
    wire        u_rd = VFU && fu_rd || cl_rd;
    wire [10:0] u_ra = CLX ? fu_ra & {11{fu_rd}} | cl_ra & {11{cl_rd}} : fu_ra;
    wire [9:0]  u_rb = CLX ? fu_rb & {10{fu_rd}} | cl_rb & {10{cl_rd}} : fu_rb;
`ifdef GXENG_URD_MUT
    wire [10:0] rf_ra = (u_rd ? u_ra : a_ra) + xv(a_rax);                                         // (mutant: index kept)
`else
    wire [10:0] rf_ra = (u_rd ? u_ra : a_ra) + (xv(a_rax) & {11{!u_rd}});
`endif
    wire [10:0] rf_rb = (u_rd ? {1'b0, u_rb} : a_rb) + (xv(a_rbx) & {11{!u_rd}});
    wire [10:0] i_wa  = (collect && pop) ? PARAM + {6'd0, pi} : a_wa + xv(a_wx);   // (SPLIT: the front collects no word)
    wire        i_we  = (collect && pop) || a_we;
    // SETX: R; SETXI: the port-A address field; ADDX: the register plus a
    // signed 6-bit step; MOVX: another index register
    // NALU: SETX takes X1 from the matrix read's selector and X2 as the matrix stacks' address of R; SETXI the port-A address, its index added
    wire [10:0] x_new = NX ? (a_xop == X_SETXI ? rf_ra : a_xarg[0] ? mrd_sel : {2'b10, R[4:0], 4'd0}) :
                        (a_xop == X_SETX)  ? R[10:0] :
                        (a_xop == X_SETXI) ? a_ra :
                        (a_xop == X_ADDX || VFU) ? xv(a_xarg[1:0]) + {{5{a_xarg[7]}}, a_xarg[7:2]} : xv(a_xarg[3:2]);   // (VFU: up3 has no MOVX)

    always_ff @(posedge clk) begin
        if (rst) begin
            upc <= RESET; ssp <= 3'd0; dp_r <= 9'd0; P <= 32'd0; pi <= 5'd0;
            xr1 <= 11'd0; xr2 <= 11'd0; xr3 <= 11'd0; lc <= 6'd0; dirty <= 1'b1;
            we_o <= 1'b0;
        end else begin
            upc <= upc_n;
            if ((a_nx == NX_CALL || stp_jf) && !SMALL) stk[ssp] <= stp_jf ? A_SUBPR : upc_p1;
            ssp <= ssp_n;
            if (a_nx == NX_DJNZ) lc <= lc - 6'd1;
            if (popu) begin
                // (e_addr is dp_r + 1 in a pop's clock: its adder, not one of dp_r's own)
`ifdef GXENG_NXT_MUT
                dp_r <= e_addr + 9'd1;                                                              // (mutant)
`else
                dp_r <= e_addr;
`endif
            end
            if (pop) P <= e_data[31:0];
            if (s_th) P <= tk_par;                      // SPLIT: a state token's parameter for its handler
            if (collect) pi <= mp_last ? 5'd0 : pi + 5'd1;
            case (a_xop)
                X_SETX, X_SETXI, X_ADDX, X_MOVX: case (a_xarg[1:0])
                    2'd1: xr1 <= x_new;
                    2'd2: xr2 <= x_new;
                    2'd3: xr3 <= x_new;
                    default: ;
                endcase
                X_LCI:   lc <= a_xarg[5:0];
                X_LCR:   if (RLEG) lc <= R[5:0];
                X_DIRTY: if (!(LUNIT && a_xarg[1])) dirty <= a_xarg[0];   // LUNIT: xarg 2 opens lu_win (below)
                default: ;
            endcase
            // PU: the dispatcher's vertex sets X1 to its slot group; a completed polygon sets X1..X3 to its
            // slots 0..2 (after the step instruction's own X1 use)
            // (M32: no word of its image reads them before a SETX of its own: tools/gxasm/ucode.py checks)
            if (PU && ffv_h && pop && !M3X) xr1 <= pu_cur;
            if (s_tp && !M3X) begin xr1 <= 11'h200 + {tk_grp[2:0], 4'd0}; xr2 <= 11'h200 + {tk_grp[5:3], 4'd0}; xr3 <= 11'h200 + {tk_grp[8:6], 4'd0}; end
            if (pu_step && pu_done && !M3X) begin xr1 <= pu_x1; xr2 <= pu_x2; xr3 <= pu_x3; end
            we_o <= i_we;
        end
        wa_o <= i_wa;
    end

    // (the wait for an entry is two words, jc MREQ and the DISP: idle on both, or GXSTAT's busy bit follows the loop with BSYE)
`ifdef GXENG_IDLE_MUT
    wire   idle_w = 1'b0;                                                  // (mutant: the DISP word alone)
`else
    wire   idle_w = NALU && a_nx == NX_JC && a_cond == C_MREQ && !e_more;
`endif
    assign idle = (a_nx == NX_DISP && !e_more || idle_w || a_nx == NX_JNC && a_cond == C_SWAPGO && !swap_go) &&
                  ssp == 3'd0 && !we_o && !we_m && out_m == O_NONE && !lu_busy && !vf_busy && !(VFU && FU_BG && fu_bgb) &&
                  !(SP && (!sp_drained || q_ne));

    // ------------------------------------------------------------------
    // register file
    // ------------------------------------------------------------------
    // LUNIT: the lighting unit's CURCOL words go in cycles the engine doesn't write
    logic        lu_hold;               // LU2X: late colours of the last NORMAL still to be queued
    logic        lu_lvb;                // LSTATE: a LIGHT_VECTOR at work
    // LSTATE: the words a save state reads (sw/savestate/ss9.c), which the microcode's handlers wrote: a material's or a light colour's
    // parameter as it came, bit 31 set (LIGHT + 16 l + 4, 158h DIF_AMB, 15Eh SPE_EMI), and a light's three directions (LIGHT + 16 l + c)
    logic        sv_v, dv_v, dv_we, sv_go, dv_go;
    logic [10:0] sv_a;
    logic [31:0] sv_d;
    logic [3:0]  dv_a, dv_an;
    logic [10:0] dv_d, dv_dn;
    logic        lu_rdy, lu_land;       // LPIPE: a NORMAL can pop beside the lighting unit's work; a colour is in the latches in the next clock
    logic        lu_quiet;              // no stop's register-file writes in flight at a NORMAL's start (it skips S_DLY)
    logic        lu_cw;
    logic [10:0] lu_cwa;
    logic [31:0] lu_cwd;
    // VFIN: the vertex-finish unit's words in cycles neither the engine nor LUNIT writes
    logic        vf_cw;
    logic [10:0] vf_cwa;
    logic [31:0] vf_cwd;
    // VFU: the finish unit in place of the vertex-finish unit (its words in cycles neither the engine nor LUNIT writes)
    localparam bit VF_ON = VFIN != 0 && !VFU;
    localparam bit W2X = RF_W2 && RF_PUMP && SPLIT && FF && LUNIT && PAR == 3;   // RF_W2 (the split, the pumped file)
    // RF_W2: the lighting unit's CURCOL writes on the second write as well (the front's vertex words yield to them while
    // the unit is in S_FIN): they no longer wait for the microcode's writes (6-11 clocks a NORMAL on lit strips)
    localparam bit LU2 = W2X;
    localparam bit BEGX = BEGF && SP && CMX && LUNIT && LU2X && LU2 && RF_PUMP;   // BEGF (the clk_2x lighting unit's light mask)
    localparam bit BGS  = BEGS && BEGX;
    localparam bit LPX  = LPIPE && SP && CMX && LUNIT && LU2X && LU2 && RF_PUMP && LCOL;
    localparam bit LSX  = LSTATE && LPX;
    // (TG3's images have no handlers 26-29: these four commands must be the front's, or their dispatch would enter another routine.
    // LPX's own needs stand for the front's other commands that have none there. A wrong combination stops the build)
    localparam bit TG3_BAD = TVI && !LSX;
`ifdef ALTERA_RESERVED_QIS
    generate if (TG3_BAD) begin : g_tg3_bad gpu3d_gxeng_TG3_needs_LSTATE_and_LPIPE u_stop (); end endgenerate
`else
    initial if (TG3_BAD) $fatal(1, "gpu3d_gxeng TG3: needs LSTATE and LPIPE (its images have no handlers for the light and material commands)");
`endif
    // (the handlers of 0x30..0x33: table() in ucode.py)
    localparam logic [5:0] LS_HDIF = 6'd26, LS_HSPE = 6'd27, LS_HLV = 6'd28, LS_HLC = 6'd29;
    wire         lu_w  = LUNIT && lu_cw && !we_m && !LU2;
    localparam bit MPX = (MPC || LSTATE) && W2X;
    localparam bit FWX = FWT && MPX;
    wire         f_w1  = MPX ? pw_w : f_w && !(W2X && f_p2);    // the front's write on the first write
    assign       f1_a  = MPX ? pw_a : f_wa;
    assign       f1_d  = MPX ? pw_d : f_wd;
    wire         rf_we = we_m || (LUNIT && lu_cw && !LU2) || (VF_ON && vf_cw) || (VFU && fu_cw) || (SP && f_w1) || cl_cw;
    // without VFIN, exactly the LUNIT form (and with LUNIT = 0 just wa_m / R): the address and data of
    // a cycle without a write are not don't-care to synthesis, so a third input left at 0 would gate R
    wire  [10:0] rf_wa = VFIN == 0 ? ((LUNIT && !we_m) ? lu_cwa : wa_m) : we_m ? wa_m : lu_w ? lu_cwa : (SP && f_w1) ? f1_a : cl_cw ? cl_cwa : VFU ? fu_cwa : vf_cwa;
    wire  [31:0] rf_wd = VFIN == 0 ? ((LUNIT && !we_m) ? lu_cwd : R)    : we_m ? R    : lu_w ? lu_cwd : (SP && f_w1) ? f1_d : cl_cw ? cl_cwd : VFU ? fu_cwd : vf_cwd;
    // RF_W2's second write: the front's vertex words, or (LU2) the lighting unit's CURCOL words
    wire         lu_w2  = LU2 && LUNIT && lu_cw;
    // CMX's pair copies (out PAIR, ucode.py CPYR, CPYS): a position matrix word on the first write and, beside it, the
    // vector matrix's from port B on this one, at the position word's address with POS -> VEC or POSST -> VECST
    localparam int O_PAIR = O_PUSHH;       // (an output VFU leaves free)
    wire         pair_o = CMX && b_out == 4'(O_PAIR);
    wire         pair2  = CMX && out_m == O_PAIR;   // (its word and address are in the front's write register, idle in a stop)
    wire         f_u2   = SP && f_w && (FWX || f_p2);       // (MPX: every write of f_w's is on the second write, checked)
    // EPV: the finish unit's words on the second write when the first is taken and the second is idle, unless the first
    // carries a write the units watching the second must see repeated there (the lighting unit's snooped words, the
    // microcode's position words) or a beat word (the unit's beat store takes one write a clock)
    wire         w2_keep = we_m && (wa_m[10:4] == LU_A_VEC[10:4] || wa_m == LU_A_CATTR || wa_m == LU_A_USETAB ||
                           (wa_m >= LU_A_MEMI && wa_m < LU_A_MEMI + 11'd3) || wa_m[10:6] == LU_A_LIGHT[10:6] ||
                           wa_m[10:7] == LU_A_SHIN[10:7] || out_m == O_VPOS ||
                           wa_m[10:9] == 2'b01 && (wa_m[3:0] == 4'd7 || wa_m[3:0] >= 4'd10));
    wire         fu_w1f = !we_m && !(lu_cw && !LU2) && !(SP && f_w1) && !cl_cw;
`ifdef GXENG_EPW2_MUT
    wire         fu_w2f = EPV && !FBSX && W2X && VFU && !fu_w1f && !f_u2 && !lu_w2;                    // (mutant: over a watched write)
`else
    wire         fu_w2f = EPV && !FBSX && W2X && VFU && !fu_w1f && !f_u2 && !lu_w2 && !w2_keep;
`endif
    wire         fu_w2  = fu_cw && fu_w2f;
    wire         lu_r2  = lu_w2 && !LFX;                   // (LFU: CURCOL's words go to the latches alone)
    wire         rf_we2 = W2X && (f_u2 || lu_r2 || fu_w2);
    // idle, it repeats the microcode's write (wa_m, R) for the units that watch it without its write enable: the outcode
    // unit (vp_wa, vp_d: the front's position words, and the microcode's: out VPOS, a stopped vertex) and the lighting
    // unit (its snooped copies, the vector matrix among them). Both watch it only in clocks nobody else has it (checked)
    // (LFU: and the clip unit's, for the finish unit; the front holds its word then)
    wire  [10:0] rf_wa2 = lu_r2 ? lu_cwa : f_u2 ? f_wa : LFX && cl_cw ? cl_cwa : fu_w2 ? fu_cwa : wa_m;
    wire  [31:0] rf_wd2 = lu_r2 ? lu_cwd : f_u2 ? f_wd : LFX && cl_cw ? cl_cwd : fu_w2 ? fu_cwd : R;
    // FF: the attribute latches. Every register-file write to a latched word also writes its latch; the
    // dispatcher's COLOR / TEXCOORD go to the latches alone, in the M stage of their DISP (in order with
    // the writes before it). Readers of these words read the latches (XS = ATR; ucode.py ATR_ADDR)
    generate if (FF) begin : g_ff
        logic [4:0]  at_c [3];
        logic [15:0] at_t [2];
        // the command in O and M: 0 COLOR, 1 TEXCOORD, 2..7 VTX_16, 10, XY, XZ, YZ, DIFF; its parameter is P
        // in O (P holds the popped entry until the next pop), and the latch write is decoded in M
        logic        ffw_o;
        logic [2:0]  ffk_o, ffk_m;
        logic [31:0] vp0;               // ExecParams[0] (VTX_16), whatever entry filled it; [1] is the entry whose pop starts
                                        // the command, still in the command's parameter (ffd_v), so it needs no register of its own
        wire  [2:0]  ffk_n = ff_col ? 3'd0 : ff_tex ? 3'd1 : e_hidx == FF_HV16 ? 3'd2 : e_hidx == FF_HV10 ? 3'd3 :
                             e_hidx == FF_HVXY ? 3'd4 : e_hidx == FF_HVXZ ? 3'd5 : e_hidx == FF_HVYZ ? 3'd6 : 3'd7;
        assign fft_m = ffk_m == 3'd1;
        assign fft_o = ffw_o && ffk_o == 3'd1;
        assign ffv_m = ffk_m >= 3'd2;
        // the vertex commands' CurVertex (ucode.py VTX16 ... VTXDIFF), against the latch (nothing else writes
        // CurVertex between the pop and M: a vertex command waits for register-file writes to it). PU: in O, from
        // P (the popped entry until the next pop), so the transform's first vector step (SV1, the clock after the
        // DISP) reads it in its O; a register-file write to CurVertex still in M then was in O at the pop (ff_cvb)
        // (logic + assign, not a net declaration assignment: Quartus 25.1std mis-synthesised `wire [2:0] ffk_v = PU ?
        // ffk_o : ffk_m;` here, the case selector below: C1's garbled vertices, docs/results/ffvtx-hw-fault "netlist")
`ifdef GXENG_VPE_MUT
        wire         vp0_e = VPE && PU ? 1'b1 : collect && pi == 5'd0;       // (mutant: also with the second word)
`else
        wire         vp0_e = (VPE && PU || collect) && pi == 5'd0;
`endif
        logic [2:0]  ffk_v;
        assign ffk_v = PU ? ffk_o : ffk_m;
        wire [31:0] Pp = SP ? Pf : P;     // (SPLIT: P is the microcode's; the dispatch decodes read the front's copy)
        wire [31:0] ffd_v = PU ? Pp : ffd_m;
        wire        ffv_w = PU ? ffw_o && ffk_o >= 3'd2 : ffw_m && ffv_m;
        // synthesis translate_off
        logic [31:0] vp1;       // (simulation) ExecParams[1] as it was held until 2026-12-16
        logic        vp_pi1;
        // synthesis translate_on
        always_comb begin
            for (int k = 0; k < 3; k++) ffv_d[k] = at_v[k];
            case (ffk_v)
`ifdef GXENG_VP1_MUT
                3'd2: begin ffv_d[0] = vp0[15:0]; ffv_d[1] = vp0[31:16]; ffv_d[2] = ffd_v[31:16]; end   // (mutant: the wrong half)
`else
                3'd2: begin ffv_d[0] = vp0[15:0]; ffv_d[1] = vp0[31:16]; ffv_d[2] = ffd_v[15:0]; end
`endif
                3'd3: for (int k = 0; k < 3; k++) ffv_d[k] = {ffd_v[10 * k +: 10], 6'd0};
                3'd4: begin ffv_d[0] = ffd_v[15:0]; ffv_d[1] = ffd_v[31:16]; end
                3'd5: begin ffv_d[0] = ffd_v[15:0]; ffv_d[2] = ffd_v[31:16]; end
                3'd6: begin ffv_d[1] = ffd_v[15:0]; ffv_d[2] = ffd_v[31:16]; end
`ifdef GXENG_FFVTX_MUT
                // mutant (simulation only): VTX_DIFF's offsets without their sign extension
                3'd7: for (int k = 0; k < 3; k++) ffv_d[k] = at_v[k] + {6'd0, ffd_v[10 * k +: 10]};
`else
                3'd7: for (int k = 0; k < 3; k++) ffv_d[k] = at_v[k] + {{6{ffd_v[10 * k + 9]}}, ffd_v[10 * k +: 10]};
`endif
                default: ;
            endcase
        end
        // synthesis translate_off
        always_ff @(posedge clk) begin
            if (collect && pi == 5'd1) vp1 <= e_data[31:0];
            // (only where the command's own first word is ExecParams[0]: after a multi-word command left incomplete, the DS's
            // count carries over and [1] is an older word; the engine takes the popped one, docs/core-vs-ds.md)
            if (popu) vp_pi1 <= pi == 5'd1;
            if (!rst && ffv_w && ffk_v == 3'd2 && vp_pi1 && ffd_v[15:0] !== vp1[15:0]) $error("gpu3d_gxeng: VTX_16's z is not the popped entry");
        end
        // synthesis translate_on
        always_ff @(posedge clk) begin
            ffw_o <= !rst && ff_hw; ffk_o <= ffk_n;
            ffw_m <= !rst && ffw_o; ffk_m <= ffk_o;
            if (t3_c) ffd_m <= {at_t[1], at_t[0]};
            else if (!t3_h) ffd_m <= Pp;
            if (vp0_e) vp0 <= e_data[31:0];
            if (rf_we) begin
                for (int k = 0; k < 3; k++) if (!TSP && rf_wa == FF_A_CURV + 11'(k)) at_v[k] <= rf_wd[15:0];
                for (int k = 0; k < 3; k++) if (rf_wa == FF_A_CURCOL + 11'(k)) at_c[k] <= rf_wd[16:12];
                for (int k = 0; k < 2; k++) begin
                    if (!TVX && rf_wa == FF_A_TEXC + 11'(k)) at_t[k] <= rf_wd[15:0];   // (TG3: only the reset's, below)
                end
`ifdef GXENG_SP_TEXM_MUT
                if (rf_wa == FF_A_TEXM) at_m <= rf_wd[1:0];                     // (mutant: SPLIT takes the microcode's late TEXM too)
`else
                if (!SP && rf_wa == FF_A_TEXM) at_m <= rf_wd[1:0];
`endif
            end
`ifdef GXENG_TSPV_MUT
            if (TSP && we_m) for (int k = 0; k < 3; k++) if (wa_m == FF_A_CURV + 11'(k)) at_v[k] <= {R[15:1], 1'b0};   // (mutant: the low bit lost)
`else
            if (TSP && we_m) for (int k = 0; k < 3; k++) if (wa_m == FF_A_CURV + 11'(k)) at_v[k] <= R[15:0];
`endif
            // synthesis translate_off
            if (TSP && !rst && rf_we && !we_m && rf_wa >= FF_A_CURV && rf_wa < FF_A_CURV + 11'd3) $error("gpu3d_gxeng TSP: a CurVertex word not from the microcode");
            // synthesis translate_on
`ifndef GXENG_LU2_LATCH_MUT
            // LU2: the lighting unit's CURCOL words on the second write (mutant: the latch misses them)
            if (lu_w2) for (int k = 0; k < 3; k++) if (lu_cwa == FF_A_CURCOL + 11'(k)) at_c[k] <= lu_cwd[16:12];
`endif
            // SPLIT: TEXIMAGE_PARAM's texture mode as the front pops it (the microcode's TEXPARAM runs later, from a token)
            if (SP && rst) at_m <= 2'd0;
            else if (SP && popu && !mp && e_hidx == 6'd24) at_m <= e_data[31:30];
            if (ffv_w) begin
                for (int k = 0; k < 3; k++) at_v[k] <= ffv_d[k];
            end
            // FF_TC1: TexCoords = (Raw0 T0 + Raw1 T4 + T8 + T12) >> 12 as s16, from the lanes (bits 12..27; the
            // handler's scalar sum, mod 2^44 as lanes 1-3 keep it)
            if (FF_TC1 && tx_k == TX_S) at_t[0] <= SP ? tx_t0f : acc[27:12];   // (SPLIT: lane 0' in place of the scalar MAC)
            if (FF_TC1 && tx_k == 3'd7) at_t[1] <= tx_t1;
`ifdef GXENG_TG3_KEEP_MUT
            if (ffw_m && fft_m) begin                                                  // (mutant: a mode 3 vertex's words stay)
`else
            if (ffw_m && fft_m || t3_r) begin
`endif
                at_t[0] <= ffd_m[15:0]; at_t[1] <= ffd_m[31:16];
            end else if (ffw_m && !ffv_m) begin
                at_c[0] <= ffd_m[4:0]; at_c[1] <= ffd_m[9:5]; at_c[2] <= ffd_m[14:10];
            end
            if (TVX && rst) begin at_t[0] <= '0; at_t[1] <= '0; end
        end
        // xsh: 0-2 CURCOL, 3-4 TEXC (ucode.py ATR_ADDR); RawTexCoords lives in the vector MAC's lanes (row 7);
        // PU: 7 the polygon unit's register named by the immediate (asm.py PU_XSH)
        assign x_c0 = {15'd0, at_c[0], 12'hFFF}, x_c1 = {15'd0, at_c[1], 12'hFFF}, x_c2 = {15'd0, at_c[2], 12'hFFF};
        assign x_t0 = {{16{at_t[0][15]}}, at_t[0]}, x_t1 = {{16{at_t[1][15]}}, at_t[1]};
        always_comb case (b_xsh)
            3'd0:    at_q = {15'd0, at_c[0], 12'hFFF};
            3'd1:    at_q = {15'd0, at_c[1], 12'hFFF};
            3'd2:    at_q = {15'd0, at_c[2], 12'hFFF};
            3'd3:    at_q = {{16{at_t[0][15]}}, at_t[0]};
            3'd7:    at_q = PU ? pu_q : {{16{at_t[1][15]}}, at_t[1]};
            default: at_q = {{16{at_t[1][15]}}, at_t[1]};
        endcase
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && rf_we) begin
            for (int k = 0; k < 3; k++)
                // (0: the reset's register-file clear, RCLR, before RSTI writes the colour)
                if (rf_wa == FF_A_CURCOL + 11'(k) && rf_wd != {15'd0, rf_wd[16:12], 12'hFFF} && rf_wd != 32'd0)
                    $error("gpu3d_gxeng FF: CURCOL word %08x", rf_wd);
            for (int k = 0; k < 2; k++)
                if ((rf_wa == FF_A_TEXC + 11'(k) || rf_wa == FF_A_RAWTC + 11'(k)) && rf_wd != {{16{rf_wd[15]}}, rf_wd[15:0]})
                    $error("gpu3d_gxeng FF: texture coordinate word %08x", rf_wd);
            for (int k = 0; k < 3; k++)
                if (!NX && rf_wa == FF_A_CURV + 11'(k) && rf_wd != {{16{rf_wd[15]}}, rf_wd[15:0]})       // (NALU: x and y in one word, its readers take 16 bits)
                    $error("gpu3d_gxeng FF: CurVertex word %08x", rf_wd);
            if (rf_wa == FF_A_TEXM && rf_wd > 32'd3) $error("gpu3d_gxeng FF: TEXM %08x", rf_wd);
        end
        initial if (!(USORT && LUNIT && VFIN == 2)) $error("gpu3d_gxeng: FF needs USORT, LUNIT and VFIN 1");
        // synthesis translate_on
`endif
    end else begin : g_noff
        assign at_q = '0; assign at_m = '0; assign {x_c0, x_c1, x_c2, x_t0, x_t1} = '0;
        assign ffw_m = 1'b0; assign fft_m = 1'b0; assign ffv_m = 1'b0; assign fft_o = 1'b0; assign ffd_m = '0;
        always_comb for (int k = 0; k < 3; k++) begin at_v[k] = '0; ffv_d[k] = '0; end
    end endgenerate

    generate if (RF_PUMP) begin : g_rf_pump
        gpu3d_gxrf #(.W2(W2X), .A2(RFA2)) u_rf (.clk, .clk_2x, .ra(rf_ra), .rb({CMX && rf_rb[10], rf_rb[9:0]}),
                         .we(rf_we), .wa(rf_wa), .wd(rf_wd), .we2(rf_we2), .wa2(rf_wa2), .wd2(rf_wd2), .qa, .qb);
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && rf_we2 && rf_we && rf_wa == rf_wa2)
            $error("gpu3d_gxeng RF_W2: both writes to %03x", rf_wa2);
        always_ff @(posedge clk) if (!rst && lu_r2 && SP && f_w && f_p2)
            $error("gpu3d_gxeng RF_W2: the lighting unit's write beside the front's");
        // synthesis translate_on
`endif
    end else begin : g_rf_copy
        gpu3d_ram #(.W(32), .AW(11)) u_rfa (.clk, .we(rf_we), .waddr(rf_wa), .wdata(rf_wd), .raddr(rf_ra), .rdata(qa));
        // port B only reads below 0x400 (the matrix stacks above are copied through port A), so
        // its copy is half as deep
        gpu3d_ram #(.W(32), .AW(10)) u_rfb (.clk, .we(rf_we && !rf_wa[10]), .waddr(rf_wa[9:0]), .wdata(rf_wd), .raddr(rf_rb[9:0]), .rdata(qb));
    end endgenerate
    // LUNIT early start (docs/geometry-engine.md): lu_win opens at VADV (dirty(2): the transform has read
    // CURCOL; nothing up to the next DISP writes what the unit reads) and closes at the next pop other than a
    // TEXCOORD (which writes nothing the unit reads). In it, an idle unit starts on a NORMAL at the FIFO head,
    // as its pop would; lu_pre marks that entry taken, so its pop neither starts the unit again nor waits for
    // it (the handler only does texture mode 2).
    // Speculation: at VADV, with a TEXCOORD at the head, the next clock reads the entry after it (lu_peek;
    // that clock is VADV + 1, never a DISP, and ev is held off while e_data is not the head). If it is a
    // NORMAL, the idle unit starts on it (lu_spec) but holds its CURCOL writes. The entry read may be stale
    // (not yet written), so the start is only checked once the TEXCOORD has popped and the real head is
    // valid: a NORMAL with the same parameter confirms it (lu_conf: from then on as lu_pre), anything else
    // aborts the unit, which has written nothing; that head then dispatches as without the early start
    logic        lu_win, lu_spec, lu_tp;
    logic [29:0] lu_nr;                 // the normal the unit works on (gpu3d_gxlight nr)
    wire  lu_hn    = ev_q && e_hidx == LU_HNORMAL && !mp;
    wire  lu_vadv  = LUNIT && !SP && a_xop == X_DIRTY && a_xarg[1];   // (SPLIT: no early start; the front pops NORMAL itself)
    assign lu_peek = lu_vadv && ev_q && e_hidx == FF_HTEXC && !mp && !lu_busy && !lu_pre && !lu_spec;
    wire  lu_sst   = LUNIT && lu_pk_q && e_hidx == LU_HNORMAL && !mp;   // (lu_win is open: VADV opened it)
    wire  lu_chk   = LUNIT && lu_spec && lu_tp && ev_q && !lu_pk_q;
    wire  lu_conf  = lu_chk && lu_hn && e_data[29:0] == lu_nr;
    // (also when nothing follows the TEXCOORD: the engine must be able to go idle)
    wire  lu_abort = lu_chk && !lu_conf || LUNIT && lu_spec && lu_tp && !e_more;
    wire  lu_early = LUNIT && lu_win && lu_hn && !lu_pk_q && !lu_busy && !lu_pre && !lu_spec;
    // (a NORMAL cannot pop while a speculative start is unconfirmed: the unit is busy)
    wire  ls_mat  = LSX && !mp && (e_hidx == LS_HDIF || e_hidx == LS_HSPE || e_hidx == LS_HLC);
    wire  lu_slv  = LFQ ? fl_lv : LSX && popu && !mp && e_hidx == LS_HLV;
    wire  lu_start = LFQ ? fl_nrm : lu_early || lu_sst || (popu && e_hidx == LU_HNORMAL && !lu_pre);
    wire  ls_pop  = LFQ ? fl_mat : popu && ls_mat;
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && LFQ && {lu_slv, lu_start, ls_pop} != {popu && !mp && e_hidx == LS_HLV, popu && e_hidx == LU_HNORMAL, popu && ls_mat})
        $error("gpu3d_gxeng LFP: the unit's start %b (hidx %0d, popped %0d)", {lu_slv, lu_start, ls_pop}, e_hidx, popu);
`endif
    always_ff @(posedge clk) begin
        if (rst || !LUNIT) begin
            lu_win <= 1'b0; lu_pre <= 1'b0; lu_spec <= 1'b0; lu_tp <= 1'b0; lu_pk_q <= 1'b0;
        end else begin
            lu_pk_q <= lu_peek;
            if (pop && !(e_hidx == FF_HTEXC && !mp)) lu_win <= 1'b0;
            else if (lu_vadv) lu_win <= 1'b1;
            if (pop) lu_pre <= 1'b0;
            else if (lu_early || lu_conf) lu_pre <= 1'b1;
            if (lu_conf || lu_abort) begin lu_spec <= 1'b0; lu_tp <= 1'b0; end
            else if (lu_sst) lu_spec <= 1'b1;
            else if (lu_spec && pop) lu_tp <= 1'b1;   // (the TEXCOORD)
        end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    // nothing the engine writes while the window is open or an early-started NORMAL waits may be read by the
    // lighting unit (its snooped copies) or be CURCOL
    always_ff @(posedge clk)
        if (LUNIT && !rst && we_m && (lu_win || lu_pre) &&
            (wa_m[10:4] == LU_A_VEC[10:4] || wa_m == LU_A_CATTR || wa_m == LU_A_USETAB ||
             (wa_m >= LU_A_MEMI && wa_m < LU_A_MEMI + 11'd3) || (wa_m >= LU_A_CURCOL && wa_m < LU_A_CURCOL + 11'd3) ||
             wa_m[10:6] == LU_A_LIGHT[10:6] || wa_m[10:7] == LU_A_SHIN[10:7]))
            $error("gpu3d_gxeng LUNIT early start: a write to %03x in the window", wa_m);
    // synthesis translate_on
`endif
    // BEGF: the light mask is POLYGON_ATTR's bits 0-3 as the front popped them (every POLYGON_ATTR is a token the front pops),
    // taken at each BEGIN's pop, the front's or the microcode's (which has drained the front: the same mask its CATTR word holds)
    // APA: a POLYGON_ATTR is the head
`ifdef GXENG_APA_MUT
    wire         pa_hd = ev_q && !mp && e_hidx == 6'd24;                      // (mutant: a TEXIMAGE_PARAM's bits)
`else
    wire         pa_hd = ev_q && !mp && e_hidx == 6'd23;
`endif
    generate if (BEGX) begin : g_lm
        logic [3:0] f_pa;
        always_ff @(posedge clk)
            if (rst) f_pa <= 4'd0;
`ifdef GXENG_BEGF_LM_MUT
            else if (popu && !mp && e_hidx == 6'd23 && e_data[4]) f_pa <= e_data[3:0];        // (mutant: a mask with bit 4 clear not taken)
`else
            else if (APA ? pa_hd : popu && !mp && e_hidx == 6'd23) f_pa <= e_data[3:0];
`endif
        assign lm_we = popu && !mp && e_hidx == 6'd31;
        assign lm_d  = f_pa;
    end else begin : g_nolm
        assign lm_we = 1'b0; assign lm_d = '0;
    end endgenerate
    generate if (LPX) begin : g_lu
        gpu3d_gxlight3 #(.A_VEC(LU_A_VEC), .A_CATTR(LU_A_CATTR), .A_USETAB(LU_A_USETAB), .A_MEMI(LU_A_MEMI),
                         .A_CURCOL(LU_A_CURCOL), .A_LIGHT(LU_A_LIGHT), .A_SHIN(LU_A_SHIN), .LDIR(LU_LDIR),
                         .LRECIP(LU_LRECIP), .LDL(LU_LDL), .LSL(LU_LSL), .LAL(LU_LAL), .LMF(BEGX), .LST(LSX), .LVO(LVO), .LTM(LTM)) u_light (
            .clk, .clk_2x, .rst, .lm_we, .lm_d, .we(we_m), .wa(rf_wa2), .wd(rf_wd2), .start(lu_start || lu_slv), .nrm(e_data[29:0]), .hold(lu_hold),
            .start_lv(lu_slv), .st_we(ls_pop), .st_k(2'(e_hidx - LS_HDIF)), .st_d(e_data[31:0]), .lvb(lu_lvb),
            .dv_ok(!dv_v), .dv_we, .dv_a(dv_an), .dv_d(dv_dn), .rdy(lu_rdy), .land(lu_land), .busy(lu_busy), .fin(lu_fin), .nr(lu_nr), .cw(lu_cw), .cwa(lu_cwa), .cwd(lu_cwd));
    end else if (LUNIT && LU2X && SP && CMX && LU2 && RF_PUMP) begin : g_lu
        assign lu_rdy = !lu_busy; assign lu_land = 1'b0; assign lu_lvb = 1'b0; assign dv_we = 1'b0; assign dv_an = '0; assign dv_dn = '0;
        // (SPLIT has no early or speculative start, CMX no write behind a NORMAL's start: lu_quiet)
        gpu3d_gxlight2 #(.A_VEC(LU_A_VEC), .A_CATTR(LU_A_CATTR), .A_USETAB(LU_A_USETAB), .A_MEMI(LU_A_MEMI),
                         .A_CURCOL(LU_A_CURCOL), .A_LIGHT(LU_A_LIGHT), .A_SHIN(LU_A_SHIN), .LDIR(LU_LDIR),
                         .LRECIP(LU_LRECIP), .LDL(LU_LDL), .LSL(LU_LSL), .LAL(LU_LAL), .LMF(BEGX), .TSP2(TSP2)) u_light (
            .clk, .clk_2x, .rst, .lm_we, .lm_d, .we(we_m), .wa(rf_wa2), .wd(rf_wd2), .start(lu_start), .nrm(e_data[29:0]), .hold(lu_hold),
            .busy(lu_busy), .fin(lu_fin), .nr(lu_nr), .cw(lu_cw), .cwa(lu_cwa), .cwd(lu_cwd));
    end else if (LUNIT) begin : g_lu
        assign lu_rdy = !lu_busy; assign lu_land = 1'b0; assign lu_lvb = 1'b0; assign dv_we = 1'b0; assign dv_an = '0; assign dv_dn = '0;
        gpu3d_gxlight #(.A_VEC(LU_A_VEC), .A_CATTR(LU_A_CATTR), .A_USETAB(LU_A_USETAB), .A_MEMI(LU_A_MEMI),
                        .A_CURCOL(LU_A_CURCOL), .A_LIGHT(LU_A_LIGHT), .A_SHIN(LU_A_SHIN), .LDIR(LU_LDIR),
                        .LRECIP(LU_LRECIP), .LDL(LU_LDL), .LSL(LU_LSL), .LAL(LU_LAL), .P2(LU2)) u_light (
            .clk, .rst, .we(we_m), .wa(W2X ? rf_wa2 : wa_m), .wd(W2X ? rf_wd2 : R), .start(lu_start), .quiet(lu_quiet), .nrm(e_data[29:0]),
            .hold(lu_spec), .abort(lu_abort),
            .busy(lu_busy), .fin(lu_fin), .nr(lu_nr), .cw(lu_cw), .cwa(lu_cwa), .cwd(lu_cwd));
    end else begin : g_nolu
        assign lu_rdy = 1'b1; assign lu_land = 1'b0; assign lu_lvb = 1'b0; assign dv_we = 1'b0; assign dv_an = '0; assign dv_dn = '0;
        assign lu_busy = 1'b0; assign lu_nr = '0; assign lu_cw = 1'b0; assign lu_cwa = '0; assign lu_cwd = '0; assign lu_fin = 1'b0;
    end endgenerate
    // VFIN: the read addresses of the data in O (qa, qb), for the unit's snoop
    generate if (VF_ON) begin : g_vf
        logic [10:0] ra_o;
        logic [9:0]  rb_o;
        always_ff @(posedge clk) begin ra_o <= rf_ra; rb_o <= rf_rb[9:0]; end
        gpu3d_gxvfin #(.A_KT(VF_A_KT), .A_KB(VF_A_KB), .A_WOR(VF_A_WOR), .A_DEG(VF_A_DEG), .A_IDX(VF_A_IDX),
                       .A_IDXB(VF_A_IDXB), .G_C(VF_G_C), .G_W(VF_G_W), .G_T(VF_G_T), .G_FX(VF_G_FX), .G_FY(VF_G_FY),
                       .G_W1(VF_G_W1), .BOUNDS(VFIN == 1)) u_vfin (
            .clk, .rst, .arm(a_nx == NX_JC && a_cond == C_VARM && !vf_busy), .we(we_m), .wa(wa_m), .wd(R), .ra_o, .qa, .rb_o, .qb,
            .wfree(!we_m && !lu_w),
            .busy(vf_busy), .cw(vf_cw), .cwa(vf_cwa), .cwd(vf_cwd));
    end else begin : g_novf
        assign vf_busy = 1'b0; assign vf_cw = 1'b0; assign vf_cwa = '0; assign vf_cwd = '0;
    end endgenerate
    // VFU: the finish unit (gpu3d_gxfu): it runs while the microcode waits at jc FRUN, through the read ports, the
    // write port in cycles the engine and the lighting unit leave free, the scalar MAC and the record outputs
    generate if (LFX) begin : g_fin                         // LFU: the unit with a vertex store of its own (gpu3d_gxfin)
        wire fu_run = a_nx == NX_JC && a_cond == C_FRUN;
        wire fu_kill = fu_run && a_xarg[1];                 // (EFIN: bit 2 of the jc FRUN)
        wire fu_ev = f_w && f_vend;                         // the front writes a vertex's last word
        logic fu_busy;
        assign fu_w = fu_cw && fu_w1f;
        logic [1:0] pst;                                 // a vertex the microcode stepped: its last word lands two clocks on
        always_ff @(posedge clk) pst <= rst ? 2'd0 : {pst[0], pu_step};
        gpu3d_gxfin #(.A_LA(FU_A_LA), .A_LN(FU_A_LN), .A_CS(FU_A_CSP), .A_FATTR(FU_A_FATTR), .A_VP(FU_A_VP), .A_TEXPAL(FU_A_TEXPAL),
                      .A_FACING(FU_A_FACING), .A_CATTR(LU_A_CATTR), .A_TEXP(FU_A_TEXP), .A_TRT(FU_A_TRT), .A_TRA(FU_A_TRA), .A_KEY(FU_A_T), .A_VNIP(PU_A_VNIP),
                      .FDIV(FDX), .TSP(TSP), .DV0(CLX), .TRAC(NX), .FACI(NX), .HLD2(NX || LHLD)) u_fu (
            .clk, .rst, .zdl(zerodot[23:9]), .zdw, .we(rf_we), .wa(rf_wa), .wd(rf_wd), .we_u(we_m), .wa_u(wa_m), .f_u2, .we_m(we_m || cl_cw), .wa2(rf_wa2), .wd2(rf_wd2),
            .ev(fu_ev || pst[1]), .disp(a_nx == NX_DISP), .hold(fu_hold),
            .run(fu_run && !fu_kill), .xarg(a_xarg[0]), .kill(fu_kill), .can(!we_o && !we_m), .fac_i(cu_jfac),
            .cond(fu_cond), .busy(fu_busy), .bgb(fu_bgb), .hcap(fu_hcap), .rd(fu_rd), .ra(fu_ra), .qa,
            .cw(fu_cw), .kreq(fu_kreq), .cwa(fu_cwa), .cwd(fu_cwd), .wfree(fu_w1f),
            .po_valid, .po_ready, .ow(fu_ow), .owk(fu_owk), .owd(fu_owd), .opush(fu_push), .optype(fu_pt),
            .l_la(fu_lla), .l_ln(fu_lln), .l_cs(fu_lcs), .vdot(fu_zdr),
            .dv_poll(MDV && dv_poll), .dv_req(cl_dr), .dv_take(cl_dt), .dv_go(MDV && b_div != DIV_NONE || cl_ds),
            .dv_n(!MDV || cl_ds ? cl_dnum[63:31] : acc[63:31]), .dv_d(!MDV || cl_ds ? cl_dden : R), .dv_busy(rw_busy), .dv_q(rw_q));
        assign fu_rb = '0; assign fu_mo = 1'b0; assign fu_ma = '0; assign fu_mb = '0;
        assign fu_ds = 1'b0; assign fu_dqb = '0; assign fu_dnum = '0; assign fu_dden = '0;
    end else if (VFU) begin : g_fu
        assign fu_kreq = 1'b0;
        wire fu_run = a_nx == NX_JC && a_cond == C_FRUN;
        wire fu_ev = EPV && SP && f_w && f_vend;            // the front writes a vertex's last word (either write port)
        wire [2:0] fu_evg = f_wa[6:4];
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && EPV) begin
            if (fu_ev && f_wa[10:7] != 4'b0100) $error("gpu3d_gxeng EPV: a vertex end outside the slot groups (%03x)", f_wa);
            if (fu_ev && !(W2X && f_p2)) $error("gpu3d_gxeng EPV: a vertex's last word not on the second write port");
        end
        // synthesis translate_on
`endif
        wire fu_kill = CMX && fu_run && a_xarg[1];          // (EFIN: bit 2 of the jc FRUN)
        logic fu_busy;
        assign fu_w = fu_cw && !we_m && !(lu_cw && !LU2) && !(SP && f_w1) && !cl_cw;
        // the unit's products (posX * Viewport[4], posY * Viewport[5]) on a multiplier of its own: with a4 the scalar
        // MAC's product lives in its DSP blocks' accumulators (no pr), so the operands are taken as ma/mb took them (the
        // clock after mo) and the product's low word is ready the clock after, as pr was
        // (FUA4: the same product from a4's blocks, the same clock; this multiplier is then a simulation reference only)
        logic [31:0] fu_ma_r, fu_pr, fu_prr;
        logic [8:0]  fu_mb_r;
        always_ff @(posedge clk) begin
            if (fu_mo) begin fu_ma_r <= fu_ma; fu_mb_r <= fu_mb; end
            fu_prr <= fu_ma_r * {23'd0, fu_mb_r};
        end
        assign fu_pr = FUA4 ? a4_fpr : fu_prr;
        assign fu_hold = 1'b0; assign rw_busy = 1'b0; assign rw_q = '0;
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && FUA4 && a4_fq && a4_fpr != fu_prr)
            $error("gpu3d_gxeng FU_A4: a4's product %08x, the unit's %08x", a4_fpr, fu_prr);
        always_ff @(posedge clk) if (!rst && FUA4 && fu_mo && tx_on && !SP) $error("gpu3d_gxeng FU_A4: a unit product beside FF_TC1's sequence");
`endif
        gpu3d_gxfu #(.A_LA(FU_A_LA), .A_LN(FU_A_LN), .A_CS(CMX ? FU_A_CSP : FU_A_CS), .A_FATTR(FU_A_FATTR), .A_VP(FU_A_VP),
                     .A_TEXPAL(FU_A_TEXPAL), .A_FACING(FU_A_FACING), .A_CATTR(LU_A_CATTR), .A_TEXP(FU_A_TEXP),
                     .A_TRT(FU_A_TRT), .A_TRA(FU_A_TRA), .A_KEY(FU_A_T), .G_P(FU_G_P), .G_C(VF_G_C), .G_W(VF_G_W),
                     .G_T(VF_G_T), .G_FX(VF_G_FX), .G_FY(VF_G_FY), .G_W1(VF_G_W1), .G_FZ(FU_G_FZ), .SHDIV(FU_SHDIV), .ZSH(FU_ZSH && !EPV), .XY1(FU_XY1),
                     .BG(FU_BG), .BG8(SP), .EP(EPV), .FBS(FBSX)) u_fu (
            .clk, .rst, .zdl(zerodot), .we(rf_we), .wa(rf_wa), .wd(rf_wd), .run(fu_run && !fu_kill), .xarg(a_xarg[0]), .kill(fu_kill),
            .ev(fu_ev), .evg(fu_evg), .we2(rf_we2), .wa2(rf_wa2), .wd2(rf_wd2), .l_la(fu_lla), .l_ln(fu_lln), .l_cs(fu_lcs), .can(!we_o && !we_m),
            .cond(fu_cond), .busy(fu_busy), .bgb(fu_bgb), .hcap(fu_hcap), .rd(fu_rd), .ra(fu_ra), .rb(fu_rb), .qa, .qb,
            .cw(fu_cw), .cwa(fu_cwa), .cwd(fu_cwd), .wfree(fu_w1f || fu_w2f), .w2sel(fu_w2f),
            .mo(fu_mo), .mao(fu_ma), .mbo(fu_mb), .pr(fu_pr),
            .po_valid, .po_ready, .ow(fu_ow), .owk(fu_owk), .owd(fu_owd), .opush(fu_push), .optype(fu_pt),
            .ds(fu_ds), .dqb(fu_dqb), .dnum(fu_dnum), .dden(fu_dden), .dbusy(div_busy), .dq(div_q));
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst) begin
            if ((fu_ow || fu_push) && (out_m >= 4'(O_O0) && out_m <= 4'(O_O3) || out_m == O_PUSHH && !CMX || out_m == O_PUSHV))
                $error("gpu3d_gxeng VFU: a finish-unit word beside output %0d", out_m);
            if (fu_rd && !CMX && !fu_run && !(a_nx == NX_JC && a_cond == C_FRUN))   // (CMX: EFIN, the microcode reads none; efin.py)
                $error("gpu3d_gxeng VFU: the unit reads outside the FRUN wait (upc %03x)", upc);
            if ((FU_SHDIV || FU_ZSH && !EPV) && b_div != DIV_NONE && (fu_busy && !fu_bgb || fu_ds))
                $error("gpu3d_gxeng: a microcode division while the finish unit runs (FU_SHDIV)");
            if ((FU_SHDIV || FU_ZSH) && fu_ds && div_busy) $error("gpu3d_gxeng: a finish-unit division on the busy divider");
            if ((out_m >= 4'(O_O0) && out_m <= 4'(O_O3) || out_m == O_PUSHH && !CMX || out_m == O_PUSHV || a_xop == X_MOVX ||
                 a_nx == NX_JC && a_cond == C_OBUSY) && !rst)
                $error("gpu3d_gxeng VFU: the control store used an output, MOVX or OBUSY that VFU ties off (upc %03x)", upc);
            if (!EPV && fu_mo && (b_acc != 3'(ACC_NONE) || acc_m != 3'(ACC_NONE)))
                $error("gpu3d_gxeng VFU: a unit product beside a MAC operation (upc %03x)", upc);
            if ((a_nx == NX_JC || a_nx == NX_JNC) && (a_cond == C_C || a_cond == C_BIT && r_bit !== R[a_xarg[4:0]]))
                $error("gpu3d_gxeng VFU: a C test or a bit test (%0d) the image's tie-offs do not serve (upc %03x)", a_xarg[4:0], upc);
        end
        // synthesis translate_on
`endif
    end else begin : g_nofu
        assign fu_kreq = 1'b0; assign fu_hold = 1'b0; assign fu_cond = 1'b0; assign fu_rd = 1'b0; assign fu_ra = '0; assign fu_rb = '0; assign fu_cw = 1'b0;
        assign fu_bgb = 1'b0; assign fu_hcap = 1'b0;
        assign fu_lla = '0; assign fu_lln = '0; assign fu_lcs = '0;
        assign fu_cwa = '0; assign fu_cwd = '0; assign fu_w = 1'b0; assign fu_mo = 1'b0; assign fu_ma = '0;
        assign fu_mb = '0; assign fu_ow = 1'b0; assign fu_owk = '0; assign fu_owd = '0; assign fu_push = 1'b0;
        assign fu_pt = 1'b0; assign fu_ds = 1'b0; assign fu_dqb = '0; assign fu_dnum = '0; assign fu_dden = '0;
        assign rw_busy = 1'b0; assign rw_q = '0;
    end endgenerate
    // CULU: the cull unit: a polygon token's facing, decided from the snooped positions while earlier polygons are at work. A
    // token's job (cu_job; a polygon the microcode's own vertex completes has no verdict and is culled there) starts when its last
    // vertex is in and takes the verdict when it comes (cu_got). A job may end without it (outside one plane): the next token's
    // job then leaves one more verdict to drop (owe)
    generate if (CUX) begin : g_cull
        logic [1:0] pa67, ca67;             // POLYGON_ATTR's bits 7:6, as written; as the last BEGIN took them
        wire        rej, fac, cu_vv;
        logic       out;                    // the last token's job has not had its verdict
        logic [2:0] owe;
        logic       jend;                   // ... and has ended
        wire        v_in  = cu_vv && owe == 3'd0 && (out || s_tp);      // the last job's, or the starting one's
        wire        v_new = v_in && !out;
        // (and MTX_MODE 2 as its command goes by, for the loads of both matrices: jc CLW 7)
        assign cu_mm2 = cu_mm == 2'd2;
`ifdef GXENG_CUMM_MUT
        always_ff @(posedge clk) if (rst) cu_mm <= 2'd0; else if (popu && !mp && e_hidx == 6'd1) cu_mm <= {e_data[1], e_data[0] && !e_data[1]};   // (mutant: mode 3 as 2)
`else
        always_ff @(posedge clk) if (rst) cu_mm <= 2'd0; else if (popu && !mp && e_hidx == 6'd1) cu_mm <= e_data[1:0];
`endif
        always_ff @(posedge clk) begin
            if (APA ? pa_hd : popu && !mp && e_hidx == 6'd23) pa67 <= e_data[7:6];
`ifdef GXENG_CULU_ATTR_MUT
            ca67 <= pa67;                                                 // (mutant: a POLYGON_ATTR's at once, not at the BEGIN)
`else
            if (popu && !mp && e_hidx == 6'd31) ca67 <= pa67;
`endif
            if (rst) begin pa67 <= 2'd0; ca67 <= 2'd0; end
            if (rst || pu_step && pu_done) cu_job <= 1'b0;
            else if (s_tp) cu_job <= 1'b1;
            jend <= !rst && !s_tp && (jend || g_pu.je);
            if (rst) begin out <= 1'b0; owe <= 3'd0; cu_got <= 1'b0; end
            else begin
                if (s_tp) begin out <= !v_new; cu_got <= v_new; end
                else if (v_in) begin out <= 1'b0; cu_got <= 1'b1; end
`ifdef GXENG_CULU_OWE_MUT
                owe <= 3'd0;                                              // (mutant: a dropped job's verdict to the next)
`else
                owe <= owe + 3'(s_tp && out && !v_in) - 3'(cu_vv && owe != 3'd0);
`endif
            end
            if (v_in) begin cu_jrej <= rej; cu_jfac <= fac; end
        end
        if (CUL1) begin : g_one
            gpu3d_gxcull1 u_cu (.clk, .rst, .we(f_w && f_vp), .wa({f_wa[6:4], f_wa[1:0]}), .wd(f_wd),
                .push(cu_push), .pg(cu_pg), .pa(ca67), .land(cu_land), .dead(owe != 3'd0 || out && jend), .take(v_in || cu_vv && owe != 3'd0), .vv(cu_vv), .rej, .fac);
`ifndef ALTERA_RESERVED_QIS
            // synthesis translate_off
            // (the clear after a reset writes zeros there: no polygon has a vertex of before it. BOX_TEST's corners go to groups 6 and 7, where
            // only a polygon's completing vertex may be: its job has ended when a test runs)
            always_ff @(posedge clk) if (!rst && rf_we && rf_wa[10:7] == 4'b0100 && rf_wa[6:5] != 2'b11 && rf_wa[3:2] == 2'd0 && rf_wa[1:0] != 2'd2 && rf_wd != 32'd0)
                $error("gpu3d_gxeng CUL1: position word %03x written on the first port", rf_wa);
            // synthesis translate_on
`endif
        end else begin : g_four
        gpu3d_gxcull #(.G_P(4'(FU_G_P))) u_cu (
            .clk, .rst, .we1(rf_we), .wa1(rf_wa), .wd1(rf_wd), .we2(rf_we2), .wa2(rf_wa2), .wd2(rf_wd2),
            .push(cu_push), .pg(cu_pg), .pa(ca67), .land(cu_land), .dead(owe != 3'd0 || out && jend), .take(v_in || cu_vv && owe != 3'd0), .vv(cu_vv), .rej, .fac);
        end
    end else begin : g_nocull
        assign cu_mm2 = 1'b0; assign cu_mm = 2'd0; assign cu_got = 1'b0; assign cu_job = 1'b0; assign cu_jrej = 1'b0; assign cu_jfac = 1'b0;
    end endgenerate
    // CLU: the clip unit. The microcode waits at jc CLW while it runs, so the read ports, the scalar MAC (the accumulator
    // loads a product three clocks after its operands) and the divider are its own; it writes on the first write port in
    // clocks the front (cl_cwn) and the finish unit's early runs leave
    generate if (CLX) begin : g_clu
        wire cl_run = a_nx == NX_JC && a_cond == C_CLW && !a_xarg[0] && !a_xarg[2];
        if (CLU1) begin : g_one
            gpu3d_gxclip1 #(.A_LA(FU_A_LA), .A_LN(FU_A_LN), .A_POOL(PU_A_POOL), .A_OCM(CL_A_OCM), .A_CATTR(LU_A_CATTR), .G_P(FU_G_P), .G_C(VF_G_C),
                           .G_T(VF_G_T), .CLIPRED(DS_CLIPRED), .CWN(CWN), .CWR(CWR)) u_cl (
                .clk, .rst, .we(rf_we), .wa(rf_wa), .wd(rf_wd), .l_la(fu_lla), .l_ln(fu_lln), .l_cs(fu_lcs), .run(cl_run), .box(a_xarg[1]),
                .can(!we_o && !we_m && !cl_cw), .fin(cl_fin), .none(cl_none), .ovf(cl_ovf), .rd(cl_rd), .ra(cl_ra), .rb(cl_rb), .qa, .qb,
                .cw(cl_cw), .cw_n(cl_cwn), .cwa(cl_cwa), .cwd(cl_cwd), .mo(cl_mo), .mao(cl_ma), .mbo(cl_mb), .acc(acc),   // (acc is signed here: Quartus takes no implicit connection)
                .dr(cl_dr), .dt(cl_dt), .ds(cl_ds), .dnum(cl_dnum), .dden(cl_dden), .dbusy(div_busy), .dq(div_q));
        end else begin : g_two
            gpu3d_gxclip #(.A_LA(FU_A_LA), .A_LN(FU_A_LN), .A_POOL(PU_A_POOL), .A_OCM(CL_A_OCM), .A_CATTR(LU_A_CATTR), .G_P(FU_G_P), .G_C(VF_G_C),
                           .G_T(VF_G_T), .CLIPRED(DS_CLIPRED)) u_cl (
                .clk, .rst, .we(rf_we), .wa(rf_wa), .wd(rf_wd), .l_la(fu_lla), .l_ln(fu_lln), .l_cs(fu_lcs), .run(cl_run), .box(a_xarg[1]),
                .can(!we_o && !we_m && !cl_cw), .fin(cl_fin), .none(cl_none), .ovf(cl_ovf), .rd(cl_rd), .ra(cl_ra), .rb(cl_rb), .qa, .qb,
                .cw(cl_cw), .cw_n(cl_cwn), .cwa(cl_cwa), .cwd(cl_cwd), .mo(cl_mo), .mao(cl_ma), .mbo(cl_mb), .acc(acc),   // (acc is signed here: Quartus takes no implicit connection)
                .dr(cl_dr), .dt(cl_dt), .ds(cl_ds), .dnum(cl_dnum), .dden(cl_dden), .dbusy(div_busy), .dq(div_q));
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst) begin
            if (cl_cw && (we_m || SP && f_w1 || lu_cw && !LU2)) $error("gpu3d_gxeng CLU: the clip unit's write beside another's");
            if (cl_rd && fu_rd) $error("gpu3d_gxeng CLU: the clip unit and the finish unit read");
            if (cl_mo && !NX && (b_acc != 3'(ACC_NONE) || v_opo || tx_on && !SP)) $error("gpu3d_gxeng CLU: a unit product beside a MAC operation (upc %03x)", upc);
            if (cl_ds && (b_div != DIV_NONE || fu_ds || div_busy)) $error("gpu3d_gxeng CLU: a unit division beside another");
        end
        // synthesis translate_on
`endif
    end else begin : g_noclu
        assign cl_fin = 1'b1; assign cl_none = 1'b0; assign cl_ovf = 1'b0; assign cl_rd = 1'b0; assign cl_ra = '0; assign cl_rb = '0;
        assign cl_cw = 1'b0; assign cl_cwn = 1'b0; assign cl_cwa = '0; assign cl_cwd = '0; assign cl_mo = 1'b0; assign cl_ma = '0; assign cl_mb = '0;
        assign cl_ds = 1'b0; assign cl_dnum = '0; assign cl_dden = '0; assign cl_dr = 1'b0; assign cl_dt = 1'b0;
    end endgenerate
`ifndef SYNTHESIS
    // synthesis translate_off
    logic rb_hi_d;
    logic [10:0] rb_d, rb_pc;
    longint rb_cy = 0;
    always_ff @(posedge clk) begin
        rb_hi_d <= rf_rb[10]; rb_d <= rf_rb; rb_pc <= upc; rb_cy <= rb_cy + 1;
        if (!rst && !CMX && rb_hi_d && (b_ys == YS_QB || b_mb == MB_QB)) $error("RF port B used for an address above 0x3FF (address %03x, read at upc %03x, clock %0d)", rb_d, rb_pc, rb_cy);
    end
    // synthesis translate_on
`endif

    // ------------------------------------------------------------------
    // O: operands and ALU
    // ------------------------------------------------------------------
    logic [31:0] accx, imm, xo, yo;
    logic [11:0] qv;                   // outcodes of the vertex group in X1 (below)
    always_comb begin
        // XSH is one-hot for S9, S12, S32 (isa.py): select by bit, no decode (#466: ROM b_q -> fzb)
        accx = b_xsh == 3'd7 ? acc[62:31] :
               ({32{b_xsh[0]}} & acc[40:9]) | ({32{b_xsh[1]}} & acc[43:12]) | ({32{b_xsh[2]}} & acc[63:32]) |
               ({32{b_xsh == 3'd0}} & acc[31:0]);
        imm = t_imm;
        // one-hot selects (od): an AND-OR, no decode
        xo = ({32{od.xs[XS_QA]}} & qa) | ({32{od.xs[XS_R]}} & R) |
             ({32{od.xa[0]}} & acc[31:0]) | ({32{od.xa[1]}} & acc[40:9]) | ({32{od.xa[2]}} & acc[43:12]) | ({32{od.xa[3]}} & acc[63:32]) |
             ({32{od.xa[4]}} & acc[62:31]) |
             ({32{od.xs[XS_P]}} & P) | ({32{od.xs[XS_Q] && MDV}} & div_q) | ({32{od.xs[XS_ZDOT]}} & {8'd0, zerodot}) |
             ({32{od.xs[XS_MSEL]}} & {21'd0, mrd_sel}) | ({32{od.xs[XS_VOCW]}} & {26'd0, qv[5:0]}) |
             ({32{od.xs[XS_VOCS]}} & {26'd0, qv[11:6]});
        // SBL and SYB (sort RAM read data) only ever PASSX (asm.py checks): they join at the result
        // select below instead, off the adder and shifter (#677: -1.95 ns u_bl -> R)
        if (USORT) xo = xo | ({32{od.xs[XS_SNX]}} & {1'b0, s_nx[30:0]});   // (its sign: N, through s_sign)
        if (FF) xo = xo | ({32{od.xt[0]}} & x_c0) | ({32{od.xt[1]}} & x_c1) | ({32{od.xt[2]}} & x_c2) |
                         ({32{od.xt[3]}} & x_t0) | ({32{od.xt[4]}} & x_t1) |
                         ({32{od.xv[0]}} & x_vl) | ({32{od.xv[1]}} & {{16{acc[39]}}, acc[39:24]}) | ({32{od.xv[2]}} & acc[43:12]);
        yo = ({32{od.ys[YS_QB]}} & qb) | ({32{od.ys[YS_R] && RLEG}} & R) | ({32{od.ys[YS_IMM]}} & imm);
    end
    // one adder: X + Y (ADD), X - Y (SUB, MAX, MIN, flags), Y - X (RSUB)
    wire        sub_n = od.sub;   // and SLT: X - Y
    // Y - X is ~X + Y + 1: RSUB inverts X where SUB inverts Y, so the operands are not swapped; each inversion is in
    // its operand of the adder (no select before the adder). (od's decode: RSUB is a SUB.)
    // SCT is only used by ADD and SUB (asm.py checks). It goes straight to the adder.
`ifdef GXENG_RSUB_MUT
    wire        y_inv = sub_n;                                          // (mutant: RSUB inverts Y as well)
`else
    wire        y_inv = sub_n && !od.rsub;
`endif
    wire [31:0] ax_i  = (xo ^ {32{od.rsub}}) | (USORT ? ({32{od.xs[XS_SCT]}} & s_ct) : 32'd0);
    wire [31:0] ay_i  = yo ^ {32{y_inv}};
    // CLIPF (ACCX xsh 7, with ADD): out + trunc0(acc / 2^31): acc[62:31] is the floor; a negative acc with nonzero low
    // bits rounds toward zero by the adder's carry (the clip factor's product, plan-next §21 option C)
`ifdef GXENG_A31_MUT
    wire        a31c  = 1'b0;                      // mutant: floor, not toward zero
`else
    wire        a31c  = od.xa[4] && acc[63] && |acc[30:0];
`endif
    wire [32:0] sum   = {1'b0, ax_i} + {1'b0, ay_i} + {32'd0, sub_n | a31c};
    // signed minuend < subtrahend (X < Y; RSUB: Y < X): with the signs unlike, the minuend's sign (SCT's word is
    // positive: bit 31 is X's alone)
    wire        lt_s  = (xo[31] != yo[31]) ? xo[31] ^ od.rsub : sum[31];
    // one shifter: right by Y[4:0] with zero or sign fill; left as a right
    // shift of the reversed operand
    // FSH: the low word of {Y, X} >> kreg (kreg: 0..32, set by K4); the big-normal cull of the
    // geometry microcode (ucode.py, CULLBIG) uses MABS, K4 and FSH
    logic [5:0]  kreg;
    wire  [31:0] mabs_h = yo ^ {32{yo[31]}};
    wire  [7:0]  k4_nz  = {|xo[31:28], |xo[27:24], |xo[23:20], |xo[19:16], |xo[15:12], |xo[11:8], |xo[7:4], |xo[3:0]};
    logic [5:0]  k4_k;
    always_comb begin
        k4_k = 6'd0;
        for (int i = 0; i < 8; i++) if (k4_nz[i]) k4_k = 6'(4 * (i + 1));
    end
    // one funnel, no reversal: the low word of {hi[30:0], lo} >> a, a = 0..31. SHL by n is that funnel at
    // a = 31 - n (~n) over {x[31:1], x[0], 0...}; FSH's kreg = 32 (K4: 0, 4, .., 32) is Y itself (sh32)
    logic [31:0] sh_lo, sh_res, sh_f;
    logic [30:0] sh_hi;
    logic [4:0]  sh_a;
    logic [62:0] sh_input;
    logic [46:0] sh16;
    logic [38:0] sh8;
    logic [34:0] sh4;
    logic [32:0] sh2;
    // In the PAR2 dictionary the assembler gives each literal shift
    // count its own value as the immediate index. Use the B output
    // register directly and keep the full immediate ROM off this path.
    localparam bit SHIFT_INDEX = DICT && PAR_ON && PAR >= 2;
    // VFU: no up3 word shifts by QB or R (SHL, SHR and SAR take an immediate count; the check below), so the count is
    // the index bits alone, off the Y selects
    wire [4:0] shift_y = SHIFT_INDEX ? (VFU ? ub[B_IMI_LO +: 5] :
        (({5{od.ys[YS_QB]}} & qb[4:0]) | ({5{od.ys[YS_R] && RLEG}} & R[4:0]) |
         ({5{od.ys[YS_IMM]}} & ub[B_IMI_LO +: 5]))) : yo[4:0];
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && SHIFT_INDEX && od.ro[RO_SH] && !od.fsh && shift_y !== yo[4:0])
            $fatal(1, "gpu3d_gxeng: literal shift index differs from its immediate");
    // synthesis translate_on
    always_comb begin
        sh_hi  = od.fsh ? yo[30:0] : od.shl ? xo[31:1] : {31{od.sar && xo[31]}};
        sh_lo  = od.shl ? {xo[0], 31'd0} : xo;
        sh_a   = od.fsh ? kreg[4:0] : od.shl ? ~shift_y : shift_y;
        // Apply the widest shifts first. Each step keeps the low word and
        // just enough upper bits for the smaller shifts still to come.
        sh_input = {sh_hi, sh_lo};
        sh16 = sh_a[4] ? sh_input[62:16] : sh_input[46:0];
        sh8  = sh_a[3] ? sh16[46:8] : sh16[38:0];
        sh4  = sh_a[2] ? sh8[38:4] : sh8[34:0];
        sh2  = sh_a[1] ? sh4[34:2] : sh4[32:0];
        sh_f = sh_a[0] ? sh2[32:1] : sh2[31:0];
        sh_res = (od.fsh && kreg[5]) ? yo : sh_f;
    end
    // the logic unit (RO_LG): bit {x, y} of od.lgt
    logic [31:0] lg_res;
    always_comb for (int k = 0; k < 32; k++) lg_res[k] = od.lgt[{xo[k], yo[k]}];
    logic [31:0] res;
    // one-hot result select (od.ro): ADD, SUB, RSUB the sum; SHL, SHR, SAR, FSH the shifter; AND, OR, XOR,
    // BIC, PASSX and the unused codes the logic unit
    // the compare lt_s (the end of the sum's carry chain, #842: u_rfa -> R) selects last, between the
    // MAX/MIN/SLT terms for either outcome, so it passes one LUT on its way to R
    wire [31:0] res_e = ({32{od.ro[RO_SUM]}} & sum[31:0]) | ({32{od.ro[RO_LG]}} & lg_res) |
                 ({32{od.ro[RO_SH]}} & sh_res) |
                 ({32{od.ro[RO_SX16]}} & {{16{xo[15]}}, xo[15:0]}) | ({32{od.ro[RO_SX11]}} & {{21{xo[10]}}, xo[10:0]}) |
                 ({32{od.ro[RO_MABS]}} & {mabs_h[30:0], xo[31] ^ yo[31]}) |
                 ({32{od.ro[RO_K4]}} & {26'd0, k4_k}) |
                 // PU reads are PASSX (asm.py). All PU words fit in 11 bits (PU_CM's NP and NV + LN in 13),
                 // so their result sign is already zero on the flag path.
                 (FF && PU ? ({32{od.xt[5]}} & pu_q) : 32'd0) |
                 (USORT ? ({32{od.xs[XS_SBL]}} & {1'b0, s_bl[30:0]}) | ({32{od.xs[XS_SYB]}} & {1'b0, s_yb[30:0]}) : 32'd0);
    wire [31:0] res_l1 = ({32{od.ro[RO_MAX]}} & yo) | ({32{od.ro[RO_MIN]}} & xo) | {31'd0, od.ro[RO_SLT]};
    wire [31:0] res_l0 = ({32{od.ro[RO_MAX]}} & xo) | ({32{od.ro[RO_MIN]}} & yo);
    assign res = res_e | (lt_s ? res_l1 : res_l0);
    // N's sign bit beside the result's selects, in the style of aea5c1cc (the E result at the last
    // mux): the RC6 1asR critical path is the ROM's b_q -> xo -> the funnel shifter -> res[31] -> fn
    // (#2118 -0.214 ns, 11 levels; #2102 2asR -0.076 the same). fn_n is res[31]'s own expression at
    // bit 31 - the one-hot AND-OR of res_e's terms, lt_s' MAX/MIN mux last - so the register's cone
    // does not pass through the result's final OR: two LUTs after the shifter, not three.
    // Quartus shares the cones; the fit decides, so the effect is the fit's to read.
`ifdef GXENG_FN_MUT
    wire fn_e = od.ro[RO_SUM] & sum[31];      // (mutant: only the adder's term kept)
`else
    wire fn_e = (od.ro[RO_SUM] & sum[31]) | (od.ro[RO_LG] & lg_res[31]) | (od.ro[RO_SH] & sh_res[31]) |
                (od.ro[RO_SX16] & xo[15]) | (od.ro[RO_SX11] & xo[10]) |
                (od.ro[RO_MABS] & (xo[31] ^ yo[31]));
    // (USORT: SBL's and SYB's signs are not here: a flag-setting read of a sort-table word takes N from s_sign
    // (fl_sort), so fn_n is not used then)
`endif
    wire fn_n = fn_e | (lt_s ? (od.ro[RO_MAX] & yo[31]) | (od.ro[RO_MIN] & xo[31])
                             : (od.ro[RO_MAX] & xo[31]) | (od.ro[RO_MIN] & yo[31]));
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && FF && PU && od.xt[5] &&
            (b_aop != 5'(AOP_PASSX) || res != pu_q || pu_q[31:13] != '0 || fn_n))
            $fatal(1, "gpu3d_gxeng: PU read did not pass its result and sign unchanged");
    always_ff @(posedge clk)
        if (!rst && CMX && FF && PU && od.xt[5] && t_imm[3:0] == 4'd8)
            $fatal(1, "gpu3d_gxeng: a PU_CM image reads NCONS (pu_q 8 is not built)");
    // synthesis translate_on
    logic signed [31:0] ma, mb;
    // MB's next value (FF: MB3 is CurVertex's latch by row, then 0x1000 for rows 3 and 7); a1x's lane blocks take it
    // into their own input registers, beside mb
    // the MB3 operand: CurVertex's latch by row, 0x1000 for row 3; SPLIT: the front's transform's row while it steps
    // (the microcode's MB3 steps come only while the front is drained)
`ifdef GXENG_SP_MB3_MUT
    wire  [1:0]  mb3_r = v_row[1:0];                                          // (mutant: the front's row not taken)
`else
`ifdef GXENG_TG3_MUT
    wire  [1:0]  mb3_t = 2'd0;                                                // (mutant: x for every row)
`else
    wire  [1:0]  mb3_t = 2'(tx_k - 3'd1);                                     // (TG3: the sequence's row)
`endif
    wire  [1:0]  mb3_r = DSX ? ds_k : TVX ? (!f_lo ? v_row[1:0] : tx_on ? mb3_t : hs_row[1:0]) : (SP && f_lo && !tx_on) ? hs_row[1:0] : v_row[1:0];
`endif
    wire  [15:0] mb3_s = mb3_r == 2'd3 ? 16'h1000 : at_v[mb3_r];
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && SP && f_lo && !tx_on && b_mb == MB_MB3 && b_acc != 3'(ACC_NONE))
        $error("gpu3d_gxeng SPLIT: a microcode MB3 step beside the front's transform (upc %03x)", upc);
    // synthesis translate_on
`endif
    wire  signed [31:0] ma_n = (FF && !M3X && (v_opo || (tx_on && !SP))) ? vm0_q : cl_mo ? cl_ma : b_ma ? R : qa;   // MA's next value (a4's blocks take it too; FF_TC1: lane 0's row)
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && !RLEG && (b_ys == 2'(YS_R) || b_mb == 2'(MB_R) || a_xop == 3'(X_LCR) || !CUX && a_cond == 5'(C_DSR)))
        $error("gpu3d_gxeng: a word selects a leg the clip unit's images leave out (upc %03x)", upc);
    // synthesis translate_on
`endif
`ifndef SYNTHESIS
    // synthesis translate_off
    // M32: what its image must not do (tools/gxasm/ucode.py checks the image itself): test a condition left out here, use X3, take MB3 or R
    // for the scalar MAC, or step it with the lanes' codes
    localparam logic [31:0] M3_NC = 32'd1 << C_A63 | 32'd1 << C_AZ | 32'd1 << C_NFIT | 32'd1 << C_DBUSY | 32'd1 << C_SORTBUSY | 32'd1 << C_LBUSY | 32'd1 << C_PSTEP |
                                    32'd1 << C_TEX3 | 32'd1 << C_VBUSY | 32'd1 << C_VARM | 32'd1 << C_PFIT | 32'd1 << C_PTF | 32'd1 << C_C | 32'd1 << C_OBUSY;
    always_ff @(posedge clk) if (!rst && M3X) begin
        if (!NX && (a_nx == NX_JC || a_nx == NX_JNC) && M3_NC[a_cond]) $error("gpu3d_gxeng M32: condition %0d, which this image's engine leaves out (upc %03x)", a_cond, upc);
        if (a_rax == 2'd3 || a_rbx == 2'd3 || a_wx == 2'd3) $error("gpu3d_gxeng M32: X3, which this image's engine leaves out (upc %03x)", upc);
        if (!v_opo && b_acc != 3'(ACC_NONE) && b_mb != 2'(MB_QB) && b_mb != 2'(MB_IMM)) $error("gpu3d_gxeng M32: a scalar product with MB %0d (upc %03x)", b_mb, upc);
        if (v_opo && b_mb != 2'(MB_QB) && b_mb != 2'(MB_MB3)) $error("gpu3d_gxeng M32: a lane step with MB %0d (upc %03x)", b_mb, upc);
    end
    // synthesis translate_on
`endif
    // MS: a projection word v as hi << 16 + lo, lo = v[15:0] sign-extended (CLIPL's rows 11 and 12)
`ifdef GXENG_MSO_MUT
    wire  [15:0] qb_hi = qb[31:16];                       // (mutant: no carry from a negative lo)
`else
    wire  [15:0] qb_hi = qb[31:16] + 16'(qb[15]);
`endif
    wire  signed [31:0] mb_n = M3X ? (cl_mo ? cl_mb : (b_mb == 2'(MB_IMM)) ? imm : qb) : (tx_on && !SP) ? tx_mb : cl_mo ? cl_mb : (RLEG && b_mb == MB_R) ? R : (b_mb == MB_IMM) ? imm :
                               (FF && b_mb == MB_MB3) ? {{16{mb3_s[15]}}, mb3_s} :
                               (MSX && ms_sp[0]) ? {{16{qb[15]}}, qb[15:0]} : (MSX && ms_sp[1]) ? {{16{qb_hi[15]}}, qb_hi} : qb;
    logic signed [63:0] pr;
    logic [2:0] acc_m, acc_a;
    // NALU: R's low 17 bits X + Y, X + (R & Y), (R & ~X) + Y or Y - R, one cell a bit; its other bits 0 or those of the word copied. X: a
    // register (the polygon unit's, by pu_sel, a sort table's, the outcodes of the last vertex), port A, a lane's sum or P
    logic [31:0] n_res;
    generate if (NX) begin : g_nalu
        logic [16:0] n_x;
        always_comb begin
            case (n_xl)
                2'd0:    n_x = n_ps[3] != n_ps[2] ? pu_q[16:0] :
                               n_ps[3] ? (n_ps[1] ? (n_ps[0] ? s_yb[16:0] : s_nx[16:0]) : n_ps[0] ? {s_bl[31], s_bl[15:0]} : s_ct[16:0]) :
                               {11'd0, vweak & {6{n_ps[0]}}};
                2'd1:    n_x = qa[16:0];
                2'd2:    n_x = vx_q[16:0];
                default: n_x = P[16:0];
            endcase
        end
`ifdef GXENG_NMD_MUT
        wire [16:0] n_a = n_md[1] ? n_md[0] ? ~R[16:0] : R[16:0] & n_x : n_x;                      // (mutant: AND in place of BIC)
`else
        wire [16:0] n_a = n_md[1] ? n_md[0] ? ~R[16:0] : R[16:0] & ~n_x : n_x;
`endif
        wire [16:0] n_b = n_md == 2'd1 ? R[16:0] & n_y : n_y;
`ifdef GXENG_NC_MUT
        wire [16:0] n_r17 = n_a + n_b;                                                             // (mutant: Y - R one low)
`else
        wire [16:0] n_r17 = n_a + n_b + 17'(n_md == 2'd3);
`endif
        assign n_res[16:0]  = n_r17;
        assign n_res[31:17] = n_uh == 2'd1 ? qa[31:17] : n_uh == 2'd2 ? vx_q[31:17] : n_uh == 2'd3 ? P[31:17] : 15'd0;
`ifndef SYNTHESIS
        // synthesis translate_off
        // what its image must not do: test a condition the engine does not have, use X3 or another index operation, take an index address while
        // a unit reads, or a vertex's outcodes while they are made
        localparam logic [31:0] N_CS = 32'd1 << NC_R0 | 32'd1 << NC_R12 | 32'd1 << NC_R13 | 32'd1 << NC_R16 | 32'd1 << NC_SEL | 32'd1 << NC_MB0 | 32'd1 << NC_MB1 |
                                       32'd1 << NC_SEND | 32'd1 << NC_OCMZ | 32'd1 << NC_ZDC | 32'd1 << NC_ZDR | 32'd1 << NC_PVF | 32'd1 << NC_SIMP | 32'd1 << C_MREQ | 32'd1 << C_SWAPGO |
                                       32'd1 << C_DIRTY | 32'd1 << C_SDRAW | 32'd1 << C_PTRIV | 32'd1 << C_FRUN | 32'd1 << C_MFIT | 32'd1 << C_DSC | 32'd1 << C_CLW;
        always_ff @(posedge clk) if (!rst) begin
            if ((a_nx == NX_JC || a_nx == NX_JNC) && !N_CS[a_cond]) $error("gpu3d_gxeng NALU: condition %0d (upc %03x)", a_cond, upc);
            if (a_xop == X_ADDX || a_xop == X_MOVX || a_xop == X_LCR || (a_xop == X_SETX || a_xop == X_SETXI) && (a_xarg[1:0] == 2'd0 || a_xarg[1:0] == 2'd3))
                $error("gpu3d_gxeng NALU: index operation %0d, %02x (upc %03x)", a_xop, a_xarg, upc);
            if (a_xop == X_SETXI && u_rd) $error("gpu3d_gxeng NALU: an index address beside a unit's read (upc %03x)", upc);
            if (n_xl == 2'd0 && n_ps == 4'(NPS_VW) && vst != 4'd0 && vst != 4'd7) $error("gpu3d_gxeng NALU: a vertex's outcodes read at step %0d (upc %03x)", vst, upc);
            if (b_acc == 3'(ACC_SUB) || b_mb != 2'(MB_QB) && b_acc != 3'(ACC_VLD) && b_acc != 3'(ACC_VADD)) $error("gpu3d_gxeng NALU: lane step %0d, factor %0d (upc %03x)", b_acc, b_mb, upc);
        end
        // synthesis translate_on
`endif
    end else begin : g_nonalu
        assign n_res = '0;
    end endgenerate
    always_ff @(posedge clk) begin
        R <= NX ? n_res : res;
        if (od.ro[RO_K4]) kreg <= k4_k;
        fl_p <= b_fl && !fl_sort;
        fz_h <= fz;
        if (b_fl && !fl_sort) begin
            fn <= fn_n;
            fc <= !sum[32];            // minuend < subtrahend unsigned (a subtraction's borrow)
            flt <= lt_s;
        end
        // USORT: a sort-table operand's flags (PASSX only) are tested for N alone (ucode.py SWALK, SMAN):
        // N straight from the table's sign, the other flags kept (#483: sort RAM -> fzb)
        if (b_fl && fl_sort) fn <= s_sign;
        // FF: the scalar MAC is the vector MAC's lane 0: a vector step multiplies lane 0's row
        ma <= ma_n;
        // FF: MB3 (vector MAC) is CurVertex's latch by row, then 0x1000 (rows 3 and 7)
        mb <= mb_n;
        pr <= ma * mb;
        if (rst) begin acc_m <= ACC_NONE; acc_a <= ACC_NONE; we_m <= 1'b0; out_m <= O_NONE; end
        else begin acc_m <= (tx_on && !SP) ? (tx_k == 3'd1 ? 3'(ACC_VLD) : 3'(ACC_VADD)) : cl_mo ? 3'(ACC_LD) : M3X && v_opo ? 3'(ACC_NONE) : b_acc; acc_a <= acc_m; we_m <= we_o; out_m <= b_out; end
        sm_m <= b_xsh;
        wa_m <= wa_o;
    end

    // ------------------------------------------------------------------
    // outcodes of a transformed vertex: its position words leave the transform
    // with out = VPOS (x, y, z, then w; the write address names the group).
    // One adder works through the six sums comp - w and comp + w; the result
    // is two bits per plane, in the layout of OCV (x>w, y>w, z>w, x<-w, y<-w,
    // z<-w): outside at all, and outside by at least 7 (not for z > w), the
    // latter only when every coordinate is inside +-2^29 (ucode.py, "Trivial
    // reject"). Microcode reads them with XS = VOCW / VOCS, addressed by X1;
    // ready 8 clocks after the w word.
    // ------------------------------------------------------------------
    logic [31:0] vcx, vcy, vcz, vw;     // vcx..vcz: !SMALL (SMALL: x, y, z in an MLAB, u_vc)
    logic [2:0]  vg29;                  // SMALL: g29 of x, y, z as written
    // the stepper counts 0..7 (a w word starts it at 1, it stops at 0 after 7): a 3-bit register, vst its 4-bit view
    logic [2:0]  vsq;
`ifdef GXENG_VSQ_MUT
    wire  [3:0]  vst = {vsq[2], vsq};                    // (mutant: 4..7 seen as 12..15)
`else
    wire  [3:0]  vst = {1'b0, vsq};
`endif
    wire  [3:0]  vst_n;                 // vst's next value (below: the register and VC_M10K's lookahead take it)
    // the position words in M: the microcode's (out = VPOS) or, SPLIT, the front's (never in the same clock: the front writes
    // only in clocks the microcode does not); vp_o3: a w word a clock ahead (VC_M10K's lookahead)
    wire         vp_m  = out_m == O_VPOS || (SP && f_w && f_vp);
    // SPLIT: the register file's write port: the microcode's position words are its writes (we_m, R at wa_m), the
    // front's are its own (f_w, with no microcode or lighting-unit write beside them); read only with vp_m
`ifdef GXENG_SP_VPD_MUT
    wire  [10:0] vp_wa = SP ? rf_wa : wa_m;
    wire  [31:0] vp_d  = SP ? fu_cwd : R;                                     // (mutant: the wrong write source)
`else
    wire  [10:0] vp_wa = W2X ? rf_wa2 : SP ? rf_wa : wa_m;
    wire  [31:0] vp_d  = W2X ? rf_wd2 : SP ? rf_wd : R;
`endif
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && SP && out_m == O_VPOS && !we_m) $error("gpu3d_gxeng SPLIT: a position word without its write");
    always_ff @(posedge clk) if (!rst && W2X && out_m == O_VPOS && (lu_w2 || f_u2)) $error("gpu3d_gxeng RF_W2: a position word beside the second write");
    always_ff @(posedge clk) if (!rst && pair2 && (lu_w2 || !f_u2 || !we_m || !(wa_m[10:4] == FF_A_POS[10:4] || wa_m[10:9] == 2'b10)))
        $error("gpu3d_gxeng: a pair copy to %03x, beside the second write (%0d %0d) or without the first", wa_m, lu_w2, f_u2);
    always_ff @(posedge clk)
        if (!rst && W2X && LUNIT && we_m && (lu_w2 || f_u2 || fu_w2) &&
            (wa_m[10:4] == LU_A_VEC[10:4] || !BEGX && wa_m == LU_A_CATTR || wa_m == LU_A_USETAB || (wa_m >= LU_A_MEMI && wa_m < LU_A_MEMI + 11'd3) ||
             wa_m[10:6] == LU_A_LIGHT[10:6] || wa_m[10:7] == LU_A_SHIN[10:7]))
            $error("gpu3d_gxeng RF_W2: the lighting unit misses the write to %03x", wa_m);   // (BEGX: its light mask is the front's)
    // synthesis translate_on
`endif
    wire         vp_o3 = (b_out == 4'(O_VPOS) && wa_o[1:0] == 2'd3) || (SP && f_vp_o && f_vp_oa == 2'd3);
    logic [4:0]  vg;
    logic        vok;
    logic [5:0]  vweak, vstrong;
    function automatic logic g29(input logic [31:0] c);
        g29 = c[31] == c[30] && c[30] == c[29];
    endfunction
    wire [3:0]  vi    = vst - 4'd1;                      // 0..5: x-w, x+w, y-w, y+w, z-w, z+w
    // a w word in M starts the stepper at 1; it steps 1..7 and stops at 0
`ifdef GXENG_NXT_MUT
    assign vst_n = vp_m && vp_wa[1:0] == 2'd3 ? 4'd1 : vst == 4'd0 ? 4'd0 : vst + 4'd1;   // (mutant: no stop at 7)
`else
    assign vst_n = vp_m && vp_wa[1:0] == 2'd3 ? 4'd1 : vst == 4'd0 || vst == 4'd7 ? 4'd0 : vst + 4'd1;
`endif
    // FWT: the unit busy in the next clock (vst_n != 0) for the front's choice of a word: the front's own w word is known a clock ahead (f_w3), and
    // no other unit has the second port's address beside a microcode's position word
`ifdef GXENG_FWT_MUT
    wire        vst_b = out_m == O_VPOS && wa_m[1:0] == 2'd3 || vsq != 3'd0 && vsq != 3'd7;           // (mutant: not after the front's own w)
`else
    wire        vst_b = f_w3 || out_m == O_VPOS && wa_m[1:0] == 2'd3 || vsq != 3'd0 && vsq != 3'd7;
`endif
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && FWX && vst_b != (vst_n != 4'd0)) $error("gpu3d_gxeng FWT: the outcode unit busy %0d, its count goes to %0d", vst_b, vst_n);
    // synthesis translate_on
    wire [31:0] vcomp;
    logic [31:0] vcomp_r;               // VC_M10K: u_vc's word, registered
    generate if (SMALL && VC_M10K) begin : g_vcm
        // vst one and two clocks on (as the always_ff below steps it: a w word in M starts it at 1, which
        // out_m, wa_m show one clock ahead as b_out, wa_o); the comparand is x, y, z by (vst - 1) / 2
        wire [3:0] vst1 = vst_n;
        // the word of vst2 - 1, vst2 = vst1 + 1, without the + 1 and - 1: vst1's own. Idle (0) or at its last step (7)
        // it rests on word 0, which a start reads: a w word comes in no other step (checked below), so the address
        // needs no look at the output port (vp_o3 here was the path out of gxlight and gxfu that missed timing in
        // #4082 and #4089)
`ifdef GXENG_VCR2_MUT
        wire [1:0] vr2  = vst1 == 4'd0 || vst1 == 4'd7 ? 2'd3 : vst1[2:1];                // (mutant: a start reads word 3, not 0)
`elsif GXENG_VCR3_MUT
        wire [1:0] vr2  = vst1 == 4'd0 ? 2'd0 : vst1[2:1];                                // (mutant: a start right after a vertex reads word 3)
`else
        wire [1:0] vr2  = vst1 == 4'd7 ? 2'd0 : vst1[2:1];
`endif
        logic [31:0] vc_q;
        gpu3d_ram #(.W(32), .AW(2), .STYLE("M10K, no_rw_check")) u_vc (.clk, .we(!rst && vp_m && vp_wa[1:0] != 2'd3),
                                           .waddr(vp_wa[1:0]), .wdata(vp_d), .raddr(vr2), .rdata(vc_q));
        always_ff @(posedge clk) vcomp_r <= vc_q;
        assign vcomp = vcomp_r;
`ifndef SYNTHESIS
        // synthesis translate_off
        // the MLAB's read as it was, against the M10K word while the stepper uses it
        logic [31:0] vc_s;
        gpu3d_lram #(.W(32), .AW(2)) s_vc (.clk, .we(!rst && vp_m && vp_wa[1:0] != 2'd3), .waddr(vp_wa[1:0]),
                                           .wdata(vp_d), .raddr(vi[2:1]), .rdata(vc_s));
        always_ff @(posedge clk)
            if (!rst && vp_o3 && vst1 != 4'd0 && vst1 != 4'd7) $error("gpu3d_gxeng VC_M10K: a w word at step %0d", vst1);
        always_ff @(posedge clk)
            if (!rst && vst != 4'd0 && vst != 4'd7 && vcomp != vc_s)
                $error("gpu3d_gxeng VC_M10K: vst %0d: M10K %08x, MLAB %08x", vst, vcomp, vc_s);
        // synthesis translate_on
`endif
    end else if (SMALL) begin : g_vc
        gpu3d_lram #(.W(32), .AW(2)) u_vc (.clk, .we(!rst && vp_m && vp_wa[1:0] != 2'd3), .waddr(vp_wa[1:0]),
                                           .wdata(vp_d), .raddr(vi[2:1]), .rdata(vcomp));
    end else begin : g_vcr
        assign vcomp = vi[2:1] == 2'd0 ? vcx : vi[2:1] == 2'd1 ? vcy : vcz;
    end endgenerate
    wire        vadd  = vi[0];
    wire [32:0] vr    = {vcomp[31], vcomp} + (vadd ? {vw[31], vw} : ~{vw[31], vw}) + {32'd0, !vadd};
    wire [32:0] vnr   = ~vr;
    wire        v_pw  = !vr[32] && vr[31:0] != 32'd0;           // comp > w
    wire        v_ps  = !vr[32] && (vr[31:3] != 29'd0 || vr[2:0] == 3'd7);
    wire        v_nw  = vr[32];                                  // comp < -w
    wire        v_ns  = vr[32] && (vnr[31:3] != 29'd0 || vnr[2:1] == 2'd3);
    wire        vwe   = vst == 4'd7;
    wire [5:0]  vweak_n   = vweak   | (vst != 4'd0 && vst != 4'd7 ? (vadd ? 6'(v_nw) << (3 + vi[2:1]) : 6'(v_pw) << vi[2:1]) : 6'd0);
    wire [5:0]  vstrong_n = vstrong | (vst != 4'd0 && vst != 4'd7 ? (vadd ? 6'(v_ns) << (3 + vi[2:1]) : (vi[2:1] == 2'd2 ? 6'd0 : 6'(v_ps) << vi[2:1])) : 6'd0);
`ifndef SYNTHESIS
    // synthesis translate_off
    // an outcode read of the group whose outcodes are still being computed (ready 8 clocks after its w word)
    always_ff @(posedge clk)
        if (!rst && (od.xs[XS_VOCW] || od.xs[XS_VOCS]) && vst != 4'd0 && xr1[8:4] == vg)
            $error("gpu3d_gxeng: outcodes of group %0d read before they are ready", vg);
    // synthesis translate_on
`endif
    // The outcode table u_voc is read only through XS = VOCW / VOCS. With PU no reachable control-store word
    // selects them: the polygon unit keeps groups 0..3's outcodes itself (oc, below), CULLOK is not assembled,
    // and OCVH (ucode.py) has no caller (asm.py's reachability from RESET, the handler table and the fixed
    // entries over the uf, up1 and up2 images: only OCVH's two words are unreached, and VOCW / VOCS appear in no
    // other word). So with PU the table is not built and qv is 0 (1 M10K; docs/plan-next.md "RC12b 3D room")
    generate if (!PU) begin : g_voc
        gpu3d_ram #(.W(12), .AW(5), .STYLE(VOC_M10K ? "M10K" : "MLAB")) u_voc (.clk, .we(vwe), .waddr(vg),
                                             .wdata({vstrong & {6{vok}}, vweak}), .raddr(xr1[8:4]), .rdata(qv));
    end else begin : g_novoc
        assign qv = 12'd0;
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk)
            if (!rst && (od.xs[XS_VOCW] || od.xs[XS_VOCS]))
                $error("gpu3d_gxeng: VOCW/VOCS executed with PU (u_voc is not built; upc %03x)", upc);
        // synthesis translate_on
`endif
    end endgenerate
    always_ff @(posedge clk) begin
        if (rst) vsq <= 3'd0;
        else begin
            vsq <= vst_n[2:0];
            if (vst != 4'd0) begin
                vweak <= vweak_n; vstrong <= vstrong_n;
            end
            if (vp_m) case (vp_wa[1:0])
                2'd0: begin if (!SMALL) vcx <= vp_d; vg29[0] <= g29(vp_d); end
                2'd1: begin if (!SMALL) vcy <= vp_d; vg29[1] <= g29(vp_d); end
                2'd2: begin if (!SMALL) vcz <= vp_d; vg29[2] <= g29(vp_d); end
                default: begin
                    vw <= vp_d; vg <= vp_wa[8:4]; vweak <= 6'd0; vstrong <= 6'd0;
                    vok <= (SMALL ? &vg29 : g29(vcx) && g29(vcy) && g29(vcz)) && g29(vp_d);
                end
            endcase
        end
    end

    // GX_PAR TEST: the test results' words shadowed from the register-file writes; gpu3d_geom serves POS_TEST and
    // VEC_TEST reads from them once no test is in flight (its tpend), without the engine's MMIO service
    // a3 (docs/gx-area-map.md): the six words in an MLAB (8 x 32; POSTEST is 8-aligned), read by gpu3d_geom's word
    // address, in place of 192 registers and geom's word mux. The reset no longer clears them: the reset microcode's
    // register-file clear (RCLR, 0x000-0x3FF) writes them 0 through the same snoop before any command runs.
    // The words are slot group 7's 8-13 (ucode.py POSTEST), which its vertices' words (the front's T, the finish unit's
    // FX, FY, W1, W2) also write: the shadow takes only the microcode's writes from a POS_TEST or VEC_TEST pop to its
    // TDONE (and the reset's, before the microcode's first pop), so a result stays until the next test, as on the DS
    generate if (PTEST) begin : g_tres
        logic t_on;                     // a test's handler runs (popped, its TDONE not yet out)
        logic t_rst;                    // the reset's microcode runs (no pop yet)
        always_ff @(posedge clk)
            if (rst) begin t_on <= 1'b0; t_rst <= 1'b1; end
            else begin
                if (pop) t_rst <= 1'b0;
                if (popu && (e_hidx == PX_HPOS || e_hidx == PX_HVEC)) t_on <= 1'b1;
                else if (out_m == O_TDONE) t_on <= 1'b0;
            end
`ifdef GXENG_TST_MUT
        wire tw = rf_we && rf_wa[10:3] == PX_A_POSTEST[10:3] && rf_wa[2:0] < 3'd6;                                  // (mutant: every write)
`else
        wire tw = rf_we && we_m && (t_on || t_rst) && rf_wa[10:3] == PX_A_POSTEST[10:3] && rf_wa[2:0] < 3'd6;
`endif
`ifndef ALTERA_RESERVED_QIS
        // synthesis translate_off
        // +tstmon: writes to the results' words that are not a test's (what GXENG_TST_MUT would let through)
        int tst_oth = 0;
        always_ff @(posedge clk) if (!rst && rf_we && rf_wa[10:3] == PX_A_POSTEST[10:3] && rf_wa[2:0] < 3'd6 && !(we_m && (t_on || t_rst))) begin
            tst_oth <= tst_oth + 1;
            if ($test$plusargs("tstmon") && tst_oth < 20) $display("tstmon: word %0d written, microcode %0d", rf_wa[2:0], we_m);
        end
        // synthesis translate_on
`endif
`ifdef GXENG_A3_MUT
        gpu3d_lram #(.W(32), .AW(3)) u_tst (.clk, .we(tw), .waddr(rf_wa[2:0] + 3'd1), .wdata(rf_wd), .raddr(tst_ra), .rdata(tst_q));   // (mutant: word + 1)
`else
        // (an M10K, read synchronously: gpu3d_geom holds tst_ra from the read's request and takes the word a clock or
        // more later, once tpend is 0; its a3 check compares every word taken with the registers it replaced)
        gpu3d_lram #(.W(32), .AW(3), .SY(1'b1)) u_tst (.clk, .we(tw), .waddr(rf_wa[2:0]), .wdata(rf_wd), .raddr(tst_ra), .rdata(tst_q));
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        // the registers it replaces, read the same way: equal whenever gpu3d_geom takes the word (dbg_tst_chk)
        logic [191:0] tst_res;
        always_ff @(posedge clk)
            if (rst) tst_res <= '0;
            else for (int k = 0; k < 6; k++) if (tw && rf_wa[2:0] == 3'(k)) tst_res[32 * k +: 32] <= rf_wd;
        wire [31:0] tst_old = tst_res[32 * tst_ra +: 32];
        // synthesis translate_on
`endif
    end else begin : g_notres
        assign tst_q = '0;
    end endgenerate

    // ------------------------------------------------------------------
    // PU: the polygon unit (docs/geometry-redesign.md "Polygon unit"; ucode.py PU). It keeps what the
    // microcode's VADV and SVSUB kept in the register file: VertexNumInPoly (vn), the slot order (s: slot ->
    // vertex group 0..3, TempVertexBuffer's swaps), NumConsecutivePolygons' parity (nc), with PolygonMode and
    // the last strip polygon's reuse flag snooped from the register-file writes (BEGIN, PREJ, COMMIT; the
    // reset's SLOT words). The transform's last instruction steps it (jc PSTEP): a completed polygon latches
    // its slots as SubmitPolygon sees them (pl: SVSUB's rotation before the call) and takes the rotation after
    // it at once. The outcodes of groups 0..3 are kept as the outcode unit writes them (u_voc's words); the
    // polygon's list (CULLOK: slots 0..3, or groups 4 and 5 then slots 2, 3 when the last strip polygon left its
    // two vertices there) gives OCM, SA and the trivial reject. Registers for the microcode (pu_q): 0-3 LA,
    // 4 LN, 5 CS, 6 OCM, 7 SA, 8 NCONS, 9 the next vertex's group (ucode.py PU_*)
    // ------------------------------------------------------------------
    generate if (PU) begin : g_pu
        logic [1:0]  pm, vn;
        logic        nc, lr, cs;
        logic [1:0]  s [4];
        logic [2:0]  pl [4];                            // the microcode's polygon's list groups (SPLIT: 0-7)
        // registers, not RAM: with SPLIT's 8 groups Quartus rebuilt the 4 read ports (oc[pl[k]]) from the registers as
        // 4 AUTO 8x12 RAMs in M10K, 309 of the device's 308 (#3577), whether declared with ramstyle "logic" (#3584) or
        // packed (#3595). With SPLIT they clear at reset (below), which a RAM cannot: a group's outcodes are always
        // written by its vertex before a polygon's list reads them, so the clear is never seen
        logic [7:0][11:0] oc;
        // SPLIT: the vertices' groups, held until the microcode's polygon jobs that read them end. Separate polygons: a
        // free group of 0-7 (busy), freed when its polygon's job ends; only a polygon's completing vertex
        // may take 6 or 7, so no open vertex is there when a stop runs (BOX_TEST's corners are groups 6-7). Strips: a
        // ring of groups 0-3, freed in order (a job frees its oldest vertex, a quad strip's two oldest; a strip's last
        // groups at BEGIN, which drains): its last vertices stay open across stops, and groups 4-5 are the clip's copies
        // of its reused pair (COPYV, in a job). The slots keep their rotation (SVSUB); each names its vertex's group
        logic [7:0]  busy;                  // separate polygons: the groups in use
        logic [7:0]  fmask;                 // ... the ones a job ending this clock frees (the choice below sees them free:
                                            // the dispatch takes a stopped vertex's group, X1, in the job's last DISP)
        logic [2:0]  rt;                    // strips: the ring's next group
        logic [3:0]  rn;                    // strips: its groups in use (the open polygon's and those of the jobs to come)
        logic [2:0]  sg [4];                // the slots' groups
        logic [2:0]  pcq [4];               // the groups each polygon handed on frees, oldest first
        logic [1:0]  pqr, pqw;
        // the microcode runs a polygon job (simulation only: the checks below). A job's end (je: the DISP at SUBPR)
        // always follows its start: SUBP's only predecessors are the transforms' jc PSTEP (taken: pu_step with
        // pu_done), SUBPR is reached only as the return of SUBP's call or of a token's DISP (which pushes it), and with
        // SPLIT every job's groups are the ring's; so the frees take je alone (no bvalid, bring flags in the hardware)
        logic        bvalid;
        logic        jnc;                   // the job's NumConsecutivePolygons parity (as at its step)
        logic        s_tp_d;                // a polygon token's DISP was last clock
        always_ff @(posedge clk) s_tp_d <= !rst && s_tp;
        // PU_CM: the words COMMIT reads, snooped as they are written (the list's first four groups, LN, CS, POOL), and its
        // decisions (below)
        logic [4:0]  cm_la [4];
        logic [3:0]  cm_ln;
        logic [1:0]  cm_cs;
        logic        cm_pmv;                // POOL moved past the first clip group: the clip took new vertices
        logic [12:0] cm_nvln;               // NV + LN (pu PU_NVLN), a clock after either moves
        logic        cm_reuse;              // the next strip polygon reuses two of this one's vertices (LSREUSE)
        logic [4:0]  cm_p0, cm_p1;          // ... their groups (SLOT 4, 5)
        wire         rg = SP;               // the ring is in use
        // VREF: the reused pair's list words (SLOT 4 and 5: references, or groups 4 and 5 as COPYV leaves them)
        // Kept as their groups (bits 8:4): the words are read only with clipstart 1 (pu_q's LA 0, 1), and LSREUSE is
        // set to 1 only by COMMIT's CMEND right after it writes SLOT 4 and 5 from T and T + 1, list words (LA), which
        // are group addresses 0x200 + 16 g (gpu3d_gxfu snoops them as wd[8:4] too); the reset's RCLR zeros come with
        // LSREUSE 0. A simulation check compares the full words wherever they are read
        logic [4:0]  r45g [2];
        logic [10:0] r45 [2];
        always_comb for (int k = 0; k < 2; k++) r45[k] = {2'b01, r45g[k], 4'd0};
        always_ff @(posedge clk)
            if (rst) begin r45g[0] <= 5'd4; r45g[1] <= 5'd5; end
            else if (CMX && cm_o) begin if (cm_reuse) begin r45g[0] <= cm_p0; r45g[1] <= cm_p1; end end   // PU_CM: COMMIT's
`ifdef GXENG_R45_MUT
            else if (rf_we && rf_wa == PU_A_SLOT + 11'd4) r45g[0] <= rf_wd[9:5];        // (mutant: the group one bit off)
`else
            // CMX: SLOT 4 and 5 are written only by the reset (RCLR, then RSTI's grp(4), grp(5): the reset values) and
            // by COMMIT (cm_o): no snoop (aa-grind 2026-12-19; the VREF check below still snoops them in simulation)
            else if (!CMX && rf_we && rf_wa == PU_A_SLOT + 11'd4) r45g[0] <= rf_wd[8:4];
`endif
            else if (!CMX && rf_we && rf_wa == PU_A_SLOT + 11'd5) r45g[1] <= rf_wd[8:4];
`ifndef SYNTHESIS
        // synthesis translate_off
        logic [10:0] r45s [2];
        always_ff @(posedge clk) begin
            if (rst) begin r45s[0] <= 11'h240; r45s[1] <= 11'h250; end
            else if (CMX && cm_o) begin if (cm_reuse) begin r45s[0] <= {2'b01, cm_p0, 4'd0}; r45s[1] <= {2'b01, cm_p1, 4'd0}; end end
            else if (rf_we && rf_wa == PU_A_SLOT + 11'd4) r45s[0] <= rf_wd[10:0];
            else if (rf_we && rf_wa == PU_A_SLOT + 11'd5) r45s[1] <= rf_wd[10:0];
            if (!rst && FF && pu_rd && cs && pu_sel[3:1] == 3'd0 && r45s[pu_sel[0]] != r45[pu_sel[0]])
                $error("gpu3d_gxeng VREF: SLOT %0d read as %03x, written %03x", 4 + pu_sel[0], r45[pu_sel[0]], r45s[pu_sel[0]]);
        end
        // synthesis translate_on
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        // VREF: a referenced group is read only while the reuse is pending (the next strip vertex takes the oldest
        // slot; the clip works on copies, NOTRIV)
        // (BEGS: the front's BEGIN leaves LSREUSE; from its token on the pair is dead, the next polygon is its first: jfst)
        // The last strip job's own commit may land up to two clocks behind its last DISP, so behind that token's: it does not
        // bring the pair back (jfst decides cs, whatever lr says; the new strip's first commit is >= 10 clocks away)
        logic       pdead;
        logic [1:0] pdt;                    // the token's last two clocks
        wire        pd_t = BGS && s_th && tk_hidx == 6'd39;
        always_ff @(posedge clk) begin
            pdt <= rst ? 2'd0 : {pdt[0], pd_t};
            if (rst) pdead <= 1'b0;
`ifdef GXENG_PDEAD_MUT
            else if (CMX && cm_o || rf_we && rf_wa == PU_A_LSREUSE) pdead <= 1'b0;            // (the check until 2026-12-22)
            else if (pd_t) pdead <= 1'b1;
`else
            else if (pd_t || |pdt) pdead <= 1'b1;
            else if (CMX && cm_o || rf_we && rf_wa == PU_A_LSREUSE) pdead <= 1'b0;
`endif
        end
        always_ff @(posedge clk) if (VREF && !rst && lr && !pdead && rf_we && rf_wa[10:9] == 2'b01 &&
                                     (rf_wa[10:4] == r45[0][10:4] || rf_wa[10:4] == r45[1][10:4]) &&
                                     !(rf_wa == PU_A_SLOT + 11'd4 || rf_wa == PU_A_SLOT + 11'd5))
            $error("gpu3d_gxeng VREF: a write %03x into a referenced group (r45 %03x %03x, cs %0d, upc %03x)", rf_wa, r45[0], r45[1], cs, upc);
        // synthesis translate_on
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        logic [1:0] s_sn [4];               // the slots as SLOT 0..3's snoop kept them until 2026-12-19 (checked below)
        always_ff @(posedge clk) begin
            if ((pu_step || pu_fs) && pu_done) for (int k = 0; k < 4; k++) s_sn[k] <= post[k];
            if (rf_we) for (int k = 0; k < 4; k++) if (rf_wa == PU_A_SLOT + 11'(k)) s_sn[k] <= rf_wd[5:4];
        end
        // synthesis translate_on
`endif
        function automatic [10:0] gb(input [2:0] g);     // a group's base (ucode.py grp)
            gb = 11'h200 + {4'd0, g, 4'd0};
        endfunction
        wire        q4   = pm[0];                          // VLIM 4: quads
        assign pu_done   = vn == (q4 ? 2'd3 : 2'd2);
        assign pu_q4     = q4;
        assign pu_vn0    = vn == 2'd0;
        // BEGF: the running job's quad flag (its token's, or the mode's for a polygon the microcode stepped): a BEGIN the front
        // takes may change the mode while jobs of the last one wait. Everything the job reads by the kind takes jq
        logic       jq4;
        always_ff @(posedge clk) begin
            if (s_tp) begin jq4 <= tk_par[13]; jst4 <= tk_par[15]; jfst <= tk_par[14]; end
            if (pu_step && pu_done) begin jq4 <= q4; jst4 <= pm[1]; end
        end
        // BEGS: the running job's strip flag, and whether its polygon is its BEGIN's first (which reuses no vertex)
        logic       jst4, jfst;
        wire  [1:0] jpm = BGS ? {jst4, jq4} : pm;
        logic       fst;
        assign pu_fst = fst;
        assign pu_bok = pu_vn0 || pm[1] && vn == 2'd2 && !fst;
        assign pu_opn = pm[1] && vn == 2'd2 ? (8'd1 << sg[s[0]]) | (8'd1 << sg[s[1]]) : 8'd0;
        wire        jq_t = BEGX ? jq4 : q4;                // (the checks below read this)
`ifdef GXENG_BEGF_JQ_MUT
        wire        jq   = q4;                             // (mutant: the job reads the front's mode)
`else
        wire        jq   = jq_t;
`endif
        // PU_CM: COMMIT's decisions (ucode.py's microcode COMMIT) at its instruction's stage O. This job's parity (jnc)
        // and clipstart hold there: the next token's DISP moves them at the end of that clock at the earliest
        // (the finish unit's copies of the list words: its CS is the job's own from the cull on (ucode.py CSP), CS's value for
        // any polygon that gets to COMMIT; checked below)
        always_comb begin
            for (int k = 0; k < 4; k++) cm_la[k] = fu_lla[5 * k +: 5];
            cm_ln = fu_lln;
`ifdef GXENG_CM_CS_MUT
            cm_cs = 2'd0;                                                       // (mutant: never a reused pair)
`else
            cm_cs = fu_lcs;
`endif
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        logic [1:0] cm_css = 2'd0;
        always_ff @(posedge clk) begin
            if (rf_we && rf_wa == (NX ? FU_A_CSP : FU_A_CS)) cm_css <= rf_wd[1:0];     // (NALU's microcode writes the finish unit's copy alone)
            if (!rst && cm_o && cm_css != fu_lcs) $error("gpu3d_gxeng PU_CM: CS %0d, the finish unit's %0d", cm_css, fu_lcs);
            if (!rst && rf_we && rf_wa == PU_A_POOL && rf_wd[31:11] != '0) $error("gpu3d_gxeng PU_CM: POOL %08x", rf_wd);
        end
        // synthesis translate_on
`endif
        always_ff @(posedge clk) begin
            if (rf_we) begin
                // POOL holds a slot-group address, 0x100..0x400 (ucode.py: li(grp(..)) and += 16 below grp(32)), so its
                // low 11 bits alone, unsigned (a sim check below; gx-room 2026-12-19)
`ifdef GXENG_PMV_MUT
                if (rf_wa == PU_A_POOL) cm_pmv <= rf_wd[10:0] >= PU_POOL0;                 // (mutant: the first group too)
`else
                if (rf_wa == PU_A_POOL) cm_pmv <= rf_wd[10:0] > PU_POOL0;
`endif
            end
`ifdef GXENG_CM_NVLN_MUT
            cm_nvln <= nv_r;                                                    // (mutant: LN left out)
`else
            cm_nvln <= nv_r + 13'(cm_ln);
`endif
        end
        // DS (DS_STRIPCLIP): a polygon the clip took new vertices for shares none
        wire        cm_clpv = DS_STRIPCLIP && cm_pmv;
        wire  [3:0] cm_vlim = jq ? 4'd4 : 4'd3;
        // NumVertices += LN - CS, and the reused pair's two copies (CS) when the vertex count differs from the last
        // polygon's or the polygon was clipped
`ifdef GXENG_CM_NV_MUT
        assign cm_inc  = cm_ln - {2'd0, cm_cs};                                // (mutant: the reused pair's copies left out)
`else
        assign cm_inc  = cm_ln - {2'd0, cm_cs} + ((cm_ln != cm_vlim || cm_clpv) ? {2'd0, cm_cs} : 4'd0);
`endif
        // strips: the next polygon reuses (3, 2) of a quad strip, (2, 1) of a triangle strip at odd parity, (0, 2) at
        // even, when the polygon kept its vertex count unclipped and both are slot groups (not the clip's)
        wire        cm_par = SP ? jnc : nc;
`ifdef GXENG_CM_PAIR_MUT
        assign cm_p0   = pm[0] ? cm_la[3] : cm_par ? cm_la[0] : cm_la[2];         // (mutant: the parities' pairs swapped)
        assign cm_p1   = pm[0] ? cm_la[2] : cm_par ? cm_la[2] : cm_la[1];
`else
        assign cm_p0   = jpm[0] ? cm_la[3] : cm_par ? cm_la[2] : cm_la[0];
        assign cm_p1   = jpm[0] ? cm_la[2] : cm_par ? cm_la[1] : cm_la[2];
`endif
`ifdef GXENG_CM_REUSE_MUT
        assign cm_reuse = pm[1] && !cm_clpv && {2'b01, cm_p0, 4'd0} < PU_POOL0 && {2'b01, cm_p1, 4'd0} < PU_POOL0;   // (mutant: a clipped vertex count reused)
`else
        assign cm_reuse = jpm[1] && !cm_clpv && cm_ln == cm_vlim && {2'b01, cm_p0, 4'd0} < PU_POOL0 && {2'b01, cm_p1, 4'd0} < PU_POOL0;
`endif
        assign cm_o    = CMX && b_out == 4'(O_NPNV) && b_xsh == 3'd1;
        // SVSUB: triangle strips swap slots 0/1 before an odd polygon (the parity before its toggle), quad strips
        // 2/3; after it, triangle strips hold slots (1, 2, 0) of the order before the swap (either parity), quad
        // strips (3, 2, 1, 0) of the swapped order
        wire        st   = pm == 2'd2, sq = pm == 2'd3;
        logic [1:0] pre [4], post [4];
        always_comb begin
            for (int k = 0; k < 4; k++) pre[k] = s[k];
            if (st && nc) begin pre[0] = s[1]; pre[1] = s[0]; end
            if (sq) begin pre[2] = s[3]; pre[3] = s[2]; end
            for (int k = 0; k < 4; k++) post[k] = pre[k];
            if (st) begin post[0] = s[1]; post[1] = s[2]; post[2] = s[0]; end
            if (sq) begin post[0] = pre[3]; post[1] = pre[2]; post[2] = pre[1]; post[3] = pre[0]; end
        end
        // the stepping vertex's group: a strip's ring's next, or a separate polygon's lowest free one it may take
        // BEGS: a strip's vertex takes a free group of 0-3, and a separate polygon's none of 4 and 5 while a strip's job may still
        // come (its clip's copies: lk counts the BEGINs after strips whose tokens wait)
        logic [2:0] lk;
`ifdef GXENG_BEGS_LK_MUT
        wire  [7:0] amask = BGS && pm[1] ? 8'h0F : pu_done ? 8'hFF : 8'h3F;             // (mutant: the clip's groups given out)
`else
        // (CLU: the clip makes no copies in 4 and 5, so a quad strip takes groups 0-5: another polygon on its way. Never 6 and 7: a strip
        // keeps its last pair past the polygon's job, and BOX_TEST, POS_TEST and VEC_TEST write there (synth 2, wild 4).
        // Not a triangle strip: with three polygons waiting its vertices' early runs come between their phases, +18 % with eight)
`ifdef GXENG_AMASK_MUT
        wire  [7:0] amask = BGS && pm[1] ? (CLX && pm[0] ? 8'hFF : 8'h0F) :              // (mutant: a quad strip in the tests' groups)
                                           (pu_done ? 8'hFF : 8'h3F) & (BGS && !CLX && lk != 3'd0 ? 8'hCF : 8'hFF);
`else
        wire  [7:0] amask = BGS && pm[1] ? (CLX && pm[0] ? 8'h3F : 8'h0F) : (pu_done ? 8'hFF : 8'h3F) & (BGS && !CLX && lk != 3'd0 ? 8'hCF : 8'hFF);
`endif
`endif
`ifdef GXENG_SP_RING_MUT
        wire  [7:0] avail = amask & ~(busy & ~fmask & 8'h7F);   // (mutant: group 7 taken while the microcode's job still reads it)
`elsif GXENG_SP_FMASK_MUT
        wire  [7:0] avail = amask & ~busy;                      // (mutant: a stopped vertex's group chosen before its job's free)
`else
        wire  [7:0] avail = amask & ~(busy & ~fmask);
`endif
        // (a completing vertex takes the highest free group, so 6 and 7 go to completing vertices and 0-5 stay for
        // the open ones; an open vertex the lowest)
        logic [2:0] fg_s;
        always_comb begin
            fg_s = 3'd0;
            if (pu_done) begin for (int k = 0; k < 8; k++) if (avail[k]) fg_s = 3'(k); end
            else for (int k = 7; k >= 0; k--) if (avail[k]) fg_s = 3'(k);
        end
        wire  [2:0] g_new = pm[1] && !BGS ? rt : fg_s;
        // list entry k's group: its slot's (the stepping vertex's slot: its new group), or the slot group
        logic [2:0] eg [4];
        always_comb for (int k = 0; k < 4; k++) eg[k] = rg ? (pre[k] == s[vn] ? g_new : sg[pre[k]]) : {1'b0, pre[k]};
        assign pu_fg = rg ? g_new : {1'b0, s[vn]};
        assign pu_cur = gb(pu_fg);
        assign pu_x1 = gb(eg[0]); assign pu_x2 = gb(eg[1]); assign pu_x3 = gb(eg[2]);
        assign pu_strip = pm[1];
        assign pu_tok = {eg[3], eg[2], eg[1], eg[0]};
        assign pu_tnc = st ? !nc : nc;                          // the parity once this polygon steps
        wire je    = SP && a_nx == NX_DISP && upc == A_SUBPR;   // the microcode's polygon job has ended
        // the groups the running job's list holds (entries 0-2, and 3 for a quad): what its end frees (fmask, pu_set_ok)
        logic [7:0] fm_l, fm_q, fm_u;
        always_comb begin
            fm_l = 8'd0;
            // (BEGS, a strip's: the oldest vertex, a quad strip's two)
            for (int k = 0; k < 4; k++)
`ifdef GXENG_BEGS_FREE_MUT
                if (BGS && jst4 ? (jq ? k < 2 : k == 0) : k < 3 || jq) fm_l[pl[k]] = 1'b1;     // (mutant: an odd polygon's wrong vertex)
`else
                if (BGS && jst4 ? (jq ? k < 2 : k == (jnc ? 0 : 1)) : k < 3 || jq) fm_l[pl[k]] = 1'b1;
`endif
        end
        // TSP2: the same a clock old, from registers: the list and the job's kind change only at its start, ten clocks and more before its end
        always_ff @(posedge clk)
`ifdef GXENG_FMQ_MUT
            if (s_tp) fm_q <= fm_l;                                 // (mutant: the job before's groups)
`else
            fm_q <= fm_l;
`endif
`ifdef GXENG_FMQ_EQ
        logic fm_new;                                               // (sim/gpu3d/tsp2/eng_eq.sh: but for the clock behind a job's start, where no job ends)
        always_ff @(posedge clk) fm_new <= s_tp || pu_step && pu_done;
        assign fm_u = TSP2 && !fm_new ? fm_q : fm_l;
`else
        assign fm_u = TSP2 ? fm_q : fm_l;
`endif
        // synthesis translate_off
        always_ff @(posedge clk) if (TSP2 && !rst && je && fm_q != fm_l) $error("gpu3d_gxeng TSP2: a job's groups %02x changed in its last clock (%02x)", fm_q, fm_l);
        // synthesis translate_on
`ifdef GXENG_SP_RING_MUT
        assign pu_set_ok = pm[1] ? rn < 4'd4 : avail != 8'd0;
`elsif GXENG_SP_FMASK_MUT
        assign pu_set_ok = pm[1] ? rn < 4'd4 : avail != 8'd0;
`elsif GXENG_JE_MUT
        assign pu_set_ok = pm[1] ? rn < 4'd4 : avail != 8'd0;
`else
        // avail != 0 with the job's frees split out: a group free now, or (je) one the ending job's list frees. Only je
        // comes from the control store's read (a_nx); the list's groups and the free ones are registers, so je meets
        // them at the last LUT (NDSPlay058 #4185 / #4188: rd1 -> je -> fmask -> avail -> pu_set_ok -> go_vtx -> fpop
        // -> e_pop -> dp_r, -0.343 / -0.301 ns)
`ifdef GXENG_SETOK_MUT
        assign pu_set_ok = pm[1] ? rn < 4'd4 : |(amask & ~busy);                       // (mutant: the ending job's frees not seen)
`else
        assign pu_set_ok = pm[1] && !BGS ? rn < 4'd4 : |(amask & ~busy) || (je && |(amask & fm_u));
`endif
`ifndef SYNTHESIS
`ifndef GXENG_SETOK_MUT   // (the mutant is judged by the lockstep, not by this check)
        always_ff @(posedge clk) if (!rst && pu_set_ok !== (pm[1] && !BGS ? rn < 4'd4 : avail != 8'd0)) $error("gpu3d_gxeng: pu_set_ok %b, avail %b", pu_set_ok, avail);
`endif
`endif
`endif
        // SPLIT: the front's vertex steps the unit as the transform's PSTEP does; its completed polygon becomes a token
        wire pu_fs = SP && fp_vs;
        always_comb begin
            fmask = 8'd0;
`ifdef GXENG_JE_MUT
            if (je && !pm[1]) for (int k = 0; k < 4; k++) fmask[pl[k]] = 1'b1;                   // (mutant: a triangle's 4th entry freed)
`else
            if (je && (BGS || !pm[1])) fmask = fm_u;
`endif
        end
        // the list's outcodes: entries clipstart..LN - 1 (CULLOK, CR3)
        logic [5:0] ocm, sa;
        logic       fbz;                // every list vertex beyond the far plane (z > w: plain outcode bit 2)
        // SPLIT: the list's groups as a mask over the 8 groups, then each group's outcodes taken under it (OR and AND
        // are the same over a set as over the list, repeats included): 12 eight-way AND-ORs, not 4 x 12 eight-to-one
        // muxes and their 4-way reductions
        logic [7:0] om;
        always_comb begin
            ocm = 6'd0; sa = 6'h3F; om = 8'd0; fbz = 1'b1;
            if (SP) begin
                for (int k = 0; k < 4; k++)
`ifdef GXENG_OCPK_MUT
                    if ((k >= 2 || !cs) && (k < 3 || jq)) om[pl[k] ^ 3'd1] = 1'b1;           // (mutant: the neighbouring group's outcodes)
`elsif GXENG_SP_OM_MUT
                    if (k >= 2 || !cs) om[pl[k]] = 1'b1;                                 // (mutant: a triangle's 4th entry taken)
`else
                    if ((k >= 2 || !cs) && (k < 3 || jq)) om[pl[k]] = 1'b1;
`endif
`ifdef GXENG_FARREJ_MUT
                for (int g = 0; g < 8; g++) if (om[g]) begin ocm = ocm | oc[g][5:0]; sa = sa & oc[g][11:6]; end
                fbz = ocm[2];                                                    // (mutant: a polygon merely crossing far)
`else
                for (int g = 0; g < 8; g++) if (om[g]) begin ocm = ocm | oc[g][5:0]; sa = sa & oc[g][11:6]; fbz = fbz & oc[g][2]; end
`endif
            end else
            for (int k = 0; k < 4; k++)
`ifdef GXENG_OCPK_MUT
                if ((k >= 2 || !cs) && (k < 3 || q4)) begin ocm = ocm | oc[pl[k] ^ 3'd1][5:0]; sa = sa & oc[pl[k] ^ 3'd1][11:6]; fbz = fbz & oc[pl[k] ^ 3'd1][2]; end   // (mutant: the neighbouring group's outcodes)
`else
                if ((k >= 2 || !cs) && (k < 3 || q4)) begin ocm = ocm | oc[pl[k]][5:0]; sa = sa & oc[pl[k]][11:6]; fbz = fbz & oc[pl[k]][2]; end
`endif
        end
        // the trivial reject (PTRIV, clipstart 0): wholly outside one plane by more than the clip's rounding (the strong
        // bits, PU_TRIVM: not z > w), or every vertex beyond the far plane (z > w), which the DS drops whatever POLYGON_ATTR
        // bit 12 says (hidden when crossing far, or clipped to nothing: hwref gxmix r_*_far store no polygon); a
        // polygon only crossing far keeps the bit-12 rule (FARCK, R214)
        assign pu_triv = !cs && ((sa & PU_TRIVM) != 6'd0 || SP && fbz);   // (SPLIT 0 as before)
        // (NALU: by its word's ps, LA0..LA3, LN, CS, OCM; the outcodes' test and the full lists' are conditions)
`ifdef GXENG_OCMZ_MUT
        always_ff @(posedge clk) pu_ocmz <= NX && ocm[4:0] == 5'd0;                                 // (mutant: a vertex past the far plane alone)
`else
        always_ff @(posedge clk) pu_ocmz <= NX && ocm == 6'd0;
`endif
`ifdef GXENG_PVF_MUT
        assign n_pvf = np_r[11];                                                                  // (mutant: the vertex RAM's limit not seen)
`else
        assign n_pvf = np_r[11] || (&cm_nvln[12:11]) && cm_nvln[3:0] != 4'd0;
`endif
        // (NALU: what most polygons are, one test for three: inside every plane, room in both lists, the 1-dot test off)
`ifdef GXENG_SIMP_MUT
        always_ff @(posedge clk) n_simp <= NX && ocm == 6'd0 && (&zerodot);                      // (mutant: the lists' ends not seen)
`else
        always_ff @(posedge clk) n_simp <= NX && ocm == 6'd0 && (&zerodot) && !n_pvf;
`endif
        always_comb case (pu_sel)
            4'd0:    pu_q = {21'd0, cs ? (VREF ? r45[0] : 11'h240) : gb(pl[0])};
            4'd1:    pu_q = {21'd0, cs ? (VREF ? r45[1] : 11'h250) : gb(pl[1])};
            4'd2:    pu_q = {21'd0, gb(pl[2])};
            4'd3:    pu_q = {21'd0, gb(pl[3])};
            4'd4:    pu_q = jq ? 32'd4 : 32'd3;
            4'd5:    pu_q = {30'd0, cs, 1'b0};
            4'd6:    pu_q = {26'd0, ocm};
            4'd7:    pu_q = {26'd0, NX ? ocm : sa};                                                     // (NALU: no word reads it)
            4'd12:   pu_q = CUX ? {31'd0, cu_jfac} : {21'd0, pu_cur};      // CULU: FACING
            4'd8:    pu_q = CMX ? {21'd0, pu_cur} : {31'd0, SP ? jnc : nc};   // (CMX: COMMIT reads no NCONS: a sim check)
`ifdef GXENG_CM_NP_MUT
            4'd10:   pu_q = CMX ? {20'd0, np_r - 12'd1} : {21'd0, pu_cur};  // (mutant: NumPolygons one low)
`else
            4'd10:   pu_q = CMX ? {20'd0, np_r} : {21'd0, pu_cur};         // PU_CM: NumPolygons
`endif
            4'd11:   pu_q = CMX ? {19'd0, cm_nvln} : {21'd0, pu_cur};      // PU_CM: NumVertices + LN
            default: pu_q = {21'd0, pu_cur};
        endcase
        always_ff @(posedge clk) begin
            if (pu_step || pu_fs) begin
                if (pu_done) begin
                    vn <= pm[1] ? 2'd2 : 2'd0;
                    if (st) nc <= !nc;
                    for (int k = 0; k < 4; k++) s[k] <= post[k];
                    if (pu_step) begin cs <= lr && !(BGS && fst); for (int k = 0; k < 4; k++) pl[k] <= eg[k]; end
                end else vn <= vn + 2'd1;
            end
            if (SP) begin
                // a polygon token's list at the microcode's DISP (clipstart as COMMIT left it, as at PSTEP)
                // clipstart: LSREUSE as the previous job's COMMIT (or PREJ) leaves it. Its write lands up to two clocks
                // after the instruction, so up to a clock after this DISP (PREJ writes it beside its ret): taken a clock
                // later, with that write (the job reads CS-dependent words from the cull on, >= 10 clocks in)
`ifdef GXENG_SP_CS_MUT
                if (s_tp) cs <= lr;                                     // (mutant: at the DISP, before the write lands)
`else
`ifdef GXENG_BEGS_FST_MUT
                if (s_tp_d) cs <= rf_we && rf_wa == PU_A_LSREUSE ? rf_wd[0] : lr;                       // (mutant: the last strip's pair)
`else
                if (s_tp_d) cs <= (rf_we && rf_wa == PU_A_LSREUSE ? rf_wd[0] : lr) && !(BGS && jfst);
`endif
`endif
                if (s_tp) begin for (int k = 0; k < 4; k++) pl[k] <= tk_grp[3 * k +: 3]; jnc <= tk_nc; end
                if (pu_step && pu_done) jnc <= pu_tnc;
                begin
                    logic al_, fr_, ps_;
                    al_ = rg && (pu_step || pu_fs);                     // a vertex takes the ring's next group
                    ps_ = al_ && pu_done;                               // its polygon is handed on
                    fr_ = je;                                           // the oldest polygon's job has ended: its groups free
                    if (al_) sg[s[vn]] <= g_new;
                    if (al_ && pm[1]) rt <= (rt + 3'd1) & 3'd3;
                    // a separate polygon's job ends: its groups free (the list it was handed); a vertex takes a free one
                    // (the frees are fmask, the same list decode under the same condition: fr_ && !pm[1])
`ifdef GXENG_BUSY_MUT
                    busy <= (busy & ~(fmask & 8'h7F)) | ({8{al_ && !pm[1]}} & (8'd1 << g_new));   // (mutant: group 7 never freed)
`else
                    busy <= (busy & ~fmask & ~(BGS && s_th && tk_hidx == 6'd39 ? tk_par[7:0] : 8'd0)) |
                            ({8{al_ && (BGS || !pm[1])}} & (8'd1 << g_new));
`endif
`ifdef GXENG_SP_FREE_MUT
                    if (ps_) begin pcq[pqw] <= st ? 3'd2 : sq ? 3'd2 : {1'b0, vn} + 3'd1; pqw <= pqw + 2'd1; end   // (mutant: a triangle strip's job frees two: a group one polygon early)
`else
                    if (ps_) begin pcq[pqw] <= st ? 3'd1 : sq ? 3'd2 : {1'b0, vn} + 3'd1; pqw <= pqw + 2'd1; end
`endif
                    if (fr_) pqr <= pqr + 2'd1;
                    rn <= rn + 4'(al_) - (fr_ ? {1'b0, pcq[pqr]} : 4'd0);
                    if (je) bvalid <= 1'b0;
                    if (s_tp || pu_step && pu_done) bvalid <= 1'b1;
                end
`ifdef GXENG_SP_RDBG
                // synthesis translate_off
                if (rg && (pu_step || pu_fs)) $display("RDBG %0d al g%0d vn %0d s %0d%0d%0d%0d slot %0d nc %0d pm %0d rn %0d done %0d %s list %0d%0d%0d%0d", g_sp.ncl, g_new, vn,
                                  s[0], s[1], s[2], s[3], s[vn], nc, pm, rn, pu_done, pu_fs ? "front" : "mcode", eg[0], eg[1], eg[2], eg[3]);
                if (je) $display("RDBG %0d free %0d (rn %0d)", g_sp.ncl, pcq[pqr], rn);
                if (s_tp) $display("RDBG %0d job tok %03x nc %0d lr %0d", g_sp.ncl, tk_grp, tk_nc, lr);
                if (s_tp_d) $display("RDBG %0d   cs %0d r45 %03x %03x pl %0d%0d%0d%0d", g_sp.ncl, rf_we && rf_wa == PU_A_LSREUSE ? rf_wd[0] : lr, r45[0], r45[1], pl[0], pl[1], pl[2], pl[3]);
                if (pu_step && pu_done) $display("RDBG %0d job mcode lr %0d r45 %03x %03x list %0d%0d%0d%0d", g_sp.ncl, lr, r45[0], r45[1], eg[0], eg[1], eg[2], eg[3]);
                if (rf_we && (rf_wa == PU_A_SLOT + 11'd4 || rf_wa == PU_A_SLOT + 11'd5 || rf_wa == PU_A_LSREUSE || rf_wa == PU_A_VNIP || rf_wa == PU_A_PMODE || rf_wa == PU_A_VNIP + 11'd6))
                    $display("RDBG %0d w %03x = %08x upc %03x", g_sp.ncl, rf_wa, rf_wd, upc);
                // synthesis translate_on
`endif
                // reset, and BEGIN (VNIP's write; the front has drained, so no job is left): the ring empty
                if (rst || rf_we && rf_wa == PU_A_VNIP) begin rt <= 3'd0; rn <= 4'd0; pqr <= 2'd0; pqw <= 2'd0; busy <= 8'd0; end
                if (rst) bvalid <= 1'b0;
            end
            // VNIP is written only with 0 (BEGIN+4, the reset's RCLR; checked below), and SLOT 0..3 only by the reset (RCLR,
            // then RSTI's grp(k)): no data from rf_wd, the slots start at k (aa-grind 2026-12-19)
            if (rst) fst <= 1'b1;
            else if (fp_beg || rf_we && rf_wa == PU_A_VNIP) fst <= 1'b1;
            else if ((pu_step || pu_fs) && pu_done) fst <= 1'b0;
            if (rst || rf_we && rf_wa == PU_A_VNIP) lk <= 3'd0;
            else lk <= lk + 3'(BGS && fp_beg && pm[1]) - 3'(BGS && s_th && tk_hidx == 6'd39 && tk_par[8]);
            if (fp_beg) begin
                pm <= e_data[1:0];                          // BEGF: the front's BEGIN (from separate polygons to separate polygons no
                if (BGS) begin vn <= 2'd0; nc <= 1'b0; end  // strip state to reset; the jobs still to come carry theirs: jq4, jst4, jfst)
            end
            if (rf_we) begin
                if (rf_wa == PU_A_PMODE) pm <= rf_wd[1:0];
                if (rf_wa == PU_A_VNIP) vn <= 2'd0;
                if (rf_wa == PU_A_NCONS) nc <= rf_wd[0];
                if (rf_wa == PU_A_LSREUSE) lr <= rf_wd[0];
            end
`ifdef GXENG_SLOT_MUT
            if (rst) for (int k = 0; k < 4; k++) s[k] <= 2'(k + 1);   // (mutant: the slots rotated)
`else
            if (rst) for (int k = 0; k < 4; k++) s[k] <= 2'(k);
`endif
            if (CMX && cm_o) lr <= cm_reuse;                // PU_CM: LSREUSE
`ifdef GXENG_VOC_MUT
            if (vwe && vg < (SP ? 5'd8 : 5'd4)) oc[vg[2:0]] <= qv;     // (mutant: the unit's outcodes from the table that is gone)
`else
            if (vwe && vg < (SP ? 5'd8 : 5'd4)) oc[vg[2:0]] <= {vstrong & {6{vok}}, vweak};
`endif
            if (SP && rst) oc <= '0;
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        // SPLIT: the ring's groups in use, in allocation order (a model of rt/rn); a microcode write into one of them that
        // is not the vertex being transformed (the step's group, the last few clocks) nor in the running job's list is a
        // clobber (e.g. a BOX_TEST, whose corners are groups 6-7, between a strip's or a polygon's vertices)
        int rq [$];
        int rlast = -1, rage = 99;
        always_ff @(posedge clk) begin
            if (rst || rf_we && rf_wa == PU_A_VNIP) rq.delete();
            else if (SP && !BGS) begin
                if (je) for (int k = 0; k < int'(pcq[pqr]); k++) void'(rq.pop_front());
                if (rg && (pu_step || pu_fs)) begin rq.push_back(int'(rt)); rlast <= int'(rt); rage <= 0; end
                else if (rage < 99) rage <= rage + 1;
            end
            if (!rst && SP && we_m && wa_m[10:7] == 4'b0100) begin
                automatic int g = int'(wa_m[6:4]);
                automatic bit inl = bvalid && (g == int'(pl[0]) || g == int'(pl[1]) || g == int'(pl[2]) || g == int'(pl[3]));
                foreach (rq[i]) if (rq[i] == g && !inl && !(g == rlast && rage < 6) && !(g == int'(rt)))
                    $error("gpu3d_gxeng SPLIT: a microcode write %03x into ring group %0d in use (upc %03x)", wa_m, g, upc);
            end
        end
        always_ff @(posedge clk) if (!rst && SP && je && !bvalid) $error("gpu3d_gxeng SPLIT: a polygon job's end with no job started");
        // a vertex's new group must not be one the running job's list holds
        always_ff @(posedge clk) if (!rst && SP && rg && (pu_step || pu_fs) && bvalid && !pu_step)
            for (int k = 0; k < 4; k++) if ((k < 3 || jq_t) && g_new == pl[k] && !fmask[g_new])
                $error("gpu3d_gxeng SPLIT: a vertex given group %0d, entry %0d of the running job's list (pm %0d)", g_new, k, pm);
        always_ff @(posedge clk) if (!rst) begin
            // the trivial reject reads every list vertex's outcodes: the last vertex's must be written
            if (a_nx == NX_JC && a_cond == C_PTRIV && vst != 4'd0 &&
                (!SP || vg < 5'd8 && (vg[2:0] == pl[0] || vg[2:0] == pl[1] || vg[2:0] == pl[2] || jq_t && vg[2:0] == pl[3])))
                $error("gpu3d_gxeng PU: PTRIV while the outcode unit works (group %0d)", vg);
            if (pu_step && rf_we && (rf_wa == PU_A_PMODE || rf_wa == PU_A_VNIP || rf_wa == PU_A_NCONS ||
                                     rf_wa == PU_A_LSREUSE || (rf_wa >= PU_A_SLOT && rf_wa < PU_A_SLOT + 11'd4)))
                $error("gpu3d_gxeng PU: a step with a write to %03x", rf_wa);
            if ((ff_vtx && pop || pu_step && pu_done) && (a_xop == X_SETX || a_xop == X_SETXI || a_xop == X_ADDX || a_xop == X_MOVX))
                $error("gpu3d_gxeng PU: an index register set beside the unit's (upc %03x)", upc);
            if (rf_we && rf_wa >= PU_A_SLOT && rf_wa < PU_A_SLOT + 11'd4 && rf_wd != 32'(gb(rf_wd[5:4])) && rf_wd != 32'd0)
                $error("gpu3d_gxeng PU: SLOT word %08x", rf_wd);
            if (rf_we && rf_wa == PU_A_VNIP && rf_wd != 32'd0) $error("gpu3d_gxeng PU: VNIP word %08x", rf_wd);
            // the slots as the snoop kept them (SLOT 0..3 words) agree wherever the unit uses them
            if ((pu_step || pu_fs) && {s_sn[0], s_sn[1], s_sn[2], s_sn[3]} != {s[0], s[1], s[2], s[3]})
                $error("gpu3d_gxeng PU: slots %0d%0d%0d%0d, the SLOT words' %0d%0d%0d%0d (upc %03x)",
                       s[0], s[1], s[2], s[3], s_sn[0], s_sn[1], s_sn[2], s_sn[3], upc);
            // PU_CM: the snooped list words are group bases (or 0, the reset's clear); nothing else writes what the commit decides beside it; the
            // NV + LN register has caught up when it is read
            if (CMX && rf_we && rf_wa >= FU_A_LA && rf_wa < FU_A_LA + 11'd4 && ((rf_wd[31:9] & ~(FBSX && !CLX ? 23'd8 : 23'd0)) != 23'd1 || rf_wd[3:0] != 4'd0) && rf_wd != 32'd0)   // (bit 12: a clip copy's mark)
                $error("gpu3d_gxeng PU_CM: LA word %08x (upc %03x)", rf_wd, upc);
            if (CMX && cm_o && (rf_we && (rf_wa == PU_A_LSREUSE || rf_wa == PU_A_SLOT + 11'd4 || rf_wa == PU_A_SLOT + 11'd5 ||
                                          rf_wa == FU_A_LN || rf_wa == FU_A_CS || rf_wa == PU_A_POOL ||
                                          rf_wa >= FU_A_LA && rf_wa < FU_A_LA + 11'd4) || out_m == O_NPNV))
                $error("gpu3d_gxeng PU_CM: a write to %03x (out %0d) beside the commit", rf_wa, out_m);
            if (CMX && cm_o && cm_ln < {2'd0, cm_cs}) $error("gpu3d_gxeng PU_CM: LN %0d below CS %0d", cm_ln, cm_cs);
            if (CMX && (NX ? (a_nx == NX_JC || a_nx == NX_JNC) && a_cond == 5'(NC_PVF) : od.xt[5] && t_imm[3:0] == 4'd11) && cm_nvln != nv_r + 13'(cm_ln))
                $error("gpu3d_gxeng PU_CM: NV + LN read a clock early (upc %03x)", upc);
            if (NX && (a_nx == NX_JC || a_nx == NX_JNC) && a_cond == 5'(NC_SIMP) && n_simp && (ocm != 6'd0 || np_r[11] || nv_r + 13'(cm_ln) > 13'd6144))
                $error("gpu3d_gxeng NALU: SIMP read a clock early (upc %03x)", upc);
        end
        // synthesis translate_on
`endif
    end else begin : g_nopu
        assign pu_done = 1'b0; assign pu_triv = 1'b0; assign pu_q = '0; assign pu_ocmz = 1'b0; assign n_pvf = 1'b0; assign n_simp = 1'b0;
        assign pu_cur = '0; assign pu_x1 = '0; assign pu_x2 = '0; assign pu_x3 = '0;
        assign pu_q4 = 1'b0; assign pu_vn0 = 1'b1; assign pu_bok = 1'b0; assign pu_opn = '0; assign pu_fst = 1'b0;
        assign pu_strip = 1'b0; assign pu_set_ok = 1'b0; assign pu_tok = '0; assign pu_fg = '0; assign pu_tnc = 1'b0;
        assign cm_o = 1'b0; assign cm_inc = '0;
    end endgenerate

    // divider: the accumulator (or its low 32 bits) over Y
    // CMX (the up3mc image): every division the image reaches takes 32 quotient bits (D64 or D32, tools/gxasm over the
    // image), and FU_ZSH's Z division 16 with its numerator's bits 63:46 zero (gpu3d_gxfu dnum): the width is fu_ds
    // alone, so the divider's start remainder is a 2-way select and its 10/16-bit overflow test is constant
    // (aa-grind 2026-12-19; a sim check below)
    wire  [1:0] div_qb = (CMX && FU_ZSH) ? (fu_ds ? 2'd1 : 2'd2) : fu_ds ? fu_dqb : b_dqb;
    wire         dv_st = b_div != DIV_NONE || fu_ds || cl_ds;
    logic        u_busy, u_own, u_run;
    logic [31:0] u_q;
    // (LFU's images ask for the divider first and wait two clocks at least: it answers as gpu3d_gxfin's rows do)
    wire         u_take = u_run && (cl_dt || dv_poll && !u_busy);
    always_ff @(posedge clk) begin
        u_own <= !rst && LFX && !FDX && (dv_st || cl_dr || (u_run ? !u_take : u_own || dv_poll));
        u_run <= !rst && LFX && !FDX && (dv_st || u_run && !u_take);
    end
    assign div_busy = FDX ? rw_busy : u_busy || LFX && !u_run && !u_own;
    assign div_q    = FDX ? rw_q : u_q;                                      // (FDIV: nothing reads u_div, it goes away)
`ifdef GXENG_DQB_MUT
    gpu3d_gxdiv #(.SMALL(SMALL), .R4(DIV_R4), .P2X(DIV_P2X)) u_div (.clk, .clk2(clk_2x), .rst, .start(dv_st), .qb(fu_ds ? 2'd1 : 2'd3),   // (mutant: 64 bits)
`else
    gpu3d_gxdiv #(.SMALL(SMALL), .R4(DIV_R4), .P2X(DIV_P2X)) u_div (.clk, .clk2(clk_2x), .rst, .start(dv_st), .qb(div_qb),
`endif
                       .num(fu_ds ? fu_dnum : cl_ds ? cl_dnum : b_div == DIV_D32 ? {32'd0, acc[31:0]} : acc), .den(fu_ds ? fu_dden : cl_ds ? cl_dden : yo),
                       .busy(u_busy), .q(u_q));
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && CMX && FU_ZSH) begin
        if (b_div != DIV_NONE && !fu_ds && b_dqb != 2'd2) $error("gpu3d_gxeng: a microcode division of %0d quotient bits (div_qb)", b_dqb);
        if (fu_ds && (fu_dqb != 2'd1 || fu_dnum[63:46] != '0)) $error("gpu3d_gxeng: a finish-unit division not 16 bits (div_qb)");
        if (!MDV && (b_div != DIV_NONE || od.xs[XS_Q])) $error("gpu3d_gxeng MDV: a microcode division (upc %03x)", upc);
        if (FDX && b_div != DIV_NONE && (b_div != DIV_D64 || yo != R || acc[30:0] != '0)) $error("gpu3d_gxeng FDIV: a division the rows do not serve (upc %03x)", upc);
        if (out_m == O_NPNV && !(sm_m == 3'd1) && R[28:0] != '0) $error("gpu3d_gxeng: NPNV loads %08x, not a clear", R);
    end
    // synthesis translate_on
`endif

    // ------------------------------------------------------------------
    // A: accumulator
    // ------------------------------------------------------------------
    // one adder: acc + pr, acc - pr, or acc + the low 20 bits of pr
    wire        acc_sub = acc_a == ACC_SUB;
    wire [63:0] acc_opd = (acc_a == ACC_ADDM) ? {44'd0, pr[19:0]} : pr;
    // SMALL: the loads too (0 + pr), so the register takes only the sum, with a clock enable
    // (no hold/load/sum mux in front of it: #1685 64 LEs; docs/space-cg.md)
    wire        acc_vl  = acc_a == ACC_VLD || acc_a == ACC_VLDT;
    wire        acc_ld  = acc_a == ACC_LD || acc_vl;
    wire        acc_en  = acc_a == ACC_LD || acc_a == ACC_ADD || acc_a == ACC_SUB || acc_a == ACC_ADDM ||
                          (FF && (acc_vl || acc_a == ACC_VADD));
    wire [63:0] acc_sum = (acc_ld ? 64'd0 : acc) + (acc_sub ? ~acc_opd : acc_opd) + {63'd0, acc_sub};
    // a4 (docs/gx-area-map.md; FF with LUNIT, whose image has no ADDM): the scalar MAC's product and accumulator in its
    // three DSP blocks. MA = Ah 2^16 + Al (Al the low half zero-extended), MB (negated for SUB: acc - A B = acc + A (-B),
    // 33 bits) = Bh 2^16 + Bl. Three block accumulators step in M from the operand registers (as a1x's lanes): a32 the sum
    // of Ah Bh, a16 of Ah Bl + Al Bh (one block, two products), a0 of Al Bl; LD/VLD/VLDT load, ADD/SUB/VADD accumulate.
    // acc is (a32 << 32) + (a16 << 16) + a0 registered in A, the clock the soft accumulator took its sum: the same value
    // at the same clock. The loads add the preload constant 2^63 (gpu3d_lmac): above a32's and a16's kept bits, and
    // bit 63 of a0's, so the sum's bit 63 is flipped back
    localparam bit A4 = SMALL && FF && LUNIT;
    generate if (NX) begin : g_nmac
        // NALU: the clip unit's products alone, d (32 bits, signed) by g (32 bits: up to 80000001, a corner on the plane), held until the next:
        // d = dh 2^16 + dl, g = gh 2^16 + gl, two DSP blocks (gpu3d_mul32): the outer products side by side, dh gh above dl gl, and the cross
        // products' sum; one 48-bit adder
        logic               mo_m;
        logic        [31:0] p_hh, p_ll;
        logic        [33:0] p_x;
        assign a4_fpr = '0; assign a4_fq = 1'b0;
`ifdef GXENG_NMACG_MUT
        gpu3d_mul32 u_m (.clk, .en(cl_mo), .d(cl_ma), .g({1'b0, cl_mb[30:0]}), .hh(p_hh), .ll(p_ll), .x(p_x));     // (mutant: a factor of 31 bits)
`else
        gpu3d_mul32 u_m (.clk, .en(cl_mo), .d(cl_ma), .g(cl_mb), .hh(p_hh), .ll(p_ll), .x(p_x));
`endif
`ifdef GXENG_NMAC_MUT
        always_ff @(posedge clk) acc <= {{p_hh, p_ll[31:16]} + {14'd0, p_x}, p_ll[15:0]};                          // (mutant: the cross products' sum without its sign)
`else
        always_ff @(posedge clk) acc <= {{p_hh, p_ll[31:16]} + {{14{p_x[33]}}, p_x}, p_ll[15:0]};
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        logic signed [63:0] s_p1, s_p2, s_p3;
        logic s_v0 = 1'b0, s_v1 = 1'b0, s_v2 = 1'b0;
        always_ff @(posedge clk) begin
            mo_m <= !rst && cl_mo;
            if (cl_mo) s_p1 <= 64'($signed(cl_ma)) * 64'($signed({1'b0, cl_mb}));
            s_p2 <= s_p1; s_p3 <= s_p2;
            if (cl_mo) s_v0 <= 1'b1;
            s_v1 <= s_v0; s_v2 <= s_v1;
            if (!rst && cl_mo && cl_mb > 32'h8000_0001) $error("gpu3d_gxeng NALU: a clip factor over 1 (%08x)", cl_mb);
            if (!rst && s_v2 && acc != s_p3) $error("gpu3d_gxeng NALU: the clip unit's product %016x, %016x expected", acc, s_p3);
        end
        // synthesis translate_on
`endif
    end else if (A4) begin : g_a4
        wire        sub_o = b_acc == 3'(ACC_SUB);
        // FUA4: a unit product's operands go in with mo (the microcode's MAC is idle then: g_fu's check), loaded the
        // clock after (fu_l), its low word out of the blocks the clock after that, as the unit's own multiplier had it
        wire        fu_in = FUA4 && fu_mo;
        logic       fu_l, qmc;
        always_ff @(posedge clk) fu_l <= !rst && fu_in;
        wire        a_ld  = acc_m == 3'(ACC_LD) || acc_m == 3'(ACC_VLD) || acc_m == 3'(ACC_VLDT) || fu_l;
        wire        a_en  = !rst && (a_ld || acc_m == 3'(ACC_ADD) || acc_m == 3'(ACC_SUB) || acc_m == 3'(ACC_VADD));
        // one adder: the unit's operand or MB, negated for SUB as (MB ^ s) + s, the select and the inversion in the adder's
        // operand (no mux after a negation)
`ifdef GXENG_NB_MUT
        wire        nb_c  = 1'b0;                                       // (mutant: SUB's +1 dropped)
`else
        wire        nb_c  = !fu_in && sub_o;
`endif
        wire [32:0] nb    = (fu_in ? {24'd0, fu_mb} : {mb_n[31], mb_n} ^ {33{sub_o}}) + {32'd0, nb_c};
        wire [16:0] bh    = nb[32:16];
`ifdef GXENG_A4_MUT
        wire [16:0] bl    = {nb[15], nb[15:0]};     // (mutant: Bl sign-extended)
`else
        wire [16:0] bl    = {1'b0, nb[15:0]};
`endif
        wire [16:0] al    = {1'b0, fu_in ? fu_ma[15:0] : ma_n[15:0]};
        wire [15:0] ah    = fu_in ? fu_ma[31:16] : ma_n[31:16];
        logic [31:0] a32;
        logic [47:0] a16;
        logic [63:0] a0;
        // (A 20 bits wide, past the 18x19 modes, so a32 and a0 each get a 27x27 block with its accumulator, as a1x's lanes:
        // #2356 with 16/17 bits packed them as two independent 18x18 with the accumulators in logic)
        gpu3d_lmac  #(.WA(20), .WB(17), .WR(32)) u_m32 (.clk, .a(20'($signed(ah))), .b(bh), .en(a_en), .ld(a_ld), .q(a32));
        gpu3d_lmac2 #(.WA(17), .WB(17), .WR(48)) u_m16 (.clk, .a0(17'($signed(ah))), .b0(bl), .a1(al), .b1(bh), .en(a_en), .ld(a_ld), .q(a16));
        gpu3d_lmac  #(.WA(20), .WB(17), .WR(64)) u_m0  (.clk, .a({3'd0, al}), .b(bl), .en(a_en), .ld(a_ld), .q(a0));
        // qmc: the blocks hold the microcode's sum (updated with them); acc keeps the microcode's value while they hold a
        // unit product, so the microcode never sees one (the soft accumulator check below holds either way)
        always_ff @(posedge clk) qmc <= rst ? 1'b1 : a_en ? !fu_l : qmc;
        wire [63:0] a4_sum = {a32, 32'd0} + {a16, 16'd0} + a0;
        always_ff @(posedge clk) if (!FUA4 || qmc) acc <= a4_sum ^ 64'h8000_0000_0000_0000;
`ifdef GXFU_A4_MUT
        assign a4_fpr = {a16[15:0], 16'd0};                         // (mutant: the Al Bl term dropped)
`elsif GXENG_FPR_MUT
        assign a4_fpr = a4_sum[32:1];                               // (mutant: the sum's word one bit up)
`else
        // a0 + (a16 << 16) mod 2^32 is the low word of acc's sum (a32 starts at bit 32): no adder of its own
        assign a4_fpr = a4_sum[31:0];
`endif
        assign a4_fq = FUA4 && !qmc;
`ifndef SYNTHESIS
        // synthesis translate_off
        // the soft accumulator it replaces, beside it; equal at every clock after the first load
        logic signed [63:0] acc_s;
        logic a4_seen = 1'b0;
        wire [63:0] acc_sum_s = (acc_ld ? 64'd0 : acc_s) + (acc_sub ? ~acc_opd : acc_opd) + {63'd0, acc_sub};
        always_ff @(posedge clk) begin
            if (acc_en) acc_s <= acc_sum_s;
            if (acc_en && acc_ld) a4_seen <= 1'b1;
            if (!rst && acc_a == ACC_ADDM) $error("gpu3d_gxeng a4: ADDM in an image built for the DSP accumulator");
            if (!rst && a4_seen && acc != acc_s) $error("gpu3d_gxeng a4: acc %016x, soft %016x (upc %03x)", acc, acc_s, upc);
        end
        // synthesis translate_on
`endif
    end else begin : g_soft
    assign a4_fpr = '0; assign a4_fq = 1'b0;
    always_ff @(posedge clk) begin
        if (SMALL) begin
            if (acc_en) acc <= acc_sum;
        end else case (acc_a)
            ACC_LD:   acc <= pr;
            ACC_VLD, ACC_VLDT: if (FF) acc <= pr;
            ACC_VADD: if (FF) acc <= acc + pr;
            ACC_ADD:  acc <= acc + pr;
            ACC_SUB:  acc <= acc - pr;
            ACC_ADDM: acc <= acc + {44'd0, pr[19:0]};
            default: ;
        endcase
    end
    end endgenerate
    always_ff @(posedge clk) begin
        a63 <= acc[63];
        az <= acc == 64'sd0;
        nfit <= acc[63:31] != {33{acc[63]}};
    end


    // ------------------------------------------------------------------
    // SPLIT: the hardwired vertex front (engine31 step 2)
    // ------------------------------------------------------------------
    generate if (SP) begin : g_sp
        // ---- the head entry's kind, as the front sees it
        wire k_col = !mp && e_hidx == FF_HCOLOR;
        wire k_tex = !mp && e_hidx == FF_HTEXC;
        wire k_nrm = !mp && e_hidx == LU_HNORMAL;
        wire k_vtx = ff_isv;                                       // (VTX_16's first parameter too: the front collects it)
        // TEXIMAGE_PARAM, PLTT_BASE, POLYGON_ATTR: tokens for the microcode (POLYGON_ATTR writes only PATTR, which only
        // BEGIN reads: a BEGIN the microcode runs stops the front, one the front takes (BEGF) is a token behind it)
        wire k_tok = !mp && (e_hidx == 6'd23 || e_hidx == 6'd24 || e_hidx == 6'd25);
        wire k_nop = !mp && (e_hidx == 6'd0 || e_hidx == 6'd32);   // NOP, END_VTXS
        // LSTATE: the materials and a light's colour wait for the NORMALs before them (and, a DIF_AMB may set the colour, as a COLOR
        // does); a LIGHT_VECTOR is the lighting unit's work as a NORMAL is
        wire k_mat = ls_mat;                                       // (one word for the save states at a time: sv_v)
        wire k_lv  = LSX && !mp && e_hidx == LS_HLV;
        // BEGF: a BEGIN of separate polygons (parameter bit 1 clear) after separate polygons with none open is the front's
        // (a token for BEGT, the unit's mode set at the pop); any other BEGIN stops the front
        wire k_beg = BEGX && !mp && e_hidx == 6'd31;
`ifdef GXENG_BEGF_OPEN_MUT
        wire b_ok  = !e_data[1] && !pu_strip;                       // (mutant: taken with a polygon open)
`else
        wire b_ok  = BGS ? pu_bok : !e_data[1] && !pu_strip && pu_vn0;
`endif
        // anything else, and these in a mode the front leaves to the microcode, stop the front
`ifdef GXENG_SP_NOSTRIP
        wire bar = !(k_col || k_tex || k_nrm || k_vtx || k_tok || k_nop) || (k_tex && at_m[1]) || (k_nrm && at_m == 2'd2) ||
                   (k_vtx && (pu_strip || at_m == 2'd3 || dirty));      // (simulation A/B only: strips to the microcode)
`else
        wire bar = !(k_col || k_tex || k_nrm || k_vtx || k_tok || k_nop || k_beg && b_ok || k_mat || k_lv) || !TGX && (k_tex && at_m[1] || k_nrm && at_m == 2'd2) ||
`ifdef GXENG_CUP_MUT
                   (k_vtx && at_m == 2'd3);                             // (mutant: the vertex goes on with the old clip matrix)
`else
                   (k_vtx && (!TVX && at_m == 2'd3 || dirty));
`endif
`endif
        // a vertex that finds the clip matrix dirty waits at the head while the microcode runs CLIPUPD for it (from NOENT,
        // sp_creq), then goes down the front's path as any other. CLIPUPD needs the lanes: no transform or TEXCOORD sequence
        wire k_m = e_hidx >= 6'd1 && e_hidx <= 6'd13;
        wire v_cup = CUP && CMX && k_vtx && (TVX || at_m != 2'd3) && dirty;
        // TG3: a vertex in mode 3 waits for the sequence before it to end, and from its pop until its transform begins it counts as one
        // in transform (hc0: no vertex there)
        wire v_t3  = TVX && at_m == 2'd3;
        logic hc0_r = 1'b1;
`ifdef GXENG_HC0R_MUT
        wire hc0_n = rst || !fp_vs && (hc == 4'd0 || hc == 4'd10);           // (mutant: a vertex in mode 3 popped and not begun is not seen)
`else
        wire hc0_n = rst || !fp_vs && !t3_w && (hc == 4'd0 || hc == 4'd10);
`endif
        always_ff @(posedge clk) hc0_r <= hc0_n;
        wire hc0   = HC0R && TVX ? hc0_r : hc == 4'd0 && !t3_w;
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && HC0R && TVX && hc0 != (hc == 4'd0 && !t3_w)) $error("gpu3d_gxeng HC0R: %0d, hc %0d, t3_w %0d", hc0, hc, t3_w);
`endif
        // MPC: a matrix command's parameters but the last go to PARAM by the front's two pending words (VTX_16's path), so they come in
        // while the last vertex is transformed and a polygon job runs; the microcode pops the last one alone. m_last is mp_last for the
        // matrix commands, from the entry and pi, without the handler's table (checked). PARAM is the last command's until its dispatch (mbusy)
        wire m_last = e_hidx >= 6'd12 ? pi >= 5'd2 : e_hidx == 6'd11 ? pi >= 5'd8 : (e_hidx == 6'd8 || e_hidx == 6'd10) ? pi >= 5'd11 : pi >= 5'd15;
        wire m_more = MPC && k_m && mp && !m_last;
`ifdef GXENG_MPC_MUT
        wire fpm    = ev_q && m_more && pc_ok && tx_k == 3'd0;              // (mutant: over the running command's parameters)
`else
        wire fpm    = ev_q && m_more && pc_ok && tx_k == 3'd0 && !t3_w && !mbusy;
`endif
        // MFIRST: a matrix command (MTX_MODE .. MTX_TRANS) needs only the lanes, the lighting unit and the collected parameters
        // at rest; tokens and queued vertex words may still wait
        // (CUX: known while the microcode's command still runs, so that the next one goes at that command's own dispatch and not a turn
        // of the idle loop later: the front starts nothing under mbusy, and the pop is at a dispatch in any case)
`ifdef GXENG_MFIRST_MUT
        wire m_go = MFIRST && CMX && ev_q && k_m && tx_k == 3'd0 && pc_v == 2'd0;   // (mutant: beside a transform and a NORMAL)
`else
        // (MPC: from hc 7 on, the transform's steps done: the pop is at hc 9 at the earliest, the handler's first lane step after its reads)
        wire m_go = MFIRST && CMX && ev_q && k_m && !m_more && (!mbusy || CUX) && (hc0 || MPC && hc >= 4'd7) && tx_k == 3'd0 && !lu_busy && !lu_lvb && pc_v == 2'd0;
`endif
        // both registered (the next microinstruction's address and its dictionary words hang on them): what they say holds while
        // the head waits. After a parameter that is not the last, the next entry is the same command's,
        // unless the stream cut it short (k_m at the pop; m_go then drops mg_q)
        logic mg_q, cr_q;
        wire  creq;
        always_ff @(posedge clk) begin
            mg_q <= !rst && (pop ? mg_q && mp && !mp_last : m_go);
            cr_q <= !rst && creq;
        end
        assign sp_mf = mg_q;
        assign sp_fpm = fpm;
        assign sp_creq = cr_q && dirty;                     // (ends with the rebuild)
        // (MPC: already while the matrix command before the vertex runs, so NOENT finds it at that command's dispatch)
        // (MTF: without asking for the flag, which sp_creq has: a product sets it beside its DISP, and the idle loop asks in the next clock)
        assign creq = ev_q && (MTF ? CUP && CMX && k_vtx && (TVX || at_m != 2'd3) : v_cup) && hc0 && tx_k == 3'd0 && (!mbusy || MPC && mrun);
        // MXF: a token waits while the head is a matrix command, or while the clip matrix is dirty and the head is the vertex that
        // needs it or an entry the front takes on the way to it. Nothing these wait for hangs on a token: a stop, a token of the
        // front's own (the queue may be full) and an empty FIFO let the tokens go
        logic thq;
`ifdef GXENG_MXF_MUT
        always_ff @(posedge clk) thq <= MXF && !rst && ev_q && (k_m || dirty);                 // (mutant: held under a stop too)
`else
        // (MXH: a matrix command at work sets dirty with its last word, a clock too late for the hold at its own dispatch)
        logic mrun;
`ifdef GXENG_MXH_MUT
        always_ff @(posedge clk) mrun <= MXH && !rst && (pop ? k_m : mrun);                          // (mutant: held past the command)
`else
        always_ff @(posedge clk) mrun <= MXH && !rst && (pop ? k_m : mrun && a_nx != NX_DISP);
`endif
        always_ff @(posedge clk) thq <= MXF && !rst && ev_q && (k_m || (dirty || mrun) && (v_cup || !bar && !k_tok && !k_beg));
`endif
        assign tk_hold = thq;
`ifndef SYNTHESIS
        // synthesis translate_off
        // +tkmon: what let a polygon's job start although a matrix command has just left the clip matrix dirty
        bit tkmon; int tkm_n = 0; initial tkmon = $test$plusargs("tkmon");
        always_ff @(posedge clk) if (!rst && tkmon && tk && dirty) begin
            tkm_n <= tkm_n + 1;
            if (tkm_n > 200 && tkm_n < 230) $display("tkmon: ev_q %0d ev %0d hidx %0d bar %0d v_cup %0d mrun %0d mbusy %0d hc %0d", ev_q, ev, e_hidx, bar, v_cup, mrun, mbusy, hc);
        end
        // synthesis translate_on
`endif
        // ---- the transform: hc 1 the clock after the vertex's pop, 2..5 its four lane steps (rows 0-3 times CurVertex x,
        // y, z and 0x1000, as SV1), 7..10 its lanes read (x on lane 0', y, z, w); the latches taken at 2
        logic [3:0]  hc;
        logic [2:0]  hg;                    // its group
        logic        htag;                  // it completes a polygon (its w word carries the tag)
        // ---- the write queue (16 x 40 MLAB, two): {tag, group, word, data}; the address is the group's word (ga), and
        // words 0-3 are the position (its x, y, z, w)
        logic [3:0]  wr, wd_p;
        logic [4:0]  wc;
        logic        tp_v;                  // a polygon token queued but not ready (its vertex in flight)
        logic        tp_b, tp_w;            // ... the next completing vertex waits for it; any is
        logic [2:0]  tp_a;                  // its queue entry
        // ---- the token queue (8 x 39 MLAB): {polygon, handler, parameter (a polygon's groups in its low 12 bits)}
        logic [2:0]  qr, qw;
        logic [3:0]  qc;
        wire  [38:0] qh;
        assign q_ne = qc != 4'd0;
        assign tk_poly = qh[38]; assign tk_hidx = qh[37:32]; assign tk_par = qh[31:0]; assign tk_grp = qh[11:0]; assign tk_nc = qh[12];
        wire h_far = !LCOL || hc0 || hc >= 4'd5;                   // no vertex popped in the last four clocks (its colour words are queued)
        // (TGN: a mode 2 NORMAL also as a mode 1 TEXCOORD: no sequence at work, the vertex in transform has queued its T words)
        wire n_tx  = !TGX || at_m != 2'd2 || !tx_hold && (hc0 || hc >= 4'd6);
`ifdef GXENG_LSM_MUT
        wire ready = k_mat ? !sv_v : k_lv ? lu_rdy : k_col ? !lu_busy && cl_n == 3'd0 && (!LCOL || h_far) :
`else
        wire ready = k_lv ? lu_rdy : k_col || k_mat ? !lu_busy && cl_n == 3'd0 && (!LCOL || h_far) && !(k_mat && sv_v) :
`endif
`ifdef GXENG_SP_TEXL_MUT
                     k_tex ? (at_m == 2'd0 || hc == 4'd0 || hc >= 4'd6) :   // (mutant: a raw TEXCOORD's latch before the vertex's T words are queued)
`else
                     // a TEXCOORD's latch (mode 0: two clocks after its pop; mode 1: the sequence's capture) comes after the
                     // vertex in transform has queued its T words (hc 5, 6); mode 1's lane steps after the transform's (hc 2..5)
                     k_tex ? (hc0 || hc >= (at_m == 2'd0 ? 4'd5 : 4'd6)) :
`endif
                     k_nrm ? lu_rdy && h_far && (LU2X || cl_n <= 3'd1) && n_tx :   // (late colours are queued before the unit writes the next: LU2X lu_hold, else within 8 clocks; checked)
`ifdef GXENG_SP_LU_MUT
                     k_vtx ? (hc == 4'd0 && wc <= 5'd7 || hc == 4'd10 && wc <= 5'd6) && !ff_cvb && pu_set_ok && !(pu_done && !mp && (tp_v || qc >= 4'd7)) :   // (mutant: no wait for the lighting unit)
`else
                     // (the queue takes the vertex's nine words with no drain promised: at most 7 waiting at its pop, 6 at
                     // hc 10, where the last vertex's w word goes in that clock)
                     k_vtx ? (hc0 && wc <= 5'd7 || hc == 4'd10 && wc <= 5'd6) && (LCOL ? cl_ok : !lu_busy) && !ff_cvb && pu_set_ok &&
                             !((!mp || mp_last) && pu_done && (tp_b || qc >= 4'd7)) &&
                             !(mp && !pc_ok) :
`endif
                     k_tok ? qc < 4'd7 :
                     k_beg ? qc < 4'd7 && (LPX || !lu_busy) :
                     1'b1;
        // the microcode runs a command it popped: the front waits until it is back at a dispatch (DISP)
        logic mbusy;
        always_ff @(posedge clk)
            if (rst) mbusy <= 1'b0;
            else if (pop && (!mp || mp_last)) mbusy <= 1'b1;
`ifndef GXENG_SP_MMIO_MUT
            // a matrix or test read (MMIO, from NOENT): the front waits as for a stop, since its CLIPUPD runs on the lanes
            // (MS's CLIPL) and writes lane rows (CLIP, S12) the front's TEXCOORD and transform use; entries can arrive meanwhile
            else if (a_nx == NX_JC && a_cond == C_MREQ && cond && !sp_creq) mbusy <= 1'b1;
`endif
            else if (a_nx == NX_DISP) mbusy <= 1'b0;
`ifdef GXENG_SP_DRAIN_MUT
        assign fpop = ev_q && !bar && ready && !(tx_hold && (k_tex || tx_k == 3'd1 || k_vtx && tx_k < 3'd4));   // (mutant: the front runs on beside the microcode's command)
        assign fl_nrm = fpop && k_nrm; assign fl_lv = fpop && k_lv; assign fl_mat = fpop && k_mat;
        assign fp_tx1 = fpop && k_tex && at_m == 2'd1;
        assign fp_vs  = fpop && ff_vtx;
        assign fp_beg = fpop && k_beg;
`else
        wire fpop_f = ev_q && !bar && ready && !(tx_hold && (k_tex || tx_k == 3'd1 || k_vtx && (tx_k < 3'd4 || v_t3))) && !mbusy || fpm;
        // the same, flat: what each kind waits for, from registers alone (go_*), picked by the head's kind (geo10 #4144: the
        // entry RAM -> kind -> bar and ready -> pop -> tx_k, busy, xr1, -1.279 ns). fp_tex, fp_vtx: the pops of those kinds
        wire go_h1  = !mbusy && !(tx_hold && tx_k == 3'd1);
        wire go_col = go_h1 && !lu_busy && cl_n == 3'd0 && h_far;
`ifdef GXENG_LSM_MUT
        wire go_mat = go_h1 && !sv_v;                         // (mutant: the materials changed under a NORMAL's lights)
`else
        wire go_mat = go_col && !sv_v;
`endif
        (* keep = 1 *) wire go_tex = !mbusy && !tx_hold && (TGX || !at_m[1]) && (hc0 || hc >= (at_m == 2'd0 ? 4'd5 : 4'd6));
        wire go_nrm = go_h1 && (TGX ? n_tx : at_m != 2'd2) && lu_rdy && h_far && (LU2X || cl_n <= 3'd1);
        wire go_vtx = !mbusy && !(tx_hold && (tx_k < 3'd4 || v_t3)) && (TVX || at_m != 2'd3) && !dirty && !ff_cvb && pu_set_ok &&
                                     (hc0 && wc <= 5'd7 || hc == 4'd10 && wc <= 5'd6) && (LCOL ? cl_ok : !lu_busy);
        (* keep = 1 *) wire go_vl  = go_vtx && !(pu_done && (tp_b || qc >= 4'd7));     // ... its last word
        wire go_tok = go_h1 && qc < 4'd7;
        wire go_beg = go_tok && (LPX || !lu_busy) && (BGS ? pu_bok : !pu_strip && pu_vn0);   // (BEGF; and the parameter's bit 1 clear)
        wire fp_tex = ev_q && k_tex && go_tex;
        wire fp_vtx = ev_q && k_vtx && (!mp && go_vl || mp && mp_lv && pc_ok && go_vl);   // (k_vtx: mp_lv is mp_last)
`ifdef GXENG_FPF_MUT
        assign fpop = fp_tex || fp_vtx || ev_q && (k_vtx && mp && !mp_lv && go_vtx ||                          // (mutant: a first word with both collect slots full)
`else
        assign fpop = fp_tex || fp_vtx || ev_q && (k_vtx && mp && !mp_lv && pc_ok && go_vtx ||
`endif
                                                   k_col && go_col || k_mat && go_mat || k_nrm && go_nrm || k_lv && go_h1 && lu_rdy || k_tok && go_tok || k_nop && go_h1 ||
`ifdef GXENG_BEGF_OPEN_MUT
                                                   k_beg && !e_data[1] && go_tok && !lu_busy && !pu_strip);
`else
                                                   k_beg && (BGS || !e_data[1]) && go_beg) || fpm;
`endif
`ifdef GXENG_LFP_MUT
        assign fl_nrm = ev_q && k_nrm && go_h1;               // (mutant: a NORMAL that does not wait for the unit)
`else
        assign fl_nrm = ev_q && k_nrm && go_nrm;
`endif
        assign fl_lv  = ev_q && k_lv && go_h1 && lu_rdy;
        assign fl_mat = ev_q && k_mat && go_mat;
        assign fp_tx1 = fp_tex && at_m == 2'd1;
        assign fp_vs  = fp_vtx;
        assign fp_beg = fpop && k_beg;
`ifndef SYNTHESIS
`ifndef GXENG_MPV_MUT   // (the mutant is judged by the lockstep)
        always_ff @(posedge clk) if (!rst && fpop !== fpop_f) $error("gpu3d_gxeng SPLIT: the flat pop %b, %b (hidx %0d)", fpop, fpop_f, e_hidx);
`endif
`endif
`endif
        assign sp_drained = hc0 && cl_n == 3'd0 && wc == 5'd0 && !f_w && !pw_w && !sv_v && !dv_v && tx_k == 3'd0 && !lu_busy && !lu_lvb && vst == 4'd0 && !tp_w && !tw_busy &&
                            pc_v == 2'd0;
        // BOX_TEST writes groups 6-7 (its corners, BOXV), whose beat words the finish unit's store copies: it waits
        // for a background phase 1 to end (the last polygon's completing vertex may be in group 6 or 7). So do POS_TEST
        // and VEC_TEST: their results (POSTEST, 0x278..0x27D) are group 7's words 8-13, FX, FY, W1 and W2 among them
        // (sim/gpu3d/gxdir_gen.py gxdir_testw: with the store refusing records the beats outlast COMMIT and the test)
`ifdef GXENG_SP_BOX_MUT
        wire box_w = 1'b0;                                  // (mutant: BOX_TEST beside a background phase 1)
`elsif GXENG_SP_TESTW_MUT
        wire box_w = e_hidx == PX_HBOX && fu_bgb;          // (mutant: POS_TEST and VEC_TEST beside a background phase 1)
`else
        wire box_w = (e_hidx == PX_HBOX || e_hidx == PX_HPOS || e_hidx == PX_HVEC) && fu_bgb;   // (their first entry, as their others, carries mp)
`endif
`ifdef GXENG_SP_DRAIN_MUT
        assign sp_bar = ev_q && bar && !q_ne;              // (mutant: a stop popped before the front has drained)
`else
        assign sp_bar = ev_q && bar && sp_drained && !q_ne && !box_w && !v_cup && !m_more && !fu_hold || ev_q && mg_q && k_m;
`endif
        always_ff @(posedge clk) if (popu) Pf <= e_data[31:0];
        // ---- lane steps: the transform's (hc 2..5) or the TEXCOORD sequence's (tx_on, lanes 0' and 1)
        wire hl = hc >= 4'd2 && hc <= 4'd5;
        assign hs_row = 3'(hc - 4'd2);
        assign f_hs = hc == 4'd2;
        assign f_hs1 = hc == 4'd1;
        assign f_lo = hl || tx_on;
        assign f_mb = tx_on && !(TVX && tx_v) ? tx_mb[15:0] : mb3_s;
        always_ff @(posedge clk) begin
            f_lm  <= !rst && f_lo;
            f_ldm <= tx_on ? tx_k == 3'd1 : hc == 4'd2;
            f_enm <= tx_on ? 4'b0011 : 4'b1111;
        end
        // a NORMAL needs no wait for a stop's writes in this image: no dispatch word writes a word the lighting unit snoops,
        // nor the word before one the light mask (tools/gxasm/luq.py checks the image; gpu3d_gxlight checks every start)
        assign lu_quiet = CMX;
`ifdef GXENG_LUHOLD_MUT
        assign lu_hold = 1'b0;                              // (mutant: the next colour over one still to be queued)
`else
        assign lu_hold = cl_n != 3'd0 && cl_ld;
`endif
        assign f_rl = 2'(hc - 4'd7);
        assign f_rd = hc >= 4'd7 && hc <= 4'd10;
        // LCOL: a vertex whose colour the lighting unit still computes starts its transform beside it; its three colour words
        // are queued once the colour is in the latches (two clocks after lu_busy falls, as at a pop), and the last of them
        // carries the polygon's tag. Up to four such vertices of one NORMAL wait (cl_m: group and tag, oldest first), so a
        // triangle or quad with one NORMAL is transformed beside it; a vertex after the colour landed waits until the
        // list is empty (it may be the next NORMAL's), and so does a COLOR
        logic [1:0]  lb_q;                  // lu_busy one and two clocks ago
        logic [2:0]  cl_n;                  // vertices in the list
        logic [1:0]  cl_w, cl_r, cp_i;      // its pointers; the head's next colour word
        logic [3:0]  cl_m [0:3];            // {tag, group}
        logic        hlt;                   // the vertex in transform is in the list (hc 3 on)
        logic        cp_ok;                 // the late colour is in the latches (the unit may already work on the next)
        wire  [3:0]  cl_h  = cl_m[cl_r];
        // LPIPE: several NORMALs at work, so a vertex on the list carries its NORMAL's number (cl_q), and its colour is in the
        // latches when that many have landed (lq_d). A vertex goes on the list also when others wait there (their words go first);
        // the words are queued in any clock the transform's are not, also beside the next late vertex's (hc 1..4)
        logic [2:0]  lq_n, lq_d;            // NORMALs popped, colours landed
        logic [2:0]  cl_q [0:3];
        wire         cl_ld = LPX ? cl_q[cl_r] == lq_d : cp_ok;
`ifdef GXENG_LPQ_MUT
        wire         cp_s  = LCOL && hc == 4'd2 && (LPX ? lq_n != lq_d : lb_q[1]);     // (mutant: a vertex before others still on the list)
`else
        wire         cp_s  = LCOL && hc == 4'd2 && (LPX ? lq_n != lq_d || cl_n != 3'd0 : lb_q[1]);
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        // +lpqmon: how often the rule GXENG_LPQ_MUT breaks decides (every colour landed, others still on the list)
        // +fmon=N: 320 clocks from clock N, what the front and the head do, one line a clock
        int fm_at = 0, fm_c = 0; initial if (!$value$plusargs("fmon=%d", fm_at)) fm_at = 0;
        always_ff @(posedge clk) if (!rst) begin
            fm_c <= fm_c + 1;
            if (fm_at != 0 && fm_c >= fm_at && fm_c < fm_at + 320)
                $display("fmon %0d upc %03x head %0d%s pop %b%b hc %0d wc %0d qc %0d txk %0d pcv %0d lu %b%b mbusy %b mgo %b mg %b dirty %b mrun %b hold %b tk %b", fm_c, upc, ev_q ? int'(e_hidx) : -1,
                         k_m ? "m" : k_vtx ? "v" : k_tok ? "t" : " ", pop, fpop, hc, wc, qc, tx_k, pc_v, lu_busy, lu_lvb, mbusy, m_go, mg_q, dirty, mrun, thq, tk);
        end
        bit lpqm; initial lpqm = $test$plusargs("lpqmon");
        always_ff @(posedge clk) if (!rst && lpqm && LPX && LCOL && hc == 4'd2 && lq_n == lq_d && cl_n != 3'd0) $display("lpqmon: %0d on the list", cl_n);
        // synthesis translate_on
`endif
        wire         cp_f  = LPX ? wc <= 5'd6 && (hc <= 4'd1 || (hc == 4'd2 ? cp_s : hc <= 4'd4 && hlt)) : hc == 4'd0 && wc < 5'd15;
        wire         cp_go = cl_n != 3'd0 && cl_ld && cp_f;
        wire         cp_e  = cp_go && cp_i == 2'd2;
`ifdef GXENG_CLZ_MUT
        wire         cl_b0 = 1'b1;                                                      // (mutant: 0.6.0's rule, without the pop's own clock)
`else
        // (lu_busy in the pop's own clock is what puts the vertex on the list, cp_s: one that pops in the clock behind it would pass the
        // vertices still waiting there, and its polygon would start before they are finished)
        wire         cl_b0 = lu_busy;
`endif
`ifdef GXENG_CLQ_MUT
        wire         cl_ok = cl_n == 3'd0 || cl_n < 3'd4 && !cp_ok;                     // (mutant: the next NORMAL's vertex on this one's list)
`else
        wire         cl_ok = LPX ? !cl_n[2] : cl_n == 3'd0 || cl_n < 3'd4 && !cp_ok && cl_b0 && lb_q == 2'b11;
`endif
        always_ff @(posedge clk) begin
            lb_q <= rst ? 2'd0 : {lb_q[0], lu_busy};
`ifdef GXENG_LCOL_MUT
            cp_ok <= !rst;                                                               // (mutant: the late colour not waited for)
`else
            cp_ok <= !rst && (lb_q == 2'b10 || cp_ok && cl_n != 3'd0);
`endif
            lq_n <= rst || !LPX ? 3'd0 : lq_n + 3'(lu_start);
            lq_d <= rst || !LPX ? 3'd0 : lq_d + 3'(lu_land);
            if (hc == 4'd2) hlt <= cp_s;
            if (cp_s) begin cl_m[cl_w] <= {htag, hg}; cl_q[cl_w] <= lq_n; end
            if (rst) begin cl_n <= 3'd0; cl_w <= 2'd0; cl_r <= 2'd0; cp_i <= 2'd0; end
            else begin
                cl_n <= cl_n + 3'(cp_s) - 3'(cp_e);
                cl_w <= cl_w + 2'(cp_s); cl_r <= cl_r + 2'(cp_e);
                if (cp_go) cp_i <= cp_e ? 2'd0 : cp_i + 2'd1;
            end
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (LPX && !rst) begin
            if (cp_s && cl_n == 3'd4) $error("gpu3d_gxeng LPIPE: a fifth vertex on the list");
            if (hc == 4'd2 && !cp_s && lu_cw) $error("gpu3d_gxeng LPIPE: a colour written under a vertex that reads the latches");
            if (wq_we && wc == 5'd16) $error("gpu3d_gxeng LPIPE: the word queue overflows");
        end
        // synthesis translate_on
`endif
        // ---- what the transform queues (one word a clock, hc 2..10)
        logic        wq_we;
        wire         cw_l = LPX ? cp_go : hc == 4'd0;             // a late colour's word
        wire  [1:0]  cw_i = cw_l ? cp_i : {hc[2], hc[0]};         // (hc 2, 3, 4: 0, 1, 2)
        logic [39:0] wq_d;
        function automatic [10:0] ga(input [2:0] g, input int w);
            return 11'h200 + {4'd0, g, 4'(w)};
        endfunction
        always_comb begin
            wq_we = hc >= 4'd5 && hc <= 4'd10 || hc >= 4'd2 && hc <= 4'd4 && !(hc == 4'd2 ? cp_s : hlt) || cp_go; wq_d = '0;
            case (hc)
                // a colour word, from its latch: a COLOR waits at hc 1 and 2, so that the latches hold until the last is queued
                4'd0, 4'd1, 4'd2, 4'd3, 4'd4:
                         wq_d = {cw_l && cl_h[3] && cp_i == 2'd2, cw_l ? cl_h[2:0] : hg, 2'b01, cw_i, {15'd0, g_ff.at_c[cw_i], 12'hFFF}};
                4'd5:    wq_d = {1'b0, hg, 4'd8, {{16{g_ff.at_t[0][15]}}, g_ff.at_t[0]}};
                4'd6:    wq_d = {1'b0, hg, 4'd9, {{16{g_ff.at_t[1][15]}}, g_ff.at_t[1]}};
                4'd10:   wq_d = {htag && !hlt, hg, 4'(hc - 4'd7), f_rsum[43:12]};
                default: wq_d = {1'b0, hg, 4'(hc - 4'd7), f_rsum[43:12]};
            endcase
        end
        wire [39:0] wq_h;
        // EPV: a vertex's last word (its w with the colour queued before it, else its last late colour word) beside it
        wire        wq_ve = hc == 4'd10 ? !hlt : cp_e;
        wire        wq_vh;
        if (EPV) begin : g_wqv
            gpu3d_lram #(.W(41), .AW(4)) u_wq (.clk, .we(wq_we), .waddr(wr), .wdata({wq_ve, wq_d}), .raddr(wd_p), .rdata({wq_vh, wq_h}));
        end else begin : g_wq
            gpu3d_lram #(.W(40), .AW(4)) u_wq (.clk, .we(wq_we), .waddr(wr), .wdata(wq_d), .raddr(wd_p), .rdata(wq_h));
            assign wq_vh = 1'b0;
        end
        wire [2:0]  wq_g = wq_h[38:36];
        wire [3:0]  wq_w = wq_h[35:32];
`ifdef GXENG_SP_WQ40_MUT
        wire        wq_p = wq_w == 4'd0;                                       // (mutant: only x as a position word)
`else
        wire        wq_p = wq_w[3:2] == 2'd0;                                  // a position word (to the outcode unit)
`endif
        // a word goes to the register file in the clock after it is chosen: chosen when the microcode does not write then
        // (we_o) and the lighting unit's writes are not due; a position x word waits for the outcode unit to be idle
`ifdef GXENG_LU2_MUT
        wire fgo = wc != 5'd0 && (W2X || !we_o && !lu_fin) && !(wq_p && wq_w[1:0] == 2'd0 && vst_n != 4'd0) && !tw_busy;   // (mutant: beside the unit's writes)
`else
        // (LFU: the lighting unit takes no write; the finish unit sees the microcode's group words on the second port's pins, and
        // may hold the front while an earlier polygon's record still reads the store)
`ifdef GXFIN_YIELD_MUT
        wire fgo = wc != 5'd0 && !pair_o && (W2X ? !(LU2 && !LFX && lu_fin) && !fu_hold : !we_o && !lu_fin) &&
                   !(wq_p && wq_w[1:0] == 2'd0 && vst_n != 4'd0) && !tw_busy;        // (mutant: over a group word of the microcode's)
`else
        // (and it does not go beside a matrix command's write to the vector matrix, which the lighting unit takes from those pins: a hold
        // can keep words back until such a command runs)
`ifdef GXFIN_YVEC_MUT
        wire yv_o = 1'b0;                                      // (mutant: over a vector matrix word of the microcode's)
`else
        wire yv_o = wa_o[10:4] == LU_A_VEC[10:4];
`endif
        wire fgo = wc != 5'd0 && !pair_o && (W2X ? !(LU2 && !LFX && lu_fin) && !fu_hold && !(LFX && (we_o && (wa_o[10:9] == 2'b01 || yv_o) || cl_cwn)) : !we_o && !lu_fin) &&
                   !(wq_p && wq_w[1:0] == 2'd0 && (FWX ? vst_b : vst_n != 4'd0)) && !tw_busy;
`endif
`endif
        // ---- VTX_16's parameters as the microcode's dispatch collects them (PARAM + its count, pi: 0 and 1, or on
        // from a command a malformed stream cut short): a later stop's handler may read them (POS_TEST, BOX_TEST and
        // VTX_16 itself read PARAM words). Two pending words (a word of the same index replaces its pending one), written
        // in otherwise free slots after the queue; a stop waits until they are in, a third index until a slot frees
        logic [1:0]  pc_v;
        logic [4:0]  pc_i [2];
        logic [31:0] pc_q;                                  // the slot written next's word (two slots in an MLAB)
        wire         pc_k = !pc_v[0];                       // the slot written next
        // MTF: the finish unit writes one word a polygon, its key, and the job waits for it. Collected parameters go one a clock, so without
        // this it waited for the last of them: the key takes the next clock's port
        wire         k_wait = MTF && fu_kreq;
`ifdef GXENG_MTK_MUT
        wire         pc_kw = 1'b0;
`else
        wire         pc_kw = k_wait;
`endif
`ifdef GXENG_W2_TW_MUT
        wire         pcgo = pc_v != 2'd0 && (W2X || !we_o && !lu_fin) && !fgo && !twgo;   // (mutant: beside the microcode's writes)
`else
        // (MPC: not beside a TEXCOORD's own write to the lanes, ffw_m: the parameter matrix's copy takes the same port)
        wire         pcgo = pc_v != 2'd0 && !we_o && (MPX || !lu_fin) && !cl_cwn && (MPX || !fgo) && !twgo && !(MPC && fft_o) && !pc_kw;
`endif
        assign       sv_go = sv_v && !we_o && !cl_cwn && !twgo && !pcgo && !k_wait;
`ifdef GXENG_LSV_MUT
        assign       dv_go = dv_v && !we_o && !cl_cwn && !twgo && !pcgo;                 // (mutant: a direction lost beside a colour)
`else
        assign       dv_go = dv_v && !we_o && !cl_cwn && !twgo && !pcgo && !sv_go && !k_wait;
`endif
        wire         pc_m0 = pc_v[0] && pc_i[0] == pi, pc_m1 = pc_v[1] && pc_i[1] == pi;
        wire         pc_s = pc_m0 ? 1'b0 : pc_m1 ? 1'b1 : pc_v[0];   // the slot a collect takes
        wire         pc_ok = pc_m0 || pc_m1 || !pc_v[0] || !pc_v[1];
`ifdef GXENG_PCM_MUT
        gpu3d_lram #(.W(32), .AW(1)) u_pcd (.clk, .we(fpop && collect), .waddr(1'b0), .wdata(e_data[31:0]), .raddr(pc_k), .rdata(pc_q));   // (mutant: one slot)
`else
        gpu3d_lram #(.W(32), .AW(1)) u_pcd (.clk, .we(fpop && collect), .waddr(pc_s), .wdata(e_data[31:0]), .raddr(pc_k), .rdata(pc_q));
`endif
        logic f_tag;
        assign f_vp_o = fgo && wq_p;
        // PWS: the choice alone, in the order of the go flags
        wire pw_tw = PWS ? tw_busy && !lu_fin : twgo;
`ifdef GXENG_PWS_MUT
        wire pw_pc = PWS ? pc_v != 2'd0 : pcgo;                              // (mutant: a parameter that waits for a TEXCOORD's lanes, over a colour that goes)
`else
        wire pw_pc = PWS ? pc_v != 2'd0 && !(MPC && fft_o) : pcgo;
`endif
        wire pw_sv = PWS ? sv_v : sv_go;
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && PWS && MPX && (twgo || pcgo || sv_go || dv_go) && (pw_tw != twgo || !twgo && (pw_pc != pcgo || !pcgo && pw_sv != sv_go)))
            $error("gpu3d_gxeng PWS: the word chosen (%b%b%b), the one that goes %b%b%b%b", pw_tw, pw_pc, pw_sv, twgo, pcgo, sv_go, dv_go);
        // synthesis translate_on
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && pair_o && (fgo || !MPX && (twgo || pcgo))) $error("gpu3d_gxeng: a front write lost to a pair copy");
        always_ff @(posedge clk) if (!rst && k_wait && mrun) $error("gpu3d_gxeng: a polygon's key beside a matrix command (its last parameter would come late)");
        // synthesis translate_on
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && FWX && f_w && !f_p2) $error("gpu3d_gxeng FWT: a word of the front's not for the second write");
        // synthesis translate_on
        assign f_vp_oa = wq_w[1:0];
        always_ff @(posedge clk) begin
            f_w <= !rst && (fgo || !MPX && (twgo || pcgo) || pair_o);
`ifdef GXENG_MTK_MUT
            pw_w <= MPX && !rst && (twgo || pcgo && !k_wait || sv_go || dv_go);       // (mutant: a parameter lost where the key goes first)
`else
            pw_w <= MPX && !rst && (twgo || pcgo || sv_go || dv_go);
`endif
            pw_a <= pw_tw ? tw_a : pw_pc ? PARAM + 11'(pc_i[pc_k]) : pw_sv ? sv_a : {LU_A_LIGHT[10:6], dv_a[3:2], 2'd0, dv_a[1:0]};
            pw_d <= pw_tw ? tw_d : pw_pc ? pc_q : pw_sv ? sv_d : {{21{dv_d[10]}}, dv_d};
            if (rst) begin sv_v <= 1'b0; dv_v <= 1'b0; end
            else begin sv_v <= ls_pop || sv_v && !sv_go; dv_v <= dv_we || dv_v && !dv_go; end
            if (ls_pop) begin
                sv_a <= e_hidx == LS_HLC ? {LU_A_LIGHT[10:6], e_data[31:30], 4'd4} : e_hidx == LS_HDIF ? 11'h158 : 11'h15E;
                sv_d <= {1'b1, e_data[30:0]};
            end
            if (dv_we) begin dv_a <= dv_an; dv_d <= dv_dn; end
`ifdef GXENG_W2_TW_MUT
            f_p2 <= W2X;                                // (mutant: TEXIMAGE_PARAM's words and the collects on the second write too)
`else
            f_p2 <= W2X && (!twgo && fgo || pair_o);                // (RF_W2: the vertex words alone)
`endif
            f_w3 <= FWX && !rst && fgo && wq_p && wq_w[1:0] == 2'd3;
            // a pair copy's second word (port B's, beside the microcode's first write): no front write is due in a stop (checked)
            if (pair_o) begin
                f_tag <= 1'b0; f_vp <= 1'b0; f_vend <= 1'b0; f_wa <= wa_o[10] ? {2'b11, wa_o[8:0]} : {wa_o[10:6], 2'b10, wa_o[3:0]};
`ifdef GXENG_PAIR_MUT
                f_wd <= {qb[31:1], 1'b0};                        // (mutant: the word's low bit lost)
`else
                f_wd <= qb;
`endif
            end else if (twgo && !MPX) begin f_tag <= 1'b0; f_vp <= 1'b0; f_vend <= 1'b0; f_wa <= tw_a; f_wd <= tw_d; end
            else if (fgo) begin f_tag <= wq_h[39]; f_vp <= wq_p; f_vend <= wq_vh; f_wa <= ga(wq_g, int'(wq_w)); f_wd <= wq_h[31:0]; end
            else if (pcgo && !MPX) begin f_tag <= 1'b0; f_vp <= 1'b0; f_vend <= 1'b0; f_wa <= PARAM + 11'(pc_i[pc_k]); f_wd <= pc_q; end
            else if (FWX) begin f_tag <= wq_h[39]; f_vp <= wq_p; f_vend <= wq_vh; f_wa <= ga(wq_g, int'(wq_w)); f_wd <= wq_h[31:0]; end   // (f_w is 0: nobody reads them)
            if (rst) pc_v <= 2'd0;
            else begin
                if (pcgo) pc_v[pc_k] <= 1'b0;
`ifndef GXENG_SP_PC_MUT
                if (fpop && collect) begin pc_v[pc_s] <= 1'b1; pc_i[pc_s] <= pi; end
`endif
            end
            if (rst) begin wr <= 4'd0; wd_p <= 4'd0; wc <= 5'd0; end
            else begin
                if (wq_we) wr <= wr + 4'd1;
                if (fgo) wd_p <= wd_p + 4'd1;
                wc <= wc + 5'(wq_we) - 5'(fgo);
            end
        end
        // ---- the transform's progress
        assign t3_h = TVX && tx_v && (hc == 4'd4 || hc == 4'd5 || DSX && hc == 4'd3);
        assign t3_r = TVX && tx_v && hc == 4'd6;
        always_ff @(posedge clk) begin
            if (rst) hc <= 4'd0;
            else if (TVX ? fp_vs && !v_t3 || t3_s : fpop && ffv_h) hc <= 4'd1;
            else if (hc != 4'd0) hc <= hc == 4'd10 ? 4'd0 : hc + 4'd1;
            if (fpop && ffv_h) begin hg <= pu_fg; htag <= pu_done; end
        end
        // ---- polygon tokens: queued at the completing vertex's pop (so state tokens behind it queue at once), ready
        // once its w word is written and the outcode unit has its outcodes (it starts on that w and finishes at vst 7
        // before the next vertex's x may go); the microcode's DISP takes a head token only when it is ready
        wire tp_q = fpop && ffv_h && pu_done;
        always_ff @(posedge clk) begin
            if (rst) tp_v <= 1'b0;
            else begin
                if (tp_q) begin tp_v <= 1'b1; tp_a <= qw; end
                // ready once its w word is in: the job reads the vertices' words from SUBPC on, and their outcodes
                // first at the cull's PTRIV, 8 clocks after the DISP, when the outcode unit (vst 1..7 from that w) is done
                if (f_w && f_tag) tp_v <= 1'b0;
            end
        end
        // LPIPE: with late colours a completing vertex is in flight for as long as its NORMAL's lights: several polygons at once, their
        // last words in order, so the ready ones are counted
        logic [3:0] tp_r, tp_n;             // polygon tokens ready, and not yet
        always_ff @(posedge clk)
            if (rst || !LPX) begin tp_r <= 4'd0; tp_n <= 4'd0; end
            else begin
                tp_r <= tp_r + 4'(f_w && f_tag) - 4'(tk && tk_poly);
                tp_n <= tp_n + 4'(tp_q) - 4'(f_w && f_tag);
            end
        assign tp_b = !LPX && tp_v;
        assign tp_w = LPX ? tp_n != 4'd0 : tp_v;
        // ---- TEXIMAGE_PARAM's token: TEXPARAM's words (TEXP, TEXM, T, T + 1, TRT, in its order and values) through the
        // front's write slot; the microcode takes nothing else meanwhile (the next job's T and the FU's TEXP read after).
        // The parameter is the token queue's head: the queue's read side stays on it until its last word (qr moves then;
        // its count, qc, at the take as before), and no write reaches its entry (a write needs qc < 7)
        logic [2:0]  tw_n;                  // words left
        wire  [31:0] tw_p = qh[31:0];
        wire         tw_busy = tw_n != 3'd0;
`ifdef GXENG_W2_TW_MUT
        wire         twgo = tw_busy && (W2X || !we_o && !lu_fin);   // (mutant: beside the microcode's writes)
`else
        wire         twgo = tw_busy && !we_o && !lu_fin && !cl_cwn;
`endif
        wire [2:0]   tw_f = tw_p[28:26];
        logic [10:0] tw_a;
        logic [31:0] tw_d;
        // TXW: TEXP, TEXM and TRT alone. T and T + 1 are TEXPARAM's scratch: nothing reads them before writing them (texpw.py; the finish
        // unit's key, in T, is written by it for each job)
        logic [2:0]  tw_i;
`ifdef GXENG_TXW_MUT
        assign       tw_i = TXW ? tw_n + 3'd2 : tw_n;            // (mutant: T + 1's word last, not TRT's)
`else
        assign       tw_i = TXW && tw_n != 3'd1 ? tw_n + 3'd2 : tw_n;
`endif
        always_comb case (tw_i)
`ifdef GXENG_SSW_MUT
            3'd5:    begin tw_a = FU_A_TEXP;        tw_d = tw_p ^ 32'h8000_0000; end         // (mutant: the word a save state reads, its top bit wrong)
`else
            3'd5:    begin tw_a = FU_A_TEXP;        tw_d = tw_p; end
`endif
            3'd4:    begin tw_a = FF_A_TEXM;        tw_d = {30'd0, tw_p[31:30]}; end
            3'd3:    begin tw_a = FU_A_T;           tw_d = {29'd0, tw_f ^ 3'd1}; end
            3'd2:    begin tw_a = FU_A_T + 11'd1;   tw_d = {31'd0, tw_f == 3'd6}; end
            default: begin tw_a = FU_A_TRT;         tw_d = {31'd0, tw_f == 3'd1 || tw_f == 3'd6}; end
        endcase
        always_ff @(posedge clk)
            if (rst) tw_n <= 3'd0;
            else if (tk_hw) tw_n <= TXW ? 3'd3 : 3'd5;
            else if (twgo) tw_n <= tw_n - 3'd1;
`ifdef GXENG_SP_ORD_MUT
        assign q_rdy = q_ne;                                    // (mutant: a polygon token taken before its last vertex is in)
`elsif GXENG_SP_TW_MUT
        assign q_rdy = q_ne && !(tp_v && qr == tp_a);           // (mutant: the next token before TEXIMAGE_PARAM's words are in)
`else
        assign q_rdy = q_ne && (LPX ? !(tk_poly && tp_r == 4'd0) : !(tp_v && qr == tp_a)) && !tw_busy;
`endif
        // ---- the token queue
        wire        q_we = tp_q || (fpop && (k_tok || k_beg));
        wire [5:0]  q_h  = k_beg ? 6'd39 : e_hidx;             // BEGF: the front's BEGIN to BEGT
`ifdef GXENG_SP_NC_MUT
        wire [38:0] q_d  = {tp_q, q_h, e_data[31:14], tp_q ? {pu_q4, 1'b0, pu_tok} : e_data[13:0]};     // (mutant: the parity not carried)
`else
        // (a polygon token's other bits are the completing vertex's entry's: its handler and parameter are read only for
        // a state token, tk_poly 0)
        // (BEGF: bit 13 the polygon's kind, its job's quad flag)
        // (BEGS: bit 14 its BEGIN's first, bit 15 a strip's; a BEGIN's token: the groups it frees, bit 8 set after a strip)
        wire [38:0] q_d  = {tp_q, q_h, e_data[31:16], BGS && tp_q ? {pu_strip, pu_fst} : e_data[15:14],
                            tp_q ? {pu_q4, pu_tnc, pu_tok} : BGS && k_beg ? {5'd0, pu_strip, pu_opn} : e_data[13:0]};
`endif
        assign cu_push = tp_q; assign cu_pg = pu_tok[8:0]; assign cu_land = f_w && f_tag;
        gpu3d_lram #(.W(39), .AW(3)) u_tq (.clk, .we(q_we), .waddr(qw), .wdata(q_d), .raddr(qr), .rdata(qh));
        always_ff @(posedge clk) begin
            if (rst) begin qr <= 3'd0; qw <= 3'd0; qc <= 4'd0; end
            else begin
                if (q_we) qw <= qw + 3'd1;
`ifdef GXENG_SP_TWQ_MUT
                if (tk) qr <= qr + 3'd1;                                // (mutant: the parameter's entry left at its take)
`else
                if (tk && !tk_hw || twgo && tw_n == 3'd1) qr <= qr + 3'd1;
`endif
                qc <= qc + 4'(q_we) - 4'(tk);
            end
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst) begin
            if (!LPX && cl_n != 3'd0 && cp_ok && lu_fin) $error("gpu3d_gxeng LCOL: the next colour before a late one is queued");
            if (wq_we && wc == 5'd16 && !fgo) $error("gpu3d_gxeng SPLIT: write queue overflow");
            if (q_we && qc == 4'd8 && !tk) $error("gpu3d_gxeng SPLIT: token queue overflow");
            if (pop && !bar) $error("gpu3d_gxeng SPLIT: the microcode popped a front entry (hidx %0d)", e_hidx);
            if (MPC && ev_q && k_m && mp && m_last != mp_last) $error("gpu3d_gxeng MPC: the last parameter (hidx %0d, pi %0d)", e_hidx, pi);
            if (fpop && pop) $error("gpu3d_gxeng SPLIT: both dispatchers popped");
            if (v_opo && (!hc0 || tx_k != 3'd0)) $error("gpu3d_gxeng SPLIT: a microcode lane step beside the front's");
            if (f_w1 && (we_m || lu_cw && !LU2)) $error("gpu3d_gxeng SPLIT: the front's write beside another's");
            if (f_w && f_vp && out_m == O_VPOS) $error("gpu3d_gxeng SPLIT: two position words at once");
            if (fpop && ff_vtx && (hl || t3_w || hc != 4'd0 && hc != 4'd10)) $error("gpu3d_gxeng SPLIT: a vertex while the transform runs");
            if (TVX && t3_w && hc != 4'd0) $error("gpu3d_gxeng TG3: a transform beside a vertex that waits for its texture words");
            if (TVX && t3_d && (tx_k != 3'd0 || ff_tx1 || fp_txn)) $error("gpu3d_gxeng TG3: a vertex's sequence over another (tx_k %0d)", tx_k);
            if (TVX && tx_on && tx_v && ffw_m && fft_m) $error("gpu3d_gxeng TG3: a raw coordinate written under the sequence");
            if (TVX && at_m == 2'd3 && ev && ff_isv) $error("gpu3d_gxeng TG3: a mode 3 vertex for the microcode");
            if (TVX && (t3_c ? hc != (DSX ? 4'd2 : 4'd3) : (t3_h && !(DSX && tx_k == 3'd7) || t3_r) && tx_k != 3'd0)) $error("gpu3d_gxeng TG3: the sequence's capture at hc %0d (tx_k %0d)", hc, tx_k);
            if (TVX && (t3_c && (!DSX || fft_m) || t3_h || t3_r) && ffw_m && !ffv_m) $error("gpu3d_gxeng TG3: a COLOR or TEXCOORD while the parameter latch keeps TexCoords");
            if (TVX && rf_we && (rf_wa == FF_A_TEXC || rf_wa == FF_A_TEXC + 11'd1) && rf_wd != 32'd0) $error("gpu3d_gxeng TG3: the microcode writes TexCoords");
            if (tx_on && hl) $error("gpu3d_gxeng SPLIT: the TEXCOORD sequence beside the transform's steps");
            if ((hc == 4'd5 || hc == 4'd6) && tx_k != 3'd0) $error("gpu3d_gxeng SPLIT: texture words queued before the sequence's capture");
        end
`ifdef GXENG_SP_DBG
        // (simulation: records po_valid && po_ready counted as the testbench dumps them; the window by that count)
        int dbgc = 0, dbgr = 0;
        always_ff @(posedge clk) if (!rst) begin
            if (po_valid && po_ready) dbgr <= dbgr + 1;
            if (fpop) dbgc <= dbgc + 1;
        end
        always_ff @(posedge clk) if (!rst && dbgr >= `GXENG_SP_DBG - 40 && dbgr <= `GXENG_SP_DBG + 4) begin
            if (po_valid && po_ready) $display("SPDBG record %0d type %0d", dbgr + 1, po_type);
            if (fpop) $display("SPDBG fpop hidx %0d mp %0d par %08x hc %0d tx %0d atm %0d lu %0d", e_hidx, mp, e_data[31:0], hc, tx_k, at_m, lu_busy);
            if (pop) $display("SPDBG mpop hidx %0d par %08x", e_hidx, e_data[31:0]);
            if (f_w) $display("SPDBG fw [%03x] = %08x vp %0d tag %0d", f_wa, f_wd, f_vp, f_tag);
            if (tk) $display("SPDBG tk poly %0d hidx %0d grp %03x", tk_poly, tk_hidx, tk_grp);
            if (we_m && wa_m[10:9] == 2'b01 && wa_m[3:0] != 4'd7 && wa_m[3:0] < 4'd10) $display("SPDBG mw [%03x] = %08x upc %03x", wa_m, R, upc);
        end
`endif
        longint ncl = 0;                    // clocks (the traces' time stamps)
        always_ff @(posedge clk) ncl <= ncl + 1;
`ifdef GXENG_SP_PROF
        // the front's state a clock (all clocks; and those with the microcode in no polygon job and no command), printed
        // every 2^GXENG_SP_PROF clocks: where the front's time goes (simulation only, +define+GXENG_SP_PROF=20)
        localparam int NFC = 17;
        longint fcl [3][NFC];
        int fc;
        always_comb begin
            if (!ev_q) fc = 0;
            else if (mbusy) fc = 1;
            else if (bar) fc = !sp_drained ? 2 : q_ne ? 3 : 4;
            else if (fpop) fc = 5;
            else if (tx_hold && (k_tex || tx_k == 3'd1 || k_vtx && tx_k < 3'd4)) fc = 6;
            else if (k_vtx) fc = hc != 4'd0 && hc != 4'd10 ? 7 : lu_busy ? 8 : ff_cvb ? 9 : wc > 5'd7 ? 10 : !pu_set_ok ? 11 : 12;
            else if (k_tex) fc = 13;
            else if (k_col || k_nrm || k_mat || k_lv) fc = 14;
            else if (k_tok) fc = 15;
            else fc = 16;
        end
        initial for (int i = 0; i < 3; i++) for (int k = 0; k < NFC; k++) fcl[i][k] = 0;
        always_ff @(posedge clk) if (!rst) begin
            fcl[0][fc] <= fcl[0][fc] + 1;
            if (!g_pu.bvalid && !mbusy) fcl[1][fc] <= fcl[1][fc] + 1;
            if (!g_fu.fu_busy) fcl[2][fc] <= fcl[2][fc] + 1;
        end
        // refill: microcode-idle clocks from a stop's end (mbusy falls) to the next polygon job; stops by handler index
        longint nref = 0, nrefc = 0;
        longint bh [64], bw [64];           // bw: clocks the front waits at a stop (draining, or the token queue), by its handler
        logic refill = 1'b0, mb_q = 1'b0;
        initial for (int k = 0; k < 64; k++) begin bh[k] = 0; bw[k] = 0; end
        always_ff @(posedge clk) if (!rst) begin
            mb_q <= mbusy;
            if (mb_q && !mbusy) refill <= 1'b1;
            if (g_pu.bvalid) refill <= 1'b0;
            if (refill && !g_pu.bvalid && !mbusy) nref <= nref + 1;
            if (mb_q && !mbusy) nrefc <= nrefc + 1;
            if (pop && (!mp || mp_last)) bh[h_in] <= bh[h_in] + 1;
            if (fc == 2 || fc == 3) bw[e_hidx] <= bw[e_hidx] + 1;
        end
        // (tb_geom runs no final blocks: the counts so far every 2^GXENG_SP_PROF clocks; the last lines are the run's)
        always_ff @(posedge clk) begin
            if (ncl[`GXENG_SP_PROF-1:0] == '1) begin
                $display("SPPROF front: empty mcmd bar-drain bar-tok bar-go pop txhold vtx-hc vtx-lu vtx-cvb vtx-wq vtx-ring vtx-tpv tex colnrm-lu tok other");
                $write("SPPROF refill %0d clocks after %0d stops; stops by handler:", nref, nrefc);
                for (int k = 0; k < 64; k++) if (bh[k] != 0) $write(" %0d:%0d", k, bh[k]);
                $write("\n");
                $write("SPPROF stop waits by handler:");
                for (int k = 0; k < 64; k++) if (bw[k] != 0) $write(" %0d:%0d", k, bw[k]);
                $write("\n");
                for (int i = 0; i < 3; i++) begin
                    $write("SPPROF %s", i == 0 ? "all  " : i == 1 ? "midle" : "fidle");
                    for (int k = 0; k < NFC; k++) $write(" %0d", fcl[i][k]);
                    $write("\n");
                end
            end
        end
`endif
        // synthesis translate_on
`endif
    end else begin : g_nosp
        assign lu_quiet = 1'b0; assign lu_hold = 1'b0;
        assign t3_h = 1'b0; assign t3_r = 1'b0;
        assign fpop = 1'b0; assign fp_tx1 = 1'b0; assign fp_vs = 1'b0; assign fp_beg = 1'b0; assign sp_mf = 1'b0; assign sp_creq = 1'b0; assign sp_fpm = 1'b0; assign tk_hold = 1'b0; assign cu_push = 1'b0; assign cu_pg = '0; assign cu_land = 1'b0; assign sp_bar = 1'b0; assign q_ne = 1'b0; assign q_rdy = 1'b0; assign tk_poly = 1'b0; assign tk_hidx = '0;
        assign tk_par = '0; assign tk_grp = '0; assign tk_nc = 1'b0; assign sp_drained = 1'b1; assign f_w = 1'b0; assign pw_w = 1'b0; assign pw_a = '0; assign pw_d = '0; assign sv_v = 1'b0; assign dv_v = 1'b0; assign f_vend = 1'b0; assign f_w3 = 1'b0; assign f_wa = '0; assign f_wd = '0;
        assign f_vp = 1'b0; assign f_vp_o = 1'b0; assign f_vp_oa = '0; assign f_lo = 1'b0; assign f_lm = 1'b0; assign f_mb = '0;
        assign f_hs = 1'b0; assign f_hs1 = 1'b0; assign fl_nrm = 1'b0; assign fl_lv = 1'b0; assign fl_mat = 1'b0; assign f_ldm = 1'b0; assign f_enm = '0; assign Pf = '0; assign f_rl = '0; assign f_rd = 1'b0; assign hs_row = '0;
    end endgenerate

    // FF: the vector MAC. Four lanes of 8 rows (MLAB), each times the scalar MAC's MB operand (16-bit signed:
    // CurVertex by row or 0x1000, MB3), accumulated in 44 bits (lanes 1-3; lane 0 is the scalar MAC). Rows 0-3: a clip-matrix column (written with
    // the register file's CLIP words, CLIP + 4 row + lane); lanes 0 and 1, rows 4-6: a texture-matrix column
    // (TEX + 4 (row - 4) + lane), row 7: RawTexCoords[lane] << 12 (with its word, or the dispatcher's
    // TEXCOORD). VLD starts at row 0, VLDT at row 4, VADD takes the next row; the stages are the scalar
    // MAC's (operands in O, product in M, sum in A), so a lane is read 3 after its last step (XS = VXR:
    // xsh 0-3 bits 12..43, 4-7 bits 24..39 sign-extended)
`ifdef GXENG_MW_DBG
    // (debug: register-file writes, pops and records in a window of records, the same in either build: A/B against the split)
    int mwr = 0;
    always_ff @(posedge clk) if (!rst) begin
        if (po_valid && po_ready) mwr <= mwr + 1;
        if (mwr >= `GXENG_MW_DBG - 12 && mwr <= `GXENG_MW_DBG + 4) begin
            if (po_valid && po_ready) $display("MW record %0d type %0d", mwr + 1, po_type);
            if (popu) $display("MW pop hidx %0d par %08x", e_hidx, e_data[31:0]);
            if (rf_we) $display("MW w [%03x] = %08x src %0d%0d%0d%0d%0d upc %03x", rf_wa, rf_wd, we_m, LUNIT && lu_cw, VF_ON && vf_cw, VFU && fu_cw, SP && f_w, upc);
            if (ffw_m && fft_m) $display("MW hwraw (the dispatcher's TEXCOORD into lane row 7)");
`ifdef GXENG_MW_UPC
            if (mwr == `GXENG_MW_DBG - 1) $display("MW c upc %03x nx %0d h_in %0d dx_s %0d ehidx %0d ev %0d fpop %0d mbusy %0d", upc, a_nx, h_in, dx_s, e_hidx, ev, fpop, g_sp.mbusy);
`endif
        end
    end
`endif
`ifdef GXENG_DIRTYHAZ
    // (simulation: each vertex the DIRTYD fix sends to SUBV, which the fast path took before)
    always_ff @(posedge clk) if (!rst && a_nx == NX_DISP && ev && ff_vtx && dirty_now && !dirty && !lu_busy && !ff_tm_busy)
        $display("DIRTYHAZ upc %03x hidx %0d", upc, e_hidx);
`endif
`ifdef GXENG_RFDUMP
    // (debug: every register-file write outside the vertex groups, in order, with the clock)
    integer rfd = 0; longint rfc = 0;
    initial rfd = $fopen("rfw.txt", "w");
    always_ff @(posedge clk) begin
        rfc <= rfc + 1;
        if (!rst && rf_we && (rf_wa[10:9] != 2'b01 || rf_wa[8:7] == 2'b00)) $fwrite(rfd, "%0d %03x %08x\n", rfc, rf_wa, rf_wd);
        if (!rst && fu_push) $fwrite(rfd, "%0d P%0d %08x\n", rfc, fu_pt, fu_ow ? 32'd0 : 32'd0);
        if (!rst && fu_ow) $fwrite(rfd, "%0d O%0d %08x\n", rfc, fu_owk, fu_owd);
        if (!rst && g_fu.u_fu.go) $fwrite(rfd, "%0d G%0d %0d %0d %02x %02x %02x %02x\n", rfc, a_xarg[0], g_fu.u_fu.ln, g_fu.u_fu.cs,
                                          g_fu.u_fu.la[0], g_fu.u_fu.la[1], g_fu.u_fu.la[2], g_fu.u_fu.la[3]);
    end
`endif
    generate if (FF) begin : g_vx
        // M32: ADDM (no other image with these lanes has it) is VLDN, a load at the next row
        // NALU: every step is the lanes': LD loads row 0, ADD row 24 (the words 060 to 06F), VLD row 8, VLDT row 16
        wire        v_op = NX ? b_acc != 3'(ACC_NONE) :
                                b_acc == 3'(ACC_VLD) || b_acc == 3'(ACC_VADD) || b_acc == 3'(ACC_VLDT) || M3X && b_acc == 3'(ACC_ADDM);
        assign v_opo = v_op;
        // MS: a VLD with MB = QB starts at row 8 (CLIPL; the transform's VLD takes MB3, POS_TEST's too)
        logic [4:0] vcnt4;
        // MS: the 3-bit row counter is vcnt4's low bits (both step on every vector step, v_row4's low bits are v_row's
        // and both power up 0), so no counter of its own
        logic [2:0] vcnt;
`ifdef GXENG_VCNT_MUT
        wire  [2:0] vcnt_r = MSX ? {vcnt4[2:1], 1'b0} : vcnt;                    // (mutant: the row's bit 0 lost)
`else
        wire  [2:0] vcnt_r = MSX ? vcnt4[2:0] : vcnt;
`endif
        assign v_row = b_acc == 3'(ACC_VLD) ? 3'd0 : b_acc == 3'(ACC_VLDT) ? 3'd4 : vcnt_r;
        // FF_TC1, MS: the lanes' rows are 16 deep (the same blocks)
        // VMM: 32 deep, a VLDT with MB = QB starts at row 16 (the parameter matrix's; the texture transform's takes MB3)
        localparam int VAW = VMX ? 5 : (MSX || FF_TC1) ? 4 : 3;
        // (NALU: the fourth row of a 4x3's or 3x3's parameters is row 27, (0, 0, 0, 1000h))
`ifdef GXENG_ROW27_MUT
        wire        v_r27  = 1'b0;                                                                 // (mutant: the last 4x4's fourth row)
`else
        wire        v_r27  = NX && s_m12 && vcnt4 == 5'd19;
`endif
        wire  [4:0] v_row4 = NX ? (b_acc == 3'(ACC_LD) ? 5'd0 : b_acc == 3'(ACC_ADD) ? 5'd24 : b_acc == 3'(ACC_VLD) ? {1'b0, b_mb == 2'(MB_QB), 3'd0} :
                                   b_acc == 3'(ACC_VLDT) ? 5'd16 : {vcnt4[4], vcnt4[3] || v_r27, vcnt4[2:0]}) :
                             (b_acc == 3'(ACC_VLD) && b_mb == MB_QB) ? 5'd8 : b_acc == 3'(ACC_VLD) ? 5'd0 :
                             (VMX && b_acc == 3'(ACC_VLDT) && b_mb == MB_QB) ? 5'd16 : b_acc == 3'(ACC_VLDT) ? 5'd4 : vcnt4;
        // VMM: a collected parameter's row and column in the parameter matrix (three words a row for 4x3 and 3x3)
        // (MPC: also those the front collected, through its write)
        wire        sm_we = VMX && (MPC ? we_m || SP && f_w1 : we_m) && sm_wa[10:4] == PARAM[10:4];
        wire [10:0] sm_wa = MPC ? we_m ? wa_m : f1_a : wa_m;
        wire [31:0] sm_wd = MPC ? we_m ? R : f1_d : R;
        logic [1:0] sm_r, sm_c;
`ifdef GXENG_VMM_ROW_MUT
        always_comb {sm_r, sm_c} = sm_wa[3:0];                                  // (mutant: every parameter as a 4x4's)
`else
        always_comb if (s_m12) case (sm_wa[3:0])
            4'd0, 4'd1, 4'd2:  begin sm_r = 2'd0; sm_c = sm_wa[1:0]; end
            4'd3, 4'd4, 4'd5:  begin sm_r = 2'd1; sm_c = 2'(sm_wa[3:0] - 4'd3); end
            4'd6, 4'd7, 4'd8:  begin sm_r = 2'd2; sm_c = 2'(sm_wa[3:0] - 4'd6); end
            default:           begin sm_r = 2'd3; sm_c = 2'(sm_wa[3:0] - 4'd9); end
        endcase else {sm_r, sm_c} = sm_wa[3:0];
`endif
        wire sm_12 = e_data[37:32] == 6'd8 || e_data[37:32] == 6'd10 || e_data[37:32] == 6'd11;   // (0x17, 0x19, 0x1A)
        // DSA: a product's parameters lie in the chain's four RAMs (a 3x3's in the last three), any other command's in the last one alone
        wire sm_ch = e_data[37:32] == 6'd9 || e_data[37:32] == 6'd10 || e_data[37:32] == 6'd11, sm_33 = e_data[37:32] == 6'd11;
        logic s_ch, s_33;
        wire sm_eq = sm_12 == s_m12 && (!DSX || sm_ch == s_ch && sm_33 == s_33);
        always_ff @(posedge clk) if (collect && (pop || sp_fpm)) begin s_ch <= sm_ch; s_33 <= sm_33; end
        function automatic logic fit16(input logic [31:0] v); fit16 = v[31:15] == 17'd0 || v[31:15] == '1; endfunction
        always_ff @(posedge clk) if (VMX) begin
            if (collect && (pop || sp_fpm)) s_m12 <= sm_12;
            // an incomplete command's parameters stay for the next one (ExecParamCount): VTX_16's first word goes past the lanes
            // (the front's write), and a 4x4's or SHININESS's lie in other rows than a 4x3's (synth 1, 5, 6)
`ifdef GXENG_VMM_SEQ_MUT
            s_seq <= 1'b1;                                                      // (mutant: the lanes taken whatever came before)
`else
            if (collect) s_seq <= (pop || sp_fpm) && (pi == 5'd0 || s_seq && sm_eq);
`endif
            if (sm_we && sm_wa[3:0] == 4'd0) s_aff <= 1'b1;
`ifndef GXENG_VMM_AFF_MUT
            else if (sm_we && sm_wa[1:0] == 2'd3 && sm_wd != (sm_wa[3:2] == 2'd3 ? 32'h1000 : 32'd0)) s_aff <= 1'b0;
`endif
            if (rst) begin mpfit <= '0; mvfit <= '0; end
            else begin
                if (rf_we && rf_wa[10:4] == FF_A_POS[10:4] && rf_wa[3:2] != 2'd3) mpfit[rf_wa[3:0]] <= fit16(rf_wd);
                if (rf_we && rf_wa[10:4] == LU_A_VEC[10:4] && rf_wa[3:2] != 2'd3) mvfit[rf_wa[3:0]] <= fit16(rf_wd);
`ifndef GXENG_VMM_FIT_MUT
                if (rf_we2 && rf_wa2[10:4] == LU_A_VEC[10:4] && rf_wa2[3:2] != 2'd3) mvfit[rf_wa2[3:0]] <= fit16(rf_wd2);   // (mutant: not the pair copies)
`endif
            end
        end else begin s_m12 <= 1'b0; s_aff <= 1'b0; s_seq <= 1'b0; mpfit <= '0; mvfit <= '0; end
        wire         pf_we = PFM ? we_m : rf_we;
`ifdef GXENG_PFM_MUT
        wire  [10:0] pf_wa = PFM ? {wa_m[10:1], !wa_m[0]} : rf_wa;               // (mutant: the neighboring word's test)
`else
        wire  [10:0] pf_wa = PFM ? wa_m : rf_wa;
`endif
        wire  [31:0] pf_wd = PFM ? R : rf_wd;
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && MSX && PFM && rf_we && !we_m && rf_wa[10:5] == 6'd0)
            $error("gpu3d_gxeng PFM: a matrix word not from the microcode, %03x", rf_wa);
        // synthesis translate_on
`endif
        always_ff @(posedge clk) begin
            if (MSX && v_op) vcnt4 <= v_row4 + 5'd1;
            if (rst) begin pfit <= '1; phfit <= '1; pcfit <= '1; end
            else if (MSX && pf_we && pf_wa[10:4] == FF_A_PROJ[10:4]) begin
                pfit[pf_wa[3:0]] <= pf_wd[31:15] == 17'd0 || pf_wd[31:15] == '1;
                // hi = v[31:16] + v[15] overflows 16 bits only for v[31:15] = 0x7FFF, 1
                if (pf_wa[3:2] == 2'd3) phfit[pf_wa[1:0]] <= pf_wd[31:15] != 17'h0FFFF;
            end else if (MSX && pf_we && pf_wa[10:4] == FF_A_POS[10:4] && pf_wa[1:0] == 2'd3)
                pcfit[pf_wa[3:2]] <= pf_wd[31:15] == 17'd0 || pf_wd[31:15] == '1;
        end
        assign ms_sp = MSX && b_acc == 3'(ACC_VADD) && b_mb == MB_QB ? {vcnt4 == 5'd12, vcnt4 == 5'd11} : 2'b00;
        logic signed [31:0] vm_q [4], vma [4];
        // lanes 1-3 keep bits 0..43 only: the readers take bits 12..43 and 24..39, which modulo 2^44
        // sums give exactly. Each lane accumulates in its two DSP blocks (docs/gx-area-map.md a1): vah the sum of
        // row[31:16] * MB (bits 16..43 of the lane), val the sum of row[15:0] * MB (the low half zero-extended), so
        // the lane is (vah << 16) + val mod 2^44. They step at M from the operand registers (vma, mb), a clock
        // before the A stage summed the product register: the DSP's multiply-accumulate with its own output
        // register as the accumulator, no soft adders. vah/val after a clock hold what vacc held a clock later
        logic [43:0] vah [4];          // a1x: the high sum's block keeps 44 bits too; bits 0..27 are read
        logic [43:0] val [4];
        assign vm0_q = vm_q[0];
        logic mx_ld, mx_st;                                                    // (M32: the microcode's step in M: a load, any)
        always_ff @(posedge clk) begin mx_ld <= M3X && !rst && v_op && b_acc != 3'(ACC_VADD); mx_st <= M3X && !rst && v_op; end
        wire v_mvl = M3X ? mx_ld : !rst && (acc_m == 3'(ACC_VLD) || acc_m == 3'(ACC_VLDT));
        wire v_men = M3X ? mx_st : v_mvl || (!rst && acc_m == 3'(ACC_VADD));
        // SPLIT: the front's lane steps (its transform, the TEXCOORD sequence) in place of the microcode's, which come only
        // while the front is drained; lane 0' (lane 0's blocks) is the front's alone, the scalar MAC stays the microcode's
        wire [15:0] lb = (SP && f_lo) ? f_mb : mb_n[15:0];
        // M32: the lanes' common factor, 32 bits: a register-file word, or 16 bits of the front's or of MB3's
        wire [31:0] lw = (f_lo || b_mb == 2'(MB_MB3)) ? {{16{f_mb[15]}}, f_mb} : qb;
        wire        lld = (SP && f_lm) ? f_ldm : v_mvl;
        // FF_TC1: the sequence reads rows 4, 5, 6 and TC_T12 (8; with MS 13, since MS keeps the position matrix in
        // rows 8-12)
        localparam logic [3:0] TC_T12 = MSX ? 4'd13 : 4'd8;
        wire [VAW-1:0] vr_n = MSX ? VAW'(v_row4) : VAW'(v_row);
`ifdef GXENG_TC1_MUT
        // mutant (simulation only): the fourth step reads T8 again instead of T12
        wire [VAW-1:0] vr_l = tx_on ? VAW'(tx_k == 3'd4 ? 4'd6 : 4'(3 + tx_k)) : (SP && f_lo) ? VAW'(hs_row) : vr_n;
`else
        wire [VAW-1:0] vr_l = tx_on ? VAW'(tx_k == 3'd4 ? (tx_n || TVX && tx_v ? 4'd7 : TC_T12) : 4'(3 + tx_k)) : (SP && f_lo) ? VAW'(hs_row) : vr_n;
`endif
        // lane 1's bits 12..27 of (vah << 16) + val (a1's halves)
        // (TG3: and 24..39)
        localparam int TLW = TVX ? 40 : 37;
        wire [TLW-1:0] tx_l1 = {(TLW - 16)'(vah[1]), 16'd0} + TLW'(val[1]);
        wire [15:0] tx_t1o = TVX && tx_v ? tx_l1[TLW-1 -: 16] : TGX && tx_n ? tx_l1[36:21] : tx_l1[27:12];
        assign tx_t1 = DSX ? tx_t0f : tx_t1o;                                  // (DSA: the clock after s, from the same place)
        // SPLIT: the front's lane reads (the transform's x on lane 0', y, z, w at hc 7..10; the TEXCOORD sequence's
        // capture of lane 0' at tx_k 7) go through the microcode's lane reader below, whose select they take: the
        // microcode reads no lane then (it steps none beside the front, and reads lanes only after its own steps)
        genvar vc;
        // the lanes' copies watch every writer but the finish unit, which writes only vertex groups (0x200 up) and the key,
        // none of them copied here (checked): its pending-word priority stays out of the lane RAMs' write enables (#4118)
        localparam bit LNW = VFIN != 0 && VFU;
        wire         ln_we = LNW ? we_m || (LUNIT && lu_cw && !LU2) || (SP && f_w1) : rf_we;
        wire  [10:0] ln_wa = !LNW ? rf_wa : we_m ? wa_m : lu_w ? lu_cwa : f1_a;
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && CLX && FBSX && rf_we && rf_wa >= FU_A_LA && rf_wa < FU_A_LA + 11'd10 && rf_wd[12])
            $error("gpu3d_gxeng CLU: a list word marked as a clip copy (%08x)", rf_wd);
        always_ff @(posedge clk) if (!rst && LNW && fu_w && (rf_wa[10:4] == FF_A_CLIP[10:4] || rf_wa[10:4] == FF_A_TEX[10:4] ||
                                     rf_wa[10:4] == FF_A_POS[10:4] || rf_wa[10:2] == FF_A_S12[10:2] || rf_wa[10:1] == FF_A_RAWTC[10:1]))
            $error("gpu3d_gxeng: the finish unit wrote a copied word, %03x", rf_wa);
        // synthesis translate_on
`endif
        // DSA: a synthesis gets no lanes beside the chain (g_ds); in simulation they run there, and every sum that is read is compared
`ifdef ALTERA_RESERVED_QIS
        localparam int NLN = DSX ? 0 : 4;
`else
        localparam int NLN = 4;
`endif
        for (vc = NLN; vc < 4; vc++) begin : g_nolane
            assign vm_q[vc] = '0; assign vah[vc] = '0; assign val[vc] = '0;
        end
        for (vc = 0; vc < NLN; vc++) begin : g_lane
            wire rf_clip = ln_we && ln_wa[10:4] == FF_A_CLIP[10:4] && ln_wa[1:0] == 2'(vc);
            wire rf_tex  = vc < 2 && ln_we && ln_wa[10:4] == FF_A_TEX[10:4] && ln_wa[3:2] != 2'd3 && ln_wa[1:0] == 2'(vc);
            wire rf_raw  = vc < 2 && ln_we && ln_wa == FF_A_RAWTC + 11'(vc);
            wire hw_raw  = vc < 2 && ffw_m && fft_m;
            wire [15:0] hraw = ffd_m[16 * (vc % 2) +: 16];
            // FF_TC1: row TC_T12 (lanes 0 and 1) holds the texture matrix's T12 + lane
            wire rf_t12  = FF_TC1 && vc < 2 && ln_we && ln_wa[10:4] == FF_A_TEX[10:4] && ln_wa[3:2] == 2'd3 && ln_wa[1:0] == 2'(vc);
            // MS: lane r, row 8 + k: the position matrix's word 4 r + k
`ifdef GXENG_MS_MUT
            wire rf_pos  = MSX && ln_we && ln_wa[10:4] == FF_A_POS[10:4] && ln_wa[3:2] == (2'(vc) ^ 2'd1);   // (mutant: the next lane's row)
`else
            wire rf_pos  = MSX && ln_we && ln_wa[10:4] == FF_A_POS[10:4] && ln_wa[3:2] == 2'(vc);
`endif
            // MS: row 12 takes the writes to S12 + lane (CLIPL's Pos[r][3] << 16; the matrix products' row 3 otherwise,
            // which CLIPL never reads: it writes row 12 first when it multiplies it by a non-zero hi)
            // SPLIT: a polygon job's write to S12 + lane (TMP + 12..15, its temporaries) can meet the front's TEXCOORD in row
            // 7 (hw_raw): the row-12 copy of a write outside CLIPL is never read, so the front's write goes first (CLIPL's own
            // S12 writes come in a stop or a matrix read, with the front held)
`ifdef GXENG_SP_S12_MUT
            wire rf_s12  = MSX && ln_we && ln_wa[10:2] == FF_A_S12[10:2] && ln_wa[1:0] == 2'(vc);                  // (mutant)
`else
            wire rf_s12  = MSX && !M3X && ln_we && ln_wa[10:2] == FF_A_S12[10:2] && ln_wa[1:0] == 2'(vc) && !(SP && hw_raw);   // (M32: no row 12)
`endif
            // VMM: lane r, rows 16-18: the parameter matrix's row r (its column 3 is not kept: an affine matrix's; M32: row 19)
`ifdef GXENG_M32_C3_MUT
            wire rf_sm   = sm_we && sm_r == 2'(vc) && sm_c != 2'd3;                  // (mutant: column 3 not kept)
`else
            wire rf_sm   = sm_we && sm_r == 2'(vc) && (M3X || sm_c != 2'd3);
`endif
            // NALU: lane r, rows 24-27: the words 060 to 06F, four a row
            wire rf_tmp  = NX && ln_we && ln_wa[10:4] == FU_A_T[10:4] && ln_wa[1:0] == 2'(vc);
            wire [VAW-1:0] wa_l = rf_tmp ? VAW'({3'b110, ln_wa[3:2]}) : rf_sm ? VAW'({3'b100, sm_c}) : rf_s12 ? VAW'(12) : rf_pos ? VAW'({2'b10, ln_wa[1:0]}) : rf_t12 ? VAW'(TC_T12) :
                                  (rf_raw || hw_raw) ? VAW'(7) : VAW'({rf_tex, ln_wa[3:2]});
            wire [31:0] wd_l = hw_raw ? {{4{hraw[15]}}, hraw, 12'd0} : rf_raw ? {rf_wd[19:0], 12'd0} : rf_wd;
            gpu3d_lram #(.W(32), .AW(VAW), .FE(1'b1)) u_vm (.clk, .we(rf_clip || rf_tex || rf_raw || hw_raw || rf_t12 || rf_pos || rf_s12 || rf_sm || rf_tmp), .waddr(wa_l),
                                                          .wdata(wd_l), .raddr(vr_l), .rdata(vm_q[vc]));
            // a1x: lanes 1-3's two sums in two DSP blocks each (gpu3d_lmac: altera_mult_add with its accumulator),
            // operands taken as vma and mb are, stepped in M: VLD/VLDT load the products, VADD adds them
            if (M3X) begin : g_m32
                // (M32: bits 0..43 of the lane are val + (vah << 16), vah the cross products' sum at its place; lane 0 as the others)
                wire         len = f_lm ? f_enm[vc] : v_men;
                wire  [31:0] vq  = vm_q[vc];
                logic [16:0] lx;
                gpu3d_lane32 u_l (.clk, .v(vq), .w(lw), .en(len), .ld(lld), .m(val[vc]), .x(lx));
                assign vah[vc] = {16'd0, lx, 11'd0};
`ifndef SYNTHESIS
                // synthesis translate_off
                // the lane as one 64-bit product sum, beside the two blocks: equal at every clock after the first load
                logic [31:0] mv_r, mw_r;
                logic [43:0] mx_s;
                logic        mx_k = 1'b0;
                wire  [63:0] mx_p = {{32{mv_r[31]}}, mv_r} * {{32{mw_r[31]}}, mw_r};
                always_ff @(posedge clk) begin
                    mv_r <= vq; mw_r <= lw;
                    if (len) begin mx_s <= (lld ? 44'd0 : mx_s) + mx_p[43:0]; mx_k <= mx_k || lld; end
                    if (mx_k && !rst && mx_s != 44'({vah[vc], 16'd0}) + val[vc])
                        $error("gpu3d_gxeng M32: lane %0d sum %011x, blocks %011x (upc %03x)", vc, mx_s, 44'({vah[vc], 16'd0}) + val[vc], upc);
                end
                // synthesis translate_on
`endif
            end else if (vc != 0 || SP) begin : g_mac
                // (A 20 bits wide, past the 18x19 modes, so each sum gets a 27x27 block with its accumulator: #2306 with 16/17
                // bits packed two products a block and built the accumulators in logic)
                // (SPLIT: lane 0' steps only with the front; lanes 1-3 with the front or the microcode)
                wire len = (SP && f_lm) ? f_enm[vc] : (vc != 0 && v_men);
                gpu3d_lmac #(.WA(20), .WB(16), .WR(44)) u_mh (.clk, .a(20'($signed(vm_q[vc][31:16]))), .b(lb), .en(len), .ld(lld), .q(vah[vc]));
`ifdef GXENG_A1X_MUT
                gpu3d_lmac #(.WA(20), .WB(16), .WR(44)) u_ml (.clk, .a({{4{vm_q[vc][15]}}, vm_q[vc][15:0]}), .b(lb), .en(len), .ld(lld), .q(val[vc]));   // (mutant: low half sign-extended)
`else
                gpu3d_lmac #(.WA(20), .WB(16), .WR(44)) u_ml (.clk, .a({4'd0, vm_q[vc][15:0]}), .b(lb), .en(len), .ld(lld), .q(val[vc]));
`endif
            end else begin : g_nomac
                assign vah[vc] = '0; assign val[vc] = '0;
            end
`ifndef SYNTHESIS
            // synthesis translate_off
            always_ff @(posedge clk)
                if (!rst && hw_raw && (rf_clip || rf_tex || rf_raw || rf_t12 || rf_pos || rf_s12 || rf_sm || rf_tmp)) $error("gpu3d_gxeng FF: lane %0d write conflict", vc);
            // synthesis translate_on
`endif
        end
        always_ff @(posedge clk) begin
            if (v_op && !MSX) vcnt <= v_row + 3'd1;
            for (int c = 1; c < 4; c++) begin      // lane 0: the scalar MAC (ma, pr, acc)
                vma[c] <= vm_q[c];
            end
        end
        // vx_l: lanes 1-3's VXR word, registered a clock early: the lane ub_n's xsh names (ub_n: the word ub takes at
        // the next clock), as the lanes leave this clock, so the lane select and the word's form are off the O path
        // (vacc -> xo -> R); lane 0, the scalar MAC's acc, stays combinational
        // (a1: the lane's sums as they leave this clock are vah/val's registers now; the lane is selected first,
        // then its two halves combined, one 28-bit adder for the three lanes; xsh 0: lane 0, the scalar acc, not here)
        wire [2:0] xsh_n = fb(ub_n, B_XSH_LO, B_XSH_W);
        // SPLIT: the front's reads take the select (lane 0' included), the microcode's xsh otherwise
        wire       vsel_f = SP && (f_rd || tx_k == 3'd7);
`ifdef GXENG_SP_VSEL_MUT
        wire [1:0] vsel = xsh_n[1:0];                                          // (mutant: the front's reads not selected)
`else
        wire [1:0] vsel = vsel_f ? (f_rd ? f_rl : 2'd0) : xsh_n[1:0];
`endif
        // CLB (the up3mu image's CLIPL): the clip matrix in a column every 4 clocks, its lane sums standing one clock. As a column's
        // first step (a VLD of QB, CLIPL's alone) goes over them, lanes 1-3 move into a chain, read lane by lane in the
        // next three clocks. cln: the steps of that column in the lanes' sums (4: all, the lanes themselves are read)
        logic       clq_m = 1'b0;
        logic [2:0] cln = 3'd0;
        logic [27:0] sc_h [3];
        logic [43:0] sc_l [3];
        wire        sc_u = CUX && cln != 3'd0 && !cln[2];
        always_ff @(posedge clk) if (CUX) begin
            clq_m <= b_acc == 3'(ACC_VLD) && b_mb == 2'(MB_QB);
            // (M32: every load moves lanes 1-3 into the chain, and cln counts the clocks after it, 1..3: a product's column is read in the
            // three clocks after the next column's load took its place, whatever steps that has)
            if (rst || (SP && f_lm) || (v_mvl && !clq_m && !M3X)) cln <= 3'd0;
            else if (v_mvl) cln <= 3'd1;
            else if ((M3X || v_men) && cln != 3'd0 && !cln[2]) cln <= cln + 3'd1;
            for (int c = 0; c < 3; c++) begin
`ifdef GXENG_CLB_MUT
                sc_h[c] <= v_mvl ? vah[c + 1][27:0] : sc_h[c];                              // (mutant: the chain does not move)
                sc_l[c] <= v_mvl ? val[c + 1] : sc_l[c];
`else
                sc_h[c] <= v_mvl ? vah[c + 1][27:0] : c < 2 ? sc_h[(c + 1) % 3] : '0;
                sc_l[c] <= v_mvl ? val[c + 1]       : c < 2 ? sc_l[(c + 1) % 3] : '0;
`endif
            end
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        wire vx_rn = NX ? nw_p[N_XL_LO +: N_XL_W] == 2'd2 || nw_p[N_UH_LO +: N_UH_W] == 2'd2 : ub_n[B_XS_LO +: B_XS_W] == B_XS_W'(XS_VXR);   // the next word reads a lane
        always_ff @(posedge clk) if (!rst && sc_u && !vsel_f && vx_rn && vsel != 2'd0 && vsel != cln[1:0])
            $error("gpu3d_gxeng CLB: lane %0d read from the chain at step %0d (upc %03x)", vsel, cln, upc);
        // synthesis translate_on
`endif
        logic [27:0] vs_h;
        logic [43:0] vs_l;
        always_comb begin
            vs_h = '0; vs_l = '0;
            for (int c = SP ? 0 : 1; c < 4; c++) if (vsel == 2'(c)) begin vs_h = vah[c]; vs_l = val[c]; end
`ifdef GXENG_M32_LN0_MUT
            if (sc_u) begin                                                         // (mutant: lane 0 taken from the chain as well)
`else
            if (sc_u && !(M3X && vsel == 2'd0)) begin    // (M32: lane 0 is always read directly)
`endif
                vs_h = sc_h[0]; vs_l = sc_l[0];
            end
        end
        wire  [43:0] vs_o = {vs_h + vs_l[43:16], vs_l[15:0]};
        // DSA: lane r's sum over k = 0..3 of its row k by factor k, from a chain of DSP blocks (gpu3d_lchain). Block k takes factor k in the
        // clock of step k and holds it; its RAM gives it the words of results 0, 1, 2, 3 in that clock and the next three, and the sums pass
        // from block to block a clock apart: result r leaves the last block 5 + r clocks after the first step, when the lanes' sums were read
        // one after the other. The RAMs' words, {row group, result}:
        //   0 the clip matrix's, 1 the texture matrix's, 2 the position matrix's, 3 a 4x4's or 4x3's parameters: factor k's in RAM k
        //   4 a 3x3's parameters: factor k's in RAM k + 1, a chain of three from block 1 on (RAM 0 holds 0 there)
        // and in RAM 3 alone
        //   4 words 0 to 3 of any other command's parameters, 6 the words 060, 064, 068: steps of one lane, for the last block by itself
        //   5 the raw texture coordinates, in group 1's place for the modes 2 and 3; 7 the words 06C to 06F, in group 3's: a 4x3's fourth column
        // Blocks 0 to 2 add in every clock. Behind a chain's last result their RAMs are read at group 7, where they hold 0, so the chain
        // is empty when the last block steps by itself (seven clocks after a chain's first step: checked)
        logic [43:0] vs_d;
        if (DSX) begin : g_ds
            wire        tx_s = FF && FF_TC1 && (ff_tx1 || fp_txn || t3_d);
            (* preserve, dont_merge *) logic c0_r = 1'b0, tx1_r = 1'b0;                // C0R: f_hs || tx1, and tx1
`ifdef GXENG_C0R_MUT
            wire        c0_n = f_hs1;                                                  // (mutant: the texture sequence starts no chain)
`else
            wire        c0_n = f_hs1 || tx_s;
`endif
            if (C0R) always_ff @(posedge clk) begin c0_r <= !rst && c0_n; tx1_r <= !rst && tx_s; end
            wire        tx1  = C0R ? tx1_r : tx_k == 3'd1;
            wire        c0_f = C0R ? c0_r : f_hs || tx1;
`ifndef SYNTHESIS
            always_ff @(posedge clk) if (!rst && C0R && {c0_f, tx1} != {f_hs || tx_k == 3'd1, tx_k == 3'd1})
                $error("gpu3d_gxeng C0R: a chain's start %b, hc %0d, tx_k %0d", {c0_f, tx1}, f_hs, tx_k);
`endif
            wire        o_c  = b_acc == 3'(ACC_LD), o_v = b_acc == 3'(ACC_VLD), o_p = b_acc == 3'(ACC_VLDT);
            wire        o_t  = b_acc == 3'(ACC_ADD), o_n = b_acc == 3'(ACC_ADDM), o_a = b_acc == 3'(ACC_VADD);
            wire        c0   = c0_f || o_c || o_v || o_p && s_ch && !s_33;      // a chain's first step, at block 0
            wire        c1   = o_p && s_33;                                            // ... at block 1 (its others need no word: the chain runs on)
            wire        s0   = o_p && !s_ch || o_t;                                    // the last block by itself: a group's first word
            logic       sg;                                                            // the last start was one of those
            wire        s1   = s0 || o_n || o_a && sg;                                 // ... and the words behind it
            wire  [1:0] cg   = {o_v && b_mb == 2'(MB_QB) || o_p, tx1 || o_p};          // the chain's group
`ifdef GXENG_DSA_MUT
            wire        cx   = tx1 && (tx_n || tx_v);                                  // (mutant: a 4x3's fourth column from its parameters)
`else
            wire        cx   = tx1 ? tx_n || tx_v : o_p && s_m12;                      // ... RAM 3's is the one 4 further
`endif
            logic [5:0] a0_q, a1_q, a2_q;                                              // {cx, group, result}; a2_q: {one of a chain's, RAM 3's group, result}
            logic [2:0] sa;                                                            // the last block's next word by itself: {group 6, number}
            wire        ae   = &a0_q[1:0];
            wire  [5:0] a0   = c0 ? {cx, 1'b0, cg, 2'd0} : c1 ? {4'b0100, 2'd1} : {a0_q[5], a0_q[4:2] | {3{ae}}, a0_q[1:0] + 2'd1};
            wire  [5:0] a1   = c1 ? {4'b0100, 2'd0} : a0_q;
            wire  [2:0] sn   = s0 ? {o_t, 2'd0} : sa;
            wire  [4:0] ra [4];
            assign ra[0] = a0[4:0], ra[1] = a1[4:0], ra[2] = a1_q[4:0], ra[3] = s1 ? {1'b1, sn[2], 1'b0, sn[1:0]} : a2_q[4:0];
            assign ds_k = a0[1:0];
            logic       c0_q, e1_q, e2_q, en, ac;                                      // the factors' enables down the chain; the last block's sum in M
            wire        e1   = c1 || c0_q;
            always_ff @(posedge clk) begin
                a0_q <= a0; a1_q <= a1;
                a2_q <= {!(a1_q[4] && a1_q[2]), a1_q[4] || a1_q[5], a1_q[3:0]};
                c0_q <= c0; e1_q <= e1; e2_q <= e1_q;
                if (s1) sa <= {sn[2], sn[1:0] + 2'd1};
                if (s0 || c0 || c1) sg <= s0;
                en <= s1 || a2_q[5]; ac <= o_a && sg;
            end
            // ---- the copies, one word a clock: TEXCOORD's s in M, its t (then in its latch) in the first clock behind with no other word
            wire        hs   = ffw_m && fft_m;
            logic       tp;
            wire  [3:0] wn   = ln_wa[3:0];
            wire        w_ct = ln_we && (ln_wa[10:4] == FF_A_CLIP[10:4] || ln_wa[10:4] == FF_A_TEX[10:4]);
            wire        w_p  = ln_we && ln_wa[10:4] == FF_A_POS[10:4];
            wire        w_t  = ln_we && ln_wa[10:4] == FU_A_T[10:4] && (wn[1:0] == 2'd0 || wn[3:2] == 2'd3);
            wire        w_r  = ln_we && ln_wa[10:1] == FF_A_RAWTC[10:1];               // (the reset's zeros)
            wire        w_m  = sm_we && (!s_ch ? sm_wa[3:2] == 2'd0 : !s_33 || sm_r != 2'd3);
            wire        wl   = w_ct || w_p || w_t || w_r || w_m;
            wire        tg   = tp && !hs && !wl;
            wire [15:0] wh   = hs ? ffd_m[15:0] : x_t1[15:0];
            wire [31:0] wd   = hs || tg ? {{4{wh[15]}}, wh, 12'd0} : rf_wd;
            logic [1:0] wk;                                                            // the RAM
            logic [4:0] wa;
            always_comb begin
                wk = 2'd3; wa = {3'd5, 1'b0, !hs && (!w_r || wn[0])};
                if (w_ct) begin wk = wn[3:2]; wa = {2'b00, ln_wa[4], wn[1:0]}; end     // (word 4 k + r)
                if (w_p)  begin wk = wn[1:0]; wa = {3'd2, wn[3:2]}; end                // (word 4 r + k)
                if (w_t)  wa = wn[3:2] == 2'd3 ? {3'd7, wn[1:0]} : {3'd6, wn[3:2]};
                if (w_m) begin
                    wk = !s_ch ? 2'd3 : sm_c + 2'(s_33);
                    wa = !s_ch ? {3'd4, sm_wa[1:0]} : {s_33 ? 3'd4 : 3'd3, sm_r};
                end
            end
            always_ff @(posedge clk) tp <= !rst && (hs || tp && !tg);
            wire [3:0][31:0] dv;
            genvar k;
            for (k = 0; k < 4; k++) begin : g_m
                gpu3d_lram #(.W(32), .AW(5), .FE(1'b1), .Z(1'b1)) u_dm (.clk, .we((hs || tg || wl) && wk == 2'(k)), .waddr(wa), .wdata(wd), .raddr(ra[k]), .rdata(dv[k]));
            end
            logic [43:0] dm;
            logic [16:0] dx;
            gpu3d_lchain u_c (.clk, .v(dv), .w(lw), .ew({s1 || e2_q, e1_q, e1, c0}), .en, .ac, .m(dm), .x(dx));
            assign vs_d = {dm[43:27] + dx, dm[26:0]};
`ifndef SYNTHESIS
            // synthesis translate_off
            // the four lanes (above) run beside the chain here: every sum that is read must be theirs
            logic [31:0] vx_o;
            logic  [5:0] cb = '0;                                                      // the clocks behind a chain's first step
            always_ff @(posedge clk) begin
                vx_o <= xsh_n[2] ? {{16{vs_o[39]}}, vs_o[39:24]} : vs_o[43:12];
                cb   <= {cb[4:0], c0 || c1};
                if (!rst) begin
                    if ((n_xl == 2'd2 || n_uh == 2'd2) && vx_l != vx_o) $error("gpu3d_gxeng DSA: the microcode's sum %08x, lane %0d %08x (upc %03x)", vx_l, b_xsh[1:0], vx_o, upc);
                    if (f_rd && vs_d != vs_o) $error("gpu3d_gxeng DSA: the front's sum %011x, lane %0d %011x", vs_d, f_rl, vs_o);
                    if (tx_k == 3'd7 && {tx_t0f, x_t0[15:0]} != {tx_t1o, TVX && tx_v ? vs_o[39:24] : TGX && tx_n ? vs_o[36:21] : vs_o[27:12]})
                        $error("gpu3d_gxeng DSA: texture coordinates %04x %04x, the lanes' %04x %04x", x_t0[15:0], tx_t0f, vs_o[27:12], tx_t1o);
                    if (s1 && |cb) $error("gpu3d_gxeng DSA: a step of one lane beside a chain (upc %03x)", upc);
                    if (c0 && |cb[2:0] || c1 && |cb[1:0]) $error("gpu3d_gxeng DSA: a chain over another (upc %03x)", upc);
                    if (hs && wl) $error("gpu3d_gxeng DSA: two words for the lanes' copies at once (%03x)", ln_wa);
                    if (tp && a2_q == {1'b1, 3'd5, 2'd1}) $error("gpu3d_gxeng DSA: the raw T read before its copy is written");
                    if (w_r && rf_wd != 32'd0) $error("gpu3d_gxeng DSA: the microcode writes a raw texture coordinate (%08x)", rf_wd);
                end
            end
            // synthesis translate_on
`endif
        end else begin : g_nds
            assign vs_d = '0; assign ds_k = '0;
        end
        wire  [43:0] vs = DSX ? vs_d : vs_o;
        assign f_rsum = vs;
        assign tx_t0f = TVX && tx_v ? vs[39:24] : TGX && tx_n ? vs[36:21] : vs[27:12];
`ifndef SYNTHESIS
        // synthesis translate_off
        // the microcode never takes vx_l (formed from vs a clock before) after a clock the front's reads held the select
        logic vsel_fd = 1'b0, vsel_fdd = 1'b0;
        always_ff @(posedge clk) begin
            vsel_fd <= vsel_f; vsel_fdd <= vsel_fd;
            if (!rst && (vsel_fd || vsel_fdd) && (od.xs[XS_VXR] && b_xsh[1:0] != 2'd0 || od.xv[0] || NX && (n_xl == 2'd2 || n_uh == 2'd2)))
                $error("gpu3d_gxeng SPLIT: the microcode reads a lane after the front's read (upc %03x)", upc);
        end
        // synthesis translate_on
`endif
        logic [31:0] vx_l;
        always_ff @(posedge clk) vx_l <= xsh_n[2] ? {{16{vs[39]}}, vs[39:24]} : vs[43:12];
        assign vx_q = M3X || b_xsh[1:0] != 2'd0 ? vx_l : b_xsh[2] ? {{16{acc[39]}}, acc[39:24]} : acc[43:12];
        assign x_vl = vx_l;
`ifndef SYNTHESIS
        // synthesis translate_off
        // a1: the lanes as they were (vpr in M, vacc in A, 44 bits), beside the DSP form: vacc after a clock equals
        // the halves combined after the clock before, at every clock after the first reset
        logic signed [43:0] vpr [4], vacc [4];
        logic va_seen = 1'b0;
        always_ff @(posedge clk) begin
            for (int c = 1; c < 4; c++) begin
                vpr[c] <= 44'(vma[c] * $signed(mb[15:0]));
                if (acc_vl || acc_a == 3'(ACC_VADD)) vacc[c] <= (acc_vl ? 44'd0 : vacc[c]) + vpr[c];
            end
            if (rst) va_seen <= 1'b1;
        end
        logic [43:0] va_q [4];
        always_ff @(posedge clk) for (int c = 1; c < 4; c++) va_q[c] <= 44'({vah[c], 16'd0} + 44'(val[c]));
        always_ff @(posedge clk)
            if (va_seen && !rst && !SP) for (int c = 1; c < 4; c++)
                if (vacc[c] != va_q[c]) $error("gpu3d_gxeng a1: lane %0d DSP sums %011x, vacc %011x (upc %03x)", c, va_q[c], vacc[c], upc);
        // the select it replaces (vacc's lane at ub's xsh, this clock): equal at every clock after the first reset
        wire [43:0] o_vsel = b_xsh[1:0] == 2'd0 ? acc[43:0] : vacc[b_xsh[1:0]];
        wire [31:0] o_vxq  = b_xsh[2] ? {{16{o_vsel[39]}}, o_vsel[39:24]} : o_vsel[43:12];
        logic vx_seen = 1'b0;
        always_ff @(posedge clk) begin
            if (rst) vx_seen <= 1'b1;
            if (vx_seen && !rst && !SP && vx_q != o_vxq) $error("gpu3d_gxeng VXL: upc %03x xsh %0d vx_q %08x/%08x", upc, b_xsh, vx_q, o_vxq);
        end
        // synthesis translate_on
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk)
            if (!rst && !M3X && (acc_m == 3'(ACC_VLD) || acc_m == 3'(ACC_VADD) || acc_m == 3'(ACC_VLDT)) && mb != {{16{mb[15]}}, mb[15:0]})
                $error("gpu3d_gxeng FF: vector MAC operand %08x beyond 16 bits", mb);

        // synthesis translate_on
`endif
    end else begin : g_novx
        assign x_vl = '0; assign tx_t0f = '0; assign f_rsum = '0;
        assign ds_k = '0;
        assign vx_q = '0; assign v_row = '0; assign v_opo = 1'b0; assign vm0_q = '0; assign tx_t1 = '0;
        assign pfit = '1; assign phfit = '1; assign pcfit = '1; assign ms_sp = '0;
        assign mpfit = '0; assign mvfit = '0; assign s_aff = 1'b0; assign s_m12 = 1'b0; assign s_seq = 1'b0;
    end endgenerate

    // ------------------------------------------------------------------
    // USORT: the sort tables (ucode.py, "the polygon sort"; isa.py SM), at M
    // with R. Bucket lists BL {tag, head} and counts CT {tag, count} by
    // bucket; next pointers NX and {t, ybot} YB by polygon. Reads and writes
    // take no address muxes: a read at R, a write at the address of the
    // table's last read (or the polygon count np).
    // ------------------------------------------------------------------
    generate if (USORT) begin : g_sort
        wire       smo  = !rst && out_m == O_KEY;
        wire       s_rb = smo && sm_m == 3'(SM_RB);
        wire       s_rp = smo && sm_m == 3'(SM_RP);
        wire       s_cm = smo && sm_m == 3'(SM_COMMIT);
        wire       s_so = smo && sm_m == 3'(SM_SOW);
        wire       s_wc = smo && (sm_m == 3'(SM_WCT) || sm_m == 3'(SM_SOW));
        wire       s_wb = smo && (sm_m == 3'(SM_WBL) || sm_m == 3'(SM_COMMIT));
        wire       s_sd = smo && sm_m == 3'(SM_SOD);
        logic        stag;
        logic [8:0]  ab, ac;
        logic [10:0] ap;
        logic [11:0] bl_q;
        logic [12:0] ct_q;
        logic [10:0] nx_q;
        logic [8:0]  yb_q;
        wire         bl_ok = bl_q[11] == stag;
        wire  [10:0] head  = bl_ok ? bl_q[10:0] : 11'h7FF;
        gpu3d_ram_re #(.W(12), .AW(9))  u_bl (.clk, .we(s_wb), .waddr(ab), .wdata({stag, np_r[10:0]}),
                                              .re(s_rb), .raddr({R[16], R[7:0]}), .rdata(bl_q));
        gpu3d_ram_re #(.W(13), .AW(9))  u_ct (.clk, .we(s_wc), .waddr(ac), .wdata({stag, R[11:0]}),
                                              .re(s_rb), .raddr({R[16], R[15:8]}), .rdata(ct_q));
        // NX and YB are one memory: COMMIT writes both at np, RP reads both at R (2048 x 20: 4 M10K; apart 3 + 2)
`ifdef GXENG_NYF_MUT
        gpu3d_ram_re #(.W(20), .AW(11)) u_ny (.clk, .we(s_cm), .waddr(np_r[10:0]), .wdata({head, ac}),                 // (mutant: the fields swapped)
`else
        gpu3d_ram_re #(.W(20), .AW(11)) u_ny (.clk, .we(s_cm), .waddr(np_r[10:0]), .wdata({ac, head}),
`endif
                                              .re(s_rp), .raddr(R[10:0]), .rdata({yb_q, nx_q}));
`ifndef ALTERA_RESERVED_QIS
        // synthesis translate_off
        // the two memories it replaces, at every clock
        logic [10:0] nx_s;
        logic [8:0]  yb_s;
        gpu3d_ram_re #(.W(11), .AW(11)) c_nx (.clk, .we(s_cm), .waddr(np_r[10:0]), .wdata(head), .re(s_rp), .raddr(R[10:0]), .rdata(nx_s));
        gpu3d_ram_re #(.W(9), .AW(11))  c_yb (.clk, .we(s_cm), .waddr(np_r[10:0]), .wdata(ac),   .re(s_rp), .raddr(R[10:0]), .rdata(yb_s));
        always_ff @(posedge clk) if (!rst && {yb_q, nx_q} != {yb_s, nx_s}) $error("gpu3d_gxeng g_sort: NX, YB %05x, apart %05x (upc %03x)", {yb_q, nx_q}, {yb_s, nx_s}, upc);
        // +tstmon: what the sorts of the run held (opaque and translucent polygons, sorted and by hand)
        int nyc [4] = '{4{0}};
        always_ff @(posedge clk) if (!rst && s_so) nyc[{sort_manual, yb_q[8]}] <= nyc[{sort_manual, yb_q[8]}] + 1;
        final if ($test$plusargs("tstmon")) $display("g_sort: polygons placed: sorted %0d opaque, %0d translucent; manual %0d, %0d", nyc[0], nyc[1], nyc[2], nyc[3]);
        // synthesis translate_on
`endif
        // SBL, SNX and SYB carry only what the microcode reads of them (ucode.py SWALK, SMAN; gx-room 2026-12-19): the
        // sign as N (s_sign, the flags' own path) and the bits the next sort step addresses with (SBL, SNX: R[10:0] at
        // RP; SYB: R[16] and R[15:8] at RB). Every word that reads one is a PASSX whose R the next words overwrite
        // before any other use, so R's bit 31 and the end marker's bits 30:11 are 0, not ones: xo and the result
        // select lose those terms
        assign s_bl = {!bl_ok, 20'd0, head};
        assign s_ct = ct_q[12] == stag ? {20'd0, ct_q[11:0]} : 32'd0;
        // NX is read two instructions or more before the microcode uses SNX (SWB, SWE), and the table holds
        // its output until the next read: a register of it, end test included, gives the same value at
        // the same clock and takes the RAM's clock-to-out off the operand path (#461-#463: RAM -> fzb)
        logic [11:0] s_nx_r;
`ifdef GXENG_SRT_MUT
        always_ff @(posedge clk) s_nx_r <= {1'b0, nx_q};                         // (mutant: the list's end lost)
`else
        always_ff @(posedge clk) s_nx_r <= {&nx_q, nx_q};
`endif
        assign s_nx = {s_nx_r[11], 20'd0, s_nx_r[10:0]};
        assign s_yb = {yb_q[8], 14'd0, yb_q[8], yb_q[7:0], 8'd0};   // (bit 31 of the three: N, through s_sign; R takes 30:0)
        always_ff @(posedge clk) begin
            so_we <= s_so; so_done <= s_sd && R[0];
            if (s_so) begin so_pos <= R[10:0]; so_idx <= ap; end
            if (s_rb) begin ab <= {R[16], R[7:0]}; ac <= {R[16], R[15:8]}; end
            if (s_rp) ap <= R[10:0];
            if (rst) stag <= 1'b0;
            else if (s_sd) stag <= !stag;
        end
    end else begin : g_nosort
        assign {s_bl, s_ct, s_nx, s_yb} = '0;
        assign {so_we, so_pos, so_idx, so_done} = '0;
    end endgenerate

`ifndef SYNTHESIS
    always_ff @(posedge clk)
        if (!rst && USORT && od.xs[XS_SCT] && b_aop != 5'(AOP_ADD) && b_aop != 5'(AOP_SUB))
            $error("gpu3d_gxeng: SCT needs ADD or SUB (upc %03x)", upc);
    // the registered decodes are ub's (od, above)
    always_ff @(posedge clk)
        if (!rst && !NX && od != odec(ub)) $error("gpu3d_gxeng: operand decode od != odec(ub) (upc %03x)", upc);
    // xo's folded xsh selects (od.xa/xt/xv) against the selects they replace (od.xs with ub's xsh): equal X
    // at every clock after the first reset
    wire [31:0] o_xo_xsh = ({32{od.xs[XS_ACCX]}} & accx) | (FF ? ({32{od.xs[XS_ATR]}} & at_q) | ({32{od.xs[XS_VXR]}} & vx_q) : 32'd0);
    wire [31:0] n_xo_xsh = ({32{od.xa[0]}} & acc[31:0]) | ({32{od.xa[1]}} & acc[40:9]) | ({32{od.xa[2]}} & acc[43:12]) | ({32{od.xa[3]}} & acc[63:32]) |
                           ({32{od.xa[4]}} & acc[62:31]) |
                           (FF ? ({32{od.xt[0]}} & x_c0) | ({32{od.xt[1]}} & x_c1) | ({32{od.xt[2]}} & x_c2) | ({32{od.xt[3]}} & x_t0) |
                                 ({32{od.xt[4]}} & x_t1) | ({32{od.xt[5]}} & pu_q) | ({32{od.xv[0]}} & x_vl) |
                                 ({32{od.xv[1]}} & {{16{acc[39]}}, acc[39:24]}) | ({32{od.xv[2]}} & acc[43:12]) : 32'd0);
    logic xo_seen = 1'b0;
    always_ff @(posedge clk) begin
        if (rst) xo_seen <= 1'b1;
        else if (xo_seen && o_xo_xsh !== n_xo_xsh) $error("gpu3d_gxeng XSH: upc %03x xs %0d xsh %0d xo %08x/%08x", upc, b_xs, b_xsh, n_xo_xsh, o_xo_xsh);
    end
    // N's sign select beside the result's muxes is the result's sign bit (fn_n == res[31] at every
    // flag-setting clock; the mutant GXENG_FN_MUT is caught here)
    always_ff @(posedge clk)
        if (!rst && !NX && b_fl && !fl_sort && fn_n !== res[31])
            $error("gpu3d_gxeng: fn_n %b != res[31] %b (upc %03x)", fn_n, res[31], upc);
    // the shifter takes kreg as K4 leaves it (0, 4, .., 32): bit 5 alone means 32
    always_ff @(posedge clk)
        if (!rst && od.ro[RO_SH] && od.fsh && kreg[5] && kreg[4:0] != 5'd0) $error("gpu3d_gxeng: FSH with kreg %0d", kreg);
    // fl_sort keeps Z, C and LT: no test may read them before other flags are set; and the N shortcut
    // holds for PASSX only
    logic fl_stale;
    always_ff @(posedge clk) begin
        if (rst) fl_stale <= 1'b0;
        else if (b_fl) fl_stale <= fl_sort;
        if (!rst && b_fl && fl_sort && b_aop != 5'(AOP_PASSX)) $error("gpu3d_gxeng: flags from a sort-table operand need PASSX");
        if (!rst && !NX && fl_stale && (a_nx == NX_JC || a_nx == NX_JNC) && (a_cond == C_Z || a_cond == C_C || a_cond == C_LT))
            $error("gpu3d_gxeng: Z/C/LT tested after a sort-table operand set the flags (upc %03x)", upc);
    end
`endif

    // ------------------------------------------------------------------
    // M: outputs
    // ------------------------------------------------------------------
    logic [31:0] o0, o1, o2, o3;
    generate if (LFX) begin : g_por                         // (the store takes the unit's own words: po_wd, nds_g3d_store VTX_FIN)
`ifdef ALTERA_RESERVED_QIS
        assign po_data = {o3, o2, o1, o0};                  // (nothing reads it: nds_g3d_store VTX_FIN needs WORDS)
`else
        // (simulation: a record as the old unit wrote it; a vertex record's last word is written in the clock of its po_valid)
        gpu3d_gxfin_rec u_rec (.vtx(po_type), .k({fu_ow && fu_owk == 2'd3 ? fu_owd : o3, fu_ow && fu_owk == 2'd2 ? fu_owd : o2,
                                                  fu_ow && fu_owk == 2'd1 ? fu_owd : o1, o0}), .o(po_data));
`endif
    end else begin : g_po
        assign po_data = {o3, o2, o1, o0};
    end endgenerate
    // VFU: the finish unit's words and pushes (while the microcode waits: none of its own)
    // (VFU: the up3 image has no O0..O3 / PUSHH / PUSHV; the unit writes every record word)
    assign po_wv    = !rst && (VFU ? fu_ow : out_m >= 4'(O_O0) && out_m <= 4'(O_O3));
    assign po_wk    = VFU ? fu_owk : 2'(out_m - 4'(O_O0));
    assign po_wd    = VFU ? fu_owd : R;
    assign mrd_data = R;
    assign mrd_cap  = out_m == O_MRES;
    // FU_BG: a record's index as at its phase 1's header (np_r moves at COMMIT, which runs beside the beats)
    logic [10:0] pidx;
    always_ff @(posedge clk) if (VFU && FU_BG && fu_hcap) pidx <= np_r[10:0];
`ifdef GXENG_FUBG_PIDX_MUT
    assign po_index = np_r[10:0];                                                   // (mutant: the live index)
`else
    assign po_index = (VFU && FU_BG) ? pidx : np_r[10:0];
`endif
    assign ks_idx   = np_r[10:0];
    assign sort_n   = np_r;
    always_ff @(posedge clk) begin
        ks_we <= 1'b0; oc_valid <= 1'b0; ovf_set <= 1'b0; swap_ack <= 1'b0; sort_go <= 1'b0;
        test_done <= 1'b0; mrd_ack <= 1'b0;
        if (rst) begin
            po_valid <= 1'b0; np_r <= 12'd0; nv_r <= 13'd0; cnp <= 12'd0; cnv <= 13'd0; cm_ovr <= 1'b0; box_r <= 1'b0; sort_manual <= 1'b0;
        end else begin
            if (po_valid && po_ready) po_valid <= 1'b0;
            case (out_m)
                O_O0:    if (!VFU) o0 <= R;
                O_O1:    if (!VFU) o1 <= R;
                O_O2:    if (!VFU) o2 <= R;
                O_O3:    if (!VFU) o3 <= R;
                O_PUSHH: if (!VFU) begin po_valid <= 1'b1; po_type <= 1'b0; end
                O_PUSHV: if (!VFU) begin po_valid <= 1'b1; po_type <= 1'b1; end
                O_KEY:   if (!USORT) begin ks_we <= 1'b1; ks_key <= R[16:0]; end
`ifdef GXENG_NPNV_MUT
                O_NPNV:  if (!(CMX && sm_m == 3'd1)) begin np_r <= 12'd1; nv_r <= 13'd0; end         // (mutant: NumPolygons 1 after the swap)
`else
                // (PU_CM: xsh 1 is the commit, at O.) CMX: the image's only xsh-0 NPNV is SWAP's li 0 (tools/gxasm
                // ucode.py, USORT), so the load is a clear, not R (aa-grind 2026-12-19; a sim check below)
                O_NPNV:  if (!(CMX && sm_m == 3'd1)) begin np_r <= CMX ? 12'd0 : R[11:0]; nv_r <= CMX ? 13'd0 : R[28:16]; end
`endif
                O_OC:    begin oc_valid <= 1'b1; oc_rej <= NX ? R[4] : R[0]; oc_quad <= NX ? R[3:0] == 4'd4 : R[1]; end    // (NALU: LN, or 10h)
                O_SWAP:  begin swap_ack <= 1'b1; sort_go <= 1'b1; sort_manual <= R[0]; end
                O_BOX:   box_r <= R[0];
                O_TDONE: test_done <= 1'b1;
                O_MRES:  mrd_ack <= 1'b1;
                O_OVF:   ovf_set <= 1'b1;
                default: ;
            endcase
            if (VFU && fu_ow) case (fu_owk)
                2'd0: o0 <= fu_owd;
                2'd1: o1 <= fu_owd;
                2'd2: o2 <= fu_owd;
                default: o3 <= fu_owd;
            endcase
            if (VFU && fu_push) begin po_valid <= 1'b1; po_type <= fu_pt; end
            // PU_CM: the commit (its instruction in stage O): NumPolygons and NumVertices step
            if (CMX && cm_o && !(DSCX && cm_ovr)) begin np_r <= np_r + 12'd1; nv_r <= nv_r + 13'(cm_inc); end
            if (DSCX) begin
                if (cm_o) begin cnp <= cnp + 12'd1; cnv <= cnv + 13'(cm_inc); end
                else if (out_m == O_NPNV && sm_m != 3'd1) begin cnp <= 12'd0; cnv <= 13'd0; end
                cm_ovr <= out_m == O_OVF || cm_ovr && !cm_o;
`ifndef GXENG_DSC_MUT
                if (cm_o && np_r == 12'd2047) ovf_set <= 1'b1;           // the polygon RAM is full
`endif
            end
        end
    end
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    // +swapmon: per swap, the clocks it waited on SDRAW and its sort output's length (first SOW to SOD)
    bit swm_on; int swm_w = 0, swm_n = 0, swm_t = -1, swm_c = 0;
    initial swm_on = $test$plusargs("swapmon");
    always_ff @(posedge clk) if (swm_on && !rst) begin
        swm_c++;
        if (a_nx == NX_JC && a_cond == C_SDRAW && s_draw) swm_w++;
        if (so_we && swm_t < 0) swm_t = swm_c;
        if (so_done) begin
            $display("swapmon swap %0d sdraw_wait %0d sort %0d", swm_n, swm_w, swm_t < 0 ? 0 : swm_c - swm_t);
            swm_n++; swm_w = 0; swm_t = -1;
        end
    end
    // synthesis translate_on
`endif
endmodule
