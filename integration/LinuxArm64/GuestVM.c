// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

// Linux arm64 flags and errno values differ from those of the host.
enum {
    PROT_R = 1, PROT_W = 2, PROT_X = 4,
    VM_SHARED = 1, VM_PRIVATE = 2, VM_FIXED = 0x10, VM_ANON = 0x20,
    VM_DENYWRITE = 0x800, VM_EXECUTABLE = 0x1000,
    VM_NORESERVE = 0x4000, VM_POPULATE = 0x8000, VM_STACK = 0x20000,
    VM_NOREPLACE = 0x100000,
    VM_NOMEM = -12, VM_ACCESS = -13, VM_EXISTS = -17, VM_INVAL = -22,
    VM_NOSYS = -38,
    HEAP = 1, ANONYMOUS = 2, FILE_PRIVATE = 3, PAST_EOF = 4,
    FILE_SHARED_RO = 5, FILE_SHARED_RW = 6,
    MAP_START = 32 * 1024 * 1024, MAP_END = NG_ADDRESS_SPACE - 1024 * 1024,
    // ElfLoader places the interpreter at 60 MiB. Keep the original low arena
    // and its guard separate from the larger high arena.
    LOADER_FIRST = (60 << 20) / NG_PAGE_SIZE, HIGH_FIRST = (64 << 20) / NG_PAGE_SIZE
};

_Static_assert(MAP_END <= NG_PAGE_COUNT * NG_PAGE_SIZE, "mmap arena exceeds guest space");

static int permissions(uint64_t prot) {
    if (prot & ~(uint64_t)(PROT_R | PROT_W | PROT_X)) return VM_INVAL;
    if ((prot & PROT_W) && (prot & PROT_X)) return VM_ACCESS;
    return ((prot & PROT_R) ? NG_R : 0) | ((prot & PROT_W) ? NG_W : 0)
         | ((prot & PROT_X) ? NG_X : 0);
}

// All callers bound the argument to the guest address space before rounding.
static size_t ceil_pages(uint64_t n) {
    return (size_t)((n + NG_PAGE_SIZE - 1) / NG_PAGE_SIZE);
}

static bool allocate_pages(NGGuest *g, size_t first, size_t end, int flags, uint8_t kind) {
    if (ng_map_segment(g, first * NG_PAGE_SIZE, NULL, 0,
                       (end - first) * NG_PAGE_SIZE, (uint32_t)flags) != NG_RUNNING)
        return false;
    for (size_t i = first; i < end; ++i) g->pages[i].kind = kind;
    return true;
}

static void drop_pages(NGGuest *g, size_t first, size_t end) {
    g->exclusive_size = 0;
    for (size_t i = first; i < end; ++i) ng_page_drop(&g->pages[i]);
}

static int64_t change_break(NGGuest *g, uint64_t requested) {
    // The raw Linux brk call returns the unchanged break on failure.
    uint64_t old = g->brk_current;
    if (!g->brk_base || requested < g->brk_base || requested > MAP_START ||
        old < g->brk_base || old > MAP_START) return (int64_t)old;
    size_t a = ceil_pages(old), b = ceil_pages(requested);
    if (a < b && !allocate_pages(g, a, b, NG_R | NG_W, HEAP)) return (int64_t)old;
    if (a > b) {
        for (size_t i = b; i < a; ++i)
            if (g->pages[i].kind != HEAP) return (int64_t)old;
        drop_pages(g, b, a);
    }
    g->brk_current = requested;
    return (int64_t)requested;
}

static bool replaceable(const NGPage *p) {
    return p->kind == ANONYMOUS || p->kind == FILE_PRIVATE || p->kind == PAST_EOF ||
           p->kind == FILE_SHARED_RO || p->kind == FILE_SHARED_RW;
}

#include "GuestFileMap.inc"

// Stage the whole range so MAP_FIXED failures leave the previous mapping intact.
// Shared object loaders reserve a large region, then overlay individual PT_LOADs.
static int install_map(NGGuest *g, size_t first, size_t count, uint8_t perm,
                       bool file, bool shared) {
    NGPage *pages = calloc(count, sizeof *pages);
    if (!pages) return VM_NOMEM;
    for (size_t i = 0; i < count; ++i) {
        if (!file && !shared) {
            ng_page_zero(&pages[i], perm, ANONYMOUS);
            continue;
        }
        int error = 0;
        if (file)
            error = map_file_page(g, &pages[i], (size_t)g->x[5] + i * NG_PAGE_SIZE, perm, shared);
        else if (!ng_page_create(&pages[i], perm, ANONYMOUS, shared))
            error = VM_NOMEM;
        if (error) {
            while (i) ng_page_drop(&pages[--i]);
            free(pages);
            return error;
        }
    }
    drop_pages(g, first, first + count);
    ng_track_pages(g, first, count);
    memcpy(g->pages + first, pages, count * sizeof *pages);
    free(pages);
    return 0;
}

