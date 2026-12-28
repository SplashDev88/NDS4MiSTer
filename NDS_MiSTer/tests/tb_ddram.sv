// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_ddram;
    reg clk = 0, reset = 1;
    always #5 clk = !clk;
    reg mr_req = 0, mr_we, mr_n8, mr_n16, mr_w4;
    reg [22:2] mr_addr;
    reg [3:0] mr_be;
    reg [31:0] mr_wdata;
    wire mr_ack, mr_wnext, mr_rvalid;
    wire [31:0] mr_rdata;
    reg fr_req = 0, fr_we, fr_burst;
    wire fr_pre = fr_req;
    reg [17:2] fr_addr;
    reg [3:0] fr_be;
    reg [31:0] fr_wdata;
    wire fr_done, fr_last;
    wire [31:0] fr_rdata;
    reg sr_req = 0, sr_we;
    reg [1:0] sr_sel;
    reg [19:2] sr_addr;
    reg [7:0] sr_wd;
    reg [3:0] sr_be;
    wire sr_ack;
    wire [31:0] sr_rdata;
    reg cr_req = 0;
    reg [31:4] cr_addr;
    wire cr_ack, cr_rvalid;
    wire [31:0] cr_rdata;
    reg dl_valid = 0;
    reg [28:0] dl_addr;
    reg [15:0] dl_data;
    wire dl_ready, idle;
    reg sdss_req = 0, sdss_we;
    reg [22:2] sdss_addr;
    reg [31:0] sdss_wdata;
    wire sdss_ack, sdss_rvalid;
    wire [31:0] sdss_rdata;

    wire DDRAM_CLK;
    reg DDRAM_BUSY = 0, DDRAM_DOUT_READY = 0;
    wire [7:0] DDRAM_BURSTCNT, DDRAM_BE;
    wire [28:0] DDRAM_ADDR;
    reg [63:0] DDRAM_DOUT;
    wire [63:0] DDRAM_DIN;
    wire DDRAM_RD, DDRAM_WE;
    guardian_ddram dut (
        .fb_req(1'b0), .fb_we(1'b0), .fb_addr(19'd0), .fb_wdata(64'd0),
        .fb_ack(), .fb_rvalid(), .fb_rdata(), .*);

    // Store only test windows at the edges and middle of each mapped range.
    // Use physical byte addresses throughout the scoreboard.
    localparam [31:0] ROM = 'h28000000, BIOS = 'h24000000, MAIN = 'h25000000, FAST = 'h25800000;
    function automatic integer ix(input [31:0] a);
        case (a[31:12])
            'h28000: ix = 0;
            'h37fff: ix = 1;
            'h24000: ix = 2;
            'h24100: ix = 3;
            'h24200: ix = 4;
            'h24300: ix = 5;
            'h25000: ix = 6;
            'h25400: ix = 7;
            'h257ff: ix = 8;
            'h25800: ix = 9;
            'h2583f: ix = 10;
            'h26000: ix = 11;
            'h26400: ix = 12;
            default: $fatal(1,"Unmapped byte address %h", a);
        endcase
        ix = ix * 1024 + a[11:2];
    endfunction
    reg [31:0] memory [0:13311], expected [0:13311];

    // Avalon command side and read side run independently. The read response
    // can arrive while the *next* command is stalled.
    reg stall_commands = 0, stall_reads = 0;
    integer put = 0, get = 0, returned = 0, max_pending = 0, accepted = 0;
    reg [31:0] addr_q [0:7];
    integer length_q [0:7];
    reg stalled = 0;
    wire [110:0] payload = {DDRAM_RD,DDRAM_WE,DDRAM_ADDR,DDRAM_BURSTCNT,DDRAM_BE,DDRAM_DIN};
    reg [110:0] previous;
    wire [31:0] byte_addr = {DDRAM_ADDR,3'b000};
    always @(posedge clk) begin
        if (stalled && payload !== previous) $fatal(1,"Avalon command changed during waitrequest");
        previous = payload;
        stalled = DDRAM_BUSY && (DDRAM_RD || DDRAM_WE);
        if (DDRAM_RD && DDRAM_WE) $fatal(1,"Read and write together");
        if (!DDRAM_BUSY && (DDRAM_RD || DDRAM_WE)) begin
            accepted = accepted + 1;
            if (DDRAM_RD) begin
                if (DDRAM_BE !== 'hff || !(DDRAM_BURSTCNT == 1 || DDRAM_BURSTCNT == 2 ||
                          DDRAM_BURSTCNT == 4 || DDRAM_BURSTCNT == 8)) $fatal(1,"Bad read");
                if (byte_addr % (DDRAM_BURSTCNT*8) != 0) $fatal(1,"Unaligned read");
                addr_q[put%8] = byte_addr;
                length_q[put%8] = DDRAM_BURSTCNT;
                put = put+1;
                if (put-get > 4) $fatal(1,"Too many reads");
                if (put-get > max_pending) max_pending = put-get;
            end else begin
                if (DDRAM_BURSTCNT !== 1 || DDRAM_BE == 0) $fatal(1,"Bad write");
                for (integer i=0; i<8; i=i+1)
                    if (DDRAM_BE[i]) memory[ix(byte_addr+i)][(i%4)*8+:8] = DDRAM_DIN[i*8+:8];
            end
        end
    end
    always @(negedge clk) begin
        DDRAM_BUSY = stall_commands || $urandom_range(0,4)<2;
        DDRAM_DOUT_READY = 0;
        if (!stall_reads && get != put && $urandom_range(0,3)!=0) begin
            DDRAM_DOUT_READY = 1;
            DDRAM_DOUT = {memory[ix(addr_q[get%8]+returned*8+4)], memory[ix(addr_q[get%8]+returned*8)]};
            returned = returned+1;
            if (returned == length_q[get%8]) begin
                get = get+1;
                returned = 0;
            end
        end
    end

    task automatic load_page(input [31:0] address);
        for (integer i=0; i<128; i=i+1) begin
            @(negedge clk);
            dl_valid = 1; dl_addr = address-ROM+i*2; dl_data = $urandom;
            do @(posedge clk); while (!dl_ready);
            expected[ix(address+i*2)][(i%2)*16+:16] = dl_data;
        end
        @(negedge clk); dl_valid = 0;
    endtask

    task automatic main_read(input [31:0] address, input integer n);
        integer pos, left;
        @(negedge clk);
        mr_req = 1; mr_we = 0; mr_addr = (address-MAIN)>>2;
        mr_n8 = n != 4; mr_n16 = n == 16; mr_w4 = 0;
        do @(posedge clk); while (!mr_ack);
        @(negedge clk); mr_req = 0;
        pos = n == 8 ? address[4:2] : 0;
        left = n;
        while (left>0) begin
            @(posedge clk);
            if (mr_ack || mr_wnext) $fatal(1,"Unexpected MR strobe");
            if (mr_rvalid) begin
                if (mr_rdata !== expected[ix((address & ~(n*4-1))+pos*4)])
                    $fatal(1,"MR %h length %0d word %0d mismatch %h", address,n,pos,mr_rdata);
                pos = (pos+1)%n;
                left = left-1;
            end
        end
    endtask

    task automatic main_write(input [31:0] address, input integer n);
        integer written;
        @(negedge clk);
        mr_req = 1; mr_we = 1; mr_addr = (address-MAIN)>>2;
        mr_n8 = n != 1; mr_n16 = 0; mr_w4 = n == 4;
        mr_wdata = $urandom; mr_be = n == 1 ? $urandom_range(1,15) : 15;
        written = 0;
        forever begin
            @(posedge clk);
            if (mr_ack) begin
                if (mr_wnext || (n>1 && written!=n)) $fatal(1,"Bad MR ack");
                if (n==1)
                    for (integer i=0; i<4; i=i+1)
                        if (mr_be[i]) expected[ix(address)][i*8+:8] = mr_wdata[i*8+:8];
                break;
            end
            if (mr_wnext) begin
                if (n == 1 || written == n) $fatal(1,"Extra MR word");
                expected[ix(address+4*written)] = mr_wdata;
                written = written+1;
                @(negedge clk);
                // The 3D queue advances its head while the write is in progress.
                mr_addr = mr_addr+1'b1;
                mr_wdata = $urandom;
            end
        end
        @(negedge clk); mr_req = 0;
    endtask

    task automatic fast(input [31:0] address, input bit wr, input bit burst);
        integer left, pos;
        @(negedge clk);
        fr_req = 1; fr_we = wr; fr_burst = burst; fr_addr = (address-FAST)>>2;
        fr_be = $urandom_range(1,15); fr_wdata = $urandom;
        left = burst ? 4 : 1;
        pos = address[3:2];
        while (left>0) begin
            @(posedge clk);
            if (fr_done) begin
                if (fr_last !== (left==1)) $fatal(1,"Bad FR last");
                if (wr) begin
                    for (integer i=0; i<4; i=i+1)
                        if (fr_be[i]) expected[ix(address)][i*8+:8] = fr_wdata[i*8+:8];
                end else if (fr_rdata !== expected[ix((address & ~15)+pos*4)])
                    $fatal(1,"FR %h word %0d mismatch %h",address,pos,fr_rdata);
                left = left-1;
                pos = (pos+1)%4;
            end
        end
        @(negedge clk); fr_req = 0;
    endtask

    task automatic boot(input [31:0] address, input bit wr);
        integer lane;
        @(negedge clk);
        sr_req = 1; sr_we = wr; sr_addr = address[19:2]; sr_sel = address[21:20];
        lane = $urandom_range(0,3); sr_be = 1<<lane; sr_wd = $urandom;
        do @(posedge clk); while (!sr_ack);
        if (wr) expected[ix(address)][lane*8+:8] = sr_wd;
        else if (sr_rdata !== expected[ix(address)]) $fatal(1,"SR %h mismatch %h",address,sr_rdata);
        @(negedge clk); sr_req = 0;
    endtask

    task automatic cart(input [31:0] address);
        integer n;
        @(negedge clk); cr_req = 1; cr_addr = (address-ROM)>>4;
        do @(posedge clk); while (!cr_ack);
        @(negedge clk); cr_req = 0;
        n = 0;
        while (n<4) begin
            @(posedge clk);
            if (cr_ack) $fatal(1,"Extra CR ack");
            if (cr_rvalid) begin
                if (cr_rdata !== expected[ix(address+n*4)]) $fatal(1,"CR %h mismatch",address+n*4);
                n = n+1;
            end
        end
    endtask

    task automatic state_access(input [31:0] address, input bit wr);
        @(negedge clk);
        sdss_req = 1; sdss_we = wr; sdss_addr = address[22:2]; sdss_wdata = $urandom;
        do @(posedge clk); while (!sdss_ack);
        @(negedge clk); sdss_req = 0;
        if (wr) expected[ix(address)] = sdss_wdata;
        else begin
            do @(posedge clk); while (!sdss_rvalid);
            if (sdss_rdata !== expected[ix(address)]) $fatal(1,"SS %h mismatch",address);
        end
    endtask

    initial begin
        for (integer i=0; i<13312; i=i+1) begin
            memory[i] = $urandom;
            expected[i] = memory[i];
        end
        repeat (4) @(negedge clk);
        reset = 0;
        load_page(ROM);
        load_page(ROM+'hffff000);
        for (integer i=0; i<4; i=i+1) load_page(BIOS+(i<<20));
        wait (idle);
        // All four clients can be pending at once.
        stall_reads = 1;
        fork
            main_read(MAIN+28,8);
            fast(FAST+12,0,1);
            boot(BIOS+12,0);
            cart(ROM);
            begin repeat (40) @(posedge clk); stall_reads = 0; end
        join
        if (max_pending != 4) $fatal(1,"Clients serialized");
        fork
            begin
                for (integer i=0; i<300; i=i+1) begin
                    integer a, n;
                    a = MAIN+(i%3==0 ? 0 : i%3==1 ? 'h400000 : 'h7ff000)+$urandom_range(0,63)*64;
                    n = (i%3==0) ? 1 : (i%3==1 ? 4 : 8);
                    main_write(a+(n==1 ? i%16*4 : n==4 ? (i%4)*16 : (i%2)*32), n);
                    main_read(a+(i%16)*4, 4);
                    main_read(a+(i%16)*4, 8);
                    main_read(a+(i%16)*4,16);
                end
            end
            begin
                for (integer i=0; i<300; i=i+1) begin
                    integer a;
                    a = FAST+(i%2==0 ? 0 : 'h3f000)+$urandom_range(0,255)*16+(i%4)*4;
                    fast(a,1,0);
                    fast(a,0,0);
                    fast(a,0,1);
                end
            end
            begin
                for (integer i=0; i<300; i=i+1) begin
                    integer a;
                    a = BIOS+((i%4)<<20)+$urandom_range(0,63)*4;
                    boot(a,0);
                    boot(a,1);
                    boot(a,0);
                end
            end
            begin
                for (integer i=0; i<300; i=i+1) cart(ROM+(i%2 ? 'hffff000 : 0)+(i%16)*16);
            end
            begin
                for (integer i=0; i<300; i=i+1) begin
                    integer a;
                    a = (i%2 ? 'h26000000 : 'h26400000)+$urandom_range(0,1023)*4;
                    state_access(a,0);
                    state_access(a,1);
                    state_access(a,0);
                end
            end
        join
        wait (idle);

        // Reset after a read was issued with waitrequest high. A second
        // request must wait for stale data even after the reset is released.
        @(posedge clk);
        stall_commands = 1; stall_reads = 1;
        @(negedge clk);
        mr_req = 1; mr_we = 0; mr_addr = 0; mr_n8 = 1; mr_n16 = 1;
        do @(posedge clk); while (!mr_ack);
        @(negedge clk); mr_req = 0; reset = 1;
        @(negedge clk); reset = 0;
        repeat (5) @(posedge clk);
        stall_commands = 0;
        repeat (10) @(posedge clk);
        stall_reads = 0;
        fork
            main_read(MAIN+'h40003c,8);
            cart(ROM+32);
            begin
                repeat (8) begin
                    @(posedge clk);
                    if (mr_rvalid || cr_rvalid) $fatal(1,"Old response leaked");
                end
            end
        join
        wait (idle);
        for (integer i=0; i<13312; i=i+1)
            if (expected[i] !== memory[i]) $fatal(1,"Memory word %0d corrupted", i);
        $display("PASS DDRAM: %0d commands, %0d read bursts, %0d in flight, reset drained",accepted,put,max_pending);
        $finish;
    end
    initial begin
        repeat (250000) @(posedge clk);
        $fatal(1,"Timeout");
    end
endmodule
`default_nettype wire
