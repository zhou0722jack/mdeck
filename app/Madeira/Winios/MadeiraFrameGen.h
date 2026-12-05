// Shared frame generation for DXMT and OpenGL. The pacing helper is pure C.
#pragma once
#include <math.h>

typedef struct {
    double ema_dt, target_dt, t_gen, t_real;
    int bypass; // 0 generate, 1 near panel rate, 2 stall, 3 cap exceeds panel
} MadeiraFGPacing;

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

#ifdef __cplusplus
extern "C" {
#endif
void madeira_fg_reset_session(void);
void madeira_fg_release_memory(void);
int madeira_fg_is_supported(void);
void madeira_fg_set_live_enabled(int enabled);
void madeira_fg_set_panel_hz(int panel_hz);
int madeira_fg_hook_enabled(void);
const char *madeira_fg_msl_source(void);
#ifdef __OBJC__
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
void madeira_fg_hook_layer_props(CAMetalLayer *layer, BOOL *io_framebuffer_only);
id<CAMetalDrawable> madeira_fg_acquire_offscreen_drawable(CAMetalLayer *layer);
id<CAMetalDrawable> madeira_fg_unwrap_offscreen_if_needed(id<MTLCommandBuffer> cb,
                                                          id<CAMetalDrawable> drawable);
int madeira_fg_hook_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                            int vsync_mode, int panel_hz);
#endif
#ifdef __cplusplus
}
#endif
