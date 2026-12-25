// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    CODE = 0x1000, DATA = 0x2000, CTID = DATA + 4, STATUS = DATA + 8,
    LEADER_SP = 0x2f00, WORKER_SP = 0x2800, LEADER_TLS = 0x2100, WORKER_TLS = 0x2200,
    THREAD_FLAGS = 0x1290f00, // shared VM/FS/files/sighand, thread, TLS, child TID and clear
};

static uint32_t word(const NGGuest *g, uint64_t addr) {
    uint32_t value;
    assert(ng_read(g, addr, &value, sizeof value, NG_R));
    return value;
}

static int64_t svc(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b,
                   uint64_t c, uint64_t d, uint64_t e) {
    g->x[8] = nr;
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = e;
    assert(ng_execute(g, 0xd4000001u) == NG_RUNNING && !g->retry);
    int64_t result = (int64_t)g->x[0];
    assert(ng_thread_tick(g));
    return result;
}

static NGGuest *session(void) {
    static const uint32_t code[] = {
        0xd4000001,                         // svc: clone or wait4
        0xd2800540, 0xb9000260,             // mov x0,#42; str w0,[x19]
        0xd2800ba8, 0xd4000001              // exit(42)
    };
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->step_limit = 4096;
    g->sp = LEADER_SP;
    g->tpidr = LEADER_TLS;
    g->x[18] = 17;
    g->x[19] = DATA;
    g->report.pc = CODE;
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    assert(svc(g, 220, THREAD_FLAGS, WORKER_SP, 0, WORKER_TLS, CTID) == 2);
    assert(word(g, CTID) == 2 && g->threads);
    return g;
}

static void from_worker(void) {
    NGGuest *g = session();
    assert(svc(g, 124, 0, 0, 0, 0, 0) == 0 && g->tid == 2);
    g->x[18] = 91;
    g->v[4][15] = 53;
    g->sigmask = 4;
    g->sigactions[13][0] = 1; // SIGPIPE ignored
    g->pending_signals = 4;
    g->nzcv = 0xa0000000u;
    assert(svc(g, 220, 0x100011, 0, CODE, 0, 0) == -14); // parent_tid points into RX
    assert(g->threads && g->tid == 2 && word(g, CTID) == 2);
    g->report.pc = CODE;
    int64_t pid = svc(g, 220, 17, 0, 0, 0, 0);
    assert(pid > 2);
    NGGuest *child = ng_process_find(g, (uint32_t)pid);
    assert(child && child->pid == pid && child->tid == pid && child->ppid == 1);
    assert(!child->threads && !child->clear_child_tid && !child->pending_signals);
    assert(child->report.pc == CODE + 4 && child->x[0] == 0);
    assert(child->sp == WORKER_SP && child->tpidr == WORKER_TLS);
    assert(child->x[18] == 91 && child->v[4][15] == 53);
    assert(child->nzcv == 0xa0000000u && child->sigmask == 4);
    assert(child->sigactions[13][0] == 1);
    child->sigactions[13][0] = 0;
    assert(g->sigactions[13][0] == 1);
    assert(word(child, CTID) == 2 && g->clear_child_tid == CTID);
    assert(g->tid == 2 && g->pid == 1 && g->pending_signals == 4);
    g->pending_signals = 0;
    assert(svc(g, 124, 0, 0, 0, 0, 0) == 0 && g->tid == 1);
    assert(g->x[18] == 17 && g->sp == LEADER_SP && g->tpidr == LEADER_TLS);
    assert(!g->sigmask && !g->v[4][15] && !g->nzcv);

    // The thread-group leader can reap a worker's child.
    g->report.pc = CODE;
    g->x[8] = 260;
    g->x[0] = (uint64_t)pid;
    g->x[1] = STATUS;
    g->x[2] = g->x[3] = 0;
    do {
        assert(ng_run(g, 1) == NG_RUNNING);
    } while (g->report.pc == CODE);
    assert(g->tid == 1 && g->x[0] == (uint64_t)pid && word(g, STATUS) == (42 << 8));
    assert(!word(g, DATA) && word(g, CTID) == 2 && !ng_process_find(g, (uint32_t)pid));
    assert(svc(g, 124, 0, 0, 0, 0, 0) == 0 && g->tid == 2);
    assert(g->x[18] == 91 && g->sigmask == 4);
    svc(g, 93, 0, 0, 0, 0, 0);
    assert(g->tid == 1 && !g->threads && !word(g, CTID));
    ng_free(g);
}

static void blocked_leader(void) {
    NGGuest *g = session();
    assert(svc(g, 98, CTID, 0, 2, 0, 0) == 0 && g->tid == 2);
    g->report.pc = CODE;
    int64_t pid = svc(g, 220, 17, 0, 0, 0, 0);
    assert(pid > 2);
    NGGuest *child = ng_process_find(g, (uint32_t)pid);
    assert(child && !child->threads);
    assert(svc(child, 98, CTID, 1, 1, 0, 0) == 0);
    svc(g, 93, 0, 0, 0, 0, 0);
    assert(g->tid == 1 && !word(g, CTID) && word(child, CTID) == 2);
    int64_t tid = svc(g, 220, THREAD_FLAGS, WORKER_SP, 0, WORKER_TLS, CTID);
    assert(tid > 2 && tid != pid && word(g, CTID) == tid);
    ng_free(g);
}

static void from_leader(void) {
    static const uint32_t code[] = {
        0xd4000001, 0xb4000200,             // clone thread; cbz x0,worker
        0xd2800220, 0xd2800001,             // mov x0,#17; mov x1,#0
        0xd4000001, 0xb4000200,             // clone process; cbz x0,child
        0xaa1503e1, 0xd2800002, 0xd2800003, // x1=status; x2=x3=0
        0xd2802088, 0xd4000001,             // wait4
        0xd2800f88, 0xd4000001,             // sched_yield
        0xb94002a0, 0x53087c00,             // ldr w0,[x21]; lsr w0,w0,#8
        0xd2800ba8, 0xd4000001,             // exit(status >> 8)
        0x52800c60, 0xb9000260,             // worker: *x19 = 99
        0xd2800ba8, 0xd4000001,
        0x52800540, 0xb9000260,             // child: *x19 = 42
        0xd2800ba8, 0xd4000001
    };
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->step_limit = 4096;
    g->report.pc = CODE;
    g->sp = LEADER_SP;
    g->x[0] = THREAD_FLAGS;
    g->x[1] = WORKER_SP;
    g->x[3] = WORKER_TLS;
    g->x[4] = CTID;
    g->x[8] = 220;
    g->x[19] = DATA;
    g->x[21] = STATUS;
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    while (ng_run(g, 3) == NG_RUNNING) {}
    assert(g->report.status == NG_EXITED && g->report.exit_code == 42);
    assert(!word(g, CTID) && word(g, DATA) == 99 && word(g, STATUS) == (42 << 8));
    ng_free(g);
}

int main(void) {
    from_leader();
    from_worker();
    blocked_leader();
    puts("PASS: leader and worker fork, caller-only CPU and TLS, wait4, futex isolation and TIDs");
    return 0;
}
