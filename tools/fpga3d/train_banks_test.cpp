#include "Savestate.h"
#include "Args.h"
#include "NDS.h"
#include <algorithm>
#include <fstream>
#include <iostream>
#include <memory>
#include <vector>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
using namespace melonDS;
using Clock=std::chrono::steady_clock;
#define req(x) do {if(!(x)){std::cerr<<"check "<<__LINE__<<" "<<#x<<"\n";std::exit(1);}}while(0)
struct Word {u32 op,arg;};
static std::unique_ptr<melonDS::NDS> setup(){
 NDSArgs args;args.JIT=std::nullopt;
 auto nds=std::make_unique<melonDS::NDS>(std::move(args),nullptr);
 nds->Reset();
 return nds;
}
static void init(GPU3D& g,unsigned pass,bool on){
 g.Reset();g.SetEnabled(true,true);g.SetExternalCommandReplay(true);
 g.SetHighResolutionCoordinatesEnabled(false);
 g.SetDenseModelGeometryEnabled(on);
 g.SetVectorWDepthEnabled(false);g.SetColumnRunsEnabled(false);
 g.NDS.ARM9Timestamp=0;
 g.NDS.ARM7Timestamp=0;
 g.Timestamp=0;
 g.ProjMatrix[15]=(pass%3==0?4096:pass%3==1?16384:5700);
 g.ProjMatrix[11]=int(pass%4)*190;
 g.ClipMatrixDirty=true;
 for(int i=0;i<31;i++)
  for(int j=0;j<16;j++)g.PosMatrixStack[i][j]=g.PosMatrix[j];
}
static void step(GPU3D& g,u32 dt){
 auto& nds=g.NDS;
 nds.ARM9Timestamp+=u64(dt)<<nds.ARM9ClockShift;
 nds.ARM9Target=nds.ARM9Timestamp;
 nds.ARM7Target=nds.ARM7Timestamp=nds.ARM9Timestamp>>nds.ARM9ClockShift;
 g.Run();
}
static unsigned triples=0;
static void input(GPU3D& g,const Word *w,size_t count,bool triple){
 for(size_t i=0;i<count;){
  if(triple && i+3<=count){
   g.WriteExternalNormalizedCommandTriple(w[i].op | w[i+1].op<<8 | w[i+2].op<<16,w[i].arg,w[i+1].arg,w[i+2].arg);
   triples++;i+=3;
  }else{g.WriteExternalNormalizedCommand(w[i].op,w[i].arg);i++;}
 }
}
static void state(GPU3D &a,GPU3D& b){
#define same(x) req(std::memcmp(&a.x,&b.x,sizeof(a.x))==0)
 same(ExecParams);same(ExecParamCount);same(GXStat);same(NumPushPopCommands);same(NumTestCommands);
 same(CycleCount);same(Timestamp);same(VertexPipeline);same(NormalPipeline);
 same(PolygonPipeline);same(VertexSlotsFree);same(VertexSlotCounter);
 same(ExternalBatchRead);same(ExternalBatchCount);same(NumVertices);same(NumPolygons);
 same(NumOpaquePolygons);same(DispCnt);same(RenderNumPolygons);same(GXCommandDrops);
 same(RawTexCoords);same(TexCoords);same(CurVertex);same(VertexColor);same(VertexNumInPoly);
 same(VertexNum);same(FlushRequest);same(FlushAttributes);same(PolygonMode);same(NumConsecutivePolygons);
 same(PosMatrix);same(CurPolygonAttr);same(PolygonAttr);same(RenderFrameIdentical);
 req(!a.GXCommandDrops);
}
static void compare(GPU3D&a,GPU3D&b){
 state(a,b);
 for(unsigned i=0;i<a.NumVertices;i++){
  same(CurVertexRAM[i].Position);same(CurVertexRAM[i].Color);same(CurVertexRAM[i].TexCoords);
  same(CurVertexRAM[i].FinalPosition);same(CurVertexRAM[i].FinalColor);same(CurVertexRAM[i].HiresPosition);
  same(CurVertexRAM[i].Clipped);
 }
 for(unsigned i=0;i<a.NumPolygons;i++){
  same(CurPolygonRAM[i].SortKey);same(CurPolygonRAM[i].NumVertices);same(CurPolygonRAM[i].Translucent);
  same(CurPolygonRAM[i].Attr);same(CurPolygonRAM[i].TexParam);same(CurPolygonRAM[i].WBuffer);
  same(CurPolygonRAM[i].FacingView);same(CurPolygonRAM[i].Degenerate);
  auto &x=a.CurPolygonRAM[i],&y=b.CurPolygonRAM[i];
  for(unsigned j=0;j<x.NumVertices;j++){
   req(x.Vertices[j]-a.CurVertexRAM==y.Vertices[j]-b.CurVertexRAM);
   req(x.FinalZ[j]==y.FinalZ[j] && x.FinalW[j]==y.FinalW[j]);
  }
 }
}
static unsigned ready,compared,partial,blocked,skips,peak,loads,flips,empty,retained;
static void view(GPU3D&a,GPU3D&b){
 b.PrepareModelOutput();b.PrepareModelOutput();
 req(!b.LatchedModelTail);
 state(a,b);
 ++ready;
 for(unsigned i=0;i<a.RenderNumPolygons;i++){
  auto &x=*a.RenderPolygonRAM[i],&y=*b.RenderPolygonRAM[i];
  req(&x-a.PolygonRAM==&y-b.PolygonRAM);
  ++compared;
#define equal(member) req(x.member==y.member)
  equal(NumVertices);equal(Attr);equal(TexPalette);equal(TexParam);equal(Degenerate);equal(FacingView);equal(Translucent);equal(IsShadowMask);equal(IsShadow);equal(Type);equal(WBuffer);equal(SortKey);
  equal(VTop);equal(VBottom);equal(YTop);equal(YBottom);equal(XTop);equal(XBottom);
#undef equal
  for(unsigned j=0;j<x.NumVertices;++j){
   req(x.FinalZ[j]==y.FinalZ[j] && x.FinalW[j]==y.FinalW[j]);
   const auto *u=x.Vertices[j],*v=y.Vertices[j];
   req(u-a.VertexRAM==v-b.VertexRAM);
#define match(member) req(!std::memcmp(&u->member,&v->member,sizeof(u->member)))
   match(Position);match(TexCoords);match(Color);match(Clipped);match(FinalPosition);match(FinalColor);match(HiresPosition);
#undef match
  }
 }
}
static void save(GPU3D&a,GPU3D&b){
 Savestate m,n;
 req(b.ModelTail && b.LatchedModelTail);++partial;
 a.DoSavestate(&m);b.DoSavestate(&n);m.Finish();n.Finish();
 req(!m.Error&&!n.Error&&m.Length()==n.Length());req(!b.ModelTail&&!b.LatchedModelTail);
 compare(a,b);view(a,b);
 // Reload each renderer from the other one's state.
 Savestate oldImage(m.Buffer(),m.Length(),false),newImage(n.Buffer(),n.Length(),false);
 a.DoSavestate(&newImage);b.DoSavestate(&oldImage);
 req(!oldImage.Error&&!newImage.Error);
 compare(a,b);view(a,b);
 ++loads;
}

