// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1ns/1ps
module tb_sd_slot;
    reg clk=0,mem_clk=0,reset=1;
    always #5 clk=~clk;
    always #3.7 mem_clk=~mem_clk;
    reg cart_download=0,full_download=0,ioctl_wr=0,read_req=0;
    reg [26:0] ioctl_addr=0;
    reg [15:0] ioctl_data=0;
    reg [25:0] read_addr=0;
    wire ioctl_wait,loaded,fault,read_ready,ram_req,ram_rnw;
    wire [31:0] read_data;
    wire [26:1] ram_addr;
    wire [15:0] ram_data;
    reg ram_ready=0;
    reg [63:0] ram_result=0;
    reg slot_enable=1,io_enable=0,io_strobe=0;
    reg [15:0] io_din=0;
    wire slot_selected;
    wire [15:0] slot_data;
    nds_cart_sdram_tail #(.TAIL_BYTES(8)) dut(.*);
    integer delay_left=0,total=0,card_reads=0;
    reg [15:0] memory[0:4194303];
    reg [25:0] addr;
    integer idx;
    reg [15:0] din;
    reg readop;
    always @(posedge mem_clk) begin
        ram_ready<=0;
        if (ram_req) begin
            if(delay_left)$fatal(1,"overlap");
            if(ram_addr[26:22]!=5'd1 && ram_addr[26:22]!=5'd3 && ram_addr[26:22]!=5'd4)$fatal(1,"bad bank");
            if(ram_rnw && ram_addr[2:1])$fatal(1,"unaligned");
            delay_left<=4+total%13; total<=total+1;
            addr<=ram_addr;din<=ram_data;readop<=ram_rnw;
            idx<={~ram_addr[23],ram_addr[21:1]};
        end else if (delay_left>1) delay_left<=delay_left-1;
        else if(delay_left==1) begin
            delay_left<=0;ram_ready<=1;
            if(addr>=26'h800000) begin
                if(readop)begin card_reads<=card_reads+1;ram_result<=64'h1122334455667788; end
            end else if(readop) ram_result<={memory[idx+3],memory[idx+2],memory[idx+1],memory[idx]};
            else memory[idx]<=din;
        end
    end
    task word(input [15:0] value, input [15:0] expected);
        begin
            @(negedge clk);io_enable=1;io_strobe=1;io_din=value;
            @(negedge clk);io_strobe=0;
            while(ioctl_wait)@(negedge clk);
            if(!slot_selected || slot_data!==expected)$fatal(1,"read %h expected %h",slot_data, expected);
        end
    endtask
    task deselect;
        begin @(negedge clk);io_enable=0;repeat(2)@(negedge clk);
            if(slot_selected)$fatal(1,"did not deselect"); end
    endtask
    task page(input [12:0] number,input wr);
        integer j;
        begin
            word(16'h4d,16'h5344);
            word({1'b1,wr,1'b0,number},16'h0100);
            for(j=0;j<512;j=j+1)
                word(number^j^16'h69b0,wr ? 16'hac01 : number^j^16'h69b0);
            word(16'hca11,16'hbad0);deselect();
        end
    endtask
    integer i;
    initial begin
        repeat(5)@(negedge clk);reset=0;
        io_enable=1;io_strobe=1;io_din=16'h45;
        @(negedge clk); io_strobe=0;if(slot_selected)$fatal(1,"stole firmware command");deselect();
        slot_enable=0;io_enable=1;io_strobe=1;io_din=16'h4d;
        @(negedge clk);io_strobe=0;if(slot_selected)$fatal(1,"offline accepted");deselect();slot_enable=1;
        word(16'h4d,16'h5344);word(16'hf001,16'hbad1);word(16'hfeed,16'hbad0);deselect();
        if(total)$fatal(1,"invalid access");
        cart_download=1;full_download=1;
        repeat(2)@(negedge clk);
        for(i=0;i<4;i=i+1)begin
          ioctl_addr=i*2;ioctl_wr=1;@(negedge clk);ioctl_wr=0;
          while(ioctl_wait)@(negedge clk);
        end
        cart_download=0;full_download=0;repeat(4)@(negedge clk);
        if(!loaded||fault)$fatal(1,"tail download");
        fork
          page(0,1);
          begin
            wait(dut.slot_pending);@(negedge clk);read_req=1;@(negedge clk);read_req=0;
            wait(read_ready);if(read_data!==32'h55667788)$fatal(1,"lost cartridge request");
          end
        join
        page(4095,1);page(4096,1);page(8191,1);
        page(0,0);page(4095,0);page(4096,0);page(8191,0);
        if(card_reads!=1 || total!=4101 || fault || !loaded)$fatal(1,"counts");
        if(memory[0]!==16'h69b0 || memory[4194303]!==(16'h69b0^8191^511))$fatal(1,"bank");
        $display("PASS slot bridge isolated banks, 4096 transfers, invalid headers, extra words, interleaved cart");
        $finish;
    end
    initial begin #4000000;$fatal(1,"timeout"); end
endmodule
