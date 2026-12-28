// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_autosave;
    localparam integer QUIET_BITS = 4;
    localparam integer QUIET_CLOCKS = (1 << QUIET_BITS) - 1;
    reg clk_sys = 0;
    always #5 clk_sys = !clk_sys;

    // Exercise each condition individually, including a clean cartridge.
    reg [6:0] inhibit = 7'b0000001;
    wire flush;
    guardian_autosave #(.QUIET_BITS(QUIET_BITS)) dut (
        .clk_sys, .reset_ds(inhibit[0]), .dirty(!inhibit[1]),
        .sv_wr(inhibit[2]), .busy(inhibit[3]), .state_busy(inhibit[4]),
        .fw_boot(inhibit[5]), .save_fault(inhibit[6]), .flush);

    task automatic quiet_interval;
        inhibit = 0;
        repeat (QUIET_CLOCKS-1) begin
            @(negedge clk_sys);
            if (flush !== 1'b0) $fatal(1,"Automatic save fired early");
        end
        @(negedge clk_sys);
        if (flush !== 1'b1) $fatal(1,"Automatic save missed its deadline");
    endtask

    initial begin
        repeat (2) @(negedge clk_sys);
        for (integer i=0; i<7; i=i+1) begin
            quiet_interval();
            inhibit = 7'b1 << i;
            #1;
            if (flush !== 1'b0) $fatal(1,"Inhibit %0d failed at the deadline", i);
            repeat (2*QUIET_CLOCKS) begin
                @(negedge clk_sys);
                if (flush !== 1'b0) $fatal(1,"Save while inhibited by %0d", i);
            end
            // A single blocked clock just before expiry must restart the timer.
            inhibit = 0;
            repeat (QUIET_CLOCKS-1) @(negedge clk_sys);
            inhibit = 7'b1 << i;
            @(negedge clk_sys);
            if (flush !== 1'b0) $fatal(1,"Inhibit %0d failed to restart timer", i);
        end
        quiet_interval();
        $display("PASS cartridge autosave idle deadline, immediate suppression and restart for all seven conditions");
        $finish;
    end
endmodule
`default_nettype wire
