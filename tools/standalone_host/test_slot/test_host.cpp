// SPDX-License-Identifier: GPL-3.0-only
#define STANDALONE_TEST
#define main standalone_unused_main
#include "../host.cpp"
#undef main
#include <cassert>

struct HostTest {
  static void run(const fs::path &dir) {
    const auto kit=dir/"kit", sd=dir/"sd";
    fs::create_directories(kit/"inputs");
    fs::create_directories(sd/"config/inputs");
    Host h(kit.string(), (sd/"games/NDS").string(), sd);
    uint16_t state=0xa000;
    unsigned polls=0;
    h.spi.response=[&](uint32_t, uint16_t cmd, size_t n, uint16_t v)->uint16_t{
      if (cmd!=0x45) return 0;
      if (n==0) return 0x4657;
      assert(n<=4 && v==0);
      if (n==4) {++polls; return state;}
      return 0;
    };
    Pad p{};
    auto key=[&](int code){ h.key(p,code,true); h.key(p,code,false); };
    auto capture=[&](){ h.key(p,KEY_LEFTALT,true); key(KEY_F1); h.key(p,KEY_LEFTALT,false); };
    for (int i=0; i<1000; ++i) h.serviceSlot();
    assert(polls==0);
    h.slotBegin(1); assert(!h.slot_cmd);
    h.menu=false; h.game="fixture.nds"; h.native_firmware=false;
    key(KEY_F1); assert(!h.slot_cmd);
    state=0; capture(); assert(!h.slot_cmd);
    state=0xa000;
    h.key(p,KEY_LEFTCTRL,true); key(KEY_F1); h.key(p,KEY_LEFTCTRL,false);
    assert(!h.slot_cmd);
    h.key(p,KEY_RIGHTALT,true); h.key(p,KEY_F1,true); h.key(p,KEY_RIGHTALT,false);
    assert(h.slot_cmd==1 && h.lastjoy==0x10000);
    h.joy(0x210c); assert(h.lastjoy==0x10000);
    key(KEY_F12); assert(!h.menu);
    state=0xa136; h.serviceSlot(); h.slot_irq_started-=11000; h.serviceSlot();
    assert(h.slot_cmd==1 && !h.slot_owned);
    state=0xa1aa; h.serviceSlot(); assert(h.slot_cmd==1);
    state=0xb1aa; h.serviceSlot(); assert(h.slot_owned && !h.slot_cmd && h.lastjoy==0);
    state=0xb000;
    h.key(p,KEY_F1,true);
    assert(!h.slot_cmd);
    h.key(p,KEY_F1,false);
    assert(!h.slot_cmd);
    for(int i=0;i<2;i++){
      state=0xb000; key(KEY_F1); assert(h.slot_cmd==2);
      state=0xb2aa; h.serviceSlot(); assert(h.slot_owned && !h.slot_cmd);
    }
    state=0xb000; capture(); ++h.writes; state=0xb1aa; h.serviceSlot();
    assert(!h.slot_owned && !h.slot_cmd);
    state=0xb000; key(KEY_F1); assert(!h.slot_cmd);
    capture(); state=0xb110; h.slot_irq_started-=2600; h.serviceSlot();
    assert(h.slot_cmd==4); state=0xb4e0; h.serviceSlot(); assert(!h.slot_cmd);
    state=0xa000; capture(); state=0xa100; h.slot_irq_started-=2600; h.serviceSlot();
    assert(!h.slot_cmd);
    h.native_firmware=true; state=0xa000; capture(); assert(!h.slot_cmd);
    h.native_firmware=false; h.lid_closed=true; capture(); assert(!h.slot_cmd);
    h.lid_closed=false; h.joy(1); assert(h.lastjoy==1);
    // In-game menu on the paired core. Avoid changing any setting identities.
    h.independent_outputs_supported=true;
    key(KEY_F12);
    assert(h.menu && h.cursor==0);
    const auto stable=h.status;
    for (auto flags : {0, 1<<2, 1<<10}) {
      h.video_flags=flags;
      for (int note : {0,1,2}) {
        h.native_firmware=note==1;
        if (note==2) h.game.clear(); else h.game="fixture.nds";
        assert(h.stateMenu()==(note==0));
        assert(h.showStateRows());
        {
          auto prior = h.message;
          h.message="Test notice";
          h.draw();
          assert(h.mainMenuRow(2)==7);
          assert(h.mainMenuRow(Host::RESET_CURSOR)==14);
          assert(h.osd_rows[6]==h.frame.renderRow(6,"",false,nds_osd::arrow_right));
          assert(h.osd_rows[2]==h.frame.renderRow(2,"Test notice",false,nds_osd::arrow_right));
          assert(h.osd_rows[14]==h.frame.renderRow(14," Reset",false,nds_osd::arrow_right));
          if (note!=0) {
            assert(h.osd_rows[3]==h.frame.renderRow(3,"\v Save state (Alt-F1)",false,nds_osd::arrow_right));
            assert(h.osd_rows[4]==h.frame.renderRow(4,"\v Load state (F1)",false,nds_osd::arrow_right));
            assert(h.osd_rows[5]==h.frame.renderRow(5," Save to SDCard: Immediately",false,nds_osd::arrow_right));
            h.cursor=1;
            key(KEY_DOWN); assert(h.cursor==Host::SAVE_SD_CURSOR);
            key(KEY_ENTER); assert(h.sd_policy==Host::SDPolicy::Off);
            key(KEY_EQUAL); assert(h.sd_policy==Host::SDPolicy::OnOpen);
            key(KEY_ENTER); assert(h.sd_policy==Host::SDPolicy::Immediately);
            key(KEY_DOWN); assert(h.cursor==2);
            key(KEY_UP); assert(h.cursor==Host::SAVE_SD_CURSOR);
            key(KEY_UP); assert(h.cursor==1);
            capture(); key(KEY_F1); assert(h.menu && !h.slot_cmd);
            for (int item : {Host::SAVE_STATE_CURSOR,Host::LOAD_STATE_CURSOR}) {
              assert(h.mainMenuRow(item)<0);
              h.cursor=item;
              key(KEY_ENTER);
              assert(h.menu && !h.slot_cmd && h.sd_policy==Host::SDPolicy::Immediately);
            }
          }
          h.message=prior;
        }
        h.cursor=0;
        int last=0, count=0;
        do {
          key(KEY_DOWN);
          int row=h.mainMenuRow(h.cursor);
          assert(row==0 || row>last);
          last=row;
          assert(++count<=15);
        } while (h.cursor);
        key(KEY_UP); assert(h.cursor==Host::EXIT_CURSOR);
        key(KEY_DOWN);
      }
    }
    h.game="fixture.nds";
    h.video_flags=0;
    h.draw();
    assert(h.osd_rows[3]==h.frame.renderRow(3," Save state (Alt-F1)",false,nds_osd::arrow_right));
    assert(h.osd_rows[4]==h.frame.renderRow(4,"\v Load state (F1)",false,nds_osd::arrow_right));
    key(KEY_DOWN); key(KEY_DOWN); assert(h.cursor==Host::SAVE_STATE_CURSOR);
    key(KEY_DOWN); assert(h.cursor==Host::SAVE_SD_CURSOR);
    assert(h.mainMenuRow(h.cursor)==5);
    assert(h.sd_policy==Host::SDPolicy::Immediately);
    h.draw();
    assert(h.osd_rows[5]==h.frame.renderRow(5," Save to SDCard: Immediately",true,nds_osd::arrow_right));
    key(KEY_ENTER);assert(h.sd_policy==Host::SDPolicy::Off);
    key(KEY_EQUAL);assert(h.sd_policy==Host::SDPolicy::OnOpen);
    h.draw();
    assert(h.osd_rows[5]==h.frame.renderRow(5," Save to SDCard: On Open OSD",true,nds_osd::arrow_right));
    Host settings(kit.string(),(sd/"games/NDS").string(),sd);
    settings.sd_policy=h.sd_policy;
    settings.saveSettings();
    Host again(kit.string(),(sd/"games/NDS").string(),sd);
    assert(again.sd_policy==Host::SDPolicy::OnOpen);
    key(KEY_MINUS);assert(h.sd_policy==Host::SDPolicy::Off);
    key(KEY_MINUS);assert(h.sd_policy==Host::SDPolicy::Immediately);
    key(KEY_DOWN);assert(h.cursor==2);
    key(KEY_UP);key(KEY_UP);key(KEY_EQUAL); assert(h.menu && !h.slot_cmd);
    state=0; key(KEY_ENTER); assert(h.menu && !h.slot_cmd && !h.message.empty());
    state=0xa000;
    p.system_map[4]=BTN_SOUTH;
    p.map[4]=BTN_SOUTH;
    h.key(p,BTN_SOUTH,true);
    assert(!h.menu && !h.video_osd_visible && h.slot_cmd==1 && h.lastjoy==0x10000 && !p.joy);
    state=0xb1aa; h.serviceSlot(); assert(h.slot_owned);
    h.key(p,BTN_SOUTH,false);
    key(KEY_F12);key(KEY_DOWN);key(KEY_DOWN);key(KEY_DOWN);
    assert(h.cursor==Host::LOAD_STATE_CURSOR);
    h.draw();
    assert(h.osd_rows[4]==h.frame.renderRow(4," Load state (F1)",true,nds_osd::arrow_right));
    key(KEY_RIGHT); assert(h.system_menu); key(KEY_LEFT); assert(!h.system_menu);
    h.cursor=Host::DISPLAY_CURSOR; key(KEY_ENTER);
    assert(h.display_menu && h.mainMenuRow(Host::LOAD_STATE_CURSOR)<0);
    key(KEY_ESC);
    h.cursor=Host::LID_CURSOR; key(KEY_ENTER);
    assert(h.lid_closed && !h.stateSelectable(Host::SAVE_STATE_CURSOR) && !h.stateSelectable(Host::LOAD_STATE_CURSOR));
    key(KEY_ENTER);
    h.cursor=Host::LOAD_STATE_CURSOR;
    state=0xb000; key(KEY_ENTER);
    assert(!h.menu && h.slot_cmd==2 && h.lastjoy==0x20000);
    state=0xb2aa; h.serviceSlot(); assert(h.slot_owned && !h.menu && h.lastjoy==0);
    key(KEY_F12); h.cursor=Host::LOAD_STATE_CURSOR; state=0xa000; key(KEY_ENTER);
    assert(h.menu && !h.slot_cmd && !h.slot_owned && h.cursor==Host::SAVE_STATE_CURSOR);
    key(KEY_ENTER); state=0xa100; h.slot_irq_started-=2600; h.serviceSlot();
    assert(h.menu && h.cursor==Host::SAVE_STATE_CURSOR && !h.message.empty() && !h.slot_owned);
    assert(h.status==stable);
    h.browser=true; capture(); assert(h.menu && !h.slot_cmd); h.browser=false;
    h.system_menu=true; capture(); assert(h.menu && !h.slot_cmd); h.system_menu=false;
    state=0xa000; capture(); assert(!h.menu && h.slot_cmd==1);
    state=0xb1aa; h.serviceSlot(); assert(h.slot_owned);
    key(KEY_F12); state=0xb000; key(KEY_F1); assert(!h.menu && h.slot_cmd==2);
    state=0xb2aa; h.serviceSlot(); assert(!h.slot_cmd && h.slot_owned);
    assert(nds_test_slot::image9[0x18]==nds_firmware::freebios9[0x18]);
    assert(nds_test_slot::image7[0x18]==nds_firmware::freebios7[0x18]);
  }
};
int main(){
  char dir[]="/tmp/slot-test-XXXXXX";
  assert(mkdtemp(dir));
  HostTest::run(dir);
  fs::remove_all(dir);
  puts("PASS: private slot hotkeys, guards, idle cost, save, repeated load, cancellation, write invalidation");
}
