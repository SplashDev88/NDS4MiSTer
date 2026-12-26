// SPDX-License-Identifier: GPL-3.0-only
// NDS experimental standalone host. Protocol derived from MiSTer Main (GPLv3).
// See THIRD_PARTY.md. Copyright 2026 NDS4MiSTer contributors.
#if defined(__linux__) && !defined(_TIME_BITS)
#define _TIME_BITS 64
#define _FILE_OFFSET_BITS 64
#endif
#include "firmware_media.h"
#include "game_clock.h"
#include "save_profiles.h"
#include "cartridge_save.h"
#include "nand_save.h"
#include "font.h"
#include "framebuffer_metadata.h"
#include "freebios_media.h"
#include "test_slot/images.h"
#include "menu_model.h"
#include "menu_presentation.h"
#include "osd_frame.h"
#include "personal_profile.h"
#include "recent_files.h"
#include "rom_mapping.h"
#include "rom_reader.h"
#include "kart_blz.h"
#include "fmv_castlevania.h"
#include "storage_job.h"
#include "storage_locations.h"
#include "system_menu.h"
#include "touch_rotation.h"
#include "touch_range.h"
#include "touchpad_mouse.h"
#include "direct_video.h"
#include "../../src/common/GraphicsControl.h"
#include "../../src/common/FrameActivity.h"
#include <algorithm>
#include <array>
#include <chrono>
#include <future>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <functional>
#include <linux/input.h>
#include <map>
#include <memory>
#include <optional>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <sys/file.h>
#include <sys/inotify.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>
namespace fs = std::filesystem;
#include "test_slot/storage.h"
static_assert(sizeof(std::time_t) >= 8, "Game clock needs 64-bit host time");
using Clock = std::chrono::steady_clock;
static volatile sig_atomic_t running = 1;
static volatile sig_atomic_t framebuffer_metadata_requested = 0;
static void stop(int) { running = 0; }
static void request_framebuffer_metadata(int) { framebuffer_metadata_requested = 1; }
static uint64_t monotonic_us() {
  return std::chrono::duration_cast<std::chrono::microseconds>(
             Clock::now().time_since_epoch()).count();
}
static uint64_t ms() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             Clock::now().time_since_epoch())
      .count();
}
static void require(bool ok, const std::string &s) {
  if (!ok)
    throw std::runtime_error(s + ": " + strerror(errno));
}
static void tie_to_parent(pid_t parent) {
  require(prctl(PR_SET_PDEATHSIG, SIGTERM) == 0, "parent death signal");
  require(getppid() == parent && running, "supervisor already exited");
}
static void log(const std::string &s) {
  printf("%llu %s\n", (unsigned long long)ms(), s.c_str());
  fflush(stdout);
}
static bool live_main() {
  for (auto &e : fs::directory_iterator("/proc")) {
    std::ifstream f(e.path() / "comm");
    std::string s;
    std::getline(f, s);
    if (s == "MiSTer") {
      std::ifstream stat(e.path() / "stat");
      std::string text;
      std::getline(stat, text);
      auto end = text.rfind(") ");
      if (end != std::string::npos && text.size() > end + 2 &&
          text[end + 2] != 'Z')
        return true;
    }
  }
  return false;
}
#ifndef STANDALONE_TEST
class Spi {
  int fd = -1;
  volatile uint32_t *m = nullptr;
  uint32_t g = 0;
  static constexpr uint32_t STROBE = 1u << 17, CS = (7u << 18);
  void wr(uint32_t x) {
    g = x;
    m[4] = x;
  }

public:
  static constexpr uint32_t IO = 1u << 20, FIO = 1u << 18, OSD = 1u << 19;
  // sys_top.v decodes ss1 & !ss0 for HDMI and ss1 & !ss2 for native
  // analog. With ss1 set, the added bit masks one OSD without selecting IO/FIO.
  static constexpr uint32_t OSD_HDMI = OSD | IO, OSD_ANALOG = OSD | FIO;
  Spi() {
    std::ifstream core("/tmp/CORENAME");
    std::string core_name;
    std::getline(core, core_name);
    require(core_name == "NDS", "NDS FPGA must be loaded before taking SPI");
    require(!live_main(), "MiSTer must be stopped before taking SPI");
    fd = open("/dev/mem", O_RDWR | O_SYNC | O_CLOEXEC);
    require(fd >= 0, "/dev/mem");
    m = (volatile uint32_t *)mmap(nullptr, 4096, PROT_READ | PROT_WRITE,
                                  MAP_SHARED, fd, 0xff706000);
    require(m != MAP_FAILED, "GPIO mmap");
    g = m[4];
    wr((g & ~(CS | STROBE)) | 0x80000000);
  }
  ~Spi() {
    if (m && m != MAP_FAILED) {
      wr((g & ~(CS | STROBE)) | 0x80000000);
      munmap((void *)m, 4096);
    }
    if (fd >= 0)
      close(fd);
  }
  uint16_t word(uint16_t v) { return transfer(v,false); }
  uint16_t slotRead() { return transfer(0,true); }
  uint16_t transfer(uint16_t v,bool reading_slot) {
    uint32_t low = (g & ~(65535u | STROBE)) | v;
    // After the first dummy read the bus is already holding zero with
    // STROBE low. Both edges and both ACK waits are still mandatory.
    if (!reading_slot || g!=low) wr(low);
    wr(low | STROBE);
    auto wait = [&](bool high) {
      unsigned spins = 0;
      uint64_t deadline = 0;
      uint32_t r;
      do {
        r = m[5];
        if (r & 0x80000000)
          throw std::runtime_error("FPGA not ready");
        if (++spins % 256 == 0) {
          auto t = ms();
          if (!deadline)
            deadline = t + 100;
          else if (t > deadline)
            throw std::runtime_error("SPI timeout");
        }
      } while (bool(r & STROBE) != high);
      return r;
    };
    wait(true);
    wr(low);
    return uint16_t(wait(false));
  }
  uint16_t begin(uint32_t select, uint16_t cmd) {
    wr((g & ~CS) | select | 0x80000000);
    return word(cmd);
  }
  void end() { wr(g & ~CS); }
  void cmd(uint32_t select, uint16_t cmd,
           std::initializer_list<uint16_t> data = {}) {
    begin(select, cmd);
    for (auto d : data)
      word(d);
    end();
  }
  uint32_t buttons() {
    const auto value = m[5];
    return value & 0x80000000 ? 0 : (value >> 29) & 3;
  }
};
#else
class Spi {
public:
  static constexpr uint32_t IO = 1u << 20, FIO = 1u << 18, OSD = 1u << 19;
  static constexpr uint32_t OSD_HDMI = OSD | IO, OSD_ANALOG = OSD | FIO;
  struct Transaction {
    uint32_t select;
    uint16_t command;
    std::vector<uint16_t> words;
  };
  std::vector<Transaction> history;
  std::vector<uint16_t> framebuffer_reply;
  size_t framebuffer_reply_index = 0;
  int framebuffer_fail_at = -1;
  std::function<uint16_t(uint32_t, uint16_t, size_t, uint16_t)> response;
  bool selected = false;
  unsigned end_count = 0;
  uint16_t default_firmware_flags = 0xe3c, default_firmware_op = 0;
  std::array<uint16_t,4> default_clock_words{{0x0100,0x0601,0,0}};
  uint16_t begin(uint32_t select, uint16_t command) {
    history.push_back({select, command, {}});
    selected = true;
    if (response) return response(select, command, 0, command);
    if (command == 0x45) return 0x4657;
    if (command == 0x47) return 0x5254;
    if (command == 0x40) {
      framebuffer_reply_index = 0;
      return framebufferWord();
    }
    return 0;
  }
  uint16_t slotRead() { return word(0); }
  uint16_t word(uint16_t value) {
    history.back().words.push_back(value);
    if (response) return response(history.back().select, history.back().command, history.back().words.size(), value);
    if (history.back().command == 0x22) {
      const auto position=history.back().words.size();
      if(position<=4) default_clock_words[position-1]=value;
    }
    if (history.back().command == 0x47) {
      const auto position=history.back().words.size();
      return position==1 ? 0x101 : position>=2 && position<=5 ? default_clock_words[position-2] : 0;
    }
    if (history.back().command == 0x45) {
      if (history.back().words.size() == 1) { default_firmware_op = value; return default_firmware_flags; }
      if (history.back().words.size() == 2) {
        if (default_firmware_op == 1) default_firmware_flags |= 1;
        if (default_firmware_op == 3) default_firmware_flags &= ~3;
      }
      return 0;
    }
    if (history.back().command == 0x40) return framebufferWord();
    return 0;
  }
  uint16_t framebufferWord() {
    if (int(framebuffer_reply_index) == framebuffer_fail_at)
      throw std::runtime_error("mock framebuffer SPI failure");
    const auto i = framebuffer_reply_index++;
    return i < framebuffer_reply.size() ? framebuffer_reply[i] : 0;
  }
  void end() { selected = false; ++end_count; }
  void cmd(uint32_t select, uint16_t command,
           std::initializer_list<uint16_t> data = {}) {
    begin(select, command);
    for (auto d : data)
      word(d);
    end();
  }
  uint32_t buttons() { return 0; }
};
#endif
struct Pad {
  int fd = -1;
  std::string path;
  uint32_t joy = 0, menujoy = 0;
  unsigned combo = 0;
  std::string id;
  std::array<uint32_t, 32> map{}, system_map{}, menu_map{};
  std::array<bool, 1024> pressed{};
  int right_x = ABS_RX, right_y = ABS_RY;
  std::array<input_absinfo, ABS_CNT> abs{};
  std::array<int, ABS_CNT> mapping_rest{};
  std::array<bool, ABS_CNT> mapping_axis_ready{};
  bool mapping_pointer = false;
  bool disconnected = false, input_dropped = false;
  int x = 0, y = 0;
  uint16_t analog = 0;
  unsigned mouse = 0, lastmouse = 0;
  bool pad = false, touch_analog_valid = false;
  nds_touchpad::Mouse touchpad;
};
class Host {
  friend struct HostTest;
  Spi spi;
  nds_osd::Frame frame{"NDS", charfont};
  std::string kit, romdir, savedir;
  bool flip_vertical_menu = false;
  fs::path sd_root;
  nds_storage::Preferences storage_preferences;
  std::unique_ptr<StorageJob> storage_job;
  bool storage_quiet = false;
  std::function<void(const std::string &)> storage_done;
  std::function<void(const std::string &)> storage_error;
  bool storage_choices = false, choosing_firmware = false,
       storage_devices = false;
  struct StorageChoice {
    std::string label;
    std::function<void()> select;
  };
  std::vector<StorageChoice> storage_rows;
  std::vector<fs::path> game_paths;
  std::string storage_caption = "Storage", storage_detail;
  int save = -1, heartbeat = -1;
  std::string game;
  std::optional<nds_firmware::Media> firmware;
  bool native_firmware = false, firmware_slot_mounted = false;
  bool game_clock_seeded = false, game_clock_pending = false, game_clock_failed = false;
  uint32_t game_clock_sequence = 0;
  uint64_t game_clock_request_ms = 0;
  nds_clock::Date game_clock_request_time{};
  std::function<nds_clock::Date()> game_clock_now = nds_clock::localNow;
  std::function<uint64_t()> game_clock_millis = ms;
  bool game_clock_fallback = false, game_clock_offline_saved = false;
  bool game_clock_checkpoint_pending = false;
  uint64_t game_clock_fallback_ms = 0;
  bool firmware_failed = false, firmware_error_dialog = false;
  std::string firmware_error_title, firmware_error_text;
  uint64_t next_firmware_poll = 0;
  // Opt-in troubleshooting only. No firmware bytes or personal profile fields.
  bool firmware_diagnostics = false;
  uint64_t firmware_read_requests = 0, firmware_write_requests = 0;
  uint64_t firmware_reads_completed = 0, firmware_writes_durable = 0;
  uint32_t firmware_last_lba = 0;
  unsigned firmware_last_operation = 0, firmware_unique_lbas_logged = 0;
  std::array<bool, 512> firmware_lba_logged{};
  uint16_t status = 0;
  std::array<uint16_t, 8> full_status{};
  std::vector<Pad> pads;
  std::vector<BrowserEntry> roms;
  int browser_first = 0, browser_selected_row = -1, loading_progress = -1;
  uint64_t loading_started = 0;
  bool browse_expand = true;
  nds_osd::Row browser_base{}, footer_base{};
  std::array<nds_osd::Row, 16> osd_rows{};
  std::array<bool, 16> osd_row_valid{};
  uint64_t idle_since = 0;
  VersionFooter version_footer;
  fs::path currentdir, rom_browser_dir, core_root = "/media/fat";
  std::string selected_core;
  bool menu = true, browser = false, core_browser = false,
       system_menu = false, display_menu = false, touch_menu = false, dirty = true;
  bool reset_confirm = false;
  bool lid_closed = false; // Session state, deliberately never saved to NDS_v1.CFG.
  bool screen_peek = false; // Temporary display override; status keeps the selection.
  bool anti_alias = false;
  bool half_rows = false;
  bool quarter_3d = false;
  bool tiny_3d = false;
  bool render_off = false; // Diagnostic only; deliberately not persisted.
  nds4mister::GraphicsControl graphics_control{true};
  nds4mister::fps::Counter fps;
  nds4mister::fps::Mode fps_mode = nds4mister::fps::Off;
  nds4mister::fps::Counter::Rates fps_rates{{-1,-1,-1}};
  uint16_t fps_epoch = 0;
  static uint16_t fpsDigits(int rate) {
    // Two seven-segment digits, matching the scanout's abcdefg convention.
    static constexpr uint16_t digits[] = {126,48,109,121,51,91,95,112,127,123};
    if (rate < 0) return (1u << 7) | 1u;
    if (rate > 99) rate = 99;
    return (rate >= 10 ? digits[rate/10] << 7 : 0) | digits[rate%10];
  }
  bool direct_video_crt = true; // Shared with startup Advanced Options; CRT-safe default.
  bool video_flags_known = false;
  enum class LargePanel { None, Main, Touch };
  LargePanel large_panel = LargePanel::None;
  bool display_extensions = false, large_touch_supported = false, full_screen = false;
  // Transient status word flags. Saved CFG words keep their original layout.
  static constexpr uint16_t LARGE_LAYOUT = 1u << 1, FULL_SCREEN = 1u << 2;
  static constexpr uint16_t LAYOUT_MASK = 3u << 5;
  unsigned pixel_grid = 0;
  bool pixel_grid_supported = false, pixel_grid_available = false;
  int yc_target_sent = -2; // -2 unprobed, -1 unsupported, 0 Scaler, 1 CRT.
  TouchRotation touch_rotation = TouchRotation::Normal;
  unsigned touch_range = 0; // 100%, stored separately from FPGA status/mappings.
  unsigned touchpad_sensitivity = nds_touchpad::DEFAULT_SENSITIVITY;
  bool speed_hacks_available = false;
  unsigned speed_hacks = 0; // Internal configuration flags; applied on ROM load.
  static constexpr std::array<const char *, 8> SPEED_MODES{{"off", "lookup", "skip", "both",
      "bones", "lookup+bones", "skip+bones", "both+bones"}};
  static constexpr int TOUCH_ROTATION_CURSOR = 4, LID_CURSOR = 9,
                       RESET_CURSOR = 10, EXIT_CURSOR = 11,
                       SPLIT_CURSOR = 12, ANALOG_CURSOR = 13, DV_TARGET_CURSOR = 14,
                       DISPLAY_CURSOR = 15, TOUCH_RANGE_CURSOR = 16,
                       AA_CURSOR = 17, RESOLUTION_CURSOR = 18,
                       TOUCHPAD_SENSITIVITY_CURSOR = 19,
                       PIXEL_GRID_CURSOR = 20, SAVE_STATE_CURSOR = 21,
                       LOAD_STATE_CURSOR = 22, SAVE_SD_CURSOR = 23,
                       TOUCH_MENU_CURSOR = 24, SCALING_CURSOR = 25,
                       LAST_MAIN_CURSOR = SCALING_CURSOR;
  bool submenu() const { return display_menu || touch_menu; }
  enum class SDPolicy : unsigned { Off, OnOpen, Immediately };
  SDPolicy sd_policy = SDPolicy::Immediately;
  bool showStateRows() const {
    return independent_outputs_supported && !submenu();
  }
  bool stateMenu() const {
    return showStateRows() && !game.empty() && !native_firmware;
  }
  bool stateSelectable(int item) const {
    return stateMenu() && !lid_closed && !slot_cmd && !storage_job &&
           (item == SAVE_STATE_CURSOR || (item == LOAD_STATE_CURSOR && (slot_owned || slot_disk)));
  }
  int mainMenuRow(int item) const {
    // Stable option identities keep status bits and saved settings unchanged.
    // Only the visible rows differ between the main and Display options pages.
    // Legacy cores cannot enable split outputs. Reuse that inactive row so
    // the input setting and the notification/footer rows remain accessible.
    static constexpr std::array<int, LAST_MAIN_CURSOR + 1> standard{
        0, 1, 3, 4, 5, 6, 7, 8, 9, 12, 13, 15, -1, 11, -1, -1, 2, -1, -1, 10, -1};
    static constexpr std::array<int, LAST_MAIN_CURSOR + 1> crt{
        0, 1, 9, 3, 4, 5, 6, 7, 8, 12, 13, 15, -1, 11, -1, -1, 2, -1, -1, 10, -1};
    // Keep the main layout fixed. Disabled state rows are drawn but skipped by navigation.
    static constexpr std::array<int, LAST_MAIN_CURSOR + 1> independent{
        0, 1, 7, -1, -1, -1, -1, -1, -1, 12, 14, 15, -1, 8, -1, 9, -1, -1, -1, -1, -1, 3, 4, 5};
    static constexpr std::array<int, LAST_MAIN_CURSOR + 1> display{
        -1, -1, -1, 1, 2, 3, 4, 5, -1, -1, -1, 15, -1, -1, 7, -1, -1, 9, 10, -1, 11};
    if (item < 0 || item > LAST_MAIN_CURSOR) return -1;
    if (touch_menu) {
      switch (item) {
        case TOUCH_RANGE_CURSOR: return 1;
        case TOUCHPAD_SENSITIVITY_CURSOR: return 2;
        case EXIT_CURSOR: return 15;
        default: return -1;
      }
    }
    if (item == TOUCH_MENU_CURSOR) return showStateRows() ? 10 : -1;
    if (item == SCALING_CURSOR) return display_menu && display_extensions ? 5 : -1;
    if (item == optionCursor(2) && largeLayoutActive()) return -1;
    if (item == SAVE_SD_CURSOR) return showStateRows() ? independent[item] : -1;
    if (item == SAVE_STATE_CURSOR || item == LOAD_STATE_CURSOR)
      return stateSelectable(item) ? independent[item] : -1;
    if (item == DV_TARGET_CURSOR && !(video_flags & (1u << 10))) return -1;
    if (item == PIXEL_GRID_CURSOR && !pixel_grid_available) return -1;
    if (independent_outputs_supported) {
      if (item == ANALOG_CURSOR && (video_flags & (1u << 2))) return -1;
      int row = (display_menu ? display : independent)[item];
      if (display_menu && display_extensions && row >= 5 && row < 15) ++row;
      // Collapse the hidden Direct Video group, leaving one blank row after FPS.
      if (display_menu && !(video_flags & (1u << 10)) &&
          (item == AA_CURSOR || item == RESOLUTION_CURSOR || item == PIXEL_GRID_CURSOR))
        return row - 2;
      return row;
    }
    return ((status & CRT_TIMING) && !(status & INDEPENDENT_OUTPUTS) ? crt : standard)[item];
  }
  static int optionCursor(size_t option) {
    return option < 6 ? int(option) + 2 + (option >= 2) : int(option) + 6;
  }

