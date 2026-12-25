// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

// A mapped but untouched private page must be distinguishable from a hole.
// All writes go through ng_write, which detaches this backing first.
static uint8_t zero_page[NG_PAGE_SIZE];

void ng_page_zero(NGPage *page, uint8_t flags, uint8_t kind) {
    *page = (NGPage){zero_page, flags, kind, false};
}

// MAP_SHARED pages retain a backing object. Permissions belong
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
    if (src->bytes == zero_page) {
        *dst = *src;
    } else if (src->shared) {
        ++backing(src)->refs;
        *dst = *src;
    } else {
        if (!ng_page_create(dst, src->flags, src->kind, false)) return false;
        memcpy(dst->bytes, src->bytes, NG_PAGE_SIZE);
    }
    return true;
}

void ng_page_drop(NGPage *page) {
    if (!page->bytes) return;
    if (page->bytes != zero_page && (!page->shared || --backing(page)->refs == 0))
        free(page->bytes);
    *page = (NGPage){0};
}

uint64_t ng_page_version(const NGPage *page) {
    return page->shared ? backing(page)->version : 0;
}

void ng_page_modified(NGPage *page) {
    if (page->shared) ++backing(page)->version;
}

static bool in_range(uint64_t addr, uint64_t size) {
    const uint64_t limit = (uint64_t)NG_PAGE_COUNT * NG_PAGE_SIZE;
    return addr <= limit && size <= limit - addr;
}

static void release_pages(NGGuest *g, size_t first, size_t end) {
    for (size_t i = first; i < end; ++i) ng_page_drop(&g->pages[i]);
}

// Do not fault in a large, mostly empty page index during fork or teardown.
// A partial unmap may leave a group marked until the next teardown.
_Static_assert(NG_PAGE_COUNT % NG_GROUP_SIZE == 0, "incomplete page group");

void ng_track_pages(NGGuest *g, size_t first, size_t count) {
    if (!count) return;
    size_t start = first / NG_GROUP_SIZE, last = (first + count - 1) / NG_GROUP_SIZE;
    for (size_t group = start; group <= last; ++group) g->touched[group] = true;
}

bool ng_clone_pages(NGGuest *dst, const NGGuest *src) {
    for (size_t group = 0; group < NG_GROUP_COUNT; ++group) {
        if (!src->touched[group]) continue;
        size_t first = group * NG_GROUP_SIZE;
        dst->touched[group] = true;
        for (size_t i = first; i < first + NG_GROUP_SIZE; ++i)
            if (!ng_page_clone(&dst->pages[i], &src->pages[i])) return false;
    }
    return true;
}

void ng_free_pages(NGGuest *g) {
    if (!g) return;
    for (size_t group = 0; group < NG_GROUP_COUNT; ++group) {
        if (!g->touched[group]) continue;
        size_t first = group * NG_GROUP_SIZE;
        release_pages(g, first, first + NG_GROUP_SIZE);
        g->touched[group] = false;
    }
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

    ng_track_pages(g, first, end - first);
    size_t offset = (size_t)(addr % NG_PAGE_SIZE);
    for (size_t i = first; i < end; ++i) {
        if (!filesz) {
            ng_page_zero(&g->pages[i], (uint8_t)flags, 0);
            continue;
        }
        if (!ng_page_create(&g->pages[i], (uint8_t)flags, 0, false)) {
            release_pages(g, first, i);
            return NG_NO_MEMORY;
        }
        size_t n = NG_PAGE_SIZE - offset;
        if (n > filesz) n = (size_t)filesz;
        memcpy(g->pages[i].bytes + offset, src, n);
        src += n;
        filesz -= n;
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
    // Finish all allocations before modifying even the first guest byte.
    if (!size) return true;
    for (size_t i = (size_t)(addr / NG_PAGE_SIZE); i * NG_PAGE_SIZE < addr + size; ++i) {
        NGPage *p = &g->pages[i];
        if (p->bytes == zero_page && !ng_page_create(p, p->flags, p->kind, false)) return false;
    }
    if (g->exclusive_size && addr < g->exclusive_addr + g->exclusive_size &&
        addr + size > g->exclusive_addr)
        g->exclusive_size = 0;
    const uint8_t *in = src;
    while (size) {
        size_t offset = (size_t)(addr % NG_PAGE_SIZE);
        size_t n = NG_PAGE_SIZE - offset;
        if (n > size) n = size;
        NGPage *page = &g->pages[addr / NG_PAGE_SIZE];
        memcpy(page->bytes + offset, in, n);
        ng_page_modified(page);
        addr += n;
        in += n;
        size -= n;
    }
    return true;
}
