/* The save states' program: one 16 KiB image (window offsets in ss.h) */
/* a segment each: with .seven and .hook in one, the ELF spans the 4 GB between them */
PHDRS { nine PT_LOAD; seven PT_LOAD; hook PT_LOAD; }
SECTIONS
{
    .nine 0xFFFF4000 : { *entry9.o(.text*) *ss9.o(.text* .rodata* .data*) . = ALIGN(4); } :nine
    .seven 0xE000 : { *entry7.o(.text*) *ss7.o(.text* .rodata* .data*) } :seven
    .hook 0xFFFF7200 : { *hook9.o(.text*) } :hook                   /* the cheats' start (sw/cheats), after struct ss, under the stack */
    ASSERT(SIZEOF(.hook) <= 0x200, "the cheats' start is over 512 bytes")
    ASSERT(SIZEOF(.nine) <= 0x2000, "the ARM9's half is over 8 KiB")
    ASSERT(SIZEOF(.seven) <= 0x800, "the ARM7's half is over 2 KiB")
    /DISCARD/ : { *(.ARM.attributes) *(.comment) *(.ARM.exidx*) *(.bss*) }
}
