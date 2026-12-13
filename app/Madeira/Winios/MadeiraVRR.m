// Metal Hardware Variable Rasterization Rate (MTLRasterizationRateMap).
// Physical shadows: ephemeral depth (Tier 1), stored D32/D32S8 (Tier 2),
// HDR Load pre-seeding (Tier 3). Linear color, nearest depth and stencil.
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
#include <unistd.h>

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
    "}\n"
    "fragment float4 vrr_seed_fs(VRRResolveOut in [[stage_in]],\n"
    "    texture2d<float> color [[texture(0)]],\n"
    "    constant rasterization_rate_map_data &data [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
    "    rasterization_rate_map_decoder decoder(data);\n"
    "    float2 p = decoder.map_physical_to_screen_coordinates(in.position.xy);\n"
    "    return color.sample(s, clamp(p, float2(0.5f), u.maxPhysCoord) * u.invPhysSize);\n"
    "}\n"
    "fragment VRRDepthResolveOut vrr_seed_depth_fs(VRRResolveOut in [[stage_in]],\n"
    "    depth2d<float> depth [[texture(0)]],\n"
    "    constant rasterization_rate_map_data &data [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
    "    rasterization_rate_map_decoder decoder(data);\n"
    "    float2 p = decoder.map_physical_to_screen_coordinates(in.position.xy);\n"
    "    return {depth.sample(s, clamp(p, float2(0.5f), u.maxPhysCoord) * u.invPhysSize)};\n"
    "}\n"
    "#ifndef VRR_NO_STENCIL\n"
    "struct VRRDepthStencilOut { float depth [[depth(any)]]; uint stencil [[stencil]]; };\n"
    "inline VRRDepthStencilOut vrr_sample_ds(float2 p, constant VRRResolveUniforms &u,\n"
    "    depth2d<float, access::sample> depth, texture2d<uint, access::read> stencil) {\n"
    "    constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);\n"
    "    float2 coord = clamp(p, float2(0.5f), u.maxPhysCoord);\n"
    "    uint2 pixel = uint2(clamp(floor(coord), float2(0), float2(stencil.get_width()-1, stencil.get_height()-1)));\n"
    "    return {depth.sample(s, coord), stencil.read(pixel).r};\n"
    "}\n"
    "fragment VRRDepthStencilOut vrr_resolve_depth_stencil_fs(VRRResolveOut in [[stage_in]],\n"
    "    depth2d<float, access::sample> physDepth [[texture(0)]],\n"
    "    texture2d<uint, access::read> physStencil [[texture(1)]],\n"
    "    constant rasterization_rate_map_data &data [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    rasterization_rate_map_decoder decoder(data);\n"
    "    return vrr_sample_ds(decoder.map_screen_to_physical_coordinates(in.position.xy), u, physDepth, physStencil);\n"
    "}\n"
    "fragment VRRDepthStencilOut vrr_seed_depth_stencil_fs(VRRResolveOut in [[stage_in]],\n"
    "    depth2d<float, access::sample> depth [[texture(0)]],\n"
    "    texture2d<uint, access::read> stencil [[texture(1)]],\n"
    "    constant rasterization_rate_map_data &data [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    rasterization_rate_map_decoder decoder(data);\n"
    "    return vrr_sample_ds(decoder.map_physical_to_screen_coordinates(in.position.xy), u, depth, stencil);\n"
    "}\n"
    "struct VRRStencilOut { uint stencil [[stencil]]; };\n"
    "fragment VRRStencilOut vrr_resolve_stencil_fs(VRRResolveOut in [[stage_in]],\n"
    "    texture2d<uint, access::read> stencil [[texture(1)]],\n"
    "    constant rasterization_rate_map_data &data [[buffer(0)]],\n"
    "    constant VRRResolveUniforms &u [[buffer(1)]]) {\n"
    "    rasterization_rate_map_decoder decoder(data);\n"
    "    float2 p = decoder.map_screen_to_physical_coordinates(in.position.xy);\n"
    "    return {stencil.read(uint2(floor(clamp(p, float2(0.5f), u.maxPhysCoord)))).r};\n"
    "}\n"
    "#endif\n";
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
    uintptr_t passKey; // activePasses owns resources between prepare and register.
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
@property (nonatomic, strong) id<MTLTexture> stencilView;
@property (nonatomic, assign) uint64_t lastUse;
@end

@implementation MadeiraVRRTextureSlot
@end

@interface MadeiraVRRPipelineCache : NSObject
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLLibrary> library;
@property (nonatomic, strong) id<MTLFunction> vsFunc;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *psos;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLDepthStencilState>> *states;
@end

@implementation MadeiraVRRPipelineCache
@end

@interface MadeiraVRRActivePass : NSObject
@property (nonatomic, assign) uintptr_t encKey;
@property (nonatomic, assign) uintptr_t cbKey;
@property (nonatomic, strong) id<MTLCommandBuffer> cb;
@property (nonatomic, strong) MadeiraVRRRateEntry *rate;
@property (nonatomic, assign) uint32_t colorCount;
@property (nonatomic, assign) uint8_t colorSlot0;
@property (nonatomic, assign) uint8_t colorSlot1;
@property (nonatomic, assign) BOOL skipResolve0;
@property (nonatomic, assign) BOOL skipResolve1;
@property (nonatomic, assign) BOOL needsDepthResolve;
@property (nonatomic, assign) BOOL needsStencilResolve;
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
@property (nonatomic, strong) id<MTLTexture> stencilView;
@property (nonatomic, strong) id<MTLRenderPipelineState> colorPSO0, colorPSO1, depthPSO, stencilOnlyPSO;
@property (nonatomic, strong) id<MTLDepthStencilState> depthDSS, stencilOnlyDSS;
@end

@implementation MadeiraVRRActivePass
@end

enum {
    kVRRMaxRateEntries = 16,
    kVRRMaxColorSlots = 24,
    kVRRMaxDepthSlots = 12,
    kVRRMaxPrivateDepthSlots = 12,
    kVRRDiagSignatures = 512,
    kVRRDiagHashSlots = 1024,
    kVRRDiagFramePasses = 1024,
    kVRRDiagFrames = 128,
    kVRRDiagDefaultSeconds = 30,
    kVRRDiagMinSeconds = 5,
    kVRRDiagMaxSeconds = 600,
};

typedef struct {
    uint32_t hasTexture, hasResolveTexture;
    uint32_t format, type, samples, usage, storage, surface;
    uint32_t width, height, mip, slice, plane, load, store;
} VRRDiagAttachment;

typedef struct {
    uintptr_t texture, resolveTexture;
    double clear[4];
} VRRDiagExample;

typedef struct {
    VRRDiagAttachment attachments[10]; // colors 0–7, depth, stencil
    uint32_t width, height, targetW, targetH, layers, samples, mrt;
    uint32_t hasRRM, hasVisibility, stencilSharesDepth, rejectMask, otherMask;
    int firstReject;
} VRRDiagSignature;

typedef struct {
    VRRDiagSignature descriptor;
    VRRDiagExample examples[10];
    unsigned long long count, reported, frame, cb;
    unsigned ordinal;
} VRRDiagEntry;

typedef struct {
    uint16_t signature;
    uint16_t cb; // relative command buffer sequence within this frame
} VRRDiagPass;

typedef struct {
    unsigned long long number, firstCB, seen;
    unsigned count;
    VRRDiagPass passes[kVRRDiagFramePasses];
} VRRDiagFrame;

typedef struct {
    double deadline, nextFlush;
    int captureSeconds;
    unsigned long long frames, overflow, cbNumber;
    uintptr_t cbKey;
    unsigned signatureCount, frameCount;
    unsigned long long reportedFrameCounts[kVRRDiagFrames];
    BOOL partial;
    VRRDiagFrame current, examples[kVRRDiagFrames];
    uint16_t signatureSlots[kVRRDiagHashSlots];
    VRRDiagEntry signatures[kVRRDiagSignatures];
} VRRDiagnostics;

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
    VRRDiagnostics *diag;
    uint64_t diagFrames;
    double gpuMeterLastBusy;
    uint64_t gpuMeterLastBufs;
    double gpuMeterLastWall;
    double gpuPctEma;
    double gpuRawPct;
    double gpuLastValidTime;
    double gpuMeterDt;
    uint64_t gpuMeterDeltaBufs;
    int gpuSampleValid;
    int gpuMeterSymbols;
    const char *gpuSampleReason;
    int gpuMeterActive;

    uint64_t totalPasses;
    uint64_t totalEligible;
    uint64_t runtimeFailures;
    uint64_t lastLoggedSkips[MADEIRA_VRR_SKIP_COUNT];
    double physicalAreaPct;
    uint64_t totalDepthResolves;
    uint64_t dsResolves, loadSeeds;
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
static _Atomic int g_vrr_load_pass = -1;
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
static _Atomic uint64_t g_vrr_sleep_fast_frames = 0;
static _Atomic int g_vrr_diag_active = 0;
static uint64_t g_vrr_diag_session;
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
    atomic_fetch_add_explicit(&g_vrr_skip_reasons[reason], 1, memory_order_relaxed);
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

