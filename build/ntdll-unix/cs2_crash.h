/* Host-only, diagnostic controls. No guest memory or strings in snapshots. */
#pragma once
#include <stdint.h>
#include <stddef.h>

#define CS2_CRASH_VM_HOOKS 1
#define CS2_AV_WINDOW_NS 15000000000ull

enum cs2_failure {
    CS_BUFFER, CS_TEXTURE, CS_MAP_NULL, CS_MAP_ERROR, CS_GPU_ERROR,
    CS_CONFLICT, CS_NO_MEMORY, CS_COMMIT_LIMIT, CS_RESOURCES, CS_OTHER, CS_FAILURES
};
enum cs2_image_id { CS_UNKNOWN, CS_RENDER, CS_TIER, CS_OTHER_IMAGE };
enum cs2_fault_source { CS_WINE_MESSAGE = 1, CS_SECOND_CHANCE = 2, CS_USER_DISPATCH = 4 };

/* Fixed allowlisted thread roles (never retain arbitrary thread names). */
enum cs2_thread_role {
    CS_ROLE_UNKNOWN = 0,
    CS_ROLE_BOOT = 1,
    CS_ROLE_GLOBPOOL = 2,
    CS_ROLE_RENDER = 3,
    CS_ROLE_SHADER = 4,
    CS_ROLE_ASYNC_IO = 5,
    CS_ROLE_WORKER = 6,
    CS_ROLE_OTHER_PROC = 7,
    CS_ROLE_HOST = 8
};

/* Bounded VM lifecycle event kinds (matched in-memory against node/queue at crash). */
enum cs2_vm_kind {
    CS_VM_NONE = 0,
    CS_VM_COMMIT = 1,
    CS_VM_MEM_RESET = 2,
    CS_VM_DECOMMIT = 3,
    CS_VM_RELEASE = 4,
    CS_VM_VIEW_DEL = 5,
    CS_VM_SWAP_BACK = 6,
    CS_VM_SWAP_REL = 7,
    CS_VM_SWAP_PUNCH = 8,
    CS_VM_DEAD_RECLAIM = 9,
    CS_VM_RECLAIM_ZERO = 10
};

enum cs2_vm_sub {
    CS_VMSUB_NONE = 0,
    CS_VMSUB_ANON = 1,
    CS_VMSUB_DONOR = 2,
    CS_VMSUB_FILE = 3,
    CS_VMSUB_COPYBACK = 4,
    CS_VMSUB_SUBPAGE = 5
};

enum cs2_vm_scope {
    CS_SCOPE_HOST = 0,
    CS_SCOPE_CS2 = 1,
    CS_SCOPE_OTHER_PROC = 2
};

/* Zeroing granularity around node r8 (no raw memory contents retained). */
enum cs2_zero_scope {
    CS_ZERO_LINK_NZ = 0,
    CS_ZERO_FIELD_ONLY = 1,
    CS_ZERO_LINE_64B = 2,
    CS_ZERO_PAGE_4K = 3,
    CS_ZERO_PAGE_16K = 4,
    CS_ZERO_UNREADABLE = 5,
    CS_ZERO_UNKNOWN = 99
};

enum cs2_addr_band {
    CS_BAND_UNKNOWN = 0,
    CS_BAND_LOW = 1,
    CS_BAND_LOW4G = 2,
    CS_BAND_GUEST_HEAP = 3,
    CS_BAND_FEX_HEAP = 4,
    CS_BAND_OTHER = 5
};

enum cs2_backing {
    CS_BACK_UNKNOWN = 0,
    CS_BACK_NO_VIEW = 1,
    CS_BACK_ANON = 2,
    CS_BACK_DONOR = 3,
    CS_BACK_SWAP_FILE = 4,
    CS_BACK_IMAGE = 5,
    CS_BACK_FILE_MAP = 6,
    CS_BACK_LOCK_BUSY = 7
};

enum cs2_vprot_class {
    CS_VPROT_UNKNOWN = 0,
    CS_VPROT_UNCOMMITTED = 1,
    CS_VPROT_COMMIT_RW = 2,
    CS_VPROT_COMMIT_RO = 3,
    CS_VPROT_COMMIT_RX = 4,
    CS_VPROT_GUARD = 5,
    CS_VPROT_NOACCESS = 6
};

enum cs2_ptr_rel {
    CS_PTR_UNKNOWN = 0,
    CS_PTR_NULL = 1,
    CS_PTR_EQ_QUEUE = 2,
    CS_PTR_EQ_NODE = 3,
    CS_PTR_EQ_LIVE_HEAD = 4,
    CS_PTR_OTHER = 5,
    CS_PTR_UNREADABLE = 6
};

