// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module tb_sdram;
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
    wire [15:0] SDRAM_DQ;
    wire [12:0] SDRAM_A;
    wire [1:0] SDRAM_BA;
    wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE,
         SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK;
    wire tail_req=0, tail_we=0;
    wire [26:2] tail_addr=0;
    wire [31:0] tail_wdata=0; wire [31:0] tail_rdata;
    wire [3:0] tail_be=0;
    wire tail_ack,tail_rvalid;
    guardian_sdram dut (.*);
    wire #2 chip_clk = SDRAM_CLK;
    sdram_chip_model #(.CAS(3), .T_AC(6.0), .T_OH(2.5), .T_RET(2.0)) chip (
        .clk(chip_clk), .cke(SDRAM_CKE), .ncs(SDRAM_nCS), .nras(SDRAM_nRAS),
        .ncas(SDRAM_nCAS), .nwe(SDRAM_nWE), .a(SDRAM_A), .ba(SDRAM_BA),
        .dqm({SDRAM_DQMH,SDRAM_DQML}), .dq(SDRAM_DQ));

    // Scoreboard VM and ring bursts independently, including overlapped
    // requests. All addresses below are word addresses.
    reg [31:0] gold [0:2097151];
    reg [31:0] exp_vm [0:8191], exp_rg [0:4095];
    integer vi = 0, vo = 0, ri = 0, ro = 0, saves = 0, posted = 0, max_fill = 0;
    integer cycles = 0, start_stream, stream_cycles;
    always @(posedge clk_sys) begin
        cycles = cycles + 1;
        if (cycles > 200000) $fatal(1, "timeout, VM %d/%d ring %d/%d", vo,vi,ro,ri);
        if (vm_rvalid) begin
            if (vo == vi || vm_rdata !== exp_vm[vo])
                $fatal(1, "VM response %d: %h expected %h", vo, vm_rdata, exp_vm[vo]);
            vo = vo + 1;
        end
        if (rg_rvalid) begin
            if (ro == ri || rg_rdata !== exp_rg[ro])
                $fatal(1, "ring response %d: %h expected %h", ro, rg_rdata, exp_rg[ro]);
            ro = ro + 1;
        end
        if (rg_wack && cw_ack) $fatal(1, "double FIFO grant");
        if (rg_wack || cw_ack) posted = posted + 1;
        if (rg_wfill > max_fill) max_fill = rg_wfill;
        if (save_rvalid && vm_rvalid) $fatal(1, "misrouted save");
        if (!rst_sys && dut.remaining > 32) $fatal(1, "lost track of VM reads");
    end
    always @(posedge chip_clk)
        if (SDRAM_A[12:11] !== {SDRAM_DQMH, SDRAM_DQML})
            $fatal(1, "DQM routing");

    task automatic store(input integer a, input [31:0] d, input [3:0] mask);
        for (integer b = 0; b < 4; b++)
            if (mask[b]) gold[a][b*8+:8] = d[b*8+:8];
    endtask
    task automatic vm(input [18:0] a, input integer count, input [31:0] d, input [3:0] mask);
        vm_addr = a; vm_be = mask; vm_wdata = d; vm_blk = count > 1;
        vm_we = count == 0; vm_req = 1; vm_half = count == 4;
        vm_tex = vm_blk && a[3];
        do @(posedge clk_sys); while (vm_ack !== 1'b1);
        if (vm_we) store(a | (ss_page << 17), d, mask);
        for (integer k = 0; k < count; k++) begin
            exp_vm[vi] = gold[(a+k) | (ss_page << 17)]; vi++;
        end
        @(negedge clk_sys);
        vm_req = 0;
    endtask
    task automatic state_word(input [19:0] a, input we, input [31:0] d);
        vmss_req = 1; vmss_we = we; vmss_addr = a; vmss_wdata = d;
        do @(posedge clk_sys); while (!vmss_ack);
        @(negedge clk_sys);
        vmss_req = 0;
        if (we) store(21'h100000 + a,d,4'hf);
        else begin
            do @(posedge clk_sys); while (!vmss_rvalid);
            if (vmss_rdata !== gold[21'h100000 + a])
                $fatal(1,"state at %h got %h expected %h",a,vmss_rdata,gold[21'h100000 + a]);
            @(negedge clk_sys);
        end
    endtask
    task automatic save(input [17:0] a, input we, input [31:0] d, input [3:0] mask);
        save_addr = a; save_we = we; save_wdata = d; save_be = mask; save_req = 1;
        do @(posedge clk_sys); while (save_ack !== 1'b1);
        @(negedge clk_sys);
        save_req = 0;
        if (we) store(19'h40000 + a, d, mask);
        else begin
            do @(posedge clk_sys); while (save_rvalid !== 1'b1);
            if (save_rdata !== gold[19'h40000 + a])
                $fatal(1, "save %h: %h expected %h", a, save_rdata, gold[19'h40000+a]);
            saves++;
            @(negedge clk_sys);
        end
    endtask
    task automatic ring_write(input integer a, input integer count);
        for (integer k = 0; k < count; k++) begin
            rg_wreq = 1; rg_waddr = a+k; rg_wlast = k == count-1;
            rg_wdata = 32'h12300000 ^ rg_waddr;
            do @(posedge clk_sys); while (rg_wack !== 1'b1);
            store(a+k, rg_wdata, 4'hf);
            @(negedge clk_sys);
        end
        rg_wreq = 0; rg_wlast = 0;
    endtask
    task automatic ring_read(input integer a);
        rg_rreq = 1; rg_raddr = a;
        do @(posedge clk_sys); while (rg_rack !== 1'b1);
        for (integer k = 0; k < 8; k++) begin
            exp_rg[ri] = gold[a+k]; ri++;
        end
        @(negedge clk_sys);
        rg_rreq = 0;
    endtask
    task automatic capture(input integer a, input [31:0] d, input [1:0] he);
        cw_valid = 1; cw_cap = he == 3; cw_addr = a; cw_data = d; cw_he = he;
        do @(posedge clk_sys); while (cw_ack !== 1'b1);
        store(a | (ss_page << 17), d, {{2{he[1]}},{2{he[0]}}});
        @(negedge clk_sys);
        cw_valid = 0; cw_cap = 0;
    endtask

    initial begin
        repeat (8) @(negedge clk_mem);
        rst_mem = 0;
        wait (ready);
        @(negedge clk_sys);
        rst_sys = 0;
        // Load while the DS is held, then let the emulated cartridge
        // read the last downloaded word without an idle period.
        save(18'h3ffff, 1, 32'habcdef99, 4'hf);
        reset_ds = 0;
        vm(19'h7ffff, 1, 0, 0);
        // Save file <-> in-game save RAM, both directions, including
        // immediately following a posted write and every byte mask.
        for (integer i = 0; i < 16; i++) begin
            save(i, 1, 32'haabbccdd, 4'hf);
            vm(19'h40000+i, 0, 32'h11223344, i);
            save(i, 0, 0, 0);
            save(i, 1, 32'h55667788, ~i);
            vm(19'h40000+i, 1, 0, 0);
        end
        vm(19'h00000, 0, 32'h0badc0de, 4'hf);
        // Cover the first and last word of every page. Both normal VRAM
        // and posted writes must be visible on the linear transfer port.
        for (integer j=8; j<=15; j++) begin
            ss_page = j;
            vm(0,0,32'h10204080 ^ j,4'hf);
            capture('h1ffff,32'hbabebabe ^ j,3);
        end
        wait (rg_wdrained);
        @(negedge clk_sys);
        for (integer j=0; j<8; j++) begin
            ss_page = 8+j;
            state_word(j<<17,0,0);
            state_word((j<<17)+'h1ffff,0,0);
            state_word(j<<17,1,32'hf0000000 | j);
            state_word(j<<17,0,0);
            vm(0,1,0,0);
            // The independent cartridge save client must ignore ss_page.
            save(18'h3ffff,0,0,0);
        end
        ss_page=0;
        vm(0,1,0,0);
        wait (vi == vo);
        @(negedge clk_sys);

        // Write four banks, overflow one ring of the Gray FIFO counters
        // several times, and contend for chain ownership with captures.
        fork
            begin
                for (integer i = 0; i < 1024; i++) capture(i, 32'hd42c0000 + i, 3);
                for (integer i = 0; i < 1024; i++) capture(i, ~i, i[0] ? 1 : 2);
            end
            begin
                for (integer i = 0; i < 1024; i += 8) begin
                    if (i[3]) begin
                        ring_write(24'h080000+i, 4);
                        ring_write(24'h080004+i, 4);
                    end else ring_write(24'h080000+i, 8);
                end
            end
        join
        wait (rg_wdrained);
        @(negedge clk_sys);
        if (rg_wfill !== 0 || rg_wpcnt !== posted[8:0] || max_fill < 192)
            $fatal(1, "broken FIFO accounting %d %d/%d peak %d", rg_wfill, rg_wpcnt, posted, max_fill);

        // Simultaneous texture, 2D, ring and save traffic, four and
        // eight word requests pipelined across row/bank boundaries.
        fork
            begin
                for (integer i = 0; i < 1024; i += 8) begin
                    hurry2d = i[4];
                    if (i[5]) begin vm(i, 4, 0, 0); vm(i+4, 4, 0, 0); end
                    else vm(i, 8, 0, 0);
                end
                hurry2d = 0;
            end
            begin
                for (integer i = 0; i < 1024; i += 8) begin
                    rg_hurry = i[6];
                    ring_read(24'h080000+i);
                end
                rg_hurry = 0;
            end
            begin
                for (integer i = 0; i < 48; i++) save(i % 16, 0, 0, 0);
            end
            begin
                for (integer i = 0; i < 80; i++) state_word((i % 8) << 17,0,0);
            end
        join
        wait (vi == vo && ri == ro);
        @(negedge clk_sys);
        // A save unmounted while waiting for earlier VM reads must
        // relinquish its turn, even when no further saves are requested.
        vm(0, 8, 0, 0);
        save_req = 1; save_we = 0;
        repeat (2) @(negedge clk_sys);
        if (save_ack) $fatal(1, "save bypassed an unfinished read");
        save_req = 0;
        vm(8, 8, 0, 0);
        wait (vi == vo);
        @(negedge clk_sys);
        start_stream = cycles;
        for (integer i = 0; i < 1024; i += 8) vm(i, 8, 0, 0);
        wait (vi == vo);
        stream_cycles = cycles - start_stream;
        if (stream_cycles > 1650) $fatal(1, "VM stream too slow, %d cycles", stream_cycles);
        // Abort a ring block halfway through. A new non-3D title must
        // still be able to post captures even without any more ring data.
        @(negedge clk_sys);
        rg_wreq = 1; rg_waddr = 24'h080000; rg_wdata = 32'hcafef00d; rg_wlast = 0;
        do @(posedge clk_sys); while (rg_wack !== 1'b1);
        @(negedge clk_sys);
        rg_wreq = 0; reset_ds = 1;
        save(18'h3ffff, 0, 0, 0);
        reset_ds = 0;
        capture(8, 32'h12345678, 3);
        wait (rg_wdrained);
        @(negedge clk_sys);
        vm(8, 1, 0, 0);
        wait (vi == vo);
        repeat (50) @(negedge clk_sys);
        if (chip.errors || chip.refreshes < 5 || chip.warnings || dut.bus.ref_late)
            $fatal(1, "SDRAM command timing or refresh failure");
        $display("PASS SDRAM VM=%0d ring=%0d save=%0d posted=%0d peak=%0d refresh=%0d, 1024-word stream in %0d sys clocks",
                 vo, ro, saves, posted, max_fill, chip.refreshes, stream_cycles);
        $finish;
    end
endmodule
`default_nettype wire
