// SPDX-License-Identifier: GPL-3.0-or-later
#include "../GxPacketTrace.h"
#include <fstream>
#include <iostream>
#include <iterator>
using namespace nds4mister::perf;
void expect(bool b){if(!b)throw std::runtime_error("test failed");}
int main() {
 std::uint32_t zero=0;const auto zero_hash=pixel_hash(&zero,1);
 for(unsigned channel=0;channel<3;++channel)for(unsigned bit=0;bit<8;++bit) {
  std::uint32_t pixel=1u<<(8*channel+bit);
  expect((pixel_hash(&pixel,1)!=zero_hash)==(bit<6));
 }
 for(unsigned bit=24;bit<32;++bit){std::uint32_t pixel=1u<<bit;expect(pixel_hash(&pixel,1)==zero_hash);}
 char name[]="/tmp/nds-gxr-test-XXXXXX";int fd=mkstemp(name);expect(fd>=0);close(fd);unlink(name);
 packet::PacketHeader h{};h.magic=packet::Magic;h.version=1;h.header_size=64;h.session=5;h.flags=packet::FlagFrameEnd;h.packet_sequence=h.commit_sequence=1;h.record_count=1;h.payload_bytes=16;
 std::vector<packet::Record> records{{1,0,0}};
 {GxPacketTraceWriter w(name,3,512ull*1024*1024,nds4mister::GraphicsControl::AAOff,3);w.packet(h,records);expect(w.finish(true));}
 {GxPacketTraceReader r(name);TracePicture p{};packet::PacketHeader out{};std::vector<packet::Record> a;expect(r.version==3&&r.graphics_control==nds4mister::GraphicsControl::AAOff&&r.effects==3&&r.profile==3&&r.next(out,a,p)==1&&out.session==5&&a.size()==1);expect(r.next(out,a,p)==0);}
 std::ifstream in(name,std::ios::binary);std::vector<char> raw((std::istreambuf_iterator<char>(in)),{});in.close();
 auto rejects=[&](std::vector<char> bytes){std::ofstream out(name,std::ios::binary|std::ios::trunc);out.write(bytes.data(),bytes.size());out.close();bool threw=false;try{GxPacketTraceReader r(name);TracePicture p{};packet::PacketHeader a{};std::vector<packet::Record> b;while(r.next(a,b,p));}catch(const std::exception&){threw=true;}expect(threw);};
 for(std::size_t n:{0u,31u,32u,63u,100u})rejects({raw.begin(),raw.begin()+n});
 auto corrupt=raw;corrupt[80]^=4;rejects(corrupt);corrupt=raw;corrupt.push_back(0);rejects(corrupt);
 corrupt=raw;corrupt[27]^=0x80;rejects(corrupt);
 corrupt=raw;corrupt[28]=8;rejects(corrupt);
 unlink(name);{GxPacketTraceWriter w(name,0);h.packet_sequence=2;w.packet(h,records);expect(!w.finish(true));}
 {std::ifstream bad(name,std::ios::binary);rejects(std::vector<char>((std::istreambuf_iterator<char>(bad)),{}));}
 unlink(name);
 std::vector<std::uint32_t> pixels(256*192,0x1f003);
 {AsyncGxPacketTraceWriter w(name,3);
  for(unsigned i=1;i<=100;++i){h.packet_sequence=h.commit_sequence=i;w.packet(h,records);}
  w.picture(50,pixels.data(),pixels.data());expect(w.finish(true));expect(w.finish(true));}
 {GxPacketTraceReader r(name);TracePicture p{};packet::PacketHeader a{};std::vector<packet::Record> b;
  for(unsigned i=1;i<=100;++i)expect(r.next(a,b,p)==1&&a.packet_sequence==i);
  expect(r.next(a,b,p)==2&&p.lcd_frame==50&&p.top_hash==pixel_hash(pixels.data(),pixels.size()));expect(r.next(a,b,p)==0);}
 unlink(name);
 {AsyncGxPacketTraceWriter w(name,3,1);h.packet_sequence=h.commit_sequence=1;w.packet(h,records);expect(!w.finish(true)&&w.failure()==1);}
 {std::ifstream bad(name,std::ios::binary);rejects(std::vector<char>((std::istreambuf_iterator<char>(bad)),{}));}
 unlink(name);
 {AsyncGxPacketTraceWriter w(name,3);w.packet(h,records);w.invalidate();expect(!w.finish(true)&&w.failure()==4);}
 {std::ifstream bad(name,std::ios::binary);rejects(std::vector<char>((std::istreambuf_iterator<char>(bad)),{}));}
 unlink(name);
 std::string fifo=std::string(name)+".fifo";expect(::mkfifo(fifo.c_str(),0600)==0);
 std::thread sink([&]{int input=::open(fifo.c_str(),O_RDONLY);expect(input>=0);std::ofstream out(name,std::ios::binary);char b[8192];ssize_t n;while((n=::read(input,b,sizeof(b)))>0)out.write(b,n);close(input);});
 {AsyncGxPacketTraceWriter w(fifo.c_str(),3,1024*1024,nds4mister::GraphicsControl::AAOff,0,true);w.packet(h,records);expect(w.finish(true));}
 sink.join();
 {GxPacketTraceReader r(name);TracePicture p{};packet::PacketHeader a{};std::vector<packet::Record> b;expect(r.next(a,b,p)==1&&r.next(a,b,p)==0);}
 unlink(name);
 std::thread broken([&]{int input=::open(fifo.c_str(),O_RDONLY);expect(input>=0);close(input);});
 {AsyncGxPacketTraceWriter w(fifo.c_str(),3,1024*1024,nds4mister::GraphicsControl::AAOff,0,true);broken.join();w.packet(h,records);expect(!w.finish(true)&&w.failure()==3);}
 unlink(fifo.c_str());
 std::cout<<"GXR_TRACE_PASS RGB18_bits alpha_padding_ignored roundtrip graphics_profile truncation corruption trailing sequence loss async_order async_overflow invalidation FIFO broken_pipe\n";
}
