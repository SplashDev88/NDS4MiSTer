// The DS's GBA slot (slot 2) with a .gba file in it (docs/results/gba-slot-20261219/README.md; GBATEK "DS Cartridge
// GBA Slot", "DS Memory Control"; melonDS GBACart for the flash chip). Written for this core from those documents.
//
// The fabric (nds_fabric GBA_SLOT) answers the accesses it can without this unit: an empty slot (on 0) reads all ones
// as before (ds-rules R127), the CPU EXMEMCNT bit 7 does not give the slot reads 0 and its writes do nothing (melonDS:
// "deselected CPU is 00h-filled"). The rest come here, one at a time (req held until ack):
//   0x08000000-0x09FFFFFF  the ROM, 16-bit bus: the word at addr[24:2] from the ROM cache, as a 16-byte read of ROM
//                          byte 0x20000000 + addr[24:4] on the DS card's cache port (p_*; the card's own requests pass
//                          through, c_*, and wait while this unit has the port). sw/scpu/cache.c fetches those blocks
//                          from data slot 13 (core_top_ds) and fills blocks past the file with the slot's open bus
//                          (the halfword at a reads a / 2, melonDS). Writes do nothing (no cartridge GPIO).
//   0x0A000000-0x0AFFFFFF  the save, 8-bit bus: a 128 KiB flash chip (melonDS's Sanyo LE26FV10N1TS, ID 0x62 0x13, the
//                          1 Mbit type the DS Pokemon games ask for, CTRDG_IdentifyAgbBackup(FLASH_1M)) in the VRAM
//                          port's 0xC0000-0xDFFFF (SDRAM, s_*, shared with the DS card's save, cs_*). A read returns
//                          the word holding the byte (lanes are the bytes at addr & ~3 .. + 3, so 16/32-bit reads see
//                          consecutive bytes, melonDS); the fabric takes it from nds_vram (vr_rdata: the save port's
//                          answer is the same register). Writes drive the chip's command state machine, on wdata[7:0]
//                          (the CPUs put a byte store's byte in every lane):
//                            AA@5555 55@2AAA then at 5555: 90 ID mode, F0 (or F0 alone) leaves it, A0 the next write
//                            programs its byte, B0 the next write to 0 sets the 64 KiB bank, 80 + AA@5555 55@2AAA 30@s
//                            erases the 4 KiB sector s (1024 words of 0xFFFFFFFF, the access held until done)
//                          In ID mode reads come from the word at VRAM-port 0xE8000, which the SERV firmware fills
//                          with {0x13, 0x62, 0x13, 0x62} at start. A program writes the byte (melonDS; the chip would
//                          AND it), chip erase (10) is not taken (melonDS neither).
// Timing (GBATEK; not measured on the DS, ds-rules R405, R406): an access takes at least the EXMEMCNT time in 33.51 MHz
// cycles: the ROM's first access (bits 3:2: 10, 8, 6, 18) plus, for a 32-bit read or write, its second (bit 4: 6, 4);
// the save's (bits 1:0: 10, 8, 6, 18) a byte, times 2 or 4 for a 16- or 32-bit access. The memory behind it is
// usually slower (a cache hit is ~25 cycles; a miss waits for the SD card, holding the fabric).
// CART (core_top_ds GBA_CART) with ext (Core Setting "GBA Slot: Cartridge"): a real cartridge in the Pocket's slot
// (rtl/pocket/nds_gba_cart.sv) behind the same ports: ROM reads go out on the cache port as above (core_top_ds sends
// cache byte addresses with bit 29 to the cartridge), save accesses to x_* (the byte at addr[15:0]; the cartridge's
// own chip takes the commands, the flash state machine here is not used) with the cache port held, so the read's
// byte can come back on its data (rom).
`default_nettype none
module nds_gbaslot #(
    parameter integer CART = 0,
    // 0: no save chip (detection only: the save region's accesses end at once, reads return what the cache port last
    // carried); the save port is never used. A price / room variant (docs/results/gba-slot-20261219), not a DS behavior
    parameter integer FLASH = 1
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        tick,           // 33.51 MHz enable
    input  logic [4:0]  tm,             // EXMEMCNT bits 4:0 (the ARM9's)
    // the fabric: req held until ack; dv: the read's word is on rdata (rom) or nds_vram's save answer (!rom)
    input  logic        req,
    input  logic        we,
    input  logic [25:0] addr,           // addr[25]: the save region (0x0A......)
    input  logic [3:0]  be,
    input  logic [7:0]  wd,             // the write's byte (wdata[7:0])
    output logic        ack,
    output logic        dv,
    output logic        rom,
    // the DS card's ROM-cache requests (nds_cart cr_*) and the port (nds_top cr_*); read data is shared
    input  logic        c_req,
    input  logic [31:4] c_addr,
    output logic        c_ack,
    output logic        c_rvalid,
    output logic        p_req,
    output logic [31:4] p_addr,
    input  logic        p_ack,
    input  logic        p_rvalid,
    // the DS card's save requests (nds_cart sv_*) and the VRAM port's save port; read data is shared
    input  logic        cs_req,
    input  logic        cs_we,
    input  logic [19:2] cs_addr,
    input  logic [3:0]  cs_be,
    input  logic [31:0] cs_wdata,
    output logic        cs_ack,
    output logic        s_req,
    output logic        s_we,
    output logic        s_gba,          // the request is this unit's: VRAM-port address {0, s_addr} (the card's: {1, s_addr})
    output logic [19:2] s_addr,
    output logic [3:0]  s_be,
    output logic [31:0] s_wdata,
    input  logic        s_ack,
    // CART: the cartridge's save (x_we, x_addr, x_wd: we, addr[15:0], wd)
    input  logic        ext,
    output logic        x_req,
    input  logic        x_ack
);
    // ---------------------------------------------------------------- the access
    typedef enum logic [2:0] { G_IDLE, G_ROMQ, G_ROMD, G_SV, G_ER, G_FIN, G_XS } gst_t;
    gst_t        st;
    logic [6:0]  wc;            // 33.51 MHz cycles left of the EXMEMCNT time
    logic [1:0]  bt;            // the ROM read's beat
    logic [9:0]  ec;            // the erase's word
    // the flash chip
    typedef enum logic [2:0] { F_IDLE, F_AA, F_55, F_E0, F_E1, F_E2, F_PRG, F_BANK } fst_t;
    fst_t        fs;
    logic        idm, bank;

    wire         sram = addr[25];
    wire [15:0]  a = addr[15:0];
    wire         a5 = a == 16'h5555, a2 = a == 16'h2AAA;
    // EXMEMCNT times: 0-3 = 10, 8, 6, 18 cycles
    function automatic [4:0] t4(input [1:0] k);
        t4 = k == 2'd0 ? 5'd10 : k == 2'd1 ? 5'd8 : k == 2'd2 ? 5'd6 : 5'd18;
    endfunction
    wire         w32 = be == 4'hF;
    wire         w16 = be == 4'h3 || be == 4'hC;
`ifdef GBA_WAIT_MUT
    wire [6:0]   wt = sram ? {2'd0, t4(tm[1:0])} : {2'd0, t4(tm[3:2])};            // (mutant: no second access, no width)
