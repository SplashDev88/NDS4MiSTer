// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "rectangle_tile.h"
#include <cstring>
#include <map>
namespace fpga3d {
// Offline producer for the F3DC prototype. Original commands remain the oracle;
// production must prepare certified tiles directly, without expanding each row.
struct CompactFrame {
 std::vector<uint32_t> words;
 unsigned tiles=0,tileRows=0,genericCommands=0;
 uint32_t allocate(size_t bytes,unsigned alignment=8){
  const auto start=(words.size()*4+alignment-1)&~size_t(alignment-1);
  if(start+bytes>0x7f000)throw std::invalid_argument("compact arena capacity");
  words.resize((start+bytes+3)/4);return start;
 }
 template<class T>void store(uint32_t offset,const T& value){
  if(offset+sizeof(value)>words.size()*4)throw std::invalid_argument("compact store bounds");
  std::memcpy(words.data()+offset/4,&value,sizeof(value));
 }
 uint32_t append(const Command& command){auto offset=allocate(64,64);store(offset,pack(command));return offset;}
 CompactFrame(const std::vector<Command>& commands,const std::vector<std::array<uint32_t,5>>& groups){
  if(commands.size()<384 || commands.size()>16383)throw std::invalid_argument("compact output count");
  std::map<unsigned,std::vector<std::array<uint32_t,5>>> polygons;
  for(const auto& g:groups){
   if(g[0]>=192 || g[1]>=768 || g[2]>g[3] || g[3]>commands.size())throw std::invalid_argument("compact group bounds");
   polygons[g[1]].push_back(g);
  }
  const unsigned count=polygons.empty()?0:polygons.rbegin()->first+1;
  allocate(64,64);const auto masks=allocate(18432,64),entries=allocate(count*8,64),lines=allocate(1536,64);
  size_t firstClear=0;while(firstClear<commands.size() && commands[firstClear][0]!=1)++firstClear;
  if(firstClear>4)throw std::invalid_argument("compact preamble size");
  const auto preamble=allocate(firstClear*64,64);
  std::vector<bool> owned(commands.size());
  for(unsigned i=0;i<firstClear;i++){store(preamble+64*i,pack(commands[i]));owned[i]=true;}
  for(size_t i=firstClear;i<commands.size();i++){
   const auto& c=commands[i];if(c[0]!=1 && c[0]!=3)continue;
   const auto y=c[0]==1?c[4]:c[1];if(y>=192)throw std::invalid_argument("compact line number");
   const auto at=lines/4+y*2+(c[0]==3);
   if(words[at])throw std::invalid_argument("duplicate compact line command");
   const auto ptr=append(c);words[at]=ptr;owned[i]=true;
  }
  for(unsigned i=0;i<384;i++)if(!words[lines/4+i])throw std::invalid_argument("missing line command");
  for(const auto& entry:polygons){
   const auto& list=entry.second;const auto first=list.front()[0],end=list.back()[0]+1;
   bool eligible=true;std::vector<Command> rows;
   for(unsigned i=0;i<list.size();i++){
    const auto& g=list[i];
    if(i && g[0]<=list[i-1][0])throw std::invalid_argument("unordered duplicate group");
    eligible&=g[4] && g[0]==first+i && g[3]==g[2]+1;
    if(eligible)rows.push_back(commands[g[2]]);
    words[masks/4+g[0]*24+g[1]/32]|=1u<<(g[1]%32);
    for(unsigned j=g[2];j<g[3];j++){
     if(owned[j])throw std::invalid_argument("overlapping command ownership");owned[j]=true;
    }
   }
   const auto tile=eligible?makeRectangleTile(rows,first):std::nullopt;
   uint32_t pointer;
   if(tile){pointer=allocate(32,32);store(pointer,*tile);pointer|=1;++tiles;tileRows+=rows.size();}
   else {
    pointer=allocate((end-first)*8,8);
    for(const auto& g:list){
     const auto begin=allocate((g[3]-g[2])*64,64);
     for(unsigned j=g[2];j<g[3];j++)store(begin+64*(j-g[2]),pack(commands[j]));
     words[pointer/4+2*(g[0]-first)]=begin;words[pointer/4+2*(g[0]-first)+1]=g[3]-g[2];
     genericCommands+=g[3]-g[2];
    }
   }
   words[entries/4+2*entry.first]=pointer;words[entries/4+2*entry.first+1]=first|(end<<8);
  }
  if(std::find(owned.begin(),owned.end(),false)!=owned.end())throw std::invalid_argument("unowned original command");
  allocate(0,64);
  const std::array<uint32_t,8> header={0x31305443,count,masks,entries,lines,preamble,uint32_t(firstClear),uint32_t(commands.size())};store(0,header);
 }
};
}
