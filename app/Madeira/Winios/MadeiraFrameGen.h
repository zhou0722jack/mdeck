// Shared frame generation for DXMT and OpenGL. The pacing helper is pure C.
#pragma once
#include <math.h>
#include <stdint.h>

typedef struct {
    double ema_dt, target_dt, t_gen, t_real;
    int bypass; // 0 generate, 1 near panel rate, 2 stall, 3 cap exceeds panel
} MadeiraFGPacing;

enum {
    MADEIRA_FG_PACE_OFF = 0,
    MADEIRA_FG_PACE_ON = 1,
    MADEIRA_FG_PACE_THERMAL = 2, // default: off in nominal/fair, on in serious/critical
};

// Parse MADEIRA_FRAMEGEN_ADAPTIVE_PACE:
//   unset / "" / "auto" / "thermal" -> MADEIRA_FG_PACE_THERMAL (default)
//   "0" / "off" / "false"           -> MADEIRA_FG_PACE_OFF
//   "1" / "on" / "true" / non-zero  -> MADEIRA_FG_PACE_ON
static inline int madeira_fg_adaptive_pace_mode(const char *env) {
    if (!env || !*env) return MADEIRA_FG_PACE_THERMAL;
    if ((env[0] == '0' && env[1] == '\0') ||
        ((env[0] == 'o' || env[0] == 'O') && (env[1] == 'f' || env[1] == 'F') &&
         (env[2] == 'f' || env[2] == 'F') && env[3] == '\0') ||
        ((env[0] == 'f' || env[0] == 'F') && (env[1] == 'a' || env[1] == 'A') &&
         (env[2] == 'l' || env[2] == 'L') && (env[3] == 's' || env[3] == 'S') &&
         (env[4] == 'e' || env[4] == 'E') && env[5] == '\0')) {
        return MADEIRA_FG_PACE_OFF;
    }
    if (((env[0] == 'a' || env[0] == 'A') && (env[1] == 'u' || env[1] == 'U') &&
         (env[2] == 't' || env[2] == 'T') && (env[3] == 'o' || env[3] == 'O') &&
         env[4] == '\0') ||
        ((env[0] == 't' || env[0] == 'T') && (env[1] == 'h' || env[1] == 'H') &&
         (env[2] == 'e' || env[2] == 'E') && (env[3] == 'r' || env[3] == 'R') &&
         (env[4] == 'm' || env[4] == 'M') && (env[5] == 'a' || env[5] == 'A') &&
         (env[6] == 'l' || env[6] == 'L') && env[7] == '\0')) {
        return MADEIRA_FG_PACE_THERMAL;
    }
    return MADEIRA_FG_PACE_ON;
}

// NSProcessInfoThermalState values: 0=nominal, 1=fair, 2=serious, 3=critical.
static inline int madeira_fg_adaptive_pace_active(int mode, int thermal_state) {
    if (mode == MADEIRA_FG_PACE_OFF) return 0;
    if (mode == MADEIRA_FG_PACE_ON) return 1;
    return thermal_state >= 2;
}

// At sub-58 FPS omit only a second, late interpolation of the same real pair.
// High display GPU cost also suppresses a redundant second interpolation.
static inline int madeira_fg_adaptive_skip_synth(
    int enabled, double ema_dt, double display_gpu_ms, unsigned synth_count, double t) {
    return enabled && synth_count >= 1 && ema_dt > 1.0 / 58.0 &&
        t > 0.06 && t < 0.94 && (t > 0.72 || display_gpu_ms > 0.5);
}

// Called on the display thread. A continuous 1.5-second streak is required
// in each direction; deadband or a bad sample cancels the pending change.
static inline int madeira_fg_adaptive_refresh(
    int enabled, int panel, int current, double ema_dt, double now, double *since) {
    if (!enabled || panel != 120) { *since = 0; return panel; }
    if (current != 80) current = 120;
    double fps = ema_dt > 0 ? 1.0 / ema_dt : 0;
    int change = fps > 0 && ((current == 120 && fps < 46) || (current == 80 && fps >= 54));
    if (!change) { *since = 0; return current; }
    if (*since <= 0 || now < *since) *since = now;
    if (now - *since < 1.5) return current;
    *since = 0;
    return current == 120 ? 80 : 120;
}

