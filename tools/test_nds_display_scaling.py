#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise the NDS canvas scaler and MiSTer aspect/window logic together."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
sys = root / "fpga/mister_nitro_console_island/sys"
top = (sys / "sys_top.v").read_text()
start = top.index("reg  ar_md_start;")
end = top.index("\n`ifndef MISTER_DEBUG_NOHDMI", start)
window = top[start:end]
# Match the Cyclone V power-up value of the framework's unreset state.
assert window.count("reg  [2:0] state;") == 1
window = window.replace("reg  [2:0] state;", "static reg [2:0] state=0;")
bench = """module test;
reg clk_vid=0, reset=1;
always #5 clk_vid=~clk_vid;
reg [11:0] WIDTH=1280,HEIGHT=720;
localparam [11:0] VSET=0,HSET=0,LFB_HMIN=0,LFB_HMAX=0,LFB_VMIN=0,LFB_VMAX=0;
localparam HDMI_PR=0,LFB_EN=0,FREESCALE=0;
localparam [12:0] arc1x=0,arc1y=0,arc2x=0,arc2y=0;
reg [9:0] sw,sh;
reg rotate,full;
wire [12:0] ARX,ARY;
""" + window + """
nds_nitro_integer_scale scaler(clk_vid,reset,hdmi_width,hdmi_height,sw,sh,rotate,full,ARX,ARY);
integer tests=0, failures=0, layout,gap,fps;
task automatic test_size(input integer w,h);
    integer x,y,m,wx,wy,left,top_y;
    begin
        WIDTH=w;HEIGHT=h;
        for(integer k=0;k<4;k=k+1) begin
            full=k[1];rotate=k[0];
            x=rotate?sh:sw;y=rotate?sw:sh;
            m=(w/x<h/y)?w/x:h/y;
            if(m && !full) begin wx=x*m;wy=y*m;end
            else begin
                wx=(h*x/y<w)?h*x/y:w;
                wy=(w*y/x<h)?w*y/x:h;
            end
            left=(w-wx)/2;top_y=(h-wy)/2;
            repeat(256) @(negedge clk_vid);
            tests=tests+1;
            if(hmin!==left || vmin!==top_y || hmax!==left+wx-1 || vmax!==top_y+wy-1) begin
                failures=failures+1;
                if(failures<=10) $display("%dx%d source, %dx%d display, full=%b: got %dx%d expected %dx%d",
                    x,y,w,h,full,hmax-hmin+1,vmax-vmin+1,wx,wy);
            end
        end
    end
endtask
initial begin
    repeat(4) @(negedge clk_vid);reset=0;
    for(layout=0;layout<4;layout=layout+1)
    for(gap=0;gap<4;gap=gap+1)
    for(fps=0;fps<2;fps=fps+1) begin
        sw=layout==0?512+gap*8:layout==1?768+gap*16:256;
        sh=layout==1?384+fps*12:(layout==2?384+gap*8:192)+fps*6;
        test_size(1280,720);test_size(1920,1080);test_size(2560,1440);
        test_size(640,480);test_size(1366,768);test_size(3840,2160);
        test_size(1080,1920);test_size(320,240);
    end
    if(failures) $fatal(1,"%d of %d output windows failed",failures,tests);
    $display("PASS %0d centered integer and aspect-fit HDMI windows",tests);
    $finish;
end
endmodule
"""
with tempfile.TemporaryDirectory(prefix="nds-scaling-") as tmp:
    tb = Path(tmp) / "window.sv"
    exe = Path(tmp) / "window.vvp"
    tb.write_text(bench)
    subprocess.run(["iverilog", "-g2012", "-s", "test", "-o", exe, sys / "math.sv",
                    root / "rtl/nds_tate_controls.sv", tb], check=True)
    subprocess.run(["vvp", exe], check=True)
