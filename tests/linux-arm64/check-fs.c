// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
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
    const uint8_t *data;
    size_t len;
    assert(!ng_fs_bytes(g, fd, &data, &len) && len == sizeof content - 1);
    assert(!memcmp(data, content, len));
    assert(ng_fs_bytes(g, dir, &data, &len) == -19);
    assert(ng_fs_bytes(g, 0, &data, &len) == -19);
    assert(ng_fs_bytes(g, 999, &data, &len) == -9);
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

static size_t append(uint8_t *at, const char *name, uint32_t mode, const void *data, uint64_t size) {
    uint32_t n = (uint32_t)strlen(name);
    memcpy(at, &n, 4);
    memcpy(at + 4, &mode, 4);
    memcpy(at + 8, &size, 8);
    memcpy(at + 16, name, n);
    if (size) memcpy(at + 16 + n, data, size);
    return 16 + n + size;
}

static void mounted(NGGuest *g) {
    uint8_t image[512] = "NGFS0001\x04";
    const uint8_t contents[] = {0x7f, 'E', 'L', 'F', 0, 1, 2, 3};
    size_t used = 12;
    used += append(image + used, "/lib", 0120777, "usr/lib", 7);
    used += append(image + used, "/usr", 0040555, NULL, 0);
    used += append(image + used, "/usr/lib", 0040555, NULL, 0);
    used += append(image + used, "/usr/lib/libc.so.6", 0100555, contents, sizeof contents);
    NGRoot *root = NULL;
    assert(ng_root_open(&root, image, used) == 0);
    g->root = root;
    ng_fs_exec(g);
    assert(ng_fs_resolve_exec(g, "lib/libc.so.6") == 4);
    g->exec_path = PATH_ADDR + 64;
    assert(ng_write(g, g->exec_path, "/usr/bin/probe", 15));
    uint8_t buf[256];
    assert(call(g, 78, CWD, path(g, "/proc/self/exe"), OUT, 32) == 14);
    assert(ng_read(g, OUT, buf, 14, NG_R) && !memcmp(buf, "/usr/bin/probe", 14));
    assert(ng_write(g, g->exec_path, "/lib/libc.so.6", 15));
    assert(ng_fs_resolve_exec(g, "/proc/self/exe") == 4);
    assert(call(g, 78, CWD, path(g, "/lib"), OUT, 8) == 7);
    assert(ng_read(g, OUT, buf, 7, NG_R) && !memcmp(buf, "usr/lib", 7));
    assert(call(g, 56, CWD, path(g, "/lib"), 0x8000, 0) == -40);
    assert(call(g, 56, CWD, path(g, "/etc/os-release"), 0, 0) == -2);
    int64_t dir = call(g, 56, CWD, path(g, "/lib"), 0x4000, 0);
    assert(dir == 3);
    assert(call(g, 61, dir, OUT, 48, 0) == 48);
    assert(call(g, 61, dir, OUT, 128, 0) == 32);
    assert(ng_read(g, OUT, buf, 32, NG_R) && buf[18] == 8);
    assert(!strcmp((char *)buf + 19, "libc.so.6"));
    assert(call(g, 61, dir, OUT, 128, 0) == 0);
    assert(call(g, 50, dir, 0, 0, 0) == 0);
    assert(ng_fs_resolve_exec(g, "libc.so.6") == 4);
    assert(ng_fs_resolve_exec(g, "/lib/libc.so.6") == 4);
    assert(ng_fs_resolve_exec(g, "missing") == -2);
    assert(call(g, 17, OUT, 128, 0, 0) == 9);
    assert(ng_read(g, OUT, buf, 9, NG_R) && !strcmp((char *)buf, "/usr/lib"));
    int64_t fd = call(g, 56, dir, path(g, "libc.so.6"), 0, 0);
    assert(fd == 4);
    assert(call(g, 79, CWD, path(g, "/lib/libc.so.6"), OUT, 0) == 0);
    assert(ng_read(g, OUT, buf, 128, NG_R) && buf[48] == sizeof contents);
    assert(call(g, 67, fd, OUT, 16, 4) == 4);
    assert(ng_read(g, OUT, buf, 4, NG_R) && !memcmp(buf, contents + 4, 4));
    const uint8_t *bytes;
    size_t len;
    assert(!ng_fs_bytes(g, fd, &bytes, &len) && len == sizeof contents);
    assert(!memcmp(bytes, contents, len));
    NGGuest *child = calloc(1, sizeof *child);
    assert(child && ng_map_segment(child, PATH_ADDR, NULL, 0, 8192, NG_R | NG_W) == NG_RUNNING);
    child->root = g->root;
    assert(ng_fs_copy(child, g));
    assert(call(child, 25, dir, 2, 1, 0) == 0);
    ng_fs_exec(child);
    assert(!ng_fs_open(child, dir) && ng_fs_open(child, fd));
    assert(ng_fs_open(g, dir) && call(g, 25, dir, 1, 0, 0) == 0);
    assert(call(child, 63, fd, OUT, 3, 0) == 3);
    assert(call(child, 57, fd, 0, 0, 0) == 0);
    assert(call(child, 49, path(child, "/"), 0, 0, 0) == 0);
    assert(call(g, 17, OUT, 128, 0, 0) == 9);
    assert(call(g, 63, fd, OUT, 32, 0) == 5);
    assert(ng_read(g, OUT, buf, 5, NG_R) && !memcmp(buf, contents + 3, 5));
    ng_fs_destroy(child);
    ng_free_pages(child);
    free(child);
    ng_fs_destroy(g);
    g->root = NULL;
    ng_root_close(root);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PATH_ADDR, NULL, 0, 8192, NG_R | NG_W) == NG_RUNNING);
    assert(ng_fs_open(g, 1) && !ng_fs_open(g, 3));
    assert(!ng_fs_output(g, 0) && ng_fs_output(g, 1) && ng_fs_output(g, 2));
    assert(call(g, 25, 1, 1030, 10, 0) == 10);
    assert(ng_fs_output(g, 10) == 1);
    assert(call(g, 24, 2, 11, 0, 0) == 11 && ng_fs_output(g, 11) == 2);
    assert(call(g, 24, 11, 11, 0, 0) == -22);
    ng_fs_exec(g);
    assert(!ng_fs_open(g, 10) && ng_fs_open(g, 11));
    assert(call(g, 57, 11, 0, 0, 0) == 0);
    directory(g);
    files(g);
    assert(call(g, 57, 1, 0, 0, 0) == 0 && !ng_fs_open(g, 1));
    assert(call(g, 56, CWD, path(g, "/etc/os-release"), 0, 0) == 1);
    assert(ng_fs_open(g, 1) && !ng_fs_output(g, 1));
    assert(call(g, 999, 0, 0, 0, 0) == -38);
    ng_fs_destroy(g);
    assert(ng_fs_open(g, 1) && !ng_fs_open(g, 3));
    mounted(g);
    ng_free_pages(g);
    free(g);
    puts("PASS: guest-only paths, directory iteration, descriptor state, stat and read-only files");
    return 0;
}
