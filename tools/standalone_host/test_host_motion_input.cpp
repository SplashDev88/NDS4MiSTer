// SPDX-License-Identifier: GPL-3.0-only
// Exercise real device discovery and event handling without physical evdev nodes.
#include <sys/ioctl.h>
#include <linux/input.h>
#include <cerrno>
static int motion_test_ioctl(int fd, unsigned long request, void *argument);
// The display host also uses integer I2C ioctls. Input fixtures must never
// access the transmitter, but still need to compile that overload.
static int motion_test_ioctl(int, unsigned long, int) {
  errno = ENOTTY;
  return -1;
}
#define ioctl motion_test_ioctl
#define STANDALONE_TEST
#define main standalone_unused_main
#include "host.cpp"
#undef main
#undef ioctl
#include <cassert>
#include <iostream>

namespace {
struct Device {
  static constexpr unsigned word_bits = sizeof(unsigned long) * 8;
  std::string name;
  input_id id{BUS_USB, 0x054c, 0x0ce6, 0x0100};
  unsigned long properties = 0;
  bool properties_supported = true;
  unsigned property_queries = 0;
  bool keys_supported = true;
  unsigned key_queries = 0;
  std::array<unsigned long, (KEY_CNT + word_bits - 1) / word_bits> keys{};
  std::array<unsigned long, (KEY_CNT + word_bits - 1) / word_bits> held{};
  std::array<input_absinfo, ABS_CNT> axes{};
  void setKey(unsigned code, bool enabled = true) {
    const auto mask = 1UL << (code % word_bits);
    if (enabled) keys[code / word_bits] |= mask;
    else keys[code / word_bits] &= ~mask;
  }
};
using NodeKey = std::pair<dev_t, ino_t>;
std::map<NodeKey, Device> devices;

NodeKey nodeKey(int fd) {
  struct stat st{};
  assert(fstat(fd, &st) == 0);
  return {st.st_dev, st.st_ino};
}

Device &createNode(const fs::path &path, Device device) {
  const int fd = open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
  assert(fd >= 0);
  const auto key = nodeKey(fd);
  close(fd);
  devices[key] = std::move(device);
  return devices.at(key);
}

void emit(const fs::path &path,
          std::initializer_list<std::array<int, 3>> events) {
  std::ofstream out(path, std::ios::binary | std::ios::app);
  assert(out);
  for (const auto &values : events) {
    input_event event{};
    event.type = values[0];
    event.code = values[1];
    event.value = values[2];
    out.write(reinterpret_cast<const char *>(&event), sizeof(event));
  }
  out.flush();
  assert(out);
}

Device gamepad() {
  Device device;
  device.name = "Sony Interactive Entertainment DualSense Wireless Controller";
  for (const int axis : {ABS_X, ABS_Y, ABS_Z, ABS_RX, ABS_RY, ABS_RZ})
    device.axes[axis] = {128, 0, 255, 0, 0, 0};
  device.axes[ABS_HAT0X] = device.axes[ABS_HAT0Y] = {0, -1, 1, 0, 0, 0};
  device.axes[ABS_Z].value = device.axes[ABS_RZ].value = 0;
  for (const int key : {BTN_WEST, BTN_NORTH, BTN_EAST, BTN_SOUTH, BTN_TL,
                        BTN_TR, BTN_TL2, BTN_TR2, BTN_SELECT, BTN_START,
                        BTN_THUMBL, BTN_THUMBR, BTN_MODE})
    device.setKey(key);
  return device;
}

Device sensors() {
  Device device;
  device.name = gamepad().name + " Motion Sensors";
  device.properties = 1UL << INPUT_PROP_ACCELEROMETER;
  for (const int axis : {ABS_X, ABS_Y, ABS_Z})
    device.axes[axis] = {0, -32768, 32768, 16, 0, 8192};
  for (const int axis : {ABS_RX, ABS_RY, ABS_RZ})
    device.axes[axis] = {0, -2097152, 2097152, 16, 0, 1024};
  return device;
}
} // namespace

static int motion_test_ioctl(int fd, unsigned long request, void *argument) {
  const auto found = devices.find(nodeKey(fd));
  assert(found != devices.end()); // Never fall through to a physical device.
  auto &device = found->second;
  if (request == EVIOCGID) {
    *static_cast<input_id *>(argument) = device.id;
    return 0;
  }
  if (_IOC_TYPE(request) == 'E' && _IOC_NR(request) == _IOC_NR(EVIOCGNAME(1))) {
    std::snprintf(static_cast<char *>(argument), _IOC_SIZE(request), "%s",
                  device.name.c_str());
    return std::min(size_t(_IOC_SIZE(request)), device.name.size() + 1);
  }
  if (_IOC_TYPE(request) == 'E' && _IOC_NR(request) == _IOC_NR(EVIOCGPROP(1))) {
    ++device.property_queries;
    if (!device.properties_supported) {
      errno = ENOTTY;
      return -1;
    }
    std::memset(argument, 0, _IOC_SIZE(request));
    std::memcpy(argument, &device.properties,
                std::min(size_t(_IOC_SIZE(request)), sizeof(device.properties)));
    return std::min(size_t(_IOC_SIZE(request)), sizeof(device.properties));
  }
  if (_IOC_TYPE(request) == 'E' && _IOC_NR(request) == _IOC_NR(EVIOCGBIT(EV_KEY, 1))) {
    ++device.key_queries;
    if (!device.keys_supported) {
      errno = ENOTTY;
      return -1;
    }
    std::memset(argument, 0, _IOC_SIZE(request));
    std::memcpy(argument, device.keys.data(),
                std::min(size_t(_IOC_SIZE(request)), sizeof(device.keys)));
    return std::min(size_t(_IOC_SIZE(request)), sizeof(device.keys));
  }
  if (_IOC_TYPE(request) == 'E' && _IOC_NR(request) == _IOC_NR(EVIOCGKEY(1))) {
    std::memset(argument, 0, _IOC_SIZE(request));
    std::memcpy(argument, device.held.data(),
                std::min(size_t(_IOC_SIZE(request)), sizeof(device.held)));
    return std::min(size_t(_IOC_SIZE(request)), sizeof(device.held));
  }
  if (_IOC_TYPE(request) == 'E' && _IOC_NR(request) >= _IOC_NR(EVIOCGABS(0)) &&
      _IOC_NR(request) < _IOC_NR(EVIOCGABS(0)) + ABS_CNT) {
    const auto &axis = device.axes[_IOC_NR(request) - _IOC_NR(EVIOCGABS(0))];
    if (axis.maximum > axis.minimum) {
      *static_cast<input_absinfo *>(argument) = axis;
      return 0;
    }
  }
  errno = EINVAL;
  return -1;
}

