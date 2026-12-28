// ARM9 divider and square root (0x280..0x2BF), after melonDS NDS::DivDone,
// StartDiv, SqrtDone and StartSqrt.
//
// Busy times: each unit commits when its iteration ends (relaxed, plan-next
// 18, playability first; no game evidence for the exact deadline): a write
// at clk n is done for reads from n + 35 (DIV 32/32) or n + 67 (64/32, 64/64),
// SQRT n + 11 (32-bit) or n + 19 (64-bit), one or two more when the divider
// writes the results RAM then. melonDS's (and before this, the core's) are
// DIV 18 / 34 and SQRT 13 system cycles (n + 36 / 68 / 26, one less for an
// odd n); core-vs-ds F7 was melonDS's numbers, not DS-measured. DS-visible
// difference: busy clears 0-1 clk early (DIV) or 6-15 clks (3-7.5 system
// cycles, SQRT), so a game that reads a root before melonDS's deadline
// without polling sees it already. Results
// and the busy bit still change together; until then reads return the old
// results, as in melonDS. (`tick` is unused now.)
//
// The divider is restoring, one bit per clk on one 65-bit adder: a setup
// cycle (|N| on the adder), 32 or 64 iterations (divisor sign folded into
// add/subtract), then the results are committed (D_WAIT, one clk). Quotient and remainder are
// kept as magnitudes with a sign and negated when read, by one 32-bit
// incrementer on the read path (the high word adds the low word's
// all-zero carry, a flag kept at the commit).
//
// The results live in a RAM of two banks (u_res, 64-bit words {kind, bank}):
// a unit writes its next result into the bank not being read, and the commit
// only flips that unit's bank bit, so results still change together with the
// busy bit. The quotient is written in the last iteration (from the adder's
// last bit), the remainder in the D_WAIT cycle, the root in the first S_WAIT
// cycle the divider leaves free (the root commits there). Reads take the RAM's output register: the
// result word comes back the cycle after the read (res_q), with its sign,
// carry and cleared flags sampled at the read edge. DIV takes 1 + 32 + 1 = 34
// clks, or 1 + 64 + 1 = 66. The square root does two bit steps per clk
// (S_PRE, 8 or 16 clks, S_WAIT), non-restoring.
// Divide by zero and the overflow cases fall out of the datapath as melonDS
// writes them; only 32-bit INT_MIN / -1 needs a flag (melonDS leaves the
// remainder unchanged there). A write in the last busy cycle restarts the
// unit without committing, as a write cancels melonDS's pending event.
//
// Writes follow melonDS's handlers: DIVCNT/SQRTCNT take 16- and 32-bit
// writes, the operands only 32-bit writes; each restarts its unit.
//
// SQRT_PARAM lives in an M10K (u_par), not in flip-flops: the root reads its next nibble from it, written 32 bits
// and read 4 (sys_ram_w32r4, no nibble select after the RAM); it starts one clock after its start (S_PRE), so the
// first read sees a parameter written at the start. Like the RAM, the parameter keeps its value through rst (power-on 0).
// The dividend and divisor share two M10Ks: setup consumes the dividend and
// all iterations consume the divisor.
module sys_math #(
    parameter bit PUMP = 0              // u_res double-pumped on clk2 (sys_ram64p)
) (
    input  logic        clk,
    input  logic        clk2,
    input  logic        rst,
    input  logic        tick,
    input  logic        we,
    input  logic [3:0]  be,
    input  logic [3:0]  wa,         // word index from 0x280
    input  logic [31:0] wdata,
    input  logic [3:0]  ra,
    output logic [31:0] rdata,      // control bits; the results come on res_q
    output logic [31:0] res_q,      // the result word read the cycle before
    output logic        late        // (was: a result missed its deadline; no deadline now, always 0)
);
    logic [15:0] divcnt, sqrtcnt;
    logic        quot_neg, remr_neg;    // the committed results' signs (magnitudes in u_res)
    logic        quot_z, remr_z;        // their low words are 0 (the high word's negation carry)
    logic        bq, br, bs;            // the committed bank of quotient, remainder, root
    logic        cq, cr, cs;            // cleared by rst: reads 0 until the next commit

    wire cnt16 = be[1:0] == 2'b11;
    wire w32   = be == 4'hF;
    wire div_start  = we && ((wa == 4'd0 && cnt16) || (wa[3:2] == 2'b01 && w32));
    wire sqrt_start = we && ((wa == 4'd12 && cnt16) || (wa[3:1] == 3'b111 && w32));

    // ---- divider
    typedef enum logic [1:0] {D_IDLE, D_SETUP, D_ITER, D_WAIT} dstate_t;
    dstate_t     dst;
    // the iterations left after this one (dit - 1 of the count it replaces: 31 or 63 at D_SETUP, D_ITER's last at 0);
    // read only in D_ITER
    logic [5:0]  dim;
    logic [63:0] wr_, wq;
    logic        rneg, qz;
    // the operand patterns the divider asks about, from the write (one word compare, not one per use):
    // NUM low word 0x80000000, DEN low word 0xFFFFFFFF, DEN's words 0
    logic        n_min, d_m1, d_zl, d_zh;
    wire         w_z31 = wdata[30:0] == 31'd0;
    wire         w_o31 = &wdata[30:0];

    wire         m0  = divcnt[1:0] == 2'd0;
    wire         m2  = divcnt[1:0] == 2'd2;
    wire         w32e = we && be == 4'hF && !rst;   // (as the old registers: no write during rst)
    wire         d_fin = dst == D_WAIT && !div_start;
    // 32-bit INT_MIN / -1 keeps the remainder: read at D_WAIT from the flags themselves (m0, n_min, d_m1 change only
    // with a write that restarts the divider, and D_WAIT commits nothing in a restart's clock)
