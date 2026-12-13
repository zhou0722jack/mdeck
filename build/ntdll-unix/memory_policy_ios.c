/*
 * Madeira unified memory policy & adaptive memory management (iOS / host-testable).
 *
 * Bridges iPadOS dispatch memory-pressure signals, UIApplication memory warnings,
 * and valid os_proc_available_memory() headroom into:
 *   1. Mutually exclusive, hysteresis/cooldown-protected Windows memory notification
 *      state (LOW / NEUTRAL / HIGH) consumed on the wineserver thread.
 *   2. Opt-in adaptive memory management (memory-auto = 1):
 *      - Bounded 64-bit allocation steering between Donor RAM and swap file under
 *        pressure with filesystem free-space protection and 32-bit compatibility.
 *      - Automatic avail-phys linkage (when avail-phys is not explicitly configured).
 *      - Coordinated DXMT dynamic video budget trim without double-counting.
 *      - Throttled and recovery-cooldown-gated reclaim of GPU/FrameGen/VRR/FSR caches.
 */

#include "../madeira_mem_policy.h"

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#include "../madeira_cfg.h"
#pragma GCC diagnostic pop

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/sysctl.h>
#endif

#ifndef MADEIRA_EXPORT
#define MADEIRA_EXPORT __attribute__((visibility("default")))
#endif

#define NS_PER_SEC       1000000000ull
#define ONE_MIB          (1024ull * 1024ull)
#define MAX_SANE_AVAIL   (256ull << 30) /* 256 GiB sanity ceiling when hw.memsize unavailable */
#define MIN_FS_RESERVE   (1024ull * ONE_MIB) /* Keep at least 1 GiB free on host storage */
#define EXTRA_FS_MARGIN  (512ull * ONE_MIB)
#define MIN_STEER_BYTES  (4ull * ONE_MIB)
#define MAX_STEER_CAP    (2048ull * ONE_MIB)
#define DXMT_FLOOR_BYTES (768ull * ONE_MIB)
#define DXMT_PRESSURE_TRIM_MAX (512ull * ONE_MIB)

/* Weak wakeup hook implemented in libwineserver.a (memory_notify_ios.c).
 * Never touches Wine objects directly from async callbacks; only signals wake sem. */
extern void madeira_memory_notify_wake_server(void) __attribute__((weak));

#ifndef MADEIRA_MEM_POLICY_HOST_TEST
#ifdef __APPLE__
extern size_t os_proc_available_memory(void) __attribute__((weak));
#endif
#endif

static uint64_t mem_now_ns(void)
{
    struct timespec ts;
#ifdef CLOCK_UPTIME_RAW
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return (uint64_t)ts.tv_sec * NS_PER_SEC + (uint64_t)ts.tv_nsec;
}

static uint64_t mem_query_hw_memsize(void)
{
#ifdef __APPLE__
    uint64_t memsize = 0;
    size_t len = sizeof(memsize);
    if (sysctlbyname("hw.memsize", &memsize, &len, NULL, 0) == 0 && len == sizeof(memsize))
        return memsize;
#endif
    return 0;
}

static uint64_t mem_query_proc_avail(void)
{
#ifdef MADEIRA_MEM_POLICY_HOST_TEST
    extern uint64_t madeira_mem_test_proc_avail(void);
    return madeira_mem_test_proc_avail();
#elif defined(__APPLE__)
    if (os_proc_available_memory)
        return (uint64_t)os_proc_available_memory();
    return 0;
#else
    return 0;
#endif
}

/* ---- Pure deterministic helpers ----------------------------------------- */

MADEIRA_EXPORT void madeira_mem_config_normalize(struct madeira_mem_policy_config *cfg)
{
    if (!cfg) return;
    cfg->auto_enabled = cfg->auto_enabled ? 1 : 0;
    if (cfg->target_free_mb <= 0)
        cfg->target_free_mb = MADEIRA_MEM_DEFAULT_TARGET_FREE_MB;
    if (cfg->target_free_mb < MADEIRA_MEM_MIN_TARGET_FREE_MB)
        cfg->target_free_mb = MADEIRA_MEM_MIN_TARGET_FREE_MB;
    if (cfg->target_free_mb > MADEIRA_MEM_MAX_TARGET_FREE_MB)
        cfg->target_free_mb = MADEIRA_MEM_MAX_TARGET_FREE_MB;

    if (cfg->recovery_seconds <= 0)
        cfg->recovery_seconds = MADEIRA_MEM_DEFAULT_RECOVERY_SECONDS;
    if (cfg->recovery_seconds < MADEIRA_MEM_MIN_RECOVERY_SECONDS)
        cfg->recovery_seconds = MADEIRA_MEM_MIN_RECOVERY_SECONDS;
    if (cfg->recovery_seconds > MADEIRA_MEM_MAX_RECOVERY_SECONDS)
        cfg->recovery_seconds = MADEIRA_MEM_MAX_RECOVERY_SECONDS;

    cfg->avail_phys_explicit = cfg->avail_phys_explicit ? 1 : 0;
    cfg->swap_x64_explicit = cfg->swap_x64_explicit ? 1 : 0;
}

MADEIRA_EXPORT int madeira_mem_avail_is_valid(uint64_t avail_bytes, uint64_t memsize_bytes)
{
    if (avail_bytes == 0) return 0;
    if (memsize_bytes > 0 && avail_bytes > memsize_bytes) return 0;
    if (avail_bytes > MAX_SANE_AVAIL) return 0;
    return 1;
}

