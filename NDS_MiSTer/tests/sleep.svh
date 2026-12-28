// SPDX-License-Identifier: GPL-3.0-or-later
// Two short ARM programs. No BIOS dumps, game assets, forced CPU state or
// direct writes to the IRQ controller from the bench.
function automatic [31:0] sleep_cart(input int offset);
    case (offset)
        'h0c: return "1PLS";
        'h2c: return 'h28;
        'h3c: return 'h58;
        // ARM9 timer 0 and a counted RAM store/readback, echoed to IPCSYNC.
        'h200, 'h400: return 'he3a00301; // mov r0,#0x04000000
        'h204, 'h418: return 'he3a01502; // mov r1,#0x00800000
        'h208, 'h41c: return 'he5801100; // str r1,[r0,#0x100]
        'h20c: return 'he3a02402; // mov r2,#0x02000000
        'h210: return 'he3a03000;
        'h214: return 'he2833001; // loop: add r3,r3,#1
        'h218: return 'he5823100; // str r3,[r2,#0x100]
        'h21c: return 'he5924100; // ldr r4,[r2,#0x100]
        'h220: return 'he5804180; // str r4,[r0,#0x180]
        'h224: return 'heafffffa; // b loop
        // ARM7 enables only lid IRQ22 with IME off, starts its own timer,
        // then writes the wrong lane, ordinary Halt and Sleep with IRQ pending.
        'h404: return 'he3a01000;
        'h408: return 'he5801208; // IME = 0
        'h40c: return 'he3a06501; // mov r6,#0x00400000
        'h410: return 'he5806210; // IE
        'h414, 'h434, 'h450: return 'he5806214; // clear lid IF
        'h420: return 'he3a020c0;
        'h424: return 'he5c02300; // strb r2,[r0,#0x300]
        'h428: return 'he3a03080;
        'h42c: return 'he5c03301; // Halt
        'h430: return 'he5c02301; // Sleep, enabled wake already pending
        'h438: return 'he5d04136; // wait: ldrb r4,[r0,#0x136]
        'h43c: return 'he3140080; // tst r4,#0x80
        'h440: return 'h0afffffc; // beq wait
        'h444: return 'he5c02301; // Sleep until lid opens
        'h448: return 'he5905214; // read IF
        'h44c: return 'he5805180; // report IF to monitor via IPCSYNC
        'h454: return 'heafffff7; // b wait
        default: return base_cart(offset);
    endcase
endfunction

integer sleep_words=0, sleep_wakes=0, sleep_audio=0, sleep_writes=0;
always @(posedge clk_sys) if (check_sleep && !reset_ds) begin
    if (dut.ds.io_req && dut.ds.io_cpu && dut.ds.io_we && dut.ds.io_be[1] &&
        dut.ds.io_addr[23:2] == 22'hc0 && dut.ds.io_wdata[15:8] == 8'hc0)
        sleep_writes++;
    if (dut.ds.console_sleep && sleep_writes < 2) $fatal(1,"False sleep entry");
    if (audio_valid) sleep_audio++;
    if (dut.ds.mon_we && dut.ds.mon_addr == 'h04000180) begin
        if (dut.ds.mon_master == 1) begin
            sleep_words++;
            if (dut.ds.mon_wdata !== sleep_words)
                $fatal(1,"ARM9 memory sequence %h expected %d",dut.ds.mon_wdata,sleep_words);
        end
        if (dut.ds.mon_master == 2) begin
            if (!dut.ds.mon_wdata[22]) $fatal(1,"ARM7 resumed without lid IRQ");
            sleep_wakes++;
        end
    end
end

initial if ($test$plusargs("sleep")) begin
    int words, samples;
    reg [8:0] vc;
    reg [12:0] hc;
    reg [9:0] dv;
    reg [24:0] rtc_phase;
    reg [15:0] t7, t9;
    wait(running);
    wait(dut.ds.dg_halt[1]);
    @(negedge clk_sys);
    test_lid=1;
    words=sleep_words;
    vc=vcount;
    repeat (20000) @(negedge clk_sys);
    if (!running || !dut.ds.dg_halt[1] || vcount == vc || sleep_words == words)
        $fatal(1,"ARM7 Halt blocked ARM9 or display");
    test_lid=0;
    wait(sleep_writes==1);
    repeat (10000) @(negedge clk_sys);
    if (!running || sleep_words==0 || dut.ds.dg_halt[1])
        $fatal(1,"Pending IRQ failed to wake");
    $display("PASS ordinary Halt, wrong lane, pending wake with IME off");
    for (int n=1; n<=5; n++) begin
        test_lid=1;
        wait(dut.ds.console_sleep);
        @(negedge clk_sys);
        vc=vcount;
        hc=dut.ds.u_disp.hc;
        dv=dut.ds.u_sys.tmr_dv;
        // Let the last accepted work drain, including the audio mixer.
        repeat (4096) @(negedge clk_sys);
        words=sleep_words;
        samples=sleep_audio;
        t7=dut.ds.u_sys.u_tmr.mem[4][15:0];
        t9=dut.ds.u_sys.u_tmr.mem[0][15:0];
        rtc_phase=dut.ds.g_rtc.u_rtc.sc;
        repeat (26000+n) begin
            @(negedge clk_sys);
            if (running || line_start || dut.ds.dbg_retire ||
                vcount!=vc || dut.ds.u_disp.hc!=hc || dut.ds.u_sys.tmr_dv!=dv ||
                dut.ds.u_sys.u_tmr.mem[4][15:0]!=t7 || dut.ds.u_sys.u_tmr.mem[0][15:0]!=t9 ||
                words!=sleep_words || sleep_wakes!=n-1 || sleep_audio!=samples)
                $fatal(1,"Console advanced during Sleep %d",n);
        end
        if (dut.ds.g_rtc.u_rtc.sc == rtc_phase) $fatal(1,"RTC stopped in Sleep");
        test_lid=0;
        wait(sleep_wakes==n);
        repeat (10400+17*n) @(negedge clk_sys);
        if (!running || vcount==vc || words==sleep_words || samples==sleep_audio ||
            dut.ds.u_sys.u_tmr.mem[4][15:0]==t7 || dut.ds.u_sys.u_tmr.mem[0][15:0]==t9)
            $fatal(1,"Incomplete resume %d",n);
        $display("PASS Sleep %0d, IRQ22, timers, LCD, audio, RTC, %0d ordered ARM9 stores",n,sleep_words);
    end
    test_lid=1;
    wait(dut.ds.console_sleep);
    @(negedge clk_sys);
    reset_ds=1;
    repeat (20) @(negedge clk_sys);
    if (dut.ds.console_sleep || dut.ds.ss_rd[2]) $fatal(1,"Sleep survived reset");
    $display("PASS reset during Sleep");
    $finish;
end
