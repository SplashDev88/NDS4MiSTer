// ARM7 SPI bus 0x040001C0: SPICNT (word bits 15:0) and SPIDATA (bits 23:16),
// with the power manager, firmware flash and touchscreen controller behind
// it, after melonDS's SPI (behaviour only) and GBATEK "DS Serial Peripheral
// Interface Bus (SPI)".
//
// SPICNT keeps bits 15,14,11,10,9:8,1:0 of a 16- or 32-bit write (8-bit
// writes to it are ignored, as in melonDS); bit 7 is busy. A SPIDATA write
// with the bus enabled and not busy sends one byte: the selected device
// answers at once (the answer reads back from SPIDATA once busy drops; reads
// return 0 while disabled or busy) and busy lasts 64 << baud DS clocks, as
// melonDS's transfer event. Without bit 11 (hold) the device's chip select is
// released after the byte; clearing bit 15 releases it too. The transfer end
// pulses `irq` when bit 14 is set. A 32-bit write writes SPICNT first, then
// SPIDATA under the new SPICNT. One answer register serves all devices, as
// the hardware's shift register (melonDS keeps one per device).
//
// Power manager (device 0): register index byte (bit 7 = read, bits 2:0 =
// register), then every further byte reads or writes that register;
// melonDS's NDS registers: 0 control (7 bits; a write with bit 6 pulses
// pwr_off), 1 battery (0 = good, read-only), 2 amplifier (1 bit), 3 volume
// (2 bits), 4 backlight (0x40 | 4 bits), 5-7 read 0.
//
// Firmware flash (device 1), 256 KiB read from a copy in external memory (fw_half: a 128 KiB firmware.bin, the
// DS-mode flash of a DSi or 3DS, mirrored across the 256 KiB as there: address bit 17 ignored, so fixed DS offsets
// such as the user settings at 0x3FE00 and the WiFi settings at 0x3FA00 read the image's 0x1FE00 and 0x1FA00):
// READ 03h (3 address bytes, then data), FAST READ 0Bh (3 address bytes, one
// dummy byte, then data; GBATEK, melonDS does not implement it), RDSR 05h,
// WREN 06h / WRDI 04h (status bit 1), RDID 9Fh (20h 40h 12h, then 0).
// PW 0Ah answers as melonDS (0 for address bytes, then the written byte). With FWR it writes the image, only after a
// WREN and only in the two user settings pages (the image's last 512 bytes: 0x3FE00, or 0x1FE00 of a 128 KiB one), so
// a stray write can't damage the firmware; the address stays in its 256-byte page. The bytes go to the image as they
// come (the chip writes the page when it is released). The release ends the write enable, and the status register then
// shows busy (bit 0) once: on the chip for some 11 ms, here for one status byte (a release right after the three
// address bytes counts as a write too). Not built: PP 02h (it only clears
// bits), the erases, and writes elsewhere (the WiFi settings); the DS's firmware uses PW (ds-rules R404). Without FWR
// no command writes the flash.
// Others answer FFh. A data byte is fetched from its word when it is asked for,
// no queue: fw_req is held until fw_ack and holds busy (a byte's 64+ DS clocks
// cover the memory port's latency unless the port is badly behind; docs/ds-rules.md);
// fw_addr is the byte address's word, which no byte can move meanwhile; byte 0 is fw_rdata[7:0].
//
// Touchscreen (device 2), TSC2046 as melonDS: a byte with bit 7 set is a
// control byte that starts a conversion of channel bits 6:4 (8-bit mode,
// bit 3, clears the low 4 bits); the next two bytes return the 12-bit result
// (bits 11:5, then 4:0 << 3), later bytes 0. Channel 1 is Y, 5 is X, 6 the
// microphone (800h at rest, simulated wind while held), the others FFFh. Pen up reads X 0 and Y FFFh;
// pen down gives raw = ((t * k) >> 8) + o clamped to 0..4095, t the cursor pixel
// tx/ty taken at the control byte, k (unsigned 6.8, below 64 adc steps a pixel)
// and o (signed, 14 bits) that axis's calibration: the boot program inverts the
// loaded firmware's own calibration points (sw/boot/boot7.s tscal), so a game
// converting with them, from the RAM copy or the flash, gets the cursor's pixel
// (ds-rules R119). Reset: k 16.0, o 8 (raw = t * 16 + 8). The product is shifted
// in over 8 clocks after the control byte, long before its first answer byte
// (64 DS clocks at least).
// TCQ: the touch conversion's tc_p is cleared a clock after the control byte, from a flag, and the steps wait for that clock (timing:
// #4419 the fabric's request -> tc_p -1.014 ns). The answer bytes come at least 64 ticks later, the conversion takes 10 clocks
// RDZ (nds_io RDZ): io_rdata is 0 but in the clock after a read's request
module nds_spi #(parameter bit FWR = 1'b0, parameter bit TCQ = 1'b0, parameter bit RDZ = 1'b0) (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,
    input  logic        io_req,
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [31:0] io_wdata,
    output logic [31:0] io_rdata,
    output logic        irq,
    output logic        pwr_off,
    output logic [1:0]  bl_off,       // {upper, lower} screen's backlight off (register 0 bits 3, 2): the screen is dark
    // firmware image
    output wire         fw_req,
    output wire  [17:2] fw_addr,
    input  logic        fw_half,    // the firmware image is 128 KiB: mirrored (static from before the core runs)
    input  logic        fw_ack,
    input  logic [31:0] fw_rdata,
    output wire         fw_we,      // (FWR) the request writes byte fw_wd at fw_be; acked once taken
    output wire  [7:0]  fw_wd,
    output wire  [3:0]  fw_be,
    // touchscreen
    input  logic        mic, pen,
    input  logic [7:0]  tx,
    input  logic [7:0]  ty,
    input  logic [13:0] kx, ky,         // calibration scale per axis, unsigned 6.8 (nds_io 0xF08)
    input  logic [13:0] ox, oy,         // calibration offset per axis, signed (nds_io 0xF0C)
    output logic        pen_down
);
    // ---- SPICNT
    logic       en, ie, hold, m16, busy;
    logic [1:0] dev, baud;
    logic [8:0] tmr;
    logic [7:0] sd;             // answer byte

    wire       wcnt  = io_req && io_we && io_be[1:0] == 2'b11;
    wire       wdat  = io_req && io_we && io_be[2];
    wire       n_en   = wcnt ? io_wdata[15] : en;
    wire       n_hold = wcnt ? io_wdata[11] : hold;
    wire [1:0] n_dev  = wcnt ? io_wdata[9:8] : dev;
    wire [1:0] n_baud = wcnt ? io_wdata[1:0] : baud;
    wire [7:0] v     = io_wdata[23:16];
    wire       go    = wdat && n_en && !busy;
    wire       rel   = (go && !n_hold) || (wcnt && en && !io_wdata[15]);
    wire [1:0] rdev  = go ? n_dev : dev;

    // ---- firmware flash
    logic        f_wel, f_wait;
    // the flash command only as the class it is tested for (taken at the byte): 0 any other, 1 03, 2 0B, 3 05, 4 0A, 5 9F
    logic [2:0]  f_cmd;
    function automatic logic [2:0] fcls(input logic [7:0] v);
        case (v)