// Enter fps: 90% of panel, capped at 100 fps. Exit fps: 80% of panel, capped at
// 94 fps. Above about 100 real FPS optical flow adds little smoothness but takes
// GPU time from the game, so a 120 Hz panel stops it at 100 fps instead of 108.
static inline double madeira_fg_adaptive_bypass_enter_fps(int panel) {
    double p = (double)((panel >= 30 && panel <= 240) ? panel : 60);
    return p * 0.90 < 100.0 ? p * 0.90 : 100.0;
}
static inline double madeira_fg_adaptive_bypass_exit_fps(int panel) {
    double p = (double)((panel >= 30 && panel <= 240) ? panel : 60);
    return p * 0.80 < 94.0 ? p * 0.80 : 94.0;
}

// Thirty fast input frames enter bypass; a slower input immediately restores
// optical flow. Between the two thresholds the current state holds.
static inline int madeira_fg_adaptive_high_fps_bypass(
    double ema_dt, int panel, int was_bypass, int *streak) {
    if (ema_dt <= 0.0 || ema_dt > 1.0 / madeira_fg_adaptive_bypass_exit_fps(panel)) {
        *streak = 0;
        return 0;
    }
    if (ema_dt < 1.0 / madeira_fg_adaptive_bypass_enter_fps(panel)) {
        if (*streak < 30) ++*streak;
        return was_bypass || *streak >= 30;
    }
    if (!was_bypass) *streak = 0;
    return was_bypass;
}

static inline MadeiraFGPacing madeira_fg_pacing_v2(double gap, double extra_wait, double ema,
                                                   double now, double last_real, int mode, int panel) {
    MadeiraFGPacing p = {0};
    panel = panel >= 30 && panel <= 240 ? panel : 60;
    double cap = mode == 3 ? 1.0 / 30 : mode == 4 ? 1.0 / 40 : mode == 1 ? 1.0 / 60 : 0;
    double wait = fmax(0.0, extra_wait);
    double work_gap = gap > 0 ? fmax(0.001, gap - wait) : 0.0;
    double base_dt = cap > 0 ? cap : (1.0 / fmin((double)panel * 0.5, 60.0));
    if (work_gap > 0 && work_gap <= 0.055) {
        double sample = wait > 0.002 ? fmax(work_gap, base_dt) : work_gap;
        if (ema > 0) {
            double alpha = wait > 0.002 ? 0.12 : (sample < ema ? 0.30 : 0.12);
            p.ema_dt = ema * (1.0 - alpha) + sample * alpha;
        } else {
            p.ema_dt = sample;
        }
    } else {
        p.ema_dt = ema;
    }
    if (work_gap > 0.055 || gap > 0.12 || (p.ema_dt > 0.045 && gap > 0)) p.bypass = 2;
    else if (cap > 0 && cap * 0.5 < 1.0 / (panel * 1.08)) p.bypass = 3;
    else if (cap == 0 && p.ema_dt > 0 && p.ema_dt < 1.0 / (panel * 0.78)) p.bypass = 1;
    p.target_dt = cap > 0 ? fmax(cap, p.ema_dt) : p.ema_dt;
    if (p.target_dt <= 0) p.target_dt = 1.0 / 30.0;
    double half = p.target_dt * 0.5;
    double max_half = cap > 0 ? cap * 0.52 : 0.018;
    if (half > max_half) half = max_half;
    if (wait > 0.002) {
        half *= fmax(0.25, 1.0 - wait / fmax(p.target_dt, 0.008));
        p.t_gen = now;
    } else {
        p.t_gen = (last_real > 0 && last_real + half > now) ? fmin(last_real + half, now + half) : now;
    }
    p.t_real = p.t_gen + half;
    return p;
}

