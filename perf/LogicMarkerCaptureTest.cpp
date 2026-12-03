// SPDX-License-Identifier: GPL-3.0-only
#include "LogicMarkerCapture.h"
#include <array>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <iterator>

using namespace nds4mister::perf;

static void check(bool ok, const char* message)
{
    if (!ok) { std::cerr << message << '\n'; std::exit(1); }
}

static std::string read(const std::string& path)
{
    std::ifstream file(path);
    return {std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
}

static bool frame(LogicMarkerCapture& capture, unsigned id)
{
    const std::array<unsigned, 4> tags {{0, 2, 3, 1}};
    const std::array<unsigned, 4> values {{id, 1000000, 0x0203a0dd, id}};
    for (unsigned i = 0; i < tags.size(); ++i)
        if (!capture.consume({LogicMarkerKind | (tags[i] << 8), values[i],
                              0x1234567800000000ull + id * 4 + i}))
            return false;
    return true;
}

int main()
{
    char temporary[] = "/tmp/nds-logic-capture-XXXXXX";
    const auto* directory = ::mkdtemp(temporary);
    check(directory != nullptr, "temporary directory");
    const std::string base = std::string(directory) + "/capture";
    {
        LogicMarkerCapture capture(base, 1, LogicMarkerCapture::Origin::Fixture);
        check(frame(capture, 1) && frame(capture, 2), "two completed frames");
        check(read(base+"-session1.csv").empty(), "no gameplay-time filesystem writes");
        check(capture.finish(true) && capture.finish(false), "successful finish is idempotent");
    }
    const auto csv = read(base+"-session1.csv"), receipt = read(base+"-session1.json");
    check(csv.find("fixture,1,1,1311768464867721220,1311768464867721223,1000000,0x0203a0dd") != std::string::npos,
          "exact 64-bit raw cycles and metadata");
    check(receipt.find("\"native_fps_qualified\": false") != std::string::npos &&
          receipt.find("\"source_clock_calibrated\": false") != std::string::npos &&
          receipt.find("\"capture_valid\": true") != std::string::npos,
          "fixture and raw-cycle receipts do not qualify FPS");
    bool refused = false;
    try { LogicMarkerCapture existing(base, 1, LogicMarkerCapture::Origin::Fixture); }
    catch (const std::runtime_error&) { refused = true; }
    check(refused && read(base+"-session1.csv") == csv, "existing evidence never overwritten");
    {
        LogicMarkerCapture capture(base, 2, LogicMarkerCapture::Origin::Fixture, 1);
        check(frame(capture, 1) && !frame(capture, 2), "bounded capacity rejects extra frame");
        check(!capture.finish(true), "overflow cannot produce valid receipt");
    }
    check(read(base+"-session2.json").find("\"capacity_overflow\": true") != std::string::npos,
          "explicit overflow receipt");
    {
        LogicMarkerCapture capture(base, 3, LogicMarkerCapture::Origin::Fixture);
        check(capture.consume({LogicMarkerKind, 1, 1}), "unfinished begin accepted as pending");
        check(!capture.finish(true) && capture.rows() == 0, "unfinished update never counted");
    }
    {
        LogicMarkerCapture capture(base, 4, LogicMarkerCapture::Origin::Fixture);
        check(frame(capture, 1), "frame before shutdown");
        // Destructor alone has no clean-session authorization.
    }
    check(read(base+"-session4.json").find("\"capture_valid\": false") != std::string::npos,
          "unclean destructor cannot authorize capture");
    for (unsigned session = 1; session <= 4; ++session)
        for (const auto* extension : {".csv", ".json"})
            check(std::remove((base+"-session"+std::to_string(session)+extension).c_str()) == 0,
                  "remove own temporary artifact");
    check(::rmdir(directory) == 0, "remove own empty temporary directory");
    std::cout << "PASS: bounded deferred logic CSV, exact 64-bit cycles, no overwrite and fail-closed receipts\n";
}
