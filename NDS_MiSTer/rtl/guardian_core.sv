// SPDX-License-Identifier: GPL-3.0-or-later
// Board-independent DS with MiSTer memory interfaces. All gameplay is RTL.
`default_nettype none
module guardian_core #(parameter bit MEM_DIRTY = 1'b1) (
    input wire clk_sys, clk_mem, clk_2x, clk_sys_e,
    input wire rst_mem, rst_sys, reset_ds,
    input wire [31:0] rom_size,
    input wire fw_half,
    input wire [7:0] save_info,
    input wire [20:0] sv_loaded,
    output wire sv_wr,
    output wire [2:0] save_type,
    input wire [11:0] keys,
    input wire pen, lid, mic, fw_boot, aa_enable,
    input wire [2:0] resolution,
    input wire fb_req, fb_we,
    input wire [18:0] fb_addr,
    input wire [63:0] fb_wdata,
    output wire fb_ack, fb_rvalid,
    output wire [63:0] fb_rdata,
    input wire busy, cart_download, state_save, state_load, state_program, osd_open,
    input wire [1:0] state_policy,
    input wire [10:0] ps2_key,
    output wire state_busy, state_fault, scene_3d,
    input wire [7:0] pen_x, pen_y,
    input wire [64:0] rtc,
    output wire [15:0] audio_l, audio_r, snd_wait_max,
    output wire audio_valid,
    output wire px_valid, px_eng, disp_swap, line_start,
    output wire [7:0] px_x, px_line,
    output wire [8:0] vcount,
    output wire [17:0] px_rgb,
    output wire running, pwr_off, stat_late,
    output wire [31:0] snd_late,
    input wire dl_valid,
    input wire [29:0] dl_addr,
    output wire tail_fault,
    input wire [15:0] dl_data,
    output wire dl_ready, idle, ready,
    input wire save_req, save_we,
    input wire [23:2] save_addr,
    input wire cart_loaded,
    output wire slot_ready, slot_fault,
    input wire [47:0] ds_calendar,
    input wire [2:0] weekday_delta,
    output wire [47:0] rtc_fields,
    output wire [2:0] rtc_weekday,
    output wire rtc_edit,
    output wire fw_put,
    output wire [8:0] fw_pos,
    output wire [7:0] fw_byte,
    input wire [31:0] profile_word,
    input wire profile_active,
    output wire [1:0] nand_kind,
    output wire [23:2] nand_changed_addr,
    input wire [3:0] save_be,
    input wire [31:0] save_wdata,
    output wire save_ack, save_rvalid,
    output wire [31:0] save_rdata,
    output wire DDRAM_CLK, DDRAM_RD, DDRAM_WE,
    input wire DDRAM_BUSY, DDRAM_DOUT_READY,
    output wire [28:0] DDRAM_ADDR,
    output wire [7:0] DDRAM_BURSTCNT, DDRAM_BE,
    input wire [63:0] DDRAM_DOUT,
    output wire [63:0] DDRAM_DIN,
    inout wire [15:0] SDRAM_DQ,
    output wire [12:0] SDRAM_A,
    output wire [1:0] SDRAM_BA,
    output wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE,
    output wire SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK
);
    // reset_ds can remain high while the loader writes either memory.
    // A soft restart aborts the DS ports but drains accepted DDR reads first.
    reg prev_reset = 1;
    always @(posedge clk_sys) prev_reset <= reset_ds;
    wire restart = reset_ds && !prev_reset;
    wire mr_req, mr_we, mr_n8, mr_n16, mr_w4, mr_ack, mr_wnext, mr_rvalid;
    wire [22:2] mr_addr;
    wire [3:0] mr_be, fr_be, sr_be, vm_be;
    wire [31:0] mr_wdata, mr_rdata, fr_wdata, fr_rdata, sr_rdata, cr_rdata;
    wire fr_req, fr_pre, fr_we, fr_burst, fr_done, fr_last;
    wire [17:2] fr_addr;
    wire sr_req, sr_we, sr_ack, cr_req, cr_ack, cr_rvalid;
    wire [1:0] sr_sel;
    wire [19:2] sr_addr;
    wire [7:0] sr_wd;
    wire [31:4] cr_addr;
    wire vm_req, vm_we, vm_blk, vm_half, vm_tex, vm_ack, vm_rvalid, hurry2d;
    wire [20:2] vm_addr;
    wire [31:0] vm_rdata, vm_wdata, cw_data, rg_rdata, rg_wdata;
    wire cw_valid, cw_cap, cw_ack, rg_wreq, rg_wlast, rg_rreq, rg_hurry;
    wire rg_wack, rg_rack, rg_rvalid, rg_wdrained;
    wire [8:0] rg_wfill, rg_wpcnt;
    wire [23:0] cw_addr, rg_waddr, rg_raddr;
    wire [1:0] cw_he;


    wire [7:0] gx_events;
    assign scene_3d = gx_events[4];
    wire ss_start, ss_load, ss_gone, sst_ack, sst_busy, sst_ok, sst_err, ss_prog;
    wire [11:0] ss_pages;
    wire [3:0] ss_page;
    wire sdss_req, sdss_we, sdss_ack, sdss_rvalid;
    wire vmss_req, vmss_we, vmss_ack, vmss_rvalid;
    wire [22:2] sdss_addr;
    wire [21:2] vmss_addr;
    wire [31:0] sdss_wdata, sdss_rdata, vmss_wdata, vmss_rdata;
    guardian_state states (.running(running && state_program && !lid && !fw_boot), .*);

    // Keep the lower 128 KiB of FR in M10K. The shadow registers and
    // writable state-handler window in the upper half use the DDR FR port.
    wire lower_done, lower_last, upper_done, upper_last;
    wire [31:0] lower_q, upper_q;
    assign fr_done = lower_done || upper_done;
    assign fr_last = lower_last || upper_last;
    assign fr_rdata = upper_done ? upper_q : lower_q;
    wire ddr_dl_ready, ddr_dl_valid, ddr_idle;
    wire [28:0] ddr_dl_addr;
    wire ddr_cr_req, ddr_cr_ack, ddr_cr_rvalid;
    wire [31:4] ddr_cr_addr;
    wire [31:0] ddr_cr_rdata;
    wire tail_req, tail_we, tail_ack, tail_rvalid;
    wire [26:2] tail_addr;
    wire [31:0] tail_wdata, tail_rdata;
    wire [3:0] tail_be;
    guardian_cart_map cartridge_map (.*);
    wire [31:0] nand_base, nand_wdata, nand_rdata, flash_rdata, serial_rdata;
    wire [23:2] nand_addr;
    wire nand_req,nand_we,nand_ack,nand_rvalid;
    wire flash_ack,flash_rvalid,serial_ack,serial_rvalid,spi_changed;
    assign sv_wr = !fw_boot && (|nand_kind ? nand_ack && nand_we : spi_changed);
    assign nand_changed_addr = nand_addr;
    assign save_ack = |nand_kind ? flash_ack : serial_ack;
    assign save_rvalid = |nand_kind ? flash_rvalid : serial_rvalid;
    assign save_rdata = |nand_kind ? flash_rdata : serial_rdata;
    wire mem_req, mem_we, mem_ack, mem_rvalid;
    wire [24:2] mem_addr;
    wire [31:0] mem_wdata, mem_rdata;
    guardian_storage storage (.*);
    // Each 1 MiB slot has a game bank and a menu bank. Bit 19 is
    // outside every DS BIOS/SPI address. Keep the state handler common.
    wire [19:2] boot_addr = {fw_boot && sr_sel!=3, sr_addr[18:2]};
    guardian_ddram ddr (
        .sdss_req(mem_req), .sdss_addr(mem_addr), .sdss_we(mem_we), .sdss_wdata(mem_wdata),
        .sdss_ack(mem_ack), .sdss_rvalid(mem_rvalid), .sdss_rdata(mem_rdata),
        .clk(clk_sys), .reset(rst_sys || restart),
        .mr_req(mr_req && !reset_ds), .cr_req(ddr_cr_req),
        .cr_addr(ddr_cr_addr), .cr_ack(ddr_cr_ack), .cr_rvalid(ddr_cr_rvalid), .cr_rdata(ddr_cr_rdata),
        .dl_valid(ddr_dl_valid), .dl_addr(ddr_dl_addr), .dl_ready(ddr_dl_ready), .idle(ddr_idle),
        .sr_req(sr_req && !reset_ds), .sr_addr(boot_addr), .fr_req(fr_req && fr_addr[17] && !reset_ds),
        .fr_done(upper_done), .fr_last(upper_last), .fr_rdata(upper_q), .*);
    guardian_fram fast_ram (.clk(clk_sys), .reset(reset_ds),
        .fr_req(fr_req && !fr_addr[17]),
        .fr_done(lower_done), .fr_last(lower_last), .fr_rdata(lower_q), .*);
    guardian_sdram sdr (
        .save_req(save_req && !nand_kind), .save_addr(save_addr[19:2]),
        .save_ack(serial_ack), .save_rvalid(serial_rvalid), .save_rdata(serial_rdata),
        .vm_req(vm_req && !reset_ds), .cw_valid(cw_valid && !reset_ds),
        .rg_wreq(rg_wreq && !reset_ds), .rg_rreq(rg_rreq && !reset_ds), .*);


    // Overlay only the two user pages. The loader is still the sole
    // writer of boot files. BIOS and all other SPI reads use DDR.
    wire profile_area = !fw_boot && sr_sel==2 && sr_addr[19:9]=={2'b0,!fw_half,8'hff};
    assign fw_put = sr_req && sr_ack && sr_we && profile_area && !reset_ds;
    assign fw_pos = {sr_addr[8:2],|sr_be[3:2],sr_be[3] || sr_be[1]};
    assign fw_byte = sr_wd;
    wire [31:0] spi_data = profile_active && profile_area ? profile_word : sr_rdata;
    nds_top #(
`include "rtl/profile.svh"
`ifdef ALTERA_RESERVED_QIS
        .BOOTROM("bootrom.mif")
`else
        .BOOTROM("bootrom.hex")
