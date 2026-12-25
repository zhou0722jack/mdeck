// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdlib.h>
#include <string.h>

enum {
    MAX_TASKS = 16, QUANTUM = 256,
    VM = 0x100, FS = 0x200, FILES = 0x400, SIGHAND = 0x800,
    THREAD = 0x10000, SYSVSEM = 0x40000, SETTLS = 0x80000,
    PARENT_SETTID = 0x100000, CHILD_CLEARTID = 0x200000,
    DETACHED = 0x400000, CHILD_SETTID = 0x1000000,
    WAIT = 0, WAKE = 1, WAIT_BITSET = 9, WAKE_BITSET = 10,
    PRIVATE = 128, CLOCK_REALTIME_FLAG = 256
};

// A thread owns registers, but the address space and file descriptors belong
// to the process. Only the interpreter's active task lives in NGGuest.
typedef struct {
    enum { UNUSED, READY, BLOCKED } state;
    uint32_t tid, nzcv, fpcr, fpsr;
    uint64_t pc, sp, tpidr, clear_child_tid, sigmask, x[31];
    uint8_t v[32][16];
    char task_name[16];
    uint64_t address;
    uint32_t bitset;
    bool local;
} Task;

typedef struct {
    Task tasks[MAX_TASKS];
    unsigned current, remaining;
    unsigned live;
} Threads;

static void save(Task *t, const NGGuest *g) {
    t->tid = g->tid;
    t->pc = g->report.pc;
    t->sp = g->sp;
    t->tpidr = g->tpidr;
    t->nzcv = g->nzcv;
    t->fpcr = g->fpcr;
    t->fpsr = g->fpsr;
    t->clear_child_tid = g->clear_child_tid;
    t->sigmask = g->sigmask;
    memcpy(t->x, g->x, sizeof t->x);
    memcpy(t->v, g->v, sizeof t->v);
    memcpy(t->task_name, g->task_name, sizeof t->task_name);
}

static void restore(NGGuest *g, const Task *t) {
    g->tid = t->tid;
    g->report.pc = t->pc;
    g->sp = t->sp;
    g->tpidr = t->tpidr;
    g->nzcv = t->nzcv;
    g->fpcr = t->fpcr;
    g->fpsr = t->fpsr;
    g->clear_child_tid = t->clear_child_tid;
    g->sigmask = t->sigmask;
    memcpy(g->x, t->x, sizeof t->x);
    memcpy(g->v, t->v, sizeof t->v);
    memcpy(g->task_name, t->task_name, sizeof t->task_name);
    g->exclusive_size = 0;
}

static Threads *scheduler(NGGuest *g) {
    if (!g->threads) {
        Threads *s = calloc(1, sizeof *s);
        if (!s) return NULL;
        if (!g->tid) g->tid = 1;
        s->tasks[0].state = READY;
        s->live = 1;
        if (!g->next_tid) g->next_tid = g->tid + 1;
        s->remaining = QUANTUM;
        g->threads = s;
    }
    return g->threads;
}

void ng_thread_destroy(NGGuest *g) {
    free(g->threads);
    g->threads = NULL;
}

// Called after the SVC has advanced PC and committed its result. A yielding
// task must resume at the instruction following SVC.
bool ng_thread_tick(NGGuest *g) {
    Threads *s = g->threads;
    if (!s || (s->remaining && --s->remaining)) return true;
    s->remaining = QUANTUM;
    for (unsigned i = 1; i <= MAX_TASKS; ++i) {
        unsigned next = (s->current + i) % MAX_TASKS;
        if (s->tasks[next].state != READY) continue;
        if (next != s->current) {
            Task *old = &s->tasks[s->current];
            if (old->state != UNUSED) save(old, g);
            restore(g, &s->tasks[next]);
            s->current = next;
        }
        // The sole remaining task can run directly, including a later fork.
        if (s->live == 1) ng_thread_destroy(g);
        return true;
    }
    s->remaining = 0;
    return false;
}

static bool tid_pointer(const NGGuest *g, uint64_t addr) {
    if ((addr & 3) || addr / NG_PAGE_SIZE >= NG_PAGE_COUNT) return false;
    const NGPage *page = &g->pages[addr / NG_PAGE_SIZE];
    return page->bytes && (page->flags & NG_W);
}

static int64_t clone_thread(NGGuest *g) {
    const uint64_t flags = g->x[0];
    const unsigned required = VM | SIGHAND | THREAD;
    const unsigned known = required | FS | FILES | SYSVSEM | SETTLS |
                           PARENT_SETTID | CHILD_CLEARTID | DETACHED | CHILD_SETTID;
    if (g->children) return -11;
    if ((flags & required) != required) return -22;
    if ((flags & ~(uint64_t)known) || !(flags & FS) || !(flags & FILES)) return -38;
    if (g->x[1] & 15) return -22;
    // The arm64 ABI uses parent_tid, tls, child_tid in x2, x3, x4.
    if (((flags & PARENT_SETTID) && !tid_pointer(g, g->x[2])) ||
        ((flags & CHILD_SETTID) && !tid_pointer(g, g->x[4]))) return -14;
    Threads *s = scheduler(g);
    if (!s) return -12;
    unsigned slot = 0;
    while (slot < MAX_TASKS && s->tasks[slot].state != UNUSED) ++slot;
    // A child can create threads while its parent creates another process.
    NGGuest *owner = g->parent ? g->parent : g;
    if (slot == MAX_TASKS || owner->next_tid > INT32_MAX) return -11;
    Task *child = &s->tasks[slot];
    save(child, g);
    child->state = READY;
    child->pc += 4;
    child->tid = owner->next_tid++;
    ++s->live;
    child->x[0] = 0;
    if (g->x[1]) child->sp = g->x[1];
    if (flags & SETTLS) child->tpidr = g->x[3];
    child->clear_child_tid = (flags & CHILD_CLEARTID) ? g->x[4] : 0;
    if (flags & PARENT_SETTID) ng_write(g, g->x[2], &child->tid, 4);
    if (flags & CHILD_SETTID) ng_write(g, g->x[4], &child->tid, 4);
    return child->tid;
}

