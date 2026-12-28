// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

// Pin-level integration of the cartridge mapper and both ranks on a
// 128 MiB module. This bench drives selected real addresses, skipping
// intervening ROM bytes. The loader's sequential counter is tested separately.
module tb_tail512;
    // Aligned PLL outputs at a 3:2 ratio. Fractional half-cycle rounded
    // alternately down and up, keeping the rising edges exact.
    reg clk_sys = 1, clk_mem = 1, rst_sys = 1, rst_mem = 1, reset_ds = 1;
    always #4.973 clk_mem = !clk_mem;
    always begin #7.459 clk_sys = 0; #7.460 clk_sys = 1; end

    wire ready;
    reg vm_req = 0, vm_we = 0, vm_blk = 0, vm_half = 0, vm_tex = 0, hurry2d = 0;
    reg [20:2] vm_addr = 0;
    reg [3:0] vm_be = 0;
    reg [31:0] vm_wdata = 0;
    wire vm_ack, vm_rvalid;
    wire [31:0] vm_rdata;
    reg cw_valid = 0, cw_cap = 0;
    reg [23:0] cw_addr = 0;
    reg [31:0] cw_data = 0;
    reg [1:0] cw_he = 0;
    wire cw_ack;
    reg rg_wreq = 0, rg_wlast = 0, rg_rreq = 0, rg_hurry = 0;
    reg [23:0] rg_waddr = 0, rg_raddr = 0;
    reg [31:0] rg_wdata = 0;
    wire rg_wack, rg_rack, rg_rvalid, rg_wdrained;
    wire [31:0] rg_rdata;
    wire [8:0] rg_wfill, rg_wpcnt;
    reg save_req = 0, save_we = 0;
    reg [19:2] save_addr = 0;
    reg [3:0] save_be = 0;
    reg [31:0] save_wdata = 0;
    wire save_ack, save_rvalid;
    wire [31:0] save_rdata;
    reg [3:0] ss_page = 0;
    reg vmss_req = 0, vmss_we = 0;
    reg [21:2] vmss_addr = 0;
    reg [31:0] vmss_wdata = 0;
    wire vmss_ack, vmss_rvalid;
    wire [31:0] vmss_rdata;
    // A missing chip reads as an erased bus (the hardest case for FF padding).
    tri1 [15:0] SDRAM_DQ;
    wire [12:0] SDRAM_A;
    wire [1:0] SDRAM_BA;
    wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE,
         SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK;
    wire tail_req, tail_we, tail_ack, tail_rvalid;
    wire [26:2] tail_addr;
    wire [31:0] tail_wdata, tail_rdata;
    wire [3:0] tail_be;
    guardian_sdram dut (.*);

    reg cart_download = 0, dl_valid = 0;
    reg [29:0] dl_addr = 0;
    reg [15:0] dl_data = 0;
    wire dl_ready, idle, ddr_dl_valid;
    wire [28:0] ddr_dl_addr;
    reg cr_req = 0;
    reg [31:4] cr_addr = 0;
    wire cr_ack, cr_rvalid, ddr_cr_req;
    wire [31:0] cr_rdata;
    wire [31:4] ddr_cr_addr;
    wire tail_fault;
    reg absent = 0, corrupt = 0, staging = 0;
    integer concurrent_acks = 0;
    wire [31:0] checked_data = tail_rdata ^ {31'd0, corrupt};
    guardian_cart_map mapper (.ddr_dl_ready(staging), .ddr_idle(1'b1),
        .ddr_cr_ack(1'b0), .ddr_cr_rvalid(1'b0), .ddr_cr_rdata(32'd0),
        .tail_rdata(checked_data), .*);

    wire #2 chip_clk = SDRAM_CLK;
    sdram_chip_model #(.FULL(1), .CAS(3), .T_RET(2.0), .NAME("rank0")) chip0 (
        .clk(chip_clk), .cke(SDRAM_CKE), .ncs(SDRAM_nCS), .nras(SDRAM_nRAS),
        .ncas(SDRAM_nCAS), .nwe(SDRAM_nWE), .a(SDRAM_A), .ba(SDRAM_BA),
        .dqm({SDRAM_DQMH, SDRAM_DQML}), .dq(SDRAM_DQ));
    sdram_chip_model #(.FULL(1), .CAS(3), .T_RET(2.0), .NAME("rank1")) chip1 (
        .clk(chip_clk), .cke(SDRAM_CKE), .ncs(!SDRAM_nCS || absent), .nras(SDRAM_nRAS),
        .ncas(SDRAM_nCAS), .nwe(SDRAM_nWE), .a(SDRAM_A), .ba(SDRAM_BA),
        .dqm({SDRAM_DQMH, SDRAM_DQML}), .dq(SDRAM_DQ));

    // With CAS=3 and a two-beat burst, DQM one and two clocks after
    // READ would mask the return. A12/A11 share those mask signals.
    reg [1:0] last_read = 0;
    always @(posedge chip_clk) begin
        if (last_read != 0 && (SDRAM_DQMH || SDRAM_DQML)) $fatal(1, "DQM during read");
        if (chip0.drive && chip1.drive) $fatal(1, "two SDRAM drivers");
        if (SDRAM_A[12:11] !== {SDRAM_DQMH, SDRAM_DQML}) $fatal(1, "DQM routing");
        last_read <= {last_read[0], {SDRAM_nRAS,SDRAM_nCAS,SDRAM_nWE} == 3'b101};
    end

    integer cycles = 0, overlap = 0, replies = 0, vm_words = 0;
    integer verify_words = 0, load_start, load_cycles, play_start, play_cycles;
    reg awaiting_line = 0;
    always @(posedge clk_sys) begin
        cycles <= cycles + 1;
        if (cycles > 150000) $fatal(1, "timeout at %h, verified %0d", dl_addr, verify_words);
        if (ddr_dl_valid != staging || ddr_cr_req) $fatal(1, "tail traffic leaked to DDR3");
        if (staging) begin
            if (!dl_ready || ddr_dl_addr!=29'h1c280000 || !tail_ack || !cr_ack || tail_we)
                $fatal(1,"Menu write interrupted an accepted SDRAM cartridge read");
            concurrent_acks++;
        end
        if (vm_rvalid && awaiting_line) overlap <= overlap + 1;
        if (tail_rvalid && reset_ds) verify_words <= verify_words + 1;
        if (cr_rvalid && reset_ds) $fatal(1, "reply escaped reset");
    end

    function automatic [15:0] tag(input [28:0] a);
        tag = 16'h1879 ^ a[15:0] ^ a[28:13];
    endfunction

    task automatic upload(input [28:0] a);
        for (integer j = 0; j < 8; j++) begin
            dl_addr = {1'b1, a} + j*2;
            dl_data = absent ? 16'hffff : tag(dl_addr[28:0]);
            dl_valid = 1;
            do @(posedge clk_sys); while (dl_ready !== 1'b1);
            @(negedge clk_sys);
            dl_valid = 0;
            @(negedge clk_sys);
        end
    endtask

    task automatic begin_upload;
        // A real cartridge starts with the DDR3 portion. Allow the new
        // download edge to clear the previous chip marker and fault before
        // jumping to the first SDRAM word.
        reset_ds = 1;
        cart_download = 1;
        repeat (4) @(negedge clk_sys);
        if (tail_fault !== 1'b0) $fatal(1, "stale fault on new cartridge");
    endtask

    task automatic finish_upload(input bit expect_fault);
        cart_download = 0;
        do @(negedge clk_sys); while (idle !== 1'b1);
        // This is the fault input to the DS reset and LED logic in GuardianDS.sv.
        repeat (6) begin
            @(negedge clk_sys);
            if (tail_fault !== expect_fault) $fatal(1, "fault %b expected %b", tail_fault, expect_fault);
        end
    endtask

    task automatic request_line(input [28:0] a);
        cr_addr = a[28:4];
        cr_req = 1;
        do @(posedge clk_sys); while (cr_ack !== 1'b1);
        @(negedge clk_sys);
        cr_req = 0;
    endtask

    task automatic check_line(input [28:0] a);
        request_line(a);
        awaiting_line = 1;
        for (integer j = 0; j < 4; j++) begin
            do @(posedge clk_sys); while (cr_rvalid !== 1'b1);
            if (cr_rdata !== {tag(a + j*4 + 2), tag(a + j*4)})
                $fatal(1, "wrong cart word at %h: %h", a + j*4, cr_rdata);
            replies++;
        end
        @(negedge clk_sys);
        awaiting_line = 0;
    endtask

    // The first 32 bytes of each low bank must survive writes to all
    // high rows, including the same physical row on the other rank.
    task automatic vram(input [1:0] bank, input bit writing);
        for (integer j = 0; j < (writing ? 8 : 1); j++) begin
            vm_addr = bank * 256 + j;
            vm_req = 1; vm_we = writing; vm_blk = !writing;
            vm_be = 4'hf; vm_wdata = 32'h12340000 + vm_addr;
            do @(posedge clk_sys); while (vm_ack !== 1'b1);
            @(negedge clk_sys);
            vm_req = 0;
        end
        if (!writing) begin
            for (integer j = 0; j < 8; j++) begin
                do @(posedge clk_sys); while (vm_rvalid !== 1'b1);
                if (vm_rdata !== 32'h12340000 + bank*256 + j)
                    $fatal(1, "VRAM alias at bank %d word %d: %h", bank, j, vm_rdata);
                vm_words++;
            end
            @(negedge clk_sys);
        end
    endtask

    localparam [28:0] CHIP0 = 29'h19000000, CHIP1 = 29'h1c000000;
    initial begin
        repeat (12) @(negedge clk_sys);
        rst_sys = 0; rst_mem = 0;
        wait (ready);
        repeat (20) @(negedge clk_sys);
        for (integer b = 0; b < 4; b++) vram(b, 1);

        // Keep all patterns live at once to catch a missing rank select,
        // row bit or column bit. A write followed by immediate verification
        // alone would not expose two addresses that alias one another.
        begin_upload();
        load_start = cycles;
        for (integer i = 400; i < 512; i += 8) begin
            upload(i << 20);
            upload(((i+8) << 20) - 16);
        end
        for (integer i = 4; i < 23; i++) begin
            upload(CHIP0 | (1 << i));
            upload(CHIP1 | (1 << i));
        end
        finish_upload(0);
        load_cycles = cycles - load_start;
        if (verify_words != (28 + 38 + 1)*4) $fatal(1, "missing readback or rank marker");

        reset_ds = 0;
        play_start = cycles;
        fork
            begin
                for (integer k = 0; k < 8; k++) begin
                    for (integer i = 400; i < 512; i += 8) begin
                        check_line(i << 20);
                        check_line(((i+8) << 20) - 16);
                    end
                    for (integer i = 4; i < 23; i++) begin
                        check_line(CHIP0 | (1 << i));
                        check_line(CHIP1 | (1 << i));
                    end
                end
            end
            begin
                for (integer i = 0; i < 512; i++) vram(i[1:0], 0);
            end
        join
        play_cycles = cycles - play_start;
        if (overlap < 512 || replies != 2112 || vm_words != 4096) $fatal(1, "missing mixed reads");
        // A menu file can now be selected during gameplay. Place its DDR
        // strobe precisely on the returning acknowledge from each rank.
        fork
            begin check_line(CHIP0); check_line(CHIP1); end
            begin
                repeat (2) begin
                    do @(negedge clk_sys); while (!tail_ack);
                    dl_addr=30'h10280000; dl_data=16'h5151;
                    staging=1; dl_valid=1;
                    @(negedge clk_sys);
                    staging=0; dl_valid=0;
                end
            end
        join
        if (concurrent_acks!=2) $fatal(1,"Missing simultaneous completions");
        $display("PASS menu DDR writes coincident with cartridge reads on both SDRAM ranks");
        if (!chip0.moded || !chip1.moded || chip0.refreshes < 10 ||
            chip0.refreshes - chip1.refreshes > 1 || chip1.refreshes - chip0.refreshes > 1)
            $fatal(1, "rank initialization or refresh");

        // An already accepted request must drain silently on a guest reset.
        request_line(CHIP1);
        reset_ds = 1;
        do @(negedge clk_sys); while (!idle);
        reset_ds = 0;
        check_line(CHIP0);

        // Corrupt readback, then simulate a missing second chip with a
        // fully erased line. Only the non-FF marker can detect that case.
        begin_upload();
        corrupt = 1;
        upload(CHIP0);
        finish_upload(1);
        corrupt = 0; absent = 1;
        begin_upload();
        upload(CHIP1);
        finish_upload(1);
        absent = 0;
        begin_upload();
        upload(CHIP1);
        finish_upload(0);
        reset_ds = 0;
        check_line(CHIP1);
        if (chip0.errors || chip1.errors || chip0.warnings || chip1.warnings || dut.bus.ref_late)
            $fatal(1, "SDRAM pin timing or refresh errors");
        $display("PASS tail512: 66 lines in %0d sys clocks, %0d cart + %0d VRAM words, %0d mixed clocks, %0d VRAM words during cart reads, %0d total clocks, reset drain, readback fault and missing rank detected",
                 load_cycles, replies, vm_words, play_cycles, overlap, cycles);
        $finish;
    end
endmodule
`default_nettype wire
