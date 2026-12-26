// SPDX-License-Identifier: GPL-3.0-or-later
// Included after GuestJIT.inc. No guest-visible API exposes a host code pointer.
#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#elif defined(__APPLE__)
#include <TargetConditionals.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <sys/mman.h>
#elif defined(__linux__)
#include <stdio.h>
#include <sys/mman.h>
#endif

// NGJITEntry uses a plain address on arm64. A separate host publisher would
// need a verified pointer-authentication contract for the arm64e ABI.
#if defined(__arm64e__)
NGJITCache *ng_jit_create_arena(void *rx, void *rw, size_t capacity) {
    (void)rx;
    (void)rw;
    (void)capacity;
    return NULL;
}
NGJITCache *ng_jit_create_host(void) { return NULL; }
#else

// The cache publishes a replacement before releasing the evicted entry.
enum {
    NG_CODE_ALIGN = 64,
    NG_CODE_STRIDE = (NG_JIT_BUFFER + NG_CODE_ALIGN - 1) & ~(NG_CODE_ALIGN - 1),
    NG_CODE_SLOTS = NG_JIT_SLOTS + 1,
    NG_CODE_BYTES = NG_CODE_SLOTS * NG_CODE_STRIDE
};

typedef struct {
    NGJITCache cache; // first member, freed by ng_jit_free
    uint8_t *rx, *rw;
    bool used[NG_CODE_SLOTS];
} NGCodeArena;

static bool ng_code_sync(void *rx, void *rw, size_t length) {
#if defined(_WIN32)
    (void)rw;
    return FlushInstructionCache(GetCurrentProcess(), rx, length) != 0;
#elif defined(__APPLE__)
    if (rw != rx) sys_dcache_flush(rw, length);
    sys_icache_invalidate(rx, length);
    return true;
#else
    if (rw != rx) __builtin___clear_cache((char *)rw, (char *)rw + length);
    __builtin___clear_cache((char *)rx, (char *)rx + length);
    return true;
#endif
}

