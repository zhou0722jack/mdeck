// SPDX-License-Identifier: GPL-3.0-or-later
// reference.py --jit supplies jit-extended.inc. The older check-jit
// --emit-arm64 probe still works with jit-code.inc alone.
.text
#ifdef NG_JIT_EXTENDED
#include "jit-extended.inc"
#endif
.global _start
_start:
#ifdef NG_JIT_EXTENDED
    // Compare every guest register, including unmodified inputs. Each bank
    // contains 31 integer registers, a guard word and all 32 NEON registers.
    sub sp, sp, #1536
    mov x0, sp
    mov x1, #0
    mov x2, #0x4321
    movk x2, #0xedcb, lsl #48
1:
    str x2, [x0, x1]
    add x2, x2, #173
    add x1, x1, #8
    cmp x1, #768
    b.ne 1b
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    ldr x\n, [sp, #(8 * \n)]
    .endr
    original_scalar
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30
    str x\n, [sp, #(768 + 8 * \n)]
    .endr
    ldr x1, [sp, #248]
    str x1, [sp, #1016]
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    ldr q\n, [sp, #(256 + 16 * \n)]
    .endr
    original_vector
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    str q\n, [sp, #(1024 + 16 * \n)]
    .endr
    mov x0, sp
    bl translated_scalar
    add x0, sp, #256
    bl translated_vector
    mov x0, sp
    add x1, sp, #768
    mov x2, #96
2:
    ldr x3, [x0], #8
    ldr x4, [x1], #8
    cmp x3, x4
    b.ne fail
    subs x2, x2, #1
    b.ne 2b
#else
    sub sp, sp, #256
    mov x0, sp
    bl translated
#endif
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
#ifndef NG_JIT_EXTENDED
translated:
#include "jit-code.inc"
#endif
message:
    .ascii "arm64 jit code ok\n"
