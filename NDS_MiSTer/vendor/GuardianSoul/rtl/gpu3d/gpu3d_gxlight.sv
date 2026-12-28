// Geometry engine lighting unit (docs/geometry-engine.md "Lighting unit (LUNIT)"): the NORMAL
// command's vertex colour, melonDS's CalculateLighting bit for bit, beside the microcoded engine.
//
// It starts when the engine pops a NORMAL entry (start, with its parameter) and writes the three
// CURCOL words through the engine's register-file write port, in cycles the engine leaves it free.
// The state it reads is snooped from the engine's register-file writes (stage M):
//   - the light blocks (LIGHT + 16 i: LDIR, LRECIP, LDL, LSL, LAL), low 20 bits, in an MLAB; the
//     shininess table (SHIN, one entry a word) in an MLAB; MEMI in flops;
//   - VEC..VEC+15, the vector matrix, low 23 bits (melonDS's normal transform is 32-bit arithmetic
//     taken from bits 22..12, so higher bits never matter);
//   - CATTR bits 0..3 (the enabled lights) and USETAB bit 0.
// While busy the engine dispatches only commands that cannot change that state (gpu3d_gxeng LUNIT),
// and the microcode waits for it before the transform reads CURCOL (ucode.py SUBV).
//
// One multiplier (12 x 24 bits signed, one DSP block) and one mirror read a cycle. Each operation
// issues in one cycle (s1: the read address), reads its data and multiplies (s2), and accumulates (s3):
//   n0..n8      the normal transform, NT[c] = sx11(sum_k NRM[k] * VEC[4k + c] bits 22..12),
//               with VB[c] = MEMI[c] << 14 beside the first three
//   per enabled light, 15 issue cycles:
//     t0..t2    DOT     dot = sum_k (LDIR[k] * NT[k]) >>> 9
//     t3        LAL0    VB[0] += AL[0]
//     t4        SQ      sq = (sx11(dot + NT[2])^2 >> 10) & 0x3FF
//     t5..t7    DIFF    VB[c] += (DL[c] * sx11(dot)) & 0xFFFFF   (dot > 0)
//     t8        RECIP   shine0 = clamp(((sq * SpecRecip) >> 8) - 512)   (0 unless dot > 0)
//     t9, t10   LAL1, LAL2
//     t11       SHIN    shine = USETAB ? SHIN[shine0 >> 2] << 1 : shine0
//     t12..t14  SPEC    VB[c] += SL[c] * shine
//   then CURCOL[c] = min(VB[c] >> 14, 31) << 12 | 0xFFF, written one word a free cycle.
// VB fits 24 bits: 31 << 14 + 4 * (0xFFFFF + 961 * 511 + 492032) < 2^24.
module gpu3d_gxlight #(
    parameter logic [10:0] A_VEC    = 11'h020,
    parameter logic [10:0] A_CATTR  = 11'h0D3,
    parameter logic [10:0] A_USETAB = 11'h0E1,
    parameter logic [10:0] A_MEMI   = 11'h161,
    parameter logic [10:0] A_CURCOL = 11'h14B,
    parameter logic [10:0] A_LIGHT  = 11'h100,
    parameter logic [10:0] A_SHIN   = 11'h180,
    parameter int LDIR = 0, LRECIP = 3, LDL = 7, LSL = 10, LAL = 13,
    parameter bit LT_M10K = 1,         // the light table, VEC and the shininess table in M10K (registered reads, as in MLAB): ~5 MLAB LABs for 3 M10K
    // LT_ONE (with LT_M10K): the three tables in one 256 x 23 M10K (1 block for 3): the schedule reads at most one of
    // them a cycle (S_NT: VEC; S_LT: the light table, but SHIN at t11), each consumed the next cycle (s2), so one
    // read port serves all three: SHIN at 0..127, the light table at 128..191, VEC at 192..207
    parameter bit LT_ONE = 1,
    // P2 (gpu3d_gxeng RF_W2's LU2): the CURCOL writes go on the register file's second write, which nothing else
    // takes while the unit is in S_FIN: one a cycle, without waiting for a cycle without we
    parameter bit P2 = 0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        we,                // the engine's register-file write (stage M)
    input  logic [10:0] wa,
    input  logic [31:0] wd,
    input  logic        start,             // a NORMAL entry popped
    input  logic        quiet,             // ... with no register-file write to the copies in flight: no S_DLY
    input  logic [29:0] nrm,               // its parameter
    input  logic        hold,              // a speculative start not yet confirmed: no CURCOL writes
    input  logic        abort,             // drop a speculative start (nothing written)
    output logic        busy,
    output logic        fin,               // S_FIN: its CURCOL writes are due (the split's front yields the write slot)
    output logic [29:0] nr,                // the normal it works on (taken at start)
    output logic        cw,                // a CURCOL write, done in a cycle without we (P2: in any cycle)
    output logic [10:0] cwa,
    output logic [31:0] cwd
);
    // ---- snooped state
    // the light blocks (4 x 16 words, the fields' low 20 bits) and the shininess table (one entry a
    // word in the register file) in MLABs; MatEmission in flops
    logic [5:0]  mra;
    logic [19:0] mrd;
    logic [6:0]  sra;
    logic [7:0]  srd, srd_c;
    logic [3:0]  vra;
    logic [22:0] vrd;
    logic [1:0]  lt_rsel;                  // LT_ONE: the s1 read, 0: the light table (mra), 1: SHIN (sra), 2: VEC (vra)
    wire         lt_hit = wa[10:6] == A_LIGHT[10:6], sh_hit = wa[10:7] == A_SHIN[10:7], vec_hit = wa[10:4] == A_VEC[10:4];
    generate if (LT_M10K && LT_ONE) begin : g_one
        // one table: the read address the s1 operation needs (lt_rsel below), the write address by region
        logic [22:0] lq;
        wire  [7:0]  lwa = sh_hit ? {1'b0, wa[6:0]} : lt_hit ? {2'b10, wa[5:0]} : {4'b1100, wa[3:0]};
        wire  [7:0]  lra = lt_rsel == 2'd1 ? {1'b0, sra} : lt_rsel == 2'd2 ? {4'b1100, vra} : {2'b10, mra};
        gpu3d_ram #(.W(23), .AW(8), .STYLE("M10K")) u_ltv (.clk, .we(we && (lt_hit || sh_hit || vec_hit)), .waddr(lwa),
                                                         .wdata(wd[22:0]), .raddr(lra), .rdata(lq));
        assign mrd = lq[19:0]; assign vrd = lq; assign srd = lq[7:0]; assign srd_c = '0;
    end else begin : g_three
    // the light blocks (4 x 16 words, the fields' low 20 bits) and the shininess table (one entry a
    // word in the register file) in MLABs; MatEmission in flops
    gpu3d_ram #(.W(20), .AW(6), .STYLE(LT_M10K ? "M10K" : "MLAB")) u_lt (.clk, .we(we && lt_hit), .waddr(wa[5:0]),
                                                    .wdata(wd[19:0]), .raddr(mra), .rdata(mrd));
    // read combinationally and registered here: a 128-deep registered-read MLAB is not inferred
    // ("unsupported read-during-write behavior", #615)
    // the shininess table read straight into srd: with LT_M10K a registered-read M10K (the same value a clock on)
    if (LT_M10K) begin : g_shm
        gpu3d_ram #(.W(8), .AW(7), .STYLE("M10K")) u_sh (.clk, .we(we && sh_hit), .waddr(wa[6:0]),
                                                      .wdata(wd[7:0]), .raddr(sra), .rdata(srd));
        assign srd_c = '0;
    end else begin : g_shl
        gpu3d_lram #(.W(8), .AW(7)) u_sh (.clk, .we(we && sh_hit), .waddr(wa[6:0]),
                                          .wdata(wd[7:0]), .raddr(sra), .rdata(srd_c));
        always_ff @(posedge clk) srd <= srd_c;
    end
    gpu3d_ram #(.W(23), .AW(4), .STYLE(LT_M10K ? "M10K" : "MLAB")) u_vec (.clk, .we(we && vec_hit), .waddr(wa[3:0]),
                                                     .wdata(wd[22:0]), .raddr(vra), .rdata(vrd));
    end endgenerate
    logic [4:0]  memi [3];
    always_ff @(posedge clk)
        for (int c = 0; c < 3; c++) if (we && wa == A_MEMI + 11'(c)) memi[c] <= wd[4:0];
    logic [3:0]  lmask;
    always_ff @(posedge clk) begin
        if (we && wa == A_CATTR) lmask <= wd[3:0];
        if (we && wa == A_USETAB) ut <= wd[0];
    end

    // a light whose specular words are all zero adds nothing in SPEC, so its RECIP, SHIN and SPEC go; with the
    // dot <= 0 no DIFF adds, and without the shininess table no SPEC does either (shine is 0)
    logic [2:0]  sl_z [4];
    always_ff @(posedge clk)
        if (we && wa[10:6] == A_LIGHT[10:6] && wa[3:0] >= 4'(LSL) && wa[3:0] < 4'(LSL + 3))
            sl_z[wa[5:4]][wa[3:0] - 4'(LSL)] <= wd[9:0] == 10'd0;

    // ---- operations
    typedef enum logic [3:0] {K_NONE, K_NT, K_DOT, K_LAL, K_SQ, K_DIFF, K_RECIP, K_SHIN, K_SPEC} kind_t;

    typedef enum logic [2:0] {S_IDLE, S_DLY, S_NT, S_LT, S_FIN} st_t;
    st_t         st;
    logic [3:0]  cnt;                      // the step within S_NT (0..8), S_LT (0..14), S_DLY, S_FIN
    logic [3:0]  rm;                       // lights still to do
    logic [1:0]  li;                       // the current light

    // s1: this cycle's operation
    kind_t       k1;
    logic [1:0]  c1;                       // colour channel (S_NT: NT's channel) or DOT's component
    logic [1:0]  kn1;                      // S_NT: the normal component
    // the lowest light still to do (rm & -rm), by bit tests: no negate
`ifdef GXLIGHT_LNX_MUT
    wire  [3:0]  lnext_oh = {rm[3] && rm[1:0] == 2'd0, rm[2] && rm[1:0] == 2'd0, rm[1] && !rm[0], rm[0]};  // (mutant: rm[2] not tested for light 3)
`else
    wire  [3:0]  lnext_oh = {rm[3] && rm[2:0] == 3'd0, rm[2] && rm[1:0] == 2'd0, rm[1] && !rm[0], rm[0]};
`endif
    wire  [1:0]  lnext = lnext_oh[1] ? 2'd1 : lnext_oh[2] ? 2'd2 : lnext_oh[3] ? 2'd3 : 2'd0;
    wire  [5:0]  lb = {li, 4'd0};
    logic [8:0]  shine0;
    // SQ's sq (sqv) and SHIN's shine in one register: a light's sq is taken at t4's s3 and read by RECIP (t8's s2), its
    // shine taken at SHIN (t11's s2) and read by SPEC (t12..t14's s2), so sq's reads end before shine is taken, and the
    // next light's SQ comes after this one's SPEC (a skipped SHIN leaves no SPEC to read it); an abort or reset lets the
    // operations in flight finish, two clocks, and the next start waits S_DLY and S_NT
    logic [9:0]  sqsh;
    wire  [8:0]  shine = sqsh[8:0];
    logic [1:0]  nc, nk;                   // S_NT: cnt / 3 and cnt % 3, counted (no divider)
    always_comb begin
        k1 = K_NONE; c1 = 2'd0; kn1 = 2'd0; mra = 6'd0; vra = 4'd0; sra = shine0[8:2];
        if (st == S_NT) begin
            k1 = K_NT;
            c1 = nc;
            kn1 = nk;
            vra = {kn1, c1};                               // VEC[4k + c]
        end else if (st == S_LT) begin
            case (cnt)
                4'd0, 4'd1, 4'd2: begin k1 = K_DOT; c1 = cnt[1:0]; mra = lb + 6'(LDIR) + {4'd0, cnt[1:0]}; end
                4'd3:  begin k1 = K_LAL; c1 = 2'd0; mra = lb + 6'(LAL); end
                4'd4:  k1 = K_SQ;
                4'd5, 4'd6, 4'd7: begin k1 = K_DIFF; c1 = 2'(cnt - 4'd5); mra = lb + 6'(LDL) + {4'd0, c1}; end
                4'd8:  begin k1 = K_RECIP; mra = lb + 6'(LRECIP); end
                4'd9:  begin k1 = K_LAL; c1 = 2'd1; mra = lb + 6'(LAL) + 6'd1; end
                4'd10: begin k1 = K_LAL; c1 = 2'd2; mra = lb + 6'(LAL) + 6'd2; end
                4'd11: k1 = K_SHIN;                        // sra: shine0 >> 2
                default: begin k1 = K_SPEC; c1 = 2'(cnt - 4'd12); mra = lb + 6'(LSL) + {4'd0, c1}; end
            endcase
        end
    end

    assign lt_rsel = st == S_NT ? 2'd2 : st == S_LT && cnt == 4'd11 ? 2'd1 : 2'd0;

    // ---- sequencer
    logic [2:0] wn;                        // S_FIN: CURCOL words written
    logic       pos;                       // dot > 0
    logic       ut;
    wire        sk_sp = &sl_z[li] || (!pos && !ut);
    always_ff @(posedge clk) begin
        if (rst || abort) begin
            st <= S_IDLE; cnt <= 4'd0;
        end else case (st)
            S_IDLE: if (start) begin
                        st <= quiet ? S_NT : S_DLY; cnt <= 4'd0; nr <= nrm; rm <= quiet ? lmask : 4'd0; nc <= 2'd0; nk <= 2'd0;
                    end
            // three cycles for the register-file writes before the NORMAL to land in the copies
            S_DLY:  begin
                        cnt <= cnt + 4'd1; nc <= 2'd0; nk <= 2'd0;
                        if (cnt == 4'd2) begin st <= S_NT; cnt <= 4'd0; rm <= lmask; end
                    end
            S_NT:   begin
                        cnt <= cnt + 4'd1;
                        nk <= nk == 2'd2 ? 2'd0 : nk + 2'd1;
                        if (nk == 2'd2) nc <= nc + 2'd1;
                        if (cnt == 4'd8) begin
                            cnt <= 4'd0;
                            if (rm != 4'd0) begin st <= S_LT; li <= lnext; rm <= rm & ~lnext_oh; end
                            else st <= S_FIN;
                        end
                    end
            S_LT:   begin
                        cnt <= cnt + 4'd1;
                        // (dot is in its register from cnt 5 on: DOT's last product, issued at 2, lands at 4)
                        if (cnt == 4'd5 && !pos) cnt <= sk_sp ? 4'd9 : 4'd8;
                        if (cnt == 4'd7 && sk_sp) cnt <= 4'd9;
                        if (cnt == 4'd14 || (cnt == 4'd10 && sk_sp)) begin
                            cnt <= 4'd0;
                            if (rm != 4'd0) begin li <= lnext; rm <= rm & ~lnext_oh; end
                            else st <= S_FIN;
                        end
                    end
            // two cycles for the last operations to drain, then the three writes
            S_FIN:  begin
                        if (cnt < 4'd2) cnt <= cnt + 4'd1;
                        else if (wn == 3'd3) st <= S_IDLE;
                    end
            default: st <= S_IDLE;
        endcase
    end
    assign busy = st != S_IDLE;
    assign fin = st == S_FIN;

    // ---- s2: data, multiply
    kind_t       k2, k3;
    logic [1:0]  c2, c3, kn2, kn3;
    logic signed [10:0] ntv [3];           // NT
    // NT's sum (nacc, S_NT) and DOT's (dot, S_LT) in one register with one adder: the normal transform's products
    // accumulate at s3 in S_NT only, DOT's in S_LT only, and S_LT starts after S_NT's last issue (its s3 two clocks
    // on, before DOT's first s3); every reader of dot is an S_LT operation of the light whose DOT wrote it (SQ at t5,
    // DIFF's s3 by t9, RECIP's s3 at t10, the skips at t5..t10), and NT's first product of a normal starts from 0
    // (kn3 0), as DOT's (c3 0): neither reads what the other left
    logic [22:0] nd;
    wire         nd_dot = k3 == K_DOT;
`ifdef GXLIGHT_ND_MUT
    wire         nd_clr = kn3 == 2'd0;                                       // (mutant: DOT clears by NT's step)
`else
    wire         nd_clr = nd_dot ? c3 == 2'd0 : kn3 == 2'd0;
`endif
    wire  signed [15:0] dot = nd[15:0];
    wire  [9:0]  sqv = sqsh;
    wire  signed [10:0] dd  = dot[10:0];                     // diffdot = sx11(dot)
    wire  signed [15:0] d2s = dot + 16'(ntv[2]);
    wire  signed [10:0] d2  = d2s[10:0];                     // sx11(dot + NT[2])
    assign       pos = dot > 16'sd0;
    logic signed [11:0] ma;
    logic signed [23:0] mb;
    logic signed [35:0] p;
    wire  [22:0] nsum = (nd_clr ? 23'd0 : nd) + (nd_dot ? 23'(p[24:9]) : p[22:0]);   // (DOT: bits 15:0, mod 2^16)
    always_comb begin
        ma = '0; mb = '0;
        case (k2)
            K_NT:    begin ma = 12'(signed'(nr[10 * kn2 +: 10])); mb = {1'b0, vrd}; end
            K_DOT:   begin ma = 12'(signed'(mrd[10:0])); mb = 24'(ntv[c2]); end
            K_SQ:    begin ma = 12'(d2); mb = 24'(d2); end
            K_DIFF:  begin ma = {2'b0, mrd[9:0]}; mb = 24'(dd); end
            K_RECIP: begin ma = {2'b0, sqv}; mb = 24'(signed'(mrd[19:0])); end
            K_SPEC:  begin ma = {2'b0, mrd[9:0]}; mb = {15'd0, shine}; end
            default: ;
        endcase
    end
    always_ff @(posedge clk) begin
        k2 <= k1; c2 <= c1; kn2 <= kn1;
        k3 <= k2; c3 <= c2; kn3 <= kn2;
        p <= ma * mb;
    end

    // ---- s3 (s2 for the operations without a multiply): accumulate
    logic [23:0] vb [3];
    // RECIP's clamp of sh8 = (p >>> 8) - 512, s14 = sh8[13:0], without the subtract or compares: sh8 < 0 is p >>> 8
    // below 512 (p negative, or p[34:17] all zero); s14 is {t - 1, p[16:8]} with t = p[21:17], so s14 < 0 is t 0 or
    // above 16, and s14 > 511 (not negative) is t 2..16: shine0 is 0, 511, or p[16:8] at t 1
    wire  [4:0]  t17  = p[21:17];
`ifdef GXLIGHT_SH8_MUT
    wire         sh8n = p[35] || p[34:18] == 17'd0;                // (mutant: p[17] left out of the zero test)
`else
    wire         sh8n = p[35] || p[34:17] == 18'd0;
`endif
    wire         s14n = t17 == 5'd0 || (t17[4] && t17[3:0] != 4'd0);
    wire         s14s = t17 != 5'd1;
    logic [2:0]  vb_ld, vb_al, vb_pr;      // VB[c] = MEMI << 14, += AL, += the DIFF/SPEC product
    always_comb
        for (int c = 0; c < 3; c++) begin
            // (S_NT's first three steps, n0..n2, also load VB[kn] = MEMI[kn] << 14: cnt < 3 is NT's channel c 0, as
            // c and kn count cnt / 3 and cnt % 3, so no flag of its own)
`ifdef GXLIGHT_M2_MUT
            vb_ld[c] = k2 == K_NT && c2 == 2'd3 && kn2 == 2'(c);                // (mutant: no MEMI load: VB keeps the last normal's sum)
`else
            vb_ld[c] = k2 == K_NT && c2 == 2'd0 && kn2 == 2'(c);
`endif
            vb_al[c] = k2 == K_LAL && c2 == 2'(c);
            vb_pr[c] = ((k3 == K_DIFF && pos) || k3 == K_SPEC) && c3 == 2'(c);
        end
    always_ff @(posedge clk) begin
        // the normal transform: three products a channel, mod 2^23; NT = bits 22..12, signed
        if (k3 == K_NT || nd_dot) nd <= nsum;
        if (k3 == K_NT && kn3 == 2'd2) ntv[c3] <= signed'(nsum[22:12]);
`ifdef GXLIGHT_SQSH_MUT
        if (k3 == K_SQ || k3 == K_DIFF) sqsh <= p[19:10];          // (mutant: DIFF's products land on sq before RECIP)
`else
        if (k3 == K_SQ) sqsh <= p[19:10];
`endif
        if (k3 == K_RECIP)
            shine0 <= !pos || sh8n || s14n ? 9'd0 : s14s ? 9'd511 : p[16:8];
        if (k2 == K_SHIN) sqsh[8:0] <= ut ? {srd, 1'b0} : shine0;
        // one adder a channel: VB = MEMI << 14 (as 0 + it), VB += AL, VB += the DIFF/SPEC product; the schedule never
        // has two of them on one channel in a cycle (LAL at t3/t9/t10 in s2, DIFF t5..t7 and SPEC t12..t14 in s3,
        // the MEMI load in S_NT; checked below; docs/space-cg.md)
        for (int c = 0; c < 3; c++)
            if (vb_ld[c] || vb_al[c] || vb_pr[c])
                vb[c] <= (vb_ld[c] ? {5'd0, memi[c], 14'd0} : vb[c]) +
                         (vb_ld[c] ? 24'd0 : vb_al[c] ? {5'd0, mrd[18:0]} : {4'd0, p[19:0]});
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    // no write to the snooped words from the clock after a quiet start on (lmask: from that clock itself), or from
    // S_NT's first clock after S_DLY, until the last read (S_FIN); but in S_NT the light table, the shininess table and
    // its enable may still be written: S_NT reads VEC and MEMI only, S_LT reads the tables from its first clock on, and
    // a read sees every write before it (DIF_AMB's last word, light 3's ambient product, lands in S_NT's first clock:
    // sm64-title)
    wire sn_tab = lt_hit || sh_hit || wa == A_USETAB;
    wire sn_hit = vec_hit || (wa >= A_MEMI && wa < A_MEMI + 11'd3) || (sn_tab && st == S_LT);
    always_ff @(posedge clk)
        if (!rst && we && (((st == S_NT || st == S_LT) && (sn_hit || wa == A_CATTR)) || (st == S_IDLE && start && quiet && wa == A_CATTR)))
            $error("gpu3d_gxlight: a write to a snooped word (%03x) under a running NORMAL", wa);
    // synthesis translate_on
    // synthesis translate_off
    always_ff @(posedge clk)
        for (int c = 0; c < 3; c++)
            if (!rst && 2'(vb_ld[c]) + 2'(vb_al[c]) + 2'(vb_pr[c]) > 2'd1)
                $error("gpu3d_gxlight: two VB updates of channel %0d in one cycle (ld %b al %b pr %b)", c, vb_ld[c], vb_al[c], vb_pr[c]);
    // synthesis translate_on
`endif

    // ---- CURCOL writes
    wire  [9:0]  vt = vb[wn[1:0]][23:14];
    assign cw  = st == S_FIN && cnt == 4'd2 && wn != 3'd3 && !hold;
    assign cwa = A_CURCOL + {9'd0, wn[1:0]};
    assign cwd = {15'd0, vt > 10'd31 ? 5'd31 : vt[4:0], 12'hFFF};
    always_ff @(posedge clk) begin
        if (st != S_FIN) wn <= 3'd0;
        else if (cw && (P2 || !we)) wn <= wn + 3'd1;
    end
endmodule

// gpu3d_gxlight2: the lighting unit on clk_2x (gpu3d_gxeng LU2X), the same colours as gpu3d_gxlight from the same one multiplier and
// one table block, pumped, with consecutive lights overlapped: 9 ticks for the normal transform, then a light every 11 ticks (14.9 ns
// is two), about 20 clocks for one light and 37 for four (gpu3d_gxlight: 29 and 74).
// It needs a quiet start (no write to what it reads from the clock after the start on, but to the light and shininess tables in the next
// three) and its colour writes on the register file's second write port (P2).
//
// The table (256 x 40, written on clk, read on clk_2x with an output register): the shininess table at 0..127, the light blocks at
// 128..191, VEC at 192..207; a light's AL, DL and SL of a channel in one word ({SL, DL, AL}, byte lanes of 10), so that DIFF's read
// brings AL too.
// An operation issues at tick i (the read address), has its data and takes its operands at i + 2, multiplies at i + 3 and accumulates at
// i + 4; a light's ticks from its first (the next light's first is its 11th):
//   0..2 DOT, 5 SQ, 9 RECIP, 10 14 15 DIFF (with AL at i + 2), 16 SHIN (beside the next light's SQ: one reads, one multiplies),
//   17..19 SPEC.
// Nothing is skipped: a light behind the surface adds AL, zero DIFFs and SPEC with shininess 0 (or the table's entry 0), as melonDS's
module gpu3d_gxlight2 #(
    parameter bit TSP2 = 1'b0,             // timing only: nr loads whenever the unit is idle, not by the late start
    parameter logic [10:0] A_VEC    = 11'h020,
    parameter logic [10:0] A_CATTR  = 11'h0D3,
    parameter logic [10:0] A_USETAB = 11'h0E1,
    parameter logic [10:0] A_MEMI   = 11'h161,
    parameter logic [10:0] A_CURCOL = 11'h14B,
    parameter logic [10:0] A_LIGHT  = 11'h100,
    parameter logic [10:0] A_SHIN   = 11'h180,
    parameter int LDIR = 0, LRECIP = 3, LDL = 7, LSL = 10, LAL = 13,
    // LMF (gpu3d_gxeng BEGF): the light mask from the front at each BEGIN's pop (lm_we, lm_d: POLYGON_ATTR's bits 0-3 as the
    // front last popped them), not from the microcode's CATTR word, which a BEGIN the front takes writes later, in order with
    // the polygon jobs
    parameter bit LMF = 1'b0
) (
    input  logic        clk, clk_2x, rst,
    input  logic        lm_we,             // LMF: a BEGIN's pop
    input  logic [3:0]  lm_d,
    input  logic        we,                // the snooped register-file write (clk)
    input  logic [10:0] wa,
    input  logic [31:0] wd,
    input  logic        start,             // a NORMAL's pop, with its parameter
    input  logic [29:0] nrm,
    input  logic        hold,              // the last colour is still being read: the writes wait
    output logic        busy,
    output logic        fin,               // a CURCOL write is due in the next clock
    output logic [29:0] nr,
    output logic        cw,
    output logic [10:0] cwa,
    output logic [31:0] cwd
);
    // ---- clk: the snooped state, the start, the three colour writes
    wire         lt_hit = wa[10:6] == A_LIGHT[10:6], sh_hit = wa[10:7] == A_SHIN[10:7], vec_hit = wa[10:4] == A_VEC[10:4];
    wire         dl_w = lt_hit && wa[3:0] >= 4'(LDL) && wa[3:0] < 4'(LDL + 3), sl_w = lt_hit && wa[3:0] >= 4'(LSL) && wa[3:0] < 4'(LSL + 3);
    wire  [3:0]  lw  = dl_w ? wa[3:0] + 4'(LAL - LDL) : sl_w ? wa[3:0] + 4'(LAL - LSL) : wa[3:0];
    wire  [7:0]  lwa = sh_hit ? {1'b0, wa[6:0]} : lt_hit ? {2'b10, wa[5:4], lw} : {4'b1100, wa[3:0]};
    wire  [3:0]  lbe = sl_w ? 4'b1000 : dl_w ? 4'b0100 : vec_hit ? 4'b0111 : 4'b0011;
    wire  [39:0] lwd = {wd[9:0], vec_hit ? {7'd0, wd[22:20]} : wd[9:0], wd[19:0]};
    logic [7:0]  lra;
    logic [39:0] q;
    gpu3d_gxlram u_ltv (.clk, .clk_2x, .we(we && (lt_hit || sh_hit || vec_hit)), .wa(lwa), .be(lbe), .wd(lwd), .ra(lra), .q);
    logic [4:0]  memi [3];
    logic [3:0]  lmask;
    logic        ut, fin2;
    // (start_q alone is taken at the middle clk_2x edge: build_ds.sh times it there. What else clk launches is read a whole clock or more
    // after it can have changed, as the clk -> clk_2x multicycle asks: nr, ut and the table later, lmask not written at the start, memi a tick on)
    (* preserve *) logic start_q;
    logic [3:0]  fs;                       // the last clocks: the colour's first channel taken, then the three writes
    logic [4:0]  cw5;
    logic [23:0] vb [3];
    wire  [9:0]  vt = (fs[0] ? vb[0][23:14] : 10'd0) | (fs[1] ? vb[1][23:14] : 10'd0) | (fs[2] ? vb[2][23:14] : 10'd0);
    always_ff @(posedge clk) begin
        for (int c = 0; c < 3; c++) if (we && wa == A_MEMI + 11'(c)) memi[c] <= wd[4:0];
        if (LMF ? lm_we : we && wa == A_CATTR) lmask <= LMF ? lm_d : wd[3:0];
        if (LMF && rst) lmask <= 4'd0;
        if (we && wa == A_USETAB) ut <= wd[0];
        start_q <= !rst && start;
`ifdef GXL2_NRF_MUT
        if (TSP2 || start) nr <= nrm;                              // (mutant: under a NORMAL at work too)
`else
        if (TSP2 ? !busy : start) nr <= nrm;                       // (TSP2: no NORMAL at work: nothing reads nr until a start, and no start comes while busy)
`endif
        busy <= !rst && (start || busy && !fs[3]);
        // (fin2 falls in start_q's first half)
        fs <= rst ? 4'd0 : {fs[2:0], fin2 && busy && fs == 4'd0 && !hold};
        cw5 <= vt > 10'd31 ? 5'd31 : vt[4:0];
    end
    assign fin = |fs[2:0];
    assign cw  = |fs[3:1];
    assign cwa = A_CURCOL + {9'd0, fs[3], fs[2]};
    assign cwd = {15'd0, cw5, 12'hFFF};

    // ---- clk_2x: the issue
    typedef enum logic [2:0] {K_NONE, K_NT, K_DOT, K_SQ, K_DIFF, K_RECIP, K_SPEC} kind_t;
    typedef enum logic [1:0] {S_IDLE, S_NT, S_LT} st_t;
    st_t         st;
    logic [3:0]  sl;                       // S_LT: the tick, 0..10
    logic [1:0]  nc, nk;                   // S_NT: the channel, the normal's component
    logic [3:0]  rm;                       // lights not yet begun
    logic [1:0]  li, lp;                   // the light begun at the last tick 0, and the one before it
    logic        cv, pv;                   // they are there
    wire  [3:0]  lnext_oh = {rm[3] && rm[2:0] == 3'd0, rm[2] && rm[1:0] == 2'd0, rm[1] && !rm[0], rm[0]};
    wire  [1:0]  lnext = {lnext_oh[3] || lnext_oh[2], lnext_oh[3] || lnext_oh[1]};
    kind_t       k0, k1, k2, k3, k4;       // at issue; the read; the operands; the product; the sum
    logic [1:0]  c0, c1, c2, c3, c4, n1, n2, n3, n4;
    logic        sh0, sh1, sh2;            // SHIN, issue to its data
    logic [8:0]  shine0, shine;
    always_comb begin
        k0 = K_NONE; c0 = 2'd0; sh0 = 1'b0; lra = {2'b10, li, 4'(LDIR)};
        if (st == S_NT) begin
            k0 = K_NT; c0 = nc; lra = {4'b1100, nk, nc};
        end else if (st == S_LT) case (sl)
            4'd0, 4'd1, 4'd2: begin k0 = K_DOT; c0 = sl[1:0]; lra = {2'b10, li, 4'(LDIR) + {2'd0, sl[1:0]}}; end
`ifdef GXL2_LP_MUT
            4'd3, 4'd4: begin k0 = pv ? K_DIFF : K_NONE; c0 = {sl[2], sl[0]}; lra = {2'b10, li, 4'(LAL) + {2'd0, sl[2], sl[0]}}; end   // (mutant: the next light's colours)
`else
            4'd3, 4'd4: begin k0 = pv ? K_DIFF : K_NONE; c0 = {sl[2], sl[0]}; lra = {2'b10, lp, 4'(LAL) + {2'd0, sl[2], sl[0]}}; end
`endif
            4'd5:  begin k0 = K_SQ; sh0 = 1'b1; lra = {1'b0, shine0[8:2]}; end
            4'd6, 4'd7, 4'd8: begin k0 = pv ? K_SPEC : K_NONE; c0 = {sl[3], sl[0]}; lra = {2'b10, lp, 4'(LAL) + {2'd0, sl[3], sl[0]}}; end
            4'd9:  begin k0 = K_RECIP; lra = {2'b10, li, 4'(LRECIP)}; end
            default: begin k0 = cv ? K_DIFF : K_NONE; c0 = 2'd0; lra = {2'b10, li, 4'(LAL)}; end
        endcase
    end
    wire go = st == S_IDLE && start_q;
    wire ld = st == S_NT && nc == 2'd0 && nk == 2'd0;
    always_ff @(posedge clk_2x) begin
        if (rst) begin st <= S_IDLE; fin2 <= 1'b0; end
        else case (st)
            S_IDLE: if (start_q) begin st <= S_NT; fin2 <= 1'b0; end
            S_NT:   if (nc == 2'd2 && nk == 2'd2) begin
                        st <= rm != 4'd0 ? S_LT : S_IDLE;
                        fin2 <= rm == 4'd0;
                    end
            // (the last light's SPEC 2 issues: its channel 0 is final three ticks on, before the clock that takes it)
            S_LT:   if (sl == 4'd8 && pv && !cv) begin st <= S_IDLE; fin2 <= 1'b1; end
            default: st <= S_IDLE;
        endcase
        if (go) begin rm <= lmask; nc <= 2'd0; nk <= 2'd0; end
        else if (st == S_NT) begin
            nk <= nk == 2'd2 ? 2'd0 : nk + 2'd1;
            if (nk == 2'd2) nc <= nc + 2'd1;
        end
        if (st == S_LT) sl <= sl == 4'd10 ? 4'd0 : sl + 4'd1; else sl <= 4'd0;
        if (st == S_NT && nc == 2'd2 && nk == 2'd2 || st == S_LT && sl == 4'd10) begin
            pv <= st == S_LT && cv; lp <= li; cv <= rm != 4'd0; li <= lnext; rm <= rm & ~lnext_oh;
        end
    end

    // ---- the operands, the product
    logic signed [10:0] ntv [3];
    logic        ntl;                      // nd holds a component of the turned normal, c5's
    logic [1:0]  c5;
    logic [22:0] nd;                       // NT's sum, DOT's
    wire  signed [15:0] dot = nd[15:0];
    wire  signed [15:0] d2s = dot + 16'(ntv[2]);
    wire  signed [10:0] d2  = d2s[10:0];
    logic signed [10:0] dd;                // diffdot, 0 when the light is behind (taken with SQ's operands, before the next DOT)
    logic        pos;
    logic [9:0]  sq;
    logic signed [11:0] ma, ma_n;
    logic signed [23:0] mb, mb_n;
    logic signed [35:0] p;
    always_comb begin
        ma_n = '0; mb_n = '0;
        case (k2)
            K_NT:    begin ma_n = 12'(signed'(nr[10 * n2 +: 10])); mb_n = {1'b0, q[22:0]}; end
            // (the first light's component 2 is read in the tick it goes to ntv)
`ifdef GXL2_NTL_MUT
            K_DOT:   begin ma_n = 12'(signed'(q[10:0])); mb_n = 24'(ntv[c2]); end        // (mutant: the last normal's)
`else
            K_DOT:   begin ma_n = 12'(signed'(q[10:0])); mb_n = 24'(ntl ? signed'(nd[22:12]) : ntv[c2]); end
`endif
            K_SQ:    begin ma_n = 12'(d2); mb_n = 24'(d2); end
            K_DIFF:  begin ma_n = {2'b0, q[29:20]}; mb_n = 24'(dd); end
            K_RECIP: begin ma_n = {2'b0, sq}; mb_n = 24'(signed'(q[19:0])); end
            K_SPEC:  begin ma_n = {2'b0, q[39:30]}; mb_n = {15'd0, shine}; end
            default: ;
        endcase
    end
    wire         first = k4 == K_DOT ? c4 == 2'd0 : n4 == 2'd0;
    wire  [22:0] nsum = (first ? 23'd0 : nd) + (k4 == K_DOT ? 23'(p[24:9]) : p[22:0]);
    // RECIP's clamp: see gpu3d_gxlight
    wire         sh8n = p[35] || p[34:17] == 18'd0;
    wire  [4:0]  t17  = p[21:17];
    wire         s14n = t17 == 5'd0 || (t17[4] && t17[3:0] != 4'd0);
    always_ff @(posedge clk_2x) begin
        k1 <= k0; k2 <= k1; k3 <= k2; k4 <= k3;
        c1 <= c0; c2 <= c1; c3 <= c2; c4 <= c3;
        n1 <= nk; n2 <= n1; n3 <= n2; n4 <= n3;
        sh1 <= sh0; sh2 <= sh1;
        if (rst) begin k1 <= K_NONE; k2 <= K_NONE; k3 <= K_NONE; k4 <= K_NONE; end
        ma <= ma_n; mb <= mb_n;
        p <= ma * mb;
        if (k2 == K_SQ) begin
            pos <= dot > 16'sd0;
            dd <= dot > 16'sd0 ? dot[10:0] : 11'sd0;
        end
        if (sh2) shine <= ut ? {q[7:0], 1'b0} : shine0;
        if (k4 == K_NT || k4 == K_DOT) nd <= nsum;
        // (a tick after the sum's register: geo10 #4144, the product -> the sum -> ntv -0.198 ns)
        ntl <= k4 == K_NT && n4 == 2'd2; c5 <= c4;
        if (ntl) ntv[c5] <= signed'(nd[22:12]);
        if (k4 == K_SQ) sq <= p[19:10];
        if (k4 == K_RECIP)
`ifdef GXL2_POS_MUT
            shine0 <= sh8n || s14n ? 9'd0 : t17 != 5'd1 ? 9'd511 : p[16:8];              // (mutant: a light behind the surface shines)
`else
            shine0 <= !pos || sh8n || s14n ? 9'd0 : t17 != 5'd1 ? 9'd511 : p[16:8];
`endif
        // one adder a channel: the emission at NT's first tick, AL with DIFF's data, the products; never two in a tick (checked)
        for (int c = 0; c < 3; c++) begin
            logic al, pr;
            al = k2 == K_DIFF && c2 == 2'(c);
            pr = (k4 == K_DIFF || k4 == K_SPEC) && c4 == 2'(c);
            if (ld) vb[c] <= {5'd0, memi[c], 14'd0};
            else if (al || pr) vb[c] <= vb[c] + (al ? {5'd0, q[18:0]} : {4'd0, p[19:0]});
`ifndef SYNTHESIS
            // synthesis translate_off
            if (!rst && al && pr || ld && (al || pr)) $error("gpu3d_gxlight2: two VB updates of channel %0d in one tick", c);
            // synthesis translate_on
`endif
        end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk_2x) if (!rst && ntl && k2 == K_DOT && c2 != c5) $error("gpu3d_gxlight2: a DOT of component %0d while %0d is stored", c2, c5);
    logic [2:0] sb;                        // clocks since the start
    always_ff @(posedge clk) begin
        sb <= start ? 3'd0 : sb == 3'd7 ? sb : sb + 3'd1;
        if (!rst && start && busy) $error("gpu3d_gxlight2: a start while busy");
        if (!rst && we && busy && !fs[0] && fs == 4'd0 &&
            (vec_hit || (wa >= A_MEMI && wa < A_MEMI + 11'd3) || !LMF && wa == A_CATTR || ((lt_hit || sh_hit || wa == A_USETAB) && sb > 3'd3)))
            $error("gpu3d_gxlight2: a write to %03x under a running NORMAL (clock %0d)", wa, sb);
        if (!rst && (LMF ? lm_we : we && wa == A_CATTR) && start) $error("gpu3d_gxlight2: the light mask written at the start");
        if (!rst && LMF && lm_we && busy) $error("gpu3d_gxlight2: the light mask written while the unit works");
    end
    // synthesis translate_on
`endif
endmodule

// gpu3d_gxlight3: gpu3d_gxlight2 with NORMALs and their lights overlapped (gpu3d_gxeng LPIPE): the same colours, a NORMAL with n
// lights every 9 + 7 n ticks of clk_2x (n 0: as 1), its latency 9 + 7 (n + 2) + 7. The one DSP block as two 18 x 19 multipliers.
//
// The issue is a sequence of slots of 7 ticks, each with three lights at work (st0 the newest); a NORMAL's transform (NT, 9 ticks) goes
// between two slots, and everything held between ticks belongs to a light by its slot, not by the clock, so the pause changes nothing:
//   tick  st0 (l)        st1 (l-1)           st2 (l-2)
//    0    DOT 0          SQ
//    1,2  DOT 1, 2 (with the light's SpecRecip in the word of DIR 2)
//    3                   RECIP (sq * recip)  SHIN's read
//    4..6                                    COL 0..2: AL, DIFF (half 0) and SPEC (half 1) of a channel
//   half 0: NT's low 18 matrix bits, DOT, DIFF; half 1: NT's high 5, SQ, RECIP, SPEC
// A NORMAL is taken (rdy) once the last one's transform has read its parameter; its light mask is taken with it. The colour goes to vo
// when its last light is in, and from there to CURCOL in order, held while a vertex still has to queue the colour before (hold)
// LST (gpu3d_gxeng LSTATE): DIF_AMB, SPE_EMI, LIGHT_COLOR and LIGHT_VECTOR come from the front as they pop, not as the microcode's
// words: the materials in registers, the light colours in the RAM, and each product of the two formed for the tick that uses it
// (DL, SL, AL: 5 x 5 bits); a LIGHT_VECTOR is NT over its parameter, its negated result the direction, and a divider's 19 ticks
module gpu3d_gxlight3 #(
    parameter logic [10:0] A_VEC    = 11'h020,
    parameter logic [10:0] A_CATTR  = 11'h0D3,
    parameter logic [10:0] A_USETAB = 11'h0E1,
    parameter logic [10:0] A_MEMI   = 11'h161,
    parameter logic [10:0] A_CURCOL = 11'h14B,
    parameter logic [10:0] A_LIGHT  = 11'h100,
    parameter logic [10:0] A_SHIN   = 11'h180,
    parameter int LDIR = 0, LRECIP = 3, LDL = 7, LSL = 10, LAL = 13,
    parameter bit LMF = 1'b0,
    parameter bit LST = 1'b0,              // the materials, light colours and light vectors taken from the front (see above)
    // LVO (with LST): a LIGHT_VECTOR's transform begins once the three directions of the last one are taken from ntv (without: written)
    // and its division has 14 steps or fewer to go (without: its quotient written), so the two overlap: 12 clocks each for 20 (counted,
    // tools/gxasm/lvclk.py). A new division waits at its first step until the last quotient is taken from dq
    parameter bit LVO = 1'b0,
    // LTM: two waits of clk_2x that ask for less, the same colours in the same clocks. The mask moves on when a light could begin, also when there
    // is none (it is 0 then, and stays 0); the material's channel is the tick's own number (the unit reads one in the ticks 4 to 6 alone)
    parameter bit LTM = 1'b0
) (
    input  logic        clk, clk_2x, rst,
    input  logic        lm_we,
    input  logic [3:0]  lm_d,
    input  logic        we,
    input  logic [10:0] wa,
    input  logic [31:0] wd,
    input  logic        start,             // a NORMAL's pop (only with rdy), with its parameter
    input  logic [29:0] nrm,               // (LST: or a LIGHT_VECTOR's, start_lv with its light)
    input  logic        start_lv,
    input  logic        st_we,             // LST: DIF_AMB (0), SPE_EMI (1), LIGHT_COLOR (3), popped with no NORMAL at work
    input  logic [1:0]  st_k,
    input  logic [31:0] st_d,
    input  logic        hold,              // the last colour is still being read: the writes wait
    output logic        rdy,               // a NORMAL can pop
    output logic        busy,              // a NORMAL's colour is not written yet
    output logic        lvb,               // LST: a LIGHT_VECTOR's words are not written yet
    input  logic        dv_ok,             // LST: a direction can go (dv_we, for the save states: its light and component, the word)
    output logic        dv_we,
    output logic [3:0]  dv_a,
    output logic [10:0] dv_d,
    output logic        fin,               // a CURCOL write is due in the next clock
    output logic        land,              // a colour's last write was two clocks ago: it is in the latches in the next clock
    output logic [29:0] nr,
    output logic        cw,
    output logic [10:0] cwa,
    output logic [31:0] cwd
);
    // ---- clk: the snooped state (SpecRecip beside DIR 2: lanes 2, 3)
    wire         lt_hit = wa[10:6] == A_LIGHT[10:6], sh_hit = wa[10:7] == A_SHIN[10:7], vec_hit = wa[10:4] == A_VEC[10:4];
    wire         dl_w = lt_hit && wa[3:0] >= 4'(LDL) && wa[3:0] < 4'(LDL + 3), sl_w = lt_hit && wa[3:0] >= 4'(LSL) && wa[3:0] < 4'(LSL + 3);
    wire         rc_w = lt_hit && wa[3:0] == 4'(LRECIP);
    wire  [3:0]  lw  = dl_w ? wa[3:0] + 4'(LAL - LDL) : sl_w ? wa[3:0] + 4'(LAL - LSL) : rc_w ? 4'(LDIR + 2) : wa[3:0];
    // the RAM's words: the shininess table, the lights, the vector matrix. LST: at 1xxxxxxx, 00llwwww, 01xxxxxx, the register file's
    // addresses but for bit 6; the light's colour is word 5, where the issue's address points in the tick that reads it
    localparam logic [3:0] LC = LST ? 4'd5 : 4'(LAL);
    wire  [7:0]  lwa = LST ? {wa[7], wa[6] || !wa[8], wa[5:0]} : sh_hit ? {1'b0, wa[6:0]} : lt_hit ? {2'b10, wa[5:4], lw} : {4'b1100, wa[3:0]};
    wire  [3:0]  lbe = rc_w ? 4'b1100 : sl_w ? 4'b1000 : dl_w ? 4'b0100 : vec_hit ? 4'b0111 : 4'b0011;
    wire  [39:0] lwd = {rc_w ? wd[19:10] : wd[9:0], vec_hit ? {7'd0, wd[22:20]} : wd[9:0], wd[19:0]};
    logic [7:0]  lra;
    logic [39:0] q;
    // LST: a LIGHT_COLOR's word (a clock after its pop; at LAL, 15 bits), then a LIGHT_VECTOR's three directions and its SpecRecip,
    // in clocks the snooped writes leave free (the microcode writes none of it beside the unit's work: checked)
    logic        lc_we;
    logic [16:0] lc_d;
    logic        lvt, lvk, dvt;            // the transform's result is there, is written; the quotient is there (toggles)
    logic [1:0]  dvk;                      // quotients written (LVO: two can be on their way; else a toggle, bit 1 is 0)
    logic [1:0]  lvc, jl2, jl3;            // the direction taken next; the light, for the directions and for the quotient
    logic signed [10:0] ntv [3];
    logic [18:0] dq;
    wire         sn_we = we && (lt_hit || sh_hit || vec_hit);
    // clk_2x's results go through a register of clk as they are (px: valid, a direction, the light, which, last), so the negation and
    // the RAM's write have a whole clock (#4308: ntv -> the RAM in half a clock, -3.643 ns). lvs, dvs: lvt and dvt in clk; lvi, dvi: what is
    // in px or written; both hold until lvk, dvk say so
    logic        lvs, dvs, lvi, dvi, px_v, px_l, px_e;
    logic [1:0]  px_j, px_c;
    logic [18:0] px_d;
    wire  [10:0] ndir  = -px_d[10:0];
    wire         px_go = LST && px_v && !sn_we && !lc_we && (!px_l || dv_ok);
    wire         lv_go = px_go && px_l, dv_go = px_go && !px_l;
    assign       dv_we = lv_go;
    assign       dv_a  = {px_j, px_c};
    assign       dv_d  = ndir;
    wire         lv_is = LST && lvs != lvi && (!px_v || px_go);
    wire         dv_is = LST && lvs == lvi && dvs != dvi && (!px_v || px_go);
    always_ff @(posedge clk) begin
        lvs <= !rst && lvt; dvs <= !rst && dvt;
        if (rst) begin lvi <= 1'b0; dvi <= 1'b0; px_v <= 1'b0; lvc <= 2'd0; end
        else begin
            if (lv_is) begin lvc <= lvc == 2'd2 ? 2'd0 : lvc + 2'd1; if (lvc == 2'd2) lvi <= !lvi; end
            if (dv_is) dvi <= !dvi;
            px_v <= lv_is || dv_is || px_v && !px_go;
        end
        if (LST && rst) px_d <= '0;
        else if (lv_is || dv_is) begin
`ifdef GXL3_PX_MUT
            px_l <= lv_is; px_e <= lvc == 2'd2; px_c <= lv_is ? lvc : 2'd2; px_j <= lv_is ? jl2 : jl3; px_d <= lv_is ? {8'd0, ntv[0]} : dq;   // (mutant: the first direction three times)
`else
            px_l <= lv_is; px_e <= lvc == 2'd2; px_c <= lv_is ? lvc : 2'd2; px_j <= lv_is ? jl2 : jl3;
            px_d <= {dq[18:11], lv_is ? ntv[lvc] : dq[10:0]};         // (a direction's upper bits: the lanes above it, see p_be)
`endif
        end
    end
    wire         p_we  = sn_we || LST && (lc_we || lv_go || dv_go);
    wire  [7:0]  p_wa  = !LST || sn_we ? lwa : lc_we ? {2'b00, lc_d[16:15], LC} : {2'b00, px_j, 4'(LDIR) + {2'd0, px_c}};
    // LST: the lanes a word's reader does not take are written with what is there. The upper two are the SpecRecip's (px_d, 0 while the
    // reset's clear runs: checked) but for the matrix's three bits: a direction's write leaves a wrong one until its quotient follows,
    // and no light reads it before that (dv_bz)
    wire  [3:0]  p_be  = !LST ? lbe : {2'b11, {2{sn_we || lc_we || px_l}}};
    // (a direction is stored negated, 11 bits, in the adder that also passes the other two sources)
    wire         p_dir = !sn_we && !lc_we;
`ifdef GXL3_PWD_MUT
    wire  [10:0] p_dw  = (sn_we ? wd[10:0] : lc_we ? lc_d[10:0] : 11'd0) + (p_dir ? ~px_d[10:0] : 11'd0);                   // (mutant: a direction one low)
`else
    wire  [10:0] p_dw  = (sn_we ? wd[10:0] : lc_we ? lc_d[10:0] : 11'd0) + (p_dir ? ~px_d[10:0] : 11'd0) + 11'(p_dir);
`endif
    wire  [39:0] p_wd  = !LST ? lwd : {1'b0, px_d[18:3], sn_we ? wd[22:20] : px_d[2:0], wd[19:15], sn_we ? wd[14:11] : lc_d[14:11], p_dw};
    gpu3d_gxlram u_ltv (.clk, .clk_2x, .we(p_we), .wa(p_wa), .be(p_be), .wd(p_wd), .ra(lra), .q);
    logic [14:0] md, mam, msp;             // LST: the materials (diffuse, ambient, specular)
    logic [1:0]  lvn, jl;                  // LIGHT_VECTORs at work; the light of the one waiting
    logic [4:0]  memi [3];
    logic [3:0]  lmask, lms;               // the light mask; the one of the NORMAL waiting
    logic        ut;
    // start_q (a NORMAL waits: differs from nt_a) and start_k (vo is free: equals vo_r) are taken at any tick, half a clk after they are
    // launched at the earliest; what else clk launches is read a whole clock or more after it can have changed
    (* preserve *) logic start_q, start_k, start_j, start_l;   // (start_j: the one waiting is a LIGHT_VECTOR; start_l, start_d: lvk, dvk)
    (* preserve *) logic [1:0] start_d;
    // LVO: start_l is lvi (the directions taken), start_dq dvi (the quotient taken): read by clk_2x at any tick, so under names that
    // build_ds.sh times to the next edge (gx_lu2's start_l*, start_d*; other clk registers have two ticks there)
    (* preserve *) logic start_dq;
    logic        nt_a, vo_r, vo_f;         // clk_2x: the transform has read nr; vo is reserved, is filled (toggles)
    logic [2:0]  nfl;                      // NORMALs at work
    logic [5:0]  fs;                       // the three writes, then until the latches and the hold are up to date
    logic [4:0]  vo [3], cw5;
    wire         vo_n = vo_f != start_k;   // a colour to write
    always_ff @(posedge clk) begin
        for (int c = 0; c < 3; c++)
            if (LST ? st_we && st_k == 2'd1 : we && wa == A_MEMI + 11'(c)) memi[c] <= LST ? st_d[16 + 5 * c +: 5] : wd[4:0];
        lc_we <= LST && !rst && st_we && st_k == 2'd3; lc_d <= {st_d[31:30], st_d[14:0]};
        if (LST && st_we && st_k == 2'd0) begin md <= st_d[14:0]; mam <= st_d[30:16]; end
        if (LST && st_we && st_k == 2'd1) msp <= st_d[14:0];
        if (LST && start) begin start_j <= start_lv; jl <= st_d[31:30]; end
        if (rst) begin
            start_j <= 1'b0; start_l <= 1'b0; start_dq <= 1'b0; start_d <= 2'd0; lvn <= 2'd0; lvb <= 1'b0;
            if (LST) begin memi[0] <= '0; memi[1] <= '0; memi[2] <= '0; md <= '0; mam <= '0; msp <= '0; end
        end else begin
            if (LVO ? lv_is && lvc == 2'd2 : lv_go && px_e) start_l <= !start_l;
            start_dq <= LVO && (start_dq ^ dv_is);
            if (dv_go) start_d <= LVO ? start_d + 2'd1 : {1'b0, !start_d[0]};
            lvn <= lvn + 2'(LST && start && start_lv) - 2'(dv_go);
            lvb <= LST && (start && start_lv || lvn != 2'(dv_go));
        end
        if (LMF ? lm_we : we && wa == A_CATTR) lmask <= LMF ? lm_d : wd[3:0];
        if (LMF && rst) lmask <= 4'd0;
        if (LST ? rst || st_we && st_k == 2'd1 : we && wa == A_USETAB) ut <= LST ? !rst && st_d[15] : wd[0];
        if (start) begin nr <= nrm; lms <= lmask; end
        cw5 <= fs[0] ? vo[0] : fs[1] ? vo[1] : vo[2];
        if (rst) begin
            start_q <= 1'b0; start_k <= 1'b0; nfl <= 3'd0; busy <= 1'b0; rdy <= 1'b0; fs <= '0;
        end else begin
            if (start) start_q <= !start_q;
            rdy  <= !start && start_q == nt_a;
            nfl  <= nfl + 3'(start && !(LST && start_lv)) - 3'(fs[3]);
            busy <= start && !(LST && start_lv) || nfl != 3'(fs[3]);
`ifdef GXL3_COOL_MUT
            fs   <= {fs[4:0], vo_n && fs[3:0] == '0 && !hold};      // (mutant: the next colour before the hold is up to date)
`else
            fs   <= {fs[4:0], vo_n && fs == '0 && !hold};
`endif
            if (fs[2]) start_k <= !start_k;
        end
    end
    assign lvk  = start_l;
    assign dvk  = start_d;
    assign fin  = |fs[2:0];
    assign cw   = |fs[3:1];
    assign land = fs[5];
    assign cwa  = A_CURCOL + {9'd0, fs[3], fs[2]};
    assign cwd  = {15'd0, cw5, 12'hFFF};

    // ---- clk_2x: the issue
    typedef enum logic [1:0] {S_IDLE, S_NT, S_SL, S_W} st_t;
    st_t         st;
    logic [2:0]  sl;                       // S_SL: the tick, 0..6
    logic [1:0]  nc, nk;                   // S_NT: the channel, the normal's component
    logic [3:0]  rm;                       // the NORMAL's lights not yet begun
    logic        rz, rf;                   // it has none, and that is not yet begun; the next light is its first
    logic [1:0]  li0, li1, li2;            // the lights at work: index, valid, none (a NORMAL without lights), first, last
    logic        v0, v1, v2, z0, z1, z2, f0, f1, f2, e0, e1, e2;
    wire  [3:0]  lnext_oh = {rm[3] && rm[2:0] == 3'd0, rm[2] && rm[1:0] == 2'd0, rm[1] && !rm[0], rm[0]};
    wire  [3:0]  rm_n  = rm & ~lnext_oh;
    wire         more  = rm != 4'd0 || rz;
    wire         pend  = start_q != nt_a;
    wire         vfull = vo_r != start_k;
    wire         dec   = st == S_IDLE || st == S_W || st == S_SL && sl == 3'd6 || st == S_NT && nc == 2'd2 && nk == 2'd2;
    // LST: a LIGHT_VECTOR is NT over its parameter; the next transform waits until its directions are written, the next LIGHT_VECTOR
    // and the next light also for its quotient
    logic        jlv;                      // the transform at work is one
    logic [4:0]  dn;                       // the quotient's bits to go
    logic [1:0]  lvr;                      // reserved at the end of its transform (counted as dvk)
`ifdef GXL3_LVW_MUT
    wire         lv_bz = 1'b0, dv_bz = LST && lvr != dvk;          // (mutant: a transform over directions not yet written)
`else
    wire         lv_bz = LST && lvr[0] != lvk, dv_bz = LST && lvr != dvk;
`endif
`ifdef GXL3_LVD_MUT
    wire         dv_nt = LVO ? 1'b0 : dv_bz;                       // (mutant: a transform's end inside the last division)
`else
    wire         dv_nt = LVO ? dn > 5'd14 : dv_bz;                 // (its third component is there 14 ticks on)
`endif
    wire         go_nt = dec && st != S_NT && !more && pend && !lv_bz && !(start_j && dv_nt);
`ifdef GXL3_FULL_MUT
    wire         stall = 1'b0;                                     // (mutant: a colour over one not yet written)
`else
    wire         stall = v1 && e1 && vfull;
`endif
    wire         work  = more || v0 || v1;
`ifdef GXL3_DVW_MUT
    wire         go_sl = dec && !go_nt && work && !stall;          // (mutant: a light before its SpecRecip)
`else
    wire         go_sl = dec && !go_nt && work && !stall && !(more && dv_bz);
`endif
`ifdef GXL3_LTM_MUT
    wire         rm_go = dec && !stall;                            // (mutant: a light passed over while its SpecRecip is awaited)
`else
    wire         rm_go = dec && !stall && !dv_bz;                  // LTM: go_sl, or no light left
`endif
    // the operations issued: K0_* the halves', with the channel or component and the light's flags
    typedef enum logic [2:0] {K_NONE, K_NT, K_DOT, K_SR, K_COL} kind_t;   // (K_SR: RECIP, with SHIN's read)
    kind_t       k0, k1, k2, k3, k4, k5;
    logic [1:0]  c0, c1, c2, c3, c4, c5, n1, n2, n3, n4;
    logic        z1p, z2p, f1p, f2p, f3p, e1p, e2p, e3p, e4p, e5p;
    logic [3:0]  sqp;                      // SQ beside DOT 0: k1..k4
    logic [8:0]  shine0, shine;
    always_comb begin
        // LST: the light's word is the tick: DIR 0..2, and in tick 5 the next light's colour (LC); 4 and 6 read nothing that is taken
        k0 = K_NONE; c0 = 2'd0; lra = LST ? {2'b00, sl[2] ? li1 : li0, 1'b0, sl} : {2'b10, li0, 4'(LDIR)};
        if (st == S_NT) begin
            k0 = K_NT; c0 = nc; lra = {LST ? 4'b0110 : 4'b1100, nk, nc};
        end else if (st == S_SL) case (sl)
            3'd0, 3'd1, 3'd2: begin k0 = K_DOT; c0 = sl[1:0]; if (!LST) lra = {2'b10, li0, 4'(LDIR) + {2'd0, sl[1:0]}}; end
            3'd3:    begin k0 = K_SR; lra = {LST, shine0[8:2]}; end
`ifdef GXL3_LI_MUT
            default: begin k0 = v2 ? K_COL : K_NONE; c0 = sl[1:0]; lra = LST ? {2'b00, li0, 1'b0, sl} : {2'b10, li1, 4'(LAL) + {2'd0, sl[1:0]}}; end   // (mutant: the next light's colors)
`else
            default: begin k0 = v2 ? K_COL : K_NONE; c0 = sl[1:0]; if (!LST) lra = {2'b10, li2, 4'(LAL) + {2'd0, sl[1:0]}}; end
`endif
        endcase
    end
    always_ff @(posedge clk_2x) begin
        if (rst) begin
            st <= S_IDLE; v0 <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; nt_a <= 1'b0; vo_r <= 1'b0; rm <= 4'd0; rz <= 1'b0; lvr <= 2'd0; jlv <= 1'b0;
        end else begin
            if (dec) st <= go_nt ? S_NT : go_sl ? S_SL : work ? S_W : S_IDLE;
            if (st == S_NT && nc == 2'd2 && nk == 2'd2) begin nt_a <= !nt_a; if (LST && jlv) lvr <= LVO ? lvr + 2'd1 : {1'b0, !lvr[0]}; end
            // (the mask a clock and more after the start can have been seen)
            if (st == S_NT && nc == 2'd1 && nk == 2'd2) begin
                rm <= LST && start_j ? 4'd0 : lms; rz <= !(LST && start_j) && lms == 4'd0; rf <= 1'b1;
                jlv <= LST && start_j; jl2 <= jl;
            end
            if (go_sl) begin
                li0 <= {lnext_oh[3] || lnext_oh[2], lnext_oh[3] || lnext_oh[1]};
                v0 <= more; z0 <= rz; f0 <= rf; e0 <= rm_n == 4'd0;
                li1 <= li0; v1 <= v0; z1 <= z0; f1 <= f0; e1 <= e0;
                li2 <= li1; v2 <= v1; z2 <= z1; f2 <= f1; e2 <= e1;
                if (!LTM) begin rm <= rm_n; rz <= 1'b0; end
                rf <= 1'b0;
                if (v1 && e1) vo_r <= !vo_r;
            end else if (dec && !go_nt && !work) v2 <= 1'b0;
            if (LTM && rm_go) begin rm <= rm_n; rz <= 1'b0; end
        end
        if (go_nt) begin nc <= 2'd0; nk <= 2'd0; end
        else if (st == S_NT) begin
            nk <= nk == 2'd2 ? 2'd0 : nk + 2'd1;
            if (nk == 2'd2) nc <= nc + 2'd1;
        end
        sl <= st == S_SL && !dec ? sl + 3'd1 : 3'd0;
    end

    // ---- the operands, the two products
    logic        ntl;                      // nd holds a component of the turned normal, c5's
    logic [22:0] nd;                       // NT's sum, DOT's
    wire  signed [15:0] dot = nd[15:0];
    wire  signed [15:0] d2s = dot + 16'(ntv[2]);
    logic signed [10:0] d2;                // st1's: taken the tick after its DOT's sum
    logic        dl5, dl6;                 // ... then its diffdot and sign, while st2's move on
    logic signed [10:0] dd, dd2;
    logic        pos;
    logic [9:0]  sq;
    logic [18:0] rc;                       // st0's SpecRecip until RECIP's operand takes it
    logic        rc18, rc18b;
    logic signed [10:0] ma0_n, ma1_n;
    logic signed [18:0] mb1, mb0_n, mb1_n;
    logic signed [29:0] p0, p1;
    gpu3d_gxl_mul2 u_mul2 (.clk(clk_2x), .a0(ma0_n), .b0(mb0_n), .a1(ma1_n), .b1(mb1_n), .p0, .p1);
    wire  dot2 = k2 == K_DOT && c2 == 2'd2;
    function automatic logic [4:0] ch(input logic [14:0] v); ch = sl[1] ? v[14:10] : sl[0] ? v[9:5] : v[4:0]; endfunction
    // LST: the material times the light's colour, a channel a tick (k1, to the operands at k2)
    logic [1:0]  lcr;                      // the colour's read, on its way
    logic [14:0] lc;
    logic [9:0]  dlp, slp, alp;
    // (the factors are picked a tick early, from c0: lc is there three ticks before its first use, the materials stand while a NORMAL is at
    // work. #4362: c1 or lc through the pick and the product in one tick of clk_2x, -0.502 ns)
    logic [4:0]  lcc, mdc, msc, mac;
    // (0 for a NORMAL without lights: nothing behind them needs to know it)
    wire  [9:0]  dl = LST ? dlp : z2p ? 10'd0 : q[29:20], sp = LST ? slp : z2p ? 10'd0 : q[39:30];
    logic [18:0] am;                       // k3's
    // half 0: the RAM's word (NT: 18 bits, DOT: a direction) or DIFF's product on the wide operand. Half 1's NT gives the low five bits of
    // its product alone, so only those of its operands are its own. By the kind's low two bits (K_COL's are 0, K_NONE's products go nowhere)
    wire  [9:0]  nrc = nr[10 * n2 +: 10];
    wire  [18:0] dsq = c2[1] ? {1'b0, rc[17:0]} : 19'(d2);                 // DOT 0: SQ; DOT 2: RECIP's operand, held for it
    always_comb begin
        case (2'(k2))
            2'(K_NT): begin
                ma0_n = 11'(signed'(nrc)); mb0_n = {1'b0, q[17:0]};
                ma1_n = {1'b0, sp[9:5], nrc[4:0]}; mb1_n = {10'd0, shine[8:5], q[22:18]};
            end
            2'(K_DOT): begin
                // (a light that waited (stall, dv_bz) can have DOT 0 or 1 here while component 2 is stored)
`ifdef GXL3_NTL_MUT
                ma0_n = ntl ? signed'(nd[22:12]) : ntv[c2];                // (mutant: component 2 for DOT 0, 1)
`else
                ma0_n = ntl && c2[1] ? signed'(nd[22:12]) : ntv[c2];
`endif
                mb0_n = 19'(signed'(q[10:0]));
                ma1_n = d2; mb1_n = dsq;
            end
            2'(K_SR): begin
                ma0_n = dd2; mb0_n = {9'd0, dl};                           // (nothing's)
                ma1_n = {1'b0, sq}; mb1_n = mb1;
            end
            default: begin                                                 // K_COL
                ma0_n = dd2; mb0_n = {9'd0, dl};
                ma1_n = {1'b0, sp}; mb1_n = {10'd0, shine};
            end
        endcase
    end
    wire         first = k4 == K_DOT ? c4 == 2'd0 : n4 == 2'd0;
    wire  [22:0] nsum = (first ? 23'd0 : nd) + (k4 == K_DOT ? 23'(p0[24:9]) : p0[22:0]) + {k4 == K_DOT ? 5'd0 : p1[4:0], 18'd0};
    // RECIP's clamp: see gpu3d_gxlight (sq * 2^18, the one SpecRecip above 18 bits, is sq moved up beside a zero product)
    wire  [9:0]  psq  = rc18b ? sq : p1[27:18];
    wire         sh8n = psq == 10'd0 && !p1[17];
    wire  [4:0]  t17  = {psq[3:0], p1[17]};
    wire         s14n = t17 == 5'd0 || (t17[4] && t17[3:0] != 4'd0);
    logic [11:0] den;
    logic [10:0] dr;
    wire  [11:0] drn = {dr, dn == 5'd19};
    wire  [12:0] dsb = {1'b0, drn} - {1'b0, den};
`ifdef GXL3_DEN_MUT
    wire         dge = !dsb[12];                                   // (mutant: a negative divisor as a large one, 0 as 1)
`else
    wire         dge = !dsb[12] && !den[11] && den != 12'd0;
`endif
`ifdef GXL3_DVH_MUT
    wire         dn_h = 1'b0;                                      // (mutant: a quotient lost under the next)
`else
    wire         dn_h = dn == 5'd19 && start_dq != dvt;                 // LVO: the last quotient is still in dq (and its light in jl3)
`endif
    logic [23:0] vs [3], va;
    wire  [9:0]  vt = vs[2][23:14];
    always_ff @(posedge clk_2x) begin
        k1 <= k0; k2 <= k1; k3 <= k2; k4 <= k3; k5 <= k4;
        c1 <= c0; c2 <= c1; c3 <= c2; c4 <= c3; c5 <= c4;
        n1 <= nk; n2 <= n1; n3 <= n2; n4 <= n3;
        z1p <= z2; z2p <= z1p;
        f1p <= f2; f2p <= f1p; f3p <= f2p;
        e1p <= e2; e2p <= e1p; e3p <= e2p; e4p <= e3p; e5p <= e4p;
        mb1 <= mb1_n;
        // the light's dot: d2, then diffdot (0 when the light is behind) and pos; its SpecRecip
        dl5 <= k4 == K_DOT && c4 == 2'd2; dl6 <= dl5;
        if (dl5) d2 <= d2s[10:0];
`ifdef GXL3_DD_MUT
        if (dl5) begin                                             // (mutant: the diffdot a tick early, over the last light's COL 2)
`else
        if (dl6) begin
`endif
            pos <= dot > 16'sd0;
            dd <= dot > 16'sd0 ? dot[10:0] : 11'sd0;
            dd2 <= dd;
        end
        if (dot2) begin rc <= q[38:20]; rc18 <= rc[18]; end
        if (k3 == K_SR) rc18b <= rc18;
        if (k2 == K_SR) shine <= ut ? {q[7:0], 1'b0} : shine0;
        if (k4 == K_NT || k4 == K_DOT) nd <= nsum;
        ntl <= k4 == K_NT && n4 == 2'd2;
        if (ntl) ntv[c5] <= signed'(nd[22:12]);
        lcr <= {lcr[0], st == S_SL && sl == 3'd5};
        if (lcr[1]) lc <= q[14:0];
        {alp, slp, dlp} <= 30'({mac, 5'd0, msc, 5'd0, mdc} * lcc);         // (three 10-bit products that share a factor, side by side in one)
`ifdef GXL3_Z_MUT
        lcc <= lc[5 * c0 +: 5];                                    // (mutant: a NORMAL without lights takes light 0's)
`else
        lcc <= z2 ? 5'd0 : LTM ? ch(lc) : lc[5 * c0 +: 5];
`endif
`ifdef GXL3_PICK_MUT
        mdc <= md[5 * c1 +: 5]; msc <= msp[5 * c1 +: 5]; mac <= mam[5 * c1 +: 5];         // (mutant: the channel before)
`else
        mdc <= LTM ? ch(md) : md[5 * c0 +: 5]; msc <= LTM ? ch(msp) : msp[5 * c0 +: 5]; mac <= LTM ? ch(mam) : mam[5 * c0 +: 5];
`endif
        am <= LST ? {alp, 9'd0} : z2p ? 19'd0 : q[18:0];
        sqp <= {sqp[2:0], k0 == K_DOT && c0 == 2'd0};
        if (sqp[3]) sq <= p1[19:10];
        if (k4 == K_SR)
`ifdef GXL3_RC18_MUT
            shine0 <= !pos || p1[27:17] == 11'd0 || p1[21:17] == 5'd0 || (p1[21] && p1[20:17] != 4'd0) ? 9'd0 : p1[21:17] != 5'd1 ? 9'd511 : p1[16:8];   // (mutant: SpecRecip 2^18 as 0)
`else
            shine0 <= !pos || sh8n || s14n ? 9'd0 : t17 != 5'd1 ? 9'd511 : p1[16:8];
`endif
        // the sums, one adder pair for the three channels, which go round in vs: a light's AL (with the emission for the NORMAL's first
        // light) at k3, the products at k4 (four ticks a light: the channel at work is in va for one)
`ifdef GXL3_VS_MUT
        va <= (f3p ? {5'd0, memi[c3], 14'd0} : vs[1]) + {5'd0, am};      // (mutant: the channel after)
`else
        va <= (f3p ? {5'd0, memi[c3], 14'd0} : vs[0]) + {5'd0, am};
`endif
        if (k3 == K_COL || k4 == K_COL) begin
            vs[0] <= vs[1]; vs[1] <= vs[2];
            vs[2] <= va + {4'd0, p0[19:0]} + {4'd0, p1[19:0]};
        end
        // LST: SpecRecip = 2^18 / (512 - the transformed z), 0 where that is not positive (the DS's negative ones give no shine either)
        if (rst) begin lvt <= 1'b0; dvt <= 1'b0; dn <= 5'd0; end
        else begin
            if (ntl && c5 == 2'd2 && jlv) lvt <= !lvt;
            if (dn == 5'd1) dvt <= !dvt;
            if (!dn_h || !LVO) dn <= LST && ntl && c5 == 2'd2 && jlv ? 5'd19 : dn != 5'd0 ? dn - 5'd1 : 5'd0;
        end
        if (LVO ? dn == 5'd19 && !dn_h : ntl && c5 == 2'd2 && jlv) jl3 <= jl2;
        if (ntl && c5 == 2'd2 && jlv) begin den <= 12'd512 - 12'(signed'(nd[22:12])); dr <= 11'd0; end
        else if (dn != 5'd0 && !(LVO && dn_h)) begin
            dr <= dge ? dsb[10:0] : drn[10:0];
            dq <= {dq[17:0], dge};
        end
        // the colour, clamped, a channel a tick
        if (k5 == K_COL && e5p) begin vo[0] <= vo[1]; vo[1] <= vo[2]; vo[2] <= vt > 10'd31 ? 5'd31 : vt[4:0]; end
        if (rst) begin
            k1 <= K_NONE; k2 <= K_NONE; k3 <= K_NONE; k4 <= K_NONE; k5 <= K_NONE; vo_f <= 1'b0;
        end else if (k5 == K_COL && e5p && c5 == 2'd2) vo_f <= !vo_f;
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst) begin
        if (start && !rdy) $error("gpu3d_gxlight3: a start while a NORMAL waits");
        if (LST && st_we && busy) $error("gpu3d_gxlight3: a material or light colour under a running NORMAL");
        if (LST && we && lt_hit && (wd != 32'd0 || px_d != 19'd0)) $error("gpu3d_gxlight3: a light word written, not the reset's clear (%03x)", wa);
        if (LST && lc_we && sn_we) $error("gpu3d_gxlight3: a light colour beside the microcode's write to %03x", wa);
        if (we && (busy || lvb) && (vec_hit || lt_hit || sh_hit || wa == A_USETAB || (wa >= A_MEMI && wa < A_MEMI + 11'd3)))
            $error("gpu3d_gxlight3: a write to %03x under a running NORMAL", wa);
        if ((LMF ? lm_we : we && wa == A_CATTR) && start) $error("gpu3d_gxlight3: the light mask written at the start");
        if (LVO && {start_l, start_dq} != {lvi, dvi}) $error("gpu3d_gxlight3: the taken flags differ");
        if (nfl > 3'd5) $error("gpu3d_gxlight3: %0d NORMALs at work", nfl);
    end
    always_ff @(posedge clk_2x) if (!rst) begin
        if (ntl && k2 == K_DOT && c5 != 2'd2) $error("gpu3d_gxlight3: a DOT of component %0d while %0d is stored", c2, c5);
        if (LVO && ntl && c5 == 2'd2 && jlv && dn != 5'd0) $error("gpu3d_gxlight3: a transform's end with %0d steps of the last division to go", dn);
        if (LVO && ntl && jlv && lvs != lvi) $error("gpu3d_gxlight3: a direction over one not yet taken");
        if (k5 == K_COL && e5p && vo_f != start_k) $error("gpu3d_gxlight3: a colour over one not yet written");
    end
    // synthesis translate_on
`endif
endmodule

// gpu3d_gxlight3's two products in one DSP block (Cyclone V "m18x18_full", 18 x 19 bits each), its operand and product registers
// inside. Inferred, the two took a block each (#4381: 5 blocks for the unit, which now takes 2)
module gpu3d_gxl_mul2 (
    input  logic               clk,
    input  logic signed [10:0] a0, a1,
    input  logic signed [18:0] b0, b1,
    output logic signed [29:0] p0, p1
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r0;
    wire [36:0] r1;
    cyclonev_mac #(
        .operation_mode("m18x18_full"),
        .ax_width(11), .ay_scan_in_width(19), .result_a_width(64), .bx_width(11), .by_width(19), .result_b_width(37),
        .signed_max("true"), .signed_may("true"), .signed_mbx("true"), .signed_mby("true"),
        .ax_clock("0"), .ay_scan_in_clock("0"), .bx_clock("0"), .by_clock("0"), .output_clock("0")
    ) u_mac (
        .clk({2'b00, clk}), .ena(3'b111), .aclr(2'b00), .ax(a0), .ay(b0), .bx(a1), .by(b1), .resulta(r0), .resultb(r1)
    );
    assign p0 = r0[29:0];
    assign p1 = r1[29:0];
`else
    logic signed [10:0] a0_r, a1_r;
    logic signed [18:0] b0_r, b1_r;
    always_ff @(posedge clk) begin
        a0_r <= a0; b0_r <= b0; a1_r <= a1; b1_r <= b1;
        p0 <= a0_r * b0_r; p1 <= a1_r * b1_r;
    end
`endif
endmodule

// gpu3d_gxlram: 256 x 40, written on clk by lanes of 10, read on clk_2x through an output register (one M10K)
module gpu3d_gxlram (
    input  logic        clk, clk_2x, we,
    input  logic [7:0]  wa,
    input  logic [3:0]  be,
    input  logic [39:0] wd,
    input  logic [7:0]  ra,
    output logic [39:0] q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode("DUAL_PORT"), .ram_block_type("M10K"), .intended_device_family("Cyclone V"),
        .width_a(40), .widthad_a(8), .numwords_a(256), .width_b(40), .widthad_b(8), .numwords_b(256),
        .width_byteena_a(4), .byte_size(10),
        .address_reg_b("CLOCK1"), .rdcontrol_reg_b("CLOCK1"), .outdata_reg_b("CLOCK1"),
        .address_aclr_b("NONE"), .outdata_aclr_b("NONE"),
        .read_during_write_mode_mixed_ports("DONT_CARE"), .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
    ) u_ram (.clock0(clk), .clock1(clk_2x), .wren_a(we), .address_a(wa), .data_a(wd), .byteena_a(be), .address_b(ra), .q_b(q));
`else
    logic [39:0] mem [0:255];
    logic [39:0] r;
    initial for (int k = 0; k < 256; k++) mem[k] = '0;
    always_ff @(posedge clk) if (we) for (int l = 0; l < 4; l++) if (be[l]) mem[wa][10 * l +: 10] <= wd[10 * l +: 10];
    always_ff @(posedge clk_2x) begin r <= mem[ra]; q <= r; end
`endif
endmodule
