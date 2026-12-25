// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

enum { MAP = 222, UNMAP = 215, PROTECT = 226, ADVISE = 233 };
enum { PAGE = NG_PAGE_SIZE, BASE = 32 << 20, INDEX = BASE / PAGE };

static int64_t vm(NGGuest *g, uint32_t nr, uint64_t addr, uint64_t size, int arg, int flags) {
    g->x[0] = addr;
    g->x[1] = size;
    g->x[2] = arg;
    g->x[3] = flags;
    g->x[4] = UINT64_MAX;
    g->x[5] = 0;
    return ng_vm_call(g, nr);
}

static uint64_t get(const NGGuest *g, uint64_t addr) {
    uint64_t value;
    assert(ng_read(g, addr, &value, sizeof value, NG_R));
    return value;
}

static void set(NGGuest *g, uint64_t addr, uint64_t value) {
    assert(ng_write(g, addr, &value, sizeof value));
}

static void exclusive(NGGuest *a, NGGuest *b) {
    a->x[2] = BASE;
    set(a, BASE, 17);
    assert(ng_load_store(a, 0xc85ffc41) == NG_RUNNING); // ldaxr x1,[x2]
    assert(a->x[1] == 17);
    set(b, BASE, 18);
    set(b, BASE, 17);
    a->x[1] = 42;
    assert(ng_load_store(a, 0xc803fc41) == NG_RUNNING); // stlxr w3,x1,[x2]
    assert(a->x[3] == 1 && get(b, BASE) == 17);
    assert(ng_load_store(a, 0xc85ffc41) == NG_RUNNING);
    a->x[1] = 42;
    assert(ng_load_store(a, 0xc803fc41) == NG_RUNNING);
    assert(a->x[3] == 0 && get(b, BASE) == 42);
}

int main(void) {
    NGGuest *a = calloc(1, sizeof *a), *b = calloc(1, sizeof *b);
    assert(a && b);
    assert(vm(a, MAP, BASE, PAGE, 3, 0x01) == -38); // shared file
    assert(vm(a, MAP, BASE, PAGE, 3, 0x23) == -22);
    assert(vm(a, MAP, BASE, PAGE, 5, 0x21) == -13);
    assert(vm(a, MAP, BASE, 2 * PAGE, 3, 0x21) == BASE);
    assert(vm(a, MAP, BASE, PAGE, 3, 0x22) == BASE + 2 * PAGE);
    set(a, BASE + 2 * PAGE, 17);
    for (unsigned i = INDEX; i < INDEX + 3; ++i)
        assert(ng_page_clone(&b->pages[i], &a->pages[i]));
    set(b, BASE + 2 * PAGE, 42);
    assert(get(a, BASE + 2 * PAGE) == 17);
    assert(get(b, BASE + 2 * PAGE) == 42);
    exclusive(a, b);

    const uint64_t cross = BASE + PAGE - 4;
    set(a, cross, UINT64_MAX);
    assert(vm(b, PROTECT, BASE + PAGE, PAGE, 5, 0) == -13);
    assert(vm(b, PROTECT, BASE + PAGE, PAGE, 1, 0) == 0);
    uint64_t zero = 0;
    assert(!ng_write(b, cross, &zero, sizeof zero));
    assert(get(a, cross) == UINT64_MAX);
    set(a, cross, 123);
    assert(vm(b, ADVISE, BASE, 2 * PAGE, 4, 0) == 0);
    assert(get(b, cross) == 123);
    assert(vm(b, UNMAP, BASE + PAGE, PAGE, 0, 0) == 0);
    assert(!ng_read(b, cross, &zero, sizeof zero, NG_R));
    assert(get(a, cross) == 123);
    assert(vm(b, MAP, BASE, PAGE, 3, 0x100021) == -17);
    assert(get(b, BASE) == 42);
    assert(vm(b, MAP, BASE, PAGE, 3, 0x31) == BASE);
    assert(get(b, BASE) == 0 && get(a, BASE) == 42);
    assert(ng_page_clone(&b->pages[INDEX + 1], &a->pages[INDEX + 1]));
    set(a, BASE + PAGE, 565);
    ng_free(a);
    assert(get(b, BASE + PAGE) == 565);
    set(b, BASE + PAGE, 566);
    ng_free(b);
    puts("PASS: shared anonymous mappings, reservations, per-process permissions and ownership");
    return 0;
}
