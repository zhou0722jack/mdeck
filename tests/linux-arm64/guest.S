// SPDX-License-Identifier: GPL-3.0-or-later
// Select a diagnostic with ld.lld -e. No stack, libc or dynamic loader.
.section .rodata,"a",@progbits
message:
    .ascii "hello from linux-arm64\n"
.if (. - message) != 23
.error "update the write byte count"
.endif

.text
.p2align 3
.global _start, loop, write_rx, exec_rw, bad_ptr, unknown, tls

_start:
    movz x0, #1
    adr  x1, message
    movz x2, #23
    movz x8, #64                 // write
    svc  #0
    movz x0, #42
exit_x0:
    movz x8, #93                 // exit
    svc  #0

loop:
    b    loop

write_rx:
    adr  x1, _start
    str  xzr, [x1]
    b    exit_x0

exec_rw:
    adr  x1, data
    br   x1

bad_ptr:
    movz x0, #1
    movz x1, #0
    movz x2, #1
    movz x8, #64
    svc  #0
    b    exit_x0

unknown:
    movz x8, #999
    svc  #0
    b    exit_x0

tls:
    movz x18, #42
    msr  tpidr_el0, x18
    movz x2, #0xa000, lsl #16
    msr  nzcv, x2
    adr  x1, scratch
    mrs  x3, tpidr_el0
    str  x3, [x1]
    mrs  x4, nzcv
    str  x4, [x1, #8]
    ldr  x0, [x1]
    ldr  x5, [x1, #8]
    b    exit_x0

.data
.p2align 3
data:
    .quad 0x1122334455667788

.bss
.p2align 3
scratch:
    .skip 16
