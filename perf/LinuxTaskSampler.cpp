// SPDX-License-Identifier: GPL-3.0-only
// Diagnostic CPU-IP sampler for an owned child process. This observes HPS code,
// not the emulated ARM9. CPU-clock samples are not game FPS or exclusive timers.
// ABI: https://man7.org/linux/man-pages/man2/perf_event_open.2.html
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <dirent.h>
#include <cerrno>
#include <algorithm>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <set>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {
volatile sig_atomic_t interrupted = 0;
void stop(int) { interrupted = 1; }
using Clock = std::chrono::steady_clock;
struct CloseFile { void operator()(FILE* f) const { fclose(f); } };
struct CloseDir { void operator()(DIR* d) const { closedir(d); } };
struct Ring {
    int fd = -1;
    void* data = MAP_FAILED;
    size_t bytes = 0;
    uint64_t tail = 0;
    unsigned tid;
    explicit Ring(unsigned id) : tid(id) {
        perf_event_attr attr{};
        attr.size = sizeof(attr);
        attr.type = PERF_TYPE_SOFTWARE;
        attr.config = PERF_COUNT_SW_CPU_CLOCK;
        attr.sample_period = 10000000; // 100 Hz of running CPU time per thread.
        attr.sample_type = PERF_SAMPLE_IP | PERF_SAMPLE_TID | PERF_SAMPLE_TIME | PERF_SAMPLE_CPU;
        attr.exclude_kernel = 1;
        attr.exclude_hv = 1;
        attr.disabled = 1;
        attr.use_clockid = 1;
        attr.clockid = CLOCK_MONOTONIC;
        attr.wakeup_events = 32;
        fd = syscall(SYS_perf_event_open, &attr, tid, -1, -1, PERF_FLAG_FD_CLOEXEC);
        if (fd < 0) throw std::runtime_error("perf_event_open: " + std::string(strerror(errno)));
        bytes = size_t(sysconf(_SC_PAGESIZE)) * 17;
        data = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (data == MAP_FAILED) { close(fd); throw std::runtime_error("perf mmap failed"); }
        if (ioctl(fd, PERF_EVENT_IOC_ENABLE, 0)) {
            munmap(data, bytes); close(fd); throw std::runtime_error("perf enable failed");
        }
    }
    ~Ring() {
        if (data != MAP_FAILED) munmap(data, bytes);
        if (fd >= 0) close(fd);
    }
    void drain(FILE* out, uint64_t& samples, uint64_t& lost, uint64_t& throttled) {
        auto* meta = static_cast<perf_event_mmap_page*>(data);
        const uint64_t head = __atomic_load_n(&meta->data_head, __ATOMIC_ACQUIRE);
        const uint64_t size = meta->data_size;
        if (!size || (size & (size - 1)) || meta->data_offset + size > bytes || head - tail > size)
            throw std::runtime_error("Invalid/overrun perf ring");
        auto copy = [&](uint64_t offset, void* target, size_t count) {
            auto* source = static_cast<char*>(data) + meta->data_offset;
            auto* dest = static_cast<char*>(target);
            const size_t at = offset & (size - 1);
            const size_t first = std::min(count, size_t(size - at));
            memcpy(dest, source + at, first);
            if (first < count) memcpy(dest + first, source, count - first);
        };
        while (tail < head) {
            perf_event_header hdr{};
            copy(tail, &hdr, sizeof(hdr));
            if (hdr.size < sizeof(hdr) || hdr.size > head - tail)
                throw std::runtime_error("Invalid perf record length");
            if (hdr.type == PERF_RECORD_SAMPLE) {
                struct Payload { uint64_t ip; uint32_t pid, tid; uint64_t ns; uint32_t cpu, reserved; } p{};
                if (hdr.size != sizeof(hdr) + sizeof(p)) throw std::runtime_error("Unexpected sample ABI");
                copy(tail + sizeof(hdr), &p, sizeof(p));
                if (p.tid != tid) throw std::runtime_error("Foreign thread sample");
                if (fprintf(out, "%u,%llu,%llx,%u\n", p.tid,
                    static_cast<unsigned long long>(p.ns), static_cast<unsigned long long>(p.ip), p.cpu) < 0)
                    throw std::runtime_error("Sample write failed");
                ++samples;
            } else if (hdr.type == PERF_RECORD_LOST) {
                uint64_t p[2]{};
                if (hdr.size < sizeof(hdr) + sizeof(p)) throw std::runtime_error("Short loss record");
                copy(tail + sizeof(hdr), p, sizeof(p)); lost += p[1];
            } else if (hdr.type == PERF_RECORD_THROTTLE) ++throttled;
            tail += hdr.size;
        }
        __atomic_store_n(&meta->data_tail, tail, __ATOMIC_RELEASE);
    }
};
}

