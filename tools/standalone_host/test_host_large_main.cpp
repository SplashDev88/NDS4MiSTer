// SPDX-License-Identifier: GPL-3.0-only
#define STANDALONE_TEST
#define main standalone_unused_main
#include "host.cpp"
#undef main
#include <cassert>
#include <iostream>

struct HostTest {
  using Panel = Host::LargePanel;
  static void discover(Host &h, uint16_t flags, uint16_t layouts = 0x4c54) {
    h.spi.response = [flags,layouts](uint32_t, uint16_t cmd, size_t i, uint16_t) {
      if (cmd == 0x4a) return uint16_t(i == 0 ? 0x5047 : 0x0101);
      if (cmd != 0x46) return uint16_t(0);
      return uint16_t(i == 0 ? 0x4456 : i == 1 ? flags : i == 2 ? 0x5350 :
                      i == 3 ? 0x4e50 : layouts);
    };
    h.initializeVideoMetadata();
    assert(h.display_extensions == (layouts == 0x4c53 || layouts == 0x4c54));
    assert(h.large_touch_supported == (layouts == 0x4c54));
  }
  static uint16_t wire(Host &h) {
    for (auto it = h.spi.history.rbegin(); it != h.spi.history.rend(); ++it)
      if (it->command == 0x1e) {
        assert(it->words.size() == 8 && it->words[7] == 0xabcd);
        assert(it->words[0] == h.liveStatus() && !(it->words[0] & 1));
        return it->words[0];
      }
    assert(false);
    return 0;
  }
  static void dump(const Host &h, const std::string &path, const char *name) {
    if (path.empty()) return;
    std::ofstream out(path + name, std::ios::binary);
    for (const auto &row : h.osd_rows)
      out.write(reinterpret_cast<const char *>(row.data()), row.size());
    assert(out.good());
  }
  static void run(const fs::path &root, const std::string &path) {
    const auto kit = root/"kit", sd = root/"sd";
    fs::create_directories(kit);
    fs::create_directories(sd);
    const auto open = [&] { return Host(kit.string(), (sd/"games/NDS").string(), sd); };
    const std::array<uint16_t,8> original{DEFAULT_STATUS,0,0,0,0x55,0,0,0xabcd};
    std::ofstream(kit/"NDS_v1.CFG",std::ios::binary)
        .write(reinterpret_cast<const char*>(original.data()),sizeof(original));
    auto h = open();
    discover(h,0);
    assert(wire(h) == DEFAULT_STATUS && h.large_panel == Panel::None && !h.full_screen);
    assert(h.mainMenuRow(Host::SCALING_CURSOR) == -1);
    h.cursor = 2;
    h.action(8);
    h.draw();
    assert(h.largeLayoutActive() && h.large_panel == Panel::Main && wire(h) == (REQUIRED_STATUS|INDEPENDENT_OUTPUTS|Host::LARGE_LAYOUT));
    assert(h.osd_rows[7] == h.frame.renderRow(7," Digital Layout:  Large Main",true,nds_osd::arrow_right));
    dump(h,path,"-main.bits");
    h.action(2);
    h.draw();
    assert(h.large_panel == Panel::Touch && h.largeLayoutActive());
    assert(wire(h) == (REQUIRED_STATUS|INDEPENDENT_OUTPUTS|Host::LARGE_LAYOUT|128));
    assert(h.osd_rows[7] == h.frame.renderRow(7," Digital Layout: Large Touch",true,nds_osd::arrow_right));
    dump(h,path,"-touch.bits");
    h.cursor = Host::DISPLAY_CURSOR;
    h.action(2);
    h.draw();
    assert(h.mainMenuRow(5) < 0);
    assert(h.osd_rows[3] == h.frame.renderRow(3,"\v Screen Order:   Touch First",false,nds_osd::arrow_left));
    dump(h,path,"-touch-options.bits");
    h.action(5);
    h.cursor = 2;
    h.action(8);
    assert(h.large_panel == Panel::None && (wire(h)&Host::LAYOUT_MASK) == 64);
    h.action(7);
    assert(h.large_panel == Panel::Touch && (wire(h)&128));
    h.action(7);
    assert(h.largeLayoutActive() && h.large_panel == Panel::Main);
    h.cursor = Host::DISPLAY_CURSOR;
    h.action(2);
    h.draw();
    assert(h.mainMenuRow(Host::SCALING_CURSOR) == 5 && h.mainMenuRow(5) < 0);
    assert(h.osd_rows[5] == h.frame.renderRow(5," Scaling:      Integer Scale",false,nds_osd::arrow_left));
    for (int next : {4,6,int(Host::SCALING_CURSOR)}) {
      h.action(1);
      assert(h.cursor == next);
    }
    h.action(2);
    assert(h.full_screen && (wire(h)&Host::FULL_SCREEN));
    assert(!fs::exists(kit/"NDS_display.cfg"));
    h.draw();
    assert(h.osd_rows[5] == h.frame.renderRow(5," Scaling:        Full Screen",true,nds_osd::arrow_left));
    dump(h,path,"-options.bits");
    h.action(7); assert(!h.full_screen);
    h.action(8); assert(h.full_screen);
    h.action(1); assert(h.cursor == 7);
    h.action(2);
    assert((wire(h)&(Host::FULL_SCREEN|Host::LARGE_LAYOUT|FPS_ENABLED)) ==
           (Host::FULL_SCREEN|Host::LARGE_LAYOUT|FPS_ENABLED));
    h.status |= 128; // Retain the previous panel order for standard layouts.
    h.sendstatus();
    assert(!(wire(h)&128));
    h.saveSettings();
    assert((h.full_status[0]&7) == 0 && h.full_status[7] == 0xabcd);
    {
      auto loaded = open();
      assert(!(loaded.liveStatus() & 6)); // native-safe before capability discovery
      discover(loaded,0);
      assert(loaded.largeLayoutActive() && loaded.full_screen && (wire(loaded)&6) == 6);
      const auto normal = loaded.liveStatus();
      loaded.screen_peek = true;
      assert((loaded.liveStatus() ^ normal) == ANALOG_TOUCH);
      loaded.screen_peek = false;
      loaded.changeDigitalLayout(1);
      loaded.sendstatus();
      assert(loaded.large_panel == Panel::Touch && (wire(loaded)&128));
      loaded.changeDigitalLayout(1);
      loaded.sendstatus();
      assert(loaded.large_panel == Panel::None && (wire(loaded)&128));
      // A held button or a second binding must not skip either large layout.
      Pad pad;
      pad.map[Host::VIDEO_LAYOUT_BUTTON] = BTN_THUMBL | (uint32_t(BTN_THUMBR) << 16);
      loaded.menu = false;
      auto analog = normal & ANALOG_TOUCH;
      // Start in reversed order. Each combined layout gets its own swap.
      for (unsigned step : {3u,0u,8u,1u,9u,4u,5u,2u}) {
        const unsigned v = step & 7u;
        loaded.spi.history.clear();
        loaded.key(pad,BTN_THUMBL,true);
        loaded.key(pad,BTN_THUMBL,true);
        loaded.key(pad,BTN_THUMBR,true);
        loaded.key(pad,BTN_THUMBL,false);
        loaded.key(pad,BTN_THUMBR,false);
        assert(loaded.spi.history.size()==1 && !pad.joy);
        const auto word = wire(loaded);
        assert(((word&Host::LARGE_LAYOUT) ? 4u + ((word>>7)&1) : unsigned((word>>5)&3)) == v);
        assert(bool(word&128) == (v != 4u && step < 8));
        analog ^= ANALOG_TOUCH;
        assert((word & ANALOG_TOUCH) == analog);
        assert((word & FPS_ENABLED) == (normal & FPS_ENABLED));
      }
    }
    {
      auto dv = open();
      discover(dv,1u<<10);
      assert((wire(dv)&6) == 0 && (wire(dv)&64)); // native CRT, one display
      dv.display_menu = true;
      dv.cursor = Host::DV_TARGET_CURSOR;
      dv.action(2);
      assert((wire(dv)&6) == Host::LARGE_LAYOUT); // external scaler owns zoom
      dv.cursor = Host::SCALING_CURSOR;
      dv.action(2);
      assert(!(wire(dv)&Host::FULL_SCREEN) && !dv.full_screen);
      dv.action(2);
      assert(!(wire(dv)&Host::FULL_SCREEN) && dv.full_screen);
    }
    {
      auto old = open();
      discover(old,0,0);
      old.display_menu = true;
      assert(old.mainMenuRow(Host::SCALING_CURSOR) < 0 && !(wire(old)&6));
    }
    {
      auto legacy = open();
      discover(legacy,0,0x4c53);
      assert(legacy.largeLayoutActive() && legacy.large_panel == Panel::Main);
      legacy.changeDigitalLayout(1);
      assert((legacy.liveStatus()&Host::LAYOUT_MASK) == 64);
      legacy.changeDigitalLayout(-1);
      assert(legacy.large_panel == Panel::Main);
    }
    for (bool full : {false,true}) {
      auto save = open();
      discover(save,0);
      save.status &= ~128;
      if (save.large_panel == Panel::Main) save.changeDigitalLayout(1);
      save.full_screen = full;
      save.sendstatus();
      assert((wire(save)&(128|6)) == (128|2|(full?4:0)));
      save.saveSettings();
      assert(!(save.full_status[0] & (128|7)));
      auto touch = open();
      discover(touch,0);
      assert(touch.largeLayoutActive() && touch.large_panel == Panel::Touch && touch.full_screen == full);
      assert(wire(touch)==wire(save));
      touch.changeDigitalLayout(1);
      assert(!(touch.liveStatus()&128));
      touch.changeDigitalLayout(-1);
      assert(touch.large_panel == Panel::Touch);
      auto scaler = open();
      discover(scaler,1u<<10);
      assert(!scaler.largeLayoutActive() && (wire(scaler)&64));
      scaler.display_menu=true;
      scaler.cursor=Host::DV_TARGET_CURSOR;
      scaler.action(2);
      assert((wire(scaler)&(6|128))==(Host::LARGE_LAYOUT|128));
      auto legacy = open();
      discover(legacy,0,0x4c53);
      assert(!legacy.largeLayoutActive() && !(wire(legacy)&Host::LARGE_LAYOUT));
    }
    {
      auto reset = open();
      discover(reset,0);
      reset.reset_confirm = true;
      reset.cursor = 0;
      reset.action(2);
      assert(reset.large_panel == Panel::None && !reset.full_screen);
      auto defaults = open();
      discover(defaults,0);
      assert(defaults.status == DEFAULT_STATUS && defaults.liveStatus() == DEFAULT_STATUS);
    }
    std::ofstream(kit/"NDS_display.cfg") << "NDS-Display-v1\ninvalid\nfull-screen\n";
    assert(!open().full_screen);
  }
};
int main(int argc, char **argv) {
  char path[]="/tmp/nds-large-main-XXXXXX";
  assert(mkdtemp(path));
  HostTest::run(path, argc > 1 ? argv[1] : "");
  fs::remove_all(path);
  std::cout << "PASS Large Main, Large Touch, scaling, status words, CRT override, mapping, persistence and reset\n";
}
