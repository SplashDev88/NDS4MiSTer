@ SPDX-License-Identifier: GPL-3.0-or-later
@ Private DS test checkpoint. Entered by redirecting an IRQ-vector fetch only
@ during an explicit host request. No extra instruction on the normal IRQ path.
.syntax unified
.arm
.text
.macro call_here target
    mov lr,pc
    b \target
.endm
.macro stage num
    mov r0,#\num
    str r0,[r12]
.endm
.macro peer out
    ldr \out,[r12]
#ifdef ARM9
    and \out,\out,#15
#else
    mov \out,\out,lsr #4
    and \out,\out,#15
#endif
.endm
.macro barrier num
    stage \num
1:
    peer r1
    cmp r1,#\num
    blo 1b
.endm
.macro block real, slot, len
    ldr r0,=\real
    ldr r1,=\slot
    ldr r2,=\len
    call_here .Lcopy
.endm
@ r12 control, r11 IO, r10 private context, r9 command, r8 DTCM, r7 C1.
@ r0-r6 are scratch. The two processors synchronise through the control word.
.Lstart:
    stmdb sp!,{r0-r12,lr}
    mrs r0,spsr
    stmdb sp!,{r0}
#ifdef ARM9
    @ The game's MPU can mark the cartridge address range read-only.
    @ Keep its control word intact in r7. All accesses to the private
    @ window are uncached. Restore the MPU before touching the IRQ frame.
    mrc p15,0,r7,c1,c0,0
    bic r1,r7,#1
    mcr p15,0,r1,c1,c0,0
#endif
    mov r11,#0x04000000
    ldr r12,=0x0d7ffffc
    ldr r1,[r12]
    mov r2,r1,lsr #16
    ldr r3,=0x534c
    cmp r2,r3
    bne .Lreturn
    mov r9,r1,lsr #8
    and r9,r9,#15
    cmp r9,#3
    beq .Lfinish
    cmp r9,#4
    beq .Lreject
    cmp r9,#2
    bne .Lcheck
    tst r1,#0x1000
    beq .Lreject
