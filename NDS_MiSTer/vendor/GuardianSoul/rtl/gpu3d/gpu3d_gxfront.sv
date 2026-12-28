// NDS geometry engine front (docs/geometry-engine.md): the GX FIFO, GXSTAT
// and melonDS's command-timing model (GPU3D::Run/ExecuteCommand/AddCycles,
// references/melonDS/src/GPU3D.cpp), evaluated once per DS system cycle.
//
// Writes: the packed FIFO port (0x400-0x43F, WriteToGXFIFO's unpacking)
// and the command ports (0x440-0x5CB) take 32-bit writes. A write becomes
// up to four entries in a staging buffer; they go into the entry RAM, then
// are counted into melonDS's 4-entry PIPE and 256-entry FIFO in the second
// cycle of a tick, after that cycle's step and before the next tick's Run.
// An entry that does not fit stays staged and holds the bus (melonDS's
// stall queue and CPU stall); it is counted when a refill frees space.
//
// The model: each tick is melonDS's Run() for one system cycle. Step A (the
// tick cycle) decrements CycleCount and executes the PIPE head or runs
// FinishWork; step B (the next cycle) executes a second entry if the first
// left CycleCount <= 0. Every entry costs at least one cycle, so a Run never
// needs a third step. The model only tracks what timing and GXSTAT need;
// the engine (gpu3d_gxeng) runs the same entries behind it, up to `mx`.
//
// One thing flows back from the engine: whether each submitted polygon was
// rejected and whether it became a quad, which sets the polygon pipeline.
// The model counts the cycles since the submission and resolves the
// pipeline when the engine answers. It waits only where melonDS reads the
// pipeline: the next vertex slot, a stalling command, the busy bit.
module gpu3d_gxfront #(
    parameter bit GAT_FE = 1'b0,   // the spill gather u_gat in M10K, read on the falling edge (core_top_ds RAM_MOVE 4)
    // 1: GX cheap timing (docs/budget-3d.md, option (a); a DS deviation the maintainer approved): every entry costs a
    // fixed number of cycles by command (cheap_idx/cheap_val), the vertex, normal and polygon pipelines never fill,
    // so no NextVertexSlot / StallPolygonPipeline and no polygon outcomes; the FIFO, PIPE, GXSTAT bits,
    // IRQ/DMA rules and stalls are unchanged. Matches the census melonDS with GX_CHEAP=gx-cheap-table-rtl.txt.
    // 0: melonDS's timing model, exact
    parameter bit CHEAP = 1'b0,
    // DSCOST (CHEAP): the matrix commands' costs by matrix mode, MTX_MULT_4x4's, POS_TEST's and VEC_TEST's, as the DS's (R205,
    // R206, gxlatency v4's loads) in place of the census averages, which are mode 2's, and a vertex's: 4, VTX_16 1 + 4 (R408; the
    // table's 6 and 8 carry part of the polygon pipeline's wait, which a matrix command before a triangle hides). 0: 0.6.0's table
    parameter bit DSCOST = 1'b0,
    // 1: wr_pre carries gpu3d_gxpre(wr_data), registered with the write's data a clock before (a timing
    // path: the packed-word decode does not fit in the accepting clock); 0: decoded here
    parameter bit PRE = 1'b0,
    // SRCH1 (with PRE): one search for a packed word's next command, in the clock the current command's entry is written; it is a choice
    // among two flags a byte (a command; takes parameters), not a search, a byte select and a decode in a row (pk_w -> up missed by
    // 0.142 ns in #4419 and by 1.500 ns in #4420). The number of parameters comes from the current command's byte when a parameter word is
    // taken. Of wr_pre only "the first command takes parameters" and its byte are read, so the rest of gpu3d_gxpre and its two
    // copies in nds_gpu3d go. The same outputs in every clock
    parameter bit SRCH1 = 1'b0,
    // 1: the entries beyond the on-chip 512 spill to SDRAM (a ring of 2^SP_AW entries at word SP_BASEW, 8 bytes
    // an entry, 4 to a 32-byte block) and come back in order as the engine frees room: the timing model runs
    // up to 511 + 2^SP_AW entries ahead of the engine instead of 511 (docs/geometry-redesign.md "GX spill").
    // DS-visible timing is the model's either way
    parameter bit SPILL = 1'b0,
    parameter int SP_AW = 12,             // 4,096 entries (32 KiB): the deepest measured, sm64-pipes, ~2,600 (docs/geometry-engine.md)
    parameter logic [23:0] SP_BASEW = 24'h0C0000,  // byte 0x300000 (free SDRAM, docs/phase2-integration.md)
    parameter int SP_ON = 512,         // SPILL: on-chip entries before spilling (tests: fewer)
    parameter bit GATH16 = 1'b0,       // SPILL: a 16-entry gather (same MLAB) instead of 8: the writes wait less for a block write behind the ring
    // SP_LEAN (SPILL): the same spill, its decisions from two counters instead of the pointers' differences: g = sw - swb
    // (entries gathered, not block-written, 0..2^GA) and sq = sw - sr (spilled, not back on chip). inA = sq <= g, a block
    // ready g >= 4, the gather full g = 2^GA, a block read's drain test sq > g + 4 nb: no 16-bit subtracts or adder; sw
    // keeps only the gather's GA bits. The simulation also computes the pointer forms and stops on any difference
    parameter bit SP_LEAN = 1'b0,
    // EAW: the entry RAM's address bits (9: 512 entries). A deeper RAM lets the timing model run further ahead of
    // the engine before the GX writes wait (Burnout dev card: 11, docs/results/burnout-gx-intake-20261203); SPILL 0 only.
    // The model's narrow copy stays 512 deep: the model never trails the writes by more than the FIFO and PIPE (260)
    parameter int EAW = 9
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,          // ends a 33.51 MHz system cycle
    input  logic        geom_en,       // POWCNT1 bit 3 (GeometryEnabled)
    input  logic        vblank,        // GPU3D::VBlank
    // writes, word address within 0x4000400..0x40007FF
    input  logic        wr_req,
    input  logic [3:0]  wr_be,
    input  logic [9:2]  wr_addr,
    input  logic [31:0] wr_data,
    input  logic [20:0] wr_pre,        // PRE: gpu3d_gxpre(wr_data)
    output logic        wr_wait,
    output logic        wr_ngo,        // act alone's part of "it completes this clock with entries": without wr_req and the address (nds_gpu3d TSP2)
    output logic [2:0]  wr_ents,       // the entries the write made, in its completing clock (wr_wait low): 0 for a word with none
    // GXSTAT (0x600) without the engine's bits 0/1; DISP_1DOT_DEPTH
    output logic [31:0] gxstat,
    output logic [23:0] zerodot,
    output logic        zdw,            // DISP_1DOT_DEPTH is written in this clock (gpu3d_gxfin)
    output logic        flush_req,     // FlushRequest
    output logic        irq,           // GX FIFO IRQ condition (GXSTAT 31:30)
    output logic        dma_low,       // FIFO under half full (DMA mode 7)
    output logic        gx_stall,      // staged entries wait for FIFO space (melonDS GXFIFOStall)
    // entry RAM read port for the engine
    input  logic [EAW-1:0] e_addr,
    output logic [39:0] e_data,        // {cmd, param}, the cycle after e_addr
    output logic [EAW-1:0] mx,         // next entry the model executes
    input  logic [EAW-1:0] dp,         // next entry the engine runs
    // polygon outcomes from the engine, in submission order
    input  logic        oc_valid,
    input  logic        oc_rej,
    input  logic        oc_quad,
    output logic        test_exec,     // a BOX/POS/VEC_TEST completed in the model
    // test bench
    output logic        dbg_stall,     // the model waits for an outcome
    output logic        dbg_apply,     // staged entries were counted this cycle
    // diagnostics (docs/diag.md; unconnected in a release build): the DS FIFO full, entries in the
    // entry RAM, the timing model executes an entry
    output logic        dg_full,
    output logic [12:0] dg_used,       // entries written and not popped (SPILL: on chip + spilled)
    output logic        dg_exec,
    // SPILL: the engine may pop (an entry the model executed is on chip), and the SDRAM ports (block writes of 8
    // words, a sp_wack each; 32-byte block reads: sp_rack, then 8 sp_rvalid)
    output logic        e_avail,
    input  logic        e_pop,
    output logic        e_more,
    output logic        sp_wreq,
    output logic [23:0] sp_waddr,
    output logic [31:0] sp_wdata,
    input  logic        sp_wack,
    input  logic        sp_wdrained,   // all chain writes so far are in the SDRAM controller (a block may be read back)
    output logic        sp_rreq,
    output logic [23:0] sp_raddr,
    input  logic        sp_rack,
    input  logic        sp_rvalid,
    input  logic [31:0] sp_rdata
);
    // CmdNumParams
    function automatic [5:0] nparams(input [7:0] c);
        case (c)
            8'h10, 8'h12, 8'h13, 8'h14, 8'h20, 8'h21, 8'h22, 8'h24, 8'h25,
            8'h26, 8'h27, 8'h28, 8'h29, 8'h2A, 8'h2B, 8'h30, 8'h31, 8'h32, 8'h33,
            8'h40, 8'h50, 8'h60, 8'h72: nparams = 6'd1;
            8'h16, 8'h18: nparams = 6'd16;
            8'h17, 8'h19: nparams = 6'd12;
            8'h1A: nparams = 6'd9;
            8'h1B, 8'h1C, 8'h70: nparams = 6'd3;
            8'h23, 8'h71: nparams = 6'd2;
            8'h34: nparams = 6'd32;
            default: nparams = 6'd0;
        endcase
    endfunction

    // GX cheap timing (CHEAP): cycles per entry by key = command * 2 + (ExecParamCount is 0 after the entry),
    // tools/melonds-census/gx-cheap-table-full.txt (gx-cheap-table.txt, the census average, every other key 1),
    // plus the NORMAL pipeline (below). MTX_MULT_4x4, POS_TEST and VEC_TEST, which the census never saw, cost 1 an
    // entry (16, 2 and 1): R206's DS costs (hwref run 3: 34.5 / 35.0 / 65.4 / 33.0 by matrix mode, 7.1, 5.3) were
    // dropped in the playability-first relax (docs/plan-next.md section 18; no game evidence, and the traced games
    // send no tests). DS-visible: GX busy after these commands ends 16-49, 5 and 4 system cycles early.
    // The entry RAM keeps an index into the 16 distinct costs (cheap_idx) and a +7 bit, and the head reads the
    // cost back (cheap_val)
    function automatic [3:0] cheap_idx(input [8:0] key);
        case (key)
            9'd35: cheap_idx = 4'd7;
            9'd37: cheap_idx = 4'd10;
            9'd39: cheap_idx = 4'd7;
            9'd41: cheap_idx = 4'd10;
            9'd43: cheap_idx = 4'd7;
            9'd45: cheap_idx = 4'd7;
            9'd47: cheap_idx = 4'd8;
            9'd51: cheap_idx = 4'd11;
            9'd53: cheap_idx = 4'd12;
            9'd55: cheap_idx = 4'd9;
            9'd57: cheap_idx = 4'd13;
            9'd65: cheap_idx = 4'd1;
            9'd67: cheap_idx = 4'd1;
            9'd70: cheap_idx = 4'd2;
            9'd71: cheap_idx = 4'd4;
            9'd73: cheap_idx = 4'd5;
            9'd75: cheap_idx = 4'd6;
            9'd77: cheap_idx = 4'd6;
            9'd79: cheap_idx = 4'd6;
            9'd81: cheap_idx = 4'd6;
            9'd97: cheap_idx = 4'd3;
            9'd99: cheap_idx = 4'd3;
            9'd101: cheap_idx = 4'd5;
            9'd103: cheap_idx = 4'd1;
            9'd129: cheap_idx = 4'd4;
            9'd131: cheap_idx = 4'd4;
            9'd161: cheap_idx = 4'd15;
            9'd225: cheap_idx = 4'd14;
