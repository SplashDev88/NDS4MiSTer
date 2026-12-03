// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "replay/Hybrid3DFramePacket.h"
#include "../src/common/GraphicsControl.h"
#include <array>
#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <vector>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#include <signal.h>

namespace nds4mister::perf {
namespace packet = h3d::frame_packet;
constexpr std::uint32_t TraceMagic = 0x31525847; // GXR1, little endian
inline std::uint64_t trace_hash(const void* input, std::size_t bytes,
    std::uint64_t hash=14695981039346656037ull) {
    const auto* data=static_cast<const unsigned char*>(input);
    for(std::size_t i=0;i<bytes;++i) hash=(hash^data[i])*1099511628211ull;
    return hash;
}
inline std::uint64_t pixel_hash(const std::uint32_t* pixels,std::size_t count) {
    std::uint64_t hash=14695981039346656037ull;
    for(std::size_t i=0;i<count;++i) {
        // Completed HPS pictures use three separate RGB6 byte lanes. The
        // FPGA publisher packs them to RGB18 only afterward. Include all
        // eighteen visible bits, excluding alpha and lane padding.
        const auto p=pixels[i];
        for(unsigned b=0;b<3;++b)hash=(hash^((p>>(8*b))&63))*1099511628211ull;
    }
    return hash;
}
struct TraceBlock {std::uint32_t kind, bytes;std::uint64_t hash;};
static_assert(sizeof(TraceBlock)==16);
struct TracePicture {std::uint64_t lcd_frame,top_hash,bottom_hash;};
inline std::uint32_t graphics_word(nds4mister::GraphicsControl::Settings s) {
    using G=nds4mister::GraphicsControl;
    return s.antiAlias?G::AAOn:s.halfRows?G::HalfRows:s.renderOff?G::RenderOff:
        s.quarter?G::Quarter:s.tiny?G::Tiny:G::AAOff;
}
inline bool valid_graphics_word(std::uint32_t w) {
    using G=nds4mister::GraphicsControl;
    return w==G::AAOn||w==G::AAOff||w==G::HalfRows||w==G::RenderOff||w==G::Quarter||w==G::Tiny;
}
// Capture diagnostics are opt-in and not suitable as native FPS measurements.
// All input packets from reset are retained, including VRAM/palette/2D state.
// Bounded stream I/O avoids unbounded RAM use. Any loss makes the file invalid.
class GxPacketTraceWriter {
    FILE* file_=nullptr;
    std::array<char,524288> buffer_{};
    std::uint64_t limit_,bytes_=32,packets_=0;
    std::uint32_t sequence_=0,session_=0;
    bool failed_=false,finished_=false;
    bool fifo_=false;
    bool write(const void* data,std::size_t count) noexcept {
        if(failed_||!file_||bytes_+count>limit_)return !(failed_=true);
        if(std::fwrite(data,1,count,file_)!=count)return !(failed_=true);
        bytes_+=count;return true;
    }
    void block(std::uint32_t kind,const void* data,std::size_t count) noexcept {
        TraceBlock h{kind,static_cast<std::uint32_t>(count),trace_hash(data,count)};
        write(&h,sizeof(h));write(data,count);
    }
public:
    explicit GxPacketTraceWriter(const char* path,std::uint32_t profile,
                                std::uint64_t limit=512ull*1024*1024,
                                std::uint32_t graphics=nds4mister::GraphicsControl::AAOn,
                                std::uint32_t effects=0,bool fifo=false):limit_(limit),fifo_(fifo) {
        std::uint32_t endian=1;
        if(*reinterpret_cast<unsigned char*>(&endian)!=1)throw std::runtime_error("GXR1 requires little-endian host");
        struct stat before{};
        if(fifo_ && (::lstat(path,&before)||!S_ISFIFO(before.st_mode)||before.st_uid!=geteuid()||(before.st_mode&0777)!=0600))
            throw std::runtime_error("GX FIFO must be a private owned 0600 pipe");
        int fd=::open(path,fifo_?(O_WRONLY|O_CLOEXEC|O_NOFOLLOW):(O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC),0600);
        if(fd<0)throw std::runtime_error("Cannot exclusively create GX trace");
        if(fifo_) {
            struct stat after{};
            if(::fstat(fd,&after)||!S_ISFIFO(after.st_mode)||after.st_dev!=before.st_dev||after.st_ino!=before.st_ino) {
                ::close(fd);throw std::runtime_error("GX FIFO changed while opening");
            }
        }
        file_=::fdopen(fd,"wb");
        if(!file_){::close(fd);throw std::runtime_error("Cannot open GX trace stream");}
        std::setvbuf(file_,buffer_.data(),_IOFBF,buffer_.size());
        const std::array<std::uint32_t,8> header{{TraceMagic,3,32,16,profile,0x01020304,graphics,effects}};
        bytes_=0;write(header.data(),sizeof(header));
    }
    GxPacketTraceWriter(const GxPacketTraceWriter&)=delete;
    ~GxPacketTraceWriter(){finish(false);}
    void packet(const packet::PacketHeader& h,const std::vector<packet::Record>& records) noexcept {
        if(finished_||failed_)return;
        if(h.packet_sequence!=sequence_+1||!h.session||
           (session_&&session_!=h.session)||records.size()!=h.record_count||
           h.payload_bytes!=records.size()*sizeof(packet::Record)) {failed_=true;return;}
        const auto count=sizeof(h)+h.payload_bytes;
        TraceBlock block_header{1,static_cast<std::uint32_t>(count),
            trace_hash(records.data(),h.payload_bytes,trace_hash(&h,sizeof(h)))};
        write(&block_header,sizeof(block_header));write(&h,sizeof(h));write(records.data(),h.payload_bytes);
        sequence_=h.packet_sequence;session_=h.session;++packets_;
    }
    void picture(std::uint32_t frame,const std::uint32_t* top,const std::uint32_t* bottom) noexcept {
        if(finished_||failed_)return;
        TracePicture p{frame,pixel_hash(top,256*192),pixel_hash(bottom,256*192)};
        picture(p);
    }
    void picture(const TracePicture& p) noexcept {
        if(finished_||failed_)return;
        block(2,&p,sizeof(p));
    }
    bool finish(bool clean) noexcept {
        if(finished_)return !failed_;
        finished_=true;
        if(file_) {
            const std::array<std::uint64_t,3> footer{{packets_,sequence_,clean&&!failed_&&packets_?1ull:0ull}};
            // Even a failed capture gets a rejection footer if space permits.
            const bool old=failed_;failed_=false;limit_+=64;
            block(3,footer.data(),sizeof(footer));failed_|=old||!clean||!packets_;
            if(std::fflush(file_)||(!fifo_&&::fsync(::fileno(file_))))failed_=true;
            if(std::fclose(file_))failed_=true;
            file_=nullptr;
        }
        return !failed_;
    }
};

// SD writes must not block the ordered renderer. A bounded queue transfers
// immutable packets to a writer thread. Overflow invalidates the recording;
// it never stalls the game or silently produces a usable partial trace.
class AsyncGxPacketTraceWriter {
    // FIFO mode is diagnostic-only. A failed compressor must return EPIPE,
    // not terminate the renderer. Darwin can deliver pipe signals to another
    // thread, so a thread-local signal mask is insufficient. One recorder is
    // active per service; restore the process disposition after it is closed.
    struct PipeSignalGuard {
        using Handler=void (*)(int);
        Handler prior=SIG_ERR;
        explicit PipeSignalGuard(bool enabled) {if(enabled)prior=::signal(SIGPIPE,SIG_IGN);}
        ~PipeSignalGuard(){if(prior!=SIG_ERR)::signal(SIGPIPE,prior);}
    } pipe_signal_;
    struct Job {
        packet::PacketHeader header{};
        std::vector<packet::Record> records;
        TracePicture picture{};
        bool is_picture=false;
        std::size_t bytes() const {return sizeof(Job)+records.size()*sizeof(packet::Record);}
    };
    GxPacketTraceWriter writer_;
    std::mutex mutex_;
    std::condition_variable wake_;
    std::deque<Job> jobs_;
    std::size_t queued_bytes_=0, queue_limit_, queue_peak_=0;
    bool stop_=false,clean_=false,finished_=false,result_=false;
    std::atomic<bool> failed_{false};
    std::atomic<unsigned> failure_{0};
    std::thread thread_;
    void enqueue(Job&& job) {
        std::lock_guard<std::mutex> lock(mutex_);
        if(stop_||failed_.load())return;
        if(job.bytes()>queue_limit_-queued_bytes_) {failure_.store(1);failed_.store(true);return;}
        queued_bytes_+=job.bytes();queue_peak_=std::max(queue_peak_,queued_bytes_);
        jobs_.push_back(std::move(job));wake_.notify_one();
    }
public:
    AsyncGxPacketTraceWriter(const char* path,unsigned profile,
                            std::size_t queue_limit=64u*1024*1024,
                            std::uint32_t graphics=nds4mister::GraphicsControl::AAOn,
                            std::uint32_t effects=0,bool fifo=false)
        :pipe_signal_(fifo),writer_(path,profile,512ull*1024*1024,graphics,effects,fifo),queue_limit_(queue_limit),thread_([this] {
            for(;;) {
                Job job;
                {
                    std::unique_lock<std::mutex> lock(mutex_);
                    wake_.wait(lock,[this]{return stop_||!jobs_.empty();});
                    if(jobs_.empty())break;
                    queued_bytes_-=jobs_.front().bytes();
                    job=std::move(jobs_.front());jobs_.pop_front();
                }
                if(job.is_picture)writer_.picture(job.picture);
                else writer_.packet(job.header,job.records);
            }
            result_=writer_.finish(clean_&&!failed_.load());
            if(!result_&&!failure_.load())failure_.store(3);
        }) {}
    ~AsyncGxPacketTraceWriter(){finish(false);}
    void packet(const packet::PacketHeader& h,const std::vector<packet::Record>& records) noexcept {
        if(failed_.load())return;
        try {Job job;job.header=h;job.records=records;enqueue(std::move(job));}
        catch(...){failure_.store(2);failed_.store(true);}
    }
    void picture(std::uint32_t frame,const std::uint32_t* top,const std::uint32_t* bottom) noexcept {
        if(failed_.load())return;
        try {
            Job job;job.is_picture=true;
            job.picture={frame,pixel_hash(top,256*192),pixel_hash(bottom,256*192)};
            enqueue(std::move(job));
        }catch(...){failure_.store(2);failed_.store(true);}
    }
    void invalidate() {failure_.store(4);failed_.store(true);}
    unsigned failure() const {return failure_.load();}
    std::size_t queue_peak() const {return queue_peak_;} // read after finish only
    bool finish(bool clean) {
        if(finished_)return result_;
        {std::lock_guard<std::mutex> lock(mutex_);clean_=clean;stop_=true;}
        wake_.notify_one();thread_.join();finished_=true;return result_;
    }
};

class GxPacketTraceReader {
    FILE* file_=nullptr;
    std::uint64_t packets_=0;
    std::uint32_t sequence_=0,session_=0;
    bool ended_=false;
    void read(void* data,std::size_t n) {
        if(std::fread(data,1,n,file_)!=n)throw std::runtime_error("Truncated GX trace");
    }
public:
    std::uint32_t profile=0,version=0,graphics_control=0,effects=0;
    explicit GxPacketTraceReader(const char* path) {
        file_=std::fopen(path,"rb");if(!file_)throw std::runtime_error("Cannot open GX trace");
        try {
            std::array<std::uint32_t,8> h{};read(h.data(),sizeof(h));
            if(h[0]!=TraceMagic||(h[1]<1||h[1]>3)||h[2]!=32||h[3]!=16||h[5]!=0x01020304||(h[4]&~3u)||
               (h[1]==1?(h[6]||h[7]):(!valid_graphics_word(h[6])||(h[7]&~7u))))
                throw std::runtime_error("Unsupported GX trace header/profile");
            profile=h[4];version=h[1];graphics_control=h[6];effects=h[7];
        }catch(...){std::fclose(file_);file_=nullptr;throw;}
    }
    GxPacketTraceReader(const GxPacketTraceReader&)=delete;
    ~GxPacketTraceReader(){if(file_)std::fclose(file_);}
    // 1=packet, 2=live picture oracle, 0=verified clean end.
    unsigned next(packet::PacketHeader& h,std::vector<packet::Record>& records,TracePicture& picture) {
        if(ended_)return 0;
        TraceBlock b{};read(&b,sizeof(b));
        if(b.bytes>packet::HeaderBytes+packet::MaxPayloadBytes)throw std::runtime_error("Oversized GX trace block");
        std::vector<unsigned char> data(b.bytes);read(data.data(),data.size());
        if(trace_hash(data.data(),data.size())!=b.hash)throw std::runtime_error("GX trace checksum mismatch");
        if(b.kind==1) {
            if(data.size()<sizeof(h))throw std::runtime_error("Short GX packet");
            std::memcpy(&h,data.data(),sizeof(h));
            if(h.magic!=packet::Magic||h.version!=packet::Version||h.header_size!=sizeof(h)||
               !h.session||(session_&&h.session!=session_)||h.packet_sequence!=sequence_+1||
               h.commit_sequence!=h.packet_sequence||h.session_reserved||h.packet_sequence_reserved||
               h.record_count>packet::MaxRecordCount||h.payload_bytes!=h.record_count*sizeof(packet::Record)||
               data.size()!=sizeof(h)+h.payload_bytes||
               (h.flags!=packet::FlagContinuation&&h.flags!=packet::FlagFrameEnd))
                throw std::runtime_error("Invalid GX packet identity/sequence/size");
            session_=h.session;sequence_=h.packet_sequence;++packets_;
            records.resize(h.record_count);std::memcpy(records.data(),data.data()+sizeof(h),h.payload_bytes);return 1;
        }
        if(b.kind==2) {
            if(data.size()!=sizeof(picture)||!packets_)throw std::runtime_error("Invalid GX picture oracle");
            std::memcpy(&picture,data.data(),sizeof(picture));return 2;
        }
        if(b.kind==3) {
            std::array<std::uint64_t,3> f{};
            if(data.size()!=sizeof(f))throw std::runtime_error("Invalid GX footer");
            std::memcpy(f.data(),data.data(),sizeof(f));
            if(!packets_||f[0]!=packets_||f[1]!=sequence_||f[2]!=1||std::fgetc(file_)!=EOF||std::ferror(file_))
                throw std::runtime_error("Incomplete/failed GX trace");
            ended_=true;return 0;
        }
        throw std::runtime_error("Unknown GX trace block");
    }
};
} // namespace nds4mister::perf
