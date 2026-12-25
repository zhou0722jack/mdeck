// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { PAGE = NG_PAGE_SIZE, PATH = 0x1000, DATA = 0x2000, SHARED = 1, PRIVATE = 2 };

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c,
                    uint64_t d, uint64_t e, uint64_t f) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = e;
    g->x[5] = f;
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING && !g->retry);
    return (int64_t)g->x[0];
}

static int open_guest(NGGuest *g, const char *path, int flags) {
    assert(ng_write(g, PATH, path, strlen(path) + 1));
    int fd = (int)call(g, 56, -100, PATH, flags, 0600, 0, 0);
    assert(fd >= 3);
    return fd;
}

static void expect(NGGuest *g, uint64_t address, const char *s) {
    char buf[32];
    size_t n = strlen(s);
    assert(n <= sizeof buf && ng_read(g, address, buf, n, NG_R) && !memcmp(buf, s, n));
}

static void immutable(NGGuest *g) {
    int fd = open_guest(g, "/etc/os-release", 0);
    assert(call(g, 222, 0, PAGE, 3, SHARED, fd, 0) == -13);
    int64_t a = call(g, 222, 0, 2 * PAGE, 1, SHARED, fd, 0);
    assert(a > 0);
    assert(!call(g, 57, fd, 0, 0, 0, 0, 0));
    expect(g, a, "NAME=");
    assert(call(g, 226, a, PAGE, 3, 0, 0, 0) == -13);
    assert(!ng_write(g, a, "x", 1));
    char c;
    assert(!ng_read(g, a + PAGE, &c, 1, NG_R));
    assert(!call(g, 215, a, 2 * PAGE, 0, 0, 0, 0));
}

static void writable(NGGuest *g) {
    int fd = open_guest(g, "/tmp/data", 2 | 64 | 512);
    assert(!call(g, 46, fd, PAGE + 4, 0, 0, 0, 0)); // ftruncate
    int64_t a = call(g, 222, 0, 2 * PAGE, 3, SHARED, fd, 0);
    assert(a > 0);
    assert(ng_write(g, a + PAGE - 2, "ABCDEF", 6));
    assert(call(g, 67, fd, DATA, 8, PAGE - 2, 0, 0) == 6);
    expect(g, DATA, "ABCDEF");
    int ro = open_guest(g, "/tmp/data", 0);
    int64_t b = call(g, 222, 0, PAGE, 1, SHARED, ro, PAGE);
    assert(b > 0 && b != a + PAGE);
    int64_t copy = call(g, 222, 0, PAGE, 3, PRIVATE, ro, PAGE);
    assert(copy > 0);
    assert(ng_write(g, copy, "copy", 4));
    expect(g, b, "CDEF");
    assert(call(g, 226, b, PAGE, 3, 0, 0, 0) == -13);
    assert(call(g, 222, b, PAGE, 3, SHARED | 0x10, ro, PAGE) == -13);
    expect(g, b, "CDEF"); // failed MAP_FIXED kept the prior map
    assert(call(g, 62, fd, PAGE, 0, 0, 0, 0) == PAGE);
    assert(ng_write(g, DATA, "live", 4));
    assert(call(g, 64, fd, DATA, 4, 0, 0, 0) == 4);
    expect(g, b, "live");
    expect(g, copy, "copy");
    assert(call(g, 227, a, 2 * PAGE, 4, 0, 0, 0) == 0);
    assert(call(g, 227, a + 1, PAGE, 4, 0, 0, 0) == -22);
    assert(call(g, 227, a, PAGE, 5, 0, 0, 0) == -22);
    assert(!call(g, 57, ro, 0, 0, 0, 0, 0));
    assert(!call(g, 57, fd, 0, 0, 0, 0, 0));
    int64_t pid = call(g, 220, 17, 0, 0, 0, 0, 0);
    assert(pid > 1);
    NGGuest *child = ng_process_find(g, (uint32_t)pid);
    assert(child && ng_write(child, a + PAGE, "fork", 4));
    expect(g, b, "fork");
    assert(!call(g, 215, a, 2 * PAGE, 0, 0, 0, 0));
    assert(call(g, 227, a, PAGE, 4, 0, 0, 0) == -12);
    assert(ng_write(child, a + PAGE, "keep", 4));
    expect(g, b, "keep");
    fd = open_guest(g, "/tmp/data", 0);
    assert(call(g, 67, fd, DATA, 4, PAGE, 0, 0) == 4);
    expect(g, DATA, "keep");
    assert(!call(g, 57, fd, 0, 0, 0, 0, 0));
    assert(!call(g, 35, -100, PATH, 0, 0, 0, 0));
    // Opening a new file under the old name must never alias the unlinked one.
    fd = open_guest(g, "/tmp/data", 2 | 64);
    assert(!call(g, 46, fd, PAGE + 4, 0, 0, 0, 0));
    assert(ng_write(child, a + PAGE, "gone", 4));
    expect(g, b, "gone");
    assert(call(g, 67, fd, DATA, 4, PAGE, 0, 0) == 4);
    uint32_t zero;
    assert(ng_read(g, DATA, &zero, sizeof zero, NG_R) && !zero);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PATH, NULL, 0, 2 * PAGE, NG_R | NG_W) == NG_RUNNING);
    g->pid = g->tid = 1;
    g->step_limit = 1000;
    immutable(g);
    writable(g);
    ng_free(g);
    puts("PASS: file mappings, read-only protection, live aliases, msync, private copies and fork");
    return 0;
}
