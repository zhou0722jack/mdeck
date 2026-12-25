/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
// MadeiraFSR1.m — Unified Metal spatial upscaler & scaling filters:
//   1. Native Apple MetalFX Spatial (`MTLFXSpatialScaler`),
//   2. AMD FidelityFX FSR 1.0 (12-tap EASU + 5-tap RCAS) Metal 3.0 compute,
//   3. Hybrid MetalFX Spatial + AMD FSR 1.0 RCAS sharpening,
//   4. Classic & directional filters: Bilinear, Nearest Neighbor, Pixel-Area
//      Box Integration, Catmull-Rom Bicubic, Lanczos-3, and NVIDIA NIS
//      edge-aware scaling + adaptive sharpening.
//
// Hooks cleanly across:
//   - Direct3D 12 & Direct3D 11/10 (winemetal spatial scaler thunks),
//   - Direct3D 9 32/64-bit (CAMetalLayer proxy swapchain),
//   - OpenGL EAGL / Zink / OSMesa / wined3d (WiniosGL presenter).

#import "MadeiraFSR1.h"

#import <MetalFX/MetalFX.h>
#import <os/lock.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define FSR_LOG(fmt, ...) do { fprintf(stderr, "[fsr1] " fmt "\n", ##__VA_ARGS__); } while (0)

typedef NS_ENUM(NSInteger, MadeiraUpscaleBackend) {
    MadeiraUpscaleBackendMetalFX = 0,
    MadeiraUpscaleBackendFSR1 = 1,
    MadeiraUpscaleBackendMetalFXRCAS = 2,
    MadeiraUpscaleBackendBilinear = 3,
    MadeiraUpscaleBackendNearest = 4,
    MadeiraUpscaleBackendArea = 5,
    MadeiraUpscaleBackendBicubic = 6,
    MadeiraUpscaleBackendLanczos = 7,
    MadeiraUpscaleBackendNIS = 8,
};

// ---- Dynamic environment configuration ------------------------------------
// Never cached permanently in static dispatch_once state so consecutive launches
// in the same iOS process pick up per-game UI choices cleanly.

static MadeiraUpscaleBackend parse_backend_env(void) {
    const char *env = getenv("MADEIRA_UPSCALE_BACKEND");
    if (!env || !env[0]) return MadeiraUpscaleBackendMetalFX;
    if (strcmp(env, "fsr1") == 0) return MadeiraUpscaleBackendFSR1;
    if (strcmp(env, "metalfx+rcas") == 0) return MadeiraUpscaleBackendMetalFXRCAS;
    if (strcmp(env, "bilinear") == 0) return MadeiraUpscaleBackendBilinear;
    if (strcmp(env, "nearest") == 0) return MadeiraUpscaleBackendNearest;
    if (strcmp(env, "area") == 0) return MadeiraUpscaleBackendArea;
    if (strcmp(env, "bicubic") == 0) return MadeiraUpscaleBackendBicubic;
    if (strcmp(env, "lanczos") == 0) return MadeiraUpscaleBackendLanczos;
    if (strcmp(env, "nis") == 0) return MadeiraUpscaleBackendNIS;
    return MadeiraUpscaleBackendMetalFX;
}

static BOOL is_compute_only_backend(MadeiraUpscaleBackend b) {
    return b != MadeiraUpscaleBackendMetalFX && b != MadeiraUpscaleBackendMetalFXRCAS;
}

static MadeiraUpscaleBackend current_backend_for_device(id<MTLDevice> device) {
    MadeiraUpscaleBackend want = parse_backend_env();
    if (!is_compute_only_backend(want)) {
        if (!device || ![MTLFXSpatialScalerDescriptor supportsDevice:device]) {
            want = MadeiraUpscaleBackendFSR1;
        }
    }
    return want;
}

static const char *backend_name(MadeiraUpscaleBackend backend) {
    switch (backend) {
    case MadeiraUpscaleBackendFSR1: return "fsr1";
    case MadeiraUpscaleBackendMetalFXRCAS: return "metalfx+rcas";
    case MadeiraUpscaleBackendBilinear: return "bilinear";
    case MadeiraUpscaleBackendNearest: return "nearest";
    case MadeiraUpscaleBackendArea: return "area";
    case MadeiraUpscaleBackendBicubic: return "bicubic";
    case MadeiraUpscaleBackendLanczos: return "lanczos";
    case MadeiraUpscaleBackendNIS: return "nis";
    case MadeiraUpscaleBackendMetalFX: return "metalfx";
    }
    return "metalfx";
}

int madeira_fsr_explicit_filter_mode(void) {
    const char *env = getenv("MADEIRA_UPSCALE_BACKEND");
    if (!env || !env[0]) return -1;
    if (strcmp(env, "nearest") == 0) return 1;
    if (strcmp(env, "bilinear") == 0) return 0;
    return -1;
}

int madeira_fsr_prefers_nearest_filter(void) {
    return madeira_fsr_explicit_filter_mode() == 1 ? 1 : 0;
}

static double current_upscale_factor(void) {
    const char *env = getenv("MADEIRA_UPSCALE_FACTOR");
    if (!env || !env[0]) return 0.0;
    char *end = NULL;
    double v = strtod(env, &end);
    if (end == env || !isfinite(v) || v < 1.1) return 0.0;
    if (v > 2.5) v = 2.5;
    return v;
}

int madeira_fsr_is_upscaling_active(void) {
    return current_upscale_factor() >= 1.1;
}

int madeira_fsr_deferred_upscale_enabled(void) {
    const char *s = getenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE"); // Default 1: upscale after low-resolution FrameGen; 0 restores upscale before FrameGen.
    return !(s && s[0] == '0');
}

int madeira_fsr_is_pixel_art_backend(void) {
    MadeiraUpscaleBackend b = parse_backend_env();
    return (b == MadeiraUpscaleBackendNearest || b == MadeiraUpscaleBackendArea) ? 1 : 0;
}

extern int madeira_fg_hook_enabled(void) __attribute__((weak));
extern int madeira_get_vsync_locked(void) __attribute__((weak));

static BOOL should_defer_upscale(void) {
    return madeira_fsr_deferred_upscale_enabled() &&
           madeira_fg_hook_enabled && madeira_fg_hook_enabled() > 0 &&
           (!madeira_get_vsync_locked || madeira_get_vsync_locked() != 2);
}

static float current_ui_sharpness(void) {
    const char *env = getenv("MADEIRA_FSR_SHARPNESS");
    double ui = 0.8;
    if (env && env[0]) {
        char *end = NULL;
        double parsed = strtod(env, &end);
        if (end != env && isfinite(parsed)) {
            if (parsed < 0.0) parsed = 0.0;
            if (parsed > 1.0) parsed = 1.0;
            ui = parsed;
        }
    }
    return (float)ui;
}

static float current_fsr_sharpness(void) {
    // AMD FidelityFX FSR 1.0 stop mapping: stops in [0, 2], sharp = exp2(-stops).
    double stops = (1.0 - (double)current_ui_sharpness()) * 2.0;
    return (float)exp2(-stops);
}

static float current_nis_sharpness(void) {
    return current_ui_sharpness();
}

int madeira_fsr_compute_output_size(int in_w, int in_h, int *out_w, int *out_h) {
    if (out_w) *out_w = in_w;
    if (out_h) *out_h = in_h;
    if (in_w < 320 || in_h < 200) return 0;
    double factor = current_upscale_factor();
    if (factor < 1.1) return 0;

    int w = ((int)llround((double)in_w * factor) + 1) & ~1;
    int h = ((int)llround((double)in_h * factor) + 1) & ~1;
    if (w > 4096) w = 4096;
    if (h > 4096) h = 4096;
    if (w <= in_w && h <= in_h) return 0;
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    return 1;
}

// ---- Embedded Metal 3.0 shaders (AMD FidelityFX FSR 1.0 EASU + RCAS) ------

