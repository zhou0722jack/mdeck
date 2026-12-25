// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "GuestOverlay.h"
#include "RootImage.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { CWD = -100, PATH = 0x2000, BUF = 0x3000, RW = 2, CREATE = 0x40, EXCL = 0x80 };

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, PATH, NULL, 0, 3 * NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    return g;
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[8] = nr;
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    assert(ng_syscall(g) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static uint64_t name(NGGuest *g, const char *s) {
    assert(ng_write(g, PATH, s, strlen(s) + 1));
    return PATH;
}

static void snapshot(NGGuest *g) {
    uint8_t *bytes;
    size_t size;
    assert(!ng_overlay_export(g, &bytes, &size));
    assert(size > 12 && !memcmp(bytes, "NGOV0001", 8));
    NGGuest *next = session();
    next->root = g->root;
    assert(!ng_overlay_import(next, bytes, size));
    assert(ng_overlay_import(next, bytes, size - 1) == -22);
    bytes[24] = 'X';
    assert(ng_overlay_import(next, bytes, size) == -22);
    bytes[24] = '/';
    int64_t fd = call(next, 56, CWD, name(next, "/tmp/run/data"), 0, 0);
    assert(fd >= 3 && ng_overlay_import(next, bytes, size) == -16);
    assert(call(next, 64, fd, BUF, 1, 0) == -9);
    assert(call(next, 63, fd, BUF, 6, 0) == 6);
    char s[6];
    assert(ng_read(next, BUF, s, 6, NG_R) && !memcmp(s, "abcde!", 6));
    assert(call(next, 35, CWD, name(next, "/tmp/run/data"), 0, 0) == 0);
    assert(call(next, 56, CWD, PATH, 0, 0) == -2);
    assert(call(next, 67, fd, BUF, 6, 0) == 6);
    assert(call(next, 57, fd, 0, 0, 0) == 0);
    assert(call(next, 35, CWD, name(next, "/tmp/run"), 0x200, 0) == 0);
    free(bytes);
    assert(!ng_overlay_export(next, &bytes, &size));
    assert(!ng_overlay_import(next, bytes, size));
    assert(call(next, 56, CWD, name(next, "/tmp/run/data"), 0, 0) == -2);
    free(bytes);
    ng_free(next);
}

static void exercise(const NGRoot *root) {
    NGGuest *g = session(), *child = session();
    g->root = child->root = root;
    assert(ng_fs_copy(child, g));
    assert(call(g, 56, CWD, name(g, "/etc/probe"), RW | CREATE, 0600) == -30);
    assert(call(g, 56, CWD, name(g, "/tmp/../etc/probe"), RW | CREATE, 0600) == -30);
    assert(!call(g, 34, CWD, name(g, "/tmp/run"), 0700, 0));
    int64_t dir = call(g, 56, CWD, PATH, 0x4000, 0);
    assert(dir == 3);
    int64_t fd = call(g, 56, dir, name(g, "./data"), RW | CREATE | EXCL, 0600);
    assert(fd == 4);
    assert(call(g, 56, dir, PATH, RW | CREATE | EXCL, 0600) == -17);
    assert(ng_write(g, BUF, "abcde!", 6));
    assert(call(g, 64, fd, BUF, 5, 0) == 5);
    assert(call(g, 68, fd, BUF, 5, 4095) == 5);
    assert(call(g, 62, fd, 0, 2, 0) == 4100);
    assert(call(g, 67, fd, BUF, 7, 4093) == 7);
    char check[7];
    assert(ng_read(g, BUF, check, 7, NG_R) && !memcmp(check, "\0\0abcde", 7));
    assert(call(g, 46, fd, 5, 0, 0) == 0);
    assert(call(g, 46, fd, UINT64_MAX, 0, 0) == -22);
    assert(call(g, 61, dir, BUF, 4096, 0) == 72);
    int64_t peer = call(child, 56, CWD, name(child, "/tmp/run/data"), 0x401, 0);
    assert(peer == 3 && ng_write(child, BUF, "!", 1));
    assert(call(child, 64, peer, BUF, 1, 0) == 1);
    assert(call(g, 67, fd, BUF, 6, 0) == 6);
    assert(ng_read(g, BUF, check, 6, NG_R) && !memcmp(check, "abcde!", 6));
    ng_free(child);
    snapshot(g);
    ng_free(g);
}

static void rename_files(const NGRoot *root) {
    NGGuest *g = session();
    g->root = root;
    int64_t src = call(g, 56, CWD, name(g, "/tmp/draft"), RW | CREATE, 0600);
    assert(src >= 3 && ng_write(g, BUF, "new", 3));
    assert(call(g, 64, src, BUF, 3, 0) == 3);
    int64_t old = call(g, 56, CWD, name(g, "/home/result"), RW | CREATE, 0600);
    assert(old >= 3 && ng_write(g, BUF, "old", 3));
    assert(call(g, 64, old, BUF, 3, 0) == 3);
    const uint64_t dst = PATH + 512;
    assert(ng_write(g, dst, "/etc/result", sizeof "/etc/result"));
    assert(call(g, 38, CWD, name(g, "/tmp/draft"), CWD, dst) == -30);
    assert(ng_write(g, dst, "/tmp/../home/result", sizeof "/tmp/../home/result"));
    assert(call(g, 38, CWD, PATH, CWD, dst) == -30);
    assert(ng_write(g, dst, "/home/result", sizeof "/home/result"));
    g->x[4] = 1;
    assert(call(g, 276, CWD, PATH, CWD, dst) == -17);
    g->x[4] = 2;
    assert(call(g, 276, CWD, PATH, CWD, dst) == -22);
    assert(!call(g, 38, CWD, PATH, CWD, dst));
    assert(call(g, 56, CWD, PATH, 0, 0) == -2);
    int64_t live = call(g, 56, CWD, dst, 0, 0);
    assert(live >= 3);
    char s[3];
    assert(call(g, 67, old, BUF, 3, 0) == 3);
    assert(ng_read(g, BUF, s, 3, NG_R) && !memcmp(s, "old", 3));
    assert(call(g, 67, live, BUF, 3, 0) == 3);
    assert(ng_read(g, BUF, s, 3, NG_R) && !memcmp(s, "new", 3));
    assert(ng_write(g, BUF, "!", 1));
    assert(call(g, 68, src, BUF, 1, 2) == 1);
    assert(call(g, 67, live, BUF, 3, 0) == 3);
    assert(ng_read(g, BUF, s, 3, NG_R) && !memcmp(s, "ne!", 3));
    ng_free(g);
}

int main(void) {
    exercise(NULL);
    rename_files(NULL);
    const uint8_t image[12] = "NGFS0001";
    NGRoot *root;
    assert(!ng_root_open(&root, image, sizeof image));
    exercise(root);
    rename_files(root);
    ng_root_close(root);
    puts("PASS: writable RootFS, sparse writes, directory descriptors, fork, rename, unlink, snapshot restore");
    return 0;
}
