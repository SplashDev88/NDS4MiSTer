//============================================================================
//
//  MiSTer hardware abstraction module
//  (c)2017-2020 Alexey Melnikov
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//  You should have received a copy of the GNU General Public License along
//  with this program; if not, write to the Free Software Foundation, Inc.,
//  51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
//
//============================================================================

module sys_top
(
	/////////// CLOCK //////////
	input         FPGA_CLK1_50,
	input         FPGA_CLK2_50,
	input         FPGA_CLK3_50,

	//////////// HDMI //////////
	output        HDMI_I2C_SCL,
	inout         HDMI_I2C_SDA,

	output        HDMI_MCLK,
	output        HDMI_SCLK,
	output        HDMI_LRCLK,
	output        HDMI_I2S,

	output        HDMI_TX_CLK,
	output        HDMI_TX_DE,
	output [23:0] HDMI_TX_D,
	output        HDMI_TX_HS,
	output        HDMI_TX_VS,
	
	input         HDMI_TX_INT,

	//////////// SDR ///////////
	output [12:0] SDRAM_A,
	inout  [15:0] SDRAM_DQ,
	output        SDRAM_DQML,
	output        SDRAM_DQMH,
	output        SDRAM_nWE,
	output        SDRAM_nCAS,
	output        SDRAM_nRAS,
	output        SDRAM_nCS,
	output  [1:0] SDRAM_BA,
	output        SDRAM_CLK,
	output        SDRAM_CKE,

`ifdef MISTER_DUAL_SDRAM
	////////// SDR #2 //////////
	output [12:0] SDRAM2_A,
	inout  [15:0] SDRAM2_DQ,
	output        SDRAM2_nWE,
	output        SDRAM2_nCAS,
	output        SDRAM2_nRAS,
	output        SDRAM2_nCS,
	output  [1:0] SDRAM2_BA,
	output        SDRAM2_CLK,

`else
	//////////// VGA ///////////
	output  [5:0] VGA_R,
	output  [5:0] VGA_G,
	output  [5:0] VGA_B,
	inout         VGA_HS,
	output		  VGA_VS,
	input         VGA_EN,  // active low

	/////////// AUDIO //////////
	output		  AUDIO_L,
	output		  AUDIO_R,
	output		  AUDIO_SPDIF,

	//////////// SDIO ///////////
	inout   [3:0] SDIO_DAT,
	inout         SDIO_CMD,
	output        SDIO_CLK,

	//////////// I/O ///////////
	output        LED_USER,
	output        LED_HDD,
	output        LED_POWER,
	input         BTN_USER,
	input         BTN_OSD,
	input         BTN_RESET,
`endif

	////////// I/O ALT /////////
	output        SD_SPI_CS,
	input         SD_SPI_MISO,
	output        SD_SPI_CLK,
	output        SD_SPI_MOSI,

	inout         SDCD_SPDIF,
	output        IO_SCL,
	inout         IO_SDA,

	////////// ADC //////////////
	output        ADC_SCK,
	input         ADC_SDO,
	output        ADC_SDI,
	output        ADC_CONVST,

	////////// MB KEY ///////////
	input   [1:0] KEY,

	////////// MB SWITCH ////////
	input   [3:0] SW,

	////////// MB LED ///////////
	output  [7:0] LED,

	///////// USER IO ///////////
	inout   [6:0] USER_IO
);

//////////////////////  Secondary SD  ///////////////////////////////////
wire SD_CS, SD_CLK, SD_MOSI, SD_MISO, SD_CD;

`ifndef MISTER_DUAL_SDRAM
	wire   sd_cd       = SDCD_SPDIF & ~SW[2]; // SW[2]=ON workaround for faulty boards without SD card detect pin.
	assign SD_CD       = mcp_en ? mcp_sdcd : sd_cd;
	assign SD_MISO     = SD_CD | (mcp_en ? SD_SPI_MISO : (VGA_EN | SDIO_DAT[0]));
	assign SD_SPI_CS   = mcp_en ?  (mcp_sdcd  ? 1'bZ : SD_CS) : (sog & ~cs1 & ~VGA_EN) ? 1'b1 : 1'bZ;
	assign SD_SPI_CLK  = (~mcp_en | mcp_sdcd) ? 1'bZ : SD_CLK;
	assign SD_SPI_MOSI = (~mcp_en | mcp_sdcd) ? 1'bZ : SD_MOSI;
	assign {SDIO_CLK,SDIO_CMD,SDIO_DAT} = av_dis ? 6'bZZZZZZ : (mcp_en | sd_cd) ? {vga_g,vga_r,vga_b} : {SD_CLK,SD_MOSI,SD_CS,3'bZZZ};
`else
	assign SD_CD       = mcp_sdcd;
	assign SD_MISO     = mcp_sdcd | SD_SPI_MISO;
	assign SD_SPI_CS   = mcp_sdcd ? 1'bZ : SD_CS;
	assign SD_SPI_CLK  = mcp_sdcd ? 1'bZ : SD_CLK;
	assign SD_SPI_MOSI = mcp_sdcd ? 1'bZ : SD_MOSI;
`endif

//////////////////////  LEDs/Buttons  ///////////////////////////////////

reg [7:0] led_overtake = 0;
reg [7:0] led_state    = 0;

wire led_p =  led_power[1] ? ~led_power[0] : 1'b0;
wire led_d =  led_disk[1]  ? ~led_disk[0]  : ~(led_disk[0] | gp_out[29]);
wire led_u = ~led_user;
wire led_locked;

//LEDs on de10-nano board
assign LED = (led_overtake & led_state) | (~led_overtake & {1'b0,led_locked,1'b0, ~led_p, 1'b0, ~led_d, 1'b0, ~led_u});

wire [2:0] mcp_btn;
wire       mcp_sdcd;
wire       mcp_en;
wire       mcp_mode;
mcp23009 mcp23009
(
	.clk(FPGA_CLK2_50),

	.btn(mcp_btn),
	.led({led_p, led_d, led_u}),
	.flg_sd_cd(mcp_sdcd),
	.flg_present(mcp_en),
	.flg_mode(mcp_mode),

	.scl(IO_SCL),
	.sda(IO_SDA)
);

wire io_dig = mcp_en ? mcp_mode : SW[3];

`ifndef MISTER_DUAL_SDRAM
	wire   av_dis    = io_dig | VGA_EN;
	assign LED_POWER = av_dis ? 1'bZ : mcp_en ? de1          : led_p ? 1'bZ : 1'b0;
	assign LED_HDD   = av_dis ? 1'bZ : mcp_en ? (sog & ~cs1) : led_d ? 1'bZ : 1'b0;
	//assign LED_USER  = av_dis ? 1'bZ : mcp_en ? ~vga_tx_clk  : led_u ? 1'bZ : 1'b0;
	assign LED_USER  = VGA_TX_CLK;
	wire   BTN_DIS   = VGA_EN;
`else
	wire   BTN_RESET = 1'b1;
	wire   BTN_OSD   = 1'b1;
	wire   BTN_USER  = 1'b1;
	wire   BTN_DIS   = 1'b1;
`endif

reg BTN_EN = 0;
reg [25:0] btn_timeout = 0;
initial btn_timeout = 0;
always @(posedge FPGA_CLK2_50) begin
	reg btn_up = 0;
	reg btn_en = 0;

	btn_up <= BTN_RESET & BTN_OSD & BTN_USER;
	if(~reset & btn_up & ~&btn_timeout) btn_timeout <= btn_timeout + 1'd1;
	btn_en <= ~BTN_DIS;
	BTN_EN <= &btn_timeout & btn_en;
end

wire btn_r = (mcp_en | SW[3]) ? mcp_btn[1] : (BTN_EN & ~BTN_RESET);
wire btn_o = (mcp_en | SW[3]) ? mcp_btn[2] : (BTN_EN & ~BTN_OSD  );
wire btn_u = (mcp_en | SW[3]) ? mcp_btn[0] : (BTN_EN & ~BTN_USER );

reg btn_user, btn_osd;
always @(posedge FPGA_CLK2_50) begin
	integer div;
	reg [7:0] deb_user;
	reg [7:0] deb_osd;

	div <= div + 1'b1;
	if(div > 100000) div <= 0;

	if(!div) begin
		deb_user <= {deb_user[6:0], btn_u | ~KEY[1]};
		if(&deb_user) btn_user <= 1;
		if(!deb_user) btn_user <= 0;

		deb_osd <= {deb_osd[6:0], btn_o | ~KEY[0]};
		if(&deb_osd) btn_osd <= 1;
		if(!deb_osd) btn_osd <= 0;
	end
end

/////////////////////////  HPS I/O  /////////////////////////////////////

// gp_in[31] = 0 - quick flag that FPGA is initialized (HPS reads 1 when FPGA is not in user mode)
//                 used to avoid lockups while JTAG loading
wire [31:0] gp_in = {1'b0, btn_user | btn[1], btn_osd | btn[0], io_dig, 7'd0, ~HDMI_TX_INT, io_ver, io_ack, io_wide, io_dout | io_dout_sys};
wire [31:0] gp_out;

wire  [1:0] io_ver = 1; // 0 - obsolete. 1 - optimized HPS I/O. 2,3 - reserved for future.
wire        io_wait;
wire        nds_osd_wait;
`ifdef MISTER_HDMI_ONLY
assign nds_osd_wait = 1'b0;
`elsif NDS_HDMI_SCALER_ONLY
assign nds_osd_wait = 1'b0;
`endif
wire        io_wide;
wire [15:0] io_dout;
wire [15:0] io_din = gp_outr[15:0];
wire        io_clk = gp_outr[17];
wire        io_ss0 = gp_outr[18];
wire        io_ss1 = gp_outr[19];
wire        io_ss2 = gp_outr[20];

`ifndef MISTER_DEBUG_NOHDMI
	wire io_osd_hdmi = io_ss1 & ~io_ss0;
`endif

wire io_fpga     = ~io_ss1 & io_ss0;
wire io_uio      = ~io_ss1 & io_ss2;

reg  io_ack;
reg  rack;
wire io_strobe = ~rack & io_clk;

always @(posedge clk_sys) begin
	if(~(io_wait | vs_wait | nds_osd_wait) | io_strobe) begin
		rack <= io_clk;
		io_ack <= rack;
	end
end

reg [31:0] gp_outr;
always @(posedge clk_sys) begin
	reg [31:0] gp_outd;
	gp_outr <= gp_outd;
	gp_outd <= gp_out;
end

`ifdef MISTER_DUAL_SDRAM
	wire  [7:0] core_type  = 'hA8; // generic core, dual SDRAM.
`else
	wire  [7:0] core_type  = 'hA4; // generic core.
`endif

// HPS will not communicate to core if magic is different
wire [31:0] core_magic = {24'h5CA623, core_type};

cyclonev_hps_interface_mpu_general_purpose h2f_gp
(
	.gp_in({~gp_out[31] ? core_magic : gp_in}),
	.gp_out(gp_out)
);


reg [15:0] cfg;
reg        cfg_set      = 0;
// Explicit standalone target, not inferred from a saved layout/CRT status.
// Default off until a compatible host selects CRT through command 0x48.
reg        nds_dv1_crt_target = 0;

`ifdef NDS_HDMI_SCALER_ONLY
	wire    vga_fb       = 0;
	wire    direct_video = 0;
`elsif MISTER_HDMI_ONLY
	wire    vga_fb       = 0;
	wire    direct_video = 0;
`elsif MISTER_DEBUG_NOHDMI
	wire    vga_fb       = 0;
	wire    direct_video = 1;
`else
	wire    vga_fb       = cfg[12] | vga_force_scaler;
	wire    direct_video = cfg[10];
`endif

wire       audio_96k    = cfg[6];
wire       csync_en     = cfg[3];
`ifdef MISTER_HDMI_ONLY
wire nds_dv1_native_osd = 1'b0;
`elsif NDS_HDMI_SCALER_ONLY
wire nds_dv1_native_osd = 1'b0;
`else
// CONF_DVI and CONF_DIRECT_VIDEO2 must retain the legacy menu sampling.
wire nds_dv1_native_osd = direct_video && !cfg[7] && !cfg[13] &&
                          !vga_fb && (nds_split_active || vga_scaler);
`endif
`ifdef MISTER_HDMI_ONLY
wire nds_dv1_side_native_menu = 1'b0;
`elsif NDS_HDMI_SCALER_ONLY
wire nds_dv1_side_native_menu = 1'b0;
`elsif NDS_TATE
wire nds_dv1_side_native_menu = nds_dv1_native_osd &&
    tate_source_width > 10'd320 && tate_source_height <= 10'd240 && !nds_dv1_present;
`else
wire nds_dv1_side_native_menu = 1'b0;
`endif
`ifndef MISTER_DUAL_SDRAM
	`ifdef NDS_HDMI_SCALER_ONLY
	wire sog = 1'b0;
	`elsif MISTER_HDMI_ONLY
	wire sog = 1'b0;
	`else
	wire io_osd_vga         = io_ss1 & ~io_ss2;
	wire forced_scandoubler = cfg[4];
	wire ypbpr_en           = cfg[5];
	wire sog                = cfg[9];
	`ifdef MISTER_DEBUG_NOHDMI
		wire vga_scaler   = 0;
	`else
		wire vga_scaler   = cfg[2] | vga_force_scaler;
	`endif
	`endif
`endif

reg        cfg_custom_t = 0;
reg  [5:0] cfg_custom_p1;
reg [31:0] cfg_custom_p2;

reg  [4:0] vol_att;
initial vol_att = 5'b11111;
reg  [1:0] vol_boost = 0;

reg  [11:0] coef_addr;
reg  [9:0] coef_data;
reg        coef_wr = 0;

wire[12:0] ARX, ARY;
reg [11:0] VSET = 0, HSET = 0;
reg        FREESCALE = 0;
reg  [2:0] scaler_flt;
reg        lowlat = 0;
reg        cfg_done = 0;

reg        vs_wait = 0;
reg [11:0] vs_line = 0;

reg        scaler_out = 0;
reg        vrr_mode = 0;
wire       hdmi_blackout;

reg [31:0] aflt_rate = 7056000;
reg [39:0] acx  = 4258969;
reg  [7:0] acx0 = 3;
reg  [7:0] acx1 = 3;
reg  [7:0] acx2 = 1;
reg [23:0] acy0 = -24'd6216759;
reg [23:0] acy1 =  24'd6143386;
reg [23:0] acy2 = -24'd2023767;
reg        areset = 0;
reg [12:0] arc1x = 0;
reg [12:0] arc1y = 0;
reg [12:0] arc2x = 0;
reg [12:0] arc2y = 0;
reg [15:0] io_dout_sys;
`ifdef NDS_PIXEL_GRID
reg [1:0] nds_pixel_grid_strength = 0;
wire nds_pixel_grid_mode = !direct_video && !HDMI_PR &&
    ((WIDTH == 1280 && HEIGHT == 720) || (WIDTH == 1920 && HEIGHT == 1080));
`endif

always@(posedge clk_sys) begin
	reg  [7:0] cmd;
	reg        has_cmd;
	reg  [7:0] cnt = 0;
	reg        vs_d0,vs_d1,vs_d2;
	reg  [4:0] acx_att;
	reg  [7:0] fb_crc;
	reg  [1:0] sl_r;

	coef_wr <= 0;
	sl_r <= FB_EN ? 2'b00 : scanlines;

`ifndef MISTER_DEBUG_NOHDMI
	`ifndef MISTER_DISABLE_SHADOWMASK
	shadowmask_wr <= 0;
	`endif
`endif

	if(~io_uio) begin
		has_cmd <= 0;
		cmd <= 0;
		areset <= 0;
		acx_att <= 0;
		acx <= acx >> acx_att;
		io_dout_sys <= 0;
	end
	else
	if(io_strobe) begin
		io_dout_sys <= 0;
		if(!has_cmd) begin
			has_cmd <= 1;
			cmd <= io_din[7:0];
			cnt <= 0;
			if(io_din[7:0] == 'h30) vs_wait <= 1;
			if(io_din[7:0] == 'h39) begin
				aflt_rate <= 7056000;
				acx  <= 4258969;
				acx0 <= 3;
				acx1 <= 3;
				acx2 <= 1;
				acy0 <= -24'd6216759;
				acy1 <=  24'd6143386;
				acy2 <= -24'd2023767;
				areset <= 1;
				io_dout_sys <= 'b11;
			end
			if(io_din[7:0] == 'h20) io_dout_sys <= 'b11;
`ifdef MISTER_DISABLE_ADAPTIVE
			if(io_din[7:0] == 'h2B) io_dout_sys <= {fb_en, sl_r, 4'b0110};
`else
			if(io_din[7:0] == 'h2B) io_dout_sys <= {fb_en, sl_r, 4'b0111};
`endif
			if(io_din[7:0] == 'h2F) io_dout_sys <= 1;
			if(io_din[7:0] == 'h3E) io_dout_sys <= 1;
`ifndef MISTER_DEBUG_NOHDMI
			if(io_din[7:0] == 'h40) io_dout_sys <= fb_crc;
`endif
			if(io_din[7:0] == 'h42) io_dout_sys <= {1'b1, frame_cnt};
			if(io_din[7:0] == 'h44) io_dout_sys <= 1;
`ifdef NDS_PIXEL_GRID
            if(io_din[7:0] == 'h4A) io_dout_sys <= 16'h5047; // Pixel Grid ABI v1
`endif
`ifdef NDS_NATIVE_OUTPUTS
			// Read-only standalone display handoff: use the actual Main-loaded
			// flags, including alternate INI selection and per-core overrides.
			if(io_din[7:0] == 'h46) io_dout_sys <= 16'h4456;
			if(io_din[7:0] == 'h48) io_dout_sys <= 16'h5943; // YC target ABI v1
`endif
		end
		else begin
			cnt <= cnt + 1'd1;
			if(cmd == 1) begin
				cfg <= io_din;
				cfg_set <= 1;
				scaler_out <= 1;
			end
			if(cmd == 'h20) begin
				cfg_set <= 0;
				if(cnt<8) begin
					case(cnt[2:0])
						0: {HDMI_PR,vrr_mode,WIDTH} <= {io_din[15:14], io_din[11:0]};
						1: HFP    <= io_din[11:0];
						2: HS     <= {io_din[15], io_din[11:0]};
						3: HBP    <= io_din[11:0];
						4: HEIGHT <= io_din[11:0];
						5: VFP    <= io_din[11:0];
						6: VS     <= {io_din[15],io_din[11:0]};
						7: VBP    <= io_din[11:0];
					endcase
`ifndef MISTER_DEBUG_NOHDMI
					if(cnt == 1) begin
						cfg_custom_p1 <= 0;
						cfg_custom_p2 <= 0;
						cfg_custom_t <= ~cfg_custom_t;
					end
				end
				else begin
					if(cnt[1:0]==0) cfg_custom_p1 <= io_din[5:0];
					if(cnt[1:0]==1) cfg_custom_p2[15:0]  <= io_din;
					if(cnt[1:0]==2) begin
						cfg_custom_p2[31:16] <= io_din;
						cfg_custom_t <= ~cfg_custom_t;
						cnt[2:0] <= 3'b100;
					end
					if(cnt == 8) begin
`ifdef NDS_DISABLE_HDMI_LOW_LATENCY
						// Retain MiSTer's requested CEA raster, but cross into it
						// through the buffered scaler instead of frame-locking the
						// HDMI PLL to the slightly different native DS cadence.
						lowlat <= 1'b0;
						cfg_done <= 1'b1;
`else
						{lowlat,cfg_done} <= {io_din[15],1'b1};
`endif
					end
`endif
				end
			end
			if(cmd == 'h2F) begin
				case(cnt[3:0])
					0: {LFB_EN,LFB_FLT,LFB_FMT} <= {io_din[15], io_din[14], io_din[5:0]};
					1: LFB_BASE[15:0]  <= io_din[15:0];
					2: LFB_BASE[31:16] <= io_din[15:0];
					3: LFB_WIDTH       <= io_din[11:0];
					4: LFB_HEIGHT      <= io_din[11:0];
					5: LFB_HMIN        <= io_din[11:0];
					6: LFB_HMAX        <= io_din[11:0];
					7: LFB_VMIN        <= io_din[11:0];
					8: LFB_VMAX        <= io_din[11:0];
					9: LFB_STRIDE      <= io_din[13:0];
				endcase
			end
`ifdef NDS_NATIVE_OUTPUTS
			if(cmd == 'h46 && cnt == 0) io_dout_sys <= cfg;
            if(cmd == 'h48 && cnt == 0 && io_din[15:1] == 15'h2ca0)
                nds_dv1_crt_target <= io_din[0]; // 0x5940 Scaler / 0x5941 CRT
            if(cmd == 'h46 && cnt == 1) io_dout_sys <= 16'h5350; // split-output ABI v1
            // Only horizontal side-by-side uses game-pixel menu sampling.
            // Use the exact raster gate so opening the menu cannot change
            // receiver decimation. All other modes retain the fine grid.
            if(cmd == 'h46 && cnt == 2) io_dout_sys <= nds_dv1_side_native_menu ? 16'h4e51 : 16'h4e50;
            if(cmd == 'h46 && cnt == 3) io_dout_sys <= 16'h4c54; // Large Main, Large Touch and scaling controls
`endif
			if(cmd == 'h25) {led_overtake, led_state} <= io_din;
`ifdef NDS_PIXEL_GRID
            if(cmd == 'h4A && cnt == 0) begin
                io_dout_sys <= {15'h0080,nds_pixel_grid_mode};
                if(io_din[15:2] == 14'h1410)
                    nds_pixel_grid_strength <= io_din[1:0]; // 0x5040..0x5043
            end
`endif
			if(cmd == 'h26) vol_att <= io_din[4:0];
			if(cmd == 'h27) VSET <= io_din[11:0];
			if(cmd == 'h2A) begin
				if(cnt[0]) {coef_wr,coef_data} <= {1'b1,io_din[9:0]};
				else coef_addr <= io_din[11:0];
			end
			if(cmd == 'h2B) scaler_flt <= io_din[2:0];
			if(cmd == 'h37) begin
		`ifdef NDS_FORCE_INTEGER_SCALE
				// Keep the core's explicit integer rectangle authoritative.
				FREESCALE <= 1'b0;
				HSET <= io_din[11:0];
		`else
				{FREESCALE,HSET} <= {io_din[15],io_din[11:0]};
		`endif
			end
			if(cmd == 'h38) vs_line <= io_din[11:0];
			if(cmd == 'h39) begin
				case(cnt[3:0])
					 0: {vol_boost,acx_att} <= io_din[6:0];
					 1: aflt_rate[15:0]  <= io_din;
					 2: aflt_rate[31:16] <= io_din;
					 3: acx[15:0]        <= io_din;
					 4: acx[31:16]       <= io_din;
					 5: acx[39:32]       <= io_din[7:0];
					 6: acx0             <= io_din[7:0];
					 7: acx1             <= io_din[7:0];
					 8: acx2             <= io_din[7:0];
					 9: acy0[15:0]       <= io_din;
					10: acy0[23:16]      <= io_din[7:0];
					11: acy1[15:0]       <= io_din;
					12: acy1[23:16]      <= io_din[7:0];
					13: acy2[15:0]       <= io_din;
					14: acy2[23:16]      <= io_din[7:0];
				endcase
			end
			if(cmd == 'h3A) begin
				case(cnt[3:0])
					 0: arc1x <= io_din[12:0];
					 1: arc1y <= io_din[12:0];
					 2: arc2x <= io_din[12:0];
					 3: arc2y <= io_din[12:0];
				endcase
			end
`ifndef MISTER_DEBUG_NOHDMI
	`ifndef MISTER_DISABLE_SHADOWMASK
			if(cmd == 'h3E) {shadowmask_wr,shadowmask_data} <= {1'b1, io_din};
	`endif
			if(cmd == 'h40) begin
				case(cnt[3:0])
					0: io_dout_sys <= {arxy, arx};
					1: io_dout_sys <= {arxy, ary};
					2: io_dout_sys <= {LFB_EN, FB_EN, FB_FMT};
					3: io_dout_sys <= FB_WIDTH;
					4: io_dout_sys <= FB_HEIGHT;
					5: io_dout_sys <= FB_BASE[15:0];
					6: io_dout_sys <= FB_BASE[31:16];
					7: io_dout_sys <= FB_STRIDE;
				endcase
			end
`endif
			if(cmd == 'h41) begin
				case(cnt[3:0])
		`ifndef MISTER_HDMI_ONLY
		`ifndef MISTER_DISABLE_YC
					0: {pal_en,cvbs,yc_en}    <= io_din[2:0];
					4: ColorBurst_Range[15:0] <= io_din;
					5: ColorBurst_Range[16]   <= io_din[0];
		`endif
		`endif
					// Subcarrier commands (independent of YC module)
					1: PhaseInc[15:0]         <= io_din;
					2: PhaseInc[31:16]        <= io_din;
					3: PhaseInc[39:32]        <= io_din[7:0];
`ifndef MISTER_DUAL_SDRAM
					6: subcarrier             <= io_din[0];
`endif
				endcase
			end
		end
	end

`ifndef MISTER_DEBUG_NOHDMI
	fb_crc <= {LFB_EN, FB_EN, FB_FMT}
				^ FB_WIDTH[7:0]  ^ FB_WIDTH[11:8] 
				^ FB_HEIGHT[7:0] ^ FB_HEIGHT[11:8] 
				^ arx[7:0] ^ arx[11:8] ^ arxy
				^ ary[7:0] ^ ary[11:8];
`endif

	vs_d0 <= HDMI_TX_VS;
	if(vs_d0 == HDMI_TX_VS) vs_d1 <= vs_d0;

	vs_d2 <= vs_d1;
	if(~vs_d2 & vs_d1) vs_wait <= 0;
end

reg [7:0] frame_cnt;
always @(posedge clk_sys) begin
	reg vs_r, vs_old;
	
	vs_r <= vs_fix;
	if(vs_r == vs_fix) vs_old <= vs_r;
	if(~vs_old & vs_r) frame_cnt <= frame_cnt + 1'd1;
end

cyclonev_hps_interface_peripheral_uart uart
(
	.ri(0),
	.dsr(uart_dsr),
	.dcd(uart_dsr),
	.dtr(uart_dtr),

	.cts(uart_cts),
	.rts(uart_rts),
	.rxd(uart_rxd),
	.txd(uart_txd)
);

wire nds_f2h_irq;
wire [63:0] f2h_irq = {61'd0,nds_f2h_irq,video_sync,HDMI_TX_VS};
cyclonev_hps_interface_interrupts interrupts
(
	.irq(f2h_irq)
);

///////////////////////////  RESET  ///////////////////////////////////

reg reset_req = 0;
always @(posedge FPGA_CLK2_50) begin
	reg [1:0] resetd, resetd2;
	reg       old_reset;

	//latch the reset
	old_reset <= reset;
	if(~old_reset & reset) reset_req <= 1;

	//special combination to set/clear the reset
	//preventing of accidental reset control
	if(resetd==1) reset_req <= 1;
	if(resetd==2 && resetd2==0) reset_req <= 0;

	resetd  <= gp_out[31:30];
	resetd2 <= resetd;
end

////////////////////  SYSTEM MEMORY & SCALER  /////////////////////////

wire reset;
wire clk_100m;

sysmem_lite sysmem
(
	//Reset/Clock
	.reset_core_req(reset_req),
	.reset_out(reset),
	.clock(clk_100m),

	//DE10-nano has no reset signal on GPIO, so core has to emulate cold reset button.
	.reset_hps_cold_req(btn_r),

	//64-bit DDR3 RAM access
	.ram1_clk(ram_clk),
	.ram1_address(ram_address),
	.ram1_burstcount(ram_burstcount),
	.ram1_waitrequest(ram_waitrequest),
	.ram1_readdata(ram_readdata),
	.ram1_readdatavalid(ram_readdatavalid),
	.ram1_read(ram_read),
	.ram1_writedata(ram_writedata),
	.ram1_byteenable(ram_byteenable),
	.ram1_write(ram_write),

	//64-bit DDR3 RAM access
	.ram2_clk(clk_audio),
	.ram2_address(ram2_address),
	.ram2_burstcount(ram2_burstcount),
	.ram2_waitrequest(ram2_waitrequest),
	.ram2_readdata(ram2_readdata),
	.ram2_readdatavalid(ram2_readdatavalid),
	.ram2_read(ram2_read),
	.ram2_writedata(ram2_writedata),
	.ram2_byteenable(ram2_byteenable),
	.ram2_write(ram2_write),

	//128-bit DDR3 RAM access
	// HDMI frame buffer
	.vbuf_clk(clk_100m),
	.vbuf_address(vbuf_address),
	.vbuf_burstcount(vbuf_burstcount),
	.vbuf_waitrequest(vbuf_waitrequest),
	.vbuf_writedata(vbuf_writedata),
	.vbuf_byteenable(vbuf_byteenable),
	.vbuf_write(vbuf_write),
	.vbuf_readdata(vbuf_readdata),
	.vbuf_readdatavalid(vbuf_readdatavalid),
	.vbuf_read(vbuf_read)
);

wire [28:0] ram2_address;
wire  [7:0] ram2_burstcount;
wire  [7:0] ram2_byteenable;
wire        ram2_waitrequest;
wire [63:0] ram2_readdata;
wire [63:0] ram2_writedata;
wire        ram2_readdatavalid;
wire        ram2_read;
wire        ram2_write;
wire  [7:0] ram2_bcnt;

ddr_svc ddr_svc
(
	.clk(clk_audio),

	.ram_waitrequest(ram2_waitrequest),
	.ram_burstcnt(ram2_burstcount),
	.ram_addr(ram2_address),
	.ram_readdata(ram2_readdata),
	.ram_read_ready(ram2_readdatavalid),
	.ram_read(ram2_read),
	.ram_writedata(ram2_writedata),
	.ram_byteenable(ram2_byteenable),
	.ram_write(ram2_write),
	.ram_bcnt(ram2_bcnt),

`ifndef MISTER_DISABLE_ALSA
	.ch0_addr(alsa_address),
	.ch0_burst(1),
	.ch0_data(alsa_readdata),
	.ch0_req(alsa_req),
	.ch0_ready(alsa_ready),
`endif

	.ch1_addr(pal_addr),
	.ch1_burst(128),
	.ch1_data(pal_data),
	.ch1_req(pal_req),
	.ch1_ready(pal_wr)
);

wire clk_pal = clk_audio;


wire  [27:0] vbuf_address;
wire   [7:0] vbuf_burstcount;
wire         vbuf_waitrequest;
wire [127:0] vbuf_readdata;
wire         vbuf_readdatavalid;
wire         vbuf_read;
wire [127:0] vbuf_writedata;
wire  [15:0] vbuf_byteenable;
wire         vbuf_write;

wire  [23:0] hdmi_data;
wire         hdmi_vs, hdmi_hs, hdmi_de, hdmi_vbl, hdmi_brd;
wire         freeze;
wire         bob_deint;
wire nds_dv1_rotated, nds_dv1_ce, nds_dv1_de, nds_dv1_hs, nds_dv1_vs;
wire [23:0] nds_dv1_rgb;
wire [1:0] nds_dv1_rotation;
wire nds_dv1_present = nds_dv1_native_osd && nds_dv1_rotated;

`ifdef NDS_TATE
wire [1:0] tate_rotation, tate_applied;
wire [9:0] tate_source_width, tate_source_height;
wire tate_fb_enable;
wire [9:0] tate_fb_width, tate_fb_height;
wire [31:0] tate_fb_base;
wire [13:0] tate_fb_stride;
wire [27:0] tate_address, scaler_address;
wire [127:0] tate_writedata, scaler_writedata;
wire tate_write, tate_ready, scaler_waitrequest, scaler_read, scaler_write;
wire [7:0] scaler_burstcount;
wire [15:0] scaler_byteenable;
wire scaler_readdatavalid;
wire [27:0] shared_address;
wire [7:0] shared_burstcount;
wire [127:0] shared_writedata;
wire [15:0] shared_byteenable;
wire shared_read, shared_write, shared_waitrequest;
wire native_fb_enable, native_boundary;
wire [1:0] native_applied;
wire [9:0] native_fb_width, native_fb_height;
wire [31:0] native_fb_base;
wire [13:0] native_fb_stride;
wire native_read, native_waitrequest, native_readdatavalid;
wire [27:0] native_address;
wire [7:0] native_burstcount;
// This port already carries the scaler's frame capture and readback. Rotation
// replaces the normal capture while active; the console DDR port is untouched.
localparam integer TATE_TILE_ROWS = 4;
nds_tate_video #(.TILE_ROWS(TATE_TILE_ROWS),.CCW_ONLY(0),.NATIVE_READER(1)) tate_video (
    .reset(reset_req), .i_clk(clk_ihdmi), .i_ce(ce_hpix),
    .i_de(hde_emu), .i_vs(hvs_fix), .i_rgb({hr_out,hg_out,hb_out}),
    .rotation(tate_rotation), .source_width(tate_source_width),
    .source_height(tate_source_height), .avl_clk(clk_100m),
    .o_clk(hdmi_clk_out), .o_vbl(hdmi_vbl),
    .n_clk(clk_vid), .n_vbl(native_boundary), .n_enable(nds_dv1_native_osd),
    .n_fb_enable(native_fb_enable), .n_rotation_applied(native_applied),
    .n_fb_width(native_fb_width), .n_fb_height(native_fb_height),
    .n_fb_base(native_fb_base), .n_fb_stride(native_fb_stride),
    .fb_enable(tate_fb_enable), .rotation_applied(tate_applied),
    .fb_width(tate_fb_width), .fb_height(tate_fb_height),
    .fb_base(tate_fb_base), .fb_stride(tate_fb_stride),
    .wr_address(tate_address), .wr_data(tate_writedata),
    .wr_valid(tate_write), .wr_ready(tate_ready), .overflow()
);
nds_tate_scaler_arbiter #(.TATE_BEATS(TATE_TILE_ROWS/4)) tate_arbiter (
    .clk(clk_100m), .reset(reset_req),
    .s_read(scaler_read), .s_write(scaler_write), .s_address(scaler_address),
    .s_burstcount(scaler_burstcount), .s_writedata(scaler_writedata),
    .s_byteenable(scaler_byteenable), .s_waitrequest(scaler_waitrequest),
    .t_write(tate_write), .t_address(tate_address), .t_writedata(tate_writedata),
    .t_ready(tate_ready), .m_read(shared_read), .m_write(shared_write),
    .m_address(shared_address), .m_burstcount(shared_burstcount),
    .m_writedata(shared_writedata), .m_byteenable(shared_byteenable),
    .m_waitrequest(shared_waitrequest)
);
nds_dv1_read_arbiter native_read_arbiter (
    .clk(clk_100m), .reset(reset_req),
    .s_read(shared_read), .s_write(shared_write), .s_address(shared_address),
    .s_burstcount(shared_burstcount), .s_writedata(shared_writedata),
    .s_byteenable(shared_byteenable), .s_waitrequest(shared_waitrequest),
    .s_readdatavalid(scaler_readdatavalid),
    .n_read(native_read), .n_address(native_address), .n_burstcount(native_burstcount),
    .n_waitrequest(native_waitrequest), .n_readdatavalid(native_readdatavalid),
    .m_read(vbuf_read), .m_write(vbuf_write), .m_address(vbuf_address),
    .m_burstcount(vbuf_burstcount), .m_writedata(vbuf_writedata),
    .m_byteenable(vbuf_byteenable), .m_waitrequest(vbuf_waitrequest),
    .m_readdatavalid(vbuf_readdatavalid)
);
nds_dv1_rotate_read native_rotation_reader (
    .reset(reset_req), .clk(clk_vid), .avl_clk(clk_100m),
    .enable(nds_dv1_native_osd), .fb_enable(native_fb_enable),
    .fb_width(native_fb_width), .fb_height(native_fb_height),
    .fb_base(native_fb_base), .fb_stride(native_fb_stride), .fb_rotation(native_applied),
    .frame_boundary(native_boundary), .active(nds_dv1_rotated), .rotation(nds_dv1_rotation),
    .ce(nds_dv1_ce), .de(nds_dv1_de), .hs(nds_dv1_hs), .vs(nds_dv1_vs), .rgb(nds_dv1_rgb),
    .underrun(), .rd(native_read), .rd_address(native_address), .rd_count(native_burstcount),
    .rd_wait(native_waitrequest), .rd_valid(native_readdatavalid), .rd_data(vbuf_readdata)
);
`else
assign nds_dv1_rotated = 0;
assign {nds_dv1_ce,nds_dv1_de,nds_dv1_hs,nds_dv1_vs,nds_dv1_rgb,nds_dv1_rotation} = 0;
`endif

`ifndef MISTER_DEBUG_NOHDMI
	wire clk_hdmi  = hdmi_clk_out;
    wire [11:0] nds_grid_source_w, nds_grid_source_h;
    wire [11:0] nds_grid_image_w, nds_grid_image_h;
    wire [11:0] nds_grid_raster_w, nds_grid_raster_h;

	ascal 
	#(
		.RAMBASE(32'h20000000),
	`ifdef NDS_FORCE_NEAREST
		// mode is already fixed to nearest below; preserve scaler features
		// while replacing its nearest-only coefficient products with shifts.
		.NEAREST_ONLY("true"),
	`endif
`ifdef NDS_NATIVE_OUTPUTS
		// A shallow 32x128 burst buffer is efficient in MLABs. This frees
		// four M10Ks for the much deeper native-output menu bitmap.
		.INPUT_BURST_RAM_STYLE("MLAB, no_rw_check"),
`endif
	`ifdef MISTER_SMALL_VBUF
		.RAMSIZE(32'h00200000),
	`else
		.RAMSIZE(32'h00800000),
	`endif
	`ifndef MISTER_FB
		.PALETTE2("false"),
	`else
		`ifndef MISTER_FB_PALETTE
			.PALETTE2("false"),
		`endif
	`endif
	`ifdef MISTER_DISABLE_ADAPTIVE
		.ADAPTIVE("false"),
	`endif
	`ifdef MISTER_DOWNSCALE_NN
		.DOWNSCALE_NN("true"),
	`endif
		.FRAC(8),
`ifdef MENU_CORE
		.N_BURST(2048),
`endif
		.N_DW(128),
		.N_AW(28)
	)
	ascal
	(
		.reset_na   (~reset_req),
		.run        (1),
		.freeze     (freeze),
		.bob_deint  (bob_deint),

		.i_clk    (clk_ihdmi),
`ifdef NDS_TATE
        .i_capture_disable (tate_rotation == 1 || tate_rotation == 2),
`endif
		.i_ce     (ce_hpix),
		.i_r      (hr_out),
		.i_g      (hg_out),
		.i_b      (hb_out),
		.i_hs     (hhs_fix),
		.i_vs     (hvs_fix),
		.i_fl     (f1),
		.i_de     (hde_emu),
		.iauto    (1),
		.himin    (0),
		.himax    (0),
		.vimin    (0),
		.vimax    (0),

		.o_clk    (clk_hdmi),
		.o_ce     (scaler_out),
		.o_r      (hdmi_data[23:16]),
		.o_g      (hdmi_data[15:8]),
		.o_b      (hdmi_data[7:0]),
		.o_hs     (hdmi_hs),
		.o_vs     (hdmi_vs),
		.o_de     (hdmi_de),
		.o_vbl    (hdmi_vbl),
		.o_brd    (hdmi_brd),
        .o_source_width(nds_grid_source_w), .o_source_height(nds_grid_source_h),
        .o_image_width(nds_grid_image_w), .o_image_height(nds_grid_image_h),
        .o_raster_width(nds_grid_raster_w), .o_raster_height(nds_grid_raster_h),
		.o_lltune (lltune),
		.htotal   (WIDTH + HFP + HBP + HS[11:0]),
		.hsstart  (WIDTH + HFP),
		.hsend    (WIDTH + HFP + HS[11:0]),
		.hdisp    (WIDTH),
		.hmin     (hmin),
		.hmax     (hmax),
		.vtotal   (HEIGHT + VFP + VBP + VS[11:0]),
		.vsstart  (HEIGHT + VFP),
		.vsend    (HEIGHT + VFP + VS[11:0]),
		.vdisp    (HEIGHT),
		.vmin     (vmin),
		.vmax     (vmax),
		.vrr      (vrr_mode),
		.vrrmax   (HEIGHT + VBP + VS[11:0] + 12'd1),
		.swblack  (hdmi_blackout),

	`ifdef NDS_FORCE_NEAREST
		// This core publishes an exact integer-sized rectangle. Keep each DS
		// source pixel sharp even if MiSTer has a saved polyphase filter.
		.mode     ({~lowlat,3'b000}),
	`else
		.mode     ({~lowlat,LFB_EN ? LFB_FLT : |scaler_flt,2'b00}),
	`endif
		.poly_clk (clk_sys),
		.poly_a   (coef_addr),
		.poly_dw  (coef_data),
		.poly_wr  (coef_wr),

		.pal1_clk (clk_pal),
		.pal1_dw  (pal_d),
		.pal1_a   (pal_a),
		.pal1_wr  (pal_wr),

	`ifdef MISTER_FB
		`ifdef MISTER_FB_PALETTE
			.pal2_clk (fb_pal_clk),
			.pal2_dw  (fb_pal_d),
			.pal2_dr  (fb_pal_q),
			.pal2_a   (fb_pal_a),
			.pal2_wr  (fb_pal_wr),
			.pal_n    (fb_en),
		`endif
	`endif

		.o_fb_ena         (FB_EN),
		.o_fb_hsize       (FB_WIDTH),
		.o_fb_vsize       (FB_HEIGHT),
		.o_fb_format      (FB_FMT),
		.o_fb_base        (FB_BASE),
		.o_fb_stride      (FB_STRIDE),

		.avl_clk          (clk_100m),
		.avl_readdata     (vbuf_readdata),
`ifdef NDS_TATE
        .avl_readdatavalid(scaler_readdatavalid),
        .avl_waitrequest  (scaler_waitrequest),
        .avl_burstcount   (scaler_burstcount),
        .avl_writedata    (scaler_writedata),
        .avl_address      (scaler_address),
        .avl_write        (scaler_write),
        .avl_read         (scaler_read),
        .avl_byteenable   (scaler_byteenable)
`else
		.avl_readdatavalid(vbuf_readdatavalid),
		.avl_waitrequest  (vbuf_waitrequest),
		.avl_burstcount   (vbuf_burstcount),
		.avl_writedata    (vbuf_writedata),
		.avl_address      (vbuf_address),
		.avl_write        (vbuf_write),
		.avl_read         (vbuf_read),
		.avl_byteenable   (vbuf_byteenable)
`endif
	);
`endif

reg        LFB_EN     = 0;
reg        LFB_FLT    = 0;
reg  [5:0] LFB_FMT    = 0;
reg [11:0] LFB_WIDTH  = 0;
reg [11:0] LFB_HEIGHT = 0;
reg [11:0] LFB_HMIN   = 0;
reg [11:0] LFB_HMAX   = 0;
reg [11:0] LFB_VMIN   = 0;
reg [11:0] LFB_VMAX   = 0;
reg [31:0] LFB_BASE   = 0;
reg [13:0] LFB_STRIDE = 0;

reg        FB_EN     = 0;
reg  [5:0] FB_FMT    = 0;
reg [11:0] FB_WIDTH  = 0;
reg [11:0] FB_HEIGHT = 0;
reg [31:0] FB_BASE   = 0;
reg [13:0] FB_STRIDE = 0;

always @(posedge clk_sys) begin
`ifdef NDS_TATE
    FB_EN <= LFB_EN | fb_en | tate_fb_enable;
`else
	FB_EN <= LFB_EN | fb_en;
`endif
	if(LFB_EN) begin
		FB_FMT    <= LFB_FMT;
		FB_WIDTH  <= LFB_WIDTH;
		FB_HEIGHT <= LFB_HEIGHT;
		FB_BASE   <= LFB_BASE;
		FB_STRIDE <= LFB_STRIDE;
	end
`ifdef NDS_TATE
    else if(tate_fb_enable) begin
        FB_FMT <= 6'b000110;
        FB_WIDTH <= {2'd0,tate_fb_width};
        FB_HEIGHT <= {2'd0,tate_fb_height};
        FB_BASE <= tate_fb_base;
        FB_STRIDE <= tate_fb_stride;
    end
`endif
	else begin
		FB_FMT    <= fb_fmt;
		FB_WIDTH  <= fb_width;
		FB_HEIGHT <= fb_height;
		FB_BASE   <= fb_base;
		FB_STRIDE <= fb_stride;
	end
end

`ifdef MISTER_FB
	reg fb_vbl;
	always @(posedge clk_vid) fb_vbl <= hdmi_vbl;
`endif

reg  ar_md_start;
wire ar_md_busy;
reg  [11:0] ar_md_mul1, ar_md_mul2, ar_md_div;
// The non-limiting extent can exceed 4095, e.g. 1920 * 512 / 192
// in rotated Full Screen. Saturate before the window clamp to avoid
// wrapping the result to 1024 and shortening a 1080-line picture.
wire [23:0] ar_md_quotient;
wire [11:0] ar_md_res = |ar_md_quotient[23:12] ? 12'hfff : ar_md_quotient[11:0];

sys_umuldiv #(12,12,12) ar_muldiv
(
	.clk(clk_vid),
	.start(ar_md_start),
	.busy(ar_md_busy),

	.mul1(ar_md_mul1),
	.mul2(ar_md_mul2),
	.div(ar_md_div),
	.result(ar_md_quotient)
);

reg [11:0] hmin;
reg [11:0] hmax;
reg [11:0] vmin;
reg [11:0] vmax;
reg [11:0] hdmi_height;
reg [11:0] hdmi_width;

reg [11:0] arx;
reg [11:0] ary;
reg        arxy;

always @(posedge clk_vid) begin
	reg [11:0] hmini,hmaxi,vmini,vmaxi;
	reg [11:0] wcalc,videow;
	reg [11:0] hcalc,videoh;
	reg  [2:0] state;

	hdmi_height <= (VSET && (VSET < HEIGHT)) ? VSET : HEIGHT;
	hdmi_width  <= (HSET && (HSET < WIDTH))  ? HSET << HDMI_PR : WIDTH << HDMI_PR;

	if(!ARY) begin
		if(ARX == 1) begin
			arx  <= arc1x[11:0];
			ary  <= arc1y[11:0];
			arxy <= arc1x[12] | arc1y[12];
		end
		else if(ARX == 2) begin
			arx  <= arc2x[11:0];
			ary  <= arc2y[11:0];
			arxy <= arc2x[12] | arc2y[12];
		end
		else begin
			arx  <= 0;
			ary  <= 0;
			arxy <= 0;
		end
	end
	else begin
		arx  <= ARX[11:0];
		ary  <= ARY[11:0];
		arxy <= ARX[12] | ARY[12];
	end
	
	ar_md_start <= 0;
	state <= state + 1'd1;
	case(state)
		0: if(LFB_EN) begin
				hmini <= LFB_HMIN;
				vmini <= LFB_VMIN;
				hmaxi <= LFB_HMAX;
				vmaxi <= LFB_VMAX;
				state <= 0;
			end
			else if(FREESCALE || !arx || !ary) begin
				wcalc <= hdmi_width;
				hcalc <= hdmi_height;
				state <= 6;
			end
			else if(arxy) begin
				wcalc <= arx;
				hcalc <= ary;
				state <= 6;
			end

		1: begin
				ar_md_mul1 <= hdmi_height;
				ar_md_mul2 <= arx;
				ar_md_div  <= ary;
				ar_md_start<= 1;
			end
		2: begin
				wcalc <= ar_md_res;
				if(ar_md_start | ar_md_busy) state <= 2;
			end

		3: begin
				ar_md_mul1 <= hdmi_width;
				ar_md_mul2 <= ary;
				ar_md_div  <= arx;
				ar_md_start<= 1;
			end
		4: begin
				hcalc <= ar_md_res;
				if(ar_md_start | ar_md_busy) state <= 4;
			end

		6: begin
				videow <= (wcalc > hdmi_width)  ? (hdmi_width >> HDMI_PR)  : (wcalc[11:0] >> HDMI_PR);
				videoh <= (hcalc > hdmi_height) ? hdmi_height : hcalc[11:0];
			end

		7: begin
				hmini <= ((WIDTH  - videow)>>1);
				hmaxi <= ((WIDTH  - videow)>>1) + videow - 1'd1;
				vmini <= ((HEIGHT - videoh)>>1);
				vmaxi <= ((HEIGHT - videoh)>>1) + videoh - 1'd1;
			end
	endcase
	
	hmin <= hmini;
	hmax <= hmaxi;
	vmin <= vmini;
	vmax <= vmaxi;
end

`ifndef MISTER_DEBUG_NOHDMI
	wire [15:0] lltune;
`ifdef NDS_DISABLE_HDMI_LOW_LATENCY
	// Pass normal HPS mode-change writes straight to the HDMI PLL. Only the
	// optional fractional frame-lock servo is removed.
	assign led_locked = 1'b0;
	assign adj_waitrequest = cfg_waitrequest;
	assign cfg_write = adj_write;
	assign cfg_address = adj_address;
	assign cfg_data = adj_data;
`else
	pll_hdmi_adj pll_hdmi_adj
	(
		.clk(FPGA_CLK1_50),
		.reset_na(~reset_req),

		.llena(lowlat),
		.lltune({16{cfg_done}} & lltune),
		.locked(led_locked),
		.i_waitrequest(adj_waitrequest),
		.i_write(adj_write),
		.i_address(adj_address),
		.i_writedata(adj_data),
		.o_waitrequest(cfg_waitrequest),
		.o_write(cfg_write),
		.o_address(cfg_address),
		.o_writedata(cfg_data)
	);
`endif
`else
	assign led_locked = 0;
`endif

wire [63:0] pal_data;
wire [47:0] pal_d = {pal_data[55:32], pal_data[23:0]};
wire  [6:0] pal_a = ram2_bcnt[6:0];
wire        pal_wr;

reg  [28:0] pal_addr;
reg         pal_req = 0;
always @(posedge clk_pal) begin
	reg old_vs1, old_vs2;

	pal_addr <= LFB_BASE[31:3] - 29'd512;

	old_vs1 <= hdmi_vs;
	old_vs2 <= old_vs1;
	
	if(~old_vs2 & old_vs1 & ~FB_FMT[2] & FB_FMT[1] & FB_FMT[0] & FB_EN) pal_req <= ~pal_req;
end


/////////////////////////  HDMI output  /////////////////////////////////
`ifndef MISTER_DEBUG_NOHDMI
	wire hdmi_clk_out;
	pll_hdmi pll_hdmi
	(
		.refclk(FPGA_CLK1_50),
		.rst(reset_req),
		.reconfig_to_pll(reconfig_to_pll),
		.reconfig_from_pll(reconfig_from_pll),
		.outclk_0(hdmi_clk_out)
	);
`endif

//1920x1080@60 PCLK=148.5MHz CEA
reg  [11:0] WIDTH   = 1920;
reg  [11:0] HFP     = 88;
reg  [12:0] HS      = 48;
reg  [11:0] HBP     = 148;
reg  [11:0] HEIGHT  = 1080;
reg  [11:0] VFP     = 4;
reg  [12:0] VS      = 5;
reg  [11:0] VBP     = 36;
reg         HDMI_PR = 0;

wire [63:0] reconfig_to_pll;
wire [63:0] reconfig_from_pll;
wire        cfg_waitrequest,adj_waitrequest;
wire        cfg_write;
wire  [5:0] cfg_address;
wire [31:0] cfg_data;
reg         adj_write;
reg   [5:0] adj_address;
reg  [31:0] adj_data;

`ifndef MISTER_DEBUG_NOHDMI
	pll_cfg_hdmi pll_cfg_hdmi
	(
		.mgmt_clk(FPGA_CLK1_50),
		.mgmt_reset(reset_req),
		.mgmt_waitrequest(cfg_waitrequest),
		.mgmt_write(cfg_write),
		.mgmt_address(cfg_address),
		.mgmt_writedata(cfg_data),
		.reconfig_to_pll(reconfig_to_pll),
		.reconfig_from_pll(reconfig_from_pll)
	);

	reg cfg_got = 0;
	always @(posedge clk_sys) begin
		reg vsd, vsd2;
		if(~cfg_ready || ~cfg_set) cfg_got <= cfg_set;
		else begin
			vsd  <= HDMI_TX_VS;
			vsd2 <= vsd;
			if(~vsd2 & vsd) cfg_got <= cfg_set;
		end
	end

	reg cfg_ready = 0;
	always @(posedge FPGA_CLK1_50) begin
		reg gotd = 0, gotd2 = 0;
		reg custd = 0, custd2 = 0;
		reg old_wait = 0;

		gotd  <= cfg_got;
		gotd2 <= gotd;
		
		adj_write <= 0;
		
		custd <= cfg_custom_t;
		custd2 <= custd;
		if(custd2 != custd & ~gotd) begin
			adj_address <= cfg_custom_p1;
			adj_data <= cfg_custom_p2;
			adj_write <= 1;
		end

		if(~gotd2 & gotd) begin
			adj_address <= 2;
			adj_data <= 0;
			adj_write <= 1;
		end

		old_wait <= adj_waitrequest;
		if(old_wait & ~adj_waitrequest & gotd) cfg_ready <= 1;
	end
`else
	wire cfg_ready = 1;
`endif

assign HDMI_I2C_SCL = hdmi_scl_en ? 1'b0 : 1'bZ;
assign HDMI_I2C_SDA = hdmi_sda_en ? 1'b0 : 1'bZ;

wire hdmi_scl_en, hdmi_sda_en;
cyclonev_hps_interface_peripheral_i2c hdmi_i2c
(
	.out_clk(hdmi_scl_en),
	.scl(HDMI_I2C_SCL),
	.out_data(hdmi_sda_en),
	.sda(HDMI_I2C_SDA)
);

`ifndef MISTER_DEBUG_NOHDMI
	`ifdef MISTER_FB
	reg dis_output;
	always @(posedge clk_hdmi) begin
		reg dis;
		dis <= fb_force_blank & ~LFB_EN;
		dis_output <= dis;
	end
	`else
	wire dis_output = 0;
	`endif

	wire [23:0] hdmi_data_mask;
	wire        hdmi_de_mask, hdmi_vs_mask, hdmi_hs_mask;

	`ifdef MISTER_DISABLE_SHADOWMASK
    `ifdef NDS_PIXEL_GRID
        nds_pixel_grid hdmi_pixel_grid (
            .clk(clk_hdmi), .reset(reset_req), .ce(scaler_out),
            .enable_async(nds_pixel_grid_mode && !LFB_EN && !dis_output),
            .strength_async(nds_pixel_grid_strength),
            .source_width(nds_grid_source_w), .source_height(nds_grid_source_h),
            .image_width(nds_grid_image_w), .image_height(nds_grid_image_h),
            .raster_width(nds_grid_raster_w), .raster_height(nds_grid_raster_h),
            .din(dis_output ? 24'd0 : hdmi_data),
            .hs_in(hdmi_hs), .vs_in(hdmi_vs), .de_in(hdmi_de), .brd_in(hdmi_brd),
            .dout(hdmi_data_mask), .hs_out(hdmi_hs_mask),
            .vs_out(hdmi_vs_mask), .de_out(hdmi_de_mask)
        );
    `else
		assign hdmi_data_mask = dis_output ? 24'd0 : hdmi_data;
		assign hdmi_hs_mask   = hdmi_hs;
		assign hdmi_vs_mask   = hdmi_vs;
		assign hdmi_de_mask   = hdmi_de;
    `endif
	`else
	reg [15:0] shadowmask_data;
	reg        shadowmask_wr = 0;

	shadowmask HDMI_shadowmask
	(
		.clk(clk_hdmi),
		.clk_sys(clk_sys),

		.cmd_wr(shadowmask_wr),
		.cmd_in(shadowmask_data),

		.din(dis_output ? 24'd0 : hdmi_data),
		.hs_in(hdmi_hs),
		.vs_in(hdmi_vs),
		.de_in(hdmi_de),
		.brd_in(hdmi_brd),
		.enable(~LFB_EN),

		.dout(hdmi_data_mask),
		.hs_out(hdmi_hs_mask),
		.vs_out(hdmi_vs_mask),
		.de_out(hdmi_de_mask)
	);
	`endif

	wire [23:0] hdmi_data_osd;
	wire        hdmi_de_osd, hdmi_vs_osd, hdmi_hs_osd;

	osd hdmi_osd
	(
		.clk_sys(clk_sys),

		.io_osd(io_osd_hdmi),
		.io_strobe(io_strobe),
		.io_din(io_din),
	`ifdef MISTER_HDMI_ONLY
		.osd_status(osd_status),
	`elsif NDS_HDMI_SCALER_ONLY
		.osd_status(osd_status),
	`endif

		.clk_video(clk_hdmi),
		.din(hdmi_data_mask),
		.hs_in(hdmi_hs_mask),
		.vs_in(hdmi_vs_mask),
		.de_in(hdmi_de_mask),

		.dout(hdmi_data_osd),
		.hs_out(hdmi_hs_osd),
		.vs_out(hdmi_vs_osd),
		.de_out(hdmi_de_osd)
	);

	`ifndef MISTER_HDMI_ONLY
	`ifndef NDS_HDMI_SCALER_ONLY
		wire hdmi_cs_osd;
		csync csync_hdmi(clk_hdmi, hdmi_hs_osd, hdmi_vs_osd, hdmi_cs_osd);
	`endif
	`endif
`endif

`ifndef MISTER_HDMI_ONLY
`ifndef NDS_HDMI_SCALER_ONLY
// These three-cycle delays need registers, not scarce M10K RAM blocks.
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [23:0] dv_data;
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg        dv_hs, dv_vs, dv_de;
wire [23:0] dv_data_osd;
wire dv_hs_osd, dv_vs_osd, dv_cs_osd;

always @(posedge clk_vid) begin
	(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [23:0] dv_d1, dv_d2;
	(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg        dv_de1, dv_de2, dv_hs1, dv_hs2, dv_vs1, dv_vs2;
	reg [12:0] vsz, vcnt, vcnt_l, vcnt_ll;
	reg        old_hs, old_vs;
	reg        vde;
	reg  [3:0] hss;

	if(nds_dv1_present ? nds_dv1_ce : ce_pix) begin
		hss <= (hss << 1) | dv_hs_osd;

		old_hs <= dv_hs_osd;
		if(~old_hs && dv_hs_osd) begin
			old_vs <= dv_vs_osd;
			if(~&vcnt) vcnt <= vcnt + 1'd1;
			if(~old_vs & dv_vs_osd) begin
				if (vcnt != vcnt_ll || vcnt < vcnt_l) vsz <= vcnt;
				vcnt_l <= vcnt;
				vcnt_ll <= vcnt_l;
			end
			if(old_vs & ~dv_vs_osd) vcnt <= 0;
			
			if(vcnt == 1) vde <= 1;
			if(vcnt == vsz - 3) vde <= 0;
		end

		dv_de1 <= !{hss,dv_hs_osd} && vde;
	end

	dv_d1  <= dv_data_osd;
	dv_hs1 <= csync_en ? dv_cs_osd : dv_hs_osd;
	dv_vs1 <= dv_vs_osd;

	dv_d2  <= dv_d1;
	dv_de2 <= dv_de1;
	dv_hs2 <= dv_hs1;
	dv_vs2 <= dv_vs1;

	dv_data<= dv_d2;
	dv_de  <= dv_de2;
	dv_hs  <= dv_hs2;
	dv_vs  <= dv_vs2;
end

`ifndef MISTER_DISABLE_YC
    nds_dv1_yc dv1_yc (
        .clk(clk_vid),
        .native_dv1(direct_video && !cfg[7] && !cfg[13] && !vga_fb && !vga_scaler),
        .crt_target(nds_dv1_crt_target), .crt_raster(nds_crt_active),
        .split_active(nds_split_active), .yc_enable(yc_en), .cvbs(cvbs),
        .pal_enable(pal_en), .phase_inc(PhaseInc), .burst_range(ColorBurst_Range),
        .rgb(vga_data_osd), .hs(vga_hs_osd), .vs(vga_vs_osd),
        .cs(vga_cs_osd), .de(vga_de_osd),
        .analog_yc(yc_o), .analog_hs(yc_hs), .analog_vs(yc_vs), .analog_cs(yc_cs),
        .data_out(dv_data_osd), .hs_out(dv_hs_osd), .vs_out(dv_vs_osd),
        .cs_out(dv_cs_osd), .independent_yc()
    );
`else
	assign {dv_data_osd, dv_hs_osd, dv_vs_osd, dv_cs_osd } = {vga_data_osd, vga_hs_osd, vga_vs_osd, vga_cs_osd };
`endif
`endif
`endif

wire hdmi_tx_clk;
`ifdef MISTER_HDMI_ONLY
	assign hdmi_tx_clk = hdmi_clk_out;
`elsif NDS_HDMI_SCALER_ONLY
	// The NDS product deliberately exposes only the scaler HDMI path.  It
	// never switches to the native/direct-video clock, so retaining the
	// generic two-clock cyclonev_clkselect only makes HDMI depend on fitter
	// placement.  A rejected LG-C3 fit reported that the selected clock block
	// could not reach one input and produced an invalid format.  Drive the
	// scaler PLL clock directly, matching the fixed product topology.
	assign hdmi_tx_clk = hdmi_clk_out;
`elsif MISTER_DEBUG_NOHDMI
	assign hdmi_tx_clk = clk_vid;
`else
	cyclonev_clkselect hdmi_clk_sw
	( 
		.clkselect({1'b1, ~vga_fb & direct_video}),
		.inclk({clk_vid, hdmi_clk_out, 2'b00}),
		.outclk(hdmi_tx_clk)
	);
`endif

altddio_out
#(
	.extend_oe_disable("OFF"),
	.intended_device_family("Cyclone V"),
	.invert_output("OFF"),
	.lpm_hint("UNUSED"),
	.lpm_type("altddio_out"),
	.oe_reg("UNREGISTERED"),
	.power_up_high("OFF"),
	.width(1)
)
hdmiclk_ddr
(
	.datain_h(1'b0),
	.datain_l(1'b1),
	.outclock(hdmi_tx_clk),
	.dataout(HDMI_TX_CLK),
	.aclr(1'b0),
	.aset(1'b0),
	.oe(1'b1),
	.outclocken(1'b1),
	.sclr(1'b0),
	.sset(1'b0)
);

reg hdmi_out_hs;
reg hdmi_out_vs;
reg hdmi_out_de;
reg [23:0] hdmi_out_d;

always @(posedge hdmi_tx_clk) begin
	reg [23:0] hdmi_dv_data;
	reg        hdmi_dv_hs, hdmi_dv_vs, hdmi_dv_de;

	reg hs,vs,de;
	reg [23:0] d;
	
`ifndef MISTER_HDMI_ONLY
	`ifndef NDS_HDMI_SCALER_ONLY
	hdmi_dv_data <= dv_data;
	hdmi_dv_hs   <= dv_hs;
	hdmi_dv_vs   <= dv_vs;
	hdmi_dv_de   <= dv_de;
	`endif
`endif
	
`ifdef MISTER_HDMI_ONLY
	hs <= hdmi_hs_osd;
	vs <= hdmi_vs_osd;
	de <= hdmi_de_osd;
	d  <= hdmi_data_osd;
`elsif NDS_HDMI_SCALER_ONLY
	hs <= hdmi_hs_osd;
	vs <= hdmi_vs_osd;
	de <= hdmi_de_osd;
	d  <= hdmi_data_osd;
`elsif MISTER_DEBUG_NOHDMI
	hs <= hdmi_dv_hs;
	vs <= hdmi_dv_vs;
	de <= hdmi_dv_de;
	d  <= hdmi_dv_data;
`else
	hs <= (~vga_fb & direct_video) ? hdmi_dv_hs   : (direct_video & csync_en) ? hdmi_cs_osd : hdmi_hs_osd;
	vs <= (~vga_fb & direct_video) ? hdmi_dv_vs   : hdmi_vs_osd;
	de <= (~vga_fb & direct_video) ? hdmi_dv_de   : hdmi_de_osd;
	d  <= (~vga_fb & direct_video) ? hdmi_dv_data : hdmi_data_osd;
`endif

	hdmi_out_hs <= hs;
	hdmi_out_vs <= vs;
	hdmi_out_de <= de;
	hdmi_out_d  <= d;
end

assign HDMI_TX_HS = hdmi_out_hs;
assign HDMI_TX_VS = hdmi_out_vs;
assign HDMI_TX_DE = hdmi_out_de;
assign HDMI_TX_D  = hdmi_out_d;

/////////////////////////  VGA output  //////////////////////////////////

`ifndef MISTER_DUAL_SDRAM
	`ifdef NDS_HDMI_SCALER_ONLY
		wire VGA_TX_CLK = 1'b0;
	`elsif MISTER_HDMI_ONLY
		wire VGA_TX_CLK = 1'b0;
	`else
	wire vga_tx_clk;
	`ifndef MISTER_DEBUG_NOHDMI
		cyclonev_clkselect vga_clk_sw
		( 
			.clkselect({1'b1, ~vga_fb & ~vga_scaler}),
			.inclk({clk_vid, hdmi_clk_out, 2'b00}),
			.outclk(vga_tx_clk)
		);
	`else
		assign vga_tx_clk = clk_vid;
	`endif

	wire VGA_TX_CLK;
	altddio_out
	#(
		.extend_oe_disable("OFF"),
		.intended_device_family("Cyclone V"),
		.invert_output("OFF"),
		.lpm_hint("UNUSED"),
		.lpm_type("altddio_out"),
		.oe_reg("UNREGISTERED"),
		.power_up_high("OFF"),
		.width(1)
	)
	vgaclk_ddr
	(
		.datain_h(1'b0),
		.datain_l(1'b1),
		.outclock(vga_tx_clk),
		.dataout(VGA_TX_CLK),
		.aclr(~mcp_en & ~av_dis),
		.aset(1'b0),
		.oe(~av_dis & (mcp_en | ~led_u)),
		.outclocken(1'b1),
		.sclr(1'b0),
		.sset(1'b0)
	);
	`endif
`endif

wire nds_split_active;
wire nds_crt_active;
wire [23:0] nds_analog_data;
wire nds_analog_hs, nds_analog_vs, nds_analog_de, nds_analog_ce;
wire [23:0] vga_data_sl;
wire        vga_de_sl, vga_ce_sl, vga_vs_sl, vga_hs_sl;
scanlines #(0) VGA_scanlines
(
	.clk(clk_vid),

	.scanlines(scanlines),
	.din(de_emu ? {r_out, g_out, b_out} : 24'd0),
	.hs_in(hs_fix),
	.vs_in(vs_fix),
	.de_in(de_emu),
	.ce_in(ce_pix),

	.dout(vga_data_sl),
	.hs_out(vga_hs_sl),
	.vs_out(vga_vs_sl),
	.de_out(vga_de_sl),
	.ce_out(vga_ce_sl)
);

// Keep scaler capture and independent analog on the original DS raster.
// Only DV1 presentation and its measured crop metadata select this reader.
wire [23:0] native_digital_rgb = nds_dv1_present ? nds_dv1_rgb : vga_data_sl;
wire native_digital_ce = nds_dv1_present ? nds_dv1_ce : vga_ce_sl;
wire native_digital_de = nds_dv1_present ? nds_dv1_de : vga_de_sl;
wire native_digital_hs = nds_dv1_present ? nds_dv1_hs : vga_hs_sl;
wire native_digital_vs = nds_dv1_present ? nds_dv1_vs : vga_vs_sl;

`ifndef MISTER_HDMI_ONLY
`ifndef NDS_HDMI_SCALER_ONLY
wire [23:0] vga_data_osd;
wire        vga_vs_osd, vga_hs_osd, vga_de_osd;
wire nds_osd_write, nds_osd_digital_read, nds_osd_analog_read, nds_osd_analog_scheduled;
wire [12:0] nds_osd_write_address, nds_osd_digital_address, nds_osd_analog_address;
wire [7:0] nds_osd_write_data, nds_osd_digital_q, nds_osd_digital_pair_q, nds_osd_analog_q;
// NDS drives both HPS_BUS[36] (clk_sys) and CLK_VIDEO (clk_vid) from the
// same60MHz source. One true-dual-port bitmap can therefore serve both
// native menus, with a short synchronous write queue. The HDMI OSD keeps
// its own bitmap/clock. Busy delays HPS acknowledgement after acceptance;
// it never drops or repeats a received bitmap word.
nds_native_osd_memory nds_osd_memory (
    .clk(clk_vid), .write_enable(nds_osd_write), .write_address(nds_osd_write_address),
    .write_data(nds_osd_write_data), .busy(nds_osd_wait),
    .digital_read(nds_osd_digital_read), .digital_address(nds_osd_digital_address),
    .digital_q(nds_osd_digital_q), .digital_pair_q(nds_osd_digital_pair_q),
    .analog_read(nds_split_active && nds_osd_analog_scheduled && nds_osd_analog_read),
    .analog_address(nds_osd_analog_address), .analog_q(nds_osd_analog_q)
);
// Preserve the full16-row menu. Native DS modes use at most3200 clock
// ticks of active video per line;14-bit counters cover their raster and
// blanking with ample headroom. The tallest source is414 active lines
// (stacked screens,24-pixel gap,FPS row), so larger multiscan modes are
// unreachable. HDMI keeps the generic22-bit counters and all geometries.
// Adjust only unrotated dual-screen DV1: widen the narrow Top/Bottom
// menu and halve the broad Side-by-side menu. Use the applied video path,
// preserving Main, Touch, CRT and rotated modes.
`ifdef NDS_TATE
wire nds_dv1_dual_menu = nds_dv1_native_osd &&
                       tate_source_height > 10'd240 && !nds_dv1_present;
wire nds_dv1_side_menu = nds_dv1_native_osd &&
                       tate_source_width > 10'd320 && tate_source_height <= 10'd240 && !nds_dv1_present;
`else
wire nds_dv1_dual_menu = 1'b0;
wire nds_dv1_side_menu = 1'b0;
`endif
osd #(.OSD_COUNTER_BITS(14), .OSD_MAX_LINES(512), .OSD_EXTERNAL_BUFFER(1), .OSD_NATIVE_PIXELS(1), .OSD_NATIVE_COMPACT(1), .OSD_DOUBLE_WIDTH(1), .OSD_HALF_WIDTH(1)) vga_osd
(
	.clk_sys(clk_sys),

	.io_osd(io_osd_vga),
	.io_strobe(io_strobe),
	.io_din(io_din),
	.osd_status(osd_status),

	.clk_video(clk_vid),
	.din(native_digital_rgb),
	.hs_in(native_digital_hs),
	.vs_in(native_digital_vs),
	.de_in(native_digital_de),

	.dout(vga_data_osd),
	.hs_out(vga_hs_osd),
	.vs_out(vga_vs_osd),
	.de_out(vga_de_osd),
    .buffer_we(nds_osd_write), .buffer_waddr(nds_osd_write_address), .buffer_wdata(nds_osd_write_data),
    .buffer_re(nds_osd_digital_read), .buffer_raddr(nds_osd_digital_address),
    .buffer_q(nds_osd_digital_q), .buffer_pair_q(nds_osd_digital_pair_q), .buffer_scheduled(),
    .native_pixel_enable(nds_dv1_side_native_menu), .native_pixel_ce(native_digital_ce),
    .native_rotation(nds_dv1_rotation), .double_width(nds_dv1_dual_menu),
    .half_width(nds_dv1_side_menu)
);

wire vga_cs_osd;
csync csync_vga(clk_vid, vga_hs_osd, vga_vs_osd, vga_cs_osd);

wire [23:0] nds_analog_data_sl, nds_analog_data_osd;
wire nds_analog_hs_sl, nds_analog_vs_sl, nds_analog_de_sl;
wire nds_analog_hs_osd, nds_analog_vs_osd, nds_analog_de_osd, nds_analog_cs_osd;
scanlines #(0) nds_analog_scanlines (
    .clk(clk_vid), .scanlines(scanlines),
    .din(nds_analog_de ? nds_analog_data : 24'd0),
    .hs_in(~nds_analog_hs), .vs_in(~nds_analog_vs), .de_in(nds_analog_de),
    .ce_in(nds_analog_ce), .dout(nds_analog_data_sl),
    .hs_out(nds_analog_hs_sl), .vs_out(nds_analog_vs_sl),
    .de_out(nds_analog_de_sl), .ce_out()
);
// This independent raster is always upright320x240. Twelve bits retain all
// SPI position values and the3200-clock active line; the14-bit gap counter
// still covers its22-line vertical blank. HDMI TATE uses hdmi_osd unchanged.
osd #(.OSD_COUNTER_BITS(12), .OSD_FIXED_UPRIGHT(1), .OSD_MAX_LINES(240), .OSD_EXTERNAL_BUFFER(1)) nds_analog_osd (
    .clk_sys(clk_sys), .io_osd(io_osd_vga), .io_strobe(io_strobe), .io_din(io_din),
    .osd_status(), .clk_video(clk_vid), .din(nds_analog_data_sl),
    .hs_in(nds_analog_hs_sl), .vs_in(nds_analog_vs_sl), .de_in(nds_analog_de_sl),
    .dout(nds_analog_data_osd), .hs_out(nds_analog_hs_osd),
    .vs_out(nds_analog_vs_osd), .de_out(nds_analog_de_osd),
    .buffer_we(), .buffer_waddr(), .buffer_wdata(),
    .buffer_re(nds_osd_analog_read), .buffer_raddr(nds_osd_analog_address),
    .buffer_q(nds_osd_analog_q), .buffer_scheduled(nds_osd_analog_scheduled)
);
csync nds_analog_csync(clk_vid, nds_analog_hs_osd, nds_analog_vs_osd, nds_analog_cs_osd);
wire [23:0] native_analog_data = nds_split_active ? nds_analog_data_osd : vga_data_osd;
wire native_analog_hs = nds_split_active ? nds_analog_hs_osd : vga_hs_osd;
wire native_analog_vs = nds_split_active ? nds_analog_vs_osd : vga_vs_osd;
wire native_analog_de = nds_split_active ? nds_analog_de_osd : vga_de_osd;
wire native_analog_cs = nds_split_active ? nds_analog_cs_osd : vga_cs_osd;


`ifndef MISTER_DISABLE_YC
	reg         pal_en;
	reg         yc_en;
	reg         cvbs;
	reg  [16:0] ColorBurst_Range;
	wire [23:0] yc_o;
	wire        yc_hs, yc_vs, yc_cs, yc_de;

	yc_out yc_out
	(
		.clk(clk_vid),
		.PAL_EN(pal_en),
		.CVBS(cvbs),
		.PHASE_INC(PhaseInc),
		.COLORBURST_RANGE(ColorBurst_Range),
		.hsync(native_analog_hs),
		.vsync(native_analog_vs),
		.csync(native_analog_cs),
		.de(native_analog_de),
		.dout(yc_o),
		.din(native_analog_data),
		.hsync_o(yc_hs),
		.vsync_o(yc_vs),
		.csync_o(yc_cs),
		.de_o(yc_de)
	);
`endif
`endif
`endif

reg  [39:0] PhaseInc;

`ifndef MISTER_DUAL_SDRAM
	reg subcarrier;
	wire VGA_DISABLE;

	`ifdef NDS_HDMI_SCALER_ONLY
		// This core always presents through the standard HDMI scaler. Keep
		// extension-board inputs available, but remove the unused analog OSD,
		// color-conversion, and direct-video datapaths from the FPGA image.
		wire cs1 = 1'b0;
		wire de1 = 1'b0;
		wire [1:0] vga_r = 2'b00;
		wire [1:0] vga_g = 2'b00;
		wire [1:0] vga_b = 2'b00;

		assign VGA_VS = av_dis ? 1'bZ      : 1'b1;
		assign VGA_HS = av_dis ? 1'bZ      : 1'b1;
		assign VGA_R  = av_dis ? 6'bZZZZZZ : 6'b000000;
		assign VGA_G  = av_dis ? 6'bZZZZZZ : 6'b000000;
		assign VGA_B  = av_dis ? 6'bZZZZZZ : 6'b000000;
	`elsif MISTER_HDMI_ONLY
		// Keep shared extension-board inputs usable, but do not drive analog video.
		wire cs1 = 1'b0;
		wire de1 = 1'b0;
		wire [1:0] vga_r = 2'b00;
		wire [1:0] vga_g = 2'b00;
		wire [1:0] vga_b = 2'b00;

		assign VGA_VS = av_dis ? 1'bZ      : 1'b1;
		assign VGA_HS = av_dis ? 1'bZ      : 1'b1;
		assign VGA_R  = av_dis ? 6'bZZZZZZ : 6'b000000;
		assign VGA_G  = av_dis ? 6'bZZZZZZ : 6'b000000;
		assign VGA_B  = av_dis ? 6'bZZZZZZ : 6'b000000;
	`else
	// Subcarrier generation for external encoders (independent of YC module)
	reg  [39:0] sub_accum;
	always @(posedge clk_vid) sub_accum <= sub_accum + PhaseInc;

	// 1-bit output for positive/negative of wave, no LUT required. Output 1 if disabled for further logic
	reg subcarrier_out;
	always @(posedge clk_vid) subcarrier_out <= ~(subcarrier & csync_en & ~ypbpr_en & ~forced_scandoubler & ~vgas_en) | sub_accum[39];


	wire [23:0] vgas_o;
	wire vgas_hs, vgas_vs, vgas_cs, vgas_de;
	`ifndef MISTER_DEBUG_NOHDMI
		vga_out vga_scaler_out
		(
			.clk(clk_hdmi),
			.ypbpr_en(ypbpr_en),
			.hsync(hdmi_hs_osd),
			.vsync(hdmi_vs_osd),
			.csync(hdmi_cs_osd),
			.de(hdmi_de_osd),
			.dout(vgas_o),
			.din({24{hdmi_de_osd}} & hdmi_data_osd),
			.hsync_o(vgas_hs),
			.vsync_o(vgas_vs),
			.csync_o(vgas_cs),
			.de_o(vgas_de)
		);
	`else
		assign {vgas_o, vgas_hs, vgas_vs, vgas_cs, vgas_de} = 0;
	`endif

	wire [23:0] vga_o, vga_o_t;
	wire vga_hs, vga_vs, vga_cs, vga_de, vga_hs_t, vga_vs_t, vga_cs_t, vga_de_t;
	vga_out vga_out
	(
		.clk(clk_vid),
		.ypbpr_en(ypbpr_en),
		.hsync(native_analog_hs),
		.vsync(native_analog_vs),
		.csync(native_analog_cs),
		.de(native_analog_de),
		.dout(vga_o_t),
		.din(native_analog_data),
		.hsync_o(vga_hs_t),
		.vsync_o(vga_vs_t),
		.csync_o(vga_cs_t),
		.de_o(vga_de_t)
	);

	`ifndef MISTER_DISABLE_YC
		assign {vga_o, vga_hs, vga_vs, vga_cs, vga_de } = ~yc_en ? {vga_o_t, vga_hs_t, vga_vs_t, vga_cs_t, vga_de_t } : {yc_o, yc_hs, yc_vs, yc_cs, yc_de };
	`else
		assign {vga_o, vga_hs, vga_vs, vga_cs, vga_de } =  {vga_o_t, vga_hs_t, vga_vs_t, vga_cs_t, vga_de_t } ;
	`endif

	wire vgas_en = vga_fb | vga_scaler;

	wire cs1 = vgas_en ? vgas_cs : vga_cs;
	wire de1 = vgas_en ? vgas_de : vga_de;

	assign VGA_VS = av_dis ? 1'bZ      :(((vgas_en ? (~vgas_vs ^ VS[12])                         : VGA_DISABLE ? 1'd1 : ~vga_vs) | csync_en) & subcarrier_out);
	assign VGA_HS = av_dis ? 1'bZ      :  (vgas_en ? ((csync_en ? ~vgas_cs : ~vgas_hs) ^ HS[12]) : VGA_DISABLE ? 1'd1 : (csync_en ? ~vga_cs : ~vga_hs));
	assign VGA_R  = av_dis ? 6'bZZZZZZ :   vgas_en ? vgas_o[23:18]                               : VGA_DISABLE ? 6'd0 : vga_o[23:18];
	assign VGA_G  = av_dis ? 6'bZZZZZZ :   vgas_en ? vgas_o[15:10]                               : VGA_DISABLE ? 6'd0 : vga_o[15:10];
	assign VGA_B  = av_dis ? 6'bZZZZZZ :   vgas_en ? vgas_o[7:2]                                 : VGA_DISABLE ? 6'd0 : vga_o[7:2]  ;

	wire [1:0] vga_r  = vgas_en ? vgas_o[17:16] : VGA_DISABLE ? 2'd0 : vga_o[17:16];
	wire [1:0] vga_g  = vgas_en ? vgas_o[9:8]   : VGA_DISABLE ? 2'd0 : vga_o[9:8];
	wire [1:0] vga_b  = vgas_en ? vgas_o[1:0]   : VGA_DISABLE ? 2'd0 : vga_o[1:0];
	`endif
`endif

reg video_sync = 0;
always @(posedge clk_vid) begin
	reg [11:0] line_cnt  = 0;
	reg [11:0] sync_line = 0;
	reg  [1:0] hs_cnt = 0;
	reg        old_hs;

	old_hs <= hs_fix;
	if(~old_hs & hs_fix) begin

		video_sync <= (sync_line == line_cnt);

		line_cnt <= line_cnt + 1'd1;
		if(~hs_cnt[1]) begin	
			hs_cnt <= hs_cnt + 1'd1;
			if(hs_cnt[0]) begin
				sync_line <= (line_cnt - vs_line);
				line_cnt <= 0;
			end
		end
	end

	if(de_emu) hs_cnt <= 0;
end

/////////////////////////  Audio output  ////////////////////////////////

assign SDCD_SPDIF = (mcp_en & ~spdif) ? 1'b0 : 1'bZ;

`ifndef MISTER_DUAL_SDRAM
	wire analog_l, analog_r;

	assign AUDIO_SPDIF = av_dis ? 1'bZ : (SW[0] | mcp_en) ? HDMI_LRCLK : spdif;
	assign AUDIO_R     = av_dis ? 1'bZ : (SW[0] | mcp_en) ? HDMI_I2S   : analog_r;
	assign AUDIO_L     = av_dis ? 1'bZ : (SW[0] | mcp_en) ? HDMI_SCLK  : analog_l;
`endif

assign HDMI_MCLK = clk_audio;
wire clk_audio;

pll_audio pll_audio
(
	.refclk(FPGA_CLK3_50),
	.rst(0),
	.outclk_0(clk_audio)
);

wire spdif;
`ifdef MISTER_DISABLE_AUDIO
	// NDS sound is not part of the first alpha. Keep clk_audio for the DDR
	// service and HDMI scaler palette, but remove the silent mixer cone.
	assign spdif      = 1'b0;
	assign HDMI_SCLK  = 1'b0;
	assign HDMI_LRCLK = 1'b0;
	assign HDMI_I2S   = 1'b0;
`ifndef MISTER_DUAL_SDRAM
	assign analog_l   = 1'b0;
	assign analog_r   = 1'b0;
`endif
`else
audio_out audio_out
(
	.reset(reset | areset),
	.clk(clk_audio),

	.att(vol_att),
	.boost(vol_boost),
	.mix(audio_mix),
	.sample_rate(audio_96k),

	.flt_rate(aflt_rate),
	.cx(acx),
	.cx0(acx0),
	.cx1(acx1),
	.cx2(acx2),
	.cy0(acy0),
	.cy1(acy1),
	.cy2(acy2),

	.is_signed(audio_s),
	.core_l(audio_l),
	.core_r(audio_r),

`ifndef MISTER_DISABLE_ALSA
	.alsa_l(alsa_l),
	.alsa_r(alsa_r),
`else
	.alsa_l(16'd0),
	.alsa_r(16'd0),
`endif

	.i2s_bclk(HDMI_SCLK),
	.i2s_lrclk(HDMI_LRCLK),
	.i2s_data(HDMI_I2S),
`ifndef MISTER_DUAL_SDRAM
	.dac_l(analog_l),
	.dac_r(analog_r),
`endif
	.spdif(spdif)
);
`endif


`ifndef MISTER_DISABLE_ALSA
	wire aspi_sck,aspi_mosi,aspi_ss,aspi_miso;
	cyclonev_hps_interface_peripheral_spi_master spi
	(
		.sclk_out(aspi_sck),
		.txd(aspi_mosi), // mosi
		.rxd(aspi_miso), // miso

		.ss_0_n(aspi_ss),
		.ss_in_n(1)
	);

	wire [28:0] alsa_address;
	wire [63:0] alsa_readdata;
	wire        alsa_ready;
	wire        alsa_req;
	wire        alsa_late;

	wire [15:0] alsa_l, alsa_r;

	alsa alsa
	(
		.reset(reset),
		.clk(clk_audio),

		.ram_address(alsa_address),
		.ram_data(alsa_readdata),
		.ram_req(alsa_req),
		.ram_ready(alsa_ready),

		.spi_ss(aspi_ss),
		.spi_sck(aspi_sck),
		.spi_mosi(aspi_mosi),
		.spi_miso(aspi_miso),

		.pcm_l(alsa_l),
		.pcm_r(alsa_r)
	);
`endif

////////////////  User I/O (USB 3.0 connector) /////////////////////////

assign USER_IO[0] =                       !user_out[0]  ? 1'b0 : 1'bZ;
assign USER_IO[1] =                       !user_out[1]  ? 1'b0 : 1'bZ;
assign USER_IO[2] = !(SW[1] ? HDMI_I2S   : user_out[2]) ? 1'b0 : 1'bZ;
assign USER_IO[3] =                       !user_out[3]  ? 1'b0 : 1'bZ;
assign USER_IO[4] = !(SW[1] ? HDMI_SCLK  : user_out[4]) ? 1'b0 : 1'bZ;
assign USER_IO[5] = !(SW[1] ? HDMI_LRCLK : user_out[5]) ? 1'b0 : 1'bZ;
assign USER_IO[6] =                       !user_out[6]  ? 1'b0 : 1'bZ;

assign user_in[0] =         USER_IO[0];
assign user_in[1] =         USER_IO[1];
assign user_in[2] = SW[1] | USER_IO[2];
assign user_in[3] =         USER_IO[3];
assign user_in[4] = SW[1] | USER_IO[4];
assign user_in[5] = SW[1] | USER_IO[5];
assign user_in[6] =         USER_IO[6];


///////////////////  User module connection ////////////////////////////

wire        clk_sys;
wire [15:0] audio_l, audio_r;
wire        audio_s;
wire  [1:0] audio_mix;
wire  [1:0] scanlines;
wire  [7:0] r_out, g_out, b_out, hr_out, hg_out, hb_out;
wire        vs_fix, hs_fix, de_emu, vs_emu, hs_emu, f1;
wire        hvs_fix, hhs_fix, hde_emu;
wire        clk_vid, ce_pix, clk_ihdmi, ce_hpix;
wire        vga_force_scaler;

wire        ram_clk;
wire [28:0] ram_address;
wire [7:0]  ram_burstcount;
wire        ram_waitrequest;
wire [63:0] ram_readdata;
wire        ram_readdatavalid;
wire        ram_read;
wire [63:0] ram_writedata;
wire [7:0]  ram_byteenable;
wire        ram_write;

wire        led_user;
wire  [1:0] led_power;
wire  [1:0] led_disk;
wire  [1:0] btn;

sync_fix sync_v(clk_vid, vs_emu, vs_fix);
sync_fix sync_h(clk_vid, hs_emu, hs_fix);

wire  [6:0] user_out, user_in;

assign clk_ihdmi= clk_vid;
assign ce_hpix  = vga_ce_sl;
assign hr_out   = vga_data_sl[23:16];
assign hg_out   = vga_data_sl[15:8];
assign hb_out   = vga_data_sl[7:0];
assign hhs_fix  = vga_hs_sl;
assign hvs_fix  = vga_vs_sl;
assign hde_emu  = vga_de_sl;

wire uart_dtr;
wire uart_dsr;
wire uart_cts;
wire uart_rts;
wire uart_rxd;
wire uart_txd;

wire osd_status;

wire        fb_en;
wire  [4:0] fb_fmt;
wire [11:0] fb_width;
wire [11:0] fb_height;
wire [31:0] fb_base;
wire [13:0] fb_stride;


`ifdef MISTER_FB
	`ifdef MISTER_FB_PALETTE
		wire        fb_pal_clk;
		wire  [7:0] fb_pal_a;
		wire [23:0] fb_pal_d;
		wire [23:0] fb_pal_q;
		wire        fb_pal_wr;
	`endif
	wire   fb_force_blank;
`else
	assign fb_en = 0;
	assign fb_fmt = 0;
	assign fb_width = 0;
	assign fb_height = 0;
	assign fb_base = 0;
	assign fb_stride = 0;
`endif

emu emu
(
	.CLK_50M(FPGA_CLK2_50),
	.RESET(reset),
	.NDS_F2H_IRQ(nds_f2h_irq),
	.HPS_BUS({f1, HDMI_TX_VS, 
				 clk_100m, clk_ihdmi,
				 native_digital_ce, native_digital_de, native_digital_hs, native_digital_vs,
				 io_wait, clk_sys, io_fpga, io_uio, io_strobe, io_wide, io_din, io_dout}),

`ifdef MISTER_DUAL_SDRAM
    .NDS_NATIVE_OUTPUT_ALLOWED(1'b0),
`elsif MISTER_HDMI_ONLY
    .NDS_NATIVE_OUTPUT_ALLOWED(1'b0),
`elsif NDS_HDMI_SCALER_ONLY
    .NDS_NATIVE_OUTPUT_ALLOWED(1'b0),
`else
    .NDS_NATIVE_OUTPUT_ALLOWED(~vga_fb & ~vga_scaler),
`endif
    .NDS_SPLIT_ACTIVE(nds_split_active),
    .NDS_CRT_ACTIVE(nds_crt_active),
    .NDS_ANALOG_R(nds_analog_data[23:16]),
    .NDS_ANALOG_G(nds_analog_data[15:8]),
    .NDS_ANALOG_B(nds_analog_data[7:0]),
    .NDS_ANALOG_HS(nds_analog_hs), .NDS_ANALOG_VS(nds_analog_vs),
    .NDS_ANALOG_DE(nds_analog_de), .NDS_ANALOG_CE(nds_analog_ce),
	.VGA_R(r_out),
	.VGA_G(g_out),
	.VGA_B(b_out),
	.VGA_HS(hs_emu),
	.VGA_VS(vs_emu),
	.VGA_DE(de_emu),
	.VGA_F1(f1),
	.VGA_SCALER(vga_force_scaler),

`ifndef MISTER_DUAL_SDRAM
	.VGA_DISABLE(VGA_DISABLE),
`endif

	.HDMI_WIDTH(direct_video ? 12'd0 : hdmi_width),
	.HDMI_HEIGHT(direct_video ? 12'd0 : hdmi_height),
	.HDMI_FREEZE(freeze),
	.HDMI_BLACKOUT(hdmi_blackout),
	.HDMI_BOB_DEINT(bob_deint),

	.CLK_VIDEO(clk_vid),
	.CE_PIXEL(ce_pix),
	.VGA_SL(scanlines),
	.VIDEO_ARX(ARX),
	.VIDEO_ARY(ARY),
`ifdef NDS_TATE
    .VIDEO_ROTATION(tate_rotation),
    .VIDEO_ROTATION_APPLIED(tate_applied),
    .VIDEO_SOURCE_WIDTH(tate_source_width),
    .VIDEO_SOURCE_HEIGHT(tate_source_height),
`endif

`ifdef MISTER_FB
	.FB_EN(fb_en),
	.FB_FORMAT(fb_fmt),
	.FB_WIDTH(fb_width),
	.FB_HEIGHT(fb_height),
	.FB_BASE(fb_base),
	.FB_STRIDE(fb_stride),
	.FB_VBL(fb_vbl),
	.FB_LL(lowlat),
	.FB_FORCE_BLANK(fb_force_blank),

`ifdef MISTER_FB_PALETTE
	.FB_PAL_CLK (fb_pal_clk),
	.FB_PAL_ADDR(fb_pal_a),
	.FB_PAL_DOUT(fb_pal_d),
	.FB_PAL_DIN (fb_pal_q),
	.FB_PAL_WR  (fb_pal_wr),
`endif

`endif

	.LED_USER(led_user),
	.LED_POWER(led_power),
	.LED_DISK(led_disk),

	.CLK_AUDIO(clk_audio),
	.AUDIO_L(audio_l),
	.AUDIO_R(audio_r),
	.AUDIO_S(audio_s),
	.AUDIO_MIX(audio_mix),

	.ADC_BUS({ADC_SCK,ADC_SDO,ADC_SDI,ADC_CONVST}),

	.DDRAM_CLK(ram_clk),
	.DDRAM_ADDR(ram_address),
	.DDRAM_BURSTCNT(ram_burstcount),
	.DDRAM_BUSY(ram_waitrequest),
	.DDRAM_DOUT(ram_readdata),
	.DDRAM_DOUT_READY(ram_readdatavalid),
	.DDRAM_RD(ram_read),
	.DDRAM_DIN(ram_writedata),
	.DDRAM_BE(ram_byteenable),
	.DDRAM_WE(ram_write),

	.SDRAM_DQ(SDRAM_DQ),
	.SDRAM_A(SDRAM_A),
	.SDRAM_DQML(SDRAM_DQML),
	.SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_BA(SDRAM_BA),
	.SDRAM_nCS(SDRAM_nCS),
	.SDRAM_nWE(SDRAM_nWE),
	.SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCAS(SDRAM_nCAS),
	.SDRAM_CLK(SDRAM_CLK),
	.SDRAM_CKE(SDRAM_CKE),

`ifdef MISTER_DUAL_SDRAM
	.SDRAM2_DQ(SDRAM2_DQ),
	.SDRAM2_A(SDRAM2_A),
	.SDRAM2_BA(SDRAM2_BA),
	.SDRAM2_nCS(SDRAM2_nCS),
	.SDRAM2_nWE(SDRAM2_nWE),
	.SDRAM2_nRAS(SDRAM2_nRAS),
	.SDRAM2_nCAS(SDRAM2_nCAS),
	.SDRAM2_CLK(SDRAM2_CLK),
	.SDRAM2_EN(io_dig),
`endif

	.BUTTONS(btn),
	.OSD_STATUS(osd_status),

	.SD_SCK(SD_CLK),
	.SD_MOSI(SD_MOSI),
	.SD_MISO(SD_MISO),
	.SD_CS(SD_CS),
	.SD_CD(SD_CD),

	.UART_CTS(uart_rts),
	.UART_RTS(uart_cts),
	.UART_RXD(uart_txd),
	.UART_TXD(uart_rxd),
	.UART_DTR(uart_dsr),
	.UART_DSR(uart_dtr),

	.USER_OUT(user_out),
	.USER_IN(user_in)
);

endmodule

/////////////////////////////////////////////////////////////////////

module sync_fix
(
	input clk,
	
	input sync_in,
	output sync_out
);

assign sync_out = sync_in ^ pol;

reg pol;
always @(posedge clk) begin
	reg [31:0] cnt;
	reg s1,s2;

	s1 <= sync_in;
	s2 <= s1;
	cnt <= s2 ? (cnt - 1) : (cnt + 1);

	if(~s2 & s1) begin
		cnt <= 0;
		pol <= cnt[31];
	end
end

endmodule

/////////////////////////////////////////////////////////////////////

// CSync generation
// Shifts HSync left by 1 HSync period during VSync

module csync
(
	input  clk,
	input  hsync,
	input  vsync,

	output csync
);

assign csync = (csync_vs ^ csync_hs);

reg csync_hs, csync_vs;
always @(posedge clk) begin
	reg prev_hs;
	reg [15:0] h_cnt, line_len, hs_len;

	// Count line/Hsync length
	h_cnt <= h_cnt + 1'd1;

	prev_hs <= hsync;
	if (prev_hs ^ hsync) begin
		h_cnt <= 0;
		if (hsync) begin
			line_len <= h_cnt - hs_len;
			csync_hs <= 0;
		end
		else hs_len <= h_cnt;
	end
	
	if (~vsync) csync_hs <= hsync;
	else if(h_cnt == line_len) csync_hs <= 1;
	
	csync_vs <= vsync;
end

endmodule
