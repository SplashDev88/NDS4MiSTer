// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../third_party/melonDS/src/NDS4MiSTerGeometryProfile.h"
#include <cassert>
#include <cstdio>
using namespace melonDS;
static std::uint64_t tick=0,clock_reads=0;
static std::uint64_t clock_now(){++clock_reads;return tick;}
int main() {
    GeometryProfile p(clock_now);
    { GeometryProfile::Scope off(p,GeometryStage::Vertex); }
    assert(clock_reads==0);
    p.enabled=true;
    {
        GeometryProfile::Scope vertex(p,GeometryStage::Vertex);
        tick=10;
        { GeometryProfile::Scope matrix(p,GeometryStage::Matrix);tick=30; }
        tick=40;
        {
            GeometryProfile::Scope polygon(p,GeometryStage::Polygon);
            tick=50;
            { GeometryProfile::Scope clip(p,GeometryStage::Clipping);tick=70; }
            tick=80;
        }
        tick=100;
    }
    assert(p.totals.exclusive_ns[unsigned(GeometryStage::Vertex)]==40);
    assert(p.totals.exclusive_ns[unsigned(GeometryStage::Matrix)]==20);
    assert(p.totals.exclusive_ns[unsigned(GeometryStage::Polygon)]==20);
    assert(p.totals.exclusive_ns[unsigned(GeometryStage::Clipping)]==20);
    const auto reads=clock_reads;
    { GeometryProfile::Scope unselected(p,GeometryStage::Matrix,false); }
    assert(clock_reads==reads);
    {
        GeometryProfile::Scope cached(p,GeometryStage::Lighting);tick=110;
        { GeometryProfile::Scope uncached(p,GeometryStage::Lighting);tick=120; }
        tick=130;
    }
    assert(p.totals.exclusive_ns[unsigned(GeometryStage::Lighting)]==30);
    assert(p.totals.calls[unsigned(GeometryStage::Lighting)]==2);
    std::uint64_t total=0;
    for(auto n:p.totals.exclusive_ns)total+=n;
    assert(total==130);
    std::puts("PASS: nested geometry stages are exclusive; disabled scopes never read the clock");
}
