#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
if ! command -v nvc >/dev/null; then
    exec docker run --rm --network none -v "$root:/repo:ro" -w /tmp \
        nds4mister-nvc-arm64:1.22.1 bash /repo/tools/test_nds_cache_dirty_half.sh
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
nvc --std=2008 --work=MEM -a "$root/rtl/tb_mem_sync_ram_dual_byte_enable.vhd"
nvc --std=2008 -L . -a "$root/rtl/tb_lcell.vhd" \
    "$root/third_party/Nitro_DarkSide/d2dabe/rtl/nds_cache9.vhd" \
    "$root/rtl/tb_nds_cache_dirty_half.vhd"
for stream in true false; do
    for delay in 0 2 7 31 randomized; do
        jitter=false
        if [[ $delay == randomized ]]; then
            jitter=true
            delay=0
        fi
        nvc --std=2008 -L . -e -gstream="$stream" -gdelay="$delay" -gjitter="$jitter" tb_nds_cache_dirty_half
        nvc --std=2008 -L . -r tb_nds_cache_dirty_half --ieee-warnings=off --exit-severity=error
    done
done