`ifdef SPI_FCLS_MUT
            8'h03: fcls = 3'd1; 8'h0B: fcls = 3'd1;                  // (mutant: FAST READ taken as READ)
`else
            8'h03: fcls = 3'd1; 8'h0B: fcls = 3'd2;
`endif
            8'h05: fcls = 3'd3; 8'h0A: fcls = 3'd4; 8'h9F: fcls = 3'd5; default: fcls = 3'd0;
        endcase
    endfunction
    logic [2:0]  f_pos;
    // chip select held: a command byte sets f_pos to 1 (it saturates at 7, never wraps) and every release clears
    // both, so it is f_pos != 0, a view
`ifdef SPI_FH_MUT
    wire         f_hold = f_pos > 3'd1;                // (mutant: the command byte not counted)
`else
    wire         f_hold = f_pos != 3'd0;
`endif
    logic [17:0] f_ra;          // next byte address
    // the incrementer in a DSP block (nds_dsp_add): the chip is short of LABs
    logic [18:0] f_ra1;
    // (f_ra1: u_ra1 below, with the touch step's sum)
    assign fw_req  = f_wait;
`ifdef SPI_FOLD_MUT
    assign fw_addr = {1'b0, f_ra[16:2]};                       // (mutant: folded whatever the image's size)
`elsif SPI_NOFOLD_MUT
    assign fw_addr = f_ra[17:2];                               // (mutant: never folded, as before)
