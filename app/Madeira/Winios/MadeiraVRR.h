// Metal Hardware Variable Rasterization Rate (MTLRasterizationRateMap, uniform scaling).
// The auto hysteresis controller and mode parser are pure C for host unit testing.
#pragma once
#include <math.h>
#include <stddef.h>
#include <stdint.h>

enum {
    MADEIRA_VRR_MODE_OFF = 0,
    MADEIRA_VRR_MODE_AUTO = 1,
    MADEIRA_VRR_MODE_BALANCED = 2,    // 0.85x uniform
    MADEIRA_VRR_MODE_PERFORMANCE = 3, // 0.75x uniform
};

enum {
    MADEIRA_VRR_IDLE_FRAMES = 60,
    MADEIRA_VRR_SLEEP_PROBE_INTERVAL = 16,
};

enum {
    MADEIRA_VRR_SKIP_MRT = 0,
    MADEIRA_VRR_SKIP_SMALL = 1,
    MADEIRA_VRR_SKIP_IOSURF = 2,
    MADEIRA_VRR_SKIP_LOAD = 3,
    MADEIRA_VRR_SKIP_SDR_NODP = 4,
    MADEIRA_VRR_SKIP_DP_STORE = 5,
    MADEIRA_VRR_SKIP_DP_LOAD = 6,
    MADEIRA_VRR_SKIP_STENCIL = 7,
    MADEIRA_VRR_SKIP_MSAA = 8,
    MADEIRA_VRR_SKIP_OTHER = 9,
    MADEIRA_VRR_SKIP_COUNT = 10,
};

typedef struct {
    int rate_pct;         // active rasterization rate: 100, 85, or 75
    int initialized;      // 0 until first non-idle step
    int pending_rate;     // candidate rate awaiting dwell confirmation
    double pending_since; // monotonic timestamp when candidate streak began
    int idle_frames;      // consecutive frames with 0 eligible VRR passes
    int sleeping;         // 1 when idle_frames >= MADEIRA_VRR_IDLE_FRAMES
} MadeiraVRRAutoState;

// Parse MADEIRA_VRR:
//   unset / "" / "0" / "off" / "false" -> MADEIRA_VRR_MODE_OFF (0)
//   "1" / "auto"                       -> MADEIRA_VRR_MODE_AUTO (1)
//   "2" / "balanced" / "85"            -> MADEIRA_VRR_MODE_BALANCED (2)
//   "3" / "performance" / "perf" / "75"-> MADEIRA_VRR_MODE_PERFORMANCE (3)
static inline int madeira_vrr_parse_mode(const char *env) {
    if (!env || !*env) return MADEIRA_VRR_MODE_OFF;
    if (env[0] == '0' && env[1] == '\0') return MADEIRA_VRR_MODE_OFF;
    if (env[0] == '1' && env[1] == '\0') return MADEIRA_VRR_MODE_AUTO;
    if (env[0] == '2' && env[1] == '\0') return MADEIRA_VRR_MODE_BALANCED;
    if (env[0] == '3' && env[1] == '\0') return MADEIRA_VRR_MODE_PERFORMANCE;
    if (env[0] == '8' && env[1] == '5' && env[2] == '\0') return MADEIRA_VRR_MODE_BALANCED;
    if (env[0] == '7' && env[1] == '5' && env[2] == '\0') return MADEIRA_VRR_MODE_PERFORMANCE;
    if ((env[0] == 'a' || env[0] == 'A') && (env[1] == 'u' || env[1] == 'U') &&
        (env[2] == 't' || env[2] == 'T') && (env[3] == 'o' || env[3] == 'O') &&
        env[4] == '\0') {
        return MADEIRA_VRR_MODE_AUTO;
    }
    if ((env[0] == 'b' || env[0] == 'B') && (env[1] == 'a' || env[1] == 'A') &&
        (env[2] == 'l' || env[2] == 'L') && (env[3] == 'a' || env[3] == 'A') &&
        (env[4] == 'n' || env[4] == 'N') && (env[5] == 'c' || env[5] == 'C') &&
        (env[6] == 'e' || env[6] == 'E') && (env[7] == 'd' || env[7] == 'D') &&
        env[8] == '\0') {
        return MADEIRA_VRR_MODE_BALANCED;
    }
    if ((env[0] == 'p' || env[0] == 'P') && (env[1] == 'e' || env[1] == 'E') &&
        (env[2] == 'r' || env[2] == 'R') && (env[3] == 'f' || env[3] == 'F') &&
        (env[4] == '\0' ||
         ((env[4] == 'o' || env[4] == 'O') && (env[5] == 'r' || env[5] == 'R') &&
          (env[6] == 'm' || env[6] == 'M') && (env[7] == 'a' || env[7] == 'A') &&
          (env[8] == 'n' || env[8] == 'N') && (env[9] == 'c' || env[9] == 'C') &&
          (env[10] == 'e' || env[10] == 'E') && env[11] == '\0'))) {
        return MADEIRA_VRR_MODE_PERFORMANCE;
    }
    return MADEIRA_VRR_MODE_OFF;
}

