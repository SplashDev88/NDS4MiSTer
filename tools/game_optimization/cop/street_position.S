@ SPDX-License-Identifier: GPL-3.0-or-later
@ BDUE revision 0 builds one camera matrix before its street-object culling loop.
@ Keep the original GX writes. The first completed POS_TEST orders the matrix
@ read; subsequent points in that batch reuse those same sixteen signed words.
.syntax unified
.arm
.arch armv5te
.text
.global capture_scale, pos_7_9, pos_10_11, pos_8_10, saved_clip
capture_scale:
    push    {r3, r4}
    ldr     r3, =clip_needed
    mov     r4, #1
    str     r4, [r3]
    pop     {r3, r4}
    b       original_scale

@ The original store pair now reserves four stack words and calls one
@ of these entries. The caller still needs its live LR between this call
@ and the original result read, where it pops the three computed outputs.
.macro vertex name, xy, z
\name:
    push    {r0-r8, ip, lr}
    mov     r0, \xy
    mov     r1, \z
    b       transform
.endm
vertex pos_7_9, r7, r9
vertex pos_10_11, r10, r11
vertex pos_8_10, r8, r10

transform:
    ldr     r3, =0x040005c4
    str     r0, [r3]
    str     r1, [r3]
    mrs     r7, cpsr
    ldr     r6, =clip_needed
    ldr     r4, [r6]
    cmp     r4, #0
    beq     ready
    @ This is the first original POS_TEST completion dependency in the batch.
1:  ldr     r4, [r3, #0x3c]
    tst     r4, #1
    bne     1b
    add     r4, r3, #0x7c
    ldr     r5, =saved_clip
    .rept 4
    ldmia   r4!, {r2, r3, r8, lr}
    stmia   r5!, {r2, r3, r8, lr}
    .endr
    mov     r4, #0
    str     r4, [r6]
ready:
    mov     r2, r0, asr #16
    mov     r0, r0, lsl #16
    mov     r0, r0, asr #16
    mov     r1, r1, lsl #16
    mov     r1, r1, asr #16
    ldr     r3, =saved_clip
    add     ip, sp, #48
    mov     r8, #3
axis:
    @ Translation is already 20.12. Add it after shifting the 64-bit dot
    @ product, preserving the DS signed rounding and 32-bit result wrap.
    ldr     r4, [r3]
    smull   r5, r6, r0, r4
    ldr     r4, [r3, #16]
    smlal   r5, r6, r2, r4
    ldr     r4, [r3, #32]
    smlal   r5, r6, r1, r4
    mov     r5, r5, lsr #12
    orr     r5, r5, r6, lsl #20
    ldr     r4, [r3, #48]
    add     r5, r5, r4
    str     r5, [ip], #4
    add     r3, r3, #4
    subs    r8, r8, #1
    bne     axis
    msr     cpsr_f, r7
    ldr     lr, [sp, #44]
    pop     {r0-r8, ip, pc}
    .ltorg
.bss
.align 2
saved_clip:
    .space 64
clip_needed:
    .space 4
