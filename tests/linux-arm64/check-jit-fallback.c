// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { CODE = 0x1000, DATA = 0x2000 };
static const uint32_t program[] = {
    0xd2800552, // movz x18,#42
    0x91000653, // add x19,x18,#1
    0xd4000001  // svc #0
};

typedef struct { unsigned calls, releases; bool allow; } Publisher;

// This test exercises the cache contract with a deterministic function.
// check-jit.c runs the actual generated code.
static void original(uint64_t x[31]) {
    x[18] = 42;
    x[19] = 43;
}

static NGJITEntry publish(void *context, const uint8_t *code, size_t size) {
    Publisher *p = context;
    assert(code && size && size <= NG_JIT_BUFFER);
    ++p->calls;
    return p->allow ? original : NULL;
}

static void release(void *context, NGJITEntry entry) {
    Publisher *p = context;
    assert(entry == original);
    ++p->releases;
}

static NGGuest *session(NGJITCache *cache, uint64_t pc) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    assert(ng_map_segment(g, pc, (const uint8_t *)program, sizeof program,
                          sizeof program, NG_X) == NG_RUNNING);
    g->pid = g->tid = 1;
    g->report.pc = pc;
    g->step_limit = 128;
    ng_jit_attach(g, cache);
    return g;
}

static void denied_then_remapped(void) {
    Publisher p = {0};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    NGGuest *g = session(cache, CODE);
    NGGuest *ref = session(NULL, CODE);
    assert(ng_run(g, 2) == ng_run(ref, 2));
    assert(!memcmp(g->x, ref->x, sizeof g->x));
    assert(g->report.pc == ref->report.pc && g->report.steps == ref->report.steps);
    NGJITStats s = ng_jit_stats(cache);
    assert(!s.instructions && !s.compiled && s.fallback == 2);
    assert(p.calls == 1 && s.rejected == p.calls && !p.releases);
    g->report.pc = CODE;
    assert(ng_run(g, 2) == NG_RUNNING);
    s = ng_jit_stats(cache);
    assert(s.rejected == 1 && p.calls == 1 && s.fallback == 4);
    // Explicit reattachment retries a failed publication after host readiness.
    g->report.pc = CODE;
    p.allow = true;
    ng_jit_attach(g, cache);
    assert(ng_run(g, 2) == NG_RUNNING);
    s = ng_jit_stats(cache);
    assert(p.calls == 2 && s.compiled == 1 && s.rejected == 1);
    assert(s.instructions == 2 && s.fallback == 4);
    ng_free(ref);
    ng_free(g);
    ng_jit_free(cache);

    p = (Publisher){.allow = true};
    cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    g = session(cache, CODE);
    assert(ng_run(g, 2) == NG_RUNNING && ng_jit_stats(cache).instructions == 2);
    assert(g->x[18] == 42 && g->x[19] == 43);
    p.allow = false;
    g->pages[CODE / NG_PAGE_SIZE].flags = NG_W;
    uint32_t changed = 0x91000a53; // add x19,x18,#2
    assert(ng_write(g, CODE + 4, &changed, sizeof changed));
    g->pages[CODE / NG_PAGE_SIZE].flags = NG_X;
    g->report.pc = CODE;
    assert(ng_run(g, 2) == NG_RUNNING && g->x[19] == 44);
    s = ng_jit_stats(cache);
    assert(s.rejected && !s.hits && s.fallback == 2 && s.instructions == 2);
    ng_free(g);

    // A new address space may place the same bytes at the same guest PC.
    g = session(cache, CODE);
    g->pages[CODE / NG_PAGE_SIZE].flags = NG_R;
    assert(ng_run(g, 2) == NG_FETCH_FAULT && !g->report.steps && !g->x[18]);
    assert(ng_jit_stats(cache).fallback == 2);
    ng_free(g);
    ng_jit_free(cache);
    assert(p.releases == 1);
}

