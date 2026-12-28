// Display controller (docs/phase2-integration.md, "Display"): DS line
// timing, DISPSTAT/VCOUNT for both CPUs, the 2D engines' register file with
// melonDS's per-line updates, and the line sequencer of the shared 2D engine
// (rtl/gpu2d). Runs at 67.03 MHz: a DS line is 355 dots x 6 = 2,130 system
// clocks = 4,260 clocks here, 263 lines a frame.
//
// Timing (melonDS GPU::StartScanline / StartHBlank, in system clocks):
//   0     line start: VCOUNT advances (or takes a written value), HBlank flag
//         clears, windows' vertical state (UpdateWindows), VBlank at 192
//         (flag, IRQ, DMA, capture end), VBlank end at 262, display-start
//         DMA for VCOUNT 2..193, VCOUNT match
//   1584  HBlank: flag, then the line's register work: PreDraw, the drawing
//         of line VCOUNT (< 192) from the registers as they are now, OBJs of
//         the next line, PostDraw; HBlank DMA (VCOUNT < 192) and IRQ.
// Drawing here means: copy each engine's line state into the 2D engine and
// start its jobs (BG of line n for A then B; OBJs of line n+1 beside them).
// The jobs run for up to one line, so line n's pixels come out during the
// next line. If the engine is still busy at the next HBlank (slow VRAM),
// that HBlank's register work waits for it; a line whose HBlank comes while
// an earlier one still waits is not drawn (its register updates still run).
//
// AR_RAM keeps DISPCNT, BGnCNT, WINCNT, BLDCNT/BLDALPHA/BLDY and
// MASTER_BRIGHT in an M10K (u_ar: words of u_pr; a second copy u_rb for
// CPU reads) instead of flip-flops. They are read only by the state copy (Q_LOAD, one word a
// clock, as u_pr) and the CPU, both a clock after the address, so nothing
// moves in time; the bits the line sequencer tests (DISPCNT[14:7], BG2CNT
// and BG3CNT bit 6) are kept as flip-flop shadows.
// WH_RAM (with AR_RAM): WIN0H/WIN1H as written are u_ar's word 6 too; the
// state words 13/14 take their X bytes from it. The line end's X1 > X2 per
// window is a flag set by the write, from the write's bytes and u_rb's
// word (read the clock before: the fabric holds io_addr from S_GO's first
// clock, a clock before io_req), so it changes at the same edge the bytes
// did. After reset both copies of word 6 are cleared (pr_cl 36..33).
module nds_disp
    import gpu2d_pkg::*;
#(
    parameter bit AR_RAM = 1,
    // HBD: the ARM9 HBlank DMA starts once the line's BG jobs have read their VRAM (else at HBlank, as before). The core
    // composes line y after its HBlank (the register snapshot is there, R133), so an HBlank DMA into BG VRAM raced the
    // job: Golden Sun's title (a row DMA'd per line) showed it on line y in some frames and y + 1 in others (the
    // picture jumped a line), its battle's engine B always on y. On the DS line y is drawn before its HBlank, so the
    // DMA's data shows from line y + 1 (melonDS the same; ds-rules R396). The DISPSTAT flag and the HBlank IRQ stay at
    // HBlank; a DMA still pending at the next HBlank starts then
    parameter bit HBD = 1'b1,
    // HBE (with HBD): a line's run counts as started (hb_seen) only when it begins, not while Q_RUN lasts: a late line still in Q_RUN at the
    // next HBlank set it for the line behind it, whose DMA then started as the late line ended. That line's row was overwritten before it
    // was drawn, or, with the copy before still running, the start was lost and the rest of the picture stood a line off (Golden Sun's title)
    parameter bit HBE = 0,
    parameter bit WH_RAM = 1,         // with AR_RAM: WIN0H/WIN1H in u_ar (above)
    // WYZ (with WH_RAM): the state words 13/14 carry no window Y bytes (bits 31:16 are 0). The engine reads only
    // the X bytes (gpu2d_bg: win0/win1 [0], [1]); the lines a window covers reach it as w0act/w1act (word 16),
    // which this module computes from its own Y registers. So only the X bytes go, from u_ar's word 6
`ifdef DISP_WYZ_OFF
    parameter bit WYZ = 0,              // (simulation: the version before, for the equivalence check)
`else
    parameter bit WYZ = 1,
`endif
    parameter bit WST_RF = 1,         // gpu2d: per-pass state words read from its register file
    parameter int TEX_IDXW = 6,       // gpu2d: log2 blocks in the BG texel cache
    parameter int OTEX_IDXW = 6,      // gpu2d: log2 blocks in the OBJ texel cache
    parameter bit OPFT = 0,           // gpu2d OPFT (nds_top G2D_OPFT)
    parameter bit MOSAIC   = 1,       // 0: no BG/OBJ mosaic (fit setting): MOSAIC reads as size 0
    parameter bit CAPTURE  = 1,       // 0: no display capture (gpu2d CAPTURE, a temporary fit setting): DISPCAPCNT bit 31 still clears at the frame's end
    parameter bit OAM_CPU  = 0,       // gpu2d OAM_CPU: CPU OAM reads through the 2D engine's OAM
    parameter bit TAG_MLAB = 0,       // gpu2d: ext-palette cache tags in the data words (no tag RAM)
    // HURRY_AT: the BG job is near its line's deadline once it has run this
    // many clocks (of the 4,260 a line has): hurry2d asks the SDRAM bus to
    // serve its blocks before other ports' and to end a write chain early
    // (capture writes and texel blocks otherwise delay it: mkds-intro-cut's
    // late lines). 0: never
    parameter int HURRY_AT = 0,
    parameter bit ER = 0,             // gpu2d ER (nds_top G2D_ER)
    parameter bit SZR = 0,            // gpu2d SZR (nds_top TSP_2D bit 0)
    parameter bit OMQ = 0,            // gpu2d OMQ (nds_top TSP_2D bit 8)
    parameter bit CBQ = 0,            // gpu2d CBQ (nds_top TSP_2D bit 5)
    parameter bit PFN = 0,            // gpu2d PFN (nds_top TSP_2D bit 3)
    parameter bit CBD = 0,            // gpu2d CBD (nds_top G2D_CBD)
    parameter bit LBX = 0,            // gpu2d LBX (nds_top MEM_CUT bit 0)
    parameter bit REFS_FE = 0,        // nds_disp_refs FE: the CPU port's copy in M10K, read on the falling edge (nds_top RAM_MOVE 64)
    parameter bit REFS_FE_S = 0,      // nds_disp_refs FE_S: the sequencer's copy the same way (RAM_MOVE 128; its step adder path is half a cycle)
    parameter bit CFL = 0,            // gpu2d CFL (nds_top G2D_CFL)
    parameter int THASH = 1,          // gpu2d THASH (nds_top G2D_THASH)
    parameter bit EHASH = 0,          // gpu2d EHASH (nds_top G2D_EHASH)
    parameter bit CWF = 0,            // gpu2d CWF (nds_top G2D_CWF)
    parameter int AMF = 0,            // gpu2d AMF (nds_top G2D_CFL 2: 1, 3: 2)
    // PRQ (#4422: the fabric's addr -> busy -> ref_pwe -> u_refs' write ports -0.317 ns, 12 endpoints): the part of busy made from
    // the CPU's request is a register. The request is the same in the clock before io_req (nds_fabric checks it), so it says the same
    parameter bit PRQ = 0,
    parameter bit RDZ = 0,            // io_rdata's upper half with a select of its own (nds_io RDZ)
    parameter int WSPLIT = 0          // gpu2d WSPLIT (nds_top G2D_WSPLIT)
) (
    input  logic        vram_wr,        // VRAM or VRAMCNT written (the 2D engine's caches; WSPLIT: the BG side's)
    input  logic        w_v, w_arm7, w_vbl, w_chg,   // WSPLIT: the write itself (gpu2d gpu2d_wdec)
    input  logic [2:0]  w_view,
    input  logic        vw_v,           // G2D_CFL 2: a CPU/DMA write through a BG/OBJ view, its 2D block
    input  logic [17:0] vw_blk,
    // 3D layer (nds_gpu3d): engine A's BG job for l3d_line reads x = l3d_raddr
    output logic        l3d_go,
    output logic [7:0]  l3d_line,
    output logic [7:0]  l3d_raddr,
    input  logic [31:0] l3d_rdata,
    input  logic        clk,
    input  logic        rst,
    input  logic        console_sleep,
    // I/O: engine registers (ARM9 0x000-0x06F, 0x1000-0x106F) and
    // DISPSTAT/VCOUNT (both CPUs); data the cycle after io_req
    input  logic        io_req,
    input  logic        io_cpu,
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [12:2] io_addr,
    input  logic [31:0] io_wdata,
    output logic [31:0] io_rdata,
    input  logic [15:0] powcnt1,
    input  logic [3:0]  lcdc_ab,        // banks A-D mapped to LCDC (capture, VRAM display)
    // events
    output logic [8:0]  vcount,
    output logic        line_start,     // pulse at clock 0 of each line
    output logic [1:0]  irq_vblank,     // pulses per CPU (9, 7)
    output logic [1:0]  irq_hblank,
    output logic [1:0]  irq_vcount,
    output logic        dma_vblank,     // pulse: VBlank DMA (both CPUs)
    output logic        dma_hblank,     // ARM9 HBlank DMA
    output logic        dma_hb_wait,    // HBD: that pulse is still to come for a line whose HBlank has passed (sys_dma HBA)
    output logic        dma_dstart,     // ARM9 display-start DMA
    output logic        dma_dstop,      // stop display-start DMA (line 194)
    output logic        dma_mmstop,     // stop main-memory-display DMA (line 192)
    output logic        frame_start,    // pulse at line 0 (3D stub, video)
    // the 2D engine's VRAM block port and capture writes
    output logic        vr_req,
    output blk_t        vr_blk,
    output logic [1:0]  vr_word,        // gpu2d CWF: the block's first 64-bit word
    input  logic        vr_ack,
    input  logic        vr_rvalid,
    input  logic [63:0] vr_rdata,
    output logic        cap_we,
    output logic [17:0] cap_addr,
    output logic [15:0] cap_data,
    input  logic        cap_ready,
    // palette and OAM writes from the fabric
    input  logic        pal_we,
    input  logic        oam_we,
    input  logic [8:0]  po_waddr,
    input  logic [31:0] po_wdata,
    input  logic [3:0]  po_be,
    output logic [31:0] pal_cq,         // the CPU's palette read (gpu2d u_pal0)
    input  logic        oam_cre,        // OAM_CPU: the CPU's OAM read (gpu2d)
    output logic        oam_cgnt,
    output logic [31:0] oam_cq,
    // pixels: engine, line, x, 18-bit colour (r[5:0] g[11:6] b[17:12])
    output logic        px_valid,
    output logic        px_eng,
    output logic [7:0]  px_line,
    output logic [7:0]  px_x,
    output logic [17:0] px_rgb,
    input  logic [1:0]  eng_dark,       // engine {B, A}'s screen has its backlight off: black
    output logic        stat_late,      // a line was not drawn (pulse)
    output logic        hurry2d,        // the BG job has run HURRY_AT clocks and is still busy
    output logic        hurry2d_a,      // the same register again, for nds_blk_arb alone (placed at the arbiter)
    // NDSDiag (docs/diag.md): plain outputs, pruned when unconnected
    output wire  [4:0]  diag_d_ev,      // per clock: late line, BG stall, OBJ stall, block request, first capture of a line
    output wire  [15:0] diag_d_bgmax,   // most bg_busy clocks in a line of the last frame
    output wire         diag_v_start,   // a block request accepted
    output wire         diag_v_stop,    // its first data word (in order)
    output wire         diag_l2d_v,     // a late line, and the line it was for
    output wire  [8:0]  diag_l2d_line
);
    // HBlank (DISPSTAT flag, IRQ, HBlank DMA, the 2D line's register
    // snapshot) at 1,608 bus clocks after the line starts: hwref run 22
    // (lat2d) puts the DS's flag 22-26 bus clocks after melonDS's 1,584
    // (48 + 256 x 6), which this core followed until then
    localparam int LINE = 4260, HBL = 3216;

    // ---------------------------------------------------------------- timing
    logic [12:0] hc;
    logic [8:0]  vc;
    logic [15:0] dstat [2];         // DISPSTAT per CPU
    // the VCOUNT match setting: DISPSTAT's own bits 7 and 15:8 (no copy: both took the same write and reset)
    logic [8:0]  vmatch [2];
    always_comb
        for (int c = 0; c < 2; c++)
`ifdef DISP_VM_MUT
            vmatch[c] = {dstat[c][6], dstat[c][15:8]};      // mutant: bit 6 for bit 7
