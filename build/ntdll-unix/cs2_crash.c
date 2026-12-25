/* Producers never wait, allocate, format or log. The main-thread owner
 * retires a bank before reusing it. An interrupted writer can cost a sample,
 * but cannot write into a later launch, even after PID/PEB reuse. */
#include "cs2_crash.h"
#include <string.h>
#include <limits.h>
#include <time.h>
#include <stdatomic.h>
#include <pthread.h>

#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/mach_vm.h>
#endif

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2 &&
               ATOMIC_POINTER_LOCK_FREE == 2, "CS2 events require lock-free atomics");

uint64_t cs2_armed;
/* A stable, process-lifetime hint for PE. The Unix handler still validates
 * the session, thread and process, even if a transition races this load. */
static unsigned dispatch_pid;

int unixcall_ios_cs2_av_gate(void *args) {
    if (!args) return (int)0xC000000Du;
    *(const unsigned **)args = &dispatch_pid;
    return 0;
}
/* Reserve keys in the safe launch path. Darwin may provision C TLS on
 * first access, including on an unrelated thread writing a Wine error. */
static pthread_key_t ticket_key, tid_key;
static int keys_ready;
static unsigned current_tid(void) { return keys_ready ? (unsigned)(uintptr_t)pthread_getspecific(tid_key) : 0; }
static int register_thread(uint64_t token, unsigned tid) {
    return keys_ready &&
           !pthread_setspecific(tid_key,(void *)(uintptr_t)tid) &&
           !pthread_setspecific(ticket_key,(void *)(uintptr_t)token);
}

#define CS2_USER_AV_SLOTS 8
#define CS2_THREAD_SLOTS 128
#define CS2_VM_RING_SIZE 2048

struct cs2_user_av_slot {
    atomic_uint seq; /* odd = writer active, even = stable */
    struct cs2_fault f;
};

struct cs2_thread_slot {
    atomic_uint tid;
    atomic_uchar role;
    atomic_uchar idx;
};

struct cs2_vm_slot {
    atomic_uint seq; /* odd = writer active, even = stable */
    uint64_t token;
    uintptr_t base;
    size_t size;
    uint64_t ns;
    unsigned tid;
    unsigned char kind, sub, scope, role, role_idx, pad[3];
};

static struct cs2_vm_slot vm_ring[CS2_VM_RING_SIZE];
static atomic_uint vm_ring_pos;

struct bank {
    atomic_uint writers;
    _Atomic(void *) owner;
    atomic_uint pid, ready, term_ready, exit_ready;
    atomic_uint fault_seq; /* seqlock for c.fault publication & updates */
    unsigned vm_ring_total, vm_decommits, vm_releases, vm_mem_resets;
    unsigned vm_dead_reclaims, vm_swap_rels;
    struct cs2_counts c;
    struct cs2_user_av_slot user_av[CS2_USER_AV_SLOTS];
    struct cs2_thread_slot threads[CS2_THREAD_SLOTS];
};

