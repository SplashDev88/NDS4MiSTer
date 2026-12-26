#include <algorithm>
#include <cstdint>
#include <array>
#include <cstdio>
#include <cstring>
#include "replay/MkdsBUpdateBatch.h"
#include "replay/KartHorizon.h"
#include "../common/GraphicsControl.h"
#include "../common/FrameActivity.h"
#include "Args.h"
#include "GPU.h"
#include "GPU_Soft.h"
#include "GPU_ColorOp.h"
#include "GPU3D_Texcache.h"
#include "NDS.h"
#include "replay/AdaptiveCatchup.h"
#include "replay/ArmCrashDump.h"
#include "replay/ArmVideoShadow.h"
#include "replay/BoundedIdlePoll.h"
#include "replay/FpgaCrashMonitor.h"
#include "replay/Hybrid3DAbi.h"
#include "replay/Hybrid3DFramePacket.h"
#include "../../perf/GxPacketTrace.h"
#if NDS4MISTER_LOGIC_MARKERS
#include "../../perf/LogicMarkerCapture.h"
#endif
#include <fstream>
#include <iomanip>
#include <map>
#include <set>
#include "replay/Hybrid3DGxReadback.h"
#include "replay/GxMatrixPrefix.h"
#include "replay/GameQueryProfile.h"
#include "replay/GoldenSunHud.h"
#include "replay/Hybrid3DMemoryMapping.h"
#include "../../tools/fpga3d/transport.h"
#include "replay/Hybrid3DSessionPolicy.h"
#include "replay/MatchedDisplayAdmission.h"
#include "replay/NearBlackEventGate.h"
#include "replay/ReplaySpscState.h"
#include "replay/ScopedQueryPriority.h"
#include "replay/ScopedTimerSlack.h"
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
#include "replay/GeometrySubmissionObserver.h"
#endif

#include <array>
#include <atomic>
#include <cerrno>
#include <csignal>
#if defined(NDS4MISTER_FMV_DIAGNOSTIC) || defined(NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR)
#include <fstream>
#endif
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <sys/mman.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#endif

#ifdef __linux__
#include <linux/futex.h>
#include <pthread.h>
#include <sched.h>
#include <sys/syscall.h>
#endif

namespace {

using nds4mister::h3d::AccessWidth;
using nds4mister::h3d::Event;
using nds4mister::h3d::EventType;
using nds4mister::h3d::FaultBadEvent;
using nds4mister::h3d::FaultBadFrame;
using nds4mister::h3d::FaultBadHeader;
using nds4mister::h3d::FaultBadSession;
using nds4mister::h3d::FaultSequenceGap;
using nds4mister::h3d::FaultTornEvent;
using nds4mister::h3d::Header;
using nds4mister::h3d::HeaderSize;
using nds4mister::h3d::PlaneBytes;
using nds4mister::h3d::PlaneHeight;
using nds4mister::h3d::PlanePixels;
using nds4mister::h3d::PlanePublisher;
using nds4mister::h3d::PlaneWidth;
using nds4mister::h3d::QuiesceMagic;
using nds4mister::h3d::ServiceState;
using nds4mister::h3d::event_byte_enable;
using nds4mister::h3d::event_is_arm7;
using nds4mister::h3d::event_timestamp;
using nds4mister::h3d::event_width;
using nds4mister::h3d::load_acquire;
using nds4mister::h3d::make_metadata;
using nds4mister::h3d::store_release;
namespace gx_readback = nds4mister::h3d::gx_readback;
namespace frame_packet = nds4mister::h3d::frame_packet;
using TimelineKind = nds4mister::crash::TimelineKind;
using TimelineLane = nds4mister::crash::CausalTimeline::Lane;
namespace session_policy = nds4mister::h3d::session_policy;

constexpr std::size_t MappingBytes = 0x400000;
constexpr std::size_t Bank0Offset = 0x100000;
constexpr std::size_t Bank1Offset = 0x140000;
constexpr std::size_t EngineBFramebufferOffset = 0x180000;
constexpr std::size_t FramebufferOffset = 0x200000;
static_assert(MappingBytes == nds4mister::h3d::memory::WindowBytes);
static_assert(Bank0Offset == nds4mister::h3d::memory::ControlBytes);
static_assert(frame_packet::MappingBytes <= Bank0Offset);
constexpr const char* PlaneStatsPath = "/tmp/nds-h3d-plane-stats.log";
constexpr const char* FullVideoStatsPath =
    "/tmp/nds-h3d-full-video-stats.log";
constexpr const char* PipelineProfilePath =
    "/tmp/nds-h3d-pipeline-profile.log";
// The FPGA fence and replay ring remain occupied for milliseconds. The old
// 50 us retries generated roughly 5,600 polls per second on each HPS CPU and
// consumed about one fifth of each core without advancing either queue.
// Half-millisecond retries remain far below one 16.7 ms display frame while
// reducing that measured scheduler and device-memory polling overhead.
constexpr auto HpsQueuePollInterval = std::chrono::microseconds(500);

#ifdef __linux__
static_assert(
    std::atomic<std::uint32_t>::is_always_lock_free,
    "the Linux replay futex requires lock-free 32-bit atomics");

int replay_futex_wait(
    std::atomic<std::uint32_t>& value, std::uint32_t expected,
    const timespec* timeout)
{
    return static_cast<int>(syscall(
        SYS_futex, reinterpret_cast<std::uint32_t*>(&value),
        FUTEX_WAIT_PRIVATE, expected, timeout, nullptr, 0));
}

void replay_futex_wake(std::atomic<std::uint32_t>& value)
{
    (void)syscall(
        SYS_futex, reinterpret_cast<std::uint32_t*>(&value),
        FUTEX_WAKE_PRIVATE, 1, nullptr, nullptr, 0);
}
#endif

void bind_current_thread_to_cpu(unsigned cpu)
{
#ifdef __linux__
    cpu_set_t affinity;
    CPU_ZERO(&affinity);
    CPU_SET(cpu, &affinity);
    const auto result = pthread_setaffinity_np(
        pthread_self(), sizeof(affinity), &affinity);
    if (result != 0) {
        std::ostringstream message;
        message << "could not bind H3D thread to CPU" << cpu
                << ": " << std::strerror(result);
        throw std::runtime_error(message.str());
    }
#else
    (void)cpu;
#endif
}

void prioritize_current_thread_for_publication()
{
#ifdef __linux__
    // Plane publication owns the display-facing fence for only about 1.1 ms
    // per completed frame, then sleeps while the FPGA consumes that plane.
    // The measured normal-policy worker nevertheless spent 7.2% of wall time
    // runnable but waiting for CPU0, filling and replacing completed frames.
    // Use the least urgent FIFO priority so this bounded copy/fence handoff
    // runs promptly without raising the long replay or renderer work above the
    // rest of the system.
    const int priority = sched_get_priority_min(SCHED_FIFO);
    if (priority < 0) {
        std::ostringstream message;
        message << "could not query H3D publication scheduling priority: "
                << std::strerror(errno);
        throw std::runtime_error(message.str());
    }
    sched_param parameters {};
    parameters.sched_priority = priority;
    const auto result = pthread_setschedparam(
        pthread_self(), SCHED_FIFO, &parameters);
    if (result != 0) {
        std::ostringstream message;
        message << "could not prioritize H3D publication thread: "
                << std::strerror(result);
        throw std::runtime_error(message.str());
    }
#endif
}

static_assert(Bank0Offset + PlaneBytes <= Bank1Offset);
static_assert(Bank1Offset + PlaneBytes <= MappingBytes);
static_assert(
    EngineBFramebufferOffset +
        nds4mister::h3d::EngineBBankCount *
            nds4mister::h3d::EngineBBankStride <= FramebufferOffset);
static_assert(
    FramebufferOffset +
        nds4mister::h3d::FullFrameBankCount *
            nds4mister::h3d::FullFrameBankStride ==
    MappingBytes);

volatile std::sig_atomic_t stop_requested = 0;

void request_stop(int)
{
    stop_requested = 1;
}

[[noreturn]] void system_error(const std::string& operation)
{
    throw std::runtime_error(operation + ": " + std::strerror(errno));
}

std::uint64_t parse_count(const char* text, const char* name)
{
    if (!text || !*text || *text == '-')
        throw std::runtime_error(std::string("invalid ") + name);
    char* end = nullptr;
    errno = 0;
    const auto value = std::strtoull(text, &end, 0);
    if (errno || !end || *end)
        throw std::runtime_error(std::string("invalid ") + name);
    return value;
}

class SingletonLock {
public:
    SingletonLock()
    {
        fd_ = open(
            "/tmp/nds-hybrid-3d-service.lock",
            O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd_ < 0) system_error("open service lock");
        if (flock(fd_, LOCK_EX | LOCK_NB))
            system_error("lock hybrid 3D service");
    }

    SingletonLock(const SingletonLock&) = delete;
    SingletonLock& operator=(const SingletonLock&) = delete;

    ~SingletonLock()
    {
        if (fd_ >= 0) close(fd_);
    }

private:
    int fd_ = -1;
};

class CrashHeaderRegistration {
public:
    explicit CrashHeaderRegistration(Header& header)
    {
        nds4mister::crash::set_arm_crash_shared_header(&header);
    }

    CrashHeaderRegistration(const CrashHeaderRegistration&) = delete;
    CrashHeaderRegistration& operator=(const CrashHeaderRegistration&) = delete;

    ~CrashHeaderRegistration()
    {
        nds4mister::crash::set_arm_crash_shared_header(nullptr);
    }
};

enum class PollResult {
    Empty,
    Applied,
    WaitingForFrameAck,
    Fault,
};

enum class SharedPhase {
    Wait,
    Quiesce,
    FreshSession,
    RestartRequired,
};

// A complete DS 3D plane may legitimately become empty, but an empty raster
// while melonDS still has visible render state is derived output that cannot
// replace the last complete plane without producing a full-layer flash.  An
// authoritative clear (no polygons and transparent clear color) publishes
// immediately.  Otherwise require four consecutive empty renders before
// accepting the clear.  This preserves real scene transitions while rejecting
// the alternating populated/empty pattern that makes moving 3D look transparent.
class PlaneVisibilityFilter {
public:
    bool publish(bool has_alpha, bool expected_alpha)
    {
        if (has_alpha) {
            populated_ = true;
            empty_streak_ = 0;
            return true;
        }
        if (!populated_) return true;
        if (!expected_alpha) {
            populated_ = false;
            empty_streak_ = 0;
            return true;
        }
        if (++empty_streak_ < SuspiciousEmptyLimit) return false;
        populated_ = false;
        empty_streak_ = 0;
        return true;
    }

    void reset()
    {
        populated_ = false;
        empty_streak_ = 0;
    }

private:
    static constexpr unsigned SuspiciousEmptyLimit = 4;
    bool populated_ = false;
    unsigned empty_streak_ = 0;
};

// Catch-up may deliberately discard an obsolete polygon build while keeping
// all architectural GX state. The next renderer result can consequently be
// transparent even though the game did not author a clear. Carry that fact
// into PlaneVisibilityFilter's expected-alpha input until a visible render
// proves recovery. Generations prevent completion of an older asynchronous
// render from clearing a discard that arrived while it was running.
class CatchupVisibilityTaint {
public:
    using Generation = std::uint64_t;

    void reset() noexcept
    {
        current_ = 0;
        recovered_ = 0;
    }

    void mark_discarded() noexcept { ++current_; }

    Generation capture_for_render() const noexcept { return current_; }

    bool expected_alpha(
        Generation generation, bool native_expected_alpha) const noexcept
    {
        return native_expected_alpha || generation > recovered_;
    }

    void complete_render(Generation generation, bool has_alpha) noexcept
    {
        if (has_alpha && generation > recovered_) recovered_ = generation;
    }

    bool active() const noexcept { return current_ > recovered_; }

private:
    Generation current_ = 0;
    Generation recovered_ = 0;
};

using nds4mister::h3d::AdaptiveCatchupBudget;
using nds4mister::h3d::SmoothCatchupPacer;

// Emergency catch-up can omit every 3D raster, but Engine B still produces
// complete images. Give those images a bounded publication opportunity without
// changing the catch-up controller or authorizing incomplete geometry.
class EngineBRefreshPacer {
public:
    static constexpr unsigned Interval = 12;
    void reset() noexcept { skipped_ = 0; }

    bool force(bool budget_skipped, bool geometry_discarded,
               bool snapshot_eligible) noexcept
    {
        if (geometry_discarded) return false;
        if (!budget_skipped) { reset(); return false; }
        if (!snapshot_eligible) return false;
        if (++skipped_ < Interval) return false;
        reset();
        return true;
    }

private:
    unsigned skipped_ = 0;
};

constexpr bool catchup_should_discard_geometry(
    std::uint32_t skip_numerator, std::size_t packet_backlog,
    std::size_t severe_packet_threshold) noexcept
{
    // Frame lead and packet pressure are derived-output problems, never
    // permission to destroy the authoritative polygon build.  A debugger-
    // induced Mario Kart queue spike reached the former emergency watermark
    // and proved that even the last-resort discard can expose a partial plane:
    // one racer keeps alpha nonzero while other racers disappear.  Preserve
    // every geometry command at every pressure tier.  Severe pressure is
    // handled by omitting raster work and repeating the last complete plane.
    (void)skip_numerator;
    (void)packet_backlog;
    (void)severe_packet_threshold;
    return false;
}

constexpr bool obsolete_raster_should_cancel(
    std::uint32_t rendering_frame, std::uint32_t completed_successor_frame,
    std::uint32_t latest_input_frame, bool completion_cooldown,
    std::uint32_t minimum_lead) noexcept
{
    // A single successor arriving while raster N is finishing is ordinary
    // pipelining, not wasted work. Cancel only when authoritative input has
    // reached at least N+2 and a complete successor is already at the replay
    // boundary. After a real cancellation, force one admitted render through
    // completion so a sustained overload cannot starve visible 3D forever.
    if (completion_cooldown || minimum_lead < 2 ||
        completed_successor_frame <= rendering_frame ||
        latest_input_frame < rendering_frame)
        return false;
    return latest_input_frame - rendering_frame >= minimum_lead;
}

bool plane_has_alpha(const std::uint32_t* pixels)
{
    if (!pixels) return false;
    for (std::size_t index = 0; index < PlanePixels; ++index) {
        if (pixels[index] & 0x1f000000u) return true;
    }
    return false;
}

bool copy_plane_row_and_has_alpha(
    std::uint32_t* destination, const std::uint32_t* source,
    std::size_t pixel_count)
{
    if (!destination || !source) return false;
    std::uint32_t pixel_or = 0;
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    auto pixel_or_0 = vdupq_n_u32(0);
    auto pixel_or_1 = vdupq_n_u32(0);
    auto pixel_or_2 = vdupq_n_u32(0);
    auto pixel_or_3 = vdupq_n_u32(0);
    std::size_t index = 0;
    for (; index + 16 <= pixel_count; index += 16) {
        const auto pixels_0 = vld1q_u32(source + index);
        const auto pixels_1 = vld1q_u32(source + index + 4);
        const auto pixels_2 = vld1q_u32(source + index + 8);
        const auto pixels_3 = vld1q_u32(source + index + 12);
        vst1q_u32(destination + index, pixels_0);
        vst1q_u32(destination + index + 4, pixels_1);
        vst1q_u32(destination + index + 8, pixels_2);
        vst1q_u32(destination + index + 12, pixels_3);
        pixel_or_0 = vorrq_u32(pixel_or_0, pixels_0);
        pixel_or_1 = vorrq_u32(pixel_or_1, pixels_1);
        pixel_or_2 = vorrq_u32(pixel_or_2, pixels_2);
        pixel_or_3 = vorrq_u32(pixel_or_3, pixels_3);
    }
    pixel_or_0 = vorrq_u32(pixel_or_0, pixel_or_1);
    pixel_or_2 = vorrq_u32(pixel_or_2, pixel_or_3);
    pixel_or_0 = vorrq_u32(pixel_or_0, pixel_or_2);
    alignas(16) std::uint32_t lanes[4];
    vst1q_u32(lanes, pixel_or_0);
    pixel_or = lanes[0] | lanes[1] | lanes[2] | lanes[3];
    for (; index < pixel_count; ++index) {
        const auto pixel = source[index];
        destination[index] = pixel;
        pixel_or |= pixel;
    }
#else
    for (std::size_t index = 0; index < pixel_count; ++index) {
        const auto pixel = source[index];
        destination[index] = pixel;
        pixel_or |= pixel;
    }
#endif
    return (pixel_or & 0x1f000000u) != 0;
}

bool plane_row_has_alpha(
    const std::uint32_t* source, std::size_t pixel_count)
{
    if (!source) return false;
    std::uint32_t pixel_or = 0;
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
    auto vector_or = vdupq_n_u32(0);
    std::size_t index = 0;
    for (; index + 4 <= pixel_count; index += 4)
        vector_or = vorrq_u32(vector_or, vld1q_u32(source + index));
    alignas(16) std::uint32_t lanes[4];
    vst1q_u32(lanes, vector_or);
    pixel_or = lanes[0] | lanes[1] | lanes[2] | lanes[3];
    for (; index < pixel_count; ++index) pixel_or |= source[index];
#else
    for (std::size_t index = 0; index < pixel_count; ++index)
        pixel_or |= source[index];
#endif
    return (pixel_or & 0x1f000000u) != 0;
}

struct PlaneSample {
    std::uint32_t frame = 0;
    std::uint32_t packet_sequence = 0;
    std::uint32_t polygons = 0;
    std::uint32_t alpha_pixels = 0;
    std::uint16_t alpha_rows = 0;
    std::uint16_t min_x = 0;
    std::uint16_t min_y = 0;
    std::uint16_t max_x = 0;
    std::uint16_t max_y = 0;
    std::uint64_t hash = 0;
};

PlaneSample summarize_plane(
    std::uint32_t frame, std::uint32_t packet_sequence,
    std::uint32_t polygons, const std::uint32_t* pixels)
{
    PlaneSample sample {};
    sample.frame = frame;
    sample.packet_sequence = packet_sequence;
    sample.polygons = polygons;
    sample.min_x = PlaneWidth;
    sample.min_y = PlaneHeight;
    sample.hash = 1469598103934665603ull;
    for (std::uint32_t y = 0; y < PlaneHeight; ++y) {
        bool row_has_alpha = false;
        for (std::uint32_t x = 0; x < PlaneWidth; ++x) {
            const auto pixel = pixels[std::size_t(y) * PlaneWidth + x];
            sample.hash ^= pixel;
            sample.hash *= 1099511628211ull;
            if ((pixel & 0x1f000000u) == 0) continue;
            ++sample.alpha_pixels;
            row_has_alpha = true;
            sample.min_x = std::min<std::uint16_t>(sample.min_x, x);
            sample.min_y = std::min<std::uint16_t>(sample.min_y, y);
            sample.max_x = std::max<std::uint16_t>(sample.max_x, x);
            sample.max_y = std::max<std::uint16_t>(sample.max_y, y);
        }
        sample.alpha_rows += row_has_alpha;
    }
    if (sample.alpha_pixels == 0)
        sample.min_x = sample.min_y = sample.max_x = sample.max_y = 0;
    return sample;
}

// Full paired-frame output is copied from the native compositor before it
// crosses the HPS/FPGA boundary. This bounded diagnostic distinguishes a
// black source region from a later handoff or scanout failure without adding
// a pixel readback path. Four 64-pixel bands expose broad edge loss while
// keeping the postmortem file within MiSTer's log cap. It retains a rolling
// two-second window so a title screen reached after boot replaces startup.
struct FullVideoScreenSample {
    std::array<std::uint16_t, 4> nonblack_pixels {};
    std::array<std::uint8_t, 4> nonblack_rows {};
    std::uint64_t hash = 1469598103934665603ull;
};

using FullVideoScrollLines = std::array<std::uint16_t, PlaneHeight>;

struct FullVideoSample {
    std::uint32_t frame = 0;
    // Capture the display-time BG0 horizontal offset for each source row.
    // A completed frame can be published after later HBlank writes have
    // changed GPU3D::RenderXPos, so one value sampled at publication time
    // cannot identify an incorrectly phased source-side scroll.
    FullVideoScrollLines render_xpos {};
    bool screen_swap = false;
    std::array<FullVideoScreenSample, 2> screen {};
};

FullVideoScreenSample summarize_full_video_screen(const std::uint32_t* pixels)
{
    FullVideoScreenSample sample {};
    for (std::uint32_t y = 0; y < PlaneHeight; ++y) {
        std::array<bool, 4> row_nonblack {};
        for (std::uint32_t x = 0; x < PlaneWidth; ++x) {
            const auto pixel = pixels[std::size_t(y) * PlaneWidth + x];
            sample.hash ^= pixel;
            sample.hash *= 1099511628211ull;
            if ((pixel & 0x00ffffffu) == 0) continue;
            const auto band = x >> 6;
            ++sample.nonblack_pixels[band];
            row_nonblack[band] = true;
        }
        for (std::size_t band = 0; band < row_nonblack.size(); ++band)
            sample.nonblack_rows[band] += row_nonblack[band] ? 1u : 0u;
    }
    return sample;
}

FullVideoSample summarize_full_video(
    std::uint32_t frame, const FullVideoScrollLines& render_xpos,
    bool screen_swap,
    const std::uint32_t* top, const std::uint32_t* bottom)
{
    FullVideoSample sample {};
    sample.frame = frame;
    sample.render_xpos = render_xpos;
    sample.screen_swap = screen_swap;
    sample.screen[0] = summarize_full_video_screen(top);
    sample.screen[1] = summarize_full_video_screen(bottom);
    return sample;
}

SharedPhase inspect_shared_phase(Header& header)
{
    const auto magic = load_acquire(&header.magic);
    if (load_acquire(&header.version) != nds4mister::h3d::Version ||
        load_acquire(&header.header_size) != HeaderSize)
        return SharedPhase::Wait;

    std::uint32_t request = 0;
    if (!nds4mister::h3d::load_counter(
            &header.quiesce_request,
            &header.quiesce_request_reserved, request) ||
        request == 0)
        return SharedPhase::Wait;

    // H3DQ authorizes the replacement service to repair a stale/dirty HPS
    // acknowledgement word.  Do not validate old word15 before classifying
    // this phase; first-use DDR contents are intentionally untrusted.
    if (magic == QuiesceMagic)
        return SharedPhase::Quiesce;
    std::uint32_t acknowledged = 0;
    if (!nds4mister::h3d::load_counter(
            &header.quiesce_ack,
            &header.quiesce_ack_reserved, acknowledged))
        return SharedPhase::Wait;
    if (magic != nds4mister::h3d::Magic || acknowledged != request ||
        load_acquire(&header.fpga_session) == 0)
        return SharedPhase::Wait;

    const auto state = load_acquire(&header.service_state);
    const auto accepted = load_acquire(&header.accepted_session);
    if (state == static_cast<std::uint32_t>(ServiceState::Offline) &&
        accepted == 0)
        return SharedPhase::FreshSession;
    return SharedPhase::RestartRequired;
}

// Read only aligned words from the little-endian cartridge mapping.
static std::uint32_t retail_image_crc(const volatile std::uint32_t* words, std::size_t count)
{
    static constexpr auto table = [] {
        std::array<std::uint32_t, 256> entries{};
        for (unsigned n = 0; n < entries.size(); ++n) {
            auto v = n;
            for (unsigned bit = 0; bit < 8; ++bit)
                v = (v >> 1) ^ ((v & 1u) ? 0xedb88320u : 0u);
            entries[n] = v;
        }
        return entries;
    }();
    std::uint32_t crc = 0xffffffffu;
    for (std::size_t i = 0; i < count; ++i) {
        crc ^= words[i];
        for (unsigned byte = 0; byte < 4; ++byte)
            crc = table[crc & 255] ^ (crc >> 8);
    }
    return ~crc;
}

nds4mister::replay::GameQuerySelection read_cartridge_query_profile(
    const std::string& memory_path)
{
    // The standalone host copies the cartridge to this existing DDR aperture.
    // FPGA cart verification precedes FreshSession; no ROM bytes are changed.
    // Check for a stable header once per fresh session.
    const int fd = ::open(memory_path.c_str(), O_RDONLY | O_SYNC | O_CLOEXEC);
    if (fd < 0) return {};
    void* mapped = ::mmap(nullptr, 4096, PROT_READ, MAP_SHARED, fd, 0x30000000);
    if (mapped == MAP_FAILED) { ::close(fd); return {}; }
    const auto* bytes = static_cast<volatile const std::uint8_t*>(mapped);
    using namespace nds4mister::replay;
    GameQueryHeader previous{};
    auto selected = read_game_query_profile(
        [&](GameQueryHeader& out) {
            nds4mister::h3d::device_barrier();
            for (std::size_t i = 0; i < out.size(); ++i) out[i] = bytes[i];
            nds4mister::h3d::device_barrier();
            previous = out;
            return true;
        });
    ::munmap(mapped, 4096);
    if (selected.identified) {
        const auto& id = selected.identity;
        // Japanese Diamond/Pearl rev 1 lack indexed header fingerprints.
        // Only those two retail-size images use a whole-cartridge check.
        // This part of the cartridge is contiguous in the host DDR aperture.
        const auto expected = japanese_revision_one_crc(id);
        if (expected && previous[0x14] == 10 && previous[16] == '0' && previous[17] == '1') {
            constexpr std::size_t length = 128u << 20;
            void* image = ::mmap(nullptr, length, PROT_READ, MAP_SHARED, fd, 0x30000000);
            if (image != MAP_FAILED) {
                selected.image_crc32 = retail_image_crc(
                    static_cast<const volatile std::uint32_t*>(image), length / 4);
                ::munmap(image, length);
            }
        }
    }
    ::close(fd);
    return selected;
}

bool acknowledge_quiesce(Header& header)
{
    std::uint32_t request = 0;
    if (load_acquire(&header.magic) != QuiesceMagic ||
        load_acquire(&header.version) != nds4mister::h3d::Version ||
        load_acquire(&header.header_size) != HeaderSize ||
        !nds4mister::h3d::load_counter(
            &header.quiesce_request,
            &header.quiesce_request_reserved, request) ||
        request == 0)
        return false;

    // Once acknowledged, remain strictly read-only. Rewriting the same ack
    // in a polling loop could race the FPGA's subsequent header clearing.
    std::uint32_t acknowledged = 0;
    if (nds4mister::h3d::load_counter(
            &header.quiesce_ack,
            &header.quiesce_ack_reserved, acknowledged) &&
        acknowledged == request)
        return true;

    // This is the HPS's final write for the old generation.  The caller must
    // destroy the renderer and stop every other shared-memory writer first.
    nds4mister::h3d::store_counter(
        &header.quiesce_ack, &header.quiesce_ack_reserved, request);
    return load_acquire(&header.magic) == QuiesceMagic &&
        load_acquire(&header.quiesce_request) == request;
}

bool request_fresh_session(Header& header)
{
    if (inspect_shared_phase(header) != SharedPhase::RestartRequired)
        return false;
    // Publishing RestartRequested is a one-shot request.  Until the FPGA
    // answers with H3DQ this process owns no active renderer generation and
    // must remain read-only; repeatedly rewriting the same state would still
    // race an FPGA-side header transition.
    if (load_acquire(&header.service_state) ==
        static_cast<std::uint32_t>(ServiceState::RestartRequested))
        return true;
    store_release(
        &header.service_state,
        static_cast<std::uint32_t>(ServiceState::RestartRequested));
    return true;
}

// A long geometry prefix can consume most of the first query's CPU
// slice. For NSMB let it run under the ordinary intake policy. Keep
// the existing bounded boost for short, synchronous follow-up queries.
constexpr bool useQueryPriority(bool nsmb, std::size_t count, unsigned minimum)
{
    return count > minimum && (!nsmb || count <= 128u);
}

// NSMB sends four consecutive matrix fences per castle update. Keep the
// ordinary intake poll running briefly after each of the first three fast
// replies. Never bypass session checks, packet order, or backpressure.
// This state belongs to the intake thread, including its reset on restart.
class MatrixReplyBurst {
    using Clock = std::chrono::steady_clock;
    Clock::time_point deadline_{};
    std::uint32_t frame_ = 0;
    unsigned count_ = 0;
    unsigned retries_ = 0;
    unsigned tailRecords_ = 0;
    bool countingTail_ = false;
    bool heavyTail_ = false;
    unsigned earlyPackets_ = 0;
    bool shortPoll_ = false;
public:
    void disarm() noexcept { retries_ = 0; }
    // Measure records after the fourth matrix reply through SWAP. The
    // count is only a scheduling hint for the next group of queries.
    bool earlyPoll() const noexcept { return shortPoll_; }
    // Longer tails need a head start only when the two full packets
    // have already consumed much of the visible scan. The consumer
    // checks for a committed fence before entering its bounded scope.
    void noteLine(unsigned line) noexcept { lastLine_ = line; }
    // A single full packet can also precede the player query in
    // geometry-heavy rooms. Leave its copy at ordinary priority.
    bool onePacketTail() const noexcept {
        return shortPoll_ && earlyPackets_==1 && lastLine_>=64u && lastLine_<192u;
    }
    bool twoPacketTail() const noexcept {
        return shortPoll_ && earlyPackets_==2 &&
            (middleTail_ || (lastLine_ >= 64u && lastLine_ < 192u));
    }
private:
    unsigned lastLine_ = 0;
    bool middleTail_ = false;
public:
    void endEarlyPoll() noexcept { shortPoll_ = false; }
    void finishPacket(unsigned records, bool replied, bool swap) noexcept {
        shortPoll_ = false;
        if (swap) earlyPackets_ = 0;
        else if (replied || records != 1024) earlyPackets_ = 2;
        else if (earlyPackets_ < 2) {
            ++earlyPackets_;
            shortPoll_ = heavyTail_;
        }
        if (replied) {
            tailRecords_ = 0;
            countingTail_ = count_ == 4;
        } else if (countingTail_ && tailRecords_ <= 2048) {
            tailRecords_ += records;
        }
        if (swap) {
            heavyTail_ = countingTail_ && tailRecords_ > 1024;
            middleTail_ = heavyTail_ && tailRecords_ <= 2048;
            countingTail_ = false;
        }
    }
    // With four transforms batched and material vectors local, the one
    // remaining reply may follow two full input packets. Extend only the
    // existing bounded validation scope in that case, up to half a packet.
    bool combinedQuery(std::uint32_t frame, std::size_t records, unsigned minimum) const noexcept {
        return heavyTail_ && earlyPackets_ == 2 && frame_ != frame &&
               records > 128u && records <= 512u && records > minimum;
    }
    bool ordinaryFollowUp(std::uint32_t frame) const noexcept {
        return heavyTail_ && frame_ == frame && count_ > 0 && count_ < 4;
    }
    void reply(std::uint32_t frame, Clock::time_point now, bool four = false) noexcept
    {
        if (frame_ != frame) { frame_ = frame; count_ = 0; }
        if (four) count_ = 4;
        else if (count_ < 4) ++count_;
        retries_ = count_ < 4 ? 48u : 0u;
        deadline_ = now + std::chrono::microseconds(160);
    }
    bool retry(Clock::time_point now) noexcept
    {
        if (retries_ == 0 || now >= deadline_) { disarm(); return false; }
        --retries_;
        return true;
    }
};

// Black and White submit short readback runs when walking between houses.
// After a settled short reply, check immediately for the next packet.
// Each attempt returns through the regular session and capacity gates.
class FieldReplyPoll {
    using Clock = std::chrono::steady_clock;
    Clock::time_point deadline_{};
    unsigned remaining_ = 0;
public:
    void disarm() noexcept { remaining_ = 0; }
    void reply(std::size_t records, Clock::time_point now) noexcept {
        remaining_ = records >= 16 && records <= 22 ? 24u : 0u;
        deadline_ = now + std::chrono::microseconds(72);
    }
    bool retry(Clock::time_point now) noexcept {
        if (!remaining_ || now >= deadline_) { disarm(); return false; }
        --remaining_;
        return true;
    }
};

// Private snapshot readback for BLDY. This register is write-only on the
// DS. At VBlank the replay worker already knows both effective coefficients.
// Publish one coherent sample per frame. No per-frame file I/O or locking.
class SlotFadeMirror {
    static constexpr const char* path = "/tmp/nds-standalone/slot-effects";
    std::uint32_t* page = nullptr;
public:
    // The final word belongs to the host. A checkpoint copies VRAM while
    // both guest CPUs are in their interrupt handlers. Continue replay and
    // rendering normally, but present neither plane from a mixed picture.
    std::uint32_t first_line = 0;
    std::uint32_t last_seen = 0;
    bool rebuild_3d = false;
    bool reject_pair = false;
    std::uint32_t display_token() const noexcept {
        if (!page) return 0;
        const auto token = __atomic_load_n(page + 18, __ATOMIC_ACQUIRE);
        if (!(token & 1u)) return token;
        // A dead host must never leave the output held indefinitely.
        const auto owner = static_cast<pid_t>(token >> 3);
        if (owner <= 1 || (::kill(owner, 0) != 0 && errno == ESRCH)) return 0;
        return token;
    }
    void first_scanline() noexcept {
        first_line = display_token();
        if (first_line != last_seen) {
            // The first complete post-load picture can still contain the
            // preceding 3D buffer. Its swap supplies the next picture.
            rebuild_3d = (first_line & 3u) == 2u;
            last_seen = first_line;
        }
        reject_pair = (first_line & 1u) || rebuild_3d;
    }
    bool hide_pair() noexcept {
        const auto final_line = display_token();
        if (final_line != first_line) {
            last_seen = final_line;
            rebuild_3d = (final_line & 3u) == 2u;
            return true;
        }
        rebuild_3d = false;
        return reject_pair;
    }
    SlotFadeMirror() {
        char tmp[] = "/tmp/nds-standalone/slot-effects.XXXXXX";
        const int fd = ::mkstemp(tmp);
        if (fd < 0) return;
        if (::ftruncate(fd, 76) == 0) {
            void* m = ::mmap(nullptr, 76, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (m != MAP_FAILED) {
                page = static_cast<std::uint32_t*>(m);
                page[1] = static_cast<std::uint32_t>(::getpid());
                if (::rename(tmp, path) != 0) {
                    ::munmap(page,76);
                    page = nullptr;
                }
            }
        }
        ::close(fd);
        if (!page) ::unlink(tmp);
    }
    SlotFadeMirror(const SlotFadeMirror&) = delete;
    SlotFadeMirror& operator=(const SlotFadeMirror&) = delete;
    ~SlotFadeMirror() {
        if (page) {
            __atomic_store_n(page,0u,__ATOMIC_RELAXED);
            ::munmap(page,76);
            ::unlink(path);
        }
    }
    template<class Engine, class Geometry> void publish(const Engine& a,const Engine& b,const Geometry& gx) {
        if (!page) return;
        // The reader checks the sequence before and after the sample.
        // Invalidate the leading word while updating and release it last.
        const std::uint32_t sequence = page[17] + 1;
        __atomic_store_n(page,0u,__ATOMIC_SEQ_CST);
        page[2] = 0x53450000u | (b.EVY << 8) | a.EVY;
        for(unsigned i=0;i<4;i++) {
            page[3+i] = a.BGXPos[i] | (std::uint32_t(a.BGYPos[i]) << 16);
            page[7+i] = b.BGXPos[i] | (std::uint32_t(b.BGYPos[i]) << 16);
        }
        // Write-only registers used for edge marking and the clear plane.
        // Capture the live settings, not a previously rendered polygon list.
        std::memcpy(page + 11, gx.EdgeTable, 16);
        page[15] = gx.ClearAttr1;
        page[16] = gx.ClearAttr2;
        page[17] = sequence;
        __atomic_store_n(page,sequence,__ATOMIC_RELEASE);
    }
};
// Isolated, cartridge-specific display list replay. The loader materializes
// the original normalized words in verified unused space of the virtual ROM.
class FieldLists {
    using Record = frame_packet::Record;
    using Kind = frame_packet::RecordKind;
    // One verified cartridge layout per renderer session. The Johto
    // table fits inside the same storage and uses its own payload CRC.
    static constexpr unsigned JohtoCount = 41;
    unsigned table_bytes_ = 107140, count_ = 97, crc_ = 422285718u;
    // Each session loads exactly one authenticated model table. A token
    // carries an eight-bit index. Keep the table capacity separate from
    // the original Black and White model count.
    static constexpr unsigned Count = 192;
    static constexpr unsigned UnovaCount = 97;
    unsigned max_records_ = 512;
    bool black2_ = false;
    static constexpr unsigned MaxExpanded = 16384;
    static constexpr unsigned Magic = 0x314c4755;
    static constexpr unsigned Tag = 0xd549a500;
    std::array<std::vector<Record>,Count> lists_;
    std::vector<Record> work_;
    struct Slice { unsigned start, size, events, model = Count; };
    std::vector<Slice> slices_;
    std::array<unsigned,Count> prefix_events_{};
    unsigned hits_ = 0;
    bool ready_ = false;
    bool nsmb_shapes_ = false;
    static constexpr unsigned StageShapes = 16;
    std::array<unsigned,StageShapes> final_restore_ {};
    std::array<unsigned,StageShapes> final_scale_ {};
    using ShapeWord = std::array<std::uint32_t,2>;
    std::array<std::vector<ShapeWord>,StageShapes> decoded_;


    static bool token(unsigned cmd, unsigned arg) {
        return cmd==0x20 && (arg & 0xffffff00u)==Tag;
    }
    static bool hasRef(const Record& r) {
        if (frame_packet::record_kind(r)==Kind::GxCommand)
            return r.metadata==0x2001u && !r.address_or_aux && !(r.data>>32) && token(0x20,static_cast<unsigned>(r.data));
        if (frame_packet::record_kind(r)!=Kind::GxPacked) return false;
        for (unsigned j=0;j<3;++j)
            if (token(frame_packet::packed_gx_tag(r,j),frame_packet::packed_gx_data(r,j))) return true;
        return false;
    }
public:
    // A complete field shape has no matrix operations. BEGIN latches the
    // current polygon attributes. No query can observe its internal vertices.
    // Check command grammar once before using the shorter prefix path.
    static unsigned prefix_events(const std::vector<Record>& list) {
        bool inside=false, pair=false;
        unsigned events=0, starts=0;
        for (const auto& r:list) {
            const bool packed=frame_packet::record_kind(r)==Kind::GxPacked;
            if (!packed && (frame_packet::record_kind(r)!=Kind::GxCommand ||
                r.address_or_aux || (r.data>>32) || (r.metadata>>16))) return 0;
            for (unsigned i=0;i<(packed?3u:1u);++i) {
                const unsigned c=packed ? frame_packet::packed_gx_tag(r,i) : frame_packet::record_tag(r);
                ++events;
                if (pair && c!=0x23) return 0;
                if (!c) continue;
                if (c==0x40 && !inside) {inside=true;++starts;}
                else if (c==0x41 && inside) inside=false;
                else if (inside && c>=0x21 && c<=0x28) pair^=c==0x23;
                else return 0;
            }
        }
        return starts && !inside && !pair ? events : 0;
    }
    bool active() const { return ready_; }
    bool originalScheduling() const { return ready_ && !black2_; }
    bool johto() const { return ready_ && count_==JohtoCount; }
    std::size_t next_slice(unsigned i) const {
        return i<slices_.size() ? slices_[i].start : std::size_t(-1);
    }
    const Slice& slice(unsigned i) const { return slices_[i]; }
    bool install(const std::uint8_t* bytes, std::size_t size) {
        ready_=false;
        if (size!=table_bytes_) return false;
        auto word=[&](std::size_t pos) {
            std::uint32_t n;
            std::memcpy(&n,bytes+pos,4);
            return n;
        };
        if (word(0)!=Magic || word(4)!=count_ || word(8)!=table_bytes_-16 ||
            word(12)!=crc_ || nds4mister::replay::game_query_crc32(bytes+16,size-16)!=word(12))
            return false;
        std::size_t pos=16;
        for (unsigned i=0;i<count_;++i) {
            auto& list=lists_[i];
            if (pos+4>size) return false;
            const unsigned n=word(pos);pos+=4;
            if (!n || n>max_records_ || size-pos<n*sizeof(Record)) return false;
            list.resize(n);
            std::memcpy(list.data(),bytes+pos,n*sizeof(Record));pos+=n*sizeof(Record);
            prefix_events_[i]=prefix_events(list);
        }
        return ready_=(pos==size);
    }
    // The query prefix tracks matrix and polygon state only. In these
    // complete lists no command stores a matrix or observes the intermediate
    // restores. Full replay still receives the original geometry.
    bool indexShapes() {
        if (count_>final_restore_.size()) return false;
        for (unsigned i=0;i<count_;++i) {
            unsigned events=0, restore=32, scaleWords=0;
            final_scale_[i]=0;
            auto& decoded = decoded_[i];
            decoded.clear();
            decoded.reserve(lists_[i].size()*3);
            bool begin=false, half=false;
            for (const auto& record: lists_[i]) {
                const bool packed=frame_packet::record_kind(record)==Kind::GxPacked;
                if (!packed && frame_packet::record_kind(record)!=Kind::GxCommand) return false;
                for (unsigned j=0;j<(packed?3u:1u);++j) {
                    const auto tag=packed?frame_packet::packed_gx_tag(record,j):frame_packet::record_tag(record);
                    const auto arg=packed?frame_packet::packed_gx_data(record,j):unsigned(record.data);
                    ++events;
                    if ((half && tag!=0x23) || (scaleWords && tag!=0x1b)) return false;
                    decoded.push_back({arg,static_cast<std::uint32_t>(tag)});
                    switch (tag) {
                    case 0x14:
                        if (arg>30) return false;
                        restore=arg;
                        final_scale_[i]=0;
                        break;
                    case 0x1b:
                        // In the stage lists each SCALE is an entire XYZ
                        // triplet after a restore. No intervening matrix
                        // stores or reads are allowed by this grammar.
                        if (i<9 || restore>30) return false;
                        if (!scaleWords) {
                            if (final_scale_[i]) return false;
                            final_scale_[i]=events-1;
                        }
                        scaleWords=(scaleWords+1)%3;
                        break;
                    case 0x40: begin=true; break;
                    case 0x23: half=!half; break;
                    case 0x21: case 0x22: case 0x24: case 0x25: case 0x26:
                    case 0x27: case 0x28: case 0x41: break;
                    default: return false;
                    }
                }
            }
            if (half || scaleWords || !begin) return false;
            prefix_events_[i]=events;
            final_restore_[i]=restore;
        }
        nsmb_shapes_=true;
        return true;
    }
    template<class Prefix>
    void applyShapePrefix(unsigned i, Prefix& prefix) const {
        prefix.command(0x40,0);
        if (final_restore_[i]<31) prefix.command(0x14,final_restore_[i]);
        // The final scale is live until the next transform. Earlier
        // restores and scales still execute in full on the draw thread.
        if (const auto scale=final_scale_[i])
            for (unsigned j=0;j<3;++j) prefix.command(0x1b,decoded_[i][scale+j][0]);
    }
    const ShapeWord* shapeWords(unsigned i) const {
        return nsmb_shapes_ && i<count_ && decoded_[i].size()==prefix_events_[i] ?
            decoded_[i].data() : nullptr;
    }
    bool loadBones(const std::string& path, unsigned player) {
        if (player==StageShapes) {
            count_=StageShapes; table_bytes_=79200; crc_=2498254914u; max_records_=768;
        } else if (player==9) {
            count_=9; table_bytes_=47396; crc_=774906067u; max_records_=768;
        } else if (player==5) {
            count_=5; table_bytes_=30260; crc_=2494170892u; max_records_=768;
        } else {
            count_=3; table_bytes_=8716; crc_=3328130304u;
        }
        const int fd=::open(path.c_str(),O_RDONLY | O_SYNC | O_CLOEXEC);
        if (fd<0) return false;
        void* base=::mmap(nullptr,table_bytes_,PROT_READ,MAP_SHARED,fd,0x32140000);
        ::close(fd);
        if (base==MAP_FAILED) return false;
        auto* ptr=static_cast<volatile const std::uint32_t*>(base);
        nds4mister::h3d::device_barrier();
        const auto marker=ptr[0];
        std::vector<std::uint32_t> data;
        if (marker==Magic) {
            data.resize(table_bytes_/4);
            for (unsigned i=0;i<data.size();++i) data[i]=ptr[i];
        }
        nds4mister::h3d::device_barrier();
        ::munmap(base,table_bytes_);
        if (marker!=Magic) return false;
        if (!install(reinterpret_cast<const std::uint8_t*>(data.data()),table_bytes_)) return false;
        std::fprintf(stderr,"FIELD_LISTS ready=%u\n",count_);
        return indexShapes();
    }
    // All supported regions reproduce the same tables for each game.
    // Use verified cartridge padding at 288 MiB in English or 384 MiB
    // elsewhere. The original Center models remain first in White 2.
    enum class Outdoor { None, Black2, White2 };
    void configure(bool johto, bool center, Outdoor outdoor=Outdoor::None) {
        ready_=false;
        black2_=outdoor==Outdoor::Black2;
        max_records_=outdoor==Outdoor::None ? 512u : 855u;
        if (black2_) {
            count_=75u; table_bytes_=117676u; crc_=3782824595u;
        } else if (outdoor==Outdoor::White2) {
            count_=102u; table_bytes_=164984u; crc_=2443196802u;
        } else {
            count_=center ? 27u : johto ? JohtoCount : UnovaCount;
            table_bytes_=center ? 47324u : johto ? 53236u : 107140u;
            crc_=center ? 3264129928u : johto ? 3387360326u : 422285718u;
        }
    }
    bool load(const std::string& path, bool johto=false, bool center=false,
              bool regional_center=false, Outdoor outdoor=Outdoor::None) {
        if (johto && center) return false;
        if (outdoor!=Outdoor::None && !center) return false;
        configure(johto,center,outdoor);
        const int fd=::open(path.c_str(),O_RDONLY | O_SYNC | O_CLOEXEC);
        if (fd<0) return false;
        void* base=::mmap(nullptr,table_bytes_,PROT_READ,MAP_SHARED,fd,center ? (regional_center ? 0x2b000000 : 0x25000000) : johto ? 0x37f00000 : 0x3d000000);
        ::close(fd);
        if (base==MAP_FAILED) return false;
        auto* ptr=static_cast<volatile const std::uint32_t*>(base);
        nds4mister::h3d::device_barrier();
        const auto marker=ptr[0];
        std::vector<std::uint32_t> data;
        if (marker==Magic) {
            data.resize(table_bytes_/4);
            for (unsigned i=0;i<data.size();++i) data[i]=ptr[i];
        }
        nds4mister::h3d::device_barrier();
        ::munmap(base,table_bytes_);
        if (marker!=Magic) return true; // ordinary game image
        if (!install(reinterpret_cast<const std::uint8_t*>(data.data()),table_bytes_)) return false;
        std::fprintf(stderr,"FIELD_LISTS ready=%u\n",count_);
        return true;
    }
    // The replay worker owns each published set of links. Only the
    // read-only model table is shared with intake for the session.
    static constexpr unsigned NoModel = Count;
    struct Link { unsigned position, id; };
    using Links = std::vector<Link>;
    const std::vector<Record>& model(unsigned id) const { return lists_[id]; }
    unsigned model_events(unsigned id) const { return prefix_events_[id]; }
    bool expand(std::vector<Record>& packet, Links* links=nullptr) {
        if (links) links->clear();
        std::size_t omitted = 0;
        slices_.clear();
        if (!ready_) return true;
        std::size_t first=0;
        while (first<packet.size() && !hasRef(packet[first])) ++first;
        if (first==packet.size()) return true;
        if (packet.size()>MaxExpanded) return false;
        work_.clear();
        work_.insert(work_.end(),packet.begin(),packet.begin()+first);
        for (auto it=packet.begin()+first;it!=packet.end();++it) {
            const auto& r=*it;
            if (!hasRef(r)) {
                if (!links && !nsmb_shapes_) {
                    if (work_.size()+omitted>=MaxExpanded) return false;
                    work_.push_back(r);
                    continue;
                }
                // NSMB shapes and linked field references sit among ordinary
                // matrix/texture traffic. Copy each ordinary span in one go.
                auto end=it+1;
                while (end!=packet.end() && !hasRef(*end)) ++end;
                if (std::size_t(end-it)>MaxExpanded-work_.size()-omitted) return false;
                work_.insert(work_.end(),it,end);
                it=end-1;
                continue;
            }
            const bool packed=frame_packet::record_kind(r)==Kind::GxPacked;
            for (unsigned i=0;i<(packed?3u:1u);++i) {
                const auto q=packed?frame_packet::unpack_gx_command(r,i):r;
                if (!hasRef(q)) {
                    if (work_.size()+omitted>=MaxExpanded) return false;
                    work_.push_back(q);
                    continue;
                }
                const auto id=unsigned(q.data)&255;
                // Keep the original expansion bound even for references.
                if (id>=count_ || lists_[id].size()>MaxExpanded-work_.size()-omitted) return false;
                if ((hits_++ & 8191)==0) std::fprintf(stderr,"FIELD_LISTS references=%u\n",hits_);
                if (links && prefix_events_[id]) {
                    links->push_back({unsigned(work_.size()),id});
                    slices_.push_back({unsigned(work_.size()),1,prefix_events_[id],id});
                    work_.push_back(q);
                    omitted += lists_[id].size()-1;
                    continue;
                }
                if (prefix_events_[id])
                    slices_.push_back({unsigned(work_.size()),unsigned(lists_[id].size()),prefix_events_[id],nsmb_shapes_ ? id : NoModel});
                work_.insert(work_.end(),lists_[id].begin(),lists_[id].end());
            }
        }
        packet.swap(work_);
        return true;
    }
};

// Static Phantom Hourglass map geometry. Only the temporary cartridge receives
// substitutions. Unrecognized lists, animated objects and queries are untouched.
namespace phantom_geo {
using Word = std::uint32_t;
using Bytes = std::vector<std::uint8_t>;
constexpr Word Magic=0x31474850u, Token=0xd54a0000u, RestoredBytes=256;
constexpr unsigned MaxMaps=512, MaxModels=4096, MaxInput=16u<<20;
inline Word le(const std::uint8_t* p) {
    Word v;
    std::memcpy(&v,p,4);
    return v;
}
inline Word checksum(const std::uint8_t* data, std::size_t n) {
    static const auto lut=[] {
        std::array<Word,256> t{};
        for (Word a=0; a<t.size(); ++a) {
            Word v=a;
            for (unsigned i=0; i<8; ++i)
                v=(v>>1)^((v&1) ? 0xedb88320u : 0);
            t[a]=v;
        }
        return t;
    }();
    Word crc=~0u;
    for (std::size_t i=0; i<n; ++i)
        crc=(crc>>8)^lut[(crc^data[i])&255];
    return ~crc;
}
struct Four { Word a,b,c,d; };
static_assert(sizeof(Four)==16);
struct Reader {
    const Bytes& bytes;
    std::size_t pos=0;
    bool next(void* p, std::size_t n) {
        if (n>bytes.size()-pos) return false;
        std::memcpy(p,bytes.data()+pos,n);
        pos+=n;
        return true;
    }
    bool take(Four& w){return next(&w,sizeof w);}
};
static bool unpack(const std::uint8_t* p,unsigned n,Bytes& dst,unsigned want) {
    // Map object models are uncompressed Nitro archives. Accept only exact extents.
    if (n>=32 && n<=0x100000u && n==want && le(p)==0x4352414eu && le(p+8)==n) {
        dst.assign(p,p+n);
        return true;
    }
    if (n<4 || le(p)!=(16u|(want<<8)) || want>0x100000 || want<32) return false;
    dst.resize(want);
    unsigned in=4, out=0;
    while(out<want) {
        if(in>=n)return false;
        unsigned mask=p[in++];
        for(unsigned bit=128;bit && out<want;bit>>=1) {
            if(in>=n)return false;
            unsigned a=p[in++];
            if(!(mask&bit)) {dst[out++]=a; continue;}
            if(in>=n)return false;
            unsigned back=1+((a&15)<<8)+p[in++], length=(a>>4)+3;
            if(back>out || length>want-out)return false;
            for(unsigned j=0;j<length;++j,++out) dst[out]=dst[out-back];
        }
    }
    return true;
}
static bool map_ok(Four m,Word last,Word end) {
    return m.a>=last && m.a<end && m.b>=16 && m.b<=0x100000 &&
           m.b<=end-m.a && m.c>=32 && m.c<=0x100000 &&
           m.d>0 && m.d<=512 && ((m.a|m.b)&3u)==0;
}
static bool shape_ok(Four s,unsigned n) {
    return s.a<n && s.b>=s.a+16 && s.b<n && s.c>=RestoredBytes &&
           s.c<=n-s.b && ((s.a|s.b|s.c)&3u)==0;
}
static int pack10(const uint8_t *src,int len,uint8_t *dest,int cap,int depth){
 if(len<=0||len>0xffffff||cap<4+len+(len+7)/8||depth<=0)return -1;
 std::array<int,16384> first;first.fill(-1);
 std::array<int,4096> older;
 auto hash=[&](int p){return ((src[p]*251u+src[p+1])*251u+src[p+2])&16383u;};
 dest[0]=16;dest[1]=len;dest[2]=len>>8;dest[3]=len>>16;
 int p=0,o=4;
 while(p<len){
  int marker=o++;dest[marker]=0;
  for(int mask=128;p<len&&mask;mask>>=1){
   int best=0,ref=0,last=std::min(18,len-p);
   if(last>=3){
    int cnt=depth;
    for(int prev=first[hash(p)];prev>=0 && p-prev<=4096 && cnt-->0;prev=older[prev&4095]){
     if(p-prev<2||src[prev+best]!=src[p+best])continue;
     int k=0;while(k<last&&src[prev+k]==src[p+k])++k;
     if(k>best){best=k;ref=prev;if(k==last)break;}
    }
   }
   if(best>=3){int delta=p-ref-1;dest[marker]|=mask;dest[o++]=((best-3)<<4)|(delta>>8);dest[o++]=delta;}
   else{dest[o++]=src[p];best=1;}
   while(best--){
    if(p+2<len){int key=hash(p);older[p&4095]=first[key];first[key]=p;}++p;
   }
  }
 }
 return o;
}

// One invocation on a cold load. The parent checks full input and output SHA-256.
static int prepare() {
    Bytes input;
    std::array<std::uint8_t,16384> chunk{};
    while(auto n=std::fread(chunk.data(),1,chunk.size(),stdin)) {
        if(input.size()+n>MaxInput)return 2;
        input.insert(input.end(),chunk.begin(),chunk.begin()+n);
    }
    if(std::ferror(stdin))return 2;
    Reader read{input};
    Four h{};
    if(!read.take(h)||h.a!=Magic||!h.b||h.b>MaxMaps||!h.c||h.c>MaxModels)return 2;
    std::size_t start=(1+h.b+h.c)*sizeof(Four);
    if(start>=input.size())return 2;
    std::size_t from=start;
    Bytes table,plain,packed;
    auto append=[&](const void* p,unsigned n) {
        auto* b=static_cast<const std::uint8_t*>(p);
        table.insert(table.end(),b,b+n);
    };
    table.reserve(start+RestoredBytes*h.c);
    append(&h,sizeof h);
    unsigned id=0,last=512;
    for(unsigned i=0;i<h.b;++i) {
        Four m{};
        if(!read.take(m)||!map_ok(m,last,h.d)||m.b>input.size()-from)return 2;
        if(!unpack(input.data()+from,m.b,plain,m.c))return 2;
        last=m.a+m.b;
        from+=m.b;
        append(&m,sizeof m);
        for (unsigned k=0;k<m.d;++k) {
            Four s{};
            if(!read.take(s)||!shape_ok(s,m.c)||id>=h.c)return 2;
            auto *tag=plain.data()+s.a,*data=plain.data()+s.b;
            if(le(tag)!=0x00100000u || le(tag+8)!=s.b-s.a || le(tag+12)!=s.c ||
               checksum(data,s.c)!=s.d)return 2;
            append(&s,sizeof s);
            append(data,RestoredBytes);
            Word n=8, pair[2]={32,Token|id++};
            std::memcpy(tag+12,&n,4);
            std::memset(data,0,RestoredBytes);
            std::memcpy(data,pair,8);
        }
        if(m.b==m.c && le(input.data()+from-m.b)==0x4352414eu) {
            if(std::fwrite(plain.data(),1,m.b,stdout)!=m.b)return 3;
            continue;
        }
        packed.resize(std::max(m.b,2*m.c+16));
        int sz=pack10(plain.data(),m.c,packed.data(),packed.size(),96);
        if(sz<=0 || unsigned(sz)>m.b)return 2;
        std::fill(packed.begin()+sz,packed.begin()+m.b,0);
        if(std::fwrite(packed.data(),1,m.b,stdout)!=m.b)return 3;
    }
    if(id!=h.c || read.pos!=start || from!=input.size())return 2;
    if(std::fwrite(table.data(),1,table.size(),stdout)!=table.size())return 3;
    return std::fflush(stdout)==0 ? 0:3;
}
struct Profile { Word header, start, size, digest; };
constexpr Profile Profiles[]={
    {0xd9eace40u, 0x03e50000u, 750816u, 0x4cc87118u},
    {0x55ad1cdfu, 0x0449c000u, 755744u, 0xa1e10260u},
    {0x56565e54u, 0x037af000u, 745536u, 0xd7d640a7u},
    {0xa5496126u, 0x03785000u, 746640u, 0xcf96d716u}
};
class Mapping {
    void* base_=MAP_FAILED;
    std::size_t len_=0;
public:
    Mapping(const std::string& path,Word length):len_(length) {
        int fd=::open(path.c_str(),O_RDONLY|O_SYNC|O_CLOEXEC);
        if(fd<0)return;
        base_=::mmap(nullptr,len_,PROT_READ,MAP_SHARED,fd,0x30000000);
        ::close(fd);
    }
    Mapping(const Mapping&)=delete;
    Mapping& operator=(const Mapping&)=delete;
    ~Mapping(){if(base_!=MAP_FAILED)::munmap(base_,len_);}
    bool read(Word addr,Word size,Bytes& out)const {
        if(base_==MAP_FAILED || (addr|size)%4 || addr>len_ || size>len_-addr)return false;
        out.resize(size);
        const auto* p=static_cast<volatile const Word*>(base_)+addr/4;
        nds4mister::h3d::device_barrier();
        for(unsigned j=0;j<size;j+=4){
            Word x=*p++;
            std::memcpy(out.data()+j,&x,4);
        }
        nds4mister::h3d::device_barrier();
        return true;
    }
};
class Models {
    using Record=frame_packet::Record;
    using Kind=frame_packet::RecordKind;
    using List=std::vector<Record>;
    std::vector<List> models_;
    List work_;
    // Intake ranges last for a single packet. Only the immutable model table
    // is shared with replay. The packet owns its indices until it is retired.
    struct Range { std::size_t start, count; unsigned events, id; };
    std::vector<Range> ranges_;
    std::vector<unsigned> events_;
    unsigned hits_=0;
    static constexpr unsigned MaxExpansion=262144;
    static bool commands(const std::uint8_t* data,unsigned n,List& list) {
        if(n%4 || n<8 || n>64*1024)return false;
        Record group[3]{};
        unsigned pending=0;
        auto emit=[&](Word tag,Word value) {
            group[pending++]={1u|(tag<<8),0,value};
            if(pending==3) {
                list.push_back(frame_packet::pack_gx_commands(group[0],group[1],group[2]));
                pending=0;
            }
        };
        unsigned at=0;
        while(at<n) {
            Word batch=le(data+at); at+=4;
            if(!batch)emit(0,0);
            for(unsigned i=0;i<4;++i){
                unsigned op=(batch>>(8*i))&255;
                if(!op)continue;
                if(op==0x41){emit(op,0);continue;}
                if(op!=0x40 && (op<0x21 || op>0x28))return false;
                for(unsigned j=0;j<(op==0x23 ? 2u : 1u);++j){
                    if(at>=n)return false;
                    emit(op,le(data+at));at+=4;
                }
            }
        }
        for(unsigned i=0;i<pending;++i)list.push_back(group[i]);
        unsigned events=FieldLists::prefix_events(list);
        return events && events<=6144;
    }
    static bool is_token(unsigned tag,Word value) {
        return tag==0x20 && (value&0xfffff000u)==Token;
    }
    static bool tagged(const Record& r){
        if(frame_packet::record_kind(r)==Kind::GxCommand)
            return r.metadata==0x2001u && !r.address_or_aux && !(r.data>>32) && is_token(32,Word(r.data));
        if(frame_packet::record_kind(r)!=Kind::GxPacked)return false;
        for(unsigned j=0;j<3;++j)
            if(is_token(frame_packet::packed_gx_tag(r,j),frame_packet::packed_gx_data(r,j)))return true;
        return false;
    }
public:
    bool active()const{return !models_.empty();}
    bool load(const std::string& path, Word header) {
        models_.clear();ranges_.clear();events_.clear();hits_=0;
        const Profile* profile=nullptr;
        for(const auto& v:Profiles)if(v.header==header)profile=&v;
        if(!profile)return true;
        const auto& prof=*profile;
        Mapping rom(path,prof.start+prof.size);
        Bytes table;
        if(!rom.read(prof.start,4,table))return false;
        if(le(table.data())!=Magic)return true;
        if(!rom.read(prof.start,prof.size,table) || checksum(table.data(),prof.size)!=prof.digest)return false;
        Reader r{table};
        Four h{};
        if(!r.take(h)||h.a!=Magic||h.b>MaxMaps||!h.b||!h.c||h.c>MaxModels||h.d!=prof.start)return false;
        std::vector<List> decoded(h.c);
        Bytes plain,raw;
        unsigned last=512,id=0;
        std::size_t records=0;
        for(unsigned i=0;i<h.b;++i) {
            Four m{};
            if(!r.take(m)||!map_ok(m,last,h.d)||!rom.read(m.a,m.b,raw)||!unpack(raw.data(),m.b,plain,m.c))return false;
            last=m.a+m.b;
            for(unsigned j=0;j<m.d;++j){
                Four s{};
                if(!r.take(s)||!shape_ok(s,m.c)||id>=h.c)return false;
                auto *tag=plain.data()+s.a,*data=plain.data()+s.b;
                if(le(tag)!=0x00100000u||le(tag+8)!=s.b-s.a||le(tag+12)!=8||
                   le(data)!=32||le(data+4)!=(Token|id))return false;
                if(!r.next(data,RestoredBytes)||checksum(data,s.c)!=s.d||!commands(data,s.c,decoded[id]))return false;
                records+=decoded[id].size();
                if(records>1024*1024)return false;
                ++id;
            }
        }
        if(id!=h.c || r.pos!=table.size())return false;
        for(const auto& list:decoded)events_.push_back(FieldLists::prefix_events(list));
        models_.swap(decoded);
        std::fprintf(stderr,"PHANTOM_GEOMETRY maps=%u shapes=%u records=%zu\n",h.b,id,records);
        return true;
    }
    std::size_t start(unsigned i) const {
        return i<ranges_.size()?ranges_[i].start:std::size_t(-1);
    }
    const Range& range(unsigned i) const { return ranges_[i]; }
    const List& model(unsigned id) const { return models_[id]; }
    unsigned model_events(unsigned id) const { return events_[id]; }
    bool expand(List& packet,FieldLists::Links* links=nullptr) {
        if(links)links->clear();
        std::size_t omitted=0;
        ranges_.clear();
        if(!active())return true;
        auto at=std::find_if(packet.cbegin(),packet.cend(),tagged);
        if(at==packet.cend())return true;
        if(packet.size()>MaxExpansion)return false;
        work_.assign(packet.cbegin(),at);
        for(;at!=packet.cend();++at){
            const auto& rec=*at;
            if(!tagged(rec)){
                if(work_.size()+omitted>=MaxExpansion)return false;
                work_.push_back(rec);continue;
            }
            const bool packed=frame_packet::record_kind(rec)==Kind::GxPacked;
            for(unsigned j=0;j<(packed?3u:1u);++j){
                const Record q=packed?frame_packet::unpack_gx_command(rec,j):rec;
                if(!tagged(q)){
                    if(work_.size()+omitted>=MaxExpansion)return false;
                    work_.push_back(q);continue;
                }
                const auto id=unsigned(q.data)&4095u;
                if(id>=models_.size()||models_[id].size()>MaxExpansion-work_.size()-omitted)return false;
                const auto& list=models_[id];
                // Enforce the original expanded limit, including packed records
                // before, after, and between references.
                if(links && events_[id]){
                    links->push_back({unsigned(work_.size()),id});
                    ranges_.push_back({work_.size(),1,events_[id],id});
                    work_.push_back(q);
                    omitted+=list.size()-1;
                }else{
                    ranges_.push_back({work_.size(),list.size(),events_[id],id});
                    work_.insert(work_.end(),list.begin(),list.end());
                }
                if((hits_++ & 32767u)==0)std::fprintf(stderr,"PHANTOM_GEOMETRY references=%u\n",hits_);
            }
        }
        packet.swap(work_);
        return true;
    }
};
} // namespace phantom_geo

class Hybrid3DService {
    SlotFadeMirror slot_fades_;
public:
    static constexpr std::uint32_t HeartbeatPollInterval = 256;
    static constexpr std::size_t MaxTextureTraceRecords = 65536;
    // One buffer may be consumed by the synchronous publication copy, one
    // newest completed successor may wait, and one may be filled by the
    // renderer.
    // A deeper FIFO measured as permanent 2D/3D skew (nine frames with the
    // former seven-entry limit), so replace obsolete completed planes instead
    // of smoothing them into the future display stream.
    static constexpr std::size_t PendingPublicationLimit = 1;
    static constexpr std::size_t PublicationBufferCount =
        PendingPublicationLimit + 2;
    static constexpr std::size_t ArmVideoBufferCount = 2;
    using PlaneBuffer = std::array<std::uint32_t, PlanePixels>;
    using FullVideoBuffer = std::array<PlaneBuffer, 2>;

    Hybrid3DService(
        void* mapping, std::size_t mapping_size,
        std::string texture_trace_path = {},
        bool asynchronous_plane_publication = false,
        bool plane_stats_enabled = false,
        bool arm_video_render_shadow = false,
        bool asynchronous_arm_video_replay = false,
        bool pipeline_profile_enabled = false,
        bool bind_hps_worker_cores = false,
        nds4mister::crash::FpgaRuntimeTelemetry* runtime_telemetry = nullptr,
        void* publication_mapping = nullptr,
        bool publication_write_combined = false,
        bool direct_plane_publication = false,
        bool arm_video_engine_b_only = false,
        bool matched_display_test = false,
        bool matched_full_rate = false,
        unsigned matrix_prefix_mode = 0,
        bool timing_profile_only = false,
        bool matched_recovery_skip = false,
        bool integral_texture_spans = false,
        bool sprite_raster_spans = false,
        bool raster_only_sprite_spans = false,
        bool raster_only_integral_texture_spans = false,
        bool regional_vram_replay = false,
        bool lighting_result_reuse = false,
        bool solid_spans = false,
        bool approximate_factors = false,
        bool opaque_3d_seed = false,
        bool zero_brightness = false,
        bool texture_range_hash_reuse = false,
        bool ncolor8_palette_expansion = false,
        bool rectangle_texture_x = false,
        bool paired_a_cache = false,
        bool background_row_reuse = false,
        bool compressed_palette_range = false,
        bool texture_opacity = false)
        : mapping_(static_cast<std::byte*>(mapping)),
          publication_mapping_(publication_mapping ?
              static_cast<std::byte*>(publication_mapping) : mapping_),
          separate_publication_mapping_(publication_mapping != nullptr),
          header_(*checked_header(mapping, mapping_size,
                                  publication_mapping != nullptr)),
          consumer_(
              mapping, mapping_size,
              !texture_trace_path.empty()),
          publisher_(
              header_, publication_pointer(Bank0Offset),
              publication_pointer(Bank1Offset),
              publication_write_combined,
              publication_pointer(EngineBFramebufferOffset)),
          full_frame_publisher_(
              header_, publication_pointer(FramebufferOffset),
              publication_write_combined),
          asynchronous_plane_publication_(asynchronous_plane_publication),
          plane_stats_enabled_(plane_stats_enabled),
          full_video_stats_enabled_(pipeline_profile_enabled &&
                                    matched_display_test && !timing_profile_only),
          black_event_trace_enabled_(matched_display_test &&
              std::getenv("NDS4MISTER_BLACK_EVENT_TRACE") &&
              std::strcmp(std::getenv("NDS4MISTER_BLACK_EVENT_TRACE"), "1") == 0),
          arm_video_render_shadow_(arm_video_render_shadow),
          matched_display_test_(matched_display_test),
          matched_full_rate_(matched_display_test && matched_full_rate),
          matched_recovery_skip_enabled_(matched_display_test && matched_full_rate &&
                                         asynchronous_arm_video_replay && matched_recovery_skip),
          integral_texture_spans_(matched_display_test && integral_texture_spans),
          sprite_raster_spans_(matched_display_test && sprite_raster_spans),
          raster_only_sprite_spans_(matched_display_test && raster_only_sprite_spans),
          raster_only_integral_texture_spans_(matched_display_test && raster_only_integral_texture_spans),
          regional_vram_replay_(matched_display_test && regional_vram_replay),
          lighting_result_reuse_(matched_display_test && lighting_result_reuse),
          texture_range_hash_reuse_(matched_display_test && texture_range_hash_reuse),
          compressed_palette_range_(matched_display_test && compressed_palette_range),
          texture_opacity_(matched_display_test && texture_opacity),
          ncolor8_palette_expansion_(matched_display_test && ncolor8_palette_expansion),
          rectangle_texture_x_(matched_display_test && rectangle_texture_x),
          background_row_reuse_(matched_display_test && background_row_reuse),
          paired_a_cache_(matched_display_test && paired_a_cache),
          solid_spans_(matched_display_test && solid_spans),
          approximate_factors_(matched_display_test && approximate_factors),
          opaque_3d_seed_(matched_display_test && opaque_3d_seed),
          zero_brightness_(matched_display_test && zero_brightness),
          asynchronous_arm_video_replay_(asynchronous_arm_video_replay),
          pipeline_profile_enabled_(pipeline_profile_enabled),
          timing_profile_only_(timing_profile_only),
          bind_hps_worker_cores_(bind_hps_worker_cores),
          direct_plane_publication_(direct_plane_publication),
          arm_video_engine_b_only_(arm_video_engine_b_only),
          runtime_telemetry_(runtime_telemetry),
          texture_trace_path_(std::move(texture_trace_path))
    {
        timeline_ = matched_display_test_ && runtime_telemetry_ ?
            runtime_telemetry_->timeline.get() : nullptr;
        consumer_.enable_acquisition_timing(timeline_ != nullptr);
        const char* pacing_trace = std::getenv("NDS4MISTER_STANDALONE_PACING_TRACE");
        pacing_trace_enabled_ = matched_display_test_ && runtime_telemetry_ &&
            pacing_trace && std::strcmp(pacing_trace, "1") == 0;
        const char* pacing_packets = std::getenv("NDS4MISTER_STANDALONE_PACING_PACKETS");
        if (matched_display_test_ && pacing_packets) {
            if (std::strcmp(pacing_packets, "16") == 0)
                matched_packet_limit_ = 16;
            // QC2 private comparison: QC1 emits about 1.5x as many packets for
            // similar ordered work. Keep the age bound and queue capacity,
            // and test a proportional admission budget without a frame cap.
            else if (std::strcmp(pacing_packets, "24") == 0)
                matched_packet_limit_ = 24;
        }
        const char* upload_cpu0 = std::getenv("NDS4MISTER_STANDALONE_UPLOAD_CPU0");
        matched_upload_cpu0_ = matched_display_test_ && upload_cpu0 &&
            std::strcmp(upload_cpu0, "1") == 0;
        const char* reuse_3d = std::getenv("NDS4MISTER_STANDALONE_REUSE_3D");
        matched_reuse_3d_ = matched_display_test_ && reuse_3d &&
            std::strcmp(reuse_3d, "1") == 0;
        // Experimental companion-helper mode: the prefix is owned only by
        // intake, and renderer state remains owned only by replay. Sparse LCD
        // transport and synchronous replay retain the original result path.
        matrix_prefix_mode_ = asynchronous_arm_video_replay_ &&
            matched_display_test_ ? matrix_prefix_mode : 0;
        const char* query_priority = std::getenv("NDS4MISTER_STANDALONE_QUERY_PRIORITY");
        scoped_query_priority_ = bind_hps_worker_cores_ && matrix_prefix_mode_ == 2 &&
            query_priority && std::strcmp(query_priority, "1") == 0;
        if (!texture_trace_path_.empty()) {
            texture_trace_records_.reserve(MaxTextureTraceRecords);
            completed_texture_trace_.reserve(MaxTextureTraceRecords);
        }
    }

    void configure_cop_street_renderer(bool enabled) { cop_street_renderer_ = enabled; }
    void configure_lunar_knights(bool enabled) { lunar_knights_ = enabled; }
    void configure_fixed_w_clip_reject(bool enabled) { fixed_w_clip_reject_ = enabled; }
    bool configure_phantom(const std::string& path,unsigned crc) {
        return phantom_models_.load(path,crc);
    }
    bool configure_field_lists(const std::string& path, bool johto, bool center, bool regional_center,
                               FieldLists::Outdoor outdoor) {
        return field_lists_.load(path, johto, center, regional_center, outdoor);
    }
    void configure_field_vertices(bool enabled, bool soulsilver, bool link_models) {
        field_vertices_ = enabled;
        linked_field_models_ = link_models;
        soulsilver_ = soulsilver;
    }
    void configure_colored_quads(bool enabled) { colored_quads_ = enabled; }
    void configure_summon_hud(bool enabled) { summon_hud_ = enabled; }
    void configure_linear_color_spans(bool enabled) { linear_color_spans_ = enabled; }
    void configure_space_priority(bool enabled) { infinite_space_priority_ = enabled; }
    void configure_unova_backdrop(bool enabled) { unova_backdrop_enabled_ = enabled; }
    void configure_quest_field_captures(bool enabled) { quest_field_captures_ = enabled; }
    void configure_window_row_reuse(bool enabled) { window_row_reuse_ = enabled; }
    void configure_field_hash(bool enabled) { field_hash_ = enabled; }
    void configure_column_runs(bool enabled) { column_runs_ = enabled; }
    void configure_short_reply_limit(unsigned records) { short_reply_limit_ = records; }
    void configure_inactive_blend(bool enabled) { inactive_blend_ = enabled; }
    void configure_material_vector(bool enabled) { material_vector_ = enabled; }
    void configure_player_four(bool enabled) { player_four_ = enabled; }
    bool configureBones(const std::string& path, unsigned player) {
        bones_=std::make_unique<FieldLists>();
        return bones_->loadBones(path, player);
    }
    void configure_bg_palette(bool enabled) { bg_palette_ = enabled; }
    void configure_cabin_views(bool enabled) { cabin_views_ = enabled; }
    void configure_direct_field_cache(bool enabled) { direct_field_cache_ = enabled; }
    void configure_vector_w_depth(bool enabled) { vector_w_depth_ = enabled; }
    void configure_occluded_spans(bool enabled) { occluded_spans_ = enabled; }
    void configure_strange_journey(bool enabled) { strange_journey_profile_ = enabled; }
    void configure_row_depth_rectangles(bool enabled) { row_depth_rectangles_ = enabled; }
    void configure_paired_texcoords(bool enabled) { paired_texcoords_ = enabled; }
    void configure_mkds_shadow_omission(bool enabled) {
        if (nds_) throw std::logic_error("Shadow policy selected after initialization");
        mkds_shadow_omission_ = matched_display_test_ && enabled;
    }
    void configure_mkds_b_batch(bool enabled) {
        if (matched_display_test_ && enabled)
            mkds_b_batch_ = std::make_unique<nds4mister::replay::MkdsBUpdateBatch>();
    }
#if NDS4MISTER_LOGIC_MARKERS
    void configure_logic_capture(const char* prefix, std::uint32_t session)
    {
        if (nds_) throw std::logic_error("Logic capture selection after initialization");
        logic_capture_ = std::make_unique<nds4mister::perf::LogicMarkerCapture>(
            prefix, session, nds4mister::perf::LogicMarkerCapture::Origin::Hardware);
        std::cerr << "LOGIC_CAPTURE_OPEN prefix=" << prefix << " session=" << session << '\n';
    }
#endif
    void configure_gx_capture(const char* path, unsigned profile) {
        std::cerr << "GX_CAPTURE_OPEN path=" << path << '\n';
        perf_graphics_ = std::make_unique<nds4mister::GraphicsControl>();
        if(!perf_graphics_->attached())throw std::runtime_error("GX capture needs pinned graphics control");
        perf_graphics_word_ = nds4mister::perf::graphics_word(perf_graphics_->settings());
        const auto on=[](const char* name){const char* p=std::getenv(name);return p&&std::strcmp(p,"1")==0;};
        const unsigned effects=on("NDS4MISTER_DISABLE_3D_EDGE")|
            (on("NDS4MISTER_DISABLE_3D_FOG")<<1)|((on("NDS4MISTER_DISABLE_3D_SHADOWS") || mkds_shadow_omission_)<<2);
        gx_capture_ = std::make_unique<nds4mister::perf::AsyncGxPacketTraceWriter>(
            path, profile, 256u*1024*1024, perf_graphics_word_, effects,
            on("NDS_PERF_GX_CAPTURE_FIFO"));
        std::cerr << "GX_CAPTURE_READY graphics=" << std::hex << perf_graphics_word_ << std::dec << '\n';
    }
    void configure_pinball_2d(bool enabled) { pinball_2d_ = enabled; }

    void configure_draw_position_reuse(bool enabled) { draw_position_reuse_ = enabled; }
    void configure_sprite_spans_without_aa(bool enabled) { sprite_spans_without_aa_ = matched_display_test_ && enabled; }
    void configure_dawn_damage_probe(bool enabled) { dawn_damage_probe_ = enabled; }

    void configure_nino_renderer(bool enabled) { nino_renderer_ = enabled; }
    void configure_radiant_capture(bool enabled) { radiant_capture_ = enabled; }

    void configure_ffiii_display(bool enabled) { ffiii_display_ = enabled; }

    void configure_golden_sun_display(bool enabled)
    {
        golden_sun_display_ = enabled;
        if (enabled) golden_sun_screens_ = std::make_unique<FullVideoBuffer>();
    }

#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    void configure_movie_receiver_before_initialize(bool enabled)
    {
        if (nds_) throw std::logic_error("Movie receiver selection after initialization");
        fmv_receiver_enabled_ = enabled;
    }
#endif

    ~Hybrid3DService()
    {
        stop_replay_worker();
        stop_publication_worker();
#if NDS4MISTER_LOGIC_MARKERS
        if (logic_capture_) {
            const bool valid = logic_capture_->finish(!faulted_.load(std::memory_order_relaxed));
            std::cerr << "LOGIC_CAPTURE_END valid=" << valid
                      << " rows=" << logic_capture_->rows()
                      << " native_fps_qualified=0\n";
        }
#endif
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
        dump_geometry_observer();
#endif
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
        if (nds_) {
            std::ofstream output("/tmp/nds-fmv-packed-probe.txt");
            output << "conversions=" << nds_->GPU.FmvPackedColor.Conversions << '\n';
            output << "filter_conversions=" << nds_->GPU.FmvPackedColor.FilterConversions << '\n';
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE
            output << "video_decodes=" << nds_->GPU.FmvPackedColor.VideoDecodes << '\n';
            output << "video_errors=" << nds_->GPU.FmvPackedColor.VideoErrors << '\n';
            output << "cached_conversions=" << nds_->GPU.FmvPackedColor.CachedConversions << '\n';
#endif
        }
#endif
#ifdef NDS4MISTER_FMV_DIAGNOSTIC
        if (!fmv_rows_.empty()) {
            std::ofstream output("/tmp/nds-fmv-diagnostic.csv");
            output << "us,lcd,dispcnt_a,dispcnt_b,screen_swap,top_hash,bottom_hash";
            for (unsigned bank = 0; bank < 9; ++bank) output << ",vram" << bank;
            output << '\n';
            for (const auto& row : fmv_rows_) {
                for (unsigned i = 0; i < row.size(); ++i)
                    output << (i ? "," : "") << row[i];
                output << '\n';
            }
        }
#endif
        dump_plane_samples();
        dump_full_video_samples();
        if (mkds_b_batch_ && fpga3d::profileEnabled)
            std::cerr << "H3D_KART_ROWS draws=" << kart_deferred_draws_
                << " rows=" << kart_deferred_rows_
                << " replay_peak=" << replay_queue_high_water_.load(std::memory_order_relaxed)
                << " replay_full=" << replay_queue_full_polls_.load(std::memory_order_relaxed)
                << " capacity=" << ReplayQueueCapacity << '\n';
        if (mkds_b_batch_) for (unsigned i=0;i<5;i++) {
            const auto& st=kart_stops_[i];
            std::cerr << "H3D_KART_STOP id=" << i << " count=" << st.count
                      << " tag=" << st.last_tag << " data=" << st.last_data << std::endl;
        }
        if (mkds_b_batch_) std::cerr << "H3D_KART_LOOKAHEAD packets=" << kart_obsolete_packets_ << " scene=" << kart_scene_checks_ << " age=" << kart_age_checks_ << std::endl;
        if (mkds_b_batch_) std::cerr << "H3D_MKDS_B_BATCH completed=" << mkds_b_batch_->completed
            << " committed=" << mkds_b_batch_->committed << " coalesced=" << mkds_b_batch_->coalesced
            << " fallbacks=" << mkds_b_batch_->fallbacks << '\n';
        dump_pipeline_profile();
        write_texture_trace_dump();
        if (gx_capture_) {
            const bool complete=gx_capture_->finish(!faulted_.load(std::memory_order_relaxed));
            std::cout << "GX_TRACE_CAPTURE complete=" << complete
                << " failure=" << gx_capture_->failure() << " queue_peak=" << gx_capture_->queue_peak() << '\n';
        }
    }

    bool initialize(std::uint32_t expected_session = 0)
    {
        session_ = load_acquire(&header_.fpga_session);
        // A cartridge-derived profile belongs only to the session that was
        // identified. Reject a replacement session before writing shared state.
        if (expected_session && session_ != expected_session) return false;
        if (!session_) return fail(FaultBadSession, "zero FPGA session");
        if (!shared_session_current(false))
            return fail(FaultBadSession, "H3D1 session is not stable");
        policy_epoch_ = load_acquire(&header_.quiesce_request);
        auto* policy_words = reinterpret_cast<volatile std::uint32_t*>(
            mapping_ + session_policy::RequestOffset);
        if (header_.entry_count != 0 ||
            !session_policy::read(policy_, session_, policy_epoch_,
                [&](std::size_t i) { return policy_words[i]; }))
            return fail(FaultBadHeader, "missing or invalid H3P1 session policy");
        const bool matched_policy =
            (policy_[3] & session_policy::MatchedDisplay) != 0;
        if (matched_policy != matched_display_test_ ||
            (matched_display_test_ &&
             (!arm_video_render_shadow_ || arm_video_engine_b_only_ ||
              (!(policy_[3] & session_policy::EngineBPixels) &&
               !(policy_[3] & session_policy::EngineBOptional)))))
            return fail(FaultBadHeader,
                "matched display requires its companion core; Engine B Off needs optional-B transport");
        matched_engine_a_only_ = matched_display_test_ &&
            !(policy_[3] & session_policy::EngineBPixels);
        engine_b_pixels_enabled_ = arm_video_engine_b_only_ &&
            (policy_[3] & session_policy::EngineBPixels) != 0;
        // Off retains beta.11's 3D-only replay and renderer settings. The
        // FPGA likewise omits B-only register/palette/OAM/phase traffic.
        arm_video_engine_b_only_ = engine_b_pixels_enabled_;
        store_release(
            &header_.service_state,
            static_cast<std::uint32_t>(ServiceState::Initializing));
        if (!reset_machine()) return false;
        if (!consumer_.initialize(session_)) {
            error_ = "frame-packet consumer rejected the H3D1 session";
            return false;
        }
        if (!shared_session_current(false))
            return fail(FaultBadSession, "H3D1 changed during initialization");
        auto* policy_ack = reinterpret_cast<volatile std::uint32_t*>(
            mapping_ + session_policy::AckOffset);
        if (!session_policy::acknowledge(policy_, [&] {
                session_policy::Block current {};
                return shared_session_current(false) &&
                    load_acquire(&header_.quiesce_request) == policy_epoch_ &&
                    session_policy::read(current, session_, policy_epoch_,
                        [&](std::size_t i) { return policy_words[i]; }) &&
                    current == policy_;
            }, [&](std::size_t i, std::uint32_t value) {
                policy_ack[i] = value;
            }))
            return fail(FaultBadSession, "H3P1 changed during initialization");
        // Invalidate a preceding helper/session reply before advertising Ready.
        auto* readback_words = reinterpret_cast<volatile std::uint32_t*>(
            mapping_ + gx_readback::MappingOffset);
        readback_words[gx_readback::CommitWord] = 0;
        nds4mister::h3d::device_barrier();
        store_release(&header_.accepted_session, session_);
        store_release(
            &header_.service_state,
            static_cast<std::uint32_t>(ServiceState::Ready));
        if (asynchronous_plane_publication_)
            start_publication_worker();
        if (asynchronous_arm_video_replay_)
            start_replay_worker();
        heartbeat(true);
        return true;
    }

    PollResult poll()
    {
        if (faulted_.load(std::memory_order_acquire))
            return PollResult::Fault;
        if (publication_worker_faulted())
            return fail_result(FaultBadFrame, publication_worker_error());
        if (asynchronous_arm_video_replay_)
            return poll_replay_input();
        if (!shared_session_current(true))
            return fail_result(
                FaultBadSession, "H3D1 session changed during packet polling");
        heartbeat();

        if (!asynchronous_plane_publication_ && frame_pending_)
            return finish_frame_event();

        if (!packet_pending_) {
            if (!consumer_.begin(packet_header_)) {
                if (consumer_.local_faults()) {
                    return consumer_fault_result(
                        "frame-packet consumer rejected a packet");
                }
                // When authoritative input has caught up, collect a render
                // that was started at the preceding VBlank. If another
                // packet is already available we deliberately leave the ARM
                // render worker running while it is copied and applied.
                if (arm_render_pending_) {
                    if (!finish_arm_render()) return PollResult::Fault;
                    return PollResult::Applied;
                }
                return PollResult::Empty;
            }
            if (!shared_session_current(true))
                return fail_result(
                    FaultBadSession,
                    "H3D1 changed while acquiring a frame packet");
            packet_pending_ = true;
        }

        frame_packet::Record record {};
        while (consumer_.next_record(record)) {
            const auto kind = frame_packet::record_kind(record);
            const bool final_record =
                consumer_.applied_record_count() + 1 ==
                consumer_.pending_record_count();
            if (kind == frame_packet::RecordKind::GxPacked) {
                if (!valid_packed_gx_record(record))
                    return fail_result(
                        FaultBadEvent, "invalid packed GX record");
                for (std::size_t index = 0; index < 3; ++index) {
                    if (frame_packet::packed_gx_tag(record, index) != 0x50)
                        continue;
                    if (index != 2 ||
                        packet_header_.flags !=
                            frame_packet::FlagFrameEnd ||
                        !final_record)
                        return fail_result(
                            FaultBadFrame,
                            "packed SWAP_BUFFERS was not the final command");
                }
            } else if (kind == frame_packet::RecordKind::GxCommand &&
                       frame_packet::record_tag(record) == 0x50) {
                if (packet_header_.flags != frame_packet::FlagFrameEnd ||
                    !final_record)
                    return fail_result(
                        FaultBadFrame,
                        "SWAP_BUFFERS was not the final FRAME_END record");
            }
            if (!texture_record_fits(record)) return PollResult::Fault;
            if (!apply(record)) return PollResult::Fault;
            if (!consumer_.record_applied())
                return fail_result(
                    FaultBadEvent, "frame-packet record acknowledgement failed");
            if (!retain_texture_record(record)) return PollResult::Fault;
            events_applied_ +=
                kind == frame_packet::RecordKind::GxPacked ? 3 : 1;
            // A single packet can contain thousands of records. Count that
            // successful progress toward the existing throttled heartbeat so
            // one long packet poll cannot look dead to the FPGA watchdog.
            heartbeat();
        }
        flush_pending_geometry();
        flush_external_vram_revisions();

        if (packet_header_.flags == frame_packet::FlagContinuation) {
            if (packet_saw_swap_)
                return fail_result(
                    FaultBadFrame,
                    "continuation packet contained SWAP_BUFFERS");
            // melonDS narrows the elapsed geometry interval to signed 32 bits.
            // Bound that interval once per full packet so an arbitrarily long
            // VRAM-only continuation chain cannot wrap it before FRAME_END.
            nds_->GPU.GPU3D.Run();
            if (!shared_session_current(true))
                return fail_result(
                    FaultBadSession,
                    "H3D1 changed before continuation acknowledgement");
            if (!consumer_.acknowledge())
                return consumer_fault_result(
                    "continuation packet acknowledgement failed");
            packet_pending_ = false;
            ++packets_applied_;
            return PollResult::Applied;
        }
        if (packet_header_.flags != frame_packet::FlagFrameEnd)
            return fail_result(FaultBadEvent, "invalid frame-packet flags");
        if (!texture_trace_path_.empty() &&
            !consumer_.terminal_diagnostic_verified())
            return fail_result(
                FaultBadEvent, "terminal packet lacks verified H3V1 data");
        if (!texture_trace_matches_verifier()) return PollResult::Fault;
        // An explicitly armed trace still requires H3V1. Production does not
        // retain the completed diagnostic harness or pay its per-record cost.
        complete_texture_trace();

        const auto disposition = frame_disposition();
        if (disposition == FrameDisposition::Fault) return PollResult::Fault;
        const bool render = disposition == FrameDisposition::Render;
        const auto terminal_frame = packet_header_.frame;
        // melonDS normally finishes frame N before latching frame N+1 at
        // VBlank.  Preserve that ordering while allowing all intervening
        // packet copy/application work to overlap its software rasterizer.
        if (!arm_video_render_shadow_ &&
            arm_render_pending_ && !finish_arm_render())
            return PollResult::Fault;
        if (!arm_video_render_shadow_ &&
            !advance_frame_boundary(terminal_frame))
            return PollResult::Fault;

        // The packet is authoritative input; the return plane is derived
        // display output. Once Run/VBlank and the H3V1-verified records are
        // complete, release the H3B slot before the optional synchronous
        // renderer/copy/publisher can hold producer credit across VBlanks.
        // acknowledge_terminal_packet() performs the fresh lifecycle fence
        // immediately before its sole shared ownership transfer. No slot data
        // is accessed below this point.
        const auto acknowledge_result = acknowledge_terminal_packet();
        if (acknowledge_result != PollResult::Applied)
            return acknowledge_result;
        if (arm_video_render_shadow_) return acknowledge_result;
        if (!render) return acknowledge_result;
        // The renderer runs on its own worker and is substantially faster
        // than the DS frame cadence.  Do not suppress a render merely because
        // the producer published newer authoritative input while this packet
        // was being copied and applied: that policy turned harmless producer
        // lead into deliberate one-in-several-frame display decimation.  The
        // plane fence remains the sole fail-soft output drop authority.
        if (!start_arm_render(
                terminal_frame, packet_header_.packet_sequence))
            return PollResult::Fault;
        if (asynchronous_plane_publication_) return PollResult::Applied;
        return finish_frame_event();
    }

    const std::string& error() const { return error_; }
    bool uses_short_query_poll() const {
        return ffiii_display_ || lunar_knights_ ||
            (bg_palette_ && nsmb_replies_.earlyPoll());
    }
    void configure_field_poll(bool short_queries, bool prefer_pending) {
        short_field_poll_ = short_queries && field_lists_.active() && !field_lists_.johto();
        white_pending_ = short_field_poll_ && prefer_pending;
    }
    bool retry_matrix_burst() {
        if (short_field_poll_) return field_reply_.retry(std::chrono::steady_clock::now());
        return bg_palette_ && nsmb_replies_.retry(std::chrono::steady_clock::now());
    }
    bool fast_matrix_replies_active() const
    {
        return matrix_prefix_mode_ == 2 && matrix_prefix_.valid() &&
            matrix_prefix_published_ != 0;
    }
    std::uint64_t events_applied() const { return events_applied_; }
    std::uint64_t frames_published() const
    {
        return frames_published_.load(std::memory_order_relaxed);
    }
    std::uint64_t frames_rendered() const
    {
        return frames_rendered_.load(std::memory_order_relaxed);
    }
    std::uint64_t identical_plane_republications() const
    {
        return identical_plane_republications_.load(
            std::memory_order_relaxed);
    }
    std::uint64_t replay_packets_applied() const
    {
        return replay_packets_applied_.load(std::memory_order_acquire);
    }
    std::uint64_t replay_slot_capacity_growths() const
    {
        return replay_slot_capacity_growths_.load(std::memory_order_relaxed);
    }
    std::uint64_t replay_slot_reuses() const
    {
        return replay_slot_reuses_.load(std::memory_order_relaxed);
    }
    std::uint64_t publication_queue_replacements() const
    {
        return publication_queue_replacements_.load(
            std::memory_order_relaxed);
    }
    std::size_t publication_queue_high_water() const
    {
        return publication_queue_high_water_.load(
            std::memory_order_relaxed);
    }
    bool session_current() const { return shared_session_current(true); }
    melonDS::NDS& nds() { return *nds_; }
    const nds4mister::ArmVideoShadow& arm_video_shadow() const {
        return arm_video_shadow_;
    }
    bool arm_video_frame_ready() const noexcept {
        return arm_video_frame_ready_;
    }
    std::uint32_t arm_video_frame() const noexcept {
        return arm_video_frame_;
    }
    bool engine_b_frame_ready_for_test() const noexcept {
        return engine_b_latest_ready_;
    }
    bool engine_b_pixels_enabled() const noexcept {
        return engine_b_pixels_enabled_;
    }
    std::uint64_t engine_b_copied_bytes_for_test() const noexcept {
        return engine_b_copied_bytes_;
    }
    std::uint64_t direct_plane_publications_for_test() const noexcept {
        return direct_plane_publications_.load(std::memory_order_relaxed);
    }
    bool engine_b_snapshot_available() const noexcept {
        return engine_b_pixels_enabled_ && shared_session_current(true) &&
            header_.frame.session == session_ && header_.frame.sequence != 0 &&
            (header_.frame.sequence & 1u) == 0 &&
            header_.frame.format == nds4mister::h3d::PixelFormatRgb666A5EngineB;
    }
    std::uint32_t engine_b_frame_for_test() const noexcept {
        return engine_b_latest_frame_number_;
    }
    int engine_b_last_line_for_test() const noexcept {
        return arm_video_sparse_last_line_;
    }
    std::uint32_t arm_video_pixel(
        std::size_t screen, std::size_t x, std::size_t y) const
    {
        if (screen >= 2 || x >= PlaneWidth || y >= PlaneHeight ||
            arm_video_completed_index_ < 0)
            throw std::out_of_range("ARM video pixel is out of bounds");
        return arm_video_frames_[arm_video_completed_index_][screen]
            [y * PlaneWidth + x];
    }

private:
    friend void run_self_test();
    friend int run_gx_trace_replay(const char*, const char*);
    friend void run_gx_readback_swap_self_test();
    friend void run_scanline_lifetime_test();
    friend void run_latest_plane_ack_test();
    friend void run_matched_display_test(bool, bool, bool, bool);
    friend void run_matched_reuse_texture_test();
    friend void run_matched_reuse_history_test();
    friend void run_matched_catchup_test(bool);
    friend struct EffectiveRenderWriteTest;

    struct ReplayPacket {
        FieldLists::Links field_links;
        frame_packet::PacketHeader header {};
        std::vector<frame_packet::Record> records;
        // Diagnostic only: distinguish time behind earlier replay/render work
        // from the cost of calculating and publishing the matrix itself.
        std::chrono::steady_clock::time_point readback_received {};
        gx_readback::Snapshot prefix_snapshot {};
        std::uint32_t swap_lcd = 0;
        kart_horizon::Markers kart;
        bool visible_swap = false;
        bool prefix_published = false;
        unsigned kart_fence_credit = 0;
    };

    // Beta100's NSMB map transition latched the FPGA console-source overflow
    // fault while the ARM process remained healthy. The final shared state
    // had drained producer==consumer, identifying a transient admission burst
    // rather than a dead replay worker. The former 256-packet local queue can
    // stop H3B acknowledgements long enough to fill the FPGA's exact VBlank
    // boundary queue. Doubling the logical wait queue keeps input ownership
    // moving while the existing frame-lead policy catches the replay worker
    // up. One additional physical slot is the worker-owned head; this
    // preserves the original limit of 512 waiting packets plus one active
    // packet while every vector allocation remains attached to recycled arena
    // storage.
    static constexpr std::size_t ReplayQueueCapacity = 512;
    static constexpr std::size_t ReplayArenaCapacity =
        ReplayQueueCapacity + 1;
    // Keep normal all-frame rendering while replay is current. Source-frame
    // lead, rather than packet count, is the authoritative audio/video age:
    // one source frame can span many continuation packets. Catch up more
    // aggressively as age grows, but always render at least one boundary
    // between omissions so moving 3D never turns into a clustered freeze.
    // Adaptive-v2 is the currently deployed smooth baseline. It preserves all
    // command/state replay and reduces only derived renders when either source
    // frame age or the private packet queue demonstrates sustained pressure.
    // The thresholds below were recovered and verified against the deployed
    // ARM binary before adding dual-core rasterization, so this A/B changes no
    // catch-up policy at the same time as the renderer implementation.
    // The dual-core renderer measured 57.3 published FPS against a 60.0 FPS
    // source in NSMB's final castle. Waiting for the old 32-frame pressure
    // point therefore stabilized smooth output roughly half a second late.
    // Live Mario Kart telemetry showed why the integer cadence tiers still
    // felt jerky: at only five to seven source frames of lead, the old
    // cadence=2 tier clustered 22.9 skipped renders per second and reduced a
    // 60 Hz input stream to 37 visible 3D frames per second. The measured raw
    // throughput deficit is much smaller. A fixed-denominator phase
    // accumulator spaces omissions evenly and starts with only one skip per
    // twelve source frames (55 unique renders/second at a 60 Hz source).
    // Stronger fractions are reserved for lead that continues to grow.
    static constexpr std::uint32_t ReplayCatchupMildFrames =
        AdaptiveCatchupBudget::MildFrames;
    static constexpr std::size_t ReplayCatchupSeverePackets = 384;
    // Diagnostic pressure valve: the old fast pipelined ARM-video run stayed
    // near the DS cadence with an 87% render-skip rate and never filled its
    // replay queue. Preserve every state transition, but derive only one
    // complete display frame per eight source frames so the FPGA can repeat
    // the last completed bank while authoritative input catches up.
    static constexpr std::uint32_t ReplayRenderCadence = 8;

    static Header* checked_header(void* mapping, std::size_t mapping_size,
                                  bool separate_publication)
    {
        const auto required = separate_publication ? Bank0Offset : MappingBytes;
        if (!mapping || mapping_size < required)
            throw std::runtime_error("H3D1 mapping is smaller than its control window");
        return static_cast<Header*>(mapping);
    }

    std::uint32_t* publication_pointer(std::size_t offset) const
    {
        if (!separate_publication_mapping_)
            return reinterpret_cast<std::uint32_t*>(mapping_ + offset);
        if (offset < Bank0Offset || offset >= MappingBytes)
            throw std::runtime_error(
                "publication pointer is outside the mapped pixel window");
        return reinterpret_cast<std::uint32_t*>(
            publication_mapping_ + (offset - Bank0Offset));
    }

    bool reset_machine()
    {
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
        geometry_observer_.reset();
#endif
        // A session reset is a hard boundary. Release every resource from the
        // prior emulation instance before a replacement can become visible.
        nds_.reset();
        golden_sun_dual_settings_.reset();
        golden_sun_capture_only_ = false;
        golden_sun_capture_scene_ = 0;
        golden_sun_hud_.reset();
        unova_backdrop_.reset();
        golden_sun_backdrop_.reset();
        golden_sun_swap_cameras_.clear();
        golden_sun_render_camera_ = -1;
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        nds_ = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds_->Reset();
        const char* geometry_timers = std::getenv("NDS_PERF_GEOMETRY_TIMERS");
        if (geometry_timers && std::strcmp(geometry_timers,"0") &&
            std::strcmp(geometry_timers,"1"))
            throw std::invalid_argument("NDS_PERF_GEOMETRY_TIMERS must be 0 or 1");
        const bool geometry_timers_requested = geometry_timers &&
            std::strcmp(geometry_timers,"1")==0;
        if (geometry_timers_requested && !melonDS::GPU3D::GeometryTimersCompiled)
            throw std::invalid_argument("Geometry timers require a diagnostic build with NDS4MISTER_GEOMETRY_TIMERS=ON");
        nds_->GPU.GPU3D.SetGeometryTimersEnabled(geometry_timers_requested);
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
        nds_->GPU.FmvReceiverEnabled = fmv_receiver_enabled_;
#endif
        const char* direct_output = std::getenv("NDS4MISTER_DIRECT_FULL_VIDEO");
        direct_full_video_output_ = !direct_output || std::strcmp(direct_output, "0") != 0;
        // OAM enters through ARM9 writes; direct external marks are dirty hints.
        const char* setup = std::getenv("NDS_GPU_SPRITE_SETUP_CACHE");
        const char* phase = std::getenv("NDS_GPU_SPRITE_PHASE_CACHE");
        nds_->GPU.SetSpriteOAMWriteTracking(
            !setup || std::strcmp(setup, "0") != 0 ||
            (phase && std::strcmp(phase, "1") == 0));
        nds_->GPU.GPU3D.SetEnabled(true, true);
        nds_->GPU.GPU3D.SetExternalCommandReplay(true);
        nds_->GPU.GPU3D.SetLightingResultReuseEnabled(lighting_result_reuse_);
        nds_->GPU.GPU3D.SetShadowOmissionEnabled(mkds_shadow_omission_);
        nds_->GPU.GPU3D.SetPairedTextureCoordinatesEnabled(paired_texcoords_);
        nds_->GPU.GPU3D.SetSolidSpansEnabled(solid_spans_);
        nds_->GPU.GPU3D.SetNiNoKuniRenderer(nino_renderer_);
        nds_->GPU.GPU3D.SetTextureRangeHashReuseEnabled(texture_range_hash_reuse_ || lighting_result_reuse_);
        // Spirit Tracks animates nearby palettes while large compressed
        // scenery textures remain in view. Track the color range read by
        // their selectors. Selector and texel changes still invalidate them.
        nds_->GPU.GPU3D.SetCompressedPaletteRangeEnabled(compressed_palette_range_ ||
            (fpga3d::spiritShadowStrips && matched_display_test_));
        nds_->GPU.GPU3D.SetTextureOpacityEnabled(texture_opacity_);
        nds_->GPU.GPU3D.SetNColor8PaletteExpansionEnabled(ncolor8_palette_expansion_);
        nds_->GPU.GPU3D.SetRectangleTextureXEnabled(rectangle_texture_x_);
        nds_->GPU.GPU3D.SetBackgroundRowReuseEnabled(background_row_reuse_);
        if (draw_position_reuse_) nds_->GPU.GPU3D.SetDrawPositionReuseEnabled();
        nds_->GPU.GPU3D.SetColumnRunsEnabled(column_runs_);
        nds_->GPU.GPU3D.SetDirectFieldCacheEnabled(direct_field_cache_);
        nds_->GPU.GPU3D.SetCampBlendEnabled(quest_field_captures_);
        nds_->GPU.GPU3D.SetInactiveBlendEnabled(inactive_blend_);
        nds_->GPU.GPU3D.SetExpandedBGPaletteEnabled(bg_palette_);
        // The same exact NSMB cartridge list qualifies the narrow 3D spans.
        nds_->GPU.GPU3D.SetMaterialVectorEnabled(material_vector_);
        nds_->GPU.GPU3D.SetNarrowOverlaySpansEnabled(bg_palette_);
        nds_->GPU.GPU3D.SetFixedWProjectionEnabled(bg_palette_);
        nds_->GPU.GPU3D.SetWindowRowReuseEnabled(window_row_reuse_);
        nds_->GPU.GPU3D.SetCabinObjectMaskEnabled(cabin_views_);
        nds_->GPU.GPU3D.SetFieldHashEnabled(field_hash_);
        nds_->GPU.GPU3D.SetVectorWDepthEnabled(vector_w_depth_);
        // In Spirit Tracks and Unova, a newer bank can replace the
        // previous one before display. Keep every geometry command and
        // finish the derived screen coordinates when a bank is used.
        const bool unovaModels = fpga3d::sequelBands || fpga3d::unovaIndexedTextures;
        // Kart can replace several complete geometry banks between pictures.
        // Preserve every command and defer eligible projection until the
        // existing PrepareModelOutput fence just before Start3DRendering.
        const bool kartModels = fpga3d::kartTextureBanks &&
            matched_display_test_ && matched_full_rate_ && !arm_video_engine_b_only_ &&
            !matched_recovery_skip_enabled_;
        const bool deferredModels = unovaModels || kartModels ||
            (fpga3d::spiritShadowStrips && matched_display_test_ &&
             !arm_video_engine_b_only_ && !matched_recovery_skip_enabled_);
        // Keep NSMB fixed-W projection and immediate output. Share the
        // exact dense geometry pipeline and adjacent attribute decoding only.
        const bool platformModels = bg_palette_ && matched_display_test_ &&
            !arm_video_engine_b_only_ && !matched_recovery_skip_enabled_;
        nds_->GPU.GPU3D.SetKartModelRendering(kartModels);
        nds_->GPU.GPU3D.SetDenseModelGeometryEnabled(deferredModels || platformModels);
        // Adjacent texture coordinates and vertices can use the
        // two-command path without changing their order or GX cycles.
        nds_->GPU.GPU3D.GroupModelAttributes = platformModels || fpga3d::unovaIndexedTextures ||
            (fpga3d::sequelBands && fpga3d::white2Rows);
        nds_->GPU.GPU3D.SetOccludedSpanCullingEnabled(occluded_spans_);
        nds_->GPU.GPU3D.SetLinearColorSpansEnabled(linear_color_spans_);
        nds_->GPU.GPU3D.SetLinearDepthSpansEnabled(linear_color_spans_);
        nds_->GPU.GPU3D.SetApproximateFactorsEnabled(
            approximate_factors_ || cop_street_renderer_, approximate_factors_);
        // The Aliens cartridge profile also benefits from vector BG0 composition.
        const bool tiled3DLayer = sprite_spans_without_aa_ || colored_quads_;
        nds_->GPU.GPU2D_A.SetVector3DLayerEnabled(tiled3DLayer || bg_palette_);
        nds_->GPU.GPU2D_A.SetWindowlessAffineRows(summon_hud_);
        nds_->GPU.GPU2D_B.SetWindowlessAffineRows(summon_hud_ || kartModels);
        nds_->GPU.GPU2D_A.SetOpaque3DSeedEnabled(opaque_3d_seed_ || tiled3DLayer, tiled3DLayer);
        nds_->GPU.GPU2D_A.SetZeroBrightnessEnabled(zero_brightness_);
        nds_->GPU.GPU2D_B.SetZeroBrightnessEnabled(zero_brightness_);
        // This service always publishes melonDS's native software output.
        // HiresPosition is only read by its OpenGL/compute renderers, while
        // calculating it costs two 64-bit divisions for every accepted
        // vertex on the Cortex-A9.
        nds_->GPU.GPU3D.SetHighResolutionCoordinatesEnabled(false);
        nds_->GPU.GPU3D.SetIntegralTextureSpansEnabled(
            integral_texture_spans_ || raster_only_integral_texture_spans_);
        nds_->GPU.GPU3D.SetPositionalDamageProbeEligible(dawn_damage_probe_);
        nds_->GPU.GPU3D.SetSpriteRasterSpansWithoutAA(sprite_spans_without_aa_);
        nds_->GPU.GPU3D.SetSpriteTilesWithoutAA(sprite_spans_without_aa_);
        nds_->GPU.GPU3D.SetCoveredSpriteTiles(sprite_spans_without_aa_);
        nds_->GPU.GPU3D.SetFixedWClipRejectEnabled(fixed_w_clip_reject_);
        nds_->GPU.GPU3D.SetColoredQuadsEnabled(colored_quads_);
        // The qualified Batman cartridge uses flat vertex colors across its textured quads.
        nds_->GPU.GPU3D.SetSpanTexelReuseEnabled(colored_quads_);
        nds_->GPU.GPU3D.SetTintedRectanglesEnabled(colored_quads_);
        nds_->GPU.GPU3D.SetBlendedTilesEnabled(colored_quads_);
        nds_->GPU.GPU3D.SetNarrowTintedTilesEnabled(colored_quads_);
        nds_->GPU.GPU3D.SetTileTintCacheEnabled(colored_quads_);
        nds_->GPU.GPU3D.SetSkipEmptyTintedRows(colored_quads_);
        nds_->GPU.GPU3D.SetVisibleTileScheduling(colored_quads_);
        nds_->GPU.GPU3D.SetHorizontalFirstQuadsEnabled(sprite_spans_without_aa_);
        nds_->GPU.GPU3D.SetSpriteRasterSpansEnabled(
            sprite_raster_spans_ || raster_only_sprite_spans_ || row_depth_rectangles_);
        nds_->GPU.GPU3D.SetCompareSubmittedPolygons(lunar_knights_);
        nds_->GPU.GPU3D.SetRowDepthRectanglesEnabled(row_depth_rectangles_);
        if (matched_display_test_ && deferredModels && !arm_video_engine_b_only_)
            nds_->GPU.GPU3D.EnableDeferredModelOutput();
        nds_->GPU.TrackTextureUploadPages = lighting_result_reuse_;
        nds_->GPU.BatchSpritePriorities = lighting_result_reuse_ || strange_journey_profile_ || lunar_knights_;
        nds_->GPU.GPU3D.SetFilterUnchangedTextureBlocks(cop_street_renderer_ || lighting_result_reuse_);
        matrix_prefix_.reset();
        matrix_prefix_.materialVector(material_vector_);
        matrix_prefix_.reuse_box_tests(lunar_knights_);
        kart_on_demand_ = paired_texcoords_ && matrix_prefix_mode_ == 2 &&
            nds_->ARM9ClockShift == 1;
        kart_pending_ = kart_tail_ = 0;
        kart_seed_ready_.store(false, std::memory_order_relaxed);
        if (kart_on_demand_) matrix_prefix_.invalidate();
        if (mkds_b_batch_) *mkds_b_batch_ = {};

        active_prefix_snapshot_ = nullptr;
        active_prefix_published_ = false;
        active_kart_credit_ = 0;
        arm_video_shadow_ = nds4mister::ArmVideoShadow {};
        if (asynchronous_plane_publication_ || arm_video_render_shadow_ ||
            arm_video_engine_b_only_) {
            // Restore the measured fast ARM-video split: CPU0 rasterizes the
            // preceding 3D frame while CPU1 replays commands and draws 2D.
            // Do not also start the engine-B helper on CPU0; two renderer
            // workers competing there made complete frames slower. The later
            // polygon-RAM fences and complete-frame publication remain the
            // ownership boundary for this pipelined 3D worker.
            constexpr bool Threaded3D = true;
            constexpr bool Parallel2D = false;
            // Matched display composes both screens from one completed 3D
            // job. Its two-core raster already joins before releasing the
            // final-pass rows; consume one completion fence before 2D reads
            // the buffer instead of 192 unlabelled scanline tokens.
            const bool FullFrame3D =
                !arm_video_render_shadow_ || matched_display_test_;
            melonDS::RendererSettings settings {
                1, Threaded3D, false, false,
                arm_video_render_shadow_ || arm_video_engine_b_only_,
                // Full-video lookahead caches row-zero 3D at sprite phase
                // 262. Matched mode deliberately starts that render at zero;
                // retain production B caching and use B-only composition
                // caching in paired mode, without future-3D lookahead.
                Parallel2D, !matched_display_test_ &&
                    (arm_video_render_shadow_ || arm_video_engine_b_only_),
                pipeline_profile_enabled_, FullFrame3D,
                arm_video_engine_b_only_, engine_b_pixels_enabled_,
                matched_display_test_, matched_engine_a_only_};
            settings.PreparedSpriteLineReuse = summon_hud_ || integral_texture_spans_ ||
                (lighting_result_reuse_ && raster_only_integral_texture_spans_);
            settings.Pinball2DCache = pinball_2d_;
            settings.TrustedPaletteRevisions = matched_display_test_ &&
                (summon_hud_ || integral_texture_spans_ || raster_only_integral_texture_spans_);
            // Only reuse the already completed current 3D row. The legacy
            // full-video lookahead remains disabled in matched mode.
            settings.PairedACache = matched_display_test_ &&
                nds4mister::replay::paired_a_cache_enabled(paired_a_cache_,
                    std::getenv("NDS4MISTER_PAIRED_A_CACHE"));
            if (golden_sun_display_ && !settings.EngineBOnly && !settings.EngineAOnly)
                golden_sun_dual_settings_ = settings;
            auto& renderer = nds_->GPU.GetRenderer();
            renderer.SetRenderSettings(settings);
            if (auto* software = dynamic_cast<melonDS::SoftRenderer*>(&renderer))
                software->SetExternalBMappingTracking(
                    lighting_result_reuse_ && settings.PairedBCache && settings.PreparedSpriteLineReuse);
            if (Threaded3D) {
                // SoftRenderer3D::SetThreaded() starts one render job while
                // enabling its worker. Consume that job's complete-frame
                // fence before the first real H3D frame. The plane-only path
                // intentionally does not publish per-scanline tokens.
                renderer.Finish3DRendering();
                for (std::uint32_t y = 0; y < PlaneHeight; ++y) {
                    if (!renderer.Get3DScanline(y))
                        return fail(
                            FaultBadFrame,
                            "melonDS startup 3D render returned a null line");
                }
            }
        }
        last_timestamp_ = 0;
        have_timestamp_ = false;
        frame_pending_ = false;
        packet_pending_ = false;
        packet_saw_swap_ = false;
        packet_timestamp_ = 0;
        pending_geometry_commands_ = 0;
        pending_external_vram_mask_ = 0;
        arm_render_pending_ = false;
        arm_render_cancel_cooldown_ = false;
        arm_render_expected_alpha_ = false;
        arm_render_visibility_generation_ = 0;
        arm_video_phase_started_ = false;
        matched_next_line_ = 0;
        arm_video_renderer_started_ = false;
        arm_video_render_in_flight_ = false;
        arm_video_render_this_frame_ = false;
        last_spirit_capture_ = {};
        last_kart_capture_ = {};
        arm_video_skipped_frames_ = 0;
        matched_recovery_pacer_.reset();
        last_upper_polygons_ = 0;
        matched_3d_revision_valid_ = false;
        arm_video_frame_ready_ = false;
        golden_sun_scene_marker_ = 0;
        golden_sun_valid_.fill(false);
        arm_video_frame_ = 0;
        arm_video_completed_index_ = -1;
        arm_video_sparse_frame_ = 0;
        arm_video_sparse_last_line_ = -1;
        arm_video_last_line_ = -1;
        map_rows_ = {};
        radiant_finishing_capture_ = 0;
        late_blank_armed_[0] = late_blank_armed_[1] = false;
        late_blank_hold_ = false;
        late_blank_held_.clear();
        engine_b_latest_ready_ = false;
        engine_b_latest_screen_ = false;
        engine_b_latest_frame_number_ = 0;
        engine_b_copied_bytes_ = 0;
        engine_b_refresh_pacer_.reset();
        engine_b_forced_refreshes_ = 0;
        pending_frame_expected_alpha_ = false;
        plane_visibility_filter_.reset();
        completed_plane_generation_ = 0;
        completed_plane_scroll_ = 0;
        published_plane_generation_.store(0, std::memory_order_relaxed);
        texture_trace_records_.clear();
        completed_texture_trace_.clear();
        texture_trace_state_ = frame_packet::DiagnosticCrcInitial;
        completed_trace_valid_ = false;
        replay_read_index_ = 0;
        replay_write_index_ = 0;
        replay_state_.reset();
        replay_wake_.reset();
        replay_queue_high_water_.store(0, std::memory_order_relaxed);
        latest_replay_frame_.store(0, std::memory_order_relaxed);
        replay_catchup_pacer_.reset();
        replay_catchup_budget_.reset();
        catchup_visibility_taint_.reset();
        replay_frame_active_ = false;
        replay_frame_skip_render_ = false;
        replay_frame_discard_geometry_ = false;
        replay_active_frame_ = 0;
        replay_geometry_discard_frames_ = 0;
        arm_render_cancel_requests_.store(0, std::memory_order_relaxed);
        arm_render_cancellations_.store(0, std::memory_order_relaxed);
        replay_stop_.store(false, std::memory_order_relaxed);
        replay_packets_applied_.store(0, std::memory_order_relaxed);
        replay_slot_capacity_growths_.store(0, std::memory_order_relaxed);
        replay_slot_reuses_.store(0, std::memory_order_relaxed);
        publication_active_index_ = -1;
        publication_filling_index_ = -1;
        publication_queue_read_index_ = 0;
        publication_queue_write_index_ = 0;
        publication_queue_count_ = 0;
        publication_queue_high_water_.store(0, std::memory_order_relaxed);
        if (runtime_telemetry_) runtime_telemetry_->reset(session_);
        if (pacing_trace_enabled_)
            pacing_counter(nds4mister::crash::PacingMetric::Enabled).store(1, std::memory_order_relaxed);
        return true;
    }

    std::uint32_t replay_queue_count() const noexcept
    {
        return replay_state_.count();
    }

    bool queued_field_swap(std::uint32_t frame, unsigned count, bool short_list) const noexcept
    {
        // The worker owns the current slot. count() acquired the following
        // immutable slots. Only inspect those already published, never wait.
        // Even a short burst can contain a whole swap with linked models.
        // Never look beyond the published snapshot or the normal limit.
        if (!count || count > 16u || (count < 13u && !short_list))
            return false;
        auto index = replay_read_index_;
        for (unsigned i = 0; i < count; ++i) {
            const auto& p = replay_queue_[index];
            if (p.visible_swap) return p.swap_lcd == frame;
            if (++index == ReplayArenaCapacity) index = 0;
        }
        return false;
    }

    bool replay_queue_has_capacity()
    {
        const auto snapshot = replay_state_.consumer_snapshot();
        const auto published = snapshot.published;
        auto claimed = snapshot.claimed;
        if (published - claimed != ReplayQueueCapacity)
            return true;

        const auto full_polls = replay_queue_full_polls_.fetch_add(
            1, std::memory_order_relaxed) + 1;
#ifdef __linux__
        // The HPS queue count is also its futex word. FUTEX_WAIT closes the
        // dequeue-before-sleep race by checking the count in the kernel, so a
        // saturated producer parks without mutex arbitration or periodic
        // scheduler polling on the replay CPU.
        const timespec timeout {0, 1000000};
        (void)replay_futex_wait(
            replay_state_.claimed_word(), claimed, &timeout);
#else
        std::unique_lock<std::mutex> lock(replay_mutex_);
        replay_cv_.wait_for(
            lock, std::chrono::milliseconds(1), [this] {
                return replay_stop_.load(std::memory_order_acquire) ||
                    replay_queue_count() != ReplayQueueCapacity;
            });
#endif
        if ((full_polls & 31u) == 0) publish_runtime_telemetry();
        claimed = replay_state_.consumer_snapshot().claimed;
        return published - claimed != ReplayQueueCapacity;
    }

    PollResult poll_replay_input()
    {
        // Select once per packet. Keep Kart lookahead and its marker
        // checks out of the inner loop for other cartridges.
        if (mkds_b_batch_ || kart_on_demand_ || fpga3d::kartTextureBanks)
            return poll_replay_input_impl<true>();
        return poll_replay_input_impl<false>();
    }

    template<bool Kart>
    PollResult poll_replay_input_impl()
    {
        if (!shared_session_current(true))
            return fail_result(
                FaultBadSession, "H3D1 session changed during packet polling");
        heartbeat();

        // Ownership can advance only after the complete immutable packet has
        // room in the local replay ring. The worker is the sole reader and can
        // only reduce this count, so one pre-begin capacity check is enough.
        if (!replay_queue_has_capacity()) {
            nsmb_replies_.disarm();
            nsmb_replies_.endEarlyPoll();
            field_reply_.disarm();
            return PollResult::Empty;
        }

        // The producer exclusively owns the current free tail slot until it
        // publishes queue_count below. ReplayArenaCapacity has one more slot
        // than the bounded wait queue, so write_index cannot wrap onto the
        // worker-owned active head.
        auto& packet = replay_queue_[replay_write_index_];
        const auto slot_capacity_before = packet.records.capacity();
        nds4mister::replay::QueryPriorityBackend priority_backend;
        nds4mister::replay::ScopedQueryPriority query_priority(priority_backend,false);
        const bool eligible = material_vector_ && player_four_ && nsmb_replies_.twoPacketTail() && bg_palette_ && scoped_query_priority_ &&
            !phantom_models_.active() && !field_lists_.active() &&
            !gx_capture_ && texture_trace_path_.empty();
        if (!consumer_.begin(packet_header_, packet.records,eligible ? &query_priority : nullptr)) {
            query_priority.release();
            if (consumer_.local_faults())
                return consumer_fault_result(
                    "frame-packet consumer rejected a packet");
            return PollResult::Empty;
        }
        const bool startedEarly=query_priority.active();
        query_priority.checkpoint();
        if (!shared_session_current(true)) {
            query_priority.release();
            return fail_result(
                FaultBadSession,
                "H3D1 changed while acquiring a frame packet");
        }
        // Keep diagnostics on the expanded stream. The queue can reference a
        // model only with a checked cartridge table and complete shape grammar.
        packet.field_links.clear();
        const bool link_shapes = bones_ && bg_palette_ && matrix_prefix_mode_ &&
            !phantom_models_.active() && !field_lists_.active() && !gx_capture_ &&
            !pipeline_profile_enabled_ && texture_trace_path_.empty();
        if (bones_ && !bones_->expand(packet.records, link_shapes ? &packet.field_links : nullptr))
            return fail_result(FaultBadEvent, "Invalid NSMB geometry reference");
        const bool use_phantom_links = phantom_models_.active() && matrix_prefix_mode_ &&
            !field_lists_.active() && !gx_capture_ && !pipeline_profile_enabled_ &&
            texture_trace_path_.empty();
        if(phantom_models_.active() && !phantom_models_.expand(packet.records,
                use_phantom_links ? &packet.field_links : nullptr))
            return fail_result(FaultBadEvent,"Invalid Phantom Hourglass geometry");
        const bool link_models = linked_field_models_ && field_lists_.active() &&
            matrix_prefix_mode_ && !gx_capture_ && !pipeline_profile_enabled_ &&
            texture_trace_path_.empty();
        // An installed model table must be expanded even in games that
        // do not use the original field vertex and scheduling shortcuts.
        if (field_lists_.active() && !field_lists_.expand(packet.records,
                link_models ? &packet.field_links : nullptr))
            return fail_result(FaultBadEvent, "Invalid field reference");
        // Leave the scheduling thresholds in units of expanded records.
        auto service_records = packet.records.size();
        if (link_shapes) {
            for (const auto& link : packet.field_links)
                service_records += bones_->model(link.id).size() - 1;
        }
        if (timeline_) {
            const auto query = !packet.records.empty() &&
                frame_packet::record_kind(packet.records.back()) ==
                    frame_packet::RecordKind::GxReadbackFence ?
                packet.records.back().address_or_aux : 0u;
            trace(TimelineLane::Intake, TimelineKind::AcquireBegin,
                packet_header_.packet_sequence, packet_header_.frame,
                // Previous HBlank plus one, bit 16 marks ordinary follow-ups.
                bg_palette_ && query ? (timeline_input_line_ + 1u) |
                    (nsmb_replies_.ordinaryFollowUp(packet_header_.frame) ? 65536u : 0u) |
                    (nsmb_replies_.earlyPoll() ? 131072u : 0u) :
                    (bg_palette_ && nsmb_replies_.earlyPoll() ? 131072u : 0u), query,
                nds4mister::crash::CausalTimeline::micros(consumer_.acquisition_started()));
            trace(TimelineLane::Intake, TimelineKind::AcquireEnd,
                packet_header_.packet_sequence, packet_header_.frame,
                static_cast<std::uint32_t>(service_records), query);
        }
        // Do not restart an expired deadline. The same budget covers
        // acquisition, validation and reply on committed NSMB queries.
        if (!startedEarly &&
            scoped_query_priority_ && !packet.records.empty() &&
            (useQueryPriority(bg_palette_, service_records, short_reply_limit_) ||
             (material_vector_ && player_four_ && matrix_prefix_.heavyMaterials() &&
              nsmb_replies_.combinedQuery(packet_header_.frame, service_records, short_reply_limit_)) ||
             (material_vector_ && player_four_ && bg_palette_ && nsmb_replies_.onePacketTail() &&
              service_records>128u && service_records<=1024u &&
              packet_header_.flags==frame_packet::FlagContinuation &&
              !phantom_models_.active() && !field_lists_.active() &&
              !gx_capture_ && texture_trace_path_.empty())) &&
            (!bg_palette_ || !nsmb_replies_.ordinaryFollowUp(packet_header_.frame)) &&
            frame_packet::record_kind(packet.records.back()) ==
                frame_packet::RecordKind::GxReadbackFence) query_priority.start();
        packet_pending_ = true;
        auto input_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_ || pacing_trace_enabled_)
            input_started = std::chrono::steady_clock::now();

        packet.header = packet_header_;
        if (Kart && kart_on_demand_ && kart_pending_) {
            // While the DS waits it may emit LCD-only packets. They cannot
            // change an idle matrix bank. Do not adopt a stale seed after
            // any possible intervening write or a different request.
            if (kart_seed_ready_.load(std::memory_order_acquire)) {
                if (kart_seed_id_ == kart_pending_) {
                    matrix_prefix_ = std::move(kart_seed_);
                    kart_tail_ = 8;
                }
                kart_seed_ready_.store(false, std::memory_order_release);
                kart_pending_ = 0;
            } else {
                for (const auto& e : packet.records)
                    if (frame_packet::record_kind(e) != frame_packet::RecordKind::HBlank) {
                        kart_pending_ = 0;
                        break;
                    }
            }
        }
        packet.prefix_snapshot[0] = 0;
        packet.prefix_published = false;
        packet.kart_fence_credit = 0;

        if (pipeline_profile_enabled_ || pacing_trace_enabled_)
            packet.readback_received = !packet.records.empty() &&
                frame_packet::record_kind(packet.records.back()) ==
                    frame_packet::RecordKind::GxReadbackFence ?
                input_started : std::chrono::steady_clock::time_point {};
        packet.kart = {};
        bool saw_swap = false;
        // The existing list verifier requires complete BEGIN/END pairs,
        // no matrix writes and no incomplete VTX_16 parameters.
        unsigned shape_index=0;
        auto next_shape=bones_ && matrix_prefix_mode_ && !gx_capture_ &&
            !pipeline_profile_enabled_ && texture_trace_path_.empty() ?
            bones_->next_slice(0) : std::size_t(-1);
        unsigned phantom_index=0;
        auto next_phantom=use_phantom_links ? phantom_models_.start(0) : std::size_t(-1);
        unsigned slice_index=0;
        auto next_slice=field_vertices_ ? field_lists_.next_slice(0) : std::size_t(-1);
        // With no matrix shadow or diagnostics, the intake side only
        // validates tag triples. The replay worker still sees every word.
        const bool kartValidateRuns = Kart && kart_on_demand_ && !matrix_prefix_.valid() &&
            !bones_ && !use_phantom_links && !field_vertices_ &&
            !gx_capture_ && !pipeline_profile_enabled_ && texture_trace_path_.empty();
        for (std::size_t index = 0; index < packet.records.size(); ++index) {
            // Do not let an unusually expensive prefix retain extra priority
            // indefinitely. Check every64 records; a single record (including
            // a bounded deferred-prefix drain) may exceed the target budget.
            if ((index & 63u) == 0) query_priority.checkpoint();
            const auto& record = packet.records[index];
            const bool final_record = index + 1 == packet.records.size();
            if (saw_swap)
                return fail_result(
                    FaultBadFrame,
                    "record followed SWAP_BUFFERS in one frame packet");
            const auto kind = frame_packet::record_kind(record);
            if (kartValidateRuns && kind == frame_packet::RecordKind::GxPacked &&
                !matrix_prefix_.valid()) {
                // Bound each run at both existing service checkpoints. Keep
                // NOP payload and SWAP placement checks on the scalar path.
                const auto limit = std::min<std::size_t>(
                    packet.records.size()-index, std::min<std::size_t>(
                        64u-(index&63u), HeartbeatPollInterval-heartbeat_poll_count_));
                std::size_t n=0;
                for (; n<limit; ++n) {
                    const auto& item=packet.records[index+n];
                    if (frame_packet::record_kind(item)!=frame_packet::RecordKind::GxPacked ||
                        !kartPackedTags(item.metadata)) break;
                }
                if (n) {
                    events_applied_+=3*n;
                    heartbeat_poll_count_+=static_cast<std::uint32_t>(n-1);
                    heartbeat();
                    index+=n-1;
                    continue;
                }
            }
            if (Kart && mkds_b_batch_) {
                auto reject = [&](unsigned index) {
                    auto& st=kart_stops_[index];
                    ++st.count;
                    st.last_tag=record.metadata;
                    st.last_data=record.data;
                    packet.kart.stop();
                };
                using K = frame_packet::RecordKind;
                if (kind == K::HBlank) {
                    if (record.address_or_aux == 0 || record.address_or_aux == 192)
                        packet.kart.line(record.address_or_aux);
                } else if (kind == K::GxReadbackFence) reject(0);
                else if (kind == K::GxRegister || kind == K::Gpu2DRegister) {
                    const auto addr = record.address_or_aux & ~3u;
                    // The map refresh rewrites the same B display word twice.
                    // Only accept the precise full write in the batch parser.
                    // The consumer separately requires B to have that value.
                    const bool redundantB = record.address_or_aux == 0x04001000u &&
                        (record.metadata & 0xfffffu) == 0xf0205u &&
                        record.data == nds4mister::replay::MkdsBUpdateBatch::RaceDisplay;
                    // The current A/B controls are also checked by kartScene.
                    const bool redundantA = record.address_or_aux == 0x04000000u &&
                        (record.metadata & 0xfffffu) == 0xf0205u && record.data == 0x1f108u;
                    if (addr == 0x04001000u && !redundantB) reject(1);
                    if (addr == 0x04000000u && !redundantA) reject(2);
                    if (addr == 0x04000064u) reject(3);
                    if (addr == 0x04000304u) reject(4);
                }
            }
            if (kind == frame_packet::RecordKind::HBlank && bg_palette_)
                nsmb_replies_.noteLine(record.address_or_aux);
            if (kind == frame_packet::RecordKind::HBlank && (timeline_ || field_lists_.active())) {
                timeline_input_lcd_ = static_cast<std::uint32_t>(record.data);
                timeline_input_line_ = record.address_or_aux;
                if (timeline_ && (record.address_or_aux == 0 || record.address_or_aux == 192))
                    trace(TimelineLane::Intake, TimelineKind::InputLcd,
                        packet_header_.packet_sequence, timeline_input_lcd_,
                        timeline_input_line_, packet_header_.frame);
            }
            if (index==next_shape) {
                const auto& block=bones_->slice(shape_index);
                next_shape=bones_->next_slice(++shape_index);
                if (matrix_prefix_.valid() && !(matrix_prefix_.status() & 0x08000000u)) {
                    query_priority.checkpoint();
                    bones_->applyShapePrefix(block.model,matrix_prefix_);
                    events_applied_+=block.events;
                    index+=block.size-1;
                    heartbeat();
                    continue;
                }
                // A busy prefix cannot use the shape summary. Replay the
                // checked commands in order, including every matrix restore.
                if (link_shapes) {
                    std::size_t n=0;
                    for (const auto& command : bones_->model(block.model)) {
                        if ((n++ & 63u)==0) query_priority.checkpoint();
                        if (!apply_matrix_prefix(command,packet)) return PollResult::Fault;
                    }
                    events_applied_+=block.events;
                    heartbeat();
                    continue;
                }
            }
            if (index==next_phantom) {
                const auto& range=phantom_models_.range(phantom_index);
                next_phantom=phantom_models_.start(++phantom_index);
                // BEGIN latches the current polygon attributes. Only an idle
                // prefix can summarize the intervening vertex-only commands.
                if (range.events && matrix_prefix_.valid() &&
                    !(matrix_prefix_.status() & 0x08000000u)) {
                    query_priority.checkpoint();
                    matrix_prefix_.command(0x40,0);
                    events_applied_+=range.events;
                } else {
                    // Do not summarize an outstanding swap, test, or partial vertex.
                    unsigned offset=0;
                    for (const auto& command : phantom_models_.model(range.id)) {
                        if ((offset++ & 63u)==0) query_priority.checkpoint();
                        if (!apply_matrix_prefix(command,packet)) return PollResult::Fault;
                    }
                    events_applied_+=range.events;
                }
                heartbeat();
                continue;
            }
            if (index==next_slice) {
                const auto& block=field_lists_.slice(slice_index);
                next_slice=field_lists_.next_slice(++slice_index);
                // Busy, swapped and partial commands follow the original path.
                // Replay still consumes every vertex in its original order.
                if (matrix_prefix_mode_ && !(matrix_prefix_.status() & 0x08000000u)) {
                    query_priority.checkpoint();
                    matrix_prefix_.command(0x40,0);
                    events_applied_+=block.events;
                    index+=block.size-1;
                    heartbeat();
                    continue;
                }
                // A partial or busy prefix needs the individual commands even
                // when the replay packet stores only the model reference.
                if (block.model != FieldLists::NoModel) {
                    std::size_t n=0;
                    for (const auto& command : field_lists_.model(block.model)) {
                        if ((n++ & 63u)==0) query_priority.checkpoint();
                        if (!apply_matrix_prefix(command,packet)) return PollResult::Fault;
                    }
                    events_applied_+=block.events;
                    heartbeat();
                    continue;
                }
            }
            if ((colored_quads_ || bg_palette_ || field_vertices_ || fpga3d::kartTextureBanks) &&
                frame_packet::packed_vertex_words(record)) {
                // These words accept any 32-bit payload. The matrix prefix is
                // their only intake-side consumer; the renderer still replays all three.
                if (matrix_prefix_mode_) {
                    matrix_prefix_.vertex_triplet(
                        frame_packet::packed_gx_tag(record, 0), frame_packet::packed_gx_tag(record, 1),
                        frame_packet::packed_gx_tag(record, 2), frame_packet::packed_gx_data(record, 0),
                        frame_packet::packed_gx_data(record, 1), frame_packet::packed_gx_data(record, 2));
                }
                events_applied_ += 3;
                heartbeat();
                continue;
            }
            if (kind == frame_packet::RecordKind::GxPacked) {
                if (!valid_packed_gx_record(record))
                    return fail_result(
                        FaultBadEvent, "invalid packed GX record");
                for (std::size_t command_index = 0;
                     command_index < 3; ++command_index) {
                    if (frame_packet::packed_gx_tag(
                            record, command_index) != 0x50)
                        continue;
                    if (command_index != 2 ||
                        packet_header_.flags !=
                            frame_packet::FlagFrameEnd ||
                        !final_record)
                        return fail_result(
                            FaultBadFrame,
                            "packed SWAP_BUFFERS was not the final command");
                    saw_swap = true;
                }
            } else if (kind == frame_packet::RecordKind::GxCommand) {
                if (!valid_gx_record(record))
                    return fail_result(
                        FaultBadEvent, "invalid normalized GX command record");
                if (frame_packet::record_tag(record) == 0x50) {
                    if (packet_header_.flags !=
                            frame_packet::FlagFrameEnd ||
                        !final_record)
                        return fail_result(
                            FaultBadFrame,
                            "SWAP_BUFFERS was not the final FRAME_END record");
                    saw_swap = true;
                }
            }
            if (!texture_record_fits(record)) return PollResult::Fault;
            if (!retain_texture_record(record)) return PollResult::Fault;
            if (matrix_prefix_mode_ && !apply_matrix_prefix(record, packet))
                return PollResult::Fault;
            events_applied_ +=
                kind == frame_packet::RecordKind::GxPacked ? 3 : 1;
            heartbeat();
        }

        query_priority.checkpoint();
        if (packet_header_.flags == frame_packet::FlagContinuation) {
            if (saw_swap)
                return fail_result(
                    FaultBadFrame,
                    "continuation packet contained SWAP_BUFFERS");
        } else if (packet_header_.flags == frame_packet::FlagFrameEnd) {
            if (!texture_trace_path_.empty() &&
                !consumer_.terminal_diagnostic_verified())
                return fail_result(
                    FaultBadEvent,
                    "terminal packet lacks verified H3V1 data");
            if (!texture_trace_matches_verifier()) return PollResult::Fault;
            complete_texture_trace();
        } else {
            return fail_result(
                FaultBadEvent, "invalid frame-packet flags");
        }

        if (!consumer_.accept_all_records())
            return fail_result(
                FaultBadEvent,
                "frame-packet batch acknowledgement failed");

        if (!shared_session_current(true))
            return fail_result(
                FaultBadSession,
                "H3D1 changed before queued packet acknowledgement");
        if (!consumer_.acknowledge())
            return consumer_fault_result(
                "queued frame packet acknowledgement failed");
        // A busy prefix is an intermediate state, not a settled matrix
        // generation. FFT A2's startup reuses the preceding projection when
        // these replies bypass ordered replay, stretching its logos into
        // clipped rectangles even though each snapshot verifies later.
        // Let the existing owner retire busy/partial work; keep the prefix
        // eligible so the next settled query can still reply immediately.
        nsmb_replies_.disarm();
        field_reply_.disarm();
        std::uint64_t replyStamp = 0;
        if (matrix_prefix_mode_ == 2 && packet.prefix_snapshot[0] &&
            (!(packet.prefix_snapshot[gx_readback::StatusWord] & 0x08000001u) ||
             (Kart && kart_on_demand_ && matrix_prefix_.kartFrozen()))) {
            // Keep the canonical response for local replay verification.
            // Only the prepared reader understands the additional transforms.
            gx_readback::Snapshot packet_copy;
            bool four = false;
            if (player_four_ && matrix_prefix_.playerFourPending()) {
                packet_copy = packet.prefix_snapshot;
                four = matrix_prefix_.playerFour(&packet_copy[gx_readback::ClipWord],
                                                &packet_copy[gx_readback::VectorWord]);
            }
            if (!publish_prefix_snapshot(four ? packet_copy : packet.prefix_snapshot))
                return PollResult::Fault;
            packet.prefix_published = true;
            if (short_field_poll_)
                field_reply_.reply(packet.records.size(), std::chrono::steady_clock::now());
            if (bg_palette_)
                nsmb_replies_.reply(packet_header_.frame, std::chrono::steady_clock::now(), four);
            if (bg_palette_ && timeline_)
                replyStamp = nds4mister::replay::QueryPriorityBackend::now_us();
            else
                trace(TimelineLane::Intake, TimelineKind::QueryFastReply,
                packet_header_.packet_sequence, packet_header_.frame,
                packet.records.back().address_or_aux);
            if (pipeline_profile_enabled_)
                record_plain_profile_sample(matrix_prefix_reply_samples_,
                    matrix_prefix_reply_total_ns_, matrix_prefix_reply_max_ns_,
                    packet.readback_received);
            if (pacing_trace_enabled_)
                pacing_span(nds4mister::crash::PacingMetric::GxFastReplies,
                    nds4mister::crash::PacingMetric::GxFastUs,
                    nds4mister::crash::PacingMetric::GxFastMaxUs,
                    packet.readback_received);
        }
        if (replyStamp) {
            // Retain the reply timestamp. In NSMB traces, the previously
            // unused second word holds the elapsed restore time and a flag
            // indicating whether the boost was still active at release.
            using Clock = nds4mister::replay::QueryPriorityBackend;
            const bool boosted = query_priority.active();
            const auto before = Clock::now_us();
            query_priority.release();
            const auto elapsed = Clock::now_us() - before;
            const auto duration = elapsed > 0x7fffffffu ? 0x7fffffffu :
                static_cast<std::uint32_t>(elapsed);
            trace(TimelineLane::Intake, TimelineKind::QueryFastReply,
                packet_header_.packet_sequence, packet_header_.frame,
                packet.records.back().address_or_aux,
                duration | (boosted ? 0x80000000u : 0u), replyStamp);
            if (startedEarly)
                trace(TimelineLane::Intake,static_cast<TimelineKind>(23),
                    packet_header_.packet_sequence,packet_header_.frame,
                    service_records,boosted);
        } else {
            query_priority.release();
        }
        if (pacing_trace_enabled_) {
            using M = nds4mister::crash::PacingMetric;
            if (saw_swap)
                pacing_counter(M::GxSwapsInput).fetch_add(1, std::memory_order_relaxed);
            if (packet.readback_received != std::chrono::steady_clock::time_point {}) {
                pacing_counter(M::GxQueries).fetch_add(1, std::memory_order_relaxed);
                if (!packet.prefix_published) {
                    const bool busy_prefix = matrix_prefix_mode_ == 2 &&
                        packet.prefix_snapshot[0] &&
                        (packet.prefix_snapshot[gx_readback::StatusWord] & 0x08000001u);
                    pacing_counter(busy_prefix ? M::GxPrefixBusyFallback :
                        M::GxPrefixUnavailableFallback).fetch_add(1, std::memory_order_relaxed);
                }
            }
        }
        packet_pending_ = false;
        ++packets_applied_;

        if (packet.records.capacity() > slot_capacity_before)
            replay_slot_capacity_growths_.fetch_add(
                1, std::memory_order_relaxed);
        else
            replay_slot_reuses_.fetch_add(1, std::memory_order_relaxed);

        // Store this with the published packet, never on a shared live cursor.
        if (Kart && kart_on_demand_) {
            if (!packet.records.empty() && frame_packet::record_kind(packet.records.back()) ==
                frame_packet::RecordKind::GxReadbackFence) {
                kart_tail_ = 8;
                if (!packet.prefix_published)
                    kart_pending_ = packet.records.back().address_or_aux;
            } else if (saw_swap && kart_tail_ && !--kart_tail_) {
                matrix_prefix_.invalidate();
            }
        }
        if (Kart && mkds_b_batch_ && saw_swap) packet.kart.add(kart_horizon::Markers::Swap);
        packet.visible_swap = saw_swap && timeline_input_line_ < 192u;
        packet.swap_lcd = timeline_input_lcd_;
        if (saw_swap)
            trace(TimelineLane::Intake, TimelineKind::InputSwap,
                packet_header_.packet_sequence, timeline_input_lcd_,
                timeline_input_line_, packet_header_.frame);
        const auto record_count = service_records;
        if (bg_palette_)
            nsmb_replies_.finishPacket(static_cast<unsigned>(record_count),
                                        packet.prefix_published, saw_swap);
        trace(TimelineLane::Intake, TimelineKind::InputQueued,
            packet_header_.packet_sequence, packet_header_.frame,
            static_cast<std::uint32_t>(record_count), saw_swap ? 1u : 0u);
        replay_write_index_ =
            (replay_write_index_ + 1) % ReplayArenaCapacity;
        // Release-publish the completely populated slot. Only the producer
        // writes this cache-line-separated index; the replay worker's acquire
        // load makes every header/vector write visible without a contended
        // counter RMW or replay_mutex_ on each packet.
        const auto publication = replay_state_.publish(packet_header_.frame);
        const auto queue_count = publication.count();
        const auto high_water = replay_queue_high_water_.load(
            std::memory_order_relaxed);
        if (queue_count > high_water)
            replay_queue_high_water_.store(
                queue_count, std::memory_order_relaxed);
        if (pipeline_profile_enabled_) {
            replay_input_records_.fetch_add(
                record_count, std::memory_order_relaxed);
            record_profile_sample(
                replay_input_packets_, replay_input_total_ns_,
                replay_input_max_ns_, input_started);
        }
        if (replay_wake_.notify()) {
#ifdef __linux__
            replay_futex_wake(replay_wake_.word());
#else
            // Registered sleepers alone need the CV mutex. The event
            // generation also closes publication-before-wait races.
            std::lock_guard<std::mutex> lock(replay_mutex_);
            replay_cv_.notify_one();
#endif
        }
        return PollResult::Applied;
    }

    void enqueue_trusted_replay_geometry_command(
        std::uint8_t command, std::uint32_t data)
    {
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
        observe_geometry_command(command, data);
#endif
        // poll_replay_input() validated this immutable private packet before
        // acknowledging its shared H3B slot. Rechecking every command here
        // made the replay worker validate the same high-volume GX stream two
        // more times after ownership had already transferred.
        if (command == 0x50) {
            packet_saw_swap_ = true;
            if (golden_sun_display_) observe_golden_sun_swap(data);
        }
        nds_->GPU.GPU3D.WriteExternalNormalizedCommand(command, data);
    }

    bool enqueue_replay_geometry_command(
        std::uint8_t command, std::uint32_t data)
    {
        if (!valid_gx_command(command) || (command == 0 && data != 0))
            return fail(FaultBadEvent, "invalid normalized GX command record");
        if (packet_saw_swap_)
            return fail(
                FaultBadEvent,
                "record followed SWAP_BUFFERS in one frame packet");
        enqueue_trusted_replay_geometry_command(command, data);
        return true;
    }

    bool enqueue_replay_geometry_record(
        const frame_packet::Record& record)
    {
        if (!valid_gx_record(record))
            return fail(FaultBadEvent, "invalid normalized GX command record");
        return enqueue_replay_geometry_command(
            frame_packet::record_tag(record),
            static_cast<std::uint32_t>(record.data));
    }

    static bool geometry_record_kind(frame_packet::RecordKind kind)
    {
        return kind == frame_packet::RecordKind::GxCommand ||
            kind == frame_packet::RecordKind::GxPacked;
    }

    template<bool ScanDuringReplay = false>
    bool apply_replay_geometry_run(
        const frame_packet::Record* records, std::size_t count,
        std::size_t command_count, std::size_t* consumed = nullptr,
        const std::array<std::uint32_t,2>* shape = nullptr)
    {
        if (!records || count == 0 || command_count == 0)
            return fail(FaultBadEvent, "empty mixed GX command run");

        // A preceding VRAM run must publish its texture-cache revision before
        // geometry can consume it. Packed and unpacked GX records are merely
        // two encodings of the same ordered stream, so one mixed run may cross
        // those encoding boundaries without changing any hardware ordering.
        flush_external_vram_revisions();

        constexpr std::uint64_t RawArm9ClockStep = 1u << 16;
        const auto step =
            RawArm9ClockStep >> nds_->ARM9ClockShift;
        const auto limit =
            std::numeric_limits<std::uint64_t>::max() >>
            nds_->ARM9ClockShift;
        if (step == 0 || packet_timestamp_ > limit)
            return fail(FaultBadEvent, "mixed GX run initial timestamp overflow");

        if (command_count > (limit - packet_timestamp_) / step)
            return fail(FaultBadEvent, "mixed GX run timestamp overflow");

#ifndef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
        // NSMB shapes are immutable after indexShapes checks their grammar.
        // No SWAP can occur here. Each slice stops at the original GX flush,
        // even if the next command completes a partial vertex.
        if (shape) {
            while (command_count) {
                const auto n = static_cast<std::uint32_t>(std::min<std::size_t>(
                    command_count, GeometryRunBatch - pending_geometry_commands_));
                nds_->GPU.GPU3D.QueueShapeWords(shape, n);
                pending_geometry_commands_ += n;
                packet_timestamp_ += step * n;
                last_timestamp_ = packet_timestamp_;
                have_timestamp_ = true;
                if (pending_geometry_commands_ == GeometryRunBatch)
                    flush_pending_geometry();
                shape += n;
                command_count -= n;
            }
            return true;
        }
#endif
        const auto enqueue = [this, step](
                                 std::uint8_t command,
                                 std::uint32_t data) {
            enqueue_trusted_replay_geometry_command(command, data);
            packet_timestamp_ += step;
            ++pending_geometry_commands_;
            last_timestamp_ = packet_timestamp_;
            have_timestamp_ = true;
            if (pending_geometry_commands_ == GeometryRunBatch)
                flush_pending_geometry();
        };

        const auto enqueue_packed = [this, step](
                                        const frame_packet::Record& record) {
            const auto tag0 = frame_packet::packed_gx_tag(record, 0);
            const auto tag1 = frame_packet::packed_gx_tag(record, 1);
            const auto tag2 = frame_packet::packed_gx_tag(record, 2);
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
            for (std::size_t i = 0; i < 3; ++i)
                observe_geometry_command(frame_packet::packed_gx_tag(record, i),
                    frame_packet::packed_gx_data(record, i));
#endif
            if (tag0 == 0x50 || tag1 == 0x50 || tag2 == 0x50) {
                packet_saw_swap_ = true;
                if (golden_sun_display_) {
                    const unsigned index = tag0 == 0x50 ? 0 : tag1 == 0x50 ? 1 : 2;
                    observe_golden_sun_swap(frame_packet::packed_gx_data(record, index));
                }
            }
            const std::uint32_t packed_commands =
                static_cast<std::uint32_t>(tag0) |
                (static_cast<std::uint32_t>(tag1) << 8) |
                (static_cast<std::uint32_t>(tag2) << 16);
            nds_->GPU.GPU3D.WriteExternalNormalizedCommandTriple(
                packed_commands,
                frame_packet::packed_gx_data(record, 0),
                frame_packet::packed_gx_data(record, 1),
                frame_packet::packed_gx_data(record, 2));
            packet_timestamp_ += step * 3;
            pending_geometry_commands_ += 3;
            last_timestamp_ = packet_timestamp_;
            have_timestamp_ = true;
            if (pending_geometry_commands_ == GeometryRunBatch)
                flush_pending_geometry();
        };

        for (std::size_t record_index = 0;
             record_index < count; ++record_index) {
            const auto& record = records[record_index];
            const auto kind = frame_packet::record_kind(record);
            if constexpr (ScanDuringReplay) {
                if (!geometry_record_kind(kind)) {
                    *consumed = record_index;
                    return true;
                }
            }
            if (kind == frame_packet::RecordKind::GxCommand) {
                enqueue(
                    frame_packet::record_tag(record),
                    static_cast<std::uint32_t>(record.data));
                continue;
            }
#ifndef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
            // Respect geometry run ends, the 256-command flush and every
            // state-changing command. The header and clock range for this
            // entire run have already been checked above.
            // Packed runs use only 0x20..0x27. Queue whole triplets on
            // the dense geometry path. Never cross a state change, fence
            // or batch boundary. The ordinary replay loop handles leftovers.
            if ((fpga3d::sequelBands || fpga3d::unovaIndexedTextures ||
                 ((bg_palette_ || fpga3d::kartTextureBanks) &&
                  nds_->GPU.GPU3D.DenseModelGeometryEnabled())) &&
                count - record_index >= 2 &&
                pending_geometry_commands_ <= GeometryRunBatch - 6 &&
                frame_packet::packed_vertex_words(record)) {
                const auto groups = static_cast<std::uint32_t>(std::min<std::size_t>(
                    count - record_index, (GeometryRunBatch - pending_geometry_commands_) / 3));
                const auto taken = nds_->GPU.GPU3D.WriteExternalVertexRun(groups,
                    [first = records + record_index](std::uint32_t i, std::uint32_t& a,
                            std::uint32_t& b, std::uint32_t& c) {
                        const auto& r = first[i];
                        if (frame_packet::record_kind(r) != frame_packet::RecordKind::GxPacked)
                            return std::uint32_t{0};
                        a = frame_packet::packed_gx_data(r, 0);
                        b = frame_packet::packed_gx_data(r, 1);
                        c = frame_packet::packed_gx_data(r, 2);
                        return r.metadata >> 8;
                    });
                if (taken) {
                    record_index += taken - 1;
                    packet_timestamp_ += step * (3 * taken);
                    pending_geometry_commands_ += 3 * taken;
                    last_timestamp_ = packet_timestamp_;
                    have_timestamp_ = true;
                    if (pending_geometry_commands_ == GeometryRunBatch)
                        flush_pending_geometry();
                    continue;
                }
            }
#endif
            // Preserve the proven 256-command flush. A complete packed record
            // can stay compact whenever all three commands fit on the current
            // side of that boundary; only the two possible straddling offsets
            // fall back to the scalar path below.
            if (pending_geometry_commands_ <= GeometryRunBatch - 3) {
                enqueue_packed(record);
                continue;
            }
            for (std::size_t command_index = 0;
                 command_index < 3; ++command_index) {
                enqueue(
                    frame_packet::packed_gx_tag(record, command_index),
                    frame_packet::packed_gx_data(record, command_index));
            }
        }
        if constexpr (ScanDuringReplay) *consumed = count;
        return true;
    }

    // The selected NSMB and field frames use no display capture. At
    // visible line zero, Start3DRendering has latched a read-only bank.
    // While the raster worker owns that bank, replay may populate the
    // other one without waiting for the first pixel. Keep every 2D phase
    // in order. A display mutation, publication, queue boundary without
    // more work or end of the visible range drains the pending prefix.
    struct PendingMapRows {
        std::uint32_t frame = 0;
        unsigned count = 0;
        bool modelCapture = false;

        // A fresh race view uses the latched polygon bank. Allow geometry
        // for the other bank to advance while the first LCD row is pending.
        static bool kartScene(unsigned display, unsigned sub, unsigned raceDisplay,
                              unsigned control, unsigned polygons, unsigned flags) noexcept {
            // This register still includes the game's AA bit. The host
            // applies its effect mask later in the raster worker.
            return display == 0x1f108u && sub == raceDisplay && control == 0x1du &&
                polygons > 128u && polygons <= 2048u && (flags & 17u) == 0;
        }

        // Preview cameras capture engine A to LCDC C or D. Only let the
        // next geometry bank run ahead. Keep the capture path's normal
        // drain on readbacks, registers, memory traffic and end of frame.
        static bool kartPreview(unsigned capture, unsigned banks, unsigned display,
                                unsigned sub, unsigned control, unsigned polygons,
                                unsigned flags) noexcept {
            return control == 0x1du && polygons && polygons <= 2048u &&
                (flags == 4u || flags == 6u) &&
                ((capture == 0x80320010u && (banks & 4u) &&
                  display == 0x11308u && sub == 0x11025u) ||
                 (capture == 0x80330010u && (banks & 8u) &&
                  display == 0x10308u && sub == 0x10425u));
        }

        // A blend from engine A and LCDC bank D back into bank D must
        // keep every row in order. Only geometry in the alternate bank
        // may run ahead of those rows. The first register, memory access,
        // readback, line 191 or idle queue drains them before proceeding.
        static bool blendScene(bool sequel, bool enabled, unsigned capture,
                               unsigned banks, unsigned display, unsigned control,
                               unsigned polygons, unsigned flags) noexcept {
            return sequel && enabled && (capture & 0xffff0000u) == 0xc0330000u &&
                   (banks & 8u) && (display & 0x000f0108u) == 0x000e0108u &&
                   (control & 0x4fefu) == 9u && polygons >= 500 && polygons <= 2048 &&
                   (flags & 20u) == 4u;
        }
        // The train cameras capture engine A to alternating LCDC banks.
        // Reuse the ordered capture path. Geometry can run on the other
        // bank. GX status and matrices only observe ordered geometry.
        // All register writes and VRAM accesses still drain the rows.
        static bool trainScene(unsigned capture, unsigned banks, unsigned display,
                               unsigned sub, unsigned control, unsigned polygons,
                               unsigned flags) noexcept {
            // The other camera can have a small, unchanged list after
            // the LCD bank flips. Its retained output is no longer valid.
            // While it redraws, process the next bank's geometry with the
            // same readback, register and VRAM fences as the large view.
            const bool smallRedraw = polygons > 0 && flags == 5u;
            return sub == 0x40211835u && (control & ~16u) == 0x5a9u &&
                   (polygons >= 128 || smallRedraw) && polygons <= 2048 &&
                   (flags & 20u) == 4u &&
                   ((display == 0x11118u && capture == 0x80320010u && (banks & 4u)) ||
                    (display == 0x19118u && capture == 0x80330010u && (banks & 8u)));
        }
        static bool johtoScene(unsigned display, unsigned control, unsigned polygons,
                               unsigned flags) noexcept {
            // A new 3D scene owns the latched bank. Only its first
            // display frame has a long next list to overlap with raster.
            return (display & 8u) && (control & 0x4fefu) == 0x29u &&
                   polygons >= 200u && polygons <= 600u && (flags & 21u) == 4u;
        }
        // White 2 can submit another large model list while the renderer
        // owns the latched bank. Accept only a fresh draw in the verified
        // indoor display modes. The usual capture and mutation fences apply.
        static bool centerScene(bool white2, unsigned display, unsigned bottom,
                                unsigned control, unsigned polygons, unsigned flags) noexcept {
            return white2 && display == 0x111718u && bottom == 0x11710u &&
                control == 0x39u && polygons >= 900u && polygons <= 1400u &&
                (flags == 4u || flags == 5u);
        }
        // A split list is still current when the head and the active
        // packet belong to the same logical frame. Allow one extra packet
        // only for the repeated submission of a scene we have yet to draw.
        static bool centerRetry(unsigned limit, unsigned queued, unsigned skipped,
                                unsigned active, unsigned latest, bool changed,
                                bool repeat, unsigned display, unsigned bottom,
                                unsigned control, unsigned polygons) noexcept {
            return limit == 16u && queued == 17u && skipped && active == latest &&
                changed && repeat && display == 0x111718u && bottom == 0x11710u &&
                control == 0x39u && polygons >= 900u && polygons <= 1400u;
        }
        // Compressed field models can fill several short packets during a
        // single display frame. Only after one skip, give a fresh scene a draw
        // within the usual one-frame age limit. Never wait for more input.
        static bool outdoorFresh(unsigned limit, unsigned queued, unsigned skipped,
                                 unsigned active, unsigned latest, bool changed, bool repeat,
                                 unsigned display, unsigned bottom, unsigned control,
                                 unsigned polygons) noexcept {
            return limit == 16u && queued > limit && queued <= 24u && skipped == 1u &&
                std::uint32_t(latest - active) <= 1u && changed && !repeat &&
                display == 0x111718u && bottom == 0x11710u && control == 0x39u &&
                polygons >= 200u && polygons <= 600u;
        }
        // A large list can be split over more than 16 short input packets.
        // Render only a fresh bank within the original one-frame age bound.
        // Use the original recovery rule outside these short queues.
        static bool freshModel(unsigned control, unsigned polygons, bool repeat,
                               unsigned skipped, unsigned latest, unsigned packet,
                               unsigned queued, bool soulSilver) noexcept {
            if ((control & 0x4fefu) != 9u || polygons < 200u || polygons > 2048u ||
                queued <= 16u || skipped > 1u)
                return false;
            // A repeated bank may have never reached the screen. For
            // HeartGold only, use the existing 32-packet field allowance
            // once if the input head is still on this very same frame.
            if (repeat)
                return !soulSilver && skipped == 1u && latest == packet && queued <= 32u;
            return std::uint32_t(latest - packet) <= 1u && queued <= 24u;
        }
        static bool fieldScene(bool johto, unsigned display, unsigned control,
                               unsigned polygons, unsigned flags, unsigned retryQueue) noexcept {
            if (johto) {
                // While the renderer owns a newly latched 3D bank, feed the
                // next list also in textured alpha-blend mode without edge
                // marking. Capture, display writes and the row-191 boundary
                // still drain pending rows before any observable change.
                return johtoScene(display, control, polygons, flags) ||
                    ((display & 8u) && (control & 0x4fefu) == 9u &&
                     polygons >= 200u && polygons <= 2048u &&
                     // A repeated submission may still be a new picture for
                     // the renderer. Flags 5 means the first opportunity was
                     // skipped and this bank has no matching retained image.
                     ((flags & 21u) == 4u || flags == 5u));
            }
            // Unova's outdoor camera presents a fresh 3D bank while
            // loading the next model list. Queue only its scanlines.
            // Display mutations and line 191 still drain them in order.
            if (fpga3d::unovaIndexedTextures && (display & ~0x200u) == 0x210118u &&
                control == 0x3bu && polygons >= 300u && polygons <= 2048u)
                return (flags & 21u) == 4u || flags == 5u;
            if (display != 0x111718u || control != 0x39u || polygons > 420u) return false;
            // A heavy field list can be admitted on its second refresh.
            // The 3D bank is unchanged but the last displayed revision is
            // older (flags 5). Only overlap when still above the ordinary
            // queue limit. Keep the normal row order and mutation fences.
            return johtoScene(display, control, polygons, flags) ||
                   (retryQueue > 16u && retryQueue <= 24u && flags == 5u && polygons >= 200u);
        }
        static bool kartLatchedWrite(std::uint32_t addr, std::uint64_t val,
                                     unsigned width, std::uint32_t current) noexcept {
            // During a regular Kart race the current renderer reads
            // RenderToonTable, copied at VBlank. Writes update ToonTable
            // only. Pending rows finish before line 192. Keep the ordinary
            // GX flush, access validation and ordered IO below.
            if (addr >= 0x04000380u && addr < 0x040003c0u && width <= 2u &&
                !(addr & ((1u << width)-1u))) return true;
            // Identical DISP3DCNT refresh, without clearing status flags.
            return addr == 0x04000060u && (width == 1u || width == 2u) &&
                val == 0x1du && (current & 0x4fffu) == 0x1du;
        }
        static bool sameUnovaControl(std::uint32_t addr, std::uint64_t val,
                                     unsigned width, std::uint32_t current) noexcept {
            // Repeat writes of the active DISP3DCNT value have no effect
            // on the pending LCD rows. Keep the ordered register write.
            return addr == 0x04000060u &&
                   ((width == 1u && (val & 0xffffu) == 0x39u) ||
                    (width == 2u && val == 0x39u)) &&
                   (current & 0x4fffu) == 0x39u;
        }
        static bool sameControl(std::uint32_t addr, std::uint64_t val, unsigned width,
                                std::uint32_t current) noexcept {
            // GXSTAT updates matrix stack flags and FIFO IRQ selection only.
            // It cannot affect the two LCDs or the already latched raster.
            if (addr == 0x04000600u && (width == 1 || width == 2)) return true;
            return addr == 0x04000060u && ((width == 1 && (val & 0xffffu) == 0x19u) || (width == 2 && val == 0x19u)) &&
                (current & 0x4fffu) == 0x19u;
        }
        bool accepts(std::uint32_t f, unsigned line) const noexcept {
            return count && count == line && f == frame && line < 191;
        }
        template<class Start, class End>
        bool drain(Start start, End finish) {
            const auto rows = count;
            count = 0;
            for (unsigned line = 0; line < rows; ++line) {
                // The start of row zero already armed the original renderer.
                if (line && !start(line, frame)) return false;
                if (!finish(line, frame)) return false;
            }
            return true;
        }
    } map_rows_;

    std::uint64_t kart_deferred_draws_ = 0, kart_deferred_rows_ = 0;
    // Private trace. 24 marks the pending row barrier, 25 its completion.
    bool draw_pending_map_rows(unsigned why, unsigned addr=0) {
        const unsigned rows=map_rows_.count;
        if (mkds_b_batch_) trace(TimelineLane::Replay,static_cast<TimelineKind>(24),
            timeline_replay_sequence_,map_rows_.frame,(why<<8)|rows,addr);
        if (mkds_b_batch_ && fpga3d::profileEnabled) {
            ++kart_deferred_draws_;
            kart_deferred_rows_ += map_rows_.count;
        }
        if (field_lists_.active() || map_rows_.modelCapture)
            matched_3d_trace_flags_ |= map_rows_.count << 8;
        map_rows_.modelCapture = false;
        const bool ok=map_rows_.drain(
            [this](unsigned line, std::uint32_t frame) {
                return nds_->GPU.ApplyExternalRendererPhase(
                    0, line, line, 0u, 0u, frame, true, false, false);
            },
            [this](unsigned line, std::uint32_t frame) {
                return finish_video_row(line, frame, 0u, true, false, {});
            });
        if (mkds_b_batch_) trace(TimelineLane::Replay,static_cast<TimelineKind>(25),
            timeline_replay_sequence_,map_rows_.frame,(why<<8)|rows,addr);
        return ok;
    }

    struct KartStops {
        std::uint64_t count=0;
        std::uint32_t last_tag=0;
        std::uint64_t last_data=0;
    };
    KartStops kart_stops_[5] {};
    std::uint64_t kart_obsolete_packets_ = 0, kart_scene_checks_ = 0, kart_age_checks_ = 0;
    bool old_kart_bank(const ReplayPacket& head) noexcept {
        if (!mkds_b_batch_ || !fpga3d::kartTextureBanks || !matched_display_test_ ||
            !matched_full_rate_ || matched_recovery_skip_enabled_ || !arm_video_render_shadow_ ||
            arm_video_engine_b_only_ || !asynchronous_arm_video_replay_ || !arm_video_frame_ready_ ||
            perf_replay_admission_ || gx_capture_ || head.records.size() != 1024 ||
            late_blank_hold_) return false;
        const auto& g=nds_->GPU;
        if (!g.ScreensEnabled || g.CaptureEnable || (g.CaptureCnt & (1u<<31)) ||
            !PendingMapRows::kartScene(g.GPU2D_A.DispCnt,g.GPU2D_B.DispCnt,
                nds4mister::replay::MkdsBUpdateBatch::RaceDisplay,g.GPU3D.RenderDispCnt,
                g.GPU3D.RenderNumPolygons,matched_3d_trace_flags_)) return false;
        ++kart_scene_checks_;
        const auto count=replay_queue_count();
        if (!count || count>ReplayQueueCapacity) return false;
        const auto latest=replay_state_.latest_input_frame();
        if (latest < head.header.frame || latest-head.header.frame < 2) return false;
        ++kart_age_checks_;
        return kart_horizon::superseded(count+1, latest, [&](unsigned i)->const ReplayPacket& {
            if (!i) return head;
            auto index=replay_read_index_+i-1;
            if (index>=ReplayArenaCapacity) index-=ReplayArenaCapacity;
            return replay_queue_[index];
        });
    }

    bool apply_replay_packet(const ReplayPacket& packet)
    {
        if (gx_capture_) {
            if(nds4mister::perf::graphics_word(perf_graphics_->settings())!=perf_graphics_word_)
                gx_capture_->invalidate();
            gx_capture_->packet(packet.header, packet.records);
        }
        timeline_replay_sequence_ = packet.header.packet_sequence;
        trace(TimelineLane::Replay, TimelineKind::ReplayBegin,
            packet.header.packet_sequence, packet.header.frame,
            static_cast<std::uint32_t>(packet.records.size()));
        active_prefix_snapshot_ = packet.prefix_snapshot[0] ?
            &packet.prefix_snapshot : nullptr;
        active_prefix_published_ = packet.prefix_published;
        active_kart_credit_ = packet.kart_fence_credit;
        if (pipeline_profile_enabled_ || pacing_trace_enabled_)
            active_readback_received_ = packet.readback_received;
        replay_packet_frame_ = packet.header.frame;
        packet_saw_swap_ = false;
        std::size_t index = 0;
        std::size_t link = 0;
        auto limit = [&]() -> std::size_t {
            return link < packet.field_links.size() ?
                packet.field_links[link].position : packet.records.size();
        };
        std::size_t next_link = limit();
        while (index != packet.records.size()) {
            if (index == next_link) {
                // Do not flush at a model boundary. The existing 256-command
                // batch and timestamps span all adjacent geometry runs.
                const auto id = packet.field_links[link++].id;
                const bool phantom = phantom_models_.active() && !field_lists_.active();
                const auto& table = bones_ && !field_lists_.active() ? *bones_ : field_lists_;
                const auto& model = phantom ? phantom_models_.model(id) : table.model(id);
                const auto events = phantom ? phantom_models_.model_events(id) : table.model_events(id);
                const auto* decoded = !phantom && bones_ && &table == bones_.get() ?
                    table.shapeWords(id) : nullptr;
                if (!apply_replay_geometry_run(model.data(), model.size(), events, nullptr, decoded))
                    return false;
                ++index;
                next_link = limit();
                continue;
            }
            const auto kind = frame_packet::record_kind(packet.records[index]);
            if (map_rows_.count && !geometry_record_kind(kind) &&
                kind != frame_packet::RecordKind::HBlank &&
                // A train camera's captured pixels cannot affect a matrix
                // reply. Keep the normal ordered geometry flush and reply,
                // without first waiting for the captured rows to finish.
                ((map_rows_.modelCapture &&
                  !(fpga3d::spiritShadowStrips && !fpga3d::sequelBands &&
                    kind == frame_packet::RecordKind::GxReadbackFence)) ||
                 (kind != frame_packet::RecordKind::GxReadbackFence &&
                  kind != frame_packet::RecordKind::GxRegister)) &&
                !draw_pending_map_rows(unsigned(kind), packet.records[index].address_or_aux)) return false;
            const auto kind_index =
                static_cast<std::uint32_t>(kind) - 1u;
            std::size_t run_end = index + 1;
            std::size_t geometry_command_count = 0;
            // Kart packets often contain hundreds of mixed GX records. Bound
            // the clock by three words per remaining record and find the end
            // while queuing. Keep the exact-count path near clock overflow,
            // at unusual shifts and for detailed record profiling.
            if (fpga3d::kartTextureBanks && geometry_record_kind(kind) &&
                !pipeline_profile_enabled_ && next_link - index >= 8 &&
                next_link - index <= frame_packet::MaxRecordCount &&
                nds_->ARM9ClockShift <= 8 && packet_timestamp_ < (1ull << 48)) {
                const auto remaining = next_link - index;
                std::size_t consumed = 0;
                if (!apply_replay_geometry_run<true>(
                        packet.records.data() + index, remaining, remaining * 3, &consumed))
                    return false;
                index += consumed;
                if (packet_saw_swap_ && index != packet.records.size())
                    return fail(FaultBadFrame, "record followed queued SWAP_BUFFERS");
                continue;
            }
            if (geometry_record_kind(kind)) {
                geometry_command_count =
                    kind == frame_packet::RecordKind::GxPacked ? 3 : 1;
                while (run_end != next_link) {
                    const auto run_kind = frame_packet::record_kind(
                        packet.records[run_end]);
                    if (!geometry_record_kind(run_kind)) break;
                    const std::size_t added =
                        run_kind == frame_packet::RecordKind::GxPacked ? 3 : 1;
                    if (geometry_command_count >
                        std::numeric_limits<std::size_t>::max() - added)
                        return fail(
                            FaultBadEvent,
                            "mixed GX command count overflow");
                    geometry_command_count += added;
                    ++run_end;
                }
            } else {
                while (run_end != next_link &&
                       frame_packet::record_kind(packet.records[run_end]) ==
                           kind)
                    ++run_end;
            }

            auto kind_run_started = std::chrono::steady_clock::time_point {};
            if (pipeline_profile_enabled_) {
                kind_run_started = std::chrono::steady_clock::now();
                if (!geometry_record_kind(kind) &&
                    kind_index < replay_record_kind_counts_.size())
                    replay_record_kind_counts_[kind_index] += run_end - index;
                if (geometry_record_kind(kind)) {
                    for (std::size_t record_index = index;
                         record_index < run_end; ++record_index)
                    {
                        const auto record_kind = frame_packet::record_kind(
                            packet.records[record_index]);
                        const auto record_kind_index =
                            static_cast<std::uint32_t>(record_kind) - 1u;
                        if (record_kind_index <
                            replay_record_kind_counts_.size())
                            ++replay_record_kind_counts_[record_kind_index];
                        if (record_kind ==
                            frame_packet::RecordKind::GxCommand) {
                            ++replay_gx_command_counts_[
                                frame_packet::record_tag(
                                    packet.records[record_index])];
                        } else {
                            for (std::size_t command_index = 0;
                                 command_index < 3; ++command_index)
                                ++replay_gx_command_counts_[
                                    frame_packet::packed_gx_tag(
                                        packet.records[record_index],
                                        command_index)];
                        }
                    }
                }
            }

            if (geometry_record_kind(kind)) {
                if (!apply_replay_geometry_run(
                        packet.records.data() + index, run_end - index,
                        geometry_command_count))
                    return false;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
            } else if (kind == frame_packet::RecordKind::VramWritePair &&
                       lighting_result_reuse_ && !arm_video_engine_b_only_ &&
                       !golden_sun_display_ && run_end - index >= 4 &&
                       (packet.records[index].address_or_aux & 0xfffe0000u) == 0x06800000u) {
                if (!apply_dawn_lcdc_pairs(packet.records.data() + index, run_end - index))
                    return false;
            } else if (kind == frame_packet::RecordKind::VramWritePair &&
                       lighting_result_reuse_ && !arm_video_engine_b_only_ && !golden_sun_display_ &&
                       (integral_texture_spans_ || sprite_raster_spans_ || regional_vram_replay_) &&
                       run_end - index >= 4 &&
                       (packet.records[index].address_or_aux & 0xffe00000u) == 0x06200000u) {
                if (!apply_dawn_bbg_pairs(packet.records.data() + index, run_end - index))
                    return false;
#endif
            } else if ((integral_texture_spans_ || sprite_raster_spans_ || regional_vram_replay_) &&
                       kind == frame_packet::RecordKind::VramWritePair) {
                for (std::size_t record_index = index;
                     record_index < run_end; ++record_index)
                    if (!apply_castlevania_vram_pair(packet.records[record_index]))
                        return false;
            } else {
                for (std::size_t record_index = index;
                     record_index < run_end; ++record_index) {
                    if (!apply(packet.records[record_index])) return false;
                }
            }
            if (pipeline_profile_enabled_ &&
                kind_index < replay_kind_run_total_ns_.size())
                record_kind_run(kind_index, kind_run_started);
            if (packet_saw_swap_ && run_end != packet.records.size())
                return fail(
                    FaultBadFrame,
                    "record followed queued SWAP_BUFFERS");
            index = run_end;
        }

        // No renderer can observe state between adjacent replay packets, but
        // publish the final run's cache revision before a packet boundary can
        // run geometry or complete a frame.
        auto boundary_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            boundary_started = std::chrono::steady_clock::now();
        flush_pending_geometry();
        flush_external_vram_revisions();

        if (packet.header.flags == frame_packet::FlagContinuation) {
            if (packet_saw_swap_)
                return fail(
                    FaultBadFrame,
                    "queued continuation contained SWAP_BUFFERS");
            // Keep melonDS's signed geometry interval bounded even while the
            // input owner is several packets ahead of this replay worker.
            auto run_started = std::chrono::steady_clock::time_point {};
            if (pipeline_profile_enabled_)
                run_started = std::chrono::steady_clock::now();
            nds_->GPU.GPU3D.Run();
            if (pipeline_profile_enabled_)
                record_plain_profile_sample(
                    replay_continuation_runs_,
                    replay_continuation_run_total_ns_,
                    replay_continuation_run_max_ns_, run_started);
        } else if (packet.header.flags != frame_packet::FlagFrameEnd) {
            return fail(FaultBadEvent, "invalid queued frame-packet flags");
        }
        if (pipeline_profile_enabled_)
            record_plain_profile_sample(
                replay_packet_boundaries_, replay_packet_boundary_total_ns_,
                replay_packet_boundary_max_ns_, boundary_started);
        // Count before clearing the packet boundary flag. The worker sees it
        // cleared after this function returns.
        if (pacing_trace_enabled_ && packet_saw_swap_)
            pacing_counter(nds4mister::crash::PacingMetric::GxSwapsReplay)
                .fetch_add(1, std::memory_order_relaxed);
        if (packet_saw_swap_) frame_activity_.submitted();
        if (packet_saw_swap_)
            trace(TimelineLane::Replay, TimelineKind::ReplaySwap,
                packet.header.packet_sequence, timeline_replay_lcd_,
                timeline_replay_line_, packet.header.frame);
        trace(TimelineLane::Replay, TimelineKind::ReplayEnd,
            packet.header.packet_sequence, packet.header.frame);
        packet_saw_swap_ = false;
        return true;
    }

    void start_replay_worker()
    {
        replay_stop_.store(false, std::memory_order_release);
        replay_worker_ = std::thread([this] {
            if (bind_hps_worker_cores_) {
                try {
                    // Replay/2D remains on CPU1 while the short command intake
                    // owner uses CPU0. Rasterization still uses both cores;
                    // packet ordering and matched-frame ownership are unchanged.
                    bind_current_thread_to_cpu(1);
                } catch (const std::exception& error) {
                    fail(FaultBadFrame, error.what());
                    return;
                }
            }
            for (;;) {
                if (replay_stop_.load(std::memory_order_acquire)) return;
                auto snapshot = replay_state_.consumer_snapshot();
                auto claimed = snapshot.claimed;
                auto published = snapshot.published;
                if (published == claimed) {
                    while (!replay_stop_.load(std::memory_order_acquire) &&
                           published == claimed) {
                        const auto expected = replay_wake_.prepare_wait();
                        snapshot = replay_state_.consumer_snapshot();
                        if (!replay_stop_.load(std::memory_order_acquire) &&
                            snapshot.published == snapshot.claimed) {
#ifdef __linux__
                            const int result = replay_futex_wait(
                                replay_wake_.word(), expected, nullptr);
                            if (result != 0 && errno != EAGAIN && errno != EINTR)
                                std::this_thread::yield();
#else
                            std::unique_lock<std::mutex> lock(replay_mutex_);
                            replay_cv_.wait(lock, [this, expected] {
                                return replay_stop_.load(std::memory_order_acquire) ||
                                    replay_wake_.word().load(std::memory_order_acquire) != expected;
                            });
#endif
                        }
                        replay_wake_.cancel_wait();
                        snapshot = replay_state_.consumer_snapshot();
                        claimed = snapshot.claimed;
                        published = snapshot.published;
                    }
                    if (replay_stop_.load(std::memory_order_acquire)) return;
                }

                auto* packet = &replay_queue_[replay_read_index_];
                replay_read_index_ =
                    (replay_read_index_ + 1) % ReplayArenaCapacity;
                const bool was_full =
                    published - claimed == ReplayQueueCapacity;
                ++claimed;
                replay_state_.claim(claimed);
                if (was_full) {
#ifdef __linux__
                    replay_futex_wake(replay_state_.claimed_word());
#else
                    // Match the producer's full-queue parking transition;
                    // ordinary dequeues remain lock-free.
                    std::lock_guard<std::mutex> lock(replay_mutex_);
                    replay_cv_.notify_one();
#endif
                }
                // The 513-slot arena exposes at most 512 queued packets. Even
                // though this slot is claimed before replay, the producer can
                // fill every other slot but cannot wrap onto this one until
                // the consumer claims another packet.
                const auto packet_frame = packet->header.frame;
                const auto packet_flags = packet->header.flags;
                const auto packet_sequence = packet->header.packet_sequence;
                auto replay_started = std::chrono::steady_clock::time_point {};
                if (pipeline_profile_enabled_ || pacing_trace_enabled_)
                    replay_started = std::chrono::steady_clock::now();
                if (!arm_video_render_shadow_ &&
                    !prepare_replay_frame(packet_frame))
                    return;
                // Only BEGINs inside this packet can start omission. The
                // owner still replays every word and every display transition.
                const bool obsolete = old_kart_bank(*packet);
                if (obsolete) {
                    ++kart_obsolete_packets_;
                    nds_->GPU.GPU3D.SetExternalGeometryDiscard(true);
                }
                const bool applied = apply_replay_packet(*packet);
                if (obsolete) nds_->GPU.GPU3D.SetExternalGeometryDiscard(false);
                if (!applied) return;
                if (map_rows_.count && !replay_queue_count() &&
                    !draw_pending_map_rows(32)) return;
                latest_replay_frame_.store(
                    packet_frame, std::memory_order_relaxed);
                if (packet_flags == frame_packet::FlagFrameEnd &&
                    !arm_video_render_shadow_) {
                    const auto disposition = frame_disposition();
                    if (disposition == FrameDisposition::Fault) return;
                    bool force_engine_b_refresh = false;
                    if (engine_b_pixels_enabled_ &&
                        disposition == FrameDisposition::Render) {
                        // Both the sparse image and this decision belong to
                        // the replay worker. Never pair a future B image with
                        // older 3D state, including at a SWAP-only boundary.
                        const bool snapshot_eligible =
                            engine_b_latest_ready_ &&
                            engine_b_latest_frame_number_ <= packet_frame;
                        force_engine_b_refresh = engine_b_refresh_pacer_.force(
                            replay_frame_skip_render_,
                            replay_frame_discard_geometry_, snapshot_eligible);
                    }
                    const bool render =
                        disposition == FrameDisposition::Render &&
                        (!replay_frame_skip_render_ || force_engine_b_refresh);

                    // This is the asynchronous equivalent of poll()'s
                    // terminal-packet path. The input owner has already
                    // copied and acknowledged this immutable packet before it
                    // can enter replay_queue_, so only private melonDS state
                    // is touched here. Finish frame N while the input owner
                    // has been copying N+1, then advance and launch N+1.
                    if (arm_render_pending_)
                        request_obsolete_arm_render_cancel(packet_frame);
                    if (arm_render_pending_ && !finish_arm_render()) return;
                    if (!advance_frame_boundary(packet_frame)) return;
                    complete_replay_frame();
                    if (render && !start_arm_render(
                            packet_frame, packet_sequence))
                        return;
                    if (force_engine_b_refresh) {
                        // Finish before successor records replace the only
                        // latest B snapshot. This rare On-only refresh gives
                        // up replay/raster overlap, and cannot be canceled by
                        // the successor-boundary cancellation path above.
                        if (!finish_arm_render()) return;
                        ++engine_b_forced_refreshes_;
                    }
                }
                replay_packets_applied_.fetch_add(
                    1, std::memory_order_release);
                if (pacing_trace_enabled_)
                    pacing_span(nds4mister::crash::PacingMetric::ReplayPackets,
                        nds4mister::crash::PacingMetric::ReplayUs,
                        nds4mister::crash::PacingMetric::ReplayMaxUs, replay_started);
                if (pipeline_profile_enabled_)
                    record_profile_sample(
                        replay_profile_packets_, replay_profile_total_ns_,
                        replay_profile_max_ns_, replay_started);

                // clear() preserves the allocation for this physical slot.
                // The 513-slot arena and 512-packet wait bound keep the active
                // slot unreachable by the producer until this worker advances
                // to its next head on the following iteration.
                packet->records.clear();

                // If authoritative input is caught up, collect the render
                // immediately instead of waiting indefinitely for another
                // terminal packet. A packet arriving just after this check is
                // still safe; it simply loses overlap with this one render.
                if (!arm_video_render_shadow_ && arm_render_pending_ &&
                    replay_queue_count() == 0 &&
                    !finish_arm_render())
                    return;
            }
        });
    }

    bool replay_render_deadline_missed(
        std::uint32_t replay_frame, bool& discard_geometry)
    {
        discard_geometry = false;
        const auto latest = replay_state_.latest_input_frame();
        const auto lead = latest >= replay_frame ? latest - replay_frame : 0;
        const auto backlog = replay_queue_count();

        const auto skip_numerator = replay_catchup_budget_.update(lead, backlog);

        if (!replay_catchup_pacer_.should_skip(skip_numerator)) return false;

        discard_geometry = catchup_should_discard_geometry(
            skip_numerator, backlog, ReplayCatchupSeverePackets);
        frame_drop_replay_budget_.fetch_add(1, std::memory_order_relaxed);
        return true;
    }

    void request_obsolete_arm_render_cancel(
        std::uint32_t completed_successor_frame)
    {
        if (!arm_render_pending_ || arm_render_cancel_cooldown_) return;
        const auto latest_input = replay_state_.latest_input_frame();
        if (!obsolete_raster_should_cancel(
                arm_render_frame_, completed_successor_frame, latest_input,
                arm_render_cancel_cooldown_, ReplayCatchupMildFrames))
            return;
        if (!nds_->GPU.GetRenderer().Request3DRenderingCancellation())
            return;
        arm_render_cancel_requests_.fetch_add(1, std::memory_order_relaxed);
    }

    bool prepare_replay_frame(std::uint32_t frame)
    {
        if (replay_frame_active_) {
            if (replay_active_frame_ == frame) return true;
            return fail(
                FaultBadFrame,
                "queued frame changed before its terminal packet");
        }

        replay_frame_active_ = true;
        replay_active_frame_ = frame;
        // A primitive list can cross the service's frame packets. If its head
        // was discarded, the tail cannot legally construct polygons from
        // missing TempVertexBuffer entries. Taint this entire frame and keep
        // discarding until GPU3D observes the list's real END/FLUSH.
        bool discard_for_budget = false;
        const bool skip_for_budget = replay_render_deadline_missed(
            frame, discard_for_budget);
        const bool carried_discard =
            nds_->GPU.GPU3D.ExternalGeometryDiscardInProgress();
        replay_frame_skip_render_ = carried_discard || skip_for_budget;
        replay_frame_discard_geometry_ =
            carried_discard || discard_for_budget;
        nds_->GPU.GPU3D.SetExternalGeometryDiscard(
            replay_frame_discard_geometry_);
        if (replay_frame_discard_geometry_) {
            catchup_visibility_taint_.mark_discarded();
            ++replay_geometry_discard_frames_;
        }
        return true;
    }

    void complete_replay_frame() noexcept
    {
        nds_->GPU.GPU3D.SetExternalGeometryDiscard(false);
        replay_frame_active_ = false;
        replay_frame_skip_render_ = false;
        replay_frame_discard_geometry_ = false;
    }

    void stop_replay_worker()
    {
        if (!replay_worker_.joinable()) return;
#ifdef __linux__
        replay_stop_.store(true, std::memory_order_release);
        (void)replay_wake_.notify();
        replay_futex_wake(replay_wake_.word());
#else
        {
            std::lock_guard<std::mutex> lock(replay_mutex_);
            replay_stop_.store(true, std::memory_order_release);
            (void)replay_wake_.notify();
            replay_cv_.notify_one();
        }
#endif
        replay_worker_.join();
    }

    void heartbeat(bool force = false)
    {
        if (!force && ++heartbeat_poll_count_ < HeartbeatPollInterval)
            return;
        heartbeat_poll_count_ = 0;
        publish_runtime_telemetry();
        if (!shared_session_current(true)) return;
        nds4mister::h3d::store_counter(
            &header_.hps_heartbeat, &header_.hps_heartbeat_reserved,
            ++heartbeat_);
    }

    void publish_runtime_telemetry() noexcept
    {
        if (!runtime_telemetry_) return;
        runtime_telemetry_->session.store(session_, std::memory_order_relaxed);
        runtime_telemetry_->replay_backlog.store(
            replay_queue_count(),
            std::memory_order_relaxed);
        runtime_telemetry_->replay_queue_high_water.store(
            static_cast<std::uint32_t>(replay_queue_high_water_.load(
                std::memory_order_relaxed)),
            std::memory_order_relaxed);
        runtime_telemetry_->latest_input_frame.store(
            replay_state_.latest_input_frame(),
            std::memory_order_relaxed);
        runtime_telemetry_->latest_replay_frame.store(
            latest_replay_frame_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->input_packets.store(
            packets_applied_, std::memory_order_relaxed);
        runtime_telemetry_->replay_packets.store(
            replay_packets_applied_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->replay_queue_full_polls.store(
            replay_queue_full_polls_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->frames_rendered.store(
            frames_rendered_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->frames_published.store(
            frames_published_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->replay_budget_drops.store(
            frame_drop_replay_budget_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->publication_replacements.store(
            publication_queue_replacements_.load(std::memory_order_relaxed),
            std::memory_order_relaxed);
        runtime_telemetry_->publication_queue_high_water.store(
            static_cast<std::uint32_t>(publication_queue_high_water_.load(
                std::memory_order_relaxed)),
            std::memory_order_relaxed);
    }

    bool fail(std::uint32_t bit, const std::string& message)
    {
        if (shared_session_current(true)) {
            const auto current = load_acquire(&header_.hps_fault_bits);
            store_release(&header_.hps_fault_bits, current | bit);
            store_release(
                &header_.service_state,
                static_cast<std::uint32_t>(ServiceState::Fault));
        }
        if (message.find("timestamp overflow") != std::string::npos) {
            std::ostringstream detail;
            detail << message
                   << " packet_timestamp=" << packet_timestamp_
                   << " arm9_shift=" << (nds_ ? nds_->ARM9ClockShift : 0)
                   << " replay_frame=" << replay_packet_frame_
                   << " pending_geometry=" << pending_geometry_commands_;
            error_ = detail.str();
        } else {
            error_ = message;
        }
        faulted_.store(true, std::memory_order_release);
        return false;
    }

    PollResult fail_result(std::uint32_t bit, const std::string& message)
    {
        fail(bit, message);
        return PollResult::Fault;
    }

    PollResult consumer_fault_result(const std::string& message)
    {
        const auto faults = consumer_.local_faults();
        std::uint32_t bit = FaultBadEvent;
        if (faults & frame_packet::FaultBadSession)
            bit = FaultBadSession;
        else if (faults & frame_packet::FaultSequence)
            bit = FaultSequenceGap;
        else if (faults & frame_packet::FaultTornHeader)
            bit = FaultTornEvent;
        else if (faults &
                 (frame_packet::FaultBadMapping |
                  frame_packet::FaultBadControl |
                  frame_packet::FaultBadHeader))
            bit = FaultBadHeader;
        return fail_result(bit, message);
    }

    static bool address_in_range(
        std::uint32_t address, std::uint32_t bytes,
        std::uint32_t first, std::uint32_t last)
    {
        if (!bytes || address < first || address > last) return false;
        return bytes - 1 <= last - address;
    }

    static bool gpu_io_range(std::uint32_t address, std::uint32_t bytes)
    {
        return
            address_in_range(address, bytes, 0x04000060u, 0x04000063u) ||
            address_in_range(address, bytes, 0x04000240u, 0x04000249u) ||
            address_in_range(address, bytes, 0x04000304u, 0x04000307u) ||
            address_in_range(address, bytes, 0x04000320u, 0x040003bfu) ||
            address_in_range(address, bytes, 0x04000400u, 0x040005cbu) ||
            address_in_range(address, bytes, 0x04000600u, 0x04000613u);
    }

    static bool gpu_register_range(
        std::uint32_t address, std::uint32_t bytes)
    {
        return
            address_in_range(address, bytes, 0x04000060u, 0x04000063u) ||
            address_in_range(address, bytes, 0x04000304u, 0x04000307u) ||
            address_in_range(address, bytes, 0x04000320u, 0x040003bfu) ||
            address_in_range(address, bytes, 0x04000600u, 0x04000613u);
    }

    static constexpr bool valid_gx_command(std::uint8_t command)
    {
        return command == 0 ||
            (command >= 0x10 && command <= 0x1c) ||
            (command >= 0x20 && command <= 0x2b) ||
            (command >= 0x30 && command <= 0x34) ||
            (command >= 0x40 && command <= 0x41) ||
            command == 0x50 || command == 0x60 ||
            (command >= 0x70 && command <= 0x72);
    }

    static bool kartPackedTags(std::uint32_t meta)
    {
        static constexpr auto legal=[] {
            std::array<std::uint8_t,256> t{};
            for (unsigned i=1; i<256; ++i)
                t[i]=i!=0x50 && valid_gx_command(static_cast<std::uint8_t>(i));
            return t;
        }();
        return legal[(meta>>8)&255] & legal[(meta>>16)&255] & legal[meta>>24];
    }

    static bool valid_gx_record(const frame_packet::Record& record)
    {
        if (frame_packet::record_kind(record) !=
                frame_packet::RecordKind::GxCommand ||
            frame_packet::record_byte_enable(record) != 0 ||
            record.address_or_aux != 0 || (record.data >> 32) != 0)
            return false;
        const auto command = frame_packet::record_tag(record);
        return valid_gx_command(command) &&
            (command != 0 || static_cast<std::uint32_t>(record.data) == 0);
    }

    static bool valid_packed_gx_record(
        const frame_packet::Record& record)
    {
        if (frame_packet::record_kind(record) !=
            frame_packet::RecordKind::GxPacked)
            return false;
        for (std::size_t index = 0; index < 3; ++index) {
            const auto command = frame_packet::packed_gx_tag(record, index);
            const auto data = frame_packet::packed_gx_data(record, index);
            if (!valid_gx_command(command) || (command == 0 && data != 0))
                return false;
        }
        return true;
    }

    static bool virtual_vram_range(std::uint32_t address)
    {
        return (address & 0xff000000u) == 0x06000000u;
    }

    bool set_timestamp(const Event& event)
    {
        const auto timestamp = event_timestamp(event);
        if (have_timestamp_ && timestamp < last_timestamp_)
            return fail(FaultBadEvent, "event timestamp moved backward");
        // Normalized VRAM and 2D mutations between two GX commands share one
        // architectural timestamp. Avoid rewriting four melonDS clock words
        // for every record in those often-thousands-long runs.
        if (have_timestamp_ && timestamp == last_timestamp_) return true;
        if (timestamp >
            (std::numeric_limits<std::uint64_t>::max() >>
             nds_->ARM9ClockShift))
            return fail(FaultBadEvent, "event timestamp overflow");
        // H3D1 timestamps are normalized DS system clocks (the ARM7 clock),
        // regardless of which CPU originated an event. melonDS stores ARM9
        // time in raw CPU cycles and converts it back with ARM9ClockShift.
        nds_->ARM9Timestamp = timestamp << nds_->ARM9ClockShift;
        nds_->ARM7Timestamp = timestamp;
        nds_->ARM9Target = nds_->ARM9Timestamp;
        nds_->ARM7Target = timestamp;
        last_timestamp_ = timestamp;
        have_timestamp_ = true;
        return true;
    }

    struct IoAccess {
        std::uint32_t address = 0;
        std::uint32_t value = 0;
        std::uint32_t bytes = 0;
    };

    static std::optional<IoAccess> decode_io_access(const Event& event)
    {
        const auto be = event_byte_enable(event);
        const auto base = event.address & ~std::uint32_t(3);
        const auto low = event.address & 3u;
        switch (event_width(event)) {
        case AccessWidth::Byte: {
            if (!be || (be & (be - 1))) return std::nullopt;
            unsigned lane = 0;
            while (((be >> lane) & 1u) == 0) ++lane;
            if (low && low != lane) return std::nullopt;
            return IoAccess {
                base + lane, (event.data >> (lane * 8)) & 0xffu, 1};
        }
        case AccessWidth::Half: {
            unsigned lane = 0;
            if (be == 0x0c) lane = 2;
            else if (be != 0x03) return std::nullopt;
            if ((low && low != lane) || (low & 1u)) return std::nullopt;
            return IoAccess {
                base + lane, (event.data >> (lane * 8)) & 0xffffu, 2};
        }
        case AccessWidth::Word:
            if (be != 0x0f || low) return std::nullopt;
            return IoAccess {base, event.data, 4};
        }
        return std::nullopt;
    }

    bool apply_gpu_io(const Event& event)
    {
        if (event_is_arm7(event) || (event.metadata >> 15))
            return fail(FaultBadEvent, "invalid ARM9 GPU I/O metadata");
        const auto access = decode_io_access(event);
        if (!access || !gpu_io_range(access->address, access->bytes))
            return fail(FaultBadEvent, "invalid ARM9 GPU I/O access");
        if (!set_timestamp(event)) return false;

        // Run pending geometry to the FPGA timestamp before applying the next
        // raw write. NDS::ARM9Write preserves melonDS's packed GXFIFO decoder
        // and also routes VRAMCNT and POWCNT1 writes through their real logic.
        flush_pending_geometry();
        if (access->bytes == 1)
            nds_->ARM9Write8(
                access->address, static_cast<melonDS::u8>(access->value));
        else if (access->bytes == 2)
            nds_->ARM9Write16(
                access->address, static_cast<melonDS::u16>(access->value));
        else
            nds_->ARM9Write32(access->address, access->value);
        return true;
    }

    // During the opening the same animated BG tiles are uploaded
    // several times. Preserve revisions and pending dirty bits on equal
    // writes. A second mapped bank or any receiver must see the normal store.
    template<typename T>
    bool unchanged_opening_bg(std::uint32_t address, std::uint32_t banks,
                              const T& value) const
    {
        const auto& gpu = nds_->GPU;
        if (!bg_palette_ || arm_video_engine_b_only_ || fmv_receiver_enabled_ ||
            banks != 8u || gpu.VRAMCNT[3] != 0x81u || gpu.CaptureEnable ||
            (gpu.GPU2D_A.DispCnt & ~0x2000u) != 0xc8211f3du ||
            (address & 0xffe00000u) != 0x06000000u)
            return false;
        const auto offset = address & 0x1ffffu;
        return offset <= sizeof(gpu.VRAM_D) - sizeof(T) &&
            std::memcmp(gpu.VRAM_D + offset, &value, sizeof(T)) == 0;
    }

    bool apply_vram(const Event& event, bool arm7)
    {
        if (event_is_arm7(event) != arm7 || (event.metadata >> 15) ||
            !virtual_vram_range(event.address))
            return fail(FaultBadEvent, "invalid virtual VRAM event");
        if (!set_timestamp(event)) return false;

        const auto access = decode_io_access(event);
        if (!access || !virtual_vram_range(access->address))
            return fail(FaultBadEvent, "invalid virtual VRAM byte enable");
        if (arm7) {
            pending_external_vram_mask_ |=
                nds_->GPU.VRAMMap_ARM7[(access->address >> 17) & 1u];
            if (access->bytes == 1)
                nds_->ARM7Write8(
                    access->address,
                    static_cast<melonDS::u8>(access->value));
            else if (access->bytes == 2)
                nds_->ARM7Write16(
                    access->address,
                    static_cast<melonDS::u16>(access->value));
            else
                nds_->ARM7Write32(access->address, access->value);
        } else {
            // ARM9 byte writes to VRAM are architecturally ignored. For the
            // supported halfword/word writes, use the GPU's mapped VRAM path
            // directly in the fast 3D-only mode. Engine B On can execute
            // display capture, so it retains the normal ARM9 synchronization
            // below. WriteVRAM_* preserves beta.11's mapped-bank fast path
            // and dirty tracking when Engine B is Off.
            if (access->bytes == 1)
                return true;
            const auto address = access->address;
            const auto region = address & 0x00e00000u;
            std::uint32_t bank_mask = 0;
            if (region == 0x00000000u)
                bank_mask = nds_->GPU.VRAMMap_ABG[(address >> 14) & 0x1fu];
            else if (region == 0x00200000u)
                bank_mask = nds_->GPU.VRAMMap_BBG[(address >> 14) & 0x07u];
            else if (region == 0x00400000u)
                bank_mask = nds_->GPU.VRAMMap_AOBJ[(address >> 14) & 0x0fu];
            else if (region == 0x00600000u)
                bank_mask = nds_->GPU.VRAMMap_BOBJ[(address >> 14) & 0x07u];
            else
                bank_mask = nds_->GPU.VRAMMap_LCDC;
            if (bank_mask == 8u && region == 0u &&
                (access->bytes == 2 ?
                 unchanged_opening_bg(address, bank_mask, static_cast<melonDS::u16>(access->value)) :
                 unchanged_opening_bg(address, bank_mask, static_cast<melonDS::u32>(access->value))))
                return true;
            // The exact Castlevania profile repeats large unchanged BG
            // uploads. Retain normal capture synchronization and all other
            // profiles; invalidate only physical banks whose bytes changed.
            if ((integral_texture_spans_ || sprite_raster_spans_ || regional_vram_replay_) && !arm_video_engine_b_only_ &&
                region == 0x00200000u) {
                bank_mask = access->bytes == 2
                    ? nds_->GPU.WriteVRAM_BBGChanged<melonDS::u16>(
                        address, static_cast<melonDS::u16>(access->value))
                    : nds_->GPU.WriteVRAM_BBGChanged<melonDS::u32>(
                        address, access->value);
                pending_external_vram_mask_ |= bank_mask;
                return true;
            }
            pending_external_vram_mask_ |= bank_mask;
            if (arm_video_engine_b_only_) {
                if (access->bytes == 2)
                    nds_->ARM9Write16(address,
                        static_cast<melonDS::u16>(access->value));
                else
                    nds_->ARM9Write32(address, access->value);
                return true;
            }
            if (access->bytes == 2) {
                const auto value = static_cast<melonDS::u16>(access->value);
                if (region == 0x00000000u)
                    nds_->GPU.WriteVRAM_ABG<melonDS::u16>(address, value);
                else if (region == 0x00200000u)
                    nds_->GPU.WriteVRAM_BBG<melonDS::u16>(address, value);
                else if (region == 0x00400000u)
                    nds_->GPU.WriteVRAM_AOBJ<melonDS::u16>(address, value);
                else if (region == 0x00600000u)
                    nds_->GPU.WriteVRAM_BOBJ<melonDS::u16>(address, value);
                else
                    nds_->GPU.WriteVRAM_LCDC<melonDS::u16>(address, value);
            } else {
                const auto value = access->value;
                if (region == 0x00000000u)
                    nds_->GPU.WriteVRAM_ABG<melonDS::u32>(address, value);
                else if (region == 0x00200000u)
                    nds_->GPU.WriteVRAM_BBG<melonDS::u32>(address, value);
                else if (region == 0x00400000u)
                    nds_->GPU.WriteVRAM_AOBJ<melonDS::u32>(address, value);
                else if (region == 0x00600000u)
                    nds_->GPU.WriteVRAM_BOBJ<melonDS::u32>(address, value);
                else
                    nds_->GPU.WriteVRAM_LCDC<melonDS::u32>(address, value);
            }
        }
        return true;
    }

    bool apply_same_block_vram_pair(const frame_packet::Record& record)
    {
        // Both words lie in one mapped segment and dirty block. A pair of
        // u32 fields preserves four-byte alignment: using u64 here would
        // incorrectly require eight-byte alignment on the ARM target.
        // No renderer phase or guest command can observe the pair halfway.
        struct Words { melonDS::u32 low, high; };
        static_assert(sizeof(Words) == 8 && alignof(Words) == alignof(melonDS::u32));
        static_assert(melonDS::VRAMDirtyGranularity % 8 == 0);
        if (!set_timestamp(packet_write_event(
                record, EventType::Arm9VramWrite, packet_timestamp_)))
            return false;
        auto& gpu = nds_->GPU;
        const auto address = record.address_or_aux;
        const Words words {static_cast<melonDS::u32>(record.data),
                           static_cast<melonDS::u32>(record.data >> 32)};
        switch (address & 0x00e00000u) {
        case 0x00000000u:
            if (unchanged_opening_bg(address, gpu.VRAMMap_ABG[(address >> 14) & 0x1fu], words))
                return true;
            pending_external_vram_mask_ |= gpu.VRAMMap_ABG[(address >> 14) & 0x1fu];
            gpu.WriteVRAM_ABG<Words>(address, words);
            break;
        case 0x00200000u:
            pending_external_vram_mask_ |=
                gpu.WriteVRAM_BBGChanged<Words>(address, words);
            break;
        case 0x00400000u:
            pending_external_vram_mask_ |= gpu.VRAMMap_AOBJ[(address >> 14) & 0x0fu];
            gpu.WriteVRAM_AOBJ<Words>(address, words);
            break;
        case 0x00600000u:
            pending_external_vram_mask_ |= gpu.VRAMMap_BOBJ[(address >> 14) & 0x07u];
            gpu.WriteVRAM_BOBJ<Words>(address, words);
            break;
        default:
            pending_external_vram_mask_ |= gpu.VRAMMap_LCDC;
            gpu.WriteVRAM_LCDC<Words>(address, words);
            break;
        }
        return true;
    }

    void observe_golden_sun_swap(std::uint32_t data)
    {
        if (nds_->GPU.GPU3D.GeometryEnabled)
            golden_sun_swap_cameras_.push_back((data & ~0x103u) == 0x10u ? int((data >> 8) & 1u) : -1);
    }

    void latch_golden_sun_camera()
    {
        auto& gpu = nds_->GPU.GPU3D;
        if (!gpu.GeometryEnabled) {
            golden_sun_swap_cameras_.clear();
            golden_sun_render_camera_ = -1;
        } else if (gpu.FlushRequest) {
            golden_sun_render_camera_ = -1;
            if (!golden_sun_swap_cameras_.empty()) {
                golden_sun_render_camera_ = golden_sun_swap_cameras_.front();
                golden_sun_swap_cameras_.pop_front();
            }
        }
    }

    bool unova_room_capture() const
    {
        const auto& gpu = nds_->GPU;
        // A single 256x192 3D-only capture into LCDC bank D, under
        // the white flash, followed by a direct-color bitmap on BG2.
        return gpu.CaptureCnt == 0x81330010u && gpu.VRAMCNT[3] == 0x80u &&
            (gpu.GPU2D_A.DispCnt & 0x000f0108u) == 0x00010108u;
    }

    void remember_unova_backdrop()
    {
        // The game reads the captured picture back on ARM9. That processor
        // sees FPGA VRAM, but the capture itself exists only on this renderer.
        // Keep the original until the game has made its darkened copy.
        unova_backdrop_ = std::make_unique<UnovaBitmap>();
        std::memcpy(unova_backdrop_->data(), nds_->GPU.VRAM[3], sizeof(UnovaBitmap));
        unova_capture_age_ = 0;
        unova_filter_mapped_ = false;
        if (std::getenv("NDS4MISTER_FPGA3D_PROFILE"))
            std::fprintf(stderr, "H3D_UNOVA_CAPTURE first=%04x center=%04x\n",
                unsigned(unova_backdrop_->front()), unsigned((*unova_backdrop_)[96*256+128]));
    }

    void restore_unova_backdrop()
    {
        auto& gpu = nds_->GPU;
        const auto& a = gpu.GPU2D_A;
        const auto bank = gpu.VRAMCNT[3];
        // Never reuse a picture after a different capture, scene, or bank mapping.
        if (++unova_capture_age_ > 32 || gpu.CaptureCnt != 0x01330010u ||
            (bank != 0x80u && bank != 0x81u)) {
            unova_backdrop_.reset();
            return;
        }
        if ((a.DispCnt & 0x000f0407u) != 0x00010405u || a.BGCnt[2] != 0x4085u)
            return;
        if (bank == 0x80u) {
            unova_filter_mapped_ = true;
            return;
        }
        if (!unova_filter_mapped_) return;

        // Black/White halve each RGB555 channel, rounding down, and set
        // the bitmap's opacity bit. Replace only the displayed 192 rows
        // once the game maps the filtered bitmap back to engine A.
        auto* dst = gpu.VRAM[3];
        for (auto& pixel : *unova_backdrop_)
            pixel = 0x8000u | ((pixel & 0x7bdeu) >> 1);
        std::memcpy(dst, unova_backdrop_->data(), sizeof(UnovaBitmap));
        gpu.VRAMDirty[3].SetRange(0, sizeof(UnovaBitmap) / melonDS::VRAMDirtyGranularity);
        gpu.MarkExternalRenderVRAMMask(1u << 3);
        if (std::getenv("NDS4MISTER_FPGA3D_PROFILE"))
            std::fprintf(stderr, "H3D_UNOVA_BACKDROP restored age=%u\n", unova_capture_age_);
        unova_backdrop_.reset();
    }

    bool golden_sun_backdrop_capture() const
    {
        const auto& gpu = nds_->GPU;
        // The cabin captures only BG0. Outdoor maps retain their affine BG2
        // underneath the 3D scene; both captures feed the same menu filter.
        const auto display = gpu.GPU2D_A.DispCnt;
        return golden_sun_hud_mode() && (display == 0x1015du || display == 0x1055cu) &&
            gpu.VRAMCNT[3] == 0x80u && (gpu.CaptureCnt & 0x7fffffffu) == 0x00370010u;
    }

    void capture_golden_sun_backdrop()
    {
        // The ARM9 filters three copies of its capture in place. The FPGA
        // cannot read the ARM renderer's capture, so reproduce the same RGB555
        // arithmetic before the game remaps bank D as engine A's BG2.
        auto source = std::make_unique<GoldenSunBitmap>();
        auto target = std::make_unique<GoldenSunBitmap>();
        std::memcpy(source->data(), nds_->GPU.VRAM[3] + 0x8000, sizeof(*source));
        for (unsigned pass = 0; pass < 3; ++pass) {
            for (unsigned y = 0; y < PlaneHeight; ++y) {
                const unsigned row = y * PlaneWidth;
                const unsigned above = pass == 1 || y == 0 ? row : row - PlaneWidth;
                const unsigned below = pass == 0 || y + 1 == PlaneHeight ? row : row + PlaneWidth;
                for (unsigned x = 0; x < PlaneWidth; ++x) {
                    const auto left = (*source)[row + (x ? x - 1 : 0)];
                    const auto right = (*source)[row + std::min(x + 1, PlaneWidth - 1u)];
                    const auto up = (*source)[above + x];
                    const auto down = (*source)[below + x];
                    unsigned pixel = 0x8000u;
                    for (unsigned shift : {0u, 5u, 10u}) {
                        const auto sum = ((left >> shift) & 31u) + ((right >> shift) & 31u) +
                            ((up >> shift) & 31u) + ((down >> shift) & 31u);
                        pixel |= std::min(31u, (sum >> 2) + 1u) << shift;
                    }
                    (*target)[row + x] = pixel;
                }
            }
            source.swap(target);
        }
        golden_sun_backdrop_ = std::move(source);
    }

    void restore_golden_sun_backdrop()
    {
        if (!golden_sun_backdrop_) return;
        auto& gpu = nds_->GPU;
        if (!golden_sun_hud_mode()) {
            golden_sun_backdrop_.reset();
            return;
        }
        const auto disp = gpu.GPU2D_A.DispCnt;
        if ((disp == 0x1045du || disp == 0x1175du) &&
            gpu.VRAMCNT[3] == 0x81u && gpu.GPU2D_A.BGCnt[2] == 0x4287u) {
            // The ARM9 continues writing its filtered FPGA copy after BG2
            // becomes visible. Preserve the renderer's capture throughout the
            // menu and invalidate the flat view only when a write replaced it.
            auto* bank = gpu.VRAM[3] + 0x8000;
            if (std::memcmp(bank, golden_sun_backdrop_->data(), sizeof(GoldenSunBitmap)) == 0) return;
            std::memcpy(bank, golden_sun_backdrop_->data(), sizeof(GoldenSunBitmap));
            gpu.VRAMDirty[3].SetRange(0x8000 / melonDS::VRAMDirtyGranularity,
                sizeof(GoldenSunBitmap) / melonDS::VRAMDirtyGranularity);
            gpu.MarkExternalRenderVRAMMask(1u << 3);
        } else if (!golden_sun_backdrop_capture()) golden_sun_backdrop_.reset();
    }

    bool golden_sun_hud_mode() const
    {
        const auto& gpu = nds_->GPU;
        // The status panel belongs to engine B. Engine A selects a different
        // 3D/background layout inside the cabin and on the command screen.
        return !gpu.ScreenSwap && gpu.GPU2D_B.DispCnt == 0x11b55u && gpu.GPU2D_B.BGCnt[3] == 0x6082u &&
            gpu.VRAMCNT[2] == 0x93u;
    }

    void observe_golden_sun_hud_word(std::uint32_t address, std::uint32_t value)
    {
        if (!golden_sun_hud_) {
            if (address != GoldenSunHud::Marker || !GoldenSunHud::is_marker(value)) return;
            golden_sun_hud_ = std::make_unique<GoldenSunHud>();
        }
        golden_sun_hud_->write(address, value, timeline_replay_lcd_);
    }

    void apply_golden_sun_hud_line(unsigned line)
    {
        if (!golden_sun_hud_ || !golden_sun_hud_->ready ||
            timeline_replay_lcd_ - golden_sun_hud_->last_frame > 24 || !golden_sun_hud_mode()) return;
        auto& gpu = nds_->GPU;
        const auto& image = golden_sun_hud_->images[golden_sun_hud_->active];
        std::uint32_t changed = 0;
        for (unsigned x = 0; x < 64; ++x)
            changed |= gpu.WriteVRAM_BBGChanged(0x06200f00u + x * 4, image[line * 64 + x]);
        if (changed) gpu.MarkExternalRenderVRAMMask(changed);
    }

    void observe_golden_sun_marker(const frame_packet::Record& record)
    {
        if (golden_sun_display_ && record.address_or_aux >= 0x06840000u &&
            record.address_or_aux <= 0x0684c000u && frame_packet::record_byte_enable(record) == 15u) {
            observe_golden_sun_hud_word(record.address_or_aux, static_cast<std::uint32_t>(record.data));
        }
        if (golden_sun_display_ && record.address_or_aux == 0x06204000u &&
            (static_cast<std::uint32_t>(record.data) == 0x06204001u ||
             static_cast<std::uint32_t>(record.data) == 0x06204002u) &&
            frame_packet::record_byte_enable(record) == 15u) {
            golden_sun_marker_frame_ = timeline_replay_lcd_;
            golden_sun_scene_marker_ = static_cast<std::uint32_t>(record.data) - 0x06204000u;
        }
    }

    bool golden_sun_title_active(std::uint32_t frame) const
    {
        return golden_sun_scene_marker_ == 1 && frame - golden_sun_marker_frame_ <= 2;
    }

    bool golden_sun_prologue_active(std::uint32_t frame) const
    {
        return golden_sun_scene_marker_ == 2 && frame - golden_sun_marker_frame_ <= 2;
    }

    void select_golden_sun_capture_output(std::uint32_t frame)
    {
        if (!golden_sun_dual_settings_) return;
        const bool capture_only = golden_sun_valid_[0] && golden_sun_valid_[1] &&
            (golden_sun_title_active(frame) || golden_sun_prologue_active(frame)) && golden_sun_capture_mode();
        if (capture_only == golden_sun_capture_only_) return;
        auto settings = *golden_sun_dual_settings_;
        settings.EngineAOnly = capture_only;
        nds_->GPU.GetRenderer().SetRenderSettings(settings);
        golden_sun_capture_only_ = capture_only;
    }

    bool golden_sun_capture_mode() const
    {
        const auto& gpu = nds_->GPU;
        return gpu.ScreensEnabled && (gpu.GPU2D_A.DispCnt & 0xf0000u) == 0xe0000u &&
            (gpu.GPU2D_B.DispCnt & 0x1ffffu) == 0x10555u &&
            (gpu.CaptureCnt & 0x7fffffffu) == 0x00330010u;
    }

    bool golden_sun_single_screen_capture() const
    {
        const auto& gpu = nds_->GPU;
        return gpu.ScreensEnabled && !gpu.ScreenSwap &&
            gpu.GPU2D_A.DispCnt == 0xe135du && gpu.GPU2D_B.DispCnt == 0x10055u &&
            gpu.MasterBrightnessA == 0 && gpu.MasterBrightnessB == 0x8010u &&
            (gpu.CaptureCnt & 0x7fffffffu) == 0x40330010u;
    }

    bool golden_sun_lower_camera() const
    {
        if (!golden_sun_display_ || !golden_sun_capture_mode()) return false;
        const auto& gpu = nds_->GPU;
        const unsigned top = gpu.ScreenSwap ? gpu.MasterBrightnessA : gpu.MasterBrightnessB;
        const unsigned bottom = gpu.ScreenSwap ? gpu.MasterBrightnessB : gpu.MasterBrightnessA;
        const auto dark = [](unsigned r) { return (r >> 14) == 2 && (r & 31) >= 16; };
        return dark(top) && !dark(bottom);
    }

    void restore_golden_sun_screens(std::uint32_t frame, FullVideoBuffer& screens)
    {
        const auto& gpu = nds_->GPU;
        const bool title = golden_sun_title_active(frame) && golden_sun_capture_mode();
        const bool prologue = golden_sun_prologue_active(frame) && golden_sun_capture_mode();
        if (gpu.CaptureEnable && golden_sun_backdrop_capture()) capture_golden_sun_backdrop();
        const bool lower_only = !title && !prologue && golden_sun_lower_camera();
        const unsigned scene = title ? 1u : prologue ? 2u : lower_only ? 3u : 0u;
        if (scene != golden_sun_capture_scene_) golden_sun_valid_.fill(false);
        golden_sun_capture_scene_ = scene;
        if (!scene) {
            golden_sun_valid_.fill(false);
            return;
        }

        // Both cameras capture into bank D. The original HBlank transfer
        // reads a CPU copy of the other view, invisible to the FPGA.
        if (gpu.CaptureEnable) {
            const unsigned polys = gpu.GPU3D.RenderNumPolygons;
            const bool landscape = polys >= 1200 && polys <= 1400;
            if ((prologue || lower_only) ? polys > 0 && (!prologue || golden_sun_render_camera_ >= 0)
                                         : (polys == 9 || landscape)) {
                // A missed swap can put the display registers one camera ahead
                // of the polygons. The tag follows the polygon bank to VBlank.
                const unsigned view = lower_only ? 1u : prologue ?
                    unsigned(golden_sun_render_camera_) : unsigned(landscape);
                const auto* pixels = reinterpret_cast<const std::uint16_t*>(gpu.VRAM[3]);
                auto& captured = (*golden_sun_screens_)[view];
                for (std::size_t i = 0; i < captured.size(); ++i) {
                    const unsigned color = pixels[i];
                    captured[i] = ((color & 31u) << 1) | ((color & 0x03e0u) << 4) |
                        ((color & 0x7c00u) << 7);
                }
                golden_sun_valid_[view] = true;
                golden_sun_last_capture_[view] = frame;
            }
        }
        const unsigned engine_a_screen = gpu.ScreenSwap ? 0 : 1;
        for (unsigned screen = 0; screen < 2; ++screen) {
            if (!golden_sun_valid_[screen]) continue;
            screens[screen] = (*golden_sun_screens_)[screen];
            const unsigned brightness = screen == engine_a_screen ? gpu.MasterBrightnessA : gpu.MasterBrightnessB;
            const unsigned factor = std::min(brightness & 31u, 16u);
            if ((brightness >> 14) == 1)
                for (auto& pixel : screens[screen]) pixel = melonDS::ColorBrightnessUp(pixel, factor, 0);
            else if ((brightness >> 14) == 2)
                for (auto& pixel : screens[screen]) pixel = melonDS::ColorBrightnessDown(pixel, factor, 15);
        }
    }

    bool apply_dawn_bbg_pairs(const frame_packet::Record* records, std::size_t count)
    {
        constexpr std::size_t page = melonDS::VRAMDirtyGranularity;
        static_assert(page % 8 == 0 && 0x4000 % page == 0);
        auto& gpu = nds_->GPU;
        while (count) {
            const auto& first = records[0];
            if (!apply_castlevania_vram_pair(first)) return false;

            std::size_t used = 1;
            const auto address = first.address_or_aux;
            if ((address & 0xffe00007u) == 0x06200000u &&
                frame_packet::record_tag(first) == 2u &&
                frame_packet::record_byte_enable(first) == 15u &&
                gpu.VRAMMap_BBG[(address >> 14) & 7u] == (1u << 7)) {
                const auto offset = address & 0x7fffu;
                const auto limit = std::min(count, (page - offset % page) / 8);
                // The first record applied the timestamp and geometry barriers.
                // In this mapping an equal store changes neither H nor its dirty bits.
                while (used < limit && records[used].metadata == first.metadata &&
                       records[used].address_or_aux == address + used * 8) {
                    std::uint64_t previous;
                    std::memcpy(&previous, gpu.VRAM_H + offset + used * 8,
                                sizeof(previous));
                    if (previous != records[used].data) break;
                    ++used;
                }
            }
            records += used;
            count -= used;
        }
        return true;
    }

    bool apply_dawn_lcdc_pairs(const frame_packet::Record* records, std::size_t count)
    {
        constexpr std::size_t block = melonDS::VRAMDirtyGranularity;
        auto& gpu = nds_->GPU;
        while (count) {
            const auto& first = *records;
            if (!apply_castlevania_vram_pair(first)) return false;
            std::size_t used = 1;
            const auto addr = first.address_or_aux;
            if ((addr & 0xfffe0007u) == 0x06800000u && count >= 4 &&
                frame_packet::record_tag(first) == 2u &&
                frame_packet::record_byte_enable(first) == 15u) {
                const auto offset = addr & 0x1ffffu;
                bool ordinary = true;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
                // A header write can arm the decoder. Once armed, each word
                // can advance a transaction. Use scalar writes in either case.
                ordinary = !gpu.FmvReceiverEnabled ||
                    (!gpu.FmvPackedColor.Armed[0] && !gpu.FmvPackedColor.DirtyAll[0] &&
                     offset / block != gpu.FmvPackedColor.Header / block);
#endif
                if (ordinary) {
                    const auto limit = std::min(count, (block - offset % block) / 8);
                    const bool mapped = (gpu.VRAMMap_LCDC & 1u) != 0;
                    // The first write performed the timestamp, dirty and
                    // revision updates even when the guest wrote the same bytes.
                    while (used < limit && records[used].metadata == first.metadata &&
                           records[used].address_or_aux == addr + used * 8) {
                        if (mapped)
                            std::memcpy(gpu.VRAM[0] + offset + used * 8,
                                        &records[used].data, 8);
                        ++used;
                    }
                }
            }
            records += used;
            count -= used;
        }
        return true;
    }

    bool apply_castlevania_vram_pair(const frame_packet::Record& record)
    {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        // Dispatch once per run from replay, so the ordinary apply() body
        // keeps its original compiled path for every other cartridge.
        if (!arm_video_engine_b_only_ &&
            frame_packet::record_tag(record) == 2u &&
            frame_packet::record_byte_enable(record) == 15u &&
            !(record.address_or_aux & 3u) &&
            record.address_or_aux % melonDS::VRAMDirtyGranularity <=
                melonDS::VRAMDirtyGranularity - 8 &&
            virtual_vram_range(record.address_or_aux)) {
            if (packet_timestamp_ >
                (std::numeric_limits<std::uint64_t>::max() >> nds_->ARM9ClockShift))
                return fail(FaultBadEvent, "record timestamp overflow");
            if (!advance_engine_b_before_write(record)) return false;
            flush_pending_geometry();
            if (packet_saw_swap_)
                return fail(FaultBadEvent,
                    "record followed SWAP_BUFFERS in one frame packet");
            observe_golden_sun_marker(record);
            if (golden_sun_display_ && record.address_or_aux >= 0x06840000u &&
                record.address_or_aux < 0x0684c000u)
                observe_golden_sun_hud_word(record.address_or_aux + 4, record.data >> 32);
            return apply_same_block_vram_pair(record);
        }
#endif
        return apply(record);
    }

    void flush_external_vram_revisions()
    {
        if (!pending_external_vram_mask_) return;
        auto started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            started = std::chrono::steady_clock::now();
        nds_->GPU.MarkExternalRenderVRAMMask(pending_external_vram_mask_);
        pending_external_vram_mask_ = 0;
        if (pipeline_profile_enabled_)
            record_plain_profile_sample(
                external_vram_flushes_, external_vram_flush_total_ns_,
                external_vram_flush_max_ns_, started);
    }

    static AccessWidth packet_width(const frame_packet::Record& record)
    {
        return static_cast<AccessWidth>(frame_packet::record_tag(record) & 3u);
    }

    static bool packet_is_arm7(const frame_packet::Record& record)
    {
        return (frame_packet::record_tag(record) & 4u) != 0;
    }

    static Event packet_write_event(
        const frame_packet::Record& record, EventType type,
        std::uint64_t timestamp)
    {
        Event event {};
        event.address = record.address_or_aux;
        event.data = static_cast<std::uint32_t>(record.data);
        event.metadata = make_metadata(
            type, packet_is_arm7(record), packet_width(record),
            frame_packet::record_byte_enable(record));
        event.timestamp_low = static_cast<std::uint32_t>(timestamp);
        event.timestamp_high = static_cast<std::uint32_t>(timestamp >> 32);
        return event;
    }

    bool valid_packet_write(const frame_packet::Record& record) const
    {
        return (frame_packet::record_tag(record) & 0xf8u) == 0 &&
            static_cast<unsigned>(packet_width(record)) <=
                static_cast<unsigned>(AccessWidth::Word) &&
            (record.data >> 32) == 0;
    }

    bool apply_arm_video_write(const frame_packet::Record& record, bool deferred_b = false)
    {
        const auto kind = frame_packet::record_kind(record);
        // The packet consumer has already validated every compact record. In
        // production the shadow is diagnostic-only and otherwise duplicates
        // every register/palette/OAM mutation that melonDS applies below.
        // Retain its inexpensive HBlank continuity check, and retain the full
        // reconstruction for the synchronous self-test/diagnostic path.
        if (!deferred_b && !arm_video_engine_b_only_ &&
            (!asynchronous_arm_video_replay_ ||
             kind == frame_packet::RecordKind::HBlank) &&
            !arm_video_shadow_.apply_compact_record(
                record, asynchronous_arm_video_replay_ ?
                    replay_packet_frame_ : packet_header_.frame))
            return fail(
                FaultBadEvent, arm_video_shadow_.error().c_str());

        if (kind == frame_packet::RecordKind::HBlank)
            return apply_arm_video_phase(record);

        const auto raw_width = static_cast<std::uint8_t>(
            (record.metadata >> 8) & 0x03u);
        if (raw_width > static_cast<std::uint8_t>(AccessWidth::Word))
            return fail(FaultBadEvent, "invalid ARM video write width");

        Event event {};
        event.address = record.address_or_aux;
        event.data = static_cast<std::uint32_t>(record.data);
        event.metadata = make_metadata(
            EventType::Arm9GpuIoWrite, false,
            static_cast<AccessWidth>(raw_width),
            frame_packet::record_byte_enable(record));
        const auto access = decode_io_access(event);
        if (!access)
            return fail(FaultBadEvent, "invalid ARM video byte enable");

        if (mkds_b_batch_ && !deferred_b &&
            nds4mister::replay::MkdsBUpdateBatch::selected(record))
            return mkds_b_batch_->write(record,
                nds_->GPU.GPU2D_B.DispCnt == nds4mister::replay::MkdsBUpdateBatch::RaceDisplay,
                frame_packet::record_has_scanline(record) ?
                    frame_packet::record_scanline(record) : arm_video_last_line_,
                [this](const auto& r) { return apply_arm_video_write(r, true); });

        // Keep the Engine B display-control diagnostic at the architectural
        // write boundary.  The live failure can otherwise only tell us that
        // melonDS ended with display mode zero; these counters distinguish a
        // missing upper-half transport event from a replay/masking problem.
        constexpr std::uint32_t EngineBDispCnt = 0x04001000u;
        const auto access_last = access->address + access->bytes - 1u;
        if (access->address <= EngineBDispCnt + 3u &&
            access_last >= EngineBDispCnt) {
            arm_video_engine_b_dispcnt_writes_.fetch_add(
                1, std::memory_order_relaxed);
            if (access->address <= EngineBDispCnt + 1u &&
                access_last >= EngineBDispCnt)
                arm_video_engine_b_dispcnt_low_writes_.fetch_add(
                    1, std::memory_order_relaxed);
            if (access->address <= EngineBDispCnt + 3u &&
                access_last >= EngineBDispCnt + 2u)
                arm_video_engine_b_dispcnt_high_writes_.fetch_add(
                    1, std::memory_order_relaxed);
            if (access->address == EngineBDispCnt && access->bytes == 4)
                arm_video_engine_b_dispcnt_word_writes_.fetch_add(
                    1, std::memory_order_relaxed);
            if (access->value != 0)
                arm_video_engine_b_dispcnt_nonzero_writes_.fetch_add(
                    1, std::memory_order_relaxed);
            if ((access->value & 0x00030000u) != 0)
                arm_video_engine_b_display_mode_writes_.fetch_add(
                    1, std::memory_order_relaxed);
            arm_video_engine_b_dispcnt_value_or_.fetch_or(
                access->value, std::memory_order_relaxed);
            arm_video_engine_b_dispcnt_last_address_.store(
                access->address, std::memory_order_relaxed);
            arm_video_engine_b_dispcnt_last_value_.store(
                access->value, std::memory_order_relaxed);
            arm_video_engine_b_dispcnt_last_bytes_.store(
                access->bytes, std::memory_order_relaxed);
        }

        // These records describe writes that the FPGA has already accepted.
        // Feed them through melonDS's normal ARM9 memory API so GPU2D register
        // masks, palette/OAM power rules, dirty tracking, and mapped VRAM
        // rendering all use the maintained emulator implementation. Only a
        // complete frame from that private renderer is published to scanout.
        // Compact palette/OAM accesses are naturally aligned and contained in
        // one four-byte word. Compare the effective storage around the normal
        // write: byte/power-rejected and same-value writes must retain their
        // ordinary dirty side effects without evicting unchanged cached lines.
        const bool palette_access = (access->address >> 24) == 0x05u;
        const bool oam_access = access->address >= 0x07000000u &&
            access->address < 0x07000800u;
        const auto* effective_word = palette_access ?
            nds_->GPU.Palette + (access->address & 0x7fcu) : oam_access ?
            nds_->GPU.OAM + (access->address & 0x7fcu) : nullptr;
        std::uint32_t before_word = 0;
        if (effective_word)
            std::memcpy(&before_word, effective_word, sizeof(before_word));
        const auto blank_before =
            arm_video_engine_b_only_ ? 0u : forced_blank_bits();
        // The FPGA can deliver the next C/D capture after drawing line 191
        // but before it forwards line 192. Retire the bank that was drawn.
        if (radiant_capture_ && access->address == 0x04000064u && access->bytes == 4 &&
            arm_video_last_line_ == 191 && frame_packet::record_has_scanline(record) &&
            frame_packet::record_scanline(record) == 191 && nds_->GPU.CaptureEnable &&
            !radiant_finishing_capture_) {
            const auto current = nds_->GPU.CaptureCnt;
            constexpr std::uint32_t CaptureC = 0x80320010u, CaptureD = 0x80330010u;
            if ((current == CaptureC && access->value == CaptureD) ||
                (current == CaptureD && access->value == CaptureC))
                radiant_finishing_capture_ = current;
        }
        if (access->bytes == 1)
            nds_->ARM9Write8(
                access->address, static_cast<melonDS::u8>(access->value));
        else if (access->bytes == 2)
            nds_->ARM9Write16(
                access->address, static_cast<melonDS::u16>(access->value));
        else
            nds_->ARM9Write32(access->address, access->value);
        if (access->address <= EngineBDispCnt + 3u &&
            access_last >= EngineBDispCnt) {
            const auto effective = nds_->GPU.GPU2D_B.DispCnt;
            if (!arm_video_engine_b_dispcnt_seen_ ||
                effective != arm_video_engine_b_dispcnt_effective_) {
                arm_video_engine_b_dispcnt_seen_ = true;
                arm_video_engine_b_dispcnt_effective_ = effective;
                if (arm_video_engine_b_dispcnt_transition_count_ <
                    ArmVideoTransitionLimit) {
                    const auto index =
                        arm_video_engine_b_dispcnt_transition_count_++;
                    arm_video_engine_b_dispcnt_transition_values_[index] =
                        effective;
                    arm_video_engine_b_dispcnt_transition_frames_[index] =
                        replay_packet_frame_;
                    arm_video_engine_b_dispcnt_transition_lines_[index] =
                        frame_packet::record_has_scanline(record) ?
                            frame_packet::record_scanline(record) : 0x1ffu;
                    arm_video_engine_b_dispcnt_transition_addresses_[index] =
                        access->address;
                    arm_video_engine_b_dispcnt_transition_write_values_[index] =
                        access->value;
                    arm_video_engine_b_dispcnt_transition_bytes_[index] =
                        access->bytes;
                }
            }
        }
        if (effective_word) {
            std::uint32_t after_word = 0;
            std::memcpy(&after_word, effective_word, sizeof(after_word));
            if (after_word != before_word) {
                if (palette_access)
                    nds_->GPU.MarkExternalRenderPalette(
                        access->address & 0x7ffu, access->bytes);
                else
                    nds_->GPU.MarkExternalRenderOAM(
                        access->address & 0x7ffu, access->bytes);
            }
        }
        // Late forced-blank recovery: an engine entering forced blank during
        // VBlank is a candidate; the write that takes the last candidate out
        // of it releases any held line phases.
        if (!arm_video_engine_b_only_) {
            const auto blank_after = forced_blank_bits();
            if (blank_after != blank_before) {
                const auto entered = blank_after & ~blank_before;
                if (arm_video_last_line_ >= 192) {
                    if (entered & 1u) late_blank_armed_[0] = true;
                    if (entered & 2u) late_blank_armed_[1] = true;
                }
                if (late_blank_hold_ && !late_blank_blocked())
                    return release_late_blank();
            }
        }
        return true;
    }

    // DISPCNT bit 7 (forced blank) of engine A (bit 0) and engine B (bit 1).
    unsigned forced_blank_bits() const
    {
        return ((nds_->GPU.GPU2D_A.DispCnt >> 7) & 1u) |
               (((nds_->GPU.GPU2D_B.DispCnt >> 7) & 1u) << 1);
    }

    bool late_blank_blocked() const
    {
        const auto blank = forced_blank_bits();
        return (late_blank_armed_[0] && (blank & 1u)) ||
               (late_blank_armed_[1] && (blank & 2u));
    }

    // melonDS delays DISPCNT by two lines (DispCntLatch): forced blank holds,
    // and layers stay off, for two lines after the write that clears it. For
    // an engine whose clear is being treated as having landed before line 0,
    // settle that pipeline now so line 0 already sees it.
    void settle_late_blank_latches()
    {
        auto settle = [](auto& engine) {
            for (auto& latch : engine.DispCntLatch) latch = engine.DispCnt;
        };
        if (late_blank_armed_[0] && !(forced_blank_bits() & 1u))
            settle(nds_->GPU.GPU2D_A);
        if (late_blank_armed_[1] && !(forced_blank_bits() & 2u))
            settle(nds_->GPU.GPU2D_B);
    }

    bool release_late_blank()
    {
        settle_late_blank_latches();
        late_blank_hold_ = false;
        late_blank_armed_[0] = late_blank_armed_[1] = false;
        ++late_blank_releases_;
        auto held = std::move(late_blank_held_);
        late_blank_held_.clear();
        for (const auto& phase : held) {
            if (!apply_arm_video_phase_line(phase)) return false;
            arm_video_last_line_ = static_cast<int>(phase.address_or_aux);
        }
        return true;
    }

    // Late forced-blank recovery. Games commonly set DISPCNT forced blank at
    // the start of VBlank, upload the next frame's graphics, and clear it
    // again before VBlank ends. When the FPGA runs that handler slower than a
    // DS (DMA into SDRAM-backed VRAM, a heavy frame), the clear can land a few
    // lines into the next frame, and those lines are composed white.
    //
    // So when a frame starts with forced blank still set on an engine that
    // set it during the previous VBlank, its line phases are held while the
    // writes behind them keep being applied. The moment the flagged engines
    // leave forced blank, the held lines are composed with that state - the
    // frame the game meant to show had its handler finished in time. An
    // engine the game blanks deliberately never set the bit in that VBlank,
    // or stays blanked past LateBlankHoldLines, and composes unchanged.
    bool apply_full_video_phase(const frame_packet::Record& record)
    {
        const auto line = record.address_or_aux;
        if (late_blank_hold_) {
            late_blank_held_.push_back(record);
            if (line < LateBlankHoldLines) return true;
            return release_late_blank();
        }
        if (line == 0 && arm_video_phase_started_) {
            if (late_blank_blocked()) {
                late_blank_hold_ = true;
                late_blank_held_.clear();
                late_blank_held_.push_back(record);
                return true;
            }
            // cleared in time, but perhaps only in the last lines of VBlank
            settle_late_blank_latches();
            late_blank_armed_[0] = late_blank_armed_[1] = false;
        }
        if (!apply_arm_video_phase_line(record)) return false;
        arm_video_last_line_ = static_cast<int>(line);
        return true;
    }

    bool apply_arm_video_phase(const frame_packet::Record& record)
    {
        if (!arm_video_engine_b_only_)
            return apply_full_video_phase(record);

        auto target_line = record.address_or_aux;
        const auto display_frame = static_cast<std::uint32_t>(record.data);
        if (target_line >= 263)
            return fail(FaultBadFrame, "invalid sparse LCD phase line");

        if (target_line == 0) {
            // Sparse transport omits VBlank-only lines, but melonDS line 262
            // resets affine references and BG/OBJ mosaic state and primes OBJ
            // line zero. Complete that architectural tail immediately before
            // the next frame starts, after every ordered VBlank write for the
            // old frame has already been applied. Advancing it at line 192
            // would apply those later writes one frame too late.
            if (arm_video_phase_started_ &&
                display_frame != arm_video_sparse_frame_ &&
                arm_video_sparse_last_line_ >= 0 &&
                arm_video_sparse_last_line_ < 262) {
                for (auto line = arm_video_sparse_last_line_ + 1;
                     line <= 262; ++line) {
                    auto phase = record;
                    phase.address_or_aux = static_cast<std::uint32_t>(line);
                    phase.data = arm_video_sparse_frame_;
                    if (!apply_arm_video_phase_line(phase)) return false;
                    arm_video_sparse_last_line_ = line;
                }
            }
            // A new line-0 marker is the only legal sparse frame restart.
            arm_video_sparse_frame_ = display_frame;
            arm_video_sparse_last_line_ = -1;
        } else if (!arm_video_phase_started_ ||
                   display_frame != arm_video_sparse_frame_) {
            return true;
        }

        // Line 192 closes the visible frame. The remaining architectural
        // VBlank lifecycle is completed above at the next ordered line zero.
        if (static_cast<int>(target_line) <= arm_video_sparse_last_line_)
            return true;

        for (auto line = arm_video_sparse_last_line_ + 1;
             line <= static_cast<int>(target_line); ++line) {
            auto phase = record;
            phase.address_or_aux = static_cast<std::uint32_t>(line);
            phase.data = arm_video_sparse_frame_;
            if (!apply_arm_video_phase_line(phase)) return false;
            arm_video_sparse_last_line_ = line;
        }
        return true;
    }

    bool advance_engine_b_before_write(
        const frame_packet::Record& record)
    {
        if (!arm_video_engine_b_only_ || !arm_video_phase_started_ ||
            !frame_packet::record_has_scanline(record))
            return true;
        auto phase = nds4mister::arm_video::make_record(
            nds4mister::arm_video::RecordKind::HBlank, 0, 0,
            frame_packet::record_scanline(record),
            arm_video_sparse_frame_);
        return apply_arm_video_phase(phase);
    }

    bool apply_arm_video_phase_line(const frame_packet::Record& record)
    {
        if (!arm_video_render_shadow_ && !arm_video_engine_b_only_)
            return true;

        const auto line = record.address_or_aux;
        const auto display_frame = static_cast<std::uint32_t>(record.data);
        timeline_replay_lcd_ = display_frame;
        timeline_replay_line_ = line;
        unsigned field_retry_queue = 0;
        // Admission may occur midway through a display frame. Wait for the
        // first complete line-0 epoch instead of publishing a partial shadow.
        if (!arm_video_phase_started_ && line != 0) return true;

        if (matched_display_test_) {
            // The companion core retains every LCD phase in timestamp order.
            // Missing phases must fail closed, never silently pair stale 3D.
            if (arm_video_phase_started_ && line != matched_next_line_)
                return fail(FaultBadFrame, "matched-display LCD phase gap");
            matched_next_line_ = line == 262 ? 0 : line + 1;
        }

        if (map_rows_.count) {
            if (map_rows_.accepts(display_frame, line)) {
                ++map_rows_.count;
                return true;
            }
            if (!draw_pending_map_rows(33,line)) return false;
        }

        if (line == 192 && mkds_b_batch_ && !mkds_b_batch_->blank(
                [this](const auto& r) { return apply_arm_video_write(r, true); }))
            return false;

        if (line == 0) {
            slot_fades_.first_scanline();
            if (unova_backdrop_) {
                if (slot_fades_.reject_pair) unova_backdrop_.reset();
                else restore_unova_backdrop();
            }
            if (golden_sun_display_) {
                restore_golden_sun_backdrop();
                select_golden_sun_capture_output(display_frame);
            }
            // A copied packet can outlive its H3B slot. Advance every melonDS
            // state transition, but derive the first complete frame and then
            // exactly one frame per cadence. Publication swaps only completed
            // banks, so omitted frames repeat the previous valid image.
            arm_video_render_this_frame_ = arm_video_engine_b_only_ ||
                !asynchronous_arm_video_replay_ ||
                !arm_video_frame_ready_ ||
                arm_video_skipped_frames_ >=
                    (matched_display_test_ ? (matched_full_rate_ ? 1u : 2u) :
                        ReplayRenderCadence) - 1;
            // Offline diagnostics reproduce the captured admission schedule.
            // Extra derived captures can change later VRAM/capture contents;
            // rendering skipped frames is not a valid live-image oracle.
            if (perf_replay_admission_)
                arm_video_render_this_frame_ = perf_replay_admission_->count(display_frame) != 0;
            // The opening book displays capture bank D on the lower LCD while
            // the upper LCD is black. Recompose when the game arms a capture.
            // Give direct writes a periodic refresh if captures stop. Skipped
            // pictures still replay every display and geometry event.
            if (matched_display_test_ && asynchronous_arm_video_replay_ &&
                golden_sun_display_ && arm_video_frame_ready_ && golden_sun_single_screen_capture())
                arm_video_render_this_frame_ = (nds_->GPU.CaptureCnt & (1u << 31)) != 0 ||
                    arm_video_skipped_frames_ >= 3;
            if (matched_display_test_ && asynchronous_arm_video_replay_ &&
                arm_video_render_this_frame_) {
                const auto latest = replay_state_.latest_input_frame();
                const auto queued = replay_queue_count();
                const bool near_head = nds4mister::replay::matched_display_can_draw(
                    replay_packet_frame_, latest, queued, matched_packet_limit_);
                const auto& g3d = nds_->GPU.GPU3D;
                const bool golden_title = golden_sun_title_active(display_frame);
                // The title submits two filler polygons when its 3D lists are omitted.
                // Draw complete camera submissions before their shared capture bank is reused.
                const bool complete_camera = g3d.RenderNumPolygons == 9 ||
                    (g3d.RenderNumPolygons >= 1200 && g3d.RenderNumPolygons <= 1400);
                const bool ffiii_scene = ffiii_display_ && g3d.RenderNumPolygons > 0;
                const bool new_geometry = !matched_3d_revision_valid_ || matched_3d_revision_ != g3d.RenderStateRevision;
                // The field uses 3D on the touch screen and a 2D status panel above.
                // Redrawing an unchanged cabin can delay the game's ordered geometry reads.
                // Keep a regular refresh for the HUD and field controls between new scenes.
                const auto main_display = nds_->GPU.GPU2D_A.DispCnt;
                const bool golden_field = golden_sun_display_ && golden_sun_hud_mode() &&
                    (main_display == 0x1175cu || main_display == 0x1135du);
                // C and D alternate on the field. When one view falls behind,
                // grant it one extra frame of latitude, within the packet budget.
                // Keep all regular admissions and never wait for the other view.
                const auto& gpu = nds_->GPU;
                const auto capture = gpu.CaptureCnt;
                const auto bank = (capture >> 16) & 1u;
                const bool field_capture = quest_field_captures_ && gpu.ScreensEnabled &&
                    ((capture == 0xc0320010u && main_display == 0xaf728u && gpu.GPU2D_B.DispCnt == 0x11023u) ||
                     (capture == 0xc0330010u && main_display == 0xef728u && gpu.GPU2D_B.DispCnt == 0x10823u));
                // Keep normal scheduling. On an alternating camera capture that
                // is one frame too old for normal admission, give the upper
                // view a chance to catch up when its geometry count changes.
                // Reserve extra lower-view draws for the blank upper scene.
                bool priority_bank = bank == 0;
                if (cabin_views_ && field_capture)
                {
                    const auto count = g3d.RenderNumPolygons;
                    if (bank == 1u)
                    {
                        priority_bank = count >= 1 && count <= 64 &&
                            count != last_upper_polygons_;
                    }
                    else
                    {
                        priority_bank = last_upper_polygons_ == 1 &&
                            display_frame - last_field_capture_[1] < 4u;
                    }
                }
                const bool late_view = field_capture && priority_bank && new_geometry &&
                    display_frame - last_field_capture_[bank] >= 4u &&
                    display_frame - last_field_capture_[1u-bank] < 4u &&
                    std::uint32_t(latest - replay_packet_frame_) == 2u && queued <= matched_packet_limit_;
                // The ship view can retain its 3D plane across adjacent updates.
                // Allow a HUD refresh after one repeat, and never omit a capture.
                const bool fresh_ship = infinite_space_priority_ && matched_reuse_3d_ &&
                    g3d.RenderNumPolygons > 0 && (main_display & 8u) &&
                    !(nds_->GPU.CaptureCnt & (1u << 31));
                const bool fresh_scene = (ffiii_scene || golden_field || fresh_ship) && new_geometry && queued < 48 &&
                    std::uint32_t(latest - replay_packet_frame_) <= 2;
                // On the walking field the same camera is submitted twice.
                // Give an already queued new view priority over one old-view
                // refresh. Preserve every command, capture and LCD phase.
                // A published current-frame swap identifies an incoming view
                // directly. The size of the previous list varies with camera
                // position. Keep the stricter size limits for pending work
                // without a queued swap, and for all other cartridge profiles.
                const bool typical_field = g3d.RenderNumPolygons >= 200u &&
                    g3d.RenderNumPolygons <= 420u;
                const bool unova_scene = fpga3d::unovaIndexedTextures &&
                    g3d.RenderNumPolygons > 0u && g3d.RenderNumPolygons <= 600u;
                // In Black 2 and White 2 the field camera can be unchanged
                // even when a new list is already waiting. Only prefer that
                // list after displaying this exact bank on the preceding
                // refresh. Do not apply this to either screen during capture.
                const bool sequel_walk = fpga3d::sequelBands && linked_field_models_ &&
                    gpu.GPU2D_B.DispCnt == 0x11710u && g3d.RenderNumPolygons >= 200u &&
                    g3d.RenderNumPolygons <= 600u;
                const bool old_field_view = !new_geometry && g3d.RenderFrameIdentical &&
                    field_lists_.active() && !field_lists_.johto() && (field_vertices_ || sequel_walk) &&
                    matched_full_rate_ && matched_reuse_3d_ && !matched_recovery_skip_enabled_ &&
                    arm_video_frame_ready_ &&
                    arm_video_render_shadow_ && !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !pipeline_profile_enabled_ && !black_event_trace_enabled_ && !golden_sun_display_ &&
                    !gpu.CaptureEnable && !(capture & (1u<<31)) && main_display == 0x111718u &&
                    g3d.RenderDispCnt == 0x39u && matched_packet_limit_ == 16u &&
                    near_head &&
                    (((typical_field || unova_scene || sequel_walk) && !arm_video_skipped_frames_ &&
                      std::uint32_t(display_frame - arm_video_frame_) == 1u &&
                      queued_field_swap(display_frame, queued, fpga3d::unovaIndexedTextures || sequel_walk)) ||
                     // A swap after line 192 already belongs to the next
                     // VBlank. On White's field only, do not rasterize the
                     // old camera a second time in front of that pending view.
                     // Replay still consumes both lists and all LCD events.
                     (typical_field && white_pending_ && arm_video_skipped_frames_ == 1u &&
                      std::uint32_t(display_frame - arm_video_frame_) == 2u &&
                      queued <= 1u && g3d.FlushRequest == 1u &&
                      g3d.NumPolygons >= 200u && g3d.NumPolygons <= 420u));
                const bool repeat_geometry = !new_geometry &&
                    (old_field_view || ((ffiii_scene || golden_field) && arm_video_skipped_frames_ < 4) ||
                     (fresh_ship && g3d.RenderFrameIdentical && arm_video_skipped_frames_ == 0));
                const bool landscape_due = !golden_sun_valid_[1] ||
                    display_frame - golden_sun_last_capture_[1] >= 6;
                const bool logo_due = !golden_sun_valid_[0] ||
                    display_frame - golden_sun_last_capture_[0] >= 6;
                const bool capture_camera = complete_camera && queued < ReplayQueueCapacity - 48 &&
                    (g3d.RenderNumPolygons != 9 || logo_due || !landscape_due);
                const bool prologue_camera = golden_sun_prologue_active(display_frame) &&
                    g3d.RenderNumPolygons && queued < 96 &&
                    (landscape_due || logo_due);
                const bool menu_capture = golden_sun_display_ && golden_sun_backdrop_capture() &&
                    (nds_->GPU.CaptureCnt & (1u << 31));
                // In the NSMB map, a large scene can narrowly miss the age
                // check twice in succession. Give just the second picture one
                // extra frame of latitude within the existing packet budget.
                // The next decision always uses the ordinary age limit.
                const bool map_due = !near_head && bg_palette_ && matched_full_rate_ &&
                    !matched_recovery_skip_enabled_ && arm_video_frame_ready_ &&
                    arm_video_skipped_frames_ == 1u && new_geometry &&
                    std::uint32_t(latest - replay_packet_frame_) == 2u &&
                    queued <= matched_packet_limit_ && queued <= 16u &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !nds_->GPU.CaptureEnable && !(nds_->GPU.CaptureCnt & (1u << 31)) &&
                    main_display == 0xc821113du && nds_->GPU.GPU2D_B.DispCnt == 0x11f10u &&
                    g3d.RenderNumPolygons >= 500 && g3d.RenderNumPolygons <= 1024;
                // A single outdoor picture can contain more than 16 short
                // query packets. When still on the newest input frame and
                // the previous picture was omitted, allow that scene to draw.
                // No history extension, extra waits, or change to captures.
                // Johto normally submits once every two refreshes. The second
                // opportunity can arrive with the next frame's short queries
                // already queued. Keep the normal one-frame age limit, and
                // accept this last copy only if we missed the first draw.
                const bool johto_second = field_lists_.johto() &&
                    arm_video_skipped_frames_ == 1u && g3d.RenderFrameIdentical &&
                    std::uint32_t(latest - replay_packet_frame_) == 1u;
                // Only accelerate the first opportunity for new geometry.
                // SoulSilver uses the current input frame and shorter queue.
                // HeartGold has headroom for a longer queue on small scenes.
                // Leave the second opportunity and other field rules intact.
                const bool johto_first = field_lists_.johto() &&
                    !arm_video_skipped_frames_ && !g3d.RenderFrameIdentical &&
                    (soulsilver_ ? latest == replay_packet_frame_ :
                        (g3d.RenderNumPolygons <= 300u &&
                         std::uint32_t(latest - replay_packet_frame_) <= 1u));
                // With pending LCD rows, fresh large outdoor scenes can
                // replay the next geometry bank while the raster is busy.
                // Do not admit a late repeat or extend the one-frame limit.
                const bool johto_overlap = field_lists_.johto() && matched_reuse_3d_ &&
                    !arm_video_skipped_frames_ && !g3d.RenderFrameIdentical &&
                    arm_video_render_shadow_ && !pipeline_profile_enabled_ &&
                    !black_event_trace_enabled_ && !golden_sun_display_ &&
                    g3d.RenderNumPolygons > 360u && (g3d.RenderDispCnt & 0x4fefu) == 0x29u &&
                    (std::uint32_t(latest - replay_packet_frame_) == 1u ||
                     // HeartGold can also overlap a split list in the current
                     // frame. Use the shorter bound for this first chance.
                     (!soulsilver_ && latest == replay_packet_frame_ && queued <= 24u));
                // A fresh Unova outdoor list can overlap the next field
                // packet burst. Keep the normal age and recovery bounds.
                const bool unova_first = field_lists_.originalScheduling() && !field_lists_.johto() &&
                    matched_reuse_3d_ && arm_video_render_shadow_ &&
                    !pipeline_profile_enabled_ && !black_event_trace_enabled_ && !golden_sun_display_ &&
                    !arm_video_skipped_frames_ && !g3d.RenderFrameIdentical &&
                    std::uint32_t(latest - replay_packet_frame_) == 1u &&
                    main_display == 0x111718u && g3d.RenderDispCnt == 0x39u &&
                    g3d.RenderNumPolygons <= 420u;
                // Black 2 can submit a complete new textured scene across
                // more than 16 packets while replay is within one frame.
                // After three missed refreshes let that bank start now. Keep
                // every ordinary admission, row fence and capture operation.
                const bool blend_due = !near_head && fpga3d::sequelBands && !fpga3d::white2Rows &&
                    arm_video_skipped_frames_ >= 3u && matched_packet_limit_ == 16u &&
                    queued > 16u && queued <= 24u &&
                    std::uint32_t(latest - replay_packet_frame_) <= 1u &&
                    new_geometry && !g3d.RenderFrameIdentical && matched_full_rate_ &&
                    matched_reuse_3d_ && !matched_recovery_skip_enabled_ &&
                    arm_video_frame_ready_ && arm_video_render_shadow_ &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !pipeline_profile_enabled_ && !black_event_trace_enabled_ &&
                    !golden_sun_display_ && (capture & 0xffff0000u) == 0xc0330000u &&
                    (gpu.VRAMMap_LCDC & 8u) && (main_display & 0x000f0108u) == 0x000e0108u &&
                    (g3d.RenderDispCnt & 0x4fefu) == 9u &&
                    g3d.RenderNumPolygons >= 500u && g3d.RenderNumPolygons <= 2048u;
                const bool model_due = !near_head && field_lists_.johto() &&
                    field_vertices_ && matched_full_rate_ && matched_reuse_3d_ &&
                    !matched_recovery_skip_enabled_ && arm_video_frame_ready_ &&
                    arm_video_render_shadow_ && !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !pipeline_profile_enabled_ && !black_event_trace_enabled_ && !golden_sun_display_ &&
                    !gpu.CaptureEnable && !(capture & (1u << 31)) && (main_display & 8u) &&
                    matched_packet_limit_ == 16u && new_geometry &&
                    PendingMapRows::freshModel(g3d.RenderDispCnt, g3d.RenderNumPolygons,
                        g3d.RenderFrameIdentical, arm_video_skipped_frames_,
                        latest, replay_packet_frame_, queued, soulsilver_);
                const bool field_due = !near_head && field_vertices_ && field_lists_.active() &&
                    matched_full_rate_ && !matched_recovery_skip_enabled_ && arm_video_frame_ready_ &&
                    new_geometry && (johto_first || johto_overlap || unova_first || (arm_video_skipped_frames_ &&
                        (latest == replay_packet_frame_ || johto_second))) &&
                    // When HeartGold missed the first opportunity, allow
                    // two more packets only on the adjacent repeated list.
                    matched_packet_limit_ == 16 &&
                    queued <= (johto_overlap ? 30u : johto_first && !soulsilver_ ? 32u :
                               johto_second && !soulsilver_ ? 26u : 24u) &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !gpu.CaptureEnable && !(capture & (1u<<31)) && (main_display & 8u) &&
                    g3d.RenderNumPolygons>=200 && g3d.RenderNumPolygons<=600;
                if (field_due && !field_lists_.johto() && arm_video_skipped_frames_ == 1u &&
                    latest == replay_packet_frame_ && g3d.RenderFrameIdentical)
                    field_retry_queue = queued;
                // Only White 2 gains from the retry. Keep the ordinary queue
                // limit on Black 2, including the first frame after a skip.
                const bool outdoor_fresh = fpga3d::white2Rows && fpga3d::sequelBands &&
                    linked_field_models_ &&
                    field_lists_.active() && !near_head && matched_full_rate_ &&
                    !matched_recovery_skip_enabled_ && arm_video_frame_ready_ &&
                    matched_reuse_3d_ && arm_video_render_shadow_ &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ && !pipeline_profile_enabled_ &&
                    !black_event_trace_enabled_ && !golden_sun_display_ &&
                    !gpu.CaptureEnable && !(capture & (1u << 31)) &&
                    PendingMapRows::outdoorFresh(matched_packet_limit_, queued, arm_video_skipped_frames_,
                        replay_packet_frame_, latest, new_geometry, g3d.RenderFrameIdentical,
                        main_display, gpu.GPU2D_B.DispCnt, g3d.RenderDispCnt, g3d.RenderNumPolygons);
                const bool center_retry = fpga3d::white2Rows && field_lists_.active() &&
                    !near_head && matched_full_rate_ && !matched_recovery_skip_enabled_ &&
                    arm_video_frame_ready_ && matched_reuse_3d_ && arm_video_render_shadow_ &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ && !pipeline_profile_enabled_ &&
                    !black_event_trace_enabled_ && !golden_sun_display_ &&
                    !gpu.CaptureEnable && !(capture & (1u << 31)) &&
                    PendingMapRows::centerRetry(matched_packet_limit_, queued, arm_video_skipped_frames_,
                        replay_packet_frame_, latest, new_geometry, g3d.RenderFrameIdentical,
                        main_display, gpu.GPU2D_B.DispCnt, g3d.RenderDispCnt, g3d.RenderNumPolygons);
                // The two Spirit Tracks cameras alternate 3D captures
                // between C and D. Expensive views may never reach the
                // normal queue threshold even with recent geometry. Serve
                // an overdue camera after the other one has caught up.
                // Keep the packet and age limits even while catching up.
                const bool spirit_pair = fpga3d::spiritShadowStrips && gpu.ScreensEnabled &&
                    matched_full_rate_ && matched_reuse_3d_ && !matched_recovery_skip_enabled_ &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    gpu.GPU2D_B.DispCnt == 0x40211835u &&
                    ((main_display == 0x11118u && capture == 0x80320010u) ||
                     (main_display == 0x19118u && capture == 0x80330010u));
                const auto other_age = display_frame - last_spirit_capture_[1u-bank];
                const bool spirit_due = spirit_pair && !near_head && new_geometry &&
                    display_frame - last_spirit_capture_[bank] >= 8u && other_age < 6u &&
                    std::uint32_t(latest - replay_packet_frame_) <= 4u && queued <= 80u;
                // The two screens share a single 3D engine during course
                // previews. When the queue repeatedly selects just one bank,
                // allow a fresh view of the other one before it gets older.
                // Never drop an already eligible picture or wait for a mate.
                const bool kart_pair = fpga3d::kartTextureBanks && gpu.ScreensEnabled &&
                    matched_full_rate_ && !matched_recovery_skip_enabled_ &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    ((main_display == 0x11308u && gpu.GPU2D_B.DispCnt == 0x11025u &&
                      capture == 0x80320010u) ||
                     (main_display == 0x10308u && gpu.GPU2D_B.DispCnt == 0x10425u &&
                      capture == 0x80330010u));
                const bool kart_due = kart_pair && !near_head && new_geometry &&
                    display_frame - last_kart_capture_[bank] >= 4u &&
                    display_frame - last_kart_capture_[1u-bank] == 1u &&
                    ((std::uint32_t(latest - replay_packet_frame_) <= 2u && queued <= 24u) ||
                     (display_frame - last_kart_capture_[bank] >= 6u &&
                      std::uint32_t(latest - replay_packet_frame_) <= 3u && queued <= 36u));
                // Dawn streams several packets per picture. After one missed
                // picture, admit the next complete swap at age two if the
                // normal packet limit still holds. Do not extend the window
                // again until another picture has actually been presented.
                const bool dawn_due = dawn_damage_probe_ && !near_head &&
                    matched_full_rate_ && !matched_recovery_skip_enabled_ &&
                    arm_video_frame_ready_ && arm_video_skipped_frames_ == 1u &&
                    new_geometry && std::uint32_t(latest - replay_packet_frame_) == 2u &&
                    queued <= matched_packet_limit_ && queued <= 16u &&
                    !arm_video_engine_b_only_ && !late_blank_hold_ &&
                    !gpu.CaptureEnable && !(capture & (1u << 31));
                const bool allowed = golden_title ? capture_camera : menu_capture ||
                    (unova_backdrop_enabled_ && unova_room_capture()) || prologue_camera ||
                    !repeat_geometry && (kart_due || spirit_due || outdoor_fresh || center_retry || blend_due || model_due || field_due || map_due || dawn_due || late_view || fresh_scene || (matched_recovery_skip_enabled_ ?
                        matched_recovery_pacer_.can_draw(near_head) : near_head));
                if (kart_pair && allowed) last_kart_capture_[bank] = display_frame;
                if (spirit_pair && allowed) last_spirit_capture_[bank] = display_frame;
                if (allowed && field_capture) last_field_capture_[bank] = display_frame;
                if (cabin_views_) {
                    if (!field_capture) last_upper_polygons_ = 0;
                    else if (allowed && bank == 1u) last_upper_polygons_ = g3d.RenderNumPolygons;
                }
                if (pacing_trace_enabled_) {
                    using M = nds4mister::crash::PacingMetric;
                    const bool old = std::uint32_t(latest - replay_packet_frame_) > 1u;
                    pacing_counter(allowed ? M::Admitted : near_head ? M::RecoverySkips : old ?
                        (queued > matched_packet_limit_ ? M::AgeAndPackets : M::AgeOnly) : M::PacketsOnly)
                        .fetch_add(1, std::memory_order_relaxed);
                }
                if (!allowed) {
                    // MATCH1 kept drawing every other historical frame while
                    // replay fell seconds behind. Omit only the derived picture,
                    // including the first one if it is already obsolete. All
                    // records, VBlank geometry and row-zero sprite state still
                    // replay below. Decide only at line zero: never mix halves of
                    // pictures or discard authoritative geometry to catch up.
                    arm_video_render_this_frame_ = false;
                    if (!near_head)
                        frame_drop_replay_budget_.fetch_add(1, std::memory_order_relaxed);
                }
            }
            trace(TimelineLane::Replay, TimelineKind::LcdAdmission,
                timeline_replay_sequence_, display_frame,
                arm_video_render_this_frame_ ? 1u : 0u, replay_queue_count());
            if (pacing_trace_enabled_ && arm_video_render_this_frame_)
                pacing_draw_started_ = std::chrono::steady_clock::now();
            if (arm_video_render_this_frame_)
                arm_video_skipped_frames_ = 0;
            else {
                ++arm_video_skipped_frames_;
                replay_render_skips_.fetch_add(1, std::memory_order_relaxed);
            }
            arm_video_phase_started_ = true;
            if (arm_video_render_this_frame_ &&
                arm_video_render_shadow_) {
                int destination_index = 0;
                if (asynchronous_plane_publication_) {
                    std::lock_guard<std::mutex> lock(publication_mutex_);
                    destination_index = reserve_publication_buffer_locked();
                    if (destination_index < 0)
                        return fail(
                            FaultBadFrame,
                            "no safe private full-video buffer is available");
                    publication_filling_index_ = destination_index;
                } else {
                    publication_filling_index_ = destination_index;
                }
                if (direct_full_video_output_ &&
                    !nds_->GPU.GetRenderer().SetExternalFramebuffers(
                        arm_video_frames_[destination_index][0].data(),
                        arm_video_frames_[destination_index][1].data(),
                        opaque_3d_seed_ && !golden_sun_display_ ? destination_index : -1))
                    return fail(FaultBadFrame, "renderer rejected private output planes");
                if (bg_palette_) {
                    auto& ids = bottom_ids_[destination_index];
                    ids.fill(0);
                    if (direct_full_video_output_ && !golden_sun_display_ && !gx_capture_)
                        if (auto* soft = dynamic_cast<melonDS::SoftRenderer*>(&nds_->GPU.GetRenderer()))
                            soft->TrackBottomRows(&ids);
                }
            }
        }

        const auto vblank = line >= 192 && line < 262 ? 1u : 0u;
        if (matched_display_test_ && full_video_stats_enabled_ && line == 215)
            nds_->GPU.GetRenderer().Record3DPalettePhase215();
        if (line == 192)
            slot_fades_.publish(nds_->GPU.GPU2D_A, nds_->GPU.GPU2D_B, nds_->GPU.GPU3D);
        if (line == 192)
            trace(TimelineLane::Replay, TimelineKind::VBlankBegin,
                timeline_replay_sequence_, display_frame);
        if (line == 192 && !arm_video_engine_b_only_)
            nds_->GPU.GPU3D.Run();
        // A skipped frame still performs the architectural VBlank below.
        // That is the first point that can replace RenderPolygonRAM and make
        // the just-finished input bank writable again. Keep CPU0 rasterizing
        // in parallel through the preceding 192 lines, then fence at this
        // exact lifetime boundary rather than blocking replay at line 0.
        if (arm_video_render_shadow_ && line == 192 &&
            !arm_video_render_this_frame_ &&
            arm_video_render_in_flight_) {
            auto fence_started = std::chrono::steady_clock::time_point {};
            if (pipeline_profile_enabled_)
                fence_started = std::chrono::steady_clock::now();
            nds_->GPU.GetRenderer().Finish3DRendering();
            if (pipeline_profile_enabled_)
                record_plain_profile_sample(
                    arm_video_fences_, arm_video_fence_total_ns_,
                    arm_video_fence_max_ns_, fence_started);
            arm_video_render_in_flight_ = false;
            arm_video_renderer_started_ = false;
        }
        const auto start_kind = line == 0 ? 2u : 0u;
        const bool renderer_resync =
            line == 0 && arm_video_render_this_frame_ &&
            !arm_video_renderer_started_;
        // Matched output starts exactly one fresh 3D render per admitted
        // display frame. Restart3DRendering only re-arms old renderer state;
        // after skipped frames it does not refresh textures/FrameIdentical.
        // Suppress the speculative line-215 render and start from the latest
        // latched VBlank state at line zero, before composing either screen.
        if (matched_display_test_ && renderer_resync) {
            // The adjacent VBlank hint can become true after a change on a
            // skipped frame. Also require the latched-state revision captured
            // at our last actual start. Texture/palette coherence and canceled
            // raster recovery still run inside Start3DRendering and can veto.
            auto& gpu3d = nds_->GPU.GPU3D;
            const bool consecutive = arm_video_frame_ready_ &&
                std::uint32_t(display_frame - arm_video_frame_) == 1u;
            const bool retained_state = matched_3d_revision_valid_ &&
                matched_3d_revision_ == gpu3d.RenderStateRevision;
            matched_3d_trace_flags_ =
                (gpu3d.RenderFrameIdentical ? 1u : 0u) |
                (consecutive ? 2u : 0u) | (matched_reuse_3d_ ? 4u : 0u) |
                (retained_state ? 16u : 0u);
            if (!matched_reuse_3d_ || !retained_state)
                gpu3d.RenderFrameIdentical = false;
            matched_3d_revision_ = gpu3d.RenderStateRevision;
            matched_3d_revision_valid_ = true;
            // The latched list is immutable up to the existing line-192 fence.
            gpu3d.PrepareModelOutput();
            nds_->GPU.GPU3D.AbortFrame = false;
            nds_->GPU.GetRenderer().Start3DRendering();
        }
        // Prime next frame's row-zero OBJ at its architectural phase even
        // when this frame's visible output was skipped. Re-priming at line
        // zero would incorrectly observe later OAM/register/palette writes.
        const bool render_phase = arm_video_render_this_frame_ ||
            (matched_display_test_ && line == 262);
        const bool phase_2d_only = arm_video_engine_b_only_ ||
            (matched_display_test_ && line == 215);
        auto phase_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            phase_started = std::chrono::steady_clock::now();
        if (golden_sun_display_ && line == 192) latch_golden_sun_camera();
        const bool finish_capture = line == 192 && radiant_finishing_capture_ != 0;
        const auto next_capture = finish_capture ? nds_->GPU.CaptureCnt : 0u;
        if (finish_capture) nds_->GPU.CaptureCnt = radiant_finishing_capture_;
        if (!nds_->GPU.ApplyExternalRendererPhase(
                start_kind, line, line, vblank, vblank,
                display_frame, render_phase,
                renderer_resync && !matched_display_test_, phase_2d_only))
            return fail(FaultBadFrame, "melonDS rejected LCD start phase");
        // Estimate the next bank from the last complete list. Dense lists
        // occupy at least three eighths of polygon RAM. Smaller mixed lists
        // benefit from the normal lighting path with immediate projection.
        // Change policy only at an empty submission boundary. The latched
        // list always carries its own exact count of unfinished polygons.
        if (line == 192 && matched_display_test_ && !arm_video_engine_b_only_ &&
            fpga3d::unovaIndexedTextures && lighting_result_reuse_) {
            auto& g = nds_->GPU.GPU3D;
            if (!g.NumPolygons && !g.ModelTail)
                g.EnableDeferredModelOutput(g.RenderNumPolygons >= 768u);
        }
        if (finish_capture) {
            // Keep the game's latest register value, including a subsequent cancel.
            nds_->GPU.CaptureCnt = next_capture;
            radiant_finishing_capture_ = 0;
        }
        if (renderer_resync)
            arm_video_render_in_flight_ = true;
        if (line == 0 && arm_video_render_this_frame_)
            arm_video_renderer_started_ = true;
        if (line == 0 && renderer_resync && matched_display_test_ &&
            arm_video_render_shadow_ && asynchronous_arm_video_replay_ &&
            !arm_video_engine_b_only_ && !pipeline_profile_enabled_ &&
            !black_event_trace_enabled_ && !golden_sun_display_ && !late_blank_hold_ &&
            ((fpga3d::kartTextureBanks && matched_full_rate_ &&
              !matched_recovery_skip_enabled_ && nds_->GPU.ScreensEnabled &&
              nds_->GPU.CaptureEnable && PendingMapRows::kartPreview(
                nds_->GPU.CaptureCnt, nds_->GPU.VRAMMap_LCDC,
                nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU2D_B.DispCnt,
                nds_->GPU.GPU3D.RenderDispCnt, nds_->GPU.GPU3D.RenderNumPolygons,
                matched_3d_trace_flags_)) ||
             (fpga3d::spiritShadowStrips && matched_full_rate_ &&
              !matched_recovery_skip_enabled_ && nds_->GPU.ScreensEnabled &&
              nds_->GPU.CaptureEnable && PendingMapRows::trainScene(
                nds_->GPU.CaptureCnt, nds_->GPU.VRAMMap_LCDC,
                nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU2D_B.DispCnt,
                nds_->GPU.GPU3D.RenderDispCnt, nds_->GPU.GPU3D.RenderNumPolygons,
                matched_3d_trace_flags_)) ||
             PendingMapRows::blendScene(fpga3d::sequelBands,
                nds_->GPU.CaptureEnable, nds_->GPU.CaptureCnt, nds_->GPU.VRAMMap_LCDC,
                nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU3D.RenderDispCnt,
                nds_->GPU.GPU3D.RenderNumPolygons, matched_3d_trace_flags_) ||
             (!nds_->GPU.CaptureEnable && !(nds_->GPU.CaptureCnt & (1u << 31)) &&
            ((dawn_damage_probe_ && matched_full_rate_ &&
              !matched_recovery_skip_enabled_ && nds_->GPU.ScreensEnabled &&
              nds_->GPU.GPU3D.RenderNumPolygons >= 256) ||
             (mkds_b_batch_ && fpga3d::kartTextureBanks && matched_full_rate_ &&
              !matched_recovery_skip_enabled_ && nds_->GPU.ScreensEnabled &&
              PendingMapRows::kartScene(nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU2D_B.DispCnt,
                nds4mister::replay::MkdsBUpdateBatch::RaceDisplay, nds_->GPU.GPU3D.RenderDispCnt,
                nds_->GPU.GPU3D.RenderNumPolygons, matched_3d_trace_flags_)) ||
             (bg_palette_ && nds_->GPU.GPU2D_A.DispCnt == 0xc821113du &&
              nds_->GPU.GPU2D_B.DispCnt == 0x11f10u &&
              nds_->GPU.GPU3D.RenderNumPolygons >= 500 &&
              nds_->GPU.GPU3D.RenderNumPolygons <= 1024) ||
             (field_lists_.active() && PendingMapRows::centerScene(fpga3d::white2Rows,
                nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU2D_B.DispCnt,
                nds_->GPU.GPU3D.RenderDispCnt, nds_->GPU.GPU3D.RenderNumPolygons,
                matched_3d_trace_flags_)) ||
             (field_lists_.originalScheduling() && PendingMapRows::fieldScene(field_lists_.johto(),
                nds_->GPU.GPU2D_A.DispCnt, nds_->GPU.GPU3D.RenderDispCnt,
                nds_->GPU.GPU3D.RenderNumPolygons, matched_3d_trace_flags_, field_retry_queue)))))) {
            map_rows_.modelCapture = nds_->GPU.CaptureEnable;
            map_rows_.frame = display_frame;
            map_rows_.count = 1;
            return true;
        }
        return finish_video_row(line, display_frame, vblank, render_phase,
                                phase_2d_only, phase_started);
    }

    // Keep the standings buttons visible through the current picture once
    // BG0 is enabled. The game briefly clears BG0 while refreshing the menu.
    // Release at blank, a missed row or any other Engine B layout.
    struct KartResultsLayer {
        unsigned previous=~0u;
        bool visible=false;
        bool hold(unsigned line, unsigned display) {
            if (line==0 || line>=192 || line!=previous+1u) visible=false;
            previous=line;
            if (display==0x40011f00u && line<192) visible=true;
            else if (display!=0x40011e00u) visible=false;
            return visible && display==0x40011e00u;
        }
    } kart_results_layer_;

    bool finish_video_row(std::uint32_t line, std::uint32_t display_frame,
                          unsigned vblank, bool render_phase, bool phase_2d_only,
                          std::chrono::steady_clock::time_point phase_started)
    {
        if (golden_sun_display_ && arm_video_render_this_frame_ && line < 192)
            apply_golden_sun_hud_line(line);
        auto& main = nds_->GPU.GPU2D_A;
        const bool camera_caption = golden_sun_display_ && arm_video_render_this_frame_ &&
            line < PlaneHeight && golden_sun_render_camera_ >= 0 &&
            golden_sun_prologue_active(display_frame) && golden_sun_capture_mode();
        // HBlank derives LayerEnable from DISPCNT immediately before drawing.
        // Feed BG1 to the lower camera's capture through that same latch.
        const auto display = main.DispCnt;
        if (camera_caption)
            main.DispCnt = (display & ~(1u << 9)) | (unsigned(golden_sun_render_camera_) << 9);
        auto& touch = nds_->GPU.GPU2D_B;
        const auto touch_display = touch.DispCnt;
        const bool hold_results = mkds_b_batch_ && kart_results_layer_.hold(line,touch_display);
        if (hold_results) touch.DispCnt |= 1u << 8;
        const bool hblank_ok = nds_->GPU.ApplyExternalRendererPhase(
            1, line, line, vblank | 2u, vblank | 2u, display_frame, render_phase, false, phase_2d_only);
        if (hold_results) touch.DispCnt = touch_display;
        if (camera_caption) main.DispCnt = display;
        if (!hblank_ok)
            return fail(FaultBadFrame, "melonDS rejected LCD HBlank phase");
        if (line == 192)
            trace(TimelineLane::Replay, TimelineKind::VBlankEnd,
                timeline_replay_sequence_, display_frame);
        if (pipeline_profile_enabled_ && arm_video_render_this_frame_ &&
            line < PlaneHeight) {
            bool reused_a = false;
            bool reused_b = false;
            if (!nds_->GPU.GetRenderer().GetExternalLineCacheResult(
                    reused_a, reused_b))
                return fail(
                    FaultBadFrame,
                    "melonDS returned no ARM-video cache result");
            ++arm_video_cache_lines_;
            arm_video_cache_hits_a_ += reused_a ? 1u : 0u;
            arm_video_cache_hits_b_ += reused_b ? 1u : 0u;
            arm_video_cache_double_hits_ += reused_a && reused_b ? 1u : 0u;
        }
        if (pipeline_profile_enabled_) {
            if (arm_video_render_this_frame_)
                record_plain_profile_sample(
                    arm_video_render_phases_,
                    arm_video_render_phase_total_ns_,
                    arm_video_render_phase_max_ns_, phase_started);
            else
                record_plain_profile_sample(
                    arm_video_skip_phases_, arm_video_skip_phase_total_ns_,
                    arm_video_skip_phase_max_ns_, phase_started);
        }
        if (arm_video_render_shadow_ && arm_video_render_this_frame_ &&
            line == 192) {
            arm_video_render_in_flight_ = false;
            if (matched_display_test_) arm_video_renderer_started_ = false;
        }
        else if (arm_video_render_shadow_ && arm_video_render_this_frame_ &&
                 line == 215 && !matched_display_test_)
            arm_video_render_in_flight_ = true;

        if (!arm_video_render_this_frame_) return true;

        // Phase replay above includes architectural affine/mosaic updates and
        // capture writes. Off skips only the derived B image, including its
        // scanline/latest-frame copies and mutex, not those guest effects.
        if (arm_video_engine_b_only_ && !engine_b_pixels_enabled_) return true;

        if (line < PlaneHeight) {
            auto scanline_started = std::chrono::steady_clock::time_point {};
            if (pipeline_profile_enabled_)
                scanline_started = std::chrono::steady_clock::now();
            std::uint32_t* top = nullptr;
            std::uint32_t* bottom = nullptr;
            if (!nds_->GPU.GetRenderer().GetRenderedScanlines(
                    line, &top, &bottom) || !top || !bottom)
                return fail(
                    FaultBadFrame,
                    "melonDS returned no full-video scanline");
            if (arm_video_engine_b_only_) {
                const bool physical_screen = nds_->GPU.ScreenSwap;
                const auto* engine_b = physical_screen ? bottom : top;
                std::memcpy(
                    engine_b_render_frame_->data() + line * PlaneWidth,
                    engine_b, PlaneWidth * sizeof(std::uint32_t));
                engine_b_copied_bytes_ += PlaneWidth * sizeof(std::uint32_t);
                if (line == PlaneHeight - 1) {
                    std::lock_guard<std::mutex> lock(engine_b_mutex_);
                    engine_b_render_frame_.swap(engine_b_latest_frame_);
                    engine_b_latest_frame_number_ = display_frame;
                    engine_b_latest_screen_ = physical_screen;
                    engine_b_latest_ready_ = true;
                }
                return true;
            }
            const auto destination_index = publication_filling_index_;
            if (destination_index < 0 ||
                destination_index >=
                    static_cast<int>(ArmVideoBufferCount))
                return fail(
                    FaultBadFrame,
                    "ARM full-video frame has no local destination");
            if (!direct_full_video_output_) {
                std::memcpy(
                    arm_video_frames_[destination_index][0].data() + line * PlaneWidth,
                    top, PlaneWidth * sizeof(std::uint32_t));
                std::memcpy(
                    arm_video_frames_[destination_index][1].data() + line * PlaneWidth,
                    bottom, PlaneWidth * sizeof(std::uint32_t));
            }
            // The bounded event trace can run without stage profiling, so
            // the rare upload expiry is observed at normal gameplay speed.
            if (black_event_trace_enabled_ && line == 96)
                trace_near_black_source(display_frame, line, top, bottom);
            if (pipeline_profile_enabled_) {
                // Diagnostic-only source observation. It happens after the
                // exact phase that composed this row and before the
                // framebuffer leaves ARM memory. Keep it within the existing
                // profiling gate, so the production per-line path retains
                // precisely its previous branch structure.
                if (full_video_stats_enabled_) {
                    arm_video_render_xpos_[destination_index][line] =
                        nds_->GPU.GPU3D.GetRenderXPos();
                    arm_video_screen_swap_[destination_index] =
                        nds_->GPU.ScreenSwap;
                    if (line == 96 && (display_frame & 127u) == 0)
                        dump_source_registers(display_frame, line);
                }
                record_plain_profile_sample(
                    arm_video_scanlines_, arm_video_scanline_total_ns_,
                    arm_video_scanline_max_ns_, scanline_started);
            }
            if (line == PlaneHeight - 1) {
#ifdef NDS4MISTER_FMV_DIAGNOSTIC
                // Private diagnostic: observe owned CPU memory before publication.
                // Bounded RAM only during playback; flush after workers stop.
                if (fmv_trace_enabled_ && fmv_rows_.size() < 9000) {
                    std::array<std::uint64_t, 16> row {};
                    row[0] = nds4mister::crash::CausalTimeline::now_us();
                    row[1] = display_frame;
                    row[2] = nds_->GPU.GPU2D_A.DispCnt;
                    row[3] = nds_->GPU.GPU2D_B.DispCnt;
                    row[4] = nds_->GPU.ScreenSwap;
                    for (unsigned screen = 0; screen < 2; ++screen) {
                        std::uint32_t hash = 2166136261u;
                        const auto* pixels = arm_video_frames_[destination_index][screen].data();
                        for (unsigned y = 8; y < 192; y += 16)
                            for (unsigned x = 8; x < 256; x += 16)
                                hash = (hash ^ pixels[y * 256 + x]) * 16777619u;
                        row[5 + screen] = hash;
                    }
                    for (unsigned bank = 0; bank < 9; ++bank) {
                        std::uint32_t hash = 2166136261u;
                        // First 16 KiB is valid in every physical bank.
                        for (unsigned offset = 0; offset < 16384; offset += 64) {
                            std::uint32_t word;
                            std::memcpy(&word, nds_->GPU.VRAM[bank] + offset, sizeof(word));
                            hash = (hash ^ word) * 16777619u;
                        }
                        row[7 + bank] = hash;
                    }
                    fmv_rows_.push_back(row);
                }
#endif
                if (unova_backdrop_enabled_ && nds_->GPU.CaptureEnable && unova_room_capture())
                    remember_unova_backdrop();
                if (golden_sun_display_)
                    restore_golden_sun_screens(display_frame, arm_video_frames_[destination_index]);
                // Detach before the publication owner can see this slot. A
                // skipped/partial next frame must never overwrite queued data.
                nds_->GPU.GetRenderer().SetExternalFramebuffers(nullptr, nullptr,
                    direct_full_video_output_ && opaque_3d_seed_ && !golden_sun_display_ ? destination_index : -1);
                if (gx_capture_) gx_capture_->picture(display_frame,
                    arm_video_frames_[destination_index][0].data(),
                    arm_video_frames_[destination_index][1].data());
                if (perf_replay_observer_) perf_replay_observer_(perf_replay_context_, display_frame,
                    arm_video_frames_[destination_index][0].data(),
                    arm_video_frames_[destination_index][1].data(),
                    nds_->GPU.GetRenderer().GetExternalRendererStageProfile(),
                    nds_->GPU.GPU3D.RenderNumPolygons);
                if (slot_fades_.hide_pair()) {
                    // Both planes are detached. Release our private producer
                    // buffer without changing the last scanout or its fences.
                    if (asynchronous_plane_publication_) {
                        std::lock_guard<std::mutex> lock(publication_mutex_);
                        publication_filling_index_ = -1;
                    } else publication_filling_index_ = -1;
                    return true;
                }
                arm_video_frame_ = display_frame;
                arm_video_frame_ready_ = true;
                arm_video_completed_index_ = destination_index;
                ++frames_rendered_;
                trace(TimelineLane::Replay, TimelineKind::PictureReady,
                    timeline_replay_sequence_, display_frame,
                    matched_3d_trace_flags_ |
                        (nds_->GPU.GetRenderer().Is3DFrameIdentical() ? 8u : 0u),
                    nds_->GPU.GPU3D.RenderNumPolygons);
                if (pacing_trace_enabled_)
                    pacing_span(nds4mister::crash::PacingMetric::Draws,
                        nds4mister::crash::PacingMetric::DrawUs,
                        nds4mister::crash::PacingMetric::DrawMaxUs, pacing_draw_started_);
                if (asynchronous_plane_publication_) {
                    {
                        std::lock_guard<std::mutex> lock(publication_mutex_);
                        publication_frame_numbers_[destination_index] =
                            display_frame;
                        if (pacing_trace_enabled_)
                            pacing_ready_at_[destination_index] = std::chrono::steady_clock::now();
                        publication_filling_index_ = -1;
                        if (!enqueue_publication_buffer_locked(
                                destination_index))
                            return fail(
                                FaultBadFrame,
                                "completed full-video buffer could not be queued");
                    }
                    publication_cv_.notify_one();
                    return true;
                }
                const auto disposition = frame_disposition();
                if (disposition == FrameDisposition::Fault) return false;
                if (disposition == FrameDisposition::Render) {
                    if (!full_frame_publisher_.publish(
                            session_, display_frame,
                            arm_video_frames_[destination_index][0].data(),
                            arm_video_frames_[destination_index][1].data(),
                            true))
                        return fail(
                            FaultBadFrame,
                            "full ARM framebuffer publication failed");
                    frame_activity_.published(session_,
                        arm_video_frames_[destination_index][0].data(),
                        arm_video_frames_[destination_index][1].data());
                    frames_published_.fetch_add(
                        1, std::memory_order_relaxed);
                }
            }
        }
        return true;
    }

    bool apply(const frame_packet::Record& record)
    {
#if NDS4MISTER_LOGIC_MARKERS
        // Diagnostic records must not flush geometry/VRAM, advance an
        // architectural clock or become renderer register writes.
        if (frame_packet::record_kind(record) == frame_packet::RecordKind::PerfLogicMarker) {
            if (packet_saw_swap_ || !logic_capture_ ||
                !logic_capture_->consume({record.metadata, record.address_or_aux, record.data}))
                return fail(FaultBadEvent, "invalid or unconfigured diagnostic logic marker");
            return true;
        }
#endif
        if (packet_timestamp_ >
            (std::numeric_limits<std::uint64_t>::max() >>
             nds_->ARM9ClockShift))
            return fail(FaultBadEvent, "record timestamp overflow");
        const auto timestamp = packet_timestamp_;
        const auto kind = frame_packet::record_kind(record);
        if (mkds_b_batch_ && (kind == frame_packet::RecordKind::VramMap ||
                (kind == frame_packet::RecordKind::GxRegister && record.address_or_aux == 0x04000304u)) &&
            !mkds_b_batch_->flush([this](const auto& r) { return apply_arm_video_write(r, true); }))
            return false;
        const bool scanline_ordered_write =
            kind == frame_packet::RecordKind::GxRegister ||
            kind == frame_packet::RecordKind::VramWrite ||
            kind == frame_packet::RecordKind::VramWritePair ||
            kind == frame_packet::RecordKind::VramMap ||
            kind == frame_packet::RecordKind::Gpu2DRegister ||
            kind == frame_packet::RecordKind::PaletteWrite ||
            kind == frame_packet::RecordKind::OamWrite;
        if (scanline_ordered_write &&
            !advance_engine_b_before_write(record))
            return false;
        if (kind != frame_packet::RecordKind::GxCommand &&
            kind != frame_packet::RecordKind::GxPacked)
            flush_pending_geometry();
        if (kind != frame_packet::RecordKind::VramWrite &&
            kind != frame_packet::RecordKind::VramWritePair)
            flush_external_vram_revisions();
        switch (kind) {
#if NDS4MISTER_LOGIC_MARKERS
        case frame_packet::RecordKind::PerfLogicMarker:
            return fail(FaultBadEvent, "logic marker reached architectural replay");
#endif
        case frame_packet::RecordKind::GxCommand: {
            // These are already normalized direct command-port writes. Match
            // Replay3D's proven fallback exactly: enqueue directly into
            // GPU3D, then advance once. The
            // generic ARM9Write path ran geometry once before this write and
            // advance_packet_geometry() ran it again afterwards. After the
            // first command, that pre-write Run was always at the timestamp
            // already consumed by the preceding post-write Run, so it could
            // do no work; it also paid the full ARM9 address decoder for the
            // 73.6% record kind dominating the measured board stream. Run
            // the FIFO once per bounded command batch; every non-command and
            // packet boundary flushes it first, preserving global order. The
            // batch owns no emulated CPU, so commit its final synthetic clock
            // once at Run() instead of rewriting four clock words per input.
            if (!enqueue_replay_geometry_record(record)) return false;
            return advance_packet_geometry();
        }
        case frame_packet::RecordKind::GxPacked:
            if (!valid_packed_gx_record(record))
                return fail(FaultBadEvent, "invalid packed GX record");
            for (std::size_t index = 0; index < 3; ++index) {
                if (!enqueue_replay_geometry_command(
                        frame_packet::packed_gx_tag(record, index),
                        frame_packet::packed_gx_data(record, index)) ||
                    !advance_packet_geometry())
                    return false;
            }
            return true;
        case frame_packet::RecordKind::GxReadbackFence:
            if (!frame_packet::valid_readback_fence(record) || packet_saw_swap_)
                return fail(FaultBadEvent, "invalid ordered GX readback fence");
            return publish_gx_readback(session_, record.address_or_aux);
        case frame_packet::RecordKind::GxRegister: {
            // The map rewrites the same DISP3DCNT during active scanout.
            // Check every write, even consecutive records of the same kind.
            // The normal I/O path below still applies the write in order.
            if (map_rows_.count &&
                !(mkds_b_batch_ && fpga3d::kartTextureBanks && !map_rows_.modelCapture &&
                  PendingMapRows::kartLatchedWrite(record.address_or_aux, record.data,
                      static_cast<unsigned>(packet_width(record)), nds_->GPU.GPU3D.DispCnt)) &&
                !(field_lists_.originalScheduling() && !field_lists_.johto() &&
                  PendingMapRows::sameUnovaControl(record.address_or_aux, record.data,
                    static_cast<unsigned>(packet_width(record)), nds_->GPU.GPU3D.DispCnt)) &&
                !PendingMapRows::sameControl(record.address_or_aux, record.data,
                    static_cast<unsigned>(packet_width(record)), nds_->GPU.GPU3D.DispCnt) &&
                !draw_pending_map_rows(34,record.address_or_aux)) return false;
            if (packet_saw_swap_)
                return fail(
                    FaultBadEvent,
                    "record followed SWAP_BUFFERS in one frame packet");
            if (!valid_packet_write(record) || packet_is_arm7(record))
                return fail(FaultBadEvent, "invalid GX register record");
            const auto event = packet_write_event(
                record, EventType::Arm9GpuIoWrite, timestamp);
            const auto access = decode_io_access(event);
            if (!access ||
                !gpu_register_range(access->address, access->bytes))
                return fail(FaultBadEvent, "unsupported GX register access");
            return apply_gpu_io(event);
        }
        case frame_packet::RecordKind::VramWrite: {
            if (packet_saw_swap_)
                return fail(
                    FaultBadEvent,
                    "record followed SWAP_BUFFERS in one frame packet");
            if (!valid_packet_write(record))
                return fail(FaultBadEvent, "invalid VRAM write record");
            const bool arm7 = packet_is_arm7(record);
            if (!arm7) observe_golden_sun_marker(record);
            const auto event = packet_write_event(
                record,
                arm7 ? EventType::Arm7VramWrite
                     : EventType::Arm9VramWrite,
                timestamp);
            return apply_vram(event, arm7);
        }
        case frame_packet::RecordKind::VramWritePair: {
            // Two consecutive full ARM9 words folded by the FPGA packer;
            // apply them exactly as the two VramWrites they replace.
            if (packet_saw_swap_)
                return fail(
                    FaultBadEvent,
                    "record followed SWAP_BUFFERS in one frame packet");
            for (std::size_t index = 0; index < 2; ++index) {
                const auto word = frame_packet::unpack_vram_pair(record, index);
                if (!valid_packet_write(word) || packet_is_arm7(word))
                    return fail(FaultBadEvent, "invalid VRAM pair record");
                observe_golden_sun_marker(word);
                if (!apply_vram(packet_write_event(
                        word, EventType::Arm9VramWrite, timestamp), false))
                    return false;
            }
            return true;
        }
        case frame_packet::RecordKind::VramMap: {
            if (packet_saw_swap_)
                return fail(
                    FaultBadEvent,
                    "record followed SWAP_BUFFERS in one frame packet");
            if (!valid_packet_write(record) || packet_is_arm7(record) ||
                record.address_or_aux < 0x04000240u ||
                record.address_or_aux > 0x04000249u)
                return fail(FaultBadEvent, "invalid VRAM map record");
            const auto event = packet_write_event(
                record, EventType::Arm9GpuIoWrite, timestamp);
            const auto access = decode_io_access(event);
            if (!access || !address_in_range(
                    access->address, access->bytes,
                    0x04000240u, 0x04000249u))
                return fail(FaultBadEvent, "invalid VRAM map access");
            return apply_gpu_io(event);
        }
        case frame_packet::RecordKind::Gpu2DRegister:
        case frame_packet::RecordKind::PaletteWrite:
        case frame_packet::RecordKind::OamWrite:
        case frame_packet::RecordKind::HBlank:
            if (packet_saw_swap_)
                return fail(
                    FaultBadEvent,
                    "ARM video shadow record followed SWAP_BUFFERS");
            return apply_arm_video_write(record);
        }
        return fail(FaultBadEvent, "unknown frame-packet record kind");
    }

    bool publish_gx_readback(std::uint32_t packet_session,
                             std::uint32_t request_id)
    {
        if (packet_session != session_ || !shared_session_current(true))
            return fail(FaultBadSession, "stale GX readback fence session");
        auto reply_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_) {
            reply_started = std::chrono::steady_clock::now();
            if (active_readback_received_ !=
                std::chrono::steady_clock::time_point {}) {
                const auto queued_ns = static_cast<std::uint64_t>(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(
                        reply_started - active_readback_received_).count());
                ++readback_queue_samples_;
                readback_queue_total_ns_ += queued_ns;
                readback_queue_max_ns_ = std::max(readback_queue_max_ns_, queued_ns);
                constexpr std::array<std::uint64_t, 7> limits {
                    100000, 500000, 1000000, 4000000,
                    16000000, 50000000, 100000000
                };
                const auto bucket = std::upper_bound(
                    limits.begin(), limits.end(), queued_ns) - limits.begin();
                ++readback_queue_histogram_[bucket];
            }
        }
        // A SWAP can hold already accepted commands until the LCD's VBlank.
        // Run() records the intervening timestamp while it is blocked, so a
        // later query must supply execution time of its own. Otherwise a
        // read-only burst after VBlank can keep returning the pre-SWAP matrix
        // indefinitely, until an unrelated future GX write advances time.
        // This adds no command and never forces VBlank or a renderer join.
        const auto extra = active_kart_credit_;
        active_kart_credit_ = 0;
        if (!advance_packet_geometry(extra)) return false;
        flush_pending_geometry();
        // Preserve incomplete commands and snapshots taken before VBlank;
        // their busy status prevents the FPGA from reusing this generation.
        const auto snapshot = gx_readback::capture(session_, request_id,
            [this](std::uint32_t address) {
                return nds_->GPU.GPU3D.Read32(address);
            });
        if (active_prefix_snapshot_) {
            const auto& expected = *active_prefix_snapshot_;
            if (expected[1] != session_ || expected[2] != request_id ||
                ((expected[gx_readback::StatusWord] ^ snapshot[gx_readback::StatusWord]) &
                 (kart_on_demand_ ? 0xffffffffu : 2u)) ||
                !std::equal(expected.begin() + gx_readback::ClipWord,
                    expected.begin() + gx_readback::CommitWord,
                    snapshot.begin() + gx_readback::ClipWord))
                return fail(FaultBadFrame, "matrix prefix disagreed with ordered renderer");
            ++matrix_prefix_verified_;
        }
        auto* words = reinterpret_cast<volatile std::uint32_t*>(
            mapping_ + gx_readback::MappingOffset);
        // Intake can already have answered a later request. Never overwrite
        // its commit with this older renderer-side verification snapshot.
        if (kart_on_demand_ && !active_prefix_published_ &&
            !kart_seed_ready_.load(std::memory_order_acquire) &&
            kart_seed_.seedKart(nds_->GPU.GPU3D)) {
            kart_seed_id_ = request_id;
            kart_seed_ready_.store(true, std::memory_order_release);
        }
        if (!active_prefix_published_ && !gx_readback::publish(snapshot,
                [this] { return shared_session_current(true); },
                [words](std::size_t index, std::uint32_t value) {
                    words[index] = value;
                }))
            return fail(FaultBadSession, "H3D1 changed during GX readback reply");
        if (pipeline_profile_enabled_) {
            record_plain_profile_sample(readback_replies_,
                readback_reply_total_ns_, readback_reply_max_ns_, reply_started);
            if (snapshot[gx_readback::StatusWord] & 0x08000001u)
                ++readback_busy_replies_;
        }
        if (!active_prefix_published_)
            trace(TimelineLane::Replay, TimelineKind::QueryOrderedReply,
                timeline_replay_sequence_, replay_packet_frame_, request_id,
                kart_on_demand_ ? (snapshot[gx_readback::StatusWord] & 0x08000001u) |
                    (std::min(0xffffu, nds4mister::replay::GxMatrixPrefix::kartQueueDepth(nds_->GPU.GPU3D)) << 1) : 0);
        // Count only a real ordered reply, never the later verification of a
        // reply already published by intake. Timing begins after packet copy,
        // so this is an ARM-side lower bound, not total guest CPU stall time.
        if (pacing_trace_enabled_ && !active_prefix_published_ &&
            active_readback_received_ != std::chrono::steady_clock::time_point {}) {
            using M = nds4mister::crash::PacingMetric;
            pacing_span(M::GxOrderedReplies, M::GxOrderedUs, M::GxOrderedMaxUs,
                active_readback_received_);
            if (snapshot[gx_readback::StatusWord] & 0x08000001u)
                pacing_counter(M::GxOrderedBusy).fetch_add(1, std::memory_order_relaxed);
        }
        return true;
    }

    bool publish_prefix_snapshot(const gx_readback::Snapshot& snapshot)
    {
        auto* words = reinterpret_cast<volatile std::uint32_t*>(
            mapping_ + gx_readback::MappingOffset);
        if (!gx_readback::publish(snapshot,
                [this] { return shared_session_current(true); },
                [words](std::size_t index, std::uint32_t value) { words[index] = value; }))
            return fail(FaultBadSession, "session changed during fast matrix reply");
        ++matrix_prefix_published_;
        return true;
    }

    bool apply_matrix_prefix(const frame_packet::Record& record, ReplayPacket& packet)
    {
        using K = frame_packet::RecordKind;
        const auto kind = frame_packet::record_kind(record);
        if (kind == K::GxCommand)
            matrix_prefix_.command(frame_packet::record_tag(record),
                static_cast<std::uint32_t>(record.data));
        else if (kind == K::GxPacked)
            for (unsigned i = 0; i < 3; ++i)
                matrix_prefix_.command(frame_packet::packed_gx_tag(record, i),
                    frame_packet::packed_gx_data(record, i));
        else if (kind == K::HBlank) {
            if (record.address_or_aux == 192) matrix_prefix_.vblank();
        } else if (kind == K::GxRegister || kind == K::Gpu2DRegister) {
            const auto event = packet_write_event(record, EventType::Arm9GpuIoWrite, 0);
            const auto access = decode_io_access(event);
            if (!access) return fail(FaultBadEvent, "invalid matrix prefix register write");
            matrix_prefix_.power(access->address, access->value, access->bytes);
            matrix_prefix_.gxstat(access->address, access->value, access->bytes);
        } else if (kind == K::GxReadbackFence && matrix_prefix_.valid()) {
            if (kart_on_demand_ && fpga3d::kartTextureBanks)
                packet.kart_fence_credit = matrix_prefix_.settleKartFence();
            else
                matrix_prefix_.settle();
            if (!matrix_prefix_.valid()) return true;
            // An extended Kart tail may still lag behind the renderer.
            // Leave both publication and verification to ordered replay
            // until every command through this fence is accounted for.
            if (paired_texcoords_ && (matrix_prefix_.status() & 0x08000001u) &&
                !(kart_on_demand_ && matrix_prefix_.kartFrozen()))
                return true;
            auto& result = packet.prefix_snapshot;
            result = {};
            result[0] = gx_readback::Magic; result[1] = session_;
            result[2] = record.address_or_aux;
            result[gx_readback::CommitWord] = result[2];
            result[gx_readback::StatusWord] = kart_on_demand_ ?
                matrix_prefix_.kartFenceStatus() : matrix_prefix_.status();
            const auto clip = matrix_prefix_.clip();
            for (unsigned i = 0; i < 16; ++i)
                result[gx_readback::ClipWord + i] = static_cast<std::uint32_t>(clip[i]);
            const auto& vector = matrix_prefix_.vector();
            for (unsigned i = 0; i < 9; ++i)
                result[gx_readback::VectorWord + i] =
                    static_cast<std::uint32_t>(vector[(i / 3) * 4 + i % 3]);
        }
        return true;
    }

    bool advance_packet_geometry(unsigned extra = 0)
    {
        // Replay3D's proven non-exact fallback advances the raw ARM9 clock by
        // 1<<16 after each normalized command. Packet time is stored in the
        // ARM7/system-clock domain, so scale that step down before applying
        // it here.
        constexpr std::uint64_t RawArm9ClockStep = 1u << 16;
        const auto normalized_clock_step =
            (RawArm9ClockStep >> nds_->ARM9ClockShift) + extra;
        const auto limit =
            std::numeric_limits<std::uint64_t>::max() >>
            nds_->ARM9ClockShift;
        if (packet_timestamp_ > limit - normalized_clock_step)
            return fail(FaultBadEvent, "geometry step timestamp overflow");
        packet_timestamp_ += normalized_clock_step;
        if (++pending_geometry_commands_ == GeometryRunBatch)
            flush_pending_geometry();
        last_timestamp_ = packet_timestamp_;
        have_timestamp_ = true;
        return true;
    }

    void flush_pending_geometry()
    {
        if (pending_geometry_commands_ == 0) return;
        auto started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            started = std::chrono::steady_clock::now();
        nds_->ARM9Timestamp = packet_timestamp_ << nds_->ARM9ClockShift;
        nds_->ARM7Timestamp = packet_timestamp_;
        nds_->ARM9Target = nds_->ARM9Timestamp;
        nds_->ARM7Target = packet_timestamp_;
        nds_->GPU.GPU3D.Run();
        pending_geometry_commands_ = 0;
        if (pipeline_profile_enabled_)
            record_plain_profile_sample(
                geometry_flushes_, geometry_flush_total_ns_,
                geometry_flush_max_ns_, started);
    }

    enum class FrameDisposition {
        Render,
        Drop,
        Fault,
    };

    FrameDisposition frame_disposition()
    {
        if (!shared_session_current(true)) {
            fail(FaultBadSession, "session changed before frame boundary");
            return FrameDisposition::Fault;
        }

        std::uint32_t published = 0;
        std::uint32_t acknowledged = 0;
        for (unsigned attempt = 0; attempt < 3; ++attempt) {
            if (asynchronous_plane_publication_ &&
                frame_publication_fence_active_.load(
                    std::memory_order_acquire)) {
                // The renderer and its two private output buffers do not
                // touch the shared descriptor or DDR plane. Keep preparing
                // the next frame while the publisher commits the previous
                // one; the publication worker will wait for bank ownership.
                frame_render_local_fence_overlap_.fetch_add(
                    1, std::memory_order_relaxed);
                frame_render_admissions_.fetch_add(
                    1, std::memory_order_relaxed);
                return FrameDisposition::Render;
            }
            if (!nds4mister::h3d::load_counter(
                    &header_.frame_publish_sequence,
                    &header_.frame_publish_sequence_reserved, published) ||
                !nds4mister::h3d::load_counter(
                    &header_.frame_ack_sequence,
                    &header_.frame_ack_sequence_reserved, acknowledged)) {
                fail(FaultBadFrame, "invalid reserved frame fence word");
                return FrameDisposition::Fault;
            }
            if (asynchronous_plane_publication_ &&
                frame_publication_fence_active_.load(
                    std::memory_order_acquire)) {
                frame_render_local_fence_overlap_.fetch_add(
                    1, std::memory_order_relaxed);
                frame_render_admissions_.fetch_add(
                    1, std::memory_order_relaxed);
                return FrameDisposition::Render;
            }
            if ((published & 1u) == 0) break;
            // The publisher may have completed between the counter read and
            // the second flag snapshot. Re-read the now-stable even fence;
            // a persistent odd value without an active local publisher is a
            // real ABI fault and still fails closed below.
        }
        if (published & 1u) {
            fail(FaultBadFrame, "odd frame publication sequence observed");
            return FrameDisposition::Fault;
        }
        if ((acknowledged & 1u) != 0 || acknowledged > published) {
            fail(FaultBadFrame, "invalid frame acknowledgement sequence");
            return FrameDisposition::Fault;
        }

        const auto frame_gap = published - acknowledged;
        if (frame_gap == 0) {
            frame_render_admissions_.fetch_add(1, std::memory_order_relaxed);
            return FrameDisposition::Render;
        }
        if (frame_gap == 2) {
            if (asynchronous_plane_publication_) {
                // One displayed plane may remain owned by the FPGA while the
                // ARM rasterizer fills a private successor. A later private
                // result can replace an older queued result, but neither can
                // overwrite the immutable shared bank before ACK.
                frame_render_shared_fence_overlap_.fetch_add(
                    1, std::memory_order_relaxed);
                frame_render_admissions_.fetch_add(
                    1, std::memory_order_relaxed);
                return FrameDisposition::Render;
            }
            frame_drop_shared_fence_.fetch_add(
                1, std::memory_order_relaxed);
            return FrameDisposition::Drop;
        }
        fail(FaultBadFrame, "invalid outstanding frame count");
        return FrameDisposition::Fault;
    }

    bool advance_frame_boundary(std::uint32_t frame)
    {
        nds_->NumFrames = frame;
        // Packet mode carries architectural order rather than raw bus time.
        // Advance once beyond the last record so melonDS drains the normalized
        // GX command FIFO before the frame's VBlank/render boundary. A
        // FRAME_END without SWAP_BUFFERS is a real VBlank boundary: melonDS
        // retains the prior 3D buffer while the packet transport still makes
        // forward progress through 2D-only or register-only frames.
        constexpr std::uint64_t RawArm9ClockStep = 1u << 16;
        const auto normalized_clock_step =
            RawArm9ClockStep >> nds_->ARM9ClockShift;
        const auto limit =
            std::numeric_limits<std::uint64_t>::max() >>
            nds_->ARM9ClockShift;
        if (packet_timestamp_ > limit - normalized_clock_step)
            return fail(FaultBadFrame, "frame boundary timestamp overflow");
        packet_timestamp_ += normalized_clock_step;
        nds_->ARM9Timestamp = packet_timestamp_ << nds_->ARM9ClockShift;
        nds_->ARM7Timestamp = packet_timestamp_;
        nds_->ARM9Target = nds_->ARM9Timestamp;
        nds_->ARM7Target = packet_timestamp_;
        nds_->GPU.GPU3D.Run();
        if (golden_sun_display_) latch_golden_sun_camera();
        nds_->GPU.GPU3D.VBlank();
        return true;
    }

    bool start_arm_render(
        std::uint32_t frame, std::uint32_t packet_sequence)
    {
        // Derived work must never retain or reread an H3B slot. The terminal
        // acknowledgement above clears packet_pending_ only after the shared
        // ownership store and its device barrier have completed.
        if (asynchronous_arm_video_replay_) {
            std::uint32_t acknowledged = 0;
            if (!nds4mister::h3d::load_counter(
                    &header_.consumer_sequence,
                    &header_.consumer_sequence_reserved, acknowledged) ||
                acknowledged < packet_sequence)
                return fail(
                    FaultBadFrame,
                    "queued rendering began before terminal packet acknowledgement");
        } else if (packet_pending_) {
            return fail(
                FaultBadFrame,
                "derived rendering began before terminal packet acknowledgement");
        }
        arm_render_visibility_generation_ =
            catchup_visibility_taint_.capture_for_render();
        arm_render_expected_alpha_ = catchup_visibility_taint_.expected_alpha(
            arm_render_visibility_generation_,
            nds_->GPU.GPU3D.RenderNumPolygons != 0 ||
                ((nds_->GPU.GPU3D.RenderClearAttr1 >> 16) & 0x1fu) != 0);
        arm_render_sequence_ = packet_sequence;
        arm_render_polygon_count_ = nds_->GPU.GPU3D.RenderNumPolygons;
        if (asynchronous_plane_publication_) {
            if (arm_render_pending_)
                return fail(FaultBadFrame, "ARM renderer already has a frame pending");
            nds_->GPU.GetRenderer().Start3DRendering();
            arm_render_frame_ = frame;
            arm_render_pending_ = true;
            return true;
        }

        auto& renderer = nds_->GPU.GetRenderer();
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        return copy_rendered_frame(frame, renderer);
    }

    bool finish_arm_render()
    {
        if (!arm_render_pending_) return true;
        auto& renderer = nds_->GPU.GetRenderer();
        auto wait_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            wait_started = std::chrono::steady_clock::now();
        renderer.Finish3DRendering();
        if (pipeline_profile_enabled_)
            record_profile_sample(
                arm_render_finishes_, arm_render_finish_total_ns_,
                arm_render_finish_max_ns_, wait_started);
        const auto frame = arm_render_frame_;
        const bool canceled = renderer.Was3DRenderingCanceled();
        arm_render_pending_ = false;
        if (canceled) {
            arm_render_cancel_cooldown_ = true;
            arm_render_cancellations_.fetch_add(
                1, std::memory_order_relaxed);
            return true;
        }
        arm_render_cancel_cooldown_ = false;
        return copy_rendered_frame(frame, renderer);
    }

    bool publication_index_queued_locked(int index) const
    {
        for (std::size_t offset = 0; offset < publication_queue_count_;
             ++offset) {
            const auto queue_index =
                (publication_queue_read_index_ + offset) %
                PublicationBufferCount;
            if (publication_queue_[queue_index] == index) return true;
        }
        return false;
    }

    std::size_t publication_buffer_count() const
    {
        return arm_video_render_shadow_ ?
            ArmVideoBufferCount : PublicationBufferCount;
    }

    int reserve_publication_buffer_locked()
    {
        const auto buffer_count = publication_buffer_count();
        for (std::size_t index = 0; index < buffer_count; ++index) {
            const auto candidate = static_cast<int>(index);
            if (candidate != publication_active_index_ &&
                candidate != publication_filling_index_ &&
                !publication_index_queued_locked(candidate))
                return candidate;
        }

        // The publisher has enough measured average throughput, but can be
        // descheduled during short replay bursts. If every private buffer is
        // occupied, keep the newest completed work by replacing only the
        // oldest queued frame; the active frame remains immutable.
        if (publication_queue_count_ == 0) return -1;
        const auto replacement =
            publication_queue_[publication_queue_read_index_];
        publication_queue_read_index_ =
            (publication_queue_read_index_ + 1) % PublicationBufferCount;
        --publication_queue_count_;
        publication_queue_replacements_.fetch_add(
            1, std::memory_order_relaxed);
        return replacement;
    }

    bool enqueue_publication_buffer_locked(int index)
    {
        const auto buffer_count = publication_buffer_count();
        if (index < 0 ||
            index >= static_cast<int>(buffer_count) ||
            publication_queue_count_ == buffer_count ||
            publication_index_queued_locked(index))
            return false;
        if ((!arm_video_render_shadow_ || matched_display_test_) &&
            publication_queue_count_ == PendingPublicationLimit) {
            // Keep a shallow FIFO to absorb renderer/publisher phase bursts,
            // but bound its age by evicting the oldest pending plane before
            // appending the newest complete result.  The active publication
            // remains immutable until the FPGA acknowledges it.
            publication_queue_read_index_ =
                (publication_queue_read_index_ + 1) %
                PublicationBufferCount;
            publication_queue_replacements_.fetch_add(
                1, std::memory_order_relaxed);
            --publication_queue_count_;
        }
        publication_queue_[publication_queue_write_index_] = index;
        publication_queue_write_index_ =
            (publication_queue_write_index_ + 1) % PublicationBufferCount;
        ++publication_queue_count_;
        auto high_water = publication_queue_high_water_.load(
            std::memory_order_relaxed);
        while (high_water < publication_queue_count_ &&
               !publication_queue_high_water_.compare_exchange_weak(
                   high_water, publication_queue_count_,
                   std::memory_order_relaxed,
                   std::memory_order_relaxed)) {
        }
        return true;
    }

    int dequeue_publication_buffer_locked()
    {
        if (publication_queue_count_ == 0) return -1;
        const auto index = publication_queue_[publication_queue_read_index_];
        publication_queue_read_index_ =
            (publication_queue_read_index_ + 1) % PublicationBufferCount;
        --publication_queue_count_;
        return index;
    }

    bool copy_rendered_frame(
        std::uint32_t frame, melonDS::Renderer& renderer)
    {
        auto copy_started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            copy_started = std::chrono::steady_clock::now();
        bool copied_plane_has_alpha = false;
        bool render_accounted = false;
        bool visibility_preapproved = false;
        std::uint32_t* destination = native_frame_.data();
        int destination_index = -1;
        const auto completed_generation = completed_plane_generation_;
        // Raster identity excludes BG0HOFS: Get3DScanline applies the live
        // display-time scroll after rasterization. A changed scroll therefore
        // needs new publication pixels, but never a new raster. Couple the
        // scroll to the completed plane's generation so queued/ACK-delayed
        // publications cannot make another scroll value eligible for reuse.
        const auto publication_scroll = nds_->GPU.GPU3D.GetRenderXPos();
        const bool identical = renderer.Is3DFrameIdentical() &&
            completed_generation != 0 &&
            completed_plane_scroll_ == publication_scroll;
        const bool reuse_published_plane =
            asynchronous_plane_publication_ && identical &&
            (!arm_video_engine_b_only_ || !engine_b_pixels_enabled_) &&
            completed_generation != 0 &&
            published_plane_generation_.load(std::memory_order_acquire) ==
                completed_generation;
        bool has_engine_b = false;
        bool engine_b_screen = false;
        std::uint32_t engine_b_frame_number = 0;
        if (arm_video_engine_b_only_ && engine_b_pixels_enabled_) {
            std::lock_guard<std::mutex> lock(engine_b_mutex_);
            has_engine_b = engine_b_latest_ready_ &&
                engine_b_latest_frame_number_ <= frame;
            if (has_engine_b) {
                std::memcpy(
                    engine_b_publication_snapshot_->data(),
                    engine_b_latest_frame_->data(), PlaneBytes);
                engine_b_copied_bytes_ += PlaneBytes;
                engine_b_screen = engine_b_latest_screen_;
                engine_b_frame_number = engine_b_latest_frame_number_;
            }
        }
        // The native renderer needs padded borders and cannot use the compact
        // shared plane as its working ColorBuffer. Once rasterization is
        // complete, however, its visible scanlines can be packed straight
        // into a free WC bank. This path is opportunistic: if either the FPGA
        // or publication worker owns the bank, retain the proven private FIFO
        // instead of waiting, dropping, or overwriting displayed pixels.
        if (direct_plane_publication_ && asynchronous_plane_publication_ &&
            !identical &&
            !plane_stats_enabled_) {
            std::unique_lock<std::mutex> publisher_lock(
                publisher_call_mutex_, std::try_to_lock);
            bool private_publication_idle = false;
            if (publisher_lock.owns_lock()) {
                std::lock_guard<std::mutex> queue_lock(publication_mutex_);
                private_publication_idle =
                    publication_active_index_ < 0 &&
                    publication_queue_count_ == 0;
            }
            if (publisher_lock.owns_lock() && private_publication_idle &&
                publisher_.ready(session_)) {
                std::array<const std::uint32_t*, PlaneHeight> scanlines {};
                // Nonzero X scroll makes the software renderer return its
                // single ScrolledLine scratch buffer. Preserve each row before
                // Get3DScanline overwrites it; publish_scanlines consumes the
                // complete pointer array only after this loop. The service's
                // native plane is private to this replay owner and is not a
                // publication-worker FIFO slot. Unscrolled native rows remain
                // stable through the synchronous publish, requiring no copy.
                const bool transient_scanlines =
                    publication_scroll != 0;
                bool plane_alpha = false;
                for (std::size_t y = 0; y < PlaneHeight; ++y) {
                    scanlines[y] = renderer.Get3DScanline(y);
                    if (!scanlines[y])
                        return fail(
                            FaultBadFrame,
                            "melonDS returned a null direct 3D line");
                    if (transient_scanlines) {
                        auto* stable_line = native_frame_.data() + y * PlaneWidth;
                        std::memcpy(stable_line, scanlines[y],
                            PlaneWidth * sizeof(std::uint32_t));
                        scanlines[y] = stable_line;
                    }
                    if (!plane_alpha)
                        plane_alpha = plane_row_has_alpha(
                            scanlines[y], PlaneWidth);
                }
                catchup_visibility_taint_.complete_render(
                    arm_render_visibility_generation_, plane_alpha);
                ++completed_plane_generation_;
                completed_plane_scroll_ = publication_scroll;
                ++frames_rendered_;
                render_accounted = true;
                if (!plane_visibility_filter_.publish(
                        plane_alpha, arm_render_expected_alpha_))
                    return true;
                visibility_preapproved = true;

                const auto direct_started =
                    std::chrono::steady_clock::now();
                if (publisher_.publish_scanlines(
                        session_, frame, scanlines,
                        &frame_publication_fence_active_,
                        has_engine_b ?
                            engine_b_publication_snapshot_->data() : nullptr,
                        engine_b_screen)) {
                    record_profile_sample(
                        direct_plane_publications_,
                        direct_plane_publication_total_ns_,
                        direct_plane_publication_max_ns_, direct_started);
                    frames_published_.fetch_add(1, std::memory_order_relaxed);
                    published_plane_generation_.store(
                        completed_plane_generation_,
                        std::memory_order_release);
                    return true;
                }
                // FPGA acknowledgement can change after ready() and before
                // the serialized publish call. That ownership race is normal:
                // retain this completed frame through the proven private
                // publication queue instead of faulting the whole service.
            }
            direct_plane_publication_fallbacks_.fetch_add(
                1, std::memory_order_relaxed);
        }
        if (asynchronous_plane_publication_) {
            std::lock_guard<std::mutex> lock(publication_mutex_);
            destination_index = reserve_publication_buffer_locked();
            if (destination_index < 0)
                return fail(
                    FaultBadFrame,
                    "no safe private 3D publication buffer is available");
            publication_filling_index_ = destination_index;
            destination = publication_frames_[destination_index].data();
        }
        if (arm_video_engine_b_only_ && destination_index >= 0) {
            publication_frame_has_engine_b_[destination_index] =
                has_engine_b;
            publication_frame_engine_b_screen_[destination_index] =
                engine_b_screen;
            publication_frame_engine_b_number_[destination_index] =
                engine_b_frame_number;
            if (has_engine_b) {
                // Reservation excludes active and queued buffers. Transfer
                // this immutable snapshot to that slot, retaining its old
                // free storage for the next snapshot instead of copying it.
                publication_engine_b_frames_[destination_index].swap(
                    engine_b_publication_snapshot_);
            }
        }
        if (reuse_published_plane) {
            {
                std::lock_guard<std::mutex> lock(publication_mutex_);
                publication_frame_numbers_[destination_index] = frame;
                publication_frame_reuses_plane_[destination_index] = true;
                publication_frame_generations_[destination_index] =
                    completed_generation;
                publication_frame_visibility_preapproved_[
                    destination_index] = false;
                publication_filling_index_ = -1;
                if (!enqueue_publication_buffer_locked(destination_index))
                    return fail(
                        FaultBadFrame,
                        "identical 3D publication could not be queued");
            }
            publication_cv_.notify_one();
            ++frames_rendered_;
            identical_plane_republications_.fetch_add(
                1, std::memory_order_relaxed);
            return true;
        }
        for (std::uint32_t y = 0; y < PlaneHeight; ++y) {
            const auto* line = renderer.Get3DScanline(y);
            if (!line) {
                if (asynchronous_plane_publication_) {
                    std::lock_guard<std::mutex> lock(publication_mutex_);
                    publication_filling_index_ = -1;
                }
                return fail(FaultBadFrame, "melonDS returned a null 3D line");
            }
            auto* destination_line =
                destination + std::size_t(y) * PlaneWidth;
            if (copied_plane_has_alpha) {
                // Alpha is a frame-wide yes/no result. Once one row proves
                // the plane visible, let libc's wider tuned copy handle all
                // remaining rows instead of continuing the fused OR scan on
                // CPU1's replay-critical path.
                std::memcpy(
                    destination_line, line,
                    PlaneWidth * sizeof(std::uint32_t));
            } else {
                copied_plane_has_alpha = copy_plane_row_and_has_alpha(
                    destination_line, line, PlaneWidth);
            }
        }
        if (!render_accounted) {
            catchup_visibility_taint_.complete_render(
                arm_render_visibility_generation_, copied_plane_has_alpha);
            if (!identical || completed_plane_generation_ == 0)
                ++completed_plane_generation_;
            completed_plane_scroll_ = publication_scroll;
        }
        if (asynchronous_plane_publication_) {
            {
                std::lock_guard<std::mutex> lock(publication_mutex_);
                publication_frame_numbers_[destination_index] = frame;
                publication_frame_reuses_plane_[destination_index] = false;
                publication_frame_generations_[destination_index] =
                    completed_plane_generation_;
                publication_frame_visibility_preapproved_[
                    destination_index] = visibility_preapproved;
                const bool sample_plane =
                    plane_stats_enabled_ &&
                    !plane_samples_dumped_.load(std::memory_order_acquire);
                PlaneSample sample {};
                if (sample_plane)
                    sample = summarize_plane(
                        frame, arm_render_sequence_,
                        arm_render_polygon_count_, destination);
                publication_frame_has_alpha_[destination_index] =
                    sample_plane ? sample.alpha_pixels != 0 :
                        copied_plane_has_alpha;
                publication_frame_expected_alpha_[destination_index] =
                    arm_render_expected_alpha_;
                if (sample_plane)
                    publication_frame_samples_[destination_index] = sample;
                publication_filling_index_ = -1;
                if (!enqueue_publication_buffer_locked(destination_index))
                    return fail(
                        FaultBadFrame,
                        "completed 3D publication buffer could not be queued");
            }
            publication_cv_.notify_one();
            if (!render_accounted) ++frames_rendered_;
            if (pipeline_profile_enabled_)
                record_profile_sample(
                    arm_render_copies_, arm_render_copy_total_ns_,
                    arm_render_copy_max_ns_, copy_started);
            return true;
        }
        pending_frame_number_ = frame;
        pending_frame_has_alpha_ = copied_plane_has_alpha;
        pending_frame_expected_alpha_ = arm_render_expected_alpha_;
        frame_pending_ = true;
        ++frames_rendered_;
        if (pipeline_profile_enabled_)
            record_profile_sample(
                arm_render_copies_, arm_render_copy_total_ns_,
                arm_render_copy_max_ns_, copy_started);
        return true;
    }

    void start_publication_worker()
    {
        publication_stop_ = false;
        publication_worker_ = std::thread([this] {
            if (bind_hps_worker_cores_) {
                try {
                    // Current hybrid-plane profiling measures the CPU0 3D
                    // renderer at roughly 3.7x the CPU1 replay cost. Plane
                    // publication is bounded and FIFO-prioritized, so place it
                    // on CPU1 with replay instead of preempting rasterization
                    // for every completed frame.
                    // Private matched-standalone experiment: current paired
                    // full-rate output makes replay/2D the busier core. Move
                    // only publication when explicitly requested; retain its
                    // priority and all descriptor/buffer ownership fences.
                    bind_current_thread_to_cpu(matched_upload_cpu0_ ? 0 : 1);
                    prioritize_current_thread_for_publication();
                } catch (const std::exception& error) {
                    publication_fail(error.what());
                    return;
                }
            }
            publication_worker_loop();
        });
    }

    void stop_publication_worker()
    {
        if (!publication_worker_.joinable()) return;
        {
            std::lock_guard<std::mutex> lock(publication_mutex_);
            publication_stop_ = true;
            publication_queue_read_index_ = 0;
            publication_queue_write_index_ = 0;
            publication_queue_count_ = 0;
        }
        publication_cv_.notify_one();
        publication_worker_.join();
    }

    void publication_fail(std::string message)
    {
        std::lock_guard<std::mutex> lock(publication_mutex_);
        if (publication_stop_) return;
        publication_worker_error_ = std::move(message);
        publication_worker_fault_.store(true, std::memory_order_release);
    }

    bool publication_worker_faulted() const
    {
        return publication_worker_fault_.load(std::memory_order_acquire);
    }

    std::string publication_worker_error()
    {
        std::lock_guard<std::mutex> lock(publication_mutex_);
        return publication_worker_error_.empty() ?
            "asynchronous 3D plane publication failed" :
            publication_worker_error_;
    }

    static void update_profile_max(
        std::atomic<std::uint64_t>& maximum, std::uint64_t sample)
    {
        auto observed = maximum.load(std::memory_order_relaxed);
        while (observed < sample &&
               !maximum.compare_exchange_weak(
                   observed, sample, std::memory_order_relaxed,
                   std::memory_order_relaxed)) {
        }
    }

    static void record_profile_sample(
        std::atomic<std::uint64_t>& count,
        std::atomic<std::uint64_t>& total_ns,
        std::atomic<std::uint64_t>& maximum_ns,
        std::chrono::steady_clock::time_point started)
    {
        const auto elapsed = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - started).count());
        count.fetch_add(1, std::memory_order_relaxed);
        total_ns.fetch_add(elapsed, std::memory_order_relaxed);
        update_profile_max(maximum_ns, elapsed);
    }

    static std::uint64_t profile_elapsed_ns(
        std::chrono::steady_clock::time_point started)
    {
        return static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - started).count());
    }

    static void record_plain_profile_sample(
        std::uint64_t& count, std::uint64_t& total_ns,
        std::uint64_t& maximum_ns,
        std::chrono::steady_clock::time_point started)
    {
        const auto elapsed = profile_elapsed_ns(started);
        ++count;
        total_ns += elapsed;
        maximum_ns = std::max(maximum_ns, elapsed);
    }

    void record_kind_run(
        std::uint32_t kind_index,
        std::chrono::steady_clock::time_point started)
    {
        if (kind_index >= replay_kind_run_total_ns_.size()) return;
        const auto elapsed = profile_elapsed_ns(started);
        ++replay_kind_runs_[kind_index];
        replay_kind_run_total_ns_[kind_index] += elapsed;
        replay_kind_run_max_ns_[kind_index] = std::max(
            replay_kind_run_max_ns_[kind_index], elapsed);
    }

    void trace(TimelineLane lane, TimelineKind kind, std::uint32_t sequence,
        std::uint32_t frame, std::uint32_t a=0, std::uint32_t b=0,
        std::uint64_t at_us=0)
    {
        if (timeline_) timeline_->record(lane, kind, session_, sequence, frame, a, b, at_us);
    }

    std::atomic<std::uint64_t>& pacing_counter(nds4mister::crash::PacingMetric metric)
    {
        return runtime_telemetry_->pacing[static_cast<std::size_t>(metric)];
    }

    void pacing_span(nds4mister::crash::PacingMetric count,
        nds4mister::crash::PacingMetric total, nds4mister::crash::PacingMetric maximum,
        std::chrono::steady_clock::time_point started)
    {
        const auto us = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - started).count());
        pacing_counter(count).fetch_add(1, std::memory_order_relaxed);
        pacing_counter(total).fetch_add(us, std::memory_order_relaxed);
        update_profile_max(pacing_counter(maximum), us);
    }

    bool wait_for_plane_publication_ack()
    {
        auto started = std::chrono::steady_clock::time_point {};
        if (pipeline_profile_enabled_)
            started = std::chrono::steady_clock::now();
        for (;;) {
            {
                std::lock_guard<std::mutex> lock(publication_mutex_);
                if (publication_stop_) return false;
            }
            std::uint32_t producer = 0;
            std::uint32_t acknowledged = 0;
            if (!nds4mister::h3d::load_counter(
                    &header_.frame_publish_sequence,
                    &header_.frame_publish_sequence_reserved, producer) ||
                !nds4mister::h3d::load_counter(
                    &header_.frame_ack_sequence,
                    &header_.frame_ack_sequence_reserved, acknowledged) ||
                (producer & 1u) != 0 || acknowledged > producer ||
                producer - acknowledged > 2) {
                publication_fail("invalid asynchronous plane fence");
                return false;
            }
            if (producer == acknowledged) {
                if (pipeline_profile_enabled_)
                    record_profile_sample(
                        plane_publication_ack_waits_,
                        plane_publication_ack_wait_total_ns_,
                        plane_publication_ack_wait_max_ns_, started);
                return true;
            }
            if (pipeline_profile_enabled_)
                plane_publication_wait_polls_.fetch_add(
                    1, std::memory_order_relaxed);
            std::this_thread::sleep_for(HpsQueuePollInterval);
        }
    }

    void publication_worker_loop()
    {
        for (;;) {
            int index = -1;
            std::uint32_t frame = 0;
            {
                std::unique_lock<std::mutex> lock(publication_mutex_);
                publication_cv_.wait(lock, [this] {
                    return publication_stop_ || publication_queue_count_ != 0;
                });
                if (publication_stop_) return;
                if (!arm_video_render_shadow_ || matched_display_test_) {
                    // Until the old shared descriptor is acknowledged, keep
                    // private completed frames replaceable in the existing
                    // newest-only queue. Claiming a frame before this wait
                    // pins an obsolete result even if a newer one finishes.
                    // A nonempty queue excludes direct publication; after
                    // dequeue the active index provides the same exclusion.
                    lock.unlock();
                    if (!wait_for_plane_publication_ack()) return;
                    lock.lock();
                    if (publication_stop_) return;
                }
                index = dequeue_publication_buffer_locked();
                if (index < 0) {
                    publication_worker_error_ =
                        "publication queue became empty while locked";
                    publication_worker_fault_.store(
                        true, std::memory_order_release);
                    return;
                }
                publication_active_index_ = index;
                frame = publication_frame_numbers_[index];
            }

            if (arm_video_render_shadow_) {
                bool published = false;
                while (!published) {
                    {
                        std::lock_guard<std::mutex> lock(publication_mutex_);
                        if (publication_stop_) return;
                    }
                    std::uint32_t producer = 0;
                    std::uint32_t acknowledged = 0;
                    if (!nds4mister::h3d::load_counter(
                            &header_.frame_publish_sequence,
                            &header_.frame_publish_sequence_reserved,
                            producer) ||
                        !nds4mister::h3d::load_counter(
                            &header_.frame_ack_sequence,
                            &header_.frame_ack_sequence_reserved,
                            acknowledged) ||
                        (producer & 1u) != 0 || acknowledged > producer ||
                        producer - acknowledged > 2) {
                        publication_fail(
                            "invalid asynchronous full-frame fence");
                        return;
                    }
                    if (producer != acknowledged) {
                        std::this_thread::sleep_for(HpsQueuePollInterval);
                        continue;
                    }
                    auto publication_started =
                        std::chrono::steady_clock::time_point {};
                    if (pacing_trace_enabled_)
                        pacing_span(nds4mister::crash::PacingMetric::QueuedPictures,
                            nds4mister::crash::PacingMetric::QueueUs,
                            nds4mister::crash::PacingMetric::QueueMaxUs, pacing_ready_at_[index]);
                    if (pipeline_profile_enabled_ || pacing_trace_enabled_)
                        publication_started = std::chrono::steady_clock::now();
                    trace(TimelineLane::Publication, TimelineKind::UploadBegin,
                        producer + 2, frame);
                    if (!full_frame_publisher_.publish(
                            session_, frame,
                            arm_video_frames_[index][0].data(),
                            arm_video_frames_[index][1].data(), true,
                            bg_palette_ ? &bottom_ids_[index] : nullptr)) {
                        publication_fail(
                            "asynchronous full-frame publication failed");
                        return;
                    }
                    trace(TimelineLane::Publication, TimelineKind::UploadEnd,
                        producer + 2, frame, full_frame_publisher_.last_store_count());
                    if (pipeline_profile_enabled_)
                        record_profile_sample(
                            full_frame_publications_,
                            full_frame_publication_total_ns_,
                            full_frame_publication_max_ns_, publication_started);
                    if (pacing_trace_enabled_)
                        pacing_span(nds4mister::crash::PacingMetric::Uploads,
                            nds4mister::crash::PacingMetric::UploadUs,
                            nds4mister::crash::PacingMetric::UploadMaxUs, publication_started);
                    if (full_video_stats_enabled_)
                        retain_full_video_sample(summarize_full_video(
                            frame, arm_video_render_xpos_[index],
                            arm_video_screen_swap_[index],
                            arm_video_frames_[index][0].data(),
                            arm_video_frames_[index][1].data()));
                    frame_activity_.published(session_,
                        arm_video_frames_[index][0].data(),
                        arm_video_frames_[index][1].data(),
                        bg_palette_ ? &bottom_ids_[index] : nullptr);
                    published = true;
                    frames_published_.fetch_add(
                        1, std::memory_order_relaxed);
                }

                std::lock_guard<std::mutex> lock(publication_mutex_);
                publication_active_index_ = -1;
                continue;
            }

            const bool reuses_plane =
                publication_frame_reuses_plane_[index];
            if (!reuses_plane &&
                !publication_frame_visibility_preapproved_[index] &&
                !plane_visibility_filter_.publish(
                    publication_frame_has_alpha_[index],
                    publication_frame_expected_alpha_[index])) {
                std::lock_guard<std::mutex> lock(publication_mutex_);
                publication_active_index_ = -1;
                continue;
            }

            {
                std::lock_guard<std::mutex> lock(publication_mutex_);
                if (publication_stop_) return;
            }
            auto publication_started =
                std::chrono::steady_clock::time_point {};
            if (pipeline_profile_enabled_)
                publication_started = std::chrono::steady_clock::now();
            bool publication_ok = false;
            {
                std::lock_guard<std::mutex> publisher_lock(
                    publisher_call_mutex_);
                publication_ok = reuses_plane ?
                    publisher_.republish_last(
                        session_, frame,
                        &frame_publication_fence_active_) :
                    publisher_.publish(
                        session_, frame,
                        publication_frames_[index].data(),
                        &frame_publication_fence_active_,
                        publication_frame_has_engine_b_[index] ?
                            publication_engine_b_frames_[index]->data() :
                            nullptr,
                        publication_frame_engine_b_screen_[index]);
            }
            if (!publication_ok) {
                publication_fail("asynchronous 3D plane publication failed");
                return;
            }
            if (pipeline_profile_enabled_)
                record_profile_sample(
                    plane_publications_, plane_publication_total_ns_,
                    plane_publication_max_ns_, publication_started);
            frames_published_.fetch_add(1, std::memory_order_relaxed);
            if (!reuses_plane)
                published_plane_generation_.store(
                    publication_frame_generations_[index],
                    std::memory_order_release);
            if (!reuses_plane)
                retain_plane_sample(publication_frame_samples_[index]);

            std::lock_guard<std::mutex> lock(publication_mutex_);
            publication_active_index_ = -1;
        }
    }

    bool shared_session_current(bool require_accepted) const
    {
        return nds4mister::h3d::active_session_current(
            header_, session_, 0, require_accepted);
    }

    void retain_plane_sample(const PlaneSample& sample)
    {
        if (!plane_stats_enabled_ ||
            plane_samples_dumped_.load(std::memory_order_acquire))
            return;
        // The bounded first 512 publications cover roughly 8.5 seconds at
        // 60 Hz, including both parities of an alternating output, without a
        // hot-path log stream or a new shared-memory ABI.
        plane_samples_[plane_sample_count_++] = sample;
        if (plane_sample_count_ == plane_samples_.size())
            dump_plane_samples();
    }

    void dump_plane_samples()
    {
        if (!plane_stats_enabled_ ||
            plane_samples_dumped_.load(std::memory_order_acquire) ||
            plane_sample_count_ == 0)
            return;
        std::ostringstream output;
        output << "H3D_PLANE_STATS_BEGIN count=" << plane_sample_count_ << '\n';
        for (std::size_t index = 0; index < plane_sample_count_; ++index) {
            const auto& sample = plane_samples_[index];
            output << "H3DP f=" << sample.frame
                   << " s=" << sample.packet_sequence
                   << " p=" << sample.polygons
                   << " a=" << sample.alpha_pixels
                   << " r=" << sample.alpha_rows
                   << " b=" << sample.min_x << ',' << sample.min_y << ','
                   << sample.max_x << ',' << sample.max_y
                   << " h=";
            output.setf(std::ios::hex, std::ios::basefield);
            output << sample.hash;
            output.setf(std::ios::dec, std::ios::basefield);
            output << '\n';
        }
        output << "H3D_PLANE_STATS_END\n";
        const auto contents = output.str();
        std::string temporary = std::string(PlaneStatsPath) + ".tmp.XXXXXX";
        std::vector<char> temporary_name(temporary.begin(), temporary.end());
        temporary_name.push_back('\0');
        const int fd = mkstemp(temporary_name.data());
        if (fd < 0) return;
        bool ok = write_all(
            fd, reinterpret_cast<const std::byte*>(contents.data()),
            contents.size());
        if (ok) ok = fsync(fd) == 0;
        if (close(fd) != 0) ok = false;
        if (ok)
            ok = rename(temporary_name.data(), PlaneStatsPath) == 0;
        if (!ok) {
            unlink(temporary_name.data());
            return;
        }
        std::cout << contents << std::flush;
        plane_samples_dumped_.store(true, std::memory_order_release);
    }

    void dump_source_registers(std::uint32_t frame, std::uint32_t line,
                               const char* path = "/tmp/nds-h3d-source-registers.log")
    {
        // Opt-in, replay-thread observation of the same state used for this
        // source row. Never called by the production (unprofiled) path.
        std::ostringstream output;
        const auto& gpu = nds_->GPU;
        output << "session=" << session_ << " frame=" << frame << " line=" << line << std::hex
               << " swap=" << gpu.ScreenSwap
               << " screens_enabled=" << gpu.ScreensEnabled
               << " capture=" << gpu.CaptureCnt
               << " capture_enable=" << gpu.CaptureEnable
               << " brightness=" << gpu.MasterBrightnessA << ','
               << gpu.MasterBrightnessB << " vram=";
        for (auto value : gpu.VRAMCNT) output << unsigned(value) << ',';
        output << "\n3d_disp=" << gpu.GPU3D.RenderDispCnt
               << " polygons=" << gpu.GPU3D.RenderNumPolygons
               << " clear=" << gpu.GPU3D.RenderClearAttr1 << ','
               << gpu.GPU3D.RenderClearAttr2
               << " abort=" << gpu.GPU3D.AbortFrame
               << " identical=" << gpu.GPU3D.RenderFrameIdentical
               << " geometry_enabled=" << gpu.GPU3D.GeometryEnabled
               << " rendering_enabled=" << gpu.GPU3D.RenderingEnabled
               << " vcount=" << gpu.VCount << '\n';
        // Observe the line that 2D already consumed. Calling Get3DScanline
        // here would consume a second semaphore token in scanline mode.
        if (const auto* row = gpu.GetRenderer().GetLastComposited3DLine()) {
            unsigned alpha = 0;
            unsigned nonblack = 0;
            std::uint64_t hash = 1469598103934665603ULL;
            for (unsigned x = 0; x < PlaneWidth; ++x) {
                alpha += (row[x] >> 24) != 0;
                nonblack += (row[x] & 0x00ffffffu) != 0;
                hash = (hash ^ row[x]) * 1099511628211ULL;
            }
            output << "3d_input_alpha=" << alpha
                   << " rgb=" << nonblack << " hash=" << hash << '\n';
        }
        for (const auto* engine : {&gpu.GPU2D_A, &gpu.GPU2D_B}) {
            output << "engine=" << engine->Num << " disp=" << engine->DispCnt
                   << " enabled=" << unsigned(engine->Enabled)
                   << " layers=" << unsigned(engine->LayerEnable)
                   << " blank=" << unsigned(engine->ForcedBlank)
                   << " bg=";
            for (auto value : engine->BGCnt) output << value << ',';
            output << " x=";
            for (auto value : engine->BGXPos) output << value << ',';
            output << " y=";
            for (auto value : engine->BGYPos) output << value << ',';
            output << " win0=";
            for (auto value : engine->Win0Coords) output << unsigned(value) << ',';
            output << " win1=";
            for (auto value : engine->Win1Coords) output << unsigned(value) << ',';
            output << " wincnt=";
            for (auto value : engine->WinCnt) output << unsigned(value) << ',';
            output << " active=" << unsigned(engine->Win0Active) << ','
                   << unsigned(engine->Win1Active)
                   << " blend=" << engine->BlendCnt << ','
                   << engine->BlendAlpha << '\n';
        }
        const auto contents = output.str();
        const int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0) return;
        write_all(fd, reinterpret_cast<const std::byte*>(contents.data()),
                  contents.size());
        close(fd);
    }

    void trace_near_black_source(std::uint32_t frame, std::uint32_t line,
                                 const std::uint32_t* top,
                                 const std::uint32_t* bottom)
    {
        // Replay-thread only, after this exact source row was composed and
        // before its complete frame can be queued for WC publication.
        // Poll the explicit session cookie once per 64 observed frames;
        // do not do filesystem work on every scanline or on production runs.
        if ((black_event_poll_count_++ & 63u) == 0) {
            unsigned cookie = 0;
            FILE* arm = std::fopen("/tmp/nds-h3d-black-event.arm", "r");
            const bool parsed = arm && std::fscanf(arm, "%u", &cookie) == 1;
            if (arm) std::fclose(arm);
            black_event_gate_.arm(session_, parsed && cookie == session_);
        }
        using Gate = nds4mister::replay::NearBlackEventGate;
        const auto event = black_event_gate_.observe(
            nds4mister::replay::count_rgb_nonblack(top, PlaneWidth),
            nds4mister::replay::count_rgb_nonblack(bottom, PlaneWidth));
        if (event == Gate::Event::None) return;
        const char* kind = event == Gate::Event::Dark ? "dark" : "recovery";
        char stem[160];
        std::snprintf(stem, sizeof(stem),
            "/tmp/nds-h3d-black-event-s%u-e%u-f%u-%s",
            session_, black_event_gate_.event_number(), frame, kind);
        const std::string registers = std::string(stem) + ".regs";
        dump_source_registers(frame, line, registers.c_str());
        const std::string inputs = std::string(stem) + ".3d-inputs";
        nds_->GPU.GetRenderer().DumpCompleted3DInputs(inputs.c_str());
        const std::string pixels = std::string(stem) + ".rgb666";
        const int fd = open(pixels.c_str(),
            O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd >= 0) {
            const bool first = write_all(fd,
                reinterpret_cast<const std::byte*>(top),
                PlaneWidth * sizeof(std::uint32_t));
            if (first) write_all(fd,
                reinterpret_cast<const std::byte*>(bottom),
                PlaneWidth * sizeof(std::uint32_t));
            close(fd);
        }
        std::cout << "H3D_BLACK_EVENT path=" << stem << " line=" << line
                  << " kind=" << kind << '\n';
    }

    void retain_full_video_sample(const FullVideoSample& sample)
    {
        if (!full_video_stats_enabled_) return;
        full_video_samples_[full_video_sample_total_ %
            full_video_samples_.size()] = sample;
        ++full_video_sample_total_;
        if (full_video_sample_total_ % full_video_samples_.size() == 0)
            dump_full_video_samples();
    }

    void dump_full_video_samples()
    {
        if (!full_video_stats_enabled_ || full_video_sample_total_ == 0)
            return;
        const auto count = std::min<std::uint64_t>(
            full_video_sample_total_, full_video_samples_.size());
        const auto first = full_video_sample_total_ < full_video_samples_.size() ?
            0u : full_video_sample_total_ % full_video_samples_.size();
        std::ostringstream output;
        output << "H3D_FULL_VIDEO_STATS_V1 count="
               << count << " total=" << full_video_sample_total_ << '\n';
        const auto write_scroll_runs = [&output](
            const FullVideoScrollLines& offsets) {
            std::size_t first_line = 0;
            while (first_line < offsets.size()) {
                std::size_t last_line = first_line;
                while (last_line + 1 < offsets.size() &&
                       offsets[last_line + 1] == offsets[first_line])
                    ++last_line;
                if (first_line) output << ',';
                output << offsets[first_line] << '@' << first_line;
                if (last_line != first_line) output << '-' << last_line;
                first_line = last_line + 1;
            }
        };
        for (std::size_t position = 0; position < count; ++position) {
            const auto& sample = full_video_samples_[
                (first + position) % full_video_samples_.size()];
            output << "H3DV f=" << sample.frame
                   << " x=";
            write_scroll_runs(sample.render_xpos);
            output << " swap=" << sample.screen_swap;
            for (std::size_t screen = 0; screen < sample.screen.size(); ++screen) {
                const auto& summary = sample.screen[screen];
                output << " s" << screen << "=p";
                for (std::size_t band = 0;
                     band < summary.nonblack_pixels.size(); ++band) {
                    if (band) output << ',';
                    output << summary.nonblack_pixels[band];
                }
                output << "/r";
                for (std::size_t band = 0;
                     band < summary.nonblack_rows.size(); ++band) {
                    if (band) output << ',';
                    output << unsigned(summary.nonblack_rows[band]);
                }
                output << "/h=";
                output.setf(std::ios::hex, std::ios::basefield);
                output << summary.hash;
                output.setf(std::ios::dec, std::ios::basefield);
            }
            output << '\n';
        }
        const auto contents = output.str();
        std::string temporary = std::string(FullVideoStatsPath) + ".tmp.XXXXXX";
        std::vector<char> temporary_name(temporary.begin(), temporary.end());
        temporary_name.push_back('\0');
        const int fd = mkstemp(temporary_name.data());
        if (fd < 0) return;
        bool ok = write_all(
            fd, reinterpret_cast<const std::byte*>(contents.data()),
            contents.size());
        if (ok) ok = fsync(fd) == 0;
        if (close(fd) != 0) ok = false;
        if (ok)
            ok = rename(temporary_name.data(), FullVideoStatsPath) == 0;
        if (!ok) {
            unlink(temporary_name.data());
            return;
        }
        std::cout << contents << std::flush;
    }

    void dump_pipeline_profile()
    {
        // A rejected companion-core policy can destroy the service before
        // reset_machine creates melonDS. Diagnostics must also handle that
        // ordinary initialization failure without dereferencing a null NDS.
        if (!pipeline_profile_enabled_ || !nds_) return;
        const auto elapsed_ns = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() -
                pipeline_profile_started_).count());
        const auto input_packets =
            replay_input_packets_.load(std::memory_order_relaxed);
        const auto replay_packets =
            replay_profile_packets_.load(std::memory_order_relaxed);
        const auto publications =
            full_frame_publications_.load(std::memory_order_relaxed);
        const auto renderer_profile =
            nds_->GPU.GetRenderer().GetExternalRendererStageProfile();
        std::ostringstream output;
        output << "H3D_PIPELINE_PROFILE_V1"
               << " session=" << session_
               << " timing_profile_only=" << timing_profile_only_
               << " full_video_stats_enabled=" << full_video_stats_enabled_
               << " elapsed_ns=" << elapsed_ns
               << " matrix_prefix_mode=" << matrix_prefix_mode_
               << " matched_reuse_3d=" << matched_reuse_3d_
               << " matrix_prefix_valid=" << matrix_prefix_.valid()
               << " matrix_prefix_invalid_reason=" << matrix_prefix_.invalid_reason()
               << " matrix_prefix_invalid_tag=" << matrix_prefix_.invalid_tag()
               << " matrix_prefix_invalid_partial=" << matrix_prefix_.invalid_partial()
               << " matrix_prefix_deferred_peak=" << matrix_prefix_.deferred_peak()
               << " matrix_prefix_verified=" << matrix_prefix_verified_
               << " matrix_prefix_published=" << matrix_prefix_published_
               << " matrix_prefix_reply_samples=" << matrix_prefix_reply_samples_
               << " matrix_prefix_reply_total_ns=" << matrix_prefix_reply_total_ns_
               << " matrix_prefix_reply_max_ns=" << matrix_prefix_reply_max_ns_
               << " readback_replies=" << readback_replies_
               << " readback_busy_replies=" << readback_busy_replies_
               << " readback_reply_total_ns=" << readback_reply_total_ns_
               << " readback_reply_max_ns=" << readback_reply_max_ns_
               << " readback_queue_samples=" << readback_queue_samples_
               << " readback_queue_total_ns=" << readback_queue_total_ns_
               << " readback_queue_max_ns=" << readback_queue_max_ns_;
        for (std::size_t bucket = 0; bucket < readback_queue_histogram_.size(); ++bucket)
            output << " readback_queue_bucket" << bucket << '='
                   << readback_queue_histogram_[bucket];
        output
               << " queue_capacity=" << ReplayQueueCapacity
               << " queue_high_water="
               << replay_queue_high_water_.load(std::memory_order_relaxed)
               << " queue_at_stop="
               << replay_queue_count()
               << " queue_full_polls="
               << replay_queue_full_polls_.load(std::memory_order_relaxed)
               << " input_packets=" << input_packets
               << " input_records="
               << replay_input_records_.load(std::memory_order_relaxed)
               << " input_total_ns="
               << replay_input_total_ns_.load(std::memory_order_relaxed)
               << " input_max_ns="
               << replay_input_max_ns_.load(std::memory_order_relaxed)
               << " input_average_ns="
               << (input_packets ?
                   replay_input_total_ns_.load(std::memory_order_relaxed) /
                       input_packets : 0)
               << " replay_packets=" << replay_packets
               << " replay_total_ns="
               << replay_profile_total_ns_.load(std::memory_order_relaxed)
               << " replay_max_ns="
               << replay_profile_max_ns_.load(std::memory_order_relaxed)
               << " replay_average_ns="
               << (replay_packets ?
                   replay_profile_total_ns_.load(std::memory_order_relaxed) /
                       replay_packets : 0)
               << " publications=" << publications
               << " publication_total_ns="
               << full_frame_publication_total_ns_.load(
                      std::memory_order_relaxed)
               << " publication_max_ns="
               << full_frame_publication_max_ns_.load(
                      std::memory_order_relaxed)
               << " publication_average_ns="
               << (publications ?
                   full_frame_publication_total_ns_.load(
                       std::memory_order_relaxed) / publications : 0)
               << " packets_acknowledged=" << packets_applied_
               << " replay_packets_applied="
               << replay_packets_applied_.load(std::memory_order_relaxed)
               << " replay_slot_capacity_growths="
               << replay_slot_capacity_growths_.load(
                      std::memory_order_relaxed)
               << " replay_slot_reuses="
               << replay_slot_reuses_.load(std::memory_order_relaxed)
               << " kind_gx_command=" << replay_record_kind_counts_[0]
               << " kind_gx_register=" << replay_record_kind_counts_[1]
               << " kind_vram_write=" << replay_record_kind_counts_[2]
               << " kind_vram_map=" << replay_record_kind_counts_[3]
               << " kind_gpu2d_register=" << replay_record_kind_counts_[4]
               << " kind_palette_write=" << replay_record_kind_counts_[5]
               << " kind_oam_write=" << replay_record_kind_counts_[6]
               << " kind_hblank=" << replay_record_kind_counts_[7]
               << " kind_gx_packed=" << replay_record_kind_counts_[8]
               << " gx_run_count=" << replay_kind_runs_[0]
               << " gx_run_total_ns=" << replay_kind_run_total_ns_[0]
               << " gx_run_max_ns=" << replay_kind_run_max_ns_[0]
               << " gx_register_run_count=" << replay_kind_runs_[1]
               << " gx_register_run_total_ns="
               << replay_kind_run_total_ns_[1]
               << " gx_register_run_max_ns=" << replay_kind_run_max_ns_[1]
               << " vram_run_count=" << replay_kind_runs_[2]
               << " vram_run_total_ns=" << replay_kind_run_total_ns_[2]
               << " vram_run_max_ns=" << replay_kind_run_max_ns_[2]
               << " vram_map_run_count=" << replay_kind_runs_[3]
               << " vram_map_run_total_ns=" << replay_kind_run_total_ns_[3]
               << " vram_map_run_max_ns=" << replay_kind_run_max_ns_[3]
               << " gpu2d_run_count=" << replay_kind_runs_[4]
               << " gpu2d_run_total_ns=" << replay_kind_run_total_ns_[4]
               << " gpu2d_run_max_ns=" << replay_kind_run_max_ns_[4]
               << " palette_run_count=" << replay_kind_runs_[5]
               << " palette_run_total_ns=" << replay_kind_run_total_ns_[5]
               << " palette_run_max_ns=" << replay_kind_run_max_ns_[5]
               << " oam_run_count=" << replay_kind_runs_[6]
               << " oam_run_total_ns=" << replay_kind_run_total_ns_[6]
               << " oam_run_max_ns=" << replay_kind_run_max_ns_[6]
               << " hblank_run_count=" << replay_kind_runs_[7]
               << " hblank_run_total_ns=" << replay_kind_run_total_ns_[7]
               << " hblank_run_max_ns=" << replay_kind_run_max_ns_[7]
               << " gx_packed_run_count=" << replay_kind_runs_[8]
               << " gx_packed_run_total_ns="
               << replay_kind_run_total_ns_[8]
               << " gx_packed_run_max_ns="
               << replay_kind_run_max_ns_[8]
               << " packet_boundaries=" << replay_packet_boundaries_
               << " packet_boundary_total_ns="
               << replay_packet_boundary_total_ns_
               << " packet_boundary_max_ns=" << replay_packet_boundary_max_ns_
               << " continuation_runs=" << replay_continuation_runs_
               << " continuation_run_total_ns="
               << replay_continuation_run_total_ns_
               << " continuation_run_max_ns="
               << replay_continuation_run_max_ns_
               << " geometry_flushes=" << geometry_flushes_
               << " geometry_flush_total_ns=" << geometry_flush_total_ns_
               << " geometry_flush_max_ns=" << geometry_flush_max_ns_
               << " external_vram_flushes=" << external_vram_flushes_
               << " external_vram_flush_total_ns="
               << external_vram_flush_total_ns_
               << " external_vram_flush_max_ns="
               << external_vram_flush_max_ns_
               << " arm_video_render_phases=" << arm_video_render_phases_
               << " arm_video_render_phase_total_ns="
               << arm_video_render_phase_total_ns_
               << " arm_video_render_phase_max_ns="
               << arm_video_render_phase_max_ns_
               << " arm_video_skip_phases=" << arm_video_skip_phases_
               << " arm_video_skip_phase_total_ns="
               << arm_video_skip_phase_total_ns_
               << " arm_video_skip_phase_max_ns="
               << arm_video_skip_phase_max_ns_
               << " arm_video_fences=" << arm_video_fences_
               << " arm_video_fence_total_ns=" << arm_video_fence_total_ns_
               << " arm_video_fence_max_ns=" << arm_video_fence_max_ns_
               << " arm_video_scanlines=" << arm_video_scanlines_
               << " arm_video_scanline_total_ns="
               << arm_video_scanline_total_ns_
               << " arm_video_scanline_max_ns=" << arm_video_scanline_max_ns_
               << " arm_video_cache_lines=" << arm_video_cache_lines_
               << " arm_video_cache_hits_a=" << arm_video_cache_hits_a_
               << " arm_video_cache_hits_b=" << arm_video_cache_hits_b_
               << " arm_video_cache_double_hits="
               << arm_video_cache_double_hits_
               << " renderer_scanlines=" << renderer_profile.Scanlines
               << " renderer_scanline_total_ns="
               << renderer_profile.ScanlineTotalNs
               << " renderer_output3d_ns=" << renderer_profile.Output3DNs
               << " renderer_cache_decision_ns="
               << renderer_profile.CacheDecisionNs
               << " renderer_engine_a_ns=" << renderer_profile.EngineANs
               << " renderer_engine_b_ns=" << renderer_profile.EngineBNs
               << " renderer_engine_b_pixel_lines="
               << renderer_profile.EngineBPixelLines
               << " renderer_engine_b_sprite_lines="
               << renderer_profile.EngineBSpriteLines
               << " engine_b_copied_bytes=" << engine_b_copied_bytes_
               << " engine_b_policy_epoch=" << policy_epoch_
               << " engine_b_pixels_enabled=" << engine_b_pixels_enabled_
               << " matched_engine_a_only=" << matched_engine_a_only_
               << " renderer_composite_a_ns="
               << renderer_profile.CompositeANs
               << " renderer_composite_b_ns="
               << renderer_profile.CompositeBNs
               << " renderer_cache_commit_ns="
               << renderer_profile.CacheCommitNs
               << " renderer_sprites_a_ns="
               << renderer_profile.SpritesANs
               << " renderer_sprites_b_ns="
               << renderer_profile.SpritesBNs
               << " renderer_parallel_wait_ns="
               << renderer_profile.ParallelWaitNs
               << " renderer_parallel_wait_max_ns="
               << renderer_profile.ParallelWaitMaxNs
               << " renderer_parallel_tasks="
               << renderer_profile.ParallelTasks
               << " renderer_parallel_worker_sleeps="
               << renderer_profile.ParallelWorkerSleeps
               << " renderer_parallel_spin_completions="
               << renderer_profile.ParallelSpinCompletions
               << " renderer_parallel_sleep_fallbacks="
               << renderer_profile.ParallelSleepFallbacks
               << " renderer_engine_b_max_ns="
               << renderer_profile.EngineBMaxNs
               << " renderer_sprites_b_max_ns="
               << renderer_profile.SpritesBMaxNs
               << " renderer_composite_fast_a="
               << renderer_profile.CompositeFastLines[0]
               << " renderer_composite_fast_b="
               << renderer_profile.CompositeFastLines[1]
               << " renderer_composite_mixed_a="
               << renderer_profile.CompositeMixedLines[0]
               << " renderer_composite_mixed_b="
               << renderer_profile.CompositeMixedLines[1]
               << " renderer_composite_slow_a="
               << renderer_profile.CompositeSlowLines[0]
               << " renderer_composite_slow_b="
               << renderer_profile.CompositeSlowLines[1]
               << " renderer_3d_frames="
               << renderer_profile.ThreeDFrames
               << " renderer_3d_identical_frames="
               << renderer_profile.ThreeDIdenticalFrames
               << " renderer_3d_coherence_ns="
               << renderer_profile.ThreeDCoherenceNs
               << " renderer_3d_clear_ns="
               << renderer_profile.ThreeDClearNs
               << " renderer_3d_setup_ns="
               << renderer_profile.ThreeDSetupNs
               << " renderer_3d_raster_ns="
               << renderer_profile.ThreeDRasterNs
               << " renderer_3d_final_pass_ns="
               << renderer_profile.ThreeDFinalPassNs
               << " renderer_3d_parallel_frames="
               << renderer_profile.ThreeDParallelFrames
               << " renderer_3d_primary_raster_ns="
               << renderer_profile.ThreeDPrimaryRasterNs
               << " renderer_3d_secondary_raster_ns="
               << renderer_profile.ThreeDSecondaryRasterNs
               << " renderer_3d_parallel_join_ns="
               << renderer_profile.ThreeDParallelJoinNs
               << " renderer_3d_adaptive_frames="
               << renderer_profile.ThreeDAdaptiveFrames
               << " renderer_3d_adaptive_primary_permille_total="
               << renderer_profile.ThreeDAdaptivePrimaryPermilleTotal
               << " renderer_3d_adaptive_primary_permille_min="
               << renderer_profile.ThreeDAdaptivePrimaryPermilleMin
               << " renderer_3d_adaptive_primary_permille_max="
               << renderer_profile.ThreeDAdaptivePrimaryPermilleMax
               << " renderer_3d_adaptive_split_line_total="
               << renderer_profile.ThreeDAdaptiveSplitLineTotal
               << " renderer_3d_adaptive_split_line_min="
               << renderer_profile.ThreeDAdaptiveSplitLineMin
               << " renderer_3d_adaptive_split_line_max="
               << renderer_profile.ThreeDAdaptiveSplitLineMax
               << " renderer_3d_band_queue_frames="
               << renderer_profile.ThreeDBandQueueFrames
               << " renderer_3d_band_queue_jobs="
               << renderer_profile.ThreeDBandQueueJobs
               << " renderer_3d_band_queue_advanced_scanlines="
               << renderer_profile.ThreeDBandQueueAdvancedScanlines
               << " renderer_3d_band_queue_shadow_fallback_frames="
               << renderer_profile.ThreeDBandQueueShadowFallbackFrames
               << " renderer_3d_x_partition_frames="
               << renderer_profile.ThreeDXPartitionFrames
               << " renderer_3d_x_partition_split_total="
               << renderer_profile.ThreeDXPartitionSplitTotal
               << " renderer_3d_x_partition_split_min="
               << renderer_profile.ThreeDXPartitionSplitMin
               << " renderer_3d_x_partition_split_max="
               << renderer_profile.ThreeDXPartitionSplitMax
               << " renderer_3d_raster_cancel_requests="
               << renderer_profile.ThreeDRasterCancelRequests
               << " renderer_3d_raster_canceled_frames="
               << renderer_profile.ThreeDRasterCanceledFrames
               << " renderer_3d_raster_recovery_frames="
               << renderer_profile.ThreeDRasterRecoveryFrames
               << " renderer_3d_polygon_frames="
               << renderer_profile.ThreeDPolygonFrames
               << " renderer_3d_polygons="
               << renderer_profile.ThreeDPolygons
               << " renderer_3d_polygon_scanlines="
               << renderer_profile.ThreeDPolygonScanlines
               << " renderer_3d_max_polygons="
               << renderer_profile.ThreeDMaxPolygons
               << " renderer_3d_scheduled_polygon_frames="
               << renderer_profile.ThreeDScheduledPolygonFrames;
        for (std::size_t mode = 0; mode < 4; ++mode) {
            output << " renderer_3d_mode_" << mode << "_polygons="
                   << renderer_profile.ThreeDModePolygons[mode]
                   << " renderer_3d_mode_" << mode << "_scanlines="
                   << renderer_profile.ThreeDModeScanlines[mode];
        }
        for (std::size_t format = 0; format < 8; ++format) {
            output << " renderer_3d_texture_" << format << "_polygons="
                   << renderer_profile.ThreeDTextureFormatPolygons[format]
                   << " renderer_3d_texture_" << format << "_scanlines="
                   << renderer_profile.ThreeDTextureFormatScanlines[format];
        }
        for (std::size_t mode = 0; mode < 4; ++mode) {
            output << " renderer_3d_blend_" << mode << "_polygons="
                   << renderer_profile.ThreeDBlendModePolygons[mode]
                   << " renderer_3d_blend_" << mode << "_scanlines="
                   << renderer_profile.ThreeDBlendModeScanlines[mode]
                   << " renderer_3d_depth_" << mode << "_polygons="
                   << renderer_profile.ThreeDDepthModePolygons[mode]
                   << " renderer_3d_depth_" << mode << "_scanlines="
                   << renderer_profile.ThreeDDepthModeScanlines[mode];
        }
        output << " renderer_3d_cached_modulate_polygons="
               << renderer_profile.ThreeDCachedModulatePolygons
               << " renderer_3d_cached_modulate_scanlines="
               << renderer_profile.ThreeDCachedModulateScanlines
               << " renderer_3d_antialias_polygons="
               << renderer_profile.ThreeDAntiAliasPolygons
               << " renderer_3d_edge_marking_polygons="
               << renderer_profile.ThreeDEdgeMarkingPolygons
               << " renderer_3d_fog_polygons="
               << renderer_profile.ThreeDFogPolygons
               << " render_skips="
               << replay_render_skips_.load(std::memory_order_relaxed)
               << " frame_render_admissions="
               << frame_render_admissions_.load(std::memory_order_relaxed)
               << " frame_render_local_fence_overlap="
               << frame_render_local_fence_overlap_.load(
                      std::memory_order_relaxed)
               << " frame_render_shared_fence_overlap="
               << frame_render_shared_fence_overlap_.load(
                      std::memory_order_relaxed)
               << " frame_drop_local_fence="
               << frame_drop_local_fence_.load(std::memory_order_relaxed)
               << " frame_drop_shared_fence="
               << frame_drop_shared_fence_.load(std::memory_order_relaxed)
               << " frame_drop_replay_budget="
               << frame_drop_replay_budget_.load(
                      std::memory_order_relaxed)
               << " geometry_discard_frames="
               << replay_geometry_discard_frames_
               << " engine_b_forced_refreshes="
               << engine_b_forced_refreshes_
               << " geometry_discard_vertices="
               << nds_->GPU.GPU3D.ExternalDiscardedVertices
               << " arm_render_finishes="
               << arm_render_finishes_.load(std::memory_order_relaxed)
               << " arm_render_finish_total_ns="
               << arm_render_finish_total_ns_.load(std::memory_order_relaxed)
               << " arm_render_finish_max_ns="
               << arm_render_finish_max_ns_.load(std::memory_order_relaxed)
               << " arm_render_cancel_requests="
               << arm_render_cancel_requests_.load(
                      std::memory_order_relaxed)
               << " arm_render_cancellations="
               << arm_render_cancellations_.load(
                      std::memory_order_relaxed)
               << " arm_render_copies="
               << arm_render_copies_.load(std::memory_order_relaxed)
               << " arm_render_copy_total_ns="
               << arm_render_copy_total_ns_.load(std::memory_order_relaxed)
               << " arm_render_copy_max_ns="
               << arm_render_copy_max_ns_.load(std::memory_order_relaxed)
               << " identical_plane_republications="
               << identical_plane_republications_.load(
                      std::memory_order_relaxed)
               << " publication_queue_replacements="
               << publication_queue_replacements_.load(
                      std::memory_order_relaxed)
               << " publication_queue_high_water="
               << publication_queue_high_water_.load(
                      std::memory_order_relaxed)
               << " plane_publications="
               << plane_publications_.load(std::memory_order_relaxed)
               << " plane_publication_total_ns="
               << plane_publication_total_ns_.load(std::memory_order_relaxed)
               << " plane_publication_max_ns="
               << plane_publication_max_ns_.load(std::memory_order_relaxed)
               << " plane_publication_ack_waits="
               << plane_publication_ack_waits_.load(
                      std::memory_order_relaxed)
               << " plane_publication_ack_wait_total_ns="
               << plane_publication_ack_wait_total_ns_.load(
                      std::memory_order_relaxed)
               << " plane_publication_ack_wait_max_ns="
               << plane_publication_ack_wait_max_ns_.load(
                      std::memory_order_relaxed)
               << " plane_publication_wait_polls="
               << plane_publication_wait_polls_.load(
                      std::memory_order_relaxed)
               << " direct_plane_publications="
               << direct_plane_publications_.load(
                      std::memory_order_relaxed)
               << " direct_plane_publication_total_ns="
               << direct_plane_publication_total_ns_.load(
                      std::memory_order_relaxed)
               << " direct_plane_publication_max_ns="
               << direct_plane_publication_max_ns_.load(
                      std::memory_order_relaxed)
               << " direct_plane_publication_fallbacks="
               << direct_plane_publication_fallbacks_.load(
                      std::memory_order_relaxed)
               << " power_control9=" << nds_->PowerControl9
               << " screen_swap=" << (nds_->GPU.ScreenSwap ? 1 : 0)
               << " gpu2d_a_enabled="
               << (nds_->GPU.GPU2D_A.Enabled ? 1 : 0)
               << " gpu2d_a_forced_blank="
               << static_cast<unsigned>(nds_->GPU.GPU2D_A.ForcedBlank)
               << " gpu2d_a_dispcnt=" << nds_->GPU.GPU2D_A.DispCnt
               << " gpu2d_b_enabled="
               << (nds_->GPU.GPU2D_B.Enabled ? 1 : 0)
               << " gpu2d_b_forced_blank="
               << static_cast<unsigned>(nds_->GPU.GPU2D_B.ForcedBlank)
               << " gpu2d_b_dispcnt=" << nds_->GPU.GPU2D_B.DispCnt
               << " gpu2d_b_dispcnt_writes="
               << arm_video_engine_b_dispcnt_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_low_writes="
               << arm_video_engine_b_dispcnt_low_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_high_writes="
               << arm_video_engine_b_dispcnt_high_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_word_writes="
               << arm_video_engine_b_dispcnt_word_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_nonzero_writes="
               << arm_video_engine_b_dispcnt_nonzero_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_display_mode_writes="
               << arm_video_engine_b_display_mode_writes_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_value_or="
               << arm_video_engine_b_dispcnt_value_or_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_last_address="
               << arm_video_engine_b_dispcnt_last_address_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_last_value="
               << arm_video_engine_b_dispcnt_last_value_.load(
                      std::memory_order_relaxed)
               << " gpu2d_b_dispcnt_last_bytes="
               << arm_video_engine_b_dispcnt_last_bytes_.load(
                      std::memory_order_relaxed)
               << " frames_rendered="
               << frames_rendered_.load(std::memory_order_relaxed)
               << " frames_published="
               << frames_published_.load(std::memory_order_relaxed);
        for (std::size_t command = 0;
             command < replay_gx_command_counts_.size(); ++command) {
            if (replay_gx_command_counts_[command] == 0) continue;
            output << " gx_command_" << command << '='
                   << replay_gx_command_counts_[command];
        }
        for (std::size_t index = 0;
             index < arm_video_engine_b_dispcnt_transition_count_; ++index) {
            output << " gpu2d_b_dispcnt_transition_" << index << '='
                   << arm_video_engine_b_dispcnt_transition_values_[index]
                   << ':'
                   << arm_video_engine_b_dispcnt_transition_frames_[index]
                   << ':'
                   << arm_video_engine_b_dispcnt_transition_lines_[index]
                   << ':'
                   << arm_video_engine_b_dispcnt_transition_addresses_[index]
                   << ':'
                   << arm_video_engine_b_dispcnt_transition_write_values_[index]
                   << ':'
                   << arm_video_engine_b_dispcnt_transition_bytes_[index];
        }
        output << '\n';
        const auto contents = output.str();
        // Keep the private timing record below Kickstart's 64 KiB file cap.
        // It replaces one file at session end; it never grows the service log.
        if (timing_profile_only_ && contents.size() > 60000) return;
        std::string temporary =
            std::string(PipelineProfilePath) + ".tmp.XXXXXX";
        std::vector<char> temporary_name(temporary.begin(), temporary.end());
        temporary_name.push_back('\0');
        const int fd = mkstemp(temporary_name.data());
        if (fd < 0) return;
        bool ok = write_all(
            fd, reinterpret_cast<const std::byte*>(contents.data()),
            contents.size());
        if (ok) ok = fsync(fd) == 0;
        if (close(fd) != 0) ok = false;
        if (ok)
            ok = rename(temporary_name.data(), PipelineProfilePath) == 0;
        if (!ok) unlink(temporary_name.data());
        if (ok && !timing_profile_only_) std::cout << contents << std::flush;
    }

    PollResult finish_frame_event()
    {
        const auto disposition = frame_disposition();
        if (disposition == FrameDisposition::Fault) return PollResult::Fault;
        if (disposition != FrameDisposition::Render)
            return fail_result(
                FaultBadFrame, "frame fence changed during rendering");
        if (!plane_visibility_filter_.publish(
                pending_frame_has_alpha_,
                pending_frame_expected_alpha_)) {
            frame_pending_ = false;
            return PollResult::Applied;
        }
        if (!publisher_.publish(
                session_, pending_frame_number_, native_frame_.data()))
            return fail_result(FaultBadFrame, "3D plane publication failed");
        frames_published_.fetch_add(1, std::memory_order_relaxed);
        frame_pending_ = false;
        return PollResult::Applied;
    }

    PollResult acknowledge_terminal_packet()
    {
        if (!shared_session_current(true))
            return fail_result(
                FaultBadSession,
                "H3D1 changed before frame packet acknowledgement");
        if (!consumer_.acknowledge())
            return consumer_fault_result(
                "frame packet acknowledgement failed");
        packet_pending_ = false;
        if (packet_saw_swap_) frame_activity_.submitted();
        packet_saw_swap_ = false;
        ++packets_applied_;
        return PollResult::Applied;
    }

    bool packet_backlog_after(
        std::uint32_t acknowledged_sequence, std::uint32_t& backlog)
    {
        std::uint32_t producer = 0;
        if (!nds4mister::h3d::load_counter(
                &header_.producer_sequence,
                &header_.producer_sequence_reserved, producer))
            return fail(FaultBadFrame, "invalid producer fence after ACK");
        if (producer < acknowledged_sequence ||
            producer - acknowledged_sequence > frame_packet::SlotCount)
            return fail(FaultBadFrame, "invalid packet backlog after ACK");
        backlog = producer - acknowledged_sequence;
        return true;
    }

    bool retain_texture_record(const frame_packet::Record& record)
    {
        if (texture_trace_path_.empty() ||
            !frame_packet::diagnostic_record_selected(record))
            return true;
        if (frame_packet::record_kind(record) ==
            frame_packet::RecordKind::GxPacked) {
            for (std::size_t index = 0; index < 3; ++index) {
                const auto command =
                    frame_packet::unpack_gx_command(record, index);
                if (!frame_packet::diagnostic_record_selected(command))
                    continue;
                texture_trace_records_.push_back(command);
                texture_trace_state_ =
                    frame_packet::diagnostic_crc32c_update(
                        texture_trace_state_, command);
            }
            return true;
        }
        texture_trace_records_.push_back(record);
        texture_trace_state_ = frame_packet::diagnostic_crc32c_update(
            texture_trace_state_, record);
        return true;
    }

    bool texture_record_fits(const frame_packet::Record& record)
    {
        if (texture_trace_path_.empty())
            return true;
        const auto added = frame_packet::diagnostic_selected_count(record);
        if (added == 0 ||
            added <= MaxTextureTraceRecords -
                std::min(
                    texture_trace_records_.size(), MaxTextureTraceRecords))
            return true;
        return fail(
            FaultBadEvent, "texture round-trip trace exceeded its bound");
    }

    bool texture_trace_matches_verifier()
    {
        if (texture_trace_path_.empty()) return true;
        if (texture_trace_records_.size() !=
                consumer_.verified_selected_count() ||
            frame_packet::diagnostic_crc32c_finalize(texture_trace_state_) !=
                consumer_.verified_crc32c())
            return fail(
                FaultBadEvent,
                "texture round-trip trace disagrees with verified H3V1 data");
        return true;
    }

    void complete_texture_trace()
    {
        if (texture_trace_path_.empty()) return;
        completed_texture_trace_.swap(texture_trace_records_);
        texture_trace_records_.clear();
        completed_trace_session_ = session_;
        completed_trace_sequence_ = packet_header_.packet_sequence;
        completed_trace_frame_ = packet_header_.frame;
        completed_trace_count_ = consumer_.verified_selected_count();
        completed_trace_crc32c_ = consumer_.verified_crc32c();
        completed_trace_valid_ = true;
        texture_trace_state_ = frame_packet::DiagnosticCrcInitial;
    }

    static void store_le16(std::byte* output, std::uint16_t value)
    {
        output[0] = static_cast<std::byte>(value & 0xffu);
        output[1] = static_cast<std::byte>((value >> 8) & 0xffu);
    }

    static void store_le32(std::byte* output, std::uint32_t value)
    {
        for (unsigned byte = 0; byte < 4; ++byte)
            output[byte] =
                static_cast<std::byte>((value >> (byte * 8)) & 0xffu);
    }

    static bool write_all(int fd, const std::byte* data, std::size_t bytes)
    {
        while (bytes != 0) {
            const auto written = ::write(fd, data, bytes);
            if (written < 0) {
                if (errno == EINTR) continue;
                return false;
            }
            if (written == 0) return false;
            data += static_cast<std::size_t>(written);
            bytes -= static_cast<std::size_t>(written);
        }
        return true;
    }

    void write_texture_trace_dump() noexcept
    {
        if (texture_trace_path_.empty() || !completed_trace_valid_) return;
        try {
            constexpr std::uint32_t TraceMagic = 0x31543348u; // H3T1
            constexpr std::uint16_t TraceVersion = 1;
            constexpr std::uint16_t TraceHeaderBytes = 64;
            std::array<std::byte, TraceHeaderBytes> header{};
            store_le32(header.data() + 0, TraceMagic);
            store_le16(header.data() + 4, TraceVersion);
            store_le16(header.data() + 6, TraceHeaderBytes);
            store_le32(header.data() + 8, completed_trace_session_);
            store_le32(header.data() + 12, completed_trace_sequence_);
            store_le32(header.data() + 16, completed_trace_frame_);
            store_le32(header.data() + 20, completed_trace_count_);
            store_le32(header.data() + 24, completed_trace_crc32c_);
            const auto payload_bytes = static_cast<std::uint32_t>(
                completed_texture_trace_.size() *
                frame_packet::RecordBytes);
            store_le32(header.data() + 28, payload_bytes);
            store_le32(
                header.data() + 32,
                static_cast<std::uint32_t>(frame_packet::RecordBytes));

            std::string temporary = texture_trace_path_ + ".tmp.XXXXXX";
            std::vector<char> temporary_name(
                temporary.begin(), temporary.end());
            temporary_name.push_back('\0');
            int fd = mkstemp(temporary_name.data());
            if (fd < 0) return;
            bool ok = write_all(fd, header.data(), header.size());
            std::array<std::byte, frame_packet::RecordBytes> encoded{};
            for (const auto& record : completed_texture_trace_) {
                store_le32(encoded.data() + 0, record.metadata);
                store_le32(encoded.data() + 4, record.address_or_aux);
                store_le32(
                    encoded.data() + 8,
                    static_cast<std::uint32_t>(record.data));
                store_le32(
                    encoded.data() + 12,
                    static_cast<std::uint32_t>(record.data >> 32));
                if (ok) ok = write_all(fd, encoded.data(), encoded.size());
            }
            if (ok) ok = fsync(fd) == 0;
            if (close(fd) != 0) ok = false;
            if (ok)
                ok = rename(
                    temporary_name.data(), texture_trace_path_.c_str()) == 0;
            if (!ok) {
                unlink(temporary_name.data());
                return;
            }
            std::ostringstream summary;
            summary << "H3D_TEXTURE_ROUNDTRIP path=" << texture_trace_path_
                    << " session=" << completed_trace_session_
                    << " terminal_seq=" << completed_trace_sequence_
                    << " frame=" << completed_trace_frame_
                    << " selected_count=" << completed_trace_count_
                    << " crc32c=0x";
            summary.setf(std::ios::hex, std::ios::basefield);
            summary.width(8);
            summary.fill('0');
            summary << completed_trace_crc32c_;
            summary.setf(std::ios::dec, std::ios::basefield);
            summary << " payload_bytes=" << payload_bytes;
            std::cout << summary.str() << '\n';
        } catch (...) {
            // Destruction and quiesce ownership must never be delayed or
            // converted into an exception by an optional diagnostic dump.
        }
    }

    std::byte* mapping_ = nullptr;
    std::byte* publication_mapping_ = nullptr;
    bool separate_publication_mapping_ = false;
    Header& header_;
    frame_packet::Consumer consumer_;
    nds4mister::crash::CausalTimeline* timeline_ = nullptr;
    std::uint32_t timeline_input_lcd_=0, timeline_input_line_=0;
    std::uint32_t timeline_replay_sequence_=0, timeline_replay_lcd_=0, timeline_replay_line_=0;
    PlanePublisher publisher_;
    nds4mister::h3d::FullFramePublisher full_frame_publisher_;
    nds4mister::fps::Publisher frame_activity_;
    nds4mister::ArmVideoShadow arm_video_shadow_;
    std::unique_ptr<melonDS::NDS> nds_;
    PlaneBuffer native_frame_ {};
    std::unique_ptr<FullVideoBuffer[]> arm_video_frames_ {
        new FullVideoBuffer[ArmVideoBufferCount] {}};
    std::array<melonDS::SoftRenderer::RowIds, ArmVideoBufferCount> bottom_ids_ {};
    std::array<std::chrono::steady_clock::time_point, ArmVideoBufferCount> pacing_ready_at_ {};
    std::chrono::steady_clock::time_point pacing_draw_started_ {};
    bool pacing_trace_enabled_ = false;
    std::array<FullVideoScrollLines, ArmVideoBufferCount>
        arm_video_render_xpos_ {};
    std::array<bool, ArmVideoBufferCount> arm_video_screen_swap_ {};
    std::unique_ptr<PlaneBuffer[]> publication_frames_ {
        new PlaneBuffer[PublicationBufferCount] {}};
    std::array<std::unique_ptr<PlaneBuffer>, PublicationBufferCount>
        publication_engine_b_frames_ = [] {
            std::array<std::unique_ptr<PlaneBuffer>, PublicationBufferCount>
                buffers;
            for (auto& buffer : buffers)
                buffer = std::make_unique<PlaneBuffer>();
            return buffers;
        }();
    std::unique_ptr<PlaneBuffer> engine_b_publication_snapshot_ {
        new PlaneBuffer {}};
    std::array<std::uint32_t, PublicationBufferCount>
        publication_frame_numbers_ {};
    std::array<bool, PublicationBufferCount> publication_frame_has_alpha_ {};
    std::array<bool, PublicationBufferCount>
        publication_frame_expected_alpha_ {};
    std::array<bool, PublicationBufferCount>
        publication_frame_visibility_preapproved_ {};
    std::array<bool, PublicationBufferCount>
        publication_frame_reuses_plane_ {};
    std::array<bool, PublicationBufferCount>
        publication_frame_has_engine_b_ {};
    std::array<bool, PublicationBufferCount>
        publication_frame_engine_b_screen_ {};
    std::array<std::uint32_t, PublicationBufferCount>
        publication_frame_engine_b_number_ {};
    std::array<std::uint64_t, PublicationBufferCount>
        publication_frame_generations_ {};
    std::array<PlaneSample, PublicationBufferCount>
        publication_frame_samples_ {};
    mutable std::mutex publication_mutex_;
    std::mutex publisher_call_mutex_;
    std::condition_variable publication_cv_;
    std::thread publication_worker_;
    std::atomic<bool> publication_worker_fault_ {false};
    std::atomic<std::uint64_t> frames_published_ {0};
    std::string publication_worker_error_;
    int publication_active_index_ = -1;
    int publication_filling_index_ = -1;
    std::array<int, PublicationBufferCount> publication_queue_ {};
    std::size_t publication_queue_read_index_ = 0;
    std::size_t publication_queue_write_index_ = 0;
    std::size_t publication_queue_count_ = 0;
    bool publication_stop_ = false;
    bool asynchronous_plane_publication_ = false;
    bool plane_stats_enabled_ = false;
    bool full_video_stats_enabled_ = false;
    bool black_event_trace_enabled_ = false;
    unsigned black_event_poll_count_ = 0;
    nds4mister::replay::NearBlackEventGate black_event_gate_;
    bool arm_video_render_shadow_ = false;
    bool matched_display_test_ = false;
    std::array<std::uint32_t, 2> golden_sun_last_capture_ {};
    using UnovaBitmap = std::array<std::uint16_t, PlanePixels>;
    bool unova_backdrop_enabled_ = false;
    std::unique_ptr<UnovaBitmap> unova_backdrop_;
    unsigned unova_capture_age_ = 0;
    bool unova_filter_mapped_ = false;
    using GoldenSunBitmap = std::array<std::uint16_t, PlanePixels>;
    std::unique_ptr<GoldenSunBitmap> golden_sun_backdrop_;
    std::deque<int> golden_sun_swap_cameras_;
    int golden_sun_render_camera_ = -1;
    using GoldenSunHud = nds4mister::replay::GoldenSunHud;
    std::unique_ptr<GoldenSunHud> golden_sun_hud_;
    unsigned golden_sun_capture_scene_ = 0;
    unsigned golden_sun_scene_marker_ = 0;
    std::uint32_t golden_sun_marker_frame_ = 0;
    bool ffiii_display_ = false;
    bool draw_position_reuse_ = false;
    bool pinball_2d_ = false;
    bool strange_journey_profile_ = false;
    // Indexed by the capture destination, C or D, in the dual-camera field.
    std::array<std::uint32_t, 2> last_field_capture_ {};
    std::array<std::uint32_t, 2> last_spirit_capture_ {};
    std::array<std::uint32_t, 2> last_kart_capture_ {};
    bool infinite_space_priority_ = false;
    bool quest_field_captures_ = false;
    bool window_row_reuse_ = false;
    bool field_hash_ = false;
    bool column_runs_ = false;
    bool cabin_views_ = false;
    bool inactive_blend_ = false;
    bool material_vector_ = false;
    bool player_four_ = false;
    bool bg_palette_ = false;
    MatrixReplyBurst nsmb_replies_;
    FieldReplyPoll field_reply_;
    bool short_field_poll_ = false;
    bool white_pending_ = false;
    std::uint32_t last_upper_polygons_ = 0;
    bool direct_field_cache_ = false;
    bool vector_w_depth_ = false;
    bool occluded_spans_ = false;
    bool linear_color_spans_ = false;
    bool summon_hud_ = false;
    FieldLists field_lists_;
    std::unique_ptr<FieldLists> bones_;
    phantom_geo::Models phantom_models_;
    bool field_vertices_ = false;
    bool linked_field_models_ = false;
    bool soulsilver_ = false;
    bool colored_quads_ = false;
    bool fixed_w_clip_reject_ = false;
    bool lunar_knights_ = false;
    bool row_depth_rectangles_ = false;
    bool cop_street_renderer_ = false;
    std::optional<melonDS::RendererSettings> golden_sun_dual_settings_;
    bool golden_sun_capture_only_ = false;
    bool nino_renderer_ = false;
    bool radiant_capture_ = false;
    std::uint32_t radiant_finishing_capture_ = 0;
    bool golden_sun_display_ = false;
    std::unique_ptr<FullVideoBuffer> golden_sun_screens_;
    std::array<bool, 2> golden_sun_valid_ {};
    std::uint32_t matched_packet_limit_ = 4;
    bool matched_upload_cpu0_ = false;
    bool matched_reuse_3d_ = false;
    std::uint32_t matched_3d_trace_flags_ = 0;
    std::uint64_t matched_3d_revision_ = 0;
    bool matched_3d_revision_valid_ = false;
    unsigned short_reply_limit_ = 0;
    bool scoped_query_priority_ = false;
    // Opt-in: remove only the cadence ceiling, retaining line-zero admission.
    bool matched_full_rate_ = false;
    bool matched_recovery_skip_enabled_ = false;
    bool integral_texture_spans_ = false;
    bool dawn_damage_probe_ = false;
    bool sprite_spans_without_aa_ = false;
#ifdef NDS4MISTER_GEOMETRY_REPEAT_OBSERVER
    nds4mister::replay::GeometrySubmissionObserver geometry_observer_;
    void dump_geometry_observer() const {
        const auto& c = geometry_observer_.counts;
        if (c.submissions == 0) return;
        std::fprintf(stderr, "H3D_GEOMETRY_REPEAT submissions=%llu compared=%llu identical=%llu commands=%llu identical_commands=%llu overflow=%llu\n",
            (unsigned long long)c.submissions, (unsigned long long)c.compared,
            (unsigned long long)c.identical, (unsigned long long)c.commands,
            (unsigned long long)c.identical_commands, (unsigned long long)c.overflow);
    }
    void observe_geometry_command(std::uint8_t command, std::uint32_t data) {
        if (geometry_observer_.command(command, data) &&
            geometry_observer_.counts.submissions % 64 == 0)
            dump_geometry_observer();
    }
#endif
    bool sprite_raster_spans_ = false;
    // Does not select the service's Castlevania VRAM-write specializations.
    bool raster_only_sprite_spans_ = false;
    // Private regional experiment: no service VRAM or prepared-2D policy.
    bool raster_only_integral_texture_spans_ = false;
    bool regional_vram_replay_ = false;
    bool lighting_result_reuse_ = false;
    bool paired_texcoords_ = false;
    bool texture_range_hash_reuse_ = false;
    bool compressed_palette_range_ = false;
    bool texture_opacity_ = false;
    bool ncolor8_palette_expansion_ = false;
    bool rectangle_texture_x_ = false;
    bool background_row_reuse_ = false;
    bool paired_a_cache_ = false;
    bool solid_spans_ = false;
    bool approximate_factors_ = false;
    std::unique_ptr<nds4mister::replay::MkdsBUpdateBatch> mkds_b_batch_;
    bool mkds_shadow_omission_ = false;
    bool opaque_3d_seed_ = false;
    bool zero_brightness_ = false;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    bool fmv_receiver_enabled_ = false;
#endif
    nds4mister::replay::MatchedDisplayRecovery matched_recovery_pacer_;
    std::uint32_t matched_next_line_ = 0;
    bool asynchronous_arm_video_replay_ = false;
    bool pipeline_profile_enabled_ = false;
#ifdef NDS4MISTER_FMV_DIAGNOSTIC
    const bool fmv_trace_enabled_ = std::getenv("NDS4MISTER_FMV_TRACE") != nullptr;
    std::vector<std::array<std::uint64_t, 16>> fmv_rows_;
#endif
    bool timing_profile_only_ = false;
    bool bind_hps_worker_cores_ = false;
    bool direct_plane_publication_ = false;
    bool direct_full_video_output_ = true;
    bool arm_video_engine_b_only_ = false;
    bool matched_engine_a_only_ = false;
    bool engine_b_pixels_enabled_ = false;
    std::uint32_t policy_epoch_ = 0;
    session_policy::Block policy_ {};
    std::uint64_t engine_b_copied_bytes_ = 0;
    EngineBRefreshPacer engine_b_refresh_pacer_;
    std::uint64_t engine_b_forced_refreshes_ = 0;
    nds4mister::crash::FpgaRuntimeTelemetry* runtime_telemetry_ = nullptr;
    bool arm_video_phase_started_ = false;
    bool arm_video_renderer_started_ = false;
    bool arm_video_render_in_flight_ = false;
    bool arm_video_render_this_frame_ = false;
    std::uint32_t arm_video_skipped_frames_ = 0;
    bool arm_video_frame_ready_ = false;
    std::uint32_t arm_video_frame_ = 0;
    int arm_video_completed_index_ = -1;
    std::uint32_t arm_video_sparse_frame_ = 0;
    int arm_video_sparse_last_line_ = -1;
    // Late forced-blank recovery (see apply_full_video_phase). The full-video
    // path's most recent composed LCD line, which engines set forced blank
    // during the preceding VBlank, and the line-zero phases held back.
    static constexpr std::uint32_t LateBlankHoldLines = 64;
    int arm_video_last_line_ = -1;
    bool late_blank_armed_[2] = {false, false};
    bool late_blank_hold_ = false;
    std::vector<frame_packet::Record> late_blank_held_;
    std::uint64_t late_blank_releases_ = 0;
    std::mutex engine_b_mutex_;
    std::unique_ptr<PlaneBuffer> engine_b_render_frame_ {
        new PlaneBuffer {}};
    std::unique_ptr<PlaneBuffer> engine_b_latest_frame_ {
        new PlaneBuffer {}};
    bool engine_b_latest_ready_ = false;
    bool engine_b_latest_screen_ = false;
    std::uint32_t engine_b_latest_frame_number_ = 0;
    std::atomic<bool> frame_publication_fence_active_ {false};
    bool arm_render_pending_ = false;
    bool arm_render_cancel_cooldown_ = false;
    bool arm_render_expected_alpha_ = false;
    CatchupVisibilityTaint::Generation arm_render_visibility_generation_ = 0;
    std::uint32_t arm_render_sequence_ = 0;
    std::uint32_t arm_render_polygon_count_ = 0;
    PlaneVisibilityFilter plane_visibility_filter_;
    std::uint32_t arm_render_frame_ = 0;
    std::uint32_t session_ = 0;
    std::uint32_t pending_frame_number_ = 0;
    bool pending_frame_has_alpha_ = false;
    bool pending_frame_expected_alpha_ = false;
    std::uint64_t completed_plane_generation_ = 0;
    std::uint16_t completed_plane_scroll_ = 0;
    std::atomic<std::uint64_t> published_plane_generation_ {0};
    std::uint64_t last_timestamp_ = 0;
    std::uint32_t heartbeat_ = 0;
    std::uint32_t heartbeat_poll_count_ = 0;
    std::uint64_t events_applied_ = 0;
    std::uint64_t packets_applied_ = 0;
    std::atomic<std::uint64_t> frames_rendered_ {0};
    std::array<PlaneSample, 512> plane_samples_ {};
    std::size_t plane_sample_count_ = 0;
    std::atomic<bool> plane_samples_dumped_ {false};
    std::array<FullVideoSample, 128> full_video_samples_ {};
    std::uint64_t full_video_sample_total_ = 0;
    std::uint64_t packet_timestamp_ = 0;
#if NDS4MISTER_LOGIC_MARKERS
    std::unique_ptr<nds4mister::perf::LogicMarkerCapture> logic_capture_;
#endif
    // One replay producer, one intake consumer. The release/acquire
    // exchange transfers exclusive ownership in both directions.
    bool kart_on_demand_ = false;
    unsigned kart_pending_ = 0, kart_tail_ = 0;
    std::atomic<bool> kart_seed_ready_ {false};
    unsigned kart_seed_id_ = 0;
    nds4mister::replay::GxMatrixPrefix kart_seed_;
    unsigned matrix_prefix_mode_ = 0;
    nds4mister::replay::GxMatrixPrefix matrix_prefix_;
    const gx_readback::Snapshot* active_prefix_snapshot_ = nullptr;
    bool active_prefix_published_ = false;
    unsigned active_kart_credit_ = 0;
    std::uint64_t matrix_prefix_verified_ = 0, matrix_prefix_published_ = 0;
    std::uint64_t matrix_prefix_reply_samples_ = 0;
    std::uint64_t matrix_prefix_reply_total_ns_ = 0, matrix_prefix_reply_max_ns_ = 0;
    std::chrono::steady_clock::time_point active_readback_received_ {};
    std::uint64_t readback_replies_ = 0, readback_busy_replies_ = 0;
    std::uint64_t readback_reply_total_ns_ = 0, readback_reply_max_ns_ = 0;
    std::uint64_t readback_queue_samples_ = 0;
    std::uint64_t readback_queue_total_ns_ = 0, readback_queue_max_ns_ = 0;
    std::array<std::uint64_t, 8> readback_queue_histogram_ {};
    // The 128-command experiment cut Run() call count by 44%, but increased
    // total geometry time and did not improve rendered or published FPS.
    // Retain the measured-safe lower batching latency.
    // No emulator consumer can observe state inside one contiguous normalized
    // GX run: register/VRAM records and every packet boundary explicitly flush
    // it. The old 64-command threshold forced 378,677 GPU3D::Run calls in a
    // 63.7-second NSMB profile. A 3,840-command experiment cut call count but
    // raised measured cost from 925 to 947 ns/command because overflow entries
    // took a second trip through melonDS's emergency stall queue. Batch at the
    // architectural 256-entry GX FIFO depth: four times fewer Run calls, with
    // no spill/reload pass and the same explicit ordering boundaries.
    static constexpr std::uint32_t GeometryRunBatch = 256;
    std::uint32_t pending_geometry_commands_ = 0;
    std::string error_;
    bool have_timestamp_ = false;
    bool frame_pending_ = false;
    bool packet_pending_ = false;
    bool packet_saw_swap_ = false;
    frame_packet::PacketHeader packet_header_ {};
    std::unique_ptr<nds4mister::perf::AsyncGxPacketTraceWriter> gx_capture_;
    std::unique_ptr<nds4mister::GraphicsControl> perf_graphics_;
    std::uint32_t perf_graphics_word_=0;
    using PerfReplayObserver = void (*)(void*, std::uint32_t, const std::uint32_t*,
        const std::uint32_t*, const melonDS::ExternalRendererStageProfile&, unsigned);
    PerfReplayObserver perf_replay_observer_ = nullptr;
    void* perf_replay_context_ = nullptr;
    const std::set<std::uint32_t>* perf_replay_admission_ = nullptr;
    std::string texture_trace_path_;
    std::vector<frame_packet::Record> texture_trace_records_;
    std::vector<frame_packet::Record> completed_texture_trace_;
    std::uint32_t texture_trace_state_ =
        frame_packet::DiagnosticCrcInitial;
    std::uint32_t completed_trace_session_ = 0;
    std::uint32_t completed_trace_sequence_ = 0;
    std::uint32_t completed_trace_frame_ = 0;
    std::uint32_t completed_trace_count_ = 0;
    std::uint32_t completed_trace_crc32c_ = 0;
    bool completed_trace_valid_ = false;
    std::array<ReplayPacket, ReplayArenaCapacity> replay_queue_ {};
    std::size_t replay_read_index_ = 0;
    std::size_t replay_write_index_ = 0;
    nds4mister::replay::ReplaySpscState replay_state_;
    nds4mister::replay::ReplayWakeEvent replay_wake_;
    std::atomic<std::uint32_t> replay_queue_high_water_ {0};
    std::mutex replay_mutex_;
    std::condition_variable replay_cv_;
    std::thread replay_worker_;
    std::atomic<std::uint32_t> latest_replay_frame_ {0};
    SmoothCatchupPacer replay_catchup_pacer_;
    AdaptiveCatchupBudget replay_catchup_budget_;
    CatchupVisibilityTaint catchup_visibility_taint_;
    bool replay_frame_active_ = false;
    bool replay_frame_skip_render_ = false;
    bool replay_frame_discard_geometry_ = false;
    std::uint32_t replay_active_frame_ = 0;
    std::uint64_t replay_geometry_discard_frames_ = 0;
    std::atomic<std::uint64_t> replay_packets_applied_ {0};
    std::atomic<std::uint64_t> replay_slot_capacity_growths_ {0};
    std::atomic<std::uint64_t> replay_slot_reuses_ {0};
    std::atomic<std::uint64_t> replay_queue_full_polls_ {0};
    std::atomic<std::uint64_t> replay_input_packets_ {0};
    std::atomic<std::uint64_t> replay_input_records_ {0};
    std::atomic<std::uint64_t> replay_input_total_ns_ {0};
    std::atomic<std::uint64_t> replay_input_max_ns_ {0};
    std::atomic<std::uint64_t> replay_profile_packets_ {0};
    std::atomic<std::uint64_t> replay_profile_total_ns_ {0};
    std::atomic<std::uint64_t> replay_profile_max_ns_ {0};
    std::atomic<std::uint64_t> replay_render_skips_ {0};
    std::atomic<std::uint64_t> frame_render_admissions_ {0};
    std::atomic<std::uint64_t> frame_render_local_fence_overlap_ {0};
    std::atomic<std::uint64_t> frame_render_shared_fence_overlap_ {0};
    std::atomic<std::uint64_t> frame_drop_local_fence_ {0};
    std::atomic<std::uint64_t> frame_drop_shared_fence_ {0};
    std::atomic<std::uint64_t> frame_drop_replay_budget_ {0};
    std::atomic<std::uint64_t> arm_render_finishes_ {0};
    std::atomic<std::uint64_t> arm_render_finish_total_ns_ {0};
    std::atomic<std::uint64_t> arm_render_finish_max_ns_ {0};
    std::atomic<std::uint64_t> arm_render_cancel_requests_ {0};
    std::atomic<std::uint64_t> arm_render_cancellations_ {0};
    std::atomic<std::uint64_t> arm_render_copies_ {0};
    std::atomic<std::uint64_t> arm_render_copy_total_ns_ {0};
    std::atomic<std::uint64_t> arm_render_copy_max_ns_ {0};
    std::atomic<std::uint64_t> identical_plane_republications_ {0};
    std::atomic<std::uint64_t> publication_queue_replacements_ {0};
    std::atomic<std::size_t> publication_queue_high_water_ {0};
    std::atomic<std::uint64_t> plane_publications_ {0};
    std::atomic<std::uint64_t> plane_publication_total_ns_ {0};
    std::atomic<std::uint64_t> plane_publication_max_ns_ {0};
    std::atomic<std::uint64_t> plane_publication_ack_waits_ {0};
    std::atomic<std::uint64_t> plane_publication_ack_wait_total_ns_ {0};
    std::atomic<std::uint64_t> plane_publication_ack_wait_max_ns_ {0};
    std::atomic<std::uint64_t> plane_publication_wait_polls_ {0};
    std::atomic<std::uint64_t> direct_plane_publications_ {0};
    std::atomic<std::uint64_t> direct_plane_publication_total_ns_ {0};
    std::atomic<std::uint64_t> direct_plane_publication_max_ns_ {0};
    std::atomic<std::uint64_t> direct_plane_publication_fallbacks_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_dispcnt_writes_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_dispcnt_low_writes_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_dispcnt_high_writes_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_dispcnt_word_writes_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_dispcnt_nonzero_writes_ {0};
    std::atomic<std::uint64_t> arm_video_engine_b_display_mode_writes_ {0};
    std::atomic<std::uint32_t> arm_video_engine_b_dispcnt_value_or_ {0};
    std::atomic<std::uint32_t> arm_video_engine_b_dispcnt_last_address_ {0};
    std::atomic<std::uint32_t> arm_video_engine_b_dispcnt_last_value_ {0};
    std::atomic<std::uint32_t> arm_video_engine_b_dispcnt_last_bytes_ {0};
    static constexpr std::size_t ArmVideoTransitionLimit = 64;
    bool arm_video_engine_b_dispcnt_seen_ = false;
    std::uint32_t arm_video_engine_b_dispcnt_effective_ = 0;
    std::size_t arm_video_engine_b_dispcnt_transition_count_ = 0;
    std::array<std::uint32_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_values_ {};
    std::array<std::uint32_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_frames_ {};
    std::array<std::uint16_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_lines_ {};
    std::array<std::uint32_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_addresses_ {};
    std::array<std::uint32_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_write_values_ {};
    std::array<std::uint32_t, ArmVideoTransitionLimit>
        arm_video_engine_b_dispcnt_transition_bytes_ {};
    std::array<std::uint64_t, 9> replay_record_kind_counts_ {};
    std::array<std::uint64_t, 256> replay_gx_command_counts_ {};
    std::array<std::uint64_t, 9> replay_kind_runs_ {};
    std::array<std::uint64_t, 9> replay_kind_run_total_ns_ {};
    std::array<std::uint64_t, 9> replay_kind_run_max_ns_ {};
    std::uint64_t replay_packet_boundaries_ = 0;
    std::uint64_t replay_packet_boundary_total_ns_ = 0;
    std::uint64_t replay_packet_boundary_max_ns_ = 0;
    std::uint64_t replay_continuation_runs_ = 0;
    std::uint64_t replay_continuation_run_total_ns_ = 0;
    std::uint64_t replay_continuation_run_max_ns_ = 0;
    std::uint64_t geometry_flushes_ = 0;
    std::uint64_t geometry_flush_total_ns_ = 0;
    std::uint64_t geometry_flush_max_ns_ = 0;
    std::uint64_t external_vram_flushes_ = 0;
    std::uint64_t external_vram_flush_total_ns_ = 0;
    std::uint64_t external_vram_flush_max_ns_ = 0;
    std::uint64_t arm_video_render_phases_ = 0;
    std::uint64_t arm_video_render_phase_total_ns_ = 0;
    std::uint64_t arm_video_render_phase_max_ns_ = 0;
    std::uint64_t arm_video_skip_phases_ = 0;
    std::uint64_t arm_video_skip_phase_total_ns_ = 0;
    std::uint64_t arm_video_skip_phase_max_ns_ = 0;
    std::uint64_t arm_video_fences_ = 0;
    std::uint64_t arm_video_fence_total_ns_ = 0;
    std::uint64_t arm_video_fence_max_ns_ = 0;
    std::uint64_t arm_video_scanlines_ = 0;
    std::uint64_t arm_video_scanline_total_ns_ = 0;
    std::uint64_t arm_video_scanline_max_ns_ = 0;
    std::uint64_t arm_video_cache_lines_ = 0;
    std::uint64_t arm_video_cache_hits_a_ = 0;
    std::uint64_t arm_video_cache_hits_b_ = 0;
    std::uint64_t arm_video_cache_double_hits_ = 0;
    std::atomic<std::uint64_t> full_frame_publications_ {0};
    std::atomic<std::uint64_t> full_frame_publication_total_ns_ {0};
    std::atomic<std::uint64_t> full_frame_publication_max_ns_ {0};
    std::atomic<bool> replay_stop_ {false};
    std::uint32_t replay_packet_frame_ = 0;
    std::uint32_t pending_external_vram_mask_ = 0;
    std::atomic<bool> faulted_ {false};
    std::chrono::steady_clock::time_point pipeline_profile_started_ {
        std::chrono::steady_clock::now()};
};

struct Fixture {
    std::vector<std::byte> bytes {MappingBytes};
    Header* header = reinterpret_cast<Header*>(bytes.data());
    std::uint32_t diagnostic_state = frame_packet::DiagnosticCrcInitial;
    std::uint32_t diagnostic_count = 0;

    explicit Fixture(std::uint32_t session, bool engine_b_pixels = false,
                     bool matched_display = false, bool engine_b_optional = false)
    {
        *header = {};
        header->magic = nds4mister::h3d::Magic;
        header->version = nds4mister::h3d::Version;
        header->header_size = HeaderSize;
        header->fpga_session = session;
        // Packet mode owns words 2/3 as the 32-bit producer/ack counters;
        // the old event-ring entry count is the session high word and is zero.
        header->entry_count = 0;
        header->quiesce_request = session;
        header->quiesce_ack = session;
        auto policy = session_policy::make(session, session, engine_b_pixels);
        if (matched_display) policy[3] |= session_policy::MatchedDisplay;
        if (engine_b_optional) policy[3] |= session_policy::EngineBOptional;
        std::memcpy(bytes.data() + session_policy::RequestOffset,
                    policy.data(), sizeof(policy));
    }

    frame_packet::DiagnosticEntry* diagnostic(std::uint32_t sequence)
    {
        const auto index =
            (sequence - 1) & (frame_packet::DiagnosticEntryCount - 1);
        return reinterpret_cast<frame_packet::DiagnosticEntry*>(
            bytes.data() + frame_packet::DiagnosticMappingOffset +
            std::size_t(index) * frame_packet::DiagnosticEntryBytes);
    }

    void publish(
        std::uint32_t sequence, std::uint32_t frame, std::uint32_t flags,
        const std::vector<frame_packet::Record>& records)
    {
        const auto index = (sequence - 1) & (frame_packet::SlotCount - 1);
        auto* packet = reinterpret_cast<frame_packet::PacketHeader*>(
            bytes.data() + frame_packet::SlotsMappingOffset +
            std::size_t(index) * frame_packet::SlotBytes);
        *packet = {};
        packet->magic = frame_packet::Magic;
        packet->version = frame_packet::Version;
        packet->header_size = frame_packet::HeaderSize;
        packet->session = header->fpga_session;
        packet->packet_sequence = sequence;
        packet->frame = frame;
        packet->flags = flags;
        packet->payload_bytes = static_cast<std::uint32_t>(
            records.size() * frame_packet::RecordBytes);
        packet->record_count = static_cast<std::uint32_t>(records.size());
        packet->slot_index = index;
        if (!records.empty())
            std::memcpy(packet + 1, records.data(), packet->payload_bytes);
        for (const auto& record : records) {
            if (!frame_packet::diagnostic_record_selected(record)) continue;
            diagnostic_state = frame_packet::diagnostic_crc32c_update(
                diagnostic_state, record);
            diagnostic_count +=
                frame_packet::diagnostic_selected_count(record);
        }
        if (flags == frame_packet::FlagFrameEnd) {
            auto* verifier = diagnostic(sequence);
            *verifier = {};
            verifier->magic = frame_packet::DiagnosticMagic;
            verifier->version = frame_packet::DiagnosticVersion;
            verifier->entry_size = frame_packet::DiagnosticSize;
            verifier->session = header->fpga_session;
            verifier->terminal_sequence = sequence;
            verifier->frame = frame;
            verifier->selected_count = diagnostic_count;
            verifier->crc32c =
                frame_packet::diagnostic_crc32c_finalize(diagnostic_state);
            verifier->commit_sequence = sequence;
            diagnostic_state = frame_packet::DiagnosticCrcInitial;
            diagnostic_count = 0;
        }
        packet->commit_sequence = sequence;
        nds4mister::h3d::store_counter(
            &header->producer_sequence,
            &header->producer_sequence_reserved, sequence);
    }
};

// Offline replay uses private RAM, complete ordered packets from session reset,
// and the production replay/renderer code. No /dev/mem, ROM or save is opened.
// It follows recorded picture admission; throughput is NOT native game FPS.
int run_gx_trace_replay(const char* path, const char* output)
{
    using namespace nds4mister::perf;
    // Match live construction: primary raster inherits CPU0, secondary raster
    // binds CPU1, and ordered replay runs on CPU1. Never silently claim affinity
    // when a host cannot supply these CPUs. This flag affects offline replay only.
    const char* affinity_value = std::getenv("NDS_PERF_REPLAY_AFFINITY");
    const bool native_affinity = affinity_value && std::strcmp(affinity_value, "1") == 0;
    struct AffinityRestore {
#ifdef __linux__
        cpu_set_t saved {};
        bool active = false;
        explicit AffinityRestore(bool enabled) {
            if (enabled) {
                if (pthread_getaffinity_np(pthread_self(), sizeof(saved), &saved))
                    throw std::runtime_error("Cannot read offline replay affinity");
                active = true;
                bind_current_thread_to_cpu(0);
            }
        }
        ~AffinityRestore() {
            if (active) (void)pthread_setaffinity_np(pthread_self(), sizeof(saved), &saved);
        }
#else
        explicit AffinityRestore(bool enabled) {
            if (enabled) throw std::runtime_error("Native replay affinity requires Linux");
        }
#endif
    } affinity_restore(native_affinity);
    std::vector<TracePicture> expected;
    std::set<std::uint32_t> admitted;
    {
        // Validate the complete file before execution, and recover the exact
        // live derived-work schedule without changing architectural replay.
        GxPacketTraceReader inventory(path);
        if(inventory.version<3)
            throw std::runtime_error("Legacy diagnostic trace hashes do not cover every RGB bit; recapture as version 3");
        frame_packet::PacketHeader h{};
        std::vector<frame_packet::Record> rec;
        TracePicture p{};
        for(unsigned kind; (kind=inventory.next(h,rec,p)); ) {
            if(kind!=2)continue;
            if(p.lcd_frame>UINT32_MAX || !admitted.insert(p.lcd_frame).second)
                throw std::runtime_error("Invalid/duplicate live LCD picture");
            expected.push_back(p);
        }
        if(expected.empty())throw std::runtime_error("GX trace has no live picture oracles");
    }
    GxPacketTraceReader reader(path);
    // The live launcher owns a shared graphics word which disappears on stop.
    // Recreate its recorded value privately; never fall back silently to AA-on.
    struct ReplayEnvironment {
        std::vector<std::pair<std::string,std::optional<std::string>>> prior;
        std::string graphics_path;
        void set(const char* key,const char* value) {
            const char* old=std::getenv(key);
            prior.emplace_back(key,old?std::optional<std::string>(old):std::nullopt);
            if(::setenv(key,value,1))throw std::runtime_error("Cannot set replay environment");
        }
        ~ReplayEnvironment() {
            for(auto it=prior.rbegin();it!=prior.rend();++it) {
                if(it->second)::setenv(it->first.c_str(),it->second->c_str(),1);
                else ::unsetenv(it->first.c_str());
            }
            if(!graphics_path.empty())::unlink(graphics_path.c_str());
        }
    } environment;
    if(reader.version>=2) {
        char temporary[]="/tmp/nds-gx-replay-graphics-XXXXXX";
        const int fd=::mkstemp(temporary);
        if(fd<0)throw std::runtime_error("Cannot create private replay graphics control");
        environment.graphics_path=temporary;
        const auto written=::write(fd,&reader.graphics_control,4);
        ::close(fd);
        if(written!=4)throw std::runtime_error("Cannot write replay graphics control");
        environment.set("NDS4MISTER_GRAPHICS_CONTROL",temporary);
        environment.set("NDS4MISTER_DISABLE_3D_EDGE",reader.effects&1?"1":"0");
        environment.set("NDS4MISTER_DISABLE_3D_FOG",reader.effects&2?"1":"0");
        environment.set("NDS4MISTER_DISABLE_3D_SHADOWS",reader.effects&4?"1":"0");
    }
    std::unique_ptr<FILE, decltype(&std::fclose)> csv_file(std::fopen(output,"wx"), &std::fclose);
    if(!csv_file)throw std::runtime_error("GX replay CSV must be a new writable path");
    frame_packet::PacketHeader first{};
    std::vector<frame_packet::Record> records;
    TracePicture oracle{};
    if (reader.next(first, records, oracle) != 1)
        throw std::runtime_error("GX trace does not start with a packet");
    Fixture fixture(first.session, true, true, true);
    Hybrid3DService service(fixture.bytes.data(), fixture.bytes.size(),
        {}, false, false, true, false, true, false, nullptr, nullptr,
        false, false, false, true, true, 0, true);
    service.configure_paired_texcoords(reader.profile & 1);
    // Offline diagnostic selection only. Live selection still requires the
    // exact cartridge profile; trace comparison reports expected B changes.
    if (const char* choice = std::getenv("NDS_PERF_MKDS_B_BATCH")) {
        if (std::strcmp(choice, "0") && std::strcmp(choice, "1"))
            throw std::runtime_error("Invalid offline MKDS B batch choice");
        if (!std::strcmp(choice, "1") && reader.profile != 3)
            throw std::runtime_error("MKDS B batch replay requires the recorded USA profile");
        service.configure_mkds_b_batch(!std::strcmp(choice, "1"));
    }
    if (const char* choice = std::getenv("NDS_PERF_MKDS_DROP_SHADOWS")) {
        if (std::strcmp(choice, "0") && std::strcmp(choice, "1"))
            throw std::runtime_error("Invalid offline MKDS shadow policy choice");
        const bool enabled = !std::strcmp(choice, "1");
        if (enabled && (reader.profile != 3 || !(reader.effects & 4)))
            throw std::runtime_error("MKDS shadow policy replay requires USA profile and recorded shadow cut");
        service.configure_mkds_shadow_omission(enabled);
        std::cerr << "GX_REPLAY_MKDS_SHADOW_POLICY enabled=" << enabled << '\n';
    }
    service.approximate_factors_ = reader.profile & 2;
    service.perf_replay_admission_ = &admitted;
    if (!service.initialize(first.session))
        throw std::runtime_error("Offline GX initialization failed: " + service.error());
    if (native_affinity) bind_current_thread_to_cpu(1);
    std::cerr << "GX_REPLAY_AFFINITY production=" << native_affinity << '\n';
    struct Row {
        std::uint32_t frame;
        std::uint64_t top, bottom;
        unsigned polygons;
        melonDS::ExternalRendererStageProfile cumulative;
        std::uint64_t monotonic_ns, work_excluding_hash_ns, geometry_ns;
        melonDS::GeometryStageTotals geometry_stages;
    };
    struct Context {
        std::vector<Row> rows;
        std::uint64_t hashing_ns=0, completed_work_ns=0;
        std::chrono::steady_clock::time_point packet_started{};
        Hybrid3DService* service=nullptr;
    } context;
    context.service=&service;
    service.perf_replay_context_ = &context;
    service.perf_replay_observer_ = [](void* opaque, std::uint32_t frame,
        const std::uint32_t* top, const std::uint32_t* bottom,
        const melonDS::ExternalRendererStageProfile& profile, unsigned polygons) {
        auto& c=*static_cast<Context*>(opaque);
        const auto begin=std::chrono::steady_clock::now();
        const auto monotonic_ns=std::chrono::duration_cast<std::chrono::nanoseconds>(begin.time_since_epoch()).count();
        const auto work_excluding_hash_ns=c.completed_work_ns+
            std::chrono::duration_cast<std::chrono::nanoseconds>(begin-c.packet_started).count()-c.hashing_ns;
        const auto ht=pixel_hash(top,256*192), hb=pixel_hash(bottom,256*192);
        c.hashing_ns+=std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now()-begin).count();
        c.rows.push_back({frame,ht,hb,polygons,profile,static_cast<std::uint64_t>(monotonic_ns),
            work_excluding_hash_ns,c.service->geometry_flush_total_ns_,
            c.service->nds().GPU.GPU3D.GeometryTimerTotals()});
        if(c.rows.size()%256==0)
            std::cerr<<"GX_REPLAY_PROGRESS lcd="<<frame<<" pictures="<<c.rows.size()<<'\n';
    };
    std::uint64_t work_ns=0, packets=0, record_count=0;
    auto apply=[&](const frame_packet::PacketHeader& h) {
        Hybrid3DService::ReplayPacket packet;
        packet.header=h;packet.records=std::move(records);
        // Private acknowledgement only: no physical display or shared device.
        nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
            &fixture.header->frame_ack_sequence_reserved,fixture.header->frame_publish_sequence);
        const auto begin=std::chrono::steady_clock::now();
        context.packet_started=begin;
        const bool ok=service.apply_replay_packet(packet);
        work_ns+=std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now()-begin).count();
        context.completed_work_ns=work_ns;
        if(!ok)throw std::runtime_error("GX replay failed: "+service.error());
        ++packets;record_count+=packet.records.size();
        records=std::move(packet.records);
    };
    apply(first);
    for (;;) {
        const auto kind=reader.next(first,records,oracle);
        if(!kind)break;
        if(kind==1)apply(first);
    }
    std::map<std::uint32_t,const Row*> rendered;
    for(const auto& row:context.rows)
        if(!rendered.emplace(row.frame,&row).second)
            throw std::runtime_error("Duplicate offline LCD frame");
    std::size_t mismatch=0, missing=0;
    for(const auto& p:expected) {
        const auto at=rendered.find(static_cast<std::uint32_t>(p.lcd_frame));
        if(at==rendered.end()){++missing;continue;}
        mismatch+=at->second->top!=p.top_hash || at->second->bottom!=p.bottom_hash;
    }
    std::ostringstream out;
    out<<"lcd_frame,top_hash,bottom_hash,polygons,texture_coherence_ns,clear_ns,raster_setup_ns,raster_wall_ns,primary_raster_ns,secondary_raster_ns,raster_join_ns,final_pass_ns,compose_a_ns,compose_b_ns,wait_3d_ns,monotonic_ns,work_excluding_hash_ns,geometry_flush_ns,geometry_timers_enabled";
    const char* const geometry_names[]={"matrix","vertex","lighting","clipping","polygon"};
    for(const auto* name:geometry_names)out<<",gx_"<<name<<"_exclusive_ns,gx_"<<name<<"_calls";
    out<<'\n';
    melonDS::ExternalRendererStageProfile previous{};
    melonDS::GeometryStageTotals previous_stages{};
    std::uint64_t previous_work=0, previous_geometry=0;
    for(const auto& row:context.rows) {
        const auto& p=row.cumulative;
        out<<row.frame<<','<<std::hex<<std::setfill('0')<<std::setw(16)<<row.top<<','
           <<std::setw(16)<<row.bottom<<std::dec<<','<<row.polygons
           <<','<<p.ThreeDCoherenceNs-previous.ThreeDCoherenceNs
           <<','<<p.ThreeDClearNs-previous.ThreeDClearNs
           <<','<<p.ThreeDSetupNs-previous.ThreeDSetupNs
           <<','<<p.ThreeDRasterNs-previous.ThreeDRasterNs
           <<','<<p.ThreeDPrimaryRasterNs-previous.ThreeDPrimaryRasterNs
           <<','<<p.ThreeDSecondaryRasterNs-previous.ThreeDSecondaryRasterNs
           <<','<<p.ThreeDParallelJoinNs-previous.ThreeDParallelJoinNs
           <<','<<p.ThreeDFinalPassNs-previous.ThreeDFinalPassNs
           <<','<<p.CompositeANs-previous.CompositeANs
           <<','<<p.CompositeBNs-previous.CompositeBNs
           <<','<<p.Output3DNs-previous.Output3DNs
           <<','<<row.monotonic_ns<<','<<row.work_excluding_hash_ns-previous_work
           <<','<<row.geometry_ns-previous_geometry
           <<','<<service.nds().GPU.GPU3D.GeometryTimersEnabled();
        for(unsigned i=0;i<melonDS::GeometryStageTotals::Count;++i)
            out<<','<<row.geometry_stages.exclusive_ns[i]-previous_stages.exclusive_ns[i]
               <<','<<row.geometry_stages.calls[i]-previous_stages.calls[i];
        out<<'\n';
        previous_stages=row.geometry_stages;
        previous_work=row.work_excluding_hash_ns; previous_geometry=row.geometry_ns;
        previous=p;
    }
    const auto csv=out.str();
    if(std::fwrite(csv.data(),1,csv.size(),csv_file.get())!=csv.size() ||
       std::fflush(csv_file.get()))throw std::runtime_error("GX replay CSV write failed");
    std::cout<<"GX_REPLAY packets="<<packets<<" records="<<record_count
        <<" rendered_lcd_frames="<<context.rows.size()<<" live_oracles="<<expected.size()
        <<" mismatches="<<mismatch<<" missing="<<missing<<" work_wall_ns="<<work_ns
        <<" hash_observer_ns="<<context.hashing_ns<<" native_fps_claim=0\n";
    std::cerr<<"GX_GEOMETRY_TIMERS enabled="<<service.nds().GPU.GPU3D.GeometryTimersEnabled();
    for(unsigned i=0;i<melonDS::GeometryStageTotals::Count;++i)
        std::cerr<<' '<<geometry_names[i]<<"_ns="<<previous_stages.exclusive_ns[i]
                 <<' '<<geometry_names[i]<<"_calls="<<previous_stages.calls[i];
    std::cerr<<'\n';
    return mismatch||missing||expected.empty()||context.rows.empty()?3:0;
}

frame_packet::Record packet_record(
    frame_packet::RecordKind kind, std::uint8_t tag, std::uint8_t be,
    std::uint32_t address, std::uint32_t data)
{
    frame_packet::Record record {};
    record.metadata = frame_packet::make_record_metadata(kind, tag, be);
    record.address_or_aux = address;
    record.data = data;
    return record;
}

[[noreturn]] void self_test_fail(const char* message)
{
    throw std::runtime_error(std::string("self-test: ") + message);
}

void run_scanline_lifetime_test()
{
    // Exercise the actual threaded software renderer and service publisher.
    // The oracle copies each returned row before asking for the next one;
    // retaining all returned pointers is a deliberately broken control.
    constexpr std::uint32_t Session = 0x12345678;
    constexpr std::uint32_t Sentinel = 0xdeadbeef;
    struct Environment {
        std::vector<std::pair<std::string, std::optional<std::string>>> saved;
        void set(const char* name, const char* value)
        {
            const auto* old = std::getenv(name);
            saved.emplace_back(name, old ?
                std::optional<std::string>(old) : std::nullopt);
            setenv(name, value, 1);
        }
        ~Environment()
        {
            for (const auto& item : saved) {
                if (item.second) setenv(item.first.c_str(), item.second->c_str(), 1);
                else unsetenv(item.first.c_str());
            }
        }
    } environment;
    environment.set("NDS4MISTER_DUAL_CORE_3D", "1");
    environment.set("NDS4MISTER_ADAPTIVE_RASTER_SPLIT", "1");
    environment.set("NDS4MISTER_RASTER_BAND_QUEUE", "1");
    environment.set("NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER", "1");
    std::uint64_t mismatches = 0;
    std::uint64_t pixels_checked = 0;
    std::uint64_t negative_controls = 0;
    std::uint64_t identity_mismatches = 0;
    std::uint64_t identity_reuse_mismatches = 0;
    unsigned identity_cases = 0;
    std::uint64_t output_hash = 14695981039346656037ull;
    unsigned cases = 0;
    for (const bool wc : {false, true}) {
        Fixture fixture(Session);
        auto service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(), std::string {},
            true, false, false, false, false, false, nullptr, nullptr,
            wc, true);
        if (!service->initialize()) self_test_fail("scanline fixture init failed");
        auto& nds = *service->nds_;
        auto& gpu = nds.GPU;
        auto& gpu3d = gpu.GPU3D;
        auto& renderer = gpu.GetRenderer();
        // Clear-image mode renders a real, nonuniform plane from texture VRAM.
        // Every row has a different G/B pair; X varies R and transparency.
        gpu.MapVRAM_CD(2, 0x93);
        gpu.MapVRAM_CD(3, 0x9b);
        auto* colors = reinterpret_cast<melonDS::u16*>(gpu.VRAM[2]);
        auto* depths = reinterpret_cast<melonDS::u16*>(gpu.VRAM[3]);
        for (unsigned y = 0; y < 256; ++y) {
            for (unsigned x = 0; x < 256; ++x) {
                colors[y * 256 + x] = ((x + 1) % 17 ? 0x8000 : 0) |
                    (x & 31) | ((y & 31) << 5) | (((y >> 5) & 7) << 10);
                if (y == 73) colors[y * 256 + x] = 0;
                depths[y * 256 + x] = 0x7fff;
            }
        }
        gpu.VRAMDirty[2].SetRange(0, 256);
        gpu.VRAMDirty[3].SetRange(0, 256);
        gpu3d.RenderDispCnt = 1u << 14;
        gpu3d.RenderClearAttr1 = 0;
        gpu3d.RenderClearAttr2 = 0x7fff;
        gpu3d.RenderFrameIdentical = false;
        gpu3d.RenderXPos = 0;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        std::vector<std::uint32_t> unscrolled(PlanePixels);
        for (unsigned y = 0; y < PlaneHeight; ++y)
            std::memcpy(unscrolled.data() + y * PlaneWidth,
                renderer.Get3DScanline(y), PlaneWidth * sizeof(std::uint32_t));
        if (unscrolled[PlaneWidth + 1] == unscrolled[191 * PlaneWidth + 1] ||
            !plane_has_alpha(unscrolled.data()))
            self_test_fail("scanline fixture did not render distinct populated rows");

        // Include both signed extremes, one-pixel remnants, ordinary offsets,
        // blank edge pixels, and AbortFrame's shared all-zero scratch row.
        for (const bool aborted : {false, true}) {
            for (const unsigned scroll : {0u, 1u, 7u, 127u, 255u,
                                          256u, 257u, 385u, 505u, 511u}) {
                gpu3d.RenderXPos = scroll;
                gpu3d.AbortFrame = aborted;
                std::vector<std::uint32_t> expected(PlanePixels);
                std::array<const std::uint32_t*, PlaneHeight> retained {};
                for (unsigned y = 0; y < PlaneHeight; ++y) {
                    retained[y] = renderer.Get3DScanline(y);
                    std::memcpy(expected.data() + y * PlaneWidth,
                        retained[y], PlaneWidth * sizeof(std::uint32_t));
                    // Check renderer scroll/blank semantics against the real
                    // unscrolled render, independently of the publication fix.
                    const int signed_scroll = scroll < 256 ? int(scroll) : int(scroll) - 512;
                    for (unsigned x = 0; x < PlaneWidth; ++x) {
                        const int source_x = int(x) + signed_scroll;
                        const auto pixel = !aborted && source_x >= 0 && source_x < 256 ?
                            unscrolled[y * PlaneWidth + source_x] : 0u;
                        if (expected[y * PlaneWidth + x] != pixel)
                            self_test_fail("actual renderer scroll semantics diverged");
                    }
                }
                bool retained_differs = false;
                for (unsigned y = 0; y < PlaneHeight; ++y)
                    retained_differs |= std::memcmp(retained[y],
                        expected.data() + y * PlaneWidth,
                        PlaneWidth * sizeof(std::uint32_t)) != 0;
                const bool should_detect = !aborted && scroll != 0 && scroll != 256;
                if (retained_differs != should_detect)
                    self_test_fail("retained-pointer negative control missed row corruption");
                negative_controls += retained_differs;
                if (!aborted && scroll == 0 && retained[0] == retained[191])
                    self_test_fail("zero-scroll renderer did not return stable native rows");
                std::fill(service->native_frame_.begin(), service->native_frame_.end(), Sentinel);
                const auto direct_before = service->direct_plane_publications_.load();
                const auto sequence_before = fixture.header->frame_publish_sequence;
                if (!service->copy_rendered_frame(++cases, renderer) ||
                    service->direct_plane_publications_.load() != direct_before + 1 ||
                    fixture.header->frame_publish_sequence != sequence_before + 2)
                    self_test_fail("scanline fixture missed direct service publication");
                const auto bank_offset = (fixture.header->frame.bank & 1) ? Bank1Offset : Bank0Offset;
                const auto* published = reinterpret_cast<const std::uint32_t*>(
                    fixture.bytes.data() + bank_offset);
                std::uint64_t case_mismatches = 0;
                for (std::size_t i = 0; i < PlanePixels; ++i) {
                    case_mismatches += published[i] != nds4mister::h3d::pack_melonds_pixel(expected[i]);
                    output_hash = (output_hash ^ published[i]) * 1099511628211ull;
                }
                mismatches += case_mismatches;
                pixels_checked += PlanePixels;
                if (scroll == 0 && !std::all_of(service->native_frame_.begin(),
                        service->native_frame_.end(), [](auto pixel) { return pixel == Sentinel; }))
                    self_test_fail("zero-scroll direct publication copied its native plane");
                nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
                    &fixture.header->frame_ack_sequence_reserved,
                    fixture.header->frame_publish_sequence);
                std::cout << "H3D_SCANLINE_CASE wc=" << wc << " scroll=" << scroll
                    << " aborted=" << aborted << " mismatches=" << case_mismatches << '\n';
            }
        }
        gpu3d.AbortFrame = false;

        // Engine B is Off. Raster identity alone must not reuse a bank whose
        // display-time scroll differs. Use actual BG0HOFS writes after render,
        // including a blocked-bank fallback whose private copy must survive a
        // subsequent register change before publication.
        if (service->engine_b_pixels_enabled_)
            self_test_fail("scroll identity fixture unexpectedly enabled Engine B");
        const auto wait_for_publication = [&](std::uint64_t count) {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
            for (;;) {
                if (service->publication_worker_faulted())
                    self_test_fail("scroll identity publisher faulted");
                {
                    std::lock_guard<std::mutex> lock(service->publication_mutex_);
                    if (service->frames_published_.load() == count &&
                        service->publication_active_index_ < 0 &&
                        service->publication_queue_count_ == 0)
                        return;
                }
                if (std::chrono::steady_clock::now() >= deadline)
                    self_test_fail("scroll identity publication timed out");
                std::this_thread::yield();
            }
        };
        const auto identity_publish = [&](unsigned scroll, bool expect_reuse,
                                          bool ack_after, bool release_previous) {
            gpu.GPU2D_A.Write16(0x010, scroll);
            std::vector<std::uint32_t> expected(PlanePixels);
            for (unsigned y = 0; y < PlaneHeight; ++y)
                std::memcpy(expected.data() + y * PlaneWidth,
                    renderer.Get3DScanline(y), PlaneWidth * sizeof(std::uint32_t));
            const auto before_count = service->frames_published_.load();
            const auto before_reuses = service->identical_plane_republications_.load();
            const auto before_sequence = fixture.header->frame_publish_sequence;
            if (!service->copy_rendered_frame(++cases, renderer))
                self_test_fail("scroll identity service copy failed");
            if (release_previous) {
                if (service->frames_published_.load() != before_count)
                    self_test_fail("blocked bank was published without acknowledgement");
                gpu.GPU2D_A.Write16(0x010, 31);
                nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
                    &fixture.header->frame_ack_sequence_reserved, before_sequence);
            }
            wait_for_publication(before_count + 1);
            const bool reused = service->identical_plane_republications_.load() != before_reuses;
            identity_reuse_mismatches += reused != expect_reuse;
            const auto offset = (fixture.header->frame.bank & 1) ? Bank1Offset : Bank0Offset;
            const auto* published = reinterpret_cast<const std::uint32_t*>(fixture.bytes.data() + offset);
            std::uint64_t different = 0;
            for (std::size_t i = 0; i < PlanePixels; ++i) {
                different += published[i] != nds4mister::h3d::pack_melonds_pixel(expected[i]);
                output_hash = (output_hash ^ published[i]) * 1099511628211ull;
            }
            identity_mismatches += different;
            pixels_checked += PlanePixels;
            ++identity_cases;
            std::cout << "H3D_SCROLL_IDENTITY_CASE wc=" << wc << " scroll=" << scroll
                << " blocked=" << release_previous << " reused=" << reused
                << " expected_reuse=" << expect_reuse << " mismatches=" << different << '\n';
            if (ack_after)
                nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
                    &fixture.header->frame_ack_sequence_reserved,
                    fixture.header->frame_publish_sequence);
        };
        gpu3d.RenderFrameIdentical = false;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        identity_publish(0, false, true, false);
        gpu3d.RenderFrameIdentical = true;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        if (!renderer.Is3DFrameIdentical())
            self_test_fail("scroll identity fixture rerasterized");
        const auto native_hashes_before = [&] {
            std::array<melonDS::u64, 3> hashes {};
            if (!renderer.Get3DNativeBufferHashes(hashes.data()))
                self_test_fail("scroll identity native hashes unavailable");
            return hashes;
        }();
        for (const unsigned scroll : {0u, 7u, 7u, 505u, 505u, 0u}) {
            const unsigned previous = gpu3d.GetRenderXPos();
            identity_publish(scroll, scroll == previous, true, false);
        }
        identity_publish(0, true, false, false);
        identity_publish(7, false, true, true);
        identity_publish(7, true, true, false);
        std::array<melonDS::u64, 3> native_hashes_after {};
        if (!renderer.Is3DFrameIdentical() ||
            !renderer.Get3DNativeBufferHashes(native_hashes_after.data()) ||
            native_hashes_before != native_hashes_after)
            self_test_fail("scroll-only publication mutated or rerasterized native buffers");

        // A real transparent clear must also publish zeroes at either sign.
        gpu3d.RenderDispCnt = 0;
        gpu3d.RenderClearAttr1 = 0;
        gpu3d.RenderFrameIdentical = false;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        for (const unsigned scroll : {0u, 7u, 505u}) {
            gpu3d.RenderXPos = scroll;
            const auto direct_before = service->direct_plane_publications_.load();
            if (!service->copy_rendered_frame(++cases, renderer) ||
                service->direct_plane_publications_.load() != direct_before + 1)
                self_test_fail("transparent clear missed direct service publication");
            const auto offset = (fixture.header->frame.bank & 1) ? Bank1Offset : Bank0Offset;
            const auto* published = reinterpret_cast<const std::uint32_t*>(fixture.bytes.data() + offset);
            for (std::size_t i = 0; i < PlanePixels; ++i) {
                if (published[i] != 0) self_test_fail("transparent clear published stale pixels");
                output_hash = (output_hash ^ published[i]) * 1099511628211ull;
            }
            pixels_checked += PlanePixels;
            nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
                &fixture.header->frame_ack_sequence_reserved,
                fixture.header->frame_publish_sequence);
        }

        // Drive the actual cancellable polygon renderer, then the service's
        // completion gate. No canceled buffer may reach either publisher.
        const auto push = [&](std::uint8_t command, std::uint32_t parameter) {
            gpu3d.WriteExternalNormalizedCommand(command, parameter);
            nds.ARM9Timestamp += std::uint64_t {1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.ARM7Timestamp = nds.ARM9Timestamp >> nds.ARM9ClockShift;
            nds.ARM7Target = nds.ARM7Timestamp;
            gpu3d.Run();
        };
        const auto vertex = [](int x, int y) {
            return (std::uint32_t(x) & 0x3ffu) | ((std::uint32_t(y) & 0x3ffu) << 10);
        };
        push(0x10, 1); push(0x15, 0);
        push(0x20, 0x001f00c0); push(0x29, 0x001f00c0);
        for (int i = 0; i < 10; ++i) {
            push(0x40, 0);
            push(0x24, vertex(-256, -256));
            push(0x24, vertex(256, -256));
            push(0x24, vertex(0, 256));
            push(0x41, 0);
        }
        push(0x50, 0);
        gpu3d.VBlank();
        gpu3d.RenderXPos = 511;
        gpu3d.RenderFrameIdentical = false;
        const auto sequence_before = fixture.header->frame_publish_sequence;
        const auto rendered_before = service->frames_rendered_.load();
        const auto generation_before = service->completed_plane_generation_;
        const auto canceled_before = service->arm_render_cancellations_.load();
        service->arm_render_frame_ = ++cases;
        service->arm_render_pending_ = true;
        renderer.Start3DRendering();
        if (!renderer.Request3DRenderingCancellation() ||
            !service->finish_arm_render() || !renderer.Was3DRenderingCanceled() ||
            service->arm_render_pending_ ||
            service->arm_render_cancellations_ != canceled_before + 1 ||
            service->completed_plane_generation_ != generation_before ||
            service->frames_rendered_ != rendered_before ||
            fixture.header->frame_publish_sequence != sequence_before)
            self_test_fail("canceled render reached scanline publication");

        gpu3d.RenderFrameIdentical = false;
        service->arm_render_pending_ = true;
        service->arm_render_frame_ = ++cases;
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        std::vector<std::uint32_t> recovered(PlanePixels);
        for (unsigned y = 0; y < PlaneHeight; ++y)
            std::memcpy(recovered.data() + y * PlaneWidth,
                renderer.Get3DScanline(y), PlaneWidth * sizeof(std::uint32_t));
        const auto direct_before = service->direct_plane_publications_.load();
        if (!service->finish_arm_render() || renderer.Was3DRenderingCanceled() ||
            service->direct_plane_publications_.load() != direct_before + 1)
            self_test_fail("recovery render missed direct service publication");
        const auto offset = (fixture.header->frame.bank & 1) ? Bank1Offset : Bank0Offset;
        const auto* published = reinterpret_cast<const std::uint32_t*>(fixture.bytes.data() + offset);
        for (std::size_t i = 0; i < PlanePixels; ++i) {
            mismatches += published[i] != nds4mister::h3d::pack_melonds_pixel(recovered[i]);
            output_hash = (output_hash ^ published[i]) * 1099511628211ull;
        }
        pixels_checked += PlanePixels;

        // Production replaces the service at a session/ROM boundary. An
        // identical first raster in that fresh instance has no reusable bank,
        // even when the preceding session ended with the same scroll value.
        service.reset();
        Fixture fresh(Session + 1);
        service = std::make_unique<Hybrid3DService>(
            fresh.bytes.data(), fresh.bytes.size(), std::string {},
            true, false, false, false, false, false, nullptr, nullptr,
            wc, true);
        if (!service->initialize() || service->completed_plane_generation_ != 0 ||
            service->published_plane_generation_.load() != 0)
            self_test_fail("fresh session retained publication identity");
        auto& fresh_gpu = service->nds_->GPU;
        auto& fresh_renderer = fresh_gpu.GetRenderer();
        fresh_gpu.GPU3D.RenderClearAttr1 = 0x001f7c00;
        fresh_gpu.GPU3D.RenderFrameIdentical = false;
        fresh_renderer.Start3DRendering();
        fresh_renderer.Finish3DRendering();
        fresh_gpu.GPU3D.RenderFrameIdentical = true;
        fresh_renderer.Start3DRendering();
        fresh_renderer.Finish3DRendering();
        if (!fresh_renderer.Is3DFrameIdentical())
            self_test_fail("fresh-session identity fixture rerasterized");
        fresh_gpu.GPU2D_A.Write16(0x010, 511);
        std::vector<std::uint32_t> fresh_expected(PlanePixels);
        for (unsigned y = 0; y < PlaneHeight; ++y)
            std::memcpy(fresh_expected.data() + y * PlaneWidth,
                fresh_renderer.Get3DScanline(y), PlaneWidth * sizeof(std::uint32_t));
        if (!service->copy_rendered_frame(++cases, fresh_renderer))
            self_test_fail("fresh-session publication failed");
        wait_for_publication(1);
        if (service->identical_plane_republications_.load() != 0)
            self_test_fail("fresh session reused a preceding session's plane");
        const auto fresh_offset = (fresh.header->frame.bank & 1) ? Bank1Offset : Bank0Offset;
        const auto* fresh_published = reinterpret_cast<const std::uint32_t*>(fresh.bytes.data() + fresh_offset);
        for (std::size_t i = 0; i < PlanePixels; ++i) {
            identity_mismatches += fresh_published[i] !=
                nds4mister::h3d::pack_melonds_pixel(fresh_expected[i]);
            output_hash = (output_hash ^ fresh_published[i]) * 1099511628211ull;
        }
        pixels_checked += PlanePixels;
        ++identity_cases;
        service.reset();
    }
    std::cout << "H3D_SCANLINE_LIFETIME_RESULT cases=" << cases
        << " pixels=" << pixels_checked << " mismatches=" << mismatches
        << " detecting_controls=" << negative_controls
        << " packed_hash=" << std::hex << output_hash << std::dec << '\n';
    std::cout << "H3D_SCROLL_IDENTITY_RESULT cases=" << identity_cases
        << " mismatches=" << identity_mismatches
        << " reuse_mismatches=" << identity_reuse_mismatches << '\n';
    if (mismatches) self_test_fail("direct publication retained transient renderer rows");
    if (identity_mismatches || identity_reuse_mismatches)
        self_test_fail("identical raster reused a plane with different display scroll");
    std::cout << "H3D_SCANLINE_LIFETIME_PASS\n";
}

void run_latest_plane_ack_test()
{
    using nds4mister::h3d::store_counter;
    unsigned cases = 0;
    std::uint64_t pixels_checked = 0;
    for (bool wc : {false, true}) {
        for (bool engine_b : {false, true}) {
            for (bool stop_while_waiting : {false, true}) {
                Fixture fixture(0x12345100u + cases, engine_b);
                store_counter(&fixture.header->frame_publish_sequence,
                    &fixture.header->frame_publish_sequence_reserved, 2);
                Hybrid3DService service(
                    fixture.bytes.data(), fixture.bytes.size(), {},
                    true, false, false, false, true, false,
                    nullptr, nullptr, wc, true, engine_b);
                if (!service.initialize())
                    self_test_fail("latest-at-ACK fixture initialization failed");
                const std::vector<std::byte> before(
                    fixture.bytes.begin() + Bank0Offset, fixture.bytes.end());
                const auto pixel = [](unsigned frame, std::size_t i) {
                    return 0x1f000000u |
                        ((frame * 65537u + i * 17u) & 0x003fffffu);
                };
                const auto queue = [&](unsigned frame) {
                    std::lock_guard<std::mutex> lock(service.publication_mutex_);
                    const auto index = service.reserve_publication_buffer_locked();
                    if (index < 0)
                        self_test_fail("latest-at-ACK private buffer exhausted");
                    for (std::size_t i = 0; i < PlanePixels; ++i) {
                        service.publication_frames_[index][i] = pixel(frame, i);
                        (*service.publication_engine_b_frames_[index])[i] =
                            pixel(frame + 100, i) & 0x003fffffu;
                    }
                    service.publication_frame_numbers_[index] = frame;
                    service.publication_frame_generations_[index] = frame;
                    service.publication_frame_has_alpha_[index] = true;
                    service.publication_frame_expected_alpha_[index] = true;
                    service.publication_frame_reuses_plane_[index] = false;
                    service.publication_frame_visibility_preapproved_[index] = false;
                    service.publication_frame_has_engine_b_[index] = engine_b;
                    service.publication_frame_engine_b_number_[index] = frame;
                    service.publication_frame_engine_b_screen_[index] = (frame & 1u) != 0;
                    if (!service.enqueue_publication_buffer_locked(index))
                        self_test_fail("latest-at-ACK queue rejected frame");
                    service.publication_cv_.notify_one();
                };
                queue(1);
                // Wait until the real publication worker has seen the held
                // ACK. The old policy pins frame 1 here; do not assume any
                // particular host scheduler delay or render completion time.
                for (unsigned attempt = 0; attempt < 2000 &&
                        service.plane_publication_wait_polls_.load() < 2;
                        ++attempt)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                if (service.plane_publication_wait_polls_.load() < 2)
                    self_test_fail("latest-at-ACK worker never observed blocked fence");
                queue(2);
                queue(3);
                if (fixture.header->frame_publish_sequence != 2 ||
                    !std::equal(before.begin(), before.end(),
                        fixture.bytes.begin() + Bank0Offset))
                    self_test_fail("latest-at-ACK modified shared pixels before ACK");
                if (stop_while_waiting) {
                    service.stop_publication_worker();
                    if (service.frames_published() != 0 ||
                        !std::equal(before.begin(), before.end(),
                            fixture.bytes.begin() + Bank0Offset))
                        self_test_fail("latest-at-ACK stop leaked a pending publication");
                    ++cases;
                    continue;
                }
                store_counter(&fixture.header->frame_ack_sequence,
                    &fixture.header->frame_ack_sequence_reserved, 2);
                for (unsigned attempt = 0; attempt < 2000 &&
                        service.frames_published() == 0; ++attempt)
                    std::this_thread::sleep_for(std::chrono::milliseconds(1));
                // Stop joins the worker before reading its descriptor/pixels.
                // Do not ACK the new descriptor: exactly one may be emitted.
                service.stop_publication_worker();
                if (service.frames_published() != 1 ||
                    fixture.header->frame_publish_sequence != 4 ||
                    fixture.header->frame.frame != 3) {
                    std::cerr << "H3D_LATEST_ACK_DIAG first_frame="
                              << fixture.header->frame.frame << '\n';
                    self_test_fail("ACK released an obsolete completed plane");
                }
                const auto bank = fixture.header->frame.bank;
                const auto* plane = reinterpret_cast<const std::uint32_t*>(
                    fixture.bytes.data() + ((bank & 1u) ? Bank1Offset : Bank0Offset));
                const auto* screen = reinterpret_cast<const std::uint32_t*>(
                    fixture.bytes.data() + EngineBFramebufferOffset +
                    ((bank >> 1) & 1u) * nds4mister::h3d::EngineBBankStride);
                if (fixture.header->frame.format != (engine_b ?
                        nds4mister::h3d::PixelFormatRgb666A5EngineB :
                        nds4mister::h3d::PixelFormatRgb666A5) ||
                    (engine_b && ((bank >> 2) & 1u) != 1u))
                    self_test_fail("latest-at-ACK lost Engine B routing metadata");
                for (std::size_t i = 0; i < PlanePixels; ++i) {
                    if (plane[i] != nds4mister::h3d::pack_melonds_pixel(pixel(3, i)))
                        self_test_fail("latest-at-ACK published stale 3D pixels");
                    if (engine_b && screen[i] !=
                            (nds4mister::h3d::pack_melonds_pixel(pixel(103, i)) & 0x0003ffffu))
                        self_test_fail("latest-at-ACK mixed Engine B snapshot generations");
                    pixels_checked += 1 + engine_b;
                }
                ++cases;
            }
        }
    }
    std::cout << "H3D_LATEST_ACK_PASS cases=" << cases
              << " pixels=" << pixels_checked
              << " first_released_frame=3 shared_immutable_before_ack=1 stop_while_waiting=1\n";
}

void run_matched_display_test(bool full_rate = false, bool engine_a_only = false,
                              bool recovery_test = false, bool reuse_test = false)
{
    constexpr std::uint32_t Session = 0x44556677;
    for (bool policy : {false, true}) {
        Fixture fixture(Session, true, policy);
        Hybrid3DService service(fixture.bytes.data(), fixture.bytes.size(),
            {}, false, false, true, false, false, false, nullptr, nullptr,
            false, false, false, !policy);
        if (service.initialize()) self_test_fail("matched policy mismatch accepted");
    }
    {
        Fixture fixture(Session, false, true);
        Hybrid3DService service(fixture.bytes.data(), fixture.bytes.size(),
            {}, false, false, true, false, false, false, nullptr, nullptr,
            false, false, false, true);
        if (service.initialize()) self_test_fail("matched mode accepted incomplete stream");
    }
    Fixture fixture(Session, !engine_a_only, true, true), oracle_fixture(Session + 1, true);
    nds4mister::crash::FpgaRuntimeTelemetry pacing_runtime;
    auto service = std::make_unique<Hybrid3DService>(
        fixture.bytes.data(), fixture.bytes.size(), std::string{},
        true, false, true, true, reuse_test, false, nullptr, nullptr,
        true, false, false, true, full_rate, 0, reuse_test, recovery_test, true);
    if (reuse_test) service->matched_reuse_3d_ = true;
    if (const char* trace = std::getenv("NDS4MISTER_STANDALONE_PACING_TRACE")) {
        if (std::strcmp(trace, "1") == 0) {
            service->runtime_telemetry_ = &pacing_runtime;
            service->pacing_trace_enabled_ = true;
            if (const char* causal = std::getenv("NDS4MISTER_STANDALONE_CAUSAL_TRACE")) {
                if (std::strcmp(causal, "1") == 0) {
                    pacing_runtime.timeline = std::make_unique<nds4mister::crash::CausalTimeline>();
                    service->timeline_ = pacing_runtime.timeline.get();
                    service->consumer_.enable_acquisition_timing(true);
                }
            }
        }
    }
    // Same authoritative register/LCD stream, rendering every frame without
    // replay or publication workers. This exposes skipped-frame lifetime bugs.
    auto oracle = std::make_unique<Hybrid3DService>(
        oracle_fixture.bytes.data(), oracle_fixture.bytes.size(), std::string{},
        false, false, true);
    if (!service->initialize() || !oracle->initialize())
        self_test_fail("matched fixture initialization");
    if (service->matched_engine_a_only_ != engine_a_only)
        self_test_fail("matched Engine B menu policy was not applied");
    std::uint64_t checked = 0, different_frames = 0;
    std::array<std::uint32_t, 2> previous{};
    std::vector<std::uint32_t> rendered_frames;
    for (std::uint32_t frame = 1; frame <= 20; ++frame) {
        // Previous packet has finished before injecting a pressure episode.
        // The real replay/renderer then skips six paired images, retains all
        // intervening state, and returns to full-rate on frames 17 through 20.
        if (recovery_test && frame == 5)
            service->matched_recovery_pacer_.can_draw(false);
        // Submit real moving geometry into the writable polygon bank before
        // the next VBlank. The reference consumes every render; the candidate
        // skips alternating output while keeping every geometry transition.
        if (frame > 10) for (auto* replay : {service.get(), oracle.get()}) {
            auto& nds = *replay->nds_;
            const auto push = [&](std::uint8_t command, std::uint32_t value) {
                nds.GPU.GPU3D.WriteExternalNormalizedCommand(command, value);
                nds.ARM9Timestamp += std::uint64_t{1} << 16;
                nds.ARM9Target = nds.ARM9Timestamp;
                nds.GPU.GPU3D.Run();
            };
            const auto vertex = [](int x, int y) {
                return (std::uint32_t(x) & 1023u) |
                    ((std::uint32_t(y) & 1023u) << 10);
            };
            const int x = static_cast<int>(frame) * 8 - 48;
            push(0x60, 0xbfff0000); push(0x10, 1); push(0x15, 0);
            push(0x20, 0x7fff); push(0x29, 0x001f00c0); push(0x40, 0);
            push(0x24, vertex(x - 80, -80));
            push(0x24, vertex(x + 80, -80));
            push(0x24, vertex(x, 80)); push(0x41, 0); push(0x50, 0);
        }
        std::vector<frame_packet::Record> records;
        auto write = [&](frame_packet::RecordKind kind, unsigned address, unsigned data) {
            records.push_back(packet_record(kind,
                static_cast<std::uint8_t>(AccessWidth::Word), 15, address, data));
        };
        write(frame_packet::RecordKind::GxRegister, 0x04000304, 0x820f);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04000000, 0x10108);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04001000, 0x11000);
        if (frame == 1) {
            records.push_back(packet_record(frame_packet::RecordKind::VramMap,
                static_cast<std::uint8_t>(AccessWidth::Byte), 8,
                0x04000243, 0x84000000));
            for (unsigned i = 0; i < 8; ++i)
                write(frame_packet::RecordKind::VramWrite, 0x06600000 + i * 4, 0x11111111);
            write(frame_packet::RecordKind::PaletteWrite, 0x05000600, 0x001f0000);
            for (unsigned i = 0; i < 128; ++i)
                write(frame_packet::RecordKind::OamWrite, 0x07000400 + i * 8, 0x0200);
            write(frame_packet::RecordKind::OamWrite, 0x07000404, 0);
        }
        // The row-zero sprite was fetched at the preceding line 262; this
        // later OAM write must not be pulled backward across that boundary.
        write(frame_packet::RecordKind::OamWrite, 0x07000400, (frame * 8) << 16);
        // Real 3D clear plane changes at VBlank; backdrop changes immediately.
        // They deliberately carry different generation numbers.
        write(frame_packet::RecordKind::GxRegister, 0x04000350,
              (31u << 16) | (((frame + 1) / 2) << 10) | ((frame + 1) / 2));
        write(frame_packet::RecordKind::PaletteWrite, 0x05000000, frame << 5);
        write(frame_packet::RecordKind::PaletteWrite, 0x05000400, frame << 5);
        for (unsigned line = 0; line <= 262; ++line) {
            if (line == 96)
                write(frame_packet::RecordKind::PaletteWrite, 0x05000400,
                      (frame + 10) << 5);
            records.push_back(packet_record(frame_packet::RecordKind::HBlank,
                0, 0, line, frame));
        }
        // The candidate takes the new packed VRAM transport; the oracle
        // still replays each original word. Compare every published pixel.
        std::vector<frame_packet::Record> packed_records;
        for (std::size_t i = 0; i < records.size(); ++i) {
            const auto& first = records[i];
            if (i + 1 < records.size() &&
                frame_packet::record_kind(first) == frame_packet::RecordKind::VramWrite &&
                frame_packet::record_tag(first) == 2 &&
                frame_packet::record_byte_enable(first) == 15 &&
                records[i+1].metadata == first.metadata &&
                records[i+1].address_or_aux == first.address_or_aux + 4) {
                packed_records.push_back(frame_packet::Record {
                    (first.metadata & ~0xffu) |
                        static_cast<std::uint32_t>(frame_packet::RecordKind::VramWritePair),
                    first.address_or_aux,
                    static_cast<std::uint32_t>(first.data) |
                        (std::uint64_t{static_cast<std::uint32_t>(records[i+1].data)} << 32)});
                ++i;
            } else {
                packed_records.push_back(first);
            }
        }
        if (frame == 1 && packed_records.size() == records.size())
            self_test_fail("matched VRAM pair oracle had no packed records");
        fixture.publish(frame, frame, frame_packet::FlagFrameEnd, packed_records);
        oracle_fixture.publish(frame, frame, frame_packet::FlagFrameEnd, records);
        if (service->poll() != PollResult::Applied ||
            oracle->poll() != PollResult::Applied)
            self_test_fail("matched stream rejected");
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (service->replay_packets_applied() != frame) {
            if (service->faulted_.load(std::memory_order_acquire) ||
                std::chrono::steady_clock::now() > deadline)
                self_test_fail("matched replay timeout");
            std::this_thread::yield();
        }
        if (service->nds_->GPU.GPU3D.RenderNumPolygons != (frame > 10 ? 1u : 0u) ||
            oracle->nds_->GPU.GPU3D.RenderNumPolygons != (frame > 10 ? 1u : 0u))
            self_test_fail("matched moving polygon was not latched");
        const bool rendered = recovery_test ?
            !(frame >= 6 && frame <= 16 && !(frame & 1u)) :
            full_rate || (frame & 1u) != 0;
        if (rendered) rendered_frames.push_back(frame);
        const auto expected_count = rendered_frames.size();
        while (service->frames_published() < expected_count) {
            if (service->publication_worker_faulted() ||
                std::chrono::steady_clock::now() > deadline)
                self_test_fail("matched publish timeout");
            std::this_thread::yield();
        }
        if (service->frames_published() != expected_count ||
            service->frames_rendered_ != expected_count)
            self_test_fail("matched cadence changed");
        if (rendered) {
            const auto& expected = oracle->arm_video_frames_[oracle->arm_video_completed_index_];
            const auto& descriptor = fixture.header->frame;
            if (descriptor.format != nds4mister::h3d::PixelFormatFullRgb666 ||
                descriptor.frame != frame)
                self_test_fail("matched descriptor frame/format");
            for (unsigned screen = 0; screen < 2; ++screen) {
                const auto expected_screen = engine_a_only ?
                    (oracle->nds_->GPU.ScreenSwap ? 0u : 1u) : screen;
                const auto* actual = reinterpret_cast<const std::uint32_t*>(
                    fixture.bytes.data() + FramebufferOffset +
                    descriptor.bank * nds4mister::h3d::FullFrameBankStride +
                    screen * nds4mister::h3d::FullFrameScreenStride);
                for (std::size_t i = 0; i < PlanePixels; ++i) {
                    if (actual[i] != (nds4mister::h3d::pack_melonds_pixel(expected[expected_screen][i]) & 0x3ffffu)) {
                        std::cerr << "MATCHED_DIAG frame=" << frame << " screen=" << screen
                                  << " pixel=" << i << " actual=" << std::hex << actual[i]
                                  << " expected=" << nds4mister::h3d::pack_melonds_pixel(expected[expected_screen][i])
                                  << std::dec << '\n';
                        self_test_fail("matched pixels differ from every-frame reference");
                    }
                    ++checked;
                }
                if (frame > 1 && previous[screen] != actual[0]) ++different_frames;
                previous[screen] = actual[0];
            }
            nds4mister::h3d::store_counter(&fixture.header->frame_ack_sequence,
                &fixture.header->frame_ack_sequence_reserved,
                fixture.header->frame_publish_sequence);
        }
        oracle_fixture.header->frame_ack_sequence = oracle_fixture.header->frame_publish_sequence;
    }
    // The 3D clear color changes every two guest frames, while B's backdrop
    // changes every frame. Consecutive full-rate pictures may legitimately
    // repeat the top-left 3D pixel even though the complete pair is new.
    if (recovery_test ? different_frames < 8 :
        different_frames != (engine_a_only ? (full_rate ? 20u : 18u) :
                              (full_rate ? 29u : 18u)))
        self_test_fail("matched fixture failed to vary both screens");
    service->stop_replay_worker();
    if (reuse_test) {
        const auto profile = service->nds_->GPU.GetRenderer().GetExternalRendererStageProfile();
        // The first ten frames change clear color only every other VBlank.
        // Full-rate output must reuse some unchanged 3D while still matching
        // every pixel of the independently rendered two-screen oracle. Half
        // rate must not reuse here: every omitted frame changes the state.
        if ((full_rate && !recovery_test && profile.ThreeDIdenticalFrames == 0) ||
            (!full_rate && profile.ThreeDIdenticalFrames != 0))
            self_test_fail("matched 3D reuse was absent or missed changed state across a skip");
        std::cout << "H3D_MATCHED_3D_REUSE_PASS full_rate=" << full_rate
                  << " recovery=" << recovery_test
                  << " engine_a_only=" << engine_a_only
                  << " identical=" << profile.ThreeDIdenticalFrames
                  << " paired_pixels=" << checked << '\n';
    }
    auto gap = packet_record(frame_packet::RecordKind::HBlank, 0, 0, 1, 21);
    service->stop_publication_worker();
    if (service->timeline_) {
        const auto input=service->timeline_->intake.snapshot(~0ull);
        const auto replay=service->timeline_->replay.snapshot(~0ull);
        const auto upload=service->timeline_->publication.snapshot(~0ull);
        const auto count=[](const auto& events, TimelineKind kind) -> std::size_t {
            return std::count_if(events.records.begin(),events.records.end(),
                [kind](const auto& r){return r.kind==static_cast<unsigned>(kind);});
        };
        const auto expected = rendered_frames.size();
        if(input.raced || replay.raced || upload.raced ||
            count(input,TimelineKind::AcquireBegin)!=20 ||
            count(input,TimelineKind::AcquireEnd)!=20 ||
            count(input,TimelineKind::InputQueued)!=20 ||
            count(replay,TimelineKind::ReplayBegin)!=20 ||
            count(replay,TimelineKind::ReplayEnd)!=20 ||
            count(replay,TimelineKind::LcdAdmission)!=20 ||
            count(replay,TimelineKind::PictureReady)!=expected ||
            count(upload,TimelineKind::UploadBegin)!=expected ||
            count(upload,TimelineKind::UploadEnd)!=expected)
            self_test_fail("causal timeline missed or duplicated paired-frame stages");
        if (reuse_test) {
            const auto reused = std::count_if(replay.records.begin(), replay.records.end(),
                [](const auto& r) {
                    return r.kind == static_cast<unsigned>(TimelineKind::PictureReady) && (r.a & 8u);
                });
            if (static_cast<std::uint64_t>(reused) != service->nds_->GPU.GetRenderer()
                    .GetExternalRendererStageProfile().ThreeDIdenticalFrames)
                self_test_fail("causal reuse flags disagree with actual renderer reuse");
        }
        for(const auto& r:upload.records) {
            const auto found = std::find(rendered_frames.begin(), rendered_frames.end(), r.frame);
            if (found == rendered_frames.end() ||
                r.sequence != 2u * (1u + static_cast<std::uint32_t>(
                    std::distance(rendered_frames.begin(), found))))
                self_test_fail("causal upload sequence does not match descriptor");
        }
        std::cout << "H3D_CAUSAL_FRAME_TRACE_PASS full_rate=" << full_rate
                  << " frames=20 pictures=" << expected << " pixels_unchanged=1\n";
    }
    if (service->pacing_trace_enabled_) {
        using M = nds4mister::crash::PacingMetric;
        const auto expected = rendered_frames.size();
        if (service->pacing_counter(M::Enabled).load() != 1 ||
            service->pacing_counter(M::Admitted).load() != expected ||
            service->pacing_counter(M::Draws).load() != expected ||
            service->pacing_counter(M::Uploads).load() != expected ||
            service->pacing_counter(M::QueuedPictures).load() != expected ||
            service->pacing_counter(M::ReplayPackets).load() != service->replay_packets_applied_.load())
            self_test_fail("pacing counters disagree with completed paired frames");
        if (service->pacing_counter(M::RecoverySkips).load() != (recovery_test ? 6u : 0u))
            self_test_fail("recovery skip reason counter");
        std::cout << "H3D_PACING_DIAGNOSTICS_PASS full_rate=" << full_rate
                  << " pictures=" << expected << " pixels_unchanged=1\n";
    }
    if (service->apply_arm_video_phase(gap))
        self_test_fail("matched mode accepted missing LCD line zero");
    std::cout << "H3D_MATCHED_DISPLAY_PASS frames=20 full_rate=" << full_rate
              << " engine_a_only=" << engine_a_only
              << " rendered=" << rendered_frames.size() << " pixels=" << checked
              << " policies=3 missing_phase_rejected=1\n";
    if (recovery_test)
        std::cout << "H3D_RECOVERY_SKIP_PASS paired_pixels=" << checked
                  << " skipped=6 resumed_full_rate=1 engine_a_only=" << engine_a_only << '\n';
}

void run_matched_reuse_texture_test()
{
    constexpr std::uint32_t Session = 0x48556677;
    Fixture fixture(Session, true, true), oracle_fixture(Session + 1, true, true);
    auto make = [](Fixture& f) {
        return std::make_unique<Hybrid3DService>(
            f.bytes.data(), f.bytes.size(), std::string{},
            true, false, true, true, true, false, nullptr, nullptr,
            true, false, false, true, true, 0, true);
    };
    auto service = make(fixture), oracle = make(oracle_fixture);
    service->matched_reuse_3d_ = true;
    oracle->matched_reuse_3d_ = false;
    if (!service->initialize() || !oracle->initialize())
        self_test_fail("matched texture reuse fixture initialization");
    for (auto* replay : {service.get(), oracle.get()}) {
        auto& nds = *replay->nds_;
        const auto push = [&](std::uint8_t command, std::uint32_t value) {
            nds.GPU.GPU3D.WriteExternalNormalizedCommand(command, value);
            nds.ARM9Timestamp += std::uint64_t{1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.GPU.GPU3D.Run();
        };
        const auto vertex = [](int x, int y) {
            return (std::uint32_t(x) & 1023u) | ((std::uint32_t(y) & 1023u) << 10);
        };
        push(0x60, 0xbfff0000); push(0x10, 1); push(0x15, 0);
        push(0x20, 0x7fff); push(0x29, 0x001f00c0);
        push(0x2a, 3u << 26); push(0x2b, 0); // 8x8, 16-color texture.
        push(0x40, 0);
        push(0x22, 0); push(0x24, vertex(-200, -200));
        push(0x22, 7u << 4); push(0x24, vertex(200, -200));
        push(0x22, 7u << 20); push(0x24, vertex(0, 200));
        push(0x41, 0); push(0x50, 0);
    }
    std::uint64_t checked = 0;
    std::array<std::array<std::uint32_t, 2>, 18> center{};
    for (std::uint32_t frame = 1; frame <= 17; ++frame) {
        std::vector<frame_packet::Record> records;
        const auto write = [&](frame_packet::RecordKind kind, unsigned address, unsigned data) {
            records.push_back(packet_record(kind,
                static_cast<std::uint8_t>(AccessWidth::Word), 15, address, data));
        };
        const auto map = [&](unsigned bank, unsigned value) {
            records.push_back(packet_record(frame_packet::RecordKind::VramMap,
                static_cast<std::uint8_t>(AccessWidth::Byte), 1u << (bank & 3u),
                0x04000240 + bank, value << ((bank & 3u) * 8u)));
        };
        // Power-off resets the latched render plane immediately. Cover both
        // remaining off across pictures and off/on within one picture: a
        // guard that compares only the final power bits misses the latter.
        if (frame == 15)
            write(frame_packet::RecordKind::GxRegister, 0x04000304, 0x820b);
        write(frame_packet::RecordKind::GxRegister, 0x04000304,
            frame == 11 || frame == 12 ? 0x820b : 0x820f);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04000000, 0x10108);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04001000, 0x10000);
        write(frame_packet::RecordKind::GxRegister, 0x04000060, 1); // Texture mapping enabled.
        write(frame_packet::RecordKind::GxRegister, 0x04000350,
            (31u << 16) | (frame >= 9 ? 0x4210u : 0u));
        if (frame == 1 || frame == 4) {
            map(0, 0x80);
            for (unsigned i = 0; i < 8; ++i)
                write(frame_packet::RecordKind::VramWrite, 0x06800000 + i * 4,
                    frame == 1 ? 0x11111111 : 0x22222222);
            map(0, 0x83);
        }
        if (frame == 1 || frame == 6) {
            map(4, 0x80);
            write(frame_packet::RecordKind::VramWrite, 0x06880000, 0x001f0000);
            write(frame_packet::RecordKind::VramWrite, 0x06880004,
                frame == 1 ? 0x03e0 : 0x7c00);
            map(4, 0x83);
        }
        if (frame == 8)
            write(frame_packet::RecordKind::Gpu2DRegister, 0x04000010, 7);
        for (unsigned line = 0; line <= 262; ++line)
            records.push_back(packet_record(frame_packet::RecordKind::HBlank, 0, 0, line, frame));
        fixture.publish(frame, frame, frame_packet::FlagFrameEnd, records);
        oracle_fixture.publish(frame, frame, frame_packet::FlagFrameEnd, records);
        if (service->poll() != PollResult::Applied || oracle->poll() != PollResult::Applied)
            self_test_fail("matched texture reuse stream rejected");
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        for (auto* replay : {service.get(), oracle.get()}) {
            while (replay->replay_packets_applied() < frame || replay->frames_published() < frame) {
                if (replay->faulted_.load(std::memory_order_acquire) ||
                    replay->publication_worker_faulted() || std::chrono::steady_clock::now() > deadline)
                    self_test_fail("matched texture reuse replay timeout");
                std::this_thread::yield();
            }
        }
        const auto pixels = [](Fixture& f) {
            return reinterpret_cast<const std::uint32_t*>(f.bytes.data() + FramebufferOffset +
                f.header->frame.bank * nds4mister::h3d::FullFrameBankStride);
        };
        const auto* actual = pixels(fixture);
        const auto* expected = pixels(oracle_fixture);
        for (unsigned screen = 0; screen < 2; ++screen) {
            const auto offset = screen * nds4mister::h3d::FullFrameScreenStride / sizeof(std::uint32_t);
            for (std::size_t i = 0; i < PlanePixels; ++i) {
                if (actual[offset + i] != expected[offset + i]) {
                    std::cerr << "REUSE_TEXTURE_DIAG frame=" << frame << " screen=" << screen
                              << " pixel=" << i << '\n';
                    self_test_fail("matched reuse changed textured paired pixels");
                }
                ++checked;
            }
            center[frame][screen] = actual[offset + 96 * PlaneWidth + 128];
        }
        const bool reused = service->nds_->GPU.GetRenderer().Is3DFrameIdentical();
        if (((frame == 3 || frame == 5 || frame == 7 || frame == 8) && !reused) ||
            ((frame == 1 || frame == 2 || frame == 4 || frame == 6 || frame == 10 ||
              frame == 11 || frame == 12 || frame == 15) && reused))
            self_test_fail("matched reuse ignored texture/palette/state invalidation");
        for (auto* f : {&fixture, &oracle_fixture})
            nds4mister::h3d::store_counter(&f->header->frame_ack_sequence,
                &f->header->frame_ack_sequence_reserved, f->header->frame_publish_sequence);
    }
    if (center[3] == center[4] || center[5] == center[6])
        self_test_fail("matched texture/palette changes had no visible effect");
    if (center[10] == center[11] || center[14] == center[15])
        self_test_fail("matched power resets had no visible effect");
    service->stop_replay_worker(); oracle->stop_replay_worker();
    service->stop_publication_worker(); oracle->stop_publication_worker();
    std::cout << "H3D_MATCHED_REUSE_TEXTURE_PASS paired_pixels=" << checked
              << " texture_write=1 palette_write=1 scroll=1 clear_state=1 power_off=1 power_cycle=1\n";
}

void run_matched_reuse_history_test()
{
    constexpr std::uint32_t Session = 0x49556677;
    Fixture fixture(Session, true, true), oracle_fixture(Session + 1, true, true);
    const auto make = [](Fixture& f, bool full_rate) {
        return std::make_unique<Hybrid3DService>(
            f.bytes.data(), f.bytes.size(), std::string{},
            true, false, true, true, true, false, nullptr, nullptr,
            true, false, false, true, full_rate, 0, true);
    };
    auto service = make(fixture, false), oracle = make(oracle_fixture, true);
    service->matched_reuse_3d_ = true;
    oracle->matched_reuse_3d_ = false;
    if (!service->initialize() || !oracle->initialize())
        self_test_fail("matched reuse history initialization");
    const auto geometry = [](melonDS::NDS& nds, unsigned version, unsigned triangles = 1) {
        const auto push = [&](std::uint8_t command, std::uint32_t value) {
            nds.GPU.GPU3D.WriteExternalNormalizedCommand(command, value);
            nds.ARM9Timestamp += std::uint64_t{1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.GPU.GPU3D.Run();
        };
        const auto vertex = [](int x, int y) {
            return (std::uint32_t(x) & 1023u) | ((std::uint32_t(y) & 1023u) << 10);
        };
        if (version) {
            push(0x60, 0xbfff0000); push(0x10, 1); push(0x15, 0);
            push(0x20, version == 1 ? 0x7fff : version == 2 ? 0x001f : 0x7c00);
            push(0x29, 0x001f00c0);
            const int x = version == 2 ? 80 : 0;
            for (unsigned i = 0; i < triangles; ++i) {
                push(0x40, 0);
                push(0x24, vertex(x - 160, -160));
                push(0x24, vertex(x + 160, -160));
                push(0x24, vertex(x, 160)); push(0x41, 0);
            }
        }
        // An empty SWAP must invalidate retained nonempty geometry too.
        push(0x50, 0);
    };
    std::array<std::array<std::uint64_t, 2>, 34> hashes{};
    std::array<unsigned, 7> reuse_gaps{};
    std::uint64_t checked = 0, published = 0, reuses = 0;
    std::uint32_t last_picture = 0;
    unsigned engine_a_screen = 0;
    for (std::uint32_t frame = 1; frame <= 33; ++frame) {
        if (frame == 1 || frame == 7 || frame == 13 || frame == 17) {
            const unsigned version = frame == 1 ? 1 : frame == 7 ? 2 : frame == 13 ? 0 : 3;
            geometry(*service->nds_, version);
            geometry(*oracle->nds_, version);
        }
        // Extend selected half-rate omissions while replaying every record.
        // The worker is idle after the preceding packet's completion fence.
        const bool extend_skip = frame == 11 || frame == 12 ||
            frame == 23 || frame == 24 || (frame >= 29 && frame <= 32);
        if (extend_skip) service->arm_video_skipped_frames_ = 0;
        const bool rendered = (frame & 1u) && !extend_skip;
        if (rendered) ++published;
        std::vector<frame_packet::Record> records;
        const auto write = [&](frame_packet::RecordKind kind, unsigned address, unsigned data) {
            records.push_back(packet_record(kind,
                static_cast<std::uint8_t>(AccessWidth::Word), 15, address, data));
        };
        if (frame == 1) {
            write(frame_packet::RecordKind::GxRegister, 0x04000304, 0x820f);
            write(frame_packet::RecordKind::Gpu2DRegister, 0x04000000, 0x10108);
            write(frame_packet::RecordKind::Gpu2DRegister, 0x04001000, 0x10000);
        }
        // Power off and back on entirely inside the longer skipped interval.
        // The final power bits match the retained picture, but its geometry
        // was discarded; VBlank 24 makes the adjacent hint true again.
        if (frame == 22 || frame == 23)
            write(frame_packet::RecordKind::GxRegister, 0x04000304,
                frame == 22 ? 0x820b : 0x820f);
        write(frame_packet::RecordKind::PaletteWrite, 0x05000000, frame & 31u);
        write(frame_packet::RecordKind::PaletteWrite, 0x05000400, (frame & 31u) << 5);
        for (unsigned line = 0; line <= 262; ++line) {
            if (line == 96)
                write(frame_packet::RecordKind::PaletteWrite, 0x05000400,
                    ((frame + 7u) & 31u) << 10);
            // Frame 3 has already completed its old pixels at line 191.
            // VBlank 3 changes state; skipped VBlank 4 reports identical.
            // Frame 5 must compare against retained history, not that hint.
            if (line == 192 && (frame == 1 || frame == 3))
                write(frame_packet::RecordKind::GxRegister, 0x04000350,
                    (31u << 16) | (frame == 1 ? 0x001fu : 0x03e0u));
            records.push_back(packet_record(frame_packet::RecordKind::HBlank,
                0, 0, line, frame));
        }
        fixture.publish(frame, frame, frame_packet::FlagFrameEnd, records);
        oracle_fixture.publish(frame, frame, frame_packet::FlagFrameEnd, records);
        if (service->poll() != PollResult::Applied || oracle->poll() != PollResult::Applied)
            self_test_fail("matched reuse history stream rejected");
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        for (auto* replay : {service.get(), oracle.get()}) {
            const auto expected = replay == service.get() ? published : frame;
            while (replay->replay_packets_applied() < frame || replay->frames_published() < expected) {
                if (replay->faulted_.load(std::memory_order_acquire) ||
                    replay->publication_worker_faulted() || std::chrono::steady_clock::now() > deadline)
                    self_test_fail("matched reuse history replay timeout");
                std::this_thread::yield();
            }
            if (replay->frames_published() != expected || replay->frames_rendered_ != expected)
                self_test_fail("matched reuse history cadence changed");
        }
        if (rendered) {
            const auto pixels = [](Fixture& f) {
                return reinterpret_cast<const std::uint32_t*>(f.bytes.data() + FramebufferOffset +
                    f.header->frame.bank * nds4mister::h3d::FullFrameBankStride);
            };
            const auto* actual = pixels(fixture);
            const auto* expected = pixels(oracle_fixture);
            engine_a_screen = service->nds_->GPU.ScreenSwap ? 0u : 1u;
            if (fixture.header->frame.frame != frame || oracle_fixture.header->frame.frame != frame)
                self_test_fail("matched reuse history paired wrong LCD frames");
            for (unsigned screen = 0; screen < 2; ++screen) {
                const auto offset = screen * nds4mister::h3d::FullFrameScreenStride / sizeof(std::uint32_t);
                auto hash = std::uint64_t{1469598103934665603ULL};
                for (std::size_t i = 0; i < PlanePixels; ++i) {
                    if (actual[offset + i] != expected[offset + i]) {
                        std::cerr << "REUSE_HISTORY_DIAG frame=" << frame << " screen=" << screen
                                  << " pixel=" << i << '\n';
                        self_test_fail("matched skipped-history pixels differ from forced oracle");
                    }
                    hash = (hash ^ actual[offset + i]) * 1099511628211ULL;
                    ++checked;
                }
                hashes[frame][screen] = hash;
            }
            const bool expected_reuse = frame == 7 || frame == 13 || frame == 17 ||
                frame == 21 || frame == 27 || frame == 33;
            const bool reused = service->nds_->GPU.GetRenderer().Is3DFrameIdentical();
            if (reused != expected_reuse) {
                std::cerr << "REUSE_HISTORY_DIAG frame=" << frame << " reused=" << reused
                          << " expected=" << expected_reuse << '\n';
                self_test_fail("matched reuse history failed fresh/reused expectation");
            }
            reuses += reused;
            if (reused) {
                const auto gap = frame - last_picture;
                if (gap >= reuse_gaps.size())
                    self_test_fail("matched history reuse gap exceeded fixture schedule");
                ++reuse_gaps[gap];
            }
            last_picture = frame;
            if (frame == 5 || frame == 9 || frame == 15 || frame == 25) {
                if (!(service->matched_3d_trace_flags_ & 1u) ||
                    (service->matched_3d_trace_flags_ & 16u))
                    self_test_fail("matched history fixture missed stale adjacent identity hint");
            }
            if (expected_reuse && ((service->matched_3d_trace_flags_ & 2u) ||
                                  !(service->matched_3d_trace_flags_ & 16u)))
                self_test_fail("matched history reuse was not across a retained-state gap");
        }
        for (auto* f : {&fixture, &oracle_fixture})
            nds4mister::h3d::store_counter(&f->header->frame_ack_sequence,
                &f->header->frame_ack_sequence_reserved, f->header->frame_publish_sequence);
    }
    for (const auto& pair : {std::pair{3u, 5u}, std::pair{7u, 9u},
                            std::pair{13u, 15u}, std::pair{21u, 25u}})
        if (hashes[pair.first][engine_a_screen] == hashes[pair.second][engine_a_screen])
            self_test_fail("matched history invalidation had no visible Engine A effect");
    if (hashes[7][1u - engine_a_screen] == hashes[13][1u - engine_a_screen] ||
        hashes[27][1u - engine_a_screen] == hashes[33][1u - engine_a_screen])
        self_test_fail("matched history reused stale Engine B output");
    service->stop_replay_worker(); oracle->stop_replay_worker();
    service->stop_publication_worker(); oracle->stop_publication_worker();
    if (service->nds_->GPU.GetRenderer().GetExternalRendererStageProfile().ThreeDIdenticalFrames != reuses)
        self_test_fail("matched history reuse count disagrees with renderer");
    if (reuse_gaps[2] != 4 || reuse_gaps[4] != 1 || reuse_gaps[6] != 1)
        self_test_fail("matched history missed half-rate or multiple-skip reuse");
    std::cout << "H3D_MATCHED_REUSE_HISTORY_PASS pictures=" << published
              << " reuses=" << reuses << " paired_pixels=" << checked
              << " stale_clear=1 stale_geometry=1 empty_swap=1 power_cycle=1"
              << " reuse_gap2=" << reuse_gaps[2] << " reuse_gap4=" << reuse_gaps[4]
              << " reuse_gap6=" << reuse_gaps[6] << '\n';
    service.reset(); oracle.reset();

    // A canceled raster may have the same architectural revision as its
    // successor. Exercise the renderer's separate recovery veto with an
    // explicitly true identity hint, using the established delayed-band test
    // setup so cancellation is observed before the raster finishes.
    constexpr std::array<const char*, 4> names{{
        "NDS4MISTER_DUAL_CORE_3D", "NDS4MISTER_ADAPTIVE_RASTER_SPLIT",
        "NDS4MISTER_RASTER_BAND_QUEUE", "NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER"}};
    std::array<std::optional<std::string>, names.size()> saved_environment;
    for (std::size_t i = 0; i < names.size(); ++i) {
        if (const char* value = std::getenv(names[i])) saved_environment[i] = value;
        setenv(names[i], "1", 1);
    }
    const auto make_nds = [] {
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds->Reset();
        nds->GPU.GPU3D.SetEnabled(true, true);
        nds->GPU.GPU3D.SetExternalCommandReplay(true);
        nds->GPU.GPU3D.SetHighResolutionCoordinatesEnabled(false);
        melonDS::RendererSettings settings{
            1, true, false, false, false, false, false, true, true};
        nds->GPU.GetRenderer().SetRenderSettings(settings);
        nds->GPU.GetRenderer().Finish3DRendering();
        return nds;
    };
    auto canceled = make_nds(), fresh = make_nds();
    for (auto* nds : {canceled.get(), fresh.get()}) {
        geometry(*nds, 1, 32);
        nds->GPU.GPU3D.VBlank();
    }
    auto& gpu3d = canceled->GPU.GPU3D;
    auto& renderer = canceled->GPU.GetRenderer();
    auto& fresh_renderer = fresh->GPU.GetRenderer();
    const auto revision = gpu3d.RenderStateRevision;
    renderer.Start3DRendering();
    if (!renderer.Request3DRenderingCancellation())
        self_test_fail("reuse history raster did not accept cancellation");
    renderer.Finish3DRendering();
    if (!renderer.Was3DRenderingCanceled())
        self_test_fail("reuse history delayed raster did not observe cancellation");
    const auto before_recovery = renderer.GetExternalRendererStageProfile();
    gpu3d.RenderFrameIdentical = true;
    renderer.Start3DRendering();
    fresh_renderer.Start3DRendering();
    renderer.Finish3DRendering();
    fresh_renderer.Finish3DRendering();
    const auto recovered = renderer.GetExternalRendererStageProfile();
    if (renderer.Is3DFrameIdentical() || renderer.Was3DRenderingCanceled() ||
        gpu3d.RenderStateRevision != revision ||
        recovered.ThreeDRasterRecoveryFrames != before_recovery.ThreeDRasterRecoveryFrames + 1 ||
        recovered.ThreeDIdenticalFrames != before_recovery.ThreeDIdenticalFrames)
        self_test_fail("retained revision bypassed raster cancellation recovery");
    for (unsigned y = 0; y < PlaneHeight; ++y)
        if (std::memcmp(renderer.Get3DScanline(y), fresh_renderer.Get3DScanline(y),
                PlaneWidth * sizeof(std::uint32_t)))
            self_test_fail("reuse history recovery pixels differ from fresh raster");
    std::array<melonDS::u64, 3> recovered_hashes{}, fresh_hashes{}, reused_hashes{};
    renderer.Get3DNativeBufferHashes(recovered_hashes.data());
    fresh_renderer.Get3DNativeBufferHashes(fresh_hashes.data());
    if (recovered_hashes != fresh_hashes)
        self_test_fail("reuse history recovery native buffers differ from fresh raster");
    renderer.Start3DRendering();
    renderer.Finish3DRendering();
    renderer.Get3DNativeBufferHashes(reused_hashes.data());
    const auto reused_profile = renderer.GetExternalRendererStageProfile();
    if (!renderer.Is3DFrameIdentical() || reused_hashes != recovered_hashes ||
        reused_profile.ThreeDIdenticalFrames != recovered.ThreeDIdenticalFrames + 1 ||
        reused_profile.ThreeDRasterRecoveryFrames != recovered.ThreeDRasterRecoveryFrames)
        self_test_fail("reuse history recovery did not re-enable stable reuse");

    // Revision is renderer history, not serialized hardware state. Neither
    // resetting nor repeatedly loading an older state may rewind it to a
    // revision whose pre-reset pixels are still retained by a consumer.
    gpu3d.RenderFrameIdentical = true;
    gpu3d.Reset();
    if (gpu3d.RenderStateRevision <= revision || gpu3d.RenderFrameIdentical)
        self_test_fail("GPU3D reset retained render history");
    melonDS::Savestate saved;
    const auto saved_revision = gpu3d.RenderStateRevision;
    gpu3d.DoSavestate(&saved);
    saved.Finish();
    if (saved.Error || gpu3d.RenderStateRevision != saved_revision)
        self_test_fail("GPU3D save changed render revision");
    for (unsigned attempt = 0; attempt < 2; ++attempt) {
        const auto before_reset = gpu3d.RenderStateRevision;
        gpu3d.Reset();
        if (gpu3d.RenderStateRevision <= before_reset)
            self_test_fail("GPU3D reset rewound render revision");
        const auto before_load = gpu3d.RenderStateRevision;
        gpu3d.RenderFrameIdentical = true;
        melonDS::Savestate load(saved.Buffer(), saved.Length(), false);
        if (load.Error) self_test_fail("GPU3D history state header invalid");
        gpu3d.DoSavestate(&load);
        if (load.Error || gpu3d.RenderStateRevision <= before_load || gpu3d.RenderFrameIdentical)
            self_test_fail("GPU3D load rewound or retained render history");
    }
    canceled.reset(); fresh.reset();
    for (std::size_t i = 0; i < names.size(); ++i) {
        if (saved_environment[i]) setenv(names[i], saved_environment[i]->c_str(), 1);
        else unsetenv(names[i]);
    }
    std::cout << "H3D_MATCHED_REUSE_INVALIDATION_PASS cancellation=1 recovery_pixels="
              << PlanePixels << " stable_reuse=1 resets=3 old_state_loads=2\n";
}

void run_matched_catchup_test(bool full_rate = false)
{
    constexpr std::uint32_t Session = 0x55667788;
    Fixture fixture(Session, true, true), reference_fixture(Session + 1, true);
    nds4mister::crash::FpgaRuntimeTelemetry pacing_runtime;
    // Stop only the replay thread, so a deterministic burst can be admitted
    // through the real validated input queue before draining its exact slots.
    // Normal asynchronous replay is covered by run_matched_display_test().
    auto service = std::make_unique<Hybrid3DService>(
        fixture.bytes.data(), fixture.bytes.size(), std::string{},
        false, false, true, true, false, false, nullptr, nullptr,
        true, false, false, true, full_rate);
    if (const char* trace = std::getenv("NDS4MISTER_STANDALONE_PACING_TRACE")) {
        if (std::strcmp(trace, "1") == 0) {
            service->runtime_telemetry_ = &pacing_runtime;
            service->pacing_trace_enabled_ = true;
        }
    }
    auto reference = std::make_unique<Hybrid3DService>(
        reference_fixture.bytes.data(), reference_fixture.bytes.size(),
        std::string{}, false, false, true);
    if (!service->initialize() || !reference->initialize())
        self_test_fail("matched catchup initialization");
    service->stop_replay_worker();

    const auto records_for = [](std::uint32_t frame) {
        std::vector<frame_packet::Record> records;
        auto write = [&](frame_packet::RecordKind kind, unsigned addr, unsigned data) {
            records.push_back(packet_record(kind,
                static_cast<std::uint8_t>(AccessWidth::Word), 15, addr, data));
        };
        auto gx = [&](unsigned command, unsigned value) {
            records.push_back(packet_record(frame_packet::RecordKind::GxCommand,
                command, 0, 0, value));
        };
        write(frame_packet::RecordKind::GxRegister, 0x04000304, 0x820f);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04000000, 0x10108);
        write(frame_packet::RecordKind::Gpu2DRegister, 0x04001000, 0x11000);
        if (frame == 1) {
            records.push_back(packet_record(frame_packet::RecordKind::VramMap,
                static_cast<std::uint8_t>(AccessWidth::Byte), 8,
                0x04000243, 0x84000000));
            for (unsigned i = 0; i < 8; ++i)
                write(frame_packet::RecordKind::VramWrite, 0x06600000 + i * 4, 0x11111111);
            write(frame_packet::RecordKind::PaletteWrite, 0x05000600, 0x001f0000);
            for (unsigned i = 0; i < 128; ++i)
                write(frame_packet::RecordKind::OamWrite, 0x07000400 + i * 8, 0x0200);
            write(frame_packet::RecordKind::OamWrite, 0x07000404, 0);
        }
        write(frame_packet::RecordKind::OamWrite, 0x07000400, ((frame % 29) * 8) << 16);
        const unsigned color = (frame % 30) + 1;
        write(frame_packet::RecordKind::GxRegister, 0x04000350,
            (31u << 16) | (color << 10) | color);
        write(frame_packet::RecordKind::PaletteWrite, 0x05000000, color << 5);
        write(frame_packet::RecordKind::PaletteWrite, 0x05000400, color << 5);
        gx(0x60, 0xbfff0000); gx(0x10, 1); gx(0x15, 0);
        gx(0x20, 0x7fff); gx(0x29, 0x001f00c0); gx(0x40, 0);
        const int x = static_cast<int>(frame % 16) * 8 - 60;
        const auto vertex = [](int x, int y) {
            return (std::uint32_t(x) & 1023u) | ((std::uint32_t(y) & 1023u) << 10);
        };
        gx(0x24, vertex(x - 80, -80)); gx(0x24, vertex(x + 80, -80));
        gx(0x24, vertex(x, 80)); gx(0x41, 0);
        for (unsigned line = 0; line <= 262; ++line) {
            if (line == 96)
                write(frame_packet::RecordKind::PaletteWrite, 0x05000400,
                    ((color + 7) % 31) << 5);
            records.push_back(packet_record(frame_packet::RecordKind::HBlank,
                0, 0, line, frame));
        }
        // SWAP is a packet terminal; its geometry latches on the following
        // VBlank even if no picture is selected for that guest frame.
        gx(0x50, 0);
        return records;
    };

    std::uint32_t frame = 0, drawn = 0, recovered = 0;
    std::uint64_t checked = 0;
    auto burst = [&](unsigned count) {
        const auto first = frame + 1;
        const auto last = frame + count;
        for (unsigned f = first; f <= last; ++f) {
            fixture.publish(f, f, frame_packet::FlagFrameEnd, records_for(f));
            if (service->poll() != PollResult::Applied)
                self_test_fail("matched burst was not durably queued");
        }
        if (service->replay_queue_count() != count)
            self_test_fail("matched burst queue accounting");
        const auto draws_before = drawn;
        for (unsigned f = first; f <= last; ++f) {
            reference_fixture.publish(f, f, frame_packet::FlagFrameEnd, records_for(f));
            if (reference->poll() != PollResult::Applied)
                self_test_fail("matched catchup reference replay");
            const auto snapshot = service->replay_state_.consumer_snapshot();
            auto& packet = service->replay_queue_[service->replay_read_index_];
            service->replay_read_index_ =
                (service->replay_read_index_ + 1) % Hybrid3DService::ReplayArenaCapacity;
            service->replay_state_.claim(snapshot.claimed + 1);
            const auto before = service->frames_rendered_.load();
            if (packet.header.frame != f || !service->apply_replay_packet(packet))
                self_test_fail("matched catchup authoritative replay");
            packet.records.clear();
            if (service->nds_->GPU.GPU3D.ExternalGeometryDiscardInProgress() ||
                service->nds_->GPU.GPU3D.RenderNumPolygons !=
                    reference->nds_->GPU.GPU3D.RenderNumPolygons)
                self_test_fail("matched catchup discarded authoritative geometry");
            if (service->frames_rendered_.load() != before) {
                if (last - f > 1 || service->replay_queue_count() > 4)
                    self_test_fail("matched catchup drew obsolete queued picture");
                ++drawn;
                const auto& descriptor = fixture.header->frame;
                if (descriptor.frame != f || descriptor.format != 2)
                    self_test_fail("matched catchup lost selected frame identity");
                const auto& expected = reference->arm_video_frames_[reference->arm_video_completed_index_];
                for (unsigned screen = 0; screen < 2; ++screen) {
                    const auto* actual = reinterpret_cast<const std::uint32_t*>(
                        fixture.bytes.data() + FramebufferOffset +
                        descriptor.bank * nds4mister::h3d::FullFrameBankStride +
                        screen * nds4mister::h3d::FullFrameScreenStride);
                    for (std::size_t i = 0; i < PlanePixels; ++i) {
                        if (actual[i] != (nds4mister::h3d::pack_melonds_pixel(expected[screen][i]) & 0x3ffffu))
                            self_test_fail("matched catchup pixels differ after long skip");
                        ++checked;
                    }
                }
            }
            fixture.header->frame_ack_sequence = fixture.header->frame_publish_sequence;
            reference_fixture.header->frame_ack_sequence = reference_fixture.header->frame_publish_sequence;
        }
        if (service->replay_queue_count() != 0 ||
            fixture.header->hps_fault_bits || fixture.header->fpga_fault_bits)
            self_test_fail("matched catchup failed to drain without faults");
        if (count > 1) {
            if (drawn == draws_before || drawn > draws_before + (full_rate ? 2u : 1u))
                self_test_fail("matched catchup did not resume at recent complete picture");
            ++recovered;
        }
        frame = last;
    };
    burst(512); // Includes cold admission, maximum backlog and a long sprite gap.
    for (unsigned i = 0; i < 16; ++i) burst(1);
    for (unsigned i = 0; i < 4; ++i) {
        burst(64);
        for (unsigned n = 0; n < 8; ++n) burst(1);
    }
    if (service->replay_queue_high_water_.load() != 512 ||
        service->replay_queue_full_polls_.load() != 0 ||
        service->frame_drop_replay_budget_.load() < 700 ||
        drawn != (full_rate ? 58u : 29u) || recovered != 5)
        self_test_fail("matched catchup stress did not exercise recovery");
    if (service->pacing_trace_enabled_) {
        using M = nds4mister::crash::PacingMetric;
        const auto rejected = service->pacing_counter(M::AgeOnly).load() +
            service->pacing_counter(M::PacketsOnly).load() +
            service->pacing_counter(M::AgeAndPackets).load();
        if (rejected != service->frame_drop_replay_budget_.load() ||
            service->pacing_counter(M::Draws).load() != drawn)
            self_test_fail("pacing diagnostics miscounted backlog recovery");
        std::cout << "H3D_PACING_REJECTIONS_PASS full_rate=" << full_rate
                  << " rejected=" << rejected << " restored_pictures=" << drawn << '\n';
    }
    std::cout << "H3D_MATCHED_CATCHUP_PASS full_rate=" << full_rate << " frames=" << frame
              << " rendered=" << drawn << " pixels=" << checked
              << " burst_recoveries=" << recovered
              << " injected_queue_high_water=512 full_polls=0\n";

    service.reset();
    reference.reset();
    Fixture async_fixture(Session + 2, true, true), async_reference(Session + 3, true);
    service = std::make_unique<Hybrid3DService>(
        async_fixture.bytes.data(), async_fixture.bytes.size(), std::string{},
        true, false, true, true, false, false, nullptr, nullptr,
        true, false, false, true, full_rate);
    reference = std::make_unique<Hybrid3DService>(
        async_reference.bytes.data(), async_reference.bytes.size(),
        std::string{}, false, false, true);
    if (!service->initialize() || !reference->initialize())
        self_test_fail("matched concurrent catchup initialization");
    service->stop_replay_worker();
    auto expected = std::make_unique<Hybrid3DService::FullVideoBuffer>();
    auto expected_last = std::make_unique<Hybrid3DService::FullVideoBuffer>();
    std::vector<std::uint32_t> retained;
    std::uint32_t retained_bank = 0, retained_frame = 0;
    for (unsigned batch = 0; batch < 2; ++batch) {
        const unsigned last = (batch + 1) * 512;
        for (unsigned f = batch * 512 + 1; f <= last; ++f) {
            const auto records = records_for(f);
            async_fixture.publish(f, f, frame_packet::FlagFrameEnd, records);
            if (service->poll() != PollResult::Applied)
                self_test_fail("matched concurrent queue admission");
            async_reference.publish(f, f, frame_packet::FlagFrameEnd, records);
            if (reference->poll() != PollResult::Applied)
                self_test_fail("matched concurrent reference");
            if (f == last - 1)
                *expected = reference->arm_video_frames_[reference->arm_video_completed_index_];
            if (f == last)
                *expected_last = reference->arm_video_frames_[reference->arm_video_completed_index_];
            async_reference.header->frame_ack_sequence = async_reference.header->frame_publish_sequence;
        }
        service->start_replay_worker();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        while (service->replay_packets_applied() != last) {
            if (service->faulted_.load(std::memory_order_acquire) ||
                std::chrono::steady_clock::now() > deadline)
                self_test_fail("matched concurrent drain stalled");
            std::this_thread::yield();
        }
        service->stop_replay_worker();
        if (service->frames_rendered_.load() != (batch + 1) * (full_rate ? 2u : 1u) ||
            service->replay_queue_count() != 0 || service->replay_queue_full_polls_.load())
            self_test_fail("matched concurrent replay did not drain cheaply");
        if (batch != 0) {
            // Delayed scanout acknowledgement must not be a replay barrier,
            // and the published bank must remain immutable while it is held.
            if (service->frames_published() != 1 || async_fixture.header->frame.frame != retained_frame)
                self_test_fail("matched held ACK was bypassed");
            for (unsigned screen = 0; screen < 2; ++screen) {
                const auto* actual = reinterpret_cast<const std::uint32_t*>(
                    async_fixture.bytes.data() + FramebufferOffset +
                    retained_bank * nds4mister::h3d::FullFrameBankStride +
                    screen * nds4mister::h3d::FullFrameScreenStride);
                if (std::memcmp(actual, retained.data() + screen * PlanePixels, PlaneBytes) != 0)
                    self_test_fail("matched publication bank overwritten before ACK");
            }
            nds4mister::h3d::store_counter(&async_fixture.header->frame_ack_sequence,
                &async_fixture.header->frame_ack_sequence_reserved,
                async_fixture.header->frame_publish_sequence);
        }
        while (service->frames_published() != batch + 1) {
            if (service->publication_worker_faulted() ||
                std::chrono::steady_clock::now() > deadline)
                self_test_fail("matched concurrent publication did not recover");
            std::this_thread::yield();
        }
        // No more queued work exists, so the descriptor and both banks are
        // stable until the explicit acknowledgement in the next iteration.
        const auto descriptor = async_fixture.header->frame;
        // The first publication may precede the final queued frame. After
        // the held ACK, only the newest completed pair may be released.
        const bool correct_frame = full_rate ?
            (batch == 0 ? (descriptor.frame == last - 1 || descriptor.frame == last) :
                descriptor.frame == last) : descriptor.frame == last - 1;
        if (!correct_frame || descriptor.format != 2)
            self_test_fail("matched concurrent publication picked an old pair");
        retained.clear();
        retained_bank = descriptor.bank;
        retained_frame = descriptor.frame;
        const auto& expected_pair = descriptor.frame == last ? *expected_last : *expected;
        for (unsigned screen = 0; screen < 2; ++screen) {
            const auto* actual = reinterpret_cast<const std::uint32_t*>(
                async_fixture.bytes.data() + FramebufferOffset +
                descriptor.bank * nds4mister::h3d::FullFrameBankStride +
                screen * nds4mister::h3d::FullFrameScreenStride);
            for (std::size_t i = 0; i < PlanePixels; ++i)
                if (actual[i] != (nds4mister::h3d::pack_melonds_pixel(expected_pair[screen][i]) & 0x3ffffu))
                    self_test_fail("matched concurrent recovery pixel mismatch");
            retained.insert(retained.end(), actual, actual + PlanePixels);
        }
    }
    std::cout << "H3D_MATCHED_CONCURRENT_PASS frames=1024 full_rate=" << full_rate
              << " rendered=" << (full_rate ? 4 : 2)
              << " pixels=196608 delayed_ack=1 published_banks_immutable=1\n";
}

void run_gx_readback_swap_self_test()
{
    const auto gx = [](std::uint8_t tag, std::uint32_t word) {
        return packet_record(frame_packet::RecordKind::GxCommand, tag, 0, 0, word);
    };
    const auto phase = [](unsigned line) {
        return packet_record(frame_packet::RecordKind::HBlank, 0, 0, line, 1);
    };
    for (unsigned prefix_mode : {0u, 1u, 2u})
    for (bool asynchronous : {false, true}) {
        Fixture fixture(asynchronous ? 911 : 910, true, true);
        nds4mister::crash::FpgaRuntimeTelemetry pacing_runtime;
        if (asynchronous)
            pacing_runtime.timeline = std::make_unique<nds4mister::crash::CausalTimeline>();
        auto owned_service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(), std::string{},
            false, false, true, asynchronous, false, false, &pacing_runtime, nullptr,
            false, false, false, true, true, prefix_mode);
        auto& service = *owned_service;
        if (!service.initialize()) self_test_fail("readback SWAP fixture init");
        auto* reply = reinterpret_cast<std::uint32_t*>(
            fixture.bytes.data() + gx_readback::MappingOffset);
        const auto submit = [&](unsigned sequence, unsigned frame, unsigned flags,
                                std::vector<frame_packet::Record> records) {
            const bool inspect_early_reply = asynchronous && prefix_mode == 2 &&
                (sequence == 3 || sequence == 4);
            if (inspect_early_reply) service.stop_replay_worker();
            const auto prior_commit = load_acquire(reply + gx_readback::CommitWord);
            fixture.publish(sequence, frame, flags, records);
            if (service.poll() != PollResult::Applied)
                self_test_fail("readback SWAP packet rejected");
            if (inspect_early_reply) {
                const auto commit = load_acquire(reply + gx_readback::CommitWord);
                if (sequence == 3 && commit != prior_commit)
                    self_test_fail("busy SWAP prefix bypassed ordered replay");
                if (sequence == 4 && commit != 4)
                    self_test_fail("settled prefix did not resume early replies");
                service.start_replay_worker();
            }
            if (asynchronous) {
                const auto deadline = std::chrono::steady_clock::now() +
                    std::chrono::seconds(2);
                while (service.replay_packets_applied() < sequence &&
                       std::chrono::steady_clock::now() < deadline)
                    std::this_thread::yield();
                if (service.replay_packets_applied() != sequence)
                    self_test_fail("readback SWAP prefix waited for future input");
            }
        };
        submit(1, 1, frame_packet::FlagContinuation,
            {gx(0x10, 0), gx(0x15, 0), gx(0x10, 2), gx(0x15, 0), phase(0), {10, 1, 0}});
        if (reply[gx_readback::ClipWord] != 4096)
            self_test_fail("readback initial identity");
        submit(2, 1, frame_packet::FlagFrameEnd, {gx(0x50, 0)});
        submit(3, 2, frame_packet::FlagContinuation,
            {gx(0x1b, 8192), gx(0x1b, 8192), gx(0x1b, 8192), {10, 3, 0}});
        if (reply[gx_readback::ClipWord] != 4096 ||
            !(reply[gx_readback::StatusWord] & (1u << 27)))
            self_test_fail("readback forced SWAP before architectural VBlank");
        // No new GX input follows. The queued matrix must advance once the
        // real LCD boundary releases SWAP, including in a read-only burst.
        std::vector<frame_packet::Record> records;
        for (unsigned line = 1; line <= 192; ++line)
            records.push_back(phase(line));
        records.push_back({10, 4, 0});
        submit(4, 2, frame_packet::FlagContinuation, std::move(records));
        if (reply[gx_readback::CommitWord] != 4 ||
            reply[gx_readback::ClipWord] != 8192 ||
            (reply[gx_readback::StatusWord] & (1u << 27)))
            self_test_fail("readback after VBlank required a future GX write");
        if (asynchronous) {
            service.stop_replay_worker();
            const auto input=pacing_runtime.timeline->intake.snapshot(~0ull);
            const auto replay=pacing_runtime.timeline->replay.snapshot(~0ull);
            const auto count=[](const auto& events, TimelineKind kind) {
                return std::count_if(events.records.begin(),events.records.end(),
                    [kind](const auto& r){return r.kind==static_cast<unsigned>(kind);});
            };
            if(input.raced || replay.raced ||
                count(input,TimelineKind::AcquireBegin)!=4 ||
                count(input,TimelineKind::InputQueued)!=4 ||
                count(input,TimelineKind::InputSwap)!=1 ||
                count(replay,TimelineKind::ReplayBegin)!=4 ||
                count(replay,TimelineKind::ReplayEnd)!=4 ||
                count(replay,TimelineKind::ReplaySwap)!=1 ||
                count(input,TimelineKind::QueryFastReply)+count(replay,TimelineKind::QueryOrderedReply)!=3)
                self_test_fail("causal trace missed query or SWAP packet identity");
            std::cout << "H3D_CAUSAL_QUERY_TRACE_PASS prefix=" << prefix_mode << " packets=4 replies=3 swap=1\n";
        }
        if (service.pacing_trace_enabled_ && asynchronous) {
            using M = nds4mister::crash::PacingMetric;
            if (service.pacing_counter(M::GxSwapsInput).load() != 1 ||
                service.pacing_counter(M::GxSwapsReplay).load() != 1)
                self_test_fail("SWAP pacing counters missed a replayed SWAP");
            std::cout << "H3D_SWAP_PACING_PASS prefix_mode=" << prefix_mode << '\n';
        }
    }
    std::cout << "H3D_GX_READBACK_SWAP_SELF_TEST_PASS sync_async_prefix=6 "
                 "busy_ordered=1 settled_early_resume=1\n";
}

void run_gx_readback_self_test()
{
    const auto gx = [](std::uint8_t tag, std::uint32_t data) {
        return packet_record(frame_packet::RecordKind::GxCommand,
                             tag, 0, 0, data);
    };
    // Neither path receives a SWAP or terminal frame. The worker must answer
    // the prefix without a future command, render, or publication dependency.
    for (unsigned prefix_mode : {0u, 1u, 2u})
    for (bool matched : {false, true})
    for (bool asynchronous : {false, true}) {
        Fixture fixture((asynchronous ? 902 : 901) + (matched ? 2 : 0), matched, matched);
        nds4mister::crash::FpgaRuntimeTelemetry pacing_runtime;
        auto* reply = reinterpret_cast<std::uint32_t*>(
            fixture.bytes.data() + gx_readback::MappingOffset);
        reply[gx_readback::CommitWord] = 1;
        auto owned_service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(), std::string{},
            false, false, matched, asynchronous, false, false, &pacing_runtime, nullptr,
            false, false, false, matched, matched, prefix_mode);
        auto& service = *owned_service;
        if (!service.initialize()) self_test_fail("readback fixture init failed");
        if (load_acquire(reply + gx_readback::CommitWord) != 0 ||
            fixture.header->accepted_session != fixture.header->fpga_session ||
            fixture.header->service_state !=
                static_cast<std::uint32_t>(ServiceState::Ready))
            self_test_fail("readback stale commit survived initialization");
        reply[-1] = 0x1234abcd;
        reply[32] = 0x5678ef01;
        std::uint32_t sequence = 0;
        const auto submit = [&](std::vector<frame_packet::Record> records) {
            ++sequence;
            records.push_back({10, sequence, 0});
            fixture.publish(sequence, 77, frame_packet::FlagContinuation, records);
            if (service.poll() != PollResult::Applied)
                self_test_fail("readback continuation was not accepted");
            if (asynchronous) {
                const auto deadline = std::chrono::steady_clock::now() +
                    std::chrono::seconds(2);
                while (service.replay_packets_applied() < sequence &&
                       std::chrono::steady_clock::now() < deadline)
                    std::this_thread::yield();
                if (service.replay_packets_applied() != sequence)
                    self_test_fail("readback waited for future frame/parameters");
            }
            if (load_acquire(reply + gx_readback::CommitWord) != sequence ||
                reply[0] != gx_readback::Magic ||
                reply[1] != fixture.header->fpga_session ||
                reply[2] != sequence || reply[3] != 0 || reply[31] != 0 ||
                reply[-1] != 0x1234abcd || reply[32] != 0x5678ef01 ||
                service.frames_rendered() != 0 || service.frames_published() != 0)
                self_test_fail("readback reply ownership/range/frame mismatch");
        };
        std::vector<frame_packet::Record> records {
            frame_packet::pack_gx_commands(
                gx(0x10, 0), gx(0x15, 0), gx(0x10, 2))
        };
        const std::array<std::uint32_t, 12> position {
            4096, 0, 0, 0, 8192, 0, 0, 0, 12288, 1024, 0xfffffe00, 256
        };
        for (auto value : position) records.push_back(gx(0x17, value));
        // Complete an intersecting box before the first reply.
        records.push_back(gx(0x70, 0xff00ff00));
        records.push_back(gx(0x70, 0x0200ff00));
        records.push_back(gx(0x70, 0x02000200));
        submit(records);
        const std::array<std::uint32_t, 16> clip {
            4096, 0, 0, 0, 0, 8192, 0, 0, 0, 0, 12288, 0,
            1024, 0xfffffe00, 256, 4096
        };
        const std::array<std::uint32_t, 9> vector {
            4096, 0, 0, 0, 8192, 0, 0, 0, 12288
        };
        if (!(reply[gx_readback::StatusWord] & 2) ||
            std::memcmp(reply + gx_readback::ClipWord, clip.data(), sizeof(clip)) ||
            std::memcmp(reply + gx_readback::VectorWord, vector.data(), sizeof(vector)))
            self_test_fail("ordered BOX/clip/vector prefix mismatch");

        // A read fence may separate parameters of one command. Preserve the
        // previous matrix until LOAD4x3 receives its remaining parameters.
        submit({gx(0x17, 8192)});
        if (std::memcmp(reply + gx_readback::ClipWord, clip.data(), sizeof(clip)))
            self_test_fail("partial matrix changed readback state");
        records.clear();
        for (std::size_t i = 1; i < position.size(); ++i)
            records.push_back(gx(0x17, position[i]));
        submit(records);
        if (reply[gx_readback::ClipWord] != 8192 ||
            reply[gx_readback::VectorWord] != 8192)
            self_test_fail("matrix parser did not resume after readback fence");
        submit({gx(0x70, 0x70007000)});
        if (!(reply[gx_readback::StatusWord] & 1))
            self_test_fail("partial BOX_TEST busy prefix was not preserved");
        submit({gx(0x70, 0x01007000), gx(0x70, 0x01000100)});
        if (reply[gx_readback::StatusWord] & 3)
            self_test_fail("BOX_TEST parser/result did not resume after fence");

        // The authoritative snapshot must also survive the backend's derived
        // geometry-discard mode used by catch-up. Worker is idle at this point.
        service.nds().GPU.GPU3D.SetExternalGeometryDiscard(true);
        submit({gx(0x10, 2), gx(0x15, 0)});
        if (reply[gx_readback::ClipWord] != 4096 ||
            reply[gx_readback::ClipWord + 12] != 0)
            self_test_fail("catch-up discarded an authoritative readback fence");
        service.nds().GPU.GPU3D.SetExternalGeometryDiscard(false);
        const char* trace = std::getenv("NDS4MISTER_STANDALONE_PACING_TRACE");
        if (matched && asynchronous && trace && std::strcmp(trace, "1") == 0) {
            using M = nds4mister::crash::PacingMetric;
            const auto value = [&](M metric) {
                return pacing_runtime.pacing[static_cast<std::size_t>(metric)].load();
            };
            if (value(M::GxQueries) != sequence ||
                value(M::GxFastReplies) + value(M::GxOrderedReplies) != sequence ||
                value(M::GxPrefixBusyFallback) + value(M::GxPrefixUnavailableFallback) !=
                    value(M::GxOrderedReplies) || value(M::GxSwapsInput) != 0 ||
                value(M::GxSwapsReplay) != 0)
                self_test_fail("query pacing counters double-counted verification or missed replies");
            std::cout << "H3D_QUERY_PACING_PASS prefix_mode=" << prefix_mode
                      << " queries=" << sequence << " fast=" << value(M::GxFastReplies)
                      << " ordered=" << value(M::GxOrderedReplies) << '\n';
        }
    }
    std::cout << "H3D_GX_READBACK_PREFIX_SELF_TEST_PASS "
                 "sync_async_matched_prefix=12 partial_matrix_box=12 commit_init_clear=1\n";
}


void run_texture_remap_coherence_test()
{
    const auto make_scene = [](bool changed_texture, bool changed_palette) {
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds->Reset();
        auto& gpu = nds->GPU;
        gpu.GPU2D_A.SetEnabled(true);
        gpu.GPU3D.SetEnabled(true, true);
        gpu.GPU3D.SetExternalCommandReplay(true);
        gpu.MapVRAM_AB(0, 0x80);
        for (unsigned i = 0; i < 8; ++i)
            gpu.WriteVRAM_LCDC<melonDS::u32>(0x06800000 + i * 4,
                changed_texture ? 0x22222222u : 0x11111111u);
        gpu.MapVRAM_AB(0, 0x83);
        gpu.MapVRAM_E(4, 0x80);
        gpu.WriteVRAM_LCDC<melonDS::u32>(0x06880000,
            changed_palette ? 0x7c000000u : 0x001f0000u);
        gpu.WriteVRAM_LCDC<melonDS::u32>(0x06880004, 0x03e0);
        gpu.MapVRAM_E(4, 0x83);
        gpu.GPU3D.DispCnt = 1;
        const auto push = [&](std::uint8_t command, std::uint32_t value) {
            gpu.GPU3D.WriteExternalNormalizedCommand(command, value);
            nds->ARM9Timestamp += std::uint64_t{1} << 16;
            nds->ARM9Target = nds->ARM9Timestamp;
            gpu.GPU3D.Run();
        };
        const auto vertex = [](int x, int y) {
            return (std::uint32_t(x) & 1023u) |
                ((std::uint32_t(y) & 1023u) << 10);
        };
        push(0x60, 0xbfff0000); push(0x10, 1); push(0x15, 0);
        push(0x20, 0x7fff); push(0x29, 0x001f00c0);
        push(0x2a, 3u << 26); push(0x2b, 0);
        push(0x40, 0);
        push(0x22, 0); push(0x24, vertex(-200, -200));
        push(0x22, 7u << 4); push(0x24, vertex(200, -200));
        push(0x22, 7u << 20); push(0x24, vertex(0, 200));
        push(0x41, 0); push(0x50, 0);
        gpu.GPU3D.VBlank();
        return nds;
    };
    const auto render = [](melonDS::NDS& nds, bool hint) {
        nds.GPU.GPU3D.RenderFrameIdentical = hint;
        auto& renderer = nds.GPU.GetRenderer();
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        std::vector<std::uint32_t> pixels(PlanePixels);
        for (unsigned y = 0; y < PlaneHeight; ++y)
            std::copy_n(renderer.Get3DScanline(y), PlaneWidth,
                pixels.data() + y * PlaneWidth);
        return pixels;
    };
    unsigned failures = 0;
    for (const bool palette : {false, true}) {
        auto candidate = make_scene(false, false);
        const auto before = render(*candidate, false);
        auto& gpu = candidate->GPU;
        // A no-op VRAMCNT write must leave an unchanged plane reusable.
        gpu.MapVRAM_AB(0, 0x83);
        gpu.MapVRAM_E(4, 0x83);
        if (render(*candidate, true) != before ||
            !gpu.GetRenderer().Is3DFrameIdentical())
            self_test_fail("no-op texture/palette remap invalidated an unchanged plane");

        // Skipped matched pictures still prime row-zero sprites at line 262.
        // That real 2D consumer clears the bank's shared dirty bits before a
        // later frame returns the bank to its original 3D mapping.
        const unsigned bank = palette ? 4u : 0u;
        if (palette) {
            gpu.MapVRAM_E(bank, 0x82);
            gpu.WriteVRAM_AOBJ<melonDS::u16>(0x06400002, 0x7c00);
        } else {
            gpu.MapVRAM_AB(bank, 0x82);
            for (unsigned i = 0; i < 8; ++i)
                gpu.WriteVRAM_AOBJ<melonDS::u32>(0x06400000 + i * 4, 0x22222222);
        }
        if (!gpu.VRAMDirty[bank][0])
            self_test_fail("remap fixture failed to dirty the written OBJ bank");
        gpu.GetRenderer().DrawSprites(0);
        if (gpu.VRAMDirty[bank][0])
            self_test_fail("remap fixture did not consume dirty bits through sprites");
        if (palette) gpu.MapVRAM_E(bank, 0x83);
        else gpu.MapVRAM_AB(bank, 0x83);

        // Build the final scene independently, with fresh flat VRAM and a
        // fresh decoded cache. Merely forcing the candidate to rasterize
        // would share stale texture data and could falsely pass this test.
        auto oracle = make_scene(!palette, palette);
        const auto expected = render(*oracle, false);
        const auto actual = render(*candidate, true);
        const bool reused = gpu.GetRenderer().Is3DFrameIdentical();
        std::uint64_t changed = 0, mismatches = 0;
        for (std::size_t i = 0; i < actual.size(); ++i) {
            changed += before[i] != expected[i];
            mismatches += actual[i] != expected[i];
        }
        if (!changed)
            self_test_fail("texture/palette remap fixture had no visible pixel change");
        failures += reused || mismatches != 0;
        std::cout << "H3D_TEXTURE_REMAP_CASE palette=" << palette
                  << " reused=" << reused << " changed_pixels=" << changed
                  << " mismatches=" << mismatches << '\n';
        gpu.MapVRAM_AB(0, 0x83);
        gpu.MapVRAM_E(4, 0x83);
        if (render(*candidate, true) != actual ||
            !gpu.GetRenderer().Is3DFrameIdentical())
            self_test_fail("remap coherence did not settle after one refresh");
    }
    if (failures)
        self_test_fail("texture/palette remap reused stale data after OBJ coherence");
    std::cout << "H3D_MATCHED_REUSE_REMAP_PASS texture=1 palette=1 "
                 "sprite_dirty_consumption=1 fresh_oracle=1 no_op_reuse=1\n";
}

void run_self_test()
{
#if NDS4MISTER_LOGIC_MARKERS
    {
        // Deliberately leave nds_ uninitialized. A diagnostic marker must
        // neither access the renderer nor flush pending architectural work.
        Fixture fixture(123);
        const auto original_bytes = fixture.bytes;
        auto candidate = std::make_unique<Hybrid3DService>(fixture.bytes.data(), fixture.bytes.size());
        char temporary[] = "/tmp/nds-service-logic-XXXXXX";
        const char* directory = ::mkdtemp(temporary);
        if (!directory) self_test_fail("logic capture fixture directory");
        const std::string prefix = std::string(directory) + "/capture";
        candidate->logic_capture_ = std::make_unique<nds4mister::perf::LogicMarkerCapture>(
            prefix, 123, nds4mister::perf::LogicMarkerCapture::Origin::Fixture);
        candidate->pending_geometry_commands_ = 3;
        candidate->pending_external_vram_mask_ = 1;
        candidate->packet_timestamp_ = 1234;
        const std::array<unsigned, 4> tags {{0, 2, 3, 1}};
        const std::array<unsigned, 4> values {{1, 1000000, 0x0203a0dc, 1}};
        for (unsigned i = 0; i < tags.size(); ++i) {
            const frame_packet::Record marker {12u | (tags[i] << 8), values[i],
                                               0x12345678fffffffeull + i};
            if (!candidate->apply(marker)) self_test_fail("service logic marker admission");
        }
        if (candidate->pending_geometry_commands_ != 3 || candidate->pending_external_vram_mask_ != 1 ||
            candidate->packet_timestamp_ != 1234 || candidate->frames_published() != 0 ||
            fixture.bytes != original_bytes || candidate->logic_capture_->rows() != 1 ||
            !candidate->logic_capture_->finish(true))
            self_test_fail("logic marker changed architecture or completion accounting");
        candidate.reset();
        if (std::remove((prefix+"-session123.csv").c_str()) ||
            std::remove((prefix+"-session123.json").c_str()) || ::rmdir(directory))
            self_test_fail("logic fixture cleanup");
        std::cout << "H3D_LOGIC_MARKERS_PASS architecture_noop=1 source_cycles=1 completed=1\n";
    }
#endif
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
    {
        // Normal LCDC writes also reach banks E-I. After a movie has allocated
        // its A-D staging buffers, those writes must not touch their pointers.
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds->Reset();
        auto& gpu = nds->GPU;
        auto& fmv = gpu.FmvPackedColor;
        gpu.VRAMMap_LCDC = 0x1ff;
        gpu.WriteVRAM_LCDC<melonDS::u32>(0x06800000 + fmv.Header, fmv.Begin);
        if (gpu.FmvReceiverEnabled || fmv.Armed[0] || fmv.Transactions[0] ||
            gpu.ReadVRAM_LCDC<melonDS::u32>(0x06800000 + fmv.Header) != fmv.Begin)
            self_test_fail("disabled movie receiver changed ordinary VRAM");
        gpu.FmvReceiverEnabled = true;
        std::array<const void*, 4> buffers {};
        for (unsigned bank = 0; bank < buffers.size(); ++bank) {
            gpu.WriteVRAM_LCDC<melonDS::u32>(
                0x06800000 + bank * 0x20000 + fmv.Header, fmv.Begin);
            buffers[bank] = fmv.Transactions[bank].get();
            if (!buffers[bank]) self_test_fail("FMV staging allocation");
        }
        const unsigned addresses[] = {
            0x06880000, 0x06890000, 0x06894000, 0x06898000, 0x068a0000};
        for (auto address : addresses) {
            gpu.WriteVRAM_LCDC<melonDS::u8>(address, 0x17);
            gpu.WriteVRAM_LCDC<melonDS::u16>(address + 2, 0x2345);
            gpu.WriteVRAM_LCDC<melonDS::u32>(address + 4, 0x89abcdef);
            for (unsigned bank = 0; bank < buffers.size(); ++bank)
                if (buffers[bank] != fmv.Transactions[bank].get())
                    self_test_fail("non-FMV VRAM write corrupted staging pointer");
            if (gpu.ReadVRAM_LCDC<melonDS::u8>(address) != 0x17 ||
                gpu.ReadVRAM_LCDC<melonDS::u16>(address + 2) != 0x2345 ||
                gpu.ReadVRAM_LCDC<melonDS::u32>(address + 4) != 0x89abcdef)
                self_test_fail("non-FMV VRAM write changed");
        }
        std::cout << "H3D_FMV_SMALL_VRAM_BANKS_PASS\n";
        gpu.Reset();
        if (gpu.FmvReceiverEnabled)
            self_test_fail("GPU reset inherited a movie receiver selection");
        std::cout << "H3D_FMV_SESSION_GATE_PASS\n";
    }
    {
        // Ni no Kuni's Japanese story player alternates main-BG C/D, while
        // its opening uses LCDC. Both paths must stage and convert identically,
        // including replay's paired writes, without leaking packet bytes.
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds->Reset();
        auto& gpu = nds->GPU;
        auto& fmv = gpu.FmvPackedColor;
        gpu.MapVRAM_AB(0, 0x80);
        gpu.MapVRAM_CD(2, 0x89);
        gpu.MapVRAM_CD(3, 0x91);
        gpu.WriteVRAM_ABG<melonDS::u32>(0x06020000 + fmv.Header, fmv.Begin);
        if (fmv.Armed[2] || fmv.Transactions[2])
            self_test_fail("disabled main-BG movie receiver armed");
        gpu.FmvReceiverEnabled = true;
        std::vector<std::uint32_t> payload(fmv.PayloadBytes / 4, 0x80808080u);
        auto* bytes = reinterpret_cast<std::uint8_t*>(payload.data());
        for (unsigned i = 0; i < fmv.LumaBytes; ++i) bytes[i] = 32 + i % 192;
        for (unsigned i = 0; i < fmv.TableBytes; ++i)
            bytes[fmv.LumaBytes + fmv.ChromaBytes + i] = (i / 8) & 31;
        for (unsigned bank : {0u, 2u, 3u}) {
            const unsigned base = bank == 0 ? 0x06800000 :
                bank == 2 ? 0x06020000 : 0x06040000;
            std::memset(gpu.VRAM[bank], 0xa5, 0x20000);
            auto write = [&](unsigned offset, std::uint32_t value) {
                if (!bank) gpu.WriteVRAM_LCDC<melonDS::u32>(base + offset, value);
                else gpu.WriteVRAM_ABG<melonDS::u32>(base + offset, value);
            };
            write(fmv.Header, fmv.Begin);
            write(fmv.Header + 4, fmv.Dimensions);
            write(fmv.Header + 8, fmv.Format);
            for (unsigned i = 0; i < payload.size();) {
                if (bank == 3) {
                    const auto pair = std::uint64_t(payload[i]) |
                        (std::uint64_t(payload[i + 1]) << 32);
                    gpu.WriteVRAM_ABG<std::uint64_t>(base + i * 4, pair);
                    i += 2;
                } else { write(i * 4, payload[i]); ++i; }
            }
            for (unsigned i = 0; i < 0x18000; ++i)
                if (gpu.VRAM[bank][i] != 0xa5)
                    self_test_fail("main-BG movie packet leaked before commit");
            write(fmv.Header + 12, fmv.Commit);
            if (fmv.Armed[bank] || fmv.Conversions != (bank == 0 ? 1u : bank))
                self_test_fail("main-BG movie conversion did not commit");
            if (bank && std::memcmp(gpu.VRAM[0], gpu.VRAM[bank], 0x18000))
                self_test_fail("main-BG movie output differs from LCDC");
        }
        std::cout << "H3D_FMV_MAIN_BG_PASS staged=1 lcdc_equal=1 paired=1\n";
    }
#endif
    {
        // Compare packed replay against the two original word writes over
        // every bank mask, aliases, dirty/mapping boundaries and remaps.
        // This explicitly enables the otherwise cartridge-gated shortcut.
        Fixture candidate_fixture(0x71a001), oracle_fixture(0x71a002);
        auto candidate = std::make_unique<Hybrid3DService>(
            candidate_fixture.bytes.data(), candidate_fixture.bytes.size());
        auto oracle = std::make_unique<Hybrid3DService>(
            oracle_fixture.bytes.data(), oracle_fixture.bytes.size());
        if (!candidate->initialize() || !oracle->initialize())
            self_test_fail("VRAM pair initialization");
        candidate->regional_vram_replay_ = true;
        const std::size_t sizes[] = {
            131072, 131072, 131072, 131072, 65536, 16384, 16384, 32768, 16384};
        std::uint64_t pairs = 0;
        for (std::uint32_t mask = 0; mask < 512; ++mask) {
            for (auto* service : {candidate.get(), oracle.get()}) {
                auto& gpu = service->nds_->GPU;
                std::fill(std::begin(gpu.VRAMMap_ABG), std::end(gpu.VRAMMap_ABG), mask & 0x7fu);
                std::fill(std::begin(gpu.VRAMMap_BBG), std::end(gpu.VRAMMap_BBG), mask & 0x184u);
                std::fill(std::begin(gpu.VRAMMap_AOBJ), std::end(gpu.VRAMMap_AOBJ), mask & 0x73u);
                std::fill(std::begin(gpu.VRAMMap_BOBJ), std::end(gpu.VRAMMap_BOBJ), mask & 0x108u);
                gpu.VRAMMap_LCDC = mask;
                for (unsigned bank = 0; bank < 9; ++bank)
                    gpu.VRAMDirty[bank] = {};
                service->packet_timestamp_ = 1000u + mask;
            }
            Hybrid3DService::ReplayPacket packed;
            packed.header.packet_sequence = mask + 1;
            packed.header.flags = frame_packet::FlagContinuation;
            for (std::uint32_t base : {
                    0x06000000u, 0x06200000u, 0x06400000u, 0x06600000u,
                    0x06800000u, 0x06820000u, 0x06840000u, 0x06860000u,
                    0x06880000u, 0x06890000u, 0x06894000u, 0x06898000u,
                    0x068a0000u, 0x068b0000u, 0x06900000u, 0x06f00000u}) {
                for (std::uint32_t offset : {
                        0u, 4u, 504u, 508u, 512u, 0x3ff8u, 0x3ffcu,
                        0x4000u, 0xfff8u, 0xfffcu, 0x1fff8u, 0x1fffcu}) {
                    const std::uint64_t value =
                        (std::uint64_t{0x76543210u ^ (mask * 9871u) ^ offset} << 32) |
                        (0xfedcba98u ^ base ^ (mask * 1237u) ^ offset);
                    const frame_packet::Record record {
                        frame_packet::make_record_metadata(
                            frame_packet::RecordKind::VramWritePair, 2, 15),
                        base + offset, value};
                    packed.records.push_back(record);
                    for (unsigned word = 0; word < 2; ++word)
                        if (!oracle->apply(frame_packet::unpack_vram_pair(record, word)))
                            self_test_fail("VRAM pair oracle rejected valid words");
                    ++pairs;
                }
            }
            if (!candidate->apply_replay_packet(packed))
                self_test_fail("VRAM pair candidate rejected valid words");
            candidate->flush_external_vram_revisions();
            oracle->flush_external_vram_revisions();
            const auto& a = candidate->nds_->GPU;
            const auto& b = oracle->nds_->GPU;
            for (unsigned bank = 0; bank < 9; ++bank) {
                if (std::memcmp(a.VRAM[bank], b.VRAM[bank], sizes[bank]) ||
                    std::memcmp(a.VRAMDirty[bank].Data, b.VRAMDirty[bank].Data,
                        sizeof(a.VRAMDirty[bank].Data)) ||
                    a.ExternalRenderVRAMRevision[bank] != b.ExternalRenderVRAMRevision[bank])
                    self_test_fail("VRAM pair changed bytes, dirty bits or revisions");
            }
            if (a.ExternalRenderMemorySequence != b.ExternalRenderMemorySequence ||
                candidate->last_timestamp_ != oracle->last_timestamp_ ||
                candidate->nds_->ARM9Timestamp != oracle->nds_->ARM9Timestamp ||
                candidate->nds_->ARM7Timestamp != oracle->nds_->ARM7Timestamp)
                self_test_fail("VRAM pair changed ordering state");
        }
        std::cout << "H3D_VRAM_PAIR_REPLAY_PASS pairs=" << pairs
                  << " masks=512 full_vram=1 dirty_bits=1 revisions=1 timestamps=1\n";
    }
    run_texture_remap_coherence_test();
    run_gx_readback_self_test();
    run_gx_readback_swap_self_test();
    {
        Fixture fixture(918, true, true);
        auto owned_service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(), std::string{},
            false, false, true, true, false, false, nullptr, nullptr,
            false, false, false, true, true, 2);
        auto& service = *owned_service;
        service.configure_paired_texcoords(true);
        if (!service.initialize()) self_test_fail("fast prefix burst init");
        service.stop_replay_worker();
        auto* reply = reinterpret_cast<std::uint32_t*>(
            fixture.bytes.data() + gx_readback::MappingOffset);
        const auto gx = [](std::uint8_t tag, std::uint32_t data) {
            return packet_record(frame_packet::RecordKind::GxCommand,
                tag, 0, 0, data);
        };
        if (!service.kart_on_demand_ || service.matrix_prefix_.valid())
            self_test_fail("Kart idle prefix was active");
        const auto drain = [&](unsigned count) {
            service.start_replay_worker();
            const auto deadline = std::chrono::steady_clock::now()+std::chrono::seconds(5);
            while (service.replay_packets_applied() != count) {
                if (service.faulted_.load() || std::chrono::steady_clock::now()>deadline)
                    self_test_fail("Kart replay drain");
                std::this_thread::yield();
            }
            service.stop_replay_worker();
        };
        fixture.publish(1, 1, frame_packet::FlagContinuation,
            {gx(0x10,2),gx(0x15,0),gx(0x1c,42),gx(0x1c,0),gx(0x1c,0),
             gx(0x13,7),gx(0x15,0),{10,1,0}});
        if (service.poll()!=PollResult::Applied || service.matrix_prefix_published_)
            self_test_fail("Kart first reply bypassed renderer");
        drain(1);
        if (!service.kart_seed_ready_.load()) self_test_fail("Kart missing seed");
        for (unsigned id=2; id<=120; ++id) {
            fixture.publish(id,1,frame_packet::FlagContinuation,
                {gx(0x14,7),gx(0x1c,id),gx(0x1c,0),gx(0x1c,0),{10,id,0}});
            if (service.poll()!=PollResult::Applied ||
                load_acquire(reply+gx_readback::CommitWord)!=id ||
                reply[gx_readback::ClipWord+12]!=42+id)
                self_test_fail("Kart restored matrix reply");
        }
        drain(120);
        if (service.matrix_prefix_verified_!=119 || service.matrix_prefix_published_!=119)
            self_test_fail("Kart fast verification");
        std::cout<<"H3D_KART_SEED_PASS ordered=1 verified=119\n";
    }
    {
        // Hold the renderer behind 256 independently answered queries, then
        // let it catch up. Verification of older snapshots must never replace
        // the newest committed answer in the shared reply window.
        Fixture fixture(909, true, true);
        auto owned_service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(), std::string{},
            false, false, true, true, false, false, nullptr, nullptr,
            false, false, false, true, true, 2);
        auto& service = *owned_service;
        if (!service.initialize()) self_test_fail("fast prefix burst init");
        service.stop_replay_worker();
        auto* reply = reinterpret_cast<std::uint32_t*>(
            fixture.bytes.data() + gx_readback::MappingOffset);
        const auto gx = [](std::uint8_t tag, std::uint32_t data) {
            return packet_record(frame_packet::RecordKind::GxCommand,
                tag, 0, 0, data);
        };
        for (unsigned id = 1; id <= 256; ++id) {
            fixture.publish(id, 1, frame_packet::FlagContinuation,
                {gx(0x10, 2), gx(0x15, 0), gx(0x1c, id),
                 gx(0x1c, 0), gx(0x1c, 0), {10, id, 0}});
            if (service.poll() != PollResult::Applied ||
                load_acquire(reply + gx_readback::CommitWord) != id ||
                reply[gx_readback::ClipWord + 12] != id ||
                service.replay_packets_applied() != 0)
                self_test_fail("fast prefix waited for renderer");
        }
        service.start_replay_worker();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (service.replay_packets_applied() != 256) {
            if (service.faulted_.load() || std::chrono::steady_clock::now() > deadline)
                self_test_fail("fast prefix burst verification failed");
            if (load_acquire(reply + gx_readback::CommitWord) != 256)
                self_test_fail("older renderer reply clobbered newest prefix");
            std::this_thread::yield();
        }
        service.stop_replay_worker();
        if (service.matrix_prefix_verified_ != 256 ||
            service.matrix_prefix_published_ != 256 ||
            reply[gx_readback::ClipWord + 12] != 256)
            self_test_fail("fast prefix burst verification count/value");
        std::cout << "H3D_GX_FAST_PREFIX_BURST_PASS independent_replies=256 verified=256\n";
    }
    {
        struct Loader {
            std::uint32_t* GenerateTexture(unsigned w, unsigned h, unsigned n)
                { return new std::uint32_t[std::size_t(w)*h*n]; }
            void UploadTexture(std::uint32_t* p, unsigned w, unsigned h,
                               unsigned layer, void* data)
                { std::memcpy(p+std::size_t(w)*h*layer,data,std::size_t(w)*h*4); }
            void DeleteTexture(std::uint32_t* p) { delete[] p; }
        };
        melonDS::NDSArgs args; args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(std::move(args), nullptr);
        nds->Reset();
        auto& gpu = nds->GPU;
        gpu.MapVRAM_AB(0, 0x83); gpu.MapVRAM_FG(6, 0x83);
        std::memset(gpu.VRAM_A, 0x11, 32);
        reinterpret_cast<melonDS::u16*>(gpu.VRAM_G)[1] = 0x001f;
        reinterpret_cast<melonDS::u16*>(gpu.VRAM_G)[2] = 0x7c00;
        gpu.VRAMDirty[0][0] = true; gpu.VRAMDirty[6][0] = true;
        auto cache = std::make_unique<melonDS::Texcache<Loader, std::uint32_t*>>(gpu, Loader{});
        melonDS::Texcache<Loader, std::uint32_t*>::UploadTrace uploadTrace;
        const auto pixel = [&](bool preserve) {
            melonDS::u8 dirty = 0; cache->Update(dirty, preserve, &uploadTrace);
            std::uint32_t* pixels; std::uint32_t layer; std::uint32_t* helper;
            cache->GetTexture(3u << 26, 0, pixels, layer, helper);
            const auto* row = pixels + layer * 64;
            for (unsigned x = 1; x < 64; ++x)
                if (row[x] != row[0]) self_test_fail("upload snapshot partial texture");
            return row[0];
        };
        const auto red = pixel(true);
        if (red != 0x1f00003fu) self_test_fail("upload snapshot initial texture");
        gpu.MapVRAM_FG(6, 0x80);
        for (unsigned attempt = 1; attempt <= 4; ++attempt) {
            if (pixel(true) != red)
                self_test_fail("temporary palette unmap lost complete colors");
            if (uploadTrace.Held != 0x10 || uploadTrace.Expired ||
                uploadTrace.PaletteAge[0] != attempt)
                self_test_fail("upload held trace did not identify palette slot");
        }
        if (pixel(true) != 0x1f000000u)
            self_test_fail("permanent palette unmap retained indefinitely");
        if (uploadTrace.Expired != 0x10 || uploadTrace.Held)
            self_test_fail("upload expiry trace did not identify palette slot");
        reinterpret_cast<melonDS::u16*>(gpu.VRAM_G)[1] = 0x03e0;
        gpu.VRAMDirty[6][0] = true; gpu.MapVRAM_FG(6, 0x83);
        const auto green = pixel(true);
        if (green != 0x1f003f00u) self_test_fail("palette remap lost uploaded colors");
        gpu.MapVRAM_AB(0, 0x80); std::memset(gpu.VRAM_A, 0x22, 32);
        gpu.VRAMDirty[0][0] = true;
        if (pixel(true) != green) self_test_fail("partial texture upload became visible");
        gpu.MapVRAM_AB(0, 0x83);
        if (pixel(true) != 0x1f3f0000u) self_test_fail("texture remap did not refresh");
        reinterpret_cast<melonDS::u16*>(gpu.VRAM_G)[2] = 0;
        gpu.VRAMDirty[6][0] = true;
        if (pixel(true) != 0x1f000000u)
            self_test_fail("mapped intentional black palette was suppressed");
        reinterpret_cast<melonDS::u16*>(gpu.VRAM_G)[2] = 0x7c00;
        gpu.VRAMDirty[6][0] = true; pixel(true);
        gpu.MapVRAM_FG(6, 0x80); pixel(true); gpu.MapVRAM_FG(6, 0x82);
        if (pixel(true) != 0x1f000000u)
            self_test_fail("palette bank reassignment kept stale snapshot");
        if (uploadTrace.Reassigned != 0x10 || uploadTrace.Held)
            self_test_fail("upload reassignment trace did not identify palette slot");
        gpu.MapVRAM_FG(6, 0x83); pixel(false); gpu.MapVRAM_FG(6, 0x80);
        if (pixel(false) != 0x1f000000u)
            self_test_fail("ordinary oracle palette unmap behavior changed");
        cache->Reset(); gpu.MapVRAM_FG(6, 0x83);
        if (pixel(true) != 0x1f3f0000u) self_test_fail("upload cache reset lost reload");
        cache->Reset();
        std::cout << "H3D_UPLOAD_SNAPSHOT_PASS temporary_unmap=4 expiry=1 remap_refresh=1 "
                     "partial_upload=1 mapped_black=1 reassignment=1 oracle_unchanged=1 reset=1 trace=1\n";
    }
    constexpr std::uint32_t Session = 0x12345678;

    {
        Fixture fixture(Session);
        auto service = std::make_unique<Hybrid3DService>(
            fixture.bytes.data(), fixture.bytes.size(),
            std::string{}, false, false, false, false, true);
        const auto before = fixture.bytes;
        if (service->initialize(Session + 1) || fixture.bytes != before)
            self_test_fail("game query profile crossed a session boundary");
        if (!service->initialize(Session))
            self_test_fail("matching game query profile session rejected");
        std::cout << "H3D_GAME_QUERY_SESSION_PASS stale_rejected=1 no_stale_writes=1 matching_accepted=1\n";
    }

    // Versioned request/ack protocol: strict fields, commit-last publication,
    // and invalidation on lost ownership. No renderer is needed for these
    // torn-memory cases.
    {
        const auto request = session_policy::make(Session, Session, false);
        for (std::size_t word = 0; word < request.size(); ++word) {
            auto malformed = request;
            malformed[word] ^= word == 3 ? 4u : 1u;
            if (session_policy::valid(malformed, Session, Session))
                self_test_fail("H3P1 accepted a malformed field");
        }
        session_policy::Block sampled {};
        unsigned reads = 0;
        if (session_policy::read(sampled, Session, Session,
                [&](std::size_t i) {
                    return ++reads == 10 ? 0u : request[i];
                }))
            self_test_fail("H3P1 accepted a torn request commit");
        std::vector<std::size_t> writes;
        auto ack = session_policy::make(Session - 1, Session - 1, true);
        if (!session_policy::acknowledge(request, [] { return true; },
                [&](std::size_t i, std::uint32_t value) {
                    writes.push_back(i);
                    if (writes.size() > 1 && writes.size() < 9 &&
                        ack[session_policy::CommitWord] != 0)
                        self_test_fail("H3P1 overwrote a committed payload");
                    ack[i] = value;
                }) || ack != request || writes.size() != 9 ||
            writes.front() != 6 || writes.back() != 6)
            self_test_fail("H3P1 acknowledgement was not commit-last");
        unsigned checks = 0;
        if (session_policy::acknowledge(request,
                [&] { return ++checks == 1; },
                [&](std::size_t i, std::uint32_t value) { ack[i] = value; }) ||
            ack[session_policy::CommitWord] != 0)
            self_test_fail("H3P1 committed after losing the session");
        for (unsigned bad = 0; bad < 5; ++bad) {
            Fixture fixture(Session + bad);
            auto* policy = reinterpret_cast<std::uint32_t*>(
                fixture.bytes.data() + session_policy::RequestOffset);
            if (bad == 0) policy[0] = 0; // old FPGA without the extension
            if (bad == 1) ++policy[1];
            if (bad == 2) ++policy[2];
            if (bad == 3) ++policy[4];
            if (bad == 4) fixture.header->entry_count = 1; // legacy ring
            auto service = std::make_unique<Hybrid3DService>(
                fixture.bytes.data(), fixture.bytes.size(),
                std::string{}, false, false, false, false, true);
            if (service->initialize() || fixture.header->accepted_session != 0)
                self_test_fail("incompatible H3P1 service did not fail closed");
        }
    }

    // The auxiliary renderer must execute only the missing 2D engine. It may
    // not enter Engine A or the independent 3D worker, which preserves the
    // public beta's measured 3D throughput while restoring the touch panel.
    for (bool pixels_enabled : {false, true}) {
        melonDS::NDSArgs args;
        args.JIT = std::nullopt;
        auto nds = std::make_unique<melonDS::NDS>(
            std::move(args), nullptr);
        nds->Reset();
        melonDS::RendererSettings settings {
            1, false, false, false, true, false, false, true, true, true,
            pixels_enabled};
        auto& renderer = nds->GPU.GetRenderer();
        renderer.SetRenderSettings(settings);
        if (!nds->GPU.ApplyExternalRendererPhase(
                0, 0, 0, 0, 0, 1, true, true, true) ||
            !nds->GPU.ApplyExternalRendererPhase(
                1, 0, 0, 2, 2, 1, true, false, true))
            self_test_fail("Engine-B-only renderer rejected a scanline");
        const auto profile = renderer.GetExternalRendererStageProfile();
        if (profile.Scanlines != 1 || profile.EngineANs != 0 ||
            profile.Output3DNs != 0 || profile.CompositeANs != 0 ||
            profile.ThreeDFrames != 0)
            self_test_fail("Engine-B-only renderer entered another engine");
        if (profile.EngineBPixelLines != (pixels_enabled ? 1u : 0u) ||
            profile.EngineBSpriteLines != (pixels_enabled ? 1u : 0u) ||
            (!pixels_enabled && (profile.EngineBNs != 0 ||
                profile.CompositeBNs != 0 || profile.SpritesBNs != 0)))
            self_test_fail("Engine-B pixel policy did not skip raster/sprites");
    }
    // Sparse production records only visible start/end markers. Verify that a
    // following line-zero closes the prior frame through melonDS line 262,
    // where affine references and mosaic state are architecturally reset.
    {
        Fixture sparse_lifecycle_fixture(Session + 0x41u, true);
        const std::vector<frame_packet::Record> sparse_lifecycle {
            packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, 0, 1),
            packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, 192, 1),
            packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, 0, 2),
        };
        sparse_lifecycle_fixture.publish(
            1, 2, frame_packet::FlagContinuation, sparse_lifecycle);
        Hybrid3DService sparse_lifecycle_service(
            sparse_lifecycle_fixture.bytes.data(),
            sparse_lifecycle_fixture.bytes.size(), {}, false, false, false,
            false, false, false, nullptr, nullptr, false, false, true);
        if (!sparse_lifecycle_service.initialize())
            self_test_fail("sparse lifecycle service initialization failed");
        auto& engine = sparse_lifecycle_service.nds().GPU.GPU2D_B;
        engine.SetEnabled(true);
        engine.DispCnt = 1u << 10;
        engine.DispCntLatch[0] = engine.DispCnt;
        engine.DispCntLatch[1] = engine.DispCnt;
        engine.DispCntLatch[2] = engine.DispCnt;
        engine.LayerEnable = 1u << 2;
        engine.BGCnt[2] = 0;
        engine.BGXRefReload[0] = 0x12340;
        engine.BGYRefReload[0] = 0x23450;
        engine.BGXRef[0] = engine.BGXRefReload[0];
        engine.BGYRef[0] = engine.BGYRefReload[0];
        engine.BGRotB[0] = 7;
        engine.BGRotD[0] = 11;
        engine.BGMosaicSize[1] = 3;
        engine.OBJMosaicSize[1] = 5;
        if (sparse_lifecycle_service.poll() != PollResult::Applied ||
            sparse_lifecycle_fixture.header->consumer_sequence != 1)
            self_test_fail("sparse lifecycle packet was not applied");
        const auto expected_x = engine.BGXRefReload[0] + engine.BGRotB[0];
        const auto expected_y = engine.BGYRefReload[0] + engine.BGRotD[0];
        if (engine.BGXRef[0] != expected_x ||
            engine.BGYRef[0] != expected_y ||
            engine.BGMosaicY != 1 ||
            sparse_lifecycle_service.engine_b_last_line_for_test() != 0) {
            std::cerr << "H3D_SPARSE_LIFECYCLE_DIAG BGXRef="
                      << engine.BGXRef[0] << " expected_x=" << expected_x
                      << " BGYRef=" << engine.BGYRef[0]
                      << " expected_y=" << expected_y
                      << " BGmosaic=" << unsigned(engine.BGMosaicY)
                      << " OBJmosaic=" << unsigned(engine.OBJMosaicY)
                      << " last_line="
                      << sparse_lifecycle_service.engine_b_last_line_for_test()
                      << '\n';
            self_test_fail(
                "sparse Engine-B replay skipped the line-262 state reset");
        }
    }
    constexpr std::size_t SeverePacketThreshold = 384;
    if (catchup_should_discard_geometry(
            0, SeverePacketThreshold, SeverePacketThreshold) ||
        catchup_should_discard_geometry(
            1, SeverePacketThreshold, SeverePacketThreshold) ||
        catchup_should_discard_geometry(
            2, SeverePacketThreshold, SeverePacketThreshold) ||
        catchup_should_discard_geometry(
            4, SeverePacketThreshold - 1, SeverePacketThreshold) ||
        catchup_should_discard_geometry(
            9, 20, SeverePacketThreshold) ||
        catchup_should_discard_geometry(
            SmoothCatchupPacer::Denominator,
            SeverePacketThreshold, SeverePacketThreshold))
        self_test_fail("catch-up discarded authoritative geometry");
    if (obsolete_raster_should_cancel(10, 11, 11, false, 2) ||
        !obsolete_raster_should_cancel(10, 11, 12, false, 2) ||
        obsolete_raster_should_cancel(10, 11, 12, true, 2) ||
        obsolete_raster_should_cancel(10, 10, 12, false, 2) ||
        obsolete_raster_should_cancel(10, 11, 9, false, 2) ||
        obsolete_raster_should_cancel(10, 11, 12, false, 1))
        self_test_fail("obsolete-raster cancellation policy is unsafe");
    {
        SmoothCatchupPacer pacer;
        const auto count_skips = [&](std::uint32_t numerator) {
            unsigned skips = 0;
            for (unsigned frame = 0; frame < 120; ++frame)
                if (pacer.should_skip(numerator)) ++skips;
            return skips;
        };
        if (count_skips(1) != 10 || count_skips(2) != 20 ||
            count_skips(4) != 40 || count_skips(6) != 60 ||
            count_skips(9) != 90 ||
            count_skips(SmoothCatchupPacer::Denominator) != 120)
            self_test_fail("smooth catch-up ratios are not deterministic");
        pacer.reset();
        for (unsigned frame = 0; frame < 11; ++frame)
            if (pacer.should_skip(1))
                self_test_fail("mild catch-up skipped before frame twelve");
        if (!pacer.should_skip(1) || pacer.should_skip(0) ||
            pacer.should_skip(1))
            self_test_fail("smooth catch-up phase did not reset cleanly");
    }
    {
        AdaptiveCatchupBudget budget;
        if (budget.update(2, 0) != 2 || budget.update(8, 0) != 3 ||
            budget.update(16, 0) != 12 || budget.update(0, 0) != 0 ||
            budget.update(0, 64) < 6 || budget.update(0, 128) < 9 ||
            budget.update(0, 256) != 12)
            self_test_fail("adaptive catch-up lost its pressure safety floors");
        budget.reset();
        if (budget.update(0, 0) != 0 || budget.update(2, 0) != 2)
            self_test_fail("adaptive catch-up leaked state across reset");
    }
    {
        std::array<std::uint32_t, 37> source {};
        std::array<std::uint32_t, 37> destination {};
        source[3] = 0x00abcdefu;
        source[35] = 0x1f123456u;
        if (!copy_plane_row_and_has_alpha(
                destination.data(), source.data(), source.size()) ||
            destination != source)
            self_test_fail("fused plane copy lost pixels or alpha");
        source[35] = 0x00123456u;
        if (copy_plane_row_and_has_alpha(
                destination.data(), source.data(), source.size()) ||
            destination != source)
            self_test_fail("fused plane copy invented alpha");
    }
    {
        PlaneVisibilityFilter filter;
        CatchupVisibilityTaint catchup_taint;
        std::array<std::uint32_t, PlanePixels> plane {};
        if (!filter.publish(false, false) || plane_has_alpha(plane.data()))
            self_test_fail("initial transparent plane was rejected");
        plane[123] = 0x01000000u;
        if (!plane_has_alpha(plane.data()) || !filter.publish(true, true))
            self_test_fail("populated plane was rejected");
        plane[std::size_t(7) * PlaneWidth + 5] = 0x1f010203u;
        plane[std::size_t(9) * PlaneWidth + 11] = 0x01040506u;
        const auto sample = summarize_plane(17, 23, 29, plane.data());
        if (sample.frame != 17 || sample.packet_sequence != 23 ||
            sample.polygons != 29 || sample.alpha_pixels != 3 ||
            sample.alpha_rows != 3 || sample.min_x != 5 ||
            sample.min_y != 0 || sample.max_x != 123 || sample.max_y != 9 ||
            sample.hash == 0)
            self_test_fail("plane summary is invalid");
        std::array<std::uint32_t, PlanePixels> top_video {};
        std::array<std::uint32_t, PlanePixels> bottom_video {};
        top_video[3] = 0xff102030u;
        top_video[PlaneWidth + 70] = 0xff405060u;
        bottom_video[2 * PlaneWidth + 130] = 0xff708090u;
        FullVideoScrollLines full_video_scroll {};
        full_video_scroll.fill(384);
        const auto full_video = summarize_full_video(
            31, full_video_scroll, true, top_video.data(), bottom_video.data());
        if (full_video.frame != 31 || full_video.render_xpos != full_video_scroll ||
            !full_video.screen_swap ||
            full_video.screen[0].nonblack_pixels !=
                std::array<std::uint16_t, 4>{1, 1, 0, 0} ||
            full_video.screen[0].nonblack_rows !=
                std::array<std::uint8_t, 4>{1, 1, 0, 0} ||
            full_video.screen[1].nonblack_pixels !=
                std::array<std::uint16_t, 4>{0, 0, 1, 0} ||
            full_video.screen[1].nonblack_rows !=
                std::array<std::uint8_t, 4>{0, 0, 1, 0} ||
            full_video.screen[0].hash == 0 || full_video.screen[1].hash == 0)
            self_test_fail("full-video source summary is invalid");
        if (filter.publish(false, true) || filter.publish(false, true) ||
            filter.publish(false, true) || !filter.publish(true, true) ||
            filter.publish(false, true) || filter.publish(false, true) ||
            filter.publish(false, true) || !filter.publish(false, true))
            self_test_fail("suspicious transparent-plane filter is invalid");
        if (!filter.publish(true, true) || !filter.publish(false, false))
            self_test_fail("authoritative transparent-plane clear was rejected");
        filter.reset();
        if (!filter.publish(false, true))
            self_test_fail("transparent-plane filter reset failed");

        // A catch-up discard must not turn the next derived empty raster into
        // an authoritative clear.  Keep the last populated plane through the
        // exact repeated-empty sequence, then remove the taint only after a
        // genuinely populated render.  A later game-authored clear remains
        // immediate.
        filter.reset();
        if (!filter.publish(true, true))
            self_test_fail("catch-up visibility fixture rejected population");
        const auto pre_discard_generation =
            catchup_taint.capture_for_render();
        catchup_taint.mark_discarded();
        // An older asynchronous render may complete after this discard; its
        // visible result must not clear the newer catch-up taint.
        catchup_taint.complete_render(pre_discard_generation, true);
        const auto recovery_generation =
            catchup_taint.capture_for_render();
        if (!catchup_taint.active() ||
            filter.publish(
                false, catchup_taint.expected_alpha(
                    recovery_generation, false)) ||
            filter.publish(
                false, catchup_taint.expected_alpha(
                    recovery_generation, false)) ||
            filter.publish(
                false, catchup_taint.expected_alpha(
                    recovery_generation, false)))
            self_test_fail("catch-up discard published a derived empty plane");
        catchup_taint.complete_render(recovery_generation, true);
        if (catchup_taint.active() ||
            !filter.publish(
                true, catchup_taint.expected_alpha(
                    recovery_generation, true)) ||
            !filter.publish(
                false, catchup_taint.expected_alpha(
                    recovery_generation, false)))
            self_test_fail("catch-up visibility guard hid a real plane clear");
    }
    // Production no longer transports 263 HBlank records per frame. Prove
    // that line 0 plus line 192, with one tagged mid-frame write, expands to
    // a complete Engine-B image and publishes the composite descriptor.
    for (unsigned mapping_mode : {0u, 1u, 2u})
    for (bool pixels_enabled : {false, true})
    for (bool direct_publication : {false, true})
    for (bool async_replay : {false, true}) {
        Fixture sparse_fixture(Session + 0x40u, pixels_enabled);
        std::fill(sparse_fixture.bytes.begin() + EngineBFramebufferOffset,
                  sparse_fixture.bytes.begin() + FramebufferOffset,
                  std::byte {0xa5});
        // Exercise the actual service with a truthful one-MiB control extent
        // and independent pixel storage for both Device and WC publication.
        // Poison the exterior pages to detect an offset/bounds regression.
        constexpr std::size_t GuardBytes = 4096;
        std::vector<std::byte> separate_pixels(
            nds4mister::h3d::memory::PublicationBytes + 2 * GuardBytes,
            std::byte {0xcd});
        auto* published_pixels = mapping_mode ?
            separate_pixels.data() + GuardBytes :
            sparse_fixture.bytes.data() + Bank0Offset;
        if (mapping_mode) {
            std::copy(sparse_fixture.bytes.begin() + Bank0Offset,
                      sparse_fixture.bytes.end(), published_pixels);
        }
        auto tagged_write = packet_record(
            frame_packet::RecordKind::Gpu2DRegister,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x04001018, 0x00000123);
        tagged_write.metadata |= frame_packet::RecordScanlineValid |
            (47u << 20);
        const std::vector<frame_packet::Record> sparse_frame {
            packet_record(
                frame_packet::RecordKind::GxRegister,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x04000304, 0x0000820f),
            packet_record(
                frame_packet::RecordKind::Gpu2DRegister,
                static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                0x04001000, 0x00010000),
            packet_record(
                frame_packet::RecordKind::PaletteWrite,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x05000400, 0x0000001f),
            packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, 0, 1),
            tagged_write,
            packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, 192, 1),
            packet_record(
                frame_packet::RecordKind::GxCommand, 0x50, 0, 0, 0),
        };
        const std::vector<frame_packet::Record> off_frame {
            sparse_frame.front(), sparse_frame.back()
        };
        sparse_fixture.publish(
            1, 1, frame_packet::FlagFrameEnd,
            pixels_enabled ? sparse_frame : off_frame);
        Hybrid3DService sparse_service(
            sparse_fixture.bytes.data(),
            mapping_mode ? Bank0Offset : sparse_fixture.bytes.size(),
            {}, true, false, false, async_replay, true, false, nullptr,
            mapping_mode ? published_pixels : nullptr,
            mapping_mode == 2, direct_publication, true);
        if (!sparse_service.initialize())
            self_test_fail("sparse Engine-B service initialization failed");
        bool sparse_applied = false;
        for (unsigned attempt = 0; attempt < 1000 &&
             load_acquire(
                 &sparse_fixture.header->frame_publish_sequence) == 0;
             ++attempt) {
            const auto result = sparse_service.poll();
            if (result == PollResult::Fault) {
                const auto message =
                    std::string("sparse Engine-B service faulted: ") +
                    sparse_service.error();
                self_test_fail(message.c_str());
            }
            sparse_applied |= result == PollResult::Applied;
            std::this_thread::yield();
        }
        std::uint64_t sparse_publish = 0;
        std::uint32_t sparse_format = 0;
        std::uint32_t sparse_frame_number = 0;
        std::uint32_t sparse_bank = 0;
        std::uint32_t sparse_engine_b_pixel = 0;
        for (unsigned attempt = 0; attempt < 20000; ++attempt) {
            std::uint32_t sequence_before = 0;
            if (!nds4mister::h3d::load_counter(
                    &sparse_fixture.header->frame_publish_sequence,
                    &sparse_fixture.header->frame_publish_sequence_reserved,
                    sequence_before) || sequence_before == 0 ||
                (sequence_before & 1u) != 0) {
                std::this_thread::sleep_for(HpsQueuePollInterval);
                continue;
            }
            const auto format = sparse_fixture.header->frame.format;
            const auto frame = sparse_fixture.header->frame.frame;
            const auto bank = sparse_fixture.header->frame.bank;
            std::uint32_t sequence_after = 0;
            if (!nds4mister::h3d::load_counter(
                    &sparse_fixture.header->frame_publish_sequence,
                    &sparse_fixture.header->frame_publish_sequence_reserved,
                    sequence_after) || sequence_before != sequence_after ||
                sparse_fixture.header->frame.sequence != sequence_after) {
                std::this_thread::sleep_for(HpsQueuePollInterval);
                continue;
            }
            sparse_publish = sequence_after;
            sparse_format = format;
            sparse_frame_number = frame;
            sparse_bank = bank;
            const auto engine_b_bank = (bank >> 1) & 1u;
            const auto* engine_b_pixels =
                reinterpret_cast<const std::uint32_t*>(
                    published_pixels + EngineBFramebufferOffset - Bank0Offset +
                    engine_b_bank * nds4mister::h3d::EngineBBankStride);
            sparse_engine_b_pixel = engine_b_pixels[0];
            break;
        }
        if (!sparse_applied ||
            sparse_fixture.header->consumer_sequence != 1 ||
            sparse_publish == 0 ||
            sparse_format != (pixels_enabled ?
                nds4mister::h3d::PixelFormatRgb666A5EngineB :
                nds4mister::h3d::PixelFormatRgb666A5) ||
            sparse_frame_number != 1 ||
            (pixels_enabled && (sparse_bank & 0x02u) == 0) ||
            sparse_engine_b_pixel != (pixels_enabled ? 0x0000003eu :
                                                      0xa5a5a5a5u)) {
            std::cerr << "H3D_SPARSE_ENGINE_B_DIAG consumer="
                      << sparse_fixture.header->consumer_sequence
                      << " applied=" << sparse_applied
                      << " publish="
                      << sparse_publish
                      << " format=" << sparse_format
                      << " frame=" << sparse_frame_number
                      << " bank=" << sparse_bank
                      << " engine_b_pixel=" << sparse_engine_b_pixel
                      << " service_frames="
                      << sparse_service.frames_published()
                      << " engine_b_ready="
                      << sparse_service.engine_b_frame_ready_for_test()
                      << " engine_b_frame="
                      << sparse_service.engine_b_frame_for_test()
                      << " sparse_last_line="
                      << sparse_service.engine_b_last_line_for_test()
                      << " service_error=" << sparse_service.error() << '\n';
            self_test_fail(
                "sparse Engine-B frame did not publish a composite descriptor");
        }
        const auto profile = sparse_service.nds().GPU.GetRenderer().
            GetExternalRendererStageProfile();
        if (sparse_service.engine_b_pixels_enabled() != pixels_enabled ||
            sparse_service.engine_b_frame_ready_for_test() != pixels_enabled ||
            sparse_service.engine_b_snapshot_available() != pixels_enabled ||
            (pixels_enabled && profile.EngineBPixelLines != 192) ||
            (!pixels_enabled && (profile.EngineBPixelLines != 0 ||
                profile.EngineBSpriteLines != 0 ||
                sparse_service.engine_b_copied_bytes_for_test() != 0 ||
                !std::all_of(
                    published_pixels + EngineBFramebufferOffset - Bank0Offset,
                    published_pixels + FramebufferOffset - Bank0Offset,
                    [](std::byte b) { return b == std::byte {0xa5}; }))))
            self_test_fail("Off/On B raster, copies, snapshot or DDR mismatch");
        if (direct_publication !=
                (sparse_service.direct_plane_publications_for_test() != 0))
            self_test_fail("Engine-B policy test missed direct publication");
        if (mapping_mode) {
            if (!std::all_of(separate_pixels.begin(),
                             separate_pixels.begin() + GuardBytes,
                             [](std::byte b) { return b == std::byte {0xcd}; }) ||
                !std::all_of(separate_pixels.end() - GuardBytes,
                             separate_pixels.end(),
                             [](std::byte b) { return b == std::byte {0xcd}; }))
                self_test_fail("split publication crossed a mapping boundary");
            for (std::size_t offset = Bank0Offset; offset < MappingBytes; ++offset) {
                const auto expected = offset >= EngineBFramebufferOffset &&
                    offset < FramebufferOffset ? std::byte {0xa5} : std::byte {};
                if (sparse_fixture.bytes[offset] != expected)
                    self_test_fail("split publication touched old Device alias");
            }
        }
        sparse_fixture.header->magic = QuiesceMagic;
        if (sparse_service.engine_b_snapshot_available())
            self_test_fail("old-session B snapshot remained available");
    }
    std::cout << "H3D_ENGINE_B_POLICY_SELF_TEST_PASS "
                 "publication_modes=24 split_device_wc=1 strict_abi=1 off_pixel_copy_ddr=0\n";

    // Exercise the real snapshot/reservation/enqueue path while the publisher
    // owns an unacknowledged frame. Successors replace the pending frame, but
    // must never reuse the active image or pair pixels with stale metadata.
    {
        Fixture ownership_fixture(Session + 0x49u, true);
        Hybrid3DService ownership_service(
            ownership_fixture.bytes.data(), ownership_fixture.bytes.size(),
            {}, true, false, false, false, false, false, nullptr,
            nullptr, false, false, true);
        if (!ownership_service.initialize())
            self_test_fail("Engine-B ownership fixture did not initialize");
        ownership_service.stop_publication_worker();
        auto& renderer = ownership_service.nds().GPU.GetRenderer();
        renderer.Start3DRendering();
        renderer.Finish3DRendering();
        const auto pixel = [](unsigned frame, std::size_t i) {
            return 0x1f000000u | ((frame * 65537u + i * 17u) & 0x003fffffu);
        };
        const auto check = [&](int index, unsigned frame) {
            if (index < 0 ||
                !ownership_service.publication_frame_has_engine_b_[index] ||
                ownership_service.publication_frame_numbers_[index] != frame ||
                ownership_service.publication_frame_engine_b_number_[index] != frame ||
                ownership_service.publication_frame_engine_b_screen_[index] !=
                    ((frame & 1u) != 0))
                self_test_fail("Engine-B ownership metadata mismatch");
            const auto& pixels =
                *ownership_service.publication_engine_b_frames_[index];
            for (std::size_t i = 0; i < PlanePixels; ++i)
                if (pixels[i] != pixel(frame, i))
                    self_test_fail("Engine-B ownership changed retained pixels");
        };
        constexpr unsigned Copies = 16;
        int active_index = -1;
        for (unsigned frame = 1; frame <= Copies; ++frame) {
            for (std::size_t i = 0; i < PlanePixels; ++i)
                (*ownership_service.engine_b_latest_frame_)[i] = pixel(frame, i);
            ownership_service.engine_b_latest_ready_ = true;
            ownership_service.engine_b_latest_frame_number_ = frame;
            ownership_service.engine_b_latest_screen_ = (frame & 1u) != 0;
            if (!ownership_service.copy_rendered_frame(frame, renderer))
                self_test_fail("Engine-B ownership copy failed");
            if (ownership_service.publication_queue_count_ != 1)
                self_test_fail("Engine-B ownership queue was not bounded");
            const auto newest_index = ownership_service.publication_queue_[
                ownership_service.publication_queue_read_index_];
            check(newest_index, frame);
            if (frame == 1) {
                active_index = ownership_service.dequeue_publication_buffer_locked();
                ownership_service.publication_active_index_ = active_index;
            }
            check(active_index, 1);
        }
        if (ownership_service.engine_b_copied_bytes_for_test() !=
                std::uint64_t(Copies) * PlaneBytes ||
            ownership_service.publication_queue_replacements() != Copies - 2)
            self_test_fail("Engine-B ownership copied twice or lost replacement accounting");
        ownership_service.publication_active_index_ = -1;
        std::cout << "H3D_ENGINE_B_OWNERSHIP_SELF_TEST_PASS frames=16 "
                     "immutable_active=1 full_pixel_check=1 snapshot_copies=1\n";
    }

    {
        EngineBRefreshPacer refresh;
        const auto eleven_skips = [&] {
            for (unsigned i = 0; i < EngineBRefreshPacer::Interval - 1; ++i)
                if (refresh.force(true, false, true))
                    self_test_fail("Engine-B refresh exceeded its admission floor");
        };
        eleven_skips();
        for (unsigned i = 0; i < 100; ++i)
            if (refresh.force(true, true, true) ||
                refresh.force(true, false, false))
                self_test_fail("Engine-B refresh admitted discard or future pixels");
        if (!refresh.force(true, false, true))
            self_test_fail("Engine-B refresh lost its pending eligible admission");
        eleven_skips();
        if (refresh.force(false, false, true))
            self_test_fail("Engine-B refresh forced an ordinary admission");
        eleven_skips();
        refresh.reset();
        eleven_skips();
        if (!refresh.force(true, false, true))
            self_test_fail("Engine-B refresh reset or normal admission leaked phase");

        // Off never enters the new policy: compare the original controller
        // and accumulator against the gated decision over changing pressure.
        AdaptiveCatchupBudget original_budget, off_budget;
        SmoothCatchupPacer original_pacer, off_pacer;
        unsigned forced = 0;
        for (unsigned i = 0; i < 4096; ++i) {
            const auto lead = (i / 13) % 33;
            const auto backlog = std::size_t((i / 7) % 5) * 64;
            const bool original_skip = original_pacer.should_skip(
                original_budget.update(lead, backlog));
            const bool off_skip = off_pacer.should_skip(
                off_budget.update(lead, backlog));
            const bool pixels_enabled = false;
            const bool override_skip = pixels_enabled &&
                refresh.force(off_skip, false, true);
            forced += override_skip;
            if (original_skip != (off_skip && !override_skip))
                self_test_fail("Off changed its catch-up admissions");
        }
        if (forced != 0)
            self_test_fail("Off entered Engine-B refresh policy");
    }

    // Hold the real private replay queue at emergency lead by preloading 36
    // terminal frames followed by a later continuation. No timing-dependent
    // producer race or fabricated renderer result is needed. The first frame
    // swaps 3D; the remainder change B palette pixels without SWAP_BUFFERS.
    // LCD numbering normally lags logical packet numbering; also exercise
    // equal numbering and reject a future snapshot at every terminal boundary.
    struct RefreshScenario { bool pixels; int offset; bool carried_discard; };
    for (const auto scenario : std::array<RefreshScenario, 7> {{
             {false, -1, false}, {true, -1, false},
             {false, 0, false}, {true, 0, false},
             {false, 1, false}, {true, 1, false}, {true, 0, true}}}) {
        const auto pixels_enabled = scenario.pixels;
        const auto display_offset = scenario.offset;
        Fixture refresh_fixture(Session + 0x50u, pixels_enabled);
        Hybrid3DService refresh_service(
            refresh_fixture.bytes.data(), refresh_fixture.bytes.size(), {},
            true, false, false, true, true, false, nullptr, nullptr, false,
            true, true);
        if (!refresh_service.initialize())
            self_test_fail("Engine-B refresh service initialization failed");
        refresh_service.stop_replay_worker();
        if (scenario.carried_discard) {
            // Seed a real discarded primitive list while replay is stopped.
            // Frame one's FLUSH ends it, but that entire frame must remain
            // ineligible; the first safe forced completion therefore is 13.
            auto& nds = refresh_service.nds();
            nds.GPU.GPU3D.SetExternalGeometryDiscard(true);
            nds.GPU.GPU3D.WriteExternalNormalizedCommand(0x40, 0);
            nds.ARM9Timestamp += std::uint64_t {1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.ARM7Timestamp = nds.ARM9Timestamp >> nds.ARM9ClockShift;
            nds.ARM7Target = nds.ARM7Timestamp;
            nds.GPU.GPU3D.Run();
            refresh_service.packet_timestamp_ = nds.ARM7Timestamp;
            if (!nds.GPU.GPU3D.ExternalGeometryDiscardInProgress())
                self_test_fail("Engine-B refresh fixture did not carry geometry discard");
        }
        const auto palette = [](unsigned frame) {
            return (frame & 31u) | (((frame >> 5) & 31u) << 5);
        };
        for (unsigned frame = 1; frame <= 36; ++frame) {
            const auto lcd_frame = static_cast<std::uint32_t>(
                static_cast<int>(frame) + display_offset);
            std::vector<frame_packet::Record> records;
            if (frame == 1) {
                records.push_back(packet_record(
                    frame_packet::RecordKind::GxRegister,
                    static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                    0x04000304, 0x0000820f));
                records.push_back(packet_record(
                    frame_packet::RecordKind::GxRegister,
                    static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                    0x04000350, 0x001f0001));
            }
            if (pixels_enabled) {
                if (frame == 1)
                    records.push_back(packet_record(
                        frame_packet::RecordKind::Gpu2DRegister,
                        static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                        0x04001000, 0x00010000));
                records.push_back(packet_record(
                    frame_packet::RecordKind::PaletteWrite,
                    static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                    0x05000400, palette(frame)));
                records.push_back(packet_record(
                    frame_packet::RecordKind::HBlank, 0, 0, 0, lcd_frame));
                records.push_back(packet_record(
                    frame_packet::RecordKind::HBlank, 0, 0, 192, lcd_frame));
            }
            if (frame == 1)
                records.push_back(packet_record(
                    frame_packet::RecordKind::GxCommand, 0x50, 0, 0, 0));
            refresh_fixture.publish(
                frame, frame, frame_packet::FlagFrameEnd, records);
            if (refresh_service.poll() != PollResult::Applied)
                self_test_fail("Engine-B refresh did not queue an input frame");
        }
        refresh_fixture.publish(37, 100, frame_packet::FlagContinuation, {});
        if (refresh_service.poll() != PollResult::Applied ||
            refresh_service.replay_queue_count() != 37)
            self_test_fail("Engine-B refresh did not retain emergency lead");
        refresh_service.start_replay_worker();
        const auto deadline = std::chrono::steady_clock::now() +
            std::chrono::seconds(20);
        while (refresh_service.replay_packets_applied() != 37 &&
               std::chrono::steady_clock::now() < deadline) {
            if (refresh_service.poll() == PollResult::Fault)
                self_test_fail("Engine-B refresh queued replay faulted");
            std::this_thread::sleep_for(HpsQueuePollInterval);
        }
        refresh_service.stop_replay_worker();
        const bool eligible = pixels_enabled && display_offset <= 0;
        const unsigned first_refresh = scenario.carried_discard ? 13 : 12;
        const unsigned final_refresh = scenario.carried_discard ? 25 : 36;
        const unsigned refresh_count = eligible ?
            (scenario.carried_discard ? 2 : 3) : 0;
        if (refresh_service.replay_packets_applied() != 37 ||
            refresh_service.frame_drop_replay_budget_.load() != 36 ||
            refresh_service.engine_b_forced_refreshes_ != refresh_count ||
            refresh_service.frames_rendered() != refresh_count ||
            refresh_service.arm_render_cancel_requests_.load() != 0 ||
            refresh_service.arm_render_cancellations_.load() != 0 ||
            refresh_service.arm_render_pending_ ||
            refresh_service.replay_geometry_discard_frames_ !=
                (scenario.carried_discard ? 1u : 0u))
            self_test_fail("Engine-B refresh did not complete its bounded queued work");

        const auto check_publication = [&](unsigned previous_frame) {
            auto* header = refresh_fixture.header;
            const auto wait_until = std::chrono::steady_clock::now() +
                std::chrono::seconds(10);
            while ((load_acquire(&header->frame_publish_sequence) == 0 ||
                    header->frame.frame <= previous_frame) &&
                   std::chrono::steady_clock::now() < wait_until)
                std::this_thread::sleep_for(HpsQueuePollInterval);
            const auto expected_frame = header->frame.frame;
            if (expected_frame <= previous_frame || expected_frame > final_refresh ||
                expected_frame % 12 != first_refresh % 12 ||
                header->frame.format != nds4mister::h3d::PixelFormatRgb666A5EngineB ||
                header->frame.sequence != header->frame_publish_sequence ||
                (header->frame.sequence & 1u))
                self_test_fail("Engine-B refresh did not publish its complete snapshot");
            const auto bank = (header->frame.bank >> 1) & 1u;
            const auto* pixels = reinterpret_cast<const std::uint32_t*>(
                refresh_fixture.bytes.data() + EngineBFramebufferOffset +
                bank * nds4mister::h3d::EngineBBankStride);
            const auto value = palette(expected_frame);
            const auto expected = ((value & 31u) << 1) |
                (((value >> 5) & 31u) << 7);
            if (!std::all_of(pixels, pixels + PlanePixels,
                    [expected](std::uint32_t p) { return p == expected; }))
                self_test_fail("Engine-B refresh paired the wrong full-frame pixels");
            nds4mister::h3d::store_counter(
                &header->frame_ack_sequence,
                &header->frame_ack_sequence_reserved,
                header->frame_publish_sequence);
            return expected_frame;
        };
        if (eligible) {
            // First direct publication stays immutable until ACK. The single
            // newest queued successor is frame 36 after replay has drained.
            auto published_frame = check_publication(0);
            if (published_frame != first_refresh)
                self_test_fail("Engine-B refresh lost its first direct publication");
            while (published_frame < final_refresh)
                published_frame = check_publication(published_frame);
        } else if (refresh_fixture.header->frame_publish_sequence != 0) {
            self_test_fail("Off or future B snapshot bypassed emergency admission");
        }
        refresh_service.stop_publication_worker();
        if (!refresh_service.reset_machine() ||
            refresh_service.engine_b_forced_refreshes_ != 0)
            self_test_fail("Engine-B refresh survived its session reset");
        std::cout << "H3D_ENGINE_B_REFRESH_CASE_PASS pixels=" << pixels_enabled
                  << " lcd_offset=" << display_offset
                  << " discarded=" << scenario.carried_discard
                  << " forced=" << refresh_count
                  << " canceled=0 queued=37\n";
    }
    std::cout << "H3D_ENGINE_B_REFRESH_SELF_TEST_PASS cases=7 off_decisions=4096 "
                 "interval=12 no_swap_successors=35\n";

    Fixture fixture(Session);
    const std::vector<frame_packet::Record> continuation {
        packet_record(
            frame_packet::RecordKind::GxRegister,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x04000304, 0x0000820f),
        packet_record(
            frame_packet::RecordKind::Gpu2DRegister,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x04000018, 0x00000123),
        packet_record(
            frame_packet::RecordKind::PaletteWrite,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x05000024, 0x00007c1f),
        packet_record(
            frame_packet::RecordKind::OamWrite,
            static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
            0x07000410, 0x89abcdef),
        packet_record(
            frame_packet::RecordKind::HBlank, 0, 0, 7, 9),
        packet_record(
            frame_packet::RecordKind::VramMap,
            static_cast<std::uint8_t>(AccessWidth::Byte), 0x01,
            0x04000240, 0x00000080),
        packet_record(
            frame_packet::RecordKind::VramWrite,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x06800000, 0x00002211),
        packet_record(
            frame_packet::RecordKind::GxRegister,
            static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
            0x04000060, 0),
    };
    const std::vector<frame_packet::Record> terminal {
        packet_record(
            frame_packet::RecordKind::VramMap,
            static_cast<std::uint8_t>(AccessWidth::Byte), 0x04,
            0x04000240, 0x00820000),
        packet_record(
            frame_packet::RecordKind::VramWrite,
            static_cast<std::uint8_t>(AccessWidth::Half) | 4u, 0x03,
            0x06000000, 0x00006655),
        packet_record(
            frame_packet::RecordKind::GxCommand, 0x10, 0,
            0, 0),
        packet_record(
            frame_packet::RecordKind::GxCommand, 0x50, 0,
            0, 0),
    };
    fixture.publish(1, 9, frame_packet::FlagContinuation, continuation);
    fixture.publish(2, 9, frame_packet::FlagFrameEnd, terminal);

    // Keep the previous plane outstanding. The derived terminal image is
    // dropped, but the fully applied authoritative packet must still retire.
    fixture.header->frame_publish_sequence = 2;
    fixture.header->frame_ack_sequence = 0;

    Hybrid3DService service(fixture.bytes.data(), fixture.bytes.size());
    if (!service.initialize()) self_test_fail("valid service init failed");
    if (service.poll() != PollResult::Applied ||
        fixture.header->consumer_sequence != 1 ||
        service.events_applied() != continuation.size() ||
        service.frames_published() != 0)
        self_test_fail("CONT packet rendered or was not acknowledged");
    if (service.nds().ARM9Timestamp != 0 ||
        service.nds().ARM7Timestamp != 0)
        self_test_fail("non-command packet records advanced synthetic time");
    if (service.poll() != PollResult::Applied ||
        fixture.header->consumer_sequence != 2 ||
        service.events_applied() !=
            continuation.size() + terminal.size() ||
        service.frames_published() != 0 ||
        service.frames_rendered() != 0 ||
        fixture.header->frame_publish_sequence != 2 ||
        fixture.header->frame.sequence != 0)
        self_test_fail("busy return plane did not drop and retire cleanly");

    // Once the prior descriptor is acknowledged, a later terminal packet
    // publishes normally. The dropped frame must never be replayed late.
    fixture.header->frame_ack_sequence = 2;
    fixture.publish(3, 10, frame_packet::FlagFrameEnd, {});
    if (service.poll() != PollResult::Applied ||
        fixture.header->consumer_sequence != 3)
        self_test_fail("return-plane publication did not recover");
    if (fixture.header->service_state !=
            static_cast<std::uint32_t>(ServiceState::Ready))
        self_test_fail("service did not stay ready");
    if (fixture.header->frame_publish_sequence != 4 ||
        fixture.header->frame.sequence != 4 ||
        fixture.header->frame.session != Session ||
        fixture.header->frame.frame != 10 ||
        fixture.header->frame.format !=
            nds4mister::h3d::PixelFormatRgb666A5)
        self_test_fail("published frame descriptor is invalid");
    if (service.nds().ARM9Read8(0x06800000) != 0x11 ||
        service.nds().ARM9Read8(0x06800001) != 0x22)
        self_test_fail("ARM9 VRAM byte enables were not applied");
    if (service.nds().ARM7Read8(0x06000000) != 0x55 ||
        service.nds().ARM7Read8(0x06000001) != 0x66)
        self_test_fail("ARM7 VRAM byte enables were not applied");
    if (service.arm_video_shadow().gpu2d_registers(0)[0x18] != 0x23 ||
        service.arm_video_shadow().gpu2d_registers(0)[0x19] != 0x01)
        self_test_fail("shadow GPU2D register record was not reconstructed");
    const auto& shadow_palette = service.arm_video_shadow().memory(
        melonDS::NDS4MiSTer::Trace2DMemoryRegion::Palette);
    const auto& shadow_oam = service.arm_video_shadow().memory(
        melonDS::NDS4MiSTer::Trace2DMemoryRegion::OAM);
    if (shadow_palette[0x24] != 0x1f ||
        shadow_palette[0x25] != 0x7c ||
        shadow_oam[0x410] != 0xef || shadow_oam[0x411] != 0xcd ||
        shadow_oam[0x412] != 0xab || shadow_oam[0x413] != 0x89 ||
        !service.arm_video_shadow().have_compact_hblank() ||
        service.arm_video_shadow().compact_frame() != 9 ||
        service.arm_video_shadow().compact_line() != 7)
        self_test_fail("shadow palette/OAM/HBlank records were not reconstructed");
    if (service.nds().GPU.GPU2D_A.BGXPos[2] != 0x0123)
        self_test_fail("live melonDS BG2 scroll did not follow the shadow");
    if (service.nds().GPU.ReadPalette<melonDS::u16>(0x05000024) != 0x7c1f)
        self_test_fail("live melonDS palette did not follow the shadow");
    if (service.nds().GPU.ReadOAM<melonDS::u32>(0x07000410) != 0x89abcdef)
        self_test_fail("live melonDS OAM did not follow the shadow");

    // A complete visible phase prefix renders privately on ARM. A solid red
    // backdrop is deliberately asymmetric so this proves live screen routing
    // and color conversion rather than merely counting 192 markers.
    {
        Fixture arm_video_fixture(Session + 21);
        std::vector<frame_packet::Record> arm_video_records {
            packet_record(
                frame_packet::RecordKind::GxRegister,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x04000304, 0x0000820f),
            packet_record(
                frame_packet::RecordKind::Gpu2DRegister,
                static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                0x04000000, 0x00010000),
            packet_record(
                frame_packet::RecordKind::PaletteWrite,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x05000000, 0x0000001f),
        };
        for (std::uint32_t line = 0; line <= 262; ++line) {
            arm_video_records.push_back(packet_record(
                frame_packet::RecordKind::HBlank, 0, 0, line, 77));
        }
        arm_video_records.push_back(packet_record(
            frame_packet::RecordKind::HBlank, 0, 0, 0, 78));
        arm_video_fixture.publish(
            1, 77, frame_packet::FlagContinuation, arm_video_records);
        Hybrid3DService arm_video_service(
            arm_video_fixture.bytes.data(), arm_video_fixture.bytes.size(),
            {}, true, false, true);
        if (!arm_video_service.initialize() ||
            arm_video_service.poll() != PollResult::Applied ||
            arm_video_fixture.header->consumer_sequence != 1 ||
            !arm_video_service.arm_video_frame_ready() ||
            arm_video_service.arm_video_frame() != 77)
            self_test_fail("ARM full-video shadow did not complete a frame");
        for (unsigned attempt = 0;
             attempt < 250 && arm_video_service.frames_published() == 0;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (arm_video_service.frames_published() != 1 ||
            arm_video_fixture.header->frame_publish_sequence != 2 ||
            arm_video_fixture.header->frame.sequence != 2 ||
            arm_video_fixture.header->frame.frame != 77 ||
            arm_video_fixture.header->frame.bank != 1 ||
            arm_video_fixture.header->frame.format !=
                nds4mister::h3d::PixelFormatFullRgb666)
            self_test_fail("ARM full-video worker did not publish a frame");
        const auto top = arm_video_service.arm_video_pixel(0, 0, 191);
        const auto bottom = arm_video_service.arm_video_pixel(1, 0, 191);
        if (top != 0x2000003eu || bottom != 0xff3f3f3fu)
            self_test_fail("ARM full-video shadow did not render backdrop");
        const auto* framebuffer = reinterpret_cast<const std::uint32_t*>(
            arm_video_fixture.bytes.data() + FramebufferOffset);
        const auto bank_words =
            nds4mister::h3d::FullFrameBankStride / sizeof(std::uint32_t);
        const auto screen_words =
            nds4mister::h3d::FullFrameScreenStride /
            sizeof(std::uint32_t);
        if (framebuffer[bank_words] != 0x3eu ||
            framebuffer[bank_words + screen_words] != 0x3ffffu)
            self_test_fail("ARM full-video framebuffer packing is invalid");
    }

    // Production copies and acknowledges input independently of melonDS's
    // renderer. Three complete LCD packets must retire from the four-slot H3B
    // ring immediately, then replay in order on the private worker. A slower
    // worker may omit obsolete drawing, but it may not omit any packet.
    {
        Fixture replay_fixture(Session + 22);
        for (std::uint32_t sequence = 1; sequence <= 3; ++sequence) {
            std::vector<frame_packet::Record> records;
            records.reserve(263);
            if (sequence == 1) {
                records.push_back(packet_record(
                    frame_packet::RecordKind::VramMap,
                    static_cast<std::uint8_t>(AccessWidth::Byte), 0x01,
                    0x04000240, 0x00000081));
                records.push_back(packet_record(
                    frame_packet::RecordKind::VramWrite,
                    static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                    0x06000000, 0x00002211));
                records.push_back(packet_record(
                    frame_packet::RecordKind::VramWrite,
                    static_cast<std::uint8_t>(AccessWidth::Half), 0x0c,
                    0x06000002, 0x44330000));
            }
            for (std::uint32_t line = 0; line <= 262; ++line) {
                records.push_back(packet_record(
                    frame_packet::RecordKind::HBlank, 0, 0,
                    line, 100 + sequence));
            }
            replay_fixture.publish(
                sequence, 100 + sequence,
                frame_packet::FlagFrameEnd, records);
        }
        Hybrid3DService replay_service(
            replay_fixture.bytes.data(), replay_fixture.bytes.size(),
            {}, true, false, true, true);
        if (!replay_service.initialize())
            self_test_fail("asynchronous replay fixture init failed");
        for (std::uint32_t sequence = 1; sequence <= 3; ++sequence) {
            if (replay_service.poll() != PollResult::Applied ||
                replay_fixture.header->consumer_sequence != sequence)
                self_test_fail(
                    "asynchronous replay did not retire copied input");
        }
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 replay_service.replay_packets_applied() != 3;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (replay_service.replay_packets_applied() != 3)
            self_test_fail("asynchronous replay worker lost packet order");
        if (replay_service.nds().GPU.ReadVRAM_ABG<melonDS::u32>(
                0x06000000) != 0x44332211 ||
            replay_service.nds().GPU.ExternalRenderMemorySequence != 1 ||
            replay_service.nds().GPU.ExternalRenderVRAMRevision[0] != 1)
            self_test_fail(
                "asynchronous replay did not batch ordered VRAM revisions");
    }

    // A maximum-size contiguous GX packet exercises fifteen complete batches.
    // It must drain completely at the packet boundary, preserve every command,
    // and advance the same synthetic clock that per-command replay used before
    // batching.
    {
        Fixture geometry_batch_fixture(Session + 24);
        std::vector<frame_packet::Record> records;
        records.reserve(frame_packet::MaxRecordCount);
        for (std::uint32_t index = 0;
             index < frame_packet::MaxRecordCount; ++index) {
            records.push_back(packet_record(
                frame_packet::RecordKind::GxCommand, 0x10, 0,
                0, index & 3u));
        }
        geometry_batch_fixture.publish(
            1, 150, frame_packet::FlagContinuation, records);
        Hybrid3DService geometry_batch_service(
            geometry_batch_fixture.bytes.data(),
            geometry_batch_fixture.bytes.size(),
            {}, true, false, false, true);
        if (!geometry_batch_service.initialize() ||
            geometry_batch_service.poll() != PollResult::Applied ||
            geometry_batch_fixture.header->consumer_sequence != 1)
            self_test_fail("maximum GX batch was not accepted");
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 geometry_batch_service.replay_packets_applied() != 1;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        const auto step =
            (std::uint64_t {1} << 16) >>
            geometry_batch_service.nds().ARM9ClockShift;
        auto& geometry = geometry_batch_service.nds().GPU.GPU3D;
        if (geometry_batch_service.replay_packets_applied() != 1 ||
            geometry.GXCommandDrops != 0 ||
            !geometry.CmdPIPE.IsEmpty() || !geometry.CmdFIFO.IsEmpty() ||
            !geometry.CmdStallQueue.IsEmpty() ||
            geometry_batch_service.nds().ARM7Timestamp !=
                frame_packet::MaxRecordCount * step ||
            (geometry_batch_service.nds().ARM9Timestamp >>
                 geometry_batch_service.nds().ARM9ClockShift) !=
                frame_packet::MaxRecordCount * step)
            self_test_fail("maximum GX batch lost work or time");
    }

    // A packed run can begin after an ordinary GX command and therefore land
    // exactly on the shared 256-command batch boundary. It must flush there
    // before a following ordinary run computes its available batch capacity.
    {
        Fixture mixed_batch_fixture(Session + 28);
        std::vector<frame_packet::Record> records;
        records.reserve(87);
        const auto command = packet_record(
            frame_packet::RecordKind::GxCommand, 0x10, 0, 0, 0);
        records.push_back(command);
        for (std::uint32_t index = 0; index < 85; ++index)
            records.push_back(frame_packet::pack_gx_commands(
                command, command, command));
        records.push_back(command);
        mixed_batch_fixture.publish(
            1, 150, frame_packet::FlagContinuation, records);
        Hybrid3DService mixed_batch_service(
            mixed_batch_fixture.bytes.data(),
            mixed_batch_fixture.bytes.size(),
            {}, true, false, false, true);
        if (!mixed_batch_service.initialize() ||
            mixed_batch_service.poll() != PollResult::Applied ||
            mixed_batch_fixture.header->consumer_sequence != 1)
            self_test_fail("mixed packed GX batch was not accepted");
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 mixed_batch_service.replay_packets_applied() != 1;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        const auto step =
            (std::uint64_t {1} << 16) >>
            mixed_batch_service.nds().ARM9ClockShift;
        if (mixed_batch_service.replay_packets_applied() != 1 ||
            mixed_batch_fixture.header->hps_fault_bits != 0 ||
            mixed_batch_service.nds().ARM7Timestamp != 257 * step)
            self_test_fail("mixed packed GX batch boundary failed");
    }

    // Use the synchronous per-record path as an in-process melonDS oracle for
    // the production contiguous-run path. Exercise lighting, texture state,
    // two-parameter vertices, polygon submission, and two FIFO flushes; the
    // resulting geometry state and vertex RAM must be byte-identical.
    {
        std::vector<frame_packet::Record> records;
        records.reserve(510);
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x40, 0, 0, 0));
        for (std::uint32_t vertex = 0; vertex < 127; ++vertex) {
            records.push_back(packet_record(
                frame_packet::RecordKind::GxCommand, 0x21, 0, 0,
                0x000001ffu ^ vertex));
            records.push_back(packet_record(
                frame_packet::RecordKind::GxCommand, 0x22, 0, 0,
                (vertex << 16) | vertex));
            records.push_back(packet_record(
                frame_packet::RecordKind::GxCommand, 0x23, 0, 0,
                ((vertex * 3u) << 16) | (vertex * 2u)));
            records.push_back(packet_record(
                frame_packet::RecordKind::GxCommand, 0x23, 0, 0,
                vertex * 4u));
        }
        // The measured stream also uses every compact vertex form. Append an
        // exact state-transition check for each while the original VTX_16
        // triangle stream above continues to guarantee nonempty vertex RAM.
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x24, 0, 0, 0x00300801u));
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x25, 0, 0, 0x00300020u));
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x26, 0, 0, 0x00400030u));
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x27, 0, 0, 0x00500040u));
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x28, 0, 0, 0x00100401u));
        records.push_back(packet_record(
            frame_packet::RecordKind::GxCommand, 0x41, 0, 0, 0));

        std::vector<frame_packet::Record> packed_records;
        packed_records.reserve((records.size() + 2) / 3);
        std::size_t packed_index = 0;
        for (; packed_index + 2 < records.size(); packed_index += 3)
            packed_records.push_back(frame_packet::pack_gx_commands(
                records[packed_index], records[packed_index + 1],
                records[packed_index + 2]));
        for (; packed_index < records.size(); ++packed_index)
            packed_records.push_back(records[packed_index]);

        Fixture geometry_oracle_fixture(Session + 25);
        Fixture geometry_run_fixture(Session + 26);
        Fixture geometry_packed_fixture(Session + 27);
        geometry_oracle_fixture.publish(
            1, 151, frame_packet::FlagContinuation, records);
        geometry_run_fixture.publish(
            1, 151, frame_packet::FlagContinuation, records);
        geometry_packed_fixture.publish(
            1, 151, frame_packet::FlagContinuation, packed_records);
        Hybrid3DService geometry_oracle_service(
            geometry_oracle_fixture.bytes.data(),
            geometry_oracle_fixture.bytes.size());
        Hybrid3DService geometry_run_service(
            geometry_run_fixture.bytes.data(),
            geometry_run_fixture.bytes.size(),
            {}, false, false, false, true);
        Hybrid3DService geometry_packed_service(
            geometry_packed_fixture.bytes.data(),
            geometry_packed_fixture.bytes.size(),
            {}, false, false, false, true);
        if (!geometry_oracle_service.initialize() ||
            !geometry_run_service.initialize() ||
            !geometry_packed_service.initialize())
            self_test_fail("GX contiguous-run oracle fixture failed");
        // Keep the synchronous reference on melonDS's ordinary four-entry
        // GX pipe. The production services below use the hybrid contiguous
        // FIFO, so this comparison catches any ordering or terminal-state
        // change introduced by that transport-only fast path.
        geometry_oracle_service.nds().GPU.GPU3D.SetExternalCommandReplay(
            false);
        if (geometry_oracle_service.poll() != PollResult::Applied ||
            geometry_run_service.poll() != PollResult::Applied ||
            geometry_packed_service.poll() != PollResult::Applied)
            self_test_fail("GX contiguous-run oracle fixture failed");
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 geometry_run_service.replay_packets_applied() != 1;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 geometry_packed_service.replay_packets_applied() != 1;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));

        const auto& oracle_nds = geometry_oracle_service.nds();
        const auto& run_nds = geometry_run_service.nds();
        const auto& packed_nds = geometry_packed_service.nds();
        const auto& oracle = oracle_nds.GPU.GPU3D;
        const auto& run = run_nds.GPU.GPU3D;
        const auto& packed = packed_nds.GPU.GPU3D;
        if (geometry_run_service.replay_packets_applied() != 1 ||
            geometry_packed_service.replay_packets_applied() != 1 ||
            geometry_oracle_fixture.header->consumer_sequence != 1 ||
            geometry_run_fixture.header->consumer_sequence != 1 ||
            geometry_packed_fixture.header->consumer_sequence != 1 ||
            oracle_nds.ARM7Timestamp != run_nds.ARM7Timestamp ||
            oracle_nds.ARM7Timestamp != packed_nds.ARM7Timestamp ||
            oracle_nds.ARM9Timestamp != run_nds.ARM9Timestamp ||
            oracle_nds.ARM9Timestamp != packed_nds.ARM9Timestamp ||
            oracle.GXCommandDrops != 0 || run.GXCommandDrops != 0 ||
            packed.GXCommandDrops != 0 ||
            !oracle.CmdPIPE.IsEmpty() || !oracle.CmdFIFO.IsEmpty() ||
            !oracle.CmdStallQueue.IsEmpty() || !run.CmdPIPE.IsEmpty() ||
            !run.CmdFIFO.IsEmpty() || !run.CmdStallQueue.IsEmpty() ||
            !packed.CmdPIPE.IsEmpty() || !packed.CmdFIFO.IsEmpty() ||
            !packed.CmdStallQueue.IsEmpty() ||
            oracle.ExecParamCount != run.ExecParamCount ||
            oracle.ExecParamCount != packed.ExecParamCount ||
            oracle.NumVertices == 0 || oracle.NumPolygons == 0 ||
            oracle.NumVertices != run.NumVertices ||
            oracle.NumVertices != packed.NumVertices ||
            oracle.NumPolygons != run.NumPolygons ||
            oracle.NumPolygons != packed.NumPolygons ||
            std::memcmp(
                oracle.CurVertex, run.CurVertex,
                sizeof(oracle.CurVertex)) != 0 ||
            std::memcmp(
                oracle.CurVertex, packed.CurVertex,
                sizeof(oracle.CurVertex)) != 0 ||
            std::memcmp(
                oracle.VertexColor, run.VertexColor,
                sizeof(oracle.VertexColor)) != 0 ||
            std::memcmp(
                oracle.VertexColor, packed.VertexColor,
                sizeof(oracle.VertexColor)) != 0 ||
            std::memcmp(
                oracle.RawTexCoords, run.RawTexCoords,
                sizeof(oracle.RawTexCoords)) != 0 ||
            std::memcmp(
                oracle.RawTexCoords, packed.RawTexCoords,
                sizeof(oracle.RawTexCoords)) != 0 ||
            std::memcmp(
                oracle.Normal, run.Normal, sizeof(oracle.Normal)) != 0 ||
            std::memcmp(
                oracle.Normal, packed.Normal, sizeof(oracle.Normal)) != 0 ||
            std::memcmp(
                oracle.VertexRAM, run.VertexRAM,
                oracle.NumVertices * sizeof(oracle.VertexRAM[0])) != 0) {
            std::fprintf(
                stderr,
                "H3D_GX_ORACLE_MISMATCH vertices=%u/%u/%u polygons=%u/%u/%u "
                "exec=%u/%u/%u cur=%d,%d,%d/%d,%d,%d/%d,%d,%d "
                "ts7=%llu/%llu/%llu ts9=%llu/%llu/%llu "
                "queue_empty=%d/%d/%d color_eq=%d/%d tex_eq=%d/%d "
                "normal_eq=%d/%d\n",
                oracle.NumVertices, run.NumVertices, packed.NumVertices,
                oracle.NumPolygons, run.NumPolygons, packed.NumPolygons,
                oracle.ExecParamCount, run.ExecParamCount,
                packed.ExecParamCount,
                oracle.CurVertex[0], oracle.CurVertex[1], oracle.CurVertex[2],
                run.CurVertex[0], run.CurVertex[1], run.CurVertex[2],
                packed.CurVertex[0], packed.CurVertex[1],
                packed.CurVertex[2],
                static_cast<unsigned long long>(oracle_nds.ARM7Timestamp),
                static_cast<unsigned long long>(run_nds.ARM7Timestamp),
                static_cast<unsigned long long>(packed_nds.ARM7Timestamp),
                static_cast<unsigned long long>(oracle_nds.ARM9Timestamp),
                static_cast<unsigned long long>(run_nds.ARM9Timestamp),
                static_cast<unsigned long long>(packed_nds.ARM9Timestamp),
                oracle.CmdPIPE.IsEmpty() && oracle.CmdFIFO.IsEmpty() &&
                    oracle.CmdStallQueue.IsEmpty(),
                run.CmdPIPE.IsEmpty() && run.CmdFIFO.IsEmpty() &&
                    run.CmdStallQueue.IsEmpty(),
                packed.CmdPIPE.IsEmpty() && packed.CmdFIFO.IsEmpty() &&
                    packed.CmdStallQueue.IsEmpty(),
                std::memcmp(oracle.VertexColor, run.VertexColor,
                    sizeof(oracle.VertexColor)) == 0,
                std::memcmp(oracle.VertexColor, packed.VertexColor,
                    sizeof(oracle.VertexColor)) == 0,
                std::memcmp(oracle.RawTexCoords, run.RawTexCoords,
                    sizeof(oracle.RawTexCoords)) == 0,
                std::memcmp(oracle.RawTexCoords, packed.RawTexCoords,
                    sizeof(oracle.RawTexCoords)) == 0,
                std::memcmp(oracle.Normal, run.Normal,
                    sizeof(oracle.Normal)) == 0,
                std::memcmp(oracle.Normal, packed.Normal,
                    sizeof(oracle.Normal)) == 0);
            self_test_fail(
                "GX packed replay diverged from melonDS oracle");
        }
        if (std::memcmp(
                oracle.VertexRAM, packed.VertexRAM,
                oracle.NumVertices * sizeof(oracle.VertexRAM[0])) != 0)
            self_test_fail(
                "GX packed vertex RAM diverged from melonDS oracle");
    }

    // Catch-up may discard only the derived polygon list for an obsolete
    // frame. Compare it with a full melonDS oracle across a subsequent visible
    // frame: persistent matrices, lighting/texture inputs, primitive state,
    // and the selected frame's vertex attributes must all match.
    {
        // Vertex has padding after Clipped. Clipping produces new vertices,
        // and those bytes need not be copied or initialized by the compiler.
        // Compare every attribute of each visible vertex in draw order.
        const auto same_vertices = [](const auto& a, const auto& b) {
            const auto same = [](const auto& x, const auto& y) {
                return std::equal(std::begin(x), std::end(x), std::begin(y));
            };
            if (a.NumVertices != b.NumVertices) return false;
            for (unsigned i = 0; i < a.NumVertices; ++i) {
                const auto& x = a.CurVertexRAM[i];
                const auto& y = b.CurVertexRAM[i];
                if (!same(x.Position, y.Position) || !same(x.Color, y.Color) ||
                    !same(x.TexCoords, y.TexCoords) || x.Clipped != y.Clipped ||
                    !same(x.FinalPosition, y.FinalPosition) ||
                    !same(x.FinalColor, y.FinalColor) ||
                    !same(x.HiresPosition, y.HiresPosition))
                    return false;
            }
            return true;
        };
        auto make_geometry_nds = [] {
            melonDS::NDSArgs args;
            args.JIT = std::nullopt;
            auto nds = std::make_unique<melonDS::NDS>(
                std::move(args), nullptr);
            nds->Reset();
            nds->GPU.GPU3D.SetEnabled(true, true);
            nds->GPU.GPU3D.SetExternalCommandReplay(true);
            nds->GPU.GPU3D.SetHighResolutionCoordinatesEnabled(false);
            return nds;
        };
        auto oracle = make_geometry_nds();
        auto discard = make_geometry_nds();
        const auto push = [](melonDS::NDS& nds,
                             std::uint8_t command,
                             std::uint32_t parameter) {
            nds.GPU.GPU3D.WriteExternalNormalizedCommand(
                command, parameter);
            nds.ARM9Timestamp += std::uint64_t {1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.ARM7Timestamp =
                nds.ARM9Timestamp >> nds.ARM9ClockShift;
            nds.ARM7Target = nds.ARM7Timestamp;
            nds.GPU.GPU3D.Run();
        };
        const auto vertex10 = [](std::int32_t x, std::int32_t y,
                                 std::int32_t z) {
            return (static_cast<std::uint32_t>(x) & 0x3ffu) |
                ((static_cast<std::uint32_t>(y) & 0x3ffu) << 10) |
                ((static_cast<std::uint32_t>(z) & 0x3ffu) << 20);
        };
        const auto first_frame = [&](melonDS::NDS& nds) {
            push(nds, 0x10, 1); // position matrix
            push(nds, 0x15, 0); // identity
            push(nds, 0x1c, 0x100);
            push(nds, 0x1c, 0);
            push(nds, 0x1c, 0);
            push(nds, 0x20, 0x00003def);
            push(nds, 0x22, 0x00200010);
            push(nds, 0x29, 0x001f00c0);
            push(nds, 0x40, 0);
            push(nds, 0x24, vertex10(-256, -256, 0));
            push(nds, 0x24, vertex10(256, -256, 0));
            push(nds, 0x24, vertex10(0, 256, 0));
            push(nds, 0x41, 0);
            push(nds, 0x50, 0);
        };
        const auto selected_frame = [&](melonDS::NDS& nds) {
            push(nds, 0x40, 0);
            push(nds, 0x24, vertex10(-192, -128, 0));
            push(nds, 0x24, vertex10(224, -96, 0));
            push(nds, 0x24, vertex10(32, 224, 0));
            push(nds, 0x41, 0);
            push(nds, 0x50, 0);
        };

        discard->GPU.GPU3D.SetExternalGeometryDiscard(true);
        first_frame(*oracle);
        first_frame(*discard);
        if (oracle->GPU.GPU3D.NumVertices == 0 ||
            oracle->GPU.GPU3D.NumPolygons == 0 ||
            discard->GPU.GPU3D.NumVertices != 0 ||
            discard->GPU.GPU3D.NumPolygons != 0 ||
            discard->GPU.GPU3D.ExternalDiscardedVertices != 3)
            self_test_fail(
                "obsolete-frame geometry was not selectively discarded");
        oracle->GPU.GPU3D.VBlank();
        discard->GPU.GPU3D.VBlank();
        discard->GPU.GPU3D.SetExternalGeometryDiscard(false);

        selected_frame(*oracle);
        selected_frame(*discard);
        const auto& oracle_gpu = oracle->GPU.GPU3D;
        const auto& discard_gpu = discard->GPU.GPU3D;
        if (oracle_gpu.NumVertices == 0 || oracle_gpu.NumPolygons == 0 ||
            oracle_gpu.NumPolygons != discard_gpu.NumPolygons ||
            oracle_gpu.CurRAMBank != discard_gpu.CurRAMBank ||
            std::memcmp(
                oracle_gpu.PosMatrix, discard_gpu.PosMatrix,
                sizeof(oracle_gpu.PosMatrix)) != 0 ||
            std::memcmp(
                oracle_gpu.CurVertex, discard_gpu.CurVertex,
                sizeof(oracle_gpu.CurVertex)) != 0 ||
            std::memcmp(
                oracle_gpu.VertexColor, discard_gpu.VertexColor,
                sizeof(oracle_gpu.VertexColor)) != 0 ||
            std::memcmp(
                oracle_gpu.RawTexCoords, discard_gpu.RawTexCoords,
                sizeof(oracle_gpu.RawTexCoords)) != 0 ||
            !same_vertices(oracle_gpu, discard_gpu))
            self_test_fail(
                "visible geometry diverged after obsolete-frame discard");

        // Mario Kart can build one polygon buffer across multiple VBlanks and
        // issue FLUSH later. Once any list in that buffer is discarded, the
        // entire build remains non-renderable through its real FLUSH; mixing
        // later visible lists into the incomplete buffer produces black areas
        // and stray geometry.
        auto split_oracle = make_geometry_nds();
        auto split_discard = make_geometry_nds();
        for (auto* nds : {split_oracle.get(), split_discard.get()}) {
            push(*nds, 0x10, 1); // position matrix
            push(*nds, 0x15, 0); // identity
            push(*nds, 0x20, 0x00003def);
            push(*nds, 0x29, 0x001f00c0);
        }
        split_discard->GPU.GPU3D.SetExternalGeometryDiscard(true);
        push(*split_oracle, 0x40, 0);
        push(*split_discard, 0x40, 0);
        push(*split_oracle, 0x24, vertex10(-256, -256, 0));
        push(*split_discard, 0x24, vertex10(-256, -256, 0));
        push(*split_oracle, 0x24, vertex10(256, -256, 0));
        push(*split_discard, 0x24, vertex10(256, -256, 0));
        push(*split_oracle, 0x24, vertex10(0, 256, 0));
        push(*split_discard, 0x24, vertex10(0, 256, 0));
        push(*split_oracle, 0x41, 0);
        push(*split_discard, 0x41, 0);
        if (!split_discard->GPU.GPU3D
                 .ExternalGeometryDiscardInProgress() ||
            split_discard->GPU.GPU3D.NumVertices != 0 ||
            split_discard->GPU.GPU3D.NumPolygons != 0)
            self_test_fail(
                "discarded polygon buffer lost taint before flush");
        // The service's packet boundary toggles the external request. VBlank
        // itself does not own this taint; the following request transition is
        // the invariant that previously exposed the incomplete buffer.
        split_discard->GPU.GPU3D.SetExternalGeometryDiscard(false);
        if (!split_discard->GPU.GPU3D
                 .ExternalGeometryDiscardInProgress())
            self_test_fail(
                "discarded polygon buffer lost taint at frame boundary");

        // prepare_replay_frame() sees the carried taint and discards the
        // whole continuation frame.
        split_discard->GPU.GPU3D.SetExternalGeometryDiscard(true);
        push(*split_oracle, 0x40, 0);
        push(*split_discard, 0x40, 0);
        push(*split_oracle, 0x24, vertex10(-192, -128, 0));
        push(*split_discard, 0x24, vertex10(-192, -128, 0));
        push(*split_oracle, 0x24, vertex10(224, -96, 0));
        push(*split_discard, 0x24, vertex10(224, -96, 0));
        push(*split_oracle, 0x24, vertex10(32, 224, 0));
        push(*split_discard, 0x24, vertex10(32, 224, 0));
        push(*split_oracle, 0x41, 0);
        push(*split_discard, 0x41, 0);
        push(*split_oracle, 0x50, 0);
        push(*split_discard, 0x50, 0);
        if (split_discard->GPU.GPU3D
                .ExternalGeometryDiscardInProgress() ||
            split_discard->GPU.GPU3D.NumVertices != 0 ||
            split_discard->GPU.GPU3D.NumPolygons != 0 ||
            split_discard->GPU.GPU3D.ExternalDiscardedVertices != 6)
            self_test_fail(
                "tainted polygon buffer was not discarded through flush");
        split_oracle->GPU.GPU3D.VBlank();
        split_discard->GPU.GPU3D.VBlank();
        split_discard->GPU.GPU3D.SetExternalGeometryDiscard(false);

        selected_frame(*split_oracle);
        selected_frame(*split_discard);
        const auto& split_oracle_gpu = split_oracle->GPU.GPU3D;
        const auto& split_discard_gpu = split_discard->GPU.GPU3D;
        if (split_oracle_gpu.NumVertices == 0 ||
            split_oracle_gpu.NumPolygons == 0 ||
            split_oracle_gpu.NumPolygons != split_discard_gpu.NumPolygons ||
            split_oracle_gpu.CurRAMBank != split_discard_gpu.CurRAMBank ||
            !same_vertices(split_oracle_gpu, split_discard_gpu))
            self_test_fail(
                "visible geometry diverged after tainted-buffer discard");
    }

    // The four-band scheduler may change only ownership of disjoint scanline
    // rows. Render the same polygon buffer through stock single-worker
    // melonDS and the queued dual-core path, then compare the externally
    // visible plane plus complete native color/depth/attribute buffers.
    {
        const auto saved_environment = [](const char* name) {
            const char* value = std::getenv(name);
            return value ? std::optional<std::string>(value) : std::nullopt;
        };
        const auto saved_dual = saved_environment("NDS4MISTER_DUAL_CORE_3D");
        const auto saved_adaptive =
            saved_environment("NDS4MISTER_ADAPTIVE_RASTER_SPLIT");
        const auto saved_bands =
            saved_environment("NDS4MISTER_RASTER_BAND_QUEUE");
        const auto saved_x_partition = saved_environment(
            "NDS4MISTER_RASTER_X_PARTITION");
        const auto saved_band_delay = saved_environment(
            "NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER");
        const auto saved_sparse_clear = saved_environment(
            "NDS4MISTER_DISABLE_SPARSE_3D_CLEAR");
        const auto saved_texture_cache = saved_environment(
            "NDS4MISTER_DISABLE_SOFT_TEXTURE_CACHE");
        const auto restore_environment = [](const char* name,
                                            const auto& value) {
            if (value)
                setenv(name, value->c_str(), 1);
            else
                unsetenv(name);
        };
        const auto make_renderer_nds = [](bool band_queue,
                                          bool sparse_clear = true,
                                          bool texture_cache = true,
                                          bool x_partition = false) {
            if (x_partition)
                setenv("NDS4MISTER_RASTER_X_PARTITION", "1", 1);
            else
                unsetenv("NDS4MISTER_RASTER_X_PARTITION");
            if (sparse_clear)
                unsetenv("NDS4MISTER_DISABLE_SPARSE_3D_CLEAR");
            else
                setenv("NDS4MISTER_DISABLE_SPARSE_3D_CLEAR", "1", 1);
            if (texture_cache)
                unsetenv("NDS4MISTER_DISABLE_SOFT_TEXTURE_CACHE");
            else
                setenv("NDS4MISTER_DISABLE_SOFT_TEXTURE_CACHE", "1", 1);
            if (band_queue)
            {
                setenv("NDS4MISTER_DUAL_CORE_3D", "1", 1);
                setenv("NDS4MISTER_ADAPTIVE_RASTER_SPLIT", "1", 1);
                setenv("NDS4MISTER_RASTER_BAND_QUEUE", "1", 1);
                setenv(
                    "NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER", "1", 1);
            }
            else
            {
                unsetenv("NDS4MISTER_DUAL_CORE_3D");
                unsetenv("NDS4MISTER_ADAPTIVE_RASTER_SPLIT");
                unsetenv("NDS4MISTER_RASTER_BAND_QUEUE");
                unsetenv("NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER");
            }
            melonDS::NDSArgs args;
            args.JIT = std::nullopt;
            auto nds = std::make_unique<melonDS::NDS>(
                std::move(args), nullptr);
            nds->Reset();
            nds->GPU.GPU3D.SetEnabled(true, true);
            nds->GPU.GPU3D.SetExternalCommandReplay(true);
            nds->GPU.GPU3D.SetHighResolutionCoordinatesEnabled(false);
            melonDS::RendererSettings settings {
                1, true, false, false, false, false, false, true, true};
            auto& renderer = nds->GPU.GetRenderer();
            renderer.SetRenderSettings(settings);
            // Enabling melonDS's threaded renderer launches one initial job.
            renderer.Finish3DRendering();
            for (std::uint32_t y = 0; y < PlaneHeight; ++y)
                if (!renderer.Get3DScanline(y))
                    self_test_fail("band-queue startup render returned null");
            return nds;
        };
        auto oracle = make_renderer_nds(false, false);
        auto queued = make_renderer_nds(true, true);
        const auto push = [](melonDS::NDS& nds,
                             std::uint8_t command,
                             std::uint32_t parameter) {
            nds.GPU.GPU3D.WriteExternalNormalizedCommand(
                command, parameter);
            nds.ARM9Timestamp += std::uint64_t {1} << 16;
            nds.ARM9Target = nds.ARM9Timestamp;
            nds.ARM7Timestamp =
                nds.ARM9Timestamp >> nds.ARM9ClockShift;
            nds.ARM7Target = nds.ARM7Timestamp;
            nds.GPU.GPU3D.Run();
        };
        const auto vertex10 = [](std::int32_t x, std::int32_t y,
                                 std::int32_t z) {
            return (static_cast<std::uint32_t>(x) & 0x3ffu) |
                ((static_cast<std::uint32_t>(y) & 0x3ffu) << 10) |
                ((static_cast<std::uint32_t>(z) & 0x3ffu) << 20);
        };
        const auto build_frame = [&](melonDS::NDS& nds) {
            push(nds, 0x10, 1); // position matrix
            push(nds, 0x15, 0); // identity
            push(nds, 0x20, 0x001f00c0);
            push(nds, 0x29, 0x001f00c0);
            for (int triangle = 0; triangle < 10; ++triangle)
            {
                const std::int32_t dx = (triangle % 5 - 2) * 12;
                const std::int32_t dy = (triangle / 5) * 16;
                push(nds, 0x40, 0); // triangles
                push(nds, 0x24, vertex10(-256 + dx, -256 + dy, 0));
                push(nds, 0x24, vertex10(256 + dx, -256 + dy, 0));
                push(nds, 0x24, vertex10(dx, 256 + dy, 0));
                push(nds, 0x41, 0);
            }
            push(nds, 0x50, 0); // flush
            nds.GPU.GPU3D.VBlank();
        };
        const auto build_sparse_frame = [&](melonDS::NDS& nds) {
            push(nds, 0x10, 1); // position matrix
            push(nds, 0x15, 0); // identity
            push(nds, 0x20, 0x001f00c0);
            push(nds, 0x29, 0x001f00c0);
            push(nds, 0x40, 0); // one small, centered triangle
            push(nds, 0x24, vertex10(-48, -48, 0));
            push(nds, 0x24, vertex10(48, -48, 0));
            push(nds, 0x24, vertex10(0, 48, 0));
            push(nds, 0x41, 0);
            push(nds, 0x50, 0); // flush
            nds.GPU.GPU3D.VBlank();
        };
        const auto render_and_compare = [](
            melonDS::NDS& reference, melonDS::NDS& candidate,
            const char* failure, bool identical_hint = false) {
            auto& reference_renderer = reference.GPU.GetRenderer();
            auto& candidate_renderer = candidate.GPU.GetRenderer();
            reference.GPU.GPU3D.RenderFrameIdentical = false;
            candidate.GPU.GPU3D.RenderFrameIdentical = identical_hint;
            reference_renderer.Start3DRendering();
            candidate_renderer.Start3DRendering();
            reference_renderer.Finish3DRendering();
            candidate_renderer.Finish3DRendering();
            for (std::uint32_t y = 0; y < PlaneHeight; ++y)
            {
                const auto* reference_line =
                    reference_renderer.Get3DScanline(y);
                const auto* candidate_line =
                    candidate_renderer.Get3DScanline(y);
                if (!reference_line || !candidate_line ||
                    std::memcmp(
                        reference_line, candidate_line,
                        PlaneWidth * sizeof(std::uint32_t)) != 0)
                    self_test_fail(failure);
            }
            melonDS::u64 reference_hashes[3] {};
            melonDS::u64 candidate_hashes[3] {};
            if (!reference_renderer.Get3DNativeBufferHashes(
                    reference_hashes) ||
                !candidate_renderer.Get3DNativeBufferHashes(
                    candidate_hashes) ||
                std::memcmp(
                    reference_hashes, candidate_hashes,
                    sizeof(reference_hashes)) != 0)
                self_test_fail(failure);
        };
        // Quality controls must match an effect-disabled reference renderer,
        // without rewriting guest registers or the geometry submission lists.
        const char* quality_names[] = {
            "NDS4MISTER_DISABLE_3D_AA", "NDS4MISTER_DISABLE_3D_EDGE",
            "NDS4MISTER_DISABLE_3D_FOG", "NDS4MISTER_DISABLE_3D_SHADOWS"};
        std::array<std::optional<std::string>, 4> saved_quality;
        for (unsigned i = 0; i < 4; ++i) {
            saved_quality[i] = saved_environment(quality_names[i]);
            unsetenv(quality_names[i]);
        }
        constexpr unsigned quality_bits[] = {1u << 4, 1u << 5, 1u << 7};
        for (bool dual : {false, true})
        for (unsigned disabled : {0u, 16u, 32u, 128u, 144u, 176u})
        {
            auto reference = make_renderer_nds(false, false);
            auto full = make_renderer_nds(false, false);
            for (unsigned i = 0; i < 3; ++i)
                setenv(quality_names[i], (disabled & quality_bits[i]) ? "1" : "0", 1);
            auto reduced = make_renderer_nds(dual, true);
            for (const char* name : quality_names) unsetenv(name);
            for (auto* nds : {reference.get(), full.get(), reduced.get()}) {
                build_sparse_frame(*nds);
                auto& g = nds->GPU.GPU3D;
                g.DispCnt = g.RenderDispCnt = 176;
                g.RenderClearAttr1 = 0x1f00801fu;
                g.RenderClearAttr2 = 0x7fff;
                g.RenderFogColor = 0x100c4210;
                g.RenderFogOffset = g.RenderFogShift = 0;
                std::fill_n(g.RenderFogDensityTable, 34, 0x40);
                std::fill_n(g.RenderEdgeTable, 8, 0x7c00);
                for (unsigned i = 0; i < g.RenderNumPolygons; ++i)
                    g.RenderPolygonRAM[i]->Attr |= 0x01008000u;
            }
            reference->GPU.GPU3D.RenderDispCnt &= ~disabled;
            const auto guest_count = reduced->GPU.GPU3D.RenderNumPolygons;
            const auto guest_polygon = *reduced->GPU.GPU3D.RenderPolygonRAM[0];
            render_and_compare(*reference, *reduced,
                "quality reduction diverged from effect-disabled reference");
            // Repeated frames also exercise sparse-clear reuse.
            render_and_compare(*reference, *reduced,
                "repeated quality reduction diverged from reference");
            auto& full_renderer = full->GPU.GetRenderer();
            full_renderer.Start3DRendering(); full_renderer.Finish3DRendering();
            for (unsigned y = 0; y < PlaneHeight; ++y) full_renderer.Get3DScanline(y);
            melonDS::u64 full_hashes[3] {}, reduced_hashes[3] {};
            full_renderer.Get3DNativeBufferHashes(full_hashes);
            reduced->GPU.GetRenderer().Get3DNativeBufferHashes(reduced_hashes);
            if ((std::memcmp(full_hashes, reduced_hashes, sizeof(full_hashes)) != 0) !=
                    (disabled != 0))
                self_test_fail("quality fixture lacks positive effect control");
            auto& g = reduced->GPU.GPU3D;
            if (g.DispCnt != 176 || g.RenderDispCnt != 176 ||
                g.RenderNumPolygons != guest_count ||
                std::memcmp(&guest_polygon, g.RenderPolygonRAM[0], sizeof(guest_polygon)))
                self_test_fail("quality reduction modified guest geometry state");
            // Runtime guest state changes must refresh the renderer snapshot.
            reference->GPU.GPU3D.RenderDispCnt = g.RenderDispCnt = 0;
            render_and_compare(*reference, *reduced,
                "quality state transition diverged from reference");
        }
        std::cout << "H3D_GRAPHICS_QUALITY_EFFECT_ORACLE_PASS cases=12\n";

        // Toggle the same mapped word used by the host, including frames whose
        // guest geometry is identical. Compare all native buffers and pixels.
        const auto saved_control = saved_environment("NDS4MISTER_GRAPHICS_CONTROL");
        unsetenv("NDS4MISTER_GRAPHICS_CONTROL");
        char control_path[] = "/tmp/nds-aa-oracle-XXXXXX";
        const int control_fd = mkstemp(control_path);
        const std::uint32_t initial_control = nds4mister::GraphicsControl::AAOn;
        if (control_fd < 0 || write(control_fd, &initial_control, 4) != 4)
            self_test_fail("AA control fixture creation failed");
        close(control_fd);
        for (bool dual : {false, true}) {
            auto reference = make_renderer_nds(false, false);
            setenv("NDS4MISTER_GRAPHICS_CONTROL", control_path, 1);
            nds4mister::GraphicsControl control(true);
            auto candidate = make_renderer_nds(dual, true);
            unsetenv("NDS4MISTER_GRAPHICS_CONTROL");
            if (!control.attached()) self_test_fail("AA control fixture mapping failed");
            for (auto* nds : {reference.get(), candidate.get()}) {
                build_sparse_frame(*nds);
                nds->GPU.GPU3D.DispCnt = nds->GPU.GPU3D.RenderDispCnt = 16;
                nds->GPU.GPU3D.RenderClearAttr1 = 0x1f00001f;
                nds->GPU.GPU3D.RenderClearAttr2 = 0x7fff;
            }
            melonDS::u64 on_hashes[3] {}, off_hashes[3] {};
            for (bool on : {true, false, false, true, true, false, true}) {
                control.setAntiAlias(on);
                reference->GPU.GPU3D.RenderDispCnt = on ? 16 : 0;
                render_and_compare(*reference, *candidate,
                    "live AA change reused stale pixels", true);
                candidate->GPU.GetRenderer().Get3DNativeBufferHashes(on ? on_hashes : off_hashes);
                if (candidate->GPU.GPU3D.DispCnt != 16 ||
                    candidate->GPU.GPU3D.RenderDispCnt != 16)
                    self_test_fail("live AA changed guest registers");
            }
            if (!std::memcmp(on_hashes, off_hashes, sizeof(on_hashes)))
                self_test_fail("live AA fixture is vacuous");
        }
        unlink(control_path);
        restore_environment("NDS4MISTER_GRAPHICS_CONTROL", saved_control);
        std::cout << "H3D_GRAPHICS_LIVE_AA_ORACLE_PASS cases=14\n";

        build_frame(*oracle);
        build_frame(*queued);
        if (oracle->GPU.GPU3D.RenderNumPolygons <= 8 ||
            oracle->GPU.GPU3D.RenderNumPolygons !=
                queued->GPU.GPU3D.RenderNumPolygons)
            self_test_fail("band-queue oracle polygon fixture is too small");

        auto& oracle_renderer = oracle->GPU.GetRenderer();
        auto& queued_renderer = queued->GPU.GetRenderer();
        oracle_renderer.Start3DRendering();
        queued_renderer.Start3DRendering();
        oracle_renderer.Finish3DRendering();
        queued_renderer.Finish3DRendering();
        for (std::uint32_t y = 0; y < PlaneHeight; ++y)
        {
            const auto* oracle_line = oracle_renderer.Get3DScanline(y);
            const auto* queued_line = queued_renderer.Get3DScanline(y);
            if (!oracle_line || !queued_line ||
                std::memcmp(
                    oracle_line, queued_line,
                    PlaneWidth * sizeof(std::uint32_t)) != 0)
                self_test_fail("band-queue color plane diverged from oracle");
        }
        melonDS::u64 oracle_hashes[3] {};
        melonDS::u64 queued_hashes[3] {};
        if (!oracle_renderer.Get3DNativeBufferHashes(oracle_hashes) ||
            !queued_renderer.Get3DNativeBufferHashes(queued_hashes) ||
            std::memcmp(
                oracle_hashes, queued_hashes,
                sizeof(oracle_hashes)) != 0)
            self_test_fail("band-queue native buffers diverged from oracle");
        const auto queue_profile =
            queued_renderer.GetExternalRendererStageProfile();
        const auto oracle_profile =
            oracle_renderer.GetExternalRendererStageProfile();
        const char* weighted_bands =
            std::getenv("NDS4MISTER_WEIGHTED_RASTER_BANDS");
        const bool weighted_band_test = weighted_bands &&
            std::strcmp(weighted_bands, "1") == 0;
        // The delayed worker must force a real context jump. Its skipped
        // job has a variable height in the weighted layout.
        if (queue_profile.ThreeDBandQueueFrames != 1 ||
            queue_profile.ThreeDBandQueueJobs != 4 ||
            queue_profile.ThreeDBandQueueAdvancedScanlines <
                (weighted_band_test ? 1u : 48u))
            self_test_fail("four-band raster queue did not execute");
        if (queue_profile.ThreeDModePolygons[0] != 10 ||
            queue_profile.ThreeDTextureFormatPolygons[0] != 10 ||
            queue_profile.ThreeDBlendModePolygons[0] != 10 ||
            std::memcmp(
                oracle_profile.ThreeDModePolygons,
                queue_profile.ThreeDModePolygons,
                sizeof(queue_profile.ThreeDModePolygons)) != 0 ||
            std::memcmp(
                oracle_profile.ThreeDModeScanlines,
                queue_profile.ThreeDModeScanlines,
                sizeof(queue_profile.ThreeDModeScanlines)) != 0 ||
            std::memcmp(
                oracle_profile.ThreeDDepthModePolygons,
                queue_profile.ThreeDDepthModePolygons,
                sizeof(queue_profile.ThreeDDepthModePolygons)) != 0)
            self_test_fail("raster-mode census diverged from oracle");
        std::cout << "H3D_RASTER_BAND_ORACLE_PASS jobs="
                  << queue_profile.ThreeDBandQueueJobs
                  << " advanced_scanlines="
                  << queue_profile.ThreeDBandQueueAdvancedScanlines << '\n';

        // A constant clear should restore only pixels touched by the prior
        // frame. Keep the original full-buffer clear enabled in the oracle
        // and compare complete color/depth/attribute buffers after sparse,
        // dense, empty, state-transition, fog, AA, and clear-image sequences.
        auto sparse_oracle = make_renderer_nds(false, false);
        auto sparse_candidate = make_renderer_nds(false, true);
        melonDS::u64 sparse_empty_hashes[3] {};
        if (!sparse_oracle->GPU.GetRenderer().Get3DNativeBufferHashes(
                sparse_empty_hashes))
            self_test_fail("sparse-clear startup hash unavailable");
        build_sparse_frame(*sparse_oracle);
        build_sparse_frame(*sparse_candidate);
        if (sparse_oracle->GPU.GPU3D.RenderNumPolygons != 1 ||
            sparse_candidate->GPU.GPU3D.RenderNumPolygons != 1)
            self_test_fail("sparse-clear polygon fixture is not sparse");
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear sparse frame diverged from full-clear oracle");
        melonDS::u64 sparse_drawn_hashes[3] {};
        if (!sparse_oracle->GPU.GetRenderer().Get3DNativeBufferHashes(
                sparse_drawn_hashes) ||
            std::memcmp(
                sparse_empty_hashes, sparse_drawn_hashes,
                sizeof(sparse_empty_hashes)) == 0)
            self_test_fail("sparse-clear polygon fixture had no raster effect");

        sparse_oracle->GPU.GPU3D.RenderNumPolygons = 0;
        sparse_candidate->GPU.GPU3D.RenderNumPolygons = 0;
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear empty frame diverged from full-clear oracle");
        melonDS::u64 sparse_restored_hashes[3] {};
        if (!sparse_oracle->GPU.GetRenderer().Get3DNativeBufferHashes(
                sparse_restored_hashes) ||
            std::memcmp(
                sparse_drawn_hashes, sparse_restored_hashes,
                sizeof(sparse_drawn_hashes)) == 0)
            self_test_fail("sparse-clear empty frame did not restore damage");

        build_frame(*sparse_oracle);
        build_frame(*sparse_candidate);
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear dense frame diverged from full-clear oracle");
        sparse_oracle->GPU.GPU3D.RenderNumPolygons = 0;
        sparse_candidate->GPU.GPU3D.RenderNumPolygons = 0;
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear post-dense clear diverged from oracle");

        for (auto* nds : {sparse_oracle.get(), sparse_candidate.get()})
        {
            nds->GPU.GPU3D.RenderClearAttr1 = 0x1f123456;
            nds->GPU.GPU3D.RenderClearAttr2 = 0x00004210;
        }
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear state transition diverged from oracle");
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear repeated empty frame diverged from oracle");

        for (auto* nds : {sparse_oracle.get(), sparse_candidate.get()})
        {
            auto& gpu3d = nds->GPU.GPU3D;
            gpu3d.RenderDispCnt |= (1u << 7);
            gpu3d.RenderClearAttr1 |= (1u << 15);
            gpu3d.RenderFogColor = 0x100c4210;
            gpu3d.RenderFogOffset = 0;
            gpu3d.RenderFogShift = 0;
            std::fill_n(gpu3d.RenderFogDensityTable, 34, 0x40);
        }
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear fog frame diverged from full-clear oracle");
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear repeated fog frame diverged from oracle");

        for (auto* nds : {sparse_oracle.get(), sparse_candidate.get()})
        {
            auto& gpu3d = nds->GPU.GPU3D;
            gpu3d.RenderDispCnt &= ~(1u << 7);
            gpu3d.RenderDispCnt |= (1u << 4);
            gpu3d.RenderClearAttr1 &= ~(1u << 15);
        }
        build_sparse_frame(*sparse_oracle);
        build_sparse_frame(*sparse_candidate);
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear antialias frame diverged from oracle");
        build_sparse_frame(*sparse_oracle);
        build_sparse_frame(*sparse_candidate);
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear repeated antialias frame diverged from oracle");

        for (auto* nds : {sparse_oracle.get(), sparse_candidate.get()})
        {
            auto& gpu3d = nds->GPU.GPU3D;
            gpu3d.RenderNumPolygons = 0;
            gpu3d.RenderDispCnt = (1u << 14);
            gpu3d.RenderClearAttr1 = 0;
            gpu3d.RenderClearAttr2 = 0;
        }
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear clear-image frame diverged from oracle");
        for (auto* nds : {sparse_oracle.get(), sparse_candidate.get()})
        {
            nds->GPU.GPU3D.RenderDispCnt = 0;
            nds->GPU.GPU3D.RenderClearAttr1 = 0x1f001084;
            nds->GPU.GPU3D.RenderClearAttr2 = 0x00001000;
        }
        render_and_compare(
            *sparse_oracle, *sparse_candidate,
            "sparse-clear image-to-constant transition diverged from oracle");

        const auto oracle_clear_before =
            sparse_oracle->GPU.GetRenderer()
                .GetExternalRendererStageProfile().ThreeDClearNs;
        const auto sparse_clear_before =
            sparse_candidate->GPU.GetRenderer()
                .GetExternalRendererStageProfile().ThreeDClearNs;
        for (int iteration = 0; iteration < 64; ++iteration)
            render_and_compare(
                *sparse_oracle, *sparse_candidate,
                "sparse-clear empty benchmark diverged from oracle");
        const auto oracle_clear_after =
            sparse_oracle->GPU.GetRenderer()
                .GetExternalRendererStageProfile().ThreeDClearNs;
        const auto sparse_clear_after =
            sparse_candidate->GPU.GetRenderer()
                .GetExternalRendererStageProfile().ThreeDClearNs;
        std::cout << "H3D_SPARSE_CLEAR_ORACLE_PASS full_clear_ns="
                  << oracle_clear_after - oracle_clear_before
                  << " sparse_clear_ns="
                  << sparse_clear_after - sparse_clear_before << '\n';

        // The cached-modulate interior helper used to be selected only when
        // polygon alpha was 31.  Compare its widened translucent path against
        // melonDS's uncached generic texture renderer.  Both instances consume
        // identical geometry, texture/palette bytes, depth, fog, AA, and clear
        // state; the final color/depth/attribute buffers include both the top
        // pixel and the antialias/fallback pixel underneath it.
        auto translucent_oracle = make_renderer_nds(false, false, false);
        auto translucent_candidate = make_renderer_nds(false, false, true);
        const auto configure_texture_memory = [](melonDS::NDS& nds) {
            auto& gpu = nds.GPU;
            gpu.MapVRAM_AB(0, 0x83); // bank A, texture slot 0
            gpu.MapVRAM_E(4, 0x83);  // bank E, texture palette
            for (std::uint32_t texel = 0; texel < 64; ++texel)
                gpu.VRAM_A[texel] = static_cast<std::uint8_t>(
                    ((texel & 31) << 3) | (texel & 7)); // A5I3
            for (std::uint32_t entry = 0; entry < 8; ++entry)
            {
                const std::uint16_t color = static_cast<std::uint16_t>(
                    ((entry * 3 + 1) & 31) |
                    (((entry * 5 + 7) & 31) << 5) |
                    (((entry * 7 + 11) & 31) << 10));
                std::memcpy(&gpu.VRAM_E[entry * 2], &color, sizeof(color));
            }
            std::memset(
                gpu.VRAMDirty[0].Data, 0xff,
                sizeof(gpu.VRAMDirty[0].Data));
            std::memset(
                gpu.VRAMDirty[4].Data, 0xff,
                sizeof(gpu.VRAMDirty[4].Data));
        };
        configure_texture_memory(*translucent_oracle);
        configure_texture_memory(*translucent_candidate);

        struct TranslucentScenario
        {
            std::uint8_t AlphaRef;
            std::uint8_t WrapFlags;
            bool Perspective;
            bool AlphaBlend;
            bool WriteDepth;
            bool Fog;
            bool ClearFog;
            bool AntiAlias;
            bool EdgeMarking;
            bool DuplicateIds;
            bool DepthLayers;
            bool ClipLeft;
        };
        constexpr TranslucentScenario translucent_scenarios[] {
            {0,  0x0, false, false, false, false, false, false, false, false, false, false},
            {1,  0x3, false, true,  false, false, false, false, false, false, false, false},
            {15, 0xf, false, true,  true,  false, false, false, false, true,  true,  false},
            {30, 0x5, true,  true,  false, false, false, false, false, false, false, false},
            {31, 0xa, true,  true,  true,  false, false, false, false, false, true,  false},
            {7,  0x1, false, true,  true,  true,  true,  false, false, true,  true,  false},
            {12, 0x2, true,  true,  false, true,  false, false, false, false, false, false},
            {3,  0xc, false, true,  true,  false, false, true,  true,  false, true,  false},
            {20, 0x9, true,  true,  false, true,  true,  true,  true,  true,  true,  true },
        };
        const auto configure_translucent_frame = [](
            melonDS::NDS& nds, const TranslucentScenario& scenario,
            std::uint32_t scenario_index) {
            auto& gpu3d = nds.GPU.GPU3D;
            gpu3d.RenderDispCnt = 1u |
                (static_cast<std::uint32_t>(scenario.AlphaBlend) << 3) |
                (static_cast<std::uint32_t>(scenario.AntiAlias) << 4) |
                (static_cast<std::uint32_t>(scenario.EdgeMarking) << 5) |
                (static_cast<std::uint32_t>(scenario.Fog) << 7);
            gpu3d.RenderAlphaRef = scenario.AlphaRef;
            gpu3d.RenderClearAttr1 = 0x0712254au |
                (static_cast<std::uint32_t>(scenario.ClearFog) << 15);
            gpu3d.RenderClearAttr2 = 0x00007fffu;
            gpu3d.RenderFogColor = 0x13004d2bu;
            gpu3d.RenderFogOffset = 0x00080000u;
            gpu3d.RenderFogShift = 1;
            for (std::uint32_t index = 0; index < 34; ++index)
                gpu3d.RenderFogDensityTable[index] =
                    static_cast<std::uint8_t>((index * 13 + 5) & 0x7f);
            for (std::uint32_t index = 0;
                 index < gpu3d.RenderNumPolygons; ++index)
            {
                auto* polygon = gpu3d.RenderPolygonRAM[index];
                // Keep one opaque foreground polygon in the AA/depth-layer
                // cases. Its edge creates a lower-pixel fallback target for
                // the following translucent interiors.
                const std::uint32_t alpha =
                    scenario.DepthLayers && index == 0 ? 31u :
                    1u + ((scenario_index * 11u + index * 7u) % 30u);
                const std::uint32_t polygon_id =
                    scenario.DuplicateIds && index >= 1 && index <= 3 ?
                        9u : (index + 17u) & 0x3fu;
                polygon->Attr = 0x000000c0u |
                    (polygon_id << 24) | (alpha << 16) |
                    (static_cast<std::uint32_t>(scenario.WriteDepth) << 11) |
                    (static_cast<std::uint32_t>(scenario.Fog && (index & 1))
                        << 15);
                polygon->TexParam = (6u << 26) |
                    (static_cast<std::uint32_t>(scenario.WrapFlags) << 16);
                polygon->TexPalette = 0;
                polygon->FacingView = true;
                polygon->Translucent = alpha < 31;
                polygon->IsShadowMask = false;
                polygon->IsShadow = false;
                polygon->WBuffer = scenario.Perspective;
                const std::int32_t depth = scenario.DepthLayers ?
                    (index == 0 ? 0x00100000 :
                     index < 5 ? 0x00200000 : 0x00080000) :
                    0x00100000 + static_cast<std::int32_t>(index * 0x1000);
                for (std::uint32_t vertex = 0;
                     vertex < polygon->NumVertices; ++vertex)
                {
                    polygon->FinalZ[vertex] = depth;
                    polygon->FinalW[vertex] = scenario.Perspective ?
                        0x0800 + static_cast<std::int32_t>(
                            vertex * 0x500 + index * 0x40) : 0x1000;
                    polygon->Vertices[vertex]->FinalColor[0] =
                        static_cast<std::int32_t>(
                            ((index * 5 + vertex * 17 + 3) & 63) << 3);
                    polygon->Vertices[vertex]->FinalColor[1] =
                        static_cast<std::int32_t>(
                            ((index * 9 + vertex * 11 + 7) & 63) << 3);
                    polygon->Vertices[vertex]->FinalColor[2] =
                        static_cast<std::int32_t>(
                            ((index * 13 + vertex * 7 + 19) & 63) << 3);
                    polygon->Vertices[vertex]->TexCoords[0] =
                        static_cast<std::int16_t>(
                            (static_cast<std::int32_t>(vertex) * 93) - 41);
                    polygon->Vertices[vertex]->TexCoords[1] =
                        static_cast<std::int16_t>(
                            151 - static_cast<std::int32_t>(vertex) * 77);
                    if (scenario.ClipLeft && index == 1)
                        polygon->Vertices[vertex]->FinalPosition[0] -= 192;
                }
            }
        };

        for (std::uint32_t scenario_index = 0;
             scenario_index < std::size(translucent_scenarios);
             ++scenario_index)
        {
            build_frame(*translucent_oracle);
            build_frame(*translucent_candidate);
            configure_translucent_frame(
                *translucent_oracle,
                translucent_scenarios[scenario_index], scenario_index);
            configure_translucent_frame(
                *translucent_candidate,
                translucent_scenarios[scenario_index], scenario_index);
            render_and_compare(
                *translucent_oracle, *translucent_candidate,
                "cached translucent interior diverged from generic renderer");
        }
        const auto translucent_oracle_profile =
            translucent_oracle->GPU.GetRenderer()
                .GetExternalRendererStageProfile();
        const auto translucent_candidate_profile =
            translucent_candidate->GPU.GetRenderer()
                .GetExternalRendererStageProfile();
        if (translucent_oracle_profile.ThreeDCachedModulatePolygons != 0 ||
            translucent_candidate_profile.ThreeDCachedModulatePolygons == 0 ||
            translucent_candidate_profile.ThreeDModePolygons[1] == 0 ||
            translucent_candidate_profile.ThreeDTextureFormatPolygons[6] == 0)
            self_test_fail(
                "cached translucent framebuffer oracle missed target path");
        std::cout << "H3D_CACHED_TRANSLUCENT_ORACLE_PASS scenarios="
                  << std::size(translucent_scenarios)
                  << " cached_polygons="
                  << translucent_candidate_profile
                         .ThreeDCachedModulatePolygons << '\n';
        translucent_candidate.reset();
        translucent_oracle.reset();

        // A canceled raster is derived output only: the complete GX build and
        // renderer state must remain valid for the next admitted frame. The
        // delayed band worker makes the cancellation observation
        // deterministic, then a second render is compared byte-for-byte with
        // a clean melonDS oracle to prove recovery.
        auto cancel_queued = make_renderer_nds(true, true);
        build_frame(*cancel_queued);
        auto& cancel_renderer = cancel_queued->GPU.GetRenderer();
        cancel_renderer.Start3DRendering();
        if (!cancel_renderer.Request3DRenderingCancellation())
            self_test_fail("obsolete raster did not accept cancellation");
        cancel_renderer.Finish3DRendering();
        if (!cancel_renderer.Was3DRenderingCanceled())
            self_test_fail("obsolete raster ran to completion");
        auto cancel_profile =
            cancel_renderer.GetExternalRendererStageProfile();
        if (cancel_profile.ThreeDRasterCancelRequests != 1 ||
            cancel_profile.ThreeDRasterCanceledFrames != 1 ||
            cancel_profile.ThreeDRasterRecoveryFrames != 0)
            self_test_fail("obsolete-raster telemetry diverged");

        auto cancel_oracle = make_renderer_nds(false, false);
        build_frame(*cancel_oracle);
        build_frame(*cancel_queued);
        auto& cancel_oracle_renderer = cancel_oracle->GPU.GetRenderer();
        cancel_oracle_renderer.Start3DRendering();
        cancel_renderer.Start3DRendering();
        cancel_oracle_renderer.Finish3DRendering();
        cancel_renderer.Finish3DRendering();
        if (cancel_renderer.Was3DRenderingCanceled())
            self_test_fail("raster cancellation leaked into the next frame");
        cancel_profile = cancel_renderer.GetExternalRendererStageProfile();
        if (cancel_profile.ThreeDRasterRecoveryFrames != 1)
            self_test_fail("canceled raster did not force one recovery frame");
        for (std::uint32_t y = 0; y < PlaneHeight; ++y)
        {
            const auto* oracle_line =
                cancel_oracle_renderer.Get3DScanline(y);
            const auto* recovered_line = cancel_renderer.Get3DScanline(y);
            if (!oracle_line || !recovered_line ||
                std::memcmp(
                    oracle_line, recovered_line,
                    PlaneWidth * sizeof(std::uint32_t)) != 0)
                self_test_fail(
                    "post-cancellation raster diverged from oracle");
        }
        melonDS::u64 cancel_oracle_hashes[3] {};
        melonDS::u64 cancel_recovered_hashes[3] {};
        if (!cancel_oracle_renderer.Get3DNativeBufferHashes(
                cancel_oracle_hashes) ||
            !cancel_renderer.Get3DNativeBufferHashes(
                cancel_recovered_hashes) ||
            std::memcmp(
                cancel_oracle_hashes, cancel_recovered_hashes,
                sizeof(cancel_oracle_hashes)) != 0)
            self_test_fail(
                "post-cancellation native buffers diverged from oracle");
        std::cout << "H3D_OBSOLETE_RASTER_CANCEL_ORACLE_PASS requests="
                  << cancel_profile.ThreeDRasterCancelRequests
                  << " canceled="
                  << cancel_profile.ThreeDRasterCanceledFrames << '\n';

        // Shadow masks carry ordered scanline-local stencil state. Prove that
        // requesting the four-band scheduler retains the correctness gate and
        // renders the frame through the exact adaptive two-worker fallback.
        // This fixture intentionally marks polygons after geometry assembly so
        // it exercises the renderer decision directly and deterministically.
        auto shadow_oracle = make_renderer_nds(false, false);
        auto shadow_queued = make_renderer_nds(true, true);
        build_frame(*shadow_oracle);
        build_frame(*shadow_queued);
        for (auto* nds : {shadow_oracle.get(), shadow_queued.get()})
        {
            auto& gpu3d = nds->GPU.GPU3D;
            if (gpu3d.RenderNumPolygons <= 8)
                self_test_fail("shadow fallback fixture is too small");
            auto* base = gpu3d.RenderPolygonRAM[0];
            auto* mask = gpu3d.RenderPolygonRAM[1];
            auto* shadow = gpu3d.RenderPolygonRAM[2];
            base->Attr = (base->Attr & ~0x3f000030u) | 0x01000000u;
            base->IsShadowMask = false;
            base->IsShadow = false;
            mask->Attr &= ~0x3f000000u;
            mask->Attr = (mask->Attr & ~0x30u) | 0x30u;
            mask->IsShadowMask = true;
            mask->IsShadow = false;
            shadow->Attr = (shadow->Attr & ~0x3f000030u) |
                0x01000030u;
            shadow->IsShadowMask = false;
            shadow->IsShadow = true;
            for (std::uint32_t vertex = 0;
                 vertex < base->NumVertices; ++vertex)
                base->FinalZ[vertex] = 0x00100000;
            for (std::uint32_t vertex = 0;
                 vertex < mask->NumVertices; ++vertex)
                mask->FinalZ[vertex] = 0x00200000;
            for (std::uint32_t vertex = 0;
                 vertex < shadow->NumVertices; ++vertex)
                shadow->FinalZ[vertex] = 0x00100000;
        }

        auto& shadow_oracle_renderer = shadow_oracle->GPU.GetRenderer();
        auto& shadow_queued_renderer = shadow_queued->GPU.GetRenderer();
        shadow_oracle_renderer.Start3DRendering();
        shadow_queued_renderer.Start3DRendering();
        shadow_oracle_renderer.Finish3DRendering();
        shadow_queued_renderer.Finish3DRendering();
        for (std::uint32_t y = 0; y < PlaneHeight; ++y)
        {
            const auto* oracle_line = shadow_oracle_renderer.Get3DScanline(y);
            const auto* queued_line = shadow_queued_renderer.Get3DScanline(y);
            if (!oracle_line || !queued_line ||
                std::memcmp(
                    oracle_line, queued_line,
                    PlaneWidth * sizeof(std::uint32_t)) != 0)
                self_test_fail(
                    "shadow fallback color plane diverged from oracle");
        }
        melonDS::u64 shadow_oracle_hashes[3] {};
        melonDS::u64 shadow_queued_hashes[3] {};
        if (!shadow_oracle_renderer.Get3DNativeBufferHashes(
                shadow_oracle_hashes) ||
            !shadow_queued_renderer.Get3DNativeBufferHashes(
                shadow_queued_hashes) ||
            std::memcmp(
                shadow_oracle_hashes, shadow_queued_hashes,
                sizeof(shadow_oracle_hashes)) != 0)
            self_test_fail("shadow fallback native buffers diverged from oracle");
        if (std::memcmp(
                shadow_oracle_hashes, oracle_hashes,
                sizeof(shadow_oracle_hashes)) == 0)
            self_test_fail("shadow oracle fixture had no raster effect");
        const auto shadow_profile =
            shadow_queued_renderer.GetExternalRendererStageProfile();
        if (shadow_profile.ThreeDBandQueueFrames != 1 ||
            shadow_profile.ThreeDBandQueueShadowFallbackFrames != 0)
            self_test_fail("unsafe shadow ordering did not exercise raster queue");
        std::cout << "H3D_RASTER_SHADOW_BAND_ORACLE_PASS jobs="
                  << shadow_profile.ThreeDBandQueueJobs << '\n';

        for (bool dual : {false, true}) for (bool policy : {false, true}) {
            auto reference = make_renderer_nds(false, false);
            auto full = make_renderer_nds(false, false);
            if (!policy) setenv("NDS4MISTER_DISABLE_3D_SHADOWS", "1", 1);
            auto reduced = make_renderer_nds(dual, true);
            unsetenv("NDS4MISTER_DISABLE_3D_SHADOWS");
            reduced->GPU.GPU3D.SetShadowOmissionEnabled(policy);
            for (auto* nds : {reference.get(), reduced.get(), full.get()}) {
                build_frame(*nds);
                auto& g = nds->GPU.GPU3D;
                g.RenderNumPolygons = 3;
                g.RenderDispCnt = 1u << 3;
                for (unsigned i = 0; i < g.RenderNumPolygons; ++i) {
                    auto* p = g.RenderPolygonRAM[i];
                    const auto* source = shadow_oracle->GPU.GPU3D.RenderPolygonRAM[i];
                    p->Attr = source->Attr;
                    p->IsShadow = source->IsShadow;
                    p->IsShadowMask = source->IsShadowMask;
                    std::copy_n(source->FinalZ, p->NumVertices, p->FinalZ);
                    if (p->IsShadow) {
                        p->Attr = (p->Attr & ~0x3f1f0000u) | 0x02100000u;
                        p->Translucent = true;
                        for (unsigned v = 0; v < p->NumVertices; ++v) {
                            p->FinalZ[v] = 0x00080000;
                            std::fill_n(p->Vertices[v]->FinalColor, 3, 0);
                        }
                    }
                }
            }
            auto& ref = reference->GPU.GPU3D;
            unsigned kept = 0;
            for (unsigned i = 0; i < ref.RenderNumPolygons; ++i)
                if (!ref.RenderPolygonRAM[i]->IsShadow && !ref.RenderPolygonRAM[i]->IsShadowMask)
                    ref.RenderPolygonRAM[kept++] = ref.RenderPolygonRAM[i];
            ref.RenderNumPolygons = kept;
            const auto original_count = reduced->GPU.GPU3D.RenderNumPolygons;
            render_and_compare(*reference, *reduced,
                "shadow reduction diverged from filtered reference");
            render_and_compare(*reference, *reduced,
                "repeated shadow reduction diverged from filtered reference");
            melonDS::u64 hashes[3] {};
            reduced->GPU.GetRenderer().Get3DNativeBufferHashes(hashes);
            auto& full_renderer = full->GPU.GetRenderer();
            full_renderer.Start3DRendering(); full_renderer.Finish3DRendering();
            for (unsigned y = 0; y < PlaneHeight; ++y) full_renderer.Get3DScanline(y);
            melonDS::u64 full_hashes[3] {};
            full_renderer.Get3DNativeBufferHashes(full_hashes);
            if (hashes[0] == full_hashes[0])
                self_test_fail("shadow reduction fixture had no effect");
            auto& g = reduced->GPU.GPU3D;
            if (g.RenderNumPolygons != original_count ||
                !g.RenderPolygonRAM[1]->IsShadowMask || !g.RenderPolygonRAM[2]->IsShadow)
                self_test_fail("shadow reduction modified guest polygon list");
            if (policy) {
                g.SetShadowOmissionEnabled(false);
                render_and_compare(*full, *reduced,
                    "disabling shadow policy did not restore full rendering");
            }
        }
        for (unsigned i = 0; i < 4; ++i)
            restore_environment(quality_names[i], saved_quality[i]);
        std::cout << "H3D_GRAPHICS_QUALITY_SHADOW_ORACLE_PASS cases=4\n";

        // A mask-only ordering can carry PrevIsShadowMask and parity-stencil
        // contents across a band boundary. It must remain on the established
        // adaptive path rather than guessing at state owned by the peer.
        auto rejected_shadow_oracle = make_renderer_nds(false, false);
        auto rejected_shadow_queued = make_renderer_nds(true, true);
        build_frame(*rejected_shadow_oracle);
        build_frame(*rejected_shadow_queued);
        for (auto* nds : {
                 rejected_shadow_oracle.get(),
                 rejected_shadow_queued.get()})
        {
            auto& gpu3d = nds->GPU.GPU3D;
            for (std::uint32_t index = 0;
                 index < gpu3d.RenderNumPolygons; ++index)
            {
                auto* polygon = gpu3d.RenderPolygonRAM[index];
                polygon->Attr &= ~0x3f000000u;
                polygon->Attr = (polygon->Attr & ~0x30u) | 0x30u;
                polygon->IsShadowMask = true;
                polygon->IsShadow = false;
            }
        }
        auto& rejected_oracle_renderer =
            rejected_shadow_oracle->GPU.GetRenderer();
        auto& rejected_queued_renderer =
            rejected_shadow_queued->GPU.GetRenderer();
        rejected_oracle_renderer.Start3DRendering();
        rejected_queued_renderer.Start3DRendering();
        rejected_oracle_renderer.Finish3DRendering();
        rejected_queued_renderer.Finish3DRendering();
        melonDS::u64 rejected_oracle_hashes[3] {};
        melonDS::u64 rejected_queued_hashes[3] {};
        if (!rejected_oracle_renderer.Get3DNativeBufferHashes(
                rejected_oracle_hashes) ||
            !rejected_queued_renderer.Get3DNativeBufferHashes(
                rejected_queued_hashes) ||
            std::memcmp(
                rejected_oracle_hashes, rejected_queued_hashes,
                sizeof(rejected_oracle_hashes)) != 0)
            self_test_fail("rejected shadow frame diverged from oracle");
        const auto rejected_shadow_profile =
            rejected_queued_renderer.GetExternalRendererStageProfile();
        if (rejected_shadow_profile.ThreeDBandQueueFrames != 0 ||
            rejected_shadow_profile.ThreeDBandQueueShadowFallbackFrames != 1)
            self_test_fail("unsafe shadow ordering bypassed raster gate");
        std::cout << "H3D_RASTER_SHADOW_GATE_ORACLE_PASS fallbacks="
                  << rejected_shadow_profile
                         .ThreeDBandQueueShadowFallbackFrames << '\n';

        // X clipping skips the canonical prefix of an antialiased edge.
        // Coverage advances only after depth/alpha acceptance, so retaining
        // its initial value at the split changes visible pixels. Exercise a
        // wide, shallow edge through real GX commands and a full viewport.
        // A shadow mask selects X ownership when AA is off; AA must retain
        // the established Y split. Compare both physical pixel layers too.
        for (const bool antialias : {false, true})
        for (const bool edge_marking : {false, true})
        {
            auto x_oracle = make_renderer_nds(false, false);
            auto x_candidate = make_renderer_nds(true, true, true, true);
            for (auto* nds : {x_oracle.get(), x_candidate.get()})
            {
                push(*nds, 0x60, 0xbfff0000u); // full 256x192 viewport
                push(*nds, 0x10, 0); // projection matrix
                push(*nds, 0x15, 0); // identity
                push(*nds, 0x10, 1); // position matrix
                push(*nds, 0x15, 0); // identity
                // A closer quad rejects some of the later triangle's edge
                // prefix, preventing a width-only coverage adjustment.
                push(*nds, 0x20, 0x000003e0u);
                push(*nds, 0x29, 0x011f00c0u);
                push(*nds, 0x40, 1); // quads
                for (const auto& xy : {
                         std::array<int, 2>{-60, 30}, {-20, 30},
                         {-20, 10}, {-60, 10}})
                    push(*nds, 0x24, vertex10(xy[0], xy[1], -20));
                push(*nds, 0x41, 0);
                push(*nds, 0x20, 0x0000001fu);
                push(*nds, 0x29, 0x021f00c0u);
                push(*nds, 0x40, 0); // shallow triangle crossing X split
                push(*nds, 0x24, vertex10(-60, 20, 0));
                push(*nds, 0x24, vertex10(60, 18, 0));
                push(*nds, 0x24, vertex10(-60, 16, 0));
                push(*nds, 0x41, 0);
                push(*nds, 0x29, 0x001f00f0u); // ID-zero shadow mask
                push(*nds, 0x40, 1);
                for (const auto& xy : {
                         std::array<int, 2>{-60, 60}, {60, 60},
                         {60, -60}, {-60, -60}})
                    push(*nds, 0x24, vertex10(xy[0], xy[1], 30));
                push(*nds, 0x41, 0);
                push(*nds, 0x50, 0);
                nds->GPU.GPU3D.VBlank();
                auto& gpu3d = nds->GPU.GPU3D;
                gpu3d.RenderDispCnt = (1u << 3) |
                    (antialias ? (1u << 4) : 0u) |
                    (edge_marking ? (1u << 5) : 0u);
                gpu3d.RenderClearAttr1 = 0x071f7c00u;
                gpu3d.RenderClearAttr2 = 0x00007fffu;
                if (gpu3d.RenderNumPolygons != 3 ||
                    !gpu3d.RenderPolygonRAM[2]->IsShadowMask ||
                    gpu3d.RenderPolygonRAM[1]->YBottom -
                        gpu3d.RenderPolygonRAM[1]->YTop < 4)
                    self_test_fail("X-AA fixture geometry is degenerate");
            }
            render_and_compare(*x_oracle, *x_candidate,
                "X-AA clipping color/depth/attribute oracle diverged");
            const auto x_profile = x_candidate->GPU.GetRenderer()
                .GetExternalRendererStageProfile();
            if (x_profile.ThreeDBandQueueFrames != 0 ||
                x_profile.ThreeDXPartitionFrames != (antialias ? 0u : 1u))
                self_test_fail("X-AA clipping admission gate was not exercised");
            std::cout << "H3D_RASTER_X_AA_ORACLE_PASS aa=" << antialias
                      << " edge_marking=" << edge_marking
                      << " x_frames=" << x_profile.ThreeDXPartitionFrames
                      << '\n';
        }

        rejected_shadow_queued.reset();
        rejected_shadow_oracle.reset();

        sparse_candidate.reset();
        sparse_oracle.reset();
        shadow_queued.reset();
        shadow_oracle.reset();
        queued.reset();
        oracle.reset();
        restore_environment("NDS4MISTER_DUAL_CORE_3D", saved_dual);
        restore_environment(
            "NDS4MISTER_ADAPTIVE_RASTER_SPLIT", saved_adaptive);
        restore_environment("NDS4MISTER_RASTER_BAND_QUEUE", saved_bands);
        restore_environment(
            "NDS4MISTER_RASTER_X_PARTITION", saved_x_partition);
        restore_environment(
            "NDS4MISTER_RASTER_BAND_TEST_DELAY_WORKER", saved_band_delay);
        restore_environment(
            "NDS4MISTER_DISABLE_SPARSE_3D_CLEAR", saved_sparse_clear);
        restore_environment(
            "NDS4MISTER_DISABLE_SOFT_TEXTURE_CACHE", saved_texture_cache);
    }

    // Production's 3D-only split combines both asynchronous workers. A
    // terminal packet must advance VBlank and launch/collect the 3D renderer
    // on the replay worker; merely applying and acknowledging its records
    // would leave the FPGA with no return plane forever.
    {
        Fixture pipeline_fixture(Session + 23);
        for (std::uint32_t sequence = 1; sequence <= 3; ++sequence)
            pipeline_fixture.publish(
                sequence, 2000 + sequence,
                frame_packet::FlagFrameEnd, {});
        Hybrid3DService pipeline_service(
            pipeline_fixture.bytes.data(), pipeline_fixture.bytes.size(),
            {}, true, false, false, true);
        if (!pipeline_service.initialize())
            self_test_fail("asynchronous 3D pipeline fixture init failed");
        for (std::uint32_t sequence = 1; sequence <= 3; ++sequence) {
            if (pipeline_service.poll() != PollResult::Applied ||
                pipeline_fixture.header->consumer_sequence != sequence)
                self_test_fail(
                    "asynchronous 3D pipeline did not retire input");
        }
        for (unsigned attempt = 0;
             attempt < 2000 &&
                 (pipeline_service.replay_packets_applied() != 3 ||
                  pipeline_service.frames_published() == 0);
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (pipeline_service.replay_packets_applied() != 3 ||
            pipeline_service.frames_rendered() == 0 ||
            pipeline_service.frames_published() == 0 ||
            pipeline_fixture.header->frame_publish_sequence != 2)
            self_test_fail(
                "asynchronous 3D replay omitted frame rendering");
    }

    // Exercise two complete turns of the private 512-slot replay queue. This
    // reports real vector-capacity ownership behavior for the old moving
    // packet queue and the recycled-slot implementation using the same
    // validated frame-packet consumer and replay worker.
    {
        constexpr std::uint32_t PacketCount = 1024;
        Fixture arena_fixture(Session + 31);
        const std::vector<frame_packet::Record> arena_records {
            packet_record(
                frame_packet::RecordKind::Gpu2DRegister,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x04000018, 0x00000123)
        };
        Hybrid3DService arena_service(
            arena_fixture.bytes.data(), arena_fixture.bytes.size(),
            {}, false, false, false, true);
        if (!arena_service.initialize())
            self_test_fail("replay-slot arena fixture init failed");
        const auto arena_started = std::chrono::steady_clock::now();
        for (std::uint32_t sequence = 1;
             sequence <= PacketCount; ++sequence) {
            arena_fixture.publish(
                sequence, 1, frame_packet::FlagContinuation,
                arena_records);
            for (;;) {
                const auto result = arena_service.poll();
                if (result == PollResult::Applied) break;
                if (result == PollResult::Fault)
                    throw std::runtime_error(
                        "self-test: replay-slot arena fixture faulted at " +
                        std::to_string(sequence) + ": " +
                        arena_service.error());
                std::this_thread::sleep_for(
                    std::chrono::microseconds(50));
            }
        }
        for (unsigned attempt = 0;
             attempt < 10000 &&
                 arena_service.replay_packets_applied() != PacketCount;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (arena_service.replay_packets_applied() != PacketCount)
            self_test_fail("replay-slot arena did not drain");
        if (arena_service.replay_slot_capacity_growths() != 513 ||
            arena_service.replay_slot_reuses() != 511)
            self_test_fail(
                "replay-slot arena did not retain one allocation per slot");
        const auto arena_elapsed_ns = static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::nanoseconds>(
                std::chrono::steady_clock::now() - arena_started).count());
        std::cout << "H3D_PACKET_ARENA_BENCH packets=" << PacketCount
                  << " capacity_growths="
                  << arena_service.replay_slot_capacity_growths()
                  << " reused_packets="
                  << arena_service.replay_slot_reuses()
                  << " elapsed_ns=" << arena_elapsed_ns
                  << " ns_per_packet=" << arena_elapsed_ns / PacketCount
                  << "\n";
    }

    if (service.events_applied() !=
            continuation.size() + terminal.size() ||
        service.frames_published() != 1 || service.frames_rendered() != 1)
        self_test_fail("service counters are invalid");
    const auto normalized_fallback_step =
        (std::uint64_t {1} << 16) >> service.nds().ARM9ClockShift;
    if (service.nds().ARM7Timestamp != 4 * normalized_fallback_step ||
        (service.nds().ARM9Timestamp >> service.nds().ARM9ClockShift) !=
            service.nds().ARM7Timestamp)
        self_test_fail("Replay3D fallback timestamp cadence diverged");

    // A newer committed packet must not suppress rendering of the current
    // terminal. Producer lead is normal while packet copy/application runs;
    // only the plane fence may drop derived output.
    {
        Fixture backlog(Session + 18);
        backlog.publish(1, 20, frame_packet::FlagFrameEnd, {});
        backlog.publish(2, 21, frame_packet::FlagFrameEnd, {});
        backlog.publish(3, 22, frame_packet::FlagFrameEnd, {});
        Hybrid3DService backlog_service(
            backlog.bytes.data(), backlog.bytes.size());
        if (!backlog_service.initialize())
            self_test_fail("backlog fixture init failed");
        if (backlog_service.poll() != PollResult::Applied ||
            backlog.header->consumer_sequence != 1 ||
            backlog_service.frames_rendered() != 1 ||
            backlog_service.frames_published() != 1 ||
            backlog.header->frame.frame != 20)
            self_test_fail("producer lead incorrectly suppressed rendering");
        if (backlog_service.poll() != PollResult::Applied ||
            backlog.header->consumer_sequence != 2 ||
            backlog_service.frames_rendered() != 1 ||
            backlog_service.frames_published() != 1 ||
            backlog.header->frame.frame != 20)
            self_test_fail("busy plane fence did not remain the drop authority");
        backlog.header->frame_ack_sequence =
            backlog.header->frame_publish_sequence;
        if (backlog_service.poll() != PollResult::Applied ||
            backlog.header->consumer_sequence != 3 ||
            backlog_service.frames_rendered() != 2 ||
            backlog_service.frames_published() != 2 ||
            backlog.header->frame.frame != 22)
            self_test_fail("latest queued packet did not render after catch-up");
    }

    // VBlank is also a terminal packet boundary when a frame has no
    // SWAP_BUFFERS command. This keeps packet/frame ownership moving during
    // 2D-only and register-only intervals while melonDS retains its prior 3D
    // buffer for the newly published frame.
    {
        Fixture boundary_only(Session + 13);
        boundary_only.publish(
            1, 3, frame_packet::FlagFrameEnd, {});
        Hybrid3DService boundary_service(
            boundary_only.bytes.data(), boundary_only.bytes.size());
        if (!boundary_service.initialize() ||
            boundary_service.poll() != PollResult::Applied ||
            boundary_only.header->consumer_sequence != 1 ||
            boundary_only.header->frame.frame != 3 ||
            boundary_service.frames_published() != 1 ||
            boundary_service.nds().ARM7Timestamp !=
                ((std::uint64_t {1} << 16) >>
                 boundary_service.nds().ARM9ClockShift))
            self_test_fail("empty VBlank packet did not publish and retire");
    }

    {
        Fixture bad_nop(Session + 10);
        bad_nop.publish(
            1, 1, frame_packet::FlagContinuation,
            {packet_record(
                frame_packet::RecordKind::GxCommand, 0, 0, 0, 1)});
        Hybrid3DService rejecting_nop(
            bad_nop.bytes.data(), bad_nop.bytes.size());
        if (!rejecting_nop.initialize())
            self_test_fail("nonzero-NOP fixture init failed");
        if (rejecting_nop.poll() != PollResult::Fault ||
            bad_nop.header->consumer_sequence != 0 ||
            rejecting_nop.events_applied() != 0 ||
            (bad_nop.header->hps_fault_bits & FaultBadEvent) == 0)
            self_test_fail("normalized command zero accepted a parameter");
    }

    {
        Fixture continued_swap(Session + 11);
        continued_swap.publish(
            1, 1, frame_packet::FlagContinuation,
            {packet_record(
                frame_packet::RecordKind::GxCommand, 0x50, 0, 0, 0)});
        Hybrid3DService rejecting_continued_swap(
            continued_swap.bytes.data(), continued_swap.bytes.size());
        if (!rejecting_continued_swap.initialize())
            self_test_fail("continued-SWAP fixture init failed");
        if (rejecting_continued_swap.poll() != PollResult::Fault ||
            continued_swap.header->consumer_sequence != 0 ||
            rejecting_continued_swap.events_applied() != 0 ||
            (continued_swap.header->hps_fault_bits & FaultBadFrame) == 0)
            self_test_fail("continuation packet accepted SWAP_BUFFERS");
    }

    {
        Fixture followed_swap(Session + 12);
        followed_swap.publish(
            1, 1, frame_packet::FlagFrameEnd,
            {
                packet_record(
                    frame_packet::RecordKind::GxCommand, 0x50, 0, 0, 0),
                packet_record(
                    frame_packet::RecordKind::GxCommand, 0x10, 0, 0, 0),
            });
        Hybrid3DService rejecting_followed_swap(
            followed_swap.bytes.data(), followed_swap.bytes.size());
        if (!rejecting_followed_swap.initialize())
            self_test_fail("followed-SWAP fixture init failed");
        if (rejecting_followed_swap.poll() != PollResult::Fault ||
            followed_swap.header->consumer_sequence != 0 ||
            rejecting_followed_swap.events_applied() != 0 ||
            (followed_swap.header->hps_fault_bits & FaultBadFrame) == 0)
            self_test_fail("FRAME_END accepted a record after SWAP_BUFFERS");
    }

    // The production loop may immediately iterate after Applied because the
    // next poll begins with the full session/quiesce check. Prove a lifecycle
    // change between two busy iterations is rejected before another event can
    // be consumed or any batched consumer credit can be published.
    Fixture applied_session_fixture(Session + 3);
    applied_session_fixture.publish(
        1, 1, frame_packet::FlagContinuation,
        {packet_record(
            frame_packet::RecordKind::GxCommand, 0x10, 0, 0, 0)});
    Hybrid3DService applied_session_service(
        applied_session_fixture.bytes.data(),
        applied_session_fixture.bytes.size());
    if (!applied_session_service.initialize() ||
        applied_session_service.poll() != PollResult::Applied ||
        applied_session_fixture.header->consumer_sequence != 1)
        self_test_fail("applied-session fixture did not enter its busy path");
    applied_session_fixture.header->quiesce_request = Session + 4;
    if (applied_session_service.poll() != PollResult::Fault ||
        applied_session_fixture.header->consumer_sequence != 1)
        self_test_fail("next busy poll crossed a session boundary");

    // A busy event stream must not turn the liveness word into two ordered
    // Device-memory writes plus barriers for every event.  Session start is
    // published immediately; ordinary polls refresh only at the bounded
    // interval used by the production loop.
    Fixture heartbeat_fixture(Session + 2);
    Hybrid3DService heartbeat_service(
        heartbeat_fixture.bytes.data(), heartbeat_fixture.bytes.size());
    if (!heartbeat_service.initialize() ||
        heartbeat_fixture.header->hps_heartbeat != 1)
        self_test_fail("initial heartbeat was not published");
    for (std::uint32_t poll = 1;
         poll < Hybrid3DService::HeartbeatPollInterval; ++poll) {
        if (heartbeat_service.poll() != PollResult::Empty ||
            heartbeat_fixture.header->hps_heartbeat != 1)
            self_test_fail("heartbeat was not throttled between intervals");
    }
    if (heartbeat_service.poll() != PollResult::Empty ||
        heartbeat_fixture.header->hps_heartbeat != 2)
        self_test_fail("heartbeat interval did not refresh liveness");

    // Reproduce the board's frame-903 failure shape: one terminal packet with
    // 1,799 contiguous halfword VRAM writes and one prior plane outstanding.
    // Record progress refreshes liveness and the derived frame is dropped so
    // the authoritative packet can retire without waiting on display output.
    {
        Fixture busy_packet(Session + 14);
        std::vector<frame_packet::Record> writes(1799);
        for (std::size_t index = 0; index < writes.size(); ++index) {
            const bool upper_half = (index & 1u) != 0;
            writes[index] = packet_record(
                frame_packet::RecordKind::VramWrite,
                static_cast<std::uint8_t>(AccessWidth::Half),
                upper_half ? 0x0c : 0x03,
                0x0600c000u + static_cast<std::uint32_t>(index * 2),
                static_cast<std::uint32_t>(index) <<
                    (upper_half ? 16 : 0));
        }
        busy_packet.publish(
            1, 903, frame_packet::FlagFrameEnd, writes);
        busy_packet.header->frame_publish_sequence = 2;
        busy_packet.header->frame_ack_sequence = 0;
        Hybrid3DService busy_service(
            busy_packet.bytes.data(), busy_packet.bytes.size());
        if (!busy_service.initialize())
            self_test_fail("busy-packet fixture init failed");
        const auto busy_result = busy_service.poll();
        if (busy_result != PollResult::Applied)
            throw std::runtime_error(
                "self-test: busy packet did not retire: " +
                busy_service.error());
        if (busy_packet.header->consumer_sequence != 1 ||
            busy_packet.header->frame_publish_sequence != 2 ||
            busy_service.frames_published() != 0 ||
            busy_service.frames_rendered() != 0)
            self_test_fail("busy packet changed the outstanding plane");
        if (busy_service.events_applied() != writes.size())
            self_test_fail("busy packet did not apply every VRAM write");
        if (busy_packet.header->service_state !=
            static_cast<std::uint32_t>(ServiceState::Ready))
            self_test_fail("busy packet left Ready state");
        if (busy_packet.header->hps_heartbeat <= 1)
            self_test_fail("busy packet did not refresh heartbeat before ACK");
    }

    // Only one validated outstanding descriptor is a droppable busy state.
    // A larger or malformed gap remains fail-closed and cannot publish packet
    // credit across corrupted return-plane ownership.
    {
        Fixture bad_frame_gap(Session + 15);
        bad_frame_gap.publish(1, 904, frame_packet::FlagFrameEnd, {});
        bad_frame_gap.header->frame_publish_sequence = 4;
        bad_frame_gap.header->frame_ack_sequence = 0;
        Hybrid3DService bad_gap_service(
            bad_frame_gap.bytes.data(), bad_frame_gap.bytes.size());
        if (!bad_gap_service.initialize())
            self_test_fail("bad-frame-gap fixture init failed");
        if (bad_gap_service.poll() != PollResult::Fault ||
            bad_frame_gap.header->consumer_sequence != 0 ||
            bad_gap_service.frames_rendered() != 0 ||
            (bad_frame_gap.header->hps_fault_bits & FaultBadFrame) == 0)
            self_test_fail("invalid frame gap did not fail closed");
    }

    // Production no longer pays for the completed H3V1 diagnostic harness.
    // A stale/corrupt diagnostic mailbox must not block authoritative H3B1
    // records when no explicit trace was armed.
    {
        Fixture bad_verifier(Session + 16);
        bad_verifier.publish(
            1, 905, frame_packet::FlagFrameEnd,
            {packet_record(
                frame_packet::RecordKind::VramWrite,
                static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                0x06000000, 0x12345678)});
        bad_verifier.diagnostic(1)->crc32c ^= 1u;
        Hybrid3DService bad_verifier_service(
            bad_verifier.bytes.data(), bad_verifier.bytes.size());
        if (!bad_verifier_service.initialize())
            self_test_fail("bad-verifier fixture init failed");
        if (bad_verifier_service.poll() != PollResult::Applied ||
            bad_verifier.header->consumer_sequence != 1 ||
            bad_verifier_service.events_applied() != 1 ||
            bad_verifier.header->hps_fault_bits != 0)
            self_test_fail("inactive H3V1 diagnostic blocked production");
    }

    // The optional postmortem writes once, at destruction, after a fully
    // verified terminal packet. Its 64-byte H3T1 header and selected records
    // are exact little-endian bytes and include the CONT prefix in order.
    {
        std::array<char, 64> trace_pattern{};
        std::strcpy(trace_pattern.data(), "/tmp/h3d-trace-test.XXXXXX");
        const int placeholder = mkstemp(trace_pattern.data());
        if (placeholder < 0) self_test_fail("trace mkstemp failed");
        close(placeholder);
        unlink(trace_pattern.data());
        const std::string trace_path(trace_pattern.data());

        Fixture trace_fixture(Session + 17);
        const std::vector<frame_packet::Record> trace_cont {
            packet_record(
                frame_packet::RecordKind::VramMap,
                static_cast<std::uint8_t>(AccessWidth::Byte), 0x01,
                0x04000240, 0x80),
            packet_record(
                frame_packet::RecordKind::VramWrite,
                static_cast<std::uint8_t>(AccessWidth::Word), 0x0f,
                0x06000000, 0x89abcdef),
            packet_record(
                frame_packet::RecordKind::GxRegister,
                static_cast<std::uint8_t>(AccessWidth::Half), 0x03,
                0x04000060, 1),
        };
        const std::vector<frame_packet::Record> trace_terminal {
            packet_record(
                frame_packet::RecordKind::GxCommand, 0x2a, 0,
                0, 0x00112233),
            packet_record(
                frame_packet::RecordKind::GxCommand, 0x50, 0,
                0, 0),
        };
        trace_fixture.publish(
            1, 906, frame_packet::FlagContinuation, trace_cont);
        trace_fixture.publish(
            2, 906, frame_packet::FlagFrameEnd, trace_terminal);
        {
            Hybrid3DService trace_service(
                trace_fixture.bytes.data(), trace_fixture.bytes.size(),
                trace_path);
            if (!trace_service.initialize() ||
                trace_service.poll() != PollResult::Applied ||
                trace_service.poll() != PollResult::Applied ||
                trace_fixture.header->consumer_sequence != 2)
                self_test_fail("trace fixture did not complete");
        }

        std::vector<std::byte> dump;
        const int trace_fd = open(trace_path.c_str(), O_RDONLY | O_CLOEXEC);
        if (trace_fd < 0) self_test_fail("trace dump missing");
        struct stat trace_status {};
        if (fstat(trace_fd, &trace_status) != 0 ||
            trace_status.st_size < 0) {
            close(trace_fd);
            self_test_fail("trace dump stat failed");
        }
        dump.resize(static_cast<std::size_t>(trace_status.st_size));
        std::size_t loaded = 0;
        while (loaded < dump.size()) {
            const auto amount = read(
                trace_fd, dump.data() + loaded, dump.size() - loaded);
            if (amount <= 0) {
                close(trace_fd);
                self_test_fail("trace dump read failed");
            }
            loaded += static_cast<std::size_t>(amount);
        }
        close(trace_fd);
        unlink(trace_path.c_str());

        const auto load_le16 = [&dump](std::size_t offset) {
            return static_cast<std::uint16_t>(
                std::to_integer<std::uint8_t>(dump[offset]) |
                (std::uint16_t {
                     std::to_integer<std::uint8_t>(dump[offset + 1])}
                 << 8));
        };
        const auto load_le32 = [&dump](std::size_t offset) {
            std::uint32_t value = 0;
            for (unsigned byte = 0; byte < 4; ++byte)
                value |= std::uint32_t {
                             std::to_integer<std::uint8_t>(
                                 dump[offset + byte])}
                    << (byte * 8);
            return value;
        };
        std::vector<frame_packet::Record> expected_trace = trace_cont;
        expected_trace.insert(
            expected_trace.end(), trace_terminal.begin(),
            trace_terminal.end());
        if (dump.size() != 64 +
                expected_trace.size() * frame_packet::RecordBytes ||
            load_le32(0) != 0x31543348u || load_le16(4) != 1 ||
            load_le16(6) != 64 || load_le32(8) != Session + 17 ||
            load_le32(12) != 2 || load_le32(16) != 906 ||
            load_le32(20) != expected_trace.size() ||
            load_le32(24) != trace_fixture.diagnostic(2)->crc32c ||
            load_le32(28) !=
                expected_trace.size() * frame_packet::RecordBytes ||
            load_le32(32) != frame_packet::RecordBytes)
            self_test_fail("trace dump header is invalid");
        for (std::size_t offset = 36; offset < 64; ++offset) {
            if (dump[offset] != std::byte {0})
                self_test_fail("trace dump reserved word is nonzero");
        }
        for (std::size_t index = 0; index < expected_trace.size(); ++index) {
            const auto offset = 64 + index * frame_packet::RecordBytes;
            if (load_le32(offset) != expected_trace[index].metadata ||
                load_le32(offset + 4) !=
                    expected_trace[index].address_or_aux ||
                load_le32(offset + 8) !=
                    static_cast<std::uint32_t>(expected_trace[index].data) ||
                load_le32(offset + 12) !=
                    static_cast<std::uint32_t>(
                        expected_trace[index].data >> 32))
                self_test_fail("trace dump record order changed");
        }
    }

    // Production uses both ARM workers: terminal input starts melonDS's
    // rasterizer, an input-idle poll collects that render into local memory,
    // and the publication worker alone packs and publishes the plane.
    {
        Fixture asynchronous_fixture(Session + 20);
        asynchronous_fixture.publish(
            1, 1001, frame_packet::FlagFrameEnd, {});
        asynchronous_fixture.publish(
            2, 1002, frame_packet::FlagContinuation, {});
        Hybrid3DService asynchronous_service(
            asynchronous_fixture.bytes.data(),
            asynchronous_fixture.bytes.size(), {}, true);
        if (!asynchronous_service.initialize() ||
            asynchronous_service.poll() != PollResult::Applied ||
            asynchronous_fixture.header->consumer_sequence != 1)
            self_test_fail("asynchronous publication did not retire input");
        if (asynchronous_service.poll() != PollResult::Applied ||
            asynchronous_fixture.header->consumer_sequence != 2)
            self_test_fail("packet input did not overlap ARM rendering");
        if (asynchronous_service.poll() != PollResult::Applied)
            self_test_fail("asynchronous ARM render did not complete");
        for (unsigned attempt = 0;
             attempt < 250 && asynchronous_service.frames_published() == 0;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (asynchronous_service.frames_published() != 1 ||
            asynchronous_fixture.header->frame_publish_sequence != 2 ||
            asynchronous_fixture.header->frame.sequence != 2 ||
            asynchronous_fixture.header->frame.frame != 1001)
            self_test_fail("asynchronous publication worker did not publish");

        // Once that descriptor is acknowledged, a melonDS-identical frame
        // still needs a fresh architectural frame number for the FPGA line
        // reader, but it must not recopy or rescan the unchanged plane.
        asynchronous_fixture.header->frame_ack_sequence = 2;
        asynchronous_fixture.publish(
            3, 1002, frame_packet::FlagFrameEnd, {});
        if (asynchronous_service.poll() != PollResult::Applied ||
            asynchronous_fixture.header->consumer_sequence != 3 ||
            asynchronous_service.poll() != PollResult::Applied)
            self_test_fail("identical asynchronous frame did not complete");
        for (unsigned attempt = 0;
             attempt < 250 && asynchronous_service.frames_published() != 2;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (asynchronous_service.frames_published() != 2 ||
            asynchronous_service.identical_plane_republications() != 1 ||
            asynchronous_fixture.header->frame_publish_sequence != 4 ||
            asynchronous_fixture.header->frame.sequence != 4 ||
            asynchronous_fixture.header->frame.frame != 1002 ||
            asynchronous_fixture.header->frame.bank != 0)
            self_test_fail("identical plane was not republished in place");
    }

    // Asynchronous production has a private cached ARM output FIFO. A shared
    // plane awaiting FPGA adoption must not suppress the next raster job: the
    // publication worker waits for ACK, then commits from private memory.
    {
        Fixture pipelined_busy_plane(Session + 22);
        pipelined_busy_plane.publish(
            1, 1003, frame_packet::FlagFrameEnd, {});
        pipelined_busy_plane.header->frame_publish_sequence = 2;
        pipelined_busy_plane.header->frame_ack_sequence = 0;
        Hybrid3DService pipelined_service(
            pipelined_busy_plane.bytes.data(),
            pipelined_busy_plane.bytes.size(), {}, true);
        if (!pipelined_service.initialize() ||
            pipelined_service.poll() != PollResult::Applied ||
            pipelined_busy_plane.header->consumer_sequence != 1)
            self_test_fail("pipelined busy-plane input did not retire");
        if (pipelined_service.poll() != PollResult::Applied ||
            pipelined_service.frames_rendered() != 1 ||
            pipelined_service.frames_published() != 0 ||
            pipelined_busy_plane.header->frame_publish_sequence != 2)
            self_test_fail("pipelined busy-plane render did not stay private");
        pipelined_busy_plane.header->frame_ack_sequence = 2;
        for (unsigned attempt = 0;
             attempt < 250 && pipelined_service.frames_published() == 0;
             ++attempt)
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        if (pipelined_service.frames_published() != 1 ||
            pipelined_busy_plane.header->frame_publish_sequence != 4 ||
            pipelined_busy_plane.header->frame.sequence != 4 ||
            pipelined_busy_plane.header->frame.frame != 1003)
            self_test_fail("pipelined busy-plane render did not publish after ACK");
    }

    // A temporarily busy FPGA plane must remain immutable while its newest
    // private successor stays replaceable until acknowledgement.
    {
        Fixture publication_burst(Session + 23);
        publication_burst.header->frame_publish_sequence = 2;
        publication_burst.header->frame_ack_sequence = 0;
        Hybrid3DService burst_service(
            publication_burst.bytes.data(), publication_burst.bytes.size(),
            {}, true);
        if (!burst_service.initialize())
            self_test_fail("publication-burst service did not initialize");
        constexpr std::uint32_t BurstFrames = 10;
        for (std::uint32_t sequence = 1; sequence <= BurstFrames;
             ++sequence) {
            publication_burst.publish(
                sequence, 1100 + sequence,
                frame_packet::FlagFrameEnd, {});
            if (burst_service.poll() != PollResult::Applied ||
                publication_burst.header->consumer_sequence != sequence)
                self_test_fail("publication burst did not retire input");
            if (sequence == 1)
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        // Rendering is asynchronous in this fixture. Native Cortex-A9 can
        // retire the ten input packets before the final render worker has
        // handed its private buffer back, while QEMU commonly finishes it
        // during the loop above. Wait for that documented local handoff
        // instead of making host scheduling part of the queue invariant.
        for (unsigned attempt = 0;
             attempt < 1000 &&
                 burst_service.frames_rendered() != BurstFrames;
             ++attempt) {
            if (burst_service.poll() == PollResult::Fault)
                self_test_fail("publication burst render worker faulted");
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        const auto burst_replacements =
            burst_service.publication_queue_replacements();
        const auto expected_replacements = BurstFrames -
            Hybrid3DService::PendingPublicationLimit;
        if (burst_service.frames_rendered() != BurstFrames ||
            burst_service.frames_published() != 0 ||
            burst_replacements != expected_replacements ||
            burst_service.publication_queue_high_water() !=
                Hybrid3DService::PendingPublicationLimit) {
            std::cerr << "H3D_PUBLICATION_BURST_DIAG rendered="
                      << burst_service.frames_rendered()
                      << " published=" << burst_service.frames_published()
                      << " replacements="
                      << burst_service.publication_queue_replacements()
                      << " high_water="
                      << burst_service.publication_queue_high_water() << '\n';
            self_test_fail("publication burst did not bound smoothing queue");
        }

        // Regardless of worker scheduling, only the newest private frame
        // remains when the held FPGA ownership fence opens.
        const auto retained_publications = BurstFrames - burst_replacements;
        for (unsigned attempt = 0;
             attempt < 1000 &&
                 burst_service.frames_published() != retained_publications;
             ++attempt) {
            publication_burst.header->frame_ack_sequence =
                publication_burst.header->frame_publish_sequence;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        if (burst_service.frames_published() != retained_publications ||
            burst_service.publication_queue_replacements() !=
                burst_replacements ||
            publication_burst.header->frame.frame != 1100 + BurstFrames)
            self_test_fail("publication burst did not publish shallow FIFO");
    }

    // Production profiling is postmortem-only: it writes one bounded record
    // after all workers have joined. Prove the file is atomically materialized
    // and carries the queue/timing schema without enabling it in normal tests.
    {
        unlink(PipelineProfilePath);
        Fixture profile_fixture(Session + 21);
        {
            Hybrid3DService profile_service(
                profile_fixture.bytes.data(), profile_fixture.bytes.size(),
                {}, false, false, false, false, true);
            if (!profile_service.initialize())
                self_test_fail("pipeline-profile fixture init failed");
            profile_fixture.publish(1, 1, frame_packet::FlagContinuation,
                {{10, 1, 0}});
            if (profile_service.poll() != PollResult::Applied)
                self_test_fail("profiled readback was not applied");
        }
        const int profile_fd =
            open(PipelineProfilePath, O_RDONLY | O_CLOEXEC);
        if (profile_fd < 0)
            self_test_fail("pipeline profile was not materialized");
        std::array<char, 16384> profile_bytes{};
        const auto profile_size =
            read(profile_fd, profile_bytes.data(), profile_bytes.size());
        close(profile_fd);
        unlink(PipelineProfilePath);
        if (profile_size <= 0)
            self_test_fail("pipeline profile was empty");
        const std::string profile(
            profile_bytes.data(), static_cast<std::size_t>(profile_size));
        if (profile.find("H3D_PIPELINE_PROFILE_V1") != 0 ||
            profile.find("queue_capacity=512") == std::string::npos ||
            profile.find("queue_high_water=0") == std::string::npos ||
            profile.find("input_packets=0") == std::string::npos ||
            profile.find("replay_packets=0") == std::string::npos ||
            profile.find("publications=0") == std::string::npos ||
            profile.find("readback_replies=1") == std::string::npos ||
            profile.find("readback_queue_samples=0") == std::string::npos ||
            profile.find("power_control9=0") == std::string::npos ||
            profile.find("gpu2d_b_enabled=0") == std::string::npos ||
            profile.find("gpu2d_b_dispcnt=0") == std::string::npos ||
            profile.find("gpu2d_b_dispcnt_writes=0") == std::string::npos ||
            profile.find("gpu2d_b_dispcnt_high_writes=0") ==
                std::string::npos)
            self_test_fail("pipeline profile schema is incomplete");
    }

    // A process restart must never resume the existing event fence with a
    // fresh melonDS instance. It requests a new session, then becomes
    // read-only until the FPGA publishes H3DQ. Quiesce ack is the final old-
    // generation write.
    if (inspect_shared_phase(*fixture.header) !=
            SharedPhase::RestartRequired ||
        !request_fresh_session(*fixture.header) ||
        fixture.header->service_state !=
            static_cast<std::uint32_t>(ServiceState::RestartRequested))
        self_test_fail("same-session restart was not rejected");
    fixture.header->magic = QuiesceMagic;
    fixture.header->quiesce_request = Session + 1;
    if (inspect_shared_phase(*fixture.header) != SharedPhase::Quiesce ||
        !acknowledge_quiesce(*fixture.header) ||
        fixture.header->quiesce_ack != Session + 1)
        self_test_fail("quiesce handshake failed");

    Fixture bad(Session + 1);
    auto unknown = packet_record(
        frame_packet::RecordKind::GxCommand, 0x10, 0, 0, 0);
    unknown.metadata = (unknown.metadata & ~0xffu) | 0xffu;
    bad.publish(1, 1, frame_packet::FlagFrameEnd, {unknown});
    Hybrid3DService rejecting(bad.bytes.data(), bad.bytes.size());
    if (!rejecting.initialize()) self_test_fail("fault fixture init failed");
    if (rejecting.poll() != PollResult::Fault ||
        bad.header->service_state !=
            static_cast<std::uint32_t>(ServiceState::Fault) ||
        (bad.header->hps_fault_bits & FaultBadEvent) == 0)
        self_test_fail("unknown packet record did not fail closed");

    std::cout << "H3D_SERVICE_SELF_TEST_PASS\n";
}

void usage()
{
    std::cerr <<
        "usage: nds_hybrid_3d_service [--memory FILE] [--max-events N]\n"
        "       nds_hybrid_3d_service --build-capabilities\n"
        "       nds_hybrid_3d_service --replay-gx-trace TRACE NEW_CSV\n"
        "       nds_hybrid_3d_service --self-test\n"
        "       nds_hybrid_3d_service --self-test-matched-display\n"
        "       nds_hybrid_3d_service --self-test-matched-catchup\n"
        "       nds_hybrid_3d_service --self-test-matched-full-rate\n"
        "       nds_hybrid_3d_service --self-test-matched-reuse-history\n"
        "       nds_hybrid_3d_service --self-test-scanline-lifetime\n"
        "       nds_hybrid_3d_service --self-test-latest-plane-ack\n";
}

} // namespace

int main(int argc, char** argv)
try {
    if (argc == 2 && std::string_view(argv[1]) == "--prepare-phantom")
        return phantom_geo::prepare();
    if (argc == 4 && std::string_view(argv[1]) == "--replay-gx-trace")
        return run_gx_trace_replay(argv[2], argv[3]);
    // Packaging and launch validation must inspect the executable itself;
    // a movie-enabled manifest cannot make an omitted decoder available.
    if (argc == 2 && std::string_view(argv[1]) == "--build-capabilities") {
        unsigned packed = 0, video = 0, vx = 0;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
        packed = 1;
#endif
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_VIDEO_DECODE
        video = 1;
#endif
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_VX_DECODE
        vx = 1;
#endif
        std::cout << "{\"fmv_packed_color\":" << packed
                  << ",\"fmv_video_decode\":" << video
                  << ",\"fmv_vx_decode\":" << vx << "}\n";
        return 0;
    }
    std::string memory_path = "/dev/mem";
    std::uint64_t max_events = 0;
    bool self_test = false;
    bool scanline_lifetime_test = false;
    bool latest_plane_ack_test = false;
    bool matched_display_test = false;
    bool matched_catchup_test = false;
    bool matched_full_rate_test = false;
    bool matched_reuse_history_test = false;

    for (int index = 1; index < argc; ++index) {
        const std::string_view argument(argv[index]);
        if (argument == "--self-test") {
            self_test = true;
        } else if (argument == "--self-test-scanline-lifetime") {
            scanline_lifetime_test = true;
        } else if (argument == "--self-test-matched-display") {
            matched_display_test = true;
        } else if (argument == "--self-test-matched-catchup") {
            matched_catchup_test = true;
        } else if (argument == "--self-test-matched-full-rate") {
            matched_full_rate_test = true;
        } else if (argument == "--self-test-matched-reuse-history") {
            matched_reuse_history_test = true;
        } else if (argument == "--self-test-latest-plane-ack") {
            latest_plane_ack_test = true;
        } else if (argument == "--memory" && index + 1 < argc) {
            memory_path = argv[++index];
        } else if (argument == "--max-events" && index + 1 < argc) {
            max_events = parse_count(argv[++index], "event limit");
        } else {
            usage();
            return 2;
        }
    }

    if (self_test) {
        nds4mister::replay::BoundedIdlePoll burst;
        const auto start = std::chrono::steady_clock::time_point {};
        for (unsigned n = 0; n < 4; ++n)
            if (!burst.retry(start)) self_test_fail("bounded idle poll rejected initial retries");
        for (unsigned n = 0; n < 100; ++n)
            if (burst.retry(start)) self_test_fail("bounded idle poll exceeded retry cap");
        burst.reset();
        if (burst.active() || !burst.retry(start) ||
            burst.retry(start + std::chrono::microseconds(50)))
            self_test_fail("bounded idle poll deadline or lifecycle reset");
        burst.reset();
        if (!burst.retry(start + std::chrono::seconds(1)))
            self_test_fail("bounded idle poll failed to rearm after sleep");
        std::cout << "H3D_BOUNDED_IDLE_POLL_PASS retries=4 budget_us=50 reset=1\n";
    }

    if (self_test || scanline_lifetime_test || latest_plane_ack_test || matched_display_test || matched_catchup_test || matched_full_rate_test || matched_reuse_history_test) {
        if (argc != 2) {
            usage();
            return 2;
        }
        if (matched_full_rate_test) {
            run_matched_display_test(true);
            run_matched_display_test(true, true);
            run_matched_display_test(true, false, true);
            run_matched_display_test(true, true, true);
            run_matched_catchup_test(true);
            run_matched_display_test(true, false, false, true);
            run_matched_display_test(true, true, false, true);
            run_matched_display_test(false, false, false, true);
            run_matched_display_test(true, false, true, true);
            run_matched_reuse_texture_test();
            run_texture_remap_coherence_test();
            run_matched_reuse_history_test();
        } else if (matched_reuse_history_test) run_matched_reuse_history_test();
        else if (matched_catchup_test) run_matched_catchup_test();
        else if (matched_display_test) run_matched_display_test();
        else if (latest_plane_ack_test) run_latest_plane_ack_test();
        else if (scanline_lifetime_test) run_scanline_lifetime_test();
        else {
            // These tests own large framebuffer fixtures. Run them before
            // entering the legacy self-test's large stack frame so the ARM
            // test harness stays inside its ordinary 8 MiB stack limit.
            run_matched_display_test();
            run_matched_display_test(false, true);
            run_matched_catchup_test();
            run_matched_display_test(true);
            run_matched_display_test(true, true);
            run_matched_catchup_test(true);
            run_matched_reuse_history_test();
            run_latest_plane_ack_test();
            run_scanline_lifetime_test();
            run_self_test();
        }
        return 0;
    }

    if (!nds4mister::crash::install_arm_crash_handler())
        throw std::runtime_error("could not install ARM crash handlers");
    const bool disable_wc = nds4mister::h3d::memory::disable_write_combining(
        std::getenv("NDS4MISTER_H3D_DISABLE_WC"));
    // Acquire ownership before mapping: even a rejected second process must
    // not temporarily alias the live publisher with different ARM attributes.
    SingletonLock singleton;
    nds4mister::h3d::memory::Mapping mapping(memory_path, disable_wc);
    // P039: explicitly requested, read-only packet pages only. Default off.
    // The mapping replaces our owned Device pages; no second attribute alias.
    if (nds4mister::h3d::memory::enable_packet_nc(
            std::getenv("NDS4MISTER_PACKET_NC"))) {
        mapping.enable_uncached_packets();
        std::cout << "H3D: read-only Normal-NC packet slots enabled; "
                     "Device control and ordered ownership retained" << std::endl;
    }
    if (!mapping.mode_message().empty())
        std::cout << mapping.mode_message() << std::endl;
    auto& header = *static_cast<Header*>(mapping.data());
    CrashHeaderRegistration crash_header(header);
    nds4mister::crash::FpgaRuntimeTelemetry runtime_telemetry;
    const char* timeline_requested = std::getenv("NDS4MISTER_STANDALONE_CAUSAL_TRACE");
    if (timeline_requested && std::strcmp(timeline_requested, "1") == 0)
        runtime_telemetry.timeline = std::make_unique<nds4mister::crash::CausalTimeline>();
    auto crash_monitor = std::make_unique<nds4mister::crash::FpgaCrashMonitor>(
        &header, memory_path == "/dev/mem", &runtime_telemetry);
    std::unique_ptr<Hybrid3DService> service;
    std::uint64_t total_events = 0;
    std::uint64_t total_frames = 0;
    const char* fast_poll_requested = std::getenv("NDS4MISTER_GX_QUERY_FAST_POLL");
    const bool fast_query_poll = fast_poll_requested &&
        std::strcmp(fast_poll_requested, "1") == 0;
    const char* slack_requested = std::getenv("NDS4MISTER_STANDALONE_LOW_TIMER_SLACK");
    const bool low_timer_slack = memory_path == "/dev/mem" && fast_query_poll &&
        slack_requested && std::strcmp(slack_requested, "1") == 0;
    nds4mister::replay::TimerSlackBackend timer_backend;
    // Declared after service: exceptions restore intake before its workers are
    // torn down. New-session workers are always created with original slack.
    nds4mister::replay::ScopedTimerSlack intake_timer_slack(timer_backend);

    std::signal(SIGINT, request_stop);
    std::signal(SIGTERM, request_stop);
    const char* burst_requested = std::getenv("NDS4MISTER_STANDALONE_QUERY_BURST");
    const bool query_burst = memory_path == "/dev/mem" && fast_query_poll &&
        burst_requested && std::strcmp(burst_requested, "1") == 0;
    const char* short_idle_requested =
        std::getenv("NDS4MISTER_STANDALONE_QUERY_SHORT_IDLE");
    const bool query_short_idle = memory_path == "/dev/mem" && fast_query_poll &&
        short_idle_requested && std::strcmp(short_idle_requested, "1") == 0;
    nds4mister::replay::BoundedIdlePoll idle_burst;
    using Pacing = nds4mister::crash::PacingMetric;
    const auto pacing_enabled = [&] {
        return runtime_telemetry.pacing[static_cast<std::size_t>(Pacing::Enabled)]
            .load(std::memory_order_relaxed) != 0;
    };
    const auto pacing_add = [&](Pacing metric, std::uint64_t value) {
        runtime_telemetry.pacing[static_cast<std::size_t>(metric)]
            .fetch_add(value, std::memory_order_relaxed);
    };
    while (!stop_requested && (!max_events || total_events < max_events)) {
        if (service) {
            const auto before_events = service->events_applied();
            const auto before_frames = service->frames_published();
            const auto result = service->poll();
            total_events += service->events_applied() - before_events;
            total_frames += service->frames_published() - before_frames;
            if (result == PollResult::Fault) {
                std::cerr << "H3D_SERVICE_FAULT " << service->error() << '\n';
                intake_timer_slack.restore();
                service.reset();
            } else if (result == PollResult::Applied) {
                // Workers already exist. Only intake changes; future renderer
                // workers created by replay retain that thread's normal slack.
                if (low_timer_slack && service->fast_matrix_replies_active())
                    intake_timer_slack.activate();
                if (idle_burst.active() && pacing_enabled())
                    pacing_add(Pacing::IntakeBurstHits, 1);
                idle_burst.reset();
                // poll() already performed the complete session/quiesce gate,
                // and the next busy iteration starts with the same gate. Avoid
                // repeating seven Device-memory barriers between two events.
                continue;
            } else if (!service->session_current()) {
                // Empty and frame-ack waits sleep below, so retain the explicit
                // post-poll lifecycle check before becoming idle.
                intake_timer_slack.restore();
                service.reset();
            }
            if (service) {
                if (fast_query_poll && result == PollResult::Empty &&
                    service->fast_matrix_replies_active() && service->retry_matrix_burst())
                    continue;
                if ((query_burst || service->uses_short_query_poll()) && result == PollResult::Empty &&
                    service->fast_matrix_replies_active() &&
                    idle_burst.retry(std::chrono::steady_clock::now())) {
                    if (pacing_enabled()) pacing_add(Pacing::IntakeBurstRetries, 1);
                    continue; // Next iteration repeats the normal lifecycle gate.
                }
                idle_burst.reset();
                const bool trace_sleep = pacing_enabled();
                const auto sleep_started = trace_sleep ? std::chrono::steady_clock::now() :
                    std::chrono::steady_clock::time_point {};
                // Separate opt-in experiment: only shorten idle intake waits
                // after this session has actually used the fast matrix path.
                // Renderer/publication waits and no-read games stay unchanged.
                std::this_thread::sleep_for(fast_query_poll &&
                    service->fast_matrix_replies_active() ?
                    // A bounded sleep still yields the shared CPU to raster
                    // work. Only an empty intake may use the private shorter
                    // interval; publication/ack waits retain their old delay.
                    std::chrono::microseconds(query_short_idle &&
                        result == PollResult::Empty ? (service->uses_short_query_poll() ? 10 : 25) : 100) : HpsQueuePollInterval);
                if (trace_sleep) {
                    const auto us = static_cast<std::uint64_t>(
                        std::chrono::duration_cast<std::chrono::microseconds>(
                            std::chrono::steady_clock::now() - sleep_started).count());
                    pacing_add(Pacing::IntakeSleeps, 1);
                    pacing_add(Pacing::IntakeSleepUs, us);
                    auto& maximum = runtime_telemetry.pacing[
                        static_cast<std::size_t>(Pacing::IntakeSleepMaxUs)];
                    if (us > maximum.load(std::memory_order_relaxed))
                        maximum.store(us, std::memory_order_relaxed); // Sole writer.
                }
                continue;
            }
        }

        intake_timer_slack.restore();
        idle_burst.reset(); // Never carry a retry deadline across sessions.
        const auto phase = inspect_shared_phase(header);
        if (phase == SharedPhase::Quiesce) {
            // Renderer destruction above is the quiesce point.  Never touch
            // any other HPS-owned word after this acknowledgement.
            acknowledge_quiesce(header);
        } else if (phase == SharedPhase::FreshSession) {
            const char* trace_requested =
                std::getenv("NDS4MISTER_H3D_TEXTURE_TRACE");
            const char* diagnostics_requested =
                std::getenv("NDS4MISTER_H3D_DIAGNOSTICS");
            const char* direct_publication_requested =
                std::getenv("NDS4MISTER_DIRECT_PLANE_PUBLICATION");
            const bool diagnostics =
                memory_path == "/dev/mem" && diagnostics_requested &&
                std::strcmp(diagnostics_requested, "0") != 0;
            // Private profiling keeps the normal pixel path and uses only
            // existing stage counters. Do not enable framebuffer statistics,
            // row/palette traces, or source-register file writes with it.
            const char* timing_profile_requested =
                std::getenv("NDS4MISTER_TIMING_PROFILE");
            const bool timing_profile_only = memory_path == "/dev/mem" &&
                timing_profile_requested &&
                std::strcmp(timing_profile_requested, "1") == 0;
            const char* matched_requested =
                std::getenv("NDS4MISTER_MATCHED_DISPLAY_TEST");
            const bool matched_display = memory_path == "/dev/mem" &&
                matched_requested && std::strcmp(matched_requested, "1") == 0;
            const char* fpga3d_requested=std::getenv("NDS4MISTER_FPGA3D");
            const char* fpga_profile=std::getenv("NDS4MISTER_FPGA3D_PROFILE");
            fpga3d::profileEnabled=fpga_profile && std::strcmp(fpga_profile,"1")==0;
            const char* fpga_residency=std::getenv("NDS4MISTER_FPGA3D_TEXTURE_RESIDENCY");
            fpga3d::textureResidencyEnabled=fpga_residency && std::strcmp(fpga_residency,"1")==0;
            const char* fpga_prepared=std::getenv("NDS4MISTER_FPGA3D_PREPARED_TEXTURES");
            fpga3d::preparedTexturesEnabled=fpga_prepared && std::strcmp(fpga_prepared,"1")==0;
            const char* fpga_fast_commands=std::getenv("NDS4MISTER_FPGA3D_FAST_COMMANDS");
            fpga3d::fastCommandsEnabled=fpga_fast_commands && std::strcmp(fpga_fast_commands,"1")==0;
            const char* fpga_segmented=std::getenv("NDS4MISTER_FPGA3D_SEGMENTED");
            fpga3d::segmentedCommandsEnabled=fpga_segmented && std::strcmp(fpga_segmented,"1")==0;
            const char* fpga_hash=std::getenv("NDS4MISTER_FPGA3D_HASH_TEXTURES");
            fpga3d::hashedTexturesEnabled=fpga_hash && std::strcmp(fpga_hash,"1")==0;
            const char* fpga_packed=std::getenv("NDS4MISTER_FPGA3D_PACKED_TEXTURES");
            fpga3d::packedTexturesEnabled=fpga_packed && std::strcmp(fpga_packed,"1")==0;
            const char* fpga_compact=std::getenv("NDS4MISTER_FPGA3D_COMPACT");
            fpga3d::compactEnabled=false;
            fpga3d::adaptiveAdmission=true;
            const char* unrestricted_fpga=std::getenv("NDS4MISTER_FPGA3D_ALL_SUPPORTED");
            fpga3d::textureTrafficGuard=!(unrestricted_fpga && std::strcmp(unrestricted_fpga,"1")==0);
            fpga3d::bind(mapping.data(),mapping.publication_data(),
                matched_display && fpga3d_requested && std::strcmp(fpga3d_requested,"1")==0,
                mapping.write_combined());
            const char* full_rate_requested =
                std::getenv("NDS4MISTER_MATCHED_DISPLAY_FULL_RATE");
            bool matched_full_rate = matched_display && full_rate_requested &&
                std::strcmp(full_rate_requested, "1") == 0;
            const char* prefix_requested = std::getenv("NDS4MISTER_GX_MATRIX_PREFIX");
            const bool automatic_query_profile = prefix_requested &&
                std::strcmp(prefix_requested, "auto") == 0;
            const char* frame_skip_requested = std::getenv("NDS4MISTER_STANDALONE_FRAME_SKIP");
            const bool recovery_requested = frame_skip_requested &&
                std::strcmp(frame_skip_requested, "nsmb-recovery") == 0;
            const bool half_rate_requested = frame_skip_requested &&
                std::strcmp(frame_skip_requested, "nsmb-half") == 0;
            bool nsmb_recovery = false;
            bool integral_texture_spans = false;
            bool sprite_raster_spans = false;
            bool sprite_spans_without_aa = false;
            bool raster_only_sprite_spans = false;
            bool raster_only_integral_texture_spans = false;
            bool regional_vram_replay = false;
            bool lighting_result_reuse = false;
            bool paired_texcoords = false;
#if NDS4MISTER_LOGIC_MARKERS
            bool logic_marker_identity = false;
#endif
            bool solid_spans = false;
            bool approximate_factors = false;
            bool mkds_b_batch = false;
            bool mkds_shadow_omission = false;
            bool opaque_3d_seed = false;
            bool zero_brightness = false;
            bool texture_range_hash_reuse = false;
            bool compressed_palette_range = false;
            bool texture_opacity = false;
            bool ncolor8_palette_expansion = false;
            bool rectangle_texture_x = false;
            bool paired_a_cache = false;
            bool background_row_reuse = false;
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            bool fmv_receiver = false;
#endif
            bool nino_renderer = false;
            bool radiant_capture = false;
            bool golden_sun_display = false;
            bool ffiii_display = false;
            bool draw_position_reuse = false;
            bool dawn_damage_probe = false;
            bool pinball_2d = false;
            bool summon_hud = false;
            bool colored_quads = false;
            bool fixed_w_clip_reject = false;
            bool strange_journey_profile = false;
            bool infinite_space = false;
            bool quest_field_captures = false;
            bool window_row_reuse = false;
            bool field_hash = false;
            bool column_runs = false;
            bool retain_staged = false;
            bool material_vector = false;
            bool player_four = false;
            unsigned player_lists = 0;
            bool bg_palette = false;
            bool two_query_groups = false;
            bool spirit_field = false;
            bool kart_textures = false;
            bool zelda_field = false;
            unsigned phantom_header = 0;
            bool johto = false;
            bool soulsilver = false;
            bool platinum_field = false;
            bool diamond_pearl_field = false;
            bool johto_lists = false;
            bool field_lists = false;
            bool linked_field_models = false;
            bool white_pending = false;
            bool unova_field = false;
            bool sequel_field = false;
            bool white2_rows = false;
            bool regional_center = false;
            auto outdoor = FieldLists::Outdoor::None;
            bool field_words = false;
            bool field_packed = false;
            bool cabin_views = false;
            bool inactive_blend = false;
            bool direct_field_cache = false;
            bool vector_w_depth = false;
            bool occluded_spans = false;
            bool linear_color_spans = false;
            bool lunar_knights = false;
            bool row_depth_rectangles = false;
            bool cop_street_renderer = false;
            unsigned matrix_prefix_mode = !prefix_requested ? 0u :
                std::strcmp(prefix_requested, "verify") == 0 ? 1u :
                std::strcmp(prefix_requested, "fast") == 0 || automatic_query_profile ? 2u : 0u;
            std::uint32_t profile_session = 0;
            if (matched_display) {
                const auto selected_session = load_acquire(&header.fpga_session);
                const auto selected = read_cartridge_query_profile(memory_path);
                // Loading another ROM/resetting during identification must
                // retry at its new boundary, not install the previous choice.
                if (inspect_shared_phase(header) != SharedPhase::FreshSession ||
                    load_acquire(&header.fpga_session) != selected_session)
                    continue;
                profile_session = selected_session;
                // First compact trial is restricted to the already identified
                // retail Dawn cartridges; other games retain their old policy.
                fpga3d::compactEnabled=fpga_compact && std::strcmp(fpga_compact,"1")==0 &&
                    nds4mister::replay::dawn_lighting_result_reuse_profile(selected);
                strange_journey_profile = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::StrangeJourneyCartridges);
                lunar_knights = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::LunarKnightsCartridges);
                row_depth_rectangles = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::BowserRectangleCartridges);
                const bool summon_field = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::SummonNightCartridges);
                const bool dawn_renderer = nds4mister::replay::castlevania_sibling_render_profile(selected) ||
                    nds4mister::replay::dawn_renderer_port_profile(selected);
                lighting_result_reuse = dawn_renderer ||
                    nds4mister::replay::dawn_lighting_result_reuse_profile(selected);
                // The ported integral renderer also covers NSMB and other games.
                // Enable this new shortcut only for measured Dawn identities.
                dawn_damage_probe = nds4mister::replay::dawn_lighting_result_reuse_profile(selected);
                paired_texcoords = nds4mister::replay::mkds_paired_texcoord_profile(selected);
                // Same four retail IDs as the texture coordinate path. This only
                // selects renderer features. Guest and timing policies stay separate.
                kart_textures = paired_texcoords;
#if NDS4MISTER_LOGIC_MARKERS
                logic_marker_identity = nds4mister::replay::mkds_logic_marker_profile(selected);
#endif
                integral_texture_spans = dawn_renderer ||
                    nds4mister::replay::castlevania_integral_texture_profile(selected);
                sprite_raster_spans = dawn_renderer;
                solid_spans = nds4mister::replay::ffta2_raster_only_profile(selected) ||
                    strange_journey_profile;
                zero_brightness = nds4mister::replay::ffta2_raster_only_profile(selected);
                texture_range_hash_reuse = nds4mister::replay::umk3_texture_range_hash_profile(selected);
                cop_street_renderer = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::CopStreetCartridges);
                compressed_palette_range = nds4mister::replay::gta_compressed_palette_range_profile(selected);
                texture_opacity = nds4mister::replay::gta_texture_opacity_profile(selected);
                ncolor8_palette_expansion = nds4mister::replay::umk3_palette_decode_profile(selected);
                rectangle_texture_x = nds4mister::replay::umk3_rectangle_x_profile(selected) ||
                    nds4mister::replay::resident_evil_background_profile(selected);
                background_row_reuse = nds4mister::replay::resident_evil_background_profile(selected);
                paired_a_cache = nds4mister::replay::paired_a_cache_enabled(
                    nds4mister::replay::resident_evil_paired_a_profile(selected),
                    std::getenv("NDS4MISTER_PAIRED_A_CACHE"));
                approximate_factors = nds4mister::replay::mkds_approximate_factors_profile(selected) ||
                    nds4mister::replay::gta_approximate_factors_profile(selected);
                mkds_shadow_omission = nds4mister::replay::mkds_shadow_omission_profile(
                    selected, std::getenv("NDS4MISTER_MKDS_DROP_SHADOWS"));
                mkds_b_batch = nds4mister::replay::mkds_b_batch_profile(
                    selected, std::getenv("NDS4MISTER_MKDS_B_BATCH"),
                    std::getenv("NDS4MISTER_MKDS_B_BATCH_REGIONS"));
                opaque_3d_seed = dawn_renderer || nds4mister::replay::dawn_opaque_3d_seed_profile(selected);
                sprite_spans_without_aa = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::AliensCartridges);
                raster_only_sprite_spans = nds4mister::replay::ffta2_raster_only_profile(selected) ||
                    nds4mister::replay::dawn_regional_raster_only_profile(selected) ||
                    nds4mister::replay::umk3_sprite_raster_profile(selected) ||
                    nds4mister::replay::resident_evil_background_profile(selected);
#ifdef NDS4MISTER_DAWN_REGIONAL_INTEGRAL
                raster_only_integral_texture_spans =
                    nds4mister::replay::dawn_regional_raster_only_profile(selected);
#endif
                colored_quads = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::BatmanCartridges);
                raster_only_integral_texture_spans = raster_only_integral_texture_spans || colored_quads;
#ifdef NDS4MISTER_DAWN_REGIONAL_VRAM
                regional_vram_replay =
                    nds4mister::replay::dawn_regional_raster_only_profile(selected);
#endif
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
                fmv_receiver = nds4mister::replay::automatic_movie_receiver_profile(selected);
#endif
                golden_sun_display = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::GoldenSunCartridges);
                linear_color_spans = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::ValkyrieCartridges);
                fixed_w_clip_reject = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::ValkyrieCartridges);
                infinite_space = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::InfiniteSpaceCartridges);
                quest_field_captures = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::DragonQuestVICartridges);
                window_row_reuse = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::WindowRowCartridges);
                field_hash = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::FieldHashCartridges);
                column_runs = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::ColumnRunsCartridges);
                two_query_groups = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::TwoQueryGroupsCartridges);
                bg_palette = nds4mister::replay::nsmb_palette_profile(selected);
                material_vector = bg_palette && nds4mister::replay::nsmb_material_vector_profile(selected);
                player_four = bg_palette &&
                    nds4mister::replay::nsmb_player_matrices_profile(selected);
                if (player_four && nds4mister::replay::nsmb_stage_geometry_profile(selected)) {
                    player_lists = 16;
                } else if (player_four) switch (selected.identity.header_crc32) {
                    case 0x11dc786cu:
                    case 0x507a7919u:
                    case 0x6c18f81au:
                    case 0x916bce8eu:
                    case 0x9fb1278fu:
                    case 0xa261f1adu:
                    case 0xc6d2f258u:
                    case 0xfd06e481u:
                        player_lists = 9; break;
                    case 0x094b49dau:
                    case 0x48ed48afu:
                    case 0x748fc9acu:
                    case 0x87261639u:
                    case 0x89fcff38u:
                    case 0xbaf6c01bu:
                    case 0xde45c3eeu:
                    case 0xe591d537u:
                        player_lists = 5; break;
                    case 0x38652ab6u:
                    case 0x45a1aac0u:
                    case 0x79c32bc3u:
                    case 0x8bd8a377u:
                    case 0xb6087555u:
                    case 0xb8d29c54u:
                    case 0xd4bfb65bu:
                    case 0xef6ba082u:
                        player_lists = 3; break;
                    default: break;
                }
                johto = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::JohtoCartridges);
                platinum_field = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::PlatinumFieldCartridges);
                diamond_pearl_field = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::DiamondPearlFieldCartridges) ||
                    (selected.identified && selected.image_crc32 != 0 &&
                     selected.image_crc32 == nds4mister::replay::japanese_revision_one_crc(selected.identity));
                unova_field = nds4mister::replay::unova_field_profile(selected);
                // Every prepared Johto identity now has a verified model
                // layout. Unpatched images have no table and cannot expand
                // references. The image loader checks the full ROM digest.
                johto_lists = johto;
                // Check the full cartridge identity before selecting a version.
                soulsilver = johto && selected.identity.code[2] == 'G';
                // The loader constructs a table only after verifying the full
                // cartridge, all shape records and the table checksum.
                field_lists = unova_field;
                // Keep expanded packets for White and SoulSilver. Both had
                // cheaper queries but skipped steps in outdoor walks.
                linked_field_models = (johto_lists && !soulsilver) ||
                    (field_lists && selected.identity.code[2] == 'B');
                white_pending = field_lists && selected.identity.code[2] == 'A';
                // Black 2 and White 2 use the same depth, palette and
                // texture validation paths. Keep the original games' field
                // models, guest patches and packet scheduling separate.
                sequel_field = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::UnovaSequelCartridges);
                white2_rows = sequel_field && selected.identity.code[2] == 'D';
                regional_center = sequel_field && selected.identity.code[3] != 'O';
                if (sequel_field)
                    outdoor = white2_rows ? FieldLists::Outdoor::White2 : FieldLists::Outdoor::Black2;
                linked_field_models |= outdoor != FieldLists::Outdoor::None;
                zelda_field = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::ZeldaFieldCartridges);
                spirit_field = zelda_field && selected.identity.code[0] == 'B';
                if(zelda_field) phantom_header=selected.identity.header_crc32;
                const bool depth_field = kart_textures || zelda_field || johto || platinum_field || diamond_pearl_field || unova_field || sequel_field;
                retain_staged = depth_field || nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::RetainPreparedCartridges);
                inactive_blend = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::InactiveBlendCartridges);
                cabin_views = nds4mister::replay::matches_game_cartridge(selected, nds4mister::replay::CabinViewCartridges);
                direct_field_cache = depth_field || nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::DirectFieldCartridges);
                // Large 8-bit textures reuse a converted 256-color palette per decode.
                // The cache still validates VRAM and the palette at every invalidation.
                ncolor8_palette_expansion |= infinite_space;
                // The sequels' large W-buffer scenes can exceed even the
                // segmented arena. Enable the exact ARM raster paths for
                // those cartridges, including fallback after admission.
                column_runs |= sequel_field;
                vector_w_depth = infinite_space || sequel_field;
                field_words = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::WordFieldCartridges);
                field_packed = depth_field || nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::PackedFieldCartridges);
                // Dawn's layered scenery also benefits from the existing conservative
                // depth test. Keep the same retail identities as lighting reuse.
                occluded_spans = sequel_field || infinite_space || golden_sun_display || strange_journey_profile ||
                    colored_quads || linear_color_spans ||
                    nds4mister::replay::dawn_lighting_result_reuse_profile(selected);
                pinball_2d = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::PinballTableCartridges);
                // The HUD rewrites its background banks while the player moves.
                // Preserve cached rows only when their mapped bytes and sprite inputs match.
                summon_hud = summon_field;
                if (golden_sun_display || pinball_2d || summon_hud) regional_vram_replay = true;
                nino_renderer = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::NiNoKuniRendererCartridges);
                radiant_capture = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::RadiantHistoriaDrawCartridges);
                draw_position_reuse = lighting_result_reuse || radiant_capture;
                ffiii_display = nds4mister::replay::matches_game_cartridge(
                    selected, nds4mister::replay::FinalFantasyIIICartridges);
                if (automatic_query_profile)
                    matrix_prefix_mode = (nds4mister::replay::portrait_sprite_raster_profile(selected) ||
                        nds4mister::replay::ecclesia_sprite_raster_profile(selected)) ?
                        0u : nds4mister::replay::game_query_prefix_mode(selected.profile);
                // Controlled NSMB-only comparison: reuse the existing tested
                // paired-picture cadence while leaving all query/state work
                // active. Other games and normal launchers keep full rate.
                if (half_rate_requested && matrix_prefix_mode == 2 &&
                    nds4mister::replay::nsmb_recovery_profile(selected))
                    matched_full_rate = false;
                nsmb_recovery = recovery_requested && matched_full_rate && matrix_prefix_mode == 2 &&
                    nds4mister::replay::nsmb_recovery_profile(selected);
                std::ostringstream profile_log;
                profile_log << "H3D_GAME_QUERY_PROFILE session=" << selected_session
                    << " profile=" << nds4mister::replay::game_query_profile_name(selected.profile)
                    << " prefix_mode=" << matrix_prefix_mode
                    << " identified=" << selected.identified
                    << " recovery_skip=" << nsmb_recovery
                    << " integral_texture_spans=" << integral_texture_spans
                    << " sprite_raster_spans=" << sprite_raster_spans
                    << " sprite_spans_without_aa=" << sprite_spans_without_aa
                    << " raster_only_sprite_spans=" << raster_only_sprite_spans
                    << " raster_only_integral_texture_spans=" << raster_only_integral_texture_spans
                    << " regional_vram_replay=" << regional_vram_replay
                    << " lighting_result_reuse=" << lighting_result_reuse
                    << " paired_texcoords=" << paired_texcoords
                    << " solid_spans=" << solid_spans
                    << " approximate_factors=" << (approximate_factors || cop_street_renderer)
                    << " neutral_white_eligible=" << approximate_factors
                    << " mkds_b_batch=" << mkds_b_batch
                    << " mkds_drop_shadows=" << mkds_shadow_omission
                    << " opaque_3d_seed=" << opaque_3d_seed
                    << " zero_brightness=" << zero_brightness
                    << " texture_range_hash_reuse=" << texture_range_hash_reuse
                    << " compressed_palette_range=" << compressed_palette_range
                    << " texture_opacity=" << texture_opacity
                    << " ncolor8_palette_expansion=" << ncolor8_palette_expansion
                    << " rectangle_texture_x=" << rectangle_texture_x
                    << " background_row_reuse=" << background_row_reuse
                    << " fpga_compact=" << fpga3d::compactEnabled
                    << " background_span_reuse=" << background_row_reuse
                    << " golden_sun_display=" << golden_sun_display
                    << " draw_position_reuse=" << draw_position_reuse
                    << " spirit_shadow_strips=" << spirit_field
                    << " kart_textures=" << kart_textures
                    << " zelda_field=" << zelda_field
                    << " johto=" << johto
                    << " platinum_field=" << platinum_field
                    << " diamond_pearl_field=" << diamond_pearl_field
                    << " unova_field=" << unova_field
                    << " linked_field_models=" << linked_field_models
                    << " white_pending=" << white_pending
                    << " short_field_poll=" << field_lists
                    << " sequel_field=" << sequel_field
                    << " white2_rows=" << white2_rows
                    << " unovaTextureReuse=" << (unova_field || sequel_field)
                    << " quest_field_captures=" << quest_field_captures
                    << " ffiii_display=" << ffiii_display
                    << " filter_unchanged_texture_blocks=" << (cop_street_renderer || lighting_result_reuse)
                    << " row_depth_rectangles=" << row_depth_rectangles
                    << " strange_journey=" << strange_journey_profile
                    << " summon_hud=" << summon_hud
                    << " colored_quads=" << colored_quads
                    << " linear_color_spans=" << linear_color_spans
                    << " occluded_spans=" << occluded_spans
                    << " nino_renderer=" << nino_renderer
                    << " radiant_capture=" << radiant_capture
                    << " lunar_knights=" << lunar_knights
                    << " pinball_2d=" << pinball_2d
                    << " paired_a_cache=" << paired_a_cache
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
                    << " fmv_receiver=" << fmv_receiver
#endif
                    << " display_cadence=" << (matched_full_rate ? 1 : 2)
                    << " header_crc32=" << std::hex << selected.identity.header_crc32;
                std::cout << profile_log.str() << std::endl;
            }
            const bool direct_publication =
                memory_path == "/dev/mem" && direct_publication_requested &&
                std::strcmp(direct_publication_requested, "0") != 0;
            // The primary raster worker inherits CPU0 during construction.
            // Replay and the second raster worker explicitly bind to CPU1.
            if (memory_path == "/dev/mem")
                bind_current_thread_to_cpu(0);
            auto candidate = std::make_unique<Hybrid3DService>(
                mapping.data(), mapping.size(),
                memory_path == "/dev/mem" && trace_requested &&
                        std::strcmp(trace_requested, "0") != 0 ?
                    "/tmp/nds-h3d-texture-roundtrip.h3t" : "",
                memory_path == "/dev/mem",
                diagnostics,
                matched_display,
                memory_path == "/dev/mem",
                diagnostics || timing_profile_only,
                memory_path == "/dev/mem",
                &runtime_telemetry,
                mapping.publication_data(),
                mapping.write_combined(),
                direct_publication && !matched_display,
                !matched_display,
                matched_display,
                matched_full_rate,
                matrix_prefix_mode,
                timing_profile_only,
                nsmb_recovery,
                integral_texture_spans,
                sprite_raster_spans,
                raster_only_sprite_spans,
                raster_only_integral_texture_spans,
                regional_vram_replay,
                lighting_result_reuse,
                solid_spans,
                approximate_factors,
                opaque_3d_seed,
                zero_brightness,
                texture_range_hash_reuse,
                ncolor8_palette_expansion,
                rectangle_texture_x,
                paired_a_cache,
                background_row_reuse,
                compressed_palette_range,
                texture_opacity);
#ifdef NDS4MISTER_EXPERIMENTAL_FMV_PACKED_COLOR
            candidate->configure_movie_receiver_before_initialize(fmv_receiver);
#endif
            candidate->configure_nino_renderer(nino_renderer);
            candidate->configure_radiant_capture(radiant_capture);
            candidate->configure_golden_sun_display(golden_sun_display);
            candidate->configure_sprite_spans_without_aa(sprite_spans_without_aa);
            candidate->configure_dawn_damage_probe(dawn_damage_probe);
            candidate->configure_material_vector(material_vector);
            candidate->configure_player_four(player_four);
            if (player_lists && !candidate->configureBones(memory_path, player_lists))
                throw std::runtime_error("NSMB geometry table failed verification");
            candidate->configure_bg_palette(bg_palette);
            fpga3d::ffiiiIndexedTextures = ffiii_display;
            fpga3d::fieldPackedChannels = field_packed;
            fpga3d::prepareFieldWords = field_words;
            fpga3d::spiritShadowStrips = spirit_field;
            fpga3d::prepareDepthWords = kart_textures || zelda_field || johto || platinum_field || diamond_pearl_field || unova_field || sequel_field;
            fpga3d::unovaTextureReuse = unova_field || sequel_field;
            fpga3d::unovaIndexedTextures = unova_field;
            fpga3d::sequelBands = sequel_field;
            fpga3d::reuseJohtoModels = johto;
            fpga3d::white2Rows = white2_rows;
            fpga3d::fieldSpanBytes = field_packed;
            // Johto's moving 3D models and Sinnoh's towns can exceed one
            // command buffer. The transport checks write combining, FPGA
            // support and the remaining command capacity after textures.
            if (quest_field_captures || fpga3d::prepareDepthWords)
                fpga3d::segmentedCommandsEnabled = true;
            fpga3d::antliaIndexedTextures = strange_journey_profile || quest_field_captures || direct_field_cache;
            fpga3d::retainPreparedBuffers = retain_staged;
            if (ffiii_display || strange_journey_profile || quest_field_captures || direct_field_cache) fpga3d::preparedTexturesEnabled = true;
            fpga3d::kartTextureBanks = kart_textures;
            if (kart_textures || spirit_field) {
                fpga3d::segmentedCommandsEnabled = true;
                // Allow the existing lossless palette encoder to try the larger
                // set. Preserve the capacity checks and normal ARM fallback.
                fpga3d::antliaIndexedTextures = true;
                fpga3d::preparedTexturesEnabled = true;
                fpga3d::retainPreparedBuffers = true;
            }
            candidate->configure_ffiii_display(ffiii_display);
            candidate->configure_draw_position_reuse(draw_position_reuse);
            candidate->configure_pinball_2d(pinball_2d);
            candidate->configure_strange_journey(strange_journey_profile);
            candidate->configure_space_priority(infinite_space);
            candidate->configure_unova_backdrop(unova_field);
            candidate->configure_quest_field_captures(quest_field_captures);
            candidate->configure_window_row_reuse(window_row_reuse);
            candidate->configure_field_hash(field_hash);
            candidate->configure_column_runs(column_runs);
            candidate->configure_short_reply_limit(
                soulsilver ? 256u : (retain_staged ? (two_query_groups ? 128u : 64u) : 0u));
            candidate->configure_inactive_blend(inactive_blend);
            candidate->configure_cabin_views(cabin_views);
            candidate->configure_direct_field_cache(direct_field_cache);
            candidate->configure_vector_w_depth(vector_w_depth);
            candidate->configure_occluded_spans(occluded_spans);
            candidate->configure_linear_color_spans(linear_color_spans);
            candidate->configure_summon_hud(summon_hud);
            candidate->configure_fixed_w_clip_reject(fixed_w_clip_reject);
            candidate->configure_field_vertices(unova_field || johto_lists, soulsilver, linked_field_models);
            const bool sequel_models = white2_rows || outdoor != FieldLists::Outdoor::None;
            if ((field_lists || johto_lists || sequel_models) &&
                !candidate->configure_field_lists(memory_path, johto_lists, sequel_models, regional_center, outdoor))
                throw std::runtime_error("Invalid field table");
            if(phantom_header && !candidate->configure_phantom(memory_path,phantom_header))
                throw std::runtime_error("Invalid Phantom Hourglass map data");
            candidate->configure_field_poll(field_lists, white_pending);
            candidate->configure_colored_quads(colored_quads);
            candidate->configure_lunar_knights(lunar_knights);
            candidate->configure_row_depth_rectangles(row_depth_rectangles);
            candidate->configure_cop_street_renderer(cop_street_renderer);
            candidate->configure_paired_texcoords(paired_texcoords);
            candidate->configure_mkds_b_batch(mkds_b_batch);
            candidate->configure_mkds_shadow_omission(mkds_shadow_omission);
            if (const char* path = std::getenv("NDS_PERF_LOGIC_CSV")) {
#if NDS4MISTER_LOGIC_MARKERS
                if (memory_path != "/dev/mem" || !matched_display ||
                    !logic_marker_identity ||
                    std::getenv("NDS_PERF_GX_CAPTURE"))
                    throw std::runtime_error("Logic capture requires an exact diagnostic MKDS image and a separate native run");
                candidate->configure_logic_capture(path, profile_session);
#else
                (void)path;
                throw std::runtime_error("Logic capture requires NDS4MISTER_LOGIC_MARKERS=ON");
#endif
            }
            if (const char* path = std::getenv("NDS_PERF_GX_CAPTURE")) {
                if (!paired_texcoords || !matched_display)
                    throw std::runtime_error("GX mission capture currently requires the MKDS matched profile");
                candidate->configure_gx_capture(path, 1u | (approximate_factors ? 2u : 0u));
            }
            const bool initialized = candidate->initialize(profile_session);
            if(std::getenv("NDS_PERF_GX_CAPTURE"))
                std::cerr << "GX_CAPTURE_SESSION session=" << profile_session << " initialized=" << initialized << '\n';
            if (memory_path == "/dev/mem") {
                // Keep ordered intake/readbacks off replay's busy CPU1 queue.
                // Retain an override for controlled baseline comparisons.
                const char* intake_cpu = std::getenv("NDS4MISTER_INTAKE_CPU");
                bind_current_thread_to_cpu(
                    intake_cpu && std::strcmp(intake_cpu, "1") == 0 ? 1 : 0);
            }
            if (initialized)
                service = std::move(candidate);
            else
                request_fresh_session(header);
        } else if (phase == SharedPhase::RestartRequired) {
            request_fresh_session(header);
        }
        std::this_thread::sleep_for(std::chrono::microseconds(50));
    }

    intake_timer_slack.restore();
    // The game has stopped. Diagnostic trace draining can take longer than
    // the live watchdog window and must not create false stall reports.
    crash_monitor.reset();
    service.reset();
    std::cout << "events_applied: " << total_events
              << "\nframes_published: " << total_frames
              << '\n';
    return 0;
} catch (const std::exception& error) {
    std::cerr << "nds_hybrid_3d_service: " << error.what() << '\n';
    return 1;
}