`else
            vmatch[c] = {dstat[c][7], dstat[c][15:8]};
`endif
    // Hold both the position and its events, including when sleep starts
    // exactly at either boundary. Already issued drawing work drains.
    wire         t_line = !console_sleep && hc == 13'd0;
    wire         t_hbl  = !console_sleep && hc == HBL[12:0];

    // ---------------------------------------------------------------- registers (per engine)
    logic [31:0] dispcnt  [2];
    logic [15:0] bgcnt    [2][4];
    // BGxRef (stepped by PostDraw) and BGxRefInternal: nds_disp_refs (MLABs), below
    logic [31:0] ref_cq, ref_sq, ref_cw, ref_pw;
    logic        ref_cwe, ref_pwe;
    // (BGxRefReload is in u_pr)
    logic [7:0]  win0     [2][4];   // Win0Coords: x1, x2, y1, y2
    logic [7:0]  win1     [2][4];
    localparam bit WH = AR_RAM && WH_RAM;
    localparam bit WZ = WH && WYZ;
    logic        w0x [2], w1x [2];  // (WH) X1 > X2 of WIN0H / WIN1H
    logic [7:0]  wincnt   [2][4];
    logic [3:0]  bgmos    [2][2];   // BGMosaicSize
    logic [3:0]  objmos   [2][2];
    logic [13:0] bldcnt   [2];
    logic [12:0] bldalpha [2];      // as written (& 0x1F1F)
    logic [4:0]  eva [2], evb [2], evy [2];
    logic [15:0] mbright  [2];
    logic [31:0] capcnt;
    logic        cap_enable;
    // AR_RAM: the sequencer's bits of DISPCNT ([14:7]) and BG2/3CNT (bit 6)
    logic [7:0]  dsh      [2];
    logic [1:0]  bg6      [2];
    // per-line state
    logic [5:0]  dlatch   [2][2];   // DispCntLatch bits 7..12 (forced blank, OBJ)
    // the layer enables (DISPCNT 8..12): two HBlank stages (melonDS), sampled
    // at Q_PRE. The DS samples at the line boundary first (hwref runs 22/23,
    // R168: a layer enabled in line n shows on line n + 3); that extra stage
    // (bgln, 10 FFs) is dropped as a playability-first relax (plan-next 18):
    // no game depends on it (it was added for the latch.nds probe only). DS-
    // visible difference: a layer enabled late in a line shows one line
    // earlier than on the DS; a disable still applies at once
    logic [5:1]  bge      [2][2];
