// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

static bool in_range(uint64_t addr, uint64_t size) {
    const uint64_t limit = (uint64_t)NG_PAGE_COUNT * NG_PAGE_SIZE;
    return addr <= limit && size <= limit - addr;
}

static void release_pages(NGGuest *g, size_t first, size_t end) {
    for (size_t i = first; i < end; ++i) {
        free(g->pages[i].bytes);
        g->pages[i] = (NGPage){0};
    }
}

void ng_free_pages(NGGuest *g) {
    if (g) release_pages(g, 0, NG_PAGE_COUNT);
}

NGStatus ng_map_segment(NGGuest *g, uint64_t addr, const uint8_t *src,
                        uint64_t filesz, uint64_t memsz, uint32_t flags) {
    if (!g || !in_range(addr, memsz) || filesz > memsz || (filesz && !src) ||
        (flags & ~(NG_R | NG_W | NG_X)) || ((flags & NG_W) && (flags & NG_X)))
        return NG_BAD_SEGMENT;
    if (!memsz) return NG_RUNNING;

    size_t first = (size_t)(addr / NG_PAGE_SIZE);
    size_t end = (size_t)((addr + memsz + NG_PAGE_SIZE - 1) / NG_PAGE_SIZE);
    for (size_t i = first; i < end; ++i)
        if (g->pages[i].bytes) return NG_BAD_SEGMENT;

    size_t offset = (size_t)(addr % NG_PAGE_SIZE);
    for (size_t i = first; i < end; ++i) {
        uint8_t *bytes = calloc(NG_PAGE_SIZE, 1);
        if (!bytes) {
            release_pages(g, first, i);
            return NG_NO_MEMORY;
        }
        g->pages[i] = (NGPage){bytes, (uint8_t)flags, 0};
        if (filesz) {
            size_t n = NG_PAGE_SIZE - offset;
            if (n > filesz) n = (size_t)filesz;
            memcpy(bytes + offset, src, n);
            src += n;
            filesz -= n;
        }
        offset = 0;
    }
    return NG_RUNNING;
}

// Validate every page before changing either the guest or the caller's buffer.
static bool accessible(const NGGuest *g, uint64_t addr, size_t size, uint8_t access) {
    if (!g || !in_range(addr, size)) return false;
    if (!size) return true;
    uint64_t last = (addr + size - 1) / NG_PAGE_SIZE;
    for (uint64_t i = addr / NG_PAGE_SIZE; i <= last; ++i) {
        const NGPage *page = &g->pages[i];
        if (!page->bytes || (page->flags & access) != access) return false;
    }
    return true;
}

bool ng_read(const NGGuest *g, uint64_t addr, void *dst, size_t size, uint8_t access) {
    if (!access || (access & ~(NG_R | NG_X)) || (size && !dst) ||
        !accessible(g, addr, size, access)) return false;
    uint8_t *out = dst;
    while (size) {
        size_t offset = (size_t)(addr % NG_PAGE_SIZE);
        size_t n = NG_PAGE_SIZE - offset;
        if (n > size) n = size;
        memcpy(out, g->pages[addr / NG_PAGE_SIZE].bytes + offset, n);
        addr += n;
        out += n;
        size -= n;
    }
    return true;
}

bool ng_write(NGGuest *g, uint64_t addr, const void *src, size_t size) {
    if ((size && !src) || !accessible(g, addr, size, NG_W)) return false;
    if (size && g->exclusive_size && addr < g->exclusive_addr + g->exclusive_size &&
        addr + size > g->exclusive_addr)
        g->exclusive_size = 0;
    const uint8_t *in = src;
    while (size) {
        size_t offset = (size_t)(addr % NG_PAGE_SIZE);
        size_t n = NG_PAGE_SIZE - offset;
        if (n > size) n = size;
        memcpy(g->pages[addr / NG_PAGE_SIZE].bytes + offset, in, n);
        addr += n;
        in += n;
        size -= n;
    }
    return true;
}