static int64_t map_pages(NGGuest *g) {
    uint64_t hint = g->x[0], len = g->x[1], flags = g->x[3];
    int perm = permissions(g->x[2]);
    if (perm < 0) return perm;
    if (!len || g->x[5] % NG_PAGE_SIZE) return VM_INVAL;
    if (len > MAP_END - MAP_START) return VM_NOMEM;
    const bool shared = (flags & 0xf) == VM_SHARED;
    if ((!shared && (flags & 0xf) != VM_PRIVATE) ||
        (flags & ~(uint64_t)(VM_SHARED | VM_PRIVATE | VM_ANON | VM_FIXED | VM_NOREPLACE |
                              VM_DENYWRITE | VM_EXECUTABLE |
                              VM_STACK | VM_NORESERVE | VM_POPULATE))) return VM_INVAL;

    const bool file = !(flags & VM_ANON);
    if (file && g->x[5] > INT64_MAX - len) return VM_INVAL;
    // A sibling may still have a writable alias of any shared page.
    if (shared && (perm & NG_X)) return VM_ACCESS;

    size_t count = ceil_pages(len);
    bool fixed = (flags & (VM_FIXED | VM_NOREPLACE)) != 0;
    if (fixed && hint % NG_PAGE_SIZE) return VM_INVAL;
    size_t first = (size_t)(hint / NG_PAGE_SIZE);
    bool available = first >= MAP_START / NG_PAGE_SIZE &&
                     first <= MAP_END / NG_PAGE_SIZE - count &&
                     (first >= HIGH_FIRST || first + count <= LOADER_FIRST);
    if (available) {
        for (size_t i = first; i < first + count; ++i) {
            if (!g->pages[i].bytes) continue;
            if (flags & VM_NOREPLACE) return VM_EXISTS;
            if (fixed) {
                if (!replaceable(&g->pages[i])) return VM_ACCESS;
                continue;
            }
            available = false;
            break;
        }
    }
    if (!available) {
        if (fixed) return VM_NOMEM;
        size_t run = 0;
        for (size_t i = MAP_START / NG_PAGE_SIZE; i < MAP_END / NG_PAGE_SIZE; ++i) {
            if (i == LOADER_FIRST) {
                run = 0;
                i = HIGH_FIRST;
            }
            run = g->pages[i].bytes ? 0 : run + 1;
            if (run == count) {
                first = i + 1 - count;
                break;
            }
        }
        if (run < count) return VM_NOMEM;
    }
    int error = install_map(g, first, count, (uint8_t)perm, file, shared);
    if (error) return error;
    return (int64_t)(first * NG_PAGE_SIZE);
}

static int64_t change_pages(NGGuest *g, uint32_t nr) {
    uint64_t addr = g->x[0], len = g->x[1], arg = g->x[2];
    const uint64_t limit = (uint64_t)NG_PAGE_COUNT * NG_PAGE_SIZE;
    if (addr % NG_PAGE_SIZE || (!len && nr == 215)) return VM_INVAL;
    if (addr > limit || len > limit - addr) return VM_NOMEM;
    size_t first = (size_t)(addr / NG_PAGE_SIZE), end = first + ceil_pages(len);
    if (nr == 215) { // munmap never releases image, stack or brk pages.
        for (size_t i = first; i < end; ++i) {
            NGPage *p = &g->pages[i];
            if (p->bytes && !replaceable(p)) return VM_ACCESS;
        }
        drop_pages(g, first, end);
        return 0;
    }
    int perm = nr == 226 ? permissions(arg) : 0;
    if (perm < 0) return perm;
    if (nr == 233 && arg > 4) return VM_INVAL;
    for (size_t i = first; i < end; ++i) {
        NGPage *p = &g->pages[i];
        if (!p->bytes) return VM_NOMEM;
        if (p->shared && (perm & NG_X)) return VM_ACCESS;
        if (p->kind == FILE_SHARED_RO && (perm & NG_W)) return VM_ACCESS;
        if (nr == 233 && arg == 4 && p->kind == FILE_PRIVATE) return VM_NOSYS;
        // The loader may narrow image permissions for RELRO.
        if (!p->kind && ((perm & ~p->flags) || (nr == 233 && arg == 4))) return VM_ACCESS;
    }
    g->exclusive_size = 0;
    for (size_t i = first; i < end; ++i) {
        NGPage *p = &g->pages[i];
        if (nr == 226) p->flags = p->kind == PAST_EOF ? 0 : (uint8_t)perm;
        // MADV_DONTNEED discards private pages, never shared object contents.
        else if (arg == 4 && !p->shared) {
            uint8_t flags = p->flags, kind = p->kind;
            ng_page_drop(p);
            ng_page_zero(p, flags, kind);
        }
    }
    return 0;
}

int64_t ng_vm_call(NGGuest *g, uint32_t nr) {
    switch (nr) {
        case 214: return change_break(g, g->x[0]);
        case 222: return map_pages(g);
        case 227: return sync_pages(g);
        case 215: case 226: case 233: return change_pages(g, nr);
        default: return VM_NOSYS;
    }
}
