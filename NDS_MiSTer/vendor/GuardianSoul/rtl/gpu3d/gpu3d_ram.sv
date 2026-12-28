// Simple dual-port RAM: one write port, one registered read port
// (old data on a same-address read/write). Maps to M10K/MLAB; STYLE is
// Quartus's ramstyle ("AUTO" lets it choose; "MLAB" for small tables, to
// save M10K blocks).
module gpu3d_ram #(
    parameter int W  = 8,
    parameter int AW = 8,
    parameter     STYLE = "AUTO"
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata
);
    (* ramstyle = STYLE *) logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        rdata <= mem[raddr];
`ifndef SYNTHESIS
        // synthesis translate_off
        // An MLAB need not return old data on a same-address read and
        // write: the simulation returns garbage then, so a design that
        // depended on it would fail the pixel-exact checks
        if ((STYLE == "MLAB" || STYLE == "M10K, no_rw_check") && we && waddr == raddr) rdata <= ~mem[raddr];
        // synthesis translate_on
`endif
    end
endmodule

// gpu3d_ram with a read enable: rdata keeps its value while re is low (the
// M10K's read clock enable)
module gpu3d_ram_re #(
    parameter int W  = 8,
    parameter int AW = 8
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic          re,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata
);
    logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        if (re) rdata <= mem[raddr];
    end
endmodule

// Small table with a combinational read (a register file in MLAB): one
// write port, the read sees the entry as written by the last clock edge.
// FE = 1: in M10K instead, the read address taken on the falling edge (the Saturn core's FERAM): the word is out
// in the clock's second half, as the MLAB's asynchronous read gives it (the write at this clock's rising edge
// seen). raddr must settle in the first half and rdata be used within the second (gxeng's u_vm: from registers,
// into registers)
// SY = 1: in M10K with a plain synchronous read: rdata is the word at the raddr of the clock before (the write of
// that clock not seen). For a reader whose address is held and whose data is taken a clock or more later.
module gpu3d_lram #(
    parameter int W  = 8,
    parameter int AW = 2,
    parameter bit FE = 1'b0,
    parameter bit SY = 1'b0,
    parameter bit Z  = 1'b0                     // (FE) words that are never written read as 0
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata
);
    generate if (SY) begin : g_sy
        (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [0:(1<<AW)-1];
        always_ff @(posedge clk) if (we) mem[waddr] <= wdata;
`ifdef GPU3D_LRAM_SY_MUT
        always_ff @(posedge clk) rdata <= mem[raddr ^ AW'(1)];   // (mutant: the neighbouring word)
`else
        always_ff @(posedge clk) rdata <= mem[raddr];
`endif
    end else if (FE) begin : g_fe
        (* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [0:(1<<AW)-1];
        if (Z) begin : g_z initial for (int i = 0; i < (1 << AW); i++) mem[i] = '0; end
        always_ff @(posedge clk) if (we) mem[waddr] <= wdata;
        always_ff @(negedge clk) rdata <= mem[raddr];
    end else begin : g_ml
        (* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem [0:(1<<AW)-1];
        always_ff @(posedge clk) if (we) mem[waddr] <= wdata;
        assign rdata = mem[raddr];
    end endgenerate
endmodule

// True dual-port RAM with one write port: port A writes or reads (a write returns the new word on
// a_q), port B only reads; a port-B read of the word port A writes in the same clock returns the
// old word (as gpu3d_ram). One M10K set for two readers of the same table, where two gpu3d_ram copies
// written together would take two. Synthesis instantiates altsyncram (true dual-port inference is
// unreliable: nds_tdp_ram).
module gpu3d_tdp #(
    parameter int W  = 8,
    parameter int AW = 8
) (
    input  logic          clk,
    input  logic [AW-1:0] a_addr,
    input  logic          a_we,
    input  logic [W-1:0]  a_d,
    output logic [W-1:0]  a_q,
    input  logic [AW-1:0] b_addr,
    output logic [W-1:0]  b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("BIDIR_DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (W),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (W),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .outdata_reg_a                      ("UNREGISTERED"),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .indata_reg_b                       ("CLOCK0"),
        .wrcontrol_wraddress_reg_b          ("CLOCK0"),
        .read_during_write_mode_port_a      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_port_b      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_mixed_ports ("OLD_DATA"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .address_a (a_addr),
        .data_a    (a_d),
        .wren_a    (a_we),
        .q_a       (a_q),
        .address_b (b_addr),
        .data_b    ({W{1'b0}}),
        .wren_b    (1'b0),
        .q_b       (b_q)
    );
`else
    logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (a_we) begin mem[a_addr] <= a_d; a_q <= a_d; end
        else a_q <= mem[a_addr];
        b_q <= mem[b_addr];
    end
`endif
endmodule

// gpu3d_tdp with a write on port B too (nds_g3d_store FLINK: the slots' chain in u_sh3)
module gpu3d_tdpw #(
    parameter int W  = 8,
    parameter int AW = 8
) (
    input  logic          clk,
    input  logic [AW-1:0] a_addr,
    input  logic          a_we,
    input  logic [W-1:0]  a_d,
    output logic [W-1:0]  a_q,
    input  logic [AW-1:0] b_addr,
    input  logic          b_we,
    input  logic [W-1:0]  b_d,
    output logic [W-1:0]  b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("BIDIR_DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (W),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (W),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .outdata_reg_a                      ("UNREGISTERED"),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .indata_reg_b                       ("CLOCK0"),
        .wrcontrol_wraddress_reg_b          ("CLOCK0"),
        .read_during_write_mode_port_a      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_port_b      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_mixed_ports ("OLD_DATA"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .address_a (a_addr),
        .data_a    (a_d),
        .wren_a    (a_we),
        .q_a       (a_q),
        .address_b (b_addr),
        .data_b    (b_d),
        .wren_b    (b_we),
        .q_b       (b_q)
    );
`else
    logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (a_we) begin mem[a_addr] <= a_d; a_q <= a_d; end
        else a_q <= mem[a_addr];
        if (b_we) begin mem[b_addr] <= b_d; b_q <= b_d; end
        else b_q <= mem[b_addr];
        if (a_we && b_we && a_addr == b_addr) $error("gpu3d_tdpw: both ports write %h", a_addr);
    end
`endif
endmodule

// A span-constant word (gpu3d_raster's descriptor fields abase/aqs), written
// when the walker loads a span. Once an M10K word read every clock, but
// Quartus built its two words as flops (nds-fit #867: 0 M10K, 198 registers
// and 50 ALMs, mem and q): now the word itself, q taken at the write. q
// changes a clock earlier than the RAM's, still while P0-P13 are empty (the
// raster's g_dram check), and build_ds.sh's sd_cur -> P12 multicycle and the
// sd_nx hold exception still name it (gpu3d_dword:g_dram.u_dram|q).
module gpu3d_dword #(
    parameter int W = 160
) (
    input  logic         clk,
    input  logic         we,
    input  logic [W-1:0] wd,
    output logic [W-1:0] q
);
    always_ff @(posedge clk)
        if (we) q <= wd;
endmodule
// A delay line's ring with its stage register folded into the read: rdata is
// the register `if (en) r <= mem[raddr]` an MLAB ring (gpu3d_lram) feeds, so
// it fits an M10K (address register with a clock enable; old data on a
// same-address read and write, as the MLAB's read before the edge gave).
module gpu3d_sram_en #(
    parameter int W  = 8,
    parameter int AW = 5,
    parameter STYLE = "M10K"
) (
    input  logic          clk,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic          en,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata
);
    (* ramstyle = STYLE *) logic [W-1:0] mem [0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        if (en) rdata <= mem[raddr];
    end
endmodule
// A delay ring (gpu3d_raster's dly_wp lines) in M10K: rdata is what an MLAB
// ring (gpu3d_lram written at wp on every advance, read combinationally at
// wp - D) shows, from a registered read. The ring's contents and wp change
// only on an advance (en: the clocks wp moves on), so the entry the ring
// shows after an advance can be read on it: wp - D + 1 into the M10K's read
// register (K = 1), or wp - D + 2 one advance earlier into it and then into
// one more register (K = 2: an output that feeds logic starts from a
// register; Quartus can take it as the block's output register).
// The read never meets the write (D > K) and the entry is not yet
// overwritten (D - K < 2^AW). D <= K keeps the MLAB ring.
module gpu3d_dring #(
    parameter int W  = 8,
    parameter int AW = 5,
    parameter int D  = 2,
    parameter int K  = 1,
    parameter STYLE = "M10K"
) (
    input  logic          clk,
    input  logic          we,             // write wdata at wp (the ring's write enable)
    input  logic          en,             // wp moves on this clock
    input  logic [AW-1:0] wp,
    input  logic [W-1:0]  wdata,
    output logic [W-1:0]  rdata
);
    generate
    if (D > K && D - K < (1 << AW)) begin : g_m10k
        logic [W-1:0] q;
        gpu3d_sram_en #(.W(W), .AW(AW), .STYLE(STYLE)) u_r (
            .clk, .we, .waddr(wp), .wdata, .en, .raddr(AW'(wp - AW'(D - K))), .rdata(q));
        if (K == 2) begin : g_k2
            always_ff @(posedge clk) if (en) rdata <= q;
        end else begin : g_k1
            assign rdata = q;
        end
`ifndef SYNTHESIS
        initial if (K != 1 && K != 2) $error("gpu3d_dring: K is 1 or 2");
`endif
    end else begin : g_mlab
        gpu3d_lram #(.W(W), .AW(AW)) u_r (
            .clk, .we, .waddr(wp), .wdata, .raddr(AW'(wp - AW'(D))), .rdata);
    end
    endgenerate
endmodule
// Two delay rings (gpu3d_dring) on the same wp / we / en in one M10K word
// (W0 + W1 <= 40): both read at wp - C into the block's read register, then
// ring i passes K_i - 1 = D_i - C - 1 more registers (one an advance), so
// each shows what its own gpu3d_dring would (the entry written D_i advances
// ago). C >= 1 keeps the read off the write; D_i - C < 2^AW keeps the entry.
module gpu3d_dring2 #(
    parameter int W0 = 8,
    parameter int D0 = 2,
    parameter int W1 = 8,
    parameter int D1 = 2,
    parameter int C  = 1,
    parameter int AW = 5,
    parameter STYLE = "M10K"
) (
    input  logic           clk,
    input  logic           we,
    input  logic           en,
    input  logic [AW-1:0]  wp,
    input  logic [W0-1:0]  wdata0,
    input  logic [W1-1:0]  wdata1,
    output logic [W0-1:0]  rdata0,
    output logic [W1-1:0]  rdata1
);
    localparam int K0 = D0 - C, K1 = D1 - C;
`ifdef GPU3D_DRING2_C0_MUT
    localparam int CR = 0;                  // (mutant: the read at the write's address)
`else
    localparam int CR = C;
`endif
    logic [W0+W1-1:0] q;
    wire  [AW-1:0]    ra = AW'(wp - AW'(CR));
    gpu3d_sram_en #(.W(W0 + W1), .AW(AW), .STYLE(STYLE)) u_r (
        .clk, .we, .waddr(wp), .wdata({wdata1, wdata0}), .en, .raddr(ra), .rdata(q));
    generate
        if (K0 == 1) begin : g_k0
            assign rdata0 = q[W0-1:0];
        end else begin : g_s0
            logic [K0-2:0][W0-1:0] s;
            always_ff @(posedge clk) if (en) begin
                s[0] <= q[W0-1:0];
                for (int i = 1; i < K0 - 1; i++) s[i] <= s[i-1];
            end
            assign rdata0 = s[K0-2];
        end
        if (K1 == 1) begin : g_k1
            assign rdata1 = q[W0+W1-1:W0];
        end else begin : g_s1
            logic [K1-2:0][W1-1:0] s;
            always_ff @(posedge clk) if (en) begin
                s[0] <= q[W0+W1-1:W0];
                for (int i = 1; i < K1 - 1; i++) s[i] <= s[i-1];
            end
            assign rdata1 = s[K1-2];
        end
    endgenerate