static NSString *const kFSR1ShaderSource =
// === MADEIRA_FSR1_MSL_BEGIN ===
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "\n"
     "struct FSR1EASUParams {\n"
     "    uint2 inSize;\n"
     "    uint2 outSize;\n"
     "    float2 scale;\n"
     "    uint flipY;\n"
     "    uint srcIsSRGB;\n"
     "};\n"
     "\n"
     "struct FSR1RCASParams {\n"
     "    uint2 size;\n"
     "    float sharpness;\n"
     "    uint pad;\n"
     "};\n"
     "\n"
     "struct MadeiraScaleParams {\n"
     "    uint2 inSize;\n"
     "    uint2 outSize;\n"
     "    float2 scale;\n"
     "    uint flipY;\n"
     "    uint srcIsSRGB;\n"
     "    float sharpness;\n"
     "    uint pad;\n"
     "};\n"
     "\n"
     "constant float kRCASLimit = 0.1875f;\n"
     "\n"
     "static inline float3 linear_to_srgb(float3 c) {\n"
     "    float3 x = max(c, float3(0.0f));\n"
     "    float3 lo = x * 12.92f;\n"
     "    float3 hi = 1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f;\n"
     "    return select(hi, lo, x <= 0.0031308f);\n"
     "}\n"
     "\n"
     "static inline float4 fsr_load(texture2d<float, access::read> tex,\n"
     "                              int2 coord,\n"
     "                              uint2 inSize,\n"
     "                              uint flipY,\n"
     "                              uint srcIsSRGB) {\n"
     "    int2 maxCoord = int2(inSize) - int2(1);\n"
     "    int2 c = clamp(coord, int2(0), maxCoord);\n"
     "    if (flipY != 0u) {\n"
     "        c.y = maxCoord.y - c.y;\n"
     "    }\n"
     "    float4 col = tex.read(uint2(c));\n"
     "    if (srcIsSRGB != 0u) {\n"
     "        col.rgb = linear_to_srgb(col.rgb);\n"
     "    }\n"
     "    return col;\n"
     "}\n"
     "\n"
     "static inline float fsr_luma(float3 c) {\n"
     "    return 0.5f * c.g + 0.25f * (c.r + c.b);\n"
     "}\n"
     "\n"
     "static inline void fsr_easu_set(thread float2 &dir,\n"
     "                                thread float &len,\n"
     "                                float2 pp,\n"
     "                                bool biS, bool biT, bool biU, bool biV,\n"
     "                                float lA, float lB, float lC, float lD, float lE) {\n"
     "    float w = 0.0f;\n"
     "    if (biS) w = (1.0f - pp.x) * (1.0f - pp.y);\n"
     "    if (biT) w = pp.x * (1.0f - pp.y);\n"
     "    if (biU) w = (1.0f - pp.x) * pp.y;\n"
     "    if (biV) w = pp.x * pp.y;\n"
     "\n"
     "    float dc = lD - lC;\n"
     "    float cb = lC - lB;\n"
     "    float lenX = max(abs(dc), abs(cb));\n"
     "    float dirX = lD - lB;\n"
     "    dir.x += dirX * w;\n"
     "    lenX = clamp(abs(dirX) / max(lenX, 1e-6f), 0.0f, 1.0f);\n"
     "    lenX *= lenX;\n"
     "    len += lenX * w;\n"
     "\n"
     "    float ec = lE - lC;\n"
     "    float ca = lC - lA;\n"
     "    float lenY = max(abs(ec), abs(ca));\n"
     "    float dirY = lE - lA;\n"
     "    dir.y += dirY * w;\n"
     "    lenY = clamp(abs(dirY) / max(lenY, 1e-6f), 0.0f, 1.0f);\n"
     "    lenY *= lenY;\n"
     "    len += lenY * w;\n"
     "}\n"
     "\n"
     "static inline void fsr_easu_tap(thread float3 &aC,\n"
     "                                thread float &aW,\n"
     "                                float2 off,\n"
     "                                float2 dir,\n"
     "                                float2 len,\n"
     "                                float lob,\n"
     "                                float clp,\n"
     "                                float3 c) {\n"
     "    float2 v;\n"
     "    v.x = (off.x * dir.x) + (off.y * dir.y);\n"
     "    v.y = (off.x * (-dir.y)) + (off.y * dir.x);\n"
     "    v *= len;\n"
     "    float d2 = min(dot(v, v), clp);\n"
     "    float wB = (2.0f / 5.0f) * d2 - 1.0f;\n"
     "    float wA = lob * d2 - 1.0f;\n"
     "    wB *= wB;\n"
     "    wA *= wA;\n"
     "    wB = (25.0f / 16.0f) * wB - (25.0f / 16.0f - 1.0f);\n"
     "    float w = wB * wA;\n"
     "    aC += c * w;\n"
     "    aW += w;\n"
     "}\n"
     "\n"
     "kernel void fsr1_easu(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant FSR1EASUParams &p [[buffer(0)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "\n"
     "    float2 pp = (float2(gid) + 0.5f) * p.scale - 0.5f;\n"
     "    float2 fp = floor(pp);\n"
     "    float2 sub = pp - fp;\n"
     "    int2 base = int2(fp);\n"
     "\n"
     "    float4 b = fsr_load(src, base + int2( 0, -1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 c = fsr_load(src, base + int2( 1, -1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 e = fsr_load(src, base + int2(-1,  0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 f = fsr_load(src, base + int2( 0,  0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 g = fsr_load(src, base + int2( 1,  0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 h = fsr_load(src, base + int2( 2,  0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 i = fsr_load(src, base + int2(-1,  1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 j = fsr_load(src, base + int2( 0,  1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 k = fsr_load(src, base + int2( 1,  1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 l = fsr_load(src, base + int2( 2,  1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 n = fsr_load(src, base + int2( 0,  2), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 o = fsr_load(src, base + int2( 1,  2), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "\n"
     "    float lb = fsr_luma(b.rgb), lc = fsr_luma(c.rgb);\n"
     "    float le = fsr_luma(e.rgb), lf = fsr_luma(f.rgb), lg = fsr_luma(g.rgb), lh = fsr_luma(h.rgb);\n"
     "    float li = fsr_luma(i.rgb), lj = fsr_luma(j.rgb), lk = fsr_luma(k.rgb), ll = fsr_luma(l.rgb);\n"
     "    float ln = fsr_luma(n.rgb), lo = fsr_luma(o.rgb);\n"
     "\n"
     "    float2 dir = float2(0.0f);\n"
     "    float len = 0.0f;\n"
     "    fsr_easu_set(dir, len, sub, true,  false, false, false, lb, le, lf, lg, lj);\n"
     "    fsr_easu_set(dir, len, sub, false, true,  false, false, lc, lf, lg, lh, lk);\n"
     "    fsr_easu_set(dir, len, sub, false, false, true,  false, lf, li, lj, lk, ln);\n"
     "    fsr_easu_set(dir, len, sub, false, false, false, true,  lg, lj, lk, ll, lo);\n"
     "\n"
     "    float len2 = dot(dir, dir);\n"
     "    bool zro = (len2 < (1.0f / 32768.0f));\n"
     "    dir = zro ? float2(1.0f, 0.0f) : (dir * rsqrt(len2));\n"
     "\n"
     "    len = clamp(len * 0.5f, 0.0f, 1.0f);\n"
     "    len *= len;\n"
     "    float stretch = 1.0f / max(abs(dir.x), abs(dir.y));\n"
     "    float2 len2D = float2(1.0f + (stretch - 1.0f) * len, 1.0f - 0.5f * len);\n"
     "    float lob = 0.5f + ((0.25f - 0.04f) - 0.5f) * len;\n"
     "    float clp = 1.0f / lob;\n"
     "\n"
     "    float3 aC = float3(0.0f);\n"
     "    float aW = 0.0f;\n"
     "    fsr_easu_tap(aC, aW, float2( 0.0f, -1.0f) - sub, dir, len2D, lob, clp, b.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 1.0f, -1.0f) - sub, dir, len2D, lob, clp, c.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2(-1.0f,  0.0f) - sub, dir, len2D, lob, clp, e.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 0.0f,  0.0f) - sub, dir, len2D, lob, clp, f.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 1.0f,  0.0f) - sub, dir, len2D, lob, clp, g.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 2.0f,  0.0f) - sub, dir, len2D, lob, clp, h.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2(-1.0f,  1.0f) - sub, dir, len2D, lob, clp, i.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 0.0f,  1.0f) - sub, dir, len2D, lob, clp, j.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 1.0f,  1.0f) - sub, dir, len2D, lob, clp, k.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 2.0f,  1.0f) - sub, dir, len2D, lob, clp, l.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 0.0f,  2.0f) - sub, dir, len2D, lob, clp, n.rgb);\n"
     "    fsr_easu_tap(aC, aW, float2( 1.0f,  2.0f) - sub, dir, len2D, lob, clp, o.rgb);\n"
     "\n"
     "    float3 min4 = min(min(f.rgb, g.rgb), min(j.rgb, k.rgb));\n"
     "    float3 max4 = max(max(f.rgb, g.rgb), max(j.rgb, k.rgb));\n"
     "    float3 pix = clamp(aC / max(aW, 1e-6f), min4, max4);\n"
     "\n"
     "    float alpha = mix(mix(f.a, g.a, sub.x), mix(j.a, k.a, sub.x), sub.y);\n"
     "    dst.write(float4(pix, alpha), gid);\n"
     "}\n"
     "\n"
     "kernel void fsr1_rcas(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant FSR1RCASParams &p [[buffer(0)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.size.x || gid.y >= p.size.y) return;\n"
     "\n"
     "    int2 maxCoord = int2(p.size) - int2(1);\n"
     "    int2 c = int2(gid);\n"
     "    float4 b = src.read(uint2(clamp(c + int2( 0, -1), int2(0), maxCoord)));\n"
     "    float4 d = src.read(uint2(clamp(c + int2(-1,  0), int2(0), maxCoord)));\n"
     "    float4 e = src.read(gid);\n"
     "    float4 f = src.read(uint2(clamp(c + int2( 1,  0), int2(0), maxCoord)));\n"
     "    float4 h = src.read(uint2(clamp(c + int2( 0,  1), int2(0), maxCoord)));\n"
     "\n"
     "    float3 max5 = max(e.rgb, max(max(b.rgb, h.rgb), max(d.rgb, f.rgb)));\n"
     "    float peak = max(1.0f, max(max5.r, max(max5.g, max5.b)));\n"
     "    float invPeak = 1.0f / peak;\n"
     "\n"
     "    float3 bn = max(b.rgb * invPeak, 0.0f);\n"
     "    float3 dn = max(d.rgb * invPeak, 0.0f);\n"
     "    float3 en = max(e.rgb * invPeak, 0.0f);\n"
     "    float3 fn = max(f.rgb * invPeak, 0.0f);\n"
     "    float3 hn = max(h.rgb * invPeak, 0.0f);\n"
     "\n"
     "    float lb = fsr_luma(bn), ld = fsr_luma(dn), le = fsr_luma(en), lf = fsr_luma(fn), lh = fsr_luma(hn);\n"
     "    float nz = 0.25f * (lb + ld + lf + lh) - le;\n"
     "    float mxL = max(max(max(lb, ld), max(lf, lh)), le);\n"
     "    float mnL = min(min(min(lb, ld), min(lf, lh)), le);\n"
     "    nz = clamp(abs(nz) / max(mxL - mnL, 1e-5f), 0.0f, 1.0f);\n"
     "    nz = -0.5f * nz + 1.0f;\n"
     "\n"
     "    float3 mn4 = min(min(bn, dn), min(fn, hn));\n"
     "    float3 mx4 = max(max(bn, dn), max(fn, hn));\n"
     "    float3 hitMin = min(mn4, en) / max(4.0f * mx4, 1e-5f);\n"
     "    float3 hitMax = (1.0f - max(mx4, en)) / min(4.0f * mn4 - 4.0f, -1e-5f);\n"
     "    float3 lobeRGB = max(-hitMin, hitMax);\n"
     "    float lobe = max(-kRCASLimit, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0f));\n"
     "    float w = lobe * nz * p.sharpness;\n"
     "\n"
     "    float3 sharp = ((bn + dn + fn + hn) * w + en) / max(1.0f + 4.0f * w, 1e-5f);\n"
     "    dst.write(float4(max(sharp * peak, 0.0f), e.a), gid);\n"
     "}\n"
     "\n"
     "kernel void fsr1_flip_y(texture2d<float, access::read> src [[texture(0)]],\n"
     "                        texture2d<float, access::write> dst [[texture(1)]],\n"
     "                        constant uint2 &size [[buffer(0)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= size.x || gid.y >= size.y) return;\n"
     "    float4 col = src.read(uint2(gid.x, (size.y - 1u) - gid.y));\n"
     "    dst.write(float4(col.rgb, 1.0f), gid);\n"
     "}\n"
     "\n"
     "struct CopyVarying {\n"
     "    float4 pos [[position]];\n"
     "    float2 uv;\n"
     "};\n"
     "\n"
     "vertex CopyVarying fsr1_copy_vs(uint id [[vertex_id]]) {\n"
     "    float2 p = float2((id << 1) & 2, id & 2);\n"
     "    CopyVarying o;\n"
     "    o.pos = float4(p * 2.0f - 1.0f, 0.0f, 1.0f);\n"
     "    o.uv = float2(p.x, 1.0f - p.y);\n"
     "    return o;\n"
     "}\n"
     "\n"
     "fragment float4 fsr1_copy_fs(CopyVarying in [[stage_in]],\n"
     "                             texture2d<float> t [[texture(0)]],\n"
     "                             sampler s [[sampler(0)]]) {\n"
     "    return t.sample(s, in.uv);\n"
     "}\n"
     "\n"
     "static inline float4 cubic_weights(float t) {\n"
     "    float t2 = t * t;\n"
     "    float t3 = t2 * t;\n"
     "    return float4(\n"
     "        -0.5f * t + t2 - 0.5f * t3,\n"
     "        1.0f - 2.5f * t2 + 1.5f * t3,\n"
     "        0.5f * t + 2.0f * t2 - 1.5f * t3,\n"
     "        -0.5f * t2 + 0.5f * t3\n"
     "    );\n"
     "}\n"
     "\n"
     "static inline float lanczos3_weight(float x) {\n"
     "    float ax = fabs(x);\n"
     "    if (ax < 1e-4f) return 1.0f;\n"
     "    if (ax >= 3.0f) return 0.0f;\n"
     "    float px = 3.14159265f * ax;\n"
     "    float px3 = px * (1.0f / 3.0f);\n"
     "    return (sin(px) / px) * (sin(px3) / px3);\n"
     "}\n"
     "\n"
     "static inline float catmull_rom_1d(float ax) {\n"
     "    if (ax >= 2.0f) return 0.0f;\n"
     "    float x2 = ax * ax;\n"
     "    float x3 = x2 * ax;\n"
     "    if (ax < 1.0f) return 1.5f * x3 - 2.5f * x2 + 1.0f;\n"
     "    return -0.5f * x3 + 2.5f * x2 - 4.0f * ax + 2.0f;\n"
     "}\n"
     "\n"
     "static inline float3 sample_4x4_bilinear(thread const float3 (&c)[4][4], float2 p4) {\n"
     "    float2 q = clamp(p4, float2(0.0f), float2(2.9999f));\n"
     "    int2 b = int2(floor(q));\n"
     "    float2 f = q - float2(b);\n"
     "    float3 top = mix(c[b.y][b.x], c[b.y][b.x + 1], f.x);\n"
     "    float3 bot = mix(c[b.y + 1][b.x], c[b.y + 1][b.x + 1], f.x);\n"
     "    return mix(top, bot, f.y);\n"
     "}\n"
     "\n"
     "kernel void scale_nearest(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                          uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    int2 coord = clamp(int2(floor((float2(gid) + 0.5f) * p.scale)), int2(0), int2(p.inSize) - int2(1));\n"
     "    dst.write(fsr_load(src, coord, p.inSize, p.flipY, p.srcIsSRGB), gid);\n"
     "}\n"
     "\n"
     "kernel void scale_bilinear(texture2d<float, access::read> src [[texture(0)]],\n"
     "                           texture2d<float, access::write> dst [[texture(1)]],\n"
     "                           constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    float2 pp = (float2(gid) + 0.5f) * p.scale - 0.5f;\n"
     "    float2 fp = floor(pp);\n"
     "    float2 sub = pp - fp;\n"
     "    int2 base = int2(fp);\n"
     "    float4 c00 = fsr_load(src, base + int2(0, 0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 c10 = fsr_load(src, base + int2(1, 0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 c01 = fsr_load(src, base + int2(0, 1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 c11 = fsr_load(src, base + int2(1, 1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    float4 col = mix(mix(c00, c10, sub.x), mix(c01, c11, sub.x), sub.y);\n"
     "    dst.write(col, gid);\n"
     "}\n"
     "\n"
     "kernel void scale_area(texture2d<float, access::read> src [[texture(0)]],\n"
     "                       texture2d<float, access::write> dst [[texture(1)]],\n"
     "                       constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    float2 srcMin = float2(gid) * p.scale;\n"
     "    float2 srcMax = (float2(gid) + 1.0f) * p.scale;\n"
     "    int2 maxCoord = int2(p.inSize) - int2(1);\n"
     "    int x0 = clamp(int(floor(srcMin.x)), 0, maxCoord.x);\n"
     "    int y0 = clamp(int(floor(srcMin.y)), 0, maxCoord.y);\n"
     "    int x1 = max(x0, min(clamp(int(ceil(srcMax.x)) - 1, 0, maxCoord.x), x0 + 7));\n"
     "    int y1 = max(y0, min(clamp(int(ceil(srcMax.y)) - 1, 0, maxCoord.y), y0 + 7));\n"
     "    float4 acc = float4(0.0f);\n"
     "    float wSum = 0.0f;\n"
     "    for (int y = y0; y <= y1; y++) {\n"
     "        float wy = max(0.0f, min(float(y + 1), srcMax.y) - max(float(y), srcMin.y));\n"
     "        for (int x = x0; x <= x1; x++) {\n"
     "            float wx = max(0.0f, min(float(x + 1), srcMax.x) - max(float(x), srcMin.x));\n"
     "            float w = wx * wy;\n"
     "            acc += fsr_load(src, int2(x, y), p.inSize, p.flipY, p.srcIsSRGB) * w;\n"
     "            wSum += w;\n"
     "        }\n"
     "    }\n"
     "    float4 col = (wSum > 1e-6f) ? (acc / wSum) : fsr_load(src, int2(x0, y0), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "    dst.write(col, gid);\n"
     "}\n"
     "\n"
     "kernel void scale_bicubic(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                          uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    float2 pp = (float2(gid) + 0.5f) * p.scale - 0.5f;\n"
     "    float2 fp = floor(pp);\n"
     "    float2 sub = pp - fp;\n"
     "    int2 base = int2(fp);\n"
     "    float4 wx4 = cubic_weights(sub.x);\n"
     "    float4 wy4 = cubic_weights(sub.y);\n"
     "    float wx[4] = { wx4.x, wx4.y, wx4.z, wx4.w };\n"
     "    float wy[4] = { wy4.x, wy4.y, wy4.z, wy4.w };\n"
     "    float3 acc = float3(0.0f);\n"
     "    float3 min16 = float3(1e9f);\n"
     "    float3 max16 = float3(-1e9f);\n"
     "    float a11 = 1.0f, a21 = 1.0f, a12 = 1.0f, a22 = 1.0f;\n"
     "    for (int r = 0; r < 4; r++) {\n"
     "        for (int k = 0; k < 4; k++) {\n"
     "            float4 c = fsr_load(src, base + int2(k - 1, r - 1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "            acc += c.rgb * (wx[k] * wy[r]);\n"
     "            min16 = min(min16, c.rgb);\n"
     "            max16 = max(max16, c.rgb);\n"
     "            if (r == 1 && k == 1) a11 = c.a;\n"
     "            if (r == 1 && k == 2) a21 = c.a;\n"
     "            if (r == 2 && k == 1) a12 = c.a;\n"
     "            if (r == 2 && k == 2) a22 = c.a;\n"
     "        }\n"
     "    }\n"
     "    float3 rgb = clamp(acc, min16, max16);\n"
     "    float alpha = clamp(mix(mix(a11, a21, sub.x), mix(a12, a22, sub.x), sub.y), 0.0f, 1.0f);\n"
     "    dst.write(float4(rgb, alpha), gid);\n"
     "}\n"
     "\n"
     "kernel void scale_lanczos(texture2d<float, access::read> src [[texture(0)]],\n"
     "                          texture2d<float, access::write> dst [[texture(1)]],\n"
     "                          constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                          uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    float2 pp = (float2(gid) + 0.5f) * p.scale - 0.5f;\n"
     "    float2 fp = floor(pp);\n"
     "    float2 sub = pp - fp;\n"
     "    int2 base = int2(fp);\n"
     "    float wx[6];\n"
     "    float wy[6];\n"
     "    for (int i = 0; i < 6; i++) {\n"
     "        wx[i] = lanczos3_weight(float(i - 2) - sub.x);\n"
     "        wy[i] = lanczos3_weight(float(i - 2) - sub.y);\n"
     "    }\n"
     "    float3 acc = float3(0.0f);\n"
     "    float wSum = 0.0f;\n"
     "    float3 min36 = float3(1e9f), max36 = float3(-1e9f);\n"
     "    float3 min4 = float3(1e9f), max4 = float3(-1e9f);\n"
     "    float a11 = 1.0f, a21 = 1.0f, a12 = 1.0f, a22 = 1.0f;\n"
     "    for (int r = 0; r < 6; r++) {\n"
     "        for (int k = 0; k < 6; k++) {\n"
     "            float4 c = fsr_load(src, base + int2(k - 2, r - 2), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "            float w = wx[k] * wy[r];\n"
     "            acc += c.rgb * w;\n"
     "            wSum += w;\n"
     "            min36 = min(min36, c.rgb);\n"
     "            max36 = max(max36, c.rgb);\n"
     "            if (r >= 2 && r <= 3 && k >= 2 && k <= 3) {\n"
     "                min4 = min(min4, c.rgb);\n"
     "                max4 = max(max4, c.rgb);\n"
     "                if (r == 2 && k == 2) a11 = c.a;\n"
     "                if (r == 2 && k == 3) a21 = c.a;\n"
     "                if (r == 3 && k == 2) a12 = c.a;\n"
     "                if (r == 3 && k == 3) a22 = c.a;\n"
     "            }\n"
     "        }\n"
     "    }\n"
     "    float3 baseCol = clamp(acc / max(wSum, 1e-6f), min36, max36);\n"
     "    float3 rgb = mix(baseCol, clamp(baseCol, min4, max4), 0.35f);\n"
     "    float alpha = clamp(mix(mix(a11, a21, sub.x), mix(a12, a22, sub.x), sub.y), 0.0f, 1.0f);\n"
     "    dst.write(float4(rgb, alpha), gid);\n"
     "}\n"
     "\n"
     "kernel void scale_nis(texture2d<float, access::read> src [[texture(0)]],\n"
     "                      texture2d<float, access::write> dst [[texture(1)]],\n"
     "                      constant MadeiraScaleParams &p [[buffer(0)]],\n"
     "                      uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.outSize.x || gid.y >= p.outSize.y) return;\n"
     "    float2 pp = (float2(gid) + 0.5f) * p.scale - 0.5f;\n"
     "    float2 fp = floor(pp);\n"
     "    float2 sub = pp - fp;\n"
     "    int2 base = int2(fp);\n"
     "\n"
     "    float3 c[4][4];\n"
     "    float L[4][4];\n"
     "    float a11 = 1.0f, a21 = 1.0f, a12 = 1.0f, a22 = 1.0f;\n"
     "    for (int r = 0; r < 4; r++) {\n"
     "        for (int k = 0; k < 4; k++) {\n"
     "            float4 px = fsr_load(src, base + int2(k - 1, r - 1), p.inSize, p.flipY, p.srcIsSRGB);\n"
     "            c[r][k] = px.rgb;\n"
     "            L[r][k] = fsr_luma(px.rgb);\n"
     "            if (r == 1 && k == 1) a11 = px.a;\n"
     "            if (r == 1 && k == 2) a21 = px.a;\n"
     "            if (r == 2 && k == 1) a12 = px.a;\n"
     "            if (r == 2 && k == 2) a22 = px.a;\n"
     "        }\n"
     "    }\n"
     "\n"
     "    float g0 = abs(L[1][2] - L[1][1]) + abs(L[2][2] - L[2][1]);\n"
     "    float g90 = abs(L[2][1] - L[1][1]) + abs(L[2][2] - L[1][2]);\n"
     "    float g45 = (abs(L[2][2] - L[1][1]) + 0.5f * (abs(L[1][2] - L[0][1]) + abs(L[2][1] - L[1][0]))) * 0.70710678f;\n"
     "    float g135 = (abs(L[2][1] - L[1][2]) + 0.5f * (abs(L[1][1] - L[0][2]) + abs(L[2][2] - L[1][3]))) * 0.70710678f;\n"
     "    float minG = min(min(g0, g90), min(g45, g135));\n"
     "    float maxG = max(max(g0, g90), max(g45, g135));\n"
     "    float2 dir = float2(1.0f, 0.0f);\n"
     "    if (g90 <= minG) dir = float2(0.0f, 1.0f);\n"
     "    else if (g45 <= minG) dir = float2(0.70710678f, 0.70710678f);\n"
     "    else if (g135 <= minG) dir = float2(-0.70710678f, 0.70710678f);\n"
     "    float2 perpDir = float2(-dir.y, dir.x);\n"
     "    float edgeWeight = clamp((maxG - minG) / max(maxG + 0.02f, 1e-5f), 0.0f, 1.0f);\n"
     "\n"
     "    float4 wx4 = cubic_weights(sub.x);\n"
     "    float4 wy4 = cubic_weights(sub.y);\n"
     "    float wx[4] = { wx4.x, wx4.y, wx4.z, wx4.w };\n"
     "    float wy[4] = { wy4.x, wy4.y, wy4.z, wy4.w };\n"
     "\n"
     "    float3 isoAcc = float3(0.0f);\n"
     "    float3 dirAcc = float3(0.0f);\n"
     "    float dirW = 0.0f;\n"
     "    for (int r = 0; r < 4; r++) {\n"
     "        for (int k = 0; k < 4; k++) {\n"
     "            isoAcc += c[r][k] * (wx[k] * wy[r]);\n"
     "            float2 off = float2(float(k - 1), float(r - 1)) - sub;\n"
     "            float pAlong = dot(off, dir);\n"
     "            float pPerp = dot(off, perpDir);\n"
     "            float wAlong = (fabs(pAlong) < 2.0f) ? exp2(-(pAlong * pAlong) * 0.65f) : 0.0f;\n"
     "            float wPerp = catmull_rom_1d(fabs(pPerp) * 1.08f);\n"
     "            float dw = wAlong * wPerp;\n"
     "            dirAcc += c[r][k] * dw;\n"
     "            dirW += dw;\n"
     "        }\n"
     "    }\n"
     "\n"
     "    float3 min4 = min(min(c[1][1], c[1][2]), min(c[2][1], c[2][2]));\n"
     "    float3 max4 = max(max(c[1][1], c[1][2]), max(c[2][1], c[2][2]));\n"
     "    float3 scaled = clamp(mix(isoAcc, dirAcc / max(dirW, 1e-6f), edgeWeight), min4, max4);\n"
     "\n"
     "    int cy = (sub.y >= 0.5f) ? 2 : 1;\n"
     "    int cx = (sub.x >= 0.5f) ? 2 : 1;\n"
     "    float lC = L[cy][cx];\n"
     "    float lcMax = max(max(lC, L[cy - 1][cx]), max(L[cy + 1][cx], max(L[cy][cx - 1], L[cy][cx + 1])));\n"
     "    float lcMin = min(min(lC, L[cy - 1][cx]), min(L[cy + 1][cx], min(L[cy][cx - 1], L[cy][cx + 1])));\n"
     "    float localContrast = lcMax - lcMin;\n"
     "    float2 p4 = float2(1.0f) + sub;\n"
     "    float3 nL = sample_4x4_bilinear(c, p4 - float2(p.scale.x, 0.0f));\n"
     "    float3 nR = sample_4x4_bilinear(c, p4 + float2(p.scale.x, 0.0f));\n"
     "    float3 nU = sample_4x4_bilinear(c, p4 - float2(0.0f, p.scale.y));\n"
     "    float3 nD = sample_4x4_bilinear(c, p4 + float2(0.0f, p.scale.y));\n"
     "    float3 localMean = 0.25f * (nL + nR + nU + nD);\n"
     "    float deltaL = fsr_luma(scaled - localMean);\n"
     "    float limit = min(0.18f, localContrast * 0.5f);\n"
     "    float sharpDelta = clamp(deltaL * (p.sharpness * 1.25f), -limit, limit);\n"
     "    scaled = max(scaled + float3(sharpDelta), float3(0.0f));\n"
     "\n"
     "    float alpha = clamp(mix(mix(a11, a21, sub.x), mix(a12, a22, sub.x), sub.y), 0.0f, 1.0f);\n"
     "    dst.write(float4(scaled, alpha), gid);\n"
     "}\n"
