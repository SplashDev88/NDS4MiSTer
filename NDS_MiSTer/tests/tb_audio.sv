// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_audio;
    reg clk_sys=0, clk_audio=0, reset_ds=1, rate96=0;
    always #7.46 clk_sys=!clk_sys;
    always #20.345 clk_audio=!clk_audio;
    reg [15:0] audio_l=0, audio_r=0, snd_wait_max=0;
    reg [31:0] snd_late=0;
    reg audio_valid=0, snapshot=0;
    wire [15:0] out_l, out_r;
    wire [63:0] audio_stats;
    guardian_audio dut (.*);
    integer clocks=0, last=-1, pairs=0, good=0;
    integer sync_errors=0, min_level=64, max_level=0;
    reg steady=0;
    always @(negedge clk_audio) begin
        clocks++;
        if (dut.mute || dut.rate_change) last=-1;
        if (dut.pair_ready) begin
            pairs++;
            if (steady) begin
                if (last>=0 && clocks-last!=(rate96?256:512)) $fatal(1,"cadence");
                if (out_l!==16'sd9000 || out_r!==-16'sd4001)
                    $fatal(1,"crossed pair, mixed samples or incorrect DC gain %d %d",out_l,out_r);
                if (dut.level<min_level) min_level=dut.level;
                if (dut.level>max_level) max_level=dut.level;
                if (dut.fir.overflow_fault || dut.fir.underrun_fault) $fatal(1,"stream fault");
                last=clocks;
                good++;
            end
        end
    end
    task automatic send(input integer period, input signed [15:0] left,right);
        begin
            repeat (period-1) @(negedge clk_sys);
            audio_valid=1; audio_l=left; audio_r=right;
            @(negedge clk_sys); audio_valid=0;
            // Changes outside the strobe must not leak across the clocks.
            audio_l=16'h1234; audio_r=16'heeed;
        end
    endtask
    task automatic snap;
        begin
            @(negedge clk_sys);snapshot=1;
            @(negedge clk_sys);snapshot=0;
            repeat (25) @(negedge clk_sys);
        end
    endtask
    task automatic restart;
        begin
            steady=0; reset_ds=1;
            repeat (12) @(negedge clk_audio);
            if ({out_l,out_r}!==0 || audio_stats!==0) $fatal(1,"reset mute");
            reset_ds=0;
            repeat (12) @(negedge clk_audio);
            last=-1;
        end
    endtask
    initial begin
        restart();
        for (integer r=0; r<=1; r++) begin
            rate96=r[0]; steady=0; last=-1;
            repeat (12) @(negedge clk_audio);
            if (out_l!==0 || out_r!==0) $fatal(1,"rate switch did not mute");
            good=0; steady=1;
            repeat (320) send(2048,9000,-4001);
            if (good<(r ? 800 : 400)) $fatal(1,"too few outputs %d",good);
            if (min_level<37 || max_level>43) $fatal(1,"queue drift");
            $display("PASS FIR %0d kHz, %0d coherent stereo pairs, queue %0d..%0d",r?96:48,good,min_level,max_level);
            steady=0;
        end
        // Force a missing source, re-prime on silence, then a faster source.
        repeat (22000) @(negedge clk_audio);
        if (!dut.fir.underrun_fault || out_l!==0 || out_r!==0 || dut.under_count!=1)
            $fatal(1,"starvation did not mute");
        repeat (80) send(2048,0,0);
        if (!dut.fir.primed || {out_l,out_r}!==0) $fatal(1,"stale history after re-prime");
        repeat (200) send(120,2000,1000);
        if (!dut.fir.overflow_fault || dut.over_count!=8'h99 || dut.level>64) $fatal(1,"overflow accounting");
        restart();
        rate96=0;
        repeat (12) @(negedge clk_audio);
        for (integer n=0;n<150;n++) send(2048,n[1]?16'h7fff:16'h8000,0);
        snd_late=7; snd_wait_max=16*26;
        snap();snap();
        if (audio_stats[63:48]!==16'h2607 || audio_stats[47:40]!==8'h63 ||
            audio_stats[39:32]!==8'h99 || audio_stats[31:24]===0 ||
            audio_stats[23:8]!==0 || audio_stats[7:0]<8'h38 || audio_stats[7:0]>8'h42)
            $fatal(1,"snapshot %h",audio_stats);
        $display("PASS audio diagnostics %h, mute, re-prime, overflow, saturation, rails and FIR clips",audio_stats);
        restart();
        $finish;
    end
    initial begin #60000000; $fatal(1,"timeout"); end
endmodule
`default_nettype wire
