// SPDX-License-Identifier: GPL-3.0-or-later
// GuardianSoul v0.6.0 ss.bin owns CPU state, memory packing and restoration.
// Slot one in stock MiSTer Main is [counter, 32-bit word count, payload...]
// at byte 0x26000000. Only increment the counter after the complete, checked
// NDSS image and length are visible. Main polls this, without a disk ack.
`default_nettype none
module guardian_state #(parameter integer WAIT_BITS = 29) (
    input wire clk_sys, reset_ds, cart_download, running, busy,
    input wire [10:0] ps2_key,
    input wire state_save, state_load, osd_open,
    input wire [1:0] state_policy, // 0 immediately, 1 next OSD open, 2 RAM only
    output wire state_busy,
    output reg state_fault = 0,

    output wire ss_start, ss_load, ss_gone,
    input wire sst_ack, sst_busy, sst_ok, sst_err, ss_prog,
    input wire [11:0] ss_pages,

    // One request held until ack. For reads, wait for a separate rvalid.
    output wire sdss_req, sdss_we,
    output wire [22:2] sdss_addr,
    output wire [31:0] sdss_wdata,
    input wire sdss_ack, sdss_rvalid,
    input wire [31:0] sdss_rdata,
    output wire vmss_req, vmss_we,
    output wire [21:2] vmss_addr,
    output wire [31:0] vmss_wdata,
    input wire vmss_ack, vmss_rvalid,
    input wire [31:0] vmss_rdata
);
    // Latch a decision on the first F1 make. Repeats, releasing Alt
    // first and chords with Shift, Control or Meta cannot trigger a load.
    reg key_q = 0, f1 = 0, save_q = 0, load_q = 0, osd_q = 0;
    reg [1:0] alt = 0;
    reg [5:0] modifier = 0;
    wire event_key = ps2_key[10] != key_q;
    wire shortcut = event_key && ps2_key[9:0] == 10'h205 &&
                    !f1 && !osd_open && modifier == 0;
    wire save_now = (state_save && !save_q) || (shortcut && |alt);
    wire load_now = (state_load && !load_q) || (shortcut && !alt);
    always @(posedge clk_sys) begin
        save_q <= state_save;
        load_q <= state_load;
        osd_q <= osd_open;
        key_q <= ps2_key[10];
        if (event_key) begin
            case (ps2_key[8:0])
                9'h005: f1 <= ps2_key[9];
                9'h011: alt[0] <= ps2_key[9];
                9'h111: alt[1] <= ps2_key[9];
                9'h012: modifier[0] <= ps2_key[9];
                9'h059: modifier[1] <= ps2_key[9];
                9'h014: modifier[2] <= ps2_key[9];
                9'h114: modifier[3] <= ps2_key[9];
                9'h11f: modifier[4] <= ps2_key[9];
                9'h127: modifier[5] <= ps2_key[9];
                default: ;
            endcase
        end
        if (reset_ds || cart_download) begin
            alt <= 0;
            modifier <= 0;
            f1 <= 0;
        end
    end

    localparam [4:0] IDLE=0, TRAP=1, ACK=2, RESULT=3, COUNTER=4, SERIAL=5,
        INVALIDATE=6, LENGTH=7, SIZE=8, FETCH=9, DATA=10, STORE=11,
        VERIFY=12, DRAIN=13, BARRIER=14, COMMIT=15, PUBLISH=16, FAILED=17;
    reg [4:0] state = IDLE;
    reg loading = 0, local_slot = 0, pending = 0, opened = 0;
    reg [WAIT_BITS-1:0] age = 0;
    reg [20:0] words = 0, used = 0;
    reg [19:0] index = 0;
    reg [31:0] data = 0, serial = 0, checksum = 0, expected = 0;
    wire aborting = reset_ds || cart_download;
    wire waiting = state == ACK || state == RESULT;
    wire expired = waiting && !ss_prog && &age;
    wire allowed = running && !busy && !sst_busy && !ss_prog;
    assign state_busy = state != IDLE;
    assign ss_start = !aborting && state == TRAP && !loading;
    assign ss_load = !aborting && state == TRAP && loading;
    assign ss_gone = aborting || expired;

    wire [20:0] current = {1'b0,index};
    wire [20:0] next_word = current + 21'd1;
    wire [31:0] source = loading ? sdss_rdata : vmss_rdata;
    wire source_valid = loading ? sdss_rvalid : vmss_rvalid;
    wire [31:0] rounded = source + 32'd2047;
    // ss9.c writes six header words and data beginning at offset 0x800.
    // Never export unused SDRAM, including the final page's padding.
    wire padding = (index >= 6 && index < 512) || (index >= 512 && current >= used);
    assign sdss_we = state == INVALIDATE || state == COMMIT ||
                     state == PUBLISH || (state == STORE && !loading);
    assign sdss_req = !aborting && (sdss_we || state == COUNTER ||
                      state == LENGTH || (state == FETCH && loading));
    assign sdss_addr = state == COUNTER || state == PUBLISH ? 21'd0 :
                       state == INVALIDATE || state == COMMIT || state == LENGTH ?
                       21'd1 : current + 21'd2;
    assign sdss_wdata = state == INVALIDATE ? 32'd0 :
                        state == COMMIT ? {11'd0,words} :
                        state == PUBLISH ? serial : data;
    assign vmss_we = state == STORE && loading;
    assign vmss_req = !aborting && (vmss_we || state == DRAIN ||
                      (state == FETCH && !loading));
    assign vmss_addr = index;
    assign vmss_wdata = data;

    always @(posedge clk_sys) begin
        if (!waiting || ss_prog) age <= 0;
        else age <= age + 1'b1;
        if (state_policy != 1) begin pending <= 0; opened <= 0; end
        else if (pending && osd_open && !osd_q) opened <= 1;
        if (aborting) begin
            state <= IDLE;
            state_fault <= 0;
            age <= 0;
            // Keep a completed RAM slot across a soft DS reset. A new
            // cartridge must never see the previous cartridge's slot.
            if (cart_download) begin
                local_slot <= 0;
                pending <= 0;
                opened <= 0;
            end
        end else if (expired) state <= FAILED;
        else case (state)
            IDLE: begin
                index <= 0;
                checksum <= 0;
                if (save_now || load_now) begin
                    state_fault <= 0;
                    loading <= load_now;
                    if (!allowed || (save_now && load_now)) state_fault <= 1;
                    else if (save_now) begin
                        local_slot <= 0;
                        pending <= 0;
                        opened <= 0;
                        state <= TRAP;
                    end else if (local_slot) state <= TRAP;
                    else if (state_policy[1]) state_fault <= 1;
                    else state <= LENGTH;
                end else if (allowed && pending && opened && state_policy == 1) begin
                    pending <= 0;
                    opened <= 0;
                    loading <= 0;
                    state <= COUNTER;
                end
            end
            TRAP: state <= ACK;
            ACK: if (sst_ack) state <= RESULT;
            RESULT: if (!sst_busy) begin
                if (!sst_ok || sst_err) state <= FAILED;
                else if (loading) begin
                    local_slot <= 1;
                    state <= IDLE;
                end else if (ss_pages == 0 || ss_pages > 2048) state <= FAILED;
                else begin
                    words <= {ss_pages,9'd0};
                    local_slot <= 1;
                    pending <= state_policy == 1;
                    state <= state_policy == 0 ? COUNTER : IDLE;
                end
            end

            // Read Main's current counter, including its initial FFFFFFFF.
            // Leave the old counter unchanged while replacing the payload.
            COUNTER: if (sdss_ack) state <= SERIAL;
            SERIAL: if (sdss_rvalid) begin
                serial <= sdss_rdata + 1'b1;
                state <= INVALIDATE;
            end
            INVALIDATE: if (sdss_ack) state <= FETCH;
            LENGTH: if (sdss_ack) state <= SIZE;
            SIZE: if (sdss_rvalid) begin
                if (sdss_rdata == 0 || sdss_rdata > 32'h100000 || |sdss_rdata[8:0])
                    state <= FAILED;
                else begin
                    words <= sdss_rdata[20:0];
                    state <= FETCH;
                end
            end

            // Transfer in ascending word order. Verify the format and the
            // rotate-XOR checksum used by ss9.c before either publication
            // or an ARM load trap. The ARM handler checks the game ID.
            FETCH: if (loading ? sdss_ack : vmss_ack) state <= DATA;
            DATA: if (source_valid) begin
                data <= padding ? 32'd0 : source;
                state <= STORE;
                case (index)
                    0: if (source != 32'h5353444e) state <= FAILED;
                    1: if (source == 0 || source > 3) state <= FAILED;
                    2: begin
                        used <= source[22:2];
                        if (source <= 32'hc800 || source > 32'h400000 ||
                            |source[4:0] || rounded[22:11] != words[20:9]) state <= FAILED;
                    end
                    3: expected <= source;
                    default: if (index >= 512 && current < used)
                        checksum <= {checksum[30:0],checksum[31]} ^ source;
                endcase
            end
            STORE: if (loading ? vmss_ack : sdss_ack) begin
                if (next_word == words) state <= VERIFY;
                else begin index <= next_word[19:0]; state <= FETCH; end
            end
            VERIFY: if (checksum != expected) state <= FAILED;
                    else state <= loading ? DRAIN : COMMIT;
            // xport accepts posted writes. Read back the last word on
            // that same port before handing the image to the DS CPUs.
            DRAIN: if (vmss_ack) state <= BARRIER;
            BARRIER: if (vmss_rvalid)
                state <= vmss_rdata == data ? TRAP : FAILED;
            COMMIT: if (sdss_ack) state <= PUBLISH;
            PUBLISH: if (sdss_ack) state <= IDLE;
            default: begin
                state_fault <= 1;
                local_slot <= 0;
                pending <= 0;
                opened <= 0;
                state <= IDLE;
            end
        endcase
    end
endmodule
`default_nettype wire
