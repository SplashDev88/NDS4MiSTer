// SPDX-License-Identifier: MIT
// Save states: the hardware two CPUs' save program needs (docs/state-import.md, sw/savestate).
// - APF's save/load requests (clk_74a). While one is asked, trap rises at every VBlank: the CPUs' FIQ, which no DS software
//   uses. The program answers: not yet (a running bit written 1, then 0) or it runs until the request is done
// - register 0x04000F1C. Write, by bytes: [0] running (trap falls), [1] done, [2] error, [3] save mode (the ARM9 sees the SRAM
//   at 0x03800000, the program's own window takes writes, registers are not kept), [7:4] the VRAM port's 512 KiB page of SDRAM
//   (0: VRAM itself, 8-15: the 4 MiB state buffer at 0x400000); [14:8] the 3D register window's page, [15] the lid held
//   closed; [27:16] the state's size in 2 KiB pages (with done)
//   read: [0] save asked, [1] load asked, [2] the DS sleeps (HALTCNT 0xC0, no wake since), [3] trap, [4] running
// - with save I/O (2026-12-20, docs/state-import.md "Save states and save I/O"): a load the Pocket asks for while it holds the
//   core in reset (bridge reset_n low: a wake from Sleep, which waits for the answer before it lets the core go) is answered OK
//   at once and stays asked until the DS takes it; no load is trapped while the card is still in its KEY1 start-up (k1, the
//   firmware boot); the answer (and the state's read run) waits while the Pocket is reading the save flush (srv: one ring)
// - CHEATS (docs/results/cheats-20261222): ctrap, the ARM7's FIQ alone, once a frame at VBlank while cheats are on (con) and the
//   DS does not sleep. A write of byte 3 with bit 28 set turns them on and takes the trap (the size stays); read [21] ctrap,
//   [22] con. chen (Core Setting "Enable Cheats", static) 0: no new trap, so no code runs; con stays. con outlives the DS's reset: its codes are still in the SRAM (sw/cheats/read9.c)
// - every write of a register that can't be read back is kept in the external SRAM's free half (nds_fabric ss_keep)
`default_nettype none
module nds_ss #(
    parameter integer CHEATS = 0,
    parameter bit DEFER = 0,                   // the answer does not wait for a save write being read: the state's run does (nds_save_read DEFER)
    parameter bit BOOT = 0                     // a load asked while the DS is still starting (st) is answered as one asked in reset
) (
    input  wire        clk, rst,
    input  wire        io_req, io_we, io_cpu,
    input  wire [3:0]  io_be,
    input  wire [23:2] io_addr,
    input  wire [31:0] io_wdata,
    output wire [6:0]  rd_bits,
    input  wire        vbl, wake7,
    input  wire        off,                    // the DS has switched itself off, a restart follows (core_top_ds PWR_RESTART): no new trap
    input  wire        hv,                     // the ARM9's exception vectors are the BIOS's (CP15 control bit 13). 0: a program with its own
                                               // (libnds) would take the trap itself: the request is answered with an error instead
    input  wire        svw,                    // the game's save is not on the SD card yet: no trap for a save (core_top_ds ss_svw; 0: LINK_FIX 512 off)
    input  wire        c9rst,                  // the ARM9 is in reset: its vectors read 0 from here until the boot program's second instruction
    input  wire        k1,                     // the card has not reached its data mode (nds_cart KEY1)
    input  wire        st,                     // (BOOT) the DS is starting: from its reset until the boot program has let the game go, or the card is in its data mode
    output reg         lid = 1'b0,
    output reg         trap = 1'b0,
    input  wire        chen,                   // CHEATS: Core Setting "Enable Cheats" On (static; a change waits for the next VBlank)
    output reg         ctrap = 1'b0,
    output reg         mode = 1'b0,
    output reg  [3:0]  page = 4'd0,
    output reg  [6:0]  gxpage = 7'd0,
    // clk_74a: core_bridge_cmd
    input  wire        clk_74a,
    input  wire        start, load,
    input  wire        rn,                     // the bridge's reset_n: low, the Pocket holds the core in reset
    input  wire        other,                  // core_bridge_cmd host_other: the Pocket has gone on to another host command
    input  wire        tsv, tack,              // nds_apf_host tgt_sv: the save flush's target command is in flight; its ack ("bu")
    input  wire        fls,                    // nds_apf_host sv_start: the flush's run starts
    input  wire        prq,                    // core_bridge_cmd dataslot_requestread: the Pocket's own slot read (0x0080) takes the ring
    input  wire        gone,                   // nds_fetch_hold: the DS has not taken the load in time: it ends as an error
    output reg         blk = 1'b0,             // no new save flush (nds_apf_host sv_hold)
    output wire        rerun,                  // the flush's run once more (nds_save_read fl)
    output reg         ack = 1'b0, busy = 1'b0, ok = 1'b0, err = 1'b0,    // (one request at a time: the same answer for both commands)
    output wire [11:0] pages,                  // (clk: held still from the answer to the next one)
    output reg         prog = 1'b0,            // (clk) the program runs, or has done: the DS stands still, or its answer is on its way
    output wire        rd_run                  // a save is done: the bridge read starts over at the buffer
);
    // save states and the save's own I/O share nds_save_read's one ring (the state's blob, the save flush during play and the
    // Pocket's 0x0080 reads; docs/state-import.md "Save states and save I/O"):
    // - blk: from a request until the Pocket's next other host command (it has read the blob by then), no new save flush
    //   starts, so none restarts the ring under the blob's read
    // - the answer, and with it the blob's run, waits while the Pocket reads a flush (srv)
    // - clob: the blob's run, or the Pocket's own read of a save slot (0x0080, as at Sleep or quit), took the ring from a
    //   flush the Pocket had not taken up yet (a Pocket that serves no target command meanwhile): the flush's own run
    //   starts again when the Pocket takes it up ("bu"; its first read must come 20 or more clk_74a later, sim/pocket_ds
    //   tb_ss_io +lat)
    wire srv = tsv && tack;
    reg  clob = 1'b0, tack_d = 1'b0;
`ifdef SS_REARM_MUT
    assign rerun = 1'b0;                                               // (mutant: the flush reads the blob's run)
