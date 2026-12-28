"""Reapply the MiSTer-only AA and 3D sampling ports after importing v0.6.0."""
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
        temp = path.with_suffix(".graphics.tmp")
        temp.write_text(text)
        temp.replace(path)


def patch(rtl):
    ds = Path(rtl) / 'ds'
    _update(ds / 'nds_top.sv', [
        ('    input  logic        clk_cpu,',
         '    input  wire         aa_enable,  // MiSTer: allow game-selected AA\n'
         '    input  wire  [2:0]  resolution, // MiSTer: native, half rows, 128x96, 64x48, off\n'
         '    input  logic        clk_cpu,'),
        ('            .disp3dcnt,\n',
         "            .disp3dcnt(disp3dcnt & (aa_enable ? 16'hffff : 16'hffef)), .resolution,\n"),
    ])
    _update(ds / 'nds_gpu3d.sv', [
        ('module nds_gpu3d\n', '`include "rtl/guardian_resolution.svh"\nmodule nds_gpu3d\n'),
        ('    input  logic [15:0] disp3dcnt,',
         '    input  wire  [2:0]  resolution,\n    input  logic [15:0] disp3dcnt,'),
        ('    assign r_ps_valid = ps_valid && stall_en;',
         '''    // The store still walks all polygon lists and releases all slots.
    // On repeated rows only the end marker goes to the rasterizer.
    wire skip_polygons, hidden;
    wire [22:0] raw_color;
    guardian_resolution u_resolution (
        .clk, .rst, .frame_go, .resolution, .edge_marking(r_dispcnt[5]),
        .ps_line_y, .skip_polygons, .hidden, .px_valid, .px_x, .px_y, .raw_color, .px_color);
    assign r_ps_valid = ps_valid && stall_en && (!skip_polygons || ps_type == 2'd3);'''),
        ('        .px_valid, .px_x, .px_y, .px_color,\n',
         '        .px_valid, .px_x, .px_y, .px_color(raw_color),\n'),
        ('    assign l3d_rdata = {',
         "    assign l3d_rdata = hidden ? 32'd0 : {"),
    ])


if __name__ == "__main__":
    patch(Path(__file__).resolve().parents[1] / 'vendor/GuardianSoul/rtl')
