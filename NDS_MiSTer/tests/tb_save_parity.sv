// SPDX-License-Identifier: GPL-3.0-or-later
// SPI save compatibility, automatic writeback and cartridge replacement.
// Use full-size chip images and a sector-at-a-time growing file. The only
// accelerated timing is the idle delay. Never request a manual flush.
`timescale 1ns/1ps
`default_nettype none
module tb_save_parity;
    reg clk=0, reset=1, cart_download=0, cart_loaded=0, sv_wr=0;
    always #5 clk=!clk;
    reg [2:0] save_type=0;
    wire [1:0] nand_kind=0;
    wire [23:2] nand_changed_addr=0;
    wire [20:0] sv_loaded;
    wire [7:0] save_info;
    wire loading,busy,dirty,fault,flush;
    wire save_req, save_we;
    wire [23:2] save_addr;
    wire [3:0] save_be;
    wire [31:0] save_wdata;
    reg save_rvalid=0;
    reg [31:0] save_rdata;
    reg [2:0] phase=0;
    wire save_ack=save_req && phase!=3;
    wire sd_rd,sd_wr;
    wire [31:0] sd_lba;
    reg sd_ack=0;
    reg [7:0] sd_buff_addr=0;
    reg [15:0] sd_buff_dout=0;
    wire [15:0] sd_buff_din;
    reg sd_buff_wr=0,img_mounted=0;
    wire img_readonly=0;
    reg [63:0] img_size=0;

    guardian_autosave #(.QUIET_BITS(4)) timer (
        .clk_sys(clk),.reset_ds(reset || loading || !cart_loaded || save_type==0),
        .state_busy(1'b0),.fw_boot(1'b0),.save_fault(fault),.*);
    guardian_save #(.TIMEOUT_BITS(12)) dut (.*);

    localparam integer WORDS=262144;
    reg [31:0] ram[0:WORDS-1];
    // Include an extra sector to exercise padding outside physical save RAM.
    reg [31:0] file_data[0:WORDS+127];
    reg [31:0] staging[0:127];
    integer file_sectors=0, reads=0, writes=0, write_limit=0;
    integer ram_writes=0;
    reg hold_write=0;
    always @(posedge clk) begin
        phase<=phase+1'b1;
        save_rvalid<=save_ack && !save_we;
        if (save_ack) begin
            if (save_addr>=22'(WORDS) || save_be!==4'hf) $fatal(1,"Out-of-range SPI RAM operation");
            if (save_we) begin
                if (!loading || save_addr!==22'(ram_writes)) $fatal(1,"Truncated or wrapped SPI RAM load");
                ram[save_addr[19:2]]<=save_wdata;
                ram_writes=ram_writes+1;
            end else save_rdata<=ram[save_addr[19:2]];
        end
        if (sd_wr && (cart_download || !cart_loaded || img_mounted || loading || sd_rd ||
            fault || !dirty || sd_lba>=write_limit)) $fatal(1,"Unsafe sector write %d",sd_lba);
    end

    // Stock FS may extend a save exactly at EOF. The sector buffer's read
    // is registered. Check every halfword, including the last in a sector.
    initial forever begin
        integer block_id;
        @(negedge clk);
        if (sd_rd) begin
            block_id=sd_lba;
            if (block_id!==reads || block_id>=file_sectors) $fatal(1,"Bad read LBA %d",block_id);
            sd_ack=1;
            @(negedge clk);
            for (integer h=0;h<256;h++) begin
                sd_buff_wr=1;
                sd_buff_addr=h[7:0];
                sd_buff_dout=file_data[block_id*128+h/2][16*h[0]+:16];
                @(negedge clk);
            end
            sd_buff_wr=0;
            sd_ack=0;
            reads=reads+1;
        end else if (sd_wr && !hold_write) begin
            block_id=sd_lba;
            if (block_id!==writes || block_id>file_sectors) $fatal(1,"Bad write LBA %d",block_id);
            sd_ack=1;
            for (integer h=0;h<256;h++) begin
                sd_buff_addr=h[7:0];
                @(negedge clk);
                if (sd_lba!==block_id || sd_buff_din!==ram[block_id*128+h/2][16*h[0]+:16])
                    $fatal(1,"Sector payload mismatch at %d:%d",block_id,h);
                staging[h/2][16*h[0]+:16]=sd_buff_din;
            end
            for (integer w=0;w<128;w++) file_data[block_id*128+w]=staging[w];
            if (block_id==file_sectors) file_sectors=file_sectors+1;
            writes=writes+1;
            sd_ack=0;
        end
    end

    function automatic [31:0] pattern(input integer word_id, salt);
        // Distinct high and low halfwords and sector-dependent upper bits.
        return (word_id*32'h3acab4e7)^salt;
    endfunction

    task automatic seed(input integer sectors, used, salt);
        file_sectors=sectors;
        for (integer w=0;w<sectors*128;w++)
            file_data[w]=(w<used*128) ? pattern(w,salt) : '1;
    endtask

    task automatic mount(input [2:0] chip);
        // Can enter with cart_download already asserted for a forced switch.
        cart_download=1;
        cart_loaded=0;
        save_type=0;
        repeat (2) @(negedge clk);
        hold_write=0;
        reads=0; writes=0; write_limit=0; ram_writes=0;
        img_mounted=1; img_size=64'(file_sectors)*512;
        @(negedge clk);
        img_mounted=0; img_size=0;
        @(negedge clk);
        cart_download=0;
        repeat (3) @(negedge clk);
        if (!loading || busy) $fatal(1,"Premature cartridge start");
        cart_loaded=1;
        wait(!loading);
        @(negedge clk);
        if (ram_writes!=WORDS || reads!=file_sectors || busy || dirty || writes!=0)
            $fatal(1,"Bad mount %d/%d sectors, %d RAM words",reads,file_sectors,ram_writes);
        save_type=chip;
        repeat (3) @(negedge clk);
    endtask

    task automatic touch(input integer word_id, input [31:0] value);
        ram[word_id]=value;
        sv_wr=1;
        @(negedge clk);
        sv_wr=0;
        if (!dirty) $fatal(1,"Lost dirty flag");
    endtask

    task automatic finish_save(input integer n);
        write_limit=n;
        wait(busy);
        wait(!busy);
        repeat (32) @(negedge clk);
        if (writes!=n || dirty || fault || busy || flush) $fatal(1,"Automatic write failed");
        write_limit=0;
    endtask

    task automatic cold_start(input [2:0] chip);
        reset=1;
        cart_loaded=0;
        repeat (5) @(negedge clk);
        reset=0;
        for (integer w=0;w<WORDS;w++) ram[w]=32'hdeadbeef;
        mount(chip);
        if (fault) $fatal(1,"Cold reload rejected");
    endtask

    task automatic large_save(input [2:0] chip, input integer sectors);
        seed(0,0,0);
        mount(chip);
        if (fault || save_info!==0 || sv_loaded!==21'h100000) $fatal(1,"New save rejected");
        for (integer w=0;w<WORDS;w++) begin
            if (ram[w]!==32'hffffffff) $fatal(1,"Stale data in new save");
            if (w<sectors*128) ram[w]=pattern(w,sectors);
        end
        touch(0,pattern(0,sectors));
        repeat (9) @(negedge clk);
        touch(sectors*128-1,pattern(sectors*128-1,sectors));
        repeat (9) @(negedge clk);
        if (busy || flush) $fatal(1,"Quiet time was not restarted");
        finish_save(sectors);
        if (file_sectors!=sectors) $fatal(1,"Incorrect new save size");
        cold_start(chip);
        if (save_info!=={4'b0,1'b1,chip}) $fatal(1,"Unexpected save chip");
        for (integer w=0;w<WORDS;w++)
            if (ram[w]!==((w<sectors*128) ? pattern(w,sectors) : 32'hffffffff))
                $fatal(1,"Reload mismatch %d",w);
        $display("PASS %0d KiB automatic creation, full contents and cold reload",sectors/2);
    endtask

    initial begin
        repeat (5) @(negedge clk);
        reset=0;
        large_save(6,1024);
        large_save(7,2048);

        seed(128,16,57);
        mount(2);
        if (fault) $fatal(1,"Good FF padding refused");
        touch(2047,32'habcdbaba);
        finish_save(16);
        if (file_sectors!=128 || file_data[2047]!==32'habcdbaba) $fatal(1,"Padded file truncated");
        for (integer w=2048;w<128*128;w++)
            if (file_data[w]!==32'hffffffff) $fatal(1,"Padding changed");
        file_data[2048]=32'hfffffffe;
        mount(2);
        touch(0,0);
        repeat (48) @(negedge clk);
        if (!fault || writes!=0 || !dirty || file_data[0]!==pattern(0,57))
            $fatal(1,"Non-erased tail was writable");
        seed(2049,2048,92);
        file_data[WORDS+127]=32'hfeffffff;
        mount(7);
        touch(0,0);
        repeat (48) @(negedge clk);
        if (!fault || !dirty || writes!=0) $fatal(1,"Unchecked final byte above 1 MiB");
        $display("PASS padded prefix write, preservation and non-FF rejection including beyond SPI RAM");

        seed(16,16,85);
        mount(3);
        if (fault) $fatal(1,"8 to 64 KiB expansion refused");
        for (integer w=0;w<16384;w++)
            if (ram[w]!==((w<2048) ? pattern(w,85) : 32'hffffffff)) $fatal(1,"Bad migration");
        touch(16383,32'h3a6f6241);
        finish_save(128);
        if (file_sectors!=128) $fatal(1,"Save did not grow");
        cold_start(3);
        for (integer w=0;w<16384;w++)
            if (ram[w]!==((w<2048) ? pattern(w,85) : w==16383 ? 32'h3a6f6241 : 32'hffffffff))
                $fatal(1,"Migration reload mismatch %d",w);
        $display("PASS 8 KiB to 64 KiB migration and cold reload");

        // Unexpected mount while dirty, precisely when the automatic flush
        // becomes eligible. No new transfer may start or wait for an ACK.
        touch(0,32'hff00aa11);
        while (!flush) @(negedge clk);
        img_mounted=1;
        @(negedge clk);
        img_mounted=0;
        repeat (40) @(negedge clk);
        if (!fault || !dirty || busy || writes!=0) $fatal(1,"Dirty remount did not quarantine old save");
        // An acknowledged sector belongs to A. Abort at the next request,
        // then mount B while A's data still occupies the sector buffer.
        seed(16,16,32'h12345678);
        mount(2);
        touch(0,32'h0f0e0d0c);
        write_limit=16;
        wait(writes==1);
        hold_write=1;
        wait(sd_wr);
        @(negedge clk);
        if (sd_lba!=1 || file_data[0]!==32'h0f0e0d0c) $fatal(1,"Missing transfer before abort");
        cart_download=1;
        cart_loaded=0;
        write_limit=0;
        #1;
        if (sd_wr) $fatal(1,"Stale write request on cartridge replacement");
        seed(16,16,32'h88887777);
        mount(2);
        repeat (48) @(negedge clk);
        if (writes!=0 || dirty || fault || busy) $fatal(1,"Stale flush resumed on new cartridge");
        for (integer w=0;w<2048;w++)
            if (ram[w]!==pattern(w,32'h88887777)) $fatal(1,"Cross-cartridge overwrite");
        touch(19,32'h44556677);
        finish_save(16);
        if (file_data[19]!==32'h44556677) $fatal(1,"New cartridge cannot save");
        $display("PASS dirty remount and replacement during flush without cross-cartridge writes");
        $finish;
    end
    initial begin
        #250000000;
        $fatal(1,"Save test timeout");
    end
endmodule
`default_nettype wire
