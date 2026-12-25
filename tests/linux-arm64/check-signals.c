// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { DATA = 0x3000, SIGTERM_BIT = 1 << 14 };

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->step_limit = 100;
    g->report.pc = 0x1000;
    const uint32_t code[] = {0xd4000001, 0x14000000}; // svc; b .
    assert(ng_map_segment(g, g->report.pc, (const uint8_t *)code, sizeof code,
                          sizeof code, NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b,
                    uint64_t c, uint64_t d) {
    g->x[8] = nr;
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    assert(ng_syscall(g) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static void dispositions(void) {
    NGGuest *g = session();
    assert(call(g, 129, 1, 0, 0, 0) == 0);
    assert(call(g, 129, 1, -1, 0, 0) == -22);
    assert(call(g, 129, 1, 65, 0, 0) == -22);
    assert(call(g, 129, 2, 0, 0, 0) == -3);
    assert(call(g, 129, -1, 15, 0, 0) == -38);
    assert(call(g, 129, 1, 19, 0, 0) == -38);
    assert(call(g, 129, 1, 64, 0, 0) == -38);
    assert(call(g, 129, 1, 17, 0, 0) == 0);
    assert(call(g, 129, 1, 28, 0, 0) == 0);
    uint64_t action[4] = {1}; // SIG_IGN
    assert(ng_write(g, DATA, action, sizeof action));
    assert(call(g, 134, 13, DATA, 0, 8) == 0);
    assert(call(g, 129, 1, 13, 0, 0) == 0);
    action[0] = 0x1000;
    assert(ng_write(g, DATA, action, sizeof action));
    assert(call(g, 134, 2, DATA, 0, 8) == 0);
    assert(call(g, 129, 1, 2, 0, 0) == -38);
    assert(!g->term_signal && !g->pending_signals && g->report.status == NG_RUNNING);
    g->x[8] = 129;
    g->x[0] = 1;
    g->x[1] = 15;
    assert(ng_run(g, 1) == NG_EXITED && g->term_signal == 15);
    assert(ng_run(g, 1) == NG_EXITED && g->report.steps == 1);
    ng_free(g);
}

static void masked_signal(void) {
    NGGuest *g = session();
    uint64_t blocked = SIGTERM_BIT;
    assert(ng_write(g, DATA, &blocked, sizeof blocked));
    assert(call(g, 135, 0, DATA, 0, 8) == 0); // SIG_BLOCK
    assert(call(g, 129, 1, 15, 0, 0) == 0);
    assert(call(g, 129, 1, 15, 0, 0) == 0);
    assert(g->pending_signals == SIGTERM_BIT && g->report.status == NG_RUNNING);
    uint64_t pending;
    assert(call(g, 136, DATA + 8, 4, 0, 0) == -22);
    assert(call(g, 136, 0x1000, 8, 0, 0) == -14);
    assert(call(g, 136, DATA + 8, 8, 0, 0) == 0);
    assert(ng_read(g, DATA + 8, &pending, sizeof pending, NG_R));
    assert(pending == SIGTERM_BIT && g->pending_signals == pending);
    g->x[8] = 135;
    g->x[0] = 1; // SIG_UNBLOCK
    g->x[1] = DATA;
    g->x[2] = 0;
    g->x[3] = 8;
    assert(ng_run(g, 4) == NG_EXITED);
    assert(!g->pending_signals && g->term_signal == 15 && g->report.exit_code == 143);
    ng_free(g);

    g = session();
    g->sigmask = SIGTERM_BIT;
    assert(call(g, 129, 1, 15, 0, 0) == 0);
    uint64_t ignore[4] = {1};
    assert(ng_write(g, DATA, ignore, sizeof ignore));
    assert(call(g, 134, 15, DATA, 0, 8) == 0);
    assert(call(g, 136, DATA, 8, 0, 0) == 0);
    assert(ng_read(g, DATA, &pending, sizeof pending, NG_R) && !pending);
    assert(!g->pending_signals && g->report.status == NG_RUNNING);
    ng_free(g);
}

static void child_wait(int sig) {
    NGGuest *g = session();
    if (sig == 9) g->sigmask = UINT64_MAX;
    assert(call(g, 220, 17, 0, 0, 0) == 2);
    assert(call(g, 129, 2, 0, 0, 0) == 0);
    assert(call(g, 129, 2, sig, 0, 0) == 0);
    assert(call(g, 260, 2, DATA, 0, 0) == 2);
    uint32_t status;
    assert(ng_read(g, DATA, &status, sizeof status, NG_R));
    assert(status == (uint32_t)sig);
    assert(call(g, 129, 2, 0, 0, 0) == -3);
    assert(g->report.status == NG_RUNNING && !g->term_signal);
    ng_free(g);
}

int main(void) {
    dispositions();
    masked_signal();
    child_wait(2);
    child_wait(9);
    child_wait(13);
    child_wait(15);
    puts("PASS: virtual kill, ignored and masked signals, pending delivery and wait status");
    return 0;
}
