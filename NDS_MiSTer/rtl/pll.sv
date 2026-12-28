// SPDX-License-Identifier: MIT
// Frequencies and ARM9 I-tag phase from GuardianSoul nds_pll_ds.sv.
// Use MiSTer's 50 MHz reference and keep all four clocks on one VCO.
module pll (
    input wire refclk,
    output wire clk_sys, clk_mem, clk_2x, clk_sys_e, locked
);
    guardian_pll pll_inst (.*);
endmodule

module guardian_pll (
    input wire refclk,
    output wire clk_sys, clk_mem, clk_2x, clk_sys_e, locked
);
    altera_pll #(.fractional_vco_multiplier("true"), .reference_clock_frequency("50.0 MHz"),
        .operation_mode("normal"), .number_of_clocks(4), .pll_type("General"), .pll_subtype("General"),
        .output_clock_frequency0("67.027964 MHz"), .phase_shift0("0 ps"), .duty_cycle0(50),
        .output_clock_frequency1("100.541946 MHz"), .phase_shift1("0 ps"), .duty_cycle1(50),
        .output_clock_frequency2("134.055928 MHz"), .phase_shift2("0 ps"), .duty_cycle2(50),
        .output_clock_frequency3("67.027964 MHz"), .phase_shift3("13365 ps"), .duty_cycle3(50)
    ) altera_pll_i (
        .refclk(refclk), .rst(1'b0), .fbclk(1'b0), .fboutclk(), .locked(locked),
        .outclk({clk_sys_e,clk_2x,clk_mem,clk_sys}));
endmodule
