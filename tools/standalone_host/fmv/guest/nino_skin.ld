ENTRY(entry)
SECTIONS {
 . = 0x0215c1e0;
 .text : { *(.entry) *(.text*) *(.rodata*) }
 .data : { *(.data*) *(.bss*) *(COMMON) BYTE(0) . = ALIGN(32); }
 /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) *(.ARM.exidx*) }
}
