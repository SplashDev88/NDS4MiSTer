// The 3D polygon store at the DS's full capacity (2,048 polygons and 6,144
// vertices per frame), kept in PSRAM, with the polygons that cover the
// current line in an on-chip pool (docs/phase2-integration.md, "3D";
// memory-replay.md, "What it means" 2). Between gpu3d_geom's records
// (po_*, so_*) and gpu3d_raster's per-line stream (ps_*).
//
// PSRAM (p_*: main-RAM word addresses through nds_mr_arb), double-buffered:
//   0x400000 + bank * 0x100000  headers, 16 bytes per polygon index (2,048)
//   0x408000 + bank * 0x100000  vertex records, 16 bytes each, in arrival order
// A header keeps its polygon's first vertex record number in bits 127:114.
// Each polygon's vertices are written as its own records (a strip's shared
// vertices again for every polygon), so a frame within the DS's limits
// (2,048 polygons, 6,144 vertices counted once) writes up to NV + 2 NP =
// 10,240 vertex records: the bank is sized for 2,048 + 10,240 = 12,288
// records (192 KiB; checked below). Before (FF4's opening, 2026-11-11) the
// record number and its address were 13 bits: record 6,144 + k wrapped onto
// header k (docs/geometry-engine.md "Store vertex records").
//
// On chip, for the bank being drawn:
//   - Y table {skip, ytop, ybot} per polygon index, written with each
//     header; after a swap geom waits (po_ready) while it is read;
//   - render order (position -> index, from the sort);
//   - arrival lists: per line, the positions whose polygon starts there, in
//     render order, built after the swap (four cycles per position);
//   - a pool of 2^SL polygon slots and 2^CL vertex chunks: the loader reads
//     each polygon once, line by line ahead of the rasterizer, into a slot
//     (its header) and a chain of chunks (its vertices);
//   - two active lists {position, slot} in render order: the polygons of
//     the last line that reach the next.
// WBLK / LBLK (core_top_ds STORE_BW, plan-next §26 option a): the writer sends a record as one 4-word block write
// (nds_psram BW, its words on p_wnext), or two as one 8-word block when they are a polygon's vertex records 2k and
// 2k+1, both queued; the loader reads a polygon's vertex records 2k and 2k+1 with one 8-word read (nds_psram B8).
// One request and one arbitration a record or two, not four word writes and four reads. Same records, same
// addresses, same beats out.
//
// For line y the fetcher merges the active list with line y's arrivals by
// position. Every one of them covers y (an arrival starts on y; an active
// polygon was kept because it reaches y). Each is sent as a header and its
// vertices, then kept for y+1 if it reaches it (y + 1 < ybot) or freed; an
// end-of-line beat follows. A polygon the pool can't hold waits until
// lines retire. A frame start drains what an unfinished frame left.
module nds_g3d_store #(
    parameter int SL = 8,               // log2 pool slots
    parameter int CL = 10,             // log2 pool vertex chunks
    // 1: the write queue is filled from geom's output words as they are written (po_w*), so geom's
    // 128-bit po_data register is not needed; 0: from po_data at the push (the first version)
    parameter bit WORDS = 1'b1,
    // 0: ps_data is the RAM data itself (the vertex lanes hold it while a vertex beat waits; cycle-identical);
    // 1: a 128-bit beat register (the first version)
    parameter bit PSREG = 1'b0,
    // WORDS: 1 puts the write queue's lanes in M10K (a registered read at wq_rp, every clock) instead of MLAB
    // (#867: the 4-entry queue took ~113 ALMs of MLAB, ~11 LABs, for 161 bits x 4); the writer reads wh only from
    // the clock after p_busy rises, which comes at least a clock after the entry's last write and after wq_rp moves
    parameter bit WQ_M10K = 1'b1,
    // WQ_M10K: 1 puts the four lanes in one M10K, a word per {lane, entry}: the writer sends one 32-bit word a
    // clock, so the block is read every clock at the word the writer sends next ({lane of wk', wq_rp'}, the
    // registers' next values): 5 -> 2 blocks (docs/phase2-integration.md "Double-pumped RAMs")
    parameter bit WQ_PACK = 1'b1,
    // WQ_PACK: log2 write-queue entries. A polygon's beats come ~17 clocks apart and a PSRAM record takes 20-40, so 4 entries
    // hold the engine ~21 clocks a beat; the M10Ks hold 16 as well as 4 (B_DRAIN empties the queue before the bank is read)
    parameter int WQ_AW = 4,
    // URG (plan-next §24 B): p_urg while the write queue holds at least 3/4 of its entries; nds_mr_arb then
    // alternates the store with the fabric instead of letting the CPUs and DMA always go first. 0: p_urg = 0
    parameter bit URG = 1'b0,
    // 1: the fetcher starts a line once the loader is on it and takes each arrival as soon as it is loaded
    // (the loader and the fetcher walk the line's arrival list in the same order), so a polygon that ends on
    // the line frees its slot and chunks for the line's later arrivals. 0: the fetcher waits until the whole
    // line's arrivals are in the pool, which then must hold every polygon that covers the line at once: a
    // line with more than 2^SL polygons or 2^CL vertices (Burnout Legends' horizon: 381 polygons and 1,363
    // vertices on line 96, mostly one-line polygons) stalled the loader and the fetcher on each other until
    // the next swap abandoned the frame (3D below that line missing). Same beats in the same order.
    parameter bit STREAM = 1'b1,
    // DROP (item 16, ds-rules "A line draws at most 2,047 polygons"): when the pool can't take a line's next arrival
    // while the fetcher waits for exactly that arrival (nothing can retire: the frame would stop until the next swap
    // abandons it), the loader drops the polygon (its position marked in u_sp) and the fetcher skips it: the frame
    // goes on without that polygon. Polygons go in render order, so the ones lost are the later ones, as the DS keeps
    // the first 2,047 of a line. 0: the stall (the frame abandoned)
    parameter bit DROP = 1'b0,
    // FF/VFIN final colors use a replicated low nibble. Store one copy of
    // each bit in the resident pool and leave the PSRAM record format alone.
    parameter bit VTX_RGB_PACK = 1'b0,
    parameter bit VTX_LANE_PACK = 1'b1, // align the packed 1024-entry pool to 10-bit M10K slices
    // VTX_FIN: a vertex record's words as gpu3d_gxfin makes them (gpu3d_gxeng LFU), the same fields elsewhere:
    //  0 {fB, B5, z[8:0], -, F16}   1 {z[23:10], y8, z[9], x9}   3 {fG, G5, -, T16}   2 {fR, R5, -, S16}
    // (f: a color is not 0, its low nibble's copies). Read back as the same 116 bits. Needs the packed lanes
    parameter bit VTX_FIN = 1'b0,
    parameter bit BUCKET_PREPEND = 1'b1, // build backward so playback needs only the bucket head
    // WBLK: the writer's records as block writes (p_n8, p_w4, p_wnext; nds_mr_arb B_BLK, nds_psram BW): a record
    // as 4 words, a polygon's vertex records 2k and 2k+1 as one 8-word block. Needs WORDS, WQ_M10K and WQ_PACK
    // (the queue read at the word sent next), else off. 0: four word writes a record, each acked and re-arbitrated
    parameter bit WBLK = 1'b0,
    // LBLK: the loader reads a polygon's vertex records 2k and 2k+1 with one 8-word read (p_n8; nds_psram B8)
    parameter bit LBLK = 1'b0,
    // HL1: the header's lanes 0-2 in one RAM (SL 9: 512 x 80 live bits, 4 M10K where three RAMs of 16, 30 and 34 took
    // 5), written once, at lane 2's beat (the header's last: words 0, 1, 3, 2), with lanes 0 and 1 held in flops from
    // their beats. The slot is the free list's next (fs_q, which holds until L_ROOM pops it) and is read only once
    // L_SLOT has published it, after every lane; 0: one RAM a lane, each written at its beat
    parameter bit HL1 = 1'b1,
    // FLINK: the free slots and chunks as two chains in the link RAMs (u_cn, u_sh3's first-chunk field), no free-list
    // RAMs (-2 M10K). A free chunk's link names the next free one, so the loader, which takes chunks from the head, finds
    // a polygon's chunks linked already; a polygon that ends goes behind the tail whole, by one write. The last entry of
    // a chain can't be taken (it has no link yet): 2^SL - 1 slots and 2^CL - 1 chunks. 0: two FIFOs (nds_g3d_fl)
    parameter bit FLINK = 1'b0,
    // ORDX: the order table's bit 10 in the links' free width: 2,048 x 11 and 2,048 x 12 take three M10K each, 2,048 x 10 and 2,048 x 13
    // two and three (-1 M10K). Both are read by position, at the same clock. The sort writes the bit through the links' port A: it reads the
    // position's link in its write's clock and writes it back with the bit in the next one (a 2,048 x 5 block has no byte enables, and a
    // frame that is still drawn when the next one is sorted, an abandoned one, ends its line on the old links). Only then does the loader
    // still run beside the sort, and it waits for those two clocks; every other frame has the same clocks. Needs BUCKET_PREPEND
    parameter bit ORDX = 1'b0
) (
    input  logic         clk,
    input  logic         rst,
    // geometry engine
    input  logic         po_valid,
    output logic         po_ready,
    input  logic         po_type,
    input  logic [127:0] po_data,
    input  logic [10:0]  po_index,
    input  logic         po_wv,          // geom writes word po_wk of the next record
    input  logic [1:0]   po_wk,
    input  logic [31:0]  po_wd,
    input  logic         so_we,
    input  logic [10:0]  so_pos,
    input  logic [10:0]  so_idx,
    input  logic         so_done,
    input  logic [11:0]  so_count,
    // rasterizer
    output logic         drawing,        // a frame is drawn from the on-chip lists (f_live): a swap's sort output must wait
    output logic         lists_bld,      // the swap's lists are being built (a frame started now would find none: nds_gpu3d SWHOLD waits)
    input  logic         frame_go,       // a frame starts (line 0 next)
    input  logic         abort,          // the raster restarts unfinished (the clock before its frame_go): this frame stops
    // diagnostics (docs/diag.md): {loader beat, loader granted, loader waiting for the PSRAM grant,
    // fetcher waiting for the loader}
    output logic [3:0]   diag_ld,
    input  logic         ps_line_req,
    input  logic [7:0]   ps_line_y,
    input  logic [8:0]   y_lim,          // the last line it may stream now (3D ring)
    output logic         ps_valid,
    input  logic         ps_ready,
    output logic [1:0]   ps_type,
    output logic [127:0] ps_data,        // a header beat's data (type 0)
    output logic [127:0] ps_vdata,       // a vertex beat's data (type 1): its own port, so no 128-bit header/vertex mux
    // PSRAM: request held until ack; a read returns 4 words (rvalid), 8 with p_n8
    output logic         p_req,
    output logic         p_we,
    output logic [22:2]  p_addr,
    output logic [31:0]  p_wdata,
    output logic         p_n8,           // LBLK: an 8-word read; WBLK: a block write (8 words, 4 with p_w4)
    output logic         p_w4,
    input  logic         p_wnext,        // WBLK: the block write's word on p_wdata is taken
    input  logic         p_ack,
    input  logic         p_rvalid,
    input  logic [31:0]  p_rdata,
    input  logic         p_wdrained,     // the record writes have reached their memory (STORE_SD; PSRAM: 1)
    output logic         p_urg           // URG: the write queue is 3/4 full (nds_mr_arb b_urg)
);
    // ================================================================ write side
    logic        wb;                     // bank geom writes
    logic [13:0] vptr;                   // vertex records written this bank: at most NV + 2 NP = 10,240 (header above)
                                         // (counted from 0x800, the records' place above the headers: the address and
                                         // the header's record number take it as it is; aa-grind 2026-12-19)
    logic        building;
    logic [146:0] wh;                    // the queue's oldest entry {byte address [22:4], record}
    localparam int QA = WORDS && WQ_M10K && WQ_PACK ? WQ_AW : 2;
    localparam bit WB = WBLK && WORDS && WQ_M10K && WQ_PACK;
    localparam int QN = QA + 1;
    logic [QA-1:0] wq_rp, wq_wp;         // WORDS: 2^QA entries, else 2 (bit 0)
    logic [QA:0] wq_n;
    logic [1:0]  wk;                     // word of the record being written
    // the PSRAM access in flight (or the last one) is the loader's; it changes only as an access starts, so it
    // also says who went last (no p_lastw copy). rst and power-up make it the loader's, as p_lastw's 0 did (p_we
    // and p_addr read it only while p_req: nds_mr_arb takes b_we, b_addr with b_req, and is reset with the store)