// NSProcessInfoThermalState values: 0=nominal, 1=fair, 2=serious, 3=critical.
static inline int madeira_vrr_thermal_cap(int thermal_state) {
    if (thermal_state >= 3) return 75;
    if (thermal_state == 2) return 85;
    return 100;
}

// Build 130: Smart Auto VRR GPU-load & thermal hysteresis controller.
// Thresholds are intentionally staggered against Build 129 FrameGen (85%/75%, 1.0 s)
// so both controllers cooperate without oscillating:
//   GPU <= 75%          -> 100% (1.00x, zero Resolve overhead)
//   75% < GPU <= 88%    -> 85%  (0.85x; exit back to 100% at < 70%)
//   GPU > 88%           -> 75%  (0.75x; exit back to 85% at < 80%, or 100% at < 70%)
//   dwell_sec (1.5 s)   -> continuous confirmation before switching
//   thermal serious     -> hard cap <= 85%
//   thermal critical    -> hard cap <= 75%
//   60+ idle frames     -> sleep cleanly at 100% until an eligible 3D pass returns
static inline int madeira_vrr_auto_step(
    MadeiraVRRAutoState *st, double gpu_pct, int thermal_state,
    int had_eligible_pass, double now, double dwell_sec) {
    if (!st) return 100;

    if (had_eligible_pass) {
        st->idle_frames = 0;
        st->sleeping = 0;
    } else {
        if (st->idle_frames < MADEIRA_VRR_IDLE_FRAMES) st->idle_frames++;
        if (st->idle_frames >= MADEIRA_VRR_IDLE_FRAMES) {
            st->sleeping = 1;
            st->rate_pct = 100;
            st->pending_rate = 100;
            st->pending_since = 0.0;
            return 100;
        }
    }

    int max_rate = madeira_vrr_thermal_cap(thermal_state);
    int gpu_valid = (gpu_pct >= 0.0 && isfinite(gpu_pct));

    if (!st->initialized) {
        int init_rate = 100;
        if (gpu_valid) {
            if (gpu_pct > 88.0) init_rate = 75;
            else if (gpu_pct > 75.0) init_rate = 85;
        }
        if (init_rate > max_rate) init_rate = max_rate;
        st->rate_pct = init_rate;
        st->initialized = 1;
        st->pending_rate = init_rate;
        st->pending_since = 0.0;
        return init_rate;
    }

    // Hard thermal ceiling clamps downward immediately when thermal escalates.
    if (st->rate_pct > max_rate) {
        st->rate_pct = max_rate;
        st->pending_rate = max_rate;
        st->pending_since = 0.0;
    }

    int cur = st->rate_pct;
    if (cur != 100 && cur != 85 && cur != 75) cur = 100;

    int want = cur;
    if (gpu_valid) {
        if (cur == 100) {
            if (gpu_pct > 88.0) want = 75;
            else if (gpu_pct > 75.0) want = 85;
            else want = 100;
        } else if (cur == 85) {
            if (gpu_pct > 88.0) want = 75;
            else if (gpu_pct < 70.0) want = 100;
            else want = 85;
        } else { // cur == 75
            if (gpu_pct < 70.0) want = 100;
            else if (gpu_pct < 80.0) want = 85;
            else want = 75;
        }
    }
    if (want > max_rate) want = max_rate;

    if (want == cur) {
        st->pending_rate = cur;
        st->pending_since = 0.0;
        return cur;
    }
    if (dwell_sec <= 0.0) {
        st->rate_pct = want;
        st->pending_rate = want;
        st->pending_since = 0.0;
        return want;
    }
    if (want != st->pending_rate || st->pending_since <= 0.0 || now < st->pending_since) {
        st->pending_rate = want;
        st->pending_since = now;
        return cur;
    }
    if (now - st->pending_since >= dwell_sec) {
        st->rate_pct = want;
        st->pending_rate = want;
        st->pending_since = 0.0;
        return want;
    }
    return cur;
}

