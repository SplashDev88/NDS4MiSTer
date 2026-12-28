// NDS system blocks (docs/system-blocks.md): DMA, timers, IRQ controllers,
// IPC and the ARM9 divider/square root, for both CPUs, behind one register
// port. Runs at 67.03 MHz; `tick` is high in every second cycle, the one that
// ends a 33.51 MHz system cycle (timers and DIV/SQRT busy times count those).
//
// Register port: one access per cycle from either CPU, the shape of the ARM
// pipeline's data port (docs/arm-pipeline.md): request with byte enables and
// the word address within 0x04000000..0x041FFFFF, read data and a hit flag
// the next cycle. Reads with side effects (IPCFIFORECV) act on the request.
// The integration also sends DMA accesses to this IO space here (fill words,
// other registers) and stalls a CPU while `dma_busy` has its bit set.
//
//   0x0B0..0x0DF DMA0-3 SAD/DAD/CNT   0x0E0..0x0EF DMA fill (ARM9)
//   0x100..0x10F timers               0x180/0x184/0x188 IPCSYNC/FIFOCNT/SEND
//   0x208/0x210/0x214 IME/IE/IF       0x280..0x2BF DIV/SQRT (ARM9)
//   0x4100000 IPCFIFORECV
module nds_sys #(
    parameter logic [31:0] IF_PUT9 = 32'd0, IF_PUT7 = 32'd0,    // sys_irq PUT, a CPU each
    parameter bit DMA_FAST = 0,
    parameter bit DMA_FILL1 = 0,
    parameter bit DMA_HBM = 0,          // sys_dma HBM: HBlank DMAs into palette, VRAM and OAM start on dma_trig9_hbm
    parameter bit DMA_PAIR = 0,         // sys_dma PAIR: two word-aligned 16-bit units as one request (m_pair)
    parameter bit DMA_UALL = 0,         // sys_dma UALL (nds_fabric DMA_UALL): every ARM9 unit with a DS route as one request        // sys_dma FILL1: a fill-word run reads its word once         // sys_dma FAST: combined main-RAM units (m_unit, m_dst)
    parameter bit DMA_HBA  = 0,         // sys_dma HBA: the held HBlank DMA pulse starts only channels enabled at its HBlank
    parameter bit DMA_RDL  = 0,         // sys_dma RDL: the DMA count's decrement in logic, one DSP block less
    parameter bit PUMP     = 0,         // sys_math's u_res written on clk2 (sys_ram64w, 2 -> 1 M10K) and its sqrt on clk2
    // RG1: u_regs also holds the two IPC FIFOs (sys_ipc XR) and nds_io's mirror of its CPU-written registers (nds_io MR_X, the mx_*
    // ports): two M10Ks and two legs of the read path less. All three have the one I/O port, so a clock never has two of them
    parameter bit RG1      = 0,
    // RDZ (nds_io RDZ): io_rdata is 0 but in the clock after sys_rd, nds_io's read of a word from here
    parameter bit RDZ      = 0,
    parameter bit MA1      = 0          // sys_math1: the divider's dividend and quotient through RAMs a bit a clock (two M10Ks more, 60 registers and their selects less)
) (
    input  logic        clk,
    input  logic        clk2,           // PUMP: 2 x clk, phase 0 (else unused)
    input  logic        rst,
    input  logic        tick,
    // register port
    input  logic        io_req,
    input  logic        io_pre,     // io_req without the GX hold, which never holds a timer access: the timers' visit, off g_busy's path
    input  logic        sys_rd,     // RDZ: a read of a word that comes from here (nds_io)
    input  logic        io_tmr,     // io_pre && d_tmr, registered in the fabric (its one-clock path is outside the fabric multicycle)
    // timer writes as nds_fabric decodes them on its grant edge, a register
    // in the request's cycle: bit {cpu, index} (= io_req && io_we && d_tmr
    // and the CPU and index this decode gives; timing: #470, #519)
    input  logic [7:0]  tmr_oh,
    input  logic        io_cpu,     // 0 ARM9, 1 ARM7
    input  logic        io_we,
    input  logic [3:0]  io_be,
    input  logic [20:2] io_addr,
    input  logic [31:0] io_wdata,
    output logic [31:0] io_rdata,
    output logic        io_hit,
    // RG1: an access to one of nds_io's own registers, whose mirror word lies here (a read's answer on io_rdata, 0 for no mirror word)
    input  logic        mx_sel,     // such an address (held from the clock before the request on, as io_addr)
    input  logic        mx_req,     // its request
    input  logic [3:0]  mx_i,       // the word; 15: none, never written, 0
    input  logic [3:0]  mx_be,      // a write's bytes
    input  logic [31:0] mx_mk,      // and the bits it keeps (all ones for this block's own words)
    input  logic [31:0] mx_or,      // a read's live bits, at the request
    // DMA events
    input  logic [7:1]  dma_trig9,
    input  logic        dma_hb_wait,    // nds_disp HBD: a passed HBlank's DMA pulse is still to come
    input  logic        dma_trig9_hbm,  // DMA_HBM (0: ignored)
    input  logic        dma_gx_low,
    input  logic [7:1]  dma_stop9,
    input  logic [3:1]  dma_trig7,
    // DMA memory port
    output logic        m_req,
    output logic        m_we,
    output logic        m_cpu,
    output logic        m_size32,
    output logic [31:0] m_addr,
    output logic [31:0] m_src,
    output logic        m_unit,
    output logic [31:0] m_dst,
    output logic        m_pair,     // DMA_PAIR: the request is two 16-bit units
    output logic [1:0] m_ln,       // sys_dma m_ln
    output logic        m_more,
    output logic [31:0] m_wdata,
    input  logic        m_ack,
    input  logic [31:0] m_rdata,
    output logic [1:0]  dma_busy,
    output logic        dma_hb_run,     // sys_dma hb_run
    // interrupts: external sources as pulses (VBlank, HBlank, VCount, RTC,
    // keypad, card, GX FIFO, SPI, ...), the CPUs' IRQ lines out
    input  logic [31:0] irq_ext9,
    input  logic [31:0] irq_ext7,
    input  logic        if_put,         // the save states' program runs (sys_irq put)
    output logic        f1024,          // the timers' F/1024 tick (sound's output step)
    output logic        irq9,
    output logic        irq7,
    output logic        wake7,          // IE & IF of the ARM7, not gated by IME (a HALTCNT halt ends)
    output logic        math_late,  // simulation check
    output logic [7:0]  dbg_dma_run, // test bench
    output logic        dma_lat_lost // simulation check
);
    // ---- decode
    wire [9:0] w   = io_addr[11:2];
    // io_req comes only for nds_io's D_SYS words (aa-grind 2026-12-19): IPCFIFORECV (bit 20) or, below it, 0x0B0-0x0EF,
    // 0x100-0x10F, 0x180-0x18B, 0x208/0x210/0x214 and the ARM9's 0x280-0x2BF, so bits 21:12 and w[9:8] are 0 there and
    // w[7:5] tells the classes apart (the registered read fields are read only the clock after such a request)
    wire       low = !io_addr[20];
    wire       a9  = !io_cpu;

    logic       d_dma, d_tmr, d_sync, d_cnt, d_send, d_recv, d_irq, d_math;
    logic [1:0] dch, dsel, isel;
    always_comb begin
        d_dma = 1'b0; dch = '0; dsel = '0;
        if (low && w[7:5] == 3'd1 && !(w[4] && w[3])) begin
            d_dma = 1'b1;
            unique case (w[3:0])        // (w - 0x2C) / 3 and % 3
                4'hC: begin dch = 2'd0; dsel = 2'd0; end
                4'hD: begin dch = 2'd0; dsel = 2'd1; end
                4'hE: begin dch = 2'd0; dsel = 2'd2; end
                4'hF: begin dch = 2'd1; dsel = 2'd0; end
                4'h0: begin dch = 2'd1; dsel = 2'd1; end
                4'h1: begin dch = 2'd1; dsel = 2'd2; end
                4'h2: begin dch = 2'd2; dsel = 2'd0; end
                4'h3: begin dch = 2'd2; dsel = 2'd1; end
                4'h4: begin dch = 2'd2; dsel = 2'd2; end
                4'h5: begin dch = 2'd3; dsel = 2'd0; end
                4'h6: begin dch = 2'd3; dsel = 2'd1; end
                default: begin dch = 2'd3; dsel = 2'd2; end
            endcase
        end else if (low && a9 && w[7:5] == 3'd1) begin       // (w[4:3] 11: the fill words)
            d_dma = 1'b1; dch = w[1:0]; dsel = 2'd3;
        end
        d_tmr  = low && w[7:5] == 3'd2;
        d_sync = low && w[7:5] == 3'd3 && w[1:0] == 2'd0;
        d_cnt  = low && w[7:5] == 3'd3 && w[1:0] == 2'd1;
`ifdef SYS_DEC_MUT
        d_send = low && w[7:5] == 3'd3 && w[0] == 1'b0;      // (mutant: SYNC taken as SEND too)
`else
        d_send = low && w[7:5] == 3'd3 && w[1:0] == 2'd2;
`endif
        d_recv = io_addr[20];
        d_irq  = low && w[7:5] == 3'd4;
        isel   = !w[2] ? 2'd0 : !w[0] ? 2'd1 : 2'd2;
        d_math = low && w[7:5] == 3'd5;
    end
    wire rd = io_req && !io_we;
    wire wr = io_req &&  io_we;

    // ---- the register RAM: everything the CPU writes and the hardware does
    // not change, as a write-through copy read back from M10K, so the flop
    // read mux carries only timer counts, IF, IPC status, the DIV/SQRT busy,
    // divide-by-zero and mode bits, and the results. The DMA engine reads
    // CNT and SAD/DAD from it too. Word {cpu, idx}, two 32-bit lanes:
    //   0-3 {DAD, SAD} ch   4-7 {FILL, CNT} ch   8 {IE, IME}
    //   9 {TM1, TM0}  10 {TM3, TM2} (control halves)
    //   11 {NUMER_H, _L}  12 {DENOM_H, _L}  13 {PARAM_H, _L}  14 {SQRTCNT, DIVCNT}
    // Write sizes follow melonDS (TMCNT_H: the DS, above): CNT, timer, DIVCNT/SQRTCNT 16/32-bit; the
    // DIV/SQRT operands 32-bit only; the rest merge bytes.
    wire cnt_ok = io_be == 4'b0011 || io_be == 4'b1100 || io_be == 4'b1111;
    logic       rg_hit, rg_lane;
    logic [3:0] rg_idx, rg_be;
    logic [2:0] rg_kind;            // read: 1 lane, 3 IME, 4 timer, 5 DIVCNT, 6 SQRTCNT, 7 DMA CNT
    always_comb begin
        rg_hit = 1'b1; rg_lane = 1'b0; rg_idx = '0; rg_be = io_be; rg_kind = 3'd1;
        if (d_dma) begin
            rg_idx = {1'b0, dsel[1], dch}; rg_lane = dsel[0];
            if (dsel == 2'd2) begin rg_be = cnt_ok ? io_be : 4'h0; rg_kind = 3'd7; end
        end else if (d_irq && isel != 2'd2) begin
            rg_idx = 4'd8; rg_lane = isel[0]; rg_kind = isel[0] ? 3'd1 : 3'd3;
        end else if (d_tmr) begin
            // TMCNT_H (DS_RULE_TMRCNT, hwref run 34): a write that reaches
            // its low byte takes effect, and bits 3-5 and 8-15 read 0
            rg_idx = 4'd9 + 4'(w[1]); rg_lane = w[0]; rg_kind = 3'd4;
            // (fog room: only byte 2, TMCNT_H's low byte; byte 3 is never written and stays the RAM's power-up 0)
`ifndef SYS_TMH_MUT
            rg_be = io_be[2] ? 4'b0100 : 4'h0;
`else       // mutant (simulation): byte 3 written too, unmasked: TMCNT_H bits 8-15 read back
            rg_be = io_be[2] ? 4'b1100 : 4'h0;
`endif
        end else if (d_math && (w[3:2] == 2'b01 || w[3:1] == 3'b111)) begin
            rg_idx = w[3] ? 4'd13 : 4'd11 + 4'(w[1]); rg_lane = w[0];
            rg_be = io_be == 4'hF ? 4'hF : 4'h0;
        end else if (d_math && (w[3:0] == 4'd0 || w[3:0] == 4'd12)) begin
            rg_idx = 4'd14; rg_lane = w[3]; rg_kind = w[3] ? 3'd6 : 3'd5;
            rg_be = io_be[1:0] == 2'b11 ? 4'b0011 : 4'h0;
        end else rg_hit = 1'b0;
    end
    logic [4:0]  dma_raddr;
    logic [63:0] reg_rd;
    logic        ipc_we;            // RG1: a FIFO push or clear, and the access's FIFO word
    logic [4:0]  ipc_a;
    wire         ms     = RG1 && mx_sel;
    wire         ip     = RG1 && !mx_sel && (d_send || d_recv || d_cnt);
    wire         cpu_rg = RG1 ? mx_req && !io_we || rd && (rg_hit || d_recv) : rd && rg_hit;
    // (not double-pumped: the DMA reads both halves in one clock and the CPU
    // read takes its lane straight into the fabric's read mux, so a pumped
    // block's half-cycle output failed timing, #1050/#1051 -1.1..-1.8 ns)
    // RG1's rows: 0-31 the registers, 32-47 the FIFOs {sender, index[3:1]}, 48-55 the mirror's 16 words
    logic [5:0]  ca;                // the CPU's word (or the DMA engine's I/O access)
    logic        ch;                // its half
    always_comb begin
        ca = {1'b0, io_cpu, rg_idx}; ch = rg_lane;
        if (ms) begin ca = {3'b110, mx_i[3:1]}; ch = mx_i[0]; end
        else if (ip) begin
            ca = {2'b10, ipc_a[4], d_cnt ? 3'd0 : ipc_a[3:1]};           // (a clear zeroes entry 0)
`ifdef SYS_RG1_HALF_MUT
            ch = 1'b0;                                                   // (mutant: entries 2n and 2n + 1 are one word)
`else
            ch = !d_cnt && ipc_a[0];
`endif
        end
    end
    wire  [3:0]  c_be = ms ? mx_be : ip ? 4'hF : rg_be;
    wire         c_we = RG1 ? wr && rg_hit || ipc_we || mx_req && io_we : wr && rg_hit;
`ifdef SYS_RG1_MASK_MUT
    wire  [31:0] c_mk = 32'hFFFF_FFFF;                                   // (mutant: a mirror write unmasked)
`else
    wire  [31:0] c_mk = RG1 ? mx_mk : 32'hFFFF_FFFF;
`endif
    // a halfword SEND doubles, IPCFIFOCNT's word is a clear's 0. (Neither needs !mx_sel: nds_io's words whose address reads as
    // one of these here are no mirror words and write no byte)
    wire  [31:0] c_wd = {RG1 && d_send && io_be == 4'b0011 ? io_wdata[15:0] : io_wdata[31:16], io_wdata[15:0]}
                        & c_mk & {32{!(RG1 && d_cnt)}} & (d_tmr && !ms ? 32'hFFC7_FFFF : 32'hFFFF_FFFF);
    sys_ram64be #(.AW(RG1 ? 6 : 5)) u_regs (.clk, .we(c_we), .waddr(ca[4 + 32'(RG1):0]),
        .be(ch ? {c_be, 4'h0} : {4'h0, c_be}), .wdata({2{c_wd}}),
        .raddr(cpu_rg ? ca[4 + 32'(RG1):0] : (5 + 32'(RG1))'(dma_raddr)), .rdata(reg_rd));

    // ---- blocks
    logic [7:0]  dma_en;
    logic [3:0]  dirq9, dirq7;
    sys_dma #(.FAST(DMA_FAST), .FILL1(DMA_FILL1), .UALL(DMA_UALL), .PAIR(DMA_PAIR), .HBA(DMA_HBA), .RDL(DMA_RDL), .HBM(DMA_HBM)) u_dma (
        .clk, .rst, .cnt_we(wr && d_dma && dsel == 2'd2 && cnt_ok), .cpu(io_cpu), .ch(dch),
        .be(io_be), .wdata(io_wdata), .en_q(dma_en),
`ifdef SYS_RG1_GNT_MUT
        .reg_gnt(!(rd && rg_hit)), .reg_raddr(dma_raddr), .reg_rd,       // (mutant: the DMA doesn't wait for a FIFO or mirror read)
`else
        .reg_gnt(!cpu_rg), .reg_raddr(dma_raddr), .reg_rd,
`endif
        .trig9(dma_trig9), .hb_wait(dma_hb_wait), .trig9_hbm(dma_trig9_hbm), .gx_low(dma_gx_low), .stop9(dma_stop9), .trig7(dma_trig7),
        .m_req, .m_we, .m_cpu, .m_size32, .m_addr, .m_src, .m_unit, .m_dst, .m_pair, .m_ln, .m_more, .m_wdata, .m_ack, .m_rdata,
        .busy(dma_busy), .hb_run(dma_hb_run), .irq9(dirq9), .irq7(dirq7), .dbg_run(dbg_dma_run), .lat_lost(dma_lat_lost));

    logic [31:0] t9_rd, t7_rd;
    logic [3:0]  tirq9, tirq7;
    // synthesis translate_off
    always @(posedge clk) if (!rst && tmr_oh !== ((wr && d_tmr) ? 8'd1 << {!a9, w[1:0]} : 8'd0))
        $display("nds_sys: ERROR: the fabric's timer decode (%b) is not this one's", tmr_oh);
    // a timer read's request clock is a timer visit (acc = io_tmr): the RAM's address is acc_i, so the visit slot is no
    // path to ff_rd (build_ds.sh: its false path)
    always @(posedge clk) if (!rst && io_req && d_tmr && !io_tmr)
        $display("nds_sys: ERROR: a timer request without io_tmr at %0t", $time);
    // synthesis translate_on
    // The ARM9's timers 0-1 increment in DSP blocks (2), with the fabric's
    // one-hot write select straight in and atmax off the DSP's output; its
    // timers 2-3 and all the ARM7's on carry chains (#731, #733-#737; #842:
    // be -> u_tmr7 ctr[1] -0.316 ns through the DSP; system-blocks.md, "Timers")
    // the timers' free-running prescaler, from power-on: reset doesn't touch it
    logic [9:0] tmr_dv = '0;
    always_ff @(posedge clk) if (tick) tmr_dv <= tmr_dv + 10'd1;
    wire [3:0] tmr_tap = {&tmr_dv[9:0], &tmr_dv[7:0], &tmr_dv[5:0], 1'b1} & {4{tick}};
    assign f1024 = tmr_tap[3];
    logic [31:0] t_rd;
    logic [7:0]  tirq /*verilator public_flat_rd*/;
    sys_timers u_tmr (.clk, .rst, .tick, .dv(tmr_dv), .acc(io_tmr), .acc_i({!a9, w[1:0]}), .we(wr), .be(io_be),
        .wdata(io_wdata), .rdata(t_rd), .irq(tirq));
    assign t9_rd = t_rd; assign t7_rd = t_rd;
    assign tirq9 = tirq[3:0]; assign tirq7 = tirq[7:4];

    logic [15:0] sync_rd, cnt_rd;
    logic [31:0] recv_rd;
    logic [2:0]  pirq9, pirq7;
    sys_ipc #(.XR(RG1)) u_ipc (.a_we(io_we), .xwe(ipc_we), .xa(ipc_a), .clk, .rst, .cpu(io_cpu), .sync_we(wr && d_sync), .cnt_we(wr && d_cnt),
        .send_we(wr && d_send), .recv_re(rd && d_recv), .be(io_be), .wdata(io_wdata),
        .rd_sync(sync_rd), .rd_cnt(cnt_rd), .rd_recv(recv_rd), .irq9(pirq9), .irq7(pirq7));

    logic [31:0] math_rd, math_res;
    wire d_res = d_math && (w[3:2] == 2'b10 || w[3:0] == 4'd13);   // results, from sys_math's RAM
    // synthesis translate_off
    // +mathmon: every ARM9 access to DIVCNT..SQRT_PARAM with each unit's state
    // (D/S: busy, with the divider's iterations left / the root's next nibble), for timing-dependent readers
    logic [63:0] mm_cyc = 0;
    bit          mm_on;
    logic [1:0]  mm_b;
    logic [6:0]  mm_d;
    logic [3:0]  mm_s;
    initial mm_on = $test$plusargs("mathmon");
    always @(posedge clk) begin
        mm_cyc <= mm_cyc + 64'd1;
        if (mm_on && io_req && d_math)
            $display("mathmon %0d %s %03x %08x be %x div %s%0d sqrt %s%0d", mm_cyc, io_we ? "W" : "R",
                     12'h280 + {w[3:0], 2'b00}, io_we ? io_wdata : math_rd, io_be,
                     mm_b[1] ? "busy" : "idle", mm_d, mm_b[0] ? "busy" : "idle", mm_s);
    end
    // synthesis translate_on
    generate if (MA1) begin : g_m1
        // (re only under io_pre: in the first of a request's two clocks the address is still on its way (build_ds.sh's two-clock paths), and no
        // memory block may have an address register that catches it then, for reads as for writes: Quartus's message 176045. u_regs' address likewise
        // is the CPU's under cpu_rg alone)
        sys_math1 u_math (.clk, .rst, .we(wr && d_math), .be(io_be), .wa(w[3:0]), .wdata(io_wdata), .ra(w[3:0]), .re((RDZ ? sys_rd : io_pre && !io_we) && d_res && !ms), .rdata(math_rd), .res_q(math_res));
        assign math_late = 1'b0;
        // synthesis translate_off
        assign mm_b = {u_math.divcnt[15], u_math.sqrtcnt[15]}; assign mm_d = 7'(u_math.ic) + 7'd1; assign mm_s = u_math.sit;
        // synthesis translate_on
    end else begin : g_m0
        sys_math #(.PUMP(PUMP)) u_math (.clk, .clk2, .rst, .tick, .we(wr && d_math), .be(io_be), .wa(w[3:0]),
            .wdata(io_wdata), .ra(w[3:0]), .rdata(math_rd), .res_q(math_res), .late(math_late));
        // synthesis translate_off
        assign mm_b = {u_math.dst != 2'd0, u_math.sst != 2'd0}; assign mm_d = 7'(u_math.dim) + 7'd1; assign mm_s = u_math.sit;
        // synthesis translate_on
    end endgenerate

    logic [31:0] i9_ime, i9_ie, i9_if, i7_ime, i7_ie, i7_if;
    sys_irq #(.PUT(IF_PUT9)) u_irq9 (.clk, .rst, .we(wr && d_irq && a9), .be(io_be), .sel(isel), .wdata(io_wdata),
        .src(irq_ext9 | {13'd0, pirq9, 4'd0, dirq9, 1'b0, tirq9, 3'd0}), .put(if_put),
        .rd_ime(i9_ime), .rd_ie(i9_ie), .rd_if(i9_if), .irq(irq9));
    sys_irq #(.PUT(IF_PUT7)) u_irq7 (.clk, .rst, .we(wr && d_irq && !a9), .be(io_be), .sel(isel), .wdata(io_wdata),
        .src(irq_ext7 | {13'd0, pirq7, 4'd0, dirq7, 1'b0, tirq7, 3'd0}), .put(if_put),
        .rd_ime(i7_ime), .rd_ie(i7_ie), .rd_if(i7_if), .irq(irq7));
    assign wake7 = |(i7_ie & i7_if);

    // ---- read data: flops muxed in the request cycle, RAMs the next
    // Every source is 0 outside the bits it supplies, so the read is an OR: the flop word holds only its own fields
    // (IF, not IME/IE, whose reads come from the register copy; a DMA CNT read's enable at bit 31), and the RAM words
    // pass through selects decoded at the request edge (the register copy's per bit group, by kind: 1 lane, 3 IME,
    // 4 timer, 5 DIVCNT, 6 SQRTCNT, 7 DMA CNT)
    logic [31:0] ff_or;
    logic [5:0]  rw_g;              // the register copy's bits read: 31; 30:16; 15; 14 and 1; 13:2; 0
    logic        lane_q, recv_q, mres_q;
    wire  [2:0]  k = rg_hit ? rg_kind : 3'd0;
    always_ff @(posedge clk) begin
`ifdef SYS_RG1_FF_MUT
        ff_or <= d_tmr  ? {16'd0, a9 ? t9_rd[15:0] : t7_rd[15:0]} :     // (mutant: a mirror read ORs what its address means here)
`else
        ff_or <= ms     ? mx_or :
`endif
                 d_tmr  ? {16'd0, a9 ? t9_rd[15:0] : t7_rd[15:0]} :
                 d_sync ? {16'd0, sync_rd} :
                 d_cnt  ? {16'd0, cnt_rd} :
                 d_irq && w[0] ? (a9 ? i9_if : i7_if) :
                 d_math ? math_rd :
                 d_dma && dsel == 2'd2 ? {dma_en[{io_cpu, dch}], 31'd0} : 32'd0;
        rw_g   <= {k == 3'd1 || k == 3'd4, k == 3'd1 || k == 3'd4 || k == 3'd7, k == 3'd1 || k == 3'd7,
                   k == 3'd1 || k == 3'd6 || k == 3'd7, k == 3'd1 || k == 3'd5 || k == 3'd6 || k == 3'd7,
                   k == 3'd1 || k == 3'd3 || k == 3'd7};
        if (ms || RG1 && d_recv) rw_g <= 6'h3F;                         // (whole words)
        recv_q <= !RG1 && d_recv;
        mres_q <= d_res && !ms;
`ifdef SYS_RDZ_MUT
        if (RDZ && !(io_pre && !io_we)) begin                           // (mutant: any device's read opens the words)
`else
        if (RDZ && !sys_rd) begin                                       // no read of a word from here: 0 in the next clock
`endif
            ff_or <= 32'd0; rw_g <= 6'd0; recv_q <= 1'b0; mres_q <= 1'b0;
        end
        lane_q <= ch;
        io_hit <= io_req && (d_dma || d_tmr || d_sync || d_cnt || d_send || d_recv || d_irq || d_math);
    end
    wire [31:0] rw = lane_q ? reg_rd[63:32] : reg_rd[31:0];
`ifdef SYS_RDOR_MUT
    wire [31:0] rw_m = {rw_g[5], {15{rw_g[4]}}, rw_g[3], rw_g[2], {12{rw_g[1]}}, rw_g[2], rw_g[2]};
`else
    wire [31:0] rw_m = {rw_g[5], {15{rw_g[4]}}, rw_g[3], rw_g[2], {12{rw_g[1]}}, rw_g[2], rw_g[0]};
`endif
    wire [31:0] rd_w = (rw & rw_m) | ff_or | (recv_rd & {32{recv_q}}) | (math_res & {32{MA1 || mres_q}});
    // RDZ: one cell a bit (the lane, the two halves, the group's select, ff_or, the math result: with RG1 and MA1 six signals)
    generate if (RDZ) begin : g_rdz
        (* keep = 1 *) wire [31:0] rd_k;
        assign rd_k = rd_w;
        assign io_rdata = rd_k;
    end else begin : g_nrdz
        assign io_rdata = rd_w;
    end endgenerate
endmodule
