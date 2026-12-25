// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

// A single guest child runs before its parent. Only the immutable root is
// borrowed. No host process, address space, descriptor or signal is involved.
typedef struct {
    NGGuest *guest;
    uint64_t started;
} Child;

enum {
    LX_SIGCHLD = 17, LX_VM = 0x100, LX_VFORK = 0x4000, LX_PARENT_SETTID = 0x100000,
    LX_CHILD_CLEARTID = 0x200000, LX_CHILD_SETTID = 0x1000000,
    LX_NOHANG = 1, LX_UNTRACED = 2, LX_CONTINUED = 8
};

void ng_process_destroy(NGGuest *g) {
    Child *child = g->children;
    if (!child) return;
    g->children = NULL;
    ng_free(child->guest);
    free(child);
}

static bool copy_process(NGGuest *dst, const NGGuest *src) {
    // The syscall's PC has not advanced yet. Parent and child resume after SVC.
    dst->report = src->report;
    dst->report.pc += 4;
    dst->step_limit = src->step_limit;
    memcpy(dst->x, src->x, sizeof dst->x);
    dst->x[0] = 0;
    dst->sp = src->x[1] ? src->x[1] : src->sp;
    dst->tpidr = src->tpidr;
    dst->nzcv = src->nzcv;
    memcpy(dst->v, src->v, sizeof dst->v);
    dst->fpcr = src->fpcr;
    dst->fpsr = src->fpsr;
    dst->phdr = src->phdr;
    dst->phnum = src->phnum;
    dst->load_bias = src->load_bias;
    dst->interpreter_base = src->interpreter_base;
    dst->interpreter_entry = src->interpreter_entry;
    dst->exec_path = src->exec_path;
    memcpy(dst->task_name, src->task_name, sizeof dst->task_name);
    dst->brk_base = src->brk_base;
    dst->brk_current = src->brk_current;
    dst->root = src->root;
    dst->ppid = src->pid ? src->pid : 1;
    dst->tid = dst->pid = src->next_tid;
    dst->fork_depth = 1;
    dst->sigmask = src->sigmask;
    memcpy(dst->sigactions, src->sigactions, sizeof dst->sigactions);
    if (!ng_fs_copy(dst, src)) return false;
    for (size_t i = 0; i < NG_PAGE_COUNT; ++i) {
        const NGPage *from = &src->pages[i];
        if (!from->bytes) continue;
        NGPage *to = &dst->pages[i];
        to->bytes = malloc(NG_PAGE_SIZE);
        if (!to->bytes) return false;
        memcpy(to->bytes, from->bytes, NG_PAGE_SIZE);
        to->kind = from->kind;
        to->flags = from->flags;
    }
    return true;
}

static int64_t clone_process(NGGuest *g) {
    const uint64_t flags = g->x[0];
    const uint64_t supported = LX_CHILD_SETTID | LX_CHILD_CLEARTID | LX_PARENT_SETTID | 255;
    // vfork + execve users need child-first scheduling. This subset never shares
    // writable memory with the parent, even between vfork and execve.
    bool vfork = flags == (LX_VM | LX_VFORK | LX_SIGCHLD);
    if ((flags & 255) != LX_SIGCHLD || (!vfork && (flags & ~supported)) || (g->x[1] & 15))
        return -22;
    if (g->children || g->threads || g->fork_depth) return -11;
    if (!g->next_tid) {
        uint32_t current = g->tid ? g->tid : g->pid;
        g->next_tid = current ? current + 1 : 2;
    }
    if (!g->next_tid || g->next_tid > INT32_MAX) return -11;
    Child *child = calloc(1, sizeof *child);
    if (!child) return -12;
    NGGuest *c = calloc(1, sizeof *c);
    if (!c || !copy_process(c, g)) {
        ng_free(c);
        free(child);
        return -12;
    }

    // Linux arm64 clone uses x2 for parent_tid, x4 for child_tid.
    if (flags & LX_CHILD_CLEARTID) c->clear_child_tid = g->x[4];
    if (((flags & LX_CHILD_SETTID) && !ng_write(c, g->x[4], &c->pid, sizeof c->pid)) ||
        ((flags & LX_PARENT_SETTID) && !ng_write(g, g->x[2], &c->pid, sizeof c->pid))) {
        ng_free(c);
        free(child);
        return -14;
    }
    child->guest = c;
    child->started = g->report.steps;
    g->children = child;
    ++g->next_tid;
    return c->pid;
}

bool ng_process_tick(NGGuest *g) {
    Child *child = g->children;
    if (!child || child->guest->report.status != NG_RUNNING) return false;
    NGGuest *c = child->guest;
    ng_run(c, 1);
    NGReport *r = &g->report;
    r->instruction = 0;
    const NGReport *p = &c->report;
    if (p->status == NG_THREAD_DEADLOCK) r->status = NG_THREAD_DEADLOCK;
    // Parent execution is suspended, so only the child appends to either log.
    if (p->output_size > r->output_size) {
        memcpy(r->output + r->output_size, p->output + r->output_size, p->output_size - r->output_size);
        r->output_size = p->output_size;
    }
    if (p->stderr_size > r->stderr_size) {
        memcpy(r->stderr_data + r->stderr_size, p->stderr_data + r->stderr_size,
               p->stderr_size - r->stderr_size);
        r->stderr_size = p->stderr_size;
    }
    r->last_unknown_syscall = p->last_unknown_syscall;
    return true;
}

static int64_t wait_child(NGGuest *g) {
    int32_t wanted = (int32_t)g->x[0];
    uint32_t options = (uint32_t)g->x[2];
    if (options & ~(LX_NOHANG | LX_UNTRACED | LX_CONTINUED)) return -22;
    Child *child = g->children;
    if (!child) return -10;
    NGGuest *c = child->guest;
    uint32_t pid = c->pid;
    if (wanted != -1 && wanted != 0 && wanted != (int32_t)pid) return -10;
    uint32_t status;
    switch (c->report.status) {
        case NG_RUNNING: return (options & LX_NOHANG) ? 0 : -11;
        case NG_EXITED: status = (uint32_t)c->report.exit_code << 8; break;
        case NG_FETCH_FAULT: case NG_DATA_FAULT: status = 11; break; // SIGSEGV
        case NG_UNSUPPORTED_INSTRUCTION: status = 4; break; // SIGILL
        default: return -5;
    }
    if (g->x[3]) {
        // Linux arm64 rusage starts with ru_utime. Match the virtual clock's microseconds.
        uint64_t elapsed = c->report.steps - child->started;
        uint64_t usage[18] = {elapsed / 1000000, elapsed % 1000000};
        if (!ng_write(g, g->x[3], usage, sizeof usage)) return -14;
    }
    if (g->x[1] && !ng_write(g, g->x[1], &status, sizeof status)) return -14;
    ng_process_destroy(g);
    return pid;
}

NGStatus ng_process_call(NGGuest *g, uint32_t nr) {
    int64_t result;
    switch (nr) {
        case 220: result = clone_process(g); break;
        case 260: result = wait_child(g); break;
        default: result = -38;
    }
    g->x[0] = (uint64_t)result;
    return NG_RUNNING;
}