static struct bank banks[4];
static _Atomic(struct bank *) current;
#define GET(x) __atomic_load_n(&(x), __ATOMIC_RELAXED)
#define SET(x,v) __atomic_store_n(&(x), (v), __ATOMIC_RELAXED)
#define INC(x) __atomic_add_fetch(&(x), 1, __ATOMIC_RELAXED)
#ifndef CS2_CLOCK
#ifdef __APPLE__
#define CS2_CLOCK() clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
#else
static inline uint64_t cs2_posix_clock(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
#define CS2_CLOCK() cs2_posix_clock()
#endif
#endif

static void diag_init(struct cs2_null_diag *d) {
    memset(d, 0, sizeof *d);
    d->t0_node_link = 99;
    d->t0_link_eq_queue = 99;
    d->t0_head_eq_node = 99;
    d->t0_queue_count = INT32_MIN;
    d->node_item = 99;
    d->node_zero_scope = CS_ZERO_UNKNOWN;
    d->node_align = 99;
    d->node_line_nz = 99;
    d->node_page4k_nz = 0xFFFFu;
    d->link_eq_live_head = 99;
    d->queue_page = 99;
    d->head_eq_node = 99;
    d->tail_eq_node = 99;
    d->head_eq_tail = 99;
    d->queue_count = INT32_MIN;
    d->frame_intact = 99;
    d->reg_consistent = 99;
    d->vmeta_fn_in_range = 99;
}

static void fault_init_probe(struct cs2_fault *f) {
    f->node_link = 99;
    f->link_eq_queue = 99;
    f->node_page = 99;
    diag_init(&f->diag);
}

static int site_eq(struct cs2_site a, struct cs2_site b) {
    return a.image == b.image && a.offset == b.offset && a.stamp == b.stamp;
}

/* The render signature is fixed. tier0's queue moves between builds.
 * Probe [NULL+8] independently of historical RVA labels. For other low
 * tier0 reads require the observed queue layout to avoid probing unrelated AVs. */
static int is_queue_site(struct cs2_site s) {
    return (s.image == CS_RENDER && s.offset == 0x4a74e) || s.image == CS_TIER;
}

static int is_queue_read(struct cs2_site s, unsigned access, unsigned low) {
    return is_queue_site(s) && access == 0 && low == 1;
}

static int is_queue_fault(struct cs2_site s, uintptr_t addr, uintptr_t r8, uintptr_t r10, uintptr_t r9) {
    if (addr == 8) return is_queue_site(s);
    return s.image == CS_TIER && addr < 0x10000u && r9 >= 0x10000u && r8 >= 0x10000u && r10 == r8 + 16u;
}

static void seqlock_begin(atomic_uint *seq) {
    for (;;) {
        unsigned s = atomic_load_explicit(seq, memory_order_relaxed);
        if (s & 1u) continue;
        if (atomic_compare_exchange_weak_explicit(seq, &s, s + 1u,
                memory_order_acquire, memory_order_relaxed))
            return;
    }
}

static void seqlock_end(atomic_uint *seq) {
    atomic_fetch_add_explicit(seq, 1u, memory_order_release);
}

static int seqlock_read_fault(atomic_uint *seq, const struct cs2_fault *src, struct cs2_fault *dst) {
    for (unsigned tries = 0; tries < 64; tries++) {
        unsigned s1 = atomic_load_explicit(seq, memory_order_acquire);
        if (s1 & 1u) continue;
        *dst = *src;
        atomic_thread_fence(memory_order_acquire);
        unsigned s2 = atomic_load_explicit(seq, memory_order_acquire);
        if (s1 == s2) return 1;
    }
    return 0;
}

static struct bank *pin(uint64_t token) {
    struct bank *b = atomic_load(&current);
    if (!token || !b) return NULL;
    atomic_fetch_add(&b->writers, 1);
    if (token == __atomic_load_n(&cs2_armed, __ATOMIC_SEQ_CST) && b == atomic_load(&current)) return b;
    atomic_fetch_sub(&b->writers, 1);
    return NULL;
}
static void done(struct bank *b) { atomic_fetch_sub(&b->writers, 1); }
static struct bank *live(uint64_t token) {
    if (!token) return NULL;
    struct bank *b = pin(token);
    if (b && b->exit_ready) { done(b); return NULL; }
    return b;
}

/* Lock-free thread role table (fixed allowlisted roles only). */
static void thread_role_set(struct bank *b, unsigned tid, unsigned char role, unsigned char idx, int overwrite) {
    if (!b || !tid) return;
    for (unsigned i = 0; i < CS2_THREAD_SLOTS; i++) {
        unsigned cur = atomic_load_explicit(&b->threads[i].tid, memory_order_acquire);
        if (cur == tid) {
            unsigned char prev = atomic_load_explicit(&b->threads[i].role, memory_order_relaxed);
            if (overwrite || prev == CS_ROLE_UNKNOWN || prev == CS_ROLE_WORKER) {
                if (role == CS_ROLE_GLOBPOOL && prev != CS_ROLE_GLOBPOOL)
                    INC(b->c.globpool_seen);
                atomic_store_explicit(&b->threads[i].role, role, memory_order_relaxed);
                atomic_store_explicit(&b->threads[i].idx, idx, memory_order_release);
            }
            return;
        }
        if (cur == 0) {
            unsigned expected = 0;
            if (atomic_compare_exchange_strong_explicit(&b->threads[i].tid, &expected, tid,
                    memory_order_acq_rel, memory_order_relaxed)) {
                if (role == CS_ROLE_GLOBPOOL) INC(b->c.globpool_seen);
                atomic_store_explicit(&b->threads[i].role, role, memory_order_relaxed);
                atomic_store_explicit(&b->threads[i].idx, idx, memory_order_release);
                return;
            }
            if (expected == tid) { i--; continue; }
        }
    }
}

static void thread_role_get(const struct bank *b, unsigned tid, unsigned char *role_out, unsigned char *idx_out) {
    unsigned char role = CS_ROLE_UNKNOWN, idx = 0xFF;
    if (b && tid) {
        if (tid == b->c.boot) {
            role = CS_ROLE_BOOT;
        }
        for (unsigned i = 0; i < CS2_THREAD_SLOTS; i++) {
            unsigned cur = atomic_load_explicit(&b->threads[i].tid, memory_order_acquire);
            if (!cur) break;
            if (cur == tid) {
                unsigned char r = atomic_load_explicit(&b->threads[i].role, memory_order_acquire);
                if (r != CS_ROLE_UNKNOWN) {
                    role = r;
                    idx = atomic_load_explicit(&b->threads[i].idx, memory_order_relaxed);
                }
                break;
            }
        }
    }
    if (role_out) *role_out = role;
    if (idx_out) *idx_out = idx;
}

static unsigned char parse_pool_suffix(const char *p) {
    if (!p || *p < '0' || *p > '9') return 0xFF;
    unsigned v = 0;
    while (*p >= '0' && *p <= '9') {
        v = v * 10u + (unsigned)(*p - '0');
        if (v > 15u) return 0xFF;
        p++;
    }
    return *p == 0 ? (unsigned char)v : 0xFF;
}

static void classify_thread_name(const char *name, unsigned char *role_out, unsigned char *idx_out) {
    *role_out = CS_ROLE_WORKER;
    *idx_out = 0xFF;
    if (!name || !*name) return;
    if (!strncmp(name, "GlobPool/", 9)) {
        *role_out = CS_ROLE_GLOBPOOL;
        *idx_out = parse_pool_suffix(name + 9);
    } else if (!strcmp(name, "MainThrd")) {
        *role_out = CS_ROLE_BOOT;
    } else if (!strcmp(name, "D3D11RenderThread") || !strncmp(name, "dxmt-", 5)) {
        *role_out = CS_ROLE_RENDER;
    } else if (!strncmp(name, "Async Shader Compile/", 21)) {
        *role_out = CS_ROLE_SHADER;
        *idx_out = parse_pool_suffix(name + 21);
    } else if (!strncmp(name, "Async Shader", 12)) {
        *role_out = CS_ROLE_SHADER;
    } else if (!strncmp(name, "AsyncIOService/", 15)) {
        *role_out = CS_ROLE_ASYNC_IO;
        *idx_out = parse_pool_suffix(name + 15);
    } else if (!strncmp(name, "AsyncTextureHookup/", 19)) {
        *role_out = CS_ROLE_ASYNC_IO;
        *idx_out = parse_pool_suffix(name + 19);
    } else if (!strncmp(name, "SaveJob/", 8)) {
        *role_out = CS_ROLE_ASYNC_IO;
        *idx_out = parse_pool_suffix(name + 8);
    }
}

void cs2_arm(uint64_t token) {
    __atomic_store_n(&cs2_armed, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&dispatch_pid, 0, __ATOMIC_RELEASE);
    atomic_store(&current, NULL);
    if (!token) return;
    if (!keys_ready) {
        if (pthread_key_create(&ticket_key,NULL)) return;
        if (pthread_key_create(&tid_key,NULL)) { pthread_key_delete(ticket_key); return; }
        keys_ready = 1;
    }
    for (unsigned i = 0; i < 4; i++) {
        struct bank *b = banks + i;
        if (atomic_load(&b->writers)) continue;
        memset(&b->c, 0, sizeof b->c);
        fault_init_probe(&b->c.fault);
        b->c.fault.role_idx = 0xFF;
        b->c.term_role_idx = 0xFF;
        memset(b->user_av, 0, sizeof b->user_av);
        for (unsigned j = 0; j < CS2_USER_AV_SLOTS; j++) {
            fault_init_probe(&b->user_av[j].f);
            b->user_av[j].f.role_idx = 0xFF;
        }
        memset(b->threads, 0, sizeof b->threads);
        for (unsigned j = 0; j < CS2_THREAD_SLOTS; j++)
            atomic_store_explicit(&b->threads[j].idx, 0xFF, memory_order_relaxed);
        b->vm_ring_total = b->vm_decommits = b->vm_releases = b->vm_mem_resets = 0;
        b->vm_dead_reclaims = b->vm_swap_rels = 0;
        atomic_store(&b->owner, NULL);
        atomic_store(&b->pid, 0);
        atomic_store(&b->ready, 0);
        atomic_store(&b->term_ready, 0);
        atomic_store(&b->exit_ready, 0);
        atomic_store(&b->fault_seq, 0);
        atomic_store(&current, b);
        __atomic_store_n(&cs2_armed, token, __ATOMIC_SEQ_CST);
        return;
    }
}

uint64_t cs2_thread_token(void) {
    uint64_t active = __atomic_load_n(&cs2_armed, __ATOMIC_ACQUIRE);
    return active && keys_ready && active == (uintptr_t)pthread_getspecific(ticket_key) ? active : 0;
}
unsigned cs2_target_pid(void) {
    struct bank *b = atomic_load(&current);
    return b ? atomic_load(&b->pid) : 0;
}
void *cs2_target_owner(void) {
    struct bank *b = atomic_load(&current);
    return b ? atomic_load(&b->owner) : NULL;
}

void cs2_bind(uint64_t token, void *owner, unsigned pid, unsigned tid) {
    if (!owner || !pid || !tid) return;
    struct bank *b = pin(token);
    if (!b) return;
    void *empty = NULL;
    if (atomic_compare_exchange_strong(&b->owner, &empty, owner)) {
        if (!register_thread(token,tid)) { done(b); return; }
        b->c.boot = tid;
        thread_role_set(b, tid, CS_ROLE_BOOT, 0xFF, 1);
        SET(b->c.starts, 1);
        SET(b->c.last_start, tid);
        SET(b->c.start_ns, CS2_CLOCK());
        atomic_store(&b->pid, pid);
        __atomic_store_n(&dispatch_pid, pid, __ATOMIC_RELEASE);
    }
    done(b);
}
void cs2_enter(void *owner, unsigned pid, unsigned tid) {
    uint64_t token = cs2_enabled();
    if (!token || !tid || !pid || !owner) return;
    struct bank *b = pin(token);
    if (!b) return;
    if (keys_ready) pthread_setspecific(ticket_key,NULL);
    if (atomic_load(&b->pid) == pid && atomic_load(&b->owner) == owner &&
        !atomic_load(&b->exit_ready) && register_thread(token,tid)) {
        thread_role_set(b, tid, CS_ROLE_WORKER, 0xFF, 0);
        INC(b->c.starts);
        SET(b->c.last_start, tid);
        SET(b->c.start_ns, CS2_CLOCK());
    }
    done(b);
}
void cs2_leave(void) {
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    unsigned tid = current_tid();
    unsigned char role = CS_ROLE_UNKNOWN, idx = 0xFF;
    thread_role_get(b, tid, &role, &idx);
    if (role == CS_ROLE_GLOBPOOL) INC(b->c.globpool_exits);
    INC(b->c.stops);
    SET(b->c.last_stop, tid);
    SET(b->c.stop_ns, CS2_CLOCK());
    if (keys_ready) pthread_setspecific(ticket_key,NULL);
    done(b);
}
void cs2_note_thread_name(uint64_t token, unsigned tid, const char *name) {
    if (!token || !tid || !name) return;
    struct bank *b = live(token);
    if (!b) return;
    unsigned char role = CS_ROLE_WORKER, idx = 0xFF;
    classify_thread_name(name, &role, &idx);
    thread_role_set(b, tid, role, idx, 1);
    done(b);
}
void cs2_lookup_role(uint64_t token, unsigned tid, unsigned char *role_out, unsigned char *idx_out) {
    if (role_out) *role_out = CS_ROLE_UNKNOWN;
    if (idx_out) *idx_out = 0xFF;
    struct bank *b = pin(token);
    if (!b) return;
    thread_role_get(b, tid, role_out, idx_out);
    done(b);
}
void cs2_note_nocopy_overflow(uint64_t token) {
    struct bank *b = live(token);
    if (!b) return;
    __atomic_store_n(&b->c.nocopy_overflow, 1, __ATOMIC_RELAXED);
    done(b);
}

void cs2_end_child(uint64_t token, void *owner, unsigned status) {
    struct bank *b = pin(token);
    if (!b) return;
    if (owner && owner == atomic_load(&b->owner) && INC(b->c.exit_seen) == 1) {
        uint64_t ens = CS2_CLOCK();
        b->c.exit_ns = ens;
        b->c.exit_code = status;
        /* Fallback: if the child exited with 0xC0000005 without reaching
         * NtTerminateProcess or Wine unhandled, still surface a recent probed
         * render-null candidate so source evidence is not lost. */
        if (status == 0xc0000005u && !atomic_load(&b->ready)) {
            struct cs2_fault best;
            int found = 0;
            for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++) {
                struct cs2_fault tmp;
                if (!seqlock_read_fault(&b->user_av[i].seq, &b->user_av[i].f, &tmp)) continue;
                if (tmp.source == CS_USER_DISPATCH && tmp.diag.valid &&
                    tmp.ns <= ens && ens - tmp.ns <= CS2_AV_WINDOW_NS) {
                    if (!found || tmp.ns > best.ns) { best = tmp; found = 1; }
                }
            }
            if (found && INC(b->c.faults) == 1) {
                seqlock_begin(&b->fault_seq);
                b->c.fault = best;
                seqlock_end(&b->fault_seq);
                atomic_store(&b->ready, 1);
            }
        }
        atomic_store(&b->exit_ready, 1);
    }
    done(b);
}

/* Lookup a thread's latest CS_USER_DISPATCH record via seqlock. */
static int find_user_av(struct bank *b, unsigned tid, struct cs2_fault *out) {
    if (!b || !tid) return 0;
    for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++) {
        struct cs2_fault tmp;
        if (!seqlock_read_fault(&b->user_av[i].seq, &b->user_av[i].f, &tmp)) continue;
        if (tmp.tid == tid && tmp.source == CS_USER_DISPATCH) {
            if (out) *out = tmp;
            return 1;
        }
    }
    return 0;
}

