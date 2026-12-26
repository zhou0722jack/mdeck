// SPDX-License-Identifier: GPL-3.0-or-later
// Emit both sides of each comparison from one instruction stream. The
// original instructions run inline in jit-native.S, independently of the JIT.
#include "GuestJIT.h"
#include <stdio.h>
#include <string.h>

static const uint32_t scalar[] = {
    0xd2e24692, // movz x18,#0x1234,lsl #48
    0x91403e54, // add x20,x18,#15,lsl #12
    0x51000680, // sub w0,w20,#1
    0x8b031041, // add x1,x2,x3,lsl #4
    0xcb0600a4, // sub x4,x5,x6
    0xcac90907, // eor x7,x8,x9,ror #2
    0x2a2c016a, // orn w10,w11,w12
    0x8a2f01cd, // bic x13,x14,x15
    0x8a120230, // and x16,x17,x18
    0xaa150293, // orr x19,x20,x21
    0x0b1802f6, // add w22,w23,w24
    0x92800039, // movn x25,#1
    0xf2f02479, // movk x25,#0x8123,lsl #48
    0xcb99837a, // sub x26,x27,x25,asr #32
    0x8b1d003c, // add x28,x1,x29
    0xca1c001e, // eor x30,x0,x28
};

static const uint32_t vector[] = {
    0x4ea18402, // add v2.4s,v0.4s,v1.4s
    0x6e211c41, // eor v1.16b,v2.16b,v1.16b
    0x6e608420, // sub v0.8h,v1.8h,v0.8h
    0x0e721e1f, // bic v31.8b,v16.8b,v18.8b
    0x4e7f9eb3, // mul v19.8h,v21.8h,v31.8h
    0x0e6f6e6f, // smin v15.4h,v19.4h,v15.4h
    0x6e256494, // umax v20.16b,v4.16b,v5.16b
    0x4eb337c4, // cmgt v4.4s,v30.4s,v19.4s
    0x6e688d03, // cmeq v3.8h,v8.8h,v8.8h
    0x4eee87fd, // add v29.2d,v31.2d,v14.2d
    0x6e211c00, // eor v0.16b,v0.16b,v1.16b
    0x4e218400, // add v0.16b,v0.16b,v1.16b
    0x4e228400, // add v0.16b,v0.16b,v2.16b
};

static void emit(const char *name, const uint32_t *ops, size_t count, const uint8_t *code, size_t size) {
    printf(".macro original_%s\n", name);
    for (size_t i = 0; i < count; ++i) printf(".inst 0x%08x\n", (unsigned)ops[i]);
    printf(".endm\ntranslated_%s:\n", name);
    for (size_t i = 0; i < size; i += 4) {
        uint32_t word;
        memcpy(&word, code + i, sizeof word);
        printf(".inst 0x%08x\n", (unsigned)word);
    }
}

int main(void) {
    uint8_t code[NG_JIT_BUFFER];
    size_t count = sizeof scalar / sizeof *scalar;
    size_t size = ng_jit_emit_arm64(scalar, count, code);
    if (!size || size % 4) return 1;
    emit("scalar", scalar, count, code, size);
    count = sizeof vector / sizeof *vector;
    size = ng_jit_emit_vector_arm64(vector, count, code);
    if (!size || size % 4) return 2;
    emit("vector", vector, count, code, size);
    return 0;
}
