/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
// MadeiraFSR1.h — Unified spatial upscaler & scaling filters (MetalFX, AMD FSR 1.0,
// MetalFX + FSR 1.0 RCAS, Bilinear, Nearest, Area, Bicubic, Lanczos, NVIDIA NIS)
// shared across Direct3D 12, Direct3D 11, Direct3D 10, Direct3D 9 (32/64-bit),
// and OpenGL (EAGL/Zink/wined3d).

#ifndef MADEIRA_FSR1_H
#define MADEIRA_FSR1_H

#include <stdint.h>

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

/// Resets per-session upscaler state when a game session ends.
void madeira_fsr_reset_session(void);

/// Computes the upscaled drawable dimensions for an active upscale factor
/// (`MADEIRA_UPSCALE_FACTOR >= 1.1`) and input size (`in_w >= 320 && in_h >= 200`).
/// Outputs even dimensions capped at 4096 and returns 1 when upscaling is
/// active, or 0 (writing unchanged in_w/in_h) when upscaling is off.
int madeira_fsr_compute_output_size(int in_w, int in_h, int *out_w, int *out_h);

/// Returns 1 when `MADEIRA_UPSCALE_BACKEND` explicitly requests nearest-neighbor
/// filtering, else 0.
int madeira_fsr_prefers_nearest_filter(void);

/// Returns explicit hardware layer filter override from `MADEIRA_UPSCALE_BACKEND`:
/// `1` = nearest, `0` = linear, `-1` = default/other.
int madeira_fsr_explicit_filter_mode(void);

int madeira_fsr_is_upscaling_active(void);
int madeira_fsr_deferred_upscale_enabled(void);
int madeira_fsr_is_pixel_art_backend(void);

/// Build 131: Performance HUD live resolution & upscaler telemetry.
/// Called by Winios.m's madeira_frame_mark for visible presented layers.
void madeira_fsr_note_present_size(uint32_t width, uint32_t height);
/// Returns 1 when spatial upscaling ran within the last 2 seconds, else 0.
/// Backend codes: 0=Native, 1=MetalFX, 2=FSR1, 3=MetalFX+RCAS, 4=Bilinear,
/// 5=Nearest, 6=Area, 7=Bicubic, 8=Lanczos, 9=NIS.
int madeira_fsr_hud_resolution(uint32_t *in_w, uint32_t *in_h,
                               uint32_t *out_w, uint32_t *out_h,
                               int *out_backend);

#ifdef __OBJC__

/// A single-consumer handoff. Strong fields keep guest textures/fences alive
/// until FrameGen consumes the entry (or the bounded ring evicts it).
typedef struct {
    id<MTLTexture> __strong srcTex;
    id<MTLFence> __strong waitFence;
    NSUInteger inW, inH, outW, outH;
    int flipY;
} MadeiraFSRDeferredUpscale;

void madeira_fsr_defer_for_cb(id<MTLCommandBuffer> cb, id<MTLTexture> srcTex,
                             id<MTLFence> waitFence, NSUInteger inW, NSUInteger inH,
                             NSUInteger outW, NSUInteger outH, int flipY);
int madeira_fsr_take_deferred(id<MTLCommandBuffer> cb, MadeiraFSRDeferredUpscale *out);
/// Non-consuming peek used before DXMT encodes its discarded present pass.
int madeira_fsr_has_deferred(id<MTLCommandBuffer> cb);

/// The caller owns the cache and must confine it to one encoding thread.
int madeira_fsr_encode_to_output(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                                 id<MTLTexture> srcTex, id<MTLTexture> dstTex,
                                 NSUInteger inW, NSUInteger inH,
                                 NSUInteger outW, NSUInteger outH, int flipY,
                                 id<MTLFence> fence, id __strong *io_scaler_cache);
int madeira_fsr_copy_flip_y(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                            id<MTLTexture> srcTex, id<MTLTexture> dstTex,
                            id<MTLFence> fence);

/// Drop-in hook for `_MTLDevice_supportsFXSpatialScaler`. Returns 1 when either
/// native MetalFX is supported or FSR 1.0 shader compute is active.
int madeira_fsr_supports_spatial_scaler(id<MTLDevice> device);

/// Drop-in hook for `_MTLDevice_newSpatialScaler`.
/// Returns a +1 retained (`CFBridgingRetain`) scaler object so MRC callers
/// (`winemetal_unix.c`) match `[descriptor newSpatialScalerWithDevice:]`.
void *madeira_fsr_new_spatial_scaler(id<MTLDevice> device,
                                     MTLPixelFormat color_fmt,
                                     MTLPixelFormat output_fmt,
                                     NSUInteger in_w,
                                     NSUInteger in_h,
                                     NSUInteger out_w,
                                     NSUInteger out_h);

/// Drop-in hook for `_MTLCommandBuffer_encodeSpatialScale`.
/// Returns 1 if handled by `MadeiraFSR1Scaler`, 0 if `scaler` is a native
/// `MTLFXSpatialScaler` that should run its standard path.
int madeira_fsr_encode_spatial_scale(id<MTLCommandBuffer> cb,
                                     id scaler,
                                     id<MTLTexture> color,
                                     id<MTLTexture> output,
                                     id<MTLFence> fence);

/// D3D9 / generic CAMetalLayer hooks (safe no-ops when D3D11/D3D12 already runs
/// its own swapchain spatial scaler on the same layer).
void madeira_fsr_layer_set_props(CAMetalLayer *layer,
                                 id<MTLDevice> device,
                                 CGFloat *io_width,
                                 CGFloat *io_height,
                                 BOOL *io_framebuffer_only);

int madeira_fsr_layer_get_logical_size(CAMetalLayer *layer,
                                       double *out_width,
                                       double *out_height);

/// Returns an autoreleased (+0) `CAMetalDrawable` proxy when layer upscaling
/// is active, or `realDrawable` unchanged otherwise.
id madeira_fsr_wrap_next_drawable(CAMetalLayer *layer,
                                  id<CAMetalDrawable> realDrawable);

/// Encodes spatial upscaling from a proxy's offscreen guest texture into the
/// real drawable texture and returns the underlying real `CAMetalDrawable`.
/// Returns nil if output encoding failed. Never present a failed output.
id<CAMetalDrawable> madeira_fsr_unwrap_and_encode(id<MTLCommandBuffer> cb,
                                                  id drawable);

/// OpenGL (`WiniosGL.m`) presenter hook: upscales bottom-up GL IOSurface
/// `srcTex` (`in_w` x `in_h`) into top-down `dstTex` (`out_w` x `out_h`) using
/// the configured backend (FSR 1.0, MetalFX, or MetalFX + FSR RCAS).
int madeira_fsr_encode_gl(id<MTLDevice> device,
                          id<MTLCommandBuffer> cb,
                          id<MTLTexture> srcTex,
                          id<MTLTexture> dstTex,
                          int in_w,
                          int in_h,
                          int out_w,
                          int out_h,
                          id __strong *io_scaler_cache);

void madeira_fsr_release_memory(void);
void madeira_fsr_on_memory_warning(void);

#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* MADEIRA_FSR1_H */
