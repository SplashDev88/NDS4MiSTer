// VRAM bank controller (docs/phase2-integration.md, "VRAM"). The nine banks
// A-I live in one external physical space (656 KiB):
//   A 0x00000  B 0x20000  C 0x40000  D 0x60000  (128 KiB each)
//   E 0x80000 (64 KiB)  F 0x90000  G 0x94000 (16 KiB)  H 0x98000 (32 KiB)
//   I 0xA0000 (16 KiB)
// VRAMCNT A-I map them into the views (melonDS GPU::MapVRAM_*): engine A/B
// BG and OBJ, LCDC, ARM7, BG/OBJ extended palettes, 3D texture and texture
// palette. A view address hits bank b if b is enabled, its MST selects that
// view and its offset field covers the address; the bank address is the
// view address modulo the bank size. Where banks overlap, the first bank in
// A-I order serves the access (melonDS ORs reads and writes all; a
// documented difference). Unmapped reads give 0, unmapped writes are
// dropped.
//
// Clients: the 2D engine's 32-byte block reads (first priority, deadlines),
// display-capture halfword writes, then CPU/DMA word accesses from the
// fabric, then the cartridge's save memory. The 3D texture and palette
// caches (nds_gpu3d) share the block port through nds_blk_arb (spaces
// SP_TEX, SP_TPAL). One external access at a time.
module nds_vram
    import gpu2d_pkg::*;