`ifndef SYNTHESIS
    initial if (C < 1 || K0 < 1 || K1 < 1 || D0 - C >= (1 << AW) || D1 - C >= (1 << AW) || W0 + W1 > 40)
        $error("gpu3d_dring2: C %0d, D %0d/%0d, W %0d+%0d out of range", C, D0, D1, W0, W1);
    // the read never meets the write: an M10K's same-address read during a write is not the MLAB's (STYLE)
    // synthesis translate_off
    always_ff @(posedge clk) if (we && en && ra == wp) $error("gpu3d_dring2: the read meets the write at %0d", wp);
    // synthesis translate_on
`endif
endmodule

// Two W-bit tables (W <= 20) written at one address by separate enables and
// read together at one address, in one M10K: halves of a 40-bit word with
// byte enables (10-bit bytes). Registered read (raddr a clock before rdata);
// K = 2 adds the block's output register (raddr two clocks before rdata). A
// same-address read and write returns undefined data (mixed-port DONT_CARE):
// the simulation inverts the word then, so a design that relied on it fails
// its checks. Synthesis instantiates altsyncram (byte enables are not
// inferred for 10-bit bytes).
module gpu3d_ram_be2 #(
    parameter int W  = 17,
    parameter int AW = 5,
    parameter int K  = 1
) (
    input  logic          clk,
    input  logic          we0,            // write wdata into table 0 at waddr
    input  logic          we1,            // ... table 1
    input  logic [AW-1:0] waddr,
    input  logic [W-1:0]  wdata,
    input  logic [AW-1:0] raddr,
    output logic [W-1:0]  rdata0,
    output logic [W-1:0]  rdata1
);
    logic [39:0] q;
    assign rdata0 = q[W-1:0];
    assign rdata1 = q[20 +: W];
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (40),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (40),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .width_byteena_a                    (4),
        .byte_size                          (10),
        .outdata_reg_b                      (K == 2 ? "CLOCK0" : "UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .rdcontrol_reg_b                    ("CLOCK0"),
        .address_aclr_b                     ("NONE"),
        .outdata_aclr_b                     ("NONE"),
        .read_during_write_mode_mixed_ports ("DONT_CARE"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .wren_a    (we0 || we1),
        .address_a (waddr),
        .data_a    ({{(20-W){1'b0}}, wdata, {(20-W){1'b0}}, wdata}),
        .byteena_a ({we1, we1, we0, we0}),
        .address_b (raddr),
        .q_b       (q)
    );
`else
    logic [W-1:0] m0 [0:(1<<AW)-1];
    logic [W-1:0] m1 [0:(1<<AW)-1];
    logic [39:0]  r;
    always_ff @(posedge clk) begin
        if (we0) m0[waddr] <= wdata;
        if (we1) m1[waddr] <= wdata;
        r <= {{(20-W){1'b0}}, m1[raddr], {(20-W){1'b0}}, m0[raddr]};
`ifndef SYNTHESIS
        // synthesis translate_off
        if ((we0 || we1) && waddr == raddr) r <= ~{{(20-W){1'b0}}, m1[raddr], {(20-W){1'b0}}, m0[raddr]};
        // synthesis translate_on
`endif
    end
    generate if (K == 2) begin : g_k2
        always_ff @(posedge clk) q <= r;
    end else begin : g_k1
        assign q = r;
    end endgenerate
`ifndef SYNTHESIS
    initial if (W > 20 || (K != 1 && K != 2)) $error("gpu3d_ram_be2: W <= 20, K 1 or 2");
`endif
`endif
endmodule
// One 40-bit word a line in one M10K, written by 10-bit byte enables and read
// at a registered address with an unregistered output (raddr a clock before
// rdata, as a gpu3d_lram FE copy read at a register one clock on gives it:
// gpu3d_gxfu's beat store, BG8). Single clock: the block's read address is
// taken at the rising edge, not the falling one. A same-address read and
// write in one clock returns undefined data (mixed-port DONT_CARE): the
// simulation inverts the word then, so a design that relied on it fails its
// checks. Synthesis instantiates altsyncram (byte enables are not inferred
// for 10-bit bytes).
module gpu3d_ram_be40 #(
    parameter int AW = 8
) (
    input  logic          clk,
    input  logic          we,
    input  logic [3:0]    be,             // bytes [9:0], [19:10], [29:20], [39:30]
    input  logic [AW-1:0] waddr,
    input  logic [39:0]   wdata,
    input  logic [AW-1:0] raddr,          // registered in the block: rdata is its word from the next clock
    output logic [39:0]   rdata
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (40),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (40),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .width_byteena_a                    (4),
        .byte_size                          (10),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .rdcontrol_reg_b                    ("CLOCK0"),
        .address_aclr_b                     ("NONE"),
        .outdata_aclr_b                     ("NONE"),
        .read_during_write_mode_mixed_ports ("DONT_CARE"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .wren_a    (we),
        .address_a (waddr),
        .data_a    (wdata),
        .byteena_a (be),
        .address_b (raddr),
        .q_b       (rdata)
    );
`else
    logic [39:0]   m [0:(1<<AW)-1];
    logic [AW-1:0] ra_q;
    logic          col;
    always_ff @(posedge clk) begin
        for (int k = 0; k < 4; k++) if (we && be[k]) m[waddr][10*k +: 10] <= wdata[10*k +: 10];
        ra_q <= raddr;
        col  <= we && be != 4'd0 && waddr == raddr;
    end
    assign rdata = col ? ~m[ra_q] : m[ra_q];
`endif
endmodule
// Four W-bit tables (W <= 10) written at one address by separate enables and
// read together at one address, in one M10K: quarters of a 40-bit word with
// byte enables (10-bit bytes; nds_lcache_n's four ways). Registered read; a
// same-address read and write returns the old word (mixed-port OLD_DATA), as
// the inferred RAM it replaces. Power-up 0. Synthesis instantiates altsyncram
// (byte enables are not inferred for 10-bit bytes).
module gpu3d_ram_be4 #(
    parameter int W  = 10,
    parameter int AW = 7
) (
    input  logic               clk,
    input  logic [3:0]         we,            // table k written at waddr
    input  logic [AW-1:0]      waddr,
    input  logic [3:0][W-1:0]  wdata,
    input  logic [AW-1:0]      raddr,
    output logic [3:0][W-1:0]  rdata
);
    logic [39:0] q;
    always_comb
        for (int k = 0; k < 4; k++) rdata[k] = q[10*k +: W];
