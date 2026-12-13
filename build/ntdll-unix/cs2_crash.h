/* Host-only, diagnostic controls. No guest memory or strings in snapshots. */
#pragma once
#include <stdint.h>
#include <stddef.h>

enum cs2_failure {
    CS_BUFFER, CS_TEXTURE, CS_MAP_NULL, CS_MAP_ERROR, CS_GPU_ERROR,
    CS_CONFLICT, CS_NO_MEMORY, CS_COMMIT_LIMIT, CS_RESOURCES, CS_OTHER, CS_FAILURES
};
enum cs2_image_id { CS_UNKNOWN, CS_RENDER, CS_TIER, CS_OTHER_IMAGE };
enum cs2_fault_source { CS_WINE_MESSAGE = 1, CS_SECOND_CHANCE = 2, CS_USER_DISPATCH = 4 };
struct cs2_site { unsigned image, offset, stamp, size; };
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
};
struct cs2_counts {
    unsigned pid, boot, starts, stops, last_start, last_stop, tso, handled, raised;
    unsigned failed[CS_FAILURES], status, queries, committed, completed, peak, gpu_max_us;
    unsigned budget, usage, exit_seen, exit_code, term_tid, term_code, faults, dropped;
    uint64_t last[CS_FAILURES], start_ns, stop_ns, exit_ns, term_ns, budget_ns;
    struct cs2_fault fault;
};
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
uint64_t cs2_thread_token(void);
unsigned cs2_target_pid(void);
int cs2_snapshot_counts(uint64_t token, struct cs2_counts *out);
struct cs2_site cs2_wine_site(uint64_t token, uintptr_t site);
uint64_t cs2_gpu_commit(void);
void cs2_gpu_complete(uint64_t token, unsigned error, unsigned us);
void cs2_graphics(unsigned kind, uint64_t budget, uint64_t usage);