#(
    // CAP_CHAIN: a captured word pair goes to the SDRAM write FIFO (cw_*, core_top_ds) instead of the
    // serial VRAM port: a line's 128 writes took ~26 clocks each there under the 3D's traffic and the
    // composite pass waited on them (MKDS intro, docs/2d-engine.md). A lone halfword still uses the port.
    parameter bit CAP_CHAIN = 0,
    parameter bit CAP_DB = 0,
    parameter bit G2D_CWF = 0,      // a 2D block's read starts at its first 64-bit word g_word (the SDRAM read wraps in the block)       // the waiting capture word keeps its own address and low half (cap_wa, cap_lo): an even halfword is taken while it waits (1 halfword a clock)
    // VR_POST (with CAP_CHAIN): a CPU or DMA word write also goes to the write FIFO, so it costs a few clocks
    // instead of an SDRAM write through the serial port (Golden Sun DD's title: its HBlank row and GX list took
    // 4 video frames a game frame). Reads and partial writes from this port wait until the FIFO has drained.
    parameter bit VR_POST = 0,
    // VR_RDB: this port's reads fill a line of 8 words, one block on the VRAM port, and hit it after that: the
    // same title's copy of a captured bank took 22 clocks a word through single reads. Any write empties the line.
    parameter bit VR_RDB = 0,
    // VR_PASS (with VR_POST): a 2D block read waits for the FIFO to drain only if its 8 words fall in the range of
    // the words posted since the FIFO was last empty (it waited for every posted word: each DMA word then went alone
    // and the next waited behind 2D, ~22 clocks a word for Golden Sun DD's HBlank DMA against the DS's 6.3). Posted
    // words now follow each other into the FIFO, whose controller writes them as one row chain, and a full-word
    // write is posted while 2D block words are still arriving (it doesn't use the VRAM port; the controller serves
    // a port's block before a chain write; a word for a line one of the last two blocks reads waits for them: the
    // testbench's ordering contract allows no port read of a word while a chain write to it is pending).
    parameter bit VR_PASS = 0,
    // VR_WB (with VR_PASS): a full-word write is acked as soon as a one-word buffer takes it; the buffer resolves
    // and posts it while the fabric runs the next unit (main->VRAM DMA: 4.10 system cycles a word here, the DS's
    // 3.15, unitmem). The buffer goes before this port's other CPU requests, so a later read waits for it.
    parameter bit VR_WB = 0,
    // VR_CWF (with VR_RDB): a line fill acks the read as its word arrives (critical word); the rest of the line
    // fills while the fabric goes on, and this port's next request waits for the fill's end.
    parameter bit VR_CWF = 0,
    // VR_HIT (with VR_RDB): a read of the line in rb is answered from S_IDLE, beside the state machine (it went
    // S_IDLE -> S_CRES -> ack); only while res is the CPU port's (no 2D request, no buffered write).
    parameter bit VR_HIT = 0,
    // VR_YIELD (with VR_PASS): a CPU access waiting in S_CRES (behind a block's line or the FIFO drain), S_WRES or
    // S_POST (FIFO full: it is shared with the 3D ring's writes) goes back to S_IDLE when the 2D engine asks for a
    // block, so the block starts (only S_IDLE starts one); the request stays pending and is resolved again.
    parameter bit VR_YIELD = 0,
    // VR_PDRAIN (with VR_PASS): post_p ends when the last posted word has left the shared FIFO (its pop count
    // passes the word's place, taken at the post from cw_pcnt + cw_fill), not when the whole FIFO is empty: the
    // 3D ring and the bottom screen keep it busy, so a 2D block in S_GRES behind pr_hit waited unbounded (gsdd 7 late lines).
    parameter bit VR_PDRAIN = 0,
    parameter integer PDW = 7,         // VR_PDRAIN: the width of cw_fill / cw_pcnt: the FIFO's log2 words + 1 (core_top_ds XA 8: 9)
    // VR_PF (with VR_RDB): the read line is two ways (one MLAB). A DMA read (c_dma) that hits or fills line L asks for
    // L+1 in the other way; the prefetch's block goes from S_IDLE when no 2D words are due and no posted word may
    // still be in the FIFO, and its words fill beside the state machine (as a 2D block's: S_PBLK returns to
    // S_IDLE), so the DMA's next reads hit the current way meanwhile (VRAM->main units: 6.46 system cycles a word,
    // the DS's 4.08, unitmem). Anything else that needs the port waits for the prefetch's words; any write
    // invalidates both ways and the prefetch in flight, as it did the line.
    parameter bit VR_PF = 0,
    // VR_PFS (with VR_PF, RB_M10K): the two ways are sets chosen by the line's bit 5, so line L and L+1 are always in
    // different sets and the read line stays in its M10K, read a clock early at {res[5], res[4:2]} as RB_M10K reads
    // (a read that met a write to its word in that clock is not answered: rb_col). Set 1's tag is always res_q's
    // bits 19:6 and set 0's res_q's + bit 5 (a fill of L, or the prefetch of L+1 into the other set): one
    // incrementer, two compares, no tag muxes and no way registers (VR_PF: two full compares, an MLAB, ~+12 LABs)
    parameter bit VR_PFS = 0,
    // VR_EP (with VR_PDRAIN; 0 off, else the number of groups): the posted words in groups of 64, each with its own lines'
    // range and pop count. With one range for all of them a DMA's range grew to its whole destination while its words kept
    // coming, and a 2D block anywhere in it waited for the FIFO's last word (508 clk in sim/ds/dma_engine LOAD)
    parameter int VR_EP = 0,
    parameter bit VR_PFR = 0,          // the DMA's prefetch passes posted words outside its line (pf_hit, below); with VR_PDRAIN, whose range has the capture's words too
    // VR_PH (with VR_POST): halfword writes (byte enables 0011 / 1100: STRH, a DMA's 16-bit units) are posted like
    // full words, their half enables (cw_he) beside them in the write FIFO; the SDRAM controller masks the other
    // half (DQM). They went through S_CPU, the VRAM port's own write (STRH 5.76 system cycles, the DS's 4.03)
    parameter bit VR_PH = 0,
    // RB_M10K (with VR_RDB, not VR_PF or VR_HIT): the read line in an M10K (2 MLAB LABs -> 1 M10K, docs/rc8-packing.md
    // row 9): its word is read a clock early, at the request's offset in S_IDLE (res, the resolver's input bits 4:2:
    // bank bases are 32-byte aligned) and at res_q's in S_CRES, so S_CRES has it as the MLAB's read gave it. A fill
    // writes only in S_RFIL, never in the clock a read is taken (no read-during-write)
    parameter bit RB_M10K = 0,
    // VR_WBQ (with VR_WB; 0, 2, 4, 8 ...): that many more full-word writes queue behind the buffer's word (an MLAB),
    // so a write is acked while earlier ones still wait for 2D blocks or the shared write FIFO; they post in order,
    // and this port's reads still wait until all have posted. The buffer alone held one: Golden Sun DD's title
    // HBlank / list DMA main->VRAM took 5.25-5.43 system cycles a unit against the DS's 3.15 (w2-bus-census)
    parameter integer VR_WBQ = 0,
    // VR_HITB (with VR_RDB): a CPU/DMA read may go to S_CRES while 2D block words are still due (bw_left != 0), and
    // is answered there if the read line holds its word; anything else waits in S_CRES for the words (back to
    // S_IDLE when a 2D block asks, VR_YIELD), so no port access starts behind them. Before, every CPU/DMA access
    // waited for the blocks to drain even when the line had the word (Golden Sun DD title: VRAM read units
    // 10.7-19.7 clk_sys, the DS's 4.08)
    parameter bit VR_HITB = 0,
    // VR_HPAIR (with VR_WB, VR_PH): a halfword write waits up to 8 clocks (acked) in a staging register for the other
    // half of its word; the pair then posts as one full word, else the half posts alone (sooner when another write
    // or a read comes). This port's reads wait for it as for the buffer. A 16-bit DMA or STRH run then puts half the
    // words into the shared SDRAM write FIFO (Burnout's menu: 2 x 24,576-unit 16-bit fills each VBlank; the FIFO
    // was full 1.18 system cycles a unit)
    parameter bit VR_HPAIR = 0,
    // WQ_FE (with VR_WBQ; nds_top RAM_MOVE 256): the queue in M10K, read on the clock's falling edge (the Saturn core's
    // FERAM, as nds_disp_refs FE): its head word is out in the clock's second half, as the MLAB's asynchronous read
    // gave it, this clock's rising-edge write seen; it feeds only the buffer's load mux. 3 MLAB LABs -> 2 M10K (56 bits)
    parameter bit WQ_FE = 0,
    // VRQ (with WQ_FE, VR_WBQ, VR_HPAIR, VR_WB, VR_POST, VR_PH): the posted words' data in one M10K (32 x 40, 10-bit
    // byte lanes, a half's lane = {16 data bits, its enable, 3 spare}) holding every committed word, the buffer's
    // included, and the staged half. A write goes into it straight from c_wdata at the tail slot (q_tl): a staged
    // half all four lanes (its own enable 1, the other half's 0), the other half of a pair its own two lanes at the
    // push, a full word all four at the push. The post's data and enables are the head slot's (q_hd), read on the
    // rising edge: the head changes at a push into an empty buffer or a pop, and S_POST comes two clocks after at the
    // earliest (S_IDLE -> S_WRES -> S_POST), so the word is in the read register by then. wb_d, wb_he, hp_d and the
    // pair's 32-bit merge go; the views and offsets of the queued words move to a 32 x 20 MLAB (q_meta, the buffer's
    // own still in wb_view / wb_off, loaded as before). A half posted alone has the other half's stale bits, which its
    // enable masks (nds_sdram_mc's DQM): only the enabled halves are the same as before. Same acks, order and cycles
    parameter bit VRQ = 1'b1,
    // VR_RFIX (plan-next 16.15, the VRAM DMA cause): bit 0 (A): a write empties only the read line, the fill or the
    // prefetch whose 8-word line it writes (way tags against the written line), not every line; bit 1 (B): a CPU/DMA
    // read that misses waits for the posted words only when its line is in their range (pr_hit, as VR_PASS's 2D
    // blocks), not for the whole FIFO. 0: as before (any write empties both ways; a miss waits for post_p)
    parameter integer VR_RFIX = 0,
    // VR_BF: blocks in flight on the port, 2D and 3D together (2 or 4): a block is taken while the words of at most
    // VR_BF - 1 are still due. 4 (C.O.P.'s title pan, docs/results/diag-storec-20261202): the 3D texture misses
    // overlap, VR_PASS's lines of the blocks in flight (bt) are the last four's. nds_blk_arb's owner queue holds 4
    parameter integer VR_BF = 2,
    // VR_HB (VR_BF 4): a block with g_half is 16 bytes, two beats from g_word (the 3D caches' HB). At most VR_BF blocks
    // in flight still, since bt holds that many: a block goes while 4 x (VR_BF - 1) words or fewer are due
    parameter bit VR_HB = 0,
    // VR_GSPL: the 2D block (g_ablk), the 3D block (g_bblk) and the CPU's or buffer's word each have their own resolver and
    // the requests choose between the answers, not between the addresses: request -> choice -> block mux -> view -> bank
    // match -> res_q was the core's worst path (candidate 3: hurry2d -0.069 ns in #4370, the 3D cache's b_req -0.944 in
    // #4375). The same res every clock. The 3D side only has texture and texture-palette blocks, the 2D side never. 0: one
    parameter bit VR_GSPL = 0,
    // VR_RUP (with RB_M10K, VR_POST and VR_RFIX bit 0): a posted write into a valid read line updates the line's word (its
    // enabled halves) and the line stays valid; it emptied the line, so LDRH, STRH of the same halfword fetched the whole line
    // again each time (25.1 system cycles a pair, the DS's 11.1-11.9, unitvr). The word is written while the post waits
    // (S_POST, before its ack: nothing reads the line until the buffer has let go of it); the line is emptied as before when
    // a prefetch's word takes the write port in the ack's clock, by a write that isn't posted and by the capture
    parameter bit VR_RUP = 0,
    // VR_CBLK (with VR_RDB and RB_M10K): a CPU block read (c_n8: from c_addr's word to the end of its 32-byte line) is one
    // request: a word with each c_rv, c_ack with the last. A miss passes the line's words on as they fill it; a hit reads
    // the line a word a clock (one empty clock after the first). An unmapped block reads zeros. The fabric asked for each
    // word by itself: LDM8 31.8 system cycles, the DS's 19.1 (unitvr)
    parameter bit VR_CBLK = 0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [71:0] vramcnt,        // VRAMCNT_A in [7:0] ... VRAMCNT_I in [71:64]
    // CPU port (fabric): request held until ack
    input  logic        c_req,
    input  logic        c_cpu,          // 0 ARM9 map, 1 ARM7 map
    input  logic        c_dma,          // VR_PF: the request is a DMA's
    input  logic        c_we,
    input  logic [23:2] c_addr,         // offset in 0x06000000..0x06FFFFFF
    input  logic [3:0]  c_be,
    input  logic [31:0] c_wdata,
    input  logic        c_n8,           // VR_CBLK: the read is a block (0: ignored)
    output logic        c_rv,           // VR_CBLK: a block's word is on c_rdata
    output logic        c_ack,
    output logic        c_wack,         // the write on c_* is taken this clock (wb_ack; c_ack follows a clock later)
    output logic [31:0] c_rdata,       // (c_rdata and sv_rdata are one register: each is read at its own ack)
    // 2D engine block port
    input  logic        g_req,
    input  blk_t        g_blk,
    input  logic        g_half,         // VR_HB: a 16-byte block
    input  logic [1:0]  g_word,         // G2D_CWF: the block's first 64-bit word
    input  logic        g_a,            // VR_GSPL: the 2D engine requests; g_blk is g_bblk with g_b, else g_ablk
    input  logic        g_b,            // the 3D side's request is the one on g_*
    input  blk_t        g_ablk,
    input  blk_t        g_bblk,
    output logic        g_ack,
    output logic        g_rvalid,
    output logic [63:0] g_rdata,       // {the beat's second word, w0}: w0 changes only after the beat is taken
    // display capture (bank << 16 | halfword index)
    input  logic        cap_we,
    input  logic [17:0] cap_addr,
    input  logic [15:0] cap_data,
    output logic        cap_ready,
    output logic        cw_valid,       // CAP_CHAIN: a word to write at VRAM word cw_addr, held until cw_ack
    output logic [23:0] cw_addr,
    output logic [31:0] cw_data,
    output logic [1:0]  cw_he,          // VR_PH: the word's halves to write {high, low} (2'b11 without VR_PH)
    input  logic        cw_ack,
    input  logic        cw_drained,
    input  logic [PDW-1:0] cw_fill,     // VR_PDRAIN: the FIFO's words written and not popped (lags)
    input  logic [PDW-1:0] cw_pcnt,  // VR_PDRAIN: the FIFO's words popped, mod 2^PDW (lags)
    // the cartridge's save memory (1 MiB at physical 0x100000) and the WiFi
    // block's memory (0x0F0000), lowest priority
    input  logic        sv_req,
    input  logic        sv_we,
    input  logic [20:2] sv_addr,        // full VRAM-port word address (nds_top adds the save's 0x100000)
    input  logic [3:0]  sv_be,
    input  logic [31:0] sv_wdata,
    output logic        sv_ack,
    output logic [31:0] sv_rdata,
    // external physical VRAM: request held until ack; reads return 1 or 8
    // words on rvalid
    output logic        vm_req,
    output logic        vm_we,
    output logic        vm_blk,
    output logic        vm_half,        // VR_HB: the block request is 4 words, not 8
    output logic        vm_tex,         // the block request is a 3D texture or texture-palette block (TX_HURRY)
    output logic [20:2] vm_addr,
    output logic [3:0]  vm_be,
    output logic [31:0] vm_wdata,
    input  logic        vm_ack,
    input  logic        vm_rvalid,
    input  logic [31:0] vm_rdata,
    // ARM7 VRAMSTAT: bank C / D mapped to the ARM7
    output logic [1:0]  vramstat,
    // VR_WB: acked writes still wait in the buffer, the queue or the half stage (nds_io holds a VRAMCNT write meanwhile)
    output logic        wb_busy,
    // a CPU or DMA write is visible to the 2D block reads: its word is posted (pr_hit covers it from the next clock on) or
    // the SDRAM port took it (S_CPU). One clock a word, combinational (register it). The address is the word's place in the
    // view as the CPU sees it, mirrors folded; unmapped writes and the save port's give none
    output logic        vis_v,
    output logic        vis_cpu,        // the ARM7's view
    output logic [23:2] vis_addr
);
    localparam logic [3:0] V_ABG = 4'd0, V_BBG = 4'd1, V_AOBJ = 4'd2, V_BOBJ = 4'd3, V_LCDC = 4'd4,
                           V_ARM7 = 4'd5, V_ABGX = 4'd6, V_BBGX = 4'd7, V_AOBJX = 4'd8, V_BOBJX = 4'd9,
                           V_TEX = 4'd10, V_TPAL = 4'd11, V_NONE = 4'd15;

    // physical base (bytes) and size (log2) per bank
    function automatic logic [19:0] bank_base(input int b);
        case (b)
            0: return 20'h00000; 1: return 20'h20000; 2: return 20'h40000; 3: return 20'h60000;
            4: return 20'h80000; 5: return 20'h90000; 6: return 20'h94000; 7: return 20'h98000;
            default: return 20'hA0000;
        endcase
    endfunction
    function automatic logic [19:0] bank_mask(input int b);
        case (b)
            0, 1, 2, 3: return 20'h1FFFF;
            4: return 20'h0FFFF;
            7: return 20'h07FFF;
            default: return 20'h03FFF;
        endcase
    endfunction

    // does bank b serve view v at offset o?
    function automatic logic bank_hit(input int b, input logic [7:0] cnt, input logic [3:0] v, input logic [19:0] o);
        logic [2:0] m;
        logic [1:0] f;
        m = cnt[2:0];
        f = cnt[4:3];
        if (!cnt[7]) return 1'b0;
        if (v == V_LCDC) begin
            // fixed LCDC layout, mapped while MST = 0
            if ((b == 0 || b == 1 || b == 7 || b == 8) ? m[1:0] != 2'd0 : m != 3'd0) return 1'b0;
            case (b)
                0: return o[19:17] == 3'd0;
                1: return o[19:17] == 3'd1;
                2: return o[19:17] == 3'd2;
                3: return o[19:17] == 3'd3;
                4: return o[19:16] == 4'h8;
                5: return o[19:14] == 6'h24;
                6: return o[19:14] == 6'h25;
                7: return o[19:15] == 5'h13;
                default: return o[19:14] == 6'h28;
            endcase
        end
        case (b)
            0, 1: case (m[1:0])                                  // A, B
                2'd1: return v == V_ABG  && o[18:17] == f;
                2'd2: return v == V_AOBJ && o[17] == f[0];
                2'd3: return v == V_TEX  && o[18:17] == f;
                default: return 1'b0;
            endcase
            2, 3: case (m)                                       // C, D
                3'd1: return v == V_ABG  && o[18:17] == f;
                3'd2: return v == V_ARM7 && o[17] == f[0];
                3'd3: return v == V_TEX  && o[18:17] == f;
                3'd4: return v == (b == 2 ? V_BBG : V_BOBJ);
                default: return 1'b0;
            endcase
            4: case (m)                                          // E
                3'd1: return v == V_ABG  && o[18:16] == 3'd0;
                3'd2: return v == V_AOBJ && o[17:16] == 2'd0;
                3'd3: return v == V_TPAL && o[16] == 1'b0;
                3'd4: return v == V_ABGX;
                default: return 1'b0;
            endcase
            5, 6: case (m)                                       // F, G
                3'd1: return v == V_ABG  && o[18:17] == 2'd0 && o[16] == f[1] && o[14] == f[0];
                3'd2: return v == V_AOBJ && o[17] == 1'b0 && o[16] == f[1] && o[14] == f[0];
                3'd3: return v == V_TPAL && o[16:14] == {f[1], 1'b0, f[0]};
                3'd4: return v == V_ABGX && o[14] == f[0];
                3'd5: return v == V_AOBJX;
                default: return 1'b0;
            endcase
            7: case (m[1:0])                                     // H
                2'd1: return v == V_BBG  && o[15] == 1'b0;
                2'd2: return v == V_BBGX;
                default: return 1'b0;
            endcase
            default: case (m[1:0])                               // I
                2'd1: return v == V_BBG  && o[15] == 1'b1;
                2'd2: return v == V_BOBJ;
                2'd3: return v == V_BOBJX;
                default: return 1'b0;
            endcase
        endcase
    endfunction