int main(int argc, char** argv) {
    if (argc < 3) { std::cerr << "Usage: nds_task_sampler NEW.csv COMMAND [ARGS...]\n"; return 2; }
    pid_t child = -1;
    try {
        std::unique_ptr<FILE, CloseFile> out(fopen(argv[1], "wx"));
        if (!out) throw std::runtime_error("CSV must be a new writable path");
        fprintf(out.get(), "tid,monotonic_ns,ip,cpu\n");
        signal(SIGTERM, stop); signal(SIGINT, stop);
        child = fork();
        if (child < 0) throw std::runtime_error("fork failed");
        if (child == 0) {
            signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL);
            setpgid(0, 0); raise(SIGSTOP);
            execvp(argv[2], argv + 2); _exit(127);
        }
        int status = 0;
        if (waitpid(child, &status, WUNTRACED) != child || !WIFSTOPPED(status))
            throw std::runtime_error("Owned child did not stop before exec");
        std::vector<std::unique_ptr<Ring>> rings;
        std::set<unsigned> seen;
        uint64_t samples = 0, lost = 0, throttled = 0;
        auto discover = [&] {
            const auto path = "/proc/" + std::to_string(child) + "/task";
            std::unique_ptr<DIR, CloseDir> dir(opendir(path.c_str()));
            if (!dir) return;
            while (auto* ent = readdir(dir.get())) {
                char* end = nullptr;
                const auto tid = strtoul(ent->d_name, &end, 10);
                if (!tid || *end || seen.count(tid)) continue;
                if (rings.size() >= 64) throw std::runtime_error("Thread limit exceeded");
                // A disappearing short-lived thread is a coverage failure,
                // not silently omitted from the profile.
                rings.push_back(std::make_unique<Ring>(tid)); seen.insert(tid);
                std::cerr << "TASK_SAMPLE_OPEN tid=" << tid << '\n';
            }
        };
        discover();
        if (kill(child, SIGCONT)) throw std::runtime_error("Cannot start owned child");
        const auto begin = Clock::now();
        bool maps_saved = false;
        for (;;) {
            if (interrupted || Clock::now() - begin > std::chrono::seconds(600))
                throw std::runtime_error("Sampler interrupted or timed out");
            discover();
            for (auto& r : rings) r->drain(out.get(), samples, lost, throttled);
            if (!maps_saved && Clock::now() - begin > std::chrono::seconds(1)) {
                std::ifstream maps("/proc/" + std::to_string(child) + "/maps");
                std::string text((std::istreambuf_iterator<char>(maps)), {});
                const std::string path = std::string(argv[1]) + ".maps";
                std::unique_ptr<FILE, CloseFile> f(fopen(path.c_str(), "wx"));
                if (text.empty() || !f || fwrite(text.data(), 1, text.size(), f.get()) != text.size())
                    throw std::runtime_error("Cannot save child mappings");
                maps_saved = true;
            }
            if (waitpid(child, &status, WNOHANG) == child) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
        }
        child = -1;
        for (auto& r : rings) { ioctl(r->fd, PERF_EVENT_IOC_DISABLE, 0); r->drain(out.get(), samples, lost, throttled); }
        if (fflush(out.get())) throw std::runtime_error("Sample flush failed");
        const int rc = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        std::cout << "TASK_SAMPLE samples=" << samples << " lost=" << lost << " throttled=" << throttled
                  << " threads=" << rings.size() << " child_returncode=" << rc
                  << " qualified=" << (!rc && samples && !lost && !throttled && maps_saved) << '\n';
        return rc ? rc : (!samples || lost || throttled || !maps_saved ? 3 : 0);
    } catch (const std::exception& e) {
        if (child > 0) { kill(child, SIGKILL); int status; waitpid(child, &status, 0); }
        std::cerr << "TASK_SAMPLE_ERROR " << e.what() << '\n'; return 1;
    }
}
