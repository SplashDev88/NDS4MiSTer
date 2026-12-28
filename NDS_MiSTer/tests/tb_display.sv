// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_display;
    reg clk_sys = 0, reset_ds = 1, line_start = 0, frame_ready = 1;
    always #5 clk_sys = !clk_sys;
    reg [8:0] vcount = 0;
    reg [2:0] layout_sel = 0, gap_sel = 0;
    reg [1:0] rotation = 0, fps_sel = 0;
    reg swap = 0, peek = 0, full_screen = 0, pen = 0, cursor = 0;
    reg [7:0] pen_x = 73, pen_y = 140;
    reg [11:0] hdmi_w = 1920, hdmi_h = 1080;
    wire [12:0] arx, ary;
    wire [11:0] logical_w, logical_h;
    wire frame_swap, fetch, fetch_transpose, fetch_bank, rd_bank;
    wire [7:0] fetch_line_main, fetch_line_touch;
    wire rd_screen;
    wire [7:0] rd_x;
    reg [17:0] rd_rgb;
    wire [9:0] x,y,hud_x,hud_y;
    wire hs, vs, de, ce;
    wire [1:0] fps_mode;
    wire [23:0] rgb_in, rgb;
    wire [23:0] rgb_out = rgb_in;
    guardian_display dut (.*);

    // A prefetched row/column is identified by its two physical line
    // numbers. The synchronous read matches the one-cycle line RAM delay.
    // Encode every source pixel uniquely so a stale coordinate is visible.
    function automatic [17:0] pattern(input bit touch, input [7:0] sx,sy);
        pattern = {touch,sy,sx,1'b1} ^ 18'h1a96a;
    endfunction
    reg [7:0] main_line [0:1], touch_line [0:1];
    reg transposed [0:1];
    wire [7:0] index = rd_screen ? touch_line[rd_bank] : main_line[rd_bank];
    always @(posedge clk_sys) begin
        if (fetch) begin
            if (fetch_bank === rd_bank) $fatal(1,"prefetch into active bank");
            main_line[fetch_bank] <= fetch_line_main;
            touch_line[fetch_bank] <= fetch_line_touch;
            transposed[fetch_bank] <= fetch_transpose;
        end
        rd_rgb <= transposed[rd_bank] ? pattern(rd_screen,index,rd_x)
                                      : pattern(rd_screen,rd_x,index);
    end

    // Reference model: put the FPS strip above the unrotated DS canvas,
    // then rotate the complete picture, including the strip, as one image.
    integer mode, rot, gap, bar, cw, ch, width, height, cols, rows;
    bit single, large_panel, first_touch, tall;
    integer configurations = 0, samples = 0, visible = 0, swaps = 0;
    function automatic [19:0] canvas_pixel(input integer ox,oy);
        reg [9:0] u,v;
        begin
            case (rot)
                1: begin u=cw-1-oy; v=ox; end
                2: begin u=oy; v=ch+bar-1-ox; end
                default: begin u=ox; v=oy; end
            endcase
            canvas_pixel = {u,v};
        end
    endfunction
    function automatic [16:0] source(input integer ox,oy);
        integer u,v;
        bit touch, in_strip;
        reg [19:0] pos;
        begin
            pos = canvas_pixel(ox,oy);
            u = pos[19:10];
            v = pos[9:0]-bar;
            in_strip = v<0;
            touch = first_touch;
            if (single) touch = touch ^ peek;
            else if (mode==0) begin
                if (v>=192+gap) begin v=v-192-gap; touch=!touch; end
            end else if (large_panel) begin
                if (u<512) begin u=u/2; v=v/2; end
                else if (u>=512+gap) begin u=u-512-gap; v=v-96; touch=!touch; end
            end else if (u>=256+gap) begin u=u-256-gap; touch=!touch; end
            // Source y=255 is a sentinel for a gap, FPS strip or border.
            source = (in_strip || u<0 || u>=256 || v<0 || v>=192)
                    ? {1'b0,8'hff,8'd0} : {touch,v[7:0],u[7:0]};
        end
    endfunction
    function automatic [7:0] expand(input [5:0] component);
        expand = component * 4 + component / 16;
    endfunction
    function automatic [23:0] expected(input [16:0] src);
        reg [17:0] raw;
        integer dx,dy;
        begin
            raw = pattern(src[16],src[7:0],src[15:8]);
            dx = src[7:0] - pen_x;
            dy = src[15:8] - pen_y;
            if (dx<0) dx=-dx;
            if (dy<0) dy=-dy;
            if (!frame_ready || src[15:8]==255) expected = 0;
            else if (cursor && src[16] && ((dx<2 && dy<6) || (dy<2 && dx<6)))
                expected = ((dx==0 || dy==0) && dx+dy<5)
                    ? (pen ? 24'hff0000 : 24'hffffff) : 0;
            else expected = {expand(raw[5:0]),expand(raw[11:6]),expand(raw[17:12])};
        end
    endfunction

    task automatic geometry;
        integer zoom, ax, ay;
        begin
            zoom = hdmi_w / width;
            if (hdmi_h / height < zoom) zoom = hdmi_h / height;
            ax = full_screen || zoom==0 ? width  : 4096+width*zoom;
            ay = full_screen || zoom==0 ? height : 4096+height*zoom;
            if (logical_w !== width || logical_h !== height || arx !== ax || ary !== ay ||
                fps_mode !== fps_sel)
                $fatal(1,"mode %0d rot %0d gap %0d: got %0dx%0d AR=%0d,%0d expected %0dx%0d AR=%0d,%0d",
                       mode,rot,gap,logical_w,logical_h,arx,ary,width,height,ax,ay);
        end
    endtask
    task automatic configure(input integer layout, turn, space, order, fps);
        integer remaining;
        reg [25:0] published;
        begin
            layout_sel = layout; rotation = turn; gap_sel = space;
            swap = order; fps_sel = fps;
            mode = layout>5 ? 0 : layout;
            rot = turn==3 ? 0 : turn;
            case (space)
                1: gap=0;
                2: gap=16;
                3: gap=24;
                4: gap=48;
                default: gap=8;
            endcase
            bar = fps!=0 ? 12 : 0;
            single = mode==3 || mode==4;
            large_panel = (mode==1 || mode==2) && rot==0;
            first_touch = single ? mode==4 : (mode==2 ? !swap : swap);
            cw = mode==0 || single ? 256 : (large_panel ? 768 : 512)+gap;
            ch = mode==0 ? 384+gap : large_panel ? 384 : 192;
            width = rot ? ch+bar : cw;
            height = rot ? cw : ch+bar;
            tall = height>=512;
            cols = tall ? 789 : 1065;
            rows = tall ? 710 : 526;
            if (cols*rows*2 != 263*4260) $fatal(1,"frame period");

            // Skip to the last three blank rows of the PREVIOUS format.
            // Run configuration, zoom, first-line fetch and sync naturally.
            if (dut.phase !== 0) $fatal(1,"configuration phase");
            remaining = 6 * (dut.end_x+1);
            dut.column = 0; dut.x = 0; dut.y = dut.end_y-2;
            repeat (remaining-1) @(negedge clk_sys);
            line_start = 1;
            @(negedge clk_sys); line_start = 0;
            if (x!==0 || y!==0 || dut.phase!==0) $fatal(1,"bad raster origin");
            geometry();
            published={arx,ary};
            // A live scaling change cannot resize the picture in a scan.
            full_screen = !full_screen;
            #1;
            if ({arx,ary} !== published)
                $fatal(1,"scaling changed mid-frame");
            full_screen = !full_screen;
            #1;
            configurations = configurations+1;
        end
    endtask

    task automatic check_fetch(input integer next_row);
        bit want;
        begin
            // A rotated strip occupies columns, so row zero must be prefetched.
            want = (rot!=0 || next_row>=bar) && next_row<height;
            if (fetch !== want)
                $fatal(1,"mode %0d rot %0d gap %0d incorrect prefetch row %0d",mode,rot,gap,next_row);
            if (want && (fetch_bank !== next_row[0] || fetch_transpose !== (rot!=0) ||
                (rot==0 && (fetch_line_main>=192 || fetch_line_touch>=192))))
                $fatal(1,"wrong prefetch format row %0d",next_row);
        end
    endtask
    task automatic check_coordinate(input [16:0] src);
        reg [19:0] pos;
        begin
            pos = canvas_pixel(x,y);
            if ({hud_x,hud_y} !== pos)
                $fatal(1,"mode %0d rot %0d at %0d,%0d expected HUD %0d,%0d got %0d,%0d",
                       mode,rot,x,y,pos[19:10],pos[9:0],hud_x,hud_y);
            if (src[15:8] != 255) begin
                if (rd_bank !== y[0] || rd_screen !== src[16] ||
                    rd_x !== (rot==0 ? src[7:0] : src[15:8]) ||
                    transposed[rd_bank] !== (rot!=0) ||
                    index !== (rot==0 ? src[15:8] : src[7:0]))
                    $fatal(1,"wrong source mode %0d rotation %0d gap %0d at %0d,%0d: expected panel %0d pixel %0d,%0d got panel %0d line %0d offset %0d",
                           mode,rot,gap,x,y,src[16],src[7:0],src[15:8],rd_screen,index,rd_x);
                visible = visible+1;
            end
        end
    endtask

    // Complete unshortened frames exercise every active and blank clock
    // in both raster formats and all three orientations.
    task automatic raster;
        reg [16:0] src;
        reg [23:0] want;
        reg [26:0] held;
        reg active;
        integer before_swaps;
        begin
            before_swaps = swaps;
            for (integer j=0; j<rows; j=j+1) begin
                // A mid-frame OSD change must not disturb an active raster.
                if (j==21) begin layout_sel=3; rotation=rot==2 ? 1 : 2; swap=!swap; gap_sel=1; end
                if (j==41) begin layout_sel=mode; rotation=rot; swap=!swap; gap_sel=3; end
                for (integer i=0; i<cols; i=i+1) begin
                    if (y!==j || x!==i%1024) $fatal(1,"lost sync at %0d,%0d",i,j);
                    if (i==1) check_fetch((j+1)%rows);
                    else if (fetch) $fatal(1,"spurious prefetch");
                    if (frame_swap !== (i==0 && j==(tall ? 590 : 445))) $fatal(1,"bad frame swap");
                    if (frame_swap) swaps=swaps+1;
                    active = i<width && j<height;
                    want = 0;
                    if (active) begin
                        src = source(i,j);
                        check_coordinate(src);
                        want = expected(src);
                    end
                    held = {hs,vs,de,rgb};
                    @(negedge clk_sys);
                    if (ce!==0 || held!=={hs,vs,de,rgb} || frame_swap || fetch)
                        $fatal(1,"outputs changed between pixels %0d,%0d",i,j);
                    if (i==cols-1 && j==rows-1) line_start=1;
                    @(negedge clk_sys); line_start=0;
                    if (ce!==1 || de!==active || rgb!==want ||
                        hs!==(tall ? i>=600 && i<657 : i>=862 && i<941) ||
                        vs!==(tall ? j>=620 && j<625 : j>=460 && j<464))
                        $fatal(1,"raster %0d,%0d CE/DE/H/V %b%b%b%b expected %h got %h",i,j,ce,de,hs,vs,want,rgb);
                    samples = samples+1;
                end
            end
            if (swaps != before_swaps+1 || y!==0 || x!==0) $fatal(1,"frame boundary");
        end
    endtask

    // For the option matrix, skip unused clocks by positioning the raster
    // counters only. Each probe still goes through fetch, RAM and RGB output.
    task automatic probe(input integer ox,oy);
        reg [16:0] src;
        reg [23:0] want;
        begin
            if (ox>=0 && ox<width && oy>=0 && oy<height) begin
                dut.y = oy ? oy-1 : rows-1;
                dut.column = 1; dut.x = 1;
                #1; check_fetch(oy);
                repeat (2) @(negedge clk_sys);
                dut.y = oy; dut.column = ox; dut.x = ox;
                #1;
                src = source(ox,oy);
                check_coordinate(src);
                want = expected(src);
                repeat (2) @(negedge clk_sys);
                if (!ce || !de || rgb!==want)
                    $fatal(1,"mode %0d rot %0d gap %0d at %0d,%0d expected %h got %h",mode,rot,gap,ox,oy,want,rgb);
                samples = samples+1;
            end
        end
    endtask
    task automatic canvas(input integer u,v);
        begin
            case (rot)
                1: probe(v+bar,cw-1-u);
                2: probe(ch-1-v,u);
                default: probe(u,v+bar);
            endcase
        end
    endtask
    task automatic boundaries;
        integer start_x, start_y, scale;
        begin
            probe(0,0); probe(width-1,height-1);
            probe(width-1,bar-1); probe(0,bar);
            if (bar!=0) begin
                canvas(0,-bar); canvas(cw-1,-bar);
                canvas(0,-1); canvas(cw-1,-1);
            end
            canvas(0,ch-1); canvas(cw-1,0); canvas(0,0); canvas(cw-1,ch-1);
            canvas(127,95);
            if (mode==0) begin
                canvas(135,191); canvas(135,192); canvas(135,191+gap); canvas(135,192+gap);
            end else if (!single) begin
                start_x = large_panel ? 512 : 256;
                canvas(start_x-1,125); canvas(start_x,125);
                canvas(start_x+gap-1,125); canvas(start_x+gap,125);
                if (large_panel) begin
                    canvas(cw-1,95); canvas(cw-1,96); canvas(cw-1,287); canvas(cw-1,288);
                    canvas(511,383); canvas(510,382);
                end
            end
            // Test Peek on both single-panel layouts, then exercise both
            // crosshair colors and sharp outer edges of the 11x11 mark.
            if (single) begin
                peek=0; canvas(81,136);
                peek=1; canvas(81,136);
                peek=!first_touch;
            end
            start_x=0; start_y=0; scale=1;
            if (large_panel && first_touch) scale=2;
            if (!single && !first_touch) begin
                if (mode==0) start_y=192+gap;
                else begin
                    start_x = cw-256;
                    if (large_panel) start_y=96;
                end
            end
            cursor=0; canvas(start_x+pen_x*scale,start_y+pen_y*scale);
            cursor=1;
            for (integer k=0; k<2; k=k+1) begin
                pen=k;
                for (integer d=-6; d<=6; d=d+1) begin
                    canvas(start_x+(pen_x+d)*scale,start_y+pen_y*scale);
                    canvas(start_x+(pen_x+1)*scale,start_y+(pen_y+d)*scale);
                    canvas(start_x+(pen_x+d)*scale,start_y+(pen_y+2)*scale);
                end
                // Check clipping on Touch and probe the opposite edges to
                // catch wraparound in unsigned eight-bit distances.
                for (integer corner=0; corner<4; corner=corner+1) begin
                    pen_x = corner[0] ? 255 : 0;
                    pen_y = corner[1] ? 191 : 0;
                    for (integer d=0; d<=6; d=d+1) begin
                        canvas(start_x+d*scale,start_y+pen_y*scale);
                        canvas(start_x+(255-d)*scale,start_y+pen_y*scale);
                        canvas(start_x+pen_x*scale,start_y+d*scale);
                        canvas(start_x+pen_x*scale,start_y+(191-d)*scale);
                    end
                end
                pen_x=73; pen_y=140;
            end
            frame_ready=0; canvas(32,64); frame_ready=1;
        end
    endtask

    initial begin
        repeat (4) @(negedge clk_sys); reset_ds=0;
        cursor=1; pen=0;
        configure(2,0,3,0,1); raster();
        pen=1;
        configure(1,0,4,1,2); raster();
        configure(2,0,4,1,0); raster();
        configure(5,1,3,1,2); raster();
        configure(0,2,0,0,3); raster();
        // The 444-row stack ends just before the framebuffer swap at 445.
        configure(0,0,4,0,2); raster();
        for (integer m=0; m<6; m=m+1)
            for (integer r=0; r<3; r=r+1)
                for (integer g=0; g<5; g=g+1)
                    for (integer s=0; s<2; s=s+1) begin
                        hdmi_w = s ? 1280 : 1920;
                        hdmi_h = s ? 720 : 1080;
                        full_screen=s; peek=0;
                        configure(m,r,g,s,(m+r+g+s)%3);
                        boundaries();
                    end
        hdmi_w=160; hdmi_h=100;
        configure(7,3,0,0,3); boundaries();
        configure(0,0,7,0,1); boundaries(); // Unused gap codes fall back to eight pixels.
        $display("PASS display: %0d configurations, %0d pixels, %0d DS samples, both rasters and all FPS orientations",configurations,samples,visible);
        $finish;
    end
endmodule
`default_nettype wire