static unsigned wake(Threads *s, uint64_t addr, bool local, uint32_t bits, unsigned limit) {
    if (!s) return 0;
    unsigned n = 0;
    for (unsigned i = 0; i < MAX_TASKS && n < limit; ++i) {
        Task *t = &s->tasks[i];
        if (t->state == BLOCKED && t->address == addr && t->local == local && (t->bitset & bits)) {
            t->state = READY;
            ++n;
        }
    }
    return n;
}

// An anonymous shared futex is keyed by backing page and word offset.
// Equal virtual addresses can refer to distinct mappings after MAP_FIXED.
static unsigned wake_processes(NGGuest *g, uint64_t addr, uint32_t bits, uint32_t limit) {
    const NGPage *page = &g->pages[addr / NG_PAGE_SIZE];
    unsigned n = 0;
    for (unsigned slot = 0; slot <= NG_MAX_CHILDREN && n < limit; ++slot) {
        NGGuest *p = ng_process_at(g, slot);
        if (!p || p->report.status != NG_RUNNING || !p->futex_waiting ||
            !(p->futex_mask & bits) || p->futex_addr % NG_PAGE_SIZE != addr % NG_PAGE_SIZE)
            continue;
        const NGPage *other = &p->pages[p->futex_addr / NG_PAGE_SIZE];
        if (!other->shared || other->bytes != page->bytes) continue;
        p->futex_waiting = false;
        ++n;
    }
    return n;
}

static int64_t futex(NGGuest *g) {
    const uint64_t addr = g->x[0];
    const uint32_t op = (uint32_t)g->x[1], val = (uint32_t)g->x[2];
    const bool local = (op & PRIVATE) != 0;
    const uint32_t cmd = op & ~(PRIVATE | CLOCK_REALTIME_FLAG);
    if (cmd != WAIT && cmd != WAIT_BITSET && cmd != WAKE && cmd != WAKE_BITSET) return -38;
    if (cmd != WAIT_BITSET && (op & CLOCK_REALTIME_FLAG)) return -38;
    const uint32_t bits = cmd == WAIT || cmd == WAKE ? UINT32_MAX : (uint32_t)g->x[5];
    if (!bits || (addr & 3)) return -22;
    uint32_t word;
    if (!ng_read(g, addr, &word, sizeof word, NG_R)) return -14;
    const bool shared = !local && g->pages[addr / NG_PAGE_SIZE].shared;
    if (shared && g->threads) return -38; // Only single-threaded process waiters.
    if (cmd == WAKE || cmd == WAKE_BITSET) {
        if (shared) return wake_processes(g, addr, bits, val);
        return wake(g->threads, addr, local, bits, val);
    }
    if (word != val) return -11;
    if (g->x[3]) return -38; // Timed waits require a scheduler deadline.
    if (shared) {
        g->futex_addr = addr;
        g->futex_mask = bits;
        g->futex_waiting = true;
        return 0;
    }
    Threads *s = scheduler(g);
    if (!s) return -12;
    Task *task = &s->tasks[s->current];
    task->address = addr;
    task->bitset = bits;
    task->local = local;
    task->state = BLOCKED;
    s->remaining = 0;
    return 0;
}

static NGStatus exit_thread(NGGuest *g) {
    Threads *s = g->threads;
    if (g->clear_child_tid) {
        uint32_t zero = 0;
        if (ng_write(g, g->clear_child_tid, &zero, sizeof zero))
            wake(s, g->clear_child_tid, false, UINT32_MAX, 1);
        g->clear_child_tid = 0;
    }
    if (s) {
        s->tasks[s->current].state = UNUSED;
        s->remaining = 0;
        if (--s->live) return NG_RUNNING;
    }
    g->report.exit_code = (int)(g->x[0] & 255);
    return NG_EXITED;
}

NGStatus ng_thread_call(NGGuest *g, uint32_t nr) {
    int64_t result;
    switch (nr) {
        case 93: return exit_thread(g);
        case 98: result = futex(g); break;
        case 124:
            if (g->threads) ((Threads *)g->threads)->remaining = 0;
            result = 0;
            break;
        case 220: result = clone_thread(g); break;
        default: result = -38; break;
    }
    if (result == -38) g->report.last_unknown_syscall = nr;
    g->x[0] = (uint64_t)result;
    return NG_RUNNING;
}