static inline MadeiraFGPacing madeira_fg_pacing(double gap, double ema, double now,
                                                double last_real, int mode, int panel) {
    return madeira_fg_pacing_v2(gap, 0.0, ema, now, last_real, mode, panel);
}

typedef struct {
    double t_gen;
    double t_real;
    double est_gpu_end;
} MadeiraFGDecoupledTimes;

// Computes monotonic presentation timestamps for the decoupled 1-drawable-per-CB
// path so Gen(N) and Real(N) land on consecutive panel VSyncs (up to 120 Hz)
// without coalescing or holding 2 drawables in one command buffer.
static inline MadeiraFGDecoupledTimes madeira_fg_decoupled_times(
    double now, double target_dt, double pacing_t_gen, double pacing_t_real,
    double gpu_ema, double actual_gpu_end, double prev_est_gpu_end,
    double prev_real_sched, int mode, int panel) {
    MadeiraFGDecoupledTimes r;
    panel = panel >= 30 && panel <= 240 ? panel : 60;
    double vsync = 1.0 / (double)panel;
    double min_step = vsync * 0.88;
    double cap = mode == 3 ? 1.0 / 30.0 : mode == 4 ? 1.0 / 40.0 : mode == 1 ? 1.0 / 60.0 : 0.0;
    double max_half = cap > 0.0 ? cap * 0.52 : 0.018;
    double half = pacing_t_real - pacing_t_gen;
    if (!(half > 0.0)) half = target_dt * 0.5;
    if (half < min_step) half = min_step;
    if (half > max_half) half = max_half;
    double g_ema = (gpu_ema > 0.0005 && gpu_ema < 0.050) ? gpu_ema : 0.008;
    double base_end = fmax(now, actual_gpu_end);
    if (prev_est_gpu_end > base_end && prev_est_gpu_end < now + 0.030)
        base_end = prev_est_gpu_end;
    double gen_done_est = base_end + g_ema;
    double t_gen = fmax(fmax(pacing_t_gen, gen_done_est), prev_real_sched + min_step);
    if (t_gen > now + 0.036) t_gen = now + min_step;
    r.t_gen = t_gen;
    r.t_real = t_gen + half;
    r.est_gpu_end = gen_done_est;
    return r;
}

typedef struct {
    int prev_slot;
    int cur_slot;
    double t;
    double disp_time;
    double lag;
    int clamped;
} MadeiraFGAdaptiveSample;

