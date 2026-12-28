// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_video;
    reg clk_sys = 0, reset_ds = 1;
    always #5 clk_sys = !clk_sys;
    reg px_valid = 0, px_eng = 0, line_start = 0, disp_swap = 0;
    reg [17:0] px_rgb = 0;
    reg [7:0] px_x = 0, px_line = 0, pen_x = 75, pen_y = 140;
    reg [8:0] vcount = 0;
    reg [1:0] layout_sel = 0;
    reg [1:0] fps_mode = 0;
    reg [23:0] fps_counts = 24'h013060;
    reg [63:0] audio_stats = 64'h1032547698012345;
    reg cursor = 0, pen = 0;
    wire [23:0] rgb;
    wire hs, vs, de, ce, single_screen;
    guardian_video dut (.*);

    // Native CRT output doubles X, with one output row per DS row.
    // Keep the analog view on Touch even when digital changes layout.
    wire [23:0] crt_rgb;
    wire crt_ce, crt_de;
    guardian_video #(.CRT(1)) analog (
        .layout_sel(2'd2), .rgb(crt_rgb), .ce(crt_ce), .de(crt_de),
        .hs(), .vs(), .single_screen(), .*);
    integer crt_white=0, crt_red=0, crt_black=0;
    integer strip_pixels=0, strip_x, strip_y;
    reg [14:0] strip_glyph;
    reg strip_dot, check_dot, want_de, want_hs, want_vs;
    // Validate native timing and all six lines above the game. The top
    // five rows are glyphs, the last is a black separator. A new FPS
    // sample mid-strip must not affect any digit until the next frame.
    always @(posedge clk_sys) if (analog.pixel_edge && analog.synced) begin
        strip_x=analog.x/2;
        strip_y=analog.y-257;
        want_de=analog.x<512 && (analog.y<192 || (fps_mode!=0 && strip_y>=0));
        want_hs=analog.x>=544 && analog.x<608;
        want_vs=analog.y>=220 && analog.y<223;
        check_dot=0;
        if (strip_y>=0 && analog.x<512 && fps_mode!=0) begin
            strip_pixels++;
            check_dot=1;
            strip_glyph=0;
            if (fps_mode==3) begin
                case (strip_x/4)
                    0: strip_glyph=15'b111_101_101_111_001; // Q
                    1: strip_glyph=15'b101_101_111_001_001; // 4
                    2: strip_glyph=15'b111_100_111_001_111; // 5
                    default: check_dot=strip_x>=128;
                endcase
            end else begin
                case (strip_x/4)
                    2:  strip_glyph=15'b101_111_111_101_101; // M
                    7:  strip_glyph=15'b111_100_111_101_111; // 6
                    8,17: strip_glyph=15'b111_101_101_101_111; // 0
                    16: strip_glyph=15'b111_001_111_001_111; // 3
                    19: if (fps_mode==2) strip_glyph=15'b111_001_111_001_111; // 3
                    23: if (fps_mode==2) strip_glyph=15'b010_110_010_010_111; // 1
                    default: check_dot=strip_x>=(fps_mode==1 ? 72 : 96);
                endcase
            end
            strip_dot=strip_y<5 && strip_x%4<3 && strip_glyph[14-3*strip_y-strip_x%4];
            if (strip_y==5) check_dot=1;
        end
        @(negedge clk_sys);
        if (!crt_ce || crt_de!==want_de || analog.hs!==want_hs || analog.vs!==want_vs)
            $fatal(1,"bad native CRT timing %0d,%0d",strip_x,strip_y+257);
        if (check_dot && crt_rgb!=={24{strip_dot}})
            $fatal(1,"native strip mode=%0d x=%0d y=%0d rgb=%h wanted bit=%b",fps_mode,strip_x,strip_y,crt_rgb,strip_dot);
    end
    integer cx, cy;
    reg [23:0] crt_want;
    always @(posedge clk_sys) if (analog.pixel_edge && analog.synced && cursor &&
                                analog.x < 512 && analog.y < 192) begin
        cx = analog.x / 2 - 75;
        cy = analog.y - 140;
        if (cx < 0) cx = -cx;
        if (cy < 0) cy = -cy;
        if ((cx <= 1 && cy <= 5) || (cy <= 1 && cx <= 5)) begin
            if ((cx==0 || cy==0) && cx+cy<5) begin
                crt_want = pen ? 24'hff0000 : 24'hffffff;
                if (pen) crt_red++; else crt_white++;
            end else begin
                crt_want = 0;
                crt_black++;
            end
            @(negedge clk_sys);
            if (!crt_ce || !crt_de || crt_rgb !== crt_want)
                $fatal(1,"CRT cursor at offset %0d,%0d got %h wanted %h",cx,cy,crt_rgb,crt_want);
        end
    end

    // A pattern for each engine with independent red, green and blue
    // ramps. Include high coordinate bits and frame number to expose
    // swapped lines, horizontal repeats and stale circular RAM contents.
    function automatic [17:0] ramp(input integer frame, row, col, input bit eng);
        reg [5:0] r, g, b;
        begin
            r = col + frame * 11;
            g = row + (col >> 6) * 9 + eng * 17;
            b = (row >> 6) * 5 + (col >> 2) + eng * 32;
            ramp = {b,g,r};
        end
    endfunction
    function automatic [7:0] expand6(input [5:0] v);
        expand6 = v * 4 + v / 16;
    endfunction
    function automatic [23:0] expected(input integer mode, x, y);
        integer sx, sy, dx, dy;
        bit touch, top_is_a, eng;
        reg [17:0] raw;
        begin
            sy = y/2;
            case (mode)
                0: begin sx = x%256; touch = x >= 256; end
                1: begin sx = x/2;   touch = 0; end
                2: begin sx = x/2;   touch = 1; end
                3: begin sx = x%256; touch = x < 256; end
            endcase
            top_is_a = (mode + sy) % 2;
            eng = touch ? top_is_a : !top_is_a;
            raw = ramp(mode, sy, sx, eng);
            expected = {expand6(raw[5:0]), expand6(raw[11:6]), expand6(raw[17:12])};
            dx = sx - 75;
            dy = sy - 140;
            if (dx < 0) dx = -dx;
            if (dy < 0) dy = -dy;
            if (mode >= 2 && touch && ((dx < 2 && dy < 6) || (dy < 2 && dx < 6)))
                expected = ((dx == 0 || dy == 0) && dx + dy < 5)
                    ? (mode == 3 ? 24'hff0000 : 24'hffffff) : 24'd0;
        end
    endfunction

    // The first pixel of a DS line chooses its POWCNT1 swap for both
    // engines. Change it part way through that line; a layout change
    // part way through the frame should take effect only on the next one.
    initial begin
        repeat (17) @(negedge clk_sys);
        reset_ds = 0;
        for (integer f = 0; f < 5; f++) begin
            for (integer y = 0; y < 263; y++) begin
                vcount = y;
                line_start = 1;
                if (!y) layout_sel = f;
                if (y == 3) begin
                    cursor = f >= 2; pen = f == 3;
                    fps_mode=f[1:0]; fps_counts=24'h013060;
                end
                if (y == 261) fps_counts=24'h998877;
                if (y == 36) layout_sel = f + 1;
                @(negedge clk_sys);
                line_start = 0;
                if (y < 192) begin
                    px_line = y;
                    disp_swap = (y + f) % 2;
                    px_valid = 1;
                    for (integer i = 0; i < 512; i++) begin
                        if (i == 71) disp_swap = !disp_swap;
                        px_eng = i[8] ^ y[0];
                        px_x = i;
                        px_rgb = ramp(f, y, i%256, px_eng);
                        @(negedge clk_sys);
                    end
                    px_valid = 0;
                    repeat (4260-513) @(negedge clk_sys);
                end else repeat (4260-1) @(negedge clk_sys);
            end
        end
        $fatal(1, "video timeout");
    end

    task automatic hold_cycle;
        reg [26:0] held;
        begin
            held = {hs,vs,de,rgb};
            @(negedge clk_sys);
            if (ce !== 0 || held !== {hs,vs,de,rgb})
                $fatal(1, "CE or data changed between pixels at %t", $time);
        end
    endtask
    integer active = 0;
    reg [23:0] want;
    initial begin
        // Begin immediately after line 3 has synchronized the scanout.
        wait (line_start && vcount == 3);
        @(negedge clk_sys);
        for (integer f = 0; f < 4; f++) begin
            for (integer y = 0; y < 526; y++) begin
                for (integer x = 0; x < 710; x++) begin
                    hold_cycle();
                    hold_cycle();
                    @(negedge clk_sys);
                    if (ce !== 1 || hs !== (x >= 544 && x < 608) ||
                        vs !== (y >= 440 && y < 444) || de !== (x < 512 && y < 384))
                        $fatal(1, "timing layout %0d at %0d,%0d CE/HS/VS/DE=%b%b%b%b", f,x,y,ce,hs,vs,de);
                    if (de) begin
                        active++;
                        if (single_screen !== (f == 1 || f == 2))
                            $fatal(1, "aspect flag changed during layout %0d", f);
                        want = expected(f,x,y);
                    end else want = 0;
                    if (rgb !== want)
                        $fatal(1, "layout %0d at %0d,%0d got %h expected %h", f,x,y,rgb,want);
                end
            end
        end
        if (crt_white != 34 || crt_red != 34 || crt_black != 160)
            $fatal(1,"CRT crosshair coverage white=%0d red=%0d outline=%0d",crt_white,crt_red,crt_black);
        if (strip_pixels!=3*512*6) $fatal(1,"wrong number of native strip pixels %0d",strip_pixels);
        $display("PASS native CRT strip simple, detailed, audio, off, stable digits and unchanged sync");
        $display("PASS native CRT cursor, two horizontal copies of 17 white or red pixels and 40 black outline pixels");
        $display("PASS video: four layouts, %0d active pixels, swap, white hover, red press, black outline, RGB666, 2130 clocks/line, 1120380 clocks/frame", active);
        $finish;
    end
endmodule
`default_nettype wire
