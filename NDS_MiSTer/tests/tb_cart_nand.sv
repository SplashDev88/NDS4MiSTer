// SPDX-License-Identifier: GPL-3.0-or-later
// Synthetic DS cartridge-bus transactions. The memory model stalls requests
// and returns both immediate and delayed read data. No game data required.
`timescale 1ns/1ps
`default_nettype none
module tb_cart_nand;
    logic clk=0, rst=1, owner7=0, io_cpu=0;
    logic io_req=0, io_we=0;
    logic [2:0] io_reg=0;
    logic [31:0] io_wdata=0;
    wire [31:0] io_rdata;
    logic [1:0] nand_kind=1;
    logic [31:0] nand_base=0, capacity=0;
    wire [31:0] nand_wdata;
    wire [23:2] nand_addr;
    wire cr_req, sv_req, drq, irq, nand_req, nand_we;
    logic [31:0] mem[0:4194303];
    integer clocks=0, writes=0, reads=0, interrupts=0;
    logic pending=0, stall=0;
    logic [31:0] returned=0;
    logic [54:0] held;
    wire nand_ack = nand_req && !pending && clocks[1:0]==2'd2;
    wire immediate = nand_ack && !nand_we && nand_addr[2];
    wire nand_rvalid = immediate || (pending && clocks[1:0]==0);
    wire [31:0] nand_rdata = immediate ? mem[nand_addr] : returned;
    always #5 clk = !clk;
    initial begin
        #20000000;
        $fatal(1,"NAND test timed out");
    end

    nds_cart dut (
        .clk, .rst, .tick(clocks[0]), .owner7, .raw(1'b0), .ir(1'b0), .dsi(1'b0),
        .save_type(3'd3), .sv_loaded(21'd0), .rom_size(32'h08000000),
        .nand_kind, .nand_base, .nand_req, .nand_we, .nand_addr, .nand_wdata,
        .nand_ack, .nand_rvalid, .nand_rdata,
        .key1(1'b0), .k1_q(), .k1_wt(), .k1_sel(3'b0), .k1_byte(), .k1_we(1'b0), .k1_d(32'd0),
        .io_req, .io_cpu, .io_we, .io_be(4'hf), .io_reg, .io_wdata, .io_rdata, .irq, .drq,
        .cr_req, .cr_addr(), .cr_ack(1'b0), .cr_rvalid(1'b0), .cr_rdata(32'd0),
        .sv_req, .sv_we(), .sv_addr(), .sv_be(), .sv_wdata(), .sv_ack(1'b0), .sv_rdata(32'd0)
    );

    always @(posedge clk) begin
        clocks <= clocks + 1;
        if (rst) begin
            pending <= 0;
            stall <= 0;
        end else begin
            if (irq) interrupts <= interrupts+1;
            if (cr_req || sv_req) $fatal(1,"NAND request leaked to ROM or SPI");
            if (pending && nand_req) $fatal(1,"second outstanding request");
            if (stall && (!nand_req || {nand_we,nand_addr,nand_wdata} !== held))
                $fatal(1,"lost or changed stalled request");
            stall <= nand_req && !nand_ack;
            held <= {nand_we,nand_addr,nand_wdata};
            if (nand_req && {8'd0,nand_addr,2'd0} >= capacity-32'h20000)
                $fatal(1,"out of bounds or metadata sent to memory");
            if (nand_rvalid) pending <= 0;
            if (nand_ack) begin
                if (nand_we) begin
                    mem[nand_addr] <= nand_wdata;
                    writes <= writes+1;
                end else begin
                    pending <= !immediate;
                    returned <= mem[nand_addr];
                    reads <= reads+1;
                end
            end
        end
    end

    task automatic put(input [2:0] regno, input [31:0] value);
        io_reg=regno; io_req=1; io_we=1; io_wdata=value;
        @(negedge clk);
        io_req=0; io_we=0;
    endtask
    task automatic get(input [2:0] regno, output [31:0] value);
        io_reg=regno; io_req=1; io_we=0;
        @(negedge clk);
        io_req=0; value=io_rdata;
    endtask
    task automatic poll(input logic wait_for_drq);
        logic [31:0] control;
        do begin
            get(1,control);
            if (control[23] && !drq) $fatal(1,"premature DRQ");
            if (wait_for_drq && !control[31]) $fatal(1,"command ended too early");
        end while (wait_for_drq ? !control[23] : control[31]);
    endtask
    task automatic command(input [7:0] op, input [31:0] a, input [2:0] length, input logic sending);
        poll(0);
        put(2,{a[15:8],a[23:16],a[31:24],op});
        put(3,{24'd0,a[7:0]});
        put(1,{1'b1,sending,3'd0,length,24'd0});
        if (length == 0) poll(0);
    endtask
    task automatic receive(input [31:0] expected);
        logic [31:0] value;
        poll(1);
        get(4,value);
        if (value !== expected) $fatal(1,"got %08x expected %08x @%0d",value,expected,clocks);
    endtask
    task automatic read_one(input [7:0] op, input [31:0] a, input [31:0] expected);
        command(op,a,7,0);
        receive(expected);
    endtask
    task automatic issue(input [7:0] op, input [31:0] a);
        command(op,a,0,0);
    endtask
    task automatic send_one(input [31:0] a,input [31:0] value);
        command(8'h81,a,7,1);
        poll(1);
        put(4,value);
    endtask
    task automatic commit(input integer count);
        integer initial_writes;
        logic [31:0] status;
        initial_writes = writes;
        issue(8'h82,0);
        read_one(8'hd6,0,count==0 ? 32'h20202020 : 0);
        do begin
            command(8'hd6,0,7,0);
            poll(1);
            get(4,status);
        end while (status===0);
        if (status!==32'h20202020 || writes != initial_writes + count)
            $fatal(1,"bad commit status %h or count %0d/%0d",status,writes-initial_writes,count);
    endtask
    function automatic [31:0] pattern(input integer i);
        pattern = 32'ha5c36987 ^ (i * 32'h10001);
    endfunction
    task automatic page(input [31:0] offset);
        integer before_writes;
        logic [31:0] verify_word;
        before_writes = writes;
        issue(8'hb2,nand_base+offset);
        issue(8'h85,0);
        read_one(8'hd6,0,32'h30303030);
        for (integer part=0;part<4;part++) begin
            command(8'h81,nand_base+offset,1,1);
            for (integer i=0;i<128;i++) begin
                poll(1);
                put(4,pattern(part*128+i));
            end
        end
        if (writes!=before_writes) $fatal(1,"uncommitted bytes were written");
        commit(offset[1:0]==0 ? 512 : 513);
        for (integer i=0;i<512;i++) begin
            for (integer lane=0;lane<4;lane++)
                verify_word[8*lane+:8]=mem[(offset+4*i+lane)>>2][8*((offset+lane)%4)+:8];
            if (verify_word!==pattern(i)) $fatal(1,"wrong physical word %0d",i);
        end
        for (integer byte_no=0;byte_no<4;byte_no++) begin
            if (byte_no<int'(offset[1:0]) && mem[offset>>2][8*byte_no+:8]!==8'hff)
                $fatal(1,"prefix changed");
            if (offset[1:0]!=0 && byte_no>=int'(offset[1:0]) && mem[(offset>>2)+512][8*byte_no+:8]!==8'hff)
                $fatal(1,"suffix changed");
        end
    endtask
    task automatic reset_card;
        rst=1;
        repeat(3) @(negedge clk);
        rst=0;
        put(0,32'hc000);
        read_one(8'hd6,0,32'h20202020);
        read_one(8'hb8,0,32'h08007fc2);
    endtask

    initial begin
        for (integer device=1;device<=2;device++) begin
            rst=1;
            nand_kind=device[1:0];
            capacity=device*32'h800000;
            nand_base=device==1 ? 32'h07200000 : 32'h06a00000;
            owner7=0; io_cpu=0;
            for (integer i=0;i<capacity/4;i++) mem[i]='1;
            reset_card();
            // A short first write retains initialized zeros, even if CARD_DATA
            // is requested before the 512-clock buffer clear finishes.
            issue(8'hb2,nand_base);
            send_one(nand_base,32'hdeadbeef); // no WEL
            commit(0);
            issue(8'h85,0);
            send_one(nand_base,32'h01234567);
            commit(512);
            read_one(8'hb7,nand_base,32'h01234567);
            read_one(8'hb7,nand_base+4,0);
            command(8'h94,0,1,0);
            for (integer i=0;i<128;i++) case (i)
                0: receive(32'h9500f1ec);
                1: receive(32'h00000040);
                6: receive(32'ha19e00ec);
                7: receive(32'h35346551);
                8: receive(32'h31303530);
                9: receive(32'h0a021919);
                default: receive(0);
            endcase

            // Program across the old 1 MiB limit. Test 4 KiB wrap both
            // between words and within an unaligned word.
            page(32'hffe00);
            command(8'hb7,nand_base+32'hffe00,1,0);
            for (integer i=0;i<128;i++) receive(pattern(i));
            read_one(8'hb7,nand_base+32'hffffe,32'hffffa5bc);
            command(8'hb7,nand_base+32'hffffc,1,0);
            receive(pattern(127));
            for (integer i=1;i<128;i++) receive('1);
            issue(8'hb2,nand_base+32'h100000);
            command(8'hb7,nand_base+32'h100000,3,0);
            for (integer i=0;i<512;i++) receive(i<384 ? pattern(i+128) : 32'hffffffff);
            if (mem[0]!==32'h01234567) $fatal(1,"address alias");
            // A different CPU owns the bus. Non-owner data writes must
            // leave the current word pending, even when DRQ is held high.
            poll(0); owner7=1; io_cpu=1;
            issue(8'h85,0);
            command(8'h81,nand_base+32'h101000,7,1);
            poll(1); io_cpu=0; put(4,32'hbadc0de0);
            if (!drq) $fatal(1,"non-owner consumed word");
            io_cpu=1; put(4,32'h76543210);
            commit(512);
            read_one(8'hb7,nand_base+32'h101000,32'h76543210);
            read_one(8'hb7,nand_base+32'h101004,pattern(1));
            issue(8'h85,0);
            send_one(nand_base+32'h101000,32'hdeadbeef);
            issue(8'h84,0);
            commit(0);
            read_one(8'hb7,nand_base+32'h101000,32'h76543210);

            // First/last partial words preserve neighbors, including
            // same-cycle and delayed backing-store responses.
            for (integer n=1;n<=3;n++) begin
                page(32'h102000+n*4096+n);
                read_one(8'hb7,nand_base+32'h102000+n*4096+n,pattern(0));
                read_one(8'hb7,nand_base+32'h102000+n*4096+n+2044,pattern(511));
                read_one(8'hb7,nand_base+32'h102000+n*4096+n+2048,'1);
            end
            // Last writable page and protected metadata.
            page(capacity-32'h20800);
            command(8'hb7,nand_base+capacity-32'h20800,3,0);
            for (integer i=0;i<512;i++) receive(pattern(i));
            issue(8'h85,0);
            send_one(nand_base+capacity-32'h207ff,32'hdeadbeef);
            commit(0); // crosses into final block by one byte
            issue(8'hb2,nand_base+capacity-32'h20000);
            issue(8'h85,0);
            send_one(nand_base+capacity-2048,32'hdeadbeef);
            commit(0);
            read_one(8'hb7,nand_base+capacity-2048,32'ha19e00ec);
            read_one(8'hb7,nand_base+capacity-2044,32'h35346551);
            read_one(8'hb7,nand_base+capacity-2040,32'h31303530);
            read_one(8'hb7,nand_base+capacity-2036,32'h0a021919);
            read_one(8'hb7,nand_base+capacity-2032,'1);
            issue(8'hb2,nand_base+capacity); // invalid higher window
            issue(8'h85,0);
            read_one(8'hd6,0,32'h20202020);
            send_one(nand_base+capacity,32'hdeadbeef);
            commit(0);
            read_one(8'hb7,nand_base,'1);
            issue(8'h8b,0);
            read_one(8'hb7,nand_base,'1);

            // Discard outstanding staging on soft reset, keep committed data.
            issue(8'hb2,nand_base);
            issue(8'h85,0);
            send_one(nand_base,32'hdeadbeef);
            reset_card(); commit(0);
            issue(8'hb2,nand_base);
            read_one(8'hb7,nand_base,32'h01234567);
            poll(0);
            if (interrupts == 0) $fatal(1,"transfer IRQ missing");
            $display("PASS %0d MiB NAND register access, 2 KiB programming, stalls, 4 KiB wrap, ID, write protection, discard, reset and both owners",device*8);
        end
        $display("PASS NAND memory writes=%0d reads=%0d transfer IRQs=%0d",writes,reads,interrupts);
        $finish;
    end
endmodule
`default_nettype wire
