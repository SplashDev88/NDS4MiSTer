#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
out=build/rotmap
rtl=vendor/GuardianSoul/rtl
mkdir -p "$out"
"${VERILATOR:-verilator}" --binary --timing --assert --x-initial 0 -j 2 \
    --top-module tb_rotated_map --Mdir "$out" -Wno-fatal -Wno-TIMESCALEMOD \
    "$rtl/ds/nds_ram.sv" "$rtl/gpu2d/gpu2d_pkg.sv" "$rtl/gpu2d/gpu2d_ram.sv" \
    "$rtl/gpu2d/gpu2d_cache.sv" "$rtl/gpu2d/gpu2d_bg.sv" "$rtl/gpu2d/gpu2d_obj.sv" \
    "$rtl/gpu2d/gpu2d.sv" tests/tb_rotated_map.sv > "$out/build.log" 2>&1 || {
        tail -n 40 "$out/build.log" >&2
        exit 1
    }
exec "$out/Vtb_rotated_map"
