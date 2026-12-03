// SPDX-License-Identifier: GPL-3.0-or-later
// Exercise real command dispatch, partial matrix writes, stack operations and restore.
#include "NDS.h"
#include <cstdio>
#include <memory>
#include <random>
#include <cstring>
#include <stdexcept>
using namespace melonDS;

static void check(bool ok,const char* why) {
    if (!ok) throw std::runtime_error(why);
}
int main() try {
    NDSArgs args;args.JIT=std::nullopt;auto nds=std::make_unique<NDS>(std::move(args));nds->Reset();
    auto& g=nds->GPU.GPU3D;unsigned checks=0,fast=0;
    auto word=[&](u8 c,u32 p){g.WriteExternalNormalizedCommand(c,p);g.ExecuteCommand();};
    auto coords=[&](u32 seed){
        for (unsigned mode=0;mode<4;++mode) {
            word(0x2a,mode<<30);
            for(unsigned k=0;k<13;++k) {
                const u32 ab=k==0?0x80007fff:k==1?0x7fff8000:((seed*747796405u+2891336453u)^(k*711877191u));
                const s16 s=ab,t=ab>>16;
                auto component=[&](unsigned c)->s16 {
                    if(mode!=1)return c?t:s;
                    const auto* m=g.TexMatrix;
                    const s64 full=s64(s)*m[c]+s64(t)*m[4+c]+s64(m[8+c])+m[12+c];
                    return s16(u16(u64(full)>>12));
                };
                const auto x=component(0),y=component(1);
                word(0x22,ab);
                check(g.RawTexCoords[0]==s && g.RawTexCoords[1]==t &&
                      g.TexCoords[0]==x && g.TexCoords[1]==y,"texcoord mismatch");
                ++checks;
                fast+=g.ExternalCommandReplay && g.TextureMatrixKnownIdentity && mode==1;
            }
        }
    };
    check(!g.UsePairedTextureCoordinates,"new session must default to scalar");
    for(bool paired:{false,true}) for(bool external:{false,true}) for(bool dawn:{false,true}) {
        g.SetPairedTextureCoordinatesEnabled(paired);
        g.Reset();g.SetEnabled(true,true);g.SetExternalCommandReplay(external);g.SetLightingResultReuseEnabled(dawn);
        check(!g.TextureMatrixKnownIdentity,"reset kept identity proof");
        check(g.UsePairedTextureCoordinates==paired,"reset lost host policy");
        for(unsigned op=0x16;op<=0x1c;++op) {
            word(0x10,3);word(0x15,0);
            check(g.TextureMatrixKnownIdentity==dawn,"identity proof");
            coords(op);
            // Keep the old matrix valid while a multi-word matrix is incomplete.
            const unsigned counts[]={16,12,16,12,9,3,3};
            for(unsigned w=0;w<counts[op-0x16];++w) {
                word(op,0xc001cafeu+w*0x163857u);
                if(w+1<counts[op-0x16])check(g.TextureMatrixKnownIdentity==dawn,"partial matrix write");
            }
            check(!g.TextureMatrixKnownIdentity,"matrix mutation kept identity");
            coords(op);
            word(0x11,0);word(0x15,0);coords(op+101);word(0x12,1);
            check(!g.TextureMatrixKnownIdentity,"matrix pop");coords(op+202);
            word(0x13,0);word(0x15,0);word(0x14,0);
            check(!g.TextureMatrixKnownIdentity,"matrix restore");coords(op+303);
            Savestate saved;g.DoSavestate(&saved);saved.Finish();check(!saved.Error,"state save failed");
            word(0x15,0);
            Savestate reload(saved.Buffer(),saved.Length(),false);g.DoSavestate(&reload);
            check(!reload.Error && !g.TextureMatrixKnownIdentity,"state load kept stale identity");
            check(g.UsePairedTextureCoordinates==paired,"savestate changed host policy");
            coords(op+404);
            word(0x15,0);word(0x10,1);word(0x15,0);word(0x10,3);
            check(g.TextureMatrixKnownIdentity==dawn,"position matrix disturbed texture proof");
            g.SetLightingResultReuseEnabled(!dawn);coords(op+505);g.SetLightingResultReuseEnabled(dawn);
        }
        // Exercise the actual linked command path with full-width random
        // coefficients, not only the standalone benchmark's arithmetic.
        std::mt19937 random(0x19b30ca7);
        for(unsigned sample=0;sample<1024;++sample) {
            word(0x10,3);
            for(unsigned w=0;w<16;++w)word(0x16,random());
            coords(random());
        }
        // Updates to projection/position/vector matrices must not disturb
        // the texture matrix or the texture stack.
        s32 texture[16];std::memcpy(texture,g.TexMatrix,sizeof(texture));
        for(unsigned mode=0;mode<3;++mode) {
            word(0x10,mode);
            word(0x11,0);word(0x13,0);word(0x15,0);
            for(unsigned op=0x16;op<=0x1c;++op) {
                const unsigned counts[]={16,12,16,12,9,3,3};
                for(unsigned w=0;w<counts[op-0x16];++w)word(op,random());
            }
            word(0x12,1);word(0x14,0);
            check(std::memcmp(texture,g.TexMatrix,sizeof(texture))==0,"other matrix changed texture matrix");
            coords(random());
        }
    }
    check(checks==8*(7*7+1024+3)*4*13 && fast==7*4*13,"insufficient coverage");
    std::printf("GX_TEXCOORD_MODE1_PASS cases=%u identity=%u\n",checks,fast);return 0;
} catch(const std::exception& e){std::fprintf(stderr,"%s\n",e.what());return 1;}