`ifdef STORE_LASTW_MUT
    logic        p_own_l = 1'b0;         // (mutant: the writer's after rst and power-up)
`else
    logic        p_own_l = 1'b1;
`endif
    logic        p_busy;
    assign po_ready = wq_n < QN'((1 << QA) - 2) && !building;
    assign p_urg    = URG && wq_n >= QN'(3 << (QA - 2));
    wire         po_go = po_valid && po_ready;
    wire [22:4]  h_a = {2'b10, wb, 5'd0, po_index};                        // 0x400000 + wb*0x100000 + idx*16
    wire [22:4]  v_a = {2'b10, wb, 2'b00, vptr};                               // + 0x8000 + v*16 (vptr has the 0x800)
    // the writer's word goes: at its ack (a word write), or (WB) as the block write takes it (p_wnext); the ack then
    // ends the access
    wire         w_step = p_busy && !p_own_l && (WB ? p_wnext : p_ack);
    wire         w_done = w_step && wk == 2'd3;
    // WQ_PACK: the writer's word and entry after this edge (wk, wq_rp's next values; with WORDS the registers take
    // them, so their steps are these adders, not a second incrementer each)
    wire  [1:0]  wk_n  = rst ? 2'd0 : wk + 2'(w_step);
    wire  [QA-1:0] wrp_n = rst ? '0 : wq_rp + QA'(w_done);
    logic [18:0] wq_ha;                  // the oldest entry's byte address [22:4]
    logic [31:0] wq_d;                   // ... and word wk of its record, as the writer sends it
    always_ff @(posedge clk) begin
        if (rst) begin
            wb <= 1'b0; vptr <= 14'h0800; wq_rp <= '0; wq_wp <= '0; wq_n <= '0;
        end else begin
            if (po_go) begin
                wq_wp <= WORDS ? wq_wp + QA'(1) : QA'(!wq_wp[0]);
                if (po_type) vptr <= vptr + 14'd1;
            end
            // (the step as one operand, +1, 0 or -1: one adder, not an add and a subtract)
            wq_n <= wq_n + {{QA{w_done && !po_go}}, w_done ^ po_go};
`ifdef STORE_WKRP_MUT
            if (WORDS) wq_rp <= wq_rp + QA'(w_step);   // (mutant: a step every word)
`else
            if (WORDS) wq_rp <= wrp_n;
`endif
            else if (w_done) wq_rp <= QA'(!wq_rp[0]);
`ifdef STORE_VB_MUT
            if (so_done) begin wb <= !wb; vptr <= 14'h0801; end                 // (mutant: the bias one off)
`else
            if (so_done) begin wb <= !wb; vptr <= 14'h0800; end