// Selects the completed consecutive frame pair (prev_slot -> cur_slot) and
// fractional interpolation time t in [0, 1] for an independent 120 Hz display
// clock (Adaptive Frame Generation: uncapped raw FPS -> steady panel Hz).
// `sample_now` must be the current VSync timestamp (e.g. link.timestamp, NOT
// link.targetTimestamp) so `disp_time = sample_now - lag` stays bracketed
// inside [prev_ts, latest_ts] without constantly clamping to latest_ts.
// Strictly monotonic: out.disp_time >= prev_disp_time on every return path.
static inline MadeiraFGAdaptiveSample madeira_fg_adaptive_sample(
    const double *slot_ts, const int *slot_prev, const int *slot_ready, int slot_count,
    double sample_now, double ema_dt, double prev_lag, double prev_disp_time) {
    MadeiraFGAdaptiveSample out = {-1, -1, 1.0, prev_disp_time, prev_lag, 0};
    int latest = -1;
    double latest_ts = -1.0;
    for (int i = 0; i < slot_count; i++) {
        if (slot_ready[i] && slot_ts[i] > latest_ts) {
            latest_ts = slot_ts[i];
            latest = i;
        }
    }
    if (latest < 0) return out;

    double dt = (ema_dt > 0.004 && ema_dt < 0.060) ? ema_dt : (1.0 / 60.0);
    double want_lag = fmin(0.045, fmax(0.011, dt * 1.25));
    double lag;
    if (prev_lag > 0.0) {
        double alpha = want_lag < prev_lag ? 0.12 : 0.08;
        lag = prev_lag * (1.0 - alpha) + want_lag * alpha;
    } else {
        lag = want_lag;
    }
    double disp_t = sample_now - lag;
    if (prev_disp_time > 0.0 && disp_t < prev_disp_time) disp_t = prev_disp_time;
    if (latest_ts - disp_t > 0.085) {
        double catchup = latest_ts - lag;
        if (catchup > disp_t) disp_t = catchup;
    }
    if (prev_disp_time > 0.0 && disp_t < prev_disp_time) disp_t = prev_disp_time;

    int best_cur = -1, best_prev = -1;
    double best_t = 1.0, best_t1 = -1.0;
    for (int i = 0; i < slot_count; i++) {
        if (!slot_ready[i]) continue;
        int p = slot_prev[i];
        if (p < 0 || p >= slot_count || p == i || !slot_ready[p]) continue;
        double t0 = slot_ts[p], t1 = slot_ts[i];
        double span = t1 - t0;
        if (span <= 0.0005 || span > 0.080) continue;
        if (disp_t >= t0 && disp_t <= t1 && t1 > best_t1) {
            best_cur = i;
            best_prev = p;
            best_t = (disp_t - t0) / span;
            best_t1 = t1;
        }
    }
    if (best_cur >= 0) {
        out.prev_slot = best_prev;
        out.cur_slot = best_cur;
        out.t = fmin(1.0, fmax(0.0, best_t));
        out.disp_time = disp_t;
        out.lag = lag;
        out.clamped = 0;
        return out;
    }
    if (disp_t >= latest_ts) {
        out.prev_slot = latest;
        out.cur_slot = latest;
        out.t = 1.0;
        out.disp_time = (prev_disp_time > latest_ts) ? prev_disp_time : latest_ts;
        out.lag = lag;
        out.clamped = 1;
        return out;
    }
    // Gap fallback (e.g. right after a >80 ms stall or first frame): advance
    // forward to the earliest ready frame >= disp_t; NEVER jump backwards.
    int next_slot = -1;
    double next_ts = 1e30;
    for (int i = 0; i < slot_count; i++) {
        if (slot_ready[i] && slot_ts[i] >= disp_t && slot_ts[i] < next_ts) {
            next_ts = slot_ts[i];
            next_slot = i;
        }
    }
    if (next_slot < 0) {
        next_slot = latest;
        next_ts = latest_ts;
    }
    out.prev_slot = next_slot;
    out.cur_slot = next_slot;
    out.t = 1.0;
    out.disp_time = (prev_disp_time > next_ts) ? prev_disp_time : next_ts;
    out.lag = lag;
    out.clamped = 0;
    return out;
}

// Build 132: Adaptive 120 Hz display in-flight ceiling, post-wait re-sampling,
// and DisplayLink -> presentQueue coalescing scheduler.
// CAMetalLayer provides 3 drawables (1 scanning out on screen, up to 2 in flight):
// allowing up to 2 in-flight display CBs lets tick N+1 encode while tick N finishes
// behind an 11-15 ms game CB without queueing 3 CBs or starving the game queue.
enum {
    MADEIRA_FG_DISP_INFLIGHT_MIN = 1,
    MADEIRA_FG_DISP_INFLIGHT_DEFAULT = 2,
    MADEIRA_FG_DISP_INFLIGHT_MAX = 2,
};

