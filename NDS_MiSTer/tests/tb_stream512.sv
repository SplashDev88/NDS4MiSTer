// SPDX-License-Identifier: GPL-3.0-or-later
// Complete 512 MiB sequential file path with a bounded-latency SDRAM
// model. Two chip pin models are exercised separately by tb_tail512.
`default_nettype none
module tb_stream512(
    input wire clk, reset, ioctl_download, ioctl_wr,
    input wire [26:0] ioctl_addr,
    input wire [15:0] ioctl_dout,
    output wire ioctl_wait, cart_loaded, fault, tail_fault,
    output wire [31:0] rom_size,
    output wire write_ddr, write_sd, probe,
    output wire [28:0] offset,
    output wire [15:0] payload,
    output reg [31:0] verified = 0
);
    wire [29:0] dl_addr;
    wire [15:0] dl_data;
    wire dl_valid, dl_ready, idle, cart_download;
    guardian_loader loader(.clk, .reset, .ioctl_download, .ioctl_wr, .ioctl_addr,
        .ioctl_size(32'h20000000), .ioctl_dout, .ioctl_index(16'd1), .ioctl_wait, .dl_addr, .dl_data, .dl_valid,
        .dl_ready, .idle, .cart_download, .cart_loaded, .fault, .rom_size,
        .complete(), .state_program(), .bios_loaded(), .full_firmware(), .bios9_ready(), .bios7_ready(), .fw_half());

    wire ddr_dl_valid,tail_req,tail_we;
    wire [28:0] ddr_dl_addr;
    wire [26:2] tail_addr;
    wire [31:0] tail_wdata;
    wire [3:0] tail_be;
    reg tail_ack=0;
    reg [2:0] pending=0;
    reg [31:0] line [0:3];
    reg [7:0] divider=0;
    wire ddr_dl_ready=divider[4:1]!=9;
    wire tail_rvalid=pending!=0;
    wire [31:0] tail_rdata=line[pending[1:0]];
    guardian_cart_map mapper(.clk_sys(clk), .rst_sys(reset), .reset_ds(1'b1),
        .cart_download, .dl_addr, .dl_data, .dl_valid, .ddr_dl_ready, .ddr_idle(1'b1),
        .dl_ready, .idle, .ddr_dl_valid, .ddr_dl_addr,
        .cr_req(1'b0), .cr_addr(28'd0), .cr_ack(), .cr_rvalid(), .cr_rdata(),
        .ddr_cr_ack(1'b0), .ddr_cr_rvalid(1'b0), .ddr_cr_rdata(32'd0), .ddr_cr_req(), .ddr_cr_addr(),
        .tail_req, .tail_we, .tail_ack, .tail_rvalid, .tail_rdata,
        .tail_addr, .tail_wdata, .tail_be, .tail_fault);

    wire accept=tail_req && !tail_ack && !tail_rvalid && divider[2:0]!=0;
    assign probe=accept && tail_we && tail_be==4'hf;
    assign write_sd=accept && tail_we && !probe;
    assign write_ddr=ddr_dl_valid && ddr_dl_ready;
    assign offset=write_ddr ? ddr_dl_addr : {2'b0,tail_addr,tail_be[3],1'b0};
    assign payload=write_ddr ? dl_data : tail_be[3] ? tail_wdata[31:16] : tail_wdata[15:0];
    always @(posedge clk) begin
        divider<=divider+1;
        tail_ack<=accept;
        if (accept && tail_we) begin
            if (tail_be[1]) line[tail_addr[3:2]][15:0]<=tail_wdata[15:0];
            if (tail_be[3]) line[tail_addr[3:2]][31:16]<=tail_wdata[31:16];
        end
        if (tail_ack && !tail_we) pending<=4;
        else if (pending!=0) begin
            pending<=pending==7 ? 0 : pending+1'b1;
            if (pending==7) verified<=verified+1;
        end
    end
endmodule
`default_nettype wire