`ifdef G2D_ABL_BLK
    // (G2D_ABL_BLK, simulation only, from rc7-ablate 578b5c883: the 2D view and offset of a block, as g_view/g_off)
    function automatic logic [23:0] abl_gvo(input blk_t b);
        logic [3:0] v; logic [19:0] o;
        o = {1'b0, b[13:0], 5'd0};
        case (b[17:15])
            SP_BG:     begin v = b[14] ? V_BBG : V_ABG;     if (b[14]) o[19:17] = 3'd0; end
            SP_OBJ:    begin v = b[14] ? V_BOBJ : V_AOBJ;   o[19:18] = 2'd0; if (b[14]) o[17] = 1'b0; end
            SP_BGEXT:  begin v = b[14] ? V_BBGX : V_ABGX;   o[19:15] = 5'd0; end
            SP_OBJEXT: begin v = b[14] ? V_BOBJX : V_AOBJX; o[19:13] = 7'd0; end
            SP_LCDC:   begin v = V_LCDC;                    o[19] = 1'b0; end
            SP_TEX:    begin v = V_TEX;                     o[19] = 1'b0; end
            SP_TPAL:   begin v = V_TPAL;                    o[19:17] = 3'd0; end
            default:   v = V_NONE;
        endcase
        return {v, o};
    endfunction
`endif
    // view offset -> physical byte address (first bank wins)
    function automatic logic [20:0] resolve(input logic [71:0] vc, input logic [3:0] v, input logic [19:0] o);
        // Each bank preserves the same low 14 bits. Select only the
        // bank-dependent part, then attach the offset once on a hit.
        logic [6:0] r;
        // unmapped (r[6] 0): bits 19:0 are read only after res_q[20] is checked, so they take bank I's value and the
        // offset ungated (aa-grind 2026-12-19: the hit OR leaves the low bits' cones)
`ifdef VRAM_RESZ_MUT
        r = {1'b1, 6'((bank_base(8) | (o & bank_mask(8))) >> 14)};       // (mutant: unmapped taken as bank I)
`else
        r = {1'b0, 6'((bank_base(8) | (o & bank_mask(8))) >> 14)};
`endif
`ifdef VRAM_RES_PRIORITY_MUT
        for (int b = 0; b <= 8; b++)
