// Final pass of gpu3d_raster (ScanlineFinalPass): edge marking, fog and
// anti-aliasing of line f once line f+1 is rendered, nine cycles per pixel,
// clearing line f-1 (whose ring slot line f+3 reuses) as it goes. Owns the
// fog-density and edge-colour tables.
module gpu3d_fpass #(
    parameter bit DS_AA0 = 1,         // see gpu3d_raster
    // 0 (gpu3d_raster FEAT_FOG = 0): no fog datapath. DISPCNT's fog bits then read 0, so the
    // density chain is dead, but it feeds the lanes AA shares, and synthesis keeps it unless
    // it is cut here (Yosys, AA on: -282 cells, -214 FF, -3 DSP multipliers, the two tables)
    parameter bit FOG = 1,
    // FPSKIP: a pixel skips the fog steps the frame does not use: without
    // fog (DISP3DCNT bit 7) F_FT, F_4W and F_4 (F_EM sets the colours as they
    // would without fog), without AA (bit 4) the lower layer's fog (F_4W,
    // F_4: its colour is only seen through AA). 9 -> 6 or 7 clocks a pixel
    parameter bit FPSKIP = 0,
    // FPCLR: the clear of line f-1 at x waits from F_3 on (its read is taken
    // then) for a clock the renderer does not write, not from F_5: F_5 holds
    // only while it is still waiting
    parameter bit FPCLR = 0,
    // TR3 (gpu3d_raster, no edge marking): the line buffers are three slots
    // (line mod 3); the pass clears its own line at x (it has read it), not
    // the line above, whose slot holds the line two below now
    parameter bit TR3 = 0,
    // LOW (gpu3d_raster FEAT_AA): the lower layer's fog is computed (F_3B-F_4). Its colour (fp_bcol) is only
    // seen through AA, so without AA (DISPCNT bit 4 reads 0) the pass fogs the top pixel alone and uses the
    // lower layer's slots for the top's table reads: the index is registered at F_2, T[id] is read at F_3
    // from that register and T0 at F_3B from a registered address. No table address then comes from the
    // depth select, the subtract and the shift multiply in the same clock (NDSDevFog #3800 13asR: fst.F_3B ->
    // u_fog, -0.352 ns). The density is in fog_dt at F_EM as before: same states, pixels and clocks. The
    // product's operands load fm_a and fm_b themselves (T1 - T0 as T0 lands: F_3B top, F_EM lower; the fraction
    // from fz_frac: F_3 top, F_FT lower, which fz holds from F_3B), not through fq_dd and fq_frac
    parameter bit LOW = 1,
    // EDGE (gpu3d_raster FEAT_EDGE): edge marking (0: DISPCNT bit 5 reads 0, em is 0)
    parameter bit EDGE = 1,
    // LB1 (gpu3d_raster LB1, the lean pass: !LOW, !EDGE): the line buffer's one read port is the pass's only in
    // the clocks the pixel pipeline leaves (rd_gnt). The lean pass reads one entry a pixel: x = 0 at F_0, which
    // waits for the port, and the next pixel (x + 1), taken in any clock of this pixel from F_2 on that has the
    // port (nx_iss: it lands the clock after into fp_nxt and fd_r); F_5 waits for it (nx_have). The up and down
    // reads (edge marking only) are not made. Pixels unchanged; a pixel takes more clocks when the port is busy
    parameter bit LB1 = 0,
    // EDL (gpu3d_raster EDL, with LB1 and TR3; EDGE is 0 then): edge marking on the lean pass, DISPCNT bit 5
    // (edl_on). An entry's attr bit 0 says it has an edge flag. One comparator against the current pixel, a clock
    // for each neighbour: the line above from a RAM of its own (ID and depth, written as a pixel goes out), then the
    // next pixel as it lands (that one compare is also the next pixel's left test), then, only for an edge pixel
    // that nothing marked yet, the line below (its own read of the line buffer). A marked pixel's colour is
    // replaced in fp_cur from the table, a clock before it goes out. Off the screen the neighbour is the clear
    // plane, and every such read finds it: right of x = 255 the line's own x = 0, cleared by then, which is also
    // what fp_cur holds when the next line's x = 0 lands; below line 191 the slot of line 189, cleared; above line
    // 0 the RAM, which F_P1 fills at the frame's start with an entry the renderer's clear has just written
    parameter bit EDL = 0
    // LB1 with LOW (gpu3d_raster LBA): anti-aliasing with the lower layer on the lean pass. The lower layer is a RAM
    // of its own with one read a clock, given as the top's (rd_gnt); the pass reads it (bot_raddr) only for a pixel
    // whose top has an edge flag (AA on), in F_2, which holds for the port (rd_urg), landing in fp_bot at F_3 with the
    // top's coverage[4:2] (the lower layer's entry carries them; the top's its low two), merged into fp_cur there.
    // The fog states run as LOW's; edge marking (EDL) can mark the pixel up to F_5, so the top's colour and
    // attributes are wires of fp_cur (as LEAN's) and the top's fog (F_FT; F_EM without fog) waits for the marking
    // (e_rdy). A marked pixel's coverage becomes 0x10 (GPU3D_Soft.cpp: "break antialiasing coverage"). The fogged
    // colours go back into the entries they came from (F_FT: fp_cur's, final then; F_4: fp_bot's), which the AA
    // blend (F_5) reads: no fp_col_q, fp_bcol_q
    ,
    // DPA (LBA only; else no effect): every subtract that feeds a multiply sits in the multiplier's DSP pre-adder,
    // not in logic, and the four lanes go two a block: the fog depth ((z >> 2) - (offset << 7)) * (1 << shift) in
    // one 27x27 block (was a 25-bit subtract, two blocks and their sum in logic), the density (T1 - T0) * fraction
    // with T1 held instead of the difference, the lanes (x - base) * f in two blocks (gpu3d_lane2; were four, with
    // eight subtracts), and one base + product sum a lane for fog and AA both. Pixels and clocks unchanged
    parameter bit DPA = 1,
    // DTQ (with DPA's density): the product and the 127 test go into registers before the add of T0 (#4419: fm_t1 -> fog_dt
    // -1.661 ns). The top's operands stand from F_4A on, its density is taken at F_EM; the lower layer's stand from F_FT on, as its
    // fraction loads at F_EM's end instead of F_FT's, and it is taken at F_4W. Same pixels, same clocks (gpu3d_raster TSR bit 2)
    parameter bit DTQ = 0
) (
    input  logic         edl_on,        // EDL: edge marking on (DISP3DCNT bit 5)
    input  logic         clk,
    input  logic         rst,
    input  logic         rd_gnt,        // LB1: the line buffer's read is the pass's this clock
    output logic         rd_urg,        // LB1: the pass waits for nothing but its read (F_0, or F_5 without the next pixel)
    input  logic [15:0]  dispcnt,
    input  logic [31:0]  clear_attr1,
    input  logic [14:0]  clear_depth,
    input  logic [20:0]  fog_color,
    input  logic [14:0]  fog_offset,
    input  logic         tbl_we,
    input  logic [1:0]   tbl_sel,
    input  logic [4:0]   tbl_addr,
    input  logic [14:0]  tbl_data,
    input  logic         frame_go,
    input  logic [7:0]   lines_done,
    // line buffer (its own read copies, address {slot, x}): reads of lines
    // fp_y-1, fp_y, fp_y+1, and a clear of line fp_y-1 at fp_x when granted
    output logic [9:0]   top_raddr,
    output logic [9:0]   bot_raddr,
    input  logic [70:0]  top_q,
    input  logic [70:0]  bot_q,
    output logic         fp_clr_req,
    output logic [9:0]   fp_clr_addr,
    input  logic         fp_clr_ack,
    input  logic         px_hold,       // the pixel may not go out yet (3D ring staging: nds_gpu3d YLIM2)
    output logic [7:0]   fp_y,
    output logic [7:0]   fp_done,
    output logic         fp_run,
    output logic         fp_act,        // a line in progress (its reads)
    output logic         frame_done,
    output logic         px_valid,
    output logic [7:0]   px_x,
    output logic [7:0]   px_y,
    output logic [22:0]  px_color
);
    localparam int LW = 71;   // {attr (packed) 24, depth 24, colour 23}
    function automatic [5:0] exp5(input [4:0] c);  // 5-bit -> 6-bit colour
        exp5 = (c != 0) ? {c, 1'b1} : 6'd0;
    endfunction
    function automatic [5:0] lerp6(input [5:0] base, input [16:0] p, input [3:0] k);
        lerp6 = 6'($signed({1'b0, base}) + ($signed(p) >>> k));
    endfunction
    // line-buffer entry fields
    // The attribute keeps only the bits any write can set (0-4, 8-12, 15,
    // 16-22, 24-29), packed to 24.
    function automatic [23:0] a_pack(input [31:0] a);
        a_pack = {a[29:24], a[22:16], a[15], a[12:8], a[4:0]};
    endfunction
    function automatic [31:0] a_unpack(input [23:0] p);
        a_unpack = {2'b0, p[23:18], 1'b0, p[17:11], p[10], 2'b0, p[9:5], 3'b0, p[4:0]};
    endfunction
    function automatic [22:0] e_color(input [LW-1:0] e); e_color = e[22:0];  endfunction
    function automatic [23:0] e_depth(input [LW-1:0] e); e_depth = e[46:23]; endfunction
    function automatic [31:0] e_attr (input [LW-1:0] e); e_attr  = a_unpack(e[70:47]); endfunction
    function automatic [5:0]  e_pid  (input [LW-1:0] e); e_pid   = e[70:65]; endfunction

    // ------------------------------------------------------------------
    // tables
    // ------------------------------------------------------------------
    // edge colours: an MLAB read combinationally (nds-fit #433 built the
    // inferred array as 120 flops and a mux); the toon table is a RAM in the
    // pipeline, P14
    logic [2:0]  et_ra;
    logic [14:0] et_q;
    gpu3d_lram #(.W(15), .AW(3)) u_edge_tbl (.clk, .we(tbl_we && tbl_sel == 2'd1), .waddr(tbl_addr[2:0]),
        .wdata(tbl_data), .raddr(et_ra), .rdata(et_q));
    // fog density table. LOW: one copy (entry k at address k), read twice a
    // layer: T[id] the clock the index is formed, then T[id-1] (T[0] for id
    // 0, T[0] below the offset, T[31] for id >= 32: the off-table entries).
    // !LOW: pairs, below
    logic [6:0]  fog_q;
    logic [4:0]  fog_a;
    wire         fog_we = FOG && tbl_we && tbl_sel[1];
    // !LOW (no AA: the top layer's fog alone): the table as pairs, entry k = {T[k-1], T[k]} with T[-1] = T[0]
    // (RenderFogDensityTable[k] and [k+1]), written in order 0-31 (nds_gpu3d's VBlank copy; fog_wp holds the
    // entry written last), so one read gives both interpolation ends. Its address comes from the registered
    // index and holds from F_2 to the next pixel's F_2, so the RAM's output register holds the pair through F_EM
    logic [13:0] fog_pq;
    logic [6:0]  fog_wp;
    generate if (LOW) begin : g_fog7
        gpu3d_ram #(.W(7), .AW(5), .STYLE("MLAB")) u_fog (
            .clk, .we(fog_we), .waddr(tbl_addr), .wdata(tbl_data[6:0]), .raddr(fog_a), .rdata(fog_q));
        assign fog_pq = '0;
        assign fog_wp = '0;
    end else begin : g_fogp
        always_ff @(posedge clk) if (fog_we) fog_wp <= tbl_data[6:0];
