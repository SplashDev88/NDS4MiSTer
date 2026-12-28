// SPDX-License-Identifier: GPL-3.0-or-later
// Check actual Avalon pins after both the cartridge mapper and the DDR3
// arbiter. Each line is downloaded as eight halfwords and fetched as a pair
// of 64-bit beats. The scoreboard uses board addresses, never internal offsets.
`timescale 1ns/1ps
`default_nettype none
module tb_cart512_ddr;
    reg clk=0, reset=1;
    always #5 clk=!clk;
    reg [29:0] dl_addr=0;
    reg [15:0] dl_data=0;
    reg dl_valid=0, cr_req=0;
    reg [31:4] cr_addr=0;
    wire dl_ready, idle, cr_ack, cr_rvalid, tail_req, tail_fault;
    wire [31:0] cr_rdata;
    wire ddr_dl_valid, ddr_dl_ready, ddr_idle, ddr_cr_req, ddr_cr_ack, ddr_cr_rvalid;
    wire [28:0] ddr_dl_addr;
    wire [31:4] ddr_cr_addr;
    wire [31:0] ddr_cr_rdata;
    guardian_cart_map mapper (
        .clk_sys(clk), .rst_sys(reset), .reset_ds(dl_valid), .cart_download(1'b0),
        .tail_ack(1'b0), .tail_rvalid(1'b0), .tail_rdata(32'd0),
        .tail_we(), .tail_addr(), .tail_wdata(), .tail_be(), .*
    );

    reg [4:0] controls=0;
    reg [31:0] target=0;
    wire [4:0] ack;
    wire [28:0] DDRAM_ADDR;
    wire [7:0] DDRAM_BE, DDRAM_BURSTCNT;
    wire [63:0] DDRAM_DIN;
    wire DDRAM_RD, DDRAM_WE;
    reg DDRAM_BUSY=0;
    reg [4:0] reply=0;
    reg [127:0] memory;
    wire DDRAM_DOUT_READY=reply[1] || reply[4];
    wire [63:0] DDRAM_DOUT=reply[1] ? memory[63:0] : memory[127:64];
    guardian_ddram ddr (
        .clk, .reset, .dl_valid(ddr_dl_valid), .dl_addr(ddr_dl_addr),
        .dl_data, .dl_ready(ddr_dl_ready), .idle(ddr_idle),
        .cr_req(ddr_cr_req), .cr_addr(ddr_cr_addr), .cr_ack(ddr_cr_ack),
        .cr_rvalid(ddr_cr_rvalid), .cr_rdata(ddr_cr_rdata),
        .mr_req(controls[0]), .mr_we(1'b1), .mr_n8(1'b0), .mr_n16(1'b0), .mr_w4(1'b0),
        .mr_addr(target[22:2]), .mr_be(4'hf), .mr_wdata(32'h55555555), .mr_ack(ack[0]),
        .fr_req(controls[1]), .fr_pre(controls[1]), .fr_we(1'b1), .fr_burst(1'b0),
        .fr_addr(target[17:2]), .fr_be(4'hf), .fr_wdata(32'h55555555), .fr_done(ack[1]),
        .sr_req(controls[2]), .sr_we(1'b1), .sr_sel(target[21:20]),
        .sr_addr(target[19:2]), .sr_be(4'hf), .sr_wd(8'h55), .sr_ack(ack[2]),
        .fb_req(controls[3]), .fb_we(1'b1), .fb_addr(target[21:3]),
        .fb_wdata(64'h5555555555555555), .fb_ack(ack[3]),
        .sdss_req(controls[4]), .sdss_we(1'b1), .sdss_addr(target[22:2]),
        .sdss_wdata(32'h55555555), .sdss_ack(ack[4]),
        .mr_wnext(), .mr_rvalid(), .mr_rdata(), .fr_last(), .fr_rdata(), .sr_rdata(),
        .fb_rvalid(), .fb_rdata(), .sdss_rvalid(), .sdss_rdata(), .DDRAM_CLK(), .*
    );

    reg [127:0] wanted;
    integer writes=0, reads=0, controls_checked=0, halfwords=0, stalls=0;
    reg [7:0] control_be=0;
    wire [31:0] physical={DDRAM_ADDR,3'd0};
    wire [110:0] payload={DDRAM_RD,DDRAM_WE,DDRAM_ADDR,DDRAM_BURSTCNT,DDRAM_BE,DDRAM_DIN};
    reg stalled=0;
    reg [110:0] held;
    always @(posedge clk) begin
        DDRAM_BUSY <= $urandom_range(0,4)<2;
        reply <= {reply[3:0],DDRAM_RD && !DDRAM_BUSY};
        if (tail_req || tail_fault) $fatal(1,"DDR transaction sent to SDRAM at %08x",target);
        if (stalled && payload!==held) $fatal(1,"Avalon command changed under backpressure");
        stalled = DDRAM_BUSY && (DDRAM_RD || DDRAM_WE);
        if (stalled) stalls=stalls+1;
        held=payload;
        if (!DDRAM_BUSY && DDRAM_WE) begin
            if (DDRAM_RD || DDRAM_BURSTCNT!==1) $fatal(1,"bad Avalon write");
            if (control_be!=0) begin
                if (physical!=={target[31:3],3'd0} || DDRAM_BE!==control_be ||
                    DDRAM_DIN!==64'h5555555555555555)
                    $fatal(1,"control write at %08x wanted %08x",physical,target);
                controls_checked=controls_checked+1;
            end else begin
                if (writes>=8 || physical!==(target+(writes/4)*8) ||
                    DDRAM_BE!==(8'h03 << ((writes%4)*2)))
                    $fatal(1,"halfword %0d at %08x be %02x wanted line %08x",writes,physical,DDRAM_BE,target);
                memory[writes*16+:16]=DDRAM_DIN[(writes%4)*16+:16];
                writes=writes+1;
                halfwords=halfwords+1;
            end
        end
        if (!DDRAM_BUSY && DDRAM_RD) begin
            if (physical!==target || DDRAM_BE!==8'hff || DDRAM_BURSTCNT!==2 || writes!=8)
                $fatal(1,"read at %08x wanted %08x",physical,target);
            reads=reads+1;
        end
    end

    task automatic line(input [29:0] logical, input [31:0] board, input bit cart);
        integer i;
        begin
            @(negedge clk);
            target=board; writes=0; memory='x;
            wanted={$urandom,$urandom,$urandom,$urandom};
            dl_valid=1;
            for (i=0; i<8; i=i+1) begin
                dl_addr=logical+i*2;
                dl_data=wanted[16*i+:16];
                do @(posedge clk); while (!dl_ready);
                @(negedge clk);
            end
            dl_valid=0;
            while (!idle) @(negedge clk);
            if (writes!=8 || memory!==wanted) $fatal(1,"bad download to %08x",board);
            if (cart) begin
                cr_req=1; cr_addr={3'd0,logical[28:4]};
                do @(posedge clk); while (!cr_ack);
                @(negedge clk); cr_req=0;
                for (i=0; i<4; i=i+1) begin
                    do @(posedge clk); while (!cr_rvalid);
                    if (cr_rdata!==wanted[32*i+:32])
                        $fatal(1,"wrong word %0d at %08x",i,board);
                end
            end
        end
    endtask

    task automatic window(input integer first, last, input [31:0] base);
        integer i;
        reg [29:0] logical;
        reg [31:0] board;
        begin
            for (i=first; i<last; i=i+1) begin
                logical=i<<20;
                logical[29]=logical[28]; // download tag for the upper cartridge
                board=base+((i-first)<<20);
                line(logical,board,1);
                line(logical+30'hffff0,board+32'hffff0,1);
            end
        end
    endtask

    task automatic control(input integer channel, input [31:0] board);
        integer n;
        begin
            @(negedge clk);
            n=controls_checked; target=board;
            control_be=channel==3 ? 8'hff : board[2] ? 8'hf0 : 8'h0f;
            controls[channel]=1;
            do @(posedge clk); while (!ack[channel]);
            @(negedge clk); controls=0;
            while (!idle) @(negedge clk);
            if (controls_checked!=n+1) $fatal(1,"control %0d write count",channel);
            control_be=0;
        end
    endtask

    initial begin
        repeat(4) @(negedge clk);
        reset=0;
        // Same byte offsets as the upper cartridge, but without the tag.
        line(30'h10000000,32'h24000000,0);
        line(30'h10100000,32'h24100000,0);
        line(30'h10200000,32'h24200000,0);
        line(30'h11824000,32'h25824000,0);
        window(0,384,32'h28000000);
        window(384,392,32'h24800000);
        window(392,400,32'h27800000);
        control(0,32'h25000000); control(0,32'h257ffffc);
        control(1,32'h25820000); control(1,32'h25827ffc);
        control(2,32'h24200000); control(2,32'h2423fffc);
        control(3,32'h24400000); control(3,32'h247ffff8);
        control(4,32'h26000000); control(4,32'h26400ffc);
        if (reads!=800 || stalls==0 || halfwords!=6432) $fatal(1,"incomplete test");
        $display("PASS cartridge Avalon pins: %0d lines read, %0d halfwords, %0d controls, %0d stalls",reads,halfwords,controls_checked,stalls);
        $finish;
    end
    initial begin
        repeat(100000) @(posedge clk);
        $fatal(1,"timeout at %08x",target);
    end
endmodule
`default_nettype wire
