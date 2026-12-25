// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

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
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    heap(g);
    mappings(g);
    assert(ng_vm_call(g, 0) == -38);
    ng_free_pages(g);
    free(g);
    puts("PASS: brk, anonymous mmap, mprotect, madvise and munmap bounds");
    return 0;
}
