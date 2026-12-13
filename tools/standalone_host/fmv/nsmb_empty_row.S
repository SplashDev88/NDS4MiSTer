.syntax unified
.cpu arm946e-s
.arm
.text
@ A fresh row spans 28 ordinary words. Check four groups of seven
@ with ARM block reads. An occupied row restarts at the original head.
    add r8,r0,#0x400
    cmp r9,#0
    tsteq r10,#3
    bne resume
    push {r0-r3,r8-r10,r12,lr}
    add r1,r10,#111
    lsr r2,r10,#22
    cmp r2,#8
    lsreq r2,r1,#22
    cmpeq r2,#8
    bne restore
    mov lr,#4
more:
    ldmia r10!,{r0-r3,r8,r9,r12}
    orr r0,r0,r1
    orr r2,r2,r3
    orr r8,r8,r9
    orr r0,r0,r2
    orr r8,r8,r12
    orrs r0,r0,r8
    bne restore
    subs lr,lr,#1
    bne more
    pop {r0-r3,r8-r10,r12,lr}
    add r10,r10,#112
    mov r9,#0x7000
    mov r0,#0x70000000
    cmp r9,#0x7000
    .word 0xface0001
restore:
    pop {r0-r3,r8-r10,r12,lr}
resume:
    .word 0xface0002
