// SPDX-License-Identifier: GPL-3.0-or-later
#define _DEFAULT_SOURCE
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/mman.h>
#include <unistd.h>
#endif

typedef struct { bool deny; unsigned live; } Publisher;

// Test-only host publisher. The diagnostic app has no default publisher.
static NGJITEntry publish(void *context, const uint8_t *code, size_t size) {
    Publisher *state = context;
    if (state->deny) return NULL;
    assert(size && size <= NG_JIT_BUFFER);
#ifdef _WIN32
    void *p = VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!p) return NULL;
    memcpy(p, code, size);
    DWORD old;
    if (!VirtualProtect(p, size, PAGE_EXECUTE_READ, &old) ||
        !FlushInstructionCache(GetCurrentProcess(), p, size)) {
        VirtualFree(p, 0, MEM_RELEASE);
        return NULL;
    }
#else
    void *p = mmap(NULL, NG_JIT_BUFFER, PROT_WRITE | PROT_READ, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return NULL;
    memcpy(p, code, size);
    if (mprotect(p, NG_JIT_BUFFER, PROT_READ | PROT_EXEC)) {
        munmap(p, NG_JIT_BUFFER);
        return NULL;
    }
    __builtin___clear_cache((char *)p, (char *)p + size);
#endif
    ++state->live;
    return (NGJITEntry)p;
}

static void release(void *context, NGJITEntry entry) {
    Publisher *state = context;
    assert(state->live);
    --state->live;
#ifdef _WIN32
    assert(VirtualFree((void *)entry, 0, MEM_RELEASE));
#else
    assert(munmap((void *)entry, NG_JIT_BUFFER) == 0);
#endif
}

enum { PC = 0x1000 };
static const uint32_t ops[] = {
    0xd2e24692, // movz x18,#0x1234,lsl #48
    0x91403e54, // add x20,x18,#15,lsl #12
    0x51000680, // sub w0,w20,#1
    0x17fffffd  // b PC
};

static void encoding(void) {
    // Expected words assembled separately with clang --target=aarch64-linux-gnu.
    const uint32_t expected[] = {
        0xd503245f, 0xd2e24681, 0xf9004801, 0xf9404801, 0x91403c21,
        0xf9005001, 0xf9405001, 0x51000421, 0xf9000001, 0xd65f03c0
    };
    uint8_t code[NG_JIT_BUFFER];
    assert(ng_jit_emit_arm64(ops, 3, code) == sizeof expected);
    assert(!memcmp(expected, code, sizeof expected));
    const uint32_t unsupported[] = {
        0xd4000001, 0x17fffffd, 0x910003ff, 0xf1000400, 0x52c00000,
        0xd280001f, 0xf9000001, 0xd53bd040
    };
    for (size_t i = 0; i < sizeof unsupported / sizeof *unsupported; ++i)
        assert(!ng_jit_emit_arm64(&unsupported[i], 1, code));
    assert(!ng_jit_emit_arm64(ops, NG_JIT_MAX_OPS + 1, code));
}

static NGGuest *session(NGJITCache *cache, unsigned limit) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    assert(ng_map_segment(g, PC, (const uint8_t *)ops, sizeof ops, sizeof ops, NG_X) == NG_RUNNING);
    g->step_limit = limit;
    g->report.pc = PC;
    g->nzcv = 0xa0000000;
    g->sp = 0x100000;
    ng_jit_attach(g, cache);
    return g;
}

static void compare(NGGuest *g, NGGuest *reference, unsigned slice) {
    assert(ng_run(g, slice) == ng_run(reference, slice));
    assert(!memcmp(g->x, reference->x, sizeof g->x));
    assert(g->sp == reference->sp && g->nzcv == reference->nzcv);
    assert(g->report.steps == reference->report.steps && g->report.pc == reference->report.pc);
    assert(g->report.instruction == reference->report.instruction);
}

static uint32_t random_word(uint32_t *state) {
    *state = *state * 1664525u + 1013904223u;
    return *state;
}