`else
    assign rerun = clob && tack && !tack_d;
`endif
    wire sel = io_req && io_we && io_addr[23:2] == 22'h0003C7;
    reg slp = 1'b0, run = 1'b0, fin = 1'b0, bad = 1'b0;
    reg [11:0] size = 12'h800;
    assign pages = size;
`ifdef SS_PROG_MUT
    always @(posedge clk) prog <= run;                                 // (mutant: a gap between the program and its answer)
`else
    always @(posedge clk) prog <= run || fin;                          // (one write takes run away and sets fin)
`endif
    reg  isl = 1'b0;                           // clk_74a: the request is a load
    reg  held = 1'b0;                          // clk_74a: a wake's load, answered OK already, still for the DS to take
    wire ask, asl;
    // a request is only refused for the program's vectors once this start has had the BIOS's: a wake's load, answered OK before the DS
    // starts, waits for the boot program (without it: refused at the first VBlank, the state lost)
    reg  hvs = 1'b0;
    always @(posedge clk) hvs <= !c9rst && !rst && (hvs || hv);
`ifdef SS_HVS_MUT
    wire hvo = hv;                                                     // (mutant: refused while the ARM9 is in reset)
`else
    wire hvo = hv || !hvs;
`endif
    nds_sync #(.W(2)) s_ask (.clk(clk), .d({isl, busy || held}), .q({asl, ask}));
    // BOOT: a held load is never refused for the program's vectors: the Pocket had its OK long ago and would not see the error, and one VBlank with
    // them low, in the boot program's hand-over or the game's start, would lose the state. It waits for them (askq: held is in as well by then)
    wire hld; reg askq = 1'b0;
    nds_sync #(.W(1)) s_hld (.clk(clk), .d(BOOT && held), .q(hld));
    always @(posedge clk) askq <= ask;
`ifdef SS_WAIT_MUT
    wire rfs = 1'b1;                                                   // (mutant: a held load refused like any other)
`else
    wire rfs = !BOOT || askq && !hld;
`endif
    reg  con = 1'b0;
    wire ch = CHEATS != 0 && sel && io_be[3] && io_wdata[28];
    assign rd_bits = {con, ctrap, run, trap, slp, ask && asl, ask && !asl};
    wire hc0 = io_req && io_we && io_cpu && io_addr[23:2] == 22'h0000C0 && io_be[1] && io_wdata[15:8] == 8'hC0;
    always @(posedge clk) begin
        slp <= hc0 || slp && !wake7;
`ifdef SS_K1_MUT
        trap <= hvo && ask && !run && !fin && !bad && (trap || vbl && !off);                   // (mutant: a load trapped in the card's start-up)
