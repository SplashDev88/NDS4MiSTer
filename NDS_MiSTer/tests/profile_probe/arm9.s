@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM7 sends one status nibble via IPCSYNC. A timeout is also a failure.
.syntax unified
.cpu arm946e-s
.arm
.text
start:
    msr cpsr_c, #0xdf
    mov r0, #0x04000000
    mov r1, #0x10000
    str r1, [r0]
    add r2, r0, #0x1000
    str r1, [r2]
    mov r3, #0x05000000
    mov r4, #0x200000
wait:
    ldr r5, [r0, #0x180]
    ands r5, r5, #15
    bne paint
    subs r4, r4, #1
    bne wait
paint:
    mov r1, #31
    cmp r5, #1
    moveq r1, #0x03e0
    cmp r5, #2
    moveq r1, #0x7c00
    str r1, [r3]
    str r1, [r3, #0x400]
stop:
    b stop