static void mem_thresholds(const struct madeira_mem_policy_config *cfg,
                           uint64_t *low_mb,
                           uint64_t *recover_mb,
                           uint64_t *high_exit_mb,
                           uint64_t *high_mb)
{
    uint64_t target = (uint64_t)cfg->target_free_mb;
    uint64_t lo = (target * 3u) / 4u;
    uint64_t rec = target;
    uint64_t hi = (target * 3u) / 2u;
    uint64_t hi_exit = (target * 5u) / 4u;

    if (lo < 256u) lo = 256u;
    if (rec < lo + 192u) rec = lo + 192u;
    if (hi < rec + 512u) hi = rec + 512u;
    if (hi_exit < rec + 256u) hi_exit = rec + 256u;
    if (hi_exit >= hi) hi_exit = hi > 128u ? hi - 128u : rec;

    *low_mb = lo;
    *recover_mb = rec;
    *high_exit_mb = hi_exit;
    *high_mb = hi;
}

static int mem_engine_evaluate(struct madeira_mem_engine *e,
                               uint64_t avail_bytes,
                               uint64_t now_ns,
                               int allow_boot_high)
{
    uint64_t low_mb, recover_mb, high_exit_mb, high_mb;
    uint64_t recovery_ns;
    int valid;
    uint64_t avail_mb = 0;
    unsigned int src = MADEIRA_MEM_SRC_NONE;
    int fresh_crit, fresh_warn, fresh_ui;
    int avail_low, avail_below_recover, avail_high, avail_above_high_exit;
    int want_low = 0, want_high = 0;
    int prev_state, next_state;

    mem_thresholds(&e->cfg, &low_mb, &recover_mb, &high_exit_mb, &high_mb);
    recovery_ns = (uint64_t)e->cfg.recovery_seconds * NS_PER_SEC;

    valid = madeira_mem_avail_is_valid(avail_bytes, e->memsize_bytes);
    if (valid) {
        avail_mb = avail_bytes >> 20;
    } else {
        src |= MADEIRA_MEM_SRC_AVAIL_INVALID;
    }
    e->avail_valid = valid;
    e->avail_mb = avail_mb;

    /* Freshness check: prevents a single stale CRITICAL/WARN from pinning state forever
     * when iPadOS stops sending follow-up NORMAL events (observed in log 145). */
    fresh_ui = (e->last_ui_warning_ns > 0 && now_ns >= e->last_ui_warning_ns &&
                (now_ns - e->last_ui_warning_ns) < recovery_ns);
    fresh_crit = (e->pressure_level >= 2 && e->last_dispatch_ns > 0 &&
                  now_ns >= e->last_dispatch_ns &&
                  (now_ns - e->last_dispatch_ns) < recovery_ns);
    fresh_warn = (e->pressure_level == 1 && e->last_dispatch_ns > 0 &&
                  now_ns >= e->last_dispatch_ns &&
                  (now_ns - e->last_dispatch_ns) < recovery_ns);

    /* When avail is invalid, extend decay window conservatively (2x recovery_seconds)
     * so we still never hang forever, yet don't drop protection prematurely. */
    if (!valid && e->pressure_level >= 1 && e->last_dispatch_ns > 0 && now_ns >= e->last_dispatch_ns) {
        uint64_t age = now_ns - e->last_dispatch_ns;
        if (age < recovery_ns * 2ull) {
            if (e->pressure_level >= 2) fresh_crit = 1;
            else fresh_warn = 1;
        }
    }

    if (fresh_crit) src |= MADEIRA_MEM_SRC_DISPATCH_CRITICAL;
    else if (fresh_warn) src |= MADEIRA_MEM_SRC_DISPATCH_WARN;
    else if (e->pressure_level == 0) src |= MADEIRA_MEM_SRC_DISPATCH_NORMAL;
    else if (e->pressure_level >= 1) src |= MADEIRA_MEM_SRC_RECOVERY_DECAY;

    if (fresh_ui) src |= MADEIRA_MEM_SRC_UI_WARNING;

    avail_low = (valid && avail_mb <= low_mb);
    avail_below_recover = (valid && avail_mb < recover_mb);
    avail_high = (valid && avail_mb >= high_mb);
    avail_above_high_exit = (valid && avail_mb >= high_exit_mb);

    if (avail_low) src |= MADEIRA_MEM_SRC_AVAIL_LOW;
    else if (avail_high) src |= MADEIRA_MEM_SRC_AVAIL_HIGH;

    /* Explicitly tag pressure vs headroom conflicts for clear diagnostics. */
    if ((fresh_crit || fresh_ui || fresh_warn) && avail_high)
        src |= MADEIRA_MEM_SRC_CONFLICT;
    if (e->pressure_level == 0 && avail_low)
        src |= MADEIRA_MEM_SRC_CONFLICT;

    /* Determine instantaneous trigger intent. */
    if (avail_low || fresh_crit || fresh_ui) {
        want_low = 1;
    } else if (fresh_warn && (!valid || avail_below_recover)) {
        want_low = 1;
    }

    if (want_low) {
        uint64_t trig = 0;
        if (avail_low) trig = now_ns ? now_ns : 1ull;
        if (fresh_crit || fresh_warn) {
            if (e->last_dispatch_ns > trig) trig = e->last_dispatch_ns;
        }
        if (fresh_ui) {
            if (e->last_ui_warning_ns > trig) trig = e->last_ui_warning_ns;
        }
        if (trig > e->last_low_trigger_ns) e->last_low_trigger_ns = trig;
        if (trig > e->last_non_high_ns) e->last_non_high_ns = trig;
    } else if (fresh_warn || !valid || !avail_high) {
        if (!valid || !avail_high) {
            e->last_non_high_ns = now_ns ? now_ns : 1ull;
        } else if (fresh_warn && e->last_dispatch_ns > e->last_non_high_ns) {
            e->last_non_high_ns = e->last_dispatch_ns;
        }
    }

    prev_state = e->state;
    next_state = prev_state;

    if (want_low) {
        /* Escalate to LOW immediately — never delay low-memory notification. */
        next_state = MADEIRA_MEM_STATE_LOW;
    } else if (prev_state == MADEIRA_MEM_STATE_LOW) {
        /* Exit LOW only when headroom recovered (if valid) AND cooldown elapsed
         * since the last active LOW trigger (prevents rapid oscillation). */
        int headroom_ok = (!valid || !avail_below_recover);
        int cooldown_ok = (e->last_low_trigger_ns == 0 ||
                           (now_ns >= e->last_low_trigger_ns &&
                            (now_ns - e->last_low_trigger_ns) >= recovery_ns));
        if (headroom_ok && cooldown_ok) {
            next_state = MADEIRA_MEM_STATE_NEUTRAL;
            e->last_non_high_ns = now_ns ? now_ns : 1ull;
            e->steer_episode_bytes = 0; /* reset bounded steering counter on recovery */
            src |= MADEIRA_MEM_SRC_RECOVERY_DECAY;
        }
    } else if (prev_state == MADEIRA_MEM_STATE_HIGH) {
        /* Drop HIGH -> NEUTRAL immediately on WARN or when headroom falls below exit watermark. */
        if (fresh_warn || !valid || !avail_above_high_exit) {
            next_state = MADEIRA_MEM_STATE_NEUTRAL;
            e->last_non_high_ns = now_ns ? now_ns : 1ull;
        }
    } else {
        /* Currently NEUTRAL: promote to HIGH when headroom is abundant and stable. */
        want_high = (valid && avail_high && !fresh_warn && !fresh_crit && !fresh_ui);
        if (want_high) {
            int stable_ok = allow_boot_high ||
                            (e->last_non_high_ns == 0) ||
                            (now_ns >= e->last_non_high_ns &&
                             (now_ns - e->last_non_high_ns) >= recovery_ns);
            if (stable_ok)
                next_state = MADEIRA_MEM_STATE_HIGH;
        }
    }

    e->source_mask = src;
    if (next_state != prev_state || !e->initialized) {
        if (e->initialized && next_state != prev_state)
            e->transitions++;
        e->state = next_state;
        e->initialized = 1;
        e->seq++;
        return 1;
    }
    return 0;
}