`ifdef G3D_FOG_PAIR_MUT
        wire [6:0] fog_lo = tbl_data[6:0];                                // (mutant: T[k-1] taken as T[k])
`else
        wire [6:0] fog_lo = (tbl_addr == 5'd0) ? tbl_data[6:0] : fog_wp;  // T[k-1] (T[0] at entry 0)
`endif
        gpu3d_ram #(.W(14), .AW(5), .STYLE("MLAB")) u_fog (
            .clk, .we(fog_we), .waddr(tbl_addr), .wdata({fog_lo, tbl_data[6:0]}), .raddr(fog_a), .rdata(fog_pq));
        assign fog_q = fog_pq[6:0];
`ifndef SYNTHESIS
`ifndef ALTERA_RESERVED_QIS
        // the pairs need the table written in order, as nds_gpu3d's copy and the testbench write it
        logic [5:0] fog_wn = 6'd0;
        always_ff @(posedge clk) if (fog_we) begin
            if (tbl_addr != 5'd0 && {1'b0, tbl_addr} != fog_wn)
                $error("gpu3d_fpass: fog table entry %0d written after entry %0d (the pairs need 0-31 in order)", tbl_addr, fog_wn - 6'd1);
            fog_wn <= {1'b0, tbl_addr} + 6'd1;
        end
`endif
`endif
    end endgenerate

    wire [23:0] clearz = {clear_depth, 9'h1FF};
    wire [5:0]  clear_pid = clear_attr1[29:24];

    // final pass, its own engine running beside the renderer: line f starts
    // once line f+1 is rendered, and clears line f-1 (slot of f+3) as it goes.
    // Nine cycles per pixel: the three top-layer reads (line above, line
    // below, next pixel) go out one per cycle and are latched.
    typedef enum logic [3:0] {
        F_IDLE, F_P0, F_P1, F_0, F_1, F_2, F_3, F_3B, F_4A, F_EM, F_FT, F_4W, F_4, F_5
    } fstate_t;
    fstate_t     fst;
    logic [7:0]  fp_x;
    // TR3: three slots (line mod 3; the line above is not kept: no edge marking)
    // (fy3 = fp_y mod 3 and fd3 = fp_done mod 3, counted with them: the slot is
    // a register, not a mod 3 of fp_y in the address path, fit #1020)
    logic [1:0]  fy3, fd3;
    wire  [1:0]  fy3_n = (fy3 == 2'd2) ? 2'd0 : fy3 + 2'd1;
    wire  [1:0]  fp_sl = TR3 ? fy3 : fp_y[1:0];
    wire  [1:0]  fp_up = TR3 ? ((fy3 == 2'd0) ? 2'd2 : fy3 - 2'd1) : fp_y[1:0] - 2'd1;
    wire  [1:0]  fp_dn = TR3 ? fy3_n : fp_y[1:0] + 2'd1;
    logic [LW-1:0] fp_cur, fp_prev, fp_nxt, fp_upe, fp_dne, fp_bot;
    // the neighbours (left, above, below) are only compared by polygon ID and
    // depth, and the lower layer only gives colour, depth and its fog flag:
    // the other bits are latched as 0, so they need no registers
    localparam logic [LW-1:0] M_NB  = {6'h3F, 18'h0, 24'hFFFFFF, 23'h0};
    localparam logic [LW-1:0] M_BOT = {13'h0, 1'b1, 10'h0, 24'hFFFFFF, 23'h7FFFFF};

    logic        nx_iss, nx_have;
    logic        bl_iss, bl_have, e_lh, e_lhn, e_acc, ec_done;   // EDL
    wire         ef = EDL && edl_on && fp_cur[47];
    wire         eh = e_lh || e_acc;
    always_comb begin
        case (fst)
            F_0, F_P0: top_raddr = {fp_sl, 8'd0};
            F_2:     top_raddr = NXW ? {fp_sl, 8'(fp_x + 8'd1)} : {fp_up, fp_x};
            F_3:     top_raddr = NXW ? {fp_sl, 8'(fp_x + 8'd1)} : {fp_dn, fp_x};
            default: top_raddr = {fp_sl, 8'(fp_x + 8'd1)};
        endcase
        if (EDL && fst != F_0 && fst != F_P0) top_raddr = {nx_have ? fp_dn : fp_sl, 8'(fp_x + 8'(!nx_have))};
        bot_raddr = {fp_sl, fp_x};
    end
    // LB1: the next pixel's read (from F_2 on, once, when the port is the pass's), landing a clock later
    localparam bit NXW = LB1 && !EDGE;
    localparam bit LBA = LB1 && LOW;
    wire         nx_win = fst != F_IDLE && fst != F_P0 && fst != F_P1 && fst != F_0 && fst != F_1;   // F_2 .. F_5 (Quartus Standard: no 'inside' in a wire)
    // (EDL: not in F_2, whose read would land in F_3, the line above's clock at the comparator)
    wire         nx_go  = NXW && nx_win && !nx_have && !nx_iss && rd_gnt && !(EDL && fst == F_2);
    // EDL: the current pixel is an edge (ef); a neighbour so far marks it (eh); the read of the line below
    wire         bl_go  = EDL && nx_win && nx_have && ef && !eh && !bl_have && !bl_iss && rd_gnt;
    wire         e_rdy  = !EDL || !ef || (eh ? ec_done : bl_have);
    // LBA: the lower layer is read for this pixel (its top has an edge flag, AA on); b_iss: that read lands now (F_3)
    wire         b_need = LBA && dispcnt[4] && fp_cur[47];
    logic        b_iss;
    // the pass waits for a read it has not made: F_5 (the next pixel, the line below), LBA's F_FT / F_EM without fog
    // (the marking), LBA's F_2 (the lower layer)
    wire         e_rdw  = (!nx_have && !nx_iss) || (EDL && nx_have && ef && !eh && !bl_have && !bl_iss);
    wire         f_wt   = fst == F_5 || (LBA && !e_rdy && (fst == F_FT || (fst == F_EM && FPSKIP && !(FOG && dispcnt[7]))));
    assign rd_urg = NXW && (fst == F_0 || (f_wt && e_rdw) || (fst == F_2 && b_need));
    assign fp_act = fst != F_IDLE;
    logic        clr_p;               // FPCLR: the clear of x is waiting
    assign fp_clr_req  = FPCLR ? clr_p : (fst == F_5);
    assign fp_clr_addr = {TR3 ? fp_sl : fp_up, fp_x};

    // ---- final pass (ScanlineFinalPass), nine cycles per pixel ----
    // CalculateFogDensity: RenderFogDensityTable[0] = T[0], [k] = T[k-1] for
    // k = 1..32, so entry id is T[id-1] (T[0] for id 0), entry id+1 is T[id].
    // density = T0 + (((T1-T0) * frac) >>> 17) (exact: T0*0x20000 is a
    // multiple of 2^17); the product runs on the final pass's own multiplier.
    // per layer (top from fp_cur at F_2, lower layer from fp_bot at F_3B):
    // index and fraction registered, T[id] read; next clock T0 read; then
    // T1 - T0, the product, the density (top by F_EM, lower by F_4W).
    // !LOW (the top layer only): (z - offset) >> 2 registered as the pixel
    // loads (fd_r: F_1 for x = 0, F_4A for x + 1), the index at F_2 (fz: id's
    // low 5 bits, id >= 32, the fraction, the borrow), the pair {T0, T1} read
    // from it at F_3, T1 - T0 into the multiply at F_4A, the density at F_EM;
    // the fogged colour is a wire (LEAN) through F_FT and F_5
    logic [23:0] fd_z;
    assign fd_z = (LOW && fst == F_3B) ? e_depth(fp_bot) : e_depth(fp_cur);
    logic [4:0]  fz_id;               // the table index's low 5 bits ...
    logic        fz_ge;               // ... and id >= 32 (off the table: T[31])
    logic [16:0] fz_frac;
    logic        fz_lt;               // depth below the fog offset
    // density as one multiply-add: (T1-T0) * frac + T0 << 17, >>> 17 (the
    // T0 of the same pixel and layer is still in fr_t0 when fm_p is used)
    logic signed [7:0] fm_a;
    logic [16:0] fm_b;
    // ((z - offset) >> 2) << shift, as a multiply by 1 << shift (a DSP block,
    // not a barrel shifter). Only z >= offset uses it, so the operand is the
    // 22-bit non-negative difference; the product keeps the 32-bit wrap. The
    // subtract's borrow is "below the offset".
    logic [31:0] fd_zz;
    wire  [24:0] fd_dif = {1'b0, fd_z} - {1'b0, fog_offset, 9'h0};
    // !LOW: the top pixel's difference registered as it loads from the line buffer (F_1: x = 0, F_4A: x + 1,
    // read at F_3B): fd_r = {borrow, (z - offset) >> 2}
    wire  [24:0] fd_difq = {1'b0, e_depth(top_q)} - {1'b0, fog_offset, 9'h0};
    logic [22:0] fd_r;
    localparam bit PA = DPA && LB1 && LOW;
    localparam bit PQ = PA && DTQ;
    logic        fd_lt;
    generate if (PA) begin : g_fdpa
        // the subtract in the multiplier's pre-adder (operands sized as a 27x27 block takes them: Quartus puts
        // both in one block): ((z >> 2) - (offset << 7)) * (1 << shift), signed. z's low two bits never reach
        // bits 23:2 of the difference (the offset's low nine are 0), so the product's low 22 + shift bits are
        // fd_dif[23:2]'s and a negative product is the borrow. Below the offset its bits 31:22 differ from the
        // 22-bit operand's product (the sign extends): only fz_ge takes them, and fz_lt overrides it at every read
        wire signed [25:0] fq_z = $signed({4'b0, fd_z[23:2]});
`ifdef G3D_DPA_MUT1
        wire signed [25:0] fq_o = $signed({5'b0, fog_offset, 6'b0});     // (mutant: the offset a bit low)
`else
        wire signed [25:0] fq_o = $signed({4'b0, fog_offset, 7'b0});
`endif
        wire signed [26:0] fq_d = fq_z - fq_o;
        wire signed [16:0] fq_h = $signed({1'b0, 16'd1 << dispcnt[11:8]});
        wire signed [43:0] fq_p = fq_d * fq_h;
        assign fd_zz = fq_p[31:0];
        assign fd_lt = fq_p[43];
    end else begin : g_fdn
        assign fd_lt = LOW ? fd_dif[24] : fd_r[22];
`ifdef G3D_FOG_DIF_MUT
        assign fd_zz = 32'((LOW ? fd_dif[23:2] : fd_difq[23:2]) * (16'd1 << dispcnt[11:8]));   // (mutant: the line buffer's current read)
`else
        assign fd_zz = 32'((LOW ? fd_dif[23:2] : fd_r[21:0]) * (16'd1 << dispcnt[11:8]));