  int nextMainMenuItem(int direction) const {
    int next = cursor;
    for (int item = 0; item <= LAST_MAIN_CURSOR; ++item)
      if (mainMenuRow(item) >= 0 &&
          (mainMenuRow(item) - mainMenuRow(cursor)) * direction > 0 &&
          (next == cursor ||
           (mainMenuRow(item) - mainMenuRow(next)) * direction < 0))
        next = item;
    return next != cursor ? next : direction > 0 ? (touch_menu ? TOUCH_RANGE_CURSOR : display_menu ? 3 : 0) : EXIT_CURSOR;
  }
  nds_video::Transmitter video_transmitter;
  nds_video::StablePacket video_packet;
  bool direct_video_metadata = false, video_osd_visible = false;
  bool video_write_failed = false;
  uint16_t video_flags = 0;
  bool independent_outputs_supported = false;
  void sendPixelGrid() {
    if (pixel_grid_supported)
      spi.cmd(Spi::IO, 0x4a, {uint16_t(0x5040 | pixel_grid)});
  }
  void initializePixelGrid() {
    const auto signature = spi.begin(Spi::IO, 0x4a);
    const auto capability = spi.word(0); // Read only: no 0x504x write token.
    spi.end();
    pixel_grid_supported = signature == 0x5047 && (capability & 0xff00) == 0x0100;
    pixel_grid_available = pixel_grid_supported && (capability & 1);
    sendPixelGrid();
  }
  void initializeVideoMetadata() {
    const auto signature = spi.begin(Spi::IO, 0x46);
    const auto flags = spi.word(0);
    const auto capability = spi.word(0);
    (void)spi.word(0); // native menu pixel mode
    const auto layouts = spi.word(0);
    spi.end();
    independent_outputs_supported = signature == 0x4456 && capability == 0x5350;
    large_touch_supported = independent_outputs_supported && layouts == 0x4c54;
    display_extensions = large_touch_supported || (independent_outputs_supported && layouts == 0x4c53);
    video_flags = signature == 0x4456 ? flags : 0;
    video_flags_known = true;
    initializePixelGrid();
    // The initial status write masks split output until capability is known.
    // Select independent native analog immediately, including old CRT-Off
    // settings and non-DV1 sessions, without waiting for a menu change.
    sendstatus();
    if (signature != 0x4456) return;
    video_flags = flags;
    if (!(flags & (1u << 10))) return;
    direct_video_metadata = video_transmitter.openInheritedBus();
    log(direct_video_metadata ? "DV1 metadata handoff ready" :
        "DV1 metadata unavailable: Main bus or DV1 packet missing");
  }
  void serviceVideoMetadata() {
    if (!direct_video_metadata) return;
    std::array<uint8_t, 31> packet{};
    auto geometry = nds_video::readGeometry(spi);
    geometry.native_menu_pixels = nds_video::readNativeMenuPixels(spi);
    if (!video_packet.ready(geometry, video_osd_visible, packet)) return;
    if (video_transmitter.writePacket(packet)) {
      video_packet.acknowledge(packet);
      video_write_failed = false;
    } else if (!video_write_failed) {
      log("DV1 metadata write failed; retrying");
      video_write_failed = true;
    }
  }
  std::vector<SystemMenuRow> system_rows;
  int system_first = 0;
  bool recent_view = false, recent_clear_confirm = false, recents_enabled = true;
  int recent_cursor = 0;
  std::vector<RecentFile> recent_entries;
  std::vector<fs::path> recent_paths;
  std::vector<bool> recent_available;
  int mapping_step = -1;
  int board_press_mapping_step = -1;
  std::string mapping_pad;
  std::string mapping_path, mapping_release_pad, mapping_release_path;
  int mapping_release_axis = -1;
  bool mapping_pending = false, mapping_ready = true;
  bool mapping_alternate = false, mapping_alternate_prompt = false;
  std::array<uint32_t, 32> new_map{};
  bool board_buttons_initialized = false, board_press_menu = false,
       board_press_mapping = false;
  uint32_t board_buttons_previous = 0, board_buttons_gesture = 0;
  static constexpr unsigned GAME_BUTTON_COUNT = 13;
  static constexpr unsigned VIDEO_LAYOUT_BUTTON = GAME_BUTTON_COUNT;
  static constexpr unsigned RESERVED_LID_SLOT = GAME_BUTTON_COUNT + 1;
  static constexpr unsigned MIC_BUTTON = GAME_BUTTON_COUNT + 2;
  static constexpr unsigned SCREEN_PEEK_BUTTON = GAME_BUTTON_COUNT + 3;
  static constexpr uint32_t LID_MASK = 1u << 13, MIC_MASK = 1u << 14;
  static constexpr uint32_t TOUCH_MASK = 1u << 12;
  // rc12's FPGA selects the right stick on a joystick Touch rising edge.
  // Route that button through the mouse protocol while a mouse owns position.
  bool touch_mouse_owner = false;
  unsigned touch_button_mouse = 0;
  uint16_t touch_analog_sent = 0;
  static constexpr std::array<const char *, GAME_BUTTON_COUNT + 3> button_names = {
      "Right", "Left", "Down", "Up",     "A",     "B",    "X",
      "Y",     "L",    "R",    "Select", "Start", "Touch", "Cycle Video Layout",
      "Blow into Mic", "Screen Peek"};
  // Keep the persisted 32-word mapping ABI: layout remains slot 13 and mic
  // remains slot 15. Slot 14 held the removed lid shortcut and is now ignored;
  // peek uses the previously unused slot 16.
  static constexpr std::array<unsigned, button_names.size()> button_slots = {
      0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, VIDEO_LAYOUT_BUTTON, MIC_BUTTON,
      SCREEN_PEEK_BUTTON};
  int cursor = 0, repeat_action = -1, repeat_code = -1;
  std::string repeat_pad;
  uint64_t next_repeat = 0, next_scroll = 0;
  unsigned scroll_offset = 0;
  uint32_t lastjoy = ~0u;
  uint64_t nextscan = 0, nextbeat = 0;
  int input_watch = -1;
  uint64_t reads = 0, writes = 0;
  uint64_t framebuffer_snapshot_sequence = 0;
  std::string message;
  static bool readmap(const fs::path &file, std::array<uint32_t, 32> &map) {
    std::ifstream stream(file, std::ios::binary);
    std::array<uint32_t, 32> temp{};
    if (!stream.read((char *)temp.data(), sizeof(temp)) || stream.peek() != EOF)
      return false;
    map = temp;
    return true;
  }
  void readCoreMap(Pad &p, const fs::path &config) {
    const auto name = "NDS_input_" + p.id + "_v3.map";
    if (!readmap(config / name, p.map)) readmap(config.parent_path() / name, p.map);
    // These standalone-only bindings have no meaning in an imported Main map.
    // Load private maps unchanged so existing layout/mic slots remain usable.
    p.map[VIDEO_LAYOUT_BUTTON] = p.map[RESERVED_LID_SLOT] = p.map[MIC_BUTTON] =
        p.map[SCREEN_PEEK_BUTTON] = 0;
    readmap(fs::path(kit) / "inputs" / name, p.map);
  }
  void atomicFile(const fs::path &path, const void *data, size_t size) {
    auto temp = path.string() + ".new";
    int fd = open(temp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    require(fd >= 0, "create settings");
    size_t done = 0;
    while (done < size) {
      auto n = write(fd, (const char *)data + done, size - done);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) break;
      done += size_t(n);
    }
    bool ok = done == size && fsync(fd) == 0;
    close(fd);
    require(ok, "save settings");
    fs::rename(temp, path);
    int directory = open(path.parent_path().c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    require(directory >= 0, "open config directory");
    ok = fsync(directory) == 0;
    close(directory);
    require(ok, "sync config directory");
  }
  static unsigned readSpeedHacks(const fs::path &path) {
    std::ifstream config(path);
    const std::string text((std::istreambuf_iterator<char>(config)), {});
    for (unsigned i = 0; i < SPEED_MODES.size(); ++i)
      if (text == "NDS-SpeedHacks-v1\n" + std::to_string(i) + "\n") return i;
    return 0;
  }
  void saveSettings() {
    if (independent_outputs_supported) status = independentDisplayStatus(status);
    status = cleanStatus(status);
    full_status[0] = status;
    atomicFile(fs::path(kit) / "NDS_v1.CFG", full_status.data(),
               sizeof(full_status));
    const std::string touch_config = "NDS-TouchRotation-v2\n" +
        std::string(TOUCH_ROTATION_NAMES[unsigned(touch_rotation)]) + "\n";
    atomicFile(fs::path(kit) / "NDS_touch.cfg", touch_config.data(), touch_config.size());
    const std::string state_config = "NDS-SaveState-v1\n" +
        std::to_string(unsigned(sd_policy)) + "\n";
    atomicFile(fs::path(kit) / "NDS_state.cfg", state_config.data(), state_config.size());
    const std::string stick_config = "NDS-StickRange-v1\n" +
        std::to_string(TOUCH_RANGE_PERCENT[touch_range]) + "\n";
    atomicFile(fs::path(kit) / "NDS_stick.cfg", stick_config.data(), stick_config.size());
    const std::string touchpad_config = "NDS-Touchpad-v1\n" +
        std::to_string(nds_touchpad::SENSITIVITY_PERCENT[touchpad_sensitivity]) + "\n";
    atomicFile(fs::path(kit) / "NDS_touchpad.cfg", touchpad_config.data(), touchpad_config.size());
    if (speed_hacks_available) {
      const std::string config = "NDS-SpeedHacks-v1\n" + std::to_string(speed_hacks) + "\n";
      atomicFile(fs::path(kit) / "NDS_speed.cfg", config.data(), config.size());
    }
    const std::string video_config = std::string("NDS-DirectVideo-v1\n") +
        (direct_video_crt ? "crt\n" : "retrotink\n");
    atomicFile(fs::path(kit) / "NDS_video.cfg", video_config.data(), video_config.size());
    const std::string fps_config = "NDS-FPS-v1\n" + std::to_string(fps_mode) + "\n";
    atomicFile(fs::path(kit) / "NDS_fps.cfg", fps_config.data(), fps_config.size());
    if (display_extensions) {
      const std::string display_config = displayConfig(large_panel, full_screen);
      atomicFile(fs::path(kit) / "NDS_display.cfg", display_config.data(), display_config.size());
    }
    const std::string grid_config = "NDS-PixelGrid-v1\n" + std::to_string(pixel_grid) + "\n";
    atomicFile(fs::path(kit) / "NDS_pixel_grid.cfg", grid_config.data(), grid_config.size());
    const std::string graphics_config = std::string("NDS-Graphics-v2\n") +
        (anti_alias ? "aa=on\n" : "aa=off\n") +
        (tiny_3d ? "rows=tiny\n" : quarter_3d ? "rows=quarter\n" : half_rows ? "rows=half\n" : "rows=native\n");
    atomicFile(fs::path(kit) / "NDS_graphics.cfg", graphics_config.data(), graphics_config.size());
    message.clear();
  }
  void serviceFramebufferMetadataRequest() {
    if (!framebuffer_metadata_requested) return;
    // Coalesce requests. Signals only set the flag, never access SPI/files.
    // Clear before work so a request during this snapshot remains pending.
    framebuffer_metadata_requested = 0;
    const auto sequence = ++framebuffer_snapshot_sequence;
    try {
      const auto begin_us = monotonic_us();
      const auto metadata = FramebufferMetadata::read(spi);
      const auto end_us = monotonic_us();
      auto live_status = full_status;
      live_status[0] = liveStatus();
      auto data = metadata.json(sequence, unsigned(getpid()), begin_us,
                                end_us, live_status);
      if (game_clock_seeded) {
        // An explicitly requested diagnostic snapshot runs through the owner;
        // no second process competes for GPIO/SPI or changes the DS clock.
        const auto clock_begin=monotonic_us();
        const auto clock=flushGameClock();
        const auto date=nds_clock::unpack(clock.bytes);
        std::ostringstream diagnostic;
        diagnostic << "{\"date\":[";
        for(unsigned i=0;i<date.size();++i) diagnostic << (i ? "," : "") << date[i];
        diagnostic << "],\"write_sequence\":" << clock.sequence
                   << ",\"begin_us\":" << clock_begin << ",\"end_us\":" << monotonic_us() << '}';
        data.insert(data.rfind("\n}"), ",\n  \"game_clock\": " + diagnostic.str());
      }
      if (firmware_diagnostics) {
        // This explicit snapshot runs inside the SPI owner's normal loop.
        // A diagnostic failure must not change firmware state or block video metadata.
        std::ostringstream diagnostic;
        diagnostic << "{\"read_requests\":" << firmware_read_requests
                   << ",\"write_requests\":" << firmware_write_requests
                   << ",\"reads_completed\":" << firmware_reads_completed
                   << ",\"writes_durable\":" << firmware_writes_durable
                   << ",\"last_lba\":" << firmware_last_lba
                   << ",\"last_operation\":" << firmware_last_operation
                   << ",\"unique_lbas_logged\":" << firmware_unique_lbas_logged;
        try {
          const auto state = firmwareControl();
          diagnostic << ",\"controller_status_available\":true,\"flags\":" << state.flags
                     << ",\"sequence\":" << state.sequence << ",\"error\":" << state.error;
          log("firmware diagnostic snapshot flags=" + std::to_string(state.flags) +
              " sequence=" + std::to_string(state.sequence) + " error=" + std::to_string(state.error) +
              " reads=" + std::to_string(firmware_reads_completed) +
              " writes_durable=" + std::to_string(firmware_writes_durable) +
              " last_lba=" + std::to_string(firmware_last_lba));
        } catch (const std::exception &error) {
          diagnostic << ",\"controller_status_available\":false";
          log(std::string("firmware diagnostic status unavailable: ") + error.what());
        }
        diagnostic << '}';
        data.insert(data.rfind("\n}"), ",\n  \"firmware_diagnostics\": " + diagnostic.str());
      }
      atomicFile(fs::path(kit) / "framebuffer-metadata.json", data.data(), data.size());
      const auto video = nds_video::readGeometry(spi);
      std::ostringstream video_json;
      video_json << "{\"width\":" << video.width << ",\"height\":" << video.height
                 << ",\"pixel_repeat\":" << video.repeat << ",\"de_h\":" << video.left
                 << ",\"de_v\":" << video.top << ",\"line_ticks_100mhz\":" << video.line_ticks
                 << ",\"frame_ticks_100mhz\":" << video.frame_ticks
                 << ",\"output_flags\":" << video_flags
                 << ",\"direct_video_target\":\"" << (direct_video_crt ? "crt" : "retrotink") << "\""
                 << ",\"selected_display_status\":" << selectedDisplayStatus()
                 << ",\"dv1_metadata_active\":" << (direct_video_metadata ? "true" : "false") << "}\n";
      const auto video_text = video_json.str();
      atomicFile(fs::path(kit) / "video-output-metadata.json", video_text.data(), video_text.size());
      log("framebuffer metadata snapshot=" + std::to_string(sequence));
    } catch (const std::exception &e) {
      // Diagnostics must not force recovery or repeatedly retry a failed read.
      log("framebuffer metadata snapshot=" + std::to_string(sequence) +
          " failed: " + e.what());
    }
  }
  fs::path storageConfig() const { return sd_root / "config/NDS_storage.cfg"; }
  void saveStorage() {
    const auto data = storage_preferences.encode();
    fs::create_directories(storageConfig().parent_path());
    atomicFile(storageConfig(), data.data(), data.size());
  }
  void showStorageChoices(std::string title, std::vector<StorageChoice> rows) {
    storage_caption = std::move(title);
    storage_detail.clear();
    storage_rows = std::move(rows);
    storage_choices = true;
    browser = core_browser = recent_view = false;
    cursor = browser_first = 0;
    dirty = true;
  }
  void storageFailure(const std::string &error,
                      const std::function<void()> &retry) {
    log("storage: " + error);
    showStorageChoices("Storage unavailable",
                       {{"Retry", retry},
                        {"Browse...", [this] { chooseStorageVolumes(); }},
                        {"Back", [this] {
                           storage_choices = false;
                           closeBrowser();
                           dirty = true;
                         }}});
    storage_detail = error;
  }
  void startStorage(const std::function<std::string()> &work,
                    std::function<void(const std::string &)> done,
                    std::function<void(const std::string &)> error = {},
                    bool quiet = false) {
    storage_job.reset();
    storage_quiet = quiet;
    storage_done = std::move(done);
    storage_error = std::move(error);
    try {
      storage_job = std::make_unique<StorageJob>(work);
    } catch (const std::exception &e) {
      if (storage_error)
        storage_error(e.what());
      else
        message = e.what();
    }
    dirty = true;
  }
  void pollStorage() {
    if (!storage_job)
      return;
    try {
      auto result = storage_job->poll();
      if (!result)
        return;
      storage_job.reset();
      auto done = std::move(storage_done);
      dirty = true;
      if (done)
        done(*result);
    } catch (const std::exception &e) {
      storage_job.reset();
      storage_done = {};
      auto error = std::move(storage_error);
      dirty = true;
      if (error)
        error(e.what());
      else
        storageFailure(e.what(), [this] { chooseStorageVolumes(); });
    }
  }
  // Both Load *.NDS and Boot DS firmware use the normal file browser.
  // The empty parent at a mounted volume's root leads to the device list;
  // its own ".." returns to the NDS menu rather than exposing Linux internals.
  void finishStorageBrowser() {
    browser = true;
    core_browser = recent_view = storage_choices = system_menu = display_menu = touch_menu = false;
    cursor = browser_first = 0;
    scroll_offset = 0;
    next_scroll = ms() + 1000;
    dirty = true;
  }
  void chooseStorageVolumes() {
    const auto sd = sd_root;
    startStorage(
        [sd] {
          nds_storage::Fields fields;
          for (const auto &v : nds_storage::volumes(sd)) {
            fields.push_back(v.path.string());
            fields.push_back(v.path == sd ? "fat"
                             : v.path.parent_path() == "/media"
                                 ? v.path.filename().string()
                                 : v.path.string());
          }
          return nds_storage::pack(fields);
        },
        [this](const std::string &data) {
          const auto f = nds_storage::unpack(data);
          roms = {{"..", true}};
          game_paths = {fs::path{}};
          for (size_t i = 0; i + 1 < f.size(); i += 2) {
            roms.push_back({f[i + 1], true});
            game_paths.emplace_back(f[i]);
          }
          storage_devices = true;
          currentdir.clear();
          finishStorageBrowser();
        });
  }
  void discoverGames() {
    const auto sd = sd_root;
    startStorage(
        [sd] {
          nds_storage::Fields f;
          for (const auto &l : nds_storage::discover(nds_storage::volumes(sd)))
            f.push_back(l.path);
          return nds_storage::pack(f);
        },
        [this](const std::string &data) {
          const auto f = nds_storage::unpack(data);
          if (f.size() == 1)
            browseGames(f.front());
          else
            chooseStorageVolumes();
        },
        [this](const std::string &error) {
          storageFailure(error, [this] { discoverGames(); });
        });
  }
  void openGames() {
    choosing_firmware = false;
    // Only this session's running cartridge overrides the remembered folder.
    // A fresh host has no game and keeps the normal top-of-folder selection.
    if (!game.empty() && !native_firmware) {
      browseGames(fs::path(game).parent_path());
      return;
    }
    if (storage_preferences.games.empty()) {
      discoverGames();
      return;
    }
    const auto pref = storage_preferences;
    const auto sd = sd_root;
    startStorage(
        [pref, sd] {
          const auto root =
              nds_storage::resolve(pref.games, nds_storage::volumes(sd));
          // Accept the first candidate's root + last-subfolder format as well.
          auto dir = root / pref.last;
          std::error_code ec;
          if (!fs::is_directory(dir, ec))
            dir = root;
          return dir.string();
        },
        [this](const std::string &data) { browseGames(data); },
        [this](const std::string &error) {
          storageFailure(error, [this] { openGames(); });
        });
  }
  void openFirmware() {
    choosing_firmware = true;
    if (storage_preferences.firmware.empty()) {
      openFirmwareBrowser(true);
      return;
    }
    const auto location = storage_preferences.firmware;
    const auto sd = sd_root;
    // Probe removable/network storage in the cancellable reader, never in
    // the SPI owner. Missing files open the browser without holding the game.
    startStorage(
        [location, sd] {
          const auto source =
              nds_storage::resolve(location, nds_storage::volumes(sd));
          bool ready = true;
          for (const char *name : {"bios7.bin", "bios9.bin", "firmware.bin"}) {
            std::error_code ec;
            if (!fs::is_regular_file(source / name, ec))
              ready = false;
          }
          return nds_storage::pack({source.string(), ready ? "1" : "0"});
        },
        [this](const std::string &data) {
          const auto f = nds_storage::unpack(data);
          if (f.at(1) == "1")
            requestFirmware();
          else
            browseGames(f.at(0));
        },
        [this](const std::string &error) {
          log("remembered firmware unavailable: " + error);
          chooseStorageVolumes();
        }, true);
  }
  void openFirmwareBrowser(bool browse_unavailable = false) {
    choosing_firmware = true;
    const auto pref = storage_preferences;
    const auto sd = sd_root;
    const auto fallback = romdir;
    startStorage(
        [pref, sd, fallback] {
          const auto &location =
              pref.firmware.empty() ? pref.games : pref.firmware;
          return location.empty()
                     ? fallback
                     : nds_storage::resolve(location, nds_storage::volumes(sd))
                           .string();
        },
        [this](const std::string &data) { browseGames(data); },
        [this, browse_unavailable](const std::string &error) {
          if (browse_unavailable)
            chooseStorageVolumes();
          else
            storageFailure(error, [this] { openFirmwareBrowser(); });
        });
  }
  void browseGames(const fs::path &path) {
    const auto sd = sd_root;
    const bool firmwareMode = choosing_firmware;
    startStorage(
        [path, sd, firmwareMode] {
          const auto volumes = nds_storage::volumes(sd);
          const auto location = nds_storage::locate(path, volumes);
          const auto listing = nds_storage::directory(
              location.path, location.volume, false, firmwareMode);
          fs::path parent;
          const auto up = fs::path(location.path).parent_path();
          try {
            (void)nds_storage::owner(up, volumes);
            parent = up;
          } catch (const std::exception &) {
          }
          auto f = location.fields();
          f.push_back(parent.string());
          f.insert(f.end(), listing.begin() + 1, listing.end());
          return nds_storage::pack(f);
        },
        [this, firmwareMode](const std::string &data) {
          const auto f = nds_storage::unpack(data);
          const auto location = nds_storage::Location::parse(f);
          currentdir = location.path;
          roms = {{"..", true}};
          game_paths = {fs::path(f.at(4))};
          for (size_t i = 5; i + 1 < f.size(); i += 2) {
            roms.push_back({f[i], f[i + 1] == "1", firmwareMode});
            game_paths.push_back(currentdir / f[i]);
          }
          const auto previous = storage_preferences.encode();
          if (firmwareMode)
            storage_preferences.firmware = location;
          else {
            storage_preferences.games = location;
            storage_preferences.last = ".";
            romdir = location.path;
          }
          if (previous != storage_preferences.encode())
            saveStorage();
          storage_devices = false;
          finishStorageBrowser();
          if (!firmwareMode && !native_firmware && !game.empty()) {
            const auto active = fs::path(game).lexically_normal();
            for (size_t i = 0; i < game_paths.size(); ++i)
              if (!roms[i].directory && game_paths[i].lexically_normal() == active) {
                cursor = int(i);
                break;
              }
          }
        },
        [this, path](const std::string &error) {
          storageFailure(error, [this, path] { browseGames(path); });
        });
  }
  void requestFirmware() {
    choosing_firmware = true;
    const auto preferences = storage_preferences;
    const auto sd = sd_root;
    const auto fallback = romdir;
    startStorage(
        [preferences, sd, fallback] {
          const auto locations = nds_storage::volumes(sd);
          const auto &pref = preferences.firmware.empty()
                                 ? preferences.games
                                 : preferences.firmware;
          const auto source = pref.empty()
                                  ? fs::path(fallback)
                                  : nds_storage::resolve(pref, locations);
          const auto originals = nds_firmware::Media::readOriginals(source);
          nds_storage::Fields f;
          for (const auto *bytes :
               {&originals.bios7, &originals.bios9, &originals.firmware})
            f.emplace_back(reinterpret_cast<const char *>(bytes->data()),
                           bytes->size());
          for (const auto &id : originals.identities) {
            f.push_back(std::to_string(id.first));
            f.push_back(std::to_string(id.second));
          }
          return nds_storage::pack(f);
        },
        [this](const std::string &data) {
          auto f = nds_storage::unpack(data);
          if (f.size() != 9)
            throw std::runtime_error("Incomplete firmware read");
          nds_firmware::Media::Originals originals;
          originals.bios7.assign(f[0].begin(), f[0].end());
          originals.bios9.assign(f[1].begin(), f[1].end());
          originals.firmware.assign(f[2].begin(), f[2].end());
          for (size_t i = 3; i < 9; i += 2)
            originals.identities.emplace_back(std::stoull(f[i]),
                                              std::stoull(f[i + 1]));
          if (firmware)
            firmware->setOriginals(std::move(originals));
          else
            firmware.emplace(nds_firmware::Media::openPrepared(
                std::move(originals), firmwarePath()));
          storage_choices = false;
          try {
            bootFirmware();
          } catch (const std::exception &e) {
            firmwareError("Cannot boot DS firmware", e.what());
          }
        },
        [this](const std::string &error) {
          log("firmware source: " + error);
          showStorageChoices("BIOS/firmware unavailable",
                             {{"Retry", [this] { requestFirmware(); }},
                              {"Browse...", [this] { openFirmwareBrowser(); }},
                              {"Back", [this] {
                                 storage_choices = false;
                                 closeBrowser();
                                 dirty = true;
                               }}});
          storage_detail = error;
          firmware_error_text = error;
        }, true);
  }
  void drawStorage() {
    frame.setTitle(storage_job ? "Reading storage" : storage_caption);
    if (storage_job) {
      for (int y = 0; y < 16; ++y)
        line(y,
             y == 6    ? " Reading storage..."
             : y == 15 ? "           Cancel"
                       : "",
             y == 15);
    } else {
      std::array<std::string, 16> rows{};
      for (size_t i = 0; i < 8 && i * 28 < storage_detail.size(); ++i)
        rows[i + 1] = " " + storage_detail.substr(i * 28, 28);
      for (size_t i = 0; i < storage_rows.size() && i < 4; ++i)
        rows[i + 11] = " " + storage_rows[i].label;
      for (int y = 0; y < 16; ++y)
        line(y, rows[y], y == cursor + 11);
    }
    osd(true);
    dirty = false;
  }
  bool storageAction(int a) {
    if (!storage_job && !storage_choices)
      return false;
    if (storage_job) {
      if ((!storage_quiet && a == 2) || a == 3 || a == 4) {
        storage_job.reset();
        storage_done = {};
        storage_error = {};
        storage_choices = false;
        closeBrowser();
        dirty = true;
      }
      return true;
    }
    if (a == 3 || a == 4) {
      storage_choices = false;
      closeBrowser();
      dirty = true;
      return true;
    }
    const auto count = int(storage_rows.size());
    if (a == 0 && count)
      cursor = (cursor + count - 1) % count;
    if (a == 1 && count)
      cursor = (cursor + 1) % count;
    if (a == 2 && count) {
      auto select = storage_rows.at(cursor).select;
      select();
    }
    dirty = true;
    return true;
  }
  fs::path recentConfig() const {
    return sd_root / "config" /
        ("NDS_recent_" + std::to_string(LOAD_RECENT_INDEX) + ".cfg");
  }
  std::map<std::string, nds_storage::Location> recentLocations() const {
    const auto file = sd_root / "config/NDS_recent_locations.cfg";
    std::ifstream in(file);
    if (!in)
      return {};
    const auto fields = nds_storage::unpack(
        std::string(std::istreambuf_iterator<char>(in), {}));
    if (fields.size() % 5 || fields.size() > 80)
      throw std::runtime_error("Invalid recent storage locations");
    std::map<std::string, nds_storage::Location> result;
    for (size_t i = 0; i < fields.size(); i += 5)
      result[fields[i]] = nds_storage::Location::parse(fields, i + 1);
    return result;
  }
  void rememberLocation(const fs::path &path,
                        const std::vector<RecentFile> &entries) {
    auto locations = recentLocations();
    const auto directory = fs::absolute(path).parent_path().lexically_normal();
    const auto volumes = nds_storage::volumes(sd_root);
    const auto &volume = nds_storage::owner(directory, volumes);
    locations[directory.string()] = {
        directory.string(), volume.path.string(), volume.id,
        directory.lexically_relative(volume.path).string()};
    std::map<std::string, nds_storage::Location> kept;
    for (const auto &entry : entries) {
      auto p = fs::path(entry.directory);
      if (!p.is_absolute())
        p = sd_root / p;
      auto it = locations.find(p.lexically_normal().string());
      if (it != locations.end())
        kept.insert(*it);
    }
    nds_storage::Fields fields;
    for (const auto &[key, location] : kept) {
      fields.push_back(key);
      auto f = location.fields();
      fields.insert(fields.end(), f.begin(), f.end());
    }
    const auto data = nds_storage::pack(fields);
    fs::create_directories(sd_root / "config");
    atomicFile(sd_root / "config/NDS_recent_locations.cfg", data.data(),
               data.size());
  }
  void writeRecents(const std::vector<RecentFile> &entries) {
    const auto data = RecentFiles::encode(entries);
    fs::create_directories(recentConfig().parent_path());
    atomicFile(recentConfig(), data.data(), data.size());
    if (entries.empty()) {
      const auto empty = nds_storage::pack({});
      atomicFile(sd_root / "config/NDS_recent_locations.cfg", empty.data(),
                 empty.size());
    }
  }
  void remember(const fs::path &path) {
    if (!recents_enabled) return;
    // Share Main's list; reload before updating, so switching frontends never
    // discards the other frontend's history. A bad list is left untouched.
    auto entries = RecentFiles::read(recentConfig());
    auto dir = fs::absolute(path).parent_path().lexically_relative(sd_root);
    if (dir.empty() || *dir.begin() == "..")
      dir = fs::absolute(path).parent_path();
    RecentFiles::prepend(entries, {dir.string(), path.filename().string(), path.stem().string()});
    rememberLocation(path, entries);
    writeRecents(entries);
  }
  bool usableRecent(const fs::path &path) const {
    std::error_code ec;
    const auto canonical = fs::canonical(path, ec);
    if (ec)
      return false;
    try {
      (void)nds_storage::owner(canonical, nds_storage::volumes(sd_root));
    } catch (...) {
      return false;
    }
    auto ext = path.extension().string();
    std::transform(ext.begin(), ext.end(), ext.begin(), ::tolower);
    if (ext != ".nds" || !fs::is_regular_file(canonical, ec) || ec)
      return false;
    const auto size = fs::file_size(canonical, ec);
    return !ec && RomReader::validSize(size);
  }
  void openRecents() {
    choosing_firmware = false;
    if (!recents_enabled)
      return;
    try {
      recent_entries = RecentFiles::read(recentConfig());
      if (recent_entries.empty()) {
        message = " No recent files";
        return;
      }
      recent_paths.clear();
      recent_available.clear();
      roms.clear();
      for (const auto &entry : recent_entries) {
        auto path = fs::path(entry.directory) / entry.name;
        if (!path.is_absolute())
          path = sd_root / path;
        recent_paths.push_back(path);
        roms.push_back({entry.label, false});
      }
      auto paths = recent_paths;
      const auto pref = storage_preferences.games;
      const auto identities = recentLocations();
      startStorage(
          [this, paths, pref, identities] {
            nds_storage::Fields result;
            fs::path resolved;
            try {
              if (!pref.empty())
                resolved =
                    nds_storage::resolve(pref, nds_storage::volumes(sd_root));
            } catch (...) {
            }
            const auto volumes = nds_storage::volumes(sd_root);
            for (auto path : paths) {
              bool found = true;
              const auto identity = identities.find(
                  path.parent_path().lexically_normal().string());
              if (identity != identities.end()) {
                try {
                  path = nds_storage::resolve(identity->second, volumes) /
                         path.filename();
                } catch (...) {
                  found = false;
                }
              } else if (!resolved.empty() &&
                         nds_storage::inside(path, pref.path))
                path = resolved / path.lexically_relative(pref.path);
              result.push_back(path.string());
              result.push_back(found && usableRecent(path) ? "1" : "0");
            }
            return nds_storage::pack(result);
          },
          [this](const std::string &data) {
            const auto f = nds_storage::unpack(data);
            for (size_t i = 0; i + 1 < f.size(); i += 2) {
              recent_paths[i / 2] = f[i];
              recent_available.push_back(f[i + 1] == "1");
            }
            browser = recent_view = true;
            storage_choices = core_browser = system_menu = display_menu = touch_menu = false;
            cursor = browser_first = 0;
            scroll_offset = 0;
            next_scroll = ms() + 1000;
            dirty = true;
          });
    } catch (const std::exception &e) {
      message = " Cannot read recent files";
      log(e.what());
    }
  }
  void loadRecent() {
    const auto selected = cursor;
    if (!recent_available.at(selected))
      return;
    const auto path = recent_paths.at(selected);
    const auto records = recentLocations();
    const auto &entry = recent_entries.at(selected);
    auto original = fs::path(entry.directory);
    if (!original.is_absolute())
      original = sd_root / original;
    const auto record = records.find(original.lexically_normal().string());
    const auto identity =
        record == records.end() ? nds_storage::Location{} : record->second;
    startStorage(
        [this, path, identity] {
          if (!identity.empty()) {
            try {
              if (nds_storage::resolve(identity,
                                       nds_storage::volumes(sd_root)) !=
                  path.parent_path())
                return std::string("0");
            } catch (...) {
              return std::string("0");
            }
          }
          return std::string(usableRecent(path) ? "1" : "0");
        },
        [this, path, selected](const std::string &result) {
          recent_available.at(selected) = result == "1";
          if (result == "1") {
            try {
              load(path.string());
            } catch (const std::exception &e) {
              firmwareError("Cannot load game", e.what());
            }
          }
        });
  }
  void browse(const fs::path &where) {
    const auto root = fs::weakly_canonical(core_browser ? core_root : fs::path(romdir));
    currentdir = fs::weakly_canonical(where);
    roms.clear();
    if (currentdir != root)
      roms.push_back({"..", true});
    std::vector<BrowserEntry> entries;
    std::error_code ec;
    for (auto &e : fs::directory_iterator(currentdir, ec)) {
      beat();
      if (e.path().filename().string().front() == '.')
        continue;
      auto target = fs::weakly_canonical(e.path(), ec);
      if (ec)
        continue;
      auto relative = target.lexically_relative(root);
      if (relative.empty() || *relative.begin() == "..")
        continue;
      if (e.is_directory(ec))
        entries.push_back({e.path().filename().string(), true});
      else if (e.is_regular_file(ec)) {
        std::string ext = e.path().extension().string();
        std::transform(ext.begin(), ext.end(), ext.begin(), ::tolower);
        auto size = e.file_size(ec);
        const bool accepted = core_browser
            ? (ext == ".rbf" || ext == ".mra" || ext == ".mgl") && size > 0
            : ext == ".nds" && RomReader::validSize(size);
        if (!ec && accepted)
          entries.push_back({e.path().filename().string(), false});
      }
    }
    std::sort(entries.begin(), entries.end(),
              [](const BrowserEntry &a, const BrowserEntry &b) {
                if (a.directory != b.directory)
                  return a.directory;
                std::string x = a.name, y = b.name;
                std::transform(x.begin(), x.end(), x.begin(), ::tolower);
                std::transform(y.begin(), y.end(), y.begin(), ::tolower);
                return x < y;
              });
    roms.insert(roms.end(), entries.begin(), entries.end());
    cursor = 0;
    browser_first = 0;
    scroll_offset = 0;
    next_scroll = ms() + 1000;
    dirty = true;
  }
  void openCoreBrowser() {
    rom_browser_dir = currentdir;
    browser = core_browser = true;
    const auto console = core_root / "_Console";
    browse(fs::is_directory(console) ? console : core_root);
  }
  void closeBrowser() {
    const bool was_firmware = choosing_firmware && !core_browser;
    choosing_firmware = storage_devices = false;
    if (core_browser) currentdir = rom_browser_dir;
    system_menu = core_browser;
    browser = core_browser = recent_view = recent_clear_confirm = false;
    cursor = was_firmware ? 1 : 0;
  }
  void selectCore(const fs::path &path) {
    const auto target = fs::canonical(path);
    const auto relative = target.lexically_relative(fs::canonical(core_root));
    const auto name = target.string();
    auto ext = target.extension().string();
    std::transform(ext.begin(), ext.end(), ext.begin(), ::tolower);
    require(!relative.empty() && *relative.begin() != ".." &&
                fs::is_regular_file(target) && fs::file_size(target) > 0 &&
                (ext == ".rbf" || ext == ".mra" || ext == ".mgl") &&
                name.find_first_of("\r\n") == std::string::npos && name.size() < 1000,
            "selected core");
    // The supervisor consumes this only after a clean exit. run() drains
    // cartridge writes and persists the request before releasing SPI.
    selected_core = name;
    running = 0;
    log("core selected " + name);
  }
  void beat() {
    uint64_t t = ms();
    if (t >= nextbeat) {
      RomReader::reap();
      StorageJob::reap();
      std::string s = std::to_string(t);
      require(pwrite(heartbeat, s.data(), s.size(), 0) == (ssize_t)s.size(),
              "heartbeat write");
      require(ftruncate(heartbeat, s.size()) == 0, "heartbeat truncate");
      nextbeat = t + 500;
      serviceVideoMetadata();
      if (game_clock_seeded) {
        try { serviceGameClock(); }
        catch (const std::exception &e) {
          if (!game_clock_failed) firmwareError("Game clock save failed", e.what());
          game_clock_failed = true;
        }
      }
    }
  }
  bool crtDirectVideo() const {
    return (video_flags & (1u << 10)) && direct_video_crt;
  }
  static std::string displayConfig(LargePanel panel, bool full) {
    const char *layout = panel == LargePanel::Main ? "large-main" :
                         panel == LargePanel::Touch ? "large-touch" : "standard";
    return std::string("NDS-Display-v1\n") + layout + (full ? "\nfull-screen\n" : "\ninteger\n");
  }
  bool largeLayoutActive() const {
    return display_extensions && !crtDirectVideo() && !(status & LAYOUT_MASK) &&
           (large_panel == LargePanel::Main || (large_panel == LargePanel::Touch && large_touch_supported));
  }
  uint16_t largePanelOrder() const {
    return large_panel == LargePanel::Touch ? 1u << 7 : 0;
  }
  uint16_t selectedDisplayStatus() const {
    auto requested = uint16_t(status | REQUIRED_STATUS);
    if (independent_outputs_supported) requested = independentDisplayStatus(requested);
    else requested &= ~INDEPENDENT_OUTPUTS;
    // Keep the first host write safe before output discovery. Later, restrict
    // only HDMI Direct Video aimed at a CRT. Saved combined layouts survive
    // this wire-only override and return when the target is changed to Scaler.
    if (!video_flags_known || crtDirectVideo()) {
      requested |= CRT_TIMING;
      if (!(requested & (1u << 6))) requested = (requested & ~(3u << 5)) | (2u << 5);
    }
    return normalizeDisplayStatus(requested);
  }
  // The shortcut visits both orders for each equal-size dual layout.
  // Store the visible order in status so Save Settings and touch mapping
  // see it. The second press restores the starting order before advancing.
  bool cycled_order = false;
  void cycleDigitalLayout() {
    constexpr uint16_t order = 1u << 7;
    if (!(selectedDisplayStatus() & (1u << 6)) && !largeLayoutActive()) {
      status ^= order;
      if (!cycled_order) {
        cycled_order = true;
        return;
      }
    }
    changeDigitalLayout(1);
  }
  void changeDigitalLayout(int direction) {
    cycled_order = false;
    if (crtDirectVideo()) {
      const auto selected = selectedDisplayStatus();
      status = (status & ~LAYOUT_MASK) | ((selected ^ (1u << 5)) & LAYOUT_MASK);
      large_panel = LargePanel::None;
    } else if (display_extensions) {
      // Keep the legacy two-bit layout and saved Screen Order intact. Both
      // large layouts use the side raster and select the left panel on the wire.
      struct Layout { unsigned bits; LargePanel enlarged; };
      static constexpr Layout choices[] = {
        {0, LargePanel::None}, {1, LargePanel::None},
        {0, LargePanel::Main}, {0, LargePanel::Touch},
        {2, LargePanel::None}, {3, LargePanel::None}
      };
      const unsigned bits = (status & LAYOUT_MASK) >> 5;
      const auto enlarged = largeLayoutActive() ? large_panel : LargePanel::None;
      auto current = std::find_if(std::begin(choices), std::end(choices), [=](Layout layout) {
        return layout.bits == bits && layout.enlarged == enlarged;
      });
      if (current == std::end(choices)) return;
      const unsigned step = direction < 0 ? std::size(choices) - 1 : 1;
      unsigned i = current - std::begin(choices);
      do {
        i = (i + step) % std::size(choices);
      } while (choices[i].enlarged == LargePanel::Touch && !large_touch_supported);
      large_panel = choices[i].enlarged;
      status = (status & ~LAYOUT_MASK) | (choices[i].bits << 5);
    } else {
      status = changeOption(status, CORE_OPTIONS[0], direction);
      if ((status & CRT_TIMING) && !(status & INDEPENDENT_OUTPUTS) && !(status & (1u << 6)))
        status = (status & ~(3u << 5)) | ((direction < 0 ? 3u : 2u) << 5);
    }
  }
  uint16_t liveStatus() const {
    const auto selected = selectedDisplayStatus();
    // Layouts 2/3 are the individual panels. Flipping bit 5 exchanges them
    // without changing timing, rotation, screen order or the saved selection.
    auto live = selected;
    if (screen_peek) {
      if (selected & (1u << 6)) live ^= 1u << 5;
      if (selected & INDEPENDENT_OUTPUTS) live ^= ANALOG_TOUCH;
    }
    // vga_scaler disables the FPGA's split scanout. In that mode the legacy
    // CRT flag would clamp the shared HDMI/scaled-VGA image to one panel.
    // Ignore it on the wire while keeping saved settings intact.
    if (video_flags_known && independent_outputs_supported && (video_flags & (1u << 2)) && !crtDirectVideo())
      live &= ~CRT_TIMING;
    // Direct Video bypasses the internal scaler and keeps native CRT timing.
    live &= ~(LARGE_LAYOUT | FULL_SCREEN);
    if (largeLayoutActive()) live = (live & ~(1u << 7)) | LARGE_LAYOUT | largePanelOrder();
    if (display_extensions && full_screen && !(video_flags & (1u << 10))) live |= FULL_SCREEN;
    // Reserve the six-line strip before scaling and rotation.
    return fps_mode == nds4mister::fps::Off ? live & ~FPS_ENABLED : live | FPS_ENABLED;
  }
  void syncScreenPeek() {
    bool held = false;
    if (!menu)
      for (const auto &p : pads) {
        if (p.disconnected) continue;
        const auto binding = p.map[SCREEN_PEEK_BUTTON];
        const unsigned lo = binding & 65535, hi = binding >> 16;
        held |= p.pressed[KEY_F10] ||
                (lo && lo < p.pressed.size() && p.pressed[lo]) ||
                (hi && hi < p.pressed.size() && p.pressed[hi]);
      }
    const auto before = liveStatus();
    screen_peek = held;
    if (liveStatus() != before) sendstatus();
  }
  void sendstatus() {
    // Preserve transient reset bit0 while overriding legacy Engine B Off.
    if (independent_outputs_supported) status = independentDisplayStatus(status);
    status = normalizeDisplayStatus(status | REQUIRED_STATUS);
    spi.begin(Spi::IO, 0x1e);
    spi.word(liveStatus());
    // Never persist sample data in the user settings. Toggle all three
    // epoch bits together so the scanout can ignore a partial SPI write.
    if (fps_mode != nds4mister::fps::Off) {
      fps_epoch ^= 0x8000;
      spi.word(fps_epoch | 0x4000 | fpsDigits(fps_rates[0]));
      spi.word(fps_epoch | fpsDigits(fps_rates[1]));
      spi.word(fps_epoch | (fps_mode == nds4mister::fps::Detailed ? 0x4000 : 0) |
               fpsDigits(fps_rates[2]));
    } else {
      for (int i = 1; i <= 3; ++i) spi.word(full_status[i]);
    }
    for (int i = 4; i < 8; ++i) spi.word(full_status[i]);
    spi.end();
    if (video_flags_known && yc_target_sent != -1) {
      const int target = crtDirectVideo() ? 1 : 0;
      if (target != yc_target_sent)
        yc_target_sent = nds_video::setCrtYcTarget(spi, target) ? target : -1;
    }
  }
  #include "test_slot/host.inc"
  void joy(uint32_t j) {
    j &= ~(15u<<16);
    if (slot_cmd) j=uint32_t(slot_cmd)<<16;
    if (lid_closed) j |= LID_MASK;
    if (j != lastjoy) {
      spi.cmd(Spi::IO, 2, {uint16_t(j), uint16_t(j >> 16)});
      lastjoy = j;
    }
  }
  void toggleLid() {
    lid_closed = !lid_closed;
    joy(menu ? 0 : (lastjoy & ~LID_MASK));
    dirty = true;
    log(lid_closed ? "lid closed" : "lid opened");
  }
  void clearConsoleInputs() {
    lid_closed = false;
    // A reset/new ROM must not inherit a held microphone or DS button.
    for (auto &p : pads) {
      p.pressed.fill(false);
      p.joy = p.menujoy = p.combo = 0;
    }
    syncScreenPeek();
    neutralInput();
  }
  void reset() {
    slot_cache.reset();
    slot_pending=slot_on_open=slot_owned=false;
    requireHostSaveProfile();
    firmwareControl(1);
    clearConsoleInputs();
    flushFirmware();
    if (native_firmware) uploadNativeFirmwareAssets();
    else uploadDirectGameAssets();
    drain(450);
    status |= 1;
    sendstatus();
    usleep(20000);
    status &= ~1;
    sendstatus();
    firmwareControl(native_firmware ? 2 : 3);
    waitFirmware(native_firmware ? 0x43 : 3, native_firmware ? 0x42 : 0,
                 3000, "reset release");
    slotCheckFile();
    if (!native_firmware) slotStartCache();
    log("reset");
  }
  void osd(bool en, bool message_window = false) {
    if (fps.mode() != nds4mister::fps::Off) fps.set(nds4mister::fps::Off);
    fps_rates.fill(-1);
    video_osd_visible = en;
    if (!en) osd_row_valid.fill(false); // disable also clears FPGA highres
    if (!en) {
      spi.cmd(Spi::OSD, 0x40); // Hide both outputs and reset both row-height latches.
      return;
    }
    enableOsd(message_window);
  }
  void enableOsd(bool message_window) {
    // Scaled HDMI follows Video Rotation. DV1 also rotates its native digital
    // picture, but uses the VGA OSD command channel. Admit that path only on
    // the split-output core and the same DV1 flags as sys_top. Its independent
    // analog OSD is fixed upright in RTL and ignores the rotation word.
    // DVI, DV2, framebuffer and older cores retain the upright native menu.
    const unsigned rotation = (status >> 11) & 3;
    const uint16_t default_rotation = rotation == 1 ? 3 : rotation == 2 ? 1 : 0;
    const uint16_t hdmi_rotation = flip_vertical_menu && !message_window && default_rotation
        ? (default_rotation ^ 2u) : default_rotation;
    const bool native_dv1 = video_flags_known && independent_outputs_supported &&
        (video_flags & (1u << 10)) &&
        !(video_flags & ((1u << 7) | (1u << 12) | (1u << 13)));
    const uint16_t native_rotation = native_dv1 ? hdmi_rotation : 0;
    for (const auto &output : {std::pair{Spi::OSD_HDMI, hdmi_rotation},
                              std::pair{Spi::OSD_ANALOG, native_rotation}}) {
      spi.begin(output.first, message_window ? 0x49 : 0x41);
      for (int i=0; i<4; ++i) spi.word(0);
      spi.word(output.second);
      spi.end();
    }
  }
  void writeRow(int y, const nds_osd::Row &bytes) {
    if (osd_row_valid[y] && osd_rows[y] == bytes) return;
    spi.begin(Spi::OSD, 0x20 | y);
    for (auto byte : bytes)
      spi.word(byte);
    spi.end();
    osd_rows[y] = bytes;
    osd_row_valid[y] = true;
  }
  void serviceFps(uint64_t now) {
    using namespace nds4mister::fps;
    if (menu || video_osd_visible || (game.empty() && !native_firmware) ||
        fps_mode == Off || !fps.attached()) return;
    if (fps.mode() != fps_mode) fps.set(fps_mode);
    Counter::Rates rates{};
    if (!fps.poll(now, rates)) return;
    if (rates == fps_rates) return;
    fps_rates = rates;
    sendstatus();
  }
  void line(int y, std::string s, bool inverse = false, unsigned arrows = 0) {
    writeRow(y, frame.renderRow(y, s, inverse, arrows));
  }
  void drawBrowser() {
    if (recent_view) {
      frame.setTitle("Recent Files");
      browser_selected_row = cursor;
      for (int row = 0; row < 16; ++row) {
        std::string text;
        if (row < int(recent_entries.size())) {
          const auto &name = recent_entries[row].label;
          text = " " + name.substr(0, 27);
          if (name.size() > 27) text += char(22);
          if (!recent_available[row]) text.insert(text.begin(), char(0x0b));
        }
        auto bytes = frame.renderRow(row, text, row == cursor);
        writeRow(row, bytes);
        if (row == cursor) browser_base = bytes;
      }
      return;
    }
    frame.setTitle(core_browser        ? "Cores"
                   : choosing_firmware ? "Firmware"
                                       : "Select");
    const auto view = browserView(roms, cursor, browser_first, browse_expand, core_browser);
    browser_first = view.first;
    browser_selected_row = view.selected_row;
    for (int row = 0; row < 16; ++row) {
      const auto bytes = frame.renderRow(row, view.rows[row], view.selected[row], 0, view.markers[row]);
      writeRow(row, bytes);
      if (row == browser_selected_row) browser_base = bytes;
    }
  }
  void animateMenu(uint64_t now) {
    if (!menu || storage_job || storage_choices || mapping_step >= 0 || mapping_alternate_prompt ||
        reset_confirm || recent_clear_confirm || firmware_error_dialog)
      return;
    if (browser) {
      if (roms.empty() || browser_selected_row < 0 || now < next_scroll) return;
      if (recent_view) {
        const auto name = " " + recent_entries[cursor].label;
        if (!recent_available[cursor] || frame.textWidth(name) <= 28 * 8) return;
        scroll_offset = (scroll_offset + 1) % frame.scrollPeriod(name);
        next_scroll = now + 10;
        writeRow(cursor, frame.scrollRow(cursor, browser_base, name, scroll_offset, 232, true));
        return;
      }
      const auto &entry = roms[cursor];
      const auto name = browserName(entry, core_browser);
      const auto width = frame.textWidth(name);
      if (entry.directory ? width <= 21 * 8 : width <= 28 * 8 || (browse_expand && width < 55 * 8)) return;
      scroll_offset = (scroll_offset + 1) % frame.scrollPeriod(name);
      next_scroll = now + 10;
      writeRow(browser_selected_row, frame.scrollRow(browser_selected_row, browser_base,
               name, scroll_offset, entry.directory ? 176 : 232, true));
    } else if (!system_menu && !submenu()) { // Keep the submenu Back footer visible.
      if (auto footer = version_footer.advance(frame, footer_base, CORE_VERSION, now))
        writeRow(15, *footer);
    }
  }
  void beginLoading(const std::string &name) {
    // Disabling first clears the FPGA high-resolution latch from the 16-row
    // picker. Write ONLY rows 0..7 before enabling Main's message mode.
    osd(false);
    osd_row_valid.fill(false);
    configureMenuGlyphs();
    frame.setTitle("Loading", 8);
    const auto rows = renderLoadingFrame(frame, name, 0);
    for (int row = 0; row < 8; ++row) writeRow(row, rows[row]);
    loading_progress = 0;
    osd(true, true);
  }
  void updateLoading(uint64_t done, uint64_t total) {
    const auto progress = std::max(loading_progress, loadingProgress(done, total));
    if (progress == loading_progress) return;
    loading_progress = progress;
    line(4, loadingBar(progress));
  }
  void drawSystem() {
    frame.setTitle("System");
    const auto view = systemMenuView(system_rows, cursor, system_first);
    system_first = view.first;
    for (int y = 0; y < 16; ++y) {
      const auto &row = view.rows[y];
      const auto text = row.disabled ? std::string(1, char(0x0b)) + row.text : row.text;
      writeRow(y, frame.renderRow(y, text, y == view.selected, row.arrows, view.markers[y]));
    }
    osd(true);
    dirty = false;
  }
  void configureMenuGlyphs() {
    const unsigned rotation = (status >> 11) & 3;
    const bool native_dv1 = video_flags_known && independent_outputs_supported &&
        (video_flags & (1u << 10)) &&
        !(video_flags & ((1u << 7) | (1u << 12) | (1u << 13)));
    frame.setHalfWidthGlyphs(native_dv1 && ((status >> 5) & 3) == 1 &&
                            (rotation == 1 || rotation == 2));
  }
  void draw() {
    if (!menu)
      return;
    configureMenuGlyphs();
    if (storage_job || storage_choices) {
      if (storage_job && storage_quiet) {
        // Known firmware goes straight from the current menu to its normal
        // boot progress; do not flash a picker or generic storage overlay.
        dirty = false;
        return;
      }
      drawStorage();
      return;
    }
    if (browser && !recent_clear_confirm && !firmware_error_dialog) {
      drawBrowser();
      osd(true);
      dirty = false;
      return;
    }
    if (system_menu && mapping_step < 0 && !mapping_alternate_prompt && !reset_confirm && !recent_clear_confirm && !firmware_error_dialog) {
      drawSystem();
      return;
    }
    std::array<std::string, 16> rows{};
    int selected = -1;
    if (firmware_error_dialog) {
      frame.setTitle("Firmware");
      rows[1] = " " + firmware_error_title;
      std::string remaining = firmware_error_text;
      for (unsigned row = 3; row < 14 && !remaining.empty(); ++row) {
        size_t length = std::min<size_t>(28, remaining.size());
        if (length < remaining.size()) {
          const auto space = remaining.rfind(' ', length);
          if (space != std::string::npos && space) length = space;
        }
        rows[row] = " " + remaining.substr(0, length);
        remaining.erase(0, length);
        while (!remaining.empty() && remaining.front() == ' ') remaining.erase(0, 1);
      }
      rows[15] = "       Return to menu";
      selected = 15;
    } else if (mapping_alternate_prompt) {
      frame.setTitle("Define buttons");
      // MiSTer Main MENU_JOYDIGMAP3: identical text, rows and default No.
      rows[6] = "    Do you want to setup";
      rows[7] = "    alternative buttons?";
      rows[8] = "           No";
      rows[9] = "           Yes";
      rows[10] = "     A/Enter to confirm";
      selected = 8 + cursor;
    } else if (mapping_step >= 0) {
      frame.setTitle("Define buttons");
      rows[3] = std::string(" Press: ") + button_names[mapping_step];
      rows[7] = " Space/User: Skip";
      rows[8] = " Esc/OSD: Cancel";
    } else if (recent_clear_confirm) {
      frame.setTitle("Recent Files");
      rows[6] = "        Clear the List?";
      rows[8] = "             No";
      rows[9] = "             Yes";
      selected = cursor == 0 ? 8 : 9;
    } else if (reset_confirm) {
      frame.setTitle("Reset");
      rows[1] = "       Reset settings?";
      rows[3] = "             yes";
      rows[4] = "             no";
      selected = cursor == 0 ? 3 : 4;
    } else {
      frame.setTitle(touch_menu ? "Touch Controls" : display_menu ? "Display options" : "NDS");
      if (!submenu()) {
        rows[0] = " " + std::string(LOAD_LABEL);
        rows[1] = " Boot DS firmware";
        if (showStateRows()) {
          rows[3] = stateSelectable(SAVE_STATE_CURSOR) ?
              " Save state (Alt-F1)" : "\v Save state (Alt-F1)";
          rows[4] = stateSelectable(LOAD_STATE_CURSOR) ?
              " Load state (F1)" : "\v Load state (F1)";
          rows[5] = optionLabel(uint16_t(sd_policy),
              {0, 2, 3, "Save to SDCard", {"Off", "On Open OSD", "Immediately"}});
        }
      }
      for (size_t i = 0; i < CORE_OPTIONS.size(); i++) {
        if (mainMenuRow(optionCursor(i)) < 0) continue;
        auto option = CORE_OPTIONS[i];
        if (i == 0 && (status & CRT_TIMING) && !(status & INDEPENDENT_OUTPUTS)) {
          option.label = "CRT Screen";
          const bool reversed = status & (1u << 7);
          option.values[2] = reversed ? "Touch" : "Main";
          option.values[3] = reversed ? "Main" : "Touch";
        }
        if (i == 0 && (status & INDEPENDENT_OUTPUTS)) {
          option.label = "Digital Layout";
          option.values = {"Side-by-side", "Top/bottom",
              (status & (1u << 7)) ? "Touch" : "Main",
              (status & (1u << 7)) ? "Main" : "Touch"};
          if (largeLayoutActive())
            option.values[0] = large_panel == LargePanel::Touch ? "Large Touch" : "Large Main";
        }
        if (option.shift == 13 && (status & INDEPENDENT_OUTPUTS)) {
          option.label = "Analog Timing";
          option.values = {"240p", "240p", "", ""};
        }
        rows[mainMenuRow(optionCursor(i))] = option.shift == 4
            ? optionLabel(fps_mode, FPS_OPTION)
            : optionLabel(i == 0 ? selectedDisplayStatus() : status, option);
      }
      if (display_menu && largeLayoutActive())
        rows[3] = "\v" + optionLabel(largePanelOrder(), CORE_OPTIONS[2]); // Fixed physical order.
      if (mainMenuRow(SCALING_CURSOR) >= 0)
        rows[mainMenuRow(SCALING_CURSOR)] = optionLabel(full_screen ? 1 : 0,
            {0, 1, 2, "Scaling", {"Integer Scale", "Full Screen"}});
      if (mainMenuRow(AA_CURSOR) >= 0)
        rows[mainMenuRow(AA_CURSOR)] = optionLabel(anti_alias ? 1 : 0,
            {0, 1, 2, "3D Anti-aliasing", {"Off", "On"}});
      if (mainMenuRow(RESOLUTION_CURSOR) >= 0)
        rows[mainMenuRow(RESOLUTION_CURSOR)] = optionLabel(render_off ? 4 : tiny_3d ? 3 : quarter_3d ? 2 : half_rows ? 1 : 0,
            {0, 3, 5, "3D Resolution", {"Native", "Half Rows", "128x96", "64x48", "Off (test)"}});
      if (mainMenuRow(PIXEL_GRID_CURSOR) >= 0)
        rows[mainMenuRow(PIXEL_GRID_CURSOR)] = optionLabel(uint16_t(pixel_grid),
            {0, 2, 4, "Pixel Grid", {"Off", "Light", "Medium", "Strong"}});
      if (mainMenuRow(DV_TARGET_CURSOR) >= 0)
        rows[mainMenuRow(DV_TARGET_CURSOR)] = optionLabel(direct_video_crt ? 0 : 1,
            {0, 1, 2, "Direct Video Target", {"CRT", "Scaler"}});
      if (mainMenuRow(TOUCH_ROTATION_CURSOR) >= 0)
        rows[mainMenuRow(TOUCH_ROTATION_CURSOR)] = optionLabel(unsigned(touch_rotation),
          {0, 2, 3, "Touch Rotation", {"Normal", "90 CCW", "90 CW"}});
      if (mainMenuRow(DISPLAY_CURSOR) >= 0)
        rows[mainMenuRow(DISPLAY_CURSOR)] = " Display options            " + std::string(1, char(0x16));
      if (mainMenuRow(TOUCH_MENU_CURSOR) >= 0)
        rows[mainMenuRow(TOUCH_MENU_CURSOR)] = " Touch Controls             " + std::string(1, char(0x16));
      if (mainMenuRow(TOUCH_RANGE_CURSOR) >= 0)
        rows[mainMenuRow(TOUCH_RANGE_CURSOR)] = " Right Stick Range:     " +
            std::to_string(TOUCH_RANGE_PERCENT[touch_range]) + "%";
      if (mainMenuRow(TOUCHPAD_SENSITIVITY_CURSOR) >= 0)
        rows[mainMenuRow(TOUCHPAD_SENSITIVITY_CURSOR)] =
            touchpadSensitivityLabel(nds_touchpad::SENSITIVITY_PERCENT[touchpad_sensitivity]);
      if (mainMenuRow(LID_CURSOR) >= 0)
        rows[mainMenuRow(LID_CURSOR)] = lid_closed ? " Lid: Closed (Open)" : " Lid: Open (Close)";
      if (mainMenuRow(RESET_CURSOR) >= 0)
        rows[mainMenuRow(RESET_CURSOR)] = " Reset";
      // Keep row 6 blank below the state controls and row 14 available for Reset.
      rows[showStateRows() ? 2 : 14] = message;
      rows[15] = submenu() ? "            back" : "            exit";
      selected = mainMenuRow(cursor);
    }
    const unsigned arrows = browser || mapping_step >= 0 || mapping_alternate_prompt || reset_confirm || recent_clear_confirm || firmware_error_dialog ? 0
                            : (system_menu || submenu()) ? nds_osd::arrow_left
                                          : nds_osd::arrow_right;
    for (int i = 0; i < 16; ++i)
      writeRow(i, frame.renderRow(i, rows[i], i == selected, arrows));
    footer_base = frame.renderRow(15, rows[15], selected == 15, arrows);
    osd(true);
    dirty = false;
  }
  unsigned mouseButtons() const {
    unsigned buttons = 0;
    for (const auto &p : pads)
      if (!p.disconnected) buttons |= p.mouse;
    return buttons;
  }
  void touchAnalog(uint16_t analog) {
    if (analog != touch_analog_sent) {
      // Release the synthesized mouse press BEFORE the analog write: a mouse
      // packet sent afterwards would hand position straight back to the mouse.
      if (touch_button_mouse) {
        touch_button_mouse = 0;
        spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons()), 0, 0});
      }
      touch_mouse_owner = false;
      touch_analog_sent = analog;
    }
    spi.cmd(Spi::IO, 0x3d, {0, analog});
  }
  void neutralInput() {
    for (auto &p : pads) if (p.touchpad.enabled) {
      p.touchpad.rebase();
      p.mouse = p.lastmouse = 0;
      p.x = p.y = 0;
    }
    touch_button_mouse = 0;
    spi.cmd(Spi::IO, 4, {8, 0, 0});
    joy(0);
  }
  void togglemenu() {
    neutralInput();
    menu = !menu;
    // Queue the write on the edge. Do not re-enter inputs() from key().
    if (menu && !slot_exporting && slot_pending && sd_policy==SDPolicy::OnOpen)
      slot_on_open=true;
    syncScreenPeek();
    if (core_browser) closeBrowser();
    browser = system_menu = display_menu = touch_menu = reset_confirm = false;
    recent_view = recent_clear_confirm = choosing_firmware = storage_devices =
        false;
    cancelMapping();
    cursor = 0;
    dirty = true;
    message.clear();
    repeat_action = -1;
    scroll_offset = 0;
    idle_since = ms();
    version_footer.reset(idle_since);
    osd(menu);
    if (!menu)
      for (const auto &p : pads)
        if (p.touch_analog_valid) {
          touchAnalog(expandTouchAnalog(rotateTouchAnalog(p.analog, touch_rotation), touch_range));
          break;
        }
    log(menu ? "menu opened" : "menu closed");
  }
  void action(int a) { // up, down, accept, back, menu, left, right, minus, plus, recent
    if (storageAction(a))
      return;
    if (firmware_error_dialog) {
      if (a == 2 || a == 3 || a == 4) {
        firmware_error_dialog = false;
        menu = true;
        browser = system_menu = display_menu = touch_menu = false;
        cursor = 1;
        dirty = true;
      }
      return;
    }
    if (mapping_alternate_prompt) {
      if (a == 0 || a == 1) cursor ^= 1;
      if (a == 2 || a == 3 || a == 4) {
        const bool alternate = a == 2 && cursor == 1;
        mapping_alternate_prompt = false;
        repeat_action = -1;
        cursor = 1; // Return to Define NDS buttons, with primary map saved.
        if (alternate) beginMapping(true);
      }
      dirty = true;
      return;
    }
    if (a == 4) {
      togglemenu();
      return;
    }
    if (!menu || mapping_step >= 0)
      return;
    if (recent_clear_confirm) {
      if (a == 0 || a == 1) cursor ^= 1;
      if (a == 2 || a == 3) {
        const bool accepted = a == 2 && cursor == 1;
        recent_clear_confirm = false;
        cursor = recent_cursor;
        if (accepted) {
          try {
            writeRecents({});
            closeBrowser();
          } catch (const std::exception &e) {
            log(e.what());
            message = " Cannot clear recent files";
          }
        }
      }
      dirty = true;
      return;
    }
    if (reset_confirm) {
      if (a == 0 || a == 1) cursor ^= 1;
      if (a == 2 || a == 3) {
        const bool accepted = a == 2 && cursor == 0;
        reset_confirm = false;
        system_menu = !accepted;
        cursor = accepted ? 0 : 2;
        if (accepted) {
          // Reset frontend options without pulsing reset; both engines stay on.
          cycled_order = false;
          status = DEFAULT_STATUS;
          large_panel = LargePanel::None;
          full_screen = false;
          fps_mode = nds4mister::fps::Off;
          full_status.fill(0);
          touch_rotation = TouchRotation::Normal;
          touch_range = 0;
          sd_policy = SDPolicy::Immediately;
          slot_pending = slot_on_open = false;
          touchpad_sensitivity = nds_touchpad::DEFAULT_SENSITIVITY;
          speed_hacks = speed_hacks_available ?
              readSpeedHacks(fs::path(kit) / "defaults/NDS_speed.cfg") : 0;
          direct_video_crt = true;
          pixel_grid = 0;
          sendPixelGrid();
          anti_alias = false;
          half_rows = false;
          quarter_3d = false;
          tiny_3d = false;
          render_off = false;
          graphics_control.set(anti_alias, half_rows, render_off, quarter_3d, tiny_3d);
          saveSettings();
          sendstatus();
          message = "Defaults restored";
        }
      }
      dirty = true;
      return;
    }
    if (a == 9) {
      if (recent_view) closeBrowser();
      else if (!choosing_firmware &&
               ((browser && !core_browser) || (!system_menu && !submenu() && cursor == 0)))
        openRecents();
      dirty = true;
      return;
    }
    scroll_offset = 0;
    idle_since = ms();
    version_footer.reset(idle_since);
    next_scroll = idle_since + 1000;
    int count = browser ? (int)roms.size() : system_menu ? 6 : EXIT_CURSOR + 1;
    if ((a == 0 || a == 1) && count) {
      if (!browser && !system_menu)
        cursor = nextMainMenuItem(a == 0 ? -1 : 1);
      else
        cursor = (cursor + count + (a == 0 ? -1 : 1)) % count;
    }
    if (a == 3) {
      if (browser) {
        closeBrowser();
      } else if (submenu()) {
        cursor = touch_menu ? TOUCH_MENU_CURSOR : DISPLAY_CURSOR;
        display_menu = touch_menu = false;
      } else if (system_menu) {
        system_menu = false;
        cursor = 0;
      } else
        togglemenu();
    }
    if (a == 2 || a == 5 || a == 6 || a == 7 || a == 8) {
      if (browser) {
        if (a == 2 && !roms.empty()) {
          if (recent_view) {
            try { loadRecent(); }
            catch (const std::exception &e) { firmwareError("Cannot load recent game", e.what()); }
          } else {
            auto entry = roms.at(cursor);
            auto path = currentdir / entry.name;
            if (!core_browser && game_paths.size() == roms.size()) {
              path = game_paths.at(cursor);
              if (path.empty()) {
                if (storage_devices)
                  closeBrowser();
                else
                  chooseStorageVolumes();
              } else if (entry.directory)
                browseGames(path);
              else if (choosing_firmware)
                requestFirmware();
              else {
                try {
                  load(path.string());
                } catch (const std::exception &e) {
                  firmwareError("Cannot load game", e.what());
                }
              }
            } else if (entry.directory)
              browse(path);
            else if (core_browser) selectCore(path);
            else {
              try { load(path.string()); }
              catch (const std::exception &e) { firmwareError("Cannot load game", e.what()); }
            }
          }
        } else if (a == 5 || a == 6) {
          if (count)
            cursor = std::clamp(cursor + (a == 5 ? -16 : 16), 0, count - 1);
        }
      } else if (system_menu) {
        if (a == 2)
          switch (cursor) {
          case 0:
            openCoreBrowser();
            break;
          case 1:
            beginMapping();
            break;
          case 2:
            reset_confirm = true;
            cursor = 1; // Main defaults to No.
            break;
          case 3:
            saveSettings();
            system_menu = false;
            cursor = 0;
            break;
          case 4:
            running = 0;
            break;
          case 5:
            togglemenu();
            break;
          }
        else if (a == 5) {
          system_menu = false;
          cursor = 0;
        }
      } else if (submenu() && (a == 5 || (a == 2 && cursor == EXIT_CURSOR))) {
        cursor = touch_menu ? TOUCH_MENU_CURSOR : DISPLAY_CURSOR;
        display_menu = touch_menu = false;
      } else if (a == 6) {
        if (submenu()) return;
        // Main's generic core menu treats Right as page navigation even
        // when an option is selected. Values use Select or +/- instead.
        system_menu = true;
        cursor = 0;
      } else if (independent_outputs_supported && mainMenuRow(cursor) < 0) {
        return;
      } else if (cursor == SAVE_SD_CURSOR && (a == 2 || a == 7 || a == 8)) {
        sd_policy = SDPolicy((unsigned(sd_policy)+(a==7 ? 2 : 1))%3);
        slot_pending = slot_on_open = false;
        message.clear();
        log("slot policy "+std::to_string(unsigned(sd_policy)));
      } else if (cursor == TOUCHPAD_SENSITIVITY_CURSOR && (a == 2 || a == 7 || a == 8)) {
        touchpad_sensitivity = (touchpad_sensitivity + nds_touchpad::SENSITIVITY_PERCENT.size() +
                               (a == 7 ? -1 : 1)) % nds_touchpad::SENSITIVITY_PERCENT.size();
        for (auto &p : pads) if (p.touchpad.enabled) p.touchpad.rebase();
        message.clear();
      } else if (cursor == TOUCH_RANGE_CURSOR &&
                 (a == 2 || a == 7 || a == 8)) {
        touch_range = (touch_range + TOUCH_RANGE_PERCENT.size() + (a == 7 ? -1 : 1)) % TOUCH_RANGE_PERCENT.size();
        message.clear();
      } else if (cursor == SCALING_CURSOR && (a == 2 || a == 7 || a == 8)) {
        if (mainMenuRow(SCALING_CURSOR) < 0) return;
        full_screen = !full_screen;
        sendstatus();
        message = (video_flags & (1u << 10)) ? " Direct Video bypasses scale" : " System > Save settings";
      } else if (cursor == PIXEL_GRID_CURSOR && (a == 2 || a == 7 || a == 8)) {
        if (!pixel_grid_available) return;
        pixel_grid = (pixel_grid + (a == 7 ? 3 : 1)) % 4;
        sendPixelGrid();
        message = " System > Save settings";
      } else if (cursor == AA_CURSOR && (a == 2 || a == 7 || a == 8)) {
        anti_alias = !anti_alias;
        const bool restored_native = anti_alias && (half_rows || quarter_3d || tiny_3d || render_off);
        if (anti_alias) { half_rows = false; quarter_3d = false; tiny_3d = false; render_off = false; }
        graphics_control.set(anti_alias, half_rows, render_off, quarter_3d, tiny_3d);
        message = restored_native ? " AA uses Native resolution" : " System > Save settings";
      } else if (cursor == RESOLUTION_CURSOR && (a == 2 || a == 7 || a == 8)) {
        const int current = render_off ? 4 : tiny_3d ? 3 : quarter_3d ? 2 : half_rows ? 1 : 0;
        const int next = (current + (a == 7 ? 4 : 1)) % 5;
        half_rows = next == 1;
        quarter_3d = next == 2;
        tiny_3d = next == 3;
        render_off = next == 4;
        if (half_rows || quarter_3d || tiny_3d || render_off) anti_alias = false;
        graphics_control.set(anti_alias, half_rows, render_off, quarter_3d, tiny_3d);
        message = render_off ? " Diagnostic: no 3D picture" :
            tiny_3d ? " 64x48 uses AA Off" :
            quarter_3d ? " 128x96 uses AA Off" :
            half_rows ? " Half Rows uses AA Off" : " System > Save settings";
      } else if (a == 2 && cursor == TOUCH_MENU_CURSOR) {
        touch_menu = true;
        cursor = TOUCH_RANGE_CURSOR;
        message.clear();
      } else if (a == 2 && cursor == DISPLAY_CURSOR) {
        display_menu = true;
        cursor = 3;
        message.clear();
      } else if ((a == 2 || a == 7 || a == 8) && cursor == DV_TARGET_CURSOR) {
        if (mainMenuRow(DV_TARGET_CURSOR) < 0) return;
        cycled_order = false;
        direct_video_crt = !direct_video_crt;
        sendstatus();
        message = " System > Save settings";
      } else if ((a == 2 || a == 7 || a == 8) && cursor == TOUCH_ROTATION_CURSOR) {
        touch_rotation = TouchRotation((unsigned(touch_rotation) + (a == 7 ? 2 : 1)) % 3);
        message.clear();
      } else if ((a == 2 || a == 7 || a == 8) && ((cursor >= 2 && cursor < LID_CURSOR) ||
                 cursor == SPLIT_CURSOR || cursor == ANALOG_CURSOR)) {
        const auto &o = CORE_OPTIONS[cursor >= SPLIT_CURSOR ? cursor - 6 :
                                    cursor - 2 - (cursor > TOUCH_ROTATION_CURSOR)];
        if (independent_outputs_supported &&
            (o.shift == 13 || o.shift == 14 ||
             (o.shift == 15 && (video_flags & (1u << 2))))) return;
        if (o.shift == 13 && (status & INDEPENDENT_OUTPUTS)) return;
        if (o.shift == 14 && !independent_outputs_supported) {
          message = "Core lacks split output support";
          dirty = true;
          return;
        }
        if (o.shift == 4) {
          fps_mode = nds4mister::fps::Mode(changeOption(fps_mode, FPS_OPTION, a == 7 ? -1 : 1));
          status = (status & ~FPS_ENABLED) | (fps_mode ? FPS_ENABLED : 0);
        } else if (o.shift == 5) changeDigitalLayout(a == 7 ? -1 : 1);
        else {
          if (o.shift == 7) cycled_order = false;
          status = changeOption(status, o, a == 7 ? -1 : 1);
        }
        sendstatus();
        message.clear();
      } else if (a == 2) {
        switch (cursor) {
        case 0:
          openGames();
          break;
        case 1:
          openFirmware();
          break;
        case LID_CURSOR:
          toggleLid();
          break;
        case SAVE_STATE_CURSOR:
        case LOAD_STATE_CURSOR:
          if (stateSelectable(cursor))
            slotBegin(cursor == SAVE_STATE_CURSOR ? 1 : 2, true);
          break;
        case RESET_CURSOR:
          try { reset(); togglemenu(); }
          catch (const std::exception &e) { firmwareError("Cannot reset firmware", e.what()); }
          break;
        case EXIT_CURSOR:
          togglemenu();
          break;
        }
      }
    }
    log("menu selection=" + std::to_string(cursor) + " browser=" +
        std::to_string(browser) + " system=" + std::to_string(system_menu) +
        " display=" + std::to_string(display_menu) + " touch=" + std::to_string(touch_menu) +
        " status=" + std::to_string(status));
    dirty = true;
  }
  struct FirmwareStatus {
    uint16_t flags = 0, sequence = 0, error = 0;
  };
  FirmwareStatus firmwareControl(uint16_t operation = 0, uint16_t argument = 0) {
    try {
      const auto magic = spi.begin(Spi::IO, 0x45);
      if (magic != 0x4657)
        throw std::runtime_error("This FPGA core does not support DS firmware boot");
      FirmwareStatus result;
      result.flags = spi.word(operation);
      result.sequence = spi.word(argument);
      result.error = spi.word(0);
      spi.end();
      return result;
    } catch (...) { spi.end(); throw; }
  }
  void requireHostSaveProfile() {
    if (!(firmwareControl().flags & 0x400))
      throw std::runtime_error("This host requires the matching ARM-area FPGA core. Load the host and core from the same beta kit.");
  }
  void uploadSaveProfile(uint32_t code) {
    const std::array<uint8_t, 8> bytes = {uint8_t(code), uint8_t(code >> 8),
      uint8_t(code >> 16), uint8_t(code >> 24), nds_save_profile::lookup(code), 0, 0x51, 0x53};
    uploadAsset(8, bytes);
    waitFirmware(0xc00, 0xc00, 3000, "cartridge save profile upload");
  }
  void firmwareError(const std::string &title, const std::string &detail) {
    firmware_error_title = title;
    firmware_error_text = detail;
    firmware_error_dialog = true;
    menu = true;
    syncScreenPeek();
    browser = system_menu = display_menu = touch_menu = false;
    recent_view = recent_clear_confirm = choosing_firmware = storage_devices =
        false;
    cancelMapping();
    neutralInput();
    dirty = true;
    log(title + ": " + detail);
  }
  fs::path firmwarePath() const {
    return sd_root / "saves/NDS/firmware.bin";
  }
  void ensureFirmware() {
    if (firmware_failed)
      throw std::runtime_error("Firmware storage failed. Correct the storage problem and restart standalone; saved copies were preserved.");
    if (!firmware) {
      const auto &pref = storage_preferences.firmware.empty()
                             ? storage_preferences.games
                             : storage_preferences.firmware;
      const auto source =
          pref.empty()
              ? fs::path(romdir)
              : nds_storage::resolve(pref, nds_storage::volumes(sd_root));
      firmware.emplace(nds_firmware::Media::open(source, firmwarePath()));
    }
    if (firmware) {
      const auto profile = firmware->profile();
      // The experimental FPGA TSC currently supplies pixel<<4 samples. Do not
      // silently rewrite the user's physical calibration to make it fit.
      const auto identity = [](const nds_firmware::CalibrationAxis &axis) {
        return axis.pixel1 != axis.pixel2 && axis.adc1 == unsigned(axis.pixel1) * 16 &&
               axis.adc2 == unsigned(axis.pixel2) * 16;
      };
      if (!identity(profile.x) || !identity(profile.y))
        throw std::runtime_error("This firmware's touch calibration is not supported by this experimental core. Original data was preserved.");
      if (profile.nonadjacent_counters)
        log("firmware profile uses native primary-copy selection for nonadjacent counters");
    }
  }
  void mountFirmware() {
    if (!firmware || firmware_slot_mounted) return;
    const uint64_t size = nds_firmware::image_size;
    spi.begin(Spi::IO, 0x1d);
    for (unsigned i = 0; i < 4; ++i) spi.word(uint16_t(size >> (16 * i)));
    spi.end();
    spi.cmd(Spi::IO, 0x1c, {2});
    firmware_slot_mounted = true;
  }
  FirmwareStatus waitFirmware(uint16_t mask, uint16_t desired, unsigned timeout,
                              const char *description) {
    const auto deadline = ms() + timeout;
    for (;;) {
      if (!running) throw std::runtime_error("Firmware operation interrupted");
      if (firmware_failed) throw std::runtime_error("Firmware storage failed; saved copies were preserved");
      beat();
      sector();
      const auto state = firmwareControl();
      if (state.flags & 0x80)
        throw std::runtime_error("Firmware controller error " + std::to_string(state.error));
      if ((state.flags & mask) == desired) return state;
      if (ms() >= deadline) throw std::runtime_error(std::string("Timed out waiting for ") + description);
      usleep(1000);
    }
  }
  void flushFirmware() {
    if (!firmware_slot_mounted) return;
    if (firmware_failed) throw std::runtime_error("Firmware save failed; restart standalone after correcting storage");
    firmwareControl(4);
    waitFirmware(0x120, 0x20, 10000, "firmware settings to reach disk");
  }
  template<class Container> void uploadAsset(uint16_t index, const Container &bytes) {
    if (bytes.empty() || (bytes.size() & 1))
      throw std::runtime_error("Invalid firmware asset size");
    try {
      spi.cmd(Spi::FIO, 0x55, {index});
      // Normal FIO transfers carry the starting byte address, not file length.
      spi.cmd(Spi::FIO, 0x53, {1, 0, 0});
      for (size_t offset = 0; offset < bytes.size(); offset += 512) {
        if (!running) throw std::runtime_error("Firmware asset load interrupted");
        beat();
        spi.begin(Spi::FIO, 0x54);
        for (size_t i = offset; i < std::min(bytes.size(), offset + 512); i += 2)
          spi.word(uint16_t(bytes[i]) | uint16_t(bytes[i + 1]) << 8);
        spi.end();
      }
      spi.cmd(Spi::FIO, 0x53, {0});
    } catch (...) {
      // End even an incomplete epoch so a retry has a fresh download edge.
      // The held controller rejects the short asset and never releases CPUs.
      spi.end();
      try { spi.cmd(Spi::FIO, 0x53, {0}); } catch (...) { spi.end(); }
      throw;
    }
  }
  void uploadNativeFirmwareAssets() {
    ensureFirmware();
    uploadAsset(4, firmware->bios7());
    uploadAsset(5, firmware->bios9());
    const auto profile = firmware->profile();
    std::array<uint8_t, 120> bytes{};
    const uint32_t checksums = uint32_t(profile.data_gfx_crc) | uint32_t(profile.gui_wifi_crc) << 16;
    for (unsigned i = 0; i < 4; ++i) {
      bytes[i] = uint8_t(profile.user_offset >> (8 * i));
      bytes[i + 4] = uint8_t(checksums >> (8 * i));
    }
    std::copy(profile.bytes.begin(), profile.bytes.end(), bytes.begin() + 8);
    uploadAsset(6, bytes);
    waitFirmware(0x1c, 0x1c, 3000, "BIOS and user profile upload");
  }
  void uploadDirectGameAssets() {
    // No native Media import, BIOS files or calibration validation for games.
    // When leaving GUI, the caller has already held and durably flushed it.
    const auto personal = firmware ? nds_firmware::projectPersonalImage(firmware->image())
                                   : nds_firmware::readGamePersonalProfile(firmwarePath());
    if (!personal.warning.empty()) log(personal.warning);
    slot_pending=slot_on_open=slot_owned=false;
    uploadAsset(4, nds_test_slot::image7);
    uploadAsset(5, nds_test_slot::image9);
    uploadAsset(7, personal.pages);
    // Bit9 is the new exact512-byte direct upload's completion acknowledgement.
    // An older core cannot release with an ignored upload/stale native profile.
    waitFirmware(0x21c, 0x21c, 3000, "built-in BIOS and personal settings upload");
  }
  fs::path gameClockPath() const { return fs::path(kit) / "NDS_rtc.cfg"; }
  nds_clock::Snapshot clockTransfer(bool request) {
    nds_clock::Snapshot snapshot;
    try {
      if (spi.begin(Spi::IO, 0x47) != 0x5254)
        throw std::runtime_error("Game clock requires the host and FPGA from the same RTC beta kit");
      const auto flags = spi.word(request ? 1 : 0);
      if ((flags & 0xfffe) != 0x100)
        throw std::runtime_error("Unsupported game clock protocol");
      snapshot.ready = flags & 1;
      for (unsigned i=0;i<4;++i) {
        const auto word=spi.word(0);
        snapshot.bytes[i*2]=uint8_t(word);snapshot.bytes[i*2+1]=uint8_t(word>>8);
      }
      snapshot.sequence=spi.word(0);
      snapshot.sequence|=uint32_t(spi.word(0))<<16;
      spi.end();
      return snapshot;
    } catch (...) {spi.end();throw;}
  }
  nds_clock::Date gameClockNow() const {
    if (!game_clock_fallback) return game_clock_now();
    // Keep one reference basis for the entire offline session, even if NTP
    // corrects the system clock later. Never change MiSTer's system clock.
    return nds_clock::date(int64_t((game_clock_millis()-game_clock_fallback_ms)/1000));
  }
  void requestGameClock() {
    // Reference the wall clock at capture request, not at the later host poll.
    const auto now=gameClockNow();
    clockTransfer(true);
    game_clock_request_time=now;
    game_clock_request_ms=ms();
    game_clock_pending=true;
  }
  nds_clock::Snapshot waitGameClock() {
    const auto deadline=ms()+100;
    for (;;) {
      const auto snapshot=clockTransfer(false);
      if (snapshot.ready) return snapshot;
      if (ms()>=deadline) throw std::runtime_error("Game clock did not acknowledge its snapshot");
      usleep(100);
    }
  }
  void persistGameClock(const nds_clock::Snapshot &snapshot, bool checkpoint=false) {
    const bool save_checkpoint=game_clock_fallback && game_clock_offline_saved &&
                               (checkpoint || game_clock_checkpoint_pending);
    if (snapshot.sequence == game_clock_sequence &&
        !save_checkpoint) return;
    const auto date=nds_clock::unpack(snapshot.bytes);
    const auto offset=nds_clock::Offset::between(date,game_clock_request_time);
    const auto contents=game_clock_fallback ? nds_clock::Setting::savedOffline(date).serialize()
                                            : offset.serialize();
    game_clock_checkpoint_pending=save_checkpoint;
    atomicFile(gameClockPath(), contents.data(), contents.size());
    // Advance only after durable replacement. A failed write is retried using
    // the same timestamp/snapshot, rather than losing or skewing the edit.
    game_clock_sequence=snapshot.sequence;
    game_clock_offline_saved=game_clock_fallback;
    game_clock_checkpoint_pending=false;
    game_clock_failed=false;
    log(std::string(save_checkpoint ? "game clock checkpoint saved sequence=" : "game clock edit saved sequence=")+
        std::to_string(snapshot.sequence)+(game_clock_fallback ? " offline_calendar=1" :
        " offset_seconds="+std::to_string(offset.seconds)));
  }
  void serviceGameClock() {
    if (game_clock_pending) {
      const auto snapshot=clockTransfer(false);
      if (!snapshot.ready) {
        if (ms()-game_clock_request_ms>2000)
          throw std::runtime_error("Game clock snapshot timed out");
        return;
      }
      persistGameClock(snapshot);
      game_clock_pending=false;
    }
    requestGameClock();
  }
  nds_clock::Snapshot flushGameClock() {
    if (!game_clock_seeded) return {};
    if (game_clock_pending) {
      persistGameClock(waitGameClock());
      game_clock_pending=false;
    }
    requestGameClock();
    const auto snapshot=waitGameClock();
    persistGameClock(snapshot,true);
    game_clock_pending=false;
    return snapshot;
  }
  void seedGameClock() {
    if (game_clock_seeded) return;
    // Reject an old core before sending a seed or claiming functional RTC.
    clockTransfer(false);
    nds_clock::Setting setting;
    if (fs::exists(gameClockPath())) {
      std::ifstream file(gameClockPath());
      if (!file) throw std::runtime_error("Cannot read NDS_rtc.cfg");
      const std::string text((std::istreambuf_iterator<char>(file)),std::istreambuf_iterator<char>());
      if (file.bad()) throw std::runtime_error("Cannot read NDS_rtc.cfg");
      setting=nds_clock::Setting::parse(text);
    }
    nds_clock::Date basis;
    try {basis=game_clock_now();game_clock_fallback=false;}
    catch (const nds_clock::Unavailable &) {
      game_clock_fallback=true;game_clock_fallback_ms=game_clock_millis();
      basis=nds_clock::date(0);
    }
    const auto date=setting.offline ? setting.clock : setting.offset.apply(basis);
    const auto offset=nds_clock::Offset::between(date,basis);
    const auto bytes=nds_clock::pack(date);
    try {
      spi.begin(Spi::IO, 0x22);
      for (unsigned i=0;i<bytes.size();i+=2)
        spi.word(uint16_t(bytes[i]) | uint16_t(bytes[i+1])<<8);
      spi.end();
    } catch (...) {spi.end();throw;}
    requestGameClock();
    const auto snapshot=waitGameClock();
    const auto observed=nds_clock::seconds(nds_clock::unpack(snapshot.bytes));
    const auto expected=nds_clock::seconds(date);
    if (observed != expected && observed != (expected+1)%nds_clock::century_seconds)
      throw std::runtime_error("FPGA did not accept the game clock seed");
    if (setting.offline && !game_clock_fallback) {
      // The first valid-clock launch preserves the offline guest edit, then
      // resumes normal offset/elapsed-time behavior. Retain v2 on write failure.
      const auto contents=offset.serialize();
      atomicFile(gameClockPath(),contents.data(),contents.size());
    }
    game_clock_offline_saved=setting.offline && game_clock_fallback;
    game_clock_sequence=snapshot.sequence;
    game_clock_pending=false;
    game_clock_seeded=true;
    if (game_clock_fallback)
      log("MiSTer clock unavailable: using offline DS clock (default 2000-01-01 00:00:00); relaunch after setting MiSTer time");
    log("game clock seeded " + std::to_string(date[0]+2000)+"-"+std::to_string(date[1])+"-"+
        std::to_string(date[2])+" "+std::to_string(date[4])+":"+std::to_string(date[5])+":"+
        std::to_string(date[6])+" offset_seconds="+std::to_string(offset.seconds));
  }
  void bootFirmware() {
    slot_cache.reset();
    ensureFirmware(); // All native source/storage validation precedes CPU hold.
    requireHostSaveProfile();
    firmwareControl(1);
    clearConsoleInputs();
    drain(450);
    flushFirmware();
    mountFirmware();
    beginLoading("DS firmware");
    uploadNativeFirmwareAssets();
    seedGameClock();
    firmwareControl(2);
    waitFirmware(0x43, 0x42, 3000, "native firmware release");
    native_firmware = true;
    menu = browser = system_menu = display_menu = touch_menu = false;
    recent_view = recent_clear_confirm = false;
    osd(false);
    log("native DS firmware CPUs released; firmware menu progress not yet verified");
  }
  void firmwareStorageFailure(const std::exception &error) {
    firmware_failed = true;
    try { firmwareControl(6); } catch (...) {}
    firmwareError("Firmware save failed", error.what());
  }
  uint32_t save_sector_limit = 2048;
  void mount(const std::string &rom, uint8_t save_type = 0) {
    fs::path name = fs::path(rom).filename();
    name.replace_extension(".sav");
    fs::path dest = fs::path(savedir) / name;
    // Both frontends use the same cartridge save. The one-time installation
    // carries over private test progress with backups; never import a stale
    // private copy here after normal MiSTer has advanced the shared save.
    // Match the normal frontend's durable cartridge writes, including on
    // an unexpected host exit. The renderer runs independently of this I/O.
    const uint32_t nand_bytes = nds_nand::bytes(save_type);
    if (nand_bytes) nds_nand::prepare(dest, nand_bytes, [&] {
      if (!running) throw std::runtime_error("NAND save initialization interrupted");
      beat();
    });
    const int incoming = open(dest.c_str(), O_RDWR | O_CREAT | O_DSYNC | O_CLOEXEC, 0644);
    require(incoming >= 0, "open shared save");
    struct stat st;
    if (fstat(incoming, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        (nand_bytes ? st.st_size != nand_bytes : st.st_size > 1048576)) {
      close(incoming); throw std::runtime_error("save size");
    }
    uint64_t n;
    try {
      n = nds_cartridge_save::mountedSize(incoming, uint64_t(st.st_size), save_type, [&] {
        if (!running) throw std::runtime_error("Save validation interrupted");
        beat();
      });
    } catch (...) {
      close(incoming);
      throw;
    }
    if (save >= 0) {
      if (fdatasync(save) != 0) { close(incoming); throw std::runtime_error("sync outgoing save"); }
      close(save);
    }
    save = incoming;
    const auto capacity = nds_cartridge_save::capacity(save_type);
    save_sector_limit = capacity ? capacity / 512 : 2048;
    if (n != uint64_t(st.st_size))
      log("Save padding accepted: " + std::to_string(st.st_size) +
          " file bytes, " + std::to_string(n) +
          " cartridge bytes; original file retained");
    spi.begin(Spi::IO, 0x1d);
    for (int i = 0; i < 4; i++)
      spi.word(n >> (16 * i));
    spi.end();
    spi.cmd(Spi::IO, 0x1c, {1});
  }
  void recordFirmwareRequest(unsigned operation, uint32_t lba) {
    if (!firmware_diagnostics) return;
    firmware_last_lba = lba;
    firmware_last_operation = operation;
    if (operation == 1) ++firmware_read_requests;
    if (operation == 2) ++firmware_write_requests;
    // Bound boot tracing even if guest firmware reads the complete flash.
    if (lba < firmware_lba_logged.size() && !firmware_lba_logged[lba] &&
        firmware_unique_lbas_logged < 32) {
      firmware_lba_logged[lba] = true;
      ++firmware_unique_lbas_logged;
      log("firmware diagnostic request op=" + std::to_string(operation) +
          " lba=" + std::to_string(lba));
    }
  }
  bool sector() {
    auto c = spi.begin(Spi::IO, 0x16);
    int op = c & 3;
    if (!op) {
      spi.end();
      return false;
    }
    spi.word(0);
    uint32_t lba = spi.word(0);
    lba |= uint32_t(spi.word(0)) << 16;
    spi.end();
    const unsigned slot = (c >> 2) & 15;
    require((c & 0x8000) && slot <= 1 && ((c >> 6) & 7) == 2 &&
                ((c >> 9) & 63) == 0 && lba < (slot ? 512u : save_sector_limit),
            "unsupported SD request");
    if (slot == 1) {
      if (firmware_failed) return false;
      recordFirmwareRequest(unsigned(op), lba);
      try {
        if (!firmware || !firmware_slot_mounted)
          throw std::runtime_error("Firmware sector requested without a mounted working image");
        if (op == 1) {
          const auto bytes = firmware->readSector(lba);
          spi.begin(Spi::IO, 0x117);
          for (unsigned i = 0; i < bytes.size(); i += 2)
            spi.word(uint16_t(bytes[i]) | uint16_t(bytes[i + 1]) << 8);
          spi.end();
          if (firmware_diagnostics) ++firmware_reads_completed;
        } else if (op == 2) {
          nds_firmware::Sector bytes{};
          spi.begin(Spi::IO, 0x118);
          for (unsigned i = 0; i < bytes.size(); i += 2) {
            const auto word = spi.word(0);
            bytes[i] = uint8_t(word);
            bytes[i + 1] = uint8_t(word >> 8);
          }
          spi.end();
          // SD acknowledgement transfers bytes only. The cache keeps dirty
          // state until the matching explicit durable-completion operation.
          const auto state = firmwareControl();
          if (!(state.flags & 0x100))
            throw std::runtime_error("Firmware write has no pending commit sequence");
          firmware->commitSector(lba, bytes);
          firmwareControl(5, state.sequence);
          if (firmware_diagnostics) ++firmware_writes_durable;
        } else throw std::runtime_error("Simultaneous firmware read and write");
        return true;
      } catch (const std::exception &e) {
        spi.end();
        firmwareStorageFailure(e);
        return false;
      }
    }
    require(save >= 0, "SD request without shared save");
    std::array<uint16_t, 256> b;
    b.fill(0xffff);
    if (op == 2) {
      spi.begin(Spi::IO, 0x18);
      for (auto &w : b)
        w = spi.word(0);
      spi.end();
      ssize_t n = pwrite(save, b.data(), 512, (off_t)lba * 512);
      require(n == 512, "save write");
      writes++;
      if (slot_owned || slot_disk) {
        slot_cache.reset();
        slot_pending=slot_on_open=false;
        slot_owned=slot_imported=slot_disk=false;
        if (menu && !browser && !system_menu && stateMenu()) {
          if (cursor == LOAD_STATE_CURSOR) cursor = SAVE_STATE_CURSOR;
          dirty = true;
        }
        log("slot invalidated by cartridge write");
      }
    } else if (op == 1) {
      ssize_t n = pread(save, b.data(), 512, (off_t)lba * 512);
      require(n >= 0, "save read");
      spi.begin(Spi::IO, 0x17);
      for (auto w : b)
        spi.word(w);
      spi.end();
      reads++;
    } else {
      throw std::runtime_error("simultaneous SD read/write");
    }
    return true;
  }
  void drain(unsigned duration) {
    auto end = ms() + duration;
    while (ms() < end) {
      sector();
      beat();
      usleep(1000);
    }
    if (save >= 0)
      require(fdatasync(save) == 0, "save flush");
  }
  void scan(const fs::path &input_dir = "/dev/input") {
    for (auto it = pads.begin(); it != pads.end();) {
      // Replugging can reuse eventN before the old descriptor is drained.
      struct stat node{}, opened{};
      if (it->disconnected || stat(it->path.c_str(), &node) < 0 ||
          fstat(it->fd, &opened) < 0 || node.st_ino != opened.st_ino ||
          node.st_dev != opened.st_dev) {
        if ((mapping_step >= 0 || mapping_alternate_prompt) &&
            ((it->id == mapping_pad && it->path == mapping_path) ||
             (mapping_pending && it->id == mapping_release_pad &&
              it->path == mapping_release_path))) {
          cancelMapping();
          message = "Controller disconnected";
          dirty = true;
        }
        const bool mouse_release = it->lastmouse != 0;
        it->mouse = 0;
        if (mouse_release)
          spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons() | touch_button_mouse), 0, 0});
        if (it->touch_analog_valid)
          touchAnalog(0);
        if (repeat_pad == it->id)
          repeat_action = -1;
        close(it->fd);
        it = pads.erase(it);
      } else
        ++it;
    }
    for (auto &e : fs::directory_iterator(input_dir)) {
      auto path = e.path().string();
      if (e.path().filename().string().rfind("event", 0) != 0)
        continue;
      if (std::any_of(pads.begin(), pads.end(),
                      [&](const Pad &p) { return p.path == path; }))
        continue;
      Pad p;
      p.path = path;
      p.fd = open(path.c_str(), O_RDONLY | O_NONBLOCK | O_CLOEXEC);
      if (p.fd < 0)
        continue;
      input_id id{};
      ioctl(p.fd, EVIOCGID, &id);
      char name[256] = {};
      ioctl(p.fd, EVIOCGNAME(sizeof(name)), name);
      if (std::string(name) == "MiSTer virtual input") {
        close(p.fd);
        continue;
      }
      // DualSense/DS4 sensors use ABS_RX/RY for gyro readings, on a separate
      // evdev node with the same controller ID. They are not right sticks.
      // Filter by the kernel property so USB/Bluetooth gamepad nodes remain
      // usable and sensor noise cannot overwrite touch coordinates or buttons.
      constexpr unsigned property_bits = sizeof(unsigned long) * 8;
      std::array<unsigned long, (INPUT_PROP_CNT + property_bits - 1) / property_bits>
          properties{};
      if (ioctl(p.fd, EVIOCGPROP(sizeof(properties)), properties.data()) >= 0 &&
          (properties[INPUT_PROP_ACCELEROMETER / property_bits] &
           (1ul << (INPUT_PROP_ACCELEROMETER % property_bits)))) {
        close(p.fd);
        continue;
      }
      p.mapping_pointer = properties[0] &
          ((1ul << INPUT_PROP_DIRECT) | (1ul << INPUT_PROP_POINTER));
      std::array<unsigned long, (KEY_CNT + property_bits - 1) / property_bits>
          keys{};
      if (ioctl(p.fd, EVIOCGKEY(sizeof(keys)), keys.data()) >= 0)
        for (unsigned code = 0; code < KEY_CNT; ++code)
          p.pressed[code] = keys[code / property_bits] &
                            (1ul << (code % property_bits));
      p.system_map = {0x321,      0x320,     0x323,     0x322,  BTN_EAST,
                      BTN_SOUTH,  BTN_NORTH, BTN_WEST,  BTN_TL, BTN_TR,
                      BTN_SELECT, BTN_START, BTN_THUMBR};
      p.system_map[21] = BTN_SELECT;
      p.system_map[22] = BTN_START;
      p.system_map[24] = 2u << 16 | ABS_X;
      p.system_map[25] = 2u << 16 | ABS_Y;
      p.system_map[26] = 2u << 16 | ABS_RX;
      p.system_map[27] = 2u << 16 | ABS_RY;
      p.system_map[28] = 2u << 16 | ABS_X;
      p.system_map[29] = 2u << 16 | ABS_Y;
      char idtext[32];
      snprintf(idtext, sizeof(idtext), "%04x_%04x", id.vendor, id.product);
      p.id = idtext;
      fs::path config = "/media/fat/config/inputs";
      if (!readmap(config / ("input_" + p.id + "_v3.map"), p.system_map))
        readmap(config.parent_path() / ("input_" + p.id + "_v3.map"),
                p.system_map);
      if (!p.system_map[22])
        p.system_map[22] = p.system_map[21];
      p.map.fill(0);
      std::copy_n(p.system_map.begin(), 12, p.map.begin());
      p.map[12] = BTN_THUMBR;
      // Main adds primary analog-stick directions as alternative D-pad codes.
      for (int axis = 0; axis < 2; axis++)
        if (p.system_map[28 + axis]) {
          unsigned code = 0x300 + 2 * (p.system_map[28 + axis] & 65535);
          int minus = axis ? 3 : 1, plus = axis ? 2 : 0;
          p.map[minus] = (p.map[minus] & 65535) | (code << 16);
          p.map[plus] = (p.map[plus] & 65535) | ((code + 1) << 16);
        }
      p.menu_map = p.map;
      readCoreMap(p, config);
      for (int axis = 0; axis < 2; axis++) {
        uint32_t primary = p.system_map[28 + axis],
                 first = p.system_map[24 + axis],
                 second = p.system_map[26 + axis];
        auto selected = primary == first    ? second
                        : primary == second ? first
                                            : second;
        if ((selected >> 16) == 2)
          (axis ? p.right_y : p.right_x) = selected & 65535;
      }
      for (int a = 0; a < ABS_CNT; a++) {
        ioctl(p.fd, EVIOCGABS(a), &p.abs[a]);
        const auto &info = p.abs[a];
        const int64_t range = int64_t(info.maximum) - info.minimum;
        const bool centered = a == ABS_X || a == ABS_Y || a == ABS_RX ||
            a == ABS_RY || a == p.right_x || a == p.right_y ||
            (a >= ABS_HAT0X && a <= ABS_HAT3Y);
        // Sticks/hats return to center; separate triggers usually return to
        // an endpoint. Also retain centered/shared trigger axes and inverted
        // endpoint ranges. Capture this once at discovery, never mid-pull.
        p.mapping_rest[a] = !centered && int64_t(info.value) * 4 <=
                int64_t(info.minimum) * 4 + range ? info.minimum :
            !centered && int64_t(info.value) * 4 >=
                int64_t(info.maximum) * 4 - range ? info.maximum :
            int(int64_t(info.minimum) + range / 2);
        // Xbox One/Elite USB and dongle drivers expose unsigned 10-bit
        // triggers with zero released. A pull during discovery is not a
        // calibration sample: choosing its midpoint/maximum traps the wizard
        // even after the user has fully released the trigger.
        if (id.vendor == 0x045e && (a == ABS_Z || a == ABS_RZ) &&
            info.minimum == 0 && info.maximum == 1023)
          p.mapping_rest[a] = 0;
        p.mapping_axis_ready[a] = mappingAxisNeutral(p, a);
      }
      p.touchpad.enabled = nds_touchpad::Mouse::supported(id, properties[0], p.abs);
      if (p.touchpad.enabled) {
        resyncTouchpad(p);
        p.pressed.fill(false); // This node must never participate in mapping.
      }
      p.pad = !p.touchpad.enabled && p.abs[ABS_X].maximum > p.abs[ABS_X].minimum;
      log(std::string("input ") + path + " " + name +
          (p.touchpad.enabled ? " [touchpad mouse]" : ""));
      pads.push_back(p);
    }
  }
  void scanChangedInputs(const fs::path &dir = "/dev/input") {
    char events[4096];
    if (input_watch >= 0 && read(input_watch, events, sizeof(events)) > 0)
      scan(dir);
  }
  static bool mappingAxisNeutral(const Pad &p, unsigned axis) {
    const auto &a = p.abs[axis];
    const int64_t range = int64_t(a.maximum) - a.minimum;
    // Retain the narrow release band for the axis actually being mapped.
    // Unrelated stick drift must not prevent a fresh button/hat press.
    return range <= 0 || std::abs(int64_t(a.value) - p.mapping_rest[axis]) * 10 <= range;
  }
  static bool mappingKeysReleased(const Pad &p, int except = -1) {
    for (unsigned code = 0; code < KEY_CNT; ++code)
      if (int(code) != except && p.pressed[code]) return false;
    return true;
  }
  void cancelMapping() {
    mapping_step = -1;
    mapping_pending = mapping_alternate = mapping_alternate_prompt = false;
    repeat_action = -1;
  }
  void beginMapping(bool alternate = false) {
    mapping_alternate = alternate;
    mapping_alternate_prompt = false;
    mapping_step = 0;
    if (!alternate) {
      mapping_pad.clear();
      mapping_path.clear();
      new_map.fill(0);
    } else {
      // The primary map has already been committed, just like Main. Build
      // the optional second pass in memory; cancel must not change that file.
      for (auto slot : button_slots) new_map[slot] &= 0xffff;
    }
    mapping_release_pad.clear();
    mapping_release_path.clear();
    mapping_release_axis = -1;
    mapping_pending = false;
    for (auto &pad : pads)
      for (unsigned axis = 0; axis < ABS_CNT; ++axis)
        pad.mapping_axis_ready[axis] = mappingAxisNeutral(pad, axis);
    mapping_ready = mappingNeutral();
    repeat_action = -1;
  }
  unsigned mappingBinding() const {
    return (new_map[button_slots[mapping_step]] >> (mapping_alternate ? 16 : 0)) & 0xffff;
  }
  void setMappingBinding(unsigned code) {
    auto &slot = new_map[button_slots[mapping_step]];
    // Primary remapping replaces the old pair. Only the optional second
    // pass preserves the first binding, including when Space/USER skips it.
    slot = mapping_alternate ? (slot & 0xffffu) | ((code & 0xffffu) << 16)
                             : code & 0xffffu;
  }
  bool mappingNeutral() const {
    if (mapping_pending) {
      if (mapping_release_pad.empty()) return true; // Completed USER skip.
      for (const auto &p : pads)
        if (!p.disconnected && p.id == mapping_release_pad &&
            p.path == mapping_release_path) {
          // An unassigned slot is a keyboard skip. Only Space itself has to
          // come up, even if Enter or a modifier is still held.
          if (mappingBinding() == 0)
            return !p.pressed[KEY_SPACE];
          return mappingKeysReleased(p) &&
              (mapping_release_axis < 0 || mappingAxisNeutral(p, mapping_release_axis));
        }
      return false;
    }
    // Before a gesture, devices arm independently. A keyboard, second pad or
    // idle analog axis cannot hold every controller's mapping hostage.
    return pads.empty() || std::any_of(pads.begin(), pads.end(), [](const Pad &p) {
      return !p.disconnected && mappingKeysReleased(p);
    });
  }
  void finishMappingReport() {
    if (mapping_step < 0 || mapping_ready || !mappingNeutral()) return;
    mapping_ready = true;
    if (mapping_pending) {
      mapping_pending = false;
      if (++mapping_step == int(button_names.size())) {
        if (!mapping_pad.empty()) {
          fs::create_directories(fs::path(kit) / "inputs");
          atomicFile(fs::path(kit) / "inputs" /
                         ("NDS_input_" + mapping_pad + "_v3.map"),
                     new_map.data(), sizeof(new_map));
          for (auto &pad : pads) {
            if (pad.id == mapping_pad) pad.map = new_map;
            // Main offers the second pass for joypads, not keyboard maps.
            if (!mapping_alternate && pad.pad && !pad.disconnected &&
                pad.id == mapping_pad && pad.path == mapping_path)
              mapping_alternate_prompt = true;
          }
        }
        mapping_step = -1;
        mapping_alternate = false;
        if (mapping_alternate_prompt) cursor = 0;
        repeat_action = -1;
        message.clear();
        // The chosen gesture is released. Do not carry cached pre-wizard
        // menu/game button state into the newly saved mapping.
        for (auto &pad : pads) pad.joy = pad.menujoy = pad.combo = 0;
      }
    }
    dirty = true;
  }
  void mappingPress(Pad &p, int code) {
    if (code == KEY_ESC || code == KEY_F12) {
      cancelMapping();
      dirty = true;
      return;
    }
    if (mapping_pending) {
      // If the same trigger supplies a digital alias after its axis, retain
      // the button binding used by previous versions. Do not require a driver
      // to advertise or deliver that alias: an axis-only pull is sufficient.
      if (mapping_release_pad == p.id && mapping_release_path == p.path) {
        const auto chosen = mappingBinding();
        if ((code == BTN_TL2 && (chosen == 0x300 + ABS_Z * 2 ||
                                chosen == 0x301 + ABS_Z * 2)) ||
            (code == BTN_TR2 && (chosen == 0x300 + ABS_RZ * 2 ||
                                chosen == 0x301 + ABS_RZ * 2)))
          setMappingBinding(code);
      }
      return;
    }
    // key() supplies fresh digital edges, and inputs() arms each analog axis
    // after release. Ignore aliases of a button held while entering the wizard.
    if (code != KEY_SPACE && !mappingKeysReleased(p, code)) return;
    if (code != KEY_SPACE && mapping_pad.empty()) {
      mapping_pad = p.id;
      mapping_path = p.path;
    }
    if (code == KEY_SPACE || (mapping_pad == p.id && mapping_path == p.path)) {
      setMappingBinding(code == KEY_SPACE ? 0 : code);
      mapping_release_pad = p.id;
      mapping_release_path = p.path;
      mapping_release_axis = code >= 0x300 && code < 0x300 + ABS_CNT * 2 ?
          (code - 0x300) / 2 : code == BTN_TL2 ? ABS_Z : code == BTN_TR2 ? ABS_RZ : -1;
      mapping_pending = true;
      mapping_ready = false;
    }
  }
  void mappingSkip() {
    if (mapping_step < 0 || !mapping_ready || !mappingNeutral()) return;
    setMappingBinding(0);
    mapping_release_pad.clear();
    mapping_release_path.clear();
    mapping_release_axis = -1;
    mapping_pending = true;
    mapping_ready = false;
    finishMappingReport(); // USER already completed its press/release gesture.
  }
  void boardButtons(uint32_t buttons) {
    // MiSTer GPIO bits: OSD=1, USER=2. Like Main's short-button gestures,
    // act on release. OSD toggles the menu; USER shares Space's unassigned-
    // input operation in the mapper and resets the console during gameplay.
    buttons &= 3;
    if (!board_buttons_initialized) {
      board_buttons_initialized = true;
      board_buttons_previous = buttons;
      return; // Ignore a button already held at standalone takeover.
    }
    if (buttons == board_buttons_previous) return;
    if (!board_buttons_previous && buttons) {
      board_buttons_gesture = buttons;
      board_press_menu = menu;
      board_press_mapping = mapping_step >= 0 || mapping_alternate_prompt;
      board_press_mapping_step = mapping_step;
    } else if (buttons && board_buttons_gesture) {
      board_buttons_gesture |= buttons;
    }
    board_buttons_previous = buttons;
    if (buttons || !board_buttons_gesture) return;
    const auto gesture = board_buttons_gesture;
    board_buttons_gesture = 0;
    // Do not apply a release to a different menu/wizard entered while held.
    if (board_press_menu != menu || board_press_mapping != (mapping_step >= 0 || mapping_alternate_prompt)) return;
    if (mapping_alternate_prompt) {
      if ((gesture & 1) && board_press_mapping_step == -1) action(4);
      return;
    }
    if (mapping_step >= 0) {
      if (gesture & 1) { // OSD wins a chord; cancel without saving the draft.
        cancelMapping();
        dirty = true;
      } else if ((gesture & 2) && board_press_mapping_step == mapping_step) {
        mappingSkip();
      }
    } else if (gesture & 1) {
      action(4);
    } else if (!menu && (gesture & 2)) {
      // Use the same save/firmware-safe reset as the existing core menu.
      // Never forward a USER reset while the OSD owns input.
      try { reset(); }
      catch (const std::exception &e) { firmwareError("Cannot reset firmware", e.what()); }
    }
  }
  static bool held(const Pad &p, uint32_t mapping) {
    const unsigned lo = mapping & 65535, hi = mapping >> 16;
    return (lo && lo < p.pressed.size() && p.pressed[lo]) ||
           (hi && hi < p.pressed.size() && p.pressed[hi]);
  }
  static void rebuildButtons(Pad &p) {
    p.joy = 0;
    p.menujoy = 0;
    for (unsigned i = 0; i < GAME_BUTTON_COUNT; i++) {
      if (held(p, p.map[i]))
        p.joy |= 1u << i;
      if (held(p, p.menu_map[i]))
        p.menujoy |= 1u << i;
    }
    static const int codes[13] = {
        KEY_RIGHT,      KEY_LEFT,  KEY_DOWN, KEY_UP, KEY_X,
        KEY_Z,          KEY_S,     KEY_A,    KEY_Q,  KEY_W,
        KEY_RIGHTSHIFT, KEY_ENTER, KEY_SPACE};
    for (int i = 0; i < 13; i++)
      if (p.pressed[codes[i]])
        p.joy |= 1u << i;
    if (held(p, p.map[MIC_BUTTON]) || p.pressed[KEY_F11]) p.joy |= MIC_MASK;
    p.combo = 0;
    for (int i = 0; i < 2; i++) {
      unsigned keycode = p.system_map[21 + i] & 65535;
      if (keycode && keycode < p.pressed.size() && p.pressed[keycode])
        p.combo |= 1u << i;
    }
  }
  void key(Pad &p, int code, bool down) {
    if (code < 0 || code >= (int)p.pressed.size() || p.pressed[code] == down)
      return;
    const bool layout_was_held = held(p, p.map[VIDEO_LAYOUT_BUTTON]);
    p.pressed[code] = down;
    if (!down && code == repeat_code && p.id == repeat_pad)
      repeat_action = -1;
    if (mapping_step >= 0) {
      if (down) mappingPress(p, code);
      return;
    }
    const uint32_t oldmenu = p.menujoy;
    const unsigned oldcombo = p.combo;
    rebuildButtons(p);
    if (slot_cmd || slot_exporting || slot_on_open) return;
    // Decide only on the F1 press, using the same keyboard's modifiers.
    // Alt release and typematic repeats must never turn a save into a load.
    if (down && code == KEY_F1) {
      if (p.pressed[KEY_LEFTCTRL] || p.pressed[KEY_RIGHTCTRL] ||
          p.pressed[KEY_LEFTMETA] || p.pressed[KEY_RIGHTMETA] ||
          p.pressed[KEY_LEFTSHIFT] || p.pressed[KEY_RIGHTSHIFT]) return;
      const bool capture = p.pressed[KEY_LEFTALT] || p.pressed[KEY_RIGHTALT];
      if (!menu) slotBegin(capture ? 1 : 2);
      else if (!browser && !system_menu && !storage_choices && !mapping_alternate_prompt &&
               !reset_confirm && !recent_clear_confirm && !firmware_error_dialog &&
               stateSelectable(capture ? SAVE_STATE_CURSOR : LOAD_STATE_CURSOR))
        slotBegin(capture ? 1 : 2, true);
      return;
    }
    if (down && (code == KEY_F12 || code == BTN_MODE ||
                 (p.combo == 3 && oldcombo != 3))) {
      action(4);
      return;
    }
    if (!menu && down && !layout_was_held && held(p, p.map[VIDEO_LAYOUT_BUTTON])) {
      // A mapped press cycles HDMI and alternates the single native VGA
      // panel. Menu selectors stay independent. Scaled VGA mirrors HDMI.
      cycleDigitalLayout();
      if (independent_outputs_supported && video_flags_known &&
          !(video_flags & ((1u << 2) | (1u << 12))))
        status = independentDisplayStatus(status) ^ ANALOG_TOUCH;
      sendstatus();
    }
    if (!menu || !down)
      return;
    if (!reset_confirm && !recent_clear_confirm &&
        (code == KEY_GRAVE || mappedButton(p.system_map[10], code))) {
      action(9); // Main maps system Select through JOY_R2 to KEY_GRAVE.
      return;
    }
    if (recent_view && !recent_clear_confirm && code == KEY_BACKSPACE) {
      recent_clear_confirm = true;
      recent_cursor = cursor;
      cursor = 0; // No, matching Main.
      repeat_action = -1;
      dirty = true;
      return;
    }
    if (recent_view && !recent_clear_confirm && (code == KEY_HOME || code == KEY_END)) {
      cursor = code == KEY_HOME ? 0 : int(recent_entries.size()) - 1;
      scroll_offset = 0;
      next_scroll = ms() + 1000;
      dirty = true;
      return;
    }
    if (browser && (code == KEY_PAGEUP || code == KEY_PAGEDOWN)) {
      action(code == KEY_PAGEUP ? 5 : 6);
      return;
    }
    if (browser && !recent_clear_confirm) {
      static const int lettercodes[] = {
          KEY_A, KEY_B, KEY_C, KEY_D, KEY_E, KEY_F, KEY_G, KEY_H, KEY_I,
          KEY_J, KEY_K, KEY_L, KEY_M, KEY_N, KEY_O, KEY_P, KEY_Q, KEY_R,
          KEY_S, KEY_T, KEY_U, KEY_V, KEY_W, KEY_X, KEY_Y, KEY_Z};
      for (int i = 0; i < 26; i++)
        if (code == lettercodes[i]) {
          for (size_t offset = 1; offset <= roms.size(); offset++) {
            size_t index = (cursor + offset) % roms.size();
            if (!roms[index].name.empty() &&
                ::tolower((unsigned char)roms[index].name[0]) == 'a' + i) {
              cursor = index;
              scroll_offset = 0;
              next_scroll = ms() + 1000;
              dirty = true;
              return;
            }
          }
        }
    }
    auto navigate = [&](int a) {
      action(a);
      repeat_action = a;
      repeat_code = code;
      repeat_pad = p.id;
      next_repeat = ms() + 350;
    };
    unsigned confirm = p.system_map[23] & 65535, back = p.system_map[23] >> 16;
    if (!confirm)
      confirm = p.system_map[4] & 65535;
    if (!back)
      back = p.system_map[5] & 65535;
    if (code == KEY_UP || ((p.menujoy & 8) && !(oldmenu & 8)))
      navigate(0);
    else if (code == KEY_DOWN || ((p.menujoy & 4) && !(oldmenu & 4)))
      navigate(1);
    else if (code == KEY_ENTER || (unsigned)code == confirm) {
      action(2);
      // Do not turn a held menu confirmation into a DS button on resume.
      if (slot_cmd) {
        p.pressed[code] = false;
        rebuildButtons(p);
      }
    }
    else if (code == KEY_ESC || (unsigned)code == back)
      action(3);
    else if (code == KEY_LEFT || ((p.menujoy & 2) && !(oldmenu & 2)))
      navigate(5);
    else if (code == KEY_RIGHT || ((p.menujoy & 1) && !(oldmenu & 1)))
      navigate(6);
    else if (code == KEY_MINUS || code == KEY_KPMINUS)
      action(7);
    else if (code == KEY_EQUAL || code == KEY_KPPLUS)
      action(8);
  }
  static int axisDirection(const input_absinfo &axis) {
    const int64_t center = (int64_t(axis.minimum) + axis.maximum) / 2;
    const int64_t deadzone = (int64_t(axis.maximum) - axis.minimum) / 4;
    return axis.value < center - deadzone ? -1 : axis.value > center + deadzone ? 1 : 0;
  }
  void updateTouchStick(Pad &p, int code) {
    const int rx = p.right_x, ry = p.right_y;
    if ((code == rx || code == ry) &&
        p.abs[code].maximum > p.abs[code].minimum) {
      p.touch_analog_valid = true;
      const auto &a = p.abs[code];
      const int64_t range = int64_t(a.maximum) - a.minimum;
      const int64_t offset = int64_t(a.value) * 2 - a.minimum - a.maximum;
      // Ignore the inner 3% of each half-axis before rounding to the
      // core's signed 8-bit coordinates. This also treats both center
      // values of an even-sized range (DualSense 127/128) as neutral.
      int value = offset * 100 >= -range * 3 && offset * 100 <= range * 3
          ? 0 : std::clamp(int((int64_t(a.value) - a.minimum) * 255 / range) -
                               128, -128, 127);
      int shift = code == rx ? 0 : 8;
      const auto previous = p.analog;
      p.analog = (p.analog & ~(255 << shift)) | (uint8_t(value) << shift);
      if (!menu && p.analog != previous)
        touchAnalog(expandTouchAnalog(rotateTouchAnalog(p.analog, touch_rotation), touch_range));
    }
  }
  void resyncButtons(Pad &p) {
    // An evdev overrun can lose the only edge for a held D-pad direction.
    // Reconstruct levels at SYN_REPORT without triggering menu actions.
    std::array<unsigned char, (KEY_CNT + 7) / 8> keys{};
    if (ioctl(p.fd, EVIOCGKEY(sizeof(keys)), keys.data()) >= 0) {
      for (unsigned code = 0; code < KEY_CNT; ++code)
        p.pressed[code] = (keys[code / 8] >> (code % 8)) & 1;
    }
    for (unsigned code = 0; code < ABS_CNT; ++code) {
      auto &axis = p.abs[code];
      if (axis.maximum <= axis.minimum || ioctl(p.fd, EVIOCGABS(code), &axis) < 0)
        continue;
      const int direction = axisDirection(axis);
      p.pressed[0x300 + 2 * code] = direction < 0;
      p.pressed[0x301 + 2 * code] = direction > 0;
      updateTouchStick(p, code);
    }
    rebuildButtons(p);
  }
  void resyncTouchpad(Pad &p) {
    p.touchpad.touching = p.touchpad.single = false;
    std::array<unsigned char, (KEY_CNT + 7) / 8> keys{};
    if (ioctl(p.fd, EVIOCGKEY(sizeof(keys)), keys.data()) >= 0) {
      for (const auto code : {BTN_TOUCH, BTN_TOOL_FINGER})
        p.touchpad.key(code, keys[code / 8] & (1u << (code % 8)));
    }
    for (const auto code : {ABS_X, ABS_Y}) {
      input_absinfo axis{};
      if (ioctl(p.fd, EVIOCGABS(code), &axis) >= 0)
        p.touchpad.absolute(code, axis.value);
    }
    p.touchpad.rebase();
    // A button held across a lost report or discovery must be released before
    // it can press again. Never resurrect a touch without a fresh click.
    p.mouse = p.lastmouse = 0;
    p.x = p.y = 0;
  }
  void mouseReport(Pad &p) {
    if (!menu && (p.x || p.y || p.mouse != p.lastmouse)) {
      touch_mouse_owner = true;
      // PS/2 Y points upward. Rotate in screen coordinates, then convert back.
      auto [dx, dy] = rotateTouch(std::clamp(p.x, -127, 127),
                                -std::clamp(p.y, -127, 127), touch_rotation);
      int x = dx, y = -dy;
      spi.cmd(Spi::IO, 4,
              {uint16_t(8 | mouseButtons() | touch_button_mouse |
                        (x < 0 ? 16 : 0) | (y < 0 ? 32 : 0)),
               uint16_t(uint8_t(x)), uint16_t(uint8_t(y))});
    }
    p.lastmouse = p.mouse;
    p.x = p.y = 0;
  }
  void touchpadInput(Pad &p, const input_event &e) {
    if (e.type == EV_SYN && e.code == SYN_DROPPED) {
      p.touchpad.dropped = true;
      p.touchpad.rebase();
      p.mouse = p.lastmouse = 0;
      p.x = p.y = 0;
      spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons() | touch_button_mouse), 0, 0});
    } else if (p.touchpad.dropped) {
      // Kernel contract: discard through the next SYN_REPORT, then query the
      // current state. Do not apply partial coordinates or buffered clicks.
      if (e.type == EV_SYN && e.code == SYN_REPORT) {
        resyncTouchpad(p);
        p.touchpad.dropped = false;
      }
    } else if (e.type == EV_ABS) {
      p.touchpad.absolute(e.code, e.value);
    } else if (e.type == EV_KEY && e.value != 2) {
      if (e.code == BTN_LEFT) p.mouse = e.value ? 1 : 0;
      else p.touchpad.key(e.code, e.value != 0);
    } else if (e.type == EV_SYN && e.code == SYN_REPORT) {
      const auto [dx, dy] = p.touchpad.report(!menu, nds_touchpad::SENSITIVITY_PERCENT[touchpad_sensitivity]);
      p.x = dx; p.y = -dy;
      mouseReport(p);
    }
  }
  void inputs() {
    input_event events[16];
    for (auto &p : pads) {
      auto reported = p.joy;
      size_t next = 0, count = 0;
      ssize_t bytes;
      for (;;) {
        if (next == count) {
          bytes = read(p.fd, events, sizeof(events));
          if (bytes < ssize_t(sizeof(input_event))) break;
          count = size_t(bytes) / sizeof(input_event);
          next = 0;
        }
        const auto &e = events[next++];
        if (p.touchpad.enabled) {
          touchpadInput(p, e);
          continue;
        }
        if (e.type == EV_SYN && e.code == SYN_DROPPED) {
          if (mapping_step >= 0 || mapping_alternate_prompt) {
            cancelMapping();
            message = "Input interrupted; define again";
            dirty = true;
          }
          p.input_dropped = true;
          if (repeat_pad == p.id) repeat_action = -1;
          p.joy = p.menujoy = p.combo = 0;
          p.pressed.fill(false);
          p.analog = 0;
          p.mouse = p.lastmouse = 0;
          touch_button_mouse = 0;
          spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons()), 0, 0});
          touchAnalog(0);
          p.x = p.y = 0;
        } else if (p.input_dropped) {
          if (e.type == EV_SYN && e.code == SYN_REPORT) {
            resyncButtons(p);
            p.input_dropped = false;
          }
        } else if (e.type == EV_KEY && e.value != 2) {
          if (e.code >= BTN_LEFT && e.code <= BTN_MIDDLE) {
            unsigned bit = 1u << (e.code - BTN_LEFT);
            p.mouse = e.value ? p.mouse | bit : p.mouse & ~bit;
          } else
            key(p, e.code, e.value != 0);
        } else if (e.type == EV_ABS) {
          if (e.code >= ABS_CNT) continue;
          p.abs[e.code].value = e.value;
          updateTouchStick(p, e.code);
          if (mapping_step >= 0) {
            const auto &a = p.abs[e.code];
            const int64_t range = int64_t(a.maximum) - a.minimum;
            const int rest = p.mapping_rest[e.code];
            const int64_t delta = int64_t(e.value) - rest;
            const bool endpoint = rest == a.minimum || rest == a.maximum;
            const bool armed = p.mapping_axis_ready[e.code];
            const bool pressed = range > 0 &&
                std::abs(delta) * 4 > range * (endpoint ? 3 : 1);
            if (mappingAxisNeutral(p, e.code)) p.mapping_axis_ready[e.code] = true;
            else if (pressed) p.mapping_axis_ready[e.code] = false;
            if (range > 0) {
              // Keep normal gameplay's synthesized key state current without
              // feeding its resting trigger direction into the wizard.
              const int direction = axisDirection(a);
              p.pressed[0x300 + e.code * 2] = direction < 0;
              p.pressed[0x301 + e.code * 2] = direction > 0;
            }
            // Analog-only triggers map the pull direction, never their
            // resting endpoint. All further events wait for full release.
            if (!p.mapping_pointer && armed && pressed)
              mappingPress(p, 0x300 + e.code * 2 + (delta > 0));
            continue;
          }
          // Preserve the existing axis codes and gameplay thresholds.
          if (p.abs[e.code].maximum > p.abs[e.code].minimum) {
            const int direction = axisDirection(p.abs[e.code]);
            key(p, 0x300 + e.code * 2, direction < 0);
            key(p, 0x301 + e.code * 2, direction > 0);
          }
        } else if (e.type == EV_REL) {
          if (e.code == REL_X)
            p.x += e.value;
          if (e.code == REL_Y)
            p.y -= e.value;
        } else if (e.type == EV_SYN && e.code == SYN_REPORT) {
          // Finish only at a complete evdev report, after both the digital
          // and analog halves of a physical control have been released.
          finishMappingReport();
          mouseReport(p);
          // A press and release can both be queued after a slow host poll.
          // Forward complete reports in order, including other held pads.
          if (p.joy != reported) {
            reported = p.joy;
            if (!menu) sendButtons();
          }
        }
      }
      if (bytes < 0 && errno == ENODEV) {
        p.disconnected = true;
        p.joy = 0;
        p.pressed.fill(false);
        p.analog = 0;
        if (!p.touchpad.enabled) touchAnalog(0);
        if (repeat_pad == p.id)
          repeat_action = -1;
        if (p.lastmouse)
          spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons() | touch_button_mouse), 0, 0});
        p.mouse = p.lastmouse = 0;
        nextscan = 0;
      }
    }
    // Also reconcile menu transitions, resyncs, disconnects and slot commands.
    syncScreenPeek();
    sendButtons();
  }
  void sendButtons() {
    uint32_t j = 0;
    for (const auto &p : pads)
      if (!p.disconnected) j |= p.joy;
    const unsigned touch_mouse = !menu && touch_mouse_owner && (j & TOUCH_MASK) ? 1 : 0;
    if (touch_mouse) j &= ~TOUCH_MASK;
    if (touch_mouse != touch_button_mouse) {
      touch_button_mouse = touch_mouse;
      spi.cmd(Spi::IO, 4, {uint16_t(8 | mouseButtons() | touch_mouse), 0, 0});
    }
    joy(menu ? 0 : j);
  }

