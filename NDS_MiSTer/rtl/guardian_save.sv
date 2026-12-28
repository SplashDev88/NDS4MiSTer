// SPDX-License-Identifier: GPL-3.0-or-later
// Stock MiSTer FS slot, one 512-byte block at a time, WIDE=1. A fresh
// cartridge is the only event that replaces the SDRAM save image. The
// shell must keep the DS in reset while loading, including initialization.
`default_nettype none
module guardian_save #(parameter integer TIMEOUT_BITS = 28) (
    input wire clk, reset,
    input wire cart_download, cart_loaded, flush, sv_wr,
    input wire [2:0] save_type,
    input wire [1:0] nand_kind,
    input wire [23:2] nand_changed_addr,
    output wire [20:0] sv_loaded,
    output wire [7:0] save_info,
    output wire loading, busy,
    output reg dirty, fault,

    output wire save_req, save_we,
    output wire [23:2] save_addr,
    output wire [3:0] save_be,
    output wire [31:0] save_wdata,
    input wire save_ack, save_rvalid,
    input wire [31:0] save_rdata,

    output wire sd_rd, sd_wr,
    output wire [31:0] sd_lba,
    input wire sd_ack,
    input wire [7:0] sd_buff_addr,
    input wire [15:0] sd_buff_dout,
    output wire [15:0] sd_buff_din,
    input wire sd_buff_wr, img_mounted, img_readonly,
    input wire [63:0] img_size
);
    // Upstream boot9 uses the file size only as a fallback after its game
    // database. A valid file must match the final chip before any SD write.
    function automatic [2:0] image_type(input [63:0] bytes);
        case (bytes)
            64'd512:     image_type = 1;
            64'd8192:    image_type = 2;
            64'd65536:   image_type = 3;
            64'd131072:  image_type = 4;
            64'd262144:  image_type = 5;
            64'd524288:  image_type = 6;
            64'd1048576: image_type = 7;
            default:     image_type = 0;
        endcase
    endfunction
    function automatic [10:0] last_sector(input [2:0] kind);
        case (kind)
            2: last_sector = 15;
            3: last_sector = 127;
            4: last_sector = 255;
            5: last_sector = 511;
            6: last_sector = 1023;
            7: last_sector = 2047;
            default: last_sector = 0;
        endcase
    endfunction

    localparam [3:0] EMPTY = 0, MOUNT = 1, LOAD_REQ = 2, LOAD_DATA = 3,
        LOAD_END = 4, LOAD_CHECK = 5, FETCH = 6, COPY = 7, FILL = 8, PLAY = 9,
        READ_RAM = 10, READ_WAIT = 11, STORE_REQ = 12, STORE_DATA = 13;
    reg [3:0] state;
    reg [2:0] file_type, writable_type;
    reg mounted, readonly, malformed, flush_q, download_q, changed;
    reg [14:0] sector, store_last, nonempty_last, dirty_first, dirty_last;
    reg [15:0] sectors;
    reg fresh;
    wire is_nand = |nand_kind;
    wire [14:0] capacity_last = nand_kind==2 ? 15'd32767 : nand_kind==1 ? 15'd16383 : 15'd2047;
    wire [14:0] touched = nand_changed_addr[23:9];
    wire [14:0] chip_last = {4'b0,last_sector(save_type)};
    // A known smaller chip may update the prefix only after *every*
    // excess halfword has been seen as erased. Never shrink the file.
    wire padding_ok = sectors > {1'b0,chip_last} && nonempty_last <= chip_last;
    wire migrate = sectors==16 && save_type==3;
    wire compatible = !sectors || padding_ok || migrate;
    wire nand_bad = is_nand && sectors!=0 && sectors!={1'b0,capacity_last}+16'd1;
    wire file_invalid = !mounted || malformed || nand_bad;
    reg [6:0] word_idx;
    reg [8:0] received;
    reg bad_packet, sent_last;
    reg [TIMEOUT_BITS-1:0] timeout;
    wire timed_out = &timeout;
    wire loading_ram = state >= LOAD_REQ && state <= FILL;
    wire storing = state >= READ_RAM && state <= STORE_DATA;
    wire load_packet = state == LOAD_REQ || state == LOAD_DATA || state == LOAD_END;
    assign busy = loading_ram || storing;
    assign loading = cart_download || state == MOUNT || loading_ram;
    // Initialize all unused bytes once. nds_cart must never start its own
    // tail erase on a warm restart, including games with no previous file.
    assign sv_loaded = 21'h100000;
    assign save_info = {4'd0, |file_type, file_type};
    assign sd_lba = {17'd0, sector};
    assign sd_rd = state == LOAD_REQ && !cart_download;
    assign sd_wr = state == STORE_REQ && !cart_download && !img_mounted && !fault;
    assign save_addr = {sector, word_idx};
    assign save_we = state == COPY || state == FILL;
    assign save_req = save_we || state == READ_RAM;
    assign save_be = 4'hf;

    // One sector buffer. The SD producer/consumer never waits on SDRAM.
    // Both directions pass low halfword first. hps_io expects registered
    // reads and keeps sd_ack high for the duration of the packet.
    reg [15:0] lo [0:127], hi [0:127];
    reg [15:0] lo_q, hi_q;
    reg upper_q;
    wire [6:0] index = storing ? sd_buff_addr[7:1] : word_idx;
    wire capture = load_packet && sd_buff_wr;
    always @(posedge clk) begin
        lo_q <= lo[index];
        hi_q <= hi[index];
        upper_q <= sd_buff_addr[0];
        if (state == READ_WAIT && save_rvalid) begin
            lo[word_idx] <= save_rdata[15:0];
            hi[word_idx] <= save_rdata[31:16];
        end else if (capture) begin
            if (sd_buff_addr[0]) hi[sd_buff_addr[7:1]] <= sd_buff_dout;
            else lo[sd_buff_addr[7:1]] <= sd_buff_dout;
        end
    end
    assign sd_buff_din = upper_q ? hi_q : lo_q;
    assign save_wdata = state == FILL ? 32'hffffffff : {hi_q, lo_q};

    always @(posedge clk) begin
        flush_q <= flush;
        download_q <= cart_download && !reset;
        if (reset) begin
            state <= EMPTY;
            file_type <= 0;
            writable_type <= 0;
            sectors <= 0;
            fresh <= 1;
            nonempty_last <= 0;
            dirty_first <= 0;
            dirty_last <= 0;
            store_last <= 0;
            mounted <= 0;
            readonly <= 1;
            malformed <= 0;
            dirty <= 0;
            fault <= 0;
            changed <= 0;
            sector <= 0;
            word_idx <= 0;
            received <= 0;
            timeout <= 0;
            bad_packet <= 0;
            sent_last <= 0;
        end else if (cart_download) begin
            // Main sends img_size then img_mounted before ending download.
            // Explicitly forget the previous file if a mount never arrives.
            state <= MOUNT;
            if (!download_q || img_mounted) begin
                mounted <= img_mounted;
                readonly <= !img_mounted || img_readonly;
                file_type <= img_mounted ? image_type(img_size) : 3'd0;
                sectors <= img_mounted ? img_size[24:9] : 0;
                malformed <= img_mounted && (|img_size[8:0] || img_size > 64'h1000000);
                nonempty_last <= 0;
                writable_type <= 0;
            end
            dirty <= 0;
            fault <= 0;
            changed <= 0;
            sector <= 0;
            word_idx <= 0;
            received <= 0;
            timeout <= 0;
            bad_packet <= 0;
        end else begin
            if (state == LOAD_REQ || state == LOAD_DATA || state == STORE_REQ || state == STORE_DATA)
                timeout <= timeout + 1'b1;
            else timeout <= 0;
            if (capture) begin
                received <= received + 1'b1;
                if (sd_buff_dout != 16'hffff) nonempty_last <= sector;
                if (received != {1'b0, sd_buff_addr}) bad_packet <= 1;
            end
            if (sv_wr && (state == PLAY || storing)) dirty <= 1;
            if (sv_wr && storing) changed <= 1;
            if (sv_wr && is_nand) begin
                if (!dirty || touched < dirty_first) dirty_first <= touched;
                if (!dirty || touched > dirty_last) dirty_last <= touched;
            end

            case (state)
                MOUNT: if (cart_loaded) begin
                    fault <= file_invalid || readonly;
                    fresh <= !sectors;
                    state <= !file_invalid && sectors!=0 ? LOAD_REQ : FILL;
                end
                LOAD_REQ: if (sd_ack) state <= LOAD_DATA;
                LOAD_DATA: if (!sd_ack) state <= LOAD_END;
                LOAD_END: state <= LOAD_CHECK; // allow the last delayed sd_buff_wr
                LOAD_CHECK: begin
                    if (bad_packet || received != 9'd256) begin
                        fault <= 1;
                        sector <= 0;
                        state <= FILL;
                    end else if (!is_nand && sector>15'd2047) begin
                        // Verify oversize images without addressing beyond
                        // the 1 MiB SPI RAM. Non-FF bytes disallow writeback.
                        if (nonempty_last>15'd2047) fault<=1;
                        if ({1'b0,sector}+16'd1==sectors) state<=PLAY;
                        else begin sector<=sector+1'b1; state<=LOAD_REQ; end
                    end else state <= FETCH;
                    received <= 0;
                end
                FETCH: state <= COPY;
                COPY, FILL: if (save_ack) begin
                    word_idx <= word_idx + 1'b1;
                    if (&word_idx) begin
                        sector <= sector + 1'b1;
                        if (state==COPY && {1'b0,sector}+16'd1 < sectors) state<=LOAD_REQ;
                        else if (sector==capacity_last) state<=PLAY;
                        else state <= FILL;
                    end else if (state == COPY) state <= FETCH;
                end
                PLAY: if (!is_nand && save_type!=0 && !compatible) fault<=1;
                else if (flush && !flush_q && dirty && cart_loaded && !img_mounted) begin
                    if (!mounted || readonly || fault || (!is_nand && (save_type == 0 ||
                        (writable_type != 0 && save_type != writable_type)))) begin
                        fault <= 1;
                    end else begin
                        writable_type <= save_type;
                        // Main creates and grows a new file starting at LBA
                        // zero. Later NAND commits only span changed sectors.
                        sector <= is_nand && !fresh ? dirty_first : 15'd0;
                        store_last <= is_nand ? (fresh ? capacity_last : dirty_last) : chip_last;
                        word_idx <= 0;
                        changed <= sv_wr;
                        state <= READ_RAM;
                    end
                end
                READ_RAM: if (save_ack) state <= READ_WAIT;
                READ_WAIT: if (save_rvalid) begin
                    word_idx <= word_idx + 1'b1;
                    if (&word_idx) begin
                        state <= STORE_REQ;
                        sent_last <= 0;
                    end else state <= READ_RAM;
                end
                STORE_REQ: if (sd_ack) state <= STORE_DATA;
                STORE_DATA: begin
                    if (sd_ack && &sd_buff_addr) sent_last <= 1;
                    if (!sd_ack) begin
                        if (!sent_last) begin
                            fault <= 1;
                            state <= PLAY;
                        end else if (sector == store_last) begin
                            state <= PLAY;
                            fresh <= 0;
                            dirty <= changed || sv_wr;
                        end else begin
                            sector <= sector + 1'b1;
                            state <= READ_RAM;
                        end
                    end
                end
                default: state <= EMPTY;
            endcase

            // A new mount unrelated to this download invalidates the target.
            // Never write to it. A short or timed-out load starts blank.
            if ((img_mounted && state != EMPTY) || timed_out) begin
                fault <= 1;
                if (storing) begin
                    state <= PLAY;
                    dirty <= 1;
                end else if (loading_ram) begin
                    state <= FILL;
                    sector <= 0;
                    word_idx <= 0;
                end
            end
        end
    end
endmodule
// Use the same two-second quiet window after every write, including writes
// made during a previous flush. Never start on the cycle a new write arrives.
module guardian_autosave #(parameter integer QUIET_BITS = 27) (
    input wire clk_sys, reset_ds, dirty, sv_wr, busy, state_busy, fw_boot, save_fault,
    output wire flush
);
    reg [QUIET_BITS-1:0] quiet = 0;
    wire eligible = dirty && !sv_wr && !busy && !state_busy &&
                    !reset_ds && !fw_boot && !save_fault;
    always @(posedge clk_sys) begin
        if (!eligible) quiet <= 0;
        else if (!(&quiet)) quiet <= quiet + 1'b1;
    end
    assign flush = eligible && &quiet;
endmodule
`default_nettype wire
