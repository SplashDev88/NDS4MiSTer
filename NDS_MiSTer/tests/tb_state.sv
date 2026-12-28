// SPDX-License-Identifier: GPL-3.0-or-later
// Use the real GuardianSoul FIQ request/status block. Model the two CPUs'
// NDSS output and the independent, stalled SDRAM and DDR3 word ports.
`timescale 1ns/1ps
`default_nettype none
module tb_state;
    reg clk_sys=0, reset_ds=1, cart_download=0, running=1, busy=0;
    reg [10:0] ps2_key=0;
    reg state_save=0, state_load=0, osd_open=0;
    reg [1:0] state_policy=0;
    wire state_busy, state_fault;
    wire ss_start, ss_load, ss_gone, sst_ack, sst_busy, sst_ok, sst_err, ss_prog;
    wire [11:0] ss_pages;
    wire sdss_req, sdss_we, vmss_req, vmss_we;
    wire [22:2] sdss_addr;
    wire [21:2] vmss_addr;
    wire [31:0] sdss_wdata, vmss_wdata;
    reg sdss_ack=0, sdss_rvalid=0, vmss_ack=0, vmss_rvalid=0;
    reg [31:0] sdss_rdata=0, vmss_rdata=0;
    guardian_state #(.WAIT_BITS(8)) dut (.*);
    always #5 clk_sys=!clk_sys;

    reg vbl=1, io_req=0;
    reg [31:0] io_wdata=0;
    wire [6:0] rd_bits;
    wire trap;
    nds_ss #(.BOOT(0),.DEFER(1)) request (
        .clk(clk_sys),.rst(reset_ds),.io_req,.io_we(1'b1),.io_cpu(1'b0),
        .io_be(4'hf),.io_addr(22'h3c7),.io_wdata,.rd_bits,.vbl,.wake7(1'b0),
        .off(1'b0),.hv(1'b1),.svw(busy),.c9rst(reset_ds),.k1(1'b0),.st(1'b0),
        .trap,.chen(1'b0),.clk_74a(clk_sys),.start(ss_start),.load(ss_load),
        .rn(!reset_ds),.other(1'b1),.tsv(1'b0),.tack(1'b0),.fls(1'b0),
        .prq(1'b0),.gone(ss_gone),.ack(sst_ack),.busy(sst_busy),.ok(sst_ok),
        .err(sst_err),.pages(ss_pages),.prog(ss_prog));

    localparam integer PAGES=26, WORDS=PAGES*512, USED=WORDS-24;
    reg [31:0] vram[0:WORDS-1], ddr[0:WORDS+1];
    integer cycles=0, d_delay=0, v_delay=0, publications=0, traps=0;
    integer d_writes=0, d_reads=0, v_writes=0, v_reads=0;
    reg [31:0] v_word, d_word;
    reg [53:0] d_last;
    reg [52:0] v_last;
    reg d_held=0, v_held=0;
    always @(posedge clk_sys) begin
        cycles=cycles+1;
        if (cycles > 2500000) $fatal(1,"test timeout in state %0d",dut.state);
        if (ss_start || ss_load) traps=traps+1;
        if (ss_start && ss_load) $fatal(1,"two FIQ requests");
        if (sdss_req && vmss_req) $fatal(1,"concurrent transfers");
        if (!reset_ds && !cart_download) begin
            if (d_held && (!sdss_req || {sdss_we,sdss_addr,sdss_wdata} !== d_last))
                $fatal(1,"unstable DDR3 request");
            if (v_held && (!vmss_req || {vmss_we,vmss_addr,vmss_wdata} !== v_last))
                $fatal(1,"unstable SDRAM request");
        end
        d_held <= sdss_req && !sdss_ack;
        v_held <= vmss_req && !vmss_ack;
        d_last <= {sdss_we,sdss_addr,sdss_wdata};
        v_last <= {vmss_we,vmss_addr,vmss_wdata};
        sdss_ack <= 0;
        vmss_ack <= 0;
        sdss_rvalid <= 0;
        vmss_rvalid <= 0;
        if (sdss_req && !sdss_ack && cycles%5!=0) begin
            if (sdss_addr>WORDS+1 || d_delay!=0) $fatal(1,"bad DDR3 request");
            sdss_ack <= 1;
            if (sdss_we) begin
                if (sdss_addr == 0) begin
                    if (ddr[1] !== WORDS || sdss_wdata !== ddr[0]+32'd1)
                        $fatal(1,"bad publication header");
                    publications=publications+1;
                end
                if (sdss_addr>1 && ddr[1]!=0) $fatal(1,"exposed partial payload");
                ddr[sdss_addr] <= sdss_wdata;
                d_writes=d_writes+1;
            end else begin
                d_delay=3+cycles%7;
                d_word=ddr[sdss_addr];
                d_reads=d_reads+1;
            end
        end
        if (vmss_req && !vmss_ack && cycles%3!=0) begin
            if (vmss_addr>=WORDS || v_delay!=0) $fatal(1,"bad SDRAM request");
            vmss_ack <= 1;
            if (vmss_we) begin
                vram[vmss_addr] <= vmss_wdata;
                v_writes=v_writes+1;
            end else begin
                v_delay=4+cycles%4;
                v_word=vram[vmss_addr];
                v_reads=v_reads+1;
            end
        end
        if (d_delay>0) begin
            d_delay=d_delay-1;
            if (!d_delay) begin sdss_rvalid<=1; sdss_rdata<=d_word; end
        end
        if (v_delay>0) begin
            v_delay=v_delay-1;
            if (!v_delay) begin vmss_rvalid<=1; vmss_rdata<=v_word; end
        end
    end

    task automatic tick;
        @(negedge clk_sys);
    endtask
    task automatic key(input [8:0] code, input down);
        ps2_key={~ps2_key[10],down,code};
        tick();
    endtask
    task automatic change_cart;
        cart_download=1; reset_ds=1; repeat(12) tick();
        cart_download=0; reset_ds=0; repeat(5) tick();
    endtask
    task automatic command(input load);
        state_load=load;
        state_save=!load;
        tick();
        state_load=0;
        state_save=0;
        tick();
    endtask
    task automatic finish_op(input failed);
        while (state_busy) tick();
        if (state_fault!==failed || sst_busy)
            $fatal(1,"expected failure=%d got %d busy=%d",failed,state_fault,sst_busy);
        repeat(8) tick();
    endtask
    task automatic cpu(input load, error, input [11:0] pages);
        while (!trap) begin
            if (!state_busy) $fatal(1,"missing trap, error=%d",state_fault);
            tick();
        end
        if (rd_bits[1:0] !== (load ? 2'b10 : 2'b01)) $fatal(1,"wrong FIQ type");
        io_req=1;
        io_wdata=32'h89; // running, mode, page 8
        tick(); io_req=0;
        repeat(300) tick(); // an active handler outlives the request watchdog
        if (!sst_busy || !ss_prog) $fatal(1,"handler aborted");
        io_req=1;
        io_wdata={4'd0,pages,13'd0,error,!error,1'b0};
        tick();
        io_req=0;
    endtask
    task automatic make_blob(input [31:0] tag);
        reg [31:0] c;
        c=0;
        for (integer i=0;i<WORDS;i++) begin
            vram[i]=tag ^ (i * 32'h01234567);
            if (i>=512 && i<USED) c={c[30:0],c[31]} ^ vram[i];
        end
        vram[0]=32'h5353444e; vram[1]=3; vram[2]=USED*4;
        vram[3]=c; vram[4]=tag; vram[5]=32'h400000;
    endtask
    task automatic compare_slot;
        for (integer i=0;i<WORDS;i++)
            if (ddr[i+2] !== ((i>=6 && i<512 || i>=USED) ? 32'd0 : vram[i]))
                $fatal(1,"bad export word %d",i);
    endtask
    integer count;
    initial begin
        ddr[0]=32'hffffffff; ddr[1]=0;
        change_cart();
        // Refuse an empty slot and unavailable DS. Do not trap.
        command(1); finish_op(1);
        running=0; command(0); finish_op(1); running=1;
        busy=1; command(1); finish_op(1); busy=0;
        if (traps || d_writes) $fatal(1,"unavailable request reached game");
        key('h014,1); key('h005,1); key('h005,0); key('h014,0);
        if (state_busy) $fatal(1,"Ctrl+F1 accepted");

        // Alt+F1 saves. Releasing Alt before F1 and receiving typematic
        // repeats must not turn it into a load.
        make_blob(32'h41424344);
        key('h011,1); key('h005,1); key('h011,0);
        cpu(0,0,PAGES);
        finish_op(0);
        key('h005,1); key('h005,0);
        if (state_busy || publications!=1 || ddr[0]!==0 || d_writes!=WORDS+3)
            $fatal(1,"initial publication or repeat");
        compare_slot();
        count=d_reads;
        key('h005,1); key('h005,0); cpu(1,0,0); finish_op(0);
        if (count!=d_reads) $fatal(1,"live load read disk");

        // Main repopulates the slot on cartridge load. A restore must
        // import every word before the load trap, even with stalls.
        change_cart();
        ddr[0]=32'hffffffff;
        for (integer i=0;i<WORDS;i++) vram[i]=32'hcccccccc;
        command(1); cpu(1,0,0);
        if (v_writes!=WORDS || v_reads!=WORDS+1) $fatal(1,"no final read fence");
        for (integer i=0;i<WORDS;i++)
            if (vram[i] !== ddr[i+2]) $fatal(1,"restore word %d",i);
        finish_op(0);

        // A malformed or corrupt file cannot enter the handler.
        change_cart();
        count=traps;
        ddr[1]=32'h100200; command(1); finish_op(1);
        ddr[1]=WORDS-1; command(1); finish_op(1);
        ddr[1]=WORDS; ddr[2]=0; command(1); finish_op(1);
        ddr[2]=32'h5353444e; ddr[4]=32'h400000; command(1); finish_op(1);
        ddr[4]=USED*4; ddr[600]=~ddr[600]; command(1); finish_op(1);
        if (traps!=count) $fatal(1,"invalid file reached DS");

        // RAM-only saves never touch DDR, survive a DS reset and are
        // forgotten on cartridge changes. Failed captures stay invalid.
        state_policy=2;
        count=d_reads+d_writes;
        make_blob(32'h12345678);
        command(0); cpu(0,0,PAGES); finish_op(0);
        reset_ds=1; repeat(10) tick(); reset_ds=0; tick();
        command(1); cpu(1,0,0); finish_op(0);
        command(0); cpu(0,1,PAGES); finish_op(1);
        command(1); finish_op(1);
        command(0); cpu(0,0,2049); finish_op(1);
        command(0); cpu(0,0,PAGES); finish_op(0);
        change_cart();
        command(1); finish_op(1);
        if (count!=d_reads+d_writes) $fatal(1,"RAM-only touched DDR");

        // A menu save waits for a *new* opening. The held OSD level
        // cannot export again. Policy changes cancel pending writeback.
        state_policy=1;
        osd_open=1; tick();
        command(0); cpu(0,0,PAGES); finish_op(0);
        if (state_busy || publications!=1) $fatal(1,"premature on-open save");
        osd_open=0; tick();
        osd_open=1; repeat(3) tick(); finish_op(0);
        if (publications!=2 || ddr[0]!==0) $fatal(1,"on-open save");
        compare_slot();
        osd_open=0; tick();
        command(0); cpu(0,0,PAGES); finish_op(0);
        state_policy=2; tick(); state_policy=1; tick();
        osd_open=1; repeat(20) tick();
        if (state_busy || publications!=2) $fatal(1,"stale deferred save");
        osd_open=0; state_policy=0; tick();

        // Interrupt an export and refuse a corrupted SDRAM image.
        command(0); cpu(0,0,PAGES);
        while (!sdss_we || sdss_addr!=1024) tick();
        change_cart();
        if (ddr[1]!==0 || ddr[0]!==0) $fatal(1,"partial slot committed");
        command(1); finish_op(1);
        vram[777]=~vram[777];
        command(0); cpu(0,0,PAGES); finish_op(1);
        if (ddr[1]!==0 || publications!=2) $fatal(1,"corrupt state published");
        make_blob(32'h51525354);
        command(0); cpu(0,0,PAGES); finish_op(0);
        if (publications!=3 || ddr[0]!==1) $fatal(1,"counter did not advance");
        compare_slot();
        vbl=0; command(0); finish_op(1);
        if (sst_busy || publications!=3) $fatal(1,"unanswered trap");
        $display("PASS nds_ss FIQ, F1/Alt-F1, three state policies, %0d-byte stalled export/import, guard words, checksum, reset and timeout",WORDS*4);
        $finish;
    end
endmodule
`default_nettype wire
