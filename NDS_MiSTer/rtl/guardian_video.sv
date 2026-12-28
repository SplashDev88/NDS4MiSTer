// SPDX-License-Identifier: GPL-3.0-or-later
// Two output lines per DS line. Unlike APF stacked mode, every HS is
// exactly 2,130 clocks apart and the screen separation uses no SDRAM.
`default_nettype none
module guardian_video #(parameter bit CRT = 0) (
    input wire clk_sys, reset_ds,
    input wire px_valid, px_eng, line_start, disp_swap,
    input wire [17:0] px_rgb,
    input wire [7:0] px_x, px_line, pen_x, pen_y,
    input wire [8:0] vcount,
    input wire [1:0] layout_sel,    // both, upper, touch, both reversed
    input wire cursor, pen,
    input wire [1:0] fps_mode,
    input wire [23:0] fps_counts,
    input wire [63:0] audio_stats,
    output reg [23:0] rgb = 0,
    output reg hs = 0, vs = 0, de = 0, ce = 0,
    output wire single_screen
);
    // POWCNT1 swap is sampled at the first pixel per scanline, for both
    // engines. DS native RGB666 has red in the six least significant bits.
    reg [7:0] last_line = 255;
    reg last_swap = 0;
    wire bottom = px_eng == (px_line == last_line ? last_swap : disp_swap);
    (* ramstyle = "M10K, no_rw_check" *) reg [17:0] lines [0:2047];
    always @(posedge clk_sys) begin
        if (reset_ds) last_line <= 255;
        else if (px_valid) begin
            if (px_line != last_line) last_swap <= disp_swap;
            last_line <= px_line;
            lines[{px_line[1:0],bottom,px_x}] <= px_rgb;
        end
    end

    reg [9:0] x = 0, y = 0;
    reg [1:0] mode = 0;
    reg [2:0] phase = 0;
    wire pixel_edge = phase == (CRT ? 5 : 2);
    wire [7:0] row = CRT ? y[7:0] : y[8:1];
    reg synced = 0;
    // Line N is drawn during N and N+1. Read it in N+3, before N+4
    // can replace it. Keep sync alive while waiting in the MiSTer menu.
    wire origin = line_start && vcount == 3 && !reset_ds;
    always @(posedge clk_sys) begin
        if (reset_ds) synced <= 0;
        if (origin) begin
            x <= 0;
            y <= 0;
            phase <= 0;
            synced <= 1;
            mode <= layout_sel;
        end else if (pixel_edge) begin
            phase <= 0;
            if (x == 709) begin
                x <= 0;
                y <= y == (CRT ? 262 : 525) ? 10'd0 : y + 1'b1;
            end else x <= x + 1'b1;
        end else phase <= phase + 1'b1;
    end
    assign single_screen = ^mode;
    wire screen = single_screen ? mode[1] : x[8] ^ mode[1];
    wire [7:0] sx = single_screen ? x[8:1] : x[7:0];
    reg [17:0] pixel;
    always @(posedge clk_sys) pixel <= lines[{row[1:0],screen,sx}];

    wire [7:0] dx = sx < pen_x ? pen_x - sx : sx - pen_x;
    wire [7:0] dy = row < pen_y ? pen_y - row : row - pen_y;
    wire mark = cursor && screen && ((dx <= 1 && dy <= 5) || (dy <= 1 && dx <= 5));
    // A nine-pixel white or red cross with a one-pixel black outline.
    wire ink = (dx == 0 && dy <= 4) || (dy == 0 && dx <= 4);
    wire [23:0] cursor_rgb = ink ? (pen ? 24'hff0000 : 24'hffffff) : 24'd0;
    wire [23:0] color = {pixel[5:0],pixel[5:4],pixel[11:6],pixel[11:10],
                         pixel[17:12],pixel[17:16]};
    // Six CRT rows directly before the first DS line, after VS. No shift
    // of the game, no loss of DS pixels, and no extension of the raster.
    reg [1:0] strip_mode = 0;
    reg [23:0] strip_counts = 24'haaaaaa;
    always @(posedge clk_sys) begin
        if (reset_ds) strip_mode <= 0;
        else if (CRT && pixel_edge && y==256 && x==709) begin
            strip_mode <= fps_mode;
            strip_counts <= fps_counts;
        end
    end
    wire strip = CRT && strip_mode!=0 && y>=257;
    wire strip_ink;
    guardian_overlay_text text_pixels (
        .fps_mode(strip_mode), .audio_stats, .rate(strip_counts),
        .x({1'b0,x[9:1]}), .row_index(y[2:0]-3'd1), .ink(strip_ink));
    // CRT pixels have six clocks each. Register text alongside the RAM
    // read so selecting the font does not lengthen the final RGB path.
    reg text_pixel;
    always @(posedge clk_sys) text_pixel <= strip_ink;
    wire visible = x < 512 && (y < (CRT ? 192 : 384) || strip);
    always @(posedge clk_sys) begin
        ce <= pixel_edge;
        if (pixel_edge) begin
            hs <= x >= 544 && x < 608;
            vs <= CRT ? (y >= 220 && y < 223) : (y >= 440 && y < 444);
            de <= visible;
            rgb <= !synced || !visible ? 24'd0 : strip ? {24{text_pixel}} :
                   mark ? cursor_rgb : color;
        end
    end
endmodule
`default_nettype wire
