// Zero-delay RAM simulation uses the release testbench's clock convention
// for the tag port. Hardware uses the phase-advanced clock in rtl/pll.sv.
module pll (input wire refclk, output wire clk_sys, clk_mem, clk_2x, clk_sys_e, locked);
    assign clk_sys=refclk;
    assign clk_mem=tb_core.clk_mem;
    assign clk_2x=tb_core.clk_2x;
    assign clk_sys_e=tb_core.clk_sys_e;
    assign locked=!tb_core.rst_mem;
endmodule
