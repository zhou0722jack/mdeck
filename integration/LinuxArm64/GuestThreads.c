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
    uint64_t address, deadline, poll_deadline;
    NGPage shared_key;
    uint32_t bitset;
    bool local, retry;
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
    t->poll_deadline = g->poll_deadline;
    t->retry = g->retry;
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
    g->poll_deadline = t->poll_deadline;
    g->retry = t->retry;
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
    Threads *s = g->threads;
    if (s) {
        for (unsigned i = 0; i < MAX_TASKS; ++i) ng_page_drop(&s->tasks[i].shared_key);
    }
    free(g->threads);
    g->threads = NULL;
}

// One virtual microsecond per instruction across the entire process tree.
// Only advance idle time when every runnable task has been exhausted.
static uint64_t add_us(uint64_t a, uint64_t b) {
    return b > UINT64_MAX - a ? UINT64_MAX : a + b;
}

uint64_t ng_time_us(NGGuest *g) {
    NGGuest *root = ng_process_at(g, 0);
    return add_us(root->report.steps, root->idle_us);
}

static uint64_t earliest(uint64_t a, uint64_t b) {
    return !a || (b && b < a) ? b : a;
}

bool ng_timer_skip(NGGuest *g) {
    NGGuest *root = ng_process_at(g, 0);
    uint64_t deadline = 0;
    for (unsigned slot = 0; slot <= NG_MAX_CHILDREN; ++slot) {
        NGGuest *p = ng_process_at(root, slot);
        if (!p || p->report.status != NG_RUNNING) continue;
        deadline = earliest(deadline, p->futex_deadline);
        deadline = earliest(deadline, p->poll_deadline);
    }
    if (!deadline) return false;
    uint64_t now = ng_time_us(root);
    if (deadline > now) root->idle_us += deadline - now;
    // Let a solitary ppoll re-execute its SVC and consume the expired timer.
    if (root->poll_deadline && root->poll_deadline <= ng_time_us(root)) root->retry = false;
    return true;
}

static void refresh_deadline(NGGuest *g) {
    Threads *s = g->threads;
    g->futex_deadline = 0;
    for (unsigned i = 0; i < MAX_TASKS; ++i)
        if (s->tasks[i].state == BLOCKED)
            g->futex_deadline = earliest(g->futex_deadline, s->tasks[i].deadline);
}

static void resume(Task *t) {
    ng_page_drop(&t->shared_key);
    t->deadline = 0;
    t->state = READY;
}

void ng_futex_interrupt(NGGuest *g) {
    if (!g->futex_waiting) return;
    g->futex_waiting = false;
    g->futex_deadline = 0;
    Threads *s = g->threads;
    if (s) {
        // The last active task may have exited while its peers were blocked.
        for (unsigned i = 0; i < MAX_TASKS; ++i) {
            unsigned slot = (s->current + i) % MAX_TASKS;
            Task *t = &s->tasks[slot];
            if (t->state != BLOCKED) continue;
            resume(t);
            break;
        }
        refresh_deadline(g);
        ng_thread_tick(g);
    }
    g->x[0] = (uint64_t)-4; // -EINTR
}

void ng_futex_expire(NGGuest *g) {
    if (!g->futex_deadline) return;
    uint64_t now = ng_time_us(g);
    if (now < g->futex_deadline) return;
    Threads *s = g->threads;
    if (!s) { // Shared-page process waiter
        g->futex_waiting = false;
        g->futex_deadline = 0;
        g->x[0] = (uint64_t)-110;
        return;
    }
    for (unsigned i = 0; i < MAX_TASKS; ++i) {
        Task *t = &s->tasks[i];
        if (t->state != BLOCKED || !t->deadline || now < t->deadline) continue;
        resume(t);
        if (i == s->current) g->x[0] = (uint64_t)-110;
        else t->x[0] = (uint64_t)-110;
    }
    refresh_deadline(g);
    if (g->futex_waiting) {
        g->futex_waiting = false;
        ng_thread_tick(g);
    }
}

