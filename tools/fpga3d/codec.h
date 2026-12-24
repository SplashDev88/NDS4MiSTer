// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "abi.h"
namespace fpga3d {
struct PackedCommand : std::array<uint32_t,16> {
 // Normal value initialization still clears all words. An overwrite
 // slot is private until encode writes every word or the slot is removed.
 struct ForOverwrite {};
 PackedCommand() = default;
 explicit PackedCommand(ForOverwrite) noexcept {}
};
static_assert(sizeof(PackedCommand)==64 && std::is_trivially_copyable_v<PackedCommand>);
inline void rebindTexture(PackedCommand& p,uint32_t address){
 // Rebind both the immutable storage base and its lossless format flag.
 p[4]=(p[4]&~(0x1ffffu<<6))|((((address&~3u)-Textures)>>3)<<6);
 p[15]=(p[15]&~((1u<<17)|(1u<<29)))|((address&1u)<<17)|((address&2u)<<28);
}
template<unsigned Bit,unsigned Width> inline void put(PackedCommand& p,uint32_t x){
 static_assert(Width<=32 && Bit+Width<=512);
 if constexpr(Width<32)x&=(uint32_t(1)<<Width)-1;
 p[Bit/32]|=x<<(Bit%32);
 if constexpr(Bit%32+Width>32)p[Bit/32+1]|=x>>(32-Bit%32);
}
template<unsigned Bit,unsigned Width> inline uint32_t get(const PackedCommand& p){
 uint32_t x=p[Bit/32]>>(Bit%32);
 if constexpr(Bit%32+Width>32)x|=p[Bit/32+1]<<(32-Bit%32);
 if constexpr(Width<32)x&=(uint32_t(1)<<Width)-1;
 return x;
}
inline uint32_t signed24(uint32_t x){return uint32_t(int32_t(x<<8)>>8);}
inline uint32_t signed16(uint32_t x){return uint32_t(int32_t(x<<16)>>16);}
// Four words in a perspective command contain fields that are constant for
// this polygon. The remaining bits, including all coverage, are set per row.
// This state belongs to one renderer and is rebuilt after texture binding.
struct FieldWords {
 uint32_t flags, binding, attributes, blend;
 static FieldWords prepare(const Span& s, bool allowDepth=false) {
  const uint32_t addr=s.texture&~3u, fmt=s.texture&3u;
  const uint32_t attr=s.polyAttr|((s.flags&Back)?16u:0u);
  if ((s.flags&Linear) || (!(s.flags&WBuffer) && !allowDepth) || s.flags>63 || s.alphaRef>31 ||
      s.polyAlpha>31 || s.mode>4 || (attr&~0x3f008010u) ||
      s.shiftS<3 || s.shiftS>10 || s.shiftT<3 || s.shiftT>10 ||
      s.wrap>15 || addr<Textures || addr>=Textures+TextureBytes ||
      (addr&7) || fmt==3 || (fmt==1 && (addr&63))) return {};
  return {
   (s.flags<<3)|(s.alphaRef<<9)|(s.polyAlpha<<14)|(uint32_t(s.depthWrite)<<19),
   (((addr-Textures)>>3)<<6)|((s.shiftS-3)<<23)|((s.shiftT-3)<<26)|(s.wrap<<29),
   (s.wrap>>3)|((attr>>24)<<1)|((attr&16)<<3)|((attr>>7)&256),
   ((s.mode&3)<<15)|((s.mode&4)<<16)|((fmt&1)<<17)|((fmt&2)<<28)
  };
 }
 template<bool OpaqueStrip=false, bool ConvexUV=false>
 bool encode(PackedCommand& p, int first,int end,int x,int width,
       int wl,int wr,int zl,int zr, uint32_t yEdge, uint32_t lc,uint32_t rc,
       uint32_t le,uint32_t rb, int rl,int gl,int bl,int sl,int tl,
       int rr,int gr,int br,int sr,int tr) const {
  // The strip edge walker has already bounded the X interval to the
  // row and derived depths from convex combinations of 16-bit W values.
  if (wl==wr && !(wl&127)) return false;
  if (!OpaqueStrip && (!flags || first<0 || end>256 || first>=end ||
      width<1 || width>256 || first<x || int64_t(end)>int64_t(x)+width ||
      ((uint32_t(wl)|uint32_t(wr))>>16) || ((uint32_t(zl)|uint32_t(zr))>>24) ||
      (yEdge&~12u) || le>rb || rb>256)) return false;
  auto bias=[](int v){return uint32_t(v)+32768u;};
  if (((bias(rl)|bias(gl)|bias(bl)|bias(rr)|bias(gr)|bias(br)) |
       (ConvexUV ? 0u : bias(sl)|bias(tl)|bias(sr)|bias(tr)))>>16) return false;
  auto cov=[](uint32_t c){return (c&1023)|(((c>>12)&1023)<<10)|((c>>31)<<20);};
  auto pair=[](int l,int r){return uint16_t(l)|(uint32_t(r)<<16);};
  uint32_t dx=uint32_t(first-x),left=OpaqueStrip?0u:cov(lc),right=OpaqueStrip?0u:cov(rc);
  // Perspective spans in Z mode carry the initial depth, a signed
  // 24-bit step and two 13-bit remainders, exactly as in spanRegular.
  // Keep the lower endpoint as the origin for negative gradients.
  uint32_t fraction=0;
  if (!OpaqueStrip && !(flags & (WBuffer<<3))) {
   const bool rising=zl<zr;
   const uint64_t dz=uint64_t(std::abs(zr-zl)>>9)*depthReciprocals[width];
   const uint64_t initial=dz*(rising?dx:uint32_t(width)-dx);
   const uint64_t step=rising?dz:0-dz;
   const uint32_t slope=width==1?0:uint32_t(step>>13);
   if (signed24(slope)!=slope) return false;
   zl=std::min(zl,zr)+int(initial>>13);
   zr=int(slope&0xffffffu);
   fraction=(uint32_t(initial)&8191u)|((uint32_t(step)&8191u)<<13);
  }
  p[0]=2|(uint32_t(first)<<3)|((uint32_t(end)&255)<<11)|((uint32_t(width)&255)<<19)|(dx<<27);
  p[1]=(dx>>5)|flags|(yEdge<<18)|(uint32_t(zl)<<22);
  p[2]=(uint32_t(zl)>>10)|(uint32_t(zr)<<14);
  p[3]=(uint32_t(zr)>>18)|(uint32_t(wl)<<6)|(uint32_t(wr)<<22);
  p[4]=(uint32_t(wr)>>10)|binding;
  p[5]=attributes|(left<<9)|(right<<30);
  p[6]=(right>>2)|(le<<19)|(rb<<28);
  const uint32_t a=pair(rl,rr),b=pair(gl,gr),c=pair(bl,br),d=pair(sl,sr),e=pair(tl,tr);
  p[7]=(rb>>4)|(a<<5);
  p[8]=(a>>27)|(b<<5);
  p[9]=(b>>27)|(c<<5);
  p[10]=(c>>27)|(d<<5);
  p[11]=(d>>27)|(e<<5);
  p[12]=e>>27;
  p[13]=0;
  p[14]=fraction<<21;
  p[15]=blend|(fraction>>11);
  return true;
 }
};
inline bool prepareFieldWords=false;
inline bool kartTextureBanks=false;
inline bool spiritShadowStrips=false;
inline bool prepareDepthWords=false;
inline bool unovaTextureReuse=false;
inline bool white2Rows=false;

inline bool fieldSpanBytes=false;
inline PackedCommand packField(const Command& c){
 PackedCommand p{};
 unsigned first=c[1]&65535,end=c[1]>>16,width=c[3]&65535,dx=c[3]>>16;
 bool invalid=first>=end || end>256 || !width || width>256 || dx+end-first>width ||
  (c[2]&~0x1f3fu) || (c[27]&~0x3f008010u) || (c[31]&~0x7f3fu) || ((c[31]>>10)&7)>4 ||
  (c[30]&65535)>(c[30]>>16) || (c[30]>>16)>256;
 if(c[2]&Textured)invalid|=c[13]<Textures || c[13]>=Textures+TextureBytes || (c[13]&7) ||
  (c[14]&15)<3 || (c[14]&15)>10 || ((c[14]>>4)&15)<3 || ((c[14]>>4)&15)>10 || (c[14]&~0x3fffu) || (c[14]&0x3000u)==0x3000u ||
  ((c[14]&0x1000u) && (c[13]&63));
 const bool literal=c[31]&(1u<<13);
 invalid|=literal && (width!=1 || end!=first+1 || dx!=0 || !(c[2]&Linear));
 uint32_t a=literal?c[5]:(c[2]&WBuffer)?c[15]:c[5],b=literal?0:(c[2]&WBuffer)?c[26]:c[6];
 if(!(c[2]&WBuffer) && width==1)b=0;
 invalid|=(!literal && a>0xffffff) || ((c[2]&WBuffer)?b>0xffffff:signed24(b)!=b);
 put<0,3>(p,2);put<3,8>(p,first);put<11,8>(p,end);put<19,8>(p,width);put<27,8>(p,dx);
 put<35,6>(p,c[2]);put<41,5>(p,c[2]>>8);put<46,5>(p,c[31]);put<51,1>(p,c[31]>>5);put<52,2>(p,c[31]>>8);
 put<54,24>(p,a);put<78,24>(p,b);put<102,32>(p,c[4]);put<134,17>(p,(c[13]-Textures)>>3);
 put<151,3>(p,(c[14]&15)-3);put<154,3>(p,((c[14]>>4)&15)-3);put<157,4>(p,c[14]>>8);
 put<161,6>(p,c[27]>>24);put<167,1>(p,c[27]>>4);put<168,1>(p,c[27]>>15);
 auto cov=[](uint32_t v){return (v&1023)|(((v>>12)&1023)<<10)|((v>>31)<<20);};
 put<169,21>(p,cov(c[28]));put<190,21>(p,cov(c[29]));put<211,9>(p,c[30]);put<220,9>(p,c[30]>>16);
 // The five affine channels share the same width and signed-step rules.
 // Preserve every payload bit even if a bad channel marks this command invalid.
 uint32_t a0=c[8],a1=c[9],a2=c[10],a3=c[11],a4=c[12];
 if(c[2]&Linear){
  uint32_t s0=0,s1=0,s2=0,s3=0,s4=0;
  if(width!=1){
   s0=c[16];s1=c[17];s2=c[18];s3=c[19];s4=c[20];
   invalid|=((s0+32768u)|(s1+32768u)|(s2+32768u)|(s3+32768u)|(s4+32768u))>65535u;
  }
  a0=(a0&65535u)|(s0<<16);a1=(a1&65535u)|(s1<<16);
  a2=(a2&65535u)|(s2<<16);a3=(a3&65535u)|(s3<<16);a4=(a4&65535u)|(s4<<16);
 }
 p[7]|=a0<<5;
 p[8]=(a0>>27)|(a1<<5);
 p[9]=(a1>>27)|(a2<<5);
 p[10]=(a2>>27)|(a3<<5);
 p[11]=(a3>>27)|(a4<<5);
 p[12]=a4>>27;
 const uint32_t parts=c[21]|c[22]|c[23]|c[24]|c[25];
 invalid|=(parts&0xff00ff00u)!=0;
 if(parts){
  auto bytes=[](uint32_t v){return (v&255u)|((v>>8)&0xff00u);};
  const uint32_t lo=bytes(c[21])|(bytes(c[22])<<16);
  const uint32_t hi=bytes(c[23])|(bytes(c[24])<<16);
  p[12]|=lo<<5;
  p[13]=(lo>>27)|(hi<<5);
  p[14]=(hi>>27)|(bytes(c[25])<<5);
 }
 put<495,2>(p,c[31]>>10);put<498,1>(p,c[31]>>12);put<497,1>(p,c[14]>>12);
 put<499,1>(p,c[31]>>14);put<500,1>(p,literal);if(literal)put<501,8>(p,a>>24);
 put<509,1>(p,c[14]>>13);
 put<469,13>(p,c[7]);put<482,13>(p,c[7]>>16);put<511,1>(p,invalid);return p;
}
inline PackedCommand pack(const Command& c){
 if(fieldSpanBytes && c[0]==2)return packField(c);
 PackedCommand p{};
 if(c[0]!=2){
  unsigned n=(c[0]==1 || c[0]==6)?7:c[0]==3?3:c[0]==5?2:c[0]==4?13:c[0]==7?10:1;
  std::copy_n(c.begin(),n,p.begin());if(c[0]!=1 && c[0]!=3 && c[0]!=4 && c[0]!=5 && c[0]!=6 && c[0]!=7)p[15]=0x80000000;return p;
 }
 unsigned first=c[1]&65535,end=c[1]>>16,width=c[3]&65535,dx=c[3]>>16;
 bool invalid=first>=end || end>256 || !width || width>256 || dx+end-first>width ||
  (c[2]&~0x1f3fu) || (c[27]&~0x3f008010u) || (c[31]&~0x7f3fu) || ((c[31]>>10)&7)>4 ||
  (c[30]&65535)>(c[30]>>16) || (c[30]>>16)>256;
 if(c[2]&Textured)invalid|=c[13]<Textures || c[13]>=Textures+TextureBytes || (c[13]&7) ||
  (c[14]&15)<3 || (c[14]&15)>10 || ((c[14]>>4)&15)<3 || ((c[14]>>4)&15)>10 || (c[14]&~0x3fffu) || (c[14]&0x3000u)==0x3000u ||
  ((c[14]&0x1000u) && (c[13]&63));
 const bool literal=c[31]&(1u<<13);
 invalid|=literal && (width!=1 || end!=first+1 || dx!=0 || !(c[2]&Linear));
 uint32_t a=literal?c[5]:(c[2]&WBuffer)?c[15]:c[5],b=literal?0:(c[2]&WBuffer)?c[26]:c[6];
 if(!(c[2]&WBuffer) && width==1)b=0;
 invalid|=(!literal && a>0xffffff) || ((c[2]&WBuffer)?b>0xffffff:signed24(b)!=b);
 put<0,3>(p,2);put<3,8>(p,first);put<11,8>(p,end);put<19,8>(p,width);put<27,8>(p,dx);
 put<35,6>(p,c[2]);put<41,5>(p,c[2]>>8);put<46,5>(p,c[31]);put<51,1>(p,c[31]>>5);put<52,2>(p,c[31]>>8);
 put<54,24>(p,a);put<78,24>(p,b);put<102,32>(p,c[4]);put<134,17>(p,(c[13]-Textures)>>3);
 put<151,3>(p,(c[14]&15)-3);put<154,3>(p,((c[14]>>4)&15)-3);put<157,4>(p,c[14]>>8);
 put<161,6>(p,c[27]>>24);put<167,1>(p,c[27]>>4);put<168,1>(p,c[27]>>15);
 auto cov=[](uint32_t v){return (v&1023)|(((v>>12)&1023)<<10)|((v>>31)<<20);};
 put<169,21>(p,cov(c[28]));put<190,21>(p,cov(c[29]));put<211,9>(p,c[30]);put<220,9>(p,c[30]>>16);
 {uint32_t attr=c[8],step=width==1?0:c[16];
 if(c[2]&Linear){invalid|=signed16(step)!=step;attr=(attr&65535)|(step<<16);}
 put<229,32>(p,attr);
 invalid|=(c[21]&65535)>255 || (c[21]>>16)>255;
 put<389,8>(p,c[21]);put<397,8>(p,c[21]>>16);}
 {uint32_t attr=c[9],step=width==1?0:c[17];
 if(c[2]&Linear){invalid|=signed16(step)!=step;attr=(attr&65535)|(step<<16);}
 put<261,32>(p,attr);
 invalid|=(c[22]&65535)>255 || (c[22]>>16)>255;
 put<405,8>(p,c[22]);put<413,8>(p,c[22]>>16);}
 {uint32_t attr=c[10],step=width==1?0:c[18];
 if(c[2]&Linear){invalid|=signed16(step)!=step;attr=(attr&65535)|(step<<16);}
 put<293,32>(p,attr);
 invalid|=(c[23]&65535)>255 || (c[23]>>16)>255;
 put<421,8>(p,c[23]);put<429,8>(p,c[23]>>16);}
 {uint32_t attr=c[11],step=width==1?0:c[19];
 if(c[2]&Linear){invalid|=signed16(step)!=step;attr=(attr&65535)|(step<<16);}
 put<325,32>(p,attr);
 invalid|=(c[24]&65535)>255 || (c[24]>>16)>255;
 put<437,8>(p,c[24]);put<445,8>(p,c[24]>>16);}
 {uint32_t attr=c[12],step=width==1?0:c[20];
 if(c[2]&Linear){invalid|=signed16(step)!=step;attr=(attr&65535)|(step<<16);}
 put<357,32>(p,attr);
 invalid|=(c[25]&65535)>255 || (c[25]>>16)>255;
 put<453,8>(p,c[25]);put<461,8>(p,c[25]>>16);}
 put<495,2>(p,c[31]>>10);put<498,1>(p,c[31]>>12);put<497,1>(p,c[14]>>12);
 put<499,1>(p,c[31]>>14);put<500,1>(p,literal);if(literal)put<501,8>(p,a>>24);
 put<509,1>(p,c[14]>>13);
 put<469,13>(p,c[7]);put<482,13>(p,c[7]>>16);put<511,1>(p,invalid);return p;
}
inline Command unpack(const PackedCommand& p){
 Command c{};
 if((p[0]&7)!=2){std::copy(p.begin(),p.end(),c.begin());return c;}
 if(p[15]>>31){c[0]=99;return c;}
 c[0]=2;unsigned end=get<11,8>(p),width=get<19,8>(p);if(!end)end=256;if(!width)width=256;
 c[1]=get<3,8>(p)|(end<<16);c[2]=get<35,6>(p)|(get<41,5>(p)<<8);
 c[3]=width|(get<27,8>(p)<<16);c[4]=get<102,32>(p);
 c[5]=get<54,24>(p);c[6]=signed24(get<78,24>(p));c[15]=get<54,24>(p);c[26]=get<78,24>(p);
 if(get<500,1>(p))c[5]=c[15]=c[26]=c[5]|(get<501,8>(p)<<24);
 c[7]=get<469,13>(p)|(get<482,13>(p)<<16);
 c[13]=Textures+(get<134,17>(p)<<3);c[14]=(get<151,3>(p)+3)|((get<154,3>(p)+3)<<4)|(get<157,4>(p)<<8)|(get<497,1>(p)<<12)|(get<509,1>(p)<<13);
 c[27]=(get<161,6>(p)<<24)|(get<167,1>(p)<<4)|(get<168,1>(p)<<15);
 auto cov=[](uint32_t v){return (v&1023)|(((v>>10)&1023)<<12)|((v>>20)<<31);};
 c[28]=cov(get<169,21>(p));c[29]=cov(get<190,21>(p));
 c[30]=get<211,9>(p)|(get<220,9>(p)<<16);
 c[31]=get<46,5>(p)|(get<51,1>(p)<<5)|(get<52,2>(p)<<8)|(get<495,2>(p)<<10)|(get<498,1>(p)<<12)|(get<500,1>(p)<<13)|(get<499,1>(p)<<14);
 c[8]=get<229,32>(p);c[16]=signed16(c[8]>>16);
 if(c[2]&Linear)c[8]&=65535;
 c[21]=get<389,8>(p)|(get<397,8>(p)<<16);
 c[9]=get<261,32>(p);c[17]=signed16(c[9]>>16);
 if(c[2]&Linear)c[9]&=65535;
 c[22]=get<405,8>(p)|(get<413,8>(p)<<16);
 c[10]=get<293,32>(p);c[18]=signed16(c[10]>>16);
 if(c[2]&Linear)c[10]&=65535;
 c[23]=get<421,8>(p)|(get<429,8>(p)<<16);
 c[11]=get<325,32>(p);c[19]=signed16(c[11]>>16);
 if(c[2]&Linear)c[11]&=65535;
 c[24]=get<437,8>(p)|(get<445,8>(p)<<16);
 c[12]=get<357,32>(p);c[20]=signed16(c[12]>>16);
 if(c[2]&Linear)c[12]&=65535;
 c[25]=get<453,8>(p)|(get<461,8>(p)<<16);
return c;
}
}
