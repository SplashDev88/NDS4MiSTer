// SPDX-License-Identifier: MIT
// The DS core's SDRAM bus (docs/phase2-integration.md, "Memory-system merge"
// M1): nds_sdram_mc on clk_mem behind one fixed-priority arbiter, with one
// crossing per client. Clients keep their contracts:
//   nds_sdram_xport  a clk_sys client with nds_x2b's contract (s_req held
//                    until a one-clock s_ack, s_quad a QW-word read; the
//                    read's words follow on s_rvalid, at up to one per clk_sys)
//   nds_sdram_bport  a clk_bus client with nds_sdram's contract (c_valid held
//                    until a one-clock c_ready; a quad read's 4 words on
//                    r_valid, one per clk_bus)
// clk_sys = 2 x clk_bus, clk_mem = 3 x clk_bus, one PLL with aligned edges:
// each request crosses as a held bundle and a toggle (the closest edge pair
// is 4.97 ns, timed). Read words come back through a small dual-clock FIFO
// per client, or (SHARED = 1) through nds_sdram_words, one FIFO per read
// clock shared by its clients: the arbiter returns one access's words at a
// time and in order, and every client takes each word as it arrives, so a
// FIFO of {client, word} demultiplexed on the read side delivers the same
// words on the same cycles (fit #314: the five per-client FIFOs were five
// M10K).
`default_nettype none

// ---------------------------------------------------------------- arbiter
// Ports 0..N-1, lower index first. A port's request (m_*, clk_mem) is held
// until m_take; its read words come back on w_valid[port] in order.
// HURRY: a port whose m_hurry is set (its client is near a display
// deadline) goes before every port but 0, and a write chain in progress
// ends early for it as for port 0.
module nds_sdram_bus #(parameter integer N = 6,
    parameter integer OPEN = 0,          // nds_sdram_mc OPEN: reads leave their rows open
    parameter integer OUT_REG = 0,       // nds_sdram_mc OUT_REG: a register stage before the pins
    parameter integer HURRY = 0,
    parameter integer WRAP = 0,          // ports (a bit each) whose reads wrap within their 8-word group (nds_sdram_mc c_wrap: a block read from its needed word)
    parameter integer OB_M10K = 1,       // nds_sdram_mc OB_M10K: the open rows in an M10K (read at g_rb's next bank)
    // WREG (SD_RLAT bit 2): 0 hands the controller's registered read word (r_valid, r_data) to the word FIFOs at once,
    // tagged with its owner (own, written when the read was taken, long before its words), one clk_mem sooner; 1 a
    // register here as before
    parameter integer WREG = 1,
    // RV: port RV's waiting flag is a register, m_valid & ~m_take a clock late:
    // its request is seen one clk_mem later, its take at once (RC8p4 #2314:
    // m_take[6] / x_rg take_t -> g_rb -0.511 ns); -1: none
    parameter integer RV = -1,
    // W0 (timing only, same clock; core_top_ds TSP_2D bit 4): port 0's waiting flag m_valid & ~m_take from a register whose
    // next value is known a clock ahead (m_nx0: that port's next m_valid). #4403: x_vrd take_t -> wait_p -> mc a, -0.043 ns
    parameter integer W0 = 0,
    // WX (timing only, same clock; core_top_ds SDB_WX): the same for these ports (a bit each, neither 0 nor RV): their flags from registers whose
    // next value m_nx tells. With the ports m_hotw can name (1 and 3), what holds a hot chain back is a register for each of them, not
    // m_valid & ~m_take (#4429: m_take[3], bp_cache req_s -> hot_w -> mc cgo -> mc a, ba, q_*, -0.533 ns, 25 endpoints)
    parameter integer WX = 0,
    // HOT (nds_sdram_mc HOT): bw_hot lets the write chain go before waiting ports, unless the video port (0) or one in m_hotw waits
    parameter integer HOT = 0,
    // BMAP, AHEAD: nds_sdram_mc's
    parameter integer BMAP = 0, parameter integer AHEAD = 0,
    parameter integer RT_LFSR = 0) (          // nds_sdram_mc's
    input  wire [N-1:0]      m_hurry,       // HURRY: the port's client is near its deadline (clk_mem, synchronised)
    input  wire [N-1:0]      m_cut,         // HURRY: ... and a waiting request of it ends a write chain early
    input  wire [N-1:0]      m_first,       // HURRY: a hurried port here goes before the other hurried ports
    input  wire [N-1:0]      m_hotw,        // HOT: a waiting request of these ports goes before the next chain although bw_hot is set (port 0 always)
    input  wire              clk,           // clk_mem
    input  wire              init,
    output wire              ready,
    input  wire              cart_chip,      // port 0 only, held alongside its address
    input  wire [N-1:0]      m_valid,
    input  wire              m_nx0,         // W0: port 0's m_valid on the next edge (nds_sdram_xport m_nx)
    input  wire [N-1:0]      m_nx,          // WX: ... these ports' (nds_sdram_xport's and nds_sdram_bport's m_nx)
    input  wire [N-1:0]      m_we,
    input  wire [N*24-1:0]   m_addr,
    input  wire [N*4-1:0]    m_n,
    input  wire [N*32-1:0]   m_wdata,
    input  wire [N*4-1:0]    m_be,
    output reg  [N-1:0]      m_take = 0,
    output wire [N-1:0]      w_valid,
    output wire [31:0]       w_data,
    // the controller's write chain and pins
    output wire              ref_late,      // (diagnostics) nds_sdram_mc ref_owed > 1
    input  wire              bw_hot,       // HOT: the chain goes first (clk_mem, synchronised)
    input  wire              bw_valid,
    input  wire [23:0]       bw_addr,
    input  wire [31:0]       bw_data,
    input  wire [1:0]        bw_he,         // the word's halves to write {high, low} (VRAM halfword posts)
    output wire              bw_read,
    inout  wire [15:0]       SDRAM_DQ,
    output wire [12:0]       SDRAM_A,
    output wire [1:0]        SDRAM_BA,
    output wire              SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK
);
    // RV: v_q(t+1) = wait(t) and not taken at t: it never runs ahead of m_valid
    // (m_valid falls only on a take, which clears it the same edge as m_take)
    reg  v_q = 0, w0_q = 0;
    reg  [N-1:0] wx_q = 0;
    wire [N-1:0] wait_c = m_valid & ~m_take;
    wire [N-1:0] wait_p;
    genvar wi;
    generate for (wi = 0; wi < N; wi = wi + 1) begin : g_wp
        if (wi == RV) begin : g_r
            assign wait_p[wi] = v_q;
        end else if (W0 != 0 && wi == 0) begin : g_0
            assign wait_p[wi] = w0_q;
        end else if (((WX >> wi) & 1) != 0) begin : g_x
            assign wait_p[wi] = wx_q[wi];
        end else begin : g_c
            assign wait_p[wi] = wait_c[wi];
        end
    end endgenerate
    wire [N-1:0] hot = HURRY != 0 ? wait_p & (m_hurry | N'(1)) : {N{1'b0}};   // port 0 or a hurried port waits
    // the ports a hot chain waits for. The card's words (port 1) and the save's reads for the Pocket (port 3) come at the Pocket's pace,
    // which nothing holds: with only port 0 here, a chain FIFO kept full (WF_HOT, the raster ahead over empty lines) stopped them for longer
    // than their 64 and 240 words last
`ifdef SDBUS_HOTW_MUT
    wire hot_w = wait_p[0];                                     // (mutant: port 0 alone, as before)
