// The finish unit with a vertex store of its own (gpu3d_gxeng LFU): what gpu3d_gxfu does, built around two M10K, one DSP and three
// divider rows.
//
// Two copies of every vertex's words in the store (gpu3d_gxf_ram, 512 x 20 twice). Port A takes the group words as they pass the
// register file's second write port: the front's, and the microcode's repeated there. Port B serves
//   - the finisher: a vertex W, X, Y, Z -> FX, FY, z and the word's flags back into the store, one every 11 clocks, never waiting;
//   - phase 1: a record's four words in four clocks, straight from the store to the polygon queue;
//   - phase 0: one entry's FX, FY and flags a clock into the bounds.
//
// A group's words, {bank, group, line}: 0 X, 1 Y, 2 Z, 3 W and C2, 4 S and C0, 5 T and C1, 7 the results. A slot group's (0-7)
// bank changes with every vertex written there, so a phase 1 in the background keeps the vertex it streams while the front writes
// the next one; a clip vertex's (8-31) is the list's half. hold keeps the front and the stops from writing the vertex after next.
//
// The arithmetic (docs/results/gxfin-20261222): for every vertex a drawn polygon can hold (0 <= W < 2^24, |X|, |Y|, |Z| <= W) one
// product and one division a coordinate give the words the DS's (melonDS's) formulas give:
//   FX = ((X + W) * vp4 / 2W + vp0) & 1FF, FY = ((W - Y) * vp5 / 2W + vp3) & FF, z = (|Z| << 14) / W around 3FFF / 4000, each with
//   their halvings for W > FFFF. X and Y take 9 quotient bits, three a clock; z 18, its low 15 kept. Y's product is
//   (Y + W) * -vp5, so the viewport words are vp0, vp3 + vp5, vp4 and -vp5 (ucode.py's VIEWPORT with LFU).

