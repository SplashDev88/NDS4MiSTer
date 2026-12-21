// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include "core_menu.h"
#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <sstream>
#include <string>
#include <vector>
inline unsigned optionValue(uint16_t status, const CoreOption &o) {
  auto value = (status >> o.shift) & ((1u << o.width) - 1);
  return value < o.count ? value : 0;
}
inline uint16_t changeOption(uint16_t status, const CoreOption &o,
                             int direction) {
  unsigned value = (optionValue(status, o) + o.count + direction) % o.count;
  return (status & ~(((1u << o.width) - 1) << o.shift)) | (value << o.shift);
}
// The legacy bit records whether the standalone counter is enabled.
// Detailed is a host setting and must never overlap the layout bits.
inline constexpr uint16_t FPS_ENABLED = 1u << 4;
inline constexpr CoreOption FPS_OPTION{0, 2, 3, "FPS Counter", {"Off", "Simple", "Detailed"}};
// Bit10 is retained on the wire for older cores/configs; both engines are mandatory.
inline constexpr uint16_t REQUIRED_STATUS = 1u << 10;
inline constexpr uint16_t CRT_TIMING = 1u << 13;
inline constexpr uint16_t INDEPENDENT_OUTPUTS = 1u << 14;
inline constexpr uint16_t ANALOG_TOUCH = 1u << 15;
// Match supervisor.initialize_settings(): Top/bottom, native analog Main,
// independent outputs and both engines; rotation and the FPS counter are off.
inline constexpr uint16_t DEFAULT_STATUS = REQUIRED_STATUS | INDEPENDENT_OUTPUTS | (1u << 5);
inline uint16_t independentDisplayStatus(uint16_t value) {
  if (!(value & INDEPENDENT_OUTPUTS)) {
    // Import the physical panel previously shown by a single-screen layout.
    // For a combined layout, keep its first panel on analog. Do not change
    // digital layout, order, rotation, gap, FPS or the other status words.
    const bool touch = (((value >> 5) & 3) == 3) ^ bool(value & (1u << 7));
    value = (value & ~ANALOG_TOUCH) | (touch ? ANALOG_TOUCH : 0);
  }
  return value | INDEPENDENT_OUTPUTS;
}
inline uint16_t normalizeDisplayStatus(uint16_t value) {
  // A 240p TV shows one physical DS panel. Existing screen order still
  // applies; changing the layout switches the first/second panel.
  if ((value & CRT_TIMING) && !(value & INDEPENDENT_OUTPUTS) && !(value & (1u << 6)))
    value = (value & ~(3u << 5)) | (2u << 5);
  return value;
}
inline uint16_t cleanStatus(uint16_t value) {
  value &= CORE_OPTION_MASK;
  for (const auto &o : CORE_OPTIONS)
    if (((value >> o.shift) & ((1u << o.width) - 1)) >= o.count)
      value &= ~(((1u << o.width) - 1) << o.shift);
  return normalizeDisplayStatus(value | REQUIRED_STATUS);
}
inline std::string optionLabel(uint16_t status, const CoreOption &o) {
  std::string label = " " + std::string(o.label);
  std::string value = o.values[optionValue(status, o)];
  // Main's generic option row: a colon after the label, value ending at
  // column 28, shortening the label only when needed to fit the value.
  label.resize(std::min(label.size(), 27 - value.size()));
  label += ':';
  return label + std::string(28 - value.size() - label.size(), ' ') + value;
}
inline std::string touchpadSensitivityLabel(unsigned percent) {
  const std::string label = " Touchpad Sensitivity:";
  const std::string value = std::to_string(percent) + "%";
  return label + std::string(28 - label.size() - value.size(), ' ') + value;
}
inline bool mappedButton(uint32_t mapping, unsigned code) {
  return code != 0 && (code == (mapping & 65535u) || code == (mapping >> 16));
}
inline std::string trim(std::string s) {
  auto begin = s.find_first_not_of(" \t\r\n");
  if (begin == std::string::npos)
    return "";
  return s.substr(begin, s.find_last_not_of(" \t\r\n") - begin + 1);
}
inline int osdRotation(const std::string &contents) {
  std::istringstream input(contents);
  std::string line;
  bool global = true, nds = false;
  int result = 0;
  while (std::getline(input, line)) {
    line = trim(line.substr(0, line.find(';')));
    if (line.empty() || line[0] == '#')
      continue;
    if (line.front() == '[' && line.back() == ']') {
      auto section = line.substr(1, line.size() - 2);
      std::transform(section.begin(), section.end(), section.begin(),
                     ::tolower);
      global = section == "mister";
      nds = section == "nds";
    } else if (global || nds) {
      auto equal = line.find('=');
      if (equal != std::string::npos &&
          trim(line.substr(0, equal)) == "osd_rotate") {
        auto value = trim(line.substr(equal + 1));
        if (value == "1" || value == "2")
          result = value[0] - '0';
        else
          result = 0;
      }
    }
  }
  return result;
}
