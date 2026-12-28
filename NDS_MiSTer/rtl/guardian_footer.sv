// SPDX-License-Identifier: GPL-3.0-or-later
// Main constructs the core help line as "NDS " + V + help. Leave the ID
// intact for file lookup, and blank only its first three 8-pixel glyphs
// on their way to OSD RAM. No font, string or game pixels are rewritten.
`default_nettype none
module guardian_footer (
    input  wire clk_sys, io_osd, io_strobe, conf_read,
    input  wire [15:0] io_din,
    output wire [15:0] osd_din
);
    reg queried=0, core_page=0, enabled=0;
    reg packet=0, bottom=0, ink=0, shown=0;
    reg [7:0] col=0;
    reg [6:0] blanks=0;
    reg [7:0] phase=0;
    reg tracking=0;

    // Main's print_line preserves 22 title columns, then sends 29 x 8
    // columns, advancing the text by one pixel per bottom-row write.
    wire text_col = col>=22 && col<=253;
    // The 32-space lead-in gives 24 empty writes. At wrap another ten
    // spaces give 104. Never re-arm on the shorter gap before the tips.
    wire ready = shown ? blanks>=64 : blanks>=16;
    wire entering = !tracking && ready && !ink && col==253 && |io_din[7:0];
    wire [8:0] source = {1'b0,col}+{1'b0,phase};
    wire prefix = tracking && source>=253 && source<277;
    wire hide = io_osd && bottom && text_col && (entering || prefix);
    assign osd_din = {io_din[15:8],hide ? 8'h00 : io_din[7:0]};

    always @(posedge clk_sys) begin
        // Main reads the configuration immediately before drawing a
        // generic core page. File lists and system menus use other paths.
        if (conf_read) queried <= 1;
        if (!io_osd) begin
            packet <= 0;
            bottom <= 0;
            if (bottom && col!=0) begin // incomplete row
                tracking <= 0;
                blanks <= 0;
            end
        end else if (io_strobe) begin
            if (!packet) begin
                packet <= 1;
                col <= 0;
                ink <= 0;
                bottom <= enabled && core_page && io_din[7:0]==8'h2f;
                if (io_din[7:0]==8'h20) begin
                    core_page <= queried;
                    queried <= 0;
                    shown <= 0;
                end
                if (io_din[7:4]==4'h4) begin
                    enabled <= io_din[0] && !io_din[2] && !io_din[3];
                    if (!io_din[0] || io_din[2] || io_din[3]) begin
                        queried <= 0;
                        core_page <= 0;
                    end
                end
                if (io_din[7:0]!=8'h2f) begin
                    blanks <= 0;
                    tracking <= 0;
                end
            end else if (bottom) begin
                col <= col+1'b1;
                if (text_col && |io_din[7:0]) ink <= 1;
                if (entering) begin
                    shown <= 1;
                    tracking <= 1;
                    phase <= 0;
                end
                if (col==255) begin
                    bottom <= 0;
                    if (ink) blanks <= 0;
                    else if (!blanks[6]) blanks <= blanks+1'b1;
                    if (tracking) begin
                        phase <= phase+1'b1;
                        if (phase==254) tracking <= 0;
                    end
                end
            end
        end
    end
endmodule
`default_nettype wire
