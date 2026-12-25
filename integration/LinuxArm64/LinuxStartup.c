// SPDX-License-Identifier: GPL-3.0-or-later
#ifdef _WIN32
#define _CRT_RAND_S
#endif
#include "NGInternal.h"
#include "RootImage.h"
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

typedef struct {
    const char *path;
    size_t argc;
    const char *const *argv;
    const char *const *env;
} Arguments;

static NGStatus startup(NGGuest *g, const uint8_t *elf, const Arguments *args) {
    // Keep the interpreter and mmap arena out of the program break.
    const size_t image_end = (32u << 20) / NG_PAGE_SIZE;
    size_t end = g->interpreter_base ? image_end : NG_PAGE_COUNT;
    while (end && !g->pages[end - 1].bytes) --end;
    if (!end || end > image_end) return NG_BAD_SEGMENT;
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

    uint64_t words[1 + MAX_ARGS + 1 + MAX_ARGS + 1];
    size_t n = 0;
    words[n++] = args->argc;
    for (size_t i = 0; i < args->argc; i++) {
        const char *s = args->argv[i];
        if (!s || !(words[n++] = push(g, s, strlen(s) + 1)))
            return NG_BAD_STARTUP;
    }
    g->exec_path = push(g, args->path, strlen(args->path) + 1);
    if (!g->exec_path) return NG_BAD_STARTUP;
    const char *base = strrchr(args->path, '/');
    base = base ? base + 1 : args->path;
    size_t name_size = strlen(base);
    if (name_size >= sizeof g->task_name) name_size = sizeof g->task_name - 1;
    memcpy(g->task_name, base, name_size);
    words[n++] = 0;
    for (size_t i = 0; args->env[i]; i++) {
        const char *s = args->env[i];
        if (i == MAX_ARGS || !(words[n++] = push(g, s, strlen(s) + 1))) return NG_BAD_STARTUP;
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
                        size_t interp_size, const NGRoot *root, uint64_t step_limit,
                        size_t argc, const char *const argv[]) {
    if (!out) return NG_BAD_STARTUP;
    *out = NULL;
    if (!argc || argc > MAX_ARGS || !argv || !argv[0] || !*argv[0]) return NG_BAD_STARTUP;
    NGGuest *g = calloc(1, sizeof *g);
    if (!g) return NG_NO_MEMORY;
    g->pid = g->tid = 1;
    g->root = root;
    NGStatus status = interp ? ng_load_pair(g, elf, size, interp, interp_size)
                             : ng_load_elf(g, elf, size);
    static const char *const env[] = { "PATH=/bin:/usr/bin", "HOME=/home", "LANG=C", "TZ=UTC0", NULL };
    const Arguments args = {argv[0], argc, argv, env};
    if (status == NG_RUNNING) status = startup(g, elf, &args);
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
    return program(out, elf, size, NULL, 0, NULL, step_limit, argc, argv);
}

NGStatus ng_load_musl(NGGuest **out, const uint8_t *elf, size_t size,
                      const uint8_t *interp, size_t interp_size, uint64_t step_limit,
                      size_t argc, const char *const argv[]) {
    if (!interp) {
        if (out) *out = NULL;
        return NG_INVALID_ELF;
    }
    return program(out, elf, size, interp, interp_size, NULL, step_limit, argc, argv);
}

NGStatus ng_load_root(NGGuest **out, const NGRoot *root, uint64_t step_limit,
                      size_t argc, const char *const argv[]) {
    if (!out) return NG_BAD_STARTUP;
    *out = NULL;
    if (!root || !argc || !argv || !argv[0] || argv[0][0] != '/') return NG_BAD_STARTUP;
    int id = ng_root_resolve(root, 0, argv[0], true);
    const NGRootEntry *entry = ng_root_entry(root, id);
    if (!entry || (entry->mode & 0170000) != 0100000 || !(entry->mode & 0111))
        return NG_MISSING_PROGRAM;
    return program(out, entry->data, entry->size, NULL, 0, root, step_limit, argc, argv);
}

// Keep the original process live until all pointers have been copied and both
// the program and its interpreter have loaded into a fresh address space.
static int read_vector(const NGGuest *g, uint64_t ptr, const char **v,
                       char *storage, size_t *used, size_t *count) {
    for (size_t i = 0; i <= MAX_ARGS; i++) {
        uint64_t addr = 0;
        if (ptr && !ng_read(g, ptr + 8 * i, &addr, sizeof addr, NG_R)) return -14;
        if (!addr) {
            v[i] = NULL;
            *count = i;
            return 0;
        }
        if (i == MAX_ARGS) break;
        v[i] = storage + *used;
        do {
            if (*used == STARTUP_LIMIT) return -7;
            if (!ng_read(g, addr++, storage + *used, 1, NG_R)) return -14;
        } while (storage[(*used)++] != 0);
    }
    return -7;
}

int ng_execve(NGGuest *g) {
    if (!g->root) return -38;
    if (g->threads) return -11;
    char path[4096];
    for (size_t i = 0; ; i++) {
        if (i == sizeof path) return -36;
        if (!ng_read(g, g->x[0] + i, path + i, 1, NG_R)) return -14;
        if (!path[i]) break;
    }
    if (!*path) return -2;
    int id = ng_fs_resolve_exec(g, path);
    if (id < 0) return id;
    const NGRootEntry *entry = ng_root_entry(g->root, id);
    if (!entry || (entry->mode & 0170000) != 0100000 || !(entry->mode & 0111)) return -13;

    const char *argv[MAX_ARGS + 1], *env[MAX_ARGS + 1];
    size_t used = 0, argc = 0, envc = 0;
    char *storage = malloc(STARTUP_LIMIT);
    if (!storage) return -12;
    int err = read_vector(g, g->x[1], argv, storage, &used, &argc);
    if (!err) err = read_vector(g, g->x[2], env, storage, &used, &envc);
    if (err) {
        free(storage);
        return err;
    }
    if (!argc) argv[argc++] = "";
    const Arguments args = {entry->path, argc, argv, env};
    NGGuest *fresh = calloc(1, sizeof *fresh);
    if (!fresh) {
        free(storage);
        return -12;
    }
    fresh->root = g->root;
    NGStatus status = ng_load_elf(fresh, entry->data, entry->size);
    if (status == NG_RUNNING) status = startup(fresh, entry->data, &args);
    free(storage);
    if (status != NG_RUNNING) {
        ng_free(fresh);
        if (status == NG_NO_MEMORY) return -12;
        if (status == NG_MISSING_INTERPRETER) return -2;
        return status == NG_BAD_STARTUP ? -7 : -8;
    }

    uint64_t entry_pc = fresh->report.pc;
    fresh->report = g->report;
    fresh->report.pc = entry_pc;
    fresh->report.instruction = 0;
    fresh->step_limit = g->step_limit;
    fresh->pid = fresh->tid = g->pid;
    fresh->ppid = g->ppid;
    fresh->parent = g->parent;
    fresh->children = g->children;
    fresh->pending_signals = g->pending_signals;
    memcpy(fresh->signal_sender, g->signal_sender, sizeof fresh->signal_sender);
    fresh->idle_us = g->idle_us;
    fresh->allow_loopback = g->allow_loopback;
    fresh->allow_internet = g->allow_internet;
    fresh->fork_depth = g->fork_depth;
    fresh->next_tid = g->next_tid;
    fresh->sigmask = g->sigmask;
    for (int i = 1; i <= 64; i++)
        if (g->sigactions[i][0] == 1) fresh->sigactions[i][0] = 1; // SIG_IGN
    fresh->fs = g->fs;
    ng_fs_exec(fresh);
    ng_free_pages(g);
    memcpy(g, fresh, sizeof *g);
    free(fresh);
    return 0;
}