`else
    wire [6:0]   wt = sram ? (w32 ? {t4(tm[1:0]), 2'd0} : w16 ? {1'd0, t4(tm[1:0]), 1'd0} : {2'd0, t4(tm[1:0])})
                           : {2'd0, t4(tm[3:2])} + (w32 ? (tm[4] ? 7'd4 : 7'd6) : 7'd0);
`endif

    // the cache port: p_own, this unit's while set; changes only in a clock with no request on it and no beats due
    logic        p_own, p_fly;
    logic [1:0]  p_bt;
    wire         gq = st == G_ROMQ;
    wire         xs = CART != 0 && st == G_XS;       // (the cartridge's save holds the port too, its byte comes on it)
    assign p_req    = p_own ? gq : c_req;
    assign p_addr   = p_own ? {3'b001, 4'd0, addr[24:4]} : c_addr;
    assign c_ack    = p_ack && !p_own;
    assign c_rvalid = p_rvalid && !p_own;
    // the save port: s_own the same way (nds_vram takes a request in the clock it sees it)
    logic        s_own, s_gap;
    wire         sw = FLASH != 0 && (st == G_SV || st == G_ER);
    wire         gs = sw && s_own && !s_gap;
    assign s_req   = s_own ? gs : cs_req;
    assign s_gba   = s_own;
    assign s_we    = s_own ? (st == G_ER || we) : cs_we;
    // the save at 0xC0000 + bank * 0x10000; ID mode's word at 0xE8000; an erase's sector word by word