#if TARGET_OS_IOS
extern int madeira_memory_monitor_owns_ui_warning(void);
extern int madeira_mem_policy_auto_enabled(void);
extern int madeira_mem_policy_should_reclaim_gpu(int subsystem, int has_resources);
static inline int vrrMemOwnsUIWarning(void) { return madeira_memory_monitor_owns_ui_warning(); }
static inline int vrrMemAutoEnabled(void) { return madeira_mem_policy_auto_enabled(); }
static inline int vrrMemShouldReclaim(int hasIdle) { return madeira_mem_policy_should_reclaim_gpu(1, hasIdle); }
#else
static int vrrMemAutoEnabled(void) {
    typedef int (*Fn)(void);
    static Fn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (Fn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_auto_enabled"); });
    return fn ? fn() : 0;
}
static int vrrMemShouldReclaim(int hasIdle) {
    typedef int (*Fn)(int, int);
    static Fn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (Fn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_should_reclaim_gpu"); });
    return fn ? fn(1, hasIdle) : 1;
}
#endif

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
        if (!vrrMemOwnsUIWarning()) {
            [[NSNotificationCenter defaultCenter]
                addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                            object:nil
                             queue:nil
                        usingBlock:^(__unused NSNotification *note) {
                madeira_vrr_on_memory_warning();
            }];
        }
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
#ifdef MADEIRA_VRR_HOST_TEST
    extern BOOL madeira_vrr_test_read_meter(double *, uint64_t *);
    return madeira_vrr_test_read_meter(outBusySec, outCmdbufs);
#else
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
#endif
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
    /* The meter is a session-wide producer shared by Auto, fixed VRR, and
     * FrameGen.  Sleeping only suppresses Auto's rendering probe. */
    int want = mode != MADEIRA_VRR_MODE_OFF ? 1 : 0;
    if (want != ctx->gpuMeterActive) {
        ctx->gpuMeterActive = want;
        atomic_store_explicit(&g_vrr_meter_active, want, memory_order_relaxed);
        vrrSetGpuMeterEnabled(want);
    }
}

static void vrrResetGpuSampleLocked(MadeiraVRRContext *ctx) {
    ctx->gpuMeterLastWall = 0.0;
    ctx->gpuMeterLastBusy = 0.0;
    ctx->gpuMeterLastBufs = 0;
    ctx->gpuMeterDeltaBufs = 0;
    ctx->gpuMeterDt = 0.0;
    ctx->gpuPctEma = -1.0;
    ctx->gpuRawPct = -1.0;
    ctx->gpuLastValidTime = 0.0;
    ctx->gpuSampleValid = 0;
    ctx->gpuMeterSymbols = 0;
    ctx->gpuSampleReason = "baseline";
}

static void vrrUpdateGpuSampleLocked(MadeiraVRRContext *ctx, double now) {
    double dt = now - ctx->gpuMeterLastWall;
    if (ctx->gpuMeterLastWall > 0.0 && dt >= 0.0 && dt < 0.20) return;
    double busy = 0.0;
    uint64_t bufs = 0;
    if (!vrrSampleGpuMeter(&busy, &bufs)) {
        vrrResetGpuSampleLocked(ctx);
        ctx->gpuMeterLastWall = now;
        ctx->gpuSampleReason = "symbols";
        return;
    }
    ctx->gpuMeterSymbols = 1;
    double used = busy - ctx->gpuMeterLastBusy;
    if (!isfinite(busy) || used < 0.0 || bufs < ctx->gpuMeterLastBufs || dt < 0.0) {
        vrrResetGpuSampleLocked(ctx);
        ctx->gpuMeterSymbols = 1;
        ctx->gpuSampleReason = dt < 0.0 ? "clock_reset" : "counter_reset";
        if (!isfinite(busy)) return;
    } else if (ctx->gpuMeterLastWall > 0.0) {
        ctx->gpuMeterDt = dt;
        ctx->gpuMeterDeltaBufs = bufs - ctx->gpuMeterLastBufs;
        if (ctx->gpuMeterDeltaBufs > 0) {
            double pct = fmin(100.0, used / dt * 100.0);
            ctx->gpuRawPct = pct;
            ctx->gpuPctEma = ctx->gpuSampleValid ? ctx->gpuPctEma * 0.65 + pct * 0.35 : pct;
            ctx->gpuSampleValid = 1;
            ctx->gpuLastValidTime = now;
            ctx->gpuSampleReason = "ok";
        } else if (ctx->gpuLastValidTime > 0.0 && now - ctx->gpuLastValidTime > 2.0) {
            ctx->gpuSampleValid = 0;
            ctx->gpuSampleReason = "stale";
        } else {
            ctx->gpuSampleReason = "no_completion";
        }
    }
    ctx->gpuMeterLastBusy = busy;
    ctx->gpuMeterLastBufs = bufs;
    ctx->gpuMeterLastWall = now;
}

static inline BOOL vrrIsHDRFloatFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRG11B10Float || fmt == MTLPixelFormatRGBA32Float;
}

static inline BOOL vrrIsAllowedColorFormat(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA32Float:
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
    BOOL seedColor[2], seedDepth, seedStencil;
    __unsafe_unretained id<MTLTexture> origColor[2];
    __unsafe_unretained id<MTLTexture> origDepth;
    BOOL hasCombinedStencil;
    BOOL needsDepthResolve;
    BOOL needsStencilResolve;
} VRREligibleInfo;

static BOOL vrrLoadPassEnabled(void) {
    int enabled = atomic_load_explicit(&g_vrr_load_pass, memory_order_relaxed);
    if (enabled < 0) {
        const char *value = getenv("MADEIRA_VRR_LOAD_PASS");
        enabled = !value || strcmp(value, "0") != 0;
        atomic_store_explicit(&g_vrr_load_pass, enabled, memory_order_relaxed);
    }
    return enabled;
}

static BOOL vrrSupportsStencilExport(id<MTLDevice> device) {
    return [device supportsFamily:MTLGPUFamilyApple5];
}

enum {
    VRR_DIAG_NO_COLOR, VRR_DIAG_NON_2D, VRR_DIAG_MIP, VRR_DIAG_SLICE,
    VRR_DIAG_PLANE, VRR_DIAG_FORMAT, VRR_DIAG_SIZE, VRR_DIAG_RRM,
    VRR_DIAG_ARRAY, VRR_DIAG_VISIBILITY, VRR_DIAG_STORE, VRR_DIAG_USAGE,
    VRR_DIAG_TARGET_SIZE, VRR_DIAG_OTHER_COUNT,
};

static const char *const kVRRDiagOtherNames[VRR_DIAG_OTHER_COUNT] = {
    "no_color", "non_2d", "mip", "slice", "plane", "color_format",
    "attachment_size", "existing_rrm", "array_length", "visibility",
    "color_store", "render_target_usage", "explicit_target_size",
};

static void vrrDiagReadAttachment(VRRDiagAttachment *slot, MTLRenderPassAttachmentDescriptor *att) {
    id<MTLTexture> tex = att.texture;
    slot->hasTexture = tex != nil;
    slot->hasResolveTexture = att.resolveTexture != nil;
    if (!tex && !slot->hasResolveTexture) return;
    slot->format = (uint32_t)tex.pixelFormat;
    slot->type = (uint32_t)tex.textureType;
    slot->samples = (uint32_t)tex.sampleCount;
    slot->usage = (uint32_t)tex.usage;
    slot->storage = (uint32_t)tex.storageMode;
    slot->surface = tex.iosurface != NULL;
    slot->width = (uint32_t)tex.width;
    slot->height = (uint32_t)tex.height;
    slot->mip = (uint32_t)att.level;
    slot->slice = (uint32_t)att.slice;
    slot->plane = (uint32_t)att.depthPlane;
    slot->load = (uint32_t)att.loadAction;
    slot->store = (uint32_t)att.storeAction;
}

