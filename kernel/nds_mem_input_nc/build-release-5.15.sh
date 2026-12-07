#!/bin/sh
set -eu
sha256sum -c <<'INPUTS'
fc95ec23ce16d3f1662ba22cdf3b5730ef6a0c8c6fe796013aaf4ebb6c20d401  /inputs/Linux-Kernel_MiSTer-794e6f.tar.gz
d169f9196e3a6c4248ee79ca85987ebce0e4ea9174c1f8d51af9b28fecf22da1  /inputs/gcc-arm-10.2-2020.11-aarch64-arm-none-linux-gnueabihf.tar.xz
e679c1c0647bcd1a6baf13e5bd639ac50df806d79ca0d39d0b652a89b1c2c192  /source/kernel/nds_mem_wc/config-5.15.1-MiSTer
INPUTS
mkdir -p /build/kernel /build/toolchain /build/module
tar -xf /inputs/Linux-Kernel_MiSTer-794e6f.tar.gz -C /build/kernel --strip-components=1
python3 -c 'import lzma,shutil,sys; shutil.copyfileobj(lzma.open("/inputs/gcc-arm-10.2-2020.11-aarch64-arm-none-linux-gnueabihf.tar.xz"), sys.stdout.buffer)' | tar -xf - -C /build/toolchain --strip-components=1
cp /source/kernel/nds_mem_wc/config-5.15.1-MiSTer /build/kernel/.config
cp /source/kernel/nds_mem_input_nc/nds_mem_input_nc.c /source/kernel/nds_mem_input_nc/Makefile /build/module/
export ARCH=arm
export CROSS_COMPILE=/build/toolchain/bin/arm-none-linux-gnueabihf-
export KBUILD_BUILD_TIMESTAMP='2026-12-07 00:00:00 UTC'
export KBUILD_BUILD_USER=nds4mister
export KBUILD_BUILD_HOST=reproducible
"${CROSS_COMPILE}gcc" --version > /output/compiler.txt
make -C /build/kernel olddefconfig
make -C /build/kernel -j6 modules_prepare
cp /build/kernel/.config /output/prepared.config
cp /build/kernel/include/generated/utsrelease.h /output/utsrelease.h
make -C /build/module KDIR=/build/kernel KBUILD_MODPOST_WARN=1
cp /build/module/nds_mem_input_nc.ko /output/nds_mem_input_nc.ko
cp /build/module/nds_mem_input_nc.mod.c /output/nds_mem_input_nc.mod.c
"${CROSS_COMPILE}readelf" -a /output/nds_mem_input_nc.ko > /output/readelf.txt
"${CROSS_COMPILE}nm" -u /output/nds_mem_input_nc.ko > /output/imports.txt
sha256sum /output/nds_mem_input_nc.ko > /output/nds_mem_input_nc.ko.sha256
strings /output/nds_mem_input_nc.ko | sed -n '/^vermagic=/p' > /output/vermagic.txt
cp /build/kernel/COPYING /output/KERNEL_COPYING
cp /build/kernel/LICENSES/preferred/GPL-2.0 /output/GPL-2.0.txt
