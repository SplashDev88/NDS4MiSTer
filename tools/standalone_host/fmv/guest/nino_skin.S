@ SPDX-License-Identifier: GPL-3.0-or-later
@ Entry offsets are referenced by the guarded Japanese and English profiles.
.syntax unified
.cpu arm946e-s
.arm
.section .entry,"ax"
.global entry
entry:
 b watch
 b choose
 b getclip
 b getdir
 b store
 b swap
 b begin
 b fifo
@ Preserve the interrupted SDK instruction state and align the C stack.
.macro save
 push {r0-r4,r12,lr}
 mrs r4,cpsr
 mov r12,sp
 bic sp,r12,#7
 sub sp,sp,#8
 str r12,[sp]
.endm
.macro restore
 ldr sp,[sp]
 msr cpsr_f,r4
 pop {r0-r4,r12,lr}
.endm
watch:
 save
 mov r0,r6
 mov r1,r5
 ldr r2,[r12,#16]
 mov r3,lr
 bl observe
 restore
 str r6,[r1]
 ldr pc,=0x02036564
choose:
 save
 mov r1,r0
 mov r0,r9
 bl select_slot
 restore
 str r9,[r3]
 ldr pc,=0x02035210
@ A miss tail-calls the original SDK reader, preserving its busy/retry result.
.macro read fn,original
 push {r0,lr}
 bl \fn
 cmp r0,#0
 pop {r0,lr}
 ldreq pc,=\original
 mov r0,#0
 bx lr
.endm
getclip:
 read clip,0x02003360
getdir:
 read direction,0x02003390
store:
 save
 bl invalidate
 restore
 str r0,[r4,#12]
 ldr pc,=0x02035844
swap:
 save
 bl clear
 restore
 str r3,[r2]
 ldr pc,=0x02041178
begin:
 save
 bl mix
 restore
 push {r4-r11,lr}
 ldr pc,=0x02035138
@ Untracked bulk writes to GXFIFO invalidate every saved slot.
fifo:
 save
 ldr r3,=0x04000400
 cmp r1,r3
 bne 1f
 ldr r3,=0x02036568
 cmp lr,r3
 blne clear
1:
 restore
 add ip,r0,r2
 ldr pc,=0x02009b70
.ltorg
