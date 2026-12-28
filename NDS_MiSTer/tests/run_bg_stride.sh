#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
src=vendor/GuardianSoul/rtl/gpu2d
mkdir -p build
iverilog -g2012 -s tb_bg_stride -o build/tb_bg_stride \
    "$src/gpu2d_pkg.sv" "$src/gpu2d_ram.sv" "$src/gpu2d_cache.sv" \
    tests/tb_bg_stride.sv
vvp build/tb_bg_stride
