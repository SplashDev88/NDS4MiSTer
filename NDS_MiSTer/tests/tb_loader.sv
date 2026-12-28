// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
module tb_loader;
    reg clk=0, reset=1, ioctl_download=0, ioctl_wr=0;
    reg [15:0] ioctl_index=0, ioctl_dout=0;
    reg [26:0] ioctl_addr=0;
    reg [31:0] ioctl_size=0;
    wire full_firmware, bios9_ready, bios7_ready, bios_loaded, state_program, ioctl_wait, dl_valid, cart_download, complete, fw_half, fault, cart_loaded;
    wire [31:0] rom_size;
    wire [29:0] dl_addr;
    wire [15:0] dl_data;
    reg [4:0] phase=0;
    reg [2:0] pending=0;
    wire dl_ready=phase[3:1]!=3;
    wire idle=pending==0;
    always #5 clk=!clk;
    guardian_loader dut(.*);

    reg [28:0] expected;
    reg [15:0] payload;
    integer writes=0;
    reg [7:0] kit [0:131071];
    reg from_kit=0;
    localparam [28:0] MENU9=29'h10080000, MENU7=29'h10180000, MENU_FW=29'h10280000;
    wire [2:0] menu_ready={full_firmware,bios9_ready,bios7_ready};
    wire [36:0] game={complete,fw_half,bios_loaded,cart_loaded,state_program,rom_size};
    reg [36:0] before_pick;
    reg picking=0;
    always @(posedge clk) begin
        phase<=phase+1'b1;
        if (pending!=0) pending<=pending-1'b1;
        if (dl_valid && dl_ready) begin
            if (dl_addr!=={ioctl_index==1 && expected[28],expected} || dl_data!==payload)
                $fatal(1,"download mismatch at %h: wrote %h data %h",expected,dl_addr,dl_data);
            pending<=4;
            expected<=expected+2;
            writes<=writes+1;
        end
        // Check every cycle from the first header through stalls and commit.
        // Even a one-cycle drop in complete would restart a running game.
        if (picking && game!==before_pick)
            $fatal(1,"menu index %d changed the game during transfer",ioctl_index);
        if (!picking && (ioctl_download || dl_valid || !idle) && complete)
            $fatal(1,"booted during a download or before DDR drained");
    end
    task automatic start_file(input [15:0] idx, input [28:0] base);
        @(negedge clk);
        case (idx)
            2,3,4,66,67,68: picking=1;
            default: picking=0;
        endcase
        before_pick=game;
        ioctl_download=1;
        ioctl_index=idx;
        expected=base;
        writes=0;
        @(negedge clk);
        if (cart_download!==(idx==1)) $fatal(1,"cartridge slot decode");
    endtask
    task automatic transmit(input [26:0] offset);
        while (ioctl_wait) @(negedge clk);
        ioctl_wr=1;
        ioctl_addr=offset;
        payload=from_kit ? {kit[offset+1],kit[offset]} : offset[15:0]^16'ha55a;
        ioctl_dout=payload;
        @(negedge clk);
        ioctl_wr=0;
    endtask
    task automatic finish_file(input integer target,input bit invalid);
        ioctl_download=0; // last word may still be queued
        @(negedge clk);
        while (ioctl_wait) @(negedge clk);
        if (picking && game!==before_pick)
            $fatal(1,"menu index %d changed the game on commit",ioctl_index);
        picking=0;
        if (writes!=target || fault!==invalid) $fatal(1,"writes=%d, fault=%b",writes,fault);
    endtask
    task automatic load_file(input [15:0] idx, input [28:0] base, input integer bytes, input bit invalid=0);
        start_file(idx,base);
        for (int n=0;n<bytes;n=n+2) transmit(n[26:0]);
        finish_file(bytes/2,invalid);
    endtask
    task automatic kit_file(input [15:0] idx, input [28:0] base, input integer number,
                            input integer bytes, input bit invalid=0, input bit corrupt=0);
        integer fd, got;
        fd=$fopen($sformatf("build/free_boot/boot%0d.rom",number),"rb");
        if (!fd) $fatal(1,"missing generated boot%0d.rom",number);
        got=$fread(kit,fd);
        $fclose(fd);
        if (got!=bytes) $fatal(1,"read %d bytes of boot%0d.rom",got,number);
        if (corrupt) kit[bytes-1]=kit[bytes-1]^8'h80;
        from_kit=1;
        load_file(idx,base,bytes,invalid);
        from_kit=0;
    endtask

    task automatic direct_file(input [31:0] bytes,input bit invalid);
        ioctl_size=bytes;
        start_file(1,0);
        if (complete || cart_loaded) $fatal(1,"stale cart at start");
        repeat (11) @(negedge clk);
        if (complete || cart_loaded || dl_valid || writes) $fatal(1,"early direct commit");
        finish_file(0,invalid);
        if (complete!==!invalid || cart_loaded!==!invalid || rom_size!==(invalid ? 0 : bytes))
            $fatal(1,"direct length %h, size=%h, fault=%b",bytes,rom_size,fault);
        ioctl_size=0;
    endtask
    initial begin
        repeat (4) @(negedge clk);
        reset=0;
        // A full private set can enable the menu without the numbered files.
        // It can never substitute for missing direct-boot files.
        load_file(4,MENU_FW,262144);
        load_file(2,MENU9,4096);
        load_file(67,MENU7,16384);
        load_file(1,0,4096);
        if (menu_ready!==3'b111 || !cart_loaded || bios_loaded || complete)
            $fatal(1,"private files enabled a game without the generated boot kit");
        reset=1;
        repeat (4) @(negedge clk);
        reset=0;
        if (menu_ready!==0 || cart_loaded || bios_loaded || complete)
            $fatal(1,"stale boot slots after reset");
        // A non-stub BIOS pair or a full firmware cannot be installed in
        // the numbered slots by renaming files in the game directory.
        load_file(0,29'h10000000,4096,1);
        load_file(64,29'h10100000,16384,1);
        start_file(128,29'h10200000);
        for (int n=0;n<=131072;n=n+2) transmit(n[26:0]);
        finish_file(65536,1);
        if (menu_ready!==0 || bios_loaded) $fatal(1,"invalid numbered files accepted");
        // Keep the reset vectors intact and flip just the final byte.
        kit_file(0,29'h10000000,0,4096,1,1);
        kit_file(64,29'h10100000,1,16384,1,1);
        kit_file(0,29'h10000000,0,4096);
        kit_file(64,29'h10100000,1,16384);
        kit_file(128,29'h10200000,2,131072,1,1);
        if (bios_loaded || full_firmware) $fatal(1,"corrupt settings accepted");
        kit_file(128,29'h10200000,2,131072);
        if (!fw_half || full_firmware || bios9_ready || bios7_ready || complete) $fatal(1,"128 KiB firmware");
        load_file(192,29'h11824000,16384);
        if (!state_program || !bios_loaded) $fatal(1,"state program");
        load_file(1,0,4096);
        if (!complete || !cart_loaded || rom_size!=4096) $fatal(1,"normal load");
        kit_file(68,MENU_FW,2,131072,1);
        if (menu_ready!==0) $fatal(1,"half-sized firmware enabled the menu");
        load_file(68,MENU_FW,262144);
        kit_file(2,MENU9,0,4096,1);
        kit_file(67,MENU7,1,16384,1);
        if (menu_ready!==3'b100) $fatal(1,"FreeBIOS accepted for the system menu");
        start_file(2,MENU9);
        transmit(0);
        finish_file(1,1);
        if (menu_ready!==3'b100) $fatal(1,"short BIOS accepted");
        start_file(2,MENU9);
        for (int n=0;n<=4096;n=n+2) transmit(n[26:0]);
        finish_file(2048,1);
        if (menu_ready!==3'b100) $fatal(1,"oversized BIOS accepted");
        load_file(66,MENU9,4096);
        if (menu_ready!==3'b110) $fatal(1,"menu should request ARM7 BIOS");
        load_file(3,MENU7,16384);
        if (menu_ready!==3'b111) $fatal(1,"menu BIOS pair missing");
        load_file(4,MENU_FW,262144);
        if (menu_ready!==3'b111) $fatal(1,"manual reload");
        start_file(4,MENU_FW);
        transmit(0);
        finish_file(1,1);
        if (menu_ready!==3'b011) $fatal(1,"invalid firmware still marked ready");
        load_file(4,MENU_FW,262144);
        direct_file(32'h02000000,0);
        if (menu_ready!==3'b111 || !fw_half || !bios_loaded || !state_program)
            $fatal(1,"cartridge switch after staging private files");
        $display("PASS independent game and menu banks, uninterrupted staging, BIOS signatures and partial file rejection");
        start_file(1,0);
        transmit(0); transmit(4); transmit(6);
        finish_file(1,1);
        if (cart_loaded) $fatal(1,"out-of-order cart");
        // Jump to the bounds without simulating 130 million identical words.
        start_file(1,29'h07fffffe);
        dut.count=29'h07fffffe;
        transmit(27'h7fffffe); transmit(0);
        finish_file(2,0);
        if (!complete || rom_size!='h08000002) $fatal(1,"128 MiB wrap");
        start_file(1,29'h0ffffffe);
        dut.count=29'h0ffffffe;
        transmit(27'h7fffffe);
        finish_file(1,0);
        if (!complete || rom_size!='h10000000) $fatal(1,"256 MiB boundary");
        // Cross each remaining HPS wrap and physical banking boundary.
        for (int j=256;j<512;j=j+8) begin
            start_file(1, (j<<20)-2);
            dut.count=(j<<20)-2;
            transmit(dut.count[26:0]);
            for (int i=0;i<4096;i=i+2) transmit(((j<<20)+i)&'h7ffffff);
            finish_file(2049,0);
            if (!complete || rom_size!=(j<<20)+4096) $fatal(1,"extended crossing %d",j);
        end
        start_file(1,29'h1ffffffe);
        dut.count=30'h1ffffffe;
        transmit(27'h7fffffe);
        finish_file(1,0);
        if (!complete || !cart_loaded || rom_size!=32'h20000000) $fatal(1,"512 MiB boundary");
        // Switch straight back to a small title without reloading the BIOS.
        load_file(1,0,4096);
        if (!complete || !bios_loaded || rom_size!=4096 || fault)
            $fatal(1,"upper bank retained on cartridge switch");
        start_file(1,29'h10000000);
        dut.count=30'h10000000;
        transmit(0);
        finish_file(1,1);
        if (complete || cart_loaded) $fatal(1,"incomplete 4 KiB page");
        start_file(1,29'h1ffffffe);
        dut.count=30'h1ffffffe;
        transmit(27'h7fffffe); transmit(0);
        finish_file(1,1);
        if (complete || cart_loaded) $fatal(1,"oversized cartridge");
        load_file(1,0,512);
        if (!complete || !cart_loaded || rom_size!=512 || fault)
            $fatal(1,"no recovery after oversized cartridge");
        direct_file(0,1);
        direct_file(510,1);
        direct_file(512,0);
        direct_file(4096,0);
        direct_file(32'h02000000,0);
        direct_file(32'h08000000,0);
        direct_file(32'h10000000,0);
        direct_file(32'h10000002,1);
        direct_file(32'h10001000,0);
        direct_file(32'h17fff000,0);
        direct_file(32'h18000000,0);
        direct_file(32'h18001000,1);
        direct_file(32'h20000000,1);
        direct_file(32'h20001000,1);
        direct_file(32'hffffffff,1);

        // Direct-sized transfer with data cannot use the announced length
        // to hide a short write. An overrun never issues an extra beat.
        ioctl_size=1024;
        start_file(1,0);
        for (int i=0;i<512;i=i+2) transmit(1024+i);
        finish_file(256,1);
        if (complete || cart_loaded || rom_size) $fatal(1,"incomplete transfer");
        start_file(1,0);
        for (int i=0;i<=1024;i=i+2) transmit(1024+i);
        finish_file(512,1);
        if (complete || cart_loaded || rom_size) $fatal(1,"overrun");
        // Non-power-of-two fallback. The source cursor wraps even when
        // the destination does not. Exercise both wraps and final commit.
        ioctl_size=32'h19323000;
        start_file(1,0);
        transmit(ioctl_size[26:0]);
        while (ioctl_wait) @(negedge clk);
        expected=29'h06cdcffe;
        dut.count=expected;
        transmit(27'h7fffffe);
        transmit(0);
        while (ioctl_wait) @(negedge clk);
        expected=ioctl_size-2;
        dut.count=expected;
        transmit(2*ioctl_size-2);
        finish_file(4,0);
        if (!complete || rom_size!=ioctl_size) $fatal(1,"size-relative stream");
        // A corrupt first offset cannot start a cart or leak a write.
        start_file(1,0);
        transmit(0);
        finish_file(0,1);
        ioctl_size=0;
        load_file(1,0,1024);
        if (!complete || rom_size!=1024 || fault) $fatal(1,"legacy after fast load");
        $display("PASS direct loader, stock lengths through 384 MiB, sized SPI, boundary wrap and rejection");
        $display("PASS loader, BIOS slots, 128/256 KiB firmware, DDR stalls, 512 MiB ROM wraps, banking and overflow");
        $finish;
    end
    initial #50000000 $fatal(1,"loader timeout");
endmodule
