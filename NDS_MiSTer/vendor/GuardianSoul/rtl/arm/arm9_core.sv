// arm9_core: the ARM9 (ARMv5TE) as a single-context pipeline that stalls on a
// refused memory access, as the ARM946E-S does (docs/arm9-stall.md). It takes
// the place of arm_core's ARM9 context (arm_cpu A9_CORE = 1; the ARM7 is
// arm7_ds) with the same ports, so arm9_mem is unchanged.
//
//   F   fetch request (the redirect target goes out in the redirecting cycle)
//   F2  arm9_mem's answer, into a three-entry queue (refused: fetched again)
//   D   halfword select, Thumb expansion, decode into uops (arm_core's rules),
//       register-file read addresses, interlocks, interrupt injection
//   E   operands (register file, or forwarded from M, W and the last write),
//       barrel shift and ALU in one clock, condition, CPSR writes, the data
//       request, redirects to known targets (branches, BX, exceptions)
//   M   the data answer. Refused: everything from M back holds (the stall)
//       while M sends the access again; a request E sent meanwhile is killed
//       (d_kill). Load alignment. Redirects to ALU results
//   W   register-file write, retire, loads into the PC, data aborts
//
// Uop timing follows the DS (hwref runs 22 and 30): one uop per clock, a
// load's result two clocks after it (three for bytes and halfwords), MUL/MLA
// two clocks, SMULL/UMULL three, a register-specified shift two.
module arm9_core import arm_pkg::*; #(
  // a block transfer's first word goes out with its address step (0: a clock later). n registers then take the DS's n
  // clocks (R82: 8 in 8.3, against 9.3). For two registers or more, increment after / decrement before, no ^. Bit 0: STM;
  // bit 1: LDM without base write-back, or with it and the PC in the list (the base is written with the PC's load, which
  // writes no register; an LDM with write-back and no PC needs the register file's one write port a ninth time)
  parameter int         BLK1 = 0,
  parameter bit         BB = 1'b0,        // a load's base write-back beside the load (b_*), not as a uop of its own
  parameter bit         MULH = 1'b0,      // a long multiply's product and accumulator added in two 32-bit halves, one a uop
  parameter bit         REQ1 = 1'b0,      // M's waiting request is held in arm9_mem's W registers alone (d_ld, d_ldw), no copy here
  // TMX: timing only, the same values on the same clocks (docs/results/tsp-cpu-20261223). temp_wb loads from M's register a clock
  // later instead of E's address adder, and a uop that reads it in that clock takes M's register; port A's bypass select
  // compares u.ra with its sources directly, as port C's does
  parameter bit         TMX = 1'b0,
  // BLT: timing only, the same values where they are read (docs/results/tsp2-cpu-20261223). The Thumb BL prefix's target and a register shift's
  // amount load in every clock their instruction waits, not in the clock it leaves alone, so the stall is not in their enables
  parameter bit         BLT = 1'b0,
  // OHB: the same operand B, with the waiting base (oh_b[5], b_d) entering at the last level beside the register file's word
  // VIS: operand A's bypass compares logical register numbers, and whether each writer's register is the one the mode sees is asked
  // beside them, so the mode's class is not in front of the operand's select and the compares. ROT: the next uop's rotate amount from a
  // register's low 5 bits alone (from 32 on the shifter keeps no bit of x, whatever the rotate)
  parameter bit          VIS = 1'b0,
  parameter bit          ROT = 1'b0,
  // FLR: any redirect at all, without asking each stage whether an older one is there
  parameter bit          FLR = 1'b0,
  // BAE: the waiting base's register number is loaded without the stall
  parameter bit          BAE = 1'b0,
  // SPS: the SPSRs are written without asking for the stall, which no writer meets
  parameter bit          SPS = 1'b0,
  // RSC: a register shift's mask and carry select from the forwarded amount and from the saved one apart, picked last
  parameter bit          RSC = 1'b0,
  // TLX: the fetch queue's two ring slots hold the answer's word as it is; a Thumb one is expanded as it becomes the head
  parameter bit          TLX = 1'b0,
  // BRL: a block transfer's register list without the second Thumb expansion, and the register its first word goes to picked last
  parameter bit          BRL = 1'b0,
  // BTG: a branch's offset by two of its halfword's bits and its target in one addition; a Thumb branch's operand A is LR, whatever its kind
  parameter bit          BTG = 1'b0,
  // SLC: the stall from the answer's two halves (arm9_mem DE3) and one kept term of registers, a single cell after them
  parameter bit          SLC = 1'b0,
  parameter bit         OHB = 1'b0,
  // SHA: a shift amount written by the instruction right before costs nothing. The DS: ADD, then MOV by that register 3.06 ARM9
  // clocks, the ADD's one and the two every register-specified shift takes (R91, R188); the amount comes from M as port C's
  parameter bit         SHA = 1'b0,
  // STL: a fetch refused because a store to the ITCM took the port is simply fetched again; the fetches behind it do not go
  // one at a time (i_one, which is for a refusal that lasts)
  parameter bit         STL = 1'b0,
  parameter             RF_STYLE = "M10K"   // "MLAB", "M10K", or "M10K_BMLAB" (port B in an MLAB: g_rfkb)
) (
  input  logic        clk,
  input  logic        rst,
  input  logic [1:0]  run,                  // run[0]: the ARM9 (run[1] unused)
  input  logic [31:0] reset_pc0,
  input  logic [31:0] reset_pc1,
  input  logic [1:0]  hivecs,
  input  logic [1:0]  irq,
  input  logic [1:0]  fiq,
  input  logic [1:0]  halt_req,
  input  logic [1:0]  wake,

  output logic        i_req,
  output logic        i_tid,
  output logic        i_priv,
  output logic [31:0] i_addr,
  output logic [31:0] i_addr_s,         // i_addr's two candidates: the next sequential fetch and the redirect (arm9_mem's
  output logic [31:0] i_addr_r,         // ITCM match compares both before the late redirect select, i_rdr)
  output logic        i_rdr,
  input  logic [31:0] i_rdata,
  input  logic [31:2] i_fa,             // arm9_mem's f_addr: i_addr registered, the fetch answered this cycle (f1_pc's bits)
  output logic        i_hsel,           // f1_pc[1]: the answer's halfword arm9_mem returns on i_rhw
  input  logic [15:0] i_rhw,            // i_rdata's halfword by i_hsel, with arm9_mem's way select last (#2566)
  input  logic [4:0]  i_rcls,
  input  logic [6:0]  i_rtop,           // thumb_top(i_rhw): u_thumb's kind and arm[31:28], decoded per way (RC13b)           // thumb_class(i_rhw), decoded per way in arm9_mem (#2570)
  input  logic        i_ok,
  input  logic        i_stl,            // STL: this refusal is a store's use of the ITCM port, over by now
  input  logic        i_abort,

  output logic        d_req,
  output logic        d_tid,
  output logic        d_priv,
  output logic        d_we,
  output logic [1:0]  d_size,
  output logic [3:0]  d_be,
  output logic [31:0] d_addr,
  output logic [31:0] d_wdata,
  input  logic [31:0] d_rdata,
  input  logic [31:0] d_lw_it, d_lw_dt, d_lw_rs,   // d_rdata's sources (arm9_mem): d_ls_it ? it : d_ls_dt ? dt : rs
  input  logic        d_ls_it, d_ls_dt,
  input  logic        d_ok,
  input  logic        d_ok_e, d_ok_t,   // SLC: d_ok is their OR
  input  logic        d_abort,
  input  logic [1:0]  d_wait,
  input  logic        d_hold,           // arm9_mem RDP: the refused access is not sent again yet (its uncached read's answer is not next)
  output logic        d_seq,            // the request is an LDM transfer and the next one follows it
  output logic [3:0]  d_cnt,            // an LDM's first transfer, sent with its address: the LDM's words (8: 8 or more), else 0
  output logic        d_kill,
  output logic        d_ld,             // REQ1: arm9_mem's W registers take the request (E's; they hold while M waits: its request)
  output logic        d_ldw,            // REQ1: and its data (only a memory uop's: SWP's store takes the operand from there)
  input  logic [31:0] d_wa,             // REQ1: arm9_mem's w_addr and w_wdata
  input  logic [31:0] d_wd,
  output logic        cp_req,
  output logic        cp_we,
  output logic [15:0] cp_op,
  output logic [31:0] cp_wdata,

  output logic        dbg_wen,
  output logic [5:0]  dbg_wa,
  output logic [31:0] dbg_wd,
  output logic        dbg_retire,
  output logic        dbg_tid,
  output logic [31:0] dbg_pc,
  output logic [31:0] dbg_cpsr,
  output logic [1:0]  dbg_halt
);
  localparam logic [2:0] TK_ARM = 3'd0, TK_B = 3'd1, TK_BL1 = 3'd2, TK_BL2 = 3'd3,
                         TK_BLX2 = 3'd4, TK_UND = 3'd5;
  // (the uop classes C_* and thumb_class: arm_pkg, shared with arm9_mem's per-way Thumb class)
  localparam logic [2:0] CS_OLD = 3'd0, CS_R0 = 3'd1, CS_R31 = 3'd2, CS_X31 = 3'd3, CS_ZERO = 3'd4;

  // One uop (arm_core's uop_t without the barrel's fields, with this core's)
  typedef struct packed {
    logic        valid;
    logic [3:0]  cond;
    logic        last;
    logic        thumb;
    logic [31:0] pc;
    logic [31:0] pcv;       // r15 on ports A/B
    logic [31:0] pcv_c;     // r15 on port C (stored PC)
    logic [4:0]  ra, rb, rc;
    logic        a_pc, b_pc, c_pc;
    logic        a_zero;
    logic        b_imm;
    logic [31:0] imm;
    logic [2:0]  sh_type;
    logic        sh_reg;
    logic        amt_save;
    logic [7:0]  sh_amt;
    logic [4:0]  alu;
    logic        qdbl;
    logic [1:0]  flags;
    logic        wen;
    logic [4:0]  wa;
    logic        bwen;      // BB: a load that also writes its base
    logic [4:0]  bwa;
    logic [1:0]  wsrc;
    logic        wpc;
    logic [1:0]  rdr;
    logic        rdx;       // RD_ALU taken in E from operand B (BX, BLX, MOV pc, Rm)
    logic [1:0]  pct;
    logic [31:0] link;
    logic [1:0]  mem;
    logic [1:0]  msize;
    logic        msigned;
    logic        norot;
    logic [1:0]  maddr;
    logic [1:0]  taddr;
    logic        blk_pu, blk_u;
    logic        mseq;      // an LDM transfer with another one right behind it (arm9_mem RDP bit 1)
    logic [3:0]  mcnt;      // d_cnt
    logic        st_save, st_temp;
    logic        mul_start;
    logic [1:0]  mul_kind;
    logic        mul_signed, mul_xh, mul_yh;
    logic        mulw, mulhi, macc;
    logic        mlong;     // 64-bit accumulate (the hi uop reads RdHi)
    logic        mflag;     // MULS etc.: N, Z from the product in W
    logic        mq;        // SMLAxy/SMLAWy: Q from the accumulate in W
    logic        mbub;      // E is busy one more clock (the DS's MUL/MLA 2, long 3)
    logic        psr_spsr, msr;
    logic [3:0]  msr_mask;
    logic        restore;
    logic        exc;
    logic [4:0]  exc_mode;
    logic        exc_f;
    logic        set_thumb, clr_thumb;
    logic [15:0] cp_op;
    logic        wfi;
    logic        ldbh;      // byte/halfword load (use +2, the DS)
    logic        ua, ub;    // operand A / B is read (the interlocks)
    logic [3:0]  la, lb, lc, lw, lbw;   // ra/rb/rc/wa/bwa as logical numbers (the interlocks: the mode only changes with a flush)
  } uop9_t;

  // ---------------------------------------------------------------- state
  logic [12:0] cpsr_s;                 // NZCVQ, control byte
  logic [31:0] cpsr;
  assign cpsr = {cpsr_s[12:8], 19'h0, cpsr_s[7:0]};
  function automatic logic [12:0] psr13(input logic [31:0] p);
    return {p[31:27], p[7:0]};
  endfunction
  function automatic logic [31:0] psr32(input logic [12:0] p);
    return {p[12:8], 19'h0, p[7:0]};
  endfunction
  // The mode's register bank, kept as a class beside cpsr_s (mcl: the same writes) so decode's register mapping does
  // not decode cpsr_s[4:0] first (RC11 #2489 7asR: cpsr_s[4] -> the mode decode -> phys_reg -> u.rc -> fsel -> oh_c,
  // -0.532 ns). 0 none (USR, SYS, invalid), 1 FIQ, 2 IRQ, 3 SVC, 4 ABT, 5 UND; phys_regk(r, mclass(m)) == phys_reg(r, m)
  function automatic logic [2:0] mclass(input logic [4:0] m);
    case (m)
      M_FIQ: return 3'd1;
      M_IRQ: return 3'd2;
      M_SVC: return 3'd3;
      M_ABT: return 3'd4;
      M_UND: return 3'd5;
      default: return 3'd0;
    endcase
  endfunction
  function automatic logic [4:0] phys_regk(input logic [3:0] r, input logic [2:0] c);
    logic [4:0] p;
    p = {1'b0, r};
    if (r >= 4'd8 && r <= 4'd14 && c == 3'd1) p = 5'd16 + {1'b0, r} - 5'd8;
    else if (r == 4'd13 || r == 4'd14)
      case (c)
        3'd2: p = (r == 4'd13) ? 5'd23 : 5'd24;
        3'd3: p = (r == 4'd13) ? 5'd25 : 5'd26;
        3'd4: p = (r == 4'd13) ? 5'd27 : 5'd28;
        3'd5: p = (r == 4'd13) ? 5'd29 : 5'd30;
        default: ;
      endcase
    return p;
  endfunction
  logic [2:0]  mcl;
  logic        halted, irq_r, fiq_r;
  logic [4:0]  w_wa;
  logic        m_fw_r, m_prod_s31;
  uop9_t       eu;                     // the uop in E
  logic        e_exec, e_live;         // E's uop executes / commits this clock
  logic        m_mq;

  logic        stall;                  // M waits for its access: D, E, M, W hold
  logic        w_rdr, m_rdr, e_rdr;    // redirects (W oldest)
  logic [31:0] w_tgt, m_tgt, e_tgt;
  logic        w_newt, m_newt, e_newt;
  logic        flush;                  // any redirect: the queue, D's state
  // FLR (#4413: m_exec -> m_rdr -> e_exec -> e_rdr -> flush -> the ITCM's fetch address, -0.472 ns; m_exec is far from the RAM): a redirect
  // that an older one hides doesn't change whether there is one, nor the target picked (the older ones come later in r_tgt's order)
  logic        m_rdr_a, e_rdr_a, m_rdr_t;  // (set beside m_rdr and e_rdr)
  assign flush = FLR ? w_rdr || m_rdr_a || e_rdr_a : w_rdr || m_rdr || e_rdr;
  assign m_rdr_t = FLR ? m_rdr_a : m_rdr;

  // ---------------------------------------------------------------- F / F2
  logic [31:0] fpc;
  logic        fth;
  logic        f1_v, f1_th, f1_ep;     // request sent last cycle
  // f1_pc: the PC of the fetch sent last cycle. Its bits 31:2 are arm9_mem's f_addr (i_fa), which registers i_addr =
  // {f_pc[31:2], 2'b00} every clock, the register this core kept for them (f1_pc <= f_pc outside reset) gone. The two
  // differ only in reset and its first clock after, where f1_pc held its value: then f1_v is 0 (reset clears it), so
  // no answer, rewind or push reads it, and q_hpc's load of it in that clock (q_n 0) is reloaded in the next before
  // a queue entry exists. Bits 1:0 stay here (the Thumb halfword)
  logic [1:0]  f1_pcl;
  logic [31:0] f1_pc;
`ifdef ARM9_F1PC_MUT
  assign f1_pc = {i_addr[31:2], f1_pcl};   // (mutant: this clock's fetch address, not last clock's)
`else
  assign f1_pc = {i_fa, f1_pcl};
`endif
  logic        ep;                     // redirect epoch: answers of older requests are dropped
  logic        i_one;                  // after a refused fetch: one at a time until one is taken
  logic [1:0]  q_n;                    // queue entries
  // Entry 0 (the head, read by D) is slot 0. Entries 1 and 2 are slots 1 and 2 as a ring: q_rp picks the slot that holds
  // entry 1. The answer goes into its slot from q_n and q_rp alone (registers), so the pop reaches only the head's
  // slot, q_rp and the count: ARM9 slack family A (#2749: d_ok -> stall -> pop -> the shift queue's write slot
  // n = q_n - pop -> the enables of entry 1, q_w[1] -7.71 / q_hw[1] -4.33 of its -15.8 deficit)
  logic        q_rp;
  logic [31:0] q_w  [0:2];
  logic [31:0] q_hpc;                   // the head's PC: the entries are consecutive from the last redirect
  logic        q_th [0:2];
  logic        q_ab [0:2];
  logic [15:0] q_hw [0:2];             // the Thumb halfword (offsets, the BL suffix)
  logic [4:0]  q_cls [0:2];
  logic [2:0]  q_kind [0:2];
  logic        q_pa [0:2];             // Thumb: r15 reads as (PC + 4) & ~3
  logic        f_ans, f_take, f_rew;
  assign f_ans  = f1_v && f1_ep == ep;
  assign f_take = f_ans && i_ok;
  assign f_rew  = f_ans && !i_ok;

  logic [31:0] r_tgt;                  // the redirect taken this cycle (oldest)
  logic        r_th;
  always_comb begin
    r_tgt = e_tgt; r_th = e_newt;
    if (m_rdr_t) begin r_tgt = m_tgt; r_th = m_newt; end
    if (w_rdr) begin r_tgt = w_tgt; r_th = w_newt; end
    r_tgt = r_th ? {r_tgt[31:1], 1'b0} : {r_tgt[31:2], 2'b00};
  end
  logic        fetch_en;
  logic [31:0] f_pc;
  logic        f_th;
  assign f_pc = flush ? r_tgt : fpc;
  assign f_th = flush ? r_th : fth;
  // queue room: entries plus the answer in flight (registered counts only); none behind a WFI
  assign fetch_en = run[0] && !halted && !rst && !(e_exec && eu.wfi) &&
                    (flush || (!(i_one && f1_v) && ({1'b0, q_n} + {2'b00, f1_v}) <= 3'd2));
  assign i_req  = fetch_en;
  assign i_tid  = 1'b0;
  assign i_priv = (cpsr[4:0] != M_USR);
  assign i_addr = {f_pc[31:2], 2'b00};
  assign i_addr_s = {fpc[31:2], 2'b00};
  assign i_addr_r = {r_tgt[31:2], 2'b00};
  assign i_rdr    = flush;

  // ---------------------------------------------------------------- D
  logic [31:0] h_w, h_pc;
  logic        h_th, h_ab, h_v;
  assign h_v  = q_n != 2'd0;
  assign h_pc = q_hpc;
  assign h_th = q_th[0];
  assign h_ab = q_ab[0];

  // the answer's halfword select, Thumb expansion and class, into the queue (not in front of D's decode: #1872
  // q_pc -> u_thumb -> class -> decode -> hazard -> issue -> queue, -4.53 ns)
  logic [15:0] a_hw, f_hw;
  logic [31:0] tx_arm, tx_boff, a_ins;
  logic [2:0]  tx_kind;
  logic        tx_pcalign;
  logic [4:0]  a_cls;
  // the halfword from arm9_mem (i_rhw: selected by f1_pc[1] before the way, RC12c-ns #2566 I-tag -> way -> i_rdata
  // -> a_hw -> u_thumb -> q_w -0.506 ns); the same function as f1_pc[1] ? i_rdata[31:16] : i_rdata[15:0]
  assign i_hsel = f1_pcl[1];
  assign a_hw = i_rhw;
  // synthesis translate_off
  always_ff @(posedge clk)
    if (!rst && i_rhw !== (f1_pc[1] ? i_rdata[31:16] : i_rdata[15:0]))
      $display("arm9_core: ERROR: i_rhw %h is not the answer's halfword %h at %0t", i_rhw,
               f1_pc[1] ? i_rdata[31:16] : i_rdata[15:0], $time);
  // synthesis translate_on
  arm_thumb u_thumb (.hw(a_hw), .v5(1'b1), .arm(tx_arm), .kind(tx_kind), .boff(tx_boff), .pcalign(tx_pcalign));
  // the condition field from arm9_mem's per-way decode (i_rtop), the rest from u_thumb (RC13b #2611 -0.510 ns)
  assign a_ins = f1_th ? {i_rtop[3:0], tx_arm[27:0]} : i_rdata;
  // synthesis translate_off
  always_ff @(posedge clk)
    if (!rst && f_take && f1_th && i_rtop !== {tx_kind, tx_arm[31:28]})   // (a refused answer reads 0)
      $display("arm9_core: ERROR: i_rtop %h is not u_thumb's kind / condition %h at %0t", i_rtop, {tx_kind, tx_arm[31:28]}, $time);
  // synthesis translate_on
  // Rebuild the translated Rd bits from the saved halfword at the head.
  // The I-cache way select no longer feeds these two bits through Thumb
  // expansion on their way into the three queue entries.
  logic [31:0] head_thumb;
  arm_thumb u_thumb_rd (.hw(f_hw), .v5(1'b1), .arm(head_thumb), .kind(), .boff(), .pcalign());
  assign h_w = {q_w[0][31:14], h_th ? head_thumb[13:12] : q_w[0][13:12], q_w[0][11:0]};
  wire [31:0] fill_word = {a_ins[31:14], i_rdata[13:12], a_ins[11:0]};
  // The two tail slots do not decode. Translate these bits of the
  // saved Thumb halfword as its slot becomes the head.
  wire [31:0] tail_word = q_w[q_rp ? 2 : 1];
  wire [15:0] tail_hw = q_hw[q_rp ? 2 : 1];
  logic [31:0] tail_thumb;
  logic        tail_pcalign;
  arm_thumb u_thumb_tail (.hw(tail_hw), .v5(1'b1), .arm(tail_thumb), .kind(), .boff(), .pcalign(tail_pcalign));
  // TLX (#4420: arm9_mem f_tg -> the way -> i_rhw -> u_thumb -> q_w[1], q_w[2], -0.380 ns, 19 of 22 endpoints; #4418 -> q_pa -0.426):
  // the ring needs no expansion on the way in, as the halfword is there too (q_hw) and registers are early
  wire         tail_th = q_th[q_rp ? 2 : 1];
`ifdef ARM9_TLX_MUT
  wire [31:0]  tail_exp = tail_th && !tail_hw[15] ? tail_thumb : tail_word;             // (mutant: the upper half's raw word taken for ARM code)
`else
  wire [31:0]  tail_exp = tail_th ? tail_thumb : tail_word;
`endif
  wire [31:0]  tail_next = TLX ? {tail_exp[31:14], tail_word[13:12], tail_exp[11:0]} :     // (bits 13:12: h_w has the head's own)
                                 {tail_word[31:7], tail_bits[1], tail_word[5:2], tail_bits[0], tail_word[0]};
  wire [1:0] tail_bits = q_th[q_rp ? 2 : 1] ? {tail_thumb[6], tail_thumb[1]}
                                            : {tail_word[6], tail_word[1]};
  assign f_hw  = q_hw[0];

  function automatic logic [4:0] arm_class(input logic [31:0] ins);
    logic [4:0] cls;
    cls = C_UND;
    if (ins[31:28] == 4'hF) begin
      if (ins[27:25] == 3'b101)                  cls = C_BLXI;
      else if (ins[27:26] == 2'b01 && ins[24] && ins[22] && ins[21:20] == 2'b01)
                                                 cls = C_NOP;   // PLD
      else                                       cls = C_UND;
    end else begin
      case (ins[27:25])
        3'b000: begin
          if (ins[7] && ins[4]) begin
            if (ins[6:5] == 2'b00) begin
              if (ins[24:22] == 3'b000)                            cls = C_MUL;
              else if (ins[24:23] == 2'b01)                        cls = C_MULL;
              else if (ins[24:23] == 2'b10 && ins[21:20] == 2'b00) cls = C_SWP;
              else                                                 cls = C_UND;
            end else if (!ins[20] && ins[6] && ins[12])  cls = C_UND;
            else                                         cls = C_HW;
          end else if (ins[24:23] == 2'b10 && !ins[20]) begin
            if (ins[7:4] == 4'b0000)                              cls = ins[21] ? C_MSR : C_MRS;
            else if (ins[7:4] == 4'b0001 && ins[22:21] == 2'b01)  cls = C_BX;
            else if (ins[7:4] == 4'b0001 && ins[22:21] == 2'b11)  cls = C_CLZ;
            else if (ins[7:4] == 4'b0011 && ins[22:21] == 2'b01)  cls = C_BLXR;
            else if (ins[7:4] == 4'b0101)                         cls = C_QOP;
            else if (ins[7:4] == 4'b0111 && ins[22:21] == 2'b01)  cls = C_BKPT;
            else if (ins[7] && !ins[4])                           cls = C_SMUL;
            else                                                  cls = C_UND;
          end else
            cls = C_DP;
        end
        3'b001: begin
          if (ins[24:23] == 2'b10 && !ins[20]) cls = ins[21] ? C_MSR : C_UND;
          else                                 cls = C_DP;
        end
        3'b010: cls = C_SDT;
        3'b011: cls = ins[4] ? C_UND : C_SDT;
        3'b100: cls = C_BLK;
        3'b101: cls = C_B;
        3'b110: cls = C_UND;
        default: begin
          if (ins[24])                            cls = C_SWI;
          else if (ins[4] && ins[11:8] == 4'hF)   cls = C_CP;
          else                                    cls = C_UND;
        end
      endcase
    end
    return cls;
  endfunction


  function automatic logic [4:0] popcnt16(input logic [15:0] x);
    logic [4:0] n;
    n = 5'd0;
    for (int i = 0; i < 16; i++) n = n + {4'd0, x[i]};
    return n;
  endfunction
  function automatic logic [3:0] lowest16(input logic [15:0] x);
    logic [3:0] r;
    r = 4'd0;
    for (int i = 15; i >= 0; i--) if (x[i]) r = i[3:0];
    return r;
  endfunction

  // the Thumb class from arm9_mem (i_rcls: decoded from each way's halfword in parallel with the tag compare and
  // selected by the hits, RC12c-full #2570 7asR I-tag -> way -> i_rhw -> thumb_class -> q_cls -1.044 ns); the same
  // as thumb_class(a_hw), checked below
  assign a_cls = f1_th ? i_rcls : arm_class(i_rdata);
  // synthesis translate_off
  // (only on a taken Thumb answer: refused answers are overwritten, and their class may differ: Zelda PH zph-intro had
  // ~16K such cycles in 2 frames, 0 on taken answers)
  always_ff @(posedge clk)
    if (!rst && f_take && f1_th && i_rcls !== thumb_class(a_hw))
      $display("arm9_core: ERROR: i_rcls %0d is not the halfword's Thumb class %0d at %0t", i_rcls, thumb_class(a_hw), $time);
  // synthesis translate_on

  // BTG (#4438: q_hw -> the offset's two 5-bit compares and three muxes -> the target's adder -> eu.imm, -0.782 ns; #4444: q_hpc -> h_pc + 4/8 ->
  // the same adder, -0.128). The target is read only for a B, a Thumb B<cond> (1101), B (11100) or BL prefix (11110): the halfword's bits 13 and
  // 12 tell the three apart. PC + 4/8 + offset is one carry-save row and one adder, not two adders in a row
  wire [31:0] btg_off = h_th ? (f_hw[13] ? (f_hw[12] ? {{9{f_hw[10]}}, f_hw[10:0], 12'h000} : {{20{f_hw[10]}}, f_hw[10:0], 1'b0}) :
                                           {{23{f_hw[7]}}, f_hw[7:0], 1'b0}) :
                               {{6{h_w[23]}}, h_w[23:0], (h_w[31:25] == 7'b1111101) & h_w[24], 1'b0};
  wire [31:0] btg_k   = {28'h0, !h_th, h_th, 2'b00};
  wire [31:0] btg_s   = h_pc ^ btg_off ^ btg_k;
`ifdef ARM9_BTG_MUT
  wire [31:0] btg_c   = {h_pc[30:0] & btg_off[30:0], 1'b0};                              // (mutant: the 4 / 8 makes no carry)
`else
  wire [31:0] btg_c   = {(h_pc[30:0] & btg_off[30:0]) | (btg_k[30:0] & (h_pc[30:0] | btg_off[30:0])), 1'b0};
`endif
  wire [31:0] btg_tgt = btg_s + btg_c;

  // D's sequencer, the Thumb BL prefix, the instruction's class and target
  logic [1:0]  ustep;
  logic [3:0]  rl_r;
  logic        bl_v;
  logic [31:0] bl_t;
  logic [31:0] c_ins, c_tgt;
  logic [4:0]  c_cls;
  logic [2:0]  c_kind;
  logic        c_bl2;                  // Thumb BL/BLX suffix right after its prefix: target known here
  logic [31:0] c_bl2t;
  always_comb begin
    logic [31:0] off;
    c_ins  = h_w;
    c_kind = q_kind[0];
    c_cls  = q_cls[0];
    if (h_th) begin                        // B (cond / not), the BL prefix's << 12 value
      if (f_hw[15:11] == 5'b11100)      off = {{20{f_hw[10]}}, f_hw[10:0], 1'b0};
      else if (f_hw[15:11] == 5'b11110) off = {{9{f_hw[10]}}, f_hw[10:0], 12'h000};
      else                              off = {{23{f_hw[7]}}, f_hw[7:0], 1'b0};
    end else
      off = {{6{h_w[23]}}, h_w[23:0], (h_w[31:25] == 7'b1111101) & h_w[24], 1'b0};
    c_tgt  = BTG ? btg_tgt : h_pc + (h_th ? 32'd4 : 32'd8) + off;
    c_bl2  = h_th && bl_v && (f_hw[15:11] == 5'b11111 || (f_hw[15:11] == 5'b11101 && !f_hw[0]));
    c_bl2t = (bl_t + {20'h0, f_hw[10:0], 1'b0}) & {30'h3FFFFFFF, f_hw[12], 1'b1};
  end

`ifndef SYNTHESIS
`ifndef ARM9_BTG_MUT
  // BTG: the target against PC + 4/8 + the offset by the whole halfword, wherever the decode reads it
  always_ff @(posedge clk)
    if (BTG && !rst && h_v && !h_ab && (c_cls == C_B || c_cls == C_BLXI || (c_cls == C_TBR && (c_kind == TK_B || c_kind == TK_BL1))) &&
        c_tgt !== h_pc + (h_th ? 32'd4 : 32'd8) +
                  (!h_th ? {{6{h_w[23]}}, h_w[23:0], (h_w[31:25] == 7'b1111101) & h_w[24], 1'b0} :
                   f_hw[15:11] == 5'b11100 ? {{20{f_hw[10]}}, f_hw[10:0], 1'b0} :
                   f_hw[15:11] == 5'b11110 ? {{9{f_hw[10]}}, f_hw[10:0], 12'h000} : {{23{f_hw[7]}}, f_hw[7:0], 1'b0}))
      $error("arm9_core BTG: target %h (pc %h, halfword %h, word %h)", c_tgt, h_pc, f_hw, h_w);
`endif
`endif

  // the uops in E, M, W (for the interlocks)
  logic        m_v, m_exec, m_ld, m_mulw, m_mflag, m_wen, m_wpc, m_ldbh, m_mem, m_mbub_x;
  logic [4:0]  m_wa;
  logic [3:0]  m_lw;
  logic        w_v, w_exec;

  logic        fresh, take_irq, take_fiq, inject, have, hold, d_go;
  assign fresh    = (ustep == 2'd0);
  assign take_fiq = fresh && !h_ab && fiq_r && !cpsr[6];
  assign take_irq = fresh && !h_ab && irq_r && !cpsr[7];
  assign inject   = h_v && (take_fiq || take_irq || h_ab);

  uop9_t       u, u0;
  logic        more;
  logic [1:0]  nstep;
  // D keeps a block transfer at the queue head until its last uop.
  // The cursor is the lowest remaining register, so the head still has
  // every remaining bit above it. It also supplies the initial list.
  // BRL (#4444: q_hw -> the head's second Thumb expansion -> the list -> its tests -> the decode's write register -> eu.wa, -0.845 ns, 5
  // endpoints, eleven cells): no Thumb block transfer has r12 or r13 in its list, so those two bits need no expansion (read for C_BLK alone)
  wire [15:0] rl_list = BRL ? {c_ins[15:14], q_w[0][13:12] & {2{!h_th}}, c_ins[11:0]} : c_ins[15:0];
  wire rl_first = ustep == 2'd0;
  logic [15:0] rl_after;
  always_comb
    for (int k = 0; k < 16; k++)
      rl_after[k] = rl_list[k] && (rl_first || rl_r < 4'(k));
  wire rl_last = rl_after == 16'h0;
  // BLK1: the list without its lowest register, and the forms whose first word goes with the address step (blk_mc: from
  // the instruction alone, so it holds at every step)
  wire [15:0] rl_rest = rl_list & (rl_list - 16'd1);
  // two registers or more: in one of three groups, or in two of them
  function automatic logic two6(input logic [5:0] x);
    return (x[0] && |x[5:1]) || (x[1] && |x[5:2]) || (x[2] && |x[5:3]) || (x[3] && |x[5:4]) || (x[4] && x[5]);   // (gates, no carry chain)
  endfunction
  wire [2:0] rl_any = {|rl_list[15:12], |rl_list[11:6], |rl_list[5:0]};
`ifdef ARM9_BRL_MUT
  wire rl_two = two6({3'b0, rl_any});                                        // (mutant: two registers of the same group are taken for one)
`else
  wire rl_two = two6({2'b0, rl_list[15:12]}) || two6(rl_list[11:6]) || two6(rl_list[5:0]) || two6({3'b0, rl_any});
`endif
  wire rl_more = BRL ? rl_two : rl_rest != 16'h0;
  wire blk_mc = BLK1 != 0 && c_cls == C_BLK && !c_ins[22] && c_ins[24] != c_ins[23] && rl_more &&
                (c_ins[20] ? (BLK1 & 2) != 0 && (!c_ins[21] || ((BB || rl_list[15]) && !rl_list[c_ins[19:16]])) : (BLK1 & 1) != 0);
  wire blk_mg = blk_mc && rl_first;
  wire rl_pc_only = rl_r == 4'd15;
  // fwb_q: the block transfer's ARMv5 base-writeback test (W set, the base in the list, and either the base alone or a
  // register above it), registered from the head's word every clock. Both decodes read it only at ustep 1..3: D has then
  // held the same head since the clock before (the head pops at the last uop; ustep moves only with d_go or a flush,
  // which clears it), so fwb_q is the current word's test (checked below). This takes the variable shift (rl_list >> rn)
  // off q_hw[0] -> rl_list -> fwb -> pop / oh_c / rl_r / q_pa (#3982, #3985, #3987: -0.25..-0.46 ns).
  wire [3:0] fwb_rn = c_ins[19:16];
  // (with the base in the list: "alone" is no register below and none above, so the test is a register above or none
  // below: two masked ORs, no shift and no decoder compare; aa-grind 2026-12-19)
  wire fwb_above = |(rl_list & (16'hFFFE << fwb_rn));
  wire fwb_below = |(rl_list & ~(16'hFFFF << fwb_rn));
`ifdef ARM9_TLDM_MUT
  wire fwb_now = c_ins[21] && rl_list[fwb_rn] && (fwb_above || !fwb_below);     // (mutant, as before 2026-12-23: a Thumb LDMIA's loaded base overwritten)
`else
  // (Thumb never writes the base back when it is in the list: ARM ARM, LDMIA (1); GBATEK, THUMB.15)
  wire fwb_now = c_ins[21] && !h_th && rl_list[fwb_rn] && (fwb_above || !fwb_below);
`endif
  logic fwb_q;
  always_ff @(posedge clk)
`ifdef ARM9_FWB_MUT
    fwb_q <= 1'b0;                     // (mutant: the writeback test never set)
`else
    fwb_q <= fwb_now;
`endif
`ifndef SYNTHESIS
`ifndef ARM9_FWB_MUT
  always_ff @(posedge clk)
    if (!rst && c_cls == C_BLK && ustep != 2'd0 && fwb_q !== fwb_now)
      $error("arm9_core: the registered block writeback test (%b) differs from the head's (%b), pc %h", fwb_q, fwb_now, h_pc);
`endif
`endif
  logic [3:0]  nrl_r;
  assign nrl_r = ((rl_first && rl_list == 16'h0) || (!rl_first && rl_pc_only))
                 ? 4'd15 : lowest16(rl_after);

  // BRL: the register the first word goes to (an LDM's address step with its first word: blk_mg), logical and physical, and its select.
  // They enter the decode's write register at its end
  logic       brl_sel;
  logic [3:0] brl_lw;
  logic [4:0] brl_wa;
  generate if (BRL) begin : g_brl
    (* keep = 1 *) wire       k_sel = blk_mg && c_ins[20] && !(h_ab || take_fiq || take_irq);
    (* keep = 1 *) wire [3:0] k_lw = lowest16(rl_list);
    assign brl_sel = k_sel; assign brl_lw = k_lw; assign brl_wa = phys_regk(k_lw, mcl);
`ifndef SYNTHESIS
`ifndef ARM9_BRL_MUT
    always_ff @(posedge clk) if (!rst && h_v && c_cls == C_BLK) begin
      if (rl_list !== c_ins[15:0] || rl_two !== (rl_rest != 16'h0)) $error("arm9_core BRL: list %h (%b), not %h (pc %h)", rl_list, rl_two, c_ins[15:0], h_pc);
      if (k_sel && k_lw !== nrl_r) $error("arm9_core BRL: first register r%0d, not r%0d (pc %h)", k_lw, nrl_r, h_pc);
    end
`endif
`endif
  end else begin : g_brl
    assign brl_sel = 1'b0; assign brl_lw = 4'd0; assign brl_wa = 5'd0;
  end endgenerate

  // the head's PC + 4/8 and + 2/4, one adder each: the decode's and the queue's next head (aa-grind 2026-12-19)
  wire  [31:0] pc8_h = h_pc + (h_th ? 32'd4 : 32'd8);
  wire  [31:0] link4_h = h_pc + (h_th ? 32'd2 : 32'd4);
  always_comb begin
    logic [31:0] ins;
    logic [3:0]  rn, rd, rs, rm;
    logic [31:0] pc8, link4;
    logic        is_load, is_store;
    logic [1:0]  lsize;
    logic        lsigned;
    logic [15:0] list, rl0;
    logic [4:0]  cnt, bmode, mode;
    logic [2:0]  bcl, c_bank, w_bank;
    logic        ubank, base_in, fwb, lastx;
    logic [3:0]  r;
    logic [4:0]  emode;
    logic [31:0] evec;
    logic        exc_any, pre, wb, acc;
    logic [4:0]  cls;

    pre = 1'b0; wb = 1'b0; acc = 1'b0;
    list = 16'h0; rl0 = 16'h0; cnt = 5'd0; bmode = M_USR; bcl = 3'd0; c_bank = mcl; w_bank = mcl;
    ubank = 1'b0; base_in = 1'b0; fwb = 1'b0; lastx = 1'b0; r = 4'd0;
    is_load = 1'b0; is_store = 1'b0; lsize = MS_W; lsigned = 1'b0;

    ins  = c_ins;
    cls  = c_cls;
    mode = cpsr[4:0];
    rn   = ins[19:16];
    rd   = ins[15:12];
    rs   = ins[11:8];
    rm   = ins[3:0];
    pc8  = pc8_h;
    link4 = link4_h;

    u = '0;
    more = 1'b0;
    nstep = 2'd0;

    u.valid = h_v;
    u.cond  = ins[31:28];
    u.thumb = h_th;
    u.pc    = h_pc;
    u.pcv   = q_pa[0] ? {pc8[31:2], 2'b00} : pc8;
    u.pcv_c = h_pc + 32'd12;
    u.ra    = phys_regk(rn, mcl); u.la = rn;
    u.rb    = phys_regk(rm, mcl); u.lb = rm;
    u.lc = rs;
    u.a_pc  = (rn == 4'hF);
    u.b_pc  = (rm == 4'hF);
    u.c_pc  = (rs == 4'hF);
    u.sh_type = SH_LSL;
    u.link  = link4;
    u.ua    = 1'b1;
    u.ub    = 1'b1;

    exc_any = 1'b0;
    emode = M_UND;
    evec = 32'h4;

    // Fields read only under their own class, set from the word for every class (aa-grind 2026-12-19: no class
    // decode in front of their eu flops): cp_op only with a CP request (C_CP), msr_mask only by an MSR in M,
    // mul_xh/yh only in MK_XY/MK_WY (C_SMUL), mul_signed only in MK_32 (C_MULL; C_MUL's ins[22] is 0)
`ifdef A9_UOPF_MUT
    u.mul_signed = ins[21];               // (mutant: SMULL/SMLAL by the accumulate bit)
`else
    u.mul_signed = ins[22];
`endif
    u.mul_xh = ins[5]; u.mul_yh = ins[6];
    u.msr_mask = ins[19:16];
    u.cp_op = {2'b00, ins[23:21], ins[19:16], ins[3:0], ins[7:5]};
    // the memory and multiply sub-decode from the word for every class too (aa-grind 2026-12-19), each read only
    // under its own class: mul_kind under mul_start, macc under mul_start or mulhi (MUL/MULL have ins[4] 1, SMUL 0);
    // msize by a request's byte enables / data and by M's load format, msigned by M's B/H load format and by CP
    // (cp_we, m_ld's MRC test), norot by M's load alignment, ldbh by h_bh under a load: SDT ins[22] B; SWP (6:5 00)
    // ins[22]; LDRH/LDRSH H, LDRSB B (ins[20]); STRH H; LDRD/STRD, LDM/STM/CP (ins[27]) W; norot for LDRD, LDM, MRC
    u.mul_kind = ins[4] ? MK_32 : (ins[22:21] == 2'b01) ? MK_WY : MK_XY;
    u.macc     = ins[4] ? ins[21] : !(ins[22:21] == 2'b11 || (ins[22:21] == 2'b01 && ins[5]));
    u.msigned  = ins[27] ? !ins[20] : (!ins[26] && ins[6]);
    u.norot    = ins[27] || (!ins[26] && ins[6:5] != 2'b00 && !ins[20]);
`ifdef A9_LDBH_MUT
    u.ldbh     = (ins[26] || ins[6:5] == 2'b00) ? ins[22] : ins[20];                         // (mutant: LDM^ a byte load)
`else
    u.ldbh     = !ins[27] && ((ins[26] || ins[6:5] == 2'b00) ? ins[22] : ins[20]);
`endif
`ifdef A9_MSZ_MUT
    u.msize    = ins[27] ? MS_W : (ins[26] || ins[6:5] == 2'b00) ? (ins[22] ? MS_B : MS_W) :
                 ins[20] ? ((ins[6:5] == 2'b10) ? MS_B : MS_H) : (ins[5] ? MS_H : MS_W);      // (mutant: STRD halfwords)
`else
    u.msize    = ins[27] ? MS_W : (ins[26] || ins[6:5] == 2'b00) ? (ins[22] ? MS_B : MS_W) :
                 ins[20] ? ((ins[6:5] == 2'b10) ? MS_B : MS_H) : ((ins[6:5] == 2'b01) ? MS_H : MS_W);
`endif

    case (cls)
      C_DP: begin
        u.alu = {1'b0, ins[24:21]};
        u.ua = ins[24:21] != 4'hD && ins[24:21] != 4'hF;   // MOV/MVN read no Rn
        if (ins[25]) begin
          u.b_imm = 1'b1;
          u.imm = {24'h0, ins[7:0]};
          u.sh_type = SH_ROR;
          u.sh_amt = {3'b000, ins[11:8], 1'b0};
        end else if (ins[4]) begin
          // register-specified shift: Rs into temp_amt first (the DS: 2 cycles)
          u.sh_type = {1'b0, ins[6:5]};
          u.pcv = u.pcv_c;                       // h_pc + 12
          if (ustep == 2'd0) begin
            u.amt_save = 1'b1;
            u.alu = AL_MOV;
            more = 1'b1; nstep = 2'd1;
          end else begin
            u.sh_reg = 1'b1;
          end
        end else begin
          u.sh_type = {1'b0, ins[6:5]};
          u.sh_amt = {3'b000, ins[11:7]};
          if (ins[6:5] != 2'b00 && ins[11:7] == 5'd0) begin
            if (ins[6:5] == 2'b11) u.sh_type = SH_RRX;
            else                   u.sh_amt = 8'd32;
          end
        end
        if (!u.amt_save) begin
          u.flags = ins[20] ? FL_DP : FL_NONE;
          if (ins[24:23] == 2'b10) begin
          end else if (rd == 4'hF) begin
            u.rdr = RD_ALU;
            u.pct = PT_KEEP;
            if (ins[20]) begin
              u.restore = 1'b1;
              u.flags = FL_NONE;
            end else if (ins[24:21] == 4'hD && !ins[25] && !ins[4] && ins[11:4] == 8'h00)
              u.rdx = 1'b1;                      // MOV pc, Rm: the target is operand B
          end else begin
            u.wen = 1'b1;
            u.lw = rd;
          end
        end
      end

      C_MRS: begin
        u.ua = 1'b0; u.ub = 1'b0;
        u.alu = AL_PSR;
        u.psr_spsr = ins[22];
        u.wen = (rd != 4'hF);
        u.lw = rd;
      end

      C_MSR: begin
        u.ua = 1'b0;
        u.alu = AL_MOV;
        u.msr = 1'b1;
        u.psr_spsr = ins[22];
        u.rdr = RD_LINK;                         // flush: the mode may change
        if (ins[25]) begin
          u.b_imm = 1'b1;
          u.imm = {24'h0, ins[7:0]};
          u.sh_type = SH_ROR;
          u.sh_amt = {3'b000, ins[11:8], 1'b0};
        end
      end

      C_MUL: begin                                // MUL/MLA: one uop, E busy two clocks
        u.mul_start = 1'b1;
        u.mulw = 1'b1; u.mflag = ins[20]; u.mbub = 1'b1;
        u.ra = phys_regk(rm, mcl); u.la = rm;  u.a_pc = 1'b0;
        u.rb = phys_regk(rs, mcl); u.lb = rs;  u.b_pc = 1'b0;
        u.lc = rd;  u.c_pc = 1'b0;     // the accumulator (Rn, bits 15:12)
        u.wen = (rn != 4'hF);
        u.lw = rn;                      // Rd is bits 19:16
      end

      C_MULL: begin                               // UMULL/SMULL/UMLAL/SMLAL: RdLo, then RdHi; three clocks
        u.mulw = 1'b1;
        if (ustep == 2'd0) begin
          u.mul_start = 1'b1;
          u.mlong = 1'b1;
          u.ra = phys_regk(rm, mcl); u.la = rm;  u.a_pc = 1'b0;
          u.rb = phys_regk(rs, mcl); u.lb = rs;  u.b_pc = 1'b0;
          u.lc = rd;  u.c_pc = 1'b0;   // RdLo (accumulate)
          u.wen = (rd != 4'hF);
          u.lw = rd;
          more = 1'b1; nstep = 2'd1;
        end else begin
          u.ua = 1'b0; u.ub = 1'b0;
          u.mulhi = 1'b1; u.mlong = 1'b1;
          u.mflag = ins[20]; u.mbub = 1'b1;
          u.lc = rn;  u.c_pc = 1'b0;   // RdHi (accumulate)
          u.wen = (rn != 4'hF);
          u.lw = rn;
        end
      end

      C_SMUL: begin
        u.mulw = 1'b1;
        if (ins[22:21] == 2'b10) begin            // SMLALxy: RdLo, then RdHi
          u.mlong = 1'b1;
          if (ustep == 2'd0) begin
            u.mul_start = 1'b1;
            u.ra = phys_regk(rm, mcl); u.la = rm;  u.a_pc = 1'b0;
            u.rb = phys_regk(rs, mcl); u.lb = rs;  u.b_pc = 1'b0;
            u.lc = rd;  u.c_pc = 1'b0;
            u.wen = (rd != 4'hF);
            u.lw = rd;
            more = 1'b1; nstep = 2'd1;
          end else begin
            u.ua = 1'b0; u.ub = 1'b0;
            u.mulhi = 1'b1;
            u.lc = rn;  u.c_pc = 1'b0;
            u.wen = (rn != 4'hF);
            u.lw = rn;
          end
        end else begin
          // SMLAxy (00), SMLAWy (01, bit 5 = 0), SMULWy (01, bit 5 = 1), SMULxy (11)
          acc = (ins[22:21] == 2'b00) || (ins[22:21] == 2'b01 && !ins[5]);
          u.mul_start = 1'b1;
          u.mq = acc;
          u.ra = phys_regk(rm, mcl); u.la = rm;  u.a_pc = 1'b0;
          u.rb = phys_regk(rs, mcl); u.lb = rs;  u.b_pc = 1'b0;
          u.lc = rd;  u.c_pc = 1'b0;
          u.wen = (rn != 4'hF);
          u.lw = rn;
        end
      end

      C_SWP: begin
        u.ub = 1'b0;
        u.ua = (ustep == 2'd0);
        u.maddr = MA_A;
        if (ustep == 2'd0) begin
          u.mem = MO_LOAD;
          u.lc = rm;
          u.c_pc = (rm == 4'hF);
          u.st_save = 1'b1;
          u.wsrc = WS_MEM;
          u.wen = (rd != 4'hF);
          u.lw = rd;
          more = 1'b1; nstep = 2'd1;
        end else begin
          u.mem = MO_STORE;
          u.st_temp = 1'b1;
        end
      end

      C_HW, C_SDT: begin
        pre = ins[24];
        wb  = !pre || ins[21];
        u.alu = ins[23] ? AL_ADD : AL_SUB;
        if (cls == C_HW) begin
          if (ins[22]) begin
            u.b_imm = 1'b1;
            u.imm = {24'h0, ins[11:8], ins[3:0]};
          end
          if (ins[20]) begin
            is_load = 1'b1;
            lsize = (ins[6:5] == 2'b10) ? MS_B : MS_H;
            lsigned = ins[6];
          end else if (ins[6:5] == 2'b01) begin
            is_store = 1'b1;
            lsize = MS_H;
          end
        end else begin
          if (!ins[25]) begin
            u.b_imm = 1'b1;
            u.imm = {20'h0, ins[11:0]};
          end else begin
            u.sh_type = {1'b0, ins[6:5]};
            u.sh_amt = {3'b000, ins[11:7]};
            if (ins[6:5] != 2'b00 && ins[11:7] == 5'd0) begin
              if (ins[6:5] == 2'b11) u.sh_type = SH_RRX;
              else                   u.sh_amt = 8'd32;
            end
          end
          lsize = ins[22] ? MS_B : MS_W;
          is_load = ins[20];
          is_store = !ins[20];
        end

        if (is_load) begin
          if (!wb || ustep != 2'd0 || (BB && rd != 4'hF)) begin
            u.mem = MO_LOAD;
            u.maddr = (wb && ustep != 2'd0) ? MA_TADDR : pre ? MA_SUM : MA_A;
            u.bwen = BB && wb && ustep == 2'd0 && rn != 4'hF && rn != rd;   // (a load into the base register wins)
            u.wsrc = WS_MEM;
            if (rd == 4'hF) begin
              u.wpc = 1'b1;
              u.pct = PT_DATA0;
            end else begin
              u.wen = 1'b1;
              u.lw = rd;
            end
          end else begin
            // base writeback first, so a load into the base register wins
            u.maddr = pre ? MA_SUM : MA_A;
            u.taddr = TA_ADDR;
            u.wen = (rn != 4'hF);
            u.lw = rn;
            more = 1'b1; nstep = 2'd1;
          end
        end else if (is_store) begin
          u.mem = MO_STORE;
          u.maddr = pre ? MA_SUM : MA_A;
          u.lc = rd;
          u.c_pc = (rd == 4'hF);
          u.wen = wb && (rn != 4'hF);
          u.lw = rn;
        end else if (!ins[5]) begin
          // LDRD: address (+ writeback), Rd, Rd+1
          if (ustep == 2'd0) begin
            u.maddr = pre ? MA_SUM : MA_A;
            u.taddr = TA_ADDR;
            u.wen = wb && (rn != 4'hF);
            u.lw = rn;
            more = 1'b1; nstep = 2'd1;
          end else begin
            u.mem = MO_LOAD;
            u.maddr = MA_TADDR;
            u.taddr = TA_NEXT;
            u.wsrc = WS_MEM;
            u.wen = 1'b1;
            u.lw = (ustep == 2'd1) ? rd : {rd[3:1], 1'b1};   // (phys_reg(.., mode) == phys_regk(.., mcl): the mcl invariant)
            more = (ustep == 2'd1);
            nstep = 2'd2;
          end
        end else begin
          // STRD: Rd (+ writeback), Rd+1
          u.mem = MO_STORE;
          if (ustep == 2'd0) begin
            u.maddr = pre ? MA_SUM : MA_A;
            u.taddr = TA_NEXT;
            u.lc = rd;
            u.c_pc = 1'b0;
            u.wen = wb && (rn != 4'hF);
            u.lw = rn;
            more = 1'b1; nstep = 2'd1;
          end else begin
            u.maddr = MA_TADDR;
            u.lc = {rd[3:1], 1'b1};
            u.c_pc = (rd[3:1] == 3'b111);
          end
        end
      end

      C_BLK: begin
        u.ub = 1'b0;
        u.ua = (ustep == 2'd0);
        // steps: 0 address, 1 transfers, 2 final base writeback (ARMv5 LDM
        // with the base in the list), 3 the PC load after that writeback
        rl0 = rl_list;                 // (ins[15:0])
        list = rl0;
        cnt = (rl0 == 16'h0) ? 5'd16 : popcnt16(rl0);
        ubank = ins[22] && !(ins[20] && list[15]);
        bmode = ubank ? M_USR : mode;
        bcl = ubank ? 3'd0 : mcl;
        base_in = rl0[rn];
        fwb = fwb_q;                   // (read at ustep 1..3 only: fwb_q above)
        if (ustep == 2'd0) begin
          u.b_imm = 1'b1;
          u.imm = {25'h0, cnt, 2'b00};
          u.alu = ins[23] ? AL_ADD : AL_SUB;
          u.taddr = TA_BLOCK;
          u.blk_u = ins[23];
          u.blk_pu = (ins[24] == ins[23]);
          u.lw = rn;
          if (ins[20]) u.wen = ins[21] && !base_in;
          else         u.wen = ins[21] && (list == 16'h0);
          if (list != 16'h0) begin
            more = 1'b1; nstep = 2'd1;
          end
          if (blk_mg) begin
            u.blk_pu = 1'b1;                // the next word is 4 after this one
            u.maddr = ins[23] ? MA_A : MA_SUM;
            u.wen = ins[20];
            if (ins[20]) begin
              u.mem = MO_LOAD;
              u.mseq = 1'b1;
              u.mcnt = |cnt[4:3] ? 4'd8 : cnt[3:0];
              u.wsrc = WS_MEM;
              if (!BRL) u.lw = nrl_r;         // (BRL: at the end)
              u.bwen = BB && ins[21];         // (the base isn't in the list: blk_mc)
            end else begin
              u.mem = MO_STORE;
              u.lc = nrl_r;
`ifndef ARM9_BLKPC_MUT
              u.c_pc = 1'b0;                  // (the default takes list bits 11:8, r8-r11, for an Rs of 15; the list has another word, so this one is never the PC)
`endif
            end
          end
        end else if (ustep == 2'd2 || (ustep == 2'd1 && ins[20] && fwb && rl_pc_only)) begin
          u.wen = 1'b1;
          u.wsrc = WS_TWB;
          u.lw = rn;
          more = ustep == 2'd1;
          nstep = 2'd3;
        end else begin
          r = rl_r;
          lastx = rl_last;
          u.maddr = MA_TADDR;
          u.taddr = TA_NEXT;
          if (ins[20]) begin
            u.mem = MO_LOAD;
            u.mseq = !lastx;
            u.wsrc = WS_MEM;
            if (r == 4'hF) begin
              u.wpc = 1'b1;
              u.restore = ins[22];
              u.pct = !ins[22] ? PT_DATA0 : PT_KEEP;
              if (!BB && blk_mc && ins[21]) begin u.wen = 1'b1; u.lw = rn; end    // BLK1: the base (rf_wd: temp_wb)
            end else begin
              u.wen = 1'b1;
              u.lw = r; w_bank = bcl;
            end
            more = !lastx || (fwb && ustep == 2'd1);
            nstep = lastx ? 2'd2 : 2'd1;
          end else begin
            u.mem = MO_STORE;
            u.lc = r; c_bank = bcl;
            u.c_pc = (r == 4'hF);
            u.wen = ins[21] && lastx;
            u.wsrc = WS_TWB;
            u.lw = rn;
            more = !lastx;
            nstep = 2'd1;
          end
        end
      end

      C_B, C_BLXI: begin
        u.ua = 1'b0; u.ub = 1'b0;
        u.imm = c_tgt;
        u.rdr = RD_IMM;
        if (cls == C_BLXI) begin
          u.cond = 4'hE;
          u.set_thumb = 1'b1;
        end
        if (ins[24] || cls == C_BLXI) begin
          u.wen = 1'b1;
          u.wsrc = WS_LINK;
          u.lw = 4'hE;
        end
      end

      C_TBR: begin
        u.ua = 1'b0; u.ub = 1'b0;
        if (BTG) begin                         // (#4442: q_kind -> u.la -> the bypass compares -> oh_a, -0.846 ns; only a BL suffix reads A)
          u.ra = phys_regk(4'hE, mcl); u.la = 4'hE;
          u.a_pc = 1'b0;
        end
        case (c_kind)
          TK_B: begin
            u.imm = c_tgt;
            u.rdr = RD_IMM;
          end
          TK_BL1: begin
            u.wen = 1'b1;
            u.wsrc = WS_LINK;
            u.lw = 4'hE;
            u.link = c_tgt;
          end
          default: begin                       // BL / BLX suffix
            u.ra = phys_regk(4'hE, mcl); u.la = 4'hE;
            u.a_pc = 1'b0;
            u.ua = !c_bl2;
            u.b_imm = 1'b1;
            u.imm = {20'h0, ins[10:0], 1'b0};
            u.alu = AL_ADD;
            if (c_bl2) begin                   // right after its prefix: the target is known
              u.imm = c_bl2t;
              u.rdr = RD_IMM;
              u.clr_thumb = (c_kind == TK_BLX2);
            end else begin                     // on its own (an interrupt came between the halves): lr + offset
              u.rdr = RD_ALU;
              u.pct = (c_kind == TK_BLX2) ? PT_ARM : PT_KEEP;
              u.clr_thumb = (c_kind == TK_BLX2);   // the CPSR's T too, not only the fetch (White 2's import: the ARM
                                                   // routine behind it ran as Thumb from the next redirect on)
            end
            u.wen = 1'b1;
            u.wsrc = WS_LINK;
            u.lw = 4'hE;
            u.link = link4 | 32'h1;
          end
        endcase
      end

      C_BX, C_BLXR: begin
        u.ua = 1'b0;
        u.alu = AL_MOV;
        u.rdr = RD_ALU;
        u.rdx = 1'b1;
        u.pct = PT_DATA0;
        if (cls == C_BLXR) begin
          u.wen = 1'b1;
          u.wsrc = WS_LINK;
          u.lw = 4'hE;
          u.link = h_th ? (link4 | 32'h1) : link4;
        end
      end

      C_CLZ: begin
        u.ua = 1'b0;
        u.alu = AL_CLZ;
        u.wen = (rd != 4'hF);
        u.lw = rd;
      end

      C_QOP: begin
        u.alu = ins[21] ? AL_QSUB : AL_QADD;
        u.qdbl = ins[22];
        u.wen = (rd != 4'hF);
        u.lw = rd;
      end

      C_CP: begin
        u.ua = 1'b0; u.ub = 1'b0;
        u.mem = MO_CP;
        u.lc = rd;
        u.c_pc = (rd == 4'hF);
        u.wsrc = WS_MEM;
        u.wen = ins[20] && (rd != 4'hF);
        u.lw = rd;
        if (!ins[20] && ins[19:16] == 4'd7 && ((ins[3:0] == 4'd0 && ins[7:5] == 3'd4) ||
                                               (ins[3:0] == 4'd8 && ins[7:5] == 3'd2))) begin
          u.wfi = 1'b1;
          u.rdr = RD_LINK;
        end
      end

      C_SWI: begin
        exc_any = 1'b1; emode = M_SVC; evec = 32'h08;
      end
      C_BKPT: begin
        exc_any = 1'b1; emode = M_ABT; evec = 32'h0C; u.link = h_th ? pc8 : link4; u.cond = 4'hE;   // h_pc + 4 (aa-grind 2026-12-19: no own incrementer)
      end
      C_UND: begin
        exc_any = 1'b1; emode = M_UND; evec = 32'h04;
        if (c_kind == TK_UND || ins[31:28] == 4'hF) u.cond = 4'hE;
      end
      default: u.cond = 4'hF;                  // C_NOP: never
    endcase

    if (exc_any) begin
      u.exc = 1'b1;
      u.exc_mode = emode;
      u.wen = 1'b1;
      u.wsrc = WS_LINK;
      u.lw = 4'hE; w_bank = mclass(emode);
      u.mem = MO_NONE;
      u.wpc = 1'b0;
      u.restore = 1'b0;
      u.flags = FL_NONE;
      u.rdr = RD_IMM;
      u.rdx = 1'b0;
      u.imm = (hivecs[0] ? 32'hFFFF0000 : 32'h0) + evec;
      more = 1'b0;
    end
    if (u.maddr == MA_TADDR || u.wsrc == WS_TWB) begin u.ua = 1'b0; u.ub = 1'b0; end
    if (exc_any) begin u.ua = 1'b0; u.ub = 1'b0; end
    u.last = !more;
    // Select the port-C index and bank before mapping to the physical RF.
    u.rc = phys_regk(u.lc, c_bank);
    // The write register mapped once from the logical one (aa-grind 2026-12-19: every case set wa and lw as a pair)
`ifdef A9_WA_MUT
    u.wa = phys_regk(u.lw, mcl);         // (mutant: LDM^'s user bank and the exception bank lost)
`else
    u.wa = phys_regk(u.lw, w_bank);
`endif
    u.lbw = rn; u.bwa = phys_regk(rn, mcl);
    u0 = u;
    if (h_ab || take_fiq || take_irq) begin
      // The decode's uop with the exception's fields written over it (aa-grind 2026-12-19: batch 4 kept the operand
      // fields; the rest are kept too). Every field not written here reaches only a don't-care result: its write is
      // WS_LINK (e_wd_sum 0), its target RD_IMM, no flags (e_afl_ns has !eu.exc, the exc arm writes e_cpsr_n), no
      // memory or CP request (maddr, msize, msigned, norot, ldbh, blk_*: m_ld 0), no multiply (mul_*, macc, mlong;
      // mulhi is 0 at ustep 0), pct only under rdx / m_rdalu / w_wpc, psr_user(u) is 1 through exc, st_temp 0 at
      // ustep 0, and amt_save's temp_amt is reread by the interrupted instruction's own step 0 after the return
      u.ua = 1'b0; u.ub = 1'b0; u.st_save = 1'b0;          // (simulation readers: as before)
`ifndef A9_INJOP_MUT
      u.mem = MO_NONE;                    // (mutant: the interrupted instruction's memory access kept)
`endif
      u.taddr = TA_NONE; u.wpc = 1'b0; u.rdx = 1'b0; u.bwen = 1'b0;
      u.mul_start = 1'b0; u.mulw = 1'b0; u.mflag = 1'b0; u.mq = 1'b0; u.mbub = 1'b0;
      u.msr = 1'b0; u.restore = 1'b0; u.set_thumb = 1'b0; u.clr_thumb = 1'b0; u.wfi = 1'b0;
      emode = h_ab ? M_ABT : take_fiq ? M_FIQ : M_IRQ;
      evec  = h_ab ? 32'h0C : take_fiq ? 32'h1C : 32'h18;
      u.valid = h_v;
      u.thumb = h_th;
      u.pc = h_pc;
      u.exc_f = !h_ab && take_fiq;
`ifdef A9_ELINK_MUT
      u.link = link4;                     // (mutant: Thumb's return two bytes short)
`else
      u.link = h_th ? pc8 : link4;        // h_pc + 4 from the decode's two adders (aa-grind 2026-12-19)
`endif
      u.cond = 4'hE;
      u.exc = 1'b1;
      u.exc_mode = emode;
      u.wen = 1'b1;
      u.wsrc = WS_LINK;
      u.wa = phys_reg(4'hE, emode); u.lw = 4'hE;
      u.rdr = RD_IMM;
      u.imm = (hivecs[0] ? 32'hFFFF0000 : 32'h0) + evec;
      u.last = 1'b1;
    end
    if (brl_sel) begin u.lw = brl_lw; u.wa = brl_wa; end
  end

  // The instruction has more uops after this one: from the head's bits and D's registers only, not through the
  // decode (#1896-#1898: q_cls -> decode -> more -> pop -> the queue, -0.9 ns); the decode's more is checked
  logic mf;
  always_comb begin
    logic [31:0] i;
    logic [15:0] rl0;
    logic [3:0]  rn;
    logic        wb, fwb, lastx;
    i = c_ins; rl0 = rl_list; rn = i[19:16];
    wb = !i[24] || i[21];
    lastx = rl_last;
    fwb = fwb_q;                       // (read at ustep 1..3 only)
    mf = 1'b0;
    case (c_cls)
      C_DP:   mf = i[4] && !i[25] && ustep == 2'd0;
      C_MULL: mf = ustep == 2'd0;
      C_SMUL: mf = i[22:21] == 2'b10 && ustep == 2'd0;
      C_SWP:  mf = ustep == 2'd0;
      C_SDT:  mf = i[20] && wb && ustep == 2'd0 && !(BB && i[15:12] != 4'hF);
      C_HW: begin
        if (i[20])                    mf = wb && ustep == 2'd0 && !(BB && i[15:12] != 4'hF);   // LDRH/LDRSB/LDRSH
        else if (i[6:5] == 2'b01)     mf = 1'b0;                           // STRH
        else if (!i[5])               mf = ustep != 2'd2;                  // LDRD: address, Rd, Rd+1
        else                          mf = ustep == 2'd0;                  // STRD
      end
      C_BLK: begin
        if (ustep == 2'd0)
          mf = rl0 != 16'h0;
        else if (ustep == 2'd2 || (ustep == 2'd1 && i[20] && fwb && rl_pc_only))
          mf = ustep == 2'd1;
        else if (i[20])
          mf = !lastx || (fwb && ustep == 2'd1);
        else
          mf = !lastx;
      end
      default: mf = 1'b0;
    endcase
  end
`ifndef SYNTHESIS
`ifndef SYNTHESIS
  // an injected exception's uop keeps the decode's fields (mulhi, st_temp among them): it is always a step-0 uop
  always_ff @(posedge clk) if (!rst && inject && (ustep != 2'd0 || u0.mulhi || u0.st_temp))
    $error("arm9_core: an exception injected at step %0d (mulhi %b st_temp %b, pc %h)", ustep, u0.mulhi, u0.st_temp, h_pc);
`endif
  always_ff @(posedge clk)
    if (!rst && h_v && !inject && mf !== more)
      $error("arm9_core: the head's uop count (%b) differs from the decode's (%b), pc %h", mf, more, h_pc);
`endif

  // The registers this uop reads, from the instruction's fields (flagged by class and step), not through the
  // decode's port mapping (#1906: decode -> u.la/u.lb -> compare -> have -> pop, -1.51 ns). A superset of the
  // decode's reads (rd_reg, checked in simulation), so it never misses a hazard.
  logic rF;                            // BLK1: an STM's first list register, with the base
  logic rN, rD, rS, rM, rL, rLR, rD1;  // Rn, Rd, Rs, Rm, the LDM/STM list register, LR, {Rd[3:1], 1}
  always_comb begin
    logic [31:0] i;
    logic        st;
    i = c_ins;
    rF = 1'b0; rN = 1'b0; rD = 1'b0; rS = 1'b0; rM = 1'b0; rL = 1'b0; rLR = 1'b0; rD1 = 1'b0;
    case (c_cls)
      C_DP:   begin rN = i[24:21] != 4'hD && i[24:21] != 4'hF; rM = !i[25]; rS = !i[25] && i[4] && ustep == 2'd0; end
      C_MSR:  rM = !i[25];
      C_MUL:  begin rM = 1'b1; rS = 1'b1; rD = i[21]; end
      C_MULL: if (ustep == 2'd0) begin rM = 1'b1; rS = 1'b1; rD = i[21]; end else rN = i[21];
      C_SMUL: if (ustep == 2'd0) begin rM = 1'b1; rS = 1'b1; rD = 1'b1; end else rN = 1'b1;
      C_SWP:  if (ustep == 2'd0) begin rN = 1'b1; rM = 1'b1; end
      C_SDT:  if (ustep == 2'd0) begin rN = 1'b1; rM = i[25]; rD = !i[20]; end
      C_HW: begin
        st = !i[20] && i[6:5] == 2'b01;
        if (ustep == 2'd0) begin rN = 1'b1; rM = !i[22]; rD = st || (!i[20] && i[6:5] == 2'b11); end
        else if (!i[20] && i[6:5] == 2'b11) rD1 = 1'b1;                    // STRD's second word
      end
      C_BLK:  if (ustep == 2'd0) begin rN = 1'b1; rF = blk_mg && !i[20]; end else rL = !i[20];
      C_TBR:  rLR = (c_kind == TK_BL2 || c_kind == TK_BLX2) && !c_bl2;
      C_BX, C_BLXR, C_CLZ: rM = 1'b1;
      C_QOP:  begin rN = 1'b1; rM = 1'b1; end
      C_CP:   rD = !i[20];
      default: ;
    endcase
  end
  function automatic logic rd_f(input logic [3:0] r);
    return (rN && c_ins[19:16] == r) || (rD && c_ins[15:12] == r) || (rS && c_ins[11:8] == r) ||
           (rM && c_ins[3:0] == r) || (rL && rl_r == r) || (rF && nrl_r == r) || (rLR && r == 4'hE) || (rD1 && {c_ins[15:13], 1'b1} == r);
  endfunction

  // Interlocks (D waits; E gets a bubble). Register reads of u.
  function automatic logic rd_reg(input uop9_t x, input logic [3:0] r);
    return (x.ua && r == x.la && !x.a_pc) ||
           (x.ub && r == x.lb && !x.b_pc && !x.b_imm) ||
           (r == x.lc && !x.c_pc && (x.amt_save || (x.macc && (x.mul_start || x.mulhi)) || x.mem == MO_STORE || (x.mem == MO_CP && x.msigned) || x.st_save));
  endfunction
`ifndef SYNTHESIS
  // A held store consumes temp_st, not the decode's unused port-C field.
  // Keep this semantic refinement in the checkers, outside the hardware.
  function automatic logic rd_checked(input uop9_t x, input logic [3:0] r);
    uop9_t live;
    live = x;
    if (x.mem == MO_STORE && x.st_temp) live.mem = MO_NONE;
    return rd_reg(live, r);
  endfunction
`endif
  function automatic logic psr_user(input uop9_t x);
    return x.cond != 4'hE || x.flags != FL_NONE || x.alu == AL_ADC || x.alu == AL_SBC || x.alu == AL_RSC ||
           x.alu == AL_PSR || x.sh_type == SH_RRX || x.exc || x.restore || x.msr || x.psr_spsr || x.mflag || x.mq ||
           x.alu == AL_QADD || x.alu == AL_QSUB || x.set_thumb || x.clr_thumb || x.rdx;
  endfunction
  logic        rf_we_ns;
  // BB: a load with write-back is one uop. Its base is in m_wd while the load is in M, then waits here until W writes
  // nothing (the register file has one write port) or a younger write of the same register makes it void
  logic        m_bwen, b_v;
  logic [4:0]  m_bwa, b_a;
  logic [3:0]  m_lbw, b_l;
  logic [31:0] b_d;
  logic e_ldx;                         // E's uop loads (its value is in W two clocks later)
  assign e_ldx = eu.valid && eu.wen && eu.wsrc == WS_MEM;
  always_comb begin
    logic h_ld, h_bh, h_mul, h_amt, h_mf, h_wpc, h_exc, h_bub, h_sl, h_b, psrw;
    // load-use: the value comes from W, so a reader waits while the load is in E (bytes/halfwords: also in M)
    h_ld  = e_ldx && rd_f(eu.lw);
    h_bh  = m_v && m_ld && m_wen && m_ldbh && rd_f(m_lw);
    // a product is written in W, read from the last-write bypass after it
    h_mul = (eu.valid && eu.mulw && eu.wen && rd_f(eu.lw)) || (m_v && m_mulw && m_wen && rd_f(m_lw));
    // a register-specified shift whose amount was written right before waits one clock (SHA: it does not, as on the DS)
    h_amt = !SHA && c_cls == C_DP && !c_ins[25] && c_ins[4] && ustep == 2'd0 && eu.valid && eu.wen && eu.lw == c_ins[11:8];
    // product flags are written in W
    h_mf  = ((eu.valid && (eu.mflag || eu.mq)) || (m_v && (m_mflag || m_mq))) && psr_user(u);
    // nothing issues behind a load into the PC (it redirects from W)
    h_wpc = (eu.valid && eu.wpc) || (m_v && m_wpc);
    // CPSR/SPSR writers wait until no memory access ahead of them can still abort
    psrw  = u.exc || u.msr || u.restore || u.set_thumb || u.clr_thumb || u.wfi;
    h_exc = psrw && ((eu.valid && eu.mem != MO_NONE) || (m_v && m_mem));
    // E busy a second clock (MUL/MLA, the long multiplies' last uop)
    h_bub = eu.valid && eu.mbub;
    // the DS: a load right behind a store waits one clock
    h_sl  = u.mem == MO_LOAD && eu.valid && eu.mem == MO_STORE;
    // BB: one base waits at a time (b_*). This uop's base reaches it three clocks from now; until then the one ahead, of
    // another register, needs a clock in which W writes nothing
    h_b   = BB && u.bwen && ((eu.valid && eu.bwen && eu.lbw != u.lbw) ||
                             (eu.valid && eu.wen && ((m_v && m_bwen && m_lbw != u.lbw) ||
                                                     (m_v && m_wen && rf_we_ns && b_v && b_l != u.lbw))));
`ifdef A9_BBH_MUT
    h_b   = 1'b0;                          // (mutant: a base overwrites the one that waits)
`endif
    hold  = h_ld || h_bh || h_mul || h_amt || h_mf || h_wpc || h_exc || h_bub || h_sl || h_b;
  end
  assign have = h_v && !hold;
  assign d_go = have && !stall && !flush;

  // Register file: three read ports, one write port; the read address is
  // taken when D's uop moves into E (read-enable), the data is E's
  logic [31:0] rf_a, rf_b, rf_c;
  logic        rf_we;
  logic [4:0]  rf_wa;
  logic [31:0] rf_wd;
  logic        rf_re;
  assign rf_re = !stall;
  // M10K: the read is registered in the block (data ~4 ns after the clock); MLAB: read in D (asynchronous, from
  // D's indices), the data registered in logic at D's end, so E starts from registers (a9stall #1934/#1935: the
  // MLAB read in E, rdaddr_reg -> rfm1 -> shifter -> adder -> temp_addr / w_rm / cpsr_s, -3.06 ns). Either way
  // the write at the same edge is not seen: the last-write bypass (fs_* 3, wq_d, held through a stall as the
  // data registers are; W writes nothing while stalled) gives it
  generate if (RF_STYLE == "MLAB") begin : g_rfm
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] rfm0 [0:31];
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] rfm1 [0:31];
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] rfm2 [0:31];
    // the three reads as kept nets, so the operand registers rf_a / rf_b / rf_c stay fabric flip-flops the fitter can
    // place beside the shifter and adder and duplicate, not the MLABs' own output registers (rel15f block #2790: all
    // 46 failing m_wd endpoints from rfm1's dataout_reg[10] -> e_b -> rotator -> adder, +0.146 ns; forwarded flops on
    // the same cone are all above +1.0). The same values, the same cycles
    (* keep = 1 *) logic [31:0] rd_a, rd_b, rd_c;
    assign rd_a = rfm0[u.ra];
    assign rd_b = rfm1[u.rb];
    assign rd_c = rfm2[u.rc];
    always_ff @(posedge clk) begin
      if (rf_we) begin
        rfm0[rf_wa] <= rf_wd;
        rfm1[rf_wa] <= rf_wd;
        rfm2[rf_wa] <= rf_wd;
      end
      if (rf_re) begin
        rf_a <= rd_a;
        rf_b <= rd_b;
        rf_c <= rd_c;
      end
    end
  end else if (RF_STYLE == "M10K_BMLAB") begin : g_rfkb
    // "M10K_BMLAB": ports A and C in M10K as g_rfk, port B in an MLAB read in D into fabric flip-flops as g_rfm. Port B
    // feeds the shifter -> adder -> address / flags / ITCM cones; from an M10K its data came ~4 ns after the clock
    // (#3739 rfm1 -> w_addr -0.982, #3778 -> cpsr_s -0.168, #3780 -> u_itcm -0.147: each guide moved the miss to the
    // next rfm1 cone). The same values, the same cycles; +2 MLAB LABs, -1 M10K
    (* ramstyle = "M10K" *) logic [31:0] rfm0 [0:31];
    (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] rfm1 [0:31];
    (* ramstyle = "M10K" *) logic [31:0] rfm2 [0:31];
`ifdef A9_RFB_MUT
    (* keep = 1 *) logic [31:0] rd_b;
    assign rd_b = rfm1[u.ra];                    // (mutant: port B read at port A's index)
`else
    (* keep = 1 *) logic [31:0] rd_b;
    assign rd_b = rfm1[u.rb];
`endif
    always_ff @(posedge clk) begin
      if (rf_we) begin
        rfm0[rf_wa] <= rf_wd;
        rfm1[rf_wa] <= rf_wd;
        rfm2[rf_wa] <= rf_wd;
      end
      if (rf_re) begin
        rf_a <= rfm0[u.ra];
        rf_b <= rd_b;
        rf_c <= rfm2[u.rc];
      end
    end
  end else begin : g_rfk
    (* ramstyle = RF_STYLE *) logic [31:0] rfm0 [0:31];
    (* ramstyle = RF_STYLE *) logic [31:0] rfm1 [0:31];
    (* ramstyle = RF_STYLE *) logic [31:0] rfm2 [0:31];
    always_ff @(posedge clk) begin
      if (rf_we) begin
        rfm0[rf_wa] <= rf_wd;
        rfm1[rf_wa] <= rf_wd;
        rfm2[rf_wa] <= rf_wd;
      end
      if (rf_re) begin
        rf_a <= rfm0[u.ra];
        rf_b <= rfm1[u.rb];
        rf_c <= rfm2[u.rc];
      end
    end
  end endgenerate
  // the last write (the register file read at the same edge saw the old value)
  logic        wq_en;
  logic [4:0]  wq_a;
  logic [31:0] wq_d;

  // ---------------------------------------------------------------- E
  logic [31:0] temp_addr, temp_wb;
  logic        m_twb;                  // TMX: the uop in M is a block transfer's first, its base write-back value is m_wd
  // temp_addr's +4 is added where it is used, from registers (a9stall #1935: register file -> shifter -> ALU ->
  // maddr + 4 -> temp_addr, -3.06 ns)
  logic [31:0] temp_base;
  logic        temp_inc;
  assign temp_addr = temp_base + {29'd0, temp_inc, 2'b00};
  logic [7:0]  temp_amt;
  logic [2:0]  temp_sh_type;
  logic [31:0] spsr_r;                 // the SPSR of the current mode
  logic [31:0] m_wd, m_res;            // M's write value / ALU result
  logic        m_fw;                   // M's write value is known (not a load or product)
  logic [31:0] w_wd;
  logic        w_fw;
  // Decode the condition with D's uop. The flags must still be live in E.
  logic [14:0] e_condition;
  wire e_n = cpsr[31], e_cc = cpsr[29], e_vflag = cpsr[28];
`ifdef ARM9_COND_STALE_Z_MUT
  logic delayed_z;
  always_ff @(posedge clk) delayed_z <= !rst && cpsr[30];
  wire e_eq_z = delayed_z;
`else
  wire e_eq_z = cpsr[30];
`endif
  wire e_hi = e_cc && !cpsr[30];
  wire e_ge = e_n == e_vflag;
  wire e_gt = e_ge && !cpsr[30];
  wire [14:0] e_predicates = {1'b1, !e_gt, e_gt, !e_ge, e_ge, !e_hi, e_hi,
                             !e_vflag, e_vflag, !e_n, e_n, !e_cc, e_cc, !e_eq_z, e_eq_z};
  assign e_exec = eu.valid && (|(e_condition & e_predicates)) && !m_rdr && !w_rdr;
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && eu.valid && !m_rdr && !w_rdr &&
        e_exec !== cond_pass(eu.cond, cpsr[31:28]))
      $error("arm9_core: live condition mismatch pc=%h cond=%h flags=%h redirect=%b fetch=%h",
             eu.pc, eu.cond, cpsr[31:28], e_rdr, i_addr);
`endif
  assign e_live = e_exec && !stall;

  function automatic logic [31:0] fwd(input logic [4:0] r, input logic [31:0] rf);
    if (m_fw && m_wa == r) return m_wd;
    if (BB && m_v && m_exec && m_bwen && m_bwa == r) return m_wd;
    if (w_fw && w_wa == r) return w_wd;
    if (BB && b_ev && b_ao == r) return b_d;
    if (wq_en && wq_a == r) return wq_d;
    return rf;
  endfunction
  logic [31:0] e_a, e_b, e_c;
  // The bypass selects are decided in D for the uop entering E (registered with it, #1886: eu.rb/w_wa ->
  // compare -> e_b -> address adder -> d_addr -> MPU match, -3.06 ns): as it enters, E's uop moves to M, M's
  // to W, and W's register write is the last write. 0 register file, 1 M, 2 W, 3 the last write.
  logic [2:0]  fs_a, fs_b, fs_c;       // (4: the base that waits, b_d)
  function automatic logic [2:0] fsel(input logic [4:0] r);
    if (e_exec && eu.wen && eu.wsrc != WS_MEM && !eu.mulw && eu.wa == r) return 3'd1;
    if (BB && e_exec && eu.bwen && eu.bwa == r)                           return 3'd1;
    if (m_v && m_exec && m_wen && !m_mulw && m_wa == r)                   return 3'd2;
    if (BB && m_v && m_exec && m_bwen && m_bwa == r)                      return 3'd4;
    if ((rf_we_ns || (BB && b_v)) && rf_wa == r)                          return 3'd3;   // (only sampled under !stall: rf_we without its stall term)
    if (BB && b_v && b_a == r)                                            return 3'd4;
    return 3'd0;
  endfunction
  function automatic logic [31:0] fpick(input logic [2:0] sel, input logic [31:0] rf);
    case (sel)
      3'd1: return m_wd;
      3'd2: return w_wd;
      3'd3: return wq_d;
      3'd4: return b_d;
      default: return rf;
    endcase
  endfunction
  // E's operands as an AND-OR of registered one-hot selects over registered sources (register file, M, W, the
  // last write, the uop's constant: no select decode in E; the block fits #1942-#1946: fs_b -> fpick -> e_b ->
  // shifter/adder, -1.1..-1.35 ns). {rf, M, W, last write, constant, BB's base}
  logic [5:0]  oh_a, oh_b, oh_c;
  function automatic logic [5:0] onehot(input logic [2:0] sel, input logic konst);
    if (konst) return 6'b010000;
    case (sel)
      3'd1: return 6'b000010;
      3'd2: return 6'b000100;
      3'd3: return 6'b001000;
      3'd4: return 6'b100000;
      default: return 6'b000001;
    endcase
  endfunction
  // Port C uses the same bypass priority. Its late decoded register
  // address goes straight to the three source comparators.
  function automatic logic [5:0] forward_c(input logic [4:0] r, input logic use_pc);
    logic from_e, from_m, from_w, from_mb, from_b;
    from_e = (e_exec && eu.wen && eu.wsrc != WS_MEM && !eu.mulw && eu.wa == r) || (BB && e_exec && eu.bwen && eu.bwa == r);
    from_mb = BB && m_v && m_exec && m_bwen && m_bwa == r;
    from_m = m_v && m_exec && m_wen && !m_mulw && m_wa == r;
    from_w = (rf_we_ns || (BB && b_v)) && rf_wa == r;
    from_b = BB && b_v && b_a == r;
    return {!use_pc && !from_e && !from_m && (from_mb || (!from_w && from_b)),
            use_pc, !use_pc && !from_e && !from_m && !from_mb && from_w,
            !use_pc && !from_e && from_m, !use_pc && from_e,
            !use_pc && !from_e && !from_m && !from_mb && !from_w && !from_b};
  endfunction
  wire [5:0] oh_c_next = forward_c(u.rc, u.c_pc);
`ifdef ARM9_OHA_MUT
  wire [5:0] oh_a_next = forward_c(u.ra, 1'b0);                    // (mutant: the PC as operand A reads the register file)
`else
  wire [5:0] oh_a_next = forward_c(u.ra, u.a_pc);                  // TMX (#4394: q_w -> u.ra -> fsel -> onehot -> oh_a, -0.269 ns)
`endif
  // VIS (#4413: mcl -> phys_regk -> u.ra's select -> five 5-bit compares -> the priority -> oh_a, -1.778 ns, 7 endpoints; #4419 q_cls ->
  // oh_a). phys_regk(r, c) == x exactly when r is x's logical number and x is a register class c sees
  function automatic logic seen(input logic [4:0] x, input logic [2:0] c);
    if (!x[4]) begin
      if (c == 3'd1) return !(x[3] && x[2:0] != 3'd7);
      return c == 3'd0 || c > 3'd5 || !(x[3:0] == 4'd13 || x[3:0] == 4'd14);
    end
    if (x < 5'd23) return c == 3'd1;
`ifdef ARM9_VIS_MUT
    return x[4:1] != 4'd15 && c == 3'd2 + {1'b0, 2'((x[3:0] - 4'd7) >> 1)};       // (mutant: UND's r14 never seen)
`else
    return x != 5'd31 && c == 3'd2 + {1'b0, 2'((x[3:0] - 4'd7) >> 1)};
`endif
  endfunction
  function automatic logic [3:0] lreg(input logic [4:0] x);
    return !x[4] ? x[3:0] : x < 5'd23 ? {1'b1, x[2:0]} : x[0] ? 4'd13 : 4'd14;
  endfunction
  function automatic logic [5:0] forward_l(input logic [3:0] l, input logic use_pc);
    logic from_e, from_m, from_w, from_mb, from_b;
    from_e  = e_exec && ((eu.wen && eu.wsrc != WS_MEM && !eu.mulw && eu.lw == l && seen(eu.wa, mcl)) || (BB && eu.bwen && eu.lbw == l && seen(eu.bwa, mcl)));
    from_mb = BB && m_v && m_exec && m_bwen && m_lbw == l && seen(m_bwa, mcl);
    from_m  = m_v && m_exec && m_wen && !m_mulw && m_lw == l && seen(m_wa, mcl);
    from_w  = (rf_we_ns || (BB && b_v)) && lreg(rf_wa) == l && seen(rf_wa, mcl);
    from_b  = BB && b_v && b_l == l && seen(b_a, mcl);
    return {!use_pc && !from_e && !from_m && (from_mb || (!from_w && from_b)),
            use_pc, !use_pc && !from_e && !from_m && !from_mb && from_w,
            !use_pc && !from_e && from_m, !use_pc && from_e,
            !use_pc && !from_e && !from_m && !from_mb && !from_w && !from_b};
  endfunction
  wire [5:0] oh_a_vis = forward_l(u.la, u.a_pc);
  // synthesis translate_off
  always_ff @(posedge clk)
    if (VIS && !rst && !stall && oh_a_vis !== onehot(fsel(u.ra), u.a_pc))
      $error("arm9_core VIS: port A bypass %b, not %b (pc %h)", oh_a_vis, onehot(fsel(u.ra), u.a_pc), h_pc);
  always_ff @(posedge clk)
    if (!rst && !stall && oh_c_next !== onehot(fsel(u.rc), u.c_pc))
      $error("arm9_core: port C bypass priority differs at %h", h_pc);
  always_ff @(posedge clk)
    if (TMX && !rst && !stall && oh_a_next !== onehot(fsel(u.ra), u.a_pc))
      $error("arm9_core: port A bypass priority differs at %h", h_pc);
  // synthesis translate_on
  function automatic logic [31:0] ohpick(input logic [5:0] oh, input logic [31:0] rf, input logic [31:0] k);
    return ({32{oh[0]}} & rf) | ({32{oh[1]}} & m_wd) | ({32{oh[2]}} & w_wd) | ({32{oh[3]}} & wq_d) | ({32{oh[4]}} & k) |
           (BB ? {32{oh[5]}} & b_d : 32'h0);
  endfunction
  logic        kb_imm;                  // port B's constant is the immediate (else the PC value)
  // port B's constant, chosen in D and registered with the uop (#2367: kb_imm -> e_b -> m_wd, -0.777 ns): E's
  // operand AND-OR takes it as one term, without kb_imm's select and its fanout
  logic [31:0] kconst;
  // the register file's word (the M10K's output, the latest source) enters at the last mux: the other sources are
  // picked beside it (RC6 #2096: register file -> two operand mux levels -> shifter -> address adder -> temp_base)
  logic [31:0] e_a_o, e_b_o, e_c_o;
  assign e_a_o = ohpick({oh_a[5:1], 1'b0}, 32'h0, eu.pcv);
  // port B's W term (the write-back value) from a register of its own, masked by its select, loaded at the same edge as
  // w_wd from w_wd's input (RC11 #2438 / #2450 7asR: w_wd -> e_b -> shifter -> a_off -> address adder -> the ITCM
  // address, -1.47 / -1.39 ns; w_wd's fanout and the select's AND leave the path). Checked against oh_b[2] & w_wd
  logic [31:0] e_bw;
  // e_bw is loaded unmasked and masked here by oh_b[2] (registered beside it): the select's compare left D's path
  // into e_bw's 32 enables (rc15f #2846 5asR: q_cls -> decode -> rb -> fsel -> e_bw's mask, -0.072 ns); e_b_o's
  // inputs are all registers, so the register file still enters e_b at the last level
`ifdef ARM9_EBWM_MUT
  assign e_b_o = ohpick({oh_b[5:3], 1'b0, oh_b[1], 1'b0}, 32'h0, kconst) | ({32{oh_b[1]}} & e_bw);   // (mutant: the M select)
`else
  assign e_b_o = ohpick({oh_b[5:3], 1'b0, oh_b[1], 1'b0}, 32'h0, kconst) | ({32{oh_b[2]}} & e_bw);
`endif
  assign e_c_o = ohpick({oh_c[5:1], 1'b0}, 32'h0, eu.pcv_c);
  assign e_a = oh_a[0] ? rf_a : e_a_o;
  // OHB (#4403: oh_b[5] -> e_b -> rotator -> address adder -> the D ways' and the ITCM's addresses, -0.539 ns): the four sources left
  // in two kept nets of one LUT each, so the last LUT takes them, the register file and b_d
  generate if (OHB) begin : g_ohb
    (* keep = 1 *) wire [31:0] e_b_x = {32{oh_b[1]}} & m_wd | {32{oh_b[2]}} & e_bw;
    (* keep = 1 *) wire [31:0] e_b_y = {32{oh_b[3]}} & wq_d | {32{oh_b[4]}} & kconst;
`ifdef ARM9_OHB_MUT
    assign e_b = oh_b[0] ? rf_b : e_b_x | e_b_y;                                   // (mutant: no waiting base)
`else
    assign e_b = oh_b[0] ? rf_b : e_b_x | e_b_y | (BB ? {32{oh_b[5]}} & b_d : 32'h0);
`endif
  end else begin : g_ohb0
    assign e_b = oh_b[0] ? rf_b : e_b_o;
  end endgenerate
  assign e_c = oh_c[0] ? rf_c : e_c_o;
`ifndef SYNTHESIS
  // simulation: the mode class register follows cpsr_s's mode
  always_ff @(posedge clk)
    if (!rst && mcl !== mclass(cpsr_s[4:0]))
      $error("arm9_core: ERROR: mode class %0d, cpsr mode %h", mcl, cpsr_s[4:0]);
  // simulation: the selects are one-hot, so this is the AND-OR it replaces
  always_ff @(posedge clk)
    if (!rst && eu.valid && (e_a !== ohpick(oh_a, rf_a, eu.pcv) || e_b !== ohpick(oh_b, rf_b, kb_imm ? eu.imm : eu.pcv) ||
                             e_c !== ohpick(oh_c, rf_c, eu.pcv_c)))
      $error("arm9_core: operand mux differs from the one-hot AND-OR (selects %b %b %b, pc %h)", oh_a, oh_b, oh_c, eu.pc);
  always_ff @(posedge clk)
    if (!rst && oh_b[2] && e_bw !== w_wd)
      $error("arm9_core: port B's W register %h, w_wd %h (pc %h)", e_bw, w_wd, eu.pc);
  always_ff @(posedge clk)
    if (!rst && eu.valid && kconst !== (kb_imm ? eu.imm : eu.pcv))
      $error("arm9_core: kconst %h, port B's constant %h (pc %h)", kconst, kb_imm ? eu.imm : eu.pcv, eu.pc);
  always_ff @(posedge clk)
    if (!rst && eu.valid) begin
      logic [31:0] xo, yo;
      case (eu.alu)
        AL_SUB, AL_CMP, AL_SBC: begin xo = opa;  yo = ~sh_out; end
        AL_RSB, AL_RSC:         begin xo = sh_out; yo = ~opa; end
        AL_QADD:                begin xo = sh_out; yo = e_ad; end
        AL_QSUB:                begin xo = sh_out; yo = ~e_ad; end
        default:                begin xo = opa;  yo = sh_out; end
      endcase
      if (xo !== alu_x || yo !== alu_y)
        $error("arm9_core: adder operands %h %h, the case's %h %h (alu %0d, pc %h)", alu_x, alu_y, xo, yo, eu.alu, eu.pc);
    end
`endif
`ifndef SYNTHESIS
  // simulation: the registered selects give what the compares in E would
  always_ff @(posedge clk)
    if (!rst && eu.valid && (e_a !== (eu.a_pc ? eu.pcv : fwd(eu.ra, rf_a)) ||
                             e_b !== (eu.b_imm ? eu.imm : eu.b_pc ? eu.pcv : fwd(eu.rb, rf_b)) ||
                             e_c !== (eu.c_pc ? eu.pcv_c : fwd(eu.rc, rf_c))))
      $error("arm9_core: bypass select differs from the E compare (pc %h)", eu.pc);
`endif

  // Shifter controls, decoded ahead of E (#1896/#1898: eu.sh_amt/sh_reg/temp_amt -> this decode -> rotator ->
  // ALU -> CPSR / d_addr, -2.3 ns): in D for an immediate shift (registered with the uop), at the amount uop's
  // E for a register-specified one (registered with temp_amt). E picks one of the two.
  // {rot, keep, fasr, frrx, csel}: E computes x ror rot, keeps the bits in keep, fills the rest (ASR: x[31];
  // RRX: C into bit 31); csel picks the carry out
  typedef struct packed {
    logic [4:0]  rot;
    logic [31:0] keep;
    logic        fasr, frrx;
    logic [2:0]  csel;
  } shc_t;
  function automatic logic [4:0] left_rotate_amount(input logic [4:0] n);
    // In two's complement, bit k flips once any less significant bit is set.
    return n ^ {|n[3:0], |n[2:0], |n[1:0], n[0], 1'b0};
  endfunction
  function automatic shc_t shctl(input logic [2:0] ty, input logic [7:0] n);
    shc_t c;
    logic [4:0] n5;
    n5 = n[4:0];
    c.rot = 5'd0; c.keep = 32'hFFFFFFFF; c.fasr = 1'b0; c.frrx = 1'b0; c.csel = CS_OLD;
    case (ty)
      SH_LSL: begin
        if (n == 8'd0) begin
        end else if (n < 8'd32) begin
          c.rot = left_rotate_amount(n5); c.keep = 32'hFFFFFFFF << n5; c.csel = CS_R0;
        end else if (n == 8'd32) begin
          c.keep = 32'h0; c.csel = CS_R0;
        end else begin
          c.keep = 32'h0; c.csel = CS_ZERO;
        end
      end
      SH_LSR, SH_ASR: begin
        if (n == 8'd0) begin
        end else if (n < 8'd32) begin
          c.rot = n5; c.keep = 32'hFFFFFFFF >> n5; c.csel = CS_R31; c.fasr = (ty == SH_ASR);
        end else if (n == 8'd32 || ty == SH_ASR) begin
          c.keep = 32'h0; c.csel = CS_X31; c.fasr = (ty == SH_ASR);
        end else begin
          c.keep = 32'h0; c.csel = CS_ZERO;
        end
      end
      SH_ROR: if (n != 8'd0) begin c.rot = n5; c.csel = CS_R31; end
      default: begin c.rot = 5'd1; c.keep = 32'h7FFFFFFF; c.frrx = 1'b1; c.csel = CS_R0; end   // RRX
    endcase
    return c;
  endfunction
  shc_t        e_shc;
  // Forward the amount when its producer and consumer advance together.
  // The shifter control register holds on stall, so the input need not
  // wait for the memory port's ready signal.
  // The second uop of a register-specified shift takes E's Rs (uop 0, amt_save) straight from e_c. Without e_exec's
  // condition: both uops are one instruction's, under the same condition and flags, so when uop 0 fails uop 1 fails
  // too and its shifter output is not used; a redirect flushes both; temp_amt loads unconditionally as well
  // (#3782 9asR: cpsr_s -> the condition -> e_exec -> this select -> the keep mask -> e_shc.keep, -1.169 ns)
`ifdef ARM9_FAMT_MUT
  wire         forward_amt = 1'b0;                                       // (mutant: never forwarded, temp_amt stale)
`else
  wire         forward_amt = eu.valid && eu.amt_save;
`endif
  wire  [7:0]  d_amt = u.sh_reg ? (forward_amt ? e_c[7:0] : temp_amt) : u.sh_amt;
  wire  [2:0]  d_sh_type = u.sh_reg ? (forward_amt ? eu.sh_type : temp_sh_type) : u.sh_type;
  // e_shc's ASR fill bit straight from the head's word and class (an immediate shift's ASR, ASR #0 being #32), not
  // through the decode's sh_type / sh_amt muxes (rc055 #2904 5asR: q_cls -> sh_amt's mux -> shctl -> e_shc.fasr
  // -0.099 ns); an injected exception uop has none
  wire         immediate_operand = ((c_cls == C_DP && !c_ins[25] && !c_ins[4]) || (c_cls == C_SDT && c_ins[25]));
  logic        e_fasr_n;
`ifdef ARM9_FASR_MUT
  assign e_fasr_n = !inject && immediate_operand && c_ins[6:5] == 2'b01;
`else
  assign e_fasr_n = !inject && immediate_operand && c_ins[6:5] == 2'b10;
`endif
  // The immediate amount need not pass through the uop's format and
  // #32/RRX conversion. Apply the instruction class to the mask here.
  wire         shift_immediate = immediate_operand && !(h_ab || take_fiq || take_irq);
  wire [7:0]   reg_shift_amount = forward_amt ? e_c[7:0] : temp_amt;
  wire [2:0]   reg_shift_type = forward_amt ? eu.sh_type : temp_sh_type;
  wire [4:0]   immediate_amount = c_ins[11:7];
  wire [1:0]   immediate_type = c_ins[6:5];
  wire         shift_by_register = u.sh_reg;
  wire [4:0]   keep_amount = shift_by_register ? reg_shift_amount[4:0] : immediate_amount;
  wire         keep_left = (shift_immediate && immediate_type == 2'd0) ||
                          (shift_by_register && reg_shift_type == SH_LSL);
  wire         keep_right = (shift_immediate && ^immediate_type) ||
                           (shift_by_register && (reg_shift_type == SH_LSR || reg_shift_type == SH_ASR));
  wire         keep_none = (shift_immediate && ^immediate_type && immediate_amount == 5'd0) ||
                          (shift_by_register && reg_shift_type < SH_ROR && |reg_shift_amount[7:5]);
  wire         keep_rrx = (shift_immediate && &immediate_type && immediate_amount == 5'd0) ||
                         (shift_by_register && reg_shift_type > SH_ROR);
  wire [31:0]  d_keep;
  genvar bit_index;
  generate
    for (bit_index = 0; bit_index < 32; bit_index++) begin : g_keep_decode
      assign d_keep[bit_index] = !(keep_none || (keep_left && keep_amount > 5'(bit_index)) ||
                                 (keep_right && keep_amount > 5'(31 - bit_index)) ||
                                 (bit_index == 31 && keep_rrx));
    end
  endgenerate
  // RSC (#4421: the register file's RAM -> e_c -> forward_amt's mux -> keep_amount's mux -> 32 compares -> e_shc.keep, -0.631 ns, 7 endpoints,
  // .fasr -0.623, .csel -0.115): E's Rs straight into a mask of its own (a bit: 5 bits of amount and the direction), the saved amount and the
  // immediate as before beside it, and the choice last
  wire         rs_e = shift_by_register && forward_amt;
  shc_t        shc_e, shc_r;                                    // (rot and keep not used)
  assign shc_e = shctl(eu.sh_type, e_c[7:0]);
  assign shc_r = shctl(u.sh_reg ? temp_sh_type : u.sh_type, u.sh_reg ? temp_amt : u.sh_amt);
  wire  [4:0]  kr_amt   = shift_by_register ? temp_amt[4:0] : immediate_amount;
  wire         kr_left  = (shift_immediate && immediate_type == 2'd0) || (shift_by_register && temp_sh_type == SH_LSL);
  wire         kr_right = (shift_immediate && ^immediate_type) || (shift_by_register && (temp_sh_type == SH_LSR || temp_sh_type == SH_ASR));
  wire         kr_none  = (shift_immediate && ^immediate_type && immediate_amount == 5'd0) || (shift_by_register && temp_sh_type < SH_ROR && |temp_amt[7:5]);
  wire         kr_rrx   = (shift_immediate && &immediate_type && immediate_amount == 5'd0) || (shift_by_register && temp_sh_type > SH_ROR);
`ifdef ARM9_RSC_MUT
  wire         ke_none  = 1'b0;                                                         // (mutant: an amount of 32 or more keeps bits)
`else
  wire         ke_none  = eu.sh_type < SH_ROR && |e_c[7:5];
`endif
  wire         ke_on    = eu.sh_type < SH_ROR;                  // LSL, LSR, ASR: a mask
  wire         ke_rrx   = eu.sh_type > SH_ROR;
  wire  [31:0] d_keep_rsc;
  generate
    for (bit_index = 0; bit_index < 32; bit_index++) begin : g_keep_rsc
      wire ke = eu.sh_type == SH_LSL ? e_c[4:0] > 5'(bit_index) : e_c[4:0] > 5'(31 - bit_index);
      wire kr = !(kr_none || (kr_left && kr_amt > 5'(bit_index)) || (kr_right && kr_amt > 5'(31 - bit_index)) || (bit_index == 31 && kr_rrx));
      assign d_keep_rsc[bit_index] = rs_e ? !(ke_none || (ke_on && ke) || (bit_index == 31 && ke_rrx)) : kr;
    end
  endgenerate
  shc_t        d_shc;
  always_comb begin
    d_shc = shctl(d_sh_type, d_amt);
    if (RSC) begin
      d_shc.fasr = rs_e ? shc_e.fasr : shc_r.fasr;
      d_shc.frrx = rs_e ? shc_e.frrx : shc_r.frrx;
      d_shc.csel = rs_e ? shc_e.csel : shc_r.csel;
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && h_v && !stall && RSC && (d_keep_rsc !== d_keep || {d_shc.fasr, d_shc.frrx, d_shc.csel} !== 5'(shctl(d_sh_type, d_amt))))
      $error("arm9_core RSC: mask %h, not %h, or the carry select (pc %h, amount %0d)", d_keep_rsc, d_keep, h_pc, d_amt);
`endif
  // e_shc's rotate amount from the head's word and class as well, not through the decode's sh_type / sh_amt muxes
  // (#3967 13asR / #3968 9asR: q_cls -> the decode -> sh_amt -> shctl -> e_shc.rot, -0.158 / -0.354 ns; in #3918 the
  // chip's worst path at +0.044). The decode sets a shift only as: a register shift (sh_reg: the forwarded or saved
  // amount and type, as d_amt / d_sh_type), a rotated immediate (C_DP or C_MSR with I: ROR by 2 x ins[11:8]), or an
  // immediate shift (shift_immediate: type ins[6:5], amount ins[11:7], #0 meaning #32 for LSR / ASR and RRX for ROR);
  // anything else, an injected exception's uop included, is LSL #0 (rot 0). shctl's rot for those, case by case
  wire         rotated_imm = ((c_cls == C_DP || c_cls == C_MSR) && c_ins[25]) && !(h_ab || take_fiq || take_irq);
  shc_t        reg_shc;
  assign reg_shc = shctl(reg_shift_type, reg_shift_amount);
  wire  [4:0]  imm_rot = immediate_type == 2'd0 ? left_rotate_amount(immediate_amount) :
                         immediate_amount != 5'd0 ? immediate_amount : {4'd0, &immediate_type};
  // ROT (#4419: oh_c -> e_c -> forward_amt's mux -> shctl's compares of 8 bits -> e_shc.rot, -0.433 ns, 4 endpoints): E's Rs and the saved
  // amount are rotated apart, on 5 bits, and picked last. By 32 or more the mask is empty and the carry is bit 31, bit 0 or 0
  // (LSL 32: rotate 0 either way), so the rotate only has to be right below 32. A register's shift is never RRX
`ifdef ARM9_ROT_MUT
  wire  [4:0]  rot_e = eu.sh_type == SH_ASR ? left_rotate_amount(e_c[4:0]) : e_c[4:0];                 // (mutant: ASR to the left, not LSL)
`else
  wire  [4:0]  rot_e = eu.sh_type == SH_LSL ? left_rotate_amount(e_c[4:0]) : e_c[4:0];
`endif
  wire  [4:0]  rot_t = temp_sh_type == SH_LSL ? left_rotate_amount(temp_amt[4:0]) : temp_amt[4:0];
  wire  [4:0]  rot_r = ROT ? (forward_amt ? rot_e : rot_t) : reg_shc.rot;
  logic [4:0]  d_rot;
`ifdef ARM9_DROT_MUT
  assign d_rot = shift_by_register ? rot_r : rotated_imm ? {1'b0, c_ins[11:8]} :      // (mutant: the rotation not doubled)
                 shift_immediate ? imm_rot : 5'd0;
`else
  assign d_rot = shift_by_register ? rot_r : rotated_imm ? {c_ins[11:8], 1'b0} :
                 shift_immediate ? imm_rot : 5'd0;
`endif
`ifndef SYNTHESIS
  shc_t        rot_ref;
  assign rot_ref = shctl(d_sh_type, d_amt);
  always_ff @(posedge clk)
    if (!rst && h_v && !inject && d_rot !== rot_ref.rot && !(ROT && shift_by_register && d_amt >= 8'd32 && d_sh_type != SH_ROR))   // (an injected exception uop keeps the decode's shift fields
                                                          //  since aa-grind batch 4; its shift is not used)
      $error("arm9_core: the rotate amount %0d, the decode's %0d (pc %h, cls %0d)", d_rot, rot_ref.rot, h_pc, c_cls);
`endif
`ifndef SYNTHESIS
  shc_t        fasr_ref;
  assign fasr_ref = shctl(u.sh_type, u.sh_amt);
  always_ff @(posedge clk)
    if (!rst && h_v && !inject && e_fasr_n !== fasr_ref.fasr)
      $error("arm9_core: the ASR fill %b, the decode's %b (pc %h, cls %0d)", e_fasr_n, fasr_ref.fasr, h_pc, c_cls);
`endif
  logic        e_shn;                  // the uop's shift is the identity (LSL #0, not by register)
  shc_t        sc;
  logic [4:0]  sh_rot;
  logic [31:0] keep_before_rotate, keep_after_rotate;
  logic        sh_fasr, sh_frrx;
  logic [2:0]  sh_csel;
  assign sc      = e_shc;
  assign sh_rot  = sc.rot;
  // The mask has a single boundary. Its parity is the rotate's low
  // bit for either direction, including RRX. An odd position thus
  // uses the preceding even mask before rotation and the next one
  // after rotation. Keep the top bit for the end of the mask.
  genvar mask_bit;
  generate
    for (mask_bit = 0; mask_bit < 32; mask_bit++) begin : g_keep_pair
      if ((mask_bit % 2) == 0 || mask_bit == 31) begin : g_sample
        assign keep_before_rotate[mask_bit] = sc.keep[mask_bit];
        assign keep_after_rotate[mask_bit] = sc.keep[mask_bit];
      end else begin : g_between
        assign keep_before_rotate[mask_bit] = sc.keep[mask_bit - 1];
        assign keep_after_rotate[mask_bit] = sc.keep[mask_bit + 1];
      end
    end
  endgenerate
  assign sh_fasr = sc.fasr;
  assign sh_frrx = sc.frrx;
  assign sh_csel = sc.csel;
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    // A failed condition skips preparation; its saved shift controls are unused.
    if (!rst && eu.valid && e_exec && !eu.exc && sc !== shctl(eu.sh_type, eu.sh_reg ? temp_amt : eu.sh_amt) &&
        !(ROT && eu.sh_reg && temp_amt >= 8'd32 && eu.sh_type != SH_ROR && sc[$bits(shc_t)-6:0] === ($bits(shc_t)-5)'(shctl(eu.sh_type, temp_amt))))   // (ROT: all but the rotate)
      $error("arm9_core: shifter controls differ from E's decode (pc %h)", eu.pc);
  always_ff @(posedge clk)
    if (!rst && eu.valid && e_exec &&
        (sh_rot[0] ? keep_after_rotate : keep_before_rotate) !== sc.keep)
      $error("arm9_core: paired shift mask differs from E's decode (pc %h)", eu.pc);
`endif

  logic [31:0] x_rot, sh_out, e_ad;
  logic        sh_c, sh_cold, qsat_d;
  logic [31:0] x_rot4;                 // x_rot before its last stage (sh_rot[0]), for the address offset
  always_comb begin
    x_rot4 = e_b;
    if (sh_rot[4]) x_rot4 = {x_rot4[15:0], x_rot4[31:16]};
    if (sh_rot[3]) x_rot4 = {x_rot4[7:0],  x_rot4[31:8]};
    if (sh_rot[2]) x_rot4 = {x_rot4[3:0],  x_rot4[31:4]};
    if (sh_rot[1]) x_rot4 = {x_rot4[1:0],  x_rot4[31:2]};
    x_rot = sh_rot[0] ? {x_rot4[0], x_rot4[31:1]} : x_rot4;
    for (int i = 0; i < 32; i++) begin
      logic fill;
      fill = (sh_fasr & e_b[31]) | (sh_frrx & cpsr[29] & (i == 31));
      sh_out[i] = sh_rot[0] ? (keep_after_rotate[i] ? x_rot4[(i + 1) % 32] : fill)
                           : (keep_before_rotate[i] ? x_rot4[i] : fill);
    end
    sh_cold = 1'b0;
    case (sh_csel)
      CS_R0:   sh_c = sh_frrx ? e_b[0] : x_rot[0];
      CS_R31:  sh_c = x_rot[31];
      CS_X31:  sh_c = e_b[31];
      CS_ZERO: sh_c = 1'b0;
      default: begin sh_c = 1'b0; sh_cold = 1'b1; end
    endcase
    qsat_d = 1'b0;
    e_ad = e_a;
    if (eu.qdbl) begin
      if (e_a[31] != e_a[30]) begin
        qsat_d = 1'b1;
        e_ad = e_a[31] ? 32'h80000000 : 32'h7FFFFFFF;
      end else begin
        e_ad = {e_a[30:0], 1'b0};
      end
    end
  end

  logic [31:0] opa, opp, res, lres, maddr, psr_val;
  logic [3:0] logic_table;            // result bit selected by {A, shifted B}
  always_comb case (eu.alu)
    AL_AND, AL_TST: logic_table = 4'b1000;
    AL_EOR, AL_TEQ: logic_table = 4'b0110;
    AL_ORR:         logic_table = 4'b1110;
    AL_BIC:         logic_table = 4'b0100;
    AL_MVN:         logic_table = 4'b0101;
    default:        logic_table = 4'b1010; // MOV / unchanged shifted B
  endcase
  logic [31:0] alu_x, alu_y;               // (simulation check)
  logic        e_swap, e_inv;              // the adder's operands (registered with the uop): swap S and P, invert y
  logic [31:0] res_o;                  // res when it is not the adder's sum (logic unit, CLZ, PSR, saturation)
  logic        res_s;                  // res is the adder's sum
  // m_res's own select: as res_s, but a saturating op takes the raw sum. m_res is read only as an ALU redirect's
  // target (m_tgt) and an MSR's value, and a QADD/QSUB is neither (Rd = PC: no write, no redirect), so its saturation
  // (res_s = !add_v, from the top of the carry chain, selecting all 32 bits) stays on m_wd alone. m_res's select is
  // then a function of the registered uop (RC9d #2335 3asR: oh_b -> shifter -> adder -> add_v -> res_s, fanout 35 ->
  // m_res -0.386; the same family in #2328, #2336)
  logic        res_ms;
  logic [31:0] res_m;
  logic [32:0] sum33;
  logic        add_c, add_v, alu_arith, shc_res;
  logic [2:0]  sidx;
  logic        spsr_ok;
  assign sidx    = spsr_idx(cpsr[4:0]);
  assign spsr_ok = (sidx != 3'd7);
  assign shc_res = sh_cold ? cpsr[29] : sh_c;
  always_comb begin
    logic [31:0] x, y;
    logic        ci;
    logic [5:0]  lz;
    logic [33:0] s34;
    opa = eu.a_zero ? 32'h0 : e_a;
    alu_arith = 1'b1;
    // x = swap ? S : P, y = inv ^ (swap ? P : S) (S the shifter's, P port A's: e_ad masked as opa): each bit a
    // function of four registered-select inputs, so it fits the adder's own LUTs (RC8p2 #2275: oh_b / the register
    // file -> shifter -> the operand select -> adder -> m_res, -0.69 / -0.60 ns)
    opp = eu.a_zero ? 32'h0 : e_ad;
    x = e_swap ? sh_out : opp;
    y = {32{e_inv}} ^ (e_swap ? opp : sh_out);
    case (eu.alu)
      AL_SUB, AL_CMP, AL_RSB, AL_QSUB: ci = 1'b1;
      AL_ADC, AL_SBC, AL_RSC:          ci = cpsr[29];
      AL_ADD, AL_CMN, AL_QADD:         ci = 1'b0;
      default: begin ci = 1'b0; alu_arith = 1'b0; end
    endcase
    s34 = {1'b0, x, 1'b1} + {1'b0, y, ci};
    alu_x = x; alu_y = y;
    sum33 = s34[33:1];
    add_c = sum33[32];
    add_v = (x[31] == y[31]) && (sum33[31] != x[31]);
    psr_val = cpsr;
    if (eu.psr_spsr && spsr_ok) psr_val = spsr_r;
    lz = 6'd32;
    // CLZ's Rm is port B unshifted (LSL #0): counted from e_b, not past the shifter (RC6 #2092: operand -> shifter ->
    // the count -> result mux -> m_res, -0.83 ns)
    for (int i = 0; i < 32; i++) if (e_b[i]) lz = 6'd31 - i[5:0];
    for (int bit_idx = 0; bit_idx < 32; bit_idx++)
      lres[bit_idx] = logic_table[{opa[bit_idx], sh_out[bit_idx]}];
    // the adder's sum enters at the last mux (res_s), everything else is selected beside the adder (RC6 #2091: bypass
    // -> shifter -> adder -> three result muxes -> m_wd, -1.21 ns). A saturating op overflowed (add_v) has the sign
    // opposite to x's, so its value needs only x[31]
    res_s = 1'b0;
    res_ms = 1'b0;
    case (eu.alu)
      AL_AND, AL_TST, AL_EOR, AL_TEQ, AL_ORR, AL_MOV, AL_BIC, AL_MVN: res_o = lres;   // (one logic unit, shared with N/Z)
      AL_CLZ:         res_o = {26'h0, lz};
      AL_PSR:         res_o = psr_val;
      AL_QADD, AL_QSUB: begin
        res_o = x[31] ? 32'h80000000 : 32'h7FFFFFFF;
        res_s = !add_v;
        res_ms = 1'b1;
      end
      default: begin  res_o = psr_val; res_s = 1'b1; res_ms = 1'b1; end
    endcase
    res = res_s ? sum33[31:0] : res_o;
    res_m = res_ms ? sum33[31:0] : res_o;
  end
  // the data address from its own adder: base +/- offset, the offset past the shifter only when the instruction
  // shifts it (#1871: register file -> forward -> shifter -> ALU adder -> d_addr -> arm9_mem's MPU match, -3.23 ns)
  logic        sh_none;
  logic [31:0] a_off, a_sum;
  assign sh_none = e_shn;
  // a_imm: B is the uop's immediate, unshifted (registered with it): the offset is eu.imm itself, not through the
  // operand mux and its kb_imm select (RC8 #2251: kb_imm -> e_b -> address adder -> the DTCM address, -0.10 ns)
  logic        a_imm;
  // the offset's rotated word enters at its last level, with the rotator's last stage, keep and the offset select in
  // one: the rotated value goes to valid mask bits, a_ot is the other choice (rc15f #2847 7asR: register file -> e_b ->
  // rotator -> sh_out -> a_off -> address adder -> w_addr, -0.411 ns at 0 C). The same as a_imm ? imm : sh_none ? e_b
  // : sh_out
  logic [31:0] a_ot;
  wire a_rotated = !a_imm && !sh_none;
  always_comb
    for (int i = 0; i < 32; i++) begin
`ifdef ARM9_AOFF_MUT
      a_ot[i] = a_imm ? eu.imm[i] : sh_none ? ((sh_fasr & e_b[31]) | (sh_frrx & cpsr[29] & (i == 31))) :
                ((sh_fasr & e_b[31]) | (sh_frrx & cpsr[29] & (i == 31)));   // (mutant: an unshifted register offset as the fill)
`else
      a_ot[i] = a_imm ? eu.imm[i] : sh_none ? e_b[i] : ((sh_fasr & e_b[31]) | (sh_frrx & cpsr[29] & (i == 31)));
`endif
      a_off[i] = sh_rot[0] ? (a_rotated && keep_after_rotate[i] ? x_rot4[(i + 1) % 32] : a_ot[i])
                          : (a_rotated && keep_before_rotate[i] ? x_rot4[i] : a_ot[i]);
    end
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && eu.valid && !a_imm && a_off !== (sh_none ? e_b : sh_out))
      $error("arm9_core: register address offset %h, the operand mux's %h (pc %h)", a_off, sh_none ? e_b : sh_out, eu.pc);
  always_ff @(posedge clk)
    if (!rst && eu.valid && a_imm && a_off !== (sh_none ? e_b : sh_out))
      $error("arm9_core: immediate address offset %h, the operand mux's %h (pc %h)", a_off, sh_none ? e_b : sh_out, eu.pc);
`endif
  // One address carry chain for both signs. The extra low bit supplies
  // subtraction's +1 without a second arithmetic operation or result mux.
  wire         a_sub = (eu.alu == AL_SUB);
  wire [32:0]  a_addsub = {e_a, 1'b1} + {a_off ^ {32{a_sub}}, a_sub};
  assign a_sum = a_addsub[32:1];
  logic [31:0] maddr_o;                // maddr when it is not the address adder's sum
  assign maddr_o = (eu.maddr == MA_A) ? e_a : temp_addr;
  assign maddr = (eu.maddr == MA_SUM) ? a_sum : maddr_o;
  // A block-transfer setup uses the same address sum for its saved
  // writeback and (for decrement modes) the first transfer's base.
  logic        tb_s;
  logic [31:0] tb_o, tb_n;
  always_comb begin
    tb_s = ((eu.taddr == TA_NEXT || eu.taddr == TA_ADDR) && eu.maddr == MA_SUM) ||
           (eu.taddr == TA_BLOCK && !eu.blk_u);
    tb_o = (eu.taddr == TA_BLOCK) ? e_a : maddr_o;
    tb_n = tb_s ? a_sum : tb_o;
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && e_exec && eu.maddr == MA_SUM && (eu.mem != MO_NONE || eu.taddr == TA_ADDR) && a_sum !== sum33[31:0])
      $error("arm9_core: address adder %h, ALU %h", a_sum, sum33[31:0]);
`endif

  // E's data request (and M's request sent again: m_rq)
  logic        e_dreq, e_creq, m_rq;
  logic [31:0] e_wdata;
  logic [3:0]  e_be;
  logic [31:0] st_data;
  logic        m_pend, m_ans;          // M's access was refused / has an answer this cycle
  // SWP's load already saved Rm in the M replay register. A byte
  // swap needs only its low byte, which is unmodified by replication.
  assign st_data = eu.st_temp ? (REQ1 ? d_wd : m_dwd) : e_c;
`ifndef SYNTHESIS
  logic [31:0] swp_original;
  logic        swp_first = 1'b0;
  always_ff @(posedge clk) begin
    if (!rst && e_live && eu.st_save) swp_original <= e_c;
    if (!stall) swp_first <= e_live && eu.st_save;
    if (!rst && e_live && eu.st_temp && !swp_first) $error("arm9_core: SWP's second half not right behind the first at %h", eu.pc);
    if (!rst && e_live && eu.st_temp &&
        (eu.msize == MS_B ? st_data[7:0] !== swp_original[7:0]
                          : st_data !== swp_original))
      $error("arm9_core: SWP replay operand %h expected %h (pc %h)",
             st_data, swp_original, eu.pc);
  end
`endif
  always_comb begin
    case (eu.msize)
      MS_B: begin e_wdata = {4{st_data[7:0]}};  e_be = 4'b0001 << maddr[1:0]; end
      MS_H: begin e_wdata = {2{st_data[15:0]}}; e_be = maddr[1] ? 4'b1100 : 4'b0011; end
      default: begin e_wdata = st_data; e_be = 4'b1111; end
    endcase
  end
  // (no request from E while M waits without an answer this cycle: it would only be killed)
  assign e_dreq = e_exec && (eu.mem == MO_LOAD || eu.mem == MO_STORE) && !(m_pend && !m_ans);
  assign e_creq = e_exec && eu.mem == MO_CP && !(m_pend && !m_ans);

  logic [31:0] m_da, m_dwd;
  logic        m_dwe, m_dpriv, m_cp, m_cwe;
  logic [3:0]  m_dbe;
  logic [1:0]  m_dsz;
  logic [15:0] m_cop;
  logic        m_seq;
  logic [3:0]  m_cnt;
  // REQ1: arm9_mem's W registers load E's values in the clocks M's copies do (!stall; the data: !stall and a memory uop)
  // and hold them while M waits, so they are M's copies. SWP's operand waits there for the second half, which is always the next uop in E
  // (checked at swp_original; so "a memory uop" in d_ldw is not needed for it: a bug planted there could not show). Only d_req and cp_req, and the address bits the RAMs read
  // again (14:2: the TCMs, the D cache and its tags), still choose between E and M
  assign d_ld     = !stall;
`ifdef ARM9_REQ1W_MUT
  assign d_ldw    = eu.valid && eu.mem != MO_NONE;                // (mutant: the next access's data while M still waits with its own)
`else
  assign d_ldw    = !stall && eu.valid && eu.mem != MO_NONE;
`endif
  wire   rq_m     = m_rq && !REQ1;                                // M's own copies
  assign d_seq    = rq_m ? m_seq : eu.mseq;
  assign d_cnt    = rq_m ? m_cnt : eu.mcnt;
  assign d_req    = m_rq ? (m_mem && !m_cp) : e_dreq;
  assign d_tid    = 1'b0;
  assign d_priv   = rq_m ? m_dpriv : (cpsr[4:0] != M_USR);
  assign d_we     = rq_m ? m_dwe : (eu.mem == MO_STORE);
  assign d_size   = rq_m ? m_dsz : eu.msize;
  assign d_be     = rq_m ? m_dbe : e_be;
  assign d_addr[14:2]           = m_rq ? (REQ1 ? d_wa[14:2] : m_da[14:2]) : maddr[14:2];
  assign {d_addr[31:15], d_addr[1:0]} = rq_m ? {m_da[31:15], m_da[1:0]} : {maddr[31:15], maddr[1:0]};
  assign d_wdata  = rq_m ? m_dwd : e_wdata;
  assign cp_req   = m_rq ? m_cp : e_creq;
  assign cp_we    = rq_m ? m_cwe : eu.msigned;
  assign cp_op    = rq_m ? m_cop : eu.cp_op;
  assign cp_wdata = rq_m ? m_dwd : e_c;
  // the request E sent while M waited is not performed (arm9_mem: d_kill in its answer cycle)
  logic        kill_q;
  assign d_kill = kill_q || w_rdr;

  // E's CPSR write
  logic        e_aflags;                 // the ALU writes NZCV (FL_DP, no exception entry or SPSR restore)
  logic [3:0]  e_nzcv;
  logic        e_afl_ns;                 // e_aflags without stall
  (* keep *) logic [3:0] cf_oth;         // the flags' next value without the ALU's: W's, M's MSR, E's CPSR write, else held
  logic        cf_alu;                   // the ALU's NZCV goes in (FL_DP in E, no W / M CPSR write)
  assign e_afl_ns = e_exec && eu.flags == FL_DP && !eu.exc && !(eu.restore && !eu.wpc && spsr_ok);
  assign e_aflags = e_afl_ns && !stall;
  // Z of an add without the carry chain: x + y + ci is zero exactly when every bit's x^y equals the carry into it,
  // and that carry is (x|y) one bit down (ci at bit 0) (#1939 block fit: bypass -> shifter -> adder -> res -> zero
  // test -> CPSR Z, -1.26 ns)
  // Operand order does not change a ^ b. For a subtract, compare that
  // XOR with the complement of the carry relation for x + ~y.
  // Keep the word-wide swap and inversion off the XOR path.
  wire z_reverse = eu.alu == AL_RSB || eu.alu == AL_RSC;
  wire z_sub = z_reverse || eu.alu == AL_SUB || eu.alu == AL_CMP || eu.alu == AL_SBC;
  wire [31:0] z_bits = opa ^ sh_out;
  wire [30:0] z_carry = z_sub ? z_bits[30:0] & (z_reverse ? opa[30:0] : sh_out[30:0])
                              : opa[30:0] | sh_out[30:0];
  logic        z_ci, z_add;
  always_comb begin
    case (eu.alu)
      AL_SUB, AL_CMP, AL_RSB: z_ci = 1'b1;
      AL_ADC, AL_SBC, AL_RSC: z_ci = cpsr[29];
      default:                z_ci = 1'b0;
    endcase
    z_add = z_bits == {z_carry, z_ci ^ z_sub};
  end
  // m_wd when it is not the adder's sum: link, base write-back, or res_o
  logic [31:0] wd_o, m_wd_next;
  logic        e_wd_sum, e_wd_sat;
  function automatic logic result_is_sum(input logic [4:0] op);
    case (op)
      AL_AND, AL_TST, AL_EOR, AL_TEQ, AL_ORR, AL_MOV, AL_BIC, AL_MVN, AL_CLZ, AL_PSR: return 1'b0;
      default: return 1'b1;
    endcase
  endfunction
  // the base write-back value as a WS_TWB uop in E reads it. TMX: a block transfer's first uop has it as its result (the
  // ALU's sum is the address adder's: checked below), so m_wd holds it while that uop is in M; temp_wb has it from the
  // next clock on (#4394 17asR: oh_b -> e_b -> shifter -> address adder -> temp_wb, -1.228 ns; its operand is the
  // immediate, so the shifter's part of that path was never real)
`ifdef ARM9_TWBM_MUT
  wire [31:0] twb = temp_wb;                                       // (mutant: the uop right behind reads the last transfer's)
`else
  wire [31:0] twb = TMX && m_twb ? m_wd : temp_wb;
`endif
  assign wd_o = (eu.wsrc == WS_LINK) ? eu.link : (eu.wsrc == WS_TWB) ? twb : res_o;
  // The write source and operation class settle in D. Only overflow for
  // a saturating write still reaches the sum-select mux late in E.
  assign m_wd_next = (e_wd_sum && !(e_wd_sat && add_v)) ? sum33[31:0] : wd_o;
`ifndef SYNTHESIS
  // simulation: temp_wb against its write under e_live (the stalled form), wherever a uop reads it
  logic [31:0] twb_ref;
  always_ff @(posedge clk) begin
    if (e_live && eu.taddr == TA_BLOCK) twb_ref <= a_sum;
    if (!rst && e_exec && eu.wsrc == WS_TWB && twb !== twb_ref)
      $error("arm9_core: temp_wb %h, the stalled form's %h (pc %h)", twb, twb_ref, eu.pc);
  end
`endif
`ifndef SYNTHESIS
  // simulation: list setup uses a plain immediate add or subtract.
  always_ff @(posedge clk) begin
    if (!rst && e_live && eu.taddr == TA_BLOCK && a_sum !== sum33[31:0])
      $error("arm9_core: block writeback %h, the ALU's %h (pc %h)", a_sum, sum33[31:0], eu.pc);
    if (!rst && e_live && (eu.taddr == TA_NEXT || eu.taddr == TA_ADDR || eu.taddr == TA_BLOCK) &&
        tb_n !== ((eu.taddr == TA_BLOCK) ? (eu.blk_u ? opa : sum33[31:0]) : maddr))
      $error("arm9_core: temp_base next %h, the case's %h (pc %h)", tb_n, (eu.taddr == TA_BLOCK) ? (eu.blk_u ? opa : sum33[31:0]) : maddr, eu.pc);
  end
`endif
`ifndef SYNTHESIS
  // simulation: CLZ's operand is the shifter's input unchanged
  always_ff @(posedge clk)
    if (!rst && eu.valid && e_exec && eu.alu == AL_CLZ && sh_out !== e_b) $error("arm9_core: CLZ operand %h past the shifter, %h before (pc %h)", sh_out, e_b, eu.pc);
`endif
`ifndef SYNTHESIS
  // simulation: res and m_wd's input as the one mux they replace
  always_ff @(posedge clk)
    if (!rst && eu.valid) begin
      logic [31:0] r0, w0, w1;
      case (eu.alu)
        AL_AND, AL_TST, AL_EOR, AL_TEQ, AL_ORR, AL_MOV, AL_BIC, AL_MVN: r0 = lres;
        AL_PSR:         r0 = psr_val;
        AL_QADD, AL_QSUB: r0 = add_v ? (sum33[31] ? 32'h7FFFFFFF : 32'h80000000) : sum33[31:0];
        default:        r0 = (eu.alu == AL_CLZ) ? res_o : sum33[31:0];
      endcase
      w0 = (eu.wsrc == WS_LINK) ? eu.link : (eu.wsrc == WS_TWB) ? twb : r0;
      w1 = m_wd_next;
      if (res !== r0 || w1 !== w0) $error("arm9_core: result %h / %h, the one mux's %h / %h (pc %h)", res, w1, r0, w0, eu.pc);
      // m_res is res except a saturating op's, which nothing reads from m_res
      if (eu.alu != AL_QADD && eu.alu != AL_QSUB && res_m !== res) $error("arm9_core: m_res input %h, res %h (pc %h)", res_m, res, eu.pc);
      if ((eu.alu == AL_QADD || eu.alu == AL_QSUB) && (eu.rdr == RD_ALU || eu.msr)) $error("arm9_core: a saturating op redirects or writes a PSR (pc %h)", eu.pc);
    end
`endif
  // N and Z of a logical op from the logic result alone, not through res (whose mux also carries the adder: #1946
  // block fit, adder -> res -> zero test -> CPSR Z, -1.34 ns)
  assign e_nzcv   = {alu_arith ? sum33[31] : lres[31], alu_arith ? z_add : (lres == 32'h0),
                     alu_arith ? add_c : shc_res, alu_arith ? add_v : cpsr[28]};
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && eu.valid && eu.flags == FL_DP && (e_nzcv[3] != res[31] || e_nzcv[2] != (res == 32'h0)))
      $error("arm9_core: NZ %b%b, the result's %b%b (pc %h)", e_nzcv[3], e_nzcv[2], res[31], res == 32'h0, eu.pc);
`endif
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && eu.valid && eu.flags == FL_DP && alu_arith && z_add != (sum33[31:0] == 32'h0))
      $error("arm9_core: carry-free Z %b, the sum's %b (pc %h)", z_add, sum33[31:0] == 32'h0, eu.pc);
`endif
  logic [31:0] psr_mask;
  assign psr_mask = 32'hF80000FF;
  logic [31:0] e_cpsr_n;               // CPSR after E's uop
  always_comb begin
    logic [31:0] c;
    c = cpsr;
    if (e_exec) begin
      // (NZCV of FL_DP are not here: they go in through e_nzcv at the CPSR's last mux, so no path from the adder
      // runs through this logic: #1951/#1952 block fits, adder -> e_cpsr_n -> five muxes -> cpsr_s, -1.0..-1.2 ns)
      if ((eu.alu == AL_QADD || eu.alu == AL_QSUB) && (add_v || qsat_d)) c[27] = 1'b1;
      if (eu.exc) c = {cpsr[31:8], 1'b1, cpsr[6] | eu.exc_f, 1'b0, eu.exc_mode};
      else if (eu.restore && !eu.wpc && spsr_ok) c = spsr_r & psr_mask;
      if (e_rdr || eu.clr_thumb) c[5] = e_newt;   // (a lone BLX suffix redirects from M: its T is cleared here)
    end
    e_cpsr_n = c;
  end

  // E redirects: known targets (branches, exception vectors, flushes) and BX-like (operand B)
  always_comb begin
    logic t;
    e_rdr = 1'b0;
    e_tgt = eu.link;
    t = cpsr[5];
    // the target is chosen without the condition (it only reaches r_tgt, read under flush): the flags enter at
    // e_rdr alone (#2842 5asR: cpsr_s -> condition -> e_exec inside the target case -> r_tgt -> i_addr -> ITCM
    // address, -0.750 ns)
    case (eu.rdr)
      RD_IMM:  e_tgt = eu.imm;
      RD_ALU:  if (eu.rdx) e_tgt = e_b;
      default: ;
    endcase
    if (e_exec)                           // (while M stalls this repeats harmlessly: D cannot issue meanwhile)
      case (eu.rdr)
        RD_IMM, RD_LINK: e_rdr = 1'b1;
        RD_ALU:  e_rdr = eu.rdx;
        default: ;
      endcase
    if (eu.exc) t = 1'b0;
    if (eu.set_thumb) t = 1'b1;
    if (eu.clr_thumb) t = 1'b0;
    if (eu.rdx && eu.pct == PT_DATA0) t = e_b[0];
    if (eu.restore && !eu.wpc && spsr_ok) t = spsr_r[5];
    e_newt = t;
  end

  // SPSRs (per mode, MLAB): read for the current mode; written by E (exception entry, MSR) and W (abort)
  (* ramstyle = "MLAB, no_rw_check" *) logic [12:0] spsr_m [0:7];
  logic [7:0]  sp_vld;
  // synthesis translate_off
  initial for (int i = 0; i < 8; i++) spsr_m[i] = '1;
  // synthesis translate_on
  assign spsr_r = sp_vld[sidx] ? psr32(spsr_m[sidx]) : 32'h0;
  logic        sp_we;
  logic [2:0]  sp_wa;
  logic [12:0] sp_wd;

  // ---------------------------------------------------------------- multiplier
  // E (start): operands; M: four 17x17 partial products; W: their sum plus the
  // accumulator (32 or 64 bits), written by the lo uop; the hi uop takes the
  // registered high word a clock later
  // mq_a without the flip-flops' synchronous load and clear (#4421, #4426: mq_a -> r_mid -2.067 ns, 14 endpoints, r_hh -1.684): a DSP block's
  // input registers have neither, so synthesis's choice of them for 32 of its 33 bits kept mq_a out in the fabric, 5 to 7 ns of wire from
  // the blocks, where mq_b, which has none, was packed into them in the same fits. The function is the same
  (* altera_attribute = "-name ALLOW_SYNCH_CTRL_USAGE OFF" *) logic [32:0] mq_a;
  logic [32:0] mq_b;
  logic        mq_wy, mq_long;
  logic [31:0] mq_acc, mp_acc, mq_acch;
  logic        mp_wy, mp_long;
  logic signed [33:0] r_hh;
  logic signed [34:0] r_mid;
  logic        [31:0] r_ll;
  logic [63:0] m_prod, m_sum;
  logic [31:0] mh_q;
  logic        mzl_q;                 // the product's low word was zero (the hi uop's Z with mh_q == 0)
  wire         mz_q = mzl_q && mh_q == 32'h0;   // (RC6 #2099: the 64-bit sum -> its 64-bit zero test -> mz_q, -0.67 ns)
  logic [32:0] mul_a, mul_b;
  always_comb begin
    logic [15:0] ha, hb;
    ha = eu.mul_xh ? e_a[31:16] : e_a[15:0];
    hb = eu.mul_yh ? e_b[31:16] : e_b[15:0];
    case (eu.mul_kind)
      MK_XY:   begin mul_a = {{17{ha[15]}}, ha}; mul_b = {{17{hb[15]}}, hb}; end
      // (MULH: the halfword in the top half, so the product's bits 47:16 are the high half's sum, no carry from below)
`ifdef A9_MULHW_MUT
      MK_WY:   begin mul_a = {e_a[31], e_a};     mul_b = {1'b0, hb, 16'h0}; end      // (mutant: the halfword's sign lost)
`else
      MK_WY:   begin mul_a = {e_a[31], e_a};     mul_b = MULH ? {hb[15], hb, 16'h0} : {{17{hb[15]}}, hb}; end
`endif
      default: begin mul_a = {eu.mul_signed & e_a[31], e_a}; mul_b = {eu.mul_signed & e_b[31], e_b}; end
    endcase
  end
  always_ff @(posedge clk) begin
    logic signed [16:0] ah, bh;
    logic        [15:0] al, bl;
    logic signed [33:0] p_hl, p_lh;
    if (e_live && eu.mul_start) begin
      mq_a <= mul_a; mq_b <= mul_b;
      mq_wy <= eu.mul_kind == MK_WY;
      mq_long <= eu.mlong;
      mq_acc <= eu.macc ? e_c : 32'h0;
    end
    if (e_live && eu.mulhi) mq_acch <= eu.macc ? e_c : 32'h0;
    if (MULH && e_live && eu.mulhi) mq_acc <= eu.macc ? e_c : 32'h0;   // (the hi uop is a clock or more behind: the lo one's is in mp_acc)
    if (!stall) begin
      ah = mq_a[32:16]; al = mq_a[15:0]; bh = mq_b[32:16]; bl = mq_b[15:0];
      p_hl = ah * $signed({1'b0, bl});
      p_lh = $signed({1'b0, al}) * bh;
      r_hh  <= ah * bh;
      r_ll  <= al * bl;
      r_mid <= {p_hl[33], p_hl} + {p_lh[33], p_lh};
      mp_acc <= mq_acc; mp_wy <= mq_wy; mp_long <= mq_long;
    end
  end
  always_comb begin
    logic [63:0] p, ps, acc;
    // r_hh << 32 and r_ll do not overlap: their sum is the concatenation, so one 48-bit add with the middle products
    // remains (aa-grind 2026-12-19: was a three-input 64-bit add)
`ifdef A9_MULP_MUT
    p = {r_hh[31:0], r_ll} + ({{29{r_mid[34]}}, r_mid} <<< 15);   // (mutant: the middle products one bit low)
`else
    p = {r_hh[31:0], r_ll} + ({{29{r_mid[34]}}, r_mid} <<< 16);
`endif
    m_prod = p;
    ps  = mp_wy ? {{16{p[47]}}, p[63:16]} : p;   // SMULWy/SMLAWy: bits 47:16 (32 used)
    acc = {mp_long ? mq_acch : 32'h0, mp_acc};
    m_sum = ps + acc;
  end
  // MULH: mq_a and mq_b hold until the next multiply starts, so the partial products are there again in the hi uop's W.
  // The lo uop adds the low halves, the hi uop (and SMULWy / SMLAWy, whose result is there) the high ones, with the two
  // carries kept between them
  logic        mc_p, mc_s;
  wire         mh_sel = w_mulhi || mp_wy;
`ifdef A9_MULHC_MUT
  wire         mh_cp = 1'b0;                                       // (mutant: the product's carry lost)
`else
  wire         mh_cp = w_mulhi && mc_p;
`endif
  wire  [32:0] mh_p = {1'b0, mh_sel ? r_hh[31:0] : r_ll} +
                      {1'b0, mh_sel ? {{13{r_mid[34]}}, r_mid[34:16]} : {r_mid[15:0], 16'h0}} + 33'(mh_cp);
`ifdef A9_MULHS_MUT
  wire  [32:0] mh_s = {1'b0, mh_p[31:0]} + {1'b0, mp_acc};         // (mutant: the accumulator's carry lost)
`else
  wire  [32:0] mh_s = {1'b0, mh_p[31:0]} + {1'b0, mp_acc} + 33'(w_mulhi && mc_s);
`endif
  wire  [31:0] mw_v = MULH ? mh_s[31:0] : w_mulhi ? mh_q : m_sum[31:0];     // the multiply's word W writes
  wire         mw_z = MULH ? mh_s[31:0] == 32'h0 && (!w_mulhi || mzl_q) : w_mulhi ? mz_q : m_sum[31:0] == 32'h0;
  always_ff @(posedge clk) if (w_go && w_mulw && !w_mulhi) begin mc_p <= mh_p[32]; mc_s <= mh_s[32]; end
`ifndef SYNTHESIS
  // simulation: the halves against the 64-bit sum they replace; SMULWy / SMLAWy, whose operand differs, against the 64-bit
  // product's high half (value, and the sign that Q takes)
  wire  [31:0] mh_wy = m_prod[63:32] + mp_acc;
  // (the sum of its own here, with the accumulator's two words as each uop has them: mh_q takes the high word's register a clock
  // too early when the hi uop waited behind the lo one, sim/arm/tools/mulhi_wait.sh)
  logic [31:0] mw_lo;
  always_ff @(posedge clk) if (w_go && w_mulw && !w_mulhi) mw_lo <= mp_acc;
  wire  [63:0] mw_ref = m_prod + (w_mulhi ? {mp_acc, mw_lo} : {32'h0, mp_acc});
  always_ff @(posedge clk)
    if (!rst && MULH && w_go && w_exec && w_mulw && !mp_wy &&
        (w_mulhi ? {mh_s[31:0], mw_z} !== {mw_ref[63:32], mw_ref == 64'h0} : mh_s[31:0] !== mw_ref[31:0]))
      $error("arm9_core: multiply half %h (hi %b), the 64-bit sum's %h", mh_s[31:0], w_mulhi, mw_ref);
  always_ff @(posedge clk)
    if (!rst && MULH && w_go && w_exec && w_mulw && mp_wy && {mh_p[31], mh_s[31:0]} !== {m_prod[63], mh_wy})
      $error("arm9_core: SMULWy / SMLAWy %h, the 64-bit product's %h", mh_s[31:0], mh_wy);
`endif

  // ---------------------------------------------------------------- M
  logic        m_last, m_thumb, m_wsrc_mem, m_rdalu, m_restore, m_mulhi, m_msigned;
  logic [1:0]  m_pct, m_msize, m_alo;
  logic [31:0] m_pc;
  logic [12:0] m_cpsr;
  logic        m_go;                   // M's uop leaves to W this cycle
  logic        m_ok, m_abort;
  assign m_ok    = m_ans && d_ok;
  assign m_abort = m_v && m_exec && m_mem && m_ok && d_abort;
  generate if (SLC) begin : g_slc
    (* keep = 1 *) wire sl_m = m_v && m_exec && m_mem && !w_rdr;
    assign stall = sl_m && !(m_ans && (d_ok_e || d_ok_t));
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && stall !== (m_v && m_exec && m_mem && !m_ok && !w_rdr)) $error("arm9_core SLC: stall %b (pc %h)", stall, m_pc);
`endif
  end else begin : g_slc
    assign stall = m_v && m_exec && m_mem && !m_ok && !w_rdr;
  end endgenerate
  // (not gated by d_wait: a refused access sent again does nothing, and arm9_mem's d_wait -> this -> the request
  // mux -> its request registers was #1896/#1897's w_cpop/w_req/w_addr/tag path, -1.8 ns)
  assign m_rq    = m_v && m_exec && m_pend && !m_ans && !w_rdr && !d_hold;
  assign m_rdr   = m_v && m_exec && m_rdalu && !w_rdr;
  assign m_rdr_a = m_v && m_exec && m_rdalu;
`ifdef ARM9_FLR_MUT
  assign e_rdr_a = eu.valid && (eu.rdr == RD_IMM || eu.rdr == RD_LINK || (eu.rdr == RD_ALU && eu.rdx));       // (mutant: without the condition)
`else
  assign e_rdr_a = eu.valid && (|(e_condition & e_predicates)) && (eu.rdr == RD_IMM || eu.rdr == RD_LINK || (eu.rdr == RD_ALU && eu.rdx));
`endif
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (!rst && flush !== (w_rdr || m_rdr || e_rdr)) $error("arm9_core FLR: flush %b, W %b M %b E %b (pc %h)", flush, w_rdr, m_rdr, e_rdr, eu.pc);
`endif
  assign m_tgt   = m_res;
  assign m_newt  = (m_pct == PT_ARM) ? 1'b0 : cpsr[5];

  // MSR writes the CPSR (or SPSR) from M: it flushes everything behind it, so no younger uop is in E (#1880:
  // register file -> shifter -> result -> MSR's mode check -> CPSR, -3.34 ns)
  logic        m_msr, m_psr_spsr, m_msr_go;
  logic [3:0]  m_msr_mask;
  logic [31:0] m_msr_v;
  logic m_msr_ns;                        // m_msr_go without stall
  assign m_msr_ns = m_v && m_exec && m_msr && !w_rdr;
  assign m_msr_go = m_msr_ns && !stall;
  always_comb begin
    m_msr_v = cpsr;
    if (m_msr_mask[3]) m_msr_v[31:24] = m_res[31:24] & psr_mask[31:24];
    if (m_msr_mask[0] && cpsr[4:0] != M_USR && valid_mode(m_res[4:0]))
      m_msr_v[7:0] = {m_res[7:6], cpsr[5], m_res[4:0]};
  end

  // load alignment (into W's register): per output byte, the data byte E chose, a sign fill or zero; one mux level
  // after arm9_mem's answer (#1960-#1962 full chip: answer -> rotate -> byte/half/sign -> W, -0.4..-0.95 ns)
  logic [1:0]  m_lsrc [0:3];
  logic [1:0]  m_lmode [0:3];
  logic [1:0]  m_lsgn;
  logic [31:0] m_ldv, m_ldv_ref;
  // the load's per-byte selects (a byte, a sign or zero), decoded in M from m_alo, m_msize and m_msigned (registers,
  // early) instead of registered from E's address adder (RC11 #2506 1asR: operand B -> shifter -> address adder ->
  // maddr[1:0] + k -> m_lsrc -0.899 ns). m_alo is E's a (norot ? 0 : maddr[1:0]) for a byte or word and {a[1], 0} for
  // a halfword, whose selects use a[1] only
  always_comb begin
    logic [1:0] a;
    a = m_alo;
    for (int k = 0; k < 4; k++) begin m_lsrc[k] = 2'(a + k); m_lmode[k] = 2'd0; end
    m_lsgn = a;
    if (m_msize == MS_B) begin
      for (int k = 1; k < 4; k++) m_lmode[k] = m_msigned ? 2'd1 : 2'd2;
    end else if (m_msize == MS_H) begin
      m_lsrc[0] = {a[1], 1'b0}; m_lsrc[1] = {a[1], 1'b1};
`ifdef ARM9_LSRC_MUT
      m_lsgn = {a[1], 1'b0};                // (mutant: a halfword's sign from its low byte)
`else
      m_lsgn = {a[1], 1'b1};
`endif
      for (int k = 2; k < 4; k++) m_lmode[k] = m_msigned ? 2'd1 : 2'd2;
    end
  end
  // Format the selected source word, preserving the per-byte rotations and extensions.
  function automatic logic [31:0] lfmt(input logic [31:0] w, input logic [3:0][1:0] src, input logic [3:0][1:0] md,
                                       input logic [1:0] sgn);
    logic sg;
    logic [31:0] v;
    sg = w[{sgn, 3'd7}];
    for (int k = 0; k < 4; k++)
      v[k*8 +: 8] = md[k] == 2'd0 ? w[{src[k], 3'd0} +: 8] : md[k] == 2'd1 ? {8{sg}} : 8'h00;
    return v;
  endfunction
  logic [3:0][1:0] lsrc_p, lmode_p;
  always_comb for (int k = 0; k < 4; k++) begin lsrc_p[k] = m_lsrc[k]; lmode_p[k] = m_lmode[k]; end
  // Decode the source priority once, before selecting the 32 load bits.
  // A DTCM match can overlap ITCM, whose data must win.
  (* keep *) wire lw_it = d_ls_it;
  (* keep *) wire lw_dt = d_ls_dt && !d_ls_it;
  (* keep *) wire lw_rs = !d_ls_it && !d_ls_dt;
  logic [31:0] load_word;
`ifdef ARM9_LFMT_MUT
  assign load_word = (d_lw_dt & {32{lw_it}}) | (d_lw_dt & {32{lw_dt}}) | (d_lw_rs & {32{lw_rs}});
`elsif ARM9_TCM_PRIORITY_MUT
  assign load_word = (d_lw_it & {32{lw_it && !d_ls_dt}}) | (d_lw_dt & {32{d_ls_dt}}) | (d_lw_rs & {32{lw_rs}});
`else
  assign load_word = (d_lw_it & {32{lw_it}}) | (d_lw_dt & {32{lw_dt}}) | (d_lw_rs & {32{lw_rs}});
`endif
  assign m_ldv = lfmt(load_word, lsrc_p, lmode_p, m_lsgn);
`ifndef SYNTHESIS
  always_ff @(posedge clk)
    if (!rst && m_v && m_exec && m_ld && m_ok && m_ldv !== m_ldv_ref)
      $error("arm9_core: load alignment %h, expected %h (alo %0d size %0d)", m_ldv, m_ldv_ref, m_alo, m_msize);
`endif
  always_comb begin
    logic [31:0] rt;
    logic [15:0] h;
    logic [7:0]  b;
    rt = (d_rdata >> {m_alo, 3'b000}) | (d_rdata << (6'd32 - {1'b0, m_alo, 3'b000}));
    if (m_alo == 2'd0) rt = d_rdata;
    h = m_alo[1] ? d_rdata[31:16] : d_rdata[15:0];
    b = rt[7:0];
    case (m_msize)
      MS_B: m_ldv_ref = m_msigned ? {{24{b[7]}}, b} : {24'h0, b};
      MS_H: m_ldv_ref = m_msigned ? {{16{h[15]}}, h} : {16'h0, h};
      default: m_ldv_ref = rt;
    endcase
  end

  // ---------------------------------------------------------------- W
  logic        w_last, w_wen, w_ld, w_mulw, w_mulhi, w_mflag, w_mq, w_wpc, w_restore, w_abort, w_thumb;
  logic [1:0]  w_pct;
  logic [31:0] w_pc;
  logic [12:0] w_cpsr;
  logic [12:0] cpsr_q;                 // the CPSR before E's last write (a data abort's SPSR)
  logic        w_go;
  assign w_go = w_v && !stall;
  logic [31:0] w_val;                  // the value W writes
  assign w_val = w_mulw ? mw_v : w_wd;
  assign w_fw  = w_v && w_exec && w_wen && !w_mulw;
  logic [2:0]  w_sidx;
  assign w_sidx = spsr_idx(cpsr[4:0]);
  assign w_rdr  = w_v && w_exec && (w_wpc || w_abort);
  assign w_tgt  = w_abort ? ((hivecs[0] ? 32'hFFFF0000 : 32'h0) + 32'h10) : w_wd;
  assign w_newt = w_abort ? 1'b0 : (w_pct == PT_DATA0) ? w_wd[0] :
                  (w_restore && w_sidx != 3'd7) ? spsr_r[5] : cpsr[5];

  // the CPSR W leaves (abort entry, LDM^ restore, T of a load into the PC, product flags), applied to the
  // architectural CPSR and, for the retire trace, to the CPSR the uop left E with
  logic        w_cw;
  function automatic logic [31:0] wpsr(input logic [31:0] base);
    logic [31:0] c;
    c = base;
    if (w_abort) c = {cpsr_q[12:8], 19'h0, 1'b1, cpsr_q[6], 1'b0, M_ABT};
    else if (w_wpc) begin
      if (w_restore && w_sidx != 3'd7) c = spsr_r & psr_mask;
      c[5] = w_newt;
    end
    if (w_mflag) begin
      c[31] = mw_v[31];
      c[30] = mw_z;
    end
    if (w_mq && (mw_v[31] != mp_acc[31]) && (m_prod_s31 == mp_acc[31])) c[27] = 1'b1;
    return c;
  endfunction
  logic [31:0] w_cpsr_n, w_cpsr_t;
  always_comb begin
    cf_oth = cpsr_s[12:9];
    if (w_cw && w_v)                   cf_oth = w_cpsr_n[31:28];
    else if (m_msr_ns && !m_psr_spsr)  cf_oth = m_msr_v[31:28];
`ifndef ARM9_CFLAG_MUT
    else if (e_exec)                   cf_oth = e_cpsr_n[31:28];
`endif
  end
  assign cf_alu = !(w_cw && w_v) && !m_msr_ns && e_afl_ns;
  assign w_cw     = w_v && w_exec && (w_abort || w_wpc || w_mflag || w_mq);
  assign w_cpsr_n = wpsr(cpsr);
  assign w_cpsr_t = w_exec ? wpsr(psr32(w_cpsr)) : psr32(w_cpsr);
  assign m_prod_s31 = MULH ? mh_p[31] : mp_wy ? m_prod[47] : m_prod[31];

  assign rf_we = (w_go && w_exec && (w_wen || w_abort)) || (BB && b_v && !rf_we_ns);   // (the base also while W is stalled: no stall in the selects)
  // fsel's W term: every fsel is registered under !stall, where this is rf_we; without stall, d_ok -> stall stays out
  // of D's operand selects (RC8p2 #2280: arm9_mem w_pg -> region -> d_ok -> stall -> rf_we -> fsel)
  assign rf_we_ns = w_v && w_exec && (w_wen || w_abort);
  assign rf_wa = BB && !rf_we_ns ? b_a : w_abort ? 5'd28 : w_wa;
  // (BLK1: a load into the PC that writes a register is an LDM's last word, and the register its base)
`ifdef ARM9_BLK1_MUT
  assign rf_wd = BB && !rf_we_ns ? b_d : w_abort ? (w_pc + 32'd8) : w_val;                                      // (mutant: the PC's value into the base)
`else
  assign rf_wd = BB && !rf_we_ns ? b_d : w_abort ? (w_pc + 32'd8) : !BB && (BLK1 & 2) != 0 && w_wpc ? temp_wb : w_val;
`endif

  assign dbg_wen    = rf_we;
  assign dbg_wa     = {1'b0, rf_wa};
  assign dbg_wd     = rf_wd;
  assign dbg_retire = w_go && (w_last || (w_exec && w_abort));
  assign dbg_tid    = 1'b0;
  assign dbg_pc     = w_pc;
  assign dbg_cpsr   = w_cpsr_t;
  assign dbg_halt   = {1'b0, halted};

  // SPSR writes: W's abort entry, else E's exception entry or MSR
  // SPS (#4420: arm9_mem w_pg -> the regions -> d_ok -> stall -> the writer -> sp_vld, -0.637 ns, and the SPSRs' write port, -0.064): no
  // writer meets a stall. E's and M's uops had not been let in behind a memory access (h_exc), and W's abort ends the stall (w_rdr)
`ifdef ARM9_SPS_MUT
  wire sp_w = SPS ? w_v : w_go, sp_e = SPS ? eu.valid : e_live, sp_m = SPS ? m_msr_ns : m_msr_go;     // (mutant: E's without its condition)
`else
  wire sp_w = SPS ? w_v : w_go, sp_e = SPS ? e_exec : e_live, sp_m = SPS ? m_msr_ns : m_msr_go;
`endif
  always_comb begin
    sp_we = 1'b0; sp_wa = sidx; sp_wd = psr13(cpsr);
    if (sp_w && w_exec && w_abort) begin
      sp_we = 1'b1; sp_wa = spsr_idx(M_ABT); sp_wd = cpsr_q;
    end else if (sp_e && eu.exc) begin
      sp_we = 1'b1; sp_wa = spsr_idx(eu.exc_mode); sp_wd = psr13(cpsr);
    end else if (sp_m && m_psr_spsr && spsr_ok) begin
      sp_we = 1'b1; sp_wa = sidx;
      sp_wd = psr13(spsr_r);
      if (m_msr_mask[3]) sp_wd[12:8] = m_res[31:27];
      if (m_msr_mask[0]) sp_wd[7:0] = m_res[7:0];
    end
  end

`ifndef SYNTHESIS
  // against the form with the stall in each writer
  wire       sp_we_o = (w_go && w_exec && w_abort) || (e_live && eu.exc) || (m_msr_go && m_psr_spsr && spsr_ok);
  wire [2:0] sp_wa_o = (w_go && w_exec && w_abort) ? spsr_idx(M_ABT) : (e_live && eu.exc) ? spsr_idx(eu.exc_mode) : sidx;
  always_ff @(posedge clk)
    if (!rst && (sp_we !== sp_we_o || (sp_we_o && sp_wa !== sp_wa_o)))
      $error("arm9_core SPS: SPSR write %b to %0d, not %b to %0d (pc %h)", sp_we, sp_wa, sp_we_o, sp_wa_o, eu.pc);
`endif
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst && reset_pc0[0]) $error("arm9_core: reset_pc0 %h has bit 0 set (PC bit 0 is a constant 0)", reset_pc0);
`endif
  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk) begin
    if (sp_we) begin spsr_m[sp_wa] <= sp_wd; sp_vld[sp_wa] <= 1'b1; end
    if (rst) begin
      fpc <= {reset_pc0[31:1], 1'b0}; fth <= 1'b0;   // (PC bit 0 is always 0: r_tgt clears it, +2/+4 keep it;
                                                     //  written as a constant so synthesis drops the loop, aa-grind)
      f1_v <= 1'b0; ep <= 1'b0; i_one <= 1'b0;
      q_n <= 2'd0; q_rp <= 1'b0;
      cpsr_s <= psr13({24'h0, 8'hD3});
      mcl <= mclass(5'h13);
      cpsr_q <= psr13({24'h0, 8'hD3});
      halted <= 1'b0; irq_r <= 1'b0; fiq_r <= 1'b0;
      ustep <= 2'd0; bl_v <= 1'b0;
      eu <= '0;
      e_condition <= '0;
      m_v <= 1'b0; m_pend <= 1'b0; m_ans <= 1'b0;
      w_v <= 1'b0;
      wq_en <= 1'b0;
      b_v <= 1'b0;
      kill_q <= 1'b0;
      sp_vld <= 8'h0;
    end else begin
      irq_r <= irq[0];
      fiq_r <= fiq[0];
      if (wake[0] || fiq[0]) halted <= 1'b0;
      if (e_live && eu.wfi) halted <= 1'b1;

      // ---- F / F2
      f1_v  <= fetch_en;
      f1_pcl <= {f_pc[1], 1'b0};
      f1_th <= f_th;
      f1_ep <= flush ? !ep : ep;
      if (flush || f_rew) ep <= !ep;
      if (!flush && f_rew) begin fpc <= {f1_pc[31:1], 1'b0}; fth <= f1_th; end
      else begin
        fpc[31:1] <= fetch_en ? f_pc[31:1] + (f_th ? 31'd1 : 31'd2) : f_pc[31:1];
        fpc[0] <= 1'b0;
        fth <= f_th;
      end
      if (flush) i_one <= 1'b0;
`ifdef ARM9_STL_MUT
      else if (f_rew) i_one <= !STL;                 // (mutant: never one at a time)
`else
      else if (f_rew) i_one <= !(STL && i_stl);
`endif
      else if (f_take) i_one <= 1'b0;
      // the queue: D takes the head when it issues an instruction's last uop
      begin
        logic pop;
        logic [1:0] rs;                     // the ring slot the answer goes into (1 or 2)
        pop = have && !stall && !inject && !mf;     // (not d_go: a flush clears the queue anyway)
        // (docs/arm9-fetch-queue.md, design B) the answer goes into the first free slot every clock, taken or not: an
        // answer not taken lies beyond the count and is overwritten. i_ok (f_take) reaches only q_n, no data register
        // (RC10 #2361: I-tag -> i_ok -> f_take -> the slot's enable -> q_w -0.588); the shift queue kept in
        // simulation (so_*) is checked against these entries every clock
        rs = (q_n == 2'd1) ? (q_rp ? 2'd2 : 2'd1) : (q_rp ? 2'd1 : 2'd2);
        if (q_n == 2'd1 || q_n == 2'd2) begin        // behind the head: entry q_n's ring slot
          q_w[rs]  <= TLX ? i_rdata : {fill_word[31:7], i_rdata[6], fill_word[5:2], i_rdata[1], fill_word[0]};
          q_th[rs] <= f1_th; q_ab[rs] <= i_abort;
          q_hw[rs] <= a_hw; q_cls[rs] <= a_cls; q_kind[rs] <= f1_th ? i_rtop[6:4] : TK_ARM; q_pa[rs] <= f1_th && tx_pcalign;
        end
        if (pop && q_n >= 2'd2) begin               // the head takes entry 1 from the ring
          q_w[0] <= tail_next;
          q_th[0] <= q_th[q_rp ? 2 : 1]; q_ab[0] <= q_ab[q_rp ? 2 : 1];
          q_hw[0] <= q_hw[q_rp ? 2 : 1]; q_cls[0] <= q_cls[q_rp ? 2 : 1]; q_kind[0] <= q_kind[q_rp ? 2 : 1];
          q_pa[0] <= TLX ? tail_th && tail_pcalign : q_pa[q_rp ? 2 : 1];
          q_rp <= !q_rp;
        end else if (q_n == 2'd0 || pop) begin        // an empty queue, or its last entry leaves: the answer is the head
          q_w[0]  <= fill_word; q_th[0] <= f1_th; q_ab[0] <= i_abort;
          q_hw[0] <= a_hw; q_cls[0] <= a_cls; q_kind[0] <= f1_th ? i_rtop[6:4] : TK_ARM; q_pa[0] <= f1_th && tx_pcalign;
        end
        // The count chooses the next PC ahead of decode's late pop decision.
        // When the count is zero, have (and therefore pop) is false.
        if (q_n == 2'd0 || pop)
`ifdef A9_QHPC_MUT
          q_hpc <= q_n[1] ? pc8_h : f1_pc;            // (mutant: the next head one word late)
`elsif A9_PC0_MUT
          q_hpc <= {q_n[1] ? link4_h[31:1] : f1_pc[31:1], 1'b1};   // (mutant: bit 0 set)
`else
          q_hpc <= {q_n[1] ? link4_h[31:1] : f1_pc[31:1], 1'b0};   // (q_hpc + 2/4: h_pc is q_hpc, h_th q_th[0]; bit 0 always 0)
`endif
        q_n <= flush ? 2'd0 : q_n - {1'b0, pop} + {1'b0, f_take};
      end

      // ---- D
      // BLT (#4403: arm9_mem mr_cut -> w_rm -> d_ok -> stall -> d_go -> bl_t's enable, -1.057 ns, 26 endpoints). The head's last load
      // is the clock it issues; bl_t is read by a BL suffix alone, behind its prefix (bl_v, set as before)
`ifdef ARM9_BLT_MUT
      if (BLT && c_kind == TK_BL1) bl_t <= c_tgt;             // (mutant: also from an empty queue's slot)
`else
      if (BLT && h_v && c_kind == TK_BL1) bl_t <= c_tgt;
`endif
      if (flush) begin
        ustep <= 2'd0;
        bl_v <= 1'b0;
      end else if (d_go) begin
        if (!inject) begin
          ustep <= more ? nstep : 2'd0;
          if (c_cls == C_BLK) rl_r <= blk_mg ? lowest16(rl_rest) : nrl_r;
          bl_v <= (c_kind == TK_BL1) && c_cls == C_TBR;
          if (!BLT && c_kind == TK_BL1) bl_t <= c_tgt;
        end else
          bl_v <= 1'b0;
      end
      if (!stall) begin
        eu <= u;
        for (int c = 0; c < 15; c++) e_condition[c] <= u.cond == 4'(c);
        fs_a <= fsel(u.ra); fs_b <= fsel(u.rb); fs_c <= fsel(u.rc);
        oh_a <= VIS ? oh_a_vis : TMX ? oh_a_next : onehot(fsel(u.ra), u.a_pc); oh_b <= onehot(fsel(u.rb), u.b_imm || u.b_pc); oh_c <= oh_c_next;
`ifdef ARM9_EBW_MUT
        e_bw <= m_wd;
`else
        e_bw <= m_ld ? m_ldv : m_wd;          // (masked in E by oh_b[2])
`endif
        kb_imm <= u.b_imm;
`ifdef ARM9_KCONST_MUT
        kconst <= u.pcv;
`else
        kconst <= u.b_imm ? u.imm : u.pcv;
`endif
        e_wd_sum <= result_is_sum(u.alu) && u.wsrc != WS_LINK && u.wsrc != WS_TWB;
        e_wd_sat <= u.alu == AL_QADD || u.alu == AL_QSUB;
        e_swap <= u.alu == AL_RSB || u.alu == AL_RSC || u.alu == AL_QADD || u.alu == AL_QSUB;
        e_inv  <= u.alu == AL_SUB || u.alu == AL_CMP || u.alu == AL_SBC || u.alu == AL_RSB || u.alu == AL_RSC || u.alu == AL_QSUB;
        a_imm <= u.b_imm && u.sh_type == SH_LSL && !u.sh_reg && u.sh_amt == 8'd0;
        e_shc <= d_shc;
        e_shc.keep <= RSC ? d_keep_rsc : d_keep;
        e_shc.rot <= d_rot;
        if (!u.sh_reg) e_shc.fasr <= e_fasr_n;
        e_shn <= u.sh_type == SH_LSL && !u.sh_reg && u.sh_amt == 8'd0;
        if (!d_go) eu.valid <= 1'b0;
      end
      if (m_rdr || w_rdr) eu.valid <= 1'b0;

      // ---- E
      if (e_live) begin
        case (eu.taddr)
          TA_NEXT:  begin temp_base <= tb_n; temp_inc <= 1'b1; end
          TA_BLOCK: begin temp_base <= tb_n; temp_inc <= eu.blk_pu; end
          TA_ADDR:  begin temp_base <= tb_n; temp_inc <= 1'b0; end
          default: ;
        endcase
        if (!BLT && eu.amt_save) begin temp_amt <= e_c[7:0]; temp_sh_type <= eu.sh_type; end
      end
      // BLT: read by the instruction's second uop alone, which is always the next one in E (#4403: mr_cut -> stall -> its enable, -0.410 ns)
      if (BLT && eu.valid && eu.amt_save) begin temp_amt <= e_c[7:0]; temp_sh_type <= eu.sh_type; end
      // temp_wb without the stall: a block transfer's first uop (TA_BLOCK, the only writer) writes it in each clock it
      // holds E. Only the transfer's later uops read it (WS_TWB, in E), after the clock it leaves E, whose write is
      // e_live's; a first uop killed in E (m_rdr / w_rdr, under e_exec) writes nothing in its last clock and its later
      // uops never issue. (#4196 13asR arm9_mem w_pg -> the region -> d_ok -> stall -> temp_wb's enable, -0.501 ns,
      // 26 endpoints.) Checked below against the stalled form wherever it is read
`ifdef ARM9_TWB_MUT
      if (e_exec && (eu.taddr == TA_BLOCK || (stall && eu.taddr == TA_NEXT))) temp_wb <= a_sum;   // (mutant: a stalled transfer uop writes it too)
`else
      if (TMX) begin if (m_twb) temp_wb <= m_wd; end
      else if (e_exec && eu.taddr == TA_BLOCK) temp_wb <= a_sum;
`endif
      if (!stall) cpsr_q <= cpsr_s;
      kill_q <= stall && (e_dreq || e_creq) && !m_rq;

      // ---- E -> M
      if (!stall) begin
        m_v      <= eu.valid && !m_rdr && !w_rdr;
        m_exec   <= e_exec;
        m_twb    <= TMX && e_exec && eu.taddr == TA_BLOCK;
        m_last   <= eu.last;
        m_pc     <= eu.pc;
        m_thumb  <= eu.thumb;
        m_wen    <= eu.wen;
        m_wa     <= eu.wa;
        m_lw     <= eu.lw;
        m_bwen   <= BB && eu.bwen;
        m_bwa    <= eu.bwa;
        m_lbw    <= eu.lbw;
        m_wsrc_mem <= eu.wsrc == WS_MEM;
        m_ld     <= eu.mem == MO_LOAD || (eu.mem == MO_CP && !eu.msigned);
        m_ldbh   <= eu.ldbh;
        m_mem    <= eu.mem != MO_NONE;
        m_cp     <= eu.mem == MO_CP;
        m_mulw   <= eu.mulw;
        m_mulhi  <= eu.mulhi;
        m_mflag  <= eu.mflag;
        m_mq     <= eu.mq;
        m_wpc    <= eu.wpc;
        m_pct    <= eu.pct;
        m_restore <= eu.restore;
        m_msr    <= eu.msr;
        m_psr_spsr <= eu.psr_spsr;
        m_msr_mask <= eu.msr_mask;
        m_rdalu  <= eu.rdr == RD_ALU && !eu.rdx;
        m_msize  <= eu.msize;
        m_msigned <= eu.msigned;
        m_alo    <= eu.norot ? 2'b00 : (eu.msize == MS_H) ? {maddr[1], 1'b0} : maddr[1:0];
        m_res    <= res_m;
        m_wd     <= m_wd_next;
        m_fw_r   <= e_exec && eu.wen && eu.wsrc != WS_MEM && !eu.mulw;
        m_cpsr   <= psr13(e_aflags ? {e_nzcv, e_cpsr_n[27:0]} : e_cpsr_n);
        m_da <= maddr; m_seq <= eu.mseq; m_cnt <= eu.mcnt;
        // A decode bubble cannot replace a pending SWP operand.
        if (eu.valid && eu.mem != MO_NONE) m_dwd <= e_wdata;
        m_dwe <= eu.mem == MO_STORE; m_dbe <= e_be; m_dsz <= eu.msize;
        m_dpriv <= cpsr[4:0] != M_USR;
        m_cwe <= eu.msigned; m_cop <= eu.cp_op;
        m_ans  <= e_dreq || e_creq;
        m_pend <= 1'b0;
      end else begin
        // M waits: an answer that was refused leaves it pending; it is sent again (m_rq)
        if (m_ans && !d_ok) m_pend <= 1'b1;
        m_ans <= m_rq;
      end
      if (w_rdr) m_v <= 1'b0;
      // w_go, m_msr_go and e_live all need !stall: the writer is chosen without stall, which gates it last
      // (#2843 7asR: arm9_mem's hit -> d_ok -> stall -> the priority muxes -> cpsr_s, -0.722 ns)
`ifdef ARM9_CPSR_STALL_MUT
      if (1'b1) begin
`else
      if (!stall) begin
`endif
        if (w_cw && w_v)                    cpsr_s <= psr13(w_cpsr_n);
        else if (m_msr_ns && !m_psr_spsr)   cpsr_s <= psr13(m_msr_v);
        else if (e_exec)                    cpsr_s <= psr13(e_cpsr_n);
        if (w_cw && w_v)                    mcl <= mclass(w_cpsr_n[4:0]);
`ifndef ARM9_MCL_MUT
        else if (m_msr_ns && !m_psr_spsr)   mcl <= mclass(m_msr_v[4:0]);
`endif
        else if (e_exec)                    mcl <= mclass(e_cpsr_n[4:0]);
        // the ALU's flags take a select of their own at the end (#1905: shifter -> adder -> V -> the CPSR's case
        // and priority muxes, -1.16 ns); e_cpsr_n's flag bits are the same, this only shortens the path
        // the flags: the ALU's NZCV at the flop's last select, the other writers' (or the held flags) as a kept
        // node beside it (#3352 / #3368: e_bw -> shifter -> Z -> five CPSR mux levels -> cpsr_s, -0.14..-0.18 ns)
        cpsr_s[12:9] <= cf_alu ? e_nzcv : cf_oth;
      end

      // ---- M -> W
      if (!stall) begin
        w_v      <= m_v && !w_rdr;
        w_exec   <= m_exec;
        w_last   <= m_last;
        w_pc     <= m_pc;
        w_thumb  <= m_thumb;
        w_wen    <= m_wen;
        w_wa     <= m_wa;
        w_ld     <= m_ld;
        w_mulw   <= m_mulw;
        w_mulhi  <= m_mulhi;
        w_mflag  <= m_mflag;
        w_mq     <= m_mq;
        w_wpc    <= m_wpc;
        w_pct    <= m_pct;
        w_restore <= m_restore;
        w_abort  <= m_abort;
        w_wd     <= m_ld ? m_ldv : m_wd;
        w_cpsr   <= (m_exec && m_msr && !m_psr_spsr) ? psr13(m_msr_v) : m_cpsr;
      end
      if (w_rdr) w_v <= 1'b0;
      // the product's high word for the hi uop, a clock behind
      if (w_go && w_mulw && !w_mulhi) begin
        mh_q <= m_sum[63:32];
        mzl_q <= MULH ? mh_s[31:0] == 32'h0 : m_sum[31:0] == 32'h0;
      end

      // ---- W
      if (BB) begin
        if (!rf_we_ns || (w_go && rf_wa == b_a)) b_v <= 1'b0;
`ifndef A9_BBW_MUT
        if (!stall && m_v && m_exec && m_bwen && !w_rdr) begin
`else
        if (!stall && m_v && m_bwen && !w_rdr) begin        // (mutant: a load that isn't executed writes its base)
`endif
          b_v <= 1'b1; b_d <= m_wd;
          if (!BAE) begin b_a <= m_bwa; b_l <= m_lbw; end
        end
        // BAE (#4422: arm9_mem w_pg -> the regions -> d_ok -> stall -> b_a's enable, -1.121 ns, and b_l's, -0.646): the number alone may come
        // early. If none waits it isn't read; one that is written this clock (W writes nothing) leaves; one that W holds back is of
        // the same register, or h_b had not let M's uop in. b_d keeps the stall: E's operand may still be reading it
`ifdef ARM9_BAE_MUT
        if (BAE && m_v && m_exec && m_mem) begin b_a <= m_bwa; b_l <= m_lbw; end                       // (mutant: also from a uop without a base)
`else
        if (BAE && m_v && m_exec && m_bwen && !w_rdr) begin b_a <= m_bwa; b_l <= m_lbw; end
`endif
      end
      if (!stall) begin
        wq_en <= rf_we;
        wq_a  <= rf_wa;
        wq_d  <= rf_wd;
      end
    end
  end
  assign m_fw = m_v && m_fw_r;
`ifndef SYNTHESIS
  // simulation: b_v as E's uop saw it (a base written during a stall is still what E's select takes), and a base that
  // still waits is only replaced by one of the same register
  logic b_ev;
  logic [4:0] b_ao;                      // the number as loaded under !stall, with its logical one
  logic [3:0] b_lo;
  always_ff @(posedge clk) begin
    if (!rst && BB && !stall && m_v && m_exec && m_bwen && !w_rdr) begin b_ao <= m_bwa; b_lo <= m_lbw; end
    if (!rst && b_v && (b_a !== b_ao || b_l !== b_lo)) $error("arm9_core BAE: the waiting base is r%0d (%0d), not r%0d (%0d) (pc %h)", b_a, b_l, b_ao, b_lo, m_pc);
    if (rst) b_ev <= 1'b0;
    else if (!stall) b_ev <= BB && ((m_v && m_exec && m_bwen && !w_rdr) || (b_v && rf_we_ns && rf_wa != b_a));
    if (!rst && BB && !stall && m_v && m_exec && m_bwen && !w_rdr && b_v && rf_we_ns && rf_wa != b_a && b_a != m_bwa)
      $error("arm9_core: the base of r%0d is lost (pc %h)", b_a, m_pc);
  end
`endif

`ifndef SYNTHESIS
`ifndef ALTERA_RESERVED_QIS
  // simulation (+a9irq): E, M, W and the data port while the BIOS IRQ handler (0xFFFF0270-0x2A0) is in E or M
  always_ff @(posedge clk)
    if (!rst && $test$plusargs("a9irq") &&
        ((eu.valid && eu.pc[31:12] == 20'hFFFF0 && eu.pc[11:0] >= 12'h270 && eu.pc[11:0] < 12'h2A0) ||
         (m_v && m_pc[31:12] == 20'hFFFF0 && m_pc[11:0] >= 12'h270 && m_pc[11:0] < 12'h2A0)))
      $display("a9irq %0t E[v%0d pc=%08x ex%0d a=%08x b=%08x c=%08x ma=%08x] M[v%0d pc=%08x ex%0d ld%0d ans%0d pend%0d wa=%0d] stall%0d rq%0d | req%0d cp%0d we%0d a=%08x kill%0d | ok%0d rd=%08x ldv=%08x wait%0d cpsr=%03x",
               $time, eu.valid, eu.pc, e_exec, e_a, e_b, e_c, maddr, m_v, m_pc, m_exec, m_ld, m_ans, m_pend, m_wa, stall, m_rq,
               d_req, cp_req, d_we, d_addr, d_kill, d_ok, d_rdata, m_ldv, d_wait[0], cpsr_s);
  // simulation (+vecst): on a store to DTCM-range word 0xFFF of main RAM's 0x02 page (White 2's IRQ vector), the last 48
  // E-stage instructions with their operands, oldest first
  logic [159:0] vs_ring [0:47];
  logic [5:0]   vs_p = 6'd0;
  always_ff @(posedge clk)
    if (!rst && $test$plusargs("vecst")) begin
      if (eu.valid) begin
        vs_ring[vs_p] <= {eu.pc, e_a, e_b, e_c, maddr};
        vs_p <= vs_p == 6'd47 ? 6'd0 : vs_p + 6'd1;
      end
      if (d_req && d_we && d_addr[31:24] == 8'h02 && d_addr[13:2] == 12'hFFF) begin
        $display("vecst %0t store a=%08x wd=%08x M pc=%08x", $time, d_addr, d_wdata, m_pc);
        for (int i = 0; i < 48; i++) begin
          logic [159:0] r;
          r = vs_ring[(int'(vs_p) + i) % 48];
          $display("vecst   E pc=%08x a=%08x b=%08x c=%08x ma=%08x", r[159:128], r[127:96], r[95:64], r[63:32], r[31:0]);
        end
      end
    end
  // simulation (+wtrace=T0 +wtrace_n=N): from time T0 (ns in the whole core, 1 ns timescale) on, every register write and retirement with W's PC and the
  // CPSR (N lines)
  longint wt_t0; int wt_n = -1;
  initial if (!$value$plusargs("wtrace=%d", wt_t0)) wt_t0 = -1; else if (!$value$plusargs("wtrace_n=%d", wt_n)) wt_n = 20000;
  always_ff @(posedge clk)
    if (!rst && wt_t0 >= 0 && $time >= wt_t0 && wt_n > 0 && (rf_we || dbg_retire)) begin
      wt_n <= wt_n - 1;
      $display("wt %0t pc=%08x ret%0d we%0d r%0d=%08x cpsr=%03x", $time, w_pc, dbg_retire, rf_we, rf_wa, rf_wd, cpsr_s);
    end
  // simulation (+a9dbg): the data port and the stall, per clock
  always_ff @(posedge clk)
    if (!rst && $test$plusargs("a9dbg"))
      $display("a9 %0t E[v%0d pc=%08x ex%0d] M[v%0d pc=%08x mem%0d ans%0d pend%0d] stall%0d rq%0d | req%0d we%0d a=%08x wd=%08x kill%0d | ok%0d ab%0d rd=%08x wait%0d",
               $time, eu.valid, eu.pc, e_exec, m_v, m_pc, m_mem, m_ans, m_pend, stall, m_rq, d_req, d_we, d_addr, d_wdata, d_kill,
               d_ok, d_abort, d_rdata, d_wait[0]);
`endif
`ifndef ALTERA_RESERVED_QIS
  // simulation: the queue's entries are consecutive (a push into a non-empty queue lands at the head's PC plus the
  // entries before it)
  always_ff @(posedge clk)
    if (!rst && f_take && !flush && q_n != 2'd0 &&
        f1_pc != q_hpc + {29'h0, q_n} * (q_th[0] ? 32'd2 : 32'd4))
      $error("arm9_core: queue push at %h, the queue expects %h", f1_pc, q_hpc + {29'h0, q_n} * (q_th[0] ? 32'd2 : 32'd4));
  always_ff @(posedge clk)
    if (!rst && f_take && !flush && q_n == 2'd3) $error("arm9_core: an answer taken into a full queue");
  // simulation: the shift queue as it was (writes only on f_take), stepped beside it; every clock the valid entries,
  // the count and the head's PC are the same
  logic [1:0]  so_n;
  logic [31:0] so_hpc;
  logic [31:0] so_w [0:2]; logic so_th [0:2]; logic so_ab [0:2]; logic [15:0] so_hw [0:2];
  logic [4:0]  so_cls [0:2]; logic [2:0] so_kind [0:2]; logic so_pa [0:2];
  always_ff @(posedge clk) begin
    if (rst) so_n <= 2'd0;
    else begin
      logic pop;
      logic [1:0] n;
      pop = have && !stall && !inject && !mf;
      n = so_n;
      if (pop) begin
        for (int e = 0; e < 2; e++) begin
          so_w[e] <= so_w[e + 1]; so_th[e] <= so_th[e + 1]; so_ab[e] <= so_ab[e + 1];
          so_hw[e] <= so_hw[e + 1]; so_cls[e] <= so_cls[e + 1]; so_kind[e] <= so_kind[e + 1]; so_pa[e] <= so_pa[e + 1];
        end
        n = n - 2'd1;
        so_hpc <= so_hpc + (so_th[0] ? 32'd2 : 32'd4);
      end
      if (f_take && !flush) begin
        if (n == 2'd0) so_hpc <= f1_pc;
        so_w[n]  <= a_ins; so_th[n] <= f1_th; so_ab[n] <= i_abort;
        so_hw[n] <= a_hw; so_cls[n] <= a_cls; so_kind[n] <= f1_th ? tx_kind : TK_ARM; so_pa[n] <= f1_th && tx_pcalign;
        n = n + 2'd1;
      end
      so_n <= flush ? 2'd0 : n;
    end
  end
  always_ff @(posedge clk)
    if (!rst) begin
      if (so_n !== q_n) $error("arm9_core: queue count %0d, the shift queue's %0d", q_n, so_n);
      if (so_n != 2'd0 && so_hpc !== q_hpc) $error("arm9_core: queue head pc %h, the shift queue's %h", q_hpc, so_hpc);
      for (int i = 0; i < 3; i++) if (i < int'(so_n)) begin
        int k;
        logic [31:0] expected;
        k = i == 0 ? 0 : (i == 1) == !q_rp ? 1 : 2;     // entry i's slot: 0 the head, 1 and 2 the ring from q_rp
        expected = q_th[k] ? {so_w[i][31:14], q_w[k][13:12], so_w[i][11:7], q_w[k][6],
                              so_w[i][5:2], q_w[k][1], so_w[i][0]} : so_w[i];
        // (TLX: a Thumb slot of the ring is the raw word; its expansion is checked as it becomes the head)
        if (TLX && i != 0 && q_th[k]) expected = q_w[k];
        if ((i == 0 ? h_w !== so_w[i] : q_w[k] !== expected) ||
            q_th[k] !== so_th[i] || q_ab[k] !== so_ab[i] || q_hw[k] !== so_hw[i] ||
            q_cls[k] !== so_cls[i] || q_kind[k] !== so_kind[i] || (!(TLX && i != 0) && q_pa[k] !== so_pa[i]))
          $error("arm9_core: queue entry %0d %h, the shift queue's %h", i, q_w[k], so_w[i]);
      end
    end
  // simulation: the field reads cover the decode's (a miss would be a missed hazard); +a9hz counts the holds the
  // field check adds over the decode's (time against the DS)
  longint hz_extra = 0, hz_all = 0;
  always_ff @(posedge clk)
    if (!rst && h_v && !inject) begin
      for (int r = 0; r < 15; r++)
        if (rd_checked(u, 4'(r)) && !rd_f(4'(r)) && c_cls != C_NOP)       // (C_NOP, a PLD or data like one: never executed)
          $error("arm9_core: field reads miss r%0d (pc %h, cls %0d, step %0d)", r, h_pc, c_cls, ustep);
      if (e_ldx) begin hz_all <= hz_all + 1; if (rd_f(eu.lw) && !rd_checked(u, eu.lw)) hz_extra <= hz_extra + 1; end
    end
  final if ($test$plusargs("a9hz")) $display("a9hz: load-use checks %0d, holds the field check adds %0d", hz_all, hz_extra);
`endif
  // simulation: a uop never sits in E while M's load result it reads is still in M (the interlock)
  always_ff @(posedge clk)
    if (!rst && eu.valid && m_v && m_exec && m_ld && m_wen && rd_checked(eu, m_lw) && !stall)
      $error("arm9_core: E reads r%0d while its load is in M", m_wa);
`endif
endmodule
