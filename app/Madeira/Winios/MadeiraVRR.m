// Build 130/132: Metal Hardware Variable Rasterization Rate (MTLRasterizationRateMap).
// Full-screen uniform scaling (1.00x / 0.85x / 0.75x) with Tier-1 ephemeral depth
// and Tier-2 stored Depth32Float support, pooled private shadow color/depth &
// memoryless ephemeral depth textures, immediate fullscreen-triangle fragment-shader
// resolve (linear color + nearest depth), zero-lock hot paths, skip-reason telemetry,
// and Smart Auto GPU/thermal hysteresis control.
#import "MadeiraVRR.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern void madeira_fg_set_vrr_gpu_meter(int enabled) __attribute__((weak));

// === MADEIRA_VRR_MSL_BEGIN ===
static const char *const kMadeiraVRRMSL =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct VRRResolveUniforms {\n"
    "    float2 invPhysSize;\n"
    "    float2 maxPhysCoord;\n"
    "};\n"
    "\n"
    "struct VRRResolveOut {\n"
    "    float4 position [[position]];\n"
    "};\n"
    "\n"
    "struct VRRDepthResolveOut {\n"
    "    float depth [[depth(any)]];\n"
    "};\n"
    "\n"
    "vertex VRRResolveOut vrr_resolve_vs(uint vid [[vertex_id]]) {\n"
    "    float2 uv = float2((vid << 1) & 2, vid & 2);\n"
    "    VRRResolveOut o;\n"
    "    o.position = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);\n"
    "    return o;\n"
    "}\n"
    "\n"
    "fragment float4 vrr_resolve_fs(\n"
    "    VRRResolveOut in [[stage_in]],\n"
    "    texture2d<float, access::sample> physTex [[texture(0)]],\n"
    "    constant rasterization_rate_map_data &rrmData [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    rasterization_rate_map_decoder decoder(rrmData);\n"
    "    float2 phys = decoder.map_screen_to_physical_coordinates(in.position.xy);\n"
    "    phys = clamp(phys, float2(0.5f), u.maxPhysCoord);\n"
    "    return physTex.sample(sLin, phys * u.invPhysSize);\n"
    "}\n"
    "\n"
    "fragment VRRDepthResolveOut vrr_resolve_depth_fs(\n"
    "    VRRResolveOut in [[stage_in]],\n"
    "    depth2d<float, access::sample> physDepth [[texture(0)]],\n"
    "    constant rasterization_rate_map_data &rrmData [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
    "    rasterization_rate_map_decoder decoder(rrmData);\n"
    "    float2 phys = decoder.map_screen_to_physical_coordinates(in.position.xy);\n"
    "    phys = clamp(phys, float2(0.5f), u.maxPhysCoord);\n"
    "    VRRDepthResolveOut o;\n"
    "    o.depth = physDepth.sample(sNear, phys * u.invPhysSize);\n"
    "    return o;\n"
    "}\n";
// === MADEIRA_VRR_MSL_END ===

const char *madeira_vrr_msl_source(void) {
    return kMadeiraVRRMSL;
}

typedef struct {
    float invPhysSize[2];
    float maxPhysCoord[2];
} MadeiraVRRResolveUniforms;

#define VRR_TOKEN_MAGIC 0x56525231u

typedef struct {
    uint32_t magic;
    uint32_t colorCount;
    uint32_t ratePct;
    uint32_t logicalW;
    uint32_t logicalH;
    uint32_t physW;
    uint32_t physH;
    float mappedMaxX;
    float mappedMaxY;
    uint8_t colorSlot[2];
    uint8_t initialStoreAction[2];
    uint8_t needsDepthResolve;
    uint8_t depthStoreAction;
    uint8_t pad[2];
    int32_t shadowPoolIdx[2];
    int32_t shadowDepthPoolIdx;
    void *origColor[2];
    void *shadowColor[2];
    void *origDepth;
    void *shadowDepth;
    void *paramBuf;
    void *device;
} MadeiraVRRPassToken;

_Static_assert(sizeof(MadeiraVRRPassToken) <= 256, "MadeiraVRRPassToken must fit in 256-byte winemetal stack buffer");

@interface MadeiraVRRRateEntry : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, assign) NSUInteger logicalW;
@property (nonatomic, assign) NSUInteger logicalH;
@property (nonatomic, assign) int ratePct;
@property (nonatomic, assign) NSUInteger physW;
@property (nonatomic, assign) NSUInteger physH;
@property (nonatomic, assign) float mappedMaxX;
@property (nonatomic, assign) float mappedMaxY;
@property (nonatomic, strong) id<MTLRasterizationRateMap> rrm;
@property (nonatomic, strong) id<MTLBuffer> paramBuf;
@property (nonatomic, assign) uint64_t lastUse;
@end

@implementation MadeiraVRRRateEntry
@end

@interface MadeiraVRRTextureSlot : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;
@property (nonatomic, assign) MTLPixelFormat pixelFormat;
@property (nonatomic, assign) BOOL isDepth;
@property (nonatomic, assign) BOOL inUse;
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, assign) uint64_t lastUse;
@end

@implementation MadeiraVRRTextureSlot
@end

@interface MadeiraVRRPipelineCache : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLLibrary> library;
@property (nonatomic, strong) id<MTLFunction> vsFunc;
@property (nonatomic, strong) id<MTLFunction> fsFunc;
@property (nonatomic, strong) id<MTLFunction> depthFsFunc;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *psos;
@property (nonatomic, strong) id<MTLRenderPipelineState> depthPso;
@property (nonatomic, strong) id<MTLDepthStencilState> depthStencilState;
@end

@implementation MadeiraVRRPipelineCache
@end

@interface MadeiraVRRActivePass : NSObject
@property (nonatomic, assign) uintptr_t encKey;
@property (nonatomic, assign) uintptr_t cbKey;
@property (nonatomic, strong) id<MTLCommandBuffer> cb;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLBuffer> paramBuf;
@property (nonatomic, assign) uint32_t colorCount;
@property (nonatomic, assign) uint32_t logicalW;
@property (nonatomic, assign) uint32_t logicalH;
@property (nonatomic, assign) uint32_t physW;
@property (nonatomic, assign) uint32_t physH;
@property (nonatomic, assign) float mappedMaxX;
@property (nonatomic, assign) float mappedMaxY;
@property (nonatomic, assign) uint8_t colorSlot0;
@property (nonatomic, assign) uint8_t colorSlot1;
@property (nonatomic, assign) BOOL skipResolve0;
@property (nonatomic, assign) BOOL skipResolve1;
@property (nonatomic, assign) BOOL needsDepthResolve;
@property (nonatomic, assign) BOOL skipDepthResolve;
@property (nonatomic, assign) int32_t shadowPoolIdx0;
@property (nonatomic, assign) int32_t shadowPoolIdx1;
@property (nonatomic, assign) int32_t shadowDepthPoolIdx;
@property (nonatomic, strong) id<MTLTexture> origColor0;
@property (nonatomic, strong) id<MTLTexture> origColor1;
@property (nonatomic, strong) id<MTLTexture> shadowColor0;
@property (nonatomic, strong) id<MTLTexture> shadowColor1;
@property (nonatomic, strong) id<MTLTexture> origDepth;
@property (nonatomic, strong) id<MTLTexture> shadowDepth;
@end

@implementation MadeiraVRRActivePass
@end

enum {
    kVRRMaxRateEntries = 16,
    kVRRMaxColorSlots = 24,
    kVRRMaxDepthSlots = 12,
    kVRRMaxPrivateDepthSlots = 12,
};

typedef struct {
    NSMutableArray<MadeiraVRRRateEntry *> *rateCache;
    NSMutableArray<MadeiraVRRTextureSlot *> *colorPool;
    NSMutableArray<MadeiraVRRTextureSlot *> *depthPool;
    NSMutableArray<MadeiraVRRTextureSlot *> *privateDepthPool;
    NSMutableArray<MadeiraVRRActivePass *> *activePasses;
    MadeiraVRRPipelineCache *pipeCache;
    uint64_t lruClock;
    uint32_t colorRoundRobin;
    uint32_t depthRoundRobin;

    MadeiraVRRAutoState autoState;
    double gpuMeterLastBusy;
    uint64_t gpuMeterLastBufs;
    double gpuMeterLastWall;
    double gpuPctEma;
    int gpuMeterActive;

    uint64_t totalPasses;
    uint64_t totalDepthResolves;
    uint64_t autoSwitches;
    double resolveMsEma;
    double lastLogTime;
    double lastPresentTime;
    BOOL sawPresent;
} MadeiraVRRContext;

