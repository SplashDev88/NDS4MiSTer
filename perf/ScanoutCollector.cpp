// SPDX-License-Identifier: GPL-3.0-or-later
// Read-only physical scanout recorder. This does NOT infer game-logic IDs or
// issue a native-FPS qualification. See SCANOUT.md for the missing gates.
#include "ScanoutRecord.h"
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace nds4mister::perf;
static std::uint64_t monotonic_ns() {
    timespec ts{};
    if(clock_gettime(CLOCK_MONOTONIC,&ts)) throw std::runtime_error("clock_gettime failed");
    return std::uint64_t(ts.tv_sec)*1000000000+ts.tv_nsec;
}
class Mapping {
public:
    volatile std::uint32_t* words=nullptr;
    explicit Mapping(const char* fixture) {
        const int fd=open(fixture?fixture:"/dev/mem",O_RDONLY|O_SYNC|O_CLOEXEC);
        if(fd<0) throw std::runtime_error(std::string("open memory: ")+std::strerror(errno));
        struct stat st{};
        if(fixture && (fstat(fd,&st) || !S_ISREG(st.st_mode) || st.st_size<off_t(ScanoutMappingBytes))) {
            close(fd);throw std::runtime_error("fixture must contain the full mapped ring");
        }
        void* p=mmap(nullptr,ScanoutMappingBytes,PROT_READ,MAP_SHARED,fd,fixture?0:0x3fc00000);
        const int saved=errno;close(fd);
        if(p==MAP_FAILED) throw std::runtime_error(std::string("map memory: ")+std::strerror(saved));
        words=static_cast<volatile std::uint32_t*>(p);
    }
    ~Mapping(){ if(words) munmap(const_cast<std::uint32_t*>(words),ScanoutMappingBytes); }
    Mapping(const Mapping&)=delete;
    Mapping& operator=(const Mapping&)=delete;
    std::uint64_t commit(std::size_t base) const {
        const std::uint32_t lo=words[base+14],hi=words[base+15];
        return std::uint64_t(lo)|(std::uint64_t(hi)<<32);
    }
    std::vector<ScanoutRecord> records(std::uint32_t session) const {
        std::vector<ScanoutRecord> out;
        out.reserve(ScanoutSlots);
        for(std::size_t slot=0;slot<ScanoutSlots;++slot) {
            const auto base=ScanoutRingOffset/4+slot*16;
            const auto before=commit(base);
            if(!std::uint32_t(before) || (before>>32)!=session) continue;
            std::atomic_thread_fence(std::memory_order_seq_cst);
            std::array<std::uint32_t,14> payload{};
            for(std::size_t i=0;i<payload.size();++i) payload[i]=words[base+i];
            std::atomic_thread_fence(std::memory_order_seq_cst);
            const auto after=commit(base);
            ScanoutRecord record{};
            if(decode_scanout(payload,before,after,session,slot,record)) out.push_back(record);
        }
        std::sort(out.begin(),out.end(),[](const auto& a,const auto& b){return a.sequence<b.sequence;});
        return out;
    }
};
int main(int argc,char** argv) {
    try {
        if(argc!=3 && argc!=5) throw std::runtime_error("usage: nds_scanout_collector SECONDS NEW.csv [--fixture MEMORY]");
        if(argc==5 && std::string(argv[3])!="--fixture") throw std::runtime_error("unknown option");
        std::size_t parsed=0;const auto seconds=std::stoul(argv[1],&parsed);
        if(parsed!=std::strlen(argv[1]) || seconds<1 || seconds>600) throw std::runtime_error("duration must be 1..600 seconds");
        const char* fixture=argc==5?argv[4]:nullptr;
        Mapping mapping(fixture);
        const auto* const m=mapping.words;
        const auto session=m[2];
        auto check_session=[&] {
            if(m[0]!=0x31443348 || !session || m[2]!=session || m[3]!=0 ||
               m[10]!=2 || m[11]!=session || m[28]!=session || m[29]!=0)
                throw std::runtime_error("not a ready, unchanged H3D packet session");
        };
        check_session();
        const int fd=open(argv[2],O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC,0600);
        if(fd<0) throw std::runtime_error(std::string("create new CSV: ")+std::strerror(errno));
        FILE* raw=fdopen(fd,"w");
        if(!raw){close(fd);throw std::runtime_error("fdopen CSV failed");}
        const auto close_file=[](FILE* file){std::fclose(file);};
        std::unique_ptr<FILE,decltype(close_file)> output(raw,close_file);
        if(std::fprintf(raw,"origin,session,sequence,video_cycles,host_monotonic_ns,top_crc64,bottom_crc64,top_pixels,bottom_pixels,invalid_pixels,dropped_snapshots,metadata,protocol_error,sequence_gap\n")<0)
            throw std::runtime_error("write CSV header failed");
        const auto started=monotonic_ns();
        const auto deadline=started+seconds*1000000000ULL;
        auto last_progress=started;
        std::uint32_t last_sequence=0;
        std::uint64_t last_cycles=0,count=0;
        bool anchored=false,loss=false;
        while(monotonic_ns()<deadline) {
            check_session();
            const auto records=mapping.records(session);
            check_session();
            if(!anchored && !records.empty()) {
                // Existing DDR records predate this collection. Start with
                // the newest anchor; do not claim their elapsed wall time.
                last_sequence=records.back().sequence;last_cycles=records.back().cycles;
                anchored=true;last_progress=monotonic_ns();
            } else if(anchored) for(const auto& r:records) {
                if(r.sequence<=last_sequence) continue;
                if(r.cycles<=last_cycles) throw std::runtime_error("scanout clock reversed or reset");
                const auto gap=r.sequence-last_sequence-1;
                loss=loss || gap || r.dropped || r.protocol_error;
                if(std::fprintf(raw,"%s,%u,%u,%llu,%llu,%016llx,%016llx,%u,%u,%u,%u,%u,%u,%u\n",
                    fixture?"fixture":"fpga_scanout_crc64_v1",session,r.sequence,
                    static_cast<unsigned long long>(r.cycles),
                    static_cast<unsigned long long>(monotonic_ns()),
                    static_cast<unsigned long long>(r.top_crc),static_cast<unsigned long long>(r.bottom_crc),
                    r.top_pixels,r.bottom_pixels,r.invalid_pixels,r.dropped,r.metadata,
                    unsigned(r.protocol_error),gap)<0) throw std::runtime_error("write CSV failed");
                last_sequence=r.sequence;last_cycles=r.cycles;last_progress=monotonic_ns();++count;
            }
            if(fflush(raw)) throw std::runtime_error("flush CSV failed");
            if(monotonic_ns()-last_progress>2000000000ULL) throw std::runtime_error("no scanout progress for two seconds");
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        if(!count) throw std::runtime_error("no new physical VBlank records");
        std::fprintf(stderr,"scanout_records=%llu loss_or_protocol_error=%d origin=%s native_fps_qualified=0\n",
            static_cast<unsigned long long>(count),int(loss),fixture?"fixture":"hardware");
        if(fflush(raw) || fsync(fd)) throw std::runtime_error("persist CSV failed");
        return loss?2:0;
    } catch(const std::exception& e) {
        std::fprintf(stderr,"scanout collection failed: %s; native_fps_qualified=0\n",e.what());
        return 1;
    }
}