// === MADEIRA_FSR1_MSL_END ===
;

typedef struct {
    uint32_t inSize[2];
    uint32_t outSize[2];
    float scale[2];
    uint32_t flipY;
    uint32_t srcIsSRGB;
} FSR1EASUParamsHost;

typedef struct {
    uint32_t size[2];
    float sharpness;
    uint32_t pad;
} FSR1RCASParamsHost;

typedef struct {
    uint32_t inSize[2];
    uint32_t outSize[2];
    float scale[2];
    uint32_t flipY;
    uint32_t srcIsSRGB;
    float sharpness;
    uint32_t pad;
} MadeiraScaleParamsHost;

// ---- Texture format helpers ------------------------------------------------

static BOOL is_srgb_format(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm_sRGB ||
           fmt == MTLPixelFormatRGBA8Unorm_sRGB;
}

static MTLPixelFormat non_srgb_format(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
    case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
    default: return fmt;
    }
}

static BOOL is_hdr_format(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRGBA32Float;
}

static id<MTLTexture> make_private_tex(id<MTLDevice> device,
                                       MTLPixelFormat fmt,
                                       NSUInteger w,
                                       NSUInteger h,
                                       MTLTextureUsage usage,
                                       NSString *label) {
    MTLTextureDescriptor *d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    id<MTLTexture> tex = [device newTextureWithDescriptor:d];
    if (tex) tex.label = label;
    return tex;
}

