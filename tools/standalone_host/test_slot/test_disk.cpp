// SPDX-License-Identifier: GPL-3.0-only
#define STANDALONE_TEST
#define main standalone_unused_main
#include "../host.cpp"
#undef main
#include <cassert>
#include <sys/wait.h>
#include <sys/resource.h>
#include <iostream>
struct HostTest {
  static void run(const fs::path& dir,bool capture) {
    using namespace slot_sd;
    // Only the two saved mixer bytes at +0xc0 may survive.
    {
      Bytes scratch(Size, 0xff);
      scratch[0x5100c0] = 0x72;
      scratch[0x5100c1] = 0xb0;
      scrub(scratch.data());
      assert(scratch[0x5100c0] == 0x72 && scratch[0x5100c1] == 0xb0);
      for (unsigned i=0xc2;i<Page;++i) assert(scratch[0x510000+i] == 0);
      std::cout << "PASS ARM7 mixer enable, routing and gain through SD scrub" << std::endl;
    }
    const auto kit=dir/"kit", sd=dir/"sd";
    fs::create_directories(kit/"inputs");
    fs::create_directories(sd/"config/inputs");
    const auto manifest=kit/"manifest.json",cartridge=sd/"fixture.sav";
    if(capture){
      std::ofstream(manifest)<<"mock build";
      std::ofstream(cartridge)<<"cartridge save";
    }
    Host h(kit.string(),(sd/"games/NDS").string(),sd);
    h.save=open(cartridge.c_str(),O_RDWR|O_CLOEXEC);
    assert(h.save>=0);
    h.game="fixture.nds";h.native_firmware=false;h.menu=false;
    h.independent_outputs_supported=true;
    std::array<uint8_t,352> header{};
    memcpy(header.data()+12,"TST1",4);
    h.slotIdentify(header.data(),131072,670,h.game);
    const auto file=h.slot_file;
    assert(file.parent_path()==kit/"states");
    assert(h.slot_disk!=capture && !h.slot_owned);
    h.slotIdentify(header.data(),131072,670,"/games/fixture No Touch.nds");
    assert(!h.slot_disk && h.slot_file!=file);
    h.slotIdentify(header.data(),131072,670,"/different/folder/fixture.nds");
    assert(h.slot_disk!=capture && h.slot_file==file);
    uint16_t state=0xa000;
    Bytes fpga(8u<<20);
    uint32_t base=0,reads=0,writes=0;
    bool put=false,fail_readback=false,failed=false;
    unsigned windows=0, exportOSD=0;
    h.spi.response=[&](uint32_t select,uint16_t cmd,size_t n,uint16_t v)->uint16_t{
      if (!n && (select & Spi::OSD)) {
        if(cmd==0x45 || cmd==0x49) ++windows;
        if(h.slot_exporting) ++exportOSD;
      }
      if(select!=Spi::IO)return 0;
      if(cmd==2 && n==2 && state==0xa9aa && !v)state=0xa000;
      if(cmd==0x45)return n==0?0x4657:n==4?state:0;
      if(cmd!=0x4d)return 0;
      if(!n)return 0x5344;
      if(n==1){
        assert((v&0xa000)==0x8000);
        base=(v&0x1fff)*Page;put=v&0x4000;
        assert(base+Page<=fpga.size());
        return 0x0100;
      }
      assert(n<=513);
      if(put){memcpy(fpga.data()+base,&v,2);base+=2;++writes;return 0xac01;}
      uint16_t d;
      memcpy(&d,fpga.data()+base,2);base+=2;++reads;
      if(fail_readback && base==Descriptor+6){failed=true;d^=1;}
      return d;
    };
    auto fill=[&](uint8_t x){
      std::fill(fpga.begin(),fpga.end(),0);
      for(auto range:regions)for(size_t j=0;j<range.length;++j)
        fpga[range.offset+j]=uint8_t(x+(range.offset>>10)+17*j+j/37);
    };
    auto fresh=[&](){
      h.menu=false;h.slotCheckFile();state=0xa000;
      assert(h.slot_disk && !h.slot_owned);
    };
    if(capture){
      fill(27);
      // Encode the ARM9 nonzero map, including partial final group. Check
      // the optimized capture against a complete read when its checksum fails.
      std::array<uint32_t,149> m{};
      for(auto page:{0,31,32,4095,4096,4751}) memset(fpga.data()+page*Page,0,Page);
      for(unsigned i=0;i<4752;i++){
        auto p=fpga.data()+i*Page;
        if(std::any_of(p,p+Page,[](auto v){return v!=0;}))m[i/32]|=1u<<(31-i%32);
      }
      uint32_t sig=0x5285d903,tag=0x3150475a;
      for(auto v:m)sig=((sig>>5)|(sig<<27))^v;
      memcpy(fpga.data()+0x500170,&tag,4);
      memcpy(fpga.data()+0x500174,&sig,4);
      memcpy(fpga.data()+0x500180,m.data(),sizeof m);
      Bytes scratch(Header+Size);
      memset(scratch.data()+Header,255,0x4a4000);
      h.slotTransfer(scratch,false,false);
      assert(!memcmp(scratch.data()+Header,fpga.data(),Size));
      auto pruned=reads;
      reads=0;
      fpga[0x500180]^=1;
      h.slotTransfer(scratch,false,false);
      assert(!memcmp(scratch.data()+Header,fpga.data(),Size));
      assert(reads==pruned+5*Page/2);
      fpga[0x500180]^=1;
      h.slotBegin(1);
      assert(h.slot_cmd==1);
      state=0xb1aa;h.serviceSlot();
      assert(h.slot_owned && h.slot_disk && !h.slot_cmd && writes==Page/2 && reads);
      assert(!windows && !exportOSD && !h.video_osd_visible && !h.menu);
      assert(fpga[0x5000c4]==3 && fpga[0x5000c5]==1);
      assert(fpga[0x5000c6]==1);
      for(unsigned i=0;i<6;i++) {
        uint32_t value=0;
        memcpy(&value,fpga.data()+0x500120+i*4,4);
        assert(value==0x45120300+i);
      }
      for(unsigned i=0;i<8;i++)assert(fpga[0x500100+4*i]==0x40+i);
      auto buf=slot_sd::load(file);
      verify(buf,h.slotKey());
      scrub(fpga.data());
      assert(!memcmp(buf.data()+Header,fpga.data(),Size));
      state=0xb000;auto n=reads;h.slotBegin(2);
      assert(h.slot_cmd==2 && reads==n && writes==Page/2);
      state=0xb2aa;h.serviceSlot();
      // Simulate an interrupted replacement. The original state must survive.
      std::future<void> writer;
      {
        std::promise<void> ready;
        writer=std::async(std::launch::async,[&file,&buf,f=ready.get_future()]()mutable{
          publish(file,buf,std::move(f));
        });
      }
      try{writer.get();assert(false);}catch(const std::future_error&){}
      assert(slot_sd::load(file)==buf);
      struct rlimit old{},lim{};
      assert(getrlimit(RLIMIT_FSIZE,&old)==0);
      lim=old;lim.rlim_cur=1024;
      signal(SIGXFSZ,SIG_IGN);
      assert(setrlimit(RLIMIT_FSIZE,&lim)==0);
      try{publish(file,Bytes(buf.size(),0xa5));assert(false);}catch(const std::exception&){}
      assert(setrlimit(RLIMIT_FSIZE,&old)==0);
      assert(slot_sd::load(file)==buf);
      assert(std::distance(fs::directory_iterator(file.parent_path()),fs::directory_iterator{})==1);
      // A RAM-only capture leaves the previous disk slot untouched.
      h.sd_policy=Host::SDPolicy::Off;state=0xb000;fill(88);
      h.slotBegin(1);state=0xb1aa;h.serviceSlot();
      assert(h.slot_owned && !h.slot_pending && slot_sd::load(file)==buf);
      state=0xb000;h.togglemenu();h.slotFlushOnOpen();
      assert(h.menu && slot_sd::load(file)==buf);
      h.sd_policy=Host::SDPolicy::OnOpen;
      h.slotBegin(1,true);state=0xb1aa;h.serviceSlot();
      assert(!h.menu && h.slot_owned && h.slot_pending && !h.slot_on_open);
      assert(slot_sd::load(file)==buf);
      // A second hotkey capture replaces pending RAM, never the disk slot.
      state=0xb000;fill(101);h.slotBegin(1); state=0xb1aa;h.serviceSlot();
      assert(!h.menu && h.slot_pending && !h.slot_on_open);
      assert(slot_sd::load(file)==buf);
      state=0xb000;h.togglemenu();assert(h.slot_on_open);
      h.loading_progress=-1;
      h.slotFlushOnOpen();assert(!h.slot_pending && !h.slot_on_open && h.menu);
      assert(!windows && !exportOSD && h.video_osd_visible && h.loading_progress==-1);
      assert(!h.dirty && h.message.empty());
      auto newer=slot_sd::load(file);verify(newer,h.slotKey());assert(newer!=buf);
      scrub(fpga.data());assert(!memcmp(newer.data()+Header,fpga.data(),Size));
      auto prev=reads;h.togglemenu();h.togglemenu();h.slotFlushOnOpen();assert(reads==prev);
      h.togglemenu();h.slotBegin(1);state=0xb1aa;h.serviceSlot();
      ++h.writes;h.togglemenu();h.slotFlushOnOpen();assert(!h.slot_pending && !h.slot_owned);
      assert(slot_sd::load(file)==newer);
      // Fail the SD write without losing RAM or replacing the previous state.
      h.togglemenu();h.sd_policy=Host::SDPolicy::Immediately;
      state=0xb000;fill(76);h.slotBegin(1);
      fs::rename(manifest,kit/"hidden.json");
      state=0xb1aa;h.serviceSlot();
      fs::rename(kit/"hidden.json",manifest);
      assert(h.menu && h.slot_owned && !h.message.empty() && !h.slot_exporting);
      assert(slot_sd::load(file)==newer && !windows && !exportOSD);
      puts("PASS silent immediate and deferred exports, regular menu and visible SD errors");
      publish(file,buf);
      puts("PASS RAM only, deferred latest capture, single write, invalidation, original disk slot");
      puts("PASS SD capture, warm load, interrupted replacement and sanitized payload");
      return;
    }
    auto valid=slot_sd::load(file);
    auto reject=[&](){
      fresh();
      const auto prior=writes;
      h.slotBegin(2);
      assert(!h.slot_cmd && !h.slot_owned && writes==prior && h.menu && !h.message.empty());
    };
    auto corrupted=valid;
    for(auto off : {0, 12, 57, 70, 4096, int(valid.size()-1)}){
      corrupted[off]^=128;
      publish(file,corrupted);
      reject();
      corrupted[off]^=128;
    }
    fs::resize_file(file,171);reject();publish(file,valid);
    std::ofstream(manifest)<<"changed";reject();std::ofstream(manifest)<<"mock build";
    assert(pwrite(h.save,"X",1,1)==1);reject();
    assert(pwrite(h.save,"a",1,1)==1);
    auto old=h.slot_rom;
    assert(old.has_value());
    h.slot_rom=*old+1;reject();h.slot_rom=old;
    ++h.slot_tail;reject();--h.slot_tail;
    header[12]='U';
    h.slotIdentify(header.data(),131072,670,h.game);
    assert(!h.slot_disk && h.slot_file!=file);
    header[12]='T';
    h.slotIdentify(header.data(),131072,670,h.game);
    auto cache=[&](unsigned length){
      fresh();h.slotStartCache();
      assert(h.slot_cache && h.slot_cache->reader.valid());
      h.slot_cache->reader.wait();
      for(unsigned i=0;i<length/Page*2u;++i)assert(h.slotCacheStep());
      assert(h.slot_cache && h.slot_cache->checked==length);
      assert(!h.slot_owned && !h.slot_cmd && !h.slot_imported);
      assert(!memcmp(fpga.data(),valid.data()+Header,length));
    };
    // During cartridge boot, copy and verify in small steps without booting
    // into the state. A full cache hit must never upload the same file again.
    cache(Size);
    assert(!h.slotCacheStep() && h.slot_cache->data.empty());
    auto seen=writes;auto got=reads;
    h.slotBegin(2);
    assert(h.slot_cmd==8 && h.slot_owned && h.slot_imported && !h.slot_cache);
    assert(writes==seen && reads==got);
    state=0xa8aa;h.serviceSlot();
    cache(Page*9);
    assert(h.slotCacheStep()); // one more page written but not verified
    h.slotBegin(2);
    assert(h.slot_cmd==9 && !h.slot_owned && !h.slot_cache);
    assert(get(fpga.data()+Descriptor+8)==Page*9);
    state=0xa9aa;h.serviceSlot();assert(h.slot_cmd==8);
    state=0xa8aa;h.serviceSlot();
    cache(Page*3);
    seen=writes;++h.writes;
    assert(!h.slotCacheStep() && !h.slot_cache && writes==seen);
    cache(Page*3);h.slotBegin(1);
    assert(!h.slot_cache && h.slot_cmd==1);
    state=0xa1ee;h.serviceSlot();
    cache(Page);h.slotCheckFile();assert(!h.slot_cache);
    cache(Page);assert(h.slotCacheStep());fpga[Page+48]^=4;
    assert(!h.slotCacheStep() && !h.slot_cache && !h.slot_cmd && !h.slot_owned);
    cache(Size);
    seen=writes;std::ofstream(manifest)<<"other";
    h.slotBegin(2);assert(!h.slot_cmd && !h.slot_owned && writes==seen);
    std::ofstream(manifest)<<"mock build";
    cache(Size);
    seen=writes;auto bad=valid;bad[800]^=1;
    publish(file,bad);h.slotBegin(2);
    assert(!h.slot_cmd && !h.slot_owned && writes==seen);
    fresh();h.slotStartCache();
    assert(h.slot_cache);
    h.slot_cache->reader.wait();
    assert(!h.slotCacheStep() && !h.slot_cache && writes==seen && !h.slot_owned);
    publish(file,valid);
    puts("PASS startup cache, partial hit, no implicit restore, cancellation, bad readback, rebuilt kit and replaced file");
    fresh();fail_readback=true;h.slotBegin(2);
    assert(failed && h.menu && !h.slot_cmd && !h.slot_owned);
    fail_readback=false;fresh();
    h.menu=true;h.cursor=Host::LOAD_STATE_CURSOR;
    assert(h.stateSelectable(h.cursor));
    h.slotBegin(2,true);
    assert(h.slot_cmd==9 && !h.menu && h.lastjoy==0x90000 && !h.slot_imported && !h.slot_owned);
    state=0xa9ee;h.serviceSlot();
    assert(!h.slot_owned && !h.slot_cmd && !h.slot_imported && h.menu);
    fresh();h.slotBegin(2);
    auto wire=pack(valid);
    assert(!memcmp(fpga.data()+Descriptor-wire.data.size(),wire.data.data(),wire.data.size()));
    assert(!memcmp(fpga.data()+Descriptor,wire.control.data(),Page));
    state=0xa9aa;h.serviceSlot();
    assert(h.slot_cmd==8 && !h.menu && h.lastjoy==0x80000 && h.slot_imported);
    state=0xa8aa;h.serviceSlot();
    assert(h.slot_owned && !h.slot_cmd && !h.lastjoy);
    state=0xa000;auto before=writes;h.slotBegin(2);assert(h.slot_cmd==8 && writes==before);
    state=0xa8aa;h.serviceSlot();
    assert(h.slot_owned && !h.slot_cmd && h.slot_disk);
    assert(slot_sd::load(file)==valid);
    puts("PASS SD cold import, readback rejection, checksum, truncation, build, ROM, save and repeated load");
  }
};
int main(){
  char dir[]="/tmp/nds-test-sd-XXXXXX";
  assert(mkdtemp(dir));
  fflush(stdout);
  auto pid=fork();assert(pid>=0);
  if(!pid){HostTest::run(dir,true);return 0;}
  int status=0;assert(waitpid(pid,&status,0)==pid && WIFEXITED(status) && !WEXITSTATUS(status));
  HostTest::run(dir,false);
  fs::remove_all(dir);
}
