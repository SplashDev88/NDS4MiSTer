"""Test actual camera-row source with randomized palettes, flags and blend coefficients."""
import os, subprocess, tempfile
from pathlib import Path
src=Path(__file__).resolve().parents[2]/'third_party/melonDS/src'
s=(src/'GPU2D_Soft.cpp').read_text()
main=s[s.index('    const auto trainLine ='):s.index('    if (trainLine())')]
cc=s[s.index('u32 SoftRenderer2D::ColorComposite'):s.index('#if defined(__ARM_NEON)',s.index('u32 SoftRenderer2D::ColorComposite'))].replace('SoftRenderer2D::','')
op=(src/'GPU_ColorOp.h').read_text()
op=op[op.index('static constexpr u32 ColorBlend4'):op.index('static constexpr u32 ColorBrightnessDown')+op[op.index('static constexpr u32 ColorBrightnessDown'):].index('\n}')+2]
t=r'''
#include <algorithm>
#include <array>
#include <random>
#include <cassert>
#include <cstdio>
#include <cstdint>
using u32=uint32_t;using u16=uint16_t;
namespace fpga3d {bool spiritShadowStrips=true;}
namespace NDS4MiSTer {bool trace=false; bool Trace2DEnabled(){return trace;} bool CompositeLineEnabled(){return false;} bool CompositeLineBypassEnabled(){return false;} }
OPS
struct State {
 struct {u32 CaptureCnt;bool CaptureEnable=true,ScreensEnabled=true; struct {u32 DispCnt;}GPU2D_A,GPU2D_B;
  struct {bool NarrowOverlaySpansEnabled(){return false;}}GPU3D;
  u16 VRAMFlat_BBG[65536];alignas(2) uint8_t Palette[2048];}GPU;
 struct {unsigned Num,LayerEnable,BlendCnt,BGCnt[4],EVA=0,EVB=0,EVY=0;
  int BGRotA[2], BGRotC[2], BGXRefInternal[2], BGYRefInternal[2];
  u16 ext[4096];const u16* GetOBJExtPal()const{return ext;}} GPU2D;
 enum {OBJ_IsOpaque=1<<18,OBJ_DirectColor=1<<15,OBJ_StandardPal=1<<12};
 bool opaqueSeeded=false,backmost3D=false;
 struct {u32 Output3D[256];}Parent;
 u32 NumSprites,BGOBJLine[512],OBJLine[256],WindowMask[256];
 CC
 bool run(u32* dst){
 BODY
 return trainLine();
 }
 static u32 rgb(u16 c){
    return ((c&31)*2) | ((((c>>5)&31)*2+(c>>15))<<8) | (((c>>10)&31)<<17);
 }
 u32 reference(int i)const {
   u32 base=BGOBJLine[0],below=0;
   if(!GPU2D.Num){
     auto p=Parent.Output3D[i];
     if(p>>24){below=base;base=p|0x40000000u;}
   }else{
     u16 bg=GPU.VRAMFlat_BBG[((GPU2D.BGYRefInternal[1]>>8)*256)+i];
     if(bg&32768){below=base;base=0x08000000u | rgb(bg&32767);}
     auto o=OBJLine[i];
     if(NumSprites && (o&OBJ_IsOpaque)){
       below=base;
       u16 c=o&OBJ_DirectColor?(o&32767):o&OBJ_StandardPal?(GPU.Palette[1536+2*(o&255)]|(GPU.Palette[1537+2*(o&255)]<<8)):GPU2D.ext[o&4095];
       base=(o&0xff000000)|rgb(c);
     }
   }
   return ColorComposite(i,base,below);
 }
};
static State s;
int main(){
 std::mt19937 gen(0x70d581a);
 u32 out[256];
 auto&a=s.GPU2D;auto&g=s.GPU;
 g.GPU2D_B.DispCnt=0x40211835u;
 a.BGRotA[1]=256;a.BGCnt[3]=0x4087;
 for(auto& p:g.Palette)p=gen();
 for(auto& p:a.ext)p=gen();
 for(auto& p:g.VRAMFlat_BBG)p=gen();
 for(int j=0;j<32768;++j){
   bool d=(j&2);
   a.Num=j&1;g.CaptureCnt=d?0x80330010:0x80320010;
   g.GPU2D_A.DispCnt=d?0x19118:0x11118;
   a.LayerEnable=a.Num?0x18:0x11;a.BlendCnt=a.Num||d?0x3f40:0x850;
   a.BGYRefInternal[1]=gen()&65535;
   a.EVA=gen()%17;a.EVB=gen()%17;
   s.NumSprites=a.Num?gen()%12:0;
   s.BGOBJLine[0]=0x20000000|State::rgb(gen());
   for(int i=0;i<256;++i){
     s.WindowMask[i]=0xff;
     s.Parent.Output3D[i]=gen()&0x1f3f3f3f;
     u32 flags=gen()%4,tag=flags>=2?(0xc0u+gen()%15+2):flags==1?0x80:0x10;
     s.OBJLine[i]=(tag<<24)|(gen()&0xf0000)|
        (flags>=2?0x8000u|(gen()&32767):(gen()&8191));
   }
   assert(s.run(out));
   for(int i=0;i<256;i++)assert(out[i]==s.reference(i));
   g.CaptureCnt^=0x10000;assert(!s.run(out));g.CaptureCnt^=0x10000;
   a.LayerEnable^=4;assert(!s.run(out));a.LayerEnable^=4;
   NDS4MiSTer::trace=true;assert(!s.run(out));NDS4MiSTer::trace=false;
   if(a.Num){a.BGYRefInternal[1]=-1;assert(!s.run(out));}
   else{s.NumSprites=1;assert(!s.run(out));}
 }
 std::puts("PASS 8388608 randomized pixels + 131072 guard checks");
}
'''
with tempfile.TemporaryDirectory() as td:
    d=Path(td)
    (d/'compare2d.cpp').write_text(t.replace('OPS',op).replace(' CC\n',cc).replace(' BODY\n',main))
    subprocess.run([os.environ.get('CXX', 'c++'), '-std=c++17', '-O2', 'compare2d.cpp', '-o', 'compare2d'], cwd=d, check=True)
    subprocess.run([str(d/'compare2d')], cwd=d, check=True)
