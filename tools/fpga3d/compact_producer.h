// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "rectangle_tile.h"
#include <cstring>
namespace fpga3d {
// Direct producer for the immutable F3DC arena. Tiles are supplied once from
// prepared geometry; only generic polygons require per-row packed commands.
// Reuse this object between frames to retain its bounded vector allocation.
struct CompactProducer {
 std::vector<uint32_t> words;
 unsigned tiles=0,tileRows=0,genericCommands=0,expandedCommands=0;
 uint32_t masks=0,entries=0,lines=0;
 unsigned polygons=0;
 uint32_t allocate(size_t bytes,unsigned alignment=8){
  const auto start=(words.size()*4+alignment-1)&~size_t(alignment-1);
  if(bytes>0x7f000 || start>0x7f000-bytes)throw std::invalid_argument("compact arena capacity");
  words.resize((start+bytes+3)/4);return uint32_t(start);
 }
 template<class T>void store(uint32_t offset,const T& value){
  if(offset%4 || uint64_t(offset)+sizeof(value)>words.size()*4)throw std::invalid_argument("compact store bounds");
  std::memcpy(words.data()+offset/4,&value,sizeof(value));
 }
 void reset(unsigned count,const std::vector<Command>& preamble){
  if(count>768 || preamble.size()>4)throw std::invalid_argument("compact frame admission");
  words.clear();tiles=tileRows=genericCommands=0;expandedCommands=384+preamble.size();polygons=count;
  allocate(64,64);masks=allocate(18432,64);entries=allocate(count*8,64);lines=allocate(1536,64);
  const auto pre=allocate(preamble.size()*64,64);
  for(unsigned i=0;i<preamble.size();i++){
   const auto& c=preamble[i];if(c[0]!=4 && c[0]!=6 && c[0]!=7)throw std::invalid_argument("compact preamble opcode");
   store(pre+64*i,pack(c));
  }
  store(0,std::array<uint32_t,8>{0x31305443,count,masks,entries,lines,pre,uint32_t(preamble.size()),0});
 }
 void polygon(unsigned i,unsigned first,unsigned end,const RectangleTile* tile){
  if(i>=polygons || first>end || end>192)throw std::invalid_argument("compact polygon bounds");
  if(first==end)return;
  uint32_t pointer;
  if(tile){
   if(((tile->at(6)>>8)&255)!=first || ((tile->at(6)>>16)&511)!=end)
    throw std::invalid_argument("compact tile bounds");
   pointer=allocate(32,32);store(pointer,*tile);pointer|=1;++tiles;tileRows+=end-first;
   expandedCommands+=end-first;
  }else pointer=allocate((end-first)*8);
  words[entries/4+2*i]=pointer;words[entries/4+2*i+1]=first|(end<<8);
  for(unsigned y=first;y<end;y++)words[masks/4+y*24+i/32]|=1u<<(i%32);
 }
 uint32_t mask(unsigned y,unsigned word)const{return words[masks/4+y*24+word];}
 bool tiled(unsigned i)const{return words[entries/4+2*i]&1;}
 void row(unsigned i,unsigned y,const std::vector<Command>& commands){
  if(i>=polygons)throw std::invalid_argument("compact generic polygon bounds");
  const auto at=entries/4+2*i,pointer=words[at],range=words[at+1];
  const unsigned first=range&255,end=(range>>8)&511;
  if(y<first || y>=end || (pointer&1))throw std::invalid_argument("compact generic row bounds");
  const auto begin=allocate(commands.size()*64,64);
  for(unsigned j=0;j<commands.size();j++){
   const auto packed=pack(commands[j]);
   if(packed[15]>>31)throw std::invalid_argument("compact invalid command");
   store(begin+64*j,packed);
  }
  words[pointer/4+2*(y-first)]=begin;words[pointer/4+2*(y-first)+1]=commands.size();
  genericCommands+=commands.size();expandedCommands+=commands.size();
 }
 void packedRow(unsigned i,unsigned y,const std::vector<PackedCommand>& commands){
  if(i>=polygons)throw std::invalid_argument("compact generic polygon bounds");
  const auto at=entries/4+2*i,pointer=words[at],range=words[at+1];
  const unsigned first=range&255,end=(range>>8)&511;
  if(y<first || y>=end || (pointer&1))throw std::invalid_argument("compact generic row bounds");
  for(const auto& c:commands)if(c[15]>>31)throw std::invalid_argument("compact invalid packed command");
  const auto begin=allocate(commands.size()*64,64);
  if(!commands.empty())std::memcpy(words.data()+begin/4,commands.data(),commands.size()*64);
  words[pointer/4+2*(y-first)]=begin;words[pointer/4+2*(y-first)+1]=commands.size();
  genericCommands+=commands.size();expandedCommands+=commands.size();
 }
 void line(unsigned y,const Command& clearCommand,const Command& flushCommand){
  if(y>=192 || clearCommand[0]!=1 || clearCommand[4]!=y || flushCommand[0]!=3 || flushCommand[1]!=y)
   throw std::invalid_argument("compact line commands");
  const auto ptr=allocate(128,64);store(ptr,pack(clearCommand));store(ptr+64,pack(flushCommand));
  words[lines/4+y*2]=ptr;words[lines/4+y*2+1]=ptr+64;
 }
 void finish(){
  if(expandedCommands<384 || expandedCommands>16383)throw std::invalid_argument("compact output capacity");
  for(unsigned i=0;i<384;i++)if(!words[lines/4+i])throw std::invalid_argument("compact missing line");
  words[7]=expandedCommands;allocate(0,64);
 }
};
}