`ifdef SYS_MATH_KREM_MUT
    wire         keep_rem = n_min && d_m1;                  // (mutant: the 64-bit modes too)
`else
    wire         keep_rem = m0 && n_min && d_m1;
`endif
    // ... and DEN = 0 (DIVCNT bit 14) likewise from d_zl and d_zh, which only a write to DEN changes
`ifdef SYS_MATH_DEN0_MUT
    wire         den0 = d_zl;                               // (mutant: the low word's flag alone)
`else
    wire         den0 = d_zl && d_zh;
`endif

    // Each half uses word 0 for NUM, word 1 for DEN and word 2 for zero.
    // A start pre-reads NUM for setup. Setup selects DEN for the first step.
    // A write to NUM is forwarded for just that setup cycle.
    wire write_lo = w32e && wa[3:2] == 2'b01 && !wa[0];
    wire write_hi = w32e && wa[3:2] == 2'b01 && wa[0];
    logic [1:0] num_valid, num_fwd;
    logic [31:0] data_lo, data_hi;
    wire [1:0] lo_addr = div_start ? (num_valid[0] ? 2'd0 : 2'd2) : (d_zl ? 2'd2 : 2'd1);
    wire [1:0] hi_addr = div_start ? (num_valid[1] ? 2'd0 : 2'd2) : (d_zh ? 2'd2 : 2'd1);
    sys_ram #(.W(32), .AW(2)) u_op_lo (.clk, .we(write_lo), .waddr({1'b0, wa[1]}), .wdata,
        .raddr(lo_addr), .rdata(data_lo));
    sys_ram #(.W(32), .AW(2)) u_op_hi (.clk, .we(write_hi), .waddr({1'b0, wa[1]}), .wdata,
        .raddr(hi_addr), .rdata(data_hi));
    always_ff @(posedge clk) begin
        num_fwd <= {!wa[1] && write_hi, !wa[1] && write_lo};
        if (rst) begin
            num_valid <= '0;
        end else begin
            if (write_lo && !wa[1]) num_valid[0] <= 1'b1;
            if (write_hi && !wa[1]) num_valid[1] <= 1'b1;
        end
    end
    // the NUM write's word in the clock after it (num_fwd): nds_fabric holds io_wdata in S_WAIT, where nds_io acks
    // D_SYS, so it is still wdata (sim check below)
`ifdef SYS_MATH_NUM_FWD_MUT
    wire [31:0] op_lo = data_lo;
`else
    wire [31:0] op_lo = num_fwd[0] ? wdata : data_lo;
