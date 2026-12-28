#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
iverilog -g2012 -s tb_sleep_timers -o build/tb_sleep_timers \
    vendor/GuardianSoul/rtl/sys/sys_timers.sv tests/tb_sleep_timers.sv
vvp build/tb_sleep_timers
exec sh tests/run_core.sh +sleep +slow_ddr
