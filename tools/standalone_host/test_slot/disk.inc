// Included by the private host after the basic slot transport.
fs::path slot_file;
uint64_t slot_bytes=0,slot_tail=0;
std::optional<uint64_t> slot_rom;
bool slot_disk=false, slot_imported=false, slot_exporting=false;

bool slot_pending=false,slot_on_open=false;
// This is a cache, never a restore request. The reader owns only its files.
// The main loop exclusively owns SPI and yields to inputs after each page.
struct Preload {
  std::future<slot_sd::Bytes> reader;
  slot_sd::Bytes data;
  slot_sd::Key key{};
  struct stat id{};
  uint64_t started=0, saved=0;
  unsigned checked=0;
  bool reading=false;
};
std::unique_ptr<Preload> slot_cache;
bool slotSameFile(const Preload& c) const {
  struct stat st{};
  return !lstat(slot_file.c_str(),&st) && S_ISREG(st.st_mode) &&
    st.st_dev==c.id.st_dev && st.st_ino==c.id.st_ino && st.st_size==c.id.st_size &&
    st.st_mtim.tv_sec==c.id.st_mtim.tv_sec && st.st_mtim.tv_nsec==c.id.st_mtim.tv_nsec &&
    st.st_ctim.tv_sec==c.id.st_ctim.tv_sec && st.st_ctim.tv_nsec==c.id.st_ctim.tv_nsec;
}
void slotStartCache() {
  using namespace slot_sd;
  slot_cache.reset();
  if(!slot_disk || slot_owned || slot_cmd || save<0)return;
  try {
    auto c=std::make_unique<Preload>();
    c->started=ms(); c->saved=writes;
    check(!lstat(slot_file.c_str(),&c->id) && S_ISREG(c->id.st_mode)
          && c->id.st_size==Header+Size,"Bad checkpoint size");
    auto cart=std::make_shared<File>(-1);
    cart->fd=fcntl(save,F_DUPFD_CLOEXEC,3);
    check(cart->fd>=0,"Cannot check save");
    c->reader=std::async(std::launch::async,
        [file=slot_file,manifest=fs::path(kit)/"manifest.json",cart,
         rom=slot_rom,size=slot_bytes,tail=slot_tail]{
      auto fileHash=[](int fd,size_t limit) {
        const auto n=length(fd,limit);
        Bytes page(65536);
        XXH64_state_t ctx;
        XXH64_reset(&ctx,0);
        for(size_t i=0;i<n;){
          const auto part=std::min(n-i,page.size());
          readAll(fd,page.data(),part,i);
          XXH64_update(&ctx,page.data(),part);
          i+=part;
        }
        return XXH64_digest(&ctx);
      };
      File build(open(manifest.c_str(),O_RDONLY|O_CLOEXEC|O_NOFOLLOW));
      auto b=slot_sd::load(file);
      // A non-sequential prepared ROM still needs a final fingerprint
      // before F1. Nothing in this worker may map the active cartridge.
      verify(b,{size,rom.value_or(get(b.data()+16)),tail,
                fileHash(build.fd,4u<<20),fileHash(cart->fd,64u<<20)});
      return b;
    });
    slot_cache=std::move(c);
    log("slot cache scheduled");
  }catch(const std::exception& e) {
    log(std::string("slot cache unavailable ")+e.what());
  }
}
bool slotCacheStep() {
  using namespace slot_sd;
  if(!slot_cache || slot_cache->checked==Size)return false;
  auto& c=*slot_cache;
  if(!slot_disk || slot_owned || native_firmware || game.empty() ||
     c.saved!=writes || slot_cmd){slot_cache.reset();return false;}
  if(storage_job || slot_exporting || lid_closed)return false;
  try {
    if(c.reader.valid()){
      if(c.reader.wait_for(std::chrono::milliseconds(0))!=std::future_status::ready)
        return false;
      c.data=c.reader.get();
      for(unsigned i=0;i<c.key.size();++i)c.key[i]=get(c.data.data()+8+i*8);
      check(slotSameFile(c),"Checkpoint replaced");
      check((readSlot()&0xefff)==0xa000,"Slot busy");
      log("slot cache validated");
    }
    slotIOPage(c.checked,c.data.data()+Header+c.checked,!c.reading,c.reading);
    if(c.reading)c.checked+=Page;
    c.reading=!c.reading;
    if(c.checked==Size){
      Bytes().swap(c.data);
      log("slot cache ready "+std::to_string(ms()-c.started)+"ms");
    }
    return true;
  }catch(const std::exception& e){
    slot_cache.reset();
    log(std::string("slot cache discarded ")+e.what());
    return false;
  }
}