`else
    assign fw_addr = {f_ra[17] && !fw_half, f_ra[16:2]};
`endif

    wire        f_go    = go && n_dev == 2'd1;
    wire        f_rdc   = f_cmd == 3'd1 || f_cmd == 3'd2;
    wire [17:0] f_na    = {f_ra[9:0], v};
    wire        f_take  = f_wait && fw_ack;
    // (FWR) a page write's byte: the answer byte is the written one and stays put while busy
    logic        f_we, f_wip;
    assign fw_we = FWR && f_we, fw_wd = sd, fw_be = 4'b0001 << f_ra[1:0];
`ifdef SPI_FWALL_MUT
    wire        f_set   = 1'b1;                                // (mutant: the whole image writable)
`elsif SPI_FWHALF_MUT
    wire        f_set   = &f_ra[17:9];                         // (mutant: a 128 KiB image's own address of the pages refused)
`else
    wire        f_set   = &f_ra[16:9] && (f_ra[17] || fw_half);
`endif
    logic [7:0] f_byte;
    always_comb case (f_ra[1:0])
        2'd0: f_byte = fw_rdata[7:0];
        2'd1: f_byte = fw_rdata[15:8];
        2'd2: f_byte = fw_rdata[23:16];
        2'd3: f_byte = fw_rdata[31:24];
    endcase

    // ---- power manager
    logic       p_hold, p_rd;
    logic [2:0] p_reg;
    logic [6:0] p_r0;                 // (reset: sound amplifier and both backlights on, as the DS's firmware leaves it)
    assign bl_off = ~p_r0[3:2];
    logic       p_r2;
    logic [1:0] p_r3;
    logic [3:0] p_r4;
    logic [7:0] p_val;
    always_comb case (p_reg)
        3'd0: p_val = {1'b0, p_r0};
        3'd2: p_val = {7'd0, p_r2};
        3'd3: p_val = {6'd0, p_r3};
        3'd4: p_val = {4'h4, p_r4};
        default: p_val = 8'h00;
    endcase

    // ---- touchscreen
    logic [1:0]  t_pos;         // saturates at 3
    logic [3:0]  t_ctl;         // channel, 8-bit mode
    // the conversion: at a control byte, its axis and pixel; t * k shifted in LSB first, a bit a
    // clock (p = floor((p + bit * k) / 2) eight times is floor(t * k / 256), p < k throughout),
    // then + o and the clamp, combinational at the answer bytes (k and o held in nds_io)
    logic [8:0]  tc_m;              // the pixel's bits still to add, above them a marker: 1 = done
    logic        tc_x;
    logic [13:0] tc_p;
    wire         tc_go  = go && n_dev == 2'd2 && v[7];
    wire  [13:0] tc_k   = tc_x ? kx : ky;
    wire  [13:0] tc_o   = tc_x ? ox : oy;
    // (the step's sum in the free half of u_ra1's DSP block, nds_dsp_add2)
    wire  [14:0] tc_s;
`ifdef SPI_TC_MUT
    wire  [13:0] tc_b   = tc_m[7] ? tc_k : 14'd0;    // (mutant: the pixel's bits MSB first)
`else
    wire  [13:0] tc_b   = tc_m[0] ? tc_k : 14'd0;
`endif
    wire  [17:0] ra_l;              // (f_ra's low 17 bits in the block, bit 17 and its carry here)
    nds_dsp_add2 #(.W0(17), .W1(14)) u_ra1 (.a0(f_ra[16:0]), .b0(17'd1), .s0(ra_l), .a1(tc_p), .b1(tc_b), .s1(tc_s));
    assign f_ra1 = {f_ra[17] && ra_l[17], f_ra[17] ^ ra_l[17], ra_l[16:0]};
    wire  [15:0] tc_sum = {2'b0, tc_p} + {{2{tc_o[13]}}, tc_o};
    logic        tc_q;              // TCQ: a control byte the clock before
    always_ff @(posedge clk) tc_q <= !rst && tc_go;
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && TCQ && go && n_dev == 2'd2 && (tc_m != 9'd1 || tc_q)) $error("nds_spi TCQ: a touch byte during a conversion");
`endif
    generate if (TCQ) begin : g_tcq
        always_ff @(posedge clk) begin
            if (rst) begin tc_x <= 1'b0; tc_m <= 9'd1; end
            else if (tc_go) begin tc_x <= v[6:4] == 3'd5; tc_m <= {1'b1, v[6:4] == 3'd5 ? tx : ty}; end
