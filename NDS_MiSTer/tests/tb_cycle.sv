// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_cycle;
    reg clk_sys=0, reset_ds=1, cycle_layout=0, direct_video=0;
    always #5 clk_sys = !clk_sys;
    reg [127:0] status=0;
    wire [127:0] cycle_status;
    guardian_cycle dut (.*);
    reg [127:0] pending;
    task automatic select_mode(input [2:0] mode, input bit order);
        begin
            status[10:8]=mode;
            status[14]=order;
            repeat (3) @(negedge clk_sys);
        end
    endtask
    // hps_io samples on the rising edge of cycle_layout. Main may update
    // unrelated fields and does not send the new status back immediately.
    task automatic press(input [2:0] mode, input bit order, input integer delay_clocks);
        reg [127:0] expected;
        begin
            expected=status;
            expected[10:8]=mode;
            expected[14]=order;
            cycle_layout=1;
            @(posedge clk_sys);
            pending=cycle_status;
            if (pending!==expected)
                $fatal(1,"layout press from %h: got %h expected %h",status,pending,expected);
            @(negedge clk_sys);
            cycle_layout=0;
            if (delay_clocks>=0) begin
                repeat (delay_clocks) @(negedge clk_sys);
                status=pending;
                @(negedge clk_sys);
            end
        end
    endtask
    task automatic crt_press(input bit next_analog, input bit echo);
        reg [127:0] expected;
        begin
            expected=status;
            expected[11]=next_analog;
            cycle_layout=1;
            @(posedge clk_sys);
            pending=cycle_status;
            if (pending!==expected)
                $fatal(1,"CRT press changed wrong field from %h: got %h expected %h",status,pending,expected);
            @(negedge clk_sys);
            cycle_layout=0;
            repeat (3) @(negedge clk_sys);
            if (echo) status=pending;
            @(negedge clk_sys);
        end
    endtask
    integer i;
    initial begin
        repeat (3) @(negedge clk_sys);
        for (i=0;i<16;i=i+1) begin
            status={$urandom,$urandom,$urandom,$urandom};
            status[11]=i[1]; // independent analog screen
            select_mode(0,i[0]);
            reset_ds=0;
            press(0,!i[0],i);
            status[17]=!status[17]; // unrelated OSD changes keep second stop
            press(1,i[0],10);
            press(1,!i[0],4);
            press(2,!i[0],1);
            press(2,i[0],3);
            press(3,i[0],0);
            press(4,i[0],6);
            press(5,i[0],0);
            press(5,!i[0],i);
            press(0,i[0],3);
            // Simultaneous order and layout edits, then order alone.
            press(0,!i[0],1);
            select_mode(5,i[0]);
            press(5,!i[0],2);
            select_mode(5,i[0]);
            press(5,!i[0],2);
            press(0,i[0],0);
            // Two requests before Main polls should keep both presses.
            press(0,!i[0],-1);
            press(1,i[0],4);
            select_mode(5,i[0]);
            press(5,!i[0],1);
            reset_ds=1;
            repeat (3) @(negedge clk_sys);
            reset_ds=0;
            press(5,i[0],1);
            select_mode(7,i[0]);
            press(0,i[0],3);
            // Direct Video scaler still uses all ten digital stops.
            direct_video=1;
            status[26]=1;
            press(0,!i[0],2);
            status[26]=0;
            crt_press(!i[1],1);
            crt_press(i[1],0);
            crt_press(!i[1],1);
            // A pending analog press must survive a second press after
            // selecting the scaler. Simulate a new setting before Main
            // has echoed the pending panel switch.
            crt_press(i[1],0);
            status[26]=1;
            cycle_layout=1;
            @(posedge clk_sys);
            pending=cycle_status;
            if ({pending[14],pending[11],pending[10:8]} !== {i[0],i[1],3'd1})
                $fatal(1,"CRT press lost or disturbed digital pair at transition");
            @(negedge clk_sys);
            cycle_layout=0; status=pending;
            repeat(2) @(negedge clk_sys);
            direct_video=0;
            reset_ds=1;
        end
        $display("PASS Direct Video CRT toggles only Analog Screen, delayed echo and scaler return");
        $display("PASS ten layout stops, both initial screen orders, Main echo delays, manual overrides, reset and unrelated status bits");
        $finish;
    end
endmodule
`default_nettype wire
