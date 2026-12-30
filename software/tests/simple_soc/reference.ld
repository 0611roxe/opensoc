OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
  isram (rwx) : ORIGIN = 0x01000000, LENGTH = 64K
}

SECTIONS {
  . = ORIGIN(isram);
  .text : ALIGN(4) { KEEP(*(.text.start)) *(.text*) *(.rodata*) } > isram
  .data : ALIGN(8) { *(.sdata*) *(.data*) } > isram
  .bss (NOLOAD) : ALIGN(8) { *(.sbss*) *(.bss*) *(COMMON) } > isram
  . = ORIGIN(isram) + LENGTH(isram);
  PROVIDE(__stack_top = .);
}