int main(){
 // Generate twenty DS command lists without game files. Include both
 // strip types, clipped geometry, changing depths and off-screen vertices.
 std::vector<std::vector<Word>> models;
 for(int k=0;k<20;k++){
  auto &m=models.emplace_back();
  m.push_back({0x40,unsigned(k%4)});
  for(int i=0;i<96;i++){
   const int a=(i&1)?168:-165;
   const int b=(i&2)?160:-165;
   int x=a+k*2, y=b+((i/4)%10)*3,z=(k*37+i*7)%290-145;
   if(k%6==5&&i%3==0)x=-321;
   if(i%11==0)m.push_back({0x20,unsigned(i*331)&32767});
   m.push_back({0x22,unsigned((i*7)&2047) | (unsigned((k*137)&2047)<<16)});
   m.push_back({0x24,(unsigned(x)&1023)|((unsigned(y)&1023)<<10)|((unsigned(z)&1023)<<20)});
  }
  m.push_back({0x41,0});
 }
 auto left=setup();auto right=setup();auto&a=left->GPU.GPU3D;auto&b=right->GPU.GPU3D;
 for(unsigned pass=0;pass<12;++pass){
  init(a,pass,false);init(b,pass,true);
  b.EnableDeferredModelOutput();req(b.DeferModelOutput);
  for(unsigned k=0;k<models.size();++k){
   std::vector<Word> p{{0x10,1},{0x15,0},{0x60,0xbfff0000},{0x29,(k%2?0x1f10c0u:0x1010c0u)|(pass%2?8192u:0u)},{0x2a,pass%4<<30}};
   unsigned total=0;
   if(k!=11){
    do{const auto&l=models[(k+total)%20];p.insert(p.end(),l.begin(),l.end());total++;}while(p.size()<(pass>=4?13200:1400));
   }
   p.push_back({0x50,(k*3+pass)%4});
   bool saved=false;
   for(unsigned i=0;i<p.size();){
    unsigned n=std::min<unsigned>(p.size()-i,pass%3==0?37:256);
    input(a,p.data()+i,n,true);input(b,p.data()+i,n,true);i+=n;
    step(a,n*32768);step(b,n*32768);state(a,b);
    req(b.ModelTail<=b.NumPolygons);
    if(k==4 && !saved && b.ModelTail&&b.LatchedModelTail&&i<p.size()/2){
     save(a,b);saved=true;
    }
   }
   req(a.FlushRequest&&b.FlushRequest);
   if(b.ModelTail&&b.LatchedModelTail)skips++;
   unsigned tail=b.ModelTail;
   if(b.NumPolygons && b.CurPolygonRAM[0].WBuffer!=bool(b.FlushAttributes&2))flips++;
   a.VBlank();b.VBlank();state(a,b);
   req(b.LatchedModelTail==tail&&!b.ModelTail);
   peak=std::max(peak,b.RenderNumPolygons);
   if(!b.RenderNumPolygons)empty++;
   if(k%4==1){a.VBlank();b.VBlank();state(a,b);req(b.LatchedModelTail==tail);if(tail)retained++;}
   if((k!=3&&k%3==0)||k==11||k==19||pass>=9)view(a,b);
  }
 }
 req(ready>70&&compared>20000&&peak>1500&&skips>20&&loads>3&&retained>10&&flips>20&&empty>=12);
 b.Reset();req(!b.ModelTail&&!b.LatchedModelTail);
 for(int flag=0;flag<8;flag++){
  auto other=setup();auto&g=other->GPU.GPU3D;init(g,1,true);
  switch(flag){
   case 0:g.SetExternalCommandReplay(false);break;
   case 1:g.SetDenseModelGeometryEnabled(false);break;
   case 2:g.SetCompareSubmittedPolygons(true);break;
   case 3:g.SetFixedWProjectionEnabled(true);break;
   case 4:g.SetHighResolutionCoordinatesEnabled(true);break;
   case 5:g.SetLightingResultReuseEnabled(true);break;
   case 6:g.SetColoredQuadsEnabled(true);break;
   case 7:g.SetRowDepthRectanglesEnabled(true);break;
  }
  g.EnableDeferredModelOutput();req(!g.DeferModelOutput);blocked++;
 }
 printf("PASS delayed views=%u polygons=%u peak=%u superseded=%u save_load=%u mode_changes=%u retained=%u empty=%u excluded=%u\n",ready,compared,peak,skips,loads,flips,retained,empty,blocked);
}
