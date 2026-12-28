// SPDX-License-Identifier: GPL-3.0-or-later
// The scaler can read past the DS window while Main transfers a ROM.
// Suppress only scaled game RGB, leaving sync, Main's framebuffer and OSD live.
module guardian_load_blank (
    input wire clk_hdmi, vs, loading_async, linux_fb_async,
    input wire [23:0] rgb_in,
    output wire [23:0] rgb_out
);
    reg [1:0] load_sync = 2'b11, linux_sync = 2'b00;
    reg held = 1'b1, vs_prev = 1'b0;
    always @(posedge clk_hdmi) begin
        load_sync <= {load_sync[0],loading_async};
        linux_sync <= {linux_sync[0],linux_fb_async};
        vs_prev <= vs;
        if (load_sync[1]) held <= 1'b1;
        else if (vs && !vs_prev) held <= 1'b0;
    end
    assign rgb_out = held && !linux_sync[1] ? 24'd0 : rgb_in;
endmodule
