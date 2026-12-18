// SPDX-License-Identifier: GPL-3.0-only
#include "transport.h"
#include <random>
#include <cassert>
#include <cstdio>
#include <numeric>
using namespace fpga3d;
int main(){
    std::mt19937 rng(73529);
    packedTexturesEnabled=true;
    constexpr unsigned count=32768;
    std::array<std::vector<uint32_t>,22> pixels;
    for(auto& block:pixels) {
        block.resize(count);
        unsigned seed=rng()&0x003f3f3f;
        for(auto& p:block) p=(31u<<24)|(seed^(rng()&0x3f));
    }
    // Add non-paletted and raw-alpha materials.
    for(unsigned i=18;i<22;i++) for(auto& p:pixels[i])p=(29u<<24)|(rng()&0x003f3f3fu);
    uint64_t revision=7;
    unsigned reused=0,updates=0,hits=0;
    Frame cached,normal;
    for(unsigned row=0;row<300;++row) {
        // Changing camera sets, visibility, order, palette, and pointer reuse.
        if(row%9==0){
            auto& b=pixels[(row%2)*9+2];
            b[rng()%count]^=0x00000101;
            if(revision)++revision;
            ++updates;
        }
        if(row==244)revision=0;
        std::vector<Frame::TextureUse> uses;
        for(unsigned i=0;i<9;i++) {
            if(i==row/6%9)continue;
            uses.push_back({pixels[(row%2)*9+i].data(),count,100});
        }
        uses.push_back({pixels[18+row/13%4].data(),1024,100});
        std::shuffle(uses.begin(),uses.end(),rng);
        cached.reset();normal.reset();
        const bool hit=cached.preparedTextures.matches(uses,revision)||cached.rotateTextures(uses,revision);
        PreparedTextureBorrow borrow(hit ? &cached : nullptr);
        if(hit)++hits;
        for(auto& u:uses) {
            assert(normal.addTexture(u.pixels,u.count));
            if(hit)continue;
            if(cached.importMapTexture(u,revision))++reused;
            else assert(cached.addTexture(u.pixels,u.count));
        }
        if(!hit) {
            assert(cached.textures==normal.textures && cached.textureOffsets==normal.textureOffsets);
            cached.preparedTextures.remember(uses,cached.textures,cached.textureOffsets,revision,true,revision!=0);
            assert(cached.preparedTextures.ready);
            borrow.retainOnExit(cached);
        }
        for(auto& u:uses) {
            const auto a=cached.textureOffsets.at(u.pixels), b=normal.textureOffsets.at(u.pixels);
            assert((a&3u)==(b&3u));
            const auto words=(a&1u)?256+u.count/4:(a&2u)?u.count/2:u.count;
            auto left=cached.textures.begin()+((a-Textures)>>2);
            auto right=normal.textures.begin()+((b-Textures)>>2);
            assert(std::equal(left,left+words,right));
        }
        auto u=uses[0];
        u.count+=64;
        assert(!cached.importMapTexture(u,revision));
    }
    assert(hits>70 && reused>500);
    std::printf("PASS 300 layouts, %u exact hits, %u individual imports, %u mutations, zero revision fallback\n",hits,reused,updates);
}
