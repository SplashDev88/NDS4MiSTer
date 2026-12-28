// SPDX-License-Identifier: GPL-3.0-or-later
// Two DS displays, triple-buffered in DDR3. Each frame has a row-major and
// column-major copy, so even rotated video only needs aligned linear reads.
`default_nettype none
module guardian_framebuffer (
    input wire clk_sys, reset_ds,
    input wire px_valid, px_eng, disp_swap, line_start,
    input wire [7:0] px_line, px_x,
    input wire [8:0] vcount,
    input wire [17:0] px_rgb,
    input wire frame_swap, fetch, fetch_transpose, fetch_bank,
    input wire [7:0] fetch_line_main, fetch_line_touch,
    input wire rd_bank, rd_screen,
    input wire [7:0] rd_x,
    output wire [17:0] rd_rgb,
    output reg frame_ready = 0, fetch_busy = 0, frame_error = 0,

    output wire fb_req, fb_we,
    output wire [18:0] fb_addr,
    output wire [63:0] fb_wdata,
    input wire fb_ack, fb_rvalid,
    input wire [63:0] fb_rdata
);
    // Latch POWCNT1 swap on the first pixel of each DS line for both engines.
    // One 8-row strip fills while the other is drained in both orientations.
    reg [7:0] last_line = 255;
    reg last_swap;
    wire bottom = px_eng == (px_line == last_line ? last_swap : disp_swap);
    wire capture = px_valid && px_line < 192 && !reset_ds;
    (* ramstyle = "M10K, no_rw_check" *) reg [17:0] strips [0:8191];
    reg [31:0] present = 0;
    // Line N is produced during N and N+1. Drain starting three lines after
    // the final line of each strip, with six DS lines until the first reuse.
    wire launch = line_start && vcount >= 10 && vcount <= 194 && vcount[2:0] == 2;
    wire [4:0] next_strip = vcount[7:3] - 5'd1;
    always @(posedge clk_sys) begin
        if (capture) strips[{px_line[3],bottom,px_line[2:0],px_x}] <= px_rgb;
        if (reset_ds) begin
            last_line <= 255;
            present <= 0;
        end else begin
            if (launch) begin
                if (next_strip[0]) present[31:16] <= 0;
                else present[15:0] <= 0;
            end
            if (capture) begin
                if (px_line != last_line) last_swap <= disp_swap;
                last_line <= px_line;
                if (px_x == 255) present[{px_line[3],bottom,px_line[2:0]}] <= 1;
            end
        end
    end

    localparam [1:0] IDLE = 0, LOW = 1, HIGH = 2, SEND = 3;
    reg [1:0] state = IDLE;
    reg [4:0] strip;
    reg [11:0] pair_idx;
    reg [15:0] row_valid;
    wire [15:0] completed = next_strip[0] ? present[31:16] : present[15:0];
    // nds_disp can explicitly skip both BG jobs on a deadline miss.
    // Select one completed adjacent row from the same strip for that
    // pair only. The mask tracks completion, independent of pixel colour.
    // Real black rows and single-screen blanks must remain intact.
    reg [2:0] source_y [0:7];
    wire [7:0] both = completed[15:8] & completed[7:0];
    wire [7:0] neither = ~(completed[15:8] | completed[7:0]);
    always @(posedge clk_sys) if (launch) begin
        for (integer i=0; i<8; i=i+1) begin
            if (neither[i] && i>0 && both[(i+7)%8]) source_y[i] <= 3'(i-1);
            else if (neither[i] && i<7 && both[(i+1)%8]) source_y[i] <= 3'(i+1);
            else source_y[i] <= i[2:0];
        end
    end
    wire trans = pair_idx[11], screen = pair_idx[10];
    wire second = state != LOW;
    wire [2:0] sy = trans ? {pair_idx[1:0],second} : pair_idx[9:7];
    wire [7:0] sx = trans ? pair_idx[9:2] : {pair_idx[6:0],second};
    wire [2:0] src_y = source_y[sy];
    reg [17:0] strip_q, low_pixel;
    reg valid_q;
    always @(posedge clk_sys) begin
        strip_q <= strips[{strip[0],screen,src_y,sx}];
        valid_q <= row_valid[{screen,src_y}];
    end
    wire [17:0] pixel = valid_q ? strip_q : 18'd0;
    // Preserve the original row coverage for board diagnostics in the
    // unused upper bits. Only bits 35:0 feed the display.
    assign fb_wdata = {12'd0,row_valid,pixel,low_pixel};
    wire write_take = fb_ack && fb_we;
    wire overlap = capture && state != IDLE && px_line[3] == strip[0];
    wire overrun = (launch && state != IDLE) || overlap;
    reg drop = 1;
    always @(posedge clk_sys) begin
        if (reset_ds) begin
            state <= IDLE;
            drop <= 1;
        end else if (launch) begin
            if (next_strip == 0) drop <= 0;
            else if (state != IDLE) drop <= 1;
            strip <= next_strip;
            row_valid <= completed;
            pair_idx <= 0;
            state <= LOW;
        end else begin
            if (overlap) drop <= 1;
            case (state)
                LOW: state <= HIGH;
                HIGH: begin low_pixel <= pixel; state <= SEND; end
                SEND: if (write_take) begin
                    state <= &pair_idx ? IDLE : LOW;
                    pair_idx <= pair_idx + 1'b1;
                end
                default: state <= IDLE;
            endcase
        end
    end

    // Hold the displayed slot at VS for the entire scan. If DS runs ahead,
    // replace the previous pending slot and keep the most recent full frame.
    reg [1:0] writer = 1, display_slot = 0, pending;
    reg pending_valid = 0;
    // At launch the output raster free-runs until the first DS line zero.
    // Swapping earlier could queue a line read immediately before the
    // display counters relock, colliding with the new frame's first fetch.
    reg aligned = 0;
    wire swap = frame_swap && pending_valid && aligned;
    wire [1:0] selected_slot = swap ? pending : display_slot;
    wire publish = write_take && &pair_idx && strip == 23 && !drop && !overrun;
    always @(posedge clk_sys) begin
        if (reset_ds) begin
            writer <= 1;
            display_slot <= 0;
            pending_valid <= 0;
            frame_ready <= 0;
            aligned <= 0;
        end else begin
            if (line_start && vcount == 0) aligned <= 1;
            if (swap) begin
                display_slot <= pending;
                frame_ready <= 1;
                pending_valid <= 0;
            end
            if (publish) begin
                pending <= writer;
                pending_valid <= 1;
                writer <= 2'd3 - writer - selected_slot;
            end
        end
    end

    // Store two independent pairs of display lines. Each H row contains
    // 128 words, each V column 96 words. Unused words stay outside the scan.
    (* ramstyle = "M10K, no_rw_check" *) reg [35:0] lines [0:511];
    reg [1:0] bank_valid = 0;
    reg [35:0] rd_pair;
    reg rd_hi, rd_valid;
    reg [1:0] read_slot;
    reg bank, vertical;
    reg [7:0] main_line, touch_line;
    reg [5:0] issued;
    reg [7:0] received;
    reg [4:0] gap;
    wire [4:0] bursts = vertical ? 5'd12 : 5'd16;
    wire read_touch = issued >= {1'b0,bursts};
    wire [4:0] chunk = issued[4:0] - (read_touch ? bursts : 5'd0);
    wire [7:0] line_num = read_touch ? touch_line : main_line;
    wire ret_touch = received >= {bursts,3'd0};
    wire [7:0] ret_offset = received - (ret_touch ? {bursts,3'd0} : 8'd0);
    wire ret_last = received == (vertical ? 8'd191 : 8'd255);
    // Limit response queue pressure on DS memory. Issue at most two reads
    // ahead and space the requests by 24 clocks (32 bursts in 768 clocks).
    wire read_wanted = fetch_busy && issued < {bursts,1'b0} && gap == 0
                       && issued < {1'b0,received[7:3]} + 6'd2;
    always @(posedge clk_sys) begin
        if (fb_rvalid && fetch_busy)
            lines[{bank,ret_touch,ret_offset[6:0]}] <= fb_rdata[35:0];
        rd_pair <= lines[{rd_bank,rd_screen,rd_x[7:1]}];
        rd_hi <= rd_x[0];
        rd_valid <= bank_valid[rd_bank] && !reset_ds;
    end
    assign rd_rgb = !rd_valid ? 18'd0 : rd_hi ? rd_pair[35:18] : rd_pair[17:0];
    always @(posedge clk_sys) begin
        if (reset_ds) begin
            fetch_busy <= 0;
            bank_valid <= 0;
            frame_error <= 0;
        end else begin
            if (overrun || (fetch && fetch_busy)) frame_error <= 1;
            if (fb_ack && !fb_we) begin
                issued <= issued + 1'b1;
                gap <= 23;
            end else if (gap != 0) gap <= gap - 1'b1;
            if (fb_rvalid && fetch_busy) begin
                received <= received + 1'b1;
                if (ret_last) begin
                    fetch_busy <= 0;
                    bank_valid[bank] <= 1;
                end
            end
            if (fetch) begin
                bank_valid[fetch_bank] <= 0;
                if (!fetch_busy && (frame_ready || swap)) begin
                    fetch_busy <= 1;
                    bank <= fetch_bank;
                    main_line <= fetch_line_main;
                    touch_line <= fetch_line_touch;
                    vertical <= fetch_transpose;
                    read_slot <= selected_slot;
                    issued <= 0;
                    received <= 0;
                    gap <= 0;
                end
            end
        end
    end

    // Word address: slot, orientation, physical panel, line, pair along line.
    wire [18:0] wr_addr = trans
        ? {writer,1'b1,screen,pair_idx[9:2],strip,pair_idx[1:0]}
        : {writer,1'b0,screen,strip,pair_idx[9:0]};
    wire [18:0] read_addr = {read_slot,vertical,read_touch,line_num,chunk[3:0],3'd0};
    assign fb_req = !reset_ds && (read_wanted || state == SEND);
    assign fb_we = state == SEND && !read_wanted;
    assign fb_addr = read_wanted ? read_addr : wr_addr;
endmodule
`default_nettype wire