static void scheduling_barriers(void) {
    Publisher p = {0};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    NGGuest *g = session(cache, CODE);
    g->sigmask = 1u << 9;
    assert(!ng_signal_send(g, g, 10) && g->pending_signals);
    assert(ng_run(g, 2) == NG_RUNNING && g->x[19] == 43);
    assert(ng_jit_stats(cache).fallback == 2 && !p.calls);
    g->sigmask = 0;
    assert(ng_run(g, 2) == NG_EXITED && g->term_signal == 10 && g->report.steps == 2);
    ng_free(g);

    g = session(cache, CODE);
    g->x[0] = 0x10f00; // CLONE_THREAD | VM | FS | FILES | SIGHAND
    g->x[1] = DATA;
    assert(ng_thread_call(g, 220) == NG_RUNNING && g->threads);
    assert(ng_run(g, 2) == NG_RUNNING && g->x[19] == 43);
    assert(ng_jit_stats(cache).fallback == 4 && !p.calls);
    ng_free(g);

    g = session(cache, CODE);
    g->x[0] = 17; // fork with SIGCHLD
    assert(ng_process_call(g, 220) == NG_RUNNING && g->children);
    NGGuest *child = ng_process_find(g, 2);
    assert(child && !child->jit);
    child->report.pc = CODE;
    child->x[8] = 93;
    assert(ng_run(g, 5) == NG_RUNNING);
    assert(child->report.status == NG_EXITED && g->x[19] == 43);
    // Child steps count toward the global budget, not the parent's cache.
    assert(ng_jit_stats(cache).fallback == 6 && !p.calls);
    ng_free(g);
    ng_jit_free(cache);
}

static void restart_and_cancel(void) {
    Publisher p = {0};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    NGGuest *g = session(cache, CODE);
    const uint64_t timeout[] = {0, 50000};
    assert(ng_map_segment(g, DATA, (const uint8_t *)timeout, sizeof timeout,
                          NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->report.pc = CODE + 8;
    g->x[8] = 73; // ppoll(NULL, 0, &timeout, NULL, 0)
    g->x[2] = DATA;
    assert(ng_run(g, 1) == NG_RUNNING && g->retry && g->poll_deadline);
    assert(g->report.pc == CODE + 8 && !p.calls);
    assert(ng_run(g, 1) == NG_RUNNING && !g->retry && !g->poll_deadline);
    assert(g->report.pc == CODE + 12 && !g->x[0] && !p.calls);
    assert(ng_jit_stats(cache).fallback == 2);
    g->report.pc = CODE;
    ng_cancel(g);
    assert(ng_run(g, 64) == NG_CANCELLED && g->report.steps == 2 && !p.calls);
    ng_free(g);
    ng_jit_free(cache);
}

static void split_permissions(void) {
    Publisher p = {.allow = true};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    // The second instruction has the expected bytes but no execute permission.
    NGGuest *g = session(cache, DATA - 4);
    g->pages[DATA / NG_PAGE_SIZE].flags = NG_R;
    assert(ng_run(g, 8) == NG_FETCH_FAULT);
    assert(g->report.pc == DATA && g->report.steps == 1);
    assert(g->x[18] == 42 && !g->x[19]);
    NGJITStats stats = ng_jit_stats(cache);
    assert(!p.calls && !stats.instructions && stats.fallback == 1);
    ng_free(g);
    ng_jit_free(cache);
}

static void linked_target_permissions(void) {
    Publisher p = {.allow = true};
    NGJITCache *cache = ng_jit_create((NGJITHooks){&p, publish, release});
    assert(cache);
    NGGuest *g = session(cache, DATA);
    const uint32_t jump = 0x14000001; // b DATA
    assert(ng_map_segment(g, DATA - 4, (const uint8_t *)&jump, 4, 4, NG_X) == NG_RUNNING);
    for (unsigned i = 0; i < 2; ++i) {
        g->report.pc = DATA - 4;
        assert(ng_run(g, 3) == NG_RUNNING);
        assert(g->report.pc == DATA + 8 && g->x[19] == 43);
    }
    NGJITStats s = ng_jit_stats(cache);
    assert(s.links && s.compiled == 1 && s.hits == 1 && s.instructions == 4 && s.branches == 2);
    g->report.pc = DATA - 4;
    g->x[19] = 0;
    g->pages[DATA / NG_PAGE_SIZE].flags = NG_R;
    assert(ng_run(g, 3) == NG_FETCH_FAULT);
    assert(!g->x[19] && g->report.steps == 7 && g->report.pc == DATA);
    s = ng_jit_stats(cache);
    assert(s.instructions == 4 && s.branches == 3 && !s.fallback);
    ng_free(g);
    ng_jit_free(cache);
    assert(p.calls == 1 && p.releases == 1);
}

int main(void) {
    denied_then_remapped();
    scheduling_barriers();
    restart_and_cancel();
    split_permissions();
    linked_target_permissions();
    puts("PASS: JIT denial, stale block, permissions, task isolation, pending signal and ppoll retry");
}
