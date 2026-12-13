@ SPDX-License-Identifier: GPL-3.0-only
@ The model material routine normally copies a 3x3 direction matrix into a
@ texture multiply. Keep its flush, matrix mode and projection stack behavior.
@ The paired renderer resolves all nine words at the texture multiply.
.syntax unified
.cpu arm946e-s
.arm
.text
    push {r4, lr}
    mov r4, r1
    mov r1, #0
    @ At 0x02000c6c replace this word with BL to the checked regional callee.
    .word 0xface0001
    ldr r0, marker
    mov r1, #9
next:
    str r0, [r4], #4
    add r0, r0, #1
    subs r1, r1, #1
    bne next
    pop {r4, pc}
marker:
    .word 0x4e335600
