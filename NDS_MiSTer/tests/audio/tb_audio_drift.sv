// SPDX-License-Identifier: GPL-3.0-or-later
// Advance the source a little faster and slower than nominal so uncorrected
// clocks would exhaust the 8-pair underrun margin and 24-pair overrun margin.
// CDC with unrelated clocks is covered in tb_audio and the spectrum bench.
`timescale 1ns/1ps
module tb_audio_drift;
    reg clk=0, reset=1;
    always #1 clk=!clk;
    reg [31:0] rate;
    reg [38:0] phase=0;
    wire [39:0] next={1'b0,phase}+{8'd0,rate};
    wire signed [15:0] left,right;
    wire overflow,underflow,valid;
    wire [6:0] level;
    nds_audio_polyphase_fir #(.AUDIO_CLOCKS_PER_OUTPUT(128)) fir (
        .audio_clock(clk), .source_clock(clk), .rate96(1'b0),
        .source_reset(reset), .audio_reset(reset), .source_valid(next[39]),
        .source_left(16'sd1234), .source_right(-16'sd4321),
        .audio_left(left), .audio_right(right), .output_valid(valid),
        .overflow_fault(overflow), .underrun_fault(underflow),
        .available_samples(level),.overrun_event(),.underrun_event(),
        .clip_event(),.rail_event());
    integer produced,lo,hi;
    always @(posedge clk) begin
        phase<=reset ? 0 : next[38:0];
        if (reset) begin produced<=0;lo<=64;hi<=0;end
        else if (valid) begin
            if (left!==16'sd1234 || right!==-16'sd4321) $fatal(1,"DC error");
            if (level<lo) lo<=level;
            if (level>hi) hi<=level;
            produced<=produced+1;
        end
    end
    initial begin
        for (integer i=0;i<2;i++) begin
            rate=i ? 32'hAE8D4F30 + 32'd1464256 : 32'hAE8D4F30 - 32'd1464256;
            reset=1;
            repeat(16) @(negedge clk);
            reset=0;
            repeat(128*96000) @(negedge clk);
            if (overflow || underflow || lo<35 || hi>44 || produced<95900)
                $fatal(1,"drift intervals %d level %d..%d",produced,lo,hi);
            $display("PASS %0d ppm source drift, %0d output pairs, queue %0d..%0d",i?500:-500,produced,lo,hi);
        end
        $finish;
    end
endmodule
