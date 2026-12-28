@ Direct-boot program, ARM9 half (docs/phase2-integration.md, "Boot").
@ Runs from the boot ROM at 0xFFFF8000 (the ARM9's view of rtl/ds's boot
@ RAM); the ARM7 half (boot7.s) runs from the same ROM at 0x00008000.
@ Together they leave the machine as melonDS's NDS::SetupDirectBoot does:
@   ARM9: CP15 (MPU regions, TCMs) as melonDS writes them, WRAMCNT = 3,
@         the cart header (0x170 bytes) at 0x027FFE00, chip ID and header
@         CRCs at 0x027FF800/0x027FFC00, the ARM9 binary at its RAM address,
@         EXMEMCNT = 0xE880 (card and GBA slot to the ARM7), POSTFLG = 1,
@         POWCNT1 = 0x820F
@   ARM7: secure area KEY1 decryption (only if the dump has it encrypted),
@         firmware header fields and user settings at 0x027FF864..0x027FFCEF,
@         touch calibration for nds_spi, BIOSPROT = 0x1204, POSTFLG,
@         POWCNT2 = 1, RCNT, AUXSPICNT, SOUNDBIAS, the ARM7 binary
@ then both start their entry points in SVC mode with melonDS's r12/r13/r14
@ and IRQ-mode r13, all other registers zero.
@ Handshake through the core's scratch register (0x04000F04): the ARM9
@ writes 1 (+ 0x100 if the secure area is encrypted) when the ARM7 may go,
@ the ARM7 writes 2 when it is done, the ARM9 answers 3 and both jump.
@ Position independent (the two CPUs see the ROM at different addresses).

        .syntax unified
        .arm
        .section .text.vectors, "ax"
        .global _start
_start:
        b       arm9_main               @ 0xFFFF8000: ARM9 reset
        b       arm7_main               @ 0x00008004: ARM7 reset

        .text
        .align  2
        .global arm9_main
arm9_main:
        b       import9                 @ a state import (simulation; import.s) or on
        .global arm9_boot
