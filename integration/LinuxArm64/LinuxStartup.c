// SPDX-License-Identifier: GPL-3.0-or-later
#ifdef _WIN32
#define _CRT_RAND_S
#endif
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>
#ifdef __linux__
#include <sys/random.h>
#endif

enum {
    MAX_ARGS = 128, STACK_TOP = NG_PAGE_SIZE * NG_PAGE_COUNT,
    STACK_SIZE = 1024 * 1024, STARTUP_LIMIT = 128 * 1024
};

static uint64_t push(NGGuest *g, const void *bytes, size_t n) {
    if (n > g->sp - (STACK_TOP - STARTUP_LIMIT)) return 0;
    g->sp -= n;
    return ng_write(g, g->sp, bytes, n) ? g->sp : 0;
}

static bool stack_random(uint8_t bytes[16]) {
#if defined(_WIN32)
    for (size_t i = 0; i < 16; i += sizeof(unsigned)) {
        unsigned value;
        if (rand_s(&value)) return false;
        memcpy(bytes + i, &value, sizeof value);
    }
    return true;
#elif defined(__linux__)
    return getrandom(bytes, 16, 0) == 16;
#else
    arc4random_buf(bytes, 16);
    return true;
#endif
}

static NGStatus startup(NGGuest *g, const uint8_t *elf, size_t argc, const char *const argv[]) {
    // Reserve the upper half for mmap and the stack. The program break follows the last LOAD.
    size_t end = g->interpreter_base ? NG_PAGE_COUNT / 2 : NG_PAGE_COUNT;
    while (end && !g->pages[end - 1].bytes) --end;
    if (!end || end > NG_PAGE_COUNT / 2) return NG_BAD_SEGMENT;
    g->brk_base = g->brk_current = end * NG_PAGE_SIZE;
    NGStatus status = ng_map_segment(g, STACK_TOP - STACK_SIZE, NULL, 0, STACK_SIZE, NG_R | NG_W);
    if (status != NG_RUNNING) return status;
    g->sp = STACK_TOP;
    if (!g->phdr) {
        // Tiny custom linker scripts may leave the program headers outside PT_LOAD.
        uint64_t phoff;
        memcpy(&phoff, elf + 32, sizeof phoff);
        g->phdr = push(g, elf + phoff, g->phnum * 56);
        if (!g->phdr) return NG_BAD_STARTUP;
    }
    uint8_t seed[16];
    if (!stack_random(seed)) return NG_BAD_STARTUP;
    uint64_t random = push(g, seed, sizeof seed);
    uint64_t platform = push(g, "aarch64", sizeof "aarch64");
    if (!random || !platform) return NG_BAD_STARTUP;

    static const char *const env[] = { "PATH=/bin:/usr/bin", "HOME=/home", "LANG=C", "TZ=UTC0" };
    uint64_t words[1 + MAX_ARGS + 1 + sizeof env / sizeof env[0] + 1];
    size_t n = 0;
    words[n++] = argc;
    for (size_t i = 0; i < argc; i++) {
        if (!argv[i] || !(words[n++] = push(g, argv[i], strlen(argv[i]) + 1)))
            return NG_BAD_STARTUP;
    }
    g->exec_path = push(g, argv[0], strlen(argv[0]) + 1);
    if (!g->exec_path) return NG_BAD_STARTUP;
    const char *base = strrchr(argv[0], '/');
    base = base ? base + 1 : argv[0];
    size_t name_size = strlen(base);
    if (name_size >= sizeof g->task_name) name_size = sizeof g->task_name - 1;
    memcpy(g->task_name, base, name_size);
    words[n++] = 0;
    for (size_t i = 0; i < sizeof env / sizeof env[0]; i++) {
        if (!(words[n++] = push(g, env[i], strlen(env[i]) + 1))) return NG_BAD_STARTUP;
    }
    words[n++] = 0;
    const uint64_t auxv[] = {
        3, g->phdr, 4, 56, 5, g->phnum, 6, NG_PAGE_SIZE, 7, g->interpreter_base,
        8, 0, 9, g->report.pc,
        11, 1000, 12, 1000, 13, 1000, 14, 1000, 15, platform,
        16, 3, // HWCAP_FP | HWCAP_ASIMD, baseline ARMv8 path only.
        17, 100, 23, 0, 25, random, 26, 0, 31, g->exec_path, 0, 0
    };
    size_t prefix = n * sizeof words[0];
    if (g->sp < STACK_TOP - STARTUP_LIMIT + prefix + sizeof auxv) return NG_BAD_STARTUP;
    g->sp -= (g->sp - prefix - sizeof auxv) & 15;
    if (!push(g, auxv, sizeof auxv) || !push(g, words, prefix)) return NG_BAD_STARTUP;
    if (g->interpreter_base) g->report.pc = g->interpreter_entry;
    return NG_RUNNING;
}

static NGStatus program(NGGuest **out, const uint8_t *elf, size_t size, const uint8_t *interp,
                        size_t interp_size, uint64_t step_limit, size_t argc, const char *const argv[]) {
    if (!out) return NG_BAD_STARTUP;
    *out = NULL;
    if (!argc || argc > MAX_ARGS || !argv || !argv[0] || !*argv[0]) return NG_BAD_STARTUP;
    NGGuest *g = calloc(1, sizeof *g);
    if (!g) return NG_NO_MEMORY;
    NGStatus status = interp ? ng_load_pair(g, elf, size, interp, interp_size)
                             : ng_load_elf(g, elf, size);
    if (status == NG_RUNNING) status = startup(g, elf, argc, argv);
    if (status != NG_RUNNING) {
        ng_free(g);
        return status;
    }
    g->report.exit_code = -1;
    g->step_limit = step_limit;
    *out = g;
    return NG_RUNNING;
}

NGStatus ng_load_program(NGGuest **out, const uint8_t *elf, size_t size, uint64_t step_limit,
                         size_t argc, const char *const argv[]) {
    return program(out, elf, size, NULL, 0, step_limit, argc, argv);
}

NGStatus ng_load_musl(NGGuest **out, const uint8_t *elf, size_t size,
                      const uint8_t *interp, size_t interp_size, uint64_t step_limit,
                      size_t argc, const char *const argv[]) {
    if (!interp) {
        if (out) *out = NULL;
        return NG_INVALID_ELF;
    }
    return program(out, elf, size, interp, interp_size, step_limit, argc, argv);
}