`else
    wire hot_w = |(wait_p & (m_hotw | N'(1)));
`endif
    localparam integer IW = $clog2(N);
    // the grant: one port held until the controller has taken its request
    reg g_v = 0;
    reg g_chip = 0;
    reg [N-1:0] g_sel = N'(1);
    // the granted port's number: g_sel encoded, not a register beside it (the read owners and RV's take test read it)
    reg [IW-1:0] g;
    // The first transfer may now use port zero, already selected at
    // power-up. Evaluate its owner even before g_sel first changes.
    always_comb begin
        g = '0;
        for (integer i = 0; i < N; i = i + 1)
`ifdef SDBUS_G_MUT
            g = g | ({IW{g_sel[i]}} & IW'(i == 3 ? 1 : i));    // deliberate bug: port 3's reads owned by port 1
`else
            g = g | ({IW{g_sel[i]}} & IW'(i));
`endif
    end
    // the granted port's bank and row ({bank, row} = addr[22:8]), copied at
    // the grant: the port holds its request until taken, so this is
    // m_addr[g]'s while g_v (checked below); the controller's ACTIVE takes
    // them from here instead of through the port mux
    reg [14:0] g_rb = 0;
    function automatic [14:0] rbm(input [14:0] w); rbm = BMAP != 0 ? {w[1:0], w[14:13], w[12:2]} : w; endfunction   // {bank, row} of addr[22:8]
    // the granted port's bank/row through a one-hot AND-OR, not the encoded pick's indexed mux: the same port (the
    // lowest-numbered of the first hot tier with one: hot & m_first, then hot, then waiting), one select level less
    // (every chip fit #2393-#2402: hz2_s / hzr_s / v_q / m_take -> pick -> g_rb, -0.01..-0.18 ns at 100 MHz)
    wire [N-1:0] p_hf = hot & m_first;
    wire [N-1:0] p_c  = p_hf != 0 ? p_hf : hot != 0 ? hot : wait_p;
`ifdef SDBUS_PK_MUT
    wire [N-1:0] p_k  = p_c & ~(p_c << 1);
`else
    wire [N-1:0] p_k  = p_c & ~(p_c - 1'b1);
`endif
    reg  [14:0] g_rb_n;
    reg [IW-1:0] pick;
    // (p_c is one of wait_p's tiers, none of them empty unless wait_p is: p_c != 0 iff a port waits)
`ifdef SDBUS_ANY_MUT
    wire any = |wait_p[N-1:1];   // deliberate bug: port 0 alone is not seen
`else
    wire any = |wait_p;
`endif
    reg [8:0] col;
    reg [3:0] c_n, c_be;
    reg [31:0] c_data;
    wire c_we = |(g_sel & m_we);
    wire c_wrap = |(g_sel & N'(WRAP));
    always @* begin
        g_rb_n = 15'd0;
        pick = '0;
        col = '0;
        c_n = '0;
        c_be = '0;
        c_data = '0;
        for (integer i = 0; i < N; i = i + 1) begin
            g_rb_n = g_rb_n | ({15{p_k[i]}} & rbm(m_addr[i*24+8 +: 15]));
            pick = pick | ({IW{p_k[i]}} & IW'(i));
            col = col | ({9{g_sel[i]}} & {m_addr[i*24+23], m_addr[i*24 +: 8]});
            c_n = c_n | ({4{g_sel[i]}} & m_n[i*4 +: 4]);
            c_be = c_be | ({4{g_sel[i]}} & m_be[i*4 +: 4]);
            c_data = c_data | ({32{g_sel[i]}} & m_wdata[i*32 +: 32]);
        end
    end
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk)
        if (!g_v && any && g_rb_n !== rbm(m_addr[pick*24+8 +: 15]))
            $display("nds_sdram_bus: ERROR: one-hot bank/row %h is not the pick's (port %0d) %h", g_rb_n, pick, m_addr[pick*24+8 +: 15]);
`endif
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk)
        if (g_v && g_rb !== rbm(m_addr[g*24+8 +: 15]))
            $display("nds_sdram_bus: ERROR: the grant's bank/row copy %h is not port %0d's %h", g_rb, g, m_addr[g*24+8 +: 15]);
