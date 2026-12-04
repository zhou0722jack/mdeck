/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
// MadeiraFSR1.h — Unified spatial upscaler & scaling filters (MetalFX, AMD FSR 1.0,
// MetalFX + FSR 1.0 RCAS, Bilinear, Nearest, Area, Bicubic, Lanczos, NVIDIA NIS)
// shared across Direct3D 12, Direct3D 11, Direct3D 10, Direct3D 9 (32/64-bit),
// and OpenGL (EAGL/Zink/wined3d).

#ifndef MADEIRA_FSR1_H
#define MADEIRA_FSR1_H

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

#ifdef __OBJC__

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
/// For non-proxy drawables, returns `drawable` unchanged.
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

#endif /* __OBJC__ */

#ifdef __cplusplus
}
#endif

#endif /* MADEIRA_FSR1_H */