`endif
    end endgenerate
    // table reads: T[id] with the index (F_2 top, F_3B lower layer), then
    // T[id-1] or the off-table entry from the registered index (F_3, F_4A)
    wire         fz_spec = fz_lt || fz_ge;
    // T[id-1] or the off-table entry, from the registered index
    wire  [4:0]  fz_a0 = fz_lt ? 5'd0 : fz_ge ? 5'd31 : (fz_id == 5'd0) ? 5'd0 : fz_id - 5'd1;
    logic [4:0]  fa_t0;           // !LOW: fz_a0 registered at F_3 for the F_3B read
    always_comb
        if (!LOW)
            fog_a = fz_lt ? 5'd0 : fz_ge ? 5'd31 : fz_id;               // T[id] and T[id-1], or the off-table entry
        else if (fst == F_3 || fst == F_4A)
            fog_a = fz_a0;
        else
            fog_a = fd_zz[21:17];
    logic        fr_spec;
    logic [6:0]  fr_t0, fr_t1;    // T0 (or the off-table entry), T1
    wire  [6:0]  fr_t0x = LOW ? fr_t0 : fog_pq[13:7];   // T0 (!LOW: the pair's T[id-1])
    wire  signed [25:0] fm_p = 26'(fm_a * $signed({1'b0, fm_b})) + $signed({2'b0, fr_t0x, 17'd0});
    // PA: T1 for the product (fm_t1) and T0 subtracted in the multiplier's pre-adder: it is in fr_t0 from the clock
    // fm_a took T1 - T0 on, as the T0 the sum adds. fm_t1 is fr_t1 a clock on, every clock (no enable, so no select
    // in front of it): the top's T1 (fr_t1 from F_3) is in it from F_3B's end through F_EM, where the top's density
    // is taken (fr_t1 takes the lower layer's at F_4A's end), the lower layer's from F_EM's end until the next
    // pixel's F_3B, past F_4W. (T1 - T0) * fraction, then + T0 from bit 17 (the product's bits 24:17 + T0, mod 256:
    // fm_p >>> 17)
    logic [6:0]  fm_t1;
`ifdef G3D_DPA_MUT3
    always_ff @(posedge clk) if (fst == F_3B) fm_t1 <= fr_t1;       // (mutant: the lower layer's product keeps the top's T1)