// ---- Per-device compiled compute & copy pipelines --------------------------

@interface MadeiraFSR1Pipelines : NSObject
@property (nonatomic, weak) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLLibrary> library;
@property (nonatomic, strong) id<MTLComputePipelineState> easuPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> rcasPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> nearestPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> bilinearPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> areaPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> bicubicPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> lanczosPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> nisPSO;
@property (nonatomic, strong) id<MTLComputePipelineState> flipYPSO;
@property (nonatomic, strong) id<MTLFunction> blitCopyVS;
@property (nonatomic, strong) id<MTLFunction> blitCopyFS;
@property (nonatomic, strong) id<MTLSamplerState> pointSampler;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *blitCopyPSOs;
@end

static id<MTLComputePipelineState> compile_compute_pso(id<MTLDevice> device,
                                                       id<MTLLibrary> lib,
                                                       NSString *name,
                                                       NSError **outErr) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) {
        FSR_LOG("Missing Metal entry point %s", name.UTF8String);
        return nil;
    }
    id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:outErr];
    if (!pso) {
        FSR_LOG("Compute pipeline %s failed: %s", name.UTF8String,
                (outErr && *outErr) ? (*outErr).localizedDescription.UTF8String : "?");
    }
    return pso;
}

@implementation MadeiraFSR1Pipelines

+ (instancetype)forDevice:(id<MTLDevice>)device {
    if (!device) return nil;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSMapTable<id<MTLDevice>, MadeiraFSR1Pipelines *> *cache = nil;

    os_unfair_lock_lock(&lock);
    if (!cache) cache = [NSMapTable weakToStrongObjectsMapTable];
    MadeiraFSR1Pipelines *p = [cache objectForKey:device];
    if (!p) {
        p = [[MadeiraFSR1Pipelines alloc] initWithDevice:device];
        if (p) [cache setObject:p forKey:device];
    }
    os_unfair_lock_unlock(&lock);
    return p;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device {
    self = [super init];
    if (!self) return nil;

    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:kFSR1ShaderSource options:nil error:&err];
    if (!lib) {
        FSR_LOG("Metal shader compile failed: %s", err ? err.localizedDescription.UTF8String : "?");
        return nil;
    }

    id<MTLComputePipelineState> pEasu = compile_compute_pso(device, lib, @"fsr1_easu", &err);
    id<MTLComputePipelineState> pRcas = pEasu ? compile_compute_pso(device, lib, @"fsr1_rcas", &err) : nil;
    id<MTLComputePipelineState> pNearest = pRcas ? compile_compute_pso(device, lib, @"scale_nearest", &err) : nil;
    id<MTLComputePipelineState> pBilinear = pNearest ? compile_compute_pso(device, lib, @"scale_bilinear", &err) : nil;
    id<MTLComputePipelineState> pArea = pBilinear ? compile_compute_pso(device, lib, @"scale_area", &err) : nil;
    id<MTLComputePipelineState> pBicubic = pArea ? compile_compute_pso(device, lib, @"scale_bicubic", &err) : nil;
    id<MTLComputePipelineState> pLanczos = pBicubic ? compile_compute_pso(device, lib, @"scale_lanczos", &err) : nil;
    id<MTLComputePipelineState> pNis = pLanczos ? compile_compute_pso(device, lib, @"scale_nis", &err) : nil;
    id<MTLComputePipelineState> pFlip = pNis ? compile_compute_pso(device, lib, @"fsr1_flip_y", &err) : nil;
    id<MTLFunction> fCopyVS = [lib newFunctionWithName:@"fsr1_copy_vs"];
    id<MTLFunction> fCopyFS = [lib newFunctionWithName:@"fsr1_copy_fs"];
    if (!pEasu || !pRcas || !pNearest || !pBilinear || !pArea || !pBicubic || !pLanczos || !pNis || !pFlip ||
        !fCopyVS || !fCopyFS) {
        return nil;
    }

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterNearest;
    sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;

    _device = device;
    _library = lib;
    _easuPSO = pEasu;
    _rcasPSO = pRcas;
    _nearestPSO = pNearest;
    _bilinearPSO = pBilinear;
    _areaPSO = pArea;
    _bicubicPSO = pBicubic;
    _lanczosPSO = pLanczos;
    _nisPSO = pNis;
    _flipYPSO = pFlip;
    _blitCopyVS = fCopyVS;
    _blitCopyFS = fCopyFS;
    _pointSampler = [device newSamplerStateWithDescriptor:sd];
    _blitCopyPSOs = [NSMutableDictionary dictionary];
    return self;
}

- (id<MTLComputePipelineState>)singlePassPSOForBackend:(MadeiraUpscaleBackend)backend {
    switch (backend) {
    case MadeiraUpscaleBackendNearest: return self.nearestPSO;
    case MadeiraUpscaleBackendBilinear: return self.bilinearPSO;
    case MadeiraUpscaleBackendArea: return self.areaPSO;
    case MadeiraUpscaleBackendBicubic: return self.bicubicPSO;
    case MadeiraUpscaleBackendLanczos: return self.lanczosPSO;
    case MadeiraUpscaleBackendNIS: return self.nisPSO;
    default: return nil;
    }
}

- (id<MTLRenderPipelineState>)blitPipelineForFormat:(MTLPixelFormat)fmt {
    id<MTLDevice> dev = self.device;
    if (!dev) return nil;
    NSNumber *key = @(fmt);
    @synchronized (self) {
        id<MTLRenderPipelineState> cached = self.blitCopyPSOs[key];
        if (cached) return cached;

        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = self.blitCopyVS;
        pd.fragmentFunction = self.blitCopyFS;
        pd.colorAttachments[0].pixelFormat = fmt;
        NSError *err = nil;
        cached = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!cached) {
            FSR_LOG("Copy render pipeline (%lu) failed: %s", (unsigned long)fmt,
                    err ? err.localizedDescription.UTF8String : "?");
            return nil;
        }
        self.blitCopyPSOs[key] = cached;
        return cached;
    }
}

@end

// ---- Unified per-size spatial scaler ---------------------------------------

@interface MadeiraFSR1Scaler : NSObject
@property (nonatomic, strong, readonly) id<MTLDevice> device;
@property (nonatomic, strong, readonly) MadeiraFSR1Pipelines *pipelines;
@property (nonatomic, readonly) MadeiraUpscaleBackend backend;
@property (nonatomic, readonly) MTLPixelFormat colorFormat;
@property (nonatomic, readonly) MTLPixelFormat outputFormat;
@property (nonatomic, readonly) NSUInteger inW;
@property (nonatomic, readonly) NSUInteger inH;
@property (nonatomic, readonly) NSUInteger outW;
@property (nonatomic, readonly) NSUInteger outH;
@property (nonatomic, strong) id<MTLFXSpatialScaler> metalFX;
@property (nonatomic, strong) id<MTLTexture> midTex;
@property (nonatomic, strong) id<MTLTexture> outTex;
@property (nonatomic, strong) id<MTLTexture> inCopyTex;
@property (nonatomic, strong) id<MTLTexture> flipTex;
@property (nonatomic) BOOL loggedInit;
@end

@implementation MadeiraFSR1Scaler

- (instancetype)initWithDevice:(id<MTLDevice>)device
                       backend:(MadeiraUpscaleBackend)backend
                   colorFormat:(MTLPixelFormat)colorFmt
                  outputFormat:(MTLPixelFormat)outputFmt
                           inW:(NSUInteger)inW
                           inH:(NSUInteger)inH
                          outW:(NSUInteger)outW
                          outH:(NSUInteger)outH {
    self = [super init];
    if (!self || !device || !inW || !inH || !outW || !outH) return nil;

    _device = device;
    _backend = backend;
    _colorFormat = colorFmt;
    _outputFormat = outputFmt;
    _inW = inW;
    _inH = inH;
    _outW = outW;
    _outH = outH;
    _pipelines = [MadeiraFSR1Pipelines forDevice:device];
    if (!_pipelines) return nil;

    if (backend == MadeiraUpscaleBackendMetalFX || backend == MadeiraUpscaleBackendMetalFXRCAS) {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        BOOL srgbMismatch = (is_srgb_format(colorFmt) != is_srgb_format(outputFmt));
        MTLPixelFormat fxColor = (backend == MadeiraUpscaleBackendMetalFX && !srgbMismatch) ? colorFmt : non_srgb_format(colorFmt);
        MTLPixelFormat fxOut = (backend == MadeiraUpscaleBackendMetalFX && !srgbMismatch) ? outputFmt : non_srgb_format(outputFmt);
        if (is_hdr_format(colorFmt) || is_hdr_format(outputFmt)) {
            d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;
        } else {
            d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        }
        d.inputWidth = inW;
        d.inputHeight = inH;
        d.outputWidth = outW;
        d.outputHeight = outH;
        d.colorTextureFormat = fxColor;
        d.outputTextureFormat = fxOut;
        _metalFX = [d newSpatialScalerWithDevice:device];
        if (!_metalFX && (fxColor != non_srgb_format(colorFmt) || fxOut != non_srgb_format(outputFmt))) {
            d.colorTextureFormat = non_srgb_format(colorFmt);
            d.outputTextureFormat = non_srgb_format(outputFmt);
            _metalFX = [d newSpatialScalerWithDevice:device];
        }
        if (!_metalFX) {
            FSR_LOG("MTLFXSpatialScaler unsupported for fmt %lu->%lu %lux%lu -> %lux%lu; falling back to FSR1",
                    (unsigned long)colorFmt, (unsigned long)outputFmt,
                    (unsigned long)inW, (unsigned long)inH, (unsigned long)outW, (unsigned long)outH);
            _backend = MadeiraUpscaleBackendFSR1;
        }
    }

    if (!_loggedInit) {
        _loggedInit = YES;
        FSR_LOG("scaler ready (%s): %lux%lu -> %lux%lu (fmt %lu->%lu)",
                backend_name(_backend),
                (unsigned long)inW, (unsigned long)inH,
                (unsigned long)outW, (unsigned long)outH,
                (unsigned long)colorFmt, (unsigned long)outputFmt);
    }
    return self;
}

- (id<MTLTexture>)ensureMidTexForFormat:(MTLPixelFormat)fmt usage:(MTLTextureUsage)usage {
    if (!self.midTex || self.midTex.pixelFormat != fmt || self.midTex.usage != usage) {
        self.midTex = make_private_tex(self.device, fmt, self.outW, self.outH, usage, @"madeira.fsr1.mid");
    }
    return self.midTex;
}

- (id<MTLTexture>)ensureOutTexForOutputFormat:(MTLPixelFormat)outFmt extraUsage:(MTLTextureUsage)extra {
    MTLPixelFormat viewCompatFmt = non_srgb_format(outFmt);
    MTLTextureUsage want = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView | extra;
    if (!self.outTex || self.outTex.pixelFormat != viewCompatFmt || (self.outTex.usage & want) != want) {
        self.outTex = make_private_tex(self.device, viewCompatFmt, self.outW, self.outH, want, @"madeira.fsr1.out");
    }
    return self.outTex;
}

- (id<MTLTexture>)ensureFxOutTexForFormat:(MTLPixelFormat)fmt usage:(MTLTextureUsage)usage {
    // Keep exact format (including *_sRGB) and minimal usage (no ShaderWrite, and no
    // PixelFormatView unless needed) so Apple Silicon retains lossless texture compression.
    if (!self.outTex || self.outTex.pixelFormat != fmt || self.outTex.usage != usage) {
        self.outTex = make_private_tex(self.device, fmt, self.outW, self.outH, usage, @"madeira.fsr1.fxOut");
    }
    return self.outTex;
}

- (id<MTLTexture>)ensureInCopyTexForFormat:(MTLPixelFormat)fmt usage:(MTLTextureUsage)usage {
    if (!self.inCopyTex || self.inCopyTex.pixelFormat != fmt || (self.inCopyTex.usage & usage) != usage) {
        self.inCopyTex = make_private_tex(self.device, fmt, self.inW, self.inH, usage, @"madeira.fsr1.inCopy");
    }
    return self.inCopyTex;
}

- (id<MTLTexture>)ensureFlipTexForFormat:(MTLPixelFormat)fmt usage:(MTLTextureUsage)extra {
    MTLTextureUsage want = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | extra;
    if (!self.flipTex || self.flipTex.pixelFormat != fmt || (self.flipTex.usage & want) != want) {
        self.flipTex = make_private_tex(self.device, fmt, self.inW, self.inH, want, @"madeira.fsr1.flipY");
    }
    return self.flipTex;
}