arm9_boot:
        @ ---- CP15 as melonDS's direct boot leaves it
        ldr     r0, =0x00052078
        mcr     p15, 0, r0, c1, c0, 0
        mov     r10, #0x04000000        @ I/O
        add     r9, r10, #0xF00         @ core registers
        bl      regclr                  @ (boot7.s; r0 = 0)
        @ both caches empty: after the DS switched itself off (core_top_ds
        @ PWR_RESTART) their tags are the last run's (power-up: all invalid)
        mcr     p15, 0, r0, c7, c5, 0
        mcr     p15, 0, r0, c7, c6, 0
        @ the copies of the registers that can't be read back (nds_fabric ss_keep: SRAM bytes 0x20000-0x23FFF, both CPUs')
        @ are 0 as the registers are: a save state writes a copy into its register, also one this run never wrote (the last
        @ run's value after a switch-off, chance after power-up). Save mode shows the ARM9 the SRAM at 0x03800000
        mov     r1, #8                  @ (nds_ss: save mode on)
        strb    r1, [r9, #0x1C]
        ldr     r1, =0x03820000
        add     r2, r1, #0x4000
        bl      regclr1                 @ (r0 = 0)
        strb    r0, [r9, #0x1C]
        @ the 2D engines' registers kept in a RAM (nds_disp AR_RAM: DISPCNT, BGnCNT, WININ/OUT, BLDCNT to BLDY,
        @ MASTER_BRIGHT): the last run's picture mode came back with POWCNT1 below. An engine takes them only while it is powered
        @ (POWCNT1 bits 1 and 9; the LCDs stay off)
        ldr     r1, =0x0202
        str     r1, [r10, #0x304]
        mov     r1, r10
        add     r2, r1, #0x58
        bl      regclr1
        str     r0, [r1, #0x14]         @ 0x6C
        add     r1, r10, #0x1000
        add     r2, r1, #0x58
        bl      regclr1
        str     r0, [r1, #0x14]         @ 0x106C
        str     r0, [r10, #0x304]
        ldr     r1, =0x7FFF             @ DISP_1DOT_DEPTH's is 0x7FFF after a reset
        add     r2, r10, #0x600
        strh    r1, [r2, #0x10]
        mov     r0, #0x42
        mcr     p15, 0, r0, c2, c0, 0
        mcr     p15, 0, r0, c2, c0, 1
        mov     r0, #0x02
        mcr     p15, 0, r0, c3, c0, 0
        ldr     r0, =0x15111011
        mcr     p15, 0, r0, c5, c0, 2
        ldr     r0, =0x05100011
        mcr     p15, 0, r0, c5, c0, 3
        ldr     r0, =0x04000033
        mcr     p15, 0, r0, c6, c0, 0
        ldr     r0, =0x0200002B
        mcr     p15, 0, r0, c6, c1, 0
        mov     r0, #0
        mcr     p15, 0, r0, c6, c2, 0
        ldr     r0, =0x08000035
        mcr     p15, 0, r0, c6, c3, 0
        ldr     r0, =0x0300001B
        mcr     p15, 0, r0, c6, c4, 0
        mov     r0, #0
        mcr     p15, 0, r0, c6, c5, 0
        ldr     r0, =0xFFFF001D
        mcr     p15, 0, r0, c6, c6, 0
        ldr     r0, =0x027FF017
        mcr     p15, 0, r0, c6, c7, 0
        ldr     r0, =0x0300000A
        mcr     p15, 0, r0, c9, c1, 0
        mov     r0, #0x20
        mcr     p15, 0, r0, c9, c1, 1

        @ ---- main RAM and VRAM cleared, as melonDS's reset leaves them (the
        @ Pocket's PSRAM and SDRAM power up with random contents; games read
        @ memory they never wrote). The ARM7 waits for the go below. Core
        @ register 0xF18 bit 0 says whether they need it (0 in the simulation,
        @ whose models start zeroed).
        ldr     r0, [r9, #0x18]
        tst     r0, #1
        beq     3f
        mov     r1, #0
        mov     r2, #0
        mov     r3, #0
        mov     r4, #0
        mov     r5, #0
        mov     r6, #0
        mov     r7, #0
        mov     r8, #0
        mov     r0, #0x02000000
        add     r11, r0, #0x00400000
1:      stmia   r0!, {r1-r8}
        cmp     r0, r11
        blo     1b
        add     r11, r10, #0x240        @ VRAMCNT A-I: all banks to the LCDC view
        ldr     r12, =0x80808080
        str     r12, [r11, #0]
        strh    r12, [r11, #4]
        strb    r12, [r11, #6]
        strh    r12, [r11, #8]
        mov     r0, #0x06800000
        add     r12, r0, #0x000A4000    @ 656 KiB
2:      stmia   r0!, {r1-r8}
        cmp     r0, r12
        blo     2b
        str     r1, [r11, #0]           @ VRAMCNT A-I back to 0
        strh    r1, [r11, #4]
        strb    r1, [r11, #6]
        strh    r1, [r11, #8]
3:
        mov     r0, #3                  @ WRAMCNT: all shared WRAM to the ARM7
        strb    r0, [r10, #0x247]
        mov     r0, #1                  @ BOOTCTL: raw card reads
        str     r0, [r9]

        @ ---- header: 0x170 bytes to 0x027FFE00
        ldr     r12, =0x027FFE00
        mov     r0, #0
        mov     r1, r12
        mov     r2, #0x170
        bl      cardread
        @ BOOTCTL: raw reads (bit 0), infrared cart (bit 1: gamecode 'I...'),
        @ DSi-enhanced cart (bit 7: unit code bit 1, the chip ID's bit 30),
        @ save type in bits 6:4 (melonDS SaveMemType): none for homebrew
        @ (ARM9 binary below 0x4000), else (docs/saves.md) the ROM tables'
        @ type, else melonDS's game list (savelist, tools/ds/savelist.py),
        @ else the loaded .sav's size, else EEPROM 8 KiB (melonDS's default).
        @ 0xF1C from the shell: [7] tables valid, [6:4] tables type, [3] size
        @ valid, [2:0] size type
        mov     r3, #1
        ldrb    r0, [r12, #0x0C]
        cmp     r0, #'I'
        orreq   r3, r3, #2
        ldrb    r0, [r12, #0x12]
        tst     r0, #2
        orrne   r3, r3, #0x80
        ldr     r0, [r12, #0x20]
        cmp     r0, #0x4000
        blo     7f
        ldr     r7, [r12, #0x0C]        @ the gamecode
        mov     r2, #2
        ldr     r4, [r9, #0x1C]
        tst     r4, #0x80
        movne   r2, r4, lsr #4
        andne   r2, r2, #7
        bne     6f
        ldr     r11, savelist_off       @ PC-relative: the boot ROM runs at 0xFFFF8000, linked at 0
savelist_pc:
        add     r11, pc, r11
        @ the exceptions: whole gamecodes, the type in bit 7 of bytes 1-3
        ldr     r5, [r11]
        add     r1, r11, #32
        ldr     r8, =0x80808080
11:     subs    r5, r5, #1
        bmi     12f
        ldr     r0, [r1], #4
        bic     r6, r0, r8
        cmp     r6, r7
        bne     11b
        mov     r2, r0, lsr #15
        and     r2, r2, #1
        mov     r6, r0, lsr #22
        and     r6, r6, #2
        orr     r2, r2, r6
        mov     r6, r0, lsr #29
        and     r6, r6, #4
        orr     r2, r2, r6
        b       6f
        @ the three-letter prefixes: r1 the bitmap, bit (L * 36 + c1) * 36 + c2
12:     ldr     r5, [r11, #4]           @ the letters
        and     r0, r7, #0xFF
        add     r6, r11, #16
        mov     r8, #0
13:     cmp     r8, r5
        beq     19f
        ldrb    r2, [r6, r8]
        cmp     r2, r0
        addne   r8, r8, #1
        bne     13b
        mov     r6, #36
        mov     r0, r7, lsr #8
        and     r0, r0, #0xFF
        sub     r0, r0, #'0'
        cmp     r0, #10
        blo     14f
        sub     r0, r0, #7              @ 'A'-'Z': 10-35
        cmp     r0, #10
        blo     19f
        cmp     r0, #36
        bhs     19f
14:     mla     r8, r6, r8, r0
        mov     r0, r7, lsr #16
        and     r0, r0, #0xFF
        sub     r0, r0, #'0'
        cmp     r0, #10
        blo     15f
        sub     r0, r0, #7
        cmp     r0, #10
        blo     19f
        cmp     r0, #36
        bhs     19f
15:     mla     r7, r6, r8, r0          @ the bit
        @ the types follow the bitmap (162 bytes a letter), 2 bits each, 4 for
        @ a rare one: r6 their start, r5 the bit position, r8 the bitmap's
        mov     r0, #162
        mul     r0, r5, r0
        add     r6, r1, r0
        mov     r5, #0
        mov     r8, #0
16:     ldrb    r0, [r1, r8, lsr #3]
        and     r2, r8, #7
        mov     r0, r0, lsr r2
        cmp     r8, r7
        beq     17f
        tst     r0, #1
        beq     18f
        ldrb    r0, [r6, r5, lsr #3]
        and     r2, r5, #7
        mov     r0, r0, lsr r2
        and     r0, r0, #3
        cmp     r0, #3
        addeq   r5, r5, #2
        add     r5, r5, #2
18:     add     r8, r8, #1
        b       16b
17:     tst     r0, #1
        beq     20f
        ldrb    r0, [r6, r5, lsr #3]
        and     r2, r5, #7
        mov     r0, r0, lsr r2
        and     r0, r0, #3
        cmp     r0, #3
        bne     10f
        add     r5, r5, #2
        ldrb    r0, [r6, r5, lsr #3]
        and     r2, r5, #7
        mov     r0, r0, lsr r2
        and     r0, r0, #3
        add     r0, r0, #4
10:     add     r0, r0, r11
        ldrb    r2, [r0, #8]
        b       6f
20:     mov     r2, #2                  @ a letter of the list but no type: EEPROM 8 KiB, whatever the .sav's size (flash
        and     r0, r4, #0x0F           @ carts pad it to 512 KiB, which read as a FLASH chip before); 64 KiB, the same
        cmp     r0, #0x0B               @ commands, stays
        moveq   r2, #3
        b       6f
19:     mov     r2, #2                  @ not listed
8:      tst     r4, #0x08
        andne   r2, r4, #7
6:      orr     r3, r3, r2, lsl #4
7:      bl      _start - 0xE00          @ 0xFFFF7200: sw/cheats/hook9.s, in the save states' window (r0-r2, r4)
        ldr     r0, [r9, #0x18]         @ 0xF18 bit 1: the firmware start-up, Core Setting "Skip Firmware" Off
        tst     r0, #2
        bne     fwboot9
        str     r3, [r9]

        @ ---- chip ID
        mov     r0, #0xB8
        str     r0, [r10, #0x1A8]
        mov     r0, #0
        str     r0, [r10, #0x1AC]
        ldr     r0, =0xA7000000
        str     r0, [r10, #0x1A4]
        add     r8, r10, #0x00100000
1:      ldr     r0, [r10, #0x1A4]
        tst     r0, #0x00800000
        beq     1b
        ldr     r11, [r8, #0x10]
2:      ldr     r0, [r10, #0x1A4]
        tst     r0, #0x80000000
        bne     2b

        @ ---- IDs and CRCs (melonDS order of values)
        ldr     r0, =0x027FF800
        str     r11, [r0]
        str     r11, [r0, #4]
        add     r1, r12, #0x100
        ldrh    r1, [r1, #0x5E]         @ header CRC16 (0x15E)
        strh    r1, [r0, #8]
        ldrh    r2, [r12, #0x6C]        @ secure area CRC16
        strh    r2, [r0, #0x0A]
        ldr     r3, =0x5835
        strh    r3, [r0, #0x50]
        add     r0, r0, #0x400          @ 0x027FFC00
        str     r11, [r0]
        str     r11, [r0, #4]
        strh    r1, [r0, #8]
        strh    r2, [r0, #0x0A]
        strh    r3, [r0, #0x10]
        ldr     r1, =0xFFFF
        strh    r1, [r0, #0x30]
        mov     r1, #1
        strh    r1, [r0, #0x40]

        @ ---- ARM9 binary
        ldr     r0, [r12, #0x20]        @ ROM offset
        ldr     r1, [r12, #0x28]        @ RAM address
        ldr     r2, [r12, #0x2C]        @ size
        add     r2, r2, #3
        bic     r2, r2, #3
        bl      cardread
        @ secure area: encrypted if it doesn't start with melonDS's
        @ decrypted marker (0xE7FFDEFF; decrypted dumps already have it)
        mov     r4, #0
        ldr     r0, [r12, #0x20]
        cmp     r0, #0x4000
        blo     3f
        cmp     r0, #0x8000
        bhs     3f
        ldr     r1, [r12, #0x28]
        ldr     r1, [r1]
        ldr     r2, =0xE7FFDEFF
        cmp     r1, r2
        movne   r4, #0x100
3:
        @ ---- hand the card and GBA slot to the ARM7, power, POSTFLG
        add     r1, r10, #0x200
        ldr     r0, =0xE880
        strh    r0, [r1, #0x04]         @ EXMEMCNT
        add     r1, r10, #0x300
        mov     r0, #1
        strb    r0, [r1]                @ POSTFLG
        ldr     r0, =0x820F
        strh    r0, [r1, #0x04]         @ POWCNT1

        orr     r0, r4, #1              @ ARM7: go
        str     r0, [r9, #4]
4:      ldr     r0, [r9, #4]
        cmp     r0, #2
        bne     4b
        mov     r0, #3
        str     r0, [r9, #4]

        @ ---- registers and jump (SVC mode, IRQs off, as after reset)
        ldr     r12, [r12, #0x24]       @ entry point
        msr     cpsr_c, #0xD2           @ IRQ mode
        ldr     sp, =0x03003F80
        msr     cpsr_c, #0xDF           @ System (= user) mode: melonDS's R_SVC[0]
        ldr     sp, =0x03003FC0
        mov     lr, #0
        msr     cpsr_c, #0xD3           @ SVC mode
        ldr     sp, =0x03002F7C
        b       startprog               @ (boot7.s)
        .ltorg

@ ---- The firmware start-up (docs/results/fw-boot-20261219): main RAM and VRAM cleared and the save type in BOOTCTL as
@ above, then the DS's own start: both CPUs at their BIOS reset vectors in the state reset leaves (POSTFLG 0, so
@ the BIOS loads the firmware, which shows Health and Safety and the menu; the menu starts the card). BOOTCTL
@ bit 8: the card's commands before KEY1's data mode are SERV's to answer (nds_cart KEY1, sw/scpu/cache.c card());
@ raw reads off. The ARM7 gets go | 0x200 and only sets the clock (boot7.s)
fwboot9:
        mov     r11, r3
        mov     r0, #0x80
        strb    r0, [r10, #0x242]       @ VRAMCNT_C: the LCDC view
        ldr     r0, [r12, #0x20]        @ the secure area as the ROM has it, to bank C + 0x2000 (boot7.s fwboot7)
        ldr     r1, =0x06842000
        mov     r2, #0x800
        bl      cardread
        bic     r3, r11, #1
        orr     r3, r3, #0x100
        str     r3, [r9]
        mov     r0, #0xF0               @ SERV: the ARM7 BIOS's KEY1 table into bank C (cache.c card(); the ARM7 cannot
        str     r0, [r10, #0x1A8]       @ read its BIOS from outside it, nds_arm7_port), a command without data
        mov     r0, #0xA0000000
        str     r0, [r10, #0x1A4]
2:      ldr     r0, [r10, #0x1A4]
        tst     r0, #0x80000000
        bne     2b
        mov     r0, #0x82
        strb    r0, [r10, #0x242]       @ VRAMCNT_C: the ARM7's 0x06000000, for its KEY1 keys (key1.s key1_fw)
        mov     r0, #0
        strb    r0, [r10, #0x247]       @ WRAMCNT 0, as after reset
        ldr     r0, =0x201              @ ARM7: go, to its BIOS
        str     r0, [r9, #4]
1:      ldr     r0, [r9, #4]
        cmp     r0, #2
        bne     1b
        mov     r0, #0
        strb    r0, [r10, #0x242]       @ VRAMCNT_C 0, as after reset
        mov     r0, #3
        str     r0, [r9, #4]
        ldr     r0, =0x2078             @ CP15 as after reset (melonDS CP15Reset): MPU, caches, TCMs off, vectors high
        mcr     p15, 0, r0, c1, c0, 0
        mov     r0, #0
        mcr     p15, 0, r0, c9, c1, 0
        mcr     p15, 0, r0, c9, c1, 1
        mcr     p15, 0, r0, c2, c0, 0
        mcr     p15, 0, r0, c2, c0, 1
        mcr     p15, 0, r0, c3, c0, 0
        msr     cpsr_c, #0xD3           @ SVC mode, IRQs and FIQs off
        msr     cpsr_f, #0
        ldr     r0, =0xFFFF0000         @ the ARM9 BIOS's reset vector
        bx      r0
        .ltorg

savelist_off:
        .word   savelist - (savelist_pc + 8)
