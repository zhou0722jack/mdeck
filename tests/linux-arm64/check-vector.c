// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t lane64(const uint8_t *p) {
    uint64_t x;
    memcpy(&x, p, sizeof x);
    return x;
}

static void op(NGGuest *g, uint32_t insn) {
    uint64_t pc = g->report.pc;
    assert(ng_vector(g, insn) == NG_RUNNING);
    assert(g->report.pc == pc);
}

static void strings(NGGuest *g) {
    for (unsigned i = 0; i < 16; ++i) {
        memset(g->v[0], 'A', 16);
        g->v[0][i] = 0;
        op(g, 0x4e209800); // cmeq v0.16b, v0.16b, #0
        op(g, 0x0f0c8400); // shrn v0.8b, v0.8h, #4
        op(g, 0x9e660000); // fmov x0, d0
        assert(g->x[0] == (UINT64_C(15) << (i * 4)));
        assert(!lane64(g->v[0] + 8));
    }
    memset(g->v[1], 'x', 16);
    g->x[1] = 0x123478;
    op(g, 0x4e010c20); // dup v0.16b, w1
    g->v[1][9] = 0;
    op(g, 0x6e218c00); // cmeq v0.16b, v0.16b, v1.16b
    op(g, 0x6e20ac00); // uminp v0.16b, v0.16b, v0.16b
    for (unsigned i = 0; i < 16; ++i)
        assert(g->v[0][i] == (i % 8 == 4 ? 0 : 255));
    op(g, 0x6e20a400); // umaxp v0.16b, v0.16b, v0.16b
    op(g, 0x4e20bc00); // addp v0.16b, v0.16b, v0.16b
    for (unsigned i = 0; i < 16; ++i) assert(g->v[0][i] == 254);
    op(g, 0x4e010fe0); // dup v0.16b, wzr
    assert(!lane64(g->v[0]) && !lane64(g->v[0] + 8));
}

static void lanes(NGGuest *g) {
    for (unsigned i = 0; i < 16; ++i) {
        g->v[1][i] = (uint8_t)i;
        g->v[2][i] = (uint8_t)(i + 16);
    }
    op(g, 0x6e021820); // ext v0.16b, v1.16b, v2.16b, #3
    for (unsigned i = 0; i < 16; ++i) assert(g->v[0][i] == i + 3);
    op(g, 0x4e821820); // uzp1 v0.4s, v1.4s, v2.4s
    assert(lane64(g->v[0]) == UINT64_C(0x0b0a090803020100));
    assert(lane64(g->v[0] + 8) == UINT64_C(0x1b1a191813121110));
    op(g, 0x0ea12820); // xtn v0.2s, v1.2d
    assert(!lane64(g->v[0] + 8));
    op(g, 0x4ea12820); // xtn2 v0.4s, v1.2d
    assert(lane64(g->v[0]) == lane64(g->v[0] + 8));
    op(g, 0x6f08a420); // ushll2 v0.8h, v1.16b, #0
    assert(lane64(g->v[0]) == UINT64_C(0x000b000a00090008));
    op(g, 0x0e224020); // addhn v0.8b, v1.8h, v2.8h
    for (unsigned i = 0; i < 8; ++i) assert(g->v[0][i] == 18 + i * 4);
    op(g, 0x4f05e560); // movi v0.16b, #0xab
    for (unsigned i = 0; i < 16; ++i) assert(g->v[0][i] == 0xab);
    op(g, 0x6f04e500); // movi v0.2d, #0xff000000ff000000
    assert(lane64(g->v[0]) == UINT64_C(0xff000000ff000000));
    op(g, 0x0e073c20); // umov w0, v1.b[3]
    assert(g->x[0] == 3);
    g->v[1][15] = 128;
    op(g, 0x4f400420); // sshr v0.2d, v1.2d, #64
    assert(!lane64(g->v[0]) && lane64(g->v[0] + 8) == UINT64_MAX);
    op(g, 0x6f400420); // ushr v0.2d, v1.2d, #64
    assert(!lane64(g->v[0]) && !lane64(g->v[0] + 8));
    op(g, 0x0e205820); // cnt v0.8b, v1.8b
    op(g, 0x0e31b800); // addv b0, v0.8b
    assert(lane64(g->v[0]) == 12);
}

static void floating_point(NGGuest *g) {
    op(g, 0x1e6e1000); // fmov d0, #1.0
    assert(lane64(g->v[0]) == UINT64_C(0x3ff0000000000000));
    op(g, 0x1e602018); // fcmpe d0, #0
    assert(g->nzcv == 0x20000000);
    g->x[1] = (uint64_t)-3;
    op(g, 0x9e620021); // scvtf d1, x1
    op(g, 0x1e612800); // fadd d0, d0, d1
    op(g, 0x1e602018);
    assert(g->nzcv == 0x80000000);
    op(g, 0x9e780000); // fcvtzs x0, d0
    assert(g->x[0] == (uint64_t)-2);
    op(g, 0x1e614000); // fneg d0, d0
    op(g, 0x1e610800); // fmul d0, d0, d1
    op(g, 0x1e611800); // fdiv d0, d0, d1
    op(g, 0x1e790000); // fcvtzu w0, d0
    assert(g->x[0] == 2);
    memset(g->v[1], 0, 16);
    op(g, 0x1e611800); // positive finite divided by zero
    assert(lane64(g->v[0]) == UINT64_C(0x7ff0000000000000) && (g->fpsr & 2));
    op(g, 0x9e790000);
    assert(g->x[0] == UINT64_MAX && (g->fpsr & 1));
    g->fpsr = 0;
    g->x[1] = UINT64_C(0x7ff8000000000000);
    op(g, 0x9e670020); // fmov d0, x1
    op(g, 0x1e602018);
    assert(g->nzcv == 0x30000000 && (g->fpsr & 1));
    op(g, 0x9e780000);
    assert(!g->x[0]);
    g->x[1] = 1764;
    op(g, 0x9e620020); // scvtf d0, x1
    op(g, 0x1e61c000); // fsqrt d0, d0
    op(g, 0x9e780000); // fcvtzs x0, d0
    assert(g->x[0] == 42);
    g->x[1] = lane64(g->v[0]);
    g->fpcr = 1u << 22;
    assert(ng_vector(g, 0x1e612800) == NG_UNSUPPORTED_INSTRUCTION);
    assert(lane64(g->v[0]) == g->x[1]);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    strings(g);
    lanes(g);
    floating_point(g);
    assert(ng_vector(g, 0xffffffff) == NG_UNSUPPORTED_INSTRUCTION);
    free(g);
    puts("PASS: AArch64 string masks, SIMD lanes and scalar floating-point diagnostics");
    return 0;
}