`endif
    wire c_ready, r_valid, r_last;
    wire [31:0] r_data;
    // g_rb's D (the always block below), for the controller's open-row RAM read (OB_M10K)
    wire [14:0] g_rb_d = !c_ready && !g_v && any ? g_rb_n : g_rb;
    nds_sdram_mc #(.OPEN(OPEN), .OUT_REG(OUT_REG), .OB_M10K(OB_M10K), .HOT(HOT), .BMAP(BMAP), .AHEAD(AHEAD), .RT_LFSR(RT_LFSR)) mc (.clk, .init, .ready, .bw_hot(bw_hot && !hot_w),
        .c_valid(g_v && !c_ready), .c_hurry(wait_p[0] || (HURRY != 0 && (wait_p & m_hurry & m_cut) != 0)),
        .c_we, .c_chip(g_chip), .c_wrap, .c_addr({col[8], g_rb, col[7:0]}), .c_rb(g_rb), .c_rb_nx(g_rb_d[14:13]), .c_n,
        .c_wdata(c_data), .c_be, .c_ready,
        .r_valid, .r_data, .r_last, .bw_valid, .bw_addr, .bw_data, .bw_he, .bw_read, .ref_late,
        .SDRAM_DQ, .SDRAM_A, .SDRAM_BA, .SDRAM_DQML, .SDRAM_DQMH, .SDRAM_nCS, .SDRAM_nWE, .SDRAM_nRAS, .SDRAM_nCAS,
        .SDRAM_CKE, .SDRAM_CLK);
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk) if (W0 != 0 && w0_q !== wait_c[0]) $error("nds_sdram_bus W0: port 0's waiting flag %b, m_valid & ~m_take is %b", w0_q, wait_c[0]);
`endif
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk) if (((wx_q ^ wait_c) & N'(WX)) != 0) $error("nds_sdram_bus WX: the waiting flags %b, m_valid & ~m_take is %b", wx_q, wait_c & N'(WX));
`endif
    // owners of the reads in flight, in order (the controller serves one
    // access at a time, so at most two are outstanding)
    reg [$clog2(N)-1:0] own [0:3];
    reg [1:0] own_r = 0, own_w = 0;
    reg [N-1:0] w_valid_q = 0;
    reg [31:0] w_data_q = 0;
    wire [N-1:0] w_valid_c = r_valid ? N'(1) << own[own_r] : {N{1'b0}};
`ifdef SDBUS_WREG_MUT
    assign w_valid = WREG != 0 ? w_valid_q : w_valid_c;     // (mutant: the word a clock late, its valid not)
    assign w_data  = w_data_q;
`else
    assign w_valid = WREG != 0 ? w_valid_q : w_valid_c;
    assign w_data  = WREG != 0 ? w_data_q : r_data;
`endif
`ifndef ALTERA_RESERVED_QIS
    // WREG 0 (and the words FIFOs' one-flop pointer) rely on read words at most one per two clk_mem
    reg r_prev = 0;
    always @(posedge clk) begin
        r_prev <= r_valid;
        if (r_valid && r_prev) $display("nds_sdram_bus: ERROR: read words on two clk_mem edges in a row at %0t", $time);
    end
`endif
    always @(posedge clk) begin
        m_take <= 0; w_valid_q <= 0;
        if (RV >= 0) v_q <= !init && wait_c[RV >= 0 ? RV : 0] && !(c_ready && g == RV);
`ifdef SDBUS_W0_MUT
        w0_q <= W0 != 0 && m_nx0;                               // (mutant: still waiting in the take's clock)
`else
        w0_q <= W0 != 0 && m_nx0 && !(c_ready && g_sel[0]);      // (m_take[0] on the next edge)
`endif
`ifdef SDBUS_WXT_MUT
        wx_q <= N'(WX) & m_nx;                                  // (mutant: still waiting in the take's clock)
