// SPDX-License-Identifier: GPL-3.0-or-later
// Countdown is one tick away from overflowing on both CPUs when the
// system tick pauses. The shared scan engine must not fabricate a wake IRQ.
`timescale 1ns/1ps
`default_nettype none
module tb_sleep_timers;
    reg clk=0,rst=1,tick=0,acc=0;
    reg [9:0] dv=0;
    reg [2:0] acc_i=0;
    reg [31:0] wdata=0;
    wire [31:0] rdata;
    wire [7:0] irq;
    sys_timers dut(.we(acc),.be(4'hf),.*);
    always #5 clk=!clk;
    always @(posedge clk) if (tick) dv<=dv+1'b1;
    task automatic step(input pulse, input [7:0] expected);
        tick=pulse;
        @(negedge clk);
        if (irq!==expected) $fatal(1,"dv=%d tick=%b expected IRQ %h got %h",dv,tick,expected,irq);
    endtask
    task automatic configure(input [2:0] id,input [31:0] value);
        acc=1;
        acc_i=id;
        wdata=value;
        step(0,0);
        acc=0;
    endtask
    initial begin
        // Model the Cyclone V power-up value of the free-running scanner.
        dut.slot=0;
        repeat (18) @(negedge clk);
        rst=0;
        repeat (3) step(0,0);
        configure(0,32'h00c0fff0);
        configure(1,32'h00c4ffff);
        configure(4,32'h00c0fff0);
        configure(5,32'h00c4ffff);
        for (int n=0;n<32;n++) begin
            repeat (15) begin
                step(0,0);
                step(1,0);
            end
            repeat (49+n) step(0,0);
            step(1,8'h33);
        end
        $display("PASS 32 timer pauses with both ARM7/ARM9 overflow and cascaded IRQs on resume");
        $finish;
    end
endmodule
`default_nettype wire