- (BOOL)encodeCopyFrom:(id<MTLTexture>)src
                    to:(id<MTLTexture>)dst
         commandBuffer:(id<MTLCommandBuffer>)cb
             waitFence:(id<MTLFence>)waitFence
           updateFence:(id<MTLFence>)updateFence {
    if (!src || !dst || !cb) return NO;
    if (src == dst) return YES;

    // Match pixel formats via a zero-cost texture view when copying between *_sRGB and
    // non-sRGB siblings so hardware blit preserves exact raw bytes and passes Metal validation.
    id<MTLTexture> blitSrc = src;
    id<MTLTexture> blitDst = dst;
    if (blitSrc.pixelFormat != blitDst.pixelFormat &&
        non_srgb_format(blitSrc.pixelFormat) == non_srgb_format(blitDst.pixelFormat)) {
        if (blitSrc.usage & MTLTextureUsagePixelFormatView) {
            id<MTLTexture> v = [blitSrc newTextureViewWithPixelFormat:blitDst.pixelFormat];
            if (v) blitSrc = v;
        } else if (blitDst.usage & MTLTextureUsagePixelFormatView) {
            id<MTLTexture> v = [blitDst newTextureViewWithPixelFormat:blitSrc.pixelFormat];
            if (v) blitDst = v;
        }
    }

    // Preserve raw sRGB-encoded bytes when copying *_sRGB -> non-sRGB (e.g. DX11
    // sRGB backbuffer without PixelFormatView), stay legal when src lacks ShaderRead,
    // and use hardware blit for same-size same-format copies (5-6x faster than fragment blit).
    BOOL sameSize = (blitSrc.width == blitDst.width && blitSrc.height == blitDst.height);
    BOOL rawBlitCompat = (non_srgb_format(blitSrc.pixelFormat) == non_srgb_format(blitDst.pixelFormat)) &&
                         ((is_srgb_format(blitSrc.pixelFormat) && !is_srgb_format(blitDst.pixelFormat)) ||
                          !(blitSrc.usage & MTLTextureUsageShaderRead) ||
                          (sameSize && blitSrc.pixelFormat == blitDst.pixelFormat &&
                           dst.usage != MTLTextureUsageRenderTarget));
    if (rawBlitCompat) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return NO;
        if (waitFence) [blit waitForFence:waitFence];
        [blit copyFromTexture:blitSrc
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(MIN(blitSrc.width, blitDst.width), MIN(blitSrc.height, blitDst.height), 1)
                    toTexture:blitDst
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        if (updateFence) [blit updateFence:updateFence];
        [blit endEncoding];
        return YES;
    }

    BOOL dstRenderOnly = ((dst.usage & MTLTextureUsageRenderTarget) != 0) &&
                         (dst.usage == MTLTextureUsageRenderTarget || !is_srgb_format(dst.pixelFormat));
    if (dstRenderOnly) {
        id<MTLRenderPipelineState> rpso = [self.pipelines blitPipelineForFormat:dst.pixelFormat];
        if (rpso) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (!enc) return NO;
            if (waitFence) [enc waitForFence:waitFence beforeStages:MTLRenderStageFragment];
            [enc setRenderPipelineState:rpso];
            [enc setFragmentTexture:blitSrc atIndex:0];
            [enc setFragmentSamplerState:self.pipelines.pointSampler atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (updateFence) [enc updateFence:updateFence afterStages:MTLRenderStageFragment];
            [enc endEncoding];
            return YES;
        }
    }

    if (blitSrc.pixelFormat == blitDst.pixelFormat && dst.usage != MTLTextureUsageRenderTarget) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return NO;
        if (waitFence) [blit waitForFence:waitFence];
        [blit copyFromTexture:blitSrc
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(MIN(blitSrc.width, blitDst.width), MIN(blitSrc.height, blitDst.height), 1)
                    toTexture:blitDst
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        if (updateFence) [blit updateFence:updateFence];
        [blit endEncoding];
        return YES;
    } else if ((dst.usage & MTLTextureUsageRenderTarget) != 0) {
        id<MTLRenderPipelineState> rpso = [self.pipelines blitPipelineForFormat:dst.pixelFormat];
        if (rpso) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (!enc) return NO;
            if (waitFence) [enc waitForFence:waitFence beforeStages:MTLRenderStageFragment];
            [enc setRenderPipelineState:rpso];
            [enc setFragmentTexture:blitSrc atIndex:0];
            [enc setFragmentSamplerState:self.pipelines.pointSampler atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (updateFence) [enc updateFence:updateFence afterStages:MTLRenderStageFragment];
            [enc endEncoding];
            return YES;
        }
    }
    return NO;
}

- (BOOL)encodeRCASFrom:(id<MTLTexture>)src
                    to:(id<MTLTexture>)dst
         commandBuffer:(id<MTLCommandBuffer>)cb
             waitFence:(id<MTLFence>)waitFence
           updateFence:(id<MTLFence>)updateFence {
    BOOL direct = ((dst.usage & MTLTextureUsageShaderWrite) != 0) && !is_srgb_format(dst.pixelFormat);
    id<MTLTexture> target = direct ? dst : [self ensureOutTexForOutputFormat:dst.pixelFormat extraUsage:0];

    if (!src || !target || !self.pipelines.rcasPSO) return NO;
    FSR1RCASParamsHost rp = {
        .size = { (uint32_t)self.outW, (uint32_t)self.outH },
        .sharpness = current_fsr_sharpness(),
        .pad = 0,
    };
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((self.outW + 15) / 16, (self.outH + 15) / 16, 1);

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    if (waitFence) [enc waitForFence:waitFence];
    [enc setComputePipelineState:self.pipelines.rcasPSO];
    [enc setTexture:src atIndex:0];
    [enc setTexture:target atIndex:1];
    [enc setBytes:&rp length:sizeof(rp) atIndex:0];
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
    if (direct && updateFence) [enc updateFence:updateFence];
    [enc endEncoding];

    if (!direct) {
        return [self encodeCopyFrom:target to:dst commandBuffer:cb waitFence:nil updateFence:updateFence];
    }
    return YES;
}

- (id<MTLTexture>)prepareReadSource:(id<MTLTexture>)color
                      commandBuffer:(id<MTLCommandBuffer>)cb
                          waitFence:(id<MTLFence> *)ioFence
                          outIsSRGB:(uint32_t *)outIsSRGB {
    id<MTLTexture> readSrc = color;
    uint32_t srcIsSRGB = 0;
    if (!(color.usage & MTLTextureUsageShaderRead)) {
        // DX11 swapchain backbuffers created without DXGI_USAGE_SHADER_INPUT only have
        // RenderTarget usage. Raw blit into a ShaderRead non-sRGB staging texture keeps
        // compute reads Metal-legal and preserves exact sRGB bytes for *_sRGB backbuffers.
        MTLPixelFormat copyFmt = non_srgb_format(color.pixelFormat);
        id<MTLTexture> copyIn = [self ensureInCopyTexForFormat:copyFmt
                                                         usage:MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView];
        if (copyIn && cb) {
            id<MTLTexture> blitDst = copyIn;
            if (color.pixelFormat != copyIn.pixelFormat) {
                id<MTLTexture> v = [copyIn newTextureViewWithPixelFormat:color.pixelFormat];
                if (v) blitDst = v;
            }
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            if (!blit) return nil;
            if (ioFence && *ioFence) {
                [blit waitForFence:*ioFence];
                *ioFence = nil;
            }
            [blit copyFromTexture:color
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(MIN(color.width, blitDst.width), MIN(color.height, blitDst.height), 1)
                        toTexture:blitDst
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            readSrc = copyIn;
        } else return nil;
    } else if (is_srgb_format(color.pixelFormat)) {
        if (color.usage & MTLTextureUsagePixelFormatView) {
            id<MTLTexture> view = [color newTextureViewWithPixelFormat:non_srgb_format(color.pixelFormat)];
            if (view) readSrc = view;
            else srcIsSRGB = 1;
        } else {
            srcIsSRGB = 1;
        }
    }
    if (outIsSRGB) *outIsSRGB = srcIsSRGB;
    return readSrc;
}

- (BOOL)encodeSinglePassPSO:(id<MTLComputePipelineState>)pso
                       from:(id<MTLTexture>)color
                         to:(id<MTLTexture>)output
              commandBuffer:(id<MTLCommandBuffer>)cb
                      fence:(id<MTLFence>)fence
                      flipY:(BOOL)flipY
                  sharpness:(float)sharpness {
    uint32_t srcIsSRGB = 0;
    id<MTLFence> waitFence = fence;
    id<MTLTexture> readSrc = [self prepareReadSource:color commandBuffer:cb waitFence:&waitFence outIsSRGB:&srcIsSRGB];
    BOOL direct = ((output.usage & MTLTextureUsageShaderWrite) != 0) && !is_srgb_format(output.pixelFormat);
    id<MTLTexture> target = direct ? output : [self ensureOutTexForOutputFormat:output.pixelFormat extraUsage:0];

    if (!readSrc || !target) return NO;
    MadeiraScaleParamsHost sp = {
        .inSize = { (uint32_t)self.inW, (uint32_t)self.inH },
        .outSize = { (uint32_t)self.outW, (uint32_t)self.outH },
        .scale = { (float)self.inW / (float)self.outW, (float)self.inH / (float)self.outH },
        .flipY = flipY ? 1u : 0u,
        .srcIsSRGB = srcIsSRGB,
        .sharpness = sharpness,
        .pad = 0,
    };

    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize gridOut = MTLSizeMake((self.outW + 15) / 16, (self.outH + 15) / 16, 1);

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    if (waitFence) [enc waitForFence:waitFence];
    [enc setComputePipelineState:pso];
    [enc setTexture:readSrc atIndex:0];
    [enc setTexture:target atIndex:1];
    [enc setBytes:&sp length:sizeof(sp) atIndex:0];
    [enc dispatchThreadgroups:gridOut threadsPerThreadgroup:tg];
    if (direct && fence) [enc updateFence:fence];
    [enc endEncoding];

    if (!direct) {
        return [self encodeCopyFrom:target to:output commandBuffer:cb waitFence:nil updateFence:fence];
    }
    return YES;
}

- (BOOL)encodeToCommandBuffer:(id<MTLCommandBuffer>)cb
                 colorTexture:(id<MTLTexture>)color
                outputTexture:(id<MTLTexture>)output
                        fence:(id<MTLFence>)fence
                        flipY:(BOOL)flipY {
    if (!cb || !color || !output) return NO;

    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize gridOut = MTLSizeMake((self.outW + 15) / 16, (self.outH + 15) / 16, 1);

    id<MTLComputePipelineState> singlePass = [self.pipelines singlePassPSOForBackend:self.backend];
    if (singlePass) {
        float sharp = (self.backend == MadeiraUpscaleBackendNIS) ? current_nis_sharpness() : 0.0f;
        return [self encodeSinglePassPSO:singlePass
                             from:color
                               to:output
                    commandBuffer:cb
                            fence:fence
                            flipY:flipY
                        sharpness:sharp];
    }

    if (self.backend == MadeiraUpscaleBackendFSR1) {
        uint32_t srcIsSRGB = 0;
        id<MTLFence> waitFence = fence;
        id<MTLTexture> readSrc = [self prepareReadSource:color commandBuffer:cb waitFence:&waitFence outIsSRGB:&srcIsSRGB];
        id<MTLTexture> mid = [self ensureMidTexForFormat:MTLPixelFormatRGBA16Float
                                                   usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite];

        if (!readSrc || !mid || !self.pipelines.easuPSO) return NO;
        FSR1EASUParamsHost ep = {
            .inSize = { (uint32_t)self.inW, (uint32_t)self.inH },
            .outSize = { (uint32_t)self.outW, (uint32_t)self.outH },
            .scale = { (float)self.inW / (float)self.outW, (float)self.inH / (float)self.outH },
            .flipY = flipY ? 1u : 0u,
            .srcIsSRGB = srcIsSRGB,
        };

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) return NO;
        if (waitFence) [enc waitForFence:waitFence];
        [enc setComputePipelineState:self.pipelines.easuPSO];
        [enc setTexture:readSrc atIndex:0];
        [enc setTexture:mid atIndex:1];
        [enc setBytes:&ep length:sizeof(ep) atIndex:0];
        [enc dispatchThreadgroups:gridOut threadsPerThreadgroup:tg];
        [enc endEncoding];

        return [self encodeRCASFrom:mid to:output commandBuffer:cb waitFence:nil updateFence:fence];
    }

    // MetalFX or MetalFX + RCAS.
    id<MTLFXSpatialScaler> fx = self.metalFX;
    if (!fx) return NO;
    id<MTLTexture> fxInput = color;
    id<MTLFence> fxWaitFence = fence;

    if (flipY) {
        MTLPixelFormat flipFmt = fx.colorTextureFormat;
        id<MTLTexture> flip = [self ensureFlipTexForFormat:flipFmt usage:fx.colorTextureUsage];
        if (!flip || !self.pipelines.flipYPSO) return NO;
        uint32_t sz[2] = { (uint32_t)self.inW, (uint32_t)self.inH };
        MTLSize gridIn = MTLSizeMake((self.inW + 15) / 16, (self.inH + 15) / 16, 1);
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (!enc) return NO;
        if (fxWaitFence) {
            [enc waitForFence:fxWaitFence];
            fxWaitFence = nil;
        }
        [enc setComputePipelineState:self.pipelines.flipYPSO];
        [enc setTexture:color atIndex:0];
        [enc setTexture:flip atIndex:1];
        [enc setBytes:sz length:sizeof(sz) atIndex:0];
        [enc dispatchThreadgroups:gridIn threadsPerThreadgroup:tg];
        [enc endEncoding];
        fxInput = flip;
    } else if (fxInput.pixelFormat != fx.colorTextureFormat) {
        if ((fxInput.usage & MTLTextureUsagePixelFormatView) &&
            non_srgb_format(fxInput.pixelFormat) == non_srgb_format(fx.colorTextureFormat)) {
            id<MTLTexture> v = [fxInput newTextureViewWithPixelFormat:fx.colorTextureFormat];
            if (v) fxInput = v;
        }
    }

    // MTLFXSpatialScaler accepts both Private and Shared (including IOSurface-backed) colorTexture
    // on Apple Silicon UMA (verified on M2 with MTL_DEBUG_LAYER=1 + MTL_SHADER_VALIDATION=1).
    BOOL inputStorageOk = (fxInput.storageMode == MTLStorageModePrivate ||
                           fxInput.storageMode == MTLStorageModeShared);
    if (fxInput.pixelFormat != fx.colorTextureFormat ||
        !inputStorageOk ||
        (fxInput.usage & fx.colorTextureUsage) != fx.colorTextureUsage) {
        id<MTLTexture> copyIn = [self ensureInCopyTexForFormat:fx.colorTextureFormat
                                                         usage:fx.colorTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView];
        if (![self encodeCopyFrom:fxInput to:copyIn commandBuffer:cb waitFence:fxWaitFence updateFence:nil]) return NO;
        fxWaitFence = nil;
        fxInput = copyIn;
    }

    if (self.backend == MadeiraUpscaleBackendMetalFXRCAS) {
        id<MTLTexture> mid = [self ensureMidTexForFormat:fx.outputTextureFormat
                                                   usage:fx.outputTextureUsage | MTLTextureUsageShaderRead];
        if (!mid) return NO;
        fx.colorTexture = fxInput;
        fx.inputContentWidth = self.inW;
        fx.inputContentHeight = self.inH;
        fx.outputTexture = mid;
        fx.fence = fxWaitFence;
        [fx encodeToCommandBuffer:cb];

        return [self encodeRCASFrom:mid to:output commandBuffer:cb waitFence:nil updateFence:fence];
    }

    // Plain MetalFX path.
    // Apple's MTLFXSpatialScaler strictly requires MTLStorageModePrivate for outputTexture
    // (MetalFXSpatialScalingEffectV1 asserts `outputTexture must have private storage mode`
    // on Shared/IOSurface/CAMetalDrawable under MTL_DEBUG_LAYER=1).
    BOOL directOut = (output.pixelFormat == fx.outputTextureFormat) &&
                     (output.storageMode == MTLStorageModePrivate) &&
                     ((output.usage & fx.outputTextureUsage) == fx.outputTextureUsage);
    MTLTextureUsage fxOutUsage = fx.outputTextureUsage | MTLTextureUsageShaderRead;
    if (fx.outputTextureFormat != output.pixelFormat) {
        fxOutUsage |= MTLTextureUsagePixelFormatView;
    }
    id<MTLTexture> fxOut = directOut ? output : [self ensureFxOutTexForFormat:fx.outputTextureFormat usage:fxOutUsage];
    if (!fxOut) return NO;
    fx.colorTexture = fxInput;
    fx.inputContentWidth = self.inW;
    fx.inputContentHeight = self.inH;
    fx.outputTexture = fxOut;
    fx.fence = fxWaitFence;
    [fx encodeToCommandBuffer:cb];

    if (directOut) {
        if (fence && !fxWaitFence) {
            id<MTLBlitCommandEncoder> sig = [cb blitCommandEncoder];
            if (!sig) return NO;
            [sig updateFence:fence];
            [sig endEncoding];
        }
        return YES;
    }
    return [self encodeCopyFrom:fxOut to:output commandBuffer:cb waitFence:nil updateFence:fence];
}

