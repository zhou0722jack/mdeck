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
int madeira_fg_hook_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                            int vsync_mode, int panel_hz);
#endif
#ifdef __cplusplus
}
#endif
