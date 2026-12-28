// The cull unit of the geometry engine (gpu3d_gxeng CULU, 2026-12-22): decides a polygon's facing beside the microcode, which
// spends 22 of a triangle's 52 clocks on it (docs/results/geo-speed-20261222). A copy of the vertex positions of the slot groups
// 0-7 (x, y, w, snooped from the register file's writes) and one 32 x 32 multiplier with a 64-bit accumulator; the polygons in
// their token queue's order, one every 13 clocks, a verdict 17 clocks after its last vertex is in.
//
// As the microcode's (SUBPC .. CULLDOT, CULLBIG), bit for bit: d0 = v0 - v1, d2 = v2 - v1 (32 bits, wrapping), the normal
//   X = d0y d2w - d0w d2y,  Y = d0w d2x - d0x d2w,  Z = d0x d2y - d0y d2x   (64 bits),
// all three shifted right by 4 until each fits in 32 bits, then dot = v1x X + v1y Y + v1w Z (64 bits, wrapping).
// dot 0: kept, facing; negative: facing, kept with POLYGON_ATTR bit 7; positive: not facing, kept with bit 6.
//
// clk t   0..5    the operands of the six products (a = v0 - v1, b = v2 - v1)      t + 1  the partial products
//         10..12  the dot's three (a = v1, b = the normal's 32 bits, shifted as    t + 2  their sum
//                 they are read: the sums stay whole in a table)                   t + 3  the accumulator
module gpu3d_gxcull #(
    parameter logic [3:0] G_P = 4'd0        // the position's first word in a vertex group (x, y, z, w)
) (
    input  logic        clk, rst,
    input  logic        we1, we2,           // the register file's writes (never two position words of groups 0-7 at once)
    input  logic [10:0] wa1, wa2,
    input  logic [31:0] wd1, wd2,
    input  logic        push,               // a polygon's token is queued: its first three groups, POLYGON_ATTR bits 7:6
    input  logic [8:0]  pg,
    input  logic [1:0]  pa,
    input  logic        land,               // a polygon's last position word is being written (the port's clock)
    input  logic        dead,               // the oldest polygon's job has ended: its verdict (any) is dropped
    input  logic        take,               // the head's verdict is taken
    output logic        vv,                 // the head's verdict is there:
    output logic        rej,                // ... not submitted
    output logic        fac                 // ... facing
);
    // ---- the positions: x, y, w of groups 0-7, four copies (a product's operands take v0, v1 and v2, v1 in one clock)
    function automatic logic hit(input logic [10:0] a);
        hit = a[10:7] == 4'b0100 && (a[3:0] == G_P || a[3:0] == G_P + 4'd1 || a[3:0] == G_P + 4'd3);
    endfunction
    wire         h2 = we2 && hit(wa2), h1 = we1 && hit(wa1);
    wire  [10:0] ha = h2 ? wa2 : wa1;
    wire  [3:0]  hw = ha[3:0] - G_P;
    wire  [31:0] hd = h2 ? wd2 : wd1;
    logic        sw;                        // the write, a clock later
    logic [4:0]  sa;
    logic [31:0] sd;
    always_ff @(posedge clk) begin sw <= h1 || h2; sa <= {ha[6:4], hw[1:0]}; sd <= hd; end
    logic [4:0]  ra0, ra1, ra2, ra3;
    logic [31:0] q0, q1, q2, q3;
    gpu3d_lram #(.W(32), .AW(5)) u_s0 (.clk, .we(sw), .waddr(sa), .wdata(sd), .raddr(ra0), .rdata(q0));
    gpu3d_lram #(.W(32), .AW(5)) u_s1 (.clk, .we(sw), .waddr(sa), .wdata(sd), .raddr(ra1), .rdata(q1));
    gpu3d_lram #(.W(32), .AW(5)) u_s2 (.clk, .we(sw), .waddr(sa), .wdata(sd), .raddr(ra2), .rdata(q2));
    gpu3d_lram #(.W(32), .AW(5)) u_s3 (.clk, .we(sw), .waddr(sa), .wdata(sd), .raddr(ra3), .rdata(q3));

    // ---- the polygons waiting, in the tokens' order
    logic [3:0]  jw, jr;
    logic [10:0] jq;
    gpu3d_lram #(.W(11), .AW(4)) u_jq (.clk, .we(push), .waddr(jw), .wdata({pa, pg}), .raddr(jr), .rdata(jq));
    logic        ld;                        // land, a clock later (the word is in the copies two clocks after it)
    logic [3:0]  ln;                        // polygons whose words are in, not begun
    logic        on;                        // a polygon's operands are being read, at clock t
    logic [3:0]  t;
    logic [2:0]  g0, g1, g2;
    logic [1:0]  at;
    wire         kill;                      // the polygon at work is dead: a verdict for it now
    wire         last = on && t == 4'd12 || kill;
    wire         go   = ln != 4'd0 && (!on || last);

    // ---- the operands. The products' components: a = d0's y w w x x y, b = d2's w y x w y x (X, Y, Z)
    function automatic [1:0] ca(input logic [3:0] k);
        case (k) 4'd0, 4'd5: ca = 2'd1; 4'd1, 4'd2: ca = 2'd3; default: ca = 2'd0; endcase
    endfunction
    function automatic [1:0] cb(input logic [3:0] k);
        case (k) 4'd0, 4'd3: cb = 2'd3; 4'd1, 4'd4: cb = 2'd1; default: cb = 2'd0; endcase
    endfunction
    wire         dt = t[3];                 // the dot's three
    wire  [1:0]  dc = t[2] ? 2'd3 : {1'b0, t[0]};                      // (t 10, 11, 12: x, y, w)
    assign ra0 = {g0, ca(t)};
    assign ra1 = {g1, dt ? dc : ca(t)};
    assign ra2 = {g2, cb(t)};
    assign ra3 = {g1, cb(t)};
    // the normal's bits 4k+31 .. 4k, k = 0..8 the steps due: 8 n1 and then 4 n2 bits down
    logic        nwe;                       // a sum is a normal: into the table
    logic [1:0]  nwa;
    logic [63:0] acc, nq;
    gpu3d_lram #(.W(64), .AW(2)) u_n (.clk, .we(nwe), .waddr(nwa), .wdata(acc), .raddr({t[2], !t[2] && t[0]}), .rdata(nq));
    logic [1:0]  n1, n2;
    wire  [39:0] ns = n1[1] ? n1[0] ? nq[63:24] : nq[55:16] : n1[0] ? nq[47:8] : nq[39:0];
    wire  [31:0] nb = n2[1] ? ns[39:8] : n2[0] ? ns[35:4] : ns[31:0];
    logic signed [31:0] a, b;
    typedef struct packed { logic v, first, sub, dot, last; logic [1:0] n; } tag_t;    // a product: its normal, its sum's last
    tag_t        k1, k2, k3;
    always_ff @(posedge clk) begin
        a <= dt ? q1 : q0 - q1;
        b <= dt ? nb : q2 - q3;
    end
    // ---- the product and its sum
    logic signed [31:0] phh;
    logic signed [32:0] phl, plh;
    logic        [31:0] pll;
    logic signed [63:0] p;
    always_ff @(posedge clk) begin
        phh <= signed'(a[31:16]) * signed'(b[31:16]);
        phl <= signed'(a[31:16]) * signed'({1'b0, b[15:0]});
        plh <= signed'({1'b0, a[15:0]}) * signed'(b[31:16]);
        pll <= a[15:0] * b[15:0];
        p   <= signed'({phh, pll}) + (64'(phl) <<< 16) + (64'(plh) <<< 16);
        if (k3.v) acc <= (k3.first ? 64'sd0 : acc) + (k3.sub ? -p : p);
    end
    // ---- the steps due: a normal fits when its magnitude's bits above 31 are 0. A flag for each four of them, or'ed over the three
    logic        a4, a4d;                   // the accumulator holds a sum: a normal, the dot
    logic [1:0]  a4n, a4a;
    logic [7:0]  nf;
    logic [1:0]  at1, at2, at3;             // the dot's polygon's attribute bits, along the pipeline
    assign nwe = a4 && !a4d;
    assign nwa = a4n;
    always_ff @(posedge clk)
        if (t == 4'd4) nf <= 8'd0;          // (a dead polygon's last sum comes at t 2 of the next one, the first of its own at 5)
        else if (nwe) for (int j = 0; j < 8; j++)
`ifdef GXCULL_SHR_MUT
            if (j != 7 || a4n != 2'd2) nf[j] <= nf[j] || acc[31 + 4 * j +: 4] != {4{acc[63]}};     // (mutant: Z's top bits not looked at)
`else
            nf[j] <= nf[j] || acc[31 + 4 * j +: 4] != {4{acc[63]}};
`endif
    // k 0..8 = the highest flag's number + 1; as (n1, n2): 00 01 02 11 20 21 22 31 32
    assign n1 = {|nf[7:3], |nf[7:6] || nf[5:3] == 3'd0 && nf[2]};
`ifdef GXCULL_FIT_MUT
    assign n2 = {nf[7] || !nf[6] && (nf[5] || nf[4:2] == 3'd0 && nf[1]), nf[6] || !nf[5] && (nf[4] || !nf[3] && nf[2])};      // (mutant: k = 1 as 0)
`else
    assign n2 = {nf[7] || !nf[6] && (nf[5] || nf[4:2] == 3'd0 && nf[1]), nf[6] || !nf[5] && (nf[4] || !nf[3] && (nf[2] || nf[0]))};
`endif
    // ---- the verdicts, in order: a queue of eight, its head registered
    logic [7:0]  vr, vf;
    logic [2:0]  vw, vh;
    logic [3:0]  vn;
    wire         z = acc == 64'd0, pos = !acc[63] && !z;
`ifdef GXCULL_ZERO_MUT
    wire         r_n = pos || z ? !a4a[0] : !a4a[1];                                       // (mutant: an edge-on polygon as one not facing)
`else
    wire         r_n = pos ? !a4a[0] : !z && !a4a[1];
`endif
    // (no older polygon's dot or verdict is on its way: dot is set from t 10 on, and the polygon after it starts at t 13)
    assign       kill = on && dead && t < 4'd10 && !(k1.v && k1.dot || k2.v && k2.dot || k3.v && k3.dot || a4 && a4d) && vn == 4'd0 && !vv;
    wire         vpush = a4 && a4d || kill;
    wire         vpop  = vn != 4'd0 && (!vv || take);
    always_ff @(posedge clk) begin
        ld <= land && !rst;
        if (go) begin {at, g2, g1, g0} <= jq; end
        k1 <= {on && !kill && (t <= 4'd5 || t >= 4'd10), dt ? t == 4'd10 : !t[0], !dt && t[0], dt, dt ? t == 4'd12 : t[0], t[2:1]};      // v, first, sub, dot, last, n
        k2 <= k1; k3 <= k2; a4 <= k3.v && k3.last; a4d <= k3.dot; a4n <= k3.n;
        at1 <= at; at2 <= at1; at3 <= at2; a4a <= at3;
        if (vpush) begin vr[vw] <= r_n; vf[vw] <= !pos; end
        if (vpop) begin rej <= vr[vh]; fac <= vf[vh]; end
        if (rst) begin
            jw <= '0; jr <= '0; ln <= '0; on <= 1'b0; t <= '0; k1.v <= 1'b0; k2.v <= 1'b0; k3.v <= 1'b0; a4 <= 1'b0;
            vw <= '0; vh <= '0; vn <= '0; vv <= 1'b0;
        end else begin
            if (push) jw <= jw + 4'd1;
            if (go) jr <= jr + 4'd1;
            ln <= ln + 4'(ld) - 4'(go);
            if (go) begin on <= 1'b1; t <= 4'd0; end
            else if (last) on <= 1'b0;
            else if (on) t <= t + 4'd1;
            if (vpush) vw <= vw + 3'd1;
            if (vpop) vh <= vh + 3'd1;
            vn <= vn + 4'(vpush) - 4'(vpop);
            if (vpop) vv <= 1'b1; else if (take) vv <= 1'b0;
        end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst) begin
        if (h1 && h2) $error("gpu3d_gxcull: two position words in one clock (%03x, %03x)", wa1, wa2);
        if (take && !vv) $error("gpu3d_gxcull: a verdict taken before it is there");
        if (vpush && vn == 4'd8) $error("gpu3d_gxcull: the verdict queue overflows");
        if (on && !dead && sw && (sa[4:2] == g0 || sa[4:2] == g1 || sa[4:2] == g2)) $error("gpu3d_gxcull: a position word of group %0d written while it is read", sa[4:2]);
        if (on && t == 4'd10 && (a4 && !a4d || k3.v && !k3.dot && k3.last)) $error("gpu3d_gxcull: the dot before the normals are in");
    end
    // synthesis translate_on
`endif
endmodule

// gpu3d_gxcull1's memories: one write port, one read port with an enable (never at a row that is written in the same clock). Empty at power-up but for
// ONE: the rows ..11111 hold 1
module gpu3d_gxc_ram #(
    parameter int W   = 27,
    parameter int AW  = 5,
    parameter bit ONE = 1'b0
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic          re,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata
);
    (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [0:(1<<AW)-1];
    initial for (int i = 0; i < (1 << AW); i++) mem[i] = W'(ONE && i[4:0] == 5'd31);
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        if (re) rdata <= mem[raddr];
`ifndef ALTERA_RESERVED_QIS
        // synthesis translate_off
        if (re && we && waddr == raddr) rdata <= ~mem[raddr];               // (no such read is used)
        // synthesis translate_on
`endif
    end
endmodule

// gpu3d_gxcull1's program (sim/gpu3d/gxcull/prog.py writes the rows and tells what the fields are): 128 x 39, one M10K. The row addressed in the last
// clock with re is out
module gpu3d_gxc_rom (
    input  logic        clk, re,
    input  logic [6:0]  adr,
    output logic [38:0] q
);
    (* romstyle = "M10K" *) logic [38:0] r [0:127];
    // prog.py: rows
    initial begin
        r[0] = 39'h0120cce7ad; r[1] = 39'h020004d07b; r[2] = 39'h0300c2c09f; r[3] = 39'h04000e60df; r[4] = 39'h0500c45103; r[5] = 39'h0602824143;
        r[6] = 39'h07100e2185; r[7] = 39'h08004411c6; r[8] = 39'h0901820202; r[9] = 39'h0a004e8242; r[10] = 39'h0b02cc8789; r[11] = 39'h0c00248788;
        r[12] = 39'h0d01d48303; r[13] = 39'h0e000c8343; r[14] = 39'h0f028c8786; r[15] = 39'h1000248785; r[16] = 39'h1101d48409; r[17] = 39'h12000c8449;
        r[18] = 39'h13028c8787; r[19] = 39'h140064878c; r[20] = 39'h1504148504; r[21] = 39'h1601cce550; r[22] = 39'h1704058581; r[23] = 39'h2040c6d794;
        r[24] = 39'h19000c879f; r[25] = 39'h1a000c879f; r[26] = 39'h1b000c879f; r[27] = 39'h1c000c879f; r[28] = 39'h1d000c879f; r[29] = 39'h1e000c879f;
        r[30] = 39'h1f000c879f; r[31] = 39'h20000c879f; r[32] = 39'h210401c614; r[33] = 39'h22008d8655; r[34] = 39'h2300148784; r[35] = 39'h2401e486d1;
        r[36] = 39'h00880e8787; r[37] = 39'h26000c879f; r[38] = 39'h27000c879f; r[39] = 39'h28000c879f; r[40] = 39'h290001c605; r[41] = 39'h2a008d8645;
        r[42] = 39'h2b00148799; r[43] = 39'h2c006486d8; r[44] = 39'h2d098e6786; r[45] = 39'h2e0045888d; r[46] = 39'h2f0286579f; r[47] = 39'h30004148c3;
        r[48] = 39'h3100cd2923; r[49] = 39'h3200058942; r[50] = 39'h33008617a4; r[51] = 39'h3400410998; r[52] = 39'h35028d89c9; r[53] = 39'h3600648788;
        r[54] = 39'h3701948a19; r[55] = 39'h38004c8a66; r[56] = 39'h39028c8783; r[57] = 39'h3a004c8782; r[58] = 39'h3b028c87a7; r[59] = 39'h3c004c8791;
        r[60] = 39'h3d008c879f; r[61] = 39'h3e004c8788; r[62] = 39'h3f008c87a4; r[63] = 39'h4000648785; r[64] = 39'h4101948aa7; r[65] = 39'h42004c8ae3;
        r[66] = 39'h43028c8789; r[67] = 39'h44004c87a6; r[68] = 39'h45028c8786; r[69] = 39'h46004c8795; r[70] = 39'h47008c879f; r[71] = 39'h48004c87a3;
        r[72] = 39'h49008c8799; r[73] = 39'h4a00648798; r[74] = 39'h4b01948b24; r[75] = 39'h4c004c8b69; r[76] = 39'h4d028c879f; r[77] = 39'h4e004c87ab;
        r[78] = 39'h4f008c8798; r[79] = 39'h5001b487a7; r[80] = 39'h51004c8366; r[81] = 39'h52008c8799; r[82] = 39'h53004c87a4; r[83] = 39'h5402cc87a3;
        r[84] = 39'h5501b487a7; r[85] = 39'h56004c8bed; r[86] = 39'h57028c879f; r[87] = 39'h58004c879b; r[88] = 39'h59008c8796; r[89] = 39'h5a01b48794;
        r[90] = 39'h5b004c8b81; r[91] = 39'h5c008c87ac; r[92] = 39'h5d004c87a2; r[93] = 39'h5e008c8790; r[94] = 39'h5f004c8784; r[95] = 39'h60008c87aa;
        r[96] = 39'h61004c87a5; r[97] = 39'h62008c878c; r[98] = 39'h63004c8787; r[99] = 39'h64008c87a8; r[100] = 39'h65004c8781; r[101] = 39'h66008c87ae;
        r[102] = 39'h67005487a2; r[103] = 39'h6801a48c2a; r[104] = 39'h69084e87b0; r[105] = 39'h6a008c879f; r[106] = 39'h6b004c8784; r[107] = 39'h6c008c87af;
        r[108] = 39'h6d004c87a5; r[109] = 39'h6e008c87a8; r[110] = 39'h6f004c8787; r[111] = 39'h70008c878d; r[112] = 39'h71004c87ac; r[113] = 39'h72008c8796;
        r[114] = 39'h73004c8796; r[115] = 39'h7400cc87ae; r[116] = 39'h75001487a2; r[117] = 39'h7601e486ef; r[118] = 39'h00880e87a5; r[119] = 39'h78000c879f;
        r[120] = 39'h79000c879f; r[121] = 39'h7a000c879f; r[122] = 39'h7b000c879f; r[123] = 39'h7c000c879f; r[124] = 39'h7d000c879f; r[125] = 39'h7e000c879f;
        r[126] = 39'h7f000c879f; r[127] = 39'h00000c879f;
    end
    // prog.py: end
    always_ff @(posedge clk) if (re) q <= r[adr];
endmodule

// The cull unit on one multiplier (gpu3d_gxeng CUL1, 2026-12-22): gpu3d_gxcull's verdicts from one 27 x 27 DSP block with its accumulator, one
// 27-bit adder, two memories and a program in a third. For vertices whose x, y and w lie within 24 bits and sign (|v| < 4096.0) the same arithmetic,
// bit for bit, in 29 clocks (t) that begin as the polygon's last word is written; the last seven overlap the next polygon's first, the verdict is
// there 36 clocks after the begin. A polygon with a larger word gets the sign of the exact determinant (103 clocks): the 64-bit steps'
// differences wrap there, and their shift loses bits (melonDS calls it a guess).
//
// clk t   0..8    the positions are read: w, y, x of v1, v0, v2 (P; a word is there in the next clock)
//         1..9    into O: v1, d0 = v0 - v1, d2 = v2 - v1 (V holds v1's word meanwhile), each clock's sum at the row of its clock
//         8..18   the six products, a normal every four clocks: X at 11, Y at 15, Z at 19. Each stands two clocks: its low 25 bits and the 27 above
//                 go to O through V (12 13, 16 17, 20 21); nf: the steps of 4 it must be shifted by to fit in 32 bits
//         21..25  L = v1x X.lo + v1y Y.lo + v1w Z.lo, with the bits below the shift cleared; L >> 25 goes to O (27), its low bits against 0 (28)
//         27..33  H = v1w Z.hi + v1y Y.hi + v1x X.hi + (L >> 25): the dot's sign; 34: less 1, so that 0 shows; 35: the verdict
// A larger word is two parts, v = lo + 2^25 hi, lo the 25 low bits with their sign: the steps above are then the low parts', and the program goes on
// at 24 with the high ones (prog.py: the normals' columns 1 and 2, the dot's 1 to 3, the last of them as H)
module gpu3d_gxcull1 (
    input  logic        clk, rst,
    input  logic        we,                 // a position word of groups 0-7 is written: {group, x y z w}
    input  logic [4:0]  wa,
    input  logic [31:0] wd,
    input  logic        push,               // as gpu3d_gxcull's
    input  logic [8:0]  pg,
    input  logic [1:0]  pa,
    input  logic        land,               // (with the word's own write)
    input  logic        dead, take,
    output logic        vv, rej, fac
);
    logic        nv, tv;                    // the program works on a polygon; on the last one's end (t 0..6)
    logic        bk;                        // the polygon's half of O
    logic        bg;                        // it has a vertex past 25 bits

    // ---- the program
    logic [6:0]  nx;
    logic        last, br, f0, gv, zt, cl, ng, ld, ep, ea, vc, ve, inv, hi;
    logic [1:0]  vs, pc, pv;
    logic [5:0]  wr, rr;
`ifdef GXCULL1_WAIT_MUT
    wire         ce = 1'b1;                                                                 // (mutant: a verdict over one not taken yet)
`else
    wire         ce = !(tv && gv && vv);                                    // a verdict that finds the last one still there waits
`endif
    logic [3:0]  jw, jr, ln;                // the polygons waiting, in the tokens' order (ln: their words are in, not begun)
    wire         go   = f0 && (ln != 4'd0 || land);
    wire         kill = nv && !tv && !f0 && dead && !vv;                    // the oldest one's job is over: a verdict for it now
    wire         z    = rst || kill || gv && !nv || f0 && !go && !tv;
`ifdef GXCULL1_BR_MUT
    wire         b8   = 1'b0;                                                               // (mutant: a polygon with a larger word on the short way)
`else
    wire         b8   = br && bg;
`endif
    gpu3d_gxc_rom u_rom (.clk, .re(ce || rst), .adr((nx | {3'd0, b8, 3'd0}) & {7{!z}}), .q({nx, last, br, f0, gv, zt, cl, ng, ld, ep, ea, vs, vc, ve, inv, hi, pc, pv, wr, rr}));

    // ---- the positions, each word with a flag: it needs more than 25 bits. Row {group, z} is never written: 0
`ifdef GXCULL1_BIG_MUT
    wire         f = wd[31:24] != {8{wd[31]}} && wa[1:0] == 2'd3;                           // (mutant: a vertex's size by its w alone)
`else
    wire         f = wd[31:24] != {8{wd[31]}};
`endif
    logic [32:0] pq;
    logic [10:0] jq;
    wire  [2:0]  pk = pv[1] ? jq[5:3] : pv[0] ? jq[2:0] : jq[8:6];
    gpu3d_gxc_ram #(.W(33), .AW(5)) u_pm (.clk, .we(we && wa[1:0] != 2'd2), .waddr(wa), .wdata({f, wd}), .re(ce), .raddr({pk, pc}), .rdata(pq));
    gpu3d_lram #(.W(11), .AW(4)) u_jq (.clk, .we(push), .waddr(jw), .wdata({pa, pg}), .raddr(jr), .rdata(jq));
    logic [1:0]  at;                        // the attribute bits of the polygon whose verdict comes next
`ifdef GXCULL1_POP_MUT
    wire         pop  = ce && nv && last;                                                   // (mutant: a polygon let go stays in the queue)
`else
    wire         pop  = ce && nv && (last || kill);
`endif

    // ---- the adder: a part of P's word, less V or plus V
    logic [26:0] v;
    logic [63:0] acc;
    wire  [26:0] x = hi ? {{20{pq[31]}}, pq[31:25]} : {{3{pq[24]}}, pq[23:0]};
`ifdef GXCULL1_HI_MUT
    wire         ci = inv;                                                                  // (mutant: the low part's sign not made good in the high one)
`else
    wire         ci = inv || hi && pq[24];
`endif
    wire  [27:0] s = {1'b0, x} + {1'b0, v ^ {27{inv}}} + 28'(ci);           // (bit 27: 0 - V does not borrow, V is 0)
    always_ff @(posedge clk) if (ce && ve)
        if (vc) v <= '0;
        else case (vs)
            2'd0: v <= s[26:0];
            2'd1: v <= acc[51:25];
            2'd2: v <= {2'b00, acc[24:0]};
`ifdef GXCULL1_SX_MUT
            2'd3: v <= {2'b00, acc[24:0]};                                                  // (mutant: a normal's top part without its sign)
`else
            2'd3: v <= {{2{acc[24]}}, acc[24:0]};
`endif
        endcase

    // ---- the operands: rows by the clock that writes them, two polygons' halves; row 31 holds 1
    logic [26:0] oq;
`ifdef GXCULL1_OLD_MUT
    wire         rh = bk ^ (rr[5] && !rr[4]);                               // (mutant: L >> 25 of the next polygon's half)
`else
    wire         rh = bk ^ rr[5];
`endif
    gpu3d_gxc_ram #(.W(27), .AW(6), .ONE(1)) u_om (.clk, .we(ce), .waddr({bk ^ wr[5], wr[4:0]}), .wdata(s[26:0]), .re(ce), .raddr({rh, rr[4:0]}), .rdata(oq));

    // ---- the product and its sum
    logic [4:0]  nf;                        // a normal's bits 31 + 4 j .. 34 + 4 j are not its sign: j + 1 steps of 4
    logic [4:0]  m;                         // the low nibbles that the shift drops
`ifdef GXCULL1_FIT_MUT
    always_comb for (int j = 0; j < 5; j++) m[j] = cl && j != 0 && (nf >> j) != 5'd0;       // (mutant: the lowest nibble always kept)
`else
    always_comb for (int j = 0; j < 5; j++) m[j] = cl && (nf >> j) != 5'd0;
`endif
    always_ff @(posedge clk) if (ce && (f0 || vs[1] && !bg))
        if (f0) nf <= '0;
`ifdef GXCULL1_NF_MUT
        else for (int j = 0; j < 5; j++) nf[j] <= nf[j] || j != 4 && acc[31 + 4 * j +: 4] != {4{acc[51]}};// (mutant: a normal's top bits not looked at)
`else
        else for (int j = 0; j < 5; j++) nf[j] <= nf[j] || acc[31 + 4 * j +: 4] != {4{acc[51]}};
`endif
    gpu3d_lmacn u_p (.clk, .a(oq), .ea(ce && ea), .b({oq[26:20], oq[19:0] & ~{{4{m[4]}}, {4{m[3]}}, {4{m[2]}}, {4{m[1]}}, {4{m[0]}}}}), .eb(ce && !ea),
                     .en(ce && ep), .ld, .neg(ng), .q(acc));

    // ---- the verdict: the sign of H at t 5, of H - 1 at 6; the low bits below it were 0
    logic        z0, h0;
    wire         zero = !h0 && z0 && acc[63], pos = !h0 && !zero;
    wire         give = tv && gv && !vv;
    always_ff @(posedge clk) begin
        if (push) jw <= jw + 4'd1;
        ln <= ln + 4'(land) - 4'(go);
        if (pop) begin jr <= jr + 4'd1; at <= jq[10:9]; end
        if (ce) begin
            h0 <= acc[63];
            bg <= !f0 && (bg || pq[32]);
`ifdef GXCULL1_ZERO_MUT
            if (gv) z0 <= 1'b1; else if (zt) z0 <= s[27];                                   // (mutant: only the last column's low bits looked at)
`else
            if (gv) z0 <= 1'b1; else if (zt) z0 <= z0 && s[27];
`endif
            if (f0) nv <= go;
`ifdef GXCULL1_KILL_MUT
            if (last) begin bk <= !bk; tv <= nv; end                                        // (mutant: a polygon let go at the program's last clock gives a second verdict)
`else
            if (last) begin bk <= !bk; tv <= nv && !kill; end
`endif
            else if (gv) tv <= 1'b0;
            if (kill) nv <= 1'b0;
        end
        if (give || kill) begin vv <= 1'b1; rej <= pos ? !at[0] : !zero && !at[1]; fac <= !pos; end
        else if (take) vv <= 1'b0;
        if (rst) begin nv <= 1'b0; tv <= 1'b0; bk <= 1'b0; vv <= 1'b0; jw <= '0; jr <= '0; ln <= '0; end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst) begin
        if (take && !vv) $error("gpu3d_gxcull1: a verdict taken before it is there");
        if (we && (f0 ? go : nv) && !dead && (wa[4:2] == jq[2:0] || wa[4:2] == jq[5:3] || wa[4:2] == jq[8:6]) && !land) $error("gpu3d_gxcull1: a position word of group %0d written while it is read", wa[4:2]);
        if (4'(jw - jr) == 4'd15 && push && !pop) $error("gpu3d_gxcull1: the queue overflows");
    end
    // every verdict against the words as written: melonDS's 64-bit steps (gpu3d_gxcull's), or the exact determinant with a vertex past 25 bits. Printed at the
    // end when there was one, or with +cullmon: the polygons that got a verdict; those with such a vertex; of these, how many melonDS's steps judge otherwise,
    // and how many of them a cull shows (POLYGON_ATTR bits 7:6 not both the same)
    // (nine words: word 3 k + i is vertex k's x, y or w)
    function automatic logic signed [1:0] sg_x(input logic [287:0] v);
        logic signed [103:0] d, a, b, c;
        d = '0;
        for (int i = 0; i < 3; i++) begin
            a = 104'(signed'(v[32 * (0 + (i + 1) % 3) +: 32])); b = 104'(signed'(v[32 * (6 + (i + 2) % 3) +: 32])); c = a * b;
            a = 104'(signed'(v[32 * (0 + (i + 2) % 3) +: 32])); b = 104'(signed'(v[32 * (6 + (i + 1) % 3) +: 32])); c = c - a * b;
            a = 104'(signed'(v[32 * (3 + i) +: 32])); d = d + a * c;
        end
        sg_x = d == 0 ? 2'sd0 : d[103] ? -2'sd1 : 2'sd1;
    endfunction
    function automatic logic signed [1:0] sg_m(input logic [287:0] v);
        logic signed [63:0] a, b, c, dot, n0, n1, n2;
        logic [31:0] e, f;
        for (int i = 0; i < 3; i++) begin
            e = v[32 * (0 + (i + 1) % 3) +: 32] - v[32 * (3 + (i + 1) % 3) +: 32]; f = v[32 * (6 + (i + 2) % 3) +: 32] - v[32 * (3 + (i + 2) % 3) +: 32]; a = 64'(signed'(e)); b = 64'(signed'(f)); c = a * b;
            e = v[32 * (0 + (i + 2) % 3) +: 32] - v[32 * (3 + (i + 2) % 3) +: 32]; f = v[32 * (6 + (i + 1) % 3) +: 32] - v[32 * (3 + (i + 1) % 3) +: 32]; a = 64'(signed'(e)); b = 64'(signed'(f)); c = c - a * b;
            if (i == 0) n0 = c; else if (i == 1) n1 = c; else n2 = c;
        end
        for (int k = 0; k < 9; k++) if (n0[63:31] != {33{n0[63]}} || n1[63:31] != {33{n1[63]}} || n2[63:31] != {33{n2[63]}}) begin
            n0 = n0 >>> 4; n1 = n1 >>> 4; n2 = n2 >>> 4;
        end
        a = 64'(signed'(v[96 +: 32])); b = 64'(signed'(v[128 +: 32])); c = 64'(signed'(v[160 +: 32]));
        dot = a * n0 + b * n1 + c * n2;
        sg_m = dot == 0 ? 2'sd0 : dot[63] ? -2'sd1 : 2'sd1;
    endfunction
    logic [31:0] wm [32];                                                   // the words as written
    logic [287:0] cw, tw;                                                   // the polygon's whose words are read, the one's before it
    logic        cb, tb;
    int          mn_n = 0, mn_b = 0, mn_m = 0, mn_s = 0;
    wire  signed [1:0] sg_u = zero ? 2'sd0 : pos ? 2'sd1 : -2'sd1;
    always_comb begin
        for (int i = 0; i < 3; i++) begin
            cw[32 * (0 + i) +: 32] = wm[{jq[2:0], i == 2 ? 2'd3 : 2'(i)}]; cw[32 * (3 + i) +: 32] = wm[{jq[5:3], i == 2 ? 2'd3 : 2'(i)}]; cw[32 * (6 + i) +: 32] = wm[{jq[8:6], i == 2 ? 2'd3 : 2'(i)}];
        end
        cb = 1'b0;
        for (int k = 0; k < 9; k++) if (cw[32 * k + 24 +: 8] != {8{cw[32 * k + 31]}}) cb = 1'b1;
    end
    always_ff @(posedge clk) begin
        if (we) wm[wa] <= wd;
        if (ce && last) begin tw <= cw; tb <= cb; end
        if (!rst && give) begin
            mn_n <= mn_n + 1;
            if (tb && sg_u != sg_m(tw)) begin mn_m <= mn_m + 1; if (at[0] != at[1]) mn_s <= mn_s + 1; end
            if (tb) mn_b <= mn_b + 1;
            if (!dead && tb && sg_u != sg_x(tw)) $error("gpu3d_gxcull1: another sign than the exact determinant's");
            if (!dead && !tb && sg_u != sg_m(tw)) $error("gpu3d_gxcull1: another sign than melonDS's without a vertex past 25 bits");
        end
    end
    final if (mn_b != 0 || $test$plusargs("cullmon"))
        $display("gpu3d_gxcull1: %0d polygons, %0d with a vertex past 25 bits, %0d of them with another sign than melonDS's (%0d with one side culled)", mn_n, mn_b, mn_m, mn_s);
    // synthesis translate_on
`endif
endmodule