// Parse MADEIRA_FRAMEGEN_DISP_INFLIGHT (1..2, default 2).
static inline int madeira_fg_disp_inflight_limit(const char *env) {
    if (!env || !*env) return MADEIRA_FG_DISP_INFLIGHT_DEFAULT;
    while (*env == ' ' || *env == '\t') env++;
    if (!*env) return MADEIRA_FG_DISP_INFLIGHT_DEFAULT;
    int neg = 0;
    if (*env == '-') { neg = 1; env++; }
    else if (*env == '+') { env++; }
    if (*env < '0' || *env > '9') return MADEIRA_FG_DISP_INFLIGHT_DEFAULT;
    long v = 0;
    while (*env >= '0' && *env <= '9') {
        if (v < 1000) v = v * 10 + (*env - '0');
        env++;
    }
    while (*env == ' ' || *env == '\t') env++;
    if (*env != '\0') return MADEIRA_FG_DISP_INFLIGHT_DEFAULT;
    if (neg) v = -v;
    if (v < MADEIRA_FG_DISP_INFLIGHT_MIN) return MADEIRA_FG_DISP_INFLIGHT_MIN;
    if (v > MADEIRA_FG_DISP_INFLIGHT_MAX) return MADEIRA_FG_DISP_INFLIGHT_MAX;
    return (int)v;
}

// Computes the fresh adaptive sampling timestamp after realNextDrawable() returns.
// - Fast acquire (<= 2 ms) with no newer DisplayLink tick: preserves the exact
//   VSync-anchored `sample_now` (zero jitter; deterministic in synthetic tests).
// - Blocked acquire (> 2 ms) or a newer DisplayLink tick that arrived during the
//   wait: advances to the fresh timestamp (snapping to `latest_tick_ts` when within
//   2 ms of `sample_now + clamped_wait` so presentation stays locked to 120 Hz VSync).
static inline double madeira_fg_adaptive_resample_time(
    double sample_now, double wait_sec, double latest_tick_ts) {
    if (!isfinite(sample_now)) return sample_now;
    double w = (isfinite(wait_sec) && wait_sec > 0.0) ? fmin(wait_sec, 0.050) : 0.0;
    int has_newer_tick = (isfinite(latest_tick_ts) &&
                          latest_tick_ts > sample_now + 1e-6 &&
                          (latest_tick_ts - sample_now) < 0.050);
    if (w <= 0.002 && !has_newer_tick) return sample_now;
    double advanced = sample_now + w;
    if (has_newer_tick) {
        if (fabs(advanced - latest_tick_ts) <= 0.002 || latest_tick_ts > advanced) {
            return latest_tick_ts;
        }
    }
    return advanced;
}

enum {
    MADEIRA_FG_TICK_DROP_INFLIGHT = 0, // GPU queue full (>= max_inflight)
    MADEIRA_FG_TICK_DISPATCH = 1,      // Start presentQueue drain loop now
    MADEIRA_FG_TICK_COALESCED = 2,     // Worker is encoding; queued 1-slot pending tick
    MADEIRA_FG_TICK_WAIT_REFRESH = 3,  // Worker blocked in realNextDrawable; will re-sample fresh
    MADEIRA_FG_TICK_OVERWRITTEN = 4,   // Replaced an already-pending coalesced tick (busy)
};

typedef struct {
    int running;          // 1 while presentQueue drain loop is active
    int in_next_drawable; // 1 while presentQueue is blocked inside realNextDrawable()
    int has_pending;      // 1 if a coalesced follow-up tick is waiting
    double pending_ts;    // sampleNow for the coalesced follow-up tick
    double last_tick_ts;  // latest DisplayLink timestamp observed (for post-wait re-sampling)
} MadeiraFGTickSched;

