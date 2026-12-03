// SPDX-License-Identifier: GPL-3.0-only
#include "LogicMarker.h"
#include <array>
#include <cstdlib>
#include <iostream>

using namespace nds4mister::perf;

static void check(bool value, const char* message)
{
    if (!value) { std::cerr << message << '\n'; std::exit(1); }
}

static LogicRecord record(LogicTag tag, std::uint32_t value, std::uint64_t cycles)
{
    return {LogicMarkerKind | (static_cast<std::uint32_t>(tag) << 8), value, cycles};
}

static std::array<LogicRecord, 4> frame(std::uint32_t id, std::uint64_t base)
{
    return {{record(LogicTag::Begin, id, base + 1),
             record(LogicTag::FrameArgument, 1000000, base + 2),
             record(LogicTag::Callback, 0x0203a0dc, base + 3),
             record(LogicTag::End, id, base + 4)}};
}

int main()
{
    CompletedUpdate out {};
    LogicMarkerDecoder good(7);
    // Cross the low-word wrap while preserving the full 64-bit clock.
    for (unsigned id = 1; id <= 3; ++id) {
        const auto rows = frame(id, 0xfffffff8ull + 4 * id);
        for (unsigned index = 0; index < rows.size(); ++index) {
            const auto result = good.consume(rows[index], out);
            check(result == (index == 3 ? LogicResult::Complete : LogicResult::Pending), "valid ordered markers");
            check(good.completed_count() == (index == 3 ? id : id - 1), "only end counts completion");
        }
        check(out.session == 7 && out.id == id && out.frame_argument == 1000000 &&
              out.callback == 0x0203a0dc && out.end_cycles - out.begin_cycles == 3,
              "exact source data, no multiplication by frame argument");
    }
    check(good.closed() && good.completed_count() == 3, "closed complete stream");

    for (unsigned omit = 0; omit < 4; ++omit) {
        LogicMarkerDecoder decoder(7);
        const auto rows = frame(1, 100);
        for (unsigned i = 0; i < 4; ++i) if (i != omit) decoder.consume(rows[i], out);
        check(decoder.completed_count() == 0 && !decoder.closed(), "missing marker never qualifies");
    }
    for (unsigned position = 0; position < 4; ++position) {
        LogicMarkerDecoder decoder(7);
        const auto rows = frame(1, 100);
        for (unsigned i = 0; i <= position; ++i) decoder.consume(rows[i], out);
        check(decoder.consume(rows[position], out) == LogicResult::Fault, "duplicate marker rejects");
        check(decoder.consume(frame(2, 200)[0], out) == LogicResult::Fault, "fault is sticky");
    }
    for (unsigned bit = 0; bit < 32; ++bit) {
        // Kind changes, forbidden tag values and reserved/scanline bits must fail.
        if (bit == 8 || bit == 9) continue; // Valid tag bits still require correct order below.
        LogicMarkerDecoder decoder(7);
        auto row = frame(1, 100)[0]; row.metadata ^= (1u << bit);
        check(decoder.consume(row, out) == LogicResult::Fault, "malformed metadata rejects");
    }
    for (auto value : {0u, 2u, 0xffffffffu}) {
        LogicMarkerDecoder decoder(7);
        check(decoder.consume(record(LogicTag::Begin, value, 1), out) == LogicResult::Fault,
              "zero, gap and out-of-sequence IDs reject");
    }
    for (auto value : {0u, 0x04000000u, 0x0203a0deu}) {
        LogicMarkerDecoder decoder(7);
        auto rows = frame(1, 100); rows[2].value = value;
        for (const auto& row : rows) decoder.consume(row, out);
        check(decoder.completed_count() == 0 && decoder.fault(), "invalid callback rejects");
    }
    for (unsigned mode = 0; mode < 4; ++mode) {
        LogicMarkerDecoder decoder(7);
        auto rows = frame(1, 100);
        if (mode == 0) rows[3].value = 2;
        if (mode == 1) rows[2].source_cycles = 1;
        if (mode == 2) rows[0].source_cycles = 0;
        if (mode == 3) rows[2] = rows[0], rows[2].source_cycles = 103;
        for (const auto& row : rows) decoder.consume(row, out);
        check(decoder.completed_count() == 0 && decoder.fault(), "end mismatch, clock, nesting rejects");
    }
    LogicMarkerDecoder zero_session(0);
    check(zero_session.consume(frame(1, 100)[0], out) == LogicResult::Fault, "zero session rejects");
    std::cout << "PASS: ordered logic markers, completion-only counts, 64-bit clocks and malformed/lost events\n";
}
