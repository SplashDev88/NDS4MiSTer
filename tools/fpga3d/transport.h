// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "codec.h"
#include "admission.h"
#include "profile.h"
#include "texture_residency.h"
#include "packed_texels.h"
#include <chrono>
#include <cstring>
#include <cstdio>
#include <thread>
#include <map>
#include <algorithm>
namespace fpga3d {
#ifdef NDS4MISTER_SEGMENTED_SNAPSHOT_TEST
#ifndef __APPLE__
#error Segmented snapshot bridge is a native Apple analysis target, never firmware.
#endif
inline void (*segmentedTestProgress)()=nullptr;
#endif
// Bound once by the service before it creates renderer threads. Reuses its
// existing mappings: no conflicting Device/WC aliases of physical memory.
inline volatile uint32_t* control=nullptr;
inline volatile uint32_t* publication=nullptr;
inline bool permitted=false,writeCombined=false,streaming=true;
inline bool textureResidencyEnabled=false;
inline bool preparedTexturesEnabled=false;
inline bool retainPreparedBuffers=false;
inline bool reuseJohtoModels=false;
inline bool fastCommandsEnabled=false;
inline bool segmentedCommandsEnabled=false;
inline bool hashedTexturesEnabled=false;
inline bool packedTexturesEnabled=false;
inline bool compactEnabled=false;
inline uint64_t bindingSerial=0,textureWriterSerial=0;
inline uint32_t poisonedSession=0;
inline uint64_t completedFrames=0,failedFrames=0;
inline void barrier(){
#if defined(__arm__)
 __asm__ volatile("dsb sy" ::: "memory");
#else
 __atomic_thread_fence(__ATOMIC_SEQ_CST);
#endif
}
inline void bind(void* c,void* p,bool allowed,bool wc=false){
 ++bindingSerial;
 control=static_cast<volatile uint32_t*>(c);publication=static_cast<volatile uint32_t*>(p);permitted=allowed;writeCombined=wc;
}
inline bool hashedCapability(uint32_t value){return value==HashedMagic || value==TiledMagic;}
inline bool available(){
 if(!permitted || !control || !publication)return false;
 uint32_t session=control[2];
 return session && session!=poisonedSession && control[0]==0x31443348 &&
   (control[(Mailbox-0x3fc00000+24)/4]==Magic || control[(Mailbox-0x3fc00000+24)/4]==SegmentedMagic || hashedCapability(control[(Mailbox-0x3fc00000+24)/4]) || control[(Mailbox-0x3fc00000+24)/4]==CompactMagic) &&
   control[(Mailbox-0x3fc00000+28)/4]==session;
}
inline bool segmentedAvailable(bool denseMap=false){return (segmentedCommandsEnabled || denseMap) && writeCombined && available() &&
 (control[(Mailbox-0x3fc00000+24)/4]==SegmentedMagic || hashedCapability(control[(Mailbox-0x3fc00000+24)/4]));}
inline bool hashingAvailable(){return hashedTexturesEnabled && writeCombined && available() && hashedCapability(control[(Mailbox-0x3fc00000+24)/4]);}
inline bool compactAvailable(){return compactEnabled && available() && control[(Mailbox-0x3fc00000+24)/4]==CompactMagic;}
// Compact physical descriptors use fixed 64-byte spacing. Logical commands
// remain 128 bytes so native fixtures retain their independent readable ABI.
inline unsigned commandWords(const Command& c){return (c[0]==1 || c[0]==6)?7:c[0]==2?16:c[0]==3?3:c[0]==5?2:c[0]==4?13:c[0]==7?10:16;}
typedef uint64_t MMIO64 __attribute__((__may_alias__));
inline void uploadCommands(volatile uint32_t* target,const std::vector<Command>& commands){
 const bool aligned=(reinterpret_cast<uintptr_t>(target)&7)==0;
 for(const auto& c:commands){
  const PackedCommand packed=pack(c);
  const unsigned count=commandWords(c);unsigned i=0;
  if(aligned)for(;i+1<count;i+=2)
   *reinterpret_cast<volatile MMIO64*>(target+i)=uint64_t(packed[i])|(uint64_t(packed[i+1])<<32);
  for(;i<count;i++)target[i]=packed[i];
  // The consumer checks bit 511 for every opcode. A short command can reuse
  // a slot formerly occupied by compact mask data or an invalid descriptor.
  if(count<16)target[15]=packed[15];
  target+=16;
 }
}
inline void uploadTextures(volatile uint32_t* target,const std::vector<uint32_t>& data){
 if(writeCombined){if(!data.empty())std::memcpy(const_cast<uint32_t*>(target),data.data(),data.size()*4);}
 else for(uint32_t w:data)*target++=w;
}
inline void copyOutput(uint32_t* destination,size_t stride,unsigned first=0,unsigned end=192,bool map=false){
 for(unsigned y=first;y<end;y++){
  if(writeCombined){
#if defined(__arm__) && defined(__ARM_NEON)
   // Each Kart WC row is immutable by this point. Alternate two
   // 64-byte groups so destination stores can overlap later reads.
   if(kartTextureBanks){
    auto* src=publication+y*256;
    auto* dst=destination+y*stride;
    unsigned n=15;
    asm volatile(
      "vld1.64 {d16-d19}, [%[src]]!\n\t"
      "vld1.64 {d20-d23}, [%[src]]!\n\t"
      "1:\n\t"
      "vld1.64 {d24-d27}, [%[src]]!\n\t"
      "vst1.64 {d16-d19}, [%[dst]]!\n\t"
      "vld1.64 {d28-d31}, [%[src]]!\n\t"
      "vst1.64 {d20-d23}, [%[dst]]!\n\t"
      "subs %[n], %[n], #2\n\t"
      "blo 2f\n\t"
      "vld1.64 {d16-d19}, [%[src]]!\n\t"
      "vst1.64 {d24-d27}, [%[dst]]!\n\t"
      "vld1.64 {d20-d23}, [%[src]]!\n\t"
      "vst1.64 {d28-d31}, [%[dst]]!\n\t"
      "b 1b\n\t"
      "2:\n\t"
      "vst1.64 {d24-d27}, [%[dst]]!\n\t"
      "vst1.64 {d28-d31}, [%[dst]]!"
      : [src] "+&r"(src), [dst] "+&r"(dst), [n] "+&r"(n)
      :
      : "cc","memory","d16","d17","d18","d19","d20","d21","d22","d23",
        "d24","d25","d26","d27","d28","d29","d30","d31");
    continue;
   }
   // Qualified overworld and Spirit Tracks frames have full WC rows.
   if(spiritShadowStrips || map){
    // Exactly one published row. Use consecutive aligned reads from the
    // write-combined framebuffer without prefetching beyond its end.
    auto* src=publication+y*256;
    auto* dst=destination+y*stride;
    for(unsigned i=0;i<8;++i){
     asm volatile(
       "vldmia %[src]!, {d16-d31}\n\t"
       "vstmia %[dst]!, {d16-d31}"
       : [src] "+&r"(src), [dst] "+&r"(dst)
       :
       : "memory","d16","d17","d18","d19","d20","d21","d22","d23",
         "d24","d25","d26","d27","d28","d29","d30","d31");
    }
    continue;
   }
#endif
   std::memcpy(destination+y*stride,const_cast<const uint32_t*>(publication)+y*256,1024);
  }
  else for(unsigned x=0;x<256;x++)destination[y*stride+x]=publication[y*256+x];
 }
}
// F3D5 permits an immutable producer prefix. WC command storage follows the
// immutable decoded textures in the existing WC mapping; Device storage is
// retained for batch callers without a WC mapping. No overlapping aliases.
inline void uploadPackedCommand(volatile uint32_t* target,const PackedCommand& packed,bool wc){
 if(wc)std::memcpy(const_cast<uint32_t*>(target),packed.data(),sizeof(packed));
 else {
  const unsigned opcode=packed[0];
  const unsigned count=(opcode==1 || opcode==6)?7:opcode==3?3:opcode==5?2:opcode==4?13:opcode==7?10:16;unsigned i=0;
  for(;i+1<count;i+=2)
   *reinterpret_cast<volatile MMIO64*>(target+i)=uint64_t(packed[i])|(uint64_t(packed[i+1])<<32);
  if(i<count)target[i]=packed[i];
  if(count<16)target[15]=packed[15];
 }
}
inline void uploadCommand(volatile uint32_t* target,const Command& c,bool wc){
 uploadPackedCommand(target,pack(c),wc);
}
template<unsigned n> static void copyKartTileRows(unsigned char* __restrict dst,const unsigned char* __restrict src,unsigned stride,unsigned h){
 for(unsigned y=0;y<h;y+=2){
  unsigned x=0;
#if defined(__arm__) && defined(__ARM_NEON)
  for(;x+64<=stride;x+=64){
   const auto* a=src+x;const auto* b=a+stride;auto* d=dst+2*x;
   if constexpr(n==16)
    asm volatile("vld1.8 {d16-d17}, [%0]!\n\t"
                 "vld1.8 {d18-d19}, [%1]!\n\t"
                 "vld1.8 {d20-d21}, [%0]!\n\t"
                 "vld1.8 {d22-d23}, [%1]!\n\t"
                 "vld1.8 {d24-d25}, [%0]!\n\t"
                 "vld1.8 {d26-d27}, [%1]!\n\t"
                 "vld1.8 {d28-d29}, [%0]\n\t"
                 "vld1.8 {d30-d31}, [%1]\n\t"
                 "vstmia %2, {d16-d31}" : "+&r"(a),"+&r"(b) : "r"(d) : "memory","d16","d17","d18","d19","d20","d21","d22","d23","d24","d25","d26","d27","d28","d29","d30","d31");
   else if constexpr(n==32)
    asm volatile("vld1.8 {d16-d19}, [%0]!\n\t"
                 "vld1.8 {d20-d23}, [%1]!\n\t"
                 "vld1.8 {d24-d27}, [%0]\n\t"
                 "vld1.8 {d28-d31}, [%1]\n\t"
                 "vstmia %2, {d16-d31}" : "+&r"(a),"+&r"(b) : "r"(d) : "memory","d16","d17","d18","d19","d20","d21","d22","d23","d24","d25","d26","d27","d28","d29","d30","d31");
   else
    asm volatile("vldmia %0, {d16-d23}\n\t"
                 "vldmia %1, {d24-d31}\n\t"
                 "vstmia %2, {d16-d31}" :: "r"(a),"r"(b),"r"(d):"memory","d16","d17","d18","d19","d20","d21","d22","d23","d24","d25","d26","d27","d28","d29","d30","d31");
  }
#endif
  for(;x<stride;x+=n){
   std::memcpy(dst+x*2,src+x,n);
   std::memcpy(dst+x*2+n,src+x+stride,n);
  }
  src+=2*stride;dst+=2*stride;
 }
}

struct Frame {
 struct TextureUse {const uint32_t* pixels;size_t count;uint64_t rows;unsigned width=0;};
 struct IndexedTexture {std::vector<uint32_t> source,encoded;uint64_t used=0;bool binary=false;};
 static constexpr size_t IndexedCacheBytes=4*1024*1024;
 std::map<const uint32_t*,IndexedTexture> indexedCache;
 size_t indexedCacheBytes=0;
 uint64_t indexedCacheSerial=0,indexedCacheHits=0;
 unsigned canonicalizedColors=0;
 std::vector<Command> commands;
 std::vector<PackedCommand> packedCommands;
 std::vector<uint32_t> textures;
 TextureResidency residentTextures;
 PreparedTextures preparedTextures;
 PreparedTextures alternateTextures;
 uint64_t alternateHits=0,kartImports=0;
 // After the first miss, try the other screen's prepared set. A miss
 // also rotates the older slot into place for the next remember().
 // Each slot has its own generation counter, so changing slots always
 // breaks the DDR ownership chain, even with equal generation numbers.
 bool rotateTextures(const std::vector<TextureUse>& uses,uint64_t revision){
  if(active || !preparedTextures.ready)return false;
  const bool hit=alternateTextures.matches(uses,revision);
  std::swap(preparedTextures,alternateTextures);
  residentValid=false;
  alternateHits+=hit;
  return hit;
 }
 uint64_t preparedAttempts=0,preparedHits=0;
 bool residentValid=false,uploadPreparedSet=false;
 uint64_t residentPreparedGeneration=0;
 uint64_t mapParentGeneration=0;
 size_t mapParentWords=0;
 uint32_t residentSession=0,residentSequence=0;
 uint64_t residentBinding=0,residentWriter=0;
 uint64_t textureUploadedBytes=0,residencyFrames=0,residencyRequested=0,residencyUploaded=0;
 std::map<const uint32_t*,uint32_t> textureOffsets;
 Outcome failure=Outcome::SubmitFailed;
 bool valid=true,active=false,transportError=false,recyclePublished=false,allowIndexed=true;
 const uint32_t* emptyFieldTexture=nullptr;
 bool segmented=false,hashed=false,compact=false;
 unsigned deadlineMs=100;
 uint8_t* stencil=nullptr;
 uint64_t uploadUs=0,waitUs=0,copyUs=0;
 uint32_t frameSession=0,sequence=0,commandBase=Commands;
 size_t published=0,commandCapacity=MaxCommands;
 std::vector<uint32_t> prefixPixels;
 unsigned prefixRows=0;
 size_t prefixCount=0;
 uint64_t prefixUpload=0,prefixWait=0,prefixCopy=0;
 std::chrono::steady_clock::time_point started,deadline;
 volatile uint32_t* mailbox=nullptr;
 void reset(){
  mapParentGeneration=0;mapParentWords=0;
  // An abandoned producer must never reuse bytes still owned by the FPGA.
  if(active){poisonedSession=frameSession;++failedFrames;}
  failure=Outcome::SubmitFailed;commands.clear();packedCommands.clear();textures.clear();textureOffsets.clear();stencil=nullptr;valid=true;active=false;transportError=false;recyclePublished=false;
  prefixRows=0;prefixCount=0;prefixUpload=prefixWait=prefixCopy=0;
  published=0;segmented=false;hashed=false;compact=false;commandCapacity=segmentedAvailable()?MaxSegmentedCommands:MaxCommands;uploadUs=waitUs=copyUs=0;allowIndexed=true;
  canonicalizedColors=0;uploadPreparedSet=false;emptyFieldTexture=nullptr;
 }
 size_t commandCount()const{return compact?published:recyclePublished?published+packedCommands.size():commands.size();}
 void append(const Command& c){
  if(commandCount()>=commandCapacity){valid=false;failure=Outcome::CommandCapacity;}
  else if(recyclePublished)packedCommands.push_back(pack(c));
  else commands.push_back(c);
 }
 void appendPacked(const PackedCommand& c,uint32_t texture=0){
  if(!recyclePublished || commandCount()>=commandCapacity){valid=false;failure=Outcome::CommandCapacity;}
  else {
   packedCommands.push_back(c);
   if(texture)rebindTexture(packedCommands.back(),texture);
  }
 }
 // Move a complete palette+indices or packed payload to its fresh
 // address on a panning map. The loader certifies the old bytes only
 // until the next decoded cache mutation. Otherwise encode normally.
 bool importMapTexture(const TextureUse& u,uint64_t revision,bool compareSource=false) {
  const auto& saved=preparedTextures;
  if(active || !u.pixels || !u.count || u.count>TextureBytes || (u.count&63) ||
     !saved.ready)return false;
  if(!saved.certified(u.pixels,u.count,revision)){
   // Kart keeps decoded copies to survive palette updates. Reuse a
   // single payload on a layout miss only when its bytes still match.
   if(!compareSource)return false;
   const auto old=saved.sources.find(u.pixels);
   if(old==saved.sources.end() || old->second.size()!=u.count ||
      ((!revision || revision!=saved.sourceRevision) &&
       std::memcmp(old->second.data(),u.pixels,u.count*4)))return false;
  }
  const auto addr=saved.bindings.find(u.pixels);
  const unsigned type=allowIndexed?1u:2u;
  if((type==2 && !packedTexturesEnabled) || addr==saved.bindings.end() ||
     (addr->second&3u)!=type || addr->second<Textures)return false;
  const size_t pos=(addr->second-Textures)>>2;
  const size_t words=type==1?256+u.count/4:u.count/2;
  if(pos>saved.staged.size() || words>saved.staged.size()-pos ||
     textures.size()+words>TextureBytes/4 || (textures.size()&15))return false;
  if(!textureOffsets.emplace(u.pixels,(Textures+uint32_t(textures.size()*4))|type).second)return false;
  textures.insert(textures.end(),saved.staged.begin()+pos,saved.staged.begin()+pos+words);
  return true;
 }
 // On a map layout miss the previous staging buffer is still immutable.
 // Reuse only complete, bit-exact RGB555A1 payloads. Allocate a fresh
 // binding in current draw order and keep the normal raw/alpha fallback.
 bool importPackedTexture(const TextureUse& u,uint64_t revision) {
  const auto& saved=preparedTextures;
  if(active || allowIndexed || !packedTexturesEnabled || !saved.ready ||
     !u.pixels || !u.count || (u.count&63) || u.count>TextureBytes ||
     textures.size()+u.count/2>TextureBytes/4)return false;
  const auto addr=saved.bindings.find(u.pixels);
  if(addr==saved.bindings.end() || (addr->second & 3u)!=2u || addr->second<Textures)return false;
  const size_t pos=(addr->second-Textures)>>2;
  if(pos>saved.staged.size() || u.count/2>saved.staged.size()-pos)return false;
  const auto source=saved.sources.find(u.pixels);
  if(source==saved.sources.end() || source->second.size()!=u.count ||
     ((!revision || revision!=saved.sourceRevision) &&
      std::memcmp(source->second.data(),u.pixels,4*u.count)))return false;
  if(!textureOffsets.emplace(u.pixels,(Textures+uint32_t(textures.size()*4))|2u).second)
   return false;
  textures.insert(textures.end(),saved.staged.begin()+pos,saved.staged.begin()+pos+u.count/2);
  return true;
 }
 // Retain map scenery across visibility changes within a single decoded
 // texture lifetime. Never use a saved pointer after a loader revision.
 bool reuseMapLayout(const std::vector<TextureUse>& uses,uint64_t revision,size_t budget) {
  auto& saved=preparedTextures;
  if(active || !revision || revision!=saved.sourceRevision || !saved.ready ||
     !packedTexturesEnabled || !allowIndexed || !saved.sources.empty() ||
     saved.certifiedSizes.empty() || saved.bindings.size()!=saved.certifiedSizes.size() ||
     saved.bindings.size()>128 || uses.empty() || saved.staged.empty() ||
     budget>TextureBytes || saved.staged.size()>budget/4 || (saved.staged.size()&15))
   return false;
  size_t words=saved.staged.size();
  std::vector<std::pair<const TextureUse*,std::vector<uint32_t>>> extra;
  // The map texture index supplies unique entries. Stage additions privately
  // so a format or capacity miss leaves the previous generation intact.
  for(const auto& u:uses){
   if(saved.certified(u.pixels,u.count,revision))continue;
   if(!u.pixels || !u.count || u.count>4096 || (u.count&63) ||
      saved.bindings.count(u.pixels) || saved.bindings.size()+extra.size()>=128 ||
      u.count/2>budget/4-words)return false;
   extra.emplace_back(&u,std::vector<uint32_t>{});
   if(!packTexture16(u.pixels,u.count,extra.back().second))return false;
   words+=u.count/2;
  }
  if(!extra.empty()){
   // No prior byte changes on an append. Preserve the exact prefix
   // length for this submission only. A rebuild changes generation again.
   mapParentGeneration=saved.generation;
   mapParentWords=saved.staged.size();
   ++saved.generation;
   for(const auto& a:extra){
    saved.bindings.emplace(a.first->pixels,(Textures+uint32_t(saved.staged.size()*4))|2u);
    saved.certifiedSizes.emplace(a.first->pixels,a.first->count);
    saved.staged.insert(saved.staged.end(),a.second.begin(),a.second.end());
   }
  }
  return true;
 }
 // Moving models can hide and reveal individual textures between frames.
 // Keep the complete layout while every source still belongs to this
 // loader revision. Grow it only with lossless packed texels and leave
 // the entire command reservation available. A new layout needs an upload.
 bool reuseModelTextures(const std::vector<TextureUse>& uses,uint64_t revision,size_t budget,
                         bool modelPalettes=false) {
  auto& saved=preparedTextures;
  if(active || !packedTexturesEnabled || !allowIndexed || !revision ||
     !saved.ready || revision!=saved.sourceRevision || !saved.certifiedSizes.empty() ||
     saved.bindings.size()!=saved.sources.size() || saved.bindings.empty() ||
     saved.bindings.size()>64 || saved.staged.empty() || (saved.staged.size()&15) ||
     budget>TextureBytes || saved.staged.size()>budget/4 || uses.empty())return false;
  // Existing palette payloads remain immutable at their original offsets.
  // Only extend with packed 16-bit data, as before.
  unsigned palettes=0;
  for(const auto& binding:saved.bindings)if(binding.second&1u){
   if(!modelPalettes || ++palettes>8 || (binding.second&63u)!=1u)return false;
   auto src=saved.sources.find(binding.first);
   if(src==saved.sources.end() || src->second.size()<8192)return false;
   const size_t offset=(binding.second&~1u)-Textures;
   if(offset>saved.staged.size()*4 || src->second.size()+1024>saved.staged.size()*4-offset)return false;
  }
  // TextureUse entries are distinct and collected before the draw begins.
  // Finish validation before modifying either the bindings or the payload.
  std::vector<std::pair<const TextureUse*,std::vector<uint32_t>>> additions;
  size_t words=saved.staged.size();
  for(const auto& u:uses) {
   const auto old=saved.sources.find(u.pixels);
   if(old!=saved.sources.end()) {
    if(old->second.size()!=u.count)return false;
    continue;
   }
   if(!u.pixels || !u.count || (u.count&63) || u.count/2>budget/4-words ||
      saved.bindings.size()+additions.size()>=64)return false;
   additions.emplace_back(&u,std::vector<uint32_t>{});
   if(!packTexture16(u.pixels,u.count,additions.back().second))return false;
   words+=u.count/2;
  }
  if(!additions.empty()) {
   ++saved.generation;
   for(const auto& add:additions) {
    const auto& u=*add.first;
    saved.bindings.emplace(u.pixels,(Textures+uint32_t(saved.staged.size()*4))|2u);
    saved.sources.emplace(u.pixels,std::vector<uint32_t>(u.pixels,u.pixels+u.count));
    saved.staged.insert(saved.staged.end(),add.second.begin(),add.second.end());
   }
  }
  return true;
 }
 enum class PaletteResult { Exact, TooManyColors, BadAlpha };
 // indices must hold count/4 zeroed words. Commit only a complete palette.
 static PaletteResult encodePalette(const uint32_t* pixels,size_t count,
                                    std::array<uint32_t,256>& palette,uint32_t* indices) {
   std::array<uint16_t,1024> slots{};
   unsigned colors=0;
   for(size_t i=0;i<count;i++){
    const uint32_t color=pixels[i];if((color>>24)>31)return PaletteResult::BadAlpha;
    unsigned slot=(color*2654435761u)>>22;
    while(slots[slot] && palette[slots[slot]-1]!=color)slot=(slot+1)&1023;
    if(!slots[slot]){
     if(colors==256)return PaletteResult::TooManyColors;
     palette[colors]=color;slots[slot]=++colors;
    }
    indices[i/4]|=uint32_t(slots[slot]-1)<<(8*(i%4));
   }
   return PaletteResult::Exact;
 }
 // Both encodings share the original 4 MiB eviction budget. A binary
 // entry is installed only after palette encoding failed on these bytes.
 void cacheMaterial(const uint32_t* pixels,size_t count,size_t aligned,bool binary){
    const size_t bytes=(count+textures.size()-aligned)*4;
    if(bytes<=IndexedCacheBytes){
     auto cached=indexedCache.find(pixels);
     if(cached!=indexedCache.end()){
      indexedCacheBytes-=(cached->second.source.size()+cached->second.encoded.size())*4;
      indexedCache.erase(cached);
     }
     while(!indexedCache.empty() && (indexedCacheBytes+bytes>IndexedCacheBytes || indexedCache.size()>=512)){
      auto oldest=std::min_element(indexedCache.begin(),indexedCache.end(),[](const auto& a,const auto& b){return a.second.used<b.second.used;});
      indexedCacheBytes-=(oldest->second.source.size()+oldest->second.encoded.size())*4;indexedCache.erase(oldest);
     }
     auto& entry=indexedCache[pixels];entry.binary=binary;entry.source.assign(pixels,pixels+count);
     entry.encoded.assign(textures.begin()+aligned,textures.end());entry.used=++indexedCacheSerial;
     indexedCacheBytes+=bytes;
    }
 }
 bool addTexture(const uint32_t* pixels,size_t count,bool camera=false){
  const auto reject=[&](Outcome why){failure=why;return false;};
  if(active)return reject(Outcome::TextureState);
  if(textureOffsets.count(pixels))return true;
  if(!pixels || !count || count>TextureBytes || (count&63))return reject(Outcome::TextureCapacity);
  // DS palette formats often contain at most 256 exact decoded RGBA values.
  // Store those without quantization: a 1 KiB palette followed by byte indices.
  // This keeps the fixed, non-overlapping DDR arena while admitting up to
  // nearly four times the decoded texture data. Every binding uses current
  // pixels; cached encodings require a full source-content comparison below.
  const bool paletteCandidate=allowIndexed && count>=2048 && count+1024<=TextureBytes;
  if(paletteCandidate){
   auto cached=indexedCache.find(pixels);
   // Pointer identity alone is insufficient: texture palettes animate and
   // decoded-cache storage can be recycled. Compare every current source byte
   // before reusing the lossless encoding; all DDR bindings are still fresh.
   if(cached!=indexedCache.end() && cached->second.source.size()==count &&
      (!cached->second.binary || (camera && packedTexturesEnabled)) &&
      !std::memcmp(cached->second.source.data(),pixels,count*4)){
    const auto& encoded=cached->second.encoded;
    const size_t aligned=(textures.size()+15)&~size_t(15);
    if(aligned+encoded.size()>TextureBytes/4)return reject(Outcome::TextureCapacity);
    textures.resize(aligned,0);
    textureOffsets[pixels]=(Textures+uint32_t(aligned*4))|(cached->second.binary?2u:1u);
    textures.insert(textures.end(),encoded.begin(),encoded.end());
    cached->second.used=++indexedCacheSerial;++indexedCacheHits;return true;
   }
   std::array<uint32_t,256> palette{};
   std::vector<uint32_t> indices(count/4,0);
   const auto result=encodePalette(pixels,count,palette,indices.data());
   if(result==PaletteResult::BadAlpha)return reject(Outcome::TextureAlpha);
   if(result==PaletteResult::Exact){
    const size_t aligned=(textures.size()+15)&~size_t(15);
    if(aligned+palette.size()+indices.size()>TextureBytes/4)return reject(Outcome::TextureCapacity);
    textures.resize(aligned,0);
    textureOffsets[pixels]=(Textures+uint32_t(aligned*4))|1u;
    textures.insert(textures.end(),palette.begin(),palette.end());
    textures.insert(textures.end(),indices.begin(),indices.end());
    cacheMaterial(pixels,count,aligned,false);
    return true;
   }
  }
  // The raw-fit path skips palette encoding, but exact binary texels can
  // still halve its traffic. Failed conversion leaves the raw path intact.
  if(packedTexturesEnabled) {
   std::vector<uint32_t> packed;
   if(packTexture16(pixels,count,packed)) {
    if(textures.size()+packed.size()>TextureBytes/4)return reject(Outcome::TextureCapacity);
    textureOffsets[pixels]=(Textures+uint32_t(textures.size()*4))|2u;
    const size_t start=textures.size();
    textures.insert(textures.end(),packed.begin(),packed.end());
    if(camera && paletteCandidate && count>=16384)cacheMaterial(pixels,count,start,true);
    return true;
   }
  }
  if(count>TextureBytes/4 || textures.size()+count>TextureBytes/4)return reject(Outcome::TextureCapacity);
  for(size_t i=0;i<count;i++)if((pixels[i]>>24)>31)return reject(Outcome::TextureAlpha);
  textureOffsets[pixels]=Textures+textures.size()*4;
  textures.insert(textures.end(),pixels,pixels+count);return true;
 }
 // Spread frequently used material data across the direct-mapped 16 KiB
 // texture cache. Physical pages share the same 32 cache columns. Palette
 // headers need storage, but fetch from a separate cache. Plan first so
 // fragmented or oversized sets always keep their original bindings.
 void spreadModelTextures(const std::vector<TextureUse>& uses,size_t budget){
  if(active || !valid || uses.size()<12 || uses.size()>64 ||
     uses.size()!=textureOffsets.size() || textures.size()<=8192 ||
     textures.size()>32768 || textures.size()*4>budget)return;
  struct Item {uint32_t* binding;uint32_t rows,words,width,dest;};
  Item items[64];
  unsigned count=0,total=0;
  for(const auto& u:uses){
   auto it=textureOffsets.find(u.pixels);
   if(it==textureOffsets.end() || !u.count || (u.count&63u) ||
      u.count>16384 || u.rows>0xffffu)return;
   const uint32_t old=it->second,fmt=old&3u;
   if(fmt==3 || old<Textures || (old&60u))return;
   const uint32_t words=fmt==1 ? 256+u.count/4 : fmt==2 ? u.count/2 : u.count;
   const size_t first=((old&~3u)-Textures)/4;
   if(words>4096 || first>textures.size() || words>textures.size()-first)return;
   const unsigned width=(words+127)/128;
   items[count++]={&it->second,uint32_t(u.rows ? u.rows : 1),words,width,0};
   total+=width;
  }
  const unsigned pages=(total+31)/32;
  if(pages>8)return;
  std::sort(items,items+count,[](const Item& a,const Item& b){
   return a.rows!=b.rows?a.rows>b.rows:*a.binding<*b.binding;
  });
  uint32_t used[8]{},heat[32]{};
  unsigned end=0;
  for(unsigned i=0;i<count;i++){
   auto& b=items[i];
   if(i && b.binding==items[i-1].binding)return;
   const unsigned skip=(*b.binding&1u)?2:0,w=b.width;
   const uint32_t mask=0xffffffffu>>(32-w);
   uint32_t cost=0,best=~0u;
   unsigned page=0,start=0;
   for(unsigned j=skip;j<w;j++)cost+=heat[j];
   for(unsigned x=0;;x++){
    if(cost<best){
     for(unsigned p=0;p<pages;p++)if(!(used[p]&(mask<<x))){
      best=cost;page=p;start=x;break;
     }
    }
    if(!best || x+w==32)break;
    cost=cost-heat[x+skip]+heat[x+w];
   }
   if(best==~0u)return;
   used[page]|=mask<<start;
   for(unsigned j=start+skip;j<start+w;j++)heat[j]+=b.rows;
   b.dest=(page*32+start)*128;
   end=std::max(end,b.dest+b.words);
  }
  if(end*4>budget || segmentedCapacity(Textures+end*4) <
     segmentedCapacity(Textures+uint32_t(textures.size()*4)))return;
  std::vector<uint32_t> packed(end,0);
  for(unsigned i=0;i<count;i++){
   const auto& b=items[i];
   const uint32_t old=*b.binding;
   std::memcpy(packed.data()+b.dest,textures.data()+((old&~3u)-Textures)/4,b.words*4);
  }
  for(unsigned i=0;i<count;i++){
   const auto& b=items[i];
   *b.binding=(Textures+b.dest*4)|(*b.binding&3u);
  }
  textures.swap(packed);
 }
 // Spend spare texture space on the bindings used by the most scanlines per
 // extra byte. Raw bindings avoid the single FPGA palette cache's reloads.
 // Rebuild before starting the producer; cached spans subsequently rebind to
 // these fresh addresses and formats. The dedicated command arena preserves
 // full descriptor capacity when textures exceed the WC command threshold.
 void preferRawTextures(const std::vector<TextureUse>& uses,size_t budget=TextureBytes,
                        bool modelPalettes=false){
  if(active || !valid || budget>TextureBytes || textures.size()*4>budget)return;
  struct Binding {TextureUse use;uint32_t old;bool raw;size_t extra;std::vector<uint32_t> binary;};
  std::vector<Binding> bindings;bindings.reserve(uses.size());
  for(const auto& u:uses){
   auto it=textureOffsets.find(u.pixels);
   if(it==textureOffsets.end() || !u.count || (u.count&63))return;
   const bool indexed=it->second&1u;
   Binding b{u,it->second,!indexed,indexed?u.count*3-1024:0,{}};
   if(indexed && packedTexturesEnabled && packTexture16(u.pixels,u.count,b.binary))
    b.extra=u.count-1024;
   bindings.push_back(std::move(b));
  }
  if(bindings.size()!=textureOffsets.size())return;
  std::sort(bindings.begin(),bindings.end(),[](const Binding& a,const Binding& b){
   if(a.raw!=b.raw)return !a.raw;
   const auto left=a.use.rows*b.extra,right=b.use.rows*a.extra;
   return left!=right?left>right:a.old<b.old;
  });
  size_t bytes=textures.size()*4;bool changed=false;
  // The original Unova games repeatedly sample small outdoor materials.
  // Keep their lossless byte indices if the whole eligible set fits the
  // eight palette banks. Larger sets keep the usual promotion policy.
  const size_t paletteFloor = modelPalettes && unovaIndexedTextures &&
      std::count_if(bindings.begin(), bindings.end(),
          [](const Binding& b){return !b.raw;}) <= 8 ? 2048u : 8192u;
  const bool retainLarge=modelPalettes && std::count_if(bindings.begin(),bindings.end(),
    [paletteFloor](const Binding& b){return !b.raw && b.use.count>=paletteFloor;})<=8;
  for(auto& b:bindings)if(!b.raw && !(retainLarge && b.use.count>=paletteFloor) &&
                          b.extra<=budget-bytes){b.raw=true;bytes+=b.extra;changed=true;}
  // A 1024-texel material fits a palette and all its byte indices in
  // the same 2 KiB occupied by RGB555. Use leftover banks for the most
  // frequently drawn materials without moving any other binding.
  if(!changed && paletteFloor==2048u){
   unsigned available=8;
   for(const auto& b:bindings)if(!b.raw)--available;
   if(!available){spreadModelTextures(uses,budget);return;}
   bindings.erase(std::remove_if(bindings.begin(),bindings.end(),[](const Binding& b){
    return !b.raw || b.use.count!=1024 || !b.use.rows || (b.old&60u);
   }),bindings.end());
   std::sort(bindings.begin(),bindings.end(),[](const Binding& a,const Binding& b){
    return a.use.rows!=b.use.rows?a.use.rows>b.use.rows:a.old<b.old;
   });
   for(const auto& b:bindings){
    const size_t word=((b.old&~3u)-Textures)/4;
    if(word>textures.size() || textures.size()-word<512)continue;
    std::array<uint32_t,256> palette{},indices{};
    if(encodePalette(b.use.pixels,1024,palette,indices.data())!=PaletteResult::Exact)continue;
    std::copy(palette.begin(),palette.end(),textures.begin()+word);
    std::copy(indices.begin(),indices.end(),textures.begin()+word+256);
    textureOffsets[b.use.pixels]=(b.old&~3u)|1u;
    if(!--available)break;
   }
   spreadModelTextures(uses,budget);
   return;
  }
  if(!changed)return;
  std::sort(bindings.begin(),bindings.end(),[](const Binding& a,const Binding& b){return a.old<b.old;});
  std::vector<uint32_t> packed;packed.reserve(bytes/4);
  for(const auto& b:bindings){
   const bool binary=(b.old&2u) || (b.raw && !b.binary.empty());
   textureOffsets[b.use.pixels]=(Textures+uint32_t(packed.size()*4))|(binary?2u:!b.raw);
   if(binary && !b.binary.empty())packed.insert(packed.end(),b.binary.begin(),b.binary.end());
   else if(binary) {
    const auto first=textures.begin()+((b.old&~3u)-Textures)/4;
    packed.insert(packed.end(),first,first+b.use.count/2);
   }
   else if(b.raw)packed.insert(packed.end(),b.use.pixels,b.use.pixels+b.use.count);
   else {
    const auto first=textures.begin()+((b.old&~1u)-Textures)/4;
    packed.insert(packed.end(),first,first+256+b.use.count/4);
   }
  }
  textures.swap(packed);
 }
 // Keep the canonical staging buffer linear. Only the copy to the
 // write-combined texture aperture changes. Compare the complete plan
 // before reusing an already resident generation.
 struct TileBlock {
  unsigned offset,stride,rows,bytes;
  bool operator==(const TileBlock& b)const{
   return offset==b.offset && stride==b.stride && rows==b.rows && bytes==b.bytes;
  }
 };
 std::vector<TileBlock> residentTiles,pendingTiles;
 uint64_t subsetHits=0;
 bool kartSubset(const std::vector<TextureUse>& uses,uint64_t rev,size_t limit) const {
  const auto& saved=preparedTextures;
  if(!rev || rev!=saved.sourceRevision || !saved.ready || !residentValid ||
     residentPreparedGeneration!=saved.generation || !saved.generation ||
     saved.sources.size()!=saved.bindings.size() || saved.staged.empty() ||
     saved.staged.size()>limit/4 || uses.empty() || uses.size()>=saved.sources.size() ||
     saved.sources.size()>512 || residentTiles.size()!=saved.sources.size())return false;
  for(const auto& u:uses){
   auto it=saved.sources.find(u.pixels);
   if(it==saved.sources.end() || it->second.size()!=u.count)return false;
  }
  return true;
 }
 bool tilesCovered() const {
  size_t i=0;
  for(const auto& tile:pendingTiles){
   while(i<residentTiles.size() && residentTiles[i].offset<tile.offset)++i;
   if(i==residentTiles.size() || !(residentTiles[i++]==tile))return false;
  }
  return !pendingTiles.empty();
 }
 bool planTiles(const std::vector<TextureUse>& uses){
  pendingTiles.clear();
  if(uses.empty() || uses.size()>512)return false;
  const size_t limit=textures.size()*4;
  for(const auto& u:uses){
   unsigned w=u.width;
   if(w<8 || w>1024 || (w&(w-1)) || !u.count || u.count>TextureBytes || u.count%w)return false;
   unsigned h=unsigned(u.count/w);
   if(h<8 || h>1024 || (h&(h-1)))return false;
   auto it=textureOffsets.find(u.pixels);
   if(it==textureOffsets.end() || it->second<Textures)return false;
   const unsigned flags=it->second&63u;
   if(flags>2)return false;
   unsigned offset=(it->second&~63u)-Textures;
   unsigned bytes=flags==1?1:flags==2?2:4;
   if(flags==1)offset+=1024;
   if(offset>limit || u.count*bytes>limit-offset)return false;
   pendingTiles.push_back({offset,w*bytes,h,w<16?0u:bytes});
  }
  std::sort(pendingTiles.begin(),pendingTiles.end(),[](auto a,auto b){return a.offset<b.offset;});
  unsigned end=0;
  for(const auto& b:pendingTiles){
   if(b.offset<end)return false;
   end=b.offset+b.stride*b.rows;
  }
  return true;
 }
 void copyTiles(volatile uint32_t* target)const{
  auto out=reinterpret_cast<unsigned char*>(const_cast<uint32_t*>(target));
  auto src=reinterpret_cast<const unsigned char*>(textures.data());
  unsigned end=0;
  for(const auto& b:pendingTiles){
   if(!b.bytes)continue;
   unsigned j=b.offset;
   if(end<j)std::memcpy(out+end,src+end,j-end);
   if(b.bytes==1)copyKartTileRows<16>(out+j,src+j,b.stride,b.rows);
   else if(b.bytes==2)copyKartTileRows<32>(out+j,src+j,b.stride,b.rows);
   else copyKartTileRows<64>(out+j,src+j,b.stride,b.rows);
   end=j+b.stride*b.rows;
  }
  if(end<textures.size()*4)std::memcpy(out+end,src+end,textures.size()*4-end);
 }
 bool start(const std::vector<uint32_t>* compactWords=nullptr,bool fieldHash=false,bool denseMap=false,const std::vector<TextureUse>* tileUses=nullptr){
  if(active)return compactWords?false:true;
  if(!valid || !available() || textures.size()>TextureBytes/4)return false;
  if(compactWords && (!compactAvailable() || compactWords->size()<16 ||
     compactWords->size()>0x7f000/4 || (compactWords->size()&15) ||
     (*compactWords)[0]!=0x31305443 || (*compactWords)[7]<384 ||
     (*compactWords)[7]>MaxSegmentedCommands))return false;
  compact=compactWords!=nullptr;
  // Reserve full descriptor capacity before starting. Texture-heavy frames
  // keep the Device arena rather than regressing F3D3's admission capacity.
  const bool useWC=writeCombined && textures.size()*4<=TextureBytes-MaxCommands*64;
  // F3DB retains the ordinary command limit. Override F3DA only on the
  // selected small view, with positive firmware negotiation. Both mode
  // bits remain fixed for the entire job, including streamed publication.
  const bool useFieldHash=fieldHash && !compact && useWC && segmentedAvailable() &&
      hashedCapability(control[(Mailbox-0x3fc00000+24)/4]);
  segmented=!compact && !useFieldHash && segmentedAvailable(denseMap);
  hashed=useFieldHash || (!compact && !segmented && hashingAvailable());
  commandBase=compact?(writeCombined?PaddedCommands:Commands):
      (segmented || useWC)?((Textures+uint32_t(textures.size()*4)+63)&~63u):
      writeCombined && fastCommandsEnabled?PaddedCommands:Commands;
  commandCapacity=compact?MaxSegmentedCommands:segmented?segmentedCapacity(commandBase):useWC?std::min<size_t>(MaxCommands,(0x3fe00000u-commandBase)/64):MaxCommands;
  if(commandCapacity<384 || commands.size()>commandCapacity){valid=false;return false;}
  started=std::chrono::steady_clock::now();deadline=started+std::chrono::milliseconds(deadlineMs);
  frameSession=control[2];mailbox=control+(Mailbox-0x3fc00000)/4;
  sequence=mailbox[1]+1;if(!sequence)sequence=1;
  uploadUs=waitUs=copyUs=0;published=0;transportError=false;
  const bool exactPrepared=uploadPreparedSet && preparedTextures.ready && preparedTextures.generation!=0;
  const bool tiled=tileUses && exactPrepared && segmented && writeCombined &&
   !textureResidencyEnabled && !mapParentGeneration &&
   mailbox[6]==TiledMagic && planTiles(*tileUses);
  if(!tiled)pendingTiles.clear();
  const bool continuous=(exactPrepared || textureResidencyEnabled) && residentValid && residentSession==frameSession &&
   residentBinding==bindingSerial && residentWriter==textureWriterSerial &&
   mailbox[1]==residentSequence && mailbox[4]==residentSequence && mailbox[5]==0;
  // Only inherit extra tiled ranges from an uninterrupted, identical image.
  if(continuous && tiled && residentPreparedGeneration==preparedTextures.generation &&
     pendingTiles.size()<residentTiles.size() && tilesCovered()){
   pendingTiles=residentTiles;
   ++subsetHits;
  }
  const bool owned=continuous && residentTiles==pendingTiles;
  residentValid=false;residentWriter=++textureWriterSerial;residentBinding=bindingSerial;
  auto textureTarget=publication+(Textures-0x3fd00000)/4;
  // The prepared generation changes on every rebuild, including a failed rebuild.
  // Only a successful submission in the same unbroken writer chain can establish residency.
  if(exactPrepared && owned && residentPreparedGeneration==preparedTextures.generation){
   textureUploadedBytes=0;
  }else if(tiled){
   copyTiles(textureTarget);textureUploadedBytes=textures.size()*4;
  }else if(exactPrepared && owned && writeCombined && mapParentGeneration &&
           residentPreparedGeneration==mapParentGeneration &&
           preparedTextures.generation==mapParentGeneration+1 &&
           mapParentWords && !(mapParentWords&15) && mapParentWords<textures.size()){
   // Earlier commands may have occupied the entire extension. Replace
   // that range before publishing the next job, preserving its prefix.
   textureUploadedBytes=(textures.size()-mapParentWords)*sizeof(uint32_t);
   std::memcpy(const_cast<uint32_t*>(textureTarget)+mapParentWords,
               textures.data()+mapParentWords,textureUploadedBytes);
  }else if(textureResidencyEnabled && !exactPrepared){
   textureUploadedBytes=residentTextures.upload(textures,owned && residentPreparedGeneration==0,[&](size_t offset,const uint32_t* source,size_t count){
    if(writeCombined)std::memcpy(const_cast<uint32_t*>(textureTarget)+offset,source,count*4);
    else for(size_t i=0;i<count;i++)textureTarget[offset+i]=source[i];
   });
  }else{uploadTextures(textureTarget,textures);textureUploadedBytes=textures.size()*4;}
  residentTiles.swap(pendingTiles);
  ++residencyFrames;residencyRequested+=textures.size()*4;residencyUploaded+=textureUploadedBytes;
  // The fixed mailbox gap has the same Device mapping as control. Preserve
  // both parity rows across hardware/software transitions, including timeout.
  for(unsigned i=0;i<128;i++){
   uint32_t value=0;
   if(stencil)for(unsigned j=0;j<4;j++)value|=uint32_t(stencil[4*i+j]&3u)<<(8*j);
   control[(StencilInput-0x3fc00000)/4+i]=value;
  }
  if(compact){
   // Entire arena is immutable before the sequence is published. Padding
   // pages are discontinuous; never copy across their visible-plane gaps.
   for(size_t offset=0;offset<compactWords->size();){
    const uint32_t address=commandAddress(commandBase,offset/16);
    const size_t count=std::min(compactWords->size()-offset,
      commandBase==PaddedCommands?size_t((0x10000-(address&0xffff))/4):compactWords->size());
    auto target=commandBase==Commands?control+(address-0x3fc00000)/4:publication+(address-Output)/4;
    if(writeCombined && commandBase==PaddedCommands)
     std::memcpy(const_cast<uint32_t*>(target),compactWords->data()+offset,count*4);
    else for(size_t i=0;i<count;i++)target[i]=(*compactWords)[offset+i];
    offset+=count;
   }
   published=(*compactWords)[7];mailbox[14]=compactWords->size()*4;
  }
  mailbox[15]=commandBase;mailbox[2]=compact?(0x80000000u|uint32_t(published)):0;
  mailbox[3]=frameSession;mailbox[0]=compact?CompactMagic:tiled?TiledMagic:segmented?SegmentedMagic:hashed?HashedMagic:Magic;
  barrier();mailbox[1]=sequence;barrier();active=true;
  uploadUs=std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-started).count();
  return true;
 }
 // Native fixture generation keeps batch behavior; live WC rendering starts
 // only after feature/texture admission and before scanline command emission.
 void startStream(bool fieldHash=false,bool denseMap=false,const std::vector<TextureUse>* tileUses=nullptr){
  if(writeCombined && streaming && start(nullptr,fieldHash,denseMap,tileUses)){
   recyclePublished=true;
   for(const auto& c:commands)packedCommands.push_back(pack(c));
   commands.clear();
  }
 }
 bool ownershipHealthy(){
  if(control[2]==frameSession && control[0]==0x31443348 && std::chrono::steady_clock::now()<=deadline)return true;
  poisonedSession=frameSession;transportError=true;active=false;++failedFrames;return false;
 }
 // The strip's final depth bounds can also hide an earlier command.
 // Compare strictly at every pixel. A span cannot hide itself, since its
 // own far endpoint is at least as deep as its near endpoint.
 static inline bool behindSolid(const PackedCommand& p,const uint8_t* depth){
  if((p[0]&7u)!=2u || (p[1]&((35u<<3)|(1u<<19)))!=(WBuffer<<3))return false;
  const unsigned x=(p[0]>>3)&255u;
  unsigned end=(p[0]>>11)&255u;
  if(!end)end=256;
  const unsigned z=std::min((p[2]>>6)&255u,((p[2]>>30)|(p[3]<<2))&255u);
  if(x>=end || depth[x]>=z)return false;
  for(unsigned i=x+1;i<end;i++)if(depth[i]>=z)return false;
  return true;
 }
 // A complete independent strip has already passed the capacity check.
 // Use the same WC destinations as publish(), with one immutable prefix
 // for the entire strip. No descriptor is visible until the final fence.
 void publishMapRows(std::vector<PackedCommand>* rows, unsigned rowCount){
  if(compact)return;
  if(!active || !ownershipHealthy())return;
  if(mailbox[4]==sequence){transportError=true;return;}
  const auto t=std::chrono::steady_clock::now();
  const auto target=[&](size_t index){
   const uint32_t address=segmented?segmentedCommandAddress(commandBase,index):commandAddress(commandBase,index);
   return commandBase==Commands?control+(address-0x3fc00000)/4:publication+(address-0x3fd00000)/4;
  };
  for(unsigned r=0;r<rowCount;++r){
   auto& row=rows[r];
   if(segmented){
    size_t copied=0;
    while(copied<row.size()){
     const size_t index=published+copied;
     const size_t remaining=row.size()-copied;
     const size_t count=index<MaxCommands ?
        std::min(remaining, size_t(1024)-((index+64)&1023)) : remaining;
     std::memcpy(const_cast<uint32_t*>(target(index)),row.data()+copied,
                 count*sizeof(PackedCommand));
     copied+=count;
    }
   }else if(!row.empty()){
    std::memcpy(const_cast<uint32_t*>(target(published)),row.data(),row.size()*sizeof(PackedCommand));
   }
   published+=row.size();
   row.clear();
  }
  // The consumer may read only this committed immutable prefix.
  barrier();mailbox[2]=uint32_t(published);barrier();
  uploadUs+=std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-t).count();
 }
 void publish(bool mapRow=false,const uint8_t* depth=nullptr){
  if(compact)return;
  if(!active || !ownershipHealthy())return;
  if(mailbox[4]==sequence){transportError=true;return;}
  const auto t=std::chrono::steady_clock::now();
  const auto target=[&](size_t index){
   const uint32_t address=segmented?segmentedCommandAddress(commandBase,index):commandAddress(commandBase,index);
   return commandBase==Commands?control+(address-0x3fc00000)/4:publication+(address-0x3fd00000)/4;
  };
  if(recyclePublished){
   // Published descriptors already have immutable FPGA-owned storage. Reuse
   // the small CPU row buffer instead of carrying a 1 MiB logical command
   // history through the shared Cortex-A9 cache on every frame.
   // NSMB map descriptors follow the staged textures in a single WC
   // extent. Transfer the finished row in one copy, then publish the
   // same immutable prefix. Keep device mappings on the per-descriptor
   // path. The segmented Kart case below splits at each address jump.
   if(depth){
    // Skip covered commands while copying to the existing contiguous
    // stream. Keep the CPU list intact until the full row is checked.
    size_t count=0;
    for(const auto& p:packedCommands)if(!behindSolid(p,depth)){
     uploadPackedCommand(target(published+count),p,writeCombined && commandBase!=Commands);
     ++count;
    }
    published+=count;
   }else if((kartTextureBanks || mapRow) && segmented && writeCombined &&
            published<=commandCapacity && packedCommands.size()<=commandCapacity-published &&
            commandCapacity<=segmentedCapacity(commandBase)){
    // One row can span multiple display planes. Each plane has 64 KiB
    // of padding, with 4 KiB reserved in the first one. After the last
    // plane the remaining commands form one run behind the textures.
    // Publish only once, after every piece of the row has been copied.
    static_assert(sizeof(PackedCommand)==64);
    size_t copied=0;
    while(copied<packedCommands.size()){
     const size_t index=published+copied;
     const size_t remaining=packedCommands.size()-copied;
     const size_t count=index<MaxCommands ?
        std::min(remaining, size_t(1024)-((index+64)&1023)) : remaining;
     std::memcpy(const_cast<uint32_t*>(target(index)),packedCommands.data()+copied,
                 count*sizeof(PackedCommand));
     copied+=count;
    }
   }else if(mapRow && writeCombined && !segmented && commandBase>=Textures &&
      commandBase<0x3fe00000u && !packedCommands.empty() &&
      published<=commandCapacity && packedCommands.size()<=commandCapacity-published &&
      commandCapacity<=(0x3fe00000u-commandBase)/64){
    static_assert(sizeof(PackedCommand)==64);
    std::memcpy(const_cast<uint32_t*>(target(published)),packedCommands.data(),
                packedCommands.size()*sizeof(PackedCommand));
   }else{
    for(size_t i=0;i<packedCommands.size();i++)uploadPackedCommand(target(published+i),packedCommands[i],writeCombined && commandBase!=Commands);
   }
   if(!depth)published+=packedCommands.size();
   packedCommands.clear();
  }else{
   for(;published<commands.size();published++)uploadCommand(target(published),commands[published],writeCombined && commandBase!=Commands);
  }
  // The consumer may read only this committed immutable prefix.
  barrier();mailbox[2]=uint32_t(published);barrier();
  uploadUs+=std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-t).count();
 }
 // Each job must close 192 lines. Empty lines are never copied out.
 // Preserve command order and all geometry on the lines owned by the job.
 void emptyRows(unsigned first,unsigned end){
  for(unsigned y=first;y<end && valid;++y){
   append(clear(y,0,0xffffff,false,0,9));
   append(flush(y,0,0));
  }
 }
 // Edge marking reads one neighbor above and below. In that mode the
 // first job already has the extra row and the caller replays two rows.
 // If there are shadows, seed the second job from the first one's
 // final stencil. The two replayed neighbor rows must be independent
 // of their incoming stencil or explicitly clear it before first use.
 bool nextBand(unsigned cut, const Command* edgeSettings=nullptr,
               const std::array<Command,3>* fogAndToon=nullptr){
  const bool neighbors=edgeSettings!=nullptr;
  if(!cut || cut>=192 || prefixRows || !active || !valid || transportError ||
     !segmented || !recyclePublished || !packedCommands.empty() ||
     published+2*(192-cut)>commandCapacity){
   valid=false;failure=Outcome::CommandCapacity;return false;
  }
  const uint32_t session=frameSession;
  prefixPixels.resize(cut*256);
  emptyRows(cut+unsigned(neighbors),192);
  if(!submit(prefixPixels.data(),256,cut)){
   valid=false;return false;
  }
  // Only an acknowledged, successful submission releases the first
  // command area. Its pixels are private until the second job succeeds.
  if(!segmentedAvailable() || control[2]!=session){
   valid=false;transportError=true;return false;
  }
  prefixRows=cut;prefixCount=published;
  prefixUpload=uploadUs;prefixWait=waitUs;prefixCopy=copyUs;
  published=0;recyclePublished=false;
  if(edgeSettings) append(*edgeSettings);
  if(fogAndToon)for(const auto& setup:*fogAndToon)append(setup);
  // A failed second job must leave the original software stencil intact.
  // The acknowledged first job owns its output until the next start.
  uint8_t carry[512];
  auto* original=stencil;
  if(fogAndToon){
   auto src=publication+(StencilOutput-Output)/4;
   for(unsigned i=0;i<128;++i){
    const auto v=src[i];
    for(unsigned j=0;j<4;++j)carry[4*i+j]=(v>>(8*j))&3u;
   }
   stencil=carry;
  }
  startStream();
  stencil=original;
  if(!active || !segmented || frameSession!=session){
   valid=false;transportError=true;return false;
  }
  emptyRows(0,cut-unsigned(neighbors));
  publish();
  return valid && !transportError;
 }
 bool submit(uint32_t* destination,size_t stride,unsigned end=192,bool map=false){
  if(!active && (!valid || commands.empty() || !start()))return false;
  publish();
  if(!active)return false;
  // Always close and drain a started producer, including a late capacity or
  // span-admission failure. The partial output is never copied on failure.
  barrier();mailbox[2]=0x80000000u|uint32_t(published);barrier();
  return finishSubmission(destination,stride,end,map);
 }
 bool submitCompact(const std::vector<uint32_t>& words,uint32_t* destination,size_t stride){
  if(!start(&words))return false;
  return finishSubmission(destination,stride);
 }
 bool finishSubmission(uint32_t* destination,size_t stride,unsigned end=192,bool map=false){
  const auto waiting=std::chrono::steady_clock::now();
  while(mailbox[4]!=sequence){
   if(!ownershipHealthy())return false;
#ifdef FPGA3D_TEST_PROGRESS
   FPGA3D_TEST_PROGRESS();
#elif defined(NDS4MISTER_SEGMENTED_SNAPSHOT_TEST)
   if(segmentedTestProgress)segmentedTestProgress();
#else
   std::this_thread::sleep_for(std::chrono::microseconds(50));
#endif
  }
  barrier();active=false;
  if(control[2]!=frameSession){++failedFrames;return false;}
  if(!valid && !transportError)return false;
  if(transportError || mailbox[5]){++failedFrames;return false;}
  const auto rendered=std::chrono::steady_clock::now();
  for(unsigned y=0;y<prefixRows;++y)std::memcpy(destination+y*stride,prefixPixels.data()+y*256,1024);
  copyOutput(destination,stride,prefixRows,end,map);
  if(stencil && end==192){
   auto source=publication+(StencilOutput-Output)/4;
   for(unsigned i=0;i<128;i++){const uint32_t value=source[i];for(unsigned j=0;j<4;j++)stencil[4*i+j]=(value>>(8*j))&3u;}
  }
  const auto copied=std::chrono::steady_clock::now();
  waitUs=std::chrono::duration_cast<std::chrono::microseconds>(rendered-waiting).count();
  copyUs=std::chrono::duration_cast<std::chrono::microseconds>(copied-rendered).count();
  if(prefixRows){
   uploadUs+=prefixUpload;waitUs+=prefixWait;copyUs+=prefixCopy;
  }
  if(end==192)++completedFrames;
  residentSession=frameSession;residentSequence=sequence;
  residentPreparedGeneration=uploadPreparedSet && preparedTextures.ready ? preparedTextures.generation : 0;
  residentValid=textureResidencyEnabled || residentPreparedGeneration!=0;
  if(profileEnabled && residencyFrames%120==0)
   std::fprintf(stderr,"FPGA3D_RESIDENCY enabled=%u frames=%llu requested_bytes=%llu uploaded_bytes=%llu subset_frames=%llu\n",
    unsigned(textureResidencyEnabled),(unsigned long long)residencyFrames,
    (unsigned long long)residencyRequested,(unsigned long long)residencyUploaded,(unsigned long long)subsetHits);
  mailbox[8]=uploadUs;mailbox[9]=waitUs;mailbox[10]=copyUs;
  mailbox[11]=uint32_t(completedFrames);mailbox[12]=uint32_t(failedFrames);mailbox[13]=frameSession;
  barrier();mailbox[14]=sequence;
  if(end==192 && (completedFrames==1 || completedFrames%600==0))
   std::fprintf(stderr,"FPGA3D completed=%llu failures=%llu commands=%zu texture_bytes=%zu upload_us=%llu wait_us=%llu copy_us=%llu session=%u prepared_hits=%llu requested_bytes=%llu uploaded_bytes=%llu\n",
    (unsigned long long)completedFrames,(unsigned long long)failedFrames,commandCount(),textures.size()*4,
    (unsigned long long)uploadUs,(unsigned long long)waitUs,(unsigned long long)copyUs,
    frameSession,(unsigned long long)preparedHits,(unsigned long long)residencyRequested,(unsigned long long)residencyUploaded);
  return true;
 }
};

// A cache hit has already compared every decoded source byte. Lend its
// encoded textures and binding table to this synchronous submission.
class PreparedTextureBorrow {
public:
 explicit PreparedTextureBorrow(Frame* frame) : frame_(frame) {
  if(frame_) swapBuffers();
 }
 // On a newly prepared set the live frame already owns the right
 // buffers. Keep them through command emission and yield them on exit.
 void retainOnExit(Frame& frame) noexcept { frame_=&frame; }
 ~PreparedTextureBorrow() {
  if(frame_) swapBuffers();
 }
 PreparedTextureBorrow(const PreparedTextureBorrow&) = delete;
 PreparedTextureBorrow& operator=(const PreparedTextureBorrow&) = delete;

private:
 Frame* frame_;
 void swapBuffers() noexcept {
  frame_->textures.swap(frame_->preparedTextures.staged);
  frame_->textureOffsets.swap(frame_->preparedTextures.bindings);
 }
};
}