`ifdef ALTERA_RESERVED_QIS
    logic [39:0] d;
    always_comb begin
        d = '0;
        for (int k = 0; k < 4; k++) d[10*k +: W] = wdata[k];
    end
    altsyncram #(
        .operation_mode                     ("DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (40),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (40),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .width_byteena_a                    (4),
        .byte_size                          (10),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .rdcontrol_reg_b                    ("CLOCK0"),
        .address_aclr_b                     ("NONE"),
        .outdata_aclr_b                     ("NONE"),
        .read_during_write_mode_mixed_ports ("OLD_DATA"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .wren_a    (|we),
        .address_a (waddr),
        .data_a    (d),
        .byteena_a (we),
        .address_b (raddr),
        .q_b       (q)
    );
`else
    logic [W-1:0] m [4][0:(1<<AW)-1];
    initial for (int k = 0; k < 4; k++) for (int i = 0; i < (1 << AW); i++) m[k][i] = '0;
    always_ff @(posedge clk) begin
        for (int k = 0; k < 4; k++) if (we[k]) m[k][waddr] <= wdata[k];
        q <= '0;
        for (int k = 0; k < 4; k++) q[10*k +: W] <= m[k][raddr];
    end
`ifndef SYNTHESIS
    initial if (W > 10) $error("gpu3d_ram_be4: W <= 10");
`endif
`endif
endmodule

// N 64-bit tables (N even) written at one address by separate enables and read together at one address, in
// 3.5 N M10K instead of 4 N: 512 x 20 blocks (two 10-bit bytes, byte enables). Table k keeps bits 59:0 in six
// bytes of its own three blocks and bits 63:60 in one byte of a block it shares with table k ^ 1 (nds_g3d_cache2's
// way data: docs/plan-next.md "RC12b 3D room"). Registered read; a same-address read and write returns the old
// word (mixed-port OLD_DATA), as the inferred gpu3d_ram it replaces. Synthesis instantiates altsyncram (byte
// enables are not inferred for 10-bit bytes).
module gpu3d_ram_w7 #(
    parameter int N  = 4,
    parameter int AW = 9
) (
    input  logic                clk,
    input  logic [N-1:0]        we,            // table k written at waddr
    input  logic [AW-1:0]       waddr,
    input  logic [63:0]         wdata,         // (one data word for all tables, as each gpu3d_ram had)
    input  logic [AW-1:0]       raddr,
    output logic [N-1:0][63:0]  rdata
);
    localparam int NB = 7 * N;                 // 10-bit bytes: 6 N full ones, then the N top nibbles
    logic [10*NB-1:0] d, q;
    logic [NB-1:0]    be;
    always_comb begin
        d = '0; be = '0;
        for (int k = 0; k < N; k++) begin
            d[60*k +: 60] = wdata[59:0];
            d[60*N + 10*k +: 4] = wdata[63:60];
            be[6*k +: 6] = {6{we[k]}};
            be[6*N + k] = we[k];
        end
        for (int k = 0; k < N; k++) rdata[k] = {q[60*N + 10*k +: 4], q[60*k +: 60]};
    end
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (10 * NB),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (10 * NB),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .width_byteena_a                    (NB),
        .byte_size                          (10),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK0"),
        .rdcontrol_reg_b                    ("CLOCK0"),
        .address_aclr_b                     ("NONE"),
        .outdata_aclr_b                     ("NONE"),
        .read_during_write_mode_mixed_ports ("OLD_DATA"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk),
        .wren_a    (|we),
        .address_a (waddr),
        .data_a    (d),
        .byteena_a (be),
        .address_b (raddr),
        .q_b       (q)
    );
`else
    // a table per 10-bit byte: what the blocks hold, byte by byte (old data on a same-address read and write)
    logic [9:0] m [NB][0:(1<<AW)-1];
    always_ff @(posedge clk) begin
        for (int b = 0; b < NB; b++) begin
            if (be[b]) m[b][waddr] <= d[10*b +: 10];
            q[10*b +: 10] <= m[b][raddr];
        end
    end
`ifndef SYNTHESIS
    initial if (N % 2 != 0) $error("gpu3d_ram_w7: N even");
`endif
`endif
endmodule

// Fill a 64-bit cache beat and read one halfword on the same clock edge.
// Each of the eight sites writes four subwords and reads one pair of bits.
module gpu3d_ram_w64r16 #(
    parameter int AW = 10
) (
    input  logic clk, we,
    input  logic [AW-1:0] waddr,
    input  logic [63:0] wdata,
    input  logic [AW+1:0] raddr,
    output logic [15:0] rdata
);
    genvar lane;
    generate for (lane = 0; lane < 8; lane++) begin : g_lane
        wire [7:0] stripe = {wdata[48+2*lane +: 2], wdata[32+2*lane +: 2],
                             wdata[16+2*lane +: 2], wdata[2*lane +: 2]};
`ifdef ALTERA_RESERVED_QIS
        altsyncram #(
            .operation_mode("DUAL_PORT"), .ram_block_type("M10K"),
            .intended_device_family("Cyclone V"),
            .width_a(8), .widthad_a(AW), .numwords_a(1 << AW),
            .width_b(2), .widthad_b(AW + 2), .numwords_b(1 << (AW + 2)),
            .outdata_reg_b("UNREGISTERED"), .address_reg_b("CLOCK0"),
            .read_during_write_mode_mixed_ports("OLD_DATA"),
            .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
        ) u_ram (
            .clock0(clk), .address_a(waddr), .data_a(stripe), .wren_a(we),
            .address_b(raddr), .q_b(rdata[2*lane +: 2])
        );
`else
        logic [3:0][1:0] mem [0:(1 << AW)-1];
        always_ff @(posedge clk) begin
            if (we) mem[waddr] <= stripe;
            rdata[2*lane +: 2] <= mem[raddr[AW+1:2]][raddr[1:0]];
        end
`endif
    end endgenerate
endmodule

