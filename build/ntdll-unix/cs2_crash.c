/* Producers never wait, allocate, format or log. The main-thread owner
 * retires a bank before reusing it. An interrupted writer can cost a sample,
 * but cannot write into a later launch, even after PID/PEB reuse. */
#include "cs2_crash.h"
#include <string.h>
#include <time.h>
#include <stdatomic.h>
#include <pthread.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2 &&
               ATOMIC_POINTER_LOCK_FREE == 2, "CS2 events require lock-free atomics");

uint64_t cs2_armed;
/* Reserve keys in the safe launch path. Darwin may provision C TLS on
 * first access, including on an unrelated thread writing a Wine error. */
static pthread_key_t ticket_key, tid_key;
static int keys_ready;
static unsigned current_tid(void) { return (unsigned)(uintptr_t)pthread_getspecific(tid_key); }
static int register_thread(uint64_t token, unsigned tid) {
    return !pthread_setspecific(tid_key,(void *)(uintptr_t)tid) &&
           !pthread_setspecific(ticket_key,(void *)(uintptr_t)token);
}
struct bank {
    atomic_uint writers;
    _Atomic(void *) owner;
    atomic_uint pid, ready, term_ready, exit_ready;
    struct cs2_counts c;
};
static struct bank banks[4];
static _Atomic(struct bank *) current;
#define GET(x) __atomic_load_n(&(x), __ATOMIC_RELAXED)
#define SET(x,v) __atomic_store_n(&(x), (v), __ATOMIC_RELAXED)
#define INC(x) __atomic_add_fetch(&(x), 1, __ATOMIC_RELAXED)
#ifndef CS2_CLOCK
#define CS2_CLOCK() clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
#endif

