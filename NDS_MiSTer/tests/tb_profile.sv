// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
`default_nettype none
module tb_profile;
    reg clk_sys=0, rst_sys=1,cart_download=0;
    always #5 clk_sys=!clk_sys;
    reg [64:0] rtc=0;
    reg [47:0] rtc_fields=0;
    reg [2:0] rtc_weekday=0;
    reg rtc_edit=0;
    wire [47:0] ds_calendar;
    wire [2:0] weekday_delta;
    reg dl_valid=0,dl_ready=1,fw_put=0;
    reg [29:0] dl_addr=0;
    reg [15:0] dl_data=0;
    reg [8:0] fw_pos=0;
    reg [7:0] fw_byte=0;
    wire [31:0] profile_word;
    wire profile_active,prefs_rd,prefs_wr,prefs_fault,prefs_busy;
    wire [31:0] prefs_lba;
    wire [15:0] prefs_data;
    reg mount=0,ack=0,img_readonly=0,sd_buff_wr=0;
    reg [63:0] img_size=1024;
    reg [7:0] sd_buff_addr=0;
    reg [15:0] sd_buff_dout=0;
    guardian_profile #(.TIMEOUT_BITS(13),.QUIET_BITS(5)) dut(.*);
    reg [15:0] disk[0:511];
    reg [7:0] flash[0:131071],userpage[0:511];
    integer writes=0,reads=0,fd;
    reg damaged=0;
    function automatic [15:0] page_crc(input integer off);
        reg [15:0] c;
        begin
            c=16'hffff;
            for(integer i=0;i<112;i=i+1) begin
                c=c^userpage[off+i];
                for(integer j=0;j<8;j=j+1) c=c[0] ? ((c>>1)^16'ha001) : c>>1;
            end
            page_crc=c;
        end
    endfunction
    initial forever begin
        @(negedge clk_sys);
        if(prefs_wr || prefs_rd) begin
            if(prefs_lba>1 || (prefs_wr && img_readonly)) $fatal(1,"unsafe write");
            ack=1;
            if(prefs_rd) begin
                reads++;
                @(negedge clk_sys);
                for(integer i=0;i<256;i++) begin
                    sd_buff_addr=i;
                    sd_buff_dout=disk[256*prefs_lba+i];
                    sd_buff_wr=1;
                    @(negedge clk_sys);
                end
                sd_buff_wr=0;
            end else begin
                writes++;
                for(integer i=0;i<256;i++) begin
                    sd_buff_addr=i;
                    repeat(2) @(negedge clk_sys);
                    disk[256*prefs_lba+i]=prefs_data ^ (damaged && i==5);
                end
            end
            ack=0;
        end
    end
    task automatic boot(input [47:0] now_bcd,input [2:0] dow);
        rst_sys=1; rtc=0;
        repeat(5) @(negedge clk_sys);
        rst_sys=0;
        for(integer i=0;i<512;i+=2) begin
            dl_addr=30'h1021fe00+i;
            dl_valid=1;
            dl_data={flash[131072-511+i],flash[131072-512+i]};
            @(negedge clk_sys);
        end
        dl_valid=0;
        mount=1;
        repeat(4) @(negedge clk_sys);
        mount=0;
        if(now_bcd!=0) rtc={1'b1,8'h40,5'd0,dow,now_bcd};
        repeat(5) @(negedge clk_sys);
        while(prefs_busy) @(negedge clk_sys);
        repeat(3) @(negedge clk_sys);
        if(!profile_active) $fatal(1,"firmware mirror not loaded");
    endtask
    task automatic capture;
        for(integer i=0;i<512;i+=4) begin
            fw_pos=i;
            @(negedge clk_sys);
            {userpage[i+3],userpage[i+2],userpage[i+1],userpage[i]}=profile_word;
        end
    endtask
    task automatic upload;
        for(integer i=0;i<116;i++) begin
            fw_put=1; fw_pos=i; fw_byte=userpage[i];
            @(negedge clk_sys);
        end
        fw_put=0;
        repeat(400) @(negedge clk_sys);
        while(prefs_busy) @(negedge clk_sys);
    endtask
    task automatic edit(input [47:0] d,input [2:0] dw);
        rtc_edit=1;rtc_fields=d;rtc_weekday=dw;
        @(negedge clk_sys);rtc_edit=0;
        repeat(80) @(negedge clk_sys);
        while(prefs_busy) @(negedge clk_sys);
        repeat(1200) @(negedge clk_sys);
    endtask
    initial begin
        fd=$fopen("build/free_boot/boot2.rom","rb");
        if(!fd || $fread(flash,fd)!=131072) $fatal(1,"boot2.rom required");
        $fclose(fd);
        for(integer i=0;i<512;i++) disk[i]=0;
        for(integer i=0;i<512;i+=256) begin
            disk[i]=16'h444e; disk[i+1]=16'h3253;disk[i+2]=16'h5250;disk[i+3]=16'h3146;
            disk[i+21]=16'h2310;
        end
        boot(48'h240228235955,3);
        if(ds_calendar!==48'h240228235955 || writes || prefs_fault) $fatal(1,"initial clock");
        capture();
        if(page_crc(0)!={userpage[115],userpage[114]}) $fatal(1,"input CRC");
        userpage[2]=14;userpage[3]=11;userpage[4]=29;userpage[6]=8'h5a;userpage[100]=8'h2c;
        userpage[90]=17; // calibration must come from original image
        upload();
        if(writes) $fatal(1,"bad CRC persisted");
        {userpage[115],userpage[114]}=page_crc(0);
        upload();
        if(writes!=1 || prefs_fault) $fatal(1,"profile write");
        edit(48'h240229000005,0);
        if(writes!=2 || ds_calendar!==rtc_fields || weekday_delta!==3 || prefs_fault) $fatal(1,"edit");
        boot(48'h240229235956,4);
        if(ds_calendar!==48'h240301000006 || weekday_delta!==3 || prefs_fault) $fatal(1,"leap reload %h",ds_calendar);
        capture();
        for(integer k=0;k<512;k+=256) begin
            if({userpage[k+2],userpage[k+3],userpage[k+4],userpage[k+6]}!==32'h0e0b1d5a ||
                userpage[k+100]!==8'h34 || userpage[k+90]!=flash[131072-512+k+90] ||
                page_crc(k)!=={userpage[k+115],userpage[k+114]}) $fatal(1,"profile or calibration at %d",k);
        end
        damaged=1;
        edit(48'h250101000000,3);
        if(!prefs_fault || writes!=3) $fatal(1,"silent disk error");
        damaged=0;
        boot(48'h241231235955,2);
        if(prefs_fault || ds_calendar!==48'h250101000005) $fatal(1,"journal fallback");
        boot(0,0);
        edit(48'h270215203000,1);
        boot(0,0);
        if(ds_calendar!==48'h270215203000 || writes!=4) $fatal(1,"offline date %h",ds_calendar);
        disk[0]=0; disk[256]=0;
        boot(48'h260101120000,4);
        edit(48'h260101120030,4);
        if(!prefs_fault || writes!=4) $fatal(1,"foreign disk accepted");
        $display("PASS profile, RTC offset, leap day, offline restore, CRC, calibration, bad disk and torn sector fallback");
        $finish;
    end
    initial begin repeat(900000) @(posedge clk_sys); $fatal(1,"timeout"); end
endmodule
`default_nettype wire