// The texture cache writes a whole line in order to one way. Keep each
// beat's low 60 bits in its original row. Store the four high nibbles
// in one line word when the final beat arrives. Cache lookups already
// mask the way being filled, and both data memories take the same read edge.
// The high words use OLD_DATA for a read and write at the same address,
// so the other way remains readable during the write.
module gpu3d_ram_w6line #(
    parameter int N = 2,
    parameter int AW = 10,
    parameter bit HALF_READ = 0,
    // FIN: a line's beats may arrive in any order (a block read from its needed beat, nds_g3d_cache2 CWF): the high
    // nibbles of all four are held and written at fin, the line's last beat, each in its own place. Without it the
    // line ends at its beat 3 (in order)
    parameter bit FIN = 0,
    // HB (N 1, HALF_READ): a line is two beats (nds_g3d_cache2 HB), two lines to a high word: each has its own lanes
    // (the second way's, unused at N 1), written at its second beat
    parameter bit HB = 0
) (
    input  logic clk,
    input  logic fin,
    input  logic [N-1:0] we,
    input  logic [AW-1:0] waddr,
    input  logic [63:0] wdata,
    input  logic [AW-1:0] raddr,
    input  logic rhalf,
    output logic [N-1:0][(HALF_READ ? 32 : 64)-1:0] rdata
);
    localparam int SW = AW - 2;
    localparam int GROUPS = (N + 1) / 2;
    logic [1:0] read_beat;
    logic [3:0][3:0] high_hold;     // the beats' high nibbles held until the line's last (without FIN: beats 0-2)
    logic [GROUPS-1:0][3:0][9:0] high_q;
    logic [GROUPS-1:0][1:0][9:0] high_half_q;
    wire final_beat = FIN ? fin : HB ? waddr[0] : waddr[1:0] == 2'd3;
    wire [3:0] high_bits = HALF_READ ? {wdata[63], wdata[47], wdata[31], wdata[15]} : wdata[63:60];
    // the line's four nibbles at its last beat: that beat's own, the others held (without FIN the last is beat 3)
    logic [3:0][3:0] hb;
`ifdef G3D_W6FIN_MUT
    always_comb for (int k = 0; k < 4; k++) hb[k] = (k == 3) ? high_bits : high_hold[k];   // (mutant: the last beat taken as beat 3)
`else
    always_comb for (int k = 0; k < 4; k++) hb[k] = (waddr[1:0] == 2'(k)) ? high_bits : high_hold[k];
`endif
    wire [3:0][9:0] high_d = {2{2'b00, hb[3], hb[2], 2'b00, hb[1], hb[0]}};
    always_ff @(posedge clk) begin
        read_beat <= raddr[1:0];
        if ((|we) && (FIN || !final_beat)) high_hold[waddr[1:0]] <= high_bits;
    end

    genvar way, group, pair, lane;
`ifndef ALTERA_RESERVED_QIS
    initial if (HB && !(N == 1 && HALF_READ && !FIN)) $error("gpu3d_ram_w6line: HB needs N 1, HALF_READ, no FIN");
`endif
    generate for (way = 0; way < N; way = way + 1) begin : g_words
        wire [15:0] high_line = {high_q[way / 2][2 * (way % 2) + 1][7:0],
                                 high_q[way / 2][2 * (way % 2)][7:0]};
        if (HALF_READ) begin : g_half
            // Port B selects one halfword from each pair, with the same
            // six M10Ks and read edge as the full-width low plane.
            for (pair = 0; pair < 2; pair++) begin : g_pair
                for (lane = 0; lane < 3; lane++) begin : g_lane
                    wire [9:0] low_pair = {wdata[32*pair+16+5*lane +: 5], wdata[32*pair+5*lane +: 5]};
`ifdef G3D_TC_HALF_MUT
                    wire [AW:0] low_addr = {raddr, !rhalf};
`else
                    wire [AW:0] low_addr = {raddr, rhalf};
`endif
`ifdef ALTERA_RESERVED_QIS
                    altsyncram #(
                        .operation_mode("DUAL_PORT"),
                        .ram_block_type("M10K"),
                        .intended_device_family("Cyclone V"),
                        .width_a(10), .widthad_a(AW), .numwords_a(1 << AW),
                        .width_b(5), .widthad_b(AW + 1), .numwords_b(1 << (AW + 1)),
                        .outdata_reg_b("UNREGISTERED"), .address_reg_b("CLOCK0"),
                        .read_during_write_mode_mixed_ports("OLD_DATA"),
                        .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
                    ) u_low (
                        .clock0(clk), .wren_a(we[way]), .address_a(waddr), .data_a(low_pair),
                        .address_b(low_addr), .q_b(rdata[way][16*pair+5*lane +: 5])
                    );
`else
                    logic [1:0][4:0] mem [0:(1 << AW)-1];
                    always_ff @(posedge clk) begin
                        if (we[way]) mem[waddr] <= low_pair;
                        rdata[way][16*pair+5*lane +: 5] <= mem[low_addr[AW:1]][low_addr[0]];
                    end
`endif
                end
                wire [7:0] high_byte = high_half_q[way / 2][HB ? read_beat[1] : 1'(way % 2)][7:0];
                assign rdata[way][16*pair+15] = high_byte[{read_beat,1'(pair)}];
            end
        end else begin : g_word
            gpu3d_ram #(.W(60), .AW(AW)) u_low (
                .clk, .we(we[way]), .waddr, .wdata(wdata[59:0]), .raddr, .rdata(rdata[way][59:0]));
            assign rdata[way][63:60] = high_line[{read_beat,2'b00} +: 4];
        end
    end endgenerate
    generate for (group = 0; group < GROUPS; group = group + 1) begin : g_high
        wire we0 = we[2 * group] && final_beat;
        wire we1;
        if (2 * group + 1 < N) begin : g_pair
            assign we1 = we[2 * group + 1] && final_beat;
        end else begin : g_one
            assign we1 = 1'b0;
        end
        if (HALF_READ) begin : g_half
            // One 10-bit lane per way and in-pair halfword. The read port
            // takes both ways' lanes for just the selected halfword.
            wire [15:0] line_bits = hb;
            wire [1:0][7:0] bytes;
            for (lane = 0; lane < 8; lane++) begin : g_bits
                assign bytes[0][lane] = line_bits[2*lane];
                assign bytes[1][lane] = line_bits[2*lane+1];
            end
            wire [3:0][9:0] payload = {{2{2'b00, bytes[1]}}, {2{2'b00, bytes[0]}}};
`ifdef G3D_W6HB_MUT
            wire [3:0] enables = {2{we1, we0}};                                                   // (mutant: both lines in one lane)
`else
            wire [3:0] enables = HB ? {2{we0 && waddr[1], we0 && !waddr[1]}} : {2{we1, we0}};
`endif
`ifdef G3D_TC_HIGH_MUT
            wire [SW:0] half_addr = {raddr[AW-1:2], !rhalf};
`else
            wire [SW:0] half_addr = {raddr[AW-1:2], rhalf};
`endif
`ifdef ALTERA_RESERVED_QIS
            altsyncram #(
                .operation_mode("DUAL_PORT"),
                .ram_block_type("M10K"),
                .intended_device_family("Cyclone V"),
                .width_a(40), .widthad_a(SW), .numwords_a(1 << SW),
                .width_b(20), .widthad_b(SW + 1), .numwords_b(1 << (SW + 1)),
                .width_byteena_a(4), .byte_size(10),
                .outdata_reg_b("UNREGISTERED"), .address_reg_b("CLOCK0"),
                .read_during_write_mode_mixed_ports("OLD_DATA"),
                .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
            ) u_high (
                .clock0(clk), .wren_a(|enables), .byteena_a(enables),
                .address_a(waddr[AW-1:2]), .data_a(payload),
                .address_b(half_addr), .q_b(high_half_q[group])
            );
`else
            logic [3:0][9:0] mem [0:(1 << SW)-1];
            initial for (int i = 0; i < (1 << SW); i++) mem[i] = '0;
            always_ff @(posedge clk) begin
                for (int i = 0; i < 4; i++)
                    if (enables[i]) mem[waddr[AW-1:2]][i] <= payload[i];
                high_half_q[group] <= half_addr[0] ? mem[half_addr[SW:1]][3:2] : mem[half_addr[SW:1]][1:0];
            end
`endif
        end else begin : g_word
            gpu3d_ram_be4 #(.W(10), .AW(SW)) u_high (
                .clk, .we({we1,we1,we0,we0}), .waddr(waddr[AW-1:2]), .wdata(high_d),
                .raddr(raddr[AW-1:2]), .rdata(high_q[group]));
        end
    end endgenerate
endmodule