`elsif SDBUS_WXL_MUT
        wx_q <= N'(WX) & wait_c & ~({N{c_ready}} & g_sel);       // (mutant: a new request seen a clock late)
`elsif SDBUS_WX3_MUT
        wx_q <= N'(WX) & m_nx & ~(N'(c_ready) << g & N'('hF7));  // (mutant: port 3 alone still waiting in the take's clock)
`else
        wx_q <= N'(WX) & m_nx & ~({N{c_ready}} & g_sel);
`endif
        if (c_ready) begin
            g_v <= 1'b0; m_take <= g_sel;
            if (!c_we) begin own[own_w] <= g; own_w <= own_w + 1'b1; end
        end else if (!g_v && any) begin
            g_v <= 1'b1; g_sel <= p_k; g_rb <= g_rb_n;
            g_chip <= p_k[0] && cart_chip;
        end
        if (r_valid) begin
            w_valid_q[own[own_r]] <= 1'b1; w_data_q <= r_data;
            if (r_last) own_r <= own_r + 1'b1;
        end
        if (init) begin own_r <= 0; own_w <= 0; g_v <= 1'b0; end
    end
endmodule

// ------------------------------------------------- a clk_sys client port
// RREG (SD_RLAT bit 1; SHARED only): 0 hands the shared FIFO's word to the client as it leaves the FIFO's output
// register, without a second register here (one clk_sys sooner); 1 as before
module nds_sdram_xport #(parameter integer QW = 4, parameter bit SHARED = 0, parameter bit RREG = 1) (
    input  wire        clk_sys, clk_mem, reset,     // reset on clk_sys
    // clk_sys: nds_x2b's contract
    input  wire        s_req, s_we, s_quad,
    input  wire        s_half,          // (with s_quad) half the read's words: 4 for QW 8 (nds_vram VR_HB)
    input  wire        s_hot,           // (TX_HURRY) taken with the request; m_hot is its view, held as m_addr is
    input  wire [23:0] s_addr,
    input  wire [31:0] s_wdata,
    input  wire [3:0]  s_be,
    output reg         s_ack = 0,
    output wire        s_rvalid,
    output wire [31:0] s_rdata,
    // clk_mem: to the arbiter
    output wire        m_valid,
    output wire        m_nx,            // m_valid on the next edge (nds_sdram_bus W0, whose flag is then req_t's one sampler: nothing else reads m_valid)
    output wire        m_hot,
    // the request itself: views of the held b_* (see the mem side)
    output wire        m_we,
    output wire [23:0] m_addr,
    output wire [3:0]  m_n,
    output wire [31:0] m_wdata,
    output wire [3:0]  m_be,
    input  wire        m_take,
    input  wire        w_valid,         // clk_mem; SHARED: clk_sys, from nds_sdram_words
    input  wire [31:0] w_data
);
    // sys side: one request held in b_* until the mem side has taken it
    reg req_t = 0, busy = 0, take_seen = 0;
    reg take_t = 0;
    reg b_we = 0, b_quad = 0, b_hot = 0, b_half = 0;
    reg [23:0] b_addr = 0;
    reg [31:0] b_wdata = 0;
    reg [3:0] b_be = 0;
    always @(posedge clk_sys) begin
        s_ack <= 0;
        if (reset) begin busy <= 0; take_seen <= take_t; end
        else begin
            if (busy && take_t != take_seen) begin busy <= 0; take_seen <= take_t; end
            if (!busy && s_req && !s_ack) begin
                busy <= 1; s_ack <= 1; req_t <= !req_t;
                b_we <= s_we; b_quad <= s_quad; b_addr <= s_addr; b_wdata <= s_wdata; b_be <= s_be; b_hot <= s_hot; b_half <= s_half;
            end
        end
    end
    // The arbiter reads a request only once it has granted it: m_valid rises
    // on the first clk_mem edge after req_t flips, the grant (g_v) one edge
    // later, and nds_sdram_mc takes the fields on the edge after that. The
    // b_* registers hold from req_t's flip until the take has come back
    // (busy), so m_* are views of them: a multicycle path (build_ds.sh)
    // instead of a clk_mem copy.
    // req_t is sampled by one flop (req_s) and nothing else: a flip seen on
    // the clk_mem edge it coincides with (a hold race, #519: -0.100 ns) or on
    // the next is a request one edge earlier or later, either within the b_*
    // window above. Two samplers (the old req_seen and m_valid) could split
    // on that edge and re-issue the request after its take. m_valid is the
    // flip not yet taken: take_t toggles on the take, as req_seen did.
    reg req_s = 0;
    always @(posedge clk_mem) begin
        req_s <= req_t;
        if (m_take) take_t <= !take_t;
    end
    assign m_valid = req_s != take_t;
    assign m_nx = req_t ^ take_t ^ m_take;
    assign m_hot = b_hot;
    assign m_we = b_we; assign m_addr = b_addr; assign m_n = b_we ? 4'd1 : b_quad ? (b_half ? 4'(QW / 2) : 4'(QW)) : 4'd1;
    assign m_wdata = b_wdata; assign m_be = b_be;
    // read words back to clk_sys
    wire f_valid;
    wire [31:0] f_q;
    generate if (SHARED) begin : g_sh
        assign f_valid = w_valid; assign f_q = w_data;
    end else begin : g_own
        nds_dcfifo #(.W(32), .A(4)) words (.wclk(clk_mem), .wreset(1'b0), .wr(w_valid), .wdata(w_data), .full(), .overflow(),
            .rclk(clk_sys), .rd(f_valid), .valid(f_valid), .rdata(f_q));
    end endgenerate
    reg s_rv_q = 0;
    reg [31:0] s_rd_q = 0;
    always @(posedge clk_sys) begin
        s_rv_q <= f_valid; s_rd_q <= f_q;
    end