static inline int madeira_fg_tick_sched_arrive(
    MadeiraFGTickSched *sc, double sample_now, int gpu_in_flight, int max_inflight) {
    if (!sc) return MADEIRA_FG_TICK_DROP_INFLIGHT;
    if (max_inflight < MADEIRA_FG_DISP_INFLIGHT_MIN) max_inflight = MADEIRA_FG_DISP_INFLIGHT_MIN;
    if (max_inflight > MADEIRA_FG_DISP_INFLIGHT_MAX) max_inflight = MADEIRA_FG_DISP_INFLIGHT_MAX;
    if (isfinite(sample_now) && sample_now > sc->last_tick_ts) {
        sc->last_tick_ts = sample_now;
    }
    if (gpu_in_flight >= max_inflight) {
        return MADEIRA_FG_TICK_DROP_INFLIGHT;
    }
    if (!sc->running) {
        sc->running = 1;
        sc->has_pending = 0;
        return MADEIRA_FG_TICK_DISPATCH;
    }
    if (sc->in_next_drawable) {
        return MADEIRA_FG_TICK_WAIT_REFRESH;
    }
    int overwritten = sc->has_pending;
    sc->has_pending = 1;
    sc->pending_ts = sample_now;
    return overwritten ? MADEIRA_FG_TICK_OVERWRITTEN : MADEIRA_FG_TICK_COALESCED;
}

static inline void madeira_fg_tick_sched_enter_next_drawable(MadeiraFGTickSched *sc) {
    if (sc) sc->in_next_drawable = 1;
}

static inline double madeira_fg_tick_sched_leave_next_drawable(MadeiraFGTickSched *sc) {
    if (!sc) return 0.0;
    sc->in_next_drawable = 0;
    return sc->last_tick_ts;
}

// Called on presentQueue after renderAdaptiveTick() returns.
// Returns 1 to run another iteration with *out_sample_now, 0 to stop cleanly,
// or -1 if the pending tick was dropped because gpu_in_flight >= max_inflight.
static inline int madeira_fg_tick_sched_next(
    MadeiraFGTickSched *sc, int active, int gpu_in_flight, int max_inflight,
    double *out_sample_now) {
    if (!sc) return 0;
    if (max_inflight < MADEIRA_FG_DISP_INFLIGHT_MIN) max_inflight = MADEIRA_FG_DISP_INFLIGHT_MIN;
    if (max_inflight > MADEIRA_FG_DISP_INFLIGHT_MAX) max_inflight = MADEIRA_FG_DISP_INFLIGHT_MAX;
    if (!sc->has_pending) {
        sc->running = 0;
        return 0;
    }
    sc->has_pending = 0;
    if (!active) {
        sc->running = 0;
        return 0;
    }
    if (gpu_in_flight >= max_inflight) {
        sc->running = 0;
        return -1;
    }
    if (out_sample_now) *out_sample_now = sc->pending_ts;
    return 1;
}

// Build 129: Smart Auto Frame Generation (Mode 5, MADEIRA_FRAMEGEN=5 / "auto").
// Automatically picks the interpolation engine from raw FPS and GPU load:
//   raw FPS <= 60 Hz                 -> MetalFX 2x midpoint (MTLFXFrameInterpolator)
//   60 < raw FPS <= 100 Hz, GPU <=80 -> GPU Optical Flow Adaptive 120 Hz
//   60 < raw FPS <= 100 Hz, GPU > 80 -> AI Adaptive 120 Hz (ANE)
//   raw FPS > 110 Hz                 -> Bypass (no interpolation)
// Hysteresis: +/-5 FPS around 60 Hz (exit >65, enter <55), 100..110 Hz deadband
// for bypass (enter >110, exit <=100), +/-5% GPU load around 80% (enter AI >85%,
// exit AI <75%), plus dwell confirmation to prevent short-spike flapping.
enum {
    MADEIRA_FG_AUTO_METALFX = 0,
    MADEIRA_FG_AUTO_OPTICAL_FLOW = 1,
    MADEIRA_FG_AUTO_AI = 2,
    MADEIRA_FG_AUTO_BYPASS = 3,
};

typedef struct {
    int submode;         // active MADEIRA_FG_AUTO_*
    int initialized;     // 0 until first valid FPS sample
    int pending_submode; // candidate submode awaiting dwell confirmation
    double pending_since;// timestamp when candidate streak began
} MadeiraFGAutoState;