enum cs2_cnt_rel {
    CS_CNT_UNKNOWN = 0,
    CS_CNT_SAME = 1,
    CS_CNT_AHEAD = 2,
    CS_CNT_BEHIND = 3,
    CS_CNT_ZERO = 4
};

enum cs2_dist_bucket {
    CS_DIST_UNKNOWN = 0,
    CS_DIST_SAME_LINE = 1,
    CS_DIST_SAME_4K = 2,
    CS_DIST_SAME_16K = 3,
    CS_DIST_SAME_64K = 4,
    CS_DIST_SAME_4M = 5,
    CS_DIST_FAR = 6
};

enum cs2_view_flag_bits {
    CS_VF_DEAD_ADVISED = 1u << 0,
    CS_VF_OWNER_CS2    = 1u << 1,
    CS_VF_OWNER_OTHER  = 1u << 2,
    CS_VF_SAME_VIEW    = 1u << 3,
    CS_VF_JIT_ALIASED  = 1u << 4,
    CS_VF_THR_STK      = 1u << 5
};

enum cs2_peer_flag_bits {
    CS_PF_HOLDS_NODE      = 1u << 0,
    CS_PF_HOLDS_NODE_NEAR = 1u << 1,
    CS_PF_HOLDS_QUEUE     = 1u << 2,
    CS_PF_HOLDS_Q_NEAR    = 1u << 3,
    CS_PF_IN_POP_FN       = 1u << 4,
    CS_PF_IN_RENDER       = 1u << 5,
    CS_PF_IN_TIER0        = 1u << 6
};

struct cs2_site { unsigned image, offset, stamp, size; };

struct cs2_vm_match {
    unsigned tid;
    unsigned age_ms;
    unsigned size_kb;
    unsigned char target;      /* 1=node, 2=queue */
    unsigned char kind;        /* enum cs2_vm_kind */
    unsigned char sub;         /* enum cs2_vm_sub */
    unsigned char scope;       /* enum cs2_vm_scope */
    unsigned char actor_role;  /* enum cs2_thread_role */
    unsigned char actor_idx;   /* pool index 0..15 or 0xFF */
    unsigned char same_tid;    /* 1 if actor tid == faulting tid */
    unsigned char exact_16k;   /* 1 if range overlaps node/queue 16KB page */
};

struct cs2_peer_match {
    unsigned tid;
    unsigned rva;              /* populated only when image is CS_RENDER or CS_TIER */
    unsigned char role;        /* enum cs2_thread_role */
    unsigned char role_idx;    /* 0..15 or 0xFF */
    unsigned char run_state;   /* 1=running, 2=waiting, 3=other */
    unsigned char image;       /* enum cs2_image_id */
    unsigned char flags;       /* enum cs2_peer_flag_bits */
    unsigned char pad[3];
};

#define CS2_VM_MATCH_MAX 4
#define CS2_PEER_MATCH_MAX 4

/* Bounded source-finding probe for render (node R8, queue R10)
 * and tier0 (node R9, queue R8) null-link reads.
 * Classifications, deltas, enums, and allowlisted module+RVA only. */
struct cs2_null_diag {
    unsigned char valid;            /* 1 if any probe populated */
    unsigned char t0_valid;         /* 1 if immediate segv_handler snapshot captured */
    unsigned char t1_valid;         /* 1 if post-RtCS prepare snapshot captured */
    unsigned char probe_src;        /* bit0=segv_t0, bit1=prepare_t1, bit2=mach */

    /* Immediate T0 snapshot (in segv_handler) to compare against T1 */
    unsigned char t0_node_link;     /* 0/1/99 */
    unsigned char t0_link_eq_queue; /* 0/1/99 */
    unsigned char t0_head_eq_node;  /* 0/1/99 */
    unsigned char t0_head_cnt_rel;  /* enum cs2_cnt_rel */
    uint16_t      t0_head_cnt_delta;/* clamped 0..65535 */
    uint16_t      t0_pad;
    int32_t       t0_queue_count;   /* [queue+0x20] at T0 (INT32_MIN unknown) */

    /* Node state */
    unsigned char node_item;        /* [node+8]: 0/1/99 */
    unsigned char node_zero_scope;  /* enum cs2_zero_scope */
    unsigned char node_align;       /* node & 0xF (0..15, 99 unknown) */
    unsigned char node_line_nz;     /* non-zero qwords in 64B line (0..8, 99 unknown) */
    uint16_t      node_page4k_nz;   /* non-zero qwords in 4KB page (0..512, 0xFFFF unknown) */
    unsigned char node_rel_queue;   /* enum cs2_dist_bucket */
    unsigned char link_eq_live_head;/* [node+0] == live queue->head.ptr: 0/1/99 */

