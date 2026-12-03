.syntax unified
.arch armv5te
.arm
.text
.global _start
_start:
    ldr     r2, [r8]
    ldrh    r1, [r2]            @ Current number of VBlanks to wait.
    cmp     r1, #0
    beq     done
    cmp     r0, #0x4200         @ Elapsed microseconds measured by the game.
    movlo   r1, #2              @ Normal frames still require a fresh IRQ.
    sub     r0, r1, #1          @ Zero only for an over-budget, single wait.
wait:
    mov     r1, #1              @ Preserve the actual VBlank IRQ mask.
    bl      game_wait_irq
    ldr     r1, [r8]            @ A callback can update the interval.
    add     r5, r5, #1
    ldrh    r1, [r1]
    cmp     r5, r1
    mov     r0, #1              @ Any further wait requires a fresh VBlank.
    blo     wait
done:
