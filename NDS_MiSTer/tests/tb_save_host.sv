// SPDX-License-Identifier: GPL-3.0-or-later
// Real MiSTer protocol attached to the save bridge and a model of save RAM.
`timescale 1ns/1ps
`default_nettype none
module tb_save_host;
    reg clk = 0, reset = 1, sv_wr = 0, idle = 1;
    wire cart_download, cart_loaded, loader_fault, dl_valid;
    wire ioctl_download, ioctl_wr, ioctl_wait;
    wire [15:0] ioctl_index, ioctl_dout, dl_data;
    wire [29:0] dl_addr;
    wire [26:0] ioctl_addr;
    wire [31:0] ioctl_size, rom_size;
    always #5 clk = !clk;
    reg [15:0] din = 0;
    reg strobe = 0, enable = 0, fio = 0;
    wire [45:0] HPS_BUS;
    assign HPS_BUS[45:38] = 0;
    assign HPS_BUS[35:33] = {fio,enable,strobe};
    assign HPS_BUS[31:16] = din;
    wire [127:0] status;
    wire sd_rd, sd_wr, sd_ack, sd_buff_wr, img_mounted, img_readonly;
    wire [63:0] img_size;
    wire [31:0] sd_lba, lba [0:0];
    wire [5:0] blocks [0:0];
    wire [15:0] sd_buff_dout, sd_buff_din, data [0:0];
    wire [12:0] addr;
    wire [7:0] sd_buff_addr = addr[7:0];
    assign lba[0] = sd_lba;
    assign blocks[0] = 0;
    assign data[0] = sd_buff_din;
    hps_io #(.CONF_STR("GuardianDS;;"), .WIDE(1)) host (
        .clk_sys(clk), .HPS_BUS, .status, .ioctl_wait, .img_mounted,
        .ioctl_download, .ioctl_index, .ioctl_addr, .ioctl_wr, .ioctl_dout, .ioctl_size,
        .img_size, .img_readonly, .sd_lba(lba), .sd_blk_cnt(blocks), .sd_rd,
        .sd_wr, .sd_ack, .sd_buff_wr, .sd_buff_addr(addr), .sd_buff_dout, .sd_buff_din(data));
    guardian_loader loader (
        .clk, .reset, .ioctl_download, .ioctl_wr, .ioctl_index, .ioctl_dout, .ioctl_addr,
        .ioctl_size, .ioctl_wait, .dl_valid, .dl_addr, .dl_data, .dl_ready(1'b1),
        .idle, .cart_download, .cart_loaded, .fault(loader_fault), .rom_size,
        .complete(), .fw_half(), .bios_loaded(), .state_program(),
        .full_firmware(), .bios9_ready(), .bios7_ready());
    wire save_req, save_we, loading, busy, fault, dirty;
    wire [23:2] save_addr;
    wire [1:0] nand_kind=0;
    wire [23:2] nand_changed_addr=0;
    wire [3:0] save_be;
    wire [31:0] save_wdata;
    wire [20:0] sv_loaded;
    wire [7:0] save_info;
    wire save_ack = save_req;
    reg save_rvalid = 0;
    reg [31:0] save_rdata;
    reg [31:0] ram [0:262143];
    // Exercise the production writeback path, shortening only the idle timer.
    localparam integer QUIET_BITS = 5;
    localparam integer QUIET_CLOCKS = (1 << QUIET_BITS) - 1;
    wire flush;
    guardian_autosave #(.QUIET_BITS(QUIET_BITS)) autosave (
        .clk_sys(clk), .reset_ds(reset || loading), .dirty, .sv_wr, .busy,
        .state_busy(1'b0), .fw_boot(1'b0), .save_fault(fault), .flush);
    guardian_save bridge (.save_type(3'd2), .*);
    always @(posedge clk) begin
        save_rvalid <= save_req && !save_we;
        if (save_req && save_we) ram[save_addr] <= save_wdata;
        if (save_req && !save_we) save_rdata <= ram[save_addr];
        if (fault) $fatal(1,"SD protocol fault");
    end
    integer writes = 0;
    always @(posedge clk) if (dl_valid) begin
        if (dl_addr !== {writes[28:0],1'b0} || dl_data !== 16'(writes+123))
            $fatal(1,"Fallback write was not relative to byte zero");
        writes <= writes+1;
    end
    task automatic fio_word(input [15:0] word_in);
        while (ioctl_wait) @(negedge clk);
        fio=1; strobe=1; din=word_in;
        @(negedge clk);
        strobe=0;
        repeat(4) @(negedge clk);
    endtask
    task automatic fio_end;
        fio=0;
        repeat(5) @(negedge clk);
    endtask
    task automatic begin_cart(input [31:0] bytes, input integer words);
        fio_word('h55); fio_word(1); fio_end();
        fio_word('h53); fio_word('hff);
        if (words>=1) fio_word(bytes[15:0]);
        if (words>=2) fio_word(bytes[31:16]);
        if (words>=3) fio_word('habcd);
        fio_end();
        if (!cart_download || cart_loaded) $fatal(1,"Bad start state");
        if ((words==0 || words==2) && ioctl_size!==bytes)
            $fatal(1,"File length mismatch %h vs %h",ioctl_size,bytes);
    endtask
    task automatic end_cart(input bit invalid);
        fio_word('h53); fio_word(0); fio_end();
        if (cart_download || loader_fault!==invalid || cart_loaded===invalid)
            $fatal(1,"Bad commit state");
    endtask
    task automatic send(input [15:0] word_in);
        enable=1;
        strobe=1;
        din=word_in;
        @(negedge clk);
        strobe=0;
        repeat(4) @(negedge clk);
    endtask
    task automatic finish_cmd;
        enable=0;
        repeat(5) @(negedge clk);
    endtask
    function automatic [15:0] pattern(input int i);
        return 16'(i*37 + 789);
    endfunction
    task automatic poll(input int sector, input bit writing);
        while (!(sd_rd || sd_wr)) @(negedge clk);
        send('h16);
        if (HPS_BUS[1:0] !== {writing,!writing}) $fatal(1,"Bad SD operation");
        send(0); send(0);
        if (HPS_BUS[15:0] !== sector[15:0]) $fatal(1,"Bad sector");
        send(0);
        if (HPS_BUS[15:0] !== 0) $fatal(1,"Bad high address bits");
        finish_cmd();
    endtask
    task automatic readback(input bit retry);
        reg [15:0] expected;
        for (int s=0;s<16;s++) begin
            poll(s,1);
            send('h18);
            for (int i=0;i<256;i++) begin
                send(0);
                expected = ~pattern(s*256+i);
                if (retry && s==0 && i<2) expected = i==0 ? 16'hbeef : 16'hcafe;
                if (HPS_BUS[15:0] !== expected)
                    $fatal(1,"Writeback pass %0d sector %0d word %0d", retry, s, i);
            end
            finish_cmd();
            // The first sector is on disk. A fresh game write to that sector
            // during the transfer must cause a complete second pass.
            if (!retry && s==0) begin
                if (!busy) $fatal(1,"Expected an active store");
                ram[0]=32'hcafebeef;
                sv_wr=1; @(negedge clk); sv_wr=0;
            end
        end
    endtask
    initial begin
        repeat(5) @(negedge clk);
        reset=0;
        // Legacy addressless, truncated, overlong and out-of-range commands
        // must not boot a previous cartridge with no data.
        begin_cart(0,0); end_cart(1);
        begin_cart(4096,1); end_cart(1);
        begin_cart(4096,3); end_cart(1);
        begin_cart(32'h20001000,2); end_cart(1);
        begin_cart(32'h20000000,2); end_cart(1);
        if (writes!=0) $fatal(1,"FIO header sent as data");
        // Larger than the physical aperture. SPI starts at size modulo
        // 128 MiB but the first byte must still map to ROM offset 0.
        begin_cart(32'h19323000,2);
        fio_word('h54); fio_word(123); fio_word(124); fio_end();
        if (writes!=2) $fatal(1,"Fallback did not forward data");
        end_cart(1); // explicitly abort an incomplete serial transfer
        // Stock Main mounts its save in the middle of the direct load.
        begin_cart(32'h18000000,2);
        send('h1d); send(8192); repeat (3) send(0);
        finish_cmd();
        send('h1c); send(1);
        finish_cmd();
        idle=0;
        fio_word('h53); fio_word(0); fio_end();
        if (!ioctl_wait || cart_loaded || sd_rd || sd_wr)
            $fatal(1,"Committed before memory was idle");
        idle=1;
        repeat (5) @(negedge clk);
        if (!cart_loaded || rom_size!==32'h18000000 || writes!=2 || loader_fault)
            $fatal(1,"Direct load required serial data");
        $display("PASS direct DDR stock FIO, 384 MiB, interrupted fallback, malformed FIO and save mount");
        for (int s=0;s<16;s++) begin
            poll(s,0);
            send('h17);
            for (int i=0;i<256;i++) send(pattern(s*256+i));
            finish_cmd();
        end
        while(loading) @(negedge clk);
        if (save_info!=10 || dirty || busy || ram[2048] !== '1) $fatal(1,"Initialization");
        for (int i=0;i<2048;i++) begin
            if (ram[i] !== {pattern(2*i+1),pattern(2*i)}) $fatal(1,"Load word %0d",i);
            ram[i] = ~ram[i];
        end
        sv_wr=1; @(negedge clk); sv_wr=0;
        if (!dirty) $fatal(1,"Dirty flag");
        // No OSD or status writes. Debounce a second game write and ensure
        // that the bridge starts only after a full quiet interval.
        repeat (QUIET_CLOCKS-1) @(negedge clk);
        sv_wr=1; @(negedge clk); sv_wr=0;
        repeat (QUIET_CLOCKS-1) begin
            @(negedge clk);
            if (flush || busy || sd_wr) $fatal(1,"Writeback started early");
        end
        @(negedge clk);
        if (!flush) $fatal(1,"Missing automatic writeback");
        readback(0);
        if (!dirty || busy || fault) $fatal(1,"Lost a write during transfer");
        readback(1);
        repeat (2*QUIET_CLOCKS) begin
            @(negedge clk);
            if (dirty || busy || fault || flush || sd_wr)
                $fatal(1,"Completed writeback failed to stay idle");
        end
        $display("PASS stock hps_io 8 KiB save load, automatic writeback and mid-transfer retry, 16 sectors per pass");
        $finish;
    end
    initial begin repeat (500000) @(posedge clk); $fatal(1,"Timeout"); end
endmodule
`default_nettype wire
