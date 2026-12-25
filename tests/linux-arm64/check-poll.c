// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum {
    BASE = 0x1000, SET = 0x1100, OUT = 0x1200, TS = 0x1300, BAD = 0x2000, CODE = 0x3000,
    IN_BIT = 1, OUT_BIT = 4, ERR_BIT = 8, HUP_BIT = 16, BAD_BIT = 32,
    RDHUP = 8192, ONESHOT = 1u << 30
};
typedef struct { int32_t fd; uint16_t events, revents; } PollFD;
typedef struct { uint32_t events, pad; uint64_t data; } Event;

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, BASE, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->tid = g->pid = 1;
    g->step_limit = 1000;
    return g;
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = g->x[5] = 0;
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING);
    return g->retry ? NG_RETRY : (int64_t)g->x[0];
}

static void ppoll_checks(void) {
    NGGuest *g = session();
    assert(!call(g, 59, BASE, 0, 0, 0));
    PollFD fds[] = {{-1, IN_BIT, 99}, {62, OUT_BIT, 0}, {3, IN_BIT, 0}, {4, OUT_BIT, 0}};
    assert(ng_write(g, SET, fds, sizeof fds));
    assert(call(g, 73, SET, 4, TS, 0) == 2);
    assert(ng_read(g, SET, fds, sizeof fds, NG_R));
    assert(!fds[0].revents && fds[1].revents == BAD_BIT);
    assert(!fds[2].revents && fds[3].revents == OUT_BIT);
    assert(call(g, 73, BAD, 1, TS, 0) == -14);
    assert(call(g, 73, SET, 65, TS, 0) == -22);
    assert(call(g, 73, SET, 1, 0, 0) == NG_RETRY);
    assert(call(g, 64, 4, BASE, NG_PAGE_SIZE, 0) == NG_PAGE_SIZE);
    assert(call(g, 73, SET, 4, 0, 0) == 2);
    assert(ng_read(g, SET, fds, sizeof fds, NG_R));
    assert(fds[2].revents == IN_BIT && !fds[3].revents);
    assert(!call(g, 57, 3, 0, 0, 0));
    assert(call(g, 73, SET, 4, TS, 0) == 3);
    assert(ng_read(g, SET, fds, sizeof fds, NG_R));
    assert(fds[2].revents == BAD_BIT && fds[3].revents == ERR_BIT);
    ng_free(g);
}

static void epoll_checks(void) {
    NGGuest *g = session();
    assert(call(g, 20, 1, 0, 0, 0) == -22);
    assert(call(g, 20, 0x80000, 0, 0, 0) == 3);
    assert(call(g, 25, 3, 1, 0, 0) == 1);
    assert(!call(g, 199, 1, 1, 0, BASE));
    assert(call(g, 21, 3, 1, 3, SET) == -22);
    assert(call(g, 21, 3, 1, 1, SET) == -1);
    assert(call(g, 21, 3, 1, 8, SET) == -9);
    assert(call(g, 21, 3, 3, 4, SET) == -2);
    assert(call(g, 21, 3, 1, 4, BAD) == -14);
    Event evt = {IN_BIT | ONESHOT, 1, UINT64_C(0xaabbccdd00123456)}, got;
    assert(ng_write(g, SET, &evt, sizeof evt));
    assert(!call(g, 21, 3, 1, 4, SET));
    assert(call(g, 21, 3, 1, 4, SET) == -17);
    assert(call(g, 22, 3, OUT, 1, 0) == 0);
    assert(call(g, 22, 3, OUT, 1, -1) == NG_RETRY);
    assert(call(g, 64, 5, BASE, 1, 0) == 1);
    PollFD poll_ep = {3, IN_BIT, 0};
    assert(ng_write(g, OUT, &poll_ep, sizeof poll_ep));
    assert(call(g, 73, OUT, 1, TS, 0) == 1);
    assert(call(g, 22, 3, BAD, 1, 0) == -14);
    assert(call(g, 441, 3, OUT, 1, TS) == 1);
    assert(ng_read(g, OUT, &got, sizeof got, NG_R));
    assert(got.events == IN_BIT && got.data == evt.data && !got.pad);
    assert(call(g, 22, 3, OUT, 1, 0) == 0);
    evt.events = IN_BIT | RDHUP;
    assert(ng_write(g, SET, &evt, sizeof evt));
    assert(!call(g, 21, 3, 3, 4, SET));
    assert(!call(g, 210, 5, 1, 0, 0));
    assert(call(g, 22, 3, OUT, 1, 0) == 1);
    assert(ng_read(g, OUT, &got, sizeof got, NG_R) && got.events == (IN_BIT | RDHUP));
    assert(!call(g, 21, 3, 2, 4, 0));
    assert(call(g, 22, 3, OUT, 1, 0) == 0);
    ng_free(g);
}

