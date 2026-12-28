// SPDX-License-Identifier: GPL-3.0-or-later
// Keep the scaler's image rectangle constant through cartridge transfers.
// The default two-screen raster is 256 x 392, including the 8-pixel gap.
`timescale 1ns/1ps
`default_nettype none
module tb_display_fit;
    reg clk_sys=0, reset_ds=1;
    reg [2:0] gap_sel=0;
    reg [11:0] hdmi_w=1920, hdmi_h=1080;
    wire [12:0] arx,ary;
    wire [23:0] rgb;
    wire fetch, hs,vs,de,ce;
    always #5 clk_sys=!clk_sys;
    // Simulate stale color data at the final display input throughout reset.
    guardian_display dut (
        .clk_sys, .reset_ds, .frame_ready(1'b0), .line_start(1'b0), .vcount(9'd0),
        .layout_sel(3'd0), .rotation(2'd0), .gap_sel, .fps_sel(2'd0),
        .swap(1'b0), .peek(1'b0), .full_screen(1'b0), .pen(1'b0), .cursor(1'b0),
        .pen_x(8'd0), .pen_y(8'd0), .hdmi_w, .hdmi_h, .arx, .ary,
        .fetch, .rd_rgb(18'h3ffff), .rgb_out(24'hdefabc), .rgb, .hs,.vs,.de,.ce
    );

    function automatic [25:0] fit(input integer zoom);
        reg [12:0] w,h,rows;
        begin
            rows=gap_sel==4 ? 432 : 392;
            w=zoom==0 ? 256 : 4096+zoom*256;
            h=zoom==0 ? rows : 4096+zoom*rows;
            fit={w,h};
        end
    endfunction

    // Check each clock, including the half pixel between scaler enables.
    // A hotplug during active video must publish just the new final pair.
    task automatic resize(input integer w,h,zoom);
        reg [25:0] previous, target;
        integer changes;
        begin
            previous={arx,ary}; target=fit(zoom);
            hdmi_w=w; hdmi_h=h; changes=0;
            repeat (64) begin
                @(negedge clk_sys);
                if ({arx,ary} !== previous)
                    $fatal(1,"rectangle changed in active video at %0dx%0d",w,h);
            end
            // Keep all the blanking rows where previous versions searched.
            dut.phase=0; dut.column=0; dut.x=0; dut.y=499;
            repeat (27*2130) begin
                @(negedge clk_sys);
                if ({arx,ary} !== previous) begin
                    changes=changes+1;
                    if ({arx,ary} !== target || changes>1)
                        $fatal(1,"intermediate zoom at %0dx%0d: %h %h",w,h,arx,ary);
                    previous=target;
                end
            end
            if ({arx,ary} !== target || dut.y!==0)
                $fatal(1,"wrong final fit at %0dx%0d: %h %h",w,h,arx,ary);
        end
    endtask

    initial begin
        // Start at configuration of the preceding frame to allow startup.
        #1; dut.y=523;
        repeat (3*2130) @(negedge clk_sys);
        if ({arx,ary} !== fit(2)) $fatal(1,"1080p did not settle to 512x784");
        // Full unshortened 1080p loader frame including its final active row.
        for (int row=0; row<526; row=row+1)
            for (int col=0; col<1065; col=col+1)
                for (int half=0; half<2; half=half+1) begin
                    @(negedge clk_sys);
                    if ({arx,ary} !== fit(2))
                        $fatal(1,"unstable fit during ROM load at %0d,%0d: %h %h",col,row,arx,ary);
                    if (fetch!==0 || rgb!==0 || ce!==half[0])
                        $fatal(1,"loader output at %0d,%0d: fetch=%b rgb=%h ce=%b",col,row,fetch,rgb,ce);
                    if (half && (de!==(col<256 && row<392) || hs!==(col>=862 && col<941) ||
                                 vs!==(row>=460 && row<464)))
                        $fatal(1,"raster changed at %0d,%0d",col,row);
                end
        resize(3840,2160,5);
        resize(1280,720,1);
        resize(160,100,0);
        resize(4095,4095,10);
        resize(1920,1080,2);
        // Change only the gap and verify the scaler updates in blanking.
        gap_sel=4; resize(1920,1080,2);
        resize(1280,720,1);
        gap_sel=0; resize(1920,1080,2);
        reset_ds=0;
        repeat (2) @(negedge clk_sys);
        if (!ce || !de || rgb!==24'hdefabc) $fatal(1,"display failed to resume");
        $display("PASS display fit: black 1080p loader raster, stable zoom, 8 and 48 pixel gaps and resume");
        $finish;
    end
endmodule
`default_nettype wire