MADEIRA_EXPORT void madeira_mem_engine_init(struct madeira_mem_engine *e,
                                            const struct madeira_mem_policy_config *cfg,
                                            uint64_t memsize_bytes,
                                            uint64_t now_ns)
{
    memset(e, 0, sizeof(*e));
    if (cfg) e->cfg = *cfg;
    madeira_mem_config_normalize(&e->cfg);
    e->memsize_bytes = memsize_bytes;
    e->state = MADEIRA_MEM_STATE_NEUTRAL;
    e->pressure_level = -1;
    e->last_non_high_ns = now_ns;
}

MADEIRA_EXPORT void madeira_mem_engine_reset_session(struct madeira_mem_engine *e,
                                                     const struct madeira_mem_policy_config *cfg,
                                                     uint64_t now_ns)
{
    if (!e) return;
    if (cfg) {
        e->cfg = *cfg;
        madeira_mem_config_normalize(&e->cfg);
    }
    e->gpu_block_until_ns = 0;
    memset(e->gpu_last_reclaim_ns, 0, sizeof(e->gpu_last_reclaim_ns));
    e->steer_episode_bytes = 0;
    /* Clear stale UI warnings / old pressure from a prior session so a fresh session
     * starts cleanly and re-evaluates from live os_proc_available_memory(). */
    e->last_ui_warning_ns = 0;
    e->last_elevated_ns = 0;
    e->last_low_trigger_ns = 0;
    e->pressure_level = -1;
    e->last_dispatch_ns = 0;
    e->last_non_high_ns = now_ns;
    e->state = MADEIRA_MEM_STATE_NEUTRAL;
    e->initialized = 0;
}

MADEIRA_EXPORT int madeira_mem_engine_on_dispatch_pressure(struct madeira_mem_engine *e,
                                                           int level,
                                                           uint64_t avail_bytes,
                                                           uint64_t now_ns)
{
    if (!e) return 0;
    if (level < 0) level = 0;
    if (level > 2) level = 2;
    e->pressure_level = level;
    e->last_dispatch_ns = now_ns ? now_ns : 1ull;
    e->pressure_events++;
    if (level >= 1) {
        e->last_elevated_ns = e->last_dispatch_ns;
        if (level >= 2 && e->cfg.auto_enabled) {
            uint64_t until = e->last_dispatch_ns + (uint64_t)e->cfg.recovery_seconds * NS_PER_SEC;
            if (until > e->gpu_block_until_ns) e->gpu_block_until_ns = until;
        }
    }
    return mem_engine_evaluate(e, avail_bytes, now_ns, 0);
}

MADEIRA_EXPORT int madeira_mem_engine_on_ui_warning(struct madeira_mem_engine *e,
                                                    uint64_t avail_bytes,
                                                    uint64_t now_ns)
{
    if (!e) return 0;
    uint64_t t = now_ns ? now_ns : 1ull;
    e->last_ui_warning_ns = t;
    e->last_elevated_ns = t;
    e->ui_warnings++;
    if (e->cfg.auto_enabled) {
        uint64_t until = t + (uint64_t)e->cfg.recovery_seconds * NS_PER_SEC;
        if (until > e->gpu_block_until_ns) e->gpu_block_until_ns = until;
    }
    return mem_engine_evaluate(e, avail_bytes, now_ns, 0);
}

MADEIRA_EXPORT int madeira_mem_engine_tick(struct madeira_mem_engine *e,
                                           uint64_t avail_bytes,
                                           uint64_t now_ns)
{
    if (!e) return 0;
    return mem_engine_evaluate(e, avail_bytes, now_ns, !e->initialized);
}

MADEIRA_EXPORT int madeira_mem_engine_gpu_rearm_blocked(const struct madeira_mem_engine *e,
                                                        uint64_t now_ns)
{
    if (!e || !e->cfg.auto_enabled) return 0;
    if (e->state == MADEIRA_MEM_STATE_LOW) return 1;
    if (e->gpu_block_until_ns > 0 && now_ns < e->gpu_block_until_ns) return 1;
    return 0;
}

