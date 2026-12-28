// SPDX-License-Identifier: GPL-3.0-or-later
// Clock-aware reconstruction of the GuardianSoul SPU's 32.728498-kHz stereo stream
// onto MiSTer's 48-kHz audio clock.  One serialized multiplier handles both
// channels; source-event capture and all sample memory ownership are explicit.
module nds_audio_polyphase_fir #(
    parameter integer AUDIO_CLOCKS_PER_OUTPUT = 512,
    parameter logic [31:0] PHASE_INCREMENT = 32'hAE8D4F30,
    parameter COEFFICIENT_FILE = "rtl/nds_audio_polyphase_q15.hex"
) (
    input  logic               source_clock,
    input  logic               source_reset,
    input  logic               source_valid,
    input  logic signed [15:0] source_left,
    input  logic signed [15:0] source_right,

    input  logic               audio_clock,
    input  logic               rate96,
    input  logic               audio_reset,
    output logic signed [15:0] audio_left,
    output logic signed [15:0] audio_right,
    output logic               output_valid,
    output logic               overflow_fault,
    output logic               underrun_fault,
    output logic [6:0]         available_samples,
    output logic               overrun_event, underrun_event, clip_event, rail_event
);
    localparam integer TAPS = 32;
    localparam integer PHASES = 32;
    localparam integer RING_DEPTH = 64;
    localparam integer START_LEVEL = 40;
    localparam integer TICK_WIDTH = $clog2(AUDIO_CLOCKS_PER_OUTPUT);

    // Source side: latch one complete stereo pair and change an event toggle.
    // The pair remains stable for roughly 30.55 us, far beyond the destination
    // synchronizer's settling interval.
    logic [31:0] source_pair_hold;
    logic source_event_toggle;
    always_ff @(posedge source_clock or posedge source_reset) begin
        if (source_reset) begin
            source_pair_hold <= '0;
            source_event_toggle <= 1'b0;
        end else if (source_valid) begin
            source_pair_hold <= {source_right, source_left};
            source_event_toggle <= ~source_event_toggle;
        end
    end

    // Destination side CDC.  Event detection is deliberately one synchronizer
    // stage later than the data bus so the multi-bit pair is stable when taken.
    (* ASYNC_REG = "TRUE" *) logic event_meta, event_sync;
    (* ASYNC_REG = "TRUE" *) logic [31:0] pair_meta, pair_sync;
    logic event_settled, event_seen;

    logic [TICK_WIDTH-1:0] output_divider;
    wire output_tick = output_divider == (rate96 ?
        AUDIO_CLOCKS_PER_OUTPUT / 2 - 1 : AUDIO_CLOCKS_PER_OUTPUT - 1);

    (* ramstyle = "M10K, no_rw_check" *) logic [31:0] sample_memory [0:RING_DEPTH-1];
    (* romstyle = "M10K" *) logic signed [15:0] coefficient_memory [0:PHASES*TAPS-1];
    initial $readmemh(COEFFICIENT_FILE, coefficient_memory);

    logic [5:0] write_pointer;
    logic [5:0] window_base;

    logic primed;

    typedef enum logic [1:0] {
        MAC_IDLE,
        MAC_READ,
        MAC_LEFT,
        MAC_RIGHT
    } mac_state_t;
    mac_state_t mac_state;

    logic [4:0] tap_index;
    logic [4:0] phase_index;
    logic [5:0] base_snapshot;
    logic [31:0] history_word;
    logic signed [15:0] coefficient_word;
    logic signed [39:0] accumulator_left;
    logic signed [39:0] accumulator_right;
    logic [31:0] phase_accumulator;

    // There is intentionally one multiplication operator.  MAC_LEFT and
    // MAC_RIGHT serialize the channels so Quartus can map this datapath to a
    // single DSP rather than infer one multiplier per channel.
    wire signed [15:0] selected_sample = mac_state == MAC_LEFT ?
        $signed(history_word[15:0]) : $signed(history_word[31:16]);
    (* multstyle = "dsp" *) wire signed [31:0] selected_product =
        $signed(selected_sample) * $signed(coefficient_word);
    wire signed [39:0] extended_product =
        {{8{selected_product[31]}}, selected_product};
    wire signed [39:0] next_accumulator_right =
        accumulator_right + extended_product;
    // Independent PLLs are close to nominal, but not locked to each other.
    // A bounded correction outside a 5-pair dead band avoids eventual slips.
    wire [31:0] trimmed = available_samples > 42 ? PHASE_INCREMENT + 32'h00200000 :
                         available_samples < 38 ? PHASE_INCREMENT - 32'h00200000 :
                                                  PHASE_INCREMENT;
    wire [32:0] next_phase =
        {1'b0, phase_accumulator} + {1'b0, rate96 ? trimmed >> 1 : trimmed};

    wire source_event = event_settled != event_seen;
    wire output_complete =
        mac_state == MAC_RIGHT && tap_index == TAPS - 1;
    wire consume_sample = output_complete && next_phase[32];
    wire accept_source = source_event &&
        (available_samples < RING_DEPTH || consume_sample);

    function automatic logic signed [15:0] saturate_q15(
        input logic signed [39:0] accumulator
    );
        logic signed [40:0] adjusted;
        logic signed [40:0] scaled;
        begin
            // Round to nearest, with exact negative integers left unchanged.
            adjusted = {accumulator[39], accumulator} +
                (accumulator[39] ? 41'sd16383 : 41'sd16384);
            scaled = adjusted >>> 15;
            if (scaled > 41'sd32767)
                saturate_q15 = 16'sh7fff;
            else if (scaled < -41'sd32768)
                saturate_q15 = 16'sh8000;
            else
                saturate_q15 = scaled[15:0];
        end
    endfunction

    // Count source rails separately from overshoots in the FIR. Thresholds
    // include the same round-to-nearest step as saturate_q15.
    function automatic logic clips(input logic signed [39:0] a);
        clips = a >= 40'sd1073725440 || a <= -40'sd1073758208;
    endfunction
    assign overrun_event = source_event && !accept_source;
    assign underrun_event = output_tick && (mac_state != MAC_IDLE ||
                              (primed && available_samples < TAPS));
    assign clip_event = output_complete &&
        (clips(accumulator_left) || clips(next_accumulator_right));
    assign rail_event = source_event &&
        (pair_sync[15:0] == 16'h8000 || pair_sync[15:0] == 16'h7fff ||
         pair_sync[31:16] == 16'h8000 || pair_sync[31:16] == 16'h7fff);

    always_ff @(posedge audio_clock or posedge audio_reset) begin
        if (audio_reset) begin
            event_meta <= 1'b0;
            event_sync <= 1'b0;
            pair_meta <= '0;
            pair_sync <= '0;
            event_settled <= 1'b0;
            event_seen <= 1'b0;
            output_divider <= '0;
            write_pointer <= '0;
            window_base <= '0;
            available_samples <= '0;
            primed <= 1'b0;
            mac_state <= MAC_IDLE;
            tap_index <= '0;
            phase_index <= '0;
            base_snapshot <= '0;
            history_word <= '0;
            coefficient_word <= '0;
            accumulator_left <= '0;
            accumulator_right <= '0;
            phase_accumulator <= '0;
            audio_left <= '0;
            audio_right <= '0;
            output_valid <= 1'b0;
            overflow_fault <= 1'b0;
            underrun_fault <= 1'b0;
        end else begin
            event_meta <= source_event_toggle;
            event_sync <= event_meta;
            pair_meta <= source_pair_hold;
            pair_sync <= pair_meta;
            event_settled <= event_sync;
            event_seen <= event_settled;
            output_valid <= 1'b0;

            if (output_tick)
                output_divider <= '0;
            else
                output_divider <= output_divider + 1'b1;

            if (source_event && !accept_source)
                overflow_fault <= 1'b1;

            if (accept_source) begin
                sample_memory[write_pointer] <= pair_sync;
                write_pointer <= write_pointer + 1'b1;
            end

            if (consume_sample)
                window_base <= window_base + 1'b1;

            case ({accept_source, consume_sample})
                2'b10: available_samples <= available_samples + 1'b1;
                2'b01: available_samples <= available_samples - 1'b1;
                default: available_samples <= available_samples;
            endcase

            case (mac_state)
                MAC_IDLE: begin
                    if (output_tick) begin
                        if ((!primed && available_samples >= START_LEVEL) ||
                            (primed && available_samples >= TAPS)) begin
                            primed <= 1'b1;
                            base_snapshot <= window_base;
                            phase_index <= phase_accumulator[31:27];
                            tap_index <= '0;
                            accumulator_left <= '0;
                            accumulator_right <= '0;
                            mac_state <= MAC_READ;
                        end else if (primed) begin
                            // Stop a stalled source from holding a nonzero DC
                            // value. Discard the incomplete window and re-prime.
                            underrun_fault <= 1'b1;
                            primed <= 1'b0;
                            audio_left <= '0;
                            audio_right <= '0;
                            phase_accumulator <= '0;
                            window_base <= write_pointer;
                            available_samples <= accept_source ? 7'd1 : 7'd0;
                        end
                    end
                end

                MAC_READ: begin
                    history_word <= sample_memory[base_snapshot + tap_index];
                    coefficient_word <= coefficient_memory[
                        {phase_index, tap_index}];
                    mac_state <= MAC_LEFT;
                end

                MAC_LEFT: begin
                    accumulator_left <= accumulator_left +
                        extended_product;
                    mac_state <= MAC_RIGHT;
                end

                MAC_RIGHT: begin
                    if (tap_index == TAPS - 1) begin
                        audio_left <= saturate_q15(accumulator_left);
                        audio_right <= saturate_q15(next_accumulator_right);
                        output_valid <= 1'b1;
                        phase_accumulator <= next_phase[31:0];
                        mac_state <= MAC_IDLE;
                    end else begin
                        accumulator_right <= next_accumulator_right;
                        tap_index <= tap_index + 1'b1;
                        mac_state <= MAC_READ;
                    end
                end

                default: mac_state <= MAC_IDLE;
            endcase

            if (output_tick && mac_state != MAC_IDLE)
                underrun_fault <= 1'b1;
        end
    end

`ifndef SYNTHESIS
    initial begin
        if (AUDIO_CLOCKS_PER_OUTPUT < TAPS * 3 + 4)
            $fatal(1, "audio FIR needs at least %0d clocks per output",
                TAPS * 3 + 4);
    end
`endif
endmodule

// The GuardianSoul engine asserts audio_valid once both channels are final.
// No memory accesses or backpressure from the audio output to the DS.
module guardian_audio (
    input wire clk_sys, clk_audio, reset_ds, rate96,
    input wire [15:0] audio_l, audio_r, snd_wait_max,
    input wire audio_valid, snapshot,
    input wire [31:0] snd_late,
    output wire [15:0] out_l, out_r,
    output reg [63:0] audio_stats
);
    // Assert mute immediately, release in the destination clock domain.
    (* ASYNC_REG = "TRUE" *) reg [2:0] reset_pipe = 3'b111;
    (* ASYNC_REG = "TRUE" *) reg [1:0] rate_pipe = 0;
    reg rate_q = 0;
    always @(posedge clk_audio or posedge reset_ds)
        if (reset_ds) reset_pipe <= 3'b111;
        else reset_pipe <= reset_pipe >> 1;
    always @(posedge clk_audio) begin
        rate_pipe <= {rate_pipe[0],rate96};
        rate_q <= rate_pipe[1];
    end
    wire mute = reset_pipe[0];
    wire [6:0] level;
    wire pair_ready, overflow, underflow, clip, rail;
    // On rate changes reset both sides of the source event crossing so
    // the first post-change output contains only fresh stereo pairs.
    wire rate_change = rate_q != rate_pipe[1];
    (* ASYNC_REG = "TRUE" *) reg [2:0] restart = 3'b111;
    always @(posedge clk_sys or posedge rate_change)
        if (rate_change) restart <= 3'b111;
        else restart <= restart >> 1;
    nds_audio_polyphase_fir fir (
        .source_clock(clk_sys), .source_reset(reset_ds || restart[0]),
        .source_valid(audio_valid), .source_left(audio_l), .source_right(audio_r),
        .audio_clock(clk_audio), .audio_reset(mute || rate_change),
        .rate96(rate_q), .audio_left(out_l), .audio_right(out_r),
        .output_valid(pair_ready), .overflow_fault(), .underrun_fault(),
        .available_samples(level), .overrun_event(overflow),
        .underrun_event(underflow), .clip_event(clip), .rail_event(rail)
    );

    // BCD counters saturate rather than wrapping past a fault.
    function automatic [7:0] inc(input [7:0] n);
        if (n == 8'h99) inc = n;
        else if (n[3:0] == 9) inc = {n[7:4]+1'b1,4'd0};
        else inc = n + 1'b1;
    endfunction
    function automatic [7:0] bcd(input [6:0] n);
        integer i;
        begin
            bcd = 0;
            for (i=6; i>=0; i=i-1) begin
                if (bcd[3:0]>=5) bcd[3:0] = bcd[3:0]+4'd3;
                bcd = {bcd[6:0],n[i]};
            end
        end
    endfunction
    reg [7:0] under_count, over_count, clip_count, rail_count;
    wire [15:0] left_abs = out_l[15] ? ~out_l : out_l;
    wire [15:0] right_abs = out_r[15] ? ~out_r : out_r;
    wire [5:0] amplitude = left_abs > right_abs ? left_abs[14:9] : right_abs[14:9];
    reg [5:0] peak;
    // Each VBlank requests a snapshot, read on the following VBlank.
    // The published data is held for a full frame between updates.
    reg request;
    (* ASYNC_REG = "TRUE" *) reg [2:0] sync_req;
    reg [47:0] published;
    (* ASYNC_REG = "TRUE" *) reg [47:0] stats_meta, stats_sync;
    wire update = sync_req[2] ^ sync_req[1];
    always @(posedge clk_audio) begin
        if (mute) begin
            sync_req <= 0; published <= 0;
            under_count <= 0; over_count <= 0;
            clip_count <= 0; rail_count <= 0; peak <= 0;
        end else begin
            sync_req <= {sync_req[1:0],request};
            if (underflow) under_count <= inc(under_count);
            if (overflow) over_count <= inc(over_count);
            if (clip) clip_count <= inc(clip_count);
            if (rail) rail_count <= inc(rail_count);
            if (update) begin
                published <= {bcd({1'b0,peak}),rail_count,clip_count,
                              over_count,under_count,bcd(level)};
                peak <= 0;
            end
            if (pair_ready && (update || amplitude > peak)) peak <= amplitude;
        end
    end
    wire [6:0] late_sat = snd_late > 99 ? 7'd99 : snd_late[6:0];
    wire [6:0] wait_sat = snd_wait_max >= 1584 ? 7'd99 : snd_wait_max[10:4];
    always @(posedge clk_sys) begin
        stats_meta <= published;
        stats_sync <= stats_meta;
        if (reset_ds) begin
            request <= 0; audio_stats <= 0;
        end else if (snapshot) begin
            request <= !request;
            audio_stats <= {bcd(wait_sat),bcd(late_sat),stats_sync};
        end
    end
endmodule
