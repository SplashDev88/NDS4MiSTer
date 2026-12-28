// Restoring divider, two quotient bits per clock (two radix-2 steps per
// cycle). floor(num / den) and the remainder for a QB-bit quotient
// (QB even); requires num < den << QB, which callers guarantee.
module gpu3d_div4 #(
    parameter int NW = 32,
    parameter int DW = 25,
    parameter int QB = 10,
    parameter int SPC = 2,           // radix-2 steps per clock (QB a multiple of SPC)
    // MQ: the quotient bits shift into the numerator register as its bits move out (one QB-bit register, not
    // two); q is valid once done (it holds the numerator's low bits while busy)
    parameter bit MQ = 0,
    // DH: den holds from start until done (the caller's register): no copy of it is kept
    parameter bit DH = 0,
    // NH (with MQ, NW == QB): num holds from start until done too: each step brings its bit down from num by the
    // step counter, and only the quotient's low QL bits are kept (q's bits above them read 0)
    parameter bit NH = 0,
    parameter int QL = QB
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          start,
    input  logic [NW-1:0] num,
    input  logic [DW-1:0] den,
    output logic          busy,
    output logic          done,      // one-cycle pulse
    output logic [QB-1:0] q,
    output logic [DW-1:0] r
);
    logic [DW-1:0] d_r;
    wire  [DW-1:0] d = DH ? den : d_r;
    localparam int NL = NH ? QL : QB;
    logic [NL-1:0] n_lo;             // numerator bits still to bring down (MQ: and the quotient's so far; NH: the quotient's)
    logic [QB-1:0] q_r;
    // the step counter as wide as QB / SPC needs (aa-grind 2026-12-19: was 6 bits for 5 and 16)
`ifdef G3D_D4CW_MUT
    localparam int CW = $clog2(QB / SPC + 1) - 1;    // (mutant: one bit short)
`else
    localparam int CW = $clog2(QB / SPC + 1);
`endif
    logic [CW-1:0] cnt;
    assign q = MQ ? QB'(n_lo) : q_r;
    // NH: the numerator bit of step i in the clock the counter reads c (c = QB / SPC first): num[SPC * c - 1 - i]
    function automatic nbit(input [NW-1:0] nn, input [CW-1:0] c, input int i);
`ifdef G3D_D4NH_MUT
        nbit = nn[(SPC * int'(c) - i) % NW];                // (mutant: one bit late)
`else
        nbit = nn[SPC * int'(c) - 1 - i];
`endif
    endfunction

    function automatic [DW:0] step(input [DW-1:0] rem, input b, input [DW-1:0] dd);
        // {quotient bit, new remainder}
        logic [DW:0]   sh;
        logic [DW+1:0] t;
        sh = {rem, b};
        t  = {1'b0, sh} - {2'b0, dd};
        step = t[DW+1] ? {1'b0, sh[DW-1:0]} : {1'b1, t[DW-1:0]};
    endfunction

    always_ff @(posedge clk) begin
        done <= 1'b0;
        if (rst) busy <= 1'b0;
        else if (start) begin
            busy <= 1'b1;
            d_r  <= den;
            r    <= DW'(num >> QB);
            n_lo <= NH ? '0 : NL'(num[QB-1:0]);
            q_r  <= '0;
            cnt  <= CW'(QB / SPC);
`ifndef SYNTHESIS
            if (den == 0) $error("gpu3d_div4: divide by zero");
            if ((num >> QB) >= NW'(den)) $error("gpu3d_div4: quotient overflow num=%h den=%h", num, den);
`endif
        end else if (busy) begin
            logic [DW:0] s;
            logic [DW-1:0] rr;
            logic [QB-1:0] qq;
            logic [NL-1:0] nn;
            rr = r; qq = q_r; nn = n_lo;
            for (int i = 0; i < SPC; i++) begin
                s  = step(rr, NH ? nbit(num, cnt, i) : nn[NL-1], d);
                rr = s[DW-1:0];
                qq = {qq[QB-2:0], s[DW]};
                nn = NL'({nn, MQ ? s[DW] : 1'b0});
            end
            r    <= rr;
            q_r  <= qq;
            n_lo <= nn;
            cnt  <= cnt - CW'(1);
            if (cnt == CW'(1)) begin busy <= 1'b0; done <= 1'b1; end
        end
    end
`ifndef SYNTHESIS
    logic [NW-1:0] nh_num;
    always_ff @(posedge clk) if (NH) begin
        if (start) nh_num <= num;
        else if (!rst && busy && num != nh_num) $error("gpu3d_div4 NH: num %h changed while busy (was %h)", num, nh_num);
    end
    initial if (NH && (!MQ || NW != QB || QL > QB)) $error("gpu3d_div4: NH needs MQ, NW == QB and QL <= QB");
`endif
endmodule

// floor(2^26 / n) for n = 1..512 (addr = n - 1), registered read: one
// table for (1<<18)/ylen, (1<<22)/ylen, (1<<22)/xdiff (>> 8, >> 4: exact,
// floor(floor(a/n)/m) = floor(a/(n*m))) and the exact small divisions.
module gpu3d_recip (
    input  logic        clk,
    input  logic [8:0]  addr,
    output logic [26:0] q
);
    logic [26:0] rom [0:511];
    initial for (int i = 0; i < 512; i++) rom[i] = 27'((64'd1 << 26) / 64'(i + 1));
    always_ff @(posedge clk) q <= rom[addr];