`ifdef SDX_RREG_MUT
    assign s_rvalid = SHARED && !RREG ? f_valid : s_rv_q;   // (mutant: the word still registered, its valid not)
    assign s_rdata  = s_rd_q;
`else
    assign s_rvalid = SHARED && !RREG ? f_valid : s_rv_q;
    assign s_rdata  = SHARED && !RREG ? f_q : s_rd_q;
`endif
endmodule

// ------------------------------------------------- a clk_bus client port
// SYNC_TAKE: take_t reaches clk_bus through two flops (a clean crossing with
// margin, two clk_bus later per handshake) instead of one compare (one
// clk_mem period at its tightest: #579 -0.415 ns). For clients whose timing
// the DS doesn't see (the bridge-write drain).
module nds_sdram_bport #(parameter bit SHARED = 0, parameter bit SYNC_TAKE = 0) (
    input  wire        clk_bus, clk_mem, reset,     // reset on clk_bus
    // clk_bus: nds_sdram's client contract
    input  wire        c_valid, c_write, c_quad,
    input  wire [23:0] c_addr,
    input  wire [31:0] c_wdata,
    input  wire [3:0]  c_be,
    output reg         c_ready = 0,
    output reg         r_valid = 0,
    output reg  [31:0] r_data = 0,
    // clk_mem
    output wire        m_valid,
    output wire        m_nx,            // m_valid on the next edge (nds_sdram_bus WX, whose flag is then req_t's one sampler: nothing else reads m_valid)
    // the request itself: views of the held b_* (see the mem side)
    output wire        m_we,
    output wire [23:0] m_addr,
    output wire [3:0]  m_n,
    output wire [31:0] m_wdata,
    output wire [3:0]  m_be,
    input  wire        m_take,
    input  wire        w_valid,
    input  wire [31:0] w_data
);
    reg req_t = 0, busy = 0, take_seen = 0, take_t = 0;
    (* async_reg = "true" *) reg take_s0 = 0, take_s1 = 0;
    always @(posedge clk_bus) begin take_s0 <= take_t; take_s1 <= take_s0; end
    wire take_b = SYNC_TAKE ? take_s1 : take_t;   // take_t as clk_bus sees it
    reg b_we = 0, b_quad = 0;
    reg [23:0] b_addr = 0;
    reg [31:0] b_wdata = 0;
    reg [3:0] b_be = 0;
    always @(posedge clk_bus) begin
        c_ready <= 0;
        if (reset) begin busy <= 0; take_seen <= take_b; end
        else begin
            if (busy && take_b != take_seen) begin busy <= 0; take_seen <= take_b; c_ready <= 1; end
            else if (!busy && c_valid && !c_ready) begin
                busy <= 1; req_t <= !req_t;
                b_we <= c_write; b_quad <= c_quad; b_addr <= c_addr; b_wdata <= c_wdata; b_be <= c_be;
            end
        end
    end
`ifndef ALTERA_RESERVED_QIS
    // the client contract the copies could rely on: c_* unchanged from the
    // capture until c_ready (simulation check; the copies stay meanwhile).
    // c_be and c_wdata only count on a write: nds_sdram_mc drives DQM from
    // the byte enables on WRITEs only (a read's DQM is 0) and m_n ignores
    // them, so a read's c_be is free. nds_bport_share passes client A's
    // c_be through while B's single reads own the port (bp_cache at cold
    // boot: the save reader's reads with the cache's next write's be).
    always @(posedge clk_bus)
        if (!reset && busy && take_b == take_seen &&
            (!c_valid || c_write != b_we || c_quad != b_quad || c_addr != b_addr ||
             (b_we && (c_be != b_be || c_wdata != b_wdata))))
            $display("nds_sdram_bport: ERROR: the client's request changed before c_ready (%m) at %0t: valid %b we %b/%b quad %b/%b addr %h/%h be %h/%h wdata %h/%h",
                     $time, c_valid, c_write, b_we, c_quad, b_quad, c_addr, b_addr, c_be, b_be, c_wdata, b_wdata);