typedef struct {
    int mode;          // MADEIRA_VRR_MODE_* (0=Off, 1=Auto, 2=Balanced 85%, 3=Performance 75%)
    int rate_pct;      // Active rasterization rate: 100, 85, or 75
    int sleeping;      // 1 if Smart Auto is sleeping due to 2D/idle (0 eligible passes)
    int active_passes; // Eligible VRR render passes in last presented frame
    int supported;     // 1 if Metal device supports MTLRasterizationRateMap
} MadeiraVRRHUDStatus;

typedef struct {
    uint64_t total_passes;
    uint64_t total_depth_resolves;
    uint64_t total_skipped;
    uint64_t skip_counts[MADEIRA_VRR_SKIP_COUNT];
    uint64_t present_frames;
    int saw_present;
    int sleeping;
} MadeiraVRRStats;

#ifdef __cplusplus
extern "C" {
#endif
void madeira_vrr_set_live_mode(int mode);
int madeira_vrr_refresh_launch_mode(void);
void madeira_vrr_begin_diagnostics(void);
int madeira_vrr_active_rate_pct(void);
void madeira_vrr_hud_status(MadeiraVRRHUDStatus *out);
void madeira_vrr_get_stats(MadeiraVRRStats *out);
const char *madeira_vrr_skip_reason_name(int reason);
int madeira_vrr_is_supported(void);
void madeira_vrr_reset_session(void);
void madeira_vrr_release_memory(void);
void madeira_vrr_on_memory_warning(void);
const char *madeira_vrr_msl_source(void);
#ifdef MADEIRA_VRR_HOST_TEST
typedef struct {
    double ema, raw;
    int valid, symbols, request, sleeping;
    const char *reason;
} MadeiraVRRMeterTest;
void madeira_vrr_test_step(double now, MadeiraVRRMeterTest *out);
#endif
#ifdef __OBJC__
#import <Metal/Metal.h>
int madeira_vrr_prepare_render_pass(id<MTLCommandBuffer> cb,
                                    MTLRenderPassDescriptor *desc,
                                    void *out_token_buf,
                                    size_t token_cap);
void madeira_vrr_register_encoder(id<MTLRenderCommandEncoder> enc,
                                  id<MTLCommandBuffer> cb,
                                  const void *token_buf);
void madeira_vrr_note_store_actions(id<MTLRenderCommandEncoder> enc,
                                    const uint8_t color_actions[8],
                                    uint8_t depth_action);
void madeira_vrr_after_end_encoding(id<MTLCommandEncoder> enc);
void madeira_vrr_on_commit(id<MTLCommandBuffer> cb);
void madeira_vrr_on_present(id<MTLCommandBuffer> cb);
#endif
#ifdef __cplusplus
}
#endif