`endif
        end
    end

    // the write queue in MLAB, read combinationally (an M10K costs 4 blocks for
    // 2 x 147 bits, fit #314; registers 294 FFs): wh is entry wq_rp, complete
    // before the writer starts on it, and no write reaches the entry in flight.
    // WORDS: geom's words go into four 32-bit lanes of entry wq_wp as they are
    // written, the address, vptr and type with the push. Geom writes the next
    // record's words only after its last push was taken, when up to 2 entries
    // wait: hence 4 entries, so the one being filled is never one that waits
    logic [31:0] wq_lane [4];
    logic        wq_type;
    logic [13:0] wq_vptr;
    logic [22:4] wq_addr;
    generate if (WORDS) begin : g_wqw
        genvar wl;
        if (WQ_M10K && WQ_PACK) begin : g_pk
            // the lanes: word {lane, entry}; lane of word k = {k[1], k[1] ^ k[0]} (words 0, 1, 3, 2)
            logic [31:0] wq_w;
            gpu3d_ram #(.W(32), .AW(QA + 2), .STYLE("M10K")) u_wl (.clk, .we(po_wv), .waddr({po_wk, wq_wp}),
                .wdata(po_wd), .raddr({wk_n[1], wk_n[1] ^ wk_n[0], wrp_n}), .rdata(wq_w));
            gpu3d_ram #(.W(34), .AW(QA), .STYLE("M10K")) u_wa (.clk, .we(po_go), .waddr(wq_wp),
                .wdata({po_type, po_type ? v_a : h_a, vptr}), .raddr(wq_rp), .rdata({wq_type, wq_addr, wq_vptr}));
            for (wl = 0; wl < 4; wl = wl + 1) begin : g_l
                assign wq_lane[wl] = wq_w;   // (wh: only its address bits are used)
            end
            // lane 3 is word 2
            assign wq_d = (wk == 2'd2 && !wq_type) ? {wq_vptr, 6'd0, wq_w[11:0]} : wq_w;
        end else if (WQ_M10K) begin : g_m
            for (wl = 0; wl < 4; wl = wl + 1) begin : g_l
                gpu3d_ram #(.W(32), .AW(2), .STYLE("M10K")) u_wl (.clk, .we(po_wv && po_wk == 2'(wl)), .waddr(wq_wp),
                    .wdata(po_wd), .raddr(wq_rp), .rdata(wq_lane[wl]));
            end
            gpu3d_ram #(.W(34), .AW(2), .STYLE("M10K")) u_wa (.clk, .we(po_go), .waddr(wq_wp),
                .wdata({po_type, po_type ? v_a : h_a, vptr}), .raddr(wq_rp), .rdata({wq_type, wq_addr, wq_vptr}));
        end else begin : g_ml
            for (wl = 0; wl < 4; wl = wl + 1) begin : g_l
                gpu3d_lram #(.W(32), .AW(2)) u_wl (.clk, .we(po_wv && po_wk == 2'(wl)), .waddr(wq_wp), .wdata(po_wd),
                    .raddr(wq_rp), .rdata(wq_lane[wl]));
            end
            gpu3d_lram #(.W(34), .AW(2)) u_wa (.clk, .we(po_go), .waddr(wq_wp),
                .wdata({po_type, po_type ? v_a : h_a, vptr}), .raddr(wq_rp), .rdata({wq_type, wq_addr, wq_vptr}));
        end
`ifndef ALTERA_RESERVED_QIS
        // synthesis translate_off
        // WQ_M10K: the MLAB queue beside it; the writer must see the same entry on every clock it uses wh
        if (WQ_M10K) begin : g_chk
            logic [31:0] cl [4];
            logic [33:0] ca;
            for (wl = 0; wl < 4; wl = wl + 1) begin : g_l
                gpu3d_lram #(.W(32), .AW(QA)) u_cl (.clk, .we(po_wv && po_wk == 2'(wl)), .waddr(wq_wp), .wdata(po_wd),
                    .raddr(wq_rp), .rdata(cl[wl]));
            end
            gpu3d_lram #(.W(34), .AW(QA)) u_ca (.clk, .we(po_go), .waddr(wq_wp),
                .wdata({po_type, po_type ? v_a : h_a, vptr}), .raddr(wq_rp), .rdata(ca));
            wire [146:0] wh_ref = {ca[32:14], ca[33] ? cl[3] : {ca[13:0], 6'd0, cl[3][11:0]}, cl[2], cl[1], cl[0]};
            // what the writer sends: its address and word (WQ_PACK: all wh holds that is used)
            wire [31:0]  wd_ref = wh_ref[{wk[1], wk[1] ^ wk[0]}*32 +: 32];
            // WB: the address is taken at the request (before the access's first word), a word as p_wnext takes it
            logic        w_first;            // no word of this access taken yet
            logic [18:0] w_base;             // the access's first record ([22:4])
            always_ff @(posedge clk) begin
                if (!p_busy) w_first <= 1'b1;
                else if (w_step) w_first <= 1'b0;
                if (w_step && w_first) w_base <= wq_ha;
            end
            wire         chk_a = !WB || w_first, chk_d = !WB || w_step;
            always_ff @(posedge clk)
                if (!rst && p_busy && !p_own_l && (WQ_PACK ? ((chk_a && wq_ha != wh_ref[146:128]) || (chk_d && wq_d != wd_ref)) : wh != wh_ref))
                    $error("nds_g3d_store WQ_M10K: the queue's entry %0d word %0d reads %h %h, the MLAB queue %h %h", wq_rp, wk,
                           wq_ha, wq_d, wh_ref[146:128], wd_ref);
            // WB: a block's second record is the vertex record after its first (the 32 bytes the block covers)
            always_ff @(posedge clk)
                if (!rst && WB && w_step && !w_first && wk == 2'd0 && (!ca[33] || ca[32:14] != w_base + 19'd1))
                    $error("nds_g3d_store WB: a block's second record is entry %0d (type %0d, record %h), not the vertex record after %h",
                           wq_rp, ca[33], ca[32:14], w_base);
        end
        // synthesis translate_on
`endif
        assign wh = {wq_addr, wq_type ? wq_lane[3] : {wq_vptr, 6'd0, wq_lane[3][11:0]}, wq_lane[2], wq_lane[1], wq_lane[0]};
        if (!(WQ_M10K && WQ_PACK)) begin : g_wd
            assign wq_d = wh[{wk[1], wk[1] ^ wk[0]}*32 +: 32];
        end
    end else begin : g_wqr
        gpu3d_lram #(.W(147), .AW(1)) u_wq (.clk, .we(po_go), .waddr(wq_wp[0]),
            .wdata(po_type ? {v_a, po_data} : {h_a, vptr, 6'd0, po_data[107:0]}), .raddr(wq_rp[0]), .rdata(wh));
        assign wq_d = wh[{wk[1], wk[1] ^ wk[0]}*32 +: 32];
    end endgenerate
    assign wq_ha = wh[146:128];

    // WB: the vertex records left in the polygon whose header the writer sent last (its nv, header bits 80:77,
    // in the record's word 2, sent last as PSRAM word 3; engine order: a header, then its nv vertex records)
    logic [3:0]  w_vrem;
    always_ff @(posedge clk)
        if (rst || !WB) w_vrem <= 4'd0;
        else if (w_done) w_vrem <= !wq_type ? wq_d[16:13] : w_vrem - 4'(w_vrem != 4'd0);
    // WB: the oldest entry and the next go as one 8-word block: a vertex record 2k whose polygon's record 2k+1 is
    // queued behind it (the 32 bytes at record 2k). The queue's fields (wq_type, wq_vptr: its record number) are
    // read from the clock after p_busy rises, as the address; nds_mr_arb takes p_n8 / p_w4 at its grant, later
`ifdef STORE_PAIR_MUT
    wire         w_pair = WB && wq_type && w_vrem >= 4'd2 && wq_n >= (QA + 1)'(2);   // (mutant: an odd record pairs)
`else
    wire         w_pair = WB && wq_type && !wq_vptr[0] && w_vrem >= 4'd2 && wq_n >= (QA + 1)'(2);
`endif

    // Y table, render order
    logic [10:0] yt_ra, or_ra, or_q;
    logic [16:0] yt_q;
    // the header's Y bits (107, 96:89, 104:97): WORDS takes them from the words as written
    logic [6:0]  yw2;                    // word 2 bits 31:25 (header bits 95:89)
    logic [11:0] yw3;                    // word 3 bits 11:0 (header bits 107:96)
    always_ff @(posedge clk) if (po_wv) begin
        if (po_wk == 2'd2) yw2 <= po_wd[31:25];
        if (po_wk == 2'd3) yw3 <= po_wd[11:0];
    end
    wire  [107:89] yh = WORDS ? {yw3, yw2} : po_data[107:89];
    gpu3d_ram #(.W(17), .AW(11)) u_ytab (.clk, .we(po_go && !po_type), .waddr(po_index),
        .wdata({yh[107], yh[96:89], yh[104:97]}), .raddr(yt_ra), .rdata(yt_q));
    localparam bit OX  = ORDX && BUCKET_PREPEND;
    localparam int ORW = OX ? 10 : 11;
    logic [ORW-1:0] or_d;
    logic        or_x;                   // ORDX: bit 10, read with the link at the same position
    logic        so_we_q;                // ORDX: the clock after a sort write (so_pos and so_idx still hold: the sort places a polygon in several clocks)
    always_ff @(posedge clk) so_we_q <= OX && so_we && !rst;
`ifdef STORE_OX_WAIT_MUT
    wire         ox_l = 1'b0;                                        // (mutant: the loader does not wait)
`else
    wire         ox_l = OX && (so_we || so_we_q);                    // ORDX: the links' port A is the sort's: the loader waits
`endif
    assign or_q = OX ? {or_x, or_d[9:0]} : 11'(or_d);
    gpu3d_ram #(.W(ORW), .AW(11)) u_ord (.clk, .we(so_we), .waddr(so_pos), .wdata(so_idx[ORW-1:0]), .raddr(or_ra), .rdata(or_d));

    // ================================================================ arrival lists
    // bucket per line {tag, head, tail}; link per position: the next one.
    // One copy for the build and the loader, one for the fetcher.
    logic        tag;
    logic        bk_we, lk_we;
    logic [7:0]  bk_wa, bk_ra, bkf_ra;
    logic [22:0] bk_wd, bk_q, bkf_q;
    localparam int LINK_W = BUCKET_PREPEND ? 12 : 11;
    logic [10:0] lk_wa, lk_ra, lkf_ra;
    logic [LINK_W-1:0] lk_wd, lk_q, lkf_q;
    generate if (BUCKET_PREPEND) begin : g_prepend_bucket
        // The build owns port A until ready. Playback reads the same head
        // on A for the loader and on B for the fetcher.
        assign bk_q[10:0] = '0;
        assign bkf_q[10:0] = '0;
        gpu3d_tdp #(.W(12), .AW(8)) u_heads (.clk, .a_addr(bk_we ? bk_wa : bk_ra), .a_we(bk_we),
            .a_d(bk_wd[22:11]), .a_q(bk_q[22:11]), .b_addr(bkf_ra), .b_q(bkf_q[22:11]));
    end else begin : g_append_bucket
        gpu3d_ram #(.W(23), .AW(8)) u_bk (.clk, .we(bk_we), .waddr(bk_wa), .wdata(bk_wd), .raddr(bk_ra), .rdata(bk_q));
        gpu3d_ram #(.W(23), .AW(8)) u_bkf (.clk, .we(bk_we), .waddr(bk_wa), .wdata(bk_wd), .raddr(bkf_ra), .rdata(bkf_q));
    end endgenerate
    // the links in one true dual-port RAM: port A the build's writes and the loader's reads (the loader
    // waits for ready, so it never reads while the build writes; checked below), port B the fetcher
    // (ORDX: or_ra is the build's position while it writes links, else the loader's: lk_wa and lk_ra)
    localparam int LKW = OX ? 10 : LINK_W;
    wire  [10:0] lk_aa = OX ? (so_we || so_we_q ? so_pos : or_ra) : lk_we ? lk_wa : lk_ra;
    gpu3d_tdp #(.W(LKW), .AW(11)) u_lk (.clk, .a_addr(lk_aa), .a_we(lk_we), .a_d(lk_wd[LKW-1:0]), .a_q(lk_q[LKW-1:0]),
                                          .b_addr(lkf_ra), .b_q(lkf_q[LKW-1:0]));
    generate if (OX) begin : g_ordx
        // {the order's bit 10, the link's bits 11:10}: the sort's write puts the link's back, the build's the order's
        logic [2:0] x_q, xf_q;
`ifdef STORE_OX_LINK_MUT
        wire  [2:0] x_d = so_we_q ? {so_idx[10], 2'b00} : {x_q[2], lk_wd[11:10]};        // (mutant: the old link's top bits lost)
`elsif STORE_OX_ORD_MUT
        wire  [2:0] x_d = so_we_q ? {so_idx[10], x_q[1:0]} : {1'b0, lk_wd[11:10]};       // (mutant: the build loses the order's bit)
`else
        wire  [2:0] x_d = so_we_q ? {so_idx[10], x_q[1:0]} : {x_q[2], lk_wd[11:10]};
`endif
        gpu3d_tdp #(.W(3), .AW(11)) u_lkx (.clk, .a_addr(lk_aa), .a_we(lk_we || so_we_q), .a_d(x_d), .a_q(x_q), .b_addr(lkf_ra), .b_q(xf_q));
        assign or_x = x_q[2];
        assign lk_q[11:10] = x_q[1:0];
        assign lkf_q[11:10] = xf_q[1:0];
    end else begin : g_nordx
        assign or_x = 1'b0;
    end endgenerate
    // position -> slot (the loader writes it, the fetcher reads it)
    logic        sp_we;
    logic [10:0] sp_ra;
    logic [SL+DROP-1:0] sp_wd, sp_q;     // (DROP: the top bit marks a dropped position)

    logic        rb;                     // bank being drawn
    logic [11:0] rcount;
    logic        ready;                  // lists built, the bank's records in PSRAM
    assign lists_bld = building;
    typedef enum logic [2:0] { B_IDLE, B_CLR, B_DRAIN, B_ORD, B_YT, B_BK, B_LINK } bst_t;
    bst_t        bst;
    logic [10:0] bpos;   // (191..0, then rcount - 1..0: at most 2,047, as so_count <= 2,048; aa-grind: 11 bits)
    // BUCKET_PREPEND: one decrement for the walk's step and B_DRAIN's start rcount - 1 (its operand selected in B_DRAIN)
    wire  [10:0] bpos_dec = (bst == B_DRAIN ? rcount[10:0] : bpos) - 11'd1;
    wire  [10:0] bpos_nx  = BUCKET_PREPEND ? bpos_dec : bpos + 11'd1;
    wire  [7:0]  b_ytop = yt_q[15:8];
    wire         b_take = bst == B_LINK && !yt_q[16] && b_ytop < 8'd192;
    always_ff @(posedge clk) begin
        if (rst) begin
            bst <= B_IDLE; building <= 1'b0; tag <= 1'b0; ready <= 1'b0; rb <= 1'b1; rcount <= 12'd0;
        end else case (bst)
            B_IDLE: if (so_done) begin
                building <= 1'b1; ready <= 1'b0; rb <= wb; rcount <= so_count; tag <= !tag;
                bpos <= BUCKET_PREPEND ? 11'd191 : 11'd0;
                bst <= B_CLR;
            end
            // every bucket starts empty: a bucket this frame doesn't write
            // would otherwise keep a tag that matches every second frame
            B_CLR: begin
                bpos <= bpos_nx;
                if (bpos == (BUCKET_PREPEND ? 11'd0 : 11'd191)) begin bpos <= 11'd0; bst <= B_DRAIN; end
            end
            B_DRAIN: if (wq_n == '0 && !(p_busy && !p_own_l) && p_wdrained) begin
                if (rcount == 12'd0) begin building <= 1'b0; ready <= 1'b1; bst <= B_IDLE; end
                else begin
`ifdef STORE_BPOS_MUT
                    if (BUCKET_PREPEND) bpos <= rcount[10:0];                    // (mutant: the walk starts one past the end)
`else
                    if (BUCKET_PREPEND) bpos <= bpos_dec;
`endif
                    bst <= B_ORD;
                end
            end
            B_ORD: bst <= B_YT;                          // order[bpos]
            B_YT:  bst <= B_BK;                          // ytab[index]
            B_BK:  bst <= B_LINK;                        // bucket[ytop]
            default: begin                               // B_LINK: bpos joins its line
                bpos <= bpos_nx;
                if (BUCKET_PREPEND ? bpos == 11'd0 : {1'b0, bpos_nx} == rcount) begin
                    building <= 1'b0; ready <= 1'b1; bst <= B_IDLE;
                end
                else bst <= B_ORD;
            end
        endcase
    end
    always_comb begin
        bk_we = b_take; bk_wa = b_ytop;
        bk_wd = {tag, bpos[10:0], bpos[10:0]};
        if (BUCKET_PREPEND) begin
            // Prepending in descending position order preserves ascending
            // playback order. The former head is the next link if present.
            lk_we = b_take; lk_wa = bpos[10:0];
            lk_wd = LINK_W'({bk_q[22] != tag, bk_q[21:11]});
        end else begin
            lk_we = b_take && bk_q[22] == tag; lk_wa = bk_q[10:0]; lk_wd = LINK_W'(bpos[10:0]);
            if (lk_we) bk_wd = {tag, bk_q[21:11], bpos[10:0]};
        end
        if (bst == B_CLR) begin bk_we = 1'b1; bk_wa = bpos[7:0]; bk_wd = {!tag, 22'd0}; end
    end

    // ================================================================ pool
    logic          fs_pop, fs_push, fs_ok, fc_pop, fc_push, fc_ok;
    logic          fs_busy, fc_busy;     // a free list refilling after reset / a clear, or settling (DROP waits then)
    logic [SL-1:0] fs_pd, fs_q;
    logic [CL-1:0] fc_pd, fc_q;
    logic [SL:0]   fs_n;
    logic [CL:0]   fc_n;
    // The loader writes a header's and a vertex's PSRAM words straight into
    // their 32-bit lanes: header words 0-2 into the free list's next slot
    // as they arrive (it is popped once the polygon has room; the slot is
    // free until then), word 3 with the first chunk once the vertices are in.
    logic          sh_we, cn_we;
    logic [SL-1:0] sh_ra;
    logic [127:0]  sh_q;                 // header bits 106:0, first chunk in 127:128-CL
    logic [CL-1:0] ch_ra, cn_wa, cn_ra, cn_q;
    logic [115:0]  ch_q;
    // !PSREG: a beat shows from the clock after it is sent, and is the RAM data then: ch_q for a vertex,
    // whose lanes hold while it waits (the fetcher has meanwhile set the next chunk's address; they read it
    // at the clock the beat is taken, so the next beat finds it), sh_q for a header, whose slot keeps its
    // address and data until all the polygon's vertex beats are out
    logic          ch_re;
    logic [127:0]  ps_data_r;
    logic [3:0]    hl_we, vl_we;         // header, vertex lane written by this beat
    logic [1:0]    sh_hi;                // header bits 106:105 (lane 2's RAM)
    logic [33:0]   hl_wd;                // a header lane's word (lane 2: with header bits 106:105)
    // (VTX_FIN's words fit the packed lanes alone: a wrong combination stops the build)
    localparam bit VFIN_BAD = VTX_FIN && !(WORDS && VTX_LANE_PACK && VTX_RGB_PACK && CL == 10);
`ifdef ALTERA_RESERVED_QIS
    generate if (VFIN_BAD) begin : g_vfin_bad nds_g3d_store_VTX_FIN_needs_WORDS_VTX_LANE_PACK_VTX_RGB_PACK_CL_10 u_stop (); end endgenerate
`else
    initial if (VFIN_BAD) $fatal(1, "nds_g3d_store VTX_FIN: needs WORDS, VTX_LANE_PACK, VTX_RGB_PACK and CL 10");
