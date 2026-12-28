// SPDX-License-Identifier: GPL-3.0-or-later
// DS main memory, ARM7 work RAM, boot images and cartridge on MiSTer DDR3.
// All ports are synchronous to clk_sys. No processor or software bus master.
`default_nettype none
module guardian_ddram (
    input wire clk, reset,
    input wire mr_req, mr_we, mr_n8, mr_n16, mr_w4,
    input wire [22:2] mr_addr,
    input wire [3:0] mr_be,
    input wire [31:0] mr_wdata,
    output reg mr_ack = 0,
    output wire mr_wnext, mr_rvalid,
    output wire [31:0] mr_rdata,

    input wire fr_req, fr_pre, fr_we, fr_burst,
    input wire [17:2] fr_addr,
    input wire [3:0] fr_be,
    input wire [31:0] fr_wdata,
    output wire fr_done, fr_last,
    output wire [31:0] fr_rdata,

    input wire sr_req, sr_we,
    input wire [1:0] sr_sel,
    input wire [19:2] sr_addr,
    input wire [7:0] sr_wd,
    input wire [3:0] sr_be,
    output wire sr_ack,
    output wire [31:0] sr_rdata,

    input wire cr_req,
    input wire [31:4] cr_addr,
    output reg cr_ack = 0,
    output wire cr_rvalid,
    output wire [31:0] cr_rdata,

    // dl_addr is a byte offset. Move to the next halfword on valid && ready.
    input wire dl_valid,
    input wire [28:0] dl_addr,
    input wire [15:0] dl_data,
    output wire dl_ready, idle,

    // Video owns 4 MiB at 0x24400000, addressed in 64-bit words.
    // A read requests eight aligned beats. Writes are one full word.
    input wire fb_req, fb_we,
    input wire [18:0] fb_addr,
    input wire [63:0] fb_wdata,
    output wire fb_ack, fb_rvalid,
    output wire [63:0] fb_rdata,

    // Save-state storage at 0x26000000. One 32-bit word per transaction.
    input wire sdss_req, sdss_we,
    input wire [24:2] sdss_addr,
    input wire [31:0] sdss_wdata,
    output reg sdss_ack = 0, sdss_rvalid = 0,
    output reg [31:0] sdss_rdata,

    output wire DDRAM_CLK,
    input wire DDRAM_BUSY,
    output reg [7:0] DDRAM_BURSTCNT = 1,
    output reg [28:0] DDRAM_ADDR = 0,
    input wire [63:0] DDRAM_DOUT,
    input wire DDRAM_DOUT_READY,
    output reg DDRAM_RD = 0,
    output reg [63:0] DDRAM_DIN = 0,
    output reg [7:0] DDRAM_BE = 0,
    output reg DDRAM_WE = 0
);
    assign DDRAM_CLK = clk;
    // Physical byte base 0x28000000. The Avalon port counts 64-bit words.
    // Offsets 448..512 MiB wrap within the upper 512 MiB FPGA reservation,
    // placing scratch memory and two cart banks at 0x24000000..0x27ffffff.
    // Keep the physical high bits fixed for every DS and loader request.
    localparam [28:0] MAIN = 29'h1d000000, FAST = 29'h1d800000, BIOS = 29'h1c000000;
    localparam [1:0] MR = 0, FR = 1, SR = 2, CR = 3;
    localparam [2:0] FB = 4, SS = 5;
    wire [28:0] m_addr = MAIN | {6'b0, mr_addr, 2'b0};
    wire [28:0] f_addr = FAST | {11'b0, fr_addr, 2'b0};
    wire [28:0] s_addr = BIOS | {7'b0, sr_sel, sr_addr, 2'b0};
    wire [28:0] c_addr = {cr_addr[28:4], 4'b0};

    // Each DS port has at most one outstanding read. Video can pipeline
    // two bursts. Avalon returns bursts in issue order across all ports.
    reg [2:0] owner [0:3];
    reg [2:0] final_beat [0:3];
    reg [2:0] head = 0, tail = 0;
    reg [2:0] beat = 0;
    wire queued = head != tail;
    wire full = (head ^ tail) == 3'b100;
    wire [2:0] dest = owner[head[1:0]];
    wire response = queued && DDRAM_DOUT_READY;
    wire slot = !(DDRAM_RD || DDRAM_WE) || !DDRAM_BUSY;

    // On a DS reset, invalidate the client buffers. An Avalon command already
    // asserted must stay stable through waitrequest. Drain every response
    // before reusing the same port, even if reset lasted only one clock.
    reg draining = 0;
    reg gather = 0;
    assign idle = !queued && !gather && !DDRAM_RD && !DDRAM_WE;
    wire enabled = !reset && !draining;
    assign dl_ready = enabled && slot && !gather;
    wire mr_busy, fr_busy, sr_busy, cr_busy;
    reg fr_written = 0, sr_written = 0;
    wire fr_read, sr_read, fr_read_last;
    assign fr_done = fr_written || fr_read;
    assign fr_last = fr_written || fr_read_last;
    assign sr_ack = sr_written || sr_read;

    wire [3:0] waiting = {cr_req && !cr_busy && !cr_ack,
                          sr_req && !sr_busy && !sr_ack,
                          fr_req && !fr_busy && !fr_done,
                          mr_req && !mr_busy && !mr_ack};
    reg [1:0] turn = MR, pick;
    always @* begin
        pick = turn;
        for (integer i = 3; i >= 0; i = i - 1)
            if (waiting[turn + i[1:0]]) pick = turn + i[1:0];
    end
    wire select_ds = dl_ready && !dl_valid && |waiting && !full;
    // No streaming lock on the bus. Re-arbitrate each video write or burst.
    wire background = dl_ready && !dl_valid && !(|waiting);
    reg ss_busy = 0, ss_hi;
    wire select_ss = background && sdss_req && !ss_busy && !sdss_ack && (sdss_we || !full);
    wire start_ss = select_ss && !sdss_we;
    always @(posedge clk) begin
        sdss_ack <= select_ss;
        sdss_rvalid <= enabled && response && dest == SS;
        if (!enabled) ss_busy <= 0;
        else if (start_ss) begin
            ss_busy <= 1;
            ss_hi <= sdss_addr[2];
        end else if (response && dest == SS) begin
            ss_busy <= 0;
            sdss_rdata <= ss_hi ? DDRAM_DOUT[63:32] : DDRAM_DOUT[31:0];
        end
    end
    assign fb_ack = background && !select_ss && fb_req && (fb_we || !full);
    assign fb_rvalid = enabled && response && dest == FB;
    assign fb_rdata = DDRAM_DOUT;
    wire start_fb = fb_ack && !fb_we;
    wire begin_block = select_ds && pick == MR && mr_we && mr_n8;
    wire start_m = select_ds && pick == MR && !mr_we;
    wire start_f = select_ds && pick == FR && !fr_we;
    wire start_s = select_ds && pick == SR && !sr_we;
    wire start_c = select_ds && pick == CR;
    wire start_read = start_m || start_f || start_s || start_c || start_fb || start_ss;
    wire [3:0] m_len = mr_n8 ? (mr_n16 ? 4'd8 : 4'd4) : 4'd2;
    wire [3:0] count = start_fb ? 4'd8 : start_m ? m_len :
                       start_c || (start_f && fr_burst) ? 4'd2 : 4'd1;
    always @(posedge clk) begin
        if (reset) draining <= 1;
        else if (idle) draining <= 0;
        if (start_read) begin
            owner[tail[1:0]] <= start_fb ? FB : start_ss ? SS : {1'b0,pick};
            final_beat[tail[1:0]] <= count[2:0] - 3'd1;
            tail <= tail + 3'd1;
        end
        if (response) begin
            if (beat == final_beat[head[1:0]]) begin
                head <= head + 3'd1;
                beat <= 0;
            end else beat <= beat + 3'd1;
        end
    end

    // The 4-word main read and 16-word DMA read start aligned. The 8-word
    // cache line starts at the missed word and wraps. ARM7 bursts do too.
    guardian_ddram_return #(.AW(4)) m_return (
        .clk(clk), .reset(!enabled), .start(start_m), .busy(mr_busy),
        .first(mr_n8 && !mr_n16 ? {1'b0, mr_addr[4:2]} : 4'd0),
        .mask({m_len[2:0] - 3'd1, 1'b1}),
        .put(response && dest == {1'b0,MR}), .din(DDRAM_DOUT),
        .valid(mr_rvalid), .last(), .dout(mr_rdata));
    guardian_ddram_return #(.AW(2)) f_return (
        .clk(clk), .reset(!enabled), .start(start_f), .busy(fr_busy),
        .first({fr_burst && fr_addr[3], fr_addr[2]}), .mask({2{fr_burst}}),
        .put(response && dest == {1'b0,FR}), .din(DDRAM_DOUT),
        .valid(fr_read), .last(fr_read_last), .dout(fr_rdata));
    guardian_ddram_return #(.AW(2)) s_return (
        .clk(clk), .reset(!enabled), .start(start_s), .busy(sr_busy),
        .first({1'b0, sr_addr[2]}), .mask(2'd0),
        .put(response && dest == {1'b0,SR}), .din(DDRAM_DOUT),
        .valid(sr_read), .last(), .dout(sr_rdata));
    guardian_ddram_return #(.AW(2)) c_return (
        .clk(clk), .reset(!enabled), .start(start_c), .busy(cr_busy),
        .first(2'd0), .mask(2'd3),
        .put(response && dest == {1'b0,CR}), .din(DDRAM_DOUT),
        .valid(cr_rvalid), .last(), .dout(cr_rdata));

    // Gather consecutive full words from the 3D store or write combiner.
    // Each pair is one complete Avalon write. This also makes stopping on
    // reset safe without fetching the rest of a block from a reset client.
    reg [31:0] low;
    reg [28:0] block_addr;
    reg [2:0] index, final_word;
    assign mr_wnext = enabled && gather && (!index[0] || slot);
    wire push_pair = mr_wnext && index[0];
    always @(posedge clk) begin
        mr_ack <= (select_ds && pick == MR && !begin_block)
               || (mr_wnext && index == final_word);
        fr_written <= select_ds && pick == FR && fr_we;
        sr_written <= select_ds && pick == SR && sr_we;
        cr_ack <= start_c;
        if (select_ds) turn <= pick + 2'd1;
        if (reset) begin
            gather <= 0;
            turn <= MR;
        end else if (begin_block) begin
            gather <= 1;
            block_addr <= {m_addr[28:5], mr_w4 && m_addr[4], 4'd0};
            final_word <= {!mr_w4, 2'b11};
            index <= 0;
        end else if (mr_wnext) begin
            if (!index[0]) low <= mr_wdata;
            index <= index + 3'd1;
            if (index == final_word) gather <= 0;
        end
    end

    reg [28:0] addr;
    reg [31:0] data;
    reg [3:0] be;
    always @* begin
        // Align DDR reads to the line. Critical-word ordering is handled
        // when the client consumes the response, independent of stalls.
        case (pick)
            MR: begin
                addr = mr_we ? m_addr : !mr_n8 ? {m_addr[28:4], 4'b0}
                     : mr_n16 ? {m_addr[28:6], 6'b0} : {m_addr[28:5], 5'b0};
                data = mr_wdata;
                be = mr_be;
            end
            FR: begin
                addr = !fr_we && fr_burst ? {f_addr[28:4], 4'b0} : f_addr;
                data = fr_wdata;
                be = fr_be;
            end
            SR: begin addr = s_addr; data = {4{sr_wd}}; be = sr_be; end
            default: begin addr = c_addr; data = 0; be = 0; end
        endcase
        if (gather) addr = {block_addr[28:5], block_addr[4] | index[2], index[1], 3'b0};
        else if (dl_valid) addr = dl_addr;
    end
    // Tagged background port. When servicing a 128 MiB NAND cartridge
    // the range 0x30000000..0x30ffffff lies immediately beyond its ROM.
    wire [28:0] background_addr = sdss_addr[24] ? {8'h30,sdss_addr[23:3]} :
        sdss_addr[23] ? {9'h50,sdss_addr[22:3]} : {9'h4c,sdss_addr[22:3]};
    always @(posedge clk) if (slot) begin
        DDRAM_RD <= start_read;
        DDRAM_WE <= (select_ds && !start_read && !begin_block) || push_pair ||
                    (dl_valid && dl_ready) || (fb_ack && fb_we) || (select_ss && sdss_we);
        DDRAM_BURSTCNT <= {4'd0, count};
        DDRAM_ADDR <= fb_ack ? {10'h91,fb_addr} : select_ss ? background_addr
                    : {3'b001, (addr[28:27] + 2'd1), addr[26:3]};
        DDRAM_DIN <= fb_ack ? fb_wdata : select_ss ? {2{sdss_wdata}}
                   : gather ? {mr_wdata, low} : dl_valid ? {4{dl_data}} : {2{data}};
        DDRAM_BE <= start_read || gather || fb_ack ? 8'hff : select_ss ? (sdss_addr[2] ? 8'hf0 : 8'h0f)
                  : dl_valid ? (8'h03 << {dl_addr[2:1], 1'b0})
                  : addr[2] ? {be, 4'd0} : {4'd0, be};
    end
endmodule

// Emit a word per cycle as soon as its 64-bit pair has landed. 'mask' is
// both the wrap mask and the count minus one. A single read picks either half.
module guardian_ddram_return #(parameter integer AW = 2) (
    input wire clk, reset, start, put,
    input wire [AW-1:0] first, mask,
    input wire [63:0] din,
    output reg busy = 0, valid = 0, last = 0,
    output reg [31:0] dout
);
    (* ramstyle = "MLAB, no_rw_check" *) reg [63:0] line [0:(1 << (AW-1))-1];
    reg [AW-1:0] position, remaining, wrap, pairs;
    wire [63:0] pair_data = line[position[AW-1:1]];
    always @(posedge clk) begin
        valid <= 0;
        last <= 0;
        if (reset) busy <= 0;
        else if (start) begin
            busy <= 1;
            position <= first;
            remaining <= mask;
            wrap <= mask;
            pairs <= 0;
        end else if (busy) begin
            if (put) begin
                line[pairs[AW-2:0]] <= din;
                pairs <= pairs + 1'b1;
            end
            if ({1'b0, position[AW-1:1]} < pairs) begin
                valid <= 1;
                dout <= position[0] ? pair_data[63:32] : pair_data[31:0];
                position <= (position + 1'b1) & wrap;
                remaining <= remaining - 1'b1;
                last <= remaining == 0;
                if (remaining == 0) busy <= 0;
            end
        end
    end
endmodule
`default_nettype wire
