.syntax unified
.arm
.text
@ Enter just after the normal X write. Never group waves (mode 1),
@ unsupported effects, first-time accumulator steps or signed wraps.
    cmp r4,#0x7f00
    cmplo lr,#0x7f00
    bhs resume
    ldrh r2,[r7,#8]
    cmp r2,#0
    beq check_y
    sub r2,r2,#2
    cmp r2,#3
    bhi resume
    cmp fp,#0
    beq resume
check_y:
    ldr r2,vertical
    add r2,r2,r1,lsl #1
    ldrh r2,[r2]
    cmp r2,#0
    beq resume
    ldrh r2,[r6,#8]
    cmp r2,#0
    beq count
    sub r2,r2,#2
    cmp r2,#3
    bhi resume
    cmp ip,#0
    beq resume
count:
    push {r5,r10}
    add r3,r0,r1,lsl #4
    add r3,r3,#0x600
    ldrh r2,[r7]
    ldrh r5,[r3,#0x42]
    add r2,r2,r5
    subs r2,r2,r4
    bls done
    ldrh r5,[r6]
    ldrh r3,[r3,#0x62]
    add r3,r3,r5
    subs r3,r3,lr
    bls done
    cmp r2,r3
    movhi r2,r3
    ldr r5,[sp,#16]
    rsb r3,r5,#191
    cmp r2,r3
    movhi r2,r3
    cmp r2,#0
    beq done
    add r5,r5,r2
    str r5,[sp,#16]
    add r4,r4,r2
    add lr,lr,r2
@ Reproduce the exact intermediate truncation, rounding and sign.
    ldr r3,positions
    add r3,r3,r1,lsl #4
    ldr r3,[r3,#0xc]
    ldrh r5,[r6,#8]
    cmp r5,#0
    bne accumulated
    ldr r5,[r6,#4]
    smull r10,r5,r3,r5
    adds r3,r10,#0x800
    adc r5,r5,#0
    mov r3,r3,lsr #12
    orr r3,r3,r5,lsl #20
    b output
accumulated:
    sub r5,r5,#2
    add r10,r0,r1,lsl #4
    add r5,r10,r5,lsl #2
    ldr r5,[r5,#0x698]
    add r3,r3,r5
output:
    mov r3,r3,asr #4
    ldrh r5,[r9]
@ Y[n] then X[n+1]. Leave the last Y and both descriptor transitions
@ to the original code, including all final register updates.
fill:
    str r3,[r8],#4
    strh r5,[r9,#2]!
    subs r2,r2,#1
    bne fill
done:
    pop {r5,r10}
resume:
    add r2,r4,#1
    .word 0xfacecafe
vertical:
    .word 0xfeedface
positions:
    .word 0xdeadbeef
