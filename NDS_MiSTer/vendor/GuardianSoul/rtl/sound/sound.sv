// Nintendo DS sound: 16 channels and two capture units, processed one after
// another with all per-channel state in block RAM (docs/sound.md).
//
// Behaviour follows melonDS's SPU (references/melonDS/src/SPU.cpp), which is
// the golden model: once per output step (tick, 32,768 Hz) every channel
// timer advances by 512, each overflow produces one sample, and the step's
// output is the current samples mixed. Register write semantics follow
// melonDS's SPU::Write8/16/32, quirks included.
//
// Per step: for each entry (channels 0-15, then captures 0-1) load its eight
// state words into one working set (w0-w3 register words, w4-w7 run-time
// words: one row of each of two RAMs), run its timer and sample loop, store
// w4-w7 back in one write, and mix. The entry boundaries are where ARM7 register accesses are
// served. The design clock is the 33.51 MHz system clock with tick every
// 1,024 clocks; a typical step uses ~400 of them.
//
// Sample data: each channel has an 8-word FIFO (melonDS's own FIFO size) in
// one RAM. Refills go through a request queue to the memory port, so memory
// latency overlaps everything else; each FIFO word carries a 2-bit lap tag
// (in its own small RAM), and the engine waits only if the word it needs has
// not arrived. Starting a channel moves it to a new lap and retags its eight
// words as the old lap, so stale words can never look current.
//
// A capture unit runs on the channel datapath: its position, end test, word
// offset and address use the channel's position adder, end comparator and
// refill address logic, with the unit as a looping PCM8/PCM16 "channel".
//
// Area: each working-set field is written in one place, from a small encoded
// choice of sources, so Quartus builds one narrow mux per field instead of
// one input per assignment.

module sound #(
    // 1: rst also clears the register words (SAD, TMR, PNT, LEN and
    // SOUNDxCNT's low bits), as melonDS's Reset does. 0: they start at 0 from
    // configuration (the RAM's initial contents) and keep their values over
    // a later rst; busy and start still reset, so no channel plays until
    // SOUNDxCNT is written. About 30 ALUTs.
    parameter bit CLEAR_REGS = 1'b0,
    // 0: TEMPORARY for the test build's room (docs/ds-rules.md): no capture units and no output
    // select. SNDCAPxCNT reads back with the start bit clear and nothing is written to memory.
    parameter bit CAPTURE = 1'b1,
    // 1: the capture as the DS's (docs/ds-rules.md R196, R297, R258, R260): SNDCAPxCNT bit 1 takes channel 0 (unit 0)
    // or 2 (unit 1) after its volume and divider and before pan, and the sample halves toward zero. 0: the mixer always,
    // rounded down, as melonDS
    parameter bit CAP_DS = 1'b0,
    // SOUNDxCNT bit 15 (hold, docs/ds-rules.md R416): 1: a one-shot sample that ended keeps giving its last sample, as
    // measured on the DS (PCM; ADPCM taken to be the same). 2: a channel stopped by hand with the bit set too: an ASSUMPTION (dsunits "sstop", not run yet).
    // 0: both give 0, as melonDS
    parameter integer HOLD_DS = 0,
    // The mixer's pan volume from the entry's own registers (w0, 7 more of them) instead of straight from the register RAM's
    // output: that path (RAM, the 127 test, 128 - pan, multiplier) missed 67 MHz by 0.090 ns at 0 C in #4375. The same value on
    // every clock it is used: w0 takes the entry's word 0 in S_LOAD, the words are only written in S_REG, S_REG2 and S_CLEAR, which
    // never come inside an entry, and the entry's number changes on S_MIX's last clock
    parameter bit PAN_W0 = 1'b0,
    // 1: the 16 busy and 16 key-on bits live in the register RAM, in word 0's lane 3 (bit 31 and a ninth bit), not in flops
    // with write decodes and 16:1 muxes (docs/results/room-cuts-20261223). An entry takes its two bits with word 0 (w0, w0_k)
    // and writes them back where they change; register accesses never come inside an entry. A register write reads the old
    // word in the clock before S_REG. S_CLEAR zeroes the lane after a reset: SOUNDxCNT bits 30:24 then read 0 too
    parameter bit BUSY_RAM = 1'b0,
    // timing only, every output on the same clock (0: as before). #4394's failing paths, one bit each:
    // 1: past_end from w5 without the position adder, and the PSG level from w5's old phase: the run RAM's output (the load's
    //    operand on that adder) reached w4 through the end test, a path no state uses
    // 2: the ADPCM sum is clamped in the clock after S_ITC, from w7 and two more bits: the FIFO RAM's output -> sum -> clamp -> w7
    // 4: a fill's end test (tot - offset) is taken a clock early, into registers: w6 -> difference -> burst -> sum -> w6
    // 8: what a fill's burst and loop-back take from the entry (its kind, repeat mode, short loop) from registers, set before
    //    S_CH and constant to the entry's end: ent -> capture? -> loop back -> burst -> sum -> w6, w5 (#4422 -0.712 ns)
    // 16: a channel's end test (position - end) is taken a clock early, into registers, and a silent channel that may hold its
    //    last sample (HOLD_DS 1) is zeroed a clock later, in S_MIX's first, which does not read it: w5 -> compare -> stop -> w4
    //    (#4422 -0.568 ns)
    parameter integer TM = 0
) (
    input  logic        clk,
    input  logic        ce,             // clock enable: the engine steps on clk edges with ce high
    input  logic        rst,
    input  logic        tick,           // one pulse per output step
    input  logic        power,          // POWCNT2 bit 0: 0 mutes the output
    // ARM7 registers 0x04000400-0x0400051F; size 0/1/2 = 8/16/32 bits.
    // Write data sits in its byte lanes; reads return the aligned word.
    input  logic        reg_req,
    input  logic        reg_we,
    input  logic [1:0]  reg_size,
    input  logic [8:0]  reg_addr,
    input  logic [31:0] reg_wdata,
    output logic        reg_ack,
    output logic [31:0] reg_rdata,      // valid with reg_ack
    // memory: word addresses; reads answer in order on mem_rvalid
    output logic        mem_req,
    output logic        mem_we,
    output logic [24:0] mem_addr,
    output logic [31:0] mem_wdata,
    input  logic        mem_ack,
    input  logic        mem_rvalid,
    input  logic [31:0] mem_rdata,
    // output, one pair per step: melonDS's 16-bit value and the 10-bit DAC value
    output logic        out_valid,
    output wire         out_pre,        // the clock before out_l, then out_r, take this step's values
    output logic [15:0] out_l,
    output logic [15:0] out_r,
    output logic [9:0]  dac_l,
    output logic [9:0]  dac_r,
    output logic        overrun,        // a step started late (sticky)
    output logic        late            // pulse: this step starts before the last one finished
);
    // ------------------------------------------------------------ state words
    // Channel entry: w0 SOUNDxCNT (busy and start are flops), w1 source word
    // address, w2 {loop start, timer reload}, w3 length, w4 {loop index,
    // sample, timer}, w5 {timer bit 16, write lap, read lap, FIFO write
    // word, FIFO read byte, position in nibbles} (melonDS can leave the timer
    // at >= 0x10000 when a channel stops), w6 {ADPCM byte, FIFO level, fetch
    // word offset}, w7 {loop value, index, ADPCM value or noise LFSR}.
    // The ADPCM loop state (loop index, loop value) lives only in the RAM
    // row: written through its own byte lanes, read from the row as stored.
    // Capture entry: w1 destination, w2 timer reload, w3 length, w4 timer,
    // w5 position in nibbles, w6 write word offset.
    // Samples go straight into their byte lanes of the unit's 4-word buffer
    // (sound_capbuf);
    // words are written out four at a time, or at the end of the buffer, as
    // melonDS's capture FIFO does, and restarting a unit drops them, as in
    // melonDS. The buffer slot and the byte in the word follow from the
    // position.
    logic        w0_k;                  // BUSY_RAM: word 0's key-on bit
    logic [31:0] w0, w2, w3;            // (w1 stays on the register RAM's output: cr_ra)
    logic [39:0] w4, w5, w6, w7;
    logic [4:0]  ent;                   // the entry: 0-15 channels, 16-17 captures
    // The run RAM (u_run): the entry's run-time words at row {0, entry}, and its ADPCM loop state (loop value,
    // loop index) at row {1, entry}, in w7's own bit positions: the loop-point save writes w7 there, and the
    // loop restore loads w7 from it, as the load does from the main row. rr_q is the main row in S_LOAD
    // (ld) and the loop row in every other state (the loop restore in S_ITB reads it; nothing else reads rr_q).
    localparam int R_POS = 32, R_W5H = 58, R_W6 = 72, R_W7 = 112, RW = 136;   // {w7[23:0], w6, w5[39:26], w5[25:0], w4[31:0]}
    logic [RW-1:0] rr_q;

    logic [6:0]  f_vol;   assign f_vol  = cr_q[6:0];     // (mixing only: word 0 on cr_q, cr_ra)
    logic [1:0]  f_div;   assign f_div  = cr_q[9:8];
    logic [6:0]  f_pan;
`ifdef SND_PANW0_MUT
    logic [6:0]  pan_mut;               // (mutant: the second pass, channels 1 and 3 to the output, keeps the last entry's pan)
    always_ff @(posedge clk) if (ce && st == S_LOAD && cnt == CW'(1) && !selpass) pan_mut <= cr_q[22:16];
    assign f_pan = PAN_W0 ? pan_mut : cr_q[22:16];
`else
    assign f_pan = PAN_W0 ? w0[22:16] : cr_q[22:16];
