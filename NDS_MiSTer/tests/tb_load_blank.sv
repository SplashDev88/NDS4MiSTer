// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_load_blank;
    reg clk_hdmi=0, vs=0, loading_async=1, linux_fb_async=0;
    reg [23:0] rgb_in=24'hff8040;
    wire [23:0] rgb_out;
    guardian_load_blank dut (.*);
    always #5 clk_hdmi = !clk_hdmi;

    task automatic step(input bit v, input bit blank);
        begin
            vs=v;
            rgb_in={rgb_in[22:0],rgb_in[23]^rgb_in[22]^rgb_in[17]^rgb_in[0]};
            @(negedge clk_hdmi);
            if (rgb_out !== (blank ? 24'b0 : rgb_in))
                $fatal(1,"video mismatch rgb=%h expected blank=%b got %h",rgb_in,blank,rgb_out);
        end
    endtask
    initial begin
        repeat (16) step(0,1);
        step(1,1);
        // Linux's framebuffer may still be active when the DS is held.
        #2 linux_fb_async=1;
        step(0,1);
        repeat (1000) step(0,0);
        #3 linux_fb_async=0;
        step(0,0);
        // Simulate arbitrary nonblack output, including the edge and border.
        repeat (1920*1080) step(0,1);
        step(1,1);
        #4 loading_async=0;
        // The game became ready inside vsync. Keep blank until next edge.
        repeat (7) step(1,1);
        repeat (1920) step(0,1);
        step(1,0);
        repeat (1920*3) step(0,0);
        #2 loading_async=1;
        repeat (2) step(0,0);
        repeat (1920) step(0,1);
        step(1,1);
        #3 loading_async=0;
        repeat (4) step(0,1);
        step(1,0);
        repeat (1920) step(0,0);
        $display("PASS scaler blank, changing RGB, Linux framebuffer, load gating and vsync release");
        $finish;
    end
endmodule
`default_nettype wire
