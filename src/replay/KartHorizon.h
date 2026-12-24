#pragma once
#include <cstdint>
namespace kart_horizon {
// Store ordered line-zero, VBlank and end-of-list events while intake owns
// each packet. A barrier (including a query) or overlong packet fails closed.
struct Markers {
    enum Event : unsigned { Line=1, Blank=2, Swap=3 };
    std::uint16_t events=0;
    void stop() noexcept { events=0xffff; }
    void add(Event e) noexcept {
        if(events>=0x4000) return stop();
        events=std::uint16_t(events*4 + e);
    }
    void line(unsigned y) noexcept {
        if(y==0) add(Line);
        if(y==192) add(Blank);
    }
};
// Reader supplies only an acquired snapshot of the queue, with slot 0
// the in-progress packet. No waiting or dequeueing. Requires ordinary
// race admission (age <= 1) and no alternate capture/readback path.
template<class Read>
inline bool superseded(unsigned count, std::uint32_t latest, Read read) noexcept {
    bool swapped=false, latched=false, replaced=false, lcd=false;
    unsigned last=0;
    for(unsigned i=0; i<count && i<48; ++i) {
        const auto& p=read(i);
        const unsigned f=p.header.frame;
        if((i && f-last>1u) || f>latest || p.kart.events==0xffff) return false;
        last=f;
        unsigned code=p.kart.events;
        if(!code) continue;
        for(int bit=(31-__builtin_clz(code)) & ~1;bit>=0;bit-=2) {
            unsigned e=(code>>bit)&3;
            if(!swapped) {
                if(e==Markers::Swap) swapped=true;
                continue;
            }
            if(!latched) {
                if(e==Markers::Swap) return false;
                if(e==Markers::Blank) latched=true;
                continue;
            }
            if(e==Markers::Swap) {
                if(replaced) return false;
                replaced=true;
            } else if(e==Markers::Line) {
                if(lcd || latest-f<2) return false;
                lcd=true;
            } else if(e==Markers::Blank) {
                return lcd && replaced;
            } else return false;
        }
    }
    return false;
}
}