static inline const char *madeira_fg_auto_submode_name(int submode) {
    switch (submode) {
    case MADEIRA_FG_AUTO_METALFX: return "mfx";
    case MADEIRA_FG_AUTO_OPTICAL_FLOW: return "of";
    case MADEIRA_FG_AUTO_AI: return "ai";
    case MADEIRA_FG_AUTO_BYPASS: return "off";
    default: return "unknown";
    }
}

static inline int madeira_fg_auto_step(
    MadeiraFGAutoState *st, double raw_fps, double gpu_pct, double now,
    int has_metalfx, int has_ai, double dwell_sec) {
    if (!st) return MADEIRA_FG_AUTO_OPTICAL_FLOW;
    if (!(raw_fps > 1.0) || !isfinite(raw_fps)) {
        return st->initialized ? st->submode : MADEIRA_FG_AUTO_OPTICAL_FLOW;
    }
    int gpu_valid = (gpu_pct >= 0.0 && isfinite(gpu_pct));
    int mid_mode = (gpu_valid && gpu_pct > 80.0 && has_ai)
        ? MADEIRA_FG_AUTO_AI : MADEIRA_FG_AUTO_OPTICAL_FLOW;
    int low_mode = has_metalfx ? MADEIRA_FG_AUTO_METALFX : MADEIRA_FG_AUTO_OPTICAL_FLOW;

    if (!st->initialized) {
        int init_mode;
        if (raw_fps > 110.0) init_mode = MADEIRA_FG_AUTO_BYPASS;
        else if (raw_fps <= 60.0) init_mode = low_mode;
        else init_mode = mid_mode;
        st->submode = init_mode;
        st->initialized = 1;
        st->pending_submode = init_mode;
        st->pending_since = 0.0;
        return init_mode;
    }

    int cur = st->submode;
    // Capability fallback takes effect immediately (e.g. ANE session unavailable).
    if (cur == MADEIRA_FG_AUTO_METALFX && !has_metalfx) {
        st->submode = MADEIRA_FG_AUTO_OPTICAL_FLOW;
        st->pending_submode = st->submode;
        st->pending_since = 0.0;
        return st->submode;
    }
    if (cur == MADEIRA_FG_AUTO_AI && !has_ai) {
        st->submode = MADEIRA_FG_AUTO_OPTICAL_FLOW;
        st->pending_submode = st->submode;
        st->pending_since = 0.0;
        return st->submode;
    }

    int want = cur;
    if (cur == MADEIRA_FG_AUTO_METALFX) {
        if (raw_fps > 110.0) want = MADEIRA_FG_AUTO_BYPASS;
        else if (raw_fps > 65.0) want = mid_mode;
    } else if (cur == MADEIRA_FG_AUTO_OPTICAL_FLOW) {
        if (raw_fps > 110.0) want = MADEIRA_FG_AUTO_BYPASS;
        else if (raw_fps < 55.0) want = low_mode;
        else if (gpu_valid && gpu_pct > 85.0 && has_ai) want = MADEIRA_FG_AUTO_AI;
    } else if (cur == MADEIRA_FG_AUTO_AI) {
        if (raw_fps > 110.0) want = MADEIRA_FG_AUTO_BYPASS;
        else if (raw_fps < 55.0) want = low_mode;
        else if (gpu_valid && gpu_pct < 75.0) want = MADEIRA_FG_AUTO_OPTICAL_FLOW;
    } else { // MADEIRA_FG_AUTO_BYPASS
        if (raw_fps < 55.0) want = low_mode;
        else if (raw_fps <= 100.0) want = mid_mode;
    }

    if (want == cur) {
        st->pending_submode = cur;
        st->pending_since = 0.0;
        return cur;
    }
    if (dwell_sec <= 0.0) {
        st->submode = want;
        st->pending_submode = want;
        st->pending_since = 0.0;
        return want;
    }
    if (want != st->pending_submode || st->pending_since <= 0.0 || now < st->pending_since) {
        st->pending_submode = want;
        st->pending_since = now;
        return cur;
    }
    if (now - st->pending_since >= dwell_sec) {
        st->submode = want;
        st->pending_submode = want;
        st->pending_since = 0.0;
        return want;
    }
    return cur;
}