`endif
    wire [31:0] op_hi = num_fwd[1] ? wdata : data_hi;
`ifndef SYNTHESIS
    // synthesis translate_off
    logic [31:0] write_s;
    always_ff @(posedge clk) begin
        write_s <= wdata;
        if (!rst && num_fwd != 2'd0 && wdata != write_s)
            $error("sys_math: the NUM write's data changed in the clock after it (%h -> %h)", write_s, wdata);
    end
    // synthesis translate_on
`endif
    // DEN's sign, from the RAM's DEN word: past setup (D_ITER, D_WAIT) the halves read word d_zl/d_zh ? 2 : 1, the
    // DEN word or (DEN half 0) the zero word, and every DEN or DIVCNT write restarts the divider, so DEN and the mode
    // hold for the run. Setup reads NUM, so the quotient's sign is taken at D_WAIT (rneg ^ dneg), not at setup
`ifdef SYS_MATH_QSGN_MUT
    wire dneg = op_lo[31];                                  // (mutant: the low word's sign in every mode)
`else
    wire dneg = m2 ? op_hi[31] : op_lo[31];
`endif

    // the one 65-bit adder: |N| (setup), R' -/+ D (iterate)
    // 32-bit mode keeps |N| in the low half and takes its dividend bits from
    // bit 31; the quotient's low 32 bits end up in wq[31:0]
    wire  [64:0] rp = {wr_, m0 ? wq[31] : wq[63]};
    wire d_iter = dst == D_ITER;
    wire extend_low = d_iter ? !m2 : m0;
    wire [63:0] op = {extend_low ? {32{op_lo[31]}} : op_hi, op_lo};
    wire flip = d_iter ? !dneg : op[63];
    // The start edge clears wr_ before D_SETUP. The dividend bit still
    // belongs to the previous calculation until setup has consumed N.
    wire [64:0] a_op = {wr_, d_iter && rp[0]};
    wire [64:0] b_op = {d_iter && dneg, op} ^ {65{flip}};
    wire [64:0] sum = a_op + b_op + 65'(flip);
    wire [63:0] absn = sum[63:0];
    wire        ge   = !sum[64];

    // ---- square root
    typedef enum logic [1:0] {S_IDLE, S_ITER, S_WAIT, S_PRE} sstate_t;
    sstate_t     sst;
    logic [3:0]  sit;               // index of the next parameter nibble
    // Before each consumed step Q <= 2^31-1 and -(2Q+1) <= R <= 2Q.
    // The next remainder fits signed 34 bits; intermediate sums wrap modulo 2^34.
    logic [33:0] srem;              // partial remainder, signed
    logic [31:0] sacc;
    // (the divider's quotient and remainder writes take the RAM first: s_free)
    wire         s_free = !(dst == D_ITER && dim == 6'd0) && dst != D_WAIT;
`ifdef SQRT_FIN_MUT
    wire         s_fin = sst == S_ITER && sit == 4'd0 && !sqrt_start;   // busy clears before the root is written
`else
    wire         s_fin = sst == S_WAIT && s_free && !sqrt_start;
`endif
    // SQRT_PARAM's two words, read a nibble at a time ({word, nibble}): the read is the next cycle's nibble, sit in
    // S_PRE and sit - 1 in S_ITER (sit_n, also S_ITER's next sit), so the RAM's output is the nibble an S_ITER cycle
    // takes (a start's read is not used: S_PRE follows)
    logic [3:0]  nib;
    wire  [3:0]  sit_n = sst == S_ITER ? sit - 4'd1 : sit;
    sys_ram_w32r4 #(.AW(1)) u_par (.clk, .we(w32e && wa[3:1] == 3'b111), .waddr(wa[0]), .wdata,
`ifdef SYS_MATH_NIB_MUT
        .raddr(sit),                                              // (mutant: S_ITER reads its own nibble again)
`else
        .raddr(sit_n),
`endif
        .rdata(nib));

    // Non-restoring square root. Keep the full 34-bit 4Q+1 / 4Q+3
    // trial term: truncating it to 32 bits rounds some 64-bit roots up.
    // For example sqrt(0x4000000000000001) must be 0x80000000.
    function automatic logic [33:0] sq_step(input logic [33:0] r, input logic [31:0] q,
                                            input logic [1:0] pair);
        logic [33:0] op;
        op = r[33] ? {q, 2'b11} : ~{q, 2'b01};
        return {r[31:0], pair} + op + 34'(!r[33]);
    endfunction
    logic [33:0] r1, r2;
    logic [31:0] q1, q2;
    // PUMP: one step a clk2 edge, on one sq_step: the nibble's high pair at
    // the middle edge, its low pair at the next clk edge, so srem/sacc hold
    // at every clk edge what the two chained steps give (sqrt_start clears
    // them at the clk edge, as below)
    logic        sq_tg = 1'b0, sq_tq = 1'b0;
    wire         sq_mid = sq_tg != sq_tq;
    always_comb begin
        r1 = sq_step(srem, sacc, PUMP && !sq_mid ? nib[1:0] : nib[3:2]); q1 = {sacc[30:0], !r1[33]};
        r2 = sq_step(r1, q1, nib[1:0]);    q2 = {q1[30:0], !r2[33]};
    end
    generate if (PUMP) begin : g_sqp
        always_ff @(posedge clk) sq_tg <= ~sq_tg;
        always_ff @(posedge clk2) begin
            sq_tq <= sq_tg;
            if (!sq_mid && !rst && sqrt_start) begin srem <= '0; sacc <= '0; end
            else if (sst == S_ITER && !rst) begin srem <= r1; sacc <= q1; end
        end
    end else begin : g_sq1
        always_ff @(posedge clk)
            if (!rst && sqrt_start) begin srem <= '0; sacc <= '0; end
            else if (!rst && sst == S_ITER) begin srem <= r2; sacc <= q2; end
    end endgenerate

    always_ff @(posedge clk) begin
        late <= 1'b0;
        if (rst) begin
            divcnt <= '0; sqrtcnt <= '0;
            n_min <= 1'b0; d_m1 <= 1'b0; d_zl <= 1'b1; d_zh <= 1'b1;
            dst <= D_IDLE; quot_neg <= 1'b0; remr_neg <= 1'b0; sst <= S_IDLE;
            cq <= 1'b1; cr <= 1'b1; cs <= 1'b1;
        end else begin
            // Start may abandon an iteration or an uncommitted result.
            if (div_start) wr_ <= '0;
            else if (d_iter) wr_ <= ge ? sum[63:0] : rp[63:0];
            // divider
            case (dst)
                D_SETUP: begin
                    wq  <= absn;
                    dim <= m0 ? 6'd31 : 6'd63;
                    rneg <= op[63];
                    qz <= 1'b1;
                    dst <= D_ITER;
                end
                D_ITER: begin
                    wq  <= {wq[62:0], ge};
                    dim <= dim - 6'd1;
                    // the quotient's low word is 0: none of the last 32 bits was set
`ifdef SYS_MATH_DIM_MUT
                    if (!dim[4]) qz <= qz && !ge;                   // (mutant: the last 16 bits only)
`else
                    if (!dim[5]) qz <= qz && !ge;
`endif
                    if (dim == 6'd0) dst <= D_WAIT;
                end
                D_WAIT: if (d_fin) begin
                    bq <= !bq; cq <= 1'b0; quot_neg <= rneg ^ dneg; quot_z <= qz;
                    if (!keep_rem) begin br <= !br; cr <= 1'b0; remr_neg <= rneg; remr_z <= wr_[31:0] == 32'd0; end
                    divcnt[15:14] <= {1'b0, den0};
                    dst <= D_IDLE;
                end
                default: ;
            endcase
            // square root
            case (sst)
                S_PRE: sst <= S_ITER;
                S_ITER: begin
                    sit <= sit_n;                   // sit - 1
                    if (sit == 4'd0) sst <= S_WAIT;
                end
                default: ;
            endcase
            if (s_fin) begin
                bs <= !bs; cs <= 1'b0; sqrtcnt[15] <= 1'b0; sst <= S_IDLE;
            end

            // register writes (a write restarts its unit)
            if (we) begin
                if (wa == 4'd0 && cnt16) divcnt <= wdata[15:0] | 16'h8000;
                if (w32) case (wa)
                    4'd4:  n_min <= wdata[31] && w_z31;
                    4'd6:  begin d_m1 <= wdata[31] && w_o31; d_zl <= !wdata[31] && w_z31; end
                    4'd7:  d_zh <= !wdata[31] && w_z31;
                    default: ;
                endcase
                if (wa[3:2] == 2'b01 && w32) divcnt[15] <= 1'b1;
                if (wa == 4'd12 && cnt16) sqrtcnt <= wdata[15:0] | 16'h8000;
                if (wa[3:1] == 3'b111 && w32) sqrtcnt[15] <= 1'b1;
            end
            if (div_start) dst <= D_SETUP;
            if (sqrt_start) begin
                sst  <= S_PRE;
                sit  <= (wa == 4'd12 ? wdata[0] : sqrtcnt[0]) ? 4'd15 : 4'd7;
            end
        end
    end

    // ---- the results RAM: word {kind, bank}, kind 0 quotient, 1 remainder, 2 root
    logic        rwe;
    logic [2:0]  rwa;
    logic [63:0] rwd, rq;
    wire  [63:0] qn = {wq[62:0], ge};   // the quotient after this iteration
    always_comb begin
        rwe = 1'b1; rwa = '0; rwd = '0;
        if (dst == D_ITER && dim == 6'd0) begin rwa = {2'd0, !bq}; rwd = {m0 ? 32'd0 : qn[63:32], qn[31:0]}; end
        else if (dst == D_WAIT)           begin rwa = {2'd1, !br}; rwd = wr_; end
        else if (sst == S_WAIT)           begin rwa = {2'd2, !bs}; rwd = {32'd0, sacc}; end
        else rwe = 1'b0;
    end
    wire         rk_r = ra[3:2] == 2'b10 && ra[1];
    wire         rk_s = ra[3:2] != 2'b10;
    generate if (PUMP) begin : g_resp
        // (the read half known at the read: the result word's half, both lanes)
        logic [31:0] rq32;
        sys_ram64w #(.AW(3)) u_res (.clk, .clk2, .we(rwe), .waddr(rwa), .wdata(rwd),
            .raddr({rk_s, rk_r, rk_s ? bs : rk_r ? br : bq}), .rhi(!rk_s && ra[0]), .rdata(rq32));
        assign rq = {rq32, rq32};
    end else begin : g_res
        sys_ram #(.W(64), .AW(3)) u_res (.clk, .we(rwe), .waddr(rwa), .wdata(rwd),
            .raddr({rk_s, rk_r, rk_s ? bs : rk_r ? br : bq}), .rdata(rq));
    end endgenerate

    // quotient and remainder words, negated here when their sign is set
    logic hi_q, neg_q, inc_q, clr_q;
    always_ff @(posedge clk) begin
        hi_q  <= !rk_s && ra[0];
        neg_q <= !rk_s && (rk_r ? remr_neg : quot_neg);
        inc_q <= !ra[0] || (rk_r ? remr_z : quot_z);
        clr_q <= rk_s ? cs : rk_r ? cr : cq;
    end
    wire [31:0] x = hi_q ? rq[63:32] : rq[31:0];
    assign res_q = clr_q ? 32'd0 : (x ^ {32{neg_q}}) + 32'(neg_q && inc_q);

    // the control bits; the operands read back from nds_sys's shadow copy
    always_comb begin
        unique case (ra)
            4'd0:  rdata = {16'd0, divcnt[15:14], 12'd0, divcnt[1:0]};   // the rest: shadow
            4'd12: rdata = {16'd0, sqrtcnt[15], 14'd0, sqrtcnt[0]};
            default: rdata = '0;
        endcase
    end
endmodule

// The same unit, clock for clock, with 96 registers less (nds_sys MA1): the dividend comes out of a RAM and the quotient goes into one a bit a
// clock, so the divider's one 64-bit register is the partial remainder, and that sits in the cells of its adder. Seven M10K instead of five.
//
// A write at clk n starts it: D_SETUP (n + 1), D_ITER (31 or 63 clks), D_FIX, D_WAIT (n + 34 or n + 66: the commit, as before), D_ONE.
//  - The dividend's magnitude has its top bit 0 (INT_MIN's is counted from ~N, below), so the top quotient bit is only 1 for a divisor of 0:
//    D_SETUP writes it, and the clk that saves ends in D_FIX.
//  - Non-restoring: r <- 2r + bit -+ |D|, subtracting where r >= 0, so -|D| <= r < |D| and a quotient bit is the new r's sign, inverted.
//  - A negative N divides |N| - 1 = ~N, whose bits need no carry. Then |N| = Q|D| + (R + 1): R + 1 is the remainder, and -(R + 1) = ~R is
//    what a read returns. Only where R + 1 = |D| the quotient is one more and the remainder 0 ("one"): D_FIX makes r negative (r - |D| where
//    r >= 0), D_WAIT writes R = r + |D|, and D_ONE tests r + 1 >= 0, with 1 (or -(-1)) for the divisor. A read in D_ONE, the first that sees the
//    results, takes the test's result as it comes.
//  - A quotient read is (Q ^ sign) + carry: -Q = ~Q + 1, -(Q + 1) = ~Q, Q + 1. The low word's carry out is known from its bits (eq).
//  - The divisor's sign extension, zero (after a reset) and the 1 are words of the divisor's RAMs.
//  - Every RAM that a read does not want reads a row of zeros, so the read path is an OR in front of one 32-bit adder; without re it gives 0.
module sys_math1 (
    input  logic        clk,
    input  logic        rst,
    input  logic        we,
    input  logic [3:0]  be,
    input  logic [3:0]  wa,         // word index from 0x280
    input  logic [31:0] wdata,
    input  logic [3:0]  ra,
    input  logic        re,         // ra is read, and it is a result word (8 to 11, 13)
    output logic [31:0] rdata,      // control bits; the results come on res_q
    output logic [31:0] res_q       // the result word read the cycle before, or 0
);
    wire cnt16 = be[1:0] == 2'b11;
    wire w32   = be == 4'hF;
    wire div_start  = we && ((wa == 4'd0 && cnt16) || (wa[3:2] == 2'b01 && w32));
    wire sqrt_start = we && ((wa == 4'd12 && cnt16) || (wa[3:1] == 3'b111 && w32));
    wire w32e = we && w32 && !rst;

    // ---- the operands' flags, from their writes
    logic [15:0] divcnt, sqrtcnt;
    logic        n_vl, n_vh, n_sl, n_sh;        // NUM's words: written since the reset (else 0); sign
    logic        d_zl, d_zh, d_sl, d_sh;        // DEN's words: 0; sign
    logic        n_min, d_m1;                   // NUM low word 0x80000000, DEN low word 0xFFFFFFFF
    wire         w_z31 = wdata[30:0] == 31'd0;
    wire         w_o31 = &wdata[30:0];
    always_ff @(posedge clk)
        if (rst) begin
            n_vl <= 1'b0; n_vh <= 1'b0; n_sl <= 1'b0; n_sh <= 1'b0; d_zl <= 1'b1; d_zh <= 1'b1; d_sl <= 1'b0; d_sh <= 1'b0; n_min <= 1'b0; d_m1 <= 1'b0;
        end else if (we && w32) case (wa)
            4'd4: begin n_vl <= 1'b1; n_sl <= wdata[31]; n_min <= wdata[31] && w_z31; end
            4'd5: begin n_vh <= 1'b1; n_sh <= wdata[31]; end
            4'd6: begin d_sl <= wdata[31]; d_zl <= !wdata[31] && w_z31; d_m1 <= wdata[31] && w_o31; end
            4'd7: begin d_sh <= wdata[31]; d_zh <= !wdata[31] && w_z31; end
            default: ;
        endcase
    wire         m0   = divcnt[1:0] == 2'd0;
    wire         m2   = divcnt[1:0] == 2'd2;
    wire         neg  = m0 ? n_sl : n_sh;       // N < 0
    wire         dneg = m2 ? d_sh : d_sl;       // D < 0
    wire         sgq  = neg ^ dneg;
    // 32-bit INT_MIN / -1 keeps the remainder (melonDS)
    wire         keep_rem = m0 && n_min && d_m1;

    // ---- divider
    typedef enum logic [2:0] {D_IDLE, D_SETUP, D_ITER, D_FIX, D_WAIT, D_ONE} dstate_t;
    dstate_t     dst;
    wire         it    = dst == D_ITER;
    wire         d_fin = dst == D_WAIT && !div_start;
    // the bit in the adder, {word, bit}; NUM's RAM is read for the next one
    logic        ih;
    logic [4:0]  il;
    wire  [5:0]  ic = {dst == D_SETUP ? !m0 : ih, il};
    wire  [5:0]  ix = ic - 6'd1;
    logic        nbit;
    sys_ram_mix #(.WW(32), .WR(1), .AB(6)) u_num (.clk, .we(w32e && wa[3:1] == 3'b010), .waddr(wa[0]), .wdata, .raddr(ix), .rdata(nbit));
    wire         nb = ((ih ? n_vh : n_vl) && nbit) ^ neg;
    // the divisor's halves. Low: 0 the 1, 1 DEN, 2 zero, 3 ones; high: 1 DEN, 2 zero, 3 ones
    // (ones written out: Quartus Standard gives a parameter '1 as the one bit 1, simulators as all ones. #4440's divisions by a negative number
    // were wrong for it, with it every projection matrix, and the Pocket showed no 3D)
    logic [31:0] den_l, den_h;
    wire  [1:0]  dl_a = dst == D_WAIT ? {2{dneg}} : {d_zl, !d_zl};
    wire  [1:0]  dh_a = dst == D_WAIT ? {1'b1, dneg} : m2 ? {d_zh, !d_zh} : {1'b1, d_sl};
    sys_ram4i #(.I0(32'd1), .I3(32'hFFFF_FFFF)) u_den_l (.clk, .we(w32e && wa == 4'd6), .waddr(2'd1), .wdata, .raddr(dl_a), .rdata(den_l));
    sys_ram4i #(.I3(32'hFFFF_FFFF))             u_den_h (.clk, .we(w32e && wa == 4'd7), .waddr(2'd1), .wdata, .raddr(dh_a), .rdata(den_h));
    logic [63:0] r;                             // the partial remainder, signed
    logic        flip;                          // the divisor's word is subtracted: r >= 0 and D >= 0, or r < 0 and D < 0
    wire  [63:0] ra_op = it ? {r[62:0], nb} : r;
    wire  [63:0] rb_op = {den_h, den_l} ^ {64{flip}};
    wire  [63:0] sum   = ra_op + rb_op + 64'(flip);
    wire         r_en  = it || dst == D_FIX && !r[63];
    always_ff @(posedge clk) begin
        if (div_start) r <= '0;
        else if (r_en) r <= sum;
        flip <= (r_en ? sum[63] : r[63]) == dneg;
    end
    // the quotient's bits; the top one is 1 for a divisor of 0
    wire         q    = !sum[63];
`ifdef SYS_MATH1_TOP_MUT
    wire         q_d  = q;                                  // (mutant: a divisor of 0 not looked at)
`else
    wire         q_d  = dst == D_SETUP ? d_zl && (d_zh || !m2) : q;
`endif
    logic        eq;                            // the low word's bits so far (without the top one of a 32-bit quotient) are all the sign's opposite
    always_ff @(posedge clk) eq <= it ? ih || eq && q != sgq : dst == D_SETUP || eq;
    // D_ONE: the remainder is |D|
`ifdef SYS_MATH1_ONE_MUT
    wire         one  = 1'b0;                               // (mutant: never)
`else
    wire         one  = dst == D_ONE && neg && r[63] && !sum[63];
`endif

    always_ff @(posedge clk) begin
        if (div_start) il <= 5'd31;
        else if (it || dst == D_SETUP) {ih, il} <= ix;
        if (rst) dst <= D_IDLE;
        else if (div_start) dst <= D_SETUP;
        else case (dst)
            D_SETUP: dst <= D_ITER;
            D_ITER:  if (ic == 6'd0) dst <= D_FIX;
            D_FIX:   dst <= D_WAIT;
            D_WAIT:  dst <= D_ONE;
            default: dst <= D_IDLE;
        endcase
    end

    // ---- square root (sys_math's own)
    typedef enum logic [1:0] {S_IDLE, S_ITER, S_WAIT, S_PRE} sstate_t;
    sstate_t     sst;
    logic [3:0]  sit;                           // index of the next parameter nibble
    logic [33:0] srem;                          // partial remainder, signed
    logic [31:0] sacc;
    // (the root waits for the two clks in which the divider's results went to the RAM of sys_math)
`ifdef SYS_MATH1_SFREE_MUT
    wire         s_free = dst != D_WAIT;                    // (mutant: for the remainder's alone)
`else
    wire         s_free = dst != D_FIX && dst != D_WAIT;
`endif
    wire         s_fin = sst == S_WAIT && s_free && !sqrt_start;
    logic [3:0]  nib;
    wire  [3:0]  sit_n = sst == S_ITER ? sit - 4'd1 : sit;
    sys_ram_w32r4 #(.AW(1)) u_par (.clk, .we(w32e && wa[3:1] == 3'b111), .waddr(wa[0]), .wdata, .raddr(sit_n), .rdata(nib));
    function automatic logic [33:0] sq_step(input logic [33:0] rr, input logic [31:0] qq, input logic [1:0] pair);
        logic [33:0] op;
        op = rr[33] ? {qq, 2'b11} : ~{qq, 2'b01};
        return {rr[31:0], pair} + op + 34'(!rr[33]);
    endfunction
    wire  [33:0] r1 = sq_step(srem, sacc, nib[3:2]);
    wire  [31:0] q1 = {sacc[30:0], !r1[33]};
    wire  [33:0] r2 = sq_step(r1, q1, nib[1:0]);
    always_ff @(posedge clk)
        if (sqrt_start) begin srem <= '0; sacc <= '0; end
        else if (sst == S_ITER) begin srem <= r2; sacc <= {q1[30:0], !r2[33]}; end

    // ---- the committed results: which bank, whether 0, and what the read adds
    logic        bq, br, bs, cq, cr, cs;        // bank and "reads 0" of the quotient, the remainder, the root
    logic        q_neg, q_m0, q_eq, q_one, r_neg;
    always_ff @(posedge clk) begin
        if (rst) begin
            divcnt <= '0; sqrtcnt <= '0; sst <= S_IDLE; cq <= 1'b1; cr <= 1'b1; cs <= 1'b1;
        end else begin
            if (d_fin) begin
                bq <= !bq; cq <= 1'b0; q_neg <= sgq; q_m0 <= m0; q_eq <= eq && (sgq || !m0);
                if (!keep_rem) begin br <= !br; cr <= 1'b0; r_neg <= neg; end
                divcnt[15:14] <= {1'b0, d_zl && d_zh};
            end
            if (dst == D_ONE) begin
                q_one <= one;
`ifdef SYS_MATH1_KEEP_MUT
                if (one) cr <= 1'b1;                        // (mutant: the kept remainder too)
`else
                if (one && !keep_rem) cr <= 1'b1;
`endif
            end
            case (sst)
                S_PRE: sst <= S_ITER;
                S_ITER: begin sit <= sit_n; if (sit == 4'd0) sst <= S_WAIT; end
                default: ;
            endcase
            if (s_fin) begin bs <= !bs; cs <= 1'b0; sqrtcnt[15] <= 1'b0; sst <= S_IDLE; end
            if (we) begin
                if (wa == 4'd0 && cnt16) divcnt <= wdata[15:0] | 16'h8000;
                if (wa[3:2] == 2'b01 && w32) divcnt[15] <= 1'b1;
                if (wa == 4'd12 && cnt16) sqrtcnt <= wdata[15:0] | 16'h8000;
                if (wa[3:1] == 3'b111 && w32) sqrtcnt[15] <= 1'b1;
            end
            if (sqrt_start) begin sst <= S_PRE; sit <= (wa == 4'd12 ? wdata[0] : sqrtcnt[0]) ? 4'd15 : 4'd7; end
        end
    end

    // ---- the results' RAMs: the quotient's bits; {root, bank} words and the remainder's low half; its high half
    wire         rq = re && ra[3:2] == 2'b10 && !ra[1];
    wire         rr = re && ra[3:2] == 2'b10 && ra[1];
    wire         rs = re && ra[3:2] != 2'b10;
    logic [31:0] qw, lw, hw;
    sys_ram_mix #(.WW(1), .WR(32), .AB(8)) u_quo (.clk, .we(it || dst == D_SETUP), .waddr({1'b0, !bq, ic}), .wdata(q_d),
        .raddr({!(rq && !(ra[0] && q_m0)), bq, rq && ra[0]}), .rdata(qw));      // (without a read no RAM's address follows ra)
    sys_ram #(.W(32), .AW(3)) u_res_l (.clk, .we(dst == D_WAIT || sst == S_WAIT), .waddr(dst == D_WAIT ? {2'b00, !br} : {2'b01, !bs}),
        .wdata(dst == D_WAIT ? sum[31:0] : sacc), .raddr({!(rs || rr && !ra[0]), rs, rs ? bs : br}), .rdata(lw));
    sys_ram #(.W(32), .AW(2)) u_res_h (.clk, .we(dst == D_WAIT), .waddr({1'b0, !br}), .wdata(sum[63:32]), .raddr({!(rr && ra[0]), br}), .rdata(hw));

    // the read's adder: P the words, U the two on the first operand inverted, H the high half inverted, Z nothing
    typedef enum logic [1:0] {R_Z, R_P, R_U, R_H} rsel_t;
    rsel_t       sel;
    logic        cin;
`ifdef SYS_MATH1_BYP_MUT
    wire         q1n = q_one, r0n = cr;                     // (mutant: a read in D_ONE sees the last division's)
`else
    wire         q1n = dst == D_ONE ? one : q_one;
    wire         r0n = cr || one && !keep_rem;
`endif
    wire         c_lo = q_neg ^ q1n;
    always_ff @(posedge clk) begin
        sel <= !(rq && !cq || rr && !r0n || rs && !cs) ? R_Z : rr && ra[0] && r_neg ? R_H : rq && q_neg || rr && r_neg ? R_U : R_P;
        cin <= rq && !cq && c_lo && (!ra[0] || q_eq);
    end
    wire  [31:0] o1 = sel == R_P ? qw | lw : sel == R_U ? ~(qw | lw) : 32'd0;
    wire  [31:0] o2 = sel == R_P ? hw : sel == R_H ? ~hw : 32'd0;
    assign res_q = o1 + o2 + 32'(cin);

    // the control bits; the operands read back from nds_sys's shadow copy
    always_comb begin
        unique case (ra)
            4'd0:  rdata = {16'd0, divcnt[15:14], 12'd0, divcnt[1:0]};   // the rest: shadow
            4'd12: rdata = {16'd0, sqrtcnt[15], 14'd0, sqrtcnt[0]};
            default: rdata = '0;
        endcase
    end
endmodule
