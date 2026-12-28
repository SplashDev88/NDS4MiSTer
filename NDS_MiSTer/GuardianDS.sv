// SPDX-License-Identifier: GPL-3.0-or-later
// MiSTer integration for GuardianSoul/openfpga-NintendoDS v0.6.0.
// The stock HPS provides files, the OSD, controllers and the initial RTC.
// No DS processor, geometry, pixel or audio work is delegated to Linux.
`default_nettype none
module emu (
    `include "sys/emu_ports.vh"
);
    localparam CONF_STR = {
        "NDS;SS26000000:401000;",
        "D8FS1,NDS,Load *.NDS,28000000;",
        // FC asks stock Main to remember each optional path and stage
        // it on core startup. The picker only appears for missing images.
        // FS1 and the numbered FreeBIOS game kit remain independent.
        "H0D3FC4,BINROM,Load DS firmware;",
        "h0H5D3FC2,BINROM,Load ARM9 BIOS;",
        "h0h5H6D3FC3,BINROM,Load ARM7 BIOS;",
        "h0h5h6D3R[7],Boot DS firmware;",
        "-;",
        "D1R[5],Save state (Alt-F1);",
        "D1R[6],Load state (F1);",
        "O[2:1],Save to SDCard,Immediately,On Open OSD,Off;",
        "-;",
        "O[10:8],Digital Layout,Top/bottom,Large Main,Large Touch,Main,Touch,Side-by-side;",
        "O[11],Analog Screen,Main,Touch;",
        "P1,Display options;",
        "P2,Touch Controls;",
        "O[4],Lid,Open,Closed;",
        "-;",
        "R[0],Reset;",
        "P1O[13:12],Video Rotation,Off,90 CCW,90 CW;",
        "P1O[28:27],Touch Rotation,Normal,90 CCW,90 CW;",
        "H2P1O[14],Screen Order,Main First,Touch First;",
        "h2P1O[14],Screen Order,Normal,Swapped;",
        "P1O[42:40],Screen Gap,8 Pixels,None,16 Pixels,24 Pixels,48 Pixels;",
        "P1O[17],Scaling,Integer Scale,Full Screen;",
        "P1O[19:18],FPS Counter,Off,Simple,Detailed;",
        "P1O[26],Direct Video Target,CRT,Scaler;",
        "D7P1O[20],3D Anti-aliasing,On,Off;",
        "P1O[23:21],3D Resolution,Native,Half Rows,128x96,64x48,Off (test);",
        "D4P1O[25:24],Pixel Grid,Off,Light,Medium,Strong;",
        "P2O[31:29],Right Stick Range,100%,125%,150%,175%,200%;",
        "P2O[34:32],Touchpad Sensitivity,100%,125%,150%,200%,300%,400%;",
        "P2O[35],Left Stick D-pad,On,Off;",
        "I,Save error - check file or SD,Clock/profile storage error,Save interrupted by game load,Invalid NAND header,Check NDS boot files or size;",
        "J1,A,B,X,Y,L,R,Select,Start,Touch,Screen Peek,Blow into Mic,Cycle Video Layout;",
        "jn,A,B,X,Y,L,R,Select,Start,R3,L2,R2,L3;",
        "V,NDS4MiSTer 2.0.1"
    };

    wire clk_sys, clk_mem, clk_2x, clk_sys_e, locked;
    pll pll (.refclk(CLK_50M), .*);
    reg [3:0] lock_sys = 0, lock_mem = 0;
    always @(posedge clk_sys or negedge locked)
        if (!locked) lock_sys <= 0; else lock_sys <= {lock_sys[2:0],1'b1};
    always @(posedge clk_mem or negedge locked)
        if (!locked) lock_mem <= 0; else lock_mem <= {lock_mem[2:0],1'b1};
    wire rst_mem = !lock_mem[3];
    wire rst_sys = !lock_sys[3];

    wire [127:0] status;
    wire [1:0] buttons;
    wire [31:0] joy;
    wire [15:0] stick, left_stick;
    wire [10:0] ps2_key;
    wire peek, mic, cycle_layout, cursor_visible, direct_video;
    wire state_program, state_busy, state_fault, bios_loaded, scene_3d;
    wire full_firmware, bios9_ready, bios7_ready;
    wire [15:0] disable_menu;
    wire [2:0] layout_sel = status[10:8];
    wire [127:0] cycle_status;
    // Main requires consecutive option bits. Move the original two bits
    // without taking Scaling or Screen Order. Clear the old field in the
    // same status request so a later selection of 8 Pixels sticks.
    wire status_poll, startup_press;
    wire [2:0] gap_choice = |status[42:40] ? status[42:40] : {1'b0,status[16:15]};
    reg gap_sent=0;
    wire migrate_gap = status_poll && !status[0] && |status[16:15] && !gap_sent;
    always @(posedge clk_sys) begin
        if (rst_sys) gap_sent <= 0;
        else if (migrate_gap) gap_sent <= 1;
    end
    wire [127:0] requested = cycle_layout ? cycle_status : status;
    wire [127:0] next_status = {requested[127:43],gap_choice,requested[39:17],2'b00,requested[14:0]};
    reg fw_boot=0;
    wire osd_open;
    reg [1:0] osd_sync=0;
    always @(posedge clk_sys) osd_sync <= {osd_sync[0],OSD_STATUS};
    assign osd_open = osd_sync[1];
    wire [24:0] mouse;
    wire [64:0] rtc;
    wire ioctl_download, ioctl_wr, ioctl_wait;
    wire [15:0] ioctl_index, ioctl_dout;
    wire [26:0] ioctl_addr;
    wire [31:0] ioctl_size;
    wire sd_rd, sd_wr, sd_buff_wr, img_readonly;
    wire [1:0] sd_acks, mounts;
    // hps_io pipelines the final sector write past the last SPI strobe.
    // Route it to the acknowledged image even when ACK has just dropped.
    reg [1:0] last_ack=0;
    always @(posedge clk_sys) if (|sd_acks) last_ack<=sd_acks;
    wire [1:0] receiving=|sd_acks ? sd_acks : last_ack;
    wire img_mounted = mounts[0], sd_ack = sd_acks[0];
    wire prefs_rd, prefs_wr, prefs_busy, prefs_fault;
    wire [31:0] prefs_lba;
    wire [15:0] prefs_data;
    wire [7:0] notice;
    wire notify_user;
    wire [63:0] img_size;
    wire [31:0] sd_lba;
    wire [12:0] sd_addr_full;
    wire [7:0] sd_buff_addr = sd_addr_full[7:0];
    wire [15:0] sd_buff_dout, sd_buff_din;
    wire [31:0] lba_bus [0:1];
    wire [5:0] count_bus [0:1];
    wire [15:0] save_bus [0:1];
    assign lba_bus[0] = sd_lba;
    assign count_bus[0] = 6'd0;
    assign save_bus[0] = sd_buff_din;
    assign lba_bus[1] = prefs_lba;
    assign count_bus[1] = 0;
    assign save_bus[1] = prefs_data;
    hps_io #(.CONF_STR(CONF_STR), .WIDE(1), .VDNUM(2)) hps_io (
        .clk_sys, .HPS_BUS, .status, .buttons, .status_poll, .status_in(next_status), .status_set(cycle_layout || migrate_gap),
        .status_menumask(disable_menu), .video_rotated(|status[13:12]),
        .joystick_l_analog_0(left_stick), .ps2_key, .direct_video, .new_vmode(1'b0),
        .info_req(notify_user), .info(notice), .joystick_0(joy), .joystick_r_analog_0(stick),
        .ps2_mouse(mouse), .RTC(rtc), .ioctl_download, .ioctl_index, .ioctl_wr,
        .ioctl_addr, .ioctl_size, .ioctl_dout, .ioctl_wait, .ioctl_upload_req(1'b0), .ioctl_din(16'd0),
        .ioctl_upload_index(8'd0), .sd_rd({prefs_rd,sd_rd}), .sd_wr({prefs_wr,sd_wr}), .sd_ack(sd_acks), .sd_lba(lba_bus),
        .sd_blk_cnt(count_bus), .sd_buff_addr(sd_addr_full), .sd_buff_din(save_bus), .sd_buff_dout,
        .sd_buff_wr, .img_mounted(mounts), .img_readonly, .img_size);

    wire dl_valid, dl_ready, idle, ready, cart_loaded, cart_download, complete, fw_half;
    wire [29:0] dl_addr;
    wire tail_fault;
    wire [15:0] dl_data;
    wire [31:0] rom_size;
    wire file_fault, save_fault, dirty, busy, loading, sv_wr;
    wire [2:0] save_type;
    wire [7:0] save_info;
    wire [20:0] sv_loaded;
    wire save_req, save_we, save_ack, save_rvalid;
    wire [23:2] save_addr, nand_changed_addr;
    wire [1:0] nand_kind;
    wire slot_ready, slot_fault;
    wire [47:0] ds_calendar, rtc_fields;
    wire [2:0] weekday_delta, rtc_weekday;
    wire rtc_edit, fw_put, profile_active;
    wire [8:0] fw_pos;
    wire [7:0] fw_byte;
    wire [31:0] profile_word;
    wire [3:0] save_be;
    wire [31:0] save_wdata, save_rdata;
    wire [11:0] keys;
    wire pen, running, line_start, disp_swap, px_eng, px_valid, pwr_off, stat_late;
    wire [7:0] pen_x, pen_y, px_x, px_line;
    wire [8:0] vcount;
    wire [17:0] px_rgb;
    wire [31:0] snd_late;
    wire [15:0] snd_wait_max;
    wire audio_valid;
    wire [63:0] audio_stats;
    wire [15:0] audio_l, audio_r;

    // No file picker may write the bank the system menu is running from.
    // Loading a cartridge always leaves the menu and selects the game kit.
    guardian_loader loader (.clk(clk_sys), .reset(rst_sys), .fault(file_fault),
        .ioctl_index(fw_boot && ioctl_index!=1 ? 16'hffff : ioctl_index), .*);
    // A dirty transfer is retried only after the game stops writing.
    reg reset_ds=1;
    guardian_cycle layout_button (.direct_video, .clk_sys, .reset_ds, .cycle_layout, .status, .cycle_status);
    // Former menu bits 3 and 39:38 are reserved. Existing saved settings
    // cannot disable automatic writeback or trigger an immediate SD write.
    wire flush;
    guardian_autosave autosave (.reset_ds(reset_ds || cart_download || !cart_loaded || (save_type==0 && !nand_kind)), .*);
    guardian_save saves (.clk(clk_sys), .reset(rst_sys),
        .cart_loaded(cart_loaded && slot_ready && !slot_fault),
        .sd_buff_wr(sd_buff_wr && receiving[0]), .fault(save_fault), .*);
    guardian_profile settings (
        .mount(mounts[1]), .ack(sd_acks[1]), .sd_buff_wr(sd_buff_wr && receiving[1]), .*);
    reg [4:0] previous_errors=0;
    wire [4:0] errors = {file_fault,slot_fault,cart_download && dirty,prefs_fault,save_fault};
    wire [4:0] alerts = errors & ~previous_errors;
    always @(posedge clk_sys) previous_errors<=errors;
    assign notify_user = |alerts;
    assign notice = alerts[4] ? 8'd5 : alerts[3] ? 8'd4 : alerts[2] ? 8'd3 : alerts[1] ? 8'd2 : 8'd1;
    // Wait for the chip and the final write. Restart the DS only, retaining
    // the cartridge, settings and save. The memory controllers keep clocking.
    reg [9:0] settle = 0;
    wire firmware_ready = full_firmware && bios9_ready && bios7_ready;
    wire firmware_busy = state_busy || dirty || busy || prefs_busy || ioctl_download || ioctl_wait;
    reg boot_button = 0;
    wire boot_request = status[7] && !boot_button && firmware_ready && !firmware_busy;
    wire allow_states = state_program && !state_busy && !busy && !status[4] &&
                        !fw_boot && !reset_ds && running;
    // D4 disables the row without changing the user's saved strength.
    // The explicit rectangle flags also drop when no integral zoom fits.
    wire grid_disabled = status[17] || direct_video || !VIDEO_ARX[12] || !VIDEO_ARY[12];
    // Reopen the OSD after a pending write completes. A rejected save
    // must still allow the user to leave the game or replace a bad file.
    wire hold_cart = (dirty && !save_fault) || busy || state_busy || prefs_busy;
    assign disable_menu = {7'b0, hold_cart, |status[23:21], bios7_ready, bios9_ready, grid_disabled, firmware_busy,
        layout_sel==1 || layout_sel==2, !allow_states, full_firmware};
    always @(posedge clk_sys) begin
        boot_button <= status[7];
        if (rst_sys || cart_download || status[0]) fw_boot<=0;
        else if (boot_request) fw_boot<=1;
        if (rst_sys || RESET || status[0] || boot_request || buttons[1] || pwr_off ||
            !ready || tail_fault || (reset_ds && prefs_busy) || !(fw_boot ? firmware_ready : complete) || loading || (reset_ds && !idle)) begin
            settle <= 0;
            reset_ds <= 1;
        end else if (!(&settle)) settle <= settle + 1'b1;
        else reset_ds <= 0;
    end
    guardian_input controls (.left_enabled(!status[35]), .sensitivity(status[34:32]),
        .touch_rotation(status[28:27]), .touch_range(status[31:29]), .*);
    // Ignore the former Show/Hide bits in old NDS.CFG files.
    wire cursor = cursor_visible;

    wire fb_req, fb_we, fb_ack, fb_rvalid;
    wire [18:0] fb_addr;
    wire [63:0] fb_wdata, fb_rdata;
    guardian_core console (.lid(status[4]), .aa_enable(!status[20] && status[23:21]==0),
        .resolution(status[23:21]), .state_save(status[5]), .state_load(status[6]),
        .state_policy(status[2:1]), .*);
    wire frame_swap, fetch, fetch_transpose, fetch_bank, rd_bank, rd_screen;
    wire [7:0] fetch_line_main, fetch_line_touch, rd_x;
    wire [17:0] rd_rgb;
    wire frame_ready, fetch_busy, frame_error;
    guardian_framebuffer framebuffer (.*);
    wire [9:0] x,y,hud_x,hud_y;
    wire [23:0] rgb_in, rgb_out;
    wire [1:0] fps_mode;
    guardian_display video (.frame_ready(frame_ready && running), .rotation(status[13:12]), .swap(status[14]), .gap_sel(gap_choice),
        .full_screen(status[17]), .fps_sel(status[19:18]==3 ? 2'd0 : status[19:18]), .hdmi_w(HDMI_WIDTH), .hdmi_h(HDMI_HEIGHT),
        .arx(VIDEO_ARX), .ary(VIDEO_ARY), .logical_w(GRID_WIDTH), .logical_h(GRID_HEIGHT),
        .rgb({VGA_R,VGA_G,VGA_B}), .hs(VGA_HS), .vs(VGA_VS), .de(VGA_DE), .ce(CE_PIXEL), .*);
    wire [23:0] fps_counts;
    guardian_overlay overlay (.x(hud_x), .y(hud_y), .*);
    guardian_video #(.CRT(1)) analog_video (.reset_ds(reset_ds || !running),
        .layout_sel((status[11]^peek) ? 2'd2 : 2'd1), .single_screen(),
        .rgb(CRT_RGB), .hs(CRT_HS), .vs(CRT_VS), .de(CRT_DE), .ce(CRT_CE), .*);
    assign GAME_LOADING = reset_ds || !frame_ready;
    assign GRID_MODE = grid_disabled ? 2'b00 : status[25:24];
    assign NATIVE_CRT = !direct_video || !status[26];
    assign CLK_VIDEO = clk_sys;
    assign VGA_F1 = 0;
    assign VGA_SL = 0;
    assign VGA_SCALER = 0;
    assign VGA_DISABLE = 0;
    assign HDMI_FREEZE = 0;
    assign HDMI_BLACKOUT = 0;
    assign HDMI_BOB_DEINT = 0;
    guardian_audio audio (
        .clk_sys, .clk_audio(CLK_AUDIO), .rate96(AUDIO_96K),
        .reset_ds(reset_ds || !running), .audio_l, .audio_r, .audio_valid,
        .snd_late, .snd_wait_max, .snapshot(line_start && vcount == 200),
        .audio_stats, .out_l(AUDIO_L), .out_r(AUDIO_R));
    assign AUDIO_S = 1;
    assign AUDIO_MIX = 0;
    assign LED_USER = prefs_busy || prefs_fault || slot_fault || ioctl_download || busy || dirty || tail_fault || file_fault || save_fault || state_busy || state_fault || frame_error;
    assign LED_DISK = 0;
    assign LED_POWER = 0;
    guardian_startup open_menu (
        .clk_sys, .rst_sys, .host_reset(status[0]), .status_poll,
        .busy(ioctl_download || ioctl_wait || prefs_busy || RESET),
        .launching(cart_download || cart_loaded || boot_request || fw_boot),
        .osd_open, .menu_button(buttons[0]), .press(startup_press));
    assign BUTTONS = {1'b0,startup_press};
    assign ADC_BUS = 4'bzzzz;
    assign {SD_SCK, SD_MOSI, SD_CS} = 3'bzzz;
    assign {UART_RTS, UART_TXD, UART_DTR} = 3'd0;
    assign USER_OUT = 7'h7f;
endmodule
`default_nettype wire
