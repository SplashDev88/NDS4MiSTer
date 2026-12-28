// I/O hub of the integrated DS system (docs/phase2-integration.md, "I/O").
// The fabric sends one I/O access at a time (io_req for one cycle); every
// register answers the next cycle (io_ack with io_rdata). Blocks outside
// (nds_sys, nds_disp, nds_cart, nds_spi, nds_rtc) get a select strobe and
// return their data the cycle after it; the small registers live here:
//   both     0x130 KEYINPUT/KEYCNT        ARM9  0x204 EXMEMCNT
//   ARM9     0x240-0x249 VRAMCNT, WRAMCNT  ARM9  0x300 POSTFLG, 0x304 POWCNT1
//   ARM7     0x134 RCNT, 0x136 EXTKEYIN    ARM7  0x204 EXMEMSTAT, 0x240 VRAMSTAT/WRAMSTAT
//   ARM7     0x300 POSTFLG/HALTCNT, 0x304 POWCNT2, 0x308 BIOSPROT
//   ARM9     3D: DISP3DCNT (0x060) here; 0x320-0x7FF go to nds_gpu3d
//            (gx_real) like sound, or else a stub, so games don't hang: the
//            GX FIFO is always empty and the engine idle
//   ARM7     sound 0x400-0x51F: a register stub (writes kept, channel busy
//            bits read 0) for builds without rtl/sound
//   both     0xF00-0xF27 core registers for the boot program (BOOTCTL, a
//            scratch word, touch calibration, ROM size, core ID, memory
//            state, save types, the APF's date and time)
module nds_io #(
    parameter bit CART_EARLY = 0,
    parameter bit DISP_EARLY = 0,    // fabric presents the address before io_pre
    // 1: 0x04000F10 (the ROM's size) and 0x04000F14 ("NDSP") read 0: nothing reads them (docs/results/room-cuts-20261223)
    parameter bit NO_ID = 0,
    // A7P: the requests to the devices only the ARM7 has come from io_pre: the fabric's holds behind io_req (a word waiting for the 3D
    // engine, a parked read) are the ARM9's alone (timing: #4419 nds_gpu3d g_busy -> io_req -> nds_spi, -1.014 ns)
    parameter bit A7P = 0,
    // PWC: pow2d, POWCNT1's two 2D enable bits for nds_disp, are a second pair of registers with the same input, enable and reset, so
    // that they can lie at the 2D unit (timing: powcnt1[1] -> nds_disp_refs' MLABs, #4394 -0.659 ns; 0: wires to powcnt1)
    parameter bit PWC = 0,
    // MR_X: the mirror of the CPU-written registers (mr below) lies in nds_sys's register RAM (its RG1): the mr*_o ports give the
    // word, its bytes and masks and the live bits, and a D_MISC read's answer comes whole on sys_rdata
    parameter bit MR_X = 0,
    // RDZ (docs/results/room-io-rdz-20261224): io_rdata is 0 but in io_ack's clock, and so is every device's word outside its own answer
    // (nds_sys and nds_spi RDZ, nds_top's sound word; nds_disp's and nds_cart's always were), so the words meet in an OR without the
    // choice among them, and the fabric takes them without a gate: io_rdata is nds_sys's, nds_disp's and the sound engine's word, its upper
    // half also the card's and SPI's; io_rdlo the lower half of the others. The clock's word stays what it is and keeps a gate here; the 3D
    // engine's meets the others in the fabric (gx_on with gxp_rdata, which is that word), a WiFi read's halves partly too (nds_top wf_vr).
    // sys_rd: a read of one of nds_sys's words is at the port (early: from io_pre)
    parameter bit RDZ = 0
) (
    input  logic        clk,
    input  logic        rst,
    // from the fabric
    input  logic        io_req,
    input  logic        io_pre,
    input  logic        io_cart_hit,
    input  logic [2:0]  io_cart_reg,
    input  logic        io_cpu,
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [23:2] io_addr,
    input  logic [31:0] io_wdata,
    output logic        io_ack,
    output logic [31:0] io_rdata,
    // blocks outside: select strobes (address/data are the fabric's)
    output logic        sys_req,
    input  logic [31:0] sys_rdata,
    output logic        sys_rd,         // RDZ: a read of a word that nds_sys answers
    output logic        mrs_o,          // MR_X: the access is one of this block's own registers (from the held address, no strobe)
    output logic        mrr_o,          // MR_X: io_req on such a register
    output logic [3:0]  mri_o,          // MR_X: the mirror's word (15: none)
    output logic [3:0]  mrb_o,          // MR_X: the bytes a write changes (0 for a word that is no mirror word)
    output logic [31:0] mrm_o,          // MR_X: the bits it keeps (all ones for a word that is no mirror word, so for nds_sys's own)
    output logic [31:0] mrv_o,          // MR_X: the live bits a read ORs in, at the request
    output logic        disp_req,
    input  logic [31:0] disp_rdata,
    output logic        cart_req,
    output logic [2:0]  cart_reg,
    input  logic [31:0] cart_rdata,
    output logic        spi_req,
    input  logic [31:0] spi_rdata,
    output logic        rtc_req,
    input  logic [31:0] rtc_rdata,
    output logic        snd_req,        // real sound engine (SOUND=1); else the stub answers
    input  logic        snd_ack,
    input  logic [31:0] snd_rdata,
    input  logic        snd_real,
    output logic        gx_req,         // nds_gpu3d (GPU3D=1): 0x320-0x7FF
    input  logic        gx_ack,
    input  logic [31:0] gx_rdata,
    input  logic        gx_real,
    // GX_REL (nds_fabric): an ARM9 read of the geometry engine parked by the fabric: its answer on gxp_done (one clock,
    // gxp_rdata), not io_ack, while the fabric serves other requests (which may come here meanwhile)
    input  logic        gx_park,
    output logic        gxp_done,
    output logic [31:0] gxp_rdata,
    input  logic        gx_ovf,         // DISP3DCNT bit 13: polygon/vertex RAM overflow
    input  logic        gx_udf,         // DISP3DCNT bit 12: RDLINES underflow (nds_gpu3d udf_set)
    output logic        wf_req,         // the WiFi block (ARM7 0x04800000+): answered with wf_ack
    input  logic        wf_ack,
    input  logic [31:0] wf_rdata,
    output logic        wf_on,          // RDZ: io_ack's clock of a WiFi access
    output logic        gx_on,          // RDZ: io_ack's clock of an access to the 3D engine
    output logic [15:0] io_rdlo,        // RDZ: the card's, SPI's, the clock's and WiFi's lower half
    output logic [15:0] disp3dcnt_o,
    output logic [13:0] tsc_kx, tsc_ky,  // touch calibration for nds_spi (0xF08: {ky, kx}, unsigned 6.8; boot7 tscal)
    output logic [13:0] tsc_ox, tsc_oy,  // (0xF0C: {oy, ox}, signed); reset k 16.0, o 8: raw = pixel * 16 + 8
    // inputs
    input  logic [11:0] keys,           // DS order: A B Sel Start Right Left Up Down R L X Y (1 = pressed)
    input  logic        pen_down,
    input  logic        lid_closed,
    input  logic [31:0] rom_size,
    input  logic        mem_dirty,      // main RAM / VRAM power up random (the boot program clears them)
    input  logic        fw_boot,        // the firmware start-up, Core Setting "Skip Firmware" Off (the boot program starts the BIOS)
    input  logic [7:0]  save_info,      // from the shell, static: {tables valid, type, .sav size valid, type}
    input  logic        rtc_valid,      // the APF's date and time (BCD 0xYYYYMMDD, 0x00HHMMSS), static once valid:
    input  logic [31:0] rtc_date,       // read by the boot program, which sets the RTC from them (nds_rtc)
    input  logic [31:0] rtc_time,
    input  logic [1:0]  vramstat,
    input  logic        vr_busy,        // nds_vram wb_busy: acked VRAM writes still wait for their bank (VRAMCNT held)
    // register outputs
    output logic [15:0] powcnt1,
    output logic [1:0]  pow2d,           // {powcnt1[9], powcnt1[1]}
    output logic [1:0]  powcnt2,
    output wire         exmem_o,        // EXMEMCNT bit 11: the ARM7 has the card slot
    output logic        exmem_g7,       // EXMEMCNT bit 7: the ARM7 has the GBA slot (nds_gbaslot)
    output logic [4:0]  exmem_tm,       // EXMEMCNT bits 4:0: the GBA slot's times (the ARM9's register)
    output logic [1:0]  wramcnt,
    output logic [71:0] vramcnt,
    output logic        vramcnt_chg,    // a clock with vramcnt just changed
    output logic [31:0] bootctl,
    output logic        post9,                  // the ARM9's POSTFLG bit 0: set by the boot program just before the game, or by the BIOS
    input  logic [6:0]  ss_rd,          // nds_ss's status
    output logic        halt7,          // pulse: HALTCNT written (halt not modelled)
    output logic        irq_key9,
    output logic        irq_key7,
    output logic        gx_irq          // GX FIFO IRQ condition (level)
);
    wire [21:0] wa = io_addr[23:2];
    wire        a9 = !io_cpu;
    wire        wr = io_req && io_we;
    wire        disp_word = a9 ? (wa[11:0] <= 12'h017 || wa[11:0] == 12'h019 || wa[11:0] == 12'h01B ||
                                (wa[11:0] >= 12'h400 && wa[11:0] <= 12'h417) || wa[11:0] == 12'h41B)
                               : wa[11:0] == 12'h001;

    // ---------------------------------------------------------------- decode
    typedef enum logic [3:0] { D_NONE, D_SYS, D_DISP, D_CART, D_SPI, D_RTC, D_MISC, D_SND, D_GX, D_WIFI } dev_t;
    dev_t        dev;
    logic [2:0]  creg;
    always_comb begin
        dev = D_NONE;
        creg = 3'd0;
        if (CART_EARLY && io_cart_hit) begin dev = D_CART; creg = io_cart_reg; end
        else if (!a9 && wa[21]) dev = D_WIFI;                                    // ARM7 0x4800000-0x4FFFFFF: the WiFi block
        else if (wa == 22'h04_0000) dev = D_SYS;                            // 0x4100000 IPCFIFORECV
        else if (!CART_EARLY && wa == 22'h04_0004) begin dev = D_CART; creg = 3'd4; end    // 0x4100010 card data
        else if (wa[21:12] == 10'd0) begin
            // 0x04000000-0x04003FFF
            if (disp_word) dev = D_DISP;
            else if ((wa[11:0] >= 12'h02C && wa[11:0] <= 12'h03B) || (wa[11:0] >= 12'h040 && wa[11:0] <= 12'h043) ||
                     (wa[11:0] >= 12'h060 && wa[11:0] <= 12'h062) || wa[11:0] == 12'h082 || wa[11:0] == 12'h084 ||
                     wa[11:0] == 12'h085 || (a9 && wa[11:0] >= 12'h0A0 && wa[11:0] <= 12'h0AF)) dev = D_SYS;
            else if (!CART_EARLY && wa[11:0] >= 12'h068 && wa[11:0] <= 12'h06E) begin dev = D_CART; creg = wa[2:0] == 3'd0 ? 3'd0 : wa[2:0] == 3'd1 ? 3'd1 : wa[2:0] == 3'd2 ? 3'd2 : wa[2:0] == 3'd3 ? 3'd3 : 3'd5; end
            else if (!a9 && wa[11:0] == 12'h070) dev = D_SPI;
            else if (!a9 && wa[11:0] == 12'h04E) dev = D_RTC;
            else if (!a9 && wa[11:0] >= 12'h100 && wa[11:0] <= 12'h147) dev = snd_real ? D_SND : D_MISC;
            else if (a9 && gx_real && wa[11:0] >= 12'h0C8 && wa[11:0] <= 12'h1FF) dev = D_GX;
            else dev = D_MISC;
        end
    end
    assign sys_req  = io_req && dev == D_SYS;
    assign sys_rd   = io_pre && !io_we && (dev == D_SYS || dev == D_MISC);
    generate if (DISP_EARLY) begin : g_disp_early
        // A display access cannot hit the posted or parked GX holds.
        // Decode the address before io_pre, as for the cartridge route.
        logic disp_hit;
        always_ff @(posedge clk)
            disp_hit <= wa[21:12] == 10'd0 && disp_word;
        assign disp_req = io_pre && disp_hit;
        // synthesis translate_off
        always_ff @(posedge clk)
            if (!rst && disp_req != (io_req && dev == D_DISP))
                $fatal(1, "nds_io: early display request differs from legacy decode");
        // synthesis translate_on
    end else begin : g_disp_direct
        assign disp_req = io_req && dev == D_DISP;
    end endgenerate
    // Cartridge addresses cannot hit either of the fabric's GX holds.
    assign cart_req = CART_EARLY ? io_pre && io_cart_hit : io_req && dev == D_CART;
    assign cart_reg = CART_EARLY ? io_cart_reg : creg;
    wire   req7     = A7P ? io_pre : io_req;
    assign spi_req  = req7 && dev == D_SPI;
    assign rtc_req  = req7 && dev == D_RTC;
`ifndef ALTERA_RESERVED_QIS
    int n_a7p = 0, n_hold = 0;
    always_ff @(posedge clk) if (!rst && A7P) begin
        if ({spi_req, rtc_req, snd_req, wf_req, gx_req} !== ({5{io_req}} & {dev == D_SPI, dev == D_RTC, dev == D_SND, dev == D_WIFI, dev == D_GX}))
            $error("nds_io A7P: request %b%b%b%b%b, io_req %b, io_pre %b, address %h", spi_req, rtc_req, snd_req, wf_req, gx_req, io_req, io_pre, {io_addr, 2'b00});
        if (spi_req || rtc_req || snd_req || wf_req) n_a7p++;
        if (io_pre && !io_req) n_hold++;
    end
`endif

    // ---------------------------------------------------------------- misc registers
    logic [15:0] keycnt9, keycnt7;
    logic [1:0]  postflg9;
    assign post9 = postflg9[0];
    logic        postflg7;
    logic [7:0]  vcnt [9];
    logic [31:0] disp3dcnt;
    logic [1:0]  gx_irqmode;
    logic        exmem_o7;
    assign exmem_o = exmem_o7;
    logic [31:0] snd_q;
    // (declared genvar and explicit generate: Quartus Standard rejects inline genvars)
    genvar gb;
    generate for (gb = 0; gb < 9; gb = gb + 1) begin : g_vc
        assign vramcnt[gb*8 +: 8] = vcnt[gb];
    end endgenerate
    function automatic logic [7:0] vmask(input int b);
        case (b)
            0, 1: return 8'h9B;
            2, 3, 5, 6: return 8'h9F;
            4: return 8'h87;
            default: return 8'h83;
        endcase
    endfunction

    // sound register stub: 72 words, for builds without rtl/sound only. With
    // the engine (snd_real), the ARM7's 0x520-0x7FF are unused I/O and read
    // 0, as on a DS and in melonDS (ARM7IORead32's default); the stub RAM
    // then has no writes or reads and drops out
    logic [6:0]  snd_a;
    logic [3:0]  snd_we;
    assign snd_a  = wa[6:0] - 7'h00;            // word 0x100.. -> 0..71 (wa[8] set)
    assign snd_we = (wr && dev == D_MISC && !a9 && wa[11:8] == 4'h1 && !snd_real) ? io_be : 4'd0;
    nds_sdp_ram #(.AW(7)) u_snd (.clk, .we(snd_we), .waddr(wa[6:0]), .wdata(io_wdata),
        .raddr(wa[6:0]), .rdata(snd_q));
    logic snd_stub_q, snd_cnt_q;
    assign snd_req = req7 && dev == D_SND;
`ifdef IO_A7P_MUT
    assign gx_req  = req7 && dev == D_GX;               // (mutant: the 3D engine's too, past the hold)
`else
    assign gx_req  = io_req && dev == D_GX;
`endif
    assign wf_req  = req7 && dev == D_WIFI;

    // keys
    wire [9:0] keyin  = ~keys[9:0];
    wire [7:0] extkey = {lid_closed, !pen_down, 3'b111, 1'b1, ~keys[11], ~keys[10]};
    function automatic logic key_irq(input logic [15:0] kc);
        logic [9:0] sel;
        sel = kc[9:0] & keys[9:0];
        if (!kc[14]) return 1'b0;
        return kc[15] ? (sel == kc[9:0] && kc[9:0] != 10'd0) : (sel != 10'd0);
    endfunction
    logic kirq9_q, kirq7_q;
    // An ARM9 write to VRAMCNT (0x240-0x24F) while nds_vram still holds acked writes (vr_busy) waits, unanswered and
    // not applied (vc_wait), until they have found their banks: on the DS they landed when the bus took them, under the
    // VRAMCNT of their time. The fabric holds the request (io_*) until io_ack. At most the queue's words (VR_WBQ + 2)
    logic vc_wait;
    wire  vc_reg = a9 && wa[11:2] == 10'h024;                       // (0x240-0x24F: the three VRAMCNT words)
`ifdef NDSIO_VCHOLD_MUT
    wire  vc_hold = 1'b0;                                           // (mutant: applied at once)
`else
    wire  vc_hold = vc_reg && vr_busy;
`endif
    wire  misc_w = wr ? !vc_hold : vc_wait && !vr_busy;

    generate if (PWC) begin : g_pwc
        (* preserve, dont_merge *) logic [1:0] pw_c = 2'd0;
        always_ff @(posedge clk)
            if (rst) pw_c <= 2'd0;
            else if (misc_w && dev == D_MISC && wa[11:0] == 12'h0C1 && a9) begin    // (as powcnt1 below)
                if (io_be[0]) pw_c[0] <= io_wdata[1];
`ifdef NDSIO_PWC_MUT
                if (io_be[0]) pw_c[1] <= io_wdata[9];                               // (mutant: the other byte's enable)
`else
                if (io_be[1]) pw_c[1] <= io_wdata[9];
`endif
            end
        assign pow2d = pw_c;
        // synthesis translate_off
        always_ff @(posedge clk) if (!rst && pw_c != {powcnt1[9], powcnt1[1]}) $error("nds_io PWC: pow2d %b, powcnt1 %h", pw_c, powcnt1);
        // synthesis translate_on
    end else begin : g_pww
        assign pow2d = {powcnt1[9], powcnt1[1]};
    end endgenerate

    always_ff @(posedge clk) begin
        halt7 <= 1'b0;
        vramcnt_chg <= 1'b0;
        if (rst) begin
            keycnt9 <= 16'd0; keycnt7 <= 16'd0;
            postflg9 <= 2'd0; postflg7 <= 1'b0;
            powcnt1 <= 16'd0; powcnt2 <= 2'd0; exmem_o7 <= 1'b0; exmem_g7 <= 1'b0; exmem_tm <= 5'd0; wramcnt <= 2'd0;
            bootctl <= 32'd0;
            tsc_kx <= 14'h1000; tsc_ky <= 14'h1000; tsc_ox <= 14'd8; tsc_oy <= 14'd8;
            disp3dcnt <= 32'd0; gx_irqmode <= 2'd0;
            for (int b = 0; b < 9; b++) vcnt[b] <= 8'd0;
            kirq9_q <= 1'b0; kirq7_q <= 1'b0;
        end else begin
            kirq9_q <= key_irq(keycnt9);
            kirq7_q <= key_irq(keycnt7);
            if (gx_ovf) disp3dcnt[13] <= 1'b1;
            if (gx_udf) disp3dcnt[12] <= 1'b1;
            if (misc_w && dev == D_MISC) begin
                if (wa[11:0] == 12'h04C) begin                    // 0x130 KEYCNT (high half)
                    if (a9) begin
                        if (io_be[2]) keycnt9[7:0]  <= io_wdata[23:16];
                        if (io_be[3]) keycnt9[15:8] <= io_wdata[31:24] & 8'hC3;
                    end else begin
                        if (io_be[2]) keycnt7[7:0]  <= io_wdata[23:16];
                        if (io_be[3]) keycnt7[15:8] <= io_wdata[31:24] & 8'hC3;
                    end
                end
                // (0x134 RCNT and 0xF04 scratch: only read back, the mirror holds them)
                // 0x204 EXMEMCNT: bit 11 here, the rest only reads back (the mirror holds the ARM9's; the ARM7
                // reads them too, its own GBA-slot timing bits are not kept)
                if (a9 && wa[11:0] == 12'h081 && io_be[1]) exmem_o7 <= io_wdata[11];
                if (a9 && wa[11:0] == 12'h081 && io_be[0]) begin exmem_g7 <= io_wdata[7]; exmem_tm <= io_wdata[4:0]; end
                if (a9 && wa[11:0] == 12'h090)                    // 0x240 VRAMCNT_A-D
                    for (int b = 0; b < 4; b++) if (io_be[b]) begin
                        vcnt[b] <= io_wdata[b*8 +: 8] & vmask(b);
                        if ((io_wdata[b*8 +: 8] & vmask(b)) != vcnt[b]) vramcnt_chg <= 1'b1;
                    end
                if (a9 && wa[11:0] == 12'h091) begin              // 0x244 VRAMCNT_E-G, WRAMCNT
                    for (int b = 0; b < 3; b++) if (io_be[b]) begin
                        vcnt[4+b] <= io_wdata[b*8 +: 8] & vmask(4+b);
                        if ((io_wdata[b*8 +: 8] & vmask(4+b)) != vcnt[4+b]) vramcnt_chg <= 1'b1;
                    end
                    if (io_be[3]) wramcnt <= io_wdata[25:24];
                end
                if (a9 && wa[11:0] == 12'h092) begin              // 0x248 VRAMCNT_H, I
                    if (io_be[0]) begin vcnt[7] <= io_wdata[7:0] & 8'h83; if ((io_wdata[7:0] & 8'h83) != vcnt[7]) vramcnt_chg <= 1'b1; end
                    if (io_be[1]) begin vcnt[8] <= io_wdata[15:8] & 8'h83; if ((io_wdata[15:8] & 8'h83) != vcnt[8]) vramcnt_chg <= 1'b1; end
                end
                if (wa[11:0] == 12'h0C0) begin                    // 0x300 POSTFLG (+ HALTCNT on the ARM7)
                    if (a9) begin
                        if (io_be[0]) postflg9 <= {io_wdata[1], postflg9[0] | io_wdata[0]};
                    end else begin
                        if (io_be[0] && io_wdata[0]) postflg7 <= 1'b1;
                        if (io_be[1]) halt7 <= 1'b1;
`ifdef VERILATOR
                        if (io_be[1] && io_wdata[15:8] == 8'hC0) $display("SLEEP: HALTCNT 0xC0, lid %0d", lid_closed);
`endif
                    end
                end
                if (wa[11:0] == 12'h0C1) begin                    // 0x304 POWCNT
                    if (a9) begin
                        if (io_be[0]) powcnt1[7:0]  <= io_wdata[7:0] & 8'h0F;
                        if (io_be[1]) powcnt1[15:8] <= io_wdata[15:8] & 8'h82;
                    end else if (io_be[0]) powcnt2 <= io_wdata[1:0];
                end
                if (a9 && wa[11:0] == 12'h018) begin              // 0x060 DISP3DCNT (melonDS GPU3D::Write)
                    if (io_be[0]) disp3dcnt[7:0] <= io_wdata[7:0];
                    if (io_be[1]) begin
                        disp3dcnt[11:8] <= io_wdata[11:8];
                        disp3dcnt[14] <= io_wdata[14];
                        if (io_wdata[12]) disp3dcnt[12] <= 1'b0;   // acknowledged by writing 1
                        if (io_wdata[13]) disp3dcnt[13] <= 1'b0;
                    end
                end
                if (a9 && wa[11:0] == 12'h180 && io_be[3])        // 0x600 GXSTAT: IRQ mode
                    gx_irqmode <= io_wdata[31:30];
                // core registers 0xF00-0xF1F
                if (wa[11:0] == 12'h3C0) for (int b = 0; b < 4; b++) if (io_be[b]) bootctl[b*8 +: 8] <= io_wdata[b*8 +: 8];
                if (wa[11:0] == 12'h3C2) begin      // halfword stores (boot7)
                    if (io_be[0]) tsc_kx <= io_wdata[13:0];
                    if (io_be[2]) tsc_ky <= io_wdata[29:16];
                end
                if (wa[11:0] == 12'h3C3) begin
                    if (io_be[0]) tsc_ox <= io_wdata[13:0];
                    if (io_be[2]) tsc_oy <= io_wdata[29:16];
                end
            end
        end
    end
    assign irq_key9 = key_irq(keycnt9) && !kirq9_q;
    assign irq_key7 = key_irq(keycnt7) && !kirq7_q;
    assign gx_irq   = gx_irqmode == 2'd1 || gx_irqmode == 2'd2;
    assign disp3dcnt_o = disp3dcnt[15:0];

    // misc read data. The registers only the CPU writes are read back from
    // a mirror (one M10K, mr_*): written with the same masks and byte rules
    // as the registers above in the write's cycle, read at the request like
    // misc_q; the live bits (KEYINPUT, EXTKEYIN) are taken at the request
    // too and ORed in. Words {index}: 0/1 KEYCNT ARM9/ARM7 (high half),
    // 2-4 VRAMCNT A-D, E-G + WRAMCNT, H-I, 5 POWCNT1, 6 RCNT, 7 POWCNT2,
    // 8 BIOSPROT (only reads back), 9 BOOTCTL, 10 scratch, 11 EXMEMCNT.
    logic [3:0]  mr_i;
    logic        mr_hit;
    always_comb begin
        mr_hit = 1'b1; mr_i = 4'd0;
        if (wa[11:0] == 12'h04C) mr_i = a9 ? 4'd0 : 4'd1;
        else if (a9 && wa[11:0] == 12'h090) mr_i = 4'd2;
        else if (a9 && wa[11:0] == 12'h091) mr_i = 4'd3;
        else if (a9 && wa[11:0] == 12'h092) mr_i = 4'd4;
        else if (a9 && wa[11:0] == 12'h0C1) mr_i = 4'd5;
        else if (!a9 && wa[11:0] == 12'h04D) mr_i = 4'd6;
        else if (!a9 && wa[11:0] == 12'h0C1) mr_i = 4'd7;
        else if (!a9 && wa[11:0] == 12'h0C2) mr_i = 4'd8;
        else if (wa[11:0] == 12'h3C0) mr_i = 4'd9;
        else if (wa[11:0] == 12'h3C1) mr_i = 4'd10;
        else if (wa[11:0] == 12'h081) mr_i = 4'd11;
`ifdef IO_MR15_MUT
        else begin mr_hit = 1'b0; mr_i = 4'd11; end      // (mutant: a miss reads EXMEMCNT's word)
`else
        // (a miss reads entry 15, which no write reaches (mr_we needs mr_hit) and stays 0: mr_q is 0 without a hit)
        else begin mr_hit = 1'b0; mr_i = 4'd15; end
`endif
    end
    // the write: bytes and masks as the registers take them. A byte a word never writes keeps its mask bits
    // at 1 (its write data is not used), so a data bit that every written byte keeps needs no mask
    logic [3:0]  mr_be;
    logic [31:0] mr_mk;
    logic [31:0] misc_r;            // the live bits (below)
    always_comb begin
        mr_be = io_be; mr_mk = 32'hFFFF_FFFF;
        case (mr_i)
`ifdef IO_MRMASK_MUT
            4'd0, 4'd1: begin mr_be = io_be & 4'b1110; mr_mk = 32'hC3FF_FFFF; end   // (mutant: byte 1 written)
`else
            4'd0, 4'd1: begin mr_be = io_be & 4'b1100; mr_mk = 32'hC3FF_FFFF; end
`endif
            4'd2:  mr_mk = 32'h9F9F_9B9B;
            4'd3:  mr_mk = 32'h039F_9F87;
            4'd4:  begin mr_be = io_be & 4'b0011; mr_mk = 32'hFFFF_8383; end
            4'd5:  begin mr_be = io_be & 4'b0011; mr_mk = 32'hFFFF_820F; end
            4'd6:  mr_be = io_be & 4'b0011;
            4'd7:  begin mr_be = io_be & 4'b0001; mr_mk = 32'hFFFF_FF03; end
            4'd8:  begin mr_be = io_be[1:0] == 2'b11 ? 4'b0011 : 4'b0000; mr_mk = 32'hFFFF_FFFE; end
            4'd11: mr_be = a9 ? io_be & 4'b0011 : 4'b0000;
            default: ;
        endcase
    end
    assign mrs_o = dev == D_MISC;
    assign mrr_o = io_req && dev == D_MISC;
    assign mri_o = mr_i;
`ifdef IO_MRX_MISS_MUT
    assign mrb_o = mr_be;                                    // (mutant: a write to a word outside the mirror lands in the miss word)
`else
    assign mrb_o = mr_be & {4{mr_hit}};
`endif
    assign mrm_o = mr_mk;
    assign mrv_o = misc_r;
    wire         mr_we = !MR_X && wr && dev == D_MISC && mr_hit;    // (MR_X: this RAM is never written and never read, so it drops out)
    (* ramstyle = "M10K" *) logic [3:0][7:0] mr [0:15];
    initial for (int i = 0; i < 16; i++) mr[i] = 32'd0;
    logic [31:0] mr_q;
    wire  [31:0] mr_wdk = io_wdata & mr_mk;
    always_ff @(posedge clk) begin
        if (mr_we) begin
            if (mr_be[0]) mr[mr_i][0] <= mr_wdk[7:0];
            if (mr_be[1]) mr[mr_i][1] <= mr_wdk[15:8];
            if (mr_be[2]) mr[mr_i][2] <= mr_wdk[23:16];
            if (mr_be[3]) mr[mr_i][3] <= mr_wdk[31:24];
        end
        if (io_req) mr_q <= mr[mr_i];
    end
    // the rest: the words' addresses are all different, so at most one term is on and their OR is the old
    // if/else chain's word, where the chain's priority put each later compare behind every earlier one
    always_comb begin
        misc_r = 32'd0;
        if (wa[11:0] == 12'h04C) misc_r |= {16'd0, 6'd0, keyin};
        if (!a9 && wa[11:0] == 12'h04D) misc_r |= {8'd0, extkey, 16'd0};
        if (!a9 && wa[11:0] == 12'h090) misc_r |= {16'd0, 6'd0, wramcnt, 6'd0, vramstat};
        if (wa[11:0] == 12'h0C0) misc_r |= a9 ? {30'd0, postflg9} : {31'd0, postflg7};
        if (a9 && wa[11:0] == 12'h018) misc_r |= disp3dcnt;
        // GXSTAT: FIFO empty and under half, engine idle, stack levels 0
        // (only the stub's: with gx_real, 0x600 is D_GX's and misc_r's word never reaches io_rdata; fog room)
`ifndef IO_GXS_MUT
        if (a9 && !gx_real && wa[11:0] == 12'h180) misc_r |= {gx_irqmode, 3'd0, 1'b1, 1'b1, 25'd0};
`else   // mutant (simulation): the stub's GXSTAT word with the real engine
        if (a9 && gx_real && wa[11:0] == 12'h180) misc_r |= {gx_irqmode, 3'd0, 1'b1, 1'b1, 25'd0};
`endif
        if (!NO_ID && wa[11:0] == 12'h3C4) misc_r |= rom_size;
        if (!NO_ID && wa[11:0] == 12'h3C5) misc_r |= 32'h5053_444E;     // "NDSP"
`ifdef IO_NOID_MUT
        if (NO_ID && wa[11:0] == 12'h3C6) misc_r |= 32'h5053_444E;      // (mutant: the word beside them changed)
`endif
        if (wa[11:0] == 12'h3C6) misc_r |= {30'd0, fw_boot, mem_dirty};  // 0xF18
        // 0xF1C: [7:0] the shell's save information (docs/saves.md: the boot ROM's save type), [20:16] nds_ss's status
        // (the save states' program, sw/savestate/ss.h S_*). One word: two decodes of it left save_info unreachable
        if (wa[11:0] == 12'h3C7) misc_r |= {9'd0, ss_rd, 8'd0, save_info};
`ifdef IO_MISC_OR_MUT
        if (wa[11:0] == 12'h3C7) misc_r |= rtc_date;            // (mutant: 0xF20's word decoded at 0xF1C too)
`else
        if (wa[11:0] == 12'h3C8) misc_r |= rtc_date;            // 0xF20
`endif
        if (wa[11:0] == 12'h3C9) misc_r |= {rtc_valid, 7'd0, rtc_time[23:0]};   // 0xF24
    end

`ifndef ALTERA_RESERVED_QIS
    // simulation, +idchk: a program that reads one of the two words (NO_ID on or off)
    always_ff @(posedge clk) if ($test$plusargs("idchk") && !rst && io_req && !io_we && dev == D_MISC && (wa[11:0] == 12'h3C4 || wa[11:0] == 12'h3C5))
        $error("nds_io: the ARM%0d reads 0x04000F%h, a word NO_ID drops", a9 ? 9 : 7, {wa[5:0], 2'b00});
`endif
    // ---------------------------------------------------------------- answer
    dev_t        dev_q;
    logic [31:0] misc_q;
    logic        snd_wait;
    logic        gx_wait;               // a geometry-engine request waits for gx_ack
    logic        snd_stub, snd_cnt;
    always_ff @(posedge clk) begin
        io_ack <= 1'b0;
        if (rst) begin dev_q <= D_NONE; snd_wait <= 1'b0; gx_wait <= 1'b0; gxp_done <= 1'b0; vc_wait <= 1'b0; end
        else begin
            if (io_req) begin
                dev_q <= dev;
                misc_q <= misc_r;
                snd_stub <= dev == D_MISC && !a9 && wa[11:8] == 4'h1 && !snd_real;
                snd_cnt  <= wa[1:0] == 2'd0;               // SOUNDxCNT word (channel stride 16 bytes)
                if (dev == D_SND || dev == D_WIFI) snd_wait <= 1'b1;
                else if (dev == D_GX) gx_wait <= 1'b1;
                else if (io_we && dev == D_MISC && vc_hold) vc_wait <= 1'b1;
                else io_ack <= 1'b1;
            end
            if (snd_wait && (dev_q == D_WIFI ? wf_ack : snd_ack)) begin snd_wait <= 1'b0; io_ack <= 1'b1; end
            if (vc_wait && !vr_busy) begin vc_wait <= 1'b0; io_ack <= 1'b1; end
            // the geometry engine: its own wait, so a parked read's answer (gx_park) goes to gxp_done while other
            // devices are answered; unparked as before (dev_q is still D_GX: no other request came meanwhile)
            gxp_done <= 1'b0;
            if (gx_wait && gx_ack) begin
                gx_wait <= 1'b0;
                if (gx_park) gxp_done <= 1'b1;
                else io_ack <= 1'b1;
            end
        end
    end
    // the parked read's answer is the engine's read data itself, in gxp_done's clock: nds_gpu3d's io_rdata holds it
    // there (its read answer clears g_busy, and the next edge changes io_rdata only for a request to the engine's own
    // registers, which the fabric doesn't send while a read is parked: pk_hold, and pk_go's clock is S_WAIT), and the
    // fabric reads gxp_rdata only with gxp_done (a9_rdata). So no copy register
`ifdef IO_GXP_MUT
    always_ff @(posedge clk) if (gxp_done) gxp_rdata <= gx_rdata;     // (mutant: the answer taken a clock late)
`else
    assign gxp_rdata = gx_rdata;
`endif
    // RDZ: the gates of the words that are not 0 by themselves. (gxp_done's word is taken from gx_rdata directly)
`ifdef IO_RDZ_GX_MUT
    assign gx_on = RDZ && dev_q == D_GX;                                    // (mutant: the engine's last word stays on io_rdata)
`else
    assign gx_on = RDZ && io_ack && dev_q == D_GX;
`endif
    wire  on_rtc = io_ack && dev_q == D_RTC;
    assign wf_on = RDZ && io_ack && dev_q == D_WIFI;
    wire  on_mi = io_ack && dev_q == D_MISC && (snd_stub || !MR_X);         // (nds_io's own word: never with MR_X and the real sound)
    // one cell a bit: the display's word (three signals above, five below), the sound engine's and above the card's and SPI's
    wire  [31:0] rd_b;
    generate if (RDZ) begin : g_rdz
        (* keep = 1 *) wire [31:0] rd_k;
        assign rd_k = disp_rdata | snd_rdata | {cart_rdata[31:16] | spi_rdata[31:16], 16'd0};
        assign rd_b = rd_k;
    end else begin : g_nrdz
        assign rd_b = 32'd0;
    end endgenerate
    // (wf_rdata: nds_top's, 0 but in wf_on's clock; the clock's word is a byte)
    assign io_rdlo = RDZ ? cart_rdata[15:0] | spi_rdata[15:0] | ({16{on_rtc}} & rtc_rdata[15:0]) | wf_rdata[15:0] : 16'd0;
    always_comb begin
        if (RDZ) io_rdata = sys_rdata | rd_b | ({32{on_mi}} & (snd_stub ? (snd_cnt ? {1'b0, snd_q[30:0]} : snd_q) : misc_q | mr_q));
        else unique case (dev_q)
            D_SYS:  io_rdata = sys_rdata;
            D_DISP: io_rdata = disp_rdata;
            D_CART: io_rdata = cart_rdata;
            D_SPI:  io_rdata = spi_rdata;
            D_RTC:  io_rdata = rtc_rdata;
            D_SND:  io_rdata = snd_rdata;
            D_GX:   io_rdata = gx_rdata;
            D_WIFI: io_rdata = wf_rdata;
            D_MISC: io_rdata = snd_stub ? (snd_cnt ? {1'b0, snd_q[30:0]} : snd_q) : MR_X ? sys_rdata : misc_q | mr_q;
            default: io_rdata = 32'd0;
        endcase
    end
    // synthesis translate_off
    // (a request that the fabric holds back, io_pre without io_req, already shows nds_sys's word: it loads nothing then; nds_fabric checks that)
    logic rz_held; always_ff @(posedge clk) rz_held <= io_pre && !io_req;
    always_ff @(posedge clk) if (RDZ && !rst && !io_ack && ((rz_held ? 32'd0 : sys_rdata) | disp_rdata | cart_rdata | spi_rdata) != 32'd0)
        $error("nds_io RDZ: a device's word is not 0 outside its answer (nds_sys %08x, nds_disp %08x, nds_cart %08x, nds_spi %08x)", sys_rdata, disp_rdata, cart_rdata, spi_rdata);
    always_ff @(posedge clk) if (RDZ && !rst && (wf_rdata[31:16] != 16'd0 || rtc_rdata[31:16] != 16'd0 || (!wf_on && wf_rdata != 32'd0)))
        $error("nds_io RDZ: a word outside the half that is wired (WiFi %08x, clock %08x)", wf_rdata, rtc_rdata);
    always_ff @(posedge clk) if (RDZ && !rst && snd_rdata != 32'd0 && dev_q != D_SND) $error("nds_io RDZ: the sound engine's word %08x stays on (device %0d)", snd_rdata, dev_q);
    always_ff @(posedge clk) if (MR_X && !rst && io_req && dev == D_SYS && mr_mk != '1) $error("nds_io MR_X: a word of nds_sys's is masked (%08x)", mr_mk);
    // synthesis translate_on
endmodule