void cs2_terminate(unsigned status) {
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    unsigned tid = current_tid();
    unsigned empty = 0;
    if (atomic_compare_exchange_strong(&b->term_ready, &empty, 1)) {
        uint64_t tns = CS2_CLOCK();
        unsigned char trole = CS_ROLE_UNKNOWN, tidx = 0xFF;
        thread_role_get(b, tid, &trole, &tidx);
        b->c.term_tid = tid;
        b->c.term_code = status;
        b->c.term_ns = tns;
        b->c.term_role = trole;
        b->c.term_role_idx = tidx;
        /* Build 154: CS2's tier0 SEH handler terminates the process with
         * 0xC0000005 without returning to Wine second-chance. Promote THIS
         * thread's recent CS_USER_DISPATCH fault (with full probe data) if no
         * unhandled Wine fault was published. Earlier handled first-chance AVs
         * on other threads stay isolated and cannot hijack c->fault. */
        if (status == 0xc0000005u && !atomic_load(&b->ready)) {
            struct cs2_fault cand;
            if (find_user_av(b, tid, &cand) && cand.ns <= tns &&
                tns - cand.ns <= CS2_AV_WINDOW_NS) {
                if (INC(b->c.faults) == 1) {
                    if (cand.role == CS_ROLE_UNKNOWN || cand.role == CS_ROLE_WORKER) {
                        cand.role = trole;
                        cand.role_idx = tidx;
                    }
                    seqlock_begin(&b->fault_seq);
                    b->c.fault = cand;
                    seqlock_end(&b->fault_seq);
                    atomic_store(&b->ready, 1);
                } else {
                    INC(b->c.dropped);
                }
            }
        }
        atomic_store(&b->term_ready, 2);
    } else INC(b->c.dropped);
    done(b);
}

static void failure(struct cs2_counts *c, unsigned k) {
    INC(c->failed[k]);
    SET(c->last[k], CS2_CLOCK());
}
void cs2_alloc_failed(unsigned status) {
    if (!(status >> 31)) return;
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    unsigned k = status == 0xc0000018 ? CS_CONFLICT : status == 0xc0000017 ? CS_NO_MEMORY :
                 status == 0xc000012d ? CS_COMMIT_LIMIT : status == 0xc000009a ? CS_RESOURCES : CS_OTHER;
    failure(&b->c, k);
    if (k != CS_CONFLICT) SET(b->c.status, status);
    done(b);
}
static void peak(unsigned *p, unsigned v) {
    unsigned old = GET(*p);
    while (old < v && !__atomic_compare_exchange_n(p, &old, v, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}
uint64_t cs2_gpu_commit(void) {
    uint64_t token = cs2_thread_token();
    if (!token) return 0;
    struct bank *b = live(token);
    if (!b) return 0;
    unsigned retired = GET(b->c.completed);
    unsigned n = INC(b->c.committed);
    peak(&b->c.peak, n - retired);
    done(b);
    return token;
}
void cs2_gpu_complete(uint64_t token, unsigned error, unsigned us) {
    struct bank *b = live(token);
    if (!b) return;
    INC(b->c.completed);
    peak(&b->c.gpu_max_us, us);
    if (error) failure(&b->c, CS_GPU_ERROR);
    done(b);
}
void cs2_graphics(unsigned kind, uint64_t budget, uint64_t usage) {
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    if (kind == 4) {
        SET(b->c.budget, (unsigned)(budget >> 20));
        SET(b->c.usage, (unsigned)(usage >> 20));
        SET(b->c.budget_ns, CS2_CLOCK());
        INC(b->c.queries);
    } else if (kind < 4) failure(&b->c, kind);
    done(b);
}

/* Record a destructive/backing VM lifecycle event into the bounded lock-free ring. */
void cs2_vm_note(unsigned kind, unsigned sub, uintptr_t base, size_t size, void *owner_peb, unsigned tid) {
    uint64_t token = cs2_enabled();
    if (!token || !base || !size || kind == CS_VM_NONE || kind == CS_VM_COMMIT) return;
    struct bank *b = live(token);
    if (!b) return;

    void *target_peb = atomic_load(&b->owner);
    unsigned char scope = CS_SCOPE_HOST;
    if (owner_peb) {
        scope = (target_peb && owner_peb == target_peb) ? CS_SCOPE_CS2 : CS_SCOPE_OTHER_PROC;
    } else if (cs2_thread_token() == token) {
        scope = CS_SCOPE_CS2;
        if (!tid) tid = current_tid();
    } else if (tid) {
        scope = CS_SCOPE_OTHER_PROC;
    }

    if (kind == CS_VM_DECOMMIT && scope == CS_SCOPE_CS2) INC(b->vm_decommits);
    else if (kind == CS_VM_RELEASE && scope == CS_SCOPE_CS2) INC(b->vm_releases);
    else if (kind == CS_VM_MEM_RESET && scope == CS_SCOPE_CS2) INC(b->vm_mem_resets);
    else if (kind == CS_VM_DEAD_RECLAIM) INC(b->vm_dead_reclaims);
    else if (kind == CS_VM_SWAP_REL || kind == CS_VM_SWAP_PUNCH) INC(b->vm_swap_rels);

    /* Keep FEX-band [0x7c, 0x80) reclaim-recover storms from evicting guest-heap history. */
    int in_guest_band = (base >= 0x7000000000ULL && base < 0x7c00000000ULL);
    int keep = (kind == CS_VM_DEAD_RECLAIM) ||
               (kind == CS_VM_RECLAIM_ZERO && in_guest_band) ||
               (kind != CS_VM_RECLAIM_ZERO && (scope == CS_SCOPE_CS2 || in_guest_band));
    if (!keep) { done(b); return; }

    unsigned char role = CS_ROLE_HOST, role_idx = 0xFF;
    if (scope == CS_SCOPE_CS2) {
        thread_role_get(b, tid, &role, &role_idx);
        if (role == CS_ROLE_UNKNOWN) role = CS_ROLE_WORKER;
    } else if (scope == CS_SCOPE_OTHER_PROC) {
        role = CS_ROLE_OTHER_PROC;
    }

    INC(b->vm_ring_total);
    unsigned idx = atomic_fetch_add_explicit(&vm_ring_pos, 1u, memory_order_relaxed) & (CS2_VM_RING_SIZE - 1u);
    struct cs2_vm_slot *s = &vm_ring[idx];
    unsigned sv = atomic_load_explicit(&s->seq, memory_order_relaxed);
    if (!(sv & 1u) && atomic_compare_exchange_strong_explicit(&s->seq, &sv, sv + 1u,
            memory_order_acquire, memory_order_relaxed)) {
        s->token = token;
        s->base = base;
        s->size = size;
        s->ns = CS2_CLOCK();
        s->tid = tid;
        s->kind = (unsigned char)kind;
        s->sub = (unsigned char)sub;
        s->scope = scope;
        s->role = role;
        s->role_idx = role_idx;
        atomic_store_explicit(&s->seq, sv + 2u, memory_order_release);
    }
    done(b);
}

/* Locate or allocate a per-thread CS_USER_DISPATCH slot, preserving probed
 * candidates against non-candidate overwrites and never clearing probes on
 * same-(tid,site,access) refinement. */
static struct cs2_user_av_slot *upsert_user_av(struct bank *b, unsigned tid, struct cs2_site candidate,
                                               unsigned access, unsigned char low_addr) {
    unsigned char role = CS_ROLE_UNKNOWN, role_idx = 0xFF;
    thread_role_get(b, tid, &role, &role_idx);

    struct cs2_user_av_slot *chosen = NULL;
    for (unsigned attempt = 0; attempt < CS2_USER_AV_SLOTS; attempt++) {
        unsigned version = 0, best = 0;
        uint64_t oldest = UINT64_MAX;
        chosen = NULL;
        for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++) {
            struct cs2_user_av_slot *slot = &b->user_av[i];
            struct cs2_fault tmp;
            unsigned seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
            if ((seq & 1u) || !seqlock_read_fault(&slot->seq, &slot->f, &tmp)) continue;
            unsigned rank = tmp.tid == tid ? 4 : !tmp.tid ? 3 : !tmp.diag.valid ? 2 : 1;
            if (rank > best || (rank == best && tmp.ns < oldest)) {
                best = rank;
                oldest = tmp.ns;
                chosen = slot;
                version = seq;
                if (rank == 4) break;
            }
        }
        if (!chosen) continue;
        /* Lock only the exact revision we selected, including when evicting.
         * A concurrent claim or probe update requires a fresh scan. */
        if (atomic_compare_exchange_strong_explicit(&chosen->seq, &version, version + 1u,
                memory_order_acquire, memory_order_relaxed)) break;
        chosen = NULL;
    }
    if (!chosen) return NULL;
    uint64_t now = CS2_CLOCK();
    if (chosen->f.tid == tid && chosen->f.source == CS_USER_DISPATCH) {
        if (site_eq(chosen->f.site, candidate) && chosen->f.access == access &&
            now >= chosen->f.ns && now - chosen->f.ns <= CS2_AV_WINDOW_NS) {
            chosen->f.ns = now;
            /* Same fault re-reported (T0 -> Mach -> T1 -> call_user): preserve probe! */
            if (chosen->f.low_addr == 99 && low_addr != 99) chosen->f.low_addr = low_addr;
            if (chosen->f.role == CS_ROLE_UNKNOWN || chosen->f.role == CS_ROLE_WORKER) {
                chosen->f.role = role;
                chosen->f.role_idx = role_idx;
            }
            seqlock_end(&chosen->seq);
            return chosen;
        }
        /* Protect a recent probed candidate on this thread from a secondary
         * non-candidate AV inside tier0's crash/minidump SEH handler. */
        if (chosen->f.diag.valid && is_queue_site(chosen->f.site) &&
            !is_queue_read(candidate, access, low_addr) && now >= chosen->f.ns &&
            now - chosen->f.ns <= CS2_AV_WINDOW_NS) {
            INC(b->c.secondary_av_ignored);
            INC(b->c.user_av_seen);
            seqlock_end(&chosen->seq);
            return NULL;
        }
    }
    /* Fresh fault record for this thread slot. */
    chosen->f.ns = now;
    chosen->f.tid = tid;
    chosen->f.access = access;
    chosen->f.source = CS_USER_DISPATCH;
    chosen->f.site = candidate;
    chosen->f.low_addr = low_addr;
    chosen->f.role = role;
    chosen->f.role_idx = role_idx;
    fault_init_probe(&chosen->f);
    INC(b->c.user_av_seen);
    seqlock_end(&chosen->seq);
    return chosen;
}

static void record_av_common(uint64_t token, unsigned tid, unsigned stage, uintptr_t site,
                             unsigned access, unsigned char low_addr) {
    if (!token || !tid) return;
    struct bank *b = live(token);
    if (!b) return;
    if (!stage) {
        INC(b->c.raised);
        done(b);
        return;
    }
    if (stage == 3) {
        INC(b->c.handled);
        done(b);
        return;
    }
    if (stage == CS_USER_DISPATCH) {
        /* Skip unresolved host JIT PCs; store per-thread in user_av so
         * handled first-chance AVs on other threads cannot hijack c->fault. */
        struct cs2_site candidate = cs2_wine_site(token, site);
        if (!candidate.image) { done(b); return; }
        /* If an unhandled fault is already published for the exact same
         * (tid, site, access), leave it intact without incrementing faults. */
        if (atomic_load(&b->ready)) {
            struct cs2_fault cur;
            if (seqlock_read_fault(&b->fault_seq, &b->c.fault, &cur) &&
                cur.tid == tid && cur.access == access && site_eq(cur.site, candidate)) {
                done(b);
                return;
            }
        }
        (void)upsert_user_av(b, tid, candidate, access, low_addr);
        done(b);
        return;
    }

    /* Unhandled stages: CS_WINE_MESSAGE or CS_SECOND_CHANCE. */
    struct cs2_site candidate = cs2_wine_site(token, site);
    if (atomic_load(&b->ready)) {
        struct cs2_fault cur;
        if (seqlock_read_fault(&b->fault_seq, &b->c.fault, &cur) &&
            cur.tid == tid && cur.access == access) {
            int same = site_eq(cur.site, candidate);
            /* Merge escalation of the SAME fault across USER_DISPATCH ->
             * WINE_MESSAGE -> SECOND_CHANCE without bumping faults. */
            if (same && ((stage == CS_SECOND_CHANCE &&
                          (cur.source == CS_WINE_MESSAGE || cur.source == CS_USER_DISPATCH)) ||
                         (stage == CS_WINE_MESSAGE && cur.source == CS_USER_DISPATCH))) {
                if (cur.source == CS_USER_DISPATCH) {
                    seqlock_begin(&b->fault_seq);
                    b->c.fault.source = stage;
                    if (b->c.fault.low_addr == 99 && low_addr != 99)
                        b->c.fault.low_addr = low_addr;
                    seqlock_end(&b->fault_seq);
                }
                done(b);
                return;
            }
            if (!same && stage == CS_SECOND_CHANCE &&
                (cur.source == CS_WINE_MESSAGE || cur.source == CS_USER_DISPATCH)) {
                INC(b->c.faults);
                INC(b->c.dropped);
                done(b);
                return;
            }
        }
    }

    if (INC(b->c.faults) == 1) {
        unsigned char role = CS_ROLE_UNKNOWN, role_idx = 0xFF;
        thread_role_get(b, tid, &role, &role_idx);
        struct cs2_fault f;
        memset(&f, 0, sizeof f);
        f.ns = CS2_CLOCK();
        f.tid = tid;
        f.access = access;
        f.source = stage;
        f.site = candidate;
        f.low_addr = low_addr;
        f.role = role;
        f.role_idx = role_idx;
        fault_init_probe(&f);
        /* Attach any matching per-thread USER_DISPATCH probe data. */
        struct cs2_fault uav;
        if (find_user_av(b, tid, &uav) && site_eq(uav.site, candidate) && uav.access == access) {
            if (f.low_addr == 99 && uav.low_addr != 99) f.low_addr = uav.low_addr;
            if (uav.diag.valid || uav.node_page != 99) {
                f.node_link = uav.node_link;
                f.link_eq_queue = uav.link_eq_queue;
                f.node_page = uav.node_page;
                f.diag = uav.diag;
            }
        }
        seqlock_begin(&b->fault_seq);
        b->c.fault = f;
        seqlock_end(&b->fault_seq);
        atomic_store(&b->ready, 1);
    } else {
        INC(b->c.dropped);
    }
    done(b);
}

void cs2_av_at(uint64_t token, unsigned tid, unsigned stage, uintptr_t site,
               unsigned access, uintptr_t fault_addr) {
    unsigned char low_addr = fault_addr < 0x10000u ? 1 : 0;
    record_av_common(token, tid, stage, site, access, low_addr);
}

void cs2_av(unsigned stage, uintptr_t site, unsigned access) {
    uint64_t token = cs2_thread_token();
    unsigned tid = current_tid();
    if (!token || !tid) return;
    /* Legacy path has no fault address: low_addr stays unknown (99). */
    record_av_common(token, tid, stage, site, access, 99);
}

void cs2_null_probe_tid(uint64_t token, unsigned tid, unsigned node_link,
                        unsigned link_eq_queue, unsigned node_page) {
    if (!token) return;
    struct bank *b = live(token);
    if (!b) return;
    if (tid) {
        for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++) {
            struct cs2_fault tmp;
            if (!seqlock_read_fault(&b->user_av[i].seq, &b->user_av[i].f, &tmp)) continue;
            if (tmp.tid == tid && tmp.source == CS_USER_DISPATCH &&
                is_queue_read(tmp.site, tmp.access, tmp.low_addr)) {
                seqlock_begin(&b->user_av[i].seq);
                if (b->user_av[i].f.tid == tid && site_eq(b->user_av[i].f.site, tmp.site) && !b->user_av[i].f.access) {
                    b->user_av[i].f.node_link = (unsigned char)node_link;
                    b->user_av[i].f.link_eq_queue = (unsigned char)link_eq_queue;
                    b->user_av[i].f.node_page = (unsigned char)node_page;
                    b->user_av[i].f.diag.valid = 1;
                }
                seqlock_end(&b->user_av[i].seq);
                break;
            }
        }
    }
    if (atomic_load(&b->ready)) {
        seqlock_begin(&b->fault_seq);
        struct cs2_fault *f = &b->c.fault;
        if ((!tid || f->tid == tid) && is_queue_read(f->site, f->access, f->low_addr)) {
            f->node_link = (unsigned char)node_link;
            f->link_eq_queue = (unsigned char)link_eq_queue;
            f->node_page = (unsigned char)node_page;
            f->diag.valid = 1;
        }
        seqlock_end(&b->fault_seq);
    }
    done(b);
}