    /* Live queue state */
    unsigned char queue_page;       /* 0 committed, 1 reserved, 2 free, 3 unknown, 99 n/a */
    unsigned char head_eq_node;     /* [queue+0] == node: 0/1/99 */
    unsigned char tail_eq_node;     /* [queue+0x10] == node: 0/1/99 */
    unsigned char head_eq_tail;     /* [queue+0] == [queue+0x10]: 0/1/99 */
    unsigned char head_cnt_rel;     /* enum cs2_cnt_rel (live [queue+8] vs fault rdx) */
    unsigned char tail_cnt_rel;     /* enum cs2_cnt_rel (live [queue+0x18] vs live [queue+8]) */
    uint16_t      head_cnt_delta;   /* clamped 0..65535 */
    int32_t       queue_count;      /* [queue+0x20] at T1 (INT32_MIN unknown) */
    unsigned char live_head_link;   /* enum cs2_ptr_rel for [live_head+0] */
    unsigned char live_tail_link;   /* enum cs2_ptr_rel for [live_tail+0] */
    unsigned char walk_hops;        /* 0..8 */
    unsigned char walk_found_node;  /* 1 if node found later in queue (ABA) */
    unsigned char walk_found_null;  /* 1 if another NULL link found in walk */
    unsigned char walk_reached_q;   /* 1 if walk reached queue sentinel */
    unsigned char frame_intact;     /* render only: saved node, head count and queue match */
    unsigned char reg_consistent;   /* register relationships for this module match: 0/1/99 */

    /* Render caller site [rsp+0x48] */
    struct cs2_site caller;

    /* Wine VM backing, vprot, dead-reclaim, reclaim-recover */
    unsigned char node_band;        /* enum cs2_addr_band */
    unsigned char queue_band;       /* enum cs2_addr_band */
    unsigned char node_backing;     /* enum cs2_backing */
    unsigned char queue_backing;    /* enum cs2_backing */
    unsigned char node_vprot;       /* enum cs2_vprot_class */
    unsigned char queue_vprot;      /* enum cs2_vprot_class */
    unsigned char node_view_flags;  /* enum cs2_view_flag_bits */
    unsigned char reclaim_hit;      /* bit0=node 16KB in ios_rr_pages, bit1=queue 16KB */
    unsigned      reclaim_total;
    unsigned      reclaim_guest_n;
    unsigned      reclaim_fex_n;

    /* PE Volatile Metadata from the faulting image */
    unsigned char vmeta_status;     /* 0=unchecked, 1=absent, 2=present, 3=invalid */
    unsigned char vmeta_fn_in_range;/* 0/1/99 */
    uint16_t      vmeta_loads_mask; /* render bits 0..6: 4A6C5,4A6D2,4A6D7,4A6E4,4A6E8,4A6F9,4A74E; bit7: any in fn
                                     * tier0 bits 3,4,6: fault RVA minus 0x60, minus 0x5c, fault RVA */
    unsigned      vmeta_entries;

    /* VM lifecycle ring summary + up to 4 anonymized matches */
    unsigned      vm_ring_total;
    unsigned      vm_node_hits;
    unsigned      vm_queue_hits;
    unsigned      vm_decommits;
    unsigned      vm_releases;
    unsigned      vm_mem_resets;
    unsigned      vm_dead_reclaims;
    unsigned      vm_swap_rels;
    unsigned char vm_match_n;
    unsigned char vm_pad[3];
    struct cs2_vm_match vm_matches[CS2_VM_MATCH_MAX];

    /* Sibling CS2 thread snapshot at crash */
    unsigned char peers_valid;
    unsigned char peers_checked;
    unsigned char peers_running;
    unsigned char peers_in_render;
    unsigned char peers_in_pop_fn;
    unsigned char peers_hold_node;
    unsigned char peers_hold_queue;
    unsigned char peer_match_n;
    struct cs2_peer_match peer_matches[CS2_PEER_MATCH_MAX];
};

/* Probe enums: 99 means not applicable / unknown. node_page: 0 committed,
 * 1 reserved, 2 free, 3 unknown. node_link / link_eq_queue: 0/1/99. */
struct cs2_fault {
    struct cs2_site site;
    unsigned tid, access, source;
    uint64_t ns;
    unsigned char low_addr;
    unsigned char node_link;
    unsigned char link_eq_queue;
    unsigned char node_page;
    unsigned char role;        /* enum cs2_thread_role */
    unsigned char role_idx;    /* 0..15 or 0xFF */
    unsigned char pad[2];
    struct cs2_null_diag diag;
};

