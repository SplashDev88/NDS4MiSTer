@ SPDX-License-Identifier: GPL-3.0-or-later
@ ARM9 NAND burn-in diagnostic. Use only a distinct disposable basename.
@ Check both expected pages before writing. Unknown or mixed data aborts.
.syntax unified
.cpu arm946e-s
.arm
.text
start:
    msr cpsr_c, #0x9f
    mov r10, #0x04000000
    ldr r11, =0x04100010
    add r1, r10, #0x200
    ldrh r0, [r1, #4]
    bic r0, r0, #0x800           @ ARM9 owns the card
    strh r0, [r1, #4]
    mov r0, #0xc000
    add r1, r10, #0x1a0
    strh r0, [r1]

    mov r9, #0                  @ address used by command
    mov r0, #0xd6
    bl query
    ldr r1, =0x20202020
    cmp r0, r1
    bne fail
    mov r0, #0xb8
    bl query
    ldr r1, =0x08007fc2
    cmp r0, r1
    bne fail
    mov r0, #0x94
    bl query
    ldr r1, =0x9500f1ec
    cmp r0, r1
    bne fail

    mov r6, #0                  @ scan mode 0 unknown, 1 blank, 2 present
pass:
    mov r8, #0                  @ page number
page:
    cmp r8, #0
    ldreq r9, =0x06b00000       @ first page at relative offset 0x100000
    ldreq r5, =0xa5c36987
    beq select_window
    ldr r0, =0x027ffe0d
    ldrb r0, [r0]
    cmp r0, #'X'                @ UXBP is 8 MiB, UORE is 16 MiB
    ldreq r9, =0x071df800       @ final writable 2 KiB
    ldrne r9, =0x079df800
    ldr r5, =0xbceb5ec1
select_window:
    mov r0, #0xb2
    mov r1, #0x80
    bl command
    mov r7, #0
    cmp r6, #3
    beq program
    mov r0, #0xb7
    mov r1, #0x83
    bl command
read_word:
    bl ready
    ldr r0, [r11]
    eor r2, r5, r7
    eor r2, r2, r7, lsl #16
    cmp r6, #0
    bne verify
    cmn r0, #1
    moveq r6, #1
    movne r6, #2
verify:
    cmp r6, #1
    mvneq r2, #0
    cmp r0, r2
    bne fail
    add r7, r7, #1
    cmp r7, #512
    bne read_word
    b next
program:
    mov r0, #0x85
    mov r1, #0x80
    bl command
    mov r0, #0xd6
    bl query
    ldr r1, =0x30303030
    cmp r0, r1
    bne fail
block:
    mov r0, #0x81
    mov r1, #0xc1              @ 128 outgoing words per command
    bl command
write_word:
    bl ready
    eor r2, r5, r7
    eor r2, r2, r7, lsl #16
    str r2, [r11]
    add r7, r7, #1
    tst r7, #127
    bne write_word
    cmp r7, #512
    bne block
    mov r0, #0x82
    mov r1, #0x80
    bl command
    mov r7, #4096
poll:
    mov r0, #0xd6
    bl query
    tst r0, #32
    bne next
    subs r7, r7, #1
    bne poll
    b fail
next:
    add r8, r8, #1
    cmp r8, #2
    bne page
    cmp r6, #1
    moveq r6, #3                @ blank on both pages, program
    beq pass
    cmp r6, #3
    moveq r6, #4                @ programmed, verify
    beq pass
    cmp r6, #4
    moveq r0, #0x03e0           @ green after fresh program and readback
    movne r0, #0x7c00           @ blue on launch with expected pages
    b paint
fail:
    mov r0, #31                 @ red if any check fails
paint:
    mov r1, #0x05000000
    strh r0, [r1]
    add r1, r1, #0x400
    strh r0, [r1]
    mov r1, #0x10000
    str r1, [r10]
    add r2, r10, #0x1000
    str r1, [r2]
stop:
    b stop

query:
    mov r4, lr
    mov r1, #0x87
    bl command
    bl ready
    ldr r0, [r11]
    bx r4
ready:
    mov r3, #0x10000
wait_drq:
    ldr r2, [r10, #0x1a4]
    tst r2, #0x00800000
    bxne lr
    subs r3, r3, #1
    bne wait_drq
    b fail
command:
    mov r3, #0x10000
wait_idle:
    ldr r2, [r10, #0x1a4]
    tst r2, #0x80000000
    beq begin
    subs r3, r3, #1
    bne wait_idle
    b fail
begin:
    mov r2, r9, lsr #24
    orr r0, r0, r2, lsl #8
    and r2, r9, #0xff0000
    orr r0, r0, r2
    and r2, r9, #0xff00
    orr r0, r0, r2, lsl #16
    str r0, [r10, #0x1a8]
    and r0, r9, #255
    str r0, [r10, #0x1ac]
    mov r1, r1, lsl #24
    str r1, [r10, #0x1a4]
    bx lr
.ltorg