void cs2_null_probe(uint64_t token, unsigned node_link, unsigned link_eq_queue,
                    unsigned node_page) {
    cs2_null_probe_tid(token, current_tid(), node_link, link_eq_queue, node_page);
}

/* --- Targeted null-link source-finding helpers (no raw addresses retained) --- */

static unsigned char classify_band(uintptr_t addr) {
    if (addr < 0x10000u) return CS_BAND_LOW;
    if (addr < 0x100000000ULL) return CS_BAND_LOW4G;
    if (addr >= 0x7000000000ULL && addr < 0x7c00000000ULL) return CS_BAND_GUEST_HEAP;
    if (addr >= 0x7c00000000ULL && addr < 0x8000000000ULL) return CS_BAND_FEX_HEAP;
    return CS_BAND_OTHER;
}

static unsigned char classify_dist(uintptr_t a, uintptr_t b) {
    if (a < 0x10000u || b < 0x10000u) return CS_DIST_UNKNOWN;
    if ((a & ~(uintptr_t)63) == (b & ~(uintptr_t)63)) return CS_DIST_SAME_LINE;
    if ((a & ~(uintptr_t)4095) == (b & ~(uintptr_t)4095)) return CS_DIST_SAME_4K;
    if ((a & ~(uintptr_t)16383) == (b & ~(uintptr_t)16383)) return CS_DIST_SAME_16K;
    uintptr_t diff = a > b ? (a - b) : (b - a);
    if (diff < 65536u) return CS_DIST_SAME_64K;
    if (diff < (4u << 20)) return CS_DIST_SAME_4M;
    return CS_DIST_FAR;
}

static unsigned char classify_cnt_rel(uint64_t live_cnt, uint64_t expected_cnt, uint16_t *delta_out) {
    if (delta_out) *delta_out = 0;
    if (live_cnt == expected_cnt) return CS_CNT_SAME;
    if (live_cnt == 0 && expected_cnt != 0) return CS_CNT_ZERO;
    if (live_cnt > expected_cnt) {
        uint64_t d = live_cnt - expected_cnt;
        if (delta_out) *delta_out = d > 65535u ? 65535u : (uint16_t)d;
        return CS_CNT_AHEAD;
    }
    uint64_t d = expected_cnt - live_cnt;
    if (delta_out) *delta_out = d > 65535u ? 65535u : (uint16_t)d;
    return CS_CNT_BEHIND;
}

