// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { CODE = 0x1000, DATA = 0x3000, SIGCHLD_GUEST = 17, VFORK = 0x4111 };

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->report.pc = CODE;
    g->step_limit = 1000;
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static int64_t call(NGGuest *g, unsigned nr, int64_t first) {
    g->x[0] = (uint64_t)first;
    g->x[1] = g->x[3] = g->x[4] = 0;
    g->x[2] = nr == 260; // WNOHANG
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING && !g->retry);
    return (int64_t)g->x[0];
}

static void through_svc(void) {
    // Each parent waits for its own child, then exits with the child's status.
    // The innermost task returns its PPID, which must be 2 rather than 1.
    static const uint32_t code[] = {
        0xd4000001, 0xb50000a0, // clone; cbnz x0,wait
        0xd2800220, 0xd4000001, // mov x0,#17; clone
        0xb5000040, 0x14000008, // cbnz x0,wait; b innermost
        0xaa1303e1, 0xd2802088, 0xd4000001, // wait: wait4(pid,x19,0,0)
        0xb9400260, 0x53087c00, // ldr w0,[x19]; lsr w0,w0,#8
        0xd2800ba8, 0xd4000001, // exit(x0)
        0xd28015a8, 0xd4000001, 0x17fffffc // innermost: getppid; b exit
    };
    NGGuest *g = session();
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    g->x[19] = DATA;
    g->x[0] = SIGCHLD_GUEST;
    g->x[8] = 220;
    while (ng_run(g, 1) == NG_RUNNING) {}
    assert(g->report.status == NG_EXITED && g->report.exit_code == 2);
    assert(!g->children && g->next_tid == 4);
    ng_free(g);
}

static void adoption(void) {
    NGGuest *g = session();
    assert(call(g, 220, SIGCHLD_GUEST) == 2);
    NGGuest *parent = ng_process_find(g, 2);
    assert(parent && call(parent, 220, SIGCHLD_GUEST) == 3);
    NGGuest *child = ng_process_find(g, 3);
    assert(child && child->ppid == 2 && child->fork_depth == 2);
    assert(call(parent, 220, SIGCHLD_GUEST) == 4);
    NGGuest *other = ng_process_find(child, 4);
    assert(other && call(g, 220, SIGCHLD_GUEST) == 5);
    assert(call(g, 260, 3) == -10 && call(other, 260, 3) == -10);
    assert(call(parent, 260, 3) == 0);
    assert(call(child, 220, SIGCHLD_GUEST) == -11);
    assert(!ng_signal_send(g, other, 9));
    assert(call(g, 260, 4) == -10);
    assert(!ng_signal_send(g, parent, 9));
    assert(call(g, 260, 2) == 2 && !ng_process_find(g, 2));
    assert(call(child, 173, 0) == 1 && other->ppid == 1);
    assert(call(g, 260, 4) == 4 && call(g, 260, 3) == 0);
    assert(call(child, 220, SIGCHLD_GUEST) == 6);
    assert(ng_process_find(g, 6)->ppid == 3);
    ng_free(g);
}

static void vfork_scope(void) {
    static const uint32_t loop[] = {0x14000000, 0x14000000, 0x14000000};
    NGGuest *g = session();
    assert(ng_map_segment(g, CODE, (const uint8_t *)loop, sizeof loop, sizeof loop,
                          NG_R | NG_X) == NG_RUNNING);
    assert(call(g, 220, SIGCHLD_GUEST) == 2);
    NGGuest *parent = ng_process_find(g, 2);
    assert(parent && call(parent, 220, VFORK) == 3);
    NGGuest *child = ng_process_find(g, 3);
    assert(child && ng_run(g, 160) == NG_RUNNING);
    assert(!parent->report.steps && child->report.steps && child->report.steps < 160);
    assert(!ng_signal_send(g, child, 9));
    assert(ng_run(g, 160) == NG_RUNNING && parent->report.steps);
    assert(call(parent, 260, -1) == 3);
    ng_free(g);
}

static void depth_limit(void) {
    NGGuest *g = session();
    NGGuest *p = g;
    for (unsigned i = 1; i <= NG_MAX_CHILDREN; ++i) {
        int64_t pid = call(p, 220, SIGCHLD_GUEST);
        assert(pid == i + 1);
        p = ng_process_find(g, (uint32_t)pid);
        assert(p && p->fork_depth == i && p->ppid == i);
    }
    assert(call(p, 220, SIGCHLD_GUEST) == -11);
    assert(!ng_signal_send(g, ng_process_find(g, 2), 9));
    assert(call(g, 260, 2) == 2);
    assert(p->fork_depth == NG_MAX_CHILDREN - 1);
    assert(call(p, 220, SIGCHLD_GUEST) == NG_MAX_CHILDREN + 2);
    ng_free(g);
}

int main(void) {
    through_svc();
    adoption();
    vfork_scope();
    depth_limit();
    puts("PASS: nested fork, lineage, wait4 ownership, orphan adoption, vfork scope and PID allocation");
    return 0;
}