`else
        for (int b = 8; b >= 0; b--)
`endif
            if (bank_hit(b, vc[b*8 +: 8], v, o))
                r = {1'b1, 6'((bank_base(b) | (o & bank_mask(b))) >> 14)};
        return {r, o[13:0]};
    endfunction

    // ---- CPU view
    logic [3:0]  c_view;
    logic [19:0] c_off;
    always_comb begin
        c_off = {c_addr[19:2], 2'b00};
        if (c_cpu) begin
            c_view = V_ARM7; c_off = {2'b00, c_addr[17:2], 2'b00};
        end else case (c_addr[23:21])
            3'd0: begin c_view = V_ABG;  c_off = {1'b0, c_addr[18:2], 2'b00}; end
            3'd1: begin c_view = V_BBG;  c_off = {3'b0, c_addr[16:2], 2'b00}; end
            3'd2: begin c_view = V_AOBJ; c_off = {2'b0, c_addr[17:2], 2'b00}; end
            3'd3: begin c_view = V_BOBJ; c_off = {3'b0, c_addr[16:2], 2'b00}; end
            default: begin c_view = V_LCDC; c_off = {c_addr[19:2], 2'b00}; end
        endcase
    end

    // ---- 2D view
    // g_off goes only to the resolver, so it clears only the block bits a bank of its view reads: bank_hit's offset
    // tests and the bank's mask stop below the bits a space's view wraps at (engine B BG 19:17, OBJ 19:18 or 19:17,
    // texture palette 19:17, ext-OBJ 19:14, ext-BG 19:16 are read by no bank of their view), except engine A ext-BG's
    // bit 15 (bank E's mask) and ext-OBJ's bit 13 (the offset bits the resolver passes through)
    logic [3:0]  g_view;
    logic [19:0] g_off;
    always_comb begin
        logic [2:0] sp;
        logic       e;
        sp = g_blk[17:15];
        e  = g_blk[14];
        g_off = {1'b0, g_blk[13:0], 5'd0};
        case (sp)
            SP_BG:     g_view = e ? V_BBG : V_ABG;
            SP_OBJ:    g_view = e ? V_BOBJ : V_AOBJ;
`ifdef VRAM_GOFF_MUT
            SP_BGEXT:  g_view = e ? V_BBGX : V_ABGX;                          // (mutant: bank E sees bit 15)
`else
            SP_BGEXT:  begin g_view = e ? V_BBGX : V_ABGX;   g_off[15] = 1'b0; end
`endif
            SP_OBJEXT: begin g_view = e ? V_BOBJX : V_AOBJX; g_off[13] = 1'b0; end
            SP_LCDC:   g_view = V_LCDC;
            SP_TEX:    g_view = V_TEX;
            SP_TPAL:   g_view = V_TPAL;
            default:   g_view = V_NONE;
        endcase
    end

    // ---- state machine
    typedef enum logic [3:0] { S_IDLE, S_GBLK, S_GZERO, S_CAP, S_CPU, S_CPUR, S_GRES, S_CRES, S_POST, S_RBLK, S_RFIL, S_WRES, S_PBLK, S_CBLK } st_t;
    st_t         st;
    localparam bit CBK = VR_CBLK && VR_RDB && RB_M10K && (!VR_PF || VR_PFS) && !VR_HIT;
    wire         c_blk = CBK && c_n8 && !c_we;
    logic        fb_q;          // the fill is a block's (VR_CWF answers a word before the fill ends: the next request may be a block)
`ifdef VRAM_CBLKN_MUT
    wire         fb = c_blk;                                             // (mutant: the kind of the request on c_* now)
`else
    wire         fb = CBK && fb_q;
`endif
    logic [20:0] res_q;         // the resolver's answer for the request taken (S_GRES, S_CRES)
    // A block's words leave one a clock with no gap: the ARM9's LDM takes a word two clocks after a late one, so a gap costs
    // more than the wait. The first word waits in r_q (b1) until the rest can follow from the line. In a fill that is once
    // cb_th words are in: they come 2 clk_mem apart (nds_sdram_mc's READs of one request), so word 7 at most
    // ceil(4 (7 - k) / 3) clk after word k, and it is read 6 - w clocks after the start (w: the block's first word)
    logic [2:0]  bc;            // the line's word being read (bc - 1 is in rb_q once bv)
    logic        bv, b1;
    wire  [3:0]  cb_th = res_q[4:2] == 3'd0 ? 4'd4 : res_q[4:2] == 3'd1 ? 4'd5 : 4'(res_q[4:2]) + 4'd3;
`ifdef VRAM_CBLKG_MUT
    wire         cb_go = CBK && (st == S_CBLK || (st == S_RFIL && fb && rb_w > res_q[4:2] && rb_w > bc));   // (mutant: as soon as there is a word)
`else
    wire         cb_go = CBK && (st == S_CBLK || (st == S_RFIL && fb && 4'(rb_w) >= cb_th && rb_w > bc));
`endif
    logic [2:0]  beat;          // words received (block)
    logic [31:0] w0, w1;               // a beat's two words
    logic [31:0] r_q;                  // the CPU's or the save port's read word
    assign c_rdata = r_q; assign sv_rdata = r_q; assign g_rdata = {w1, w0};
    assign c_wack = wb_ack;
    logic        cap_v;
    logic        cap_a0;        // the word's halfword: cap_pa is its word (a halfword index's bits 17:1)
    logic [15:0] cap_d;
    // Capture writes go in pairs: an even halfword is held until its odd
    // partner arrives, and the two leave as one 32-bit write (cap_w, the low
    // half in cap_pd: a new halfword is taken only with no word waiting, so the
    // held even one and a waiting word's low half are never both live). A line's 256 writes were each a request on the VRAM
    // port, 8 or more clocks apiece against the 3D ring's traffic: the
    // composite pass took 2,000-2,470 clocks instead of 526 and the line
    // went late (MKDS intro's dual-screen 3D, docs/2d-engine.md). An even
    // halfword whose partner does not follow within 4 clocks (a capture that
    // ends there, a changed address) is written alone.
    // CAP_CHAIN with CAP_DB 0 (the card): no lone halfwords. The 2D engine sends every captured line from pixel 0, in order
    // and an even number of them, so each word is its even half kept (cap_pd) and its odd half's arrival (cap_v); an even half
    // left over by a line cut short is replaced by the next one. No S_CAP, no 4-clock wait, no held-address compare.
    logic        cap_w, cap_p;
    logic [15:0] cap_pd;
    logic [16:0] cap_pa;
    logic [16:0] cap_wa;        // CAP_DB: the waiting word's address (else cap_pa)
    logic [15:0] cap_lo;        // CAP_DB: the waiting pair's low half (else cap_pd)
    wire  [16:0] cap_wq = CAP_DB ? cap_wa : cap_pa;
    wire  [15:0] cap_lq = CAP_DB ? cap_lo : cap_pd;
    logic [2:0]  cap_t;
    localparam bit CAP_PO = CAP_CHAIN && !CAP_DB;
    logic [20:2] va;
    logic        vwe, vblk;
    logic        vsv;           // the CPU states serve the save port
    logic [3:0]  vbe;
    logic [31:0] vwd;
    // up to two 2D blocks in flight: a block's request goes out while the
    // previous one's words still arrive (in order); CPU, capture and save
    // accesses and unmapped (zero) blocks wait until no block words are due
    localparam int BWW = $clog2(8 * VR_BF + 1);
    initial if (VR_BF != 2 && VR_BF != 4) $error("nds_vram: VR_BF %0d (2 or 4)", VR_BF);
    logic [BWW-1:0] bw_left;    // block words still to come
    // the next block word is the second of a pair: bw_left's bit 0 (a block adds 8 words, each word takes one: the
    // flip-flop that toggled per word held the same bit)
`ifdef VRAM_BWODD_MUT
    wire         bw_odd = bw_left[1];   // (mutant)
`else
    wire         bw_odd = bw_left[0];
`endif
    logic        bw_acc;        // a block request was accepted this cycle
    logic        post_p, post_d; // VR_POST: a posted word may still be in the FIFO: nothing reads VRAM yet
    // VR_PF: prefetch words are still to come (they come before any later block's): 8 - pf_w of them, pf_w counting
    // them from 0. A 4-bit count of the words left held the same (pf_left: unused, the proof's view of that count)
    logic        pf_on;
    logic [2:0]  pf_w;
    wire  [3:0]  pf_left = pf_on ? 4'd8 - {1'b0, pf_w} : 4'd0;
    // (VR_PF: at most two blocks out; prefetch and block words are both due only with a whole block behind it)
    wire         g_go = g_req && (VR_PF && pf_on ? bw_left == '0 : bw_left <= BWW'((VR_HB ? 4 : 8) * (VR_BF - 1))) && (VR_PASS || !post_p);
    logic [19:5] pr_lo, pr_hi;   // VR_PASS: the 8-word lines of the words posted while post_p is set
    // res_q's line below pr_lo / above pr_hi: one compare each serves pr_hit and, without VR_PDRAIN (pd_l is res_q's
    // line then), the range's update below
    localparam int EPN = VR_EP != 0 ? VR_EP : 1;
    // (vectors and one generate block a group: Quartus 25.1's elaborator crashed on the unpacked arrays with their loop and
    // function when VR_EP was not 0, nds-fit #4346)
    logic [EPN-1:0]        ep_v;           // VR_EP: a group's words may still be in the FIFO
    logic [EPN-1:0][19:5]  ep_lo, ep_hi;
    wire  [EPN-1:0]        ep_hr, ep_hp;   // the line of res_q / of the DMA's prefetch is in the group's range
    wire         r_blo = res_q[19:5] < pr_lo, r_ahi = res_q[19:5] > pr_hi;
`ifdef VRAM_PRCMP_MUT
    wire         pr_hit = post_p && !r_blo && res_q[19:5] < pr_hi;      // (mutant: the line at pr_hi misses)
`else
    wire         pr_hit = VR_EP != 0 ? |ep_hr : post_p && !r_blo && !r_ahi;
`endif
    logic [19:5] bt [VR_BF];     // VR_PASS: the lines of the last VR_BF blocks (in flight while bw_left != 0)
    logic        bt_m;
    always_comb begin
        bt_m = 1'b0;
`ifdef VRAM_BT2_MUT
        for (int i = 0; i < 2; i++) bt_m |= res_q[19:5] == bt[i];        // (mutant: only the last two blocks' lines)
`else
        for (int i = 0; i < VR_BF; i++) bt_m |= res_q[19:5] == bt[i];
`endif
    end
    wire         bt_hit = bw_left != '0 && bt_m;
    localparam bit PS  = VR_PF && VR_PFS;
    localparam bit RBM = RB_M10K && (!VR_PF || PS) && !VR_HIT;
    (* ramstyle = RBM ? "M10K, no_rw_check" : "MLAB, no_rw_check" *) logic [31:0] rb [16];
    logic [31:0] rb_q;           // RB_M10K: rb's registered read
    logic [31:0] rb_a, rb_h;     // the word S_CRES / VR_HIT's S_IDLE answer with  // VR_RDB: the read line (MLAB: an M10K here was the 309th of 308 with MKDS's G3D_SL 9; read in S_IDLE, written in S_RBLK); {way, word}: one write site in every setting (a second, or an index wider than the array, built it from flip-flops: #2050, #2052)
    logic [19:5] lt [2];         // the ways' lines (VR_PF: way 1 too)
    logic        lv [2];         // a way is valid
    logic        rb_inv;         // a write came during the fill
    logic [2:0]  rb_w;
    logic        cur, fw, rd_dma; // VR_PF: the way the last read used, the way a fill writes, the fill is a DMA's
    logic        pf_req, pf_way, pf_inv;
    function automatic logic [3:0] rbi(input logic wy, input logic [2:0] w);
        return {VR_PF && wy, w};
    endfunction
    // VR_PFR: the DMA's prefetch goes past posted words that are not in its line's range (as a miss does with VR_RFIX bit 1).
    // With !post_p a VRAM -> VRAM copy never prefetched: its own writes keep the FIFO from emptying
    wire  [19:5] pf_l   = VR_PFS ? {lt[pf_way][19:6], pf_way} : lt[pf_way];
`ifdef VRAM_PFR_MUT
    wire         pf_hit = 1'b0;                                            // (mutant: it passes a posted word of its own line)
`else
    wire         pf_hit = VR_EP != 0 ? |ep_hp : post_p && pf_l >= pr_lo && pf_l <= pr_hi;
`endif
    // VR_PFS: set 0 is compared with res_q + bit 5 (L+1's tag when L is odd, L's own when it is even), set 1 with res_q
    wire  [19:6] p_nt = res_q[19:6] + 14'(res_q[5]);
    wire         p_e0 = lt[0][19:6] == p_nt, p_e1 = lt[1][19:6] == res_q[19:6];
    logic        rb_col;         // VR_PFS: the registered read was taken in the clock a write went to its word
    wire         p_h = !rb_col && (res_q[5] ? lv[1] && p_e1 : lv[0] && p_e0);
    wire  [1:0]  lhit = PS ? {res_q[5] && p_h, !res_q[5] && p_h}
                           : {VR_PF && lv[1] && lt[1] == res_q[19:5], lv[0] && lt[0] == res_q[19:5]};
    wire         lh = PS ? res_q[5] : VR_PF && lhit[1];
    wire  [19:5] l_nx = res_q[19:5] + 15'd1;
    // VR_PF: L+1 for a DMA read of L into the other way w, unless it is there or asked for already. The request
    // takes w's tag at once (lv 0): the pending line is lt[pf_way]; none while prefetch words are due
    function automatic logic pf_want(input logic w);
        return !pf_on && ((PS ? !(w ? p_e1 : p_e0) : lt[w] != l_nx) || (!lv[w] && !pf_req));
    endfunction
    wire         any_w;

    // One resolver for both, registered: a request waits one clock in S_GRES or
    // S_CRES for its answer (known difference, docs/ds-rules.md). g_ack does not
    // depend on the answer, so the fabric's address and the block ports no longer
    // reach g_ack through the bank match (#1323 -1.01 ns to va, -0.46 to q_blk).
    // A block is taken with g_ack, so its source may change after that (nds_blk_arb).
    logic [20:0] res;
    logic        wb_v, wb_p;     // VR_WB: the buffer holds a write; the post in S_POST is the buffer's
    logic [3:0]  wb_view;
    logic [19:2] wb_off;
    logic [3:0]  wbs_view;       // the buffer's view and offset as the resolver reads them (VRQ: from q_meta at q_hd)
    logic [19:2] wbs_off;
    logic [31:0] wb_d;
    wire         c_pbe  = c_be == 4'hF || (VR_PH && (c_be == 4'b0011 || c_be == 4'b1100));   // a write that can be posted
    wire         c_full = VR_POST && c_req && c_we && c_pbe;
    logic [1:0]  wb_he;
    localparam integer QW = VR_WBQ > 1 ? $clog2(VR_WBQ) : 1;
    logic [QW:0] wq_n;           // VR_WBQ: words queued behind the buffer's (the buffer holds the oldest)
    logic [QW-1:0] wq_rd, wq_wr;
    logic          wq_e, wq_f;   // the queue is empty / holds VR_WBQ words (read only with wb_v)
    localparam int WQ_DATA_W = WQ_FE && VR_WBQ != 0 ? 40 : 56;
    (* ramstyle = WQ_FE ? "M10K, no_rw_check" : "MLAB, no_rw_check" *) logic [WQ_DATA_W-1:0] wq [VR_WBQ > 0 ? VR_WBQ : 1];
    logic [55:0] wq_q;           // the queue's head word (read only when wq_n != 0, into the buffer)
    localparam bit Q1 = VRQ && WQ_FE && VR_WBQ != 0 && VR_HPAIR && VR_WB && VR_POST && VR_PH;
    logic [39:0] q_rq;           // VRQ: the head slot's word (the rising-edge read at q_hd)
    logic        q_we;           // VRQ: a write into the tail slot this clock, its lanes
    logic [3:0]  q_ben;
    generate if (Q1) begin : g_vrq
        logic [4:0]  q_hd, q_nx, q_tl;     // the buffer's slot, the one behind it (q_hd + 1), the next free one
        // q_meta: a posted word's view and offset in 20 bits (one MLAB): CPU writes have views 0-5, and only LCDC's
        // offset has bit 19, so view code 6 is LCDC with bit 19 set
        (* ramstyle = "MLAB, no_rw_check" *) logic [19:0] q_meta [32];
        wire         m_19 = push_d[55:52] == V_LCDC && push_d[51];
        wire  [19:0] m_wd = {m_19 ? 3'd6 : push_d[54:52], push_d[50:34]};
        wire  [19:0] m_rd = q_meta[q_nx];
`ifdef VRAM_VRQM_MUT
        wire  [21:0] m_dec = {1'b0, m_rd[19:17], 1'b0, m_rd[16:0]};                  // (mutant: code 6 not decoded)
`else
        wire  [21:0] m_dec = m_rd[19:17] == 3'd6 ? {V_LCDC, 1'b1, m_rd[16:0]} : {1'b0, m_rd[19:17], 1'b0, m_rd[16:0]};
`endif
        // the buffer's word is q_meta[q_hd] whenever wb_v: every push writes q_meta[q_tl] (into an empty buffer q_tl is
        // q_hd; with a pop and an empty queue q_tl is q_nx, the next q_hd), and a pop from the queue moves q_hd to q_nx,
        // whose entry the buffer loaded. The resolver reads it there (aa-grind 2026-12-19: no 22-bit copy and load mux)
`ifdef VRAM_QHD_MUT
        wire  [19:0] m_hd = q_meta[q_nx];                                               // (mutant: the word behind)
`else
        wire  [19:0] m_hd = q_meta[q_hd];
`endif
        assign {wbs_view, wbs_off} = m_hd[19:17] == 3'd6 ? {V_LCDC, 1'b1, m_hd[16:0]} : {1'b0, m_hd[19:17], 1'b0, m_hd[16:0]};
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && wb_v && {wbs_view, wbs_off} != {wb_view, wb_off})
            $error("nds_vram VRQ: q_meta at the head %h_%h, the buffer's view/offset %h_%h", wbs_view, wbs_off, wb_view, wb_off);
`endif
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && wb_push && (push_d[55:52] > V_ARM7 || (push_d[55:52] != V_LCDC && push_d[51])))
            $error("nds_vram VRQ: a posted word's view %0d / offset bit 19 %b does not fit q_meta's code", push_d[55:52], push_d[51]);
`endif
        // the lanes {c_wdata[31:16], c_be[2], 000, c_wdata[15:0], c_be[0], 000}: a staged half's own enable is 1 and
        // the other's 0; a pair's second half and a full word set theirs
        wire  [39:0] q_wd = {c_wdata[31:16], c_be[2], 3'd0, c_wdata[15:0], c_be[0], 3'd0};
        always_ff @(posedge clk) begin
            if (wb_push) q_meta[q_tl] <= m_wd;
            if (rst) begin q_hd <= 5'd0; q_nx <= 5'd1; q_tl <= 5'd0; end
            else begin
                if (wb_push) q_tl <= q_tl + 5'd1;
`ifdef VRAM_VRQ_MUT
                if (wb_pop) begin q_hd <= q_nx + 5'd1; q_nx <= q_nx + 5'd2; end   // (mutant: a slot skipped)
`else
                if (wb_pop) begin q_hd <= q_nx; q_nx <= q_nx + 5'd1; end
`endif
            end
        end
`ifdef ALTERA_RESERVED_QIS
        assign wq_q = {m_dec, 34'd0};                  // (wb_d / wb_he unread: VRQ posts q_rq)
`else
        assign wq_q = {m_dec, wq[wq_rd][33:0]};        // (simulation: the old queue's data, for the check below)
`endif
`ifdef ALTERA_RESERVED_QIS
        altsyncram #(
            .operation_mode                     ("DUAL_PORT"),
            .ram_block_type                     ("M10K"),
            .intended_device_family             ("Cyclone V"),
            .width_a                            (40),
            .widthad_a                          (5),
            .numwords_a                         (32),
            .width_b                            (40),
            .widthad_b                          (5),
            .numwords_b                         (32),
            .width_byteena_a                    (4),
            .byte_size                          (10),
            .outdata_reg_b                      ("UNREGISTERED"),
            .address_reg_b                      ("CLOCK0"),
            .address_aclr_b                     ("NONE"),
            .read_during_write_mode_mixed_ports ("DONT_CARE"),
            .power_up_uninitialized             ("FALSE"),
            .lpm_type                           ("altsyncram")
        ) u_q (
            .clock0    (clk),
            .address_a (q_tl),
            .data_a    (q_wd),
            .wren_a    (q_we),
            .byteena_a (q_ben),
            .address_b (q_hd),
            .q_b       (q_rq)
        );
`else
        logic [39:0] q_mem [32];
        always_ff @(posedge clk) begin
            if (q_we) for (int k = 0; k < 4; k++) if (q_ben[k]) q_mem[q_tl][10 * k +: 10] <= q_wd[10 * k +: 10];
            // a read of the slot written at the same edge is undefined (mixed ports DONT_CARE): inverted here
            q_rq <= q_we && q_tl == q_hd ? ~q_mem[q_hd] : q_mem[q_hd];
        end
`endif
        // VRQ: q_tl - q_hd is wb_v + wq_n and q_nx is q_hd + 1, so with wb_v (every reader's) the queue's count is
        // q_tl - q_nx (at most VR_WBQ = 16 of 32 slots; aa-grind 2026-12-19: no counter of its own)
        assign wq_e = q_tl == q_nx;
`ifdef VRAM_WQF_MUT
        assign wq_f = q_tl[3:0] == q_nx[3:0];                                          // (mutant: an empty queue full)
`else
        assign wq_f = VR_WBQ == 16 ? q_tl[3:0] == q_nx[3:0] && q_tl[4] != q_nx[4] : 5'(q_tl - q_nx) == 5'(VR_WBQ);
`endif
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst && wb_v && 5'(q_tl - q_nx) != 5'(wq_n))
            $error("nds_vram VRQ: queue count %0d, slots %0d", wq_n, 5'(q_tl - q_nx));
`endif
    end else if (WQ_FE && VR_WBQ != 0) begin : g_wqfe
        assign {wbs_view, wbs_off} = {wb_view, wb_off};
        // The head index and writes change on the rising edge. The metadata
        // settles before the buffer loads the full record on the next edge.
        (* ramstyle = "MLAB, no_rw_check" *) logic [15:0] wq_meta [VR_WBQ];
        logic [39:0] data_q;
        always_ff @(posedge clk) if (wq_push) wq_meta[wq_wr] <= push_d[55:40];
        always_ff @(negedge clk) data_q <= wq[wq_rd
`ifdef VRAM_WQFE_MUT
            + 1'b1
`endif
            ];
        assign wq_q = {wq_meta[wq_rd], data_q};
        assign wq_e = wq_n == '0; assign wq_f = wq_n == (QW+1)'(VR_WBQ);
    end else begin : g_wqml
        assign wq_q = wq[wq_rd];
        assign {wbs_view, wbs_off} = {wb_view, wb_off};
        assign wq_e = wq_n == '0; assign wq_f = wq_n == (QW+1)'(VR_WBQ);
    end endgenerate
    // a word may enter the buffer or the queue this clock (wb_push): the buffer is empty or the queue has room
    wire         wb_room = !wb_v || (VR_WBQ != 0 && !wq_f);
    wire         wb_take = VR_WB && c_full && !c_ack && wb_room;
    // VR_HPAIR: the staged half {view, word, data, halves}; a write of the other half of that word merges with it
    logic        hp_v;
    logic [3:0]  hp_view;
    logic [19:2] hp_off;
    logic [15:0] hp_d;           // the staged half's 16 bits (posted alone in both halves, its enable picks one)
    // the staged half's enables {high, low}: a staged write is a halfword (c_half), so they are {hp_hi, !hp_hi}
    logic        hp_hi;
`ifdef VRAM_HPHE_MUT
    wire  [1:0]  hp_he = {hp_hi, hp_hi};    // (mutant)
`else
    wire  [1:0]  hp_he = {hp_hi, !hp_hi};
`endif
    logic [2:0]  hp_t;
    wire         c_wr   = VR_WB && c_full && !c_ack;                       // a write waiting for its ack
    wire         c_half = c_be == 4'b0011 || c_be == 4'b1100;
    wire         hp_cmp = hp_v && c_half && {c_be[2], c_be[0]} == ~hp_he && c_view == hp_view && c_off[19:2] == hp_off;
    wire         hp_due = hp_v && (hp_t == 3'd7 || (c_req && !c_ack && !c_we));  // waited long enough, or a read waits
    // what enters the buffer / queue (wb_push) and whether the request is acked (wb_ack)
    logic        wb_push, wb_ack, hp_stage;
    logic [55:0] push_d;
    always_comb begin
        wb_push = wb_take; wb_ack = wb_take; hp_stage = 1'b0;
        push_d = {c_view, c_off[19:2], c_wdata, c_be[2], c_be[0]};
        q_we = 1'b0; q_ben = 4'hF;
        if (VR_HPAIR) begin
            wb_push = 1'b0; wb_ack = 1'b0;
            if (c_wr && hp_cmp) begin             // the pair: one full word
                wb_push = wb_room; wb_ack = wb_room;
                push_d = {hp_view, hp_off, hp_he[1] ? hp_d : c_wdata[31:16], hp_he[0] ? hp_d : c_wdata[15:0], 2'b11};
                q_we = wb_room; q_ben = {c_be[2], c_be[2], c_be[0], c_be[0]};   // (VRQ: its own half's lanes)
            end else if (hp_v && (c_wr || hp_due)) begin   // the staged half alone (a write waits a clock behind it)
                wb_push = wb_room;
                push_d = {hp_view, hp_off, hp_d, hp_d, hp_he};
            end else if (c_wr && c_half) begin    // staged: acked now, no room needed
                wb_ack = 1'b1; hp_stage = 1'b1;
                q_we = 1'b1;                      // (VRQ: into the tail slot, which nothing else takes until its push)
            end else if (c_wr) begin
                wb_push = wb_room; wb_ack = wb_room;
                q_we = wb_room;
            end
        end
    end
    // the buffer's word leaves: posted (S_POST's ack) or dropped unmapped (S_WRES)
    wire         wb_pop  = VR_WB && wb_v && ((st == S_POST && wb_p && cw_post && cw_ack) || (st == S_WRES && !res_q[20]));
    // The words acked into the buffer, the queue and the half stage find their bank (res) when they leave, against VRAMCNT
    // as it is then. A DS write lands in the bank of its own time, so nds_io holds a VRAMCNT write (no ack, not applied)
    // while any of them waits: they leave under the VRAMCNT they were acked under. Without it a word acked before the
    // game's next VRAMCNT write went to the new map or was dropped (KH 358/2 Days writes a lock-on corner's texture
    // palette through LCDC and maps bank G back at once: that corner drew black, 2026-12-18; sim/ds/vram_order.sh)
`ifdef VRAM_BUSY_MUT
    assign wb_busy = VR_WB && wb_v;                                       // (mutant: the staged half not counted)
`else
    assign wb_busy = VR_WB && (wb_v || (VR_HPAIR && hp_v));
`endif
    generate if (VR_GSPL) begin : g_spl
        logic [3:0]  a_view;
        logic [19:0] a_off;
        always_comb begin                                                 // (as g_view / g_off, the 2D spaces alone)
            a_off = {1'b0, g_ablk[13:0], 5'd0};
            case (g_ablk[17:15])
                SP_BG:     a_view = g_ablk[14] ? V_BBG : V_ABG;
                SP_OBJ:    a_view = g_ablk[14] ? V_BOBJ : V_AOBJ;
                SP_BGEXT:  begin a_view = g_ablk[14] ? V_BBGX : V_ABGX;   a_off[15] = 1'b0; end
                SP_OBJEXT: begin a_view = g_ablk[14] ? V_BOBJX : V_AOBJX; a_off[13] = 1'b0; end
                default:   a_view = V_LCDC;
            endcase
        end
`ifdef VRAM_GSPLP_MUT
        wire [20:0] res_b = resolve(vramcnt, V_TEX, {1'b0, g_bblk[13:0], 5'd0});                    // (mutant: palettes as textures)
`else
        wire [20:0] res_b = resolve(vramcnt, g_bblk[17:15] == SP_TPAL ? V_TPAL : V_TEX, {1'b0, g_bblk[13:0], 5'd0});
`endif
        wire [20:0] res_a = resolve(vramcnt, a_view, a_off);
        wire [20:0] res_c = resolve(vramcnt, VR_WB && wb_v ? wbs_view : c_view, VR_WB && wb_v ? {wbs_off, 2'b00} : c_off);
`ifdef VRAM_GSPLA_MUT
        assign res = g_a ? res_a : g_b ? res_b : res_c;                   // (mutant: the 2D block's answer whoever goes first)
`else
        assign res = g_b ? res_b : g_a ? res_a : res_c;
`endif
`ifndef SYNTHESIS
        always_ff @(posedge clk) if (!rst) begin
            if (g_req != (g_a || g_b) || (g_req && g_blk != (g_b ? g_bblk : g_ablk))) $error("nds_vram VR_GSPL: g_* is neither side's request");
            if (g_a && g_ablk[17:15] > SP_LCDC) $error("nds_vram VR_GSPL: a 2D block in the 3D's space %0d", g_ablk[17:15]);
            if (g_b && g_bblk[17:15] != SP_TEX && g_bblk[17:15] != SP_TPAL) $error("nds_vram VR_GSPL: a 3D block in space %0d", g_bblk[17:15]);
        end
`endif
    end else begin : g_one
        assign res = resolve(vramcnt, g_req ? g_view : VR_WB && wb_v ? wbs_view : c_view,
                             g_req ? g_off : VR_WB && wb_v ? {wbs_off, 2'b00} : c_off);
    end endgenerate
    wire         hit0 = VR_HIT && VR_RDB && st == S_IDLE && !g_req && !(VR_WB && wb_v) && !(VR_HPAIR && hp_v) && c_req && !c_ack && !c_we
                        && !VR_PF && res[20] && lv[0] && lt[0] == res[19:5];

    assign g_ack = st == S_IDLE && g_go;
    // the block's space at its accept (g_blk may change after g_ack): a 3D texture / palette block (TX_HURRY)
    logic g_tex;
    always_ff @(posedge clk) if (g_ack) g_tex <= g_blk[17:15] == SP_TEX || g_blk[17:15] == SP_TPAL;
    logic [1:0] g_wq;
    always_ff @(posedge clk) if (g_ack) g_wq <= G2D_CWF || VR_HB ? g_word : 2'd0;
    logic g_hq;
    always_ff @(posedge clk) if (g_ack) g_hq <= VR_HB && g_half;
    assign vm_half = st == S_GBLK && g_hq;
    assign vm_tex = st == S_GBLK && g_tex;
    assign bw_acc = st == S_GBLK && vm_ack;
    wire cw_pair = CAP_CHAIN && cap_v && (CAP_PO || cap_w);
    wire cw_post = VR_POST && st == S_POST && !cw_pair;
    assign cw_valid = cw_pair || cw_post;
    assign cw_addr  = cw_pair ? {7'd0, cap_wq} : {6'd0, res_q[19:2]};
    // WBP (VR_WB with VR_POST): every postable write is c_full and waits in S_IDLE for the buffer, so S_CRES never sees
    // one and S_POST is only S_WRES's, the buffer's (wb_p): the post's data and enables are the buffer's alone
    localparam bit WBP = VR_WB && VR_POST;
`ifdef VRAM_WBP_MUT
    wire         wb_sel = VR_WB && wb_p && !(st == S_POST && cw_he == 2'b01);             // (mutant: low-half posts take c_wdata)
    assign cw_data  = cw_pair ? {cap_d, cap_lq} : wb_sel ? wb_d : c_wdata;
`else
    assign cw_data  = cw_pair ? {cap_d, cap_lq} : Q1 ? {q_rq[39:24], q_rq[19:4]} : WBP || (VR_WB && wb_p) ? wb_d : c_wdata;
`endif
    assign cw_he    = !VR_PH || cw_pair ? 2'b11 : Q1 ? {q_rq[23], q_rq[3]} : WBP || (VR_WB && wb_p) ? wb_he : {c_be[2], c_be[0]};
`ifndef SYNTHESIS
    // VRQ's check: in S_POST the head slot's word is the one the buffer had (the enabled halves, and the enables)
    always_ff @(posedge clk) if (Q1 && !rst && cw_post &&
            ({q_rq[23], q_rq[3]} !== wb_he || (wb_he[1] && q_rq[39:24] !== wb_d[31:16]) || (wb_he[0] && q_rq[19:4] !== wb_d[15:0])))
        $error("nds_vram VRQ: the head slot %h is not the buffer's word %h (enables %b)", q_rq, wb_d, wb_he);
`endif
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (WBP && !rst && st == S_POST && !wb_p)
        $error("nds_vram WBP: S_POST without the buffer's word");
    always_ff @(posedge clk) if (WBP && !rst && st == S_CRES && c_we && c_pbe)
        $error("nds_vram WBP: a postable write in S_CRES");
`endif
    assign cap_ready = CAP_PO ? !cap_v : CAP_DB && !cap_addr[0] ? !cap_p : !cap_v && (!cap_p || (cap_addr[0] && cap_addr[17:1] == cap_pa));

    always_ff @(posedge clk) begin
        g_rvalid <= 1'b0;
        c_ack <= 1'b0; c_rv <= 1'b0;
        sv_ack <= 1'b0;
        if (CAP_PO) begin
            if (cap_we && cap_ready) begin
`ifdef VRAM_CAPPO_MUT
                cap_pd <= cap_data;                                // (mutant: the odd half in both)
`else
                if (!cap_addr[0]) cap_pd <= cap_data;
`endif
                cap_pa <= cap_addr[17:1]; cap_d <= cap_data; cap_v <= cap_addr[0];
            end
        end else if (cap_we && cap_ready) begin
            if (!cap_addr[0]) begin cap_p <= 1'b1; cap_pa <= cap_addr[17:1]; cap_pd <= cap_data; cap_t <= 3'd0; end
            else begin
                cap_v <= 1'b1; cap_pa <= cap_addr[17:1]; cap_wa <= cap_addr[17:1]; cap_lo <= cap_pd; cap_a0 <= 1'b1; cap_d <= cap_data;   // (cap_pa unchanged with a pair)
                cap_w <= cap_p; cap_p <= 1'b0;
            end
        end else if (cap_p) begin
            cap_t <= cap_t + 3'd1;
            if (cap_t == 3'd4 && !cap_v) begin
                cap_v <= 1'b1; cap_wa <= cap_pa; cap_a0 <= 1'b0; cap_d <= cap_pd; cap_w <= 1'b0; cap_p <= 1'b0;
            end
        end
        if (cw_pair && cw_ack) cap_v <= 1'b0;
        // block words: pairs to the 2D engine
        bw_left <= bw_left + (bw_acc ? (g_hq ? BWW'(4) : BWW'(8)) : '0) - (vm_rvalid && bw_left != '0 && !pf_on ? BWW'(1) : '0);
        if (VR_PF && vm_rvalid && pf_on) begin    // the prefetch's words (before any later block's)
            pf_w <= pf_w + 3'd1;
`ifdef VRAM_PFON_MUT
            if (pf_w == 3'd6) begin pf_on <= 1'b0; lv[pf_way] <= !pf_inv; end   // (mutant: a word early)
`else
            if (pf_w == 3'd7) begin pf_on <= 1'b0; lv[pf_way] <= !pf_inv; end   // its last word
`endif
        end
        if (vm_rvalid && bw_left != 5'd0 && !pf_on) begin
            if (!bw_odd) w0 <= vm_rdata;
            else begin g_rvalid <= 1'b1; w1 <= vm_rdata; end
        end
        if (st == S_IDLE) res_q <= res;
        if (bw_acc) begin bt[0] <= va[19:5]; for (int i = 1; i < VR_BF; i++) bt[i] <= bt[i - 1]; end
        if (hit0) begin c_ack <= 1'b1; r_q <= rb_h; end
        if (wb_ack) c_ack <= 1'b1;
        if (VR_HPAIR) begin
            if (hp_stage) begin
                hp_v <= 1'b1; hp_view <= c_view; hp_off <= c_off[19:2]; hp_d <= c_be[2] ? c_wdata[31:16] : c_wdata[15:0]; hp_hi <= c_be[2]; hp_t <= 3'd0;
            end else if (hp_v && wb_push) hp_v <= 1'b0;       // merged or posted alone
            else if (hp_v && hp_t != 3'd7) hp_t <= hp_t + 3'd1;
        end
        // the buffer: filled by a write when it is empty or its word leaves with none queued, else from the queue
        if (wb_push && (!wb_v || (wb_pop && wq_e))) begin
            wb_v <= 1'b1; {wb_view, wb_off, wb_d, wb_he} <= push_d;
        end else if (VR_WBQ != 0 && wb_pop && !wq_e) {wb_view, wb_off, wb_d, wb_he} <= wq_q;
        else if (wb_pop) wb_v <= 1'b0;
        if (VR_WBQ != 0) begin
            if (wb_push && wb_v && !(wb_pop && wq_e)) wq_wr <= wq_wr + 1'b1;
            if (wb_pop && !wq_e) wq_rd <= wq_rd + 1'b1;
            wq_n <= wq_n + (wb_push && wb_v && !(wb_pop && wq_n == '0) ? 1'b1 : 1'b0) - (wb_pop && wq_n != '0 ? 1'b1 : 1'b0);
        end
        if (rst) begin
            st <= S_IDLE; cap_v <= 1'b0; cap_p <= 1'b0; bw_left <= '0; wb_v <= 1'b0; wb_p <= 1'b0;
            wq_n <= '0; wq_rd <= '0; wq_wr <= '0; hp_v <= 1'b0;
            pf_on <= 1'b0; pf_req <= 1'b0; cur <= 1'b0;
        end else case (st)
            S_IDLE: begin
                beat <= 3'd0;
                if (g_req) begin
                    if (g_go) st <= S_GRES;
                end else if (VR_WB && wb_v) st <= S_WRES;                // the buffer first (posted: no port use)
                else if (VR_WB && c_full) ;                               // waits for the buffer
                else if (VR_HPAIR && hp_v) ;                              // reads and the rest wait for the staged half
                // posted: no port use (with VR_WB and VR_POST every such write is c_full and waits above: not reached)
`ifdef VRAM_PWDEAD_MUT
                else if (VR_PASS && bw_left != 5'd0 && c_req && !c_ack && c_we) st <= S_CRES;   // (mutant: any write, c_pbe or not)
`else
                else if (VR_PASS && !(VR_WB && VR_POST) && bw_left != 5'd0 && c_req && !c_ack && c_we && c_pbe) st <= S_CRES;
`endif
                else if (bw_left != 5'd0) begin if (VR_HITB && VR_RDB && c_req && !c_ack && !c_we && !hit0) st <= S_CRES; end
                else if (VR_PF && pf_on) begin if (c_req && !c_ack) st <= S_CRES; end   // (a hit, or it waits there)
                else if (!CAP_PO && cap_v && !cw_pair) begin
                    // capture writes go to banks A-D through their LCDC addresses
                    st <= S_CAP; va <= cap_wq; vwe <= 1'b1; vblk <= 1'b0;
                    vbe <= cap_w ? 4'b1111 : cap_a0 ? 4'b1100 : 4'b0011; vwd <= cap_w ? {cap_d, cap_lq} : {cap_d, cap_d};
                end else if (c_req && !c_ack && !hit0) st <= S_CRES;
                else if (VR_PF && pf_req && (VR_PFR ? !pf_hit : !post_p)) begin
                    st <= S_PBLK; va <= PS ? {lt[pf_way][19:6], pf_way, 3'd0} : {lt[pf_way], 3'd0}; vwe <= 1'b0; vblk <= 1'b1; vsv <= 1'b0; pf_inv <= 1'b0;
                end
                else if (sv_req && !sv_ack) begin
                    st <= S_CPU; va <= sv_addr; vwe <= sv_we; vblk <= 1'b0; vbe <= sv_be; vwd <= sv_wdata;
                    vsv <= 1'b1;
                end
            end
            S_GRES:
                if (VR_PASS && res_q[20] && pr_hit) ;      // its words may still be in the FIFO
                else if (res_q[20]) begin
                    st <= S_GBLK; va <= {res_q[19:5], G2D_CWF || VR_HB ? g_wq : 2'd0, 1'b0}; vwe <= 1'b0; vblk <= 1'b1;
                end else if (bw_left == 5'd0) st <= S_GZERO;     // (in order, after the blocks in flight)
            S_CRES:
                if (!res_q[20]) begin
                    r_q <= 32'd0; c_rv <= c_blk && res_q[4:2] == 3'd7;
                    if (c_blk && res_q[4:2] != 3'd7) st <= S_CBLK;
                    else begin c_ack <= 1'b1; st <= S_IDLE; end
                end
                else if (VR_POST && !WBP && c_we && c_pbe) begin
                    if (!(VR_PASS && bt_hit)) st <= S_POST;   // not into a line a block still reads
                    else if (VR_YIELD && g_req) st <= S_IDLE;
                end
                else if (VR_RDB && !c_we && |lhit) begin
                    r_q <= rb_a; c_rv <= c_blk && res_q[4:2] == 3'd7;
                    if (c_blk && res_q[4:2] != 3'd7) st <= S_CBLK;
                    else begin c_ack <= 1'b1; st <= S_IDLE; end
                    cur <= lh;
                    if (VR_PF && c_dma && pf_want(!lh)) begin
                        pf_req <= 1'b1; lv[!lh] <= 1'b0; pf_way <= !lh;
                        if (!PS) lt[!lh] <= l_nx; else if (lh) lt[0] <= {p_nt, 1'b0}; else lt[1] <= {res_q[19:6], 1'b1};
                    end
                end
                else if (VR_PF && pf_on) begin if (VR_YIELD && g_req) st <= S_IDLE; end   // the port's words are the prefetch's
                else if (VR_HITB && bw_left != 5'd0) begin if (VR_YIELD && g_req) st <= S_IDLE; end  // a miss: after the block words
`ifdef VRAM_RFIXB_MUT
                else if ((VR_RFIX & 2) != 0 ? 1'b0 : post_p) begin if (VR_YIELD && g_req) st <= S_IDLE; end   // (mutant: never waits)
`else
                else if ((VR_RFIX & 2) != 0 ? pr_hit : post_p) begin if (VR_YIELD && g_req) st <= S_IDLE; end
`endif
                else if (VR_RDB && !c_we) begin
                    st <= S_RBLK; va <= {res_q[19:5], 3'd0}; vwe <= 1'b0; vblk <= 1'b1; vsv <= 1'b0; rb_w <= 3'd0; rb_inv <= 1'b0;
                    fw <= PS ? res_q[5] : VR_PF && !cur; rd_dma <= c_dma; fb_q <= c_blk; pf_req <= 1'b0;   // (asked again at the fill's end)
                end
                else begin
                    st <= S_CPU; va <= res_q[19:2]; vwe <= c_we; vblk <= 1'b0; vbe <= c_be; vwd <= c_wdata;
                    vsv <= 1'b0;
                end
            S_POST: if (cw_post && cw_ack) begin
                if (WBP || wb_p) wb_p <= 1'b0; else c_ack <= 1'b1;   // (wb_pop: the buffer's word)
                st <= S_IDLE;
            end else if (VR_YIELD && g_req) begin wb_p <= 1'b0; st <= S_IDLE; end   // (wb_v stays: S_WRES again)
            S_WRES:                                                       // VR_WB: the buffer's word
                if (!res_q[20]) st <= S_IDLE;                            // unmapped: dropped (wb_pop)
                else if (!bt_hit) begin wb_p <= 1'b1; st <= S_POST; end
                else if (VR_YIELD && g_req) st <= S_IDLE;
            S_RBLK: if (vm_ack) st <= S_RFIL;
            S_RFIL: if (vm_rvalid) begin
                rb_w <= rb_w + 3'd1;
                if (rb_w == res_q[4:2]) r_q <= vm_rdata;
`ifdef VRAM_CBLKF_MUT
                c_rv <= fb && rb_w == 3'd7;                              // (mutant: a word more at the fill's end)
`else
                c_rv <= fb && rb_w == 3'd7 && res_q[4:2] == 3'd7;
`endif
                if (fb ? rb_w == 3'd7 && res_q[4:2] == 3'd7 : VR_CWF ? rb_w == res_q[4:2] : rb_w == 3'd7) c_ack <= 1'b1;
                if (rb_w == 3'd7) begin
                    lv[fw] <= !rb_inv; st <= fb && res_q[4:2] != 3'd7 ? S_CBLK : S_IDLE;
                    if (!PS) lt[fw] <= res_q[19:5]; else if (fw) lt[1] <= {res_q[19:6], 1'b1}; else lt[0] <= {p_nt, 1'b0};
                    cur <= fw;
                    if (VR_PF && rd_dma && pf_want(!fw)) begin
                        pf_req <= 1'b1; lv[!fw] <= 1'b0; pf_way <= !fw;
                        if (!PS) lt[!fw] <= l_nx; else if (fw) lt[0] <= {p_nt, 1'b0}; else lt[1] <= {res_q[19:6], 1'b1};
                    end
                end
            end
            S_GBLK: if (vm_ack) st <= S_IDLE;     // the words follow (bw_left)
            S_PBLK: if (VR_PF && vm_ack) begin pf_on <= 1'b1; pf_w <= 3'd0; pf_req <= 1'b0; st <= S_IDLE; end   // VR_PF: they follow (pf_on)
            S_GZERO: begin
                g_rvalid <= 1'b1; w0 <= 32'd0; w1 <= 32'd0; beat <= beat + 3'd1;
                if (beat == 3'd3 || beat == 3'd1 && g_hq) st <= S_IDLE;
            end
            S_CAP: if (!CAP_PO && vm_ack) begin cap_v <= 1'b0; st <= S_IDLE; end
            S_CPU: if (vm_ack) begin
                if (vwe) begin
                    if (vsv) sv_ack <= 1'b1; else c_ack <= 1'b1;
                    st <= S_IDLE;
                end else st <= S_CPUR;
            end
            default: if (CBK && st == S_CBLK) ;                          // VR_CBLK: the rest of a block (cb_go below)
            else if (vm_rvalid) begin
                r_q <= vm_rdata;
                if (vsv) sv_ack <= 1'b1; else c_ack <= 1'b1;
                st <= S_IDLE;
            end
        endcase
        // VR_CBLK: a block's words, from the line
        if (CBK && !rst) begin
            if (st == S_CRES) begin bc <= res_q[4:2] + 3'd1; b1 <= 1'b1; bv <= 1'b0; end
            else begin
                bv <= cb_go;
                if (cb_go) begin bc <= bc + 3'd1; b1 <= 1'b0; if (b1) c_rv <= 1'b1; end
                if (bv) begin
                    r_q <= res_q[20] ? rb_a : 32'd0; c_rv <= 1'b1;
`ifdef VRAM_CBLKL_MUT
                    if (bc == 3'd7) begin c_ack <= 1'b1; st <= S_IDLE; bv <= 1'b0; end   // (mutant: a word short)
`else
                    if (bc == 3'd0) begin c_ack <= 1'b1; st <= S_IDLE; bv <= 1'b0; end
`endif
                end
            end
        end
        // VR_RDB: after the state machine, so a write wins over the line's end of fill
        if (rst) begin lv[0] <= 1'b0; lv[1] <= 1'b0; end
        else if (any_w) begin
            if (!RFA || w_all || (w_way[0] && !up_ok) || (w_fill && fw == 1'b0)) lv[0] <= 1'b0;
            if (!RFA || w_all || (w_way[1] && !up_ok) || (w_fill && fw == 1'b1)) lv[1] <= 1'b0;
            if (!RFA || w_all || w_fill) rb_inv <= 1'b1;
            if (!RFA || w_all || w_way[pf_way]) pf_inv <= 1'b1;
        end
    end

    wire         any_cw = cw_valid && cw_ack, any_vw = vm_req && vm_ack && vwe;
    assign any_w = any_cw || any_vw;
    // VR_RFIX A: the written 8-word line (the posted/capture FIFO word's, else the port write's); two writers in one
    // clock empty everything
    localparam bit RFA = (VR_RFIX & 1) != 0;
    localparam bit RUP = VR_RUP && RBM && RFA && VR_POST;
    // (VR_RUP: the post's line from its first clock, before the ack: the word is written into the line by then)
`ifdef VRAM_RUPL_MUT
    wire  [19:5] w_l = any_cw ? cw_addr[17:3] : va[19:5];                                       // (mutant: the VRAM port's line until the ack)
`else
    wire  [19:5] w_l = any_cw || (RUP && cw_post) ? cw_addr[17:3] : va[19:5];
`endif
    wire         w_all = any_cw && any_vw;
    logic [1:0]  w_way;
    always_comb for (int w = 0; w < 2; w++)
`ifdef VRAM_RFIXA_MUT
        w_way[w] = w == 0 && (PS ? (w_l[19:6] == lt[w][19:6] && w_l[5] == 1'(w)) : w_l == lt[w]);   // (mutant: way 1 never hit)
`else
        w_way[w] = PS ? (w_l[19:6] == lt[w][19:6] && w_l[5] == 1'(w)) : w_l == lt[w];
`endif
    // the line being filled (S_RBLK/S_RFIL: res_q's; its tag is written only at the fill's end)
    wire         w_fill = (st == S_RBLK || st == S_RFIL) && w_l == res_q[19:5];
    // the line's one write port (MLAB): a fill's word (S_RFIL) or the prefetch's (VR_PF: never both, a fill
    // starts only with no prefetch words due); two write statements built it in registers (#2050: +554)
    wire        rb_pfw = VR_PF && vm_rvalid && pf_on;
    wire        rb_we  = rb_pfw || (st == S_RFIL && vm_rvalid);
    wire [3:0]  rb_wa  = rb_pfw ? rbi(pf_way, pf_w) : rbi(fw, rb_w);
    // VR_RUP: the posted word's way (w_way's compare; with a post, w_l is res_q's line) and its write into the line
    wire        up_go  = RUP && cw_post && ((w_way[0] && lv[0]) || (w_way[1] && lv[1]));
`ifdef VRAM_RUPC_MUT
    wire        up_ok  = up_go;                                 // (mutant: kept although a prefetch's word had the port)
`else
    wire        up_ok  = up_go && !rb_we;
`endif
    always_ff @(posedge clk) if (!RUP && rb_we) rb[rb_wa] <= vm_rdata;
    // VR_WBQ: the queue's one write port (a write taken while the buffer keeps or refills from older words)
    wire wq_push = VR_WBQ != 0 && wb_push && wb_v && !(wb_pop && wq_n == '0);
    always_ff @(posedge clk) if (wq_push) wq[wq_wr] <= push_d[WQ_DATA_W-1:0];
    // the line's reads: RB_M10K the registered one alone (a clock ahead of S_CRES; any combinational read of rb
    // keeps Quartus from an M10K: 10999 on dfd4d338), else the MLAB's combinational reads (S_CRES, VR_HIT's S_IDLE)
    generate if (RUP) begin : g_rup
        (* ramstyle = "M10K, no_rw_check" *) logic [3:0][7:0] rbu [16];
        wire [3:0]  ra = rbi(PS && (st == S_IDLE ? res[5] : res_q[5]), st == S_IDLE ? res[4:2] : CBK && (st == S_CBLK || (st == S_RFIL && fb)) ? bc : res_q[4:2]);
        wire [3:0]  wa = rb_we ? rb_wa : rbi(w_way[1], res_q[4:2]);
`ifdef VRAM_RUPH_MUT
        wire [1:0]  uh = 2'b11;                                 // (mutant: the other half written too)
`else
        wire [1:0]  uh = rb_we ? 2'b11 : cw_he;
`endif
        wire [31:0] wd = rb_we ? vm_rdata : cw_data;
        always_ff @(posedge clk) begin
            if (rb_we || up_go) begin
                if (uh[0]) begin rbu[wa][0] <= wd[7:0];   rbu[wa][1] <= wd[15:8];  end
                if (uh[1]) begin rbu[wa][2] <= wd[23:16]; rbu[wa][3] <= wd[31:24]; end
            end
            rb_q <= rbu[ra];
            rb_col <= (PS && rb_we && rb_wa == ra) || (up_go && wa == ra);
        end
        assign rb_a = rb_q;
        assign rb_h = 32'd0;
    end else if (RBM) begin : g_rbm
        wire [3:0] ra = rbi(PS && (st == S_IDLE ? res[5] : res_q[5]), st == S_IDLE ? res[4:2] : CBK && (st == S_CBLK || (st == S_RFIL && fb)) ? bc : res_q[4:2]);
        always_ff @(posedge clk) rb_q <= rb[ra];
        always_ff @(posedge clk) rb_col <= PS && rb_we && rb_wa == ra;
        assign rb_a = rb_q;
        assign rb_h = 32'd0;
    end else begin : g_rbl
        assign rb_q = 32'd0;
        assign rb_col = 1'b0;
        assign rb_a = rb[rbi(lh, res_q[4:2])];
        assign rb_h = rb[rbi(1'b0, res[4:2])];
    end endgenerate
    logic [PDW-1:0] pd_tgt;         // VR_PDRAIN: the pop count at which the last posted word has left
    // pops still due: 1 up to the FIFO's words + 2 while the word waits (cw_fill reaches the FIFO's depth + 1: the word
    // in its output register; a signed test wrapped there and ended the wait at once: 66 at PDW 7); 0, or the top
    // quarter of the count after pops overtook the target
    wire  [PDW-1:0] pd_rem = pd_tgt - cw_pcnt;
`ifdef VRAM_PDONE_MUT
    wire         pd_done = pd_rem == '0 || pd_rem[PDW-1];                                          // (mutant: the signed test)
`elsif VRAM_PDEARLY_MUT
    wire         pd_done = pd_rem <= PDW'(1) || pd_rem[PDW-1 -: 2] == 2'b11;                       // (mutant: a word early)
`else
    wire         pd_done = pd_rem == '0 || pd_rem[PDW-1 -: 2] == 2'b11;
`endif
    // VR_PDRAIN tracks every word nds_vram puts in the FIFO, capture pairs too (cw_addr is the word
    // address both ways): the whole-FIFO drain covered a capture word only while a post was pending
    wire         pd_w = VR_PDRAIN ? cw_valid && cw_ack : cw_post && cw_ack;
    wire  [19:5] pd_l = VR_PDRAIN ? cw_addr[17:3] : res_q[19:5];
    always_ff @(posedge clk) begin
        post_d <= cw_post && cw_ack;
        if (rst) post_p <= 1'b0;
        else if (pd_w) post_p <= 1'b1;
        else if (VR_PDRAIN ? pd_done : cw_drained && !post_d) post_p <= 1'b0;
        if (pd_w) pd_tgt <= cw_pcnt + cw_fill + PDW'(1);
        if (pd_w) begin
            if (!post_p || (VR_PDRAIN ? pd_l < pr_lo : r_blo)) pr_lo <= pd_l;
            if (!post_p || (VR_PDRAIN ? pd_l > pr_hi : r_ahi)) pr_hi <= pd_l;
        end
    end

    // VR_EP: a posted word joins the newest group (ep_c) until it has 64 words, then opens the next one if that one's words
    // have left; else it stays in ep_c, whose range and count grow (safe: it is only held longer)
    localparam int EPW = $clog2(EPN > 1 ? EPN : 2);
    logic [EPW-1:0] ep_c;
    logic [6:0]     ep_k;
    wire  [EPW-1:0] ep_nx = int'(ep_c) == EPN - 1 ? '0 : ep_c + 1'b1;
    wire            ep_vc = ep_v[ep_c], ep_vn = ep_v[ep_nx];
    wire            ep_adv = ep_vc && ep_k[6] && !ep_vn;
    wire  [EPW-1:0] ep_w = ep_adv ? ep_nx : ep_c;
    always_ff @(posedge clk) begin
        if (pd_w) begin
            ep_c <= ep_w;
            ep_k <= ep_adv || !ep_vc ? 7'd1 : ep_k[6] ? ep_k : ep_k + 7'd1;
        end
        if (rst || VR_EP == 0) begin ep_c <= '0; ep_k <= 7'd0; end
    end
    genvar g;
    generate for (g = 0; g < EPN; g = g + 1) begin : g_ep
        logic [PDW-1:0] t;                                                     // the pop count at which its last word has left
        wire  [PDW-1:0] rem = t - cw_pcnt;
        wire            sel = pd_w && ep_w == EPW'(g);
`ifdef VRAM_EPDONE_MUT
        wire            fin = rem <= PDW'(1) || rem[PDW-1 -: 2] == 2'b11;      // (mutant: the group ends a word early)
`else
        wire            fin = rem == '0 || rem[PDW-1 -: 2] == 2'b11;
`endif
        always_ff @(posedge clk) begin
            if (rst || VR_EP == 0) ep_v[g] <= 1'b0;
            else if (sel) ep_v[g] <= 1'b1;
            else if (fin) ep_v[g] <= 1'b0;
            if (sel && VR_EP != 0) begin
                t <= cw_pcnt + cw_fill + PDW'(1);
                if (!ep_v[g] || pd_l < ep_lo[g]) ep_lo[g] <= pd_l;
`ifdef VRAM_EPR_MUT
                if (!ep_v[g]) ep_hi[g] <= pd_l;                                // (mutant: the range does not grow)
`else
                if (!ep_v[g] || pd_l > ep_hi[g]) ep_hi[g] <= pd_l;
`endif
            end
        end
        assign ep_hr[g] = ep_v[g] && res_q[19:5] >= ep_lo[g] && res_q[19:5] <= ep_hi[g];
        assign ep_hp[g] = ep_v[g] && pf_l >= ep_lo[g] && pf_l <= ep_hi[g];
    end endgenerate
    initial if (VR_EP != 0 && !VR_PDRAIN) $error("nds_vram: VR_EP needs VR_PDRAIN");

    // the capture address is a halfword index in a 128 KiB bank: byte = {bank, idx, 0}
`ifndef ALTERA_RESERVED_QIS
    // CAP_PO: an odd captured half follows its own even half
    logic [17:0] cap_chk; logic cap_chv = 1'b0;
    always @(posedge clk) if (CAP_PO && !rst && cap_we && cap_ready) begin
        cap_chk <= cap_addr; cap_chv <= !cap_addr[0];
        if (cap_addr[0] && !(cap_chv && cap_chk == {cap_addr[17:1], 1'b0})) $error("nds_vram: a captured half without its pair at %h", cap_addr);
    end
    // the ports' contract a copy-free write would rely on: wdata/be unchanged
    // from the request until the write is taken (simulation check)
    always @(posedge clk)
        if (!rst && st == S_CPU && vwe && (vsv ? (sv_wdata != vwd || sv_be != vbe) : (c_wdata != vwd || c_be != vbe)))
            $display("nds_vram: ERROR: the %s port's write data changed before the write (%m) at %0t", vsv ? "save" : "CPU", $time);
`endif
    wire  [21:0] vis_w = st == S_POST && (WBP || wb_p) ? {wbs_view, wbs_off} : {c_view, c_off[19:2]};
`ifdef VRAM_VIS_MUT
    assign vis_v    = wb_ack;                                              // (mutant: at the ack, the word may still wait)
`else
    assign vis_v    = (cw_post && cw_ack) || (st == S_CPU && vm_ack && vwe && !vsv);
`endif
    assign vis_cpu  = vis_w[21:18] == V_ARM7;
    assign vis_addr = {vis_cpu ? 3'd0 : vis_w[20:18], 1'b0, vis_w[17:0]};
    assign vm_req   = st == S_GBLK || (!CAP_PO && st == S_CAP) || st == S_CPU || st == S_RBLK || st == S_PBLK;
    assign vm_we    = vwe;
    assign vm_blk   = vblk;
    assign vm_addr  = va;
    // write data and lanes straight from their source, which holds them
    // until the write is taken: the capture registers, or the requesting
    // port (checked above in simulation; nds_cart's save port stalls its SPI
    // and sets its fields only before a request). vwd/vbe remain only for
    // that check (synthesis drops them).
    assign vm_be    = !CAP_PO && st == S_CAP ? (cap_w ? 4'b1111 : cap_a0 ? 4'b1100 : 4'b0011) : vsv ? sv_be : c_be;
    assign vm_wdata = !CAP_PO && st == S_CAP ? (cap_w ? {cap_d, cap_lq} : {cap_d, cap_d}) : vsv ? sv_wdata : c_wdata;


    assign vramstat = {vramcnt[31] && vramcnt[26:24] == 3'd2, vramcnt[23] && vramcnt[18:16] == 3'd2};
endmodule