@end

// ---- Cross-layer tracking & D3D9 CAMetalLayer proxy swapchain ---------------

typedef struct {
    NSUInteger outW;
    NSUInteger outH;
} MadeiraFSRSizeEntry;

#define FSR_NATIVE_SIZE_SLOTS 16
#define FSR_SCALED_CB_SLOTS 32
#define FSR_LAYER_RING 3

static os_unfair_lock g_fsr_lock = OS_UNFAIR_LOCK_INIT;
static MadeiraFSRSizeEntry g_native_sizes[FSR_NATIVE_SIZE_SLOTS];
static uint32_t g_native_size_cursor = 0;
static uintptr_t g_scaled_cbs[FSR_SCALED_CB_SLOTS];
static uint32_t g_scaled_cb_cursor = 0;
static uintptr_t g_deferred_cbs[FSR_SCALED_CB_SLOTS];
static MadeiraFSRDeferredUpscale g_deferred[FSR_SCALED_CB_SLOTS];
static uint32_t g_deferred_cursor = 0;
static NSMapTable<CAMetalLayer *, id> *g_layer_states = nil;

@class MadeiraFSRLayerState;

@interface MadeiraFSRDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<CAMetalDrawable> realDrawable;
@property (nonatomic, strong) id<MTLTexture> srcTex;
@property (nonatomic, weak) CAMetalLayer *sourceLayer;
@property (nonatomic, strong) MadeiraFSRLayerState *layerState;
@end

@interface MadeiraFSRLayerState : NSObject
@property (nonatomic) NSUInteger guestW;
@property (nonatomic) NSUInteger guestH;
@property (nonatomic) NSUInteger outW;
@property (nonatomic) NSUInteger outH;
@property (nonatomic) MTLPixelFormat format;
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL nativeScaled;
@property (nonatomic) BOOL loggedActive;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) MadeiraFSR1Scaler *scaler;
@property (nonatomic, strong) id<MTLTexture> slot0;
@property (nonatomic, strong) id<MTLTexture> slot1;
@property (nonatomic, strong) id<MTLTexture> slot2;
@property (nonatomic) uint32_t slotCursor;
@property (nonatomic) uint64_t lastUsedNs;
@end

@implementation MadeiraFSRLayerState

- (void)invalidateTextures {
    _slot0 = nil;
    _slot1 = nil;
    _slot2 = nil;
    _scaler = nil;
}

- (id<MTLTexture>)nextSourceTexture {
    if (!_device || !_guestW || !_guestH) return nil;
    _lastUsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    id<MTLTexture> slots[FSR_LAYER_RING] = { _slot0, _slot1, _slot2 };
    uint32_t idx = _slotCursor % FSR_LAYER_RING;
    _slotCursor = (_slotCursor + 1) % FSR_LAYER_RING;

    id<MTLTexture> t = slots[idx];
    if (!t || t.width != _guestW || t.height != _guestH || t.pixelFormat != _format) {
        MTLTextureUsage u = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        t = make_private_tex(_device, _format, _guestW, _guestH, u, @"madeira.fsr9.src");
        if (idx == 0) _slot0 = t;
        else if (idx == 1) _slot1 = t;
        else _slot2 = t;
    }
    return t;
}

- (MadeiraFSR1Scaler *)scalerForOutputWidth:(NSUInteger)outW
                                     height:(NSUInteger)outH
                                     format:(MTLPixelFormat)outFmt {
    _lastUsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    MadeiraUpscaleBackend wantBackend = current_backend_for_device(_device);
    if (_scaler &&
        _scaler.inW == _guestW && _scaler.inH == _guestH &&
        _scaler.outW == outW && _scaler.outH == outH &&
        _scaler.colorFormat == _format && _scaler.outputFormat == outFmt &&
        _scaler.backend == wantBackend) {
        return _scaler;
    }
    _scaler = [[MadeiraFSR1Scaler alloc] initWithDevice:_device
                                                backend:wantBackend
                                            colorFormat:_format
                                           outputFormat:outFmt
                                                    inW:_guestW
                                                    inH:_guestH
                                                   outW:outW
                                                   outH:outH];
    return _scaler;
}

@end

@implementation MadeiraFSRDrawable

- (id<MTLTexture>)texture {
    return _srcTex;
}

- (CAMetalLayer *)layer {
    return _realDrawable.layer ?: _sourceLayer;
}

- (NSUInteger)drawableID {
    return _realDrawable.drawableID;
}

- (CFTimeInterval)presentedTime {
    return _realDrawable.presentedTime;
}

- (void)present {
    [_realDrawable present];
}

- (void)presentAtTime:(CFTimeInterval)presentationTime {
    [_realDrawable presentAtTime:presentationTime];
}

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    [_realDrawable presentAfterMinimumDuration:duration];
}

- (void)addPresentedHandler:(MTLDrawablePresentedHandler)block {
    [_realDrawable addPresentedHandler:block];
}

@end

static MadeiraFSRLayerState *layer_state_for_layer(CAMetalLayer *layer, BOOL create) {
    if (!layer) return nil;
    os_unfair_lock_lock(&g_fsr_lock);
    if (!g_layer_states) g_layer_states = [NSMapTable weakToStrongObjectsMapTable];
    MadeiraFSRLayerState *st = [g_layer_states objectForKey:layer];
    if (!st && create) {
        st = [MadeiraFSRLayerState new];
        [g_layer_states setObject:st forKey:layer];
    }
    os_unfair_lock_unlock(&g_fsr_lock);
    return st;
}

static inline BOOL approx_same_size(NSUInteger aw, NSUInteger ah, NSUInteger bw, NSUInteger bh) {
    return aw > 0 && ah > 0 && bw > 0 && bh > 0 &&
           labs((long)aw - (long)bw) <= 2 && labs((long)ah - (long)bh) <= 2;
}

static BOOL is_native_scaled_size_locked(NSUInteger w, NSUInteger h) {
    for (int i = 0; i < FSR_NATIVE_SIZE_SLOTS; i++) {
        if (approx_same_size(g_native_sizes[i].outW, g_native_sizes[i].outH, w, h)) return YES;
    }
    return NO;
}

static void note_native_scaler(NSUInteger outW, NSUInteger outH) {
    if (!outW || !outH) return;
    NSMutableArray<CAMetalLayer *> *restoreLayers = nil;

    os_unfair_lock_lock(&g_fsr_lock);
    uint32_t idx = g_native_size_cursor % FSR_NATIVE_SIZE_SLOTS;
    g_native_size_cursor++;
    g_native_sizes[idx].outW = outW;
    g_native_sizes[idx].outH = outH;

    if (g_layer_states) {
        for (CAMetalLayer *layer in g_layer_states) {
            MadeiraFSRLayerState *st = [g_layer_states objectForKey:layer];
            if (st && approx_same_size(st.guestW, st.guestH, outW, outH) && !st.nativeScaled) {
                st.nativeScaled = YES;
                st.active = NO;
                [st invalidateTextures];
                if (!restoreLayers) restoreLayers = [NSMutableArray array];
                [restoreLayers addObject:layer];
            }
        }
    }
    os_unfair_lock_unlock(&g_fsr_lock);

    if (restoreLayers.count > 0) {
        void (^restore)(void) = ^{
            for (CAMetalLayer *layer in restoreLayers) {
                layer.drawableSize = CGSizeMake((CGFloat)outW, (CGFloat)outH);
            }
        };
        if ([NSThread isMainThread]) restore();
        else dispatch_sync(dispatch_get_main_queue(), restore);
    }
}

static void note_cb_scaled(id<MTLCommandBuffer> cb) {
    if (!cb) return;
    os_unfair_lock_lock(&g_fsr_lock);
    g_scaled_cbs[g_scaled_cb_cursor % FSR_SCALED_CB_SLOTS] = (uintptr_t)(__bridge void *)cb;
    g_scaled_cb_cursor++;
    os_unfair_lock_unlock(&g_fsr_lock);
}

