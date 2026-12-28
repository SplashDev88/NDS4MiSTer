// SPDX-License-Identifier: GPL-3.0-or-later
// Stock Main checks the FPGA menu button on its regular UI polls. Generate
// a single press and release after initial configuration. An MGL skips
// menu keys while it is running, and a cartridge transfer cancels the press.
`default_nettype none
module guardian_startup #(
    parameter integer TICK_BITS = 23 // 125 ms at 67 MHz
) (
    input wire clk_sys, rst_sys, host_reset, status_poll, busy, launching,
    input wire osd_open, menu_button,
    output wire press
);
    localparam [2:0] INIT=0, BOOT=1, WAIT_UI=2, DOWN=3, DONE=4;
    reg [2:0] state=INIT;
    reg [TICK_BITS+2:0] timer=0;
    reg seen=0;
    assign press = state==DOWN;

    // Use the FPGA's PLL startup reset. A declaration initializer alone
    // can be lost when Quartus re-encodes the one-way state machine.
    // Keep this separate from Main's reset and the DS reset button.
    always @(posedge clk_sys) begin
        if (rst_sys) begin
            state <= INIT;
            timer <= 0;
            seen <= 0;
        end else if (launching || osd_open || (menu_button && !press))
            state <= DONE;
        else case (state)
            INIT: if (host_reset) state <= BOOT;
            BOOT: if (!host_reset) state <= WAIT_UI;
            WAIT_UI: begin
                if (host_reset) state <= DONE;
                else if (status_poll && !busy) state <= DOWN;
            end
            DOWN: begin
                // Wait for Main to sample the button. Limit even a lost
                // acknowledgement to one second, below its pairing hold.
                timer <= timer + 1'b1;
                if (menu_button) seen <= 1;
                if (host_reset || busy || (&timer) || (seen && |timer[TICK_BITS+2:TICK_BITS]))
                    state <= DONE;
            end
            default: state <= DONE;
        endcase
    end
endmodule
`default_nettype wire