// The hot path stops at the first veto. Diagnostics run the same predicates
// without short-circuiting, so the mask also explains secondary vetoes.
static BOOL vrrEvaluateDescriptor(MTLRenderPassDescriptor *desc, VRREligibleInfo *out,
                                  int *first, VRRDiagSignature *sig) {
    *first = -1;
#define VRR_REJECT(reason) do { if (*first < 0) *first = (reason); if (!sig) return NO; sig->rejectMask |= 1u << (reason); } while (0)
#define VRR_OTHER(detail) do { VRR_REJECT(MADEIRA_VRR_SKIP_OTHER); sig->otherMask |= 1u << (detail); } while (0)
    if (desc.rasterizationRateMap) VRR_OTHER(VRR_DIAG_RRM);
    if (desc.renderTargetArrayLength > 1) VRR_OTHER(VRR_DIAG_ARRAY);
    if (desc.defaultRasterSampleCount > 1) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
    if (desc.visibilityResultBuffer) VRR_OTHER(VRR_DIAG_VISIBILITY);

    BOOL allHDRFloat = YES, colorLoad = NO;
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *att = desc.colorAttachments[i];
        id<MTLTexture> tex = att.texture;
        if (att.resolveTexture || tex.sampleCount > 1) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
        if (!tex) continue;
        unsigned n = out->colorCount++;
        if (n >= 2) VRR_REJECT(MADEIRA_VRR_SKIP_MRT);
        if (tex.textureType != MTLTextureType2D) VRR_OTHER(VRR_DIAG_NON_2D);
        if (att.level) VRR_OTHER(VRR_DIAG_MIP);
        if (att.slice) VRR_OTHER(VRR_DIAG_SLICE);
        if (att.depthPlane) VRR_OTHER(VRR_DIAG_PLANE);
        if (tex.width < 640 || tex.height < 360) VRR_REJECT(MADEIRA_VRR_SKIP_SMALL);
        if (tex.iosurface) VRR_REJECT(MADEIRA_VRR_SKIP_IOSURF);
        if (!(tex.usage & MTLTextureUsageRenderTarget) || tex.storageMode == MTLStorageModeMemoryless)
            VRR_OTHER(VRR_DIAG_USAGE);
        if (!vrrIsHDRFloatFormat(tex.pixelFormat)) allHDRFloat = NO;
        BOOL load = att.loadAction == MTLLoadActionLoad;
        if (load) {
            colorLoad = YES;
            if (!vrrLoadPassEnabled() || !(tex.usage & MTLTextureUsageShaderRead) || tex.framebufferOnly)
                VRR_REJECT(MADEIRA_VRR_SKIP_LOAD);
        }
        if (colorLoad && !allHDRFloat) VRR_REJECT(MADEIRA_VRR_SKIP_LOAD);
        if (att.storeAction != MTLStoreActionStore && att.storeAction != MTLStoreActionUnknown)
            VRR_OTHER(VRR_DIAG_STORE);
        if (!vrrIsAllowedColorFormat(tex.pixelFormat)) VRR_OTHER(VRR_DIAG_FORMAT);
        if (n == 0) {
            out->logicalW = (uint32_t)tex.width;
            out->logicalH = (uint32_t)tex.height;
        } else if (tex.width != out->logicalW || tex.height != out->logicalH) VRR_OTHER(VRR_DIAG_SIZE);
        if (n < 2) {
            out->colorSlot[n] = (uint8_t)i;
            out->origColor[n] = tex;
            out->seedColor[n] = load;
        }
    }

    MTLRenderPassDepthAttachmentDescriptor *dpAtt = desc.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *stAtt = desc.stencilAttachment;
    id<MTLTexture> depthTex = dpAtt.texture, stencilTex = stAtt.texture;
    if (!out->colorCount) {
        VRR_OTHER(VRR_DIAG_NO_COLOR);
        out->logicalW = (uint32_t)(depthTex.width ?: stencilTex.width ?: desc.renderTargetWidth);
        out->logicalH = (uint32_t)(depthTex.height ?: stencilTex.height ?: desc.renderTargetHeight);
    }
    if ((desc.renderTargetWidth && desc.renderTargetWidth != out->logicalW) ||
        (desc.renderTargetHeight && desc.renderTargetHeight != out->logicalH)) VRR_OTHER(VRR_DIAG_TARGET_SIZE);
    if (dpAtt.resolveTexture || stAtt.resolveTexture || stencilTex.sampleCount > 1)
        VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
    if (!depthTex) {
        if (stencilTex) VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
        if (!allHDRFloat) VRR_REJECT(MADEIRA_VRR_SKIP_SDR_NODP);
    } else {
        if (depthTex.sampleCount != 1) VRR_REJECT(MADEIRA_VRR_SKIP_MSAA);
        if (dpAtt.level) VRR_OTHER(VRR_DIAG_MIP);
        if (dpAtt.slice) VRR_OTHER(VRR_DIAG_SLICE);
        if (dpAtt.depthPlane) VRR_OTHER(VRR_DIAG_PLANE);
        if (depthTex.textureType != MTLTextureType2D) VRR_OTHER(VRR_DIAG_NON_2D);
        if (depthTex.width != out->logicalW || depthTex.height != out->logicalH) VRR_OTHER(VRR_DIAG_SIZE);
        if (depthTex.iosurface) VRR_REJECT(MADEIRA_VRR_SKIP_IOSURF);
        if (!(depthTex.usage & MTLTextureUsageRenderTarget)) VRR_OTHER(VRR_DIAG_USAGE);
        BOOL combined = depthTex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
        BOOL supportedDepth = combined || depthTex.pixelFormat == MTLPixelFormatDepth32Float;
        out->origDepth = depthTex;
        out->hasCombinedStencil = stencilTex && stencilTex == depthTex;
        out->seedDepth = dpAtt.loadAction == MTLLoadActionLoad;
        out->seedStencil = stencilTex && stAtt.loadAction == MTLLoadActionLoad;
        out->needsDepthResolve = dpAtt.storeAction == MTLStoreActionStore || dpAtt.storeAction == MTLStoreActionUnknown;
        out->needsStencilResolve = stencilTex && (stAtt.storeAction == MTLStoreActionStore || stAtt.storeAction == MTLStoreActionUnknown);
        if (out->seedDepth || out->seedStencil) {
            if (!allHDRFloat || !vrrLoadPassEnabled() || !supportedDepth || depthTex.framebufferOnly ||
                !(depthTex.usage & MTLTextureUsageShaderRead) || depthTex.storageMode == MTLStorageModeMemoryless)
                VRR_REJECT(MADEIRA_VRR_SKIP_DP_LOAD);
            if (out->seedStencil && !(depthTex.usage & MTLTextureUsagePixelFormatView))
                VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
        }
        if (dpAtt.storeAction != MTLStoreActionDontCare &&
            (!out->needsDepthResolve || !supportedDepth || depthTex.storageMode == MTLStorageModeMemoryless))
            VRR_REJECT(MADEIRA_VRR_SKIP_DP_STORE);
        if (stencilTex && (!out->hasCombinedStencil || !combined || stAtt.level || stAtt.slice || stAtt.depthPlane ||
            (stAtt.storeAction != MTLStoreActionDontCare && !out->needsStencilResolve)))
            VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
        if ((out->needsStencilResolve || out->seedStencil) &&
            (!vrrSupportsStencilExport(depthTex.device) || depthTex.storageMode == MTLStorageModeMemoryless))
            VRR_REJECT(MADEIRA_VRR_SKIP_STENCIL);
    }
#undef VRR_OTHER
#undef VRR_REJECT
    return *first < 0;
}

static void vrrDiagScan(MTLRenderPassDescriptor *desc, VRRDiagSignature *sig) {
    VRREligibleInfo info = {0};
    vrrEvaluateDescriptor(desc, &info, &sig->firstReject, sig);
    sig->width = info.logicalW;
    sig->height = info.logicalH;
    sig->mrt = info.colorCount;
    sig->stencilSharesDepth = info.hasCombinedStencil;
    sig->targetW = (uint32_t)desc.renderTargetWidth;
    sig->targetH = (uint32_t)desc.renderTargetHeight;
    sig->layers = (uint32_t)desc.renderTargetArrayLength;
    sig->samples = (uint32_t)desc.defaultRasterSampleCount;
    sig->hasRRM = desc.rasterizationRateMap != nil;
    sig->hasVisibility = desc.visibilityResultBuffer != nil;
    for (NSUInteger i = 0; i < 8; i++) vrrDiagReadAttachment(&sig->attachments[i], desc.colorAttachments[i]);
    vrrDiagReadAttachment(&sig->attachments[8], desc.depthAttachment);
    vrrDiagReadAttachment(&sig->attachments[9], desc.stencilAttachment);
}