static BOOL take_cb_scaled(id<MTLCommandBuffer> cb) {
    if (!cb) return NO;
    uintptr_t p = (uintptr_t)(__bridge void *)cb;
    BOOL hit = NO;
    os_unfair_lock_lock(&g_fsr_lock);
    for (int i = 0; i < FSR_SCALED_CB_SLOTS; i++) {
        if (g_scaled_cbs[i] == p) {
            g_scaled_cbs[i] = 0;
            hit = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&g_fsr_lock);
    return hit;
}

void madeira_fsr_defer_for_cb(id<MTLCommandBuffer> cb, id<MTLTexture> srcTex,
                             id<MTLFence> waitFence, NSUInteger inW, NSUInteger inH,
                             NSUInteger outW, NSUInteger outH, int flipY) {
    if (!cb || !srcTex) return;
    uintptr_t key = (uintptr_t)(__bridge void *)cb;
    os_unfair_lock_lock(&g_fsr_lock);
    uint32_t slot = g_deferred_cursor++ % FSR_SCALED_CB_SLOTS;
    for (uint32_t i = 0; i < FSR_SCALED_CB_SLOTS; i++) {
        if (g_deferred_cbs[i] == key) { slot = i; break; }
    }
    // Assignment releases the evicted strong texture/fence; no CB is retained.
    g_deferred[slot] = (MadeiraFSRDeferredUpscale){
        .srcTex = srcTex, .waitFence = waitFence,
        .inW = inW, .inH = inH, .outW = outW, .outH = outH, .flipY = flipY
    };
    g_deferred_cbs[slot] = key;
    os_unfair_lock_unlock(&g_fsr_lock);
}

int madeira_fsr_has_deferred(id<MTLCommandBuffer> cb) {
    if (!cb) return 0;
    uintptr_t key = (uintptr_t)(__bridge void *)cb;
    int found = 0;
    os_unfair_lock_lock(&g_fsr_lock);
    for (int i = 0; i < FSR_SCALED_CB_SLOTS; i++) {
        if (g_deferred_cbs[i] == key) { found = 1; break; }
    }
    os_unfair_lock_unlock(&g_fsr_lock);
    return found;
}

int madeira_fsr_take_deferred(id<MTLCommandBuffer> cb, MadeiraFSRDeferredUpscale *out) {
    if (!cb || !out) return 0;
    uintptr_t key = (uintptr_t)(__bridge void *)cb;
    int found = 0;
    os_unfair_lock_lock(&g_fsr_lock);
    for (int i = 0; i < FSR_SCALED_CB_SLOTS; i++) {
        if (g_deferred_cbs[i] != key) continue;
        *out = g_deferred[i];
        g_deferred[i] = (MadeiraFSRDeferredUpscale){0};
        g_deferred_cbs[i] = 0;
        found = 1;
        break;
    }
    os_unfair_lock_unlock(&g_fsr_lock);
    return found;
}

static BOOL layer_is_hidden(CAMetalLayer *layer) {
    SEL sel = NSSelectorFromString(@"madeiraWindowHidden");
    if ([layer respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))[(id)layer methodForSelector:sel])(layer, sel);
    }
    return NO;
}

static _Atomic uint32_t g_hud_up_in_w = 0;
static _Atomic uint32_t g_hud_up_in_h = 0;
static _Atomic uint32_t g_hud_up_out_w = 0;
static _Atomic uint32_t g_hud_up_out_h = 0;
static _Atomic int g_hud_up_backend = 0;
static _Atomic uint64_t g_hud_up_ns = 0;
static _Atomic uint32_t g_hud_present_w = 0;
static _Atomic uint32_t g_hud_present_h = 0;
static _Atomic uint64_t g_hud_present_ns = 0;

static inline int hud_backend_code(MadeiraUpscaleBackend b) {
    switch (b) {
    case MadeiraUpscaleBackendMetalFX: return 1;
    case MadeiraUpscaleBackendFSR1: return 2;
    case MadeiraUpscaleBackendMetalFXRCAS: return 3;
    case MadeiraUpscaleBackendBilinear: return 4;
    case MadeiraUpscaleBackendNearest: return 5;
    case MadeiraUpscaleBackendArea: return 6;
    case MadeiraUpscaleBackendBicubic: return 7;
    case MadeiraUpscaleBackendLanczos: return 8;
    case MadeiraUpscaleBackendNIS: return 9;
    }
    return 1;
}

static inline void note_hud_upscale(NSUInteger inW, NSUInteger inH,
                                    NSUInteger outW, NSUInteger outH,
                                    MadeiraUpscaleBackend backend) {
    if (inW < 64 || inH < 64 || outW < 64 || outH < 64) return;
    atomic_store_explicit(&g_hud_up_in_w, (uint32_t)inW, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_in_h, (uint32_t)inH, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_out_w, (uint32_t)outW, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_out_h, (uint32_t)outH, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_backend, hud_backend_code(backend), memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_release);
}

void madeira_fsr_note_present_size(uint32_t width, uint32_t height) {
    if (width < 64 || height < 64) return;
    atomic_store_explicit(&g_hud_present_w, width, memory_order_relaxed);
    atomic_store_explicit(&g_hud_present_h, height, memory_order_relaxed);
    atomic_store_explicit(&g_hud_present_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_release);
}

int madeira_fsr_hud_resolution(uint32_t *in_w, uint32_t *in_h,
                               uint32_t *out_w, uint32_t *out_h,
                               int *out_backend) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t upNs = atomic_load_explicit(&g_hud_up_ns, memory_order_acquire);
    if (upNs > 0 && now >= upNs && (now - upNs) <= 2000000000ULL) {
        uint32_t iw = atomic_load_explicit(&g_hud_up_in_w, memory_order_relaxed);
        uint32_t ih = atomic_load_explicit(&g_hud_up_in_h, memory_order_relaxed);
        uint32_t ow = atomic_load_explicit(&g_hud_up_out_w, memory_order_relaxed);
        uint32_t oh = atomic_load_explicit(&g_hud_up_out_h, memory_order_relaxed);
        int backend = atomic_load_explicit(&g_hud_up_backend, memory_order_relaxed);
        if (iw > 0 && ih > 0 && ow > 0 && oh > 0) {
            if (in_w) *in_w = iw;
            if (in_h) *in_h = ih;
            if (out_w) *out_w = ow;
            if (out_h) *out_h = oh;
            if (out_backend) *out_backend = backend;
            return (ow != iw || oh != ih || backend != 0) ? 1 : 0;
        }
    }
    uint32_t pw = atomic_load_explicit(&g_hud_present_w, memory_order_relaxed);
    uint32_t ph = atomic_load_explicit(&g_hud_present_h, memory_order_relaxed);
    if (in_w) *in_w = pw;
    if (in_h) *in_h = ph;
    if (out_w) *out_w = pw;
    if (out_h) *out_h = ph;
    if (out_backend) *out_backend = 0;
    return 0;
}

// ---- Public hook functions -------------------------------------------------

void madeira_fsr_reset_session(void) {
    atomic_store_explicit(&g_hud_up_in_w, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_in_h, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_out_w, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_out_h, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_backend, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_up_ns, 0, memory_order_release);
    atomic_store_explicit(&g_hud_present_w, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_present_h, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_present_ns, 0, memory_order_release);
    os_unfair_lock_lock(&g_fsr_lock);
    memset(g_native_sizes, 0, sizeof(g_native_sizes));
    g_native_size_cursor = 0;
    memset(g_scaled_cbs, 0, sizeof(g_scaled_cbs));
    g_scaled_cb_cursor = 0;
    for (int i = 0; i < FSR_SCALED_CB_SLOTS; i++) {
        g_deferred_cbs[i] = 0;
        g_deferred[i] = (MadeiraFSRDeferredUpscale){0};
    }
    g_deferred_cursor = 0;
    [g_layer_states removeAllObjects];
    os_unfair_lock_unlock(&g_fsr_lock);
}

int madeira_fsr_supports_spatial_scaler(id<MTLDevice> device) {
    if (!device) return 0;
    MadeiraUpscaleBackend b = current_backend_for_device(device);
    if (is_compute_only_backend(b)) return 1;
    return [MTLFXSpatialScalerDescriptor supportsDevice:device] ? 1 : 0;
}

void *madeira_fsr_new_spatial_scaler(id<MTLDevice> device,
                                     MTLPixelFormat color_fmt,
                                     MTLPixelFormat output_fmt,
                                     NSUInteger in_w,
                                     NSUInteger in_h,
                                     NSUInteger out_w,
                                     NSUInteger out_h) {
    if (!device) return NULL;

    // Inform D3D9 layer proxy state so D3D11/D3D12 never gets upscaled twice.
    note_native_scaler(out_w, out_h);

    MadeiraUpscaleBackend b = current_backend_for_device(device);
    if (b == MadeiraUpscaleBackendMetalFX && [MTLFXSpatialScalerDescriptor supportsDevice:device]) {
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.colorTextureFormat = color_fmt;
        desc.outputTextureFormat = output_fmt;
        desc.inputWidth = in_w;
        desc.inputHeight = in_h;
        desc.outputWidth = out_w;
        desc.outputHeight = out_h;
        if (is_hdr_format(color_fmt) || is_hdr_format(output_fmt)) {
            desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;
        }
        id<MTLFXSpatialScaler> native = [desc newSpatialScalerWithDevice:device];
        if (native) return (void *)CFBridgingRetain(native);
        // Fall through to MadeiraFSR1Scaler if MetalFX descriptor rejected format/size.
    }

    MadeiraFSR1Scaler *scaler = [[MadeiraFSR1Scaler alloc] initWithDevice:device
                                                                  backend:b
                                                              colorFormat:color_fmt
                                                             outputFormat:output_fmt
                                                                      inW:in_w
                                                                      inH:in_h
                                                                     outW:out_w
                                                                     outH:out_h];
    if (!scaler) return NULL;
    return (void *)CFBridgingRetain(scaler);
}

static BOOL is_deferrable_sdr_format(MTLPixelFormat fmt) {
    MTLPixelFormat base = non_srgb_format(fmt);
    return base == MTLPixelFormatBGRA8Unorm || base == MTLPixelFormatRGBA8Unorm;
}

int madeira_fsr_encode_spatial_scale(id<MTLCommandBuffer> cb,
                                     id scaler,
                                     id<MTLTexture> color,
                                     id<MTLTexture> output,
                                     id<MTLFence> fence) {
    note_cb_scaled(cb);
    if (color && output) {
        MadeiraUpscaleBackend hudBackend = [scaler isKindOfClass:[MadeiraFSR1Scaler class]]
            ? ((MadeiraFSR1Scaler *)scaler).backend
            : current_backend_for_device(cb.device);
        note_hud_upscale(color.width, color.height, output.width, output.height, hudBackend);
    }
    // Defer single-sample SDR 8-bit backbuffers (including *_sRGB) so FrameGen runs at
    // guest resolution. HDR/PQ/MSAA stay upfront so DXMT's present shader preserves tone mapping/resolve.
    if (cb && color && output && should_defer_upscale() &&
        color.sampleCount == 1 && is_deferrable_sdr_format(color.pixelFormat) &&
        (output.width > color.width || output.height > color.height) &&
        color.width >= 320 && color.height >= 200) {
        madeira_fsr_defer_for_cb(cb, color, fence, color.width, color.height,
                                output.width, output.height, 0);
        return 1; // Includes native MTLFXSpatialScaler: skip its upfront encode.
    }
    if (![scaler isKindOfClass:[MadeiraFSR1Scaler class]]) {
        return 0;
    }
    [(MadeiraFSR1Scaler *)scaler encodeToCommandBuffer:cb
                                          colorTexture:color
                                         outputTexture:output
                                                 fence:fence
                                                 flipY:NO];
    return 1;
}

void madeira_fsr_layer_set_props(CAMetalLayer *layer,
                                 id<MTLDevice> device,
                                 CGFloat *io_width,
                                 CGFloat *io_height,
                                 BOOL *io_framebuffer_only) {
    if (!layer || !io_width || !io_height) return;
    int gw = (int)llround(*io_width);
    int gh = (int)llround(*io_height);

    MadeiraFSRLayerState *st = layer_state_for_layer(layer, YES);
    os_unfair_lock_lock(&g_fsr_lock);
    BOOL isNative = is_native_scaled_size_locked((NSUInteger)MAX(0, gw), (NSUInteger)MAX(0, gh));
    if (isNative) st.nativeScaled = YES;
    os_unfair_lock_unlock(&g_fsr_lock);

    if (st.nativeScaled || layer_is_hidden(layer)) {
        st.active = NO;
        st.guestW = (NSUInteger)MAX(0, gw);
        st.guestH = (NSUInteger)MAX(0, gh);
        return;
    }

    int ow = gw, oh = gh;
    if (!madeira_fsr_compute_output_size(gw, gh, &ow, &oh)) {
        st.active = NO;
        st.guestW = (NSUInteger)MAX(0, gw);
        st.guestH = (NSUInteger)MAX(0, gh);
        [st invalidateTextures];
        return;
    }

    BOOL sizeChanged = (st.guestW != (NSUInteger)gw || st.guestH != (NSUInteger)gh);
    st.device = device ?: layer.device;
    st.guestW = (NSUInteger)gw;
    st.guestH = (NSUInteger)gh;
    st.outW = (NSUInteger)ow;
    st.outH = (NSUInteger)oh;
    st.active = YES;
    if (sizeChanged) [st invalidateTextures];

    *io_width = (CGFloat)ow;
    *io_height = (CGFloat)oh;
    if (io_framebuffer_only) *io_framebuffer_only = NO;
}