`else
    always_ff @(posedge clk) fm_t1 <= fr_t1;
`endif
    logic [7:0]  fm_dn;
    generate if (PA) begin : g_fmpa
        wire signed [16:0] fn_1 = $signed({10'b0, fm_t1});
        wire signed [16:0] fn_0 = $signed({10'b0, fr_t0});
        wire signed [17:0] fn_d = fn_1 - fn_0;
        wire signed [17:0] fn_f = $signed({1'b0, fm_b});
        wire signed [35:0] fn_p = fn_d * fn_f;
        logic [7:0] fn_pq;                       // DTQ: the product of the clock before
        always_ff @(posedge clk) fn_pq <= fn_p[24:17];
        assign fm_dn = 8'(fr_t0) + (PQ ? fn_pq : fn_p[24:17]);
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && PQ && (fst == F_EM && FOG && dispcnt[7] || fst == F_4W) && !fr_spec && fn_pq !== fn_p[24:17])
            $error("gpu3d_fpass DTQ: product %h, not %h (state %0d)", fn_pq, fn_p[24:17], fst);
        // synthesis translate_on
    end else begin : g_fmn
        assign fm_dn = 8'(fm_p >>> 17);
    end endgenerate
    logic [7:0]  fog_d;           // density for the step after the multiply
    // ... registered: the top's at F_EM, which only F_FT's lanes read (LEAN: through F_5), then (not LEAN) the lower
    // layer's at F_4W for F_4's
    logic [7:0]  fog_dt;
    logic [22:0] fp_ecol;         // top colour after edge marking
    wire  [7:0]  fog_dn = LOW ? (fr_spec ? {1'b0, fr_t0} : fm_dn)
                              : (fz_spec ? {1'b0, fog_pq[6:0]} : fm_dn);   // (!LOW, off the table: the entry read)
    wire         fog_mx;          // 127: counts as 128
    // PA: from registers, not behind the product and the adder (0.6.0 #4335: fr_t0 -> fog_dt's clear, -0.304 ns at slow 0C)
    generate if (PA) begin : g_fmx
        wire  fx_n = gpu3d_pkg::fog_full(fr_spec, fr_t0, fm_t1, fm_b);
        logic fx_q;                              // DTQ: the test of the clock before
        always_ff @(posedge clk) fx_q <= fx_n;
        assign fog_mx = PQ ? fx_q : fx_n;
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && PQ && (fst == F_EM && FOG && dispcnt[7] || fst == F_4W) && fx_q !== fx_n)
            $error("gpu3d_fpass DTQ: 127 test %b, not %b (state %0d)", fx_q, fx_n, fst);
        // synthesis translate_on
    end else begin : g_fmxn
        assign fog_mx = fog_dn >= 8'd127;
    end endgenerate
    assign fog_d = {fog_mx, fog_mx ? 7'd0 : fog_dn[6:0]};
    function automatic [22:0] fog_mix(input [22:0] c, input [16:0] p0, input [16:0] p1,
                                      input [16:0] p2, input [16:0] p3, input alpha_only);
        logic [4:0] a;
        a = 5'($signed({1'b0, c[22:18]}) + ($signed(p3) >>> 7));
        fog_mix = alpha_only ? {a, c[17:0]}
                             : {a, lerp6(c[17:12], p2, 7), lerp6(c[11:6], p1, 7), lerp6(c[5:0], p0, 7)};
    endfunction

    logic [22:0]   fp_col, fp_bcol;
    logic [31:0]   fp_attr;
    // LEAN (no AA, no edge marking): F_EM's loads (fp_attr, fp_ecol) equal their sources em_attr / em_col through
    // F_5 (fp_cur changes only at F_5's end; em is 0), the density fog_dt holds from F_EM to the next pixel's F_EM,
    // and only the AA blend reads fp_bcol or the lanes in F_5. So fp_attr, fp_ecol and fp_col (the fogged colour
    // F_FT took) are wires, the lanes always fog the top colour, and fp_bcol goes
    localparam bit LEAN = !LOW && !EDGE;
    logic [22:0]   fp_col_q, fp_bcol_q, fp_ecol_q;
    logic [31:0]   fp_attr_q;
    // edge marking of the current pixel: one neighbour per cycle as its
    // read arrives (F_3 left, F_3B above, F_4A below, F_EM right; the clear
    // values off the screen edge), accumulated in em_acc
    logic [22:0]   em_col;
    logic [31:0]   em_attr;
    logic          em_acc, em_hit;
    always_comb begin
        logic [5:0]  npid;
        logic [23:0] nz;
        logic        off;
        case (fst)
            F_3:     begin off = fp_x == 0;      npid = e_pid(fp_prev); nz = e_depth(fp_prev); end
            F_3B:    begin off = fp_y == 0;      npid = e_pid(fp_upe);  nz = e_depth(fp_upe);  end
            F_4A:    begin off = fp_y == 8'd191; npid = e_pid(fp_dne);  nz = e_depth(fp_dne);  end
            default: begin off = fp_x == 8'd255; npid = e_pid(fp_nxt);  nz = e_depth(fp_nxt);  end
        endcase
        if (off) begin npid = clear_pid; nz = clearz; end
        em_hit = (e_pid(fp_cur) != npid) && (e_depth(fp_cur) < nz);
    end
    always_comb begin
        logic [5:0]  pid;
        logic        em;
        logic [14:0] ec;
        ec = '0;
        em_attr = e_attr(fp_cur); em_col = e_color(fp_cur); pid = em_attr[29:24];
        et_ra = pid[5:3];
        em = EDGE && dispcnt[5] && em_attr[3:0] != 0 && (em_acc || em_hit);
        if (em) begin
            ec = et_q;
            em_col = {em_col[22:18], exp5(ec[14:10]), exp5(ec[9:5]), exp5(ec[4:0])};
            em_attr[12:8] = 5'h10;
        end
    end
    // F_5: the pixel goes out
    wire         e_adv = fst == F_5 && !px_hold && (FPCLR ? (!clr_p || fp_clr_ack) : fp_clr_ack) && (!NXW || nx_have) && e_rdy;
    // EDL: the line above, the comparator and the marked pixel's colour
    logic         e_hc, e_hb;           // the current pixel is in front of the neighbour; the neighbour in front of it
    logic [17:0]  e_col;
    generate if (EDL) begin : g_edl
        logic [29:0] ab_q;
        gpu3d_ram #(.W(30), .AW(8), .STYLE("M10K")) u_above (
            .clk, .we(fst == F_P1 || e_adv), .waddr(fp_x), .wdata({e_pid(fp_cur), e_depth(fp_cur)}),
            .raddr(fp_x), .rdata(ab_q));
        wire  [29:0] nb = fst == F_3 ? ab_q : {e_pid(top_q), e_depth(top_q)};
        wire  [24:0] nd = {1'b0, nb[23:0]} - {1'b0, e_depth(fp_cur)};
        wire         np = nb[29:24] != e_pid(fp_cur);
`ifdef G3D_EDL_MUT1
        assign e_hc = np && !nd[24];                        // (mutant: an equal depth marks too)
`else
        assign e_hc = np && !nd[24] && nd[23:0] != 24'd0;
`endif
        assign e_hb = np && nd[24];
        logic [14:0] ec;
        gpu3d_lram #(.W(15), .AW(3)) u_col (.clk, .we(tbl_we && tbl_sel == 2'd1), .waddr(tbl_addr[2:0]),
            .wdata(tbl_data), .raddr(fp_cur[70:68]), .rdata(ec));
        assign e_col = {exp5(ec[14:10]), exp5(ec[9:5]), exp5(ec[4:0])};
    end else begin : g_noedl
        assign e_hc = 1'b0;
        assign e_hb = 1'b0;
        assign e_col = '0;
    end endgenerate
    // AA blend of fp_col over fp_bcol (F_5)
    logic [22:0] fp_out;
    // colour being fogged (top in F_FT, lower layer in F_4) and the result
    wire [22:0] fog_c = (LEAN || fst == F_FT) ? fp_ecol : e_color(fp_bot);
    wire [22:0] fc6 = {fog_color[20:16], exp5(fog_color[14:10]), exp5(fog_color[9:5]), exp5(fog_color[4:0])};
    logic [22:0] fog_out;
    logic [22:0] fog_ln;               // the lanes' result (fog_out with the colour fogged too)
    assign fp_attr = (LEAN || LBA) ? em_attr : fp_attr_q;
    assign fp_ecol = (LEAN || LBA) ? em_col : fp_ecol_q;
`ifdef G3D_LEAN_COL_MUT
    assign fp_col  = LEAN ? ((FOG && dispcnt[7] && fp_attr[14]) ? fog_out : fp_ecol) : LBA ? fp_ecol : fp_col_q;   // (mutant: attr bit 14)
`else
    assign fp_col  = LEAN ? ((FOG && dispcnt[7] && fp_attr[15]) ? fog_out : fp_ecol) : LBA ? fp_ecol : fp_col_q;
`endif
    assign fp_bcol = (LEAN || LBA) ? e_color(fp_bot) : fp_bcol_q;
    genvar gv_g_flane;
    generate if (PA) begin : g_pa
        // the final pass's four lanes, out = base + (((x - base) * f) >>> 7), the subtract in the DSP block's
        // pre-adder and two lanes a block (gpu3d_lane2). Fog (F_FT the top, F_4 the lower layer): x the fog
        // colour, base the colour being fogged (fog_c), f the density. AA (F_5): x the top colour, base the lower
        // layer's, which fog_c is in F_5 (LBA: fp_bcol is fp_bot's colour), f = (coverage + 1) * 4, so the shift
        // is the fog's 7 too: (d * 4f) >>> 7 = (d * f) >>> 5, exact. One base + product sum a lane serves both
        wire         ln_aa = !FOG || fst == F_5;
        wire  [22:0] ln_x  = ln_aa ? fp_col : fc6;
`ifdef G3D_DPA_MUT2
        wire  [7:0]  ln_f  = ln_aa ? {2'b00, 6'(fp_attr[12:8]) + 6'd1} : fog_dt;      // (mutant: coverage + 1, not * 4)
`else
        wire  [7:0]  ln_f  = ln_aa ? {6'(fp_attr[12:8]) + 6'd1, 2'b00} : fog_dt;
`endif
        wire  [12:0] ln_p0, ln_p1, ln_p2, ln_p3;
        gpu3d_lane2 u_ln01 (.f(ln_f), .x0(ln_x[5:0]),   .b0(fog_c[5:0]),   .x1(ln_x[11:6]), .b1(fog_c[11:6]),
                            .p0(ln_p0), .p1(ln_p1));
        gpu3d_lane2 u_ln23 (.f(ln_f), .x0(ln_x[17:12]), .b0(fog_c[17:12]), .x1({1'b0, ln_x[22:18]}), .b1({1'b0, fog_c[22:18]}),
                            .p0(ln_p2), .p1(ln_p3));
        wire  [22:0] ln_o  = {5'(fog_c[22:18] + ln_p3[11:7]), 6'(fog_c[17:12] + ln_p2[12:7]),
                              6'(fog_c[11:6] + ln_p1[12:7]), 6'(fog_c[5:0] + ln_p0[12:7])};
        assign fog_out = dispcnt[6] ? {ln_o[22:18], fog_c[17:0]} : ln_o;
        assign fog_ln  = ln_o;
        always_comb begin
            logic [4:0] cov;
            fp_out = fp_col;
            cov = fp_attr[12:8];
            if (dispcnt[4] && fp_attr[3:0] != 0) begin
                // coverage 0: the lower pixel; on the DS (DS_AA0) only an opaque one,
                // over a transparent one the blend keeps the top colour, alpha 0
                if (cov == 0) fp_out = (!DS_AA0 || fp_bcol[22:18] != 0) ? fp_bcol : {5'd0, fp_col[17:0]};
                // (coverage 31: the factor 128, so each lane gives b + (x - b) mod 2^n = x, the top colour: no
                // test needed; aa-grind 2026-12-19)
`ifdef G3D_COV31_MUT
                else if (cov == 5'h1F) fp_out = fp_bcol;            // (mutant: a full-coverage pixel shows the lower one)
`endif
                else begin
                    if (fp_bcol[22:18] != 0) fp_out[17:0] = ln_o[17:0];
                    fp_out[22:18] = ln_o[22:18];
                end
            end
        end
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && LBA && FPSKIP && fst == F_4 && fp_attr[3:0] == 0)
            $error("gpu3d_fpass: F_4 with no edge flag (fp_attr %h)", fp_attr);
`endif
    end else begin : g_npa
        // the final pass's own four lanes: fog (F_FT top, F_4 bottom), AA (F_5)
        logic [3:0][7:0]  fl_x, fl_f;
        logic [3:0][16:0] fl_p;
        assign fog_out = fog_mix(fog_c, fl_p[0], fl_p[1], fl_p[2], fl_p[3], dispcnt[6]);
        assign fog_ln  = fog_out;
        for (gv_g_flane = 0; gv_g_flane < 4; gv_g_flane = gv_g_flane + 1) begin : g_flane
            assign fl_p[gv_g_flane] = 17'($signed(fl_x[gv_g_flane]) * $signed({1'b0, fl_f[gv_g_flane]}));
        end
        always_comb begin
            logic [4:0] cov;
            fp_out = fp_col;
            cov = fp_attr[12:8];
            if (dispcnt[4] && fp_attr[3:0] != 0) begin
                // coverage 0: the lower pixel; on the DS (DS_AA0) only an opaque one,
                // over a transparent one the blend keeps the top colour, alpha 0
                if (cov == 0) fp_out = (!DS_AA0 || fp_bcol[22:18] != 0) ? fp_bcol : {5'd0, fp_col[17:0]};
                else if (cov != 5'h1F) begin
                    if (fp_bcol[22:18] != 0)
                        fp_out[17:0] = {lerp6(fp_bcol[17:12], fl_p[2], 5), lerp6(fp_bcol[11:6], fl_p[1], 5),
                                        lerp6(fp_bcol[5:0], fl_p[0], 5)};
                    fp_out[22:18] = 5'($signed({1'b0, fp_bcol[22:18]}) + ($signed(fl_p[3]) >>> 5));
                end
            end
        end
        always_comb begin
            logic [22:0] c;
            c = fog_c;
            fl_x = '0; fl_f = '0;
            if (!LEAN && fst == F_5) begin  // AA: (top - bottom) * (coverage + 1)
                fl_x[0] = 8'(fp_col[5:0])   - 8'(fp_bcol[5:0]);
                fl_x[1] = 8'(fp_col[11:6])  - 8'(fp_bcol[11:6]);
                fl_x[2] = 8'(fp_col[17:12]) - 8'(fp_bcol[17:12]);
                fl_x[3] = 8'(fp_col[22:18]) - 8'(fp_bcol[22:18]);
                for (int i = 0; i < 4; i++) fl_f[i] = 8'(fp_attr[12:8]) + 8'd1;
            end else if (FOG) begin         // fog: (fog - c) * density
                fl_x[0] = 8'(fc6[5:0])   - 8'(c[5:0]);
                fl_x[1] = 8'(fc6[11:6])  - 8'(c[11:6]);
                fl_x[2] = 8'(fc6[17:12]) - 8'(c[17:12]);
                fl_x[3] = 8'(fc6[22:18]) - 8'(c[22:18]);
                for (int i = 0; i < 4; i++) fl_f[i] = fog_dt;
            end
        end
    end endgenerate

    // ------------------------------------------------------------------
    // final pass engine (ScanlineFinalPass), nine cycles per pixel
    // ------------------------------------------------------------------
    // line f starts once line f+1 is rendered: lines_done >= fp_done + 2 is lines_done - fp_done >= 2,
    // one 9-bit subtract (no borrow, and above 1), not an adder and a compare
    wire [8:0]   fp_ahead = {1'b0, lines_done} - {1'b0, fp_done};
    always_ff @(posedge clk) begin
        px_valid   <= 1'b0;
        frame_done <= 1'b0;
        if (fp_clr_ack) clr_p <= 1'b0;
        // LB1: the next pixel's read lands (its address went out with the port last clock)
        nx_iss <= nx_go;
        if (NXW && nx_iss) begin
            fp_nxt <= top_q;
            fd_r <= {fd_difq[24], fd_difq[23:2]};
            nx_have <= 1'b1;
        end
        // LBA: the lower layer's read lands at F_3 (F_2 left with the port): the top's coverage[4:2]
        b_iss <= LBA && fst == F_2 && b_need && rd_gnt;
        if (LBA && fst == F_3) fp_cur[56:54] <= bot_q[56:54];
        if (EDL) begin
            bl_iss <= bl_go;
            if (bl_iss) bl_have <= 1'b1;
`ifdef G3D_EDL_MUT2
            if ((nx_iss || bl_iss) && e_hc) e_acc <= 1'b1;                  // (mutant: the line above never marks)
`else
            if ((fst == F_3 || nx_iss || bl_iss) && e_hc) e_acc <= 1'b1;
`endif
            if (nx_iss) e_lhn <= e_hb;
            if (nx_win && fst != F_2 && ef && eh && !ec_done) begin
                fp_cur[17:0] <= e_col;
`ifndef G3D_LBA_MUT2
                if (LBA) fp_cur[56:52] <= 5'h10;        // (the coverage break)
`endif
                ec_done <= 1'b1;
            end
        end
        if (rst) begin
            fst <= F_IDLE;
            fp_run <= 1'b0;
            clr_p <= 1'b0;
            nx_iss <= 1'b0; nx_have <= 1'b0; b_iss <= 1'b0;
            if (EDL) begin bl_iss <= 1'b0; bl_have <= 1'b0; e_acc <= 1'b0; ec_done <= 1'b0; end
        end else if (frame_go) begin
            if (EDL) begin fst <= F_P0; fp_x <= 8'd0; fy3 <= 2'd0; end
            fp_done <= 8'd0; fd3 <= 2'd0;
            fp_run <= 1'b1;
        end else case (fst)
        F_IDLE: begin
            // line f needs line f+1 rendered (or f = 191 and the frame done)
`ifdef G3D_FPSTART_MUT
            if (fp_run && fp_done != 8'd192 &&
                ((!fp_ahead[8] && fp_ahead[7:0] != 8'd0) || lines_done == 8'd192)) begin   // (mutant: >= 1)
`else
            if (fp_run && fp_done != 8'd192 &&
                ((!fp_ahead[8] && fp_ahead[7:1] != 7'd0) || lines_done == 8'd192)) begin
`endif
                fp_y <= fp_done; fy3 <= fd3;
                fst <= F_0;
            end
        end
        // EDL, as a frame starts: the renderer clears line 0 (slot 0) from x = 0; eight clocks on, that entry is the
        // clear plane, and goes into the line-above RAM at every x (and stays in fp_cur, line 0's left neighbour)
        F_P0: begin
            fp_x <= fp_x + 8'd1;
            fp_cur <= top_q;
            if (fp_x == 8'd7) fst <= F_P1;
        end
        F_P1: begin
            fp_x <= fp_x + 8'd1;
            if (fp_x == 8'd7) fst <= F_IDLE;
        end
        F_0: if (!NXW || rd_gnt) fst <= F_1;   // read x = 0 of the line (LB1: when the port is the pass's)
        F_1: begin
            fp_cur <= top_q;
            if (EDL) e_lh <= e_hb;               // (fp_cur was the clear plane)
            fd_r <= {fd_difq[24], fd_difq[23:2]};
            fp_prev <= '0;
            fp_x <= 8'd0;
            fst <= F_2;
        end
        F_2: begin
            // read the line above and the lower layer; top fog table index (LBA: the lower layer's read waits for
            // the port, F_2 holding; its address and the index hold too)
            fz_id <= fd_zz[21:17]; fz_ge <= fd_zz[31:22] != 10'd0; fz_frac <= fd_zz[16:0]; fz_lt <= fd_lt;
            if (FPCLR) clr_p <= 1'b1;            // up at x is read: its clear may go from F_3 on
            if (!b_need || rd_gnt) fst <= F_3;
        end
        F_3: begin
            // read the line below; top fog table lookup (!LOW: T[id] is read now)
            em_acc <= em_hit;
            fp_upe <= top_q & M_NB;
            fp_bot <= bot_q & M_BOT;
            if (LOW) fr_t1 <= fog_q;                                   // top: T1
            if (LOW) begin fm_b <= fz_frac; fr_spec <= fz_spec; end    // (the top's fraction for F_EM's product)
            if (LOW) fa_t0 <= fz_a0;
            fst <= F_3B;
        end
        F_3B: begin
            // read x+1; top fog density product; lower-layer table index (!LOW: T0 is read now)
            em_acc <= em_acc || em_hit;
            fp_dne <= top_q & M_NB;
            if (LOW) begin
                fr_t0 <= fog_q; fm_a <= $signed(8'(fr_t1) - 8'(fog_q));     // top: T0, T1 - T0 (F_EM's product)
                fz_id <= fd_zz[21:17]; fz_ge <= fd_zz[31:22] != 10'd0; fz_frac <= fd_zz[16:0]; fz_lt <= fd_lt;
            end
            fst <= F_4A;
        end
        F_4A: begin
            // top density; lower-layer table lookup
            em_acc <= em_acc || em_hit;
            if (!NXW) begin
                fp_nxt <= top_q;
                fd_r <= {fd_difq[24], fd_difq[23:2]};                  // (!LOW) x + 1's
            end
            // (LOW: the top's product operands are in fm_a, fm_b since F_3B, F_3; the lower layer's fraction stays
            // in fz_frac until F_FT)
            if (LOW) fr_t1 <= fog_q;                                    // lower layer: T1
            else begin
                fm_b <= fz_frac;                                        // top density product
                fm_a <= $signed(8'(fog_pq[6:0]) - 8'(fog_pq[13:7]));    // top: T1 - T0
            end
            fst <= F_EM;
        end
        F_EM: begin
            // lower-layer density product
            fp_attr_q <= em_attr;
            fp_ecol_q <= em_col;
            fog_dt <= fog_d;                                            // top density
            if (LOW) begin fr_t0 <= fog_q; fr_spec <= fz_spec; end     // lower: T0
            if (FPSKIP && !(FOG && dispcnt[7])) begin
                if (!LBA || e_rdy) begin             // (LBA: the marking is final)
                    fp_col_q <= em_col;              // F_FT's colour without fog
                    fp_bcol_q <= e_color(fp_bot);    // F_4's
                    fst <= F_5;
                end
            end else begin
                if (LOW) fm_a <= $signed(8'(fr_t1) - 8'(fog_q));       // lower: T1 - T0 (top's product taken this clock)
`ifndef G3D_DTQ_MUT
                if (PQ) fm_b <= fz_frac;                               // (mutant: as without DTQ, a clock too late)
`endif
                fst <= F_FT;
            end
        end
        F_FT: if (!LBA || e_rdy) begin            // (LBA: the marking is final; the density and the lanes hold)
            // fog on the top pixel; lower-layer density
            fp_col_q <= (FOG && dispcnt[7] && fp_attr[15]) ? fog_out : fp_ecol;
`ifndef G3D_LBA_MUT4
            // (LBA: fp_col is fp_cur's.) Alpha-only fog (dispcnt[6]) keeps the colour: fog_c is fp_ecol, e_color(fp_cur)
            // = fp_cur's colour (EDGE 0), and the marking's colour load needs !e_rdy; so the colour half loads only
            // without it, from the lanes (aa-grind 2026-12-19: fog_out's select into the load enable)
            if (LBA && FOG && dispcnt[7] && fp_attr[15]) begin
                fp_cur[22:18] <= fog_ln[22:18];
`ifdef G3D_FAO_MUT
                fp_cur[17:0] <= fog_ln[17:0];       // (mutant: alpha-only fog fogs the colour)
`else
                if (!dispcnt[6]) fp_cur[17:0] <= fog_ln[17:0];
`endif
            end
`endif
            if (LOW) fm_b <= fz_frac;                                  // lower-layer density product (fm_a: F_EM)
            // (the lower layer: AA only; LBA: only under a top pixel with an edge flag, the AA blend's)
            fst <= (FPSKIP && (!dispcnt[4] || (LBA && !fp_cur[47]))) ? F_5 : F_4W;
        end
        F_4W: begin
            if (!LEAN) fog_dt <= fog_d;                                 // lower-layer density (the top's is used)
            fst <= F_4;
        end
        F_4: begin
            // fog on the lower pixel (only seen through AA)
            fp_bcol_q <= (FOG && dispcnt[7] && fp_attr[3:0] != 0 && fp_bot[47+10])   // fog flag: attr bit 15, packed bit 10
                     ? fog_out
                     : e_color(fp_bot);
`ifndef G3D_LBA_MUT5
            // (LBA: fp_bcol is fp_bot's. With FPSKIP, F_4 runs only with dispcnt[4] and fp_cur[47], the edge flag,
            // so fp_attr[3:0] != 0 there: not tested; sim check below)
            if (LBA && FOG && dispcnt[7] && (FPSKIP || fp_attr[3:0] != 0) && fp_bot[47+10]) begin
                fp_bot[22:18] <= fog_ln[22:18];
                if (!dispcnt[6]) fp_bot[17:0] <= fog_ln[17:0];
            end
`endif
            fst <= F_5;
        end
        F_5: if (e_adv) begin
            // output; the line above is no longer needed at x: cleared now
            // (the request waits while the renderer writes)
            px_valid <= 1'b1;
            px_x <= fp_x;
            px_y <= fp_y;
            px_color <= fp_out;
            nx_have <= 1'b0;
            if (EDL) begin e_lh <= e_lhn; e_acc <= 1'b0; bl_have <= 1'b0; ec_done <= 1'b0; end
            fp_prev <= fp_cur & M_NB;
            fp_cur <= fp_nxt;
            fp_x <= fp_x + 8'd1;
            if (fp_x == 8'd255) begin
                fp_done <= fp_y + 8'd1; fd3 <= fy3_n;
                if (fp_y == 8'd191) begin
                    frame_done <= 1'b1;
                    fp_run <= 1'b0;
                end
                fst <= F_IDLE;
            end else fst <= F_2;
        end
        default: fst <= F_IDLE;
        endcase
    end

endmodule

// Two of the final pass's lanes in one DSP block: p = (x - b) * f, the subtract in the block's pre-adder (Cyclone V
// "m18x18_full": two 18x19 multipliers, each with its own pre-adder). x, b unsigned 6 bits, f unsigned 8: the signed
// products' low 13 bits. The block is the one Quartus itself makes of two such lanes: its fitter merges two inferred
// (x - b) * f multipliers into exactly these parameters (probe: 70 lanes on the 66-block device, 4 blocks merged;
// docs/results/aa-room-20261218). Inferred, each lane maps to a block of its own and the fitter pairs them only when
// it runs out, and not reliably (#4177: 72 mapped, 3 left unplaced). Simulation takes the plain products
module gpu3d_lane2 (
    input  logic [7:0]  f,
    input  logic [5:0]  x0, b0, x1, b1,
    output logic [12:0] p0, p1
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r0;
    wire [36:0] r1;
    cyclonev_mac #(
        .operation_mode("m18x18_full"),
        .ax_width(8), .ay_scan_in_width(18), .az_width(18), .result_a_width(64),
        .bx_width(8), .by_width(18), .bz_width(18), .result_b_width(37),
        .operand_source_may("preadder"), .preadder_subtract_a("true"),
        .operand_source_mby("preadder"), .preadder_subtract_b("true"),
        .signed_max("false"), .signed_may("true"), .signed_mbx("false"), .signed_mby("true")
    ) u_mac (
        .ax(f), .ay({12'b0, x0}), .az({12'b0, b0}), .bx(f), .by({12'b0, x1}), .bz({12'b0, b1}),
        .resulta(r0), .resultb(r1)
    );
    assign p0 = r0[12:0];
    assign p1 = r1[12:0];
`else
    wire signed [7:0]  d0 = $signed({2'b0, x0}) - $signed({2'b0, b0});
    wire signed [7:0]  d1 = $signed({2'b0, x1}) - $signed({2'b0, b1});
    wire signed [16:0] q0 = d0 * $signed({1'b0, f});
    wire signed [16:0] q1 = d1 * $signed({1'b0, f});
    assign p0 = q0[12:0];
    assign p1 = q1[12:0];
`endif
endmodule