`endif
    logic [2:0]  f_duty;  assign f_duty = w0[26:24];
    logic [1:0]  f_rep;   assign f_rep  = w0[28:27];
    logic [1:0]  f_fmt;   assign f_fmt  = w0[30:29];
    logic [24:0] f_sad;   assign f_sad  = cr_q[26:2];
    logic [15:0] f_tmr;   assign f_tmr  = w2[15:0];
    logic [15:0] f_pnt;   assign f_pnt  = w2[31:16];
    logic [20:0] f_len;   assign f_len  = w3[20:0];
    logic        f_t17;   assign f_t17  = w5[38];
    logic [15:0] f_timer; assign f_timer = w4[15:0];
    logic [15:0] f_cs;    assign f_cs   = w4[31:16];
    logic [25:0] f_pos;   assign f_pos  = w5[25:0];
    logic [4:0]  f_rp;    assign f_rp   = w5[30:26];
    logic [2:0]  f_wp;    assign f_wp   = w5[33:31];
    logic [1:0]  f_rlap;  assign f_rlap = w5[35:34];
    logic [1:0]  f_wlap;  assign f_wlap = w5[37:36];
    logic [21:0] f_roff;  assign f_roff = w6[21:0];
    logic [6:0]  f_level; assign f_level = w6[28:22];
    logic [7:0]  f_byte;  assign f_byte = w6[36:29];
    logic [15:0] f_val;   assign f_val  = w7[15:0];
    logic [6:0]  f_idx;   assign f_idx  = w7[22:16];

    // ------------------------------------------------------------ global registers
    logic [15:0] soundcnt /*verilator public_flat_rw*/;
    logic [9:0]  bias /*verilator public_flat_rw*/;
    logic [7:0]  capcnt0 /*verilator public_flat_rw*/;
    logic [7:0]  capcnt1 /*verilator public_flat_rw*/;
    logic [1:0]  cap_start;             // capture started; reset at its next run
    logic [15:0] busy /*verilator public_flat_rw*/;    // SOUNDxCNT bit 31
    logic [15:0] keyon /*verilator public_flat_rw*/;   // busy went 0 -> 1: start at the next run

    // ------------------------------------------------------------ RAMs
    // the register words, {word, entry}: one M10K (S_LOAD reads an entry's
    // four words in four clocks)
    logic         cr_we;
    logic [3:0]   cr_be;                // byte lanes
    logic [6:0]   cr_wa, cr_ra;
    logic [31:0]  cr_wd, cr_q;
    logic         cr_wx, cr_qx;         // BUSY_RAM: word 0's key-on bit
    sound_cpu_ram #(.AW(7), .LW(BUSY_RAM ? 9 : 8)) u_cpu (.clk, .ce, .we(cr_we), .be(cr_be), .wa(cr_wa), .wd(cr_wd), .ra(cr_ra), .q(cr_q), .wx(cr_wx), .qx(cr_qx));
    logic          rr_we;
    logic [RW-1:0] rr_wd;
    logic [5:0]    rr_wa, rr_ra;
    sound_run_ram #(.DW(RW)) u_run (.clk, .ce, .we(rr_we), .wa(rr_wa), .wd(rr_wd), .ra(rr_ra), .q(rr_q));
    logic         cb_we;
    logic [3:0]   cb_be;
    logic [3:0]   cb_wa, cb_ra;         // bit 3: the tapped channels' samples (CAP_DS), rows 8 (unit 0) and 12 (unit 1)
    logic [31:0]  cb_wd, cb_q;
    generate if (CAPTURE) begin : g_cb
        sound_capbuf #(.AW(CAP_DS ? 4 : 3)) u_cb (.clk, .ce, .we(cb_we), .be(cb_be), .wa(cb_wa[(CAP_DS ? 3 : 2):0]), .wd(cb_wd), .ra(cb_ra[(CAP_DS ? 3 : 2):0]), .q(cb_q));
    end else begin : g_nocb
        assign cb_q = 32'd0;
    end endgenerate

    // ADPCM {next index, difference}: the step from the FIFO RAM's upper half,
    // read in the cycle S_ITB completes a decode (the FIFO word is not needed
    // after it); in S_ITC its {index, nibble bits 2:0} are w7's index and the
    // ADPCM byte's low nibble, as S_ITB leaves them (itc_ra)
    logic [9:0]  itc_ra;
    logic [22:0] rom_q;

    logic        ff_we;
    logic [6:0]  ff_wa;
    logic [7:0]  ff_ra;
    logic [31:0] ff_wd, ff_q;
    logic        tg_we;
    logic [6:0]  tg_wa;
    logic [1:0]  tg_wd, tg_q;
    logic [39:0] fifo_row;
    logic [1:0]  ff_hi_bypass;
    logic        ff_hi_valid;
    always_ff @(posedge clk) if (ce) begin
        ff_hi_valid <= ff_we && ff_ra == {1'b0, ff_wa};
        ff_hi_bypass <= ff_wd[31:30];
    end
    // An incoming word can preempt retag while it is reading the same slot.
    // The RAM supplies OLD_DATA, so forward the two bits retag must preserve.
    wire [1:0] saved_hi = ff_hi_valid ? ff_hi_bypass : fifo_row[31:30];
    sound_fifo_ram u_fifo (.clk, .ce, .we(tg_we), .data_we(ff_we), .wa({1'b0, tg_wa}),
        .wd({6'd0, tg_wd, ff_we ? ff_wd[31:30] : saved_hi, ff_wd[29:0]}), .ra(ff_ra), .q(fifo_row));
    assign ff_q = fifo_row[31:0];
    assign tg_q = fifo_row[33:32];
    sound_adpcm_step u_adp (.step(ff_q[14:0]), .ra(itc_ra), .q(rom_q));

    // Fetch request queue: {capture write, data, channel, word address, zero,
    // words, FIFO word, lap}. Capture words are one-word write entries.
    localparam int QW = (CAPTURE ? 1 + 32 : 0) + 4 + 25 + 1 + 3 + 3 + 2;
    logic          q_we;
    logic [3:0]    q_wa, q_ra;
    logic [QW-1:0] q_wd;
    logic [4:0]    q_cnt;
    logic          q_pop;

    // ------------------------------------------------------------ engine control
    typedef enum logic [4:0] {
        S_CLEAR, S_IDLE, S_BOUND, S_REG, S_REG2, S_LOAD, S_CH, S_RETAG, S_FILL,
        S_ITA, S_ITB, S_ITC, S_CAP, S_CAPA, S_CFL, S_STORE, S_MIX, S_OUT
    } state_t;
    state_t      st /*verilator public_flat_rd*/;
    // load/store/mix/output step, and S_CLEAR's count (the register words'
    // row when clearing): one counter, as S_CLEAR uses no step. S_CLEAR
    // counts to 0x1F (0x7F) and wraps to 0, the step count a reset leaves
    localparam int CW = CLEAR_REGS ? 7 : 5;
    logic [CW-1:0] cnt;
    logic        tick_pend;
    // a step is being processed: set from S_IDLE's start to S_OUT's end, so
    // it is 0 in S_IDLE and 1 in S_BOUND; a register access returns to the
    // state it came from by it (S_BOUND if set, else S_IDLE)
    logic        win;
    logic [2:0]  cfl_k, cfl_n;          // capture flush: next and number of words
    logic        cfl_rdy;               // cb_q holds buffered word cfl_k
    logic        cap_wrap;              // flush ends at the end of the buffer
    logic [1:0]  fills;                 // start-up refills left
    logic        dec_fill;              // refill after the ADPCM decode step
    logic        adp_upd;               // the ADPCM value changed: the next S_ITA copies it to the sample
    logic [2:0]  act;
    logic signed [27:0] accl, accr;     // mixer
    logic        selpass;               // output select: channels 1 and 3 mixed again

    localparam logic [2:0] A_NONE = 3'd0, A_READ8 = 3'd1, A_READ16 = 3'd2, A_HDR = 3'd3,
                           A_LOOP = 3'd4, A_DECRD = 3'd5, A_DECSH = 3'd6, A_HOLD = 3'd7;

    wire        e4 = CAPTURE && ent[4];         // a capture unit's entry
    logic       e_busy, e_keyon;
    // (both used in S_CH alone: from S_LOAD to there nothing changes them)
    assign e_busy = BUSY_RAM ? w0[31] : busy[ent[3:0]];
    assign e_keyon = BUSY_RAM ? w0_k : keyon[ent[3:0]];
    logic       noise_ch;               // channels 14-15 play noise as format 3
    assign noise_ch = ent[3:1] == 3'b111;

    logic [7:0]  ccnt;                  // the capture unit's SNDCAPxCNT
    assign ccnt = ent[0] ? capcnt1 : capcnt0;
    // a capture unit is a looping PCM8 (8-bit) or PCM16 (16-bit) channel
    logic [1:0]  e_fmt, e_rep;
    assign e_fmt = e4 ? {1'b0, !ccnt[3]} : f_fmt;
    assign e_rep = e4 ? 2'b01 : f_rep;

    // One multiplier, registered: vp = volume x pan in mix steps 0 and 2, sample x vp in steps 1 and 3 (vp is the
    // product of the step before, still in mul_p), and the master volume in S_OUT. The mixer reads sample x vp at
    // steps 2 and 4 (contrib), so steps 0 and 2 had the multiplier free: vp no longer has its own DSP multiplier
    logic        [7:0]  vp_b;
    logic        [19:0] vp;
    logic signed [27:0] mul_a;
    logic signed [19:0] mul_b;
    logic signed [47:0] mul_p;
    always_ff @(posedge clk) if (ce) mul_p <= mul_a * mul_b;

    // ------------------------------------------------------------ datapath
    logic [7:0]  vol8, pan8;
    assign vol8 = (f_vol == 7'd127) ? 8'd128 : {1'b0, f_vol};
    assign pan8 = (f_pan == 7'd127) ? 8'd128 : {1'b0, f_pan};
    logic [11:0] vs;                    // volume << shift
    always_comb case (f_div)
        2'd0: vs = {vol8, 4'd0};
        2'd1: vs = {1'b0, vol8, 3'd0};
        2'd2: vs = {2'b0, vol8, 2'd0};
        default: vs = {4'b0, vol8};
    endcase

    // loop start + length, words (a capture length 0 is one word): added at
    // the load from the RAM words, so the refill's address and burst
    // (tot - roff, then sad + roff) don't wait for this carry chain too
    logic [21:0] tot;
    logic        short;                 // under 16 bytes: melonDS's Run plays nothing
    assign short = tot[21:2] == 20'd0;  // (a channel's tot is loop start + length; used from S_CH on)
    logic        inactive;              // S_CH: the channel outputs 0 and keeps its state
    assign inactive = !e_busy || (f_fmt == 2'd3 && !ent[3]) || (f_fmt != 2'd3 && short);

    // Positions count nibbles in every format (a sample is 2 for PCM8, 4 for
    // PCM16, 1 for ADPCM and PSG), so the end and the loop start are the
    // same shift of the word counts for all of them.
    logic [2:0]  pinc;
    assign pinc = (e_fmt == 2'd0) ? 3'd2 : (e_fmt == 2'd1) ? 3'd4 : 3'd1;
    // The loop start and length are summed at the load (tot, in S_LOAD's
    // last clock, from the w2 and w3 flops: the RAM's output stays off the
    // adder) on an adder of their own, 22 bits: the position sum below is
    // used only outside S_LOAD (S_ITA, S_ITB, S_CAPA), so it takes no load
    // operands (it was one adder with both operands muxed, and past_end had
    // its own position sum beside it: rel052 #2080 2asR, w3 -> w3 == 0 ->
    // posn -> past_end -> w5, -0.318 ns)
    logic [21:0] tsum;
`ifdef SND_TSUM_MUT
    assign tsum = {6'b0, w2[31:16]} + {1'b0, w3[20:0]} + {21'b0, w3[20:0] == 21'd0};   // (mutant: a channel's empty length too)
`else
    assign tsum = {6'b0, w2[31:16]} + {1'b0, w3[20:0]} + {21'b0, e4 && w3[20:0] == 21'd0};
`endif
    logic [25:0] lim, lstart;
    assign lim = {1'b0, tot, 3'b0};
    assign lstart = {7'b0, f_pnt, 3'b0};
    logic [25:0] posi;                  // the next position; in the load (ld) the row's position, through the
                                        // same adder, so w5's position takes no separate load input
`ifdef SND_ROOM_POSL_MUT
    assign posi = (ld ? rr_q[R_POS +: 26] : f_pos) + {23'b0, pinc};   // (mutant: the load adds the step)
`else
    // (HOLD_DS 1: S_CH asks whether the stored position is past the end, so no step there)
    assign posi = (ld ? rr_q[R_POS +: 26] : f_pos) + {23'b0, ld || (HOLD_DS == 1 && st == S_CH) ? 3'd0 : pinc};
