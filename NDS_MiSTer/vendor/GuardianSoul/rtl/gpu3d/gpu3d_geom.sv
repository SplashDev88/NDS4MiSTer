// NDS geometry engine (docs/geometry-engine.md): the GX FIFO, GXSTAT and
// melonDS's command timing (gpu3d_gxfront), the microcoded datapath that
// runs the commands (gpu3d_gxeng) and the polygon sort at the swap
// (gpu3d_gxsort). Bit-exact against melonDS's GPU3D.cpp.
//
// Register port, 0x4000400..0x40007FF (word address bits 9:2):
//   writes: 0x400-0x43F packed commands, 0x440-0x5CB command ports (32-bit
//           only), 0x600 GXSTAT, 0x610 DISP_1DOT_DEPTH. A write holds io_wait
//           while the GX FIFO is full (melonDS's stall).
//   reads:  0x600 GXSTAT, 0x604 polygon/vertex counts, 0x620-0x62C
//           POS_TEST, 0x630/0x634 VEC_TEST, 0x640-0x67C clip matrix,
//           0x680-0x6A0 vector matrix. Data and io_ack the cycle after the
//           request, or later for the register-file reads (which wait for
//           the engine to run every entry the timing model has executed).
// Polygon records leave in submission order (po_*: a header beat, then the
// vertex beats, gpu3d_raster's ps_* layout); at the swap the render order
// follows as (position, polygon index) pairs (so_*).
module gpu3d_geom #(
    parameter int EAW = 9,             // gpu3d_gxfront EAW: the GX entry RAM's address bits
    parameter bit GAT_FE = 1'b0,       // gpu3d_gxfront GAT_FE (core_top_ds RAM_MOVE 4)
    parameter bit SMALL = 1'b1,        // see gpu3d_gxeng
    parameter bit DS_STRIPCLIP = 1'b1, // see gpu3d_gxeng (0 from the plan-next section 18 relax to geo8)
    parameter bit DS_FARREJ = 1'b1,    // see gpu3d_gxeng
    parameter bit DS_CLIPRED = 1'b1,   // see gpu3d_gxeng
    parameter bit GX_CHEAP = 1'b1,     // gpu3d_gxfront CHEAP: GX cheap timing (2026-10-25); 0: melonDS's timing
    parameter bit DIV_R4 = 1'b1,       // gpu3d_gxeng: the divider two quotient bits per clock (#576/#577: +22 ALMs)
    parameter bit RF_PUMP = 1'b0,      // gpu3d_gxeng: one register-file copy, using clk_2x
    parameter bit RF_W2 = 1'b0,        // gpu3d_gxeng (RF_PUMP, SPLIT): the front's vertex words on a second write
    parameter bit DIV_P2X = 1'b1,      // gpu3d_gxeng: those two bits from one subtractor on clk_2x (gpu3d_gxdiv P2X; clk_2x must run)
    parameter bit USORT = 1'b1,        // see gpu3d_gxeng: 1 sorts in the engine's microcode, no gpu3d_gxsort
    parameter bit LUNIT = 1'b0,        // see gpu3d_gxeng: 1 adds the lighting unit gpu3d_gxlight (with USORT)
    parameter int VFIN = 0,            // see gpu3d_gxeng: 1 adds the vertex-finish unit gpu3d_gxvfin (with LUNIT), 2 its lite form
    parameter bit FF = 1'b0,           // see gpu3d_gxeng: the geometry redesign (with USORT, without LUNIT and VFIN)
    parameter bit FF_VTX = 1'b0,       // see gpu3d_gxeng (with FF)
    parameter bit FU_SHDIV = 1'b0,     // see gpu3d_gxeng (GX_PAR 3)
    parameter bit FU_ZSH = 1'b0,       // see gpu3d_gxeng (GX_PAR 3)
    parameter bit FU_XY1 = 1'b0,       // see gpu3d_gxeng (with FU_ZSH)
    parameter bit FU_BG = 1'b0,        // see gpu3d_gxeng (GX_PAR 3): the finish unit's phase 1 in the background
    parameter bit MS = 1'b0,           // see gpu3d_gxeng (GX_PAR 3): the clip-matrix rebuild on the vector MAC
    parameter bit SPLIT = 1'b0,        // see gpu3d_gxeng (GX_PAR 3): the hardwired vertex front
    parameter bit PU_CM = 1'b1,        // see gpu3d_gxeng (SPLIT with MS): the commit in the polygon unit
    parameter bit BEGF = 1'b0,         // see gpu3d_gxeng (SPLIT with PU_CM): BEGIN between separate-polygon lists in the front
    parameter bit FBS = 1'b0,          // see gpu3d_gxeng (VFU, FU_BG, SPLIT with PU_CM): the finish unit's words in its beat store alone
    parameter bit LFU = 1'b0,          // see gpu3d_gxeng (FBS with EPV): the finish unit with a vertex store of its own (gpu3d_gxfin)
    parameter bit FDIV = 1'b0,         // see gpu3d_gxeng (LFU): the engine's divisions on that unit's rows
    parameter bit FWT = 1'b0,          // see gpu3d_gxeng: the front's word register without its late enable; the same clocks
    parameter bit HC0R = 1'b0,         // see gpu3d_gxeng: no vertex in transform, in a register; the same clocks
    parameter bit VPE = 1'b0,          // see gpu3d_gxeng: VTX_16's first word loads while the count is 0; the same clocks
    parameter bit CWR = 1'b0,          // the divider's busy flag -> the clip unit's next write, one cell (gpu3d_gxclip1 CWR); the same clocks
    parameter bit PWS = 1'b0,          // which word the first write takes, without whether it goes (gpu3d_gxeng PWS); the same clocks
    parameter bit APA = 1'b0,          // POLYGON_ATTR's bits while it is the head (gpu3d_gxeng APA); the same clocks
    parameter bit CWN = 1'b0,          // see gpu3d_gxclip1: the next clock's write without the outcodes; the same clocks
    parameter bit LTM = 1'b0,          // see gpu3d_gxlight3: two shorter waits; the same clocks
    parameter bit LFP = 1'b0,          // see gpu3d_gxeng: the lighting unit's start from the front's own waits; the same clocks
    parameter bit C0R = 1'b0,          // see gpu3d_gxeng: a chain's first step in a register; the same clocks
    parameter bit RFA2 = 1'b0,         // see gpu3d_gxeng: the register file's port A select and address twice; the same clocks
    parameter bit LHLD = 1'b0,         // see gpu3d_gxeng (LFU): the front waits for that unit from the second job behind its records on
    parameter bit M32 = 1'b0,          // see gpu3d_gxeng (the whole engine): the matrix products on lanes of 32-bit words
    parameter bit CUL1 = 1'b0,         // see gpu3d_gxeng (CULU, TG3): the cull unit on one multiplier (gpu3d_gxcull1)
    parameter bit NALU = 1'b0,         // see gpu3d_gxeng (M32, CUL1): the microcode's ALU of 17 bits (gpu3d_gxrom_up3my)
    parameter bit DSA = 1'b0,          // see gpu3d_gxeng (NALU): the lanes' sums down a chain of DSP blocks (gpu3d_lchain, gpu3d_gxrom_up3mz)
    parameter bit LPIPE = 1'b0,        // see gpu3d_gxeng (LU2X): NORMALs and their lights overlapped in the lighting unit (gpu3d_gxlight3)
    parameter bit LSTATE = 1'b0,      // the light and material commands from the front to the lighting unit (gpu3d_gxeng LSTATE)
    parameter bit MXF = 1'b0,      // matrix commands and clip-matrix rebuilds before the queued polygon jobs (gpu3d_gxeng MXF)
    parameter bit BEGS = 1'b0,      // a strip's BEGIN, and the one after a strip, from the front too (gpu3d_gxeng BEGS; needs BEGF)
    parameter bit VMM = 1'b0,      // matrix products on the vector lanes, in place, and mode 2's copies in pairs (gpu3d_gxeng VMM; needs FBS)
    parameter bit CLU = 1'b0,      // the clip in a unit of its own (gpu3d_gxclip, gpu3d_gxrom_up3ml)
    parameter bit CLU1 = 1'b0,     // CLU: the clip unit in less room (gpu3d_gxclip1)
    parameter bit LVO = 1'b0,      // LSTATE: LIGHT_VECTORs overlapped, 12 clocks each for 20 (gpu3d_gxlight3 LVO)
    parameter bit SRCH1 = 1'b0,    // gpu3d_gxfront SRCH1
    parameter bit TXW = 1'b0,      // a TEXIMAGE_PARAM token writes three words, not five: 4 clocks for 6
    parameter bit MTF = 1'b0,      // MPC, LFU: a matrix command and the polygon behind it 9 to 12 clocks shorter: the finish unit's key goes before the collected parameters
    parameter bit DSCOST = 1'b0,     // gpu3d_gxfront: the front's matrix command and test costs as the DS's, by matrix mode (R205, R206), not mode 2's in every mode
    parameter bit DSCNT = 1'b0,      // RAM_COUNT past the RAMs and the overflow flag at the 2,048th polygon, as the DS (R218)
    parameter bit CULU = 1'b0,      // the polygons' facing from a unit of its own, beside the microcode (gpu3d_gxcull, gpu3d_gxrom_up3mu; needs CLU)
    parameter bit TG3 = 1'b0,      // texture coordinates from the vertex (mode 3) by the front as well (needs TGN and CULU)
    parameter bit TGN = 1'b0,      // texture coordinates from the normal (mode 2) by the front's TEXCOORD sequence, not the microcode (needs CMX, FF_TC1)
    parameter bit MXH = 1'b0,      // the polygon jobs also wait while a matrix command runs, so that the clip-matrix rebuild goes first and the job runs beside the vertex (needs MXF)
    parameter bit MPC = 1'b0,      // the front collects a matrix command's parameters but the last, beside the last vertex's transform and the polygon jobs (needs MXF)
    parameter bit BSYE = 1'b0,      // GXSTAT busy also while the engine still works on entries the timing model has charged for (I18)
    parameter bit PFM = 1'b0,       // gpu3d_gxeng PFM
    parameter bit TSP = 1'b0,       // gpu3d_gxeng TSP
    parameter bit TSP3 = 1'b0,          // gpu3d_gxfin TSP3: timing only
    parameter bit TSP2 = 1'b0,          // gpu3d_gxeng TSP2: timing only
    parameter bit EPV = 1'b0,          // see gpu3d_gxeng (VFU, SPLIT): the finish unit's phase 0 per vertex, early (prototype)
    parameter bit FF_TC1 = 1'b0,       // see gpu3d_gxeng (with FF)
    parameter int GX_PAR = 0,          // see gpu3d_gxeng PAR: the number of GX_PAR steps, cumulative (docs/geometry-engine-par.md); with FF
    parameter bit ENG_M10K = 1'b1,     // gpu3d_gxeng VC_M10K, STK_M10K, VOC_M10K: its three MLAB tables in M10K (+3 blocks, -4 MLAB LABs)
    parameter bit ENG_TM10K = ENG_M10K,   // ... the VC and VOC tables alone (0: MLAB, -2 M10K; STK_M10K stays with ENG_M10K: gpu3d_gxeng's DICT needs it)
    parameter bit GX_PRE = 1'b0,       // 1: io_wpre is gpu3d_gxpre(io_wdata), registered with it (nds_gpu3d); 0: decoded here
    parameter bit SPILL = 1'b0,        // see gpu3d_gxfront: entries beyond the on-chip 512 spill to SDRAM (sp_* ports)
    parameter int SP_ON = 512,         // see gpu3d_gxfront (tests: fewer, to spill often)
    parameter bit SP_LEAN = 1'b0,     // gpu3d_gxfront SP_LEAN (the spill's decisions from two counters)
    parameter bit GATH16 = 1'b0,       // see gpu3d_gxfront
    parameter int SP_AW = 12,          // see gpu3d_gxfront
    parameter bit SP_SIM = 1'b0        // tests (tb_geom): a behavioural SDRAM on the sp_* ports, with varying latency
) (
    input  logic [6:0]  ss_gxpage,
    input  logic         clk,
    input  logic         clk_2x,        // DIV_P2X: 2 x clk, rising with it
    input  logic         rst,
    input  logic         tick,          // ends a 33.51 MHz system cycle
    input  logic         geom_en,       // POWCNT1 bit 3
    input  logic         vblank,        // GPU3D::VBlank
    // register port
    input  logic         io_req,
    input  logic         io_we,
    input  logic [3:0]   io_be,
    input  logic [9:2]   io_addr,
    input  logic [31:0]  io_wdata,
    input  logic [20:0]  io_wpre,       // GX_PRE: gpu3d_gxpre(io_wdata), registered with it
    output logic [31:0]  io_rdata,
    output logic         io_ack,
    output logic         io_wait,
    output logic         io_wngo,        // gpu3d_gxfront wr_ngo
    output logic [2:0]   io_wents,       // gpu3d_gxfront wr_ents
    // to the system
    output logic         irq_gxfifo,    // GX FIFO IRQ condition
    output logic         dma_gx_low,    // FIFO under half full (DMA mode 7)
    output logic         gx_stall,      // a write waits for FIFO space (CPU and DMA stall)
    output logic         ovf_set,       // DISP3DCNT bit 13 (polygon/vertex RAM overflow)
    // polygon records
    output logic         po_valid,
    input  logic         po_ready,
    input  logic         s_draw,        // the store draws a frame from its on-chip lists (a late swap waits)
    output logic         po_type,
    output logic [127:0] po_data,
    output logic [10:0]  po_index,
    output logic         po_wv,         // po_data's words as they are written (see gpu3d_gxeng)
    output logic [1:0]   po_wk,
    output logic [31:0]  po_wd,
    // render order at a swap
    output logic         so_we,
    output logic [10:0]  so_pos,
    output logic [10:0]  so_idx,
    output logic         so_done,
    output logic [11:0]  so_count,
    output logic         sw_busy,       // a swap taken at a VBlank that the engine has not reached, or its sort output not ended
    output logic         sw_take,       // the model takes a swap at this VBlank (the DS's own: the engine may sort it later)
    // test bench
    output logic         dbg_stall,
    output logic         dbg_apply,
    output logic [10:0]  dbg_upc,
    output logic         dbg_flush,
    output logic         dbg_idle,
    output logic [31:0]  dbg_gxstat,
    output logic [11:0]  dbg_npoly,
    output logic [12:0]  dbg_nvert,
    output logic [11:0]  dbg_ncp,       // RAM_COUNT's (gpu3d_gxeng DSCNT)
    output logic [12:0]  dbg_ncv,
    // diagnostics (docs/diag.md): {model executes an entry, GX write stall with the DS FIFO not full
    // (the engine behind), with it full}, entry-RAM entries in use
    output logic [2:0]   diag_ev,
    output logic [12:0]  diag_used,
    output logic         dbg_eq_bad,    // GEOM_EQ: the reference front disagrees
    // SPILL: the GX entry spill's SDRAM ports (nds_gpu3d shares the 3D line ring's)
    output logic         sp_wreq,
    output logic [23:0]  sp_waddr,
    output logic [31:0]  sp_wdata,
    input  logic         sp_wack,
    input  logic         sp_wdrained,
    output logic         sp_rreq,
    output logic [23:0]  sp_raddr,
    input  logic         sp_rack,
    input  logic         sp_rvalid,
    input  logic [31:0]  sp_rdata
);
    // ---- front
    logic [3:0]  tpend;
    logic [EAW-1:0] e_addr, mx, dp;
    logic        dg_full, dg_exec;    // diagnostics from the front
    logic [39:0] e_data;
    logic        oc_valid, oc_rej, oc_quad, flush_req, test_exec;
    logic [31:0] gxstat;
    logic [23:0] zerodot;
    logic        zdw;
    wire         wr_req = io_req && io_we;
    // the front's packed-word decode of a new word (its PRE input): from the caller's register (GX_PRE),
    // or here (the test bench), the same either way
    logic [20:0] wr_pre;
    generate if (GX_PRE) begin : g_wpre
        assign wr_pre = io_wpre;
    end else begin : g_wpred
        gpu3d_gxpre u_pre (.d(io_wdata), .pre(wr_pre));
    end endgenerate
    logic        e_avail, e_pop, e_more;
    logic        f_wack, f_rack, f_rvalid, f_wdrained;
    logic [31:0] f_rdata;
    gpu3d_gxfront #(.EAW(EAW), .SRCH1(SRCH1), .GAT_FE(GAT_FE), .CHEAP(GX_CHEAP), .DSCOST(DSCOST), .PRE(1'b1), .SPILL(SPILL), .SP_ON(SP_ON), .GATH16(GATH16), .SP_LEAN(SP_LEAN), .SP_AW(SP_AW)) u_front (
        .clk, .rst, .tick, .geom_en, .vblank,
        .wr_req, .wr_be(io_be), .wr_addr(io_addr), .wr_data(io_wdata), .wr_pre, .wr_wait(io_wait), .wr_ngo(io_wngo), .wr_ents(io_wents),
        .gxstat, .zerodot, .zdw, .flush_req, .irq(irq_gxfifo), .dma_low(dma_gx_low), .gx_stall,
        .e_addr, .e_data, .mx, .dp,
        .oc_valid, .oc_rej, .oc_quad, .test_exec,
        .dbg_stall, .dbg_apply, .dg_full(dg_full), .dg_used(diag_used), .dg_exec(dg_exec),
        .e_avail, .e_pop, .e_more, .sp_wreq, .sp_waddr, .sp_wdata, .sp_wack(f_wack), .sp_wdrained(f_wdrained), .sp_rreq, .sp_raddr,
        .sp_rack(f_rack), .sp_rvalid(f_rvalid), .sp_rdata(f_rdata));
    generate if (SP_SIM) begin : g_spsim
        // a behavioural SDRAM for tb_geom: a write word acked after 1-4 clocks, a block read acked after 2-9
        // clocks, then its 8 words with gaps (LFSR). As the Pocket's write chain, an acked word reaches the
        // SDRAM later (a 64-word queue drained one word in 8 clocks on average): a read before f_wdrained returns the old data.
        logic [31:0] sm [0:65535];
        logic [47:0] wq [0:63];
        logic [5:0]  wqh, wqt;
        logic [6:0]  wqn;
        assign f_wdrained = wqn == '0 && !f_wack;
        logic [15:0] lf;
        logic [3:0]  wcnt, rcnt;
        logic [2:0]  rk;
        logic        rbusy;
        logic [23:0] ra;
        always_ff @(posedge clk) begin
            lf <= rst ? 16'hACE1 : {lf[14:0], lf[15] ^ lf[13] ^ lf[12] ^ lf[10]};
            f_wack <= 1'b0; f_rack <= 1'b0; f_rvalid <= 1'b0;
            if (rst) begin wcnt <= '0; rcnt <= '0; rbusy <= 1'b0; wqh <= '0; wqt <= '0; wqn <= '0; end
            else begin
                if (wqn != '0 && lf[8:6] == '0) begin sm[wq[wqh][47:32]] <= wq[wqh][31:0]; wqh <= wqh + 6'd1; end
                wqn <= wqn + 7'(f_wack) - 7'(wqn != '0 && lf[8:6] == '0);
                if (sp_wreq && !f_wack && wqn < 7'd63) begin
                    if (wcnt == '0) wcnt <= 4'(lf[1:0]) + 4'd1;
                    else if (wcnt == 4'd1) begin f_wack <= 1'b1; wq[wqt] <= {sp_waddr[15:0], sp_wdata}; wqt <= wqt + 6'd1; wcnt <= '0; end
                    else wcnt <= wcnt - 4'd1;
                end
                if (sp_rreq && !rbusy && !f_rack) begin
                    if (rcnt == '0) rcnt <= 4'(lf[4:2]) + 4'd2;
                    else if (rcnt == 4'd1) begin f_rack <= 1'b1; rbusy <= 1'b1; ra <= sp_raddr; rk <= '0; rcnt <= '0; end
                    else rcnt <= rcnt - 4'd1;
                end
                if (rbusy && lf[5]) begin
                    f_rvalid <= 1'b1; f_rdata <= sm[ra[15:0] + 16'(rk)]; rk <= rk + 3'd1;
                    if (rk == 3'd7) rbusy <= 1'b0;
                end
            end
        end
    end else begin : g_spext
        assign f_wdrained = sp_wdrained;
        assign f_wack = sp_wack; assign f_rack = sp_rack; assign f_rvalid = sp_rvalid; assign f_rdata = sp_rdata;
    end endgenerate

`ifdef GEOM_EQ
    // equivalence check (simulation only): the front of nds-fit #67 on the same inputs
    logic [31:0] r_gxstat;
    logic [23:0] r_zerodot;
    logic [39:0] r_e_data;
    logic [8:0]  r_mx, r_spa;
    logic        r_wait, r_flush, r_irq, r_dlow, r_stall, r_spc, r_oc, r_te, r_ds, r_da;
    gpu3d_gxfront_ref u_fref (
        .clk, .rst, .tick, .geom_en, .vblank,
        .wr_req, .wr_be(io_be), .wr_addr(io_addr), .wr_data(io_wdata), .wr_wait(r_wait),
        .gxstat(r_gxstat), .zerodot(r_zerodot), .zdw(), .flush_req(r_flush), .irq(r_irq), .dma_low(r_dlow), .gx_stall(r_stall),
        .e_addr, .e_data(r_e_data), .mx(r_mx), .dp, .sp_clr(r_spc), .sp_clr_at(r_spa),
        .oc_valid, .oc_rej, .oc_quad, .test_exec(r_te),
        .dbg_stall(r_ds), .dbg_apply(r_da));
    // the reference front stores the raw command byte; this front stores its dispatch code
    wire  [39:0] r_e_code = {gpu3d_gxu_pkg::gx_ecode(r_e_data[39:32]), r_e_data[31:0]};
    // GXSTAT bits the relax (docs/plan-next.md section 18) reads as 0 and the reference front still has
    localparam logic [31:0] EQ_RELAX = 32'h0000_4000;
    assign dbg_eq_bad = (r_gxstat & ~EQ_RELAX) != (gxstat & ~EQ_RELAX) || r_zerodot != zerodot || r_e_code != e_data || r_mx != mx ||
                        r_wait != io_wait || r_flush != flush_req || r_irq != irq_gxfifo || r_dlow != dma_gx_low ||
                        r_stall != gx_stall || r_te != test_exec || r_ds != dbg_stall;
`else
    assign dbg_eq_bad = 1'b0;
`endif

    // ---- swap: VBlank with a flush pending, until the engine has swapped
    // swaps the model has taken at a VBlank and the engine has not yet done: counted, since the model can
    // run up to 511 entries ahead of the engine (GX_CHEAP) and so past a second SWAP and VBlank
    // swap_n counts to its real bound instead of saturating: every taken swap's SWAP_BUFFERS entry is one the model
    // executed and the engine has not finished, so at most the entries the engine trails (on chip 512, SPILL's ring
    // 2^SP_AW more) plus the one it waits on at SWAPGO. A 4-bit counter saturated at 15 and dropped the take: the
    // engine then waited a VBlank for a take that never came, once per lost take (a slow engine with short lists)
    localparam int SNW = $clog2((SPILL ? (1 << SP_AW) : 0) + 512 + 2);
    logic swap_go, swap_ack;
`ifdef GEOM_SWAPN_MUT
    logic [3:0] swap_n;                                        // (mutant: the old saturating counter)
`else
    logic [SNW-1:0] swap_n;
`endif
    wire  swap_in_v = vblank && geom_en && flush_req;
    assign sw_take = swap_in_v;
    wire  swap_in;
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    // +swaplate=N (tests): a swap taken at the VBlank reaches the engine N clocks later, so its sort output
    // can fall into the next frame's drawing (the late-swap case: the engine waits on SDRAW)
    int sl_n = 0, sl_t = -1;
    initial if (!$value$plusargs("swaplate=%d", sl_n)) sl_n = 0;
    always_ff @(posedge clk)
        if (rst) sl_t <= -1;
        else if (swap_in_v && sl_n > 0) sl_t <= sl_n;
        else if (sl_t >= 0) sl_t <= sl_t - 1;
    assign swap_in = sl_n > 0 ? sl_t == 0 : swap_in_v;
    // synthesis translate_on
`else
    assign swap_in = swap_in_v;
`endif
    always_ff @(posedge clk) begin
        if (rst) swap_n <= '0;
`ifdef GEOM_SWAPN_MUT
        else swap_n <= swap_n + ((swap_in && swap_n != 4'd15) ? 4'd1 : 4'd0) - (swap_ack ? 4'd1 : 4'd0);
`elsif GEOM_SWCNT_MUT
        else swap_n <= swap_n + {{(SNW - 1){swap_ack}}, swap_in ^ swap_ack};             // (mutant: a take and an ack at once count -2)
`else
        // (+1, 0 or -1 as one addend: {-1 when only acked, the parity}, so one carry chain, not an add then a subtract)
        else swap_n <= swap_n + {{(SNW - 1){swap_ack && !swap_in}}, swap_in ^ swap_ack};
`endif
    end
    assign swap_go = swap_n != '0;
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst) begin
        if (swap_in && !swap_ack && &swap_n) $error("gpu3d_geom: swap_n wraps (%0d swaps owed)", swap_n);
        if (swap_ack && swap_n == '0) $error("gpu3d_geom: a swap acknowledged with none taken");
    end
    // synthesis translate_on
`endif
    // sw_busy: from the VBlank that takes a swap until its sort output ends (swap_ack starts the engine's swap:
    // its prefix sums, the late-swap wait, the walk); nds_gpu3d holds the frame start for it
    logic sw_sort;
    always_ff @(posedge clk) sw_sort <= !rst && (swap_ack || (sw_sort && !so_done));
    assign sw_busy = swap_go || sw_sort;

    // ---- engine
    logic        boxres, test_done, mrd_req, mrd_ack, mrd_cap;
    logic [31:0]  tst_q;                 // GX_PAR TEST: the engine's result word at tst_ra (an M10K: the clock after the address)
    logic [2:0]   tst_ra;
    localparam bit PTEST = FF && GX_PAR >= 2;   // GX_PAR TEST: POS/VEC_TEST reads from the engine's shadow, once tpend is 0
    wire [9:0] ra = {io_addr, 2'b00};
    logic [4:0]  mrd_sel;
    // save states: 0x640-0x67F reads register-file word POSTEST + {ss_gxpage, word} - 25 (mod 2048): the microcode's path for
    // the test results, whose index is 11 bits
    wire  [10:0] mrd_selx = ss_gxpage != 7'd0 ? {ss_gxpage, ra[5:2]} : {6'd0, mrd_sel};
    logic [31:0] mrd_data;
    logic [11:0] npoly;
    logic [12:0] nvert;
    logic [11:0] ncp;                  // RAM_COUNT's
    logic [12:0] ncv;
    logic        ks_we, sort_go, sort_manual, sort_busy;
    logic [10:0] ks_idx;
    logic [16:0] ks_key;
    logic [11:0] sort_n;
    logic        e_so_we, e_so_done;
    logic [10:0] e_so_pos, e_so_idx;
    gpu3d_gxeng #(.EAW(EAW), .FWT(FWT), .RFA2(RFA2), .LFP(LFP), .C0R(C0R), .HC0R(HC0R), .VPE(VPE), .LTM(LTM), .CWN(CWN), .CWR(CWR), .PWS(PWS), .APA(APA), .DSA(DSA), .LHLD(LHLD), .CUL1(CUL1), .NALU(NALU), .CLU1(CLU1), .LVO(LVO), .TXW(TXW), .MTF(MTF), .M32(M32), .SMALL(SMALL), .DIV_R4(DIV_R4), .DIV_P2X(DIV_P2X), .RF_PUMP(RF_PUMP), .RF_W2(RF_W2), .DS_STRIPCLIP(DS_STRIPCLIP), .DS_FARREJ(DS_FARREJ), .DS_CLIPRED(DS_CLIPRED), .USORT(USORT), .LUNIT(LUNIT), .VFIN(VFIN), .FF(FF), .FF_VTX(FF_VTX), .FF_TC1(FF_TC1), .FU_SHDIV(FU_SHDIV), .FU_ZSH(FU_ZSH), .FU_XY1(FU_XY1), .FU_BG(FU_BG), .MS(MS), .PU_CM(PU_CM), .BEGF(BEGF), .EPV(EPV), .FBS(FBS), .LFU(LFU), .FDIV(FDIV), .LPIPE(LPIPE), .LSTATE(LSTATE), .MXF(MXF), .BEGS(BEGS), .VMM(VMM), .CLU(CLU), .DSCNT(DSCNT), .CULU(CULU), .TGN(TGN), .TG3(TG3), .MXH(MXH), .MPC(MPC), .PFM(PFM), .TSP(TSP), .TSP2(TSP2), .TSP3(TSP3), .SPLIT(SPLIT), .PAR(GX_PAR),
                  .VC_M10K(ENG_TM10K), .STK_M10K(ENG_M10K), .VOC_M10K(ENG_TM10K)) u_eng (
        .clk, .clk_2x, .rst, .e_addr, .e_data, .mx, .e_avail, .e_pop, .e_more, .dp, .zerodot, .zdw,
        .swap_go, .swap_ack, .oc_valid, .oc_rej, .oc_quad,
        .boxres, .test_done, .npoly, .nvert, .ncp, .ncv, .ovf_set,
        .mrd_req, .mrd_sel(mrd_selx), .mrd_ack, .mrd_data, .mrd_cap, .tst_ra, .tst_q,
        .po_valid, .po_ready, .s_draw, .po_type, .po_data, .po_index, .po_wv, .po_wk, .po_wd,
        .ks_we, .ks_idx, .ks_key, .sort_go, .sort_manual, .sort_n, .sort_busy,
        .so_we(e_so_we), .so_pos(e_so_pos), .so_idx(e_so_idx), .so_done(e_so_done),
        .dbg_upc, .idle(dbg_idle));

    // ---- sort
    generate if (USORT) begin : g_usort
        assign sort_busy = 1'b0;
        assign {so_we, so_pos, so_idx, so_done} = {e_so_we, e_so_pos, e_so_idx, e_so_done};
    end else begin : g_sort
        gpu3d_gxsort u_sort (
            .clk, .rst, .ks_we, .ks_idx, .ks_key, .go(sort_go), .manual(sort_manual), .n(sort_n),
            .busy(sort_busy), .so_we, .so_pos, .so_idx, .so_done);
    end endgenerate
    always_ff @(posedge clk) if (sort_go) so_count <= sort_n;

    assign dbg_flush = flush_req;
    assign diag_ev = {dg_exec, gx_stall && !dg_full, gx_stall && dg_full};
    assign dbg_npoly = npoly;
    assign dbg_nvert = nvert;
    assign dbg_ncp = ncp;
    assign dbg_ncv = ncv;
    // BSYE: GXSTAT busy also while the engine has work the model has already charged for (R408, I18: a program that waits for busy
    // to clear then reads the counts and matrices of a finished list). The model's busy a clock and two later covers the clocks
    // between its last entry and the engine's idle seeing it. A SWAP waiting for VBlank is idle here; there the model is busy.
    // From the VBlank that takes a swap (swq) the engine's sort, and what it still owes of the list before, do not show: on the DS
    // busy ends a fixed time after that VBlank, whatever the list held (R205; gxtime swap_poly: 0 to 2,000 triangles the same), and a
    // game's VBlank handler that finds it set takes the frame for not finished (Golden Sun's title, two screens by capture). It shows
    // again with the first entry the model runs after the VBlank, or once the engine has been idle
    logic eng_bsy;
    generate if (BSYE) begin : g_bsye
        logic [1:0] mb;
        logic       ei, swq;
`ifdef GXGEOM_SWQ2_MUT
        wire swq_x = 1'b0;                                  // (mutant: a list behind the VBlank not shown until the sort ends)
`else
        wire swq_x = dg_exec;
`endif
`ifdef GXGEOM_SWQ_MUT
        wire swq_n = 1'b0;                                  // (mutant: the sort shows as busy, as in ndsplay068)
`else
        wire swq_n = swap_in_v || swq && !swq_x && (sw_busy || !dbg_idle);
`endif
        always_ff @(posedge clk) begin mb <= rst ? 2'd0 : {mb[0], gxstat[27]}; ei <= !rst && !dbg_idle; swq <= !rst && swq_n; end
`ifdef GXGEOM_BSYE_MUT
        assign eng_bsy = ei && !swq && mb != 2'd0;          // (mutant: the engine's work forgotten two clocks after the model's)
`else
        assign eng_bsy = ei && !swq || mb != 2'd0;
`endif
`ifndef SYNTHESIS
        // synthesis translate_off
        logic ei1;
        always_ff @(posedge clk) begin
            ei1 <= ei;
            if (!rst && !dbg_idle && ei && ei1 && !swq && !dbg_gxstat[27]) $error("gpu3d_geom BSYE: GXSTAT idle while the engine works");
        end
        // synthesis translate_on
`endif
    end else assign eng_bsy = 1'b0;
    endgenerate
    assign dbg_gxstat = {gxstat[31:28], gxstat[27] || eng_bsy, gxstat[26:2], boxres, gxstat[0] || tpend != 4'd0};

    // ---- tests in flight: from the model's execution to the engine's result
    always_ff @(posedge clk) begin
        if (rst) tpend <= 4'd0;
        else tpend <= tpend + {{3{test_done && !test_exec}}, test_exec ^ test_done};   // (+1, 0 or -1 as one addend)
    end

`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // +gxmon: per frame (VBlank to VBlank), clocks of: the CPU's GX write stall because the DS's 256-entry
    // FIFO is full (as on the DS), because the entry RAM is full while the DS's FIFO isn't (the engine
    // behind: backpressure the DS doesn't have); the engine idle; the engine held by the store (po_ready)
    bit gm_on;
    initial gm_on = $test$plusargs("gxmon");
    longint gm_ds, gm_eng, gm_idle, gm_po, gm_cy;
    int gm_used;
    always_ff @(posedge clk) if (gm_on && !rst) begin
        gm_cy <= gm_cy + 1;
        if (gx_stall && u_front.f == 9'd256) gm_ds <= gm_ds + 1;
        if (gx_stall && u_front.f != 9'd256) gm_eng <= gm_eng + 1;
        if (dbg_idle) gm_idle <= gm_idle + 1;
        if (po_valid && !po_ready) gm_po <= gm_po + 1;
        if (int'(u_front.used) > gm_used) gm_used <= int'(u_front.used);
        if (vblank) begin
            $display("gxmon: stall ds %0d engine %0d | engine idle %0d store-held %0d | entries max %0d | of %0d",
                     gm_ds, gm_eng, gm_idle, gm_po, gm_used, gm_cy);
            gm_ds <= 0; gm_eng <= 0; gm_idle <= 0; gm_po <= 0; gm_used <= 0; gm_cy <= 0;
        end
    end
`endif
    // ---- reads
    wire       rd_req = io_req && !io_we;
    logic      mrd_pend;
    always_comb begin
        if (ra >= 10'h240 && ra < 10'h280)      mrd_sel = 5'(ra[5:2]);              // clip matrix
        else if (ra >= 10'h280 && ra < 10'h2A4) mrd_sel = 5'd16 + 5'(ra[5:2]);      // vector matrix
        else if (ra >= 10'h220 && ra < 10'h230) mrd_sel = 5'd25 + 5'(ra[3:2]);      // POS_TEST
        else                                    mrd_sel = 5'd29 + 5'(ra[2]);         // VEC_TEST
    end
    wire is_mrd = ra >= 10'h220 && ra < 10'h2A4 && !(ra >= 10'h238 && ra < 10'h240);
    logic      mrd_tst;                 // PTEST: the pending read is a test result's
    assign mrd_req = mrd_pend && !(PTEST && mrd_tst);
    assign tst_ra  = 3'(mrd_sel - 5'd25);
`ifndef SYNTHESIS
    // synthesis translate_off
    // a3: the word taken from the engine's MLAB equals the 192-bit shadow it replaced (gpu3d_gxeng g_tres)
    generate if (PTEST) begin : g_tchk
        int tst_n = 0;
        always_ff @(posedge clk)
            if (!rst && mrd_pend && mrd_tst && tpend == 4'd0) begin
                tst_n <= tst_n + 1;
                if (tst_q != u_eng.g_tres.tst_old) $error("gpu3d_geom a3: test word %0d %08x, registers %08x", tst_ra, tst_q, u_eng.g_tres.tst_old);
            end
        final if (tst_n != 0) $display("gpu3d_geom a3: %0d test-result reads checked", tst_n);
    end endgenerate
    // synthesis translate_on
`endif
    always_ff @(posedge clk) begin
        io_ack <= 1'b0;
        if (rst) mrd_pend <= 1'b0;
        else if (mrd_pend && PTEST && mrd_tst) begin
            if (tpend == 4'd0) begin
                io_rdata <= tst_q;
                mrd_pend <= 1'b0; io_ack <= 1'b1;
            end
        end else if (mrd_pend) begin
            if (mrd_cap) io_rdata <= mrd_data;      // the engine's result, a clock before its ack
            if (mrd_ack) begin mrd_pend <= 1'b0; io_ack <= 1'b1; end
        end else if (rd_req) begin
            if (geom_en && is_mrd) begin mrd_pend <= 1'b1; mrd_tst <= mrd_sel >= 5'd25 && ss_gxpage == 7'd0; end
            else begin
                io_ack <= 1'b1;
                case (ra)
                    10'h200: io_rdata <= {gxstat[31:28], gxstat[27] || eng_bsy, gxstat[26:2], boxres, gxstat[0] || tpend != 4'd0};
                    10'h204: io_rdata <= {3'd0, ncv, 4'd0, ncp};
                    default: io_rdata <= 32'd0;
                endcase
            end
        end else if (io_req && io_we && !io_wait) io_ack <= 1'b1;
    end
`ifdef GX_A123_EQ
    // synthesis translate_off
    // a1-a3 lockstep against the steps before (sim/gpu3d/a123_eq; docs/gx-area-map.md)
    `include "lock.svh"
    // synthesis translate_on
`endif
endmodule
