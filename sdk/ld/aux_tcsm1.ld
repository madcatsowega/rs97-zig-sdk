/*
 * Ingenic JZ4760B 330 MHz AUX Core Bare-Metal Linker Script (RS-97 Plus)
 *
 * Silicon-verified TCSM1 layout:
 *   Physical address: 0x132C0000 (32 KB; 0x8000 mirrors 0x0000 on JZ4760B)
 *   AUX boot VA:      0xF4000000 (1-cycle zero-wait SRAM)
 *   TCSM0 (16 KB):    0x132B0000 (AHB1 wait states; shared mailbox/buffers)
 *   SRAM  (12 KB):    0x132D0000 (contiguous probed SRAM; telemetry/mailbox)
 */
ENTRY(_start)

MEMORY
{
    TCSM1 (rwx) : ORIGIN = 0xF4000000, LENGTH = 32K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.entry))
        *(.text .text.*)
    } > TCSM1

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
    } > TCSM1

    .data : ALIGN(4) {
        *(.data .data.*)
    } > TCSM1

    .bss (NOLOAD) : ALIGN(4) {
        __bss_start = .;
        *(.bss .bss.* COMMON)
        __bss_end = .;
    } > TCSM1

    _stack_top = ORIGIN(TCSM1) + LENGTH(TCSM1) - 16;

    /DISCARD/ : {
        *(.reginfo)
        *(.MIPS.abiflags)
        *(.gnu.attributes)
        *(.comment)
        *(.note.*)
        *(.eh_frame)
        *(.pdr)
    }
}
