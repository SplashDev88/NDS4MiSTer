@ SPDX-License-Identifier: GPL-3.0-only
@ Assemble at 0x02000e00. nsmb_runtime.py relocates regional calls and literals.
.syntax unified
.cpu arm946e-s
.arm
.text
@ US revision 0. Original six skipped nodes are handled by the guarded hook.
.macro jump op,address
    .word (\op | (((\address - 0x02000e08 - (. - .text)) >> 2) & 0xffffff))
.endm
.macro call address
    jump 0xeb000000,\address
.endm
    ldr ip,=0x0212c9c0
    cmp lr,ip
    cmpeq r1,#11
    bne existing
    push {r0-r2,r4-r11,lr}
    mov r4,r2
    ldr r3,[r0,#0x58]
    add r3,r3,#0x40
    ldrh r1,[r3,#6]
    add r1,r3,r1
    ldrh r0,[r1]
    ldr r5,=0x060f0e0b
check_slots:
    and r6,r5,#255
    mla ip,r0,r6,r1
    ldr ip,[ip,#4]
    ldrh ip,[r3,ip]
    cmp r6,ip,lsr #11
    bne wrong_model
    movs r5,r5,lsr #8
    bne check_slots
    sub sp,sp,#96
    mov r3,#11
    mov lr,pc
    b restore
    ldr r7,=0x04000440
    ldr r8,=0x4e340000
    str r8,[r7]
    str r5,[r7,#4]
    str r5,[r7,#20]
clip:
    mov r0,sp
    call 0x0206267c
    cmp r0,#0
    bne clip
    ldr r6,[sp,#60]
    mov r8,r8,lsr #18
    cmp r8,r6,lsr #18
    bne ordinary
vectors:
    add r0,sp,#60
    call 0x02062634
    cmp r0,#0
    bne vectors
    mov lr,pc
    b mode2
    sub r4,r4,#48
    ldr r5,=0x6c30000c
    mov r8,sp
next_matrix:
    and r0,r5,#255
    add r10,r4,r0,lsl #2
    add r9,r10,#36
    mov r11,#3
    mov lr,r6
next_row:
    ldmia r8!,{r0,r1}
    mov r2,r0,lsl #17
    mov r2,r2,asr #17
    mov r3,r0,lsl #2
    mov r3,r3,asr #17
    mov ip,r1,lsl #17
    mov ip,ip,asr #17
    stmia r10!,{r2,r3,ip}
    mov r2,r1,lsr #15
    mov r1,r0,lsr #30
    orr r2,r1,r2,lsl #2
    mov r3,lr,lsl #26
    add r2,r2,r3,asr #8
    str r2,[r9],#4
    mov lr,lr,lsr #6
    subs r11,r11,#1
    bne next_row
    call 0x02057ff0
    mov r1,r0
    sub r0,r10,#36
    mov r2,r0
    call 0x01ffbd60
    movs r5,r5,lsr #8
    bne next_matrix
    mov r3,#6
    mov lr,pc
    b restore
    ldr r0,=0x0212ca70
    str r0,[sp,#140]
    b done
ordinary:
    mov lr,pc
    b mode2
    mov r0,sp
    mov r1,r4
    call 0x01ffc3a4
    call 0x02057ff0
    mov r1,r0
    mov r0,r4
    mov r2,r4
    call 0x01ffbd60
done:
    add sp,sp,#96
    pop {r0-r2,r4-r11,lr}
    mov r0,#1
    bx lr
restore:
    mov r9,lr
    mov r0,#0x14
    str r3,[sp]
    mov r1,sp
    mov r2,#1
    call 0x01ff8f20
    call 0x01ff9010
    bx r9
mode2:
    mov r0,#1
    str r0,[r7,#8]
    mov r0,#2
    str r0,[r7]
    bx lr
wrong_model:
    pop {r0-r2,r4-r11,lr}
existing:
    ldr ip,=0x02000da0
    jump 0xea000000,0x02000d6c
    .ltorg
