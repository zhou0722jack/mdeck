// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    CODE = 0x1000, LOCK = 0x2000, TS = 0x2010, WAIT = 0, WAKE = 1,
    WAIT_BITS = 9, PRIVATE = 128, REALTIME = 256, EPOCH = 1704067200
};

static NGGuest *session(void) {
    static const uint32_t code[] = {
        0xd4000001,              // svc: futex
        0xd2800ba8, 0xd4000001   // exit(x0)
    };
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->step_limit = 100;
    g->report.pc = CODE;
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, LOCK, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static void ts(NGGuest *g, int64_t seconds, int64_t nanos) {
    int64_t pair[] = {seconds, nanos};
    assert(ng_write(g, TS, pair, sizeof pair));
}

static int64_t svc(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[5] = nr == 98 ? 4 : 0;
    g->x[8] = nr;
    assert(ng_execute(g, 0xd4000001) == NG_RUNNING);
    int64_t value = (int64_t)g->x[0];
    assert(ng_thread_tick(g));
    return value;
}

static void errors(void) {
    NGGuest *g = session();
    assert(svc(g, 98, LOCK, WAIT, 0, 0x3000) == -14);
    ts(g, 0, 1000000000);
    assert(svc(g, 98, LOCK, WAIT_BITS, 0, TS) == -22);
    ts(g, -1, 0);
    assert(svc(g, 98, LOCK, WAIT, 0, TS) == -22);
    ts(g, 0, -1);
    assert(svc(g, 98, LOCK, WAIT, 0, TS) == -22);
    ts(g, 0, 0);
    assert(svc(g, 98, LOCK, WAIT, 1, TS) == -11);
    assert(svc(g, 98, LOCK, WAIT, 0, TS) == -110);
    g->report.steps = 20;
    ts(g, 0, 20000);
    assert(svc(g, 98, LOCK, WAIT_BITS, 0, TS) == -110);
    ts(g, EPOCH - 1, 0);
    assert(svc(g, 98, LOCK, WAIT_BITS | REALTIME, 0, TS) == -110);
    assert(!g->threads && !g->futex_waiting && !g->futex_deadline);
    ng_free(g);
}

static void elapsed(unsigned op, int64_t sec, int64_t nsec, uint64_t deadline) {
    NGGuest *g = session();
    ts(g, sec, nsec);
    g->x[8] = 98;
    g->x[0] = LOCK;
    g->x[1] = op;
    g->x[3] = TS;
    g->x[5] = 4;
    assert(ng_run(g, 1) == NG_RUNNING && g->report.pc == CODE + 4);
    assert(g->futex_waiting && g->futex_deadline == deadline);
    assert(ng_run(g, 2) == NG_EXITED && g->report.exit_code == 146); // -ETIMEDOUT
    assert(g->report.steps == 3 && !g->threads && !g->futex_waiting && !g->futex_deadline);
    assert(g->idle_us == deadline - 1);
    ng_free(g);
}

static void threads(void) {
    NGGuest *g = session();
    assert(svc(g, 220, 0x10f00, 0, 0, 0) == 2);
    ts(g, 0, 9000);
    assert(!svc(g, 98, LOCK, WAIT | PRIVATE, 0, TS) && g->tid == 2);
    g->report.steps = 8;
    assert(svc(g, 98, LOCK, WAKE | PRIVATE, 1, 0) == 1);
    assert(!g->futex_deadline);
    assert(!svc(g, 124, 0, 0, 0, 0) && g->tid == 1 && !g->x[0]);
    assert(!svc(g, 98, LOCK, WAIT, 0, TS) && g->tid == 2);
    ts(g, 0, 20000);
    assert(!svc(g, 98, LOCK, WAIT, 0, TS) && g->futex_waiting);
    assert(ng_timer_skip(g) && ng_time_us(g) == 17);
    ng_futex_expire(g);
    assert(!g->futex_waiting && g->tid == 1 && (int64_t)g->x[0] == -110);
    assert(g->futex_deadline == 28);
    g->report.steps += 11;
    assert(!svc(g, 98, LOCK, WAKE, 1, 0)); // Timed-out waiter cannot wake twice.
    assert(!svc(g, 124, 0, 0, 0, 0) && g->tid == 2 && (int64_t)g->x[0] == -110);
    ng_free(g);
}

static void processes(void) {
    NGGuest *g = session();
    int64_t address = svc(g, 222, 0, NG_PAGE_SIZE, 3, 0x21);
    assert(address > 0);
    g->report.pc = CODE;
    assert(svc(g, 220, 17, 0, 0, 0) == 2);
    NGGuest *c = ng_process_find(g, 2);
    assert(c);
    ts(c, 0, 5000);
    assert(!svc(c, 98, address, WAIT, 0, TS) && c->futex_waiting);
    assert(svc(g, 98, address, WAKE, 1, 0) == 1 && !c->futex_deadline);
    c->report.pc = CODE;
    assert(!svc(c, 98, address, WAIT, 0, TS));
    g->report.pc = CODE;
    ts(g, 0, 15000);
    assert(!svc(g, 98, address, WAIT, 0, TS) && g->futex_waiting);
    assert(ng_run(g, 12) == NG_EXITED && g->report.exit_code == 146);
    assert(c->report.status == NG_EXITED && c->report.exit_code == 146);
    assert(ng_time_us(g) >= 15 && ng_time_us(c) == ng_time_us(g));
    ng_free(g);
}

static void interrupted(void) {
    NGGuest *g = session();
    ts(g, 0, 5000);
    assert(!svc(g, 98, LOCK, WAIT, 0, TS) && g->futex_waiting);
    ng_futex_interrupt(g);
    assert(!g->futex_waiting && !g->futex_deadline && !g->threads);
    g->report.steps = 10;
    ng_futex_expire(g);
    assert((int64_t)g->x[0] == -4);
    ng_free(g);
}

static void process_threads(void) {
    NGGuest *g = session();
    int64_t address = svc(g, 222, 0, NG_PAGE_SIZE, 3, 0x21);
    assert(address > 0);
    assert(svc(g, 220, 17, 0, 0, 0) == 2);
    NGGuest *c = ng_process_find(g, 2);
    assert(c && svc(c, 220, 0x10f00, 0, 0, 0) == 3);
    ts(c, 0, 50000);
    assert(!svc(c, 98, address, WAIT, 0, TS) && c->tid == 3);
    assert(!svc(c, 98, address, WAIT, 0, TS) && c->futex_waiting);
    assert(svc(g, 98, address, WAKE, 1, 0) == 1 && !c->futex_waiting);
    assert(c->tid == 2 && !c->x[0] && c->futex_deadline == 50);
    // A replacement at the same address must not inherit the old waiters.
    assert(svc(c, 222, address, NG_PAGE_SIZE, 3, 0x31) == address);
    assert(!svc(c, 98, address, WAKE, 1, 0));
    assert(svc(g, 98, address, WAKE, 1, 0) == 1 && !c->futex_deadline);
    assert(!svc(c, 124, 0, 0, 0, 0) && c->tid == 3 && !c->x[0]);
    assert(!svc(c, 98, address, WAIT, 0, TS) && c->tid == 2);
    g->report.steps += 50;
    assert(!svc(c, 98, address, WAKE, 1, 0));
    assert(!svc(c, 124, 0, 0, 0, 0) && c->tid == 3 && (int64_t)c->x[0] == -110);
    ng_free(g);
}

int main(void) {
    errors();
    elapsed(WAIT, 86400, 1, UINT64_C(86400000002));
    elapsed(WAIT | PRIVATE, 0, 1, 2);
    elapsed(WAIT_BITS, 0, 2500, 3);
    elapsed(WAIT_BITS | REALTIME, EPOCH, 2500, 3);
    elapsed(WAIT, INT64_MAX, 0, UINT64_MAX);
    threads();
    processes();
    process_threads();
    interrupted();
    puts("PASS: virtual futex timeouts, clock selection, early wake, task and process scheduling");
    return 0;
}
