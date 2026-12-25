// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STEP(op) assert(ng_load_store(g, op) == NG_RUNNING)

static void scalar(NGGuest *g) {
    g->x[0] = 0x81ab;
    g->x[1] = 0x4000;
    STEP(0x79000420); // strh w0,[x1,#2]
    STEP(0x39800c20); // ldrsb x0,[x1,#3]
    assert(g->x[0] == (uint64_t)-127);
    STEP(0x79c00420); // ldrsh w0,[x1,#2]
    assert(g->x[0] == 0xffff81ab);
    STEP(0xb9000420); // str w0,[x1,#4]
    g->x[2] = 1;
    STEP(0xb8627820); // ldr w0,[x1,x2,lsl #2]
    assert(g->x[0] == 0xffff81ab);
    g->x[1] += 8;
    g->x[2] = UINT32_MAX;
    STEP(0xb8a2d820); // ldrsw x0,[x1,w2,sxtw #2]
    assert(g->x[0] == UINT64_C(0xffffffffffff81ab));
    STEP(0xf85f8c20); // ldr x0,[x1,#-8]!
    assert(g->x[1] == 0x4000 && g->x[0] == UINT64_C(0xffff81ab81ab0000));
    g->report.pc = 0x3ffc;
    STEP(0x98000040); // ldrsw x0,.+8
    assert(g->x[0] == UINT64_C(0xffffffffffff81ab));
    g->sp = 0x5000;
    STEP(0xa9bf07e0); // stp x0,x1,[sp,#-16]!
    assert(g->sp == 0x4ff0);
    g->x[0] = g->x[1] = 0;
    STEP(0xa8c107e0); // ldp x0,x1,[sp],#16
    assert(g->sp == 0x5000 && g->x[0] == UINT64_C(0xffffffffffff81ab) && g->x[1] == 0x4000);
    g->x[2] = 0x4ff8;
    assert(ng_load_store(g, 0xa8810440) == NG_DATA_FAULT); // stp x0,x1,[x2],#16
    assert(ng_load_store(g, 0xa8c10440) == NG_DATA_FAULT); // ldp x0,x1,[x2],#16
    assert(g->x[2] == 0x4ff8 && g->x[0] == UINT64_C(0xffffffffffff81ab));
    uint64_t last = 0;
    assert(ng_read(g, 0x4ff8, &last, 8, NG_R) && last == 0x4000);
}

static void vectors(NGGuest *g) {
    uint8_t bytes[32];
    for (unsigned i = 0; i < 32; ++i) bytes[i] = (uint8_t)(i + 1);
    g->x[2] = 0x4100;
    assert(ng_write(g, g->x[2], bytes, sizeof bytes));
    STEP(0x4cdfa05f); // ld1 {v31.16b,v0.16b},[x2],#32
    assert(g->x[2] == 0x4120 && !memcmp(g->v[31], bytes, 16));
    assert(!memcmp(g->v[0], bytes + 16, 16));
    g->x[2] = 0x4100;
    STEP(0x0c408041); // ld2 {v1.8b,v2.8b},[x2]
    assert(g->v[1][7] == 15 && g->v[2][7] == 16 && !g->v[2][8]);
    g->x[2] = 0x4200;
    STEP(0x0c9f8041); // st2 {v1.8b,v2.8b},[x2],#16
    assert(g->x[2] == 0x4210);
    uint8_t copied[16];
    assert(ng_read(g, 0x4200, copied, sizeof copied, NG_R) && !memcmp(copied, bytes, 16));
    g->x[2] = 0x4100;
    STEP(0x4d60cc41); // ld2r {v1.2d,v2.2d},[x2]
    assert(!memcmp(g->v[1] + 8, bytes, 8) && !memcmp(g->v[2], bytes + 8, 8));
    STEP(0x4d401c41); // ld1 {v1.b}[15],[x2]
    assert(g->v[1][15] == 1 && g->v[1][14] == 7);
    g->x[2] = 0x4300;
    STEP(0xadbf0440); // stp q0,q1,[x2,#-32]!
    memset(g->v[0], 0, 16);
    STEP(0xacc10440); // ldp q0,q1,[x2],#32
    assert(g->x[2] == 0x4300 && !memcmp(g->v[0], bytes + 16, 16));
    g->report.pc = 0x4110;
    STEP(0x9cffff80); // ldr q0,.-16
    assert(!memcmp(g->v[0], bytes, 16));
    g->x[1] = 0x4100;
    STEP(0x3d400020); // ldr b0,[x1]
    assert(g->v[0][0] == 1 && !g->v[0][1] && !g->v[0][15]);
}

static void atomic_ops(NGGuest *g) {
    g->x[2] = 0x4400;
    g->x[1] = 7;
    STEP(0xc89ffc41); // stlr x1,[x2]
    STEP(0xc85ffc41); // ldaxr x1,[x2]
    assert(g->x[1] == 7);
    g->x[1] = 42;
    STEP(0xc803fc41); // stlxr w3,x1,[x2]
    assert(!g->x[3]);
    STEP(0xc803fc41);
    assert(g->x[3] == 1);
    STEP(0xc85ffc41);
    assert(ng_write(g, 0x4403, "\0", 1));
    STEP(0xc803fc41);
    assert(g->x[3] == 1);
    g->x[1] = 6;
    STEP(0xf8e10043); // ldaddal x1,x3,[x2]
    assert(g->x[3] == 42);
    STEP(0xc8e1fc43); // casal x1,x3,[x2] (mismatch)
    assert(g->x[1] == 48);
    STEP(0xc8e1fc43); // match
    STEP(0xc87f9c46); // ldaxp x6,x7,[x2]
    assert(g->x[6] == 42 && !g->x[7]);
    g->x[7] = 77;
    STEP(0xc8249c46); // stlxp w4,x6,x7,[x2]
    assert(!g->x[4]);
    STEP(0x48247c46); // casp x4,x5,x6,x7,[x2]
    assert(g->x[4] == 42 && g->x[5] == 77);
    g->x[2]++;
    assert(ng_load_store(g, 0xc85ffc41) == NG_DATA_FAULT);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, 0x4000, NULL, 0, 4096, NG_R | NG_W) == NG_RUNNING);
    scalar(g);
    vectors(g);
    atomic_ops(g);
    ng_free_pages(g);
    free(g);
    puts("PASS: ARM64 scalar, pair, vector, structure, exclusive and atomic memory operations");
    return 0;
}
