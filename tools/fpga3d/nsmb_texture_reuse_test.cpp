// SPDX-License-Identifier: GPL-3.0-only
#include "transport.h"
#include <cassert>
#include <cstdio>

using namespace fpga3d;

int main() {
 std::vector<uint32_t> ctrl(0x100000/4),dst(0x300000/4),line(256);
 auto* mb=ctrl.data()+(Mailbox-0x3fc00000)/4;
 auto* device=dst.data()+(Textures-Output)/4;
 ctrl[0]=0x31443348;ctrl[2]=mb[7]=23;mb[6]=TiledMagic;
 bind(ctrl.data(),dst.data(),true,true);
 constexpr size_t budget=TextureBytes-MaxCommands*64;
 for(bool ownerOnly:{false,true})for(bool packed:{false,true}){
  packedTexturesEnabled=packed;
  Frame f;
  std::vector<uint32_t> a(1024,0x1f000000),b(2048,0x1f3f3f3f),c(256,0x07030303);
  using Uses=std::vector<Frame::TextureUse>;
  const Uses all{{a.data(),a.size(),10},{b.data(),b.size(),3},{c.data(),c.size(),9}};
  const Uses some{all[2],all[0]};
  auto& saved=f.preparedTextures;
  auto submit=[&](const Uses& uses,uint64_t rev,bool reuse,bool skip){
   f.reset();
   const bool hit=saved.matches(uses,rev) || f.preparedSubset(uses,rev,budget,false);
   assert(hit==reuse);
   PreparedTextureBorrow borrowed(hit?&f:nullptr);
   if(!hit){
    f.allowIndexed=false;
    for(const auto& u:uses)assert(f.addTexture(u.pixels,u.count));
    saved.remember(uses,f.textures,f.textureOffsets,rev,true,ownerOnly);
    assert(saved.ready);
    borrowed.retainOnExit(f);
   }
   f.uploadPreparedSet=true;
   assert(f.start());
   assert(f.textureUploadedBytes==(skip?0:f.textures.size()*4));
   assert(std::equal(f.textures.begin(),f.textures.end(),device));
   for(const auto& u:uses){
    Frame direct;
    direct.allowIndexed=false;
    assert(direct.addTexture(u.pixels,u.count));
    const unsigned addr=f.textureOffsets.at(u.pixels);
    assert((addr&3u)==(direct.textureOffsets.at(u.pixels)&3u));
    assert(std::equal(direct.textures.begin(),direct.textures.end(),device+(addr-Textures)/4));
   }
   mb[4]=f.sequence;
   assert(f.finishSubmission(line.data(),256,1));
  };
  submit(all,1,false,false);
  submit(all,1,true,true);
  const size_t bytes=saved.staged.size()*4;
  assert(f.preparedSubset(some,1,bytes,false));
  assert(!f.preparedSubset(some,1,bytes-1,false));
  assert(!f.preparedSubset(some,1,bytes,true));
  assert(!f.preparedSubset(some,0,budget,false) && !f.preparedSubset(some,2,budget,false));
  assert(!f.preparedSubset({},1,budget,false) && !f.preparedSubset(all,1,budget,false));
  auto changed=some;
  changed[1].count/=2;
  assert(!f.preparedSubset(changed,1,budget,false));
  changed[1].pixels=line.data();
  assert(!f.preparedSubset(changed,1,budget,false));
  f.residentTiles.push_back({0,64,2,128});
  assert(!f.preparedSubset(some,1,budget,false));
  f.residentTiles.clear();
  ++saved.generation;
  assert(!f.preparedSubset(some,1,budget,false));
  --saved.generation;
  submit(some,1,true,true);
  submit(all,1,true,true);
  // A different publisher, a remap or a new session invalidates DDR.
  for(int loss=0;loss<4;++loss){
   std::fill_n(device,bytes/4,0xdeadbeefu);
   if(loss==0)++textureWriterSerial;
   if(loss==1)bind(ctrl.data(),dst.data(),true,true);
   if(loss==2)ctrl[2]=mb[7]=ctrl[2]+1;
   if(loss==3)mb[4]=0;
   submit(some,1,true,false);
   submit(all,1,true,true);
  }
  a[0]=0x1f3f0000;
  submit(some,2,false,false);
  submit(all,2,false,false);
  submit(some,2,true,true);
  f.residentValid=false;
  assert(!f.preparedSubset(some,2,budget,false));
 }
 std::puts("PASS NSMB linear raw/packed, disappearing and returning materials, revision, extents, budget, ownership and completion");
}
