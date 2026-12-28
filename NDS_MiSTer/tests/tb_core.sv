// SPDX-License-Identifier: GPL-3.0-or-later
// Full DS and both memory interfaces. Defaults to a synthetic diagnostic.
// Optional test paths load FreeBIOS or a locally supplied image.
`timescale 1ns/1ps
`default_nettype none
module tb_core #(parameter bit DIRTY = 0);
    // Split odd periods to keep all clock ratios exact in picoseconds.
    reg clk_sys = 1, clk_2x = 1, clk_mem = 1;
    // Match GuardianSoul sim/pocket_ds/sim_prims_ds.sv. On silicon
    // the tag RAM starts 1.55 ns early, but its new data arrives AFTER
    // the next system edge. In zero-delay RTL the two edges must coincide
    // so that the consumer still samples the previous word on that edge.
    wire clk_sys_e = clk_sys;
    always begin #7.459 clk_sys=0; #7.460 clk_sys=1; end
    always begin
        #3.730 clk_2x=0; #3.729 clk_2x=1;
        #3.730 clk_2x=0; #3.730 clk_2x=1;
    end
    always #4.973 clk_mem = !clk_mem;

    reg rst_sys = 1, rst_mem = 1, reset_ds = 1;
    reg test_lid = 0;
    bit check_sleep;
    initial check_sleep = $test$plusargs("sleep");
    reg dl_valid = 0;
    reg [29:0] dl_addr;
    wire tail_fault;
    reg [15:0] dl_data;
    wire dl_ready, idle, ready, running, pwr_off, stat_late, sv_wr;
    wire [31:0] snd_late;
    wire [15:0] snd_wait_max;
    wire audio_valid;
    wire [2:0] save_type;
    wire [15:0] audio_l, audio_r;
    wire px_valid, px_eng, disp_swap, line_start;
    wire [7:0] px_x, px_line;
    wire [8:0] vcount;
    wire [17:0] px_rgb;
    wire save_ack, save_rvalid;
    wire [31:0] save_rdata;

    wire [15:0] SDRAM_DQ;
    wire [12:0] SDRAM_A;
    wire [1:0] SDRAM_BA;
    wire SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE,
         SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK;

    reg DDRAM_BUSY = 0, DDRAM_DOUT_READY = 0;
    reg [63:0] DDRAM_DOUT;
    wire [63:0] DDRAM_DIN;
    wire [28:0] DDRAM_ADDR;
    wire [7:0] DDRAM_BE, DDRAM_BURSTCNT;
    wire DDRAM_CLK, DDRAM_RD, DDRAM_WE;

 `ifdef MISTER_TEST
    `define TEST_DS board.console
    `include "tests/mister_host.svh"
 `else
    `define TEST_DS dut
    reg request_save=0,request_load=0,forget_local_slot=0;
    wire snapshot=$test$plusargs("check_state");
    reg [2:0] resolution = 0;
    wire aa_enable = !$test$plusargs("noaa");
    initial begin
        integer level;
        if ($value$plusargs("resolution=%d",level)) begin
            if (level < 0 || level > 4) $fatal(1, "Expected +resolution=0..4");
            resolution = level[2:0];
        end
    end
 `ifdef GAME_TEST
    integer rom_bytes;
    reg [11:0] player = 0;
 `else
    wire [31:0] rom_bytes = 4096;
    wire [11:0] player = 0;
 `endif
    guardian_core #(.MEM_DIRTY(DIRTY)) dut (
        .rom_size(rom_bytes), .fw_half(1'b1), .save_info(8'd0), .sv_loaded(21'd0),
        .fb_req(1'b0), .fb_we(1'b0), .fb_addr(19'd0), .fb_wdata(64'd0),
        .fb_ack(), .fb_rvalid(), .fb_rdata(), .busy(1'b0), .cart_download(forget_local_slot),
        .state_save(request_save), .state_load(request_load), .state_program(snapshot), .osd_open(1'b0),
        .ps2_key(11'd0), .state_policy(2'd0), .scene_3d(), .state_busy(), .state_fault(),
        .mic(1'b0), .fw_boot(1'b0), .pen(1'b0), .pen_x(8'd0), .pen_y(8'd0), .keys(player), .lid(test_lid), .rtc(65'd0),
        .save_req(1'b0), .save_we(1'b0), .cart_loaded($test$plusargs("nand_test")), .slot_ready(), .slot_fault(), .nand_kind(),
        .ds_calendar(48'h000101000000), .weekday_delta(3'b0), .rtc_fields(), .rtc_edit(), .rtc_weekday(),
        .fw_put(), .fw_pos(), .fw_byte(), .profile_word(32'b0), .profile_active(1'b0), .nand_changed_addr(), .save_addr(22'd0), .save_be(4'd0), .save_wdata(32'd0),
        .*);
 `endif
    wire #2 chip_clk = SDRAM_CLK;
    sdram_chip_model #(.CAS(3), .T_AC(6.0), .T_OH(2.5), .T_RET(2.0)) chip (
        .clk(chip_clk), .cke(SDRAM_CKE), .ncs(SDRAM_nCS), .nras(SDRAM_nRAS),
        .ncas(SDRAM_nCAS), .nwe(SDRAM_nWE), .a(SDRAM_A), .ba(SDRAM_BA),
        .dqm({SDRAM_DQMH,SDRAM_DQML}), .dq(SDRAM_DQ));

    // Model the 64-bit Avalon interface with ordered burst returns, variable
    // stalls and byte enables. Reject accesses outside the declared images.
 `ifdef GAME_TEST
    reg [63:0] ram [0:'h34fffff];
 `else
    reg [63:0] ram [0:2097151];
 `endif
    function automatic int index64(input [31:0] b);
 `ifdef GAME_TEST
        if (b >= 'h26000000 && b < 'h26401000) return 'h3400000 + int'(b[22:3]);
        // Pack the three physical DDR3 cartridge regions contiguously in
        // the simulation array. Reserve an independent region for snapshots.
        if (b >= 'h28000000 && b < 'h40000000) return 'h200000 + int'((b-'h28000000)>>3);
        if (b >= 'h24800000 && b < 'h25000000) return 'h3200000 + int'(b[22:3]);
        if (b >= 'h27800000 && b < 'h28000000) return 'h3300000 + int'(b[22:3]);
 `else
        if (b >= 'h28000000 && b < 'h28001000) return 'h70000 + int'(b[11:3]);
 `endif
        if (b >= 'h24000000 && b < 'h24001000 ||
            b >= 'h24100000 && b < 'h24104000 ||
            b >= 'h24200000 && b < 'h24220000 ||
            b >= 'h24080000 && b < 'h24081000 ||
            b >= 'h24180000 && b < 'h24184000 ||
            b >= 'h24280000 && b < 'h242c0000) return int'(b[21:3]);
        if (b >= 'h25800000 && b < 'h25840000) return 'h60000 + int'(b[17:3]);
        if (b >= 'h24400000 && b < 'h24800000) return 'h80000 + int'(b[21:3]);
        if (b >= 'h25000000 && b < 'h25800000) return 'h100000 + int'(b[22:3]);
        $fatal(1, "Out-of-bounds DDR read/write %08x", b);
        return 0;
    endfunction
    integer clk_count = 0, head = 0, tail = 0, beat = 0;
    bit slow_ddr;
    initial slow_ddr = $test$plusargs("slow_ddr");
    integer read_addr [0:7], read_len [0:7], due [0:7];
    wire [31:0] phys = {DDRAM_ADDR,3'b000};
    always @(posedge clk_sys) begin
        clk_count = clk_count+1;
        if (!DDRAM_BUSY && DDRAM_RD) begin
            if (tail-head >= 4 || DDRAM_WE || DDRAM_BE != 8'hff || DDRAM_BURSTCNT == 0)
                $fatal(1, "Invalid Avalon request");
            read_addr[tail%8] = phys;
            read_len[tail%8] = int'(DDRAM_BURSTCNT);
            due[tail%8] = clk_count + (slow_ddr ? 20 + clk_count % 11 : 7);
            tail = tail+1;
        end
        if (!DDRAM_BUSY && DDRAM_WE) begin
            if (DDRAM_BURSTCNT != 1 || DDRAM_BE == 0) $fatal(1, "Bad Avalon write");
            for (integer i=0; i<8; i=i+1)
                if (DDRAM_BE[i]) ram[index64(phys)][8*i+:8] = DDRAM_DIN[8*i+:8];
        end
    end
    always @(negedge clk_sys) begin
        DDRAM_BUSY = clk_count%13 < (slow_ddr ? 5 : 2);
        DDRAM_DOUT_READY = 0;
        if (head < tail && clk_count >= due[head%8] && clk_count%17 != 0) begin
            DDRAM_DOUT_READY = 1;
            DDRAM_DOUT = ram[index64(read_addr[head%8]+beat*8)];
            beat = beat+1;
            if (beat == read_len[head%8]) begin
                beat = 0;
                head = head+1;
            end
        end
    end

 `ifdef GAME_TEST
    `include "tests/game.svh"
 `else
    // A minimal .nds image. ARM9 sets different backdrop colors on each
    // engine. Both CPUs poll VCOUNT and write their own ID + current line
    // to IPCSYNC once per line. The checker observes the fabric's actual
    // store stream, so fetching the entry points alone cannot pass.
    bit draw_quad, workload, check_grid, check_aa;
    initial begin
        workload = $test$plusargs("workload");
        check_grid = $test$plusargs("resolution=");
        check_aa = $test$plusargs("probeaa");
        draw_quad = $test$plusargs("geometry") || workload || check_grid || check_aa;
    end
    // Extra ARM9 test program. Its table of {register, data} pairs submits
    // one opaque blue quad through the geometry FIFO using identity matrices.
    function automatic [63:0] gx_pair(input int n);
        case (n)
            0: return {32'h000, 32'h00010108}; // 3D on BG0
            1: return check_aa ? {32'h060, 32'h00000010} : {32'h350, 32'h00000000};
            2: return {32'h354, 32'h00007fff}; // depth
            3: return {32'h440, 32'd0};        // projection
            4: return {32'h454, 32'd0};        // identity
            5: return {32'h440, 32'd2};        // position and vector
            6: return {32'h454, 32'd0};
            7: return {32'h580, 32'hbfff0000}; // viewport
            8: return {32'h4a4, 32'h001f00c0}; // both faces, opaque
            9: return {32'h4a8, 32'd0};        // untextured
           10: return {32'h480, 32'h00007c00}; // blue
           11: return {32'h500, 32'd1};        // begin quad
           // A left/top corner at (65,57) exposes both axes of the 3D grid.
           12: return {32'h48c, check_grid ? 32'h0680f820 : 32'h0800f800};
           14: return {32'h48c, check_grid ? 32'hf800f820 : 32'hf800f800};
           16: return {32'h48c, 32'hf8000800};
           18: return {32'h48c, check_grid ? 32'h06800800 : 32'h08000800};
           13,15,17,19: return {32'h48c, 32'd0}; // z = 0
           20: return {32'h504, 32'd0};        // end
           21: return {32'h540, 32'd0};        // swap
           default: return 0;
        endcase
    endfunction
    function automatic [31:0] base_cart(input integer offset);
        reg [63:0] pair;
        if (offset >= 'h280 && offset < 'h330) begin
            pair = gx_pair((offset - 'h280) / 8);
            return offset[2] ? pair[31:0] : pair[63:32];
        end
        case (offset)
            'h00: return "TSET";
            'h0c: return "1TST";
            'h20: return 'h200;
            'h24,'h28: return 'h02000400;
            'h2c: return draw_quad ? 'h130 : 76;
            'h30: return 'h400;
            'h34,'h38: return 'h03800400;
            'h3c: return 40;
            'h200, 'h400: return 'he3a00301; // mov r0,#0x04000000
            'h204: return 'he3a01801; // mov r1,#0x10000
            'h208: return 'he5801000; // str r1,[r0]
            'h20c: return 'he2802a01; // add r2,r0,#0x1000
            'h210: return 'he5821000; // str r1,[r2]
            'h214: return 'he3a02405; // mov r2,#0x05000000
            'h218: return 'he3a0101f; // mov r1,#0x1f
            'h21c: return 'he5821000; // str r1,[r2]
            'h220: return 'he3a01e3e; // mov r1,#0x3e0
            'h224: return 'he5821400; // str r1,[r2,#0x400]
            'h228: return draw_quad ? 'heb000008 : 'he3e04000; // bl geometry or mvn r4,#0
            'h404: return 'he3e04000; // mvn r4,#0
            'h22c, 'h408: return 'he5903004; // poll: ldr r3,[r0,#4]
            'h230, 'h40c: return 'he1a03823; // mov r3,r3,lsr #16
            'h234, 'h410: return 'he1530004; // cmp r3,r4
            'h238, 'h414: return 'h0afffffb; // beq poll
            'h23c, 'h418: return 'he1a04003; // mov r4,r3
            'h240: return 'he3833409; // orr r3,r3,#0x09000000
            'h41c: return 'he3833407; // orr r3,r3,#0x07000000
            'h244, 'h420: return 'he5803180; // str r3,[r0,#0x180]
            'h248, 'h424: return 'heafffff7; // b poll
            'h250: return 'he28f5028; // geometry: add r5,pc,#0x28 (table at 0x280)
            'h254: return 'he3a06016; // mov r6,#22
            'h258: return 'he8b50006; // next: ldmia r5!,{r1,r2}
            'h25c: return 'he7802001; // str r2,[r0,r1]
            'h260: return 'he2566001; // subs r6,r6,#1
            'h264: return 'h1afffffb; // bne next
            'h268: return 'he3e04000; // mvn r4,#0
            'h26c: return 'he12fff1e; // bx lr
            default: return 0;
        endcase
    endfunction
 `ifndef MISTER_TEST
    `include "tests/sleep.svh"
 `endif
    // Optional workload for the simulation only. ARM9 submits eight
    // overlapping quads and repeats a 32-word DMA on each VBlank.
    // ARM7 runs PSG channel 8 with equal pan and a 50% duty cycle.
    function automatic [31:0] cart(input integer offset);
        reg [63:0] pair;
        int n;
 `ifndef MISTER_TEST
        if (check_sleep) return sleep_cart(offset);
 `endif
        if (!workload) return base_cart(offset);
        if (offset >= 'h280 && offset < 'h578) begin
            n = (offset - 'h280) / 8;
            case (n)
                91: pair = gx_pair(21);
                92: pair = {32'h0b0, 32'h02000400};
                93: pair = {32'h0b4, 32'h02010000};
                94: pair = {32'h0b8, 32'h8f600020};
                default: pair = gx_pair(n < 11 ? n : 11 + (n-11)%10);
            endcase
            return offset[2] ? pair[31:0] : pair[63:32];
        end
        if (offset >= 'h824 && offset < 'h848) return base_cart(offset - 'h420);
        case (offset)
            'h2c: return 'h378;
            'h30: return 'h800;
            'h3c: return 'h70;
            'h254: return 'he3a0605f; // mov r6,#95
            'h800: return base_cart('h400);
            'h804: return 'he59f1054; // ldr r1,[pc,#84]
            'h808: return 'he5801304; // POWCNT2
            'h80c: return 'he59f1050;
            'h810: return 'he5801500; // SOUNDCNT
            'h814: return 'he59f104c;
            'h818: return 'he5801488; // SOUND8TMR
            'h81c: return 'he59f1048;
            'h820: return 'he5801480; // SOUND8CNT
            'h860: return 1;
            'h864: return 'h807f;
            'h868: return 'hf000;
            'h86c: return 'he3400020;
            default: return base_cart(offset);
        endcase
    endfunction
    // Export the exact little-endian payload used by the simulation.
    initial if ($test$plusargs("emit_nds")) begin
        integer fd;
        reg [31:0] data;
        #1;
        fd = $fopen("build/GuardianDS_Test.nds", "wb");
        if (!fd) $fatal(1, "Cannot create diagnostic cartridge");
        for (int i=0; i<4096; i+=4) begin
            data = cart(i);
            $fwrite(fd, "%c%c%c%c", data[7:0], data[15:8], data[23:16], data[31:24]);
        end
        $fclose(fd);
        $display("Wrote build/GuardianDS_Test.nds");
        $finish;
    end
 `ifndef MISTER_TEST
    task automatic load(input [28:0] base, input integer size);
        reg [31:0] word_data;
        for (integer i=0; i<size; i=i+2) begin
            @(negedge clk_sys);
            dl_valid=1;
            dl_addr=base+i[28:0];
            word_data = base == 0 ? cart(i & ~3) : 0;
            dl_data = i[1] ? word_data[31:16] : word_data[15:0];
            do @(posedge clk_sys); while (!dl_ready);
        end
    endtask
    initial begin
        repeat (12) @(negedge clk_sys);
        rst_mem=0;
        rst_sys=0;
        wait (ready);
        load('h10000000, 4096);
        load('h10100000, 16384);
        load('h10200000, 131072);
        load(0, 4096);
        @(negedge clk_sys);
        dl_valid=0;
        wait (idle);
        repeat (8) @(negedge clk_sys);
        reset_ds=0;
        $display("Synthetic DS boot, MEM_DIRTY=%b", DIRTY);
    end

 `endif
    localparam int FRAME_CYCLES = 4260*263;
    integer beats9=0, beats7=0, pixels_a=0, pixels_b=0, samples=0;
    integer first9=0, first7=0, quad_pixels=0;
    integer positive=0, negative=0, dma_bytes=0;
    always @(posedge clk_sys) if (workload && frame != 0) begin
        if ($signed(audio_l) > 100 && $signed(audio_r) > 100) positive++;
        if ($signed(audio_l) < -100 && $signed(audio_r) < -100) negative++;
        if (DDRAM_WE && !DDRAM_BUSY && phys >= 'h25010000 && phys < 'h25010080)
            dma_bytes += $countones(DDRAM_BE);
    end
    wire [2:0] level_3d = `TEST_DS.ds.resolution;
    wire [7:0] left_3d = !check_grid ? 64 : level_3d == 3 ? 68 : level_3d == 2 ? 66 : 65;
    wire [7:0] top_3d = !check_grid ? 48 : level_3d == 3 ? 60 : level_3d == 0 ? 57 : 58;
    wire show_quad = draw_quad && level_3d != 4;
    wire is_blue = show_quad && !px_eng && px_line >= top_3d && px_line < 144 && px_x >= left_3d && px_x < 192;
 `ifdef MISTER_TEST
    reg complete_picture=0;
    always @(posedge clk_sys) if (vcount==0 && line_start && beats9!=0 && beats7!=0) complete_picture<=1;
 `else
    wire complete_picture=1;
 `endif
    integer last9=-1, last7=-1, frame=0, line=-1, prev_vc=-1, lines=0;
    reg [31:0] pc9=0, pc7=0;
    wire [31:0] store = `TEST_DS.ds.mon_wdata;
    always @(posedge clk_sys) begin
        if (clk_count > (DIRTY ? 60_000_000 : 5_000_000))
            $fatal(1, "Timeout running=%b pc9=%x pc7=%x beats=%0d/%0d", running, pc9, pc7, beats9, beats7);
        if (chip.errors != 0 || pwr_off || snd_late != 0 || (frame != 0 && stat_late))
            $fatal(1, "Memory, power, audio or scanline deadline fault");
        if (`TEST_DS.fr_req && `TEST_DS.fr_addr[17] && (!`TEST_DS.fr_we || `TEST_DS.fr_addr[16:14] != 0))
            $fatal(1, "Unexpected upper FR access %h", `TEST_DS.fr_addr);
        if (`TEST_DS.ds.dbg_retire) begin
            if (`TEST_DS.ds.dbg_tid) pc7 = `TEST_DS.ds.dbg_pc;
            else pc9 = `TEST_DS.ds.dbg_pc;
        end
        if ($test$plusargs("traceboot") && clk_count%100000 == 0)
            $display("clk=%d pc9=%x pc7=%x vcount=%d",clk_count,pc9,pc7,vcount);
        if (`TEST_DS.ds.mon_we && `TEST_DS.ds.mon_addr == 'h04000180) begin
            if (`TEST_DS.ds.mon_master == 1 && store[31:24] == 9) begin
                if (last9 >= 0 && int'(store[23:0]) != (last9+1)%263) $fatal(1, "ARM9 skipped line");
                last9 = int'(store[23:0]);
                if (beats9 == 0) $display("ARM9 heartbeat at clock %d", clk_count);
                beats9 = beats9+1;
            end
            if (`TEST_DS.ds.mon_master == 2 && store[31:24] == 7) begin
                if (last7 >= 0 && int'(store[23:0]) != (last7+1)%263) $fatal(1, "ARM7 skipped line");
                last7 = int'(store[23:0]);
                if (beats7 == 0) $display("ARM7 heartbeat at clock %d", clk_count);
                beats7 = beats7+1;
            end
        end
 `ifdef MISTER_TEST
        // An explicit menu boot and the next FS1 load start new video epochs.
        // File selection itself must leave this comparison uninterrupted.
        if (board.reset_ds) line = -1;
 `endif
        if (line_start && running && !check_sleep) begin
            if (line >= 0 && (clk_count-line != 4260 || int'(vcount) != (prev_vc+1)%263))
                $fatal(1,"Display timing mismatch");
            line = clk_count;
            prev_vc = int'(vcount);
            if (vcount == 0 && complete_picture && beats9 != 0 && beats7 != 0) begin
                if (frame != 0) begin
                    if (check_aa && (!`TEST_DS.ds.disp3dcnt[4] ||
                        `TEST_DS.ds.g_3d.u_gpu3d.r_dispcnt[4] != `TEST_DS.ds.aa_enable))
                        $fatal(1, "Game AA request or raster AA override incorrect");
                    if (workload) begin
                        if (positive < 1000 || negative < 1000 || dma_bytes != 128)
                            $fatal(1,"Workload failed: stereo +%0d -%0d DMA %0d bytes", positive,negative,dma_bytes);
                        for (int i=0; i<16; i++)
                            if (ram[index64('h25010000)+i] != {2{32'he3a00301}})
                                $fatal(1,"DMA word pair %0d incorrect", i);
                        $display("PASS VBlank DMA %0d bytes and stereo PSG, %0d positive, %0d negative clocks",dma_bytes,positive,negative);
                    end
 `ifdef MISTER_TEST
                    if (fir_pairs < 700) $fatal(1,"FIR outputs %d",fir_pairs);
                    $display("PASS audio output %d stereo pairs, 512 clocks/pair, no FIFO faults",fir_pairs);
                    if (displayed != 256*(gap48 ? 432 : 392)) $fatal(1, "MiSTer active pixel count %d", displayed);
                    $display("PASS MiSTer video, %0d RGB output pixels, swap=%b", displayed, board.disp_swap);
 `endif
                    if (clk_count-frame != FRAME_CYCLES || lines != 263 ||
                        pixels_a != 49152 || pixels_b != 49152 ||
                        samples < FRAME_CYCLES/2048 || samples > FRAME_CYCLES/2048+1 ||
                        beats9-first9 != 263 || beats7-first7 != 263 ||
                        quad_pixels != (show_quad ? (192-int'(left_3d))*(144-int'(top_3d)) : 0))
                        $fatal(1,"Frame mismatch cycles=%0d lines=%0d pixels=%0d/%0d samples=%0d beats=%0d/%0d",
                               clk_count-frame,lines,pixels_a,pixels_b,samples,beats9,beats7);
                    $display("PASS DS boot, ARM9/7 frame reports %0d/%0d, %0d clocks/frame, %0d/%0d pixels (%0d 3D), %0d sound samples",
                             beats9-first9, beats7-first7, clk_count-frame, pixels_a, pixels_b, quad_pixels, samples);
                    $finish;
                end
                first9 = beats9;
                first7 = beats7;
                frame = clk_count;
            end
            if (frame != 0) lines = lines+1;
        end
        if (frame != 0 && `TEST_DS.ds.aud_valid) samples = samples+1;
        if (frame != 0 && px_valid) begin
            if ({px_line,px_x} != (px_eng ? pixels_b[15:0] : pixels_a[15:0]))
                $fatal(1, "Unexpected pixel order eng=%d x=%d y=%d",px_eng,px_x,px_line);
            if (is_blue) quad_pixels=quad_pixels+1;
            if (px_rgb != (px_eng ? 18'h00f80 : is_blue ? 18'h3f000 : 18'h0003e))
                $fatal(1, "Bad backdrop eng=%d pixel=%d,%d rgb=%h", px_eng, px_x, px_line, px_rgb);
            if (px_eng) pixels_b=pixels_b+1;
            else pixels_a=pixels_a+1;
        end
    end
 `endif
endmodule
`default_nettype wire
