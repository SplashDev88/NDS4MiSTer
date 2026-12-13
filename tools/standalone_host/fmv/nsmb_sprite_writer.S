.syntax unified
.cpu arm946e-s
.arm
.text
@ Shadow OAM writer. Keep the source attributes in registers. The existing
@ per-layer head links and the two allocation directions share the same stores.
    push {r4-r11,lr}
    sub sp,sp,#0x2c
    ldr r4, sizes
    ldr r5, heads
    ldr r6, entries
    ldr r7, remaining
    ldrb r12,[sp,#0x54]
    add r5,r5,r12,lsl #3
    tst r3,#8
    ldreq r8, front
    ldrne r8, back
    addne r5,r5,#2
    and r3,r3,#0xff
    and r10,r3,#0xc0
    and r11,r3,#3
    lsl r10,r10,#4
    orr r10,r10,r11,lsl #28
    str r10,[sp]
    ldrb r10,[sp,#0x58]
    tst r10,#1
    orrne r3,r3,#0x100
    ldrb r10,[sp,#0x50]
    and r11,r3,#0x30
    orr r3,r3,r10,lsl #28
    orr r3,r3,r11,lsl #22
sprite:
    ldrh r9,[r7]
    cmp r9,#0
    beq full
    ldrb r10,[r0,#6]
    cmp r10,#1
    beq next
    ldr r9,[r0]
    and r12,r9,#0xc000
    lsr r12,r12,#12
    orr r12,r12,r9,lsr #30
    add lr,r4,r12,lsl #1
    ldrb r12,[lr]
    lsl r10,r9,#7
    tst r3,#1
    addeq r10,r1,r10,asr #23
    subne r10,r1,r10,asr #23
    subne r10,r10,r12
    cmn r10,r12
    blt next
    cmp r10,#256
    bge next
    ldrsb r11,[r0]
    ldrb r12,[lr,#1]
    tst r3,#2
    addeq r11,r2,r11
    subne r11,r2,r11
    subne r11,r11,r12
    cmn r11,r12
    blt next
    cmp r11,#192
    bge next
    ldr r12, attrs
    and r9,r9,r12
    ldr r12,[sp]
    eor r9,r9,r12
    lsl r10,r10,#23
    orr r9,r9,r10,lsr #7
    and r11,r11,#255
    orr r9,r9,r11
    ldrh r10,[r0,#4]
    ldr r11,[r0,#4]
    bic r10,r10,#0xfc00
    and r11,r11,#0xf000
    orr r10,r10,r11
    add r10,r10,r3,lsr #16
    ldrh r11,[r5]
    ldrh r12,[r8]
    add lr,r6,r12,lsl #3
    lsl r10,r10,#16
    mov r10,r10,lsr #16
    orr r10,r10,r11,lsl #16
    stmia lr,{r9,r10}
    strh r12,[r5]
    ldrh r11,[r5,#4]
    add r11,r11,#1
    strh r11,[r5,#4]
    ldrh r12,[r8]
    tst r3,#8
    addeq r12,r12,#1
    subne r12,r12,#1
    strh r12,[r8]
    ldrh r9,[r7]
    sub r9,r9,#1
    strh r9,[r7]
next:
    ldrh r9,[r0,#6]
    tst r9,#0x8000
    bne done
    tst r3,#0x100
    addeq r0,r0,#8
    beq sprite
done:
    mov r0,#1
    b finish
full:
    mov r0,#0
finish:
    mov r3,r4
    ldrb r12,[sp,#0x54]
    add sp,sp,#0x2c
    pop {r4-r11,pc}
attrs: .word 0xf000f000
sizes: .word 0xface0001
heads: .word 0xface0002
entries: .word 0xface0003
remaining: .word 0xface0004
back: .word 0xface0005
front: .word 0xface0006
