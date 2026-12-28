#!/bin/bash
# [MAIN=bytes] [WAIT=frames] [WFI=frames] build.sh [DIR] [OUT]: MAIN shortens main RAM for a simulation (tb_ds_pocket +ss_rest); WAIT and WFI:
# ss9.c cfg[2], the wait for the DS's sleep, and cfg[3], then for an ARM9 behind a wait for interrupt
# sw/savestate -> ss.bin, the 16 KiB window image (rtl/pocket/nds_ss.sv; nds_boot.bin at 32 KiB)
set -e; cd "$(dirname "$0")"; o=${1:-/tmp/ss_build}; out=${2:-ss.bin}; mkdir -p $o
F="${CDEF:-} -Os -ffreestanding -nostdlib -fno-builtin -marm -mno-unaligned-access -fomit-frame-pointer -Wall -Wno-int-to-pointer-cast"
clang --target=armv5te-none-eabi -mcpu=arm946e-s $F -c ss9.c -o $o/ss9.o
clang --target=armv5te-none-eabi -mcpu=arm946e-s ${ADEF:-} -c entry9.s -o $o/entry9.o
clang --target=armv4t-none-eabi -mcpu=arm7tdmi $F -c ss7.c -o $o/ss7.o
clang --target=armv4t-none-eabi -mcpu=arm7tdmi -c entry7.s -o $o/entry7.o
clang --target=armv5te-none-eabi -mcpu=arm946e-s -c ../cheats/hook9.s -o $o/hook9.o
ld.lld -e 0xFFFF4000 -T ss.ld $o/entry9.o $o/ss9.o $o/entry7.o $o/ss7.o $o/hook9.o -o $o/ss.elf -Map=$o/ss.map
llvm-objcopy -O binary -j .nine $o/ss.elf $o/nine.bin; llvm-objcopy -O binary -j .seven $o/ss.elf $o/seven.bin; llvm-objcopy -O binary -j .hook $o/ss.elf $o/hook.bin
python3 - $o $out ${MAIN:-0x400000} ${WAIT:-150} ${WFI:-30} <<'P'
import sys; o,out,main,wait,wfi=sys.argv[1],sys.argv[2],int(sys.argv[3],0),int(sys.argv[4]),int(sys.argv[5]); r=lambda n: open(f'{o}/{n}.bin','rb').read()
a=r('nine'); s=r('seven'); print(f'ARM9 {len(a)} of 8192, ARM7 {len(s)} of 2048')
b=(a.ljust(0x2000,b'\0')+s).ljust(0x3200,b'\0')+r('hook'); c=b.index((0x47464353).to_bytes(4,'little')+(0x400000).to_bytes(4,'little'))+4; b=b[:c]+main.to_bytes(4,'little')+wait.to_bytes(4,'little')+wfi.to_bytes(4,'little')+b[c+12:]
open(out,'wb').write(b.ljust(0x4000,b'\0'))
P