static void vrrDiagMaskText(char *out, size_t cap, uint32_t mask, const char *const *names, unsigned count) {
    size_t used = 0;
    for (unsigned i = 0; i < count; i++) {
        if (!(mask & (1u << i))) continue;
        int n = snprintf(out + used, cap - used, "%s%s", used ? "|" : "", names[i]);
        if (n < 0 || (size_t)n >= cap - used) return;
        used += (size_t)n;
    }
    if (!used) snprintf(out, cap, "none");
}

static void vrrDiagAppendAttachment(NSMutableString *line, NSString *prefix, const VRRDiagAttachment *att,
                                    const VRRDiagExample *example) {
    if (!att->hasTexture && !att->hasResolveTexture) return;
    [line appendFormat:@" %@={fmt=%u,load=%u,store=%u,type=%u,sampleCount=%u,usage=%u,storage=%u,iosurface=%u,"
                        "mip=%u,slice=%u,plane=%u,size=%ux%u,id=%llx,resolve=%llx,clear=%g/%g/%g/%g}",
        prefix, att->format, att->load, att->store, att->type, att->samples, att->usage, att->storage, att->surface,
        att->mip, att->slice, att->plane, att->width, att->height,
        (unsigned long long)example->texture, (unsigned long long)example->resolveTexture,
        example->clear[0], example->clear[1], example->clear[2], example->clear[3]];
}

static void vrrDiagFlushLocked(VRRDiagnostics *diag, double now, BOOL final) {
    @autoreleasepool {
        for (unsigned i = 0; i < diag->signatureCount; i++) {
            VRRDiagEntry *entry = &diag->signatures[i];
            if (entry->count == entry->reported) continue;
            if (!entry->reported) {
                const VRRDiagSignature *sig = &entry->descriptor;
                const VRRDiagAttachment *depth = &sig->attachments[8], *stencil = &sig->attachments[9];
                char rejects[128], other[256];
                vrrDiagMaskText(rejects, sizeof(rejects), sig->rejectMask, kVRRSkipReasonNames, MADEIRA_VRR_SKIP_COUNT);
                vrrDiagMaskText(other, sizeof(other), sig->otherMask, kVRRDiagOtherNames, VRR_DIAG_OTHER_COUNT);
                NSMutableString *line = [NSMutableString stringWithFormat:
                    @"[vrr-pass] sig=%u frame=%llu cb=%llu ordinal=%u first=%llu count=%llu"
                     " reject=%s reject_mask=%s other=%s WxH=%ux%u mrt=%u dfmt=%u dload=%u dstore=%u"
                     " sfmt=%u sload=%u sstore=%u sampleCount=%u explicit=%ux%u arrayLength=%u visibility=%u rrm=%u",
                    i + 1, entry->frame, entry->cb, entry->ordinal, entry->frame, entry->count,
                    sig->firstReject < 0 ? "none" : kVRRSkipReasonNames[sig->firstReject], rejects, other,
                    sig->width, sig->height, sig->mrt, depth->format, depth->load, depth->store,
                    stencil->format, stencil->load, stencil->store, sig->samples,
                    sig->targetW, sig->targetH, sig->layers, sig->hasVisibility, sig->hasRRM];
                for (unsigned j = 0; j < 8; j++) {
                    const VRRDiagAttachment *color = &sig->attachments[j];
                    if (!color->hasTexture && !color->hasResolveTexture) continue;
                    [line appendFormat:@" cfmt[%u]=%u cload[%u]=%u cstore[%u]=%u",
                        j, color->format, j, color->load, j, color->store];
                    vrrDiagAppendAttachment(line, [NSString stringWithFormat:@"c%u", j], color, &entry->examples[j]);
                }
                vrrDiagAppendAttachment(line, @"depth", depth, &entry->examples[8]);
                vrrDiagAppendAttachment(line, @"stencil", stencil, &entry->examples[9]);
                dprintf(STDERR_FILENO, "%s\n", line.UTF8String);
            } else {
                dprintf(STDERR_FILENO, "[vrr-pass] sig=%u count=%llu delta=%llu\n",
                        i + 1, entry->count, entry->count - entry->reported);
            }
            entry->reported = entry->count;
        }
        for (unsigned i = 0; i < diag->frameCount; i++) {
            const VRRDiagFrame *frame = &diag->examples[i];
            if (diag->reportedFrameCounts[i]) {
                if (diag->reportedFrameCounts[i] != frame->seen) {
                    dprintf(STDERR_FILENO, "[vrr-frame] frame=%llu count=%llu delta=%llu\n",
                            frame->number, frame->seen, frame->seen - diag->reportedFrameCounts[i]);
                    diag->reportedFrameCounts[i] = frame->seen;
                }
                continue;
            }
            NSMutableString *line = [NSMutableString stringWithFormat:
                @"[vrr-frame] frame=%llu first_cb=%llu passes=%u count=%llu sequence=",
                frame->number, frame->firstCB, frame->count, frame->seen];
            for (unsigned j = 0; j < frame->count; j++)
                [line appendFormat:@"%s%u:%u@%u", j ? "," : "", j + 1,
                    frame->passes[j].signature, frame->passes[j].cb];
            dprintf(STDERR_FILENO, "%s\n", line.UTF8String);
            diag->reportedFrameCounts[i] = frame->seen;
        }
        dprintf(STDERR_FILENO, "[vrr-frame] diag_frames=%llu signatures=%u representative_frames=%u diag_overflow=%llu final=%d\n",
                diag->frames, diag->signatureCount, diag->frameCount, diag->overflow, final);
    }
    diag->nextFlush = now + 3.0;
}

static void vrrDiagEndFrameLocked(VRRDiagnostics *diag) {
    VRRDiagFrame *frame = &diag->current;
    if (!frame->count && !diag->partial) return;
    diag->frames++;
    if (!diag->partial) {
        unsigned match = 0;
        for (; match < diag->frameCount; match++) {
            VRRDiagFrame *example = &diag->examples[match];
            if (example->count == frame->count &&
                memcmp(example->passes, frame->passes, frame->count * sizeof(VRRDiagPass)) == 0) {
                if (diag->frames > 3) example->seen++;
                break;
            }
        }
        // Retain the first three full frames even when they have the same sequence.
        if (diag->frames <= 3 || match == diag->frameCount) {
            if (diag->frameCount < kVRRDiagFrames) {
                frame->seen = 1;
                diag->examples[diag->frameCount++] = *frame;
            } else {
                diag->overflow++;
            }
        }
    }
    frame->count = 0;
    diag->partial = NO;
}

static void vrrDiagFinishLocked(MadeiraVRRContext *ctx, double now) {
    if (!ctx || !ctx->diag) return;
    // The deadline can fall mid-frame. Report its pass counts without
    // presenting its incomplete sequence as a representative frame.
    if (ctx->diag->current.count)
        dprintf(STDERR_FILENO, "[vrr-frame] partial_tail_passes=%u\n", ctx->diag->current.count);
    vrrDiagFlushLocked(ctx->diag, now, YES);
    ctx->diagFrames = ctx->diag->frames;
    free(ctx->diag);
    ctx->diag = NULL;
    atomic_store_explicit(&g_vrr_diag_active, 0, memory_order_release);
}

static int vrrDiagCaptureSeconds(const char *value) {
    if (!value) return 0;
    int seconds = 0;
    for (; *value; value++) {
        if (*value < '0' || *value > '9') return 0;
        // Cap as we parse so even very large decimal inputs cannot overflow.
        seconds = seconds * 10 + (*value - '0');
        if (seconds > kVRRDiagMaxSeconds) seconds = kVRRDiagMaxSeconds;
    }
    if (seconds == 0) return 0;
    if (seconds == 1) return kVRRDiagDefaultSeconds;
    return seconds < kVRRDiagMinSeconds ? kVRRDiagMinSeconds : seconds;
}

