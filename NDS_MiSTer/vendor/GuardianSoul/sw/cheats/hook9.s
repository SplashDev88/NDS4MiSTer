@ The boot program's call (sw/boot/boot9.s, 7:), at 0xFFFF7200 in the save states' window, whose image (sw/savestate/ss.bin) has
@ room there: the cheat program's page of SDRAM as VRAM bank C (nds_ss: page 7, the SRAM at 0x03800000), its header looked for
@ and called. r9 0x04000F00, r10 0x04000000; r3 and r12 stay
        .syntax unified
        .arm
        .section .text.hook9, "ax"
        .global hook9
hook9:
        mov     r4, lr
        mov     r0, #0x80
        strb    r0, [r10, #0x242]       @ VRAMCNT_C: the LCDC view
        mov     r0, #0x78
        bl      1f
        ldr     r0, [r1], #4
        ldr     r2, =0x43683752         @ entry9.s
        cmp     r0, r2
        moveq   lr, pc
        bxeq    r1
        mov     r0, #0
        bl      1f
        strb    r0, [r10, #0x242]       @ as after reset
        bx      r4
        @ as ss9.c page(): writes drained, then no line of the old page kept
1:      ldr     r1, =0x06843FC0
        ldr     r2, [r1, #-0xC0]
        ldr     r2, [r1]
        strb    r0, [r9, #0x1C]
        ldr     r2, [r1, #-0xC0]
        ldr     r2, [r1]
        bx      lr
        .ltorg
