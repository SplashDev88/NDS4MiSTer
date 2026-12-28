@ The ARM9's half (docs/state-import.md): the FIQ vector comes here. The game's protection unit allows no data access in the
@ window, so the caches are cleaned and both are off before the first one.
        .syntax unified
        .arm
        .section .text.entry9, "ax"
        .global entry9
        .equ    SS9, 0xFFFF6E00
        .equ    SP9, 0xFFFF7C00
entry9:
        mrc     p15, 0, r9, c1, c0, 0
        mov     r10, #0                 @ clean and invalidate the data cache, every set and way
1:      orr     r11, r10, #0
2:      mcr     p15, 0, r11, c7, c14, 2
        add     r11, r11, #0x40000000
        tst     r11, #0xC0000000
        bne     2b
        add     r10, r10, #32
        cmp     r10, #1024
        bne     1b
        mov     r10, #0
        mcr     p15, 0, r10, c7, c10, 4
        bic     r11, r9, #0x1000
        bic     r11, r11, #0x5
        mcr     p15, 0, r11, c1, c0, 0
        mcr     p15, 0, r10, c7, c5, 0
        ldr     r13, =SS9
        stmia   r13, {r0-r7}
        add     r10, r13, #32
        stmia   r10, {r8-r14}^          @ the user bank
        nop
        mov     r0, r13
        sub     r1, lr, #4
        mrs     r2, spsr
        mov     r3, r9
        add     r4, r0, #108
        stmia   r4, {r1-r3}
        add     r4, r0, #60
        .irp    m, 0xD2, 0xD3, 0xD7, 0xDB
        msr     cpsr_c, #\m
        mrs     r1, spsr
        stmia   r4!, {r13, r14}
        str     r1, [r4], #4
        .endr
        msr     cpsr_c, #0xD1
        ldr     r13, =SP9
        bl      main9                   @ r0: the last write to the control register (done), or 0: the DS goes on as it was
        mov     r8, r0
        ldr     r0, =SS9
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
        ldmia   r10, {r10-r12}          @ pc, cpsr, control
        mov     lr, r10
        msr     spsr_fsxc, r11
        mov     r10, #0
        mcr     p15, 0, r10, c7, c5, 0
        mcr     p15, 0, r10, c7, c6, 0
        ldr     r9, =0x04000F1C
        ldr     r13, [r0, #240]         @ struct ss, slept
        ldmia   r0, {r0-r7}
        cmp     r8, #0
        strne   r8, [r9]
        .ifndef SS_HOLD_MUT             @ (mutant: the ARM9 goes on at once, as before)
        @ A game that slept: the ARM9 stands still for one more frame while the ARM7 wakes. On a DS the sleep stops both CPUs; here the
        @ ARM9 went on from the ARM7's sleep to the trap, up to a frame, of a wait the game made longer than the ARM7's way back
        @ (the SDK's PM_GoSleepMode: 50 ms). Registers only: the window's data has gone with the write above
        cmpne   r13, #0
        beq     5f
        mov     r9, #0x04000000
        ldrh    r8, [r9, #6]            @ VCOUNT
3:      ldrh    r11, [r9, #6]
        cmp     r11, r8
        beq     3b
4:      ldrh    r11, [r9, #6]
        cmp     r11, r8
        bne     4b
5:
        .endif
        mcr     p15, 0, r10, c7, c10, 4
        mcr     p15, 0, r12, c1, c0, 0
        movs    pc, lr
        .ltorg
