// SPDX-License-Identifier: GPL-3.0-or-later
// MiSTer hps_io controls, with the NDS4MiSTer v1.1.5 keyboard and stylus
// conventions. The on-screen cursor uses the same native pixels as the ADC.
`default_nettype none
module guardian_input (
    input wire clk_sys, reset_ds, line_start,
    input wire [8:0] vcount,
    input wire [31:0] joy,
    input wire [15:0] stick, left_stick,
    input wire left_enabled,
    input wire [24:0] mouse,
    input wire [10:0] ps2_key,
    input wire [1:0] touch_rotation,    // normal, displayed 90 CCW, 90 CW
    input wire [2:0] sensitivity,
    input wire [2:0] touch_range,       // 100, 125, 150, 175, 200 percent
    output wire [11:0] keys,
    output wire pen, peek, mic, cursor_visible,
    output reg cycle_layout = 0,
    output wire [7:0] pen_x, pen_y
);
    // Advance immediately, then require a stable release before rearming.
    // Every high sample restarts the wait, filtering brief low reports.
    // Five release samples span at least four full DS frames.
    reg [2:0] release_left = 0;
    always @(posedge clk_sys) begin
        cycle_layout <= !reset_ds && joy[15] && release_left==0;
        if (joy[15]) release_left <= 3'd5;
        else if (line_start && vcount==192 && release_left!=0)
            release_left <= release_left-1'b1;
    end

    // ps2_key changes only at the end of a keyboard packet. Preserve
    // overlapping keys and distinguish extended arrows from the keypad.
    reg key_toggle = 0;
    reg [14:0] keyboard = 0;
    always @(posedge clk_sys) begin
        key_toggle <= ps2_key[10];
        if (reset_ds) keyboard <= 0;
        else if (key_toggle != ps2_key[10]) begin
            case (ps2_key[8:0])
                9'h174: keyboard[0]  <= ps2_key[9]; // Right
                9'h16B: keyboard[1]  <= ps2_key[9]; // Left
                9'h172: keyboard[2]  <= ps2_key[9]; // Down
                9'h175: keyboard[3]  <= ps2_key[9]; // Up
                9'h022: keyboard[4]  <= ps2_key[9]; // X -> A
                9'h01A: keyboard[5]  <= ps2_key[9]; // Z -> B
                9'h01B: keyboard[6]  <= ps2_key[9]; // S -> X
                9'h01C: keyboard[7]  <= ps2_key[9]; // A -> Y
                9'h015: keyboard[8]  <= ps2_key[9]; // Q -> L
                9'h01D: keyboard[9]  <= ps2_key[9]; // W -> R
                9'h059: keyboard[10] <= ps2_key[9]; // Right Shift -> Select
                9'h05A: keyboard[11] <= ps2_key[9]; // Enter -> Start
                9'h029: keyboard[12] <= ps2_key[9]; // Space -> Touch
                9'h009: keyboard[13] <= ps2_key[9]; // F10 -> Peek
                9'h078: keyboard[14] <= ps2_key[9]; // F11 -> Blow into Mic
                default: ;
            endcase
        end
    end

    wire signed [7:0] lx = left_stick[7:0], ly = left_stick[15:8];
    wire [3:0] directions = left_enabled ?
        {ly < -8'sd63, ly > 8'sd63, lx < -8'sd63, lx > 8'sd63} : 4'd0;
    wire [14:0] buttons = joy[14:0] | keyboard | {11'd0,directions};
    assign keys = {buttons[7:6],buttons[8],buttons[9],buttons[2],buttons[3],
                   buttons[1:0],buttons[11],buttons[10],buttons[5:4]};
    assign peek = buttons[13];
    assign mic = buttons[14];

    // Gain operates on magnitude to truncate toward zero. Retaining the
    // eighth magnitude bit makes negation of -128 saturate without wrapping.
    function automatic [7:0] position(input [7:0] raw, input invert_axis,
                                       input [2:0] gain);
        reg [7:0] mag;
        reg [10:0] quarters;
        reg [7:0] whole;
        begin
            mag = raw[7] ? (~raw + 8'd1) : raw;
            if (mag <= 3) mag = 0; // three percent around stick center
            case (gain)
                1: quarters = {1'b0,mag,2'b0} + {3'd0,mag};
                2: quarters = {1'b0,mag,2'b0} + {2'd0,mag,1'b0};
                3: quarters = {mag,3'b0} - {3'd0,mag};
                4: quarters = {mag,3'b0};
                default: quarters = {1'b0,mag,2'b0};
            endcase
            whole = quarters[9:2];
            if (raw[7] ^ invert_axis)
                position = |quarters[10:9] ? 8'd0 : 8'd128 - whole;
            else
                position = |quarters[10:9] ? 8'd255 : 8'd128 + whole;
        end
    endfunction

    // Apply the inverse of the displayed orientation. PS/2 deltas have
    // separate sign bits in byte zero and positive Y points upward.
    wire ccw = touch_rotation == 1, cw = touch_rotation == 2;
    wire [7:0] sx = position((ccw || cw) ? stick[15:8] : stick[7:0], ccw, touch_range);
    wire [7:0] sy = position((ccw || cw) ? stick[7:0] : stick[15:8], cw, touch_range);
    wire signed [9:0] mx = {{2{mouse[4]}},mouse[15:8]};
    wire signed [9:0] my = {{2{mouse[5]}},mouse[23:16]};
    wire signed [9:0] dx = ccw ? my : cw ? -my : mx;
    wire signed [9:0] dy = ccw ? mx : cw ? -mx : -my;

    // Main supplies one relative pointer for the touchpad and mouse. Work
    // in quarters so four single steps at 125% travel five pixels, even
    // backwards. Truncate toward zero and keep a signed remainder per axis.
    function automatic [10:0] advance(input [7:0] old_position,
                                      input signed [9:0] delta,
                                      input signed [2:0] fraction);
        reg signed [13:0] d, quarters, pos;
        reg signed [2:0] remainder;
        begin
            d = {{4{delta[9]}},delta};
            case (sensitivity)
                1: quarters = (d <<< 2) + d;
                2: quarters = (d <<< 2) + (d <<< 1);
                3: quarters = d <<< 3;
                4: quarters = (d <<< 3) + (d <<< 2);
                5: quarters = d <<< 4;
                default: quarters = d <<< 2;
            endcase
            quarters = quarters + {{11{fraction[2]}},fraction};
            remainder = {quarters[13] && |quarters[1:0],quarters[1:0]};
            pos = $signed({6'd0,old_position}) + (quarters >>> 2) + $signed({13'd0,remainder[2]});
            // Discard motion beyond a clamped edge so reversal is immediate.
            if (pos <= 0) advance = 0;
            else if (pos >= 255) advance = {8'd255,3'd0};
            else advance = {pos[7:0],remainder};
        end
    endfunction

    // Last motion selects the device. Touch or Space also taps a mouse
    // position without snapping back to a resting stick. A mouse packet
    // wins simultaneous changes and is consumed exactly once.
    reg mouse_toggle = 0, mouse_down = 0, use_mouse = 0;
    reg [7:0] mouse_x = 128, mouse_y = 128, stick_x = 128, stick_y = 128;
    reg signed [2:0] frac_x = 0, frac_y = 0;
    reg [4:0] last_scale = 0;
    wire new_scale = last_scale != {touch_rotation,sensitivity};
    always @(posedge clk_sys) begin
        mouse_toggle <= mouse[24];
        last_scale <= {touch_rotation,sensitivity};
        if (reset_ds || new_scale) begin
            frac_x <= 0;
            frac_y <= 0;
        end
        if (reset_ds) begin
            mouse_x <= 128;
            mouse_y <= 128;
            stick_x <= 128;
            stick_y <= 128;
            mouse_down <= 0;
            use_mouse <= 0;
        end else begin
            stick_x <= sx;
            stick_y <= sy;
            if (sx != stick_x || sy != stick_y) use_mouse <= 0;
            if (mouse_toggle != mouse[24]) begin
                mouse_down <= mouse[0];
                if (mx != 0 || my != 0 || mouse[0]) use_mouse <= 1;
                {mouse_x,frac_x} <= advance(mouse_x,dx,new_scale ? 3'sd0 : frac_x);
                {mouse_y,frac_y} <= advance(mouse_y,dy,new_scale ? 3'sd0 : frac_y);
            end
        end
    end
    wire [7:0] x = use_mouse ? mouse_x : stick_x;
    wire [7:0] y = use_mouse ? mouse_y : stick_y;
    wire [9:0] scaled_y = {1'b0,y,1'b0} + {2'd0,y};
    // Many MiSTer controllers stop at -127. Merge native X=1 into X=0
    // after arbitration and retain the raw mouse accumulator for fine moves.
    assign pen_x = (x == 1) ? 8'd0 : x;
    assign pen_y = scaled_y[9:2];
    assign pen = buttons[12] || (use_mouse && mouse_down);

    // Auto cursor visibility, sampled at VBlank, lingers for 30 frames
    // after movement. Holding the stylus down always keeps it visible.
    reg [7:0] last_x = 128, last_y = 96;
    reg [4:0] linger = 0;
    always @(posedge clk_sys) begin
        if (reset_ds) begin
            last_x <= 128;
            last_y <= 96;
            linger <= 0;
        end else if (line_start && vcount == 192) begin
            last_x <= pen_x;
            last_y <= pen_y;
            if (pen_x != last_x || pen_y != last_y) linger <= 30;
            else if (linger != 0) linger <= linger - 1'b1;
        end
    end
    assign cursor_visible = pen || (linger != 0);
endmodule

// A combined layout gets two stops. Swap the current order first, then
// restore it as we leave. Only the second stop needs extra state, so a
// saved Touch First selection behaves just like a saved Main First one.
module guardian_cycle (
    input wire clk_sys, reset_ds, cycle_layout, direct_video,
    input wire [127:0] status,
    output wire [127:0] cycle_status
);
    wire [3:0] current = {status[14],status[10:8]};
    reg [3:0] previous=0, requested=0;
    reg waiting=0, swapped=0;
    // Main echoes a request later. Track only layout and order, so unrelated
    // menu changes preserve the cycle. A manual selection starts a new pair.
    wire manual = current!=previous && (!waiting || current!=requested);
    wire [3:0] active = waiting && !manual ? requested : current;
    wire [2:0] mode = active[2:0];
    wire combined = mode<=2 || mode==5;
    wire first = combined && (!swapped || manual);
    wire [2:0] next_mode = first ? mode : mode>=5 ? 3'd0 : mode+1'b1;
    // Large Main and Large Touch have opposite defaults. Carry the swap
    // flag across that transition so consecutive stops look different.
    wire next_order = active[3] ^ (first || mode==0 || mode==5);
    // With Direct Video targeting a CRT, the visible layout is controlled
    // by Analog Screen. Preserve the digital pair and its position. Keep
    // both requested fields until Main echoes them, even across targets.
    wire cycle_crt = direct_video && !status[26];
    reg analog_waiting=0, analog_requested=0;
    wire next_analog = (analog_waiting ? analog_requested : status[11]) ^ cycle_crt;
    wire [3:0] digital = cycle_crt ? active : {next_order,next_mode};
    assign cycle_status = {status[127:15],digital[3],status[13:12],next_analog,digital[2:0],status[7:0]};
    always @(posedge clk_sys) begin
        previous <= current;
        if (reset_ds) analog_waiting <= 0;
        else if (cycle_layout && cycle_crt) begin
            analog_requested <= next_analog;
            analog_waiting <= 1;
        end else if (status[11] == analog_requested) analog_waiting <= 0;
        if (reset_ds) begin
            waiting <= 0;
            swapped <= 0;
        end else if (cycle_layout && !cycle_crt) begin
            requested <= {next_order,next_mode};
            waiting <= 1;
            swapped <= first;
        end else begin
            if (current==requested || manual) waiting <= 0;
            if (manual) swapped <= 0;
        end
    end
endmodule
`default_nettype wire