struct cs2_counts {
    unsigned pid, boot, starts, stops, last_start, last_stop, tso, handled, raised;
    unsigned failed[CS_FAILURES], status, queries, committed, completed, peak, gpu_max_us;
    unsigned budget, usage, exit_seen, exit_code, term_tid, term_code, faults, dropped;
    unsigned user_av_seen, globpool_seen, globpool_exits, secondary_av_ignored;
    unsigned char term_role, term_role_idx, nocopy_overflow, pad_c;
    uint64_t last[CS_FAILURES], start_ns, stop_ns, exit_ns, term_ns, budget_ns;
    struct cs2_fault fault;
};

struct cs2_vm_class_out {
    unsigned char node_backing;
    unsigned char queue_backing;
    unsigned char node_vprot;
    unsigned char queue_vprot;
    unsigned char node_view_flags;
};

struct cs2_reclaim_out {
    unsigned char hit_mask;
    unsigned total;
    unsigned guest_n;
    unsigned fex_n;
};

typedef int (*cs2_mem_read_fn)(uintptr_t addr, void *dst, size_t len);
typedef unsigned (*cs2_page_query_fn)(uintptr_t addr);

extern uint64_t cs2_armed;
static inline uint64_t cs2_enabled(void) { return __atomic_load_n(&cs2_armed, __ATOMIC_RELAXED); }
void cs2_arm(uint64_t token);
void cs2_bind(uint64_t token, void *owner, unsigned pid, unsigned tid);
void cs2_enter(void *owner, unsigned pid, unsigned tid);
void cs2_leave(void);
void cs2_end_child(uint64_t token, void *owner, unsigned status);
void cs2_terminate(unsigned status);
void cs2_alloc_failed(unsigned status);
void cs2_debug(const char *s, unsigned len);
void cs2_av(unsigned stage, uintptr_t site, unsigned access);
/* Record from any thread (Mach exception server included). fault_addr is
 * only classified as low/other; never retained. */
void cs2_av_at(uint64_t token, unsigned tid, unsigned stage, uintptr_t site,
               unsigned access, uintptr_t fault_addr);
/* Targeted judgments for rendersystemdx11+0x4A74E read of 0x8. Values only. */
void cs2_null_probe(uint64_t token, unsigned node_link, unsigned link_eq_queue,
                    unsigned node_page);
void cs2_null_probe_tid(uint64_t token, unsigned tid, unsigned node_link,
                        unsigned link_eq_queue, unsigned node_page);
void cs2_probe_t0_segv(uint64_t token, unsigned tid, uintptr_t site, uintptr_t fault_addr,
                       uintptr_t r8, uintptr_t r10, uint64_t rdx, uintptr_t r9);
void cs2_probe_mach_fallback(uint64_t token, unsigned tid, uintptr_t site, unsigned access,
                             uintptr_t fault_addr, uintptr_t r8, uintptr_t r10, uint64_t rdx, uintptr_t r9);
void cs2_probe_t1_with_io(uint64_t token, unsigned tid, uintptr_t site, uintptr_t fault_addr,
                          uint64_t r8, uint64_t r10, uint64_t rdx, uint64_t rbx,
                          uint64_t rsp, uint64_t rax, uint64_t rcx, uint64_t r9,
                          int have_ext_regs, cs2_mem_read_fn rd, cs2_page_query_fn pq);
void cs2_note_thread_name(uint64_t token, unsigned tid, const char *name);
void cs2_lookup_role(uint64_t token, unsigned tid, unsigned char *role_out, unsigned char *idx_out);
void cs2_vm_note(unsigned kind, unsigned sub, uintptr_t base, size_t size, void *owner_peb, unsigned tid);
void cs2_note_nocopy_overflow(uint64_t token);
uint64_t cs2_thread_token(void);
unsigned cs2_target_pid(void);
void *cs2_target_owner(void);
int cs2_snapshot_counts(uint64_t token, struct cs2_counts *out);
struct cs2_site cs2_wine_site(uint64_t token, uintptr_t site);
int cs2_wine_image_range(uint64_t token, unsigned image_id, uintptr_t *base_out, size_t *size_out);
void cs2_vm_classify_pair(void *owner_peb, uintptr_t node_addr, uintptr_t queue_addr,
                          struct cs2_vm_class_out *out);
void cs2_reclaim_check_pair(uintptr_t node_addr, uintptr_t queue_addr, struct cs2_reclaim_out *out);
void cs2_peer_threads_probe(uint64_t token, void *owner_peb, unsigned self_tid,
                            uintptr_t node_addr, uintptr_t queue_addr, struct cs2_null_diag *diag);
uint64_t cs2_gpu_commit(void);
void cs2_gpu_complete(uint64_t token, unsigned error, unsigned us);
void cs2_graphics(unsigned kind, uint64_t budget, uint64_t usage);