`endif
    ) ds (
        .clk(clk_sys), .clk_cpu(clk_sys), .clk_2x, .clk_sys_e,
        .rst(reset_ds), .rst_3d(reset_ds), .go(!reset_ds),
        .mem_dirty(MEM_DIRTY), .rom_size, .fw_half(!fw_boot && fw_half),
        .save_info(fw_boot ? 8'd0 : save_info), .sv_loaded, .sv_wr(spi_changed), .save_type,
        .nand_kind(fw_boot ? 2'd0 : nand_kind), .nand_base, .nand_req, .nand_we, .nand_addr, .nand_wdata, .nand_ack, .nand_rvalid, .nand_rdata,
        .keys, .lid, .pen, .mic, .aa_enable, .resolution, .diag_g_ev(gx_events), .pen_x, .pen_y, .rs_pend(1'b0),
        .rtc_valid(1'b1), .rtc_date({8'h20,ds_calendar[47:24]}),
        .rtc_time({8'd0,ds_calendar[23:0]}), .rtc_fields, .rtc_edit, .rtc_weekday, .weekday_delta,
        .rtc_fw_we(1'b0), .rtc_fw_d(16'd0), .k1_dh(16'd0), .k1_q(),
        .k1_sel(3'd0), .fw_boot, .chen(1'b0),
        .wx_ack(1'b0), .wx_rdata(32'd0), .wx_irq(1'b0),
        .clk_74a(clk_sys), .ss_start, .ss_load, .ss_rn(!reset_ds),
        .ss_other(1'b1), .ss_tsv(1'b0), .ss_tack(1'b0), .ss_fls(1'b0),
        .ss_prq(1'b0), .ss_gone, .ss_svw(busy),
        .ss_page, .ss_pages, .sst_ack, .sst_busy, .sst_ok, .sst_err, .ss_prog,
        .gba_on(1'b0), .gba_ext(1'b0), .gbx_ack(1'b0),
        .mr_req, .mr_we, .mr_n8, .mr_n16, .mr_w4, .mr_ack, .mr_wnext, .mr_rvalid,
        .mr_addr, .mr_be, .mr_wdata, .mr_rdata,
        .fr_req, .fr_pre, .fr_we, .fr_burst, .fr_addr, .fr_be, .fr_wdata,
        .fr_done, .fr_last, .fr_rdata,
        .sr_req, .sr_we, .sr_sel, .sr_addr, .sr_wd, .sr_be, .sr_ack, .sr_rdata(spi_data),
        .cr_req, .cr_addr, .cr_ack, .cr_rvalid, .cr_rdata(fw_boot ? 32'hffffffff : cr_rdata),
        .vm_req, .vm_we, .vm_blk, .vm_half, .vm_tex, .vm_ack, .vm_rvalid,
        .vm_addr, .vm_be, .vm_wdata, .vm_rdata, .hurry2d,
        .cw_valid, .cw_cap, .cw_addr, .cw_data, .cw_he, .cw_ack,
        .rg_wreq, .rg_wlast, .rg_rreq, .rg_hurry, .rg_wack, .rg_rack, .rg_rvalid,
        .rg_wdrained, .rg_wfill, .rg_wpcnt, .rg_waddr, .rg_raddr, .rg_rdata, .rg_wdata,
        .aud_valid(audio_valid), .aud_l(audio_l), .aud_r(audio_r),
        .snd_wait_max, .snd_late, .px_valid, .px_eng, .px_x, .px_line,
        .px_rgb, .line_start, .vcount, .disp_swap, .stat_late, .running, .pwr_off);
endmodule
`default_nettype wire