`endif
    // (generate blocks with their own genvars: Quartus Standard rejects
    // bare module-level for loops)
    genvar hk, vk;
    generate
        if (HL1) begin : g_hl1
            logic [31:0] hl0, hl1;
            always_ff @(posedge clk) begin
`ifdef STORE_HL1_MUT
                if (hl_we[1]) hl0 <= hl_wd[31:0];        // (mutant: lane 0 takes word 1)
`else
                if (hl_we[0]) hl0 <= hl_wd[31:0];
`endif
                if (hl_we[1]) hl1 <= hl_wd[31:0];
            end
            logic [97:0] q;
            gpu3d_ram #(.W(98), .AW(SL)) u_sh (.clk, .we(hl_we[2]), .waddr(fs_q), .wdata({hl_wd, hl1, hl0}), .raddr(sh_ra),
                .rdata(q));
            assign sh_q[95:0] = q[95:0];
            assign sh_hi = q[97:96];
        end else begin : g_hl3
        for (hk = 0; hk < 3; hk = hk + 1) begin : g_hl
            // lane 2 also keeps header bits 106:105 (word 3 arrives first: the record's words 2 and 3 are
            // swapped in PSRAM), in its M10K pair's spare width, so lane 3 fits one M10K
            localparam int HW2 = hk == 2 ? 34 : 32;
            logic [33:0] q;
            gpu3d_ram #(.W(HW2), .AW(SL)) u_sh (.clk, .we(hl_we[hk]), .waddr(fs_q), .wdata(hl_wd[HW2-1:0]), .raddr(sh_ra),
                .rdata(q[HW2-1:0]));
            assign sh_q[hk*32 +: 32] = q[31:0];
            if (hk == 2) begin : g_hi
                assign sh_hi = q[33:32];
            end
        end
        end
        if (VTX_FIN && VTX_LANE_PACK && VTX_RGB_PACK && CL == 10) begin : g_vfin
            // 31 + 32 + 22 + 22 bits in the same four lanes: what a lane does not hold goes into the next beat's (1, 3, then 5 bits)
            wire  [30:0] w0  = {p_rdata[31:17], p_rdata[15:0]};
            wire  [21:0] w23 = {p_rdata[31:26], p_rdata[15:0]};
            logic [4:0]  spill;
            always_ff @(posedge clk) begin
`ifdef STORE_VFIN_MUT
                if (vl_we[0]) spill[0] <= w0[30];                            // (mutant: word 1's fragment taken from word 0's beat)
                if (vl_we[0]) spill[2:1] <= p_rdata[31:30];
                if (vl_we[3]) spill <= w23[21:17];
`else
                if (vl_we[0]) spill[0] <= w0[30];
                else if (vl_we[1]) spill[2:0] <= p_rdata[31:29];
                else if (vl_we[3]) spill <= w23[21:17];
