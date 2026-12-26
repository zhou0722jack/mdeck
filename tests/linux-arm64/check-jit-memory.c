// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "GuestJITMemory.inc"

enum { PC = 0x1000, DATA = 0x4000 };
static NGGuest *session(const uint32_t *code, size_t n) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, DATA, NULL, 0, 8192, NG_R | NG_W) == NG_RUNNING);
    assert(ng_map_segment(g, PC, (const uint8_t *)code, n * 4, n * 4, NG_X) == NG_RUNNING);
    g->report.pc = PC;
    g->step_limit = n;
    g->x[1] = DATA + 128;
    g->x[2] = UINT64_C(0xf1d2b3a485868788);
    g->x[3] = 2;
    g->x[4] = DATA + NG_PAGE_SIZE - 4;
    g->x[5] = DATA + 2 * NG_PAGE_SIZE - 8;
    g->x[6] = UINT32_MAX;
    g->x[7] = UINT64_MAX - 4;
    g->sp = g->x[4] + 32;
    g->exclusive_addr = g->x[1];
    g->exclusive_size = 8;
    return g;
}

static void compare(const NGGuest *g, const NGGuest *ref) {
    assert(g->report.status == ref->report.status);
    assert(g->report.steps == ref->report.steps && g->report.pc == ref->report.pc);
    assert(g->report.instruction == ref->report.instruction);
    assert(!memcmp(g->x, ref->x, sizeof g->x) && g->sp == ref->sp);
    assert(g->exclusive_size == ref->exclusive_size);
    for (unsigned i = DATA / NG_PAGE_SIZE; i < DATA / NG_PAGE_SIZE + 2; ++i)
        assert(!memcmp(g->pages[i].bytes, ref->pages[i].bytes, NG_PAGE_SIZE));
}

static void differential(const uint32_t *code, size_t n, unsigned budget) {
    NGGuest *g = session(code, n), *ref = session(code, n);
    g->step_limit = ref->step_limit = budget;
    NGJITMemory decoded[NG_JIT_MAX_OPS];
    assert(n <= NG_JIT_MAX_OPS);
    for (size_t i = 0; i < n; ++i) assert(jit_memory_decode(code[i], &decoded[i]));
    uint32_t slice = 0;
    assert(!jit_memory_step(g, decoded, code, n, &slice));
    for (unsigned chunk = 1; ref->report.status == NG_RUNNING; chunk += 2) {
        size_t consumed = g->report.steps;
        slice = chunk;
        assert(jit_memory_step(g, decoded + consumed, code + consumed, n - consumed, &slice));
        assert(chunk - slice == g->report.steps - consumed);
        if (g->report.status == NG_RUNNING && g->report.steps == budget)
            g->report.status = NG_STEP_LIMIT; // ng_run performs this last step.
        ng_run(ref, chunk);
        compare(g, ref);
    }
    ng_free(g);
    ng_free(ref);
}

static NGJITEntry no_publish(void *context, const uint8_t *code, size_t size) {
    (void)context; (void)code; (void)size;
    assert(0 && "predecoded memory must not publish native code");
    return NULL;
}

static void no_release(void *context, NGJITEntry entry) {
    (void)context; (void)entry;
    assert(0 && "no emitted code to release");
}

static void reuse(void) {
    // Keep code at the same PC across sessions. Data permissions change independently.
    const uint32_t ops[] = {
        0xf9000022, // str x2,[x1]
        0xf9400020, // ldr x0,[x1]
        0xf9000080, // str x0,[x4] (cross-page)
        0xf9400092  // ldr x18,[x4]
    };
    NGJITCache *cache = ng_jit_create((NGJITHooks){NULL, no_publish, no_release});
    assert(cache);
    for (unsigned i = 0; i < 3; ++i) {
        NGGuest *g = session(ops, 4), *ref = session(ops, 4);
        if (i == 1) g->pages[5].flags = ref->pages[5].flags = NG_R;
        if (i == 2) g->pages[4].flags = ref->pages[4].flags = NG_W;
        ng_jit_attach(g, cache);
        ng_run(g, 8);
        ng_run(ref, 8);
        compare(g, ref);
        assert(!g->exclusive_size);
        assert(g->report.status == (i ? NG_DATA_FAULT : NG_STEP_LIMIT));
        assert(g->report.steps == 4 - i);
        ng_free(g);
        ng_free(ref);
    }
    NGJITStats stats = ng_jit_stats(cache);
    assert(stats.instructions == 0 && stats.compiled == 0);
    assert(stats.memory_instructions == 9);
    ng_jit_free(cache);
}

