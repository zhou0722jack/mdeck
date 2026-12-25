// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
    ADDR = 0x3000, BUF = 0x3100, LEN = 0x3200, BAD = 0x4000,
    LOCAL = 1, STREAM = 1, NONBLOCK = 0x800, CLOEXEC = 0x80000
};

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, ADDR, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->pid = g->tid = 1;
    g->step_limit = 10000;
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

static unsigned address(NGGuest *g, const void *path, size_t count) {
    uint16_t family = LOCAL;
    assert(ng_write(g, ADDR, &family, sizeof family));
    assert(ng_write(g, ADDR + 2, path, count));
    return (unsigned)count + 2;
}

static void stream(const char *path, size_t size) {
    NGGuest *parent = session();
    unsigned len = address(parent, path, size);
    assert(call(parent, 198, LOCAL, STREAM | NONBLOCK, 0, 0) == 3);
    assert(call(parent, 200, 3, BAD, len, 0) == -14);
    assert(call(parent, 200, 3, ADDR, 111, 0) == -22);
    assert(call(parent, 200, 3, ADDR, len, 0) == 0);
    assert(call(parent, 201, 3, 2, 0, 0) == 0);
    assert(call(parent, 202, 3, 0, 0, 0) == -11);
    assert(call(parent, 25, 3, 4, 0, 0) == 0);
    assert(call(parent, 202, 3, 0, 0, 0) == NG_RETRY);
    assert(call(parent, 220, 17, 0, 0, 0) == 2);
    NGGuest *child = ng_process_find(parent, 2);
    assert(child && call(child, 57, 3, 0, 0, 0) == 0);
    assert(call(child, 198, LOCAL, STREAM, 0, 0) == 3);
    assert(call(child, 200, 3, ADDR, len, 0) == -98);
    assert(call(child, 203, 3, ADDR, len, 0) == 0);
    assert(call(child, 203, 3, ADDR, len, 0) == -106);
    assert(ng_write(child, BUF, "ping", 4));
    assert(call(child, 64, 3, BUF, 4, 0) == 4);
    assert(call(parent, 242, 3, BUF, BAD, 0) == -14);
    uint32_t cap = 5;
    assert(ng_write(parent, LEN, &cap, sizeof cap));
    assert(call(parent, 242, 3, BUF, LEN, NONBLOCK | CLOEXEC) == 4);
    assert(ng_read(parent, LEN, &cap, sizeof cap, NG_R) && cap == 2);
    assert(call(parent, 25, 4, 1, 0, 0) == 1);
    assert(call(parent, 25, 4, 3, 0, 0) == (2 | NONBLOCK));
    assert(call(parent, 63, 4, BUF, 4, 0) == 4);
    char bytes[110];
    assert(ng_read(parent, BUF, bytes, 4, NG_R) && !memcmp(bytes, "ping", 4));
    assert(call(parent, 63, 4, BUF, 4, 0) == -11);
    cap = sizeof bytes;
    assert(ng_write(child, LEN, &cap, sizeof cap));
    assert(call(child, 205, 3, BUF, LEN, 0) == 0);
    assert(ng_read(child, LEN, &cap, sizeof cap, NG_R) && cap == len);
    assert(ng_read(child, BUF, bytes, len, NG_R) && !memcmp(bytes + 2, path, size));

    NGGuest *other = session();
    assert(address(other, path, size) == len);
    assert(call(other, 198, LOCAL, STREAM, 0, 0) == 3);
    assert(call(other, 203, 3, ADDR, len, 0) == (path[0] ? -2 : -111));
    assert(call(other, 200, 3, ADDR, len, 0) == 0);
    ng_free(other);
    assert(call(parent, 57, 3, 0, 0, 0) == 0);
    assert(ng_write(parent, BUF, "pong", 4));
    assert(call(parent, 64, 4, BUF, 4, 0) == 4);
    ng_fs_exec(parent);
    assert(!ng_fs_open(parent, 4));
    assert(call(child, 63, 3, BUF, 4, 0) == 4);
    assert(ng_read(child, BUF, bytes, 4, NG_R) && !memcmp(bytes, "pong", 4));
    assert(call(child, 63, 3, BUF, 4, 0) == 0);
    ng_free(parent);
}

static void queue(void) {
    NGGuest *g = session();
    unsigned len = address(g, "/tmp/listener", sizeof "/tmp/listener");
    assert(call(g, 198, LOCAL, STREAM, 0, 0) == 3);
    assert(call(g, 200, 3, ADDR, len, 0) == 0);
    assert(call(g, 198, LOCAL, STREAM | NONBLOCK, 0, 0) == 4);
    assert(call(g, 203, 4, ADDR, len, 0) == -111);
    assert(call(g, 201, 3, 0, 0, 0) == 0);
    assert(call(g, 203, 4, ADDR, len, 0) == 0);
    assert(call(g, 198, LOCAL, STREAM | NONBLOCK, 0, 0) == 5);
    assert(call(g, 203, 5, ADDR, len, 0) == -11);
    assert(call(g, 23, 3, 0, 0, 0) == 6);
    assert(call(g, 57, 3, 0, 0, 0) == 0);
    assert(call(g, 202, 6, 0, 0, 0) == 3);
    assert(call(g, 203, 5, ADDR, len, 0) == 0);
    assert(call(g, 35, (uint64_t)-100, ADDR + 2, 0, 0) == 0);
    assert(call(g, 198, LOCAL, STREAM, 0, 0) == 7);
    assert(call(g, 203, 7, ADDR, len, 0) == -2);
    assert(call(g, 200, 7, ADDR, len, 0) == 0);
    // Unlinking the name does not close the old listener or its pending peer.
    assert(call(g, 63, 5, BUF, 1, 0) == -11);
    assert(call(g, 57, 6, 0, 0, 0) == 0);
    assert(call(g, 63, 5, BUF, 1, 0) == 0);
    ng_free(g);
}

int main(void) {
    stream("/tmp/.X11-unix/X0", sizeof "/tmp/.X11-unix/X0");
    stream("\0tmp\0test", sizeof "\0tmp\0test" - 1);
    queue();
    puts("PASS: AF_UNIX path and abstract streams, accept4, pending queue, fork and isolation");
    return 0;
}
