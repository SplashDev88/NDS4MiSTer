// SPDX-License-Identifier: GPL-3.0-or-later
// A rotated 128x128 8-bit bitmap. Each pair of screen pixels reads one
// texel in the same column, 128 bytes beyond the previous source row.
`timescale 1ns/1ps
`default_nettype none
module bg_stride_case #(parameter int HASH = 5) (
    input wire clk, output reg done = 0, output integer warm_misses
);
    import gpu2d_pkg::*;

    reg [9:0] gen = 1;
    reg hold = 0, inv_v = 0, fill_we = 0;
    blk_t a_blk = '0, inv_blk = '0, fill_blk = '0;
    reg [1:0] a_word = 0, a_half = 0, fill_beat = 0;
    reg [63:0] fill_data = 0;
    wire [63:0] q;
    wire hit;
    wire [17:0] cur_blk;
    wire [1:0] cur_word;
    gpu2d_cache #(.HASH(HASH), .IDXW(8), .HALF(1), .LGEN(1)) dut (
        .clk, .idle(1'b0), .gen, .gen_o({gen,gen}), .lgen(10'd1), .lvol(2'd0),
        .inv_v, .inv_blk, .scrub(8'd0), .scrub_q(8'd0), .scrub_v(1'b0),
        .hold, .a_blk, .a_word, .a_half, .q, .hit, .cur_blk, .cur_word,
        .fill_we, .fill_blk, .fill_beat, .fill_first(fill_beat == 0),
        .fill_last(fill_beat == 3), .fill_data
    );

    function automatic blk_t bitmap(input [6:0] row, input [6:0] col);
        return {SP_BG,1'b1,5'd0,row,col[6:5]};
    endfunction

    // Distinguish the physical block, both byte lanes, each beat, and edits.
    function automatic [15:0] texels(input blk_t b, input [3:0] off, input bit edit);
        return {b[14],b[11:1],off} ^ {16{b[0]}} ^ (edit ? 16'h3c9b : 16'd0);
    endfunction

    integer misses = 0;
    task automatic access_block(input blk_t b, input [3:0] off, input bit edit);
        a_blk = b;
        {a_word,a_half} = off;
        @(negedge clk);
        if (cur_blk !== b || cur_word !== off[3:2] || hit === 1'bx)
            $fatal(1,"HASH %0d invalid lookup %h",HASH,b);
        if (!hit) begin
            misses = misses + 1;
            hold = 1;
            fill_blk = b;
            a_blk = ~b; // A stalled lookup must ignore the next address.
            fill_we = 1;
            for (int i=0; i<4; i++) begin
                fill_beat = i[1:0];
                for (int j=0; j<4; j++)
                    fill_data[16*j+:16] = texels(b,{i[1:0],j[1:0]},edit);
                @(negedge clk);
                if (hit !== 0) $fatal(1,"HASH %0d early hit at beat %0d",HASH,i);
            end
            fill_we = 0;
            @(negedge clk);
            hold = 0;
        end
        if (hit !== 1 || cur_blk !== b || q !== {48'd0,texels(b,off,edit)})
            $fatal(1,"HASH %0d block %h halfword %d got %h",HASH,b,off,q);
    endtask

    task automatic line(input [6:0] col);
        misses = 0;
        for (int x=0; x<256; x++)
            access_block(bitmap(x[7:1],col),col[4:1],0);
    endtask

    blk_t victim;
    initial begin
        @(negedge clk);
        line(111);
        if (misses != 128) $fatal(1,"HASH %0d cold misses %0d",HASH,misses);
        line(109); // Same 128 blocks, different byte pair.
        warm_misses = misses;
        if (HASH == 5) begin
            // A targeted write invalidates a row with block bit 8 set.
            victim = bitmap(77,109);
            inv_v = 1;
            inv_blk = victim;
            @(negedge clk);
            inv_v = 0;
            misses = 0;
            for (int y=0; y<128; y++)
                access_block(bitmap(y[6:0],109),4'd6,y == 77);
            if (misses != 1) $fatal(1,"invalidate missed %0d blocks",misses);

            // Same index, different tag. Each replacement must miss, with
            // all sixteen halfwords available from the following refill.
            misses = 0;
            access_block(victim ^ 18'h242,4'd7,0);
            for (int i=0; i<16; i++) access_block(victim,i[3:0],1);
            if (misses != 2) $fatal(1,"replacement misses %0d",misses);
            gen = gen + 1'b1;
            line(111);
            if (misses != 128) $fatal(1,"generation misses %0d",misses);
            line(111);
            if (misses != 0) $fatal(1,"generation refill lost %0d",misses);
        end
        done = 1;
    end
endmodule

module tb_bg_stride;
    reg clk = 0;
    always #5 clk = ~clk;
    wire done4, done5;
    wire [31:0] old_misses, new_misses;
    bg_stride_case #(.HASH(4)) old_map(clk,done4,old_misses);
    bg_stride_case #(.HASH(5)) new_map(clk,done5,new_misses);
    initial begin
        wait (done4 && done5);
        if (old_misses !== 128 || new_misses !== 0)
            $fatal(1,"warm misses HASH 4=%0d HASH 5=%0d",old_misses,new_misses);
        $display("PASS engine B 128-byte stride, cold 128, warm misses 128 -> 0, targeted invalidate, replacement, generation refill");
        $finish;
    end
endmodule
`default_nettype wire