void cs2_arm(uint64_t token) {
    __atomic_store_n(&cs2_armed, 0, __ATOMIC_SEQ_CST);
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
        b->owner = NULL;
        b->pid = b->ready = b->term_ready = b->exit_ready = 0;
        atomic_store(&current, b);
        __atomic_store_n(&cs2_armed, token, __ATOMIC_SEQ_CST);
        return;
    }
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
uint64_t cs2_thread_token(void) {
    uint64_t active = __atomic_load_n(&cs2_armed, __ATOMIC_ACQUIRE);
    return active && active == (uintptr_t)pthread_getspecific(ticket_key) ? active : 0;
}
unsigned cs2_target_pid(void) {
    struct bank *b = atomic_load(&current);
    return b ? atomic_load(&b->pid) : 0;
}
void cs2_bind(uint64_t token, void *owner, unsigned pid, unsigned tid) {
    if (!owner || !pid || !tid) return;
    struct bank *b = pin(token);
    if (!b) return;
    void *empty = NULL;
    if (atomic_compare_exchange_strong(&b->owner, &empty, owner)) {
        if (!register_thread(token,tid)) { done(b); return; }
        b->c.boot = tid;
        SET(b->c.starts, 1);
        SET(b->c.last_start, tid);
        SET(b->c.start_ns, CS2_CLOCK());
        atomic_store(&b->pid, pid);
    }
    done(b);
}
void cs2_enter(void *owner, unsigned pid, unsigned tid) {
    uint64_t token = cs2_enabled();
    if (!token || !tid || !pid || !owner) return;
    struct bank *b = pin(token);
    if (!b) return;
    pthread_setspecific(ticket_key,NULL);
    if (b->pid == pid && b->owner == owner && !b->exit_ready && register_thread(token,tid)) {
        INC(b->c.starts);
        SET(b->c.last_start, tid);
        SET(b->c.start_ns, CS2_CLOCK());
    }
    done(b);
}
void cs2_leave(void) {
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    INC(b->c.stops);
    SET(b->c.last_stop, current_tid());
    SET(b->c.stop_ns, CS2_CLOCK());
    pthread_setspecific(ticket_key,NULL);
    done(b);
}
void cs2_end_child(uint64_t token, void *owner, unsigned status) {
    struct bank *b = pin(token);
    if (!b) return;
    if (owner && owner == b->owner && INC(b->c.exit_seen) == 1) {
        b->c.exit_ns = CS2_CLOCK();
        b->c.exit_code = status;
        atomic_store(&b->exit_ready, 1);
    }
    done(b);
}
void cs2_terminate(unsigned status) {
    struct bank *b = live(cs2_thread_token());
    if (!b) return;
    unsigned empty = 0;
    if (atomic_compare_exchange_strong(&b->term_ready, &empty, 1)) {
        b->c.term_tid = current_tid();
        b->c.term_code = status;
        b->c.term_ns = CS2_CLOCK();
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

/* Only the first complete unhandled AV is published. Multiple candidates
 * invalidate the signature instead of combining two threads' evidence. */
void cs2_av_at(uint64_t token, unsigned tid, unsigned stage, uintptr_t site,
               unsigned access, uintptr_t fault_addr) {
    struct bank *b = live(token);
    if (!b || !tid) return;
    if (!stage) INC(b->c.raised);
    else if (stage == 3) INC(b->c.handled);
    else if (stage == CS_SECOND_CHANCE && b->ready && b->c.fault.tid == tid &&
             b->c.fault.source == CS_WINE_MESSAGE && b->c.fault.access == access) {
        struct cs2_site candidate = cs2_wine_site(token, site);
        if (candidate.image != b->c.fault.site.image || candidate.offset != b->c.fault.site.offset ||
            candidate.stamp != b->c.fault.site.stamp) {
            INC(b->c.faults);
            INC(b->c.dropped);
        }
    } else if (stage == CS_USER_DISPATCH) {
        /* Build 154: segv raises with a host JIT PC, then FEX reconstructs the
         * guest RIP and re-enters prepare_exception_arm64ec. Ignore sites that
         * do not resolve to a registered CS2 image so the host PC cannot publish
         * or bump fault_count; refine an earlier USER_DISPATCH record in place. */
        struct cs2_site candidate = cs2_wine_site(token, site);
        if (!candidate.image) { done(b); return; }
        if (b->ready && b->c.fault.tid == tid && b->c.fault.source == CS_USER_DISPATCH) {
            b->c.fault.access = access;
            b->c.fault.site = candidate;
            b->c.fault.low_addr = fault_addr < 0x10000u ? 1 : 0;
            b->c.fault.node_link = 99;
            b->c.fault.link_eq_queue = 99;
            b->c.fault.node_page = 99;
            done(b);
            return;
        }
        if (INC(b->c.faults) == 1) {
            b->c.fault.ns = CS2_CLOCK();
            b->c.fault.tid = tid;
            b->c.fault.access = access;
            b->c.fault.source = stage;
            b->c.fault.site = candidate;
            b->c.fault.low_addr = fault_addr < 0x10000u ? 1 : 0;
            b->c.fault.node_link = 99;
            b->c.fault.link_eq_queue = 99;
            b->c.fault.node_page = 99;
            atomic_store(&b->ready, 1);
        } else INC(b->c.dropped);
    } else if (INC(b->c.faults) == 1) {
        b->c.fault.ns = CS2_CLOCK();
        b->c.fault.tid = tid;
        b->c.fault.access = access;
        b->c.fault.source = stage;
        b->c.fault.site = cs2_wine_site(token, site);
        b->c.fault.low_addr = fault_addr < 0x10000u ? 1 : 0;
        b->c.fault.node_link = 99;
        b->c.fault.link_eq_queue = 99;
        b->c.fault.node_page = 99;
        atomic_store(&b->ready, 1);
    } else INC(b->c.dropped);
    done(b);
}

void cs2_av(unsigned stage, uintptr_t site, unsigned access) {
    uint64_t token = cs2_thread_token();
    unsigned tid = current_tid();
    if (!token || !tid) return;
    /* Legacy path has no fault address: low_addr stays unknown (99). */
    struct bank *b = live(token);
    if (!b) return;
    if (!stage) INC(b->c.raised);
    else if (stage == 3) INC(b->c.handled);
    else if (stage == CS_SECOND_CHANCE && b->ready && b->c.fault.tid == tid &&
             b->c.fault.source == CS_WINE_MESSAGE && b->c.fault.access == access) {
        struct cs2_site candidate = cs2_wine_site(token, site);
        if (candidate.image != b->c.fault.site.image || candidate.offset != b->c.fault.site.offset ||
            candidate.stamp != b->c.fault.site.stamp) {
            INC(b->c.faults);
            INC(b->c.dropped);
        }
    } else if (INC(b->c.faults) == 1) {
        b->c.fault.ns = CS2_CLOCK();
        b->c.fault.tid = tid;
        b->c.fault.access = access;
        b->c.fault.source = stage;
        b->c.fault.site = cs2_wine_site(token, site);
        b->c.fault.low_addr = 99;
        b->c.fault.node_link = 99;
        b->c.fault.link_eq_queue = 99;
        b->c.fault.node_page = 99;
        atomic_store(&b->ready, 1);
    } else INC(b->c.dropped);
    done(b);
}

void cs2_null_probe(uint64_t token, unsigned node_link, unsigned link_eq_queue,
                    unsigned node_page) {
    struct bank *b = live(token);
    if (!b || !b->ready) { if (b) done(b); return; }
    struct cs2_fault *f = &b->c.fault;
    if (f->site.image == CS_RENDER && f->site.offset == 0x4a74e && f->access == 0 &&
        f->low_addr == 1) {
        f->node_link = (unsigned char)node_link;
        f->link_eq_queue = (unsigned char)link_eq_queue;
        f->node_page = (unsigned char)node_page;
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
    if (!b->pid) { done(b); return 0; }
    /* Acquire termination before the fault/counter snapshot. */
    unsigned exited = atomic_load(&b->exit_ready);
    const struct cs2_counts *c = &b->c;
    *out = (struct cs2_counts){ .pid = b->pid, .boot = c->boot };
#define COPY(f) out->f = GET(c->f)
    COPY(starts); COPY(stops); COPY(last_start); COPY(last_stop); COPY(tso);
    COPY(start_ns); COPY(stop_ns); COPY(handled); COPY(raised); COPY(status);
    COPY(queries); COPY(budget); COPY(usage); COPY(budget_ns);
    COPY(completed); COPY(committed); COPY(peak); COPY(gpu_max_us);
    COPY(faults); COPY(dropped);
    for (unsigned i = 0; i < CS_FAILURES; i++) { COPY(failed[i]); COPY(last[i]); }
#undef COPY
    if (b->ready) out->fault = c->fault;
    if (b->term_ready == 2) {
        out->term_tid = c->term_tid; out->term_code = c->term_code; out->term_ns = c->term_ns;
    }
    if (exited) {
        out->exit_seen = 1; out->exit_code = c->exit_code; out->exit_ns = c->exit_ns;
    }
    done(b);
    return 1;
}

/* PE prepare_exception_arm64ec (after FEX ResetToConsistentState) reports the
 * reconstructed guest fault through this unix call. Optional r8/r10 enable the
 * targeted null-probe; values are never logged. */
#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/mach_vm.h>
#endif

struct ios_cs2_av_note_params {
    unsigned int size;
    unsigned int version;
    unsigned long long site;
    unsigned long long fault_addr;
    unsigned long long r8;
    unsigned long long r10;
    unsigned int tid;
    unsigned int access;
    unsigned int have_regs;
};

/* Return type matches NTSTATUS in the unix call table (same ABI). */
unsigned int unixcall_ios_cs2_av_note(void *args)
{
    struct ios_cs2_av_note_params *p = args;
    uint64_t token;
    if (!p || p->size < sizeof(*p) || p->version != 1) return 0xC000000Du;
    token = cs2_enabled();
    if (!token || !p->tid) return 0;
    cs2_av_at(token, p->tid, CS_USER_DISPATCH, (uintptr_t)p->site, p->access,
              (uintptr_t)p->fault_addr);
    if (p->have_regs && p->access == 0 && p->fault_addr == 8) {
        struct cs2_site probe_site = cs2_wine_site(token, (uintptr_t)p->site);
        unsigned node_link = 99, link_eq = 99, node_page = 3;
        if (probe_site.image != CS_RENDER || probe_site.offset != 0x4a74e)
            return 0;
#ifdef __APPLE__
        uint64_t r8 = p->r8, r10 = p->r10;
        if (r8 >= 0x10000) {
            mach_vm_address_t qa = (mach_vm_address_t)r8;
            mach_vm_size_t qs = 0;
            vm_region_basic_info_data_64_t qinfo;
            mach_msg_type_number_t qcnt = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t qobj = MACH_PORT_NULL;
            kern_return_t kr = mach_vm_region(mach_task_self(), &qa, &qs,
                VM_REGION_BASIC_INFO_64, (vm_region_info_t)&qinfo, &qcnt, &qobj);
            if (kr != KERN_SUCCESS || r8 < qa || r8 >= qa + qs)
                node_page = 2;
            else if (qinfo.protection == 0)
                node_page = 1;
            else if (qinfo.protection & VM_PROT_READ) {
                uint64_t link = 0;
                mach_vm_size_t lg = 0;
                node_page = 0;
                if (mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)r8,
                        sizeof(link), (mach_vm_address_t)&link, &lg) == KERN_SUCCESS &&
                    lg == sizeof(link)) {
                    node_link = link ? 1 : 0;
                    link_eq = (link == r10) ? 1 : 0;
                }
            }
        } else node_page = 2;
#endif
        cs2_null_probe(token, node_link, link_eq, node_page);
    }
    return 0;
}
