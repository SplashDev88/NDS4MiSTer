// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include "LogicMarker.h"
#include <cinttypes>
#include <cstdio>
#include <fcntl.h>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <vector>

namespace nds4mister::perf {

// No filesystem writes or allocations in consume(). Raw hardware cycles
// remain raw: a separate clock/semantics receipt is required before FPS.
class LogicMarkerCapture {
public:
    static constexpr std::size_t Capacity = 65536;
    enum class Origin { Hardware, Fixture };

    LogicMarkerCapture(const std::string& prefix, std::uint32_t session, Origin origin,
                       std::size_t capacity = Capacity)
        : decoder_(session), origin_(origin), capacity_(capacity)
    {
        if (prefix.empty() || !session || !capacity || capacity > Capacity)
            throw std::invalid_argument("invalid logic capture configuration");
        rows_.reserve(capacity_);
        const auto stem = prefix + "-session" + std::to_string(session);
        csv_ = open_new(stem + ".csv");
        try { receipt_ = open_new(stem + ".json"); }
        catch (...) { std::fclose(csv_); csv_ = nullptr; throw; }
    }

    LogicMarkerCapture(const LogicMarkerCapture&) = delete;
    LogicMarkerCapture& operator=(const LogicMarkerCapture&) = delete;
    ~LogicMarkerCapture() { finish(false); }

    bool consume(const LogicRecord& record)
    {
        if (finished_ || overflow_) return false;
        CompletedUpdate row {};
        const auto result = decoder_.consume(record, row);
        if (result == LogicResult::Fault) return false;
        if (result == LogicResult::Complete) {
            if (rows_.size() == capacity_) { overflow_ = true; return false; }
            rows_.push_back(row);
        }
        return true;
    }

    bool finish(bool clean_session) noexcept
    {
        if (finished_) return valid_;
        finished_ = true;
        valid_ = clean_session && decoder_.closed() && !overflow_ && !rows_.empty();
        const char* origin = origin_ == Origin::Hardware ? "hardware_source_cycles" : "fixture";
        std::fprintf(csv_, "origin,session,logic_frame_id,begin_source_cycles,end_source_cycles,frame_argument,callback\n");
        for (const auto& r : rows_)
            std::fprintf(csv_, "%s,%" PRIu32 ",%" PRIu32 ",%" PRIu64 ",%" PRIu64 ",%" PRIu32 ",0x%08" PRIx32 "\n",
                         origin, r.session, r.id, r.begin_cycles, r.end_cycles, r.frame_argument, r.callback);
        const bool csv_error = std::ferror(csv_) != 0;
        const bool csv_close_error = std::fclose(csv_) != 0;
        csv_ = nullptr;
        if (csv_error || csv_close_error) valid_ = false;
        std::fprintf(receipt_,
            "{\n  \"origin\": \"%s\",\n  \"rows\": %zu,\n"
            "  \"ordered_stream_closed\": %s,\n  \"clean_session\": %s,\n"
            "  \"capacity_overflow\": %s,\n  \"write_error\": %s,\n"
            "  \"capture_valid\": %s,\n  \"source_clock_calibrated\": false,\n"
            "  \"callback_semantics_native_verified\": false,\n  \"native_fps_qualified\": false,\n"
            "  \"decoder_fault\": \"%s\"\n}\n",
            origin, rows_.size(), decoder_.closed() ? "true" : "false",
            clean_session ? "true" : "false", overflow_ ? "true" : "false",
            (csv_error || csv_close_error) ? "true" : "false", valid_ ? "true" : "false",
            decoder_.fault() ? decoder_.fault() : "");
        const bool receipt_error = std::ferror(receipt_) != 0;
        const bool receipt_close_error = std::fclose(receipt_) != 0;
        receipt_ = nullptr;
        if (receipt_error || receipt_close_error) valid_ = false;
        return valid_;
    }

    std::size_t rows() const { return rows_.size(); }
    const char* fault() const { return overflow_ ? "logic capture capacity exceeded" : decoder_.fault(); }

private:
    static std::FILE* open_new(const std::string& path)
    {
        const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd < 0) throw std::runtime_error("cannot exclusively create logic capture: " + path);
        auto* file = ::fdopen(fd, "w");
        if (!file) { ::close(fd); throw std::runtime_error("cannot open logic capture stream"); }
        return file;
    }
    LogicMarkerDecoder decoder_;
    Origin origin_;
    std::size_t capacity_;
    std::vector<CompletedUpdate> rows_;
    std::FILE* csv_ = nullptr;
    std::FILE* receipt_ = nullptr;
    bool overflow_ = false;
    bool finished_ = false;
    bool valid_ = false;
};

} // namespace nds4mister::perf
