/*
 * Madeira unified memory notification & adaptive memory management core.
 *
 * Pure C11 header shared by libntdll_unix.a, libwineserver.a, libdxmt_combined.a,
 * Madeira.app (DonorPool.m / WineProcessBridge.m / Winios), and host tests.
 */
#ifndef MADEIRA_MEM_POLICY_H
#define MADEIRA_MEM_POLICY_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Standard Windows memory resource notification states (mutually exclusive). */
enum madeira_mem_state {
    MADEIRA_MEM_STATE_NEUTRAL = 0, /* LowMemoryCondition=0, HighMemoryCondition=0 */
    MADEIRA_MEM_STATE_LOW     = 1, /* LowMemoryCondition=1, HighMemoryCondition=0 */
    MADEIRA_MEM_STATE_HIGH    = 2  /* LowMemoryCondition=0, HighMemoryCondition=1 */
};

/* Pressure / headroom source bitmask for rate-limited redacted diagnostics. */
enum madeira_mem_source_bits {
    MADEIRA_MEM_SRC_NONE              = 0u,
    MADEIRA_MEM_SRC_DISPATCH_NORMAL   = 1u << 0,
    MADEIRA_MEM_SRC_DISPATCH_WARN     = 1u << 1,
    MADEIRA_MEM_SRC_DISPATCH_CRITICAL = 1u << 2,
    MADEIRA_MEM_SRC_UI_WARNING        = 1u << 3,
    MADEIRA_MEM_SRC_AVAIL_LOW         = 1u << 4,
    MADEIRA_MEM_SRC_AVAIL_HIGH        = 1u << 5,
    MADEIRA_MEM_SRC_RECOVERY_DECAY    = 1u << 6,
    MADEIRA_MEM_SRC_CONFLICT          = 1u << 7,
    MADEIRA_MEM_SRC_AVAIL_INVALID     = 1u << 8
};

/* GPU / rebuildable cache subsystems coordinated under memory-auto. */
enum madeira_gpu_reclaim_subsys {
    MADEIRA_GPU_SUBSYS_FG    = 0,
    MADEIRA_GPU_SUBSYS_VRR   = 1,
    MADEIRA_GPU_SUBSYS_FSR   = 2,
    MADEIRA_GPU_SUBSYS_CACHE = 3,
    MADEIRA_GPU_SUBSYS_COUNT = 4
};

#define MADEIRA_MEM_DEFAULT_AUTO             0
#define MADEIRA_MEM_DEFAULT_TARGET_FREE_MB   1024
#define MADEIRA_MEM_MIN_TARGET_FREE_MB       256
#define MADEIRA_MEM_MAX_TARGET_FREE_MB       4096
#define MADEIRA_MEM_DEFAULT_RECOVERY_SECONDS 20
#define MADEIRA_MEM_MIN_RECOVERY_SECONDS     5
#define MADEIRA_MEM_MAX_RECOVERY_SECONDS     120

#define MADEIRA_STEAM_SWAP_DEFAULT_ENABLED   1
#define MADEIRA_STEAM_SWAP_DEFAULT_MIN_MB    1
#define MADEIRA_STEAM_SWAP_MIN_MB            1
#define MADEIRA_STEAM_SWAP_MAX_MB            64

/* Explicit launch route state for Steam background-client swap priority. */
enum madeira_steam_launcher_route {
    MADEIRA_STEAM_ROUTE_INACTIVE       = 0,
    MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT = 1
};

/* Verified Steam client process role under the active Steam Client directory. */
enum madeira_steam_proc_role {
    MADEIRA_STEAM_ROLE_NONE      = 0,
    MADEIRA_STEAM_ROLE_MAIN      = 1, /* steam.exe */
    MADEIRA_STEAM_ROLE_SERVICE   = 2, /* steamservice.exe */
    MADEIRA_STEAM_ROLE_WEBHELPER = 3, /* steamwebhelper.exe */
    MADEIRA_STEAM_ROLE_AUX       = 4, /* verified Steam client aux helpers */
    MADEIRA_STEAM_ROLE_COUNT     = 5
};