`endif
    logic past_end;
    // TM 1: posi >= lim <=> f_pos[25:3] + pc >= tot, with pc the step's carry out of the low three bits (lim's are 0): the
    // difference is not negative, or it is -1 and pc is 1. A negative position (a start's delay) is before the end also when
    // the step takes it to 0-3, as tot >= 4 wherever that is asked (short); a step into bit 25 counts as before the end, as posi[25]
    logic [2:0]  pstep;
    assign pstep = HOLD_DS == 1 && st == S_CH ? 3'd0 : pinc;
    logic [3:0]  plow;
    assign plow = {1'b0, f_pos[2:0]} + {1'b0, pstep};
    wire         pc = plow[3];
    logic [22:0] pdif;
    assign pdif = {1'b0, f_pos[24:3]} - {1'b0, tot};
`ifdef SND_TM1_MUT
    wire         past_tm = !f_pos[25] && !(pc && (&f_pos[24:3])) && !pdif[22];                            // (mutant: without the step's carry)
`else
    wire         past_tm = !f_pos[25] && !(pc && (&f_pos[24:3])) && (!pdif[22] || (pc && (&pdif[21:0])));
`endif
    assign past_end = (TM & 1) != 0 ? past_tm : !posi[25] && (posi >= lim);
    // TM 16: the difference in registers. S_ITA (formats 0-2) comes from S_CH (no start), S_FILL, S_ITB or S_ITC, and S_MIX's
    // first clock from S_CH: none of them writes the position or tot, so the registers belong to the clock that uses them. The
    // step's carry (pc) stays in that clock. The capture unit steps its position in back-to-back clocks: it keeps past_end
    logic        pq_b, pq_m1, pq_top;   // difference < 0; = -1; the position's words all ones
`ifdef SND_TM16_MUT
    always_ff @(posedge clk) if (ce && st != S_CH) begin   // (mutant: S_CH's difference missing, tot is not there before it)
`else
    always_ff @(posedge clk) if (ce) begin
