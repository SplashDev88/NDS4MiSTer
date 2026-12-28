// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_overlay;
    reg clk_sys = 0, reset_ds = 1;
    always #5 clk_sys = !clk_sys;
    reg px_valid = 0, px_eng = 0, disp_swap = 0, scene_3d = 0, line_start = 0;
    reg [17:0] px_rgb = 0;
    reg [7:0] px_x = 0, px_line = 0;
    reg [8:0] vcount = 0;
    reg [1:0] fps_mode = 0;
    reg frame_swap = 0;
    reg [9:0] x = 0, y = 0;
    reg [23:0] rgb_in = 24'h123456;
    wire [23:0] rgb_out;
    wire [23:0] fps_counts;
    reg [63:0] audio_stats = 64'h1032547698012345;
    localparam integer CLK_HZ = 1200;
    guardian_overlay #(.CLK_HZ(CLK_HZ)) dut (.*);
    integer ticks=0, deadline;
    always @(posedge clk_sys) ticks=ticks+1;
    task automatic end_window(input bit final_scene);
        reg [23:0] before_tick;
        begin
            before_tick=fps_counts;
            while (ticks < deadline-1) @(negedge clk_sys);
            if (ticks!=deadline-1 || fps_counts!==before_tick)
                $fatal(1,"incorrect measurement duration ticks=%0d deadline=%0d",ticks,deadline);
            scene_3d=final_scene;
            @(negedge clk_sys);
            scene_3d=0;
            deadline=deadline+CLK_HZ;
        end
    endtask

    // Use both ends of each picture. Alternate engine assignments without
    // changing the picture. Each non-static frame edits just one RGB bit.
    task automatic send_frame(input integer n, input integer scenes);
        bit swap;
        begin
            vcount = 0;
            for (integer j=0; j<2; j=j+1) begin
                swap = n[0] ^ j[0];
                for (integer e=0; e<2; e=e+1) begin
                    @(negedge clk_sys);
                    px_valid = 1;
                    px_x = j == 0 ? 0 : 255;
                    px_line = j == 0 ? 0 : 191;
                    px_eng = e[0];
                    disp_swap = e == 0 ? swap : !swap;
                    if (swap == e[0]) px_rgb = 18'h02468 ^ (j == 0 && n[1] ? 18'h20000 : 0);
                    else px_rgb = 18'h12345 ^ (j == 1 && n[0] ? 1 : 0);
                end
            end
            @(negedge clk_sys);
            px_valid = 0;
            vcount = 192;
            repeat (scenes) begin
                scene_3d = 1;
                @(negedge clk_sys);
                scene_3d = 0;
                @(negedge clk_sys);
            end
            vcount = 200;
            line_start = 1;
            @(negedge clk_sys);
            line_start = 0;
        end
    endtask
    task automatic rates(input [23:0] expected);
        if (fps_counts !== expected)
            $fatal(1, "Expected 3D, touch, main %h got %h", expected, fps_counts);
        // Only the frame boundary can change the visible digits.
        y=12;
        frame_swap=1;
        @(negedge clk_sys);
        frame_swap=0;
        @(negedge clk_sys);
    endtask
    task automatic sample(input integer sx, sy, input [23:0] expected);
        begin
            x = sx[9:0];
            y = sy[9:0];
            #1;
            if (rgb_out !== expected)
                $fatal(1, "Pixel (%0d,%0d) expected %h got %h",sx,sy,expected,rgb_out);
        end
    endtask
    task automatic glyph(input integer col, input [14:0] dots);
        for (integer row=0; row<10; row=row+1) begin
            for (integer q=0; q<3; q=q+1)
                sample(col+q,row,{24{dots[14-(row/2)*3-q]}});
            sample(col+3,row,0);
        end
    endtask

    localparam [14:0] ZERO = 15'b111101101101111, THREE = 15'b111001111001111;
    localparam [14:0] SIX = 15'b111100111101111, DASH = 15'b000000111000000;
    initial begin
        repeat (3) @(negedge clk_sys);
        reset_ds = 0;
        sample(8,0,rgb_in);
        fps_mode = 2;
        send_frame(0,1);
        deadline=ticks+CLK_HZ;
        rates(24'haaaaaa);
        glyph(28,DASH);
        glyph(32,DASH);
        for (integer f=1; f<=60; f=f+1) send_frame(f,f%2);
        if (fps_counts!==24'haaaaaa) $fatal(1,"published after 60 emulated frames");
        end_window(0);
        rates(24'h303060);
        glyph(8,15'b101111111101101);
        glyph(28,SIX);
        glyph(32,ZERO);
        glyph(64,THREE);
        glyph(68,ZERO);
        glyph(76,THREE);
        glyph(88,THREE);
        glyph(92,ZERO);
        sample(96,0,0);
        sample(8,10,0);
        sample(8,12,rgb_in);
        sample(8,390,rgb_in);

        // A slow DS still publishes in one real second. Count a 3D
        // submission on the final tick. The active strip must not tear.
        for (integer f=61; f<=76; f=f+1) send_frame(f,1);
        y=40;
        end_window(1);
        glyph(28,SIX);
        rates(24'h170816);
        glyph(28,15'b010_110_010_010_111);
        glyph(32,SIX);
        // Repainting unchanged screens, a separate burst of GX submissions,
        // then a stopped DS raster. Decay each field independently.
        repeat (60) send_frame(76,2);
        end_window(0);
        rates(24'h990000);
        glyph(28,0);
        glyph(32,ZERO);
        end_window(0);
        rates(24'h000000);
        end_window(0);
        rates(24'h00aaaa);
        end_window(0);
        rates(24'haaaaaa);
        for (integer f=1; f<=60; f=f+1) send_frame(f,f%2);
        end_window(0);
        rates(24'h303060);

        fps_mode = 1;
        send_frame(0,0);
        deadline=ticks+CLK_HZ;
        rates(24'haaaaaa);
        glyph(76,0);
        glyph(88,0);
        glyph(64,DASH);
        for (integer f=1; f<=60; f=f+1) send_frame(f,0);
        end_window(0);
        rates(24'h003060);
        glyph(28,SIX);
        glyph(64,THREE);
        glyph(76,0);
        fps_mode = 0;
        repeat (2) @(negedge clk_sys);
        rates(24'haaaaaa);
        sample(8,0,rgb_in);
        sample(67,7,rgb_in);
        fps_mode = 2;
        fps_mode = 3;
        glyph(0,15'b111_101_101_111_001);
        glyph(4,15'b101_101_111_001_001);
        glyph(8,15'b111_100_111_001_111);
        glyph(112,15'b101_101_101_111_101);
        glyph(116,15'b010_110_010_010_111);
        glyph(120,ZERO);
        sample(128,0,0);
        sample(8,12,rgb_in);
        reset_ds = 1;
        sample(8,0,rgb_in);
        $display("PASS wall-clock FPS, physical screen changes, 3D, 60/30/30, slow and stopped raster, idle, coherent glyphs and reset");
        $finish;
    end
endmodule
`default_nettype wire
