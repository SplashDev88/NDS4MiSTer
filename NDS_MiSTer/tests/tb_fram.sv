// SPDX-License-Identifier: GPL-3.0-or-later
module tb_fram;
    reg clk, reset = 1;
    reg fr_req = 0, fr_pre = 0, fr_we = 0, fr_burst = 0;
    reg [17:2] fr_addr = 0;
    reg [3:0] fr_be = 0;
    reg [31:0] fr_wdata = 0;
    wire [31:0] fr_rdata;
    wire fr_done, fr_last;
    guardian_fram dut (.*);
    initial begin
        clk = 0;
        forever #5 clk = !clk;
    end

    reg [31:0] model [0:32767];
    integer responses = 0;

    task automatic quiet;
        begin
            @(negedge clk);
            if ({fr_done,fr_last} !== 2'b00) $fatal(1, "Unexpected FR response at %t", $time);
        end
    endtask

    // Drive on falling edges and leave req asserted through the rising edge
    // that samples the final response. The next task can change addr/we/data
    // without deasserting req, as for an ARM7 hold grant.
    task automatic access_word(input [15:0] word_addr, input we, input burst,
                               input [3:0] mask, input [31:0] data);
        integer i, n;
        reg [15:0] index;
        reg [31:0] expected;
        begin
            fr_pre = 1;
            fr_req = 1;
            fr_addr = word_addr;
            fr_we = we;
            fr_burst = burst;
            fr_be = mask;
            fr_wdata = data;
            n = (burst && !we) ? 4 : 1;
            if (we && !word_addr[15])
                for (i=0; i<4; i=i+1)
                    if (mask[i]) model[word_addr[14:0]][8*i+:8] = data[8*i+:8];
            quiet();
            index = word_addr;
            for (i=0; i<n; i=i+1) begin
                @(negedge clk);
                if (fr_done !== 1'b1 || fr_last !== (i == n-1))
                    $fatal(1, "Bad handshake addr=%h beat=%0d done=%b last=%b",
                           word_addr,i,fr_done,fr_last);
                expected = index[15] ? 32'd0 : model[index[14:0]];
                if (!we && fr_rdata !== expected)
                    $fatal(1, "Read addr=%h beat=%0d expected=%h got=%h",index,i,expected,fr_rdata);
                // The real ARM7 port advances its address once per done
                // and drops burst after the first word.
                fr_addr = index;
                if (i != 0) fr_burst = 0;
                index[1:0] = index[1:0] + 2'd1;
                responses = responses + 1;
            end
            quiet();
        end
    endtask

    integer i;
    initial begin
        repeat (3) quiet();
        reset = 0;
        fr_pre = 1;
        repeat (4) quiet();
        // Every word gets a distinct pattern. Write the whole discarded
        // bank too, including boot's clear and the register shadow range.
        for (i=0; i<32768; i=i+1)
            access_word(i[15:0], 1, 0, 4'hf, 32'hba550000 ^ i);
        for (i=32768; i<65536; i=i+1)
            access_word(i[15:0], 1, 0, 4'hf, 0);
        // Read all words, rotating the starting lane across lines.
        for (i=0; i<32768; i=i+4)
            access_word({i[15:2],i[3:2]}, 0, 1, 4'hf, 0);
        access_word(16'h8000, 0, 0, 4'hf, 0);
        access_word(16'hffff, 0, 1, 4'hf, 0);

        // All byte lane combinations and critical-word-first rotations.
        for (i=0; i<16; i=i+1) begin
            access_word(16'h3fff, 1, 0, i[3:0], 32'h01010101 * (i+1));
            access_word(16'h3fff, 0, 0, 4'hf, 0);
            access_word({14'h0fff,i[1:0]}, 0, 1, 4'hf, 0);
        end

        // A speculative owner hint must never commit a write.
        fr_req = 0;
        fr_addr = 16'h3fff;
        fr_we = 1;
        fr_wdata = 32'hcafef00d;
        repeat (3) quiet();
        access_word(16'h3fff, 0, 0, 4'hf, 0);

        // Synchronous reset cancels a burst, leaves memory intact, and
        // suppresses a write present while reset is asserted.
        fr_addr = 16'h3fff;
        fr_burst = 1;
        quiet();
        @(negedge clk);
        if ({fr_done,fr_last} !== 2'b10) $fatal(1, "Burst failed to start");
        reset = 1;
        fr_we = 1;
        fr_burst = 0;
        fr_wdata = 32'hdeadcafe;
        repeat (3) quiet();
        fr_req = 0;
        reset = 0;
        repeat (4) quiet();
        access_word(16'h3fff, 0, 1, 4'hf, 0);
        fr_req = 0;
        fr_pre = 0;
        repeat (4) quiet();
        $display("PASS guardian_fram, %0d responses checked", responses);
        $finish;
    end
endmodule
