// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { PC = 0x1ffc };

static NGJITEntry no_code(void *ctx, const uint8_t *code, size_t size) {
    (void)ctx; (void)code; (void)size;
    abort();
}

static void never_release(void *ctx, NGJITEntry entry) {
    (void)ctx; (void)entry;
    abort();
}

static void compare(NGGuest *g, NGGuest *ref, uint32_t op, uint64_t value, unsigned flags) {
    // Reuse the same slot and change its code between slices. This is the
    // final instruction of an executable page with no following mapping.
    NGPage *p = &g->pages[PC / NG_PAGE_SIZE];
    p->flags = NG_W;
    assert(ng_write(g, PC, &op, sizeof op));
    p->flags = NG_X;
    g->report.pc = ref->report.pc = PC;
    g->nzcv = ref->nzcv = flags << 28;
    g->x[18] = ref->x[18] = value;
    assert(ng_execute(ref, op) == NG_RUNNING);
    assert(ng_run(g, 1) == NG_RUNNING);
    assert(ref->report.pc == g->report.pc && op == g->report.instruction);
    assert(!memcmp(ref->x, g->x, sizeof g->x) && ref->nzcv == g->nzcv);
}

int main(void) {
    NGJITCache *cache = ng_jit_create((NGJITHooks){NULL, no_code, never_release});
    NGGuest *g = calloc(1, sizeof *g), *ref = calloc(1, sizeof *ref);
    assert(cache && g && ref);
    assert(ng_map_segment(g, PC, NULL, 0, 4, NG_X) == NG_RUNNING);
    ng_jit_attach(g, cache);
    g->step_limit = 100000;
    for (uint32_t dir = 0; dir < 2; ++dir) {
        uint32_t offset = dir ? (uint32_t)-5 : 7u;
        uint32_t imm19 = (offset & 0x7ffff) << 5;
        for (unsigned f = 0; f < 16; ++f)
            for (unsigned cond = 0; cond < 16; ++cond)
                compare(g, ref, 0x54000000 | imm19 | cond, 0, f);
        for (uint32_t inv = 0; inv < 2; ++inv) {
            compare(g, ref, 0x14000000 | (inv << 31) | (offset & 0x3ffffff), 0, 0);
            for (unsigned bit = 0; bit < 64; ++bit) {
                uint64_t value = UINT64_C(1) << bit;
                uint32_t tb = 0x36000000 | (inv << 24) | ((bit & 32) << 26) |
                              ((bit & 31) << 19) | (imm19 & 0x7ffe0);
                compare(g, ref, tb | 18, value, 0);
                compare(g, ref, tb | 18, ~value, 0);
                compare(g, ref, tb | 31, value, 0);
                uint32_t cb = 0x34000000 | (inv << 24) | imm19;
                compare(g, ref, cb | 18, value, 0);
                compare(g, ref, cb | 31, value, 0);
                compare(g, ref, cb | 0x80000012, value, 0);
            }
        }
    }
    compare(g, ref, 0x14000001, 0, 0); // B +4 into the unmapped page
    assert(ng_jit_stats(cache).branches == g->report.steps && !ng_jit_stats(cache).fallback);
    assert(ng_run(g, 1) == NG_FETCH_FAULT);
    ng_free(g);
    ng_free(ref);
    ng_jit_free(cache);
    puts("PASS: B/BL, B.cond, CBZ/CBNZ, TBZ/TBNZ and page-end fetch against interpreter");
}
