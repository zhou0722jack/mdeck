// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_NG_INTERNAL_H
#define MDECK_NG_INTERNAL_H

#include "NativeGuest.h"
#include <stdbool.h>

enum { NG_X = 1, NG_W = 2, NG_R = 4, NG_PAGE_SIZE = 4096,
       NG_PAGE_COUNT = 16384 };

typedef struct {
    uint8_t *bytes;
    uint8_t flags;
} NGPage;

struct NGGuest {
    NGReport report;
    uint64_t step_limit;
    uint64_t x[31];
    uint64_t sp;
    uint64_t tpidr;
    uint32_t nzcv;
    NGPage pages[NG_PAGE_COUNT];
};

// Internal load helpers operate on a fresh zeroed guest. ng_free owns all pages.
NGStatus ng_load_elf(NGGuest *g, const uint8_t *elf, size_t size);
NGStatus ng_map_segment(NGGuest *g, uint64_t addr, const uint8_t *src,
                        uint64_t filesz, uint64_t memsz, uint32_t flags);
bool ng_read(const NGGuest *g, uint64_t addr, void *dst, size_t size, uint8_t access);
bool ng_write(NGGuest *g, uint64_t addr, const void *src, size_t size);
void ng_free_pages(NGGuest *g);

// ng_execute advances report.pc on success only. The caller fetches and counts.
NGStatus ng_execute(NGGuest *g, uint32_t insn);
NGStatus ng_syscall(NGGuest *g);

#endif