public:
  Host(std::string k, std::string r, fs::path sd = "/media/fat")
      : kit(k), romdir(r), savedir((sd / "saves/NDS").string()), sd_root(sd) {
    core_root = sd_root;
    // A vertical cabinet can need the opposite OSD scan direction.
    // Only the digital OSD command changes. Do not rotate game or touch.
    std::ifstream menu_config(fs::path(kit) / "NDS_flip_menu.cfg");
    std::string menu_value;
    flip_vertical_menu = std::getline(menu_config, menu_value) && menu_value == "1";
    const char *diagnostics = std::getenv("NDS_FIRMWARE_DIAGNOSTICS");
    firmware_diagnostics = diagnostics && std::strcmp(diagnostics, "1") == 0;
    speed_hacks_available = fs::is_regular_file(fs::path(kit) / "fmv/nsmb_hooks.json");
    if (speed_hacks_available) {
      auto speed_config = fs::path(kit) / "NDS_speed.cfg";
      if (!fs::exists(speed_config))
        speed_config = fs::path(kit) / "defaults/NDS_speed.cfg";
      speed_hacks = readSpeedHacks(speed_config);
      if (const char *mode = std::getenv("NDS_NSMB_PATCH")) {
        speed_hacks = 0;
        for (unsigned i=0;i<SPEED_MODES.size();++i) if (std::strcmp(mode,SPEED_MODES[i]) == 0) speed_hacks=i;
      }
    }
    fs::create_directories(savedir);
#ifdef STANDALONE_TEST
    // Fixture tests must never touch a running standalone session's heartbeat.
    heartbeat = open((fs::path(kit) / "test-heartbeat").c_str(),
                     O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
#else
    heartbeat = open("/tmp/nds-standalone-heartbeat",
                     O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
#endif
    require(heartbeat >= 0, "heartbeat");
    auto cfgpath = fs::path(kit) / "NDS_v1.CFG";
    if (!fs::exists(cfgpath))
      cfgpath = sd_root / "config/NDS_v1.CFG";
    std::ifstream cfg(cfgpath, std::ios::binary);
    cfg.read((char *)full_status.data(), sizeof(full_status));
    cycled_order = false;
    status = cleanStatus(full_status[0]);
    if (status & FPS_ENABLED) {
      std::ifstream file(fs::path(kit) / "NDS_fps.cfg", std::ios::binary);
      const std::string saved((std::istreambuf_iterator<char>(file)), {});
      fps_mode = saved == "NDS-FPS-v1\n2\n" ? nds4mister::fps::Detailed : nds4mister::fps::Simple;
    }
    std::ifstream graphics_config(fs::path(kit) / "NDS_graphics.cfg", std::ios::binary);
    const std::string graphics_contents((std::istreambuf_iterator<char>(graphics_config)), {});
    half_rows = graphics_contents == "NDS-Graphics-v2\naa=off\nrows=half\n";
    quarter_3d = graphics_contents == "NDS-Graphics-v2\naa=off\nrows=quarter\n";
    tiny_3d = graphics_contents == "NDS-Graphics-v2\naa=off\nrows=tiny\n";
    anti_alias = graphics_contents == "NDS-Graphics-v1\naa=on\n" ||
        graphics_contents == "NDS-Graphics-v2\naa=on\nrows=native\n";
    require(!std::getenv("NDS4MISTER_GRAPHICS_CONTROL") || graphics_control.attached(),
            "graphics control mapping");
    graphics_control.set(anti_alias, half_rows, render_off, quarter_3d, tiny_3d);
    std::ifstream video_config(fs::path(kit) / "NDS_video.cfg", std::ios::binary);
    const std::string video_contents((std::istreambuf_iterator<char>(video_config)),
                                     std::istreambuf_iterator<char>());
    direct_video_crt = video_contents != "NDS-DirectVideo-v1\nretrotink\n";
    std::ifstream display_config(fs::path(kit) / "NDS_display.cfg", std::ios::binary);
    const std::string display((std::istreambuf_iterator<char>(display_config)), {});
    for (auto panel : {LargePanel::None, LargePanel::Main, LargePanel::Touch}) {
      if (display == displayConfig(panel, true)) full_screen = true;
      else if (display != displayConfig(panel, false)) continue;
      if (!(status & LAYOUT_MASK)) large_panel = panel;
      break;
    }
    std::ifstream grid_config(fs::path(kit) / "NDS_pixel_grid.cfg", std::ios::binary);
    const std::string grid_contents((std::istreambuf_iterator<char>(grid_config)), {});
    for (unsigned i = 0; i < 4; ++i)
      if (grid_contents == "NDS-PixelGrid-v1\n" + std::to_string(i) + "\n") pixel_grid = i;
    std::ifstream touch_config(fs::path(kit) / "NDS_touch.cfg");
    std::string touch_header, touch_value;
    if (std::getline(touch_config, touch_header) &&
        (touch_header == "NDS-TouchRotation-v1" || touch_header == "NDS-TouchRotation-v2") &&
        std::getline(touch_config, touch_value))
      for (unsigned i = 0; i < 3; ++i)
        if (touch_value == TOUCH_ROTATION_NAMES[i]) {
          // v1 named the forward input transform. Preserve its effective
          // movement under the corrected display-oriented labels, including
          // users who saved the opposite-direction workaround. Save as v2
          // only when requested; repeated loads must not flip it again.
          touch_rotation = TouchRotation(touch_header == "NDS-TouchRotation-v1" && i ? 3 - i : i);
        }
    std::ifstream stick_config(fs::path(kit) / "NDS_stick.cfg");
    const std::string stick_contents((std::istreambuf_iterator<char>(stick_config)),
                                     std::istreambuf_iterator<char>());
    for (unsigned i = 0; i < TOUCH_RANGE_PERCENT.size(); ++i)
      if (stick_contents == "NDS-StickRange-v1\n" + std::to_string(TOUCH_RANGE_PERCENT[i]) + "\n")
        touch_range = i;
    std::ifstream state_config(fs::path(kit) / "NDS_state.cfg", std::ios::binary);
    const std::string state_contents((std::istreambuf_iterator<char>(state_config)), {});
    for (unsigned i=0;i<3;++i)
      if (state_contents == "NDS-SaveState-v1\n" + std::to_string(i) + "\n")
        sd_policy = SDPolicy(i);
    std::ifstream touchpad_config(fs::path(kit) / "NDS_touchpad.cfg");
    const std::string touchpad_contents((std::istreambuf_iterator<char>(touchpad_config)), {});
    for (unsigned i = 0; i < nds_touchpad::SENSITIVITY_PERCENT.size(); ++i)
      if (touchpad_contents == "NDS-Touchpad-v1\n" +
          std::to_string(nds_touchpad::SENSITIVITY_PERCENT[i]) + "\n")
        touchpad_sensitivity = i;
    std::ifstream ini(sd_root / "MiSTer.ini");
    std::string text((std::istreambuf_iterator<char>(ini)),
                     std::istreambuf_iterator<char>());
    browse_expand = browserExpand(text);
    recents_enabled = recentEnabled(text);
    system_rows = systemMenuRows(systemMenuOptions(text, sd_root / "config/NDS_afilter.cfg"));
    idle_since = ms();
    version_footer.reset(idle_since);
    currentdir = fs::path(romdir);
    try {
      storage_preferences = nds_storage::Preferences::read(storageConfig());
    } catch (const std::exception &e) {
      log(e.what());
      message = "Storage settings need reselecting";
    }
    sendstatus();
    joy(0);
    initializeVideoMetadata();
    log(std::string(CORE_VERSION) + " standalone host ready status=" + std::to_string(status));
  }
  ~Host() {
    closeSlot();
    if (input_watch >= 0) close(input_watch);
    for (auto &p : pads)
      close(p.fd);
    if (save >= 0) {
      fdatasync(save);
      close(save);
    }
    if (heartbeat >= 0)
      close(heartbeat);
  }
  void watchInputs(const fs::path &dir = "/dev/input") {
    input_watch = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (input_watch >= 0 && inotify_add_watch(input_watch, dir.c_str(),
            IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM) < 0) {
      close(input_watch);
      input_watch = -1;
    }
    scan(dir);
  }
  void load(const std::string &path) {
    slot_cache.reset();
    log("loading " + path);
    require(!live_main(), "another MiSTer process started");
    beginLoading(fs::path(path).filename().string());
    loading_started = ms();
    clearConsoleInputs();
    drain(450);
    uint64_t next_main_check = 0;
    RomReader *active_reader = nullptr;
    const auto service = [&] {
      if (!running) throw std::runtime_error("ROM load interrupted");
      if (ms() >= next_main_check) {
        require(!live_main(), "another MiSTer process started");
        scanChangedInputs();
        next_main_check = ms() + 500;
      }
      sector();
      beat();
      if (active_reader && active_reader->workProgress() >= 0)
        updateLoading(active_reader->workProgress(), 10000);
    };
    const char* automatic_movies = std::getenv("NDS_FMV_AUTO");
    const bool prepare_movies = automatic_movies && std::strcmp(automatic_movies, "1") == 0;
    const bool sdram_cartridge_available = (firmwareControl().flags & 0x8000) != 0;
    RomReader reader(path, (prepare_movies || RomReader::guestPatchRequested() ||
                           (speed_hacks_available && speed_hacks)) ?
        (fs::path(kit) / "fmv").string() : std::string(), SPEED_MODES[speed_hacks], prepare_movies,
        sdram_cartridge_available);
    active_reader = &reader;
    // File validation and all CIFS reads run outside the SPI/heartbeat owner.
    const auto file_size = reader.size(service);
    log(std::string(reader.framed() ? "ROM stream ready; verification pending after " :
                                    "ROM preparation completed in ") +
        std::to_string(ms() - loading_started) + " ms");
    service();
    const auto transfer_start = std::clamp(reader.workProgress(), 0, 9800);
    const auto transfer_size = reader.transferBytes(file_size);
    const auto ddr_transfer_size = RomReader::transferSize(file_size);
    const auto storage_size = RomLayout::storageSize(file_size);
    const auto progress_size = reader.fullCartridge() ? RomReader::max_file_size : storage_size;
    // Reserve every destination before touching FIO. Large files use the
    // expanded windows; Linux console and graphics/control retain their owners.
    requireHostSaveProfile();
    if (RomLayout::extended(file_size) && !(firmwareControl().flags & 0x4000))
      throw std::runtime_error("Large ROM requires the matching 464 MiB cartridge-capable FPGA core");
    RomMapping mapping(file_size);
    // Fingerprint prepared bytes as they arrive in order. A later patch or
    // out-of-order stream still requires a pass over the final mapping.
    bool sequential=!reader.framed();
    XXH64_state_t state_ddr;
    XXH64_reset(&state_ddr,0);
    XXH64_state_t state_tail;
    XXH64_reset(&state_tail,0);
    firmwareControl(1);
    flushFirmware();
    uploadDirectGameAssets();
    seedGameClock();
    spi.cmd(Spi::FIO, 0x55, {uint16_t(RomLayout::index(file_size) | (reader.fullCartridge() ? 0x400 : 0))});
    spi.cmd(Spi::FIO, 0x56, {0x2e4e, 0x4453});
    // hps_io interprets the optional words as a starting upload address.
    // Full backing streams only the SDRAM tail, beginning at tail offset zero;
    // using a trimmed file's size here would start at a nonzero/odd address.
    const auto fio_start = reader.fullCartridge() ? 0 : file_size;
    spi.cmd(Spi::FIO, 0x53, {255, uint16_t(fio_start), uint16_t(fio_start >> 16)});
    // Download's rising edge asks the save bridge to flush the outgoing cart.
    drain(100);
    size_t off = 0;
    if (reader.framed()) {
      // The worker can relocate files but never maps cartridge memory. Clear
      // every destination while the CPUs are held, including gaps and old ROMs.
      while (off < storage_size) {
        service();
        const auto chunk = mapping.at(off);
        const auto n = std::min<size_t>(262144, chunk.size);
        memset(chunk.data, 0xff, n);
        off += n;
      }
      reader.transferFramed(file_size, service,
          [&](uint64_t at, const unsigned char *data, size_t size) {
            while (size) {
              const auto chunk = mapping.at(at);
              const auto n = std::min<size_t>(size, chunk.size);
              memcpy(chunk.data, data, n);
              at += n; data += n; size -= n;
            }
          }, [&](uint64_t done, uint64_t total) {
            if (reader.workProgress() < 0) updateLoading(done * 8000 / total, 10000);
          }, [&] {
            if (reader.workProgress() < 0) updateLoading(8000, 10000);
          });
      updateLoading(9900, 10000);
      log("ROM streamed verification and preparation completed");
    } else {
    slot_sd::Bytes staging(262144);
    while (off < ddr_transfer_size) {
      const auto chunk = mapping.at(off);
      const size_t n=reader.read(staging.data(), std::min<size_t>(staging.size(), std::min<uint64_t>(chunk.size, ddr_transfer_size - off)), service);
      XXH64_update(&state_ddr,staging.data(),n);
      memcpy(chunk.data,staging.data(),n);
      off+=n;
      updateLoading(transfer_start + (9800 - transfer_start) * uint64_t(off) / progress_size, 10000);
    }
    if (reader.fullCartridge()) {
      log("Uploading exact cartridge tail to SDRAM");
      std::array<unsigned char, 4096> tail;
      // Every byte of the 48 MiB aperture is initialized under reset. The
      // original file stays read-only; trimmed images get an erased FF tail.
      for (uint64_t at = storage_size; at < RomReader::max_file_size; at += tail.size()) {
        tail.fill(0xff);
        const auto count = at < transfer_size ? std::min<uint64_t>(tail.size(), transfer_size-at) : 0;
        size_t got = 0;
        while (got < count) got += reader.read(tail.data()+got, count-got, service);
        service();
        XXH64_update(&state_tail,tail.data(),tail.size());
        spi.begin(Spi::FIO, 0x54);
        try {
          for (size_t i=0; i<tail.size(); i+=2)
            spi.word(uint16_t(tail[i]) | uint16_t(tail[i+1])<<8);
        } catch (...) { spi.end(); throw; }
        spi.end();
        updateLoading(transfer_start + (9800-transfer_start)*(at+tail.size())/RomReader::max_file_size, 10000);
      }
    }
    reader.finish(file_size, service);
    }
    // The extended FPGA aperture always backs 464 MiB. A trimmed file must not
    // expose a prior cartridge's bytes between its EOF and that boundary.
    while (off < storage_size) {
#ifdef STANDALONE_TEST
      if (RomMapping::test_before_padding_write) RomMapping::test_before_padding_write(off);
#endif
      service();
      const auto chunk = mapping.at(off);
      const auto n = std::min<size_t>(262144, chunk.size);
      memset(chunk.data, 0xff, n);
      off += n;
      updateLoading(transfer_start + (9800 - transfer_start) * uint64_t(off) / storage_size, 10000);
    }
    service();
    __sync_synchronize();
    const char* movie_fast = std::getenv("NDS_FMV_COLOR_FAST");
    if (movie_fast && std::strcmp(movie_fast,"1") == 0) {
      const auto staged = mapping.at(0);
      const bool applied = nds_fmv::apply(static_cast<uint8_t*>(staged.data), staged.size, file_size);
      if (applied) sequential=false;
      log(applied ? "FMV decoder fast paths applied to qualified staged Castlevania revision" :
                    "FMV decoder fast paths skipped: ROM identity or code differs");
      __sync_synchronize();
    }
    const auto *header = static_cast<const uint8_t *>(mapping.at(0).data);
    const uint32_t game_code = uint32_t(header[12]) | uint32_t(header[13]) << 8 |
                               uint32_t(header[14]) << 16 | uint32_t(header[15]) << 24;
    slotIdentify(header,file_size,XXH64_digest(&state_tail),path);
    if(sequential) slot_rom=XXH64_digest(&state_ddr);
    const uint64_t nand_base = (uint64_t(header[0x96]) | uint64_t(header[0x97]) << 8) << 17;
    mapping.reset();
    const uint8_t save_type = nds_save_profile::lookup(game_code);
    if (nds_nand::bytes(save_type)) {
      if (!(firmwareControl().flags & 0x1000))
        throw std::runtime_error("NAND cartridge saves require the matching NAND-capable FPGA core");
      // Older AXBJ cartridges lack this header field. Do not guess their
      // bank layout or touch their save until that variant is verified.
      if (!nand_base || uint64_t(nand_base) + nds_nand::bytes(save_type) > 0x08000000)
        throw std::runtime_error("Unsupported NAND cartridge save-region header; save preserved");
    }
    if (reader.fullCartridge()) {
      spi.cmd(Spi::FIO, 0x53, {0});
      require((firmwareControl().flags & 0x2000) != 0, "Cartridge SDRAM upload incomplete; game remains held");
    }
    mount(path, save_type);
    slotStartCache();
    if (!reader.fullCartridge()) spi.cmd(Spi::FIO, 0x53, {0});
    uploadSaveProfile(game_code);
    firmwareControl(3);
    waitFirmware(3, 0, 3000, "direct game boot release");
    updateLoading(10000, 10000);
    native_firmware = false;
    game = path;
    currentdir = fs::path(path).parent_path();
    try { remember(path); }
    catch (const std::exception &e) { log(std::string("recent files: ") + e.what()); }
    menu = false;
    browser = system_menu = display_menu = touch_menu = false;
    recent_view = recent_clear_confirm = false;
    osd(false);
    log("ROM started " + path);
  }
  void run(unsigned seconds) {
    openSlot();
    uint64_t end = seconds ? ms() + seconds * 1000ull : ~0ull;
    unsigned loops = 0;
    std::vector<pollfd> fds;
    while (running && ms() < end) {
      beat();
      if (ms() >= nextscan) {
        require(!live_main(), "another MiSTer process started");
        nextscan = ms() + 1500;
        scan();
      }
      inputs();
      if (storage_job)
        pollStorage();
      serviceFramebufferMetadataRequest();
      for (int i = 0; i < 4; i++)
        if (!sector())
          break;
      if (native_firmware && firmware_slot_mounted && !firmware_failed && ms() >= next_firmware_poll) {
        next_firmware_poll = ms() + 250;
        try {
          const auto state = firmwareControl();
          if (state.flags & 0x80)
            throw std::runtime_error("Firmware controller error " + std::to_string(state.error));
        } catch (const std::exception &e) { firmwareStorageFailure(e); }
      }
      if (slot_cmd) serviceSlot();
      else boardButtons(spi.buttons());
      if (slot_on_open) slotFlushOnOpen();
      if (menu && repeat_action >= 0 && ms() >= next_repeat) {
        action(repeat_action);
        next_repeat = ms() + 90;
      }
      if (dirty)
        draw();
      if (menu) animateMenu(ms());
      else if (fps_mode != nds4mister::fps::Off) serviceFps(ms());
      if (++loops % 500 == 0 && save >= 0)
        require(fdatasync(save) == 0, "save sync");
      fds.clear();
      fds.reserve(pads.size() + 2);
      for (auto &p : pads)
        fds.push_back({p.fd, POLLIN, 0});
      const auto si=fds.size();
      fds.push_back({slot_fd, POLLIN, 0});
      fds.push_back({input_watch, POLLIN, 0});
      const bool caching=slot_cache && slotCacheStep();
      if (poll(fds.data(), fds.size(), caching?0:2) > 0) {
        if (fds.back().revents & POLLIN) scanChangedInputs();
        if (fds[si].revents & POLLIN) slotInput();
      }
    }
    // Neutral input first; service delayed dirty-sector requests before handing
    // off.
    clearConsoleInputs();
    if (game_clock_seeded) { firmwareControl(1); flushGameClock(); }
    if (firmware_slot_mounted && !firmware_failed) {
      // A clean exit may follow SIGTERM (running=0); flush still owns SPI.
      const auto previous = running;
      running = 1;
      try { firmwareControl(1); flushFirmware(); }
      catch (...) { running = previous; throw; }
      running = previous;
    }
    drain(500);
    osd(false);
    if (save >= 0) require(fdatasync(save) == 0, "sync save before core handoff");
    if (!selected_core.empty())
      atomicFile(fs::path(kit) / "core-request.txt", selected_core.data(), selected_core.size());
    log("clean exit reads=" + std::to_string(reads) +
        " writes=" + std::to_string(writes));
  }
};
int main(int argc, char **argv) {
  if (argc == 2 && !std::strcmp(argv[1], "--expand-kart-arm9"))
    return expandKartArm9();
  signal(SIGTERM, stop);
  signal(SIGINT, stop);
  signal(SIGHUP, SIG_IGN);
  signal(SIGUSR1, request_framebuffer_metadata);
  try {
    require(argc >= 3,
            "usage: host KIT ROMDIR [ROM] [SECONDS] [SUPERVISOR_PID]");
    if (argc > 5) {
      pid_t parent = pid_t(std::stol(argv[5]));
      tie_to_parent(parent);
    }
    int lock = open("/tmp/nds-standalone-host.lock",
                    O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, "host lock");
    require(running, "supervisor exited before host start");
    Host h(argv[1], argv[2]);
    h.watchInputs();
    if (argc > 3 && strcmp(argv[3], "-"))
      h.load(argv[3]);
    h.run(argc > 4 ? atoi(argv[4]) : 0);
    return 0;
  } catch (const std::exception &e) {
    fprintf(stderr, "standalone host failed: %s\n", e.what());
    return 1;
  }
}