static void descriptions(void) {
    NGGuest *g = session(), *other = session();
    assert(!call(g, 59, BASE, 0, 0, 0));
    assert(call(g, 20, 0, 0, 0, 0) == 5);
    Event e = {IN_BIT, 0, 17};
    assert(ng_write(g, SET, &e, sizeof e));
    assert(!call(g, 21, 5, 1, 3, SET));
    assert(ng_fs_copy(other, g));
    assert(!call(g, 57, 3, 0, 0, 0));
    assert(call(g, 23, 4, 0, 0, 0) == 3);
    assert(call(g, 64, 3, BASE, 1, 0) == 1);
    assert(call(g, 22, 5, OUT, 1, 0) == 1);
    assert(!call(other, 57, 3, 0, 0, 0));
    assert(call(g, 22, 5, OUT, 1, 0) == 0);
    assert(call(g, 21, 5, 1, 3, SET) == 0);
    assert(call(g, 22, 5, OUT, 1, 0) == 1);
    assert(ng_read(g, OUT, &e, sizeof e, NG_R) && e.events == ERR_BIT);
    ng_free(other);
    ng_free(g);
}

static void timers(void) {
    NGGuest *g = session();
    uint64_t ts[2] = {0, 1000000000};
    assert(ng_write(g, TS, ts, sizeof ts));
    assert(call(g, 73, SET, 0, TS, 0) == -22);
    const uint32_t code[] = {0xd4000001, 0xd2800ba8, 0xd4000001}; // ppoll; exit
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    ts[1] = 8000000;
    assert(ng_write(g, TS, ts, sizeof ts));
    g->report.pc = CODE;
    assert(ng_run(g, 32) == NG_EXITED);
    assert(!g->report.exit_code && !g->poll_deadline && ng_time_us(g) >= 8000);
    ng_free(g);
}

static void listener(void) {
    NGGuest *g = session();
    const char addr[] = "\1\0/tmp/probe";
    const Event event = {IN_BIT, 0, 99};
    assert(ng_write(g, BASE, addr, sizeof addr));
    assert(ng_write(g, SET, &event, sizeof event));
    assert(call(g, 198, 1, 1, 0, 0) == 3);
    assert(!call(g, 200, 3, BASE, sizeof addr, 0));
    assert(!call(g, 201, 3, 1, 0, 0));
    assert(call(g, 20, 0, 0, 0, 0) == 4);
    assert(!call(g, 21, 4, 1, 3, SET));
    assert(call(g, 22, 4, OUT, 4, 25) == NG_RETRY);
    assert(g->poll_deadline == ng_time_us(g) + 25000);
    assert(call(g, 198, 1, 1, 0, 0) == 5);
    assert(!call(g, 203, 5, BASE, sizeof addr, 0));
    assert(call(g, 22, 4, OUT, 4, 25) == 1 && !g->poll_deadline);
    assert(call(g, 202, 3, 0, 0, 0) == 6);
    assert(!call(g, 22, 4, OUT, 4, 0));
    assert(call(g, 22, 4, OUT, 4, 50) == NG_RETRY && g->poll_deadline);
    assert(!call(g, 57, 4, 0, 0, 0));
    assert(call(g, 22, 4, OUT, 4, 50) == -9 && !g->poll_deadline);
    ng_free(g);
}

int main(void) {
    ppoll_checks();
    epoll_checks();
    descriptions();
    timers();
    listener();
    puts("PASS: ppoll and epoll, one-shot, shared descriptions, EOF, masks and virtual timeout");
}
