@ SPDX-License-Identifier: GPL-3.0-or-later
@ Standalone ARM7 test. Two independent PCM16 loops in main RAM, no saves.
.syntax unified
.cpu arm7tdmi
.arm
.text
start:
    msr cpsr_c, #0x9f
    mov r0, #0x04000000
    mov r1, #1
    str r1, [r0, #0x304]       @ POWCNT2
    mov r1, #0x200
    str r1, [r0, #0x504]       @ bias
    ldr r1, =0x807f
    str r1, [r0, #0x500]       @ enable, 100% master
    ldr r1, =0x02000800
    str r1, [r0, #0x404]
    add r1, r1, #0x800
    str r1, [r0, #0x414]
    mov r1, #0xfe00            @ 512 clocks/sample, loop at 0
    str r1, [r0, #0x408]
    str r1, [r0, #0x418]
    mov r1, #512               @ 1024 signed samples per loop
    str r1, [r0, #0x40c]
    str r1, [r0, #0x41c]
    ldr r1, =0xa800007f        @ hard left
    str r1, [r0, #0x400]
    ldr r1, =0xa87f007f        @ hard right
    str r1, [r0, #0x410]
    mov r3, #1200              @ stop after about 20 seconds
frame:
    ldr r4, [r0, #4]
    mov r4, r4, lsr #16
    cmp r4, #192
    bne frame
leave:
    ldr r4, [r0, #4]
    mov r4, r4, lsr #16
    cmp r4, #192
    beq leave
    subs r3, r3, #1
    bne frame
    mov r1, #0
    str r1, [r0, #0x400]
    str r1, [r0, #0x410]
    str r1, [r0, #0x500]
loop:
    b loop
    .ltorg
