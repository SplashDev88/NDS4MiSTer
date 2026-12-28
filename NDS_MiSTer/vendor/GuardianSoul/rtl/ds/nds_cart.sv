// DS card interface (docs/phase2-integration.md, "Cartridge"), after
// melonDS NDSCart (Interface::WriteROMCnt/ReadROMData, CartCommon in KEY2
// mode, CartRetail's save SPI) and GBATEK. The card starts in KEY2 data
// mode, as melonDS's direct boot leaves it (KEY2 itself is transparent to
// software, so it is not modelled):
//   0xB7 aaaaaaaa  data read; addresses below 0x8000 read 0x8000 + (a & 0x1FF)
//                  (not while BOOTCTL's raw bit is set, for the boot program)
//   0xB8           chip ID
//   NAND carts     B2, 85, 81, 82, 84, 8B, 94, D6 and B7 (nds_cart_nand below)
//   other          zeros
// Registers (owned by the CPU EXMEMCNT bit 11 selects; the other CPU reads
// zeros and its writes are ignored):
//   0x1A0 AUXSPICNT, 0x1A2 AUXSPIDATA, 0x1A4 ROMCTRL, 0x1A8 command,
//   0x1B0 seeds (ignored), 0x4100010 data in
// Data words come from the ROM cache in 16-byte reads (cr_*), one at a time:
// a transfer's words become readable (DRQ, DMA trigger) as their 16 bytes
// arrive. The DMA trigger is ROMCTRL's DRQ bit as a level (melonDS: "the DMA
// trigger is level-sensitive"): a DMA still finishing the previous word
// ignores it, and takes the next word when it is done. melonDS's card bus delays are not modelled; the ROM cache and the
// SD card are slower than a real card anyway. Addresses step by 4 within a
// 4 KiB page (melonDS ROMRead32); word-aligned addresses only.
//
// Save chip on the AUX SPI, as melonDS's CartRetail (EEPROM 512 B, EEPROM
// 8-128 KiB, FLASH) with its memory in external RAM (sv_*), and the
// infrared pass-through byte of Pokemon HG/SS-style carts when `ir` is set.
// Differences from melonDS: FLASH erases fill with 0xFF and page program
// ANDs (as the chips; melonDS writes 0), and an erase runs in the background
// with the status register's busy bit set. An erase ends at the page's or the
// sector's last word, as the chips' aligned erases (melonDS: 256 bytes or 64 KiB
// from any address). ROMCTRL reads back only bits 31 and 23, and the data port
// shows a word only while bit 23 says so (docs/ds-rules.md).
//
// KEY1 (the firmware start-up, Core Setting "Skip Firmware" Off, docs/results/fw-boot-20261219): with KEY1 built and `key1` set (BOOTCTL bit 8,
// the boot program's firmware boot) the card starts as a real one does, before its KEY2 data mode: every command
// until then is the shell's SERV's to answer (sw/scpu/cache.c card(), after melonDS NDSCart CartCommon: 9F, 00, 90,
// 3C, then the KEY1-encrypted 1, 2, 4, A, which SERV decrypts with Blowfish). The transfer waits (R_ASK) with k1_q
// set until SERV's answer (k1_we with k1_d[15:12] = 1): k1_d[31:30] the kind (0 ROM data, 1 chip ID, 2 zeros,
// 3 FFh), [29:16] the ROM address's bits 15:2 (no 0x8000 redirect), [11] data mode from now on (KEY1's A). SERV
// reads the command's eight bytes, bus order, one at a time (k1_sel, k1_byte). Off (key1 clear, or KEY1 0), the
// card is as before.
module nds_cart #(
    parameter bit QFE = 1'b0,       // the ROM line q in M10K, read on the falling edge (core_top_ds RAM_MOVE 2)
    parameter bit KEY1 = 1'b0,      // the KEY1 card start through SERV (above)
    // 1: the DS restarts without the core being loaded again (core_top_ds PWR_RESTART): the save memory was filled at the
    // first start and holds what the game saved since, so a later start's save type fills nothing
    parameter bit WARM = 1'b0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,           // 33.51 MHz enable
    input  logic        owner7,         // EXMEMCNT bit 11: the ARM7 owns the slot
    input  logic        raw,            // boot program: no 0x8000 redirect
    input  logic        ir,             // infrared cart: SPI byte 0 is an IR command
    input  logic        dsi,            // DSi-enhanced/exclusive cart (header unit code bit 1): chip ID bit 30
    input  logic [2:0]  save_type,      // melonDS SaveMemType (0 none)
    input  logic [20:0] sv_loaded,      // bytes of the save file the shell loaded (static; docs/saves.md)
    input  logic [31:0] rom_size,
    // NAND cartridges use CARD_DATA in both directions. One backing word in flight.
    input  wire   [1:0] nand_kind,      // 0 ordinary, 1 8 MiB, 2 16 MiB
    input  wire  [31:0] nand_base,      // header halfword at 0x96, shifted by 17
    output wire         nand_req, nand_we,
    output wire  [23:2] nand_addr,
    output wire  [31:0] nand_wdata,
    input  wire         nand_ack, nand_rvalid,
    input  wire  [31:0] nand_rdata,
    // KEY1 (above)
    input  logic        key1,           // BOOTCTL bit 8: the firmware boot
    output logic        k1_q,           // a command waits for SERV's answer
    output wire         k1_wt,          // the card is still in its KEY1 start-up (no data mode yet): nds_ss takes no load
    input  logic [2:0]  k1_sel,         // SERV: the command's byte k1_sel (0 first on the bus) ...
    output logic [7:0]  k1_byte,        // ... is this
    input  logic        k1_we,          // SERV's answer (the DS clock's firmware port, nds_rtc_fw's write 13)
    input  logic [31:0] k1_d,
    // I/O
    input  logic        io_req,
    input  logic        io_cpu,
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [2:0]  io_reg,         // 0 AUXSPI, 1 ROMCTRL, 2/3 command, 4 data, 5+ seeds
    input  logic [31:0] io_wdata,
    output logic [31:0] io_rdata,
    output logic        irq,            // transfer done, to the owner
    output logic        drq,            // level: a data word is readable (card DMA trigger)
    // ROM cache: 16-byte reads, request held until ack, four words on rvalid
    output logic        cr_req,
    output logic [31:4] cr_addr,
    input  logic        cr_ack,
    input  logic        cr_rvalid,
    input  logic [31:0] cr_rdata,
    // save memory (word address in the save region): request held until ack
    output logic        sv_req,
    output wire         sv_we,
    output logic [19:2] sv_addr,
    output wire  [3:0]  sv_be,
    output wire  [31:0] sv_wdata,
    input  logic        sv_ack,
    input  logic [31:0] sv_rdata
);
    logic [15:0] spc;               // AUXSPICNT but bit 7 (busy: spicnt below)
    logic [7:0]  spidata;
    logic        ro_start;          // ROMCTRL bit 31 (bit 23, ro_drq: below)
    logic [39:8] cmd;               // bytes 1-4 (the address)
    // Byte 0 is also used in data mode for NAND commands. Bytes 5-7 are KEY1 only.
    logic [7:0]  k1_c0;
    logic [23:0] k1_c57;
    logic        k1_kd;