static void map_again(void) {
    const uint32_t code[] = {0xf9400022, 0xf9400023}; // ldr x2,[x1]; ldr x3,[x1]
    NGJITCache *cache = ng_jit_create((NGJITHooks){NULL, no_publish, no_release});
    assert(cache);
    NGGuest *g = session(code, 2);
    g->step_limit = 6;
    ng_jit_attach(g, cache);
    for (unsigned i = 1; i <= 3; ++i) {
        g->report.pc = PC;
        g->x[0] = 32u << 20;
        g->x[1] = NG_PAGE_SIZE;
        g->x[2] = i == 3 ? 0 : 3;
        g->x[3] = 0x32; // MAP_PRIVATE | MAP_FIXED | MAP_ANONYMOUS
        g->x[5] = 0;
        assert(ng_vm_call(g, 222) == (32u << 20));
        g->x[1] = 32u << 20;
        if (i < 3) {
            uint64_t value = 42 * i;
            assert(ng_write(g, g->x[1], &value, sizeof value));
            assert(ng_run(g, 2) == NG_RUNNING);
            assert(g->x[2] == value && g->x[3] == value);
        } else {
            assert(ng_run(g, 2) == NG_DATA_FAULT);
            assert(g->report.pc == PC && g->report.steps == 5);
        }
    }
    assert(ng_jit_stats(cache).memory_instructions == 5);
    ng_free(g);
    ng_jit_free(cache);
}

// Vary register widths and immediate, extended and pair addressing. Both
// guests retain their data between trials, but only the interpreter decodes raw ops.
static void addressing(void) {
    uint32_t seed = 0x7f0123ab;
    NGGuest *g = session(&seed, 1), *ref = session(&seed, 1);
    unsigned tested = 0;
    for (size_t i = 0; i < 8192; ++i) {
        seed = seed * 1664525u + 1013904223u;
        uint32_t op = (seed & 0xc1fffc1fu) | (i & 1 ? 0x28000020u : 0x38000020u);
        NGJITMemory decoded;
        if (!jit_memory_decode(op, &decoded)) continue;
        ++tested;
        for (unsigned r = 0; r < 31; ++r)
            g->x[r] = ref->x[r] = (uint64_t)(seed + r) << 32 | (r * 33u + i % 32);
        g->x[1] = ref->x[1] = DATA + NG_PAGE_SIZE - i % 16;
        g->report = ref->report = (NGReport){.pc = PC};
        uint32_t slice = 1;
        assert(jit_memory_step(g, &decoded, &op, 1, &slice));
        ref->report.instruction = op;
        ref->report.steps = 1;
        ref->report.status = ng_execute(ref, op);
        compare(g, ref);
    }
    assert(tested > 2900);
    ng_free(g);
    ng_free(ref);
}

int main(void) {
    const uint32_t ops[] = {
        0xf9000022, 0x39800020, 0x79c00032, 0xb9800029, // str, ldrsb, ldrsh, ldrsw
        0xb8237822, 0xb8637820, 0xb8a6d829, // scaled x3 and signed w6 offsets
        0x381ff022, 0x385ff02a, 0xf900009f, // sturb, ldurb, str xzr
        0xa9bf0be0, 0xa8c12ff2,             // stp then ldp on SP
        0xf85f8c20, 0xf8008420,             // pre- then post-index on x1
        0x79000422, 0x7940043f              // strh, ldrh wzr
    };
    for (unsigned budget = 1; budget <= sizeof ops / sizeof *ops; ++budget)
        differential(ops, sizeof ops / sizeof *ops, budget);
    const uint32_t faults[] = {
        0xa88108a0, 0xa8c108a0, // pair across unmapped page, no writeback
        0xf94004bf, 0xf90000e2, 0xf94000e0 // xzr still reads; overflowing addresses
    };
    for (size_t i = 0; i < sizeof faults / sizeof *faults; ++i) {
        uint32_t two[] = {0xf9000022, faults[i]};
        differential(two, 2, 2);
    }
    NGJITMemory decoded;
    const uint32_t excluded[] = {
        0x3d400020, 0xf9800020, 0xc85ffc41, 0xf8e10043, 0xd4000001, 0x58000000,
        0xf8408421, 0xa8c10821, 0xb9c00020
    };
    for (size_t i = 0; i < sizeof excluded / sizeof *excluded; ++i)
        assert(!jit_memory_decode(excluded[i], &decoded));
    addressing();
    reuse();
    map_again();
    puts("PASS: predecoded scalar and pair memory, slice limits, permissions and fault state");
}
