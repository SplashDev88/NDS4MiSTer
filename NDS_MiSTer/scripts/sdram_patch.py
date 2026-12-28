# SPDX-License-Identifier: MIT
"""Reapply the MiSTer 128 MiB SDRAM changes to GuardianSoul v0.6.0."""
from pathlib import Path


def _update(path, edits):
    original = path.read_text()
    text = original
    for old, new in edits:
        if text.count(new) == 1:
            continue
        if text.count(old) != 1:
            raise ValueError(f"{path}: expected one occurrence of {old!r}")
        text = text.replace(old, new)
    if text != original:
        temp = path.with_suffix(".sdram.tmp")
        temp.write_text(text)
        temp.replace(path)


def patch(rtl):
    pocket = Path(rtl) / "pocket"
    _update(pocket / "nds_sdram_bus.sv", [
        ('    output wire              ready,\n',
         """    output wire              ready,
    input  wire              cart_chip,      // port 0 only, held alongside its address
"""),
        ('    output wire              SDRAM_DQML, SDRAM_DQMH, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK\n',
         '    output wire              SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS, SDRAM_CKE, SDRAM_CLK\n'),
        ('    reg g_v = 0;\n',
         """    reg g_v = 0;
    reg g_chip = 0;
"""),
        ("""    reg [IW-1:0] g;
    always @* begin
""",
         """    reg [IW-1:0] g;
    // The first transfer may now use port zero, already selected at
    // power-up. Evaluate its owner even before g_sel first changes.
    always_comb begin
"""),
        ('        .c_we, .c_wrap, .c_addr({col[8], g_rb, col[7:0]}), .c_rb(g_rb), .c_rb_nx(g_rb_d[14:13]), .c_n,\n',
         '        .c_we, .c_chip(g_chip), .c_wrap, .c_addr({col[8], g_rb, col[7:0]}), .c_rb(g_rb), .c_rb_nx(g_rb_d[14:13]), .c_n,\n'),
        ('        .SDRAM_DQ, .SDRAM_A, .SDRAM_BA, .SDRAM_DQML, .SDRAM_DQMH, .SDRAM_nWE, .SDRAM_nRAS, .SDRAM_nCAS,\n',
         '        .SDRAM_DQ, .SDRAM_A, .SDRAM_BA, .SDRAM_DQML, .SDRAM_DQMH, .SDRAM_nCS, .SDRAM_nWE, .SDRAM_nRAS, .SDRAM_nCAS,\n'),
        ("        end else if (!g_v && any) begin g_v <= 1'b1; g_sel <= p_k; g_rb <= g_rb_n; end\n",
         """        end else if (!g_v && any) begin
            g_v <= 1'b1; g_sel <= p_k; g_rb <= g_rb_n;
            g_chip <= p_k[0] && cart_chip;
        end
"""),
    ])
    _update(pocket / "nds_sdram_mc.sv", [
        ('    input  wire         c_valid,\n',
         """    input  wire         c_valid,
    input  wire         c_chip,                 // MiSTer rank select, held with the grant
"""),
        ('    output wire         SDRAM_DQMH,\n',
         """    output wire         SDRAM_DQMH,
    output wire         SDRAM_nCS,
"""),
        ("    (* useioff = 1 *) reg [1:0]  p_dqm = 2'b00;\n",
         """    (* useioff = 1 *) reg [1:0]  p_dqm = 2'b00;
    // MiSTer's two 64 MiB ranks use opposite chip select polarity.
    // Only the selected rank may have open banks.
    reg chip = 1'b0;
    (* useioff = 1 *) reg p_chip = 1'b0;
"""),
        ('    always @(posedge clk) begin {p_nras, p_ncas, p_nwe} <= cmd; p_a <= a; p_ba <= ba; p_dqm <= dqm; p_dq_out <= dq_out; p_dq_oe <= dq_oe; end\n',
         """    always @(posedge clk) begin
        {p_nras, p_ncas, p_nwe} <= cmd; p_chip <= chip;
        p_a <= a; p_ba <= ba; p_dq_out <= dq_out; p_dq_oe <= dq_oe;
        // GuardianDS routes DQM to A12/A11 as well. ACTIVATE needs the
        // full row there, so high-row activates wait for prior read data.
        p_dqm <= cmd == C_ACT ? a[12:11] : dqm;
    end
    assign SDRAM_nCS = OUT_REG != 0 ? p_chip : chip;
"""),
        ('    localparam [2:0] S_INIT = 0, S_IDLE = 1, S_RD = 2, S_WR = 3, S_CH = 4, S_GAP = 5;\n',
         '    localparam [2:0] S_INIT = 0, S_IDLE = 1, S_RD = 2, S_WR = 3, S_CH = 4, S_REF2 = 5;\n'),
        ('    wire       wgo = bw_valid && (!c_valid || hot);\n',
         """    wire       wgo = bw_valid && (!c_valid || hot);
    wire       target_chip = cgo && c_chip;  // chained writes always use rank zero
    wire       high_row = |c_rb[12:11];
"""),
        ('        if (!init && st == S_INIT && power_done && init_step == 27) c_rt <= REFRESH_CYCLES;\n',
         '        if (!init && st == S_INIT && power_done && init_step == 27 && chip) c_rt <= REFRESH_CYCLES;\n'),
        ('        if (init) begin\n',
         """        if (init) begin
            chip <= 1'b0;
"""),
        ("                    27: begin ready <= 1'b1; st <= S_IDLE; rt <= RT0; ref_owed <= 0; end\n",
         """                    27: if (!chip) begin chip <= 1'b1; init_step <= 0; end
                        else begin chip <= 1'b0; ready <= 1'b1; st <= S_IDLE; rt <= RT0; ref_owed <= 0; end
"""),
        ("""                endcase
            end
""",
         """                endcase
            end
            // Consecutive refresh commands target different ranks. The
            // full tRFC guard follows the second command.
            S_REF2: begin chip <= 1'b0; cmd <= C_REF; gap <= 4'd9; st <= S_IDLE; end
"""),
        ("                    cmd <= C_REF; ref_owed <= ref_owed - 1'b1; gap <= 4'd9;      // tRFC\n",
         """                    chip <= 1'b1; cmd <= C_REF; ref_owed <= ref_owed - 1'b1; st <= S_REF2;
                end else if ((wgo || cgo) && target_chip != chip) begin
                    // Drain rank-local reads and close all banks before
                    // reusing the open-row table on the other rank.
                    dv_q <= 1'b0;
                    if (ob_v != 0) begin
                        if (pre_ok) begin cmd <= C_PRE; a <= 13'h0400; ob_v <= 4'd0; gap <= 4'd2; end
                    end else if (rd_age == 0) chip <= target_chip;
"""),
        ("""                end else if (OPEN != 0 && (wgo || cgo && c_we) && rd_age != 0) begin
                    // OPEN: a write's ACTIVE waits for the last READ's data to leave the bus (as gap did)
""",
         """                end else if (OPEN != 0 && (wgo || cgo && (c_we || high_row)) && rd_age != 0) begin
                    // Also keep A12/A11 low while masking could affect a read.
"""),
        ('                end else if (AHEAD != 0 && OPEN != 0 && c_valid && dv_q && cb != rb && gap == 0 && ref_owed == 0) begin\n',
         '                end else if (AHEAD != 0 && OPEN != 0 && c_valid && c_chip == chip && dv_q && cb != rb && gap == 0 && ref_owed == 0) begin\n'),
        ("                    end else if (!hit_q && !c_we && act_age >= 3'd2) begin\n",
         "                    end else if (!hit_q && !c_we && !high_row && act_age >= 3'd2) begin\n"),
    ])

if __name__ == "__main__":
    patch(Path(__file__).resolve().parents[1] / "vendor" / "GuardianSoul" / "rtl")
