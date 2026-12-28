// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_mic;
    reg clk = 0, rst = 1, mic = 0, pen = 0;
    reg io_req = 0, io_we = 0;
    reg [31:0] io_wdata = 0;
    wire [31:0] io_rdata;
    wire pen_down;
    always #5 clk = !clk;

    nds_spi #(.TCQ(1), .RDZ(1), .FWR(1)) dut (
        .clk, .rst, .tick(1'b1), .io_req, .io_we, .io_be(4'hf),
        .io_wdata, .io_rdata, .irq(), .pwr_off(), .bl_off(),
        .fw_req(), .fw_addr(), .fw_half(1'b0), .fw_ack(1'b0),
        .fw_rdata(32'd0), .fw_we(), .fw_wd(), .fw_be(),
        .mic, .pen, .pen_down, .tx(8'ha3), .ty(8'h46),
        .kx(14'd4096), .ky(14'd4096), .ox(14'd8), .oy(14'd8)
    );

    // ARM7 word store to SPICNT + SPIDATA, then poll the registered read
    // response. Device 2, baud 0. Release CS on the last dummy byte.
    task automatic transfer(input [7:0] data, input hold, output [7:0] answer);
        integer n;
        begin
            io_req = 1;
            io_we = 1;
            io_wdata = {8'd0, data, hold ? 16'h8a00 : 16'h8200};
            @(negedge clk);
            io_we = 0;
            for (n = 0; n < 64; n = n + 1) begin
                @(negedge clk);
                if (io_rdata[7] !== 1'b1) $fatal(1, "SPI busy dropped at tick %0d", n);
            end
            @(negedge clk);
            if (io_rdata[7] !== 1'b0) $fatal(1, "SPI did not complete");
            answer = io_rdata[23:16];
            io_req = 0;
        end
    endtask

    task automatic adc(input [7:0] command, output [11:0] sample);
        reg [7:0] dummy, hi, lo;
        begin
            transfer(command, 1, dummy);
            transfer(8'd0, 1, hi);
            transfer(8'd0, 0, lo);
            sample = {hi[6:0], lo[7:3]};
            if ({hi[7], lo[2:0]} !== 4'b0 || ^sample === 1'bx)
                $fatal(1, "Invalid ADC response %h %h for command %h", hi, lo, command);
            if (command[3] && sample[3:0] !== 4'b0)
                $fatal(1, "8-bit ADC returned nonzero low bits in %h", sample);
        end
    endtask

    task automatic check_pen(input pressed);
        reg [11:0] x, y;
        begin
            pen = pressed;
            adc(8'hd0, x);
            adc(8'h90, y);
            if (pen_down !== pressed || x !== (pressed ? 12'ha38 : 12'h000) ||
                y !== (pressed ? 12'h468 : 12'hfff))
                $fatal(1, "Pen %b mic %b read X=%h Y=%h", pressed, mic, x, y);
        end
    endtask

    // Test both ADC precisions without assuming an exact LFSR sequence.
    task automatic check_mic(input [7:0] command);
        reg [4095:0] seen;
        reg [11:0] sample;
        integer count;
        begin
            seen = 0;
            count = 0;
            repeat (32) begin
                adc(command, sample);
                if (!mic && sample !== 12'h800) $fatal(1, "Idle mic read %h", sample);
                if (!seen[sample]) count = count + 1;
                seen[sample] = 1;
            end
            if (mic && (count < 8 || ~|seen[2047:0] || ~|seen[4095:2049]))
                $fatal(1, "Wind must vary across midscale, got %0d distinct samples", count);
            if (mic) $display("Held blow command %h produced %0d distinct readings", command, count);
        end
    endtask

    initial begin
        repeat (3) @(negedge clk);
        rst = 0;
        check_pen(0);
        check_mic(8'he4);
        check_pen(1);
        mic = 1;
        check_mic(8'he4);
        check_pen(1);
        check_pen(0);
        check_mic(8'hec);
        mic = 0;
        check_mic(8'he4);
        check_mic(8'hec);
        check_pen(1);
        $display("PASS microphone ADC idle, blow, release, and pen X/Y");
        $finish;
    end
endmodule
`default_nettype wire
