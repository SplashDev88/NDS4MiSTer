// SPDX-License-Identifier: MIT
// Adapted from GuardianSoul's openfpga-NintendoDS v0.6.0 core_top_ds.sv.
// Keep both clocks on the same PLL, edge-aligned, clk_mem:clk_sys = 3:2.
// rst_mem and rst_sys initialize the controller. reset_ds abandons a
// partial ring block while allowing save transfers and FIFO drain.
`default_nettype none
module guardian_sdram (
    input  wire clk_sys, clk_mem, rst_sys, rst_mem, reset_ds,
    output wire ready,

    // Cartridge data in SDRAM bytes 16..128 MiB. Word address bit
    // 26 selects the high chip, held through the same CDC as its data.
    input wire tail_req, tail_we,
    input wire [26:2] tail_addr,
    input wire [31:0] tail_wdata,
    input wire [3:0] tail_be,
    output wire tail_ack, tail_rvalid,
    output wire [31:0] tail_rdata,

    input  wire vm_req, vm_we, vm_blk, vm_half, vm_tex, hurry2d,
    input  wire [20:2] vm_addr,
    input  wire [3:0]  vm_be,
    input  wire [31:0] vm_wdata,
    output wire vm_ack, vm_rvalid,
    output wire [31:0] vm_rdata,

    input  wire cw_valid, cw_cap,
    input  wire [23:0] cw_addr,
    input  wire [31:0] cw_data,
    input  wire [1:0]  cw_he,
    output wire cw_ack,

    input  wire rg_wreq, rg_wlast, rg_rreq, rg_hurry,
    input  wire [23:0] rg_waddr, rg_raddr,
    input  wire [31:0] rg_wdata,
    output wire rg_wack, rg_rack, rg_rvalid, rg_wdrained,
    output wire [31:0] rg_rdata,
    output wire [8:0]  rg_wfill, rg_wpcnt,

    // A word within the 1 MiB save. Hold each request through save_ack.
    // Read data follows on save_rvalid. Writes respect byte enables.
    input  wire save_req, save_we,
    input  wire [19:2] save_addr,
    input  wire [3:0]  save_be,
    input  wire [31:0] save_wdata,
    output wire save_ack, save_rvalid,
    output wire [31:0] save_rdata,

    // The ARM save program selects a 512 KiB page (8..15) through
    // VRAM. The MiSTer state copier sees the entire 4 MiB linearly.
    input  wire [3:0] ss_page,
    input  wire vmss_req, vmss_we,
    input  wire [21:2] vmss_addr,
    input  wire [31:0] vmss_wdata,
    output wire vmss_ack, vmss_rvalid,
    output wire [31:0] vmss_rdata,

    inout  wire [15:0] SDRAM_DQ,
    output wire [12:0] SDRAM_A,
    output wire [1:0]  SDRAM_BA,
    output wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE,
    output wire SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK
);
    wire mem_ready;
    nds_sync sync_ready (.clk(clk_sys), .d(mem_ready), .q(ready));
    wire reset = !ready || rst_sys;

    // Port 0 replaces the Pocket scanout client and carries four-word lines
    // for the cartridge. Ports 1 and 2 retain the order of
    // Pocket ports 2 and 6, including the urgent 3D ring override.
    // Port 3 exports/imports states at lower priority than both.
    wire [3:0] valid, take, we, w_valid, r_valid;
    wire [95:0] addr;
    wire [127:0] wdata;
    wire [15:0] n, be;
    wire [31:0] w_data, r_data;
    wire cart_chip;
    nds_sdram_xport #(.QW(4), .SHARED(1), .RREG(0)) x_cart (
        .clk_sys, .clk_mem, .reset(reset), .s_req(tail_req), .s_we(tail_we),
        .s_quad(!tail_we), .s_half(1'b0), .s_hot(tail_addr[26]),
        .s_addr(tail_addr[25:2]), .s_wdata(tail_wdata), .s_be(tail_be),
        .s_ack(tail_ack), .s_rvalid(tail_rvalid), .s_rdata(tail_rdata),
        .m_valid(valid[0]), .m_nx(), .m_hot(cart_chip), .m_we(we[0]),
        .m_addr(addr[23:0]), .m_n(n[3:0]), .m_wdata(wdata[31:0]), .m_be(be[3:0]),
        .m_take(take[0]), .w_valid(r_valid[0]), .w_data(r_data));

    // VRAM, the DS card's save chip and MiSTer save transfers share ONE
    // ordered port. All accesses to a particular save byte therefore see
    // preceding writes, even when an upstream xport ack is posted. The
    // separate write-chain FIFO below contains no save data. Drain prior
    // VRAM read responses before accepting a save word. A registered turn
    // lets the port service a save amid a continuous stream of texel reads.
    wire v_req, v_we, v_quad, v_ack, v_rvalid, tex_hot;
    wire [23:0] v_addr;
    wire [31:0] v_wdata;
    wire [3:0]  v_be;
    nds_vm_split #(.BASE_W(24'd0), .OCT(1)) split (
        .clk(clk_sys), .reset(reset), .vm_req, .vm_we, .vm_blk, .vm_addr,
        .vm_be, .vm_wdata, .vm_ack, .vm_rvalid, .vm_rdata,
        .s_req(v_req), .s_we(v_we), .s_quad(v_quad), .s_addr(v_addr),
        .s_wdata(v_wdata), .s_be(v_be), .s_ack(v_ack),
        .s_rvalid(v_rvalid), .s_rdata(r_data));

    reg save_turn = 0, owner = 0, owner_read = 0, reading_save = 0;
    reg [5:0] remaining = 0;
    wire x_ack;
    assign save_ack = owner && x_ack;
    assign v_ack = !owner && x_ack;
    assign save_rvalid = reading_save && r_valid[1];
    assign save_rdata = r_data;
    assign v_rvalid = !reading_save && r_valid[1];
    wire [5:0] incoming = v_ack && !v_we ? (v_quad ? (vm_half ? 6'd4 : 6'd8) : 6'd1) : 6'd0;
    always @(posedge clk_sys) begin
        if (reset) begin
            save_turn <= 0;
            owner <= 0;
            owner_read <= 0;
            reading_save <= 0;
            remaining <= 0;
        end else begin
            owner <= save_turn; // xport pulses ack one cycle after sampling
            owner_read <= !save_we;
            // An SD unmount can cancel a request before acceptance.
            if (save_ack || !save_req) save_turn <= 0;
            else if (!reading_save) save_turn <= 1;
            if (save_ack && owner_read) reading_save <= 1;
            if (save_rvalid) reading_save <= 0;
            remaining <= remaining + incoming - {5'd0, v_rvalid};
        end
    end

    wire [23:0] page_offset = {3'd0,ss_page,17'd0};
    nds_sdram_xport #(.QW(8), .SHARED(1), .RREG(0)) x_vram (
        .clk_sys, .clk_mem, .reset(reset),
        .s_req(save_turn ? save_req && remaining == 0 : v_req),
        .s_we(save_turn ? save_we : v_we), .s_quad(!save_turn && v_quad),
        .s_half(vm_half), .s_hot(!save_turn && vm_tex),
        .s_addr(save_turn ? {5'd0, 1'b1, save_addr} : v_addr | page_offset),
        .s_wdata(save_turn ? save_wdata : v_wdata), .s_be(save_turn ? save_be : v_be),
        .s_ack(x_ack), .s_rvalid(), .s_rdata(),
        .m_valid(valid[1]), .m_nx(), .m_hot(tex_hot), .m_we(we[1]),
        .m_addr(addr[47:24]), .m_n(n[7:4]), .m_wdata(wdata[63:32]), .m_be(be[7:4]),
        .m_take(take[1]), .w_valid(r_valid[1]), .w_data(r_data));

    nds_sdram_xport #(.QW(8), .SHARED(1), .RREG(0)) x_ring (
        .clk_sys, .clk_mem, .reset(reset), .s_req(rg_rreq), .s_we(1'b0),
        .s_quad(1'b1), .s_half(1'b0), .s_hot(1'b0), .s_addr(rg_raddr),
        .s_wdata(32'd0), .s_be(4'hf), .s_ack(rg_rack), .s_rvalid(rg_rvalid),
        .s_rdata(rg_rdata), .m_valid(valid[2]), .m_nx(), .m_hot(),
        .m_we(we[2]), .m_addr(addr[71:48]), .m_n(n[11:8]),
        .m_wdata(wdata[95:64]), .m_be(be[11:8]), .m_take(take[2]),
        .w_valid(r_valid[2]), .w_data(r_data));

    nds_sdram_xport #(.QW(8), .SHARED(1), .RREG(0)) x_state (
        .clk_sys, .clk_mem, .reset(reset), .s_req(vmss_req), .s_we(vmss_we),
        .s_quad(1'b0), .s_half(1'b0), .s_hot(1'b0), .s_addr({4'b0001,vmss_addr}),
        .s_wdata(vmss_wdata), .s_be(4'hf), .s_ack(vmss_ack),
        .s_rvalid(vmss_rvalid), .s_rdata(vmss_rdata),
        .m_valid(valid[3]), .m_nx(), .m_hot(), .m_we(we[3]),
        .m_addr(addr[95:72]), .m_n(n[15:12]), .m_wdata(wdata[127:96]),
        .m_be(be[15:12]), .m_take(take[3]), .w_valid(r_valid[3]), .w_data(r_data));

    nds_sdram_words #(.N(4), .SEL(4'b1111), .A(4), .RS(1)) words_sys (
        .clk_mem, .w_valid, .w_data, .rclk(clk_sys), .o_valid(r_valid), .o_data(r_data));

    // A ring block of up to eight words is indivisible. Prioritize a
    // waiting display capture before the next block. At 192 entries give
    // the FIFO time to drain below 97 before starting another ring block.
    reg [2:0] ring_count = 0;
    reg capture_first = 0, fifo_hot = 0;
    wire full, fifo_valid, pop;
    wire [57:0] head;
    assign rg_wack = !reset && !full && rg_wreq &&
                     (ring_count != 0 || (!fifo_hot && !capture_first));
    assign cw_ack = !reset && !full && cw_valid && ring_count == 0 &&
                    (capture_first || !rg_wreq);
    always @(posedge clk_sys) begin
        capture_first <= !reset && !reset_ds && cw_cap;
        fifo_hot <= !reset && (rg_wfill >= 9'd192 || (fifo_hot && rg_wfill > 9'd96));
        if (reset || reset_ds) ring_count <= 0;
        else if (rg_wack) ring_count <= rg_wlast ? 3'd0 : ring_count + 1'b1;
    end

    nds_dcfifo #(.W(58), .A(8)) writes (
        .wclk(clk_sys), .wreset(reset), .wr(cw_ack || rg_wack),
        .wdata(rg_wack ? {2'b11, rg_waddr, rg_wdata} : {cw_he, cw_addr | page_offset, cw_data}),
        .full(full), .wempty(rg_wdrained), .wfill(rg_wfill), .wpcnt(rg_wpcnt),
        .overflow(), .rclk(clk_mem), .rd(pop), .valid(fifo_valid), .rdata(head));

    wire [2:0] urgent;
    nds_sync #(.W(3)) sync_deadlines (
        .clk(clk_mem), .d({fifo_hot, rg_hurry, hurry2d}), .q(urgent));

    // A12/A11 carry row bits during ACTIVATE, DQM during column commands.
    // The controller schedules high-row ACTIVATE outside any read return.
    wire [12:0] pin_addr;
    assign SDRAM_A = {SDRAM_DQMH, SDRAM_DQML, pin_addr[10:0]};
    nds_sdram_bus #(.N(4), .OPEN(1), .OUT_REG(1), .HURRY(1), .OB_M10K(0),
                    .WREG(0), .RV(2), .HOT(1), .BMAP(1), .AHEAD(1), .RT_LFSR(1)) bus (
        .clk(clk_mem), .init(rst_mem), .ready(mem_ready), .cart_chip, .SDRAM_nCS,
        .m_hurry({1'b0, urgent[1], urgent[0] || tex_hot, 1'b0}),
        .m_cut(4'b0111), .m_first(4'b0100), .m_hotw(4'b0000),
        .m_valid(valid), .m_nx0(1'b0), .m_nx(4'd0), .m_we(we), .m_addr(addr),
        .m_n(n), .m_wdata(wdata), .m_be(be), .m_take(take), .w_valid, .w_data,
        .ref_late(), .bw_hot(urgent[2]), .bw_valid(fifo_valid), .bw_addr(head[55:32]),
        .bw_data(head[31:0]), .bw_he(head[57:56]), .bw_read(pop),
        .SDRAM_DQ, .SDRAM_A(pin_addr), .SDRAM_BA, .SDRAM_DQML, .SDRAM_DQMH,
        .SDRAM_nWE, .SDRAM_nRAS, .SDRAM_nCAS, .SDRAM_CKE, .SDRAM_CLK);
endmodule
`default_nettype wire