`ifdef GBA_ID_MUT
    wire [19:2]  g_a = {2'b11, 1'b0, bank, st == G_ER ? {a[15:12], ec} : a[15:2]};   // (mutant: ID mode reads the save)
`else
    wire [19:2]  g_a = {2'b11, idm && st != G_ER, bank && !idm, st == G_ER ? {a[15:12], ec} : {a[15] || idm, a[14:2]}};
`endif
    assign s_addr  = s_own ? g_a : cs_addr;
    assign s_be    = s_own ? (st == G_ER ? 4'hF : 4'b0001 << a[1:0]) : cs_be;
    always_comb for (int i = 0; i < 32; i++) s_wdata[i] = s_own ? (st == G_ER || wd[i % 8]) : cs_wdata[i];
    assign cs_ack  = s_ack && !s_own;
    wire         g_ack = s_ack && s_own;

    wire         ex = CART != 0 && ext;
    assign x_req = xs && p_own;
    assign rom = !sram || ex || FLASH == 0;
    assign dv  = (FLASH == 0 && !ex && st == G_IDLE && req && sram && !we) || (st == G_ROMD && p_rvalid && bt == addr[3:2]) || (st == G_SV && g_ack && !we) || (x_req && x_ack && !we);
    assign ack = st == G_FIN && wc == 7'd0;

    always_ff @(posedge clk) begin
        // the cache port
        if (p_ack) begin p_fly <= 1'b1; p_bt <= 2'd0; end
        if (p_rvalid) begin p_bt <= p_bt + 2'd1; if (p_bt == 2'd3) p_fly <= 1'b0; end
        if (!p_fly && !p_ack) begin
            if (!p_own && (gq || xs) && !c_req) p_own <= 1'b1;
            else if (p_own && !gq && !xs) p_own <= 1'b0;
        end
        // the save port
        s_gap <= s_ack;
        if (!s_own && sw && !cs_req) s_own <= 1'b1;
        else if (s_own && !sw) s_own <= 1'b0;
        // the access
        if (tick && wc != 7'd0) wc <= wc - 7'd1;
        unique case (st)
            G_IDLE: if (req) begin
                wc <= wt;
                if (!sram) st <= we ? G_FIN : G_ROMQ;
                else if (ex) st <= G_XS;
                else if (FLASH == 0) st <= G_FIN;
                else if (!we) st <= G_SV;
                else begin
                    // the flash chip's command state machine (melonDS SRAMWrite_FLASH)
                    st <= G_FIN;
                    fs <= F_IDLE;
                    unique case (fs)
                        F_IDLE: if (a5 && wd == 8'hAA) fs <= F_AA;
                                else if (a5 && wd == 8'hF0) idm <= 1'b0;
                        F_AA:   if (a2 && wd == 8'h55) fs <= F_55;
                        F_55:   if (a5) unique case (wd)
                                    8'h80: fs <= F_E0;
                                    8'h90: idm <= 1'b1;
                                    8'hA0: fs <= F_PRG;
                                    8'hB0: fs <= F_BANK;
                                    8'hF0: idm <= 1'b0;
                                    default: ;
                                endcase
                        F_E0:   if (a5 && wd == 8'hAA) fs <= F_E1;
                        F_E1:   if (a2 && wd == 8'h55) fs <= F_E2;
`ifdef GBA_ERASE_MUT
                        F_E2:   if (wd == 8'h30) begin st <= G_ER; ec <= 10'd1; end    // (mutant: the sector's first word kept)
`else
                        F_E2:   if (wd == 8'h30) begin st <= G_ER; ec <= 10'd0; end
`endif
                        F_PRG:  st <= G_SV;
                        F_BANK: if (a == 16'h0000) bank <= wd[0];
                        default: ;
                    endcase
                end
            end
            G_ROMQ: if (p_own && p_ack) begin st <= G_ROMD; bt <= 2'd0; end
            G_ROMD: if (p_rvalid) begin bt <= bt + 2'd1; if (bt == 2'd3) st <= G_FIN; end
            G_SV:   if (g_ack) st <= G_FIN;
            G_XS:   if (x_ack) st <= G_FIN;
            G_ER:   if (g_ack) begin ec <= ec + 10'd1; if (ec == 10'h3FF) st <= G_FIN; end
            default: if (wc == 7'd0) st <= G_IDLE;          // G_FIN: ack
        endcase
        if (rst) begin
            st <= G_IDLE; wc <= 7'd0; p_own <= 1'b0; p_fly <= 1'b0; s_own <= 1'b0; s_gap <= 1'b0;
            fs <= F_IDLE; idm <= 1'b0; bank <= 1'b0;
        end
    end
endmodule
`default_nettype wire
