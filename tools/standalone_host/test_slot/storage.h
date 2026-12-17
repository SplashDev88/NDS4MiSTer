// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#define XXH_INLINE_ALL
#include "../../../third_party/melonDS/src/xxhash/xxhash.h"
#undef XXH_INLINE_ALL

// Private checkpoints are versioned separately from cartridge saves. The
// checksums detect mixups and corrupt files. They do not authenticate files.
namespace slot_sd {
using Bytes = std::vector<uint8_t>;
constexpr size_t Page = 1024;
constexpr size_t Header = 64;
constexpr size_t Size = 0x510400;
// Only transfer pages actually used by the checkpoint handlers. A context
// occupies part of a page. Unwritten bytes must never be exported.
struct Region { unsigned offset, length; };
constexpr Region regions[] = {
    {0,0x4a4000}, {0x4b0000,0x1000}, {0x4c0000,0xc000},
    {0x4d0000,0x10000}, {0x4e0000,0x8000}, {0x500000,Page}, {0x510000,Page}
};
inline uint64_t hash(const void* data,size_t n) { return XXH64(data,n,0); }
inline uint64_t get(const uint8_t* p) {
    uint64_t n;
    memcpy(&n,p,sizeof n);
    return n;
}
inline void put(uint8_t *p,uint64_t n) { memcpy(p,&n,sizeof n); }
inline void check(bool ok,const char *error) {
    if(!ok) throw std::runtime_error(error);
}
inline void scrub(uint8_t *p) {
    // See handler.S. Omit disabled TCM banks and all unused context bytes.
    uint32_t ctrl=0;
    memcpy(&ctrl,p+0x500020,sizeof ctrl);
    if(!(ctrl&0x40000)) memset(p+0x4c0000,0,0x8000);
    if(!(ctrl&0x10000)) memset(p+0x4c8000,0,0x4000);
    for(unsigned cpu:{7,9}){
        auto* ctx=p+(cpu==9 ? 0x500000 : 0x510000);
        if(cpu==9){
            memset(ctx+44,0,4);
            memset(ctx+60,0,0x80-60);
        }else memset(ctx+32,0,0x80-32);
        memset(ctx+0xb0,0,16);
        // ARM7 stores SOUNDCNT at +0xc0. Its high byte includes
        // master enable and routing, so it must survive export.
        // Scroll, edge and clear registers come only from an active mirror.
        unsigned end=cpu==9 ? (ctx[0xc6]==1 ? 0x138 : 0x100) : 0xc2;
        if(cpu==9) memset(ctx+0xc7,0,9);
        memset(ctx+end,0,Page-end);
    }
}
using Key = std::array<uint64_t,5>; // staged size, DDR, tail, kit, cartridge save
inline void seal(Bytes& file,const Key& key) {
    check(file.size()==Header+Size,"State buffer size");
    memcpy(file.data(),"NDS4SD01",8);
    for(unsigned i=0;i<key.size();++i)put(file.data()+8+8*i,key[i]);
    put(file.data()+48,hash(file.data()+Header,Size));
    put(file.data()+56,hash(file.data(),56));
}
inline void verify(const Bytes& file,const Key& key) {
    check(file.size()==Header+Size,"Wrong state size");
    auto p=file.data();
    check(!memcmp(p,"NDS4SD01",8) && get(p+56)==hash(p,56),"Invalid state header");
    check(get(p+8)==key[0] && get(p+16)==key[1] && get(p+24)==key[2],"Different game or ROM");
    check(get(p+32)==key[3],"Different core build");
    check(get(p+40)==key[4],"Game save has changed");
    check(get(p+48)==hash(p+Header,Size),"State file damaged");
}
// Word-oriented wire format for the private slot. File format stays raw.
// Place the stream at the high end of the spare SDRAM so the ARM7 can
// reconstruct it forwards in-place. Never write through D7FFFFC (status).
constexpr unsigned Descriptor=0x7ff000;
struct Upload {
    Bytes data;
    std::array<uint8_t,Page> control{};
};
inline Upload pack(const Bytes& file,unsigned prefix=0) {
    check(prefix<Size && prefix%Page==0,"Invalid cached prefix");
    check(file.size()==Header+Size,"Invalid state length");
    Upload up;
    up.data.reserve(Size-prefix+Page);
    const uint8_t *p=file.data()+Header;
    constexpr size_t words=Size/4;
    auto at=[&](size_t i){uint32_t v;memcpy(&v,p+4*i,4);return v;};
    auto emit=[&](size_t n,size_t distance){
        uint32_t code=(uint32_t(n)<<16)|uint32_t(distance);
        auto pos=up.data.size();up.data.resize(pos+4);
        memcpy(up.data.data()+pos,&code,4);
    };
    std::vector<uint32_t> dict(65536,0);
    size_t literals=prefix/4;
    auto flush=[&](size_t i){
        if(i>literals){
            emit(i-literals,0);
            up.data.insert(up.data.end(),p+literals*4,p+i*4);
        }
        literals=i;
    };
    for(size_t i=prefix/4;i<words;){
        if(i-literals==65535)flush(i);
        const auto hash=(at(i)*2654435761u)>>16;
        const auto j=dict[hash];
        dict[hash]=uint32_t(i);
        if(i>j && i-j<=65535 && i+2<words && at(i)==at(j) &&
           at(i+1)==at(j+1) && at(i+2)==at(j+2)){
            size_t n=3;
            while(n<65535 && i+n<words && at(i+n)==at(j+n))++n;
            flush(i);emit(n,i-j);
            i+=n;literals=i;
        } else ++i;
    }
    flush(words);
    const auto n=up.data.size();
    check(n<=Descriptor-0x200000,"State stream too large");
    uint32_t addr=0x0d000000+Descriptor-uint32_t(n);
    uint32_t sum=XXH32(p,Size,0);
    memcpy(up.control.data(),&addr,4);
    memcpy(up.control.data()+4,&sum,4);
    memcpy(up.control.data()+8,&prefix,4);
    const auto pad=(Page-n%Page)%Page;
    up.data.resize(n+pad);
    memmove(up.data.data()+pad,up.data.data(),n);
    memset(up.data.data(),0,pad);
    return up;
}
struct File {
    int fd;
    explicit File(int fd_) : fd(fd_) {}
    File(const File&)=delete;
    File& operator=(const File&)=delete;
    ~File(){if(fd>=0)close(fd);}
};
inline size_t length(int fd, size_t max) {
    struct stat s{};
    check(fd>=0 && fstat(fd,&s)==0 && S_ISREG(s.st_mode) &&
          s.st_size>=0 && uint64_t(s.st_size)<=max,"Invalid state input");
    return size_t(s.st_size);
}
inline void readAll(int fd, uint8_t* p, size_t n, size_t at=0) {
    for(size_t i=0; i<n;){
        auto r=pread(fd,p+i,n-i,at+i);
        if(r<0 && errno==EINTR)continue;
        check(r>0,"Short state read");
        i+=size_t(r);
    }
}
inline Bytes load(const fs::path& file) {
    File f(open(file.c_str(),O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK));
    check(length(f.fd,Header+Size)==Header+Size,"Wrong state size");
    Bytes buf(Header+Size);
    readAll(f.fd,buf.data(),buf.size());
    return buf;
}
// Only bytes below Prefix are immutable when the first part is ready.
// No header, CPU scratch or TCM pages are used before final validation.
constexpr size_t Prefix=3u<<20;
inline void publish(const fs::path& file,const Bytes& buf,std::future<void> ready={}) {
    // Write to a unique sibling and sync it before replacing a good slot.
    // Never truncate the old state or write through an existing link.
    check(buf.size()==Header+Size,"Wrong checkpoint size");
    auto dir=file.parent_path();
    if(mkdir(dir.c_str(),0755)!=0) check(errno==EEXIST,"Cannot create states folder");
    File parent(open(dir.c_str(),O_DIRECTORY|O_RDONLY|O_CLOEXEC|O_NOFOLLOW));
    check(parent.fd>=0,"Cannot open states folder");
    std::string tmp=file.string()+".tmp.XXXXXX";
    File f(mkostemp(tmp.data(),O_CLOEXEC));
    check(f.fd>=0,"Cannot create SD state");
    try {
        auto part=[&](size_t start,size_t end){
            for(size_t i=start;i<end;){
                auto n=pwrite(f.fd,buf.data()+i,end-i,i);
                if(n<0 && errno==EINTR)continue;
                check(n>0,"SD state write failed");
                i+=size_t(n);
            }
        };
        if(ready.valid()){
            part(Header,Header+Prefix);
            check(fdatasync(f.fd)==0,"Partial state sync failed");
            // A failed transfer breaks the promise. The sibling is then
            // removed and the prior checkpoint remains untouched.
            ready.get();
            part(Header+Prefix,buf.size());
            part(0,Header);
        } else part(0,buf.size());
        check(fsync(f.fd)==0,"State sync failed");
        int rc=close(f.fd);f.fd=-1;
        check(rc==0,"State close failed");
        check(rename(tmp.c_str(),file.c_str())==0,"State rename failed");
    } catch(...){ unlink(tmp.c_str());throw; }
    check(fsync(parent.fd)==0,"State folder sync failed");
}
} // namespace slot_sd
