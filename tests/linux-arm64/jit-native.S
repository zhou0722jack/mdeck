// SPDX-License-Identifier: GPL-3.0-or-later
// Supply jit-code.inc from check-jit --emit-arm64. This checks the host
// instructions on AArch64 without requiring writable executable memory.
.text
.global _start
_start:
    sub sp, sp, #256
    mov x0, sp
    bl translated
    ldr x2, [sp, #144]
    movz x3, #0x1234, lsl #48
    cmp x2, x3
    b.ne fail
    ldr x2, [sp, #160]
    add x3, x3, #15, lsl #12
    cmp x2, x3
    b.ne fail
    ldr x2, [sp]
    mov x3, #0xefff
    cmp x2, x3
    b.ne fail
    mov x0, #1
    adr x1, message
    mov x2, #18
    mov x8, #64
    svc #0
    cmp x0, #18
    b.ne fail
    mov x0, #0
    b done
fail:
    mov x0, #1
done:
    mov x8, #93
    svc #0
translated:
#include "jit-code.inc"
message:
    .ascii "arm64 jit code ok\n"
