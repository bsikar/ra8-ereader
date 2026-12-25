/* SPDX-License-Identifier: MIT */
/* Copyright (c) 2026 Brighton Sikarskie */
/* RA8P1 CPU1 (Cortex-M33) E2E boot linker script matching src/board/linker_contract.zig */

ENTRY(_start)

MEMORY
{
    MRAM (rx)  : ORIGIN = 0x020C0000, LENGTH = 256K
    SRAM (rwx) : ORIGIN = 0x22190000, LENGTH = 64K
}

__stack_top = ORIGIN(SRAM) + LENGTH(SRAM);

SECTIONS
{
    .isr_vector : ALIGN(16)
    {
        LONG(__stack_top)
        LONG(_start | 1)
        LONG(_start | 1)
        LONG(_start | 1)
    } > MRAM

    .text : ALIGN(4)
    {
        *(.text*)
    } > MRAM

    .rodata : ALIGN(4)
    {
        *(.rodata*)
    } > MRAM

    .ARM.extab : ALIGN(4)
    {
        *(.ARM.extab*)
    } > MRAM

    .ARM.exidx : ALIGN(4)
    {
        *(.ARM.exidx*)
    } > MRAM

    .data : ALIGN(4)
    {
        *(.data*)
    } > SRAM AT > MRAM

    .bss (NOLOAD) : ALIGN(4)
    {
        *(.bss*)
        *(COMMON)
    } > SRAM
}
