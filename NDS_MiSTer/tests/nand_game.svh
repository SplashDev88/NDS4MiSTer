// SPDX-License-Identifier: GPL-3.0-or-later
// Optional +nand_test for the two synthetic NAND diagnostics. The cartridge
// and save are preloaded in DDR. tb_nand_storage tests the file transport.
    wire nand_test = $test$plusargs("nand_test");
    wire nand_seeded = $test$plusargs("nand_seeded");
    int nand_capacity, nand_first, nand_writes=0, nand_pixels=0;
    function automatic int nand_offset(input int page);
        return page == 0 ? 'h100000 : nand_capacity-'h20800;
    endfunction
    function automatic [31:0] nand_pattern(input int page, input int i);
        return 32'ha5c36987 ^ (i * 32'h10001) ^ (page * 32'h19283746);
    endfunction
    task automatic init_nand;
        if (rom_bytes != 128<<20) $fatal(1,"Expected a 128 MiB NAND diagnostic");
        case (ram['h200001][63:32])
            32'h50425855: nand_capacity = 8<<20;
            32'h45524f55: nand_capacity = 16<<20;
            default: $fatal(1,"Wrong title code for NAND diagnostic");
        endcase
        nand_first = index64(32'h30000000);
        for (int i=0; i<nand_capacity/8; i++) ram[nand_first+i] = '1;
        if (nand_seeded)
            for (int p=0;p<2;p++)
                for (int i=0;i<512;i+=2)
                    ram[nand_first+(nand_offset(p)+i*4)/8] = {nand_pattern(p,i+1),nand_pattern(p,i)};
    endtask
    always @(posedge clk_sys) if (nand_test && !reset_ds) begin
        if (dut.sv_wr) begin
            if (nand_writes >= 1024 || nand_seeded) $fatal(1,"unexpected NAND write");
            if (int'(dut.nand_changed_addr) != nand_offset(nand_writes/512)/4 + nand_writes%512 ||
                dut.nand_wdata !== nand_pattern(nand_writes/512,nand_writes%512))
                $fatal(1,"wrong NAND address or data at word %0d",nand_writes);
            nand_writes++;
        end
        if (px_valid && raw == (nand_seeded ? 15'h7c00 : 15'h03e0)) nand_pixels++;
    end
    task automatic check_nand_frame;
        if (nand_pixels > 40000 && nand_writes == (nand_seeded ? 0 : 1024)) begin
            for (int p=0;p<2;p++)
                for (int i=0;i<512;i+=2)
                    if (ram[nand_first+(nand_offset(p)+i*4)/8] !== {nand_pattern(p,i+1),nand_pattern(p,i)})
                        $fatal(1,"wrong physical contents on page %0d word %0d",p,i);
            $display("PASS %0d MiB NAND ARM9/DDR/display, seeded=%b, writes=%0d",nand_capacity>>20,nand_seeded,nand_writes);
            $finish;
        end
        if (frames>=limit) $fatal(1,"NAND diagnostic timeout after %0d writes",nand_writes);
        nand_pixels=0;
    endtask