static pthread_mutex_t g_vrr_mu = PTHREAD_MUTEX_INITIALIZER;
static MadeiraVRRContext *g_vrr = NULL;
static _Atomic int g_vrr_live_mode = -1;      // -1 = defer to MADEIRA_VRR env var
static _Atomic int g_vrr_env_mode_cache = -1; // -1 = uninitialized / invalidated
static _Atomic int g_vrr_active_rate_pct = 100;
static _Atomic int g_vrr_hud_sleeping = 0;
static _Atomic int g_vrr_hud_passes = 0;
static _Atomic int g_vrr_active_encoders = 0;
static _Atomic int g_vrr_thermal_state = 0;
static _Atomic int g_vrr_supported_cache = -1; // -1 unknown, 0 no, 1 yes
static _Atomic int g_vrr_saw_present = 0;
static _Atomic int g_vrr_meter_active = 0;
static _Atomic uint64_t g_vrr_present_frame = 0;
static _Atomic uint64_t g_vrr_frame_eligible_passes = 0;
static _Atomic uint64_t g_vrr_total_skipped = 0;
static _Atomic uint64_t g_vrr_skip_reasons[MADEIRA_VRR_SKIP_COUNT];

static const char *const kVRRSkipReasonNames[MADEIRA_VRR_SKIP_COUNT] = {
    "mrt",
    "small",
    "iosurf",
    "load",
    "sdr_nodp",
    "dp_store",
    "dp_load",
    "stencil",
    "msaa",
    "other",
};

const char *madeira_vrr_skip_reason_name(int reason) {
    if (reason < 0 || reason >= MADEIRA_VRR_SKIP_COUNT) return "other";
    return kVRRSkipReasonNames[reason];
}

static inline void vrrRecordSkip(int reason) {
    atomic_fetch_add_explicit(&g_vrr_total_skipped, 1, memory_order_relaxed);
    if (reason >= 0 && reason < MADEIRA_VRR_SKIP_COUNT) {
        atomic_fetch_add_explicit(&g_vrr_skip_reasons[reason], 1, memory_order_relaxed);
    }
}

static inline double vrrNow(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static inline const char *vrrThermalName(int t) {
    switch (t) {
    case 0: return "nominal";
    case 1: return "fair";
    case 2: return "serious";
    case 3: return "critical";
    default: return "unknown";
    }
}

static inline int vrrThermalFromProcessInfo(void) {
    switch ([NSProcessInfo processInfo].thermalState) {
    case NSProcessInfoThermalStateNominal: return 0;
    case NSProcessInfoThermalStateFair: return 1;
    case NSProcessInfoThermalStateSerious: return 2;
    case NSProcessInfoThermalStateCritical: return 3;
    default: return 0;
    }
}

static void vrrEnsureObservers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atomic_store_explicit(&g_vrr_thermal_state, vrrThermalFromProcessInfo(), memory_order_relaxed);
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            atomic_store_explicit(&g_vrr_thermal_state, vrrThermalFromProcessInfo(), memory_order_relaxed);
        }];
#if TARGET_OS_IOS
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            madeira_vrr_release_memory();
        }];
#endif
    });
}

static void vrrSetGpuMeterEnabled(int enabled) {
    int want = enabled ? 1 : 0;
    if (madeira_fg_set_vrr_gpu_meter) {
        madeira_fg_set_vrr_gpu_meter(want);
        return;
    }
    typedef void (*EnableFn)(int);
    static EnableFn directFn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        directFn = (EnableFn)dlsym(RTLD_DEFAULT, "madeira_gpu_meter_enable");
    });
    if (directFn) directFn(want);
}

static BOOL vrrSampleGpuMeter(double *outBusySec, uint64_t *outCmdbufs) {
    typedef double (*BusyFn)(void);
    typedef uint64_t (*BufsFn)(void);
    static BusyFn busyFn = NULL;
    static BufsFn bufsFn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        busyFn = (BusyFn)dlsym(RTLD_DEFAULT, "madeira_gpu_meter_busy_seconds");
        bufsFn = (BufsFn)dlsym(RTLD_DEFAULT, "madeira_gpu_meter_cmdbufs");
    });
    if (!busyFn || !bufsFn) return NO;
    if (outBusySec) *outBusySec = busyFn();
    if (outCmdbufs) *outCmdbufs = bufsFn();
    return YES;
}

static int vrrDeviceSupported(id<MTLDevice> dev) {
    if (!dev) return 0;
    int cached = atomic_load_explicit(&g_vrr_supported_cache, memory_order_relaxed);
    if (cached >= 0) return cached;
    int ok = [dev supportsRasterizationRateMapWithLayerCount:1] ? 1 : 0;
    atomic_store_explicit(&g_vrr_supported_cache, ok, memory_order_relaxed);
    return ok;
}

static inline int vrrCurrentMode(void) {
    int live = atomic_load_explicit(&g_vrr_live_mode, memory_order_relaxed);
    if (live >= 0) return live;
    int cached = atomic_load_explicit(&g_vrr_env_mode_cache, memory_order_relaxed);
    if (cached >= 0) return cached;
    // MADEIRA_VRR: hardware Metal Variable Rasterization Rate (0=off, 1=auto, 2=balanced 85%, 3=performance 75%).
    int parsed = madeira_vrr_parse_mode(getenv("MADEIRA_VRR"));
    atomic_store_explicit(&g_vrr_env_mode_cache, parsed, memory_order_relaxed);
    return parsed;
}

static MadeiraVRRContext *vrrContextLocked(void) {
    if (!g_vrr) {
        g_vrr = (MadeiraVRRContext *)calloc(1, sizeof(MadeiraVRRContext));
        g_vrr->rateCache = [NSMutableArray arrayWithCapacity:kVRRMaxRateEntries];
        g_vrr->colorPool = [NSMutableArray arrayWithCapacity:kVRRMaxColorSlots];
        g_vrr->depthPool = [NSMutableArray arrayWithCapacity:kVRRMaxDepthSlots];
        g_vrr->privateDepthPool = [NSMutableArray arrayWithCapacity:kVRRMaxPrivateDepthSlots];
        g_vrr->activePasses = [NSMutableArray arrayWithCapacity:8];
        g_vrr->autoState.rate_pct = 100;
        g_vrr->gpuPctEma = -1.0;
        g_vrr->lastLogTime = vrrNow();
    }
    return g_vrr;
}

static void vrrSyncMeterLocked(MadeiraVRRContext *ctx, int mode) {
    int want = (mode == MADEIRA_VRR_MODE_AUTO && !ctx->autoState.sleeping) ? 1 : 0;
    if (want != ctx->gpuMeterActive) {
        ctx->gpuMeterActive = want;
        atomic_store_explicit(&g_vrr_meter_active, want, memory_order_relaxed);
        if (!want) {
            ctx->gpuMeterLastWall = 0.0;
            ctx->gpuMeterLastBusy = 0.0;
            ctx->gpuMeterLastBufs = 0;
        }
        vrrSetGpuMeterEnabled(want);
    }
}

static inline BOOL vrrIsHDRFloatFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRG11B10Float;
}

static inline BOOL vrrIsAllowedColorFormat(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm:
        return YES;
    default:
        return NO;
    }
}

typedef struct {
    uint32_t colorCount;
    uint32_t logicalW;
    uint32_t logicalH;
    uint8_t colorSlot[2];
    uint8_t storeAction[2];
    uint8_t depthStoreAction;
    __unsafe_unretained id<MTLTexture> origColor[2];
    __unsafe_unretained id<MTLTexture> origDepth;
    BOOL hasCombinedStencil;
    BOOL needsDepthResolve;
} VRREligibleInfo;

#define VRR_REJECT(reason) do { if (outSkipReason) *outSkipReason = (reason); return NO; } while (0)

