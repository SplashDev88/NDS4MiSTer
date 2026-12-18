// SPDX-License-Identifier: GPL-3.0-only
#include "transport.h"
#include <cassert>
#include <cstdio>
#include <random>

int main()
{
 using namespace fpga3d;
 Frame f;
 constexpr size_t n=4096;
 std::array<std::array<uint32_t,n>,3> pixels;
 std::mt19937 rng(1184);
 for(auto& a:pixels)for(auto& v:a)v=0x1f000000u|(rng()&0x003f3f3fu);
 uint64_t revision=1;
 unsigned hits=0,misses=0;
 auto visit=[&](unsigned screen,size_t count=n) {
  f.reset(); f.allowIndexed=false;
  auto* p=pixels[screen].data();
  std::vector<Frame::TextureUse> uses{{p,count,43}};
  f.residentValid=true;
  const bool current=f.preparedTextures.matches(uses,revision);
  const bool hit=current || f.rotateTextures(uses,revision);
  assert(!hit || current || !f.residentValid);
  PreparedTextureBorrow borrow(hit?&f:nullptr);
  if(!hit) {
   assert(f.addTexture(p,count));
   f.preparedTextures.remember(uses,f.textures,f.textureOffsets,revision,true,false);
   assert(f.preparedTextures.ready);
   borrow.retainOnExit(f);
   ++misses;
  } else ++hits;
  assert(f.textures.size()==count && f.textureOffsets.at(p)==Textures);
  assert(std::equal(f.textures.begin(),f.textures.end(),p));
  return hit;
 };
 assert(!visit(0));assert(!visit(1));
 assert(f.preparedTextures.generation==f.alternateTextures.generation);
 assert(visit(0));assert(visit(1));
 pixels[0][19]^=1;++revision;assert(!visit(0));assert(visit(1));
 assert(!visit(0,1024));assert(visit(1));assert(!visit(0));
 revision=0;pixels[1][n-1]^=1;assert(!visit(1));assert(visit(0));
 for(int i=0;i<4096;++i){
  unsigned s=(i%11)?i%2:rng()%3;
  if(i%9==0)pixels[s][rng()%(n/2)]^=1;
  visit(s,(i%37)?n:n/2);
 }
 assert(f.alternateHits>2000 && misses>400);
 std::printf("PASS %u visits, %u hits, %u misses, %llu alternate hits\n",hits+misses,hits,misses,(unsigned long long)f.alternateHits);
}
