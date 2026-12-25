// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

// Only anonymous MAP_SHARED pages have a backing object. Permissions belong
// to each mapping, not to this object. Guest tasks run serially on one owner.
typedef struct {
    uint8_t bytes[NG_PAGE_SIZE];
    size_t refs;
    uint64_t version;
} SharedPage;

static SharedPage *backing(const NGPage *page) {
    return (SharedPage *)page->bytes; // bytes is the first member
}

bool ng_page_create(NGPage *page, uint8_t flags, uint8_t kind, bool shared) {
    uint8_t *bytes = calloc(1, shared ? sizeof(SharedPage) : NG_PAGE_SIZE);
    if (!bytes) return false;
    *page = (NGPage){bytes, flags, kind, shared};
    if (shared) backing(page)->refs = 1;
    return true;
}

bool ng_page_clone(NGPage *dst, const NGPage *src) {
    if (!src->bytes) return true;
    if (src->shared) {
        ++backing(src)->refs;
        *dst = *src;
    } else {
        if (!ng_page_create(dst, src->flags, src->kind, false)) return false;
        memcpy(dst->bytes, src->bytes, NG_PAGE_SIZE);
    }
    return true;
}

void ng_page_drop(NGPage *page) {
    if (!page->shared || --backing(page)->refs == 0) free(page->bytes);
    *page = (NGPage){0};
}

uint64_t ng_page_version(const NGPage *page) {
    return page->shared ? backing(page)->version : 0;
}

static bool in_range(uint64_t addr, uint64_t size) {
    const uint64_t limit = (uint64_t)NG_PAGE_COUNT * NG_PAGE_SIZE;
    return addr <= limit && size <= limit - addr;
}

static void release_pages(NGGuest *g, size_t first, size_t end) {
    for (size_t i = first; i < end; ++i) ng_page_drop(&g->pages[i]);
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
        if (!ng_page_create(&g->pages[i], (uint8_t)flags, 0, false)) {
            release_pages(g, first, i);
            return NG_NO_MEMORY;
        }
        if (filesz) {
            size_t n = NG_PAGE_SIZE - offset;
            if (n > filesz) n = (size_t)filesz;
            memcpy(g->pages[i].bytes + offset, src, n);
            src += n;
            filesz -= n;
        }
        offset = 0;
    }
    return NG_RUNNING;
}

// Validate every page before changing either the guest or the caller's buffer.
bool ng_accessible(const NGGuest *g, uint64_t addr, size_t size, uint8_t access) {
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
        !ng_accessible(g, addr, size, access)) return false;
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
    if ((size && !src) || !ng_accessible(g, addr, size, NG_W)) return false;
    if (size && g->exclusive_size && addr < g->exclusive_addr + g->exclusive_size &&
        addr + size > g->exclusive_addr)
        g->exclusive_size = 0;
    const uint8_t *in = src;
    while (size) {
        size_t offset = (size_t)(addr % NG_PAGE_SIZE);
        size_t n = NG_PAGE_SIZE - offset;
        if (n > size) n = size;
        NGPage *page = &g->pages[addr / NG_PAGE_SIZE];
        memcpy(page->bytes + offset, in, n);
        if (page->shared) ++backing(page)->version;
        addr += n;
        in += n;
        size -= n;
    }
    return true;
}
