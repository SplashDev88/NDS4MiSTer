"""Apply the MiSTer-specific ports to the pinned DS RTL during import."""
def patch(out):
    def change(filename, *edits):
        p = out / 'ds' / filename
        s = p.read_text()
        for old, new in edits:
            assert s.count(old) == 1, (filename, old)
            s = s.replace(old, new)
        p.write_text(s)

    # The DS boot ROM is internal. The FIQ state program is in external
    # writable SRAM. Select that path only for the 16 KiB state window.
    change('nds_fabric.sv',
        ('BOOT_SRAM != 0 && tgt_q == T_BOOT ?', '(BOOT_SRAM != 0 || addr[14]) && tgt_q == T_BOOT ?'),
        ('T_BOOT: if (BOOT_SRAM != 0)', 'T_BOOT: if (BOOT_SRAM != 0 || addr[14])'))
    change('nds_top.sv',
        ('input  logic        pen,', 'input  logic        mic, pen,'),
        ('.pen, .tx(pen_x)', '.mic, .pen, .tx(pen_x)'))
    change('nds_spi.sv',
        ('microphone (silent: 800h)', 'microphone (800h at rest, simulated wind while held)'),
        ('input  logic        pen,', 'input  logic        mic, pen,'),
        ('    logic [11:0] t_res;', '''    // Blow into Mic. A nonzero LFSR generates broadband ADC samples.
    logic [15:0] wind = 16'h5219;
    always_ff @(posedge clk)
        wind <= {wind[14:0],wind[15]^wind[13]^wind[12]^wind[10]};
    logic [11:0] t_res;'''),
        ("3'd6:    t_res = 12'h800;", "3'd6:    t_res = mic ? wind[11:0] : 12'h800;"))
