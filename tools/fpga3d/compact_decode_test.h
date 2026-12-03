// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "rectangle_tile.h"
#include <cstring>
namespace fpga3d {
// Test-only independent walk of the F3DC wire representation. The producer
// does not call this decoder or generate expanded commands for certified tiles.
inline std::vector<PackedCommand> decodeCompactForTest(const std::vector<uint32_t>& w){
 const auto read=[&](uint32_t offset,size_t bytes)->const void*{
  if(offset%4 || uint64_t(offset)+bytes>w.size()*4)throw std::invalid_argument("test decoder bounds");
  return w.data()+offset/4;
 };
 if(w.size()<16 || w[0]!=0x31305443 || w[1]>768 || w[6]>4)throw std::invalid_argument("test decoder header");
 std::vector<PackedCommand> out;
 const auto append=[&](uint32_t offset){PackedCommand p;std::memcpy(p.data(),read(offset,64),64);out.push_back(p);};
 for(unsigned i=0;i<w[6];i++)append(w[5]+64*i);
 for(unsigned y=0;y<192;y++){
  std::array<uint32_t,2> line;std::memcpy(line.data(),read(w[4]+y*8,8),8);append(line[0]);
  for(unsigned i=0;i<w[1];i++){
   uint32_t mask;std::memcpy(&mask,read(w[2]+y*96+(i/32)*4,4),4);
   if(!(mask&(1u<<(i%32))))continue;
   std::array<uint32_t,2> e;std::memcpy(e.data(),read(w[3]+i*8,8),8);
   const unsigned first=e[1]&255,end=(e[1]>>8)&511;
   if(y<first || y>=end || end>192 || e[1]>>17)throw std::invalid_argument("test decoder entry");
   if(e[0]&1){RectangleTile d;std::memcpy(d.data(),read(e[0]&~1u,32),32);out.push_back(expandRectangleTile(d,y));}
   else{
    std::array<uint32_t,2> row;std::memcpy(row.data(),read(e[0]+8*(y-first),8),8);
    for(unsigned j=0;j<row[1];j++)append(row[0]+64*j);
   }
  }
  append(line[1]);
 }
 if(out.size()!=w[7])throw std::invalid_argument("test decoder command count");
 return out;
}
}
