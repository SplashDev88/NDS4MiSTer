// Interrupt controller for one CPU: IME (0x208), IE (0x210), IF (0x214),
// after melonDS NDS::UpdateIRQ/SetIRQ and the IO write handlers. IE keeps
// all 32 bits as melonDS does; IF bits are set by source pulses and cleared
// by writing 1. A source pulse in the same cycle as a clear wins. Level
// sources (the GX FIFO IRQ, which melonDS re-raises after every IF write)
// are driven as a pulse every cycle the condition holds.
// PUT: the IF bits an IF write puts in place while the save states' program runs (put), a 1 as well as a 0. A load gives
// back the IRQs that were pending at the save and not taken yet. Only bits with a source: the others are 0 for good and
// need no register (docs/state-import.md "The IRQs pending at a save").
module sys_irq #(
    parameter logic [31:0] PUT = 32'd0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        we,
    input  logic [3:0]  be,
    input  logic [1:0]  sel,        // 0 IME, 1 IE, 2 IF
    input  logic [31:0] wdata,
    input  logic [31:0] src,        // set pulses, bit = IRQ number
    input  logic        put,        // the save states' program runs
    output logic [31:0] rd_ime,
    output logic [31:0] rd_ie,
    output logic [31:0] rd_if,
    output logic        irq
);
    logic        ime;
    logic [31:0] ie, iflag, bm;
    always_comb for (int i = 0; i < 4; i++) bm[i*8 +: 8] = {8{be[i]}};

    logic [31:0] ifw, pm;           // an IF write's bits; those it puts
    assign ifw = we && sel == 2'd2 ? bm : 32'd0;
`ifdef IF_PUT_MUT
    assign pm = 32'd0;              // (mutant: a put clears its 1s, as a game's write)
`else
    assign pm = put ? PUT : 32'd0;
`endif

    always_ff @(posedge clk) begin
        if (rst) begin
            ime <= 1'b0; ie <= '0; iflag <= '0;
        end else begin
            if (we && sel == 2'd0 && be[0]) ime <= wdata[0];
            if (we && sel == 2'd1) ie <= (ie & ~bm) | (wdata & bm);
            iflag <= (iflag & ~(ifw & (wdata | pm))) | (ifw & wdata & pm) | src;
        end
    end

    // synthesis translate_off
    always @(posedge clk) if (!rst && PUT != 32'd0 && (src & ~PUT) != 32'd0)
        $display("sys_irq: ERROR: source %h is not in PUT %h: a save state's load would lose it", src & ~PUT, PUT);
    // synthesis translate_on
    assign rd_ime = {31'd0, ime};
    assign rd_ie  = ie;
    assign rd_if  = iflag;
    assign irq    = ime && |(ie & iflag);
endmodule
