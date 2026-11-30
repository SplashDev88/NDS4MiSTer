/* SPDX-License-Identifier: GPL-3.0-or-later */
original_scale = 0x02060b70;
SECTIONS {
    . = 0x01ffc3e0;
    .text : { *(.text) }
    .bss : { *(.bss) }
}