// Called after the SVC has advanced PC and committed its result. A yielding
// task must resume at the instruction following SVC.
bool ng_thread_tick(NGGuest *g) {
    Threads *s = g->threads;
    if (!s || (!g->retry && s->remaining && --s->remaining)) return true;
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
    bool externally_wakeable = false;
    for (unsigned i = 0; i < MAX_TASKS; ++i)
        if (s->tasks[i].shared_key.bytes) externally_wakeable = true;
    if (g->futex_deadline || externally_wakeable) {
        g->futex_waiting = true;
        return true;
    }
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
    NGGuest *owner = ng_process_at(g, 0);
    if (slot == MAX_TASKS || owner->next_tid > INT32_MAX) return -11;
    Task *child = &s->tasks[slot];
    save(child, g);
    child->state = READY;
    child->deadline = child->poll_deadline = 0;
    child->retry = false;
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

static unsigned wake(NGGuest *g, uint64_t addr, bool local, uint32_t bits, unsigned limit,
                     const uint8_t *key) {
    Threads *s = g->threads;
    if (!s) return 0;
    unsigned n = 0;
    for (unsigned i = 0; i < MAX_TASKS && n < limit; ++i) {
        Task *t = &s->tasks[i];
        if (t->state != BLOCKED || t->shared_key.bytes != key || t->local != local ||
            !(t->bitset & bits)) continue;
        if (key ? t->address % NG_PAGE_SIZE != addr % NG_PAGE_SIZE : t->address != addr) continue;
        resume(t);
        ++n;
    }
    if (n && g->futex_deadline) refresh_deadline(g);
    if (n && g->futex_waiting) {
        g->futex_waiting = false;
        ng_thread_tick(g);
    }
    return n;
}

// A shared futex is keyed by backing page and word offset.
// Equal virtual addresses can refer to distinct mappings after MAP_FIXED.
static unsigned wake_processes(NGGuest *g, uint64_t addr, uint32_t bits, uint32_t limit) {
    const NGPage *page = &g->pages[addr / NG_PAGE_SIZE];
    unsigned n = 0;
    for (unsigned slot = 0; slot <= NG_MAX_CHILDREN && n < limit; ++slot) {
        NGGuest *p = ng_process_at(g, slot);
        if (!p || p->report.status != NG_RUNNING) continue;
        ng_futex_expire(p);
        if (p->threads) {
            n += wake(p, addr, false, bits, limit - n, page->bytes);
            continue;
        }
        if (!p->futex_waiting ||
            !(p->futex_mask & bits) || p->futex_addr % NG_PAGE_SIZE != addr % NG_PAGE_SIZE)
            continue;
        const NGPage *other = &p->pages[p->futex_addr / NG_PAGE_SIZE];
        if (!other->shared || other->bytes != page->bytes) continue;
        p->futex_waiting = false;
        p->futex_deadline = 0;
        ++n;
    }
    return n;
}

// WAIT takes a relative interval, WAIT_BITSET an absolute time. Round up
// sub-microsecond intervals so a positive wait cannot expire early.
static int read_deadline(NGGuest *g, uint32_t cmd, bool realtime, uint64_t *out) {
    int64_t ts[2];
    if (!ng_read(g, g->x[3], ts, sizeof ts, NG_R)) return -14;
    if (ts[0] < 0 || ts[1] < 0 || ts[1] >= 1000000000) return -22;
    uint64_t epoch = realtime ? UINT64_C(1704067200) : 0;
    uint64_t sec = (uint64_t)ts[0];
    if (sec < epoch) {
        *out = 0;
        return 0;
    }
    sec -= epoch;
    uint64_t us = sec > UINT64_MAX / 1000000 ? UINT64_MAX :
                  add_us(sec * 1000000, (uint64_t)(ts[1] + 999) / 1000);
    *out = cmd == WAIT ? add_us(ng_time_us(g), us) : us;
    return 0;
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
    uint64_t deadline = 0;
    bool timed = (cmd == WAIT || cmd == WAIT_BITSET) && g->x[3];
    if (timed) {
        int error = read_deadline(g, cmd, (op & CLOCK_REALTIME_FLAG) != 0, &deadline);
        if (error) return error;
    }
    uint32_t word;
    if (!ng_read(g, addr, &word, sizeof word, NG_R)) return -14;
    const bool shared = !local && g->pages[addr / NG_PAGE_SIZE].shared;
    if (cmd == WAKE || cmd == WAKE_BITSET) {
        if (shared) return wake_processes(g, addr, bits, val);
        return wake(g, addr, local, bits, val, NULL);
    }
    if (word != val) return -11;
    if (timed && deadline <= ng_time_us(g)) return -110;
    if (shared && !g->threads) {
        g->futex_addr = addr;
        g->futex_mask = bits;
        g->futex_waiting = true;
        g->futex_deadline = deadline;
        return 0;
    }
    Threads *s = scheduler(g);
    if (!s) return -12;
    Task *task = &s->tasks[s->current];
    // Another thread may replace this mapping before the wake.
    if (shared && !ng_page_clone(&task->shared_key, &g->pages[addr / NG_PAGE_SIZE])) return -12;
    task->address = addr;
    task->deadline = deadline;
    g->futex_deadline = earliest(g->futex_deadline, deadline);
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
        if (ng_write(g, g->clear_child_tid, &zero, sizeof zero)) {
            if (g->pages[g->clear_child_tid / NG_PAGE_SIZE].shared)
                wake_processes(g, g->clear_child_tid, UINT32_MAX, 1);
            else wake(g, g->clear_child_tid, false, UINT32_MAX, 1, NULL);
        }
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
    ng_futex_expire(g);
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
