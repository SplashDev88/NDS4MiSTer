// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

`ifndef GUARDIAN_EXTERNAL_DDIO
// The only altddio instance drives an inverted chip clock.
module altddio_out #(
    parameter integer width = 1,
    parameter extend_oe_disable = "OFF", intended_device_family = "Cyclone V",
    parameter invert_output = "OFF", lpm_hint = "UNUSED", lpm_type = "altddio_out",
    parameter oe_reg = "UNREGISTERED", power_up_high = "OFF"
) (
    input wire [width-1:0] datain_h, datain_l,
    input wire outclock, aclr, aset, oe, outclocken, sclr, sset,
    output wire [width-1:0] dataout
);
    assign dataout = outclock ? datain_h : datain_l;
endmodule
`endif

`default_nettype wire