static unsigned char classify_ptr_rel(uint64_t ptr, uint64_t r8, uint64_t r10, uint64_t live_head) {
    if (ptr == 0) return CS_PTR_NULL;
    if (ptr == r10) return CS_PTR_EQ_QUEUE;
    if (ptr == r8) return CS_PTR_EQ_NODE;
    if (live_head && ptr == live_head) return CS_PTR_EQ_LIVE_HEAD;
    return CS_PTR_OTHER;
}

#ifdef __APPLE__
static int darwin_read_mem(uintptr_t addr, void *dst, size_t len) {
    if (addr < 0x10000u || !dst || !len) return 0;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)addr,
                                  (mach_vm_size_t)len, (mach_vm_address_t)dst,
                                  &got) == KERN_SUCCESS && got == (mach_vm_size_t)len;
}

static unsigned darwin_query_page(uintptr_t addr) {
    if (addr < 0x10000u) return 2;
    mach_vm_address_t qa = (mach_vm_address_t)addr;
    mach_vm_size_t qs = 0;
    vm_region_basic_info_data_64_t qinfo;
    mach_msg_type_number_t qcnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t qobj = MACH_PORT_NULL;
    kern_return_t kr = mach_vm_region(mach_task_self(), &qa, &qs,
        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&qinfo, &qcnt, &qobj);
    if (qobj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), qobj);
    if (kr != KERN_SUCCESS || addr < qa || addr >= qa + qs) return 2; /* free */
    if (qinfo.protection == 0) return 1; /* reserved */
    if (qinfo.protection & VM_PROT_READ) return 0; /* committed readable */
    return 3; /* mapped non-readable */
}
#else
static int darwin_read_mem(uintptr_t addr, void *dst, size_t len) {
    (void)addr; (void)dst; (void)len; return 0;
}
static unsigned darwin_query_page(uintptr_t addr) {
    return addr < 0x10000u ? 2 : 3;
}
#endif

#if !defined(WINE_IOS) && !defined(CS2_TEST_HAS_VM_HELPERS)
void cs2_vm_classify_pair(void *owner_peb, uintptr_t node_addr, uintptr_t queue_addr,
                          struct cs2_vm_class_out *out) {
    (void)owner_peb; (void)node_addr; (void)queue_addr;
    if (out) memset(out, 0, sizeof *out);
}
void cs2_reclaim_check_pair(uintptr_t node_addr, uintptr_t queue_addr, struct cs2_reclaim_out *out) {
    (void)node_addr; (void)queue_addr;
    if (out) memset(out, 0, sizeof *out);
}
void cs2_peer_threads_probe(uint64_t token, void *owner_peb, unsigned self_tid,
                            uintptr_t node_addr, uintptr_t queue_addr, struct cs2_null_diag *diag) {
    (void)token; (void)owner_peb; (void)self_tid; (void)node_addr; (void)queue_addr; (void)diag;
}
#endif

/* Count non-zero uint64_t qwords in an aligned chunk using a 512B stack buffer.
 * Returns -1 if any 512B subchunk is unreadable. */
static int count_nonzero_qwords(uintptr_t base, size_t total_bytes, cs2_mem_read_fn rd) {
    uint64_t buf[64]; /* 512 bytes */
    int nz = 0;
    for (size_t off = 0; off < total_bytes; off += sizeof buf) {
        size_t chunk = total_bytes - off < sizeof buf ? total_bytes - off : sizeof buf;
        if (!rd(base + off, buf, chunk)) return -1;
        size_t qn = chunk / sizeof(uint64_t);
        for (size_t i = 0; i < qn; i++)
            if (buf[i] != 0) nz++;
    }
    return nz;
}

/* Keep the original render mask. For tier0 use offsets from the faulting
 * load (0x56a0f in the observed build), not an assumed absolute RVA. */
static void probe_pe_vmeta(uintptr_t base, size_t size, struct cs2_site site,
                           cs2_mem_read_fn rd, struct cs2_null_diag *d) {
    uint8_t dos[64], nt[256];
    if (!base || size < 0x1000u || !rd) { d->vmeta_status = 3; return; }
    if (!rd(base, dos, sizeof dos)) { d->vmeta_status = 3; return; }
    uint16_t mz = (uint16_t)dos[0] | ((uint16_t)dos[1] << 8);
    if (mz != 0x5a4du) { d->vmeta_status = 3; return; }
    uint32_t lfanew;
    memcpy(&lfanew, dos + 0x3c, sizeof lfanew);
    if (lfanew < 64 || (size_t)lfanew + sizeof nt > size || !rd(base + lfanew, nt, sizeof nt)) {
        d->vmeta_status = 3; return;
    }
    uint32_t sig, num_dirs, lc_rva, lc_sz;
    uint16_t magic;
    uint64_t pref_base;
    memcpy(&sig, nt + 0x00, 4);
    memcpy(&magic, nt + 0x18, 2);
    memcpy(&pref_base, nt + 0x30, 8);
    memcpy(&num_dirs, nt + 0x84, 4);
    if (sig != 0x00004550u || magic != 0x020bu || num_dirs <= 10) {
        d->vmeta_status = 1; return;
    }
    memcpy(&lc_rva, nt + 0xd8, 4);
    memcpy(&lc_sz, nt + 0xdc, 4);
    if (!lc_rva || lc_sz < 0x108 || (size_t)lc_rva + 0x108 > size) {
        d->vmeta_status = 1; return;
    }
    uint32_t dir_sz = 0;
    uint64_t vmp = 0;
    if (!rd(base + lc_rva, &dir_sz, 4) || dir_sz < 0x108 ||
        !rd(base + lc_rva + 0x100, &vmp, 8)) {
        d->vmeta_status = 1; return;
    }
    if (!vmp) { d->vmeta_status = 1; return; }
    uint64_t vm_rva = 0;
    if (vmp >= (uint64_t)base && vmp < (uint64_t)base + size) vm_rva = vmp - (uint64_t)base;
    else if (vmp >= pref_base && vmp < pref_base + size) vm_rva = vmp - pref_base;
    else { d->vmeta_status = 3; return; }

    uint32_t hdr[6];
    if (vm_rva + sizeof hdr > size || !rd(base + (uintptr_t)vm_rva, hdr, sizeof hdr)) {
        d->vmeta_status = 3; return;
    }
    uint32_t acc_rva = hdr[2], acc_sz = hdr[3], rng_rva = hdr[4], rng_sz = hdr[5];
    if ((uint64_t)acc_rva + acc_sz > size || (uint64_t)rng_rva + rng_sz > size) {
        d->vmeta_status = 3; return;
    }
    d->vmeta_status = 2;
    d->vmeta_entries = acc_sz / 4u;
    d->vmeta_fn_in_range = 0;
    d->vmeta_loads_mask = 0;

    /* For tier0 check coverage at the exact fault. */
    uint32_t rbuf[64];
    uint32_t nranges = rng_sz / 8u;
    if (nranges > 65536u) nranges = 65536u;
    for (uint32_t done_r = 0; done_r < nranges; ) {
        uint32_t batch = nranges - done_r > 32u ? 32u : (nranges - done_r);
        if (!rd(base + rng_rva + done_r * 8u, rbuf, batch * 8u)) break;
        for (uint32_t i = 0; i < batch; i++) {
            uint32_t rs = rbuf[i * 2], rl = rbuf[i * 2 + 1];
            uint64_t re = (uint64_t)rs + rl;
            if (rs <= site.offset && re > (site.image == CS_TIER ? site.offset : 0x4a6e4u)) {
                d->vmeta_fn_in_range = 1;
                break;
            }
        }
        if (d->vmeta_fn_in_range) break;
        done_r += batch;
    }

    /* Check the access table for the queue loads. */
    uint32_t abuf[64];
    uint32_t nacc = acc_sz / 4u;
    if (nacc > 65536u) nacc = 65536u;
    for (uint32_t done_a = 0; done_a < nacc; ) {
        uint32_t batch = nacc - done_a > 64u ? 64u : (nacc - done_a);
        if (!rd(base + acc_rva + done_a * 4u, abuf, batch * 4u)) break;
        for (uint32_t i = 0; i < batch; i++) {
            uint32_t rva = abuf[i];
            if (site.image == CS_TIER) {
                if (rva > site.offset) continue;
                switch (site.offset - rva) {
                    case 0x60: d->vmeta_loads_mask |= 1u << 3; break; /* pNext */
                    case 0x5c: d->vmeta_loads_mask |= 1u << 4; break; /* head sequence */
                    case 0:    d->vmeta_loads_mask |= 1u << 6; break; /* elem */
                }
            } else if (rva >= 0x4a690u && rva < 0x4a7a2u) {
                d->vmeta_loads_mask |= (1u << 7);
                if (rva == 0x4a6c5u) d->vmeta_loads_mask |= (1u << 0);
                else if (rva == 0x4a6d2u) d->vmeta_loads_mask |= (1u << 1);
                else if (rva == 0x4a6d7u) d->vmeta_loads_mask |= (1u << 2);
                else if (rva == 0x4a6e4u) d->vmeta_loads_mask |= (1u << 3);
                else if (rva == 0x4a6e8u) d->vmeta_loads_mask |= (1u << 4);
                else if (rva == 0x4a6f9u) d->vmeta_loads_mask |= (1u << 5);
                else if (rva == 0x4a74eu) d->vmeta_loads_mask |= (1u << 6);
            }
        }
        done_a += batch;
    }
}