`ifdef CART_K1_MUT
    wire         k1_on = KEY1 && !k1_kd;              // (mutant: asks whatever the boot program set)
`else
    wire         k1_on = KEY1 && key1 && !k1_kd;
`endif
    wire         k1_ans = KEY1 && k1_we && k1_d[15:12] == 4'b0001;
    assign       k1_wt = k1_on;
    logic [1:0]  cmd_k;             // ROMCTRL's transfer kind from byte 0: B7 0, B8 1, any other 2 (taken at the write)
    // the last byte's 4 KiB page (bits 28:12 of rom_size - 1; the low bits are not used): the static size's page less
    // the borrow, in a DSP block (nds_dsp_add; D1: blocks freed in gpu2d_bg)
    logic [17:0] rl_s;
    // (u_rlsa below, with the save address: one DSP block, nds_dsp_add2)
    wire  [28:12] rom_l = rl_s[16:0];

    // chip ID as melonDS, from the card's size (the next power of two of the file, m = 2^k - 1; only its bits from
    // 19 up matter). melonDS: 0x1 MiB-0x80 MiB: ((m + 1) >> 20) - 1, else 0x100 - ((m + 1) >> 28), in bits 15:8.
    // That is m[27:20] for 20 <= k <= 27, 0xFF, 0xFE for k = 28, 29, else 0x100 (all masks checked against the
    // formula, docs/saves.md "nds_cart area"). A read isn't wrapped at the card's size (docs/ds-rules.md).
    logic [28:19] m;
    always_comb begin
        m[28] = rom_l[28];
        for (int i = 27; i >= 19; i--) m[i] = m[i + 1] | rom_l[i];
    end
    // bit 30 (melonDS: unit code & 2): the DSi-enhanced cards' ID, which such a game stores at boot and checks
    // against later (a melonDS savestate of Pokémon White 2 holds 0x4000FEC2: without the bit the card counts
    // as pulled out and the ARM7 parks in its trap)
    wire [16:0] chip_id = m[19] && !m[27] ? {1'b0, m[27:20], 8'hC2} : m[27] ? {1'b0, 7'h7F, !m[28], 8'hC2} : 17'h1_00C2;

    wire mine = io_cpu == owner7;
    wire rd   = io_req && !io_we && mine;
    wire wr   = io_req && io_we && mine;
    logic nand_enabled;
    always_comb case (nand_kind)
        2'd1, 2'd2: nand_enabled = 1'b1;
        default:    nand_enabled = 1'b0;
    endcase
    wire [2:0] spi_type = nand_enabled ? 3'd0 : save_type;

    // busy, in 33.51 MHz cycles: loaded with 64 << baud (at most 512) and counted down to 0, so 10 bits (sp_cq);
    // sp_cnt is its 11-bit view
    logic [9:0]  sp_cq;
`ifdef CART_SPC_MUT
    wire  [10:0] sp_cnt = {2'b0, sp_cq[8:0]};             // (mutant: 9 bits, the slowest baud's 512 lost)
`else
    wire  [10:0] sp_cnt = {1'b0, sp_cq};
`endif
    // AUXSPICNT: bit 7 (busy) is set with the count's load (never 0) and cleared as it reaches 0, so it is
    // sp_cnt != 0, a view (the register writes keep it)
`ifdef CART_BSY_MUT
    wire  [15:0] spicnt = {spc[15:8], sp_cnt > 11'd1, spc[6:0]};   // (mutant: busy ends a count early)
`else
    wire  [15:0] spicnt = {spc[15:8], sp_cnt != 11'd0, spc[6:0]};
`endif
    logic [3:0]  sp_pos;            // bytes since select (saturates)
    // chip select held: exactly while sp_pos is not 0 (a select's first byte sets sp_pos to 1, every release clears both;
    // sp_pos saturates at 15, never wraps), so no flop of its own
`ifdef CART_SEL_MUT
    wire         sp_sel = sp_pos > 4'd1;                // (mutant: the select's first byte not counted)
`else
    wire         sp_sel = sp_pos != 4'd0;
`endif
    // the SPI command bytes only as the classes they are tested for (taken at the byte): sp_c 0 any other, 1 01, 2 02,
    // 3 03, 4 05, 5 0A, 6 0B, 7 9F, 8 D8, 9 DB; the IR byte as 00 / 08 (+spitrace keeps the bytes: simulation)
    logic [3:0]  sp_c;
    logic        ir_z, ir_8;
`ifndef ALTERA_RESERVED_QIS
    logic [7:0]  sp_cmd, ir_cmd;    // (simulation: the bytes themselves, for +spitrace)
`endif
    function automatic logic [3:0] spc_of(input logic [7:0] v);
        case (v)
            8'h01: spc_of = 4'd1; 8'h02: spc_of = 4'd2; 8'h03: spc_of = 4'd3; 8'h05: spc_of = 4'd4; 8'h0A: spc_of = 4'd5;
`ifdef CART_SPC_MUT
            8'h0B: spc_of = 4'd3;                                   // (mutant: FAST READ taken as READ)
`else
            8'h0B: spc_of = 4'd6;
