// SPDX-License-Identifier: MIT
// SDRAM controller for the DS core's shell (docs/phase2-integration.md,
// "Memory-system merge" M1), on clk_mem (100.54 MHz). One 16-bit SDR chip
// (AS4C32M16 class: 4 banks, 8192 rows, 1024 columns), CAS latency 3, burst
// 2 reads, single-location writes; every access opens one row and closes it
// with auto-precharge. The pin cells, the inverted chip clock and the read
// capture are psx_sdram_ctrl's (rtl/mem, MIT); the access engine is new:
//   - a read of N words (1-8, one row) issues a READ every 2 clocks, so the
//     beats come back gapless: 32 bytes in 16 clocks of data, one word per 2
//     clocks on r_*, where psx_sdram_ctrl's clk1x interface gave one word
//     per 3 clocks;
//   - a single 32-bit write is two WRITEs (byte enables on DQM);
//   - the write chain (bw_*, a first-word-fall-through FIFO head) writes
//     consecutive words of one row back to back, up to CHAIN words per row
//     opening, whenever no port request waits (the stacked bottom screen's
//     lines and the 3D line ring's writes; the FIFO absorbs the wait).
// Byte address map (psx_sdram_ctrl's): [9:1] column A8..A0, [25] A9, [22:10]
// row, [24:23] bank. Requests use word addresses (byte address / 4).
`default_nettype none
module nds_sdram_mc #(
    parameter integer POWERUP_CYCLES = 20480,   // >= 200 us at 100.54 MHz
    parameter integer REFRESH_CYCLES = 780,     // 8192 per 64 ms
    parameter integer CHAIN = 32,               // write-chain words per row opening
    parameter integer RD_LAT = 4,               // CL+1: a READ at edge e has beat 0 in dq_in after edge e+RD_LAT
    // 1: reads leave their row open (one per bank): a read of an open row starts its READs at once, back to
    // back with the last request's (no ACTIVE, tRCD, auto-precharge or tRP); a read of another row first
    // precharges that bank; writes, chains and refreshes precharge what they need first and keep closing
    // their rows (docs/phase2-integration.md "Open rows")
    parameter integer OPEN = 0,
    // 1: one register stage between the engine and the pins' I/O registers: the chip sees the same commands a
    // clk_mem later, and the read capture moves with them (RD_LAT + 1); the engine's own timeline is unchanged.
    // Gives the command/address decode (ref_owed, conf_q, the bus grant) a whole clock (#1029/#1032/#1033)
    parameter integer OUT_REG = 0,
    // OB_M10K (with OPEN): the open rows (ob_rowm, 4 x 13) in an M10K with a registered read, addressed
    // by c_rb_nx (the bank c_rb holds next clock) instead of an MLAB read at c_rb: the same row each clock it is
    // used (below), one memory LAB less
    parameter integer OB_M10K = 0,
    // HOT: while bw_hot is set (core_top VW_HOT: the stacked bottom screen's writer is behind, and nds_sdram_bus has
    // checked that the video port isn't waiting), a write chain goes before the waiting port and a hurried port no
    // longer ends it: the chain FIFO holds the bottom screen's lines, which the 2-line stage in nds_video loses if
    // they don't leave in time (Chrono Trigger's menus). 0: bw_hot unused, the controller as before
    parameter integer HOT = 0,
    // BMAP: consecutive 1 KiB rows in the four banks in turn: {bank, row} = word address {[9:8], [22:21], [20:10]} instead
    // of {[22:21], [20:8]}, which keeps all of VRAM, the 3D ring and the GX spill in bank 0. c_rb arrives so permuted
    // (nds_sdram_bus BMAP). One-to-one, the same for every client: only the chip's cells move
    parameter integer BMAP = 0,
    // AHEAD (with OPEN): while a read's READs go out (every second clock), the next request's PRECHARGE and ACTIVE go to
    // its own bank in the clocks between, so its READs follow this one's without a gap
    parameter integer AHEAD = 0,
    // RT_LFSR: the refresh period counted by a 10-bit shift register, no adder: the same clocks
    parameter integer RT_LFSR = 0
) (
    input  wire         clk,                    // clk_mem
    input  wire         init,                   // hold in power-up/initialisation
    output reg          ready = 0,
    // request: held until c_ready (one clock)
    input  wire         c_valid,
    input  wire         c_chip,                 // MiSTer rank select, held with the grant
    input  wire         c_hurry,            // port 0 (video reads) waits: a write chain ends early
    input  wire         c_we,
    input  wire [23:0]  c_addr,                 // word address
    input  wire [14:0]  c_rb,                   // c_addr[22:8] (bank, row), registered at the grant
    input  wire [1:0]   c_rb_nx,                // OB_M10K: c_rb[14:13] next clock (nds_sdram_bus: g_rb's D)
    input  wire [3:0]   c_n,                    // read: words, 1-8, within one 1 KiB row
    input  wire         c_wrap,                 // read: the words wrap within c_addr's 8-word group (a block read from its needed word)
    input  wire [31:0]  c_wdata,
    input  wire [3:0]   c_be,
    output reg          c_ready = 0,
    // read words, in order
    output reg          r_valid = 0,
    output reg  [31:0]  r_data = 0,
    output reg          r_last = 0,
    // write chain: the head of a first-word-fall-through FIFO, popped by bw_read
    input  wire         bw_hot,                 // HOT: the chain goes first (see HOT)
    input  wire         bw_valid,
    input  wire [23:0]  bw_addr,
    input  wire [31:0]  bw_data,
    input  wire [1:0]   bw_he,                  // the halves to write {high, low}: DQM masks the other
    output wire         bw_read,                // pops the head (the cycle its low half is written)
    output wire         ref_late,               // (diagnostics) a refresh waits behind another one
    // pins
    inout  wire [15:0]  SDRAM_DQ,
    output wire [12:0]  SDRAM_A,
    output wire [1:0]   SDRAM_BA,
    output wire         SDRAM_DQML,
    output wire         SDRAM_DQMH,
    output wire         SDRAM_nCS,
    output wire         SDRAM_nWE,
    output wire         SDRAM_nRAS,
    output wire         SDRAM_nCAS,
    output wire         SDRAM_CKE,
    output wire         SDRAM_CLK
);
    // ---------------------------------------------------------------- pins
    localparam [2:0] C_NOP = 3'b111, C_ACT = 3'b011, C_READ = 3'b101, C_WRITE = 3'b100,
                     C_PRE = 3'b010, C_REF = 3'b001, C_MRS = 3'b000;
    (* useioff = 1 *) reg [2:0]  cmd = C_NOP;
    (* useioff = 1 *) reg [12:0] a = 0;
    (* useioff = 1 *) reg [1:0]  ba = 0;
    (* useioff = 1 *) reg [1:0]  dqm = 2'b00;
    (* useioff = 1 *) reg [15:0] dq_out = 0;
    (* useioff = 1 *) reg        dq_oe = 0;
    (* useioff = 1 *) reg [15:0] dq_in = 0;
    // OUT_REG: the pins' registers, a clk_mem behind the engine's
    // the command as three plain pin bits: as one 3-bit p_cmd <= cmd, Quartus extracted it as a state machine
    // (one-hot flops in the core, the pins decoded from them, outside the I/O registers: #1643 STA, -2.97 ns
    // setup on dram_we_n at slow 85C; docs/sdram-io.md)
    (* useioff = 1 *) reg        p_nras = 1'b1, p_ncas = 1'b1, p_nwe = 1'b1;
    (* useioff = 1 *) reg [12:0] p_a = 0;
    (* useioff = 1 *) reg [1:0]  p_ba = 0;
    (* useioff = 1 *) reg [1:0]  p_dqm = 2'b00;
    // MiSTer's two 64 MiB ranks use opposite chip select polarity.
    // Only the selected rank may have open banks.
    reg chip = 1'b0;
    (* useioff = 1 *) reg p_chip = 1'b0;
    (* useioff = 1 *) reg [15:0] p_dq_out = 0;
    (* useioff = 1 *) reg        p_dq_oe = 0;
    always @(posedge clk) begin
        {p_nras, p_ncas, p_nwe} <= cmd; p_chip <= chip;
        p_a <= a; p_ba <= ba; p_dq_out <= dq_out; p_dq_oe <= dq_oe;
        // GuardianDS routes DQM to A12/A11 as well. ACTIVATE needs the
        // full row there, so high-row activates wait for prior read data.
        p_dqm <= cmd == C_ACT ? a[12:11] : dqm;
    end
    assign SDRAM_nCS = OUT_REG != 0 ? p_chip : chip;
    assign {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} = OUT_REG != 0 ? {p_nras, p_ncas, p_nwe} : cmd;
    assign SDRAM_A = OUT_REG != 0 ? p_a : a;
    assign SDRAM_BA = OUT_REG != 0 ? p_ba : ba;
    assign {SDRAM_DQMH, SDRAM_DQML} = OUT_REG != 0 ? p_dqm : dqm;
    assign SDRAM_DQ = (OUT_REG != 0 ? p_dq_oe : dq_oe) ? (OUT_REG != 0 ? p_dq_out : dq_out) : 16'bz;
    assign SDRAM_CKE = 1'b1;
    // chip clock = inverted clk from a DDR output cell
    altddio_out #(
        .extend_oe_disable("OFF"), .intended_device_family("Cyclone V"), .invert_output("OFF"),
        .lpm_hint("UNUSED"), .lpm_type("altddio_out"), .oe_reg("UNREGISTERED"),
        .power_up_high("OFF"), .width(1)
    ) clock_out (
        .datain_h(1'b0), .datain_l(1'b1), .outclock(clk), .dataout(SDRAM_CLK),
        .aclr(1'b0), .aset(1'b0), .oe(1'b1), .outclocken(1'b1), .sclr(1'b0), .sset(1'b0));
    always @(posedge clk) dq_in <= SDRAM_DQ;

    // address fields of a word address
    function automatic [9:0] col_of(input [23:0] w); col_of = {w[23], w[7:0], 1'b0}; endfunction  // {A9, A8..A0}
    function automatic [12:0] row_of(input [23:0] w); row_of = BMAP != 0 ? {w[22:21], w[20:10]} : w[20:8]; endfunction
    function automatic [1:0] bank_of(input [23:0] w); bank_of = BMAP != 0 ? w[9:8] : w[22:21]; endfunction
    function automatic [12:0] col_a(input [9:0] c, input ap);   // column address with A10 = auto-precharge
        col_a = {2'b00, ap, c[9], c[8:0]};
    endfunction

    // ------------------------------------------------------- read capture
    // A READ issued at edge e has beat 0 in dq_in after e+RD_LAT-1 and beat 1
    // one edge later: rd_tag[RD_LAT] marks the edge that takes beat 0,
    // rd_tag[RD_LAT+1] the one that completes the word.
    localparam integer RDL = RD_LAT + (OUT_REG != 0 ? 1 : 0);   // (OUT_REG: the READ reaches the pins a clock later)
    reg [RDL+1:0] rd_tag = 0;
    reg [RDL+1:0] rd_end = 0;               // the tag of a request's last READ
    // (beat 0 goes straight into r_data's low half: no low_half copy. Its READs are 2 clocks apart, so the low half
    // holds from rd_tag[RDL] through r_valid, the clock the word is read; it moves early only between words)

    // ------------------------------------------------------------- engine
    localparam [2:0] S_INIT = 0, S_IDLE = 1, S_RD = 2, S_WR = 3, S_CH = 4, S_REF2 = 5;
    reg [2:0]  st = S_INIT;
    localparam [4:0] POWER_TICKS = 5'(POWERUP_CYCLES / (REFRESH_CYCLES + 1) + 1);   // the wait, in ref_timer's periods
    reg [4:0]  init_step = 0;
    reg        power_done = 0;
    // the refresh period count, REFRESH_CYCLES down to 0: $clog2(REFRESH_CYCLES + 1) bits (10 for 780); ref_timer is
    // its view at the old 11 bits
    localparam integer RTW = $clog2(REFRESH_CYCLES + 1);
    reg [RTW-1:0] rt = 0;
    wire [10:0] ref_timer = 11'(rt);
    // RT_LFSR (a 10-bit period): x^10 + x^7 + 1 with the feedback inverted runs through all 1023 states but 3FFh. The count
    // ends at 0 as before; it starts at the state REFRESH_CYCLES steps before 0, that is 1023 - REFRESH_CYCLES after it
    localparam bit RTL = RT_LFSR != 0 && RTW == 10;
    function automatic [9:0] rl_step(input [9:0] x); rl_step = {x[8:0], ~(x[9] ^ x[6])}; endfunction
    function automatic [9:0] rl_at(input integer n);
        rl_at = 10'd0;
        for (int j = 0; j < n; j++) rl_at = rl_step(rl_at);
    endfunction
`ifdef SDMC_RTL_MUT
    localparam [RTW-1:0] RT0 = RTL ? RTW'(rl_at(1022 - REFRESH_CYCLES)) : REFRESH_CYCLES[RTW-1:0];     // (mutant: a clock more)
