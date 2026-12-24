// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
module tb_nds_fps_strip;
    reg clk=0, reset=0, enable=1, crt=0;
    reg split=0, order=0, panel=0, large_req=0;
    wire large_pin=large_req;
    reg [1:0] layout=0, gap=0;
    reg [47:0] words;
    localparam [13:0] M={7'd95,7'd126}, T={7'd121,7'd126};
    localparam [47:0] detail={2'b11,T,2'b10,T,2'b11,M};
    localparam [47:0] simple={2'b00,T,2'b00,T,2'b01,M};
    nds_nitro_video_scanout dut(.clk_video(clk),.reset(reset),.session_reset(1'b0),
        .layout_select(layout),.gap_select(gap),.fps_select(enable),.fps_words(words),
        .crt_select(crt),.split_select(split),.large_main_select(large_pin),
        .analog_screen_select(panel),.external_enable(1'b1),.screen_order_select(order));
    task tick;
        begin
            dut.vcount=dut.vertical_total-1;
            dut.hcount=dut.horizontal_total-1;
            dut.pixel_divider=dut.pixel_divider_limit;
            #2; clk=1; #2; clk=0; #2;
        end
    endtask
    integer i,j,x,y,m,signal_count;
    reg [14:0] digits[0:9];
    initial begin
        digits[0]=15'b111101101101111;
        digits[1]=15'b010110010010111;
        digits[2]=15'b111001111100111;
        digits[3]=15'b111001111001111;
        digits[4]=15'b101101111001001;
        digits[5]=15'b111100111001111;
        digits[6]=15'b111100111101111;
        digits[7]=15'b111001001001001;
        digits[8]=15'b111101111101111;
        digits[9]=15'b111101111001111;

        #2;reset=1;#2;reset=0;#2;
        words=detail;tick();
        if(dut.strip!==detail) $fatal(1,"detail");
        words[15:0]=simple[15:0];tick();
        if(dut.strip!==detail) $fatal(1,"torn first");
        words[31:16]=simple[31:16];tick();
        if(dut.strip!==detail) $fatal(1,"torn second");
        words=simple;tick();
        if(dut.strip!==simple) $fatal(1,"simple");
        for(m=0;m<2;m=m+1) begin
            words=m?detail:simple;tick();
            dut.analog_hcount=383;dut.analog_vcount=261;#1;
            for(y=0;y<6;y=y+1) begin
                for(x=0;x<104;x=x+1) begin
                    dut.hcount=x;dut.vcount=y;dut.analog_hcount=x+32;dut.analog_vcount=y+18;#1;
                    if(dut.fps_font_pixel!==dut.analog_fps_pixel) $fatal(1,"analog x=%0d y=%0d %b %b active=%b axy=%d %d",x,y,dut.fps_font_pixel,dut.analog_fps_pixel,dut.fps_active,dut.analog_hcount,dut.analog_vcount);
                    if(dut.screen_pixel!==0 || dut.analog_pixel!==0) $fatal(1,"overlap");
                    if((x<8 || y==5 || (m==0 && x>=72)) && dut.fps_font_pixel!==0) $fatal(1,"spacing");
                    if(dut.fps_font_pixel===1) $write("#"); else if(dut.fps_font_pixel===0) $write(" "); else $fatal(1,"unknown");
                end
                $display("");
            end
        end
        // Check the actual pixels, including all formerly disconnected digits.
        for(i=0;i<10;i=i+1) begin
            words=detail;
            words[29:23]=dut.digit_segments(i);
            words[22:16]=dut.digit_segments(i);
            tick();
            for(y=0;y<5;y=y+1) for(x=0;x<3;x=x+1) begin
                dut.hcount=64+x;dut.vcount=y;dut.analog_hcount=100+x;dut.analog_vcount=y+18;#1;
                if(dut.fps_font_pixel!==digits[i][14-y*3-x] ||
                   dut.analog_fps_pixel!==digits[i][14-y*3-x]) $fatal(1,"digit %d at %d,%d",i,x,y);
            end
        end
        for(i=0;i<5;i=i+1) for(j=0;j<4;j=j+1) begin
            layout=(i==4)?2:i;crt=(i==4);gap=j;tick();
            signal_count=0;
            for(y=0;y<dut.canvas_height;y=y+1) begin
                dut.hcount=crt?32:0; dut.vcount=y; #1;
                if(dut.screen_pixel) begin
                    if(dut.fps_font_pixel!==0 || y<(crt?24:6)) $fatal(1,"game region");
                    if(dut.local_y!==(signal_count%192)) $fatal(1,"lost game row");
                    signal_count=signal_count+1;
                end
            end
            if(signal_count!==(i==1?384:192)) $fatal(1,"rows %d",signal_count);
        end
        // The native 320x240 output needs its strip next to the game,
        // inside the overscan margin. Verify the registered RGB pins.
        crt=0;layout=0;split=1;large_req=1;words=detail;
        for(i=0;i<4;i=i+1) begin
            order=i[0];panel=i[1];tick();
            if(dut.large_main_active!==1 || dut.analog_screen_active!==panel ||
               dut.screen_order_active!==order) $fatal(1,"large panel selection");
            for(y=0;y<24;y=y+1) for(x=0;x<320;x=x+1) begin
                dut.analog_hcount=x; dut.analog_vcount=y; dut.analog_divider=9; #1;
                if ((y<18 || y>=23 || x<40 || x>=128) && dut.analog_fps_pixel!==0)
                    $fatal(1,"analog crop %d,%d",x,y);
                if (x==40 && y==18 && !dut.analog_fps_pixel) $fatal(1,"missing M");
                clk=1; #1;
                if (x==40 && y==18 && {dut.analog_de,dut.analog_r,dut.analog_g,dut.analog_b}!==25'h1ffffff)
                    $fatal(1,"registered analog pixel missing");
                clk=0; #1;
            end
        end
        split=0;large_req=0;
        enable=0;crt=0;tick();dut.vcount=0;dut.hcount=0;#1;
        if(dut.fps_font_pixel!==0 || dut.screen_top!==0) $fatal(1,"off");
        $display("PASS 20 layout/gap combinations, digital + analog, no pixel overlap, atomic update, Off");
        $finish;
    end
endmodule
