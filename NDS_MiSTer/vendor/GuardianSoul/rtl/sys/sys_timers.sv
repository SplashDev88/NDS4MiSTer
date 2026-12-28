// All eight timers (0x100..0x10F of both CPUs) on one engine and one RAM (study: "sequential peripherals"). Each entry is
// brought up to date when it is visited: the free-running slot, or at once for the CPU's read or write of it, so the
// CPU always sees the exact count. A visit adds the ticks since the last one (`gc` - last): F/1 all of them, F/64, F/256,
// F/1024 one if the free-running divider wrapped in them, a cascaded timer one if the timer below overflowed.
// IRQs and cascades come at the overflow tick (docs/timer-exact-plan.md): a visit that finds the next overflow within 16
// ticks arms the entry's target tick (`tg`, against the 4-bit tick count `gt`), or, for a cascaded timer at 0xFFFF, its
// chain to the timer below; the overflow fires there. The visit after it wraps the RAM entry as before (`fd`: already
// fired). An overflow a visit finds unfired still comes out at that visit, late (none on the bench: `miss`).
module sys_timers (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,
    input  logic [9:0]  dv,         // the free-running prescaler
    input  logic        acc,        // the CPU reads or writes a timer
    input  logic [2:0]  acc_i,      // which: {ARM7, timer}
    input  logic        we,
    input  logic [3:0]  be,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,      // {TMCNT_H, TMCNT_L counter}
    output logic [7:0]  irq         // overflow with IRQ enable, one pulse
);
    // the RAM word: counter, reload, {start, cascade, prescale}, last (40 bits: two MLAB LABs; the IRQ enable, the 41st,
    // in flip-flops `ie`, written and cleared with the word)
    localparam int W = 16 + 16 + 4 + 4;
    (* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem [0:7];
    logic [2:0] slot;
    wire  [3:0] gt = dv[3:0];       // ticks (the prescaler's: it steps on every tick); the RAM keeps them as `last`
    wire  [3:0] gc = gt;
    logic [7:0] c_p;                // the timer below has overflowed
    logic       rst_q;              // (the reset walks the RAM; a register of its own, the chip's reset comes from far)
    logic [3:0] tg [0:7];           // the armed overflow's tick
    logic [7:0] av, ch, fd;         // armed; chained to the timer below; fired, not yet wrapped
    logic [7:0] ie = 8'd0;          // the RAM word's IRQ enable (cn[3]); 0 at power-up as the MLAB
    // acc (nds_fabric io_tmr) is a register with !rst in it, so acc implies !rst_q (one reset net): rst_q is not in the
    // address select (RC11 #2451 1asR: rst_q -> i -> the RAM's read -> the update -> the write, -1.99 ns); checked below
    wire  [2:0] i = acc ? acc_i : slot;
    wire  [W-1:0] e = mem[i];
    wire  [15:0] ctr = e[15:0], reload = e[31:16];
    wire  [4:0]  cn  = {e[35], ie[i], e[34:32]};    // {start, irq enable, cascade, prescale}
    wire  [3:0]  last = e[39:36];
    wire  [3:0]  d = gc - last;
    // The low epoch is below its modulo difference iff the subtraction
    // wrapped. Compare the epochs in parallel with the elapsed ticks.
    wire         epoch_wrapped = gc < last;
    logic        wrapped;
    always_comb case (cn[1:0])
        2'd1:    wrapped = dv[5:4] == 2'd0 && epoch_wrapped;
        2'd2:    wrapped = dv[7:4] == 4'd0 && epoch_wrapped;
        default: wrapped = dv[9:4] == 6'd0 && epoch_wrapped;
    endcase
    wire  [3:0]  steps = !cn[4] ? 4'd0 : cn[2] ? 4'(c_p[i]) : cn[1:0] == 2'd0 ? d : 4'(wrapped);
    // A visit adds at most 15. Prepare the upper increments alongside
    // the nibble sums so the carry does not launch another wide add.
    wire  [4:0]  low_count = {1'b0, ctr[3:0]} + {1'b0, steps};
    wire  [4:0]  low_reload = {1'b0, reload[3:0]} + {1'b0, low_count[3:0]};
    wire         ovf = low_count[4] && &ctr[15:4];
    // one incrementer for the counter's and the reload's upper 12 bits (fog room): with ovf the upper count is all ones,
    // so the incremented value is reload's; without, a carry from the nibble means it is not all ones, so it is ctr's
`ifndef TMR_INC_MUT
    wire  [11:0] hi_inc = (&ctr[15:4] ? reload[15:4] : ctr[15:4]) + 12'd1;
`else   // mutant (simulation): the select one bit short, the counter's increment taken as the reload's at 0xFFEx
    wire  [11:0] hi_inc = (&ctr[15:5] ? reload[15:4] : ctr[15:4]) + 12'd1;
`endif
    wire  [11:0] hi_base = ovf ? reload[15:4] : ctr[15:4];
    wire  [15:0] upd = {(ovf ? low_reload[4] : low_count[4]) ? hi_inc : hi_base, ovf ? low_reload[3:0] : low_count[3:0]};
    wire         wr  = acc && we;
    wire         cwr = wr && be[2];
    wire  [15:0] n_rel = wr && be[1:0] == 2'b11 ? wdata[15:0] : reload;
    wire  [4:0]  n_cn  = cwr ? {wdata[23:22], wdata[18:16]} : cn;
    wire         start = cwr && !cn[4] && n_cn[4];
    wire  [15:0] nc = start ? n_rel : upd;
    assign rdata = {8'd0, cn[4:3], 3'd0, cn[2:0], upd};
    // The look-ahead runs a clock after the visit, from registers (s_*): the entry as written at the visit, the ticks to
    // its next overflow counted from the first tick edge at or after the visit (1 = it). F/1 steps on every tick; F/64..
    // on the tick where dv's low 6, 8, 10 bits wrap, so it overflows there from 0xFFFF; with the tick count `gt` dv's
    // low 4 bits, that is tick 15. Fires come from registers only. The entry is registered as written (nothing more on
    // the visit path); of dv, a register already, the registers keep its wraps for the prescales (s_dw: &dv[5:4],
    // &dv[7:4], &dv[9:4]) and its low 4 (s_gt).
    logic        s_v, s_wr, s_tk, s_f;
    logic [2:0]  s_k, s_dw;
    logic [3:0]  s_nc;                  // the counter's low 4 as written at the visit
    logic        s_hi;                  // its bits 15:4 all 1 (the look-ahead reads only that and the low 4)
    logic [4:0]  s_cn;
    logic [3:0]  s_gt;
    wire         ones = s_hi && &s_nc;                  // the counter is 0xFFFF
    logic        near;
    always_comb case (s_cn[1:0])
        2'd0:    near = s_hi;
        2'd1:    near = ones && s_dw[0];
        2'd2:    near = ones && s_dw[1];
        default: near = ones && s_dw[2];
    endcase
    wire  [3:0]  togo = ~(s_cn[1:0] == 2'd0 ? s_nc[3:0] : s_gt);   // ticks to go - 1
    wire         run  = s_v && s_cn[4];
    wire         arm  = run && !s_cn[2] && near;
    wire         due  = arm && togo == 4'd0;            // at the visit's tick edge, or this one after a non-tick visit
    // (at the visit's own tick edge, an earlier arm fired it; after a write there it fires here, one clock late: `wlate`)
    // When asleep, two or more non-tick visits can follow one another.
    // Keep an imminent overflow armed until the actual next tick. The
    // one-clock correction for a write on an elapsed tick still applies.
    wire         now  = due && (s_tk ? s_wr : tick);
    wire         link = run && s_cn[2] && ones;         // the next overflow below steps it over
    logic [7:0]  fire, sk, wv;      // sk: the entry the look-ahead is for; wv: written now (its arm no longer holds)
    logic        dn;                // the timer below fires
    always_comb begin
        sk = s_v ? 8'd1 << s_k : 8'd0;
        wv = wr && !rst_q ? 8'd1 << i : 8'd0;
        dn = 1'b0;
        for (int k = 0; k < 8; k++) begin
            if (k[1:0] == 2'd0) dn = 1'b0;
            if (wv[k])               fire[k] = 1'b0;
            else if (sk[k] && s_wr)  fire[k] = now || dn && link;
            else                     fire[k] = tick && av[k] && tg[k] == gt || sk[k] && now || dn && ch[k];
            dn = fire[k];
        end
    end
    wire         late = ovf && !fd[i] && !fire[i] && !rst_q;   // an overflow nothing armed (or fires now: a write's, late)
    always_ff @(posedge clk) begin
        rst_q <= rst;
        irq <= 8'd0;
        if (!acc || rst_q) slot <= slot + 3'd1;
        mem[i] <= rst_q ? '0 : {gc, n_cn[4], n_cn[2:0], n_rel, nc};
`ifdef TMR_IE_MUT
        ie[i] <= rst_q ? 1'b0 : n_cn[4];    // (mutant: the start bit stored)
`else
        ie[i] <= rst_q ? 1'b0 : n_cn[3];
`endif
        s_v <= !rst_q; s_k <= i; s_wr <= wr; s_nc <= nc[3:0];
`ifdef TMR_SHI_MUT
        s_hi <= &nc[15:5];                  // (mutant)
`else
        s_hi <= &nc[15:4];
`endif
        s_cn <= n_cn; s_tk <= tick; s_gt <= gt;
        s_dw <= {&dv[9:4], &dv[7:4], &dv[5:4]};
        s_f <= fire[i];
        if (rst_q) begin c_p <= 8'd0; av <= 8'd0; ch <= 8'd0; fd <= 8'd0; end
        else begin
            c_p[i] <= 1'b0; fd[i] <= 1'b0;
            if (late && i[1:0] != 2'd3) c_p[i + 3'd1] <= 1'b1;
            if (late && cn[3]) irq[i] <= 1'b1;  // (what was due before a write: the old enable)
            if (s_v && !s_f) begin               // (a fire since the visit: the next visit arms the next one)
                av[s_k] <= arm && !(due && (s_tk || tick)); ch[s_k] <= link; tg[s_k] <= s_cn[1:0] == 2'd0 ? s_gt + togo : 4'hF;
            end
            for (int k = 0; k < 8; k++) if (fire[k]) begin
                av[k] <= 1'b0; ch[k] <= 1'b0; fd[k] <= !(3'(k) == i && ovf);   // (this visit wraps it already)
                if (k[1:0] != 2'd3) c_p[k + 1] <= 1'b1;
                // the IRQ enable read from ie (aa-grind 2026-12-19, was a copy en[k] taken at the visit): a fire
                // outside the visit's next clock needs av or ch, loaded with that copy from the ie[k] the visit
                // wrote, which holds until k's next visit; on that visit's next clock sk[k] picked s_cn[3], equal
                // to the new ie[k] (both written on one edge); a fire then clears av / ch, and s_f skips the reload
`ifdef TMR_EN_MUT
                if (cn[3]) irq[k] <= 1'b1;          // (mutant: the visited entry's enable)
