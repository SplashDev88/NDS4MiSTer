// nds_disp's affine reference points (BG2/BG3 X/Y of both engines, stepped
// by PostDraw) in MLABs instead of 256 registers. Address {x, i, y}: engine,
// BG (2/3), coordinate. Entries {1, x, i, y} hold the sequencer's own copies
// (nds_disp's BGxRefInternal): written and read only through p_* and s_*,
// never by the CPU's port or queue. Behaves as the registers did, read and written in
// the same clock:
//   - reads (c_q at c_a: the CPU's merge and the reload copy; s_q at s_a:
//     the sequencer) give the value as it is now, before this edge's writes;
//   - the sequencer's write (p_we) and a CPU write (c_we) of the same
//     reference in one clock: the sequencer's wins (it came later in
//     nds_disp's always block) and the CPU's is lost;
//   - after reset every reference is 0 (cleared through the write port).
// One write port: a CPU write waits in a small queue (one entry per
// reference; a newer write replaces it) and goes in on a clock without a
// sequencer write. Reads take a queued value; a sequencer write of that
// reference drops it (its value already came from the queue). Two RAM copies
// give the two read ports. After reset the owner clears every entry through
// the write port (z_we, z_a; nds_disp: its u_pr clear, 32 clocks), and
// nothing may read or write an entry before its clear (nds_disp: the CPUs
// are in reset while nds_top's BIOS loader runs, thousands of clocks, and
// the sequencer starts at the first HBlank, 3,216 clocks in).
module nds_disp_refs #(
    parameter int QD = 4,               // queued CPU writes
    parameter bit FE = 1'b0,            // the CPU port's copy (mem_c) in M10K, read on the falling edge (RC3: 0, the chip is at 308 M10K)
    // FE_S: the sequencer's copy (mem_s) the same way. Off on the card (RC11): its read feeds the reference step's
    // adder into the copies' write data, a half-cycle path that failed #2436/#2438 (-0.94 ns, 63 endpoints from
    // mem_s; mem_c's own paths +0.06)
    parameter bit FE_S = FE,
    // W: the stored bits (28: the DS's BGxX/BGxY width; c_q and s_q then carry bit W-1's sign above it, the bits
    // nobody reads: gpu2d_bg takes [27:0]; aa-grind 2026-12-19)
    parameter int W = 32
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [2:0]  c_a,
    output logic [31:0] c_q,
    input  logic        c_we,
    input  logic [31:0] c_wd,
    input  logic [3:0]  s_a,
    output logic [31:0] s_q,
    input  logic        p_we,
    input  logic [3:0]  p_a,
    input  logic [31:0] p_wd,
    input  logic        z_we,           // clear entry z_a (after reset)
    input  logic [3:0]  z_a
);
    // FE = 1: the two copies in M10K, read on the falling edge (the Saturn core's FERAM): the words are out in the
    // clock's second half, as the MLABs' asynchronous reads give them, this clock's rising-edge write seen. c_a and
    // s_a must settle in the first half (nds_disp: register muxes and a 4-bit step), and c_q/s_q be used within
    // the second (s_q -> the PostDraw add -> p_wd: the batch fit's path to check)
    logic [W-1:0] mc_q, ms_q;
    logic [QD-1:0] qv = '0;
    logic [2:0]    qa [QD];
    logic [W-1:0]  qd [QD];

    // the value of reference a now
    function automatic logic [W-1:0] now(input logic [3:0] a, input logic [W-1:0] m);
        logic [W-1:0] r;
        r = m;
        for (int k = 0; k < QD; k++) if (qv[k] && {1'b0, qa[k]} == a) r = qd[k];
        return r;
    endfunction
    wire [W-1:0] c_n = now({1'b0, c_a}, mc_q);
    wire [W-1:0] s_n = now(s_a, ms_q);
    assign c_q = 32'($signed(c_n));
    assign s_q = 32'($signed(s_n));

    // the write port: the sequencer's write, else the oldest queued one
    logic          dr;                  // a queued write goes in now
    int            dk;
    always_comb begin
        dr = 1'b0; dk = 0;
        for (int k = QD - 1; k >= 0; k--) if (qv[k]) begin dr = !p_we; dk = k; end
    end
    wire        we = !rst && (z_we || p_we || dr);
    wire [3:0]  wa = z_we ? z_a : p_we ? p_a : {1'b0, qa[dk]};
    wire [W-1:0] wd = z_we ? W'(0) : p_we ? p_wd[W-1:0] : qd[dk];
    generate if (FE) begin : g_fe
        (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem_c [0:15];
        always_ff @(posedge clk) if (we) mem_c[wa] <= wd;
        always_ff @(negedge clk) mc_q <= mem_c[{1'b0, c_a}];
    end else begin : g_ml
        (* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem_c [0:15];
        always_ff @(posedge clk) if (we) mem_c[wa] <= wd;
        assign mc_q = mem_c[{1'b0, c_a}];
    end endgenerate
    generate if (FE_S) begin : g_fes
        (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem_s [0:15];
        always_ff @(posedge clk) if (we) mem_s[wa] <= wd;
        always_ff @(negedge clk) ms_q <= mem_s[s_a];
    end else begin : g_mls
        (* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem_s [0:15];
        always_ff @(posedge clk) if (we) mem_s[wa] <= wd;
        assign ms_q = mem_s[s_a];
    end endgenerate

    always_ff @(posedge clk) begin
        if (rst) begin
            qv <= '0;
        end else begin : upd
            logic done;
            if (dr) qv[dk] <= 1'b0;
            // the sequencer's write supersedes a queued write of its reference
            if (p_we) for (int k = 0; k < QD; k++) if ({1'b0, qa[k]} == p_a) qv[k] <= 1'b0;
            // a CPU write (lost to a sequencer write of the same reference):
            // replaces its reference's queued value, else takes a free entry
            done = !c_we || (p_we && p_a == {1'b0, c_a});
            for (int k = 0; k < QD; k++)
                if (!done && qv[k] && qa[k] == c_a && !(dr && dk == k)) begin
                    qd[k] <= c_wd[W-1:0]; done = 1'b1;
                end
            for (int k = 0; k < QD; k++)
                if (!done && (!qv[k] || (dr && dk == k))) begin
                    qv[k] <= 1'b1; qa[k] <= c_a; qd[k] <= c_wd[W-1:0]; done = 1'b1;
                end
`ifndef ALTERA_RESERVED_QIS
            if (!done) $display("nds_disp_refs: CPU write queue full (a write is lost)");
`endif
        end
    end
`ifndef ALTERA_RESERVED_QIS
    // the queue's depth relies on CPU writes (through the bus fabric) being
    // at least two clocks apart: a Q_POST burst blocks the port for eight
    logic c_we_q = 1'b0;
    always_ff @(posedge clk) begin
        c_we_q <= c_we && !rst;
        if (!rst && c_we && c_we_q) $display("nds_disp_refs: CPU writes in consecutive clocks");
    end
`endif
endmodule