`ifdef GXFRONT_R206_MUT
            9'd229: cheap_idx = 4'd4;      // (mutant: VEC_TEST's DS cost back)
`endif
            default: cheap_idx = 4'd0;
        endcase
    endfunction
    // DSCOST: the same index for a matrix command or a test; the entry's mode, kept beside it, picks the cost at the head
    function automatic [3:0] cost_idx(input [7:0] c, input last, input [1:0] m);
        cost_idx = cheap_idx({c, last});
        if (last) case (c)
            8'h15, 8'h16, 8'h17: cost_idx = m == 2'd3 ? 4'd0 : 4'd8;      // IDENTITY, the loads: 19 with the last word (texture: 1)
            8'h18:               cost_idx = m == 2'd2 ? 4'd6 : 4'd13;     // MULT_4x4
`ifndef GXFRONT_VCOST_MUT
            8'h23, 8'h24, 8'h25, 8'h26, 8'h27, 8'h28: cost_idx = 4'd3;    // a vertex: 4
`endif
            8'h1C:               cost_idx = m == 2'd2 ? 4'd13 : 4'd9;
            8'h71:               cost_idx = 4'd5;
            8'h72:               cost_idx = 4'd4;
            default: ;
        endcase
        else if (c == 8'h23) cost_idx = 4'd0;                             // VTX_16's first word: 1
    endfunction
    function automatic [8:0] cost_val(input [4:0] i, input [1:0] m);
        cost_val = cheap_val(i);
        case (i[3:0])
            4'd6:  cost_val = 9'd50 + (i[4] ? 9'd7 : 9'd0);                                                       // MULT_4x4 in mode 2: 65 in all
            4'd8:  cost_val = 9'd19 + (i[4] ? 9'd7 : 9'd0);
            4'd9:  if (m == 2'd3) cost_val = 9'd31 + (i[4] ? 9'd7 : 9'd0);                                        // SCALE, TRANS
            4'd10: if (m == 2'd3) cost_val = 9'd18 + (i[4] ? 9'd7 : 9'd0);                                        // POP, RESTORE
`ifdef GXFRONT_DSCOST_MUT
            4'd11: cost_val = (m == 2'd3 ? 9'd22 : m == 2'd1 ? 9'd54 : 9'd24) + (i[4] ? 9'd7 : 9'd0);             // (mutant: modes 1 and 2 exchanged)
`else
            4'd11: cost_val = (m == 2'd3 ? 9'd22 : m == 2'd2 ? 9'd54 : 9'd24) + (i[4] ? 9'd7 : 9'd0);             // MULT_4x3
`endif
            4'd12: cost_val = (m == 2'd3 ? 9'd25 : m == 2'd2 ? 9'd57 : 9'd27) + (i[4] ? 9'd7 : 9'd0);             // MULT_3x3
            4'd13: cost_val = (m == 2'd3 ? 9'd18 : m == 2'd2 ? 9'd63 : 9'd20) + (i[4] ? 9'd7 : 9'd0);             // TRANS in mode 2, else MULT_4x4
            default: ;
        endcase
    endfunction
    function automatic [8:0] cheap_base(input [3:0] i);
        case (i)
            4'd0: cheap_base = 9'd1;
            4'd1: cheap_base = 9'd2;
            4'd2: cheap_base = 9'd3;
            4'd3: cheap_base = 9'd4;
            4'd4: cheap_base = 9'd5;
            4'd5: cheap_base = 9'd6;
            4'd6: cheap_base = 9'd8;
            4'd7: cheap_base = 9'd17;
            4'd8: cheap_base = 9'd21;
            4'd9: cheap_base = 9'd33;
            4'd10: cheap_base = 9'd36;
            4'd11: cheap_base = 9'd50;
            4'd12: cheap_base = 9'd57;
            4'd13: cheap_base = 9'd62;
            4'd14: cheap_base = 9'd255;
            4'd15: cheap_base = 9'd388;
            default: cheap_base = 9'd1;
        endcase
    endfunction
    // bit 4: the entry also pays the NORMAL pipeline a NORMAL before it left (7 cycles)
    function automatic [8:0] cheap_val(input [4:0] i);   // cheap_base(i[3:0]) + 7 * i[4], as one table
        case (i)
            5'd0: cheap_val = 9'd1;
            5'd1: cheap_val = 9'd2;
            5'd2: cheap_val = 9'd3;
            5'd3: cheap_val = 9'd4;
            5'd4: cheap_val = 9'd5;
            5'd5: cheap_val = 9'd6;
            5'd6: cheap_val = 9'd8;
            5'd7: cheap_val = 9'd17;
            5'd8: cheap_val = 9'd21;
            5'd9: cheap_val = 9'd33;
            5'd10: cheap_val = 9'd36;
            5'd11: cheap_val = 9'd50;
            5'd12: cheap_val = 9'd57;
            5'd13: cheap_val = 9'd62;
            5'd14: cheap_val = 9'd255;
            5'd15: cheap_val = 9'd388;
            5'd16: cheap_val = 9'd8;
            5'd17: cheap_val = 9'd9;
            5'd18: cheap_val = 9'd10;
            5'd19: cheap_val = 9'd11;
            5'd20: cheap_val = 9'd12;
            5'd21: cheap_val = 9'd13;
            5'd22: cheap_val = 9'd15;
            5'd23: cheap_val = 9'd24;
            5'd24: cheap_val = 9'd28;
            5'd25: cheap_val = 9'd40;
            5'd26: cheap_val = 9'd43;
            5'd27: cheap_val = 9'd57;
            5'd28: cheap_val = 9'd64;
            5'd29: cheap_val = 9'd69;
            5'd30: cheap_val = 9'd262;
            5'd31: cheap_val = 9'd395;
            default: cheap_val = 9'd1;
        endcase
    endfunction

    // ------------------------------------------------------------------
    // staging: one bus write -> up to four entries (WriteToGXFIFO)
    // ------------------------------------------------------------------
    // CurCommand as a byte pointer into the word as accepted (docs/gx-area-map.md a2): pk_w the packed word, pk_p
    // its current command's byte (0..3; 4 past the word). melonDS's CurCommand is pk_w >> 8 pk_p; nothing shifts
    logic [31:0] pk_w;
    logic [2:0]  pk_p;
    wire         pk_empty = pk_p[2];
    // a word's byte k (0 past the word), and the first non-zero byte after byte p (4: none)
    function automatic [7:0] byt(input [31:0] w, input [2:0] k);
        byt = k[2] ? 8'h00 : w[8 * k[1:0] +: 8];
    endfunction
    function automatic [2:0] nxt(input [31:0] w, input [2:0] p);
        nxt = 3'd4;
        for (int k = 3; k >= 0; k--) if (3'(k) > p && w[8 * k +: 8] != 8'h00) nxt = 3'(k);
    endfunction
    logic [5:0]  pk_pc, pk_tp;         // ParamCount, TotalParams
    logic [2:0]  st_n, st_w, st_a;     // staged, written to RAM, counted
    logic [2:0]  st_byte;
    logic        st_direct;
    logic [6:0]  st_direct_cmd;
    logic        st_first_test;
    logic [5:0]  pk_c;                 // SRCH1: the number, from 1, of the current command's next parameter word
    logic        st_v;                 // SRCH1: the current command's entry is still to be written
    wire  [7:0]  pk_cur = pk_w[8 * pk_p[1:0] +: 8];           // SRCH1: the current command (past the word only for an all-zero one: 0)
    wire  [7:0]  st_opcode = st_direct ? {1'b0, st_direct_cmd} : SRCH1 ? pk_cur : byt(pk_w, st_byte);
    function automatic logic test_opcode(input [7:0] c);
        test_opcode = c == 8'h70 || c == 8'h71 || c == 8'h72;
    endfunction
    // all entries of one write carry its word: wr_data, held by the writer until the write completes (st_done;
    // nds_gpu3d's g_wdata, tb_geom) — sim check below
    wire  [31:0] st_param = wr_data;
    logic        act;                  // a write is being staged
    logic        up;                   // its packed command word is being unpacked
    wire         st_busy = act;

    wire         w_fifo = wr_req && wr_be == 4'hF && !wr_addr[9] && wr_addr[8:2] < 7'h73 && geom_en;
    wire         w_pack = wr_addr[8:6] == 3'b000;          // 0x400-0x43F
    // WriteToGXFIFO's loop, one emitted entry per step: zero bytes (NOPs) are
    // never emitted except for an all-zero word, so a step skips them at once
    // (the old loop took one turn per byte with the same result)
    function automatic [2:0] lzb(input [31:0] v, input [2:0] n);   // leading zero bytes, at most n
        lzb = 3'd0;
        for (int k = 3; k >= 0; k--) if (3'(k) < n && v[8 * k +: 8] != 8'h00) lzb = 3'(k);
        if (n != 3'd0 && v[7:0] == 8'h00 && (n == 3'd1 || v[15:8] == 8'h00) && (n <= 3'd2 || v[23:16] == 8'h00) &&
            (n <= 3'd3 || v[31:24] == 8'h00)) lzb = n;
    endfunction
    // a new packed command word: skip its leading zero bytes
    wire  [2:0]  w_z    = PRE ? wr_pre[2:0] : lzb(wr_data, 3'd4);
    wire  [7:0]  w_c    = byt(wr_data, w_z);                   // its first command
    wire  [5:0]  w_tp   = PRE ? wr_pre[9:4] : nparams(w_c);
    wire         w_zero = PRE ? wr_pre[3] : wr_data == 32'd0;   // emits one NOP
    // a packed word whose first command takes parameters stages nothing
    wire         w_none = w_pack && pk_empty && (PRE ? wr_pre[19] : !w_zero && w_tp != 6'd0);
    // SRCH1: the next command after byte pk_p (4: none), and whether it takes no parameters: one more entry of this word
    wire  [3:1]  s1_nz  = {pk_w[31:24] != 8'h00, pk_w[23:16] != 8'h00, pk_w[15:8] != 8'h00};
    wire  [3:1]  s1_tk  = {nparams(pk_w[31:24]) != 6'd0, nparams(pk_w[23:16]) != 6'd0, nparams(pk_w[15:8]) != 6'd0};
    wire  [3:1]  s1_c   = {pk_p < 3'd3, pk_p < 3'd2, pk_p == 3'd0} & s1_nz;
    wire  [2:0]  s1_nx  = s1_c[1] ? 3'd1 : s1_c[2] ? 3'd2 : s1_c[3] ? 3'd3 : 3'd4;
`ifdef GXFRONT_S1_ZERO_MUT
    wire         s1_on  = s1_c[1] ? !s1_tk[1] : s1_c[2] ? !s1_tk[2] : !s1_tk[3];              // (mutant: an entry past the word's last command)
`else
    wire         s1_on  = s1_c[1] ? !s1_tk[1] : s1_c[2] ? !s1_tk[2] : s1_c[3] && !s1_tk[3];
`endif
    // the step: emit the current command, then (its parameters in) move past
    // it and the zero bytes after it; the step ends where parameters are due
    logic [31:0] s_w;                  // the step's word and command byte (s_cur = s_w >> 8 s_p)
    logic [2:0]  s_p;
    logic [5:0]  s_pc, s_tp;
    always_comb begin
        if (!act) begin                // the accepted word itself
            s_w   = pk_empty ? wr_data : pk_w;
            s_p   = pk_empty ? w_z : pk_p;
            s_pc  = pk_empty ? 6'd0 : pk_pc + 6'd1;
            s_tp  = pk_empty ? w_tp : pk_tp;
        end else begin
            s_w = pk_w; s_p = pk_p; s_pc = pk_pc; s_tp = pk_tp;
        end
    end
    // i_next (s_pc >= s_tp) from the two compares the step has anyway: a write's unpacking step (act) has s_* = pk_*,
    // !(pk_pc < pk_tp) (up_end's); a parameter word's (!act, a command left) s_pc = pk_pc + 1, pk_upb's
    // pk_pc_next >= pk_tp; a new word's s_pc = 0, so w_tp == 0. No compare on the selected operands
    wire  [5:0]  pk_pc_next = pk_pc + 6'd1;
    wire         pk_lt   = pk_pc < pk_tp;
    wire         pk_nxge = pk_pc_next >= pk_tp;