static void differential(NGJITCache *cache) {
    NGGuest *g = session(cache, 10000), *ref = session(NULL, 10000);
    uint32_t state = 42;
    uint64_t before = ng_jit_stats(cache).instructions;
    for (unsigned n = 0; n < 64; ++n) {
        uint32_t block[NG_JIT_MAX_OPS];
        for (unsigned i = 0; i < NG_JIT_MAX_OPS; ++i) {
            uint32_t r = random_word(&state);
            unsigned rd = r % 31, rn = (r >> 16) % 31;
            if (r & 1) {
                block[i] = 0x11000000u | (r & 0xc07ffc00u) | (rn << 5) | rd;
            } else {
                block[i] = 0x52800000u | (r & 0x807fffe0u) | rd;
                if (!(r >> 31)) block[i] &= ~(1u << 22);
            }
        }
        NGGuest *guests[] = {g, ref};
        for (unsigned i = 0; i < 2; ++i) {
            NGGuest *p = guests[i];
            p->report.pc = PC;
            p->pages[PC / NG_PAGE_SIZE].flags = NG_W;
            assert(ng_write(p, PC, block, sizeof block));
            p->pages[PC / NG_PAGE_SIZE].flags = NG_X;
        }
        compare(g, ref, NG_JIT_MAX_OPS);
    }
    assert(ng_jit_stats(cache).instructions - before == 64 * NG_JIT_MAX_OPS);
    ng_free(g);
    ng_free(ref);
}

int main(int argc, char **argv) {
    encoding();
    if (argc == 2 && !strcmp(argv[1], "--emit-arm64")) {
        uint8_t code[NG_JIT_BUFFER];
        size_t size = ng_jit_emit_arm64(ops, 3, code);
        for (size_t i = 0; i < size; i += 4) {
            uint32_t word;
            memcpy(&word, code + i, sizeof word);
            printf(".inst 0x%08x\n", (unsigned)word);
        }
        return 0;
    }
    Publisher state = {.deny = true};
    NGJITCache *cache = ng_jit_create((NGJITHooks){ &state, publish, release });
    assert(cache && !ng_jit_create((NGJITHooks){0}));
    NGGuest *g = session(cache, 34), *reference = session(NULL, 34);
    compare(g, reference, 4);
    assert(ng_jit_stats(cache).rejected && !state.live);
    state.deny = false;
    compare(g, reference, 16);
    NGJITStats stats = ng_jit_stats(cache);
    if (!stats.compiled) {
        ng_free(reference);
        ng_free(g);
        ng_jit_free(cache);
        puts("SKIP: no executable host code, AArch64 emitter and interpreter fallback tested");
        return 0;
    }
    assert(stats.compiled == 1 && stats.hits == 3 && stats.instructions == 12);
    assert(g->x[18] == UINT64_C(0x1234000000000000) && g->x[0] == 0xefff);
    compare(g, reference, 1);
    compare(g, reference, 20);
    assert(g->report.status == NG_STEP_LIMIT && g->report.steps == 34);
    ng_free(reference);
    ng_free(g);

    // The same virtual PC can be reused after exec or by a replacement mapping.
    g = session(cache, 64);
    g->pages[PC / NG_PAGE_SIZE].flags = NG_W;
    const uint32_t replacement = 0xd2800552; // movz x18,#42
    assert(ng_write(g, PC, &replacement, sizeof replacement));
    g->pages[PC / NG_PAGE_SIZE].flags = NG_X;
    assert(ng_run(g, 4) == NG_RUNNING && g->x[18] == 42);
    assert(ng_jit_stats(cache).compiled > stats.compiled);
    g->pages[PC / NG_PAGE_SIZE].flags = NG_R;
    assert(ng_run(g, 4) == NG_FETCH_FAULT && g->report.steps == 4);
    ng_free(g);
    differential(cache);
    ng_jit_free(cache);
    assert(!state.live);
    puts("PASS: AArch64 emission, native arithmetic blocks, cache reuse, remap and slice limits");
}