// True dual-port RAM on two clocks (a double-pumped block, docs/phase2-integration.md
// "Double-pumped RAMs"): port A only reads, on clk_a; port B reads or writes, on clk_b
// (2 x clk_a, phase 0, in its users). Registered reads, unregistered outputs; power-up 0.
// Mixed-port read-during-write is undefined across two clocks (DONT_CARE): the users
// never write on B at an edge where A reads, which the simulation checks. Synthesis
// instantiates altsyncram (true dual-port inference is unreliable: gpu3d_tdp).
module gpu3d_tdp2c #(
    parameter int W  = 8,
    parameter int AW = 8
) (
    input  logic          clk_a,
    input  logic [AW-1:0] a_addr,
    output logic [W-1:0]  a_q,
    input  logic          clk_b,
    input  logic [AW-1:0] b_addr,
    input  logic          b_we,
    input  logic [W-1:0]  b_d,
    output logic [W-1:0]  b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("BIDIR_DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (W),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (W),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .outdata_reg_a                      ("UNREGISTERED"),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK1"),
        .indata_reg_b                       ("CLOCK1"),
        .wrcontrol_wraddress_reg_b          ("CLOCK1"),
        .read_during_write_mode_port_a      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_port_b      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_mixed_ports ("DONT_CARE"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk_a),
        .clock1    (clk_b),
        .address_a (a_addr),
        .data_a    ({W{1'b0}}),
        .wren_a    (1'b0),
        .q_a       (a_q),
        .address_b (b_addr),
        .data_b    (b_d),
        .wren_b    (b_we),
        .q_b       (b_q)
    );
`else
    logic [W-1:0] mem [0:(1<<AW)-1];
    initial for (int i = 0; i < (1 << AW); i++) mem[i] = '0;
    always_ff @(posedge clk_a) a_q <= mem[a_addr];
    always_ff @(posedge clk_b) begin
        if (b_we) begin mem[b_addr] <= b_d; b_q <= b_d; end
        else b_q <= mem[b_addr];
    end
`ifndef SYNTHESIS
    // synthesis translate_off
    // a B write at an A read's edge: undefined in the block
    realtime wt = -1.0;
    always @(posedge clk_b) if (b_we) wt = $realtime;
    always @(posedge clk_a) #0 if (wt == $realtime) $error("gpu3d_tdp2c: a port-B write at a port-A read's edge");
    // synthesis translate_on
`endif
`endif
endmodule

// The two-way texture tag RAM keeps both way lanes at the same address.
// Port A reads the head. Port B alternates scanner reads and lane writes.
module gpu3d_tdp2c_be2 #(
    parameter int AW = 8
) (
    input  logic          clk_a,
    input  logic [AW-1:0] a_addr,
    output logic [19:0]   a_q,
    input  logic          clk_b,
    input  logic [AW-1:0] b_addr,
    input  logic          b_we,
    input  logic [1:0]    b_be,
    input  logic [19:0]   b_d,
    output logic [19:0]   b_q
);
`ifdef ALTERA_RESERVED_QIS
    altsyncram #(
        .operation_mode                     ("BIDIR_DUAL_PORT"),
        .ram_block_type                     ("M10K"),
        .intended_device_family             ("Cyclone V"),
        .width_a                            (20),
        .widthad_a                          (AW),
        .numwords_a                         (1 << AW),
        .width_b                            (20),
        .widthad_b                          (AW),
        .numwords_b                         (1 << AW),
        .outdata_reg_a                      ("UNREGISTERED"),
        .outdata_reg_b                      ("UNREGISTERED"),
        .address_reg_b                      ("CLOCK1"),
        .indata_reg_b                       ("CLOCK1"),
        .wrcontrol_wraddress_reg_b          ("CLOCK1"),
        .width_byteena_b                    (2),
        .byte_size                          (10),
        .byteena_reg_b                      ("CLOCK1"),
        .read_during_write_mode_port_a      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_port_b      ("NEW_DATA_NO_NBE_READ"),
        .read_during_write_mode_mixed_ports ("DONT_CARE"),
        .power_up_uninitialized             ("FALSE"),
        .lpm_type                           ("altsyncram")
    ) u_ram (
        .clock0    (clk_a),
        .clock1    (clk_b),
        .address_a (a_addr),
        .data_a    (20'd0),
        .wren_a    (1'b0),
        .q_a       (a_q),
        .address_b (b_addr),
        .data_b    (b_d),
        .byteena_b (b_be),
        .wren_b    (b_we),
        .q_b       (b_q)
    );
`else
    logic [19:0] mem [0:(1 << AW)-1];
    initial for (int i = 0; i < (1 << AW); i++) mem[i] = '0;
    always_ff @(posedge clk_a) a_q <= mem[a_addr];
    always_ff @(posedge clk_b)
        for (int lane = 0; lane < 2; lane++) begin
            if (b_we && b_be[lane]) begin
                mem[b_addr][10*lane +: 10] <= b_d[10*lane +: 10];
                b_q[10*lane +: 10] <= b_d[10*lane +: 10];
            end else b_q[10*lane +: 10] <= mem[b_addr][10*lane +: 10];
        end
`ifndef SYNTHESIS
    realtime wt = -1.0;
    always @(posedge clk_b) if (b_we) wt = $realtime;
    always @(posedge clk_a) #0 if (wt == $realtime) $error("gpu3d_tdp2c_be2: port B must write on the intervening edge");
`endif
`endif
endmodule

// A multiply-accumulate in one DSP block (gpu3d_gxeng's vector lanes, docs/gx-area-map.md a1x): a and b are taken
// into the block's input registers every clock; while en, q (the block's output register) becomes ld ? 2^63 + a_r * b_r :
// q + a_r * b_r, modulo 2^WR (the preload constant: none of it in WR < 64 bits). Quartus infers this pattern only for some widths (nds-fit #2300: one lane half of
// two), so synthesis instantiates altera_mult_add; the simulation model below is checked against Intel's model
// (sim/gpu3d/a123_eq/lmac_vendor.py).
module gpu3d_lmac #(
    parameter int WA = 17,
    parameter int WB = 16,
    parameter int WR = 44
) (
    input  logic                 clk,
    input  logic signed [WA-1:0] a,
    input  logic signed [WB-1:0] b,
    input  logic                 en,
    input  logic                 ld,
    output logic [WR-1:0]        q
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r;
    assign q = r[WR-1:0];
    altera_mult_add #(
        .selected_device_family("Cyclone V"),
        .dedicated_multiplier_circuitry("YES"),
        .number_of_multipliers(1), .width_a(WA), .width_b(WB), .width_result(64),
        .representation_a("SIGNED"), .representation_b("SIGNED"),
        .input_register_a0("CLOCK0"), .input_register_b0("CLOCK0"),
        .multiplier_register0("UNREGISTERED"),
        .output_register("CLOCK1"),
        .accumulator("YES"), .accum_direction("ADD"),
        // sload_accum high accumulates, low loads the preload constant 2^loadconst_value plus the product (Intel's
        // model; default 2^0 = 1): the 64-bit result's bit 63, above the WR bits kept, so a load is the product alone
        .use_sload_accum_port("YES"), .loadconst_value(63)
    ) u_mac (
        .dataa(a), .datab(b), .result(r),
        .clock0(clk), .clock1(clk),
        .ena0(1'b1), .ena1(en),
        .aclr0(1'b0), .aclr1(1'b0), .aclr2(1'b0), .aclr3(1'b0),
        .sclr0(1'b0), .sclr1(1'b0), .sclr2(1'b0), .sclr3(1'b0),
        .accum_sload(1'b0), .sload_accum(!ld),
        .signa(1'b1), .signb(1'b1),
        .addnsub1(1'b1), .addnsub3(1'b1),
        .zero_loopback(1'b0), .zero_chainout(1'b0), .chainin(1'b0),
        .negate(1'b0), .rotate(1'b0), .shift_right(1'b0)
    );
`else
    logic signed [WA-1:0] a_r;
    logic signed [WB-1:0] b_r;
    always_ff @(posedge clk) begin
        a_r <= a; b_r <= b;
        // (a load adds the preload constant 2^63 as the block does: none of it in WR < 64 bits)
        if (en) q <= (ld ? WR'(64'h8000_0000_0000_0000) : q) + WR'(a_r * b_r);
    end
`endif
endmodule

// gpu3d_lmac for two unsigned words (gpu3d_gxeng M32: the low 27 bits of two 32-bit words, one 27x27 block with its
// accumulator): the same steps, a load and the 2^63 with it, modulo 2^WR (sim/gpu3d/a123_eq/lmac_vendor.py)
module gpu3d_lmacu #(
    parameter int WA = 27,
    parameter int WB = 27,
    parameter int WR = 44
) (
    input  logic          clk,
    input  logic [WA-1:0] a,
    input  logic [WB-1:0] b,
    input  logic          en,
    input  logic          ld,
    output logic [WR-1:0] q
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r;
    assign q = r[WR-1:0];
    altera_mult_add #(
        .selected_device_family("Cyclone V"),
        .dedicated_multiplier_circuitry("YES"),
        .number_of_multipliers(1), .width_a(WA), .width_b(WB), .width_result(64),
        .representation_a("UNSIGNED"), .representation_b("UNSIGNED"),
        .input_register_a0("CLOCK0"), .input_register_b0("CLOCK0"),
        .multiplier_register0("UNREGISTERED"),
        .output_register("CLOCK1"),
        .accumulator("YES"), .accum_direction("ADD"),
        .use_sload_accum_port("YES"), .loadconst_value(63)
    ) u_mac (
        .dataa(a), .datab(b), .result(r),
        .clock0(clk), .clock1(clk),
        .ena0(1'b1), .ena1(en),
        .aclr0(1'b0), .aclr1(1'b0), .aclr2(1'b0), .aclr3(1'b0),
        .sclr0(1'b0), .sclr1(1'b0), .sclr2(1'b0), .sclr3(1'b0),
        .accum_sload(1'b0), .sload_accum(!ld),
        .signa(1'b0), .signb(1'b0),
        .addnsub1(1'b1), .addnsub3(1'b1),
        .zero_loopback(1'b0), .zero_chainout(1'b0), .chainin(1'b0),
        .negate(1'b0), .rotate(1'b0), .shift_right(1'b0)
    );
`else
    logic [WA-1:0] a_r;
    logic [WB-1:0] b_r;
    wire  [63:0]   p = {{(64 - WA){1'b0}}, a_r} * {{(64 - WB){1'b0}}, b_r};
    always_ff @(posedge clk) begin
        a_r <= a; b_r <= b;
        if (en) q <= (ld ? WR'(64'h8000_0000_0000_0000) : q) + p[WR-1:0];
    end
`endif
endmodule

// Two products summed into one DSP block's accumulator (gxeng a4's middle partial sum): a0, b0, a1, b1 are taken into
// the block's input registers every clock; while en, q becomes (ld ? 0 : q) + a0_r b0_r + a1_r b1_r, modulo 2^WR.
// As gpu3d_lmac: altera_mult_add in synthesis (the preload constant at bit 63 of a 64-bit result, above the WR bits
// kept), the model below checked against Intel's (sim/gpu3d/a123_eq/lmac_vendor.py)
module gpu3d_lmac2 #(
    parameter int WA = 17,
    parameter int WB = 17,
    parameter int WR = 48
) (
    input  logic                 clk,
    input  logic signed [WA-1:0] a0,
    input  logic signed [WB-1:0] b0,
    input  logic signed [WA-1:0] a1,
    input  logic signed [WB-1:0] b1,
    input  logic                 en,
    input  logic                 ld,
    output logic [WR-1:0]        q
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r;
    assign q = r[WR-1:0];
    altera_mult_add #(
        .selected_device_family("Cyclone V"),
        .dedicated_multiplier_circuitry("YES"),
        .number_of_multipliers(2), .width_a(WA), .width_b(WB), .width_result(64),
        .representation_a("SIGNED"), .representation_b("SIGNED"),
        .input_register_a0("CLOCK0"), .input_register_b0("CLOCK0"),
        .input_register_a1("CLOCK0"), .input_register_b1("CLOCK0"),
        .multiplier_register0("UNREGISTERED"), .multiplier_register1("UNREGISTERED"),
        .output_register("CLOCK1"),
        .accumulator("YES"), .accum_direction("ADD"),
        .use_sload_accum_port("YES"), .loadconst_value(63)
    ) u_mac (
        .dataa({a1, a0}), .datab({b1, b0}), .result(r),
        .clock0(clk), .clock1(clk),
        .ena0(1'b1), .ena1(en),
        .aclr0(1'b0), .aclr1(1'b0), .aclr2(1'b0), .aclr3(1'b0),
        .sclr0(1'b0), .sclr1(1'b0), .sclr2(1'b0), .sclr3(1'b0),
        .accum_sload(1'b0), .sload_accum(!ld),
        .signa(1'b1), .signb(1'b1),
        .addnsub1(1'b1), .addnsub3(1'b1),
        .zero_loopback(1'b0), .zero_chainout(1'b0), .chainin(1'b0),
        .negate(1'b0), .rotate(1'b0), .shift_right(1'b0)
    );
`else
    logic signed [WA-1:0] a0_r, a1_r;
    logic signed [WB-1:0] b0_r, b1_r;
    always_ff @(posedge clk) begin
        a0_r <= a0; b0_r <= b0; a1_r <= a1; b1_r <= b1;
        if (en) q <= (ld ? WR'(64'h8000_0000_0000_0000) : q) + WR'(a0_r * b0_r) + WR'(a1_r * b1_r);
    end