`endif
        pq_b <= pdif[22]; pq_m1 <= &pdif[21:0]; pq_top <= &f_pos[24:3];
    end
    logic        past_ch;               // a channel's end test, in S_ITA
    assign past_ch = (TM & 16) != 0 ? !f_pos[25] && !(pc && pq_top) && (!pq_b || (pc && pq_m1)) : past_end;
    wire         past_st = !f_pos[25] && !pq_b;   // the stored position is past the end (S_MIX's first clock)
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk) if (ce && !rst && (TM & 1) != 0 && ((st == S_ITA && f_t17 && f_fmt != 2'd3) || (st == S_CH && f_fmt != 2'd3) || (st == S_CAPA && f_t17))
                              && past_tm !== (!posi[25] && (posi >= lim))) $display("sound: ERROR: TM 1: past_end %b, position %h, end %h", past_tm, posi, lim);
    always @(posedge clk) if (ce && !rst && (TM & 16) != 0 && ((ita_go && f_fmt != 2'd3 && past_ch !== (!posi[25] && (posi >= lim)))
                              || (zl_q && past_st !== (!f_pos[25] && f_pos >= lim)))) $display("sound: ERROR: TM 16: the early end test differs, position %h, end %h", f_pos, lim);
    always @(posedge clk) if (ce && !rst && (TM & 8) != 0 && (st == S_FILL || st == S_CFL) && (en_c !== e4 || en_lp !== e_rep[0] || en_sk !== (!e_rep[0] && e_rep[1])
                              || en_lb !== (e4 ? 3'd1 : (f_len[20:2] == 19'd0) ? {1'b0, f_len[1:0]} : 3'd4))) $display("sound: ERROR: TM 8: the entry's registers differ");
`endif
    logic sat;                          // position stops counting near the top
    assign sat = (f_pos[25:24] == 2'b01) && f_pos[23:2] == 22'h3FFFFF;
    // duty != 7 && pos[2:0] + duty >= 7 as a constant table of the six bits, byte d = duty, bit p = pos[2:0]
    // (one LUT, no adder or compare chain)
`ifdef SND_PSG_MUT
    localparam logic [63:0] PSG_HI = 64'h00FE_FCF8_F0E0_C0C0;
`else
    localparam logic [63:0] PSG_HI = 64'h00FE_FCF8_F0E0_C080;
`endif
    logic psg_hi;
    // (TM 1: by the position before the step, which is 1 here: each byte turned by one)
    localparam logic [63:0] PSG_HI1 = 64'h007F_7E7C_7870_6040;
    assign psg_hi = (TM & 1) != 0 ? PSG_HI1[{f_duty, f_pos[2:0]}] : PSG_HI[{f_duty, posi[2:0]}];

    // S_ITA decisions for formats 0-2 (melonDS NextSample_*)
    logic        it_pre;                // still in the start delay (ADPCM: or the header)
    assign it_pre = posi[25] || (f_fmt == 2'd2 && posi < 26'd8);
    logic        it_stop;               // one-shot end
    assign it_stop = past_ch && !f_rep[0] && f_rep[1];
    logic        it_loop;
    assign it_loop = past_ch && f_rep[0];
    logic [2:0]  it_act;
    always_comb begin
        if (f_fmt == 2'd2) begin
            if (it_pre) it_act = (posi == 26'd0) ? A_HDR : A_NONE;
            else if (past_ch) it_act = f_rep[0] ? A_LOOP : A_HOLD;   // (a stop leaves S_ITA)
            else it_act = posi[0] ? A_DECSH : A_DECRD;
        end else it_act = posi[25] ? A_NONE : f_fmt[0] ? A_READ16 : A_READ8;
    end

    // Timer: +512 per step (S_CH, S_CAP), reload + timer - 0x10000 per sample
    logic        tm_tmr;                // start: reload + 512
    assign tm_tmr = (st == S_CH && e_keyon) || (CAPTURE && st == S_CAP && cap_start[ent[0]]);
    logic        tm_reload;
    assign tm_reload = (st == S_ITA) || (CAPTURE && st == S_CAPA);
    logic [16:0] tm_sum;
    logic [17:0] tm_s;                  // in a DSP block (nds_dsp_add): the chip is short of LABs
    // The load (ld: S_LOAD, where neither tm_tmr nor tm_reload is set) passes the row's timer and bit 16 through
    // the same adder (b = 0), so the timer flops take tm_sum alone instead of a load mux in front of them
    logic [16:0] tm_a;
    assign tm_a = ld ? {rr_q[R_W5H + 12], rr_q[15:0]} : {f_t17 && !tm_reload && !tm_tmr, tm_tmr ? f_tmr : f_timer};
`ifdef SND_ROOM_TML_MUT
    nds_dsp_add #(.W(17)) u_tma (.clk, .a(tm_a), .b(tm_reload ? {1'b0, f_tmr} : 17'd512), .s(tm_s));   // (mutant: the load adds 512)
`else
    nds_dsp_add #(.W(17)) u_tma (.clk, .a(tm_a), .b(tm_reload ? {1'b0, f_tmr} : ld ? 17'd0 : 17'd512), .s(tm_s));
`endif
    assign tm_sum = tm_s[16:0];

    // FIFO data for the read at f_rp
    logic [7:0]  fbyte;
    always_comb case (f_rp[1:0])
        2'd0: fbyte = ff_q[7:0];
        2'd1: fbyte = ff_q[15:8];
        2'd2: fbyte = ff_q[23:16];
        default: fbyte = ff_q[31:24];
    endcase
    logic [15:0] fpcm;                  // the PCM8/PCM16 sample read
    assign fpcm = f_fmt[0] ? (f_rp[1] ? ff_q[31:16] : ff_q[15:0]) : {fbyte, 8'd0};
    logic [6:0]  hdr_idx;
    assign hdr_idx = (ff_q[22:16] > 7'd88) ? 7'd88 : ff_q[22:16];

    // IMA-ADPCM: the nibble is chosen in S_ITB (the step's read at the
    // index; the byte's nibble to the stored byte's low half: w6[32:29] <=
    // fbyte[3:0] or f_byte[7:4]), decoded in S_ITC from the ROM's difference
    // and the stored ADPCM byte's low nibble. S_ITC comes only from such an
    // S_ITB, which writes w6[36:29] and leaves w7's index, so itc_ra equals
    // the {index, nibble} registered there before (rom_ra_q). w6[31:29] is
    // read only there: S_LOAD loads 0, not the row's bits (they stay unread)
    logic [3:0]  nib;
    assign nib = f_byte[3:0];
`ifdef SND_ITCRA_MUT
    assign itc_ra = {f_idx, f_byte[3:1]};   // (mutant: the nibble's bits shifted)
`else
    assign itc_ra = {f_idx, f_byte[2:0]};
`endif
    // f_val -/+ the ROM's difference as one sum: the difference's step terms
    // (step/8, or the table word's step/4 + step/8 when nibble bit 0 is set;
    // step/2; step) each inverted for a subtraction, plus 3 (the three +1s
    // of -(a+b+c) = ~a+~b+~c+3): one adder tree from the FIFO RAM's word to
    // w7 instead of the difference's and then the add/subtract (#842:
    // u_fifo -> w7[12] -0.684 ns). Indexes over 88 read a 0 word, so every
    // term is 0 there, as u_adp's index check gives.
    logic [17:0] dt0, dt2, dt3;
    assign dt0 = {18{nib[3]}} ^ (itc_ra[0] ? {4'd0, ff_q[28:15]} : {6'd0, ff_q[14:3]});
    assign dt2 = {18{nib[3]}} ^ (itc_ra[1] ? {4'd0, ff_q[14:1]} : 18'd0);
    assign dt3 = {18{nib[3]}} ^ (itc_ra[2] ? {3'd0, ff_q[14:0]} : 18'd0);
    logic signed [17:0] vsum;
    assign vsum = {{2{f_val[15]}}, f_val} + dt0 + dt2 + dt3 + {16'd0, nib[3], nib[3]};
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk)
        if (!rst && st == S_ITC && vsum !== (nib[3] ? $signed({{2{f_val[15]}}, f_val}) - $signed({2'b0, rom_q[15:0]})
                                                    : $signed({{2{f_val[15]}}, f_val}) + $signed({2'b0, rom_q[15:0]})))
            $display("sound: ERROR: the folded ADPCM sum differs from f_val -/+ the ROM's difference");
`endif
    logic [15:0] vnew;
    // clamp to +-0x7FFF (melonDS): overflow and sign, one function per bit
    logic        v_ovf;
    assign v_ovf = vsum[17] ? (vsum[16:15] != 2'b11 || vsum[14:0] == 15'd0) : (vsum[16:15] != 2'b00);
    assign vnew = (TM & 2) == 0 && v_ovf ? {vsum[17], {14{!vsum[17]}}, 1'b1} : vsum[15:0];
    // TM 2: w7 takes the sum's low 16 bits, vh its top two; in the clock after (itc_q) the clamp overwrites w7. In that clock
    // w7 is read by the loop state's save (rr_wd) and the sample's copy (CS_ADP): both take f_valc. The next sum comes later
    logic        itc_q;
    logic [1:0]  vh;
    always_ff @(posedge clk) if (ce) begin itc_q <= (TM & 2) != 0 && st == S_ITC; vh <= vsum[17:16]; end
    logic        c_late;                // the value in w7 is over: this clock only
    assign c_late = (TM & 2) != 0 && itc_q && (vh[1] ? (!vh[0] || !f_val[15] || f_val[14:0] == 15'd0) : (vh[0] || f_val[15]));
    wire  [15:0] v_sat = {vh[1], {14{!vh[1]}}, 1'b1};
    logic [15:0] f_valc;
`ifdef SND_TM2_MUT
    assign f_valc = f_val;                                      // (mutant: the two readers take the sum before the clamp)
`else
    assign f_valc = c_late ? v_sat : f_val;
`endif
    logic [6:0] inew;
    assign inew = rom_q[22:16];
    logic at_loop;                      // position is the loop start nibble
    assign at_loop = (f_pos == lstart);

    logic [2:0]  rsize;                 // bytes consumed by the read
    always_comb case (act)
        A_READ16: rsize = 3'd2;
        A_HDR:    rsize = 3'd4;
        A_DECSH, A_HOLD, A_NONE: rsize = 3'd0;
        default:  rsize = 3'd1;
    endcase
    logic [5:0]  rp_sum;
    assign rp_sum = {1'b0, f_rp} + {3'b0, rsize};
    logic signed [7:0] lev_sub;
    assign lev_sub = $signed({f_level[6], f_level}) - $signed({5'b0, rsize});
    logic [6:0]  lev_new;
    assign lev_new = (lev_sub < -8'sd32) ? 7'h60 : lev_sub[6:0];
    logic need_fill;                    // melonDS refills when 0 <= level <= 16
    assign need_fill = !lev_sub[7] && (lev_sub <= 8'sd16) && rsize != 3'd0;
    // A read that takes the level below zero (manual repeat past the end,
    // where melonDS no longer refills) uses whatever the FIFO holds. A word
    // written in the cycle it is read shows its old tag (the FIFO and tag
    // RAMs read old data, Quartus OLD_DATA), so the engine waits a cycle.
    logic data_ok;
    assign data_ok = (tg_q == f_rlap) || lev_sub[7];
    logic itb_go;                       // S_ITB completes this cycle
    assign itb_go = (st == S_ITB) && (act == A_NONE || act == A_DECSH || act == A_HOLD || data_ok);

    // ---- refill (melonDS FIFO_BufferData); also a capture unit's write
    // address and word offset (loop start 0, one word)
    logic [22:0] rdiff;                 // tot - roff; bit 22 = borrow
    // TM 4: taken in the clock before, so of the offset as it will be. It holds in that clock (a capture word goes every other
    // clock, a decode's fill comes from S_ITB or S_ITC, a start's first after S_RETAG), but for a start's second fill, right
    // after the first: that one goes from 0 to 4 (tot >= 4, or the channel is short)
    logic        f2;
`ifdef SND_TM4_MUT
    assign f2 = 1'b0;                                           // (mutant: the second fill by the first one's offset)
`else
    assign f2 = (TM & 4) != 0 && st == S_FILL && fills[1] && q_cnt != 5'd16;
`endif
    assign rdiff = {1'b0, tot} - {1'b0, f_roff[21:3], f_roff[2] || f2, f_roff[1:0]};
    logic        rq_b, rq_hi0;          // the borrow, and nothing left above bit 1
    logic [1:0]  rq_lo;
    always_ff @(posedge clk) if (ce) begin rq_b <= rdiff[22]; rq_hi0 <= rdiff[21:2] == 20'd0; rq_lo <= rdiff[1:0]; end
    wire         rd_b  = (TM & 4) != 0 ? rq_b  : rdiff[22];
    wire  [1:0]  rd_lo = (TM & 4) != 0 ? rq_lo : rdiff[1:0];
    // TM 8: the entry's part, from w0, w3 and ent in S_LOAD's clocks 3 and 4 on (w3 is there after clock 2); w0 and w3 are written
    // in S_LOAD alone, ent after the entry's last use here. (Not merged with ent: a clock apart)
    logic        en_c, en_lp, en_sk;    // a capture unit; loops; stops at the end
    logic [2:0]  en_lb;                 // the burst from the loop start
    always_ff @(posedge clk) if (ce) begin
        en_c <= e4; en_lp <= e_rep[0]; en_sk <= !e_rep[0] && e_rep[1];
        en_lb <= e4 ? 3'd1 : (f_len[20:2] == 19'd0) ? {1'b0, f_len[1:0]} : 3'd4;
    end
`ifdef SND_TM8_MUT
    wire         fe_lp = (TM & 8) != 0 ? en_lp && !en_c : e_rep[0];        // (mutant: a capture unit's write offset never returns to 0)
`else
    wire         fe_lp = (TM & 8) != 0 ? en_lp : e_rep[0];
`endif
    wire         fe_c  = (TM & 8) != 0 ? en_c  : e4;
    wire         fe_sk = (TM & 8) != 0 ? en_sk : !e_rep[0] && e_rep[1];
    // the remaining words' high-bits test, once: for the end test and the
    // burst (tot - roff_e is the difference itself unless the fill loops
    // back, where it is the length)
    logic        rd_hi0;
    assign rd_hi0 = (TM & 4) != 0 ? rq_hi0 : rdiff[21:2] == 20'd0;
    logic        roff_end;
    assign roff_end = rd_b || (rd_hi0 && rd_lo == 2'd0);
    logic        roff_lp;               // the fill loops back to the loop start
    assign roff_lp = roff_end && fe_lp;
    logic [21:0] roff_e;
    assign roff_e = roff_lp ? {6'b0, f_pnt} : f_roff;
    logic        fill_skip;
    assign fill_skip = roff_end && fe_sk;
    logic [2:0]  burst;
`ifdef SND_BURST_MUT
    assign burst = e4 ? 3'd1 : roff_lp ? ((f_len[20:3] == 18'd0) ? {1'b0, f_len[1:0]} : 3'd4) :   // (mutant: bit 2 dropped)
`else
    assign burst = (TM & 8) != 0 && roff_lp ? en_lb : fe_c ? 3'd1 : roff_lp ? ((f_len[20:2] == 19'd0) ? {1'b0, f_len[1:0]} : 3'd4) :
`endif
                   (fill_skip || rd_b) ? 3'd0 : rd_hi0 ? {1'b0, rd_lo} : 3'd4;
    logic [25:0] faddr;
    assign faddr = {1'b0, f_sad} + {4'b0, roff_e};
    logic [3:0]  wp_sum;
    assign wp_sum = {1'b0, f_wp} + {1'b0, burst};
    logic        fill_go;               // S_FILL commits this cycle
    assign fill_go = (st == S_FILL) && (q_cnt != 5'd16 || burst == 3'd0);
`ifndef ALTERA_RESERVED_QIS
    wire  [22:0] rdiff_c = {1'b0, tot} - {1'b0, f_roff};
    always @(posedge clk) if (ce && !rst && (TM & 4) != 0 && (st == S_FILL || (st == S_CFL && cfl_rdy))
                              && {rq_b, rq_hi0, rq_lo} !== {rdiff_c[22], rdiff_c[21:2] == 20'd0, rdiff_c[1:0]}) $display("sound: ERROR: TM 4: the early end test differs");
`endif

    // ---- capture
    logic        acc_r;                 // the right accumulator: mixing step 4, or capture unit 1
    assign acc_r = (st == S_MIX) ? cnt[2] : (st == S_OUT) ? cnt == CW'(1) : ent[0];
    logic signed [27:0] cap_acc;        // (also the mixer adder's input)
    // CAP_DS: a tapped channel (0 and 2, not in the second pass) has three more S_MIX steps: 4 vs x 128, 5 cs x that,
    // 6 its unpanned contribution alone on this adder (the accumulator's operand is 0), quantized as a capture sample
    // into cb_d, 7 into the capture buffer's row {1, unit, 00}; the unit's entry reads it in S_LOAD
    logic        tapch, tap6, tap7;
    assign tapch = CAPTURE && CAP_DS && !selpass && ent[4:2] == 3'd0 && !ent[0];
    assign tap6 = CAPTURE && CAP_DS && st == S_MIX && cnt[2:1] == 2'b11;
    assign tap7 = tap6 && cnt[0];
    // the DS halves toward zero: a negative value + 1 in the last bit dropped but one (bit 7; bit 15 for 8 bits). On the
    // adder's free operand: the accumulator's in the tap, the contribution's in a capture entry (the multiplier's product is 0 there)
    logic        cap_f8, rnd7, rnd15;
    assign cap_f8 = tap6 ? (ent[1] ? capcnt1[3] : capcnt0[3]) : ccnt[3];
    assign rnd7 = CAP_DS && !cap_f8, rnd15 = CAP_DS && cap_f8;
    logic        tap_neg, ent_neg;
    assign tap_neg = tap6 && mul_p[35], ent_neg = st == S_CAP && (ent[0] ? accr[27] : accl[27]);
    assign cap_acc = tap6 ? {12'd0, tap_neg && rnd15, 7'd0, tap_neg && rnd7, 7'd0} : acc_r ? accr : accl;
    logic signed [27:0] cx;
    logic signed [27:0] acc_sum;        // one adder for both sides
    assign acc_sum = cap_acc + cx;
    // The capture's rounding is melonDS's (R258/R260 relaxed, plan-next 18,
    // playability first): the 16-bit sample is clamp(sum >> 8), floored; the
    // 8-bit one its top byte. The DS (docs/hw-reference.md: sndcap v3 DC grid,
    // run 30 sndq S1) halves toward zero instead: (sum >> 7) / 2 and
    // (sum >> 15) / 2 saturated. No game shows an effect (capture users record
    // the mixer; a 1-LSB difference). DS-visible difference: a negative sum
    // with bit 7 (16-bit) or bit 15 (8-bit) set captures one LSB lower than on
    // the DS, about a quarter of the samples. (Before: the rounding bit on the
    // mixer's adder, and an 8-bit adder in a DSP block, u_c8.)
    // The capture unit's side by ent[0] alone (cu_acc): the buffer is written
    // only in S_CAPA, where acc_r is ent[0], so cnt stays off the path to
    // u_cb's data (#1015/#1030/#1031 cnt -> u_cb -0.006..-0.561 ns)
    logic signed [27:0] cu_acc;
    assign cu_acc = ent[0] ? accr : accl;
    logic signed [19:0] cap_sh;
`ifdef CAP_RND_MUT
    assign cap_sh = CAP_DS ? acc_sum[27:8] - 20'(tap6) : cu_acc[27:8] + {19'd0, cu_acc[27] && cu_acc[7]};   // the DS's rounding toward zero again
`else
    assign cap_sh = CAP_DS ? acc_sum[27:8] : cu_acc[27:8];
`endif
    logic [15:0] cap_smp;               // clamp(acc >> 8)
    logic        c_ovf;
    assign c_ovf = cap_sh[19:15] != {5{cap_sh[19]}};
    assign cap_smp = c_ovf ? {cap_sh[19], {15{!cap_sh[19]}}} : cap_sh[15:0];
    // the 8-bit sample: the 16-bit one's top byte (melonDS; R260 relaxed, above)
    logic [7:0]  cap8;
    assign cap8 = cap_smp[15:8];
    logic        cword;                 // this sample completes a word
    assign cword = posi[2:1] == 2'd0;
    logic [1:0]  cslot;                 // the sample's buffer word
    assign cslot = f_pos[4:3];
    logic [4:0]  cbe;                   // and its byte lanes
    assign cbe = ccnt[3] ? (5'b1 << f_pos[2:1]) : (f_pos[2] ? 5'b01100 : 5'b00011);
    logic        capa_go;               // S_CAPA takes a sample this cycle
    assign capa_go = CAPTURE && (st == S_CAPA) && f_t17;
    logic        cfl_go;                // S_CFL queues a word this cycle
    assign cfl_go = CAPTURE && (st == S_CFL) && cfl_k != cfl_n && cfl_rdy && q_cnt != 5'd16;
    logic        cap_end;               // the capture position returns to 0
    assign cap_end = (capa_go && past_end && !cword) || (CAPTURE && st == S_CFL && cfl_k == cfl_n && cap_wrap);

    // ------------------------------------------------------------ register access decode
    // melonDS SPU::Write8/16/32: up to two byte-enabled RAM writes per access.
    logic        op1_v, op2_v;
    logic [6:0]  op1_a, op2_a;
    logic [3:0]  op1_be;
    logic        rd_ram;                // read returns a RAM word
    logic [6:0]  rd_a;

    logic [3:0] r_ch;   assign r_ch = reg_addr[7:4];
    logic [3:0] r_off;  assign r_off = reg_addr[3:0];
    logic       r_glob; assign r_glob = reg_addr[8];
    logic [7:0] r_ga;   assign r_ga = reg_addr[7:0];
    logic [6:0] r_cap;  assign r_cap = {4'b1000, r_ga[3], 2'b00};   // capture 0/1 entry
    localparam logic [31:0] CNTM = 32'hFF7F837F;
    logic        cap_tmr;               // SOUND1TMR / SOUND3TMR also set the capture timers
    assign cap_tmr = (r_ch == 4'd1) || (r_ch == 4'd3);
    assign op2_a = {4'b1000, r_ch[1], 2'd2};
    logic        cnt_hi;                // the write reaches SOUNDxCNT bit 31
    assign cnt_hi = op1_v && !r_glob && op1_a[1:0] == 2'd0 && op1_be[3];

    always_comb begin
        op1_v = 1'b0; op1_a = {1'b0, r_ch, 2'd0}; op1_be = 4'b0;
        op2_v = 1'b0;
        rd_ram = 1'b0; rd_a = {1'b0, r_ch, 2'd0};
        if (reg_we && !r_glob) begin
            // 8-bit: SOUNDxCNT bytes only. 16-bit: every halfword but SAD's.
            // 32-bit: every word. LEN keeps bits above 20 that nothing reads,
            // so its halves use the same lanes as the others.
            op1_a[1:0] = (reg_size == 2'd0) ? 2'd0 : r_off[3:2];
            case (reg_size)
                2'd0: begin op1_v = r_off[3:2] == 2'd0; op1_be = 4'b1 << r_off[1:0]; end
                2'd1: begin op1_v = r_off[3:2] != 2'd1; op1_be = r_off[1] ? 4'b1100 : 4'b0011; end
                default: begin op1_v = 1'b1; op1_be = 4'b1111; end
            endcase
            op2_v = cap_tmr && reg_size != 2'd0 && r_off[3:2] == 2'd2 && !(reg_size == 2'd1 && r_off[1]);
        end else if (reg_we) begin
            // capture DAD/LEN; SOUNDCNT, SOUNDBIAS and SNDCAPCNT are flops
            if (reg_size == 2'd2 && (r_ga == 8'h10 || r_ga == 8'h18)) begin
                op1_v = 1'b1; op1_a = r_cap | 7'd1; op1_be = 4'b1111;
            end
            if (reg_size != 2'd0 && (r_ga == 8'h14 || r_ga == 8'h1C)) begin
                op1_v = 1'b1; op1_a = r_cap | 7'd3; op1_be = 4'b0011;
            end
        end else if (!r_glob) begin
            rd_ram = 1'b1;
        end else if (r_ga == 8'h10 || r_ga == 8'h18) begin
            rd_ram = 1'b1; rd_a = r_cap | 7'd1;
        end
    end

    // read data: the aligned word (melonDS SPU::Read32; its 8/16-bit reads
    // are the same lanes except for a few registers games do not read that way)
    logic [31:0] rd_word;
    assign reg_rdata = rd_word;
    always_comb begin
        rd_word = 32'd0;
        if (!r_glob) begin
            if (r_off[3:2] == 2'd0) rd_word = {BUSY_RAM ? cr_q[31] : busy[r_ch], cr_q[30:0]} & CNTM;   // word 0
        end else case (r_ga[4:2])
            3'd0: rd_word = {16'b0, soundcnt};
            3'd1: rd_word = {22'b0, bias};
            3'd2: rd_word = {16'b0, capcnt1, capcnt0};
            3'd4, 3'd6: rd_word = cr_q & 32'h07FFFFFC;           // the capture's word 1
            default: ;
        endcase
    end

    function automatic logic [7:0] capset(input logic [7:0] v);
        logic [7:0] r;
        r = v & 8'h8F;
        if (!r[7] || !CAPTURE) r[0] = 1'b0;
        if (!CAPTURE) r[7] = 1'b0;
        return r;
    endfunction

    // ------------------------------------------------------------ RAM ports
    // A register write reaches word op_a[1:0] of row op_a[6:2]; every word
    // of the row gets the same data, the byte lanes pick the word.
    logic [6:0]  op_a;
    logic [3:0]  op_be;
    assign op_a = (st == S_REG2) ? op2_a : op1_a;
    assign op_be = (st == S_REG2) ? 4'b0011 : op1_be;
    // held: reg_rdata reads cr_q with reg_ack; S_LOAD: word cnt; from S_LOAD's
    // last clock to the entry's end word 1 (SAD/DAD: the refill and capture
    // address read it from cr_q, as no register access comes inside an entry),
    // except word 0 for the mixing (volume, divider, pan) from the clock
    // before S_MIX: S_CH (an inactive channel or the second pass mixes next)
    // and S_STORE; the next refill comes at least two clocks after S_CH
    assign cr_ra = (BUSY_RAM && (st == S_IDLE || st == S_BOUND)) ? {2'd0, 1'b0, r_ch} :   // the old word 0, on cr_q in S_REG
                   (st == S_REG || st == S_REG2) ? {rd_a[1:0], rd_a[6:2]} :
                   (st == S_LOAD && !cnt[2]) ? {2'd0 - cnt[1:0], ent} :   // words 0, 3, 2, 1
                   (st == S_CH || st == S_STORE || st == S_MIX) ? {2'd0, ent} : {2'd1, ent};
    logic        clearing;
    assign clearing = CLEAR_REGS && st == S_CLEAR;
    // BUSY_RAM: lane 3 of word 0 written back by the entry: key-on taken (S_CH), a one-shot's end (S_ITA); zeroed in S_CLEAR
    // (S_CH reads the same row in that clock; its word is not used: a start goes on to S_ITA or S_RETAG, no mixing)
    logic        kb_clr, kb_on, kb_end;
    assign kb_clr = BUSY_RAM && !CLEAR_REGS && st == S_CLEAR;
    assign kb_on  = BUSY_RAM && ch_start;
    assign kb_end = BUSY_RAM && st == S_ITA && f_t17 && f_fmt != 2'd3 && it_stop;
    wire         kb_ent = BUSY_RAM && (st == S_CH || st == S_ITA);
    assign cr_we = clearing || kb_clr || kb_on || kb_end || (st == S_REG2 && reg_we) || (st == S_REG && reg_we && op1_v);
`ifdef SND_KBROW_MUT
    assign cr_wa = clearing || kb_clr ? 7'(cnt) : kb_ent ? {2'd0, ent[4:1], ~ent[0]} : {op_a[1:0], op_a[6:2]};   // (mutant: the neighbor's row)
`else
    assign cr_wa = clearing || kb_clr ? 7'(cnt) : kb_ent ? {2'd0, ent} : {op_a[1:0], op_a[6:2]};
`endif
    assign cr_be = clearing ? 4'hF : kb_clr || kb_ent ? 4'h8 : op_be;
`ifdef SND_KBON_MUT
    assign cr_wx = !kb_clr && !kb_ent && reg_wdata[31] && (cr_qx || !cr_q[31]);      // (mutant: a write of 0 drops a key-on not yet taken)
`else
    assign cr_wx = !kb_clr && !kb_ent && (cr_qx || (reg_wdata[31] && !cr_q[31]));   // (S_REG: cr_q has the old word 0)
`endif
    assign cr_wd = clearing || kb_clr ? 32'd0 : kb_ent ? {st == S_CH, w0[30:24], 24'd0} : reg_wdata;   // SAD/DAD kept as written; the engine uses bits 26:2
    assign cb_we = capa_go || tap7;
    assign cb_be = tap7 ? 4'hF : cb_f8 ? 4'(4'b1 << f_pos[2:1]) : (f_pos[2] ? 4'b1100 : 4'b0011);   // (cbe with the registered format)
    // The capture sample and the unit's half of the address come from
    // registers (cb_d, cb_e0, #1061 ent[0] -> u_cb -0.188 ns): during a
    // capture entry ent, the format and both accumulators hold from S_LOAD
    // on (the mixing and the second pass run outside it), so the value a
    // clock before S_CAPA's write is the same (a simulation check below)
    logic [31:0] cb_d;
    logic        cb_e0, cb_f8;
    wire  [31:0] cb_dn = CAP_DS && st == S_CAP && ccnt[1] ? cb_q : (CAP_DS ? cap_f8 : ccnt[3]) ? {4{cap8}} : {cap_smp, cap_smp};
    // (CAP_DS: loaded in S_CAP and the tap only, and held over S_CAPA and S_CFL, whose reads take cb_q)
    always_ff @(posedge clk) if (ce) begin if (!CAP_DS || st == S_CAP || tap6) cb_d <= cb_dn; cb_e0 <= ent[0]; cb_f8 <= ccnt[3]; end
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (ce && !rst && capa_go && ((!CAP_DS && cb_d != cb_dn) || cb_e0 != ent[0] || cb_f8 != ccnt[3]))
        $error("sound: capture data or unit changed in the clock before its write");
`endif
    assign cb_wa = tap7 ? {1'b1, ent[1], 2'b00} : {1'b0, cb_e0, cslot};
    assign cb_wd = cb_d;
`ifdef CAP_TAP_MUT
    assign cb_ra = CAP_DS && st == S_LOAD ? {1'b1, 1'b0, 2'b00} : {1'b0, ent[0], cfl_k[1:0]};   // (mutant: both units take channel 0)
`else
    assign cb_ra = CAP_DS && st == S_LOAD ? {1'b1, ent[0], 2'b00} : {1'b0, ent[0], cfl_k[1:0]};
`endif
    // Run-time words need no clearing: a start sets every field before use.
    // The store writes every lane but the loop state's (4, 18, 19); the
    // header and the loop point write only those.
    logic        lsv_we, lsv_itc;
    assign lsv_itc = (st == S_ITC);
    assign lsv_we = (itb_go && act == A_HDR) || (lsv_itc && at_loop);
    // the loop state goes to the RAM a clock later, from registers (#743:
    // the FIFO RAM's output into u_run's write data missed by 0.032 ns at
    // ce = 1); its lanes are its own, and S_STORE comes two clocks later at
    // the earliest. The registers are w7's value and index: both loop-state
    // writes set them in the same clock to what is saved (the header: the
    // FIFO word and hdr_idx; S_ITC at the loop point: vnew and inew), and
    // nothing writes w7 in the clock after (S_ITB -> S_ITA/S_FILL/S_ITC,
    // S_ITC -> S_ITA/S_FILL)
    logic        lsv_q;
    always_ff @(posedge clk) if (ce) lsv_q <= lsv_we;
    assign rr_we = (st == S_STORE) || lsv_q;   // the main row in S_STORE, the loop row a clock after a save
`ifdef SND_ROOM_LSV_MUT
    assign rr_wa = {1'b0, ent};   // (mutant: the loop save into the main row)
`else
    assign rr_wa = {lsv_q, ent};
`endif
    assign rr_ra = {st != S_LOAD, ent};
    assign rr_wd = {w7[23:16], f_valc, w6, w5[39:26], w5[25:0], w4[31:0]};

    always_comb begin
        if (ch_start && f_fmt != 2'd3) ff_ra = {1'b0, ent[3:0], 3'd0};
        else if (st == S_RETAG) ff_ra = {1'b0, ent[3:0], cnt[2:0] + 3'(!ff_we)};
        else if (itb_go && (act == A_DECRD || act == A_DECSH)) ff_ra = {1'b1, f_idx};
        else ff_ra = {1'b0, ent[3:0], f_rp[4:2]};
    end

    // ------------------------------------------------------------ working-set field updates
    // Each field: one assignment from an encoded source choice.
    logic        ld;                    // S_LOAD: the rows arrive
    assign ld = (st == S_LOAD) && cnt == CW'(1);
    logic        ch_start;              // S_CH: melonDS SPUChannel::Start
    assign ch_start = (st == S_CH) && !inactive && e_keyon && !selpass;
    logic        ita_go;                // S_ITA takes a sample
    assign ita_go = (st == S_ITA) && f_t17;
    logic        cap_go;                // S_CAP: a started unit resets
    assign cap_go = CAPTURE && (st == S_CAP) && cap_start[ent[0]];

    // w4: timer, sample, loop index
    logic        tm_en;
    assign tm_en = (st == S_CH && !selpass) || (CAPTURE && st == S_CAP) || ita_go || capa_go;
    // Sources: a constant (0, or a PSG/noise level), the PCM read, the
    // ADPCM value: with the load, four inputs.
    typedef enum logic [1:0] { CS_HOLD, CS_CONST, CS_PCM, CS_ADP } cs_t;
    cs_t         cs_sel;
    logic        cs_zero;               // the constant is 0 (start, inactive, one-shot end)
    assign cs_zero = !(ita_go && f_fmt == 2'd3);
    // (the row keeps the last sample: an inactive channel stores nothing, and a held one-shot end leaves it alone)
    logic        snd_hold;
`ifdef SND_HOLD_MUT
    assign snd_hold = HOLD_DS != 0;                 // (mutant: held without the bit, and any stop)
`else
    // (PSG on channels 0-7 is no sound at all: nothing to hold)
    assign snd_hold = HOLD_DS != 0 && w0[15] && (HOLD_DS == 2 ? f_fmt != 2'd3 || ent[3] : it_stop && f_fmt != 2'd3);
`endif
    // TM 16: S_CH leaves the end test of a sample that may be held to the clock after (S_MIX's first: it reads w4's sample from
    // its second on, and an inactive entry is not stored)
    wire         hold_q = (TM & 16) != 0 && HOLD_DS == 1 && w0[15] && f_fmt != 2'd3 && !f_rep[0] && f_rep[1];
    logic        zl_q;
    always_ff @(posedge clk) if (ce) zl_q <= st == S_CH && inactive && hold_q;
    wire         ch_hold = (TM & 16) != 0 && HOLD_DS == 1 ? hold_q : snd_hold;
    always_comb begin
        cs_sel = CS_HOLD;
`ifdef SND_SELPASS_MUT
        if ((st == S_CH && (inactive ? !ch_hold : e_keyon && !selpass)) || ((TM & 16) != 0 && zl_q && !past_st) ||   // (mutant: a start during the step, after the entry: the
                                                                             // second pass puts the last play's sample out once more)
`else
        if ((st == S_CH && (inactive ? !ch_hold : e_keyon)) || ((TM & 16) != 0 && zl_q && !past_st) ||
`endif
            (ita_go && (f_fmt == 2'd3 || (it_stop && !snd_hold)))) cs_sel = CS_CONST;
        else if (itb_go && (act == A_READ8 || act == A_READ16)) cs_sel = CS_PCM;
        // (A_HOLD needs no write: past the end of a manual-repeat sample the
        // sample already equals the ADPCM value, as every path there decodes)
        else if (st == S_ITA && adp_upd) cs_sel = CS_ADP;
    end
    logic        psg_neg;               // PSG/noise sample is -0x7FFF
    assign psg_neg = noise_ch ? f_val[0] : !psg_hi;

    // w5: position
    // Sources: a constant (a start's -3 samples, PSG -1; or 0), the next
    // position, the loop start: with the load, four inputs.
    typedef enum logic [1:0] { PS_HOLD, PS_CONST, PS_POSN, PS_LSTART } ps_t;
    ps_t         ps_sel;
    logic [3:0]  ps_const;              // low bits of the constant (the rest are its sign)
    assign ps_const = !ch_start ? 4'h0 : (f_fmt == 2'd0) ? 4'hA : (f_fmt == 2'd1) ? 4'h4 :
                      (f_fmt == 2'd2) ? 4'hD : 4'hF;
    always_comb begin
        ps_sel = PS_HOLD;
        if (ch_start || cap_go || cap_end) ps_sel = PS_CONST;
        else if (capa_go) ps_sel = PS_POSN;
        else if (ita_go) begin
            if (f_fmt == 2'd3) ps_sel = noise_ch ? PS_HOLD : PS_POSN;
            else if (it_loop) ps_sel = PS_LSTART;
            else if (!sat) ps_sel = PS_POSN;
        end
    end

    // w6: word offset (refill offset, or a capture's write offset)
    logic        roff_zero, roff_sum;
    assign roff_zero = ch_start || cap_go;
    assign roff_sum = fill_go || cfl_go;

    always_ff @(posedge clk) if (ce) begin
        // register words (load only)
        // words 0, 3, 2 and 1 arrive in S_LOAD's clocks 1-4 (word 1 stays on cr_q)
        if (st == S_LOAD && cnt == CW'(1)) begin w0 <= cr_q; w0_k <= cr_qx; end
        if (st == S_LOAD && cnt == CW'(2)) w3 <= cr_q;
        if (st == S_LOAD && cnt == CW'(3)) w2 <= cr_q;
        if (st == S_LOAD && cnt == CW'(4)) tot <= tsum;   // loop start + length (+1 for an empty capture)

        // w4
        if (ld || tm_en) {w5[38], w4[15:0]} <= tm_sum;   // (the load: the row's, through u_tma)
        if (ld) w4[31:16] <= rr_q[31:16];
        else begin
            case (cs_sel)
                CS_CONST: w4[31:16] <= cs_zero ? 16'd0 : psg_neg ? 16'h8001 : 16'h7FFF;
                CS_PCM:  w4[31:16] <= fpcm;
                CS_ADP:  w4[31:16] <= f_valc;   // the sample follows the ADPCM value one cycle later
                default: ;
            endcase
        end

        // w5
        // the position: posi is the row's in the load (ps_sel is PS_HOLD in S_LOAD)
        case (ld ? PS_POSN : ps_sel)
            PS_CONST:  w5[25:0] <= {{22{ch_start}}, ps_const};
            PS_POSN:   w5[25:0] <= posi;
            PS_LSTART: w5[25:0] <= lstart;
            default: ;
        endcase
        if (ld) {w5[39], w5[37:26]} <= {rr_q[R_W5H + 13], rr_q[R_W5H +: 12]};
        else begin
            if (ch_start) w5[30:26] <= 5'd0;
            else if (itb_go) w5[30:26] <= rp_sum[4:0];
            if (ch_start) w5[33:31] <= 3'd0;
            else if (fill_go) w5[33:31] <= wp_sum[2:0];
            if (ch_start && f_fmt != 2'd3) w5[35:34] <= f_wlap + 2'd1;
            else if (itb_go && rp_sum[5]) w5[35:34] <= f_rlap + 2'd1;
            if ((ch_start && f_fmt != 2'd3) || (fill_go && wp_sum[3])) w5[37:36] <= f_wlap + 2'd1;
        end

        // w6
        // (w6[31:29], the ADPCM byte's nibble bits 2:0, start at 0, not from the
        // row: S_ITC reads them only after S_ITB has written them)
        if (ld) w6 <= {rr_q[R_W6 + 32 +: 8], 3'd0, rr_q[R_W6 +: 29]};
        else begin
            if (roff_zero) w6[21:0] <= 22'd0;
            else if (roff_sum) w6[21:0] <= roff_e + {19'b0, burst};
            if (ch_start) w6[28:22] <= 7'd0;
            else if (fill_go) w6[28:22] <= f_level + {2'b0, burst, 2'b0};
            else if (itb_go) w6[28:22] <= lev_new;
            if (itb_go && (act == A_LOOP || act == A_DECRD)) w6[36:29] <= fbyte;
            else if (itb_go && act == A_DECSH) w6[36:29] <= {4'd0, f_byte[7:4]};
        end

        // w7
        // the load (the main row) and the ADPCM loop restore (the loop row) both take w7 from rr_q
        if (ld) w7[23] <= rr_q[R_W7 + 23];
        if (ld || (itb_go && act == A_LOOP)) w7[22:0] <= rr_q[R_W7 +: 23];
        else begin
            // sources: the noise LFSR (0x7FFF at a start), the header, the
            // decoded value
            if (ch_start || (ita_go && f_fmt == 2'd3 && noise_ch))
                w7[15:0] <= ch_start ? 16'h7FFF : f_val[0] ? ({1'b0, f_val[15:1]} ^ 16'h6000) : {1'b0, f_val[15:1]};
            else if (itb_go && act == A_HDR) w7[15:0] <= ff_q[15:0];
            else if (st == S_ITC) w7[15:0] <= vnew;
            else if (c_late) w7[15:0] <= v_sat;
            if (itb_go && act == A_HDR) w7[22:16] <= hdr_idx;
            else if (st == S_ITC) w7[22:16] <= inew;
        end
    end

    // ------------------------------------------------------------ mixer
    // melonDS PanOutput: left products in S_MIX step 2, right in step 4.
    // Channels 1 and 3 can leave the mixer (SOUNDCNT 12/13). The output
    // select (SOUNDCNT 8-11) is a second pass after the captures: the
    // selected sides are cleared and channels 1 and 3 are mixed into them
    // again from their stored samples.
    logic signed [25:0] contrib;
    assign contrib = mul_p[35:10];
    assign cx = {{2{contrib[25]}}, contrib} | {12'd0, ent_neg && rnd15, 7'd0, ent_neg && rnd7, 7'd0};      // (the capture no longer rounds on this adder)
    logic [1:0]  lsel, rsel;
    // (no capture: the mixer goes straight out. A game's output select plays channels 1 and 3 back
    // from capture buffers that are never written here, so they stay out of the mix as well)
    assign lsel = CAPTURE ? soundcnt[9:8] : 2'd0;
    assign rsel = CAPTURE ? soundcnt[11:10] : 2'd0;
    logic        sel_go;                // S_BOUND after the captures: start the second pass
    assign sel_go = (st == S_BOUND) && !(reg_req && !reg_ack) && ent == (CAPTURE ? 5'd18 : 5'd16) && (lsel != 2'd0 || rsel != 2'd0);
    logic        mix_ex;                // channel 1/3 left out of the mixer
    assign mix_ex = (ent == 5'd1 && soundcnt[12]) || (ent == 5'd3 && soundcnt[13]);
    logic        mix_l, mix_r, acc_clr, mix_end;
    assign mix_l = (st == S_MIX) && cnt == CW'(2) && (selpass ? (ent[1] ? lsel[1] : lsel[0]) : !mix_ex);
    assign mix_r = (st == S_MIX) && cnt == CW'(4) && (selpass ? (ent[1] ? rsel[1] : rsel[0]) : !mix_ex);
    assign acc_clr = (st == S_IDLE) && !(reg_req && !reg_ack) && tick_pend;
    always_ff @(posedge clk) if (ce) begin
        if (acc_clr || (sel_go && lsel != 2'd0)) accl <= '0;
        else if (mix_l) accl <= acc_sum;
        if (acc_clr || (sel_go && rsel != 2'd0)) accr <= '0;
        else if (mix_r) accr <= acc_sum;
    end

    assign mix_end = cnt == (tapch ? CW'(7) : CW'(4));
    assign vp_b = cnt[1] ? pan8 : 8'd128 - (CAP_DS && cnt[2] ? 8'd0 : pan8);   // step 0: 128 - pan, step 2: pan
`ifdef SND_VPM_MUT
    assign vp = mul_p[20:1];                         // (mutant: the product's bits one off)
`else
    assign vp = mul_p[19:0];                         // vs x vp_b from the step before (< 2^19: vs <= 2048, vp_b <= 128)
`endif
    always_comb begin
        mul_a = '0; mul_b = '0;
        case (st)
            // vs*(128-pan), cs*that, vs*pan, cs*that; products one cycle later
            S_MIX: if (!cnt[0]) begin mul_a = {16'd0, vs}; mul_b = {12'd0, vp_b}; end      // steps 0, 2 (and 4): vp
                   else begin mul_a = {{12{f_cs[15]}}, f_cs}; mul_b = vp; end                 // steps 1, 3: cs x vp
            S_OUT: begin
                mul_a = cap_acc;                // left in step 0, right in step 1
                mul_b = {12'b0, (soundcnt[6:0] == 7'd127) ? 8'd128 : {1'b0, soundcnt[6:0]}};
            end
            default: ;
        endcase
    end

    // final output
    logic signed [20:0] mo;             // (side * master) >> 15
    assign mo = mul_p[35:15];
    logic signed [21:0] mob;
    // SOUNDBIAS is a DC level: the register reads back (the BIOS ramps it by reading it) but is not put out. The SDK
    // ramps it to 0 around sleep and then clears POWCNT2 bit 0: put out, that was two slides and two steps of 32,768
`ifdef SND_BIAS_OUT_MUT
    assign mob = {mo[20], mo} + {{6{!bias[9]}}, !bias[9], bias[8:0], 6'b0};   // (mutant: the bias put out)
`else
    assign mob = {mo[20], mo};
`endif
    logic [15:0] mclamp;
    logic        m_ovf;
    assign m_ovf = mob[21:15] != {7{mob[21]}};
    assign mclamp = m_ovf ? {mob[21], {15{!mob[21]}}} : mob[15:0];

    // ------------------------------------------------------------ engine sequence
    logic        ent_go;                // the entry steps on this clock
    logic [4:0]  ent_add;
    assign ent_go = sel_go || (st == S_BOUND && !(reg_req && !reg_ack) && e4 && !ent[1] && !ccnt[7]) ||
                    (st == S_STORE && e4) || (st == S_MIX && mix_end);

`ifdef SND_ROOM_ENT_MUT
    assign ent_add = sel_go ? (CAPTURE ? 5'd14 : 5'd17) : {3'b0, st == S_MIX && selpass, !(st == S_MIX && selpass)};   // (mutant: the second pass from channel 0)
`else
    assign ent_add = sel_go ? (CAPTURE ? 5'd15 : 5'd17) : {3'b0, st == S_MIX && selpass, !(st == S_MIX && selpass)};
`endif

    always_ff @(posedge clk) if (ce) begin
        reg_ack <= 1'b0;
        out_valid <= 1'b0;

        case (st)
            S_CLEAR: begin
`ifdef SND_CLRCNT_MUT
                if (cnt == CW'(CLEAR_REGS ? 7'h7F : 7'h1E)) st <= S_IDLE;   // (mutant: one clock early)
`else
                if (&cnt) st <= S_IDLE;
`endif
            end

            S_IDLE: begin
                if (reg_req && !reg_ack) begin
                    st <= S_REG;
                end else if (tick_pend) begin
                    tick_pend <= 1'b0;
                    win <= 1'b1;
                    st <= soundcnt[15] ? S_BOUND : S_OUT;
                end
            end

            // between entries: serve a pending register access first
            S_BOUND: begin
                if (reg_req && !reg_ack) begin
                    st <= S_REG;
                end else if (sel_go) begin
                    selpass <= 1'b1;
                end else if (ent == (CAPTURE ? 5'd18 : 5'd16) || (selpass && ent == 5'd5)) st <= S_OUT;
                else if (!(e4 && !ccnt[7])) st <= S_LOAD;   // (a stopped capture unit is skipped: ent_go)
            end

            // register access: writes go to the RAM in this state (and the
            // capture timer copy in S_REG2), RAM reads come back in S_REG2
            S_REG: begin
                if (!reg_we && rd_ram) st <= S_REG2;
                else begin
                    if (reg_we && r_glob) begin
                        case (reg_size)
                            2'd0: case (r_ga)
                                8'h00: soundcnt[7:0] <= {1'b0, reg_wdata[6:0]};
                                8'h01: soundcnt[15:8] <= reg_wdata[15:8] & 8'hBF;
                                8'h08: begin capcnt0 <= capset(reg_wdata[7:0]); if (reg_wdata[7] && !capcnt0[7]) cap_start[0] <= 1'b1; end
                                8'h09: begin capcnt1 <= capset(reg_wdata[15:8]); if (reg_wdata[15] && !capcnt1[7]) cap_start[1] <= 1'b1; end
                                default: ;
                            endcase
                            default: case (r_ga)
                                8'h00: soundcnt <= reg_wdata[15:0] & 16'hBF7F;
                                8'h04: bias <= reg_wdata[9:0];
                                8'h08: begin
                                    capcnt0 <= capset(reg_wdata[7:0]); if (reg_wdata[7] && !capcnt0[7]) cap_start[0] <= 1'b1;
                                    capcnt1 <= capset(reg_wdata[15:8]); if (reg_wdata[15] && !capcnt1[7]) cap_start[1] <= 1'b1;
                                end
                                default: ;
                            endcase
                        endcase
                    end
                    // SOUNDxCNT bit 31: busy 0 -> 1 requests a start
                    if (reg_we && cnt_hi) begin
                        busy[r_ch] <= reg_wdata[31];
                        if (reg_wdata[31] && !busy[r_ch]) keyon[r_ch] <= 1'b1;
                    end
                    if (reg_we && op2_v) st <= S_REG2;
                    else begin
                        reg_ack <= 1'b1;
`ifdef SND_WIN_MUT
                        st <= (win || tick_pend) ? S_BOUND : S_IDLE;   // (mutant: a pending tick taken for a step)
`else
                        st <= win ? S_BOUND : S_IDLE;
`endif
                    end
                end
            end

            S_REG2: begin
                reg_ack <= 1'b1;
                st <= win ? S_BOUND : S_IDLE;
            end


            // two cycles: address, then both rows
            // five cycles: the register words one per clock, the run row with word 0
            S_LOAD: begin
                if (cnt == CW'(4)) st <= e4 ? S_CAP : S_CH;
            end

            S_CH: begin
                fills <= 2'd2;
                if (inactive || selpass) st <= S_MIX;   // not stored: an inactive channel mixes 0
                else if (e_keyon) begin
                    keyon[ent[3:0]] <= 1'b0;
                    st <= (f_fmt == 2'd3) ? S_ITA : S_RETAG;   // PSG and noise read no FIFO
                end else st <= S_ITA;
            end

            // the channel's FIFO words become the old lap (tg_we when the fetcher is not writing)
            S_RETAG: if (!ff_we) begin
                if (cnt == CW'(7)) st <= S_FILL;
            end

            S_FILL: if (fill_go) begin
                if (fills != 2'd0) begin
                    fills <= fills - 2'd1;
                    if (fills == 2'd1) st <= S_ITA;
                end else st <= S_ITA;
            end

            S_ITA: begin
                act <= it_act;
                adp_upd <= 1'b0;
                if (!f_t17) st <= S_STORE;
                else if (f_fmt == 2'd3) st <= S_ITA;
                else if (it_stop) begin
                    busy[ent[3:0]] <= 1'b0;
                    st <= S_STORE;
                end else st <= S_ITB;
            end

            S_ITB: if (itb_go) begin
                if (act == A_LOOP) adp_upd <= 1'b1;
                st <= (act == A_DECRD || act == A_DECSH) ? S_ITC : need_fill ? S_FILL : S_ITA;
                dec_fill <= need_fill;
                fills <= 2'd0;
            end

            S_ITC: begin
                st <= dec_fill ? S_FILL : S_ITA;
                adp_upd <= 1'b1;
            end

            // capture unit (melonDS SPUCaptureUnit::Run)
            S_CAP: if (CAPTURE) begin
                if (cap_start[ent[0]]) cap_start[ent[0]] <= 1'b0;
                st <= S_CAPA;
            end

            S_CAPA: if (!CAPTURE) st <= S_IDLE; else if (!f_t17) st <= S_STORE;
            else begin
                cfl_k <= 3'd0; cfl_rdy <= 1'b0; cap_wrap <= past_end;
                cfl_n <= {1'b0, cslot} + 3'd1;
                if (cword && (cslot == 2'd3 || past_end)) st <= S_CFL;
                else if (past_end && ccnt[2]) begin
                    if (ent[0]) capcnt1[7] <= 1'b0; else capcnt0[7] <= 1'b0;
                    st <= S_STORE;
                end
            end

            // write the buffered capture words (melonDS SPUCaptureUnit::FIFO_FlushData)
            S_CFL: if (CAPTURE) begin
                cfl_rdy <= 1'b1;
                if (cfl_k == cfl_n) begin
                    st <= S_CAPA;
                    if (cap_wrap && ccnt[2]) begin
                        if (ent[0]) capcnt1[7] <= 1'b0; else capcnt0[7] <= 1'b0;
                        st <= S_STORE;
                    end
                end else if (cfl_go) begin
                    cfl_k <= cfl_k + 3'd1;
                    cfl_rdy <= 1'b0;
                end
            end

            S_STORE: begin
                st <= e4 ? S_BOUND : S_MIX;
            end

            S_MIX: begin
                if (mix_end) st <= S_BOUND;
            end

            // master volume, bias, clamp (melonDS SPU::Mix)
            S_OUT: begin
                if (cnt == CW'(2)) begin
                    out_valid <= 1'b1;
                    win <= 1'b0;
                    selpass <= 1'b0;
                    st <= S_IDLE;
                end
            end

            default: st <= S_IDLE;
        endcase

        // cnt: counts in S_CLEAR, S_LOAD, S_MIX, S_OUT and S_RETAG's free clocks, holds in S_RETAG behind a
        // fetcher write, and is 0 elsewhere. It is read only in those five states, each entered with it at 0 as
        // before (from S_BOUND, S_CH, S_STORE or S_IDLE; S_CLEAR from rst): one counter with a clear, in place of
        // the per-state assignments' 12:1 mux. (Where it differs from the old count, S_IDLE after S_OUT, S_REG,
        // S_FILL to S_CFL, nothing reads it.)
`ifdef SND_ROOM_CNT_MUT
        if (st == S_CLEAR || st == S_LOAD || st == S_MIX || st == S_OUT || st == S_RETAG) cnt <= cnt + 1'd1;   // (mutant: no hold behind a fetcher write)
`else
        if (st == S_CLEAR || st == S_LOAD || st == S_MIX || st == S_OUT || (st == S_RETAG && !ff_we)) cnt <= cnt + 1'd1;
`endif
        else if (st != S_RETAG) cnt <= '0;

        // the entry: 0 at a step's start (acc_clr), then one step on at each entry's end or a skipped capture
        // unit, two in the second pass (channels 1, 3, then 5 ends it), and from the end (18, or 16 without the
        // capture units) to channel 1 when the second pass starts (+15 / +17, mod 32): one adder and a clear
        if (acc_clr) ent <= 5'd0;
        else if (ent_go) ent <= ent + ent_add;

        late <= tick && (win || tick_pend);
        if (tick) begin
            tick_pend <= 1'b1;
            if (win || tick_pend) overrun <= 1'b1;
        end

        if (rst) begin
            st <= S_CLEAR; tick_pend <= 1'b0; overrun <= 1'b0; win <= 1'b0;
            soundcnt <= '0; bias <= '0; capcnt0 <= '0; capcnt1 <= '0; cap_start <= '0;
            busy <= '0; keyon <= '0; selpass <= 1'b0;
            ent <= '0; cnt <= '0;
        end
    end

`ifndef ALTERA_RESERVED_QIS
    // simulation: BUSY_RAM's bits are the flops', where they are used
    always_ff @(posedge clk) if (BUSY_RAM && ce && !rst) begin
        if (st == S_CH && {e_keyon, e_busy} !== {keyon[ent[3:0]], busy[ent[3:0]]})
            $error("sound: channel %0d key-on %b busy %b, the flops' %b %b", ent[3:0], e_keyon, e_busy, keyon[ent[3:0]], busy[ent[3:0]]);
        if (st == S_REG && {cr_qx, cr_q[31]} !== {keyon[r_ch], busy[r_ch]})
            $error("sound: register access to channel %0d: old key-on %b busy %b, the flops' %b %b", r_ch, cr_qx, cr_q[31], keyon[r_ch], busy[r_ch]);
        if (reg_ack && !reg_we && !r_glob && r_off[3:2] == 2'd0 && cr_q[31] !== busy[r_ch])
            $error("sound: SOUND%0dCNT read busy %b, the flop's %b", r_ch, cr_q[31], busy[r_ch]);
    end
`endif

    // (no reset: the outputs matter only with out_valid)
    always_ff @(posedge clk) if (ce) begin
        if (st == S_OUT && cnt == CW'(1)) out_l <= mclamp & {16{power}};
        if (st == S_OUT && cnt == CW'(2)) out_r <= mclamp & {16{power}};
    end
    assign out_pre = st == S_OUT && cnt == CW'(0);
    assign dac_l = {~out_l[15], out_l[14:6]};
    assign dac_r = {~out_r[15], out_r[14:6]};

    // ------------------------------------------------------------ fetcher
    // Serves the queue one entry at a time, from the queue RAM's output:
    // a refill burst, or one capture word.
    typedef enum logic [1:0] { F_IDLE, F_HEAD, F_RUN } fstate_t;
    fstate_t     fs;
    logic [3:0]  q_wp, q_rp;
    // words received; also the words issued: the parent (nds_top g_snd)
    // answers a read with its data (mem_rvalid = mem_ack && !mem_we) and acks
    // only a held request, so a read burst issues and receives in the same
    // clocks; a capture word's request ends with its pop, so it issues at 0;
    // a zero burst issues nothing (mem_req is 0, mem_addr unused)
    logic [2:0]  c_rcv;
    logic        h_we, h_zero;
    logic [31:0] h_data;
    logic [3:0]  h_ch;
    logic [2:0]  h_n, h_wp;
    logic [1:0]  h_lap;
    logic        q_tail;                // a capture's payload row is written (q_wp moves on then)
    logic [38:0] q_word;                // (no capture: bits 37:0, the play row)
    // The head's word address, a counter: loaded with the head row's address in F_HEAD (c_rcv <= 0 there) and
    // stepped with every received word (c_rcv's step), so it is the head's address + c_rcv in F_RUN, where
    // mem_req can be 1 (it was that sum, from a mux of the capture's latched address and the play row's)
    logic [24:0] a_cnt;
    generate if (CAPTURE) begin : g_qc
        logic        cap_tail;
        logic        h_row;             // F_RUN reads the payload row (a capture word)
        logic        play_zero;
        logic [2:0]  play_n;

        // Every enqueue keeps its original 16-slot FIFO position. A capture uses
        // both rows. S_CFL clears cfl_rdy when it queues a word, so the next
        // enabled edge has no enqueue and cb_q still holds that capture word;
        // q_wp steps on in that edge (cap_tail), not at the address row's, so
        // the payload row takes the slot from q_wp too (the fetcher reads
        // q_cnt and q_rp, not q_wp). A refill and a capture's address are row 0,
        // bit 38 set for the capture; its payload is row 1.
        always_ff @(posedge clk) if (ce) begin
            cap_tail <= cfl_go && !rst;
            if (fs == F_HEAD) h_row <= q_word[38];
        end
        assign q_tail = cap_tail;
        // F_IDLE reads row 0: in F_HEAD its address loads a_cnt, and a capture's bit 38 turns the read to the
        // payload row, which was written before F_HEAD even for an empty-queue push; a refill stays on row 0
        sound_ram #(.AW(5), .DW(39)) u_queue (
            .clk, .ce, .we(q_we || cap_tail),
            .wa({q_wa, cap_tail}),
            .wd(cap_tail ? {1'b1, 6'd0, cb_q} : {cfl_go, q_wd[37:0]}),
`ifdef SND_ROOM_QROW_MUT
            .ra({q_ra, fs == F_HEAD ? q_word[38] : 1'b0}), .q(q_word[38:0])   // (mutant: F_RUN back on row 0)
`else
            .ra({q_ra, fs == F_HEAD ? q_word[38] : fs == F_RUN && h_row}), .q(q_word[38:0])
`endif
        );
        assign h_we = q_word[38];
        assign h_data = q_word[31:0];
        assign {h_ch, play_zero, play_n, h_wp, h_lap} = {q_word[37:34], q_word[8:0]};
        assign h_zero = !h_we && play_zero;
        assign h_n = h_we ? 3'd1 : play_n;
    end else begin : g_qn
        sound_ram #(.AW(4), .DW(QW)) u_queue (
            .clk, .ce, .we(q_we), .wa(q_wa), .wd(q_wd), .ra(q_ra), .q(q_word[37:0])
        );
        assign q_word[38] = 1'b0;
        assign h_we = 1'b0, h_data = 32'd0;
        assign q_tail = 1'b0;
        assign {h_ch, h_zero, h_n, h_wp, h_lap} = {q_word[37:34], q_word[8:0]};
    end endgenerate

    assign q_wa = q_wp;
    assign q_ra = q_rp;
    assign q_wd = QW'({e4, cb_q, ent[3:0], faddr[24:0], faddr[25:12] == 14'd0 && !e4, burst, f_wp, f_wlap});

    logic [3:0] c_wsum;
    assign c_wsum = {1'b0, h_wp} + {1'b0, c_rcv};
    assign ff_wa = {h_ch, c_wsum[2:0]};
    assign ff_wd = h_zero ? 32'd0 : mem_rdata;
    assign ff_we = (fs == F_RUN) && !h_we && (h_zero || mem_rvalid);
    assign tg_we = ff_we || st == S_RETAG;
    assign tg_wa = ff_we ? ff_wa : {ent[3:0], cnt[2:0]};
    assign tg_wd = ff_we ? h_lap + {1'b0, c_wsum[3]} : f_wlap - 2'd1;

    assign mem_req = (fs == F_RUN) && !h_zero && c_rcv != h_n;
    assign mem_we = h_we;
`ifdef SND_ROOM_ACNT_MUT
    assign mem_addr = a_cnt + {24'b0, h_we};   // (mutant: a capture word one word on)
`else
    assign mem_addr = a_cnt;
`endif
    assign mem_wdata = h_data;
    assign q_pop = (fs == F_RUN) && (h_we ? mem_ack : ff_we && (c_rcv + 3'd1 == h_n));
    assign q_we = (fill_go && burst != 3'd0) || cfl_go;

    always_ff @(posedge clk) if (ce) begin
        case (fs)
            F_IDLE: if (q_cnt != 5'd0) fs <= F_HEAD;
            F_HEAD: begin                   // the queue RAM output follows q_rp
                c_rcv <= 3'd0;
                fs <= F_RUN;
            end
            F_RUN: begin
                if (ff_we) c_rcv <= c_rcv + 3'd1;
                if (q_pop) fs <= F_IDLE;
            end
            default: fs <= F_IDLE;
        endcase
`ifdef SND_QTAIL_MUT
        if (q_we) q_wp <= q_wp + 4'd1;   // (mutant: q_wp at the address row, as before, without cap_slot)
`else
        if ((fill_go && burst != 3'd0) || q_tail) q_wp <= q_wp + 4'd1;   // (q_we but a capture's address row)
`endif
        // a_cnt: the head row's address in F_HEAD, + 1 per received word: one sum, the load on its operand
        if (fs == F_HEAD || (fs == F_RUN && ff_we)) a_cnt <= (fs == F_HEAD ? q_word[33:9] : a_cnt) + {24'd0, fs != F_HEAD};
        if (q_pop) q_rp <= q_rp + 4'd1;
        q_cnt <= q_cnt + {4'b0, q_we} - {4'b0, q_pop};
        if (rst) begin
            fs <= F_IDLE; q_wp <= '0; q_rp <= '0; q_cnt <= '0;
        end
    end
endmodule
