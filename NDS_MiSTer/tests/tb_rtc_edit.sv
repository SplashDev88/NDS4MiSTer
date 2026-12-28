// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise the RTC through ARM7 register writes, including serial readback.
// Only the divider is shortened. No internal state is loaded or inspected.
`timescale 1ns/1ps
`default_nettype none
module tb_rtc_edit;
    reg clk=0, rst=1, tick=0, io_req=0, io_we=0;
    reg [3:0] io_be=4'b0001;
    reg [31:0] io_wdata=0;
    reg [2:0] weekday_delta=5;
    wire [31:0] io_rdata;
    wire [47:0] rtc_fields;
    wire [2:0] rtc_weekday;
    wire rtc_edit;
    nds_rtc #(.SEC_TICKS(1)) dut (.*);
    always #5 clk=!clk;

    integer edits=0;
    reg [47:0] reported;
    reg [2:0] reported_day;
    reg last_edit=0;
    always @(posedge clk) begin
        if (!rst && rtc_edit) begin
            if (last_edit || io_rdata[2]) $fatal(1,"edit is wide or asserted before CS fell");
            reported=rtc_fields;
            reported_day=rtc_weekday;
            edits++;
        end
        last_edit=rtc_edit;
    end
    task automatic reg_write(input [7:0] data);
        io_req=1; io_we=1; io_wdata={24'd0,data};
        @(negedge clk);
        io_req=0; io_we=0;
        repeat (3) @(negedge clk);
    endtask
    task automatic send_byte(input [7:0] data);
        for (integer i=0; i<8; i++) begin
            reg_write({7'b0001011,data[i]});
            reg_write({7'b0001010,data[i]});
        end
    endtask
    task automatic command(input [7:0] code);
        reg_write(8'h16); // CS high, SCK high
        send_byte(code);
    endtask
    task automatic finish_write(input bit publish);
        integer before_stop;
        before_stop=edits;
        reg_write(8'h12);
        if (edits!=before_stop+(publish ? 1 : 0))
            $fatal(1,"wrong number of edits on CS falling edge");
        if (publish && (reported!==rtc_fields || reported_day!==rtc_weekday))
            $fatal(1,"edit published stale fields");
    endtask
    task automatic date_time(input [47:0] d, input [2:0] day, input bit publish);
        command(8'h64); // DS form of date and time write (26 in register order)
        send_byte(d[47:40]); send_byte(d[39:32]); send_byte(d[31:24]);
        send_byte({5'd0,day});
        send_byte(d[23:16]); send_byte(d[15:8]); send_byte(d[7:0]);
        finish_write(publish);
    endtask
    task automatic time_only(input [23:0] t);
        command(8'h66);
        send_byte(t[23:16]); send_byte(t[15:8]); send_byte(t[7:0]);
        finish_write(1);
    endtask
    task automatic verify(input [47:0] d, input [2:0] day, input [7:0] serial_hour, input integer total);
        reg [55:0] got, want;
        if (rtc_fields!==d || rtc_weekday!==day || edits!=total)
            $fatal(1,"clock %h day %d edits %d expected %h day %d edits %d",
                rtc_fields,rtc_weekday,edits,d,day,total);
        command(8'ha6);
        for (integer j=0; j<7; j++) begin
            for (integer i=0; i<8; i++) begin
                reg_write(8'h06);
                reg_write(8'h04);
                got[48-8*j+i]=io_rdata[0];
            end
        end
        finish_write(0);
        want={d[47:24],5'd0,day,serial_hour,d[15:0]};
        if (got!==want || edits!=total) $fatal(1,"serial RTC read %h expected %h",got,want);
    endtask
    task automatic one_second;
        tick=1; @(negedge clk); tick=0;
        repeat (18) @(negedge clk);
    endtask
    task automatic power_on;
        rst=1;
        repeat (4) @(negedge clk);
        rst=0;
        repeat (24) @(negedge clk);
    endtask

    initial begin
        power_on();
        verify(48'h000101000000,0,8'h00,0);
        // ARM7 boot seed. Apply the saved weekday offset modulo seven
        // once, without creating a fresh journal entry on every boot.
        date_time(48'h240228235959,3,0);
        verify(48'h240228235959,1,8'h63,0);
        one_second();
        verify(48'h240229000000,2,8'h00,0);
        time_only(24'h111009);
        verify(48'h240229111009,2,8'h11,1);
        date_time(48'h271231235959,5,1);
        verify(48'h271231235959,5,8'h63,2);
        one_second();
        verify(48'h280101000000,6,8'h00,2);

        // Partial transfers can write live individual fields. Neither
        // an incomplete date nor a short seconds byte is a durable edit.
        command(8'h26);
        send_byte(8'h29); send_byte(8'h03);
        finish_write(0);
        verify(48'h290301000000,6,8'h00,2);
        command(8'h66);
        send_byte(8'h08); send_byte(8'h15);
        repeat(7) begin reg_write(8'h17); reg_write(8'h15); end
        finish_write(0);
        verify(48'h290301081500,6,8'h08,2);

        // Persist the canonical value after calendar normalization and
        // 12-hour conversion. Configuration writes themselves are ignored.
        date_time(48'h230229015959,0,1);
        verify(48'h230301015959,0,8'h01,3);
        command(8'h06); send_byte(8'h00); finish_write(0);
        time_only(24'h480721); // 08 PM
        verify(48'h230301200721,0,8'h48,4);
        weekday_delta=2;
        power_on();
        date_time(48'h261227155403,0,0);
        verify(48'h261227155403,2,8'h55,4);
        $display("PASS RTC serial seed and weekday delta, calendar/time edits, partial writes, leap and year rollover, 12-hour conversion, reset and readback");
        $finish;
    end
endmodule
`default_nettype wire