`endif
endmodule

// One lane of the geometry engine's vector MAC on 32-bit words (gpu3d_gxeng M32), in two DSP blocks: v and w are taken every clock; while en,
// the lane's sum becomes (ld ? 0 : sum) + v_r w_r (signed), modulo 2^44: m + (x << 27). With v = vh 2^27 + vl and w = wh 2^27 + wl (vl, wl
// unsigned) the product is vl wl + (vh wl + vl wh) 2^27 + vh wh 2^54: m sums the first in a 27x27 block, x the second modulo 2^17
// (of wl and vl only the low 17 bits count there) as a sum of two 18x18 (sim/gpu3d/lane32_eq)
module gpu3d_lane32 (
    input  logic        clk,
    input  logic [31:0] v,
    input  logic [31:0] w,
    input  logic        en,
    input  logic        ld,
    output logic [43:0] m,
    output logic [16:0] x
);
`ifdef LANE32_WH_MUT
    wire [17:0] wh = {13'd0, w[31:27]};                                     // (mutant: w's high part unsigned)
`else
    wire [17:0] wh = {{13{w[31]}}, w[31:27]};
`endif
`ifdef LANE32_VH_MUT
    wire [17:0] vh = {13'd0, v[31:27]};                                     // (mutant: v's high part unsigned)
`else
    wire [17:0] vh = {{13{v[31]}}, v[31:27]};
