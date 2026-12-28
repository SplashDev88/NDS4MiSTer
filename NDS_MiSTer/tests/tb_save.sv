// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_save;
    reg clk = 0, reset = 1, cart_download = 0, cart_loaded = 0;
    always #5 clk = !clk;
    reg flush = 0, sv_wr = 0;
    reg [2:0] save_type = 0;
    wire [20:0] sv_loaded;
    wire [7:0] save_info;
    wire loading, busy, dirty, fault;
    wire save_req, save_we;
    wire [23:2] save_addr;
    wire [1:0] nand_kind=0;
    wire [23:2] nand_changed_addr=0;
    wire [3:0] save_be;
    wire [31:0] save_wdata;
    reg save_rvalid = 0;
    reg [31:0] save_rdata;
    reg [4:0] phase = 0;
    wire save_ack = save_req && phase[3:1] != 3'd2;
    wire sd_rd, sd_wr;
    wire [31:0] sd_lba;
    reg sd_ack = 0;
    reg [7:0] sd_buff_addr = 0;
    reg [15:0] sd_buff_dout = 0;
    wire [15:0] sd_buff_din;
    reg sd_buff_wr = 0, img_mounted = 0, img_readonly = 0;
    reg [63:0] img_size = 0;
    guardian_save #(.TIMEOUT_BITS(12)) dut (.*);

    reg [31:0] ram [0:262143];
    reg [15:0] disk [0:524287];
    integer reads = 0, writes = 0, filled = 0;
    reg stalled = 0;
    reg [58:0] held;
    wire [58:0] bus = {save_we, save_addr, save_be, save_wdata};
    always @(posedge clk) begin
        phase <= phase + 1'b1;
        save_rvalid <= 0;
        if (stalled && held !== bus) $fatal(1, "Unstable save request");
        stalled = save_req && !save_ack;
        held = bus;
        if (save_ack) begin
            if (save_we) begin
                if (!loading || save_be != 4'hf) $fatal(1,"Bad save write");
                ram[save_addr] <= save_wdata;
                filled = filled+1;
            end else begin
                if (loading) $fatal(1,"Read during load");
                save_rvalid <= 1;
                save_rdata <= ram[save_addr];
            end
        end
        if (sd_wr && (sd_rd || img_readonly || fault || loading)) $fatal(1,"Unsafe SD write");
    end

    reg timeout_packet = 0, short_packet = 0;
    integer lba, length;
    initial forever begin
        @(negedge clk);
        if ((sd_rd || sd_wr) && !timeout_packet) begin
            lba = sd_lba;
            length = short_packet ? 224 : 256;
            repeat (3) @(negedge clk);
            if (sd_lba !== lba) $fatal(1,"LBA changed before ack");
            sd_ack = 1;
            if (sd_rd) begin
                if (lba !== reads) $fatal(1,"Load sector order");
                reads = reads+1;
                @(negedge clk);
                for (integer i=0; i<length; i=i+1) begin
                    sd_buff_addr = i;
                    sd_buff_wr = 1;
                    sd_buff_dout = disk[256*lba+i];
                    if (sd_rd || sd_wr || sd_lba !== lba) $fatal(1,"SD load handshake");
                    @(negedge clk);
                end
                sd_buff_wr = 0;
            end else begin
                if (lba !== writes) $fatal(1,"Flush sector order");
                writes = writes+1;
                for (integer i=0; i<length; i=i+1) begin
                    sd_buff_addr = i;
                    repeat (2) @(negedge clk);
                    if (sd_rd || sd_wr || sd_lba !== lba) $fatal(1,"SD write handshake");
                    if (sd_buff_din !== ram[128*lba+i/2][16*(i%2)+:16])
                        $fatal(1,"Bad sector word %0d:%0d expected %h got %h",lba,i,ram[128*lba+i/2][16*(i%2)+:16], sd_buff_din);
                    disk[256*lba+i] = sd_buff_din;
                end
            end
            sd_ack = 0;
        end
    end

    task automatic mount(input [63:0] bytes, input bit ro, input bit present);
        @(negedge clk);
        cart_loaded = 0; cart_download = 1; save_type = 0;
        reads = 0; writes = 0; filled = 0;
        repeat (2) @(negedge clk);
        if (!loading || busy) $fatal(1,"DS should be held during download");
        img_mounted = present; img_size = bytes; img_readonly = ro;
        repeat (2) @(negedge clk);
        img_mounted = 0; img_size = 0; img_readonly = 0;
        @(negedge clk); cart_download = 0;
        repeat (2) @(negedge clk);
        if (!loading || busy) $fatal(1,"DS started before commit");
        cart_loaded = 1;
        wait (busy);
        wait (!loading);
        @(negedge clk);
        if (busy || dirty || sv_loaded !== 21'h100000 || filled !== 262144)
            $fatal(1,"Bad initial state, wrote %d words",filled);
        if (writes != 0) $fatal(1,"Automatic flush");
    endtask

    task automatic modify(input [2:0] chip);
        @(negedge clk);
        save_type = chip;
        ram[7] = 32'h12ab34cd;
        sv_wr = 1;
        @(negedge clk);
        sv_wr = 0;
        if (!dirty) $fatal(1,"Write not noticed");
    endtask

    task automatic manual;
        @(negedge clk); flush = 1;
        repeat (2) @(negedge clk);
        flush = 0;
    endtask

    task automatic reject(input [2:0] chip);
        modify(chip);
        manual();
        repeat (4) @(negedge clk);
        if (!fault || writes != 0 || busy || !dirty) $fatal(1,"Bad image was writable");
    endtask

    initial begin
        for (integer i=0; i<4096; i=i+1) disk[i] = i ^ 16'ha510;
        repeat (3) @(negedge clk);
        reset = 0;
        mount(8192,0,1);
        if (reads != 16 || save_info !== 8'ha || fault) $fatal(1,"Bad EEPROM load");
        for (integer i=0; i<262144; i=i+1)
            if (ram[i] !== (i < 2048 ? {disk[2*i+1], disk[2*i]} : 32'hffffffff))
                $fatal(1,"Bad load/padding at %d",i);
        modify(2);
        // Simulate a DS-only reset. There is no second download.
        save_type = 0;
        repeat (5) @(negedge clk);
        if (loading || !dirty || ram[7] !== 32'h12ab34cd || sv_loaded !== 'h100000)
            $fatal(1,"Reset forgot data");
        save_type = 2;
        manual();
        wait (sd_wr);
        @(negedge clk); sv_wr = 1;
        @(negedge clk); sv_wr = 0;
        wait (!busy);
        if (!dirty || writes!=16 || fault) $fatal(1,"Lost write during manual flush");
        writes = 0;
        manual(); wait (!busy);
        if (dirty || fault || writes!=16 || disk[14] !== 'h34cd || disk[15] !== 'h12ab)
            $fatal(1,"Flush failed");
        writes = 0;
        reject(1);

        mount(0,0,1);
        if (reads != 0 || save_info != 0 || fault || ram[7] !== 'hffffffff)
            $fatal(1,"Bad new file");
        modify(1);
        @(negedge clk); flush = 1;
        wait (busy); wait (!busy);
        if (dirty || fault || writes!=1) $fatal(1,"Bad new file write");
        modify(1);
        repeat (20) @(negedge clk);
        if (busy || writes!=1) $fatal(1,"Held button retriggered");
        flush = 0;
        mount(512,1,1);
        if (reads != 1 || save_info != 9 || !fault || ram[7] !== 32'h12ab34cd)
            $fatal(1,"Read-only save did not load");
        reject(1);

        mount(64'h100000200,0,1);
        if (reads || !fault || ram[7] !== 'hffffffff) $fatal(1,"Invalid size truncated");
        reject(1);
        // The loader rejects this ROM. Its mount must never leak into the
        // next download, even if the original cart_loaded never rose.
        @(negedge clk);
        cart_loaded = 0; cart_download = 1; img_mounted = 1; img_size = 512;
        @(negedge clk);
        cart_download = 0; img_mounted = 0;
        mount(0,0,0);
        if (reads || !fault) $fatal(1,"Missing mount reused");
        reject(2);
        short_packet = 1;
        mount(512,0,1);
        if (reads!=1 || !fault || ram[7] !== 'hffffffff) $fatal(1,"Short packet accepted");
        reject(1);
        short_packet = 0;
        timeout_packet = 1;
        mount(512,0,1);
        if (reads!=0 || !fault) $fatal(1,"Timeout ignored");
        reject(1);
        timeout_packet = 0;
        // Exercise the very last word in the save region and all 11 LBA
        // bits. No sector beyond the actual chip may be transferred.
        for (integer i=0; i<524288; i=i+1) disk[i] = i ^ (i >> 16);
        mount(1048576,0,1);
        if (reads!=2048 || fault || save_info!==8'h0f ||
            ram[262143] !== {disk[524287], disk[524286]}) $fatal(1,"Large image truncated");
        ram[262143] = 32'h89abcdef;
        modify(7);
        manual(); wait (!busy);
        if (writes!=2048 || dirty || fault || disk[524287] !== 16'h89ab ||
            disk[524286] !== 16'hcdef) $fatal(1,"Large flush incomplete");
        $display("PASS save: FS load, erased tail, warm restart, manual flush, growth, read-only, bad size, missing mount, short and stalled sectors");
        $finish;
    end
    initial begin
        repeat (6500000) @(posedge clk);
        $fatal(1,"Timeout");
    end
endmodule
`default_nettype wire