/* Match bounded VM lifecycle ring against the node and queue without keeping addresses. */
static void match_vm_ring(struct bank *b, uint64_t token, uintptr_t r8, uintptr_t r10,
                          unsigned fault_tid, uint64_t fault_ns, struct cs2_null_diag *d) {
    d->vm_ring_total = GET(b->vm_ring_total);
    d->vm_decommits = GET(b->vm_decommits);
    d->vm_releases = GET(b->vm_releases);
    d->vm_mem_resets = GET(b->vm_mem_resets);
    d->vm_dead_reclaims = GET(b->vm_dead_reclaims);
    d->vm_swap_rels = GET(b->vm_swap_rels);

    unsigned end = atomic_load_explicit(&vm_ring_pos, memory_order_acquire);
    unsigned limit = d->vm_ring_total < CS2_VM_RING_SIZE ? d->vm_ring_total : CS2_VM_RING_SIZE;
    uintptr_t n_lo = r8, n_hi = r8 + 8u;
    uintptr_t n16_lo = r8 & ~(uintptr_t)16383u, n16_hi = n16_lo + 16384u;
    uintptr_t q_lo = r10, q_hi = r10 + 0x24u;
    uintptr_t q16_lo = r10 & ~(uintptr_t)16383u, q16_hi = q16_lo + 16384u;
    unsigned node_saved = 0, queue_saved = 0;

    for (unsigned step = 0; step < limit; step++) {
        unsigned idx = (end - 1u - step) & (CS2_VM_RING_SIZE - 1u);
        struct cs2_vm_slot *sp = &vm_ring[idx];
        struct cs2_vm_slot s;
        unsigned s1 = atomic_load_explicit(&sp->seq, memory_order_acquire);
        if (s1 & 1u) continue;
        s = *sp;
        atomic_thread_fence(memory_order_acquire);
        unsigned s2 = atomic_load_explicit(&sp->seq, memory_order_acquire);
        if (s1 != s2 || s.token != token || !s.size) continue;

        uintptr_t slo = s.base;
        uintptr_t shi = (s.size > ~(uintptr_t)0 - slo) ? ~(uintptr_t)0 : slo + s.size;
        int hit_n = (r8 >= 0x10000u) && (slo < n_hi && shi > n_lo);
        int hit_n16 = (r8 >= 0x10000u) && (slo < n16_hi && shi > n16_lo);
        int hit_q = (r10 >= 0x10000u) && (slo < q_hi && shi > q_lo);
        int hit_q16 = (r10 >= 0x10000u) && (slo < q16_hi && shi > q16_lo);

        if (hit_n || hit_n16) {
            d->vm_node_hits++;
            if (node_saved < 3 && d->vm_match_n < CS2_VM_MATCH_MAX) {
                struct cs2_vm_match *m = &d->vm_matches[d->vm_match_n++];
                m->tid = s.tid;
                m->age_ms = fault_ns >= s.ns ? (unsigned)((fault_ns - s.ns) / 1000000ull) : 0;
                m->size_kb = (unsigned)((s.size + 1023u) >> 10);
                m->target = 1;
                m->kind = s.kind;
                m->sub = s.sub;
                m->scope = s.scope;
                m->actor_role = s.role;
                m->actor_idx = s.role_idx;
                m->same_tid = (s.tid && s.tid == fault_tid) ? 1 : 0;
                m->exact_16k = hit_n ? 2 : 1; /* 2=exact node bytes, 1=same 16KB page */
                node_saved++;
            }
        }
        if (hit_q || hit_q16) {
            d->vm_queue_hits++;
            if (queue_saved < 1 && d->vm_match_n < CS2_VM_MATCH_MAX) {
                struct cs2_vm_match *m = &d->vm_matches[d->vm_match_n++];
                m->tid = s.tid;
                m->age_ms = fault_ns >= s.ns ? (unsigned)((fault_ns - s.ns) / 1000000ull) : 0;
                m->size_kb = (unsigned)((s.size + 1023u) >> 10);
                m->target = 2;
                m->kind = s.kind;
                m->sub = s.sub;
                m->scope = s.scope;
                m->actor_role = s.role;
                m->actor_idx = s.role_idx;
                m->same_tid = (s.tid && s.tid == fault_tid) ? 1 : 0;
                m->exact_16k = hit_q ? 2 : 1;
                queue_saved++;
            }
        }
    }
}

/* Signal-safe T0 immediate probe called directly from segv_handler (~1us after fault).
 * Uses only mach_vm_read_overwrite and lock-free atomics (no malloc/locks/task_threads). */
void cs2_probe_t0_segv(uint64_t token, unsigned tid, uintptr_t site, uintptr_t fault_addr,
                       uintptr_t r8, uintptr_t r10, uint64_t rdx, uintptr_t r9) {
    if (!token || !tid || fault_addr >= 0x10000u) return;
    struct bank *b = live(token);
    if (!b) return;
    struct cs2_site s = cs2_wine_site(token, site);
    if (!is_queue_fault(s, fault_addr, r8, r10, r9)) { done(b); return; }

    struct cs2_user_av_slot *slot = upsert_user_av(b, tid, s, 0, 1);
    if (!slot) { done(b); return; }

    uintptr_t node = s.image == CS_TIER ? r9 : r8;
    uintptr_t queue = s.image == CS_TIER ? r8 : r10;
    unsigned char t0_link = 99, t0_eq_q = 99, t0_head_eq = 99, t0_cnt_rel = CS_CNT_UNKNOWN;
    uint16_t t0_cnt_delta = 0;
    int32_t t0_qcnt = INT32_MIN;
    uint64_t link = 0;
    if (node >= 0x10000u && darwin_read_mem(node, &link, sizeof link)) {
        t0_link = link ? 1 : 0;
        t0_eq_q = (link == queue) ? 1 : 0;
    }
    struct { uint64_t head_ptr, head_cnt, tail_ptr, tail_cnt; int32_t count; } q;
    if (queue >= 0x10000u && darwin_read_mem(queue, &q, 36)) {
        t0_head_eq = (q.head_ptr == node) ? 1 : 0;
        t0_cnt_rel = classify_cnt_rel(q.head_cnt, rdx, &t0_cnt_delta);
        t0_qcnt = q.count;
    }

    seqlock_begin(&slot->seq);
    if (slot->f.tid == tid && site_eq(slot->f.site, s) && !slot->f.access) {
        slot->f.diag.valid = 1;
        slot->f.diag.t0_valid = 1;
        slot->f.diag.probe_src |= 1u;
        slot->f.diag.t0_node_link = t0_link;
        slot->f.diag.t0_link_eq_queue = t0_eq_q;
        slot->f.diag.t0_head_eq_node = t0_head_eq;
        slot->f.diag.t0_head_cnt_rel = t0_cnt_rel;
        slot->f.diag.t0_head_cnt_delta = t0_cnt_delta;
        slot->f.diag.t0_queue_count = t0_qcnt;
        /* Populate fallback top-level fields if T1 hasn't run yet. */
        if (!slot->f.diag.t1_valid && t0_link != 99) {
            slot->f.node_link = t0_link;
            slot->f.link_eq_queue = t0_eq_q;
            if (slot->f.node_page == 99) slot->f.node_page = 0;
        }
    }
    seqlock_end(&slot->seq);
    done(b);
}

