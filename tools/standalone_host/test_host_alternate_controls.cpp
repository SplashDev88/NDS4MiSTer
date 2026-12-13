// SPDX-License-Identifier: GPL-3.0-only
#define STANDALONE_TEST
#define main standalone_unused_main
#include "host.cpp"
#undef main
#include <cassert>
#include <iostream>

struct HostTest {
  static constexpr std::array<unsigned, 16> primary = {
      0x321, 0x320, 0x323, 0x322, BTN_EAST, BTN_SOUTH, BTN_NORTH,
      BTN_WEST, BTN_TL, BTN_TR, BTN_SELECT, BTN_START, BTN_THUMBR,
      BTN_TRIGGER_HAPPY1, BTN_TRIGGER_HAPPY2, BTN_TRIGGER_HAPPY3};
  static constexpr std::array<unsigned, 16> alternate = {
      0x301, 0x300, 0x303, 0x302, 0, 0, 0, 0, BTN_TL2, BTN_TR2,
      0, 0, BTN_THUMBL, BTN_TRIGGER_HAPPY4, BTN_TRIGGER_HAPPY5,
      BTN_TRIGGER_HAPPY6};
  static std::string bytes(const fs::path &path) {
    std::ifstream in(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(in), {}};
  }
  static void tap(Host &h, unsigned code, unsigned device = 0) {
    h.key(h.pads[device], code, true); h.finishMappingReport();
    h.key(h.pads[device], code, false); h.finishMappingReport();
  }
  static void board(Host &h, unsigned code) {
    h.boardButtons(code); h.boardButtons(0);
  }
  static void start(Host &h) {
    h.menu = h.system_menu = true; h.cursor = 1; h.action(2);
    assert(h.mapping_step == 0 && !h.mapping_alternate_prompt);
  }
  static void primaryPass(Host &h) {
    start(h);
    for (unsigned step = 0; step < primary.size(); ++step) {
      assert(h.mapping_step == int(step));
      tap(h, primary[step]);
    }
    assert(h.mapping_step == -1 && h.mapping_alternate_prompt && h.cursor == 0);
  }
  static void yes(Host &h) {
    tap(h, KEY_DOWN, 2);
    assert(h.cursor == 1);
    h.key(h.pads[0], BTN_EAST, true); // Main's configured A/confirm.
    assert(h.mapping_alternate && !h.mapping_alternate_prompt && h.mapping_step == 0);
    h.key(h.pads[0], BTN_EAST, true); h.finishMappingReport();
    assert(!h.mapping_pending && h.mapping_step == 0);
    h.key(h.pads[0], BTN_EAST, false); h.finishMappingReport();
    assert(!h.mapping_pending && h.mapping_step == 0);
  }
  static void preview(const Host &h, const fs::path &path) {
    std::ofstream out(path, std::ios::binary);
    out << "P6\n256 128\n255\n";
    for (unsigned y = 0; y < 128; ++y)
      for (unsigned x = 0; x < 256; ++x) {
        const bool on = h.osd_rows[y / 8][x] & (1u << (y % 8));
        const char pixel[3] = {char(on ? 255 : 0), char(on ? 255 : 0), char(on ? 255 : 0)};
        out.write(pixel, 3);
      }
    assert(out.good());
  }
  static void run(const fs::path &root, const fs::path &output) {
    const auto kit = root / "kit", sd = root / "sd";
    fs::create_directories(kit); fs::create_directories(sd / "config/inputs");
    Host h(kit.string(), (sd / "games/NDS").string(), sd);
    Pad pad; pad.id = "test-controller"; pad.path = "event0"; pad.pad = true;
    std::copy_n(primary.begin(), 13, pad.system_map.begin());
    pad.menu_map = pad.system_map;
    for (auto axis : {ABS_X, ABS_Y, ABS_Z, ABS_RZ})
      pad.abs[axis] = {0, -32768, 32767, 0, 0, 0};
    Pad other = pad; other.path = "event1";
    Pad keyboard; keyboard.id = "test-keyboard"; keyboard.path = "event2";
    h.pads = {pad, other, keyboard}; h.boardButtons(0);
    const auto file = kit / "inputs/NDS_input_test-controller_v3.map";
    const auto public_file = sd / "config/inputs/NDS_input_test-controller_v3.map";
    std::array<uint32_t, 32> imported{}; imported[0] = 0x3010001;
    h.atomicFile(public_file, imported.data(), sizeof(imported));
    const auto public_bytes = bytes(public_file);
    primaryPass(h);
    const auto first = bytes(file);
    assert(first.size() == 128 && bytes(public_file) == public_bytes);

    // Main menu.cpp MENU_JOYDIGMAP3: every row, exact spacing/case, No first.
    const std::array<std::string, 16> reference = {
        "", "", "", "", "", "", "    Do you want to setup",
        "    alternative buttons?", "           No", "           Yes",
        "     A/Enter to confirm", "", "", "", "", ""};
    unsigned pixel_cases = 0;
    for (bool compact : {false, true}) {
      h.video_flags_known = h.independent_outputs_supported = true;
      h.video_flags = compact ? 1u << 10 : 0;
      h.status = REQUIRED_STATUS | (compact ? (1u << 5) | (1u << 11) : 0);
      for (int selected : {0, 1}) {
        h.cursor = selected; h.draw();
        for (unsigned row = 0; row < reference.size(); ++row) {
          assert(h.osd_rows[row] == h.frame.renderRow(row, reference[row], row == unsigned(8 + selected), 0));
          pixel_cases += 256 * 8;
        }
        if (!compact && !selected) preview(h, output.string() + "-no.ppm");
        if (!compact && selected) preview(h, output.string() + "-yes.ppm");
      }
    }
    h.cursor = 0;
    board(h, 2); // USER is not confirmation at the Yes/No dialog.
    assert(h.mapping_alternate_prompt && bytes(file) == first);
    tap(h, KEY_ENTER, 2);
    assert(!h.mapping_alternate_prompt && h.system_menu && h.cursor == 1 && bytes(file) == first);

    primaryPass(h); yes(h);
    for (unsigned step = 0; step < alternate.size(); ++step) {
      assert(h.mapping_step == int(step));
      tap(h, BTN_TRIGGER_HAPPY10, 1); // A second identical pad cannot steal the map.
      assert(!h.mapping_pending && h.mapping_step == int(step));
      if (alternate[step]) tap(h, alternate[step]);
      else {
        h.key(h.pads[2], KEY_ENTER, true);
        h.key(h.pads[2], KEY_SPACE, true); h.finishMappingReport();
        h.key(h.pads[2], KEY_SPACE, true); h.finishMappingReport();
        assert(h.mapping_pending && h.mapping_step == int(step));
        h.key(h.pads[2], KEY_SPACE, false); h.finishMappingReport();
        h.key(h.pads[2], KEY_ENTER, false);
      }
      const unsigned slot = Host::button_slots[step];
      assert(h.new_map[slot] == (primary[step] | (alternate[step] << 16)));
      if (step + 1 < alternate.size()) assert(bytes(file) == first);
    }
    assert(h.mapping_step == -1 && !h.mapping_alternate_prompt && !h.mapping_alternate);
    assert(bytes(public_file) == public_bytes && bytes(file).size() == 128);
    std::array<uint32_t, 32> saved{};
    assert(Host::readmap(file, saved));
    assert(saved == h.new_map && !saved[Host::RESERVED_LID_SLOT]);
    Host restarted(kit.string(), (sd / "games/NDS").string(), sd);
    Pad restored = pad; restarted.readCoreMap(restored, sd / "config/inputs");
    assert(restored.map == saved);

    // Either binding works, and releasing one while the other is held does
    // not release the DS button. No new FPGA input bits or format are used.
    h.menu = false;
    for (unsigned slot : {0u, 1u, 2u, 3u, 8u, 9u, 12u}) {
      const unsigned mask = 1u << slot;
      h.key(h.pads[0], primary[slot], true); assert(h.pads[0].joy & mask);
      h.key(h.pads[0], alternate[slot], true);
      h.key(h.pads[0], primary[slot], false); assert(h.pads[0].joy & mask);
      h.key(h.pads[0], alternate[slot], false); assert(!(h.pads[0].joy & mask));
      h.key(h.pads[0], alternate[slot], true); assert(h.pads[0].joy & mask);
      h.key(h.pads[0], alternate[slot], false); assert(!(h.pads[0].joy & mask));
    }
    h.key(h.pads[0], alternate[14], true); assert(h.pads[0].joy & Host::MIC_MASK);
    h.key(h.pads[0], alternate[14], false); assert(!(h.pads[0].joy & Host::MIC_MASK));
    const auto layout = h.status;
    tap(h, alternate[13]); assert(h.status != layout);
    h.key(h.pads[0], alternate[15], true); h.syncScreenPeek(); assert(h.screen_peek);
    h.key(h.pads[0], alternate[15], false); h.syncScreenPeek(); assert(!h.screen_peek);

    // Escape/OSD at the question retains the completed primary map; cancel
    // during the alternate pass discards its draft without losing primary.
    for (unsigned cancel : {KEY_ESC, KEY_F12}) {
      primaryPass(h); tap(h, cancel, 2);
      assert(!h.mapping_alternate_prompt && h.system_menu && bytes(file) == first);
      primaryPass(h); yes(h); tap(h, alternate[0]); tap(h, cancel, 2);
      assert(h.mapping_step == -1 && !h.mapping_alternate_prompt && bytes(file) == first);
    }
    primaryPass(h); board(h, 1);
    assert(!h.mapping_alternate_prompt && h.system_menu && bytes(file) == first);
    primaryPass(h); yes(h);
    for (unsigned step = 0; step < primary.size(); ++step) {
      board(h, 2);
      assert(h.new_map[Host::button_slots[step]] == primary[step]);
    }
    assert(h.mapping_step == -1 && !h.mapping_alternate_prompt && bytes(file) == first);
    start(h); tap(h, BTN_TL); tap(h, KEY_ESC, 2);
    assert(bytes(file) == first); // Primary cancel preserves the prior saved map too.

    start(h);
    for (unsigned i = 0; i < primary.size(); ++i) tap(h, KEY_X, 2);
    assert(h.mapping_step == -1 && !h.mapping_alternate_prompt); // Main: no question for keyboards.
    std::cout << "PASS alternative controls: " << pixel_cases
              << " menu pixels, default No/Yes/keyboard/OSD, both bindings, "
                 "Space/USER skips, cancellation, controller isolation, reload and 128-byte ABI\n";
  }
};

int main(int argc, char **argv) {
  assert(argc <= 2);
  char directory[] = "/tmp/nds-alternate-controls-XXXXXX";
  assert(mkdtemp(directory));
  HostTest::run(directory, argc == 2 ? fs::path(argv[1]) : fs::path(directory) / "preview");
  fs::remove_all(directory);
}
