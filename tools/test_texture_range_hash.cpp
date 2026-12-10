// SPDX-License-Identifier: GPL-3.0-only
#define main original_raster_benchmark_main
#include "benchmark_raster_batch.cpp"
#undef main
#include <iostream>
#include "GPU_Soft.h"
#include "GPU3D_Soft.h"
#include "replay/GameQueryProfile.h"
#include "umk3_profile_test.h"
static SoftRenderer3D& soft(NDS& n) {
    return *static_cast<SoftRenderer3D*>(static_cast<SoftRenderer&>(n.GetRenderer()).Rend3D.get());
}
static void check_linear_texture_steps()
{
    using Linear = SoftRenderer3D::Interpolator<0>;
    for (s32 width = 1; width <= 256; ++width)
    {
        for (s32 fraction = 0; fraction < width; ++fraction)
        {
            Linear edge(-5, width-5, 4096, 4096, false);
            const s32 delta = (65535 - fraction) / width * width + fraction;
            Linear::SpanInterpolator span(edge, 0, 0, 0, 0, 0, 0,
                -32768, -32768+delta, 32767, 32767-delta);
            Linear::SpanInterpolator::LinearTexture fixed;
            const s32 first = -5 + (fraction % 3);
            if (first > width-5) continue;
            require(span.PrepareLinearTexture(first, width-4, fixed), "in-range linear span rejected");
            for (s32 x = first; x <= width-5; ++x)
            {
                s32 values[5] = {};
                edge.SetLinearX(x);
                span.Interpolate<3,true>(values);
                require(static_cast<s16>(fixed.S >> 16) == values[3] &&
                        static_cast<s16>(fixed.T >> 16) == values[4], "linear texcoord differs");
                fixed.S += fixed.StepS;
                fixed.T += fixed.StepT;
            }
        }
    }
    for (const auto& row : {std::array<int,4>{64,8192,0,64}, {257,4096,0,257},
                            {0,4096,0,1}, {64,4096,-1,64}, {64,4096,0,66}})
    {
        Linear edge(0,row[0],4096,row[1],false);
        Linear::SpanInterpolator span(edge,0,0,0,0,0,0,0,16,16,0);
        Linear::SpanInterpolator::LinearTexture fixed;
        require(!span.PrepareLinearTexture(row[2],row[3],fixed), "unsupported span accepted");
    }
}
static void check_linear_color_steps()
{
    using Linear = SoftRenderer3D::Interpolator<0>;
    unsigned tested = 0;
    for (s32 width = 1; width <= 256; ++width)
    {
        for (s32 remainder = 0; remainder < width; ++remainder)
        {
            const s32 red = (511 - remainder) / width * width + remainder;
            const s32 tex = (65535 - remainder) / width * width + remainder;
            const s32 first = -5 + remainder % 3;
            if (first > width - 5) continue;
            for (bool reverse : {false, true})
            {
                Linear edge(-5, width - 5, 4096, 4096, reverse);
                Linear::SpanInterpolator span(edge, reverse ? red : 0, reverse ? 0 : red,
                    reverse ? 0 : 511 - remainder, reverse ? 511 - remainder : 0, 73, 73,
                    -32768, -32768 + tex, 32767, 32767 - tex);
                Linear::SpanInterpolator::LinearColorTexture fixed;
                require(span.PrepareLinearColorTexture(first, width - 4, fixed),
                        "in-range color span rejected");
                for (s32 x = first; x <= width - 5; ++x)
                {
                    edge.SetXFast(x);
                    // Simulate a depth rejection and check the following accepted pixel.
                    if ((x & 7) != 2)
                    {
                        s32 expected[5];
                        span.Interpolate(expected);
                        for (unsigned i = 0; i < 5; ++i)
                            require(static_cast<s16>(fixed.value[i] >> 16) == expected[i],
                                    "linear color or texture differs from scalar interpolation");
                        ++tested;
                    }
                    for (unsigned i = 0; i < 5; ++i) fixed.value[i] += fixed.step[i];
                }
            }
        }
    }
    Linear wide(0, 257, 4096, 4096, false), perspective(0, 20, 4096, 8192, false);
    Linear clipped(0, 20, 4096, 4096, false);
    Linear::SpanInterpolator::LinearColorTexture out;
    for (auto* edge : {&wide, &perspective, &clipped})
    {
        Linear::SpanInterpolator span(*edge, 0, 511, 12, 488, 30, 80, -10, 300, 56, 2);
        require(!span.PrepareLinearColorTexture(edge == &clipped ? -1 : 0, 15, out),
                "unsupported color span accepted");
    }
    std::cout << "LINEAR_COLOR_SPAN_PASS samples=" << tested << '\n';
}

