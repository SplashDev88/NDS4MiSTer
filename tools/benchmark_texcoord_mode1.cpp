// SPDX-License-Identifier: GPL-3.0-or-later
// ROM-free ARM experiment. The variants remain here until they beat the
// production scalar expressions on the target CPU and on captured replay.
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <stdexcept>
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#endif
using s16 = std::int16_t;
using u16 = std::uint16_t;
using s32 = std::int32_t;
using u32 = std::uint32_t;
using u64 = std::uint64_t;

static inline u32 pack(s16 x, s16 y) { return u32(u16(x)) | (u32(u16(y)) << 16); }

// Same signed expressions and narrowing as GPU3D::ExecuteCommand. Compile
// this benchmark with -fwrapv to make the original ARM overflow explicit.
static inline u32 scalar(s16 s, s16 t, const s32* m) {
    const s16 x = (s*m[0] + t*m[4] + m[8] + m[12]) >> 12;
    const s16 y = (s*m[1] + t*m[5] + m[9] + m[13]) >> 12;
    return pack(x,y);
}
static inline u32 integerPair(s16 s, s16 t, const s32* m) {
    const u32 x = u32(s)*u32(m[0]) + u32(t)*u32(m[4]) + u32(m[8]) + u32(m[12]);
    const u32 y = u32(s)*u32(m[1]) + u32(t)*u32(m[5]) + u32(m[9]) + u32(m[13]);
    // The stored 16 bits are bits 12..27, independent of sign extension.
    return ((x >> 12) & 65535u) | ((y << 4) & 0xffff0000u);
}
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
static inline u32 neonPair(s16 s, s16 t, const s32* m) {
    auto xy = vmul_n_s32(vld1_s32(m), s);
    xy = vmla_n_s32(xy, vld1_s32(m+4), t);
    xy = vadd_s32(xy, vadd_s32(vld1_s32(m+8), vld1_s32(m+12)));
    xy = vshr_n_s32(xy,12);
    return pack(vget_lane_s32(xy,0),vget_lane_s32(xy,1));
}
static inline u32 neonNarrow(s16 s, s16 t, const s32* m) {
    auto xy = vmul_n_s32(vld1_s32(m), s);
    xy = vmla_n_s32(xy, vld1_s32(m+4), t);
    xy = vadd_s32(xy, vadd_s32(vld1_s32(m+8), vld1_s32(m+12)));
    return vget_lane_u32(vreinterpret_u32_s16(vshrn_n_s32(vcombine_s32(xy,xy),12)),0);
}
#endif
static u32 oracle(s16 s,s16 t,const s32* m) {
    u32 result=0;
    for(unsigned c=0;c<2;++c) {
        const std::int64_t full=std::int64_t(s)*m[c]+std::int64_t(t)*m[4+c]+m[8+c]+std::int64_t(m[12+c]);
        result |= u32((u64(full)>>12)&65535u) << (16*c);
    }
    return result;
}
static std::array<std::array<s32,16>,16> matrices;
static std::array<u32,4096> coords,outputs;
template<u32 (*Kernel)(s16,s16,const s32*)>
__attribute__((noinline)) static void bench(const char* name,unsigned matrixShift,unsigned passes,unsigned sample) {
    u64 checksum=0;
    const auto start=std::chrono::steady_clock::now();
    for(unsigned pass=0;pass<passes;++pass) {
        for(unsigned i=0;i<coords.size();++i) {
            const u32 st=coords[(i+pass)&4095];
            outputs[i]=Kernel(s16(st),s16(st>>16),matrices[(i>>matrixShift)&15].data());
        }
        // Make every output observable without serializing the kernel itself.
        for(auto v:outputs)checksum+=v;
    }
    const double ns=std::chrono::duration<double,std::nano>(std::chrono::steady_clock::now()-start).count()/(passes*4096.0);
    std::printf("TEXCOORD_TIMING variant=%s period=%u sample=%u ns=%.6f checksum=%llu\n",name,1u<<matrixShift,sample,ns,(unsigned long long)checksum);
}
int main(int argc,char** argv) try {
    const unsigned passes=argc>1?std::stoul(argv[1]):512;
    if(!passes || passes>4096)throw std::runtime_error("invalid passes");
    std::mt19937 rng(0x6d31ca92);
    const s32 edges[]={0,1,-1,4095,4096,-4096,0x7fffffff,s32(0x80000000u)};
    for(unsigned i=0;i<262144;++i) {
        std::array<s32,16> m;
        for(unsigned j=0;j<16;++j)m[j]=i<64?edges[(i+j)&7]:s32(rng());
        const s16 s=i<64?s16(edges[(i/8)&7]):s16(rng()),t=i<64?s16(edges[i&7]):s16(rng());
        const auto expected=oracle(s,t,m.data());
        if(scalar(s,t,m.data())!=expected || integerPair(s,t,m.data())!=expected)
            throw std::runtime_error("integer arithmetic mismatch");
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
        if(neonPair(s,t,m.data())!=expected || neonNarrow(s,t,m.data())!=expected)
            throw std::runtime_error("NEON arithmetic mismatch");
#endif
    }
    std::puts("TEXCOORD_ARITHMETIC_PASS cases=262144");
    for(auto& m:matrices)for(auto& v:m)v=s32(rng());
    for(auto& st:coords)st=rng();
    for(unsigned period:{0u,6u,12u})for(unsigned sample=0;sample<8;++sample) {
        // Alternate order to expose drift rather than favoring a warm variant.
        if(!(sample&1))bench<scalar>("scalar",period,passes,sample);
        bench<integerPair>("integer",period,passes,sample);
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
        if(!(sample&1))bench<neonPair>("neon",period,passes,sample);
        bench<neonNarrow>("neon_narrow",period,passes,sample);
        if(sample&1)bench<neonPair>("neon",period,passes,sample);
#endif
        if(sample&1)bench<scalar>("scalar",period,passes,sample);
    }
} catch(const std::exception& e) {std::fprintf(stderr,"%s\n",e.what());return 1;}
