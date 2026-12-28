// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none

// A new FPGA configuration is the only way to re-arm the menu request.
// Give each test its own instance, without forcing any internal state.
module tb_startup;
    reg clk_sys=0;
    always #5 clk_sys = !clk_sys;
    wire [10:0] done;
    for (genvar i=0; i<11; i=i+1) begin : scenarios
        startup_case #(.ID(i)) test (.clk_sys, .done(done[i]));
    end
    initial begin
        repeat (256) @(negedge clk_sys);
        if (!(&done)) $fatal(1,"Startup test stalled, done=%b",done);
        $display("PASS startup OSD: host reset and polling, early/late echo, timeout, busy, manual menu, launch cancellation and no re-arm");
        $finish;
    end
endmodule

module startup_case #(parameter integer ID=0) (input wire clk_sys, output reg done=0);
    localparam BITS=3, TICK=1<<BITS, LIMIT=8*TICK;
    reg rst_sys=1, host_reset=0, status_poll=0, busy=0, launching=0;
    reg osd_open=0, menu_button=0;
    wire press;
    guardian_startup #(.TICK_BITS(BITS)) dut (.*);

    task automatic step(input bit want);
        @(negedge clk_sys);
        if (press !== want)
            $fatal(1,"Startup case %0d at %0t: press=%b expected=%b",ID,$time,press,want);
    endtask

    task automatic poll(input bit want);
        status_poll=1;
        step(want);
        status_poll=0;
    endtask

    initial begin
        // Real FPGA initialization must take priority over stale input.
        launching=1;
        step(0);
        launching=0;
        rst_sys=0;
        // Ignore polls before Main asserts and then releases initial reset.
        poll(0);
        host_reset=1;
        step(0);
        poll(0);
        host_reset=0;
        repeat (3) step(0);

        case (ID)
            0: begin
                // Main echoes the virtual button until it sees the release.
                poll(1);
                menu_button=1;
                repeat (TICK) step(1);
                step(0);
                step(0);
                menu_button=0;
            end
            1: begin
                // A slow host must see the press even past its minimum width.
                poll(1);
                repeat (2*TICK) poll(1);
                menu_button=1; step(1);
                menu_button=0; step(0);
            end
            2: begin
                // Lost echo must time out before Main treats it as a hold.
                poll(1);
                repeat (LIMIT-1) step(1);
                step(0);
            end
            3: begin
                busy=1;
                repeat (LIMIT) poll(0);
                busy=0;
                repeat (3) step(0);
                poll(1);
                menu_button=1; step(1);
                menu_button=0;
                repeat (TICK-1) step(1);
                step(0);
            end
            4: begin osd_open=1; poll(0); osd_open=0; end
            5: begin menu_button=1; poll(0); menu_button=0; end
            6: begin launching=1; poll(0); launching=0; end
            7: begin poll(1); launching=1; step(0); launching=0; end
            8: begin poll(1); busy=1; step(0); busy=0; end
            9: begin poll(1); host_reset=1; step(0); host_reset=0; end
            10: begin host_reset=1; poll(0); host_reset=0; end
        endcase

        // No repeats, including after closing the menu or resetting the DS.
        poll(0);
        osd_open=1; poll(0);
        osd_open=0; poll(0);
        host_reset=1; poll(0);
        host_reset=0;
        repeat (LIMIT+1) poll(0);
        done=1;
    end
endmodule
`default_nettype wire
