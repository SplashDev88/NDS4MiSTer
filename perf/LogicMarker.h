// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <cstdint>

namespace nds4mister::perf {

// Proposed diagnostic-only frame-packet kind. Normal helpers/RBFs do not
// admit this ABI yet. Each record carries the full source-clock timestamp;
// HPS arrival time is not a substitute.
constexpr std::uint32_t LogicMarkerKind = 12;

enum class LogicTag : std::uint8_t {
    Begin = 0, End = 1, FrameArgument = 2, Callback = 3,
};

struct LogicRecord {
    std::uint32_t metadata;
    std::uint32_t value;
    std::uint64_t source_cycles;
};

struct CompletedUpdate {
    std::uint32_t session;
    std::uint32_t id;
    std::uint32_t frame_argument;
    std::uint32_t callback;
    std::uint64_t begin_cycles;
    std::uint64_t end_cycles;
};

enum class LogicResult { Pending, Complete, Fault };

class LogicMarkerDecoder {
public:
    // Only a newly validated hardware session authorizes a reset. It must
    // not be used to erase a sequence gap within an existing run.
    explicit LogicMarkerDecoder(std::uint32_t session) : session_(session)
    {
        if (!session) fault_ = "zero hardware session";
    }

    LogicResult consume(const LogicRecord& r, CompletedUpdate& completed)
    {
        if (fault_) return LogicResult::Fault;
        const auto tag = static_cast<LogicTag>((r.metadata >> 8) & 0xffu);
        if ((r.metadata & 0xffff00ffu) != LogicMarkerKind ||
            static_cast<unsigned>(tag) > 3u)
            return fail("invalid marker metadata");
        if (!r.source_cycles || r.source_cycles <= last_cycles_)
            return fail("nonmonotonic source timestamp");
        last_cycles_ = r.source_cycles;

        switch (tag) {
        case LogicTag::Begin:
            if (phase_ != LogicTag::Begin || !r.value || last_id_ == 0xffffffffu ||
                r.value != last_id_ + 1u)
                return fail("missing, repeated, wrapped or nested update begin");
            pending_ = {session_, r.value, 0, 0, r.source_cycles, 0};
            phase_ = LogicTag::FrameArgument;
            break;
        case LogicTag::FrameArgument:
            if (phase_ != LogicTag::FrameArgument)
                return fail("missing or reordered frame argument");
            pending_.frame_argument = r.value; // Metadata only, never a count.
            phase_ = LogicTag::Callback;
            break;
        case LogicTag::Callback: {
            const auto address = r.value & ~1u;
            const bool code_address = (address >= 0x01ff8000u && address < 0x02000000u) ||
                                      (address >= 0x02000000u && address < 0x02400000u);
            if (phase_ != LogicTag::Callback || !code_address ||
                (!(r.value & 1u) && (r.value & 3u)))
                return fail("missing, reordered or invalid callback");
            pending_.callback = r.value;
            phase_ = LogicTag::End;
            break;
        }
        case LogicTag::End:
            if (phase_ != LogicTag::End || r.value != pending_.id)
                return fail("missing or mismatched update end");
            pending_.end_cycles = r.source_cycles;
            completed = pending_;
            last_id_ = pending_.id;
            phase_ = LogicTag::Begin;
            return LogicResult::Complete;
        }
        return LogicResult::Pending;
    }

    bool closed() const { return !fault_ && phase_ == LogicTag::Begin; }
    const char* fault() const { return fault_; }
    std::uint32_t completed_count() const { return last_id_; }

private:
    LogicResult fail(const char* reason)
    {
        fault_ = reason;
        return LogicResult::Fault;
    }
    std::uint32_t session_;
    std::uint32_t last_id_ = 0;
    std::uint64_t last_cycles_ = 0;
    LogicTag phase_ = LogicTag::Begin;
    CompletedUpdate pending_ {};
    const char* fault_ = nullptr;
};

} // namespace nds4mister::perf