`ifdef SPI_TCQ_MUT
            else if (tc_m != 9'd1) tc_m <= {1'b0, tc_m[8:1]};               // (mutant: a step lost in the clear's clock)
`else
            else if (tc_m != 9'd1 && !tc_q) tc_m <= {1'b0, tc_m[8:1]};
`endif
            if (rst || tc_q) tc_p <= '0;
            else if (tc_m != 9'd1) tc_p <= tc_s[14:1];
        end
    end else begin : g_tc
    always_ff @(posedge clk) begin
        if (rst) begin tc_x <= 1'b0; tc_p <= '0; tc_m <= 9'd1; end
        else if (tc_go) begin
            tc_x <= v[6:4] == 3'd5; tc_m <= {1'b1, v[6:4] == 3'd5 ? tx : ty}; tc_p <= '0;
        end else if (tc_m != 9'd1) begin
            tc_p <= tc_s[14:1]; tc_m <= {1'b0, tc_m[8:1]};
        end
    end
    end endgenerate
    wire  [11:0] t_raw = tc_sum[15] ? 12'h000 : tc_sum[14:12] != 3'd0 ? 12'hFFF : tc_sum[11:0];    // channels 5 (X), 1 (Y)
    // Blow into Mic. A nonzero LFSR generates broadband ADC samples.
    logic [15:0] wind = 16'h5219;
    always_ff @(posedge clk)
        wind <= {wind[14:0],wind[15]^wind[13]^wind[12]^wind[10]};
    logic [11:0] t_res;
    always_comb begin
        case (t_ctl[3:1])
            3'd1:    t_res = pen ? t_raw : 12'hFFF;
            3'd5:    t_res = pen ? t_raw : 12'h000;
            3'd6:    t_res = mic ? wind[11:0] : 12'h800;
            default: t_res = 12'hFFF;
        endcase
        if (t_ctl[0]) t_res[3:0] = 4'h0;
    end
    assign pen_down = pen;

    always_ff @(posedge clk) begin
        if (rst) begin
            en <= 1'b0; ie <= 1'b0; hold <= 1'b0; m16 <= 1'b0; busy <= 1'b0;
            dev <= '0; baud <= '0; tmr <= '0; sd <= '0; irq <= 1'b0; pwr_off <= 1'b0;
            io_rdata <= '0;
            f_wel <= 1'b0; f_wait <= 1'b0; f_we <= 1'b0; f_wip <= 1'b0;
            f_cmd <= '0; f_pos <= '0; f_ra <= '0;
            p_hold <= 1'b0; p_rd <= 1'b0; p_reg <= '0;
            p_r0 <= 7'h0D; p_r2 <= 1'b0; p_r3 <= '0; p_r4 <= '0;
            t_pos <= '0; t_ctl <= '0;
        end else begin
            irq <= 1'b0;
            pwr_off <= 1'b0;
            io_rdata <= {8'd0, en && !busy ? sd : 8'd0,
                         en, ie, 2'd0, hold, m16, dev, busy, 5'd0, baud};
`ifdef SPI_RDZ_MUT
            if (RDZ && !io_req) io_rdata <= '0;                         // (mutant: a write's answer shows the word too; harmless by the contract)
`else
            if (RDZ && !(io_req && !io_we)) io_rdata <= '0;
`endif

            if (wcnt) begin
                en <= io_wdata[15]; ie <= io_wdata[14]; hold <= io_wdata[11];
                m16 <= io_wdata[10]; dev <= io_wdata[9:8]; baud <= io_wdata[1:0];
            end

            // transfer time; a firmware byte still on its way holds busy
            if (go) begin
                busy <= 1'b1;
                // (64 << baud) - 1: 63, 127, 255 or 511, its three top bits from the baud, no shift or subtract
