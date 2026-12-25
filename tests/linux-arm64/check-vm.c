// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { BRK = 214, UNMAP = 215, MAP = 222, PROTECT = 226, ADVISE = 233 };
enum { PAGE = NG_PAGE_SIZE, START = 32 << 20, END = 60 << 20 };

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    return ng_vm_call(g, nr);
}

static void heap(NGGuest *g) {
    uint64_t base = 0x120000;
    uint8_t value = 99;
    g->brk_base = g->brk_current = base;
    assert(call(g, BRK, 0, 0, 0) == (int64_t)base);
    assert(call(g, BRK, base + PAGE + 1, 0, 0) == (int64_t)base + PAGE + 1);
    assert(ng_write(g, base + PAGE, &value, 1));
    assert(call(g, UNMAP, base, PAGE, 0) == -13);
    assert(call(g, BRK, base - 1, 0, 0) == (int64_t)base + PAGE + 1);
    assert(call(g, BRK, UINT64_MAX, 0, 0) == (int64_t)base + PAGE + 1);
    assert(call(g, BRK, base + PAGE, 0, 0) == (int64_t)base + PAGE);
    assert(!ng_read(g, base + PAGE, &value, 1, NG_R));
    assert(call(g, BRK, base + PAGE + 1, 0, 0) == (int64_t)base + PAGE + 1);
    assert(ng_read(g, base + PAGE, &value, 1, NG_R) && !value);
    assert(call(g, BRK, base, 0, 0) == (int64_t)base);
    assert(ng_map_segment(g, base + PAGE, NULL, 0, PAGE, NG_R) == NG_RUNNING);
    assert(call(g, BRK, base + 2 * PAGE, 0, 0) == (int64_t)base);
    assert(!ng_read(g, base, &value, 1, NG_R));
}

static void mappings(NGGuest *g) {
    uint8_t value = 77;
    g->x[3] = 0x22; // MAP_PRIVATE | MAP_ANONYMOUS
    g->x[4] = UINT64_MAX;
    assert(call(g, MAP, 0, 0, 3) == -22);
    assert(call(g, MAP, 0, UINT64_MAX, 3) == -12);
    assert(call(g, MAP, 0, 1, 7) == -13);
    assert(call(g, MAP, 0, PAGE + 1, 3) == START);
    assert(ng_write(g, START, &value, 1));
    assert(ng_write(g, START + PAGE, &value, 1));
    assert(!ng_read(g, START, &value, 1, NG_X));
    assert(call(g, PROTECT, START + 1, 1, 1) == -22);
    assert(call(g, PROTECT, START, UINT64_MAX, 1) == -12);
    assert(call(g, PROTECT, START, PAGE, 6) == -13);
    assert(call(g, PROTECT, START, 3 * PAGE, 0) == -12);
    assert(ng_write(g, START, &value, 1));
    assert(call(g, PROTECT, START, 1, 1) == 0);
    assert(!ng_write(g, START, &value, 1));
    assert(ng_read(g, START, &value, 1, NG_R) && value == 77);
    assert(call(g, ADVISE, START, PAGE, 4) == 0);
    assert(ng_read(g, START, &value, 1, NG_R) && value == 0);
    assert(ng_read(g, START + PAGE, &value, 1, NG_R) && value == 77);
    assert(call(g, PROTECT, START, PAGE, 0) == 0);
    assert(!ng_read(g, START, &value, 1, NG_R));
    assert(call(g, PROTECT, START, PAGE, 3) == 0);
    assert(ng_write(g, START, &value, 1));
    assert(call(g, MAP, START, 1, 0) == START + 2 * PAGE);
    assert(call(g, UNMAP, START, 0, 0) == -22);
    g->x[3] |= 0x100000; // MAP_FIXED_NOREPLACE
    assert(call(g, MAP, START, PAGE, 3) == -17);
    assert(call(g, MAP, END, PAGE, 3) == -12);
    assert(call(g, MAP, UINT64_MAX, 1, 3) == -22);
    assert(call(g, MAP, END - PAGE, PAGE, 3) == END - PAGE);
    g->exclusive_size = 8;
    assert(call(g, UNMAP, START, PAGE, 0) == 0 && g->exclusive_size == 0);
    assert(!ng_read(g, START, &value, 1, NG_R));
    assert(call(g, MAP, START, PAGE, 3) == START);
    assert(ng_read(g, START, &value, 1, NG_R) && !value);
    assert(ng_map_segment(g, START + 3 * PAGE, NULL, 0, PAGE, NG_R | NG_W) == NG_RUNNING);
    assert(call(g, UNMAP, START, 4 * PAGE, 0) == -13);
    assert(ng_write(g, START, &value, 1));
    assert(call(g, PROTECT, START + 3 * PAGE, PAGE, 1) == 0);
    assert(!ng_write(g, START + 3 * PAGE, &value, 1));
    assert(call(g, PROTECT, START + 3 * PAGE, PAGE, 5) == -13);
    assert(call(g, MAP, START + 3 * PAGE, PAGE, 3) == -17);
    g->x[3] = 0x32;
    value = 88;
    assert(ng_write(g, START, &value, 1));
    assert(call(g, MAP, START, 4 * PAGE, 3) == -13);
    assert(ng_read(g, START, &value, 1, NG_R) && value == 88);
    assert(call(g, MAP, START, 2 * PAGE, 3) == START);
    assert(ng_read(g, START, &value, 1, NG_R) && !value);
    assert(call(g, MAP, END - PAGE, PAGE + 1, 3) == -12);
    assert(call(g, MAP, START - PAGE, PAGE, 3) == -12);
}

