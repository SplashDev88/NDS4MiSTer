// SPDX-License-Identifier: GPL-3.0-or-later
// All addresses here are byte addresses, with omitted aligned low bits.
// DDR3 backing in MiB, half-open:
//    0..384 -> 0x28000000  384..392 -> 0x24800000  392..400 -> 0x27800000
// SDRAM backing: 400..448 -> chip 0 at 16..64, 448..512 -> chip 1 at 0..64.
// Linux, Main's framebuffers, the scaler, and all DS scratch regions stay separate.
`default_nettype none
module guardian_cart_map(
    input wire clk_sys, rst_sys, reset_ds, cart_download,
    input wire [29:0] dl_addr,
    input wire [15:0] dl_data,
    input wire dl_valid, ddr_dl_ready, ddr_idle,
    output wire dl_ready, idle, ddr_dl_valid,
    output wire [28:0] ddr_dl_addr,
    input wire cr_req, ddr_cr_ack, ddr_cr_rvalid,
    input wire [31:4] cr_addr,
    input wire [31:0] ddr_cr_rdata,
    output wire cr_ack, cr_rvalid, ddr_cr_req,
    output wire [31:0] cr_rdata,
    output wire [31:4] ddr_cr_addr,
    output wire tail_req, tail_we,
    output wire [26:2] tail_addr,
    output wire [31:0] tail_wdata,
    output wire [3:0] tail_be,
    input wire tail_ack, tail_rvalid,
    input wire [31:0] tail_rdata,
    output reg tail_fault = 0
);
    // DDR offsets are relative to 0x28000000, modulo the top 512 MiB.
    // The first 384 MiB must match Main's contiguous direct-load window.
    function automatic [28:0] ddr_offset(input [28:0] a);
        ddr_offset = a[28:24] == 5'h18 ? {3'b111,{2{a[23]}},1'b1,a[22:0]} : a;
    endfunction
    wire [28:0] mapped = ddr_offset({cr_addr[28:4],4'b0});
    wire dl_sd = dl_addr[29] && dl_addr[28:24] >= 5'h19;
    wire cr_sd = cr_addr[28:24] >= 5'h19;
    // Upper cart bytes are tagged. The same untagged loader offsets
    // identify boot files at 0x24000000..0x242bffff and the state handler
    // at 0x25824000..0x25827fff.
    assign ddr_dl_addr = dl_addr[29] ? ddr_offset(dl_addr[28:0]) :
                         dl_addr[28] ? {3'b111,dl_addr[25:0]} : dl_addr[28:0];
    assign ddr_cr_addr = {3'b0,mapped[28:4]};
    assign ddr_dl_valid = dl_valid && !dl_sd;
    assign ddr_cr_req = cr_req && !reset_ds && !cr_sd;

    // The xport posts writes. After each complete 16-byte line, read it
    // back over the same port. This orders the final transfer before boot.
    // Test chip 1 with a non-erased marker even on FF-padded game images.
    localparam [2:0] ACCEPT=0, VERIFY=1, COMPARE=2, PLAY=3, MARK_READ=4, MARK_COMPARE=5;
    reg [2:0] state = ACCEPT;
    reg [1:0] beat = 0;
    reg [26:4] saved_line;
    reg [15:0] expected [0:7];
    reg downloading = 0, marked = 0, dropped = 0;
    wire put = dl_valid && dl_sd;
    wire marker = put && dl_addr[26] && !marked;
    // An unrelated menu write to DDR must not swallow an SDRAM read ACK.
    wire get = cr_req && cr_sd && !reset_ds && !put;
    wire verifying = state == VERIFY || state == MARK_READ;
    assign tail_req = (state == ACCEPT && (put || get)) || verifying;
    assign tail_we = put && !verifying;
    assign tail_addr = verifying ? {saved_line,2'b00} :
                       put ? dl_addr[26:2] : {cr_addr[26:4],2'b00};
    assign tail_wdata = marker ? 32'h39a5c672 : {2{dl_data}};
    assign tail_be = marker ? 4'hf : dl_addr[1] ? 4'hc : 4'h3;
    assign dl_ready = dl_sd ? state == ACCEPT && tail_ack && !marker : ddr_dl_ready;
    assign idle = ddr_idle && state == ACCEPT && !tail_ack;
    assign cr_ack = ddr_cr_ack || (state == ACCEPT && get && tail_ack);
    assign cr_rvalid = ddr_cr_rvalid || (state == PLAY && !dropped && !reset_ds && tail_rvalid);
    assign cr_rdata = ddr_cr_rvalid ? ddr_cr_rdata : tail_rdata;

    always @(posedge clk_sys) begin
        downloading <= cart_download;
        if (cart_download && !downloading) begin
            tail_fault <= 0;
            marked <= 0;
        end
        case (state)
            ACCEPT: if (tail_ack) begin
                beat <= 0;
                dropped <= reset_ds;
                if (!put) state <= PLAY;
                else begin
                    saved_line <= dl_addr[26:4];
                    expected[dl_addr[3:1]] <= dl_data;
                    if (marker) state <= MARK_READ;
                    else if (&dl_addr[3:1]) state <= VERIFY;
                end
            end
            VERIFY, MARK_READ: if (tail_ack) state <= state == VERIFY ? COMPARE : MARK_COMPARE;
            default: begin
                if (reset_ds) dropped <= 1;
                if (tail_rvalid) begin
                    if (state == COMPARE &&
                        tail_rdata != {expected[{beat,1'b1}],expected[{beat,1'b0}]})
                        tail_fault <= 1;
                    if (state == MARK_COMPARE && beat == 0) begin
                        if (tail_rdata != 32'h39a5c672) tail_fault <= 1;
                        marked <= 1;
                    end
                    beat <= beat + 1'b1;
                    if (beat == 3) state <= ACCEPT;
                end
            end
        endcase
        if (rst_sys) begin
            state <= ACCEPT;
            marked <= 0;
            tail_fault <= 0;
            downloading <= 0;
        end
    end
endmodule
`default_nettype wire
