// SPDX-License-Identifier: GPL-3.0-or-later
wire [47:0] ds_calendar, rtc_fields;
wire [2:0] weekday_delta, rtc_weekday;
wire rtc_edit, fw_put, profile_active;
wire [8:0] fw_pos;
wire [7:0] fw_byte;
wire [31:0] profile_word;
wire prefs_busy,prefs_fault,prefs_rd,prefs_wr;
wire [31:0] prefs_lba;
wire [15:0] prefs_data;
reg mount=0, ack=0, sd_buff_wr=0;
reg [7:0] sd_buff_addr;
reg [15:0] sd_buff_dout, disk[0:511];
reg [64:0] rtc=0;
guardian_profile #(.QUIET_BITS(15)) settings (
    .cart_download(1'b0), .img_readonly(1'b0), .img_size(64'd1024), .*);
bit restoring;
integer updates=0, fw_changes=0, rtc_changes=0;
initial forever begin
    integer base;
    @(negedge clk_sys);
    if (prefs_rd || prefs_wr) begin
        base=prefs_lba*256;
        ack=1;
        if (prefs_rd) begin
            @(negedge clk_sys);
            for (integer k=0;k<256;k++) begin
                sd_buff_addr=k[7:0];
                sd_buff_dout=disk[base+k];
                sd_buff_wr=1;
                @(negedge clk_sys);
            end
            sd_buff_wr=0;
        end else begin
            for (integer k=0;k<256;k++) begin
                sd_buff_addr=k[7:0];
                @(negedge clk_sys);
                disk[base+k]=prefs_data;
            end
            updates++;
        end
        ack=0;
    end
end
initial begin
    int fd,bytes;
    restoring=$test$plusargs("restore");
    if (restoring) fd=$fopen("build/profile-probe/updated.vhd","rb");
    else fd=$fopen("build/profile-probe/boot1.vhd","rb");
    if (fd==0 || $fread(disk,fd)!=1024) $fatal(1,"Missing profile fixture");
    $fclose(fd);
    for (int k=0;k<512;k++) disk[k]={<<8{disk[k]}};
    preload("build/free_boot/boot0.rom",0,4096,bytes);
    preload("build/free_boot/boot1.rom",'h20000,16384,bytes);
    preload("build/free_boot/boot2.rom",'h40000,131072,bytes);
    preload("build/profile-probe/ProfileProbe.nds",'h200000,4096,rom_bytes);
    repeat(12) @(negedge clk_sys);
    rst_sys=0;
    rst_mem=0;
    wait(ready);
    @(negedge clk_sys);
    rtc={1'b1,16'h4000,24'h261227,restoring ? 24'h204605 : 24'h204505};
    // Input from the normal loader, materialize the same user pages anew.
    for (integer j=0;j<512;j+=2) begin
        dl_valid=1;
        dl_addr=30'h1021fe00+j[29:0];
        dl_data=ram['h43fc0+j/8][8*(j%8)+:16];
        do @(posedge clk_sys); while(!dl_ready);
        @(negedge clk_sys);
    end
    dl_valid=0;
    mount=1;
    @(negedge clk_sys);
    mount=0;
    repeat(8) @(negedge clk_sys);
    wait(!prefs_busy && idle);
    @(negedge clk_sys);
    $display("Booting DS with %x, restored profile %x",ds_calendar,settings.user_record);
    reset_ds=0;
    wait(dut.ds.mon_we && dut.ds.mon_addr=='h04000180 && dut.ds.mon_master==2);
    $display("ARM7 result %d, writes %d, clock edits %d, date %x",dut.ds.mon_wdata[11:8],fw_changes,rtc_changes,rtc_fields);
    $fflush();
    if(dut.ds.mon_wdata[11:8] != (restoring ? 2 : 1)) $fatal(1,"Diagnostic failed");
    wait(px_valid && {px_rgb[17:13],px_rgb[11:7],px_rgb[5:1]}==
                     (restoring ? 15'h7c00 : 15'h03e0));
    repeat(150000) @(negedge clk_sys);
    if (prefs_busy || !profile_active) $fatal(1,"Profile still busy");
    if (restoring) begin
        if(updates!=0 || fw_changes!=0 || rtc_changes!=0 || rtc_fields!==48'h320617100505)
            $fatal(1,"Unexpected restored clock or rewrite");
        $display("PASS blue, cold reload with both settings copies, one elapsed minute");
    end else begin
        if(updates==0 || fw_changes!=116 || rtc_changes!=1 || rtc_fields!==48'h320617100405)
            $fatal(1,"Missing live update");
        fd=$fopen("build/profile-probe/updated.vhd","wb");
        for (int i=0;i<512;i++) $fwrite(fd,"%c%c",disk[i][7:0],disk[i][15:8]);
        $fclose(fd);
        $display("PASS green, validated live RTC and firmware writes and verified profile disk");
    end
    $finish;
end
always @(posedge clk_sys) begin
    if (fw_put) fw_changes++;
    if (rtc_edit) rtc_changes++;
    if (prefs_fault || chip.errors!=0 || clk_count>4_000_000)
        $fatal(1,"Diagnostic timeout or fault at %x",dut.ds.dbg_pc);
end
