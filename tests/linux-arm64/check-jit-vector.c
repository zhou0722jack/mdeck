// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { PC = 0x1000 };

static void encoding(void) {
    // Independent clang --target=aarch64-linux-gnu encoding. Use high register
    // indices to exercise the largest load and store displacements.
    const uint32_t ops[] = {0x4e3d87fe, 0x2e218c00};
    const uint32_t expected[] = {
        0xd503245f, 0x3dc07c00, 0x3dc07401, 0x4e218400, 0x3d807800,
        0x3dc00000, 0x3dc00401, 0x2e218c00, 0x3d800000, 0xd65f03c0
    };
    uint8_t code[NG_JIT_BUFFER];
    assert(ng_jit_emit_vector_arm64(ops, 2, code) == sizeof expected);
    assert(!memcmp(code, expected, sizeof expected));
    const uint32_t chain[] = {0x6e211c00, 0x4e218400, 0x4e228400};
    const uint32_t fused[] = {
        0xd503245f, 0x3dc00000, 0x3dc00401, 0x6e211c00,
        0x4e218400, 0x3dc00801, 0x4e218400, 0x3d800000, 0xd65f03c0
    };
    assert(ng_jit_emit_vector_arm64(chain, 3, code) == sizeof fused);
    assert(!memcmp(code, fused, sizeof fused));
    const uint32_t bad[] = {
        0x0ee18400, 0x2ee18400, // Reserved 1D vector ADD and SUB
        0x4e21d400, 0x1e212800, // FP requires its own exception model
        0x4f05e560, 0xd4000001, 0xf9000001, 0x4e021820, 0x17fffffd, 0xffffffff
    };
    assert(!ng_jit_emit_vector_arm64(ops, 0, code));
    assert(!ng_jit_emit_vector_arm64(ops, NG_JIT_MAX_OPS + 1, code));
    for (size_t i = 0; i < sizeof bad / sizeof *bad; ++i) {
        uint32_t mixed[] = {ops[0], bad[i]};
        assert(!ng_jit_emit_vector_arm64(mixed, 2, code));
    }
}

static NGGuest *session(NGJITCache *cache) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PC, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->report.pc = PC;
    g->step_limit = 65536;
    g->nzcv = 0x50000000;
    g->fpcr = 1u << 22;
    g->fpsr = 0x11;
    g->sp = 0x100000;
    for (unsigned i = 0; i < 31; ++i) g->x[i] = i * UINT64_C(0x102030405060708);
    ng_jit_attach(g, cache);
    return g;
}

static void install(NGGuest *g, uint32_t *ops, size_t count) {
    g->report.pc = PC;
    g->pages[PC / NG_PAGE_SIZE].flags = NG_W;
    assert(ng_write(g, PC, ops, count * sizeof *ops));
    const uint32_t end = 0;
    assert(ng_write(g, PC + count * sizeof *ops, &end, sizeof end));
    g->pages[PC / NG_PAGE_SIZE].flags = NG_X;
}

static void compare(NGGuest *g, NGGuest *ref, uint32_t slice) {
    assert(ng_run(g, slice) == ng_run(ref, slice));
    assert(g->report.status == NG_RUNNING && g->report.steps == ref->report.steps);
    assert(g->report.pc == ref->report.pc && g->report.instruction == ref->report.instruction);
    assert(!memcmp(g->v, ref->v, sizeof g->v));
    assert(!memcmp(g->x, ref->x, sizeof g->x));
    assert(g->nzcv == ref->nzcv && g->sp == ref->sp);
    assert(g->fpcr == ref->fpcr && g->fpsr == ref->fpsr);
}

static uint32_t random_word(void) {
    static uint32_t state = 0xc78a9842;
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static void exercise(NGJITCache *cache) {
    static const uint32_t shapes[] = {
        0x0e201c00, 0x0e601c00, 0x0ea01c00, 0x2e201c00,
        0x0e208400, 0x0e608400, 0x0ea08400,
        0x2e208400, 0x2e608400, 0x2ea08400,
        0x0e609c00, 0x2e206400, 0x2e206c00, 0x0e606400, 0x0e606c00,
        0x2e208c00, 0x2e608c00, 0x2ea08c00, 0x0e203400, 0x0e603400, 0x0ea03400,
        0x4ee08400, 0x6ee08400
    };
    NGGuest *g = session(cache), *ref = session(NULL);
    uint64_t count = 0;
    for (unsigned j = 0; j < 2; ++j) {
        for (size_t i = 0; i < sizeof shapes / sizeof *shapes; ++i) {
            if (j && (shapes[i] & (1u << 30))) continue;
            uint32_t ops[NG_JIT_MAX_OPS];
            for (unsigned k = 0; k < NG_JIT_MAX_OPS; ++k) {
                unsigned rd = k + 16, rn = k < 8 ? k : rd;
                unsigned rm = k % 3 ? k + 2 : rd;
                ops[k] = shapes[i] | (j << 30) | (rm << 16) | (rn << 5) | rd;
            }
            for (unsigned a = 0; a < 32; ++a)
                for (unsigned b = 0; b < 16; ++b) g->v[a][b] = (uint8_t)random_word();
            memcpy(ref->v, g->v, sizeof g->v);
            install(g, ops, NG_JIT_MAX_OPS);
            install(ref, ops, NG_JIT_MAX_OPS);
            compare(g, ref, NG_JIT_MAX_OPS);
            g->report.pc = ref->report.pc = PC;
            compare(g, ref, NG_JIT_MAX_OPS);
            count += 2 * NG_JIT_MAX_OPS;
        }
    }
    uint32_t chain[] = {
        0x6e211c00, 0x4e218400, 0x4e228400, // reuse both sources, then replace operand two
        0x0e611c00, 0x4e218400, 0x4e208400, // BIC reverses operands, ADD v0,v0,v0 aliases
        0x6e211c01, 0x4e218400              // writing v1 invalidates operand two
    };
    install(g, chain, 8);
    install(ref, chain, 8);
    compare(g, ref, 8);
    count += 8;
    NGJITStats stats = ng_jit_stats(cache);
    if (stats.compiled) {
        assert(stats.hits >= 44 && stats.vector_instructions == count && stats.instructions == count);
    } else {
        assert(!stats.vector_instructions && !stats.instructions);
        puts("SKIP: host vector publication unavailable; interpreted equivalence checked");
    }
    uint32_t mixed[] = {
        0x4f05e560, 0x4e218400, 0x6e211c00, 0x4e021820, // MOVI, ADD, EOR, UZP1
        0x0e611c41, 0x4ea11c22, 0x4e201c25, 0x4e2034e5
    };
    install(g, mixed, 8);
    install(ref, mixed, 8);
    compare(g, ref, 1);
    compare(g, ref, 3);
    compare(g, ref, 4);
    ng_free(g);
    ng_free(ref);
}

int main(void) {
    encoding();
    NGJITCache *cache = ng_jit_create_host();
    exercise(cache);
    ng_jit_free(cache);
    puts("PASS: 44 NEON shapes, low-half zeroing, register aliasing and fallback");
}