`endif
            8'h9F: spc_of = 4'd7; 8'hD8: spc_of = 4'd8; 8'hDB: spc_of = 4'd9; default: spc_of = 4'd0;
        endcase
    endfunction
    wire         sp_c3 = sp_c == 4'd5 || sp_c == 4'd6;   // bit 3 of 0A/0B (only read for 02/03/0A/0B)
    logic [3:0]  sp_st;             // status register: [3:2] WP bits, [1] write enable
    logic [19:0] sp_a;              // address of the command
    logic [7:0]  pf;                // the byte a read returns next
    // an AUX SPI data write is taken in two clocks (timing: fabric address -> er_a/so_op): the
    // write's clock sets busy, sp_cnt and sp_pos (sp_sel); the next one (sb_go) answers the byte
    // sb_v at position sb_p (the SPI busy bit holds the next byte back for >= 64 ticks)
    logic        sb_go;
    // sb_v, the byte written, is held in spidata: the write's clock sets busy (sp_cnt >= 64) with sb_go, so the old
    // answer is not readable from then on (reads show it only while not busy) and sb_go writes the new one
    wire  [7:0]  sb_v = spidata;
    logic [3:0]  sb_p;
    // sb_so: the byte starts a save access (the block below sets so_v), from registers only: the erase
    // engine waits for it this clock, so the access still goes before the next erase word
    logic        sb_so;
    always_comb begin
        logic [3:0] sq;
        logic       pass, adr, rdc, wrc;
        sq   = ir ? sb_p - 4'd1 : sb_p;
        pass = !ir || (sb_p != 4'd0 && ir_z);
        adr  = sq <= {1'b0, sv_ab};
        rdc  = sp_c == 4'd3 || (sv_kind == 2'd1 && sp_c == 4'd6) || (sv_kind == 2'd3 && sp_c == 4'd6 && sq != 4'd4);
        wrc  = sp_c == 4'd2 || (sv_kind != 2'd3 ? sv_kind == 2'd1 && sp_c == 4'd5 : sp_c == 4'd5);
        sb_so = sb_go && pass && sv_kind != 2'd0 && sq != 4'd0 && sp_c != 4'd4 && !(sp_c == 4'd1 && sv_kind != 2'd3) &&
                sp_c != 4'd7 && ((rdc && (sq == {1'b0, sv_ab} || !adr)) || (wrc && !adr && sp_st[1]));
    end
    // save memory accesses: one SPI access (so_*) and the erase engine
    typedef enum logic [1:0] { O_RD, O_WR, O_PRG } op_t;
    logic        so_v, sv_er;
    op_t         so_op;             // (its address is sp_a, unmasked: the request masks it)
    logic [7:0]  so_d;
    // the save address plus one: its low 18 bits in a DSP block (nds_dsp_add), the top two take the carry
    logic [18:0] sa_s;
    // (u_rlsa below, with the last page: one DSP block, nds_dsp_add2; not with the page compare, which takes rom_l:
    // the block's inputs reach both outputs, so that pairing is a loop to timing analysis, #d55fba0a5's hang. The page
    // compare (u_rper) takes the size, not rom_l: rom_l now feeds the chip ID alone)
`ifdef CART_SA_MUT
    wire  [19:0] sp_a1 = {sp_a[19:18], sa_s[17:0]};                       // (mutant: the carry dropped)
