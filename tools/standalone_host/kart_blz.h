// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include <cstdint>
#include <cstdio>
#include <vector>

// Expand a bounded backwards-LZ ARM9 image on the ROM reader's pipes.
// Only accept streams without a suffix. The caller checks both digests.
static int expandKartArm9() {
  constexpr size_t cap = 2u << 20;
  std::vector<uint8_t> data(cap);
  const size_t size = std::fread(data.data(), 1, cap, stdin);
  if (size < 8 || size == cap || !std::feof(stdin) || std::ferror(stdin))
    return 1;
  const auto *footer = data.data() + size - 8;
  const size_t header = footer[3];
  const size_t compressed = footer[0] | footer[1] << 8 | footer[2] << 16;
  const size_t growth = footer[4] | footer[5] << 8 | footer[6] << 16 |
                        uint32_t(footer[7]) << 24;
  if (header < 8 || header >= compressed || compressed > size ||
      growth == 0 || growth > cap - size)
    return 1;
  for (size_t i = size - header; i < size - 8; ++i)
    if (data[i] != 0xff) return 1;

  const size_t start = size - compressed, end = size + growth;
  size_t src = size - header, dst = end;
  while (dst > start) {
    if (src <= start) return 1;
    const unsigned flags = data[--src];
    for (unsigned bit = 128; bit && dst > start; bit >>= 1) {
      if (flags & bit) {
        if (src - start < 2) return 1;
        const unsigned high = data[--src];
        const size_t distance = ((high & 15) << 8 | data[--src]) + 3;
        const size_t length = (high >> 4) + 3;
        if (distance > end - dst || length > dst - start || dst - length < src)
          return 1;
        for (size_t i = 0; i < length; ++i) {
          --dst;
          data[dst] = data[dst + distance];
        }
      } else {
        if (src <= start || dst < src) return 1;
        --dst;
        --src;
        data[dst] = data[src];
      }
    }
  }
  if (src != start) return 1;
  return std::fwrite(data.data(), 1, end, stdout) == end && !std::fflush(stdout) ? 0 : 1;
}
