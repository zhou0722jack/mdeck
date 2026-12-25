// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_NG_INTERNAL_H
#define MDECK_NG_INTERNAL_H

#include "NativeGuest.h"
#include <stdbool.h>

enum { NG_X = 1, NG_W = 2, NG_R = 4, NG_PAGE_SIZE = 4096,
       NG_PAGE_COUNT = 16384, NG_MAX_CHILDREN = 4, NG_RETRY = -4096 };

typedef struct {
    uint8_t *bytes;
    uint8_t flags;
    uint8_t kind;
    bool shared;
} NGPage;

bool ng_page_create(NGPage *page, uint8_t flags, uint8_t kind, bool shared);
bool ng_page_clone(NGPage *dst, const NGPage *src);
void ng_page_drop(NGPage *page);
uint64_t ng_page_version(const NGPage *page);
bool ng_accessible(const NGGuest *g, uint64_t addr, size_t size, uint8_t access);

struct NGGuest {
    NGReport report;
    uint64_t step_limit;
    uint64_t x[31];
    uint64_t sp;
    uint64_t tpidr;
    uint32_t nzcv;
    uint8_t v[32][16];
    uint32_t fpcr, fpsr;
    uint64_t exclusive_addr;
    uint64_t exclusive_version;
    uint8_t exclusive_size;
    uint64_t phdr, phnum, load_bias;
    uint64_t interpreter_base, interpreter_entry;
    uint64_t exec_path;
    char task_name[16];
    uint64_t brk_base, brk_current;
    uint64_t clear_child_tid;
    void *fs;
    const NGRoot *root;
    void *threads;
    void *children;
    NGGuest *parent;
    bool retry, futex_waiting, vfork_child, reaped_resources;
    uint64_t futex_addr;
    uint32_t futex_mask;
    uint64_t pending_signals;
    uint32_t term_signal;
    uint32_t pid, ppid, tid;
    uint32_t next_tid;
    unsigned fork_depth;
    uint64_t sigmask;
    uint64_t sigactions[65][4];
    NGPage pages[NG_PAGE_COUNT];
};

// Internal load helpers operate on a fresh zeroed guest. ng_free owns all pages.
NGStatus ng_load_elf(NGGuest *g, const uint8_t *elf, size_t size);
NGStatus ng_load_pair(NGGuest *g, const uint8_t *elf, size_t size,
                      const uint8_t *interp, size_t interp_size);
NGStatus ng_map_segment(NGGuest *g, uint64_t addr, const uint8_t *src,
                        uint64_t filesz, uint64_t memsz, uint32_t flags);
bool ng_read(const NGGuest *g, uint64_t addr, void *dst, size_t size, uint8_t access);
bool ng_write(NGGuest *g, uint64_t addr, const void *src, size_t size);
void ng_free_pages(NGGuest *g);

// ng_execute advances report.pc on success only. The caller fetches and counts.
NGStatus ng_execute(NGGuest *g, uint32_t insn);
bool ng_condition(uint32_t nzcv, unsigned cond);
NGStatus ng_integer(NGGuest *g, uint32_t insn);
NGStatus ng_vector(NGGuest *g, uint32_t insn);
NGStatus ng_load_store(NGGuest *g, uint32_t insn);
int64_t ng_vm_call(NGGuest *g, uint32_t nr);
int64_t ng_fs_call(NGGuest *g, uint32_t nr);
bool ng_fs_open(const NGGuest *g, uint32_t fd);
bool ng_fs_ipc(const NGGuest *g, uint32_t fd);
unsigned ng_fs_output(const NGGuest *g, uint32_t fd);
void ng_fs_destroy(NGGuest *g);
int64_t ng_fs_bytes(const NGGuest *g, uint32_t fd, const uint8_t **data, size_t *size);
bool ng_fs_copy(NGGuest *dst, const NGGuest *src);
int ng_fs_resolve_exec(const NGGuest *g, const char *path);
void ng_fs_exec(NGGuest *g);
int ng_execve(NGGuest *g);
NGStatus ng_thread_call(NGGuest *g, uint32_t nr);
bool ng_thread_tick(NGGuest *g);
void ng_thread_destroy(NGGuest *g);
NGStatus ng_process_call(NGGuest *g, uint32_t nr);
NGGuest *ng_process_at(NGGuest *g, unsigned slot);
NGGuest *ng_process_find(NGGuest *g, uint32_t pid);
int64_t ng_signal_send(NGGuest *sender, NGGuest *target, int sig);
void ng_signal_pending(NGGuest *g);
bool ng_process_tick(NGGuest *g);
void ng_process_progress(NGGuest *g);
void ng_process_destroy(NGGuest *g);
NGStatus ng_syscall(NGGuest *g);

#endif
