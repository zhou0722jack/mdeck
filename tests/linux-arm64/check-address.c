// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { PAGE = NG_PAGE_SIZE, BASE = 64 << 20, END = NG_ADDRESS_SPACE - (1 << 20) };

static int64_t map(NGGuest *g, uint64_t hint, uint64_t len, unsigned flags) {
    g->x[0] = hint;
    g->x[1] = len;
    g->x[2] = 3;
    g->x[3] = flags | 0x22; // MAP_PRIVATE | MAP_ANONYMOUS
    g->x[4] = UINT64_MAX;
    g->x[5] = 0;
    return ng_vm_call(g, 222);
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && NG_ADDRESS_SPACE >= (512 << 20));
    // One large untouched mapping must not allocate hundreds of MiB.
    assert(map(g, 0, END - BASE, 0) == BASE);
    uint8_t *zero = g->pages[BASE / PAGE].bytes;
    assert(zero);
    for (size_t i = BASE / PAGE; i < END / PAGE; ++i)
        assert(g->pages[i].bytes == zero);
    assert(map(g, END - PAGE, PAGE, 0x100000) == -17);
    assert(map(g, END, PAGE, 0x10) == -12);
    assert(map(g, 60 << 20, PAGE, 0x10) == -12);
    assert(map(g, END - PAGE, PAGE + 1, 0x10) == -12);
    assert(map(g, 0, END - BASE + 1, 0) == -12);
    uint64_t address = END - PAGE - 4, value = UINT64_MAX;
    assert(!ng_write(g, END - 4, &value, sizeof value));
    assert(g->pages[END / PAGE - 1].bytes == zero);
    assert(ng_read(g, address, &value, sizeof value, NG_R) && !value);
    value = UINT64_C(0x1122334455667788);
    assert(ng_write(g, address, &value, sizeof value));
    assert(g->pages[END / PAGE - 1].bytes != zero);
    assert(g->pages[END / PAGE - 2].bytes != zero);
    assert(g->pages[END / PAGE - 3].bytes == zero);
    assert(ng_read(g, BASE, &value, sizeof value, NG_R) && !value);
    // A normal fork inherits modified pages privately, leaving untouched ones lazy.
    g->pid = g->tid = 1;
    g->x[0] = 17;
    g->x[1] = 0;
    assert(ng_process_call(g, 220) == NG_RUNNING && g->x[0] == 2);
    NGGuest *c = ng_process_find(g, 2);
    assert(c && c->pages[BASE / PAGE].bytes == zero);
    assert(ng_write(c, BASE, "x", 1));
    assert(ng_read(g, BASE, &value, sizeof value, NG_R) && !value);
    assert(ng_write(c, address, &value, sizeof value));
    assert(ng_read(g, address, &value, sizeof value, NG_R));
    assert(value == UINT64_C(0x1122334455667788));
    g->x[0] = END - PAGE * 2;
    g->x[1] = PAGE * 2;
    g->x[2] = 4; // MADV_DONTNEED
    assert(!ng_vm_call(g, 233));
    assert(g->pages[END / PAGE - 1].bytes == zero);
    assert(ng_read(g, address, &value, sizeof value, NG_R) && !value);
    g->x[0] = BASE;
    g->x[1] = END - BASE;
    assert(!ng_vm_call(g, 215));
    assert(!ng_read(g, address, &value, sizeof value, NG_R));
    assert(ng_read(c, address, &value, sizeof value, NG_R) && !value);
    ng_free(g);
    // ELF segments can cross a group boundary even when only two bytes long.
    g = calloc(1, sizeof *g);
    c = calloc(1, sizeof *c);
    assert(g && c);
    address = (uint64_t)(NG_GROUP_COUNT - 1) * NG_GROUP_SIZE * PAGE - 1;
    assert(ng_map_segment(g, address, (const uint8_t *)"ab", 2, 2, NG_R) == NG_RUNNING);
    assert(ng_clone_pages(c, g));
    ng_free(g);
    char buf[2];
    assert(ng_read(c, address, buf, 2, NG_R) && buf[0] == 'a' && buf[1] == 'b');
    ng_free_pages(c);
    for (size_t i = 0; i < NG_GROUP_COUNT; ++i) assert(!c->touched[i]);
    assert(!ng_read(c, address, buf, 1, NG_R));
    assert(!ng_read(c, address + 1, buf, 1, NG_R));
    ng_free(c);
    puts("PASS: 512 MiB space, sparse high mmap, private first writes, fork and discard");
    return 0;
}