endmodule

// gpu3d_recip with two registered read ports (the span stage's and the edge
// unit's copy in one block)
module gpu3d_recip2 (
    input  logic        clk,
    input  logic [8:0]  addr_a, addr_b,
    output logic [26:0] q_a, q_b
);
    logic [26:0] rom [0:511];
    initial for (int i = 0; i < 512; i++) rom[i] = 27'((64'd1 << 26) / 64'(i + 1));
    always_ff @(posedge clk) q_a <= rom[addr_a];
    always_ff @(posedge clk) q_b <= rom[addr_b];
endmodule

// ceil(2^37 / n) for n = 0..1023 (0 for n = 0), registered read: with it,
// floor(d * f / n) = (d * f * q) >> 37 exactly for d * f < 2^27 and n < 2^10
// (the error of the rounded-up reciprocal stays below one step)
module gpu3d_lrecip (
    input  logic        clk,
    input  logic [9:0]  addr,
    output logic [37:0] q
);
    logic [37:0] rom [0:1023];
    initial begin
        rom[0] = '0;
        for (int i = 1; i < 1024; i++) rom[i] = 38'(((64'd1 << 37) + 64'(i - 1)) / 64'(i));
    end
    always_ff @(posedge clk) q <= rom[addr];
endmodule

// the same table with two registered read ports (one true-dual-port ROM in
// place of two copies): port a the span's xdiff, port b the edge's ylen
module gpu3d_lrecip2 (
    input  logic        clk,
    input  logic [9:0]  addr_a, addr_b,
    output logic [37:0] q_a, q_b
);
    logic [37:0] rom [0:1023];
    initial begin
        rom[0] = '0;
        for (int i = 1; i < 1024; i++) rom[i] = 38'(((64'd1 << 37) + 64'(i - 1)) / 64'(i));
    end
    always_ff @(posedge clk) q_a <= rom[addr_a];
    always_ff @(posedge clk) q_b <= rom[addr_b];
endmodule

// The span clamps bound n to 1..512. Edge interpolation also uses n=0.
// Address 0 denotes divisor 512 in the ROM; a registered zero flag clears
// its sole set bit for the long zero case. Low 27-bit-scale values are the
// same word shifted right 11, including powers of two.
module gpu3d_rpack (
    input  logic        clk,
    input  logic [9:0]  addr_a, addr_b,
    output logic [37:0] q_a, q_b
);
    (* ramstyle = "M10K" *) logic [37:0] rom [0:511];
    logic [37:0] raw_a, raw_b;
    logic zero_a, zero_b;
    initial begin
        rom[0] = 38'd1 << 28;
        for (int i = 1; i < 512; i++)
            rom[i] = 38'(((64'd1 << 37) + 64'(i - 1)) / 64'(i));
    end
    always_ff @(posedge clk) begin
        raw_a <= rom[addr_a[8:0]];
        raw_b <= rom[addr_b[8:0]];
        zero_a <= addr_a == 0;
        zero_b <= addr_b == 0;
    end
`ifdef G3D_RPACK_ZERO_MUT
    assign q_a = raw_a;
    assign q_b = raw_b;
`else
    assign q_a = {raw_a[37:29], raw_a[28] && !zero_a, raw_a[27:0]};
    assign q_b = {raw_b[37:29], raw_b[28] && !zero_b, raw_b[27:0]};