`endif
    wire [16:0] xs;
    gpu3d_lmacu #(.WA(27), .WB(27), .WR(44)) u_m (.clk, .a(v[26:0]), .b(w[26:0]), .en, .ld, .q(m));
    gpu3d_lmac2 #(.WA(18), .WB(18), .WR(17)) u_x (.clk, .a0(vh), .b0({1'b0, w[16:0]}), .a1({1'b0, v[16:0]}), .b1(wh), .en, .ld, .q(xs));
`ifdef LANE32_XS_MUT
    assign x = {1'b0, xs[15:0]};                                            // (mutant: the second sum a bit short)
`else
    assign x = xs;
`endif
endmodule

// A 27 x 27 multiply-accumulate in one DSP block whose operands come one at a time (gpu3d_gxcull1): a is taken while ea, b while eb; while en, q
// becomes (ld ? 0 : q) + a_r b_r, or less a_r b_r with neg. 64 bits: a load brings no constant (sim/gpu3d/a123_eq/lmac_vendor.py)
module gpu3d_lmacn (
    input  logic               clk,
    input  logic signed [26:0] a, b,
    input  logic               ea, eb,
    input  logic               en, ld, neg,
    output logic        [63:0] q
);
`ifdef ALTERA_RESERVED_QIS
    cyclonev_mac #(
        .operation_mode("m27x27"),
        .ax_width(27), .ay_scan_in_width(27), .result_a_width(64),
        .signed_max("true"), .signed_may("true"),
        .ax_clock("0"), .ay_scan_in_clock("1"), .output_clock("2"),
        .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
    ) u_mac (
        .clk({3{clk}}), .ena({en, eb, ea}), .aclr(2'b00),
        .ax(a), .ay(b), .accumulate(!ld), .negate(neg), .loadconst(1'b0), .resulta(q)
    );
`else
    logic signed [26:0] a_r, b_r;
    wire  signed [63:0] p = a_r * b_r;
    always_ff @(posedge clk) begin
        if (ea) a_r <= a;
        if (eb) b_r <= b;
        if (en) q <= (ld ? 64'd0 : q) + (neg ? -p : p);
    end
`endif
endmodule

// d (32 bits, signed) times g (32 bits) from their halves, in two DSP blocks: the operands are taken while en, and a clock later the three parts of
// the product stand in the blocks' output registers, hh = dh gh and ll = dl gl from one block, x = dh gl + dl gh from the other (gpu3d_gxeng NALU)
module gpu3d_mul32 (
    input  logic        clk, en,
    input  logic [31:0] d, g,
    output logic [31:0] hh, ll,
    output logic [33:0] x
);
`ifdef ALTERA_RESERVED_QIS
    wire [63:0] r0, r2;
    wire [36:0] r1;
    wire [17:0] dh = {{2{d[31]}}, d[31:16]}, dl = {2'b00, d[15:0]}, gh = {2'b00, g[31:16]}, gl = {2'b00, g[15:0]};
    cyclonev_mac #(
        .operation_mode("m18x18_full"),
        .ax_width(18), .ay_scan_in_width(18), .result_a_width(64), .bx_width(18), .by_width(18), .result_b_width(37),
        .signed_max("true"), .signed_may("true"), .signed_mbx("true"), .signed_mby("true"),
        .ax_clock("0"), .ay_scan_in_clock("0"), .bx_clock("0"), .by_clock("0"), .output_clock("1")
    ) u_o (
        .clk({3{clk}}), .ena({2'b11, en}), .aclr(2'b00), .ax(dh), .ay(gh), .bx(dl), .by(gl), .resulta(r0), .resultb(r1)
    );
    cyclonev_mac #(
        .operation_mode("m18x18_sumof2"),
        .ax_width(18), .ay_scan_in_width(18), .bx_width(18), .by_width(18), .result_a_width(64),
        .signed_max("true"), .signed_may("true"), .signed_mbx("true"), .signed_mby("true"),
        .ax_clock("0"), .ay_scan_in_clock("0"), .bx_clock("0"), .by_clock("0"), .output_clock("1"),
        .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
    ) u_x (
        .clk({3{clk}}), .ena({2'b11, en}), .aclr(2'b00), .ax(dh), .ay(gl), .bx(dl), .by(gh), .accumulate(1'b0), .negate(1'b0), .loadconst(1'b0),
        .resulta(r2)
    );
    assign hh = r0[31:0];
    assign ll = r1[31:0];
    assign x  = r2[33:0];
`else
    logic signed [31:0] d_r;
    logic        [31:0] g_r;
    always_ff @(posedge clk) begin
        if (en) begin d_r <= d; g_r <= g; end
        hh <= 32'($signed(d_r[31:16]) * $signed({1'b0, g_r[31:16]}));
        ll <= d_r[15:0] * g_r[15:0];
        x  <= 34'($signed(d_r[31:16]) * $signed({1'b0, g_r[15:0]})) + 34'($signed({1'b0, d_r[15:0]}) * $signed({1'b0, g_r[31:16]}));
    end
`endif
endmodule

// The sum of four products of 32-bit words modulo 2^44, m + (x << 27) as gpu3d_lane32 splits it, down two chains of four DSP blocks
// (gpu3d_gxeng DSA): block k takes v[k] every clock and w while ew[k]; a clock later its product goes on top of the sum block k - 1 holds
// into its own output register, in blocks 0 to 2 every clock, in block 3 while en, and with ac on top of what block 3 holds as well
module gpu3d_lchain (
    input  logic             clk,
    input  logic [3:0][31:0] v,
    input  logic [31:0]      w,
    input  logic [3:0]       ew,
    input  logic             en, ac,
    output logic [43:0]      m,
    output logic [16:0]      x
);
`ifdef ALTERA_RESERVED_QIS
    wire [17:0] wh = {{13{w[31]}}, w[31:27]};
    wire [63:0] cm [4], cx [4], qm [4], qx [4];
    genvar k;
    generate for (k = 0; k < 4; k++) begin : g_k
        wire [17:0] vh = {{13{v[k][31]}}, v[k][31:27]};
        wire  [2:0] e  = {k != 3 || en, ew[k], 1'b1};
        if (k == 0) begin : g_f
            cyclonev_mac #(
                .operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27), .result_a_width(64),
                .signed_max("false"), .signed_may("false"),
                .ax_clock("0"), .ay_scan_in_clock("1"), .output_clock("2"),
                .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
            ) u_m (.clk({3{clk}}), .ena(e), .aclr(2'b00), .ax(v[k][26:0]), .ay(w[26:0]),
                   .accumulate(1'b0), .negate(1'b0), .loadconst(1'b0), .chainout(cm[k]), .resulta(qm[k]));
            cyclonev_mac #(
                .operation_mode("m18x18_sumof2"), .ax_width(18), .ay_scan_in_width(18), .bx_width(18), .by_width(18), .result_a_width(64),
                .signed_max("true"), .signed_may("true"), .signed_mbx("true"), .signed_mby("true"),
                .ax_clock("0"), .ay_scan_in_clock("1"), .bx_clock("0"), .by_clock("1"), .output_clock("2"),
                .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
            ) u_x (.clk({3{clk}}), .ena(e), .aclr(2'b00), .ax(vh), .ay({1'b0, w[16:0]}), .bx({1'b0, v[k][16:0]}), .by(wh),
                   .accumulate(1'b0), .negate(1'b0), .loadconst(1'b0), .chainout(cx[k]), .resulta(qx[k]));
        end else begin : g_c
            cyclonev_mac #(
                .operation_mode("m27x27"), .ax_width(27), .ay_scan_in_width(27), .result_a_width(64), .use_chainadder("true"),
                .signed_max("false"), .signed_may("false"),
                .ax_clock("0"), .ay_scan_in_clock("1"), .output_clock("2"),
                .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
            ) u_m (.clk({3{clk}}), .ena(e), .aclr(2'b00), .ax(v[k][26:0]), .ay(w[26:0]), .chainin(cm[k - 1]),
                   .accumulate(k == 3 && ac), .negate(1'b0), .loadconst(1'b0), .chainout(cm[k]), .resulta(qm[k]));
            cyclonev_mac #(
                .operation_mode("m18x18_sumof2"), .ax_width(18), .ay_scan_in_width(18), .bx_width(18), .by_width(18), .result_a_width(64), .use_chainadder("true"),
                .signed_max("true"), .signed_may("true"), .signed_mbx("true"), .signed_mby("true"),
                .ax_clock("0"), .ay_scan_in_clock("1"), .bx_clock("0"), .by_clock("1"), .output_clock("2"),
                .accumulate_clock("none"), .negate_clock("none"), .load_const_clock("none")
            ) u_x (.clk({3{clk}}), .ena(e), .aclr(2'b00), .ax(vh), .ay({1'b0, w[16:0]}), .bx({1'b0, v[k][16:0]}), .by(wh), .chainin(cx[k - 1]),
                   .accumulate(k == 3 && ac), .negate(1'b0), .loadconst(1'b0), .chainout(cx[k]), .resulta(qx[k]));
        end
    end endgenerate
    assign m = qm[3][43:0];
    assign x = qx[3][16:0];
`else
    logic [31:0] v_r [4], w_r [4];
    logic [43:0] sm [4];
    logic [16:0] sx [4];
    always_ff @(posedge clk)
        for (int k = 0; k < 4; k++) begin
            v_r[k] <= v[k];
            if (ew[k]) w_r[k] <= w;
            if (k != 3 || en) begin
                sm[k] <= {17'd0, v_r[k][26:0]} * {17'd0, w_r[k][26:0]} + (k == 0 ? 44'd0 : sm[(k + 3) % 4]) + (k == 3 && ac ? sm[3] : 44'd0);
                sx[k] <= {{12{v_r[k][31]}}, v_r[k][31:27]} * w_r[k][16:0] + v_r[k][16:0] * {{12{w_r[k][31]}}, w_r[k][31:27]}
                         + (k == 0 ? 17'd0 : sx[(k + 3) % 4]) + (k == 3 && ac ? sx[3] : 17'd0);
            end
        end
    assign m = sm[3];
    assign x = sx[3];
`endif
endmodule

// One copy of the GX register file. A and B read on the system edge.
// The buffered write uses B at the intervening edge, with B read disabled
// so qb keeps the previous read for the whole operand cycle.
module gpu3d_gxrf #(
    // W2 (gpu3d_gxeng RF_W2): a second write, through port A pumped as port B is: port A reads ra at the clk_sys-aligned
    // clk_2x edge and writes the second registered write (we2, wa2, wd2) at the middle one. The two writes are of
    // different words (gpu3d_gxeng: the front's vertex words on the second)
    parameter bit W2 = 1'b0,
    // A2 (W2): bits 20-31 take port A's address, write and read enable from a second select register of the same value (mid_a2.q) through logic of
    // their own: four RAM blocks on one select and three on the other
    parameter bit A2 = 1'b0,
    // PHN: clk_2x's registers take sys_phase from phase_n, a register on clk_2x's falling edge, a quarter of a clk period after it changed.
    // Without it they take it at the very edge at which it changes, and the wire has to make up for the distance between the two clock
    // trees (0.45 ns at the fast corners): #4327 missed that by 0.485 ns, #4497 by 0.070 ns, each its only hold miss. The same values at the same edges
    parameter bit PHN = 1'b1
) (
    input  logic        clk, clk_2x,
    input  logic [10:0] ra,
    input  logic [10:0] rb,        // (bit 10: gpu3d_gxeng CMX's pair copies alone)
    input  logic        we,
    input  logic [10:0] wa,
    input  logic [31:0] wd,
    input  logic        we2,
    input  logic [10:0] wa2,
    input  logic [31:0] wd2,
    output logic [31:0] qa, qb
);
    // These clocks also feed pumped caches. Keep the RF phase registers
    // distinct so its half-cycle constraints remain local to this table.
    (* preserve, dont_merge *) logic sys_phase = 1'b0;
    (* preserve, dont_merge *) logic phase_q = 1'b0;
    (* preserve, dont_merge *) logic phase_n = 1'b0;
    logic we_q = 1'b0;
    logic [10:0] wa_q;
    logic [31:0] wd_q;

    logic we2_q = 1'b0;
    logic [10:0] wa2_q;
    logic [31:0] wd2_q;
    always_ff @(posedge clk) begin
        sys_phase <= ~sys_phase;
        we_q <= we;
        wa_q <= wa;
        wd_q <= wd;
        if (W2) begin we2_q <= we2; wa2_q <= wa2; wd2_q <= wd2; end
    end
`ifdef GX_RF_PHN_MUT
    always_ff @(posedge clk_2x) phase_n <= sys_phase;    // (mutant: the rising edge, half a clk period more)
`else
    always_ff @(negedge clk_2x) phase_n <= sys_phase;
`endif
    wire phase_d = PHN ? phase_n : sys_phase;            // what clk_2x's registers take
    always_ff @(posedge clk_2x) phase_q <= phase_d;
    // W2: port A's select is a register of its own, mid as of this half (the middle-edge write half after a clk_sys
    // edge): at each clk_2x edge it takes the coming half's value, !mid as the edge finds it. Port B keeps mid; port A
    // on mid as well doubled phase_q's load onto both ports' address, enable and data selects (block fit #3734: clk_2x
    // -0.901 ns). After the first clk_sys edge mid_a equals mid
    (* preserve, dont_merge *) logic mid_a = 1'b0;
    always_ff @(posedge clk_2x) if (W2) mid_a <= phase_d == phase_q;

    wire mid = sys_phase != phase_q;
    wire [10:0] b_addr = mid ? wa_q : rb;
    wire b_write = mid && we_q;
`ifdef GX_RF_READ_MUT
    wire b_read = 1'b1;
`else
    wire b_read = !mid;
`endif
    // W2: port A as port B, the second write at the middle edge
    wire [10:0] a_addr = (W2 && mid_a) ? wa2_q : ra;
    wire a_write = W2 && mid_a && we2_q;
`ifdef GX_RF_W2_READ_MUT
    wire a_read = 1'b1;                                  // (mutant: port A reads during the second write)
`else
    wire a_read = !(W2 && mid_a);
`endif
    wire [10:0] a_addr2;
    wire        a_write2, a_read2;
    generate if (W2 && A2) begin : mid_a2                    // (the name: the constraints of build_ds.sh take u_rf|mid_a*)
        (* preserve, dont_merge *) logic q = 1'b0;
`ifdef GX_RF_A2_MUT
        wire q_n = 1'b0;                                     // (mutant: bits 20-31 miss the second write)
`else
        wire q_n = phase_d == phase_q;
`endif
        always_ff @(posedge clk_2x) q <= q_n;
        assign a_addr2 = q ? wa2_q : ra;
        assign a_write2 = q && we2_q;
        assign a_read2 = !q;
    end else begin : g_a2n
        assign a_addr2 = a_addr;
        assign a_write2 = a_write;
        assign a_read2 = a_read;
    end endgenerate
`ifdef ALTERA_RESERVED_QIS
    wire [34:0] a_result, b_result;
    wire [34:0] write_data = {3'd0, wd_q};
    wire [34:0] write_data2 = {3'd0, wd2_q};
    assign qa = a_result[31:0];
    assign qb = b_result[31:0];

    genvar lane;
    generate
        for (lane = 0; lane < 7; lane = lane + 1) begin : g_lane
            altsyncram #(
                .operation_mode("BIDIR_DUAL_PORT"),
                .ram_block_type("M10K"),
                .intended_device_family("Cyclone V"),
                .width_a(5), .widthad_a(11), .numwords_a(2048),
                .width_b(5), .widthad_b(11), .numwords_b(2048),
                .outdata_reg_a("UNREGISTERED"), .outdata_reg_b("UNREGISTERED"),
                .address_reg_b("CLOCK1"), .indata_reg_b("CLOCK1"),
                .wrcontrol_wraddress_reg_b("CLOCK1"),
                .read_during_write_mode_port_a("NEW_DATA_NO_NBE_READ"),
                .read_during_write_mode_port_b("NEW_DATA_NO_NBE_READ"),
                .read_during_write_mode_mixed_ports("DONT_CARE"),
                .power_up_uninitialized("FALSE"), .lpm_type("altsyncram")
            ) u_ram (
                .clock0(W2 ? clk_2x : clk), .clock1(clk_2x),
                .rden_a(lane < 4 ? a_read : a_read2), .rden_b(b_read),
                .address_a(lane < 4 ? a_addr : a_addr2), .data_a(W2 ? write_data2[5*lane +: 5] : 5'd0), .wren_a(lane < 4 ? a_write : a_write2),
                .q_a(a_result[5*lane +: 5]),
                .address_b(b_addr), .data_b(write_data[5*lane +: 5]),
                .wren_b(b_write), .q_b(b_result[5*lane +: 5])
            );
        end
    endgenerate
`else
    logic [31:0] mem [0:2047];
    initial for (int k = 0; k < 2048; k++) mem[k] = '0;
    // synthesis translate_off
    bit seen_sys = 1'b0;
    always_ff @(posedge clk) seen_sys <= 1'b1;
    // synthesis translate_on
    generate if (W2) begin : g_a2
        always_ff @(posedge clk_2x) begin
            if (a_write) mem[a_addr][19:0] <= wd2_q[19:0];
            if (a_write2) mem[a_addr2][31:20] <= wd2_q[31:20];
            if (b_write) mem[b_addr] <= wd_q;
            if (a_read) qa[19:0] <= a_write ? wd2_q[19:0] : mem[a_addr][19:0];
            if (a_read2) qa[31:20] <= a_write2 ? wd2_q[31:20] : mem[a_addr2][31:20];
            if (b_read) qb <= b_write ? wd_q : mem[b_addr];
            // synthesis translate_off
            if (a_write && b_write && a_addr == b_addr) $error("gpu3d_gxrf: both ports write %03x", a_addr);
            if (seen_sys && mid_a != mid) $error("gpu3d_gxrf: port A's select %0d, the phase's %0d", mid_a, mid);
            // synthesis translate_on
        end
    end else begin : g_a1
        always_ff @(posedge clk) qa <= mem[ra];
        always_ff @(posedge clk_2x) begin
            if (b_write) mem[b_addr] <= wd_q;
            if (b_read) qb <= b_write ? wd_q : mem[b_addr];
        end
    end endgenerate
`endif
endmodule
