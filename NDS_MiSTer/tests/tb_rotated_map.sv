// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the production 2D engine, including state RAM, palette, fill
// arbiter, prefetch queue and compositor. Only the VRAM port is synthetic.
// No game data, firmware, or savestate is required.
`timescale 1ns/1ps
`default_nettype none
module rotated_map_case #(parameter int HASH = 5) (
    input wire clk,
    output bit finished,
    output int cycles, stalls, fills, warm_rows
);
    import gpu2d_pkg::*;

    bit rst = 1, st_we, pal_we, bg_start;
    logic [4:0] st_addr;
    logic [31:0] st_data, pal_wdata;
    logic [8:0] pal_waddr;
    logic [7:0] bg_line, out_x;
    logic bg_done, bg_busy, vr_req, out_valid, out_eng, stat_bg_stall;
    logic [17:0] out_rgb;
    blk_t vr_blk;
    logic [63:0] vr_rdata;

    // The palette is one-to-one, so even an error in the low bit of a
    // source byte is visible. Index zero selects the same BG backdrop.
    function automatic logic [15:0] colour(input logic [7:0] k);
        return {1'b0, k[4:0] ^ k[7:3], k[7:3], k[2:0], k[7:6]};
    endfunction
    function automatic logic [7:0] texel(input logic [6:0] col, row);
        return 8'(int'(col) * 173 + int'(row) * 109 + 53);
    endfunction

    // Accept a request at most every four clocks. Return the four beats
    // in order ten clocks later. The real arbiter may have two outstanding.
    bit [12:0] pending;
    logic [8:0] blocks[0:12];
    wire vr_ack = vr_req && !(|pending[2:0]);
    wire vr_rvalid = |pending[12:9];
    always @(posedge clk) begin
        pending <= {pending[11:0], vr_ack};
        blocks[0] <= vr_blk[8:0];
        for (int i = 1; i < 13; i++) blocks[i] <= blocks[i-1];
        if (vr_ack && vr_blk[17:9] !== {SP_BG, 1'b1, 5'd0})
            $fatal(1, "THASH %0d unexpected VRAM block %h", HASH, vr_blk);
    end
    always_comb begin
        vr_rdata = '0;
        for (int beat = 0; beat < 4; beat++)
            if (pending[9+beat])
                for (int lane = 0; lane < 8; lane++)
                    vr_rdata[8*lane+:8] = texel({blocks[9+beat][1:0], beat[1:0], lane[2:0]},
                                                blocks[9+beat][8:2]);
    end

    gpu2d #(
        .PERSIST(1), .WSPLIT(3), .CFL(1), .TEX_IDXW(8), .THASH(HASH),
        .OTEX_IDXW(8), .EHASH(1), .OPFT(1), .TAG_MLAB(1), .WST_RF(1),
        .OAM_CPU(1), .LBX(1), .PFN(1), .CBQ(1), .SZR(1), .CBD(1), .OMQ(1)
    ) dut (
        .clk, .rst, .vram_wr(1'b0), .w_v(1'b0), .w_arm7(1'b0), .w_view('0),
        .w_vbl(1'b0), .w_chg(1'b0), .vw_v(1'b0), .vw_blk('0),
        .st_we, .st_eng(1'b1), .st_addr, .st_data,
        .pal_we, .pal_waddr, .pal_wdata, .pal_be(4'hf), .pal_cq(),
        .oam_cre(1'b0), .oam_cra('0), .oam_cgnt(), .oam_cq(),
        .oam_we(1'b0), .oam_waddr('0), .oam_wdata('0), .oam_be('0),
        .bg_start, .bg_eng(1'b1), .bg_line, .bg_slot(bg_line[0]), .bg_busy, .bg_done,
        .obj_start(1'b0), .obj_eng(1'b0), .obj_line('0), .obj_slot(1'b0),
        .obj_busy(), .obj_done(),
        .vr_req, .vr_blk, .vr_word(), .vr_ack, .vr_rvalid, .vr_rdata,
        .cap_we(), .cap_addr(), .cap_data(), .cap_ready(1'b1),
        .l3d_raddr(), .l3d_rdata('0), .fifo_raddr(), .fifo_rdata('0),
        .out_valid, .out_eng, .out_x, .eng_dark('0), .out_rgb,
        .stat_bg_stall, .stat_obj_stall()
    );

    task automatic state_word(input logic [4:0] addr, input logic [31:0] data);
        st_we = 1;
        st_addr = addr;
        st_data = data;
        @(negedge clk);
        st_we = 0;
    endtask

    int pixels, row_cycles, row_fills, warm_cycles, cold_cycles;
    logic [17:0] expected;
    initial begin
        cycles = 0;
        stalls = 0;
        fills = 0;
        warm_rows = 0;
        repeat (4) @(negedge clk);
        rst = 0;
        for (int k = 0; k < 128; k++) begin
            pal_we = 1;
            pal_waddr = {2'b10, k[6:0]};
            pal_wdata = {colour({k[6:0], 1'b1}), colour({k[6:0], 1'b0})};
            @(negedge clk);
        end
        pal_we = 0;
        for (int w = 0; w < 22; w++) state_word(w[4:0], 0);
        state_word(0, 32'h0001_0803); // engine B, normal display, mode 3, BG3
        state_word(2, 32'h0080_0000); // BG3, 128x128, indexed bitmap, base 0
        state_word(12, 32'h0080_0000); // PC = 0.5, PA = 0
        state_word(16, 32'h41);        // engine enabled, BG3 only

        for (int y = 0; y < 192; y++) begin
            bg_line = y[7:0];
            state_word(9, (223-y)*128); // BG3 X reference 111.5 - y/2, Y = 0
            if (bg_busy) $fatal(1, "BG still busy at y=%0d", y);
            bg_start = 1;
            pixels = 0;
            row_cycles = 0;
            row_fills = 0;
            do begin
                @(negedge clk);
                bg_start = 0;
                row_cycles++;
                if (row_cycles > 16000) $fatal(1, "THASH %0d hung at y=%0d", HASH, y);
                if (vr_ack) row_fills++;
                if (stat_bg_stall) stalls++;
                if (out_valid) begin
                    // Reference transform with integer screen coordinates,
                    // independent of the renderer's fixed-point stepping.
                    expected = c15to18(colour(texel(7'(111-y/2), 7'(pixels/2))));
                    if (!out_eng || pixels >= 256 || out_x !== pixels[7:0] || out_rgb !== expected)
                        $fatal(1, "THASH %0d at x=%0d y=%0d got eng=%b x=%0d rgb=%h expected %h",
                               HASH, pixels, y, out_eng, out_x, out_rgb, expected);
                    pixels++;
                end
            end while (!bg_done);
            if (pixels != 256 || pending != 0)
                $fatal(1, "THASH %0d y=%0d pixels=%0d pending=%h", HASH, y, pixels, pending);
            if (row_fills == 0) warm_rows++;
            if (y == 0) cold_cycles = row_cycles;
            if (y == 1) warm_cycles = row_cycles;
            // The sampled column crosses 32-byte boundaries only here.
            if (HASH == 5 && row_fills != ((y == 0 || y == 32 || y == 96 || y == 160) ? 128 : 0))
                $fatal(1, "THASH 5 unexpected fills at y=%0d: %0d", y, row_fills);
            cycles += row_cycles;
            fills += row_fills;
        end
        $display("THASH %0d: 49152 pixels, %0d cycles (%0d stalled), %0d VRAM blocks, %0d zero-fill rows, first two rows %0d/%0d cycles",
                 HASH, cycles, stalls, fills, warm_rows, cold_cycles, warm_cycles);
        finished = 1;
    end
endmodule

module tb_rotated_map;
    bit clk;
    always #5 clk = ~clk;
    wire done4, done5;
    wire [31:0] clocks4, clocks5, stalls4, stalls5, fills4, fills5, warm4, warm5;
    rotated_map_case #(.HASH(4)) baseline(clk, done4, clocks4, stalls4, fills4, warm4);
    rotated_map_case #(.HASH(5)) candidate(clk, done5, clocks5, stalls5, fills5, warm5);
    initial begin
        wait (done4 && done5);
        if (clocks5 >= clocks4 || stalls5 >= stalls4 || fills5 != 512 || fills5 >= fills4 ||
            warm4 != 0 || warm5 != 188)
            $fatal(1, "Rotated bitmap cache regression");
        $display("PASS both renderers match every reference pixel, THASH 5 reuses all 188 warm rows.");
        $finish;
    end
endmodule
`default_nettype wire
