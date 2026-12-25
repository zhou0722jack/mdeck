// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    PAIR = 0x1000, IOV = 0x1100, DATA = 0x2000, OUT = 0x3000, BAD = 0x4000,
    NONBLOCK = 0x800, CLOEXEC = 0x80000, LOCAL = 1, STREAM = 1,
    PEEK = 2, DONTWAIT = 0x40, NOSIGNAL = 0x4000
};

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PAIR, NULL, 0, BAD - PAIR, NG_R | NG_W) == NG_RUNNING);
    return g;
}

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

static void expect_pair(NGGuest *g) {
    uint32_t fd[2];
    assert(ng_read(g, PAIR, fd, sizeof fd, NG_R));
    assert(fd[0] == 3 && fd[1] == 4);
}

static void expect_bytes(NGGuest *g, uint64_t address, const char *text) {
    char bytes[32];
    size_t n = strlen(text);
    assert(n <= sizeof bytes && ng_read(g, address, bytes, n, NG_R));
    assert(!memcmp(bytes, text, n));
}

static void allocation(void) {
    NGGuest *g = session();
    assert(call(g, 59, PAIR, 1, 0, 0) == -22);
    assert(call(g, 59, BAD - 4, 0, 0, 0) == -14);
    assert(call(g, 199, LOCAL, STREAM, 0, BAD) == -14);
    assert(!ng_fs_open(g, 3) && !ng_fs_open(g, 4));
    for (int fd = 3; fd < 63; ++fd) assert(call(g, 23, 1, 0, 0, 0) == fd);
    assert(call(g, 59, PAIR, 0, 0, 0) == -24);
    assert(call(g, 199, LOCAL, STREAM, 0, PAIR) == -24);
    assert(call(g, 23, 1, 0, 0, 0) == 63);
    ng_free(g);
}

static void inheritance(void) {
    NGGuest *parent = session(), *child = session();
    assert(call(parent, 59, PAIR, CLOEXEC, 0, 0) == 0);
    expect_pair(parent);
    assert(call(parent, 25, 3, 1, 0, 0) == 1);
    assert(call(parent, 25, 4, 1, 0, 0) == 1);
    assert(call(parent, 25, 3, 3, 0, 0) == 0);
    assert(call(parent, 25, 4, 3, 0, 0) == 1);
    assert(ng_fs_copy(child, parent));
    assert(call(child, 24, 4, 1, 0, 0) == 1); // redirect stdout before exec
    ng_fs_exec(child);
    assert(!ng_fs_open(child, 3) && !ng_fs_open(child, 4) && ng_fs_open(child, 1));
    assert(call(parent, 57, 4, 0, 0, 0) == 0);
    assert(call(parent, 63, 3, OUT, 0, 0) == 0);
    parent->x[8] = 63;
    parent->x[0] = 3;
    parent->x[1] = OUT;
    parent->x[2] = 1;
    assert(ng_syscall(parent) == NG_RUNNING && parent->retry);
    assert(parent->x[0] == 3 && parent->x[1] == OUT && parent->x[2] == 1);
    assert(ng_write(child, DATA, "hello", 5));
    assert(call(child, 64, 1, DATA, 5, 0) == 5);
    assert(child->report.output_size == 0);
    ng_free(child); // final writer goes away, buffered bytes still readable
    assert(call(parent, 63, 3, BAD, 5, 0) == -14);
    assert(call(parent, 63, 3, OUT, 2, 0) == 2);
    assert(call(parent, 63, 3, OUT + 2, 4, 0) == 3);
    expect_bytes(parent, OUT, "hello");
    assert(call(parent, 63, 3, OUT, 1, 0) == 0);
    ng_free(parent);
}

