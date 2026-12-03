// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "codec.h"
#include <optional>
namespace fpga3d {
// M001 offline prototype, not a negotiated production memory ABI.
// 32 bytes per certified tile instead of a 64-byte command on every row.
using RectangleTile=std::array<uint32_t,8>;
inline PackedCommand expandRectangleTile(const RectangleTile& d,unsigned y) {
 const unsigned first=(d[6]>>8)&255,end=(d[6]>>16)&511;
 if(first>=end || end>192 || y<first || y>=end)throw std::invalid_argument("tile row bounds");
 const int t=int16_t(d[5]>>16)+(int(y)-int(first))*((d[6]&(1u<<26))?-16:16);
 if(t<-32768 || t>32767)throw std::invalid_argument("tile T overflow");
 Command c{};c[0]=2;c[1]=d[0];c[3]=d[1];c[2]=((d[2]>>24)&63)|(((d[7]>>18)&31)<<8);
 c[4]=d[3];c[5]=c[15]=c[26]=d[2]&0xffffff;
 c[13]=Textures+((d[4]&0x1ffff)<<3);
 c[14]=(((d[4]>>17)&7)+3)|((((d[4]>>20)&7)+3)<<4)|(((d[4]>>23)&3)<<12);
 c[8]=c[9]=c[10]=d[7]>>23;c[11]=d[5]&65535;c[12]=uint16_t(t);
 c[19]=(d[6]&(1u<<25))?uint32_t(-16):16;
 c[27]=((d[6]&63)<<24)|((d[6]&64)?16:0)|((d[6]&128)?0x8000:0);
 c[28]=c[29]=31;c[30]=(d[7]&511)|(((d[7]>>9)&511)<<16);
 c[31]=31|((y==first && (d[6]&(1u<<27)))?256:0)|((y+1==end && (d[6]&(1u<<28)))?512:0);
 return pack(c);
}
// Exact byte comparison is the offline admission oracle. A production caller
// must derive the same proof from SetupPolygon, not first emit every tile row.
inline std::optional<RectangleTile> makeRectangleTile(
 const std::vector<Command>& rows,unsigned first) {
 if(rows.empty() || first+rows.size()>192)return std::nullopt;
 const auto& c=rows.front();
 if(c[0]!=2 || !(c[2]&Linear) || !(c[2]&Textured) ||
    (c[19]!=16 && c[19]!=uint32_t(-16)) || c[8]!=c[9] || c[8]!=c[10] || c[8]>511 ||
    c[13]<Textures || (c[13]&7) || c[5]>0xffffff)return std::nullopt;
 const int delta=rows.size()>1?int(int16_t(rows[1][12]))-int(int16_t(c[12])):16;
 if(delta!=16 && delta!=-16)return std::nullopt;
 RectangleTile d{};
 d[0]=c[1];d[1]=c[3];d[2]=((c[2]&WBuffer)?c[15]:c[5])|((c[2]&63)<<24);d[3]=c[4];
 d[4]=((c[13]-Textures)>>3)|(((c[14]&15)-3)<<17)|((((c[14]>>4)&15)-3)<<20)|(((c[14]>>12)&3)<<23);
 d[5]=(c[11]&65535)|((c[12]&65535)<<16);
 d[6]=((c[27]>>24)&63)|((c[27]&16)?64:0)|((c[27]&0x8000)?128:0)|
   (first<<8)|(unsigned(first+rows.size())<<16)|((c[19]==uint32_t(-16))?1u<<25:0)|
   ((delta<0)?1u<<26:0)|((c[31]&256)?1u<<27:0)|((rows.back()[31]&512)?1u<<28:0);
 d[7]=(c[30]&511)|(((c[30]>>16)&511)<<9)|(((c[2]>>8)&31)<<18)|(c[8]<<23);
 for(unsigned y=0;y<rows.size();y++)if(expandRectangleTile(d,first+y)!=pack(rows[y]))return std::nullopt;
 return d;
}
}