`else
    localparam [RTW-1:0] RT0 = RTL ? RTW'(rl_at(1023 - REFRESH_CYCLES)) : REFRESH_CYCLES[RTW-1:0];
`endif
`ifndef ALTERA_RESERVED_QIS
    integer    c_rt = 0;
`endif
    reg [1:0]  ref_owed = 0;
    assign ref_late = ref_owed > 2'd1;
    reg [23:0] q_addr = 0;                  // the access's next word
    reg [3:0]  q_left = 0;                  // read words still to issue
    // a single write's data: the low half (q_wl) only from the request, used by its first WRITE; the high half
    // (q_wh) also takes a chain word's, written by the WRITE after its low half's
    reg [15:0] q_wl = 0, q_wh = 0;
    reg [3:0]  q_be = 0;
    reg        q_wrap = 0;
    reg [2:0]  step = 0;
    // step == 1, step == 2, step != 0 as registers, set with step (#845:
    // step -> a[9] -1.102 ns: a's enable and select decode step)
    reg        st1 = 0, st2 = 0, stn = 0;
    reg [3:0]  gap = 0;                     // clocks before the next ACTIVE/REFRESH
    reg [5:0]  chain_n = 0;
    reg        ch_hi = 0;                   // chain: the word's high half goes next
    reg        q_he = 1'b1;                 // chain: the word's high half is written
    // chain: the word after the one consumed, and whether it is in the same
    // bank and row, worked out when that word was consumed (so the chain's
    // end decision at the high half compares registers with the FIFO head:
    // A10 is an I/O register, #341/#343 -0.020/-0.044 ns through the adder)
    reg [7:0]  q_inc = 0;                   // chain: the next word's column bits (the row is q_addr's while q_row)
    reg        q_row = 0;
    // OPEN: each bank's open row, and the clocks since the last READ (a PRECHARGE waits out its burst).
    // The row has one write and one read (the request's bank): an MLAB (ob_rowm), or an M10K (OB_M10K).
    reg [3:0]  ob_v = 0;
    (* ramstyle = "MLAB, no_rw_check" *) reg [12:0] ob_rowm [0:3];
    // OB_M10K: ob_rowm (as ob_rowk) in an M10K, read through its address register at c_rb_nx, so ob_q is
    // ob_rowk[c_rb] each clock except the one after its write (an M10K read on a write's edge gives the old row).
    // That clock is the first of S_RD (the write is the read's ACTIVE in IDLE), whose c_hit IDLE never uses: S_RD
    // lasts two clocks or more, and IDLE takes hit_q from the clock before it.
    (* ramstyle = "M10K, no_rw_check" *) reg [12:0] ob_rowk [0:3];
    reg [12:0] ob_q = 13'd0;