int main() try {
    using namespace nds4mister::replay;
    check_linear_texture_steps();
    check_linear_color_steps();
    GameQuerySelection japanese{GameQueryProfile::Fast,{{{'B','2','K','J'}},0,0x35d423a3u},true};
    require(!matches_game_cartridge(japanese,NiNoKuniRendererCartridges),"Japanese pacing profile changed");
    for (auto identity : NiNoKuniRendererCartridges) {
        GameQuerySelection selected{GameQueryProfile::Fast, identity, true};
        require(matches_game_cartridge(selected,NiNoKuniRendererCartridges),"exact cartridge rejected");
        selected.identified=false;
        require(!matches_game_cartridge(selected,NiNoKuniRendererCartridges),"unidentified cartridge accepted");
        selected.identified=true;
        ++selected.identity.revision;
        require(!matches_game_cartridge(selected,NiNoKuniRendererCartridges),"wrong revision accepted");
        --selected.identity.revision;
        selected.identity.header_crc32 ^= 1;
        require(!matches_game_cartridge(selected,NiNoKuniRendererCartridges),"wrong header accepted");
    }
    verify_umk3_regions(umk3_texture_range_hash_profile);
    unsigned transitions=0;
    for(const char* setting : {static_cast<const char*>(nullptr),"auto","0","1","invalid"}) {
        if(setting)setenv("NDS4MISTER_TEXTURE_RANGE_HASH_REUSE",setting,1);else unsetenv("NDS4MISTER_TEXTURE_RANGE_HASH_REUSE");
        auto n=machine(true);auto& g=n->GPU.GPU3D;
        require(!g.TextureRangeHashReuseEnabled(),"fresh session inherited range policy");
        for(bool policy : {false,true,false,true,false}) {
            g.SetTextureRangeHashReuseEnabled(policy);frame(*n,0);render(*n);
            const bool expected=!setting || !std::strcmp(setting,"auto") ? policy : !std::strcmp(setting,"1");
            require(soft(*n).TextureCache.RangeHashReuseEnabled==expected,"range policy transition");++transitions;
        }
    }
    unsetenv("NDS4MISTER_TEXTURE_RANGE_HASH_REUSE");
    std::printf("TEXTURE_RANGE_POLICY_PASS transitions=%u fresh_session_default_off=1 retail_regions=2 unknown_headers_rejected=1\n",transitions);
    auto ref=machine(true), test=machine(true);
    auto& cache=soft(*ref).TextureCache;
    // Collision saturation, zero-length ranges, overlapping ranges and same
    // offset in different backing regions must never return another key's hash.
    unsigned calls=0,checks=0;
    auto value=[](const void* p,u32 region,u32 start,u32 size) {
        return uint64_t(reinterpret_cast<uintptr_t>(p)) ^
            (uint64_t(start)<<32) ^ (uint64_t(size)<<1) ^ region;
    };
    for(unsigned epoch=0;epoch<3;++epoch) {
        NDS4MiSTerTextureRangeHashes hashes;
        for(unsigned pass=0;pass<2;++pass) for(unsigned i=0;i<4096;++i) {
            const auto* p=(i&1)?ref->GPU.VRAMFlat_Texture:ref->GPU.VRAMFlat_TexPal;
            const u32 region=(i&1)?524288:131072,start=(i*512)%region,size=i%4?1024:0;
            const auto expected=value(p,region,start,size)+epoch;
            require(hashes.Get(p,region,start,size,[&]{++calls;return expected;})==expected,"range identity or table overflow");++checks;
        }
        unsigned repeated=0;NDS4MiSTerTextureRangeHashes repeatedHashes;
        for(unsigned i=0;i<32;++i) require(repeatedHashes.Get(ref.get(),512,0,64,[&]{++repeated;return 42;})==42,"repeat result");
        require(repeated==1,"duplicate source was hashed again");
    }
    for(unsigned kind=0;kind<2;++kind) {
        auto* bytes=kind?ref->GPU.VRAMFlat_TexPal:ref->GPU.VRAMFlat_Texture;
        const u32 region=kind?131072:524288;
        for(u32 i=0;i<region;++i)bytes[i]=u8(i*37+(i>>8));
        const std::pair<u32,u32> ranges[]={{0,0},{0,16},{0,region},{region-8,32},{region-512,region*2},{512,1024}};
        for(unsigned epoch=0;epoch<4;++epoch) {
            NDS4MiSTerTextureRangeHashes hashes;
            u64 dirty[16]{};if(epoch&1) for(auto& word:dirty)word=~u64(0);else dirty[0]=2;
            bytes[region-1]^=u8(epoch+1);
            for(auto [start,size]:ranges) for(unsigned old=0;old<3;++old) {
                const auto expectedHash=cache.MaskedHash(bytes,region,start,size);
                const auto oldHash=expectedHash^(old?uint64_t(old)*123:0);
                const bool expected=cache.CheckInvalid(start,size,oldHash,dirty,bytes,region);
                require(cache.CheckInvalid(start,size,oldHash,dirty,bytes,region,&hashes)==expected,"dirty range or wrapped source mismatch");++checks;
            }
        }
    }
    // Snapshot checks must see every byte across a wrap, including the
    // second pass of a range larger than the VRAM bank.
    for (u32 size : {32u, 8192u, 131072u*2}) {
        auto* bytes = ref->GPU.VRAMFlat_TexPal;
        constexpr u32 region=131072, start=region-8;
        std::vector<u8> saved;
        cache.SnapshotRange(saved,bytes,region,start,size);
        u64 dirty[16]; std::memset(dirty,255,sizeof(dirty));
        auto differs=[&]{return cache.CheckInvalid(start,size,0,dirty,bytes,region,nullptr,&saved);};
        require(!differs(),"unchanged snapshot");
        bytes[1]^=1;require(differs(),"wrapped change missed");bytes[1]^=1;
        saved.back()^=1;require(differs(),"last byte missed");
        std::memset(dirty,0,sizeof(dirty));require(!differs(),"ignored clean range");
    }
    unsigned frames=0, snapshots=0, fallback=0;
    for (bool full : {false,true})
    for(unsigned format:{0u,1u,2u,3u,4096u}) {
        ref=machine(true);test=machine(true);
        ref->GPU.GPU3D.SetTextureRangeHashReuseEnabled(false);
        test->GPU.GPU3D.SetTextureRangeHashReuseEnabled(true);
        if (full) soft(*test).TextureCache.SnapshotBytes=soft(*test).TextureCache.MaxSnapshotBytes;
        for(auto* n:{ref.get(),test.get()}) {
            frame(*n,format);auto& gpu=n->GPU;
            for(unsigned i=0;i<32768;++i)gpu.VRAM_E[i]=u8(i*7+(i>>6));
            for(unsigned i=0;i<131072;++i)gpu.VRAM_A[i]=u8(i*19+(i>>9));
            for(unsigned i=0;i<gpu.GPU3D.RenderNumPolygons;++i) {
                auto* p=gpu.GPU3D.RenderPolygonRAM[i];p->TexParam|=(5u<<20)|(5u<<23);p->TexPalette=i*32;
            }
        }
        for(unsigned step=0;step<7;++step) {
            test->GPU.GPU3D.SetNiNoKuniRenderer(step!=3);
            for(auto* n:{ref.get(),test.get()}) {
                if(step==2 || step==5)n->GPU.VRAM_A[33]^=255;
                if(step==3)n->GPU.VRAM_E[129]^=31;
                if(step==4)n->GPU.MapVRAM_AB(0,0x80);
                if(step==5)n->GPU.MapVRAM_AB(0,0x83);
                if(step!=1) {
                    std::memset(n->GPU.VRAMDirty[0].Data,255,sizeof(n->GPU.VRAMDirty[0].Data));
                    std::memset(n->GPU.VRAMDirty[4].Data,255,sizeof(n->GPU.VRAMDirty[4].Data));
                }
                render(*n);
            }
            auto& a=soft(*ref);auto& b=soft(*test);
            for(const auto& kv:b.TextureCache.Cache) {
                if(kv.second.CompareBytes) ++snapshots;
                else if(full && step!=3) ++fallback;
            }
            require(!std::memcmp(a.ColorBuffer,b.ColorBuffer,sizeof(a.ColorBuffer)),"color differs");
            require(!std::memcmp(a.DepthBuffer,b.DepthBuffer,sizeof(a.DepthBuffer)),"depth differs");
            require(!std::memcmp(a.AttrBuffer,b.AttrBuffer,sizeof(a.AttrBuffer)),"attributes differ");++frames;
        }
    }
    require(snapshots && fallback,"missing snapshot or budget fallback coverage");
    std::printf("TEXTURE_BYTES_PASS snapshots=%u fallback=%u\n",snapshots,fallback);
    std::printf("TEXTURE_RANGE_HASH_PASS checks=%u oracle_calls=%u render_frames=%u all_color_depth_attribute_planes_equal=1\n",checks,calls,frames);return 0;
} catch(const std::exception& e) {std::fprintf(stderr,"FAIL %s\n",e.what());return 1;}
