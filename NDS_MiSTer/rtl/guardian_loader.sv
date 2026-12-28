// SPDX-License-Identifier: GPL-3.0-or-later
// Numbered game kit, independent optional system menu and FS1 downloads.
// A 30-bit byte cursor extends hps_io's wrapping 27-bit sequential address.
// A rejected transfer cannot spill into another slot or start a partial game.
`default_nettype none
module guardian_loader (
    input wire clk, reset,
    input wire ioctl_download, ioctl_wr,
    input wire [15:0] ioctl_index, ioctl_dout,
    input wire [26:0] ioctl_addr,
    input wire [31:0] ioctl_size,
    output wire ioctl_wait,
    output reg dl_valid = 0,
    output reg [29:0] dl_addr = 0,
    output reg [15:0] dl_data = 0,
    input wire dl_ready, idle,
    output wire cart_download, complete,
    output reg fw_half = 0, fault = 0,
    output reg [31:0] rom_size = 0,
    output wire cart_loaded, bios_loaded, state_program,
    output wire full_firmware, bios9_ready, bios7_ready
);
    localparam [2:0] B9 = 0, B7 = 1, FW = 2, CART = 3, STATE = 4, NONE = 5;
    // F2/F3/F4, with the second extension encoded in bit 6. These
    // transactions may overlap a running game, including a 512 MiB cart.
    function automatic is_menu(input [15:0] idx);
        case (idx)
            2, 66, 3, 67, 4, 68: is_menu = 1;
            default: is_menu = 0;
        endcase
    endfunction
    function automatic [2:0] decode(input [15:0] idx);
        case (idx)
            0, 2, 66: decode = B9;
            64, 3, 67: decode = B7;
            128, 4, 68: decode = FW;
            1: decode = CART;
            192, 5, 69: decode = STATE;
            default: decode = NONE;
        endcase
    endfunction
    reg [4:0] loaded = 0;
    reg [2:0] staged = 0;
    reg menu = 0;
    reg [2:0] slot = NONE;
    reg [29:0] count = 0;
    // Main sends the exact byte count before a direct DDR load. Images
    // beyond that aperture arrive over SPI instead, with the same count
    // in the start command. Old Main versions supply no count.
    localparam [31:0] DIRECT_MAX = 32'h18000000, CART_MAX = 32'h20000000;
    reg [31:0] declared = 0;
    reg bad = 0, downloading = 0, commit = 0;
    wire first = ioctl_download && !downloading;
    wire staging = first ? is_menu(ioctl_index) : menu;
    wire [2:0] which = first ? decode(ioctl_index) : slot;
    wire [29:0] pos = first ? 0 : count;
    wire [31:0] announced = first ? ioctl_size : declared;
    // hps_io starts at the low 27 bits of the optional argument. The
    // physical destination always begins at cartridge offset zero.
    wire [26:0] spi_addr = pos[26:0] + (which == CART ? announced[26:0] : 27'd0);
    reg [28:0] start_addr;
    reg [29:0] capacity;
    always @* begin
        case (which)
            B9:   begin start_addr = 29'h10000000; capacity = 4096; end
            B7:   begin start_addr = 29'h10100000; capacity = 16384; end
            FW:   begin start_addr = 29'h10200000; capacity = staging ? 262144 : 131072; end
            STATE: begin start_addr = 29'h11824000; capacity = 16384; end
            CART: begin
                start_addr = 0;
                capacity = announced == 0 ? CART_MAX[29:0] :
                           announced <= CART_MAX ? announced[29:0] : 30'd0;
            end
            default: begin start_addr = 0; capacity = 0; end
        endcase
        if (staging) start_addr[19] = 1;
    end
    assign cart_download = ioctl_download && which == CART;
    assign cart_loaded = loaded[3];
    assign state_program = loaded[4];
    assign bios_loaded = &loaded[2:0];
    assign full_firmware = staged[2];
    // The kit's FreeBIOS reset vectors branch to an infinite loop. Check
    // both the branch and its target. These images support direct boot only.
    // Other BIOS images are still subject to the exact length check below.
    reg stub9 = 0, stub7 = 0;
    assign bios9_ready = staged[0];
    assign bios7_ready = staged[1];
    // Hold the running cartridge valid across the entire picker transfer,
    // even on a short file, a DDR stall or a failed validation.
    assign complete = &loaded[3:0] && (staging || !(ioctl_download || commit || dl_valid));
    assign ioctl_wait = dl_valid || commit;
    // Never accept a partial serial stream as a completed direct copy.
    // Hold reset until Main ends the transfer and any posted writes drain.
    wire direct = count == 0 && declared <= DIRECT_MAX;
    wire [31:0] cart_bytes = direct ? declared : {2'd0,count};
    wire cart_ok = cart_bytes >= 512 && cart_bytes <= CART_MAX &&
                   (declared == 0 || cart_bytes == declared) &&
                   (cart_bytes <= 32'h10000000 || cart_bytes[11:0] == 0);
    wire length_ok = slot == CART ? cart_ok : count == capacity;
    // CRC-32 of scripts/free_boot.py outputs in little-endian transfer
    // order. Reject stale kits and accidental substitutions before boot.
    function automatic [31:0] crc_word(input [31:0] prev, input [15:0] data);
        reg [31:0] c;
        c = prev ^ {16'd0,data};
        for (integer i=0; i<16; i=i+1)
            c = (c >> 1) ^ (c[0] ? 32'hedb88320 : 32'd0);
        crc_word = c;
    endfunction
    reg [31:0] crc = '1;
    wire image_ok = slot == B9 ? (menu ? !stub9 : ~crc == 32'hf24bf171) :
                    slot == B7 ? (menu ? !stub7 : ~crc == 32'hb11d72f8) :
                    slot != FW || menu || ~crc == 32'h7c6943cc;
    wire accept_file = !bad && length_ok && image_ok;
    always @(posedge clk) begin
        downloading <= ioctl_download;
        if (dl_valid && dl_ready) dl_valid <= 0;
        if (first) begin
            slot <= which;
            menu <= staging;
            crc <= '1;
            declared <= which == CART ? ioctl_size : 32'd0;
            count <= 0;
            bad <= 0;
            if (staging) staged[which[1:0]] <= 0;
            else if (which != NONE) loaded[which] <= 0;
        end
        if (ioctl_download && ioctl_wr && which != NONE) begin
            if ((dl_valid && !dl_ready) || pos >= capacity || spi_addr != ioctl_addr)
                bad <= 1;
            else if (first || !bad) begin
                if (which <= FW && !staging)
                    crc <= crc_word(first ? 32'hffffffff : crc,ioctl_dout);
                if (which == B9) case (pos)
                    0:      stub9 <= ioctl_dout == 16'h003e;
                    2:      stub9 <= stub9 && ioctl_dout == 16'hea00;
                    'h100:  stub9 <= stub9 && ioctl_dout == 16'hfffe;
                    'h102:  stub9 <= stub9 && ioctl_dout == 16'heaff;
                    default: ;
                endcase
                if (which == B7) case (pos)
                    0:      stub7 <= ioctl_dout == 16'h041c;
                    2:      stub7 <= stub7 && ioctl_dout == 16'hea00;
                    'h1078: stub7 <= stub7 && ioctl_dout == 16'hfffe;
                    'h107a: stub7 <= stub7 && ioctl_dout == 16'heaff;
                    default: ;
                endcase
                dl_valid <= 1;
                // Bit 29 tags the upper cartridge so byte 256 MiB
                // cannot be mistaken for BIOS staging at the same offset.
                dl_addr <= {which == CART && pos[28], start_addr + pos[28:0]};
                dl_data <= ioctl_dout;
                count <= pos + 2'd2;
            end
        end
        if (!ioctl_download && downloading && slot != NONE) commit <= 1;
        if (commit && !dl_valid && idle) begin
            commit <= 0;
            fault <= !accept_file;
            if (menu) staged[slot[1:0]] <= accept_file;
            else loaded[slot] <= accept_file;
            if (slot == CART) rom_size <= !bad && cart_ok ? cart_bytes : 32'd0;
            if (slot == FW && !menu) fw_half <= accept_file;
        end
        if (reset) begin
            loaded <= 0;
            staged <= 0;
            menu <= 0;
            fw_half <= 0;
            downloading <= 0;
            commit <= 0;
            dl_valid <= 0;
            slot <= NONE;
            declared <= 0;
            rom_size <= 0;
            fault <= 0;
        end
    end
endmodule
`default_nettype wire
