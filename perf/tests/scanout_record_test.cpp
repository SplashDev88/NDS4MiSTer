// SPDX-License-Identifier: GPL-3.0-or-later
#include "../ScanoutRecord.h"
#include <cassert>
#include <cstdio>
using namespace nds4mister::perf;
int main() {
    std::array<std::uint32_t,14> words{513,0xc3011234,123,1,456,2,789,3,49152,49152,4,5,0,0};
    const std::uint64_t commit=(std::uint64_t(17)<<32)|513;
    ScanoutRecord r{};
    assert(decode_scanout(words,commit,commit,17,1,r));
    assert(r.session==17 && r.sequence==513 && r.cycles==0x10000007bULL);
    assert(r.top_crc==0x2000001c8ULL && r.bottom_crc==0x300000315ULL);
    assert(r.top_pixels==49152 && r.bottom_pixels==49152 && r.invalid_pixels==4 && r.dropped==5);
    assert(r.metadata==0x1234 && !r.protocol_error);
    assert(!decode_scanout(words,0,0,17,1,r));
    assert(!decode_scanout(words,commit,0,17,1,r));
    assert(!decode_scanout(words,commit,commit,18,1,r));
    for(const auto field:{0,1,12,13}) {
        auto corrupt=words;corrupt[field]^=0xffff0000;
        bool rejected=false;
        try{decode_scanout(corrupt,commit,commit,17,1,r);}catch(const std::runtime_error&){rejected=true;}
        assert(rejected);
    }
    bool rejected=false;
    try{decode_scanout(words,commit,commit,17,2,r);}catch(const std::runtime_error&){rejected=true;}
    assert(rejected);
    words[12]=1;
    assert(decode_scanout(words,commit,commit,17,1,r) && r.protocol_error);
    std::puts("PASS: scanout commit/session, wrap slot, 64-bit fields and malformed record rejection");
}