`endif
    // The arbiter reads a request only once it has granted it: m_valid rises
    // on the first clk_mem edge after req_t flips, the grant (g_v) one edge
    // later, and nds_sdram_mc takes the fields on the edge after that. The
    // b_* registers hold from req_t's flip until the take has come back
    // (busy), so m_* are views of them: a multicycle path (build_ds.sh)
    // instead of a clk_mem copy.
    // req_t is sampled by one flop (req_s) and nothing else: a flip seen on
    // the clk_mem edge it coincides with (a hold race, #519: -0.100 ns) or on
    // the next is a request one edge earlier or later, either within the b_*
    // window above. Two samplers (the old req_seen and m_valid) could split
    // on that edge and re-issue the request after its take. m_valid is the
    // flip not yet taken: take_t toggles on the take, as req_seen did.
    reg req_s = 0;
    always @(posedge clk_mem) begin
        req_s <= req_t;
        if (m_take) take_t <= !take_t;
    end
    assign m_valid = req_s != take_t;
    assign m_nx = req_t ^ take_t ^ m_take;
    // the client holds c_* from the request until c_ready, after the take
    // (checked above, in simulation: hg-title, kh-plaza, mkds-race clean), so
    // the arbiter reads them directly; b_* remain only for that check
    // (synthesis drops them). build_ds.sh times c_* -> clk_mem as b_* were.
    assign m_we = c_write; assign m_addr = c_addr; assign m_n = (!c_write && c_quad) ? 4'd4 : 4'd1;
    assign m_wdata = c_wdata; assign m_be = c_be;
    wire f_valid;
    wire [31:0] f_q;
    generate if (SHARED) begin : g_sh
        assign f_valid = w_valid; assign f_q = w_data;
    end else begin : g_own
        nds_dcfifo #(.W(32), .A(3)) words (.wclk(clk_mem), .wreset(1'b0), .wr(w_valid), .wdata(w_data), .full(), .overflow(),
            .rclk(clk_bus), .rd(f_valid), .valid(f_valid), .rdata(f_q));
    end endgenerate
    always @(posedge clk_bus) begin
        r_valid <= f_valid; r_data <= f_q;
    end
endmodule

// ------------------------------------- read words for SHARED client ports
// The arbiter's read words for the clients in SEL (one bit per arbiter
// port), tagged with the port, to clock rclk; o_valid[port] with o_data on
// the cycle a per-client FIFO would have shown them.
// RS (SD_RLAT bit 0): the FIFO's write pointer through one rclk flop (clk_mem and rclk from one PLL, timed together)
module nds_sdram_words #(parameter integer N = 6, parameter [N-1:0] SEL = 0, parameter integer A = 4, parameter integer RS = 2) (
    input  wire          clk_mem,
    input  wire [N-1:0]  w_valid,
    input  wire [31:0]   w_data,
    input  wire          rclk,
    output wire [N-1:0]  o_valid,
    output wire [31:0]   o_data
);
    localparam integer IW = $clog2(N);
    reg [IW-1:0] id;
    always @* begin
        id = 0;
        for (integer i = 0; i < N; i = i + 1) if (SEL[i] && w_valid[i]) id = i[IW-1:0];
    end
    wire f_valid;
    wire [IW+31:0] f_q;
    nds_dcfifo #(.W(IW + 32), .A(A), .RS(RS)) words (.wclk(clk_mem), .wreset(1'b0), .wr(|(w_valid & SEL)), .wdata({id, w_data}),
        .full(), .overflow(), .rclk(rclk), .rd(f_valid), .valid(f_valid), .rdata(f_q));
    genvar i;
    generate for (i = 0; i < N; i = i + 1) begin : g_o
        assign o_valid[i] = SEL[i] && f_valid && f_q[IW+31:32] == i;
    end endgenerate
    assign o_data = f_q[31:0];
endmodule
`default_nettype wire