void madeira_vrr_begin_diagnostics(void) {
    // MADEIRA_VRR_DIAG: 0 disables; 1 captures 30 seconds; other positive integers set the duration.
    int captureSeconds = vrrDiagCaptureSeconds(getenv("MADEIRA_VRR_DIAG"));
    if (!captureSeconds) return;
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    if (!ctx->diag) {
        ctx->diag = calloc(1, sizeof(*ctx->diag));
        if (ctx->diag) ctx->diag->captureSeconds = captureSeconds;
    }
    if (ctx->diag) {
        atomic_store_explicit(&g_vrr_diag_active, 1, memory_order_release);
    } else {
        dprintf(STDERR_FILENO, "[vrr-frame] diag_overflow=1 reason=allocation final=1\n");
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

static void vrrDiagRecord(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *desc) {
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = g_vrr;
    VRRDiagnostics *diag = ctx ? ctx->diag : NULL;
    if (!diag) {
        pthread_mutex_unlock(&g_vrr_mu);
        return;
    }
    double now = vrrNow();
    if (!diag->deadline) {
        diag->deadline = now + diag->captureSeconds;
        diag->nextFlush = now + 3.0;
        uint64_t session = ++g_vrr_diag_session;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)diag->captureSeconds * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            pthread_mutex_lock(&g_vrr_mu);
            if (session == g_vrr_diag_session) vrrDiagFinishLocked(g_vrr, vrrNow());
            pthread_mutex_unlock(&g_vrr_mu);
        });
        dprintf(STDERR_FILENO, "[vrr-frame] capture_seconds=%d signature_capacity=%d frame_capacity=%d ordinal_capacity=%d\n",
                diag->captureSeconds, kVRRDiagSignatures, kVRRDiagFrames, kVRRDiagFramePasses);
    }
    if (now >= diag->deadline) {
        vrrDiagFinishLocked(ctx, now);
        pthread_mutex_unlock(&g_vrr_mu);
        return;
    }
    uintptr_t cbKey = (uintptr_t)(__bridge void *)cb;
    if (diag->cbKey != cbKey) {
        diag->cbKey = cbKey;
        diag->cbNumber++;
    }
    VRRDiagFrame *frame = &diag->current;
    if (frame->count == 0) {
        frame->firstCB = diag->cbNumber;
        frame->number = diag->frames + 1;
    }
    VRRDiagSignature signature;
    memset(&signature, 0, sizeof(signature));
    vrrDiagScan(desc, &signature);
    uint64_t hash = 14695981039346656037ull;
    const unsigned char *bytes = (const unsigned char *)&signature;
    for (size_t i = 0; i < sizeof(signature); i++) hash = (hash ^ bytes[i]) * 1099511628211ull;
    unsigned slot = (unsigned)hash & (kVRRDiagHashSlots - 1);
    while (diag->signatureSlots[slot]) {
        unsigned found = diag->signatureSlots[slot] - 1;
        if (!memcmp(&diag->signatures[found].descriptor, &signature, sizeof(signature))) break;
        slot = (slot + 1) & (kVRRDiagHashSlots - 1);
    }
    unsigned index = diag->signatureSlots[slot] ? diag->signatureSlots[slot] - 1 : diag->signatureCount;
    if (index == diag->signatureCount && index < kVRRDiagSignatures) {
        VRRDiagEntry *entry = &diag->signatures[diag->signatureCount++];
        diag->signatureSlots[slot] = (uint16_t)(index + 1);
        memcpy(&entry->descriptor, &signature, sizeof(signature));
        // Resource identities and clear values describe the first example only.
        for (unsigned i = 0; i < 10; ++i) {
            VRRDiagExample *example = &entry->examples[i];
            MTLRenderPassAttachmentDescriptor *att;
            if (i < 8) att = desc.colorAttachments[i];
            else if (i == 8) att = desc.depthAttachment;
            else att = desc.stencilAttachment;
            example->texture = (uintptr_t)(__bridge void *)att.texture;
            example->resolveTexture = (uintptr_t)(__bridge void *)att.resolveTexture;
            if (!example->texture || att.loadAction != MTLLoadActionClear) continue;
            if (i < 8) {
                MTLClearColor c = desc.colorAttachments[i].clearColor;
                example->clear[0] = c.red; example->clear[1] = c.green;
                example->clear[2] = c.blue; example->clear[3] = c.alpha;
            } else example->clear[0] = i == 8 ? desc.depthAttachment.clearDepth : desc.stencilAttachment.clearStencil;
        }
        entry->frame = frame->number;
        entry->cb = diag->cbNumber;
        entry->ordinal = frame->count + 1;
    }
    if (index < diag->signatureCount) diag->signatures[index].count++;
    else diag->overflow++;
    if (frame->count < kVRRDiagFramePasses && index < diag->signatureCount &&
        diag->cbNumber - frame->firstCB <= UINT16_MAX) {
        frame->passes[frame->count++] = (VRRDiagPass){ (uint16_t)(index + 1), (uint16_t)(diag->cbNumber - frame->firstCB) };
    } else {
        diag->partial = YES;
        diag->overflow++;
    }
    if (now >= diag->nextFlush) vrrDiagFlushLocked(diag, now, NO);
    pthread_mutex_unlock(&g_vrr_mu);
}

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
    if (fmt == MTLPixelFormatDepth32Float_Stencil8) td.usage |= MTLTextureUsagePixelFormatView;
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
    if (!vrrSupportsStencilExport(dev)) opts.preprocessorMacros = @{@"VRR_NO_STENCIL": @1};
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(kMadeiraVRRMSL) options:opts error:&err];
    if (!lib) {
        dprintf(STDERR_FILENO, "[vrr] failed to compile resolve shader: %s\n",
                err.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"vrr_resolve_vs"];
    if (!vs) return nil;
    MadeiraVRRPipelineCache *pc = [[MadeiraVRRPipelineCache alloc] init];
    pc.device = dev;
    pc.library = lib;
    pc.vsFunc = vs;
    pc.states = [NSMutableDictionary dictionaryWithCapacity:3];
    pc.psos = [NSMutableDictionary dictionaryWithCapacity:8];
    ctx->pipeCache = pc;
    return pc;
}

typedef NS_OPTIONS(unsigned, VRRPlanes) {
    VRRColor = 0, VRRDepth = 1, VRRStencil = 2, VRRDepthStencil = VRRDepth | VRRStencil,
};

