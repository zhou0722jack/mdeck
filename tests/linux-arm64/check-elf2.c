// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { RX = 64, RW = RX + 56, DYNAMIC = RW + 56, TABLE = 0x1000,
       CODE = 0x100, DATA = 0x2000, IMAGE_SIZE = TABLE + 64 };

static void put64(uint8_t *p, uint64_t v) {
    for (unsigned i = 0; i < 8; ++i) p[i] = (uint8_t)(v >> (8 * i));
}

static void segment(uint8_t *ph, uint8_t type, uint8_t flags, size_t off,
                    size_t vaddr, size_t len) {
    ph[0] = type;
    ph[4] = flags;
    put64(ph + 8, off);
    put64(ph + 16, vaddr);
    put64(ph + 32, len);
    put64(ph + 40, len);
    put64(ph + 48, type == 1 ? NG_PAGE_SIZE : 8);
}

static void make_pie(uint8_t *elf) {
    memset(elf, 0, IMAGE_SIZE);
    memcpy(elf, "\177ELF\002\001\001", 7);
    elf[16] = 3;
    elf[18] = 183;
    elf[20] = 1;
    put64(elf + 24, CODE);
    put64(elf + 32, RX);
    elf[52] = 64;
    elf[54] = 56;
    elf[56] = 3;
    segment(elf + RX, 1, NG_R | NG_X, 0, 0, CODE + 4);
    segment(elf + RW, 1, NG_R | NG_W, TABLE, DATA, 64);
    segment(elf + DYNAMIC, 2, NG_R | NG_W, TABLE, DATA, 32);
    elf[CODE] = 0x1f;
    elf[CODE + 1] = 0x20;
    elf[CODE + 2] = 0x03;
    elf[CODE + 3] = 0xd5; // NOP
    put64(elf + TABLE, 0x6ffffffb); // DT_FLAGS_1
    put64(elf + TABLE + 8, 0x08000000); // DF_1_PIE
    put64(elf + TABLE + 32, CODE); // unrelocated pointer for guest startup
}

static void expect_reject(size_t offset, uint64_t value, NGStatus expected) {
    uint8_t elf[IMAGE_SIZE];
    make_pie(elf);
    put64(elf + offset, value);
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    assert(ng_load_elf(g, elf, sizeof elf) == expected);
    ng_free_pages(g);
    free(g);
}

int main(void) {
    uint8_t elf[IMAGE_SIZE], bytes[3 * 56];
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    make_pie(elf);
    assert(ng_load_elf(g, elf, sizeof elf) == NG_RUNNING);
    assert(g->load_bias && !(g->load_bias % NG_PAGE_SIZE));
    assert(g->report.pc == g->load_bias + CODE);
    assert(g->phdr == g->load_bias + RX && g->phnum == 3);
    assert(ng_read(g, g->phdr, bytes, sizeof bytes, NG_R));
    assert(!memcmp(bytes, elf + RX, sizeof bytes));
    assert(ng_read(g, g->report.pc, bytes, 4, NG_X));
    assert(!memcmp(bytes, elf + CODE, 4));
    assert(ng_read(g, g->load_bias + DATA + 32, bytes, 8, NG_R));
    assert(!memcmp(bytes, elf + TABLE + 32, 8));
    ng_free_pages(g);
    free(g);

    // A conventional non-PIE image with ELF headers in the first PT_LOAD.
    g = calloc(1, sizeof *g);
    assert(g);
    elf[16] = 2;
    elf[56] = 2;
    put64(elf + RX + 16, 0x400000);
    put64(elf + RW + 16, 0x400000 + DATA);
    put64(elf + 24, 0x400000 + CODE);
    assert(ng_load_elf(g, elf, sizeof elf) == NG_RUNNING);
    assert(g->load_bias == 0 && g->phdr == 0x400000 + RX && g->phnum == 2);
    assert(g->report.pc == 0x400000 + CODE);
    ng_free_pages(g);
    free(g);

    expect_reject(24, 0, NG_BAD_ENTRY); // entryless shared object
    expect_reject(24, UINT64_MAX, NG_BAD_ENTRY);
    expect_reject(RX + 16, UINT64_MAX - 4095, NG_BAD_SEGMENT);
    expect_reject(DYNAMIC, 0, NG_UNSUPPORTED_ELF);
    expect_reject(DYNAMIC, 3, NG_UNSUPPORTED_ELF);
    expect_reject(DYNAMIC + 8, UINT64_MAX, NG_BAD_SEGMENT);
    expect_reject(DYNAMIC + 16, DATA + 16, NG_BAD_SEGMENT);
    expect_reject(DYNAMIC + 32, 15, NG_BAD_SEGMENT);
    expect_reject(DYNAMIC + 40, 8, NG_BAD_SEGMENT);
    expect_reject(TABLE, 1, NG_UNSUPPORTED_ELF); // DT_NEEDED
    expect_reject(TABLE + 16, 5, NG_BAD_SEGMENT); // no DT_NULL
    puts("PASS: ELF program headers, static PIE load bias and dynamic table checks");
    return 0;
}