MADEIRA_EXPORT int madeira_mem_engine_should_reclaim_gpu(struct madeira_mem_engine *e,
                                                         int subsystem,
                                                         int has_resources,
                                                         uint64_t now_ns)
{
    uint64_t t;
    uint64_t min_interval_ns;

    if (!e) return has_resources ? 1 : 0;
    if (!e->cfg.auto_enabled) return 1; /* Preserve Build 151 direct release when memory-auto=0. */
    if (subsystem < 0 || subsystem >= MADEIRA_GPU_SUBSYS_COUNT) return 0;

    t = now_ns ? now_ns : 1ull;
    /* Extend recovery cooldown on every warning so rebuild stays paused while warnings repeat. */
    {
        uint64_t until = t + (uint64_t)e->cfg.recovery_seconds * NS_PER_SEC;
        if (until > e->gpu_block_until_ns) e->gpu_block_until_ns = until;
    }

    /* Nothing live/idle left to release: avoid redundant lock/epoch thrash and log spam. */
    if (!has_resources) {
        e->gpu_reclaim_throttled++;
        return 0;
    }

    /* Throttle repeated reclaims of the same subsystem within cooldown window
     * (at most once per min(recovery_seconds, 10 s)). */
    min_interval_ns = (uint64_t)(e->cfg.recovery_seconds < 10 ? e->cfg.recovery_seconds : 10) * NS_PER_SEC;
    if (e->gpu_last_reclaim_ns[subsystem] > 0 &&
        t >= e->gpu_last_reclaim_ns[subsystem] &&
        (t - e->gpu_last_reclaim_ns[subsystem]) < min_interval_ns) {
        e->gpu_reclaim_throttled++;
        return 0;
    }

    e->gpu_last_reclaim_ns[subsystem] = t;
    e->gpu_reclaim_count++;
    return 1;
}

MADEIRA_EXPORT int madeira_mem_engine_should_steer_x64(struct madeira_mem_engine *e,
                                                       int wow,
                                                       int x64_cfg,
                                                       int has_file,
                                                       int donor_only,
                                                       uint64_t len,
                                                       uint64_t swap_disk_used,
                                                       uint64_t swap_cap,
                                                       uint64_t fs_avail,
                                                       int fs_valid,
                                                       uint64_t now_ns)
{
    uint64_t episode_cap, safe_swap_cap, min_fs;
    (void)now_ns;

    if (!e || !e->cfg.auto_enabled) return 0;
    /* 32-bit compatibility: never steer WoW64 ranges to the swap file. */
    if (wow) return 0;
    /* Respect explicit swap-x64 = 1 (Donor RAM first) or 2 (Swap file first). */
    if (x64_cfg != 0 || e->cfg.swap_x64_explicit) return 0;
    /* Standalone donor-only or no-file mode: stay safe, never force file steering. */
    if (donor_only || !has_file || swap_cap < (64ull * ONE_MIB)) return 0;
    /* Normal / HIGH state: preserve startup speed and hot data in Donor RAM. */
    if (e->state != MADEIRA_MEM_STATE_LOW) return 0;
    /* Only steer suitable new allocations (>= 4 MiB). */
    if (len < MIN_STEER_BYTES) return 0;

    /* Swap-file cap guard: keep at least 12.5% (capped at 256 MiB) headroom in swap-mb. */
    {
        uint64_t margin = swap_cap / 8ull;
        if (margin > 256ull * ONE_MIB) margin = 256ull * ONE_MIB;
        safe_swap_cap = swap_cap > margin ? swap_cap - margin : 0;
    }
    if (swap_disk_used >= safe_swap_cap || len > safe_swap_cap - swap_disk_used) {
        e->x64_disk_guard_skips++;
        return 0;
    }

    /* Host filesystem free-space guard: refuse file steering when disk is low or unreadable. */
    min_fs = len + EXTRA_FS_MARGIN;
    if (min_fs < MIN_FS_RESERVE) min_fs = MIN_FS_RESERVE;
    if (!fs_valid || fs_avail < min_fs) {
        e->x64_disk_guard_skips++;
        return 0;
    }

    /* Bounded steering per pressure episode: at most min(swap_cap / 2, 2048 MiB). */
    episode_cap = swap_cap / 2ull;
    if (episode_cap > MAX_STEER_CAP) episode_cap = MAX_STEER_CAP;
    if (e->steer_episode_bytes >= episode_cap || len > episode_cap - e->steer_episode_bytes) {
        e->x64_bound_skips++;
        return 0;
    }

    e->steer_episode_bytes += len;
    e->x64_steered_count++;
    e->x64_steered_bytes += len;
    return 1;
}