// Build 131: Performance HUD telemetry for raw vs post-FG output FPS and active engine.
enum {
    MADEIRA_FG_ENGINE_OFF = 0,
    MADEIRA_FG_ENGINE_METALFX_2X = 1,
    MADEIRA_FG_ENGINE_OPTICAL_FLOW = 2,
    MADEIRA_FG_ENGINE_AI_2X = 3,
    MADEIRA_FG_ENGINE_AI_ADAPTIVE = 4,
    MADEIRA_FG_ENGINE_BYPASS = 5,
};

typedef struct {
    uint64_t hijacked_raw; // Game presents taken over by FrameGen (caller skipped direct present)
    uint64_t presented;    // Drawables actually presented to CAMetalLayer by FrameGen (real + synth)
    uint64_t generated;    // Synthesized/interpolated drawables presented by FrameGen
    int requested_mode;    // 0=Off, 1=MFX 2x, 2=Adaptive OF, 3=AI 2x, 4=AI Adaptive, 5=Smart Auto
    int active_engine;     // MADEIRA_FG_ENGINE_* currently executing
    int auto_submode;      // Mode 5 submode (0=MFX, 1=OF, 2=AI, 3=Bypass), else -1
} MadeiraFGHUDStats;

typedef struct {
    double raw_fps;
    double output_fps;
    double generated_fps;
} MadeiraFGHUDRates;

static inline MadeiraFGHUDRates madeira_fg_compute_hud_rates(
    uint64_t raw_delta, uint64_t hijacked_delta,
    uint64_t fg_presented_delta, uint64_t fg_generated_delta,
    double dt_sec) {
    MadeiraFGHUDRates r = {0.0, 0.0, 0.0};
    if (!(dt_sec > 0.0001) || !isfinite(dt_sec)) return r;
    uint64_t direct_real = raw_delta >= hijacked_delta ? (raw_delta - hijacked_delta) : 0;
    uint64_t total_out = direct_real + fg_presented_delta;
    r.raw_fps = (double)raw_delta / dt_sec;
    r.output_fps = (double)total_out / dt_sec;
    r.generated_fps = (double)fg_generated_delta / dt_sec;
    return r;
}

#ifdef __cplusplus
extern "C" {
#endif
void madeira_fg_reset_session(void);
void madeira_fg_release_memory(void);
void madeira_fg_set_vsync_mode(int mode);
void madeira_fg_on_memory_warning(void);
int madeira_fg_is_supported(void);
int madeira_fg_is_vt_supported(void);
void madeira_fg_set_live_enabled(int enabled);
void madeira_fg_set_panel_hz(int panel_hz);
void madeira_fg_set_overlay_gpu_meter(int enabled);
void madeira_fg_set_vrr_gpu_meter(int enabled);
int madeira_fg_auto_active_submode(void);
void madeira_fg_hud_stats(MadeiraFGHUDStats *out);
int madeira_fg_hook_enabled(void);
int madeira_fg_refresh_launch_mode(void);
void madeira_fg_set_vrr_gpu_meter(int enabled);
const char *madeira_fg_msl_source(void);
#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
void madeira_fg_hook_layer_props(CAMetalLayer *layer, BOOL *io_framebuffer_only);
id<CAMetalDrawable> madeira_fg_acquire_offscreen_drawable(CAMetalLayer *layer);
id<CAMetalDrawable> madeira_fg_unwrap_offscreen_if_needed(id<MTLCommandBuffer> cb,
                                                          id<CAMetalDrawable> drawable);
// Positive means handled, zero requests ordinary presentation, negative
// means encoding failed and the caller must skip this drawable.
int madeira_fg_hook_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                            int vsync_mode, int panel_hz);
int madeira_fg_should_skip_deferred_present_pass(id<MTLCommandBuffer> cb, id<MTLTexture> color0Tex);
#endif
#ifdef __cplusplus
}
#endif
