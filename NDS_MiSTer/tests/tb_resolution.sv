// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
`include "rtl/guardian_resolution.svh"
module tb_resolution;
    reg clk=0, rst=1, frame_go=0, px_valid=0, edge_marking=0;
    always #5 clk = !clk;
    reg [2:0] resolution=0;
    reg [7:0] px_x=0, px_y=0, ps_line_y=0;
    reg [22:0] raw_color=0;
    wire [22:0] px_color;
    wire hidden, skip_polygons;
    guardian_resolution dut (.*);

    integer checked=0;
    task automatic frame(input integer level, input bit edges);
        integer dx, dy, rows;
        reg [22:0] expected;
        reg [7:0] sx, sy;
        begin
            dx = level == 3 ? 4 : level == 2 ? 2 : 1;
            dy = level == 3 ? 4 : level == 1 || level == 2 ? 2 : 1;
            rows = 0;
            resolution = level[2:0];
            edge_marking = edges;
            frame_go = 1;
            @(negedge clk);
            frame_go = 0;
            // All settings must stay latched for the entire frame.
            resolution = ~resolution;
            edge_marking = !edges;
            for (integer j=0; j<192; j=j+1) begin
                px_y = j[7:0];
                ps_line_y = px_y;
                sy = (j/dy)*dy;
                #1;
                if (hidden !== (level == 4)) $fatal(1,"3D visibility");
                if (!skip_polygons) rows = rows+1;
                if (skip_polygons && (j%dy==0 || (edges && j%dy!=2)) && level!=4)
                    $fatal(1,"Missing shading, row=%0d, mode=%0d, edges=%0b",j,level,edges);
                for (integer i=0; i<256; i=i+1) begin
                    // Mix consecutive outputs with gaps at arbitrary pixels.
                    if (i%13==3) begin
                        px_valid=0;
                        repeat (2) @(negedge clk);
                    end
                    px_valid=1;
                    px_x=i[7:0];
                    sx=(i/dx)*dx;
                    raw_color={level[2:0],4'hf,px_y,px_x};
                    expected=level==4 ? 23'd0 : {level[2:0],4'hf,sy,sx};
                    #1;
                    if (px_color !== expected)
                        $fatal(1,"mode=%0d pixel %d,%d expected %h got %h",level,i,j,expected,px_color);
                    checked=checked+1;
                    @(negedge clk);
                end
            end
            px_valid=0;
            if (rows != (level==4 ? 0 : edges ? (level==3 ? 144 : 192) : 192/dy))
                $fatal(1, "Wrong shaded row count %0d mode %0d edges %0b", rows,level,edges);
        end
    endtask
    initial begin
        repeat (3) @(negedge clk);
        rst=0;
        for(integer level=0;level<=4;level=level+1) begin
            frame(level,0);
            frame(level,1);
        end
        frame(0,0);
        $display("PASS guardian_resolution, %0d pixels, five modes with and without edge marking",checked);
        $finish;
    end
endmodule
`default_nettype wire