static void pressure(void) {
    NGGuest *g = session();
    assert(call(g, 59, PAIR, NONBLOCK, 0, 0) == 0);
    expect_pair(g);
    assert(call(g, 63, 4, OUT, 1, 0) == -9);
    assert(call(g, 64, 3, DATA, 1, 0) == -9);
    assert(call(g, 62, 3, 0, 0, 0) == -29);
    assert(call(g, 63, 3, OUT, 1, 0) == -11);
    assert(call(g, 23, 4, 0, 0, 0) == 5);
    assert(call(g, 25, 5, 4, 0, 0) == 0); // F_SETFL affects all aliases
    assert(call(g, 25, 4, 3, 0, 0) == 1);
    assert(call(g, 25, 4, 4, NONBLOCK, 0) == 0);
    assert(call(g, 25, 5, 3, 0, 0) == (1 | NONBLOCK));
    char input[4096], output[4096];
    for (size_t i = 0; i < sizeof input; ++i) input[i] = (char)(i % 251);
    assert(ng_write(g, DATA, input, sizeof input));
    assert(call(g, 64, 4, DATA, 4095, 0) == 4095);
    assert(call(g, 64, 5, DATA, 2, 0) == -11); // no partial small pipe writes
    uint32_t available;
    assert(call(g, 29, 3, 0x541b, IOV, 0) == 0); // FIONREAD
    assert(ng_read(g, IOV, &available, sizeof available, NG_R) && available == 4095);
    assert(call(g, 63, 3, OUT, 1, 0) == 1);
    assert(call(g, 64, 5, DATA, 2, 0) == 2);
    assert(call(g, 63, 3, OUT, 4096, 0) == 4096);
    assert(ng_read(g, OUT, output, sizeof output, NG_R));
    assert(!memcmp(output, input + 1, 4094) && !memcmp(output + 4094, input, 2));
    assert(call(g, 57, 3, 0, 0, 0) == 0);
    const uint64_t ignore[4] = {1}; // SIG_IGN for SIGPIPE exposes EPIPE
    assert(ng_write(g, IOV, ignore, sizeof ignore));
    assert(call(g, 134, 13, IOV, 0, 8) == 0);
    assert(call(g, 64, 5, DATA, 1, 0) == -32);
    ng_free(g);
}

static void vectors(void) {
    NGGuest *g = session();
    assert(call(g, 59, PAIR, NONBLOCK, 0, 0) == 0);
    assert(ng_write(g, DATA, "alphabet", 8));
    uint64_t vec[2][2] = {{DATA, 5}, {DATA + 5, 3}};
    assert(ng_write(g, IOV, vec, sizeof vec));
    assert(call(g, 66, 4, IOV, 1025, 0) == -22);
    assert(call(g, 66, 4, BAD, 2, 0) == -14);
    assert(call(g, 63, 3, OUT, 1, 0) == -11);
    assert(call(g, 66, 4, IOV, 2, 0) == 8);
    assert(call(g, 65, 3, BAD, 2, 0) == -14);
    vec[0][0] = OUT + 3;
    vec[1][0] = BAD;
    assert(ng_write(g, IOV, vec, sizeof vec));
    assert(call(g, 65, 3, IOV, 2, 0) == -14); // rejected vectors preserve the queue
    vec[1][0] = OUT;
    assert(ng_write(g, IOV, vec, sizeof vec));
    assert(call(g, 65, 3, IOV, 2, 0) == 8);
    expect_bytes(g, OUT, "betalpha");
    assert(call(g, 63, 3, OUT, 1, 0) == -11);
    ng_free(g);
}

static void duplex(void) {
    NGGuest *g = session();
    assert(call(g, 199, LOCAL, STREAM, 0, PAIR) == 0);
    expect_pair(g);
    assert(ng_write(g, DATA, "pingpong", 8));
    assert(call(g, 207, 4, OUT, 4, DONTWAIT) == -11);
    assert(call(g, 206, 3, DATA, 4, NOSIGNAL) == 4);
    assert(call(g, 64, 4, DATA + 4, 4, 0) == 4);
    assert(call(g, 207, 4, OUT, 3, PEEK) == 3);
    expect_bytes(g, OUT, "pin");
    assert(call(g, 210, 3, 1, 0, 0) == 0); // SHUT_WR
    assert(call(g, 206, 3, DATA, 1, NOSIGNAL) == -32);
    assert(call(g, 63, 4, OUT, 8, 0) == 4);
    expect_bytes(g, OUT, "ping");
    assert(call(g, 63, 4, OUT, 1, 0) == 0);
    assert(call(g, 57, 4, 0, 0, 0) == 0);
    assert(call(g, 207, 3, OUT, 8, 0) == 4);
    expect_bytes(g, OUT, "pong");
    assert(call(g, 63, 3, OUT, 1, 0) == 0);
    assert(call(g, 57, 3, 0, 0, 0) == 0);
    assert(call(g, 199, LOCAL, STREAM | NONBLOCK | CLOEXEC, 0, PAIR) == 0);
    expect_pair(g);
    assert(call(g, 63, 3, OUT, 1, 0) == -11);
    ng_fs_exec(g);
    assert(!ng_fs_open(g, 3) && !ng_fs_open(g, 4));
    ng_free(g);
}

int main(void) {
    allocation();
    inheritance();
    pressure();
    vectors();
    duplex();
    puts("PASS: guest pipes and local streams, inherited redirection, backpressure, vectors and half-close");
    return 0;
}
