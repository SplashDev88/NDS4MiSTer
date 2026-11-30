/* Final Fantasy IV (USA rev 0), animation callback at 0x02043130.
 * Each of the twelve 72-byte slots has a 16-byte joint name. If its
 * first word differs from the selected joint, the dictionary cannot
 * return that joint's index. Keep the SDK lookup for a possible match.
 */
.syntax unified
.cpu arm946e-s
.arm
.text
.global entry
entry:
    add ip, pc, #1
    bx ip
.thumb
.thumb_func
callback:
    push {r3-r7,lr}
    movs r6,r0
    ldr r3,[r6,#4]
    ldr r5,[r3,#44]
    cmp r5,#0
    beq leave
    ldr r4,[r3,#4]
    adds r4,#64
    movs r2,#113
    lsls r2,r2,#2
    adds r5,r5,r2
    /* r4 = resource dictionary, r5 = slot name, r6 = render object. */
    movs r7,#12
    movs r1,#0
    /* Zero disables the shortcut for an unselected or invalid joint. */
    str r1,[sp]
    ldr r2,[r6,#8]
    movs r1,#16
    tst r2,r1
    beq slot
    movs r2,r6
    adds r2,#174
    ldrb r2,[r2]
    ldrb r1,[r4,#1]
    cmp r2,r1
    bhs slot
    ldrh r1,[r4,#6]
    adds r1,r4,r1
    ldrh r3,[r1,#2]
    adds r1,r1,r3
    lsls r2,r2,#4
    adds r1,r1,r2
    str r1,[sp]
slot:
    /* The final SDK result is observable even when no slot matches. */
    cmp r7,#1
    beq lookup
    ldr r1,[sp]
    cmp r1,#0
    beq lookup
    ldr r1,[r1]
    ldr r2,[r5]
    cmp r1,r2
    bne next
lookup:
    movs r0,r4
    movs r1,r5
    ldr r3,sdk_lookup
    blx r3
    ldr r2,[r6,#8]
    movs r1,#16
    tst r2,r1
    beq unselected
    movs r2,r6
    adds r2,#174
    ldrb r1,[r2]
    b compare
unselected:
    movs r1,#0
    mvns r1,r1
compare:
    cmp r0,r1
    beq matched
next:
    subs r7,#1
    beq leave
    adds r5,#72
    b slot
matched:
    cmp r0,#0
    blt leave
    subs r5,#48
    ldr r3,get_matrix
    blx r3
    movs r7,r0
    movs r0,r5
    movs r1,#0
    ldr r3,matrix_op
    blx r3
    movs r0,r5
    movs r1,r7
    movs r2,r5
    ldr r3,apply_matrix
    blx r3
    ldr r0,[r5,#68]
    movs r1,#2
    orrs r0,r1
    str r0,[r5,#68]
leave:
    pop {r3-r7,pc}
.balign 4
sdk_lookup: .word 0x020318d8
get_matrix: .word 0x0202deac
matrix_op: .word 0x02031134
apply_matrix: .word 0x020010d8
