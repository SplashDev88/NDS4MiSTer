// SPDX-License-Identifier: GPL-3.0-or-later
#include "Vtb_stream512.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
static uint16_t data(uint32_t a) {return uint16_t((a>>1) ^ (a>>15) ^ (a>>25) ^ 0xa89e);}
static uint32_t mapped(uint32_t a){
    if(a<0x18000000) return a;
    if(a<0x18800000) return a+0x4800000;
    if(a<0x19000000) return a+0x7000000;
    return a-0x18000000;
}
int main(int argc,char **argv) {
    Verilated::commandArgs(argc,argv);
    Vtb_stream512 d;
    constexpr unsigned length=512u<<20;
    unsigned sent=0, written=0, markers=0;
    auto check=[&](bool b){if(!b){
        std::fprintf(stderr,"Mismatch sent=%08x written=%08x offset=%08x verify=%u error=%d\n",
                     sent,written,d.offset,d.verified,int(d.tail_fault));
        std::exit(1);
    }};
    for(unsigned i=0;i<1200000000u;++i) {
        d.reset=i<4;
        d.ioctl_download=i>=5 && sent<length;
        d.ioctl_wr=d.ioctl_download && !d.ioctl_wait;
        d.ioctl_addr=sent&0x7ffffffu;
        d.ioctl_dout=data(sent);
        d.clk=0; d.eval();
        if(d.ioctl_wr)sent+=2;
        if(d.probe){check(written==0x1c000000);++markers;}
        if(d.write_ddr || d.write_sd){
            check(d.write_sd==(written>=0x19000000) && d.write_ddr!=d.write_sd);
            check(d.offset==mapped(written) && d.payload==data(written));
            written+=2;
        }
        d.clk=1; d.eval();
        check(!d.fault && !d.tail_fault);
        if(d.cart_loaded){
            check(sent==length && written==length && d.rom_size==length && !d.ioctl_wait);
            check(markers==1 && d.verified==(112u<<16)+1);
            std::printf("PASS 512 MiB sequential load: %u halfwords, %u SDRAM line checks plus rank marker, %u cycles\n",written/2,d.verified-1,i);
            d.final();
            return 0;
        }
    }
    std::fprintf(stderr,"Stream timeout at %08x\n",written);
    return 1;
}
