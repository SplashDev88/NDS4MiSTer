// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_footer;
    reg clk_sys=0, io_osd=0, io_strobe=0, conf_read=0;
    reg [15:0] io_din=0;
    wire [15:0] osd_din;
    always #5 clk_sys = !clk_sys;
    guardian_footer dut (.*);
    // Check the actual stock OSD RAM after the same write edge, including
    // the title and trailing columns outside the scrolling window.
    osd receiver (
        .clk_sys, .io_osd, .io_strobe, .io_din(osd_din),
        .clk_video(1'b0), .din(24'b0), .de_in(1'b0), .vs_in(1'b0),
        .hs_in(1'b0), .dout(), .de_out(), .vs_out(), .hs_out(), .osd_status()
    );

    // Main's print_line writes 29 characters after the 22-column title.
    // Each OSD byte represents a vertical strip of eight pixels.
    localparam LEFT=22, WIDTH=29*8, START=32*8, END_ID=START+3*8;
    integer words=0, erased=0, pos=0, col=0;
    string scenario;

    // Compare on the sampling edge, before sequential logic advances.
    // Idle periods between Main calls are compressed, retaining CS gaps.
    task automatic send(input [15:0] raw, want);
        @(negedge clk_sys);
        io_din=raw; io_strobe=1;
        @(posedge clk_sys);
        if (osd_din !== want)
            $fatal(1,"%s offset=%0d col=%0d in=%h want=%h got=%h",
                   scenario,pos,col,raw,want,osd_din);
        words++;
        if (want != raw) erased++;
        @(negedge clk_sys);
        io_strobe=0;
    endtask
    task automatic command(input [7:0] cmd);
        io_osd=1;
        send(cmd,cmd);
    endtask
    task automatic deselect;
        @(negedge clk_sys);
        io_osd=0;
        repeat (3) @(negedge clk_sys);
    endtask
    task automatic control(input [7:0] cmd);
        command(cmd);
        if (cmd==8'h45) begin // InfoEnable sends x, y, width and height
            send(320,320); send(200,200); send(32,32); send(4,4);
        end
        deselect();
    endtask
    task automatic get_string;
        conf_read=1;
        @(negedge clk_sys);
        conf_read=0;
        repeat (4) @(negedge clk_sys);
    endtask

    // Synthetic glyphs have a distinguishable pattern even when shifted.
    // Also test a font whose N has a blank first column.
    function automatic [7:0] glyph(input [7:0] ch, input integer x, input bit inset);
        if (ch==" " || (inset && ch=="N" && x==0)) glyph=0;
        else glyph=(ch ^ (x*19)) | 8'h01;
    endfunction
    function automatic [7:0] exit_pixel(input integer x);
        if ((x>=25 && x<41) || (x>=245 && x<253)) exit_pixel=8'h3e;
        else if (x>=118 && x<150) exit_pixel=glyph("E",x%8,0);
        else exit_pixel=0;
    endfunction
    task automatic row(input integer line, shift, input bit clear);
        reg [7:0] b;
        command(8'h20+line);
        for (col=0; col<256; col++) begin
            if (clear) b=0;
            else if (col<LEFT) b=col<20 ? 8'hff : 0;
            else if (line==15) b=exit_pixel(col) << shift;
            else b=col ^ line;
            send(b,b);
        end
        deselect();
    endtask
    task automatic redraw(input bit core_page);
        if (core_page) get_string();
        for (integer i=0; i<16; i++) row(i,0,0);
    endtask

    // Reference model indexes the unscrolled text, independent of any
    // detection or tracking algorithm in the DUT. Main starts at offset 1,
    // scrolls one column per update and leaves ten spaces before wrapping.
    string text;
    integer period;
    task automatic scroll(input integer steps, input bit remove_id, inset);
        integer src;
        reg [7:0] b, want;
        for (integer i=1; i<=9; i++) row(15,i,0); // OsdShiftDown
        for (pos=1; pos<=steps; pos++) begin
            command(8'h2f);
            for (col=0; col<256; col++) begin
                if (col>=LEFT && col<LEFT+WIDTH) begin
                    src=(pos+col-LEFT)%period;
                    b=glyph(text[src/8],src%8,inset);
                    want=remove_id && src>=START && src<END_ID ? 0 : b;
                end else begin
                    // Nonzero sentinels catch any writes outside print_line.
                    b=col<LEFT ? 8'hff : 8'ha5;
                    want=b;
                end
                send(b,want);
                if (receiver.osd_buffer[15*256+col] !== want)
                    $fatal(1,"stock OSD write at offset %0d column %0d",pos,col);
            end
            deselect();
        end
    endtask

    initial begin
        text={{32{" "}},"NDS NDS4MiSTer 2.0.0",{32{" "}},"Welcome to MiSTer!",{10{" "}}};
        period=text.len()*8;
        repeat (6) @(negedge clk_sys);
        scenario="ordinary page without a config read";
        control(8'h43);
        redraw(0);
        scroll(100,0,0);
        scenario="config read without a menu redraw";
        get_string();
        scroll(64,0,0);
        control(8'h40);

        scenario="F12, core menu, tips and second pass";
        control(8'h43);
        for (integer i=0; i<16; i++) row(i,0,1); // OsdClear
        redraw(1);
        scroll(period+420,1,0);
        if (erased != 2*24*WIDTH) $fatal(1,"wrong prefix count %0d",erased);

        scenario="new core page with inset glyphs";
        redraw(1);
        scroll(420,1,1);
        if (erased != (2*24+23)*WIDTH) $fatal(1,"wrong inset count %0d",erased);

        scenario="navigation while the prefix is moving";
        redraw(1);
        scroll(128,1,0);
        redraw(0);
        scroll(100,0,0);

        scenario="close during scroll, info and message windows";
        redraw(1);
        scroll(64,1,0);
        control(8'h40);
        row(15,0,0);
        redraw(1);
        scroll(64,0,0);
        control(8'h45);
        redraw(1);
        scroll(64,0,0);
        control(8'h49);
        redraw(1);
        scroll(64,0,0);
        control(8'h40);

        scenario="menu prepared before enable";
        redraw(1);
        control(8'h41);
        scroll(300,1,0);
        control(8'h40);
        $display("PASS footer: %0d words, %0d prefix columns hidden, tips, wrap, redraw and controls",words,erased);
        $finish;
    end
endmodule
`default_nettype wire