.Lcheck:
    @ Ignore nested or exceptional IRQs. Wait for VBlank in both IRQ handlers.
    and r0,r0,#31
    cmp r0,#0x10
    cmpne r0,#0x1f
    cmpne r0,#0x13
    bne .Lreturn
    ldr r1,[r11,#0x214]
    ldr r2,[r11,#0x210]
    and r1,r1,r2
    tst r1,#1
    beq .Lreturn
    @ Do not interrupt a cartridge read, save transaction, or an open SPI bus.
    ldr r0,[r11,#0x1a4]
    tst r0,#0x80000000
    bne .Lreturn
    ldr r0,[r11,#0x1a0]
    tst r0,#0xc0
    bne .Lreturn
#ifdef ARM9
    ldr r10,=0x0d500000
    mrc p15,0,r8,c9,c1,0
    cmp r9,#2
    cmpne r9,#8
    bne .Lready
    ldr r0,[r10,#32]
    cmp r0,r7
    ldreq r0,[r10,#36]
    cmpeq r0,r8
    bne .Lreject
    mrc p15,0,r0,c9,c1,1
    ldr r1,[r10,#40]
    cmp r0,r1
    bne .Lreject
#else
    ldr r10,=0x0d510000
#endif
.Lready:
    stage 1
    mov r3,#0x40000
.Lwait:
    ldr r0,[r12]
    mov r1,r0,lsr #8
    and r1,r1,#15
    cmp r1,r9
    bne .Lreject
#ifdef ARM9
    and r0,r0,#15
#else
    mov r0,r0,lsr #4
    and r0,r0,#15
#endif
    cmp r0,#0xe
    bhs .Lreject
    cmp r0,#1
    bhs .Lcommit
    subs r3,r3,#1
    bne .Lwait
.Lreject:
    stage 14
    b .Lreturn
.Lcommit:
    cmp r9,#9
    beq .Lunpack
    @ Imported checkpoints have no FPGA validity bit after a reboot. The
    @ host issues 8 only after matching the file and verifying SDRAM readback.
    @ Keep the same two-party handshake and use the ordinary restore below.
    cmp r9,#8
    moveq r9,#2
    cmp r9,#5
    beq .Lfinish
    cmp r9,#6
    beq .Lprobe
    cmp r9,#1
    cmpne r9,#2
    bne .Lreject
    @ A pending capture invalidates the old slot before writing its body.
    barrier 2
    @ A peer that timed out after our first read is not a participant.
    @ No copy may start unless both IRQ contexts have committed.
    cmp r1,#14
    bhs .Lreject
    cmp r9,#2
    beq .Ldisable
    str sp,[r10]
    @ Save the System/User and SVC register banks, plus the active IRQ frame.
    msr cpsr_c,#0xdf
    mov r0,sp
    mov r1,lr
    msr cpsr_c,#0xd3
    mov r2,sp
    mov r3,lr
    mrs r4,spsr
    msr cpsr_c,#0xd2
    add r5,r10,#4
    stmia r5,{r0-r4}
    ldr r0,[r11,#0x210]
    str r0,[r10,#24]
    ldr r0,[r11,#0x214]
    str r0,[r10,#28]
#ifdef ARM9
    str r7,[r10,#32]
    str r8,[r10,#36]
    mrc p15,0,r0,c9,c1,1
    str r0,[r10,#40]
    ldr r0,[r11,#0x240]
    ldr r1,[r11,#0x244]
    ldr r2,[r11,#0x248]
    add r3,r10,#48
    stmia r3,{r0-r2}
#endif
.Ldisable:
#ifdef ARM9
    @ These registers have real readback on both GPU register shadows.
    @ Preserve the separate engine enable and orientation as well. Do
    @ not read or replay write-only affine registers, triggers or FIFOs.
    add r5,r11,#0x300
    cmp r9,#1
    ldrheq r0,[r5,#4]
    @ Pack DISP3DCNT into the spare upper half of POWCNT1's slot.
    @ Its ARM9 shadow is readable, unlike the GX command ports. Do
    @ not acknowledge overflow flags (bits 12/13) or replay bit 15.
    ldrheq r1,[r11,#0x60]
    biceq r1,r1,#0xb000
    orreq r0,r0,r1,lsl #16
    streq r0,[r10,#0xc0]
    moveq r1,#0
    streq r1,[r10,#0xc4]    @ no stale BLDY if the host cannot export
    ldrne r0,[r10,#0xc0]
    strhne r0,[r5,#4]
    movne r1,r0,lsr #16
    bicne r1,r1,#0xb000
    strhne r1,[r11,#0x60]
    @ Write-only 3D settings are exported alongside the BG offsets.
    @ Never replay an uninitialized mirror or touch geometry FIFO ports.
    cmp r9,#2
    bne .Ldisplay
    ldrb r0,[r10,#0xc6]
    cmp r0,#1
    bne .Ldisplay
    add r4,r10,#0x120
    ldmia r4!,{r0-r3}
    str r0,[r11,#0x330]
    str r1,[r11,#0x334]
    str r2,[r11,#0x338]
    str r3,[r11,#0x33c]
    ldmia r4,{r0,r1}
    str r0,[r11,#0x350]
    str r1,[r11,#0x354]
.Ldisplay:
    mov r4,r11
    add r5,r10,#0xd0
    mov r6,#2
.Lengine:
    cmp r9,#1
    .irp reg,8,12,0x48,0x50,0x6c,0
    ldreq r0,[r4,#\reg]
    streq r0,[r5],#4
    ldrne r0,[r5],#4
    strne r0,[r4,#\reg]
    .endr
    @ The ARM renderer mirrors BLDY at VBlank. The host copies both
    @ coefficients into the ARM9 context before enabling a load.
    cmp r9,#2
    bne .Lnextengine
    ldr r0,[r10,#0xc4]
    cmp r6,#2
    movne r0,r0,lsr #8
    and r0,r0,#31
    strh r0,[r4,#0x54]
    @ BGxHOFS and BGxVOFS also lack guest readback. The renderer
    @ supplies a packed XY word per background in each engine.
    ldrb r0,[r10,#0xc6]
    cmp r0,#1
    bne .Lnextengine
    add r1,r10,#0x100
    cmp r6,#2
    addne r1,r1,#16
    ldmia r1,{r0-r3}
    str r0,[r4,#0x10]
    str r1,[r4,#0x14]
    str r2,[r4,#0x18]
    str r3,[r4,#0x1c]
.Lnextengine:
    add r4,r4,#0x1000
    subs r6,r6,#1
    bne .Lengine
#endif
    @ Copy the DMA descriptions before disabling any repeating channel.
    add r0,r11,#0xb0
    add r1,r10,#0x80
    mov r2,#4
.Lstop:
    ldmia r0,{r3-r5}
    cmp r9,#1
    stmiaeq r1!,{r3-r5}
    tst r5,#0x80000000
    bicne r5,r5,#0x80000000
    strne r5,[r0,#8]
    add r0,r0,#12
    subs r2,r2,#1
    bne .Lstop
#ifdef ARM9
    @ An SD import can interrupt an unrelated 3D scene between a packed
    @ FIFO command word and its parameters. Complete any partial group
    @ with zeros while DMA is off, before the restored stream starts.
    @ Four opcodes x at most 32 words. Further zero words are GX NOPs.
    cmp r9,#2
    bne .Lclean
    ldr r1,[r12]
    and r1,r1,#0xf00
    cmp r1,#0x800
    bne .Lclean
    ldr r1,[r10,#0xc0]
    tst r1,#8
    beq .Lclean
    mov r1,#128
    mov r0,#0
.Lflushgx:
    str r0,[r11,#0x400]
    subs r1,r1,#1
    bne .Lflushgx
.Lclean:
    @ Clean all 4 ways x 32 sets. Do not restore a stale dirty cache line
    @ over restored main RAM. The copy itself uses noncacheable data.
    mov r0,#0
.Lway:
    mcr p15,0,r0,c7,c14,2
    add r0,r0,#32
    tst r0,#0x400
    beq .Lway
    bic r0,r0,#0x400
    adds r0,r0,#0x40000000
    bne .Lway
    mov r0,#0
    mcr p15,0,r0,c7,c10,4
    bic r0,r7,#5
    mcr p15,0,r0,c1,c0,0
    bic r8,r8,#0xff
#else
    @ A save leaves the sound engine running. On restore the voices
    @ belong to the scene we are leaving. They would otherwise keep
    @ fetching samples from the replacement RAM with stale loop and
    @ ADPCM state. Silence the mixer first, then clear only the start
    @ bit of each active voice. Let the game's sequencer start new notes.
    cmp r9,#1
    ldreq r7,[r11,#0x500]
    streq r7,[r10,#0xc0]
    ldrne r7,[r10,#0xc0]
    mov r0,#0
    strb r0,[r11,#0x500]
    beq .Lsound_ready
    add r1,r11,#0x400
    add r2,r11,#0x500
.Lsound_stop:
    ldr r3,[r1]
    tst r3,#0x80000000
    bicne r3,r3,#0x80000000
    strne r3,[r1]
    add r1,r1,#16
    cmp r1,r2
    blo .Lsound_stop
.Lsound_ready:
#endif
    barrier 3
#ifdef ARM9
    cmp r9,#1
    ldreq r0,=0x5285d903
    streq r0,[r10,#0x174]
    block 0x02000000,0x0d000000,0x400000
    stage 4
    @ Expose all nine VRAM banks via LCDC. Let ARM9 access both halves
    @ of the shared WRAM while ARM7 is executing entirely from the BIOS.
    ldr r0,=0x80808080
    str r0,[r11,#0x240]
    mov r1,r0,lsr #8
    str r1,[r11,#0x244]
    mov r1,r0,lsr #16
    add r3,r11,#0x200
    strh r1,[r3,#0x48]
    block 0x03010000,0x0d4e0000,0x8000
    block 0x06800000,0x0d400000,0xa4000
    cmp r9,#1
    ldreq r0,=0x3150475a   @ completed nonzero map (ZGP1)
    streq r0,[r10,#0x170]
    block 0x05000000,0x0d4b0000,0x800
    block 0x07000000,0x0d4b0800,0x800
    stage 5
    add r3,r10,#48
    ldmia r3,{r0-r2}
    str r0,[r11,#0x240]
    str r1,[r11,#0x244]
    add r3,r11,#0x200
    strh r2,[r3,#0x48]
    tst r7,#0x40000
    beq .Lnoitcm
    block 0x00000000,0x0d4c0000,0x8000
.Lnoitcm:
    tst r7,#0x10000
    beq .Lnoldtcm
    mov r0,r8
    ldr r1,=0x0d4c8000
    mov r2,#0x4000
    call_here .Lcopy
.Lnoldtcm:
    mov r0,#0
    mcr p15,0,r0,c7,c10,4
    mcr p15,0,r0,c7,c6,0
    mcr p15,0,r0,c7,c5,0
    @ Keep the window writable until both CPUs have acknowledged.
#else
    block 0x03800000,0x0d4d0000,0x10000
#endif
    barrier 6
    cmp r9,#2
    bne .Lrelease
    add r5,r10,#4
    ldmia r5,{r0-r4}
    msr cpsr_c,#0xdf
    mov sp,r0
    mov lr,r1
    msr cpsr_c,#0xd3
    mov sp,r2
    mov lr,r3
    msr spsr_fsxc,r4
    msr cpsr_c,#0xd2
    ldr sp,[r10]
    ldr r0,[r10,#24]
    str r0,[r11,#0x210]
.Lrelease:
    @ Re-enter the saved VBlank interrupt with both CPUs prepared.
    barrier 7
    @ Do not hang a guest with the display stopped on another line.
    mov r3,#0x10000
.Lsync:
    ldr r0,[r11,#4]
    mov r0,r0,lsr #16
    cmp r0,#193
    beq .Lsynced
    subs r3,r3,#1
    bne .Lsync
.Lsynced:
    ldr r0,[r10,#28]
    mvn r0,r0
    str r0,[r11,#0x214]
    add r0,r11,#0xb0
    add r1,r10,#0x80
    mov r2,#4
.Lresume:
    ldmia r1!,{r3-r5}
    stmia r0!,{r3-r5}
    subs r2,r2,#1
    bne .Lresume
#ifndef ARM9
    @ Restore both the saved gain and the master routing/enable bits.
    str r7,[r11,#0x500]
#endif
.Lfinish:
    stage 10
.Lreturn:
#ifdef ARM9
    mcr p15,0,r7,c1,c0,0
#endif
    ldmia sp!,{r0}
    msr spsr_fsxc,r0
    ldmia sp!,{r0-r12,lr}
#ifdef ARM9
    b .Lstart-0x148
#else
    b .Lstart+0x1790
#endif
@ The caller never keeps a return address on the RAM being restored.
.Lcopy:
#ifdef ARM9
    cmp r9,#1
    bne .Lnormal
    ldr r3,=0x0d4a4000
    cmp r1,r3
    blo .Lsparse
.Lnormal:
#endif
    cmp r9,#2
    moveq r3,r0
    moveq r0,r1
    moveq r1,r3
.Lstream:
    ldmia r0!,{r3-r6}
    stmia r1!,{r3-r6}
    subs r2,r2,#16
    bne .Lstream
    bx lr
#ifdef ARM9
.Lsparse:
    @ Capture every byte for the fast in-memory slot. Along the way flag
    @ nonempty 1 KiB pages of main RAM and VRAM in ARM9 scratch space.
    @ These blocks start on 32 KiB boundaries. Never use for restore.
    mov r10,#0
    mov r11,#0
.Lgroup:
    .rept 4
    ldmia r0!,{r3-r6}
    stmia r1!,{r3-r6}
    orr r3,r3,r4
    orr r5,r5,r6
    orr r3,r3,r5
    orr r11,r11,r3
    .endr
    sub r2,r2,#64
    tst r1,#0x3c0
    bne .Lgroup
    cmp r11,#1
    adc r10,r10,r10
    mov r11,#0
    tst r1,#0x7c00
    beq .Lmask
    cmp r2,#0
    bne .Lgroup
    mov r10,r10,lsl #16    @ VRAM ends with a half group
.Lmask:
    sub r6,r1,#0x0d000000
    sub r6,r6,#1
    mov r6,r6,lsr #15
    ldr r4,=0x0d500180
    str r10,[r4,r6,lsl #2]
    ldr r3,[r4,#-12]
    eor r3,r10,r3,ror #5
    str r3,[r4,#-12]
    mov r10,#0
    cmp r2,#0
    bne .Lgroup
    ldr r10,=0x0d500000
    mov r11,#0x04000000
    bx lr
#endif
.Lprobe:
    @ Scratch round trip before using the slot on a new board.
    ldr r1,=0x0d7f0040
#ifndef ARM9
    add r1,r1,#4
#endif
    str r10,[r1]
    ldr r0,[r1]
    cmp r0,r10
    bne .Lreject
    b .Lfinish
@ Command 9 only expands an upload into checkpoint SDRAM. Neither CPU
@ touches live game memory or DMA. The host must request restore separately.
.Lunpack:
    barrier 2
    cmp r1,#14
    bhs .Lreject
#ifdef ARM9
.Lwait_unpack:
    peer r1
    cmp r1,#10
    blo .Lwait_unpack
    cmp r1,#10
    bne .Lreject
    b .Lfinish
#else
    ldr r11,=0x0d7ff000
    ldr r0,[r11]
    tst r0,#3
    bne .Lreject
    ldr r2,=0x0d200000
    cmp r0,r2
    blo .Lreject
    @ A checked prefix may already be in place. Never let the prefix
    @ overlap the uploaded stream. The final hash still covers every byte.
    ldr r1,[r11,#8]
    tst r1,#3
    bne .Lreject
    ldr r10,=0x00510400
    cmp r1,r10
    bhs .Lreject
    add r1,r1,#0x0d000000
    cmp r1,r0
    bhi .Lreject
    add r10,r10,#0x0d000000
    @ Each control word specifies length in words and backward distance.
    @ A zero distance denotes a literal run. Only aligned words cross this bus.
.Lrun:
    cmp r0,r11
    bhs .Lreject
    ldr r2,[r0],#4
    mov r3,r2,lsr #16
    cmp r3,#0
    beq .Lreject
    add r4,r1,r3,lsl #2
    cmp r4,r10
    bhi .Lreject
    mov r2,r2,lsl #16
    movs r2,r2,lsr #14
    bne .Lmatch
    mov r2,r0
    add r0,r0,r3,lsl #2
    cmp r0,r11
    bhi .Lreject
    b .Lcopy_run
.Lmatch:
    sub r2,r1,r2
    cmp r2,#0x0d000000
    blo .Lreject
    cmp r4,r0
    bhi .Lreject
    sub r5,r1,r2
    cmp r5,#16
    blo .Lrepeat_word
.Lcopy_run:
    cmp r3,#4
    blo .Lrepeat_word
    ldmia r2!,{r5-r8}
    stmia r1!,{r5-r8}
    sub r3,r3,#4
    cmp r3,#0
    bne .Lcopy_run
    b .Lrun_end
.Lrepeat_word:
    ldr r5,[r2],#4
    str r5,[r1],#4
    subs r3,r3,#1
    bne .Lrepeat_word
.Lrun_end:
    cmp r1,r10
    blo .Lrun
    cmp r0,r11
    bne .Lreject

    @ XXH32(seed=0), full multiples of 16. Read the *expanded* SDRAM,
    @ including every restored CPU, DMA, display and memory word.
    stage 3
    mov r0,#0x0d000000
    ldr r1,=0x0d510400
    ldr r2,=0x85ebca77
    ldr r11,=0x9e3779b1
    add r7,r11,r2
    mov r8,r2
    mov r9,#0
    rsb r10,r11,#0
.Lhash:
    ldmia r0!,{r3-r6}
    mla lr,r2,r3,r7
    mov lr,lr,ror #19
    mul r7,r11,lr
    mla lr,r2,r4,r8
    mov lr,lr,ror #19
    mul r8,r11,lr
    mla lr,r2,r5,r9
    mov lr,lr,ror #19
    mul r9,r11,lr
    mla lr,r2,r6,r10
    mov lr,lr,ror #19
    mul r10,r11,lr
    cmp r0,r1
    blo .Lhash
    mov r3,r7,ror #31
    add r3,r3,r8,ror #25
    add r3,r3,r9,ror #20
    add r3,r3,r10,ror #14
    ldr r4,=0x00510400
    add r3,r3,r4
    eor r3,r3,r3,lsr #15
    mul r4,r2,r3
    eor r4,r4,r4,lsr #13
    ldr r5,=0xc2b2ae3d
    mul r3,r5,r4
    eor r3,r3,r3,lsr #16
    ldr r0,=0x0d7ff000
    ldr r1,[r0,#4]
    cmp r3,r1
    bne .Lreject
    b .Lfinish
#endif
.ltorg