void slotCheckFile() {
  slot_cache.reset();
  slot_pending=slot_on_open=false;
  slot_owned=slot_imported=false;
  struct stat st{};
  slot_disk=!slot_file.empty() && lstat(slot_file.c_str(),&st)==0 && S_ISREG(st.st_mode);
}
void slotIdentify(const uint8_t* header,uint64_t size,uint64_t tail,const fs::path& path) {
  slot_bytes=size;
  slot_rom.reset();
  slot_tail=tail;
  char code[5]{};
  for (unsigned i=0;i<4;++i) {
    auto c=header[12+i];
    code[i]=((c>='A'&&c<='Z')||(c>='0'&&c<='9'))?char(c):'_';
  }
  // Use the same basename as the cartridge save. A hack can retain the
  // original header but have its own save. Moving the folder is harmless.
  const auto stem=path.stem().string();
  const auto id=XXH64(stem.data(),stem.size(),slot_sd::hash(header,352));
  char name[52];
  snprintf(name,sizeof(name),"%s-%016llx.state",code,
           static_cast<unsigned long long>(id));
  slot_file=fs::path(kit)/"states"/name;
  slotCheckFile();
}
void slotServiceIO() {
#ifndef STANDALONE_TEST
  for(unsigned i=0;i<4;++i) if(!sector())break;
  beat();
  // The guest has already resumed. Process gameplay reports between pages.
  // Menu actions remain gated until the active file is committed.
  if(slot_exporting) inputs();
#endif
  slot_sd::check(running,"State interrupted");
  slot_sd::check(writes==slot_writes,"Game save has changed");
}
uint64_t slotHashFile(int fd,size_t limit) {
  const auto size=slot_sd::length(fd,limit);
  XXH64_state_t ctx;
  XXH64_reset(&ctx,0);
  slot_sd::Bytes tmp(65536);
  for(size_t i=0;i<size;){
    const auto n=std::min(tmp.size(),size-i);
    slot_sd::readAll(fd,tmp.data(),n,i);
    XXH64_update(&ctx,tmp.data(),n);
    i+=n;
    slotServiceIO();
  }
  return XXH64_digest(&ctx);
}
slot_sd::Key slotKey() {
  // Check the prepared cartridge, including patches, rather than the
  // source path. Only reread DDR if the stream fingerprint was unavailable.
  if (!slot_rom) {
    RomMapping map(slot_bytes);
    const auto bytes=RomLayout::transferSize(slot_bytes);
    XXH64_state_t ctx;
    XXH64_reset(&ctx,0);
    slot_sd::Bytes tmp(65536);
    for(uint64_t pos=0;pos<bytes;) {
      const auto chunk=map.at(pos);
      const size_t n=std::min<uint64_t>(std::min<size_t>(slot_exporting?16384:tmp.size(),chunk.size),bytes-pos);
      memcpy(tmp.data(),chunk.data,n);
      XXH64_update(&ctx,tmp.data(),n);
      pos+=n;
      slotServiceIO();
    }
    slot_rom=XXH64_digest(&ctx);
  }
  slot_sd::File manifest(open((fs::path(kit)/"manifest.json").c_str(),O_RDONLY|O_NOFOLLOW|O_CLOEXEC));
  // The installed manifest pins the RBF, host and renderer.
  return {slot_bytes,*slot_rom,slot_tail,slotHashFile(manifest.fd,4u<<20),slotHashFile(save,64u<<20)};
}
void slotWindow(const std::string& label) {
  osd(false);
  osd_row_valid.fill(false);
  configureMenuGlyphs();
  frame.setTitle("State",8);
  const auto rows=renderLoadingFrame(frame,label,0);
  for(int row=0;row<8;++row)writeRow(row,rows[row]);
  loading_progress=0;
  osd(true,true);
}
void slotIOPage(unsigned at,uint8_t* p,bool importing,bool compare) {
  using slot_sd::check;
  try {
    check(spi.begin(Spi::IO,0x4d)==0x5344,"SD bridge unavailable");
    check(spi.word((importing?0xc000:0x8000)|(at/slot_sd::Page))==0x0100,"SD page rejected");
    for(unsigned j=0;j<slot_sd::Page;j+=2) {
      uint16_t x;
      memcpy(&x,p+j,2);
      auto y=importing?spi.word(x):spi.slotRead();
      if(importing)check(y==0xac01,"SD upload failed");
      else if(compare)check(x==y,"State readback failed");
      else memcpy(p+j,&y,2);
    }
    spi.end();
  }catch(...){spi.end();throw;}
}
void slotTransfer(slot_sd::Bytes& buf,bool importing,bool compare,
                  std::future<void>* task=nullptr,std::promise<void>* ready=nullptr) {
  using namespace slot_sd;
  check(buf.size()==Header+Size,"Wrong state size");
  constexpr unsigned ctx=0x500000,limit=0x4a4000;
  static_assert(Prefix<=limit && Prefix%Page==0);
  const bool capture=!importing && !compare;
  unsigned work=0,skipped=0;
  bool mapped=false;
  std::array<uint32_t,(limit/Page+31)/32> masks{};
  if(capture){
    auto page=buf.data()+Header+ctx;
    slotIOPage(ctx,page,false,false);
    uint32_t tag,expected;
    memcpy(&tag,page+0x170,4);
    memcpy(&expected,page+0x174,4);
    if(tag==0x3150475a){
      memcpy(masks.data(),page+0x180,sizeof masks);
      uint32_t sig=0x5285d903;
      for(uint32_t m:masks) sig=((sig>>5)|(sig<<27))^m;
      if(sig==expected){
        slotIOPage(ctx,page,false,true);
        mapped=true;
      }
    }
  }
  for(auto r:regions) {
    for(unsigned at=r.offset;at<r.offset+r.length;at+=Page) {
      auto p=buf.data()+Header+at;
      if(mapped && at<limit && !(masks[at/Page/32] & (1u<<(31-(at/Page)%32)))){
        memset(p,0,Page);
        ++skipped;
      } else if(!capture || at!=ctx) slotIOPage(at,p,importing,compare);
      if(capture && at+Page==Prefix && task && ready) {
        *task=std::async(std::launch::async,[file=slot_file,&buf,f=ready->get_future()]()mutable {
          publish(file,buf,std::move(f));
        });
      }
      if(!(++work%(slot_exporting?4u:16u))){
        slotServiceIO();
        if(!slot_exporting) updateLoading((compare?Size:0)+at,(compare||importing)?Size*2:Size);
      }
    }
  }
  if(capture) log("slot zero pages "+std::to_string(skipped));
  slotServiceIO();
}
struct SlotEffects {
  uint16_t fades=0;
  uint8_t valid=0;
  std::array<uint32_t,8> scroll{};
  std::array<uint32_t,6> geometry{}; // edge table, clear color and depth/offset
};
SlotEffects slotEffects() {
  SlotEffects v;
#ifdef STANDALONE_TEST
  v.fades=0x0103;
  v.valid=1;
  for(unsigned i=0;i<6;i++)v.geometry[i]=0x45120300+i;
  for(unsigned i=0;i<8;i++)v.scroll[i]=0x00080040+i;
#else
  slot_sd::File f(open("/tmp/nds-standalone/slot-effects",O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW));
  uint32_t e[18]{},seq=0;
  for(unsigned t=0;t<3 && f.fd>=0;t++){
    if(pread(f.fd,e,sizeof e,0)!=sizeof e || !e[0] || e[0]!=e[17] ||
       pread(f.fd,&seq,sizeof seq,0)!=sizeof seq || seq!=e[0]) continue;
    if(e[1]<=1 || e[1]>4194304 || kill(static_cast<pid_t>(e[1]),0)!=0 ||
       (e[2]>>16)!=0x5345 || (e[2]&255)>16 || ((e[2]>>8)&255)>16) break;
    v.fades=uint16_t(e[2]);
    v.valid=1;
    std::copy_n(e+11,6,v.geometry.begin());
    for(unsigned i=0;i<8;i++)v.scroll[i]=e[3+i]&0x01ff01ff;
    break;
  }
  if(!v.valid)log("slot no active display mirror");
#endif
  return v;
}
// Sample renderer state at capture, never at a later OSD opening.
// A warm F1 and a persistent restore must use the same display registers.
void slotCaptureEffects() {
  const auto effects=slotEffects();
  const auto fades=effects.fades;
  log("slot fades "+std::to_string(fades&255)+" "+std::to_string(fades>>8));
  // Both fast and persistent loads must see the same BLDY values.
  // Keep RAM invalid until the updated page has been checked in full.
  constexpr unsigned ctx=0x500000;
  std::array<uint8_t,slot_sd::Page> data{};
  auto page=data.data();
  slotIOPage(ctx,page,false,false);
  memcpy(page+0x100,effects.scroll.data(),32);
  if(effects.valid){
    slot_owned=false;
    memcpy(page+0xc4,&fades,sizeof fades);
    page[0xc6]=effects.valid;
    memcpy(page+0x120,effects.geometry.data(),24);
    slotIOPage(ctx,page,true,false);
    slotIOPage(ctx,page,false,true);
    slotServiceIO();
    slot_owned=true;
  }
}
void slotExport() {
  using namespace slot_sd;
  struct Export {
    bool& flag;
    explicit Export(bool& f):flag(f){flag=true;}
    ~Export(){flag=false;}
  } guard(slot_exporting);
  slotServiceIO();
  const auto key=slotKey();
  Bytes buf(Header+Size);
  log("slot export pages");
  // Construct in this order: on failure release the writer before joining
  // its future, and keep the buffer alive until the writer has finished.
  std::future<void> task;
  std::promise<void> ready;
  slotTransfer(buf,false,false,&task,&ready);
  scrub(buf.data()+Header);
  seal(buf,key);
  slotServiceIO();
  log("slot export sync");
  // A slow card can block fsync for many frames. Only this worker touches
  // the private file. Keep SPI, buttons and the cartridge on the main thread.
  ready.set_value();
  while(task.wait_for(std::chrono::milliseconds(2))!=std::future_status::ready)
    slotServiceIO();
  task.get();
  slotServiceIO();
  slot_disk=true;
  log("slot SD saved "+slot_file.filename().string()+" "+std::to_string(buf.size()));
}
bool slotImport() {
  using namespace slot_sd;
  auto cache=std::move(slot_cache);
  const auto key=slotKey();
  slotServiceIO();
  unsigned prefix=0;
  Bytes buf;
  if(cache && !cache->reader.valid() && cache->saved==writes &&
      slotSameFile(*cache) && cache->key==key) {
    prefix=cache->checked;
    log("slot cache hit "+std::to_string(prefix));
    if(prefix==Size){
      log("slot SD verified "+slot_file.filename().string());
      return true;
    }
    buf=std::move(cache->data);
  }
  slotWindow("Loading state from SD");
  if(buf.empty()){
    if(cache && cache->reader.valid() && slotSameFile(*cache)){
      while(cache->reader.wait_for(std::chrono::milliseconds(2))!=std::future_status::ready)
        slotServiceIO();
      buf=cache->reader.get();
    }else buf=slot_sd::load(slot_file);
    verify(buf,key);
  }
  slotServiceIO();
  auto wire=pack(buf,prefix);
  slotServiceIO();
  log("slot import packed "+std::to_string(wire.data.size()));
  const unsigned at=Descriptor-unsigned(wire.data.size());
  for(unsigned i=0;i<wire.data.size();i+=Page){
    slotIOPage(at+i,wire.data.data()+i,true,false);
    if((i&16383u)==0){
      slotServiceIO();
      updateLoading(i,wire.data.size());
    }
  }
  slotIOPage(Descriptor,wire.control.data(),true,false);
  slotIOPage(Descriptor,wire.control.data(),false,true);
  slotServiceIO();
  updateLoading(1,1);
  log("slot import uploaded");
  return false;
}
void slotFailure(const std::string& error,bool from_menu) {
  osd(false);
  log("slot SD error "+error);
  if(!from_menu && !menu)togglemenu();
  if(menu){
    cursor=SAVE_STATE_CURSOR;
    message=" "+error.substr(0,29);
    dirty=true;
  }
}
void slotFlushOnOpen() {
  slot_on_open=false;
  if (!menu || !slot_pending || sd_policy!=SDPolicy::OnOpen) return;
  if(!slot_owned || slot_imported || slot_writes!=writes || readSlot()!=0xb000) {
    slot_pending=slot_owned=false;
    message=" State no longer valid";
    dirty=true;
    return;
  }
  // Leave the regular menu visible during a deferred write. Immediate
  // exports run after the game resumes and never take ownership of the OSD.
  if (dirty) draw();
  log("slot deferred write started");
  try {
    slotExport();
    slot_pending=false;
  } catch(const std::exception& e) {
    slotFailure(e.what(),true);
    // A card failure can be retried on the next open while RAM is valid.
    if(!slot_owned || writes!=slot_writes) slot_pending=false;
  }
}
