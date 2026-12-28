// SPDX-License-Identifier: GPL-3.0-or-later
// Read one pair of rows or columns ahead. The raster runs at exactly one
// frame per DS frame, including the tall, rotated two-screen arrangement.
`default_nettype none
module guardian_display (
    input wire clk_sys, reset_ds, line_start, frame_ready,
    input wire [8:0] vcount,
    input wire [2:0] layout_sel, // stack, large main, large touch, main, touch, side
    input wire [1:0] rotation, fps_sel,
    input wire [2:0] gap_sel,
    input wire swap, peek, full_screen, pen, cursor,
    input wire [7:0] pen_x, pen_y,
    input wire [11:0] hdmi_w, hdmi_h,
    output wire [12:0] arx, ary,
    output wire [11:0] logical_w, logical_h,
    output wire frame_swap, fetch, fetch_transpose, fetch_bank, rd_bank,
    output wire [7:0] fetch_line_main, fetch_line_touch,
    output reg rd_screen,
    output reg [7:0] rd_x,
    input wire [17:0] rd_rgb,
    output reg [9:0] x=0,y=0,
    output wire [9:0] hud_x,hud_y,
    output reg hs=0,vs=0,de=0,ce=0,
    output reg [1:0] fps_mode=0,
    output wire [23:0] rgb_in,
    input wire [23:0] rgb_out,
    output reg [23:0] rgb=0
);
    reg [2:0] mode=0;
    reg [1:0] rot=0;
    reg [5:0] gap=8;
    reg reverse_order=0, fill_frame=0;
    wire single_panel = mode==3 || mode==4;
    wire enlarged = mode==1 || mode==2;
    wire turned = rot!=0;
    wire big = enlarged && !turned;
    wire vertical = !single_panel && ((mode==0) ^ turned);
    wire tall = vertical && turned;
    wire [9:0] width = turned ? 192 : 256;
    wire [9:0] height = turned ? 256 : 192;
    wire [9:0] split_x = (big ? 10'd512 : width) + gap;
    wire [9:0] split_y = height + gap;
    wire [9:0] strip = fps_mode!=0 ? 12 : 0;
    // Rotate the whole canvas including the status strip. 90 CCW
    // places it on the left of the raster, 90 CW on the right.
    wire [9:0] top_pad = turned ? 0 : strip;
    wire [9:0] left_pad = rot==1 ? strip : 0;
    wire [9:0] w = (single_panel || vertical ? width : split_x + width) + (turned ? strip : 10'd0);
    wire [9:0] h = top_pad + (big ? 384 : vertical ? split_y + height : height);
    assign hud_x = !turned ? x : rot==1 ? h-10'd1-y : y;
    assign hud_y = !turned ? y : rot==1 ? x : w-10'd1-x;
    assign logical_w = {2'b0,w};
    assign logical_h = {2'b0,h};
    // Bit 12 requests an explicit image rectangle from the MiSTer scaler.
    // Find the largest integral zoom with additions, once per frame.
    reg [12:0] zoom_x=0,zoom_y=0;
    reg [11:0] best_w=0,best_h=0,fit_w=0,fit_h=0;
    reg start_fit=0,fit=0;
    wire exact = !fill_frame && fit_w!=0 && fit_h!=0;
    assign arx = exact ? {1'b1,fit_w} : {1'b0,logical_w};
    assign ary = exact ? {1'b1,fit_h} : {1'b0,logical_h};
    reg phase=0, tall_raster=0;
    reg [10:0] column=0;
    wire [10:0] end_x = tall_raster ? 11'd788 : 11'd1064;
    wire [9:0] end_y = tall_raster ? 10'd709 : 10'd525;
    wire [9:0] next_y = y==end_y ? 0 : y+1'b1;
    wire origin = !reset_ds && line_start && vcount==0;
    // Switch framebuffer and latch options after the final active pixel.
    // Changing total lines at a frame boundary cannot truncate a displayed row.
    assign frame_swap = !phase && column==0 && y==(tall ? 590 : 445);
    wire configure = !phase && column==0 && y==end_y-2;
    always @(posedge clk_sys) begin
        if (configure) begin
            mode <= layout_sel>5 ? 0 : layout_sel;
            rot <= rotation==3 ? 0 : rotation;
            case (gap_sel)
                1: gap <= 0;
                2: gap <= 16;
                3: gap <= 24;
                4: gap <= 48;
                default: gap <= 8;
            endcase
            reverse_order <= swap;
            fill_frame <= full_screen;
            fps_mode <= fps_sel;
        end
        // Wait one clock for the new layout. Keep intermediate zoom levels
        // private so the HDMI scaler sees a single update in vertical blank.
        start_fit <= configure;
        if (start_fit) begin
            fit<=1; zoom_x<=logical_w; zoom_y<=logical_h;
            best_w<=0; best_h<=0;
        end else if (fit) begin
            if (zoom_x>hdmi_w || zoom_y>hdmi_h) begin
                fit<=0; fit_w<=best_w; fit_h<=best_h;
            end else begin
                best_w<=zoom_x[11:0]; best_h<=zoom_y[11:0];
                zoom_x<=zoom_x+logical_w; zoom_y<=zoom_y+logical_h;
            end
        end
    end
    // The doubled area stays on the left. Large Touch defaults to Touch
    // there and Large Main defaults to Main. Swap exchanges their content
    // before rotation, including line prefetch and stylus coordinates.
    wire first_touch = single_panel ? ((mode==4)^peek) :
        (mode==2) ^ reverse_order ^ (turned && (mode==0 ? rot==2 : rot==1));
    wire [9:0] lx = x-left_pad;
    wire [9:0] ly = y-top_pad;
    wire second = vertical ? ly>=split_y : lx>=split_x;
    wire [9:0] local_x = !vertical && second ? lx-split_x : lx;
    wire [9:0] local_y = vertical && second ? ly-split_y : ly;
    wire [9:0] u = big && !second ? local_x>>1 : local_x;
    wire [9:0] v = big ? (second ? local_y-10'd96 : local_y>>1) : local_y;
    wire [7:0] sx = !turned ? u[7:0] : rot==1 ? 8'd255-v[7:0] : v[7:0];
    wire [7:0] sy = !turned ? v[7:0] : rot==2 ? 8'd191-u[7:0] : u[7:0];
    always @* begin
        rd_screen = first_touch ^ second;
        rd_x = turned ? sy : sx;
    end
    wire [9:0] ahead = next_y-top_pad;
    wire [9:0] row_a = big ? ahead>>1 : ahead;
    wire [9:0] row_b = big ? ahead-10'd96 : vertical ? ahead-split_y : ahead;
    function automatic [7:0] line_index(input [9:0] row);
        line_index = row>=height ? 0 : rot==1 ? 8'd255-row[7:0] : row[7:0];
    endfunction
    assign fetch_line_main = line_index(first_touch ? row_b : row_a);
    assign fetch_line_touch = line_index(first_touch ? row_a : row_b);
    assign fetch_transpose = turned;
    // Odd-length tall raster has a repeated bank at wrap, during VBlank.
    assign fetch = !reset_ds && !phase && column==1 && next_y<h && next_y>=top_pad;
    assign fetch_bank = next_y[0];
    assign rd_bank = y[0];

    wire [7:0] dx = sx<pen_x ? pen_x-sx : sx-pen_x;
    wire [7:0] dy = sy<pen_y ? pen_y-sy : sy-pen_y;
    wire crosshair = cursor && rd_screen && ((dx<=1 && dy<=5) || (dy<=1 && dx<=5));
    // A nine-pixel white or red cross with a one-pixel black outline.
    wire ink = (dx == 0 && dy <= 4) || (dy == 0 && dx <= 4);
    wire [23:0] cursor_rgb = ink ? (pen ? 24'hff0000 : 24'hffffff) : 24'd0;
    wire [23:0] color = {rd_rgb[5:0],rd_rgb[5:4],rd_rgb[11:6],rd_rgb[11:10],
                         rd_rgb[17:12],rd_rgb[17:16]};
    assign rgb_in = !frame_ready || hud_y<strip || u>=width || v>=height ? 24'd0 :
        crosshair ? cursor_rgb : color;
    always @(posedge clk_sys) begin
        ce <= phase;
        phase <= !phase;
        if (origin) begin
            tall_raster<=tall;
            column<=0; x<=0; y<=0; phase<=0;
        end else if (phase) begin
            if (column==end_x) begin
                column<=0; x<=0; y<=next_y;
                if (y==end_y) tall_raster<=tall;
            end else begin
                column<=column+1'b1;
                x<=x+1'b1;
            end
            hs <= tall_raster ? column>=600 && column<657 : column>=862 && column<941;
            vs <= tall_raster ? y>=620 && y<625 : y>=460 && y<464;
            de <= column<w && y<h;
            rgb <= column<w && y<h && !reset_ds ? rgb_out : 24'd0;
        end
    end
endmodule
`default_nettype wire