/* Full bounded T1 probe (testable with custom reader/page-query callbacks). */
void cs2_probe_t1_with_io(uint64_t token, unsigned tid, uintptr_t site, uintptr_t fault_addr,
                          uint64_t r8, uint64_t r10, uint64_t rdx, uint64_t rbx,
                          uint64_t rsp, uint64_t rax, uint64_t rcx, uint64_t r9,
                          int have_ext_regs, cs2_mem_read_fn rd, cs2_page_query_fn pq) {
    if (!token || !tid || fault_addr >= 0x10000u || !rd || !pq) return;
    struct bank *b = live(token);
    if (!b) return;
    struct cs2_site s = cs2_wine_site(token, site);
    if (!is_queue_fault(s, fault_addr, r8, r10, r9)) { done(b); return; }

    struct cs2_user_av_slot *slot = upsert_user_av(b, tid, s, 0, 1);
    if (!slot) { done(b); return; }

    /* Start fresh for T1 fields while preserving any earlier T0 snapshot. */
    struct cs2_fault snap;
    struct cs2_null_diag d;
    uint64_t fault_ns = CS2_CLOCK();
    diag_init(&d);
    if (seqlock_read_fault(&slot->seq, &slot->f, &snap)) {
        if (snap.ns) fault_ns = snap.ns;
        if (snap.diag.t0_valid) {
            d.t0_valid = 1;
            d.probe_src |= (unsigned char)(snap.diag.probe_src & 1u);
            d.t0_node_link = snap.diag.t0_node_link;
            d.t0_link_eq_queue = snap.diag.t0_link_eq_queue;
            d.t0_head_eq_node = snap.diag.t0_head_eq_node;
            d.t0_head_cnt_rel = snap.diag.t0_head_cnt_rel;
            d.t0_head_cnt_delta = snap.diag.t0_head_cnt_delta;
            d.t0_queue_count = snap.diag.t0_queue_count;
        }
    }

    uintptr_t node = s.image == CS_TIER ? r9 : r8;
    uintptr_t queue = s.image == CS_TIER ? r8 : r10;
    d.valid = 1;
    d.t1_valid = 1;
    d.probe_src |= 2u;
    d.node_band = classify_band(node);
    d.queue_band = classify_band(queue);
    d.node_align = node >= 0x10000u ? (unsigned char)(node & 0xfu) : 99;
    d.node_rel_queue = classify_dist(node, queue);

    /* 1. Node page + link + zeroing granularity probe around node */
    unsigned node_page = pq(node);
    unsigned node_link = 99, link_eq_q = 99;
    uint64_t link_val = 0, item_val = 0;
    if (node_page == 0 && node >= 0x10000u) {
        if (rd(node, &link_val, sizeof link_val)) {
            node_link = link_val ? 1 : 0;
            link_eq_q = (link_val == queue) ? 1 : 0;
            if (rd(node + 8u, &item_val, sizeof item_val))
                d.node_item = item_val ? 1 : 0;
            int line_nz = count_nonzero_qwords(node & ~(uintptr_t)63u, 64u, rd);
            int p4k_nz = count_nonzero_qwords(node & ~(uintptr_t)4095u, 4096u, rd);
            if (line_nz >= 0) d.node_line_nz = (unsigned char)line_nz;
            if (p4k_nz >= 0) d.node_page4k_nz = (uint16_t)p4k_nz;
            if (link_val != 0) {
                d.node_zero_scope = CS_ZERO_LINK_NZ;
            } else if (line_nz > 0) {
                d.node_zero_scope = CS_ZERO_FIELD_ONLY;
            } else if (p4k_nz > 0) {
                d.node_zero_scope = CS_ZERO_LINE_64B;
            } else if (p4k_nz == 0) {
                uintptr_t p16k = node & ~(uintptr_t)16383u;
                uintptr_t p4k = node & ~(uintptr_t)4095u;
                int all16 = 1;
                for (unsigned sub = 0; sub < 4; sub++) {
                    uintptr_t sp = p16k + (uintptr_t)sub * 4096u;
                    if (sp == p4k) continue;
                    int snz = count_nonzero_qwords(sp, 4096u, rd);
                    if (snz != 0) { all16 = 0; break; }
                }
                d.node_zero_scope = all16 ? CS_ZERO_PAGE_16K : CS_ZERO_PAGE_4K;
            } else {
                d.node_zero_scope = CS_ZERO_UNKNOWN;
            }
        } else {
            d.node_zero_scope = CS_ZERO_UNREADABLE;
        }
    } else {
        d.node_zero_scope = CS_ZERO_UNREADABLE;
    }

    /* 2. Queue state and bounded 8-hop walk for ABA / other NULLs */
    d.queue_page = (unsigned char)pq(queue);
    uint64_t live_head = 0, live_tail = 0;
    struct { uint64_t head_ptr, head_cnt, tail_ptr, tail_cnt; int32_t count; } q;
    if (d.queue_page == 0 && queue >= 0x10000u && rd(queue, &q, 36)) {
        live_head = q.head_ptr;
        live_tail = q.tail_ptr;
        d.head_eq_node = (q.head_ptr == node) ? 1 : 0;
        d.tail_eq_node = (q.tail_ptr == node) ? 1 : 0;
        d.head_eq_tail = (q.head_ptr == q.tail_ptr) ? 1 : 0;
        d.queue_count = q.count;
        if (have_ext_regs)
            d.head_cnt_rel = classify_cnt_rel(q.head_cnt, rdx, &d.head_cnt_delta);
        d.tail_cnt_rel = classify_cnt_rel(q.tail_cnt, q.head_cnt, NULL);
        if (node_link != 99)
            d.link_eq_live_head = (link_val == live_head) ? 1 : 0;

        /* Inspect [live_head+0] and [live_tail+0] */
        uint64_t hl = 0, tl = 0;
        if (live_head >= 0x10000u && rd((uintptr_t)live_head, &hl, 8))
            d.live_head_link = classify_ptr_rel(hl, node, queue, live_head);
        else
            d.live_head_link = live_head ? CS_PTR_UNREADABLE : CS_PTR_NULL;

        if (live_tail >= 0x10000u && rd((uintptr_t)live_tail, &tl, 8))
            d.live_tail_link = classify_ptr_rel(tl, node, queue, live_head);
        else
            d.live_tail_link = live_tail ? CS_PTR_UNREADABLE : CS_PTR_NULL;

        /* Bounded 8-hop walk from live_head to detect ABA re-enqueue or widespread NULLs */
        uint64_t cur = live_head;
        for (unsigned hop = 0; hop < 8; hop++) {
            uint64_t nxt = 0;
            if (cur < 0x10000u || !rd((uintptr_t)cur, &nxt, 8)) break;
            d.walk_hops = (unsigned char)(hop + 1u);
            if (nxt == queue) { d.walk_reached_q = 1; break; }
            if (nxt == 0) {
                if (cur != node) d.walk_found_null = 1;
                break;
            }
            if (nxt == node) { d.walk_found_node = 1; }
            if (nxt == cur) break;
            cur = nxt;
        }
    }

    /* Only the render build has a known RSP frame. In tier0 R8 is &head,
     * R9 is head.pNode, R10 is &tail and RAX is tail.pNode. */
    if (have_ext_regs && s.image == CS_TIER) {
        d.reg_consistent = rbx == 0 && rcx == rdx + 1u && r10 == queue + 16u && rax != node;
    } else if (have_ext_regs) {
        d.reg_consistent = (rbx == 0 && rax == node && rcx == rdx + 1u && r9 == queue) ? 1 : 0;
        if (rsp >= 0x10000u) {
            uint64_t saved_r8 = 0, saved_rdx = 0, saved_q = 0, ret_addr = 0;
            if (rd((uintptr_t)(rsp + 0x20u), &saved_r8, 8) &&
                rd((uintptr_t)(rsp + 0x28u), &saved_rdx, 8) &&
                rd((uintptr_t)(rsp + 0x60u), &saved_q, 8)) {
                d.frame_intact = (saved_r8 == node && saved_rdx == rdx && saved_q == queue) ? 1 : 0;
            }
            if (rd((uintptr_t)(rsp + 0x48u), &ret_addr, 8) && ret_addr >= 0x10000u) {
                d.caller = cs2_wine_site(token, (uintptr_t)ret_addr);
            }
        }
    }

    /* 4. Wine VM backing, vprot, dead-reclaim, reclaim-recover */
    struct cs2_vm_class_out vmc;
    memset(&vmc, 0, sizeof vmc);
    cs2_vm_classify_pair(atomic_load(&b->owner), node, queue, &vmc);
    d.node_backing = vmc.node_backing;
    d.queue_backing = vmc.queue_backing;
    d.node_vprot = vmc.node_vprot;
    d.queue_vprot = vmc.queue_vprot;
    d.node_view_flags = vmc.node_view_flags;

    struct cs2_reclaim_out rec;
    memset(&rec, 0, sizeof rec);
    cs2_reclaim_check_pair(node, queue, &rec);
    d.reclaim_hit = rec.hit_mask;
    d.reclaim_total = rec.total;
    d.reclaim_guest_n = rec.guest_n;
    d.reclaim_fex_n = rec.fex_n;

    /* 5. PE Volatile Metadata of this faulting image. */
    uintptr_t img_base = 0;
    size_t img_size = 0;
    if (cs2_wine_image_range(token, s.image, &img_base, &img_size))
        probe_pe_vmeta(img_base, img_size, s, rd, &d);

    /* 6. Bounded VM lifecycle ring match */
    match_vm_ring(b, token, node, queue, tid, fault_ns, &d);

    /* 7. Sibling CS2 thread snapshot at crash (Darwin task_threads) */
    cs2_peer_threads_probe(token, atomic_load(&b->owner), tid, node, queue, &d);

    /* Publish probe atomically into this thread's user_av slot (and c.fault if already live). */
    seqlock_begin(&slot->seq);
    if (slot->f.tid == tid && site_eq(slot->f.site, s) && !slot->f.access) {
        slot->f.node_link = (unsigned char)node_link;
        slot->f.link_eq_queue = (unsigned char)link_eq_q;
        slot->f.node_page = (unsigned char)node_page;
        slot->f.diag = d;
    }
    seqlock_end(&slot->seq);

    if (atomic_load(&b->ready)) {
        seqlock_begin(&b->fault_seq);
        if (b->c.fault.tid == tid && site_eq(b->c.fault.site, s) && !b->c.fault.access) {
            b->c.fault.node_link = (unsigned char)node_link;
            b->c.fault.link_eq_queue = (unsigned char)link_eq_q;
            b->c.fault.node_page = (unsigned char)node_page;
            b->c.fault.diag = d;
        }
        seqlock_end(&b->fault_seq);
    }
    done(b);
}

/* Fallback Mach-server probe if a fault bypassed prepare_exception_arm64ec.
 * Never overwrites an existing T1 post-RtCS probe. */
