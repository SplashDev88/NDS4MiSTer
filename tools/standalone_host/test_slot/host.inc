// SPDX-License-Identifier: GPL-3.0-only
// Direct boot test checkpoints. No polling or transfers at idle.
uint8_t slot_cmd = 0;
uint16_t slot_prev = 0;
uint64_t slot_irq_started = 0, slot_started = 0, slot_writes = 0;
bool slot_owned = false, slot_committed = false, slot_warned = false;
bool slot_from_menu = false;
int slot_fd = -1;
std::string slot_path;

// Share a single generation-tagged display request with the renderer.
// Only the first 48 bytes of slot-effects are part of the fade mirror.
struct SlotDisplayGuard {
  uint32_t* mapping=nullptr;
  uint32_t token=0;
  void finish(bool ok) noexcept {
    if(!mapping) return;
    __atomic_store_n(mapping+12,token & (ok ? ~1u : ~3u),__ATOMIC_RELEASE);
    munmap(mapping,52);
    mapping=nullptr;
  }
  ~SlotDisplayGuard() {finish(false);}
  bool start(bool restore) {
    finish(false);
#ifdef STANDALONE_TEST
    (void)restore;
    return true;
#else
    slot_sd::File f(open("/tmp/nds-standalone/slot-effects",O_RDWR|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW));
    struct stat st{};
    if(f.fd<0 || fstat(f.fd,&st)!=0 || !S_ISREG(st.st_mode) || st.st_size!=52 ||
       st.st_uid!=geteuid())return false;
    void* m=mmap(nullptr,52,PROT_READ|PROT_WRITE,MAP_SHARED,f.fd,0);
    if(m==MAP_FAILED)return false;
    mapping=static_cast<uint32_t*>(m);
    const uint32_t prior=__atomic_load_n(mapping+12,__ATOMIC_ACQUIRE);
    token=(uint32_t(getpid())<<3) | ((prior^4u)&4u) | (restore ? 3u : 1u);
    __atomic_store_n(mapping+12,token,__ATOMIC_RELEASE);
    return true;
#endif
  }
} slot_display;

