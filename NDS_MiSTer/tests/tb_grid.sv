// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_grid;
    reg clk = 0, reset = 1, ce = 1, enable_async = 1;
    always #5 clk = !clk;
    reg [1:0] strength_async = 0;
    reg [11:0] source_width = 256, source_height = 192;
    reg [11:0] image_width = 0, image_height = 0;
    reg [11:0] raster_width = 1920, raster_height = 1080;
    reg [23:0] din = 0;
    reg hs_in = 0, vs_in = 0, de_in = 0, brd_in = 1;
    wire [23:0] dout;
    wire hs_out, vs_out, de_out;
    guardian_grid dut (.*);

    // Independent row-major expected gains for each integer scale.
    function automatic integer mask(input integer s, a, b);
        reg [39:0] line;
        begin
            case (s)
                2: line = b == 0 ? 40'h1009 : 40'h130b;
                3: case (b)
                       0: line = 40'h101006;
                       1: line = 40'h131407;
                       default: line = 40'h121206;
                   endcase
                4: case (b)
                       0: line = 40'h100f1003;
                       1: line = 40'h10111101;
                       2: line = 40'h16171604;
                       default: line = 40'h10101002;
                   endcase
                5: case (b)
                       0: line = 40'h100f100d03;
                       1: line = 40'h1010110d02;
                       2: line = 40'h1314140f03;
                       3: line = 40'h1515151004;
                       default: line = 40'h1010100d02;
                   endcase
                default: line = 40'h1010101010;
            endcase
            mask = line[8*a+:8];
        end
    endfunction
    function automatic [7:0] amplify(input integer value, gain);
        integer result;
        begin
            result = (value*gain+32)/64;
            amplify = result > 255 ? 255 : result;
        end
    endfunction
    reg [26:0] history [0:3];
    integer checked = 0;
    task automatic send(input bit vs, de, border, input integer g, input bit run);
        reg [23:0] rgb;
        begin
            ce = run;
            hs_in = checked[0];
            vs_in = vs;
            de_in = de;
            brd_in = border;
            din = {8'hff,8'h80,checked[7:0]};
            rgb = {amplify(255,g),amplify(128,g),amplify(din[7:0],g)};
            if (run) begin
                for (integer i=3;i>0;i=i-1) history[i] = history[i-1];
                history[0] = {hs_in,vs_in,de_in,rgb};
            end
            @(negedge clk);
            if ({hs_out,vs_out,de_out,dout} !== history[3])
                $fatal(1,"grid pixel %0d, expected %h got %h",checked,history[3],{hs_out,vs_out,de_out,dout});
            checked = checked+1;
        end
    endtask
    task automatic sync_frame(input integer k);
        begin
            strength_async = k[1:0];
            repeat (4) send(0,0,1,64,1);
            repeat (2) send(1,0,1,64,1);
            repeat (7) send(0,0,1,64,1);
        end
    endtask
    task automatic rectangle(input integer s, k);
        integer m, gain;
        begin
            for (integer b=0; b<s*2; b=b+1) begin
                send(0,1,1,64,1);
                for (integer a=0; a<s*3; a=a+1) begin
                    m = mask(s,a%s,b%s);
                    case (k)
                        1: gain = 32 + 2*m;
                        2: gain = 4*m;
                        3: gain = m<4 ? 0 : 5*m-16;
                        default: gain = 64;
                    endcase
                    if (a == 1) send(0,0,1,64,0);
                    send(0,1,0,gain,1);
                end
                send(0,1,1,64,1);
                send(0,0,1,64,1);
            end
        end
    endtask
    initial begin
        for (integer i=0;i<4;i=i+1) history[i] = 0;
        repeat (3) @(negedge clk);
        reset = 0;
        for (integer s=1; s<=5; s=s+1) begin
            raster_width = s<4 ? 1280 : 1920;
            raster_height = s<4 ? 720 : 1080;
            image_width = 256*s;
            image_height = 192*s;
            for (integer k=0; k<=3; k=k+1) begin
                sync_frame(k);
                strength_async = ~strength_async;  // must wait until next VS
                rectangle(s,k);
            end
        end
        source_width=512; source_height=198;
        image_width=1536; image_height=594;
        sync_frame(3);
        rectangle(3,3);
        image_height=595;
        repeat (4) send(0,0,1,64,1);
        rectangle(3,0);  // geometry changed mid-frame
        sync_frame(3);
        rectangle(3,0);  // noninteger
        image_height=594; raster_width=1600; raster_height=900;
        sync_frame(3);
        rectangle(3,0);  // unsupported raster
        raster_width=1920; raster_height=1080; enable_async=0;
        sync_frame(3);
        rectangle(3,0);
        enable_async=1;
        for (integer zoom=1; zoom<=2; zoom=zoom+1) begin
            raster_width=zoom==1 ? 1280 : 1920;
            raster_height=zoom==1 ? 720 : 1080;
            // Test the 816-wide canvas both with and without the FPS strip.
            for (integer size=0; size<6; size=size+1) begin
                source_width=size<4 ? 768+8*size : 816;
                source_height=(size==0 || size==4) ? 384 : 396;
                image_width=source_width*zoom;
                image_height=source_height*zoom;
                sync_frame(2);
                for (integer yy=0; yy<4; yy=yy+1) begin
                    for (integer xx=0; xx<image_width; xx=xx+1) begin
                        if (xx < 512*zoom)
                            send(0,1,0,4*mask(2*zoom,xx%(2*zoom),yy%(2*zoom)),1);
                        else send(0,1,0,4*mask(zoom,xx%zoom,yy%zoom),1);
                    end
                    send(0,0,1,64,1);
                end
            end
        end
        repeat (4) send(0,0,1,64,1);
        $display("PASS guardian_grid, %0d checks including 1x..5x, masks, bypass, CE and edge alignment",checked);
        $finish;
    end
endmodule
`default_nettype wire
