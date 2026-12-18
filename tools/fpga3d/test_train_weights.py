# SPDX-License-Identifier: GPL-3.0-only
"""Exercise the renderer's actual SetMapRow and SetX helpers under sanitizers."""
import os,sys,subprocess,tempfile
from pathlib import Path
source=(Path(sys.argv[1]) if len(sys.argv)>1 else Path(__file__).resolve().parents[2]/'third_party/melonDS/src')
s=(source/'GPU3D_Soft.h').read_text()
code="""#include "NDS4MiSTer_FastDivide.h"
#include <random>
#include <cassert>
#include <cstdio>
namespace melonDS {
using s32=int32_t; using s64=int64_t; using u32=uint32_t; using u64=uint64_t;
""" + s[s.index('[[gnu::hot, gnu::noinline]] inline void\nNDS4MiSTerNormalizePerspectiveFactorWide('):s.index('[[gnu::always_inline, gnu::hot]] inline bool\nNDS4MiSTerAdvancePerspectiveFactorFast(')] + s[s.index('    template<int dir>\n    class Interpolator'):s.index('        // A clipped span or a stencil hole')] + s[s.index('        s32 x0, x1, xdiff, x;'):s.index('    template<int side>\n    class Slope')] + r"""
}
int main() {
    using namespace melonDS;
    std::mt19937 gen(191820);
    int total=0;
    for(int h=1;h<=192;++h) for(int trial=0;trial<1024;++trial) {
        int a=gen()&65535,b=gen()&65535;
        if(trial<256) {a=(trial&15)*4369; b=(trial/16)*4369;}
        else if(trial<320) {a=trial-256;b=1;}
        else if(trial<352) {a=65535;b=trial-320;}
        else if(trial<384) {b=a&=0xff80;}
        int base=192-h;
        Interpolator<1> ref(base,192,a,b,true), alt(base,192,a,b,true);
        for(int y=0;y<=h;++y) {
            ref.SetX(base+y);
            if((trial&1) && y%3==1) alt.SetX(base+y);
            else alt.SetMapRow<true>(base+y);
            assert(ref.x==alt.x && ref.yfactor==alt.yfactor);
            uint64_t d=uint64_t(y)*ref.w0d+uint64_t(h-y)*ref.w1d;
            uint64_t q=d?uint64_t(y)*ref.w0n*512/d:0;
            assert(alt.yfactor==q);
            ++total;
        }
    }
    std::printf("PASS %d row weights, including mixed stepping and endpoint fallback\n",total);
}
"""
with tempfile.TemporaryDirectory() as t:
    test=Path(t)/'weight_test'
    subprocess.run([os.getenv('CXX','clang++'),'-std=c++17','-O2','-fno-sanitize-recover=all','-fsanitize=address,undefined','-I',str(source),'-x','c++','-','-o',test],input=code.encode(),check=True)
    subprocess.run([test],check=True)
