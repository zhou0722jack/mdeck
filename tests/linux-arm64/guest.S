// SPDX-License-Identifier: GPL-3.0-or-later
// Select a diagnostic with ld.lld -e. No stack, libc or dynamic loader.
.section .rodata,"a",@progbits
message:
    .ascii "hello from linux-arm64\n"
.if (. - message) != 23
.error "update the write byte count"
.endif
ipc_message:
    .ascii "p3 ipc ok\n"
.equ ipc_length, . - ipc_message

.text
.p2align 3
.global _start, loop, write_rx, exec_rw, bad_ptr, unknown, tls, p3_ipc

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

// scratch holds the pipe descriptors, received byte and wait status.
p3_ipc:
    adr  x19, scratch
    mov  x0, x19
    mov  x1, #0
    mov  x8, #59                 // pipe2
    svc  #0
    cbnz x0, ipc_fail
    mov  x0, #17                 // SIGCHLD, inherit SP (x1 = 0)
    mov  x8, #220                // clone
    svc  #0
    cbnz x0, ipc_parent
    ldr  w0, [x19, #4]
    adr  x1, data
    mov  x2, #1
    mov  x8, #64                 // child writes 0x88
    svc  #0
    cmp  x0, #1
    b.ne ipc_fail
    mov  x0, #42
    b    exit_x0

ipc_parent:
    tbnz x0, #63, ipc_fail
    mov  x20, x0
    ldr  w0, [x19, #4]
    mov  x8, #57                 // close parent's writer
    svc  #0
    cbnz x0, ipc_fail
    ldr  w0, [x19]
    add  x1, x19, #8
    mov  x2, #1
    mov  x8, #63                 // read
    svc  #0
    cmp  x0, #1
    b.ne ipc_fail
    ldrb w0, [x19, #8]
    cmp  w0, #0x88
    b.ne ipc_fail
    mov  x0, x20
    add  x1, x19, #12
    mov  x2, #0
    mov  x3, #0
    mov  x8, #260                // wait4
    svc  #0
    cmp  x0, x20
    b.ne ipc_fail
    ldr  w0, [x19, #12]
    mov  w1, #(42 << 8)
    cmp  w0, w1
    b.ne ipc_fail
    mov  x0, #1
    adr  x1, ipc_message
    mov  x2, #ipc_length
    mov  x8, #64
    svc  #0
    cmp  x0, x2
    b.ne ipc_fail
    mov  x0, #0
    b    exit_x0

ipc_fail:
    mov  x0, #1
    b    exit_x0

.data
.p2align 3
data:
    .quad 0x1122334455667788

.bss
.p2align 3
scratch:
    .skip 16
