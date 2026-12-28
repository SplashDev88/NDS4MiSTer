// SPDX-License-Identifier: GPL-3.0-or-later
// Compare both TATE directions to a complete upright scanout. The 12-pixel
// status strip, both panels and their 8- or 48-pixel gap rotate together.
`timescale 1ns/1ps
`default_nettype none
module tb_tate;
    localparam integer W=256, MAX_H=444, WINDOW=96;
    localparam [23:0] RATES=24'h030613;
    localparam [63:0] AUDIO=64'h1032547698012345;
    reg clk_sys=0, reset_ds=1, line_start=0;
    always #5 clk_sys=!clk_sys;
    reg [1:0] rotation=0, fps_sel=0;
    reg [2:0] gap_sel=0;
    integer gap, height;
    reg px_valid=0, px_eng=0, scene_3d=0;
    reg [17:0] px_rgb=0;
    reg [63:0] audio_stats=AUDIO;
    wire [11:0] logical_w,logical_h;
    wire [9:0] hud_x,hud_y;
    wire [1:0] fps_mode;
    wire [23:0] rgb_in,rgb_out,rgb,fps_counts;
    wire frame_swap, rd_screen, de, ce;

    // Solid red and blue make an overwritten panel edge unambiguous.
    guardian_display video (
        .clk_sys,.reset_ds,.line_start,.frame_ready(1'b1),.vcount(9'd200),
        .layout_sel(3'd0),.rotation,.gap_sel,.fps_sel,
        .swap(1'b0),.peek(1'b0),.full_screen(1'b0),.pen(1'b0),.cursor(1'b0),
        .pen_x(8'd0),.pen_y(8'd0),.hdmi_w(12'd1920),.hdmi_h(12'd1080),
        .logical_w,.logical_h,.frame_swap,.rd_screen,
        .rd_rgb(rd_screen ? 18'h3f000 : 18'h0003f),
        .hud_x,.hud_y,.fps_mode,.de,.ce,.rgb_in,.rgb_out,.rgb);
    guardian_overlay #(.CLK_HZ(WINDOW)) overlay (
        .clk_sys,.reset_ds,.line_start,.frame_swap,.scene_3d,
        .px_valid,.px_eng,.disp_swap(1'b1),.px_rgb,
        .px_x(8'd255),.px_line(8'd191),.vcount(9'd200),
        .fps_mode,.audio_stats,.x(hud_x),.y(hud_y),.rgb_in,.rgb_out,.fps_counts);

    // Position the counters at blanking events and leave the real
    // configure and snapshot logic in control of their respective latches.
    task automatic blank_line(input integer row);
        begin
            video.x=0; video.column=0; video.y=row; video.phase=0;
            repeat (2) @(negedge clk_sys);
        end
    endtask
    task automatic configure(input integer mode, turn);
        begin
            reset_ds=1; fps_sel=mode; rotation=turn; audio_stats=AUDIO;
            blank_line(523);
            reset_ds=0;
            if (fps_mode!=mode || logical_w!=(turn ? height : W) || logical_h!=(turn ? W : height))
                $fatal(1,"Unexpected canvas %dx%d, mode %d turn %d",logical_w,logical_h,mode,turn);
            if (mode!=3) begin
                // One reference picture followed by 13 main changes, six
                // touch changes and three 3D submissions in one window.
                for (integer i=0; i<=13; i=i+1) begin
                    px_valid=1; px_eng=0; px_rgb=i;
                    scene_3d=i>=1 && i<=3;
                    @(negedge clk_sys);
                    px_eng=1; px_rgb=i/2; scene_3d=0;
                    @(negedge clk_sys);
                    px_valid=0; line_start=1;
                    @(negedge clk_sys); line_start=0;
                end
                repeat (WINDOW-13*3) @(negedge clk_sys);
                if (fps_counts!==RATES) $fatal(1,"Unexpected frame rates %h",fps_counts);
            end
            blank_line(445);
            // The counters expire again while text is being scanned.
            // Changing the audio numbers must likewise wait for a new frame.
            audio_stats=64'h0000000000000000;
        end
    endtask

    reg [23:0] upright [0:W*MAX_H-1];
    integer pixels=0;
    task automatic scan(input integer mode, turn);
        integer u,v,ink;
        reg [23:0] expected;
        begin
            configure(mode,turn);
            ink=0;
            for (integer j=0; j<logical_h; j=j+1) begin
                // Skip horizontal blanking only.
                video.column=0; video.x=0; video.y=j;
                for (integer i=0; i<logical_w; i=i+1) begin
                    repeat (2) @(negedge clk_sys);
                    if (!de || !ce || ^rgb===1'bx) $fatal(1,"Missing active pixel %d,%d",i,j);
                    case (turn)
                        1: begin u=W-1-j; v=i; end
                        2: begin u=j; v=height-1-i; end
                        default: begin u=i; v=j; end
                    endcase
                    if (turn==0) begin
                        upright[v*W+u]=rgb;
                        if (v<12) begin
                            if (rgb!=0 && rgb!=24'hffffff) $fatal(1,"Non-monochrome status strip");
                            if (rgb!=0) ink=ink+1;
                        end else begin
                            expected=v<204 ? 24'hff0000 : v<204+gap ? 24'd0 : 24'h0000ff;
                            if (rgb!==expected) $fatal(1,"Unexpected panel pixel %d,%d",u,v);
                        end
                    end else if (rgb!==upright[v*W+u])
                        $fatal(1,"Mode %d turn %d output %d,%d maps to %d,%d expected %h got %h",
                               mode,turn,i,j,u,v,upright[v*W+u],rgb);
                    pixels=pixels+1;
                end
            end
            if (!turn) begin
                if (ink<100) $fatal(1,"Missing upright glyphs in mode %d",mode);
                // Spot-check the first row of asymmetric digits. An expired
                // counter, a blank glyph or a new audio sample must not match.
                if (mode==3) begin
                    if ({upright[4][0],upright[5][0],upright[6][0]}!==3'b101)
                        $fatal(1,"Expected captured queue depth 45");
                end else begin
                    if ({upright[28][0],upright[29][0],upright[30][0]}!==3'b010 ||
                        upright[32]==0 || upright[68]==0)
                        $fatal(1,"Expected captured main 13, touch 6");
                    if ((upright[92]!=0)!=(mode==2)) $fatal(1,"Unexpected 3D field visibility");
                end
            end
        end
    endtask
    initial begin
        repeat (3) @(negedge clk_sys);
        for (integer wide=0; wide<=1; wide=wide+1) begin
            gap_sel=wide ? 4 : 0;
            gap=wide ? 48 : 8;
            height=12+2*192+gap;
            for (integer m=1; m<=3; m=m+1)
                for (integer r=0; r<=2; r=r+1) scan(m,r);
        end
        $display("PASS TATE simple, detailed and audio strips, 8 and 48 pixel gaps, upright, CCW and CW, %0d pixels",pixels);
        $finish;
    end
endmodule
`default_nettype wire
