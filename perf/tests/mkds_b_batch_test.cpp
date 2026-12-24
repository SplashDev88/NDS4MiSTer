// SPDX-License-Identifier: GPL-3.0-or-later
#include "replay/MkdsBUpdateBatch.h"
#include "replay/GameQueryProfile.h"
#include <vector>
#include <fstream>
#include <iostream>
#include <cstring>
#include <stdexcept>
using nds4mister::replay::MkdsBUpdateBatch;
using R = nds4mister::h3d::frame_packet::Record;
void require(bool ok) { if (!ok) throw std::runtime_error("MKDS B batch assertion failed"); }
std::vector<R> batch(unsigned value) {
    std::vector<R> out;
    for (unsigned i = 0; i < 256; ++i) out.push_back({0xf0207,0x7000400+i*4,value+i});
    for (unsigned i = 0; i < 8; ++i) out.push_back({0xf0205,0x4001020+i*4,value+i});
    out.push_back({0xf0205,0x4001000,MkdsBUpdateBatch::RaceDisplay});
    out.push_back(out.back()); out.push_back({0xf0205,0x4001050,value});
    return out;
}
bool same(const std::vector<R>& a,const std::vector<R>& b) {
    return a.size()==b.size() && !std::memcmp(a.data(),b.data(),a.size()*sizeof(R));
}
int main(int argc,char** argv) try {
    using namespace nds4mister::replay;
    const GameQuerySelection usa {GameQueryProfile::Fast, {{{'A','M','C','E'}},0,0x04eee567},true};
    require(mkds_shadow_omission_profile(usa,"1"));
    for (const char* f : {static_cast<const char*>(nullptr),"","0","11","true"})
        require(!mkds_shadow_omission_profile(usa,f));
    for (unsigned bit=0;bit<32;++bit) {auto s=usa;s.identity.header_crc32^=1u<<bit;require(!mkds_shadow_omission_profile(s,"1"));}
    for (unsigned byte=0;byte<4;++byte) {auto s=usa;s.identity.code[byte]^=1;require(!mkds_shadow_omission_profile(s,"1"));}
    for (unsigned rev=1;rev<256;++rev) {auto s=usa;s.identity.revision=rev;require(!mkds_shadow_omission_profile(s,"1"));}
    auto unidentified=usa;unidentified.identified=false;require(!mkds_shadow_omission_profile(unidentified,"1"));
    for (const auto& cart : {GameQuerySelection{GameQueryProfile::Fast, {{{'A','2','D','E'}},0,0x04eee567},true},
                            GameQuerySelection{GameQueryProfile::Fast, {{{'A','C','V','E'}},0,0x04eee567},true}})
        require(!mkds_shadow_omission_profile(cart,"1"));
    std::cout<<"MKDS_SHADOW_PROFILE_PASS exact_USA_only=1 unknown_off=1 non_MKDS_off=1\n";
    require(mkds_b_batch_profile(usa,"1"));
    for (const char* f : {static_cast<const char*>(nullptr),"","0","11","true"}) require(!mkds_b_batch_profile(usa,f));
    for (unsigned bit=0;bit<32;++bit) {auto s=usa;s.identity.header_crc32^=1u<<bit;require(!mkds_b_batch_profile(s,"1"));}
    for (unsigned byte=0;byte<4;++byte) {auto s=usa;s.identity.code[byte]^=1;require(!mkds_b_batch_profile(s,"1"));}
    auto changed=usa;changed.identified=false;require(!mkds_b_batch_profile(changed,"1"));
    changed=usa;++changed.identity.revision;require(!mkds_b_batch_profile(changed,"1"));
    const GameQuerySelection regions[] = {
        {GameQueryProfile::Fast, {{{'A','M','C','P'}},0,0x28ceb5be},true},
        {GameQueryProfile::Fast, {{{'A','M','C','J'}},0,0xc30013a9},true},
        {GameQueryProfile::Fast, {{{'A','M','C','K'}},0,0x0ffc15f1},true},
    };
    for (const auto& region : regions) {
        require(!mkds_b_batch_profile(region,"1"));
        require(mkds_b_batch_profile(region,"1","1"));
        require(!mkds_approximate_factors_profile(region));
        for (const char* f : {static_cast<const char*>(nullptr),"","0","11","true"}) {
            require(!mkds_b_batch_profile(region,"1",f));
            require(!mkds_b_batch_profile(region,f,"1"));
        }
        for (unsigned bit=0;bit<32;++bit) {auto s=region;s.identity.header_crc32^=1u<<bit;require(!mkds_b_batch_profile(s,"1","1"));}
        for (unsigned byte=0;byte<4;++byte) {auto s=region;s.identity.code[byte]^=1;require(!mkds_b_batch_profile(s,"1","1"));}
        for (unsigned rev=1;rev<256;++rev) {auto s=region;s.identity.revision=rev;require(!mkds_b_batch_profile(s,"1","1"));}
        auto s=region;s.identified=false;require(!mkds_b_batch_profile(s,"1","1"));
    }
    const auto first=batch(1), second=batch(2000);
    for (unsigned split=0;split<=267;++split) {
        MkdsBUpdateBatch state;std::vector<R> output;
        auto apply=[&](const R&r){output.push_back(r);return true;};
        for (unsigned i=0;i<split;++i) require(state.write(first[i],true,190,apply));
        require(output.empty());require(state.blank(apply));
        require(split==267 || output.empty());
        for (unsigned i=split;i<267;++i) require(state.write(first[i],true,193,apply));
        require(same(first,output));require(state.completed==1 && state.committed==1 && !state.fallbacks);
    }
    {
        MkdsBUpdateBatch state;std::vector<R> output;auto apply=[&](const R&r){output.push_back(r);return true;};
        for (const auto& list : {first,second}) for (const auto&r:list) require(state.write(r,true,100,apply));
        require(output.empty());require(state.blank(apply));require(same(second,output));
        require(state.completed==2 && state.coalesced==1 && state.committed==1);
    }
    // Unexpected widths/order/mode changes preserve every original write.
    for (unsigned bad : {0u,1u,127u,255u,256u,264u,266u}) {
        auto altered=first;altered[bad].metadata=0x30107;
        MkdsBUpdateBatch state;std::vector<R> output;auto apply=[&](const R&r){output.push_back(r);return true;};
        for (const auto&r:altered) require(state.write(r,true,100,apply));
        require(state.flush(apply));require(same(altered,output));
    }
    {
        MkdsBUpdateBatch state;std::vector<R> output;auto apply=[&](const R&r){output.push_back(r);return true;};
        for (unsigned i=0;i<127;++i) require(state.write(first[i],true,100,apply));
        require(state.blank(apply));require(output.empty());require(state.blank(apply));
        require(output.size()==127 && state.fallbacks==1);
    }
    {
        MkdsBUpdateBatch state;std::vector<R> output;auto apply=[&](const R&r){output.push_back(r);return true;};
        for (const auto&r:first) require(state.write(r,false,100,apply));
        require(same(first,output) && state.completed==0);
    }
    if (argc==2) {
        std::ifstream f(argv[1],std::ios::binary);require(bool(f));
        std::array<std::uint32_t,8> header{};f.read(reinterpret_cast<char*>(header.data()),32);require(header[0]==0x31525847);
        MkdsBUpdateBatch state;std::uint32_t frame=0,line=0;std::uint64_t words=0,footer_clean=0;
        auto apply=[&](const R&r){require(MkdsBUpdateBatch::selected(r));++words;return true;};
        struct Block {std::uint32_t kind,bytes;std::uint64_t hash;};Block b;
        while (f.read(reinterpret_cast<char*>(&b),sizeof b)) {
            std::vector<char> data(b.bytes);f.read(data.data(),data.size());require(bool(f));
            if (b.kind==3) {std::memcpy(&footer_clean,data.data()+16,8);continue;}
            if (b.kind!=1) continue;
            require(b.bytes>=64 && (b.bytes-64)%16==0);
            for (unsigned i=64;i<b.bytes;i+=16) {
                R r;std::memcpy(&r,data.data()+i,16);
                if ((r.metadata&255)==8) {frame=r.data;line=r.address_or_aux;}
                if (frame<3287 || frame>4369) continue;
                if ((r.metadata&255)==8 && line==192) require(state.blank(apply));
                if (MkdsBUpdateBatch::selected(r)) require(state.write(r,true,
                    r.metadata&(1u<<29)?(r.metadata>>20)&511u:line,apply));
            }
        }
        require(state.flush(apply));require(footer_clean==1 && state.completed==899 && !state.fallbacks);
        require(words==267*state.committed);
        std::cout<<"MKDS_B_BATCH_TRACE_PASS completed="<<state.completed<<" committed="<<state.committed
            <<" coalesced="<<state.coalesced<<" fallbacks="<<state.fallbacks<<" applied_words="<<words<<'\n';
    }
    std::cout<<"MKDS_B_BATCH_PASS split_boundaries=268 fallback_order=1 bounded_partial=1 exact_profile=1\n";
} catch (const std::exception& e) {std::cerr<<e.what()<<'\n';return 1;}
