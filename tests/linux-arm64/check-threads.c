// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    FLAGS = 0x13d0f00, // shared VM/FS/files/signals, TLS, both TID stores, clear on exit
    PTID = 0x1100, CTID = 0x1104, LOCK = 0x1108, OTHER = 0x110c
};
static const uint32_t SVC = 0xd4000001u;

static NGGuest *make_guest(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->pid = g->tid = 1;
    g->report.pc = 0x4100;
    g->sp = 0x1f00;
    g->tpidr = 0x11110000;
    g->clear_child_tid = 0x1110;
    g->sigmask = 0x81;
    g->x[18] = 123;
    g->v[31][15] = 45;
    g->fpcr = 1;
    g->fpsr = 2;
    g->nzcv = 0x90000000;
    assert(ng_map_segment(g, 0x1000, NULL, 0, 4096, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static uint32_t word(NGGuest *g, uint64_t addr) {
    uint32_t val;
    assert(ng_read(g, addr, &val, 4, NG_R));
    return val;
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c,
                    uint64_t d, uint64_t e, uint64_t f) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = e;
    g->x[5] = f;
    g->x[8] = nr;
    assert(ng_execute(g, SVC) == NG_RUNNING);
    int64_t result = (int64_t)g->x[0];
    assert(ng_thread_tick(g));
    return result;
}

static void clone_and_join(void) {
    NGGuest *g = make_guest();
    assert(call(g, 220, FLAGS, 0x1801, PTID, 0, CTID, 0) == -22);
    assert(call(g, 220, FLAGS, 0x1800, PTID, 0, 0x2000, 0) == -14);
    assert(!word(g, PTID));
    uint64_t clone_pc = g->report.pc;
    assert(call(g, 220, FLAGS, 0x1800, PTID, 0x22220000, CTID, 0) == 2);
    assert(word(g, PTID) == 2 && word(g, CTID) == 2);
    assert(g->tid == 1 && g->report.pc == clone_pc + 4);
    assert(call(g, 98, CTID, 0, 2, 0, 0, 0) == 0);
    assert(g->tid == 2 && g->report.pc == clone_pc + 4);
    assert(g->x[0] == 0 && g->sp == 0x1800 && g->tpidr == 0x22220000);
    assert(g->x[18] == 123 && g->v[31][15] == 45 && g->sigmask == 0x81);
    assert(g->clear_child_tid == CTID);
    assert(call(g, 172, 0, 0, 0, 0, 0, 0) == 1);
    assert(call(g, 178, 0, 0, 0, 0, 0, 0) == 2);
    g->x[18] = 42;
    g->v[31][15] = 77;
    g->sigmask = 0;
    g->fpcr = g->fpsr = g->nzcv = 0;
    call(g, 93, 5, 0, 0, 0, 0, 0);
    assert(g->tid == 1 && g->report.pc == clone_pc + 8 && g->x[0] == 0);
    assert(word(g, CTID) == 0 && word(g, PTID) == 2);
    assert(g->x[18] == 123 && g->v[31][15] == 45 && g->sigmask == 0x81);
    assert(g->fpcr == 1 && g->fpsr == 2 && g->nzcv == 0x90000000);
    assert(g->tpidr == 0x11110000 && g->sp == 0x1f00 && g->clear_child_tid == 0x1110);
    assert(!g->threads);
    assert(call(g, 220, FLAGS, 0x1800, PTID, 0, CTID, 0) == 3);
    assert(call(g, 124, 0, 0, 0, 0, 0, 0) == 0 && g->tid == 3);
    call(g, 93, 0, 0, 0, 0, 0, 0);
    assert(!g->threads && g->tid == 1);
    g->x[8] = 93;
    g->x[0] = 42;
    assert(ng_execute(g, SVC) == NG_EXITED && g->report.exit_code == 42);
    ng_free(g);
}

static void wake_and_yield(void) {
    NGGuest *g = make_guest();
    assert(call(g, 98, LOCK, 0, 1, 0, 0, 0) == -11);
    assert(call(g, 98, OTHER + 1, 0, 0, 0, 0, 0) == -22);
    assert(call(g, 98, 0x2000, 0, 0, 0, 0, 0) == -14);
    assert(call(g, 98, LOCK, 9, 0, 0, 0, 0) == -22);
    assert(call(g, 98, LOCK, 0, 0, 0x1800, 0, 0) == -110);
    assert(call(g, 220, FLAGS, 0x1800, PTID, 0, CTID, 0) == 2);
    assert(call(g, 98, LOCK, 9 | 128, 0, 0, 0, 4) == 0 && g->tid == 2);
    assert(call(g, 98, OTHER, 1 | 128, 1, 0, 0, 0) == 0);
    assert(call(g, 98, LOCK, 1, 1, 0, 0, 0) == 0);
    assert(call(g, 98, LOCK, 10 | 128, 1, 0, 0, 2) == 0);
    assert(call(g, 98, LOCK, 10 | 128, 1, 0, 0, 4) == 1);
    assert(call(g, 98, LOCK, 1 | 128, 1, 0, 0, 0) == 0);
    uint64_t resume = g->report.pc + 4;
    assert(call(g, 124, 0, 0, 0, 0, 0, 0) == 0 && g->tid == 1);
    g->exclusive_size = 4;
    for (int i = 0; g->tid == 1 && i < 512; ++i) assert(ng_thread_tick(g));
    assert(g->tid == 2 && g->report.pc == resume && !g->exclusive_size);
    ng_free(g);
}

static void deadlock(void) {
    NGGuest *g = make_guest();
    const uint32_t insn = SVC;
    assert(ng_map_segment(g, g->report.pc, (const uint8_t *)&insn, 4, 4, NG_R | NG_X) == NG_RUNNING);
    g->x[8] = 98;
    g->x[0] = LOCK;
    g->step_limit = 10;
    assert(ng_run(g, 10) == NG_THREAD_DEADLOCK && g->report.steps == 1);
    ng_free(g);
}

int main(void) {
    clone_and_join();
    wake_and_yield();
    deadlock();
    puts("PASS: guest threads, TLS and CPU state, child TID join, futex keys, yield and deadlock");
    return 0;
}