MADEIRA_EXPORT uint64_t madeira_mem_engine_dxmt_budget(struct madeira_mem_engine *e,
                                                       uint64_t base,
                                                       uint64_t current_budget,
                                                       uint64_t foot,
                                                       uint64_t limit,
                                                       uint64_t avail_bytes,
                                                       uint64_t trim_mb,
                                                       uint64_t now_ns)
{
    uint64_t target_bytes, want_trim = 0, existing_trim = 0, eff_trim, out;
    int avail_ok;
    (void)foot;
    (void)limit;
    (void)now_ns;

    if (!e || !e->cfg.auto_enabled || trim_mb == 0 || base == 0)
        return current_budget;

    if (current_budget > base) current_budget = base;
    existing_trim = base - current_budget;

    /* Under NEUTRAL / HIGH, preserve existing DXMT dynamic budget unchanged. */
    if (e->state != MADEIRA_MEM_STATE_LOW)
        return current_budget;

    target_bytes = (uint64_t)e->cfg.target_free_mb * ONE_MIB;
    avail_ok = madeira_mem_avail_is_valid(avail_bytes, e->memsize_bytes);

    /* Coordinate with target headroom without double-counting existing vram-trim-mb:
     * take max(existing_trim, adaptive_trim) rather than summing them. */
    if (avail_ok && avail_bytes < target_bytes) {
        want_trim = target_bytes - avail_bytes;
    }

    /* Under OS-reported CRITICAL/UI pressure even while avail >= target (e.g. log 145),
     * apply a bounded gentle pressure trim (25% of base, capped at 512 MiB). */
    {
        uint64_t pressure_trim = base / 4ull;
        if (pressure_trim > DXMT_PRESSURE_TRIM_MAX) pressure_trim = DXMT_PRESSURE_TRIM_MAX;
        if (pressure_trim > want_trim) want_trim = pressure_trim;
    }

    eff_trim = want_trim > existing_trim ? want_trim : existing_trim;
    out = base > eff_trim ? base - eff_trim : 0;
    if (out < DXMT_FLOOR_BYTES && base >= DXMT_FLOOR_BYTES) out = DXMT_FLOOR_BYTES;
    if (out > current_budget) out = current_budget;

    if (out < current_budget) {
        e->dxmt_trim_count++;
        e->dxmt_last_trimmed_mb = (current_budget - out) >> 20;
    }
    return out;
}

MADEIRA_EXPORT const char *madeira_mem_state_name(int state)
{
    switch (state) {
    case MADEIRA_MEM_STATE_LOW:  return "LOW";
    case MADEIRA_MEM_STATE_HIGH: return "HIGH";
    default:                     return "NEUTRAL";
    }
}

MADEIRA_EXPORT void madeira_mem_format_source(unsigned int mask, char *buf, size_t cap)
{
    static const struct { unsigned int bit; const char *name; } table[] = {
        { MADEIRA_MEM_SRC_DISPATCH_CRITICAL, "critical" },
        { MADEIRA_MEM_SRC_DISPATCH_WARN,     "warn" },
        { MADEIRA_MEM_SRC_DISPATCH_NORMAL,   "normal" },
        { MADEIRA_MEM_SRC_UI_WARNING,        "ui-warning" },
        { MADEIRA_MEM_SRC_AVAIL_LOW,         "avail-low" },
        { MADEIRA_MEM_SRC_AVAIL_HIGH,        "avail-high" },
        { MADEIRA_MEM_SRC_RECOVERY_DECAY,    "recovery" },
        { MADEIRA_MEM_SRC_CONFLICT,          "conflict" },
        { MADEIRA_MEM_SRC_AVAIL_INVALID,     "avail-invalid" },
    };
    size_t pos = 0;
    unsigned i;
    if (!buf || !cap) return;
    buf[0] = '\0';
    for (i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        if (!(mask & table[i].bit)) continue;
        if (pos > 0 && pos + 1 < cap) buf[pos++] = '+';
        size_t n = strlen(table[i].name);
        if (pos + n >= cap) break;
        memcpy(buf + pos, table[i].name, n);
        pos += n;
        buf[pos] = '\0';
    }
    if (pos == 0) snprintf(buf, cap, "none");
}

/* ---- Global runtime singleton ------------------------------------------- */

static pthread_mutex_t g_mem_lock = PTHREAD_MUTEX_INITIALIZER;
static struct madeira_mem_engine g_engine;
static int g_engine_inited;
static uint64_t g_last_auto_log_ns;
static unsigned g_auto_log_count;
static uint64_t g_fs_cached_ns;
static uint64_t g_fs_cached_avail;
static int g_fs_cached_valid;

/* Lock-free atomic mirror for zero-contention reads from wineserver / GPU / hot paths. */
static int          g_pub_state = MADEIRA_MEM_STATE_NEUTRAL;
static uint64_t     g_pub_seq = 0;
static unsigned int g_pub_source = 0;
static uint64_t     g_pub_avail_mb = 0;
static int          g_pub_avail_valid = 0;
static int          g_pub_pressure = -1;
static int          g_pub_auto = 0;
static int          g_pub_avail_phys_explicit = 0;
static int          g_pub_target_mb = MADEIRA_MEM_DEFAULT_TARGET_FREE_MB;
static int          g_pub_recovery_s = MADEIRA_MEM_DEFAULT_RECOVERY_SECONDS;
static uint64_t     g_pub_gpu_block_until_ns = 0;
static uint64_t     g_pub_session_gen = 1;

static void read_cfg_locked(struct madeira_mem_policy_config *cfg)
{
    char tmp[32];
    memset(cfg, 0, sizeof(*cfg));
    /* Default off (0). 1: adaptive memory management under iPadOS pressure (bounded 64-bit swap steering, avail-phys linkage, DXMT trim coordination, and GPU/FrameGen reclaim cooldown). */
    cfg->auto_enabled = madeira_cfg_bool("memory-auto", MADEIRA_MEM_DEFAULT_AUTO);
    /* Target free process memory headroom in MB for adaptive memory management and Windows memory notifications (default 1024, range 256-4096). */
    cfg->target_free_mb = (int)madeira_cfg_int("memory-target-free-mb", MADEIRA_MEM_DEFAULT_TARGET_FREE_MB);
    /* Recovery cooldown in seconds before clearing low-memory state or re-arming reclaimed FrameGen caches (default 20, range 5-120). */
    cfg->recovery_seconds = (int)madeira_cfg_int("memory-recovery-seconds", MADEIRA_MEM_DEFAULT_RECOVERY_SECONDS);

    cfg->avail_phys_explicit = madeira_cfg_get("avail-phys", tmp, sizeof(tmp)) ? 1 : 0;
    {
        long long sx = madeira_cfg_int("swap-x64", 0);
        cfg->swap_x64_explicit = (sx == 1 || sx == 2) ? 1 : 0;
    }
    madeira_mem_config_normalize(cfg);
}

