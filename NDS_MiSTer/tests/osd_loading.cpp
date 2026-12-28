// SPDX-License-Identifier: GPL-3.0-or-later
// Render a full file browser followed by Main's short loading message.
// Verify video pixels, including the row order and the bar as it fills.
#include "Vosd.h"
#include <cstdio>
#include <cstdlib>
#include <initializer_list>

static Vosd osd;

static void sysclk() {
    osd.clk_sys = 1; osd.eval();
    osd.clk_sys = 0; osd.eval();
}

static void send(unsigned word) {
    osd.io_osd = 1;
    osd.io_din = word;
    osd.io_strobe = 1; sysclk();
    osd.io_strobe = 0; sysclk();
}

static void end_packet() {
    osd.io_osd = 0;
    sysclk(); sysclk(); sysclk();
}

static void enable(int cmd, int rot) {
    send(cmd);
    const bool info = cmd == 0x45;
    send(info ? 20 : 0); send(info ? 10 : 0);
    send(info ? 24 : 0); send(info ? 3 : 0);
    send(rot);
    end_packet();
}

// One byte is one column of eight pixels. Distinct patterns mark every
// row, including the unwritten bottom half of the previous menu.
static unsigned pattern(int row, int x, int fill) {
    if (fill < 0) return ((x * 11) ^ (row * 31) ^ 0x95) & 255;
    if (row == 4 && x >= 30) return x < 30 + fill ? 255 : 0;
    return ((x * 23) ^ (row * 19) ^ 0x4a) & 255;
}

static void write_rows(int start, int end, int fill) {
    for (int y = start; y < end; ++y) {
        send(0x20 + y);
        for (int x = 0; x < 256; ++x) send(pattern(y,x,fill));
        end_packet();
    }
}

static unsigned long checked;

// A short 1:1 raster exercises the same reader as scaled HDMI.
// Count only the overlay on a black input. OSD_COLOR=4 tints even
// empty cells red, so an extra row or a clipped edge fails the test.
static void render(int rot, int width, int height, int fill, bool hd = false) {
    const int w = hd ? 1920 : 384, h = hd ? 1080 : 288;
    const int sx = hd ? (rot ? 7 : 3) : 1;
    const int sy = hd ? (rot ? 3 : 4) : 1;
    const int cols = (rot ? height : width) * sx;
    const int rows = (rot ? width : height) * sy;
    int row = 0;
    // Wait for size detection and the interlace enable pipeline.
    for (int f = 0; f < 8; ++f) {
        for (int v = 0; v < h + 8; ++v) {
            int col = 0;
            for (int u = 0; u < w + (hd ? 280 : 64); ++u) {
                osd.de_in = u < w && v < h;
                osd.hs_in = u >= w + 8 && u < w + 16;
                osd.vs_in = v == h + 3;
                osd.clk_video = 1; osd.eval();
                osd.clk_video = 0; osd.eval();
                if (f != 7 || !osd.de_out || !osd.dout) continue;
                const int a = col / sx, b = row / sy;
                const int x = rot == 1 ? b : rot == 3 ? width - 1 - b : a;
                const int y = rot == 1 ? height - 1 - a : rot == 3 ? a : b;
                const bool ink = (pattern(y / 8, x, fill) >> (y & 7)) & 1;
                if (row >= rows || col >= cols || osd.dout != (ink ? 0xe0c0c0 : 0x200000)) {
                    std::fprintf(stderr, "FAIL rot=%d %dx%d fill=%d source=(%d,%d) expected ink=%d got RGB=%06x\n",
                        rot,width,height,fill,x,y,ink,osd.dout);
                    std::exit(1);
                }
                ++col;
                ++checked;
            }
            if (col && col != cols) {
                std::fprintf(stderr, "FAIL rot=%d row %d width %d expected %d\n",rot,row,col,cols);
                std::exit(1);
            }
            if (col) ++row;
        }
    }
    if (row != rows) {
        std::fprintf(stderr, "FAIL rot=%d height %d expected %d\n",rot,row,rows);
        std::exit(1);
    }
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    osd.din = 0;
    end_packet();
    for (int rot : {1, 3, 0}) {
        send(0x40); end_packet();
        enable(0x43,rot);
        write_rows(0,16,-1);
        render(rot,256,128,-1);
        send(0x40); end_packet();
        enable(0x49,rot);
        write_rows(0,8,0);
        render(rot,256,64,0);
        for (int fill : {95, 216}) {
            write_rows(4,5,fill);
            render(rot,256,64,fill);
        }
        render(rot,256,64,216,true);
        send(0x40); end_packet();
        enable(0x45,rot);
        write_rows(0,3,0);
        render(rot,192,24,0);
        std::printf("PASS OSD rot=%d file list, loading bar at three fills, 1080p and info popup\n",rot);
    }
    std::printf("PASS OSD %lu output pixels\n",checked);
    osd.final();
}