void cs2_probe_mach_fallback(uint64_t token, unsigned tid, uintptr_t site, unsigned access,
                             uintptr_t fault_addr, uintptr_t r8, uintptr_t r10, uint64_t rdx, uintptr_t r9) {
    if (!token || !tid || access != 0 || fault_addr >= 0x10000u) return;
    struct bank *b = live(token);
    if (!b) return;
    struct cs2_site s = cs2_wine_site(token, site);
    if (!is_queue_fault(s, fault_addr, r8, r10, r9)) { done(b); return; }
    struct cs2_fault existing;
    if (find_user_av(b, tid, &existing) && site_eq(existing.site, s) && existing.diag.t1_valid) {
        done(b);
        return;
    }
    done(b);
    cs2_probe_t1_with_io(token, tid, site, fault_addr, r8, r10, rdx, 0, 0, 0, 0, r9, 0,
                         darwin_read_mem, darwin_query_page);
    /* Mark probe_src bit 2 (mach) and clear t1_valid so real post-RtCS prepare can still upgrade it. */
    b = live(token);
    if (!b) return;
    for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++) {
        struct cs2_fault tmp;
        if (!seqlock_read_fault(&b->user_av[i].seq, &b->user_av[i].f, &tmp)) continue;
        if (tmp.tid == tid && site_eq(tmp.site, s) && !tmp.access) {
            seqlock_begin(&b->user_av[i].seq);
            b->user_av[i].f.diag.probe_src = (unsigned char)((b->user_av[i].f.diag.probe_src & ~2u) | 4u);
            b->user_av[i].f.diag.t1_valid = 0;
            seqlock_end(&b->user_av[i].seq);
            break;
        }
    }
    done(b);
}

/* Read one bounded Wine MESSAGE or FEX config line at its producer.
 * Never retain the string, the operand or the absolute exception location. */
struct cursor { const char *s; unsigned n; };
static int take(struct cursor *p, const char *s, unsigned n) {
    if (p->n < n || memcmp(p->s, s, n)) return 0;
    p->s += n; p->n -= n;
    return 1;
}
#define TAKE(p,s) take(p,s,sizeof(s)-1)
static int digits(struct cursor *p, unsigned limit, uintptr_t *out) {
    unsigned i = 0;
    uintptr_t v = 0;
    while (p->n && i < limit) {
        unsigned c = (unsigned char)*p->s;
        if (c >= '0' && c <= '9') c -= '0';
        else if ((c|32) >= 'a' && (c|32) <= 'f') c = (c|32) - 'a' + 10;
        else break;
        if (out) v = (v << 4) | c;
        p->s++; p->n--; i++;
    }
    if (out) *out = v;
    return i != 0;
}
static int flag(struct cursor *p, unsigned *mask, unsigned bit) {
    if (TAKE(p,"true") || TAKE(p,"1")) *mask |= bit;
    else if (!TAKE(p,"false") && !TAKE(p,"0")) return 0;
    return 1;
}
void cs2_debug(const char *s, unsigned len) {
    if (!s || len < 24 || len > 192 || (s[0] != 'I' && s[0] != 'w') || !cs2_thread_token()) return;
    struct cursor p = {s,len};
    uintptr_t tid, site;
    if (TAKE(&p,"I ")) {
        unsigned mask = 16;
        if (!digits(&p,8,&tid) || tid != current_tid() || !TAKE(&p," FEX: TSO config tso=") ||
            !flag(&p,&mask,1) || !TAKE(&p," halfbar=") || !flag(&p,&mask,2) ||
            !TAKE(&p," vector=") || !flag(&p,&mask,4) || !TAKE(&p," memcpyset=") ||
            !flag(&p,&mask,8) || !TAKE(&p," rev=ml513\n") || p.n) return;
        struct bank *b = live(cs2_thread_token());
        if (b) { SET(b->c.tso, mask); done(b); }
        return;
    }
    if (!TAKE(&p,"wine: Unhandled page fault on ")) return;
    unsigned access = TAKE(&p,"read") ? 0 : TAKE(&p,"write") ? 1 : TAKE(&p,"execute") ? 8 : 99;
    uintptr_t fault_addr = 0;
    if (access == 99 || !TAKE(&p," access to ")) return;
    TAKE(&p,"0x");
    if (!digits(&p,16,&fault_addr) || !TAKE(&p," at address ")) return;
    TAKE(&p,"0x");
    if (!digits(&p,16,&site) || !TAKE(&p," (thread ") || !digits(&p,8,&tid) ||
        tid != current_tid() || !TAKE(&p,"), starting debugger...\n") || p.n) return;
    uint64_t token = cs2_thread_token();
    if (!token) return;
    cs2_av_at(token, (unsigned)tid, CS_WINE_MESSAGE, site, access, fault_addr);
}

int cs2_snapshot_counts(uint64_t token, struct cs2_counts *out) {
    struct bank *b = pin(token);
    if (!b) return 0;
    unsigned pid = atomic_load(&b->pid);
    if (!pid) { done(b); return 0; }
    /* Acquire termination before the fault/counter snapshot. */
    unsigned exited = atomic_load(&b->exit_ready);
    const struct cs2_counts *c = &b->c;
    *out = (struct cs2_counts){ .pid = pid, .boot = c->boot };
    fault_init_probe(&out->fault);
    out->fault.role_idx = 0xFF;
    out->term_role_idx = 0xFF;
#define COPY(f) out->f = GET(c->f)
    COPY(starts); COPY(stops); COPY(last_start); COPY(last_stop); COPY(tso);
    COPY(start_ns); COPY(stop_ns); COPY(handled); COPY(raised); COPY(status);
    COPY(queries); COPY(budget); COPY(usage); COPY(budget_ns);
    COPY(completed); COPY(committed); COPY(peak); COPY(gpu_max_us);
    COPY(faults); COPY(dropped); COPY(user_av_seen); COPY(globpool_seen);
    COPY(globpool_exits); COPY(secondary_av_ignored); COPY(nocopy_overflow);
    for (unsigned i = 0; i < CS_FAILURES; i++) { COPY(failed[i]); COPY(last[i]); }
#undef COPY
    if (atomic_load(&b->ready)) {
        struct cs2_fault f;
        if (seqlock_read_fault(&b->fault_seq, &b->c.fault, &f)) out->fault = f;
    }
    if (atomic_load(&b->term_ready) == 2) {
        out->term_tid = c->term_tid; out->term_code = c->term_code; out->term_ns = c->term_ns;
        out->term_role = c->term_role; out->term_role_idx = c->term_role_idx;
    }
    if (exited) {
        out->exit_seen = 1; out->exit_code = c->exit_code; out->exit_ns = c->exit_ns;
    }
    done(b);
    return 1;
}

/* PE prepare_exception_arm64ec (after FEX ResetToConsistentState) reports the
 * reconstructed guest fault through this unix call. Optional registers enable
 * the targeted null-link source probe; raw values are never retained or logged. */
struct ios_cs2_av_note_params {
    unsigned int size;             /* 0: sizeof(struct) */
    unsigned int version;          /* 4: 1 (56B) or 2 (104B) */
    unsigned long long site;       /* 8 */
    unsigned long long fault_addr; /* 16 */
    unsigned long long r8;         /* 24 */
    unsigned long long r10;        /* 32 */
    unsigned int tid;              /* 40 */
    unsigned int access;           /* 44 */
    unsigned int have_regs;        /* 48: bit0=r8/r10, bit1=rdx/rbx/rsp/rax/rcx/r9 */
    unsigned int pid;              /* 52: v2 */
    unsigned long long rdx;        /* 56: v2 */
    unsigned long long rbx;        /* 64: v2 */
    unsigned long long rsp;        /* 72: v2 */
    unsigned long long rax;        /* 80: v2 */
    unsigned long long rcx;        /* 88: v2 */
    unsigned long long r9;         /* 96: v2 */
};
_Static_assert(sizeof(struct ios_cs2_av_note_params) == 104, "ios_cs2_av_note_params ABI size");

/* Signed 32-bit int matches NTSTATUS in loader_ios.c unix call table. */
int unixcall_ios_cs2_av_note(void *args)
{
    struct ios_cs2_av_note_params *p = args;
    uint64_t token;
    unsigned tid;
    if (!p) return (int)0xC000000Du;
    if (!((p->version == 1 && p->size >= 56u) || (p->version == 2 && p->size >= 104u)))
        return (int)0xC000000Du;
    if (!cs2_enabled()) return 0;
    /* Strict target-process isolation: ignore Steam/webhelper/other children. */
    token = cs2_thread_token();
    if (!token) return 0;
    tid = current_tid();
    if (!tid) tid = p->tid;
    if (!tid || (p->tid && tid != p->tid)) return 0;
    if (p->version >= 2 && p->pid && p->pid != cs2_target_pid()) return 0;

    cs2_av_at(token, tid, CS_USER_DISPATCH, (uintptr_t)p->site, p->access,
              (uintptr_t)p->fault_addr);
    if ((p->have_regs & 1u) && p->access == 0 && p->fault_addr < 0x10000u) {
        int have_ext = (p->version >= 2 && (p->have_regs & 2u)) ? 1 : 0;
        /* v1 has no R9. Preserve the T0 snapshot instead of guessing a tier0 node. */
        if (!have_ext && cs2_wine_site(token, (uintptr_t)p->site).image == CS_TIER) return 0;
        cs2_probe_t1_with_io(token, tid, (uintptr_t)p->site, (uintptr_t)p->fault_addr,
                             p->r8, p->r10,
                             have_ext ? p->rdx : 0, have_ext ? p->rbx : 0,
                             have_ext ? p->rsp : 0, have_ext ? p->rax : 0,
                             have_ext ? p->rcx : 0, have_ext ? p->r9 : 0,
                             have_ext, darwin_read_mem, darwin_query_page);
    }
    return 0;
}
