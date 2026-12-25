// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    PAIR = 0x1000, MSG = 0x1100, IOV = 0x1200, CONTROL = 0x1300,
    DATA = 0x1400, OUT = 0x1500, BAD = 0x2000,
    DONTWAIT = 0x40, PEEK = 2, CMSG_CLOEXEC = 0x40000000
};

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = g->x[5] = 0;
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING && !g->retry);
    return (int64_t)g->x[0];
}

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PAIR, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static void setup(NGGuest *g) {
    assert(!call(g, 199, 1, 1, 0, PAIR));
    assert(!call(g, 59, PAIR + 8, 0, 0, 0));
    uint32_t ids[4];
    assert(ng_read(g, PAIR, ids, sizeof ids, NG_R));
    for (size_t i = 0; i < 4; ++i) assert(ids[i] == 3 + i);
    assert(ng_write(g, DATA, "abc", 3));
}

static void message(NGGuest *g, uint64_t data, size_t bytes, uint64_t control, size_t size) {
    const uint64_t msg[] = {0, 0, IOV, 1, control, size, 0};
    const uint64_t iov[] = {data, bytes};
    assert(ng_write(g, MSG, msg, sizeof msg) && ng_write(g, IOV, iov, sizeof iov));
}

static void rights(NGGuest *g, int fd, int second) {
    const int32_t control[] = {second < 0 ? 20 : 24, 0, 1, 1, fd, second};
    assert(ng_write(g, CONTROL, control, sizeof control));
    message(g, DATA, 3, CONTROL, sizeof control);
}

static int received(NGGuest *g, uint32_t flags, uint64_t space) {
    uint64_t msg[7];
    assert(ng_read(g, MSG, msg, sizeof msg, NG_R));
    assert(msg[5] == space && msg[6] == flags);
    if (!space) return -1;
    int32_t control[5];
    assert(ng_read(g, CONTROL, control, sizeof control, NG_R));
    assert(control[0] == 20 && !control[1] && control[2] == 1 && control[3] == 1);
    return control[4];
}

static void transfer_pipe(void) {
    NGGuest *parent = session(), *child = session();
    setup(parent);
    assert(ng_fs_copy(child, parent));
    assert(call(child, 57, 6, 0, 0, 0) == 0);
    rights(parent, 6, -1);
    assert(call(parent, 211, 3, MSG, 0, 0) == 3);
    assert(!call(parent, 57, 6, 0, 0, 0));
    // Reuse fd 6 for an unrelated description in each process.
    assert(call(parent, 23, 1, 0, 0, 0) == 6);
    assert(call(child, 23, 2, 0, 0, 0) == 6);
    message(child, OUT, 1, BAD, 24);
    assert(call(child, 212, 4, MSG, 0, 0) == -14 && !ng_fs_open(child, 7));
    message(child, OUT, 1, CONTROL, 24);
    assert(call(child, 212, 4, MSG, PEEK | CMSG_CLOEXEC, 0) == 1);
    assert(received(child, CMSG_CLOEXEC, 24) == 7 && call(child, 25, 7, 1, 0, 0) == 1);
    ng_fs_exec(child);
    assert(!ng_fs_open(child, 7));
    assert(call(child, 212, 4, MSG, 0, 0) == 1);
    assert(received(child, 0, 24) == 7 && call(child, 25, 7, 1, 0, 0) == 0);
    assert(call(child, 64, 7, OUT, 1, 0) == 1);
    assert(call(parent, 63, 5, OUT, 1, 0) == 1);
    char c;
    assert(ng_read(parent, OUT, &c, 1, NG_R) && c == 'a');
    message(child, OUT, 3, CONTROL, 24);
    assert(call(child, 212, 4, MSG, 0, 0) == 2 && received(child, 0, 0) == -1);
    ng_free(child);
    assert(call(parent, 63, 5, OUT, 1, 0) == 0);
    ng_free(parent);
}

