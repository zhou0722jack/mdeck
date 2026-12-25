// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { CODE = 0x1000, PRIVATE = 0x3000, STATUS = PRIVATE + 4, CHILDREN = NG_MAX_CHILDREN };

static NGGuest *session(const uint32_t *code, size_t length, uint64_t *shared) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->report.pc = CODE;
    g->pid = g->tid = 1;
    g->step_limit = 50000;
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, length, length, NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, PRIVATE, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->x[1] = NG_PAGE_SIZE;
    g->x[2] = 3;    // PROT_READ | PROT_WRITE
    g->x[3] = 0x21; // MAP_SHARED | MAP_ANONYMOUS
    g->x[4] = UINT64_MAX;
    int64_t addr = ng_vm_call(g, 222);
    assert(addr > 0);
    *shared = (uint64_t)addr;
    return g;
}

static uint32_t word(const NGGuest *g, uint64_t addr) {
    uint32_t value;
    assert(ng_read(g, addr, &value, sizeof value, NG_R));
    return value;
}

static void store(NGGuest *g, uint64_t addr, uint32_t value) {
    assert(ng_write(g, addr, &value, sizeof value));
}

static int64_t spawn(NGGuest *g, uint64_t slot, bool fault) {
    g->report.pc = CODE;
    g->x[0] = 17;
    g->x[1] = g->x[2] = g->x[3] = g->x[4] = 0;
    g->x[8] = 220;
    g->x[19] = PRIVATE;
    g->x[20] = slot;
    g->x[22] = fault;
    assert(ng_process_call(g, 220) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static int64_t poll_child(NGGuest *g, int64_t pid) {
    g->x[0] = (uint64_t)pid;
    g->x[1] = STATUS;
    g->x[2] = 1; // WNOHANG
    g->x[3] = 0;
    assert(ng_process_call(g, 260) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static void reap(NGGuest *g, int64_t wanted, int64_t pid, uint32_t expected) {
    // Run the blocking wait through SVC, preserving the scheduler's retry path.
    g->report.pc = CODE;
    g->x[0] = (uint64_t)wanted;
    g->x[1] = STATUS;
    g->x[2] = g->x[3] = 0;
    g->x[8] = 260;
    do {
        assert(ng_run(g, 1) == NG_RUNNING);
    } while (g->report.pc == CODE);
    assert(g->report.pc == CODE + 4 && (int64_t)g->x[0] == pid);
    assert(word(g, STATUS) == expected);
    assert(poll_child(g, pid) == -10); // ECHILD after a successful wait
}

static void siblings(void) {
    const uint32_t code[] = {
        0xd4000001,             // svc: clone or wait4
        0xb9400261, 0xb9000681, // child: ldr w1,[x19]; str w1,[x20,#4]
        0xb9400282, 0xb9000262, // ldr w2,[x20]; str w2,[x19]
        0xb9400260, 0xb9000a80, // ldr w0,[x19]; str w0,[x20,#8]
        0xd2800020, 0xaa1303e1, // mov x0,#1; mov x1,x19
        0xd2800022, 0xd2800808, // mov x2,#1; mov x8,#64
        0xd4000001, 0xb9400260, // write(1,x19,1); ldr w0,[x19]
        0xb5000076,             // cbnz x22, fault
        0xd2800ba8, 0xd4000001, // exit(w0)
        0xd61f03e0              // fault: br xzr
    };
    uint64_t shared;
    NGGuest *g = session(code, sizeof code, &shared);
    int64_t pid[CHILDREN];
    g->report.output[0] = 'A';
    g->report.output_size = 1;
    store(g, STATUS, 0x9876);
    for (unsigned i = 0; i < CHILDREN; ++i) {
        store(g, PRIVATE, 100 + i);
        pid[i] = spawn(g, shared + 16 * i, i == 2);
        assert(pid[i] > 1);
        for (unsigned j = 0; j < i; ++j) assert(pid[i] != pid[j]);
    }
    assert(spawn(g, shared, false) == -11); // EAGAIN at the per-session limit
    assert(poll_child(g, -1) == 0 && word(g, STATUS) == 0x9876);
    store(g, PRIVATE, 999);
    for (unsigned i = 0; i < CHILDREN; ++i) {
        assert(poll_child(g, pid[i]) == 0);
        store(g, shared + 16 * i, 40 + i);
    }
    for (int i = CHILDREN - 1; i >= 0; --i) {
        reap(g, pid[i], pid[i], i == 2 ? 11u : (40u + i) << 8);
        assert(word(g, PRIVATE) == 999);
        assert(word(g, shared + 16 * i + 4) == 100u + i);
        assert(word(g, shared + 16 * i + 8) == 40u + i);
        if (i == CHILDREN - 1) {
            int64_t replacement = spawn(g, shared + 16 * CHILDREN, false);
            assert(replacement > 1);
            store(g, shared + 16 * CHILDREN, 77);
            reap(g, replacement, replacement, 77u << 8);
        }
    }
    assert(poll_child(g, -1) == -10);
    // Concurrent writes may arrive in any order. Each child contributes one byte.
    assert(g->report.output_size == CHILDREN + 2 && g->report.output[0] == 'A');
    unsigned counts[256] = {0};
    for (size_t i = 1; i < g->report.output_size; ++i) ++counts[g->report.output[i]];
    for (unsigned i = 0; i < CHILDREN; ++i) assert(counts[40 + i] == 1);
    assert(counts[77] == 1);
    ng_free(g);
}

static void wait_any(void) {
    const uint32_t code[] = {
        0xd4000001,             // svc: clone or wait4
        0xb9400280, 0x34ffffe0, // ldr w0,[x20]; cbz w0, previous
        0xd2800ba8, 0xd4000001  // exit(w0)
    };
    uint64_t shared;
    NGGuest *g = session(code, sizeof code, &shared);
    int64_t first = spawn(g, shared, false);
    int64_t second = spawn(g, shared + 4, false);
    assert(first > 1 && second > 1 && first != second);
    store(g, shared + 4, 8);
    reap(g, -1, second, 8u << 8); // The earlier sibling is still spinning.
    assert(poll_child(g, first) == 0);
    store(g, shared, 7);
    reap(g, -1, first, 7u << 8);
    ng_free(g);
}

static void handshake(void) {
    const uint32_t code[] = {
        0xd4000001, 0xb50000a0, // clone; cbnz x0, parent
        0xb9400280, 0x34ffffe0, // child: ldr w0,[x20]; cbz w0, child
        0xd2800ba8, 0xd4000001, // exit(w0)
        0xd2800541, 0xb9000281, // parent: mov x1,#42; str w1,[x20]
        0xaa1303e1, 0xd2802088, // mov x1,x19; mov x8,#260
        0xd4000001,             // wait4(pid,x19,0,0)
        0xd2800ba8, 0xd4000001  // exit(wait_result)
    };
    uint64_t shared;
    NGGuest *g = session(code, sizeof code, &shared);
    g->x[0] = 17;
    g->x[1] = g->x[2] = g->x[3] = g->x[4] = 0;
    g->x[8] = 220;
    g->x[19] = STATUS;
    g->x[20] = shared;
    while (ng_run(g, 7) == NG_RUNNING) {}
    assert(g->report.status == NG_EXITED && g->report.exit_code == 2);
    assert(word(g, STATUS) == (42 << 8));
    ng_free(g);
}

static void creation_and_blocking(void) {
    const uint32_t code[] = {0xd4000001, 0xd4000001};
    uint64_t shared;
    NGGuest *g = session(code, sizeof code, &shared);
    // Invalid parent_tid must not publish a child_tid through the shared page.
    g->x[0] = 0x1100011;
    g->x[1] = 0;
    g->x[2] = CODE;
    g->x[4] = shared;
    assert(ng_process_call(g, 220) == NG_RUNNING && (int64_t)g->x[0] == -14);
    assert(!word(g, shared) && !g->children);

    g->x[0] = PRIVATE;
    g->x[1] = 0;
    assert(!ng_fs_call(g, 59));
    assert(spawn(g, shared, false) == 2);
    // Both tasks wait for a byte from an empty pipe and retain a writer.
    for (unsigned i = 0; i < 2; ++i) {
        NGGuest *task = ng_process_at(g, i);
        task->x[0] = word(g, PRIVATE);
        task->x[1] = shared;
        task->x[2] = 1;
        task->x[8] = 63;
    }
    assert(ng_run(g, 32) == NG_THREAD_DEADLOCK);
    assert(g->report.steps < 32 && g->report.pc == CODE);
    ng_free(g);
}

int main(void) {
    creation_and_blocking();
    siblings();
    wait_any();
    handshake();
    puts("PASS: sibling PIDs, WNOHANG, reverse wait4, slot reuse, faults and shared/private pages");
    return 0;
}