`endif
endmodule

// floor(2^20 / (1024 + i + 1)), i = 0..1023, registered read: the
// perspective factor's reciprocal for a denominator normalised to
// [2^24, 2^25) and indexed by its 10 bits below the leading one; it
// underestimates, so (mn * R) >> 26 is floor(256 * mn / dn) or one less
module gpu3d_frecip (
    input  logic        clk,
    input  logic        en,            // 0: q holds (the read port's clock enable)
    input  logic [9:0]  addr,
    output logic [10:0] q
);
    // 2^20 / (1025 + i) is 512..1023 for every i: bits 10 and 9 are 0 and 1,
    // so only bits 8:0 are stored (1 M10K, not 2)
    logic [8:0] rom [0:1023];
    logic [8:0] q9;
    initial for (int i = 0; i < 1024; i++) rom[i] = 9'((64'd1 << 20) / 64'(1024 + i + 1));
    always_ff @(posedge clk) if (en) q9 <= rom[addr];
    assign q = {2'b01, q9};
endmodule

// gpu3d_div4 with the quotient width chosen per division: mode 0 a 10-bit
// quotient (the edge unit), mode 1 a 32-bit one (the span stage). Shared
// by both through the owner register in gpu3d_front.
module gpu3d_div4m (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    input  logic        mode,
    input  logic [31:0] num,
    input  logic [24:0] den,
    output logic        busy,
    output logic [31:0] q,
    output logic [24:0] r
);
    logic [24:0] d;
    logic [31:0] n_lo;               // numerator bits still to bring down, MSB first
    logic [4:0]  cnt;

    function automatic [25:0] step(input [24:0] rem, input b, input [24:0] dd);
        logic [25:0] sh;
        logic [26:0] t;
        sh = {rem, b};
        t  = {1'b0, sh} - {2'b0, dd};
        step = t[26] ? {1'b0, sh[24:0]} : {1'b1, t[24:0]};
    endfunction

    always_ff @(posedge clk) begin
        if (rst) busy <= 1'b0;
        else if (start) begin
            busy <= 1'b1;
            d    <= den;
            r    <= mode ? 25'd0 : 25'(num >> 10);
            n_lo <= mode ? num : {num[9:0], 22'b0};
            q    <= '0;
            cnt  <= mode ? 5'd16 : 5'd5;
`ifndef SYNTHESIS
            if (den == 0) $error("gpu3d_div4m: divide by zero");
            if (!mode && (num >> 10) >= 32'(den)) $error("gpu3d_div4m: quotient overflow num=%h den=%h", num, den);
`endif
        end else if (busy) begin
            logic [25:0] s1, s2;
            s1 = step(r, n_lo[31], d);
            s2 = step(s1[24:0], n_lo[30], d);
            r    <= s2[24:0];
            q    <= {q[29:0], s1[25], s2[25]};
            n_lo <= {n_lo[29:0], 2'b00};
            cnt  <= cnt - 5'd1;
            if (cnt == 5'd1) busy <= 1'b0;
        end
    end
endmodule

// An unsigned product in a DSP block (Quartus multstyle on the module)
(* multstyle = "dsp" *)
module gpu3d_muld #(
    parameter int AW = 8,
    parameter int BW = 8
) (
    input  logic [AW-1:0]    a,
    input  logic [BW-1:0]    b,
    output logic [AW+BW-1:0] p
);
    assign p = (AW+BW)'(a) * (AW+BW)'(b);
endmodule

// Two alpha-blend channels in one "sum of two 18x18" DSP block (gpu3d_raster's plot blend). A channel's blend is
// src * sf + dst * df with sf + df = 32 (sf = alpha + 1, df = 31 - alpha), at most 63 * 32: 11 bits. With the two
// sources 12 bits apart in one 18-bit operand, and the two destinations the same way in the other, the block's
// one sum src_pack * sf + dst_pack * df holds channel 0's sum in bits 11:0 and channel 1's in bits 23:12, with no
// carry between them: the blended values (a sum's bits 10:5) are bits 10:5 and 22:17
(* multstyle = "dsp" *)
module gpu3d_blend2 (
    input  logic [5:0] s0, d0,      // channel 0: source, destination
    input  logic [5:0] s1, d1,      // channel 1
    input  logic [5:0] sf,          // the source's weight, alpha + 1
    input  logic [4:0] df,          // the destination's, 31 - alpha
    output logic [5:0] o0, o1
);
    logic [17:0] sp, dp;
    logic [23:0] sum;
    assign sp  = {s1, 6'd0, s0};
    assign dp  = {d1, 6'd0, d0};
    assign sum = 24'(sp) * 24'(sf) + 24'(dp) * 24'(df);
    assign o0  = sum[10:5];
`ifdef G3D_BL2_MUT
    assign o1  = sum[21:16];        // (mutant: channel 1 taken a bit low)
`else
    assign o1  = sum[22:17];
`endif
endmodule
