# SPDX-License-Identifier: GPL-3.0-only
"""Diagnostic ARMv5 scene-update wrapper; not an enabled game patch.

An exact-ROM recipe must reserve all 88 bytes in the SDK's ITCM arena and
replace only the verified SceneInfo.update_fn BLX sites. The two VBlank
callbacks must remain untouched. A begin is not a completed logic frame.
Native callback semantics, overhead and render attribution remain gates.
"""
import struct


MMIO = 0x04000320
COUNTER_OFFSET = 84


def wrapper():
    # All instructions apart from the original callback preserve NZCV.
    # Save 24 bytes to retain the caller's 8-byte stack alignment. Restore
    # the incoming scratch-used callee-saved registers BEFORE calling the
    # original callback, so it sees the original r0..r12, ARM or Thumb.
    words = [
        0xE92D4070,  # push {r4,r5,r6,lr}
        0xE24DD008,  # sub sp, sp, #8
        0xE28F4044,  # adr r4, counter
        0xE5945000,  # ldr r5, [r4]
        0xE2855001,  # add r5, r5, #1 (no flags)
        0xE5845000,  # str r5, [r4]
        0xE59F4030,  # ldr r4, mmio
        0xE5845000,  # str r5, [r4]      -- begin ID
        0xE5841008,  # str r1, [r4,#8]   -- unmodified scene frame argument
        0xE584200C,  # str r2, [r4,#12]  -- actual update callback address
        0xE58D5000,  # str r5, [sp]      -- private ID survives the callback
        0xE28D4008,  # add r4, sp, #8
        0xE8940070,  # ldm r4, {r4,r5,r6} (no base writeback)
        0xE12FFF32,  # blx r2            -- original callback exactly once
        0xE59D5000,  # ldr r5, [sp]
        0xE59F400C,  # ldr r4, mmio
        0xE5845004,  # str r5, [r4,#4]   -- completed ID, only after return
        0xE28DD008,  # add sp, sp, #8
        0xE8BD4070,  # pop {r4,r5,r6,lr}
        0xE12FFF1E,  # bx lr
        MMIO,
        0,           # initialized once by the ITCM autoloader
    ]
    return struct.pack('<22I', *words)


def branch_link(source, target):
    """Encode an aligned ARM BL; reject out-of-range or Thumb destinations."""
    displacement = target - source - 8
    if source % 4 or target % 4 or not -(1 << 25) <= displacement < (1 << 25):
        raise ValueError('ARM branch destination is unaligned or out of range')
    return struct.pack('<I', 0xEB000000 | ((displacement >> 2) & 0xFFFFFF))
