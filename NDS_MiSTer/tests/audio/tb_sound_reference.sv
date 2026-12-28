// SPDX-License-Identifier: GPL-3.0-or-later
// Drive the same sound parameters as the MiSTer profile. One trace per
// invocation keeps the RAM power-up state independent between cases.
`timescale 1ns/1ps
module tb_sound_reference;
    logic clk=0, rst=1, tick=0, reg_req=0;
    always #5 clk=!clk;
    logic [1:0] reg_size;
    logic [8:0] reg_addr;
    logic [31:0] reg_wdata;
    wire reg_ack, mem_req, mem_we, out_valid, late, overrun;
    wire [24:0] mem_addr;
    wire [15:0] out_l, out_r;
    logic [31:0] memory [0:15];
    logic [15:0] populated = 0;
    logic [20:0] page;
    // One outstanding request. Use a short, nonzero response delay.
    logic [2:0] pending = 0;
    wire mem_ack = pending == 1;
    integer reads=0;
    always @(posedge clk) begin
        if (pending!=0) pending<=pending-1;
        else if (!rst && mem_req) begin
            if (mem_we || !populated[mem_addr[3:0]] || page!=mem_addr[24:4])
                $fatal(1,"Unexpected fetch %h",mem_addr);
            pending<=3;
            reads++;
        end
        if (!rst && (late || overrun)) $fatal(1,"missed deadline");
    end
    sound #(.TM(31),.CAPTURE(1),.CAP_DS(1),.HOLD_DS(1),.PAN_W0(1),.BUSY_RAM(1)) dut (
        .clk,.ce(1'b1),.rst,.tick,.power(1'b1),
        .reg_req,.reg_we(1'b1),.reg_size,.reg_addr,.reg_wdata,.reg_ack,.reg_rdata(),
        .mem_req,.mem_we,.mem_addr,.mem_wdata(),.mem_ack,.mem_rvalid(mem_ack),
        .mem_rdata(memory[mem_addr[3:0]]),.out_valid,.out_pre(),.out_l,.out_r,
        .dac_l(),.dac_r(),.overrun,.late);
    string path;
    integer fd,kind,idx,a,b,n=0,wrong=0,deadline=0,cycle=0;
    always @(posedge clk) cycle<=cycle+1;
    initial begin
        if (!$value$plusargs("TRACE=%s",path)) $fatal;
        fd=$fopen(path,"r");
        if (fd==0) $fatal;
        repeat (10) @(negedge clk);
        rst=0;
        repeat (80) @(negedge clk);
        deadline=cycle+512;
        while ($fscanf(fd,"%d %h %h %h",kind,idx,a,b)==4) begin
            case (kind)
                0: begin
                    page=a[24:4]; memory[a[3:0]]=b; populated[a[3:0]]=1;
                end
                1: begin
                    reg_size=idx[1:0]; reg_addr=a[8:0]; reg_wdata=b; reg_req=1;
                    do @(negedge clk); while (!reg_ack);
                    reg_req=0;
                    @(negedge clk);
                end
                2: begin
                    if (cycle>=deadline || idx!=n) $fatal(1,"late request");
                    while (cycle<deadline) @(negedge clk);
                    deadline=deadline+2048;
                    tick=1;
                    @(negedge clk); tick=0;
                    while (!out_valid) @(negedge clk);
                    if (out_l!==a[15:0] || out_r!==b[15:0]) begin
                        if (wrong<4) $display("pair %0d got %h %h expected %h %h",idx,out_l,out_r,a[15:0],b[15:0]);
                        wrong++;
                    end
                    n++;
                end
                default: $fatal;
            endcase
        end
        if (n==0 || wrong!=0 || (reads==0)!=(populated==0)) $fatal(1,"%s mismatches %0d/%0d",path,wrong,n);
        $display("PASS %s %0d exact signed stereo pairs, %0d reads",path,n,reads);
        $finish;
    end
    initial begin #5000000; $fatal(1,"timeout"); end
endmodule