// a true dual port 512 x 20 M10K, both ports with a write enable for each 10-bit byte
module gpu3d_gxf_ram (
    input  logic        clk,
    input  logic [8:0]  a_adr, b_adr,
    input  logic [1:0]  a_we, b_we,
    input  logic [19:0] a_d, b_d,
    output logic [19:0] b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode("BIDIR_DUAL_PORT"), .ram_block_type("M10K"), .intended_device_family("Cyclone V"),
        .width_a(20), .widthad_a(9), .numwords_a(512), .width_b(20), .widthad_b(9), .numwords_b(512),
        .outdata_reg_a("UNREGISTERED"), .outdata_reg_b("UNREGISTERED"),
        .address_reg_b("CLOCK0"), .indata_reg_b("CLOCK0"), .wrcontrol_wraddress_reg_b("CLOCK0"), .byteena_reg_b("CLOCK0"),
        .width_byteena_a(2), .width_byteena_b(2), .byte_size(10),
        .read_during_write_mode_port_a("NEW_DATA_NO_NBE_READ"), .read_during_write_mode_port_b("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_mixed_ports("DONT_CARE"),
        .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
    ) u_ram (
        .clock0(clk), .address_a(a_adr), .data_a(a_d), .byteena_a(a_we), .wren_a(|a_we), .q_a(),
        .address_b(b_adr), .data_b(b_d), .byteena_b(b_we), .wren_b(|b_we), .q_b(b_q)
    );
`else
    logic [19:0] mem [0:511];
    initial for (int i = 0; i < 512; i++) mem[i] = 20'h5A5A5;
    always_ff @(posedge clk) begin
        for (int l = 0; l < 2; l++) begin
            if (a_we[l]) mem[a_adr][10*l +: 10] <= a_d[10*l +: 10];
            if (b_we[l]) mem[b_adr][10*l +: 10] <= b_d[10*l +: 10];
        end
        b_q <= b_we != 2'b00 ? 20'hA5A5A : mem[b_adr];                       // (a write's own output is not used)
    end
`endif
endmodule

// (ay + az) * ax in a 27 x 27 DSP block: its input registers take the operands while en_i, p is their product (no output register:
// the user's own, next to its adders, not in the block)
module gpu3d_gxf_mul (
    input  logic               clk, en_i,
    input  logic signed [10:0] ax,
    input  logic signed [24:0] ay,
    input  logic        [23:0] az,
    output logic        [34:0] p
);
`ifdef ALTERA_RESERVED_QIS
    wire [53:0] r;
    cyclonev_mac #(
        .operation_mode("m27x27"),
        .ax_width(11), .ay_scan_in_width(25), .az_width(25), .result_a_width(54),
        .operand_source_may("preadder"), .preadder_subtract_a("false"),
        .signed_max("true"), .signed_may("true"),
        .ax_clock("0"), .ay_scan_in_clock("0"), .az_clock("0"), .output_clock("none")
    ) u_mul (
        .clk({2'b00, clk}), .ena({2'b11, en_i}), .aclr(2'b00),
        .ax(ax), .ay(ay), .az({1'b0, az}), .resulta(r)
    );
    assign p = r[34:0];
`else
    logic signed [10:0] x_r;
    logic signed [24:0] y_r;
    logic signed [24:0] z_r;
    wire  signed [35:0] sm = 36'(y_r) + 36'(z_r), xm = 36'(x_r);
    assign p = 35'(sm * xm);
    always_ff @(posedge clk) if (en_i) begin x_r <= ax; y_r <= ay; z_r <= {1'b0, az}; end
`endif
endmodule

module gpu3d_gxfin #(
    parameter logic [10:0] A_LA = 11'h171, A_LN = 11'h0E6, A_CS = 11'h0ED, A_FATTR = 11'h0DD, A_VP = 11'h167, A_TEXPAL = 11'h0D6,
                           A_FACING = 11'h0EA, A_CATTR = 11'h0D3, A_TEXP = 11'h0D4, A_TRT = 11'h0E2, A_TRA = 11'h0E3, A_KEY = 11'h060, A_VNIP = 11'h0D8,
    parameter bit FDIV = 1'b0,             // the engine's divisions on the finisher's rows (the dv_ ports; the engine then has no divider)
    parameter bit TSP = 1'b0,              // timing only: the viewport's, the mode's and CS's writes from the microcode's own port
    parameter bit DV0 = 1'b0,              // (dv_go in the clock dv_busy falls: gpu3d_gxclip's; the microcode's comes two clocks on)
    parameter bit TRAC = 1'b0,             // the translucent flag from the attributes' own write (CATTR's alpha 1 to 30), not from a word of its own
    parameter bit FACI = 1'b0,             // the header's facing from fac_i, not from a word of its own
    parameter bit HLD2 = 1'b0              // the front waits for phase 1 from the second job behind it on, not from the first (jb2 below)
) (
    input  logic        clk, rst,
    input  logic [14:0] zdl,               // DISP_1DOT_DEPTH: a vertex is before it with W[23:9] > zdl
    input  logic        zdw,               // it is written in this clock
    // the register file's writes: the first port's (lists, viewport, attributes), and the second's pins
    input  logic        we,
    input  logic [10:0] wa,
    input  logic [31:0] wd,
    input  logic        we_u,              // (TSP: the first port's write is the microcode's, and its address: no other writes A_CS, A_FATTR or the viewport)
    input  logic [10:0] wa_u,
    input  logic        f_u2,              // the front writes on the second port (its vertex words)
    input  logic        we_m,              // the microcode writes; without the front's its word shows on the second port's pins
    input  logic [10:0] wa2,
    input  logic [31:0] wd2,
    input  logic        ev,                // the word on the second port's pins is its vertex's last
    input  logic        disp,              // the microcode is at a DISP: no job runs
    output logic        hold,              // no vertex word from the front, no stop's pop
    // the microcode's jc FRUN
    input  logic        run, xarg, kill, can,
    input  logic        fac_i,             // (FACI: the job's facing, as the cull unit decided it: taken with phase 1's start, the next job's may follow at once)
    output logic        cond, busy, bgb, hcap,
    // the register file's port A (a header's CATTR and TEXP), and the key's write
    output logic        rd,
    output logic [10:0] ra,
    input  logic [31:0] qa,
    output logic        cw, kreq,          // (kreq: the key waits for the port, or goes now)
    output logic [10:0] cwa,
    output logic [31:0] cwd,
    input  logic        wfree,
    // the records
    input  logic        po_valid, po_ready,
    output logic        ow, opush, optype,
    output logic [1:0]  owk,
    output logic [31:0] owd,
    // the list words' copies
    output logic [19:0] l_la,
    output logic [3:0]  l_ln,
    output logic [1:0]  l_cs,
    output logic        vdot,              // phase 0's verdict: every vertex on one dot and before DISP_1DOT_DEPTH (the key word's bit 31)
    // FDIV: floor(dv_n * 2^31 / dv_d) with dv_n <= dv_d and dv_d > 0. dv_req asks for the rows and keeps them: no vertex starts on them any
    // more, and dv_busy falls when the last one is through (a clock later at least). Then dv_go with the operands; dv_busy falls when dv_q is
    // the quotient, dv_take gives the rows back (dv_q stays for four more clocks). The microcode's dv_poll is both, in turn
    input  logic        dv_poll, dv_req, dv_take, dv_go,
    input  logic [32:0] dv_n,
    input  logic [31:0] dv_d,
    output logic        dv_busy,
    output logic [31:0] dv_q
);
    // ------------------------------------------------------------------ copies of register-file words
    logic [4:0]  la [4];
    logic [3:0]  ln;
    logic [1:0]  cs;
    logic        wbuf, facing, trt, tra;
    logic [12:0] texpal;
    logic [7:0]  vp0, cy;
    logic [8:0]  vp4, m5;
    // a list word (nibble 1..10; the others are not read; a marked one, COPYV's: the list keeps the reused pair's own groups)
`ifdef GXFIN_LA_MUT
    wire         la_w = we && wa[10:4] == A_LA[10:4];                        // (mutant: the marked words taken)
`else
    wire         la_w = we && wa[10:4] == A_LA[10:4] && !wd[12];
`endif
    // (TSP: the viewport, the mode and CS, which no other writes, from the microcode's own port, not behind the front's, the clip's and the unit's)
    wire         st_we = TSP ? we_u : we;
`ifdef GXFIN_TSPW_MUT
    wire  [10:0] st_wa = TSP ? {wa_u[10:1], 1'b0} : wa;                      // (mutant: the neighboring word's write)
`else
    wire  [10:0] st_wa = TSP ? wa_u : wa;
`endif
    wire         cs_w = st_we && st_wa == A_CS;                                    // (once a job, before its group words and its first request)
    always_ff @(posedge clk) begin
        if (cs_w) cs <= wd[1:0];
        if (la_w) for (int k = 0; k < 4; k++) if (wa[3:0] == 4'(k + 1)) la[k] <= wd[8:4];
        if (we) begin
            if (wa == A_LN) ln <= wd[3:0];
            if (wa == A_FACING && !FACI) facing <= wd[0];
            if (wa == A_TRT) trt <= wd[0];
            if (!TRAC && wa == A_TRA) tra <= wd[0];
`ifdef GXFIN_TRAC_MUT
            if (TRAC && wa == A_CATTR) tra <= wd[20:16] != 5'h1F;                                   // (mutant: a wireframe polygon counts as translucent)
`else
            if (TRAC && wa == A_CATTR) tra <= wd[20:16] != 5'd0 && wd[20:16] != 5'h1F;
`endif
            if (wa == A_TEXPAL) texpal <= wd[12:0];
        end
        if (FACI && go1) facing <= fac_i;
        if (st_we) begin
            if (st_wa == A_FATTR) wbuf <= wd[1];
            if (st_wa == A_VP) vp0 <= wd[7:0];
            if (st_wa == A_VP + 11'd1) cy <= wd[7:0];
            if (st_wa == A_VP + 11'd2) vp4 <= wd[8:0];
            if (st_wa == A_VP + 11'd3) m5 <= wd[8:0];
        end
    end
    // synthesis translate_off
    always_ff @(posedge clk) if (TSP && !rst && (we && (wa == A_CS || wa == A_FATTR || wa[10:4] == A_VP[10:4]) && !we_u || we_u && (!we || wa_u != wa)))
        $error("gpu3d_gxfin TSP: a write of %03x not from the microcode (its own %b, %03x)", wa, we_u, wa_u);
    // synthesis translate_on
    assign l_la = {la[3], la[2], la[1], la[0]};
    assign l_ln = ln;
    assign l_cs = cs;

    // ------------------------------------------------------------------ the store
    logic        lh;                                                         // the list's half the microcode writes
    logic [7:0]  cur;                                                        // a slot group's finished vertex is in this bank
    logic        job;
    wire         a_col  = wa2[2] && !wa2[3];                                 // C0, C1, C2
    wire         a_pool = wa2[8:7] != 2'd0;
    // the group words 0-6, 8 and 9; the microcode's in a slot group are a vertex's only outside a job (SGQB's and COPYV's are not)
    wire         a_we   = wa2[10:9] == 2'b01 && (wa2[3] ? wa2[2:1] == 2'd0 : wa2[2:0] != 3'd7) &&
`ifdef GXFIN_JOB_MUT
                          (f_u2 || we_m);                                    // (mutant: a job's words taken)
`elsif GXFIN_WRDS_MUT
                          (f_u2 || we_m && a_pool);                          // (mutant: none of the microcode's in a slot group)
`else
                          (f_u2 || we_m && (a_pool || !job));
`endif
`ifdef GXFIN_BANK_MUT
    wire         a_bank = a_pool ? lh : cur[wa2[6:4]];                       // (mutant: over the finished vertex)
`else
    wire         a_bank = a_pool ? lh : !cur[wa2[6:4]];
`endif
    wire  [8:0]  a_adr  = {a_bank, wa2[8:4], wa2[3] || wa2[2] && !wa2[1], wa2[1], wa2[0] || wa2[2] && wa2[1]};
    logic [8:0]  b_adr;
    logic [1:0]  b_wl, b_wh;
    logic [19:0] b_dl, b_dh, ql, qh;
    gpu3d_gxf_ram u_lo (.clk, .a_adr, .a_we({2{a_we && !a_col}}), .a_d(wd2[19:0]), .b_adr, .b_we(b_wl), .b_d(b_dl), .b_q(ql));
    gpu3d_gxf_ram u_hi (.clk, .a_adr, .a_we({a_we && a_col, a_we && !a_col}), .a_d({3'd0, wd2[16:12], 2'd0, wd2[29:20]}),
                        .b_adr, .b_we(b_wh), .b_d(b_dh), .b_q(qh));

    // the list: ten entries {bank, group} in each half, written as the microcode writes them, entry 1 first
    logic        p1_w;                                                       // phase 1 wants the port
    logic [3:0]  bi, rc;                                                     // phase 0's and phase 1's entry
    wire  [5:0]  lq;
`ifdef GXFIN_HALF_MUT
    wire  [4:0]  l_ra = {lh, p1_w ? rc : bi};                                // (mutant: phase 1 reads the next list)
`else
    wire  [4:0]  l_ra = p1_w ? {!lh, rc} : {lh, bi};
`endif
    gpu3d_lram #(.W(6), .AW(5)) u_list (.clk, .we(la_w), .waddr({lh, wa[3:0]}), .wdata({wd[8:7] != 2'd0 ? lh : cur[wd[6:4]], wd[8:4]}),
                                        .raddr(l_ra), .rdata(lq));

    // ------------------------------------------------------------------ the finisher's queue: vertices as they are complete, and
    // (with the queue empty) the entry phase 0 waits for
    logic        n0_v, n1_v;
    logic [5:0]  n0;
    logic [3:0]  n1;
    logic        odr;
    logic [15:1] t;                                                          // a vertex's clocks 1-15; the next one's 0 is its 11 at the earliest
    logic        fb;                                                         // clocks 1-10
    logic        d_own;                                                      // FDIV: the rows are a division's, asked for or running
`ifdef GXFIN_T0_MUT
    wire         t0  = n0_v && !fb && !d_own;                                // (mutant: one of its reads beside the last vertex's z)
`elsif GXFIN_OWN_MUT
    wire         t0  = n0_v && !fb && !t[12] && !(t[13] && wbuf) && !t[14] && !t[15];    // (mutant: a vertex under a division)
`else
    wire         t0  = n0_v && !fb && !t[12] && !(t[13] && wbuf) && !t[14] && !t[15] && !d_own;     // (or later, beside none of its writes)
`endif
    wire         n0f = !n0_v || t[4];                                        // the head leaves at clock 4's end
    always_ff @(posedge clk) begin
        if (n0f) n0 <= n1_v ? {n1[3], 2'd0, n1[2:0]} : ev ? {!cur[wa2[6:4]], 2'd0, wa2[6:4]} : lq;
        if (ev) n1 <= {!cur[wa2[6:4]], wa2[6:4]};
        if (rst) begin
            n0_v <= 1'b0; n1_v <= 1'b0; t <= '0; fb <= 1'b0; cur <= '0;
        end else begin
            if (n0f) n0_v <= n1_v || ev || odr;
            n1_v <= n0f ? n1_v && ev : n1_v || ev;
            t <= {t[14:1], t0};
            fb <= t0 || fb && !t[10];
            if (ev) cur[wa2[6:4]] <= !cur[wa2[6:4]];
        end
    end

    // a vertex completed before the last write of the viewport, the W-buffer bit or DISP_1DOT_DEPTH: every list entry's words are
    // made anew until eight jobs have passed (a polygon's vertices are at most three polygons old). A strip's reused pair keeps its
    // FX and FY over a viewport write, so it is made anew only without one (rv 0: its depth and its W > zdl change, no more)
    logic [3:0]  st;
    wire         stale = !st[3];
    logic        rv;
    wire         vpw = st_we && st_wa[10:4] == A_VP[10:4] && st_wa[3:2] != 2'd0;     // (164h-16Fh: the viewport's, and the reset's)
    always_ff @(posedge clk) rv <= vpw || rv && stale;
    always_ff @(posedge clk)
`ifdef GXFIN_STALE_MUT
        if (rst) st <= 4'd0;                                                 // (mutant: the first eight jobs only)
`else
        if (rst || zdw || vpw || st_we && st_wa == A_FATTR) st <= 4'd0;
`endif
        else if (stale && cs_w) st <= st + 4'd1;

    // ------------------------------------------------------------------ the finisher
    //  0 W's address      4 X 1, Y into the DSP       8 Y 2                   12 Z 4
    //  1 X's              5 X 2                       9 Y 3 and Z 1, W > zdl  13 Z 5; the W-buffer's z written
    //  2 X into the DSP   6 X 3, Z's address         10 Z 2, FY written       14 Z 6
    //  3 X * vp4, Y's     7 Y 1, Z into it, FX       11 Z 3 (the next's 0)    15 z written
    // (X's and Y's products leave the block at the end of clocks 3 and 6, Z's goes straight into clock 9's last row)
    // Its W is there twice: d1 for the DSP (clocks 2-12), d for the rows and the results (4-14)
    logic [5:0]  fg;                                                         // the vertex's {bank, group}, clocks 5-15 (the queue's head before)
    logic        fa;                                                         // its FX and FY are not in the store yet, clocks 5-10
    localparam int RW = FDIV ? 33 : 25, QW = FDIV ? 32 : 15;                 // the rows: a sign and the divisor's bits; the quotient register
    logic [23:0] d1;
    logic [RW-2:0] d;
    wire  [24:0] c = {qh[4:0], ql};                                          // the coordinate read
    wire         big1 = d1[23:16] != 8'd0;
    logic        big, wz;                                                    // W > FFFF, W = 0 (d's)
    wire         gb  = big1 && !t[7];                                        // X's and Y's operands halved
    wire         dx  = d1[0] ^ t[4];
    logic        zn;                                                         // Z < 0
    logic [34:0] p;
    wire         l_y = c[0] && (dx || !gb), l_z = gb ? c[0] && dx : d1[0];
`ifdef GXFIN_Y8_MUT
    wire  [10:0] mx = t[2] ? {2'b00, vp4} : t[4] ? {{2{m5[8]}}, m5} : {{2{c[24]}}, 1'b1, 8'd0};        // (mutant: Y's eight steps on the plain product)
`else
    wire  [10:0] mx = t[2] ? {2'b00, vp4} : t[4] ? {m5[8], m5, 1'b0} : {{2{c[24]}}, 1'b1, 8'd0};       // vp4, 2 * m5, 256 or -256
`endif
    gpu3d_gxf_mul u_mul (.clk, .en_i(t[2] || t[4] || t[7]),
                         .ax(mx),
                         .ay({c[24:1], l_y}), .az({d1[23:1], l_z}), .p);
    // three non-restoring rows a clock: X nine steps, Y eight, then Z sixteen. A coordinate's first is on its product's top: pr holds that
    // for the one clock and is 0 in every other, as r is then, so a row's operand is either of them without a select; the bits below
    // it follow from sr, one a step. (Both are registers beside the rows: straight out of the DSP block the first row's path was the
    // engine's longest, #4373)
    logic        zph;                                                        // clocks 10-14: Z's steps alone
    logic [RW-1:0] r;
    logic [QW-1:0] q;
    logic        dvb;                                                        // FDIV: a division's eleven clocks
    logic [34:9] pr;
    logic [8:0]  sr;
    wire         pl  = t[3] || t[6];                                         // X's, Y's product into them
    wire  [RW-1:0] dd = {1'b0, d[RW-2:1], d[0] && (zph || !big)}, dz = {1'b0, d[RW-2:1], d[0] && (zph || t[9] || !big)};
    wire  [RW-1:0] a1 = {r[RW-2:0], sr[8]} | RW'(signed'(pr));               // (FDIV: the sign above the vertices' 25 bits)
    wire         g0  = pr[34] || r[RW-1];
    wire  [RW:0] r1  = {a1, 1'b1} + {dd ^ {RW{!g0}}, !g0};
    wire         g1  = r1[RW];
    wire  [RW:0] r2  = {r1[RW-1:1], sr[7], 1'b1} + {dd ^ {RW{!g1}}, !g1};
    wire         g2  = r2[RW];
`ifdef GXFIN_ZSGN_MUT
    wire         gz  = t[9] ? p[34] : g2;                                    // (mutant: Z = -W, whose product is 0, taken as positive)
`else
    wire         gz  = t[9] ? zn : g2;
`endif
    wire  [RW-1:0] a3 = t[9] ? RW'(signed'(p[34:9])) : {r2[RW-1:1], sr[6]};
    wire  [RW:0] r3  = {a3, 1'b1} + {dz ^ {RW{!gz}}, !gz};
    wire         g3  = r3[RW];
    // the result adder: FX = q + vp0, FY = q / 2 + (vp3 + vp5) (Z's first bit below Y's), z = q - 1 or ~q; W > zdl; the W-buffer's z; 0 for
    // W = 0
    logic [3:0]  hf;                                                         // the flags z's word shares: N3, N2, W = 0, W > zdl
    wire         o_n = wz && (t[7] || t[10]);
    wire         o_c = t[9] || t[13] || o_n;
    logic [14:0] oc, oa, ob;
    logic        gt;
    logic [14:0] sum;
    always_comb begin
        oc = {15{t[9]}} & ~zdl;
        if (t[7] && !wz) oc[7:0] = vp0;
        if (t[10] && !wz) oc[8:1] = cy;
        oa = o_c ? oc : q[14:0] ^ {15{t[15] && zn}};
        ob = o_c ? d[23:9] : t[15] ? (zn ? 15'd0 : {!hf[1], 14'h3FFF}) : oc;
        {gt, sum} = {1'b0, oa} + {1'b0, ob};
    end
    wire  [5:1]  nb = {d[23:20] != 0, d[19:16] != 0, d[15:12] != 0, d[11:8] != 0, d[7:4] != 0};
    always_ff @(posedge clk) begin
        if (t[4]) fg <= n0;
        fa <= !rst && (t[4] || fa && !t[10]);
        if (t[1]) d1 <= {qh[3:0], ql};
`ifdef GXFIN_D1_MUT
        if (t[2] || dvg) begin                                               // (mutant: the next vertex's W under this one's last Z step)
`else
        if (t[3] || dvg) begin
`endif
            d   <= dvg ? (RW-1)'(dv_d) : (RW-1)'(d1);
            big <= big1 && !dvg; wz <= d1 == 24'd0 && !dvg;
        end
        if (t[7]) zn <= c[24];
        zph <= t[9] || zph && !t[14];
        r <= pl ? '0 : dvg ? RW'(dv_n[32:2]) : r3[RW:1];
`ifdef GXFIN_P33_MUT
        pr <= pl ? p[34:9] : '0;                                             // (mutant: vp4 over 256 with W over 7FFFFF)
`else
        pr <= pl ? {p[34], p[33] && !t[3], p[32:9]} : '0;
`endif
        // (Z's product has one bit below its top, a division's numerator two)
`ifdef GXFIN_SRZ_MUT
        sr <= pl ? {1'b0, p[8:1]} : {sr[5:0], 3'd0} | {{2{dvg}} & dv_n[1:0], 7'd0};          // (mutant: Z's lost)
`else
        sr <= pl ? {1'b0, p[8:1]} : {sr[5] || t[9] && p[8], sr[4:0], 3'd0} | {{2{dvg}} & dv_n[1:0], 7'd0};
`endif
        // (FDIV: the quotient stays for its poll; under a division a 1 goes up before the quotient bits and ends it)
        if (!FDIV) q <= {q[QW-4:0], !g1 && !wz, !g2 && !wz, !g3 && !wz};
`ifdef GXFIN_QH_MUT
        else if (1'b1)                                                       // (mutant: it does not)
            q <= dvg ? QW'(1) : {q[QW-4:0], !g1 && !wz, !g2 && !wz, !g3 && !wz};
`endif
        else if (dvg || dvb || t[4] || fa || zph) q <= dvg ? QW'(1) : {q[QW-4:0], !g1 && !wz, !g2 && !wz, !g3 && !wz};
        if (t[9]) hf <= {nb[3], nb[2], wz, gt};
    end

    // ------------------------------------------------------------------ FDIV: floor(n 2^31 / d) in 33 steps: n without its low two bits, those
    // two, then zeros; the quotient's first bit is 0
    wire         dvg = FDIV && dv_go;
    generate if (FDIV) begin : g_dv
        logic dst, rbz;                                                      // running or its quotient not taken; a vertex on the rows
        wire  take = dst && (dv_take || dv_poll && !dvb);
        assign dv_busy = dst ? dvb : rbz || !d_own;
        assign dv_q    = q[31:0];
        always_ff @(posedge clk) begin
`ifdef GXFIN_RBZ_MUT
            rbz <= 1'b0;                                                     // (mutant: the operands over a vertex's steps)
`else
            rbz <= t0 || |t[11:1] || DV0 && |t[13:12];                       // (the operands come two clocks on, DV0 at once: after clock 14's step)
`endif
            d_own <= !rst && (dv_go || dv_req || (dst ? !take : d_own || dv_poll));
            dst   <= !rst && (dv_go || dst && !take);
            dvb   <= !rst && (dv_go || dvb && !q[30]);
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst) begin
            if (dv_go && (!d_own || |t[14:1] || t0 || dvb)) $error("gpu3d_gxfin FDIV: operands on rows in use (own %b, t %b)", d_own, {t, t0});
            if (dv_go && dst && !take || dv_take && (!dst || dvb)) $error("gpu3d_gxfin FDIV: a quotient not taken, or none to take (go %b take %b)", dv_go, dv_take);
            if (dv_go && ({1'b0, dv_d} < dv_n || dv_d == 32'd0))             // (a clip whose w -+ x is past 32 bits: no quotient means anything then)
                $display("gpu3d_gxfin FDIV: out of range, %09x over %08x", dv_n, dv_d);
        end
        // synthesis translate_on
`endif
    end else begin : g_nodv
        assign d_own = 1'b0; assign dv_busy = 1'b0; assign dv_q = '0; assign dvb = 1'b0;
    end endgenerate

    // ------------------------------------------------------------------ port B
    wire         f_w = t[7] || t[10] || t[13] && wbuf || t[15] && !wbuf;     // the finisher's writes
    wire         f_b = t0 || t[1] || t[3] || t[6] || f_w;
    logic        b_is, p_is;                                                 // phase 0's and phase 1's reads
    logic [1:0]  rs;
    wire  [2:0]  f_l = t0 ? 3'd3 : t[1] ? 3'd0 : t[3] ? 3'd1 : t[6] ? 3'd2 : 3'd7;
    wire  [2:0]  p_l = {rs != 2'd0, !rs[1], rs != 2'd3};                     // W, the results, T, S (3, 7, 5, 4)
    assign b_adr = {t0 || t[1] || t[3] ? n0 : f_b ? fg : lq, f_b ? f_l : p1_w ? p_l : 3'd7};
    assign b_wl  = {t[10], t[7]};
`ifdef GXFIN_WBZ_MUT
    assign b_wh  = {2{t[10] || t[13] && wbuf || t[15]}};                     // (mutant: the W-buffer's records with a z)
`else
    assign b_wh  = {2{t[10] || t[13] && wbuf || t[15] && !wbuf}};
`endif
    assign b_dl  = {nb[5:4], sum[8:1], nb[1], sum[8:0]};
    assign b_dh  = {hf[3:2], sum, hf[1:0], 1'b0};

    // ------------------------------------------------------------------ phase 0: the bounds and the key
    logic        p0, p1, fin, pend, bon, odp, kw;
    logic        bqv, bqf, bql;
    logic [3:0]  bqi, it, ib;
    logic [7:0]  ytop, ybot;
    logic [8:0]  xbot;
    logic [5:1]  nz;
    logic        deg, zdr;
    logic        ph;                                                         // phase 1's header
    wire         ofree = !(po_valid && !po_ready);
    // (FACI: the clock after its jc at the latest, beside whatever the microcode writes behind it. What phase 0 reads is written no later than the
    // word before the jc, a clock ahead of phase 0's first read: checked below)
`ifdef GXFIN_GO0_MUT
    wire         go0  = (run && !xarg || pend) && !p0 && !fin && (can || FACI) && !kill;         // (mutant: under the write of CS)
`else
    wire         go0  = (run && !xarg && can || pend && (can || FACI)) && !p0 && !fin && !kill;
`endif
`ifdef GXFIN_HOLD_MUT
    wire         go1  = run && xarg && !p0 && !fin && can && ofree && !ph;   // (mutant: over a running phase 1)
`else
    wire         go1  = run && xarg && !p0 && !p1 && !fin && can && ofree;
`endif
    wire         l_pool = lq[4:3] != 2'd0;
    wire         newe = !cs[1] || bi[3] || bi[2] || bi[1] && bi[0];          // (CS is 0 or 2: the first two are the strip's, as they were)
`ifdef GXFIN_RV_MUT
    wire         odn  = newe && (l_pool || stale) && !odp;                   // (mutant: a strip's pair keeps the old depth mode's z)
`else
    wire         odn  = (newe || !rv) && (l_pool || stale) && !odp;          // its words are to be made for this polygon
`endif
    // its vertex is in the queue or at work (by the low bits: another set's of the same number only waits with it)
    wire         pnd  = n0_v && n0[2:0] == lq[2:0] || n1_v && n1[2:0] == lq[2:0] || fa && fg[2:0] == lq[2:0];
    wire         bq   = p0 && bon && !p1_w;
    // (a slot vertex may be in the running phase 1's list too, made with the old viewport)
    assign       odr  = bq && odn && !n0_v && !n1_v && !ev && (l_pool || !p1);
`ifdef GXFIN_PND_MUT
    assign       b_is = bq && !odn && !f_b;                                  // (mutant: a vertex not waited for)
`else
    assign       b_is = bq && !odn && !pnd && !f_b;
`endif
    wire  [7:0]  qy = ql[17:10];
    wire  [8:0]  qx = ql[8:0];
    wire         y_lt = qy < ytop;
    wire  [17:0] m_d = {1'b0, qy, qx} + {1'b0, ~{ybot, xbot}};               // its carry: greater; all ones: equal
    always_ff @(posedge clk) begin
        pend <= !rst && !kill && !go0 && (pend || run && !xarg && !p0 && !fin);
        // phase 0's reads
        if (go0) begin bi <= 4'd1; bon <= 1'b1; odp <= 1'b0; end
        else if (odr) odp <= 1'b1;
        else if (b_is) begin bi <= bi + 4'd1; odp <= 1'b0; if (bi == ln) bon <= 1'b0; end
        bqv <= !rst && !kill && b_is; bqf <= bi == 4'd1; bql <= bi == ln; bqi <= bi - 4'd1;
        if (go0) begin
            ytop <= 8'd192; it <= 4'd0; ybot <= 8'd0; xbot <= 9'd0; ib <= 4'd0; nz <= '0; deg <= 1'b0;
        end else if (bqv) begin
            if (y_lt) begin ytop <= qy; it <= bqi; end
            if (m_d[17]) begin ybot <= qy; xbot <= qx; ib <= bqi; end
            nz <= nz | {ql[19:18], qh[19:18], ql[9]};
            deg <= deg || qh[2];
            zdr <= (bqf || zdr && (&m_d[16:0])) && qh[1];
        end
        kw <= !rst && !kill && (bqv && bql || kw && !wfree);
        if (go0) p0 <= 1'b1; else if (cw) p0 <= 1'b0;
        if (cw || ph && rs == 2'd0) fin <= 1'b1; else if (run && !p0) fin <= 1'b0;
        if (rst || kill) begin p0 <= 1'b0; fin <= 1'b0; end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (FACI && !rst && p0 && !kill && (la_w || cs_w || we && wa == A_LN)) $error("gpu3d_gxfin FACI: %03x written under phase 0", wa);
    // synthesis translate_on
`endif
    assign cond = !fin;
    assign vdot = zdr;
    assign cw   = kw && wfree;
    assign kreq = kw;
    assign cwa  = A_KEY;
    assign cwd  = {zdr, 14'd0, trt || tra, ybot, ytop};

    // ------------------------------------------------------------------ phase 1: the header and the records
    logic [3:0]  pln;
    logic        pwb, m74, m30, sh12, sh8, sh4;                              // the W-buffer bit; its low nibbles kept; W's shift
    logic        jb;                                                         // another job since the phase's go
    // (HLD2) a second one, or a BEGIN. The eight slot groups go round: a polygon's group is written again for the polygon after the next at the
    // earliest, in its other bank, and in the bank phase 1 reads only when that polygon has freed it. A BEGIN frees them all at once
    logic        jb2;
    logic        pv;
    logic [1:0]  ps;
    // a polygon wholly outside one plane, or with the cull unit's verdict there at once, is rejected before its CS is written: its kill counts,
    // ahead of the DISP that frees its groups; BEGIN's VNIP write frees every group, an unfinished polygon's too, without a job
    logic        jb_r, jb_k, jb_v;
`ifdef GXFIN_JBR_MUT
    assign jb_r = kill && (p0 || pend || fin || kw || bqv);                  // (mutant: not one whose phase 0 never started: CULREJ without its kill)
`else
    assign jb_r = kill;
`endif
`ifdef GXFIN_JB_MUT
    assign jb_k = 1'b0;                                                      // (mutant: a polygon rejected before its CS is no job)
`else
    assign jb_k = jb_r;
`endif
`ifdef GXFIN_VNIP_MUT
    assign jb_v = 1'b0;                                                      // (mutant: BEGIN's frees are not seen)
`else
    assign jb_v = we && wa == A_VNIP;
`endif
    assign p1_w = p1 && !ph && ofree;
    assign p_is = p1_w && !f_b;
    always_ff @(posedge clk) begin
        if (go1) begin
            pln <= ln; pwb <= wbuf; m74 <= wbuf && !nz[5]; m30 <= wbuf && nz[5:4] == 2'd0;
            sh12 <= nz[5:3] == 3'd0;
            sh8  <= nz[5:3] == 3'b001 || nz[5:1] == 5'd0;
            sh4  <= nz[5:4] == 2'b01 || nz[5:1] == 5'b00001;
        end
        if (rst) begin
            p1 <= 1'b0; ph <= 1'b0; lh <= 1'b0; jb <= 1'b0; jb2 <= 1'b0; job <= 1'b0; pv <= 1'b0;
        end else begin
            if (go1) begin p1 <= 1'b1; ph <= 1'b1; lh <= !lh; end
            else begin
                if (rs == 2'd3) ph <= 1'b0;
                if (p_is && rs == 2'd3 && rc == pln) p1 <= 1'b0;
            end
            jb <= !go1 && (jb || cs_w || jb_k || jb_v);
            jb2 <= HLD2 && !go1 && (jb2 || jb_v || jb && (cs_w || jb_k));
            job <= cs_w || job && !disp;
            pv <= p_is;
        end
        if (go1) begin rs <= 2'd0; rc <= 4'd0; end
        else if (ph || p_is) begin rs <= rs + 2'd1; if (rs == 2'd3) rc <= rc + 4'd1; end
        ps <= rs;
    end
`ifdef GXFIN_HOLD_MUT
    assign hold = n1_v;                                                      // (mutant: the vertex after next over one still to be read)
`else
    assign hold = n1_v || p1 && (HLD2 ? jb2 : jb);
`endif
    assign bgb  = p1;
    assign busy = p0 || p1 || pend;
    assign hcap = ph && rs == 2'd0;
    // the header: H2 (the bounds), CATTR, TEXP, H3; then the next clock at the earliest pushes it
    assign rd = ph && !rs[1];
    assign ra = rs[0] ? A_TEXP : A_CATTR;
    wire  [31:0] h2 = {ytop[6:0], ib, it, pln, texpal};
`ifdef GXFIN_FACI_MUT
    wire         face = FACI ? fac_i : facing;                               // (mutant: not held, the next job's verdict in this header)
`else
    wire         face = facing;
`endif
    wire  [31:0] h3 = {20'd0, deg || ybot[7:6] == 2'b11 && ybot[5:0] != 6'd0, pwb, face, ybot, ytop[7]};
    // a record's words (nds_g3d_store VTX_FIN and gpu3d_gxfin_rec turn them into the old ones); f: the color is not 0, its fill's four low bits:
    //  0 (W's line)       {f, B5, zb[8:0], 0, F16}: F W's sixteen bits from the polygon's highest nibble in use, zb the W-buffer's z's low nine
    //  1 (the results)    {z[14:1], FY8, z[0], FX9}
    //  3 (T's)            {f, G5, x, T16}
    //  2 (S's)            {f, R5, x, S16}
    wire  [23:0] w  = {qh[3:0], ql};
    wire  [23:0] u  = sh8 ? {w[15:0], 8'd0} : sh4 ? {w[19:0], 4'd0} : w;
    wire  [15:0] f  = sh12 ? {u[11:0], 4'd0} : u[23:8];
    wire  [8:0]  zb = {w[8] && pwb, w[7:4] & {4{m74}}, w[3:0] & {4{m30}}};
    assign ow     = ph || pv;
    assign owk    = ph ? (rs == 2'd0 ? 2'd2 : rs == 2'd3 ? 2'd3 : {1'b0, rs[1]}) : {ps[1], ps[1] ^ ps[0]};
    assign owd    = ph ? (rs == 2'd0 ? h2 : rs == 2'd3 ? h3 : qa) :
`ifdef GXFIN_FILL_MUT
                    ps == 2'd0 ? {|qh[15:12], qh[16:12], zb, 1'b0, f} :      // (mutant: the fill of the low four bits' color alone)
                                 {ps == 2'd1 ? qh[17] : |qh[15:12], qh[16:4], ql[17:10], ps == 2'd1 ? qh[3] : ql[9], ql[8:0]};
`else
                    ps == 2'd0 ? {|qh[16:12], qh[16:12], zb, 1'b0, f} :
                                 {ps == 2'd1 ? qh[17] : |qh[16:12], qh[16:4], ql[17:10], ps == 2'd1 ? qh[3] : ql[9], ql[8:0]};
`endif
    assign opush  = (ph || p_is) && rs == 2'd3;
    assign optype = !ph;

`ifndef SYNTHESIS
    // synthesis translate_off
    logic [63:0] zr;                                                         // {bank, group}: its z is in the store
    logic [63:0] s_need;                                                     // the running phase 1 still reads it
    logic [7:0]  s_open;                                                     // a slot group's next vertex has begun
    logic [4:0]  s_l [32];
    logic        s_lb [32];
    logic [2:0]  s_bc [64];                                                  // {bank, group}: a color word has more than its five bits and the fraction
    logic [8:0]  s_ws [8];                                                   // a slot group's next vertex: the words it has (the banks alternate: all nine are needed)
    wire  [8:0]  s_wb = 9'd1 << (wa2[3] ? 4'd7 + 4'(wa2[0]) : wa2[3:0]);
    logic [15:0] s_lo;                                                       // written while its vertex was unfinished (a triangle's fourth, say)
    logic [31:0] s_p [64][4];                                                // {bank, group}: the position's whole words
    always_ff @(posedge clk) begin
        if (rst) for (int k = 0; k < 8; k++) s_ws[k] <= '0;
        else if (a_we && !a_pool) s_ws[wa2[6:4]] <= ev ? '0 : s_ws[wa2[6:4]] | s_wb;
        if (a_we && a_col) s_bc[{a_bank, wa2[8:4]}][wa2[1:0]] <= wd2[31:17] != 15'd0;
        if (a_we && wa2[3:2] == 2'd0) s_p[{a_bank, wa2[8:4]}][wa2[1:0]] <= wd2;
        if (la_w) s_lo[wa[3:0]] <= wd[8:7] == 2'd0 && s_open[wd[6:4]];
        if (la_w) begin s_l[{lh, wa[3:0]}] <= wd[8:4]; s_lb[{lh, wa[3:0]}] <= wd[8:7] != 2'd0 ? lh : cur[wd[6:4]]; end
        if (rst) begin s_need <= '0; s_open <= '0; end
        else begin
            if (a_we && !a_pool) s_open[wa2[6:4]] <= !ev;
            if (go1) begin
                s_need <= '0;
                for (int k = 1; k <= 10; k++) if (4'(k) <= ln) s_need[{s_lb[{lh, 4'(k)}], s_l[{lh, 4'(k)}]}] <= 1'b1;
            end else if (p_is && rs == 2'd3) begin
                s_need[lq] <= 1'b0;
                for (int k = 1; k <= 10; k++) if (4'(k) > rc && 4'(k) <= pln && {s_lb[{!lh, 4'(k)}], s_l[{!lh, 4'(k)}]} == lq) s_need[lq] <= 1'b1;
            end
        end
    end
    always_ff @(posedge clk) if (!rst) begin
        if (a_we && s_need[{a_bank, wa2[8:4]}]) $error("gpu3d_gxfin: {bank, group} %0d written before its record is read", {a_bank, wa2[8:4]});
        if (go0) for (int k = 1; k <= 10; k++) if (4'(k) <= ln && s_lo[k]) $error("gpu3d_gxfin: entry %0d's word came before its vertex, group %0d", k, s_l[{lh, 4'(k)}]);
        if (ev && n1_v && !n0f) $error("gpu3d_gxfin: the queue overflows");
        if (4'(t0) + 4'(t[1]) + 4'(t[3]) + 4'(t[6]) + 4'(f_w) + 4'(b_is) + 4'(p_is) > 4'd1 || f_w && 3'(t[7]) + 3'(t[10]) + 3'(t[13] && wbuf) + 3'(t[15] && !wbuf) > 3'd1)
            $error("gpu3d_gxfin: port B twice in a clock (%b)", {t, t0});
        if (ev && !(a_we && !a_pool)) $error("gpu3d_gxfin: a vertex's end without a word, %03x", wa2);
        if (we_m && wa[10:9] == 2'b01 && wa != wa2) $error("gpu3d_gxfin: the microcode's group word %03x under the front's %03x", wa, wa2);
        if (ev && (s_ws[wa2[6:4]] | s_wb) != 9'h1FF) $error("gpu3d_gxfin: group %0d's vertex ends with the words %03x alone", wa2[6:4], s_ws[wa2[6:4]] | s_wb);
        if (p_is && rs == 2'd1 && s_bc[lq] != 3'd0) $error("gpu3d_gxfin: a record's colors are no 5-bit ones (%03b), group %0d", s_bc[lq], lq);
        if (a_we && (|b_wl || |b_wh || f_b || b_is || p_is) && a_adr == b_adr) $error("gpu3d_gxfin: both ports at %03x", a_adr);
        if (go0 && (ln == 4'd0 || ln > 4'd10 || !(cs == 2'd0 || cs == 2'd2))) $error("gpu3d_gxfin: phase 0 with LN %0d CS %0d", ln, cs);
        if (go0 && ph) $error("gpu3d_gxfin: the bounds restart under a header");
        if (p0 && cs_w && wd[1:0] != cs) $error("gpu3d_gxfin: CS changes in phase 0");
        if (bq && !newe && l_pool) $error("gpu3d_gxfin: a strip's reused entry in clip group %0d", lq[4:0]);
        if (ph && we && (wa == A_TEXPAL || wa == A_FACING || wa == A_CATTR || wa == A_TEXP)) $error("gpu3d_gxfin: %03x written under the header", wa);
        if (we && (wa == A_FACING || wa == A_TRT || wa == A_TRA) && wd > 32'd1) $error("gpu3d_gxfin: flag word %08x at %03x", wd, wa);
        // (no view volume holds such a vertex; a matrix past 32 bits makes them, or a W of 4096.0 and more: no result is the DS's then)
        if (p_is && rs == 2'd1) for (int k = 0; k < 3; k++)
            if (s_p[lq][3][31:24] != 8'd0 || $signed(s_p[lq][k]) > $signed(s_p[lq][3]) || $signed(s_p[lq][k]) < -$signed(s_p[lq][3])) begin
                $display("gpu3d_gxfin: a record out of range, %08x under %08x", s_p[lq][k], s_p[lq][3]); break;
            end
        if (b_wh[0]) zr[fg] <= t[15] || t[13] && wbuf;
        if (p_is && rs == 2'd1 && !zr[lq]) $error("gpu3d_gxfin: a record's z not written yet, group %0d", lq);
    end
    int unsigned bcnt = 0;
    always_ff @(posedge clk) begin
        bcnt <= busy && !(po_valid && !po_ready) ? bcnt + 1 : 0;
        if (bcnt == 2000) $error("gpu3d_gxfin: busy 2000 clocks: p0 %b bi %0d bon %b odp %b kw %b p1 %b ph %b rc %0d rs %0d n0 %b n1 %b fb %b fa %b", p0, bi, bon, odp, kw, p1, ph, rc, rs, n0_v, n1_v, fb, fa);
    end
    // synthesis translate_on
`endif
endmodule

// a record of gpu3d_gxfin in the old unit's (gpu3d_gxfu's) format
module gpu3d_gxfin_rec (
    input  logic         vtx,              // a vertex's (a header's are the same)
    input  logic [127:0] k,
    output logic [127:0] o
);
    wire [31:0] k0 = k[31:0], k1 = k[63:32], k2 = k[95:64], k3 = k[127:96];
    wire [23:0] z  = {k1[31:18], k1[9], k0[25:17]};
    wire [8:0]  rr = {k2[30:26], {4{k2[31]}}}, gg = {k3[30:26], {4{k3[31]}}}, bb = {k0[30:26], {4{k0[31]}}};
    assign o = !vtx ? k : {12'd0, k3[15:0], k2[15:12],
                           k2[11:0], bb, gg, rr[8:7],
                           rr[6:0], k0[15:0], z[23:15],
                           z[14:0], k1[17:10], k1[8:0]};
endmodule