`else
    wire  [19:0] sp_a1 = {sp_a[19:18] + {1'b0, sa_s[18]}, sa_s[17:0]};
`endif
    logic [17:0] er_a;              // erase: next word
    logic [18:0] er_a1;             // (an adder in a DSP block, nds_dsp_add: the chip is short of LABs)
    // (the low 17 bits of each in the block, bit 17 and the carry out of it here)
    wire  [17:0] sa_l, er_l;
    nds_dsp_add2 #(.W0(17), .W1(17)) u_rlsa (.a0(rom_size[28:12]), .b0(rom_size[11:0] == 12'd0 ? 17'h1FFFF : 17'd0), .s0(rl_s),
        .a1(sp_a[16:0]), .b1(17'd1), .s1(sa_l));
    assign sa_s  = {sp_a[17] && sa_l[17], sp_a[17] ^ sa_l[17], sa_l[16:0]};
    assign er_a1 = {er_a[17] && er_l[17], er_a[17] ^ er_l[17], er_l[16:0]};
    logic [1:0]  er_k;              //        to the end of 0 nothing, 1 the page, 2 the sector, 3 the chip
    logic [2:0]  st_q;              // save type the memory was blanked for
    // save type (melonDS SaveMemType 1-7): 1 EEPROM 512 B, 2-4 EEPROM 8/64/128 KiB,
    // 5-7 FLASH 256/512/1024 KiB
    logic [1:0]  sv_kind;           // 0 none, 1 small EEPROM, 2 EEPROM, 3 FLASH
    logic [2:0]  sv_ab;             // address bytes
    logic [19:0] sv_mask;
    wire  [17:0] sz_w = sv_mask[19:2];
    logic        sv_full = 1'b0;                    // WARM: the save memory is filled (kept through rst; power-on 0)
    wire  [18:0] sv_lw = sv_loaded[20:2];           // loaded words (a save file is whole words)
    // the erase's last word: every bit its range covers set
    wire         er_last = &(er_a | ~(er_k == 2'd1 ? 18'h3F : er_k == 2'd2 ? 18'h3FFF : sz_w));
    always_comb begin
        case (spi_type)
            3'd1: begin sv_kind = 2'd1; sv_ab = 3'd1; sv_mask = 20'h001FF; end
            3'd2: begin sv_kind = 2'd2; sv_ab = 3'd2; sv_mask = 20'h01FFF; end
            3'd3: begin sv_kind = 2'd2; sv_ab = 3'd2; sv_mask = 20'h0FFFF; end
            3'd4: begin sv_kind = 2'd2; sv_ab = 3'd3; sv_mask = 20'h1FFFF; end
            3'd5: begin sv_kind = 2'd3; sv_ab = 3'd3; sv_mask = 20'h3FFFF; end
            3'd6: begin sv_kind = 2'd3; sv_ab = 3'd3; sv_mask = 20'h7FFFF; end
            3'd7: begin sv_kind = 2'd3; sv_ab = 3'd3; sv_mask = 20'hFFFFF; end
            default: begin sv_kind = 2'd0; sv_ab = 3'd0; sv_mask = 20'h0; end
        endcase
    end
    // ---- ROM transfer
    typedef enum logic [2:0] { R_IDLE, R_FETCH, R_FILL, R_READY, R_END, R_ASK } r_t;
    (* syn_encoding = "compact" *) r_t rs;
    // ROMCTRL bit 23 (a word is readable): every change of rs into R_READY sets it and every one out of it clears it
    // (a transfer's start clears it too, where a case below may override rs: both or neither), so it is rs == R_READY
`ifdef CART_DRQ_MUT
    wire         ro_drq = rs == R_READY || rs == R_FILL;   // (mutant: a word shown while its line fills)
`else
    wire         ro_drq = rs == R_READY;
`endif
    logic [28:0] raddr;             // next word's card address (DS ROMs are at most 512 MiB)
    logic [13:0] left;              // words left
    logic [1:0]  kind;              // 0 data, 1 chip ID, 2 zeros, 3 FFh (KEY1: 9F)
    // Both counters advance on the same data-port read. The unused
    // middle bit absorbs the page offset's carry before the word count.
    wire [24:0] rom_step_in = {left, 1'b0, raddr[11:2]};
    localparam logic [24:0] ROM_STEP_ADD = {14'h3FFF, 1'b0, 10'd1};
    wire [24:0] rom_step;
`ifdef ALTERA_RESERVED_QIS
    wire [53:0] rom_step_product;
    cyclonev_mac #(
        .operation_mode("m27x27"),
        .ax_width(2), .ay_scan_in_width(25), .az_width(25),
        .result_a_width(54),
        .operand_source_may("preadder"), .preadder_subtract_a("false"),
        .signed_max("false"), .signed_may("false")
    ) u_rom_step (
        .ax(2'd1), .ay(rom_step_in), .az(ROM_STEP_ADD), .resulta(rom_step_product)
    );
    assign rom_step = rom_step_product[24:0];
`else
    assign rom_step = rom_step_in + ROM_STEP_ADD;
`endif
    // past the file's last 4 KiB page L = S - b (S = rom_size[28:12], b = rom_size[11:0] == 0, mod 2^17): raddr's page
    // A > L. The block adds A + ~S (a + (2^17 - 1 - s) >= 2^17 iff a > s), in a DSP block (nds_dsp_add, D1), from the
    // static size itself, not from u_rlsa's rom_l: u_rlsa's other operand is sp_a, and to timing analysis sp_a reached
    // rs, fw and io_rdata through both blocks (NDSPlay058 #4183 / #4187 / #4188: sp_a -> u_rlsa -> u_rper -> fw,
    // -0.665 / -0.583 / -0.586 ns, ~8.5 ns in the two blocks). For b: A >= S, i.e. A + ~S >= 2^17 - 1 (the carry, or
    // the sum all ones); S = 0 with b (a 512 MiB file, or none) has L = 2^17 - 1, which no page passes
    logic [17:0] rp_s;
    wire         r_b = rom_size[11:0] == 12'd0;
    wire         r_z = r_b && !rl_s[17];               // (S = 0 with b: u_rlsa's S + 2^17 - 1 does not carry; one block, as raddr's)
`ifdef CART_D1_MUT
    nds_dsp_add2 #(.W0(17), .W1(17)) u_rper (.a0(raddr[28:12]), .b0(rom_size[28:12]), .s0(rp_s), .a1(er_a[16:0]), .b1(17'd1), .s1(er_l));   // (mutant: the page not inverted)
`else
    nds_dsp_add2 #(.W0(17), .W1(17)) u_rper (.a0(raddr[28:12]), .b0(~rom_size[28:12]), .s0(rp_s), .a1(er_a[16:0]), .b1(17'd1), .s1(er_l));   // (with the erase address)
`endif
`ifdef CART_PAST_MUT
    wire         r_past = !r_z && rp_s[17];                                       // (mutant: the last page itself past)
`else
    wire         r_past = !r_z && (rp_s[17] || (r_b && &rp_s[16:0]));
`endif
    // the 16-byte line, written as it arrives and read ahead combinationally
    // (MLAB: one write port, one asynchronous read)
    logic [1:0]  fw;
    wire  [1:0]  ptr = raddr[3:2];
    logic [31:0] q_rd;              // q[ptr] (gpu3d_lram: MLAB, or with QFE an M10K read on the falling edge)
    gpu3d_lram #(.W(32), .AW(2), .FE(QFE)) u_q (.clk, .we(!rst && rs == R_FILL && cr_rvalid), .waddr(fw), .wdata(cr_rdata),
        .raddr(ptr), .rdata(q_rd));

    wire nand_selected, nand_ready, nand_transmit;
    wire [31:0] nand_data;
    wire nand_start = wr && io_reg == 3'd1 && io_be[3] && io_wdata[31] &&
                      !ro_start && spicnt[15] && !spicnt[13] && !k1_on;
    wire data_access = io_reg == 3'd4 && ((nand_selected && nand_transmit) ? wr : rd);
    nds_cart_nand u_nand (
        .clk, .rst, .enabled(nand_enabled), .large_chip(nand_kind[1]), .nand_base,
        .start(nand_start), .opcode(k1_c0), .addr({cmd[15:8],cmd[23:16],cmd[31:24],cmd[39:32]}),
        .bus_data(io_wdata), .fetch(rs == R_FETCH), .take(rs == R_READY && data_access),
        .selected(nand_selected), .transmit(nand_transmit), .word_ready(nand_ready), .word_data(nand_data),
        .nand_req, .nand_we, .nand_addr, .nand_wdata, .nand_ack, .nand_rvalid, .nand_rdata);

    always_ff @(posedge clk) begin
        irq <= 1'b0;
        if (rst) begin
            rs <= R_IDLE; ro_start <= 1'b0; spc <= 16'h8000; cmd <= 32'd0; cmd_k <= 2'd2;
            k1_q <= 1'b0; k1_kd <= 1'b0; k1_c0 <= 8'd0;   // (byte 0 zero until a command: SERV's start-up read of SLOTS shares it)
        end else begin
            // register writes
            if (wr) case (io_reg)
                3'd0: begin
                    logic [15:0] m, v;
                    m = {io_be[1] ? 8'hFF : 8'h00, io_be[0] ? 8'hFF : 8'h00};
                    v = io_wdata[15:0] & m;
                    spc <= (spc & ~m) | (v & 16'hE043);                     // (bit 7: spicnt's view)
                end
                3'd1: if (io_be[3]) begin
                    // a transfer starts on bit 31's rising edge with AUXSPICNT in ROM mode
                    ro_start <= io_wdata[31];
                    if (io_wdata[31] && !ro_start && spicnt[15] && !spicnt[13]) begin
                        logic [2:0]  ds;
                        logic [28:0] a;
                        logic [13:0] n;
                        ds = io_wdata[26:24];
                        n = ds == 3'd0 ? 14'd0 : ds == 3'd7 ? 14'd1 : (14'd64 << ds);
                        a = {cmd[12:8], cmd[23:16], cmd[31:24], cmd[39:32]};
                        if (!raw && a < 29'h8000) a = 29'h8000 | (a & 29'h1FF);
                        raddr <= {a[28:2], 2'b00};
                        left <= n;
                        kind <= cmd_k;
                        rs <= n == 14'd0 ? R_END : R_FETCH;
                        if (k1_on) begin rs <= R_ASK; k1_q <= 1'b1; end   // (SERV gives the kind and the address)
                    end
                end
                3'd2: begin
                    if (io_be[0]) cmd_k <= io_wdata[7:0] == 8'hB7 ? 2'd0 : io_wdata[7:0] == 8'hB8 ? 2'd1 : 2'd2;
                    if (io_be[0]) k1_c0 <= io_wdata[7:0];
                    for (int b = 1; b < 4; b++) if (io_be[b]) cmd[b*8 +: 8] <= io_wdata[b*8 +: 8];
                end
                3'd3: begin
                    if (io_be[0]) cmd[39:32] <= io_wdata[7:0];
                    if (KEY1) for (int b = 1; b < 4; b++) if (io_be[b]) k1_c57[(b-1)*8 +: 8] <= io_wdata[b*8 +: 8];
                end
                default: ;
            endcase

            case (rs)
                R_ASK: if (k1_ans) begin
                    kind <= k1_d[31:30];
                    raddr <= {13'd0, k1_d[29:16], 2'b00};
                    k1_kd <= k1_d[11];
                    k1_q <= 1'b0;
                    rs <= left == 14'd0 ? R_END : R_FETCH;
                end
                R_FETCH: begin
                    if (nand_selected) begin
                        if (nand_ready) rs <= R_READY;
                    end else if (kind != 2'd0 || r_past) begin
                        rs <= R_READY;
                    end else if (cr_ack) begin
                        fw <= 2'd0; rs <= R_FILL;
                    end
                end
                R_FILL: if (cr_rvalid) begin
                    fw <= fw + 2'd1;
                    if (fw == 2'd3) rs <= R_READY;
                end
                R_READY: if (data_access) begin
                    // The CPU or DMA accepted a read word or supplied a write word.
                    raddr <= {raddr[28:12], rom_step[9:0], raddr[1:0]};
                    left <= rom_step[24:11];
                    if (left == 14'd1) rs <= R_END;
                    else if (nand_selected || kind != 2'd0 || ptr == 2'd3) rs <= R_FETCH;   // (the end of the ROM is checked per 16-byte line)
                end
                R_END: begin
                    ro_start <= 1'b0;
                    if (spicnt[14]) irq <= 1'b1;
                    rs <= R_IDLE;
                end
                default: ;
            endcase
        end
        // ---- save chip
        if (rst) begin
            sp_cq <= 10'd0; sp_pos <= 4'd0; spidata <= 8'd0; sp_st <= 4'd0;
            sp_c <= 4'd0; ir_z <= 1'b1; ir_8 <= 1'b0; sp_a <= 20'd0;
`ifndef ALTERA_RESERVED_QIS
            sp_cmd <= 8'd0; ir_cmd <= 8'd0;
`endif
            so_v <= 1'b0; sv_req <= 1'b0; er_k <= 2'd0; st_q <= 3'd0; sb_go <= 1'b0;
        end else begin
            if (tick && sp_cnt != 11'd0 && !(sp_cnt == 11'd1 && (so_v || (sv_req && !sv_er)))) begin
                sp_cq <= sp_cq - 10'd1;
            end
            // releasing chip select by clearing bit 13
            if (wr && io_reg == 3'd0 && io_be[1] && !io_wdata[13]) sp_pos <= 4'd0;
            // memory: one access at a time; SPI accesses first, then the erase
            if (sv_req) begin
                if (sv_ack) begin
                    sv_req <= 1'b0;
                    if (!sv_er) begin
                        logic [7:0] b;
                        b = sv_rdata[sp_a[1:0]*8 +: 8];
                        if (so_op == O_RD) begin pf <= b; so_v <= 1'b0; end
                        else if (so_op == O_PRG) begin so_op <= O_WR; so_d <= so_d & b; end
                        else begin so_v <= 1'b0; sp_a <= sp_a1; end   // written: the next byte's address
                    end
                end
            end else if (so_v) begin
                sv_req <= 1'b1; sv_er <= 1'b0; sv_addr <= sp_a[19:2] & sz_w;
            end else if (er_k != 2'd0 && !sb_so) begin   // (sb_so: the byte's access goes first, as so_v did a clock earlier)
                sv_req <= 1'b1; sv_er <= 1'b1; sv_addr <= er_a;
                // (er_a is always inside the chip: every load is masked or below the size)
                er_a <= er_a1[17:0] & sz_w;
                if (er_last) er_k <= 2'd0;
            end
            // a new save type: the chip starts blank (all 0xFF) after the bytes of
            // the loaded save file, as melonDS (a file shorter than the chip is
            // padded with 0xFF; none at all is a blank chip)
            if (WARM && st_q != 3'd0 && er_k == 2'd0) sv_full <= 1'b1;   // (the fill's end: no game has run yet)
            if (spi_type != st_q) begin
                st_q <= spi_type;
                if (spi_type != 3'd0) begin
`ifdef CART_WARM_MUT
                    if (|(sv_lw & ~{1'b0, sz_w})) er_k <= 2'd0;   // (mutant: every start fills)
`else
                    if ((|(sv_lw & ~{1'b0, sz_w})) || (WARM && sv_full)) er_k <= 2'd0;   // (sz_w is 2^k - 1)
`endif
                    else begin er_a <= sv_lw[17:0]; er_k <= 2'd3; end
                end
            end
            sb_go <= 1'b0;
            if (wr && io_reg == 3'd0 && io_be[2] && spicnt[15] && spicnt[13] && !spicnt[7]) begin
                logic [3:0]  p;
                p = sp_sel ? sp_pos : 4'd0;
                sb_go <= 1'b1; spidata <= io_wdata[23:16]; sb_p <= p;
                sp_cq <= 10'd64 << spicnt[1:0];
                sp_pos <= spicnt[6] ? (p == 4'hF ? p : p + 4'd1) : 4'd0;
            end
            if (sb_go) begin
                logic [7:0]  v, r;
                logic [3:0]  p, sq;
                logic [19:0] a;
                logic        pass;
                v = sb_v;
                p = sb_p;
                r = 8'hFF;
                pass = 1'b1;
                sq = p;
                if (ir) begin
                    // byte 0: IR command, as melonDS's CartRetailIR: 0x00 passes the
                    // rest through to the save chip, 0x08 (ID) answers 0xAA; any
                    // other command (the IR transceiver itself, not emulated)
                    // never reaches the save chip and answers 0x00 (melonDS leaves
                    // that answer undefined; 0 reads as "nothing received")
                    sq = p - 4'd1;
                    if (p == 4'd0) begin
                        ir_z <= v == 8'h00; ir_8 <= v == 8'h08; r = 8'h00; pass = 1'b0;
`ifndef ALTERA_RESERVED_QIS
                        ir_cmd <= v;
`endif
                    end
                    else if (!ir_z) begin r = ir_8 ? 8'hAA : 8'h00; pass = 1'b0; end
                end
                if (pass) begin
                    a = sp_a;
                    if (sv_kind == 2'd0) r = 8'h00;              // no save chip
                    else if (sq == 4'd0) begin
                        if (v == 8'h04) begin sp_st[1] <= 1'b0; r = 8'h00; end
                        else if (v == 8'h06) begin sp_st[1] <= 1'b1; r = 8'h00; end
                        else begin
                            sp_c <= spc_of(v); sp_a <= 20'd0;
`ifndef ALTERA_RESERVED_QIS
                            sp_cmd <= v;
`endif
                        end
                    end else begin
                        // address bytes, then data; reads return the byte fetched ahead
                        logic adr, rdc, wrc;
                        adr = sq <= {1'b0, sv_ab};
                        rdc = sp_c == 4'd3 || (sv_kind == 2'd1 && sp_c == 4'd6) ||
                              (sv_kind == 2'd3 && sp_c == 4'd6 && sq != 4'd4);
                        wrc = sp_c == 4'd2 || (sv_kind != 2'd3 ? sv_kind == 2'd1 && sp_c == 4'd5 : sp_c == 4'd5);
                        if (sp_c == 4'd4) r = {sv_kind == 2'd1 ? 4'hF : 4'h0, sp_st[3:1], er_k != 2'd0};
                        else if (sp_c == 4'd1 && sv_kind != 2'd3) begin
                            if (sq == 4'd1) sp_st[3:2] <= v[3:2];
                            r = 8'h00;
                        end else if (sp_c == 4'd7) r = 8'hFF;
                        else if (rdc || wrc || (sv_kind == 2'd3 && (sp_c == 4'd8 || sp_c == 4'd9 || sp_c == 4'd6))) begin
                            r = 8'h00;
                            if (adr) begin
                                a = (sv_kind == 2'd1) ? {11'd0, sp_c3, v} : {sp_a[11:0], v};
                                sp_a <= a;
                            end else if (sv_kind == 2'd3 && sp_c == 4'd6 && sq == 4'd4) ;   // dummy byte
                            else if (rdc) begin
                                r = pf;
                                a = sp_a1;
                                sp_a <= a;
                            end else if (wrc) begin
                                if (sp_st[1]) begin
                                    so_v <= 1'b1; so_op <= (sv_kind == 2'd3 && sp_c == 4'd2) ? O_PRG : O_WR;
                                    so_d <= v;
                                end
                            end
                            // fetch the next byte a read returns
                            if (rdc && (sq == {1'b0, sv_ab} || !adr)) begin
                                so_v <= 1'b1; so_op <= O_RD;
                            end
                            // erases: 64 KiB sector / 256-byte page from the address (filled with 0xFF)
                            if (sq == 4'd3 && sp_st[1] && (sp_c == 4'd8 || sp_c == 4'd9)) begin
                                // (only FLASH takes D8/DB, so sv_ab is 3 and this byte is the last address
                                // byte: a is {sp_a[11:0], v}, without the choices above)
`ifdef CART_ERA_MUT
                                er_a <= {sp_a[11:0], v[7:2]};                       // (mutant: unmasked)
`else
                                er_a <= {sp_a[11:0], v[7:2]} & sz_w;
`endif
                                er_k <= sp_c == 4'd8 ? 2'd2 : 2'd1;
                            end
                        end else r = 8'hFF;
                    end
                end
                spidata <= r;
            end
        end
    end
    // the save request's data, byte enables and write: views of the access (an SPI access's so_op,
    // sp_a and so_d stay put until it is answered: the SPI busy bit holds the next byte back
    // until then; the address stays a register, as an erase command may move er_a meanwhile)
    assign sv_we    = sv_er || so_op == O_WR;
    assign sv_be    = sv_er ? 4'hF : 4'b0001 << sp_a[1:0];
    assign sv_wdata = sv_er ? 32'hFFFF_FFFF : {4{so_d}};
    assign drq     = ro_drq;
    // KEY1: the command's bytes for SERV, in bus order
    always_comb case (k1_sel)
        3'd0: k1_byte = k1_c0;          3'd1: k1_byte = cmd[15:8];      3'd2: k1_byte = cmd[23:16];
        3'd3: k1_byte = cmd[31:24];     3'd4: k1_byte = cmd[39:32];     3'd5: k1_byte = k1_c57[7:0];
        3'd6: k1_byte = k1_c57[15:8];   default: k1_byte = k1_c57[23:16];
    endcase
    assign cr_req  = rs == R_FETCH && kind == 2'd0 && !r_past && !nand_selected;
    assign cr_addr = {3'd0, raddr[28:4]};

    // ---- reads
    always_ff @(posedge clk) begin
        logic [31:0] r;
        r = 32'd0;
        if (rd) case (io_reg)
`ifdef CART_SBV_MUT
            3'd0: r = {8'd0, (spicnt[15] && spicnt[13] && !(spicnt[7] && !sb_go)) ? spidata : 8'd0, spicnt};   // (mutant: the byte shown in sb_go's clock)
`else
            3'd0: r = {8'd0, (spicnt[15] && spicnt[13] && !spicnt[7]) ? spidata : 8'd0, spicnt};
`endif
            3'd1: r = {ro_start, 7'd0, ro_drq, 23'd0};
            3'd4: r = nand_selected ? nand_data :
                      kind == 2'd0 ? (r_past ? 32'hFFFF_FFFF : q_rd) :
                      kind == 2'd1 ? {1'b0, dsi, 2'd0, nand_enabled, 10'd0, chip_id} :
                      KEY1 && kind[0] ? 32'hFFFF_FFFF : 32'd0;
            default: r = 32'd0;
        endcase
        io_rdata <= r;
    end
`ifndef ALTERA_RESERVED_QIS   // (Quartus rejects $test$plusargs)
    // simulation (+spitrace): every AUX SPI byte, the byte position in the
    // chip select, the byte written and the answer (two clocks after: sb_go)
    logic   tr_on = 1'b0, tr_v = 1'b0, tr_v0 = 1'b0;
    logic [7:0] tr_b = 8'd0;
    logic [3:0] tr_p = 4'd0;
    longint tr_cyc = 0;
    initial tr_on = $test$plusargs("spitrace");
    always_ff @(posedge clk) begin
        tr_cyc <= tr_cyc + 1;
        if (tr_cyc[19:0] == 20'd0) tr_on <= $test$plusargs("spitrace");
        tr_v <= tr_v0; tr_v0 <= 1'b0;
        if (!rst && wr && io_reg == 3'd0 && io_be[2] && spicnt[15] && spicnt[13] && !spicnt[7]) begin
            tr_v0 <= 1'b1; tr_b <= io_wdata[23:16]; tr_p <= sp_sel ? sp_pos : 4'd0;
        end
        if (tr_on && tr_v)
            $display("spi %0d: pos %0d out %h in %h hold %b ir %b ircmd %h cmd %h type %0d st %h",
                     tr_cyc, tr_p, tr_b, spidata, sp_sel, ir, ir_cmd, sp_cmd, save_type, sp_st);
    end
`endif
endmodule

// MiSTer NAND cartridge extension, GPL-3.0-or-later. Command semantics and
// identification bytes follow NDS4MiSTer v1.1.5 nds_card.vhd and melonDS
// CartRetailNAND (copyright 2016-2026 melonDS team). CARD_DATA handshakes
// stay with nds_cart. Only a committed page is sent to the backing store.
module nds_cart_nand (
    input  wire clk, rst, enabled, large_chip,
    input  wire [31:0] nand_base,
    input  wire start,
    input  wire [7:0] opcode,
    input  wire [31:0] addr, bus_data,
    input  wire fetch, take,
    output logic selected, transmit, word_ready,
    output logic [31:0] word_data,
    output wire nand_req, nand_we,
    output logic [23:2] nand_addr,
    output wire [31:0] nand_wdata,
    input  wire nand_ack, nand_rvalid,
    input  wire [31:0] nand_rdata
);
    // The header and B2 windows both use 128 KiB units. Keep the high bits
    // for bounds checking before forming a 24-bit relative save address.
    logic [31:17] window;
    logic window_ok, match_q;
    wire [14:0] block_offset = addr[31:17] - nand_base[31:17];
    wire [6:0] final_block = {large_chip,6'h3f};
    wire in_save = nand_base != 0 && nand_base[16:0] == 0 &&
                   block_offset[14:7] == 0 && block_offset[6:0] <= final_block;
    wire in_window = window_ok && window == addr[31:17];
    wire [23:0] relative_addr = {block_offset[6:0],addr[16:0]};
    wire is_save_read = opcode == 8'hb7 && (window != 0 || in_save);

    logic [7:0] op;
    logic [3:0] id_index;
    logic [23:0] read_pos, page_start;
    logic wel, page_valid, staged, committing, initializing;
    logic [8:0] stage_pos;
    logic [9:0] program_pos;
    logic [31:0] prior, tail, first;
    typedef enum logic [2:0] { IDLE, REQUEST, WAIT_DATA, PRIME, PROGRAM } state_t;
    state_t state;

    function automatic [31:0] identifier(input [1:0] index);
        case (index)
            0: identifier = 32'ha19e00ec;
            1: identifier = 32'h35346551;
            2: identifier = 32'h31303530;
            3: identifier = 32'h0a021919;
        endcase
    endfunction

    function automatic [31:0] id_response(input [3:0] index);
        case (index)
            0: id_response = 32'h9500f1ec;
            1: id_response = 32'h00000040;
            6,7,8,9: id_response = identifier(index[1:0] - 2'd2);
            default: id_response = 0;
        endcase
    endfunction

    // The program buffer retains the unmodified words across short writes.
    // Reset clears it over 512 clocks, holding off DRQ for outgoing data.
    (* ramstyle = "M10K" *) logic [31:0] staging [0:511];
    logic [31:0] stage_q;
    wire stage_write = selected && take && transmit && op == 8'h81 &&
                       wel && page_valid && !committing && !initializing;
    always_ff @(posedge clk) begin
        stage_q <= staging[program_pos[8:0]];
        if (!rst && enabled && (initializing || stage_write))
            staging[stage_pos] <= initializing ? 32'd0 : bus_data;
    end

    // Both memory commands hold all request fields until ack. A read may
    // return with ack or later. The final block is synthesized locally.
    wire protected_read = nand_addr[23:17] == final_block;
    wire [31:0] protected_word = nand_addr[16:4] == 13'h1f80
                              ? identifier(nand_addr[3:2]) : 32'hffffffff;
    wire [31:0] incoming = protected_read ? protected_word : nand_rdata;
    assign nand_we  = state == PROGRAM;
    assign nand_req = !rst && enabled &&
                      (nand_we || (state == REQUEST && !protected_read));
    wire return_word = (state == REQUEST && (protected_read || nand_ack && nand_rvalid)) ||
                       (state == WAIT_DATA && nand_rvalid);

    // Non-word-aligned programs keep the surrounding bytes in the first and
    // last words. Normal, aligned programs use only 512 writes, no reads.
    logic [31:0] merged;
    always_comb case (page_start[1:0])
        1: merged = {stage_q[23:0],prior[31:24]};
        2: merged = {stage_q[15:0],prior[31:16]};
        3: merged = {stage_q[7:0],prior[31:8]};
        default: merged = stage_q;
    endcase
    assign nand_wdata = program_pos[9] ? tail : merged;

    logic second;
    always_ff @(posedge clk) begin
        if (rst || !enabled) begin
            window <= 0;
            window_ok <= 0;
            match_q <= 0;
            selected <= 0;
            transmit <= 0;
            op <= 0;
            word_ready <= 0;
            word_data <= 32'hffffffff;
            wel <= 0;
            page_valid <= 0;
            staged <= 0;
            committing <= 0;
            initializing <= 1;
            stage_pos <= 0;
            program_pos <= 0;
            nand_addr <= 0;
            state <= IDLE;
            second <= 0;
        end else begin
            if (initializing) begin
                stage_pos <= stage_pos + 1'b1;
                if (&stage_pos) initializing <= 0;
            end
            if (start) begin
                op <= opcode;
                transmit <= bus_data[30];
                match_q <= in_window;
                read_pos <= relative_addr;
                word_ready <= 0;
                id_index <= 0;
                case (opcode)
                    8'h81,8'h82,8'h84,8'h85,8'h8b,8'h94,8'hb2,8'hd6: selected <= 1;
                    default: selected <= is_save_read;
                endcase
                if (!committing) case (opcode)
                    8'hb2: begin
                        window <= addr[31:17];
                        window_ok <= in_save;
                    end
                    8'h8b: begin
                        window <= 0;
                        window_ok <= 0;
                    end
                    8'h85,8'h84: begin
                        if (opcode == 8'h85) wel <= window_ok;
                        page_valid <= 0;
                        staged <= 0;
                        if (!initializing) stage_pos <= 0;
                    end
                    8'h81: begin
                        // The title can issue four 512-byte transfers at
                        // the same address. Only the first selects the page.
                        if (wel && in_window) begin
                            if (!page_valid) page_start <= relative_addr;
                            page_valid <= 1;
                        end else begin
                            page_valid <= 0;
                            staged <= 0;
                            if (!initializing) stage_pos <= 0;
                        end
                    end
                    8'h82: begin
                        if (wel && page_valid && staged &&
                            page_start <= (large_chip ? 24'hfdf800 : 24'h7df800)) begin
                            committing <= 1;
                            program_pos <= 0;
                            nand_addr <= page_start[23:2];
                            state <= page_start[1:0] == 0 ? PRIME : REQUEST;
                        end
                        wel <= 0;
                        page_valid <= 0;
                        staged <= 0;
                        if (!initializing) stage_pos <= 0;
                    end
                    default: ;
                endcase
            end
            if (selected && take) begin
                word_ready <= 0;
                read_pos[11:2] <= read_pos[11:2] + 1'b1;
                if (!(&id_index)) id_index <= id_index + 1'b1;
                if (stage_write) begin
                    staged <= 1;
                    stage_pos <= stage_pos + 1'b1;
                end
            end
            if (selected && fetch && !word_ready) begin
                if (transmit) word_ready <= !committing && !initializing;
                else case (op)
                    8'hd6: begin
                        word_data <= {4{2'b00,!committing,wel,4'd0}};
                        word_ready <= 1;
                    end
                    8'h94: begin
                        word_data <= id_response(id_index);
                        word_ready <= 1;
                    end
                    8'hb7: if (state == IDLE) begin
                        if (match_q) begin
                            nand_addr <= read_pos[23:2];
                            second <= 0;
                            state <= REQUEST;
                        end else begin
                            word_data <= 32'hffffffff;
                            word_ready <= 1;
                        end
                    end
                    default: begin
                        word_data <= 32'hffffffff;
                        word_ready <= 1;
                    end
                endcase
            end

            if (state == REQUEST && !protected_read && nand_ack && !nand_rvalid)
                state <= WAIT_DATA;
            if (return_word) begin
                if (committing) begin
                    if (!program_pos[9]) begin
                        // Prime the low lanes from the existing first word.
                        case (page_start[1:0])
                            1: prior <= {incoming[7:0],24'd0};
                            2: prior <= {incoming[15:0],16'd0};
                            default: prior <= {incoming[23:0],8'd0};
                        endcase
                        state <= PRIME;
                    end else begin
                        case (page_start[1:0])
                            1: tail <= {incoming[31:8],prior[31:24]};
                            2: tail <= {incoming[31:16],prior[31:16]};
                            default: tail <= {incoming[31:24],prior[31:8]};
                        endcase
                        state <= PROGRAM;
                    end
                end else if (!second && read_pos[1:0] != 0) begin
                    first <= incoming;
                    second <= 1;
                    // B7 wraps inside the 4 KiB read page, including an
                    // individual unaligned word spanning its final byte.
                    nand_addr[11:2] <= nand_addr[11:2] + 1'b1;
                    state <= REQUEST;
                end else begin
                    case (read_pos[1:0])
                        1: word_data <= {incoming[7:0],first[31:8]};
                        2: word_data <= {incoming[15:0],first[31:16]};
                        3: word_data <= {incoming[23:0],first[31:24]};
                        default: word_data <= incoming;
                    endcase
                    word_ready <= 1;
                    state <= IDLE;
                end
            end
            if (state == PRIME) state <= PROGRAM;
            if (state == PROGRAM && nand_ack) begin
                if (program_pos == 512 || (program_pos == 511 && page_start[1:0] == 0)) begin
                    committing <= 0;
                    state <= IDLE;
                end else begin
                    prior <= stage_q;
                    program_pos <= program_pos + 1'b1;
                    nand_addr <= nand_addr + 1'b1;
                    state <= program_pos == 511 ? REQUEST : PRIME;
                end
            end
        end
    end
endmodule
