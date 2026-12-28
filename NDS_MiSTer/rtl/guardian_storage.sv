// SPDX-License-Identifier: GPL-3.0-or-later
// Share the background 32-bit DDR port. The high address tags select
// snapshot RAM (00), cartridge header (01) or NAND (1x). Only the known
// 128 MiB images can use NAND, above the last ROM byte in the direct window.
`default_nettype none
module guardian_storage (
    input wire clk_sys, rst_sys, restart, cart_download, cart_loaded,
    input wire [31:0] rom_size,
    output reg slot_ready=0, slot_fault=0,
    output reg [1:0] nand_kind=0,
    output reg [31:0] nand_base=0,
    input wire nand_req, nand_we,
    input wire [23:2] nand_addr,
    input wire [31:0] nand_wdata,
    output wire nand_ack, nand_rvalid,
    output wire [31:0] nand_rdata,
    input wire save_req, save_we,
    input wire [23:2] save_addr,
    input wire [31:0] save_wdata,
    output wire flash_ack, flash_rvalid,
    output wire [31:0] flash_rdata,
    input wire sdss_req, sdss_we,
    input wire [22:2] sdss_addr,
    input wire [31:0] sdss_wdata,
    output wire sdss_ack, sdss_rvalid,
    output wire [31:0] sdss_rdata,
    output wire mem_req, mem_we,
    output wire [24:2] mem_addr,
    output wire [31:0] mem_wdata,
    input wire mem_ack, mem_rvalid,
    input wire [31:0] mem_rdata
);
    localparam [1:0] HEADER=0, GAME=1, FILEIO=2, SNAP=3;
    reg [1:0] owner;
    reg active=0, reading=0, base_word=0;
    reg [1:0] candidate=0;
    wire probe = cart_loaded && !slot_ready && rom_size==32'h08000000;
    wire enabled = slot_ready && |nand_kind && !cart_download;
    wire [31:0] base = {mem_rdata[30:16],17'b0};
    wire [31:0] limit = candidate==2 ? 32'h07000000 : 32'h07800000;
    assign mem_req = active && !reading && !restart && !cart_download;
    assign mem_we = owner==GAME ? nand_we : owner==FILEIO ? save_we :
                    owner==SNAP && sdss_we;
    assign mem_addr = owner==HEADER ? {2'b01,base_word ? 21'h25 : 21'h03} :
                      owner==SNAP ? {2'b00,sdss_addr} :
                      {1'b1,owner==GAME ? nand_addr : save_addr};
    assign mem_wdata = owner==GAME ? nand_wdata : owner==FILEIO ? save_wdata : sdss_wdata;
    assign nand_ack = mem_ack && active && owner==GAME;
    assign nand_rvalid = mem_rvalid && active && owner==GAME;
    assign flash_ack = mem_ack && active && owner==FILEIO;
    assign flash_rvalid = mem_rvalid && active && owner==FILEIO;
    assign sdss_ack = mem_ack && active && owner==SNAP;
    assign sdss_rvalid = mem_rvalid && active && owner==SNAP;
    assign flash_rdata = mem_rdata;
    assign nand_rdata = mem_rdata;
    assign sdss_rdata = mem_rdata;

    always @(posedge clk_sys) begin
        if (!active) begin
            reading <= 0;
            if (probe) begin active<=1; owner<=HEADER; end
            else if (enabled && nand_req) begin active<=1; owner<=GAME; end
            else if (enabled && save_req) begin active<=1; owner<=FILEIO; end
            else if (sdss_req) begin active<=1; owner<=SNAP; end
        end else if (mem_ack) begin
            reading <= !mem_we;
            active <= !mem_we;
        end else if (mem_rvalid) begin
            active <= 0;
            if (owner==HEADER) begin
                if (!base_word) begin
                    base_word <= 1;
                    case (mem_rdata)
                        32'h45524f55,32'h50524f55,32'h4a524f55: candidate<=2; // UORE/P/J
                        32'h50425855: candidate<=1; // UXBP
                        default: begin candidate<=0; slot_ready<=1; end
                    endcase
                end else begin
                    if (!mem_rdata[31] && base!=0 && base<=limit) begin
                        nand_base<=base;
                        nand_kind<=candidate;
                    end else slot_fault<=1;
                    slot_ready<=1;
                end
            end
        end
        if (cart_loaded && rom_size!=32'h08000000) slot_ready<=1;
        // A DS reset drains DDR reads. File transfers survive a reset:
        // retry the in-flight word at the same address if no data arrived.
        // The file FSM holds its word index through the response.
        if (restart) begin
            active<=active && owner==FILEIO && !mem_rvalid && !(mem_ack && mem_we);
            reading<=0;
        end
        if (rst_sys || cart_download) begin active<=0; reading<=0; end
        if (rst_sys || cart_download) begin
            slot_ready<=0;
            slot_fault<=0;
            base_word<=0;
            nand_kind<=0;
            nand_base<=0;
            candidate<=0;
        end
    end
endmodule
`default_nettype wire