`else
                if (ie[k]) irq[k] <= 1'b1;
`endif
            end
        end
    end
    // synthesis translate_off
    logic [7:0] en_ref;             // the old copy, checked against ie at every fire
    always_ff @(posedge clk) begin
        if (!rst_q && s_v && !s_f) en_ref[s_k] <= s_cn[3];
        if (!rst_q) for (int k = 0; k < 8; k++)
            if (fire[k] && (sk[k] ? s_cn[3] : en_ref[k]) !== ie[k])
                $display("sys_timers: ERROR: timer %0d fires with IRQ enable %b, the visit's copy %b at %0t",
                         k, ie[k], sk[k] ? s_cn[3] : en_ref[k], $time);
    end
    int miss /*verilator public_flat*/ = 0;  // overflows that came out at a visit, late
    int wlate /*verilator public_flat*/ = 0; // fired a clock late: a write on the overflow's own tick edge
    wire wl = s_v && s_wr && s_tk && due;    // (by the look-ahead, or by the next visit when a write suppresses that)
    always_ff @(posedge clk) begin
        if (late && !wl) miss <= miss + 1;
        if (wl) wlate <= wlate + 1;
    end
    always_ff @(posedge clk)
        if (acc && rst_q) $display("sys_timers: ERROR: a timer access during the reset walk at %0t", $time);
    // synthesis translate_on
endmodule