// Safe Tier-1 + Tier-2 RenderPass eligibility whitelist (zero UI blur, zero G-Buffer/stencil corruption).
static BOOL vrrEvaluateDescriptor(MTLRenderPassDescriptor *desc,
                                  VRREligibleInfo *out,
                                  int *outSkipReason) {
    if (!desc || !out) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
    if (desc.rasterizationRateMap != nil) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
    if (desc.renderTargetArrayLength > 1) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
    if (desc.defaultRasterSampleCount > 1) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
    if (desc.visibilityResultBuffer != nil) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);

    uint32_t nColors = 0;
    NSUInteger logicalW = 0, logicalH = 0;
    BOOL allHDRFloat = YES;
    uint8_t slots[2] = {0, 0};
    uint8_t stores[2] = {0, 0};
    __unsafe_unretained id<MTLTexture> colors[2] = {nil, nil};

    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *att = desc.colorAttachments[i];
        if (!att) continue;
        id<MTLTexture> tex = att.texture;
        if (!tex) {
            if (att.resolveTexture != nil) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
            continue;
        }
        if (nColors >= 2) VRR_REJECT(MADEIRA_VRR_SKIP_MRT); // Never touch 3-8 MRT G-Buffer passes.
        if (tex.sampleCount > 1 || att.resolveTexture != nil) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
        if (tex.textureType != MTLTextureType2D) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (att.level != 0 || att.slice != 0 || att.depthPlane != 0) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (tex.width < 640 || tex.height < 360) VRR_REJECT(MADEIRA_VRR_SKIP_SMALL);
        if (tex.iosurface != NULL) VRR_REJECT(MADEIRA_VRR_SKIP_IOSURF); // Never intercept final CAMetalDrawable / IOSurface.
        if ((tex.usage & MTLTextureUsageRenderTarget) == 0) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (att.loadAction == MTLLoadActionLoad) VRR_REJECT(MADEIRA_VRR_SKIP_LOAD);
        if (att.storeAction != MTLStoreActionStore && att.storeAction != MTLStoreActionUnknown) {
            VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        }
        if (!vrrIsAllowedColorFormat(tex.pixelFormat)) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);

        if (nColors == 0) {
            logicalW = tex.width;
            logicalH = tex.height;
        } else if (tex.width != logicalW || tex.height != logicalH) {
            VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        }
        if (!vrrIsHDRFloatFormat(tex.pixelFormat)) allHDRFloat = NO;
        slots[nColors] = (uint8_t)i;
        stores[nColors] = (uint8_t)att.storeAction;
        colors[nColors] = tex;
        nColors++;
    }

    if (nColors == 0) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
    if ((desc.renderTargetWidth != 0 && desc.renderTargetWidth != logicalW) ||
        (desc.renderTargetHeight != 0 && desc.renderTargetHeight != logicalH)) {
        VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
    }

    MTLRenderPassDepthAttachmentDescriptor *dpAtt = desc.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *stAtt = desc.stencilAttachment;
    id<MTLTexture> depthTex = dpAtt ? dpAtt.texture : nil;
    id<MTLTexture> stencilTex = stAtt ? stAtt.texture : nil;
    BOOL needsDepthResolve = NO;
    uint8_t depthStoreAction = 0xff;

    if (depthTex == nil) {
        if (stencilTex != nil) VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
        // Case A: Deferred Lighting / Volumetric / HDR Post-Process (never 2D UI).
        if (!allHDRFloat) VRR_REJECT(MADEIRA_VRR_SKIP_SDR_NODP);
    } else {
        if (dpAtt.resolveTexture != nil || depthTex.sampleCount != 1) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
        if (dpAtt.level != 0 || dpAtt.slice != 0 || dpAtt.depthPlane != 0) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (depthTex.textureType != MTLTextureType2D) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (depthTex.width != logicalW || depthTex.height != logicalH) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
        if (dpAtt.loadAction == MTLLoadActionLoad) VRR_REJECT(MADEIRA_VRR_SKIP_DP_LOAD);

        if (dpAtt.storeAction == MTLStoreActionDontCare) {
            // Case B (Tier 1): Ephemeral depth (+ optional combined ephemeral stencil) -> memoryless shadow.
            if (stencilTex != nil) {
                if (stAtt.loadAction == MTLLoadActionLoad || stAtt.storeAction != MTLStoreActionDontCare) {
                    VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
                }
                if (stAtt.level != 0 || stAtt.slice != 0 || stAtt.depthPlane != 0) {
                    VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
                }
                if (stencilTex.textureType != MTLTextureType2D || stencilTex.sampleCount != 1) {
                    VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
                }
                if (stencilTex != depthTex) VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
            }
            needsDepthResolve = NO;
            depthStoreAction = (uint8_t)MTLStoreActionDontCare;
        } else if (dpAtt.storeAction == MTLStoreActionStore || dpAtt.storeAction == MTLStoreActionUnknown) {
            // Case B (Tier 2): Stored single-plane Depth32Float (Unity / UE forward & deferred) ->
            // private shadow depth + exact nearest-filter depth resolve into origDepth.
            if (stencilTex != nil) VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
            if (depthTex.pixelFormat != MTLPixelFormatDepth32Float) VRR_REJECT(MADEIRA_VRR_SKIP_DP_STORE);
            if (depthTex.iosurface != NULL) VRR_REJECT(MADEIRA_VRR_SKIP_IOSURF);
            if ((depthTex.usage & MTLTextureUsageRenderTarget) == 0) VRR_REJECT(MADEIRA_VRR_SKIP_OTHER);
#if TARGET_OS_IOS
            if (depthTex.storageMode == MTLStorageModeMemoryless) VRR_REJECT(MADEIRA_VRR_SKIP_DP_STORE);
#else
            if (@available(macOS 11.0, *)) {
                if (depthTex.storageMode == MTLStorageModeMemoryless) VRR_REJECT(MADEIRA_VRR_SKIP_DP_STORE);
            }
#endif
            needsDepthResolve = YES;
            depthStoreAction = (uint8_t)dpAtt.storeAction;
        } else {
            VRR_REJECT(MADEIRA_VRR_SKIP_DP_STORE);
        }
    }

    out->colorCount = nColors;
    out->logicalW = (uint32_t)logicalW;
    out->logicalH = (uint32_t)logicalH;
    out->colorSlot[0] = slots[0];
    out->colorSlot[1] = slots[1];
    out->storeAction[0] = stores[0];
    out->storeAction[1] = stores[1];
    out->depthStoreAction = depthStoreAction;
    out->origColor[0] = colors[0];
    out->origColor[1] = colors[1];
    out->origDepth = depthTex;
    out->hasCombinedStencil = (stencilTex != nil && stencilTex == depthTex);
    out->needsDepthResolve = needsDepthResolve;
    return YES;
}
#undef VRR_REJECT

static MadeiraVRRRateEntry *vrrGetOrBuildRateEntryLocked(MadeiraVRRContext *ctx,
                                                         id<MTLDevice> dev,
                                                         NSUInteger logicalW,
                                                         NSUInteger logicalH,
                                                         int ratePct) {
    ctx->lruClock++;
    for (MadeiraVRRRateEntry *e in ctx->rateCache) {
        if (e.device == dev && e.logicalW == logicalW && e.logicalH == logicalH && e.ratePct == ratePct) {
            e.lastUse = ctx->lruClock;
            return e;
        }
    }

    float rate = (ratePct <= 75) ? 0.75f : 0.85f;
    MTLRasterizationRateLayerDescriptor *layer =
        [[MTLRasterizationRateLayerDescriptor alloc] initWithSampleCount:MTLSizeMake(1, 1, 0)
                                                              horizontal:&rate
                                                                vertical:&rate];
    MTLRasterizationRateMapDescriptor *rrmDesc =
        [MTLRasterizationRateMapDescriptor rasterizationRateMapDescriptorWithScreenSize:MTLSizeMake(logicalW, logicalH, 0)
                                                                                  layer:layer];
    rrmDesc.label = [NSString stringWithFormat:@"MadeiraVRR_%lux%lu_%d",
                     (unsigned long)logicalW, (unsigned long)logicalH, ratePct];

    id<MTLRasterizationRateMap> rrm = [dev newRasterizationRateMapWithDescriptor:rrmDesc];
    if (!rrm) return nil;

    MTLSize physSize = [rrm physicalSizeForLayer:0];
    if (physSize.width == 0 || physSize.height == 0 ||
        (physSize.width >= logicalW && physSize.height >= logicalH)) {
        return nil;
    }

    MTLSizeAndAlign paramSA = [rrm parameterBufferSizeAndAlign];
    NSUInteger bufLen = paramSA.size > 0 ? paramSA.size : 256;
    id<MTLBuffer> paramBuf = [dev newBufferWithLength:bufLen options:MTLResourceStorageModeShared];
    if (!paramBuf) return nil;
    [rrm copyParameterDataToBuffer:paramBuf offset:0];

    MTLCoordinate2D mappedMax =
        [rrm mapScreenToPhysicalCoordinates:MTLCoordinate2DMake((float)logicalW, (float)logicalH)
                                   forLayer:0];
    float maxX = mappedMax.x > 1.0f ? mappedMax.x : (float)physSize.width;
    float maxY = mappedMax.y > 1.0f ? mappedMax.y : (float)physSize.height;
    if (maxX > (float)physSize.width) maxX = (float)physSize.width;
    if (maxY > (float)physSize.height) maxY = (float)physSize.height;

    MadeiraVRRRateEntry *entry = [[MadeiraVRRRateEntry alloc] init];
    entry.device = dev;
    entry.logicalW = logicalW;
    entry.logicalH = logicalH;
    entry.ratePct = ratePct;
    entry.physW = physSize.width;
    entry.physH = physSize.height;
    entry.mappedMaxX = maxX;
    entry.mappedMaxY = maxY;
    entry.rrm = rrm;
    entry.paramBuf = paramBuf;
    entry.lastUse = ctx->lruClock;

    if (ctx->rateCache.count >= kVRRMaxRateEntries) {
        NSUInteger evictIdx = 0;
        uint64_t oldest = UINT64_MAX;
        for (NSUInteger i = 0; i < ctx->rateCache.count; i++) {
            if (ctx->rateCache[i].lastUse < oldest) {
                oldest = ctx->rateCache[i].lastUse;
                evictIdx = i;
            }
        }
        [ctx->rateCache removeObjectAtIndex:evictIdx];
    }
    [ctx->rateCache addObject:entry];
    return entry;
}