`ifdef SPI_TMR_MUT
                tmr <= {n_baud == 2'd3, n_baud[1], n_baud[0], 6'h3F};   // (mutant: baud 2 loses bit 6)
`else
                tmr <= {n_baud == 2'd3, n_baud[1], n_baud != 2'd0, 6'h3F};
`endif
            end else if (busy && tick) begin
                if (tmr != 9'd0) tmr <= tmr - 9'd1;
                else if (!f_wait) begin busy <= 1'b0; irq <= ie; end
            end

            // power manager
            if (go && n_dev == 2'd0) begin
                if (!p_hold) begin
                    p_hold <= 1'b1; p_rd <= v[7]; p_reg <= v[2:0]; sd <= 8'h00;
                end else if (p_rd) sd <= p_val;
                else case (p_reg)
                    3'd0: begin p_r0 <= v[6:0]; pwr_off <= v[6]; end
                    3'd2: p_r2 <= v[0];
                    3'd3: p_r3 <= v[1:0];
                    3'd4: p_r4 <= v[3:0];
                    default: ;
                endcase
            end

            // touchscreen
            if (go && n_dev == 2'd2) begin
                sd <= t_pos == 2'd1 ? {1'b0, t_res[11:5]} :
                      t_pos == 2'd2 ? {t_res[4:0], 3'd0} : 8'h00;
                if (v[7]) begin t_pos <= 2'd1; t_ctl <= v[6:3]; end
                else if (t_pos != 2'd3) t_pos <= t_pos + 2'd1;
            end

            // firmware flash: commands
            if (f_go) begin
                if (!f_hold) begin
                    f_cmd <= fcls(v); f_pos <= 3'd1; sd <= 8'h00;
                    if (v == 8'h04) f_wel <= 1'b0;
                    if (v == 8'h06) f_wel <= 1'b1;
                end else begin
                    if (f_pos != 3'd7) f_pos <= f_pos + 3'd1;
                    case (f_cmd)
                        3'd1, 3'd2:
                            if (f_pos <= 3'd3) begin f_ra <= f_na; sd <= 8'h00; end
                            else if (f_cmd == 3'd2 && f_pos == 3'd4) sd <= 8'h00;
                            else begin f_wait <= 1'b1; f_we <= 1'b0; end
                        3'd3: begin sd <= {6'd0, f_wel, f_wip}; f_wip <= 1'b0; end
                        3'd4: begin
                            sd <= f_pos <= 3'd3 ? 8'h00 : v;
                            if (FWR) begin
                                if (f_pos <= 3'd3) f_ra <= f_na;
`ifdef SPI_WREN_MUT
                                else if (f_set) begin f_wait <= 1'b1; f_we <= 1'b1; end          // (mutant: without WREN)
`else
                                else if (f_set && f_wel) begin f_wait <= 1'b1; f_we <= 1'b1; end
`endif
                            end
                        end
                        3'd5: sd <= f_pos == 3'd1 ? 8'h20 : f_pos == 3'd2 ? 8'h40 :
                                     f_pos == 3'd3 ? 8'h12 : 8'h00;
                        default: begin f_pos <= f_pos; sd <= 8'hFF; end
                    endcase
                end
            end

            // firmware flash: the byte asked for
            if (f_take) begin
                f_wait <= 1'b0; f_ra[7:0] <= f_ra1[7:0];
`ifdef SPI_PAGE_MUT
                f_ra[17:8] <= f_ra1[17:8];                     // (mutant: a write runs on into the next page)
`else
                if (!fw_we) f_ra[17:8] <= f_ra1[17:8];
`endif
                if (!fw_we) sd <= f_byte;
            end

            // chip select release
            if (rel) case (rdev)
                2'd0: p_hold <= 1'b0;
                2'd1: begin
                    f_pos <= '0; f_cmd <= '0;
`ifndef SPI_WEL_MUT
                    if (FWR && f_cmd == 3'd4 && f_pos[2]) begin f_wel <= 1'b0; f_wip <= f_wel; end    // (mutant: the write enable stays)
`endif
                end
                2'd2: t_pos <= '0;
                default: ;
            endcase
        end
    end
endmodule
