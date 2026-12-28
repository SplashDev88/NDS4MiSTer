// SPDX-License-Identifier: GPL-3.0-or-later
// Full-capacity NAND data path, independently modelled at the stock Main
// sector interface and physical Avalon pins. No cartridge images required.
`timescale 1ns/1ps
`default_nettype none
module tb_nand_storage;
    reg clk_sys=0, rst_sys=1, restart=0, cart_download=0, cart_loaded=0;
    always #1 clk_sys=!clk_sys;
    wire [31:0] rom_size=32'h08000000;
    wire slot_ready, slot_fault;
    wire [1:0] nand_kind;
    wire [31:0] nand_base, nand_rdata, flash_rdata, sdss_rdata, mem_rdata;
    reg nand_req=0, nand_we=0, sdss_req=0;
    reg [23:2] nand_addr=0;
    reg [31:0] nand_wdata=0;
    wire nand_ack, nand_rvalid, flash_ack, flash_rvalid, sdss_ack, sdss_rvalid;
    wire mem_req, mem_we, mem_ack, mem_rvalid;
    wire [24:2] mem_addr;
    wire [31:0] mem_wdata;
    wire save_req, save_we;
    wire [23:2] save_addr;
    wire [31:0] save_wdata;
    guardian_storage storage (
        .sdss_addr(21'd3), .sdss_we(1'b0), .sdss_wdata(32'd0), .*);

    wire loading, busy, dirty, fault, flush;
    wire sv_wr=nand_ack && nand_we;
    wire sd_rd, sd_wr;
    wire [31:0] sd_lba;
    reg sd_ack=0, sd_buff_wr=0, img_mounted=0;
    reg [7:0] sd_buff_addr=0;
    reg [15:0] sd_buff_dout=0;
    wire [15:0] sd_buff_din;
    reg [63:0] img_size=0;
    // Shorten only the idle delay. The data path uses real chip sizes,
    // full 512-byte transfers, and the production retry logic.
    guardian_autosave #(.QUIET_BITS(7)) autosave (
        .reset_ds(rst_sys || !slot_ready || loading || cart_download),
        .state_busy(1'b0), .fw_boot(1'b0), .save_fault(fault), .*);
    guardian_save #(.TIMEOUT_BITS(12)) saves (
        .clk(clk_sys), .reset(rst_sys), .cart_loaded(slot_ready && |nand_kind),
        .save_type(3'd0), .nand_changed_addr(nand_addr), .img_readonly(1'b0),
        .save_ack(flash_ack), .save_rvalid(flash_rvalid), .save_rdata(flash_rdata),
        .save_be(), .save_info(), .sv_loaded(), .*);

    wire DDRAM_RD, DDRAM_WE, idle;
    wire [28:0] DDRAM_ADDR;
    wire [7:0] DDRAM_BE, DDRAM_BURSTCNT;
    wire [63:0] DDRAM_DIN;
    reg [63:0] DDRAM_DOUT=0;
    integer ticks=0;
    reg [3:0] delay_ticks=0;
    reg force_stall=0;
    wire DDRAM_DOUT_READY=delay_ticks==1;
    wire DDRAM_BUSY=force_stall || ticks[5:2]==4'd2;
    guardian_ddram ddr (
        .clk(clk_sys), .reset(rst_sys || restart),
        .sdss_req(mem_req), .sdss_we(mem_we), .sdss_addr(mem_addr), .sdss_wdata(mem_wdata),
        .sdss_ack(mem_ack), .sdss_rvalid(mem_rvalid), .sdss_rdata(mem_rdata),
        .dl_valid(1'b0), .dl_addr('0), .dl_data('0), .dl_ready(),
        .mr_req(1'b0), .mr_we(1'b0), .mr_n8(1'b0), .mr_n16(1'b0), .mr_w4(1'b0),
        .mr_addr('0), .mr_be('0), .mr_wdata('0), .mr_ack(), .mr_wnext(), .mr_rvalid(), .mr_rdata(),
        .fr_req(1'b0), .fr_pre(1'b0), .fr_we(1'b0), .fr_burst(1'b0),
        .fr_addr('0), .fr_be('0), .fr_wdata('0), .fr_done(), .fr_last(), .fr_rdata(),
        .sr_req(1'b0), .sr_we(1'b0), .sr_sel('0), .sr_addr('0), .sr_be('0), .sr_wd('0),
        .sr_ack(), .sr_rdata(), .cr_req(1'b0), .cr_addr('0), .cr_ack(), .cr_rvalid(), .cr_rdata(),
        .fb_req(1'b0), .fb_we(1'b0), .fb_addr('0), .fb_wdata('0), .fb_ack(), .fb_rvalid(), .fb_rdata(),
        .DDRAM_CLK(), .*);

    // Independent address decoding catches tag aliasing, wrap and crossing
    // into a neighbouring storage region. Serve reads after 2 to 5 cycles.
    reg [63:0] ram [0:2097151];
    reg [15:0] disk [0:8388607];
    reg [31:0] game_code=0, header_base=0;
    integer sectors=0, probes=0, stalls=0, programmed=0;
    wire [31:0] physical={DDRAM_ADDR,3'b0};
    wire [110:0] payload={DDRAM_RD,DDRAM_WE,DDRAM_ADDR,DDRAM_BURSTCNT,DDRAM_BE,DDRAM_DIN};
    reg [110:0] held;
    reg stalled=0;
    always @(posedge clk_sys) begin
        ticks<=ticks+1;
        if (ticks>180000000) $fatal(1,"timeout, LBA %d, DDR %h",sd_lba,physical);
        if (stalled && held!==payload) $fatal(1,"unstable Avalon command during stall");
        held<=payload;
        stalled<=DDRAM_BUSY && (DDRAM_RD || DDRAM_WE);
        if (stalled) stalls<=stalls+1;
        if (delay_ticks!=0) delay_ticks<=delay_ticks-1'b1;
        if (!DDRAM_BUSY && (DDRAM_RD || DDRAM_WE)) begin
            if (DDRAM_BURSTCNT!=1 || DDRAM_RD==DDRAM_WE)
                $fatal(1,"bad Avalon control at %h",physical);
            if (DDRAM_RD) begin
                if (DDRAM_BE!=8'hff || delay_ticks!=0) $fatal(1,"overlap or partial Avalon read");
                delay_ticks<=4'd2+{2'b0,ticks[3:2]};
            end
            if (physical==32'h28000008 || physical==32'h28000090) begin
                if (!DDRAM_RD || slot_ready || slot_fault) $fatal(1,"bad header access");
                probes<=probes+1;
                DDRAM_DOUT<={physical==32'h28000008 ? game_code : header_base,32'hbad0bad0};
            end else if (physical==32'h26000008 && DDRAM_RD) begin
                DDRAM_DOUT<=64'h11223344deadbeef;
            end else begin
                if (physical<32'h30000000 || physical>=32'h30000000+sectors*512 ||
                    !slot_ready || slot_fault || nand_kind==0)
                    $fatal(1,"access outside probed NAND region at %h",physical);
                if (DDRAM_RD) DDRAM_DOUT<=ram[physical[23:3]];
                else begin
                    programmed<=programmed+1;
                    case (DDRAM_BE)
                        8'h0f: ram[physical[23:3]][31:0]<=DDRAM_DIN[31:0];
                        8'hf0: ram[physical[23:3]][63:32]<=DDRAM_DIN[63:32];
                        default: $fatal(1,"bad byte enable at %h",physical);
                    endcase
                end
            end
        end
        if (!$onehot0({flash_ack,nand_ack,sdss_ack}) ||
            !$onehot0({flash_rvalid,nand_rvalid,sdss_rvalid})) $fatal(1,"misrouted response");
    end

    // Main creates a new save sequentially. Later commits must address
    // just the expected span. Add gaps on packet start and halfway through.
    integer reads=0, writes=0, write_from=0;
    initial forever begin : main_io
        integer lba;
        bit reading;
        wait (sd_rd || sd_wr);
        @(negedge clk_sys);
        lba=sd_lba;
        reading=sd_rd;
        if (lba>=sectors || sd_rd==sd_wr || fault || slot_fault)
            $fatal(1,"unsafe file request LBA %0d",lba);
        repeat (lba==0 || lba==sectors-1 ? 19 : 2) @(negedge clk_sys);
        if (sd_lba!=lba || sd_rd!=reading || sd_wr==reading)
            $fatal(1,"unstable Main request");
        sd_ack=1;
        @(negedge clk_sys);
        if (reading) begin
            if (lba!=reads || !loading) $fatal(1,"out-of-order load %0d",lba);
            reads++;
        end else begin
            if (lba!=write_from+writes || loading) $fatal(1,"wrong write span %0d expected %0d",lba,write_from+writes);
            writes++;
        end
        for (integer i=0; i<256; i++) begin
            if (i==128 && lba%1024==0) begin
                sd_buff_wr=0;
                repeat (13) @(negedge clk_sys);
            end
            sd_buff_addr=i[7:0];
            sd_buff_wr=reading;
            if (reading) sd_buff_dout=disk[lba*256+i];
            @(negedge clk_sys);
            if (sd_lba!=lba || sd_rd || sd_wr) $fatal(1,"bad sector handshake");
            if (!reading) disk[lba*256+i]=sd_buff_din;
        end
        sd_buff_wr=0;
        sd_ack=0;
    end

    task automatic mount(input [31:0] code, base, input integer bytes, input [1:0] kind, input bit bad);
        integer old_probes, old_programmed;
        begin
            @(negedge clk_sys);
            cart_download=1; cart_loaded=0;
            game_code=code; header_base=base;
            reads=0; writes=0; write_from=0;
            old_probes=probes; old_programmed=programmed;
            repeat (3) @(negedge clk_sys);
            img_mounted=1; img_size={32'd0,bytes};
            @(negedge clk_sys); img_mounted=0; img_size=0;
            @(negedge clk_sys); cart_download=0; cart_loaded=1;
            // Delay the first header request even after it is accepted
            // by the internal arbiter.
            force_stall=1;
            repeat (15) @(negedge clk_sys);
            if (slot_ready || slot_fault) $fatal(1,"probe bypassed stalled DDR");
            force_stall=0;
            wait (slot_ready || slot_fault);
            @(negedge clk_sys);
            if (slot_fault!=bad || nand_kind!=kind || (!bad && !slot_ready) ||
                probes-old_probes!=(bad || kind!=0 ? 2 : 1))
                $fatal(1,"header code %h base %h kind %0d fault %b",code,base,nand_kind,slot_fault);
            if (kind==0) begin
                repeat(32) @(negedge clk_sys);
                if (busy || sd_rd || sd_wr || programmed!=old_programmed || nand_base!=0)
                    $fatal(1,"NAND active for rejected or ordinary header");
            end else begin
                if (nand_base!={base[30:16],17'b0}) $fatal(1,"NAND offset %h",nand_base);
                wait (!loading && idle);
                @(negedge clk_sys);
                if (fault!=(bytes!=0 && bytes!=sectors*512) ||
                    dirty || busy || writes!=0 || reads!=(fault ? 0 : bytes/512) ||
                    programmed-old_programmed!=sectors*128)
                    $fatal(1,"bad NAND load reads=%0d words=%0d",reads,programmed-old_programmed);
            end
        end
    endtask

    task automatic game(input bit wr, input integer index, input [31:0] value);
        begin
            @(negedge clk_sys);
            nand_addr=index[21:0]; nand_we=wr; nand_wdata=value; nand_req=1;
            do @(posedge clk_sys); while (!nand_ack);
            @(negedge clk_sys);
            nand_req=0; nand_we=0;
            if (wr) begin
                if (!dirty) $fatal(1,"missed changed word %0d",index);
            end else begin
                do @(posedge clk_sys); while (!nand_rvalid);
                if (nand_rdata!==value) $fatal(1,"game read %0d got %h expected %h",index,nand_rdata,value);
                @(negedge clk_sys);
            end
        end
    endtask

    // Verify all bytes, with distinct markers across halfword, 32-bit,
    // 64-bit, sector and top-of-chip address boundaries.
    task automatic compare_all(input bit updated);
        reg [31:0] want;
        begin
            for (integer i=0; i<sectors*128; i++) begin
                want=32'hffffffff;
                if (i==0) want=32'h7689abcd;
                if (i==1) want=32'h10325476;
                if (i==127) want=32'h87654321;
                if (i==128) want=32'h01020304;
                if (i==sectors*128-2) want=32'hcafe1234;
                if (i==sectors*128-1) want=updated ? 32'h02134657 : 32'hdeadc0de;
                if ({disk[2*i+1],disk[2*i]}!==want || ram[i/2][32*(i%2)+:32]!==want)
                    $fatal(1,"RAM/file mismatch at word %0d expected %h",i,want);
            end
        end
    endtask

    task automatic exercise(input [1:0] kind, input [31:0] code, base);
        integer last;
        begin
            sectors=kind==1 ? 16384 : 32768;
            last=sectors*128-1;
            mount(code,base,0,kind,0);
            game(0,0,'1);
            game(0,last,'1);
            game(1,0,32'h7689abcd);
            game(1,1,32'h10325476);
            game(1,127,32'h87654321);
            game(1,128,32'h01020304);
            game(1,last-1,32'hcafe1234);
            game(1,last,32'hdeadc0de);
            wait (busy && flash_ack);
            // Interleave another client's read during the first store.
            // In-flight file data must still go to the file buffer.
            game(0,last,32'hdeadc0de);
            sdss_req=1;
            do @(posedge clk_sys); while (!sdss_ack);
            @(negedge clk_sys); sdss_req=0;
            do @(posedge clk_sys); while (!sdss_rvalid);
            if (sdss_rdata!==32'h11223344) $fatal(1,"snapshot route");
            wait (!busy);
            @(negedge clk_sys);
            if (dirty || fault || writes!=sectors) $fatal(1,"creation wrote %0d sectors",writes);
            compare_all(0);
            // Only one changed sector. Stall its command before permitting
            // a readback. The previous word in the same 64-bit pair stays.
            writes=0; write_from=sectors-1;
            force_stall=1;
            game(1,last,32'h02134657);
            repeat(18) @(negedge clk_sys);
            force_stall=0;
            // Reset just after the file controller's read was accepted,
            // before its data arrives. DDR must drain that old response,
            // then the arbiter must replay this same word for the save.
            wait (busy && flash_ack);
            @(posedge clk_sys);
            @(negedge clk_sys);
            restart=1;
            @(negedge clk_sys);
            restart=0;
            repeat (64) @(negedge clk_sys);
            if (!busy || !slot_ready || !dirty) $fatal(1,"restart lost pending file transfer");
            game(0,last-1,32'hcafe1234);
            wait (!busy);
            @(negedge clk_sys);
            if (dirty || fault || writes!=1) $fatal(1,"partial commit wrote %0d sectors",writes);
            compare_all(1);
            // Replace a word after its sector has already been staged.
            // Finish this packet unchanged, then retry just that sector.
            writes=0;
            game(1,last,32'h51b73e64);
            wait (sd_wr);
            game(1,last,32'h02134657);
            wait (!busy);
            @(negedge clk_sys);
            if (!dirty || fault || writes!=1 ||
                {disk[2*last+1],disk[2*last]}!==32'h51b73e64)
                $fatal(1,"late write lost or changed in-flight packet");
            writes=0;
            wait (busy);
            wait (!busy);
            @(negedge clk_sys);
            if (dirty || fault || writes!=1) $fatal(1,"late write retry failed");
            compare_all(1);
            // Simulate a cold launch with all volatile state poisoned.
            rst_sys=1;
            repeat(3) @(negedge clk_sys);
            for (integer i=0; i<sectors*64; i++) ram[i]=64'hdeadbeefbeadface;
            rst_sys=0;
            mount(code,base,sectors*512,kind,0);
            compare_all(1);
            game(0,0,32'h7689abcd);
            game(0,last,32'h02134657);
            $display("PASS %0d MiB erased start, create, partial write, restart while reading, automatic retry, cold reload and all-byte compare",sectors/2048);
        end
    endtask
    initial begin
        repeat (4) @(negedge clk_sys);
        rst_sys=0;
        exercise(1,32'h50425855,32'h03c00000); // UXBP, 0x07800000
        exercise(2,32'h45524f55,32'h03800000); // UORE, 0x07000000
        // A wrong-size existing file must stay untouched, even if the
        // game subsequently writes to its local copy.
        sectors=16384;
        mount(32'h50425855,32'h03c00000,16777216,1,0);
        game(1,0,32'hbad00000);
        repeat (500) @(negedge clk_sys);
        if (!fault || !dirty || busy || reads!=0 || writes!=0)
            $fatal(1,"wrong-size save was accessible");
        $display("PASS wrong-size existing NAND file preserved");
        mount(32'h50524f55,32'h00000000,0,0,1); // UORP, missing base
        mount(32'h4a524f55,32'h03810000,0,0,1); // UORJ, beyond 16 MiB limit
        mount(32'h50425855,32'h83c00000,0,0,1); // UXBP, address overflow
        mount(32'h12345678,32'h00000000,0,0,0); // ordinary 128 MiB
        if (stalls<1000) $fatal(1,"missing Avalon stall coverage");
        $display("PASS malformed headers, normal ROM, arbitration and %0d Avalon wait cycles across %0d clocks",stalls,ticks);
        $finish;
    end
endmodule
`default_nettype wire
