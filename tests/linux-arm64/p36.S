// SPDX-License-Identifier: GPL-3.0-or-later
// A fixed workload with deterministic scalar, memory and NEON results.
.section .rodata,"a",@progbits
message:
    .ascii "p36 jit workload ok\n"
.equ message_length, . - message

.text
.global _start
_start:
    sub sp, sp, #32
    mov x22, sp
    movz x19, #62500
    movz x20, #0
    movz x21, #7
    movi v0.16b, #1
    movi v1.16b, #2
    movi v2.16b, #1

    // 62,500 iterations × 16 instructions. x20 increases by 12 each turn.
1:
    add x20, x20, #1
    add x20, x20, #3
    sub x20, x20, #1
    add x20, x20, x21
    sub x20, x20, #7
    add x20, x20, #9
    sub x20, x20, #2
    add x20, x20, #2
    sub x19, x19, #1
    str x20, [x22]
    ldr x20, [x22]
    str x19, [x22, #8]
    eor v0.16b, v0.16b, v1.16b
    add v0.16b, v0.16b, v1.16b
    add v0.16b, v0.16b, v2.16b
    cbnz x19, 1b

    movz x3, #29104
    movk x3, #11, lsl #16
    cmp x20, x3
    b.ne fail
    // Each byte iterates x = ((x XOR 2) + 3) mod 256, starting from 1.
    str q0, [x22, #16]
    movz x4, #0x6d6d
    movk x4, #0x6d6d, lsl #16
    movk x4, #0x6d6d, lsl #32
    movk x4, #0x6d6d, lsl #48
    ldr x5, [x22, #16]
    ldr x6, [x22, #24]
    cmp x5, x4
    b.ne fail
    cmp x6, x4
    b.ne fail

    movz x0, #1
    adr x1, message
    mov x2, #message_length
    movz x8, #64
    svc #0
    cmp x0, x2
    b.ne fail
    movz x0, #42
    b exit
fail:
    movz x0, #1
exit:
    movz x8, #93
    svc #0