static void publish_locked(void)
{
    __atomic_store_n(&g_pub_state, g_engine.state, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_source, g_engine.source_mask, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_avail_mb, g_engine.avail_mb, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_avail_valid, g_engine.avail_valid, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_pressure, g_engine.pressure_level, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_auto, g_engine.cfg.auto_enabled, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_avail_phys_explicit, g_engine.cfg.avail_phys_explicit, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_target_mb, g_engine.cfg.target_free_mb, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_recovery_s, g_engine.cfg.recovery_seconds, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_gpu_block_until_ns, g_engine.gpu_block_until_ns, __ATOMIC_RELAXED);
    __atomic_store_n(&g_pub_seq, g_engine.seq, __ATOMIC_RELEASE);
}

static void ensure_init_locked(uint64_t now_ns)
{
    if (g_engine_inited) return;
    struct madeira_mem_policy_config cfg;
    read_cfg_locked(&cfg);
    madeira_mem_engine_init(&g_engine, &cfg, mem_query_hw_memsize(), now_ns);
    g_engine_inited = 1;
    madeira_mem_engine_tick(&g_engine, mem_query_proc_avail(), now_ns);
    publish_locked();
}

static void maybe_log_auto_locked(const char *action, const char *detail, uint64_t now_ns)
{
    if (g_auto_log_count >= 128) return;
    if (g_auto_log_count >= 12 && now_ns >= g_last_auto_log_ns &&
        (now_ns - g_last_auto_log_ns) < 5ull * NS_PER_SEC)
        return;
    g_last_auto_log_ns = now_ns;
    g_auto_log_count++;
    dprintf(STDERR_FILENO,
            "[mem-auto] action=%s state=%s avail_mb=%llu%s %s\n",
            action,
            madeira_mem_state_name(g_engine.state),
            (unsigned long long)g_engine.avail_mb,
            g_engine.avail_valid ? "" : "(invalid)",
            detail ? detail : "");
}

MADEIRA_EXPORT void madeira_mem_policy_reload_config(void)
{
    uint64_t now_ns = mem_now_ns();
    int changed;
    pthread_mutex_lock(&g_mem_lock);
    if (!g_engine_inited) {
        ensure_init_locked(now_ns);
        changed = 1;
    } else {
        struct madeira_mem_policy_config cfg;
        read_cfg_locked(&cfg);
        g_engine.cfg = cfg;
        changed = madeira_mem_engine_tick(&g_engine, mem_query_proc_avail(), now_ns);
        publish_locked();
    }
    pthread_mutex_unlock(&g_mem_lock);
    if (changed && madeira_memory_notify_wake_server)
        madeira_memory_notify_wake_server();
}

MADEIRA_EXPORT void madeira_mem_policy_session_reset(void)
{
    uint64_t now_ns = mem_now_ns();
    struct madeira_mem_policy_config cfg;
    pthread_mutex_lock(&g_mem_lock);
    read_cfg_locked(&cfg);
    if (!g_engine_inited) {
        madeira_mem_engine_init(&g_engine, &cfg, mem_query_hw_memsize(), now_ns);
        g_engine_inited = 1;
    } else {
        madeira_mem_engine_reset_session(&g_engine, &cfg, now_ns);
    }
    g_auto_log_count = 0;
    g_last_auto_log_ns = 0;
    g_fs_cached_ns = 0;
    g_fs_cached_valid = 0;
    madeira_mem_engine_tick(&g_engine, mem_query_proc_avail(), now_ns);
    publish_locked();
    __atomic_fetch_add(&g_pub_session_gen, 1, __ATOMIC_RELEASE);
    dprintf(STDERR_FILENO,
            "[mem-auto] session auto=%d target_free_mb=%d recovery_s=%d state=%s avail_mb=%llu%s avail_phys_explicit=%d swap_x64_explicit=%d\n",
            g_engine.cfg.auto_enabled,
            g_engine.cfg.target_free_mb,
            g_engine.cfg.recovery_seconds,
            madeira_mem_state_name(g_engine.state),
            (unsigned long long)g_engine.avail_mb,
            g_engine.avail_valid ? "" : "(invalid)",
            g_engine.cfg.avail_phys_explicit,
            g_engine.cfg.swap_x64_explicit);
    pthread_mutex_unlock(&g_mem_lock);
    if (madeira_memory_notify_wake_server)
        madeira_memory_notify_wake_server();
}

MADEIRA_EXPORT uint64_t madeira_mem_policy_session_gen(void)
{
    return __atomic_load_n(&g_pub_session_gen, __ATOMIC_ACQUIRE);
}

MADEIRA_EXPORT int madeira_mem_policy_auto_enabled(void)
{
    if (!__atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE))
        madeira_mem_policy_reload_config();
    return __atomic_load_n(&g_pub_auto, __ATOMIC_RELAXED);
}

MADEIRA_EXPORT int madeira_mem_policy_auto_avail_phys(void)
{
    if (!__atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE))
        madeira_mem_policy_reload_config();
    return __atomic_load_n(&g_pub_auto, __ATOMIC_RELAXED) &&
           !__atomic_load_n(&g_pub_avail_phys_explicit, __ATOMIC_RELAXED);
}

MADEIRA_EXPORT int madeira_mem_policy_target_free_mb(void)
{
    if (!__atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE))
        madeira_mem_policy_reload_config();
    return __atomic_load_n(&g_pub_target_mb, __ATOMIC_RELAXED);
}

MADEIRA_EXPORT int madeira_mem_policy_recovery_seconds(void)
{
    if (!__atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE))
        madeira_mem_policy_reload_config();
    return __atomic_load_n(&g_pub_recovery_s, __ATOMIC_RELAXED);
}