/* Mapping outcome recorded for redacted diagnostics (mapped bytes != resident savings). */
enum madeira_steam_swap_outcome {
    MADEIRA_STEAM_SWAP_OUTCOME_FILE           = 0,
    MADEIRA_STEAM_SWAP_OUTCOME_DONOR_FALLBACK = 1,
    MADEIRA_STEAM_SWAP_OUTCOME_ANON_FALLBACK  = 2
};

enum madeira_steam_swap_reason {
    MADEIRA_STEAM_SWAP_REASON_NONE               = 0,
    MADEIRA_STEAM_SWAP_REASON_FILE_FIRST         = 1,
    MADEIRA_STEAM_SWAP_REASON_DISABLED           = 2,
    MADEIRA_STEAM_SWAP_REASON_WRONG_ROUTE        = 3,
    MADEIRA_STEAM_SWAP_REASON_NOT_STEAM_ROLE     = 4,
    MADEIRA_STEAM_SWAP_REASON_NO_FILE            = 5,
    MADEIRA_STEAM_SWAP_REASON_DONOR_ONLY         = 6,
    MADEIRA_STEAM_SWAP_REASON_CAP_GUARD          = 7,
    MADEIRA_STEAM_SWAP_REASON_DISK_GUARD         = 8,
    MADEIRA_STEAM_SWAP_REASON_FILE_FULL          = 9,
    MADEIRA_STEAM_SWAP_REASON_MMAP_FAIL          = 10,
    MADEIRA_STEAM_SWAP_REASON_BELOW_MIN          = 11,
    MADEIRA_STEAM_SWAP_REASON_UNCERTAIN_IDENTITY = 12,
    MADEIRA_STEAM_SWAP_REASON_WOW32              = 13,
    MADEIRA_STEAM_SWAP_REASON_PROTECTED_VIEW     = 14,
    MADEIRA_STEAM_SWAP_REASON_COUNT              = 15
};

struct madeira_mem_policy_config {
    int auto_enabled;        /* memory-auto (default 0) */
    int target_free_mb;      /* memory-target-free-mb (default 1024, clamped 256..4096) */
    int recovery_seconds;    /* memory-recovery-seconds (default 20, clamped 5..120) */
    int avail_phys_explicit; /* 1 when madeira.cfg/game explicitly defines avail-phys */
    int swap_x64_explicit;   /* 1 when madeira.cfg/game explicitly sets swap-x64 = 1 or 2 */
    int steam_launcher_swap;        /* steam-launcher-swap (default 1 in cfg; 0 disables) */
    int steam_launcher_swap_min_mb; /* steam-launcher-swap-min-mb (default 1, clamped 1..64) */
};

struct madeira_steam_swap_snapshot {
    int route;
    uint32_t app_id;
    int cfg_enabled;
    int cfg_min_mb;
    uint32_t active_proc_count;
    uint64_t session_gen;
    uint64_t file_mapped_count;
    uint64_t file_mapped_bytes;
    uint64_t donor_fallback_count;
    uint64_t donor_fallback_bytes;
    uint64_t anon_fallback_count;
    uint64_t anon_fallback_bytes;
    uint64_t role_file_mapped_bytes[MADEIRA_STEAM_ROLE_COUNT];
    uint64_t role_donor_fallback_bytes[MADEIRA_STEAM_ROLE_COUNT];
    uint64_t role_anon_fallback_bytes[MADEIRA_STEAM_ROLE_COUNT];
    uint64_t reason_counts[MADEIRA_STEAM_SWAP_REASON_COUNT];
};

struct madeira_mem_policy_snapshot {
    int state;
    int auto_enabled;
    int target_free_mb;
    int recovery_seconds;
    int pressure_level;   /* -1 none, 0 normal, 1 warn, 2 critical */
    int avail_valid;
    uint64_t avail_mb;
    unsigned int source_mask;
    uint64_t seq;
    uint64_t transitions;
    uint64_t pressure_events;
    uint64_t ui_warnings;
    uint64_t x64_steered_count;
    uint64_t x64_steered_bytes;
    uint64_t x64_disk_guard_skips;
    uint64_t x64_bound_skips;
    uint64_t dxmt_trim_count;
    uint64_t gpu_reclaim_count;
    uint64_t gpu_reclaim_throttled;
    uint64_t avail_phys_queries;
    uint64_t avail_phys_clamped;
    uint64_t session_gen;
    int gpu_rearm_blocked;
};

