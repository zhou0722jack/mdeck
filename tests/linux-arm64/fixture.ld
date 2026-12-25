/* SPDX-License-Identifier: GPL-3.0-or-later */
/* RX and RW occupy separate 4 KiB pages inside the same 16 KiB host page. */
PHDRS
{
    rx PT_LOAD FLAGS(5);
    rw PT_LOAD FLAGS(6);
}

SECTIONS
{
    .text 0x960000 : { *(.text) } :rx
    .rodata : {
        *(.rodata)
        . = 0x9609e7;
        BYTE(0)
    } :rx
    .data 0x962540 : { *(.data) } :rw
    .bss (NOLOAD) : { *(.bss) } :rw
}