struct HostTest {
  static void hotplug(const fs::path &root) {
    const auto dir = root / "input", node = dir / "event6";
    fs::create_directories(dir);
    fs::create_directories(root / "kit");
    Host h((root / "kit").string(), (root / "sd/games/NDS").string(), root / "sd");
    h.menu = false;
    h.watchInputs(dir);
    assert(h.input_watch >= 0 && h.pads.empty());
    auto discover = [&] {
      pollfd watch{h.input_watch, POLLIN, 0};
      assert(::poll(&watch, 1, 100) == 1 && (watch.revents & POLLIN));
      h.scanChangedInputs(dir);
    };
    createNode(node, gamepad());
    discover();
    assert(h.pads.size() == 1);
    emit(node, {{EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    h.inputs();
    assert(h.lastjoy == (1u << 5));
    // The removal and creation can both arrive before the next host poll.
    fs::remove(node);
    createNode(node, gamepad());
    discover();
    assert(h.pads.size() == 1);
    h.inputs();
    assert(h.lastjoy == 0);
    emit(node, {{EV_KEY, BTN_EAST, 1}, {EV_SYN, SYN_REPORT, 0}});
    h.inputs();
    assert(h.lastjoy == (1u << 4));
    fs::remove(node);
    discover();
    h.inputs();
    assert(h.pads.empty() && h.lastjoy == 0);
    std::cout << "PASS immediate hot-plug, reused event node and held input release\n";
  }
  static void recoverJumpAttack(const fs::path &root) {
    const auto input = root / "input", kit = root / "kit", sd = root / "sd";
    fs::create_directories(input);
    fs::create_directories(kit);
    const auto node = input / "event7";
    auto &device = createNode(node, gamepad());
    Host h(kit.string(), (sd / "games/NDS").string(), sd);
    h.scan(input);
    h.menu = false;
    for (const int direction : {1, -1}) {
      const unsigned forward = direction > 0 ? 1u : 2u;
      emit(node, {{EV_ABS, ABS_HAT0X, direction}, {EV_KEY, BTN_SOUTH, 1},
                  {EV_SYN, SYN_REPORT, 0}});
      poll(h);
      assert(h.lastjoy == (forward | (1u << 5)));
      device.axes[ABS_HAT0X].value = direction;
      device.held[BTN_WEST / Device::word_bits] |= 1ul << (BTN_WEST % Device::word_bits);
      // Jump released and attack pressed during the overflow. Stale button
      // and menu edges inside the discarded packet must not be replayed.
      emit(node, {{EV_SYN, SYN_DROPPED, 0}, {EV_KEY, BTN_MODE, 1},
                  {EV_ABS, ABS_HAT0X, 0}, {EV_SYN, SYN_REPORT, 0}});
      poll(h);
      assert(!h.menu && h.lastjoy == (forward | (1u << 7)));
      emit(node, {{EV_KEY, BTN_WEST, 0}, {EV_SYN, SYN_REPORT, 0}});
      poll(h);
      assert(h.lastjoy == forward);
      device.held.fill(0);
      device.axes[ABS_HAT0X].value = 0;
      emit(node, {{EV_SYN, SYN_DROPPED, 0}, {EV_SYN, SYN_REPORT, 0}});
      poll(h);
      assert(h.lastjoy == 0);
    }
  }
  static void xboxReport(const fs::path &root) {
    unsigned count = 0;
    for (unsigned product : {0x02e3, 0x0b00})
      for (int scenario = 0; scenario < 6; ++scenario) {
        const auto dir = root / std::to_string(count++), input = dir / "input";
        const auto kit = dir / "kit", sd = dir / "sd";
        fs::create_directories(input); fs::create_directories(kit);
        auto d = gamepad();
        d.name = "Microsoft Xbox Elite diagnostic fixture";
        d.id = {BUS_USB, 0x045e, uint16_t(product), 1};
        for (int axis : {ABS_X, ABS_Y, ABS_RX, ABS_RY})
          d.axes[axis] = {0, -32768, 32767, 16, 128, 0};
        for (int axis : {ABS_Z, ABS_RZ}) d.axes[axis] = {0, 0, 1023, 0, 0, 0};
        d.setKey(BTN_TL2, false); d.setKey(BTN_TR2, false);
        if (scenario == 1) d.axes[ABS_RX].value = 9000;
        if (scenario == 3) d.axes[ABS_Z].value = 600;
        if (scenario == 4) d.axes[ABS_RZ].value = 1023;
        const auto node = input / "event0"; createNode(node, d);
        const auto second = input / "event1";
        if (scenario == 2 || scenario == 5) {
          auto other = gamepad(); other.axes[ABS_X].value = 255;
          other.held[BTN_NORTH / Device::word_bits] |= 1ul << (BTN_NORTH % Device::word_bits);
          if (scenario == 5) other.id = d.id; // Same model, different evdev node.
          createNode(second, other);
        }
        Host host(kit.string(), (sd / "games/NDS").string(), sd);
        host.scan(input);
        if (scenario == 3 || scenario == 4) {
          emit(node, {{EV_ABS, ABS_Z, 0}, {EV_ABS, ABS_RZ, 0}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
        }
        host.menu = host.system_menu = true; host.cursor = 1; host.action(2);
        for (unsigned step = 0; step < Host::button_names.size(); ++step) {
          const int axis = step < 2 ? ABS_HAT0X : step < 4 ? ABS_HAT0Y : -1;
          const int value = step == 0 || step == 2 ? 1 : -1;
          unsigned expected;
          if (axis >= 0) {
            expected = 0x300 + 2 * axis + (value > 0);
            emit(node, {{EV_ABS, axis, value}, {EV_SYN, SYN_REPORT, 0}});
          } else if (step == 8 || step == 9) {
            const int trigger = step == 8 ? ABS_Z : ABS_RZ;
            expected = 0x301 + 2 * trigger;
            emit(node, {{EV_ABS, trigger, 1023}, {EV_SYN, SYN_REPORT, 0}});
          } else {
            expected = BTN_SOUTH;
            emit(node, {{EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
          }
          poll(host);
          assert(host.mapping_pending && host.mapping_step == int(step));
          assert(host.new_map[Host::button_slots[step]] == expected);
          if (axis >= 0)
            emit(node, {{EV_ABS, axis, 0}, {EV_SYN, SYN_REPORT, 0}});
          else if (step == 8 || step == 9)
            emit(node, {{EV_ABS, step == 8 ? ABS_Z : ABS_RZ, 512}, {EV_SYN, SYN_REPORT, 0}});
          else
            emit(node, {{EV_KEY, BTN_SOUTH, 0}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          if (step == 8 || step == 9) {
            assert(host.mapping_pending && host.mapping_step == int(step));
            emit(node, {{EV_ABS, step == 8 ? ABS_Z : ABS_RZ, 0}, {EV_SYN, SYN_REPORT, 0}});
            poll(host);
          }
          assert(host.mapping_step == (step + 1 == Host::button_names.size() ? -1 : int(step + 1)));
        }
        char filename[64];
        std::snprintf(filename, sizeof(filename), "NDS_input_045e_%04x_v3.map", product);
        assert(fs::file_size(kit / "inputs" / filename) == 128);
        std::array<uint32_t, 32> saved{};
        assert(Host::readmap(kit / "inputs" / filename, saved));
        assert(saved[0] == 0x321 && saved[1] == 0x320 && saved[8] == 0x305 && saved[9] == 0x30b);
      }
    std::cout << "PASS Xbox Elite/Series 2 mapping: " << count
              << " normal/drifting/second-pad/same-model-pad/held-startup-trigger cases; "
                 "all prompts, analog-only triggers, half-release rejection and saved mappings\n";
  }
  static void mappingIsolation(const fs::path &root) {
    const auto input = root / "input", kit = root / "kit", sd = root / "sd";
    fs::create_directories(input); fs::create_directories(kit);
    auto d = gamepad();
    d.axes[ABS_X].value = 255; // Held across wizard entry, never a fresh gesture.
    const auto chosen = input / "event0", other = input / "event1", keyboard = input / "event2";
    createNode(chosen, d); createNode(other, gamepad());
    Device keys;keys.name = "Keyboard";keys.id = {BUS_USB, 0x1234, 1, 1};
    createNode(keyboard, keys);
    Host h(kit.string(), (sd / "games/NDS").string(), sd);h.scan(input);
    h.menu = h.system_menu = true;h.cursor = 1;
    emit(keyboard, {{EV_KEY, KEY_ENTER, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 0);
    emit(chosen, {{EV_ABS, ABS_X, 250}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(!h.mapping_pending);
    h.draw();
    const auto prompt = h.osd_rows;
    emit(chosen, {{EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_pending && h.new_map[0] == BTN_SOUTH);
    h.draw();
    assert(h.osd_rows == prompt);
    // Held entry key and held unchosen stick cannot block this button release.
    emit(chosen, {{EV_KEY, BTN_SOUTH, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 1);
    emit(other, {{EV_KEY, BTN_EAST, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(!h.mapping_pending && h.mapping_step == 1);
    // A second identical controller is not the selected evdev node.
    fs::remove(other);h.scan(input);assert(h.mapping_step == 1);
    emit(chosen, {{EV_ABS, ABS_X, 255}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(!h.mapping_pending);
    emit(chosen, {{EV_ABS, ABS_X, 128}, {EV_SYN, SYN_REPORT, 0},
                  {EV_ABS, ABS_X, 255}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_pending && h.new_map[1] == 0x301);
    emit(chosen, {{EV_ABS, ABS_X, 170}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 1);
    emit(chosen, {{EV_ABS, ABS_X, 128}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 2);
    // Skip is a keyboard command even while Enter is held on the keyboard
    // used to open this page. A repeated Space must skip just one binding.
    emit(keyboard, {{EV_KEY, KEY_SPACE, 1}, {EV_KEY, KEY_SPACE, 2}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_pending && h.mapping_step == 2);
    // Releasing the gamepad does not finish a keyboard Skip that is still held.
    emit(chosen, {{EV_ABS, ABS_X, 128}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 2);
    emit(keyboard, {{EV_KEY, KEY_SPACE, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 3 && h.new_map[2] == 0);
    emit(keyboard, {{EV_KEY, KEY_ENTER, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == 3);
    emit(chosen, {{EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_pending);
    emit(keyboard, {{EV_KEY, KEY_ESC, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(h);assert(h.mapping_step == -1 && !fs::exists(kit / "inputs"));
    std::cout << "PASS mapping isolation: held keyboard entry/stick, fresh-axis rearm, "
                 "same-model input/disconnect, selected-axis full release, keyboard Skip and Cancel\n";
  }
  static void alternateMappingEvents(const fs::path &root) {
    unsigned cases = 0;
    for (unsigned bus : {BUS_USB, BUS_BLUETOOTH})
      for (bool signed_axis : {false, true})
        for (bool digital_alias : {false, true}) {
      const auto dir = root / std::to_string(cases++), kit = dir / "kit";
      const auto sd = dir / "sd", input = dir / "input";
      fs::create_directories(kit); fs::create_directories(input);
      auto device = gamepad(); device.id.bustype = bus;
      const int lo = signed_axis ? -32768 : 0, hi = signed_axis ? 32767 : 255;
      const int center = signed_axis ? 0 : 128;
      device.axes[ABS_X] = device.axes[ABS_Y] = {center, lo, hi, 0, 0, 0};
      device.axes[ABS_Z] = device.axes[ABS_RZ] = {lo, lo, hi, 0, 0, 0};
      device.setKey(BTN_TL2, digital_alias); device.setKey(BTN_TR2, digital_alias);
      const auto node = input / "event0", keyboard = input / "event1";
      createNode(node, device);
      Device keys; keys.name = "Keyboard"; keys.id = {BUS_USB, 0x1234, 1, 1};
      createNode(keyboard, keys);
      Host h(kit.string(), (sd / "games/NDS").string(), sd); h.scan(input);
      const auto mapfile = kit / "inputs/NDS_input_054c_0ce6_v3.map";
      const auto key = [&](const fs::path &path, int code) {
        emit(path, {{EV_KEY, code, 1}, {EV_SYN, SYN_REPORT, 0},
                    {EV_KEY, code, 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
      };
      const auto axis = [&](int code, int value) {
        emit(node, {{EV_ABS, code, value}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
      };
      const auto start = [&] { h.menu = h.system_menu = true; h.cursor = 1; h.action(2); };
      const auto choose = [&] {
        assert(h.mapping_alternate_prompt && h.cursor == 0);
        key(keyboard, KEY_DOWN); key(keyboard, KEY_ENTER);
        assert(h.mapping_step == 0 && h.mapping_alternate);
      };
      const std::array<unsigned, 16> primary = {0x321, 0x320, 0x323, 0x322,
          BTN_EAST, BTN_SOUTH, BTN_NORTH, BTN_WEST, BTN_TL, BTN_TR,
          BTN_SELECT, BTN_START, BTN_THUMBR, 0, 0, 0};
      start();
      for (unsigned step = 0; step < primary.size(); ++step) {
        if (step < 4) {
          const int code = step < 2 ? ABS_HAT0X : ABS_HAT0Y;
          axis(code, step % 2 ? -1 : 1); axis(code, 0);
        } else key(primary[step] ? node : keyboard, primary[step] ? primary[step] : KEY_SPACE);
      }
      std::array<uint32_t, 32> saved_primary{};
      assert(Host::readmap(mapfile, saved_primary));
      for (unsigned step = 0; step < primary.size(); ++step)
        assert(saved_primary[Host::button_slots[step]] == primary[step]);
      choose();
      for (unsigned step = 0; step < primary.size(); ++step) {
        assert(h.mapping_step == int(step));
        if (step < 4) {
          const int code = step < 2 ? ABS_X : ABS_Y;
          axis(code, step % 2 ? lo : hi);
          assert(h.mapping_pending && h.mapping_step == int(step));
          axis(code, center);
        } else if (step == 8 || step == 9) {
          const int code = step == 8 ? ABS_Z : ABS_RZ;
          const int alias = step == 8 ? BTN_TL2 : BTN_TR2;
          axis(code, hi);
          if (digital_alias) {
            emit(node, {{EV_KEY, alias, 1}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
            assert(h.mappingBinding() == unsigned(alias));
            emit(node, {{EV_KEY, alias, 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
            assert(h.mapping_step == int(step)); // Digital release alone is insufficient.
          }
          axis(code, center); assert(h.mapping_step == int(step));
          axis(code, lo);
        } else {
          // A keyboard skip must preserve the nonzero primary half, and
          // ignore autorepeat even while the menu-entry key remains held.
          emit(keyboard, {{EV_KEY, KEY_ENTER, 1}, {EV_KEY, KEY_SPACE, 1},
                          {EV_KEY, KEY_SPACE, 2}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
          assert(h.mapping_step == int(step) && h.mapping_pending);
          emit(keyboard, {{EV_KEY, KEY_SPACE, 0}, {EV_SYN, SYN_REPORT, 0},
                          {EV_KEY, KEY_ENTER, 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
        }
        assert(h.mapping_step == (step == 15 ? -1 : int(step + 1)));
      }
      assert(!h.mapping_alternate_prompt);
      std::array<uint32_t, 32> saved{}; assert(Host::readmap(mapfile, saved));
      for (unsigned step = 0; step < primary.size(); ++step) {
        const unsigned expected = step < 4 ? 0x300 + 2 * (step < 2 ? ABS_X : ABS_Y) + (step % 2 == 0) :
            step == 8 ? (digital_alias ? BTN_TL2 : 0x301 + 2 * ABS_Z) :
            step == 9 ? (digital_alias ? BTN_TR2 : 0x301 + 2 * ABS_RZ) : 0;
        assert(saved[Host::button_slots[step]] == (primary[step] | (expected << 16)));
      }
      // Actual gameplay input processing: D-pad + stick, shoulder + trigger.
      h.togglemenu();
      for (unsigned step : {0u, 1u, 2u, 3u, 8u, 9u}) {
        const unsigned bit = 1u << step;
        const int code = step < 4 ? (step < 2 ? ABS_X : ABS_Y) : (step == 8 ? ABS_Z : ABS_RZ);
        const int rest = step < 4 ? center : lo;
        const int press = step < 4 && step % 2 ? lo : hi;
        if (step < 4) axis(step < 2 ? ABS_HAT0X : ABS_HAT0Y, step % 2 ? -1 : 1);
        else { emit(node, {{EV_KEY, int(primary[step]), 1}, {EV_SYN, SYN_REPORT, 0}}); poll(h); }
        assert(h.lastjoy & bit);
        axis(code, press);
        if (step >= 8 && digital_alias) {
          emit(node, {{EV_KEY, step == 8 ? BTN_TL2 : BTN_TR2, 1}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
        }
        if (step < 4) axis(step < 2 ? ABS_HAT0X : ABS_HAT0Y, 0);
        else { emit(node, {{EV_KEY, int(primary[step]), 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h); }
        assert(h.lastjoy & bit);
        axis(code, rest);
        if (step >= 8 && digital_alias) {
          emit(node, {{EV_KEY, step == 8 ? BTN_TL2 : BTN_TR2, 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
        }
        assert(!(h.lastjoy & bit));
      }
      { Host reloaded(kit.string(), (sd / "games/NDS").string(), sd);
        reloaded.scan(input);
        // Directory order can put the keyboard before the selected controller.
        const auto selected = std::find_if(reloaded.pads.begin(), reloaded.pads.end(),
            [&](const Pad &pad) { return pad.path == node.string(); });
        assert(selected != reloaded.pads.end() && selected->id == "054c_0ce6");
        assert(selected->map == saved); }

      // Interrupted alternate sessions keep the committed primary map.
      start(); key(node, BTN_TL);
      for (unsigned i = 1; i < primary.size(); ++i) key(keyboard, KEY_SPACE);
      assert(h.mapping_alternate_prompt); choose(); axis(ABS_X, hi); axis(ABS_X, center);
      std::array<uint32_t, 32> before_drop{}; assert(Host::readmap(mapfile, before_drop));
      emit(node, {{EV_SYN, SYN_DROPPED, 0}, {EV_SYN, SYN_REPORT, 0}}); poll(h);
      assert(h.mapping_step == -1 && !h.mapping_alternate_prompt);
      std::array<uint32_t, 32> after_drop{};
      assert(Host::readmap(mapfile, after_drop) && after_drop == before_drop);
      start(); key(node, BTN_TL);
      for (unsigned i = 1; i < primary.size(); ++i) key(keyboard, KEY_SPACE);
      assert(h.mapping_alternate_prompt);
      fs::remove(node); h.scan(input);
      assert(!h.mapping_alternate_prompt && h.mapping_step == -1);
      assert(Host::readmap(mapfile, after_drop) && after_drop == before_drop);
    }
    std::cout << "PASS alternate evdev mapping: " << cases
              << " USB/Bluetooth signed/unsigned analog-only/digital-trigger cases, "
                 "both passes, OR-held controls, reload, repeat, skip, input loss and disconnect\n";
  }
  static void mappingCycles(const fs::path &root) {
    struct Range { int lo, hi, rest, pull, halfway; unsigned axis; };
    const std::array<Range, 5> ranges{{
        {0, 255, 0, 255, 128, ABS_Z},
        {-32768, 32767, -32768, 32767, 0, ABS_RZ},
        {0, 1023, 0, 1023, 512, ABS_BRAKE},
        {0, 255, 255, 0, 128, ABS_GAS},
        {-32768, 32767, 0, 32767, 16000, ABS_Z}}};
    unsigned cases = 0;
    for (unsigned bus : {BUS_USB, BUS_BLUETOOTH})
      for (bool advertised_button : {false, true})
       for (const auto &range : ranges) {
        const auto dir = root / std::to_string(cases++);
        const auto kit = dir / "kit", sd = dir / "sd", input = dir / "input";
        fs::create_directories(kit); fs::create_directories(input);
        auto device = gamepad();
        device.id = {uint16_t(bus), 0x2dc8, 0x6001, 1};
        device.name = "Generic analog-only gamepad fixture";
        device.setKey(BTN_TL2, advertised_button);
        device.setKey(BTN_TR2, advertised_button);
        device.axes[range.axis] = {range.rest, range.lo, range.hi, 0, 0, 0};
        const auto node = input / "event0";
        createNode(node, device);
        Host host(kit.string(), (sd / "games/NDS").string(), sd);
        host.scan(input); host.menu = true; host.system_menu = true;
        host.cursor = 1; host.action(2); // Enter through the actual menu.
        const auto mapfile = kit / "inputs/NDS_input_2dc8_6001_v3.map";
        emit(node, {{EV_ABS, int(range.axis), range.rest}, {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(host.mapping_step == 0 && host.new_map[0] == 0 &&
               "resting trigger must not choose a mapping");
        const unsigned expected = 0x300 + 2 * range.axis + (range.pull > range.rest);
        for (unsigned step = 0; step < Host::button_names.size(); ++step) {
          emit(node, {{EV_ABS, int(range.axis), range.pull}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == int(step) &&
                 "prompt must wait for the release, including the final prompt");
          assert(host.new_map[Host::button_slots[step]] == expected);
          assert(!fs::exists(mapfile));
          // Extra digital aliases and partial trigger release cannot select
          // the next prompt. Repeat notifications also remain harmless.
          emit(node, {{EV_KEY, BTN_TRIGGER_HAPPY1, 1},
                      {EV_KEY, BTN_TRIGGER_HAPPY1, 2},
                      {EV_ABS, int(range.axis), range.halfway},
                      {EV_SYN, SYN_REPORT, 0}});
          poll(host); assert(host.mapping_step == int(step));
          emit(node, {{EV_ABS, int(range.axis), range.rest}, {EV_SYN, SYN_REPORT, 0}});
          poll(host); assert(host.mapping_step == int(step)); // alias held
          emit(node, {{EV_KEY, BTN_TRIGGER_HAPPY1, 0}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == (step + 1 == Host::button_names.size() ? -1 : int(step + 1)));
          emit(node, {{EV_ABS, int(range.axis), range.rest}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
        }
        std::array<uint32_t, 32> saved{};
        assert(Host::readmap(mapfile, saved));
        for (unsigned slot : Host::button_slots) assert(saved[slot] == expected);
        assert(saved[Host::RESERVED_LID_SLOT] == 0 && fs::file_size(mapfile) == 128);
      }
    // Digital controls, duplicate button aliases, Skip and a held key used
    // to enter the wizard all obey the same full-release rule.
    const auto dir = root / "buttons", input = dir / "input", kit = dir / "kit";
    fs::create_directories(input); fs::create_directories(kit);
    auto device = gamepad();
    device.held[BTN_SOUTH / Device::word_bits] |= 1ul << (BTN_SOUTH % Device::word_bits);
    const auto node = input / "event0";
    auto &connected = createNode(node, device);
    Host host(kit.string(), (dir / "sd/games/NDS").string(), dir / "sd");
    host.scan(input);host.menu = host.system_menu = true;host.cursor = 1;host.action(2);
    emit(node, {{EV_KEY, BTN_SOUTH, 1}, {EV_KEY, BTN_TRIGGER_HAPPY1, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0 && !host.new_map[0]);
    connected.held.fill(0); // The kernel snapshot must reflect the physical release.
    emit(node, {{EV_KEY, BTN_SOUTH, 0}, {EV_KEY, BTN_TRIGGER_HAPPY1, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0);
    emit(node, {{EV_KEY, BTN_SOUTH, 1}, {EV_KEY, BTN_TRIGGER_HAPPY1, 1}, {EV_KEY, BTN_SOUTH, 2}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0 && host.new_map[0] == BTN_SOUTH);
    emit(node, {{EV_KEY, BTN_SOUTH, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0);
    emit(node, {{EV_KEY, BTN_TRIGGER_HAPPY1, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 1);
    emit(node, {{EV_KEY, KEY_SPACE, 1}, {EV_KEY, KEY_SPACE, 2}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 1);
    emit(node, {{EV_KEY, KEY_SPACE, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 2 && !host.new_map[1]);
    emit(node, {{EV_KEY, BTN_EAST, 1}, {EV_SYN, SYN_REPORT, 0}, {EV_KEY, KEY_ESC, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == -1 && !fs::exists(kit / "inputs"));
    emit(node, {{EV_KEY, BTN_EAST, 0}, {EV_KEY, KEY_ESC, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    host.system_menu = true;host.cursor = 1;host.action(2);
    // Full axis deflection can precede its digital alias in another packet.
    emit(node, {{EV_ABS, ABS_Z, 255}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0 && host.new_map[0] == 0x301 + ABS_Z * 2);
    emit(node, {{EV_KEY, BTN_TL2, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0 && host.new_map[0] == BTN_TL2);
    emit(node, {{EV_KEY, BTN_TL2, 0}, {EV_ABS, ABS_Z, 64}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0);
    emit(node, {{EV_ABS, ABS_Z, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 1);
    // A direct hat-direction reversal is still one gesture until centered.
    emit(node, {{EV_ABS, ABS_HAT0X, 1}, {EV_SYN, SYN_REPORT, 0},
                {EV_ABS, ABS_HAT0X, -1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 1 && host.new_map[1] == 0x321);
    emit(node, {{EV_ABS, ABS_HAT0X, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 2);
    emit(node, {{EV_KEY, BTN_NORTH, 1}, {EV_SYN, SYN_REPORT, 0},
                {EV_SYN, SYN_DROPPED, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == -1 && !fs::exists(kit / "inputs"));
    host.system_menu = true;host.cursor = 1;host.action(2);
    emit(node, {{EV_KEY, BTN_NORTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);assert(host.mapping_step == 0);
    fs::remove(node);host.scan(input);
    assert(host.mapping_step == -1 && !fs::exists(kit / "inputs"));
    // Entering the wizard with a stick/hat held must not leave a synthesized
    // direction or pre-wizard joy state stuck after saving and closing OSD.
    const auto held_dir = root / "held-axis", held_input = held_dir / "input";
    fs::create_directories(held_input);fs::create_directories(held_dir / "kit");
    const auto held_node = held_input / "event0";createNode(held_node, gamepad());
    Host held((held_dir / "kit").string(), (held_dir / "sd/games/NDS").string(), held_dir / "sd");
    held.scan(held_input);
    emit(held_node, {{EV_ABS, ABS_HAT0X, -1}, {EV_SYN, SYN_REPORT, 0}});
    poll(held);assert(held.pads[0].pressed[0x320]);
    held.system_menu = true;held.cursor = 1;held.action(2);
    emit(held_node, {{EV_ABS, ABS_HAT0X, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(held);assert(held.mapping_step == 0 && !held.pads[0].pressed[0x320]);
    emit(held_node, {{EV_ABS, ABS_HAT0X, -1}, {EV_SYN, SYN_REPORT, 0},
                     {EV_ABS, ABS_HAT0X, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(held);assert(held.mapping_step == 1);
    for (unsigned i = 1; i < Host::button_names.size(); ++i) {
      emit(held_node, {{EV_KEY, KEY_SPACE, 1}, {EV_SYN, SYN_REPORT, 0},
                       {EV_KEY, KEY_SPACE, 0}, {EV_SYN, SYN_REPORT, 0}});
      poll(held);
    }
    assert(held.mapping_step == -1 && !held.pads[0].joy);
    held.togglemenu();poll(held);assert(!held.lastjoy);
    std::cout << "PASS generic mapping cycles: " << cases
              << " USB/Bluetooth analog-only ranges, endpoint/centered/inverted triggers,"
                 " aliases, full-release gate, final save, held entry, repeat, skip and cancel\n";
  }
  static void touchDeadzone(const fs::path &root) {
    // Exercise the real evdev discovery/normalization/SPI path. Each limit is
    // specified in controller units, independent of the implementation math.
    struct AxisCase { int minimum, maximum, center, low, high, outside_low, outside_high; };
    const std::array<AxisCase, 3> ranges{{
        {0, 255, 128, 124, 131, 123, 132},
        {-32768, 32767, 0, -983, 982, -984, 983},
        {0, 20000, 10000, 9700, 10300, 9699, 10301}}};
    unsigned count = 0;
    for (unsigned bus : {BUS_USB, BUS_BLUETOOTH})
      for (const auto &range : ranges) {
        const auto directory = root / std::to_string(count++);
        const auto kit = directory / "kit", sd = directory / "sd";
        const auto input = directory / "input", stick = input / "event0";
        fs::create_directories(kit);
        fs::create_directories(input);
        auto device = gamepad();
        device.id.bustype = bus;
        for (int axis : {ABS_RX, ABS_RY})
          device.axes[axis] = {range.center, range.minimum, range.maximum, 0, 0, 0};
        createNode(stick, device);
        Host host(kit.string(), (sd / "games/NDS").string(), sd);
        host.scan(input);
        host.menu = false;
        host.spi.history.clear();
        for (int x : {range.low, range.high, range.center})
          for (int y : {range.low, range.high, range.center}) {
            emit(stick, {{EV_ABS, ABS_RX, x}, {EV_ABS, ABS_RY, y},
                         {EV_SYN, SYN_REPORT, 0}});
            poll(host);
          }
        assert(commands(host, 0x3d) == 0 && host.pads[0].analog == 0);
        assert(host.lastjoy == 0);
        for (int axis : {ABS_RX, ABS_RY})
          for (int outside : {range.outside_low, range.outside_high}) {
            host.spi.history.clear();
            emit(stick, {{EV_ABS, axis, outside}, {EV_SYN, SYN_REPORT, 0}});
            poll(host);
            assert(commands(host, 0x3d) == 1 && lastAnalog(host) != 0);
            emit(stick, {{EV_ABS, axis, range.center}, {EV_SYN, SYN_REPORT, 0}});
            poll(host);
            assert(commands(host, 0x3d) == 2 && lastAnalog(host) == 0);
            host.spi.history.clear();
            for (int noise : {range.low, range.high, range.center}) {
              emit(stick, {{EV_ABS, axis, noise}, {EV_SYN, SYN_REPORT, 0}});
              poll(host);
            }
            assert(commands(host, 0x3d) == 0); // Idle noise cannot re-show the pointer.
          }
        emit(stick, {{EV_ABS, ABS_RX, range.maximum}, {EV_ABS, ABS_RY, range.minimum},
                     {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(lastAnalog(host) == 0x807f); // Preserve full-screen reach.
        host.togglemenu();
        host.spi.history.clear();
        emit(stick, {{EV_ABS, ABS_RX, range.low}, {EV_ABS, ABS_RY, range.high},
                     {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(commands(host, 0x3d) == 0);
        host.togglemenu();
        assert(lastAnalog(host) == 0); // Menu exit restores the filtered value.
        // A deliberate touch press still works at the neutral screen center.
        emit(stick, {{EV_KEY, BTN_THUMBR, 1}, {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(host.lastjoy == (1u << 12));
      }
    std::cout << "PASS right-stick 3% dead zone: USB/Bluetooth, 8/16-bit and "
                 "offset ranges, both center values, jitter, threshold edges, "
                 "full reach, menu restoration and center touch\n";
  }
  static void poll(Host &host) {
    errno = 0; // Regular fixture files end at EOF rather than EAGAIN.
    host.inputs();
  }
  static size_t commands(const Host &host, uint16_t command) {
    return std::count_if(host.spi.history.begin(), host.spi.history.end(),
                         [&](const auto &entry) { return entry.command == command; });
  }
  static uint16_t lastAnalog(const Host &host) {
    for (auto it = host.spi.history.rbegin(); it != host.spi.history.rend(); ++it)
      if (it->command == 0x3d) {
        assert(it->words.size() == 2 && it->words[0] == 0);
        return it->words[1];
      }
    assert(false && "expected a real analog SPI transfer");
    return 0;
  }
  static void triggerMappings(const fs::path &root) {
    unsigned cases = 0;
    for (const int bus : {BUS_USB, BUS_BLUETOOTH})
      for (const bool abs_first : {false, true})
        for (const bool right : {false, true}) {
          const auto dir = root / std::to_string(cases++);
          const auto kit = dir / "kit", sd = dir / "sd", input = dir / "input";
          fs::create_directories(kit);
          fs::create_directories(input);
          auto device = gamepad();
          device.id.bustype = bus;
          auto &fixture = createNode(input / "event0", device);
          const auto node = input / "event0";
          Host host(kit.string(), (sd / "games/NDS").string(), sd);
          host.scan(input);
          assert(host.pads.size() == 1);
          host.mapping_step = 0;
          const int axis = right ? ABS_RZ : ABS_Z;
          const int button = right ? BTN_TR2 : BTN_TL2;
          // A trigger rests at its minimum, not its center. That idle sample
          // must not map the axis's synthetic negative direction.
          emit(node, {{EV_ABS, axis, 0}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == 0 &&
                 "idle/released digital trigger must not map its analog axis");
          for (int pull = 0; pull < 2; ++pull) {
            if (abs_first)
              emit(node, {{EV_ABS, axis, 24}, {EV_ABS, axis, 96},
                          {EV_KEY, button, 1}, {EV_ABS, axis, 240},
                          {EV_SYN, SYN_REPORT, 0}});
            else
              emit(node, {{EV_KEY, button, 1}, {EV_ABS, axis, 24},
                          {EV_ABS, axis, 96}, {EV_ABS, axis, 240},
                          {EV_SYN, SYN_REPORT, 0}});
            poll(host);
            assert(host.mapping_step == pull &&
                   "one physical trigger pull waits for full release");
            assert(host.new_map[pull] == unsigned(button));
            // Digital hold/repeat plus analog jitter around both synthesized
            // direction thresholds must never spill into the following prompt.
            for (const int value : {255, 250, 192, 188, 194, 190, 96, 62, 65, 63, 240}) {
              emit(node, {{EV_ABS, axis, value}, {EV_KEY, button, 1},
                          {EV_KEY, button, 2}, {EV_SYN, SYN_REPORT, 0}});
              poll(host);
              assert(host.mapping_step == pull &&
                     "held trigger and analog jitter must not advance prompts");
            }
            if (abs_first)
              emit(node, {{EV_ABS, axis, 40}, {EV_ABS, axis, 0},
                          {EV_KEY, button, 0}, {EV_SYN, SYN_REPORT, 0}});
            else
              emit(node, {{EV_KEY, button, 0}, {EV_ABS, axis, 40},
                          {EV_ABS, axis, 0}, {EV_SYN, SYN_REPORT, 0}});
            poll(host);
            assert(host.mapping_step == pull + 1 &&
                   "trigger release must not advance the following prompt");
            for (const int value : {1, 2, 0}) {
              emit(node, {{EV_ABS, axis, value}, {EV_KEY, button, 0},
                          {EV_SYN, SYN_REPORT, 0}});
              poll(host);
              assert(host.mapping_step == pull + 1);
            }
          }
          assert(fixture.key_queries == 0);
          // A regular stick remains available in the same mapping wizard.
          emit(node, {{EV_ABS, ABS_X, 255}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == 2 && host.new_map[2] == 0x301);
          emit(node, {{EV_ABS, ABS_X, 128}, {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == 3 && host.new_map[2] == 0x301);

          // Existing axis-based gameplay mappings must still receive both
          // trigger directions outside the wizard; buttons retain their edges.
          host.mapping_step = -1;
          host.menu = false;
          auto &pad = host.pads[0];
          pad.pressed.fill(false);
          pad.map.fill(0);
          pad.map[4] = 0x301 + axis * 2;
          pad.map[5] = 0x300 + axis * 2;
          pad.map[8] = button;
          emit(node, {{EV_ABS, axis, 255}, {EV_KEY, button, 1},
                      {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.lastjoy == ((1u << 4) | (1u << 8)));
          emit(node, {{EV_KEY, button, 0}, {EV_ABS, axis, 0},
                      {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.lastjoy == (1u << 5));
        }

    // Axis-only triggers work without button capabilities. Reported trigger
    // buttons can still replace their corresponding analog binding.
    for (const bool right : {false, true})
      for (const bool query_supported : {false, true}) {
        const auto dir = root / std::to_string(cases++);
        const auto kit = dir / "kit", sd = dir / "sd", input = dir / "input";
        fs::create_directories(kit);
        fs::create_directories(input);
        auto device = gamepad();
        device.id = {BUS_USB, 0x1234, 0x0200, 1};
        device.keys_supported = query_supported;
        const int axis = right ? ABS_RZ : ABS_Z;
        const int button = right ? BTN_TR2 : BTN_TL2;
        device.setKey(button, false); // Opposite trigger button stays present.
        auto &fixture = createNode(input / "event0", device);
        Host host(kit.string(), (sd / "games/NDS").string(), sd);
        host.scan(input);
        host.mapping_step = 0;
        emit(input / "event0", {{EV_ABS, axis, 255}, {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(host.mapping_step == 0 && host.new_map[0] == unsigned(0x301 + axis * 2));
        emit(input / "event0", {{EV_ABS, axis, 0}, {EV_SYN, SYN_REPORT, 0}});
        poll(host);
        assert(host.mapping_step == 1 && host.new_map[0] == unsigned(0x301 + axis * 2));
        assert(fixture.key_queries == 0);
        if (query_supported) {
          const int other_axis = right ? ABS_Z : ABS_RZ;
          const int other_button = right ? BTN_TL2 : BTN_TR2;
          emit(input / "event0", {{EV_ABS, other_axis, 0},
                                 {EV_KEY, other_button, 1},
                                 {EV_ABS, other_axis, 255},
                                 {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == 1 && host.new_map[1] == unsigned(other_button));
          emit(input / "event0", {{EV_KEY, other_button, 0}, {EV_ABS, other_axis, 0},
                                 {EV_SYN, SYN_REPORT, 0}});
          poll(host);
          assert(host.mapping_step == 2 && host.new_map[1] == unsigned(other_button));
        }
      }
    std::cout << "PASS trigger mapping: " << cases
              << " USB/Bluetooth, event-order, L2/R2 and capability cases; "
                 "one prompt per pull, no hold/jitter/release advances, "
                 "stick mapping and legacy gameplay preserved\n";
  }
  static void run(const fs::path &root) {
    const auto kit = root / "kit", sd = root / "sd", input = root / "input";
    fs::create_directories(kit);
    fs::create_directories(sd / "config/inputs");
    fs::create_directories(input);
    const auto stick = input / "event0", sensor = input / "event1";
    const auto keyboard = input / "event2", mouse = input / "event3";
    auto &pad_device = createNode(stick, gamepad());
    auto &sensor_device = createNode(sensor, sensors());
    Device keys;
    keys.name = "Fixture keyboard";
    keys.id = {BUS_USB, 0x1234, 0x0001, 1};
    createNode(keyboard, keys);
    Device pointer;
    pointer.name = "Fixture relative mouse";
    pointer.id = {BUS_USB, 0x1234, 0x0002, 1};
    createNode(mouse, pointer);

    Host host(kit.string(), (sd / "games/NDS").string(), sd);
    host.scan(input);
    host.menu = false;
    host.spi.history.clear();
    emit(stick, {{EV_ABS, ABS_RX, 224}, {EV_ABS, ABS_RY, 64},
                 {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(lastAnalog(host) == 0xc060);
    const auto before_sensor = host.spi.history.size();
    // Noise while resting and large physical motion must not write a competing
    // near-center/full-scale stylus position or synthesize D-pad presses.
    emit(sensor, {{EV_ABS, ABS_RX, 0}, {EV_ABS, ABS_RY, -200},
                  {EV_SYN, SYN_REPORT, 0}, {EV_ABS, ABS_RX, 1700000},
                  {EV_ABS, ABS_RY, -1700000}, {EV_ABS, ABS_X, 32768},
                  {EV_ABS, ABS_Y, -32768}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.spi.history.size() == before_sensor &&
           "motion sensor events must never reach SPI or DS buttons");
    assert(lastAnalog(host) == 0xc060 && host.lastjoy == 0);
    assert(host.pads.size() == 3);
    assert(pad_device.property_queries == 1 && sensor_device.property_queries == 1);

    // Ignored sensors must never enter the key-mapping wizard or reset another
    // node's touch/mouse state after a dropped sensor packet.
    host.menu = true;
    host.mapping_step = 0;
    host.mapping_pad.clear();
    emit(sensor, {{EV_ABS, ABS_X, -32768}, {EV_SYN, SYN_REPORT, 0},
                  {EV_SYN, SYN_DROPPED, 0}, {EV_SYN, SYN_REPORT, 0}});
    const auto before_dropped = host.spi.history.size();
    poll(host);
    assert(host.mapping_step == 0 && host.mapping_pad.empty());
    assert(host.spi.history.size() == before_dropped);
    host.mapping_step = -1;
    emit(stick, {{EV_ABS, ABS_RX, 160}, {EV_ABS, ABS_RY, 208},
                 {EV_SYN, SYN_REPORT, 0}});
    host.spi.history.clear();
    poll(host);
    assert(commands(host, 0x3d) == 0);
    host.togglemenu();
    assert(!host.menu && lastAnalog(host) == 0x5020);

    // Rescanning an ignored node is harmless and never duplicates active pads.
    host.spi.history.clear();
    host.scan(input);
    poll(host);
    assert(host.pads.size() == 3 && sensor_device.property_queries == 2);
    assert(host.spi.history.empty());
    fs::remove(sensor);
    host.scan(input);
    assert(host.spi.history.empty());
    auto bluetooth_sensor = sensors();
    bluetooth_sensor.id.bustype = BUS_BLUETOOTH;
    auto &reconnected_sensor = createNode(input / "event4", bluetooth_sensor);
    host.scan(input);
    emit(input / "event4", {{EV_ABS, ABS_RX, 0}, {EV_SYN, SYN_DROPPED, 0},
                           {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.pads.size() == 3 && host.spi.history.empty());
    assert(reconnected_sensor.property_queries == 1);

    // The legitimate same-VID/PID pad can reconnect via Bluetooth normally.
    fs::remove(stick);
    host.scan(input);
    assert(host.pads.size() == 2);
    auto bluetooth_pad = gamepad();
    bluetooth_pad.id.bustype = BUS_BLUETOOTH;
    createNode(input / "event5", bluetooth_pad);
    host.scan(input);
    emit(input / "event5", {{EV_ABS, ABS_RX, 255}, {EV_ABS, ABS_RY, 0},
                           {EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.pads.size() == 3 && lastAnalog(host) == 0x807f);
    assert(host.lastjoy == (1u << 5));
    emit(input / "event5", {{EV_KEY, BTN_SOUTH, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.lastjoy == 0);

    emit(keyboard, {{EV_KEY, KEY_X, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.lastjoy == (1u << 4));
    emit(keyboard, {{EV_KEY, KEY_X, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.lastjoy == 0);

    // A slow poll can drain a whole tap. Keep the other pad held and
    // publish each complete report, never the intermediate key levels.
    emit(input / "event5", {{EV_KEY, BTN_SOUTH, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    host.spi.history.clear();
    emit(keyboard, {{EV_KEY, KEY_X, 1}, {EV_KEY, KEY_UP, 1}, {EV_SYN, SYN_REPORT, 0},
                    {EV_KEY, KEY_X, 0}, {EV_KEY, KEY_UP, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(commands(host, 2) == 2);
    assert(host.spi.history.front().words.at(0) == (32 | 16 | 8));
    assert(host.lastjoy == 32);
    emit(input / "event5", {{EV_KEY, BTN_SOUTH, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.lastjoy == 0);
    host.spi.history.clear();
    emit(mouse, {{EV_REL, REL_X, 12}, {EV_REL, REL_Y, -7},
                 {EV_KEY, BTN_LEFT, 1}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(commands(host, 4) == 1);
    assert(host.spi.history.back().words == std::vector<uint16_t>({9, 12, 7}));
    emit(mouse, {{EV_KEY, BTN_LEFT, 0}, {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.spi.history.back().words == std::vector<uint16_t>({8, 0, 0}));

    // An unsupported property ioctl preserves legacy devices. Avoid imposing
    // a vendor blacklist or requiring successful property reads for all pads.
    auto legacy = gamepad();
    legacy.name = "Legacy gamepad without property ioctl";
    legacy.id = {BUS_USB, 0x1234, 0x0003, 1};
    legacy.properties_supported = false;
    auto &legacy_device = createNode(input / "event6", legacy);
    host.scan(input);
    emit(input / "event6", {{EV_ABS, ABS_RX, 192}, {EV_ABS, ABS_RY, 96},
                           {EV_SYN, SYN_REPORT, 0}});
    poll(host);
    assert(host.pads.size() == 4 && legacy_device.property_queries == 1);
    assert(lastAnalog(host) == 0xe040);
    std::cout << "PASS actual evdev discovery: DualSense gyro exclusion, resting "
                 "noise/large motion, mapping/drop isolation, menu restore, "
                 "USB/Bluetooth rescan/reconnect, buttons, keyboard, mouse, "
                 "property-ioctl fallback\n";
  }
};

int main() {
  char directory[] = "/tmp/nds-motion-input-XXXXXX";
  assert(mkdtemp(directory));
  HostTest::hotplug(fs::path(directory) / "hotplug");
  HostTest::recoverJumpAttack(fs::path(directory) / "jump-attack");
  HostTest::xboxReport(fs::path(directory) / "xbox-report");
  HostTest::mappingIsolation(fs::path(directory) / "mapping-isolation");
  HostTest::alternateMappingEvents(fs::path(directory) / "alternate-mapping");
  HostTest::mappingCycles(fs::path(directory) / "mapping-cycles");
  HostTest::run(directory);
  HostTest::triggerMappings(fs::path(directory) / "triggers");
  HostTest::touchDeadzone(fs::path(directory) / "deadzone");
  fs::remove_all(directory);
}