/* Pure deterministic state machine (embedded in runtime singleton and tested directly on host). */
struct madeira_mem_engine {
    struct madeira_mem_policy_config cfg;
    uint64_t memsize_bytes;

    int state;                    /* MADEIRA_MEM_STATE_* */
    int initialized;
    int pressure_level;           /* -1 none, 0 normal, 1 warn, 2 critical */
    int avail_valid;
    uint64_t avail_mb;
    unsigned int source_mask;

    uint64_t last_dispatch_ns;
    uint64_t last_elevated_ns;    /* last WARN or CRITICAL or UI warning */
    uint64_t last_low_trigger_ns; /* last active LOW trigger */
    uint64_t last_ui_warning_ns;
    uint64_t last_non_high_ns;    /* last time state/conditions were not HIGH-eligible */
    uint64_t gpu_block_until_ns;  /* FrameGen rebuild cooldown deadline */
    uint64_t gpu_last_reclaim_ns[MADEIRA_GPU_SUBSYS_COUNT];

    uint64_t seq;
    uint64_t transitions;
    uint64_t pressure_events;
    uint64_t ui_warnings;

    /* Bounded 64-bit allocation steering episode tracking. */
    uint64_t steer_episode_bytes;
    uint64_t x64_steered_count;
    uint64_t x64_steered_bytes;
    uint64_t x64_disk_guard_skips;
    uint64_t x64_bound_skips;

    /* DXMT dynamic budget coordination tracking. */
    uint64_t dxmt_trim_count;
    uint64_t dxmt_last_trimmed_mb;

    /* GPU reclaim throttling tracking. */
    uint64_t gpu_reclaim_count;
    uint64_t gpu_reclaim_throttled;

    /* GlobalMemoryStatusEx / avail-phys counters. */
    uint64_t avail_phys_queries;
    uint64_t avail_phys_clamped;
};

/* Pure deterministic engine entry points (host-testable without iOS APIs). */
void madeira_mem_config_normalize(struct madeira_mem_policy_config *cfg);
int  madeira_mem_avail_is_valid(uint64_t avail_bytes, uint64_t memsize_bytes);
void madeira_mem_engine_init(struct madeira_mem_engine *e,
                             const struct madeira_mem_policy_config *cfg,
                             uint64_t memsize_bytes,
                             uint64_t now_ns);
void madeira_mem_engine_reset_session(struct madeira_mem_engine *e,
                                      const struct madeira_mem_policy_config *cfg,
                                      uint64_t now_ns);
int  madeira_mem_engine_on_dispatch_pressure(struct madeira_mem_engine *e,
                                             int level,
                                             uint64_t avail_bytes,
                                             uint64_t now_ns);
int  madeira_mem_engine_on_ui_warning(struct madeira_mem_engine *e,
                                      uint64_t avail_bytes,
                                      uint64_t now_ns);
int  madeira_mem_engine_tick(struct madeira_mem_engine *e,
                             uint64_t avail_bytes,
                             uint64_t now_ns);
int  madeira_mem_engine_gpu_rearm_blocked(const struct madeira_mem_engine *e,
                                          uint64_t now_ns);
int  madeira_mem_engine_should_reclaim_gpu(struct madeira_mem_engine *e,
                                           int subsystem,
                                           int has_resources,
                                           uint64_t now_ns);
int  madeira_mem_engine_should_steer_x64(struct madeira_mem_engine *e,
                                         int wow,
                                         int x64_cfg,
                                         int has_file,
                                         int donor_only,
                                         uint64_t len,
                                         uint64_t swap_disk_used,
                                         uint64_t swap_cap,
                                         uint64_t fs_avail,
                                         int fs_valid,
                                         uint64_t now_ns);
uint64_t madeira_mem_engine_dxmt_budget(struct madeira_mem_engine *e,
                                        uint64_t base,
                                        uint64_t current_budget,
                                        uint64_t foot,
                                        uint64_t limit,
                                        uint64_t avail_bytes,
                                        uint64_t trim_mb,
                                        uint64_t now_ns);

