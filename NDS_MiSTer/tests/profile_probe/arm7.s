@ SPDX-License-Identifier: GPL-3.0-or-later
@ For an isolated settings disk and generated firmware only.
@ Check the boot copy, firmware SPI, RTC serial writes and cold restore.
.syntax unified
.cpu arm7tdmi
.arm
.text
start:
    msr cpsr_c, #0xdf
    ldr sp, =0x0380f000
    mov r10, #0x04000000
    add r11, r10, #0x100
    ldr r8, =0x03804000          @ local copy of flash settings
    ldr r9, =0x03804100          @ RTC readback
    mov r7, #3
    mov r6, #0xfe
    bl read_page
    bl crc
    ldrh r1, [r8, #0x72]
    cmp r0, r1
    bne report
    mov r7, #4
    ldr r4, =0x027ffc80          @ boot-selected page
    bl compare
    mov r7, #5
    adr r4, reference
    ldrb r0, [r8, #2]
    cmp r0, #9
    beq restored
    bl compare                   @ only edit the exact generated profile
    bl read_clock
    ldrb r0, [r9]
    cmp r0, #0x32                @ don't mask a partial restore of clock only
    beq report
    mov r7, #6
    @ Copy only the requested fields. Keep other fields and calibration.
    add r4, r4, #0x70
    mov r5, #2
edit:
    cmp r5, #5
    ldrbne r0, [r4, r5]
    strbne r0, [r8, r5]
    add r5, r5, #1
    cmp r5, #28
    bne edit
    ldrb r0, [r8, #100]
    bic r0, r0, #7
    orr r0, r0, #2
    strb r0, [r8, #100]
    mov r0, #1
    strh r0, [r8, #0x70]
    bl crc
    strh r0, [r8, #0x72]
    bl compare
    bl write_page
    mov r7, #7
    bl read_page
    bl crc
    ldrh r1, [r8, #0x72]
    cmp r0, r1
    bne report
    bl compare
    mov r7, #8
    bl rtc_start
    mov r0, #0x26
    bl rtc_send
    adr r4, known_time
    mov r5, #7
set_time:
    ldrb r0, [r4], #1
    bl rtc_send
    subs r5, r5, #1
    bne set_time
    bl rtc_stop
    bl read_clock
    adr r4, known_time
    mov r5, #0
verify_time:
    ldrb r0, [r4, r5]
    ldrb r1, [r9, r5]
    cmp r0, r1
    bne report
    add r5, r5, #1
    cmp r5, #6
    bne verify_time
    ldrb r0, [r9, #6]
    cmp r0, #5
    cmpne r0, #6
    bne report
    mov r7, #1
    b report
restored:
    mov r7, #9
    add r4, r4, #0x70
    bl compare
    mov r6, #0xff               @ both generated pages must have been patched
    bl read_page
    bl compare
    bl crc
    ldrh r1, [r8, #0x72]
    cmp r0, r1
    bne report
    mov r7, #10
    bl read_clock
    adr r4, known_time
    mov r5, #0
check_date:
    ldrb r0, [r4, r5]
    ldrb r1, [r9, r5]
    cmp r0, r1
    bne report
    add r5, r5, #1
    cmp r5, #5                 @ same date, weekday and hour after reboot
    bne check_date
    ldrb r0, [r9, #5]
    cmp r0, #4
    blo report
    cmp r0, #0x59
    bhi report
    mov r7, #2
report:
    mov r0, r7, lsl #8
    str r0, [r10, #0x180]
stop:
    b stop

@ r4 points at the expected 112-byte record. r7 holds the failure code.
compare:
    mov r1, #0
cmp_word:
    ldr r0, [r4, r1]
    ldr r2, [r8, r1]
    cmp r0, r2
    bne report
    add r1, r1, #4
    cmp r1, #0x70
    bne cmp_word
    bx lr
crc:
    ldr r0, =0xffff
    ldr r1, =0xa001
    mov r2, #0
crc_byte:
    ldrb r3, [r8, r2]
    eor r0, r0, r3
    mov r3, #8
crc_bit:
    movs r0, r0, lsr #1
    eorcs r0, r0, r1
    subs r3, r3, #1
    bne crc_bit
    add r2, r2, #1
    cmp r2, #0x70
    bne crc_byte
    bx lr

@ Read/write the firmware user record through the ARM7 SPI controller.
read_page:
    push {lr}
    mov r0, #3
    bl flash_address
    mov r5, #0
read_loop:
    mov r0, #0
    bl stream
    strb r0, [r8, r5]
    add r5, r5, #1
    cmp r5, #0x74
    bne read_loop
    pop {pc}
write_page:
    push {lr}
    mov r0, #6
    bl release_byte
    mov r0, #10
    bl flash_address
    mov r5, #0
write_loop:
    ldrb r0, [r8, r5]
    bl stream
    add r5, r5, #1
    cmp r5, #0x74
    bne write_loop
    mov r5, #128
poll:
    mov r0, #5
    bl keep
    mov r0, #0
    bl release_byte
    tst r0, #1
    beq finished
    subs r5, r5, #1
    bne poll
    b report
finished:
    pop {pc}
flash_address:
    push {lr}
    bl keep
    mov r0, #1
    bl keep
    mov r0, r6
    bl keep
    mov r0, #0
    bl keep
    pop {pc}
stream:
    cmp r5, #0x73
    beq release_byte
keep:
    mov r1, #0x8900
    b xfer
release_byte:
    mov r1, #0x8100
xfer:
    strh r1, [r11, #0xc0]
    strh r0, [r11, #0xc2]
    mov r2, #4096
busy:
    ldrh r1, [r11, #0xc0]
    tst r1, #0x80
    beq reply
    subs r2, r2, #1
    bne busy
    b report
reply:
    ldrb r0, [r11, #0xc2]
    bx lr

rtc_start:
    mov r0, #0x62
    strh r0, [r11, #0x38]
    mov r0, #0x66
    strh r0, [r11, #0x38]
    bx lr
rtc_stop:
    mov r0, #0x62
    strh r0, [r11, #0x38]
    bx lr
rtc_send:
    mov r1, #8
send_bit:
    and r2, r0, #1
    orr r2, r2, #0x74
    strh r2, [r11, #0x38]
    orr r2, r2, #2
    strh r2, [r11, #0x38]
    mov r0, r0, lsr #1
    subs r1, r1, #1
    bne send_bit
    bx lr
read_clock:
    push {lr}
    bl rtc_start
    mov r0, #0xa6
    bl rtc_send
    mov r5, #0
read_byte:
    mov r0, #0
    mov r1, #0
read_bit:
    mov r2, #0x64
    strh r2, [r11, #0x38]
    ldrb r3, [r11, #0x38]
    and r3, r3, #1
    orr r0, r0, r3, lsl r1
    mov r2, #0x66
    strh r2, [r11, #0x38]
    add r1, r1, #1
    cmp r1, #8
    bne read_bit
    strb r0, [r9, r5]
    add r5, r5, #1
    cmp r5, #7
    bne read_byte
    bl rtc_stop
    pop {pc}
known_time:
    .byte 0x32,0x06,0x17,4,0x10,0x04,0x05,0
    .ltorg
    .balign 4
reference:
