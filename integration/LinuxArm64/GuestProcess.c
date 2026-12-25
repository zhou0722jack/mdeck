// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

// Slot zero owns this flat scheduler and the session's instruction budget.
// parent points to that owner at every depth. ppid records the Linux parent.
enum { QUANTUM = 64, SLOTS = NG_MAX_CHILDREN + 1 };
typedef struct {
    NGGuest *slots[SLOTS];
    unsigned current, remaining;
    unsigned stalled;
} Family;

NGGuest *ng_process_at(NGGuest *g, unsigned slot) {
    NGGuest *root = g->parent ? g->parent : g;
    Family *family = root->children;
    if (!slot) return root;
    return family && slot < SLOTS ? family->slots[slot] : NULL;
}

NGGuest *ng_process_find(NGGuest *g, uint32_t pid) {
    for (unsigned i = 0; i < SLOTS; ++i) {
        NGGuest *p = ng_process_at(g, i);
        if (p && (p->pid ? p->pid : 1) == pid) return p;
    }
    return NULL;
}

enum {
    LX_SIGCHLD = 17, LX_VM = 0x100, LX_VFORK = 0x4000, LX_PARENT_SETTID = 0x100000,
    LX_CHILD_CLEARTID = 0x200000, LX_CHILD_SETTID = 0x1000000,
    LX_NOHANG = 1, LX_UNTRACED = 2, LX_CONTINUED = 8
};

void ng_process_destroy(NGGuest *g) {
    Family *family = g->children;
    if (!family) return;
    g->children = NULL;
    for (unsigned i = 1; i < SLOTS; ++i) ng_free(family->slots[i]);
    free(family);
}

static bool copy_process(NGGuest *dst, NGGuest *src) {
    dst->parent = src->parent ? src->parent : src;
    // The syscall's PC has not advanced yet. Parent and child resume after SVC.
    dst->report.pc = src->report.pc + 4;
    dst->report.exit_code = -1;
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
    dst->tid = dst->pid = dst->parent->next_tid;
    dst->fork_depth = src->fork_depth + 1;
    dst->allow_loopback = src->allow_loopback;
    dst->allow_internet = src->allow_internet;
    dst->signal_restorer = src->signal_restorer;
    dst->sigmask = src->sigmask;
    memcpy(dst->sigactions, src->sigactions, sizeof dst->sigactions);
    return ng_fs_copy(dst, src) && ng_clone_pages(dst, src);
}

static int64_t clone_process(NGGuest *g) {
    const uint64_t flags = g->x[0];
    const uint64_t supported = LX_CHILD_SETTID | LX_CHILD_CLEARTID | LX_PARENT_SETTID | 255;
    // Only the process that called vfork is suspended until exec or exit.
    bool vfork = flags == (LX_VM | LX_VFORK | LX_SIGCHLD);
    if ((flags & 255) != LX_SIGCHLD || (!vfork && (flags & ~supported)) || (g->x[1] & 15))
        return -22;
    // copy_process takes only the caller's CPU state, never its sibling threads.
    if ((vfork && g->threads) || g->fork_depth >= NG_MAX_CHILDREN) return -11;
    NGGuest *owner = g->parent ? g->parent : g;
    Family *family = owner->children;
    unsigned slot = 1;
    while (family && slot < SLOTS && family->slots[slot]) ++slot;
    if (slot == SLOTS) return -11;
    if (!owner->next_tid) {
        uint32_t current = owner->tid ? owner->tid : owner->pid;
        owner->next_tid = current ? current + 1 : 2;
    }
    if (!owner->next_tid || owner->next_tid > INT32_MAX) return -11;
    if (!family) family = calloc(1, sizeof *family);
    if (!family) return -12;
    NGGuest *c = calloc(1, sizeof *c);
    if (!c || !copy_process(c, g)) {
        ng_free(c);
        if (!owner->children) free(family);
        return -12;
    }

    // Linux arm64 clone uses x2 for parent_tid, x4 for child_tid.
    if (flags & LX_CHILD_CLEARTID) c->clear_child_tid = g->x[4];
    // Check the parent's destination before publishing a TID in shared memory.
    if (((flags & LX_PARENT_SETTID) && !ng_accessible(g, g->x[2], sizeof c->pid, NG_W)) ||
        ((flags & LX_CHILD_SETTID) && !ng_write(c, g->x[4], &c->pid, sizeof c->pid)) ||
        ((flags & LX_PARENT_SETTID) && !ng_write(g, g->x[2], &c->pid, sizeof c->pid))) {
        ng_free(c);
        if (!owner->children) free(family);
        return -14;
    }
    c->vfork_child = vfork;
    family->slots[slot] = c;
    family->current = slot;
    family->remaining = QUANTUM;
    family->stalled = 0;
    owner->children = family;
    ++owner->next_tid;
    return c->pid;
}

// A completed child keeps its wait status, but not open pipe endpoints.
static void finish(NGGuest *c) {
    if (c->reaped_resources) return;
    c->reaped_resources = true;
    NGGuest *owner = c->parent;
    Family *family = owner->children;
    // Adopt both live and zombie children before their old parent can be reaped.
    for (unsigned i = 1; i < SLOTS; ++i) {
        NGGuest *p = family->slots[i];
        if (!p) continue;
        if (p->ppid == c->pid) {
            p->ppid = owner->pid ? owner->pid : 1;
            p->vfork_child = false;
        }
    }
    // Reparenting also shortens the ancestry of deeper descendants.
    for (unsigned i = 1; i < SLOTS; ++i) {
        NGGuest *p = family->slots[i];
        if (!p) continue;
        p->fork_depth = 1;
        for (NGGuest *a = ng_process_find(p, p->ppid); a && a != owner;
             a = ng_process_find(a, a->ppid))
            ++p->fork_depth;
    }
    family->stalled = 0;
    if (c->report.status == NG_EXITED || c->report.status == NG_DATA_FAULT ||
        c->report.status == NG_FETCH_FAULT || c->report.status == NG_UNSUPPORTED_INSTRUCTION) {
        NGGuest *parent = ng_process_find(c, c->ppid);
        if (parent && parent->report.status == NG_RUNNING)
            ng_signal_send(c, parent, LX_SIGCHLD);
    }
    ng_fs_destroy(c);
    ng_thread_destroy(c);
    ng_free_pages(c);
    c->futex_waiting = false;
    c->vfork_child = false;
}

bool ng_process_tick(NGGuest *g) {
    Family *family = g->children;
    if (!family) return false;
    unsigned suspended = 0;
    for (unsigned i = 0; i < SLOTS; ++i) {
        NGGuest *p = i ? family->slots[i] : g;
        if (!p) continue;
        if (p->report.status != NG_RUNNING) {
            if (i) finish(p);
        } else if (p->futex_waiting) ng_futex_expire(p);
    }
    for (unsigned i = 1; i < SLOTS; ++i) {
        NGGuest *p = family->slots[i];
        if (!p || !p->vfork_child) continue;
        for (unsigned j = 0; j < SLOTS; ++j) {
            NGGuest *caller = j ? family->slots[j] : g;
            if (caller && (caller->pid ? caller->pid : 1) == p->ppid)
                suspended |= 1u << j;
        }
    }
    // A retry leaves the SVC and all arguments intact. A full round of
    // retries with no successful instruction has no external wake source.
    for (unsigned count = 0; count <= SLOTS; ++count) {
        unsigned i = family->current;
        NGGuest *p = i ? family->slots[i] : g;
        if (family->remaining && p && p->report.status == NG_RUNNING &&
            !p->futex_waiting && !((suspended | family->stalled) & (1u << i))) {
            --family->remaining;
            if (!i) return false;
            g->report.instruction = 0; // This step did not execute the owner's last SVC again.
            ng_run(p, 1);
            if (p->report.status != NG_RUNNING) {
                finish(p);
                family->stalled = 0;
                if (p->report.status == NG_THREAD_DEADLOCK) g->report.status = NG_THREAD_DEADLOCK;
            }
            return true;
        }
        family->current = (i + 1) % SLOTS;
        family->remaining = QUANTUM;
    }
    if (ng_net_wait(g)) {
        g->yield_network = true;
        family->stalled = 0;
        return true;
    }
    if (ng_timer_skip(g)) {
        family->stalled = 0;
        return true;
    }
    g->report.status = NG_THREAD_DEADLOCK;
    return true;
}

void ng_process_progress(NGGuest *g) {
    NGGuest *root = g->parent ? g->parent : g;
    Family *family = root->children;
    if (!family) return;
    if (g->retry && !g->threads) family->stalled |= 1u << family->current;
    else family->stalled = 0;
}

static int64_t wait_child(NGGuest *g) {
    int32_t wanted = (int32_t)g->x[0];
    uint32_t options = (uint32_t)g->x[2];
    if (options & ~(LX_NOHANG | LX_UNTRACED | LX_CONTINUED)) return -22;
    NGGuest *owner = g->parent ? g->parent : g;
    Family *family = owner->children;
    if (!family) return -10;
    for (unsigned i = 1; i < SLOTS; ++i) {
        NGGuest *p = family->slots[i];
        if (p && p->report.status != NG_RUNNING) finish(p);
    }
    unsigned slot = 1;
    bool live = false;
    for (; slot < SLOTS; ++slot) {
        NGGuest *p = family->slots[slot];
        if (!p || p->ppid != (g->pid ? g->pid : 1)) continue;
        if (wanted != -1 && wanted != 0 && wanted != (int32_t)p->pid) continue;
        if (p->report.status != NG_RUNNING) break;
        live = true;
    }
    if (slot == SLOTS) {
        if (!live) return -10;
        return (options & LX_NOHANG) ? 0 : NG_RETRY;
    }
    NGGuest *c = family->slots[slot];
    uint32_t pid = c->pid;
    uint32_t status;
    switch (c->report.status) {
        case NG_EXITED: status = c->term_signal ? c->term_signal : (uint32_t)c->report.exit_code << 8; break;
        case NG_FETCH_FAULT: case NG_DATA_FAULT: status = 11; break; // SIGSEGV
        case NG_UNSUPPORTED_INSTRUCTION: status = 4; break; // SIGILL
        default: return -5;
    }
    if (g->x[3]) {
        // Linux arm64 rusage starts with ru_utime. Match the virtual clock's microseconds.
        uint64_t elapsed = c->report.steps;
        uint64_t usage[18] = {elapsed / 1000000, elapsed % 1000000};
        if (!ng_write(g, g->x[3], usage, sizeof usage)) return -14;
    }
    if (g->x[1] && !ng_write(g, g->x[1], &status, sizeof status)) return -14;
    family->slots[slot] = NULL;
    ng_free(c);
    for (unsigned i = 1; i < SLOTS; ++i)
        if (family->slots[i]) return pid;
    ng_process_destroy(owner);
    return pid;
}

NGStatus ng_process_call(NGGuest *g, uint32_t nr) {
    int64_t result;
    switch (nr) {
        case 220: result = clone_process(g); break;
        case 260: result = wait_child(g); break;
        default: result = -38;
    }
    g->retry = result == NG_RETRY;
    if (!g->retry) g->x[0] = (uint64_t)result;
    return NG_RUNNING;
}
