#!/bin/sh
set -eu
mkdir -p /build/kernel /build/toolchain /build/module
tar -xf /inputs/kernel-6a581bac.tar.gz -C /build/kernel --strip-components=1
python3 -c 'import lzma,shutil,sys; shutil.copyfileobj(lzma.open("/inputs/gcc-arm-10.2-2020.11-aarch64-arm-none-linux-gnueabihf.tar.xz"), sys.stdout.buffer)' | tar -xf - -C /build/toolchain --strip-components=1
cp /source/kernel/nds_mem_wc/config-6.18.38-MiSTer /build/kernel/.config
cp /source/kernel/nds_mem_input_nc/nds_mem_input_nc.c /source/kernel/nds_mem_input_nc/Makefile /build/module/
export ARCH=arm
export LOCALVERSION=-MiSTer
export CROSS_COMPILE=/build/toolchain/bin/arm-none-linux-gnueabihf-
export KBUILD_BUILD_TIMESTAMP='2026-10-04 00:00:00 UTC'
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