static void stream_boundaries(void) {
    NGGuest *g = session();
    setup(g);
    assert(call(g, 64, 3, DATA, 2, 0) == 2);
    rights(g, 6, 6);
    assert(call(g, 211, 3, MSG, 0, 0) == 3);
    assert(call(g, 211, 3, MSG, 0, 0) == 3);
    assert(!call(g, 57, 6, 0, 0, 0));
    message(g, OUT, 2, CONTROL, 24);
    assert(call(g, 212, 4, MSG, 0, 0) == 2 && received(g, 0, 0) == -1);
    message(g, OUT, 6, CONTROL, 20);
    assert(call(g, 212, 4, MSG, 0, 0) == 3 && received(g, 8, 20) == 6);
    assert(!ng_fs_open(g, 7) && !call(g, 57, 6, 0, 0, 0));
    assert(call(g, 63, 4, OUT, 3, 0) == 3); // ordinary read discards remaining rights
    assert(!call(g, 63, 5, OUT, 1, 0)); // no pipe writers remain
    ng_free(g);
}

static void shared_offset(void) {
    NGGuest *g = session();
    setup(g);
    assert(ng_write(g, DATA, "/etc/os-release", 16));
    assert(call(g, 56, -100, DATA, 0x80000, 0) == 7);
    rights(g, 7, -1);
    assert(call(g, 211, 3, MSG, 0, 0) == 3);
    assert(call(g, 63, 7, OUT, 4, 0) == 4);
    message(g, OUT, 3, CONTROL, 24);
    assert(call(g, 212, 4, MSG, 0, 0) == 3 && received(g, 0, 24) == 8);
    ng_fs_exec(g);
    assert(!ng_fs_open(g, 7) && ng_fs_open(g, 8));
    assert(call(g, 63, 8, OUT, 1, 0) == 1);
    char byte;
    assert(ng_read(g, OUT, &byte, 1, NG_R) && byte == '=');
    ng_free(g);
}

static void invalid_and_abandoned(void) {
    NGGuest *g = session();
    setup(g);
    rights(g, 3, -1);
    assert(call(g, 211, 3, MSG, 0, 0) == -95);
    rights(g, 6, 99);
    assert(call(g, 211, 3, MSG, 0, 0) == -9);
    uint64_t too_long = UINT64_MAX;
    assert(ng_write(g, CONTROL, &too_long, sizeof too_long));
    assert(call(g, 211, 3, MSG, 0, 0) == -22);
    assert(call(g, 212, 4, MSG, DONTWAIT, 0) == -11);
    rights(g, 6, -1);
    assert(call(g, 211, 3, MSG, 0, 0) == 3);
    assert(!call(g, 57, 6, 0, 0, 0));
    assert(!call(g, 57, 4, 0, 0, 0)); // discard in-flight rights on endpoint close
    assert(!call(g, 63, 5, OUT, 1, 0));
    message(g, DATA, 1, 0, 0);
    assert(call(g, 211, 3, MSG, 0x4000, 0) == -32); // MSG_NOSIGNAL
    assert(g->report.status == NG_RUNNING && !g->term_signal);
    ng_free(g);
}

static void before_accept(void) {
    NGGuest *g = session();
    static const char addr[] = "\1\0/tmp/rights";
    assert(ng_write(g, DATA, addr, sizeof addr));
    assert(call(g, 198, 1, 1, 0, 0) == 3);
    assert(!call(g, 200, 3, DATA, sizeof addr, 0));
    assert(!call(g, 201, 3, 1, 0, 0));
    assert(call(g, 198, 1, 1, 0, 0) == 4);
    assert(call(g, 211, 4, MSG, 0, 0) == -107); // ENOTCONN
    assert(call(g, 212, 3, MSG, 0, 0) == -107);
    assert(!call(g, 203, 4, DATA, sizeof addr, 0));
    assert(!call(g, 59, PAIR, 0, 0, 0));
    rights(g, 6, -1);
    assert(call(g, 211, 4, MSG, 0, 0) == 3);
    assert(!call(g, 57, 6, 0, 0, 0));
    assert(call(g, 202, 3, 0, 0, 0) == 6);
    message(g, OUT, 3, CONTROL, 24);
    assert(call(g, 212, 6, MSG, 0, 0) == 3 && received(g, 0, 24) == 7);
    assert(call(g, 64, 7, DATA, 1, 0) == 1);
    assert(call(g, 63, 5, OUT, 1, 0) == 1);
    assert(!call(g, 57, 7, 0, 0, 0));
    assert(!call(g, 63, 5, OUT, 1, 0));
    ng_free(g);
}

int main(void) {
    transfer_pipe();
    stream_boundaries();
    shared_offset();
    invalid_and_abandoned();
    before_accept();
    puts("PASS: SCM_RIGHTS ownership, stream boundaries, CLOEXEC, truncation, peek and cleanup");
    return 0;
}