static void file_mappings(NGGuest *g) {
    const uint64_t at = START + 16 * PAGE;
    const char path[] = "/etc/os-release";
    assert(ng_map_segment(g, 0x2000, (const uint8_t *)path, sizeof path,
                          PAGE, NG_R | NG_W) == NG_RUNNING);
    g->x[0] = (uint64_t)-100; // AT_FDCWD
    g->x[1] = 0x2000;
    g->x[2] = g->x[3] = 0;
    int64_t fd = ng_fs_call(g, 56);
    assert(fd >= 3);
    g->x[3] = 0x802; // MAP_PRIVATE | MAP_DENYWRITE, as used by ld.so
    g->x[4] = (uint64_t)fd;
    g->x[5] = 0;
    assert(call(g, MAP, at, 2 * PAGE, 5) == (int64_t)at);
    char name[5];
    assert(ng_read(g, at, name, sizeof name, NG_X) && !memcmp(name, "NAME=", 5));
    assert(!ng_write(g, at, "X", 1));
    assert(ng_read(g, at + PAGE - 1, name, 1, NG_R) && !name[0]);
    assert(!ng_read(g, at + PAGE, name, 1, NG_R));
    assert(call(g, PROTECT, at + PAGE, PAGE, 3) == 0);
    assert(!ng_write(g, at + PAGE, "X", 1));

    // An anonymous BSS overlay replaces pages beyond the end of the file.
    g->x[3] = 0x32;
    assert(call(g, MAP, at + PAGE, PAGE, 3) == (int64_t)(at + PAGE));
    assert(ng_read(g, at + PAGE, name, 1, NG_R) && !name[0]);
    assert(ng_write(g, at + PAGE, "B", 1));
    g->x[3] = 0x12;
    assert(call(g, MAP, at, PAGE, 3) == (int64_t)at);
    assert(ng_write(g, at, "X", 1));
    assert(call(g, PROTECT, at, PAGE, 1) == 0);
    assert(!ng_write(g, at, "Y", 1));
    assert(call(g, ADVISE, at, 2 * PAGE, 4) == -38);
    assert(ng_read(g, at + PAGE, name, 1, NG_R) && name[0] == 'B');

    // A private change does not reach the backing file or move its cursor.
    g->x[0] = (uint64_t)fd;
    g->x[1] = 0x2100;
    g->x[2] = 5;
    assert(ng_fs_call(g, 63) == 5);
    assert(ng_read(g, 0x2100, name, 5, NG_R) && !memcmp(name, "NAME=", 5));
    g->x[5] = 1;
    assert(call(g, MAP, at, PAGE, 3) == -22);
    g->x[5] = UINT64_MAX - PAGE + 1;
    assert(call(g, MAP, at, PAGE, 3) == -22);
    g->x[5] = 0;
    g->x[0] = (uint64_t)fd;
    assert(ng_fs_call(g, 57) == 0);
    assert(call(g, MAP, at, PAGE, 3) == -9);
    assert(ng_read(g, at, name, 1, NG_R) && name[0] == 'X');
    assert(call(g, UNMAP, at, 2 * PAGE, 0) == 0);
    assert(!ng_read(g, at, name, 1, NG_R));
    assert(!ng_read(g, at + PAGE, name, 1, NG_R));
}

static void segment_offset(NGGuest *g) {
    // A shared object's second LOAD often starts at a nonzero file offset.
    static const uint8_t image[30 + PAGE + 3] = {
        'N','G','F','S','0','0','0','1', 1,
        [12] = 2, [16] = 0xa4, 0x81, [20] = 3, 0x10,
        [28] = '/', 'x', 'A', [30 + PAGE] = 'B', 'C', 'D'
    };
    NGRoot *root = NULL;
    assert(ng_root_open(&root, image, sizeof image) == 0);
    ng_fs_destroy(g);
    g->root = root;
    assert(ng_write(g, 0x2000, "/x", 3));
    g->x[0] = (uint64_t)-100;
    g->x[1] = 0x2000;
    g->x[2] = g->x[3] = 0;
    int64_t fd = ng_fs_call(g, 56);
    assert(fd >= 3);
    g->x[3] = 2;
    g->x[4] = (uint64_t)fd;
    g->x[5] = PAGE;
    int64_t addr = call(g, MAP, 0, PAGE, 3);
    assert(addr >= START && addr < END);
    char partial[4];
    assert(ng_read(g, (uint64_t)addr, partial, 4, NG_R) && !memcmp(partial, "BCD\0", 4));
    assert(ng_write(g, (uint64_t)addr, "X", 1));
    assert(ng_root_entry(root, 1)->data[PAGE] == 'B');
    assert(call(g, UNMAP, (uint64_t)addr, PAGE, 0) == 0);
    ng_fs_destroy(g);
    g->root = NULL;
    ng_root_close(root);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    heap(g);
    mappings(g);
    file_mappings(g);
    segment_offset(g);
    assert(ng_vm_call(g, 0) == -38);
    ng_fs_destroy(g);
    ng_free_pages(g);
    free(g);
    puts("PASS: brk, private file and anonymous mmap, fixed overlays, mprotect, madvise, munmap");
    return 0;
}