`ifdef R168_MUT
    logic [5:1]  bge_m    [2];
`endif
    logic [4:0]  layer_en [2];
    logic        obj_en   [2];
    logic        fblank   [2];
    logic [1:0]  w0act [2], w1act [2];
    // bgmosc: the BG mosaic block's lines left (the block's V size, latched at its start, less the lines since: the
    // up-counter against its latched maximum it replaces, one 4-bit register and the compare fewer)
    logic [3:0]  bgmosc [2], objmosy [2];
    logic        bgmoslatch [2], objmoslatch [2];
    logic [8:0]  bgmosline [2];
    logic [8:0]  objmosline [2];

    wire en0 = powcnt1[1];
    wire en1 = powcnt1[9];
    function automatic logic eng_en(input logic e);
        return e ? en1 : en0;
    endfunction
    function automatic logic [14:7] dc_seq(input logic x);
        return AR_RAM ? dsh[x] : dispcnt[x][14:7];
    endfunction
    function automatic logic dc_bit(input logic x, input int b);
        logic [14:7] d;
        d = dc_seq(x);
        return d[b];
    endfunction
    function automatic logic bgc6(input logic x, input logic i);
        return AR_RAM ? bg6[x][i] : bgcnt[x][2+i][6];
    endfunction

    // ---------------------------------------------------------------- I/O
    wire        e  = io_addr[12];
    wire [4:0]  w  = io_addr[6:2];
    wire        wr = io_req && io_we;
    function automatic logic [15:0] m16(input logic [15:0] o, input logic [31:0] d, input logic [3:0] b, input logic hi);
        logic [15:0] r;
        r = o;
        if (hi) begin
            if (b[2]) r[7:0]  = d[23:16];
            if (b[3]) r[15:8] = d[31:24];
        end else begin
            if (b[0]) r[7:0]  = d[7:0];
            if (b[1]) r[15:8] = d[15:8];
        end
        return r;
    endfunction
    // affine reference write: halfword or word only (melonDS has no byte form)
    function automatic logic [31:0] refw(input logic [31:0] o, input logic [31:0] d, input logic [3:0] b);
        logic [31:0] r;
        r = o;
        if (b[1:0] == 2'b11) r[15:0] = d[15:0];
        if (b[3:2] == 2'b11) r[27:16] = d[27:16];
        // bits 31:28 are stored nowhere that is read (u_refs keeps 28, W; u_pr's reload copy goes back only into u_refs),
        // so they take d's, which pd_s's other arm has as well (aa-grind 2026-12-19: was {4{d[27]}} or the old value)
        r[31:28] = d[31:28];
        return r;
    endfunction
    wire hw_lo = io_be[1:0] == 2'b11;
    wire hw_hi = io_be[3:2] == 2'b11;

    // Scroll offsets, affine parameters (write-only for the CPU), the
    // affine reference reload copies and (AR_RAM) u_ar's registers in one
    // RAM, u_pr, written only from the CPU's side:
    //   {0, e, 00, i}     {BGiVOFS, BGiHOFS}
    //   {0, e, 010, i}    {PC, PA} of BG 2+i (read by the line's state copy)
    //   {0, e, 011, i}    {PD, PB} of BG 2+i (stepped into the reference point)
    //   {0, e, 10, i, y}  unused, 0 (Q_PRE reads word 8 as the 0 its copy adds)
    //   {0, e, 11, i, y}  BGxRefReload, written with the reference point
    //   {1, e, k}         u_ar's word k (below)
    // An affine parameter word (PA/PB or PC/PD) writes both of its BG's
    // words: the second half one cycle later (pw_*). Cleared after reset.
    // BGxRefInternal, copied from BGxRef at line start (Q_PRE), is in u_refs
    // (entries 8-15), whose write port is free then: the copy never meets a
    // CPU write here, so a u_ar write in a copy step goes in at once, as it
    // did into its own RAM, and no step takes longer. A step still waits a
    // clock for a write of the parameters (busy), as before. CPU writes are
    // at least two clocks apart, so pw_v (the clock after one) never meets a
    // u_ar write; nor does the clear (the CPUs are in reset then).
    logic [3:0]  pr_we;
    logic [5:0]  pr_wa, pr_ra;
    // the parameter write's second half: word {e, 011, w[2]} ({PD, PB} of BG 2+i), its high lanes for PD (a PC/PD
    // write, w[0]) or its low lanes for PB; the engine, the BG and w[0] are all the write sets (pw_e, pw_i, pw_hi)
    logic        pw_e, pw_i, pw_hi;
`ifdef DISP_PW_MUT
    wire  [4:0]  pw_a  = {pw_e, 3'b010, pw_i};          // (mutant: the PA/PC word)
`else
    wire  [4:0]  pw_a  = {pw_e, 3'b011, pw_i};
`endif
    wire  [3:0]  pw_be = {pw_hi, pw_hi, !pw_hi, !pw_hi};
    logic [31:0] pd_s, pd_m, pr_q;       // u_pr's write data: pd_s & pd_m
    logic [15:0] pw_d;                  // the second half (both byte lanes get it; pw_be picks one)
    logic        pw_v, sq_we, sq_ok;
    logic [5:0]  pr_cl;
    logic [3:0]  ar_we;
    logic [4:0]  ar_wa;
    logic [31:0] ar_d, ar_m;
    nds_disp_ram #(.AW(6)) u_pr (.clk, .we(pr_we), .wa(pr_wa), .wd(pd_s & pd_m), .ra(pr_ra), .q(pr_q));
    wire pr_io = wr && !io_cpu && eng_en(e);
    logic busy;                         // a write of u_pr's parameter words now: the Q_PRE step waits
    logic pr_aq, pr_eq;                 // PRQ: a write of u_pr's parameter words, by the request alone; its engine
    always_ff @(posedge clk) begin
`ifdef DISP_PRQ_MUT
        pr_aq <= io_we && !io_cpu && w >= 5'h04 && w <= 5'h0F && w[1:0] != 2'b11;                  // (mutant: BGxY left out)
`else
        pr_aq <= io_we && !io_cpu && w >= 5'h04 && w <= 5'h0F && (w < 5'h0A || w == 5'h0C || w == 5'h0D || hw_lo || hw_hi);
`endif
        pr_eq <= e;
    end
    wire  pr_bq = pr_cl != 6'd0 || pw_v || io_req && pr_aq && eng_en(pr_eq);
    always_comb begin
        pr_we = 4'd0; busy = 1'b1;
        if (pr_cl != 6'd0) pr_we = 4'hF;
        else if (pw_v) pr_we = pw_be;
        else if (pr_io && w >= 5'h04 && w <= 5'h07) pr_we = io_be;
        else if (pr_io && (w == 5'h08 || w == 5'h0C)) pr_we = {2'b00, hw_lo, hw_lo};   // PA (PB follows)
        else if (pr_io && (w == 5'h09 || w == 5'h0D)) pr_we = {hw_lo, hw_lo, 2'b00};   // PC (PD follows)
        else if (pr_io && (w == 5'h0A || w == 5'h0B || w == 5'h0E || w == 5'h0F) && (hw_lo || hw_hi))
            pr_we = 4'hF;               // the reload copy: the reference point as this write leaves it (ref_cw)
        else begin
            busy = 1'b0;
            if (ar_we != 4'd0) pr_we = ar_we;
        end
        sq_ok = !(PRQ ? pr_bq : busy);
        // the word, by the clear, pw_v and w alone (a word pr_we leaves unwritten takes any): w 0x04-0x0F write only
        // under pr_io (else pr_we stays 0: no u_ar register is in that range), the rest only u_ar's {1, e, k}
        if (pr_cl != 6'd0) pr_wa = pr_cl > 6'd32 ? {1'b1, pr_cl[1], 3'b011, pr_cl[0]} : 6'(pr_cl - 6'd1);
        else if (pw_v) pr_wa = {1'b0, pw_a};
        else case (w)
            5'h04, 5'h05, 5'h06, 5'h07: pr_wa = {1'b0, e, 2'b00, w[1:0]};
`ifdef DISP_PRWA_MUT
            5'h08, 5'h09, 5'h0C, 5'h0D: pr_wa = {1'b0, e, 3'b011, w[2]};        // (mutant: PA/PC into {PD, PB})
`else
            5'h08, 5'h09, 5'h0C, 5'h0D: pr_wa = {1'b0, e, 3'b010, w[2]};
`endif
            5'h0A, 5'h0B, 5'h0E, 5'h0F: pr_wa = {1'b0, e, 2'b11, w[2], w[0]};
            default:                    pr_wa = {1'b1, ar_wa};
        endcase
    end
    // the data, as a source and a mask decided by w (a byte lane pr_we leaves out takes either): {PD, PB} or {PC, PA}
    // halves (pw_v), the reload copy (0x0A/0x0B/0x0E/0x0F), the low halfword moved up (PC 0x09/0x0D, MASTER_BRIGHT
    // 0x1B), else io_wdata; the clear masks all, the u_ar registers' masks (ar_m) the rest
    always_comb begin
        logic rf, sw;
        rf = w == 5'h0A || w == 5'h0B || w == 5'h0E || w == 5'h0F;
        sw = w == 5'h09 || w == 5'h0D || w == 5'h1B;
        pd_s = pw_v ? {pw_d, pw_d} : rf ? ref_cw : {sw ? io_wdata[15:0] : io_wdata[31:16], io_wdata[15:0]};
        pd_m = pr_cl != 6'd0 ? 32'd0 : pw_v ? 32'hFFFFFFFF : ar_m;
    end
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && PRQ && pr_bq !== busy) $error("nds_disp PRQ: %b, w %h", pr_bq, w);
    always_ff @(posedge clk)
        if (!rst && ar_we != 4'd0 && (pr_cl != 6'd0 || pw_v)) $display("nds_disp: a u_ar write met the clear or pw_v (lost)");
`endif
    always_ff @(posedge clk) begin
        if (rst) begin pr_cl <= WH ? 6'd36 : 6'd32; pw_v <= 1'b0; end
        else begin
            if (pr_cl != 6'd0) pr_cl <= pr_cl - 6'd1;
            pw_v <= 1'b0;
            if (pr_io && (w == 5'h08 || w == 5'h0C || w == 5'h09 || w == 5'h0D)) begin
                pw_v <= hw_hi; pw_e <= e; pw_i <= w[2]; pw_hi <= w[0];
                pw_d <= io_wdata[31:16];
            end
        end
    end

    // (AR_RAM) u_ar: per engine {e, k}: 0 DISPCNT, 1 BG1CNT:BG0CNT,
    // 2 BG3CNT:BG2CNT, 3 WINCNT, 4 BLDALPHA:BLDCNT (as read back), 5
    // {MASTER_BRIGHT, BLDY as written}; u_rb is the same for CPU reads
    logic [4:0]  ar_ra, rb_ra;
    logic [31:0] rb_q;
    logic        rb_sel, rb_hi;
    always_comb begin
        ar_we = 4'd0;
        if (wr && !io_cpu) begin
            if (w == 5'h00) ar_we = io_be;
            else if (w == 5'h1B) ar_we = {io_be[1:0], 2'b00};
            else if (eng_en(e)) case (w)
                5'h02, 5'h03, 5'h12, 5'h14: ar_we = io_be;
                5'h10: if (WH) ar_we = io_be;
                5'h15: ar_we = {3'd0, io_be[0]};
                default: ;
            endcase
        end
        // the word {e, k}, by w alone (ar_we, the CPU and engine tests are the enables'; a word they leave unwritten
        // takes any)
        case (w)
            5'h02:        ar_wa = {e, 4'd1};
            5'h03:        ar_wa = {e, 4'd2};
            5'h10:        ar_wa = WH ? {e, 4'd6} : {e, 4'd0};
            5'h12:        ar_wa = {e, 4'd3};
            5'h14:        ar_wa = {e, 4'd4};
            5'h15, 5'h1B: ar_wa = {e, 4'd5};
            default:      ar_wa = {e, 4'd0};
        endcase
        // the data: io_wdata (MASTER_BRIGHT's low halfword moved up) and the registers' masks, by w alone (the lanes
        // ar_we leaves out take ones: BLDY's 1-3, MASTER_BRIGHT's 0-1)
        ar_m = 32'hFFFFFFFF;
        if (w == 5'h00 && e) ar_m = 32'hC0B1FFF7;
`ifdef DISP_WD_MUT
        if (w == 5'h14)      ar_m = 32'h1F1F7FFF;     // mutant: BLDCNT bit 14 kept
`else
        if (w == 5'h14)      ar_m = 32'h1F1F3FFF;
`endif
        if (w == 5'h15)      ar_m = 32'hFFFFFF1F;
        if (w == 5'h1B)      ar_m = 32'hC01FFFFF;
        ar_d = (w == 5'h1B ? {2{io_wdata[15:0]}} : io_wdata) & ar_m;
        if (!AR_RAM) ar_we = 4'd0;
        case (w)
            5'h02:   rb_ra = {e, 4'd1};
            5'h03:   rb_ra = {e, 4'd2};
            5'h12:   rb_ra = {e, 4'd3};
            5'h14:   rb_ra = {e, 4'd4};
            5'h1B:   rb_ra = {e, 4'd5};
            5'h10:   rb_ra = {e, 4'd6};        // (WH: the X1 > X2 flags; WIN0H/WIN1H read as 0)
            default: rb_ra = {e, 4'd0};
        endcase
    end
    // M10K: a read of the address written at the same edge gives the old
    // data (as the flip-flops did: a CPU write in the cycle Q_LOAD reads that
    // word). u_ar's words are u_pr's {1, e, k}
    generate if (AR_RAM) begin : g_ar
        // (WH: cleared with u_pr's word 6)
        wire rb_cl = WH && pr_cl > 6'd32;
        nds_disp_ram #(.AW(5)) u_rb (.clk, .we(rb_cl ? 4'hF : ar_we), .wa(rb_cl ? {pr_cl[1], 3'b011, pr_cl[0]} : ar_wa),
                                     .wd(rb_cl ? 32'd0 : ar_d), .ra(rb_ra), .q(rb_q));
    end else begin : g_noar
        assign rb_q = 32'd0;
    end endgenerate
`ifndef ALTERA_RESERVED_QIS
    // WH: a WIN0H/WIN1H write reads u_rb's word 6 the clock before (the fabric's io_addr then)
    logic [4:0] rb_ra_q;
    always_ff @(posedge clk) begin
        rb_ra_q <= rb_ra;
        if (WH && !rst && wr && !io_cpu && eng_en(e) && w == 5'h10 && rb_ra_q != {e, 4'd6})
            $error("nds_disp: a WIN0H/WIN1H write without its address the clock before");
    end
`endif

    logic [31:0] io_r;
    // RDZ: the upper half's select is a register (rb_up: a word of u_rb that is read as it lies), three signals a bit instead of four
    logic        rb_up;
    wire  [31:0] rb_w = rb_sel ? (rb_hi ? {16'd0, rb_q[31:16]} : rb_q) : io_r;
    assign io_rdata = RDZ ? {({16{rb_up}} & rb_q[31:16]) | io_r[31:16], rb_w[15:0]} : rb_w;
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (RDZ && !rst && io_rdata !== rb_w) $error("nds_disp RDZ: %08x, not %08x", io_rdata, rb_w);
`endif
    always_ff @(posedge clk) begin
        logic [31:0] r;
        r = 32'd0;
        rb_sel <= AR_RAM && io_req && !io_we && !io_cpu
                  && (w == 5'h00 || w == 5'h02 || w == 5'h03 || w == 5'h12 || w == 5'h14 || w == 5'h1B);
        rb_hi <= w == 5'h1B;
`ifdef DISP_RDZ_MUT
        rb_up <= AR_RAM && io_req && !io_we && !io_cpu && (w == 5'h00 || w == 5'h02 || w == 5'h03 || w == 5'h12);       // (mutant: BLDALPHA lost)
`else
        rb_up <= AR_RAM && io_req && !io_we && !io_cpu && (w == 5'h00 || w == 5'h02 || w == 5'h03 || w == 5'h12 || w == 5'h14);
`endif
        if (io_req && !io_we) begin
            if (w == 5'h01) r = io_cpu ? {7'd0, vc, dstat[1]} : (e ? 32'd0 : {7'd0, vc, dstat[0]});
            else if (!io_cpu) case (w)
                5'h00: r = AR_RAM ? 32'd0 : dispcnt[e];     // (AR_RAM: u_rb)
                5'h02: r = AR_RAM ? 32'd0 : {bgcnt[e][1], bgcnt[e][0]};
                5'h03: r = AR_RAM ? 32'd0 : {bgcnt[e][3], bgcnt[e][2]};
                5'h12: r = AR_RAM ? 32'd0 : {wincnt[e][3], wincnt[e][2], wincnt[e][1], wincnt[e][0]};
                5'h14: r = AR_RAM ? 32'd0 : {3'd0, bldalpha[e], 2'd0, bldcnt[e]};
                5'h19: r = e ? 32'd0 : capcnt;
                5'h1B: r = AR_RAM ? 32'd0 : {16'd0, mbright[e]};
                default: r = 32'd0;
            endcase
        end
        io_r <= r;
    end

    // ---------------------------------------------------------------- line sequencer state
    typedef enum logic [2:0] { Q_IDLE, Q_WAIT, Q_PRE, Q_LOAD, Q_RUN, Q_POST } q_t;
    logic        hb_pend, hb_seen;      // HBD: the HBlank DMA waits; this line's BG run has started
    logic        hb_run = 1'b0;     // HBE: Q_RUN a clock ago
    logic        ld_v, ld_eng;          // state word read last cycle (u_pr answers now)
    logic [4:0]  ld_word;
    logic [31:0] ld_d;
    logic [2:0]  pk_b;
    logic        pk_ph;                 // Q_POST: second clock of a step (no write: the refs' port is free for a CPU write)
    logic [3:0]  pc_m;                  // Q_PRE: {x, i} BGs whose reference is copied this line
    q_t          q;
    // Q_PRE's reference copy step + 1 (pc) and Q_POST's step being applied + 1 (pk; the case's default, q 5-7):
    // one counter, c_n. Each ran only in its state and was 0 in every other (cleared as its state ends), so c_n is
    // cleared outside both and pc and pk are its views there
    logic [3:0]  c_n;
    wire         q_postl = !(q == Q_IDLE || q == Q_WAIT || q == Q_PRE || q == Q_LOAD || q == Q_RUN);
    wire  [3:0]  pc = q == Q_PRE ? c_n : 4'd0;
    wire  [3:0]  pk = q_postl ? c_n : 4'd0;
    logic        q_eng;
    logic [4:0]  q_word;
    logic [8:0]  q_line;
    // q_line + 1, once: the OBJ mosaic's line and the OBJ job's line (the 8-bit ol) were two adders (room review
    // 2026-12-19, the post-map duplicate census)
`ifdef DISP_QL1_MUT
    wire  [8:0]  q_line_p1 = q_line + 9'd2;     // (mutant)
`else
    wire  [8:0]  q_line_p1 = q_line + 9'd1;
`endif
    logic        q_draw, q_reset, q_pend, q_pend_draw;
    logic        q_late;                // this line's BG was skipped (late): its OBJ jobs still run
    logic [8:0]  q_pend_line;
    logic        bg_busy, obj_busy, bg_done, obj_done;
    logic        g_bg_stall, g_obj_stall;   // gpu2d miss stalls (NDSDiag)
    // the state word goes to the 2D engine the clock its RAM data arrives (no
    // register stage: the engine is idle through Q_LOAD and reads none of it
    // before its jobs start)
    logic        st_we, st_eng;
    logic [4:0]  st_addr;
    logic [31:0] st_data;
    assign st_we   = ld_v;
    assign st_eng  = ld_eng;
    assign st_addr = ld_word;
    logic        bg_start, obj_start, bg_eng, obj_eng, bg_slot, obj_slot;
    logic [7:0]  bg_line, obj_line;
    logic [1:0]  jobs_left;         // BG jobs to start (A, B)
    logic [1:0]  ojobs_left;
    // ---- the affine reference points {x, i, y}, stepped by PostDraw
    // (nds_disp_refs: MLABs; read and written as the registers were)
    // a CPU write of BGxX/BGxY (0x0A/0x0B/0x0E/0x0F), merged into the
    // reference as it is now (the u_pr reload copy gets the same value)
    assign ref_cwe = !rst && pr_io && (w == 5'h0A || w == 5'h0B || w == 5'h0E || w == 5'h0F) && (hw_lo || hw_hi);
    assign ref_cw  = refw(ref_cq, io_wdata, io_be);
    // Q_POST step {x, i, y} (pk_b): the reload word at a frame's start, else
    // += PB / PD as u_pr gives it. Q_PRE step {x, i, y} (pc - 1): entry
    // {1, x, i, y} (BGxRefInternal) <- BGxRef, through the same adder (u_pr
    // gives word 8, 0, then), in the clocks the copy went into u_pr before
    logic [3:0] ref_pa;
    assign ref_pwe = !rst && (q == Q_POST ? pk != 4'd0 && !pk_ph && eng_en(pk_b[2]) && layer_en[pk_b[2]][2+pk_b[1]]
                                          : sq_we && sq_ok);
    assign ref_pa  = q == Q_POST ? {1'b0, pk_b} : {1'b1, 3'(pc - 4'd1)};
    assign ref_pw  = q_reset && q == Q_POST ? pr_q : ref_sq + (pk_b[0] ? {{16{pr_q[31]}}, pr_q[31:16]} : {{16{pr_q[15]}}, pr_q[15:0]});
    // Q_POST writes every other clock, so a CPU write (always >= 2 clocks
    // apart) waits at most one clock: one queue entry is enough
`ifdef DISP_REFW_MUT
    nds_disp_refs #(.QD(1), .FE(REFS_FE), .FE_S(REFS_FE_S), .W(27)) u_refs (.clk, .rst,   // (mutant: the DS's 28th bit lost)
`else
    nds_disp_refs #(.QD(1), .FE(REFS_FE), .FE_S(REFS_FE_S), .W(28)) u_refs (.clk, .rst,
`endif
        .c_a({e, w[2], w[0]}), .c_q(ref_cq), .c_we(ref_cwe), .c_wd(ref_cw),
        // the sequencer's reads: the Q_POST step, Q_LOAD's BGxRefInternal (words 7-10), the Q_PRE step
        .s_a(q == Q_POST ? {1'b0, pk_b} : q == Q_LOAD ? {1'b1, q_eng, 2'(q_word + 5'd1)} : {1'b0, 3'(pc - 4'd1)}),
        .s_q(ref_sq), .p_we(ref_pwe), .p_a(ref_pa), .p_wd(ref_pw),
        .z_we(pr_cl != 6'd0), .z_a(pr_cl[3:0]));   // cleared with u_pr after reset

    // u_pr's read address: the state copy (Q_LOAD), Q_POST's {PD, PB}, else
    // word 8 (0: what Q_PRE's copy adds)
    always_comb begin
        // Q_POST step {x, i, y}: the reload word at a frame's start, else {PD, PB}
        if (q == Q_POST) pr_ra = q_reset ? {1'b0, pk[2], 2'b11, pk[1], pk[0]} : {1'b0, pk[2], 3'b011, pk[1]};
        else if (q != Q_LOAD) pr_ra = 6'd8;
        else if (ar_word(q_word) || wh_word(q_word)) pr_ra = {1'b1, ar_ra};
        else if (q_word == 5'd11 || q_word == 5'd12) pr_ra = {1'b0, q_eng, 3'b010, q_word == 5'd12};
        else pr_ra = {1'b0, q_eng, 2'b00, 2'(q_word - 5'd3)};   // (words 7-10: u_refs)
    end
    always_comb
        case (q_word)
            5'd1:    ar_ra = {q_eng, 4'd1};
            5'd2:    ar_ra = {q_eng, 4'd2};
            5'd15:   ar_ra = {q_eng, 4'd3};
            5'd18:   ar_ra = {q_eng, 4'd4};
            5'd19:   ar_ra = {q_eng, 4'd5};
            5'd13, 5'd14: ar_ra = {q_eng, 4'd6};
            default: ar_ra = {q_eng, 4'd0};
        endcase
    // Q_PRE step {x, i, y}: BGxRefInternal <- BGxRef (u_refs: ref_pwe)
    always_comb begin
        logic [2:0] st;
        st = 3'(pc - 4'd1);
        sq_we = q == Q_PRE && pc != 4'd0 && pc_m[st[2:1]];
    end

    // state words for engine x
    function automatic logic ar_word(input logic [4:0] a);
        return AR_RAM && (a <= 5'd2 || a == 5'd15 || a == 5'd18 || a == 5'd19);
    endfunction
    function automatic logic wh_word(input logic [4:0] a);    // X bytes from u_ar word 6
        return WH && (a == 5'd13 || a == 5'd14);
    endfunction
    function automatic logic [31:0] sword(input logic x, input logic [4:0] a);
        if (ar_word(a)) return 32'd0;     // from u_ar
        case (a)
            5'd0:  return dispcnt[x];
            5'd1:  return {bgcnt[x][1], bgcnt[x][0]};
            5'd2:  return {bgcnt[x][3], bgcnt[x][2]};
            5'd3, 5'd4, 5'd5, 5'd6, 5'd11, 5'd12: return 32'd0;   // from u_pr
            5'd7, 5'd8, 5'd9, 5'd10: return 32'd0;                 // from u_refs (into ld_d in Q_LOAD)
            5'd13: return {WZ ? 16'd0 : {win0[x][3], win0[x][2]}, WH ? 16'd0 : {win0[x][1], win0[x][0]}};
            5'd14: return {WZ ? 16'd0 : {win1[x][3], win1[x][2]}, WH ? 16'd0 : {win1[x][1], win1[x][0]}};
            5'd15: return {wincnt[x][3], wincnt[x][2], wincnt[x][1], wincnt[x][0]};
            5'd16: return {12'd0, objmos[x][0], bgmos[x][0], w1act[x], w0act[x], layer_en[x], obj_en[x], fblank[x], eng_en(x)};
            5'd17: return MOSAIC ? {8'd0, objmosline[x][7:0], 7'd0, bgmosline[x]} : 32'd0;
            5'd18: return {3'd0, bldalpha[x], 2'd0, bldcnt[x]};
            5'd19: return {mbright[x], 11'd0, evy[x]};
            5'd20: return capcnt;
            default: return {27'd0, cap_enable, lcdc_ab};
        endcase
    endfunction
    assign st_data = ((ld_word >= 5'd3 && ld_word <= 5'd6) || ld_word == 5'd11 || ld_word == 5'd12 || ar_word(ld_word))
                   ? pr_q    // words 3-6, 11, 12 and u_ar's: u_pr
`ifdef DISP_WYZ_MUT
                   : wh_word(ld_word) ? {WZ ? 16'd0 : ld_d[31:16], ld_word[0] ? pr_q[15:0] : pr_q[31:16]}   // (mutant: X1/X2 not swapped)
`else
                   : wh_word(ld_word) ? {WZ ? 16'd0 : ld_d[31:16], ld_word[0] ? {pr_q[7:0], pr_q[15:8]} : {pr_q[23:16], pr_q[31:24]}}
`endif
                   : ld_d;

    // ---------------------------------------------------------------- main
    always_ff @(posedge clk) begin
        irq_vblank <= 2'b00; irq_hblank <= 2'b00; irq_vcount <= 2'b00;
        dma_vblank <= 1'b0; dma_hblank <= 1'b0; dma_dstart <= 1'b0; dma_dstop <= 1'b0; dma_mmstop <= 1'b0;
        frame_start <= 1'b0; line_start <= 1'b0; stat_late <= 1'b0;
        bg_start <= 1'b0; obj_start <= 1'b0;
        ld_v <= 1'b0;
        if (rst) begin
            c_n <= 4'd0; pk_ph <= 1'b0;
            hc <= 13'd0; vc <= 9'd0;
            dstat[0] <= 16'd0; dstat[1] <= 16'd0;
            capcnt <= 32'd0; cap_enable <= 1'b0;
            q <= Q_IDLE; q_pend <= 1'b0; hb_pend <= 1'b0; hb_seen <= 1'b0;
            for (int x = 0; x < 2; x++) begin
                dispcnt[x] <= 32'd0; bldcnt[x] <= 14'd0; bldalpha[x] <= 13'd0;
                dsh[x] <= 8'd0; bg6[x] <= 2'd0;
                eva[x] <= 5'd16; evb[x] <= 5'd0; evy[x] <= 5'd0; mbright[x] <= 16'd0;
                for (int i = 0; i < 4; i++) begin
                    bgcnt[x][i] <= 16'd0;
                    win0[x][i] <= 8'd0; win1[x][i] <= 8'd0; wincnt[x][i] <= 8'd0;
                end
                w0x[x] <= 1'b0; w1x[x] <= 1'b0;
                for (int i = 0; i < 2; i++) begin
                    // (the reference points: u_refs clears them)
                    bgmos[x][i] <= 4'd0; objmos[x][i] <= 4'd0;
                end
                for (int i = 0; i < 2; i++) begin dlatch[x][i] <= 6'd0; bge[x][i] <= 5'd0; end
                layer_en[x] <= 5'd0; obj_en[x] <= 1'b0; fblank[x] <= 1'b0;
                w0act[x] <= 2'd0; w1act[x] <= 2'd0;
                bgmosc[x] <= 4'd0; objmosy[x] <= 4'd0;
                bgmoslatch[x] <= 1'b1; objmoslatch[x] <= 1'b1;
                bgmosline[x] <= 9'd0; objmosline[x] <= 9'd0;
            end
        end else begin
            // ---- raster
            if (!console_sleep) hc <= hc == LINE[12:0] - 13'd1 ? 13'd0 : hc + 13'd1;
            if (t_line) begin
                logic [8:0] nv;
                line_start <= 1'b1;
                // (VCOUNT writes, for consoles synchronising over wireless, are not kept: docs/ds-rules.md)
                nv = (vc == 9'd262) ? 9'd0 : vc + 9'd1;
                dstat[0][1] <= 1'b0; dstat[1][1] <= 1'b0;
                // UpdateWindows (on the new count, before a VCOUNT write applies)
                for (int x = 0; x < 2; x++) if (eng_en(x)) begin
                    if (nv[7:0] == win0[x][3]) w0act[x][0] <= 1'b0;
                    else if (nv[7:0] == win0[x][2]) w0act[x][0] <= 1'b1;
                    if (nv[7:0] == win1[x][3]) w1act[x][0] <= 1'b0;
                    else if (nv[7:0] == win1[x][2]) w1act[x][0] <= 1'b1;
                end
                if (nv >= 9'd2 && nv < 9'd194) dma_dstart <= 1'b1;
                else if (nv == 9'd194) dma_dstop <= 1'b1;
                if (nv == 9'd0) begin
                    frame_start <= 1'b1;
                    if (capcnt[31]) cap_enable <= 1'b1;
                end else if (nv == 9'd192) begin
                    for (int c = 0; c < 2; c++) if (!dstat[c][0]) begin
                        dstat[c][0] <= 1'b1;
                        if (dstat[c][3]) irq_vblank[c] <= 1'b1;
                    end
                    dma_vblank <= 1'b1; dma_mmstop <= 1'b1;
                    if (cap_enable) begin capcnt[31] <= 1'b0; cap_enable <= 1'b0; end
                end else if (nv == 9'd262) begin
                    dstat[0][0] <= 1'b0; dstat[1][0] <= 1'b0;
                end
                vc <= nv;
                for (int c = 0; c < 2; c++) begin
                    if (nv == vmatch[c]) begin
                        if (!dstat[c][2]) begin
                            dstat[c][2] <= 1'b1;
                            if (dstat[c][5]) irq_vcount[c] <= 1'b1;
                        end
                    end else dstat[c][2] <= 1'b0;
                end
            end
            if (t_hbl) begin
                dstat[0][1] <= 1'b1; dstat[1][1] <= 1'b1;
                if (dstat[0][4]) irq_hblank[0] <= 1'b1;
                if (dstat[1][4]) irq_hblank[1] <= 1'b1;
                if (vc < 9'd192 && !HBD) dma_hblank <= 1'b1;
            end

            // ---- I/O writes
            if (wr) begin
                if (w == 5'h01) begin
                    // DISPSTAT (bits 0-2, 6 read-only) and VCOUNT (applied at the next line)
                    if (io_cpu || !e) begin
                        logic c;
                        logic [15:0] ns;
                        c = io_cpu;
                        ns = dstat[c];
                        if (io_be[0]) ns[7:0]  = {io_wdata[7], dstat[c][6], io_wdata[5:3], dstat[c][2:0]};
                        if (io_be[1]) ns[15:8] = io_wdata[15:8];
                        dstat[c] <= ns;
                    end
                end else if (!io_cpu) begin
                    // DISPCNT always; the rest only while the engine is powered
                    if (w == 5'h00) begin
                        logic [31:0] d;
                        d = dispcnt[e];
                        for (int b = 0; b < 4; b++) if (io_be[b]) d[b*8 +: 8] = io_wdata[b*8 +: 8];
                        if (!AR_RAM) dispcnt[e] <= e ? (d & 32'hC0B1FFF7) : d;
                        if (io_be[0]) dsh[e][0] <= io_wdata[7];
                        if (io_be[1]) dsh[e][7:1] <= io_wdata[14:8];
                    end else if (w == 5'h19 && !e) begin
                        if (io_be[0]) capcnt[7:0]   <= io_wdata[7:0] & 8'h1F;
                        if (io_be[1]) capcnt[15:8]  <= io_wdata[15:8] & 8'h1F;
                        if (io_be[2]) capcnt[23:16] <= io_wdata[23:16] & 8'h3F;
                        if (io_be[3]) capcnt[31:24] <= io_wdata[31:24] & 8'hEF;
                    end else if (w == 5'h1B) begin
                        if (io_be[0] && !AR_RAM) mbright[e][7:0]  <= {3'd0, io_wdata[4:0]};
                        if (io_be[1] && !AR_RAM) mbright[e][15:8] <= {io_wdata[15:14], 6'd0};
                    end else if (eng_en(e)) case (w)
                        5'h02: if (!AR_RAM) begin bgcnt[e][0] <= m16(bgcnt[e][0], io_wdata, io_be, 0); bgcnt[e][1] <= m16(bgcnt[e][1], io_wdata, io_be, 1); end
                        5'h03: begin
                            if (!AR_RAM) begin bgcnt[e][2] <= m16(bgcnt[e][2], io_wdata, io_be, 0); bgcnt[e][3] <= m16(bgcnt[e][3], io_wdata, io_be, 1); end
                            if (io_be[0]) bg6[e][0] <= io_wdata[6];
                            if (io_be[2]) bg6[e][1] <= io_wdata[22];
                        end
                        // 0x04-0x07, 0x08/0x09/0x0C/0x0D: u_pr
                        // 0x0A/0x0B/0x0E/0x0F: the reference points (u_refs; reload copy: u_pr)
                        5'h10: if (WH) begin
                            logic [31:0] m;         // the word as this write leaves it
                            m = rb_q;
                            for (int b = 0; b < 4; b++) if (io_be[b]) m[b*8 +: 8] = io_wdata[b*8 +: 8];
                            w0x[e] <= m[15:8] > m[7:0];
                            w1x[e] <= m[31:24] > m[23:16];
                        end else begin
                            if (io_be[0]) win0[e][1] <= io_wdata[7:0];
                            if (io_be[1]) win0[e][0] <= io_wdata[15:8];
                            if (io_be[2]) win1[e][1] <= io_wdata[23:16];
                            if (io_be[3]) win1[e][0] <= io_wdata[31:24];
                        end
                        5'h11: begin
                            if (io_be[0]) win0[e][3] <= io_wdata[7:0];
                            if (io_be[1]) win0[e][2] <= io_wdata[15:8];
                            if (io_be[2]) win1[e][3] <= io_wdata[23:16];
                            if (io_be[3]) win1[e][2] <= io_wdata[31:24];
                        end
                        5'h12: if (!AR_RAM) for (int b = 0; b < 4; b++) if (io_be[b]) wincnt[e][b] <= io_wdata[b*8 +: 8];
                        5'h13: begin
                            if (io_be[0] && MOSAIC) begin bgmos[e][0] <= io_wdata[3:0]; bgmos[e][1] <= io_wdata[7:4]; end
                            if (io_be[1] && MOSAIC) begin objmos[e][0] <= io_wdata[11:8]; objmos[e][1] <= io_wdata[15:12]; end
                        end
                        5'h14: if (!AR_RAM) begin
                            if (io_be[0]) bldcnt[e][7:0] <= io_wdata[7:0];
                            if (io_be[1]) bldcnt[e][13:8] <= io_wdata[13:8];
                            if (io_be[2]) begin
                                bldalpha[e][4:0] <= io_wdata[20:16];
                                eva[e] <= io_wdata[20:16] > 5'd16 ? 5'd16 : io_wdata[20:16];
                            end
                            if (io_be[3]) begin
                                bldalpha[e][12:8] <= io_wdata[28:24];
                                evb[e] <= io_wdata[28:24] > 5'd16 ? 5'd16 : io_wdata[28:24];
                            end
                        end
                        5'h15: if (io_be[0] && !AR_RAM) evy[e] <= io_wdata[4:0] > 5'd16 ? 5'd16 : io_wdata[4:0];
                        default: ;
                    endcase
                end
            end

            // ---- line sequencer
            if (!(q == Q_PRE || q_postl)) c_n <= 4'd0;     // (pc and pk are 0 outside their states)
            case (q)
                Q_IDLE: if (q_pend) begin
                    q_pend <= 1'b0;
                    q_line <= q_pend_line;
                    q_reset <= q_pend_line == 9'd262;
                    // draw only if the engine is free now; else just update
                    q_draw <= q_pend_draw;
                    q_late <= 1'b0;
                    q <= Q_WAIT;
                end
                Q_WAIT: begin
                    if (!bg_busy && !obj_busy && !bg_start && !obj_start) q <= Q_PRE;
                    else if (q_pend) begin q_draw <= 1'b0; q_late <= q_draw; stat_late <= 1'b1; q <= Q_PRE; end
                end
                Q_PRE: begin
                    // UpdateRegistersPreDraw for both engines; then (pc 1-8)
                    // BGxRefInternal <- BGxRef into u_pr for the BGs chosen
                    // now (pc_m), a step waiting while the CPU writes u_pr
                    if (c_n != 4'd0) begin
                        if (!sq_we || sq_ok) c_n <= c_n + 4'd1;
                        if (c_n == 4'd8 && (!sq_we || sq_ok)) begin
                            c_n <= 4'd0;
                            q_eng <= 1'b0; q_word <= 5'd0;
                            // a late line skips its BG jobs (line n keeps its old
                            // pixels) but not the OBJ jobs of line n+1: skipping those
                            // drew line n+1 with no OBJs at all (#218/#222, NSMB menu)
                            q <= q_draw ? Q_LOAD : q_late ? Q_RUN : Q_POST;
                            if (!q_draw) begin
                                jobs_left <= 2'd0;
                                ojobs_left <= q_late && (q_line < 9'd191 || q_line == 9'd262) ? 2'd2 : 2'd0;
                            end
                        end
                    end else begin
                    c_n <= 4'd1;
                    for (int x = 0; x < 2; x++) begin
                        for (int i = 0; i < 2; i++) pc_m[{x[0], i[0]}] <= eng_en(x) && (!MOSAIC || !bgc6(x[0], i[0]) || bgmoslatch[x]);
                    end
                    for (int x = 0; x < 2; x++) if (eng_en(x)) begin
                        logic [5:0] l1, l2;
                        logic [14:7] dc;
                        dc = dc_seq(x[0]);
                        l2 = dlatch[x][1];
                        l1 = dlatch[x][0];
                        dlatch[x][1] <= l1;
                        dlatch[x][0] <= dc[12:7];
                        // a layer enable shows two lines after the HBlank it was
                        // written before (melonDS; the DS's extra line-boundary
                        // stage, R168, is relaxed: see bge); a disable applies at once
                        bge[x][1] <= bge[x][0];
`ifdef R168_MUT
                        bge[x][0] <= bge_m[x];      // a third stage, as before the relax
                        bge_m[x] <= dc[12:8];
`else
                        bge[x][0] <= dc[12:8];
`endif
                        layer_en[x] <= bge[x][1] & dc[12:8];
                        obj_en[x] <= l1[5] & dc[12];
                        fblank[x] <= l2[0] | dc[7];
                        if (bgmoslatch[x]) bgmosline[x] <= q_line;
                        if (dc[12]) begin
                            if (q_reset || objmosy[x] == objmos[x][1]) begin
                                objmosy[x] <= 4'd0; objmoslatch[x] <= 1'b1;
                                objmosline[x] <= q_reset ? 9'd0 : q_line_p1;
                            end else begin
                                objmosy[x] <= objmosy[x] + 4'd1; objmoslatch[x] <= 1'b0;
                            end
                        end else if (objmoslatch[x]) objmosline[x] <= q_reset ? 9'd0 : q_line_p1;
                    end
                    end
                end
                Q_LOAD: begin
                    // u_pr answers next cycle: the word is written then (ld_*)
                    ld_v <= 1'b1; ld_eng <= q_eng; ld_word <= q_word;
                    // words 7-10, BGxRefInternal: u_refs, read now (as u_pr's word was)
                    ld_d <= (q_word >= 5'd7 && q_word <= 5'd10) ? ref_sq : sword(q_eng, q_word);
                    if (q_word == 5'd21 || (q_word == 5'd19 && q_eng == 1'b0)) begin
                        if (q_eng) q <= Q_RUN;
                        else begin q_eng <= 1'b1; q_word <= 5'd0; end
                    end else q_word <= q_word + 5'd1;
                    jobs_left <= (q_line < 9'd192) ? 2'd2 : 2'd0;
                    ojobs_left <= (q_line < 9'd191 || q_line == 9'd262) ? 2'd2 : 2'd0;
                end
                Q_RUN: begin
                    // BG of line n: A then B; OBJ of line n+1 (0 at line 262): A then B
                    if (!bg_busy && !bg_start && jobs_left != 2'd0) begin
                        bg_start <= 1'b1; bg_eng <= jobs_left == 2'd1; bg_line <= q_line[7:0]; bg_slot <= q_line[0];
                        jobs_left <= jobs_left - 2'd1;
                    end
                    // (late: line n-1's BG composite reads and clears the OBJ slot
                    // line n+1 writes, so its OBJ jobs wait for that BG to finish)
                    if (!obj_busy && !obj_start && ojobs_left != 2'd0 && !(q_late && (bg_busy || bg_start))) begin
                        logic [7:0] ol;
                        ol = q_line == 9'd262 ? 8'd0 : q_line_p1[7:0];
                        obj_start <= 1'b1; obj_eng <= ojobs_left == 2'd1; obj_line <= ol; obj_slot <= ol[0];
                        ojobs_left <= ojobs_left - 2'd1;
                    end
                    if (jobs_left == 2'd0 && ojobs_left == 2'd0) q <= Q_POST;
                end
                default: begin   // Q_POST: UpdateRegistersPostDraw, window carry
                    // the reference points, one coordinate per cycle {x, i, y}
                    // as u_pr gives the word read the cycle before: the
                    // reload copy at a frame's start, else {PD, PB}
                    if (c_n != 4'd0) begin
                        logic x, i, y;
                        x = pk_b[2]; i = pk_b[1]; y = pk_b[0];
                        // (the step itself: u_refs, p_we)
                    end
                    // each step takes two clocks: the write on the first (pk_ph 0),
                    // the advance on the second
                    pk_ph <= !pk_ph;
                    if (pk_ph) begin
                        pk_b <= c_n[2:0]; c_n <= c_n + 4'd1;
`ifdef DISP_CN_MUT
                        if (c_n == 4'd7) begin c_n <= 4'd0; q <= Q_IDLE; end      // (mutant: a step short)
`else
                        if (c_n == 4'd8) begin c_n <= 4'd0; q <= Q_IDLE; end
`endif
                    end
                    if (c_n == 4'd0 && pk_ph)
                    for (int x = 0; x < 2; x++) if (eng_en(x)) begin
`ifdef DISP_MOSC_MUT
                        if (q_reset || bgmosc[x] == 4'd1) begin          // (mutant: the block a line short)
`else
                        if (q_reset || bgmosc[x] == 4'd0) begin
`endif
                            bgmosc[x] <= bgmos[x][1]; bgmoslatch[x] <= 1'b1;
                        end else begin
                            bgmosc[x] <= bgmosc[x] - 4'd1; bgmoslatch[x] <= 1'b0;
                        end
                        // the horizontal window state the drawn line leaves behind
                        if (q_draw && q_line < 9'd192 && !fblank[x]) begin
                            if (dc_bit(x[0], 13)) w0act[x][1] <= WH ? w0x[x] : win0[x][0] > win0[x][1];
                            if (dc_bit(x[0], 14)) w1act[x][1] <= WH ? w1x[x] : win1[x][0] > win1[x][1];
                        end
                    end
                end
            endcase

            // HBD: this line's HBlank DMA waits for its BG jobs (hb_seen: the line's run started; the queue takes the line
            // queued at this HBlank next). A pending one goes at the next HBlank at the latest
            if (HBD) begin
                hb_run <= q == Q_RUN;
`ifdef HBE_MUT
                if (q == Q_RUN) hb_seen <= 1'b1;                       // (mutant: as before)
`else
                if (q == Q_RUN && !(HBE && (hb_run || q_late))) hb_seen <= 1'b1;     // (a line skipped as late: its own start went at the HBlank)
`endif
`ifdef HBD_MUT
                if (hb_pend) begin dma_hblank <= 1'b1; hb_pend <= 1'b0; end      // mutant: at once (the race again)
`else
                if (hb_pend && (t_hbl || (hb_seen && q != Q_RUN && !bg_busy && !bg_start))) begin
                    dma_hblank <= 1'b1; hb_pend <= 1'b0;
                end
`endif
                if (t_hbl && vc < 9'd192) begin hb_pend <= 1'b1; hb_seen <= 1'b0; end
            end
            // queue this HBlank's register work (after the sequencer, so a
            // new HBlank wins over the one Q_IDLE takes this cycle)
            if (t_hbl) begin
                if (q_pend && q != Q_IDLE) stat_late <= 1'b1;
                q_pend <= 1'b1;
                q_pend_line <= vc;
                q_pend_draw <= vc < 9'd192 || vc == 9'd262;
            end
        end
    end
    assign vcount = vc;
    assign dma_hb_wait = hb_pend;

    // ---------------------------------------------------------------- 2D engine
    logic        out_valid, out_eng;
    logic [7:0]  out_x;
    logic [17:0] out_rgb;
    logic [7:0]  fifo_raddr;
    // PERSIST: the 2D engine keeps its VRAM block caches across lines until
    // VRAM or VRAMCNT is written (a 4-bit tile block serves eight lines)
    gpu2d #(.PERSIST(1), .OAM_CPU(OAM_CPU), .WST_RF(WST_RF), .TEX_IDXW(TEX_IDXW), .OTEX_IDXW(OTEX_IDXW), .OPFT(OPFT), .MOSAIC(MOSAIC), .CAPTURE(CAPTURE), .TAG_MLAB(TAG_MLAB), .CFL(CFL), .AMF(AMF), .THASH(THASH), .EHASH(EHASH), .CBD(CBD), .LBX(LBX), .SZR(SZR), .CBQ(CBQ), .OMQ(OMQ), .PFN(PFN), .ER(ER), .CWF(CWF), .WSPLIT(WSPLIT)) u_gpu2d (
        .clk, .rst, .vram_wr, .w_v, .w_arm7, .w_view, .w_vbl, .w_chg, .vw_v, .vw_blk,
        .st_we, .st_eng, .st_addr, .st_data,
        .pal_we, .pal_waddr(po_waddr), .pal_wdata(po_wdata), .pal_be(po_be), .pal_cq,
        .oam_cre, .oam_cra(po_waddr), .oam_cgnt, .oam_cq,
        .oam_we, .oam_waddr(po_waddr), .oam_wdata(po_wdata), .oam_be(po_be),
        .bg_start, .bg_eng, .bg_line, .bg_slot, .bg_busy, .bg_done,
        .obj_start, .obj_eng, .obj_line, .obj_slot, .obj_busy, .obj_done,
        .vr_req, .vr_blk, .vr_word, .vr_ack, .vr_rvalid, .vr_rdata,
        .cap_we, .cap_addr, .cap_data, .cap_ready,
        .l3d_raddr, .l3d_rdata, .fifo_raddr, .fifo_rdata(16'd0),
        .eng_dark, .out_valid, .out_eng, .out_x, .out_rgb,
        .stat_bg_stall(g_bg_stall), .stat_obj_stall(g_obj_stall));

    // the line being drawn, for the pixel stream
    logic [7:0] draw_line;
    always_ff @(posedge clk) if (bg_start) draw_line <= bg_line;
    assign l3d_go = bg_start && !bg_eng;
    always_ff @(posedge clk) if (l3d_go) l3d_line <= bg_line;
    assign px_valid = out_valid;
    assign px_eng   = out_eng;
    assign px_line  = draw_line;
    assign px_x     = out_x;
    assign px_rgb   = out_rgb;

    // ---------------------------------------------------------------- NDSDiag
    logic [1:0]  dg_beat;              // beat of the block being answered (4 a block)
    logic        dg_cap_line;          // a pixel was captured this line
    logic [15:0] dg_busy, dg_max, dg_held;
    always_ff @(posedge clk) begin
        if (rst) begin dg_beat <= 2'd0; dg_cap_line <= 1'b0; dg_busy <= 16'd0; dg_max <= 16'd0; dg_held <= 16'd0; end
        else begin
            if (vr_rvalid) dg_beat <= dg_beat + 2'd1;
            if (line_start) dg_cap_line <= 1'b0; else if (cap_we) dg_cap_line <= 1'b1;
            if (line_start) begin
                dg_busy <= 16'(bg_busy);
                if (dg_busy > dg_max) dg_max <= dg_busy;
                if (frame_start) begin dg_held <= dg_busy > dg_max ? dg_busy : dg_max; dg_max <= 16'd0; end
            end else if (bg_busy && dg_busy != 16'hFFFF) dg_busy <= dg_busy + 16'd1;
        end
    end
    // HURRY_AT: the BG job's clocks so far, held once they reach HURRY_AT (hurry2d asks only that; the card's 1 is
    // one flip-flop: the job was busy the clock before)
    localparam int HZW = HURRY_AT < 2 ? 1 : $clog2(HURRY_AT + 1);
    logic [HZW-1:0] hz_n;
    // hurry2d twice: it also crosses to clk_mem, and from one register the arbiter's choice -> resolver -> nds_vram res_q
    // had 2.7 ns of wire before its first cell (#4370: -0.069 ns). Same value every clock; kept apart from hurry2d
    (* preserve, dont_merge *) logic hz_a;
    assign hurry2d_a = hz_a;
    always_ff @(posedge clk) begin
        if (rst || !bg_busy) hz_n <= '0;
        else if (hz_n != HZW'(HURRY_AT)) hz_n <= hz_n + 1'b1;
`ifdef DISP_HZ_MUT
        hurry2d <= HURRY_AT != 0 && HURRY_AT < 8192 && !rst && hz_n == HZW'(HURRY_AT);     // mutant: the busy test dropped
`else
        hurry2d <= HURRY_AT != 0 && HURRY_AT < 8192 && !rst && bg_busy && hz_n == HZW'(HURRY_AT);
`endif
`ifdef DISP_HZA_MUT
        hz_a <= HURRY_AT != 0 && HURRY_AT < 8192 && !rst && hz_n == HZW'(HURRY_AT);        // mutant: the copy without the busy test
`else
        hz_a <= HURRY_AT != 0 && HURRY_AT < 8192 && !rst && bg_busy && hz_n == HZW'(HURRY_AT);
`endif
    end
    assign diag_v_start  = vr_req && vr_ack;
    assign diag_v_stop   = vr_rvalid && dg_beat == 2'd0;
    assign diag_d_ev     = {cap_we && !dg_cap_line && !line_start, diag_v_start, g_obj_stall, g_bg_stall, stat_late};
    assign diag_d_bgmax  = dg_held;
    assign diag_l2d_v    = stat_late;
    assign diag_l2d_line = q_line;
endmodule

// nds_disp's u_pr and u_rb: nds_sdp_ram's M10K (32-bit words, byte-lane writes) under port names of their own. Their
// write data takes a source and a mask chosen by the register alone, so it differs from a plain nds_sdp_ram caller's
// in the lanes we leaves out (the stored words do not); the equivalence check matches ports by name
module nds_disp_ram #(
    parameter int AW = 6
) (
    input  logic          clk,
    input  logic [3:0]    we,
    input  logic [AW-1:0] wa,
    input  logic [31:0]   wd,
    input  logic [AW-1:0] ra,
    output logic [31:0]   q
);
    (* ramstyle = "M10K" *) logic [3:0][7:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (we[0]) mem[wa][0] <= wd[7:0];
        if (we[1]) mem[wa][1] <= wd[15:8];
        if (we[2]) mem[wa][2] <= wd[23:16];
        if (we[3]) mem[wa][3] <= wd[31:24];
        q <= mem[ra];
    end
endmodule
