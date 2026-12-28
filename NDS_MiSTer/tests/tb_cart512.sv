// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the GuardianSoul cartridge controller at its DS register interface.
// With WITH_MAP=1, check which backing store and physical address were selected.
// The memory model returns four address-dependent words per 16-byte line.
`timescale 1ns/1ps
`default_nettype none
module tb_cart512 #(parameter bit WITH_MAP=0);
    reg clk=0, rst=1, raw=0, dsi=1, owner7=0;
    reg [31:0] rom_size=0;
    reg io_req=0, io_we=0;
    reg [2:0] io_reg=0;
    reg [31:0] io_wdata=0;
    wire [31:0] io_rdata;
    wire cr_req, drq;
    wire [31:4] cr_addr;
    wire cr_ack, cr_rvalid;
    wire [31:0] cr_rdata;
    wire ddr_cr_req, tail_req, tail_we;
    wire [31:4] ddr_cr_addr;
    wire [26:2] tail_addr;
    reg mem_ack=0, mem_valid=0, mem_sd=0;
    reg [31:0] mem_data=0;
    integer count=0, reads=0;
    always #5 clk = !clk;

    nds_cart dut (
        .clk, .rst, .tick(1'b1), .owner7, .raw, .ir(1'b1), .dsi,
        .save_type(3'd0), .sv_loaded(21'd0), .rom_size,
        .nand_kind(2'd0), .nand_base(32'd0), .nand_req(), .nand_we(),
        .nand_addr(), .nand_wdata(), .nand_ack(1'b0), .nand_rvalid(1'b0), .nand_rdata(32'd0),
        .key1(1'b0), .k1_q(), .k1_wt(), .k1_sel(3'b0), .k1_byte(),
        .k1_we(1'b0), .k1_d(32'd0),
        .io_req, .io_cpu(owner7), .io_we, .io_be(4'hf), .io_reg,
        .io_wdata, .io_rdata, .irq(), .drq,
        .cr_req, .cr_addr, .cr_ack, .cr_rvalid, .cr_rdata,
        .sv_req(), .sv_we(), .sv_addr(), .sv_be(), .sv_wdata(),
        .sv_ack(1'b0), .sv_rdata(32'd0)
    );

    generate if (WITH_MAP) begin : mapped
        guardian_cart_map mapper (
            .clk_sys(clk), .rst_sys(rst), .reset_ds(rst), .cart_download(1'b0),
            .dl_addr(30'd0), .dl_data(16'd0), .dl_valid(1'b0),
            .ddr_dl_ready(1'b1), .ddr_idle(1'b1), .dl_ready(), .idle(),
            .ddr_dl_valid(), .ddr_dl_addr(),
            .cr_req, .cr_addr, .cr_ack, .cr_rvalid, .cr_rdata,
            .ddr_cr_req, .ddr_cr_addr, .ddr_cr_ack(mem_ack && !mem_sd),
            .ddr_cr_rvalid(mem_valid && !mem_sd), .ddr_cr_rdata(mem_data),
            .tail_req, .tail_we, .tail_addr, .tail_wdata(), .tail_be(),
            .tail_ack(mem_ack && mem_sd), .tail_rvalid(mem_valid && mem_sd),
            .tail_rdata(mem_data), .tail_fault()
        );
    end else begin : direct
        assign cr_ack=mem_ack, cr_rvalid=mem_valid, cr_rdata=mem_data;
    end endgenerate

    task automatic store(input [2:0] idx, input [31:0] word);
        begin
            io_req=1; io_we=1; io_reg=idx; io_wdata=word;
            @(negedge clk);
            io_req=0; io_we=0;
        end
    endtask

    task automatic start(input [7:0] opcode, input [31:0] addr, input burst);
        begin
            store(3'd2, {addr[15:8],addr[23:16],addr[31:24],opcode});
            store(3'd3, {24'd0,addr[7:0]});
            store(3'd1, burst ? 32'ha1000000 : 32'ha7000000);
        end
    endtask

    task automatic take(input [31:0] expected);
        begin
            if (drq !== 1 || cr_req !== 0) $fatal(1,"Wrong DRQ or request at data port");
            io_req=1; io_reg=3'd4;
            @(negedge clk);
            io_req=0;
            if (io_rdata !== expected)
                $fatal(1,"read %08x, expected %08x, size %08x",io_rdata,expected,rom_size);
            count=count+1;
        end
    endtask

    task automatic insert(input [31:0] size, input enhanced, input [31:0] id);
        begin
            rst=1; rom_size=size; dsi=enhanced;
            repeat(2) @(negedge clk);
            rst=0;
            start(8'hb8,0,0);
            if (cr_req !== 0) $fatal(1,"Chip ID should not fetch a line");
            @(negedge clk);
            take(id);
            @(negedge clk);
        end
    endtask

    function automatic [31:0] pattern(input [31:0] addr);
        pattern=addr ^ 32'h681ccba5;
    endfunction

    // Reference from the physical board allocation, independent of the RTL
    // bit slices. SDRAM byte 0x04000000 begins the second rank.
    function automatic [31:0] physical(input [31:0] a);
        if      (a < (384<<20)) physical=32'h28000000+a;
        else if (a < (392<<20)) physical=32'h24800000+a-(384<<20);
        else if (a < (400<<20)) physical=32'h27800000+a-(392<<20);
        else                    physical=32'h01000000+a-(400<<20);
    endfunction

    task automatic fetch(input [31:4] line);
        integer j;
        reg [31:0] wanted;
        begin
            wanted=physical({line,4'd0});
            mem_sd=WITH_MAP && {line,4'd0}>=(400<<20);
            // Backpressure must not change which 16-byte line is requested.
            repeat (3) begin
                if (cr_req !== 1 || cr_addr !== line || drq !== 0)
                    $fatal(1,"wanted %08x got %08x req %b", {line,4'b0},{cr_addr,4'b0},cr_req);
                if (WITH_MAP) begin
                    if (tail_req !== mem_sd || ddr_cr_req !== !mem_sd || tail_we !== 0)
                        $fatal(1,"wrong memory for %08x", {line,4'd0});
                    if (mem_sd && {5'd0,tail_addr,2'd0} !== wanted)
                        $fatal(1,"SDRAM %08x expected %08x",{5'd0,tail_addr,2'd0},wanted);
                    if (!mem_sd && {ddr_cr_addr,4'd0} !== ((wanted-32'h28000000)&32'h1fffffff))
                        $fatal(1,"DDR offset %08x for expected address %08x",{ddr_cr_addr,4'd0},wanted);
                end
                @(negedge clk);
            end
            mem_ack=1;
            @(negedge clk);
            mem_ack=0;
            for (j=0; j<4; j=j+1) begin
                if (drq !== 0 || cr_req !== 0) $fatal(1,"premature data on beat %0d", j);
                @(negedge clk);
                mem_data=pattern({line,j[1:0],2'b00}); mem_valid=1;
                @(negedge clk);
                mem_valid=0;
            end
            reads=reads+1;
        end
    endtask

    task automatic read_card(input [31:0] address, input burst);
        integer i;
        reg [31:0] a;
        begin
            start(8'hb7,address,burst);
            a=address & 32'h1ffffffc;
            if (!raw && a<32'h8000) a=32'h8000 | (a & 32'h1ff);
            for (i=0; i<(burst ? 128 : 1); i=i+1) begin
                if (a>=rom_size) begin
                    if (cr_req !== 0) $fatal(1,"Out-of-range line fetched at %08x",a);
                    if (i==0 || a[3:0]==0) @(negedge clk);
                    take(32'hffffffff);
                end else begin
                    if (i==0 || a[3:0]==0) fetch(a[31:4]);
                    take(pattern(a));
                end
                // A DS transfer wraps inside its original 4 KiB page.
                a[11:0]=a[11:0]+12'd4;
            end
            @(negedge clk);
            if (drq !== 0 || cr_req !== 0) $fatal(1,"Missing end of transfer");
        end
    endtask

    integer bank, page;
    initial begin
        @(negedge clk);
        insert(32'h20000000,1,32'h4000fec2);
        raw=1; read_card(0,0); raw=0; read_card(0,0);
        for (bank=1; bank<=512; bank=bank+1) begin
            owner7=bank[0];
            read_card((bank<<20)-4,0);
            if (bank<512) read_card(bank<<20,0);
        end
        read_card(32'h0ffffffc,1);
        read_card(32'h10000000,1);
        read_card(32'h1ffffffc,1);
        insert(32'h1ffd0000,1,32'h4000fec2);
        read_card(32'h1ffcfff8,0);
        read_card(32'h1ffd0000,0);
        // A page-aligned compact copy still identifies as a 512 MiB DSi
        // card. Exercise each omitted 4 KiB page after a larger cartridge:
        // the card must synthesize FF and never fetch stale backing data.
        insert(281<<20,1,32'h4000fec2);
        read_card((281<<20)-512,1);
        for (page=281<<8; page<(512<<8); page=page+1) begin
            owner7=page[0];
            read_card(page<<12,0);
            read_card((page<<12)+4092,0);
        end
        read_card(281<<20,1);
        read_card(32'h1ffffffc,1);
        $display("PASS compact 281 MiB, 512 MiB chip ID, FF on all 59136 omitted pages");
        insert(32'h10000000,1,32'h4000ffc2);
        read_card(32'h0ffffffc,0);
        read_card(32'h10000000,1);
        insert(32'h08000000,0,32'h00007fc2);
        read_card(32'h07fffffc,0);
        read_card(32'h08000000,0);
        $display("PASS DS cartridge (WITH_MAP=%b): %0d words, %0d lines, 512 MiB bank boundaries, page wrap, chip IDs and smaller replacements",WITH_MAP,count,reads);
        $finish;
    end
endmodule
`default_nettype wire