void openSlot() {
  std::string path = "/tmp/nds-standalone/test-slot." + std::to_string(getpid());
  if (mkfifo(path.c_str(),0600) != 0) return;
  slot_fd = open(path.c_str(), O_RDWR | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW);
  if (slot_fd < 0) { unlink(path.c_str()); return; }
  slot_path = path;
  log("slot pipe " + path);
}
void closeSlot() {
  if (slot_fd < 0) return;
  close(slot_fd);
  slot_fd = -1;
  unlink(slot_path.c_str());
}
uint16_t readSlot() {
  // The fourth response extends the existing read-only firmware query.
  try {
    const auto ack = spi.begin(Spi::IO,0x45);
    spi.word(0); spi.word(0); spi.word(0);
    const auto state = spi.word(0);
    spi.end();
    return ack == 0x4657 ? state : 0;
  } catch (...) { spi.end(); throw; }
}
#include "disk.inc"
void slotBegin(uint8_t cmd, bool from_menu = false) {
  if (cmd!=1 && cmd!=2 && cmd!=3 && cmd!=5 && cmd!=6) return;
  if (menu != from_menu || mapping_step >= 0 || storage_job || lid_closed || native_firmware ||
      game.empty() || slot_cmd) { log("slot refused not idle in game"); return; }
  const uint16_t s = readSlot();
  if ((s & 0xefff) != 0xa000 || readSlot()!=s) {
    if (from_menu) { message = " State unavailable. Retry."; dirty = true; }
    log("slot refused status " + std::to_string(s)); return;
  }
  slot_started=ms();
  slot_writes=writes;
  bool from_disk=cmd==2 && !slot_owned && slot_disk;
  if(from_disk) {
    try {
      const bool cached=slotImport();
      slot_sd::check(readSlot()==s,"Game changed during load");
      slot_imported=slot_owned=cached;
      from_disk=!cached;
      osd(false);
    } catch(const std::exception& e) {
      slot_imported=slot_owned=false;
      slotFailure(e.what(),from_menu);
      log("slot refused SD checkpoint");
      return;
    }
  }
  if (!from_disk && cmd==2 && (!slot_owned || (!(s & 0x1000) && !slot_imported))) {
    slot_owned=false;
    if (from_menu) { message = " No saved state"; cursor = SAVE_STATE_CURSOR; dirty = true; }
    log("slot refused no valid checkpoint"); return;
  }
  slot_from_menu=from_menu;
  slot_cmd=from_disk ? 9 : (cmd==2 && slot_imported) ? 8 : cmd;
  slot_irq_started=ms();
  slot_committed=slot_warned=false;
  slot_prev=0;
  if (cmd==1) slot_cache.reset();
  if (cmd==1) slot_pending=slot_on_open=slot_imported=slot_owned=false;
  if ((cmd==1 || cmd==2) && !from_disk)
    log(slot_display.start(cmd==2) ? "slot display protected" : "slot display unavailable");
  // Latch the command with neutral controls before the OSD releases pause.
  if (from_menu) {
    log(cmd == 1 ? "menu Save state" : "menu Load state");
    togglemenu();
  } else joy(0);
  log("slot begin " + std::to_string(cmd));
}
void slotFinish(bool ok) {
  const bool unpack=slot_cmd==9;
  const auto cmd=slot_cmd==8 || unpack ? 2 : slot_cmd;
  slot_cmd=0;
  joy(0);
  if (writes!=slot_writes) ok=false;
  if (unpack) {
    // Command 9 may touch only the private staging memory. Wait for the
    // request to clear before requesting the usual command 8 restore.
    if (ok) {
      const auto deadline=ms()+100;
      for(;;) {
        const auto s=readSlot();
        if((s&0xefff)==0xa000 && readSlot()==s) break;
        if(ms()>=deadline){ok=false;break;}
      }
    }
    if (ok) {
      log("slot SD verified "+slot_file.filename().string());
      slot_imported=slot_owned=true;
      slot_prev=0;
      slot_committed=slot_warned=false;
      slot_irq_started=ms();
      slot_cmd=8;
      log(slot_display.start(true) ? "slot display protected" : "slot display unavailable");
      joy(0);
      return;
    }
    slot_imported=slot_owned=slot_pending=false;
    slotFailure("State verification failed",false);
    log("slot failed 2 verification");
    slot_from_menu=false;
    return;
  }
  // The CPU handlers have returned. Keep presentation independent of
  // the SD write so play can resume during the background transfer.
  slot_display.finish(ok);
  if (!ok || cmd==1) slot_owned=ok;
  if (!ok) slot_pending=slot_on_open=slot_imported=false;
  if (ok && cmd==1 && !slot_file.empty()) {
    try {
      slotCaptureEffects();
      if(sd_policy==SDPolicy::Immediately) {
        slotExport();
        osd(false);
      } else {
        slot_pending=(sd_policy==SDPolicy::OnOpen);
        log(slot_pending ? "slot pending next OSD" : "slot RAM only");
      }
    } catch(const std::exception& e) {
      // A capture succeeded in SDRAM even if no new file could be committed.
      slotFailure(e.what(),false);
      log("slot failed 1 SD");
      slot_from_menu=false;
      return;
    }
  }
  log(std::string(ok ? "slot done " : "slot failed ") +
      std::to_string(cmd) + " " + std::to_string(ms()-slot_started) + "ms");
  if (slot_from_menu && !ok) {
    togglemenu();
    cursor=SAVE_STATE_CURSOR;
    message=" State failed. Please retry.";
  }
  slot_from_menu=false;
}
void serviceSlot() {
  if (!slot_cmd) return;
  const uint16_t s=readSlot();
  const auto elapsed=ms()-slot_irq_started;
  const unsigned a=(s>>4)&15, b=s&15;
  const bool mine=(s&0xe000)==0xa000 && ((s>>8)&15)==slot_cmd;
  if (mine && s!=slot_prev) {
    char t[32];
    snprintf(t,sizeof t,"slot progress %04x",unsigned(s));
    log(t);
    slot_prev=s;
  }
  // Losing the address window during a copy would corrupt the checkpoint
  // or game. Never clear it on an arbitrary timeout after either CPU commits.
  if (mine && ((a>=2 && a<=10) || (b>=2 && b<=10))) slot_committed=true;
  if (mine && a==10 && b==10 && (slot_cmd>2 || (s&0x1000)) && readSlot()==s)
    return slotFinish(true);
  if (mine && (a==14 || b==14) && (a==0 || a==14 || (slot_cmd==6 && a==10))
      && (b==0 || b==14 || (slot_cmd==6 && b==10)) && readSlot()==s)
    return slotFinish(false);
  if (!slot_committed && elapsed>=2500 && mine && (!a || !b) && readSlot()==s) {
    if (!a && !b) return slotFinish(false);
    if (slot_cmd!=4) { slot_cmd=4; joy(0); log("slot cancelling"); }
  }
  if (elapsed>10000 && !slot_warned) {
    log("slot waiting for completion"); slot_warned=true;
  }
}
void slotInput() {
  char cmd;
  if (read(slot_fd,&cmd,1)==1) slotBegin(uint8_t(cmd-'0'));
}
