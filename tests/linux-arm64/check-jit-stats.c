// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { CODE = 0x1000, DATA = 0x3000 };

// The only native block in these fixtures is the same pair of additions.
// Use a counted C entry to test accounting even on a host that disallows JIT.
static const uint32_t loop[] = {
    0x91000463, 0x91000863, // add x3,x3,#1; add x3,x3,#2
    0xf9000043, 0xf9400044, // str x3,[x2]; ldr x4,[x2]
    0xd4000001, 0x17fffffb  // getpid; b CODE
};

typedef struct { unsigned attempts, releases; bool deny; } Counts;
static void pair(uint64_t x[31]) { x[3] += 3; }

static NGJITEntry publish(void *context, const uint8_t *code, size_t size) {
    Counts *counts = context;
    assert(code && size && size <= NG_JIT_BUFFER);
    ++counts->attempts;
    return counts->deny ? NULL : pair;
}

static void release(void *context, NGJITEntry entry) {
    Counts *counts = context;
    assert(entry == pair && counts->releases < counts->attempts);
    ++counts->releases;
}

static NGGuest *session(NGJITCache *cache) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    assert(ng_map_segment(g, CODE, (const uint8_t *)loop, sizeof loop, sizeof loop,
                          NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->report.pc = CODE;
    g->step_limit = 1000;
    g->pid = g->tid = 37;
    g->x[2] = DATA;
    g->x[8] = 172;
    ng_jit_attach(g, cache);
    return g;
}

static uint64_t accounted(NGJITStats s) {
    assert(s.vector_instructions <= s.instructions);
    return s.instructions + s.memory_instructions + s.branches + s.syscalls + s.fallback;
}

static void unchanged(NGJITStats a, NGJITStats b) {
    assert(a.compiled == b.compiled && a.hits == b.hits && a.instructions == b.instructions);
    assert(a.rejected == b.rejected && a.fallback == b.fallback && a.links == b.links);
    assert(a.memory_instructions == b.memory_instructions && a.branches == b.branches);
    assert(a.syscalls == b.syscalls && a.vector_instructions == b.vector_instructions);
}

static void mixed(void) {
    Counts counts = {0};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&counts, publish, release});
    assert(cache);
    NGGuest *g = session(cache);
    unchanged(ng_jit_stats(NULL), (NGJITStats){0});
    assert(ng_run(g, 0) == NG_RUNNING);
    unchanged(ng_jit_stats(cache), (NGJITStats){0});
    for (unsigned i = 1; i <= 4; ++i) {
        assert(ng_run(g, 24) == NG_RUNNING);
        assert(g->report.pc == CODE && g->report.steps == i * 24);
        assert(g->x[0] == 37 && g->x[3] == i * 12 && g->x[4] == g->x[3]);
        NGJITStats s = ng_jit_stats(cache);
        assert(accounted(s) == g->report.steps);
        assert(counts.attempts == 1 && s.compiled == 1 && !s.rejected);
        assert(s.hits + s.compiled == i * 4 && s.instructions == i * 8);
        assert(s.memory_instructions == i * 8 && s.syscalls == i * 4);
        assert(s.branches == i * 4 && s.links > 0);
        assert(!s.vector_instructions && !s.fallback);
    }
    NGJITStats before = ng_jit_stats(cache);
    ng_jit_attach(g, NULL);
    assert(ng_run(g, 6) == NG_RUNNING && g->x[4] == 51);
    unchanged(before, ng_jit_stats(cache));
    ng_jit_attach(g, cache);
    assert(ng_run(g, 2) == NG_RUNNING && g->x[3] == 54);
    NGJITStats after = ng_jit_stats(cache);
    assert(after.hits == before.hits + 1 && after.instructions == before.instructions + 2);
    assert(accounted(after) == g->report.steps - 6);
    ng_cancel(g);
    assert(ng_run(g, 2) == NG_CANCELLED);
    unchanged(after, ng_jit_stats(cache));
    ng_free(g);
    ng_jit_free(cache);
    assert(counts.releases == 1);
}

static void denied(void) {
    Counts counts = {.deny = true};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&counts, publish, release});
    assert(cache);
    NGGuest *g = session(cache);
    assert(ng_run(g, 24) == NG_RUNNING && g->x[4] == 12);
    NGJITStats s = ng_jit_stats(cache);
    assert(!s.compiled && !s.hits && !s.instructions);
    assert(s.rejected == 1 && s.rejected == counts.attempts);
    assert(accounted(s) == g->report.steps && s.fallback == 8);
    assert(s.memory_instructions == 8 && s.syscalls == 4 && s.branches == 4);
    ng_free(g);
    ng_jit_free(cache);
    assert(!counts.releases);
}

int main(void) {
    mixed();
    denied();
    puts("PASS: JIT block and step accounting, failed publication, detach and cancellation");
    return 0;
}