int madeira_fsr_layer_get_logical_size(CAMetalLayer *layer,
                                       double *out_width,
                                       double *out_height) {
    MadeiraFSRLayerState *st = layer_state_for_layer(layer, NO);
    if (!st || !st.active || st.nativeScaled || st.guestW == 0 || st.guestH == 0) {
        return 0;
    }
    if (out_width) *out_width = (double)st.guestW;
    if (out_height) *out_height = (double)st.guestH;
    return 1;
}

id madeira_fsr_wrap_next_drawable(CAMetalLayer *layer, id<CAMetalDrawable> realDrawable) {
    if (!layer || !realDrawable) return realDrawable;
    MadeiraFSRLayerState *st = layer_state_for_layer(layer, NO);
    if (!st || !st.active || st.nativeScaled || layer_is_hidden(layer)) {
        return realDrawable;
    }
    if (current_upscale_factor() < 1.1) {
        st.active = NO;
        return realDrawable;
    }

    id<MTLTexture> realTex = realDrawable.texture;
    if (!realTex) return realDrawable;
    if (realTex.width <= st.guestW && realTex.height <= st.guestH) {
        return realDrawable;
    }

    if (!st.device) st.device = layer.device ?: realTex.device;
    if (st.format != layer.pixelFormat && layer.pixelFormat != MTLPixelFormatInvalid) {
        st.format = layer.pixelFormat;
        [st invalidateTextures];
    } else if (st.format == MTLPixelFormatInvalid) {
        st.format = realTex.pixelFormat;
    }

    id<MTLTexture> srcTex = [st nextSourceTexture];
    if (!srcTex) return realDrawable;

    MadeiraFSRDrawable *proxy = [MadeiraFSRDrawable new];
    proxy.realDrawable = realDrawable;
    proxy.srcTex = srcTex;
    proxy.sourceLayer = layer;
    proxy.layerState = st;
    return proxy;
}

extern id<CAMetalDrawable> madeira_fg_unwrap_offscreen_if_needed(id<MTLCommandBuffer> cb,
                                                                 id<CAMetalDrawable> drawable) __attribute__((weak));

static inline id<CAMetalDrawable> finish_unwrap_drawable(id<MTLCommandBuffer> cb, id<CAMetalDrawable> d) {
    // DXMT may skip hook_present after a live toggle or a switch to uncapped.
    // Fill the output here before unwrapping/copying an offscreen drawable.
    if (cb && d && (!madeira_fg_hook_enabled || madeira_fg_hook_enabled() <= 0 ||
                    (madeira_get_vsync_locked && madeira_get_vsync_locked() == 2))) {
        MadeiraFSRDeferredUpscale def = {0};
        if (madeira_fsr_take_deferred(cb, &def)) {
            id cache = nil;
            id<MTLTexture> dstTex = d.texture;
            NSUInteger dstW = dstTex ? dstTex.width : def.outW;
            NSUInteger dstH = dstTex ? dstTex.height : def.outH;
            if (!madeira_fsr_encode_to_output(cb.device, cb, def.srcTex, dstTex,
                def.inW, def.inH, dstW, dstH, def.flipY, def.waitFence, &cache)) return nil;
        }
    }
    if (madeira_fg_unwrap_offscreen_if_needed && d) {
        return madeira_fg_unwrap_offscreen_if_needed(cb, d);
    }
    return d;
}

id<CAMetalDrawable> madeira_fsr_unwrap_and_encode(id<MTLCommandBuffer> cb, id drawable) {
    if (![drawable isKindOfClass:[MadeiraFSRDrawable class]]) {
        return finish_unwrap_drawable(cb, drawable);
    }
    MadeiraFSRDrawable *proxy = (MadeiraFSRDrawable *)drawable;
    id<CAMetalDrawable> realDrawable = proxy.realDrawable;
    id<MTLTexture> realTex = realDrawable.texture;
    id<MTLTexture> srcTex = proxy.srcTex;
    MadeiraFSRLayerState *st = proxy.layerState;

    if (!cb || !realDrawable || !realTex || !srcTex || !st) {
        return finish_unwrap_drawable(cb, realDrawable);
    }

    if (take_cb_scaled(cb) || st.nativeScaled) {
        st.nativeScaled = YES;
        st.active = NO;
        CAMetalLayer *layer = proxy.sourceLayer ?: realDrawable.layer;
        NSUInteger gw = st.guestW, gh = st.guestH;
        if (layer && gw > 0 && gh > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                layer.drawableSize = CGSizeMake((CGFloat)gw, (CGFloat)gh);
            });
        }
        MadeiraFSR1Pipelines *pipes = [MadeiraFSR1Pipelines forDevice:cb.device];
        id<MTLRenderPipelineState> rpso = [pipes blitPipelineForFormat:realTex.pixelFormat];
        if (rpso) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = realTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:rpso];
            [enc setFragmentTexture:srcTex atIndex:0];
            [enc setFragmentSamplerState:pipes.pointSampler atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
        }
        return finish_unwrap_drawable(cb, realDrawable);
    }

    if (should_defer_upscale() &&
        (realTex.width > srcTex.width || realTex.height > srcTex.height)) {
        note_hud_upscale(st.guestW, st.guestH, realTex.width, realTex.height,
                         current_backend_for_device(cb.device));
        madeira_fsr_defer_for_cb(cb, srcTex, nil, st.guestW, st.guestH,
                                realTex.width, realTex.height, 0);
        return finish_unwrap_drawable(cb, realDrawable);
    }

    MadeiraFSR1Scaler *scaler = [st scalerForOutputWidth:realTex.width
                                                  height:realTex.height
                                                  format:realTex.pixelFormat];
    if (!scaler) return nil;

    if (!st.loggedActive) {
        st.loggedActive = YES;
        FSR_LOG("D3D9 upscaling active: %lux%lu -> %lux%lu (%s)",
                (unsigned long)st.guestW, (unsigned long)st.guestH,
                (unsigned long)realTex.width, (unsigned long)realTex.height,
                backend_name(scaler.backend));
    }
    note_hud_upscale(st.guestW, st.guestH, realTex.width, realTex.height, scaler.backend);
    if (![scaler encodeToCommandBuffer:cb colorTexture:srcTex outputTexture:realTex fence:nil flipY:NO]) return nil;
    return finish_unwrap_drawable(cb, realDrawable);
}

int madeira_fsr_encode_to_output(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                                 id<MTLTexture> srcTex, id<MTLTexture> dstTex,
                                 NSUInteger inW, NSUInteger inH,
                                 NSUInteger outW, NSUInteger outH, int flipY,
                                 id<MTLFence> fence, id __strong *io_scaler_cache) {
    if (!device || !cb || !srcTex || !dstTex || !inW || !inH || !outW || !outH) {
        return 0;
    }
    MadeiraUpscaleBackend wantBackend = current_backend_for_device(device);
    MadeiraFSR1Scaler *scaler = (io_scaler_cache && [*io_scaler_cache isKindOfClass:[MadeiraFSR1Scaler class]])
                                    ? (MadeiraFSR1Scaler *)*io_scaler_cache
                                    : nil;
    if (!scaler ||
        scaler.device != device || scaler.inW != inW || scaler.inH != inH ||
        scaler.outW != outW || scaler.outH != outH ||
        scaler.colorFormat != srcTex.pixelFormat || scaler.outputFormat != dstTex.pixelFormat ||
        scaler.backend != wantBackend) {
        scaler = [[MadeiraFSR1Scaler alloc] initWithDevice:device
                                                   backend:wantBackend
                                               colorFormat:srcTex.pixelFormat
                                              outputFormat:dstTex.pixelFormat
                                                       inW:inW
                                                       inH:inH
                                                      outW:outW
                                                      outH:outH];
        if (!scaler) return 0;
        if (io_scaler_cache) *io_scaler_cache = scaler;
    }

    note_hud_upscale(inW, inH, outW, outH, scaler.backend);
    return [scaler encodeToCommandBuffer:cb colorTexture:srcTex outputTexture:dstTex fence:fence flipY:(flipY != 0)];
}

int madeira_fsr_copy_flip_y(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                            id<MTLTexture> srcTex, id<MTLTexture> dstTex, id<MTLFence> fence) {
    if (!device || !cb || !srcTex || !dstTex ||
        srcTex.width != dstTex.width || srcTex.height != dstTex.height) return 0;
    MadeiraFSR1Pipelines *pipes = [MadeiraFSR1Pipelines forDevice:device];
    if (!pipes.flipYPSO) return 0;
    uint32_t sz[2] = {(uint32_t)srcTex.width, (uint32_t)srcTex.height};
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return 0;
    if (fence) [enc waitForFence:fence];
    [enc setComputePipelineState:pipes.flipYPSO];
    [enc setTexture:srcTex atIndex:0];
    [enc setTexture:dstTex atIndex:1];
    [enc setBytes:sz length:sizeof(sz) atIndex:0];
    [enc dispatchThreads:MTLSizeMake(srcTex.width, srcTex.height, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    if (fence) [enc updateFence:fence];
    [enc endEncoding];
    return 1;
}

int madeira_fsr_encode_gl(id<MTLDevice> device, id<MTLCommandBuffer> cb,
                          id<MTLTexture> srcTex, id<MTLTexture> dstTex,
                          int in_w, int in_h, int out_w, int out_h,
                          id __strong *io_scaler_cache) {
    if (in_w <= 0 || in_h <= 0 || out_w <= 0 || out_h <= 0) return 0;
    return madeira_fsr_encode_to_output(device, cb, srcTex, dstTex,
                                        (NSUInteger)in_w, (NSUInteger)in_h,
                                        (NSUInteger)out_w, (NSUInteger)out_h,
                                        1, nil, io_scaler_cache);
}

static int fsr_has_idle_layer_cache_locked(uint64_t nowNs) {
    if (!g_layer_states) return 0;
    for (CAMetalLayer *layer in g_layer_states) {
        MadeiraFSRLayerState *st = [g_layer_states objectForKey:layer];
        if (!st) continue;
        if (!st.slot0 && !st.slot1 && !st.slot2 && !st.scaler) continue;
        if (!st.active || (st.lastUsedNs > 0 && nowNs >= st.lastUsedNs &&
                           (nowNs - st.lastUsedNs) >= 2000000000ull)) {
            return 1;
        }
    }
    return 0;
}

void madeira_fsr_release_memory(void) {
    uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    os_unfair_lock_lock(&g_fsr_lock);
    if (g_layer_states) {
        for (CAMetalLayer *layer in g_layer_states) {
            MadeiraFSRLayerState *st = [g_layer_states objectForKey:layer];
            if (!st) continue;
            /* Never invalidate an actively presenting layer's GPU textures mid-frame. */
            if (!st.active || (st.lastUsedNs > 0 && nowNs >= st.lastUsedNs &&
                               (nowNs - st.lastUsedNs) >= 2000000000ull)) {
                [st invalidateTextures];
            }
        }
    }
    os_unfair_lock_unlock(&g_fsr_lock);
}

#if !TARGET_OS_IOS
#include <dlfcn.h>
#endif

void madeira_fsr_on_memory_warning(void) {
#if TARGET_OS_IOS
    extern int madeira_mem_policy_auto_enabled(void);
    extern int madeira_mem_policy_should_reclaim_gpu(int subsystem, int has_resources);
    int autoOn = madeira_mem_policy_auto_enabled();
#else
    typedef int (*AutoFn)(void);
    typedef int (*ReclaimFn)(int, int);
    static AutoFn autoFn;
    static ReclaimFn reclaimFn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        autoFn = (AutoFn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_auto_enabled");
        reclaimFn = (ReclaimFn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_should_reclaim_gpu");
    });
    int autoOn = autoFn ? autoFn() : 0;
#endif
    if (autoOn) {
        uint64_t nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        os_unfair_lock_lock(&g_fsr_lock);
        int hasIdle = fsr_has_idle_layer_cache_locked(nowNs);
        os_unfair_lock_unlock(&g_fsr_lock);
#if TARGET_OS_IOS
        if (!madeira_mem_policy_should_reclaim_gpu(2 /* MADEIRA_GPU_SUBSYS_FSR */, hasIdle))
            return;
#else
        if (reclaimFn && !reclaimFn(2 /* MADEIRA_GPU_SUBSYS_FSR */, hasIdle))
            return;
#endif
        madeira_fsr_release_memory();
    }
}
