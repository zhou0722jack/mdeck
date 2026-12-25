// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
    assert(call(g, 129, 1, 2, 0, 0) == 0);
    assert(g->pending_signals == 2);
    action[0] = 1;
    assert(ng_write(g, DATA, action, sizeof action));
    assert(call(g, 134, 2, DATA, 0, 8) == 0);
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

enum { HANDLER = 0x5000, TOP = 0xc000, USR1 = 10, USR2 = 12 };

static NGGuest *with_handler(void) {
    NGGuest *g = session();
    const uint32_t body[] = {
        0xb9000260, // str w0,[x19]
        0xd2800545, // mov x5,#42
        0xd65f03c0, // ret
        0xd2801168, 0xd4000001 // explicit restorer
    };
    assert(ng_map_segment(g, HANDLER, (const uint8_t *)body, sizeof body, sizeof body,
                          NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, TOP - 4 * NG_PAGE_SIZE, NULL, 0, 4 * NG_PAGE_SIZE,
                          NG_R | NG_W) == NG_RUNNING);
    uint64_t action[4] = {HANDLER, 4, 0, SIGTERM_BIT | (1u << 8) | (1u << 18)};
    assert(ng_write(g, DATA, action, sizeof action));
    assert(!call(g, 134, USR1, DATA, 0, 8));
    action[1] = 0x04000000u | 0x40000000u | 0x80000000u; // RESTORER, NODEFER, RESETHAND
    action[2] = HANDLER + 12;
    assert(ng_write(g, DATA, action, sizeof action));
    assert(!call(g, 134, USR2, DATA, 0, 8));
    g->x[19] = DATA + 64;
    g->sp = TOP;
    return g;
}

static uint32_t word(NGGuest *g, uint64_t addr) {
    uint32_t result;
    assert(ng_read(g, addr, &result, sizeof result, NG_R));
    return result;
}

static void nested_delivery(void) {
    NGGuest *g = with_handler();
    g->x[0] = 1;
    g->x[1] = USR1;
    g->x[8] = 129;
    g->x[5] = 17;
    g->x[30] = 123;
    g->nzcv = 0x90000000;
    g->fpcr = 1234;
    g->fpsr = 5432;
    g->sigmask = 2;
    memset(g->v, 0xda, sizeof g->v);
    assert(ng_run(g, 1) == NG_RUNNING && g->report.pc == 0x1004);
    uint64_t before[31];
    memcpy(before, g->x, sizeof before);
    assert(ng_run(g, 1) == NG_RUNNING && g->report.pc == HANDLER + 4);
    assert(word(g, DATA + 64) == USR1 && word(g, g->x[1]) == USR1);
    assert(word(g, g->x[1] + 16) == 1 && word(g, g->x[1] + 20) == 1000);
    assert(g->sp == g->x[1] && g->x[2] == g->sp + 128 && !(g->sp & 15));
    assert(word(g, g->x[2] + 40) == 2 && word(g, g->x[2] + 176 + 264) == 0x1004);
    assert(g->sigmask == (2 | SIGTERM_BIT | (1 << (USR1 - 1))));
    assert(!ng_write(g, g->x[30], before, sizeof before));
    uint64_t outer = g->sp;
    assert(!ng_signal_send(g, g, USR2));
    assert(ng_run(g, 1) == NG_RUNNING && g->sp < outer);
    assert(g->x[30] == HANDLER + 12 && !g->sigactions[USR2][0]);
    assert(!(g->sigmask & (1u << (USR2 - 1))) && word(g, DATA + 64) == USR2);
    assert(ng_run(g, 4) == NG_RUNNING && g->sp == outer && g->report.pc == HANDLER + 4);
    assert(g->x[5] == 17 && g->x[0] == USR1);
    g->nzcv = g->fpcr = g->fpsr = 0;
    memset(g->v, 0, sizeof g->v);
    assert(ng_run(g, 4) == NG_RUNNING && g->sp == TOP && g->report.pc == 0x1004);
    assert(!memcmp(before, g->x, sizeof before) && g->sigmask == 2);
    assert(g->nzcv == 0x90000000 && g->fpcr == 1234 && g->fpsr == 5432);
    for (unsigned i = 0; i < sizeof g->v; ++i) assert(((uint8_t *)g->v)[i] == 0xda);
    ng_free(g);
}

static void unmask_and_return(void) {
    NGGuest *g = with_handler();
    uint64_t bit = 1u << (USR1 - 1);
    g->sigmask = bit;
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_write(g, DATA, &bit, sizeof bit));
    g->x[0] = 1; // SIG_UNBLOCK
    g->x[1] = DATA;
    g->x[2] = 0;
    g->x[3] = 8;
    g->x[8] = 135;
    assert(ng_run(g, 6) == NG_RUNNING && g->report.pc == 0x1004);
    assert(!g->pending_signals && !g->sigmask && !g->x[0]);
    assert(word(g, DATA + 64) == USR1 && g->sp == TOP);
    ng_free(g);
}

static void broken_frame(void) {
    NGGuest *g = with_handler();
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_run(g, 1) == NG_RUNNING);
    uint32_t bad_magic = 0;
    assert(ng_write(g, g->sp + 592, &bad_magic, 4));
    assert(ng_run(g, 4) == NG_EXITED && g->term_signal == 11);
    ng_free(g);
    g = with_handler();
    g->sp = 0;
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_run(g, 1) == NG_EXITED && g->term_signal == 11);
    ng_free(g);
}

static void timed_waits(void) {
    NGGuest *g = with_handler();
    g->sigactions[USR1][1] |= 0x10000000; // SA_RESTART
    g->x[8] = 73;
    g->retry = true;
    g->poll_deadline = 999;
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_run(g, 5) == NG_RUNNING && g->report.pc == 0x1004);
    assert(!g->retry && !g->poll_deadline && (int64_t)g->x[0] == -4);

    g->x[8] = 98;
    g->futex_waiting = true;
    g->futex_deadline = 999;
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_run(g, 5) == NG_RUNNING && g->report.pc == 0x1004);
    assert(!g->futex_waiting && !g->futex_deadline && (int64_t)g->x[0] == -4);

    g->x[8] = 63;
    g->x[0] = 3;
    g->report.pc = 0x1000;
    g->retry = true;
    assert(!ng_signal_send(g, g, USR1));
    assert(ng_run(g, 5) == NG_RUNNING && g->report.pc == 0x1000);
    assert(g->x[0] == 3 && g->x[8] == 63);
    ng_free(g);
}

int main(void) {
    dispositions();
    masked_signal();
    child_wait(2);
    child_wait(9);
    child_wait(13);
    child_wait(15);
    nested_delivery();
    unmask_and_return();
    broken_frame();
    timed_waits();
    puts("PASS: virtual signals, nested handlers, arm64 rt_sigreturn, masks and wait status");
    return 0;
}