/* Global runtime API (exported from libntdll_unix.a). */
void     madeira_mem_policy_reload_config(void);
void     madeira_mem_policy_session_reset(void);
uint64_t madeira_mem_policy_session_gen(void);
int      madeira_mem_policy_auto_enabled(void);
int      madeira_mem_policy_auto_avail_phys(void);
int      madeira_mem_policy_target_free_mb(void);
int      madeira_mem_policy_recovery_seconds(void);
void     madeira_mem_policy_on_dispatch_pressure(int level);
void     madeira_mem_policy_on_ui_warning(void);
void     madeira_mem_policy_tick(void);
int      madeira_mem_policy_desired_state(uint64_t *out_seq,
                                          unsigned int *out_source_mask,
                                          uint64_t *out_avail_mb,
                                          int *out_avail_valid,
                                          int *out_pressure);
int      madeira_mem_policy_should_steer_x64(int wow,
                                             int x64_cfg,
                                             int has_file,
                                             int donor_only,
                                             uint64_t len,
                                             uint64_t swap_disk_used,
                                             uint64_t swap_cap,
                                             int swap_fd);
int      madeira_mem_policy_gpu_rearm_blocked(void);
int      madeira_mem_policy_should_reclaim_gpu(int subsystem, int has_resources);
uint64_t madeira_mem_policy_dxmt_coordinate(uint64_t base,
                                            uint64_t current_budget,
                                            uint64_t foot,
                                            uint64_t limit,
                                            uint64_t avail_bytes,
                                            uint64_t trim_mb);
void     madeira_mem_policy_note_avail_phys_query(uint64_t host_free,
                                                  uint64_t reported,
                                                  uint64_t proc_avail);
void     madeira_mem_policy_snapshot(struct madeira_mem_policy_snapshot *out);
const char *madeira_mem_state_name(int state);
void     madeira_mem_format_source(unsigned int mask, char *buf, size_t cap);

/* Pure deterministic Steam launcher swap helpers (host-testable without iOS APIs). */
int  madeira_steam_normalize_client_dir(const char *client_windows_dir, char *out, size_t out_cap);
int  madeira_steam_classify_image_utf8(const char *client_windows_dir, const char *image_path_utf8);
int  madeira_steam_classify_image_utf16(const char *client_windows_dir,
                                        const uint16_t *image_utf16,
                                        size_t image_chars);
int  madeira_mem_engine_steam_launcher_try_file_first(const struct madeira_mem_policy_config *cfg,
                                                      int route,
                                                      int role,
                                                      int wow,
                                                      int has_file,
                                                      int donor_only,
                                                      uint64_t len,
                                                      uint64_t swap_disk_used,
                                                      uint64_t swap_cap,
                                                      uint64_t fs_avail,
                                                      int fs_valid,
                                                      int *out_reason);
const char *madeira_steam_route_name(int route);
const char *madeira_steam_role_name(int role);
const char *madeira_steam_outcome_name(int outcome);
const char *madeira_steam_reason_name(int reason);

/* Steam launcher swap runtime API (exported from libntdll_unix.a). */
void     madeira_mem_policy_set_steam_launcher_session(int active,
                                                       uint32_t app_id,
                                                       const char *client_windows_dir);
void     madeira_mem_policy_clear_steam_launcher_session(void);
int      madeira_mem_policy_steam_launcher_swap_active(void);
uint64_t madeira_mem_policy_steam_launcher_min_bytes(void);
int      madeira_mem_policy_register_process_utf16(void *peb,
                                                   uint32_t peb_gen,
                                                   const uint16_t *image_utf16,
                                                   size_t image_chars);
void     madeira_mem_policy_unregister_process(void *peb);
int      madeira_mem_policy_lookup_steam_proc(void *peb, uint32_t peb_gen);
int      madeira_mem_policy_steam_launcher_try_file_first(int role,
                                                          int wow,
                                                          int has_file,
                                                          int donor_only,
                                                          uint64_t len,
                                                          uint64_t swap_cap,
                                                          int swap_fd,
                                                          int *out_reason);
void     madeira_mem_policy_steam_launcher_note_outcome(int role,
                                                        int outcome,
                                                        int reason,
                                                        uint64_t bytes);
void     madeira_mem_policy_steam_launcher_snapshot(struct madeira_steam_swap_snapshot *out);

#ifdef __cplusplus
}
#endif

#endif /* MADEIRA_MEM_POLICY_H */
