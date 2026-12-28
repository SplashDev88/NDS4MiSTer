@ SPDX-License-Identifier: GPL-3.0-or-later
@ Standalone DS test of real-time button input and both bitmap engines.
@ Catch the falling amber squares. Eight catches fill the lower screen.
@ Move with Left/Right or B/A. Select restarts the score.
.syntax unified
.cpu arm946e-s
.arm
.text
start:
    msr cpsr_c, #0x9f          @ System mode with FIQ enabled for snapshot requests
    mov r10, #0x04000000
    mov r0, #0x81
    strb r0, [r10, #0x240]       @ A -> main BG
    mov r0, #0x84
    strb r0, [r10, #0x242]       @ C -> sub BG
    mov r1, r10
    bl bitmap
    add r1, r10, #0x1000
    bl bitmap
    mov r0, #0x05000000
    ldr r1, =0x2082
    strh r1, [r0]
    add r0, r0, #0x400
    ldr r1, =0x1862
    strh r1, [r0]
    mov r4, #110                  @ paddle left edge
    mov r5, #124                  @ falling square x
    mov r6, #8                    @ falling square y
    mov r7, #0                    @ score
    mov r8, #41                   @ sequence
    mov r9, #0                    @ last catch / miss

score:
    ldr r0, =0x0620b028
    mov r11, #0
meter:
    mov r1, #18
    mov r2, #16
    cmp r11, r7
    ldrlo r3, =0xbfe5
    ldrhs r3, =0xb108
    bl box
    sub r0, r0, #8192
    add r0, r0, #56
    add r11, r11, #1
    cmp r11, #8
    bne meter

draw:
    mov r0, #0x06000000
    add r0, r0, r6, lsl #9
    add r0, r0, r5, lsl #1
    mov r1, #8
    mov r2, #8
    ldr r3, =0x937f
    bl box
    ldr r0, =0x06015800
    add r0, r0, r4, lsl #1
    mov r1, #36
    mov r2, #6
    ldr r3, =0xff65
    cmp r9, #0
    ldrne r3, =0x9cff
    bl box

    @ Once per frame, wait for visible scan then VBlank.
wait_visible:
    ldrh r0, [r10, #6]
    cmp r0, #192
    bhs wait_visible
wait_blank:
    ldrh r0, [r10, #6]
    cmp r0, #192
    blo wait_blank
    mov r0, #0x06000000
    add r0, r0, r6, lsl #9
    add r0, r0, r5, lsl #1
    mov r1, #8
    mov r2, #8
    mov r3, #0
    bl box
    ldr r0, =0x06015800
    add r0, r0, r4, lsl #1
    mov r1, #36
    mov r2, #6
    bl box

    ldr r0, [r10,#0x130]
    mvn r0, r0
    tst r0, #0x22
    subne r4, r4, #4
    tst r0, #0x11
    addne r4, r4, #4
    cmp r4, #0
    movlt r4, #0
    cmp r4, #220
    movgt r4, #220
    cmp r9, #0
    subne r9, r9, #1
    tst r0, #4
    movne r7, #0
    bne score
    add r6, r6, #2
    add r6, r6, r7, lsr #2
    cmp r6, #165
    blo draw
    cmp r7, #8
    moveq r7, #0
    sub r0, r5, r4
    add r0, r0, #7
    cmp r0, #43
    addlo r7, r7, #1
    movhs r9, #15
    movhs r7, #0
    add r8, r8, r8, lsl #2
    add r8, r8, #71
    and r8, r8, #255
    cmp r8, #248
    movls r5, r8
    movhi r5, #124
    mov r6, #6
    b score

bitmap:
    ldr r0, =0x4084               @ direct color 256 x 256
    strh r0, [r1,#12]
    mov r0, #256
    strh r0, [r1,#32]
    strh r0, [r1,#38]
    mov r0, #0
    str r0, [r1,#40]
    str r0, [r1,#44]
    ldr r0, =0x10405              @ display mode 1, mode 5, BG2
    str r0, [r1]
    bx lr

box:
    mov r12, r1
column:
    subs r12, r12, #1
    strh r3, [r0], #2
    bne column
    add r0, r0, #512
    sub r0, r0, r1, lsl #1
    subs r2, r2, #1
    bne box
    bx lr
.ltorg
