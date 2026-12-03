// SPDX-License-Identifier: GPL-3.0-or-later
// Saved-capture differential check. Captures are private external inputs.
#include "NDS.h"
#include "GPU_Soft.h"
#include "NDS4MiSTerBackgroundSpans.h"
#include <chrono>
#include <cstdio>
#include <fstream>
#include <memory>
#include <stdexcept>
using namespace melonDS;
static void require(bool ok,const char* why){if(!ok)throw std::runtime_error(why);}
int main(int argc,char** argv) try {
    require(argc>1,"capture paths required");
    NDSArgs args;args.JIT=std::nullopt;
    auto n=std::make_unique<NDS>(std::move(args));n->Reset();
    auto& g=n->GPU.GPU3D;
    NDS4MiSTerBackgroundSpanCache reference,candidate;
    unsigned checks=0;
    auto check=[&](bool enabled, bool commit=true, bool retained=true){
        long long ns[2]{};
        auto prepare=[&](unsigned which){
            auto& c=which?candidate:reference;
            const auto begin=std::chrono::steady_clock::now();
            c.preparePositions(g,g.RenderDispCnt,[&](const Polygon&){return retained;},which && enabled);
            ns[which]=std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now()-begin).count();
        };
        if(checks&1){prepare(1);prepare(0);}else{prepare(0);prepare(1);}
        for(unsigned y=0;y<192;++y){
            const bool refDirty=reference.dirtyStart[y]<reference.dirtyEnd[y];
            const bool newDirty=candidate.dirtyStart[y]<candidate.dirtyEnd[y];
            require(!refDirty || (newDirty && candidate.dirtyStart[y]<=reference.dirtyStart[y] &&
                candidate.dirtyEnd[y]>=reference.dirtyEnd[y]),"shortcut reused an unproved pixel");
            require(!candidate.reusable[y] || reference.reusable[y],"shortcut reused an unproved row");
        }
        std::printf("CHECK n=%u flag=%d polygons=%u reference_ns=%lld candidate_ns=%lld reference_reuse=%u candidate_reuse=%u\n",
            checks++,int(enabled),g.RenderNumPolygons,ns[0],ns[1],reference.reusedPixels,candidate.reusedPixels);
        if(commit){reference.commit();candidate.commit();}
    };
    for(int i=1;i<argc;++i){
        std::ifstream f(argv[i],std::ios::binary|std::ios::ate);
        require(bool(f) && f.tellg()>0 && f.tellg()<64000000,"capture bounds");
        std::vector<u8> bytes(static_cast<size_t>(f.tellg()));f.seekg(0);
        require(bool(f.read(reinterpret_cast<char*>(bytes.data()),bytes.size())),"capture read");
        Savestate state(bytes.data(),bytes.size(),false);n->GPU.DoSavestate(&state);
        require(!state.Error,"capture decode");g.RenderDispCnt&=~16u;
        check(true);
    }
    // The shortcut may redraw an extra frame while rebuilding proof, but must
    // recover ordinary exact reuse when the scene stops changing.
    check(true);check(true);
    require(reference.reusedPixels==49152 && candidate.reusedPixels==49152,"static reuse did not recover");
    reference.invalidate();candidate.invalidate();check(true);
    require(reference.reusedPixels==0 && candidate.reusedPixels==0,"invalidated cache reused pixels");
    check(true);require(candidate.reusedPixels==49152,"reuse after invalidation failed");
    // Repeated changes to a full-screen draw must avoid rebuilding the large
    // cache on every frame, including when it is already invalid from a skip.
    Polygon* full=nullptr;
    for(unsigned i=g.RenderNumPolygons;i>0;--i) {
        auto* p=g.RenderPolygonRAM[i-1];
        if(NDS4MiSTerBackgroundSpanCache::probeEligible(p) &&
           NDS4MiSTerBackgroundSpanCache::fullExtent(*p)){full=p;break;}
    }
    require(full,"nonempty capture with full-screen extent required");
    check(true);
    for(unsigned i=0;i<8;++i){
        full->FinalZ[0]^=1u;check(true);
        require(!candidate.pendingValid && candidate.probeValid,
                "persistent proof rebuilt all keys during consecutive changes");
    }
    check(true);check(true);
    require(candidate.reusedPixels==49152,"static recovery after repeated damage failed");
    // Missing texture retention must continue to dirty its draw bounds.
    check(true,true,false);check(true);
    // No commit (aborted preparation), then normal preparation and reset.
    full->FinalZ[0]^=1u;check(true,false);
    check(true);require(candidate.reusedPixels==0,"uncommitted frame reused pixels");
    reference.invalidate();candidate.invalidate();check(true);check(true);
    require(candidate.reusedPixels==49152,"reset recovery failed");
    g.RenderClearAttr1^=1u;check(true);
    require(candidate.reusedPixels==0,"register change reused pixels");
    check(false);check(true);check(true);
    require(candidate.reusedPixels==49152,"probe toggle did not recover");
    // Removing the previous full-screen draw must clear its old extent.
    g.RenderNumPolygons=0;check(true);check(false);check(false);
    require(candidate.reusedPixels==49152,"disabled policy did not recover");
    std::printf("PASS conservative damage masks, static recovery, invalidation, removed draws, policy transition, persistent skips, abort, textures, registers: %u checks\n",checks);
    return 0;
}catch(const std::exception& e){std::fprintf(stderr,"FAIL %s\n",e.what());return 1;}
