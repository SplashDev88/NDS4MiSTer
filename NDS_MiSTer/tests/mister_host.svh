// Model only the transport on the other side of MiSTer's stock hps_io.
// Test the real menu-facing emu, file parser, save fill, SDRAM controller,
// DDR, boot sequence, DS CPUs and both video engines in one run.
    reg [15:0] din = 0;
    reg fp = 0, uio = 0, strobe = 0;
    wire [45:0] HPS_BUS;
    assign HPS_BUS[35:33] = {fp,uio,strobe};
    assign HPS_BUS[31:16] = din;
    assign HPS_BUS[45:38] = 0;
    wire wait_host = HPS_BUS[37];
    wire CE_PIXEL, VGA_DE, VGA_HS, VGA_VS;
    wire [7:0] VGA_R,VGA_G,VGA_B;
    reg audio_clock = 0;
    always #20.345 audio_clock = !audio_clock;
    reg osd_visible=0;
    bit gap48;
    initial gap48 = $test$plusargs("gap48");
    emu board (
        .CLK_50M(clk_sys), .RESET(rst_sys), .HPS_BUS,
        .CLK_AUDIO(audio_clock), .AUDIO_96K(1'b0), .HDMI_WIDTH(12'd1920), .HDMI_HEIGHT(12'd1080),
        .UART_RXD(1'b0), .UART_CTS(1'b0), .UART_DSR(1'b0),
        .USER_IN(7'h7f), .OSD_STATUS(osd_visible), .SD_MISO(1'b0), .SD_CD(1'b0),
        .SDRAM_DQ, .SDRAM_A, .SDRAM_BA, .SDRAM_DQML, .SDRAM_DQMH, .SDRAM_nCS, .SDRAM_nWE,
        .SDRAM_nRAS, .SDRAM_nCAS, .SDRAM_CKE, .SDRAM_CLK,
        .DDRAM_CLK, .DDRAM_BUSY, .DDRAM_DOUT_READY, .DDRAM_DOUT, .DDRAM_DIN,
        .DDRAM_RD, .DDRAM_WE, .DDRAM_ADDR, .DDRAM_BE, .DDRAM_BURSTCNT,
        .CE_PIXEL, .VGA_DE, .VGA_HS, .VGA_VS, .VGA_R, .VGA_G, .VGA_B);
    integer fir_pairs = 0, fir_last = -1, audio_edges = 0;
    always @(posedge audio_clock) begin
        audio_edges++;
        if (board.audio.mute) begin fir_last=-1; fir_pairs=0; end
        else begin
            if (board.audio.fir.overflow_fault || board.audio.fir.underrun_fault)
                $fatal(1,"FIR FIFO error");
            if (board.audio.pair_ready) begin
                if (fir_last>=0 && audio_edges-fir_last!=512) $fatal(1,"FIR cadence");
                fir_last=audio_edges;
                fir_pairs++;
            end
        end
    end
    assign ready = board.ready;
    assign running = board.running;
    assign pwr_off = board.pwr_off;
    assign snd_late = board.snd_late;
    assign audio_l = board.AUDIO_L;
    assign audio_r = board.AUDIO_R;
    assign stat_late = board.stat_late;
    assign line_start = board.line_start;
    assign vcount = board.vcount;
    assign px_valid = board.px_valid;
    assign px_rgb = board.px_rgb;
    assign px_line = board.px_line;
    assign px_x = board.px_x;
    assign px_eng = board.px_eng;
    task automatic send_word(input [15:0] data);
        while (wait_host) @(negedge clk_sys);
        strobe=1;
        din=data;
        @(negedge clk_sys);
        strobe=0;
        repeat (4) @(negedge clk_sys);
    endtask
    task automatic finish_cmd;
        fp=0;
        uio=0;
        repeat (6) @(negedge clk_sys);
    endtask
    task automatic write_options(input [127:0] settings);
        uio=1; send_word('h1e);
        for (int n=0; n<8; n++) send_word(settings[n*16 +: 16]);
        finish_cmd();
    endtask
    // Observe Main's actual status readback, then echo it as Main does.
    task automatic startup_menu;
        reg [127:0] original, migrated, expected;
        integer elapsed;
        original = 0;
        original[16:15]=3;
        original[14]=1;
        original[17]=1;
        original[35:29]=7'b1000011;
        original[90]=1;
        original[0]=1;
        write_options(original);
        uio=1; send_word('h29); finish_cmd();
        if (board.BUTTONS!=0) $fatal(1,"Menu press before reset release");
        original[0]=0;
        write_options(original);
        if (board.BUTTONS!=0 || board.video.gap_sel!=3) $fatal(1,"Wrong startup gap or early menu");
        uio=1; send_word('h29); finish_cmd();
        if (board.BUTTONS!==1) $fatal(1,"Missing startup OSD button");
        uio=1; send_word('h01); send_word(1); finish_cmd();
        uio=1; send_word('h29);
        if (HPS_BUS[7:0]!==8'ha1) $fatal(1,"Missing legacy gap conversion");
        for (int n=0; n<8; n++) begin
            send_word(0); migrated[n*16 +: 16]=HPS_BUS[15:0];
        end
        finish_cmd();
        expected=original;
        expected[16:15]=0; expected[42:40]=3;
        if (migrated!==expected) $fatal(1,"Gap migration changed another field %h",migrated);
        write_options(migrated);
        if (board.video.gap_sel!=3) $fatal(1,"Lost migrated 24 pixel gap");
        elapsed=0;
        while (board.BUTTONS[0] && elapsed<8_400_000) begin
            @(negedge clk_sys); elapsed++;
        end
        if (elapsed<8_380_000 || board.BUTTONS!=0) $fatal(1,"Startup pulse length %0d",elapsed);
        uio=1; send_word('h01); send_word(0); finish_cmd();
        osd_visible=1; repeat (5) @(negedge clk_sys);
        for (int n=0; n<5; n++) begin
            migrated[42:40]=n[2:0];
            write_options(migrated);
            if (board.video.gap_sel!=n[2:0] || !board.status[14] || !board.status[17])
                $fatal(1,"Gap %0d changed screen order or scaling",n);
        end
        for (int n=0; n<6; n++) begin
            migrated[10:8]=n[2:0];
            write_options(migrated);
            uio=1; send_word('h2e); send_word(0);
            if (HPS_BUS[2] !== (n==1 || n==2))
                $fatal(1,"Incorrect Screen Order label mask in layout %0d",n);
            finish_cmd();
        end
        $display("PASS Main reads Screen Order labels for all layouts including both Large views");
        osd_visible=0;
        write_options(1); write_options(0);
        uio=1; send_word('h29);
        if (HPS_BUS[7:0]!==8'ha1 || board.BUTTONS!=0 || board.video.gap_sel!=0)
            $fatal(1,"Startup rearmed or default choice failed");
        finish_cmd();
        $display("PASS bare startup OSD press/release, no reopen, legacy gap conversion and all five settings");
    endtask

    // The first field stays NDS for file lookup. Only the final V field names the release.
    task automatic check_version;
        string field;
        integer fields;
        field = "";
        fields = 0;
        uio=1;
        send_word('h14);
        for (int i=0; i<=board.hps_io.STRLEN; i++) begin
            send_word(0);
            if (i == board.hps_io.STRLEN) begin
                if (HPS_BUS[7:0] !== 0 || !fields || field != "V,NDS4MiSTer 2.0.1")
                    $fatal(1,"Missing or invalid final version field: %s",field);
            end else if (HPS_BUS[7:0] == ";") begin
                if (!fields && field != "NDS") $fatal(1,"Core ID changed: %s",field);
                if ((fields==3 && field!="H0D3FC4,BINROM,Load DS firmware") ||
                    (fields==4 && field!="h0H5D3FC2,BINROM,Load ARM9 BIOS") ||
                    (fields==5 && field!="h0h5H6D3FC3,BINROM,Load ARM7 BIOS"))
                    $fatal(1,"Unexpected remembered file field %0d: %s",fields,field);
                fields++;
                field = "";
            end else begin
                if (!HPS_BUS[7:0]) $fatal(1,"Early end of menu at byte %0d",i);
                field = {field, HPS_BUS[7:0]};
            end
        end
        finish_cmd();
        $display("PASS Main reads NDS ID and NDS4MiSTer 2.0.1 version over UIO_GET_STRING");
    endtask
    reg [7:0] bootfile [0:131071];
    task automatic upload(input [15:0] idx, input integer bytes);
        reg [31:0] data;
        int fd;
        bit numbered;
        numbered = idx[5:0]==0;
        if (numbered) begin
            case (idx)
                0: fd = $fopen("build/free_boot/boot0.rom","rb");
                64: fd = $fopen("build/free_boot/boot1.rom","rb");
                192: fd = $fopen("vendor/GuardianSoul/sw/savestate/ss.bin","rb");
                default: fd = $fopen("build/free_boot/boot2.rom","rb");
            endcase
            if (!fd || $fread(bootfile,fd) != bytes) $fatal(1,"Missing or truncated open boot file");
            $fclose(fd);
        end
        fp=1;
        send_word('h55);
        send_word(idx);
        finish_cmd();
        fp=1;
        send_word('h53);
        send_word('hff);
        if (idx==1 && $test$plusargs("direct")) begin
            // Main supplies the 32-bit size, writes the complete mapped
            // image, mounts the save and then drops download.
            send_word(bytes[15:0]);
            send_word(bytes[31:16]);
            finish_cmd();
            for (integer i=0; i<bytes; i=i+8) begin
                if (!board.reset_ds || board.complete || board.ioctl_wr || !board.cart_download)
                    $fatal(1,"DS ran during a mapped upload");
                ram[index64('h28000000+i)] = {cart(i+4),cart(i)};
                @(negedge clk_sys);
            end
            $display("PASS direct cartridge copy under reset, %d bytes",bytes);
        end else begin
            finish_cmd();
            fp=1;
            send_word('h54);
            for (integer i=0; i<bytes; i=i+2) begin
                data = idx==1 ? cart(i & ~3) : 32'd0;
                if (numbered) send_word({bootfile[i+1],bootfile[i]});
                else if (idx==1) send_word(i[1] ? data[31:16] : data[15:0]);
                else send_word(16'hca00 | idx);
            end
            finish_cmd();
        end
        if (idx==1) begin
            uio=1;
            send_word('h1d);
            repeat (4) send_word(0);
            finish_cmd();
            uio=1;
            send_word('h1c);
            send_word(1);
            finish_cmd();
        end
        fp=1;
        send_word('h53);
        send_word(0);
        finish_cmd();
        while(wait_host) @(negedge clk_sys);
    endtask
    // These marker-filled files are inert. Stop the menu after the FPGA
    // copies both BIOS images, before it can execute the synthetic vectors.
    bit picking = 0, staging_at_startup = 0;
    integer menu9 = 0, menu7 = 0, game9 = 0, game7 = 0;
    always @(posedge clk_sys) begin
        if (staging_at_startup && (!board.reset_ds || board.complete || board.fw_boot ||
                                   running || board.cart_download || board.cart_loaded))
            $fatal(1,"Automatic file selection started the DS or mounted a cartridge");
        if (picking && (board.reset_ds || !running || !board.complete || board.fw_boot ||
                        !board.fw_half || board.loading || !board.profile_active))
            $fatal(1,"File picker disturbed the active cartridge");
        if (board.fw_boot && (board.console.ds.fw_half || board.sv_wr || board.save_type ||
                              board.fw_put || board.allow_states || board.console.profile_area))
            $fatal(1,"Game settings, save or state exposed to system menu");
        if (DDRAM_RD && !DDRAM_BUSY && phys >= 'h24000000 && phys < 'h24300000) begin
            if (phys[19] != board.fw_boot) $fatal(1,"Wrong bank at %h",phys);
            case (phys[21:20])
                0: if (phys[19]) menu9++; else game9++;
                1: if (phys[19]) menu7++; else game7++;
                default: ;
            endcase
        end
    end
    task automatic pulse_action(input [15:0] action);
        uio=1; send_word('h1e); send_word(action);
        repeat(7) send_word(0); finish_cmd();
        uio=1; send_word('h1e); repeat(8) send_word(0); finish_cmd();
    endtask
    // Main loads FC files in CONF_STR order before the numbered .rom files.
    // Check the actual mask that Main reads, including D3 (transfer busy).
    task automatic check_firmware_mask(input [15:0] expected);
        uio=1; send_word('h2e); send_word(0);
        if ((HPS_BUS[15:0] & 16'h0069) !== expected ||
            board.firmware_ready !== (expected==16'h0061) || board.file_fault)
            $fatal(1,"Firmware mask expected %h, got %h",expected,HPS_BUS[15:0]);
        finish_cmd();
    endtask
    task automatic check_live_pickers;
        picking=1;
        upload(4,262144);
        if (!board.full_firmware || board.firmware_ready) $fatal(1,"firmware picker");
        pulse_action(128);
        upload(2,4096);
        if (!board.bios9_ready || board.firmware_ready) $fatal(1,"ARM9 picker");
        upload(3,16384);
        if (!board.firmware_ready || board.file_fault || board.firmware_busy) $fatal(1,"ARM7 picker");
        picking=0;
        $display("PASS all three menu picks and premature Boot action left running game intact");
    endtask
    task automatic check_menu_banks;
        integer initial9, initial7;
        wait (running); @(negedge clk_sys);
        if ($test$plusargs("menu_autoload")) begin
            if (board.fw_boot || !board.console.ds.fw_half || !board.profile_active ||
                game9!=1024 || game7!=4096 || menu9!=0 || menu7!=0)
                $fatal(1,"Preloaded menu changed the first game boot");
            check_firmware_mask(16'h0061);
            $display("PASS first game read only FreeBIOS after menu autoload");
        end else check_live_pickers();
        if (ram[index64('h24080000)]!={4{16'hca02}} || ram[index64('h24183ff8)]!={4{16'hca03}} ||
            ram[index64('h242bfff8)]!={4{16'hca04}}) $fatal(1,"Menu data lost");
        pulse_action(128);
        if (!board.fw_boot || !board.reset_ds) $fatal(1,"Explicit menu boot missed");
        wait (!board.reset_ds && running); @(negedge clk_sys);
        if (menu9!=1024 || menu7!=4096) $fatal(1,"Menu BIOS reads %d/%d",menu9,menu7);
        initial9=game9; initial7=game7;
        upload(1,4096);
        wait (!board.reset_ds && running); @(negedge clk_sys);
        if (board.fw_boot || !board.console.ds.fw_half || !board.firmware_ready ||
            game9-initial9!=1024 || game7-initial7!=4096) $fatal(1,"Game failed to return to generated kit");
        $display("PASS explicit menu boot read separate banks and FS1 returned to both FreeBIOS images");
    endtask
    // Exercise the actual Main status write and menu-mask read protocol.
    task automatic grid_choice(input bit full, input [1:0] strength_sel);
        reg [15:0] opts;
        opts=0; opts[1]=full; opts[9:8]=strength_sel;
        uio=1;
        send_word('h1e);
        send_word(0);
        send_word(opts);
        repeat (6) send_word(0);
        finish_cmd();
        uio=1;
        send_word('h2e);
        send_word(0);
        if (HPS_BUS[4] !== full || board.status[25:24]!==strength_sel ||
            board.GRID_MODE !== (full ? 2'b00 : strength_sel))
            $fatal(1,"D4 mismatch full=%d mask=%h strength=%d output=%d",
                   full,HPS_BUS[15:0],strength_sel,board.GRID_MODE);
        finish_cmd();
    endtask
    // Verify the second disk through real slot-tagged SPI commands.
    task automatic check_settings;
        uio=1;
        send_word('h1d); send_word(1024); repeat(3) send_word(0);
        finish_cmd();
        uio=1; send_word('h1c); send_word(2); finish_cmd();
        for(integer n=0;n<2;n++) begin
            if(!board.prefs_rd || board.sd_rd || board.prefs_lba!=n)
                $fatal(1,"settings image read");
            uio=1;send_word('h117);
            for(integer i=0;i<256;i++) case(i)
                0: send_word('h444e);
                1: send_word('h3253);
                2: send_word('h5250);
                3: send_word('h3146);
                21: send_word('h2310);
                default: send_word(0);
            endcase
            finish_cmd();
            repeat(4) @(negedge clk_sys);
        end
        if(board.prefs_busy || board.prefs_fault || !board.settings.present)
            $fatal(1,"Main profile mount failed");
        $display("PASS settings mount through stock hps_io slot 1, independent cartridge slot 0");
    endtask
    task automatic check_controls;
        for (integer selection=0; selection<4; selection++) begin
            uio=1; send_word('h1e); send_word(0); send_word(selection<<2);
            repeat(6) send_word(0); finish_cmd();
            if (board.video.fps_sel != (selection==3 ? 0 : selection))
                $fatal(1,"Legacy audio counter exposed to user");
        end
        $display("PASS FPS Off, Simple, Detailed with safe fallback for old Audio setting");
        for(integer old=0;old<4;old++) begin
            uio=1;send_word('h1e);send_word(0);send_word(16'h0020);
            send_word(old<<4);repeat(5) send_word(0);finish_cmd();
            uio=1;send_word('h2e);send_word(0);
            if(!HPS_BUS[7] || board.cursor || board.status[37:36]!=old[1:0]) $fatal(1,"AA or legacy cursor");
            finish_cmd();
        end
        $display("PASS disabled AA at reduced resolution, legacy cursor settings ignored");
    endtask
    // Main sends the right stick separately from the left stick and buttons.
    // Exercise the complete path to the DS stylus before the first VBlank.
    task automatic send_stick(input [15:0] command, player, yx);
        uio=1;
        send_word(command);
        send_word(player);
        send_word(yx);
        finish_cmd();
    endtask
    task automatic check_stylus;
        // Player 1, right and up. Left stick and Player 2 must leave it alone.
        send_stick('h3d,0,16'hc040);
        send_stick('h1a,0,16'h40c0);
        send_stick('h3d,1,16'h40c0);
        if ({board.pen_x,board.pen_y,board.pen} !== {8'd192,8'd48,1'b0})
            $fatal(1,"Right stick did not move P1 stylus independently");
        uio=1;
        send_word('h02);
        send_word(16'h1000);
        finish_cmd();
        if (!board.pen || !board.cursor) $fatal(1,"Touch did not hold stylus");
        send_stick('h3d,0,16'h40c0);
        if ({board.pen_x,board.pen_y,board.pen} !== {8'd64,8'd144,1'b1})
            $fatal(1,"P1 stylus drag failed");
        uio=1;
        send_word('h02);
        send_word(0);
        finish_cmd();
        send_stick('h1a,0,0);
        send_stick('h3d,1,0);
        send_stick('h3d,0,0);
        if ({board.pen_x,board.pen_y,board.pen} !== {8'd128,8'd96,1'b0})
            $fatal(1,"P1 stylus did not release and center");
        $display("PASS Main right-stick command, P1 isolation, touch, drag and release");
    endtask
    initial begin
        repeat (12) @(negedge clk_sys);
        rst_mem=0;
        rst_sys=0;
        wait (ready);
        @(negedge clk_sys);
        check_version();
        if ($test$plusargs("menu_autoload")) begin
            staging_at_startup=1;
            uio=1; send_word('h1e); send_word(1); repeat(7) send_word(0); finish_cmd();
            upload(4,262144); check_firmware_mask(16'h0001);
            upload(2,4096);   check_firmware_mask(16'h0021);
            upload(3,16384);  check_firmware_mask(16'h0061);
            if (board.bios_loaded || board.fw_half || board.profile_active)
                $fatal(1,"Menu images marked game kit ready");
        end
        upload(0, 4096);
        upload(64, 16384);
        upload(128, 131072);
        upload(192, 16384);
        if ($test$plusargs("menu_autoload")) begin
            uio=1; send_word('h1e); repeat(8) send_word(0); finish_cmd();
            repeat(1100) @(negedge clk_sys);
            check_firmware_mask(16'h0061);
            if (!board.bios_loaded || !board.fw_half) $fatal(1,"Generated kit missing");
            staging_at_startup=0;
            $display("PASS FC4/FC2/FC3 before numbered files, enabled Boot DS firmware, empty DS idle");
        end else if ($test$plusargs("free_boot")) begin
            check_firmware_mask(0);
            $display("PASS generated boot kit selects firmware file picker, blocks reset stubs");
        end
        check_settings();
        if ($test$plusargs("startup_menu")) startup_menu();
        check_controls();
        if (!board.state_program) $fatal(1,"State program not loaded");
        if (!board.reset_ds || board.complete) $fatal(1, "Missing ROM not blocked");
        // No integral fit exists until the first video configure/VBlank.
        wait (board.VIDEO_ARX[12] && board.VIDEO_ARY[12]);
        @(negedge clk_sys);
        for (int grid=0; grid<4; grid++) begin
            grid_choice(0,grid[1:0]);
            grid_choice(1,grid[1:0]);
            grid_choice(0,grid[1:0]);
        end
        grid_choice(0,0);
        $display("PASS NDS OSD D4 mask via Main for all four strengths and Full Screen bypass");
        // A quick MGL launch can begin a cartridge before the simulated
        // press expires. Its pending loader does not consume menu keys.
        if ($test$plusargs("shortcut")) begin
            uio=1; send_word('h29); finish_cmd();
            if (board.BUTTONS!==1) $fatal(1,"Missing startup button before shortcut");
            uio=1; send_word('h01); send_word(1); finish_cmd();
        end
        if (gap48) write_options(128'd4 << 40);
        upload(1,4096);
        if ($test$plusargs("shortcut")) begin
            if (board.BUTTONS!==0) $fatal(1,"Shortcut did not cancel menu");
            uio=1; send_word('h01); send_word(0); finish_cmd();
            uio=1; send_word('h29); finish_cmd();
            if (board.BUTTONS!==0) $fatal(1,"Reopened during shortcut");
            $display("PASS automatic cartridge launch cancels the menu request and stays closed");
        end
        if (board.rom_size != 4096 || !board.complete || !board.fw_half || board.file_fault)
            $fatal(1,"MiSTer file protocol failed %d %h", board.rom_size, board.loader.loaded);
        wait (!board.reset_ds);
        if (board.save_fault || board.loading || board.busy) $fatal(1,"Save init failed");
        @(negedge clk_sys);
        check_stylus();
        if ($test$plusargs("menu_banks") || $test$plusargs("menu_autoload")) check_menu_banks();
        $display("PASS MiSTer IOCTL transport, boot files and blank cartridge save at clock %d",clk_count);
    end
    integer last_hs=0, last_vs=0;
    reg old_hs=0, old_vs=0;
    // Cross-check the actual MiSTer output independently of the DS pixel
    // bus, including the line-store readback with Auto hiding the idle cursor.
    integer displayed=0;
    always @(posedge clk_sys) if (frame != 0 && CE_PIXEL && VGA_DE) begin
        integer x, y;
        bit bottom;
        reg [23:0] expected;
        bottom = displayed >= 256*(gap48 ? 240 : 200);
        x = displayed % 256;
        y = displayed / 256 - (bottom ? (gap48 ? 240 : 200) : 0);
        if (y>=192) expected = 24'd0;
        else if (bottom == board.disp_swap) expected = 24'h00fb00;
        else if (draw_quad && x >= 64 && x < 192 && y >= 48 && y < 144)
            expected = 24'h0000ff;
        else expected = 24'hfb0000;
        if (board.BUTTONS!=0) $fatal(1,"Startup menu reopened during gameplay");
        if (board.cursor) $fatal(1,"Idle Auto cursor unexpectedly visible");
        if (board.frame_error) $fatal(1,"Missed frame deadline");
        if ({VGA_R,VGA_G,VGA_B} !== expected)
            $fatal(1, "MiSTer pixel %d expected %h got %h", displayed, expected, {VGA_R,VGA_G,VGA_B});
        displayed = displayed + 1;
    end
    always @(posedge clk_sys) if (CE_PIXEL && running) begin
        if (VGA_HS && !old_hs) begin
            if (last_hs!=0 && clk_count-last_hs!=2130 && frame!=0) $fatal(1,"MiSTer HS period");
            last_hs=clk_count;
        end
        if (VGA_VS && !old_vs) begin
            if (last_vs!=0 && clk_count-last_vs!=1120380 && frame!=0) $fatal(1,"MiSTer VS period");
            last_vs=clk_count;
        end
        old_hs=VGA_HS;
        old_vs=VGA_VS;
    end