// Reject gaps and incorrectly protected views before touching a caller's pool.
static bool ng_code_view(uintptr_t addr, bool execute) {
    uintptr_t end = addr + NG_CODE_BYTES;
#if defined(_WIN32)
    while (addr < end) {
        MEMORY_BASIC_INFORMATION v;
        if (!VirtualQuery((void *)addr, &v, sizeof v) || v.State != MEM_COMMIT ||
            v.Protect != (execute ? PAGE_EXECUTE_READ : PAGE_READWRITE)) return false;
        uintptr_t next = (uintptr_t)v.BaseAddress + v.RegionSize;
        if (next <= addr) return false;
        addr = next;
    }
#elif defined(__APPLE__)
    while (addr < end) {
        vm_address_t start = addr;
        vm_size_t length = 0;
        natural_t depth = 0;
        vm_region_submap_info_data_64_t info;
        do {
            mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
            if (vm_region_recurse_64(mach_task_self(), &start, &length, &depth,
                                     (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS ||
                start > addr || length <= addr - start || length > UINTPTR_MAX - start)
                return false;
            if (info.is_submap) {
                start = addr;
                if (++depth > 32) return false;
            }
        } while (info.is_submap);
        vm_prot_t wanted = VM_PROT_READ | (execute ? VM_PROT_EXECUTE : VM_PROT_WRITE);
        if ((info.protection & VM_PROT_ALL) != wanted) return false;
        addr = start + length;
    }
#elif defined(__linux__)
    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) return false;
    char line[512], permissions[5];
    unsigned long begin, next;
    while (addr < end && fgets(line, sizeof line, maps)) {
        if (sscanf(line, "%lx-%lx %4s", &begin, &next, permissions) != 3 || next <= addr) continue;
        if (begin > addr || strcmp(permissions, execute ? "r-xs" : "rw-s")) break;
        addr = next;
    }
    fclose(maps);
#else
    (void)execute;
    return false;
#endif
    return addr >= end;
}

static NGJITEntry ng_arena_publish(void *opaque, const uint8_t *code, size_t size) {
    NGCodeArena *arena = opaque;
    if (!size || size > NG_JIT_BUFFER) return NULL;
    for (unsigned i = 0; i < NG_CODE_SLOTS; ++i) {
        if (arena->used[i]) continue;
        uint8_t *rx = arena->rx + i * NG_CODE_STRIDE;
        uint8_t *rw = arena->rw + i * NG_CODE_STRIDE;
        memcpy(rw, code, size);
        if (!ng_code_sync(rx, rw, size) || memcmp(rx, code, size)) {
            memset(rw, 0, size);
            ng_code_sync(rx, rw, size);
            return NULL;
        }
        arena->used[i] = true;
        return (NGJITEntry)rx;
    }
    return NULL;
}

static void ng_arena_release(void *opaque, NGJITEntry entry) {
    NGCodeArena *arena = opaque;
    uintptr_t offset = (uintptr_t)entry - (uintptr_t)arena->rx;
    if (offset >= NG_CODE_BYTES || offset % NG_CODE_STRIDE) return;
    memset(arena->rw + offset, 0, NG_CODE_STRIDE);
    ng_code_sync(arena->rx + offset, arena->rw + offset, NG_CODE_STRIDE);
    arena->used[offset / NG_CODE_STRIDE] = false;
}

NGJITCache *ng_jit_create_arena(void *rx, void *rw, size_t capacity) {
    uintptr_t x = (uintptr_t)rx, w = (uintptr_t)rw;
    if (!x || !w || (x | w) % NG_CODE_ALIGN || capacity < NG_CODE_BYTES ||
        capacity > UINTPTR_MAX - x || capacity > UINTPTR_MAX - w ||
        (x < w + capacity && w < x + capacity) ||
        !ng_code_view(x, true) || !ng_code_view(w, false)) return NULL;

    // This range is on exclusive loan. Check the two views alias without
    // branching into any code; restore the bytes even on a mismatch.
    volatile uint8_t *read_view = rx, *write_view = rw;
    for (size_t i = 0; i < NG_CODE_BYTES; i += NG_CODE_ALIGN) {
        uint8_t initial = write_view[i];
        if (read_view[i] != initial) return NULL;
        uint8_t marker = initial ^ 0xff;
        write_view[i] = marker;
        bool same = read_view[i] == marker;
        write_view[i] = initial;
        if (!same || read_view[i] != initial) return NULL;
    }
    NGCodeArena *arena = calloc(1, sizeof *arena);
    if (!arena) return NULL;
    arena->rx = rx;
    arena->rw = rw;
    arena->cache.hooks = (NGJITHooks){arena, ng_arena_publish, ng_arena_release};
    return &arena->cache;
}

// App targets use only the explicitly loaned arena above. A denied desktop
// publication returns NULL to the interpreter, without retaining an RW page.
#if defined(_WIN32) || (defined(__linux__) && defined(MAP_ANONYMOUS)) || \
    (defined(__APPLE__) && TARGET_OS_OSX && !TARGET_OS_MACCATALYST)
static void ng_host_release(void *opaque, NGJITEntry entry) {
    (void)opaque;
#if defined(_WIN32)
    VirtualFree((void *)entry, 0, MEM_RELEASE);
#else
    munmap((void *)entry, NG_JIT_BUFFER);
#endif
}

static NGJITEntry ng_host_publish(void *opaque, const uint8_t *code, size_t size) {
    if (!size || size > NG_JIT_BUFFER) return NULL;
#if defined(_WIN32)
    void *p = VirtualAlloc(NULL, NG_JIT_BUFFER, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    if (!p) return NULL;
    memcpy(p, code, size);
    DWORD old;
    bool ready = VirtualProtect(p, NG_JIT_BUFFER, PAGE_EXECUTE_READ, &old) != 0;
#else
    void *p = mmap(NULL, NG_JIT_BUFFER, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) return NULL;
    memcpy(p, code, size);
    bool ready = mprotect(p, NG_JIT_BUFFER, PROT_READ | PROT_EXEC) == 0;
#endif
    if (!ready || !ng_code_sync(p, p, size)) {
        ng_host_release(opaque, (NGJITEntry)p);
        return NULL;
    }
    return (NGJITEntry)p;
}

NGJITCache *ng_jit_create_host(void) {
    return ng_jit_create((NGJITHooks){NULL, ng_host_publish, ng_host_release});
}
#else
NGJITCache *ng_jit_create_host(void) { return NULL; }
#endif
#endif // !__arm64e__
