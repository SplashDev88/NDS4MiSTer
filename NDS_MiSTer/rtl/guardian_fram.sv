// SPDX-License-Identifier: GPL-3.0-or-later
// GuardianSoul nds_top FR port, synchronous to clk_sys. In this build
// BOOT_SRAM=0, CHEATS=0 and the state handler lives in DDR3.
// FR byte addresses cover ARM7 WRAM (00000), shared WRAM (10000),
// BIOS7 (18000) and BIOS9 (1c000). The boot program clears 20000..23fff
// and writes its register shadows there. guardian_core routes upper
// SRAM accesses to the DDR3 FR port. Cartridge saves use a separate port.
module guardian_fram (
    input  wire        clk,
    input  wire        reset,
    input  wire        fr_req,
    input  wire        fr_pre,    // nds_fr_arb owner hint, may precede a request
    input  wire        fr_we,
    input  wire [17:2] fr_addr,
    input  wire [3:0]  fr_be,
    input  wire [31:0] fr_wdata,
    input  wire        fr_burst,
    output reg         fr_done,
    output reg         fr_last,
    output reg  [31:0] fr_rdata
);
    // A request remains asserted through the edge sampling the last
    // response. HS in nds_fr_arb can present another one immediately
    // afterwards, without fr_req going low between transactions.
    reg         valid, upper;
    reg  [1:0]  left;
    reg  [17:2] next_addr;
    wire        start = fr_req && !valid && !fr_done;
    wire        advance = |left;
    wire [17:2] addr = advance ? next_addr : fr_addr;
    wire        write_en = !reset && start && fr_we && !fr_addr[17];

    // Only one access per cycle. Keep a register after the synchronous
    // read so the RAM output mux has a full cycle before fanout to clients.
    (* ramstyle = "M10K, no_rw_check" *) reg [3:0][7:0] mem [0:32767];
    reg [31:0] ram_q;
    always @(posedge clk) begin
        if (write_en && fr_be[0]) mem[addr[16:2]][0] <= fr_wdata[7:0];
        if (write_en && fr_be[1]) mem[addr[16:2]][1] <= fr_wdata[15:8];
        if (write_en && fr_be[2]) mem[addr[16:2]][2] <= fr_wdata[23:16];
        if (write_en && fr_be[3]) mem[addr[16:2]][3] <= fr_wdata[31:24];
        ram_q <= mem[addr[16:2]];
    end

    always @(posedge clk) begin
        if (reset) begin
            valid   <= 1'b0;
            left    <= 2'd0;
            fr_done <= 1'b0;
            fr_last <= 1'b0;
        end else begin
            valid <= start || advance;
            upper <= addr[17];
            // Critical word first, wrapping inside the same 16-byte line.
            next_addr <= {addr[17:4], addr[3:2] + 2'd1};
            if (advance) left <= left - 2'd1;
            else if (start && fr_burst && !fr_we) left <= 2'd3;

            fr_done  <= valid;
            fr_last  <= valid && !advance;
            fr_rdata <= upper ? 32'd0 : ram_q;
        end
    end

    // synthesis translate_off
    always @(posedge clk)
        if (!reset && fr_req && !fr_pre)
            $error("guardian_fram: FR request without arbiter owner");
    // synthesis translate_on
endmodule
