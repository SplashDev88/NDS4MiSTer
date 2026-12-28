#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
if [ -z "${NVC:-}" ]; then
    if command -v nvc >/dev/null 2>&1; then
        NVC=nvc
    else
        NVC="$PWD/../.tooling/nvc-native-1.23.1/bin/nvc"
    fi
fi
case "$NVC" in
    /*) ;;
    */*) NVC="$PWD/$NVC" ;;
esac
case "${1:-}" in
    "") work=build/scaler; full_hd=false ;;
    --full-hd) work=build/scaler-hd; full_hd=true ;;
    *) echo "Usage: $0 [--full-hd]" >&2; exit 2 ;;
esac
mkdir -p "$work"
cd "$work"
"$NVC" -H 192m --std=2008 --ieee-warnings=off -a ../../sys/ascal.vhd ../../tests/tb_scaler.vhd \
    -e -g full_hd="$full_hd" -g bilinear=false tb_scaler -r tb_scaler
"$NVC" -H 192m --std=2008 --ieee-warnings=off -e -g full_hd="$full_hd" -g bilinear=true tb_scaler -r tb_scaler