`ifdef GXFRONT_INEXT_MUT
    wire         i_next = act ? !pk_lt : pk_empty ? w_tp <= 6'd1 : pk_nxge;   // (mutant: a new word's one-parameter command a step)
`else
    wire         i_next = act ? !pk_lt : pk_empty ? w_tp == 6'd0 : pk_nxge;
`endif
    // a new word's first step comes from wr_pre with PRE
    wire         i_new  = PRE && !act && pk_empty;
    // The same word stays live until the cursor reaches byte 4.
    wire  [2:0]  sh_nx  = nxt(pk_w, pk_p);
    wire  [7:0]  sh_c   = byt(pk_w, sh_nx);
    wire  [5:0]  sh_tp  = nparams(sh_c);
`ifdef GXFRONT_A2_MUT
    wire  [2:0]  i_nx   = i_new ? w_z + wr_pre[12:10] + 3'd1 : PRE ? sh_nx - 3'(sh_nx != 3'd4 && sh_nx > pk_p + 3'd1) : nxt(s_w, s_p);   // (mutant: the zero-byte skip one byte short)
`else
    wire  [2:0]  i_nx   = i_new ? w_z + wr_pre[12:10] + 3'd1 : PRE ? sh_nx : nxt(s_w, s_p);
`endif
    wire  [2:0]  i_p    = i_next ? i_nx : s_p;
    wire  [5:0]  i_tp   = i_next ? (i_new ? wr_pre[18:13] : PRE ? sh_tp : nparams(byt(s_w, i_nx))) : s_tp;
    wire  [5:0]  i_pc   = i_next ? 6'd0 : s_pc;
    // PRE: up after a parameter word continues the packed word in pk_* (the step of !act with pk_nc != 0),
    // from pk_* a clock earlier: they are written at least two clocks before a following word is taken
    // (the write that wrote them completes first; the next is registered in nds_gpu3d)
    logic        pk_upb, pk_wr;
    always_ff @(posedge clk)
        pk_upb <= pk_nxge && !pk_empty && sh_nx != 3'd4 && sh_tp == 6'd0;
    wire         i_end  = i_p == 3'd4 || i_pc < i_tp;
    wire         up_end = pk_lt || sh_nx == 3'd4 || sh_tp != 6'd0;
    // a FIFO write completes once its entries are counted (as melonDS's
    // synchronous Write32), so a following GXSTAT read sees it
    wire   st_done = SRCH1 ? act && !st_v && st_a == st_w : act && !up && st_a == st_n && st_w == st_n;
    assign wr_wait = w_fifo && !st_done && !(!act && w_none);
    // (read in the completing clock only: st_w is st_n there. A word let go because POWCNT1 turned the engine off while it was staged
    // counts, with SRCH1, only the entries written so far: GX_EFLOOR may then take the next word, which is dropped, some clocks sooner)
    assign wr_ents = act ? (SRCH1 ? st_w : st_n) : 3'd0;
    assign wr_ngo  = act && (SRCH1 || st_n != 3'd0) && (st_done || !geom_en);   // (a write being staged is a FIFO write, and its writer holds it)
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!SRCH1 && !rst && act && up && up_end != i_end) $error("gpu3d_gxfront: up_end %0d != i_end %0d", up_end, i_end);
    always_ff @(posedge clk)
        if (!SRCH1 && !rst && PRE && !i_new && (s_w != pk_w || s_p != pk_p || s_tp != pk_tp))
            $error("gpu3d_gxfront: the shared next-command step sees s_* != pk_*");
    // a2: CurCommand as the shifted register it was (o_pk), stepped beside the pointer form by the old step's
    // expressions; the pointer form must name the same word and the same step at every clock
    logic [31:0] o_pk;
    wire  [2:0]  pk_nc = 3'd4 - pk_p;
    wire  [2:0]  s_nc  = 3'd4 - s_p;
    wire  [2:0]  i_nc  = 3'd4 - i_p;
    wire  [31:0] o_wc   = wr_data >> {w_z, 3'b000};
    wire  [31:0] o_sc   = !act ? (pk_empty ? o_wc : o_pk) : o_pk;
    wire  [2:0]  o_shz  = lzb(o_pk >> 8, pk_nc - 3'd1);
    wire  [31:0] o_shc  = o_pk >> {o_shz + 3'd1, 3'b000};
    wire  [2:0]  o_iz   = i_new ? wr_pre[12:10] : PRE ? o_shz : lzb(o_sc >> 8, s_nc - 3'd1);
    wire  [31:0] o_ic   = !i_next ? o_sc : PRE && !i_new ? o_shc : o_sc >> {o_iz + 3'd1, 3'b000};
    wire  [2:0]  o_inc  = i_next ? s_nc - 3'd1 - o_iz : s_nc;
    wire  [5:0]  o_itp  = i_next ? (i_new ? wr_pre[18:13] : PRE ? nparams(o_shc[7:0]) : nparams(o_ic[7:0])) : s_tp;
    wire  [2:0]  o_bzf  = o_pk[15:8] != 8'h00 ? 3'd0 : o_pk[23:16] != 8'h00 ? 3'd1 : o_pk[31:24] != 8'h00 ? 3'd2 : 3'd3;
    wire  [7:0]  o_bnx  = o_bzf == 3'd0 ? o_pk[15:8] : o_bzf == 3'd1 ? o_pk[23:16] : o_pk[31:24];
    wire         o_upe  = pk_pc < pk_tp || o_bzf >= pk_nc - 3'd1 || nparams(o_bnx) != 6'd0;
    // pk_upb's step on the old CurCommand (registered as pk_upb is)
    logic        o_upb;
    always_ff @(posedge clk) begin
        logic [2:0] bnc;
        bnc = (pk_pc + 6'd1 >= pk_tp) ? pk_nc - 3'd1 - o_shz : pk_nc;
        o_upb <= !(bnc == 3'd0 || ((pk_pc + 6'd1 >= pk_tp) ? 6'd0 : pk_pc + 6'd1) < ((pk_pc + 6'd1 >= pk_tp) ? nparams(o_shc[7:0]) : pk_tp));
    end
    wire         o_step = (!act && w_fifo && w_pack && !(pk_empty && w_zero) && !w_none) || (!(!act && w_fifo) && up);
    always_ff @(posedge clk) begin
        if (rst) o_pk <= 32'd0;
        else if (!act && w_fifo && w_pack && pk_empty && w_zero) o_pk <= 32'd0;
        else if (!act && w_fifo && w_pack && w_none) o_pk <= o_wc;
        else if (o_step) o_pk <= o_ic;
        if (!SRCH1 && !rst && !pk_empty && o_pk != pk_w >> {pk_p, 3'b000})
            $error("gpu3d_gxfront a2: CurCommand %08x, pointer form %08x byte %0d", o_pk, pk_w, pk_p);
        if (!SRCH1 && !rst && o_step && (i_nc != o_inc || i_tp != o_itp || (i_nc != 3'd0 && o_ic != s_w >> {i_p, 3'b000}) ||
                               byt(s_w, s_p) != o_sc[7:0]))
            $error("gpu3d_gxfront a2: step i_nc %0d/%0d i_tp %0d/%0d cmd %02x/%02x", i_nc, o_inc, i_tp, o_itp, byt(s_w, s_p), o_sc[7:0]);
        if (!SRCH1 && !rst && act && !pk_empty && up_end != o_upe) $error("gpu3d_gxfront a2: up_end %0d, old %0d", up_end, o_upe);
        if (!SRCH1 && !rst && pk_upb != o_upb) $error("gpu3d_gxfront a2: pk_upb %0d, old %0d", pk_upb, o_upb);
    end
    logic [31:0] st_word;              // the word as the write was accepted
    initial if (SRCH1 && !PRE) $error("gpu3d_gxfront: SRCH1 needs PRE");
    always_ff @(posedge clk) begin
        if (w_fifo && !act) st_word <= wr_data;
        if (!rst && act && wr_data != st_word) $error("gpu3d_gxfront: the write's word changed while staged (%08x, accepted %08x)", wr_data, st_word);
        if (SRCH1 && !rst && up && !st_v) $error("gpu3d_gxfront SRCH1: a search without an entry to write");
    end
    // synthesis translate_on
`endif

    // ------------------------------------------------------------------
    // entry RAM {cmd, param} for the engine, narrow copy for the model
    // ------------------------------------------------------------------
    logic [EAW-1:0] wr;
    logic [EAW-1:0] mx_n;              // mx next cycle (decoded RAM address)
    wire  [EAW-1:0] used = wr - dp;
    wire         e_full = &used;          // 2^EAW - 1 entries the engine has not popped
    logic        sp_full;              // SPILL: no room for another entry (on chip, the gather, SDRAM)
    logic [12:0] sp_used;              // SPILL: occ + sq, for the diagnostics (used = wr - dp wraps at 512 once entries spill)
    wire         ram_we = (SRCH1 ? st_v : st_busy && st_w != st_n) && (SPILL ? !sp_full : !e_full);
    // the command byte as the engine dispatches on it (gpu3d_gxu_pkg gx_ecode: {multi-parameter, vertex, handler entry})
    wire  [39:0] ram_wd = {gpu3d_gxu_pkg::gx_ecode(st_opcode), st_param};
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $value$plusargs)
    // synthesis translate_off
    // +gxlog=FILE: every entry as it enters the entry RAM, in the census GX trace's record ('C' u8 cmd u32 param,
    // little endian; sim/pocket_ds/w2load_cmp.py compares it with melonDS's --gx-first trace)
    integer gxl_fd = 0;
    initial begin
        string gxl_f;
        if ($value$plusargs("gxlog=%s", gxl_f)) gxl_fd = $fopen(gxl_f, "wb");
    end
    always_ff @(posedge clk) if (gxl_fd != 0 && !rst && ram_we)
        $fwrite(gxl_fd, "C%c%c%c%c%c", st_opcode, st_param[7:0], st_param[15:8], st_param[23:16], st_param[31:24]);
    final if (gxl_fd != 0) $fclose(gxl_fd);
    // synthesis translate_on
`endif
    // CHEAP: no read-during-write logic (#669: -0.385 ns from its write enable through the entry to the
    // control store's address). The engine reads entry e_addr while one is written only when it is the
    // next entry (dp_r + 1 at a pop with one entry left), and with the cheap model takes it a clock later
    // at the earliest, after mx counts it; the simulation returns inverted data at a same-address read
    // and write. Without CHEAP (melonDS's timing, tests only) mx can count an entry in the clock it is
    // written, so the RAM keeps its read-during-write logic there.
    generate if (!SPILL) begin : g_ent
`ifdef GXFRONT_EAW_MUT
        // (mutant: the RAM half as deep as the full test, so the writes overwrite entries the engine has not read)
        gpu3d_ram #(.W(40), .AW(EAW - 1), .STYLE(CHEAP ? "M10K, no_rw_check" : "AUTO")) u_ent (
            .clk, .we(ram_we), .waddr(wr[EAW-2:0]), .wdata(ram_wd), .raddr(e_addr[EAW-2:0]), .rdata(e_data));
`else
        gpu3d_ram #(.W(40), .AW(EAW), .STYLE(CHEAP ? "M10K, no_rw_check" : "AUTO")) u_ent (
            .clk, .we(ram_we), .waddr(wr), .wdata(ram_wd), .raddr(e_addr), .rdata(e_data));
`endif
        assign e_avail = dp != mx; assign e_more = dp != mx; assign sp_full = 1'b0; assign sp_used = '0;
        assign sp_wreq = 1'b0; assign sp_waddr = '0; assign sp_wdata = '0; assign sp_rreq = 1'b0; assign sp_raddr = '0;
    end else begin : g_spill
        initial if (EAW != 9) $fatal(1, "gpu3d_gxfront: EAW %0d needs SPILL 0", EAW);
        // u_ent holds the engine's next entries in order (slot oc next): an entry written while nothing is
        // spilled and there is room goes straight in; otherwise into the gather (an 8-entry MLAB ring at sw, 16 with GATH16),
        // whose full 4-entry blocks go to SDRAM; refills come back from SDRAM (sr's block written) or straight
        // from the gather. Counters: ul entries the model has executed and the engine not popped (the engine
        // pops only those, as dp != mx did); occ entries in u_ent. The entries written and not popped are occ + sq
        localparam int SPN = 1 << SP_AW;
        localparam int GA = GATH16 ? 4 : 3;    // the gather's address bits (2^GA entries)
        logic [8:0]  oc;
        logic [9:0]  occ;
        logic [SP_AW-1:0] sw, swb, sr;     // gather write, next block to write, refill read (entry indices)
        logic [2:0]  nb;                    // blocks before swb not yet seen drained into SDRAM (swd = swb - 4 nb: swb a clock old,
        logic        adv_q;                 //   taken while drained, as the ring's wsafe); adv_q: swb advanced last clock
        logic [SP_AW:0] sqc;                // SP_LEAN: sw - sr, counted
        logic [GA:0]    gc;                 // SP_LEAN: sw - swb, counted
        wire  [SP_AW:0] sq = SP_LEAN ? sqc : {1'b0, sw - sr};   // spilled entries not yet back on chip (at most SPN - 64: sp_full)
        wire  [GA:0]    gq = SP_LEAN ? gc : (GA+1)'(sw - swb);  // gathered entries not yet block-written (at most 2^GA)
        assign sp_used = 13'(occ) + 13'(sq);
        logic [SP_AW:0] ul;                 // (at most occ + sq < SPN + 512)
        logic [39:0] g_q;
        logic [1:0]  wsec;                  // the block writer: entry 0..3 (two words each)
        logic        wwd, wact;             // word 1 of the entry, a block being written
        logic        ract;                  // a block read outstanding
        logic [2:0]  rw;                    // its next word
        logic [7:0]  rhi;                   // the entry's high byte (its first SDRAM word)
        logic [1:0]  rj0;                   // the first entry of the block that is still wanted
        logic        w1, w2;                // u_ent writes 1 and 2 clocks ago (not yet readable by the engine)
        wire pop = e_pop;
        wire direct = ram_we && sq == '0 && occ < 10'(SP_ON);
        wire push   = ram_we && !direct;
        // refill: from the gather (sr's block not written yet) one entry a clock, or a block read
        // sr in the gather (at or past swb, the oldest unwritten block) or already in SDRAM (behind swb)
        wire [SP_AW-1:0] srb = sr - swb;
        wire inA_p  = srb < SP_AW'(GATH16 ? 32 : 16);   // (behind swb: srb >= 64, sq <= SPN - 64)
        // SP_LEAN: sr - swb = g - sq, which is in [0, g] while sr is in the gather and wraps far above 2^GA behind it
        wire sq_lo  = sq[SP_AW:GA+1] == '0;            // SP_LEAN: sq <= 2^(GA+1) - 1
        // SP_LEAN: g - sq's low bits once (GA+2 bits): its borrow is inA's sq[GA:0] > g, its low bits wskip's g - sq
        wire [GA+1:0] gsq = {1'b0, gq} - {1'b0, sq[GA:0]};
`ifdef GXFRONT_GSQ_MUT
        wire inA    = SP_LEAN ? sq_lo && !gsq[GA] : inA_p;             // (mutant: the borrow one bit low)
`else
        wire inA    = SP_LEAN ? sq_lo && !gsq[GA+1] : inA_p;
`endif
        wire gfill  = sq != '0 && inA && !ract && !wact && occ < 10'd512;   // (the gather's read port: the block writer's first)
        wire rvw    = ract && sp_rvalid && rw[0] && 2'(rw[2:1]) >= rj0;     // a block word completing a wanted entry
        wire ent_we = direct || gfill || rvw;
        wire [39:0] ent_wd = direct ? ram_wd : gfill ? g_q : {rhi, sp_rdata};
        gpu3d_ram #(.W(40), .AW(9), .STYLE(CHEAP ? "M10K, no_rw_check" : "AUTO")) u_ent (
            .clk, .we(ent_we), .waddr(oc), .wdata(ent_wd), .raddr(e_addr), .rdata(e_data));
        gpu3d_lram #(.W(40), .AW(GA), .FE(GAT_FE)) u_gat (.clk, .we(push), .waddr(sw[GA-1:0]), .wdata(ram_wd),
                                            .raddr(wact ? {swb[GA-1:2], wsec} : sr[GA-1:0]), .rdata(g_q));
        // (no capacity term: occ + sq reaches 511 + SPN - 8 only past the last term's SPN - 64)
        assign sp_full  = (sq != '0 || occ >= 10'(SP_ON)) && (SP_LEAN ? gq[GA] : (sw - swb) >= SP_AW'(1 << GA)) ||
                          !(sq == '0 && occ < 10'(SP_ON)) && (SP_LEAN ? sq[SP_AW] || &sq[SP_AW-1:6]   // (SPN - 64: bits 6 up all ones)
                                                                      : sq >= (SP_AW+1)'(SPN - 64));   // (inA's modular window)
        assign e_avail  = ul != '0 && occ > 10'(w1) + 10'(w2);
        assign e_more   = ul != '0;
        // the block writer: swb's block once its 4 entries are in the gather (skipped if the refill took it already)
        wire wskip = !wact && nb != 3'd7 && inA && (SP_LEAN ? gsq[GA:0] >= (GA+1)'(4) : srb >= SP_AW'(4));
        wire wneed = !wact && nb != 3'd7 && !wskip && (SP_LEAN ? gq >= (GA+1)'(4) : (sw - swb) >= SP_AW'(4));
        wire adv   = wskip || wact && sp_wack && wwd && wsec == 2'd3;
        assign sp_wreq  = wact;
        assign sp_waddr = SP_BASEW + 24'({swb[SP_AW-1:2], wsec, wwd});
        assign sp_wdata = wwd ? g_q[31:0] : {24'd0, g_q[39:32]};   // the high byte first
        // the block read: sr's block once written (sr behind swb), with room for its 4 entries
        // (sr behind swd: its block written and drained)
        // (swb - sr > 4 nb: with sr behind swb (!inA), the block count -srb/4 above nb, i.e. no carry out of
        // srb's blocks + nb)
        wire [SP_AW-2:0] rnb = {1'b0, srb[SP_AW-1:2]} + (SP_AW-1)'(nb);
        wire rneed_p = !ract && sq != '0 && !inA_p && !rnb[SP_AW-2] && occ <= 10'd508;
        // SP_LEAN: the block at sr is drained when swb - sr = sq - g > 4 nb (the pointer form's no-carry test); that
        // also says sq != 0 and sr behind swb. g + 4 nb is at most 2^GA + 28
        wire [5:0] g4nb = 6'(gq) + 6'({nb, 2'b00});
        wire rneed = SP_LEAN ? !ract && (sq[SP_AW:6] != '0 || sq[5:0] > g4nb) && occ <= 10'd508 : rneed_p;
        logic rreq_q;
        assign sp_rreq  = rreq_q;
        assign sp_raddr = SP_BASEW + 24'({sr[SP_AW-1:2], 3'd0});
        always_ff @(posedge clk) begin
            w2 <= w1; w1 <= ent_we;
            if (rst) begin
                oc <= '0; occ <= '0; sw <= '0; swb <= '0; nb <= '0; adv_q <= 1'b0; sr <= '0; ul <= '0; sqc <= '0; gc <= '0;
                wact <= 1'b0; wsec <= '0; wwd <= 1'b0; ract <= 1'b0; rreq_q <= 1'b0; rw <= '0; w1 <= 1'b0; w2 <= 1'b0;
            end else begin
                ul <= ul + (SP_AW+1)'(do_exec) - (SP_AW+1)'(pop);
                occ <= occ + 10'(ent_we) - 10'(pop);
                if (ent_we) oc <= oc + 9'd1;
                if (push) sw <= sw + SP_AW'(1);
                if (gfill || rvw) sr <= sr + SP_AW'(1);
`ifdef GX_SPLEAN_MUT
                gc  <= gc + (GA+1)'(push) - ((wact && sp_wack && wwd && wsec == 2'd3) ? (GA+1)'(4) : '0);   // (mutant: a skipped block not counted)
`else
                gc  <= gc + (GA+1)'(push) - (adv ? (GA+1)'(4) : '0);
`endif
                sqc <= sqc + (SP_AW+1)'(push) - (SP_AW+1)'(gfill || rvw);
                adv_q <= adv;
                nb <= sp_wdrained ? 3'(adv_q) + 3'(adv) : nb + 3'(adv);
                // the block writer
                if (wneed) begin wact <= 1'b1; wsec <= 2'd0; wwd <= 1'b0; end
                else if (wskip) swb <= swb + SP_AW'(4);
                if (wact && sp_wack) begin
                    wwd <= !wwd;
                    if (wwd) begin
                        wsec <= wsec + 2'd1;
                        if (wsec == 2'd3) begin wact <= 1'b0; swb <= swb + SP_AW'(4); end
                    end
                end
                // the block read
                if (rneed) begin ract <= 1'b1; rreq_q <= 1'b1; rw <= '0; rj0 <= sr[1:0]; end
                if (rreq_q && sp_rack) rreq_q <= 1'b0;
                if (ract && sp_rvalid) begin
                    rw <= rw + 3'd1;
                    if (!rw[0]) rhi <= sp_rdata[7:0];
                    if (rw == 3'd7) ract <= 1'b0;
                end
            end
        end
`ifndef SYNTHESIS
        // synthesis translate_off
        // a shadow of every entry written, in order, against what the engine pops
        logic [39:0] shd [0:1048575];
        int shw = 0, shr = 0;
        always_ff @(posedge clk) if (!rst) begin
            if (ram_we) begin shd[shw % 1048576] <= ram_wd; shw <= shw + 1; end
            if (pop) begin
                if (e_data != shd[shr % 1048576])
                    $error("gpu3d_gxfront SPILL: pop %0d got %010x, written %010x (occ %0d sq %0d sw %0d swb %0d sr %0d)",
                           shr, e_data, shd[shr % 1048576], occ, sq, sw, swb, sr);
                shr <= shr + 1;
            end
        end
        logic [8:0] dp_q;
        int ut = 0;
        always_ff @(posedge clk)
            if (!rst && !inA && (SP_AW'(swb - sr) > SP_AW'({nb, 2'b00})) == rnb[SP_AW-2])
                $error("gpu3d_gxfront SPILL: the read test's carry form disagrees (swb %0d sr %0d nb %0d)", swb, sr, nb);
        // SP_LEAN: the counters and every decision against the pointer forms, each clock
        always_ff @(posedge clk) if (SP_LEAN && !rst) begin
            if (sqc != {1'b0, sw - sr} || gc != (GA+1)'(sw - swb))
                $fatal(1, "gpu3d_gxfront SP_LEAN: sq %0d != sw - sr %0d or g %0d != sw - swb %0d", sqc, SP_AW'(sw - sr), gc, SP_AW'(sw - swb));
            if (inA != inA_p || rneed != rneed_p || wskip != (!wact && nb != 3'd7 && inA_p && srb >= SP_AW'(4))
                || wneed != (!wact && nb != 3'd7 && !wskip && (sw - swb) >= SP_AW'(4))
                || sp_full != ((sq != '0 || occ >= 10'(SP_ON)) && (sw - swb) >= SP_AW'(1 << GA)
                               || !(sq == '0 && occ < 10'(SP_ON)) && sq >= (SP_AW+1)'(SPN - 64)))
                $fatal(1, "gpu3d_gxfront SP_LEAN: a decision differs from the pointer form (inA %0d/%0d rneed %0d/%0d sq %0d g %0d nb %0d)",
                       inA, inA_p, rneed, rneed_p, sq, gq, nb);
        end
        logic [SP_AW-1:0] swb_q, swd;       // the drain point as first built (swb a clock old, taken while drained)
        always_ff @(posedge clk) begin
            dp_q <= dp; swb_q <= rst ? '0 : swb;
            if (rst) begin ut <= 0; swd <= '0; end
            else begin
                ut <= ut + int'(ram_we) - int'(pop);
                if (sp_wdrained) swd <= swb_q;
                if (SP_AW'(swb - swd) != SP_AW'({nb, 2'b00})) $error("gpu3d_gxfront SPILL: nb %0d, swb %0d swd %0d", nb, swb, swd);
            end
        end
        always_ff @(posedge clk) if (!rst) begin
            if (ut != int'(occ) + int'(sq)) $error("gpu3d_gxfront SPILL: written and not popped %0d != occ %0d + sq %0d", ut, occ, sq);
            if (int'(ul) > ut) $error("gpu3d_gxfront SPILL: ul %0d > written and not popped %0d", ul, ut);
            if (wr - mx > 9'd400) $error("gpu3d_gxfront SPILL: the model trails the writes by %0d entries (u_nar is 512)", wr - mx);
            if (ent_we && occ >= 10'd512) $error("gpu3d_gxfront SPILL: u_ent overflow");
            if ((gfill || rvw) && sq == '0) $error("gpu3d_gxfront SPILL: refill with nothing spilled: gfill %0d rvw %0d rw %0d rj0 %0d sr %0d sw %0d swb %0d", gfill, rvw, rw, rj0, sr, sw, swb);
            if (sq[SP_AW-1:0] != SP_AW'(sw - sr)) $error("gpu3d_gxfront SPILL: sq %0d != sw %0d - sr %0d", sq, sw, sr);
            if ((sw - swb) > SP_AW'(1 << GA) || sq > (SP_AW+1)'(SPN)) $error("gpu3d_gxfront SPILL: invariant: sw %0d swb %0d sr %0d sq %0d wact %0d wsec %0d wwd %0d wneed %0d wskip %0d ract %0d", sw, swb, sr, sq, wact, wsec, wwd, wneed, wskip, ract);
            if (push && (sw - swb) >= SP_AW'(1 << GA)) $error("gpu3d_gxfront SPILL: gather overrun: sw %0d swb %0d sr %0d sq %0d occ %0d full %0d direct %0d wact %0d", sw, swb, sr, sq, occ, sp_full, direct, wact);
            if (pop && occ == '0) $error("gpu3d_gxfront SPILL: a pop with nothing on chip (dp %0d dp_q %0d ul %0d ut %0d sq %0d w1 %0d w2 %0d e_avail %0d)", dp, dp_q, ul, ut, sq, w1, w2, e_avail);
        end
        // synthesis translate_on
`endif
    end endgenerate

    // ------------------------------------------------------------------
    // the entries decoded as they are written (stream order): what
    // ExecuteCommand will do with each, as far as it depends on the entry
    // and on state only entries change (MatrixMode, ExecParamCount, the
    // light enables, PolygonMode, VertexNumInPoly, NumConsecutivePolygons)
    // ------------------------------------------------------------------
    typedef struct packed {
        logic [8:0] k;                 // cycles on top of the formula
        logic [1:0] bsel;              // formula: 0 none, 1 Delayed4 (np + 1), 2 Delayed6, 3 Delayed8
        logic       stall;             // StallPolygonPipeline: with a polygon pipeline, num = k after it
        logic [3:0] delay;             //   and that pipeline + delay cycles
        logic       needpp;            // reads the polygon pipeline (waits for a pending outcome)
        logic       vsc;               // VertexPipelineSubmitCmd: NextVertexSlot, or one cycle
        logic       vp4;               // SubmitVertex: VertexPipeline 4 afterwards
        logic       sub;               // SubmitPolygon
        logic       strip;             //   in a strip mode
        logic [1:0] npm;               // NormalPipeline afterwards: 0 zero, 1 seven, 2 kept
        logic       flush;
        logic       pushpop;
        logic [1:0] ntest;             // test commands completed
        logic [2:0] stk;               // 1 push, 2 pop, 3 store, 4 restore
        logic [1:0] mmode;
        logic [5:0] hp;                // param[5:0]
    } dec_t;
    dec_t        wd, hd;               // decoded entry being written; head entry
    logic [1:0]  ws_mmode, ws_pmode;   // write-side copies of the stream state
    logic [3:0]  ws_pattr, ws_cattr;
    logic [2:0]  ws_vnip;
    logic        ws_ncons;
    logic [5:0]  ws_xpc;
    logic        ws_nrm, wn_nrm, wd_np7;   // CHEAP: the entry before was a NORMAL; this entry pays its pipeline
    logic [1:0]  wn_mmode, wn_pmode;
    logic [3:0]  wn_pattr, wn_cattr;
    logic [2:0]  wn_vnip;
    logic        wn_ncons;
    logic [5:0]  wn_xpc;
    generate if (CHEAP) begin : g_narc
        // what the cheap model reads of an entry: 20 bits, one M10K (512 x 20)
        logic [19:0] nq;
        gpu3d_ram #(.W(20), .AW(9)) u_nar (
            .clk, .we(ram_we), .waddr(wr[8:0]), .wdata({wd_np7, wd.k[3:0], wd.flush, wd.pushpop, wd.ntest, wd.stk, wd.mmode, wd.hp}),
            .raddr(mx_n[8:0]), .rdata(nq));
        always_comb begin
            hd = '0;
            hd.k = DSCOST ? cost_val(nq[19:15], nq[7:6]) : cheap_val(nq[19:15]); hd.flush = nq[14]; hd.pushpop = nq[13]; hd.ntest = nq[12:11];
            hd.stk = nq[10:8]; hd.mmode = nq[7:6]; hd.hp = nq[5:0];
        end
    end else begin : g_nar
        gpu3d_ram #(.W($bits(dec_t)), .AW(9)) u_nar (
            .clk, .we(ram_we), .waddr(wr[8:0]), .wdata(wd), .raddr(mx_n[8:0]), .rdata(hd));
    end endgenerate
    always_comb begin
        logic [7:0] c;
        logic [5:0] np_, hp;
        logic [3:0] lights;
        logic       submit;
        c = st_opcode;
        hp = st_param[5:0];
        np_ = nparams(c);
        lights = 4'(ws_cattr[0]) + 4'(ws_cattr[1]) + 4'(ws_cattr[2]) + 4'(ws_cattr[3]);
        wd = '0;
        wd.mmode = ws_mmode; wd.hp = hp;
        wn_mmode = ws_mmode; wn_pmode = ws_pmode; wn_pattr = ws_pattr; wn_cattr = ws_cattr;
        wn_vnip = ws_vnip; wn_ncons = ws_ncons; wn_xpc = ws_xpc;
        wn_nrm = c == 8'h21 && np_ <= 6'd1; wd_np7 = 1'b0;
        submit = 1'b0;
        if (np_ <= 6'd1) begin
            case (c)
                8'h10: begin wd.bsel = 2'd1; wn_mmode = hp[1:0]; end
                8'h11: begin wd.bsel = 2'd1; wd.k = 9'd16; wd.pushpop = 1'b1; wd.stk = 3'd1; end
                8'h12: begin wd.bsel = 2'd1; wd.k = (ws_mmode == 2'd3) ? 9'd17 : 9'd35; wd.pushpop = 1'b1; wd.stk = 3'd2; end
                8'h13: begin wd.bsel = 2'd1; wd.k = 9'd16; wd.stk = 3'd3; end
                8'h14: begin wd.bsel = 2'd1; wd.k = (ws_mmode == 2'd3) ? 9'd17 : 9'd35; wd.stk = 3'd4; end
                8'h15: begin wd.bsel = 2'd1; wd.k = (ws_mmode == 2'd3) ? 9'd0 : 9'd18; end
                8'h20: wd.bsel = 2'd2;
                8'h30, 8'h31: begin wd.bsel = 2'd2; wd.k = 9'd3; end
                8'h72: begin wd.bsel = 2'd2; wd.k = 9'd4; wd.ntest = 2'd1; end
                8'h21: begin wd.bsel = 2'd1; wd.k = (lights == 4'd0) ? 9'd1 : 9'(lights); wd.npm = 2'd1; end   // CalculateLighting
                8'h24, 8'h25, 8'h26, 8'h27, 8'h28: begin wd.needpp = 1'b1; wd.vsc = 1'b1; submit = 1'b1; end
                8'h29: begin wd.bsel = 2'd3; wn_pattr = hp[3:0]; end
                8'h2A, 8'h2B, 8'h41, 8'h60: wd.bsel = 2'd3;
                8'h33: begin wd.bsel = 2'd3; wd.k = 9'd1; end
                8'h32: begin wd.needpp = 1'b1; wd.stall = 1'b1; wd.delay = 4'd9; wd.bsel = 2'd2; wd.k = 9'd5; end
                8'h40: begin
                    wd.needpp = 1'b1; wd.stall = 1'b1; wd.delay = 4'd1; wd.bsel = 2'd3;
                    wn_pmode = hp[1:0]; wn_vnip = 3'd0; wn_ncons = 1'b0; wn_cattr = ws_pattr;
                end
                8'h50: wd.flush = 1'b1;
                default: wd.bsel = 2'd1;
            endcase
        end else begin
            wn_xpc = ws_xpc + 6'd1;
            if (wn_xpc == 6'd1) begin
                case (c)
                    8'h23: begin wd.needpp = 1'b1; wd.vsc = 1'b1; end
                    8'h34, 8'h71: wd.bsel = 2'd3;
                    8'h70: begin wd.needpp = 1'b1; wd.stall = 1'b1; wd.delay = 4'd11; wd.bsel = 2'd3; end
                    default: wd.bsel = 2'd1;
                endcase
            end else begin
                wd.k = 9'd1; wd.npm = 2'd2;
                if (wn_xpc >= np_) begin
                    wn_xpc = 6'd0;
                    case (c)
                        8'h16: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd10 : 9'd18);
                        8'h17: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd7  : 9'd18);
                        8'h18: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd17 : (ws_mmode == 2'd2) ? 9'd49 : 9'd19);
                        8'h19: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd21 : (ws_mmode == 2'd2) ? 9'd53 : 9'd23);
                        8'h1A: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd24 : (ws_mmode == 2'd2) ? 9'd56 : 9'd26);
                        8'h1B: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd30 : 9'd32);
                        8'h1C: wd.k = 9'd1 + ((ws_mmode == 2'd3) ? 9'd30 : (ws_mmode == 2'd2) ? 9'd62 : 9'd32);
                        8'h23: begin submit = 1'b1; wd.npm = 2'd0; end
                        8'h71: begin wd.k = 9'd6; wd.ntest = 2'd2; end
                        8'h70: begin wd.k = 9'd255; wd.ntest = 2'd3; end
                        default: ;
                    endcase
                end
            end
        end
        // SubmitVertex: VertexPipeline = 7, AddCycles(3)
        if (submit) begin
            wd.k = wd.k + 9'd3; wd.vp4 = 1'b1;
            wn_vnip = ws_vnip + 3'd1;
            case (ws_pmode)
                2'd0: if (wn_vnip == 3'd3) begin wn_vnip = 3'd0; wd.sub = 1'b1; end
                2'd1: if (wn_vnip == 3'd4) begin wn_vnip = 3'd0; wd.sub = 1'b1; end
                2'd2: if (ws_ncons || wn_vnip == 3'd3) begin wn_vnip = 3'd2; wd.sub = 1'b1; end
                default: if (wn_vnip == 3'd4) begin wn_vnip = 3'd2; wd.sub = 1'b1; end
            endcase
            if (wd.sub) wn_ncons = ~ws_ncons;
            wd.strip = ws_pmode[1];
        end
        if (CHEAP) begin
            // the cost of the entry by its key (melonDS: ExecParamCount == 0 after it; a single-parameter
            // command leaves a partial command's count as it was); nothing else of the pipelines' timing
            wd.k = 9'(DSCOST ? cost_idx(c, wn_xpc == 6'd0, ws_mmode) : cheap_idx({c, wn_xpc == 6'd0}));     // an index, cheap_val at the head
            // the NORMAL pipeline (melonDS NormalPipeline 7, which a vertex hides and any other command pays): a
            // NORMAL straight after a NORMAL costs 1 + max(1, lights) + 7 (DS run 3: 9.0 / 9.0 / 10.1 / 11.1 / 12.1
            // for 0-4 lights), anything else but a vertex after a NORMAL + 7; a NORMAL before a vertex stays 2
            if (c == 8'h21 && np_ <= 6'd1 && ws_nrm) wd.k = (lights == 4'd0) ? 9'd1 : 9'(lights);
            wd_np7 = ws_nrm && !(c >= 8'h23 && c <= 8'h28);
            wd.bsel = 2'd0; wd.stall = 1'b0; wd.delay = 4'd0; wd.needpp = 1'b0; wd.vsc = 1'b0;
            wd.vp4 = 1'b0; wd.sub = 1'b0; wd.strip = 1'b0; wd.npm = 2'd0;
        end
    end

    // ------------------------------------------------------------------
    // model state
    // ------------------------------------------------------------------
    // CHEAP: CycleCount stays in -1..395 (at most 0 at an execution, which adds k <= 388 + 7: sim check below)
    localparam int CW = CHEAP ? 10 : 16;
    typedef struct packed {
        logic signed [CW-1:0] cyc;     // CycleCount
        logic [2:0] vp, np;            // VertexPipeline, NormalPipeline
        logic [5:0] pp;                // PolygonPipeline
        logic [3:0] vsc;               // VertexSlotCounter
        logic [4:0] vsf;               // VertexSlotsFree
        logic       pend;              // a submitted polygon's outcome is unknown
        logic [5:0] pend_e;            //   cycles since (saturating)
    } tm_t;
    tm_t         tm;
    logic        pend_strip;
    logic [1:0]  oc_skip;              // outcomes of polygons a later submission superseded
    logic [8:0]  f;                    // CmdFIFO level
    logic [2:0]  p;                    // CmdPIPE level
    logic        flush;
    logic        busy, b0, b15;
    // GXSTAT bit 0 is b0 | b0s: b0s is "a test command entered the FIFO in the last clock", b0 the rest
    // (held, cleared), so the count's result reaches a flop without the clear logic (#621: p -> b0
    // -0.086 ns); the same bit every clock.
    // GXSTAT bit 14 (matrix stack push/pop busy: NumPushPopCommands != 0) reads 0, never busy, since the
    // playability-first relax (docs/plan-next.md section 18, 2026-11-27: no game, trace or fault cites it; its
    // counter and window were ~15 ALMs). DS-visible: a read of the stack level while a push or pop waits in the
    // FIFO sees no busy bit (and the level before it); polling the bit cannot hang. The SDK's per-frame stack
    // reset (G3X_Reset) waits for GXSTAT busy (bit 27) first, so it reads a settled level as before
    logic        b0s;
    // NumTestCommands, one counter of counted-in minus executed (mod 512): only its zero test matters, and
    // in + d == ex is (in - ex) + d == 0 mod 512, so one difference counter a count replaces the in and ex halves
    logic [8:0]  ntest;                // ntest_s = ntest + ntest_d - ntest_x is the count
    logic [1:0]  ntest_x;
    // the tests counted in the last clock, added to ntest a clock later: the count is ntest_s at every clock
    // (#483: f -> npush_in). They are the staged entries [st_aq, st_a): st_aq is st_a before the last clock's
    // count, so the window comes from registers, not through the count (#689: st_a -> ntest_d -1.714 ns).
    // The counted window restarts at slot 0 for each bus write
    logic [2:0]  ntest_d;
    logic [2:0]  st_aq;
    logic [5:0]  psp;                  // PosMatrixStackPointer
    logic        jsp, tsp;             // Proj/Tex stack pointers
    logic [1:0]  irqm;
    logic [23:0] zdot;
    logic        phase;                // 1 in the cycle after the tick (step B)
    logic        flush_t;              // flush in the tick cycle (Run's FlushRequest test)
    assign flush_req = flush;
    assign zerodot = zdot;
    assign zdw = wr_req && geom_en && wr_addr[9] && wr_addr[8:2] == 7'h04 && wr_be[1:0] == 2'b11;

    // AddCycles(num)
    function automatic tm_t addc(input tm_t s, input [9:0] num);
        tm_t r;
        logic [6:0] v;
        r = s;
        r.cyc = s.cyc + $signed({6'd0, num});
        r.vp = ({7'd0, s.vp} > num) ? s.vp - num[2:0] : 3'd0;
        if (s.pend)
            r.pend_e = ({4'd0, s.pend_e} + num > 10'd63) ? 6'd63 : s.pend_e + num[5:0];
        else if (s.pp != 6'd0) begin
            if ({4'd0, s.pp} > num) begin
                r.pp = s.pp - num[5:0];
                v = {3'd0, s.vsc} + num[6:0];                // <= 44
                if (v > 7'd36)      begin r.vsc = 4'(v - 7'd36); r.vsf = s.vsf >> 4; end
                else if (v > 7'd27) begin r.vsc = 4'(v - 7'd27); r.vsf = s.vsf >> 3; end
                else if (v > 7'd18) begin r.vsc = 4'(v - 7'd18); r.vsf = s.vsf >> 2; end
                else if (v > 7'd9)  begin r.vsc = 4'(v - 7'd9);  r.vsf = s.vsf >> 1; end
                else                      r.vsc = v[3:0];
            end else begin
                r.pp = 6'd0; r.vsc = 4'd0; r.vsf = 5'd1;
            end
        end
        addc = r;
    endfunction

    // NextVertexSlot, closed form: after iteration k the cycles added are
    // num1 + 9(k-1), num1 = 10 - VertexSlotCounter; iteration k expires the
    // pipeline if PolygonPipeline <= that, else takes slot k if it is free.
    function automatic tm_t nvs(input tm_t s);
        tm_t r;
        logic [5:0] t [1:5];
        logic [2:0] k;
        logic       ex;
        logic [5:0] fr;                // VertexSlotsFree, with a zero bit 5 for the expiry-only iteration
        r = s;
        fr = {1'b0, s.vsf};
        for (int i = 1; i <= 5; i++) t[i] = 6'(10 - s.vsc) + 6'(9 * (i - 1));
        k = 3'd5; ex = 1'b1;
        for (int i = 5; i >= 1; i--) begin
            if (s.pp <= t[i])             begin k = 3'(i); ex = 1'b1; end
            else if (fr[i])               begin k = 3'(i); ex = 1'b0; end
        end
        r.cyc = s.cyc + $signed({10'd0, t[k]});
        r.vp = ({3'd0, s.vp} > t[k]) ? s.vp - t[k][2:0] : 3'd0;
        if (ex) begin
            r.pp = 6'd0; r.vsc = 4'd0; r.vsf = 5'd1;
        end else begin
            r.pp = s.pp - t[k];
            r.vsc = 4'd1;
            r.vsf = (s.vsf >> k) & 5'b11110;
        end
        nvs = r;
    endfunction

    // StallPolygonPipeline(delay, nonstalldelay)
    function automatic tm_t stallpp(input tm_t s, input [3:0] delay, input [2:0] nsd);
        tm_t r;
        if (s.pp != 6'd0) begin
            r = s;
            r.cyc = s.cyc + $signed({10'd0, s.pp}) + $signed({12'd0, delay});
            r.vp = 3'd0; r.np = 3'd0; r.pp = 6'd0; r.vsc = 4'd0; r.vsf = 5'd1;
        end else if (s.vp > nsd)
            r = addc(s, {7'd0, s.vp - nsd} + 10'd1);
        else
            r = addc(s, {7'd0, s.np} + 10'd1);
        stallpp = r;
    endfunction



    // ------------------------------------------------------------------
    // one execution of the PIPE head (GPU3D::ExecuteCommand's timing)
    // ------------------------------------------------------------------
    tm_t         s0, s_ex;
    typedef struct packed { logic [5:0] pp; logic [3:0] vsc; logic [4:0] vsf; } pl_t;
    pl_t sh [3];                       // shadow pipelines (below)
    wire         h_needpp = hd.needpp;
    wire         x_sub = hd.sub;
    logic        x_b15;
    logic [5:0]  x_psp;
    logic        x_jsp, x_tsp;
    // The execution is one pre-step (StallPolygonPipeline's pipeline branch,
    // or NextVertexSlot), then one AddCycles of the cycles the command adds
    // in total, which also serves FinishWork. melonDS's successive
    // AddCycles calls combine: AddCycles(a); AddCycles(b) == AddCycles(a + b).
    logic [9:0]  x_num;                // AddCycles of this step
    logic        x_pre_pp;             // stall branch with a polygon pipeline: zero it
    logic        x_nvs;                // NextVertexSlot first
    always_comb begin
        logic [9:0] f4, f6, f8, fv_;
        f4 = {7'd0, s0.np} + 10'd1;                                       // Delayed4
        f6 = (s0.vp > 3'd2) ? {7'd0, s0.vp} - 10'd1 : f4;                 // Delayed6
        f8 = (s0.vp > 3'd0) ? {7'd0, s0.vp} + 10'd1 : f4;                 // Delayed8
        case (hd.bsel)
            2'd1: fv_ = f4;
            2'd2: fv_ = f6;
            2'd3: fv_ = f8;
            default: fv_ = 10'd0;
        endcase
        // the four sums are formed before the selection: the polygon pipeline
        // (pre-step, free slot) can come from an outcome arriving this cycle
        x_pre_pp = hd.stall && s0.pp != 6'd0;
        // VertexPipelineSubmitCmd: the next vertex slot, or AddCycles(1)
        x_nvs = hd.vsc && !s0.vsf[0];
        case ({x_pre_pp, hd.vsc && s0.vsf[0]})
            2'b00: x_num = fv_ + {1'b0, hd.k};
            2'b01: x_num = fv_ + {1'b0, hd.k} + 10'd1;
            2'b10: x_num = {1'b0, hd.k};
            default: x_num = {1'b0, hd.k} + 10'd1;
        endcase
        // matrix stacks: GXSTAT bit 15 and the pointers
        x_b15 = b15; x_psp = psp; x_jsp = jsp; x_tsp = tsp;
        case (hd.stk)
            3'd1: if (hd.mmode == 2'd0)      begin if (jsp) x_b15 = 1'b1; x_jsp = ~jsp; end
                  else if (hd.mmode == 2'd3) begin if (tsp) x_b15 = 1'b1; x_tsp = ~tsp; end
                  else begin if (psp > 6'd30) x_b15 = 1'b1; x_psp = psp + 6'd1; end
            3'd2: if (hd.mmode == 2'd0)      begin if (!jsp) x_b15 = 1'b1; x_jsp = ~jsp; end
                  else if (hd.mmode == 2'd3) begin if (!tsp) x_b15 = 1'b1; x_tsp = ~tsp; end
                  else begin x_psp = psp - hd.hp; if (x_psp > 6'd30) x_b15 = 1'b1; end
            3'd3, 3'd4: if ((hd.mmode == 2'd1 || hd.mmode == 2'd2) && hd.hp[4:0] == 5'd31) x_b15 = 1'b1;
            default: ;
        endcase
    end
    // ------------------------------------------------------------------
    // the step of this cycle
    // ------------------------------------------------------------------
    logic run_skip, do_exec, do_fin;
    logic s0_le0;                      // s0.cyc <= 0, from the register: the decrement's compare off p -> do_exec (#676)
    tm_t  s_fin, s_next;
    always_comb begin
        tm_t t;
        logic dec;
        t = tm;
        // the outcome arrives: its shadow pipeline
        if (oc_valid && t.pend && oc_skip == 2'd0) begin
            t.pend = 1'b0;
            t.pp  = oc_rej ? sh[0].pp  : oc_quad ? sh[2].pp  : sh[1].pp;
            t.vsc = oc_rej ? sh[0].vsc : oc_quad ? sh[2].vsc : sh[1].vsc;
            t.vsf = oc_rej ? sh[0].vsf : oc_quad ? sh[2].vsf : sh[1].vsf;
        end
        // melonDS's Run checks FlushRequest once, at its start: step B sees the flush as the tick did
        run_skip = !geom_en || (phase ? flush_t : flush) || (p == 3'd0 && !busy);
        // time stands still while the head waits for an outcome (no debt). The decrement is an add of the condition
        // (all ones, -1): no select after a subtract in front of the step's adder
        dec = tick && !run_skip && !(t.cyc <= 16'sd1 && p != 3'd0 && h_needpp && t.pend);
        s0_le0 = dec ? tm.cyc <= 16'sd1 : tm.cyc <= 16'sd0;
`ifdef GXFRONT_DEC_MUT
        t.cyc = t.cyc + {{(CW-1){1'b0}}, dec};                    // (mutant: the tick adds a cycle)
`else
        t.cyc = t.cyc + {CW{dec}};
`endif
        s0 = t;
    end
    tm_t s_pre, s_add;
    always_comb begin
        logic [9:0] c, n;
        // step A in the tick cycle, step B in the next one
        do_exec = !run_skip && (tick || phase) && s0_le0 && p != 3'd0 &&
                  !(h_needpp && s0.pend);
        do_fin  = !run_skip && (tick || phase) && s0_le0 && p == 3'd0;
        c = 10'(-s0.cyc);                 // FinishWork(-CycleCount), 0..1
        // pre-step
        s_pre = s0;
        if (x_nvs) s_pre = nvs(s0);
        else if (x_pre_pp) begin
            s_pre.cyc = s0.cyc + $signed({10'd0, s0.pp}) + $signed({12'd0, hd.delay});
            s_pre.vp = 3'd0; s_pre.np = 3'd0; s_pre.pp = 6'd0; s_pre.vsc = 4'd0; s_pre.vsf = 5'd1;
        end
        // the one AddCycles
        n = do_exec ? x_num : c;
        s_add = addc(do_exec ? s_pre : s0, n);
        // execution results
        s_ex = s_add;
        s_ex.np = (hd.vsc || x_pre_pp || hd.npm == 2'd0) ? 3'd0 : (hd.npm == 2'd1) ? 3'd7 : s0.np;
        if (hd.vp4) s_ex.vp = 3'd4;
        if (x_sub) begin s_ex.pend = 1'b1; s_ex.pend_e = 6'd3; s_ex.cyc = s_pre.cyc + $signed({6'd0, x_num}); end
        if (hd.flush) begin
            s_ex = s0;
            s_ex.cyc = CHEAP ? s0.cyc + $signed({7'd0, hd.k}) : 16'sd325; s_ex.vp = 3'd0; s_ex.np = 3'd0; s_ex.pp = 6'd0; s_ex.vsc = 4'd0; s_ex.vsf = 5'd1;
        end
        // FinishWork
        s_fin = s_add;
        s_fin.np = (s0.np > c[2:0]) ? s0.np - c[2:0] : 3'd0;
        s_fin.cyc = 16'sd0;
        s_next = do_exec ? s_ex : do_fin ? s_fin : s0;
        // CHEAP (the pre-step, the formula and the pipelines are empty): CycleCount after an execution is s0.cyc + k,
        // a flush's too; after FinishWork 0; else s0.cyc. One adder with k gated by do_exec: no negate in front of
        // s_add's, no second sum for the flush and no select after them
`ifdef GXFRONT_CYC_MUT
        if (CHEAP) s_next.cyc = s0.cyc + $signed({6'd0, do_exec ? x_num : 10'd0});   // (mutant: FinishWork's zero dropped)
`else
        if (CHEAP) s_next.cyc = do_fin ? '0 : s0.cyc + $signed({6'd0, do_exec ? x_num : 10'd0});
`endif
    end
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && CHEAP && do_exec && (int'(s_pre.cyc) + int'(x_num) >= (1 << (CW - 1)) || int'(s0.cyc) + int'(hd.k) >= (1 << (CW - 1)) || int'(s0.cyc) < -1))
            $error("gpu3d_gxfront: CycleCount %0d + %0d leaves the CHEAP range", s0.cyc, x_num);
    // synthesis translate_on
`endif
    // shadow polygon pipelines while an outcome is pending, one per outcome
    // (rejected, triangle, quad): started where SubmitPolygon would set them
    // (3 cycles in, as resolve() did with pend_e = 3), then advanced by every
    // step like AddCycles; equal to resolve() with the elapsed cycles
    function automatic pl_t pl_adv(input pl_t s, input [9:0] num);
        pl_t r;
        logic [6:0] v;
        r = s;
        if (s.pp != 6'd0) begin
            if ({4'd0, s.pp} > num) begin
                r.pp = s.pp - num[5:0];
                v = {3'd0, s.vsc} + num[6:0];
                if (v > 7'd36)      begin r.vsc = 4'(v - 7'd36); r.vsf = s.vsf >> 4; end
                else if (v > 7'd27) begin r.vsc = 4'(v - 7'd27); r.vsf = s.vsf >> 3; end
                else if (v > 7'd18) begin r.vsc = 4'(v - 7'd18); r.vsf = s.vsf >> 2; end
                else if (v > 7'd9)  begin r.vsc = 4'(v - 7'd9);  r.vsf = s.vsf >> 1; end
                else                      r.vsc = v[3:0];
            end else begin
                r.pp = 6'd0; r.vsc = 4'd0; r.vsf = 5'd1;
            end
        end
        pl_adv = r;
    endfunction
    function automatic pl_t pl_start(input [1:0] k, input strip);   // k: 0 rejected, 1 triangle, 2 quad
        pl_t r;
        r.vsc = 4'd4;
        case (k)
            2'd0:    begin r.pp = 6'd8 - 6'd3;  r.vsf = 5'b11110; end
            2'd2:    begin r.pp = 6'd35 - 6'd3; r.vsf = strip ? 5'b11100 : 5'b11110; end
            default: begin r.pp = 6'd26 - 6'd3; r.vsf = strip ? 5'b01000 : 5'b01110; end
        endcase
        pl_start = r;
    endfunction
    wire [9:0] sh_num = do_exec ? x_num : 10'(-s0.cyc);          // the step's AddCycles (execution or FinishWork)
    always_ff @(posedge clk) if (!CHEAP) begin
        for (int k = 0; k < 3; k++) begin
            if (do_exec && x_sub)                    sh[k] <= pl_start(2'(k), hd.strip);
            else if (s0.pend && (do_exec || do_fin)) sh[k] <= pl_adv(sh[k], sh_num);
        end
    end
    assign mx_n = mx + (do_exec ? 9'd1 : 9'd0);
    assign dbg_stall = !run_skip && (tick || phase) && s0_le0 && p != 3'd0 && h_needpp && s0.pend;
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && s0_le0 != (s0.cyc <= 16'sd0)) $error("gpu3d_gxfront: s0_le0 %0d, s0.cyc %0d", s0_le0, s0.cyc);
    // synthesis translate_on
`endif

    // staged entries counted this cycle: step B, or a refill freed space.
    // CmdFIFOWrite in closed form (into the PIPE while the FIFO is empty, then
    // the FIFO, up to a full FIFO, in order from st_a), for the levels this
    // cycle's execution leaves (one count, below)
    typedef struct packed {
        logic [8:0] f;
        logic [2:0] p, cnt, tests;
    } cnt_t;
    function automatic cnt_t fifo_count(input [8:0] fv, input [2:0] pv, input en, input [2:0] sa, input [2:0] sw,
                                        input [3:0] istest);
        cnt_t r;
        logic [2:0] kk, tpp, tff, rest;
        logic [2:0] room;
        kk   = en ? sw - sa : 3'd0;
        tpp  = (fv == 9'd0) ? ((kk < 3'd4 - pv) ? kk : 3'd4 - pv) : 3'd0;
        rest = kk - tpp;
        // No single write can leave more than four entries for the FIFO.
        room = fv[8] ? 3'd0 : (&fv[7:2]) ? 3'd4 - {1'b0, fv[1:0]} : 3'd4;
        tff  = (rest > room) ? room : rest;
        r.cnt = tpp + tff;
        r.p = pv + tpp;
        r.f = fv + {6'd0, tff};
        r.tests = 3'd0;
        for (int k = 0; k < 4; k++)
            if (3'(k) >= sa && 3'(k) < sa + r.cnt)
                r.tests = r.tests + 3'(istest[k]);
        fifo_count = r;
    endfunction
    // CmdFIFORead: pop, refill to 4 when 2 or fewer are left
    logic [8:0] f_pop;
    logic [2:0] p_pop;
    always_comb begin
        p_pop = p - 3'd1; f_pop = f;
        if (p_pop <= 3'd2 && f != 9'd0) begin
            if (f == 9'd1) begin p_pop = p_pop + 3'd1; f_pop = 9'd0; end
            else begin p_pop = p_pop + 3'd2; f_pop = f - 9'd2; end
        end
    end
    // Later slots come only from the unpack pass, which emits parameterless
    // commands. BOX/POS/VEC_TEST all consume parameters.
    wire [3:0] st_test = {3'd0, st_first_test};
    always_comb begin
        b0s = st_first_test && st_aq == 3'd0 && st_a != 3'd0;
        ntest_d = {2'd0, b0s};
    end
    // the count: the last clock's tests added, its executed command's (ntest_x, registered from do_exec and
    // hd) taken off a clock late, so do_exec and hd reach only those flops
    wire [8:0] ntest_s = ntest + 9'(ntest_d) - 9'(ntest_x);
    wire  cnt_en = st_busy && st_a != st_w;
    // one count, of the FIFO and PIPE levels after this cycle's execution or without it (two counts chosen
    // at the end were for timing, before #676/#689 took do_exec's compare and the pushes/tests window off
    // this path)
    cnt_t cn_1;
    assign cn_1 = fifo_count(do_exec ? f_pop : f, do_exec ? p_pop : p, do_exec ? cnt_en && (phase || f == 9'd256) : cnt_en && phase,
                             st_a, st_w, st_test);
    logic count_now;
    always_comb count_now = do_exec ? cnt_en && (phase || f == 9'd256) : cnt_en && phase;
    assign dbg_apply = count_now;
`ifndef ALTERA_RESERVED_QIS
    // synthesis translate_off
    // the window [st_aq, st_a) against the count's own tests of the last clock
    logic [2:0] chk_nt;
    logic       chk_v = 1'b0;
    always_ff @(posedge clk) begin
        chk_nt <= cn_1.tests; chk_v <= !rst;
        if (chk_v && !rst && ntest_d != chk_nt)
            $error("gpu3d_gxfront: window tests %0d, counted %0d", ntest_d, chk_nt);
    end
    // the in and ex halves the difference counter replaced, kept beside it: ntest == in - ex
    logic [8:0] chk_tin = 9'd0, chk_tex = 9'd0;
    always_ff @(posedge clk) begin
        if (rst) begin
            chk_tin <= 9'd0; chk_tex <= 9'd0;
        end else begin
            chk_tin <= chk_tin + 9'(ntest_d);
            if (do_exec) chk_tex <= chk_tex + {7'd0, hd.ntest};
            if (ntest - 9'(ntest_x) != chk_tin - chk_tex)
                $error("gpu3d_gxfront: difference counter %0d, in - ex %0d", ntest - 9'(ntest_x), chk_tin - chk_tex);
            if ((ntest_s == 9'd0) != (chk_tin + 9'(ntest_d) == chk_tex))
                $error("gpu3d_gxfront: zero test differs from in + d == ex");
        end
    end
    // synthesis translate_on
`endif

    always_ff @(posedge clk) begin
        if (rst) begin
            tm <= '0; tm.vsf <= 5'd1;
            pend_strip <= 1'b0; oc_skip <= 2'd0; f <= 9'd0; p <= 3'd0;
            ws_mmode <= 2'd0; ws_pattr <= 4'd0; ws_cattr <= 4'd0; ws_pmode <= 2'd0; ws_vnip <= 3'd0;
            ws_ncons <= 1'b0; ws_xpc <= 6'd0; ws_nrm <= 1'b0; flush <= 1'b0;
            busy <= 1'b0; b0 <= 1'b0; b15 <= 1'b0; ntest <= 9'd0; ntest_x <= 2'd0; st_aq <= 3'd0;
            psp <= 6'd0; jsp <= 1'b0; tsp <= 1'b0; irqm <= 2'd0; zdot <= 24'hFFFFFF;
            phase <= 1'b0; flush_t <= 1'b0; mx <= 9'd0; wr <= 9'd0;
            pk_w <= 32'd0; pk_p <= 3'd4; pk_pc <= 6'd0; pk_tp <= 6'd0;
            st_n <= 3'd0; st_w <= 3'd0; st_a <= 3'd0; act <= 1'b0; up <= 1'b0;
            st_byte <= 3'd4; st_direct <= 1'b0; st_direct_cmd <= 7'd0; st_first_test <= 1'b0;
            pk_c <= 6'd1; st_v <= 1'b0;
        end else begin
            cnt_t cn;
            logic bz, c0;
            phase <= tick;
            if (tick) flush_t <= flush;
            tm <= s_next;
            if (CHEAP) begin
                // the pipelines stay empty
                tm.vp <= 3'd0; tm.np <= 3'd0; tm.pp <= 6'd0; tm.vsc <= 4'd0; tm.vsf <= 5'd1; tm.pend <= 1'b0; tm.pend_e <= 6'd0;
            end
            if (CHEAP) oc_skip <= 2'd0;
            else if (do_exec && x_sub && s0.pend) oc_skip <= oc_skip + 2'd1 - ((oc_valid && oc_skip != 2'd0) ? 2'd1 : 2'd0);
            else if (oc_valid && oc_skip != 2'd0) oc_skip <= oc_skip - 2'd1;
            cn = cn_1;
            bz = busy; c0 = b0 || b0s;
            // melonDS clears bit 0 before each ExecuteCommand and at the end of Run
            if ((do_exec || do_fin) && ntest_s == 9'd0) c0 = 1'b0;
            // a VBlank takes the flush it finds (gpu3d_geom swap_in_v: the old flush) and clears it; a SWAP_BUFFERS
            // executed in that VBlank's clock waits for the next one (the clear first, then the set). The clear used
            // to come last and won: such a SWAP was never taken, the model ran on without its halt and the engine
            // waited at SWAPGO for the next frame's take, one frame behind from then on
`ifndef GXFRONT_FLUSH_MUT
            if (vblank && geom_en) flush <= 1'b0;
`endif
            if (do_exec) begin
                if (hd.flush) flush <= 1'b1;
                b15 <= x_b15; psp <= x_psp; jsp <= x_jsp; tsp <= x_tsp;
                if (x_sub) pend_strip <= hd.strip;
            end
            mx <= mx_n;
            if (do_fin && s_fin.vp == 3'd0 && s_fin.np == 3'd0 && s_fin.pp == 6'd0 && !s_fin.pend)
                bz = 1'b0;
            if (cn.cnt != 3'd0) bz = 1'b1;
            f <= cn.f; p <= cn.p; busy <= bz; b0 <= c0;
            ntest <= ntest_s; ntest_x <= do_exec ? hd.ntest : 2'd0;
            st_a <= st_a + cn.cnt; st_aq <= st_a;

            // staging: accept a write when empty, free it when all are counted
            if (SRCH1) begin
                if (!act && w_fifo) begin
                    st_w <= 3'd0; st_a <= 3'd0; st_aq <= 3'd0;
                    act <= !w_none; st_v <= !w_none; st_direct <= !w_pack; st_direct_cmd <= wr_addr[8:2];
                    st_first_test <= !w_pack ? test_opcode({1'b0, wr_addr[8:2]}) : !pk_empty && test_opcode(pk_cur);
                    if (w_pack && pk_empty) begin               // a new word: its first command (4: the all-zero word's one entry)
                        pk_w <= wr_data; pk_p <= wr_pre[2:0]; pk_c <= 6'd1; up <= !wr_pre[19];
                    end else if (w_pack) begin                  // a parameter word: the search goes on after the command's last one
                        pk_c <= pk_c + 6'd1;
`ifdef GXFRONT_S1_LAST_MUT
                        up <= pk_c + 6'd1 >= nparams(pk_cur);   // (mutant: one parameter word early)
`else
                        up <= pk_c == nparams(pk_cur);
`endif
                    end
                end else if (st_done) act <= 1'b0;
                if (up && ram_we) begin
                    pk_p <= s1_nx; up <= s1_on;
`ifndef GXFRONT_S1_CNT_MUT
                    pk_c <= 6'd1;                               // (mutant: the count goes on from the command before)
`endif
                end
                if (ram_we) begin
`ifdef GXFRONT_S1_FULL_MUT
                    st_v <= s1_on;                              // (mutant: without `up`)
`else
                    st_v <= up && s1_on;
`endif
                end
            end else
            if (!act && w_fifo) begin
                st_n <= 3'd0; st_w <= 3'd0; st_a <= 3'd0; st_aq <= 3'd0;
                if (!w_pack) begin
                    act <= 1'b1; st_n <= 3'd1;
                    st_direct <= 1'b1; st_direct_cmd <= wr_addr[8:2];
                    st_first_test <= test_opcode({1'b0, wr_addr[8:2]});
                end else if (pk_empty && w_zero) begin
                    // an all-zero word: one NOP entry, the word done
                    act <= 1'b1; st_n <= 3'd1;
                    st_direct <= 1'b0; st_byte <= 3'd4; st_first_test <= 1'b0;
                    pk_w <= 32'd0; pk_p <= 3'd4; pk_pc <= 6'd0; pk_tp <= 6'd0;
                end else if (w_none) begin
                    pk_w <= wr_data; pk_p <= w_z; pk_pc <= 6'd0; pk_tp <= w_tp;
                end else begin
                    act <= 1'b1; st_n <= 3'd1;
                    st_direct <= 1'b0; st_byte <= s_p;
                    st_first_test <= test_opcode(byt(s_w, s_p));
                    pk_w <= s_w; pk_p <= i_p; pk_tp <= i_tp; pk_pc <= i_pc;
                    // PRE: a new word's from gxpre, a parameter word's from pk_upb (both registered)
                    up <= PRE ? (pk_empty ? wr_pre[20] : pk_upb) : !i_end;
                end
            end else if (up) begin
                st_n <= st_n + 3'd1;
                pk_p <= i_p; pk_tp <= i_tp; pk_pc <= i_pc;
                if (up_end) up <= 1'b0;
            end else if (st_done) act <= 1'b0;
            if (ram_we) begin
                if (!SRCH1) st_byte <= nxt(pk_w, st_byte);
                st_w <= st_w + 3'd1; wr <= wr + 9'd1;
                ws_mmode <= wn_mmode; ws_pmode <= wn_pmode; ws_pattr <= wn_pattr; ws_cattr <= wn_cattr;
                ws_vnip <= wn_vnip; ws_ncons <= wn_ncons; ws_xpc <= wn_xpc; ws_nrm <= wn_nrm;
            end

            // GXSTAT (0x600) and DISP_1DOT_DEPTH (0x610)
            if (wr_req && geom_en && wr_addr[9] && wr_addr[8:2] == 7'h00) begin
                if (wr_be[1] && wr_data[15]) begin
                    b15 <= 1'b0; jsp <= 1'b0; tsp <= 1'b0;
                end
                if (wr_be[3]) irqm <= wr_data[31:30];
            end
            if (wr_req && geom_en && wr_addr[9] && wr_addr[8:2] == 7'h04 && wr_be[1:0] == 2'b11)
                zdot <= {wr_data[14:0], 9'h1FF};
`ifdef GXFRONT_FLUSH_MUT
            if (vblank && geom_en) flush <= 1'b0;                   // (mutant: the clear last, a VBlank-clock SWAP lost)
`endif
        end
    end

`ifndef GXFRONT_B14_MUT
    assign gxstat = {irqm, 2'b00, busy, f == 9'd0, f < 9'd128, f, b15, 1'b0, jsp, psp[4:0], 6'd0, 1'b0, b0 || b0s};
`else
    assign gxstat = {irqm, 2'b00, busy, f == 9'd0, f < 9'd128, f, b15, p != 3'd0, jsp, psp[4:0], 6'd0, 1'b0, b0 || b0s};   // (mutant: bit 14 a PIPE entry)
`endif
    assign irq = (irqm == 2'd1 && f < 9'd128) || (irqm == 2'd2 && f == 9'd0);
    assign dma_low = f < 9'd128;
    assign dg_full = f == 9'd256;
    assign dg_used = SPILL ? sp_used : 13'(used);
    assign dg_exec = do_exec;
    assign gx_stall = st_busy && (SRCH1 ? st_v || st_a != st_w : st_a != st_n) && (f == 9'd256 || (SPILL ? sp_full : e_full));
    assign test_exec = do_exec && hd.ntest != 2'd0;
endmodule

// The decode of a new packed command word (gpu3d_gxfront PRE): {up, none, i_tp, i_z, w_tp, w_zero, w_z} of its first
// step, as the front computes them, for a register beside the write's data
// SRCH1: only bits 19 and 2:0 are read; "takes parameters" is then decided a byte at a time, before the select
module gpu3d_gxpre #(parameter bit SRCH1 = 1'b0) (
    input  logic [31:0] d,
    output logic [20:0] pre
);
    function automatic [5:0] nparams(input [7:0] c);
        case (c)
            8'h10, 8'h12, 8'h13, 8'h14, 8'h20, 8'h21, 8'h22, 8'h24, 8'h25,
            8'h26, 8'h27, 8'h28, 8'h29, 8'h2A, 8'h2B, 8'h30, 8'h31, 8'h32, 8'h33,
            8'h40, 8'h50, 8'h60, 8'h72: nparams = 6'd1;
            8'h16, 8'h18: nparams = 6'd16;
            8'h17, 8'h19: nparams = 6'd12;
            8'h1A: nparams = 6'd9;
            8'h1B, 8'h1C, 8'h70: nparams = 6'd3;
            8'h23, 8'h71: nparams = 6'd2;
            8'h34: nparams = 6'd32;
            default: nparams = 6'd0;
        endcase
    endfunction
    wire [3:0] nz = {d[31:24] != 0, d[23:16] != 0, d[15:8] != 0, d[7:0] != 0};
    wire [3:0] first_sel = {
        nz[3] && !(|nz[2:0]), nz[2] && !(|nz[1:0]), nz[1] && !nz[0], nz[0]
    };
    wire [2:0] second_sel = {
        nz[3] && ((nz[2] && !(|nz[1:0])) || (!nz[2] && (nz[1] ^ nz[0]))),
        nz[2] && (nz[1] ^ nz[0]),
        nz[1] && nz[0]
    };
    wire [7:0] first_cmd = ({8{first_sel[0]}} & d[7:0]) |
                           ({8{first_sel[1]}} & d[15:8]) |
                           ({8{first_sel[2]}} & d[23:16]) |
                           ({8{first_sel[3]}} & d[31:24]);
    wire [7:0] second_cmd = ({8{second_sel[0]}} & d[15:8]) |
                            ({8{second_sel[1]}} & d[23:16]) |
                            ({8{second_sel[2]}} & d[31:24]);
    wire [2:0] z = {!(|nz), |first_sel[3:2], first_sel[3] || first_sel[1]};
    wire [2:0] second_ix = {!(|second_sel), |second_sel[2:1], second_sel[2] || second_sel[0]};
    wire [2:0] iz = second_ix - z - 3'd1;
    wire [5:0] tp = nparams(first_cmd);
    wire [5:0] itp = nparams(second_cmd);
    wire [3:0] tk = {nparams(d[31:24]) != 0, nparams(d[23:16]) != 0, nparams(d[15:8]) != 0, nparams(d[7:0]) != 0};
    wire       t1 = nz[0] ? tk[0] : nz[1] ? tk[1] : nz[2] ? tk[2] : tk[3];
    assign pre = SRCH1 ? {1'b0, t1, 16'd0, z} : {tp == 0 && itp == 0 && (|second_sel), tp != 0, itp, iz, tp, !(|nz), z};
endmodule
