// The ARM7's two ports (docs/phase2-integration.md, "ARM7 port"). The
// pipeline asks in one cycle and takes the answer (ok + data) in the next;
// an access it does not get answered is replayed (docs/arm-pipeline.md,
// "Third round"). A fetch (F) and a data access (E3) of the ARM7 can come in
// the same cycle, so each RAM gives the fetch one port and the data access
// another.
//
// Boot ROM (0x00008000-0x00009FFF), M10K, answered the next cycle; the
// fabric uses its port B in cycles without an ARM7 data access (d_boot).
//
// BIOS7, shared WRAM and ARM7 WRAM live in the external SRAM (x_*, "First
// fit with 3D"), at SRAM byte addresses:
//   0x00000-0x0FFFF  ARM7 WRAM (64 KiB, 0x03800000-)
//   0x10000-0x17FFF  shared WRAM (32 KiB, as WRAMCNT maps it)
//   0x18000-0x1BFFF  BIOS7 (16 KiB)
// in front of which sit a 2 KiB fetch cache and a 1 KiB write-through data
// cache (direct-mapped, 16-byte lines, by SRAM address). A hit is answered
// the next cycle, as M10K was; a miss is refused and its line read into the
// cache (four words), and the replay hits. Stores update a cached line,
// invalidate the fetch cache's line at their index (code written by the
// ARM7) and go into a four-entry FIFO to the SRAM, which drains before any
// line is read, so a fill never reads older data than the ARM7 wrote. A
// write by anyone else (inv: ARM9, DMA through the fabric) invalidates
// both caches' lines at its index; a line being filled that a store or
// such a write touches is discarded at the end of its fill.
//
// Everything else goes to the bus fabric, one access at a time:
//   - a store is posted into a one-entry buffer and answered ok at once
//     (refused while the buffer is full);
//   - a load is refused, read on the fabric, and its word kept in a buffer
//     for the replay of the same address;
//   - a fetch is refused and its 16-byte line read on the fabric (four word
//     reads) into one of two line buffers, which then answer every fetch in
//     them. (Single fetched words made the two fetches the pipeline keeps in
//     flight evict each other forever.) A write to a buffered line by the
//     ARM7 or anyone else on the fabric (wr_*) invalidates it.
//   Reads wait for the store buffer to drain, so they never pass an older
//   store.
module nds_arm7_port #(
    parameter int IL = 7,               // log2 fetch cache lines
    parameter int DL = 6,               // log2 data cache lines
    // 1: the boot ROM (0x8000-0x9FFF) is read through the fabric, not ports
    // A/B (cpu_domain with CPU_FAST: the ROM stays on clk_sys)
    parameter int BOOT_FAB = 0,
    // the tag stores in MLAB instead of M10K (nds_lcache STYLE): 4 M10K for
    // about 4 LABs with the 3D build's 32/16-line caches, should M10K bind
    parameter     TAG_STYLE = "M10K",
    parameter bit TAG_WLATE = 1'b1,     // tag writes a cycle late (nds_lcache WLATE): timing, same cycles
    // 1: each tag store's two copies (lookup, check) as one double-pumped M10K on clk2 (nds_lcache PUMP, as the 3D
    // texture caches' G3D_PUMP): two tag copies in one RAM. Retain TAG_WLATE for the registered half-clock write.
    parameter bit TPUMP = 1'b0,
    // 2 / 4: the fetch cache 2- / 4-way set-associative (2^IL lines in 2^(IL-2) sets; four data RAMs, the four ways' {valid,
    // tag} packed in one nds_lcache entry a set, so the tag store stays one pumped M10K; tree-PLRU victims). Needs TPUMP
    // (the pumped check's any-way match). 1: direct-mapped, as before
    parameter int IW = 1,
    // 1: a line fill is one 4-word SRAM read burst (x_burst with its first word; nds_sram reads the words back to back,
    // 6 clocks each, nds_fr_arb holds the SRAM to the 4th): ~26 clocks a fill instead of 40 (Zelda PH NDSDiag056: 2,522
    // fetch and 1,497 data fills a frame at 40). No store goes between a burst's words
    parameter bit XB = 1'b0,
    // 1 (with XB): critical word first and early restart. A fill starts at its missed word (the burst wraps in the line:
    // nds_sram), knows each word that has landed (fl_ws and fl_k), and a fetch of a landed word of the line being filled is answered
    // from the filling way (not once a store or another master's write has touched the line: fl_bad / fl_kill)
    parameter bit ER = 1'b0,
    // 1: the store FIFO reads its next entry at the clock its head's store is done (raddr looks ahead), so the next
    // store's address and data are out the clock after the done, when nds_fr_arb HS lets the port's next access start
    // (they came a clock later, covered by the arbiter's release and re-grant)
    parameter bit XH = 1'b0,
    // 1 (with ER): the data side too. A data fill starts at its missed word (a remembered data miss keeps its word, dm_w),
    // and a load of a landed word of the data line being filled is answered from the data cache (the fill writes it
    // there word by word; the line's tag turns valid only at the end), under the same conditions as the fetch side
    parameter bit ERD = 1'b0,
    // 2: the data cache 2-way set-associative (DW x 2^DL lines of 16 bytes in 2^DL sets): a tag store and a data RAM per way;
    // a fill takes an invalid way of its set (as its lookup saw it), else the way a global round-robin bit names (Zelda PH
    // zph-intro ARM7 trace: 8 KiB 2-way 204 misses a frame round-robin, 179 LRU, 1,048 direct). 1: direct-mapped
    parameter int DW = 1,
    // 1 (with DW 2): the two data ways' {valid, tag} packed in one pumped tag store entry (nds_lcache WAYS 2), as the fetch
    // side's: one store and one check queue for both (-1 M10K, ~-50 ALMs). A data fill writes its set's whole entry: the
    // ways as its lookup saw them with its way replaced; a check of the set from that lookup to the fill's end, or a fill
    // of a remembered miss (its lookup is old), clears the other way: misses more, never a stale hit
    parameter bit DPK = 1'b0,
    // 1 (with IW 4): the fetch cache's {valid, tag} in its data RAMs' spare bits, per word (a 512 x 40 block holds 8
    // bits beside each 32-bit word): no fetch tag store (-1 M10K). A fill tags each word as it lands; a lookup's hit
    // and victim come from the word it reads. A check (an ARM7 store, others' write) reads its word in all ways on the
    // fetch port (in a clock without a fetch, or taking the fetch's when two wait) and clears the matching way's valid
    // bit there the next clock (a fetch then is replayed); a fill writing that word meanwhile supersedes the clear.
    // A reset scrub clears every word first
    parameter bit ITD = 1'b0,
    // PH0 (arm7_ds): the CPU asks only in its ph 0 clock and holds i_addr / d_addr through the next (they move at the
    // edge that ends ph 1), the clock every ia_xa / da_xa use is in (under ia_v, da_v, su_v). The SRAM addresses' low
    // bits [13:0] are the address's own in every region (xa_of), so they are the live address, not a register; only
    // [17:14] (by region and WRAMCNT at the request) stay registered. A store's accept (ph 0) is followed by a ph 1
    // clock without d_req, so da_x (a load the same clock as last clock's store update) is 0
    parameter bit PH0 = 1'b0,
    // 1 (with TPUMP): the data tags' clears do not write the old tag back (nds_lcache TDROP)
    parameter bit TDROP = 1'b0,
    // 1 (PH0, arm7_ds only): the core asks a refused load again with the same address and byte enables until it is answered (it stays in
    // ES_MEM: an interrupt waits for the instruction's end, run low only pauses it), and holds them in between. So the port keeps no
    // copy (rb_a, rp_be) and a waiting word (rb_v) is always the asking load's. arm_cpu's other cores drop loads: not for them
    parameter bit LDH = 1'b0,
    // 1: the store queue's 40 bits of address and data in an M10K block, not MLABs; 2: the fetch line's words too. The same registered
    // read with the old word on a collision, as until 2026-12-20: spends a block each for about two LABs
    parameter int SF_M10K = 0
) (
    input  logic        clk,
    input  logic        clk2,           // TPUMP: 2 x clk, phase 0, from the same PLL (nds_top clk_2x); else unused
    input  logic        rst,
    input  logic [1:0]  wramcnt,
    // pipeline ports
    input  logic        i_req,
    input  logic [31:0] i_addr,
    output logic [31:0] i_rdata,
    output logic        i_ok,
    input  logic        i_hs,          // the core's halfword select this clock (arm7_ds pc_f[1])
    output logic [15:0] i_rhw,         // i_hs ? i_rdata[31:16] : i_rdata[15:0], the select inside the way select (arm7_ds RHW)
    input  logic        d_req,
    input  logic        d_we,
    input  logic [3:0]  d_be,
    input  logic [31:0] d_addr,
    input  logic [31:0] d_wdata,
    output logic [31:0] d_rdata,
    output logic        d_ok,
    // boot ROM: fetch on port A, data on port B
    output logic [10:0] ib_addr,
    input  logic [31:0] i_boot_q,
    output logic [10:0] db_addr,
    output logic        d_boot,         // port B to the ARM7 data side this cycle
    input  logic [31:0] d_boot_q,
    // SRAM (through nds_fr_arb): request held until done
    output logic        x_req,
    output logic        x_we,
    output logic [17:2] x_addr,
    output logic [3:0]  x_be,
    output logic [31:0] x_wdata,
    output logic        x_stores,       // posted stores waiting (others' reads wait)
    output logic        x_burst,        // XB: with x_req, a fill's 4-word read burst
    input  logic        x_done,
    input  logic [31:0] x_rdata,
    input  logic        inv,            // someone else wrote the SRAM word inv_addr
    input  logic [17:2] inv_addr,
    // bus fabric (request held until ack; read data with ack)
    output logic        f_req,
    output logic        f_we,
    output logic [31:0] f_addr,
    output logic [3:0]  f_be,
    output logic [31:0] f_wdata,
    input  logic        f_ack,
    input  logic [31:0] f_rdata,
    // writes completed on the fabric (any master): invalidate fetch lines
    input  logic        wr_mon,
    input  logic [31:0] wr_addr
);
    // region: 1 boot ROM, 2 SRAM (x: its byte address), 0 fabric
    function automatic logic [1:0] reg_of(input logic [31:0] a);
        if (a[31:14] == 18'd0) return 2'd2;                   // BIOS7
        if (a[31:13] == 19'h00004) return BOOT_FAB ? 2'd0 : 2'd1;               // 0x8000-0x9FFF
        if (a[31:24] == 8'h03) return 2'd2;
        return 2'd0;
    endfunction
    function automatic logic [17:0] xa_of(input logic [31:0] a, input logic [1:0] wc);
        if (a[31:24] != 8'h03) return {4'b0110, a[13:0]};    // BIOS7
        if (a[23] || wc == 2'd0) return {2'b00, a[15:0]};    // ARM7 WRAM
        case (wc)
            2'd1: return {3'b010, 1'b0, a[13:0]};
            2'd2: return {3'b010, 1'b1, a[13:0]};
            default: return {3'b010, a[14:0]};
        endcase
    endfunction

    wire [1:0]  ireg = reg_of(i_addr);
    wire [1:0]  dreg = reg_of(d_addr);
    wire [17:0] ixa  = xa_of(i_addr, wramcnt);
    wire [17:0] dxa  = xa_of(d_addr, wramcnt);
    assign ib_addr = i_addr[12:2];
    assign db_addr = d_addr[12:2];
    assign d_boot  = d_req && dreg == 2'd1;

    // ---- fill engine and store FIFO (SRAM side)
    logic         fl_v, fl_i, fl_bad;
    logic [17:4]  fl_a;
    logic [1:0]   fl_k;                 // words landed
    logic [1:0]   fl_ws;                // ER: the fill's first word (the missed one)
    // ER: word w of the line being filled has landed: the fill lands fl_ws, fl_ws + 1, ... in order and fl_k counts them
    // (read only while fl_v, when fl_k <= 3); was 4 flags set as each landed
`ifdef A7P_FLW_MUT
    function automatic logic fl_landed(input logic [1:0] w, input logic [1:0] ws, input logic [1:0] k); fl_landed = 2'(w - ws) <= k; endfunction   // (mutant)
`else
    function automatic logic fl_landed(input logic [1:0] w, input logic [1:0] ws, input logic [1:0] k); fl_landed = 2'(w - ws) < k; endfunction
`endif
    logic         ia_er;                // ER: the last lookup is answered from the filling line
    logic         da_er;                // ERD: the last load is answered from the filling data line
    logic [1:0]   dm_w;                 // ERD: the remembered data miss's word
    wire  [1:0]   fl_wi = fl_ws + fl_k; // the word this access reads / writes
    // The store FIFO returns {address, byte enables, data} one cycle after
    // sf_rp moves. The SRAM arbiter takes a cycle to grant.
    logic [51:0]  sf_q;
    logic [1:0]   sf_rp, sf_wp;
    logic [2:0]   sf_n;
    logic         xs_busy, xs_w;       // SRAM access in flight (a store?)
    // the line whose fill ended at the last edge: a lookup registered at that
    // edge read its valid bit before it was set, so its miss starts no new fill
    logic         fd_v;
    // a data miss that could not start its fill gets the next free one before
    // any fetch fill (fetch misses running ahead of a refused load could
    // otherwise take every fill: HeartGold's ARM7 froze, docs "ARM7 port")
    logic         dm_v;
    logic [17:4]  dm_a;
    // ... and that line compared, in its last cycle, with what the next cycle checks against it (they were registers
    // fd_i, fd_a of fl_i, fl_a at the fill's end, compared then): a fetch line, the next ia_xa (fd_im); a data line, the
    // next da_xa (fd_dm) and the next dm_a (fd_mm)
    logic         fd_im, fd_dm, fd_mm;
    assign x_stores = sf_n != 3'd0;

    // the data cache line a store updates this cycle (from last cycle's store). Its address is da_xa[17:2]: da_xa
    // loads dxa at every edge, the store's at the edge that accepts it, and su_v lasts that one cycle (every use of
    // the address is under su_v; it was su_a, a copy of dxa[17:2] taken at the accept)
    logic        su_v;
    logic [17:0] ia_xa, da_xa;          // last cycle's requests' SRAM addresses
    logic [17:0] ia_xr, da_xr;          // (their registers; PH0: [17:14] only)
`ifdef A7P_PH0_MUT
    assign ia_xa = PH0 ? {ia_xr[17:14], dxa[13:0]} : ia_xr;     // (mutant: the data request's address)
`else
    assign ia_xa = PH0 ? {ia_xr[17:14], ixa[13:0]} : ia_xr;
`endif
    assign da_xa = PH0 ? {da_xr[17:14], dxa[13:0]} : da_xr;
    logic [3:0]  su_be;
    logic [31:0] su_d;
    // ---- caches: data, and tags with valid state (nds_lcache, M3)
    localparam int ITW = 18 - 4 - IL, DTW = 18 - 4 - DL;
    logic [31:0]  iq, dq;
    logic [15:0]  iqh;                  // iq's halfword by i_hs (ITD: selected per way, beside the tag compare)
    logic [IPW-1:0] itq;                // (IW 4: the set's four ways packed)
    logic [DTW-1:0] dtq;
    // fills and store updates write port A
    logic          ic_we, dc_we, it_we, dt_we;
    logic [IL+1:0] ic_wa;
    logic [DL+1:0] dc_wa;
    logic [3:0]    dc_wbe;
    logic [31:0]   ic_wd, dc_wd;
    localparam bit ISA = IW == 2 || IW == 4;           // the fetch cache set-associative (packed tags)
    localparam int NW = ISA ? IW : 1;                  // its ways
    localparam int IS = IW == 4 ? IL - 2 : IW == 2 ? IL - 1 : IL;   // fetch cache sets
    localparam int ITS = 18 - 4 - IS;                  // their tag bits
    localparam int IFW = ITS + 1, IPW = ISA ? NW * IFW : ITW;   // a way's {valid, tag}; the tag store's entry
    logic [1:0]    fl_w;                              // IW 4: the way a fetch fill writes
    logic [3:0]    ihw;                               // IW 4: last cycle's fetch hit, per way
    // ITD state (below)
    logic        itd_go, itd_c2, itd_scr, itd_cl;     // a check reads the ways now; compares now; the reset scrub; a clear now
    logic [IS+1:0] itd_ra, itd_c2a, itd_sca;          // the check's word; at compare; the scrub's word
    logic [3:0]  itd_clw;                              // the ways whose word the clear writes
    logic [7:0]  itd_sp [4];                           // last read's spare bits per way: {valid, tag} (ITS 7)
    logic [7:0]  itd_l3 [4];                           // last read's lane 3 data byte per way
    generate if (ISA && ITD) begin : g_ic4
        logic [31:0] iqw [4];
        logic [39:0] bq [4];
        genvar w;
        for (w = 0; w < NW; w++) begin : g_w
            // lanes of 10: {spare[2k+1:2k], data byte k}; port A the fill's words and the scrub, port B the lookups,
            // the checks' reads and the clears (lane 3 only: {valid 0, tag bit 6, the byte read})
            wire [7:0] sp_f = {fl_good, fl_a[17:IS+4]};
            nds_tdp40 #(.AW(IS + 2)) u_ic (.clk,
                .a_we(itd_scr ? 4'hF : (ic_we && fl_w == 2'(w)) ? 4'hF : 4'h0),
                .a_addr(itd_scr ? itd_sca : {fl_a[IS+3:4], fl_wi}),
                .a_d(itd_scr ? 40'd0 : {sp_f[7:6], ic_wd[31:24], sp_f[5:4], ic_wd[23:16], sp_f[3:2], ic_wd[15:8], sp_f[1:0], ic_wd[7:0]}),
                .b_we((itd_cl && itd_clw[w]) ? 4'b1000 : 4'h0),
                .b_addr(itd_cl ? itd_c2a : itd_go ? itd_ra : ixa[IS+3:2]),
                .b_d({2'b00, itd_l3[w], 30'd0} | {1'b0, itd_sp[w][6], 38'd0}),
                .b_q(bq[w]));
            assign iqw[w] = {bq[w][37:30], bq[w][27:20], bq[w][17:10], bq[w][7:0]};
            assign itd_sp[w] = {bq[w][39:38], bq[w][29:28], bq[w][19:18], bq[w][9:8]};
            assign itd_l3[w] = bq[w][37:30];
        end
        assign iq = (ihw[0] ? iqw[0] : 32'd0) | (ihw[1] ? iqw[1] : 32'd0) | (ihw[2] ? iqw[2] : 32'd0) | (ihw[3] ? iqw[3] : 32'd0);
        // the halfword per way, from the RAM's output while the tags compare: the select is off the hit -> decode path
        logic [15:0] iqhw [4];
        for (w = 0; w < NW; w++) begin : g_h
`ifdef A7P_RHW_MUT
            assign iqhw[w] = (i_hs ^ (w == 1)) ? iqw[w][31:16] : iqw[w][15:0];   // (mutant: way 1 takes the other half)
`else
            assign iqhw[w] = i_hs ? iqw[w][31:16] : iqw[w][15:0];
`endif
        end
        assign iqh = (ihw[0] ? iqhw[0] : 16'd0) | (ihw[1] ? iqhw[1] : 16'd0) | (ihw[2] ? iqhw[2] : 16'd0) | (ihw[3] ? iqhw[3] : 16'd0);
    end else if (ISA) begin : g_ic4n
        logic [31:0] iqw [4];
        genvar w;
        for (w = 0; w < NW; w++) begin : g_w
            gpu3d_ram #(.W(32), .AW(IS + 2)) u_ic (.clk, .we(ic_we && fl_w == 2'(w)), .waddr({fl_a[IS+3:4], fl_wi}),
                .wdata(ic_wd), .raddr(ixa[IS+3:2]), .rdata(iqw[w]));
            assign itd_sp[w] = '0; assign itd_l3[w] = '0;
        end
        if (NW == 4) begin : g_q4
            assign iq = (ER && ia_er) ? iqw[fl_w] : (ihw[0] ? iqw[0] : 32'd0) | (ihw[1] ? iqw[1] : 32'd0) | (ihw[2] ? iqw[2] : 32'd0) | (ihw[3] ? iqw[3] : 32'd0);
        end else begin : g_q2
            assign iq = (ER && ia_er) ? iqw[fl_w[0]] : ihw[1] ? iqw[1] : iqw[0];
        end
        assign iqh = i_hs ? iq[31:16] : iq[15:0];
    end else begin : g_ic1
        gpu3d_ram #(.W(32), .AW(IL + 2)) u_ic (.clk, .we(ic_we), .waddr(ic_wa), .wdata(ic_wd),
            .raddr(ixa[IL+3:2]), .rdata(iq));
        genvar z;
        for (z = 0; z < 4; z++) begin : g_z assign itd_sp[z] = '0; assign itd_l3[z] = '0; end
        assign iqh = i_hs ? iq[31:16] : iq[15:0];
    end endgenerate
    logic [31:0]   dqw [DW];
    logic          dc_ww;                             // DW 2: the way port A writes (a store: the hit way; a fill: fl_dw)
    logic          fl_dw;                             // DW 2: the way the data fill writes
    logic          d_rr;                              // DW 2: the round-robin victim
    logic [DW-1:0] dhw, dvw;                          // DW 2: last cycle's data lookup per way: hit, valid
    // DW 2: last cycle's data lookup was masked in a tag store (nds_lcache l_m: a queued check, the scrub, a fill of its
    // line), so its valid bits say nothing: it is refused and replayed, never a fill (a line valid in one way but masked
    // was filled into the other: two copies, a store updates one; p7lock seed 3)
    logic          dmsk;
    // DPK: the data fill's set entry as its lookup saw it (a remembered miss: none), and a check of that set since
    // (DPK: the data fill's snapshot and set check share the fetch fill's registers, fl_snap / fl_sinv: one fill at a time)
    localparam int DSW = 2 * (18 - 4 - DL + 1);
    wire [DSW-1:0] fl_dsnap;
    wire           fl_dsinv;
    logic          ck1d_s;
    logic [2*(18-4-DL)+1:0] dtqp_m;               // DPK: last cycle's data lookup, the packed set entry
    wire           fl_dsck = ckd_v && ckd_a[DL+3:4] == fl_a[DL+3:4];
    genvar gd;
    generate for (gd = 0; gd < DW; gd++) begin : g_dcw
        nds_sdp_ram #(.AW(DL + 2)) u_dc (.clk, .we((dc_we && (DW == 1 || dc_ww == 1'(gd))) ? dc_wbe : 4'd0), .waddr(dc_wa), .wdata(dc_wd),
            .raddr(dxa[DL+3:2]), .rdata(dqw[gd]));
    end endgenerate
`ifdef A7P_DW_MUT
    assign dq = DW == 1 ? dqw[0] : dqw[0];                         // (mutant: way 1's word never read)
`else
    assign dq = DW == 1 ? dqw[0] : dqw[(ERD && da_er) ? fl_dw : dhw[DW-1]];
`endif
    // Invalidation checks: a write forgets a cached line only if that line is
    // the one cached (nds_lcache's copy of each tag RAM, read at the write's
    // index, is compared the next cycle). Invalidating by index alone evicted HeartGold's
    // code line on every store to an aliasing WRAM address (a livelock).
    // The fetch cache checks the ARM7's stores and others' writes (an
    // others' write meeting a store waits a cycle in ck_h*); the data cache
    // checks others' writes (its own stores update it).
    logic          cki_v, ckd_v, ck_h;
    logic [17:4]   cki_a, ckd_a, ck_ha, cki_ra;
    logic [3:2]    cki_w, ck_hw;                      // ITD: the check's word
    wire  [3:2]    cki_rw = su_v ? da_xa[3:2] : ck_h ? ck_hw : inv_addr[3:2];
    logic [IPW-1:0] itq2;
    logic [DTW-1:0] dtq2;
    assign cki_ra = su_v ? da_xa[17:4] : ck_h ? ck_ha : inv_addr[17:4];

    // ---- slow path state
    logic        wb_v;                  // posted store
    // (fabric addresses: 28 bits, the ARM7 has nothing from 0x10000000 up, docs/ds-rules.md)
    logic [27:0] wb_a;
    logic [31:0] wb_d;
    logic [3:0]  wb_be;
    logic        rp_v, rp_i;            // read on the fabric: fetch line (1) or data word (0)
    logic [27:4] rp_a;                  // the fetch line's address (a data read's is rb_a, loaded at its issue)
    logic [3:0]  rp_be;                 // a data read's byte enables (I/O reads with side effects)
    logic [1:0]  rp_k;                  // fetch line: word being read
    logic        rb_v;                  // finished data read
    logic [27:0] rb_a;
    logic [31:0] rb_d;
    logic [1:0]  il_v;                  // fetch lines
    logic [27:4] il_a [2];
    // the two fetch lines' words in an MLAB {line, word}: a hit's word comes
    // the cycle after the request, as the answer does
    logic [31:0] il_q;
    logic        il_new;                // the line to fill next
    logic        busy, busy_w;          // fabric access in flight (the store?)

    // answers for the next cycle
    logic        ia_v, ia_ok, da_v, da_ok, da_w, da_x, iv_q, dv_q;
    logic [1:0]  ia_r, da_r;
    // last cycle's request was a cached (SRAM) one: the registered request and region say so (they were
    // registers of i_req && ireg == 2 beside ia_v <= i_req, ia_r <= ireg; reset with ia_v)
`ifdef A7P_REQC_MUT
    wire         ia_c = ia_r == 2'd2;                            // (mutant: without the request)
`else
    wire         ia_c = ia_v && ia_r == 2'd2;
`endif
    wire         da_c = da_v && da_r == 2'd2;
    logic        prot_q;

    wire il_hit0 = il_v[0] && il_a[0] == i_addr[27:4];
    wire il_hit1 = il_v[1] && il_a[1] == i_addr[27:4];
    wire i_pend  = rp_v && rp_i && rp_a == i_addr[27:4];   // its line is on its way
    logic       d_blk;               // a main-RAM data read was refused the read slot (below)
    logic [4:0] d_blk_n;
    wire d_hit   = rb_v && (LDH || rb_a[27:2] == d_addr[27:2]);

    // hits of last cycle's requests
    generate if (ISA) begin : g_ihw
        always_comb begin
            ihw = 4'd0;
            for (int w = 0; w < NW; w++) ihw[w] = iv_q && itq[w * IFW + ITS] && itq[w * IFW +: ITS] == ia_xa[17:IS+4];
        end
    end else begin : g_ihw1
        assign ihw = 4'd0;
    end endgenerate
    wire ic_hit = ia_c && (ISA ? |ihw : iv_q && itq[ITW-1:0] == ia_xa[17:IL+4]);
    wire dc_hit = da_c && (DW == 1 ? dv_q && dtq == da_xa[17:DL+4] : |dhw);
    wire su_hit = su_v && da_xa[17:14] != 4'b0110 && dc_hit;    // last cycle's store hits a line (su_v: da_w is 1, dc_hit has da_c)

    // BIOS read protection (melonDS ARM7Read*): a data read of the BIOS gives
    // 0xFFFFFFFF unless the code runs inside it, and below BIOSPROT unless
    // the code runs below BIOSPROT too. The last fetch address stands in for
    // the PC (fetch runs a few instructions ahead: only boundaries differ).
    // the last fetch address as the protection needs it: above the BIOS
    // (bits 31:14 not all 0), and its bits 13:0
    logic        lf_hi;

    // store updates and fills share the caches' port A; a fill word that
    // meets a store update is dropped and its line discarded
    wire fill_w = xs_busy && !xs_w && x_done;
    // a fill ends without its line if a store or a write meets it on the last
    // edge (the store's own lookup ran before the line was valid)
    // last cycle's data request's line is the fill's: under su_v, the store's (da_xa loaded it at the edge that
    // accepted it, su_v lasts one cycle), so one compare serves the store and the data miss
`ifdef A7P_DXFL_MUT
    wire dx_fl   = da_xa[17:4] == fl_a && da_xa[3];              // (mutant: half the store's lines missed)
`else
    wire dx_fl   = da_xa[17:4] == fl_a;
`endif
    wire dxn_fl  = dxa[17:4] == fl_a;              // this cycle's data request's line is the fill's
    wire fl_kill = (su_v && dx_fl) || (inv && inv_addr[17:4] == fl_a) ||
                   (d_req && d_we && dreg == 2'd2 && dxn_fl);
    always_comb begin
        dc_we = su_hit; dc_wa = da_xa[DL+3:2]; dc_wbe = su_be; dc_wd = su_d; dc_ww = dhw[DW-1];
        ic_we = 1'b0; ic_wa = {fl_a[IL+3:4], fl_wi}; ic_wd = x_rdata;
        if (fill_w && fl_i) ic_we = 1'b1;
        if (fill_w && !fl_i && !su_hit) begin
            dc_we = 1'b1; dc_wa = {fl_a[DL+3:4], fl_wi}; dc_wbe = 4'hF; dc_wd = x_rdata; dc_ww = fl_dw;
        end
        it_we = fill_w && fl_i && fl_k == 2'd3;
        dt_we = fill_w && !fl_i && fl_k == 2'd3;
    end

    // The line tags and valid state. A line is invalid while it is being
    // filled (the valid bit used to be cleared at the fill's start) and
    // becomes valid at the fill's end unless a store or a write met it.
    wire fl_good = !fl_bad && !(!fl_i && su_hit) && !fl_kill;
    logic ic_cv, dc_cv, ic_match, dc_match;
    wire  ic_inv = cki_v && (TPUMP ? ic_match : (ic_cv && itq2 == cki_a[17:IL+4]));
    wire  dc_inv = ckd_v && (TPUMP ? dc_match : (dc_cv && dtq2 == ckd_a[17:DL+4]));
    // IW 4: the fill's set word. A fill writes the set's whole entry: the ways as its lookup saw them (fl_snap) with
    // its way replaced. A check of the set from that lookup to the fill's end may have invalidated another way (the
    // tag store masks checks of a set being filled and an invalidation clears the whole entry), so then only the
    // filled way stays: misses more, never a stale hit
    localparam int SNW = IPW > DSW ? IPW : DSW;
    logic [SNW-1:0] fl_snap;
    logic           fl_sinv;
    assign fl_dsnap = fl_snap[DSW-1:0];
    assign fl_dsinv = fl_sinv;
    // the check issued a cycle before a fetch lookup's edge was of the set it reads: that compare one cycle early, on
    // the lookup's own index (it was ck1_v && ck1_a == ia_xa, ck1_* a copy of cki_* a cycle later)
    logic           ck1_s;
    wire            fl_sck = (cki_v && cki_a[IS+3:4] == fl_a[IS+3:4]);
    logic [IPW-1:0] it_word;
    generate if (ISA) begin : g_itw
        always_comb begin
            it_word = '0;
            for (int w = 0; w < NW; w++)
`ifdef A7_IW4_SINV_MUT
                it_word[w * IFW +: IFW] = fl_w == 2'(w) ? {fl_good, fl_a[17:IS+4]} : fl_snap[w * IFW +: IFW];   // (mutant: no set check)
`else
                it_word[w * IFW +: IFW] = fl_w == 2'(w) ? {fl_good, fl_a[17:IS+4]} : (fl_sinv || fl_sck) ? IFW'(0) : fl_snap[w * IFW +: IFW];
`endif
        end
    end else begin : g_itw1
        assign it_word = fl_a[17:IL+4];
    end endgenerate
    generate if (!ITD) begin : g_itag
        assign itd_go = 1'b0; assign itd_cl = 1'b0; assign itd_clw = '0; assign itd_ra = '0;
        assign itd_scr = 1'b0; assign itd_c2 = 1'b0; assign itd_c2a = '0; assign itd_sca = '0;
    nds_lcache #(.LB(IS), .TW(IPW), .CHECK(1), .CQ(1), .STYLE(TPUMP ? "M10K" : TAG_STYLE), .WLATE(TAG_WLATE), .PUMP(TPUMP), .INV_TAGGED(TPUMP), .MATCH_ONLY(TPUMP), .WAYS(NW)) u_itag (.clk, .clk2(TPUMP ? clk2 : 1'b0), .rst,
        .l_en(1'b1), .l_idx(ixa[IS+3:4]), .l_v(iv_q), .l_vn(), .l_tag(itq),
        .c_idx(cki_ra[IS+3:4]), .c_v(ic_cv), .c_tag(itq2), .c_hit(ic_match),
        .f_busy(fl_v && fl_i), .f_idx(fl_a[IS+3:4]), .f_end(it_we), .f_ok(ISA ? 1'b1 : fl_good), .f_tag(it_word),
        .inv(ic_inv), .inv_idx(cki_a[IS+3:4]), .inv_tag(ISA ? IPW'({NW{1'b1, cki_a[17:IS+4]}}) : IPW'(cki_a[17:IL+4])), .inv_all(1'b0), .busy());
    end else begin : g_itd
        // ITD: the lookup's {valid, tag} per way from the word it read; valid only if the fetch port read the fetch's
        // word (not a check's or a clear's, not during the scrub)
        logic ivr;
`ifdef A7P_ITD_RDW_MUT
        always_ff @(posedge clk) ivr <= !(itd_go || itd_cl || itd_scr);                                  // (mutant: a fill's word read)
`else
        always_ff @(posedge clk) ivr <= !(itd_go || itd_cl || itd_scr || (ic_we && {fl_a[IS+3:4], fl_wi} == ixa[IS+3:2]));
`endif
        assign iv_q = ivr;
        assign itq = {itd_sp[3], itd_sp[2], itd_sp[1], itd_sp[0]};
        assign ic_cv = 1'b0; assign ic_match = 1'b0; assign itq2 = '0;
        // the checks: a queue of three words, read on port B in a clock without a fetch (or when two wait), compared
        // the next clock; the matching ways' valid bits cleared then on port B, unless a fill writes that word in the
        // read's or the compare's clock (its line replaces the checked one)
        logic [2:0]  qv;
        // the queue's head in a register (it addresses port B and feeds the compare: no RAM read on that path); the
        // two entries behind it in an MLAB ring (asynchronous read, into the head's register only): qm[rp] is the
        // second, qm[rp + 1] the third
        logic [17:2] qh;
        (* ramstyle = "MLAB, no_rw_check" *) logic [17:2] qm [0:3];
        logic [1:0]  rp;
        logic        qm_we;
        logic [1:0]  qm_wa;
        wire  [17:2] q1 = qm[rp];
        logic [17:IS+4] c2t;
        logic [3:0]  c2m;
        wire  [17:2] pa = {cki_a, cki_w};
        wire         push = cki_v && !itd_scr;
        wire  [IS+1:0] fwa = {fl_a[IS+3:4], fl_wi};
        logic [3:0]  fw1h;
        always_comb begin fw1h = '0; if (ic_we) fw1h[fl_w] = 1'b1; end
        logic [3:0]  mt;
        always_comb for (int k = 0; k < 4; k++) mt[k] = itd_sp[k][7] && itd_sp[k][6:0] == 7'(c2t);
`ifdef A7P_ITD_DROP_MUT
        assign itd_clw = mt;                                                        // (mutant: a fill's word cleared anyway)
`else
        assign itd_clw = mt & ~c2m & ~((ic_we && fwa == itd_c2a) ? fw1h : 4'd0);
`endif
`ifdef A7P_ITD_CHK_MUT
        assign itd_cl = 1'b0;                                                       // (mutant: checks clear nothing)
`else
        assign itd_cl = itd_c2 && |itd_clw;
`endif
        assign itd_go = qv[0] && !itd_cl && !itd_scr && (!(i_req && ireg == 2'd2) || qv[1]);
        assign itd_ra = qh[IS+3:2];
        // the ring's write (one a clock): with a pop the places move up a step
        always_comb begin
            qm_we = 1'b0; qm_wa = rp;
            if (!rst && push && !itd_scr) begin
                if (itd_go) begin
                    if (qv[1] && !qv[2]) begin qm_we = 1'b1; qm_wa = rp + 2'd1; end
`ifdef A7P_QM_MUT
                    else if (qv[2]) begin qm_we = 1'b1; qm_wa = rp + 2'd1; end           // (mutant: the third's place a step short)
`else
                    else if (qv[2]) begin qm_we = 1'b1; qm_wa = rp + 2'd2; end
`endif
                end else if (qv[0] && !qv[1]) begin qm_we = 1'b1; qm_wa = rp; end
                else if (qv[1] && !qv[2]) begin qm_we = 1'b1; qm_wa = rp + 2'd1; end
            end
        end
        always_ff @(posedge clk) if (qm_we) qm[qm_wa] <= pa;
        always_ff @(posedge clk) begin
            itd_c2 <= itd_go; itd_c2a <= itd_ra; c2t <= qh[17:IS+4];
            c2m <= (ic_we && fwa == itd_ra) ? fw1h : 4'd0;
            if (rst) begin
                qv <= '0; rp <= 2'd0; itd_c2 <= 1'b0; itd_scr <= 1'b1; itd_sca <= '0;
            end else begin
                if (itd_scr) begin itd_sca <= itd_sca + 1'b1; if (&itd_sca) itd_scr <= 1'b0; end
                // the queue: pop the head when it goes (the second moves up: the ring steps), push the new check behind
                // what stays (into the head, or the ring at the second's or the third's place)
                if (itd_go) begin
                    qh <= q1; rp <= rp + 2'd1; qv <= {1'b0, qv[2:1]};
                    if (push) begin
                        if (!qv[1]) begin qh <= pa; qv[0] <= 1'b1; end
                        else if (!qv[2]) qv[1] <= 1'b1;
                        else qv[2] <= 1'b1;
                    end
                end else if (push) begin
                    if (!qv[0]) begin qh <= pa; qv[0] <= 1'b1; end
                    else if (!qv[1]) qv[1] <= 1'b1;
                    else if (!qv[2]) qv[2] <= 1'b1;
                end
            end
        end
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && push && !itd_go && &qv) $error("nds_arm7_port: ITD check queue overflow");
        initial if (ITS != 7 || NW != 4) $error("nds_arm7_port: ITD needs IW 4 and 7 tag bits (IL 9)");
        // synthesis translate_on
    end endgenerate
    // IW 4: the victim is the lookup's first invalid way, else the next of a 2-bit counter that every fetch fill advances
    // (a per-set tree-PLRU cost ~250 ALUTs and 192 registers in the map; the replacement only changes which line a fill evicts)
    logic [1:0] fl_rr;
    logic [1:0] fl_wn;
    generate if (ISA) begin : g_vic
        always_comb begin
            fl_wn = NW == 2 ? {1'b0, fl_rr[0]} : fl_rr;
            for (int w = NW - 1; w >= 0; w--) if (!(iv_q && itq[w * IFW + ITS])) fl_wn = 2'(w);
            // ITD: the way that holds the line's tag (a word of it invalid), so the line never lives in two ways
`ifndef A7P_ITD_VIC_MUT
            if (ITD) for (int w = NW - 1; w >= 0; w--) if (itq[w * IFW +: ITS] == ia_xa[17:IS+4]) fl_wn = 2'(w);
`endif
        end
    end else begin : g_vic1
        assign fl_wn = 2'd0;
    end endgenerate
    // synthesis translate_off
    initial if (IW != 1 && (!ISA || !TPUMP || IL < 3)) $error("nds_arm7_port: IW 2 / 4 need TPUMP (the pumped any-way check)");
    always_ff @(posedge clk) if (!rst && ISA && ia_c && (ihw & (ihw - 4'd1)) != 4'd0) $error("nds_arm7_port: two fetch ways hit (%b)", ihw);
    // synthesis translate_on
    generate if (DW == 1) begin : g_dt1
    nds_lcache #(.LB(DL), .TW(DTW), .CHECK(1), .CQ(2), .STYLE(TPUMP ? "M10K" : TAG_STYLE), .WLATE(TAG_WLATE), .PUMP(TPUMP), .INV_TAGGED(TPUMP), .MATCH_ONLY(TPUMP), .TDROP(TDROP && TPUMP)) u_dtag (.clk, .clk2(TPUMP ? clk2 : 1'b0), .rst,
        .l_en(1'b1), .l_idx(dxa[DL+3:4]), .l_v(dv_q), .l_m(), .l_vn(), .l_tag(dtq),
        .c_idx(inv_addr[DL+3:4]), .c_v(dc_cv), .c_tag(dtq2), .c_hit(dc_match),
        .f_busy(fl_v && !fl_i), .f_idx(fl_a[DL+3:4]), .f_end(dt_we), .f_ok(fl_good), .f_tag(fl_a[17:DL+4]),
        .inv(dc_inv), .inv_idx(ckd_a[DL+3:4]), .inv_tag(ckd_a[17:DL+4]), .inv_all(1'b0), .busy());
        assign dhw = '0; assign dvw = '0; assign dmsk = 1'b0; assign dtqp_m = '0;
    end else if (DPK) begin : g_dtp
        localparam int DFW = DTW + 1;                 // a way's {valid, tag}
        logic [2*DFW-1:0] dtqp, dtq2p, d_word;
        logic             dvp, dmp;
        nds_lcache #(.LB(DL), .TW(2 * DFW), .CHECK(1), .CQ(1), .STYLE("M10K"), .WLATE(TAG_WLATE), .PUMP(1'b1), .INV_TAGGED(1'b1), .MATCH_ONLY(1'b1), .WAYS(2), .TDROP(TDROP)) u_dtag (.clk, .clk2(clk2), .rst,
            .l_en(1'b1), .l_idx(dxa[DL+3:4]), .l_v(dvp), .l_m(dmp), .l_vn(), .l_tag(dtqp),
            .c_idx(inv_addr[DL+3:4]), .c_v(dc_cv), .c_tag(dtq2p), .c_hit(dc_match),
            .f_busy(fl_v && !fl_i), .f_idx(fl_a[DL+3:4]), .f_end(dt_we), .f_ok(1'b1), .f_tag(d_word),
            .inv(dc_inv), .inv_idx(ckd_a[DL+3:4]), .inv_tag({2{1'b1, ckd_a[17:DL+4]}}), .inv_all(1'b0), .busy());
        genvar w;
        for (w = 0; w < 2; w++) begin : g_w
            assign dvw[w] = dvp && dtqp[w * DFW + DTW];
            assign dhw[w] = dvw[w] && dtqp[w * DFW +: DTW] == da_xa[17:DL+4];
        end
        always_comb
            for (int w = 0; w < 2; w++)
`ifdef A7P_DPK_MUT
                d_word[w * DFW +: DFW] = fl_dw == 1'(w) ? {fl_good, fl_a[17:DL+4]} : fl_dsnap[w * DFW +: DFW];   // (mutant: no set check)
`else
                d_word[w * DFW +: DFW] = fl_dw == 1'(w) ? {fl_good, fl_a[17:DL+4]} : (fl_dsinv || fl_dsck) ? DFW'(0) : fl_dsnap[w * DFW +: DFW];
`endif
        assign dmsk = dmp; assign dv_q = dvp; assign dtq = '0; assign dtq2 = '0; assign dtqp_m = dtqp;
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && da_c && &dhw) $error("nds_arm7_port: both data ways hit %h", da_xa);
        // synthesis translate_on
    end else begin : g_dt2
        // a tag store per way, each checked against others' writes on its own (pumped: tag-checked invalidation)
        logic [DTW-1:0] dtqw [DW];
        logic [DTW-1:0] dtq2w [DW];
        logic [DW-1:0]  dcvw, dmw, dmw_m;
        genvar w;
        for (w = 0; w < DW; w++) begin : g_w
            nds_lcache #(.LB(DL), .TW(DTW), .CHECK(1), .CQ(2), .STYLE(TPUMP ? "M10K" : TAG_STYLE), .WLATE(TAG_WLATE), .PUMP(TPUMP), .INV_TAGGED(TPUMP), .MATCH_ONLY(TPUMP), .TDROP(TDROP && TPUMP)) u_dtag (.clk, .clk2(TPUMP ? clk2 : 1'b0), .rst,
                .l_en(1'b1), .l_idx(dxa[DL+3:4]), .l_v(dvw[w]), .l_m(dmw_m[w]), .l_vn(), .l_tag(dtqw[w]),
                .c_idx(inv_addr[DL+3:4]), .c_v(dcvw[w]), .c_tag(dtq2w[w]), .c_hit(dmw[w]),
                .f_busy(fl_v && !fl_i && fl_dw == 1'(w)), .f_idx(fl_a[DL+3:4]), .f_end(dt_we && fl_dw == 1'(w)), .f_ok(fl_good), .f_tag(fl_a[17:DL+4]),
                .inv(ckd_v && (TPUMP ? dmw[w] : (dcvw[w] && dtq2w[w] == ckd_a[17:DL+4]))), .inv_idx(ckd_a[DL+3:4]), .inv_tag(ckd_a[17:DL+4]),
                .inv_all(1'b0), .busy());
            assign dhw[w] = dvw[w] && dtqw[w] == da_xa[17:DL+4];
        end
`ifdef A7P_DMSK_MUT
        assign dmsk = 1'b0;                                                        // (mutant: masked lookups start fills)
`else
        assign dmsk = |dmw_m;
`endif
        assign dv_q = |dvw; assign dtq = dtqw[0]; assign dtq2 = dtq2w[0]; assign dc_cv = |dcvw; assign dc_match = |dmw; assign dtqp_m = '0;
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && da_c && &dhw) $error("nds_arm7_port: both data ways hit %h", da_xa);
        // synthesis translate_on
    end endgenerate

    // a fill starts from one of three lines (a remembered data miss first, then a fetch miss, then a data miss), as
    // the block below had it: its address by two shared selects, the misses' checks only in the enable (fs_go)
    wire i_miss = ia_c && !ic_hit && !(ER && ia_er) && (!ITD || iv_q);
    wire d_miss = da_c && !da_w && !dc_hit && !(fd_v && fd_dm) && !(ERD && da_er) && !(DW > 1 && dmsk);
    wire fs_dm  = !fl_v && dm_v;
    wire fs_go  = !fl_v && (dm_v ? !(fd_v && fd_mm) : i_miss ? !(fd_v && fd_im) : d_miss);
    // a data miss is remembered (dm_a loads)
    wire dm_set = !fs_dm && d_miss && (fl_v || i_miss) && !(fl_v && !fl_i && dx_fl);

    always_ff @(posedge clk) begin
        ia_v <= i_req; ia_r <= ireg; ia_ok <= 1'b0; ia_xr <= ixa;
        // ER: this lookup's word of the line being filled has landed (written by last clock: the read sees it)
`ifdef A7P_ER_MUT
        ia_er <= ER && !ITD && i_req && ireg == 2'd2 && fl_v && fl_i && !fl_bad && !fl_kill && ixa[17:4] == fl_a;   // (mutant: any word)
`else
        ia_er <= ER && !ITD && i_req && ireg == 2'd2 && fl_v && fl_i && !fl_bad && !fl_kill && ixa[17:4] == fl_a && fl_landed(ixa[3:2], fl_ws, fl_k);
`endif
        da_v <= d_req; da_r <= dreg; da_ok <= 1'b0; da_xr <= dxa;
        // ERD: this load's word of the data line being filled has landed (written by last clock: the read sees it)
`ifdef A7P_ERD_MUT
        da_er <= ERD && d_req && !d_we && dreg == 2'd2 && fl_v && !fl_i && !fl_bad && !fl_kill && dxa[17:4] == fl_a;   // (mutant: any word)
`else
        da_er <= ERD && d_req && !d_we && dreg == 2'd2 && fl_v && !fl_i && !fl_bad && !fl_kill && dxa[17:4] == fl_a && fl_landed(dxa[3:2], fl_ws, fl_k);
`endif
        da_w <= d_we; da_x <= 1'b0;
        prot_q <= dreg == 2'd2 && d_addr[31:14] == 18'd0 && lf_hi;
        su_v <= 1'b0;
        fd_v <= 1'b0;
        // (used only with fd_v: the cycle after a fill's end, which left fl_a, fl_i as they were)
`ifdef A7P_FLA_MUT
        fd_im <= fl_a == ixa[17:4];                     // (mutant: a data line's end blocks a fetch fill)
`else
        fd_im <= fl_i && fl_a == ixa[17:4];
`endif
`ifdef A7P_FDQ_MUT
        fd_dm <= !fl_i && fl_a[17:5] == dxa[17:5];      // (mutant: the neighbouring line too)
`else
        fd_dm <= !fl_i && dxn_fl;
`endif
        fd_mm <= !fl_i && (dm_set ? dx_fl : fl_a == dm_a);
        if (rst) begin
            wb_v <= 1'b0; rp_v <= 1'b0; busy <= 1'b0; busy_w <= 1'b0; d_blk <= 1'b0;
            rb_v <= 1'b0; il_v <= 2'b00; il_new <= 1'b0; ia_v <= 1'b0; da_v <= 1'b0; ia_er <= 1'b0; da_er <= 1'b0; d_rr <= 1'b0; fl_dw <= 1'b0; fl_ws <= 2'd0;
            lf_hi <= 1'b0; fl_rr <= 2'd0;
            fl_v <= 1'b0; xs_busy <= 1'b0; dm_v <= 1'b0; sf_rp <= 2'd0; sf_wp <= 2'd0; sf_n <= 3'd0;
        end else begin
            if (i_req) lf_hi <= i_addr[31:14] != 18'd0;

            // ---- SRAM side: the store FIFO first, then the fill's words
            if (xs_busy && x_done) begin
                xs_busy <= 1'b0;
                if (xs_w) begin sf_rp <= sf_rp + 2'd1; end
                else begin
                    fl_k <= fl_k + 2'd1;
                    if (fl_k == 2'd3) begin
                        fl_v <= 1'b0; fd_v <= 1'b1;
                        // (the line valid unless fl_good is low: nds_lcache)
                    end else if (!fl_i && su_hit) fl_bad <= 1'b1;
                end
            end else if (fill_w && !fl_i && su_hit) fl_bad <= 1'b1;
            if (XB && xs_busy && x_done && !xs_w && fl_k != 2'd3) begin
`ifndef A7P_XB_MUT
                xs_busy <= 1'b1; xs_w <= 1'b0;                  // a burst's next word (no store between)
`endif
            end else if (!xs_busy || x_done) begin
                if (sf_n - ((xs_busy && x_done && xs_w) ? 3'd1 : 3'd0) != 3'd0) begin
                    xs_busy <= 1'b1; xs_w <= 1'b1;
                end else if (fl_v && !(xs_busy && x_done && !xs_w && fl_k == 2'd3)) begin
                    xs_busy <= 1'b1; xs_w <= 1'b0;
                end
            end

            // ---- last cycle's cached requests: a miss starts a fill (a
            // remembered data miss first, then a fetch, then a data miss)
            if (!fl_v && dm_v) dm_v <= 1'b0;
            else if (dm_set) begin
                dm_v <= 1'b1; dm_a <= da_xa[17:4]; dm_w <= da_xa[3:2];
            end
            if (fs_go) begin
                fl_v <= 1'b1; fl_i <= !fs_dm && i_miss; fl_a <= fs_dm ? dm_a : i_miss ? ia_xa[17:4] : da_xa[17:4];
                fl_k <= 2'd0; fl_bad <= 1'b0;
                fl_ws <= !ER ? 2'd0 : fs_dm ? (ERD ? dm_w : 2'd0) : i_miss ? ia_xa[3:2] : da_xa[3:2];
                // DW 2: a data fill's way: an invalid one as the miss's lookup saw it (a remembered miss: the round-robin's), else
                // the round-robin's, which steps
                if (DW > 1 && (fs_dm || !i_miss)) begin
                    fl_dw <= (!fs_dm && !dvw[0]) ? 1'b0 : (!fs_dm && !dvw[DW-1]) ? 1'b1 : d_rr;
                    if (fs_dm || (dvw[0] && dvw[DW-1])) d_rr <= !d_rr;
`ifdef A7P_DPKDM_MUT
                    fl_snap <= SNW'((dv_q && !fs_dm) || fs_dm ? dtqp_m : '0);              // (mutant: a remembered miss keeps the current lookup)
`elsif A7P_TDSN_MUT
                    fl_snap <= SNW'(!fs_dm ? dtqp_m : '0);                                 // (mutant: an invalid set's old tags come back)
`else
                    fl_snap <= SNW'((dv_q && !fs_dm) ? dtqp_m : '0);
`endif
                    fl_sinv <= !fs_dm && ((ckd_v && ckd_a[DL+3:4] == da_xa[DL+3:4]) || ck1d_s);
                end
            end
            // a fetch fill's set: its way, the lookup's ways and the checks of the set since the lookup (issued last
            // cycle or before, not yet in what it read)
            if (ISA && fs_go && !fs_dm && i_miss) begin
                fl_w <= fl_wn;
                // (the snapshot and its set check feed only the fetch tag store's set word: not built with ITD, and
                // a data fill loads both again before it reads them; fog room)
                if (!ITD) begin
                    fl_snap <= SNW'(iv_q ? itq : '0);
                    fl_sinv <= (cki_v && cki_a[IS+3:4] == ia_xa[IS+3:4]) || ck1_s;
                end
                fl_rr <= fl_rr + 2'd1;
            end
            // a store (accepted last cycle) into the FIFO; the fetch cache
            // forgets the line it writes (code written by the ARM7)
            if (su_v) begin
                if (da_xa[17:14] != 4'b0110) begin             // BIOS7 is read-only
                    sf_wp <= sf_wp + 2'd1;
                end
                if (fl_v && dx_fl) fl_bad <= 1'b1;
            end
            sf_n <= sf_n + ((su_v && da_xa[17:14] != 4'b0110) ? 3'd1 : 3'd0)
                         - ((xs_busy && x_done && xs_w) ? 3'd1 : 3'd0);
            // someone else's write
            if (inv && fl_v && fl_a == inv_addr[17:4]) fl_bad <= 1'b1;
            // tag-checked invalidations (read last cycle)
            cki_v <= su_v || ck_h || inv; cki_a <= cki_ra; cki_w <= cki_rw;
`ifdef A7P_CK1_MUT
            ck1_s <= cki_v && cki_a[IS+3:5] == ixa[IS+3:5];   // (mutant: the set's low bit not compared)
`else
            ck1_s <= cki_v && cki_a[IS+3:4] == ixa[IS+3:4];
`endif
            if (ISA && !ITD && fl_v && fl_i && fl_sck) fl_sinv <= 1'b1;
            ck1d_s <= ckd_v && ckd_a[DL+3:4] == dxa[DL+3:4];
            if (DPK && fl_v && !fl_i && fl_dsck) fl_sinv <= 1'b1;
            ck_h <= su_v && (inv || ck_h); if (su_v && inv) begin ck_ha <= inv_addr[17:4]; ck_hw <= inv_addr[3:2]; end
            ckd_v <= inv; ckd_a <= inv_addr[17:4];
            // (the clears themselves: ic_inv, dc_inv into nds_lcache)

            // ---- fabric completion
            if (busy && f_ack) begin
                busy <= 1'b0;
                if (busy_w) wb_v <= 1'b0;
                else if (!rp_i) begin
                    rp_v <= 1'b0; rb_v <= 1'b1; rb_d <= f_rdata;
                end else begin
                    rp_k <= rp_k + 2'd1;
                    if (rp_k == 2'd3) begin
                        rp_v <= 1'b0;
                        il_v[il_new] <= 1'b1; il_a[il_new] <= rp_a;
                        il_new <= !il_new;
                    end
                end
            end
            // start the next fabric access: the store first
            if (!busy || f_ack) begin
                if (wb_v && !(busy && f_ack && busy_w)) begin busy <= 1'b1; busy_w <= 1'b1; end
                else if (rp_v && !(busy && f_ack && !busy_w && (!rp_i || rp_k == 2'd3))) begin
                    busy <= 1'b1; busy_w <= 1'b0;
                end
            end
            // data access
            if (d_req) begin
                if (dreg == 2'd1) da_ok <= 1'b1;
                else if (dreg == 2'd2) begin
                    if (d_we) begin
                        // room: the FIFO counts this cycle's push (su_v) already
                        // DPK: not while a data fill of its set runs (the set's lookups are masked then, so the store would
                        // miss and leave the other way's copy of its line stale, which the fill's end then writes back valid:
                        // p7lock seed 5 at 2.1M clocks); it is replayed after the fill
`ifdef A7P_DPKST_MUT
                        if (sf_n + (su_v ? 3'd1 : 3'd0) < 3'd4) begin                                    // (mutant: no fill-set check)
`else
                        if (sf_n + (su_v ? 3'd1 : 3'd0) < 3'd4 && !(DPK && fl_v && !fl_i && dxa[DL+3:4] == fl_a[DL+3:4])) begin
`endif
                            da_ok <= 1'b1; su_v <= 1'b1;
                            su_be <= d_be; su_d <= d_wdata;
                        end
                    end else
                        // a word the store update writes this cycle reads stale
                        da_x <= !PH0 && su_v && da_xa[DL+3:2] == dxa[DL+3:2];
                end else if (d_we) begin
                    if (!wb_v) begin
                        wb_v <= 1'b1; wb_a <= d_addr[27:0]; wb_d <= d_wdata; wb_be <= d_be; da_ok <= 1'b1;
                    end
                end else if (d_hit) begin
                    da_ok <= 1'b1; rb_v <= 1'b0;
                end else if (!rp_v && !wb_v) begin
                    // a different word may be waiting: it is dropped (its
                    // access was not replayed, e.g. an IRQ came in between)
                    rb_v <= 1'b0;
                    // rb_a: rb_v is 0 from here to the read's end, and nothing else loads rb_a, so it is the address the
                    // read had (it was rp_a's copy at the end); f_addr reads it while the read is on the fabric
`ifdef A7P_RBA_MUT
                    rp_v <= 1'b1; rp_i <= 1'b0; rb_a <= {d_addr[27:3], 1'b0, d_addr[1:0]}; rp_be <= d_be;   // (mutant)
`else
                    rp_v <= 1'b1; rp_i <= 1'b0; rb_a <= d_addr[27:0]; rp_be <= d_be;
`endif
                end
            end
            // a main-RAM data read found the read slot busy: no fetch refill
            // may take the slot until that read has issued. The core replays
            // the load only every few cycles, in the same cycles as its fetches,
            // so without this a refill wins every time the slot frees (calico's
            // ARM7 code and data in main RAM, three fetch lines through two
            // buffers: livelock). It lapses after 32 cycles without the
            // request (an IRQ took the core elsewhere).
            if (d_req && dreg == 2'd0 && !d_we && !d_hit && (rp_v || wb_v)) begin d_blk <= 1'b1; d_blk_n <= 5'd31; end
            else if (d_req && dreg == 2'd0 && !d_we && !d_hit) d_blk <= 1'b0;   // it issues now
            else if (d_blk) begin d_blk_n <= d_blk_n - 5'd1; if (d_blk_n == 5'd0) d_blk <= 1'b0; end
            // fetch (the data side wins the read slot)
            if (i_req) begin
                if (ireg == 2'd1) ia_ok <= 1'b1;
                else if (ireg == 2'd2) ;
                else if (il_hit0 || il_hit1) begin
                    ia_ok <= 1'b1;
                    il_new <= !il_hit1;              // keep the line in use
                end else if (!rp_v && !wb_v && !(d_req && dreg == 2'd0) && !d_blk && !i_pend) begin
                    rp_v <= 1'b1; rp_i <= 1'b1; rp_a <= i_addr[27:4]; rp_k <= 2'd0;
                    il_v[il_new] <= 1'b0;            // the line being refilled
                end
            end
            // writes invalidate the fetch lines they hit
            if (wr_mon) begin
                if (il_a[0] == wr_addr[27:4]) il_v[0] <= 1'b0;
                if (il_a[1] == wr_addr[27:4]) il_v[1] <= 1'b0;
            end
        end
    end

`ifndef ALTERA_RESERVED_QIS
    // TDROP: no check in the clock a data fill of its set ends (nds_lcache: that check would compare an old tag). In every
    // simulation with TDROP, or without it by +tdchk
    logic tdchk = TDROP;
    initial if ($test$plusargs("tdchk")) tdchk = 1'b1;
    always_ff @(posedge clk) if (tdchk && !rst && inv && dt_we && inv_addr[DL+3:4] == fl_a[DL+3:4])
        $error("nds_arm7_port: a write by others is checked in the clock a data fill of its set ends (TDROP)");
`endif
`ifndef ALTERA_RESERVED_QIS
    // LDH's claim, in every simulation with LDH, or without it by +ldhchk: rb_a and rp_be (still kept there) are what the core
    // holds, from the read's issue to the answer
    logic ldhchk = LDH;
    initial begin
        if ($test$plusargs("ldhchk")) ldhchk = 1'b1;
        if (LDH && !PH0) $error("nds_arm7_port: LDH needs PH0 (arm7_ds)");
    end
    always_ff @(posedge clk) if (ldhchk && !rst && ((rp_v && !rp_i) || rb_v) && (d_addr[27:0] != rb_a || d_be != rp_be || (d_req && d_we)))
        $error("nds_arm7_port: a waiting load's address moved: %h be %b, now %h be %b we %b (LDH)", rb_a, rp_be, d_addr, d_be, d_we);
`endif
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation (+a7dbg): the port's state once nothing has been answered
    // for 200K cycles
    integer dbg_quiet = 0;
    logic   dbg_on = 1'b0, dbg_said = 1'b0;
    initial dbg_on = $test$plusargs("a7dbg");
    // +a7trace=C: the port's state every cycle for 400 cycles from cycle C
    longint dbg_cyc = 0, dbg_from = -1;
    initial if (!$value$plusargs("a7trace=%d", dbg_from)) dbg_from = -1;
    // (a checkpoint restores the saving run's settings: read them again
    // now and then, so +a7trace/+a7dbg work after --load)
    always_ff @(posedge clk) if (dbg_cyc[19:0] == 20'd0) begin
        if (!$value$plusargs("a7trace=%d", dbg_from)) dbg_from <= -1;
        dbg_on <= $test$plusargs("a7dbg");
    end
    always_ff @(posedge clk) begin
        dbg_cyc <= dbg_cyc + 1;
        if (dbg_from >= 0 && dbg_cyc >= dbg_from && dbg_cyc < dbg_from + 400)
            $display("a7t %0d: i %b %h ok %b | ia %b c %b hit %b iv %b tag %h/%h | d %b w %b %h ok %b dc %b x %b | fl %b i %b a %h k %0d bad %b kill %b | xs %b w %b done %b sf %0d | su %b %h | ck %b %h ckd %b inv %b %h | fd %b %h",
                dbg_cyc, i_req, i_addr, i_ok, ia_v, ia_c, ic_hit, iv_q, itq, ia_xa[17:IL+4], d_req, d_we, d_addr, d_ok, dc_hit, da_x,
                fl_v, fl_i, fl_a, fl_k, fl_bad, fl_kill, xs_busy, xs_w, x_done, sf_n, su_v, da_xa[17:2], cki_v, cki_a, ckd_v, inv, inv_addr, fd_v, fl_a);
    end
    always_ff @(posedge clk) begin
        dbg_quiet <= (i_ok || d_ok) ? 0 : dbg_quiet + 1;
        if (dbg_on && !dbg_said && dbg_quiet == 200000) begin
            dbg_said <= 1'b1;
            $display("a7dbg: i_req %b %h ireg %0d | d_req %b we %b %h dreg %0d | ia_v %b ia_c %b ic_hit %b iv_q %b itq %h ia_xa %h",
                     i_req, i_addr, ireg, d_req, d_we, d_addr, dreg, ia_v, ia_c, ic_hit, iv_q, itq, ia_xa);
            $display("a7dbg: da_v %b da_c %b da_w %b dc_hit %b dv_q %b dtq %h da_xa %h da_x %b | fl_v %b fl_i %b fl_a %h fl_k %0d fl_bad %b | xs_busy %b xs_w %b sf_n %0d x_done %b",
                     da_v, da_c, da_w, dc_hit, dv_q, dtq, da_xa, da_x, fl_v, fl_i, fl_a, fl_k, fl_bad, xs_busy, xs_w, sf_n, x_done);
            $display("a7dbg: slow: wb_v %b rp_v %b rp_i %b rp_a %h busy %b busy_w %b rb_v %b il_v %b",
                     wb_v, rp_v, rp_i, rp_a, busy, busy_w, rb_v, il_v);
        end
    end
`endif

    assign x_req   = xs_busy;
    assign x_burst = XB && xs_busy && !xs_w && fl_k == 2'd0;
    initial if (ER && !XB) $error("nds_arm7_port: ER needs XB (the burst's wrap in the line)");
    initial if (ERD && !ER) $error("nds_arm7_port: ERD needs ER");
    assign x_we    = xs_w;
    wire sf_push = su_v && da_xa[17:14] != 4'b0110;
    logic [39:0] sf_payload;
    logic [11:0] sf_meta;
    // Both halves keep the same registered read and old data on a collision. (u_sf and u_il in MLAB since 2026-12-20:
    // -2 M10K, +4 LABs toward the 256-block 2D OBJ texel cache; the style only, the same registered read)
`ifdef A7P_XH_MUT
    wire [1:0] sf_ra = sf_rp;                                   // (mutant: no look-ahead)
`else
    wire [1:0] sf_ra = (XH && xs_busy && x_done && xs_w) ? sf_rp + 2'd1 : sf_rp;
`endif
    gpu2d_mlab #(.W(40), .AW(2), .STYLE(SF_M10K != 0 ? "M10K" : "MLAB")) u_sf (.clk, .we(sf_push), .waddr(sf_wp),
        .wdata({da_xa[9:2], su_d}), .raddr(sf_ra), .rdata(sf_payload));
    gpu2d_mlab #(.W(12), .AW(2), .STYLE("MLAB")) u_sf_meta (.clk, .we(sf_push), .waddr(sf_wp),
`ifdef A7P_SUA_MUT
        .wdata({ia_xa[17:10], su_be}), .raddr(sf_ra), .rdata(sf_meta));   // (mutant: the fetch's address)
`else
        .wdata({da_xa[17:10], su_be}), .raddr(sf_ra), .rdata(sf_meta));
`endif
    assign sf_q = {sf_meta[11:4], sf_payload[39:32], sf_meta[3:0], sf_payload[31:0]};
    gpu2d_mlab #(.W(32), .AW(3), .STYLE(SF_M10K >= 2 ? "M10K" : "MLAB")) u_il (.clk, .we(busy && f_ack && !busy_w && rp_i), .waddr({il_new, rp_k}),
        .wdata(f_rdata), .raddr({il_hit1, i_addr[3:2]}), .rdata(il_q));
    assign x_addr  = xs_w ? sf_q[51:36] : {fl_a, fl_wi};
    assign x_be    = xs_w ? sf_q[35:32] : 4'hF;
    assign x_wdata = sf_q[31:0];

    assign f_req   = busy;
    assign f_we    = busy_w;
`ifdef A7P_LDHA_MUT
    assign f_addr  = {4'd0, busy_w ? wb_a : rp_i ? {rp_a, rp_k, 2'b00} : LDH ? {d_addr[27:2], 2'b00} : rb_a};   // (mutant: a byte's or halfword's address rounded down)
`else
    assign f_addr  = {4'd0, busy_w ? wb_a : rp_i ? {rp_a, rp_k, 2'b00} : LDH ? d_addr[27:0] : rb_a};
`endif
    // a data read goes out with the load's own byte enables (a 16-bit read
    // of a register with read side effects must stay 16 bits); fetch lines
    // read whole words
`ifdef A7P_LDHB_MUT
    assign f_be    = busy_w ? wb_be : rp_i || LDH ? 4'hF : rp_be;                       // (mutant: every load reads the whole word)
`else
    assign f_be    = busy_w ? wb_be : rp_i ? 4'hF : LDH ? d_be : rp_be;
`endif
    assign f_wdata = wb_d;

    // ---- answers
    always_comb begin
        unique case (ia_r)
            2'd1:    i_rdata = i_boot_q;
            2'd2:    i_rdata = iq;
            default: i_rdata = il_q;
        endcase
        unique case (ia_r)
            2'd1:    i_rhw = i_hs ? i_boot_q[31:16] : i_boot_q[15:0];
            2'd2:    i_rhw = iqh;
            default: i_rhw = i_hs ? il_q[31:16] : il_q[15:0];
        endcase
        unique case (da_r)
            2'd1:    d_rdata = d_boot_q;
            2'd2:    d_rdata = prot_q ? 32'hFFFF_FFFF : dq;
            default: d_rdata = rb_d;      // a data hit's word: rb_d stays until the next data read completes (>= 2 cycles after this answer; a new read issue clears rb_v first)
        endcase
    end
    assign i_ok = ia_v && (ia_r == 2'd2 ? ic_hit || (ER && ia_er) : ia_ok);
    assign d_ok = da_v && (da_r == 2'd2 ? (da_w ? da_ok : (dc_hit || (ERD && da_er)) && !da_x) : da_ok);
endmodule

// Two ports on one 40-bit RAM of four 10-bit lanes (nds_arm7_port ITD's fetch ways): port A writes, port B reads or
// writes (lane enables); a registered read. A read of a word written in the same clock is undefined (no_rw_check:
// the M10K's true dual-port mode with lanes has no old-data mode): the ITD logic never uses it (a check's ways masked,
// c2m; a lookup refused, ivr; the fetch refused in a clear's clock)
module nds_tdp40 #(
    parameter int AW = 9
) (
    input  logic          clk,
    input  logic [3:0]    a_we,
    input  logic [AW-1:0] a_addr,
    input  logic [39:0]   a_d,
    input  logic [3:0]    b_we,
    input  logic [AW-1:0] b_addr,
    input  logic [39:0]   b_d,
    output logic [39:0]   b_q
);
    (* ramstyle = "M10K, no_rw_check" *) logic [3:0][9:0] mem [0:(1<<AW)-1];
    logic [39:0] a_q;                                   // (Quartus's true dual-port template reads on both ports)
    always_ff @(posedge clk) begin
        if (a_we[0]) mem[a_addr][0] <= a_d[9:0];
        if (a_we[1]) mem[a_addr][1] <= a_d[19:10];
        if (a_we[2]) mem[a_addr][2] <= a_d[29:20];
        if (a_we[3]) mem[a_addr][3] <= a_d[39:30];
        a_q <= mem[a_addr];
    end
    always_ff @(posedge clk) begin
        if (b_we[0]) mem[b_addr][0] <= b_d[9:0];
        if (b_we[1]) mem[b_addr][1] <= b_d[19:10];
        if (b_we[2]) mem[b_addr][2] <= b_d[29:20];
        if (b_we[3]) mem[b_addr][3] <= b_d[39:30];
        b_q <= mem[b_addr];
`ifdef VERILATOR
        // (undefined on the chip: here the worst mix, the new word's spare bits with the old word's data bytes)
        if (|a_we && a_addr == b_addr) b_q <= {a_d[39:38], mem[b_addr][3][7:0], a_d[29:28], mem[b_addr][2][7:0], a_d[19:18], mem[b_addr][1][7:0], a_d[9:8], mem[b_addr][0][7:0]};
        if (|b_we) b_q <= 40'hx_xxxx_xxxx;
`endif
    end
endmodule