static id<MTLTexture> vrrAcquireShadowColorLocked(MadeiraVRRContext *ctx,
                                                  id<MTLDevice> dev,
                                                  NSUInteger physW,
                                                  NSUInteger physH,
                                                  MTLPixelFormat fmt,
                                                  id<MTLTexture> excludeTex,
                                                  int32_t *outPoolIdx) {
    ctx->lruClock++;
    NSUInteger count = ctx->colorPool.count;
    NSUInteger start = count > 0 ? (ctx->colorRoundRobin++ % count) : 0;
    for (NSUInteger step = 0; step < count; step++) {
        NSUInteger idx = (start + step) % count;
        MadeiraVRRTextureSlot *slot = ctx->colorPool[idx];
        if (!slot.inUse && slot.device == dev && slot.width == physW && slot.height == physH &&
            slot.pixelFormat == fmt && slot.texture != excludeTex) {
            slot.lastUse = ctx->lruClock;
            if (outPoolIdx) *outPoolIdx = (int32_t)idx;
            return slot.texture;
        }
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:physW
                                                                                 height:physH
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;

    MadeiraVRRTextureSlot *slot = [[MadeiraVRRTextureSlot alloc] init];
    slot.device = dev;
    slot.width = physW;
    slot.height = physH;
    slot.pixelFormat = fmt;
    slot.isDepth = NO;
    slot.inUse = NO;
    slot.texture = tex;
    slot.lastUse = ctx->lruClock;

    if (ctx->colorPool.count >= kVRRMaxColorSlots) {
        NSInteger evictIdx = -1;
        uint64_t oldest = UINT64_MAX;
        for (NSUInteger i = 0; i < ctx->colorPool.count; i++) {
            MadeiraVRRTextureSlot *cand = ctx->colorPool[i];
            if (!cand.inUse && cand.texture != excludeTex && cand.lastUse < oldest) {
                oldest = cand.lastUse;
                evictIdx = (NSInteger)i;
            }
        }
        if (evictIdx >= 0) {
            ctx->colorPool[(NSUInteger)evictIdx] = slot;
            if (outPoolIdx) *outPoolIdx = (int32_t)evictIdx;
            return tex;
        }
    }
    [ctx->colorPool addObject:slot];
    if (outPoolIdx) *outPoolIdx = (int32_t)(ctx->colorPool.count - 1);
    return tex;
}

static id<MTLTexture> vrrAcquireShadowDepthLocked(MadeiraVRRContext *ctx,
                                                  id<MTLDevice> dev,
                                                  NSUInteger physW,
                                                  NSUInteger physH,
                                                  MTLPixelFormat fmt) {
    ctx->lruClock++;
    for (MadeiraVRRTextureSlot *slot in ctx->depthPool) {
        if (slot.device == dev && slot.width == physW && slot.height == physH && slot.pixelFormat == fmt) {
            slot.lastUse = ctx->lruClock;
            return slot.texture;
        }
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:physW
                                                                                 height:physH
                                                                              mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
#if TARGET_OS_IOS
    td.storageMode = MTLStorageModeMemoryless;
#else
    if (@available(macOS 11.0, *)) {
        td.storageMode = [dev supportsFamily:MTLGPUFamilyApple1]
            ? MTLStorageModeMemoryless : MTLStorageModePrivate;
    } else {
        td.storageMode = MTLStorageModePrivate;
    }
#endif
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;

    MadeiraVRRTextureSlot *slot = [[MadeiraVRRTextureSlot alloc] init];
    slot.device = dev;
    slot.width = physW;
    slot.height = physH;
    slot.pixelFormat = fmt;
    slot.isDepth = YES;
    slot.inUse = NO;
    slot.texture = tex;
    slot.lastUse = ctx->lruClock;

    if (ctx->depthPool.count >= kVRRMaxDepthSlots) {
        NSUInteger evictIdx = 0;
        uint64_t oldest = UINT64_MAX;
        for (NSUInteger i = 0; i < ctx->depthPool.count; i++) {
            if (ctx->depthPool[i].lastUse < oldest) {
                oldest = ctx->depthPool[i].lastUse;
                evictIdx = i;
            }
        }
        ctx->depthPool[evictIdx] = slot;
        return tex;
    }
    [ctx->depthPool addObject:slot];
    return tex;
}

static id<MTLTexture> vrrAcquireShadowPrivateDepthLocked(MadeiraVRRContext *ctx,
                                                         id<MTLDevice> dev,
                                                         NSUInteger physW,
                                                         NSUInteger physH,
                                                         MTLPixelFormat fmt,
                                                         int32_t *outPoolIdx) {
    ctx->lruClock++;
    NSUInteger count = ctx->privateDepthPool.count;
    NSUInteger start = count > 0 ? (ctx->depthRoundRobin++ % count) : 0;
    for (NSUInteger step = 0; step < count; step++) {
        NSUInteger idx = (start + step) % count;
        MadeiraVRRTextureSlot *slot = ctx->privateDepthPool[idx];
        if (!slot.inUse && slot.device == dev && slot.width == physW && slot.height == physH &&
            slot.pixelFormat == fmt) {
            slot.lastUse = ctx->lruClock;
            if (outPoolIdx) *outPoolIdx = (int32_t)idx;
            return slot.texture;
        }
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:physW
                                                                                 height:physH
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return nil;

    MadeiraVRRTextureSlot *slot = [[MadeiraVRRTextureSlot alloc] init];
    slot.device = dev;
    slot.width = physW;
    slot.height = physH;
    slot.pixelFormat = fmt;
    slot.isDepth = YES;
    slot.inUse = NO;
    slot.texture = tex;
    slot.lastUse = ctx->lruClock;

    if (ctx->privateDepthPool.count >= kVRRMaxPrivateDepthSlots) {
        NSInteger evictIdx = -1;
        uint64_t oldest = UINT64_MAX;
        for (NSUInteger i = 0; i < ctx->privateDepthPool.count; i++) {
            MadeiraVRRTextureSlot *cand = ctx->privateDepthPool[i];
            if (!cand.inUse && cand.lastUse < oldest) {
                oldest = cand.lastUse;
                evictIdx = (NSInteger)i;
            }
        }
        if (evictIdx >= 0) {
            ctx->privateDepthPool[(NSUInteger)evictIdx] = slot;
            if (outPoolIdx) *outPoolIdx = (int32_t)evictIdx;
            return tex;
        }
    }
    [ctx->privateDepthPool addObject:slot];
    if (outPoolIdx) *outPoolIdx = (int32_t)(ctx->privateDepthPool.count - 1);
    return tex;
}

static MadeiraVRRPipelineCache *vrrEnsurePipelineCacheLocked(MadeiraVRRContext *ctx,
                                                             id<MTLDevice> dev) {
    if (ctx->pipeCache && ctx->pipeCache.device == dev) return ctx->pipeCache;
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(kMadeiraVRRMSL) options:opts error:&err];
    if (!lib) {
        fprintf(stderr, "[vrr] failed to compile resolve shader: %s\n",
                err.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"vrr_resolve_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"vrr_resolve_fs"];
    id<MTLFunction> dfs = [lib newFunctionWithName:@"vrr_resolve_depth_fs"];
    if (!vs || !fs || !dfs) return nil;
    MadeiraVRRPipelineCache *pc = [[MadeiraVRRPipelineCache alloc] init];
    pc.device = dev;
    pc.library = lib;
    pc.vsFunc = vs;
    pc.fsFunc = fs;
    pc.depthFsFunc = dfs;
    pc.psos = [NSMutableDictionary dictionaryWithCapacity:8];
    ctx->pipeCache = pc;
    return pc;
}

static id<MTLRenderPipelineState> vrrGetResolvePSOLocked(MadeiraVRRContext *ctx,
                                                         id<MTLDevice> dev,
                                                         MTLPixelFormat fmt) {
    MadeiraVRRPipelineCache *pc = vrrEnsurePipelineCacheLocked(ctx, dev);
    if (!pc) return nil;

    NSNumber *key = @((NSUInteger)fmt);
    id<MTLRenderPipelineState> cached = pc.psos[key];
    if (cached) return cached;

    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = [NSString stringWithFormat:@"MadeiraVRRResolve_%lu", (unsigned long)fmt];
    pd.vertexFunction = pc.vsFunc;
    pd.fragmentFunction = pc.fsFunc;
    pd.colorAttachments[0].pixelFormat = fmt;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "[vrr] failed to create resolve PSO for fmt %lu: %s\n",
                (unsigned long)fmt, err.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    pc.psos[key] = pso;
    return pso;
}

static MadeiraVRRPipelineCache *vrrGetDepthResolveCacheLocked(MadeiraVRRContext *ctx,
                                                              id<MTLDevice> dev) {
    MadeiraVRRPipelineCache *pc = vrrEnsurePipelineCacheLocked(ctx, dev);
    if (!pc) return nil;
    if (!pc.depthPso) {
        MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.label = @"MadeiraVRRResolveDepth";
        pd.vertexFunction = pc.vsFunc;
        pd.fragmentFunction = pc.depthFsFunc;
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        NSError *err = nil;
        id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pso) {
            fprintf(stderr, "[vrr] failed to create depth resolve PSO: %s\n",
                    err.localizedDescription.UTF8String ?: "unknown");
            return nil;
        }
        pc.depthPso = pso;
    }
    if (!pc.depthStencilState) {
        MTLDepthStencilDescriptor *dsd = [[MTLDepthStencilDescriptor alloc] init];
        dsd.label = @"MadeiraVRRResolveDepthDSS";
        dsd.depthCompareFunction = MTLCompareFunctionAlways;
        dsd.depthWriteEnabled = YES;
        pc.depthStencilState = [dev newDepthStencilStateWithDescriptor:dsd];
    }
    return (pc.depthPso && pc.depthStencilState) ? pc : nil;
}

static void vrrSetSlotInUseLocked(NSMutableArray<MadeiraVRRTextureSlot *> *pool,
                                  int32_t hintIdx,
                                  id<MTLTexture> tex,
                                  BOOL inUse) {
    if (!pool || !tex) return;
    if (hintIdx >= 0 && (NSUInteger)hintIdx < pool.count) {
        MadeiraVRRTextureSlot *s = pool[(NSUInteger)hintIdx];
        if (s.texture == tex) {
            s.inUse = inUse;
            return;
        }
    }
    for (MadeiraVRRTextureSlot *s in pool) {
        if (s.texture == tex) {
            s.inUse = inUse;
            return;
        }
    }
}

static void vrrReleasePassSlotsLocked(MadeiraVRRContext *ctx, MadeiraVRRActivePass *pass) {
    if (!ctx || !pass) return;
    vrrSetSlotInUseLocked(ctx->colorPool, pass.shadowPoolIdx0, pass.shadowColor0, NO);
    if (pass.colorCount > 1) {
        vrrSetSlotInUseLocked(ctx->colorPool, pass.shadowPoolIdx1, pass.shadowColor1, NO);
    }
    if (pass.needsDepthResolve && pass.shadowDepth) {
        vrrSetSlotInUseLocked(ctx->privateDepthPool, pass.shadowDepthPoolIdx, pass.shadowDepth, NO);
    }
}

static void vrrMaybeLogLocked(MadeiraVRRContext *ctx, int mode, int activeRate, double now, BOOL sleeping) {
    double interval = sleeping ? 15.0 : 5.0;
    if (now - ctx->lastLogTime < interval) return;
    uint64_t skipped = atomic_load_explicit(&g_vrr_total_skipped, memory_order_relaxed);
    if (ctx->totalPasses == 0 && skipped == 0) return;
    ctx->lastLogTime = now;

    const char *topName = NULL;
    uint64_t topCount = 0;
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        uint64_t c = atomic_load_explicit(&g_vrr_skip_reasons[i], memory_order_relaxed);
        if (c > topCount) {
            topCount = c;
            topName = kVRRSkipReasonNames[i];
        }
    }

    char suffix[96];
    suffix[0] = '\0';
    size_t pos = 0;
    if (sleeping) {
        int n = snprintf(suffix + pos, sizeof(suffix) - pos, " sleep=1");
        if (n > 0 && (size_t)n < sizeof(suffix) - pos) pos += (size_t)n;
    }
    if (topName && topCount > 0 && (ctx->totalPasses == 0 || sleeping || skipped > 0)) {
        int n = snprintf(suffix + pos, sizeof(suffix) - pos, " skip_top=%s:%llu",
                         topName, (unsigned long long)topCount);
        if (n > 0 && (size_t)n < sizeof(suffix) - pos) pos += (size_t)n;
    }

    if (suffix[0] != '\0') {
        fprintf(stderr,
                "[vrr] mode=%d rate=%d%% passes=%llu skipped=%llu resolve_ms=%.2f gpu_pct=%.0f sw=%llu%s\n",
                mode, activeRate,
                (unsigned long long)ctx->totalPasses,
                (unsigned long long)skipped,
                ctx->resolveMsEma,
                ctx->gpuPctEma >= 0.0 ? ctx->gpuPctEma : 0.0,
                (unsigned long long)ctx->autoSwitches,
                suffix);
    } else {
        fprintf(stderr,
                "[vrr] mode=%d rate=%d%% passes=%llu skipped=%llu resolve_ms=%.2f gpu_pct=%.0f sw=%llu\n",
                mode, activeRate,
                (unsigned long long)ctx->totalPasses,
                (unsigned long long)skipped,
                ctx->resolveMsEma,
                ctx->gpuPctEma >= 0.0 ? ctx->gpuPctEma : 0.0,
                (unsigned long long)ctx->autoSwitches);
    }
}

static void vrrStepFrameLocked(MadeiraVRRContext *ctx, double now) {
    int mode = vrrCurrentMode();
    uint64_t passesThisFrame = atomic_exchange_explicit(&g_vrr_frame_eligible_passes, 0, memory_order_relaxed);
    int hadEligible = (passesThisFrame > 0) ? 1 : 0;
    atomic_store_explicit(&g_vrr_hud_passes, (int)(passesThisFrame > 9999 ? 9999 : passesThisFrame), memory_order_relaxed);

    if (mode == MADEIRA_VRR_MODE_OFF) {
        vrrSyncMeterLocked(ctx, mode);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
        return;
    }

    int activeRate = 100;
    BOOL sleeping = NO;
    if (mode == MADEIRA_VRR_MODE_BALANCED) {
        vrrSyncMeterLocked(ctx, mode);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        activeRate = 85;
    } else if (mode == MADEIRA_VRR_MODE_PERFORMANCE) {
        vrrSyncMeterLocked(ctx, mode);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        activeRate = 75;
    } else { // MADEIRA_VRR_MODE_AUTO
        if (ctx->autoState.sleeping && !hadEligible) {
            vrrSyncMeterLocked(ctx, mode);
            atomic_store_explicit(&g_vrr_hud_sleeping, 1, memory_order_relaxed);
            atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
            vrrMaybeLogLocked(ctx, mode, 100, now, YES);
            return;
        }
        vrrSyncMeterLocked(ctx, mode);
        double busy = 0.0;
        uint64_t bufs = 0;
        if (vrrSampleGpuMeter(&busy, &bufs)) {
            if (ctx->gpuMeterLastWall > 0.0) {
                double wallDt = now - ctx->gpuMeterLastWall;
                if (wallDt >= 0.20) {
                    if (bufs > ctx->gpuMeterLastBufs) {
                        double used = busy - ctx->gpuMeterLastBusy;
                        if (used < 0.0) used = 0.0;
                        double pct = (used / wallDt) * 100.0;
                        if (pct > 100.0) pct = 100.0;
                        ctx->gpuPctEma = (ctx->gpuPctEma >= 0.0)
                            ? (ctx->gpuPctEma * 0.65 + pct * 0.35) : pct;
                    }
                    ctx->gpuMeterLastBusy = busy;
                    ctx->gpuMeterLastBufs = bufs;
                    ctx->gpuMeterLastWall = now;
                }
            } else {
                ctx->gpuMeterLastBusy = busy;
                ctx->gpuMeterLastBufs = bufs;
                ctx->gpuMeterLastWall = now;
            }
        }
        int thermal = atomic_load_explicit(&g_vrr_thermal_state, memory_order_relaxed);
        int prevRate = ctx->autoState.initialized ? ctx->autoState.rate_pct : 100;
        activeRate = madeira_vrr_auto_step(&ctx->autoState, ctx->gpuPctEma, thermal,
                                           hadEligible, now, 1.5);
        if (activeRate != prevRate) {
            ctx->autoSwitches++;
            fprintf(stderr, "[vrr] auto switch %d%% -> %d%% (gpu=%.0f%% thermal=%s)\n",
                    prevRate, activeRate,
                    ctx->gpuPctEma >= 0.0 ? ctx->gpuPctEma : 0.0,
                    vrrThermalName(thermal));
        }
        vrrSyncMeterLocked(ctx, mode);
        sleeping = ctx->autoState.sleeping ? YES : NO;
        atomic_store_explicit(&g_vrr_hud_sleeping, sleeping ? 1 : 0, memory_order_relaxed);
    }

    atomic_store_explicit(&g_vrr_active_rate_pct, activeRate, memory_order_relaxed);
    vrrMaybeLogLocked(ctx, mode, activeRate, now, sleeping);
}

// ---- Public C / Swift runtime controls ----

int madeira_vrr_is_supported(void) {
    int cached = atomic_load_explicit(&g_vrr_supported_cache, memory_order_relaxed);
    if (cached >= 0) return cached;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    return vrrDeviceSupported(dev);
}

int madeira_vrr_active_rate_pct(void) {
    if (vrrCurrentMode() == MADEIRA_VRR_MODE_OFF) return 100;
    return atomic_load_explicit(&g_vrr_active_rate_pct, memory_order_relaxed);
}

void madeira_vrr_hud_status(MadeiraVRRHUDStatus *out) {
    if (!out) return;
    int mode = vrrCurrentMode();
    out->mode = mode;
    out->rate_pct = (mode == MADEIRA_VRR_MODE_OFF)
        ? 100 : atomic_load_explicit(&g_vrr_active_rate_pct, memory_order_relaxed);
    out->sleeping = (mode == MADEIRA_VRR_MODE_AUTO)
        ? atomic_load_explicit(&g_vrr_hud_sleeping, memory_order_relaxed) : 0;
    out->active_passes = (mode == MADEIRA_VRR_MODE_OFF)
        ? 0 : atomic_load_explicit(&g_vrr_hud_passes, memory_order_relaxed);
    out->supported = madeira_vrr_is_supported();
}

void madeira_vrr_get_stats(MadeiraVRRStats *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->total_skipped = atomic_load_explicit(&g_vrr_total_skipped, memory_order_relaxed);
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        out->skip_counts[i] = atomic_load_explicit(&g_vrr_skip_reasons[i], memory_order_relaxed);
    }
    out->present_frames = atomic_load_explicit(&g_vrr_present_frame, memory_order_relaxed);
    out->saw_present = atomic_load_explicit(&g_vrr_saw_present, memory_order_relaxed);
    out->sleeping = atomic_load_explicit(&g_vrr_hud_sleeping, memory_order_relaxed);
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        out->total_passes = g_vrr->totalPasses;
        out->total_depth_resolves = g_vrr->totalDepthResolves;
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_set_live_mode(int mode) {
    vrrEnsureObservers();
    int clamped = mode < 0 ? -1 : (mode > 3 ? 3 : mode);
    atomic_store_explicit(&g_vrr_env_mode_cache, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_live_mode, clamped, memory_order_relaxed);
    int eff = vrrCurrentMode();
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    if (eff == MADEIRA_VRR_MODE_OFF) {
        atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_hud_passes, 0, memory_order_relaxed);
    } else if (eff == MADEIRA_VRR_MODE_BALANCED) {
        atomic_store_explicit(&g_vrr_active_rate_pct, 85, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
    } else if (eff == MADEIRA_VRR_MODE_PERFORMANCE) {
        atomic_store_explicit(&g_vrr_active_rate_pct, 75, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
    } else {
        ctx->autoState.sleeping = 0;
        ctx->autoState.idle_frames = 0;
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        int cur = ctx->autoState.initialized ? ctx->autoState.rate_pct : 100;
        atomic_store_explicit(&g_vrr_active_rate_pct, cur, memory_order_relaxed);
    }
    vrrSyncMeterLocked(ctx, eff);
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_release_memory(void) {
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        NSMutableIndexSet *dropColor = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < g_vrr->colorPool.count; i++) {
            if (!g_vrr->colorPool[i].inUse) [dropColor addIndex:i];
        }
        [g_vrr->colorPool removeObjectsAtIndexes:dropColor];
        NSMutableIndexSet *dropPrivDepth = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < g_vrr->privateDepthPool.count; i++) {
            if (!g_vrr->privateDepthPool[i].inUse) [dropPrivDepth addIndex:i];
        }
        [g_vrr->privateDepthPool removeObjectsAtIndexes:dropPrivDepth];
        [g_vrr->depthPool removeAllObjects];
        if (g_vrr->activePasses.count == 0) {
            [g_vrr->rateCache removeAllObjects];
            g_vrr->pipeCache = nil;
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_reset_session(void) {
    atomic_store_explicit(&g_vrr_live_mode, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_env_mode_cache, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_hud_passes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_saw_present, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_meter_active, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_present_frame, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_frame_eligible_passes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_total_skipped, 0, memory_order_relaxed);
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        atomic_store_explicit(&g_vrr_skip_reasons[i], 0, memory_order_relaxed);
    }
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        [g_vrr->activePasses removeAllObjects];
        atomic_store_explicit(&g_vrr_active_encoders, 0, memory_order_relaxed);
        [g_vrr->colorPool removeAllObjects];
        [g_vrr->depthPool removeAllObjects];
        [g_vrr->privateDepthPool removeAllObjects];
        [g_vrr->rateCache removeAllObjects];
        g_vrr->pipeCache = nil;
        memset(&g_vrr->autoState, 0, sizeof(g_vrr->autoState));
        g_vrr->autoState.rate_pct = 100;
        g_vrr->gpuMeterLastBusy = 0.0;
        g_vrr->gpuMeterLastBufs = 0;
        g_vrr->gpuMeterLastWall = 0.0;
        g_vrr->gpuPctEma = -1.0;
        g_vrr->totalPasses = 0;
        g_vrr->totalDepthResolves = 0;
        g_vrr->autoSwitches = 0;
        g_vrr->resolveMsEma = 0.0;
        g_vrr->sawPresent = NO;
        g_vrr->lastPresentTime = 0.0;
        g_vrr->lastLogTime = vrrNow();
        vrrSyncMeterLocked(g_vrr, MADEIRA_VRR_MODE_OFF);
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

// ---- DXMT weak hooks ----

int madeira_vrr_prepare_render_pass(id<MTLCommandBuffer> cb,
                                    MTLRenderPassDescriptor *desc,
                                    void *out_token_buf,
                                    size_t token_cap) {
    int mode = vrrCurrentMode();
    if (mode == MADEIRA_VRR_MODE_OFF) return 0;

    // Zero-cost sleep fastpath: while Smart Auto is sleeping, only probe 1 in 16 frames
    // so 15/16 frames skip all Obj-C descriptor traversal and mutex traffic completely.
    int sleepingNow = 0;
    if (mode == MADEIRA_VRR_MODE_AUTO) {
        sleepingNow = atomic_load_explicit(&g_vrr_hud_sleeping, memory_order_relaxed);
        if (sleepingNow != 0) {
            uint64_t frame = atomic_load_explicit(&g_vrr_present_frame, memory_order_relaxed);
            if ((frame & (uint64_t)(MADEIRA_VRR_SLEEP_PROBE_INTERVAL - 1)) != 0) {
                return 0;
            }
        }
    }

    if (!cb || !desc || !out_token_buf || token_cap < sizeof(MadeiraVRRPassToken)) return 0;

    id<MTLDevice> dev = cb.device;
    if (!vrrDeviceSupported(dev)) return 0;
    vrrEnsureObservers();

    VRREligibleInfo elig;
    memset(&elig, 0, sizeof(elig));
    int skipReason = MADEIRA_VRR_SKIP_OTHER;
    if (!vrrEvaluateDescriptor(desc, &elig, &skipReason)) {
        vrrRecordSkip(skipReason);
        return 0;
    }

    atomic_fetch_add_explicit(&g_vrr_frame_eligible_passes, 1, memory_order_relaxed);

    // Zero-lock 1.00x fastpath in Smart Auto once awake and metering is active.
    if (mode == MADEIRA_VRR_MODE_AUTO && !sleepingNow &&
        atomic_load_explicit(&g_vrr_meter_active, memory_order_relaxed) != 0 &&
        atomic_load_explicit(&g_vrr_active_rate_pct, memory_order_relaxed) >= 100) {
        return 0;
    }

    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    if (mode == MADEIRA_VRR_MODE_AUTO && ctx->autoState.sleeping) {
        ctx->autoState.sleeping = 0;
        ctx->autoState.idle_frames = 0;
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        vrrSyncMeterLocked(ctx, mode);
    }

    int ratePct = 100;
    if (mode == MADEIRA_VRR_MODE_BALANCED) ratePct = 85;
    else if (mode == MADEIRA_VRR_MODE_PERFORMANCE) ratePct = 75;
    else if (mode == MADEIRA_VRR_MODE_AUTO) {
        ratePct = ctx->autoState.initialized ? ctx->autoState.rate_pct : 100;
        vrrSyncMeterLocked(ctx, mode);
    }
    atomic_store_explicit(&g_vrr_active_rate_pct, ratePct, memory_order_relaxed);

    if (ratePct >= 100) {
        // 1.00x: zero shadow textures, zero Resolve overhead.
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }

    MadeiraVRRRateEntry *rateEntry = vrrGetOrBuildRateEntryLocked(ctx, dev, elig.logicalW, elig.logicalH, ratePct);
    if (!rateEntry) {
        vrrRecordSkip(MADEIRA_VRR_SKIP_OTHER);
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }

    int32_t poolIdx0 = -1, poolIdx1 = -1, depthPoolIdx = -1;
    id<MTLTexture> shadow0 = vrrAcquireShadowColorLocked(
        ctx, dev, rateEntry.physW, rateEntry.physH, elig.origColor[0].pixelFormat, nil, &poolIdx0);
    if (!shadow0) {
        vrrRecordSkip(MADEIRA_VRR_SKIP_OTHER);
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }
    id<MTLTexture> shadow1 = nil;
    if (elig.colorCount > 1) {
        shadow1 = vrrAcquireShadowColorLocked(
            ctx, dev, rateEntry.physW, rateEntry.physH, elig.origColor[1].pixelFormat, shadow0, &poolIdx1);
        if (!shadow1) {
            vrrRecordSkip(MADEIRA_VRR_SKIP_OTHER);
            pthread_mutex_unlock(&g_vrr_mu);
            return 0;
        }
    }

    id<MTLTexture> shadowDepth = nil;
    if (elig.origDepth != nil) {
        if (elig.needsDepthResolve) {
            shadowDepth = vrrAcquireShadowPrivateDepthLocked(
                ctx, dev, rateEntry.physW, rateEntry.physH, elig.origDepth.pixelFormat, &depthPoolIdx);
        } else {
            shadowDepth = vrrAcquireShadowDepthLocked(
                ctx, dev, rateEntry.physW, rateEntry.physH, elig.origDepth.pixelFormat);
        }
        if (!shadowDepth) {
            vrrRecordSkip(MADEIRA_VRR_SKIP_OTHER);
            pthread_mutex_unlock(&g_vrr_mu);
            return 0;
        }
    }

    // Mutate descriptor to render into the physical shadow textures under RRM.
    desc.rasterizationRateMap = rateEntry.rrm;
    desc.renderTargetWidth = elig.logicalW;
    desc.renderTargetHeight = elig.logicalH;
    desc.colorAttachments[elig.colorSlot[0]].texture = shadow0;
    if (elig.colorCount > 1) {
        desc.colorAttachments[elig.colorSlot[1]].texture = shadow1;
    }
    if (shadowDepth != nil) {
        desc.depthAttachment.texture = shadowDepth;
        if (elig.hasCombinedStencil) {
            desc.stencilAttachment.texture = shadowDepth;
        }
    }

    MadeiraVRRPassToken tok;
    memset(&tok, 0, sizeof(tok));
    tok.magic = VRR_TOKEN_MAGIC;
    tok.colorCount = elig.colorCount;
    tok.ratePct = (uint32_t)ratePct;
    tok.logicalW = elig.logicalW;
    tok.logicalH = elig.logicalH;
    tok.physW = (uint32_t)rateEntry.physW;
    tok.physH = (uint32_t)rateEntry.physH;
    tok.mappedMaxX = rateEntry.mappedMaxX;
    tok.mappedMaxY = rateEntry.mappedMaxY;
    tok.colorSlot[0] = elig.colorSlot[0];
    tok.colorSlot[1] = elig.colorSlot[1];
    tok.initialStoreAction[0] = elig.storeAction[0];
    tok.initialStoreAction[1] = elig.storeAction[1];
    tok.needsDepthResolve = elig.needsDepthResolve ? 1 : 0;
    tok.depthStoreAction = elig.depthStoreAction;
    tok.shadowPoolIdx[0] = poolIdx0;
    tok.shadowPoolIdx[1] = poolIdx1;
    tok.shadowDepthPoolIdx = depthPoolIdx;
    tok.origColor[0] = (__bridge void *)elig.origColor[0];
    tok.origColor[1] = (__bridge void *)elig.origColor[1];
    tok.shadowColor[0] = (__bridge void *)shadow0;
    tok.shadowColor[1] = (__bridge void *)shadow1;
    tok.origDepth = elig.needsDepthResolve ? (__bridge void *)elig.origDepth : NULL;
    tok.shadowDepth = elig.needsDepthResolve ? (__bridge void *)shadowDepth : NULL;
    tok.paramBuf = (__bridge void *)rateEntry.paramBuf;
    tok.device = (__bridge void *)dev;
    memcpy(out_token_buf, &tok, sizeof(tok));

    ctx->totalPasses++;
    pthread_mutex_unlock(&g_vrr_mu);
    return 1;
}

void madeira_vrr_register_encoder(id<MTLRenderCommandEncoder> enc,
                                  id<MTLCommandBuffer> cb,
                                  const void *token_buf) {
    if (!enc || !cb || !token_buf) return;
    MadeiraVRRPassToken tok;
    memcpy(&tok, token_buf, sizeof(tok));
    if (tok.magic != VRR_TOKEN_MAGIC || tok.colorCount == 0 || tok.colorCount > 2) return;

    MadeiraVRRActivePass *pass = [[MadeiraVRRActivePass alloc] init];
    pass.encKey = (uintptr_t)(__bridge void *)enc;
    pass.cbKey = (uintptr_t)(__bridge void *)cb;
    pass.cb = cb;
    pass.device = (__bridge id<MTLDevice>)tok.device;
    pass.paramBuf = (__bridge id<MTLBuffer>)tok.paramBuf;
    pass.colorCount = tok.colorCount;
    pass.logicalW = tok.logicalW;
    pass.logicalH = tok.logicalH;
    pass.physW = tok.physW;
    pass.physH = tok.physH;
    pass.mappedMaxX = tok.mappedMaxX;
    pass.mappedMaxY = tok.mappedMaxY;
    pass.colorSlot0 = tok.colorSlot[0];
    pass.colorSlot1 = tok.colorSlot[1];
    pass.needsDepthResolve = tok.needsDepthResolve != 0;
    pass.skipDepthResolve = NO;
    pass.shadowPoolIdx0 = tok.shadowPoolIdx[0];
    pass.shadowPoolIdx1 = tok.shadowPoolIdx[1];
    pass.shadowDepthPoolIdx = tok.shadowDepthPoolIdx;
    pass.origColor0 = (__bridge id<MTLTexture>)tok.origColor[0];
    pass.origColor1 = tok.colorCount > 1 ? (__bridge id<MTLTexture>)tok.origColor[1] : nil;
    pass.shadowColor0 = (__bridge id<MTLTexture>)tok.shadowColor[0];
    pass.shadowColor1 = tok.colorCount > 1 ? (__bridge id<MTLTexture>)tok.shadowColor[1] : nil;
    pass.origDepth = pass.needsDepthResolve ? (__bridge id<MTLTexture>)tok.origDepth : nil;
    pass.shadowDepth = pass.needsDepthResolve ? (__bridge id<MTLTexture>)tok.shadowDepth : nil;

    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    vrrSetSlotInUseLocked(ctx->colorPool, pass.shadowPoolIdx0, pass.shadowColor0, YES);
    if (pass.colorCount > 1) {
        vrrSetSlotInUseLocked(ctx->colorPool, pass.shadowPoolIdx1, pass.shadowColor1, YES);
    }
    if (pass.needsDepthResolve && pass.shadowDepth) {
        vrrSetSlotInUseLocked(ctx->privateDepthPool, pass.shadowDepthPoolIdx, pass.shadowDepth, YES);
    }
    [ctx->activePasses addObject:pass];
    atomic_fetch_add_explicit(&g_vrr_active_encoders, 1, memory_order_release);
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_note_store_actions(id<MTLRenderCommandEncoder> enc,
                                    const uint8_t color_actions[8],
                                    uint8_t depth_action) {
    if (!enc) return;
    if (!color_actions && depth_action == 0xff) return;
    if (atomic_load_explicit(&g_vrr_active_encoders, memory_order_acquire) == 0) return;

    uintptr_t key = (uintptr_t)(__bridge void *)enc;
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        for (MadeiraVRRActivePass *pass in g_vrr->activePasses) {
            if (pass.encKey == key) {
                if (color_actions) {
                    uint8_t a0 = color_actions[pass.colorSlot0];
                    if (a0 != 0xff) {
                        pass.skipResolve0 = (a0 == (uint8_t)MTLStoreActionDontCare);
                    }
                    if (pass.colorCount > 1) {
                        uint8_t a1 = color_actions[pass.colorSlot1];
                        if (a1 != 0xff) {
                            pass.skipResolve1 = (a1 == (uint8_t)MTLStoreActionDontCare);
                        }
                    }
                }
                if (depth_action != 0xff && pass.needsDepthResolve) {
                    pass.skipDepthResolve = (depth_action == (uint8_t)MTLStoreActionDontCare);
                }
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_after_end_encoding(id<MTLCommandEncoder> enc) {
    if (!enc) return;
    if (atomic_load_explicit(&g_vrr_active_encoders, memory_order_acquire) == 0) return;

    uintptr_t key = (uintptr_t)(__bridge void *)enc;
    MadeiraVRRActivePass *pass = nil;
    id<MTLRenderPipelineState> pso0 = nil;
    id<MTLRenderPipelineState> pso1 = nil;
    id<MTLRenderPipelineState> depthPso = nil;
    id<MTLDepthStencilState> depthDss = nil;

    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        for (NSUInteger i = 0; i < g_vrr->activePasses.count; i++) {
            MadeiraVRRActivePass *cand = g_vrr->activePasses[i];
            if (cand.encKey == key) {
                pass = cand;
                [g_vrr->activePasses removeObjectAtIndex:i];
                atomic_fetch_sub_explicit(&g_vrr_active_encoders, 1, memory_order_relaxed);
                break;
            }
        }
        if (pass) {
            if (!pass.skipResolve0 && pass.origColor0 && pass.shadowColor0) {
                pso0 = vrrGetResolvePSOLocked(g_vrr, pass.device, pass.origColor0.pixelFormat);
            }
            if (pass.colorCount > 1 && !pass.skipResolve1 && pass.origColor1 && pass.shadowColor1) {
                pso1 = vrrGetResolvePSOLocked(g_vrr, pass.device, pass.origColor1.pixelFormat);
            }
            if (pass.needsDepthResolve && !pass.skipDepthResolve && pass.origDepth && pass.shadowDepth) {
                MadeiraVRRPipelineCache *pc = vrrGetDepthResolveCacheLocked(g_vrr, pass.device);
                if (pc) {
                    depthPso = pc.depthPso;
                    depthDss = pc.depthStencilState;
                }
            }
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);

    if (!pass) return;

    double t0 = vrrNow();
    MadeiraVRRResolveUniforms u;
    u.invPhysSize[0] = 1.0f / (float)pass.physW;
    u.invPhysSize[1] = 1.0f / (float)pass.physH;
    u.maxPhysCoord[0] = fmaxf(0.5f, pass.mappedMaxX - 0.5f);
    u.maxPhysCoord[1] = fmaxf(0.5f, pass.mappedMaxY - 0.5f);
    MTLViewport vp = {0.0, 0.0, (double)pass.logicalW, (double)pass.logicalH, 0.0, 1.0};

    id<MTLTexture> origs[2] = {pass.origColor0, pass.origColor1};
    id<MTLTexture> shadows[2] = {pass.shadowColor0, pass.shadowColor1};
    id<MTLRenderPipelineState> psos[2] = {pso0, pso1};
    BOOL skips[2] = {pass.skipResolve0, pass.skipResolve1};
    BOOL didResolve = NO;
    BOOL didDepthResolve = NO;

    for (uint32_t k = 0; k < pass.colorCount; k++) {
        if (skips[k] || !psos[k] || !origs[k] || !shadows[k]) continue;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = origs[k];
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> renc = [pass.cb renderCommandEncoderWithDescriptor:rp];
        if (!renc) continue;
        [renc setLabel:@"MadeiraVRRResolve"];
        [renc setRenderPipelineState:psos[k]];
        [renc setViewport:vp];
        [renc setFragmentTexture:shadows[k] atIndex:0];
        [renc setFragmentBuffer:pass.paramBuf offset:0 atIndex:0];
        [renc setFragmentBytes:&u length:sizeof(u) atIndex:1];
        [renc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [renc endEncoding];
        didResolve = YES;
    }

    if (pass.needsDepthResolve && !pass.skipDepthResolve &&
        depthPso && depthDss && pass.origDepth && pass.shadowDepth) {
        MTLRenderPassDescriptor *drp = [MTLRenderPassDescriptor renderPassDescriptor];
        drp.depthAttachment.texture = pass.origDepth;
        drp.depthAttachment.loadAction = MTLLoadActionDontCare;
        drp.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> denc = [pass.cb renderCommandEncoderWithDescriptor:drp];
        if (denc) {
            [denc setLabel:@"MadeiraVRRResolveDepth"];
            [denc setRenderPipelineState:depthPso];
            [denc setDepthStencilState:depthDss];
            [denc setViewport:vp];
            [denc setFragmentTexture:pass.shadowDepth atIndex:0];
            [denc setFragmentBuffer:pass.paramBuf offset:0 atIndex:0];
            [denc setFragmentBytes:&u length:sizeof(u) atIndex:1];
            [denc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [denc endEncoding];
            didResolve = YES;
            didDepthResolve = YES;
        }
    }
    double resolveMs = didResolve ? (vrrNow() - t0) * 1000.0 : 0.0;

    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        vrrReleasePassSlotsLocked(g_vrr, pass);
        if (didDepthResolve) g_vrr->totalDepthResolves++;
        if (didResolve) {
            g_vrr->resolveMsEma = (g_vrr->resolveMsEma > 0.0)
                ? (g_vrr->resolveMsEma * 0.85 + resolveMs * 0.15) : resolveMs;
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_on_present(id<MTLCommandBuffer> cb) {
    (void)cb;
    if (atomic_load_explicit(&g_vrr_saw_present, memory_order_relaxed) == 0) {
        atomic_store_explicit(&g_vrr_saw_present, 1, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&g_vrr_present_frame, 1, memory_order_relaxed);

    int mode = vrrCurrentMode();
    if (mode == MADEIRA_VRR_MODE_OFF) return;
    vrrEnsureObservers();
    double now = vrrNow();
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    ctx->sawPresent = YES;
    ctx->lastPresentTime = now;
    vrrStepFrameLocked(ctx, now);
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_on_commit(id<MTLCommandBuffer> cb) {
    if (!cb) return;
    int active = atomic_load_explicit(&g_vrr_active_encoders, memory_order_acquire);
    if (active == 0 && atomic_load_explicit(&g_vrr_saw_present, memory_order_relaxed) != 0) {
        return;
    }
    int mode = vrrCurrentMode();
    if (active == 0 && mode == MADEIRA_VRR_MODE_OFF) return;

    uintptr_t cbKey = (uintptr_t)(__bridge void *)cb;
    double now = vrrNow();
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        if (active > 0) {
            for (NSInteger i = (NSInteger)g_vrr->activePasses.count - 1; i >= 0; i--) {
                MadeiraVRRActivePass *p = g_vrr->activePasses[(NSUInteger)i];
                if (p.cbKey == cbKey) {
                    vrrReleasePassSlotsLocked(g_vrr, p);
                    [g_vrr->activePasses removeObjectAtIndex:(NSUInteger)i];
                    atomic_fetch_sub_explicit(&g_vrr_active_encoders, 1, memory_order_relaxed);
                }
            }
        }
        // Fallback frame step when command buffers commit without presentDrawable
        // (e.g., offscreen render/benchmark loops).
        if (mode != MADEIRA_VRR_MODE_OFF && !g_vrr->sawPresent &&
            (now - g_vrr->lastPresentTime >= 0.016)) {
            g_vrr->lastPresentTime = now;
            atomic_fetch_add_explicit(&g_vrr_present_frame, 1, memory_order_relaxed);
            vrrStepFrameLocked(g_vrr, now);
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);
}