`ifdef OB_M10K_MUT
    always @(posedge clk) ob_q <= ob_rowk[c_rb[14:13]];       // mutant: read a clock late (at c_rb, not c_rb_nx)
`else
    always @(posedge clk) ob_q <= ob_rowk[c_rb_nx];
`endif
    reg [2:0]  rd_age = 0;                  // 5 after a READ: a PRECHARGE at <= 3 (out of its burst), a write at 0 (data off the bus)
    reg [2:0]  act_age = 0;                 // clocks since the last ACTIVE (saturating): a PRECHARGE at >= 5 (tRAS)
    wire       pre_ok = rd_age <= 3'd3 && act_age >= 3'd5;
    wire [1:0] cb = c_rb[14:13];
    wire [12:0] ob_rc = OB_M10K != 0 ? ob_q : ob_rowm[cb];       // the request's bank's open row
    wire       c_hit  = OPEN != 0 && ob_v[cb] && ob_rc == c_rb[12:0] && !c_we;
    wire       c_conf = OPEN != 0 && ob_v[cb] && !c_hit;                // the bank holds another row (or a write)
    // the decision registered (#969: g -> c_rb -> the row compare -> a[10], -2.046 ns): hit_q/conf_q are last
    // clock's, used only if the request was there then and IDLE issued nothing that moved ob_* (dv_q)
    reg        hit_q = 0, conf_q = 0, dv_q = 0;
    wire       d_hit  = dv_q && hit_q;
    wire       d_conf = dv_q && conf_q;
    wire [1:0] wb = bank_of(bw_addr);
    reg  [1:0] rb = 0;                      // AHEAD: the bank of the READs going out (ba may hold the next request's)
    // HOT: a hot chain takes the IDLE decision before a waiting request (cgo masks the request's branches)
`ifdef SDMC_HOT_MUT
    wire       hot = bw_hot && bw_valid;                                   // (mutant: HOT 0 doesn't turn it off)
