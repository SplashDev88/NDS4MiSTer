// NDS geometry engine: the clip unit (gpu3d_gxeng CLU; docs/results/geo-speed-20261222). ClipPolygon of the list the
// finish unit snooped (its first four groups, LN) from CS, planes z, y, x, each as two halves (comp > w, then comp < -w),
// the vertices, their order, their groups and their words as the microcode's CLIP (ucode.py CLIPQ, CLIPS) makes them. The
// microcode waits at jc CLW meanwhile, so the unit has the register file's read ports, the scalar MAC and the divider.
//
//  - WALK: Position[3] and Position[comp] of every list entry, one a clock: e = w - s comp, below 0 outside.
//  - BUILD: the entries from CS in order, one action a clock: an inside vertex is kept, an outside one leaves a new vertex
//    on its edge to the previous vertex and to the next one, where that is inside. A new vertex is a job (one waits).
//  - A job: G = floor(-e(out) 2^31 / (e(in) - e(out))) + 1, one division of 32 quotient bits, then its words, one a clock,
//    each out + trunc0((in - out) G / 2^31), while the next job divides. Position[comp] is s Position[3].
//  - Colour: green and blue are filled (| 0xFFF) and red's low 12 bits dropped as they are read, except the fill of a
//    vertex made in this plane (the microcode's CMASK and red rule wrote them back).
//  - A reused vertex's Position[3] counts 24 bits (the microcode's COPYV), so no copies of the reused pair are made.
//
// The list entries (LA), LN and POOL go to the register file as the last half is built (their snoopers: the finish unit,
// the polygon unit's commit).
module gpu3d_gxclip #(
    parameter logic [10:0] A_LA = 11'h0, A_LN = 11'h0, A_POOL = 11'h0, A_OCM = 11'h0, A_CATTR = 11'h0,
    parameter int G_P = 0, G_C = 4, G_T = 8,
    parameter bit CLIPRED = 1'b1            // red from (c << 12), not (c << 12) | 0xFFF (gpu3d_gxeng DS_CLIPRED)
) (
    input  logic         clk, rst,
    input  logic         we,                // the register file's writes (the snoops)
    input  logic [10:0]  wa,
    input  logic [31:0]  wd,
    input  logic [19:0]  l_la,              // the list's first four groups, its length, clipstart (gpu3d_gxfu's snoops)
    input  logic [3:0]   l_ln,
    input  logic [1:0]   l_cs,
    input  logic         run,               // the jc CLW is in I this clock (its wait: it starts the unit)
    input  logic         box,               // ... BOX_TEST's: clipstart 0, new groups from 16
    input  logic         can,               // no engine write in flight
    output logic         fin,               // the clip is done (taken by the jc that sees it)
    output logic         none,              // no vertex is left (or the far plane's rule dropped it: gpu3d_gxeng DS_FARREJ)
    output logic         ovf,               // the new vertices' groups ran out
    output logic         rd,                // the read ports: registered addresses, the data two clocks on
    output logic [10:0]  ra,
    output logic [9:0]   rb,
    input  logic [31:0]  qa, qb,
    output logic         cw,                // the write port (taken: nothing else writes then)
    output logic         cw_n,              // ... a write is due in the next clock
    output logic [10:0]  cwa,
    output logic [31:0]  cwd,
    output logic         mo,                // the scalar MAC's operands; the accumulator holds their product three clocks on
    output logic [31:0]  mao, mbo,
    input  logic [63:0]  acc,
    output logic         dr, dt,            // the divider: a job will need it; the quotient is taken
    output logic         ds,                // ... the operands
    output logic [63:0]  dnum,
    output logic [31:0]  dden,
    input  logic         dbusy,
    input  logic [31:0]  dq
);
    typedef enum logic [2:0] {IDLE, PLANE, WALK, PRIME, BUILD, DRAIN, TAIL, DONE} st_t;
    st_t         st;
    logic [5:0]  ocm;                       // snooped: a vertex outside x+, y+, z+, x-, y-, z-
    logic        fara;                      // POLYGON_ATTR bit 12
    always_ff @(posedge clk) if (we) begin
        if (wa == A_OCM) ocm <= wd[5:0];
        if (wa == A_CATTR) fara <= wd[12];
    end
    // ---- the halves to go, in order: z+, z-, y+, y-, x+, x-
    logic [5:0]  hl;
    wire  [5:0]  hl_oh = hl & (~hl + 6'd1);
    wire         last  = (hl & ~hl_oh) == 6'd0;
    wire         sg    = |(hl_oh & 6'b010101);                         // comp > w outside
    wire  [1:0]  comp  = |hl_oh[1:0] ? 2'd2 : |hl_oh[3:2] ? 2'd1 : 2'd0;
    logic [1:0]  pcomp;                     // the last half's plane
    // ---- the list: two banks of groups (the reused pair stays entries 0 and 1, always read from bank 0)
    logic        bank, cs2, bx;
    logic [3:0]  n, m;                      // its length; the new list's
    logic [2:0]  ld;                        // the first list's entries still to copy in
    logic [4:0]  pool, pbase;               // the next new group; the first one of this plane
    logic        pfull;                     // (none left: group 31 again)
    logic [3:0]  lr;                        // the entry read
    logic [4:0]  lg;
    logic        lw;
    logic [3:0]  lwi;
    logic [4:0]  lwd;
    logic        lwb;
    wire  [3:0]  cs = {2'd0, cs2, 1'b0};
    gpu3d_lram #(.W(5), .AW(5)) u_l (.clk, .we(lw), .waddr({lwb, lwi}), .wdata(lwd), .raddr({bank && !(cs2 && lr < 4'd2), lr}), .rdata(lg));
    // ---- WALK: e and the outside bits
    logic [3:0]  wi;
    logic        w1v, w2v;
    logic [3:0]  w1i, w2i;
    logic        w1s, w2s;
    logic [15:0] om;
    wire         w2r = cs2 && w2i < 4'd2;                              // a reused vertex
    wire  [31:0] w2w = {qa[31:24] & {8{!w2r}}, qa[23:0]};
`ifdef GXCLIP_SGN_MUT
    wire  [32:0] w2e = {w2w[31], w2w} + ({qb[31], qb} ^ {33{w2s}});                    // (mutant: an on-plane vertex outside)
`else
    wire  [32:0] w2e = {w2w[31], w2w} + ({qb[31], qb} ^ {33{w2s}}) + 33'(w2s);
`endif
    logic [3:0]  er;
    logic [31:0] eq;
    gpu3d_lram #(.W(32), .AW(4)) u_e (.clk, .we(w2v), .waddr(w2i), .wdata(w2e[31:0]), .raddr(er), .rdata(eq));
    // ---- BUILD: the previous, this and the next entry (group, index)
    logic [4:0]  gp, gc, gx;
    logic [3:0]  ip, ic, ix;
    logic [1:0]  pk;                        // PRIME's step
    logic        sub;                       // this vertex's first new vertex is made
    logic        jv;                        // a job waits: its outside and inside groups and indices, its new group
    logic [4:0]  jo, ji, jn;
    logic [3:0]  joi, jii;
    logic        jtake;
    wire         oc_ = om[ic], op_ = om[ip], ox_ = om[ix];
    wire         sp  = oc_ && !op_ && !sub, sn = oc_ && !ox_;          // a new vertex towards the previous, the next one
    wire         mk  = sp || sn;                                       // (sp first)
    wire         keep = !oc_;
    wire         two = sp && sn;
    wire  [3:0]  inc_x = ix == n - 4'd1 ? 4'd0 : ix + 4'd1;
    logic        iwb;                       // a word's write is due in the next clock
    wire  [3:0]  nm1  = n - 4'd1, csp1 = cs + 4'd1;
    assign lr = st == WALK ? wi : st == PRIME ? (pk == 2'd0 ? (cs2 ? 4'd1 : nm1) : pk == 2'd1 ? cs : csp1 == n ? 4'd0 : csp1) : inc_x;
    wire         act = st == BUILD && !(mk && jv && !jtake) && !(last && iwb);
    wire         adv = act && !two;                                    // on to the next entry
    wire         bend = adv && ic == n - 4'd1;
    wire  [4:0]  gn  = pfull ? 5'd31 : pool;
    wire         far = hl_oh[0] && !fara;                              // z > w without the attribute bit: nothing is left
    // ---- a job's division: P (the operands), R (running)
    logic [1:0]  ps;                        // 0 empty, 1 e(in) read, 2 ready
    logic [31:0] pe, pden;
    logic [32:0] pnum;
    logic [4:0]  po, pi, pn, ro, ri, rn;
    logic [3:0]  poi;
    logic        pr_, rr_;                  // the inside vertex is a reused one
    logic        rv, rs;                    // R: a division runs; its first clock (dbusy not up yet)
    logic        ion;                       // the words of a job are being read
    logic [3:0]  ik;
    logic [4:0]  io, ii, in_, inw;          // its outside and inside groups, its new one; the new one of the words being written
    logic        ir_;
    logic [31:0] g;
    wire         rdone = rv && !rs && !dbusy;
    wire         igo   = rdone && !ion && st != WALK;
    wire         rgo   = ps == 2'd2 && (rv ? igo : !dbusy);            // (busy without a division of ours: gpu3d_gxfin's rows, a vertex on them)
    assign jtake = jv && (ps == 2'd0 || rgo);
    assign er    = ps == 2'd1 ? poi : jii;
    assign dr    = jv || ps != 2'd0;
    assign dt    = igo;
    assign ds    = rgo;
    assign dnum  = {pnum[32], pnum[31:0], 31'd0};
    assign dden  = pden;
    // ---- a job's words: slots 0..8: Position[3], (Position[comp] is written), the other two, colour, texture
    function automatic logic [3:0] kw(input logic [3:0] s, input logic [1:0] c);
        case (s)
            4'd0:    kw = 4'(G_P + 3);
            4'd1:    kw = 4'(G_P) + {2'd0, c};
            4'd2:    kw = 4'(G_P) + {3'd0, c == 2'd0};
            4'd3:    kw = 4'(G_P) + {2'd0, c == 2'd2 ? 2'd1 : 2'd2};
            4'd4:    kw = 4'(G_C);
            4'd5:    kw = 4'(G_C + 1);
            4'd6:    kw = 4'(G_C + 2);
            4'd7:    kw = 4'(G_T);
            default: kw = 4'(G_T + 1);
        endcase
    endfunction
    logic        i1v, i2v;                  // the data's slots
    logic [3:0]  i1k, i2k;
    logic [31:0] d, b;                      // in - out, and the word it is added to
    logic        i3v, i4v, i5v, i6v;
    logic [3:0]  i3k, i4k, i5k, i6k;
    logic [1:0]  jcomp;                     // the jobs' plane (they end before the next half's walk reads)
    logic        jsg;
    logic [4:0]  jbase;
    wire         red  = i2k == 4'd4, col = i2k == 4'd5 || i2k == 4'd6;
    wire         fli  = (col || red && !CLIPRED) && ii < jbase, flo = (col || red && !CLIPRED) && io < jbase;
`ifdef GXCLIP_W24_MUT
    wire         w24  = 1'b0;                                          // (mutant: a reused vertex's whole w)
`else
    wire         w24  = ir_ && i2k == 4'd0;
`endif
`ifdef GXCLIP_RED_MUT
    wire         rlo  = 1'b0;                                          // (mutant: red's low bits kept)
`else
    wire         rlo  = red && CLIPRED;
`endif
    wire  [31:0] vi   = {qa[31:24] & {8{!w24}}, qa[23:12], qa[11:0] & {12{!rlo}} | {12{fli}}};
    wire  [31:0] vo   = {qb[31:12], qb[11:0] & {12{!rlo}} | {12{flo}}};
    logic [31:0] bq;
    logic [1:0]  bw;                        // the ring of bases: written at slot + 3, read three clocks on
    gpu3d_lram #(.W(32), .AW(2)) u_b (.clk, .we(i3v), .waddr(bw), .wdata(b), .raddr(bw + 2'd1), .rdata(bq));
    assign mo  = i3v;
    assign mao = d;
    assign mbo = g;
    // out + trunc0(product / 2^31); in slot 1, +-Position[3] (the word written last)
    wire         i6c = i6k == 4'd1;
    wire  [31:0] ra_ = i6c ? cwd ^ {32{!jsg}} : bq;
    wire  [31:0] rb_ = i6c ? 32'd0 : acc[62:31];
    wire         rc_ = i6c ? !jsg : acc[63] && acc[30:0] != 31'd0;
    wire         idle_j = !jv && ps == 2'd0 && !rv && !ion;            // no job still reads
    // done: the list's words and the new vertices' are in the register file
    logic        fh;                        // the far plane ended the clip
    assign none = n == 4'd0 || fh;
    assign fin  = st == DONE && idle_j && !(i1v || i2v || i3v || i4v || i5v || i6v || cw);
    assign iwb  = i6v;                                                 // (the write register takes it in this clock)
    assign cw_n = i6v || last && act && (keep || mk) || st == TAIL && !i6v;
    logic        tk;
    wire  [4:0]  rg_a = ion ? ii : lg, rg_b = ion ? io : lg;
    always_ff @(posedge clk) begin
        lw <= 1'b0;
        // reads
        rd <= ion && ik != 4'd1 || st == WALK && wi < n && !ion;
        ra <= {2'b01, rg_a, ion ? kw(ik, jcomp) : 4'(G_P + 3)};
        rb <= {1'b1, rg_b, 4'd0} | {6'd0, ion ? kw(ik, jcomp) : 4'(G_P) + {2'd0, comp}};
        w1v <= st == WALK && wi < n && !ion; w1i <= wi; w1s <= sg;
        w2v <= w1v; w2i <= w1i; w2s <= w1s;
        if (w2v) om[w2i] <= w2e[32];
        i1v <= ion; i1k <= ik; i2v <= i1v; i2k <= i1k;
        i3v <= i2v; i3k <= i2k; i4v <= i3v; i4k <= i3k; i5v <= i4v; i5k <= i4k; i6v <= i5v; i6k <= i5k;
        d <= g[31] ? 32'd0 : vi - vo;
        b <= g[31] ? vi : vo;
        bw <= bw + 2'd1;                                               // (free running: a base is read three clocks after its write)
        // writes
        cw <= cw_n;
        // (the last words are written up to six clocks after the reads, the next job's reads may have begun by then: gpu3d_gxfin's rows
        // divide in 11 clocks. in_ is taken over in slots 4-7's reads, after the last job's last write and before this one's first)
        if (ik[2]) inw <= in_;
        if (i6v) begin
`ifdef GXCLIP_IN_MUT
            cwa <= {2'b01, in_, kw(i6k, jcomp)};                       // (mutant: a job's last words into the next one's group)
`else
            cwa <= {2'b01, inw, kw(i6k, jcomp)};
`endif
            cwd <= ra_ + rb_ + 32'(rc_);
        end else if (st == TAIL) begin
            cwa <= tk ? A_POOL : A_LN;
            cwd <= tk ? {21'd0, 2'b01, pfull ? 5'd31 : pool, 4'd0} : {28'd0, n};
        end else begin
            cwa <= A_LA + {7'd0, m};
            cwd <= {21'd0, 2'b01, keep ? gc : gn, 4'd0};
        end
        // the jobs
        if (jtake) begin
            po <= jo; pi <= ji; pn <= jn; poi <= joi; pr_ <= cs2 && jii < 4'd2;
            pe <= eq; jv <= 1'b0;                                      // e(in)
        end
        if (ps == 2'd1) begin pden <= pe - eq; pnum <= -{eq[31], eq}; end
        ps <= jtake ? 2'd1 : ps == 2'd1 ? 2'd2 : rgo ? 2'd0 : ps;
        rs <= rgo;
        if (rgo) begin rv <= 1'b1; ro <= po; ri <= pi; rn <= pn; rr_ <= pr_; end
        else if (igo) rv <= 1'b0;
        if (igo) begin
`ifdef GXCLIP_G_MUT
            g <= dq;                                                   // (mutant: the fraction truncated)
`else
            g <= dq + 32'd1;
`endif
            io <= ro; ii <= ri; in_ <= rn; ir_ <= rr_; ion <= 1'b1; ik <= 4'd0;
        end else if (ion) begin
            ik <= ik + 4'd1;
            if (ik == 4'd8) ion <= 1'b0;
        end
        // the list
        case (st)
            IDLE: if (run && can) begin
                st <= PLANE; ld <= 3'd1; bx <= box; cs2 <= l_cs[1] && !box; n <= l_ln; bank <= 1'b0;
                hl <= {ocm[3], ocm[0], ocm[4], ocm[1], ocm[5], ocm[2]};
                pool <= box ? 5'd16 : 5'd8; pbase <= box ? 5'd16 : 5'd8; pfull <= 1'b0; pcomp <= 2'd3; ovf <= 1'b0; fh <= 1'b0;
                lw <= 1'b1; lwb <= 1'b0; lwi <= 4'd0; lwd <= l_la[4:0];
            end
            PLANE: if (idle_j) begin                                   // (the last job's words are read; its position is written
                st <= WALK; wi <= 4'd0; jcomp <= comp; jsg <= sg;      //  before the walk reads it: slots 0-3 come first)
                pcomp <= comp;
`ifdef GXCLIP_BASE_MUT
                pbase <= pool; jbase <= pool;                          // (mutant: a half's own new vertices filled in the other half)
`else
                if (comp != pcomp) begin pbase <= pool; jbase <= pfull ? 5'd31 : pool; end
`endif
            end
            WALK: if (!ion) begin
                wi <= wi + 4'd1;
                if (wi == n - 4'd1) begin st <= PRIME; pk <= 2'd0; end
            end
            PRIME: begin
                pk <= pk + 2'd1;
                case (pk)
                    2'd0: begin gp <= lg; ip <= lr; end
                    2'd1: begin gc <= lg; ic <= lr; end
                    2'd2: begin gx <= lg; ix <= lr; end
                    default: ;
                endcase
                if (pk == 2'd2) begin
                    st <= BUILD; sub <= 1'b0; m <= cs;
                end
            end
            BUILD: if (far) begin n <= cs; fh <= 1'b1; hl <= 6'd0; st <= TAIL; tk <= 1'b0; end
            else if (act) begin
                if (keep || mk) begin
                    lw <= 1'b1; lwb <= !bank; lwi <= m; lwd <= keep ? gc : gn; m <= m + 4'd1;
                end
                if (mk) begin
                    jv <= 1'b1; jo <= gc; joi <= ic; ji <= sp ? gp : gx; jii <= sp ? ip : ix; jn <= gn;
                    if (pfull) ovf <= 1'b1;
                    if (pool == 5'd31) pfull <= 1'b1; else pool <= pool + 5'd1;
                end
                sub <= two;
                if (adv) begin gp <= gc; ip <= ic; gc <= gx; ic <= ix; gx <= lg; ix <= lr; end
                if (bend) begin
                    st <= DRAIN;
                    n <= m + 4'(keep || mk); hl <= hl & ~hl_oh; bank <= !bank;
                end
            end
            DRAIN: if (hl == 6'd0 || n == cs) begin st <= TAIL; tk <= 1'b0; end else st <= PLANE;
            TAIL: if (!i6v) begin tk <= 1'b1; if (tk) st <= DONE; end
            DONE: if (fin && run) st <= IDLE;
            default: st <= IDLE;
        endcase
        // the first list goes in as its walk begins
        if (ld != 3'd0) begin
            lw <= 1'b1; lwb <= 1'b0; lwi <= {1'b0, ld}; lwd <= ld == 3'd1 ? l_la[9:5] : ld == 3'd2 ? l_la[14:10] : l_la[19:15];
            ld <= ld == 3'd3 ? 3'd0 : ld + 3'd1;
        end
        if (rst) begin
            st <= IDLE; jv <= 1'b0; ps <= 2'd0; rv <= 1'b0; rs <= 1'b0; ion <= 1'b0; rd <= 1'b0; cw <= 1'b0; lw <= 1'b0; ld <= 3'd0;
            w1v <= 1'b0; w2v <= 1'b0; i1v <= 1'b0; i2v <= 1'b0; i3v <= 1'b0; i4v <= 1'b0; i5v <= 1'b0; i6v <= 1'b0; bw <= 2'd0;
        end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    logic [4:0] c_in [1:6];
    always_ff @(posedge clk) begin
        c_in[1] <= in_; for (int k = 2; k <= 6; k++) c_in[k] <= c_in[k - 1];
        if (!rst && i6v && inw != c_in[6]) $error("gpu3d_gxclip: a word of group %0d's vertex goes to group %0d", c_in[6], inw);
    end
    // synthesis translate_on
`endif
endmodule

// one write port, one read port with an enable (its word stays while re is 0), one M10K up to 256 x 40
module gpu3d_gxcl_ram #(
    parameter int W = 36, AW = 6
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] wa,
    input  logic [W-1:0]  d,
    input  logic          re,
    input  logic [AW-1:0] ra,
    output logic [W-1:0]  q
);
    (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (we) mem[wa] <= d;
        if (re) q <= mem[ra];
    end
endmodule

// The same unit in less room (gpu3d_gxeng CLU1; the ports, the passes, the order of the vertices and their words are gpu3d_gxclip's):
//  - One adder (u) makes e in WALK, passes a word's base to the memory and turns e(out)'s sign as the division starts.
//  - One M10K (u_m) keeps e by the vertex's group (0-31) and the bases with their word's place (32-35), three clocks behind the
//    write, in place of two MLABs, the operands' registers and the slots' delay line.
//  - No job waits: BUILD stands at an outside vertex until its division starts (e(in), e(out), their difference: three clocks,
//    beside the division before). Its own groups are the job's, so no copies of them. A plane cuts a convex polygon in two places at
//    most, so that costs no clock there; a third new vertex of one plane waits for the first one's words to leave the memory's port.
//  - A fraction of 1 and more reads the inside vertex on both ports: the difference is 0, the base is its word.
//  - The window (gp, gc, gx) is a shift register from WALK on: its first two places are WALK's own pipeline.
module gpu3d_gxclip1 #(
    parameter logic [10:0] A_LA = 11'h0, A_LN = 11'h0, A_POOL = 11'h0, A_OCM = 11'h0, A_CATTR = 11'h0,
    parameter int G_P = 0, G_C = 4, G_T = 8,
    parameter bit CLIPRED = 1'b1,
    // CWN (#4438 om -> the token queue's address -1.043 ns, -> pw_d -0.145; #4435 ix 0.441 to spare): the write due in the next clock without
    // asking whether this vertex makes a new one. A division begins and ends at a vertex that does, so its end is enough; the same clocks
    parameter bit CWN = 1'b0,
    // CWR (#4444 the finish unit's dvb -> pw_d -0.829, -> dv_v 0.130, pw_w 0.107 to spare): CWN's division end in one cell of its own, off the wires
    // of dt and ds to the divider; the same clocks
    parameter bit CWR = 1'b0
) (
    input  logic         clk, rst,
    input  logic         we,
    input  logic [10:0]  wa,
    input  logic [31:0]  wd,
    input  logic [19:0]  l_la,
    input  logic [3:0]   l_ln,
    input  logic [1:0]   l_cs,
    input  logic         run, box, can,
    output logic         fin, none, ovf,
    output logic         rd,
    output logic [10:0]  ra,
    output logic [9:0]   rb,
    input  logic [31:0]  qa, qb,
    output logic         cw, cw_n,
    output logic [10:0]  cwa,
    output logic [31:0]  cwd,
    output logic         mo,
    output logic [31:0]  mao, mbo,
    input  logic [63:0]  acc,
    output logic         dr, dt, ds,
    output logic [63:0]  dnum,
    output logic [31:0]  dden,
    input  logic         dbusy,
    input  logic [31:0]  dq
);
    typedef enum logic [2:0] {IDLE, PLANE, WALK, PRIME, BUILD, DRAIN, TAIL, DONE} st_t;
    st_t         st;
    logic [5:0]  ocm;
    logic        fara;
    always_ff @(posedge clk) if (we) begin
        if (wa == A_OCM) ocm <= wd[5:0];
        if (wa == A_CATTR) fara <= wd[12];
    end
    // ---- the halves to go, in order: z+, z-, y+, y-, x+, x-
    logic [5:0]  hl;
    wire  [5:0]  hl_oh = hl & (~hl + 6'd1);
    wire         last  = (hl & ~hl_oh) == 6'd0;
    wire         sg    = |(hl_oh & 6'b010101);                         // comp > w outside
    wire  [1:0]  comp  = |hl_oh[1:0] ? 2'd2 : |hl_oh[3:2] ? 2'd1 : 2'd0;
    wire         far   = hl_oh[0] && !fara;                            // z > w without the attribute bit: nothing is left
    logic [1:0]  pcomp;                     // the last WALK's plane and side: its jobs' too (they end before the next one begins)
    logic        psg;
    // ---- the list: two banks of groups (the reused pair stays entries 0 and 1, always read from bank 0)
    logic        bank, cs2;
    logic [3:0]  n, m;                      // its length; the new list's
    logic [2:0]  ld;                        // the first list's entries still to copy in
    logic [4:0]  pool, jbase;               // the next new group; the first one of this plane
    logic        pfull;                     // (none left: group 31 again)
    logic        lw, lwb;
    logic [3:0]  lwi;
    logic [4:0]  lwd, lg;
    logic [1:0]  pk;                        // PRIME's step
    logic [3:0]  ix, ic;                    // the entries in gx and gc
    wire  [3:0]  cs  = {2'd0, cs2, 1'b0};
    wire  [3:0]  nm1 = n - 4'd1;
    wire         pk0 = st == PRIME && pk == 2'd0;                      // (the entry before the first one: ix is the last one's)
    wire  [3:0]  lr  = pk0 ? (cs2 ? 4'd1 : ix) : ix == nm1 ? 4'd0 : ix + 4'd1;
    wire         lrr = cs2 && lr < 4'd2;                               // a reused vertex
    gpu3d_lram #(.W(5), .AW(5)) u_l (.clk, .we(lw), .waddr({lwb, lwi}), .wdata(lwd), .raddr({bank && !lrr, lr}), .rdata(lg));
    // ---- the window: the previous, this and the next entry, {reused, group}, and which are outside
    logic [5:0]  gp, gc, gx;
    logic        op_, oc_;
    logic [15:0] om;
    logic        w1v, w2v;                  // WALK's data: the entry in gx, then in gc
    logic [32:0] u;
    wire         ox_ = om[ix];
    logic        sub;                       // this vertex's first new vertex is made
    wire         sp   = oc_ && !op_ && !sub, sn = oc_ && !ox_;         // a new vertex towards the previous, the next one
    wire         mk   = sp || sn;                                      // (sp first)
    wire         keep = !oc_;
    wire         two  = sp && sn;
    wire  [4:0]  gn   = pfull ? 5'd31 : pool;
    // ---- the job at this vertex: e(in) read, e(out) read, their difference, ready
    logic [1:0]  ps;
    logic        jd;                        // its division has begun
    logic [31:0] pe;
    logic        rv, rs;                    // a division runs; its first clock (dbusy not up yet)
    logic [5:0]  ri;                        // its inside, outside and new groups
    logic [4:0]  ro, rn;
    logic        ion;                       // the words of a job are being read
    logic [3:0]  ik;
    logic [5:0]  ii;
    logic [4:0]  io, in_, inw;
    logic [31:0] g;
    logic        i1v, i2v, i3v, i4v, i5v, i6v;
    logic [3:0]  i2k;
`ifdef GXCLIP1_BUSY_MUT
    wire         wip  = 1'b0;                                          // (mutant: a job's e read beside the words of another)
`else
    wire         wip  = ion || i1v || i2v || i3v || i4v || i5v;        // words before the memory's read
`endif
    wire         job  = st == BUILD && !far && mk && !jd;
    wire         igo  = rv && !rs && !dbusy && !ion;
`ifdef GXCLIP1_IGO_MUT
    wire         p0   = job && ps == 2'd0 && !wip;                     // (mutant: its division would start beside the words' third clock, on the adder)
`else
    wire         p0   = job && ps == 2'd0 && !wip && !igo;
`endif
    wire         rgo  = ps == 2'd3 && (rv ? igo : !dbusy);             // (busy without a division of ours: gpu3d_gxfin's rows, a vertex on them)
    wire         act  = st == BUILD && (!mk || jd || rgo) && !(last && i6v);
    wire         adv  = act && !two;                                   // on to the next entry
    wire         bend = adv && ix == 4'd0;                             // (the next one is the first again)
    wire         sh   = st == WALK || st == PRIME || adv;
    wire  [5:0]  jin  = sp ? gp : gx;
    // ---- the memory
    logic [35:0] mq;
    logic [1:0]  bw;                        // the ring of bases (free running)
    wire  [31:0] eq = mq[31:0];
    gpu3d_gxcl_ram #(.W(36), .AW(6)) u_m (.clk, .we(w2v || i2v), .wa(w2v ? {1'b0, gc[4:0]} : {4'b1000, bw}), .d({i2k, u[31:0]}),
        .re(p0 || ps == 2'd1 || i5v), .ra(i5v ? {4'b1000, bw + 2'd1} : {1'b0, ps == 2'd1 ? gc[4:0] : jin[4:0]}), .q(mq));
    // ---- the words
    wire         red  = i2k == 4'(G_C), col = i2k == 4'(G_C + 1) || i2k == 4'(G_C + 2);
`ifdef GXCLIP1_ONE_MUT
    wire  [5:0]  ib   = {1'b0, io};                                    // (mutant: a fraction of 1 still from the outside vertex)
`else
    wire  [5:0]  ib   = g[31] ? ii : {1'b0, io};
`endif
    wire         fli  = (col || red && !CLIPRED) && ii[4:0] < jbase, flo = (col || red && !CLIPRED) && ib[4:0] < jbase;
`ifdef GXCLIP1_W24_MUT
    wire         wa24 = w2v && gc[5], wb24 = 1'b0;                     // (mutant: a reused vertex's whole w)
`else
    wire         wa24 = w2v ? gc[5] : ii[5] && i2k == 4'(G_P + 3), wb24 = !w2v && ib[5] && i2k == 4'(G_P + 3);
`endif
`ifdef GXCLIP1_RED_MUT
    wire         rlo  = 1'b0;                                          // (mutant: red's low bits kept)
`else
    wire         rlo  = red && CLIPRED;
`endif
    // (in WALK the memory's words are Position[3] and Position[comp]: i2k is Position[3]'s, no fill)
    wire  [31:0] vi   = {qa[31:24] & {8{!wa24}}, qa[23:12], qa[11:0] & {12{!rlo}} | {12{fli}}};
    wire  [31:0] vo   = {qb[31:24] & {8{!wb24}}, qb[23:12], qb[11:0] & {12{!rlo}} | {12{flo}}};
    // ---- the adder: w - s comp; 0 + a word's base; 0 - e(out)
    wire         ub   = w2v || i2v, us = w2v && psg;
    wire  [32:0] ua   = {vi[31], vi} & {33{w2v}};
    wire  [32:0] uo   = ub ? {vo[31], vo} ^ {33{us}} : ~{eq[31], eq};
`ifdef GXCLIP1_SGN_MUT
    assign u = ua + uo + 33'(!ub);                                     // (mutant: an on-plane vertex outside)
`else
    assign u = ua + uo + 33'(!ub || us);
`endif
    assign dr   = job;
    assign dt   = igo;
    assign ds   = rgo;
    assign dnum = {u, 31'd0};
    assign dden = pe;
    function automatic logic [3:0] kw(input logic [3:0] s, input logic [1:0] c);
        case (s)
            4'd0:    kw = 4'(G_P + 3);
            4'd1:    kw = 4'(G_P) + {2'd0, c};
            4'd2:    kw = 4'(G_P) + {3'd0, c == 2'd0};
            4'd3:    kw = 4'(G_P) + {2'd0, c == 2'd2 ? 2'd1 : 2'd2};
            4'd4:    kw = 4'(G_C);
            4'd5:    kw = 4'(G_C + 1);
            4'd6:    kw = 4'(G_C + 2);
            4'd7:    kw = 4'(G_T);
            default: kw = 4'(G_T + 1);
        endcase
    endfunction
    wire  [3:0]  ka   = kw(ik, pcomp);
    logic [31:0] d;                         // in - out
    assign mo  = i3v;
    assign mao = d;
    assign mbo = g;
    // out + trunc0(product / 2^31); Position[comp] is +-Position[3] (the word written last)
    wire         i6c  = mq[35:32] == 4'(G_P) + {2'd0, pcomp};
    wire  [31:0] ra_  = i6c ? cwd ^ {32{!psg}} : mq[31:0];
    wire  [31:0] rb_  = i6c ? 32'd0 : acc[62:31];
    wire         rc_  = i6c ? !psg : acc[63] && acc[30:0] != 31'd0;
    wire         idle_j = !rv && !ion;                                 // no job still reads (PLANE, DONE: none begins)
    logic        fh;                        // the far plane ended the clip
    logic        tk;
    assign none = n == 4'd0 || fh;
    assign fin  = st == DONE && idle_j && !(i1v || i2v || i3v || i4v || i5v || i6v || cw);
`ifdef GXCLIP1_CWR_MUT
    wire         rgo_e = ps == 2'd3 && !dbusy && !rv;                  // (mutant: not where the next division follows the one that ends)
`else
    wire         rgo_e = ps == 2'd3 && !dbusy && (!rv || !rs && !ion);
`endif
    (* keep = 1 *) wire rgo_k = rgo_e;
    wire         rgo_c = CWR ? rgo_k : rgo;
`ifdef GXCLIP1_CWN_MUT
    wire         cwn_f = i6v || last && st == BUILD && (keep || jd) || st == TAIL;             // (mutant: a new vertex whose division begins at once is not listed)
`else
    wire         cwn_f = i6v || last && st == BUILD && (keep || jd || rgo_c) || st == TAIL;
`endif
    assign cw_n = CWN ? cwn_f : i6v || last && act && (keep || mk) || st == TAIL;
    always_ff @(posedge clk) begin
        lw <= 1'b0;
        // reads
        rd <= ion && ik != 4'd1 || st == WALK;
        ra <= {2'b01, ion ? ii[4:0] : lg, ka};                         // (WALK: ik is 0, Position[3])
        rb <= {1'b1, ion ? ib[4:0] : lg, 4'd0} | {6'd0, ion ? ka : 4'(G_P) + {2'd0, pcomp}};
        w1v <= st == WALK; w2v <= w1v;
        if (w2v) om[ic] <= u[32];
        i1v <= ion; i2v <= i1v; i3v <= i2v; i4v <= i3v; i5v <= i4v; i6v <= i5v;
        i2k <= ra[3:0];
        d  <= vi - vo;
        bw <= bw + 2'd1;
        // the window
        if (sh) begin gp <= gc; gc <= gx; gx <= {lrr, lg}; ic <= ix; ix <= lr; op_ <= oc_; oc_ <= ox_; end
`ifndef GXCLIP1_BYP_MUT
        if (w2v && !cs2) oc_ <= u[32];                                 // (PRIME's second step: the last entry's bit, not in om yet)
`endif
        // writes
        cw <= cw_n;
        if (ik[2]) inw <= in_;                                         // (after the last job's last write, before this one's first)
        if (i6v) begin
`ifdef GXCLIP1_IN_MUT
            cwa <= {2'b01, in_, mq[35:32]};                            // (mutant: a job's last words into the next one's group)
`else
            cwa <= {2'b01, inw, mq[35:32]};
`endif
            cwd <= ra_ + rb_ + 32'(rc_);
        end else if (st == TAIL) begin
            cwa <= tk ? A_POOL : A_LN;
            cwd <= tk ? {21'd0, 2'b01, gn, 4'd0} : {28'd0, n};
        end else begin
            cwa <= A_LA + {7'd0, m};
            cwd <= {21'd0, 2'b01, keep ? gc[4:0] : gn, 4'd0};
        end
        // the jobs
        ps <= rgo ? 2'd0 : p0 || ps == 2'd1 || ps == 2'd2 ? ps + 2'd1 : ps;
        if (ps == 2'd1) pe <= eq; else if (ps == 2'd2) pe <= pe - eq;  // (eq stays e(out) until the division starts)
        jd <= (jd || rgo) && !act;
        rs <= rgo;
        if (rgo) begin rv <= 1'b1; ro <= gc[4:0]; ri <= jin; rn <= gn; end
        else if (igo) rv <= 1'b0;
        if (igo) begin
`ifdef GXCLIP1_G_MUT
            g <= dq;                                                   // (mutant: the fraction truncated)
`else
            g <= dq + 32'd1;
`endif
            io <= ro; ii <= ri; in_ <= rn; ion <= 1'b1;
        end else if (ion) begin
            ik <= ik + 4'd1;
            if (ik == 4'd8) begin ion <= 1'b0; ik <= 4'd0; end
        end
        // the list
        case (st)
            IDLE: if (run && can) begin
                st <= PLANE; ld <= 3'd1; cs2 <= l_cs[1] && !box; n <= l_ln; bank <= 1'b0;
                hl <= {ocm[3], ocm[0], ocm[4], ocm[1], ocm[5], ocm[2]};
                pool <= box ? 5'd16 : 5'd8; pfull <= 1'b0; pcomp <= 2'd3; ovf <= 1'b0; fh <= 1'b0;
                lw <= 1'b1; lwb <= 1'b0; lwi <= 4'd0; lwd <= l_la[4:0];
            end
            PLANE: if (idle_j) begin                                   // (the last job's words are read; its position is written
                st <= WALK; ix <= nm1; pcomp <= comp; psg <= sg;       //  before the walk reads it: slots 0-3 come first)
`ifdef GXCLIP1_BASE_MUT
                jbase <= pool;                                         // (mutant: a half's own new vertices filled in the other half)
`else
                if (comp != pcomp) jbase <= gn;
`endif
            end
            WALK: if (lr == nm1) begin st <= PRIME; pk <= 2'd0; end
            PRIME: begin
                pk <= pk + 2'd1;
                if (pk == 2'd2) begin st <= BUILD; sub <= 1'b0; m <= cs; end
            end
            BUILD: if (far) begin n <= cs; fh <= 1'b1; hl <= 6'd0; st <= TAIL; tk <= 1'b0; end
            else if (act) begin
                if (keep || mk) begin
                    lw <= 1'b1; lwb <= !bank; lwi <= m; lwd <= keep ? gc[4:0] : gn; m <= m + 4'd1;
                end
                if (mk) begin
                    if (pfull) ovf <= 1'b1;
                    if (pool == 5'd31) pfull <= 1'b1; else pool <= pool + 5'd1;
                end
                sub <= two;
                if (bend) begin
                    st <= DRAIN;
                    n <= m + 4'(keep || mk); hl <= hl & ~hl_oh; bank <= !bank;
                end
            end
            DRAIN: if (hl == 6'd0 || n == cs) begin st <= TAIL; tk <= 1'b0; end else st <= PLANE;
            TAIL: if (!i6v) begin tk <= 1'b1; if (tk) st <= DONE; end
            DONE: if (fin && run) st <= IDLE;
            default: st <= IDLE;
        endcase
        // the first list goes in as its walk begins
        if (ld != 3'd0) begin
            lw <= 1'b1; lwb <= 1'b0; lwi <= {1'b0, ld}; lwd <= ld == 3'd1 ? l_la[9:5] : ld == 3'd2 ? l_la[14:10] : l_la[19:15];
            ld <= ld == 3'd3 ? 3'd0 : ld + 3'd1;
        end
        if (rst) begin
            st <= IDLE; jd <= 1'b0; ps <= 2'd0; rv <= 1'b0; rs <= 1'b0; ion <= 1'b0; ik <= 4'd0; rd <= 1'b0; cw <= 1'b0; lw <= 1'b0; ld <= 3'd0;
            w1v <= 1'b0; w2v <= 1'b0; i1v <= 1'b0; i2v <= 1'b0; i3v <= 1'b0; i4v <= 1'b0; i5v <= 1'b0; i6v <= 1'b0; bw <= 2'd0;
        end
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    logic [4:0] c_in [1:6];
    always_ff @(posedge clk) begin
        c_in[1] <= in_; for (int k = 2; k <= 6; k++) c_in[k] <= c_in[k - 1];
        if (!rst && i6v && inw != c_in[6]) $error("gpu3d_gxclip1: a word of group %0d's vertex goes to group %0d", c_in[6], inw);
        if (!rst && CWR && rgo_k != rgo) $error("gpu3d_gxclip1 CWR: a division's end %b, ps %0d rv %b rs %b ion %b", rgo_k, ps, rv, rs, ion);
        if (!rst && CWN && cwn_f != (i6v || last && act && (keep || mk) || st == TAIL)) $error("gpu3d_gxclip1 CWN: the write due %b, mk %b jd %b rgo %b", cwn_f, mk, jd, rgo);
        if (!rst && w2v && i2v) $error("gpu3d_gxclip1: a walk's e beside a word's base");
        if (!rst && i5v && (p0 || ps == 2'd1)) $error("gpu3d_gxclip1: a base and an e read in one clock");
        if (!rst && ps[1] && (i5v || i6v)) $error("gpu3d_gxclip1: e(out) read over before its division starts");
        if (!rst && rgo && ub) $error("gpu3d_gxclip1: the adder is not free as a division starts");
        if (!rst && st == BUILD && bend && !far && !(jd || rgo) && mk) $error("gpu3d_gxclip1: a plane ends without its last vertex");
    end
    // synthesis translate_on
`endif
endmodule
