@ SPDX-License-Identifier: GPL-3.0-or-later
@ Standalone DS homebrew. Use only with the disposable NDS_AutoProbe save.
@ The ARM9 reads and writes a two-byte-address EEPROM through AUXSPI.
.syntax unified
.cpu arm946e-s
.arm
.text
start:
    msr cpsr_c, #0x9f
    mov r10, #0x04000000
    add r11, r10, #0x1a0        @ AUXSPICNT
    add r1, r10, #0x200
    ldrh r0, [r1, #4]
    bic r0, r0, #0x800          @ ARM9 takes ownership of the cartridge
    strh r0, [r1, #4]
    mov r0, #0x81
    strb r0, [r10, #0x240]
    mov r0, #0x84
    strb r0, [r10, #0x242]
    mov r1, r10
    bl bitmap
    add r1, r10, #0x1000
    bl bitmap
    mov r7, #0                  @ 0 at power-up, 1/2 for read-after-write
scan:
    mov r9, #0                  @ sector number
read_sector:
    mov r0, #3
    bl address
    mov r5, #0
    mov r12, #4
read_byte:
    mov r0, #0
    bl stream_byte
    mov r5, r5, lsr #8
    orr r5, r5, r0, lsl #24
    subs r12, r12, #1
    bne read_byte
    cmp r9, #0
    bne check
    @ Determine the generation from the first marker. All sixteen
    @ markers must agree before the program offers or performs a write.
    mvn r6, #0
    mov r8, #0
    cmp r5, r6
    beq check
    ldr r6, =0x1053444e
    mov r8, #1
    cmp r5, r6
    beq check
    ldr r6, =0x2053444e
    mov r8, #2
check:
    cmp r5, r6
    bne fail
    cmp r8, #0
    addne r6, r6, #0x01000000
    add r9, r9, #1
    cmp r9, #16
    bne read_sector
    cmp r7, #0
    bne verify
    cmp r8, #0
    beq first_write
    cmp r8, #2
    beq loaded_two
    ldr r0, =0x03e0             @ green, first generation loaded at boot
    bl paint
wait_release:
    ldr r0, [r10, #0x130]
    tst r0, #1
    beq wait_release
wait_a:
    ldr r0, [r10, #0x130]
    tst r0, #1
    bne wait_a
    mov r7, #2
    ldr r6, =0x2053444e
    b write_all
first_write:
    mov r7, #1
    ldr r6, =0x1053444e
write_all:
    mov r9, #0
write_sector:
    mov r0, #6                  @ WREN
    bl last_byte
    mov r0, #2                  @ WRITE
    bl address
    mov r5, r6
    mov r12, #4
write_byte:
    and r0, r5, #255
    bl stream_byte
    mov r5, r5, lsr #8
    subs r12, r12, #1
    bne write_byte
    @ Poll the EEPROM status with a bounded timeout.
    mov r12, #256
ready:
    mov r0, #5
    bl held_byte
    mov r0, #0
    bl last_byte
    tst r0, #1
    beq next_sector
    subs r12, r12, #1
    bne ready
    b fail
next_sector:
    add r6, r6, #0x01000000
    add r9, r9, #1
    cmp r9, #16
    bne write_sector
    b scan
loaded_two:
    ldr r0, =0x7fe0             @ cyan, second generation loaded at boot
    b finish
verify:
    cmp r7, r8
    bne fail
    cmp r7, #1
    ldreq r0, =0x01df           @ orange, first write read back over SPI
    ldrne r0, =0x7c00           @ blue, second write read back over SPI
    b finish
fail:
    mov r8, #0
    mov r0, #31                 @ red, invalid marker or SPI failure
finish:
    bl paint
stop:
    b stop
address:
    mov r4, lr
    bl held_byte
    mov r0, r9, lsl #1
    add r0, r0, #1             @ high byte of sector * 512 + 508
    bl held_byte
    mov r0, #252
    bl held_byte
    bx r4
held_byte:
    ldr r1, =0xa040
    b transfer
stream_byte:
    cmp r12, #1
    bne held_byte
last_byte:
    ldr r1, =0xa000
transfer:
    strh r1, [r11]
    strb r0, [r11, #2]
    mov r2, #4096
busy:
    ldrh r1, [r11]
    tst r1, #0x80
    beq done
    subs r2, r2, #1
    bne busy
    b fail
done:
    ldrb r0, [r11, #2]
    bx lr
bitmap:
    ldr r0, =0x4084             @ direct-color BG2
    strh r0, [r1, #12]
    mov r0, #256
    strh r0, [r1, #32]
    strh r0, [r1, #38]
    mov r0, #0
    str r0, [r1, #40]
    str r0, [r1, #44]
    ldr r0, =0x10405
    str r0, [r1]
    bx lr
paint:
    mov r1, #0x05000000
    strh r0, [r1]
    add r1, r1, #0x400
    strh r0, [r1]
    @ White bars on both panels indicate generation 1 or 2.
    ldr r0, =0x0600a0a0
    mov r1, r8
    mvn r2, #0
    cmp r1, #0
    bxeq lr
bar:
    mov r3, #32
row:
    mov r4, #16
    add r5, r0, #0x200000
pixel:
    strh r2, [r0], #2
    strh r2, [r5], #2
    subs r4, r4, #1
    bne pixel
    add r0, r0, #480
    subs r3, r3, #1
    bne row
    sub r0, r0, #16384
    add r0, r0, #160
    subs r1, r1, #1
    bne bar
    bx lr
.ltorg