`elsif SS_SVW_MUT
        trap <= hvo && ask && !run && !fin && !bad && !(asl && k1) && (trap || vbl && !off);   // (mutant: the state before the game's save)
`elsif SS_OFF_MUT
        trap <= hvo && ask && !run && !fin && !bad && !(asl && k1) && (trap || vbl);   // (mutant: a program the restart cuts off)
`elsif SS_HV_MUT
        trap <= ask && !run && !fin && !bad && !(asl && k1) && (trap || vbl && !off);   // (mutant: the trap whatever the vectors)
`else
        trap <= hvo && ask && !run && !fin && !bad && !(asl && k1) && (trap || vbl && !off && (asl || !svw));
`endif
        if (sel) begin
            if (io_be[0]) begin run <= io_wdata[0]; fin <= io_wdata[1]; bad <= io_wdata[2]; mode <= io_wdata[3]; page <= io_wdata[7:4]; end
            if (io_be[1]) {lid, gxpage} <= io_wdata[15:8];
            if (io_be[3] && !ch) size <= io_wdata[27:16];
        end
        if (ch) con <= 1'b1;
        ctrap <= (ctrap || con && chen && vbl && !slp && !off) && !ch && !rst;       // (nor after the DS has switched itself off)
        if (!ask) begin                                                // (the answer is taken)
            fin <= 1'b0; bad <= 1'b0;
`ifndef SS_LID_MUT
            if (!run) lid <= 1'b0;                                     // (gone ended the request between two traps: the program opens it no more)
`endif
        end
`ifndef SS_HV_MUT
        if (!hvo && ask && rfs && !run && !fin && !(asl && k1) && vbl && !off) bad <= 1'b1;
`endif
        if (rst) begin run <= 1'b0; fin <= 1'b0; bad <= 1'b0; mode <= 1'b0; lid <= 1'b0; slp <= 1'b0; trap <= 1'b0; page <= 4'd0; end
    end
    wire [1:0] fb;
    nds_sync #(.W(2)) s_fb (.clk(clk_74a), .d({bad, fin}), .q(fb));
    reg go_d = 1'b0, seen = 1'b0;
    wire go = start || load;
`ifdef SS_SRV_MUT
    wire take = seen && |fb;                                           // (mutant: the answer while the flush is read)
`else
    wire take = seen && |fb && (DEFER || !srv);                                   // the DS's answer, taken
`endif
    assign rd_run = busy && !isl && take && fb[0];
    // BOOT: the DS starts as soon as the ROM's size is known (core_top_ds go), not at the Pocket's Reset Exit, and needs its card for it. A
    // Pocket that asks a wake's load after Reset Exit serves no card read before the answer, so the DS never gets to take the load: an error
    // after 7.2 s (nds_fetch_hold gone), and the game starts afresh. So such a load is answered at once too, and kept until the game runs
    reg  st_q = 1'b0;
    always @(posedge clk) st_q <= BOOT && st;
    wire st74;
    nds_sync #(.W(1)) s_st (.clk(clk_74a), .d(st_q), .q(st74));
`ifdef SS_HELD_MUT
    wire early = 1'b0;                                                 // (mutant: a wake's load waits for the DS)
`elsif SS_BOOT_MUT
    wire early = load && !rn;                                          // (mutant: only in reset, as before 2026-12-24)
`elsif SS_EARLY_MUT
    wire early = load;                                                 // (mutant: every load answered before the DS has taken it)
`else
    wire early = load && (!rn || st74);
`endif
    always @(posedge clk_74a) begin
`ifdef SS_BLK_MUT
        blk <= 1'b0;                                                   // (mutant: a flush starts during the savestate)
`else
        blk <= go || blk && !other;
`endif
        tack_d <= tack;
`ifdef SS_PRQ_MUT
        clob <= (tsv || fls) && (rd_run || clob && !rerun);             // (mutant: a 0x0080 read under a posted flush)
`else
        clob <= (tsv || fls) && (rd_run || prq || clob && !rerun);      // the flush's ring taken by the state or the Pocket's read
`endif
        go_d <= go; ack <= go && !go_d;
        seen <= (seen || fb == 2'd0) && (busy || held);                // (the last run's answer has gone)
        if (take) begin ok <= fb[0]; err <= fb[1]; busy <= 1'b0; held <= 1'b0; end
        if (gone) begin ok <= 1'b0; err <= 1'b1; busy <= 1'b0; end
        if (go && !go_d) begin ok <= early; err <= 1'b0; busy <= !early; held <= early; isl <= load; end
    end
endmodule
`default_nettype wire
