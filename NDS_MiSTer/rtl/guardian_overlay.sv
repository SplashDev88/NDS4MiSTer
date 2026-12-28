// SPDX-License-Identifier: GPL-3.0-or-later
// Frame activity in the style of NDS4MiSTer v1.1.5. Glyph shapes and spacing
// adapted from rtl/nds_nitro_video_scanout.sv. All measurements run in RTL.
// The digital caller reserves twelve rows. The CRT uses six native rows.
`default_nettype none
module guardian_overlay #(
    parameter integer CLK_HZ = 67027964 // rtl/pll.sv clk_sys
) (
    input wire clk_sys, reset_ds, frame_swap,
    input wire px_valid, px_eng, disp_swap,
    input wire [17:0] px_rgb,
    input wire [7:0] px_x, px_line,
    input wire [8:0] vcount,
    input wire line_start, scene_3d,
    input wire [1:0] fps_mode,
    input wire [63:0] audio_stats,
    input wire [9:0] x, y,
    input wire [23:0] rgb_in,
    output wire [23:0] rgb_out,
    output wire [23:0] fps_counts
);
    // Match the video line buffer's physical screen selection even if a
    // game changes POWCNT1 between drawing the two engines on one line.
    reg [7:0] last_line;
    reg last_swap;
    wire touch = px_eng == (px_line == last_line ? last_swap : disp_swap);
    wire active = fps_mode == 1 || fps_mode == 2;
    wire boundary = line_start && vcount == 200;  // after both engines drain
    reg [1:0] mode;

    // Two streaming 32-bit signatures avoid any framebuffer reads. Feed
    // all 18 RGB bits, advancing 18 steps with x^32+x^7+x^3+x^2+1. A single
    // changed pixel always changes the signature. Larger edits may collide.
    function automatic [31:0] fold(input [31:0] old, input [17:0] rgb);
        reg [31:0] high;
        begin
            high = {14'b0,old[31:14]};
            fold = {old[13:0],rgb} ^ high ^ (high<<2) ^ (high<<3) ^ (high<<7);
        end
    endfunction
    reg [31:0] picture [0:1], previous [0:1];
    reg [1:0] complete, have;
    reg started;
    wire restart = reset_ds || !active || mode != fps_mode;
    // A one-second window is independent of emulated frame cadence. Keep
    // counting through stalls and DS sleep, including a stopped raster.
    localparam integer TICK_BITS = $clog2(CLK_HZ);
    localparam [TICK_BITS-1:0] LAST_TICK = TICK_BITS'(CLK_HZ-1);
    reg [TICK_BITS-1:0] elapsed;
    wire second = elapsed == LAST_TICK;
    always @(posedge clk_sys) begin
        if (restart || !started || second) elapsed <= 0;
        else elapsed <= elapsed + 1'b1;
    end
    always @(posedge clk_sys) begin
        mode <= fps_mode;
        if (restart) begin
            last_line <= 255;
            last_swap <= 0;
            have <= 0;
            complete <= 0;
            started <= 0;
            picture[0] <= 0;
            picture[1] <= 0;
        end else if (boundary) begin
            // Establish a reference first. Never count a missing picture
            // as a new black frame.
            started <= 1;
            for (integer i=0; i<2; i=i+1) begin
                if (complete[i]) previous[i] <= picture[i];
                picture[i] <= 0;
            end
            have <= have | complete;
            complete <= 0;
        end else if (px_valid) begin
            if (px_line != last_line) last_swap <= disp_swap;
            last_line <= px_line;
            picture[touch] <= fold(picture[touch],px_rgb);
            if (px_line == 191 && px_x == 255) complete[touch] <= 1;
        end
    end

    // BCD counts avoid dividers. Include any events coinciding with the
    // final tick. Show -- at startup and after three idle windows.
    function automatic [7:0] inc(input [7:0] n);
        if (n == 8'h99) inc = n;
        else if (n[3:0] == 9) inc = {n[7:4]+1'b1,4'd0};
        else inc = n + 1'b1;
    endfunction
    wire [2:0] activity;
    assign activity[2] = scene_3d;
    genvar i;
    generate for (i=0; i<2; i=i+1) begin: panel
        assign activity[i] = boundary && complete[i] && have[i] && picture[i] != previous[i];
    end endgenerate
    wire [2:0][7:0] rate;
    generate for (i=0; i<3; i=i+1) begin: counter
        reg [7:0] count, shown;
        reg [1:0] quiet;
        wire [7:0] total = activity[i] ? inc(count) : count;
        always @(posedge clk_sys) begin
            if (restart || !started) begin
                count <= 0;
                shown <= 8'haa;
                quiet <= 0;
            end else if (second) begin
                count <= 0;
                shown <= total == 0 && quiet == 2 ? 8'haa : total;
                if (total != 0) quiet <= 0;
                else if (quiet != 2) quiet <= quiet + 1'b1;
            end else count <= total;
        end
        assign rate[i] = shown;
    end endgenerate
    assign fps_counts = rate;

    // In portrait the strip spans many raster lines. Capture all digits
    // in vertical blank so a counter rollover cannot split a glyph.
    reg [23:0] displayed = 24'haaaaaa;
    reg [63:0] displayed_audio = 0;
    always @(posedge clk_sys) begin
        if (restart) displayed <= 24'haaaaaa;
        else if (frame_swap) displayed <= fps_counts;
        if (frame_swap) displayed_audio <= audio_stats;
    end
    wire ink;
    guardian_overlay_text text_pixels (
        .fps_mode, .audio_stats(displayed_audio), .rate(displayed), .x, .row_index(y[3:1]), .ink);
    assign rgb_out = (active || fps_mode == 3) && !reset_ds && y < 12 ? {24{ink}} : rgb_in;
endmodule

// The same glyphs are drawn twice as high in the digital display and
// twice as wide in the native CRT scanout, matching the DS pixel grid.
module guardian_overlay_text (
    input wire [1:0] fps_mode,
    input wire [63:0] audio_stats,
    input wire [2:0][7:0] rate,
    input wire [9:0] x,
    input wire [2:0] row_index,
    output wire ink
);
    function automatic [14:0] digit(input [3:0] d);
        case (d)
            0: digit = 15'b111_101_101_101_111;
            1: digit = 15'b010_110_010_010_111;
            2: digit = 15'b111_001_111_100_111;
            3: digit = 15'b111_001_111_001_111;
            4: digit = 15'b101_101_111_001_001;
            5: digit = 15'b111_100_111_001_111;
            6: digit = 15'b111_100_111_101_111;
            7: digit = 15'b111_001_001_001_001;
            8: digit = 15'b111_101_111_101_111;
            9: digit = 15'b111_101_111_001_111;
            default: digit = 15'b000_000_111_000_000;
        endcase
    endfunction
    // Audio mode uses eight four-character fields, two BCD digits each.
    function automatic [14:0] audio_label(input [2:0] index);
        case (index)
            0: audio_label = 15'b111_101_101_111_001; // Q queued pairs
            1: audio_label = 15'b101_101_101_101_111; // U underruns
            2: audio_label = 15'b111_101_101_101_111; // O overruns
            3: audio_label = 15'b111_100_100_100_111; // C FIR clips
            4: audio_label = 15'b111_101_111_100_100; // P input rails
            5: audio_label = 15'b010_101_111_101_101; // A frame peak
            6: audio_label = 15'b100_100_100_100_111; // L late steps
            7: audio_label = 15'b101_101_101_111_101; // W longest wait
        endcase
    endfunction
    wire [7:0] pair = audio_stats[{x[6:4],3'b000} +: 8];
    reg [14:0] glyph;
    always @* begin
        if (fps_mode == 3) begin
            case (x[3:2])
                0: glyph = audio_label(x[6:4]);
                1: glyph = digit(pair[7:4]);
                2: glyph = digit(pair[3:0]);
                default: glyph = 0;
            endcase
        end else case (x[6:2])
            2:  glyph = 15'b101_111_111_101_101; // MAIN
            3:  glyph = 15'b111_101_111_101_101;
            4:  glyph = 15'b111_010_010_010_111;
            5:  glyph = 15'b101_111_111_111_101;
            7:  glyph = rate[0][7:4] == 0 ? 0 : digit(rate[0][7:4]);
            8:  glyph = digit(rate[0][3:0]);
            10: glyph = 15'b111_010_010_010_010; // TOUCH
            11: glyph = 15'b111_101_101_101_111;
            12: glyph = 15'b101_101_101_101_111;
            13: glyph = 15'b111_100_100_100_111;
            14: glyph = 15'b101_101_111_101_101;
            16: glyph = rate[1][7:4] == 0 ? 0 : digit(rate[1][7:4]);
            17: glyph = digit(rate[1][3:0]);
            19: glyph = digit(3);                 // 3D
            20: glyph = 15'b110_101_101_101_110;
            22: glyph = rate[2][7:4] == 0 ? 0 : digit(rate[2][7:4]);
            23: glyph = digit(rate[2][3:0]);
            default: glyph = 0;
        endcase
    end
    reg [2:0] row;
    always @* begin
        case (row_index)
            0: row = glyph[14:12];
            1: row = glyph[11:9];
            2: row = glyph[8:6];
            3: row = glyph[5:3];
            4: row = glyph[2:0];
            default: row = 0;
        endcase
    end
    wire [3:0] dots = {1'b0,row[0],row[1],row[2]};
    assign ink = x < (fps_mode == 3 ? 128 : fps_mode == 2 ? 96 : 72) && dots[x[1:0]];
endmodule
`default_nettype wire
