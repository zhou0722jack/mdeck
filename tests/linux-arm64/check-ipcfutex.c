// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    CODE = 0x1000, WAIT = 0, WAKE = 1, WAIT_BITS = 9, WAKE_BITS = 10,
    PRIVATE = 128, SHARED_ANON = 0x21, FIXED = 0x10
};

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c,
                    uint64_t d, uint64_t f) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = 0;
    g->x[5] = f;
    g->x[8] = nr;
    assert(ng_execute(g, 0xd4000001) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static NGGuest *session(uint64_t *addr) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->step_limit = 100;
    int64_t base = call(g, 222, 0, NG_PAGE_SIZE, 3, SHARED_ANON, 0);
    assert(base > 0 && base % NG_PAGE_SIZE == 0);
    *addr = (uint64_t)base + 12;
    return g;
}

static NGGuest *child(NGGuest *g) {
    int64_t pid = call(g, 220, 17, 0, 0, 0, 0);
    assert(pid > 1);
    NGGuest *c = ng_process_find(g, (uint32_t)pid);
    assert(c);
    return c;
}

static void shared_keys(void) {
    uint64_t addr;
    NGGuest *g = session(&addr);
    NGGuest *a = child(g), *b = child(g);
    assert(call(a, 98, addr, WAIT, 1, 0, 0) == -11);
    assert(call(a, 98, addr, WAIT_BITS, 0, 0, 0) == -22);
    assert(call(a, 98, addr, WAIT, 0, addr, 0) == -110);
    assert(!a->futex_waiting);
    assert(call(a, 98, addr, WAIT_BITS, 0, 0, 4) == 0);
    assert(call(b, 98, addr, WAIT, 0, 0, 0) == 0);
    assert(a->futex_waiting && b->futex_waiting);
    assert(call(g, 98, addr + 4, WAKE, 2, 0, 0) == 0);
    assert(call(g, 98, addr, WAKE | PRIVATE, 2, 0, 0) == 0);
    assert(call(g, 98, addr, WAKE_BITS, 2, 0, 2) == 1);
    assert(a->futex_waiting && !b->futex_waiting);
    assert(call(b, 98, addr, WAKE_BITS, 1, 0, 4) == 1);
    assert(!a->futex_waiting && !b->futex_waiting);
    assert(call(a, 98, addr, WAIT, 0, 0, 0) == 0);
    assert(call(b, 98, addr, WAIT, 0, 0, 0) == 0);
    assert(call(g, 98, addr, WAKE, 1, 0, 0) == 1);
    assert(a->futex_waiting != b->futex_waiting);
    assert(call(g, 98, addr, WAKE, 2, 0, 0) == 1);
    assert(!a->futex_waiting && !b->futex_waiting);

    assert(call(a, 98, addr, WAIT, 0, 0, 0) == 0);
    int64_t base = (int64_t)addr - 12;
    assert(call(g, 222, base, NG_PAGE_SIZE, 3, SHARED_ANON | FIXED, 0) == base);
    assert(call(g, 98, addr, WAKE, 1, 0, 0) == 0 && a->futex_waiting);
    assert(call(b, 98, addr, WAKE, 1, 0, 0) == 1 && !a->futex_waiting);
    assert(call(a, 98, addr, WAIT, 0, 0, 0) == 0);
    assert(ng_signal_send(g, a, 9) == 0 && a->report.status == NG_EXITED);
    assert(call(b, 98, addr, WAKE, 1, 0, 0) == 0);
    ng_free(g);
}

static void threaded_wait(void) {
    uint64_t addr;
    NGGuest *g = session(&addr);
    // VM | FS | FILES | SIGHAND | THREAD. No thread can park its whole process.
    assert(call(g, 220, 0x10f00, 0, 0, 0, 0) == 2);
    assert(call(g, 98, addr, WAIT, 0, 0, 0) == 0);
    assert(ng_thread_tick(g) && g->tid == 2 && !g->futex_waiting);
    assert(call(g, 98, addr, PRIVATE | WAKE, 1, 0, 0) == 0);
    assert(call(g, 98, addr, WAKE, 1, 0, 0) == 1);
    assert(!call(g, 124, 0, 0, 0, 0, 0) && ng_thread_tick(g) && g->tid == 1);
    assert(g->threads && !g->futex_waiting);
    assert(call(g, 98, addr, PRIVATE | WAIT, 0, 0, 0) == 0);
    assert(ng_thread_tick(g) && g->tid == 2 && !g->futex_waiting);
    assert(call(g, 98, addr, PRIVATE | WAKE, 1, 0, 0) == 1);
    ng_free(g);
}

static void scheduled_wake(void) {
    uint64_t addr;
    NGGuest *g = session(&addr);
    const uint32_t code[] = {
        0xd503201f, 0xd503201f, 0xd503201f, // child delays its wake
        0xd4000001,                         // svc: child wakes, parent waits
        0xd2800ba8, 0xd4000001              // exit(futex_result)
    };
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    NGGuest *c = child(g);
    c->report.pc = CODE;
    c->x[8] = 98;
    c->x[0] = addr;
    c->x[1] = WAKE;
    c->x[2] = 1;
    g->report.pc = CODE + 12;
    assert(call(g, 98, addr, WAIT, 0, 0, 0) == 0 && g->futex_waiting);
    assert(ng_run(g, 2) == NG_RUNNING && g->report.pc == CODE + 16);
    assert(g->futex_waiting);
    assert(ng_run(g, 30) == NG_EXITED);
    assert(!g->futex_waiting && g->report.exit_code == 0);
    ng_free(g);
}

static void deadlock(bool forked) {
    uint64_t addr;
    NGGuest *g = session(&addr);
    if (forked) {
        NGGuest *c = child(g);
        assert(call(c, 98, addr, WAIT, 0, 0, 0) == 0 && c->futex_waiting);
    }
    assert(call(g, 98, addr, WAIT, 0, 0, 0) == 0 && g->futex_waiting);
    assert(ng_run(g, 10) == NG_THREAD_DEADLOCK);
    ng_free(g);
}

int main(void) {
    shared_keys();
    threaded_wait();
    scheduled_wake();
    deadlock(false);
    deadlock(true);
    puts("PASS: process futex wait/wake, masks, backing identity and scheduler resume");
    return 0;
}
