// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
module tb_input;
    reg clk_sys=0, reset_ds=1, line_start=0;
    reg [8:0] vcount=0;
    reg [31:0] joy=0;
    reg [15:0] stick=0, left_stick=0;
    reg left_enabled=0;
    reg [24:0] mouse=0;
    reg [10:0] ps2_key=0;
    reg [1:0] touch_rotation=0;
    reg [2:0] touch_range=0, sensitivity=0;
    wire [11:0] keys;
    wire [7:0] pen_x, pen_y;
    wire pen, peek, mic, cycle_layout, cursor_visible;
    always #5 clk_sys=!clk_sys;
    guardian_input dut(.*);

    task automatic tick;
        @(negedge clk_sys);
    endtask
    task automatic check_point(input integer x, y);
        tick();
        if (pen_x !== x[7:0] || pen_y !== y[7:0])
            $fatal(1,"wanted %0d,%0d got %0d,%0d stick=%h rotation=%d range=%d",
                x,y,pen_x,pen_y,stick,touch_rotation,touch_range);
    endtask
    task automatic check_buttons(input [15:0] expected);
        if ({cycle_layout,mic,peek,pen,keys} !== expected)
            $fatal(1,"wanted buttons %h got %h",expected,{cycle_layout,mic,peek,pen,keys});
    endtask
    task automatic key(input [8:0] code, input down);
        ps2_key={~ps2_key[10],down,code};
        tick();
    endtask
    task automatic packet(input integer dx, dy, input clicked);
        mouse={~mouse[24],dy[7:0],dx[7:0],2'b00,dy[8],dx[8],3'b100,clicked};
    endtask
    task automatic frame;
        line_start=1;
        vcount=192;
        tick();
        line_start=0;
        tick();
    endtask
    // Independent arithmetic model of the signed-byte conversion.
    function automatic integer axis(input integer value, gain);
        integer n;
        begin
            n = value < -3 || value > 3 ? value : 0;
            n = n * (100 + (gain > 4 ? 0 : 25*gain)) / 100;
            axis = n < -128 ? 0 : n > 127 ? 255 : 128+n;
        end
    endfunction

    integer offsets[0:11];
    reg [8:0] codes[0:14];
    integer x, y, ax, ay;
    initial begin
        offsets[0]=4; offsets[1]=5; offsets[2]=7; offsets[3]=6;
        offsets[4]=0; offsets[5]=1; offsets[6]=10; offsets[7]=11;
        offsets[8]=9; offsets[9]=8; offsets[10]=2; offsets[11]=3;
        codes[0]='h174; codes[1]='h16b; codes[2]='h172; codes[3]='h175;
        codes[4]='h22;  codes[5]='h1a;  codes[6]='h1b;  codes[7]='h1c;
        codes[8]='h15;  codes[9]='h1d;  codes[10]='h59; codes[11]='h5a;
        codes[12]='h29; codes[13]='h09; codes[14]='h78;
        check_point(128,96);
        if (cursor_visible) $fatal(1,"cursor visible after reset");
        reset_ds=0;
        for (integer i=0; i<15; i=i+1) begin
            joy=1<<i;
            tick();
            check_buttons(1 << (i<12 ? offsets[i] : i));
            joy=0;
            key(codes[i],1);
            check_buttons(1 << (i<12 ? offsets[i] : i));
            key(codes[i],0);
            check_buttons(0);
        end
        // Typematic repeats, unrelated keys and a second source must
        // leave previously held bits intact.
        key('h74,1); // keypad, not Right
        key('h12,1); // left Shift, not Select
        key('h07,1); // F12 belongs to MiSTer
        check_buttons(0);
        key('h22,1);
        key('h22,1);
        key('h09,1);
        key('h78,1);
        joy=(1<<4)|(1<<5);
        key('h22,0);
        check_buttons(16'h6003);
        joy=1<<15;
        tick();
        check_buttons(16'he000);
        repeat (120) begin frame(); check_buttons(16'h6000); end
        // A brief dropout or chatter during the hold cannot re-arm it.
        for (integer low=0; low<5; low=low+1) begin
            joy=0; tick();
            repeat (low) frame();
            joy=1<<15; tick();
            check_buttons(16'h6000);
        end
        joy=0; repeat (5) frame();
        joy=1<<15; tick();
        check_buttons(16'he000);
        // A one-clock tap after another clean release is valid.
        joy=0; repeat (5) frame();
        joy=1<<15; tick(); check_buttons(16'he000);
        tick(); check_buttons(16'h6000);
        $display("PASS one layout change per press, long hold, 0-4 frame dropouts, stable release and re-press");
        reset_ds=1; tick();
        reset_ds=0; tick();
        check_buttons(0); // held controller key must not retrigger after reset
        joy=0;

        left_stick={8'd64,-8'sd64};
        tick(); check_buttons(0);
        left_enabled=1;
        tick(); check_buttons(16'h00a0);
        left_stick={-8'sd64,8'd64};
        joy=1<<5;
        tick(); check_buttons(16'h0052);
        joy=0;
        left_stick={8'd63,-8'sd63};
        tick(); check_buttons(0);

        // Every signed code on each axis at every gain and orientation,
        // including reserved settings. Repeated ticks must not accumulate.
        for (integer rot=0; rot<4; rot=rot+1) begin
            touch_rotation=rot[1:0];
            for (integer gain=0; gain<8; gain=gain+1) begin
                touch_range=gain[2:0];
                for (x=-128; x<128; x=x+1) begin
                    y=-x-1;
                    stick={y[7:0],x[7:0]};
                    ax=axis(rot==1 ? -y : rot==2 ? y : x,gain);
                    ay=axis(rot==1 ? x : rot==2 ? -x : y,gain);
                    check_point(ax==1 ? 0 : ax,3*ay/4);
                end
            end
        end
        touch_rotation=0;
        touch_range=0;
        stick={8'd80,-8'sd80};
        repeat (5) check_point(48,156);
        touch_range=4;
        check_point(0,191);

        // The mouse maintains an independent position, takes priority
        // on simultaneous motion and handles true 9-bit PS/2 deltas.
        stick=0;
        packet(-127,0,1);
        check_point(0,96);
        check_buttons(16'h1000);
        check_point(0,96);
        packet(1,0,0);
        check_point(2,96); // coalescing X=1 retained the fractional step
        check_buttons(0);
        packet(255,200,1);
        check_point(255,0);
        packet(-255,-255,0);
        check_point(0,191);
        stick={8'd3,-8'sd3};
        key('h29,1);
        check_point(0,191);
        check_buttons(16'h1000);
        key('h29,0);
        joy=1<<12;
        check_point(0,191);
        check_buttons(16'h1000);
        joy=0;
        stick={8'd4,8'd12};
        check_point(152,102);
        stick=0;
        check_point(128,96);
        packet(0,0,0);
        check_point(128,96);
        packet(4,8,1);
        check_point(4,185);
        stick=16'h2010;
        check_point(160,144);
        check_buttons(0);
        packet(0,0,0);
        check_point(160,144);

        // Stick/mouse orientation conventions agree for screen-positive Y.
        reset_ds=1; stick=0; tick();
        reset_ds=0;
        touch_rotation=1;
        packet(20,12,0);
        check_point(140,111);
        touch_rotation=2;
        packet(20,12,0);
        check_point(128,96);
        touch_rotation=0;
        packet(20,12,0);
        check_point(148,87);
        if (cursor_visible) $fatal(1,"auto cursor advanced before frame");
        vcount=191;
        line_start=1;
        tick();
        if (cursor_visible) $fatal(1,"wrong line advanced cursor");
        frame();
        repeat (29) begin
            frame();
            if (!cursor_visible) $fatal(1,"auto cursor vanished early");
        end
        frame();
        if (cursor_visible) $fatal(1,"auto cursor failed to expire");
        packet(0,0,1);
        tick();
        repeat (35) frame();
        if (!cursor_visible || !pen) $fatal(1,"held cursor disappeared");
        packet(0,0,0);
        tick();
        if (cursor_visible || pen) $fatal(1,"release did not clear cursor");
        touch_rotation=0;
        for (integer i=0; i<6; i++) begin
            integer step;
            step = i==0 ? 8 : i==1 ? 10 : i==2 ? 12 : i==3 ? 16 : i==4 ? 24 : 32;
            sensitivity=i[2:0];
            reset_ds=1; tick();
            reset_ds=0;
            packet(8,-8,0); check_point(128+step,3*(128+step)/4);
            packet(-8,8,0); check_point(128,96);
            packet(-255,-255,0); check_point(0,191);
        end
        // Compare signed remainder carry on both axes to an independent
        // division model. Test single-unit motion, reversals and dragging.
        for (integer rot=0; rot<3; rot++) begin
            for (integer i=0; i<6; i++) begin
                integer scale, rx, ry, vx, vy, tx, ty;
                scale=i==0 ? 4 : i==1 ? 5 : i==2 ? 6 : i==3 ? 8 : i==4 ? 12 : 16;
                touch_rotation=rot[1:0];
                sensitivity=i[2:0];
                reset_ds=1; tick();
                reset_ds=0;
                x=128; y=128; rx=0; ry=0;
                for (integer j=0; j<64; j++) begin
                    vx=j%12 < 6 ? 1 : -1;
                    vy=j%8 < 4 ? -1 : 1;
                    packet(vx,vy,j[2]);
                    tx=(rot==1 ? vy : rot==2 ? -vy : vx)*scale+rx;
                    ty=(rot==1 ? vx : rot==2 ? -vx : -vy)*scale+ry;
                    x=x+tx/4; y=y+ty/4;
                    rx=tx%4; ry=ty%4;
                    check_point(x,3*y/4);
                    if (pen!==j[2]) $fatal(1,"lost drag during fractional motion");
                    packet(0,0,j[2]); check_point(x,3*y/4);
                end
                packet(-256,-256,0);
                check_point(rot==2 ? 255 : 0,rot==1 ? 0 : 191);
            end
        end
        reset_ds=1; tick();
        reset_ds=0; touch_rotation=0; sensitivity=1;
        packet(3,0,0); check_point(131,96);
        sensitivity=2;
        packet(1,0,0); check_point(132,96);
        touch_rotation=1;
        packet(0,1,0); check_point(133,96);
        packet(0,255,0); check_point(255,96);
        packet(0,-1,0); check_point(254,96);
        packet(0,-1,0); check_point(252,96);
        $display("PASS fractional relative motion, all speeds and rotations, reversal, drag, gain changes, clamping");
        $display("PASS DS pad, PS/2 keyboard, peek/mic/cycle, left stick, 8192 absolute stick cases, rotated mouse, arbitration and 30-frame cursor");
        $finish;
    end
endmodule
