// SPDX-License-Identifier: GPL-3.0-or-later
// Direct preload in the testbench only. No dump data is written to disk.
    task automatic preload(input string path, input int first, limit, output int bytes);
        int fd;
        fd = $fopen(path,"rb");
        if (!fd) $fatal(1, "Cannot open local test file");
        bytes = $fread(ram, fd, first, limit/8);
        if (bytes < 512 || $fgetc(fd) != -1) $fatal(1,"Invalid test image length");
        $fclose(fd);
        for (int i=first; i<first+(bytes+7)/8; i++) ram[i]={<<8{ram[i]}};
    endtask
    integer frames=0, limit=12, last_frame=0, pixels=0, changes=0, audio_samples=0, late=0;
    integer count7=0, count9=0;
    reg [31:0] pc7=0, pc9=0;
    reg [17:0] prev_pixel=0;
    bit checking;
    initial checking=$test$plusargs("check_catch");
    integer paddle=0, drop_count=0, meter=0, left_edge=256, top_edge=192;
    integer old_left=-1, old_top=-1, moves=0;
    wire [14:0] raw={px_rgb[17:13],px_rgb[11:7],px_rgb[5:1]};
    `include "tests/nand_game.svh"
    initial begin
        string path;
        int bytes;
        if (!$value$plusargs("game=%s",path)) $fatal(1,"Pass +game=filename.nds");
        if ($value$plusargs("frames=%d",limit) && limit<1) $fatal(1,"Expected a positive frame count");
        preload("build/free_boot/boot0.rom",0,4096,bytes);
        preload("build/free_boot/boot1.rom",'h20000,16384,bytes);
        preload("build/free_boot/boot2.rom",'h40000,131072,bytes);
        if (snapshot) begin
            // Upstream simulation settings. Keep the real ARM program and
            // shorten only main RAM coverage, sleep and WFI waiting periods.
            preload("build/free_boot/boot3.rom",'h64800,16384,bytes);
            if (ram['h64bef][63:32] != 32'h47464353) $fatal(1,"Unknown state settings");
            ram['h64bf0] = {32'd2,32'h10000};
            ram['h64bf1][31:0] = 2;
            ram['h3400000] = 64'h00000000ffffffff;
        end
        preload(path,'h200000,'h19000000,rom_bytes);
        if (nand_test) init_nand();
        $display("Local DS image, %0d bytes, %0d frames requested",rom_bytes,limit);
        $fflush();
        repeat (12) @(negedge clk_sys);
        rst_mem=0;
        rst_sys=0;
        wait (ready && (!nand_test || dut.slot_ready));
        if (nand_test && (dut.slot_fault || int'(dut.nand_kind) != nand_capacity>>23 ||
                          dut.nand_base != 32'h06a00000))
            $fatal(1,"NAND header probe failed");
        repeat (8) @(negedge clk_sys);
        reset_ds=0;
    end
    reg [2:0] state_step=0;
    integer after_save=0;
    always @(negedge clk_sys) if (snapshot && !reset_ds) begin
        request_save=0;
        request_load=0;
        forget_local_slot=0;
        if (dut.state_fault) $fatal(1,"State failed at step %0d pc9=%08x pc7=%08x",state_step,pc9,pc7);
        if (frames>=limit-1) $fatal(1,"State timeout at step %0d",state_step);
        case (state_step)
            0: if (frames==3) begin
                // An unused word pair in Catch's first 64 KiB. A successful
                // state load must restore it, independently of the display.
                ram['h101f80]=64'h75284ba02b7af31c;
                request_save=1; state_step=1;
            end
            1: if (dut.state_busy) state_step=2;
            2: if (!dut.state_busy) begin
                if (ram['h3400000][31:0] != 0 || ram['h3400001][31:0] != 32'h5353444e)
                    $fatal(1,"No state header in MiSTer slot");
                $display("PASS ARM state program exported %0d words",ram['h3400000][63:32]);
                ram['h101f80]=64'hc0deface0badbeef;
                // Discard only the bridge's fast local slot. Exercise the
                // full Main DDR -> SDRAM -> ARM restore path.
                forget_local_slot=1;
                after_save=frames; state_step=3;
            end
            3: if (frames==after_save+3) begin request_load=1; state_step=4; end
            4: if (dut.state_busy) state_step=5;
            5: if (!dut.state_busy) begin
                if (ram['h101f80] !== 64'h75284ba02b7af31c)
                    $fatal(1,"Main memory pattern did not rewind");
                $display("PASS state imported from Main DDR and restored ARM9 RAM");
                moves=0; old_left=-1;
                after_save=frames; state_step=6;
            end
            6: if (frames==after_save+4) begin
                if (old_left<0 || !moves) $fatal(1,"Missing gameplay");
                $display("PASS DS state handler returned to gameplay, paddle x=%0d",old_left);
                $finish;
            end
        endcase
    end
    always @(posedge clk_sys) begin
        if (chip.errors != 0 || pwr_off || clk_count > 30000000+limit*1120380)
            $fatal(1,"Stopped at %0d ARM9=%h ARM7=%h",clk_count,pc9,pc7);
        if (dut.ds.dbg_retire) begin
            if (dut.ds.dbg_tid) begin pc7=dut.ds.dbg_pc; count7++; end
            else begin pc9=dut.ds.dbg_pc; count9++; end
        end
        if (stat_late) late++;
        if (dut.ds.aud_valid && (audio_l != 0 || audio_r != 0)) audio_samples++;
        if (px_valid) begin
            if (checking) begin
                if (!px_eng && raw==15'h7f65) begin
                    paddle++;
                    if (int'(px_x)<left_edge) left_edge=int'(px_x);
                end
                if (!px_eng && raw==15'h137f) begin
                    drop_count++;
                    if (int'(px_line)<top_edge) top_edge=int'(px_line);
                end
                if (px_eng && raw==15'h3108) meter++;
            end
            if (prev_pixel!=px_rgb) changes++;
            prev_pixel=px_rgb;
            pixels++;
        end
        if (line_start && running && vcount==0) begin
            if (last_frame!=0) begin
                frames++;
                $display("frame=%0d cycles=%0d ARM9=%08x (%0d) ARM7=%08x (%0d) pixels=%0d transitions=%0d late=%0d nonzero_audio=%0d",
                    frames,clk_count-last_frame,pc9,count9,pc7,count7,pixels,changes,late,audio_samples);
                $fflush();
                if (checking) begin
                    $display("Catch: paddle x=%0d (%0d), drop y=%0d (%0d), meter=%0d",left_edge,paddle,top_edge,drop_count,meter);
                    if (paddle==216 && drop_count==64 && meter==2304) begin
                        if (old_left>=0 && left_edge==old_left+4 && top_edge==old_top+2) moves++;
                        old_left=left_edge;
                        old_top=top_edge;
                    end
                    if (frames>=limit) begin
                        if (!moves) $fatal(1,"No complete input-to-display step");
                        $display("PASS Catch saw %0d paddle moves and falling squares, both screens rendered",moves);
                    end
                end
                if (nand_test) check_nand_frame();
                if (frames>=limit) $finish;
            end
            if (snapshot && state_step==6) player=1;
            else if ($test$plusargs("press")) player=(frames%8<3) ? 12'h009 : 0;
            last_frame=clk_count;
            paddle=0; drop_count=0; meter=0; left_edge=256; top_edge=192;
            pixels=0; changes=0; count7=0; count9=0; late=0; audio_samples=0;
        end
    end
