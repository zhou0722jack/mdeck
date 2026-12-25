// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { CWD = -100, PATH_ADDR = 0x1000, OUT = 0x2000, BAD = 0x3000 };

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[4] = OUT;
    return ng_fs_call(g, nr);
}

static uint64_t path(NGGuest *g, const char *s) {
    assert(ng_write(g, PATH_ADDR, s, strlen(s) + 1));
    return PATH_ADDR;
}

static void directory(NGGuest *g) {
    int64_t fd = call(g, 56, CWD, path(g, "/"), 0x4000, 0);
    assert(fd == 3);
    assert(call(g, 63, fd, OUT, 1, 0) == -21);
    assert(call(g, 61, fd, OUT, 23, 0) == -22);
    assert(call(g, 61, fd, BAD, 24, 0) == -14);
    const char *names[] = {".", "..", "bin", "dev", "etc", "home", "lib", "proc", "tmp", "usr"};
    for (size_t i = 0; i < sizeof names / sizeof names[0]; ++i) {
        unsigned char entry[24];
        assert(call(g, 61, fd, OUT, 24, 0) == 24);
        assert(ng_read(g, OUT, entry, sizeof entry, NG_R));
        assert(entry[16] == 24 && entry[18] == 4);
        assert(!strcmp((const char *)entry + 19, names[i]));
    }
    assert(call(g, 61, fd, OUT, 4096, 0) == 0);
    assert(call(g, 62, fd, 0, 0, 0) == 0);
    assert(call(g, 61, fd, OUT, 4096, 0) == 240);
    assert(call(g, 49, path(g, "/usr/lib"), 0, 0, 0) == 0);
    assert(call(g, 17, OUT, 8, 0, 0) == -34);
    assert(call(g, 17, OUT, 9, 0, 0) == 9);
    char cwd[9];
    assert(ng_read(g, OUT, cwd, sizeof cwd, NG_R) && !strcmp(cwd, "/usr/lib"));
    assert(call(g, 48, fd, path(g, "etc"), 1, 0) == 0);
    assert(call(g, 48, CWD, path(g, "etc"), 0, 0) == -2);
    assert(call(g, 50, fd, 0, 0, 0) == 0);
    assert(call(g, 57, fd, 0, 0, 0) == 0);
}

static void files(NGGuest *g) {
    const char content[] = "NAME=\"NativeGuest\"\nID=nativeguest\nPRETTY_NAME=\"NativeGuest ARM64\"\n";
    int64_t dir = call(g, 56, CWD, path(g, "/etc"), 0x4000, 0);
    int64_t fd = call(g, 56, dir, path(g, "./os-release"), 0x80000, 0);
    assert(dir == 3 && fd == 4);
    assert(call(g, 25, fd, 1, 0, 0) == 1);
    assert(call(g, 25, fd, 2, 0, 0) == 0);
    assert(call(g, 25, fd, 1, 0, 0) == 0);
    assert(call(g, 29, fd, 0, 0, 0) == -25);
    assert(call(g, 61, fd, OUT, 128, 0) == -20);
    assert(call(g, 80, fd, OUT, 0, 0) == 0);
    uint8_t st[256];
    assert(ng_read(g, OUT, st, 128, NG_R));
    assert(st[17] == 0x81 && st[48] == sizeof content - 1);
    assert(call(g, 79, fd, path(g, ""), OUT, 0x1000) == 0);
    assert(call(g, 291, CWD, path(g, "//etc/../etc/os-release"), 0, 0x7ff) == 0);
    assert(ng_read(g, OUT, st, sizeof st, NG_R));
    assert(st[29] == 0x81 && st[40] == sizeof content - 1);
    assert(call(g, 63, fd, BAD - 1, 2, 0) == -14);
    assert(call(g, 67, fd, OUT, 1, 1) == 1);
    assert(ng_read(g, OUT, st, 1, NG_R) && st[0] == 'A');
    assert(call(g, 63, fd, OUT, 4096, 0) == sizeof content - 1);
    assert(ng_read(g, OUT, st, sizeof content - 1, NG_R));
    assert(!memcmp(st, content, sizeof content - 1));
    assert(call(g, 63, fd, OUT, 1, 0) == 0);
    assert(call(g, 62, fd, -1, 2, 0) == sizeof content - 2);
    assert(call(g, 62, fd, INT64_MAX, 1, 0) == -22);
    assert(call(g, 62, fd, INT64_MIN, 1, 0) == -22);
    assert(call(g, 63, fd, OUT, 4, 0) == 1);
    assert(call(g, 57, fd, 0, 0, 0) == 0);
    assert(call(g, 63, fd, OUT, 1, 0) == -9);
    assert(call(g, 57, fd, 0, 0, 0) == -9);
    assert(call(g, 57, dir, 0, 0, 0) == 0);
    assert(call(g, 56, CWD, path(g, "/etc/os-release/"), 0, 0) == -20);
    assert(call(g, 56, CWD, path(g, "/etc/os-release"), 1, 0) == -30);
    assert(call(g, 56, CWD, path(g, "/../../etc/passwd"), 0, 0) == -2);
    assert(call(g, 56, -1, path(g, "etc"), 0, 0) == -9);
    assert(call(g, 56, CWD, BAD, 0, 0) == -14);
    assert(call(g, 56, CWD, path(g, ""), 0, 0) == -2);
    assert(call(g, 48, CWD, path(g, "/etc/os-release"), 1, 0) == -13);
    assert(call(g, 439, CWD, path(g, "/etc/os-release"), 2, 0) == -30);
    assert(call(g, 78, CWD, path(g, "/etc/os-release"), OUT, 10) == -22);
    g->exec_path = PATH_ADDR + 64;
    assert(ng_write(g, g->exec_path, "/usr/bin/probe", 15));
    assert(call(g, 78, CWD, path(g, "/proc/self/exe"), OUT, 10) == 10);
    assert(ng_read(g, OUT, st, 10, NG_R) && !memcmp(st, "/usr/bin/p", 10));
    for (int i = 3; i < 64; ++i) assert(call(g, 56, CWD, path(g, "/dev/null"), 0, 0) == i);
    assert(call(g, 56, CWD, path(g, "/dev/null"), 0, 0) == -24);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PATH_ADDR, NULL, 0, 8192, NG_R | NG_W) == NG_RUNNING);
    assert(ng_fs_open(g, 1) && !ng_fs_open(g, 3));
    assert(!ng_fs_output(g, 0) && ng_fs_output(g, 1) && ng_fs_output(g, 2));
    directory(g);
    files(g);
    assert(call(g, 57, 1, 0, 0, 0) == 0 && !ng_fs_open(g, 1));
    assert(call(g, 56, CWD, path(g, "/etc/os-release"), 0, 0) == 1);
    assert(ng_fs_open(g, 1) && !ng_fs_output(g, 1));
    assert(call(g, 999, 0, 0, 0, 0) == -38);
    ng_fs_destroy(g);
    assert(ng_fs_open(g, 1) && !ng_fs_open(g, 3));
    ng_free_pages(g);
    free(g);
    puts("PASS: guest-only paths, directory iteration, descriptor state, stat and read-only files");
    return 0;
}
