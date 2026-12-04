// Shared frame generation for DXMT and OpenGL. The pacing helper is pure C.
#pragma once
#include <math.h>

typedef struct {
    double ema_dt, target_dt, t_gen, t_real;
    int bypass; // 0 generate, 1 near panel rate, 2 stall, 3 cap exceeds panel
} MadeiraFGPacing;

static inline MadeiraFGPacing madeira_fg_pacing(double gap, double ema, double now,
                                                double last_real, int mode, int panel) {
    MadeiraFGPacing p = {0};
    panel = panel >= 30 && panel <= 240 ? panel : 60;
    double cap = mode == 3 ? 1.0 / 30 : mode == 4 ? 1.0 / 40 : mode == 1 ? 1.0 / 60 : 0;
    p.ema_dt = gap > 0 && gap <= 1.0 / 15 ? (ema > 0 ? ema * 0.85 + gap * 0.15 : gap) : ema;
    if (gap > 1.0 / 15) p.bypass = 2;
    else if (cap > 0 && cap * 0.5 < 1.0 / (panel * 1.08)) p.bypass = 3;
    else if (cap == 0 && p.ema_dt > 0 && p.ema_dt < 1.0 / (panel * 0.78)) p.bypass = 1;
    p.target_dt = cap > 0 ? fmax(cap, p.ema_dt) : p.ema_dt;
    if (p.target_dt <= 0) p.target_dt = 1.0 / 30;
    double half = p.target_dt * 0.5;
    p.t_gen = last_real > 0 ? fmax(now, last_real + half) : now;
    if (p.t_gen > now + p.target_dt) p.t_gen = now + half;
    p.t_real = p.t_gen + half;
    return p;
}

#ifdef __cplusplus
extern "C" {
#endif
void madeira_fg_reset_session(void);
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