MADEIRA_EXPORT void madeira_mem_policy_on_dispatch_pressure(int level)
{
    uint64_t now_ns = mem_now_ns();
    uint64_t avail = mem_query_proc_avail();
    int changed;

    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    changed = madeira_mem_engine_on_dispatch_pressure(&g_engine, level, avail, now_ns);
    publish_locked();
    pthread_mutex_unlock(&g_mem_lock);

    if (changed && madeira_memory_notify_wake_server)
        madeira_memory_notify_wake_server();
}

MADEIRA_EXPORT void madeira_mem_policy_on_ui_warning(void)
{
    uint64_t now_ns = mem_now_ns();
    uint64_t avail = mem_query_proc_avail();
    int changed;

    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    changed = madeira_mem_engine_on_ui_warning(&g_engine, avail, now_ns);
    publish_locked();
    pthread_mutex_unlock(&g_mem_lock);

    if (changed && madeira_memory_notify_wake_server)
        madeira_memory_notify_wake_server();
}

MADEIRA_EXPORT void madeira_mem_policy_tick(void)
{
    uint64_t now_ns = mem_now_ns();
    uint64_t avail = mem_query_proc_avail();
    int changed;

    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    changed = madeira_mem_engine_tick(&g_engine, avail, now_ns);
    publish_locked();
    pthread_mutex_unlock(&g_mem_lock);

    if (changed && madeira_memory_notify_wake_server)
        madeira_memory_notify_wake_server();
}

MADEIRA_EXPORT int madeira_mem_policy_desired_state(uint64_t *out_seq,
                                                    unsigned int *out_source_mask,
                                                    uint64_t *out_avail_mb,
                                                    int *out_avail_valid,
                                                    int *out_pressure)
{
    uint64_t seq = __atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE);
    if (!seq) {
        madeira_mem_policy_tick();
        seq = __atomic_load_n(&g_pub_seq, __ATOMIC_ACQUIRE);
    }
    if (out_seq) *out_seq = seq;
    if (out_source_mask) *out_source_mask = __atomic_load_n(&g_pub_source, __ATOMIC_RELAXED);
    if (out_avail_mb) *out_avail_mb = __atomic_load_n(&g_pub_avail_mb, __ATOMIC_RELAXED);
    if (out_avail_valid) *out_avail_valid = __atomic_load_n(&g_pub_avail_valid, __ATOMIC_RELAXED);
    if (out_pressure) *out_pressure = __atomic_load_n(&g_pub_pressure, __ATOMIC_RELAXED);
    return __atomic_load_n(&g_pub_state, __ATOMIC_RELAXED);
}

MADEIRA_EXPORT int madeira_mem_policy_should_steer_x64(int wow,
                                                       int x64_cfg,
                                                       int has_file,
                                                       int donor_only,
                                                       uint64_t len,
                                                       uint64_t swap_disk_used,
                                                       uint64_t swap_cap,
                                                       int swap_fd)
{
    uint64_t now_ns;
    int steer, fs_valid = 0;
    uint64_t fs_avail = 0;
    uint64_t prev_disk_skips, prev_bound_skips;

    /* Fast path when memory-auto is off or state is not LOW. */
    if (!__atomic_load_n(&g_pub_auto, __ATOMIC_RELAXED)) return 0;
    if (__atomic_load_n(&g_pub_state, __ATOMIC_RELAXED) != MADEIRA_MEM_STATE_LOW) return 0;
    if (wow || x64_cfg != 0 || donor_only || !has_file || len < MIN_STEER_BYTES) return 0;

    now_ns = mem_now_ns();
    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);

    if (swap_fd >= 0 && (g_fs_cached_ns == 0 || now_ns < g_fs_cached_ns ||
                         (now_ns - g_fs_cached_ns) >= 500000000ull)) {
        struct statvfs vfs;
        if (fstatvfs(swap_fd, &vfs) == 0 && vfs.f_frsize > 0) {
            g_fs_cached_avail = (uint64_t)vfs.f_bavail * (uint64_t)vfs.f_frsize;
            g_fs_cached_valid = 1;
        } else {
            g_fs_cached_avail = 0;
            g_fs_cached_valid = 0;
        }
        g_fs_cached_ns = now_ns;
    }
    fs_valid = g_fs_cached_valid;
    fs_avail = g_fs_cached_avail;

    prev_disk_skips = g_engine.x64_disk_guard_skips;
    prev_bound_skips = g_engine.x64_bound_skips;

    steer = madeira_mem_engine_should_steer_x64(&g_engine, wow, x64_cfg, has_file, donor_only,
                                                len, swap_disk_used, swap_cap,
                                                fs_avail, fs_valid, now_ns);
    if (steer) {
        char detail[128];
        snprintf(detail, sizeof(detail),
                 "len_mb=%llu steered_mb=%llu count=%llu fs_free_mb=%llu",
                 (unsigned long long)(len >> 20),
                 (unsigned long long)(g_engine.x64_steered_bytes >> 20),
                 (unsigned long long)g_engine.x64_steered_count,
                 (unsigned long long)(fs_avail >> 20));
        maybe_log_auto_locked("steer-x64-to-file", detail, now_ns);
    } else if (g_engine.x64_disk_guard_skips > prev_disk_skips) {
        char detail[128];
        snprintf(detail, sizeof(detail),
                 "disk_used_mb=%llu cap_mb=%llu fs_free_mb=%llu valid=%d",
                 (unsigned long long)(swap_disk_used >> 20),
                 (unsigned long long)(swap_cap >> 20),
                 (unsigned long long)(fs_avail >> 20),
                 fs_valid);
        maybe_log_auto_locked("steer-x64-disk-guard", detail, now_ns);
    } else if (g_engine.x64_bound_skips > prev_bound_skips) {
        char detail[96];
        snprintf(detail, sizeof(detail),
                 "episode_mb=%llu",
                 (unsigned long long)(g_engine.steer_episode_bytes >> 20));
        maybe_log_auto_locked("steer-x64-bound", detail, now_ns);
    }
    pthread_mutex_unlock(&g_mem_lock);
    return steer;
}

