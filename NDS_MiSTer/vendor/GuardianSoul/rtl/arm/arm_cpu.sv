// The two DS CPUs: the shared pipeline (arm_core) with the ARM9's memory
// system (arm9_mem: CP15, MPU, TCMs, caches) on context 0. The ARM7's
// fetch and data ports (context 1) are passed through with the core's
// timing: request in F / E3, answer (data, ready) in F2 / WB.
module arm_cpu import arm_pkg::*; #(
  parameter logic [31:0] RESET_CTRL9 = 32'h0000_0078,
  parameter              RF_STYLE    = "M10K",
  // ARM9 cache ways (arm9_mem WAYS): 2, the cheaper caches the DS build uses
  // for the fit (2026-10-24); 4 is the ARM946E-S and stays tested
  parameter int          ARM9_WAYS   = 2,
  parameter int          ARM9_IWAYS  = 0,      // the I-cache's ways (0: ARM9_WAYS's)
  parameter bit          ARM9_EVB    = 1'b0,   // arm9_mem EVB: the eviction buffer
  parameter bit          ARM9_EARLYD = 1'b0,   // arm9_mem EARLYD
  parameter int          A9_XD       = 0,      // arm9_mem XD / XI: extra set bits of the D / I cache
  parameter int          A9_XI       = 0,
  parameter int          A9_OPT      = 0,      // ARM9 speed options (arm_core / arm9_mem bitmask)
  parameter bit          ARM9_EVBW   = 1'b0,   // arm9_mem EVBW: ... drained as one block write (b9_n8 + b9_we, b9_wnext)
  parameter bit          ARM9_BURST  = 1'b0,   // arm9_mem BURST: line fills as one request (b9_n8)
  parameter int          ARM9_RDP    = 0,      // the ARM9 at the DS's memory timing (A9_CORE): bits 1:0 arm9_mem RDP, 3:2 arm9_core BLK1,
                                               // 7:4 arm9_mem PACE, 8 arm9_core BB, 12 arm9_mem WBB, 13 arm9_core SHA, 14 arm9_core STL
  parameter bit          A9_ONLY     = 1'b0,   // tb: the shared pipeline is the ARM9's alone (the ARM7 elsewhere)
  parameter int          A9_CUT      = 0,      // exact area cuts of the ARM9 (docs/results/room-cuts-20261223), a bit each: 1 arm9_mem CMOK,
                                               // 2 REQ1 (both), 4 arm9_core MULH, 8 arm9_mem RBS
  parameter int          CPU_TM      = 0,      // timing only, a bit each (docs/results/tsp-cpu-20261223): 1 arm9_core TMX, 2 arm9_mem TMX, 4 arm7_ds TMX,
                                               // (tsp2-cpu-20261223) 8 arm9_core BLT, 16 arm9_mem RMK, 32 arm9_mem SBF (and nds_fabric ACKQ), 64 arm9_core OHB, 128 arm9_mem FTG
                                               // (tsp3-cpu-20261223) 256 arm9_mem WCB, 512 arm9_mem STF, 1024 arm9_core VIS, 2048 arm9_core ROT, 4096 arm9_mem DOK, 8192 arm9_core FLR, 16384 BAE, 32768 SPS, 65536 RSC, 131072 TLX, 262144 N8R (arm9_mem),
                                               // (tsp5-cpu-20261223) 524288 arm9_core BRL, 1048576 arm9_core BTG
                                               // (tsp6-cpu-20261223) 2097152 arm9_mem RG2, 4194304 arm9_mem DE3 (and arm9_core SLC)
  parameter bit          A7_MULH     = 1'b0,   // arm7_ds MULH
  parameter bit          A7_LOGA     = 1'b0,   // arm7_ds LOGA
  parameter bit          A7_LAR      = 1'b0,   // arm7_ds LAR
  parameter bit          A7_DS       = 1'b0,   // the ARM7 is rtl/arm/arm7_ds.sv (DS-timed), the shared pipeline is the ARM9's alone
  parameter bit          A9_SOLO     = 1'b0,   // arm_core A9_SOLO: the ARM9 alone while the ARM7 is halted
  parameter bit          A9_CORE     = 1'b0,   // 1: the ARM9 is arm9_core (stall pipeline, docs/arm9-stall.md; needs A7_DS), 0: arm_core
  parameter              A9_RF       = "M10K", // arm9_core's register file (M10K or MLAB)
  parameter bit          SLOW        = 1'b0,   // the CPUs at clk_sys (67 MHz): smaller forms (arm_core/arm9_mem SLOW)
  parameter bit          SEP_RST     = 1'b0,   // 1: arm9_core takes rst9 and arm7_ds rst7 (copies of rst on the same edge, placed by each core)
  parameter bit          ITAG_ECLK   = 1'b0    // arm9_mem ITAG_ECLK
) (
  input  logic        clk,
  input  logic        clk_it,           // ITAG_ECLK: arm9_mem clk_it
  input  logic        rst,
  input  logic        rst9,
  input  logic        rst7,
  input  logic [1:0]  run,
  input  logic [31:0] reset_pc0,
  input  logic [31:0] reset_pc1,
  input  logic        hivecs7,
  output logic        hivecs9,          // the ARM9's exception vectors are at 0xFFFF0000 (CP15 control bit 13)
  input  logic [1:0]  irq,
  input  logic [1:0]  fiq,
  // ARM7 halt (melonDS NDS::HaltInterrupted): the ARM7's store of 0x80 to
  // HALTCNT (0x04000301) stops it issuing until IE & IF is nonzero (wake7),
  // whatever IME says. The halt is taken from the ARM7's own data port, in
  // the store's answer cycle, so it lands at that point of the instruction
  // stream: from the I/O register it came cycles later, after an IRQ handler
  // could already have cleared IF, and the ARM7 then slept a timer period
  // too long (irq.nds A7TIMER). The ARM9's CP15 wait-for-interrupt ends on
  // its IRQ line (IME-gated).
  input  logic        wake7,

  // ARM9 bus (from arm9_mem)
  output logic        b9_n8,
  input  logic        b9_wnext,
  output logic        b9_req,
  output logic        b9_we,
  output logic [31:0] b9_addr,
  output logic [31:0] b9_wdata,
  output logic [3:0]  b9_be,
  output logic        b9_gx,      // arm9_mem b_gx
  output logic [3:0]  b9_tmr,     // arm9_mem b_tmr
  input  logic        b9_ack,
  input  logic        b9_pre,     // arm9_mem b_pre
  input  logic [31:0] b9_rdata,

  // ARM7 ports
  output logic        a7_i_req,
  output logic [31:0] a7_i_addr,
  input  logic [31:0] a7_i_rdata,
  input  logic        a7_i_ok,
  output logic        a7_i_hs,      // A7_DS: arm7_ds's halfword select (pc_f[1]) for the port's a7_i_rhw
  input  logic [15:0] a7_i_rhw,     // A7_DS: the fetch word's halfword by a7_i_hs, selected in the port (arm7_ds RHW)
  output logic        a7_d_req,
  output logic        a7_d_we,
  output logic [3:0]  a7_d_be,
  output logic [31:0] a7_d_addr,
  output logic [31:0] a7_d_wdata,
  input  logic [31:0] a7_d_rdata,
  input  logic        a7_d_ok,

  // trace
  output logic        dbg_wen,
  output logic [5:0]  dbg_wa,
  output logic [31:0] dbg_wd,
  output logic        dbg_retire,
  output logic        dbg_tid,
  output logic [31:0] dbg_pc,
  output logic [31:0] dbg_cpsr,
  output logic [1:0]  dbg_halt,             // {ARM7, ARM9} halted (diagnostics)
  output logic [1:0]  dg_fill               // ARM9 {I, D} line fill starts (diagnostics)
);
  logic        i_req, i_tid, i_priv, i_ok, i_abort;
  logic [31:0] i_addr, i_rdata;
  logic        i_hsel;                  // arm9_core: the answer's halfword (f1_pc[1]); i_rhw that halfword
  logic [15:0] i_rhw, m_i_rhw;
  logic [4:0]  i_rcls, m_i_rcls;
  logic [6:0]  i_rtop, m_i_rtop;         // thumb_top(i_rhw), arm9_mem's per-way decode          // thumb_class(i_rhw), arm9_mem's per-way decode
  logic        d_req, d_tid, d_priv, d_we, d_ok, d_abort, m9_kill;
  logic [1:0]  d_size;
  logic [3:0]  d_be;
  logic [31:0] d_addr, d_wdata, d_rdata;
  logic        cp_req, cp_we;
  logic [15:0] cp_op;
  logic [31:0] cp_wdata;
  logic        i_stl;
  logic        m_i_ok, m_i_abort, m_d_ok, m_d_ok_e, m_d_ok_t, m_d_abort, m_d_wait, m_hivecs;
  assign hivecs9 = m_hivecs;
  logic [31:0] m_i_rdata, m_d_rdata;
  logic [31:0] m_lw_it, m_lw_dt, m_lw_rs, d_lw_rs;   // arm9_mem's load-word sources (arm9_core's formatter)
  logic        m_ls_it, m_ls_dt, d_ls_it, d_ls_dt;
  logic        f2_tid, wb_tid;              // which context the answer is for
  logic        haltst, halt7;               // the ARM7's HALTCNT store / accepted

  logic        c_dbg_wen, c_dbg_retire, c_dbg_tid;
  logic [5:0]  c_dbg_wa;
  logic [31:0] c_dbg_wd, c_dbg_pc, c_dbg_cpsr;
  logic [1:0]  c_dbg_halt;
  logic [31:2] i_fa;                    // arm9_mem's f_addr: arm9_core's F2 PC
  logic [31:0] i_addr_s, i_addr_r;      // arm9_core: i_addr's candidates and the redirect select (arm9_mem's ITCM match)
  logic        i_rdr;
  logic        m9_hold, m9_seq;         // arm9_mem RDP
  logic [3:0]  m9_cnt;
  logic        m9_ld, m9_ldw;           // arm9_core REQ1: arm9_mem's W registers hold the waiting access
  logic [31:0] m9_wa, m9_wd;
  generate if (A9_CORE) begin : g_a9c
  arm9_core #(.SHA(((ARM9_RDP >> 12) & 2) != 0), .STL(((ARM9_RDP >> 12) & 4) != 0), .TMX((CPU_TM & 1) != 0), .BLT((CPU_TM & 8) != 0), .OHB((CPU_TM & 64) != 0), .VIS((CPU_TM & 1024) != 0), .ROT((CPU_TM & 2048) != 0), .FLR((CPU_TM & 8192) != 0), .BAE((CPU_TM & 16384) != 0), .SPS((CPU_TM & 32768) != 0), .RSC((CPU_TM & 65536) != 0), .TLX((CPU_TM & 131072) != 0), .BRL((CPU_TM & 524288) != 0), .BTG((CPU_TM & 1048576) != 0), .SLC((CPU_TM & 4194304) != 0), .REQ1((A9_CUT & 2) != 0), .MULH((A9_CUT & 4) != 0), .RF_STYLE(A9_RF), .BLK1((ARM9_RDP >> 2) & 3), .BB(((ARM9_RDP >> 8) & 1) != 0)) u_core9 (
      .clk(clk), .rst(SEP_RST ? rst9 : rst), .run((A7_DS || A9_ONLY) ? {1'b0, run[0]} : run), .reset_pc0(reset_pc0), .reset_pc1(reset_pc1),
      .hivecs({hivecs7, m_hivecs}), .irq(irq), .fiq(fiq),
      .halt_req({halt7, 1'b0}), .wake({wake7, irq[0]}),
      .i_req(i_req), .i_tid(i_tid), .i_priv(i_priv), .i_addr(i_addr), .i_addr_s(i_addr_s), .i_addr_r(i_addr_r), .i_rdr(i_rdr), .i_rdata(i_rdata), .i_fa(i_fa),
      .i_hsel(i_hsel), .i_rhw(i_rhw), .i_rcls(i_rcls), .i_rtop(i_rtop), .i_ok(i_ok), .i_stl(i_stl), .i_abort(i_abort),
      .d_req(d_req), .d_tid(d_tid), .d_priv(d_priv), .d_we(d_we), .d_size(d_size), .d_be(d_be),
      .d_addr(d_addr), .d_wdata(d_wdata), .d_rdata(d_rdata),
      .d_lw_it(m_lw_it), .d_lw_dt(m_lw_dt), .d_lw_rs(d_lw_rs), .d_ls_it(d_ls_it), .d_ls_dt(d_ls_dt),
      .d_ok(d_ok), .d_ok_e(wb_tid ? a7_d_ok : m_d_ok_e), .d_ok_t(!wb_tid && m_d_ok_t), .d_abort(d_abort),
      .d_wait({1'b0, m_d_wait}), .d_kill(m9_kill), .d_ld(m9_ld), .d_ldw(m9_ldw), .d_wa(m9_wa), .d_wd(m9_wd), .d_hold(m9_hold), .d_seq(m9_seq), .d_cnt(m9_cnt),
      .cp_req(cp_req), .cp_we(cp_we), .cp_op(cp_op), .cp_wdata(cp_wdata),
      .dbg_wen(c_dbg_wen), .dbg_wa(c_dbg_wa), .dbg_wd(c_dbg_wd), .dbg_retire(c_dbg_retire),
      .dbg_tid(c_dbg_tid), .dbg_pc(c_dbg_pc), .dbg_cpsr(c_dbg_cpsr), .dbg_halt(c_dbg_halt));
  end else begin : g_a9b
  assign m9_seq = 1'b0; assign m9_cnt = 4'd0; assign m9_ld = 1'b1; assign m9_ldw = 1'b1;
  assign i_addr_s = i_addr; assign i_addr_r = i_addr; assign i_rdr = 1'b0;
  assign i_hsel = 1'b0;
  arm_core #(.V5(2'b01), .RF_STYLE(RF_STYLE), .A9_SOLO(A9_SOLO), .SOLO_ONLY(A7_DS || A9_ONLY), .A9_OPT(A9_OPT), .SLOW(SLOW)) u_core (
      .clk(clk), .rst(rst), .run((A7_DS || A9_ONLY) ? {1'b0, run[0]} : run), .reset_pc0(reset_pc0), .reset_pc1(reset_pc1),
      .hivecs({hivecs7, m_hivecs}), .irq(irq), .fiq(fiq),
      .halt_req({halt7, 1'b0}), .wake({wake7, irq[0]}),
      .i_req(i_req), .i_tid(i_tid), .i_priv(i_priv), .i_addr(i_addr), .i_rdata(i_rdata),
      .i_ok(i_ok), .i_abort(i_abort),
      .d_req(d_req), .d_tid(d_tid), .d_priv(d_priv), .d_we(d_we), .d_size(d_size), .d_be(d_be),
      .d_addr(d_addr), .d_wdata(d_wdata), .d_rdata(d_rdata), .d_ok(d_ok), .d_abort(d_abort),
      .d_wait({1'b0, m_d_wait}), .d_kill(m9_kill),
      .cp_req(cp_req), .cp_we(cp_we), .cp_op(cp_op), .cp_wdata(cp_wdata),
      .dbg_wen(c_dbg_wen), .dbg_wa(c_dbg_wa), .dbg_wd(c_dbg_wd), .dbg_retire(c_dbg_retire),
      .dbg_tid(c_dbg_tid), .dbg_pc(c_dbg_pc), .dbg_cpsr(c_dbg_cpsr), .dbg_halt(c_dbg_halt));
  end endgenerate

  logic m9_ireq, m9_dreq, m9_cpreq;
  assign m9_ireq  = i_req && !i_tid;
  assign m9_dreq  = d_req && !d_tid;
  assign m9_cpreq = cp_req && !d_tid;

  arm9_mem #(.WBB(A9_CORE && ((ARM9_RDP >> 12) & 1) != 0), .TMX(A9_CORE && SLOW && (CPU_TM & 2) != 0), .RMK((CPU_TM & 16) != 0), .SBF((CPU_TM & 32) != 0), .FTG((CPU_TM & 128) != 0), .WCB(A9_CORE && SLOW && (CPU_TM & 256) != 0), .STF((CPU_TM & 512) != 0), .DOK(A9_CORE && (CPU_TM & 4096) != 0), .N8R((CPU_TM & 262144) != 0), .RG2(A9_CORE && SLOW && (CPU_TM & 2097152) != 0), .DE3(A9_CORE && SLOW && (CPU_TM & 4194304) != 0), .CMOK(A9_CORE && (A9_CUT & 1) != 0), .REQ1(A9_CORE && (A9_CUT & 2) != 0), .RBS(A9_CORE && (A9_CUT & 8) != 0), .RDP(A9_CORE ? (ARM9_RDP & 3) | ((ARM9_RDP >> 7) & 4) : 0), .PACE(A9_CORE ? (ARM9_RDP >> 4) & 15 : 0), .ITAG_ECLK(ITAG_ECLK), .RESET_CTRL(RESET_CTRL9), .WAYS(ARM9_WAYS), .IWAYS(ARM9_IWAYS != 0 ? ARM9_IWAYS : ARM9_WAYS), .BURST(ARM9_BURST), .SLOW(SLOW), .A9C_RETURN(A9_CORE), .EVB(ARM9_EVB), .EVBW(ARM9_EVBW), .EARLYD(ARM9_EARLYD), .OPT(A9_OPT), .XD(A9_XD), .XI(A9_XI)) u_mem9 (
    .clk(clk), .clk_it(clk_it), .rst(rst),
    .i_req(m9_ireq), .i_priv(i_priv), .i_addr(i_addr), .i_addr_s(i_addr_s), .i_addr_r(i_addr_r), .i_rdr(i_rdr),
    .i_rdata(m_i_rdata), .i_fa(i_fa), .i_hsel(i_hsel), .i_rhw(m_i_rhw), .i_rcls(m_i_rcls), .i_rtop(m_i_rtop), .i_ok(m_i_ok), .i_stl(i_stl), .i_abort(m_i_abort),
    .d_req(m9_dreq), .d_kill(m9_kill), .d_ld(m9_ld), .d_ldw(m9_ldw), .d_wa(m9_wa), .d_wd(m9_wd), .d_hold(m9_hold), .d_seq(m9_seq), .d_cnt(m9_cnt), .d_we(d_we), .d_priv(d_priv), .d_be(d_be), .d_addr(d_addr),
    .d_wdata(d_wdata), .cp_req(m9_cpreq), .cp_we(cp_we), .cp_op(cp_op), .cp_wdata(cp_wdata),
    .d_rdata_f(m_d_rdata), .d_lw_it(m_lw_it), .d_lw_dt(m_lw_dt), .d_lw_rs(m_lw_rs), .d_ls_it(m_ls_it), .d_ls_dt(m_ls_dt),
    .d_ok(m_d_ok), .d_ok_e(m_d_ok_e), .d_ok_t(m_d_ok_t), .d_abort(m_d_abort), .d_wait(m_d_wait),
    .hivecs(m_hivecs),
    .b_n8(b9_n8), .b_wnext(b9_wnext), .dg_fill(dg_fill), .b_req(b9_req), .b_we(b9_we), .b_addr(b9_addr), .b_wdata(b9_wdata), .b_be(b9_be), .b_tmr(b9_tmr), .b_gx(b9_gx),
    .b_ack(b9_ack), .b_pre(b9_pre), .b_rdata(b9_rdata));

  generate if (A7_DS) begin : g_a7ds
    logic        l_wen, l_ret, l_halted;
    logic [4:0]  l_wa;
    logic [31:0] l_wd, l_pc, l_cpsr;
    arm7_ds #(.TMX((CPU_TM & 4) != 0), .MULH(A7_MULH), .LOGA(A7_LOGA), .LAR(A7_LAR), .RHW(1'b1)) u_a7 (   // DevZelda2: the SPSRs in an MLAB (same cycles), the block to the ARM7 caches
      .clk(clk), .rst(SEP_RST ? rst7 : rst), .run(run[1]), .reset_pc(reset_pc1), .hivecs(hivecs7), .irq(irq[1]), .fiq(fiq[1]),
      .wake(wake7),
      .i_req(a7_i_req), .i_addr(a7_i_addr), .i_rdata(a7_i_rdata), .i_ok(a7_i_ok), .i_hs(a7_i_hs), .i_rhw(a7_i_rhw),
      .d_req(a7_d_req), .d_we(a7_d_we), .d_be(a7_d_be), .d_addr(a7_d_addr), .d_wdata(a7_d_wdata),
      .d_rdata(a7_d_rdata), .d_ok(a7_d_ok),
      .dbg_wen(l_wen), .dbg_wa(l_wa), .dbg_wd(l_wd), .dbg_retire(l_ret), .dbg_pc(l_pc), .dbg_cpsr(l_cpsr),
      .dbg_halted(l_halted));
    assign dbg_wen    = l_wen || c_dbg_wen;
    assign dbg_wa     = l_wen ? {1'b1, l_wa} : c_dbg_wa;
    assign dbg_wd     = l_wen ? l_wd : c_dbg_wd;
    assign dbg_retire = l_ret || c_dbg_retire;
    assign dbg_tid    = l_ret ? 1'b1 : c_dbg_tid;
    assign dbg_pc     = l_ret ? l_pc : c_dbg_pc;
    assign dbg_cpsr   = l_ret ? l_cpsr : c_dbg_cpsr;
    assign dbg_halt   = {l_halted, c_dbg_halt[0]};
    assign halt7      = 1'b0;
  end else begin : g_a7core
    assign a7_i_req   = i_req && i_tid;
    assign a7_i_addr  = i_addr;
    assign a7_i_hs    = 1'b0;
    assign a7_d_req   = d_req && d_tid;
    assign a7_d_we    = d_we;
    assign a7_d_be    = d_be;
    assign a7_d_addr  = d_addr;
    assign a7_d_wdata = d_wdata;
    assign dbg_wen = c_dbg_wen; assign dbg_wa = c_dbg_wa; assign dbg_wd = c_dbg_wd; assign dbg_retire = c_dbg_retire;
    assign dbg_tid = c_dbg_tid; assign dbg_pc = c_dbg_pc; assign dbg_cpsr = c_dbg_cpsr; assign dbg_halt = c_dbg_halt;
    // (an accepted store: a refused one is replayed and counts then)
    assign halt7 = haltst && wb_tid && a7_d_ok;
  end endgenerate

  always_ff @(posedge clk) begin
    f2_tid <= i_tid;
    wb_tid <= d_tid;
    haltst <= a7_d_req && a7_d_we && a7_d_addr[31:2] == 30'h010000C0 && a7_d_be[1] &&
              a7_d_wdata[15] && a7_d_wdata[13:8] == 6'd0;     // 0x80 halt, 0xC0 sleep: the same wait here (the lid)
  end

  assign i_rdata = f2_tid ? a7_i_rdata : m_i_rdata;
  assign i_rhw   = f2_tid ? (i_hsel ? a7_i_rdata[31:16] : a7_i_rdata[15:0]) : m_i_rhw;
  assign i_rcls  = f2_tid ? thumb_class(i_hsel ? a7_i_rdata[31:16] : a7_i_rdata[15:0]) : m_i_rcls;
  assign i_rtop  = f2_tid ? thumb_top(i_hsel ? a7_i_rdata[31:16] : a7_i_rdata[15:0]) : m_i_rtop;
  assign i_ok    = f2_tid ? a7_i_ok : m_i_ok;
  assign i_abort = f2_tid ? 1'b0 : m_i_abort;
  assign d_rdata = wb_tid ? a7_d_rdata : m_d_rdata;
  assign d_lw_rs = wb_tid ? a7_d_rdata : m_lw_rs;
  assign d_ls_it = !wb_tid && m_ls_it;
  assign d_ls_dt = !wb_tid && m_ls_dt;
  assign d_ok    = wb_tid ? a7_d_ok : m_d_ok;
  assign d_abort = wb_tid ? 1'b0 : m_d_abort;
endmodule
