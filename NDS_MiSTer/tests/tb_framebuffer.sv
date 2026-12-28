// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_framebuffer;
    reg clk_sys = 0, reset_ds = 1;
    always #5 clk_sys = !clk_sys;
    reg px_valid = 0, px_eng, disp_swap, line_start = 0;
    reg [7:0] px_line, px_x;
    reg [8:0] vcount = 0;
    reg [17:0] px_rgb;
    reg frame_swap = 0, fetch = 0, fetch_transpose, fetch_bank;
    reg [7:0] fetch_line_main, fetch_line_touch;
    reg rd_bank = 0, rd_screen = 0;
    reg [7:0] rd_x;
    wire [17:0] rd_rgb;
    wire frame_ready, fetch_busy, frame_error;
    wire fb_req, fb_we, fb_ack, fb_rvalid;
    wire [18:0] fb_addr;
    wire [63:0] fb_wdata, fb_rdata;
    guardian_framebuffer dut (.*);

    // Saturate the cartridge read port while issuing scanline traffic.
    reg cr_req = 0;
    wire cr_ack, cr_rvalid;
    wire [31:0] cr_rdata;
    wire DDRAM_CLK;
    reg DDRAM_BUSY = 1, DDRAM_DOUT_READY = 0;
    wire [7:0] DDRAM_BURSTCNT, DDRAM_BE;
    wire [28:0] DDRAM_ADDR;
    reg [63:0] DDRAM_DOUT;
    wire [63:0] DDRAM_DIN;
    wire DDRAM_RD, DDRAM_WE;
    guardian_ddram arb (
        .clk(clk_sys), .reset(reset_ds),
        .mr_req(1'b0), .fr_req(1'b0), .sr_req(1'b0), .dl_valid(1'b0),
        .sdss_req(1'b0), .cr_addr(28'd0),
        .mr_we(1'b0), .mr_n8(1'b0), .mr_n16(1'b0), .mr_w4(1'b0), .mr_addr(21'd0),
        .mr_be(4'd0), .mr_wdata(32'd0), .mr_ack(), .mr_wnext(), .mr_rvalid(), .mr_rdata(),
        .fr_pre(1'b0), .fr_we(1'b0), .fr_burst(1'b0), .fr_addr(16'd0), .fr_be(4'd0),
        .fr_wdata(32'd0), .fr_done(), .fr_last(), .fr_rdata(),
        .sr_we(1'b0), .sr_sel(2'd0), .sr_addr(18'd0), .sr_wd(8'd0), .sr_be(4'd0),
        .sr_ack(), .sr_rdata(), .dl_addr(29'd0), .dl_data(16'd0), .dl_ready(), .idle(),
        .sdss_we(1'b0), .sdss_addr(21'd0), .sdss_wdata(32'd0),
        .sdss_ack(), .sdss_rvalid(), .sdss_rdata(), .*);

    reg [35:0] memory [0:393215];
    reg [28:0] addresses [0:3];
    integer due [0:3];
    integer put = 0, get = 0, beat = 0, cycles = 0, writes = 0, cart_words = 0;
    reg [31:0] noise = 32'hbaddbeef;
    reg blocked = 0;
    always @(posedge clk_sys) begin
        cycles = cycles + 1;
        if (cycles > 4000000) $fatal(1,"timeout");
        if (cr_rvalid) begin
            if (cr_rdata !== 32'h1234abcd) $fatal(1,"video data on cartridge port");
            cart_words = cart_words+1;
        end
        if (!DDRAM_BUSY && (DDRAM_RD || DDRAM_WE)) begin
            if (DDRAM_BE !== 8'hff) $fatal(1,"partial beat");
            if (DDRAM_ADDR == 29'h5000000) begin
                if (DDRAM_WE || DDRAM_BURSTCNT !== 2) $fatal(1,"bad cartridge read");
            end else begin
                if (DDRAM_ADDR[28:19] !== 10'h91 || DDRAM_ADDR[18:17] == 3)
                    $fatal(1,"outside framebuffer %h",{DDRAM_ADDR,3'b0});
                if (DDRAM_RD && (DDRAM_BURSTCNT !== 8 || DDRAM_ADDR[2:0] != 0))
                    $fatal(1,"bad framebuffer read");
                if (DDRAM_WE) begin
                    if (DDRAM_BURSTCNT !== 1) $fatal(1,"bad framebuffer write");
                    if (writes >= 3*98304 && DDRAM_ADDR[16]==0) begin
                        case (DDRAM_ADDR[14:10])
                            0: if (DDRAM_DIN[51:36] !== 16'h7e7e) $fatal(1,"edge masks");
                            1: if (DDRAM_DIN[51:36] !== 16'he6e6) $fatal(1,"two gaps");
                            2: if (DDRAM_DIN[51:36] !== 16'hdfdf) $fatal(1,"isolated pair");
                            3: if (DDRAM_DIN[51:36] !== 16'hbfff) $fatal(1,"one-sided");
                            23: if (DDRAM_DIN[51:36] !== 16'h7f7f) $fatal(1,"last line");
                            default: if (DDRAM_DIN[51:36] !== 16'hffff) $fatal(1,"missing mask");
                        endcase
                    end
                    memory[DDRAM_ADDR[18:0]] = DDRAM_DIN[35:0];
                    writes = writes+1;
                end
            end
            if (DDRAM_RD) begin
                if (put-get >= 4) $fatal(1,"read queue overrun");
                addresses[put%4] = DDRAM_ADDR;
                due[put%4] = cycles + 18 + noise[5:2];
                put = put+1;
            end
        end
    end
    always @(negedge clk_sys) begin
        noise = {noise[30:0],noise[31]^noise[21]^noise[1]^noise[0]};
        DDRAM_BUSY = blocked || noise[10:8] < 3;
        DDRAM_DOUT_READY = 0;
        if (get < put && cycles >= due[get%4] && noise[15:14] != 0) begin
            DDRAM_DOUT_READY = 1;
            if (addresses[get%4] == 29'h5000000) begin
                DDRAM_DOUT = {2{32'h1234abcd}};
                beat = beat+1;
                if (beat==2) begin beat = 0; get = get+1; end
            end else begin
                DDRAM_DOUT = {28'd0,memory[addresses[get%4][18:0]+beat]};
                beat = beat+1;
                if (beat==8) begin beat = 0; get = get+1; end
            end
        end
    end

    function automatic [17:0] color(input integer frame_id, input bit bottom, input [7:0] x, y);
        color = {bottom,1'b1,x,y} ^ (18'h1954b * frame_id);
    endfunction

    // Use an explicitly enumerated reference independent of the DUT masks.
    function automatic [17:0] recovered(input bit panel, input [7:0] x,y);
        case(y)
            0: recovered = color(4,panel,x,1);
            7: recovered = color(4,panel,x,6);
            8: recovered = color(4,panel,x,9);
            11: recovered = color(4,panel,x,10);
            12: recovered = color(4,panel,x,13);
            21: recovered = color(4,panel,x,20);
            30: recovered = panel ? 0 : color(4,panel,x,30);
            41: recovered = 0;
            191: recovered = color(4,panel,x,190);
            default: recovered = color(4,panel,x,y);
        endcase
    endfunction

    // Shorten the vertical blank and the horizontal blank. Alternate engine
    // order, changing swap in mid-line to exercise the first-pixel latch.
    task automatic draw(input integer id);
        for (integer y=0; y<=194; y=y+1) begin
            // On boot the DS counter starts at zero, but its first
            // line_start pulse advances to line one.
            @(negedge clk_sys); vcount = y; line_start = id!=1 || y!=0;
            @(negedge clk_sys); line_start = 0;
            if (y<192) begin
                px_valid = 1;
                px_line = y;
                for (integer p=0; p<512; p=p+1) begin
                    px_eng = p[8] ^ y[0];
                    disp_swap = y[1] ^ (p>50);
                    px_x = p[7:0];
                    px_rgb = color(id,px_eng == y[1],px_x,px_line);
                    if (id==4) begin
                        px_valid = !(y==0 || y==7 || y==8 || y==11 || y==12 || y==21 || y==191 ||
                                     (y==30 && px_eng==y[1]));
                        if (y==41) px_rgb = 0; // a genuinely black line
                    end
                    @(negedge clk_sys);
                end
                px_valid = 0;
            end else repeat (512) @(negedge clk_sys);
            repeat (2400) @(negedge clk_sys);
        end
        repeat (17000) @(negedge clk_sys);
        if (frame_error) $fatal(1,"missed strip or line deadline");
        if (writes != id * 98304) $fatal(1,"wrote %0d words",writes);
    endtask

    integer worst = 0, checks = 0;
    task automatic scan(input integer id, input bit swap, bank, vertical, input [7:0] top, touch);
        integer start;
        reg [7:0] line_num;
        reg [17:0] expected;
        @(negedge clk_sys);
        fetch_bank = bank; fetch_transpose = vertical;
        fetch_line_main = top; fetch_line_touch = touch;
        frame_swap = swap; fetch = 1;
        @(negedge clk_sys); fetch = 0; frame_swap = 0;
        start = cycles;
        if (!frame_ready || !fetch_busy) $fatal(1,"no scanline fetch");
        while (fetch_busy) @(negedge clk_sys);
        if (cycles-start > worst) worst = cycles-start;
        if (cycles-start >= 1578 || frame_error) $fatal(1,"scanline late");
        rd_bank = bank;
        for (integer s=0; s<2; s=s+1) begin
            rd_screen = s[0];
            line_num = rd_screen ? touch : top;
            for (integer x=0; x<(vertical ? 192 : 256); x=x+1) begin
                rd_x = rd_screen ? ((vertical ? 191 : 255)-x) : x;
                expected = vertical ? color(id,rd_screen,line_num,rd_x) :
                                      color(id,rd_screen,rd_x,line_num);
                @(negedge clk_sys);
                if (id==4) expected = vertical ? recovered(rd_screen,line_num,rd_x) :
                                                  recovered(rd_screen,rd_x,line_num);
                if (rd_rgb !== expected)
                    $fatal(1,"frame %d V%0d screen %0d line %d x %d expected %h got %h",
                           id,vertical,rd_screen,line_num,rd_x,expected,rd_rgb);
                checks = checks+1;
            end
        end
    endtask

    initial begin
        repeat (5) @(negedge clk_sys); reset_ds = 0;
        draw(1);
        if (frame_ready || rd_rgb !== 0) $fatal(1,"published before VS");
        // Reproduce the launch alignment that put two fetches 16 clocks
        // apart. No read may start on the free-running raster.
        if (!dut.pending_valid) $fatal(1,"missing completed first frame");
        @(negedge clk_sys); frame_swap=1;
        @(negedge clk_sys); frame_swap=0; fetch=1; fetch_bank=1;
        @(negedge clk_sys); fetch=0;
        repeat (14) @(negedge clk_sys);
        vcount=0; line_start=1;
        @(negedge clk_sys); line_start=0; fetch=1; fetch_bank=0;
        @(negedge clk_sys); fetch=0;
        if (frame_ready || fetch_busy || frame_error || !dut.pending_valid)
            $fatal(1,"published or fetched before synchronized blanking");
        $display("PASS first frame retained across DS relock and 16-clock fetch collision");
        cr_req = 1;
        scan(1,1,0,0,0,191);
        // Prefetch both orientations during simultaneous DS capture and DMA.
        fork
            draw(2);
            begin
                for (integer y=0; y<192; y=y+1) begin
                    scan(1,0,1,0,y,191-y);
                    scan(1,0,0,1,255-y,y);
                end
            end
        join
        scan(1,0,1,1,0,255);
        draw(3);
        scan(1,0,0,0,191,0);
        scan(3,1,1,1,255,0);
        scan(3,0,0,0,47,48);
        if (cart_words < 1000) $fatal(1,"cartridge starved");
        draw(4);
        for (integer y=0; y<192; y=y+1)
            scan(4,y==0,y[0],0,y,191-y);
        for (integer x=0; x<256; x=x+1)
            scan(4,0,x[0],1,x,255-x);
        $display("PASS dropped pairs, strip edges, one-sided gaps and true black intact, both orientations");
        // A lost deadline must invalidate the new scan, never publish a
        // partially overwritten frame or leave a previous frame on reset.
        blocked = 1;
        @(negedge clk_sys); fetch = 1;
        @(negedge clk_sys); fetch = 0;
        repeat (1600) @(negedge clk_sys); fetch = 1;
        @(negedge clk_sys); fetch = 0;
        if (!frame_error) $fatal(1,"underflow undetected");
        reset_ds = 1; cr_req = 0;
        repeat (4) @(negedge clk_sys); blocked = 0;
        repeat (100) @(negedge clk_sys);
        if (frame_ready || fetch_busy || frame_error || rd_rgb !== 0) $fatal(1,"bad reset");
        $display("PASS framebuffer: %0d pixels, %0d DDR writes, %0d cart words, slowest fetch %0d clocks",
                 checks,writes,cart_words,worst);
        $finish;
    end
endmodule
`default_nettype wire
