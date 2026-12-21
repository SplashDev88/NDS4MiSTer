// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <new>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif

namespace nds4mister::fps {
using Word = std::uint32_t;
enum Mode : Word { Off, Simple, Detailed };

// One short-lived, zero-initialized file shared by the host and service.
// Each word has one writer. No image data crosses the process boundary.
struct Shared {
    Word request, ready, session, main, touch, swaps;
};
static_assert(sizeof(Shared) == 24 && __atomic_always_lock_free(4, nullptr));

inline Word readWord(const Word& word) { return __atomic_load_n(&word, __ATOMIC_RELAXED); }
inline void increment(Word& word) { __atomic_store_n(&word, readWord(word) + 1, __ATOMIC_RELAXED); }

class Mapping {
protected:
    Shared* data = nullptr;
public:
    Mapping() {
        const char* path = std::getenv("NDS4MISTER_FPS_CONTROL");
        if (!path || !*path) return;
        int fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) return;
        struct stat s {};
        if (fstat(fd, &s) == 0 && S_ISREG(s.st_mode) && s.st_size == sizeof(Shared)) {
            void* p = mmap(nullptr, sizeof(Shared), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (p != MAP_FAILED) data = static_cast<Shared*>(p);
        }
        close(fd);
    }
    ~Mapping() { if (data) munmap(data, sizeof(Shared)); }
    Mapping(const Mapping&) = delete;
    Mapping& operator=(const Mapping&) = delete;
    bool attached() const { return data != nullptr; }
};

constexpr unsigned Pixels = 256 * 192;

// Compare the six visible bits in each channel of the packed input to
// FullFramePublisher. Once any pixel differs, copy the remaining suffix.
// Avoid writes for stationary panels and reads from the device framebuffer.
template<unsigned PixelsToCheck = Pixels>
inline bool changed(Word* previous, const Word* picture) {
    static_assert(PixelsToCheck % 128 == 0);
    constexpr Word rgb = 0x003f3f3f;
    unsigned i = 0;
#ifdef __ARM_NEON
    for (; i < PixelsToCheck; i += 128) {
        uint32x4_t a = vdupq_n_u32(0), b = a;
        for (unsigned j = i; j < i + 128; j += 8) {
            a = vorrq_u32(a, veorq_u32(vld1q_u32(previous+j), vld1q_u32(picture+j)));
            b = vorrq_u32(b, veorq_u32(vld1q_u32(previous+j+4), vld1q_u32(picture+j+4)));
        }
        const auto diff = vorrq_u32(a, b);
        const auto pair = vorr_u32(vget_low_u32(diff), vget_high_u32(diff));
        if ((vget_lane_u32(pair, 0) | vget_lane_u32(pair, 1)) & rgb) break;
    }
#else
    for (; i < PixelsToCheck; ++i)
        if ((previous[i] ^ picture[i]) & rgb) break;
#endif
    if (i == PixelsToCheck) return false;
    std::memcpy(previous+i, picture+i, (PixelsToCheck-i)*sizeof(Word));
    return true;
}

class Publisher : public Mapping {
    std::unique_ptr<Word[]> history;
    using Rows = std::array<std::uint64_t,192>;
    Rows lastRows{};
    bool haveRows = false;
    bool bottomChanged(const Word* bottom, const Rows* rows) {
        auto* prior = history.get()+Pixels;
        if (!rows) {
            haveRows = false;
            return changed(prior,bottom);
        }
        // The same nonzero row identities already qualify skipped display
        // writes. Different or unknown IDs still require exact RGB comparison.
        bool any = false;
        for (unsigned y=0; y<rows->size(); ++y) {
            const auto id=(*rows)[y];
            if (haveRows && id && id==lastRows[y]) continue;
            lastRows[y]=id;
            any |= changed<256>(prior+256*y,bottom+256*y);
        }
        haveRows=true;
        return any;
    }
    Word active = 0, session = 0;
public:
    // The packet owner is the sole writer. Count accepted SWAP_BUFFERS
    // commands even if two consecutive scenes look exactly the same.
    void submitted() {
        if (data && (readWord(data->request) & 3) == Detailed) increment(data->swaps);
    }

    // Called by the publication owner only, before releasing the source slot.
    void published(Word id, const Word* top, const Word* bottom, const Rows* rows=nullptr) {
        if (!data) return;
        const Word request = readWord(data->request);
        if (!request) return;
        if (request != active || id != session) {
            if (!history) history.reset(new (std::nothrow) Word[2*Pixels]);
            if (!history) return;
            std::memcpy(history.get(), top, Pixels*sizeof(Word));
            std::memcpy(history.get()+Pixels, bottom, Pixels*sizeof(Word));
            haveRows=rows!=nullptr;
            if (rows) lastRows=*rows;
            active = request;
            session = id;
            __atomic_store_n(&data->session, id, __ATOMIC_RELAXED);
            __atomic_store_n(&data->ready, active, __ATOMIC_RELEASE);
            return;
        }
        if (changed(history.get(), top)) increment(data->main);
        if (bottomChanged(bottom,rows)) increment(data->touch);
    }
};

class Counter : public Mapping {
    Word serial = 0, request = 0, session = 0;
    std::array<Word, 3> last{};
    std::array<std::uint64_t, 3> quiet{};
    std::uint64_t start = 0;
    bool started = false;
public:
    using Rates = std::array<int, 3>;
    Mode mode() const { return Mode(request & 3); }
    void set(Mode mode) {
        started = false;
        request = mode == Off ? 0 : (++serial << 2) | mode;
        if (data) __atomic_store_n(&data->request, request, __ATOMIC_RELEASE);
    }

    // Update once a second against real elapsed time. The first publication
    // after a reset or menu visit establishes a fresh pair of reference images.
    bool poll(std::uint64_t now, Rates& rates) {
        if (!request || !data || __atomic_load_n(&data->ready, __ATOMIC_ACQUIRE) != request)
            return false;
        const auto id = readWord(data->session);
        const auto elapsed = now - start;
        const bool fresh = !started || session != id || elapsed > 2000;
        if (!fresh && elapsed < 1000) return false;
        const std::array<Word, 3> counts{readWord(data->main), readWord(data->touch),
                                         readWord(data->swaps)};
        for (unsigned i = 0; i < counts.size(); ++i) {
            const Word delta = counts[i] - last[i]; // modulo 2^32
            if (fresh || delta) quiet[i] = now;
            rates[i] = fresh || now - quiet[i] >= 3000 ? -1 :
                int((std::uint64_t(delta) * 1000 + elapsed/2) / elapsed);
        }
        session = id;
        last = counts;
        started = true;
        start = now;
        return true;
    }
};
} // namespace nds4mister::fps