MADEIRA_EXPORT int madeira_mem_policy_gpu_rearm_blocked(void)
{
    if (!__atomic_load_n(&g_pub_auto, __ATOMIC_RELAXED)) return 0;
    if (__atomic_load_n(&g_pub_state, __ATOMIC_RELAXED) == MADEIRA_MEM_STATE_LOW) return 1;
    uint64_t until = __atomic_load_n(&g_pub_gpu_block_until_ns, __ATOMIC_RELAXED);
    if (until > 0 && mem_now_ns() < until) return 1;
    return 0;
}

MADEIRA_EXPORT int madeira_mem_policy_should_reclaim_gpu(int subsystem, int has_resources)
{
    static const char *const subsys_name[MADEIRA_GPU_SUBSYS_COUNT] = { "framegen", "vrr", "fsr", "cache" };
    uint64_t now_ns = mem_now_ns();
    int allow;

    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    allow = madeira_mem_engine_should_reclaim_gpu(&g_engine, subsystem, has_resources, now_ns);
    publish_locked();
    if (g_engine.cfg.auto_enabled && subsystem >= 0 && subsystem < MADEIRA_GPU_SUBSYS_COUNT) {
        if (allow || g_engine.gpu_reclaim_throttled <= 2 || (g_engine.gpu_reclaim_throttled % 16) == 0) {
            char detail[128];
            snprintf(detail, sizeof(detail),
                     "subsys=%s allow=%d has=%d reclaimed=%llu throttled=%llu cooldown_s=%d",
                     subsys_name[subsystem], allow, has_resources ? 1 : 0,
                     (unsigned long long)g_engine.gpu_reclaim_count,
                     (unsigned long long)g_engine.gpu_reclaim_throttled,
                     g_engine.cfg.recovery_seconds);
            maybe_log_auto_locked(allow ? "gpu-reclaim" : "gpu-reclaim-throttled", detail, now_ns);
        }
    }
    pthread_mutex_unlock(&g_mem_lock);
    return allow;
}

MADEIRA_EXPORT uint64_t madeira_mem_policy_dxmt_coordinate(uint64_t base,
                                                           uint64_t current_budget,
                                                           uint64_t foot,
                                                           uint64_t limit,
                                                           uint64_t avail_bytes,
                                                           uint64_t trim_mb)
{
    uint64_t out;
    if (!__atomic_load_n(&g_pub_auto, __ATOMIC_RELAXED)) return current_budget;
    if (__atomic_load_n(&g_pub_state, __ATOMIC_RELAXED) != MADEIRA_MEM_STATE_LOW) return current_budget;

    uint64_t now_ns = mem_now_ns();
    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    out = madeira_mem_engine_dxmt_budget(&g_engine, base, current_budget, foot, limit,
                                         avail_bytes, trim_mb, now_ns);
    if (out < current_budget) {
        char detail[128];
        snprintf(detail, sizeof(detail),
                 "base_mb=%llu dxmt_mb=%llu->%llu foot_mb=%llu limit_mb=%llu",
                 (unsigned long long)(base >> 20),
                 (unsigned long long)(current_budget >> 20),
                 (unsigned long long)(out >> 20),
                 (unsigned long long)(foot >> 20),
                 (unsigned long long)(limit >> 20));
        maybe_log_auto_locked("dxmt-budget", detail, now_ns);
    }
    pthread_mutex_unlock(&g_mem_lock);
    return out;
}

MADEIRA_EXPORT void madeira_mem_policy_note_avail_phys_query(uint64_t host_free,
                                                             uint64_t reported,
                                                             uint64_t proc_avail)
{
    (void)proc_avail;
    pthread_mutex_lock(&g_mem_lock);
    g_engine.avail_phys_queries++;
    if (reported < host_free) g_engine.avail_phys_clamped++;
    pthread_mutex_unlock(&g_mem_lock);
}

MADEIRA_EXPORT void madeira_mem_policy_snapshot(struct madeira_mem_policy_snapshot *out)
{
    uint64_t now_ns = mem_now_ns();
    if (!out) return;
    pthread_mutex_lock(&g_mem_lock);
    ensure_init_locked(now_ns);
    memset(out, 0, sizeof(*out));
    out->state = g_engine.state;
    out->auto_enabled = g_engine.cfg.auto_enabled;
    out->target_free_mb = g_engine.cfg.target_free_mb;
    out->recovery_seconds = g_engine.cfg.recovery_seconds;
    out->pressure_level = g_engine.pressure_level;
    out->avail_valid = g_engine.avail_valid;
    out->avail_mb = g_engine.avail_mb;
    out->source_mask = g_engine.source_mask;
    out->seq = g_engine.seq;
    out->transitions = g_engine.transitions;
    out->pressure_events = g_engine.pressure_events;
    out->ui_warnings = g_engine.ui_warnings;
    out->x64_steered_count = g_engine.x64_steered_count;
    out->x64_steered_bytes = g_engine.x64_steered_bytes;
    out->x64_disk_guard_skips = g_engine.x64_disk_guard_skips;
    out->x64_bound_skips = g_engine.x64_bound_skips;
    out->dxmt_trim_count = g_engine.dxmt_trim_count;
    out->gpu_reclaim_count = g_engine.gpu_reclaim_count;
    out->gpu_reclaim_throttled = g_engine.gpu_reclaim_throttled;
    out->avail_phys_queries = g_engine.avail_phys_queries;
    out->avail_phys_clamped = g_engine.avail_phys_clamped;
    out->session_gen = __atomic_load_n(&g_pub_session_gen, __ATOMIC_ACQUIRE);
    out->gpu_rearm_blocked = madeira_mem_engine_gpu_rearm_blocked(&g_engine, now_ns);
    pthread_mutex_unlock(&g_mem_lock);
}
