// SPDX-License-Identifier: GPL-3.0-only
#define STANDALONE_TEST
#define main standalone_unused_main
#include "host.cpp"
#undef main
#include <cassert>

using namespace nds4mister::fps;
struct HostTest {
  static void run(const fs::path &root) {
    const auto kit = root / "kit", sd = root / "sd";
    fs::create_directories(kit);
    fs::create_directories(sd);
    const auto file = root / "fps";
    std::ofstream(file, std::ios::binary).write("x", 1);
    assert(setenv("NDS4MISTER_FPS_CONTROL", file.c_str(), 1) == 0);
    assert(!Publisher().attached());
    // Start just below the unsigned counter rollover.
    const Shared initial{0,0,0,0xfffffff0u,0xfffffff0u,0xfffffff0u};
    std::ofstream(file, std::ios::binary).write(reinterpret_cast<const char*>(&initial), sizeof(initial));
    const std::array<uint16_t,8> original{DEFAULT_STATUS | FPS_ENABLED,0,0,0,0xbeef};
    std::ofstream(kit / "NDS_v1.CFG", std::ios::binary)
        .write(reinterpret_cast<const char*>(original.data()), sizeof(original));
    const auto open = [&] { return Host(kit.string(), (sd / "games/NDS").string(), sd); };
    Host h = open();
    assert(h.fps.attached() && h.fps_mode == Simple);
    h.independent_outputs_supported = h.video_flags_known = true;
    h.display_menu = true;
    h.cursor = Host::optionCursor(4);
    const auto row = h.mainMenuRow(h.cursor);
    assert(row == 5);
    h.draw();
    assert(h.osd_rows[row] == h.frame.renderRow(row," FPS Counter:         Simple",true,nds_osd::arrow_left));
    h.action(8);
    h.draw();
    assert(h.fps_mode == Detailed);
    assert(h.osd_rows[row] == h.frame.renderRow(row," FPS Counter:       Detailed",true,nds_osd::arrow_left));
    h.saveSettings();
    assert(open().fps_mode == Detailed && open().full_status == original);
    h.action(2);
    assert(h.fps_mode == Off && !(h.status & FPS_ENABLED));
    h.saveSettings();
    assert(open().fps_mode == Off);
    h.action(7);
    assert(h.fps_mode == Detailed && h.status == original[0]);
    assert(h.liveStatus() == (DEFAULT_STATUS | FPS_ENABLED));
    h.game = "example.nds";
    h.togglemenu();
    h.spi.history.clear();
    h.serviceFps(1);
    assert(h.spi.history.empty());
    Publisher producer;
    std::vector<Word> top(Pixels), bottom(Pixels);
    auto publish = [&] { producer.published(10, top.data(), bottom.data()); };
    publish();
    h.serviceFps(10);
    assert(h.spi.history.empty() && !h.video_osd_visible);
    h.sendstatus();
    auto check = [&](uint16_t main, uint16_t touch, uint16_t submitted, bool detailed) {
      auto it = std::find_if(h.spi.history.rbegin(), h.spi.history.rend(), [](const auto& tx) {return tx.command == 0x1e;});
      assert(it != h.spi.history.rend());
      const auto& t = *it;
      assert(t.command == 0x1e && t.select == Spi::IO && t.words.size() == 8);
      const auto epoch = t.words[1] & 0x8000;
      assert(t.words[0] & FPS_ENABLED);
      assert(t.words[1] == (epoch | 0x4000 | main));
      assert(t.words[2] == (epoch | touch));
      assert(t.words[3] == (epoch | (detailed ? 0x4000 : 0) | submitted));
      assert(t.words[4] == 0xbeef && h.full_status[1] == 0 && h.full_status[2] == 0 && h.full_status[3] == 0);
      for (const auto &tx : h.spi.history) assert(tx.command != 0x45);
    };
    check(129,129,129,true);
    const auto epoch = h.fps_epoch;
    auto play = [&](unsigned n) {
      for (unsigned i = 0; i < n; ++i) {
        // A 1-pixel change on each Main picture. Touch and 3D at half rate.
        top[Pixels-1] ^= 1u;
        if (i % 2 == 0) {
          bottom[Pixels/2] ^= 1u << 21;
          producer.submitted();
        }
        publish();
        publish(); // Reusing the same picture must never inflate the count.
      }
    };
    h.spi.history.clear();
    play(60);
    h.serviceFps(1009);
    assert(h.spi.history.empty());
    h.serviceFps(1010);
    check(95*128+126,121*128+126,121*128+126,true);
    assert(epoch != h.fps_epoch);
    h.spi.history.clear();
    play(72);
    h.serviceFps(2210); // Delayed update, still 60 / 30 / 30.
    assert(h.spi.history.empty());
    for (unsigned i = 1; i <= 3; ++i) {
      top[17] ^= 0xffc0c0c0; // Alpha and padding only.
      bottom[0] ^= 0x100;
      h.touchAnalog(0x1010 * i);
      publish();
      producer.submitted();
      h.serviceFps(2210 + 1000*i);
      check(i==3 ? 129 : 126,48,48,true);
    }
    producer.published(11, bottom.data(), top.data()); // New session.
    h.serviceFps(5300);
    check(129,129,129,true);
    h.togglemenu();
    h.draw();
    assert(h.video_osd_visible && h.fps.mode() == Off);
    const auto menu_row = h.osd_rows[0];
    play(10);
    h.serviceFps(6600);
    assert(h.osd_rows[0] == menu_row);
    h.display_menu = true;
    h.cursor = Host::optionCursor(4);
    h.action(7);
    h.togglemenu();
    h.serviceFps(6700);
    assert(h.fps.mode() == Simple);
    publish();
    h.serviceFps(6710);
    play(30);
    h.serviceFps(7710);
    check(121*128+126,48*128+91,Host::fpsDigits(h.fps_rates[2]),false);
    h.osd(false);
    h.osd(true, true); // Loading notices own the overlay.
    h.spi.history.clear();
    h.serviceFps(8810);
    assert(h.spi.history.empty() && h.fps.mode() == Off);
    h.osd(false);
    h.fps_mode = Off;
    h.spi.history.clear();
    h.serviceFps(9850);
    assert(h.spi.history.empty());
  }
};

int main() {
  const auto root = fs::temp_directory_path() / ("nds-fps-" + std::to_string(getpid()));
  HostTest::run(root);
  fs::remove_all(root);
  puts("PASS FPS menu, persistence, reserved scanlines, independent rates, rollover, reset and static panels");
}
