// SPDX-License-Identifier: GPL-3.0-or-later
// MiSTer 3D sampling options. Keep the geometry engine, polygon lists,
// final-pass cadence and line-ring handshakes at their normal resolution.
// Only the incoming fragments and the outgoing 3D colors are filtered.
module guardian_resolution (
    input wire clk, rst, frame_go,
    input wire [2:0] resolution,
    input wire edge_marking,
    input wire [7:0] ps_line_y,
    output wire skip_polygons, hidden,
    input wire px_valid,
    input wire [7:0] px_x, px_y,
    input wire [22:0] raw_color,
    output wire [22:0] px_color
);
    // Hold the selection for one raster frame, including its final pass.
    reg [1:0] x_mask, y_mask;
    reg use_edges, off;
    always @(posedge clk) begin
        if (rst) begin
            x_mask <= 0;
            y_mask <= 0;
            use_edges <= 0;
            off <= 0;
        end else if (frame_go) begin
            x_mask <= resolution == 3 ? 3 : resolution == 2 ? 1 : 0;
            y_mask <= resolution == 3 ? 3 : resolution == 1 || resolution == 2 ? 1 : 0;
            use_edges <= edge_marking;
            off <= resolution == 4;
        end
    end
    assign hidden = off;
    // Edge marking compares the adjacent raster rows. Keep those as well
    // when the game requests outlines. The display still repeats the same
    // rows. An off layer consumes the store input and emits only line ends.
    wire [1:0] phase_y = ps_line_y[1:0] & y_mask;
    wire shading_unused = use_edges ? phase_y == 2 : |phase_y;
    assign skip_polygons = off || shading_unused;

    // The final pass emits x=0..255 in order. Prefetch the next column
    // even if it follows immediately. A valid row always precedes its
    // repeats, so startup never needs to clear the memory.
    reg [7:0] column;
    reg [22:0] first, held;
    wire first_column = !(|(px_x[1:0] & x_mask));
    wire first_row = !(|(px_y[1:0] & y_mask));
    wire [22:0] sampled = first_column ? raw_color : first;
    wire [7:0] next_column = px_valid ? px_x + 8'd1 : column;
    (* ramstyle = "M10K, no_rw_check" *) reg [22:0] row [0:255];
    always @(posedge clk) begin
        if (rst || frame_go) column <= 0;
        else if (px_valid) column <= next_column;
        if (px_valid && first_column) first <= raw_color;
        if (px_valid && first_row && |y_mask) row[px_x] <= sampled;
        held <= row[next_column];
    end
    assign px_color = off ? 23'd0 : first_row ? sampled : held;
endmodule