`endif
            end
            logic [29:0] q0, q1;
            logic [19:0] q3;
            logic [26:0] q2;
            gpu3d_ram_re #(.W(30), .AW(CL)) u_word0 (.clk, .we(vl_we[0]), .waddr(vl_wa), .wdata(w0[29:0]),
                .re(ch_re), .raddr(ch_ra), .rdata(q0));
            gpu3d_ram_re #(.W(30), .AW(CL)) u_word1 (.clk, .we(vl_we[1]), .waddr(vl_wa), .wdata({p_rdata[28:0], spill[0]}),
                .re(ch_re), .raddr(ch_ra), .rdata(q1));
            gpu3d_ram_re #(.W(20), .AW(CL)) u_word3 (.clk, .we(vl_we[3]), .waddr(vl_wa), .wdata({w23[16:0], spill[2:0]}),
                .re(ch_re), .raddr(ch_ra), .rdata(q3));
            gpu3d_ram_re #(.W(27), .AW(CL)) u_word2 (.clk, .we(vl_we[2]), .waddr(vl_wa), .wdata({w23, spill}),
                .re(ch_re), .raddr(ch_ra), .rdata(q2));
            // {T, S, B9, G9, R9, F16, z24, y8, x9}
            assign ch_q = {q3[18:3], q2[20:5], q0[29:25], {4{q1[0]}}, q2[3:0], q3[19], {4{q2[4]}}, q2[25:21], {4{q2[26]}},
                           q0[15:0], q3[2:0], q1[29:19], q1[10], q0[24:16], q1[18:11], q1[9:1]};
        end else if (VTX_LANE_PACK && VTX_RGB_PACK && CL == 10) begin : g_vpack
            wire [28:0] red = {p_rdata[31:29], p_rdata[25:0]};
            wire [25:0] green_blue = {p_rdata[31:15], p_rdata[11:6], p_rdata[2:0]};
            logic [1:0] spill;
            // PSRAM returns words 0, 1, 3, 2. Carry the fragment that
            // straddles a physical slice into the next beat of the same chunk.
            always_ff @(posedge clk) begin
                if (vl_we[0]) spill <= p_rdata[31:30];
                else if (vl_we[1]) spill[0] <= red[28];
                else if (vl_we[3]) spill[0] <= p_rdata[19];
            end
            logic [106:0] q;
            gpu3d_ram_re #(.W(30), .AW(CL)) u_word0 (.clk, .we(vl_we[0]), .waddr(vl_wa),
                .wdata(p_rdata[29:0]), .re(ch_re), .raddr(ch_ra), .rdata(q[29:0]));
            gpu3d_ram_re #(.W(30), .AW(CL)) u_word1 (.clk, .we(vl_we[1]), .waddr(vl_wa),
                .wdata({red[27:0], spill}), .re(ch_re), .raddr(ch_ra), .rdata(q[59:30]));
            gpu3d_ram_re #(.W(20), .AW(CL)) u_word3 (.clk, .we(vl_we[3]), .waddr(vl_wa),
                .wdata({p_rdata[18:0], spill[0]}), .re(ch_re), .raddr(ch_ra), .rdata(q[79:60]));
            gpu3d_ram_re #(.W(27), .AW(CL)) u_word2 (.clk, .we(vl_we[2]), .waddr(vl_wa),
                .wdata({green_blue, spill[0]}), .re(ch_re), .raddr(ch_ra), .rdata(q[106:80]));
            assign ch_q[31:0]   = q[31:0];
            assign ch_q[63:32]  = {q[60:58], {3{q[57]}}, q[57:32]};
            assign ch_q[95:64]  = {q[106:90], {3{q[89]}}, q[89:84], {3{q[83]}}, q[83:81]};
            assign ch_q[115:96] = q[80:61];
        end else begin : g_original_vtx
            for (vk = 0; vk < 4; vk = vk + 1) begin : g_vl
                if (VTX_RGB_PACK && vk == 1) begin : g_red
                    logic [28:0] q;
                    // Red [65:57] straddles words 1 and 2. Its low nibble
                    // lives in word 1 [28:25].
                    gpu3d_ram_re #(.W(29), .AW(CL)) u_ch (.clk, .we(vl_we[vk]), .waddr(vl_wa),
                        .wdata({p_rdata[31:29], p_rdata[25:0]}), .re(ch_re), .raddr(ch_ra), .rdata(q));
                    assign ch_q[63:32] = {q[28:26], {3{q[25]}}, q[25:0]};
                end else if (VTX_RGB_PACK && vk == 2) begin : g_green_blue
                    logic [25:0] q;
                    // Word 2 holds green's [5:2] and blue's [14:11] low nibbles.
                    gpu3d_ram_re #(.W(26), .AW(CL)) u_ch (.clk, .we(vl_we[vk]), .waddr(vl_wa),
                        .wdata({p_rdata[31:15], p_rdata[11:6], p_rdata[2:0]}),
                        .re(ch_re), .raddr(ch_ra), .rdata(q));
                    assign ch_q[95:64] = {q[25:9], {3{q[8]}}, q[8:3], {3{q[2]}}, q[2:0]};
                end else begin : g_raw
                    localparam int LW = vk == 3 ? 20 : 32;
                    gpu3d_ram_re #(.W(LW), .AW(CL)) u_ch (.clk, .we(vl_we[vk]), .waddr(vl_wa),
                        .wdata(p_rdata[LW-1:0]), .re(ch_re), .raddr(ch_ra), .rdata(ch_q[vk*32 +: LW]));
                end
            end
        end
    endgenerate
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (!rst && VTX_RGB_PACK && !VTX_FIN) begin
        if (vl_we[1] && p_rdata[28:25] != {4{p_rdata[25]}})
            $error("nds_g3d_store: red vertex fill nibble differs");
        if (vl_we[2] && (p_rdata[5:2] != {4{p_rdata[2]}} || p_rdata[14:11] != {4{p_rdata[11]}}))
            $error("nds_g3d_store: green or blue vertex fill nibble differs");
    end
    always_ff @(posedge clk) if (!rst && VTX_FIN && (vl_we[0] || vl_we[2] || vl_we[3]) && p_rdata[31] != |p_rdata[30:26])
        $error("nds_g3d_store: a vertex color's fill bit differs");
`endif
    logic [CL+8:0] sh3_q;
    assign sh_q[127:96] = {sh3_q[CL+8:9], {(21-CL){1'b0}}, sh_hi, sh3_q[8:0]};
    logic          f_live, f_dead, f_clr, f_clr_go;    // an abandoned frame (below, with lgo)
    logic          l_drop;            // DROP: the loader drops the arrival it can't place (the fetcher waits for it)
    logic          f_drop;            // DROP: the fetcher's position is a dropped one
    assign drawing = f_live;
    generate if (!FLINK) begin : g_fifo
    nds_g3d_fl #(.W(SL)) u_fs (.clk, .rst, .clr(f_clr_go), .pop(fs_pop), .push(fs_push), .pd(fs_pd), .q(fs_q), .ok(fs_ok), .n(fs_n), .busy(fs_busy));
    nds_g3d_fl #(.W(CL)) u_fc (.clk, .rst, .clr(f_clr_go), .pop(fc_pop), .push(fc_push), .pd(fc_pd), .q(fc_q), .ok(fc_ok), .n(fc_n), .busy(fc_busy));
    end endgenerate
    // FLINK: the chains' heads and tails, the free chunks' count (the tail's too), and the refill after a reset or clear,
    // which counts the tails up from 0 as it links each entry to the next and leaves them at the last one
    logic [CL-1:0] c_head, c_tail;
    logic [SL-1:0] s_head, s_tail;
    logic [CL:0]   c_n;
    logic          fl_init;
    logic [SL-1:0] fl_slot;              // the polygon's slot (f_slot, declared with the fetcher)
    logic          fl_adv;               // the fetcher is in F_ADV: port A of both link RAMs is the tail's
    logic          fl_free;              // ... and gives the polygon's slot and chunks back

    // ================================================================ loader
    typedef enum logic [3:0] { L_IDLE, L_LINE, L_LINE2, L_POS, L_POS2, L_HREQ, L_HDAT, L_ROOM,
                               L_VREQ, L_VDAT, L_SLOT, L_LINK, L_DONE } lst_t;
    lst_t          lst;
    logic [8:0]    ly;                   // line whose arrivals load next; 192 = all loaded
    logic          lgo;                  // this bank's loading has started
    // the loader started on this bank while no frame was drawing, and no frame has started since: when the
    // next swap comes first (nds_gpu3d SWPC: a late sort, then the next VBlank's), its slots and chunks come back
    // at that swap as for an abandoned frame (else the next frame found the pool full and drew nothing)
    logic          l_undrawn;
    // A bank is drawn once per frame until the next swap (a game at 30 fps shows it twice), and every
    // frame frees the slots and chunks it drew: the loader loads it again for each frame after the
    // first (l_re, from frame_go until it restarts; the fetcher waits). Without this the second frame
    // drew from freed slots and freed them again: slots twice in the free list, later given to two
    // polygons (KH 833, NSMB 927: a polygon above its line)
    logic          l_drawn, l_re;
    // A frame the raster has not finished when the next swap starts (the sort writes the order, the
    // loader restarts on the new bank) is abandoned: its remaining lines go out empty (f_dead), and at
    // the swap its slots and chunks come back by starting both free lists again once the fetcher is
    // idle (f_clr; the loader waits). Before, the old frame's lines took the new bank's lists and
    // waited on its loader: HG crawled one line every two frames once a frame was late
    // (f_live, f_dead, f_clr, f_clr_go: declared with the pool)
    always_ff @(posedge clk) begin
        if (rst || so_done) begin l_drawn <= 1'b0; l_re <= 1'b0; end
        else begin
            if (frame_go) begin l_drawn <= 1'b1; if (l_drawn) l_re <= 1'b1; end
            if (l_re && (lst == L_IDLE || lst == L_LINE || lst == L_DONE)) l_re <= 1'b0;
        end
    end
    logic [10:0]   lpos, ltail, lidx;
    logic [10:0]   lh3;                  // header bits 106:96
    logic [3:0]    lnv, lk;
    // the pool has the polygon's lnv (< 16) chunks free: fc_n's bits above the low four, or those against lnv
    // (a 4-bit compare, not a CL+1-bit one)
`ifdef STORE_ROOM_MUT
    wire           fc_room = (fc_n >> 4) != '0 || 4'(fc_n) > lnv;    // (mutant: one chunk short)
`else
`ifdef STORE_FLROOM_MUT
    wire           fc_room = FLINK ? ((c_n >> 4) != '0 || 4'(c_n) >= lnv) && !fl_free : (fc_n >> 4) != '0 || 4'(fc_n) >= lnv;   // (mutant: the tail taken too)
`elsif STORE_FLBOTH_MUT
    wire           fc_room = FLINK ? (c_n >> 4) != '0 || 4'(c_n) > lnv : (fc_n >> 4) != '0 || 4'(fc_n) >= lnv;   // (mutant: room taken in a clock that returns some)
`else
    wire           fc_room = FLINK ? ((c_n >> 4) != '0 || 4'(c_n) > lnv) && !fl_free : (fc_n >> 4) != '0 || 4'(fc_n) >= lnv;
`endif
`endif
    logic [13:0]   lv;
    logic [1:0]    lw;
    // beat lw brings word lw_w: a record's words 2 and 3 are swapped in PSRAM (p_wdata below)
    wire  [1:0]    lw_w = {lw[1], lw[1] ^ lw[0]};
    logic [SL-1:0] lslot;
    logic [CL-1:0] lc_first, lc_prev;
    // The enables are set as the loader enters L_LINK. The position, slot
    // and header hold until the enabled edge, when L_LINK can advance.
    assign sp_wd = DROP && !sh_we ? (SL + DROP)'(1) << SL : (SL + DROP)'(FLINK ? s_head : lslot);
    gpu3d_ram #(.W(SL + DROP), .AW(11)) u_sp (.clk, .we(sp_we), .waddr(lpos), .wdata(sp_wd), .raddr(sp_ra), .rdata(sp_q));
    // The remaining header bits ride in lane 2.
    logic [CL+8:0] s_link;               // FLINK: the head slot's word (its link in the first-chunk field)
    logic [CL-1:0] c_link;               // FLINK: the head chunk's link
    wire  [CL-1:0] c_tnx = c_tail + 1'b1;
    generate if (FLINK) begin : g_sh3l
        // port A: the fetcher's header read, or the tail's link; port B: the head's link, or the loaded header
        gpu3d_tdpw #(.W(CL + 9), .AW(SL)) u_sh3 (.clk, .a_addr(fl_init || fl_adv ? s_tail : sh_ra), .a_we(fl_init || fl_free),
            .a_d({fl_init ? c_tnx : CL'(fl_slot), 9'd0}), .a_q(sh3_q), .b_addr(s_head), .b_we(sh_we), .b_d({lc_first, lh3[8:0]}), .b_q(s_link));
    end else begin : g_sh3
        gpu3d_ram #(.W(CL + 9), .AW(SL)) u_sh3 (.clk, .we(sh_we), .waddr(lslot), .wdata({lc_first, lh3[8:0]}), .raddr(sh_ra), .rdata(sh3_q));
        assign s_link = '0;
    end endgenerate
    // the chunk links: cn_we writes the previous chunk's entry (cn_wa) the clock after the beat that took the new
    // chunk, which lc_prev holds by then (taken at the same edge as cn_wa), so the data needs no copy register
`ifdef STORE_FLREF_MUT
    wire           fl_cwe = fl_init && c_tail != CL'((1 << CL) - 2) || fl_free;    // (mutant: the refill one link short)
`else
    wire           fl_cwe = fl_init || fl_free;
`endif
    generate if (FLINK) begin : g_cnl
        // port A: the fetcher's walk, or the tail's link to a returned polygon's first chunk; port B: the head's link
        gpu3d_tdp #(.W(CL), .AW(CL)) u_cn (.clk, .a_addr(fl_init || fl_adv ? c_tail : cn_ra), .a_we(fl_cwe),
            .a_d(fl_init ? c_tnx : sh_q[127:128-CL]), .a_q(cn_q), .b_addr(c_head), .b_q(c_link));
    end else begin : g_cn
`ifdef STORE_CNWD_MUT
    gpu3d_ram #(.W(CL),  .AW(CL)) u_cn (.clk, .we(cn_we), .waddr(cn_wa), .wdata(lc_prev ^ CL'(1)), .raddr(cn_ra), .rdata(cn_q));   // (mutant: the neighbouring chunk linked)
`else
    gpu3d_ram #(.W(CL),  .AW(CL)) u_cn (.clk, .we(cn_we), .waddr(cn_wa), .wdata(lc_prev), .raddr(cn_ra), .rdata(cn_q));
`endif
        assign c_link = '0;
    end endgenerate
    logic          l_req;
    logic [22:2]   l_addr;
    // LBLK: the read is two vertex records (l_n8), the second is next (l_sec); the chunk this record's words go to
    // (l_cur: set from the free list's next chunk before the record's first word, which pops it, since the list
    // shows its next one only two clocks after a pop and an 8-word read's words come a clock apart)
    logic          l_n8, l_sec;
    logic [CL-1:0] l_cur;
    wire  [CL-1:0] vl_wa = FLINK ? c_head : LBLK ? l_cur : fc_q;
    wire           l_ack = p_busy && p_own_l && p_ack;
    wire           l_beat = p_rvalid;    // the loader is the only reader
    assign hl_wd = {lh3[10:9], p_rdata};
    always_comb begin
        hl_we = '0; vl_we = '0;
        if (l_beat && lst == L_HDAT && lw_w != 2'd3) hl_we[lw_w] = 1'b1;
        if (l_beat && lst == L_VDAT) vl_we[lw_w] = 1'b1;
    end
    always_ff @(posedge clk) begin
        sh_we <= 1'b0; cn_we <= 1'b0; sp_we <= 1'b0;
        if (rst || so_done) begin
            lst <= L_IDLE; ly <= 9'd192; l_req <= 1'b0; lgo <= 1'b0; l_n8 <= 1'b0; l_sec <= 1'b0;
        end else if (l_re && (lst == L_IDLE || lst == L_LINE || lst == L_DONE)) begin
            // the bank is drawn again (no swap since its last frame): load it again from line 0, at a
            // state that holds no slot or chunk
            lst <= L_IDLE; ly <= 9'd192; lgo <= 1'b0;
        end else case (lst)
            L_IDLE: if (ready && !lgo && !f_clr) begin lgo <= 1'b1; ly <= 9'd0; lst <= L_LINE; end
            L_LINE: lst <= L_LINE2;                                  // bucket[ly]
            L_LINE2: if (bk_q[22] == tag) begin lpos <= bk_q[21:11]; ltail <= bk_q[10:0]; lst <= L_POS; end
                     else lst <= L_DONE;
            L_POS:  if (!ox_l) lst <= L_POS2;                        // order[lpos]
            L_POS2: begin lidx <= or_q; lst <= L_HREQ; end
            // the header's words go to the next free slot, so one must be there
            L_HREQ: if (fs_ok) begin l_req <= 1'b1; l_addr <= {2'b10, rb, 5'd0, lidx, 2'b00}; lw <= 2'd0; l_n8 <= 1'b0; lst <= L_HDAT; end
                    else if (l_drop) begin sp_we <= 1'b1; lst <= L_LINK; end
            L_HDAT: begin
                if (l_ack) l_req <= 1'b0;
                if (l_beat) begin
                    lw <= lw + 2'd1;
                    if (lw_w == 2'd3) begin lv <= p_rdata[31:18]; lh3 <= p_rdata[10:0]; end
                    if (lw_w == 2'd2) begin lnv <= p_rdata[16:13]; lst <= L_ROOM; end   // header bits 80:77
                end
            end
            L_ROOM: begin
                lk <= 4'd0;
                if (fs_ok && fc_room) begin lslot <= fs_q; lst <= L_VREQ; end
                else if (l_drop) begin sp_we <= 1'b1; lst <= L_LINK; end
            end
            L_VREQ: if (fc_ok) begin
                l_req <= 1'b1; l_addr <= {2'b10, rb, 2'b00, lv, 2'b00}; lw <= 2'd0;   // (lv: the header's biased number)
                // LBLK: records lv (even) and lv + 1, both this polygon's, as one 8-word read
`ifdef STORE_LPAIR_MUT
                l_n8 <= LBLK && !lv[0] && lk < lnv;                  // (mutant: the polygon's last record pairs too)
`else
                l_n8 <= LBLK && !lv[0] && lk + 4'd1 < lnv;
`endif
                l_sec <= 1'b0; l_cur <= fc_q;
                lst <= L_VDAT;
            end
            L_VDAT: begin
                if (l_ack) l_req <= 1'b0;
                if (l_beat) begin
                    lw <= lw + 2'd1;
                    if (lw == 2'd3) begin
                        if (lk == 4'd0) lc_first <= vl_wa;
                        else begin cn_we <= 1'b1; cn_wa <= lc_prev; end
                        lc_prev <= vl_wa;
                        lk <= lk + 4'd1; lv <= lv + 14'd1;
                        // LBLK: the read's second record follows, into the free list's next chunk (popped at this
                        // record's first word, three or more clocks ago)
                        l_sec <= l_n8 && !l_sec; l_cur <= fc_q;
                        lst <= l_n8 && !l_sec ? L_VDAT : lk + 4'd1 == lnv ? L_SLOT : L_VREQ;
                    end
                end
            end
            L_SLOT: if (!ox_l) begin
                sh_we <= 1'b1;
                sp_we <= 1'b1;
                lst <= L_LINK;                                       // link[lpos]
            end
            L_LINK: if (BUCKET_PREPEND ? lk_q[LINK_W-1] : lpos == ltail) lst <= L_DONE;
                    else begin lpos <= lk_q[10:0]; lst <= L_POS; end
            default: begin                                           // L_DONE
                if (ly == 9'd191) begin ly <= 9'd192; lst <= L_IDLE; end
                else begin ly <= ly + 9'd1; lst <= L_LINE; end
            end
        endcase
    end
    always_ff @(posedge clk)
        l_undrawn <= !rst && !so_done && !frame_go &&
                     (l_undrawn || (lst == L_IDLE && ready && !lgo && !f_clr && !l_re && !f_live));
    assign fs_pop = lst == L_ROOM && fs_ok && fc_room;
    // (LBLK: at the record's first word, which takes the chunk l_cur holds)
`ifdef STORE_LPOP_MUT
    assign fc_pop = lst == L_VDAT && l_beat && lw == 2'd3;   // (mutant: at the record's last word, as without LBLK)
`else
    assign fc_pop = lst == L_VDAT && l_beat && lw == (LBLK ? 2'd0 : 2'd3);
`endif
    // the loader's lines are loaded once it has passed them (or all are)
    wire           l_through = lgo && lst == L_IDLE;

    // ================================================================ PSRAM port
    // the writer first; one access at a time
    always_ff @(posedge clk) begin
        wk <= wk_n;                      // (0 at rst, a step at each of the writer's acks)
`ifdef STORE_LASTW_MUT
        if (rst) begin p_busy <= 1'b0; p_own_l <= 1'b0; end
`else
        if (rst) begin p_busy <= 1'b0; p_own_l <= 1'b1; end
`endif
        else if (!p_busy) begin
            if (wq_n != '0 && !(l_req && !p_own_l)) begin p_busy <= 1'b1; p_own_l <= 1'b0; end
            else if (l_req) begin p_busy <= 1'b1; p_own_l <= 1'b1; end
        end else if (p_ack) begin
            if (!p_own_l) begin
                if (WB || wk == 2'd3) p_busy <= 1'b0;       // (WB: the block's ack comes after its last word)
            end else p_busy <= 1'b0;
        end
    end
    assign p_req   = p_busy;
    assign p_we    = !p_own_l;
    assign p_addr  = p_own_l ? l_addr : {wq_ha, wk};
    assign p_wdata = wq_d;               // words 0, 1, 3, 2 (the loader needs word 3 first)
    assign p_n8    = p_own_l ? l_n8 : WB;
    assign p_w4    = WB && !p_own_l && !w_pair;

    // ================================================================ fetcher
    typedef enum logic [3:0] { F_IDLE, F_WAIT, F_HEADS, F_HEADS2, F_PICK, F_SP, F_SH, F_HDR,
                               F_VRD, F_VOUT, F_ADV, F_ADV2, F_END } fst_t;
    fst_t          fst;
    logic [7:0]    fy;
    assign diag_ld = {l_beat, l_ack, l_req && !l_ack, fst == F_WAIT && {1'b0, fy} <= y_lim};
    assign f_clr_go = f_clr && fst == F_IDLE && lst == L_IDLE;   // the loader holds no slot or chunk
    logic          fquiet;               // draining a frame's leftovers: nothing sent
    logic          fa;                   // the active list read this line
    logic [SL:0]   fa_n, fb_n, fa_i;
    logic          al_we;
    logic [SL:0]   al_wa, al_ra;
    logic [10+SL:0] al_q;                // {position, slot}
    logic          ha_v, hr_v;           // heads valid: active list, arrivals
    logic [10:0]   hr_p, hr_t;           // arrival head and the line's last arrival
    logic          f_arr;
    logic [10:0]   f_pos;
    logic [SL-1:0] f_slot;
    // the kept polygon's {position, slot} straight from f_pos / f_slot: F_ADV sets al_we and changes neither, and
    // the clock after it (F_PICK or F_ADV2, where the write happens) still holds them, so no copy register
`ifdef STORE_ALWD_MUT
    gpu3d_ram #(.W(11 + SL), .AW(SL + 1)) u_al (.clk, .we(al_we), .waddr(al_wa), .wdata({f_pos, f_slot ^ SL'(1)}),
        .raddr(al_ra), .rdata(al_q));                                  // (mutant: the neighbouring slot kept)
`else
    gpu3d_ram #(.W(11 + SL), .AW(SL + 1)) u_al (.clk, .we(al_we), .waddr(al_wa), .wdata({f_pos, f_slot}),
        .raddr(al_ra), .rdata(al_q));
`endif
    logic [3:0]    f_k;
    logic [CL-1:0] f_c;
    logic          f_keep;
    // STREAM: l_av counts the arrivals of line ly in the pool that the fetcher has not taken: +1 at L_LINK
    // (the edge where sp[lpos] and the slot's lane 3 are written), -1 when the fetcher takes one of line
    // ly; 0 from L_DONE (ly moves on) and L_IDLE. The line's next arrival is in the pool when the loader
    // has passed the line or l_av is not 0.
    logic [SL:0]   l_av;   // (at most 2^SL + 1 = 513: untaken arrivals hold pool slots, and a drop needs l_av 0)
    wire           f_lyeq = ly == {1'b0, fy};
    wire           f_got = l_through || (lgo && (ly > {1'b0, fy} || (f_lyeq && l_av != '0)));
    logic          rq_v;                 // a line asked for, not yet started
    logic [7:0]    rq_y;
    wire           out_free = !ps_valid || ps_ready;
    always_ff @(posedge clk) begin
        if (rst) begin f_live <= 1'b0; f_dead <= 1'b0; f_clr <= 1'b0; end
        else begin
            if (frame_go) begin f_live <= 1'b1; f_dead <= 1'b0; end
            else if (fst == F_END && !fquiet && out_free && fy == 8'd191) f_live <= 1'b0;
            if ((so_we || so_done) && f_live && !frame_go) begin f_live <= 1'b0; f_dead <= 1'b1; end
            if (so_done && (f_dead || f_live || l_undrawn)) f_clr <= 1'b1;
            else if (f_clr_go) f_clr <= 1'b0;
            // the raster restarts on a frame the store still draws (the DS starts every frame at line 215):
            // its slots and chunks come back as for an abandoned frame, once the loader is back at a state that
            // holds none (the next frame_go redraws the same bank: l_re). An abandoned frame (f_dead) already
            // has its clear from so_done, and the loader may hold the next bank's slots by now
            if (abort && f_live && !so_done) begin f_live <= 1'b0; f_clr <= 1'b1; end
        end
    end
`ifndef ALTERA_RESERVED_QIS
    // y_lim is asked about lines 0-191 only (nds_g3d_ring with LEAD >= 192 gives the written lines' limit alone)
    always_ff @(posedge clk) if (!rst && fst == F_WAIT && fy > 8'd191) $error("nds_g3d_store: line %0d waits on y_lim", fy);
    int ab_n = 0;           // abandoned frames (the first ones are logged)
    always_ff @(posedge clk)
        if (!rst && (so_we || so_done) && f_live && !frame_go) begin
            ab_n <= ab_n + 1;
            if (ab_n < 20) $display("g3d store: frame abandoned at the next swap (line %0d, %0d so far)", fy, ab_n + 1);
        end
    always_ff @(posedge clk)
        if (!rst && abort && (f_live || f_dead))
            $display("g3d store: frame aborted by the raster's restart (line %0d, %s)", fy, f_live ? "drawing" : "abandoned");
`endif
    wire  [10:0]   ha_p = al_q[10+SL:SL];
    wire  [SL-1:0] ha_s = al_q[SL-1:0];
    wire           f_take = fst == F_PICK && (ha_v || hr_v) && !(ha_v && (!hr_v || ha_p < hr_p)) && f_got;
    // DROP: the fetcher waits for the loader's line's next arrival (nothing of it in the pool to take) while the loader
    // waits for room for that arrival (L_HREQ, L_ROOM below): nothing can move until the next swap
    // (a free list still refilling after a clear, f_clr_go, is not a full pool: the loader waits for it. Without this,
    // after a raster restart the next frame's first arrivals were dropped while the lists refilled, 2^SL / 2^CL clocks)
    assign l_drop = DROP && fst == F_PICK && hr_v && !(ha_v && ha_p < hr_p) && !f_got && f_lyeq && lgo && !fs_busy && !fc_busy && !ox_l;
`ifndef ALTERA_RESERVED_QIS
    int dr_n = 0;            // DROP: polygons dropped (the first ones are logged)
    always_ff @(posedge clk)
        if (!rst && l_drop && ((lst == L_HREQ && !fs_ok) || (lst == L_ROOM && !(fs_ok && fc_room)))) begin
            dr_n <= dr_n + 1;
            if (dr_n < 20 || dr_n % 1000 == 0) $display("g3d store: DROP position %0d on line %0d (%0d so far)", lpos, ly, dr_n + 1);
        end
`endif
    always_ff @(posedge clk)
        if (rst || so_done || lst == L_IDLE || lst == L_DONE || !STREAM) l_av <= '0;
`ifdef STORE_CNT_MUT
        else l_av <= l_av + {{SL{f_take && f_lyeq}}, (f_take && f_lyeq) ^ (lst == L_LINK)};   // (mutant: both count -2)
`else
        else l_av <= l_av + {{SL{f_take && f_lyeq && lst != L_LINK}}, (f_take && f_lyeq) ^ (lst == L_LINK)};
`endif
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && STREAM && 32'(l_av) > (1 << SL) + 1) $error("nds_g3d_store: l_av %0d past 2^SL + 1", l_av);
    always_ff @(posedge clk) if (!rst && so_done && so_count > 12'd2048) $error("nds_g3d_store: %0d polygons (bpos is 11 bits)", so_count);
`endif
    always_comb begin
        // read addresses
        yt_ra  = or_q;
        // the build reads order[bpos] in B_ORD and needs it on the port
        // until B_BK, where it addresses the Y-table read that B_LINK uses
        // (the loader, the other user, never runs while the lists build)
        or_ra  = (bst == B_ORD || bst == B_YT || bst == B_BK || bst == B_LINK) ? bpos[10:0] : lpos;
        bk_ra  = (bst == B_BK || bst == B_LINK) ? b_ytop : ly[7:0];
        lk_ra  = lpos;
        bkf_ra = fy;
        lkf_ra = hr_p;
        sp_ra  = hr_p;
        sh_ra  = f_slot;
        ch_ra  = f_c;
        cn_ra  = f_c;
        al_ra  = {fa, fa_i[SL-1:0]};
    end
    assign fs_push = fst == F_ADV && !f_keep && !(DROP && f_drop);
    // FLINK: in F_ADV f_c is still the polygon's last chunk (F_VOUT holds it), and sh_q its header (the vertex count, the
    // first chunk): the tails' links name its slot and first chunk, and the tails move to its slot and last chunk
    assign fl_adv  = fst == F_ADV;
    assign fl_slot = f_slot;
    assign fl_free = FLINK && fs_push;
    generate if (FLINK) begin : g_chain
        assign fs_q = s_head;  assign fs_ok = !fl_init && s_head != s_tail;  assign fs_busy = fl_init;
        assign fc_q = c_head;  assign fc_ok = 1'b1;                          assign fc_busy = fl_init;
        assign fc_n = c_n;
        always_ff @(posedge clk) begin
            if (rst || f_clr_go) begin
                fl_init <= 1'b1; c_head <= '0; c_tail <= '0; s_head <= '0; s_tail <= '0; c_n <= '0;
            end else if (fl_init) begin
                if (&c_tail) begin fl_init <= 1'b0; c_n <= {1'b1, {CL{1'b0}}}; end
                else begin c_tail <= c_tnx; s_tail <= c_tnx[SL-1:0]; end
            end else begin
                // a chunk is full: the next one is the head's link, read since the head moved four or more clocks ago
                if (lst == L_VDAT && l_beat && lw == 2'd3) c_head <= c_link;
                if (sh_we) s_head <= s_link[9 +: SL];
                if (fl_free) begin
                    s_tail <= f_slot;
`ifdef STORE_FLTAIL_MUT
                    c_tail <= sh_q[127:128-CL];                               // (mutant: the tail at the first chunk)
`else
                    c_tail <= f_c;
`endif
                end
                // (the loader takes no room in a clock that returns some: fc_room)
`ifdef STORE_FLCNT_MUT
                if (fl_free || fs_pop) c_n <= fl_free ? c_n + (CL + 1)'(sh_q[79:77]) : c_n - (CL + 1)'(lnv);   // (mutant: the count's top bit lost)
`else
                if (fl_free || fs_pop) c_n <= fl_free ? c_n + (CL + 1)'(sh_q[80:77]) : c_n - (CL + 1)'(lnv);
`endif
            end
        end
`ifndef ALTERA_RESERVED_QIS
        // every slot and chunk is free or a polygon's, never both: taken as it is filled, returned along its links
        logic [(1<<SL)-1:0] ck_s; logic [(1<<CL)-1:0] ck_c;
        assign fs_n = (SL + 1)'((1 << SL) - $countones(ck_s));
        always_ff @(posedge clk) begin
            if (rst || fl_init) begin ck_s <= '0; ck_c <= '0; end
            else begin
                if (sh_we) begin if (ck_s[s_head]) $error("nds_g3d_store FLINK: slot %0d taken twice", s_head); ck_s[s_head] <= 1'b1; end
                if (lst == L_VDAT && l_beat && lw == 2'd3) begin
                    if (ck_c[c_head]) $error("nds_g3d_store FLINK: chunk %0d taken twice", c_head);
                    ck_c[c_head] <= 1'b1;
                end
                if (fl_free) begin
                    logic [CL-1:0] c; c = sh_q[127:128-CL];
                    if (!ck_s[f_slot]) $error("nds_g3d_store FLINK: slot %0d returned twice", f_slot);
                    ck_s[f_slot] <= 1'b0;
                    for (int k = 0; k < int'(sh_q[80:77]); k++) begin
                        if (!ck_c[c]) $error("nds_g3d_store FLINK: chunk %0d returned twice", c);
                        ck_c[c] <= 1'b0;
                        if (k == int'(sh_q[80:77]) - 1 && c != f_c) $error("nds_g3d_store FLINK: last chunk %0d, the walk's %0d", c, f_c);
                        c = g_cnl.u_cn.mem[c];
                    end
                end
            end
            if (!rst && !fl_init && !f_clr && lst == L_IDLE && int'(c_n) != (1 << CL) - $countones(ck_c))
                $error("nds_g3d_store FLINK: %0d chunks counted free, %0d are", c_n, (1 << CL) - $countones(ck_c));
            if (!rst && fl_init && fl_adv) $error("nds_g3d_store FLINK: a polygon ends during the refill");
        end
`else
        assign fs_n = '0;
`endif
    end endgenerate
    assign fs_pd   = f_slot;
    assign fc_push = fst == F_VOUT && (out_free || fquiet) && !f_keep;
    assign ch_re   = PSREG || !(ps_valid && !ps_ready && ps_type == 2'd1);
    // the raster takes a header's fields from ps_data on type 0 beats and a vertex's from ps_vdata on type 1 beats
    // (gpu3d_front), so each port carries its own lanes: no mux between them (docs/g3d-storage-map.md, store trims)
    assign ps_data  = PSREG ? ps_data_r : {21'd0, sh_q[106:0]};
    assign ps_vdata = PSREG ? ps_data_r : {12'd0, ch_q};
    assign fc_pd   = f_c;
    wire  [7:0]    f_ybot = sh_q[104:97];
    // the polygon reaches the next line, fy + 1 < ybot: ybot - fy >= 2, one subtract (no borrow, bits 8:1 not all
    // clear), not an incrementer and a compare
    wire  [9:0]    f_yd = {2'b0, f_ybot} - {2'b0, fy};
    always_ff @(posedge clk) begin
        al_we <= 1'b0;
        if (ps_valid && ps_ready) ps_valid <= 1'b0;
        if (ps_line_req) begin rq_v <= 1'b1; rq_y <= ps_line_y; end
        if (rst || abort && (f_live || f_dead)) begin
            // abort: the stopped frame's beat, line request and lists go; its slots come back by f_clr
            fst <= F_IDLE; fa <= 1'b0; fa_n <= '0; fb_n <= '0; ps_valid <= 1'b0; fquiet <= 1'b0; rq_v <= 1'b0;
            ha_v <= 1'b0; hr_v <= 1'b0;
        end else case (fst)
            F_IDLE: begin
                if (f_clr) begin fa_n <= '0; fb_n <= '0; end        // the abandoned frame's lists go (f_clr_go)
                else if (frame_go && fa_n != '0) begin fquiet <= 1'b1; fst <= F_HEADS; fa_i <= '0; hr_v <= 1'b0; end
                else if (rq_v && !ps_line_req) begin fy <= rq_y; rq_v <= 1'b0; fquiet <= 1'b0; fst <= f_dead ? F_END : F_WAIT; end
            end
            F_WAIT: begin
                // the line's arrivals loaded and the 3D ring has room
                if (!l_re && (!ready || (lgo && (l_through || ly > {1'b0, fy} || STREAM && ly == {1'b0, fy}) &&
                                         {1'b0, fy} <= y_lim))) begin
                    fa_i <= '0; fst <= F_HEADS;
                end
            end
            F_HEADS: fst <= F_HEADS2;                                // active head, bucket[fy]
            F_HEADS2: begin
                ha_v <= fa_i < fa_n;
                if (!fquiet) begin
                    hr_v <= ready && lgo && bkf_q[22] == tag;
                    hr_p <= bkf_q[21:11]; hr_t <= bkf_q[10:0];
                end
                fst <= F_PICK;
            end
            F_PICK: begin
                f_drop <= 1'b0;
                if (!ha_v && !hr_v) fst <= F_END;
                else if (ha_v && (!hr_v || ha_p < hr_p)) begin
                    f_arr <= 1'b0; f_pos <= ha_p; f_slot <= ha_s; fst <= F_SH;
                end else if (!STREAM || f_got) begin
                    f_arr <= 1'b1; f_pos <= hr_p; fst <= F_SP;      // pos -> slot
                end
            end
            F_SP: begin
                f_slot <= SL'(sp_q);
                f_drop <= DROP && sp_q[SL + DROP - 1];
                // DROP: a dropped position goes nowhere: no beats, not kept, no slot back (fs_push)
                if (DROP && sp_q[SL + DROP - 1]) begin f_keep <= 1'b0; fst <= F_ADV; end
                else fst <= F_SH;
            end
            F_SH: fst <= F_HDR;                                      // slot header
            F_HDR: if (out_free || fquiet) begin
                if (!fquiet) begin ps_valid <= 1'b1; ps_type <= 2'd0; if (PSREG) ps_data_r <= {21'd0, sh_q[106:0]}; end
                f_k <= sh_q[80:77]; f_c <= sh_q[127:128-CL];
`ifdef STORE_KEEP_MUT
                f_keep <= !fquiet && !f_yd[9] && f_yd[8:0] != 9'd0;           // (mutant: fy < ybot)
`else
                f_keep <= !fquiet && !f_yd[9] && f_yd[8:1] != 8'd0;
`endif
                fst <= F_VRD;
            end
            F_VRD: fst <= F_VOUT;                                    // chunk and its link
            F_VOUT: if (out_free || fquiet) begin
                if (!fquiet) begin ps_valid <= 1'b1; ps_type <= 2'd1; if (PSREG) ps_data_r <= {12'd0, ch_q}; end
                if (!FLINK || f_k != 4'd1) f_c <= cn_q;             // (FLINK: the last chunk is the tail to be)
                f_k <= f_k - 4'd1;
                fst <= f_k == 4'd1 ? F_ADV : F_VRD;
            end
            F_ADV: begin
                if (f_keep) begin al_we <= 1'b1; al_wa <= {!fa, fb_n[SL-1:0]}; fb_n <= fb_n + 1'b1; end
                if (!f_arr) begin fa_i <= fa_i + 1'b1; fst <= F_ADV2; end
                else if (BUCKET_PREPEND ? lkf_q[LINK_W-1] : hr_p == hr_t) begin hr_v <= 1'b0; fst <= F_PICK; end
                else fst <= F_ADV2;                                  // link[hr_p]
            end
            F_ADV2: begin
                if (f_arr) begin hr_p <= lkf_q[10:0]; fst <= F_PICK; end
                else begin ha_v <= fa_i < fa_n; fst <= F_PICK; end   // the next active entry is read
            end
            default: begin                                           // F_END
                if (fquiet) begin
                    fa <= !fa; fa_n <= '0; fb_n <= '0; fquiet <= 1'b0; fst <= F_IDLE;
                end else if (out_free) begin
                    ps_valid <= 1'b1; ps_type <= 2'd3;
                    fa <= !fa; fa_n <= fb_n; fb_n <= '0; fst <= F_IDLE;
                end
            end
        endcase
    end
`ifndef ALTERA_RESERVED_QIS
    // vertex records: at most NV + 2 NP = 10,240 a bank (the DS's 6,144 / 2,048 limits), each inside the bank's
    // 12,288 records (above the 2,048 headers): a frame past it would overwrite headers or the next region
    always_ff @(posedge clk)
        if (!rst && po_go && po_type && (vptr < 14'h0800 || vptr - 14'h0800 >= 14'd10240 || 32'(v_a - {2'b10, wb, 16'd0}) >= 12288))
            $error("nds_g3d_store: vertex record %0d of this bank (bound 10,240) at record %0d (capacity 12,288)",
                   vptr - 14'h0800, v_a - {2'b10, wb, 16'd0});
    // the build files each position under its own polygon's ytop
    always_ff @(posedge clk)
        if (!rst && bst == B_LINK && yt_q != u_ytab.mem[OX ? s_ord.mem[bpos[10:0]] : 11'(u_ord.mem[bpos[10:0]])])
            $error("nds_g3d_store: building position %0d with the Y range %h of another polygon (its own: %h)",
                   bpos, yt_q, u_ytab.mem[OX ? s_ord.mem[bpos[10:0]] : 11'(u_ord.mem[bpos[10:0]])]);
    // ORDX: the two tables as they were, written beside it: every order entry and link that is used must be theirs
    logic [10:0]       s_or_q;
    logic [LINK_W-1:0] s_lk_q, s_lkf_q;
    int                ox_n = 0, ox_w = 0;
    gpu3d_ram #(.W(11), .AW(11)) s_ord (.clk, .we(so_we), .waddr(so_pos), .wdata(so_idx), .raddr(or_ra), .rdata(s_or_q));
    gpu3d_tdp #(.W(LINK_W), .AW(11)) s_lk (.clk, .a_addr(lk_we ? lk_wa : lk_ra), .a_we(lk_we), .a_d(lk_wd), .a_q(s_lk_q), .b_addr(lkf_ra), .b_q(s_lkf_q));
    always_ff @(posedge clk) if (OX && !rst) begin
        if (lst == L_POS2 || bst == B_YT || bst == B_BK) begin
            ox_n <= ox_n + 1;
            if (or_q !== s_or_q) $error("nds_g3d_store ORDX: order entry %0d, the 11-bit table's %0d (loader state %0d, build state %0d)", or_q, s_or_q, lst, bst);
        end
        if (lst == L_LINK && lk_q !== s_lk_q) $error("nds_g3d_store ORDX: the loader's link %h at %0d, the 12-bit table's %h", lk_q, lpos, s_lk_q);
        if (f_arr && (fst == F_ADV || fst == F_ADV2) && lkf_q !== s_lkf_q) $error("nds_g3d_store ORDX: the fetcher's link %h at %0d, the 12-bit table's %h", lkf_q, hr_p, s_lkf_q);
        if (ox_l && (lst == L_POS || lst == L_SLOT)) ox_w <= ox_w + 1;
        if (so_we && so_we_q) $error("nds_g3d_store ORDX: sort writes on two clocks running (position %0d)", so_pos);
        if ((so_we || so_we_q) && (bst == B_ORD || bst == B_YT || bst == B_BK || bst == B_LINK)) $error("nds_g3d_store ORDX: a sort write while the lists build");
    end
    final if (OX && $test$plusargs("ordxmon")) $display("nds_g3d_store ORDX: %0d order entries compared, the loader waited %0d clocks", ox_n, ox_w);
    // the loader does not run while the lists build (they share the order RAM's port)
    always_ff @(posedge clk)
        if (!rst && building && bst != B_IDLE && bst != B_CLR && bst != B_DRAIN && lst != L_IDLE)
            $error("nds_g3d_store: the loader runs during the build");
    // u_lk's port A: a build write never meets a loader read (the loader is idle while links are written)
    always_ff @(posedge clk)
        if (!rst && lk_we && lst != L_IDLE)
            $error("nds_g3d_store: link write at %0d while the loader reads (state %0d)", lk_wa, lst);
    // a polygon goes out only for a line in [ytop, ybot], with 3..10 vertices (2: a strip polygon beyond the far plane,
    // which the DS rejects and DS_FARREJ 0 keeps as melonDS does: R214; acww-title)
    always_ff @(posedge clk)
        if (!rst && fst == F_HDR && out_free && !fquiet && !f_dead &&          // (an abandoned frame's order is being replaced under its loader)
            (fy < sh_q[96:89] || fy > sh_q[104:97] || sh_q[80:77] < 4'd2 || sh_q[80:77] > 4'd10))
            $error("nds_g3d_store: polygon at slot %0d pos %0d for line %0d: ytop %0d ybot %0d nv %0d",
                   f_slot, f_pos, fy, sh_q[96:89], sh_q[104:97], sh_q[80:77]);
    // +g3dtrace: records in, beats out, PSRAM accesses
    // (+g3dtrace_from=N: from clock N on)
    bit tr_en, tr_on;
    longint tr_from, tr_cyc;
    initial begin
        tr_en = $test$plusargs("g3dtrace");
        if (!$value$plusargs("g3dtrace_from=%d", tr_from)) tr_from = 0;
        tr_cyc = 0;
    end
    always_ff @(posedge clk) begin tr_cyc <= tr_cyc + 1; tr_on <= tr_en && tr_cyc >= tr_from; end
    always_ff @(posedge clk) if (tr_on) begin
        if (po_go) $display("G3T in  %s idx %0d vptr %0d wb %0d data %h", po_type ? "V" : "H", po_index, vptr - 14'h0800, wb, po_data);
        if (so_done) $display("G3T swap count %0d", so_count);
        if (p_req && p_ack) $display("G3T psram %s %06x %08x", p_we ? "W" : "R", {p_addr, 2'b00}, p_wdata);
        if (ps_valid && ps_ready) $display("G3T out t%0d line %0d %h", ps_type, fy, ps_type == 2'd1 ? ps_vdata : ps_data);
        if (p_rvalid) $display("G3T rd %08x", p_rdata);
        if (fst == F_HEADS) $display("G3T line %0d ready %0d lgo %0d ly %0d fa %0d fa_n %0d fb_n %0d quiet %0d", fy, ready, lgo, ly, fa, fa_n, fb_n, fquiet);
        if (fst == F_PICK) $display("G3T pick ha %0d p %0d s %0d | hr %0d p %0d t %0d", ha_v, ha_p, ha_s, hr_v, hr_p, hr_t);
        if (fst == F_SP) $display("G3T sp pos %0d -> slot %0d", f_pos, sp_q);
        if (fst == F_ADV) $display("G3T adv pos %0d slot %0d keep %0d arr %0d", f_pos, f_slot, f_keep, f_arr);
        if (sp_we) $display("G3T spw pos %0d slot %0d", lpos, sp_wd);
        if (b_take) $display("G3T file pos %0d ytop %0d", bpos, b_ytop);
        if (frame_go) $display("G3T frame_go fa_n %0d fst %0d", fa_n, fst);
        if (so_done) $display("G3T build start ready->0");
    end
`endif
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // +g3dstream=FILE: the store's input for sim/ds/tb_g3d_store_bw.sv's replay: each record as it is pushed ("H index"
    // or "V index", its four words as geom wrote them), each sort write ("S position index") and the swap ("D count")
    int st_fd = 0;
    logic [31:0] st_w [4];
    initial begin string fn; if ($value$plusargs("g3dstream=%s", fn)) st_fd = $fopen(fn, "w"); end
    always_ff @(posedge clk) if (st_fd != 0 && !rst) begin
        logic [31:0] w [4];
        for (int k = 0; k < 4; k++) w[k] = po_wv && po_wk == 2'(k) ? po_wd : st_w[k];
        if (po_wv) st_w[po_wk] <= po_wd;
        if (po_go) $fdisplay(st_fd, "%s %0d %h %h %h %h", po_type ? "V" : "H", po_index, w[0], w[1], w[2], w[3]);
        if (so_we) $fdisplay(st_fd, "S %0d %0d", so_pos, so_idx);
        if (so_done) begin $fdisplay(st_fd, "D %0d", so_count); $fflush(st_fd); end
    end
`endif
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // +g3dsmon: per frame (at frame_go), where the store's time goes: the fetcher waiting for the loader,
    // for the raster's line limit, with a beat held, idle (no line asked), walking vertex chunks; the
    // loader waiting for the PSRAM grant, for data, for free slots/chunks; the writer's port time; records
    // and chunks loaded
    bit sm_on;
    initial sm_on = $test$plusargs("g3dsmon");
    longint sm_fld, sm_flim, sm_fout, sm_fidle, sm_fv, sm_lgnt, sm_ldat, sm_lroom, sm_wr, sm_rec, sm_chk, sm_cy;
    // ... and why the fetcher waits for the loader (a redraw, loading not started, the loader not past the line)
    // and the loader for the pool (a slot at the header, a chunk at a vertex), the fewest free slots / chunks
    longint sm_wre, sm_wlgo, sm_wly, sm_lhs, sm_lvc;
    int sm_fsmin, sm_fcmin;
    always_ff @(posedge clk) if (sm_on && !rst) begin
        if (fst == F_WAIT && l_re) sm_wre <= sm_wre + 1;
        if (fst == F_WAIT && !l_re && ready && !lgo) sm_wlgo <= sm_wlgo + 1;
        if (fst == F_WAIT && !l_re && ready && lgo && !l_through && ly <= {1'b0, fy}) sm_wly <= sm_wly + 1;
        if (lst == L_HREQ && !fs_ok) sm_lhs <= sm_lhs + 1;
        if (lst == L_VREQ && !fc_ok) sm_lvc <= sm_lvc + 1;
        if (int'(fs_n) < sm_fsmin) sm_fsmin <= int'(fs_n);
        if (int'(fc_n) < sm_fcmin) sm_fcmin <= int'(fc_n);
        if (frame_go) begin
            $display("g3dsmon2: fetch wait redraw %0d not-started %0d line %0d | load wait slot %0d chunk %0d | free min slots %0d chunks %0d",
                     sm_wre, sm_wlgo, sm_wly, sm_lhs, sm_lvc, sm_fsmin, sm_fcmin);
            {sm_wre, sm_wlgo, sm_wly, sm_lhs, sm_lvc} <= '0; sm_fsmin <= 1 << 20; sm_fcmin <= 1 << 20;
        end
    end
    always_ff @(posedge clk) if (sm_on && !rst) begin
        sm_cy <= sm_cy + 1;
        if (fst == F_WAIT && {1'b0, fy} > y_lim) sm_flim <= sm_flim + 1;
        else if (fst == F_WAIT) sm_fld <= sm_fld + 1;
        if (ps_valid && !ps_ready) sm_fout <= sm_fout + 1;
        if (fst == F_IDLE && !rq_v) sm_fidle <= sm_fidle + 1;
        if (fst == F_VRD || fst == F_VOUT) sm_fv <= sm_fv + 1;
        if (l_req && !l_ack) sm_lgnt <= sm_lgnt + 1;
        if ((lst == L_HDAT || lst == L_VDAT) && !l_req && !l_beat) sm_ldat <= sm_ldat + 1;
        if (lst == L_ROOM && !(fs_ok && fc_room)) sm_lroom <= sm_lroom + 1;
        if (p_busy && !p_own_l) sm_wr <= sm_wr + 1;
        if (lst == L_SLOT) sm_rec <= sm_rec + 1;
        if (fc_pop) sm_chk <= sm_chk + 1;
        if (frame_go) begin
            $display("g3dsmon: fetch wait-loader %0d wait-limit %0d out-held %0d idle %0d chunks %0d | load wait-grant %0d wait-data %0d wait-room %0d | writer %0d | records %0d chunks %0d | of %0d",
                     sm_fld, sm_flim, sm_fout, sm_fidle, sm_fv, sm_lgnt, sm_ldat, sm_lroom, sm_wr, sm_rec, sm_chk, sm_cy);
            {sm_fld, sm_flim, sm_fout, sm_fidle, sm_fv, sm_lgnt, sm_ldat, sm_lroom, sm_wr, sm_rec, sm_chk, sm_cy} <= '0;
        end
    end
`endif
endmodule

// A list of free indices, full after reset (0 .. 2^W-1), as a FIFO: q is
// the next free one when ok. A pop or a push into an empty list takes a
// cycle to show (the RAM reads q at the read pointer).
module nds_g3d_fl #(
    parameter int W = 9
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         clr,            // start again full (as after reset)
    input  logic         pop,
    input  logic         push,
    input  logic [W-1:0] pd,
    output logic [W-1:0] q,
    output logic         ok,
    output logic         busy,           // refilling after reset / clr, or settling: ok may be 0 with entries
    output logic [W:0]   n
);
    logic [W-1:0] rp;
    logic         init, settle;
    // one counter for the refill's index and the write pointer: the refill writes index ic at ic while wp is 0
    // (both start at 0, and the list takes no push while it refills), and ends with ic back at 0, where wp starts
    logic [W-1:0] wc;
    wire  [W-1:0] ic = init ? wc : '0;
    wire  [W-1:0] wp = init ? '0 : wc;
`ifdef STORE_FLWC_MUT
    gpu3d_ram #(.W(W), .AW(W)) u_m (.clk, .we(init || push), .waddr(init ? ic : wp), .wdata(init ? ic ^ W'(1) : pd),
        .raddr(rp), .rdata(q));     // (mutant: the refill writes the neighbouring index)
`else
    gpu3d_ram #(.W(W), .AW(W)) u_m (.clk, .we(init || push), .waddr(init ? ic : wp), .wdata(init ? ic : pd),
        .raddr(rp), .rdata(q));
`endif
    always_ff @(posedge clk) begin
        if (rst || clr) begin
            init <= 1'b1; wc <= '0; rp <= '0; n <= '0; settle <= 1'b1;
        end else if (init) begin
            wc <= wc + 1'b1;
            if (&wc) begin init <= 1'b0; n <= {1'b1, {W{1'b0}}}; end
        end else begin
            if (pop) rp <= rp + 1'b1;
            if (push) wc <= wc + 1'b1;
`ifdef STORE_FLN_MUT
            n <= n + {{W{pop}}, pop ^ push};                               // (mutant: a push and a pop count -2)
`else
            n <= n + {{W{pop && !push}}, pop ^ push};                     // +1, 0 or -1 as one operand: one adder
`endif
            settle <= pop || (push && n == '0);
        end
    end
    assign ok = !init && !settle && n != '0;
    assign busy = init || settle;
`ifndef ALTERA_RESERVED_QIS
    // every index is in the list once: a push into a full list is a double free
    always_ff @(posedge clk)
        if (!rst && !init && push && !pop && n[W]) $error("nds_g3d_fl: push into a full list (index %0d freed twice)", pd);
`endif
endmodule