static id<MTLRenderPipelineState> vrrPipeline(MadeiraVRRPipelineCache *pc, MTLPixelFormat fmt,
                                             VRRPlanes planes, BOOL seed) {
    NSNumber *key = @((fmt << 3) | (planes << 1) | seed);
    id<MTLRenderPipelineState> cached = pc.psos[key];
    if (cached) return cached;

    NSString *name;
    switch (planes) {
        case VRRColor: name = seed ? @"vrr_seed_fs" : @"vrr_resolve_fs"; break;
        case VRRDepth: name = seed ? @"vrr_seed_depth_fs" : @"vrr_resolve_depth_fs"; break;
        case VRRDepthStencil: name = seed ? @"vrr_seed_depth_stencil_fs" : @"vrr_resolve_depth_stencil_fs"; break;
        case VRRStencil: name = @"vrr_resolve_stencil_fs"; break;
        default: return nil;
    }
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.label = name;
    pd.vertexFunction = pc.vsFunc;
    pd.fragmentFunction = [pc.library newFunctionWithName:name];
    if (!pd.fragmentFunction) return nil;
    if (planes == VRRColor) pd.colorAttachments[0].pixelFormat = fmt;
    pd.depthAttachmentPixelFormat = (planes & VRRDepth) ? fmt : MTLPixelFormatInvalid;
    pd.stencilAttachmentPixelFormat = (planes & VRRStencil) ? fmt : MTLPixelFormatInvalid;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = [pc.device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        dprintf(STDERR_FILENO, "[vrr] failed to create %s fmt %lu: %s\n", name.UTF8String,
                (unsigned long)fmt, err.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    pc.psos[key] = pso;
    return pso;
}

static id<MTLDepthStencilState> vrrDepthState(MadeiraVRRPipelineCache *pc, VRRPlanes planes) {
    id<MTLDepthStencilState> state = pc.states[@(planes)];
    if (state) return state;
    MTLDepthStencilDescriptor *ds = [[MTLDepthStencilDescriptor alloc] init];
    ds.depthCompareFunction = MTLCompareFunctionAlways;
    ds.depthWriteEnabled = (planes & VRRDepth) != 0;
    if (planes & VRRStencil) {
        MTLStencilDescriptor *st = [[MTLStencilDescriptor alloc] init];
        st.stencilCompareFunction = MTLCompareFunctionAlways;
        st.stencilFailureOperation = MTLStencilOperationReplace;
        st.depthFailureOperation = MTLStencilOperationReplace;
        st.depthStencilPassOperation = MTLStencilOperationReplace;
        st.readMask = st.writeMask = 0xff;
        ds.frontFaceStencil = ds.backFaceStencil = st;
    }
    state = [pc.device newDepthStencilStateWithDescriptor:ds];
    if (state) pc.states[@(planes)] = state;
    return state;
}

static void vrrSetTarget(MTLRenderPassAttachmentDescriptor *att, id<MTLTexture> target) {
    att.texture = target;
    att.loadAction = MTLLoadActionDontCare;
    att.storeAction = MTLStoreActionStore;
}

// Both transfers write a regular (no RRM) target. Bounds are in source texels;
// the padded end of the physical texture must not bleed into a resolve.
static BOOL vrrTransfer(MadeiraVRRActivePass *pass, BOOL seed, VRRPlanes planes,
                        id<MTLRenderPipelineState> pso, id<MTLDepthStencilState> dss,
                        id<MTLTexture> src, id<MTLTexture> stencil, id<MTLTexture> dst) {
    if (!pso || !src || !dst || (planes && !dss) || ((planes & VRRStencil) && !stencil)) return NO;
    MadeiraVRRRateEntry *r = pass.rate;
    MadeiraVRRResolveUniforms u = {
        {1.0f / src.width, 1.0f / src.height},
        {(seed ? r.logicalW : r.mappedMaxX) - 0.5f, (seed ? r.logicalH : r.mappedMaxY) - 0.5f}
    };
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    if (planes == VRRColor) vrrSetTarget(rp.colorAttachments[0], dst);
    if (planes & VRRDepth) vrrSetTarget(rp.depthAttachment, dst);
    if (planes & VRRStencil) vrrSetTarget(rp.stencilAttachment, dst);
    id<MTLRenderCommandEncoder> enc = [pass.cb renderCommandEncoderWithDescriptor:rp];
    if (!enc) return NO;
    enc.label = seed ? @"MadeiraVRRSeed" : (planes ? @"MadeiraVRRResolveDepth" : @"MadeiraVRRResolve");
    [enc setRenderPipelineState:pso];
    if (dss) [enc setDepthStencilState:dss];
    [enc setViewport:(MTLViewport){0, 0, (double)dst.width, (double)dst.height, 0, 1}];
    if (planes != VRRStencil) [enc setFragmentTexture:src atIndex:0];
    if (planes & VRRStencil) [enc setFragmentTexture:stencil atIndex:1];
    [enc setFragmentBuffer:r.paramBuf offset:0 atIndex:0];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return YES;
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
    if (pass.shadowDepthPoolIdx >= 0) {
        vrrSetSlotInUseLocked(ctx->privateDepthPool, pass.shadowDepthPoolIdx, pass.shadowDepth, NO);
    }
}

static void vrrMaybeLogLocked(MadeiraVRRContext *ctx, int mode, int activeRate, double now, BOOL sleeping) {
    if (now - ctx->lastLogTime < 5.0) return;
    ctx->lastLogTime = now;

    const char *topName = NULL;
    uint64_t topCount = 0, skipped = 0;
    unsigned long long skip[MADEIRA_VRR_SKIP_COUNT], delta[MADEIRA_VRR_SKIP_COUNT];
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        uint64_t c = atomic_load_explicit(&g_vrr_skip_reasons[i], memory_order_relaxed);
        skip[i] = c;
        skipped += c;
        delta[i] = c - ctx->lastLoggedSkips[i];
        ctx->lastLoggedSkips[i] = c;
        if (c > topCount) {
            topCount = c;
            topName = kVRRSkipReasonNames[i];
        }
    }

    char suffix[768];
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

    char raw[16] = "na";
    if (ctx->gpuSampleValid) snprintf(raw, sizeof(raw), "%.0f", ctx->gpuRawPct);
    // The legacy numeric fields carry the CPU resolve EMA and GPU load.
    // gpu_valid distinguishes the GPU placeholder from a measured zero.
    dprintf(STDERR_FILENO,
            "[vrr] mode=%d rate=%d%% passes=%llu skipped=%llu resolve_ms=%.2f gpu_pct=%.0f sw=%llu%s"
            " gpu_raw=%s gpu_valid=%d gpu_age_ms=%.0f meter_req=%d meter_symbols=%d meter_dbufs=%llu meter_dt_ms=%.0f"
            " meter_reason=%s resolve_cpu_ms=%.2f eligible=%llu intercepted=%llu physical_area_pct=%.1f"
            " sleep_fast_frames=%llu diag_frames=%llu"
            " skip_mrt=%llu skip_small=%llu skip_iosurf=%llu skip_load=%llu skip_sdr_nodp=%llu"
            " skip_dp_store=%llu skip_dp_load=%llu skip_stencil=%llu skip_msaa=%llu skip_other=%llu rt_fail=%llu"
            " skip_delta=%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu ds_resolves=%llu load_seeds=%llu\n",
            mode, activeRate, (unsigned long long)ctx->totalPasses, (unsigned long long)skipped,
            ctx->resolveMsEma, ctx->gpuSampleValid ? ctx->gpuPctEma : 0.0,
            (unsigned long long)ctx->autoSwitches, suffix, raw, ctx->gpuSampleValid,
            ctx->gpuLastValidTime > 0.0 ? (now - ctx->gpuLastValidTime) * 1000.0 : -1.0,
            ctx->gpuMeterActive, ctx->gpuMeterSymbols, (unsigned long long)ctx->gpuMeterDeltaBufs,
            ctx->gpuMeterDt * 1000.0, ctx->gpuSampleReason ?: "baseline", ctx->resolveMsEma,
            (unsigned long long)ctx->totalEligible, (unsigned long long)ctx->totalPasses, ctx->physicalAreaPct,
            (unsigned long long)atomic_load_explicit(&g_vrr_sleep_fast_frames, memory_order_relaxed),
            (unsigned long long)(ctx->diag ? ctx->diag->frames : ctx->diagFrames),
            skip[0], skip[1], skip[2], skip[3], skip[4], skip[5], skip[6], skip[7], skip[8], skip[9],
            (unsigned long long)ctx->runtimeFailures,
            delta[0], delta[1], delta[2], delta[3], delta[4], delta[5], delta[6], delta[7], delta[8], delta[9],
            (unsigned long long)ctx->dsResolves, (unsigned long long)ctx->loadSeeds);
}

static void vrrStepFrameLocked(MadeiraVRRContext *ctx, double now) {
    int mode = vrrCurrentMode();
    uint64_t passesThisFrame = atomic_exchange_explicit(&g_vrr_frame_eligible_passes, 0, memory_order_relaxed);
    ctx->totalEligible += passesThisFrame;
    int hadEligible = (passesThisFrame > 0) ? 1 : 0;
    atomic_store_explicit(&g_vrr_hud_passes, (int)(passesThisFrame > 9999 ? 9999 : passesThisFrame), memory_order_relaxed);

    if (mode == MADEIRA_VRR_MODE_OFF) {
        vrrSyncMeterLocked(ctx, mode);
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
        return;
    }

    vrrSyncMeterLocked(ctx, mode);
    vrrUpdateGpuSampleLocked(ctx, now);

    int activeRate = 100;
    BOOL sleeping = NO;
    if (mode == MADEIRA_VRR_MODE_BALANCED) {
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        activeRate = 85;
    } else if (mode == MADEIRA_VRR_MODE_PERFORMANCE) {
        atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
        activeRate = 75;
    } else { // MADEIRA_VRR_MODE_AUTO
        if (ctx->autoState.sleeping && !hadEligible) {
            atomic_store_explicit(&g_vrr_hud_sleeping, 1, memory_order_relaxed);
            atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
            vrrMaybeLogLocked(ctx, mode, 100, now, YES);
            return;
        }
        int thermal = atomic_load_explicit(&g_vrr_thermal_state, memory_order_relaxed);
        int prevRate = ctx->autoState.initialized ? ctx->autoState.rate_pct : 100;
        activeRate = madeira_vrr_auto_step(&ctx->autoState, ctx->gpuSampleValid ? ctx->gpuPctEma : -1.0, thermal,
                                           hadEligible, now, 1.5);
        if (activeRate != prevRate) {
            ctx->autoSwitches++;
            dprintf(STDERR_FILENO, "[vrr] auto switch %d%% -> %d%% (gpu=%.0f%% thermal=%s)\n",
                    prevRate, activeRate,
                    ctx->gpuPctEma >= 0.0 ? ctx->gpuPctEma : 0.0,
                    vrrThermalName(thermal));
        }
        sleeping = ctx->autoState.sleeping ? YES : NO;
        atomic_store_explicit(&g_vrr_hud_sleeping, sleeping ? 1 : 0, memory_order_relaxed);
    }

    atomic_store_explicit(&g_vrr_active_rate_pct, activeRate, memory_order_relaxed);
    vrrMaybeLogLocked(ctx, mode, activeRate, now, sleeping);
}

#ifdef MADEIRA_VRR_HOST_TEST
void madeira_vrr_test_step(double now, MadeiraVRRMeterTest *out) {
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    vrrStepFrameLocked(ctx, now);
    *out = (MadeiraVRRMeterTest){
        .ema = ctx->gpuPctEma,
        .raw = ctx->gpuRawPct,
        .valid = ctx->gpuSampleValid,
        .symbols = ctx->gpuMeterSymbols,
        .request = ctx->gpuMeterActive,
        .sleeping = ctx->autoState.sleeping,
        .reason = ctx->gpuSampleReason,
    };
    pthread_mutex_unlock(&g_vrr_mu);
}
#endif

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
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        out->skip_counts[i] = atomic_load_explicit(&g_vrr_skip_reasons[i], memory_order_relaxed);
        out->total_skipped += out->skip_counts[i];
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

static int vrrApplyMode(int mode, BOOL setLive) {
    vrrEnsureObservers();
    int clamped = mode < 0 ? -1 : (mode > 3 ? 3 : mode);
    pthread_mutex_lock(&g_vrr_mu);
    int previous = vrrCurrentMode();
    atomic_store_explicit(&g_vrr_load_pass, -1, memory_order_relaxed);
    vrrLoadPassEnabled();
    atomic_store_explicit(&g_vrr_env_mode_cache, -1, memory_order_relaxed);
    if (setLive) atomic_store_explicit(&g_vrr_live_mode, clamped, memory_order_relaxed);
    int eff = vrrCurrentMode();
    MadeiraVRRContext *ctx = vrrContextLocked();
    if (previous != eff || clamped < 0) {
        vrrResetGpuSampleLocked(ctx);
        if (eff == MADEIRA_VRR_MODE_AUTO) {
            ctx->autoState = (MadeiraVRRAutoState){ .rate_pct = 100 };
        }
    }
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
    return eff;
}

void madeira_vrr_set_live_mode(int mode) {
    vrrApplyMode(mode, YES);
}

int madeira_vrr_refresh_launch_mode(void) {
    return vrrApplyMode(-1, NO);
}

void madeira_vrr_on_memory_warning(void) {
    if (vrrMemAutoEnabled()) {
        int hasIdle = 0;
        pthread_mutex_lock(&g_vrr_mu);
        if (g_vrr) {
            for (MadeiraVRRTextureSlot *slot in g_vrr->colorPool) {
                if (!slot.inUse) { hasIdle = 1; break; }
            }
            if (!hasIdle) {
                for (MadeiraVRRTextureSlot *slot in g_vrr->privateDepthPool) {
                    if (!slot.inUse) { hasIdle = 1; break; }
                }
            }
            if (!hasIdle && g_vrr->activePasses.count == 0 &&
                (g_vrr->depthPool.count > 0 || g_vrr->rateCache.count > 0 || g_vrr->pipeCache != nil)) {
                hasIdle = 1;
            }
        }
        pthread_mutex_unlock(&g_vrr_mu);
        if (!vrrMemShouldReclaim(hasIdle)) {
            return;
        }
    }
    madeira_vrr_release_memory();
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
        if (g_vrr->activePasses.count == 0) {
            [g_vrr->depthPool removeAllObjects];
            [g_vrr->rateCache removeAllObjects];
            g_vrr->pipeCache = nil;
        }
    }
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_reset_session(void) {
    pthread_mutex_lock(&g_vrr_mu);
    vrrDiagFinishLocked(g_vrr, vrrNow());
    g_vrr_diag_session++;
    atomic_store_explicit(&g_vrr_live_mode, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_load_pass, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_env_mode_cache, -1, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_active_rate_pct, 100, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_hud_sleeping, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_hud_passes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_saw_present, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_meter_active, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_present_frame, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_frame_eligible_passes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vrr_sleep_fast_frames, 0, memory_order_relaxed);
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        atomic_store_explicit(&g_vrr_skip_reasons[i], 0, memory_order_relaxed);
    }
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
        vrrResetGpuSampleLocked(g_vrr);
        g_vrr->totalPasses = 0;
        g_vrr->totalEligible = 0;
        g_vrr->diagFrames = 0;
        g_vrr->runtimeFailures = 0;
        g_vrr->physicalAreaPct = 0.0;
        memset(g_vrr->lastLoggedSkips, 0, sizeof(g_vrr->lastLoggedSkips));
        g_vrr->totalDepthResolves = 0;
        g_vrr->dsResolves = g_vrr->loadSeeds = 0;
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

// Called under g_vrr_mu, before rewriting any game attachment. Nothing has
// been marked in-use yet; a failure leaves every pool slot available.
static BOOL vrrPrepareTransfersLocked(MadeiraVRRContext *ctx, MadeiraVRRActivePass *pass,
                                      const VRREligibleInfo *elig) {
    MadeiraVRRPipelineCache *pc = vrrEnsurePipelineCacheLocked(ctx, pass.cb.device);
    if (!pc) return NO;
    pass.colorPSO0 = vrrPipeline(pc, pass.origColor0.pixelFormat, VRRColor, NO);
    if (!pass.colorPSO0) return NO;
    if (pass.colorCount > 1) {
        pass.colorPSO1 = vrrPipeline(pc, pass.origColor1.pixelFormat, VRRColor, NO);
        if (!pass.colorPSO1) return NO;
    }
    MTLPixelFormat fmt = pass.origDepth.pixelFormat;
    if (pass.needsDepthResolve) {
        VRRPlanes planes = pass.needsStencilResolve ? VRRDepthStencil : VRRDepth;
        pass.depthPSO = vrrPipeline(pc, fmt, planes, NO);
        pass.depthDSS = vrrDepthState(pc, planes);
        if (!pass.depthPSO || !pass.depthDSS) return NO;
    }
    if (pass.needsStencilResolve) {
        // The weak hook reports late depth DontCare, but no late stencil action.
        pass.stencilOnlyPSO = vrrPipeline(pc, fmt, VRRStencil, NO);
        pass.stencilOnlyDSS = vrrDepthState(pc, VRRStencil);
        MadeiraVRRTextureSlot *slot = ctx->privateDepthPool[pass.shadowDepthPoolIdx];
        if (!slot.stencilView) slot.stencilView = [slot.texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        pass.stencilView = slot.stencilView;
        if (!pass.stencilView || !pass.stencilOnlyPSO || !pass.stencilOnlyDSS) return NO;
    }

    for (unsigned i = 0; i < pass.colorCount; ++i) {
        if (!elig->seedColor[i]) continue;
        id<MTLTexture> src = elig->origColor[i];
        id<MTLRenderPipelineState> pso = vrrPipeline(pc, src.pixelFormat, VRRColor, YES);
        if (!vrrTransfer(pass, YES, VRRColor, pso, nil, src, nil, i ? pass.shadowColor1 : pass.shadowColor0)) return NO;
    }
    if (elig->seedDepth || elig->seedStencil) {
        // If only stencil loads, the game immediately clears/discards the seeded depth plane.
        VRRPlanes planes = elig->seedStencil ? VRRDepthStencil : VRRDepth;
        id<MTLTexture> view = elig->seedStencil ? [pass.origDepth newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8] : nil;
        if (!vrrTransfer(pass, YES, planes, vrrPipeline(pc, fmt, planes, YES), vrrDepthState(pc, planes),
                         pass.origDepth, view, pass.shadowDepth)) return NO;
    }
    ctx->loadSeeds += elig->seedColor[0] + elig->seedColor[1] + (elig->seedDepth || elig->seedStencil);
    return YES;
}

int madeira_vrr_prepare_render_pass(id<MTLCommandBuffer> cb,
                                    MTLRenderPassDescriptor *desc,
                                    void *out_token_buf,
                                    size_t token_cap) {
    if (__builtin_expect(atomic_load_explicit(&g_vrr_diag_active, memory_order_acquire), 0) && cb && desc)
        vrrDiagRecord(cb, desc);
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
    if (!vrrEvaluateDescriptor(desc, &elig, &skipReason, NULL)) {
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
        ctx->runtimeFailures++;
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }

    int32_t poolIdx0 = -1, poolIdx1 = -1, depthPoolIdx = -1;
    id<MTLTexture> shadow0 = vrrAcquireShadowColorLocked(
        ctx, dev, rateEntry.physW, rateEntry.physH, elig.origColor[0].pixelFormat, nil, &poolIdx0);
    if (!shadow0) {
        ctx->runtimeFailures++;
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }
    id<MTLTexture> shadow1 = nil;
    if (elig.colorCount > 1) {
        shadow1 = vrrAcquireShadowColorLocked(
            ctx, dev, rateEntry.physW, rateEntry.physH, elig.origColor[1].pixelFormat, shadow0, &poolIdx1);
        if (!shadow1) {
            ctx->runtimeFailures++;
            pthread_mutex_unlock(&g_vrr_mu);
            return 0;
        }
    }

    id<MTLTexture> shadowDepth = nil;
    if (elig.origDepth != nil) {
        if (elig.needsDepthResolve || elig.needsStencilResolve || elig.seedDepth || elig.seedStencil) {
            shadowDepth = vrrAcquireShadowPrivateDepthLocked(
                ctx, dev, rateEntry.physW, rateEntry.physH, elig.origDepth.pixelFormat, &depthPoolIdx);
        } else {
            shadowDepth = vrrAcquireShadowDepthLocked(
                ctx, dev, rateEntry.physW, rateEntry.physH, elig.origDepth.pixelFormat);
        }
        if (!shadowDepth) {
            ctx->runtimeFailures++;
            pthread_mutex_unlock(&g_vrr_mu);
            return 0;
        }
    }

    MadeiraVRRActivePass *pass = [[MadeiraVRRActivePass alloc] init];
    pass.cbKey = (uintptr_t)(__bridge void *)cb;
    pass.cb = cb;
    pass.rate = rateEntry;
    pass.colorCount = elig.colorCount;
    pass.colorSlot0 = elig.colorSlot[0];
    pass.colorSlot1 = elig.colorSlot[1];
    pass.origColor0 = elig.origColor[0];
    pass.origColor1 = elig.origColor[1];
    pass.origDepth = elig.origDepth;
    pass.shadowColor0 = shadow0;
    pass.shadowColor1 = shadow1;
    pass.shadowDepth = shadowDepth;
    pass.shadowPoolIdx0 = poolIdx0;
    pass.shadowPoolIdx1 = poolIdx1;
    pass.shadowDepthPoolIdx = depthPoolIdx;
    pass.needsDepthResolve = elig.needsDepthResolve;
    pass.needsStencilResolve = elig.needsStencilResolve;
    if (!vrrPrepareTransfersLocked(ctx, pass, &elig)) {
        ctx->runtimeFailures++;
        pthread_mutex_unlock(&g_vrr_mu);
        return 0;
    }
    ctx->colorPool[poolIdx0].inUse = YES;
    if (poolIdx1 >= 0) ctx->colorPool[poolIdx1].inUse = YES;
    if (depthPoolIdx >= 0) ctx->privateDepthPool[depthPoolIdx].inUse = YES;
    [ctx->activePasses addObject:pass];
    atomic_fetch_add_explicit(&g_vrr_active_encoders, 1, memory_order_release);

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

    MadeiraVRRPassToken tok = {VRR_TOKEN_MAGIC, (uintptr_t)(__bridge void *)pass};
    memcpy(out_token_buf, &tok, sizeof(tok));

    ctx->totalPasses++;
    ctx->physicalAreaPct = 100.0 * ((double)rateEntry.physW * rateEntry.physH) /
                          ((double)elig.logicalW * elig.logicalH);
    pthread_mutex_unlock(&g_vrr_mu);
    return 1;
}

void madeira_vrr_register_encoder(id<MTLRenderCommandEncoder> enc,
                                  id<MTLCommandBuffer> cb,
                                  const void *token_buf) {
    if (!cb || !token_buf) return;
    MadeiraVRRPassToken tok;
    memcpy(&tok, token_buf, sizeof(tok));
    if (tok.magic != VRR_TOKEN_MAGIC) return;
    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        for (NSUInteger i = 0; i < g_vrr->activePasses.count; ++i) {
            MadeiraVRRActivePass *pass = g_vrr->activePasses[i];
            if ((uintptr_t)(__bridge void *)pass != tok.passKey || pass.cb != cb) continue;
            if (enc) {
                pass.encKey = (uintptr_t)(__bridge void *)enc;
            } else {
                vrrReleasePassSlotsLocked(g_vrr, pass);
                [g_vrr->activePasses removeObjectAtIndex:i];
                atomic_fetch_sub_explicit(&g_vrr_active_encoders, 1, memory_order_relaxed);
                g_vrr->runtimeFailures++;
            }
            break;
        }
    }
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
    }
    pthread_mutex_unlock(&g_vrr_mu);

    if (!pass) return;

    double t0 = vrrNow();
    BOOL didResolve = NO, didDepthResolve = NO, didStencilResolve = NO;
    unsigned failures = 0;
    for (unsigned i = 0; i < pass.colorCount; ++i) {
        if (i ? pass.skipResolve1 : pass.skipResolve0) continue;
        if (vrrTransfer(pass, NO, VRRColor, i ? pass.colorPSO1 : pass.colorPSO0, nil,
                        i ? pass.shadowColor1 : pass.shadowColor0, nil, i ? pass.origColor1 : pass.origColor0))
            didResolve = YES;
        else failures++;
    }
    BOOL depth = pass.needsDepthResolve && !pass.skipDepthResolve;
    BOOL stencil = pass.needsStencilResolve;
    if (depth || stencil) {
        VRRPlanes planes = (depth ? VRRDepth : 0) | (stencil ? VRRStencil : 0);
        if (vrrTransfer(pass, NO, planes, depth ? pass.depthPSO : pass.stencilOnlyPSO,
                        depth ? pass.depthDSS : pass.stencilOnlyDSS, pass.shadowDepth, pass.stencilView, pass.origDepth)) {
            didResolve = YES;
            didDepthResolve = depth;
            didStencilResolve = stencil;
        } else failures++;
    }
    double resolveMs = didResolve ? (vrrNow() - t0) * 1000.0 : 0.0;

    pthread_mutex_lock(&g_vrr_mu);
    if (g_vrr) {
        vrrReleasePassSlotsLocked(g_vrr, pass);
        g_vrr->runtimeFailures += failures;
        if (didDepthResolve) g_vrr->totalDepthResolves++;
        if (didDepthResolve && didStencilResolve) g_vrr->dsResolves++;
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
    uint64_t frame = atomic_fetch_add_explicit(&g_vrr_present_frame, 1, memory_order_relaxed);
    if (atomic_load_explicit(&g_vrr_hud_sleeping, memory_order_relaxed) &&
        (frame & (MADEIRA_VRR_SLEEP_PROBE_INTERVAL - 1)))
        atomic_fetch_add_explicit(&g_vrr_sleep_fast_frames, 1, memory_order_relaxed);

    int mode = vrrCurrentMode();
    int diagnostic = atomic_load_explicit(&g_vrr_diag_active, memory_order_acquire);
    if (mode == MADEIRA_VRR_MODE_OFF && !diagnostic) return;
    vrrEnsureObservers();
    double now = vrrNow();
    pthread_mutex_lock(&g_vrr_mu);
    MadeiraVRRContext *ctx = vrrContextLocked();
    ctx->sawPresent = YES;
    ctx->lastPresentTime = now;
    if (ctx->diag) vrrDiagEndFrameLocked(ctx->diag);
    vrrStepFrameLocked(ctx, now);
    pthread_mutex_unlock(&g_vrr_mu);
}

void madeira_vrr_on_commit(id<MTLCommandBuffer> cb) {
    if (!cb) return;
    int active = atomic_load_explicit(&g_vrr_active_encoders, memory_order_acquire);
    if (__builtin_expect(atomic_load_explicit(&g_vrr_diag_active, memory_order_acquire), 0)) {
        pthread_mutex_lock(&g_vrr_mu);
        if (g_vrr && g_vrr->diag && g_vrr->diag->cbKey == (uintptr_t)(__bridge void *)cb)
            g_vrr->diag->cbKey = 0;
        pthread_mutex_unlock(&g_vrr_mu);
    }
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
