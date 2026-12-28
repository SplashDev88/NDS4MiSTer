// arm7_ds: a compact ARMv4T core, the DS's ARM7TDMI, laid out as the real one: F, D and E shift together, every
// instruction runs in E, and E reads its operands itself. One ARM7 cycle = two clocks (ph 0, 1):
//   ph 0: the register file (one MLAB, read without a clock) gives Rm or a store's data; rotator -> sho
//   ph 1: it gives Rn; adder and logic -> the register file, the flags, pc_f or addr, at the end of ph 1
// So there are no operand registers and no bypass: a read in either phase sees every earlier write. r15 is pc_f, E's
// PC + 8 (+ 4): nothing leaves E unless the word behind it was fetched, as the real core's bus stalls everything.
// Index 15 of the register file is spare: it holds what the real core's r15 has after E's first cycle (PC + 12), and
// a SWP's loaded word.
//
// Ports as arm_cpu's ARM7 side: a request is answered (data, ok) at the next clock edge; ok = 0 asks for it again.
// Halt: an accepted store of 0x80 to HALTCNT (0x04000301) stops it until wake or fiq.
module arm7_ds import arm_pkg::*; #(
  parameter bit MULH = 1'b0,     // 1: a long multiply's product is added up in halves, the low word's in ES_LO, the high word's in ES_LAST (one 32-bit adder
                                 // and one product word into E's adder); 0: all 64 bits at once. Same clocks, same results
  parameter bit RHW = 1'b0,      // 1: the Thumb halfword comes selected from the port (i_rhw by i_hs = pc_f[1], as the ARM9's m_i_rhw): the
                                 // select leaves the fetch RAM -> decode path (#3674: -0.784 ns through it); 0: selected here from i_rdata
  // TMX: timing only, the same results on the same clocks (docs/results/tsp-cpu-20261223). The register write's four sources meet
  // in one mux behind the adder, and an interrupt taken holds the fetch address (its entry adds the rest to LR) instead of
  // stepping it back, so irq is not in front of the fetch adder
  parameter bit TMX = 1'b0,
  // Two exact area cuts (docs/results/room-a7alf-20261224, both need TMX): the same results on the same clocks
  // LOGA: AND, ORR, EOR, BIC, MOV and MVN are formed in the adder's own cells: each bit adds one function of a and b to nothing, so the
  // carries stay 0. The logic beside the adder goes, and the result's mux has one input less
  parameter bit LOGA = 1'b0,
  // LAR: a load's word goes to its register as it came. In E's last cycle, which had nothing to do, the main rotator turns it, cuts it to
  // its size and writes it again; nothing can read the register in between. The loads' own aligner goes. One difference outside: in the last
  // cycle of a load into r15 that is no aligned word (UNPREDICTABLE), the fetch, which nobody uses, asks for the next code word once more
  // and not for the target: never an address made of the word as it came, which could be a register that a read changes
  parameter bit LAR = 1'b0,
  parameter bit SP_M10K = 1'b0   // 0: the SPSRs in an MLAB, read without a clock (the M10K goes to the 3D top line buffer as one RAM, gpu3d_raster LB1 1: docs/results/ndsplay059-room; before, rel15's RAM chain gave it to the 3D early depth); 1: in an M10K, read a clock late (docs/rc8-packing.md row 13; every SPSR user starts clocks after a mode change or SPSR write). The same cycles either way
) (
  input  logic        clk,
  input  logic        rst,
  input  logic        run,
  input  logic [31:0] reset_pc,
  input  logic        hivecs,
  input  logic        irq,
  input  logic        fiq,
  input  logic        wake,
  output logic        i_req,
  output logic [31:0] i_addr,
  input  logic [31:0] i_rdata,
  input  logic        i_ok,
  output logic        i_hs,      // RHW: the halfword the port selects into i_rhw (pc_f[1], this clock)
  input  logic [15:0] i_rhw,     // RHW: i_hs ? i_rdata[31:16] : i_rdata[15:0], selected inside the port
  output logic        d_req,
  output logic        d_we,
  output logic [3:0]  d_be,
  output logic [31:0] d_addr,
  output logic [31:0] d_wdata,
  input  logic [31:0] d_rdata,
  input  logic        d_ok,
  output logic        dbg_wen,
  output logic [4:0]  dbg_wa,
  output logic [31:0] dbg_wd,
  output logic        dbg_retire,
  output logic [31:0] dbg_pc,
  output logic [31:0] dbg_cpsr,
  output logic        dbg_halted
);
  localparam bit W3 = LOGA || LAR;                                 // the result's mux with three legs
  localparam logic [2:0] TK_ARM = 3'd0, TK_B = 3'd1, TK_BL1 = 3'd2, TK_BL2 = 3'd3;
  localparam logic [3:0] K_DP = 4'd0, K_MRS = 4'd1, K_MSR = 4'd2, K_MUL = 4'd3, K_MULL = 4'd4,
                         K_SWP = 4'd5, K_HW = 4'd6, K_BX = 4'd7, K_SDT = 4'd8, K_BLK = 4'd9,
                         K_B = 4'd10, K_SWI = 4'd11, K_UND = 4'd12, K_NOP = 4'd13,
                         K_TB = 4'd14, K_TBL = 4'd15;
  // E's steps: 0 is every instruction's first cycle, LAST the last of a longer one (REFILL after a load into r15)
  localparam logic [2:0] ES_0 = 3'd0, ES_MEM = 3'd1, ES_LAST = 3'd2, ES_REFILL = 3'd3, ES_BLK0 = 3'd4,
                         ES_WAIT = 3'd5, ES_LO = 3'd6, ES_SWPW = 3'd7;

  // ---------------------------------------------------------------- state
  (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] rf [0:31];   // physical registers (arm_pkg::phys_reg)
  localparam string SP_STYLE = SP_M10K ? "M10K, no_rw_check" : "MLAB, no_rw_check";
  (* ramstyle = SP_STYLE *) logic [12:0] spsr [0:4];  // (not reset: only an SPSR read before any write can tell; SP_M10K 0: read without a clock, so not an M10K)
  logic [31:1] pc_f;                       // the fetch address; r15 as E reads it
  logic [12:0] cpsr;                       // psr13: N Z C V Q I F T mode
  logic        ph;
  logic        halted;
  logic        d_v, e_v;
  logic [31:0] d_ins, ins;                 // ARM encoding (Thumb expanded; a Thumb branch has its offset in [21:0])
  logic [2:0]  d_tk;                       // Thumb branch kind
  logic        tk0;                        // E's kind, bit 0: at K_TBL (kinds BL1 = 2, BL2 = 3 only) 0 is BL1, 1 BL2
  logic        d_pcal, tpcal;              // Thumb: r15 reads as (PC+4) & ~3
  logic [3:0]  k;                          // E's kind
  logic        e_mem, e_blk, e_mul, e_mull, e_swp, e_sr, e_rs0, b_usr;
  logic        e_irot;                     // i_rot, registered with k (rel052 #2081 3asR: k -> i_rot -> shn -> rotator -> sho, -0.485 ns)   // (registered: k's most used decodes)
  logic [2:0]  es;                         // E's step
  logic [31:0] sho;                        // the rotator's result
  logic        shc;
  logic [31:0] opc;                        // Rs: a shift amount or the multiplier's operand
  logic [31:0] addr;                       // memory address / block cursor
  logic [15:0] rl;                         // block: registers left
  logic        first;
  logic [1:0]  wcnt;                       // multiply: wait cycles left (mwait - 1: 0..3, ES_WAIT only for mwait 1..4)
  logic        mc;                         // long multiply: the low word's carry
  logic [63:0] prod_q;
  logic [31:0] rf_wd;                      // the last result, for Z
  logic        z_en, z_lo, zq;             // Z lands a clock after the result (a long multiply's from both words)
  logic        x, x_f;                     // an interrupt's entry cycle, and FIQ

  wire  [4:0]  mode = cpsr[4:0];
  wire         tbit = cpsr[5];
  wire  [3:0]  nzcv = cpsr[12:9];
  wire  [2:0]  sidx = spsr_idx(mode);
  wire         has_spsr = (sidx != 3'd7);
  // SP_M10K: read at every edge with the mode before it. A mode change or an SPSR write (an exception's entry, SWI/UND,
  // MSR, MOVS pc / LDM^ with pc) empties E, so the next instruction that reads the SPSR is in E 4 clocks later at the
  // earliest: by then the registered read has the new mode's and the written value (sim check SPQ, below).
  logic [12:0] spsr_q;
  always_ff @(posedge clk) spsr_q <= spsr[has_spsr ? sidx : 3'd0];
  wire  [12:0] spsr_m = SP_M10K ? spsr_q : spsr[has_spsr ? sidx : 3'd0];
  wire  [31:0] r15 = {pc_f, 1'b0};
  wire         z_d = rf_wd == 32'h0 && zq;
  wire         z_now = z_en ? z_d : cpsr[11];      // (for an MRS, read in the ph 0 that Z lands in)

  function automatic logic [31:0] psr32(input logic [12:0] p);
    return {p[12:8], 19'h0, p[7:0]};
  endfunction

  // ---------------------------------------------------------------- Thumb
  logic [31:0] f_arm, f_boff;
  logic [2:0]  f_kind;
  logic        f_pcal;
  assign i_hs = pc_f[1];
  wire [15:0] f_hw = pc_f[1] ? i_rdata[31:16] : i_rdata[15:0];
`ifndef SYNTHESIS
  // RHW: the port's selected halfword is the same function of the same clock's data (a select distributes over the
  // way OR), so it matches every clock, hit or not
  always @(posedge clk) if (RHW && !rst && i_rhw !== f_hw)
    $error("arm7_ds: i_rhw %h != selected halfword %h (pc_f[1] %b, i_rdata %h)", i_rhw, f_hw, pc_f[1], i_rdata);
`endif
  // RHW: an ARM instruction's low half is the port's selected halfword too. In ARM state pc_f[1] is 0 (reset, the
  // vectors and an ARM branch target load it word aligned, the fetch adder steps it by 4), so i_rhw is i_rdata[15:0];
  // the port's 16-bit select of the low half (its ways, the boot ROM) goes, i_rhw's select already exists
`ifdef A7_RHWA_MUT
  wire [31:0] a_ins = RHW ? {i_rdata[31:16], i_rdata[31:16]} : i_rdata;    // (mutant: the high half twice)
`else
  wire [31:0] a_ins = RHW ? {i_rdata[31:16], i_rhw} : i_rdata;
`endif
`ifndef SYNTHESIS
  always @(posedge clk) if (RHW && !rst && run && !tbit && pc_f[1])
    $error("arm7_ds: ARM state with pc_f[1] set (pc_f %h)", {pc_f, 1'b0});
`endif
  arm_thumb u_thumb (.hw(RHW ? i_rhw : f_hw), .v5(1'b0), .arm(f_arm),
                     .kind(f_kind), .boff(f_boff), .pcalign(f_pcal));

  // ---------------------------------------------------------------- decode
  function automatic logic [3:0] kdec(input logic [31:0] ins, input logic [2:0] tk);
    logic [3:0] k;
    k = K_UND;
    if (tk != TK_ARM) k = (tk == TK_B) ? K_TB : (tk == TK_BL1 || tk == TK_BL2) ? K_TBL : K_UND;
    // (NV, cond 4'hF: no K_NOP class; cond_pass(4'hF) is 0, so E does nothing with it whatever its class: aa-grind)
`ifdef A7_NV_KNOP
    else if (ins[31:28] == 4'hF) k = K_NOP;
`endif
    else case (ins[27:25])
      3'b000: begin
        if (ins[7] && ins[4]) begin
          if (ins[6:5] == 2'b00) begin
            if (ins[24:22] == 3'b000)                            k = K_MUL;
            else if (ins[24:23] == 2'b01)                        k = K_MULL;
            else if (ins[24:23] == 2'b10 && ins[21:20] == 2'b00) k = K_SWP;
            else                                                 k = K_UND;
          end else if (!ins[20] && ins[6]) k = K_UND;           // LDRD/STRD: ARMv5
          else                             k = K_HW;
        end else if (ins[24:23] == 2'b10 && !ins[20]) begin
          if (ins[7:4] == 4'b0000)                             k = ins[21] ? K_MSR : K_MRS;
          else if (ins[7:4] == 4'b0001 && ins[22:21] == 2'b01) k = K_BX;
          else                                                 k = K_UND;
        end else k = K_DP;
      end
      3'b001: k = (ins[24:23] == 2'b10 && !ins[20]) ? (ins[21] ? K_MSR : K_UND) : K_DP;
      3'b010: k = K_SDT;
      3'b011: k = ins[4] ? K_UND : K_SDT;
      3'b100: k = K_BLK;
      3'b101: k = K_B;
      3'b110: k = K_UND;
      default: k = ins[24] ? K_SWI : K_UND;
    endcase
    return k;
  endfunction
  wire [3:0] dk = kdec(d_ins, d_tk);

  wire [3:0] rn = ins[19:16], rd = ins[15:12], rs = ins[11:8], rm = ins[3:0];
  wire       is_load = ins[20];
  wire       e_ok    = cond_pass(ins[31:28], nzcv);            // (E's first cycle; a later one has passed)
  wire       e_bimm  = k == K_B || k == K_TB || (k == K_TBL && !tk0);
  wire       alu_wr  = (ins[24:23] != 2'b10);                   // not TST TEQ CMP CMN

  // block transfer
  wire        bempty = ins[15:0] == 16'h0;                       // ARMv4: an empty list moves r15
  wire [15:0] blist = {ins[15] || bempty, ins[14:0]};
  logic [4:0] bcnt;
  always_comb begin
    bcnt = 5'd0;
    for (int i = 0; i < 16; i++) bcnt = bcnt + {4'h0, blist[i]};
    if (bempty) bcnt = 5'd16;
  end
  function automatic logic [3:0] lowest(input logic [15:0] x);
    for (int i = 0; i < 16; i++) if (x[i]) return 4'(i);
    return 4'd0;
  endfunction
  logic [3:0]  br;                                              // the lowest of rl
  wire  [15:0] rl_n = rl & ~(16'h1 << br);                      // the registers left after this one
  wire  [15:0] rl_d = es == ES_0 ? blist : rl_n;
  wire  [4:0]  bmode = (b_usr && es == ES_MEM) ? M_USR : mode;  // S bit: user bank (not LDM with r15)

  // ---------------------------------------------------------------- the register file's one read
  // ph 0: Rm, or the data of a store; Rs before a shift or multiply (then Rm is ph 1's)
  // ph 1: Rn or an accumulator, decided in ph 0 (E's registers have not changed since the last ph 1)
  logic [3:0]  r1_d;
  logic [4:0]  ra1_q;
  wire         e_rs = e_rs0 && es == ES_0;
  always_comb begin
    r1_d = rn;
    if (k == K_TBL) r1_d = 4'd14;
    if ((e_mul || e_mull) && es == ES_0) r1_d = rm;
    else if (e_mul) r1_d = rd;                                  // (MUL: Rd is [19:16], the accumulator [15:12])
    else if (e_mull && es != ES_LAST) r1_d = rd;                // RdLo, then [19:16] RdHi
    else if (!LAR && e_swp && es == ES_LAST) r1_d = 4'hF;
  end
  always_ff @(posedge clk) ra1_q <= phys_reg(r1_d, mode);
  // ph 0's numbers from registers, taken with the instruction (a mode change flushes D, so it is E's mode): only the
  // choice and a block's next register are left in front of the RAM (es -> r0_n -> phys_reg -> RAM -> rotator -> sho, #1486/#1489)
  logic [4:0]  ra_rm, ra_x, ra_br;                             // ra_br: br's, taken with br (its bank: bmode at ES_MEM)
  // ra_x: Rs (a register shift, MUL, MULL: rs_q) or a store's data Rd (SDT / halfword: rd_q), never both in one uop
  // (aa-grind 2026-12-19: one mapper for the two; SDT has bit 26, a halfword transfer bit 7 with bits 6:5 != 0, the
  // register-shift DP and the multiplies neither)
`ifndef SYNTHESIS
  logic [4:0]  ra_rs, ra_rd;                                    // (the two as they were: the RSEL check)
`endif
  // ph 0's choice among the four as a registered one-hot (rs_q: Rs, br_q: the block's next register, rd_q: a store's
  // data, none: Rm), set from the next values of E's registers at every edge (they change only at the edge ending
  // ph 1), so es no longer selects in front of the MLAB (rel15 full chips: es -> ra0 -> MLAB -> rotator -> sho,
  // #2723 -0.108, #2743 -0.487, #2757 -0.286, #2780 -0.438); the numbers stay their own registers
  logic        rs_q, br_q, rd_q;
  wire  [4:0]  ra0 = ({5{rs_q || rd_q}} & ra_x) | ({5{br_q}} & ra_br) | ({5{!rs_q && !br_q && !rd_q}} & ra_rm);
`ifndef SYNTHESIS
  wire         ra0_l = LAR && (e_mem || e_swp) && (is_load || es == ES_LAST);   // LAR: the loaded register (read in ES_LAST; before that nobody looks)
  wire  [4:0]  ra0_c = ra0_l ? ra0 : e_rs ? ra_rs : (es == ES_MEM && !is_load) ? (e_blk ? ra_br : e_mem ? ra_rd : ra_rm) : ra_rm;   // (the select as it was: checked)
`endif
  wire [31:0] rq = rf[ph ? ra1_q : ra0];

  // ---------------------------------------------------------------- rotator (ph 0)
  logic [31:0] immv;
  logic        s_imm, s_pass;
  // The kind's rotator controls are registered with the uop (they are functions of k and ins, which load together at
  // D -> E): s_imm_q, s_pass_q and the immediate's source iv_q (one-hot: 0 rotated imm8, 1 imm12, 2 halfword imm8,
  // 3 block count, 4 B offset, 5 Thumb branch offset, 6 PSR), so k no longer reaches the rotator (rel15f #2785 k -> sho
  // -0.009). The decode as it was stays as the check below.
  logic        s_imm_q, s_pass_q;
  logic [6:0]  iv_q;
  function automatic logic [8:0] kctl(input logic [3:0] kk, input logic [31:0] ii);   // {s_imm, s_pass, iv}
    logic si, sp; logic [6:0] iv;
    si = 1'b0; sp = 1'b0; iv = 7'd0;
    case (kk)
      K_DP, K_MSR: if (ii[25]) begin si = 1'b1; iv[0] = 1'b1; end else if (kk == K_MSR) sp = 1'b1;
      K_SDT: if (!ii[25]) begin si = 1'b1; sp = 1'b1; iv[1] = 1'b1; end
      K_HW: begin sp = 1'b1; if (ii[22]) begin si = 1'b1; iv[2] = 1'b1; end end
      K_BLK: begin si = 1'b1; sp = 1'b1; iv[3] = 1'b1; end
      K_B: begin si = 1'b1; sp = 1'b1; iv[4] = 1'b1; end
      K_TB, K_TBL: begin si = 1'b1; sp = 1'b1; iv[5] = 1'b1; end
      K_MRS: begin si = 1'b1; sp = 1'b1; iv[6] = 1'b1; end
      K_SWP: begin si = 1'b1; sp = 1'b1; end
      K_BX, K_MUL, K_MULL: sp = 1'b1;
      default: ;
    endcase
    return {si, sp, iv};
  endfunction
  always_comb begin
    s_imm = s_imm_q; s_pass = s_pass_q;
    immv = ({32{iv_q[0]}} & {24'h0, ins[7:0]}) | ({32{iv_q[1]}} & {20'h0, ins[11:0]}) |
           ({32{iv_q[2]}} & {24'h0, ins[11:8], ins[3:0]}) | ({32{iv_q[3]}} & {25'h0, bcnt, 2'b00}) |
           ({32{iv_q[4]}} & {{6{ins[23]}}, ins[23:0], 2'b00}) | ({32{iv_q[5]}} & {{9{ins[21]}}, ins[21:0], 1'b0}) |
           ({32{iv_q[6]}} & (ins[22] ? (has_spsr ? psr32(spsr_m) : 32'h0) : psr32({cpsr[12], z_now, cpsr[10:0]})));
  end
`ifndef SYNTHESIS
  // the decode as it was: the registered controls must match it whenever E holds a uop
  always_ff @(posedge clk) if (!rst && e_v && (!LAR || es == ES_0) && {s_imm_q, s_pass_q, iv_q} !== kctl(k, ins))
    $error("arm7_ds KCTL: registered rotator controls %b, not %b (k %0d)", {s_imm_q, s_pass_q, iv_q}, kctl(k, ins), k);
`endif
  wire        i_rot = e_irot;                                    // the rotated immediate ((k == K_DP || k == K_MSR) && ins[25])
  wire [31:0] shv = s_imm ? immv : (es == ES_0 && rm == 4'hF) ? r15 : rq;
  wire [1:0]  sht = s_pass ? 2'b00 : i_rot ? 2'b11 : ins[6:5];
  wire [7:0]  shn = s_pass ? 8'd0 : i_rot ? {3'b000, ins[11:8], 1'b0} : e_sr ? opc[7:0] : {3'b000, ins[11:7]};
  wire        shr = s_pass || i_rot || e_sr;                     // not the immediate-shift encodings' #0 = #32, RRX
  // LAR: a load's last cycle, set while its word comes: the rotation in bytes, the bytes above the lowest that stay, and
  // the sign that fills the others (from the word as it comes: off the way from the register file to sho)
  logic        ldl;                                              // the last cycle of a load of one register, or of a SWP
  logic [1:0]  rla;
  logic [3:1]  kb;
  logic        lsn;
  wire  [3:0]  kb0 = {kb, 1'b1};                                 // (the lowest byte always stays)
  logic [31:0] sho_u;
  logic        shc_u;
  always_comb begin
    // one right-rotator: LSL n = ROR (32-n) keeping the high bits, LSR/ASR n = ROR n keeping the low bits (ASR fills
    // with the sign); the carry is the last bit out (bit 0 of the rotation for LSL, bit 31 otherwise)
    logic [4:0]  rot;
    logic [31:0] rv, rv_before_last, keep;
    logic        big, zero, fill, rrx;
    zero = (shn == 8'd0);
    big  = (shn >= 8'd32) || (!shr && zero && (sht == 2'b01 || sht == 2'b10));   // #0 = #32
    rrx  = sht == 2'b11 && !shr && zero;                                         // RRX: ROR 1, the carry in at the top
    rot  = rrx ? 5'd1 : (sht == 2'b00) ? 5'd0 - shn[4:0] : shn[4:0];
    if (LAR) rot[4:3] = rot[4:3] | rla;                                          // (0 but in a load's last cycle, which shifts by 0)
    rv   = shv;
    if (rot[4]) rv = {rv[15:0], rv[31:16]};
    if (rot[3]) rv = {rv[7:0],  rv[31:8]};
    if (rot[2]) rv = {rv[3:0],  rv[31:4]};
    if (rot[1]) rv = {rv[1:0],  rv[31:2]};
    rv_before_last = rv;
    if (rot[0]) rv = {rv[0], rv[31:1]};
    fill = (sht == 2'b10) && shv[31];
    if (LAR) fill = fill || lsn;
    // every case but RRX is the rotation, its kept bits and the fill: ROR keeps all, a shift of 32 or more none
    for (int i = 0; i < 32; i++)
      keep[i] = ((sht == 2'b11) || (!big && ((sht == 2'b00) ? 5'(i) >= shn[4:0] : 5'(31 - i) >= shn[4:0]))) && (!LAR || kb0[i / 8]);
    // In either direction the mask boundary within an eight-bit group
    // is -rot[2:0]. Between the sampled bits, select the next sample
    // when that boundary has been crossed. Combine this with the last
    // one-bit rotation and keep the top sample for the end of the mask.
    for (int i = 0; i < 32; i++) begin
      int low_bit, high_bit;
      logic keep_before, keep_after;
      low_bit = i - i % 8;
      high_bit = low_bit == 24 ? 31 : low_bit + 8;
      if (i == low_bit || i == 31) begin
        keep_before = keep[i];
        keep_after = keep[i];
      end else begin
        keep_before = {rot[2:1], 1'b0} >= 3'(8 - i % 8) ? keep[high_bit] : keep[low_bit];
        keep_after = {rot[2:1], 1'b1} >= 3'(8 - i % 8) ? keep[high_bit] : keep[low_bit];
      end
      sho_u[i] = rot[0] ? (keep_after ? rv_before_last[(i + 1) % 32] : fill)
                        : (keep_before ? rv_before_last[i] : fill);
      // synthesis translate_off
      if (!rst && sho_en && sho_u[i] !== (keep[i] ? rv[i] : fill))
        $error("arm7_ds: grouped shift mask differs at bit %0d", i);
      // synthesis translate_on
    end
    if (rrx) sho_u[31] = nzcv[1];
    shc_u = nzcv[1];
    // the rotated immediate: bit 31 unless the rotation is 0. TMX: a rotation keeps every bit, so that is the rotator's own bit 31,
    // without the mask behind it (#4403 13as: ins -> shc, -0.092 ns)
`ifdef A7_SHC_MUT
    if (i_rot) shc_u = (ins[11:8] == 4'h0) ? nzcv[1] : TMX ? rv[30] : sho_u[31];   // (mutant: the bit below)
`else
    if (i_rot) shc_u = (ins[11:8] == 4'h0) ? nzcv[1] : TMX ? rv[31] : sho_u[31];
`endif
    else if (sht == 2'b11) begin                                   // ROR, RRX
      if (rrx) shc_u = shv[0];
      else if (!zero) shc_u = rv[31];
    end else if (zero && !big) ;                                   // LSL #0, or by register 0
    else if (big) begin
      shc_u = (shn == 8'd32 || (!shr && zero)) ? ((sht == 2'b00) ? shv[0] : shv[31])
                                               : ((sht == 2'b10) && shv[31]);
    end else shc_u = (sht == 2'b00) ? rv[0] : rv[31];
  end
  // a multiply's and a block's operand, and a store's offset for its base's write, stay for E's later cycles
  wire sho_en = es == ES_0 ? !ph || e_mul || e_mull : !ph && es == ES_LAST && (e_sr || e_swp || (LAR && e_mem));
  always_ff @(posedge clk) if (sho_en) begin sho <= sho_u; shc <= shc_u; end
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (!rst && e_irot !== ((k == K_DP || k == K_MSR) && ins[25])) $error("arm7_ds: e_irot differs from k/ins");
`endif

  // ---------------------------------------------------------------- the adder (ph 1)
  logic [31:0] a, b, alu;
  logic [32:0] s33;
  logic        inva, invb, cin, arith, a_pc, a_zero, alu_c, alu_v;
  logic [2:0]  lop;
  logic [1:0]  fsel;                                             // LOGA: what an adder cell forms: 0 a + b, 1 a & b, 2 a | b, 3 a ^ b
  logic [31:0] adp, adq;                                         // its two inputs
  wire         ld1 = LAR && ldl;                                 // b alone: a load's turned word
  wire  [31:0] sum = s33[31:0];
  always_comb begin
    a_pc   = e_bimm || (es == ES_0 && rn == 4'hF && k != K_TBL);
    a_zero = k == K_MRS || k == K_BX || ((e_mul || e_mull) && !ins[21]);
    if (LOGA) a_zero = a_zero || (k == K_DP && ins[24:23] == 2'b11 && ins[21]) || ld1;      // MOV, MVN: 0 + b
    a = a_zero ? 32'h0 : a_pc ? r15 : rq;
    if (tpcal) a[1] = 1'b0;
    if (MULH) b = (e_mul || e_mull) ? prod_q[31:0] : sho;                 // (prod_q: the word this step uses)
    else      b = (e_mul || es == ES_LO) ? prod_q[31:0] : e_mull ? prod_q[63:32] : sho;
    inva = 1'b0; invb = 1'b0; cin = 1'b0; arith = 1'b0;
    case (k)
      K_DP: case (ins[24:21])
        4'h2, 4'hA: begin invb = 1'b1; cin = 1'b1; arith = 1'b1; end      // SUB CMP
        4'h3:       begin inva = 1'b1; cin = 1'b1; arith = 1'b1; end      // RSB
        4'h4, 4'hB: arith = 1'b1;                                         // ADD CMN
        4'h5:       begin cin = nzcv[1]; arith = 1'b1; end                // ADC
        4'h6:       begin invb = 1'b1; cin = nzcv[1]; arith = 1'b1; end   // SBC
        4'h7:       begin inva = 1'b1; cin = nzcv[1]; arith = 1'b1; end   // RSC
        default: ;
      endcase
      K_SDT, K_HW, K_BLK: begin invb = !ins[23] && !(LOGA && ld1); cin = !ins[23] && !(LOGA && ld1); end
      K_MULL: cin = es == ES_LAST && mc;
      default: ;
    endcase
    // LOGA: two functions of four signals a bit, three of them the same, so both fit the adder cell's own tables
    fsel = 2'd0;
    if (LOGA && k == K_DP) begin
      case (ins[24:21])
        4'h0, 4'h8, 4'hE: fsel = 2'd1;                                   // AND TST BIC
        4'hC: fsel = 2'd2;                                               // ORR
        4'h1, 4'h9: fsel = 2'd3;                                         // EOR TEQ
        default: ;
      endcase
      if (ins[24:22] == 3'b111) invb = 1'b1;                             // BIC MVN
    end
    adp = b ^ {32{invb}};
    adq = a ^ {32{inva}};
    if (LOGA) begin
      adp = fsel == 2'd0 ? adp : fsel == 2'd1 ? a & adp : fsel == 2'd2 ? a | adp : a ^ adp;
      adq = fsel == 2'd0 ? adq : 32'h0;
    end
    s33 = {1'b0, adq} + {1'b0, adp} + {32'h0, cin};
    alu_c = arith ? s33[32] : shc;
    alu_v = ((a[31] ^ inva) == (b[31] ^ invb)) && (sum[31] != (a[31] ^ inva));
    // the result's source as three bits, decoded once from k and the opcode: each result bit is then one 6-input
    // function of a, sho, sum and lop (the six one-hot selects took two LUTs a bit)
    lop = 3'd0;                                                   // 0 (and 7) the adder
    if (k == K_DP) case (ins[24:21])
      4'h0, 4'h8: lop = 3'd1;                                     // AND TST
      4'h1, 4'h9: lop = 3'd2;                                     // EOR TEQ
      4'hC: lop = 3'd3;                                           // ORR
      4'hD: lop = 3'd4;                                           // MOV
`ifdef A7_LOP_MUT
      4'hE: lop = 3'd1;                                           // (mutant: BIC as AND)
`else
      4'hE: lop = 3'd5;                                           // BIC
`endif
      4'hF: lop = 3'd6;                                           // MVN
      default: ;
    endcase
    alu = lop[2] ? (lop[1] ? (lop[0] ? sum : ~sho) : (lop[0] ? a & ~sho : sho))
                 : (lop[1] ? (lop[0] ? a | sho : a ^ sho) : (lop[0] ? a & sho : sum));
    if (LOGA) alu = sum;
  end

  // ---------------------------------------------------------------- multiplier (DSP)
  // one signed 33-bit multiplier: an operand's top bit is its sign only for SMULL/SMLAL. Its operands are in place at
  // the end of E's first cycle, prod_q a clock later, for the next cycle's ph 1
  wire         mul_s = e_mull && ins[22];
  wire signed [32:0] mul_a = {mul_s && sho[31], sho}, mul_b = {mul_s && opc[31], opc};
  generate if (MULH) begin : g_mh
    // The operands stay from E's first cycle to its last, so each word is added up in the step that uses it, in its ph 0:
    //   product = {hh, ll} + mid * 2^16; low word: ll + mid[15:0] * 2^16; high word: hh + mid[34:16] + the low word's carry
    logic signed [16:0] ah, bh;
    logic        [31:0] ll;
    logic signed [33:0] hh, hl, lh;
    logic signed [34:0] mid;
    logic        [31:0] pa, pb;
    logic        [32:0] ps;
    logic               hi, pc;          // the high word's step; the low word's carry
    assign ah  = mul_a[32:16];
    assign bh  = mul_b[32:16];
    assign ll  = mul_a[15:0] * mul_b[15:0];
    assign hh  = ah * bh;
    assign hl  = ah * $signed({1'b0, mul_b[15:0]});
    assign lh  = $signed({1'b0, mul_a[15:0]}) * bh;
    assign mid = {hl[33], hl} + {lh[33], lh};
    assign hi  = e_mull && es == ES_LAST;
    assign pa  = hi ? hh[31:0] : ll;
`ifdef A7_MULS_MUT
    assign pb  = hi ? {13'd0, mid[34:16]} : {mid[15:0], 16'd0};                  // (mutant: the high word without the sign)
`else
    assign pb  = hi ? {{13{mid[34]}}, mid[34:16]} : {mid[15:0], 16'd0};
`endif
    assign ps  = {1'b0, pa} + {1'b0, pb} + 33'(hi && pc);
    always_ff @(posedge clk) begin
      prod_q <= {32'd0, ps[31:0]};
`ifdef A7_MULC_MUT
      pc <= ps[32];                                                              // (mutant: a high word that waits a clock loses it)
`else
      if (!hi) pc <= ps[32];                                                     // (the last step can wait for its fetch)
`endif
    end
  end else begin : g_mf
    always_ff @(posedge clk) prod_q <= 64'(mul_a * mul_b);
  end endgenerate
  always_ff @(posedge clk) if (!ph && es == ES_0) opc <= rq;
  // Rs, in opc from E's first ph 0: UMULL/UMLAL end early only on zeros
  wire         m_ones = !(e_mull && !ins[22]);
  wire [2:0]   mterm = (opc[31:8] == 24'h0 || (m_ones && opc[31:8] == 24'hFFFFFF)) ? 3'd1 :
                       (opc[31:16] == 16'h0 || (m_ones && opc[31:16] == 16'hFFFF)) ? 3'd2 :
                       (opc[31:24] == 8'h0 || (m_ones && opc[31:24] == 8'hFF)) ? 3'd3 : 3'd4;
  // the wait cycles: m - 1, one more to accumulate
  wire [2:0]   mwait = mterm - 3'd1 + {2'b00, ins[21]};

  // ---------------------------------------------------------------- loads and stores
  logic [1:0]  msz;
  logic        msg;
  always_comb begin
    // from the word's bits, not k: only SDT, HW, SWP and BLK reach a data cycle (ldv, d_be, d_wdata), and for those
    // these are case (k)'s values (BLK: W)
    if (ins[27])                           msz = MS_W;                                   // BLK
    else if (ins[26] || ins[6:5] == 2'b00) msz = ins[22] ? MS_B : MS_W;                  // SDT, SWP
`ifdef A7_MSZ_MUT
    else                                   msz = (ins[6:5] == 2'b01) ? MS_B : MS_H;      // (mutant: LDRSB as a halfword)
`else
    else                                   msz = (ins[6:5] == 2'b10) ? MS_B : MS_H;      // halfword transfers
`endif
    msg = !ins[27] && !ins[26] && ins[6];
  end
  // the one aligner: rotate by the address, then byte / halfword; ARMv4 odd
  // halfwords: LDRSH gives the signed byte, LDRH the halfword at a-1 rotated by 8
  logic [31:0] ldv;
  always_comb begin
    logic [31:0] r;
    logic [1:0]  al;
    al = e_blk ? 2'b00 : addr[1:0];
    r = d_rdata;
    if (al[1]) r = {r[15:0], r[31:16]};
    if (al[0]) r = {r[7:0], r[31:8]};
    case (msz)
      MS_B: ldv = msg ? {{24{r[7]}}, r[7:0]} : {24'h0, r[7:0]};
      MS_H: begin
        if (al[0] && msg) ldv = {{24{r[7]}}, r[7:0]};
        else if (al[0])   ldv = {r[31:24], 16'h0, r[7:0]};
        else              ldv = msg ? {{16{r[15]}}, r[15:0]} : {16'h0, r[15:0]};
      end
      default: ldv = r;
    endcase
  end
  wire e_ldst = es == ES_MEM || es == ES_SWPW;                    // a data cycle: asked in ph 0, answered in ph 1
  assign i_req  = ph == 1'b0 && run && !halted && !x && !rst;   // (rst: the port may be out of reset already, its boot ROM not loaded)
  assign i_addr = {pc_f[31:2], 2'b00};
  // run (a DMA holds the ARM7, nds_top run = !dma_busy[1]) stops the core at a cycle's start: a cycle begun in ph 0
  // ends in ph 1 (go_c), and no data access starts while it is low. Without both, a load or store asked in ph 0 when
  // run fell was asked again every clock (ph held at 0) and never committed: the port answered each ask as a new
  // access, so its store FIFO refilled with the same store forever, kept the SRAM from the fabric and the DMA never
  // ended (the BIOS's card DMA of the secure area at a PUSH: the firmware start-up's white screen, NDSPlay061)
`ifdef A7_RUN_MUT
  wire        go_c    = run;                                      // (mutant: the old stop, mid-cycle)
  assign d_req  = ph == 1'b0 && e_v && e_ldst;
`else
  wire        go_c    = run || ph;
  assign d_req  = ph == 1'b0 && run && e_v && e_ldst;
`endif
  assign d_we   = es == ES_SWPW || (es == ES_MEM && !is_load && !e_swp);
  assign d_addr = e_blk ? {addr[31:2], 2'b00} : addr;
  always_comb begin
    d_be = 4'hF;
    d_wdata = rq;
    if (!e_blk) case (msz)
      MS_B: begin d_be = 4'b0001 << addr[1:0]; d_wdata = {4{rq[7:0]}}; end
      MS_H: begin d_be = addr[1] ? 4'b1100 : 4'b0011; d_wdata = {2{rq[15:0]}}; end
      default: ;
    endcase
  end

  // ---------------------------------------------------------------- E's control (the end of ph 1)
  wire        pe      = ph && go_c && !halted;                      // the phase everything commits in
  wire        e_pass  = e_v && es == ES_0 && e_ok;
  wire        e_end   = e_v && (es != ES_0 || e_ok);              // (E's last cycle) it did not fail its condition
  wire        e_long  = e_mem || e_blk || e_mul || e_mull || e_swp || e_sr;
  wire        e_ldpc  = e_mem && is_load && rd == 4'hF;           // LDR into r15: one more cycle before the refill
  wire        e_busy  = e_v && (es == ES_0 ? e_ok && e_long : es == ES_LAST ? e_ldpc : es != ES_REFILL);
  wire        adv     = pe && !x && !e_busy && i_ok;              // E's last cycle ends, the pipeline moves
  wire        step    = pe && !x && e_busy;                       // or one of its earlier cycles does

  wire        dp_pc   = e_end && k == K_DP && rd == 4'hF && alu_wr;      // MOV pc, ... / ADD pc, ...: a branch
  wire        psr_rt  = e_end && k == K_DP && rd == 4'hF && ins[20] && has_spsr;  // MOVS pc, ...; "TSTP": CPSR <= SPSR
  wire        msr     = (e_pass && k == K_MSR) || (e_end && k == K_DP && rd == 4'hF && ins[20] && !alu_wr);   // (also "TSTP") refetch the rest
  wire        brt     = dp_pc || (e_pass && (k == K_B || k == K_TB || k == K_BX || (k == K_TBL && tk0)));
  wire        exc     = e_pass && (k == K_SWI || k == K_UND);
  wire        irq_f   = fiq && !cpsr[6];
  wire        irq_take = irq_f || (irq && !cpsr[7]);
  wire        link    = e_pass && ((k == K_B && ins[24]) || (k == K_TBL && tk0));
  wire        ld_pc_a = es == ES_MEM && d_ok && (e_ldpc || (e_blk && is_load && br == 4'hF));   // the loaded word is the target
  wire        ld_pc_w = !LAR || e_blk || (msz == MS_W && addr[1:0] == 2'd0);     // (LAR: as it came: an aligned word)
  wire        w_t15   = es == ES_0 && (e_sr || ((e_mem || e_blk) && !is_load));    // PC + 12 to index 15

  // ra0's select for the next clock (rs_q / br_q / rd_q above): a step keeps the uop and leaves ES_0 (es enters ES_MEM
  // or not), an advance leaves es at ES_0 with the new uop's e_rs0 when D moves to E, else nothing of E changes
  wire         dte      = adv && !exc && !irq_take && !brt && !msr;               // D -> E at this edge
  wire         e_rs0_d  = dk == K_MUL || dk == K_MULL || (dk == K_DP && !d_ins[25] && d_ins[4]);
  wire         es_mem_n = (es == ES_0 && !e_sr && !e_mul && !e_mull && !(e_blk && ins[24] == ins[23])) ||
                          es == ES_BLK0 || (es == ES_MEM && (!d_ok || (e_blk && rl_n != 16'h0)));   // (under step)
  always_ff @(posedge clk)
    if (rst) begin rs_q <= e_rs0; br_q <= 1'b0; rd_q <= 1'b0; end                  // es <= ES_0, the rest kept
    else if (step) begin
      rs_q <= 1'b0; br_q <= es_mem_n && !is_load && e_blk;
      rd_q <= LAR ? e_mem || (e_swp && es == ES_SWPW && d_ok) : es_mem_n && !is_load && !e_blk && e_mem;
    end else if (adv) begin
      rs_q <= dte ? e_rs0_d : e_rs0; br_q <= 1'b0; rd_q <= 1'b0;
    end
`ifndef SYNTHESIS
  logic chk_on = 1'b0;
  always_ff @(posedge clk) chk_on <= 1'b1;
  always_ff @(posedge clk) if (chk_on && ra0 !== ra0_c)
    $error("arm7_ds RSEL: the registered select gives %0d, not %0d (es %0d)", ra0, ra0_c, es);
`endif

  // the fetch adder: the next fetch; the instruction after E (a link, or where an interrupt or MSR continues); an interrupt's LR
  // TMX: pc_f stays where a plain interrupt found it (x_nb), and the entry adds what is left of -1 / -2 + 2 (#4394 17asR:
  // iflag -> irq -> irq_take -> pa_back -> the fetch adder -> the register file, -0.719 ns). The other uses of the sum
  // (a link's or an entry's LR, MSR, a store's r15) never had the interrupt's step in a value that is written
  logic       x_nb;
  wire        pa_back = link || exc || msr || (!TMX && !e_busy && irq_take);
  // ... and a block's next word (addr + 4; it had its own incrementer): past E's first cycle, with E busy and no
  // entry, nothing takes the fetch adder's sum (pc_f loads it only when E is not busy, the result only in E's first
  // cycle or an entry), so there it adds 2 to addr[31:1] (pa_ad: e_busy && es != ES_0 without the condition, && !x)
`ifdef A7_PAAD_MUT
  wire        pa_ad   = !x && e_v && (es == ES_0 ? e_long : es == ES_LAST ? e_ldpc : es != ES_REFILL);   // (mutant: also E's first cycle)
`else
  wire        pa_ad   = !x && e_v && es != ES_0 && (es == ES_LAST ? e_ldpc : es != ES_REFILL);
`endif
  wire [31:1] pas     = (pa_ad ? addr[31:1] : pc_f) +
`ifdef A7_XNB_MUT
                        ((pa_ad || x) ? 31'd2 :                                    // (mutant: the entry adds 2 to a held address too)
`else
                        ((pa_ad || (x && !(TMX && x_nb))) ? 31'd2 : (TMX && x) ? {30'd0, tbit} :
`endif
                          pa_back ? (tbit ? 31'h7FFF_FFFF : 31'h7FFF_FFFE) : (tbit ? 31'd1 : 31'd2));
  // the result: what the register file gets and what a branch loads
  wire        w_pa    = link || exc || x || w_t15;
  wire [31:0] w_ld    = (es == ES_MEM && (is_load || e_swp)) ? ldv : alu;
  // TMX: one 4:1 mux: 0 the adder, 1 the logic result, 2 a load's word, 3 the fetch adder (#4394 17asR: rs_q -> the
  // register file -> the adder -> alu -> w_ld -> wd_d -> the register file, -1.007 ns: three LUTs behind the adder)
  logic [31:0] lgc;                                               // alu without the adder's sum (lop 1..6)
  always_comb
    case (lop)
      3'd1: lgc = a & sho;
      3'd2: lgc = a ^ sho;
      3'd3: lgc = a | sho;
      3'd5: lgc = a & ~sho;
      3'd6: lgc = ~sho;
      default: lgc = sho;
    endcase
  wire         ld_w   = es == ES_MEM && (is_load || e_swp);
  (* keep = 1 *) wire [1:0] ws;
`ifdef A7_WS_MUT
  assign ws[1] = TMX && (w_pa || (es == ES_MEM && is_load));             // (mutant: SWP's word is the adder's sum)
`else
  assign ws[1] = TMX && !W3 && (w_pa || ld_w);
`endif
  assign ws[0] = TMX && !W3 && (w_pa || lop != 3'd0);                             // (lop is 0 outside K_DP, so in every load)
  // LOGA, LAR: a load's word, or the adder (LOGA 0: or the logic); the same for a branch's target
  wire [31:0] w3      = ld_w ? (LAR ? d_rdata : ldv) : (!LOGA && (lop != 3'd0 || ld1)) ? lgc : sum;
  wire [31:0] wd_x    = W3 ? (w_pa ? {pas, (k == K_TBL) && !x} : w3) :
                        ws[1] ? (ws[0] ? {pas, (k == K_TBL) && !x} : ldv) : (ws[0] ? lgc : sum);
  wire [31:0] wd_d    = TMX ? wd_x : w_pa ? {pas, (k == K_TBL) && !x} : w_ld;
`ifndef SYNTHESIS
  initial if (W3 && !TMX) $error("arm7_ds: LOGA and LAR need TMX");
  always_ff @(posedge clk) if (TMX && !W3 && !rst && e_v && wd_x !== (w_pa ? {pas, (k == K_TBL) && !x} : w_ld))
    $error("arm7_ds: result %h, the three muxes' %h (k %0d es %0d)", wd_x, w_pa ? {pas, (k == K_TBL) && !x} : w_ld, k, es);
`endif
  wire        new_t   = (ld_pc_a ? (e_blk && ins[22] && has_spsr) : psr_rt) ? spsr_m[5] : (k == K_BX) ? sho[0] : tbit;
  wire [31:0] w_t     = W3 ? w3 : w_ld;
  wire [31:0] tgt     = new_t ? {w_t[31:1], 1'b0} : {w_t[31:2], 2'b00};
  wire [4:0]  w_exc   = x ? (x_f ? M_FIQ : M_IRQ) : (k == K_SWI) ? M_SVC : M_UND;

  // the register file's one write, at the end of ph 1
  logic       rf_we;
  logic [3:0] wn;
  always_comb begin
    rf_we = 1'b0;
    if (x) rf_we = pe;
    else if (e_v && pe) case (es)
      ES_0: if (e_ok) case (k)
        K_DP:  rf_we = e_sr || (alu_wr && rd != 4'hF && i_ok);
        K_MRS, K_TBL, K_SWI, K_UND: rf_we = i_ok;
        K_B:   rf_we = ins[24] && i_ok;
        K_SDT, K_HW, K_BLK: rf_we = !is_load || (ins[21] && (!e_blk || !blist[rn])) || (!e_blk && !ins[24]);   // a load's base first; a store's r15
        default: ;
      endcase
      ES_MEM: if (d_ok) begin
        if (e_blk) rf_we = is_load ? br != 4'hF : first && ins[21];   // ARMv4 STM: the base after the first store
        else if (e_swp) rf_we = 1'b1;
        else rf_we = is_load ? LAR || rd != 4'hF : ins[21] || !ins[24];      // a store's base after its data (LAR: r15's word waits in index 15)
      end
      ES_LO: rf_we = 1'b1;
      ES_LAST: if (e_mul || e_mull || e_swp || (LAR && e_mem && is_load && rd != 4'hF)) rf_we = i_ok;
               else if (e_sr) rf_we = alu_wr && rd != 4'hF && i_ok;
      default: ;
    endcase
    wn = rd;
    // (an exception's entry and ES_0 of SWI / UND: rf_wa takes its bank's r14 as a constant, not wn)
    case (es)
      ES_0: case (k)
        K_DP:  if (e_sr) wn = 4'hF;
        K_B, K_TBL: wn = 4'd14;
        K_SDT, K_HW, K_BLK: wn = is_load ? rn : 4'hF;         // (a store's r15 goes to index 15)
        default: ;
      endcase
      ES_MEM: wn = e_blk ? (is_load ? br : rn) : e_swp ? 4'hF : is_load ? rd : rn;
      ES_LAST: if (e_mul || e_mull) wn = rn;
      default: ;
    endcase
  end
  // its number is known in ph 0: only the enable waits for ph 1's condition and answers
  logic [4:0] rf_wa;
  always_ff @(posedge clk) begin
    // an exception's LR (wn 14 then): r14 of FIQ / IRQ / SVC / UND (aa-grind 2026-12-19: constants, not phys_reg of w_exc)
    if (x || (es == ES_0 && (k == K_SWI || k == K_UND)))
`ifdef A7_EXW_MUT
      rf_wa <= x ? (x_f ? 5'd22 : 5'd24) : (k == K_SWI) ? 5'd30 : 5'd30;   // (mutant: SWI's LR in the UND bank)
`else
      rf_wa <= x ? (x_f ? 5'd22 : 5'd24) : (k == K_SWI) ? 5'd26 : 5'd30;
`endif
    else rf_wa <= phys_reg(wn, bmode);
    if (rf_we) rf[rf_wa] <= wd_d;
    rf_wd <= wd_d;
  end

  // the SPSRs: one RAM write, an exception's CPSR or an MSR's fields
  wire x_go   = x && pe;
  wire exc_go = exc && adv;
  wire sp_msr = msr && k == K_MSR && adv && ins[22] && has_spsr;
  always_ff @(posedge clk)
    if (x_go || exc_go || sp_msr)
      spsr[(x_go || exc_go) ? spsr_idx(w_exc) : sidx] <= (x_go || exc_go) ? cpsr :
        {ins[19] ? sho[31:28] : spsr_m[12:9], spsr_m[8], ins[16] ? sho[7:0] : spsr_m[7:0]};

  always_ff @(posedge clk) begin
    dbg_retire <= 1'b0;
    z_en <= 1'b0; z_lo <= 1'b0;
    if (z_en) zq <= 1'b1;
    if (z_lo) zq <= rf_wd == 32'h0;
    if (rst) begin
      ph <= 1'b0; d_v <= 1'b0; e_v <= 1'b0; es <= ES_0; x <= 1'b0; zq <= 1'b1;
    end else if (go_c && !halted) begin
      ph <= ~ph;
      if (LAR && step) begin
        s_imm_q <= 1'b0; if (!e_sr) s_pass_q <= 1'b1;             // past E's first cycle the rotator gets a register's word, unshifted
        if (es == ES_MEM && (e_mem || e_swp)) begin
          ldl <= is_load || e_swp; rla <= addr[1:0]; lsn <= msg && d_rdata[{addr[1], addr[0] || msz == MS_H, 3'b111}];
          // ARMv4's odd halfword: LDRSH gives the signed byte, LDRH the halfword before it turned by a byte (bytes 0 and 3)
          kb <= {msz == MS_W || (msz == MS_H && addr[0] && !msg), msz == MS_W, msz == MS_W || (msz == MS_H && !addr[0])};
        end
      end
      if (LAR && adv) begin ldl <= 1'b0; rla <= 2'd0; lsn <= 1'b0; kb <= 3'b111; end
      if (x && ph) begin
        // the entry: LR = the next instruction + 4
        x <= 1'b0;
        dbg_retire <= 1'b1;
      end else if (step) begin
        // ---- a longer instruction's cycles (F's word waits)
        case (es)
          ES_0: begin
            if (e_blk) first <= 1'b1;
            if (e_sr) es <= ES_LAST;
            else if (e_mul || e_mull) begin
              wcnt <= 2'(mwait - 3'd1);
              es <= mwait != 3'd0 ? ES_WAIT : e_mull ? ES_LO : ES_LAST;
            end else es <= (e_blk && ins[24] == ins[23]) ? ES_BLK0 : ES_MEM;
          end
          ES_BLK0: es <= ES_MEM;
          ES_WAIT: if (wcnt == 2'd0) es <= e_mull ? ES_LO : ES_LAST; else wcnt <= wcnt - 2'd1;
          ES_LO: begin mc <= s33[32]; z_lo <= ins[20]; es <= ES_LAST; end
          ES_MEM: if (d_ok) begin
            if (e_blk) begin
              first <= 1'b0;
              if (rl_n == 16'h0) es <= ES_LAST;
            end else es <= e_swp ? ES_SWPW : ES_LAST;
            if (ld_pc_a) begin
              d_v <= 1'b0;
            end
          end
          ES_SWPW: if (d_ok) es <= ES_LAST;
          ES_LAST: es <= ES_REFILL;                         // a load into r15: its internal cycle
          default: ;
        endcase
      end else if (adv) begin
        // ---- E's last cycle
        dbg_retire <= e_v;
        es <= ES_0;
        if (e_end) begin
          if (k == K_DP && ins[20] && rd != 4'hF) z_en <= 1'b1;
          if ((e_mul || e_mull) && ins[20]) z_en <= 1'b1;
        end
        if (exc) begin
          d_v <= 1'b0; e_v <= 1'b0;
        end else if (irq_take) begin
          // E is done; the entry next cycle, from where the program continues (pc_f: below)
          x_f <= irq_f;
          x_nb <= d_v && !brt && !msr;                            // (a branch: tgt is there; MSR steps back itself; D empty: at the next one already)
          x <= 1'b1; d_v <= 1'b0; e_v <= 1'b0;
        end else if (brt) begin
          d_v <= 1'b0; e_v <= 1'b0;
        end else if (msr) begin
          d_v <= 1'b0; e_v <= 1'b0;
        end else begin
          // D -> E, F -> D
          e_v <= d_v;
          ins <= d_ins; k <= dk; tk0 <= d_tk[0]; tpcal <= d_pcal; {s_imm_q, s_pass_q, iv_q} <= kctl(dk, d_ins);
          e_mem <= dk == K_SDT || dk == K_HW; e_blk <= dk == K_BLK; e_mul <= dk == K_MUL; e_mull <= dk == K_MULL;
          e_swp <= dk == K_SWP; e_sr <= dk == K_DP && !d_ins[25] && d_ins[4];   // shift by register: Rs first
          e_irot <= (dk == K_DP || dk == K_MSR) && d_ins[25];
          e_rs0 <= dk == K_MUL || dk == K_MULL || (dk == K_DP && !d_ins[25] && d_ins[4]);
          b_usr <= dk == K_BLK && d_ins[22] && !(d_ins[20] && d_ins[15]);
          ra_rm <= phys_reg(d_ins[3:0], mode);
`ifdef A7_RAX_MUT
          ra_x <= phys_reg(d_ins[26] ? d_ins[15:12] : d_ins[11:8], mode);   // (mutant: a halfword store's data from Rs)
`else
          ra_x <= phys_reg(((d_ins[26] || (d_ins[7] && (d_ins[6] || d_ins[5]))) ? d_ins[15:12] : d_ins[11:8]) |
                           {4{LAR && !d_ins[26] && d_ins[24] && d_ins[7] && d_ins[6:5] == 2'b00}}, mode);   // (LAR: a SWP's word is in index 15)
`endif
`ifndef SYNTHESIS
          ra_rs <= phys_reg(d_ins[11:8], mode); ra_rd <= phys_reg(d_ins[15:12], mode);
`endif
          d_v <= 1'b1;
          d_ins <= !tbit ? a_ins : f_kind != TK_ARM ? {f_arm[31:28], 6'h0, f_boff[22:1]} : f_arm;
          d_tk <= tbit ? f_kind : TK_ARM;
          d_pcal <= tbit && f_pcal;
        end
      end
    end else ph <= 1'b0;
  end

  // pc_f, as the block above had it (reset; an entry's or SWI/UND's vector; a load into r15 or a branch: tgt; else the
  // fetch adder's pas):
  // one of four sources by two select bits that take neither answer, so each bit is one 4:1 mux; i_ok and d_ok
  // only enable it (adv: not on an interrupt taken with D empty and no branch; a step: only a load into r15)
  wire       pc_vec = x || (!e_busy && exc);
`ifdef A7_PCSEL_MUT
  wire       pc_tgt = brt;                                       // (mutant: a load into r15 takes pa)
`else
  wire       pc_tgt = e_busy || brt;
`endif
  // (LAR: an LDR into r15 sets pc_f in its last cycle to the turned word, and before that to the word as it came only if that is the same)
  wire       pc_en  = rst || (go_c && !halted && ((x && ph) || (step && ((ld_pc_a && ld_pc_w) || (LAR && es == ES_LAST))) || (adv && (exc || !irq_take || brt || (d_v && (!TMX || msr))))));
  wire [3:0] pc_vlo = x ? (x_f ? 4'hE : 4'hC) : (k == K_SWI) ? 4'h4 : 4'h2;
  always_ff @(posedge clk)
    if (pc_en) pc_f <= rst ? reset_pc[31:1] : pc_vec ? {hivecs ? 16'hFFFF : 16'h0, 11'h0, pc_vlo} : pc_tgt ? tgt[31:1] : pas;

  // addr, as the block above had it (E's first cycle: a for a post-indexed transfer, a SWP or an increasing block,
  // else sum; BLK0 and each answered block step: the next word, from the fetch adder), by two select bits: each bit
  // one 3:1 mux
  wire ad_inc = es != ES_0;
`ifdef A7_ADDR_MUT
  wire ad_a   = e_blk ? ins[23] : !ins[24];                      // (mutant: a SWP pre-indexed takes sum)
`else
  wire ad_a   = e_blk ? ins[23] : (e_swp || !ins[24]);
`endif
`ifdef A7_HOLD_MUT
  wire ad_en  = !rst && step && (es == ES_0 ? (e_mem || e_swp || e_blk) : (es == ES_BLK0 || (es == ES_MEM && e_blk)));   // (mutant: a refused block load's address steps)
`else
  wire ad_en  = !rst && step && (es == ES_0 ? (e_mem || e_swp || e_blk) : (es == ES_BLK0 || (es == ES_MEM && d_ok && e_blk)));
`endif
  always_ff @(posedge clk) if (ad_en) addr <= ad_inc ? {pas, addr[0]} : ad_a ? a : sum;   // (ad_en && ad_inc: pa_ad)

  // cpsr, as the block above had it: each field takes one of reset, the SPSR (a restore), an entry's or SWI/UND's
  // values, or its computed source (the ALU's flags, z_d, an MSR's or BX's sho), by shared selects, with an enable
  // per field (z_en: Z a clock after its result, below any other write of that clock)
  wire       cs_go  = !rst && go_c && !halted;
  wire       cs_e   = cs_go && adv && e_end;                                     // E's last cycle (adv: not x)
  wire       cs_x   = cs_go && x && ph;                                          // an interrupt's entry
  wire       cs_xe  = cs_x || (cs_e && exc);                                     // or SWI/UND's
  wire       cs_sp  = cs_go && ((step && ld_pc_a && e_blk && ins[22] && has_spsr) ||
                                (cs_e && k == K_DP && ins[20] && rd == 4'hF && has_spsr));
  wire       cs_dps = cs_e && k == K_DP && ins[20] && rd != 4'hF;               // DP with S: N, C (and V)
  wire       cs_mf  = cs_e && k == K_MSR && !ins[22] && ins[19];                 // MSR CPSR_f
  wire       cs_mul = cs_e && (e_mul || e_mull) && ins[20];                      // a multiply with S: N (after a restore)
  wire       cs_mc  = cs_e && k == K_MSR && !ins[22] && ins[16] && mode != M_USR && valid_mode(sho[4:0]);
  wire       cs_sel = rst || cs_sp;                                              // (rst first)
  always_ff @(posedge clk) begin
    if (rst || cs_sp || cs_mf || cs_dps || cs_mul)
      cpsr[12] <= rst ? 1'b0 : cs_mf ? sho[31] : (cs_sp && !cs_mul) ? spsr_m[12] : alu[31];
    if (rst || cs_sp || cs_mf || z_en)
      cpsr[11] <= cs_sel ? !rst && spsr_m[11] : cs_mf ? sho[30] : z_d;
    if (rst || cs_sp || cs_mf || cs_dps)
      cpsr[10] <= cs_sel ? !rst && spsr_m[10] : cs_mf ? sho[29] : alu_c;
    if (rst || cs_sp || cs_mf || (cs_dps && arith))
      cpsr[9] <= cs_sel ? !rst && spsr_m[9] : cs_mf ? sho[28] : alu_v;
    if (rst || cs_sp)
      cpsr[8] <= !rst && spsr_m[8];
    if (rst || cs_sp || cs_xe || cs_mc)
      cpsr[7] <= cs_sel ? rst || spsr_m[7] : cs_xe || sho[7];
`ifdef A7_CPSR_MUT
    if (rst || cs_sp || cs_x || cs_mc)                                           // (mutant: every entry sets F)
`else
    if (rst || cs_sp || (cs_x && x_f) || cs_mc)
`endif
      cpsr[6] <= cs_sel ? rst || spsr_m[6] : cs_x || sho[6];
    if (rst || cs_sp || cs_xe || (cs_e && k == K_BX))
      cpsr[5] <= cs_sel ? !rst && spsr_m[5] : !cs_xe && sho[0];
    if (rst || cs_sp || cs_xe || cs_mc)
      cpsr[4:0] <= rst ? M_SVC : cs_sp ? spsr_m[4:0] : cs_xe ? w_exc : sho[4:0];
  end

  // the block cursor's registers: from E's first cycle (the list) and each answered step
  always_ff @(posedge clk)
    if (step && (es == ES_0 || (es == ES_MEM && d_ok))) begin
      rl <= rl_d; br <= lowest(rl_d); ra_br <= phys_reg(lowest(rl_d), b_usr ? M_USR : mode);
    end
  // synthesis translate_off
  always_ff @(posedge clk) if (!rst && es == ES_MEM && e_blk && !is_load && ra_br != phys_reg(br, bmode))
    $error("arm7_ds RABR: %0d, not %0d", ra_br, phys_reg(br, bmode));
  always_ff @(posedge clk) if (SP_M10K && !rst && e_v && (k == K_MRS || k == K_MSR || k == K_DP || (k == K_BLK && es != ES_LAST && es != ES_REFILL))
                                && spsr_q != spsr[has_spsr ? sidx : 3'd0])
    $error("arm7_ds SPQ: SPSR read %h, the SPSR's %h (mode %h)", spsr_q, spsr[has_spsr ? sidx : 3'd0], mode);
  // synthesis translate_on

  // halt: a store of 0x80 to HALTCNT, accepted (d_ok) the cycle after
  logic haltst;
  always_ff @(posedge clk) begin
    haltst <= d_req && d_we && d_addr[31:2] == 30'h010000C0 && d_be[1] && d_wdata[15] && d_wdata[13:8] == 6'd0;   // 0x80 halt, 0xC0 sleep: the same wait here (the lid)
    if (rst) halted <= 1'b0;
    else if (haltst && d_ok) halted <= 1'b1;
    else if (wake || fiq) halted <= 1'b0;
  end

  assign dbg_cpsr = psr32(cpsr);
  assign dbg_halted = halted;
`ifndef ALTERA_RESERVED_QIS
  // what tb_arm and the lockstep see: each register write a clock later, and the PC of what retired
  logic [31:0] pc_e, dpc_q;
  always_ff @(posedge clk) begin
    dbg_wen <= rf_we && rf_wa != 5'd15;
    dbg_wa <= rf_wa;
    dbg_wd <= wd_d;
    if (adv) pc_e <= r15 - (tbit ? 32'd2 : 32'd4);
    dpc_q <= (x && ph) ? (TMX && x_nb ? r15 - (tbit ? 32'd2 : 32'd4) : r15) : pc_e;
  end
  assign dbg_pc = dpc_q;
`else
  assign dbg_wen = 1'b0;
  assign dbg_wa = 5'd0;
  assign dbg_wd = 32'h0;
  assign dbg_pc = 32'h0;
`endif
endmodule
