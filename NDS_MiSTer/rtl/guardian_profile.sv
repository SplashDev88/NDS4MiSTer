// SPDX-License-Identifier: GPL-3.0-or-later
// Use stock Main's second automatic disk (games/NDS/boot1.vhd). Neither
// DS time nor SPI data depends on a Linux emulator or a writable boot ROM.
`default_nettype none
module guardian_calendar #(parameter integer HZ=67027964) (
    input wire clk_sys, rst_sys,
    input wire [64:0] rtc,
    input wire [47:0] rtc_fields,
    input wire [2:0] rtc_weekday,
    input wire rtc_edit, restore, cart_download,
    input wire [37:0] saved_clock,
    output reg [37:0] clock_record=0,
    output reg clock_change=0,
    output reg [47:0] ds_calendar=48'h000101000000,
    output reg [2:0] weekday_delta=0,
    output wire adjusting
);
    // Store a forward offset modulo the DS's 100-year calendar. Walk
    // seconds, then days separately, at most 122925 FPGA cycles per edit.
    localparam [47:0] EPOCH=48'h000101000000;
    function automatic [7:0] inc(input [7:0] n);
        inc = n==8'h99 ? 0 : n[3:0]==9 ? {n[7:4]+4'd1,4'd0} : n+8'd1;
    endfunction
    function automatic [7:0] days(input [15:0] ym);
        case (ym[7:0])
            8'h04,8'h06,8'h09,8'h11: days=8'h30;
            8'h02: days=ym[8] || (ym[12]^ym[9]) ? 8'h28 : 8'h29;
            default: days=8'h31;
        endcase
    endfunction
    function automatic [23:0] tomorrow(input [23:0] d);
        if (d[7:0]<days(d[23:8])) tomorrow={d[23:8],inc(d[7:0])};
        else if (d[15:8]==8'h12) tomorrow={inc(d[23:16]),16'h0101};
        else tomorrow={d[23:16],inc(d[15:8]),8'h01};
    endfunction
    function automatic [47:0] plus_one(input [47:0] n);
        if (n[7:0]!=8'h59) plus_one={n[47:8],inc(n[7:0])};
        else if (n[15:8]!=8'h59) plus_one={n[47:16],inc(n[15:8]),8'h00};
        else if (n[23:16]!=8'h23) plus_one={n[47:24],inc(n[23:16]),16'h0000};
        else plus_one={tomorrow(n[47:24]),24'd0};
    endfunction
    function automatic valid(input [47:0] n);
        begin
            valid=n[39:32]>=1 && n[39:32]<=8'h12 && n[31:24]>=1 &&
                n[31:24]<=days(n[47:32]) && n[23:16]<=8'h23 && n[15:8]<=8'h59 && n[7:0]<=8'h59;
            for(integer i=0;i<12;i=i+1)
                if (n[4*i +:4]>9) valid=0;
        end
    endfunction
    function automatic [2:0] next_day(input [2:0] n);
        next_day=n==6 ? 0 : n+3'd1;
    endfunction
    reg [47:0] host_time=EPOCH, target;
    reg [2:0] host_day=6, target_day, work_day;
    reg [26:0] divider=0;
    reg synced=0, packet=0, download_q=0, pending=0, replay=0;
    reg [15:0] day_count;
    reg [16:0] seconds_left;
    reg [2:0] state=0;
    localparam [2:0] IDLE=0, APPLY_SEC=1, APPLY_DAY=2, FIND_SEC=3, FIND_DAY=4, FINISH=5;
    localparam [26:0] LAST_TICK = HZ-1;
    wire tick = divider==LAST_TICK;
    wire incoming = rtc[64]!=packet && rtc[63:56]==8'h40 && valid(rtc[47:0]) && rtc[55:48]<7;
    wire [3:0] day_difference={1'b0,target_day}+4'd7-{1'b0,work_day};
    wire [2:0] adjustment=day_difference>=7 ? day_difference[2:0]-3'd7 : day_difference[2:0];
    assign adjusting = state!=IDLE || pending || replay;
    always @(posedge clk_sys) begin
        packet<=rtc[64];
        download_q<=cart_download;
        clock_change<=0;
        divider<=tick ? 0 : divider+1'b1;
        if (tick && synced) begin
            host_time<=plus_one(host_time);
            if (host_time[23:0]==24'h235959) host_day<=next_day(host_day);
        end
        if (incoming && !synced) begin
            synced<=1;
            divider<=0;
            host_time<=rtc[47:0];
            host_day<=rtc[50:48];
            if (!clock_record[37]) ds_calendar<=rtc[47:0];
            else if (!clock_record[36]) replay<=1;
        end
        if (restore && saved_clock[37]) begin
            clock_record<=saved_clock;
            replay<=1;
        end
        if (rtc_edit && valid(rtc_fields)) begin
            target<=rtc_fields;
            target_day<=rtc_weekday;
            pending<=1;
        end else if (cart_download && !download_q && !synced && clock_record[37] &&
                     !pending && state==IDLE) begin
            // No reliable elapsed time across a power cycle. Save the
            // offline date at a game change instead of writing each second.
            target<=ds_calendar;
            target_day<=rtc_weekday;
            pending<=1;
        end
        case (state)
            IDLE: if (!incoming && !restore && !rtc_edit) begin
                if (pending) begin
                    pending<=0;
                    work_day<=host_day;
                    ds_calendar<=host_time;
                    day_count<=0;
                    seconds_left<=0;
                    divider<=0;
                    state<=FIND_SEC;
                end else if (replay) begin
                    replay<=0;
                    ds_calendar<=clock_record[36] ? EPOCH : host_time;
                    seconds_left<=clock_record[16:0];
                    day_count<=clock_record[32:17];
                    weekday_delta<=clock_record[35:33];
                    divider<=0;
                    state<=APPLY_SEC;
                end else if (tick) ds_calendar<=plus_one(ds_calendar);
            end
            APPLY_SEC: if (seconds_left==0) state<=APPLY_DAY;
                else begin ds_calendar<=plus_one(ds_calendar); seconds_left<=seconds_left-1'b1; end
            APPLY_DAY: if (day_count==0) state<=IDLE;
                else begin ds_calendar[47:24]<=tomorrow(ds_calendar[47:24]); day_count<=day_count-1'b1; end
            FIND_SEC: if (ds_calendar[23:0]==target[23:0]) state<=FIND_DAY;
                else begin
                    if(ds_calendar[23:0]==24'h235959) work_day<=next_day(work_day);
                    ds_calendar<=plus_one(ds_calendar);
                    seconds_left<=seconds_left+1'b1;
                end
            FIND_DAY: if (ds_calendar[47:24]==target[47:24]) state<=FINISH;
                else begin
                    ds_calendar[47:24]<=tomorrow(ds_calendar[47:24]);
                    work_day<=next_day(work_day);
                    day_count<=day_count+1'b1;
                end
            FINISH: begin
                weekday_delta<=adjustment;
                clock_record<={1'b1,!synced,adjustment,day_count,seconds_left};
                clock_change<=1;
                state<=IDLE;
            end
            default: state<=IDLE;
        endcase
        if (rst_sys) begin
            divider<=0;
            ds_calendar<=EPOCH;
            host_time<=EPOCH;
            host_day<=6;
            clock_record<=0;
            weekday_delta<=0;
            synced<=0;
            state<=IDLE;
            pending<=0;
            replay<=0;
            packet<=0;
            clock_change<=0;
        end
    end
endmodule

// A shadow of the final two 256-byte user pages lets the FPGA restore
// selected settings without changing the firmware file or its calibration.
// Profile layout: color, month, day, 10 UTF-16 units, length, language.
module guardian_identity (
    input wire clk_sys, rst_sys, restore,
    input wire [207:0] saved_user,
    input wire dl_valid, dl_ready,
    input wire [29:0] dl_addr,
    input wire [15:0] dl_data,
    input wire fw_put,
    input wire [8:0] fw_pos,
    input wire [7:0] fw_byte,
    output reg [31:0] profile_word,
    output reg profile_active=0,
    output reg [207:0] user_record=0,
    output reg user_change=0,
    output wire scanning
);
    function automatic [15:0] crc_byte(input [15:0] seed,input [7:0] b);
        reg [15:0] c;
        begin
            c=seed^{8'b0,b};
            for(integer i=0;i<8;i=i+1) c=(c>>1)^(c[0] ? 16'ha001 : 16'd0);
            crc_byte=c;
        end
    endfunction
    function automatic valid_user(input [207:0] u);
        valid_user = u[7:0]<16 && u[15:8]>0 && u[15:8]<=12 && u[23:16]>0 &&
                     u[23:16]<=31 && u[199:184]<=10 && u[207:200]<8;
    endfunction
    reg [31:0] page [0:127];
    reg [31:0] fetched;
    reg [207:0] candidate;
    reg [15:0] crc;
    reg [7:0] idx;
    reg bank, patching, applying, have_profile=0;
    reg [1:0] state=0;
    localparam [1:0] IDLE=0, ADDRESS=1, PROCESS=2, CHECK=3;
    wire firmware = dl_valid && dl_ready && dl_addr[29:18]==12'h408;
    wire load_page = firmware && &dl_addr[16:9];
    wire [7:0] original = fetched[8*idx[1:0] +:8];
    // Skip offset 5 and preserve unrelated bits of the language byte.
    wire [4:0] offset = idx==100 ? 5'd25 : idx[4:0]-(idx<5 ? 5'd2 : 5'd3);
    wire setting = (idx>=2 && idx<=4) || (idx>=6 && idx<=27) || idx==100;
    wire [7:0] value = idx==100 ? {original[7:3],user_record[202:200]} : user_record[offset*8 +: 8];
    wire [7:0] merged = patching && setting ? value : original;
    wire patch_byte = state==PROCESS && patching && (setting || idx==114 || idx==115);
    wire [7:0] replacement = idx==114 ? crc[7:0] : idx==115 ? crc[15:8] : merged;
    wire [8:0] addr = load_page ? dl_addr[8:0] : fw_put ? fw_pos : {bank,idx};
    wire [3:0] mask = load_page ? (dl_addr[1] ? 4'hc : 4'h3) :
                      fw_put || patch_byte ? 4'd1<<addr[1:0] : 4'd0;
    wire [31:0] data = load_page ? {2{dl_data}} : fw_put ? {4{fw_byte}} : {4{replacement}};
    assign scanning=state!=IDLE;
    always @(posedge clk_sys) begin
        for(integer j=0;j<4;j=j+1)
            if(mask[j]) page[addr[8:2]][8*j +:8]<=data[8*j +:8];
        profile_word<=page[fw_pos[8:2]];
        fetched<=page[{bank,idx[7:2]}];
    end
    always @(posedge clk_sys) begin
        user_change<=0;
        case(state)
            ADDRESS: state<=PROCESS;
            PROCESS: begin
                if(idx<112) crc<=crc_byte(crc,merged);
                if(setting) candidate[8*offset +: 8]<=idx==100 ? original & 8'h07 : original;
                if(idx==115) state<=CHECK;
                else begin idx<=idx+1'b1; state<=ADDRESS; end
            end
            CHECK: begin
                state<=IDLE;
                idx<=0;
                if(!patching && fetched[31:16]==crc && valid_user(candidate)) begin
                    if(applying) begin patching<=1; state<=ADDRESS; end
                    else begin
                        user_change<=!have_profile || candidate!=user_record;
                        user_record<=candidate;
                        have_profile<=1;
                    end
                end else if(applying && !bank) begin bank<=1; patching<=0; state<=ADDRESS; end
                crc<=16'hffff;
            end
            default: ;
        endcase
        if(firmware && dl_addr[16:0]==0) begin profile_active<=0; state<=IDLE; end
        if(restore && valid_user(saved_user)) begin
            user_record<=saved_user;
            have_profile<=1;
        end
        if(load_page && &dl_addr[8:1]) profile_active<=1;
        if((restore && valid_user(saved_user) && profile_active) ||
           (load_page && &dl_addr[8:1] && (have_profile || (restore && valid_user(saved_user))))) begin
            state<=ADDRESS;
            idx<=0;
            bank<=0;
            applying<=1;
            patching<=0;
            crc<=16'hffff;
        end
        // The SPI flash publishes the checksum as the last halfword of
        // the settings record. A torn update never replaces the last profile.
        if(fw_put && fw_pos[7:0]==115 && profile_active) begin
            state<=ADDRESS;
            bank<=fw_pos[8];
            idx<=0;
            applying<=0;
            patching<=0;
            crc<=16'hffff;
        end
        if(rst_sys) begin
            profile_active<=0;
            have_profile<=0;
            user_record<=0;
            user_change<=0;
            state<=IDLE;
        end
    end
endmodule

// Two independent sectors. Accept only a formatted NDS settings disk,
// alternate generations, and read each update back through stock Main.
// Bytes 0..7 "NDS2PRF1", 8..9 serial, 10..41 payload, 42..43 CRC16.
module guardian_profile #(parameter integer TIMEOUT_BITS=28, QUIET_BITS=22) (
    input wire clk_sys,rst_sys,cart_download,
    input wire [64:0] rtc,
    input wire [47:0] rtc_fields,
    input wire [2:0] rtc_weekday,
    input wire rtc_edit,
    output wire [47:0] ds_calendar,
    output wire [2:0] weekday_delta,
    input wire dl_valid,dl_ready,
    input wire [29:0] dl_addr,
    input wire [15:0] dl_data,
    input wire fw_put,
    input wire [8:0] fw_pos,
    input wire [7:0] fw_byte,
    output wire [31:0] profile_word,
    output wire profile_active,
    input wire mount,ack,img_readonly,sd_buff_wr,
    input wire [63:0] img_size,
    input wire [7:0] sd_buff_addr,
    input wire [15:0] sd_buff_dout,
    output wire prefs_rd,prefs_wr,prefs_busy,
    output reg prefs_fault=0,
    output wire [31:0] prefs_lba,
    output reg [15:0] prefs_data
);
    function automatic [15:0] crc_word(input [15:0] seed,input [15:0] w);
        reg [15:0] c;
        begin
            c=seed^w;
            for(integer i=0;i<16;i=i+1) c=(c>>1)^(c[0] ? 16'ha001 : 16'd0);
            crc_word=c;
        end
    endfunction
    localparam [63:0] MAGIC=64'h314652503253444e;
    reg [255:0] best=0;
    reg restore=0;
    wire [207:0] saved_user=best[207:0];
    wire [37:0] saved_clock=best[245:208];
    wire [207:0] user_record;
    wire [37:0] clock_record;
    wire adjusting,scanning,user_change,clock_change;
    guardian_calendar calendar (.*);
    guardian_identity identity (.*);
    localparam [3:0] IDLE=0, READ_REQ=1, READ=2, TRAILER=3, CHECK=4,
        RESTORE=5, BUILD=6, WRITE_REQ=7, WRITE=8, ERROR=9;
    reg [3:0] state=IDLE;
    reg sector=0, present=0, good=0, newest=0, verify=0, dirty=0;
    reg [15:0] serial=0, crc, received_crc;
    reg [335:0] incoming, outgoing;
    reg [8:0] count;
    reg bad, sent_last;
    reg [TIMEOUT_BITS-1:0] timeout=0;
    reg [QUIET_BITS-1:0] quiet=0;
    reg mounted_q=0;
    wire [15:0] seq_in=incoming[79:64];
    wire [15:0] delta=seq_in-serial;
    wire valid=!bad && count==256 && received_crc==crc && incoming[63:0]==MAGIC &&
               incoming[335:326]==0 && incoming[323:321]<7 &&
               incoming[320:305] < 36525 && incoming[304:288]<86400;
    wire capturing=state==READ_REQ || state==READ || state==TRAILER;
    wire waiting=capturing || state==WRITE_REQ || state==WRITE;
    assign prefs_rd=state==READ_REQ;
    assign prefs_wr=state==WRITE_REQ && !prefs_fault;
    assign prefs_lba={31'd0,sector};
    assign prefs_busy=(state!=IDLE && state!=ERROR) || restore || adjusting || scanning ||
                      (dirty && present && !prefs_fault);
    always @(posedge clk_sys) begin
        prefs_data<=sd_buff_addr<21 ? outgoing[sd_buff_addr[4:0]*16 +:16] :
                    sd_buff_addr==21 ? crc : 16'd0;
        mounted_q<=mount;
        restore<=0;
        timeout<=waiting ? timeout+1'b1 : 0;
        if (dirty && !(&quiet)) quiet<=quiet+1'b1;
        if(capturing && sd_buff_wr) begin
            if(count!={1'b0,sd_buff_addr}) bad<=1;
            count<=count+1'b1;
            if(sd_buff_addr<21) begin
                incoming[sd_buff_addr[4:0]*16 +:16]<=sd_buff_dout;
                crc<=crc_word(crc,sd_buff_dout);
            end else if(sd_buff_addr==21) received_crc<=sd_buff_dout;
        end
        case(state)
            IDLE: if(present && dirty && &quiet && !adjusting && !scanning && !ack) begin
                outgoing<={10'b0,clock_record,user_record,serial+16'd1,MAGIC};
                dirty<=0;
                count<=0;
                crc<=16'hffff;
                sector<=!newest;
                state<=BUILD;
            end
            READ_REQ: if(ack) state<=READ;
            READ: if(!ack) state<=TRAILER;
            TRAILER: state<=CHECK;
            CHECK: begin
                if(verify) begin
                    if(!valid || incoming!=outgoing) state<=ERROR;
                    else begin serial<=seq_in; newest<=sector; state<=IDLE; end
                end else begin
                    if(valid && (!good || (|delta && !delta[15]))) begin
                        best<=incoming[335:80];
                        newest<=sector;
                        serial<=seq_in;
                        good<=1;
                    end
                    if(!sector) begin
                        sector<=1;
                        crc<=16'hffff;
                        count<=0;
                        bad<=0;
                        state<=READ_REQ;
                    end else state<=RESTORE;
                end
            end
            RESTORE: begin
                restore<=good;
                present<=good && !prefs_fault;
                state<=good ? IDLE : ERROR;
            end
            BUILD: begin
                crc<=crc_word(crc,outgoing[count[4:0]*16 +:16]);
                count<=count+1'b1;
                if(count==20) begin sent_last<=0; state<=WRITE_REQ; end
            end
            WRITE_REQ: if(ack) state<=WRITE;
            WRITE: begin
                if(ack && &sd_buff_addr) sent_last<=1;
                if(!ack) begin
                    verify<=1;
                    count<=0;
                    bad<=0;
                    crc<=16'hffff;
                    state<=sent_last ? READ_REQ : ERROR;
                end
            end
            ERROR: begin prefs_fault<=1; present<=0; end
            default: state<=ERROR;
        endcase
        if(clock_change || user_change) begin
            dirty<=1;
            quiet<=0;
            if(!present && state==IDLE) prefs_fault<=1;
        end
        if(&timeout) state<=ERROR;
        if(mount && !mounted_q) begin
            present<=0;
            sector<=0;
            dirty<=0;
            good<=0;
            bad<=0;
            count<=0;
            crc<=16'hffff;
            verify<=0;
            prefs_fault<=img_readonly;
            state<=img_size==1024 ? READ_REQ : ERROR;
        end
        if(rst_sys) begin
            state<=IDLE;
            present<=0;
            prefs_fault<=0;
            dirty<=0;
            restore<=0;
            timeout<=0;
            mounted_q<=0;
        end
    end
endmodule
`default_nettype wire
