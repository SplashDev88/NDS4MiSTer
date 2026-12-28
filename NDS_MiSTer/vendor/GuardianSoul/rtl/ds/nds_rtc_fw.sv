// SPDX-License-Identifier: MIT
// The DS's real-time clock with its calendar in firmware (core_top_ds SHELL_CPU; nds_rtc.sv is the same chip all in
// logic and the reference, its header has the register, the commands and the DS rules). Hardware is the serial link
// at 0x04000138 and a 32-byte memory that holds every register as a game reads it out; SERV (sw/scpu/rtc.h) counts
// the seconds, keeps the calendar, converts the hour and corrects written fields as the DS does.
//
// Memory: 0-6 / 8-14 the time (year, month, day, day of week, hour with its PM bit, minute, second), twice: games
// read and write the copy `bank` names, the firmware prepares the other and flips. A flip is refused from a
// transfer's start (act) until the firmware has cleared act, so a transfer never sees two times, and the firmware
// never publishes over a write it has not read. 7 and 15 stay 0 (the bytes past the last).
// 16-18 INT1, 20-22 INT2 (19, 23 stay 0), 24 status 1, 25 clock adjust, 26 status 2, 27 free register.
// A written byte reads back as written until the firmware's next frame (16.7 ms at most): for valid values the only
// difference is the hour's PM bit. Status 1 bit 7 (power-on) always reads 0: the boot program cleared it before any
// game ran.
//
// Firmware port (clk_bus, half of clk and in phase, so a strobe is two clocks): fw_we with fw_d: [15] write byte
// [7:0] at [12:8]; [14] read the byte at [12:8], on fw_r[7:0] until the next command or a transfer; [13] with neither:
// [0] clear act (while no transfer runs), [1] flip to bank [2] and clear dirty (unless act: so a write is never
// forgotten unread).
module nds_rtc_fw (
    input  logic        clk,
    input  logic        rst,
    input  logic        io_req,
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [31:0] io_wdata,
    output logic [31:0] io_rdata,
    input  logic        fw_we,
    input  logic [15:0] fw_d,
    output logic [8:0]  fw_r             // {act, the byte read; after any other command [1:0] are {bank, dirty}}
);
    logic        fw_act = 1'b1;          // a transfer has started since the firmware cleared it
    logic        fw_dirty = 1'b0;        // a game wrote a register since the last flip
    logic        fw_st = 1'b0;
    logic [7:0]  io;
    logic [6:0]  in_b;
    logic [2:0]  bitn, pos;              // the bit of this byte; the data byte (stops at 7)
    logic        have, c_ok, c_rd;       // the command byte is in; it is one; it reads
    logic [2:0]  c_reg;
    logic        s2_2 = 1'b0;            // status 2 bit 2: INT1 takes three bytes, not one (no reset: the clock's own registers run on
                                         // through a DS that switches itself off, core_top_ds PWR_RESTART)
    logic        bank = 1'b0;

    // the register: a write with CS (bit 2) high and SCK (bit 1) low clocks one bit, in (bit 4 set) or out
    wire        wr     = io_req && io_we && io_be[0];
    wire [7:0]  val    = io_wdata[7:0];
    wire        clk_lo = wr && val[2] && io[2] && !val[1];
    wire        byte_e = clk_lo && bitn == 3'd7;
    wire        byte_in = byte_e && val[4];
    wire [7:0]  bv     = {val[0], in_b};
    wire [7:0]  cmd_b  = bv[7:4] == 4'h6 ? {bv[0], bv[1], bv[2], bv[3], 4'h6} : bv;

    // the byte's place: time (date and time, time) or a setting, and whether the register has that byte
    wire        tim    = c_reg[1:0] == 2'd2;
    wire        one    = c_reg[1:0] == 2'd0 || c_reg[1:0] == 2'd3 || (c_reg == 3'd1 && !s2_2);
    wire [4:0]  a      = tim ? {1'b0, bank, pos[2] || c_reg[2], pos[1:0]} :
                         c_reg[1:0] == 2'd1 ? {2'b10, c_reg[2], one ? 2'd2 : pos[1:0]} : {3'b110, c_reg[2], c_reg[0]};
`ifdef RTCF_MUT1
    wire        there  = 1'b1;                                   // (mutant: bytes past a register's last)
`else
    wire        there  = one ? pos == 3'd0 : c_reg == 3'd2 ? pos != 3'd7 : !pos[2] && pos[1:0] != 2'd3;
`endif
    wire        hw_w   = byte_in && have && c_ok && there;

    (* ramstyle = "MLAB, no_rw_check" *) logic [7:0] rm [0:31];
    logic [7:0] rq;
    logic       w_v;                     // (a game's byte lands a clock later: the write decode starts at the fabric's request)
    logic [7:0] w_b;
    logic [4:0] w_a;
    wire        f_w = fw_we && fw_d[15];
    always_ff @(posedge clk) begin
        w_v <= hw_w; w_b <= bv; w_a <= a;
        if (w_v || f_w) rm[w_v ? w_a : fw_d[12:8]] <= w_v ? w_b : fw_d[7:0];
        if (io[2] || (fw_we && fw_d[14])) rq <= rm[io[2] ? a : fw_d[12:8]];
    end
    wire        obit = have && c_ok && c_rd && there && rq[bitn];
    assign io_rdata = {24'd0, io};
    assign fw_r = {fw_act, rq[7:2], fw_st ? {bank, fw_dirty} : rq[1:0]};
    wire        f_c = fw_we && fw_d[15:13] == 3'b001;

    always_ff @(posedge clk) begin
        if (wr) io <= val[4] ? val : {val[7:1], clk_lo ? obit : io[0]};
        if (!io[2]) begin
            bitn <= 3'd0; pos <= 3'd0; have <= 1'b0;
        end else if (clk_lo) begin
            if (val[4]) in_b <= {val[0], in_b[6:1]};
            bitn <= bitn + 3'd1;
            if (byte_e) begin
                if (have) begin if (pos != 3'd7) pos <= pos + 3'd1; end
                else begin have <= 1'b1; c_ok <= cmd_b[3:0] == 4'h6 && val[4]; c_rd <= cmd_b[7]; c_reg <= cmd_b[6:4]; end
            end
        end
        if (hw_w && c_reg == 3'd4) s2_2 <= bv[2];
        if (hw_w && c_reg == 3'd0 && bv[0]) s2_2 <= 1'b0;        // (the reset command; the firmware clears the rest)
        if (fw_we) fw_st <= !fw_d[14];
        if (io[2]) fw_act <= 1'b1;
        else if (f_c && fw_d[0]) fw_act <= 1'b0;
`ifdef RTCF_MUT2
        if (f_c && fw_d[1] && !io[2]) begin bank <= fw_d[2]; fw_dirty <= 1'b0; end           // (mutant: a flip over a write not read yet)
`else
        if (f_c && fw_d[1] && !io[2] && !fw_act) begin bank <= fw_d[2]; fw_dirty <= 1'b0; end
`endif
        if (hw_w) fw_dirty <= 1'b1;
        if (rst) begin
            io <= '0; have <= 1'b0; bitn <= '0; pos <= '0;
        end
    end
endmodule
