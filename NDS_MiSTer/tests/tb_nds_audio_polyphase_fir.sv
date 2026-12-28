`timescale 1ns/1ps

module tb_nds_audio_polyphase_fir;
    localparam integer AUDIO_DIVIDER = 128;
    localparam integer CAPTURE_SAMPLES = 24_000;
    localparam real NATIVE_RATE = 33_513_982.0 / 1024.0;
    localparam real OUTPUT_RATE = 48_000.0;
    localparam real SIM_OUTPUT_PERIOD_NS = AUDIO_DIVIDER * 10.0;
    localparam real SIM_NATIVE_PERIOD_NS =
        SIM_OUTPUT_PERIOD_NS * OUTPUT_RATE / NATIVE_RATE;
    localparam real TONE_HZ = 14_000.0;
    localparam real TWO_PI = 6.28318530717958647692;

    logic source_clock = 1'b0;
    logic audio_clock = 1'b0;
    logic source_reset = 1'b1;
    logic audio_reset = 1'b1;
    logic source_valid = 1'b0;
    logic signed [15:0] source_left = '0;
    logic signed [15:0] source_right = '0;
    logic signed [15:0] audio_left;
    logic signed [15:0] audio_right;
    logic output_valid;
    wire rate96 = 0;
    wire [6:0] available_samples;
    wire overrun_event, underrun_event, clip_event, rail_event;
    logic overflow_fault;
    logic underrun_fault;

    integer source_ordinal = 0;
    integer capture_count = 0;
    integer capture_file;
    integer previous_valid_cycle = -1;
    integer audio_cycle = 0;
    integer valid_period;
    string capture_path;
    real source_value;

    always #3.5 source_clock = ~source_clock;
    always #5.0 audio_clock = ~audio_clock;

    nds_audio_polyphase_fir #(
        .AUDIO_CLOCKS_PER_OUTPUT(AUDIO_DIVIDER),
        .COEFFICIENT_FILE("rtl/nds_audio_polyphase_q15.hex")
    ) dut (.*);

    always @(posedge audio_clock) begin
        audio_cycle <= audio_cycle + 1;
        if (output_valid) begin
            if (audio_left !== audio_right)
                $fatal(1, "stereo pair tore: left=%0d right=%0d",
                    $signed(audio_left), $signed(audio_right));
            if (previous_valid_cycle >= 0) begin
                valid_period = audio_cycle - previous_valid_cycle;
                if (valid_period != AUDIO_DIVIDER)
                    $fatal(1, "output cadence changed: %0d clocks", valid_period);
            end
            previous_valid_cycle = audio_cycle;
            if (capture_count >= 256)
                $fdisplay(capture_file, "%0d", $signed(audio_left));
            capture_count = capture_count + 1;
            if (capture_count == CAPTURE_SAMPLES + 256) begin
                if (overflow_fault || underrun_fault)
                    $fatal(1, "stream fault overflow=%0b underrun=%0b",
                        overflow_fault, underrun_fault);
                $fclose(capture_file);
                $display("GREEN_STREAM capture_samples=%0d source_samples=%0d overflow=0 underrun=0 cadence_clocks=%0d",
                    CAPTURE_SAMPLES, source_ordinal, AUDIO_DIVIDER);
                $finish;
            end
        end
    end

    initial begin
        if (!$value$plusargs("CAPTURE=%s", capture_path))
            capture_path = "fir-capture.txt";
        capture_file = $fopen(capture_path, "w");
        if (!capture_file)
            $fatal(1, "cannot open capture file %s", capture_path);

        repeat (6) @(negedge source_clock);
        source_reset = 1'b0;
        repeat (6) @(negedge audio_clock);
        audio_reset = 1'b0;

        // Native samples are deliberately asynchronous to audio_clock.  Each
        // pulse is at least hundreds of destination clocks from the next, so
        // any missed or torn pair is a CDC implementation error.
        forever begin
            #(SIM_NATIVE_PERIOD_NS - 7.0);
            source_value = 12_000.0 * $sin(
                TWO_PI * TONE_HZ * source_ordinal / NATIVE_RATE);
            source_left = $rtoi(source_value);
            source_right = $rtoi(source_value);
            source_valid = 1'b1;
            // One complete source-clock period guarantees exactly one rising
            // edge while preserving the exact real-valued native cadence.
            #7.0;
            source_valid = 1'b0;
            source_ordinal = source_ordinal + 1;
        end
    end

    initial begin
        #100_000_000;
        $fatal(1, "timeout");
    end
endmodule
