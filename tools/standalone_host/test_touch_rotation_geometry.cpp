// SPDX-License-Identifier: GPL-3.0-only
#include "touch_rotation.h"
#include <array>
#include <cassert>
#include <iostream>

// Forward display geometry for a native 256x192 DS touchscreen. This oracle
// maps positions in the displayed image, independently of the input transform.
static std::pair<int, int> displayPoint(int x, int y, TouchRotation rotation) {
  switch (rotation) {
  case TouchRotation::Clockwise: return {191 - y, x};
  case TouchRotation::Counterclockwise: return {y, 255 - x};
  default: return {x, y};
  }
}

int main() {
  for (const auto rotation : {TouchRotation::Normal, TouchRotation::Counterclockwise,
                              TouchRotation::Clockwise}) {
    const auto [cx, cy] = displayPoint(128, 96, rotation);
    // Brain Age regression: matching video/touch labels must make every
    // displayed direction follow the hand, including diagonals and center.
    for (int x = -127; x <= 127; ++x) for (int y = -127; y <= 127; ++y) {
      const uint16_t raw = uint8_t(x) | (uint16_t(uint8_t(y)) << 8);
      const auto native = rotateTouchAnalog(raw, rotation);
      const int nx = int(native & 255) - ((native & 128) ? 256 : 0);
      const int ny = int(native >> 8) - ((native & 32768) ? 256 : 0);
      const auto [px, py] = displayPoint(128 + nx, 96 + ny, rotation);
      if (px - cx != x || py - cy != y) {
        std::cerr << "FAIL matching video/touch " << TOUCH_ROTATION_NAMES[unsigned(rotation)]
                  << ": input=" << x << ',' << y << " displayed="
                  << px - cx << ',' << py - cy << '\n';
        return 1;
      }
      assert(rotateTouch(x, y, rotation) == std::make_pair(nx, ny));
    }
  }
  std::cout << "PASS: 195075 matching video/touch directions, diagonals and centers\n";
}