`else
    wire       hot = HOT != 0 && bw_hot && bw_valid;
`endif
    wire       cgo = c_valid && !hot;
    wire       wgo = bw_valid && (!c_valid || hot);
    wire       target_chip = cgo && c_chip;  // chained writes always use rank zero
    wire       high_row = |c_rb[12:11];

    // the chain's head is consumed with its low half; the next head is there
    // (or not) during the high half, which decides whether the chain goes on
    assign bw_read = !init && st == S_CH && stn && !ch_hi;
    always @(posedge clk) begin
        cmd <= C_NOP; dq_oe <= 1'b0; dqm <= 2'b00;
        c_ready <= 1'b0; r_valid <= 1'b0; r_last <= 1'b0;
        rd_tag <= {rd_tag[RDL:0], 1'b0};
        rd_end <= {rd_end[RDL:0], 1'b0};
`ifdef SDMC_LH_MUT
        if (rd_tag[RDL+1]) r_data[15:0] <= dq_in;      // deliberate bug: the low half takes beat 1
`else
        if (rd_tag[RDL]) r_data[15:0] <= dq_in;
`endif
        if (rd_tag[RDL+1]) begin r_valid <= 1'b1; r_data[31:16] <= dq_in; r_last <= rd_end[RDL+1]; end
`ifdef SDMC_RT_MUT
        if (ref_timer != 0) rt <= rt - 2'd2;                       // deliberate bug: the period counts by twos
`else
        if (ref_timer != 0) rt <= RTL ? RTW'(rl_step(10'(rt))) : rt - 1'b1;
`endif
        else if (ready || !power_done) begin rt <= RT0; if (ready && ref_owed != 2'd3) ref_owed <= ref_owed + 1'b1; end
`ifndef ALTERA_RESERVED_QIS
        // simulation: the period as the binary count makes it (RT_LFSR on or off)
        if (c_rt != 0) c_rt <= c_rt - 1'b1;
        else if (ready || !power_done) c_rt <= REFRESH_CYCLES;
        if (!init && st == S_INIT && power_done && init_step == 27 && chip) c_rt <= REFRESH_CYCLES;
        if ((c_rt == 0) !== (rt == 0)) $error("nds_sdram_mc: refresh count %h, the binary one %0d", rt, c_rt);
`endif
        if (gap != 0) gap <= gap - 1'b1;
        if (rd_age != 0) rd_age <= rd_age - 1'b1;
        hit_q <= c_hit; conf_q <= c_conf; dv_q <= c_valid;
        if (act_age != 3'd7) act_age <= act_age + 1'b1;
        if (cmd == C_ACT) act_age <= 3'd1;

        if (init) begin
            chip <= 1'b0;
            st <= S_INIT; ready <= 1'b0; power_done <= 1'b0; init_step <= 0; st1 <= 1'b0; st2 <= 1'b0; stn <= 1'b0;
            rd_tag <= 0; rd_end <= 0; ref_owed <= 0; gap <= 0; ob_v <= 0; rd_age <= 0;
        end else case (st)
            S_INIT: if (!power_done) begin
                if (ref_timer == 0) begin
                    init_step <= init_step + 1'b1;
                    if (init_step == POWER_TICKS) begin init_step <= 0; power_done <= 1'b1; end
                end
            end else begin
                init_step <= init_step + 1'b1;
                case (init_step)
                    0:  begin cmd <= C_PRE; a <= 13'h0400; end                  // all banks
                    3:  cmd <= C_REF;
                    13: cmd <= C_REF;
                    23: begin cmd <= C_MRS; a <= 13'h0231; ba <= 2'b00; end      // BL2, CL3, single writes
                    27: if (!chip) begin chip <= 1'b1; init_step <= 0; end
                        else begin chip <= 1'b0; ready <= 1'b1; st <= S_IDLE; rt <= RT0; ref_owed <= 0; end
                    default: ;
                endcase
            end
            // Consecutive refresh commands target different ranks. The
            // full tRFC guard follows the second command.
            S_REF2: begin chip <= 1'b0; cmd <= C_REF; gap <= 4'd9; st <= S_IDLE; end
            S_IDLE: if (gap == 0) begin
                if (OPEN != 0 && ref_owed != 0 && ob_v != 0) begin
                    // OPEN: a refresh needs every bank closed
                    if (pre_ok) begin cmd <= C_PRE; a <= 13'h0400; ob_v <= 4'd0; gap <= 4'd2; dv_q <= 1'b0; end   // all banks, tRP
                end else if (ref_owed != 0) begin
                    chip <= 1'b1; cmd <= C_REF; ref_owed <= ref_owed - 1'b1; st <= S_REF2;
                end else if ((wgo || cgo) && target_chip != chip) begin
                    // Drain rank-local reads and close all banks before
                    // reusing the open-row table on the other rank.
                    dv_q <= 1'b0;
                    if (ob_v != 0) begin
                        if (pre_ok) begin cmd <= C_PRE; a <= 13'h0400; ob_v <= 4'd0; gap <= 4'd2; end
                    end else if (rd_age == 0) chip <= target_chip;
                end else if (OPEN != 0 && wgo && ob_v[wb]) begin
                    // OPEN: the chain's bank holds an open row: close it first
                    if (pre_ok) begin cmd <= C_PRE; ba <= wb; a <= 13'h0000; ob_v[wb] <= 1'b0; gap <= 4'd2; dv_q <= 1'b0; end
                end else if (OPEN != 0 && cgo && !dv_q) begin
                    // OPEN: the request's hit/conflict decision is registered this clock
                end else if (OPEN != 0 && cgo && d_conf) begin
                    if (pre_ok) begin cmd <= C_PRE; ba <= cb; a <= 13'h0000; ob_v[cb] <= 1'b0; gap <= 4'd2; dv_q <= 1'b0; end
                end else if (OPEN != 0 && cgo && d_hit) begin
                    // OPEN: the row is open: the READs start next clock, gapless after the last request's
                    ba <= cb; rb <= cb;
                    // The normal commands need only the column. The chain's
                    // same-row test owns q_addr[22:8] and loads it on entry.
                    {q_addr[23], q_addr[7:0]} <= {c_addr[23], c_addr[7:0]};
                    q_left <= c_n; q_wrap <= c_wrap; step <= 3'd1; st1 <= 1'b1; st2 <= 1'b0; stn <= 1'b1;
                    c_ready <= 1'b1; st <= S_RD; dv_q <= 1'b0;
                end else if (OPEN != 0 && (wgo || cgo && (c_we || high_row)) && rd_age != 0) begin
                    // Also keep A12/A11 low while masking could affect a read.
                end else if (wgo) begin
                    // write chain: ACTIVE now, WRITEs from two clocks on. A
                    // waiting port goes first: the ring's blocks keep the
                    // FIFO refilled, so the chain would otherwise hold the
                    // SDRAM chain after chain and starve port 0's video
                    // reads (chain3 mkds-race: 42 underruns, 0 with this)
                    cmd <= C_ACT; ba <= bank_of(bw_addr); a <= row_of(bw_addr);
                    q_addr <= bw_addr; chain_n <= 0; ch_hi <= 1'b0; step <= 0; st1 <= 1'b0; st2 <= 1'b0; stn <= 1'b0; st <= S_CH;
                end else if (cgo) begin
                    // bank and row from the bus's copy taken at the grant
                    // (c_addr is a port mux on g: #845 g -> a[9] -0.985 ns)
                    cmd <= C_ACT; ba <= c_rb[14:13]; a <= c_rb[12:0]; rb <= c_rb[14:13];
                    if (OPEN != 0 && !c_we) begin ob_v[cb] <= 1'b1; if (OB_M10K != 0) ob_rowk[cb] <= c_rb[12:0]; else ob_rowm[cb] <= c_rb[12:0]; end
                    dv_q <= 1'b0;
                    {q_addr[23], q_addr[7:0]} <= {c_addr[23], c_addr[7:0]};
                    q_left <= c_n; q_wrap <= c_wrap; {q_wh, q_wl} <= c_wdata; q_be <= c_be; step <= 0; st1 <= 1'b0; st2 <= 1'b0; stn <= 1'b0;
                    c_ready <= 1'b1;
                    st <= c_we ? S_WR : S_RD;
                end
            end
            S_RD: begin
                // tRCD, then a READ every 2 clocks; the last auto-precharges
                step <= step + 1'b1; st1 <= step == 3'd0; st2 <= step == 3'd1; stn <= step != 3'd7;
                if (step[0]) begin
                    cmd <= C_READ; a <= col_a(col_of(q_addr), OPEN == 0 && q_left == 4'd1);
                    if (AHEAD != 0) ba <= rb;
                    rd_tag[0] <= 1'b1; rd_end[0] <= q_left == 4'd1;
                    if (q_wrap) q_addr[2:0] <= q_addr[2:0] + 1'b1; else q_addr[7:0] <= q_addr[7:0] + 1'b1;   // (column bits: a read stays in its row)
                    q_left <= q_left - 1'b1;
                    if (OPEN != 0) rd_age <= 3'd5;
                    // (OPEN: the row stays open, so the next READ may come a clock after IDLE: gapless)
                    if (q_left == 4'd1) begin st <= S_IDLE; if (AHEAD == 0 || OPEN == 0) gap <= OPEN != 0 ? 4'd0 : 4'd5; end    // burst end + tRP
                end else if (AHEAD != 0 && OPEN != 0 && c_valid && c_chip == chip && dv_q && cb != rb && gap == 0 && ref_owed == 0) begin
                    // AHEAD: gap counts this PRECHARGE's tRP on into IDLE; a hit there comes two clocks after the ACTIVE at
                    // the least (the registered decision), so its READ keeps tRCD. A write's ACTIVE stays in IDLE
                    if (conf_q) begin
                        if (act_age >= 3'd5) begin cmd <= C_PRE; ba <= cb; a <= 13'h0000; ob_v[cb] <= 1'b0; gap <= 4'd2; dv_q <= 1'b0; end
                    end else if (!hit_q && !c_we && !high_row && act_age >= 3'd2) begin
                        cmd <= C_ACT; ba <= cb; a <= c_rb[12:0]; ob_v[cb] <= 1'b1; dv_q <= 1'b0;
                        if (OB_M10K != 0) ob_rowk[cb] <= c_rb[12:0]; else ob_rowm[cb] <= c_rb[12:0];
                    end
                end
            end
            S_WR: begin
                step <= step + 1'b1; st1 <= step == 3'd0; st2 <= step == 3'd1; stn <= step != 3'd7;
                if (st1) begin
                    cmd <= C_WRITE; a <= col_a(col_of(q_addr), 1'b0);
                    dq_oe <= 1'b1; dq_out <= q_wl; dqm <= ~q_be[1:0];
                end else if (st2) begin
                    cmd <= C_WRITE; a <= col_a(col_of(q_addr) | 10'd1, 1'b1);
                    dq_oe <= 1'b1; dq_out <= q_wh; dqm <= ~q_be[3:2];
                    st <= S_IDLE; gap <= 4'd4;                                    // tWR + tRP
                end
            end
            default: begin   // S_CH: halves of the chain's words, back to back
                step <= step + 1'b1; st1 <= step == 3'd0; st2 <= step == 3'd1; stn <= step != 3'd7;
                if (stn) begin
                    logic last;
                    // the chain ends after a high half when the next word is
                    // not there, is in another row, the chain is full, or the
                    // video port waits (its line deadline; other ports wait
                    // the chain out, so the ring's writes keep moving)
                    last = ch_hi && (!bw_valid || !q_row || bw_addr != {q_addr[23:8], q_inc}
                                     || chain_n == CHAIN[5:0] - 1'b1 || ref_owed != 0 || (c_hurry && !hot));
                    cmd <= C_WRITE; dq_oe <= 1'b1; dqm <= {2{ch_hi ? !q_he : !bw_he[0]}};
                    a <= col_a(col_of(ch_hi ? q_addr : bw_addr) | {9'd0, ch_hi}, last);
                    dq_out <= ch_hi ? q_wh : bw_data[15:0];
                    if (!ch_hi) begin
                        // (the low half goes out now from bw_data: only the high half is kept)
`ifdef SDMC_WL_MUT
                        q_addr <= bw_addr; q_wl <= bw_data[31:16]; q_he <= bw_he[1];   // deliberate bug: kept in the wrong half
`else
                        q_addr <= bw_addr; q_wh <= bw_data[31:16]; q_he <= bw_he[1];
`endif
                        // bw_addr + 1 stays in bw_addr's bank and row unless
                        // the carry leaves bits 7:0
                        q_inc <= bw_addr[7:0] + 1'b1; q_row <= bw_addr[7:0] != 8'hFF;
                    end else chain_n <= chain_n + 1'b1;
                    ch_hi <= !ch_hi;
                    if (last) begin
                        st <= S_IDLE; gap <= 4'd4;
                    end
                end
            end
        endcase
    end
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk)
        if (!init && (st1 != (step == 3'd1) || st2 != (step == 3'd2) || stn != (step != 3'd0)))
            $display("nds_sdram_mc: ERROR: the step flags (%b%b%b) are not step %0d's", st1, st2, stn, step);
`endif
endmodule
`default_nettype wire
