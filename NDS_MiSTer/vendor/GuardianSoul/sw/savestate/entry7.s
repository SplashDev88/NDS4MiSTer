@ The ARM7's half: the FIQ vector comes here
        .syntax unified
        .arm
        .section .text.entry7, "ax"
        .global entry7
        .equ    SS7, 0xEE78             @ struct ss, r7
        .equ    SLEPT, 0xEEF0
        .equ    SP7, 0x10000
entry7:
        mov     r8, #0x04000000
        add     r8, r8, #0xF00
        ldr     r8, [r8, #0x1C]
        and     r8, r8, #0x380000       @ the cheats' trap alone (nds_ss CHEATS): their program, sw/cheats/entry7.s
        cmp     r8, #0x200000
        moveq   pc, #0x18000
        ldr     r13, =SS7
        stmia   r13, {r0-r7}
        add     r10, r13, #32
        stmia   r10, {r8-r14}^
        nop
        mov     r0, r13
        sub     r1, lr, #4
        mrs     r2, spsr
        add     r4, r0, #108
        stmia   r4, {r1-r2}
        add     r4, r0, #60
        .irp    m, 0xD2, 0xD3, 0xD7, 0xDB
        msr     cpsr_c, #\m
        mrs     r1, spsr
        stmia   r4!, {r13, r14}
        str     r1, [r4], #4
        .endr
        msr     cpsr_c, #0xD1
        ldr     r13, =SP7
        bl      main7                   @ r0: the ARM7 was asleep and goes back to it
        mov     r8, r0
        ldr     r0, =SS7
        add     r4, r0, #60
        .irp    m, 0xD2, 0xD3, 0xD7, 0xDB
        msr     cpsr_c, #\m
        ldmia   r4!, {r13, r14}
        ldr     r1, [r4], #4
        msr     spsr_fsxc, r1
        .endr
        msr     cpsr_c, #0xD1
        add     r10, r0, #32
        ldmia   r10, {r8-r14}^
        nop
        add     r10, r0, #108
        ldmia   r10, {r10-r11}
        mov     lr, r10
        msr     spsr_fsxc, r11
        ldmia   r0, {r0-r7}
        cmp     r8, #0
        beq     2f
        mov     r8, #0x04000000
        mov     r9, #0xC0
        strb    r9, [r8, #0x301]        @ sleep again, until an enabled interrupt or the next frame's trap
        nop
        nop
        add     r8, r8, #0xF00
        ldr     r9, [r8, #0x1C]
        tst     r9, #0x280000           @ the trap (S_TRAP, status bits 20:16) or the cheats': from the top, with everything as it was
        addne   lr, lr, #4
        bne     entry7
2:      movs    pc, lr
        .ltorg
