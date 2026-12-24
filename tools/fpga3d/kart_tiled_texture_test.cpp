#include <cassert>
#include <random>
#include "transport.h"
using namespace fpga3d;
int main(){
 std::vector<uint32_t> ctrl(0x100000/4),dst(0x300000/4),plain(256),token(3);
 auto mb=ctrl.data()+(Mailbox-0x3fc00000)/4;
 ctrl[0]=0x31443348;ctrl[2]=mb[7]=23;mb[6]=TiledMagic;
 bind(ctrl.data(),dst.data(),true,true);segmentedCommandsEnabled=true;
 Frame f;f.uploadPreparedSet=f.preparedTextures.ready=true;f.preparedTextures.generation=1;
 std::mt19937 rng(384);
 std::vector<Frame::TextureUse> uses;
 auto tx=dst.data()+(Textures-Output)/4;
 int tests=0;
 for(unsigned trial=0;trial<512;trial++){
  f.textures.clear();uses.clear();f.textureOffsets.clear();
  ++f.preparedTextures.generation;
  std::vector<uint32_t> expect;
  for(unsigned t=0;t<3;t++){
   unsigned w=8u<<(rng()%6),h=8u<<(rng()%4),n=w*h,b=t==1?1:t==2?2:4;
   auto key=&token[t];uses.push_back({key,n,0,w});
   auto off=f.textures.size()*4;
   f.textureOffsets[key]=(Textures+off)|t;
   if(t==1)off+=1024;
   f.textures.resize((off+n*b)/4);
   for(auto i=expect.size();i<f.textures.size();++i)f.textures[i]=rng();
   expect.resize(f.textures.size());
   auto src=(const unsigned char*)f.textures.data()+off;auto out=(unsigned char*)expect.data()+off;
   if(t==1)std::memcpy(out-1024,src-1024,1024);
   for(unsigned y=0;y<h;y++)for(unsigned x=0;x<w;x++){
    unsigned z=w==8?y*w+x:(y/2)*2*w+(x/16)*32+(y%2)*16+x%16;
    std::memcpy(out+b*z,src+(y*w+x)*b,b);
   }
  }
  std::reverse(uses.begin(),uses.end());
  auto check=[&](bool request,bool want,bool hit){
   assert(f.start(nullptr,false,false,request?&uses:nullptr));
   assert(mb[0]==(want?TiledMagic:SegmentedMagic));
   assert(f.textureUploadedBytes==(hit?0:4*f.textures.size()));
   assert(!std::memcmp(tx,(want?expect:f.textures).data(),4*f.textures.size()));
   mb[4]=f.sequence;assert(f.finishSubmission(plain.data(),256,1));tests++;
  };
  check(true,true,false);check(true,true,true);
  check(false,false,false);check(false,false,true);
  check(true,true,false);mb[6]=HashedMagic;check(true,false,false);
  mb[6]=TiledMagic;check(true,true,false);bind(ctrl.data(),dst.data(),true,true);check(true,true,false);
  ++f.preparedTextures.generation;check(true,true,false);
  uses[0].width=0;check(true,false,false);
 }
 printf("PASS %d tiled uploads, resident hits, mode switches, rebindings, legacy and missing dimensions\n",tests);
}
