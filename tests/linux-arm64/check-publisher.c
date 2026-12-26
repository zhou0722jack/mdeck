// SPDX-License-Identifier: GPL-3.0-or-later
#define _GNU_SOURCE
#include "NGInternal.h"
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#elif defined(__linux__)
#include <sys/mman.h>
#include <unistd.h>
#endif

enum { ARENA_SIZE = 64 * 1024, PC = 4096 };

static void run_native(NGJITCache *cache) {
    assert(cache);
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->step_limit = 100000;
    assert(ng_map_segment(g, PC, NULL, 0, NG_PAGE_SIZE, NG_W) == NG_RUNNING);
    ng_jit_attach(g, cache);
    // Cover reuse at the same PC and replacements in a full code cache.
    for (unsigned round = 0; round < 2; ++round) {
        for (unsigned i = 0; i < 128; ++i) {
            unsigned value = (round + 1) * 128 + i;
            // Slide one instruction at a time to visit every PC bucket.
            uint64_t pc = PC + i * 4;
            const uint32_t code[] = {
                0xd2800012u | (value << 5), // mov x18,#value
                0x91000640,                // add x0,x18,#1
                0x91000401,                // add x1,x0,#1
                0x14000000                 // b .
            };
            g->pages[PC / NG_PAGE_SIZE].flags = NG_W;
            assert(ng_write(g, pc, code, sizeof code));
            g->pages[PC / NG_PAGE_SIZE].flags = NG_X;
            for (unsigned pass = 0; pass < 2; ++pass) {
                g->report.pc = pc;
                assert(ng_run(g, 3) == NG_RUNNING);
                assert(g->report.pc == pc + 12);
                assert(g->x[18] == value && g->x[0] == value + 1 && g->x[1] == value + 2);
            }
        }
    }
    NGJITStats stats = ng_jit_stats(cache);
    assert(stats.compiled >= 256 && stats.hits >= 256 && !stats.rejected);
    ng_jit_attach(g, NULL);
    ng_jit_free(cache);
    g->report.pc = PC;
    assert(ng_run(g, 1) == NG_RUNNING && g->x[18] == 256);
    ng_free(g);
}

#if defined(_WIN32) || defined(__linux__)
static void run_aliases(uint8_t *rx, uint8_t *rw, uint8_t *other) {
    assert(!ng_jit_create_arena(NULL, rw, ARENA_SIZE));
    assert(!ng_jit_create_arena(rx, rw, 1024));
    assert(!ng_jit_create_arena(rx, rw, SIZE_MAX));
    assert(!ng_jit_create_arena(rx + 1, rw + 1, ARENA_SIZE - 1));
    assert(!ng_jit_create_arena(rx, rx, ARENA_SIZE));
    assert(!ng_jit_create_arena(rx, rx + 64, ARENA_SIZE - 64));
    assert(!ng_jit_create_arena(rw, rx, ARENA_SIZE));
    // Identical contents alone do not establish aliasing.
    assert(!ng_jit_create_arena(rx, other, ARENA_SIZE));
    assert(!other[0] && !rx[0]);
    rw[ARENA_SIZE - 1] = 42;
    run_native(ng_jit_create_arena(rx, rw, ARENA_SIZE));
    for (unsigned i = 0; i < ARENA_SIZE - 1; ++i) assert(rx[i] == 0);
    assert(rx[ARENA_SIZE - 1] == 42);
}
#endif

int main(void) {
    run_native(ng_jit_create_host());
#if defined(_WIN32)
    // Section attributes limit the two views. Neither mapped view is RWX.
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_EXECUTE_READWRITE,
                                        0, ARENA_SIZE, NULL);
    assert(section);
    uint8_t *rw = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, ARENA_SIZE);
    uint8_t *rx = MapViewOfFile(section, FILE_MAP_READ | FILE_MAP_EXECUTE, 0, 0, ARENA_SIZE);
    uint8_t *other = VirtualAlloc(NULL, ARENA_SIZE, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    assert(rx && rw && other);
    run_aliases(rx, rw, other);
    assert(VirtualFree(other, 0, MEM_RELEASE));
    assert(UnmapViewOfFile(rx) && UnmapViewOfFile(rw));
    assert(CloseHandle(section));
#elif defined(__linux__)
    int fd = memfd_create("nativeguest-publisher", MFD_CLOEXEC);
    assert(fd >= 0 && ftruncate(fd, ARENA_SIZE) == 0);
    uint8_t *rw = mmap(NULL, ARENA_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    uint8_t *rx = mmap(NULL, ARENA_SIZE, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);
    uint8_t *other = mmap(NULL, ARENA_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    assert(rx != MAP_FAILED && rw != MAP_FAILED && other != MAP_FAILED);
    run_aliases(rx, rw, other);
    assert(!munmap(rx, ARENA_SIZE) && !munmap(rw, ARENA_SIZE));
    assert(!munmap(other, ARENA_SIZE) && !close(fd));
#endif
    puts("PASS: host code publication, W^X views, cache replacement and release");
}
