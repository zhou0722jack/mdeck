// Real Apple Silicon ANE + Metal GPU end-to-end regression harness for
// VideoToolbox AI Frame Generation (Mode 3 AI 2x & Mode 4 AI Adaptive 120Hz).
// Includes production MadeiraFrameGen.m directly (like framegen-handoff-gpu.m)
// to test real Metal shaders, real CVPixelBuffer NV12 pools, real ANE warmup
// and interpolation, error-path unblock, fallbacks, and memory teardown.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "../../app/Madeira/Winios/MadeiraFrameGen.m"
#pragma clang diagnostic pop
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int testVsync;
int madeira_get_vsync_locked(void) { return testVsync; }

@interface VTTestDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, weak) CAMetalLayer *layer;
@property (nonatomic) NSUInteger drawableID;
@property (nonatomic) CFTimeInterval presentedTime;
@property (nonatomic) int presentCount;
@property (nonatomic) CFTimeInterval lastPresentTime;
@property (nonatomic, strong) NSMutableArray *scheduledHandlers;
@end
@implementation VTTestDrawable
- (instancetype)init {
    self = [super init];
    if (self) _scheduledHandlers = [NSMutableArray array];
    return self;
}
- (void)firePresentScheduled {
    NSArray *copy = nil;
    @synchronized(self) {
        copy = [self.scheduledHandlers copy];
        [self.scheduledHandlers removeAllObjects];
    }
    for (void (^h)(id<MTLDrawable>) in copy) h(self);
}
- (void)present {
    self.presentCount++;
    self.lastPresentTime = CACurrentMediaTime();
    [self firePresentScheduled];
}
- (void)presentAtTime:(CFTimeInterval)presentationTime {
    self.presentCount++;
    self.lastPresentTime = presentationTime;
    [self firePresentScheduled];
}
- (void)presentAfterMinimumDuration:(__unused CFTimeInterval)duration {
    self.presentCount++;
    self.lastPresentTime = CACurrentMediaTime();
    [self firePresentScheduled];
}
- (void)addPresentedHandler:(__unused MTLDrawablePresentedHandler)block {}
- (void)addPresentScheduledHandler:(void (^)(id<MTLDrawable>))block {
    if (!block) return;
    @synchronized(self) {
        [self.scheduledHandlers addObject:[block copy]];
    }
}
@end

@interface VTTestLayer : CAMetalLayer
@property (nonatomic, strong) NSMutableArray<VTTestDrawable *> *pool;
@property (nonatomic) NSUInteger cursor;
@property (nonatomic, strong) VTTestDrawable *lastIssued;
@end
@implementation VTTestLayer
- (id<CAMetalDrawable>)madeiraRealNextDrawable {
    if (self.pool.count == 0) return nil;
    VTTestDrawable *d = self.pool[self.cursor % self.pool.count];
    self.cursor++;
    self.lastIssued = d;
    return (id)d;
}
@end

@interface VTTestCommandBuffer : NSObject
@property (nonatomic, strong) id<MTLCommandBuffer> metal;
@property (nonatomic, strong) id<MTLDrawable> presented;
@property (nonatomic) CFTimeInterval presentedAt;
@end
@implementation VTTestCommandBuffer
- (id)forwardingTargetForSelector:(SEL)selector { (void)selector; return self.metal; }
- (void)presentDrawable:(id<MTLDrawable>)drawable {
    self.presented = drawable;
    self.presentedAt = 0;
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time {
    self.presented = drawable;
    self.presentedAt = time;
}
@end

// Simulates a producer CB GPU error that skipped encodeSignalEvent.
@interface VTFailedCommandBuffer : VTTestCommandBuffer
@end
@implementation VTFailedCommandBuffer
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value { (void)event; (void)value; }
- (MTLCommandBufferStatus)status { return MTLCommandBufferStatusError; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    __weak VTFailedCommandBuffer *weakSelf = self;
    [self.metal addCompletedHandler:^(__unused id<MTLCommandBuffer> cb) { handler((id)weakSelf); }];
}
@end

static id<MTLDevice> testDevice;
static id<MTLCommandQueue> testQueue;

static id<MTLTexture> sharedTex(MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id<MTLTexture> t = [testDevice newTextureWithDescriptor:d];
    assert(t);
    return t;
}

static VTTestCommandBuffer *makeCB(void) {
    VTTestCommandBuffer *cb = [VTTestCommandBuffer new];
    cb.metal = [testQueue commandBuffer];
    assert(cb.metal);
    return cb;
}

static VTTestLayer *makeLayer(MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    VTTestLayer *layer = [VTTestLayer layer];
    layer.device = testDevice;
    layer.framebufferOnly = NO;
    layer.drawableSize = CGSizeMake(w, h);
    layer.pixelFormat = fmt;
    layer.pool = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        VTTestDrawable *d = [VTTestDrawable new];
        d.texture = sharedTex(fmt, w, h);
        d.layer = layer;
        [layer.pool addObject:d];
    }
    return layer;
}

static void drainMTLQueue(id<MTLCommandQueue> q, double timeoutSec, const char *name) {
    if (!q) return;
    id<MTLCommandBuffer> drain = [q commandBuffer];
    assert(drain);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [drain addCompletedHandler:^(__unused id<MTLCommandBuffer> c) {
        dispatch_semaphore_signal(done);
    }];
    [drain commit];
    int64_t ns = (int64_t)(timeoutSec * (double)NSEC_PER_SEC);
    long rc = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, ns));
    if (rc != 0) {
        fprintf(stderr, "TIMEOUT draining %s (label=%s)\n", name, q.label ? q.label.UTF8String : "nil");
    }
    assert(rc == 0 && "MTLCommandQueue drain timed out (possible MTLSharedEvent deadlock)");
}

static void commitAndDrainCB(VTTestCommandBuffer *cb, double timeoutSec) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [cb.metal addCompletedHandler:^(__unused id<MTLCommandBuffer> c) {
        dispatch_semaphore_signal(done);
    }];
    [cb.metal commit];
    int64_t ns = (int64_t)(timeoutSec * (double)NSEC_PER_SEC);
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, ns)) == 0);
}

// Mode 4 async ANE midpoint: wait until no request is queued or running on the ANE.
static int waitAsyncIdle(MadeiraFGState *s, double timeoutSec) {
    double deadline = CACurrentMediaTime() + timeoutSec;
    dispatch_sync(vtAsyncQueue(), ^{});
    while (atomic_load_explicit(&s->vtAsyncInFlight, memory_order_acquire)) {
        if (CACurrentMediaTime() > deadline) return 0;
        usleep(1000);
    }
    return 1;
}

static int waitForMidReady(MadeiraFGState *s, int slot, double timeoutSec) {
    if (!waitAsyncIdle(s, timeoutSec)) return 0;
    pthread_mutex_lock(&s->adaptMu);
    int ready = s->slotMidReady[slot] && s->slotMidSeq[slot] == s->slotSeq[slot];
    pthread_mutex_unlock(&s->adaptMu);
    return ready;
}

static void drainStateQueues(MadeiraFGState *s, double timeoutSec) {
    if (!s) return;
    if (s->flowQueue) drainMTLQueue(s->flowQueue, timeoutSec, "flowQueue");
    if (s->vtQueue) drainMTLQueue(s->vtQueue, timeoutSec, "vtQueue");
    if (s->presentQueue) dispatch_sync(s->presentQueue, ^{});
    if (s->displayQueue) drainMTLQueue(s->displayQueue, timeoutSec, "displayQueue");
}

static float pattern(float x, float y) {
    float v = 0;
    for (int octave = 0; octave < 4; octave++) {
        float scale = 8.0f * (1 << octave), gx = x / scale, gy = y / scale;
        int ix = (int)floorf(gx), iy = (int)floorf(gy);
        float fx = gx - ix, fy = gy - iy;
        fx = fx * fx * (3.0f - 2.0f * fx);
        fy = fy * fy * (3.0f - 2.0f * fy);
        float a[4];
        for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
            uint32_t h = (uint32_t)(ix + i) * 374761393u + (uint32_t)(iy + j) * 668265263u + (uint32_t)octave * 982451653u;
            h = (h ^ (h >> 13)) * 1274126177u;
            h ^= h >> 16;
            a[j * 2 + i] = (h & 65535) / 65535.0f;
        }
        float n = (a[0] * (1.0f - fx) + a[1] * fx) * (1.0f - fy) + (a[2] * (1.0f - fx) + a[3] * fx) * fy;
        v += n * 0.22f;
    }
    return 0.06f + v;
}

static void fillPattern(id<MTLTexture> tex, float dx, float dy, BOOL cut, BOOL flatMidGray) {
    int w = (int)tex.width, h = (int)tex.height;
    uint8_t *px = calloc((size_t)w * h * 4, 1);
    assert(px);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            size_t i = ((size_t)y * w + x) * 4;
            uint8_t c;
            if (flatMidGray) {
                c = 128;
            } else {
                float v = cut ? 0.95f : pattern((float)x + dx, (float)y + dy);
                c = (uint8_t)fminf(255.0f, fmaxf(0.0f, v * 255.0f + 0.5f));
            }
            px[i] = px[i + 1] = px[i + 2] = c;
            px[i + 3] = 255;
        }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h)
           mipmapLevel:0 withBytes:px bytesPerRow:(NSUInteger)w * 4];
    free(px);
}

static int waitForVTReady(MadeiraFGState *s, double timeoutSec) {
    double deadline = CACurrentMediaTime() + timeoutSec;
    while (CACurrentMediaTime() < deadline) {
        int st = atomic_load_explicit(&s->vtState, memory_order_acquire);
        if (st != FGVTStateIniting) return st;
        usleep(10000);
    }
    return atomic_load_explicit(&s->vtState, memory_order_acquire);
}

static void testModeParsingAndSupport(void) {
    madeira_fg_reset_session();
    unsetenv("MADEIRA_FRAMEGEN");
    assert(madeira_fg_hook_enabled() == 0);
    struct { const char *val; int expected; } cases[] = {
        {"", 0}, {"0", 0}, {"off", 0}, {"OFF", 0}, {"false", 0}, {"FALSE", 0},
        {"1", 1}, {"metalfx", 1}, {"METALFX", 1},
        {"2", 2}, {"adaptive", 2}, {"ADAPTIVE", 2},
        {"3", 3}, {"vt", 3}, {"VT", 3}, {"ai", 3}, {"AI", 3},
        {"4", 4}, {"vt_adaptive", 4}, {"VT_ADAPTIVE", 4}, {"ai_adaptive", 4}, {"AI_ADAPTIVE", 4},
        {"5", 5}, {"auto", 5}, {"AUTO", 5},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        setenv("MADEIRA_FRAMEGEN", cases[i].val, 1);
        int got = madeira_fg_hook_enabled();
        assert(got == cases[i].expected);
    }
    // Live override preserves modes 0..5, clamps >5 to 5, and <0 falls back to env.
    setenv("MADEIRA_FRAMEGEN", "vt_adaptive", 1);
    for (int m = 0; m <= 5; m++) {
        madeira_fg_set_live_enabled(m);
        assert(madeira_fg_hook_enabled() == m);
    }
    madeira_fg_set_live_enabled(99);
    assert(madeira_fg_hook_enabled() == 5);
    madeira_fg_set_live_enabled(-1);
    assert(madeira_fg_hook_enabled() == 4);
    unsetenv("MADEIRA_FRAMEGEN");
    assert(madeira_fg_hook_enabled() == 0);

    int vtSup = madeira_fg_is_vt_supported();
    if (@available(macOS 26.0, *)) {
        assert(vtSup == 1);
    }
    printf("mode parsing (0..5, vt/ai/vt_adaptive/ai_adaptive/auto, live override) + madeira_fg_is_vt_supported()=%d PASS\n", vtSup);
}

static void testBT709RoundTripColorAccuracy(void) {
    // Test real Metal GPU fg_bgra_to_nv12 -> NV12 CVPixelBuffer -> fg_nv12_present_frag
    // across neutral grays (0..255), primaries/secondaries/midtones, and smooth gradients
    // for BOTH BGRA8Unorm and BGRA8Unorm_sRGB render targets, plus sceneCut=1 realCur fallback.
    const int W = 512, H = 320;
    uint8_t *srcPx = calloc((size_t)W * H * 4, 1);
    assert(srcPx);

    // Rows 0..15: all 256 neutral grays, each as a 2x2-aligned 2x16 strip (x = g*2, g*2+1)
    for (int y = 0; y < 16; y++) {
        for (int g = 0; g < 256; g++) {
            for (int dx = 0; dx < 2; dx++) {
                size_t i = ((size_t)y * W + (size_t)(g * 2 + dx)) * 4;
                srcPx[i] = srcPx[i + 1] = srcPx[i + 2] = (uint8_t)g;
                srcPx[i + 3] = 255;
            }
        }
    }
    // Rows 16..143: 16x16 solid color swatches covering primaries, secondaries, and midtones
    const uint8_t swatches[][3] = {
        // {B, G, R}
        {0, 0, 0}, {255, 255, 255}, {0, 0, 255}, {0, 255, 0}, {255, 0, 0},
        {0, 255, 255}, {255, 255, 0}, {255, 0, 255},
        {128, 128, 128}, {64, 128, 192}, {192, 64, 128}, {128, 192, 64},
        {32, 96, 224}, {224, 96, 32}, {96, 224, 32}, {32, 224, 96},
        {16, 16, 16}, {235, 235, 235}, {240, 128, 16}, {16, 128, 240},
        {200, 150, 100}, {100, 150, 200}, {150, 100, 200}, {200, 100, 150},
        {48, 48, 200}, {48, 200, 48}, {200, 48, 48}, {180, 180, 50},
        {50, 180, 180}, {180, 50, 180}, {250, 10, 120}, {10, 250, 120},
    };
    const int numSwatches = (int)(sizeof(swatches) / sizeof(swatches[0]));
    for (int y = 16; y < 144; y++) {
        for (int x = 0; x < W; x++) {
            int idx = (x / 16) % numSwatches;
            size_t i = ((size_t)y * W + (size_t)x) * 4;
            srcPx[i + 0] = swatches[idx][0];
            srcPx[i + 1] = swatches[idx][1];
            srcPx[i + 2] = swatches[idx][2];
            srcPx[i + 3] = 255;
        }
    }
    // Rows 144..319: smooth 2x2-aligned RGB gradients (no wrap discontinuity)
    for (int y = 144; y < H; y++) {
        int gy = (y - 144) & ~1;
        for (int x = 0; x < W; x++) {
            int gx = x & ~1;
            size_t i = ((size_t)y * W + (size_t)x) * 4;
            srcPx[i + 0] = (uint8_t)((gx * 255) / (W - 2));                                // B ramp
            srcPx[i + 1] = (uint8_t)((gy * 255) / (H - 144 - 2));                          // G ramp
            srcPx[i + 2] = (uint8_t)((gx * 127) / (W - 2) + (gy * 128) / (H - 144 - 2));   // R diagonal ramp
            srcPx[i + 3] = 255;
        }
    }

    // Build real MadeiraFGState with Metal 3.0 shaders + CVMetalTextureCache NV12 slot
    MadeiraFGState *s = [MadeiraFGState new];
    s->device = testDevice;
    s->presentPipelines = [NSMutableDictionary dictionary];
    s->nv12PresentPipelines = [NSMutableDictionary dictionary];
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    NSError *err = nil;
    s->library = [testDevice newLibraryWithSource:@(g_fg_msl) options:opts error:&err];
    assert(s->library && !err);
    s->bgraToNv12 = kernel(s, @"fg_bgra_to_nv12");
    assert(s->bgraToNv12);
    CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, testDevice, NULL, &s->vtTexCache);
    assert(cr == kCVReturnSuccess && s->vtTexCache);
    assert(allocNV12Slot(s->vtTexCache, nil, W, H, YES,
                         &s->vtInPB[0], &s->vtInCVY[0], &s->vtInCVUV[0], &s->vtInY[0], &s->vtInUV[0]));

    id<MTLTexture> srcTex = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    [srcTex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:srcPx bytesPerRow:(NSUInteger)W * 4];
    id<MTLTexture> realCutTex = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    uint8_t *cutPx = calloc((size_t)W * H * 4, 1);
    for (int i = 0; i < W * H; i++) {
        cutPx[i * 4 + 0] = 44; cutPx[i * 4 + 1] = 128; cutPx[i * 4 + 2] = 212; cutPx[i * 4 + 3] = 255;
    }
    [realCutTex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:cutPx bytesPerRow:(NSUInteger)W * 4];

    // Step 1: BGRA -> NV12 compute
    {
        id<MTLCommandBuffer> cb = [testQueue commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setTexture:srcTex atIndex:0];
        [ce setTexture:s->vtInY[0] atIndex:1];
        [ce setTexture:s->vtInUV[0] atIndex:2];
        dispatch(ce, s->bgraToNv12, s->vtInUV[0]);
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
    }

    FGSceneStats noCut = {0, 0, 0, 0};
    FGSceneStats yesCut = {1.0f, 0.5f, 1.0f, 0};
    id<MTLBuffer> noCutBuf = [testDevice newBufferWithBytes:&noCut length:sizeof(noCut) options:MTLResourceStorageModeShared];
    id<MTLBuffer> yesCutBuf = [testDevice newBufferWithBytes:&yesCut length:sizeof(yesCut) options:MTLResourceStorageModeShared];

    MTLPixelFormat fmts[2] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB };
    uint8_t *gotPx = calloc((size_t)W * H * 4, 1);
    assert(gotPx);

    for (int fi = 0; fi < 2; fi++) {
        MTLPixelFormat dstFmt = fmts[fi];
        id<MTLTexture> outTex = sharedTex(dstFmt, W, H);
        id<MTLRenderPipelineState> pipe = nv12PresentPipeline(s, dstFmt);
        assert(pipe);

        // NV12 -> BGRA present (sceneCut = 0)
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = outTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [testQueue commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipe];
        [re setFragmentTexture:s->vtInY[0] atIndex:0];
        [re setFragmentTexture:s->vtInUV[0] atIndex:1];
        [re setFragmentTexture:realCutTex atIndex:2];
        [re setFragmentBuffer:noCutBuf offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        [outTex getBytes:gotPx bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

        int maxGrayErr = 0, maxSwatchErr = 0, maxGradErr = 0;
        // Neutral grays (rows 2..13, avoiding vertical border between gray row and swatch row)
        for (int y = 2; y < 14; y++) {
            for (int x = 0; x < W; x++) {
                size_t i = ((size_t)y * W + (size_t)x) * 4;
                assert(gotPx[i + 3] == 255);
                for (int c = 0; c < 3; c++) {
                    int e = abs((int)gotPx[i + c] - (int)srcPx[i + c]);
                    if (e > maxGrayErr) maxGrayErr = e;
                }
            }
        }
        // Solid swatches interior (inset by 2 px from 16x16 tile boundaries so 4:2:0 linear UV sampler stays inside tile)
        for (int y = 18; y < 142; y++) {
            for (int tile = 0; tile < W / 16; tile++) {
                for (int dx = 2; dx < 14; dx++) {
                    int x = tile * 16 + dx;
                    size_t i = ((size_t)y * W + (size_t)x) * 4;
                    assert(gotPx[i + 3] == 255);
                    for (int c = 0; c < 3; c++) {
                        int e = abs((int)gotPx[i + c] - (int)srcPx[i + c]);
                        if (e > maxSwatchErr) maxSwatchErr = e;
                    }
                }
            }
        }
        // Smooth gradients (inset by 4 px from row 144 boundary and edges)
        for (int y = 148; y < H - 4; y++) {
            for (int x = 4; x < W - 4; x++) {
                size_t i = ((size_t)y * W + (size_t)x) * 4;
                for (int c = 0; c < 3; c++) {
                    int e = abs((int)gotPx[i + c] - (int)srcPx[i + c]);
                    if (e > maxGradErr) maxGradErr = e;
                }
            }
        }
        printf("BT.709 BGRA->NV12->BGRA fmt=%lu maxErr(gray=%d, swatch=%d, grad=%d) / 255\n",
               (unsigned long)dstFmt, maxGrayErr, maxSwatchErr, maxGradErr);
        assert(maxGrayErr <= 2);
        assert(maxSwatchErr <= 2);
        assert(maxGradErr <= 2);

        // Verify sceneCut=1.0 switches directly to realCur without double-gamma
        cb = [testQueue commandBuffer];
        re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipe];
        [re setFragmentTexture:s->vtInY[0] atIndex:0];
        [re setFragmentTexture:s->vtInUV[0] atIndex:1];
        [re setFragmentTexture:realCutTex atIndex:2];
        [re setFragmentBuffer:yesCutBuf offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        [outTex getBytes:gotPx bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        int maxCutErr = 0;
        for (int i = 0; i < W * H * 4; i++) {
            int e = abs((int)gotPx[i] - (int)cutPx[i]);
            if (e > maxCutErr) maxCutErr = e;
        }
        printf("NV12 present sceneCut=1 fmt=%lu maxErr=%d / 255\n", (unsigned long)dstFmt, maxCutErr);
        assert(maxCutErr <= 1);
    }

    free(gotPx);
    free(cutPx);
    free(srcPx);
    freeNV12Pool(s);
}

static void testVTWorkingSize(void) {
    struct { NSUInteger w, h, ew, eh; BOOL ok; } cases[] = {
        {1280, 720, 960, 540, YES},
        {1440, 810, 960, 540, YES}, // 2/3 repeating double must still hit exact 960x540
        {1600, 900, 960, 540, YES},
        {1920, 1080, 960, 540, YES},
        {2420, 1668, 866, 596, YES},
        {512, 320, 512, 320, YES},
        {256, 256, 256, 256, YES},
        {321, 200, 320, 200, YES},
        {960, 540, 960, 540, YES},
        {962, 540, 960, 538, YES},
        {32, 32, 0, 0, NO},
        {63, 200, 0, 0, NO},
        {4000, 120, 0, 0, NO},     // extreme aspect: short side shrinks below 64
        {16386, 1024, 0, 0, NO},   // > 16384 rejected before any scaling
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSUInteger w = 7, h = 7;
        NSInteger maxDim = 0, maxPix = 0;
        BOOL ok = vtComputeWorkingSize(cases[i].w, cases[i].h, &w, &h, &maxDim, &maxPix);
        printf("vtComputeWorkingSize %lux%lu -> %s %lux%lu (hw maxDim=%ld maxPix=%ld)\n",
               (unsigned long)cases[i].w, (unsigned long)cases[i].h, ok ? "OK" : "NO",
               (unsigned long)w, (unsigned long)h, (long)maxDim, (long)maxPix);
        assert(ok == cases[i].ok);
        assert(maxDim > 0 && maxPix > 0);
        if (ok) {
            assert(w == cases[i].ew && h == cases[i].eh);
            assert((w & 1) == 0 && (h & 1) == 0 && w >= 64 && h >= 64);
            assert(w <= 960 && h <= 960 && w * h <= 960 * 540);
            assert(vtDimensionsSupported(w, h, NULL, NULL));
        } else {
            assert(w == 0 && h == 0);
        }
    }
    printf("vtComputeWorkingSize (<=960x540-equivalent, even, 1:1 inside cap) PASS\n");
}

// 1280x720 BGRA -> 960x540 NV12 in the same fg_bgra_to_nv12 pass (hardware bilinear),
// NV12 -> 1280x720 present, plus sceneCut realCur linear upscale 1280x720 -> 1920x1080.
static void testNV12DownscaleAndSceneCutUpscale(void) {
    const int W = 1280, H = 720, VW = 960, VH = 540, OW = 1920, OH = 1080;
    MadeiraFGState *s = [MadeiraFGState new];
    s->device = testDevice;
    s->presentPipelines = [NSMutableDictionary dictionary];
    s->nv12PresentPipelines = [NSMutableDictionary dictionary];
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    NSError *err = nil;
    s->library = [testDevice newLibraryWithSource:@(g_fg_msl) options:opts error:&err];
    assert(s->library && !err);
    s->bgraToNv12 = kernel(s, @"fg_bgra_to_nv12");
    assert(s->bgraToNv12);
    assert(CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, testDevice, NULL, &s->vtTexCache) == kCVReturnSuccess);
    assert(allocNV12Slot(s->vtTexCache, nil, VW, VH, YES,
                         &s->vtInPB[0], &s->vtInCVY[0], &s->vtInCVUV[0], &s->vtInY[0], &s->vtInUV[0]));
    assert(CVPixelBufferGetWidth(s->vtInPB[0]) == VW && CVPixelBufferGetHeight(s->vtInPB[0]) == VH);

    // Rows 0..359: 80x80 solid swatches. Rows 360..719: smooth 2-D RGB ramps.
    const uint8_t sw[8][3] = { {0,0,0}, {255,255,255}, {0,0,255}, {0,255,0}, {255,0,0},
                               {64,128,192}, {200,150,100}, {32,224,96} };
    uint8_t *srcPx = calloc((size_t)W * H * 4, 1);
    assert(srcPx);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        size_t i = ((size_t)y * W + x) * 4;
        if (y < 360) {
            int k = ((x / 80) + (y / 80)) % 8;
            srcPx[i] = sw[k][0]; srcPx[i + 1] = sw[k][1]; srcPx[i + 2] = sw[k][2];
        } else {
            srcPx[i] = (uint8_t)((x * 255) / (W - 1));
            srcPx[i + 1] = (uint8_t)(((y - 360) * 255) / 359);
            srcPx[i + 2] = (uint8_t)((x * 100) / (W - 1) + ((y - 360) * 100) / 359);
        }
        srcPx[i + 3] = 255;
    }
    id<MTLTexture> srcTex = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    [srcTex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:srcPx bytesPerRow:(NSUInteger)W * 4];
    {
        id<MTLCommandBuffer> cb = [testQueue commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setTexture:srcTex atIndex:0];
        [ce setTexture:s->vtInY[0] atIndex:1];
        [ce setTexture:s->vtInUV[0] atIndex:2];
        dispatch(ce, s->bgraToNv12, s->vtInUV[0]);
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
    }
    // Direct Y-plane check (video range BT.709) at swatch interiors of the 960x540 plane.
    CVPixelBufferLockBaseAddress(s->vtInPB[0], kCVPixelBufferLock_ReadOnly);
    const uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(s->vtInPB[0], 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(s->vtInPB[0], 0);
    int maxYErr = 0;
    for (int ty = 0; ty < 4; ty++) for (int tx = 0; tx < 16; tx++) {
        int k = (tx + ty) % 8;
        double lin = (0.2126 * sw[k][2] + 0.7152 * sw[k][1] + 0.0722 * sw[k][0]) / 255.0;
        int expY = (int)lround(16.0 + 219.0 * lin);
        for (int yy = 8; yy < 52; yy += 4) for (int xx = 8; xx < 52; xx += 4) {
            int py = ty * 60 + yy, px = tx * 60 + xx; // 80 px tiles -> 60 px at 0.75x
            int e = abs((int)yPlane[(size_t)py * yStride + px] - expY);
            if (e > maxYErr) maxYErr = e;
        }
    }
    CVPixelBufferUnlockBaseAddress(s->vtInPB[0], kCVPixelBufferLock_ReadOnly);
    printf("NV12 1280x720 -> 960x540 Y-plane swatch maxErr=%d / 255\n", maxYErr);
    assert(maxYErr <= 1);

    // Smooth gradient realCur for the sceneCut upscale check.
    uint8_t *cutPx = calloc((size_t)W * H * 4, 1);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        size_t i = ((size_t)y * W + x) * 4;
        cutPx[i] = (uint8_t)((x * 200) / (W - 1) + 20);
        cutPx[i + 1] = (uint8_t)((y * 180) / (H - 1) + 30);
        cutPx[i + 2] = (uint8_t)(((x + y) * 150) / (W + H - 2) + 50);
        cutPx[i + 3] = 255;
    }
    id<MTLTexture> realTex = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    [realTex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:cutPx bytesPerRow:(NSUInteger)W * 4];
    FGSceneStats noCut = {0, 0, 0, 0}, yesCut = {1.0f, 0.5f, 1.0f, 0};
    id<MTLBuffer> noCutBuf = [testDevice newBufferWithBytes:&noCut length:sizeof(noCut) options:MTLResourceStorageModeShared];
    id<MTLBuffer> yesCutBuf = [testDevice newBufferWithBytes:&yesCut length:sizeof(yesCut) options:MTLResourceStorageModeShared];
    MTLPixelFormat fmts[2] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB };
    for (int fi = 0; fi < 2; fi++) {
        id<MTLRenderPipelineState> pipe = nv12PresentPipeline(s, fmts[fi]);
        assert(pipe);
        // (a) 960x540 NV12 -> 1280x720 present must reproduce the source.
        id<MTLTexture> outTex = sharedTex(fmts[fi], W, H);
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = outTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [testQueue commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipe];
        [re setFragmentTexture:s->vtInY[0] atIndex:0];
        [re setFragmentTexture:s->vtInUV[0] atIndex:1];
        [re setFragmentTexture:realTex atIndex:2];
        [re setFragmentBuffer:noCutBuf offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        uint8_t *got = calloc((size_t)W * H * 4, 1);
        [outTex getBytes:got bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        int maxSwatch = 0, maxGrad = 0;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            size_t i = ((size_t)y * W + x) * 4;
            BOOL swatchInterior = (y < 360) && (x % 80) >= 8 && (x % 80) < 72 && (y % 80) >= 8 && (y % 80) < 72 && y < 352;
            BOOL gradInterior = (y >= 372) && (y < H - 8) && (x >= 8) && (x < W - 8);
            if (!swatchInterior && !gradInterior) continue;
            for (int c = 0; c < 3; c++) {
                int e = abs((int)got[i + c] - (int)srcPx[i + c]);
                if (swatchInterior && e > maxSwatch) maxSwatch = e;
                if (gradInterior && e > maxGrad) maxGrad = e;
            }
        }
        free(got);
        printf("NV12 960x540 -> 1280x720 present fmt=%lu maxErr(swatch=%d, grad=%d) / 255\n",
               (unsigned long)fmts[fi], maxSwatch, maxGrad);
        assert(maxSwatch <= 2 && maxGrad <= 3);

        // (b) sceneCut=1: realCur (1280x720) must be linearly filtered to 1920x1080.
        id<MTLTexture> bigOut = sharedTex(fmts[fi], OW, OH);
        rp.colorAttachments[0].texture = bigOut;
        cb = [testQueue commandBuffer];
        re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipe];
        [re setFragmentTexture:s->vtInY[0] atIndex:0];
        [re setFragmentTexture:s->vtInUV[0] atIndex:1];
        [re setFragmentTexture:realTex atIndex:2];
        [re setFragmentBuffer:yesCutBuf offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        uint8_t *big = calloc((size_t)OW * OH * 4, 1);
        [bigOut getBytes:big bytesPerRow:(NSUInteger)OW * 4 fromRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0];
        double maxLinErr = 0;
        for (int Y = 2; Y < OH - 2; Y += 3) for (int X = 2; X < OW - 2; X += 3) {
            double fx = (X + 0.5) * (double)W / OW - 0.5, fy = (Y + 0.5) * (double)H / OH - 0.5;
            int x0 = (int)floor(fx), y0 = (int)floor(fy);
            double ax = fx - x0, ay = fy - y0;
            for (int c = 0; c < 3; c++) {
                double v00 = cutPx[((size_t)y0 * W + x0) * 4 + c], v10 = cutPx[((size_t)y0 * W + x0 + 1) * 4 + c];
                double v01 = cutPx[((size_t)(y0 + 1) * W + x0) * 4 + c], v11 = cutPx[((size_t)(y0 + 1) * W + x0 + 1) * 4 + c];
                double expv = (v00 * (1 - ax) + v10 * ax) * (1 - ay) + (v01 * (1 - ax) + v11 * ax) * ay;
                double e = fabs((double)big[((size_t)Y * OW + X) * 4 + c] - expv);
                if (e > maxLinErr) maxLinErr = e;
            }
        }
        free(big);
        printf("NV12 present sceneCut=1 realCur 1280x720 -> 1920x1080 linear fmt=%lu maxErr=%.2f / 255\n",
               (unsigned long)fmts[fi], maxLinErr);
        assert(maxLinErr <= 1.6);
    }
    free(cutPx);
    free(srcPx);
    freeNV12Pool(s);
}

// MAE of an output texture against the moving pattern, mapping output pixels back into
// input-pattern coordinates (supports deferred-upscaled outputs).
static void maeAgainstPattern(id<MTLTexture> tex, NSUInteger inW, NSUInteger inH, float dx, float dy, float t,
                              int margin, double *outMid, double *outPrev, double *outCur) {
    int w = (int)tex.width, h = (int)tex.height;
    uint8_t *got = calloc((size_t)w * h * 4, 1);
    assert(got);
    [tex getBytes:got bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h) mipmapLevel:0];
    double sx = (double)inW / w, sy = (double)inH / h;
    double errMid = 0, errPrev = 0, errCur = 0;
    int n = 0;
    for (int y = 0; y < h; y++) {
        float iy = (float)((y + 0.5) * sy - 0.5);
        if (iy < margin || iy >= (float)inH - margin) continue;
        for (int x = 0; x < w; x++) {
            float ix = (float)((x + 0.5) * sx - 0.5);
            if (ix < margin || ix >= (float)inW - margin) continue;
            float gv = got[((size_t)y * w + (size_t)x) * 4] / 255.0f;
            errMid  += fabs(gv - pattern(ix + dx * t, iy + dy * t));
            errPrev += fabs(gv - pattern(ix, iy));
            errCur  += fabs(gv - pattern(ix + dx, iy + dy));
            n++;
        }
    }
    free(got);
    assert(n > 0);
    *outMid = errMid / n; *outPrev = errPrev / n; *outCur = errCur / n;
}

static void checkMovingMae(id<MTLTexture> tex, float dx, float dy, float t, const char *label) {
    int w = (int)tex.width, h = (int)tex.height;
    uint8_t *got = calloc((size_t)w * h * 4, 1);
    assert(got);
    [tex getBytes:got bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h) mipmapLevel:0];
    double errMid = 0, errPrev = 0, errCur = 0;
    int n = 0;
    for (int y = 60; y < h - 60; y++) {
        for (int x = 60; x < w - 60; x++) {
            float gv = got[((size_t)y * w + (size_t)x) * 4] / 255.0f;
            errMid  += fabs(gv - pattern((float)x + dx * t, (float)y + dy * t));
            errPrev += fabs(gv - pattern((float)x, (float)y));
            errCur  += fabs(gv - pattern((float)x + dx, (float)y + dy));
            n++;
        }
    }
    free(got);
    errMid /= n; errPrev /= n; errCur /= n;
    printf("[%s t=%.2f] mae(t)=%.4f vs prev=%.4f cur=%.4f\n", label, t, errMid, errPrev, errCur);
    assert(errMid < 0.035 && errMid < errPrev * 0.5 && errMid < errCur * 0.5);
}

static void testMode3EndToEnd(MTLPixelFormat layerFmt) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(3);
    const int W = 512, H = 320;
    const float dx = 16.0f, dy = -10.0f;
    VTTestLayer *layer = makeLayer(layerFmt, W, H);

    // Frame 0: kicks off async ANE warmup; during INITING must pass through cleanly.
    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d0.texture, 0, 0, NO, NO);
    int r0 = madeira_fg_hook_present((id)cb0, (id)d0, 0, 120);
    assert(r0 == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && s->fgMode == 3 && !s->vtUnsupported);
    assert(s->vtWidth == W && s->vtHeight == H); // inside the 960x540 cap: exact 1:1
    assert(s->vtOutSlotCount == kVTOutputSlots);

    // Wait for async ANE warmup to transition to READY.
    int st = waitForVTReady(s, 15.0);
    assert(st == FGVTStateReady);
    assert(atomic_load(&s->vtLoadMsX10) > 0);
    printf("Mode 3 (fmt=%lu) ANE warmup READY in %.1f ms\n",
           (unsigned long)layerFmt, (double)atomic_load(&s->vtLoadMsX10) / 10.0);

    // Frame 1 (after READY): establishes havePrev, returns 0.
    VTTestCommandBuffer *cb1 = makeCB();
    VTTestDrawable *d1 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d1.texture, 0, 0, NO, NO);
    assert(madeira_fg_hook_present((id)cb1, (id)d1, 0, 120) == 0);
    commitAndDrainCB(cb1, 2.0);
    assert(s->havePrev == 1);

    // Frame 2: moving pattern -> ANE interpolates t=0.5 onto d2, real frame onto realDrawable!
    VTTestCommandBuffer *cb2 = makeCB();
    VTTestDrawable *d2 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d2.texture, dx, dy, NO, NO);
    uint8_t *expectedReal = calloc((size_t)W * H * 4, 1);
    [d2.texture getBytes:expectedReal bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    // Anchor deterministic 60 FPS input spacing so heavy CPU pattern loops never trigger <22 FPS stall bypass.
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    s->ema = 1.0 / 60.0;
    assert(madeira_fg_hook_present((id)cb2, (id)d2, 0, 120) == 1);
    assert(s->generated == 1);
    commitAndDrainCB(cb2, 3.0);
    drainStateQueues(s, 3.0);
    assert(atomic_load(&s->realPresented) == 1);
    assert(atomic_load(&s->realDropped) == 0);
    for (int i = 0; i < 3; i++) assert(atomic_load(&s->vtSlotUse[i]) == 0);
    for (int i = 0; i < kVTOutputSlots; i++) assert(!atomic_load(&s->vtOutBusy[i]));

    // d2 received the interpolated t=0.5 frame; layer.lastIssued received the real frame.
    checkMovingMae(d2.texture, dx, dy, 0.50f, layerFmt == MTLPixelFormatBGRA8Unorm_sRGB ? "Mode3-sRGB" : "Mode3");
    VTTestDrawable *realD = layer.lastIssued;
    assert(realD && realD != d2);
    uint8_t *gotReal = calloc((size_t)W * H * 4, 1);
    [realD.texture getBytes:gotReal bytesPerRow:(NSUInteger)W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    assert(memcmp(gotReal, expectedReal, (size_t)W * H * 4) == 0);
    free(gotReal);
    free(expectedReal);

    // Flat mid-gray consistency check on sRGB layer: real & generated MUST NOT strobe (+60/255 double-gamma).
    if (layerFmt == MTLPixelFormatBGRA8Unorm_sRGB) {
        s->havePrev = 0; s->lastInput = 0; s->ema = 0;
        VTTestCommandBuffer *g1 = makeCB();
        VTTestDrawable *gd1 = (id)[layer madeiraRealNextDrawable];
        fillPattern(gd1.texture, 0, 0, NO, YES);
        assert(madeira_fg_hook_present((id)g1, (id)gd1, 0, 120) == 0);
        commitAndDrainCB(g1, 2.0);
        VTTestCommandBuffer *g2 = makeCB();
        VTTestDrawable *gd2 = (id)[layer madeiraRealNextDrawable];
        fillPattern(gd2.texture, 0, 0, NO, YES);
        s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
        s->ema = 1.0 / 60.0;
        assert(madeira_fg_hook_present((id)g2, (id)gd2, 0, 120) == 1);
        commitAndDrainCB(g2, 3.0);
        drainStateQueues(s, 3.0);
        uint8_t genPx[4] = {0}, rPx[4] = {0};
        [gd2.texture getBytes:genPx bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
        [layer.lastIssued.texture getBytes:rPx bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
        printf("Mode 3 sRGB mid-gray check: gen=(%u,%u,%u) real=(%u,%u,%u)\n",
               genPx[0], genPx[1], genPx[2], rPx[0], rPx[1], rPx[2]);
        assert(abs((int)genPx[0] - 128) <= 2 && abs((int)genPx[1] - 128) <= 2 && abs((int)genPx[2] - 128) <= 2);
        assert(abs((int)rPx[0] - 128) <= 2 && abs((int)rPx[1] - 128) <= 2 && abs((int)rPx[2] - 128) <= 2);
    }

    // Scene cut test: sudden uniform bright frame (0.95 -> ~242/255) must fall back to real frame!
    VTTestCommandBuffer *cbCut = makeCB();
    VTTestDrawable *dCut = (id)[layer madeiraRealNextDrawable];
    fillPattern(dCut.texture, 0, 0, YES, NO);
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    s->ema = 1.0 / 60.0;
    assert(madeira_fg_hook_present((id)cbCut, (id)dCut, 0, 120) == 1);
    commitAndDrainCB(cbCut, 3.0);
    drainStateQueues(s, 3.0);
    uint8_t cutSample[4] = {0};
    [dCut.texture getBytes:cutSample bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
    printf("Mode 3 scene-cut fallback pixel=(%u,%u,%u) cuts=%llu\n",
           cutSample[0], cutSample[1], cutSample[2], atomic_load(&g_fg_scene_cuts));
    assert(atomic_load(&g_fg_scene_cuts) >= 1);
    assert(abs((int)cutSample[0] - 242) <= 2 && abs((int)cutSample[1] - 242) <= 2 && abs((int)cutSample[2] - 242) <= 2);

    madeira_fg_reset_session();
}

static void testMode3DeferredUpscale(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(3);
    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);
    const int inW = 320, inH = 200, outW = 640, outH = 400;
    const float dx = 12.0f, dy = -8.0f;
    VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, outW, outH);
    id<MTLTexture> src0 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    id<MTLTexture> src1 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    fillPattern(src0, 0, 0, NO, NO);
    fillPattern(src1, dx, dy, NO, NO);

    // Frame 0 warmup
    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb0, src0, nil, inW, inH, outW, outH, 0);
    assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && s->fgMode == 3 && s->deferredUpscale && s->width == inW && s->outWidth == outW);
    assert(waitForVTReady(s, 15.0) == FGVTStateReady);

    // Frame 1 (havePrev)
    VTTestCommandBuffer *cb1 = makeCB();
    VTTestDrawable *d1 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb1, src0, nil, inW, inH, outW, outH, 0);
    assert(madeira_fg_hook_present((id)cb1, (id)d1, 0, 120) == 0);
    commitAndDrainCB(cb1, 2.0);

    // Frame 2 (interpolated + upscaled to 640x400!)
    VTTestCommandBuffer *cb2 = makeCB();
    VTTestDrawable *d2 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb2, src1, nil, inW, inH, outW, outH, 0);
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    s->ema = 1.0 / 60.0;
    assert(madeira_fg_hook_present((id)cb2, (id)d2, 0, 120) == 1);
    commitAndDrainCB(cb2, 3.0);
    drainStateQueues(s, 3.0);
    assert(atomic_load(&s->realPresented) == 1);

    // Sample every 2x2 output block (nearest 2x upscale of 320x200 midpoint)
    uint8_t *got = calloc((size_t)outW * outH * 4, 1);
    [d2.texture getBytes:got bytesPerRow:(NSUInteger)outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
    double errMid = 0, errPrev = 0, errCur = 0; int n = 0;
    for (int y = 40; y < inH - 40; y++) for (int x = 40; x < inW - 40; x++) {
        float gv = got[((size_t)(y * 2) * outW + (size_t)(x * 2)) * 4] / 255.0f;
        errMid  += fabs(gv - pattern((float)x + dx * 0.5f, (float)y + dy * 0.5f));
        errPrev += fabs(gv - pattern((float)x, (float)y));
        errCur  += fabs(gv - pattern((float)x + dx, (float)y + dy));
        n++;
    }
    free(got);
    errMid /= n; errPrev /= n; errCur /= n;
    printf("[Mode3 deferredUpscale nearest 320x200->640x400] mae(0.5)=%.4f vs prev=%.4f cur=%.4f\n", errMid, errPrev, errCur);
    assert(errMid < 0.040 && errMid < errPrev * 0.5 && errMid < errCur * 0.5);
    // Pixel-art backends keep the 2-pass resolve + upscale path for generated frames.
    assert(s->genResolved != nil);
    madeira_fg_reset_session();
    madeira_fsr_reset_session();
    unsetenv("MADEIRA_UPSCALE_BACKEND");
}

// Non-pixel-art deferred upscale: ANE works at 960x540, the generated frame is rendered
// straight into the 1920x1080 drawable (no genResolved, no second upscale pass), while the
// real frame still goes through madeira_fsr_encode_to_output (MetalFX).
static void testMode3DeferredUpscaleOnePass(void) {
    madeira_fg_reset_session();
    madeira_fsr_reset_session();
    madeira_fg_set_live_enabled(3);
    unsetenv("MADEIRA_UPSCALE_BACKEND");
    const int inW = 1280, inH = 720, outW = 1920, outH = 1080;
    const float dx = 12.0f, dy = -8.0f;
    VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, outW, outH);
    id<MTLTexture> src0 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    id<MTLTexture> src1 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    fillPattern(src0, 0, 0, NO, NO);
    fillPattern(src1, dx, dy, NO, NO);

    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb0, src0, nil, inW, inH, outW, outH, 0);
    assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && s->fgMode == 3 && s->deferredUpscale && s->width == inW && s->outWidth == outW);
    assert(!s->vtUnsupported && s->vtWidth == 960 && s->vtHeight == 540);
    assert(CVPixelBufferGetWidth(s->vtInPB[0]) == 960 && CVPixelBufferGetHeight(s->vtOutPB[0]) == 540);
    assert(waitForVTReady(s, 15.0) == FGVTStateReady);

    VTTestCommandBuffer *cb1 = makeCB();
    VTTestDrawable *d1 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb1, src0, nil, inW, inH, outW, outH, 0);
    assert(madeira_fg_hook_present((id)cb1, (id)d1, 0, 120) == 0);
    commitAndDrainCB(cb1, 2.0);

    VTTestCommandBuffer *cb2 = makeCB();
    VTTestDrawable *d2 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb2, src1, nil, inW, inH, outW, outH, 0);
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    s->ema = 1.0 / 60.0;
    assert(madeira_fg_hook_present((id)cb2, (id)d2, 0, 120) == 1);
    commitAndDrainCB(cb2, 3.0);
    drainStateQueues(s, 3.0);
    assert(atomic_load(&s->realPresented) == 1);
    assert(atomic_load(&s->realDropped) == 0);
    assert(s->genResolved == nil); // 1-pass direct to the 1920x1080 drawable
    double errMid, errPrev, errCur;
    maeAgainstPattern(d2.texture, inW, inH, dx, dy, 0.5f, 40, &errMid, &errPrev, &errCur);
    printf("[Mode3 deferredUpscale 1-pass 1280x720 (ANE 960x540) ->1920x1080] mae(0.5)=%.4f vs prev=%.4f cur=%.4f vt_ms=%.2f\n",
           errMid, errPrev, errCur, (double)atomic_load(&s->vtTimeUsEma) / 1000.0);
    assert(errMid < 0.045 && errMid < errPrev * 0.6 && errMid < errCur * 0.6);
    // Real frame (MetalFX path) must match the current frame, not the midpoint.
    VTTestDrawable *realD = layer.lastIssued;
    assert(realD && realD != d2);
    maeAgainstPattern(realD.texture, inW, inH, dx, dy, 0.5f, 40, &errMid, &errPrev, &errCur);
    printf("[Mode3 deferredUpscale 1-pass] real frame mae(cur)=%.4f vs prev=%.4f\n", errCur, errPrev);
    assert(errCur < 0.030 && errCur < errPrev * 0.5);
    madeira_fg_reset_session();
    madeira_fsr_reset_session();
}

static void testMode3ErrorSafetyNoDeadlock(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(3);
    const int W = 256, H = 256;
    VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, W, H);

    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d0.texture, 0, 0, NO, NO);
    assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && waitForVTReady(s, 15.0) == FGVTStateReady);

    // Frame 1 establishes havePrev
    VTTestCommandBuffer *cb1 = makeCB();
    VTTestDrawable *d1 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d1.texture, 0, 0, NO, NO);
    assert(madeira_fg_hook_present((id)cb1, (id)d1, 0, 120) == 0);
    commitAndDrainCB(cb1, 2.0);

    // Frame 2 fails on GPU without signaling vtIngestEvent -> CPU completion fallback must unblock vtQueue!
    VTFailedCommandBuffer *failCb = [VTFailedCommandBuffer new];
    failCb.metal = [testQueue commandBuffer];
    VTTestDrawable *d2 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d2.texture, 8, -4, NO, NO);
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    s->ema = 1.0 / 60.0;
    assert(madeira_fg_hook_present((id)failCb, (id)d2, 0, 120) == 1);
    commitAndDrainCB(failCb, 2.0);
    drainStateQueues(s, 3.0);
    assert(s->vtIngestEvent.signaledValue >= s->vtIngestSeq);
    for (int i = 0; i < 3; i++) assert(atomic_load(&s->vtSlotUse[i]) == 0);
    for (int i = 0; i < kVTOutputSlots; i++) assert(!atomic_load(&s->vtOutBusy[i]));
    printf("Mode 3 MTLSharedEvent error-safety unblock (zero deadlock, clean slot release) PASS\n");
    madeira_fg_reset_session();
}

static void testMode4EndToEnd(MTLPixelFormat layerFmt) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(4);
    const int W = 512, H = 320;
    const float dx = 16.0f, dy = -10.0f;
    VTTestLayer *layer = makeLayer(layerFmt, W, H);

    // Frame 0 (real drawable): sets up Mode 4 state, starts async ANE warmup, arms g_adaptive_active_layer
    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    fillPattern(d0.texture, 0, 0, NO, NO);
    assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && s->fgMode == 4 && !s->vtUnsupported);
    // Verify Mode 4 skips ALL GPU optical flow allocations!
    assert(s->flow16 == nil && s->fwd8 == nil && s->raw4 == nil);
    assert(s->adaptClean4[0] == nil && s->adaptBwd8[0] == nil && s->adaptHud[0] == nil);
    assert(g_adaptive_active_layer == layer);
    drainStateQueues(s, 2.0);

    // Frame 1 via offscreen drawable: verify zero-copy on BGRA8Unorm and clean direct pass-through during INITING
    VTTestCommandBuffer *cb1 = makeCB();
    MadeiraFGOffscreenDrawable *off1 = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off1 != nil);
    if (layerFmt == MTLPixelFormatBGRA8Unorm) {
        assert(off1->_adaptSlot >= 0);
    }
    // Fill via staging blit since adaptColor is MTLStorageModePrivate
    id<MTLTexture> stage1 = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    fillPattern(stage1, 0, 0, NO, layerFmt == MTLPixelFormatBGRA8Unorm_sRGB);
    {
        id<MTLBlitCommandEncoder> bl = [cb1.metal blitCommandEncoder];
        [bl copyFromTexture:stage1 toTexture:off1.texture];
        [bl endEncoding];
    }
    assert(madeira_fg_hook_present((id)cb1, (id)off1, 0, 120) == 1);
    commitAndDrainCB(cb1, 2.0);
    drainStateQueues(s, 2.0);

    // Exercise direct tick while INITING (or even if READY, using t>=0.98 direct path)
    int slotA = s->adaptLastWritten;
    assert(slotA >= 0 && s->slotReady[slotA] && s->slotHasNV12[slotA]);
    double initBase = CACurrentMediaTime() + 50.0;
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) {
        if (i != slotA) s->slotReady[i] = 0;
    }
    s->adaptEmaDt = 0.020;
    s->adaptLag = 0.025;
    s->adaptDispTime = 0.0;
    s->slotTs[slotA] = initBase;
    s->slotPrev[slotA] = -1;
    pthread_mutex_unlock(&s->adaptMu);
    renderAdaptiveTick(s, initBase + 0.030);
    drainStateQueues(s, 2.0);
    assert(layer.lastIssued != nil);
    if (layerFmt == MTLPixelFormatBGRA8Unorm_sRGB) {
        uint8_t p[4] = {0};
        [layer.lastIssued.texture getBytes:p bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
        printf("Mode 4 sRGB direct tick mid-gray=(%u,%u,%u)\n", p[0], p[1], p[2]);
        assert(abs((int)p[0] - 128) <= 2 && abs((int)p[1] - 128) <= 2 && abs((int)p[2] - 128) <= 2);
    }

    // Wait for ANE warmup READY
    assert(waitForVTReady(s, 15.0) == FGVTStateReady);
    printf("Mode 4 (fmt=%lu) ANE warmup READY in %.1f ms\n",
           (unsigned long)layerFmt, (double)atomic_load(&s->vtLoadMsX10) / 10.0);

    // Feed 2 moving frames (Frame A at (0,0), Frame B at (dx,dy))
    id<MTLTexture> stageA = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    id<MTLTexture> stageB = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    fillPattern(stageA, 0, 0, NO, NO);
    fillPattern(stageB, dx, dy, NO, NO);

    VTTestCommandBuffer *cbA = makeCB();
    MadeiraFGOffscreenDrawable *offA = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(offA);
    { id<MTLBlitCommandEncoder> bl = [cbA.metal blitCommandEncoder]; [bl copyFromTexture:stageA toTexture:offA.texture]; [bl endEncoding]; }
    assert(madeira_fg_hook_present((id)cbA, (id)offA, 0, 120) == 1);
    commitAndDrainCB(cbA, 2.0);
    drainStateQueues(s, 2.0);
    assert(waitAsyncIdle(s, 5.0));
    int s0 = s->adaptLastWritten;

    usleep(16000);
    VTTestCommandBuffer *cbB = makeCB();
    MadeiraFGOffscreenDrawable *offB = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(offB);
    { id<MTLBlitCommandEncoder> bl = [cbB.metal blitCommandEncoder]; [bl copyFromTexture:stageB toTexture:offB.texture]; [bl endEncoding]; }
    assert(madeira_fg_hook_present((id)cbB, (id)offB, 0, 120) == 1);
    commitAndDrainCB(cbB, 2.0);
    drainStateQueues(s, 2.0);
    int s1 = s->adaptLastWritten;
    assert(s0 >= 0 && s1 >= 0 && s0 != s1);
    assert(s->slotReady[s0] && s->slotReady[s1] && s->slotPrev[s1] == s0);
    assert(s->slotHasNV12[s0] && s->slotHasNV12[s1]);
    assert(s->vtWidth == W && s->vtHeight == H && s->vtOutSlotCount == kAdaptiveSlots);

    // readyCb of frame B must have launched the async ANE t=0.5 midpoint into vtOutPB[s1],
    // without any DisplayLink tick or Metal command buffer involvement.
    assert(waitForMidReady(s, s1, 5.0));
    assert(s->slotMidSeq[s1] == s->slotSeq[s1]);
    assert(atomic_load(&s->vtTimeUsEma) > 0);
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
    pthread_mutex_unlock(&s->adaptMu);
    printf("Mode 4 (fmt=%lu) async ANE midpoint ready: vt_ms=%.2f vt_res=%lux%lu\n",
           (unsigned long)layerFmt, (double)atomic_load(&s->vtTimeUsEma) / 1000.0,
           (unsigned long)s->vtWidth, (unsigned long)s->vtHeight);

    // Pin exact deterministic timestamps (strictly newer than real CACurrentMediaTime) so
    // renderAdaptiveTick samples exact phases on (s0 -> s1).
    double baseT = CACurrentMediaTime() + 100.0;
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) {
        if (i != s0 && i != s1) s->slotReady[i] = 0;
    }
    s->adaptEmaDt = 0.020;
    s->adaptLag = 0.025;
    s->adaptDispTime = 0.0;
    s->slotTs[s0] = baseT;
    s->slotTs[s1] = baseT + 0.020;
    s->slotPrev[s1] = s0;
    s->adaptLastPresentedRealSeq = 0;
    s->adaptLastPresentedMidSeq = 0;
    s->adaptLastPresentedTs = 0;
    s->adaptSynthCountForSeq = 0;
    s->adaptivePaceMode = MADEIRA_FG_PACE_OFF;
    pthread_mutex_unlock(&s->adaptMu);
    const char *lbl = layerFmt == MTLPixelFormatBGRA8Unorm_sRGB ? "Mode4-sRGB" : "Mode4";
    double eMid, ePrev, eCur;

    // t=0.15: nearest real frame is prev.
    renderAdaptiveTick(s, baseT + 0.15 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    maeAgainstPattern(layer.lastIssued.texture, W, H, dx, dy, 0.15f, 60, &eMid, &ePrev, &eCur);
    printf("[%s t=0.15] real prev: mae(prev)=%.4f cur=%.4f\n", lbl, ePrev, eCur);
    assert(ePrev < 0.005 && ePrev < eCur * 0.1);
    assert(atomic_load(&s->vtMidShown) == 0);

    // t=0.50: pre-synthesized ANE midpoint.
    renderAdaptiveTick(s, baseT + 0.50 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    checkMovingMae(layer.lastIssued.texture, dx, dy, 0.50f, lbl);
    assert(atomic_load(&s->vtMidShown) == 1);
    assert(s->adaptLastPresentedMidSeq == s->slotSeq[s1] && s->adaptLastPresentedRealSeq == 0);

    // t=0.60: same pair midpoint already shown -> skipped, no drawable / GPU work at all.
    NSUInteger cursorBefore = layer.cursor;
    uint64_t skipBefore = atomic_load(&s->dispSkipped);
    uint64_t shownBefore = atomic_load(&s->realPresented);
    renderAdaptiveTick(s, baseT + 0.60 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    assert(layer.cursor == cursorBefore);
    assert(atomic_load(&s->dispSkipped) == skipBefore + 1);
    assert(atomic_load(&s->realPresented) == shownBefore);
    assert(atomic_load(&s->vtMidShown) == 1);

    // t=0.85: nearest real frame is cur.
    renderAdaptiveTick(s, baseT + 0.85 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    maeAgainstPattern(layer.lastIssued.texture, W, H, dx, dy, 0.85f, 60, &eMid, &ePrev, &eCur);
    printf("[%s t=0.85] real cur: mae(cur)=%.4f prev=%.4f\n", lbl, eCur, ePrev);
    assert(eCur < 0.005 && eCur < ePrev * 0.1);
    assert(s->adaptLastPresentedRealSeq == s->slotSeq[s1] && s->adaptLastPresentedMidSeq == 0);
    // t=0.95: cur already shown -> skipped (MetalFX / blit never re-run on a held frame).
    skipBefore = atomic_load(&s->dispSkipped);
    renderAdaptiveTick(s, baseT + 0.95 * 0.020 + 0.025);
    assert(atomic_load(&s->dispSkipped) == skipBefore + 1);

    // ANE busy: the next pair's midpoint can't launch (counted in vtAsyncBusy, never queued),
    // and the DisplayLink tick degrades instantly to the nearest real frame.
    atomic_store(&s->vtAsyncInFlight, true);
    uint64_t busyBefore = atomic_load(&s->vtAsyncBusy);
    id<MTLTexture> stageC = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    fillPattern(stageC, 2.0f * dx, 2.0f * dy, NO, NO);
    usleep(16000);
    // CPU-heavy MAE checks above exceed the 0.15 s history-reset gap; anchor 60 FPS spacing.
    s->lastInput = CACurrentMediaTime() - (1.0 / 60.0);
    VTTestCommandBuffer *cbC = makeCB();
    MadeiraFGOffscreenDrawable *offC = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(offC);
    { id<MTLBlitCommandEncoder> bl = [cbC.metal blitCommandEncoder]; [bl copyFromTexture:stageC toTexture:offC.texture]; [bl endEncoding]; }
    assert(madeira_fg_hook_present((id)cbC, (id)offC, 0, 120) == 1);
    commitAndDrainCB(cbC, 2.0);
    drainStateQueues(s, 2.0);
    int sC = s->adaptLastWritten;
    assert(sC >= 0 && sC != s1 && s->slotReady[sC] && s->slotPrev[sC] == s1);
    assert(atomic_load(&s->vtAsyncBusy) == busyBefore + 1);
    assert(!s->slotMidReady[sC]);
    double cBase0 = baseT + 50.0;
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) {
        if (i != s1 && i != sC) s->slotReady[i] = 0;
    }
    s->adaptEmaDt = 0.020; s->adaptLag = 0.025; s->adaptDispTime = 0.0;
    s->slotTs[s1] = cBase0; s->slotTs[sC] = cBase0 + 0.020;
    s->adaptLastPresentedRealSeq = 0; s->adaptLastPresentedMidSeq = 0;
    pthread_mutex_unlock(&s->adaptMu);
    uint64_t midBefore = atomic_load(&s->vtMidShown);
    double tick0 = CACurrentMediaTime();
    renderAdaptiveTick(s, cBase0 + 0.40 * 0.020 + 0.025); // t=0.40, midpoint missing -> prev (s1)
    double tickMs = (CACurrentMediaTime() - tick0) * 1000.0;
    drainStateQueues(s, 3.0);
    maeAgainstPattern(layer.lastIssued.texture, W, H, dx, dy, 0.0f, 60, &eMid, &ePrev, &eCur);
    printf("[%s busy t=0.40] tick=%.2f ms real s1: mae(B)=%.4f\n", lbl, tickMs, eCur);
    assert(eCur < 0.005);
    assert(atomic_load(&s->vtMidShown) == midBefore);
    assert(tickMs < 50.0);
    renderAdaptiveTick(s, cBase0 + 0.55 * 0.020 + 0.025); // t=0.55 -> cur (sC), still no midpoint
    drainStateQueues(s, 3.0);
    maeAgainstPattern(layer.lastIssued.texture, W, H, 2.0f * dx, 2.0f * dy, 0.0f, 60, &eMid, &ePrev, &eCur);
    assert(eCur < 0.005);
    atomic_store(&s->vtAsyncInFlight, false);
    printf("Mode 4 (fmt=%lu) async midpoint + dedupe + busy degrade PASS (mid=%llu busy=%llu dskip=%llu)\n",
           (unsigned long)layerFmt, (unsigned long long)atomic_load(&s->vtMidShown),
           (unsigned long long)atomic_load(&s->vtAsyncBusy), (unsigned long long)atomic_load(&s->dispSkipped));

    // sRGB mid-gray check on ANE interpolated tick
    if (layerFmt == MTLPixelFormatBGRA8Unorm_sRGB) {
        id<MTLTexture> stageG = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
        fillPattern(stageG, 0, 0, NO, YES);
        int gSlots[2] = {-1, -1};
        for (int k = 0; k < 2; k++) {
            usleep(16000);
            VTTestCommandBuffer *cbG = makeCB();
            MadeiraFGOffscreenDrawable *offG = (id)madeira_fg_acquire_offscreen_drawable(layer);
            assert(offG);
            { id<MTLBlitCommandEncoder> bl = [cbG.metal blitCommandEncoder]; [bl copyFromTexture:stageG toTexture:offG.texture]; [bl endEncoding]; }
            assert(madeira_fg_hook_present((id)cbG, (id)offG, 0, 120) == 1);
            commitAndDrainCB(cbG, 2.0);
            drainStateQueues(s, 2.0);
            assert(waitAsyncIdle(s, 5.0));
            gSlots[k] = s->adaptLastWritten;
        }
        assert(s->slotPrev[gSlots[1]] == gSlots[0]);
        assert(waitForMidReady(s, gSlots[1], 5.0));
        double gBase = baseT + 100.0;
        pthread_mutex_lock(&s->adaptMu);
        for (int i = 0; i < kAdaptiveSlots; i++) {
            if (i != gSlots[0] && i != gSlots[1]) s->slotReady[i] = 0;
        }
        s->adaptEmaDt = 0.020; s->adaptLag = 0.025; s->adaptDispTime = 0.0;
        s->slotTs[gSlots[0]] = gBase; s->slotTs[gSlots[1]] = gBase + 0.020;
        s->slotPrev[gSlots[1]] = gSlots[0];
        s->adaptLastPresentedRealSeq = 0; s->adaptLastPresentedMidSeq = 0;
        pthread_mutex_unlock(&s->adaptMu);
        uint64_t m0 = atomic_load(&s->vtMidShown);
        renderAdaptiveTick(s, gBase + 0.010 + 0.025); // t = 0.50
        drainStateQueues(s, 3.0);
        assert(atomic_load(&s->vtMidShown) == m0 + 1);
        uint8_t p[4] = {0};
        [layer.lastIssued.texture getBytes:p bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
        printf("Mode 4 sRGB ANE t=0.50 mid-gray=(%u,%u,%u)\n", p[0], p[1], p[2]);
        assert(abs((int)p[0] - 128) <= 2 && abs((int)p[1] - 128) <= 2 && abs((int)p[2] - 128) <= 2);
    }

    // Mode 4 scene cut fallback: sudden uniform bright frame (0.95 -> ~242/255)
    usleep(16000);
    id<MTLTexture> stageCut = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
    fillPattern(stageCut, 0, 0, YES, NO);
    VTTestCommandBuffer *cbCut = makeCB();
    MadeiraFGOffscreenDrawable *offCut = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(offCut);
    { id<MTLBlitCommandEncoder> bl = [cbCut.metal blitCommandEncoder]; [bl copyFromTexture:stageCut toTexture:offCut.texture]; [bl endEncoding]; }
    assert(madeira_fg_hook_present((id)cbCut, (id)offCut, 0, 120) == 1);
    commitAndDrainCB(cbCut, 2.0);
    drainStateQueues(s, 2.0);
    int sCut = s->adaptLastWritten;
    assert(((FGSceneStats *)s->adaptSceneBuf[sCut].contents)->sceneCut > 0.5f);
    double cBase = baseT + 200.0;
    pthread_mutex_lock(&s->adaptMu);
    int sPrev = s->slotPrev[sCut];
    for (int i = 0; i < kAdaptiveSlots; i++) {
        if (i != sPrev && i != sCut) s->slotReady[i] = 0;
    }
    if (sPrev >= 0) s->slotTs[sPrev] = cBase;
    s->slotTs[sCut] = cBase + 0.020;
    s->adaptEmaDt = 0.020; s->adaptLag = 0.025; s->adaptDispTime = 0.0;
    s->adaptLastPresentedRealSeq = 0; s->adaptLastPresentedMidSeq = 0;
    pthread_mutex_unlock(&s->adaptMu);
    assert(waitAsyncIdle(s, 5.0));
    assert(!s->slotMidReady[sCut]); // scene cuts never launch an ANE midpoint
    renderAdaptiveTick(s, cBase + 0.010 + 0.025); // t = 0.50, must fall back to real cut frame!
    drainStateQueues(s, 3.0);
    uint8_t cutPx[4] = {0};
    [layer.lastIssued.texture getBytes:cutPx bytesPerRow:4 fromRegion:MTLRegionMake2D(W / 2, H / 2, 1, 1) mipmapLevel:0];
    printf("Mode 4 scene-cut fallback pixel=(%u,%u,%u)\n", cutPx[0], cutPx[1], cutPx[2]);
    assert(abs((int)cutPx[0] - 242) <= 2 && abs((int)cutPx[1] - 242) <= 2 && abs((int)cutPx[2] - 242) <= 2);

    madeira_fg_reset_session();
}

// Mode 4 + deferred upscale (1280x720 -> 1920x1080, MetalFX backend): ANE works at 960x540;
// the midpoint is rendered 1-pass straight into the 1920x1080 drawable (no adaptSynthOut),
// real frames still use madeira_fsr_encode_to_output.
static void testMode4DeferredUpscaleOnePass(void) {
    madeira_fg_reset_session();
    madeira_fsr_reset_session();
    madeira_fg_set_live_enabled(4);
    unsetenv("MADEIRA_UPSCALE_BACKEND");
    const int inW = 1280, inH = 720, outW = 1920, outH = 1080;
    const float dx = 12.0f, dy = -8.0f;
    VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, outW, outH);
    id<MTLTexture> src0 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    id<MTLTexture> src1 = sharedTex(MTLPixelFormatBGRA8Unorm, inW, inH);
    fillPattern(src0, 0, 0, NO, NO);
    fillPattern(src1, dx, dy, NO, NO);

    VTTestCommandBuffer *cb0 = makeCB();
    VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
    madeira_fsr_defer_for_cb((id)cb0, src0, nil, inW, inH, outW, outH, 0);
    assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
    commitAndDrainCB(cb0, 2.0);
    MadeiraFGState *s = g_fg;
    assert(s && s->fgMode == 4 && s->deferredUpscale && s->width == inW && s->outWidth == outW);
    assert(!s->vtUnsupported && s->vtWidth == 960 && s->vtHeight == 540 && s->vtOutSlotCount == kAdaptiveSlots);
    for (int i = 0; i < kAdaptiveSlots; i++)
        assert(s->vtOutPB[i] && CVPixelBufferGetWidth(s->vtOutPB[i]) == 960 && CVPixelBufferGetHeight(s->vtInPB[i]) == 540);
    drainStateQueues(s, 2.0);
    assert(waitForVTReady(s, 15.0) == FGVTStateReady);

    // Frames A, B (both real drawables with deferred upscale).
    id<MTLTexture> srcs[2] = {src0, src1};
    for (int f = 0; f < 2; f++) {
        if (f) usleep(16000);
        VTTestCommandBuffer *cb = makeCB();
        VTTestDrawable *d = (id)[layer madeiraRealNextDrawable];
        madeira_fsr_defer_for_cb((id)cb, srcs[f], nil, inW, inH, outW, outH, 0);
        madeira_fg_hook_present((id)cb, (id)d, 0, 120);
        commitAndDrainCB(cb, 3.0);
        drainStateQueues(s, 3.0);
        assert(waitAsyncIdle(s, 5.0));
    }
    int s1 = s->adaptLastWritten;
    int s0 = s->slotPrev[s1];
    assert(s0 >= 0 && s1 >= 0 && s0 != s1);
    assert(waitForMidReady(s, s1, 5.0));
    double baseT = CACurrentMediaTime() + 100.0;
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) if (i != s0 && i != s1) s->slotReady[i] = 0;
    s->adaptEmaDt = 0.020; s->adaptLag = 0.025; s->adaptDispTime = 0.0;
    s->slotTs[s0] = baseT; s->slotTs[s1] = baseT + 0.020;
    s->adaptLastPresentedRealSeq = 0; s->adaptLastPresentedMidSeq = 0; s->adaptLastPresentedTs = 0;
    s->adaptivePaceMode = MADEIRA_FG_PACE_OFF;
    pthread_mutex_unlock(&s->adaptMu);

    renderAdaptiveTick(s, baseT + 0.50 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    assert(atomic_load(&s->vtMidShown) == 1);
    __block BOOL synthOutNil = NO;
    dispatch_sync(s->presentQueue, ^{ synthOutNil = (s->adaptSynthOut == nil); });
    assert(synthOutNil); // 1-pass: no 1280x720 intermediate + no second MetalFX pass
    double eMid, ePrev, eCur;
    maeAgainstPattern(layer.lastIssued.texture, inW, inH, dx, dy, 0.5f, 40, &eMid, &ePrev, &eCur);
    printf("[Mode4 deferredUpscale 1-pass 1280x720 (ANE 960x540) ->1920x1080] mae(0.5)=%.4f vs prev=%.4f cur=%.4f vt_ms=%.2f dgpu=%.2f ms\n",
           eMid, ePrev, eCur, (double)atomic_load(&s->vtTimeUsEma) / 1000.0,
           (double)atomic_load(&s->dispGpuUsEma) / 1000.0);
    assert(eMid < 0.045 && eMid < ePrev * 0.6 && eMid < eCur * 0.6);

    // Real frame (t=0.85 -> cur) keeps the full MetalFX upscaler.
    renderAdaptiveTick(s, baseT + 0.85 * 0.020 + 0.025);
    drainStateQueues(s, 3.0);
    __block BOOL haveScaler = NO;
    dispatch_sync(s->presentQueue, ^{ haveScaler = (s->displayScaler != nil); });
    assert(haveScaler);
    maeAgainstPattern(layer.lastIssued.texture, inW, inH, dx, dy, 0.5f, 40, &eMid, &ePrev, &eCur);
    printf("[Mode4 deferredUpscale] real cur via MetalFX: mae(cur)=%.4f prev=%.4f\n", eCur, ePrev);
    assert(eCur < 0.030 && eCur < ePrev * 0.5);
    madeira_fg_reset_session();
    madeira_fsr_reset_session();
}

static void testWorkingSizeFallbacks(void) {
    NSInteger maxDim = 1920, maxPix = 2073600;
    vtDimensionsSupported(512, 320, &maxDim, &maxPix);
    NSUInteger overW = (NSUInteger)((maxDim + 2) & ~1);
    // Still unsupported: too small, or an extreme aspect whose capped short side drops below 64.
    struct { NSUInteger w, h; const char *desc; } badSizes[] = {
        {32, 32, "too-small"},
        {4000, 120, "extreme-aspect"},
    };
    // Formerly rejected, now handled by the ANE working-size cap.
    struct { NSUInteger w, h; const char *desc; } nowOk[] = {
        {321, 200, "odd-width"},
        {320, 201, "odd-height"},
        {overW, 256, "oversized-dim"},
    };
    for (int mode = 3; mode <= 4; mode++) {
        for (size_t i = 0; i < sizeof(badSizes) / sizeof(badSizes[0]); i++) {
            madeira_fg_reset_session();
            madeira_fg_set_live_enabled(mode);
            VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, badSizes[i].w, badSizes[i].h);
            VTTestCommandBuffer *cb = makeCB();
            VTTestDrawable *d = (id)[layer madeiraRealNextDrawable];
            int res = madeira_fg_hook_present((id)cb, (id)d, 0, 120);
            assert(res == 0);
            commitAndDrainCB(cb, 2.0);
            assert(g_fg != nil && g_fg->fgMode == mode && g_fg->vtUnsupported == YES);
            assert(atomic_load(&g_fg->vtState) == FGVTStateFailed);
            if (mode == 4) {
                assert(madeira_fg_acquire_offscreen_drawable(layer) == nil);
            }
            // Second frame stays safe pass-through without crashing or re-allocating.
            MadeiraFGState *same = g_fg;
            VTTestCommandBuffer *cb2 = makeCB();
            assert(madeira_fg_hook_present((id)cb2, (id)d, 0, 120) == 0);
            commitAndDrainCB(cb2, 2.0);
            assert(g_fg == same);
        }
        for (size_t i = 0; i < sizeof(nowOk) / sizeof(nowOk[0]); i++) {
            madeira_fg_reset_session();
            madeira_fg_set_live_enabled(mode);
            VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, nowOk[i].w, nowOk[i].h);
            VTTestCommandBuffer *cb = makeCB();
            VTTestDrawable *d = (id)[layer madeiraRealNextDrawable];
            assert(madeira_fg_hook_present((id)cb, (id)d, 0, 120) == 0);
            commitAndDrainCB(cb, 2.0);
            MadeiraFGState *s = g_fg;
            assert(s && s->fgMode == mode && !s->vtUnsupported);
            NSUInteger ew = 0, eh = 0;
            assert(vtComputeWorkingSize(nowOk[i].w, nowOk[i].h, &ew, &eh, NULL, NULL));
            assert(s->vtWidth == ew && s->vtHeight == eh);
            assert(CVPixelBufferGetWidth(s->vtInPB[0]) == ew && CVPixelBufferGetHeight(s->vtInPB[0]) == eh);
            printf("Mode %d %s %lux%lu -> ANE %lux%lu\n", mode, nowOk[i].desc,
                   (unsigned long)nowOk[i].w, (unsigned long)nowOk[i].h, (unsigned long)ew, (unsigned long)eh);
            if (s->flowQueue) drainMTLQueue(s->flowQueue, 2.0, "flowQueue");
        }
    }
    madeira_fg_reset_session();
    dispatch_sync(vtInitQueue(), ^{});
    printf("working-size fallbacks (too-small/extreme-aspect rejected; odd/oversized capped; maxDim=%ld maxPix=%ld) for Modes 3 & 4 PASS\n",
           (long)maxDim, (long)maxPix);
}

static void testReleaseMemoryAndDeallocLifecycle(void) {
    // 1. Release during INITING: epoch guard must cleanly endSession on vtInitQueue & dealloc state.
    __weak MadeiraFGState *weakInit = nil;
    @autoreleasepool {
        madeira_fg_reset_session();
        madeira_fg_set_live_enabled(3);
        VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, 256, 256);
        VTTestCommandBuffer *cb = makeCB();
        VTTestDrawable *d = (id)[layer madeiraRealNextDrawable];
        assert(madeira_fg_hook_present((id)cb, (id)d, 0, 120) == 0);
        weakInit = g_fg;
        assert(weakInit != nil);
        madeira_fg_release_memory();
        assert(g_fg == nil);
        commitAndDrainCB(cb, 2.0);
    }
    dispatch_sync(vtInitQueue(), ^{});
    assert(weakInit == nil);
    printf("madeira_fg_release_memory() during INITING -> epoch guard endSession + dealloc PASS\n");

    // 2. Release while READY with the async ANE midpoint request queued (deterministic: the
    //    vtAsyncQueue is blocked so vtBeginUse is held), then while it may be inside
    //    processWithParameters. Both must drain vtInFlightCount, endSession and dealloc.
    for (int variant = 0; variant < 2; variant++) {
        __weak MadeiraFGState *weakReady = nil;
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        @autoreleasepool {
            madeira_fg_reset_session();
            madeira_fg_set_live_enabled(4);
            VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, 256, 256);
            id<MTLTexture> st = sharedTex(MTLPixelFormatBGRA8Unorm, 256, 256);
            fillPattern(st, 0, 0, NO, NO);

            VTTestCommandBuffer *cb0 = makeCB();
            VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
            fillPattern(d0.texture, 0, 0, NO, NO);
            assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
            commitAndDrainCB(cb0, 2.0);
            MadeiraFGState *s = g_fg;
            weakReady = s;
            assert(waitForVTReady(s, 15.0) == FGVTStateReady);

            for (int f = 0; f < 2; f++) {
                usleep(16000);
                if (f == 1 && variant == 0) {
                    dispatch_async(vtAsyncQueue(), ^{
                        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
                    });
                }
                fillPattern(st, 8.0f * f, -4.0f * f, NO, NO);
                VTTestCommandBuffer *cb = makeCB();
                MadeiraFGOffscreenDrawable *off = (id)madeira_fg_acquire_offscreen_drawable(layer);
                assert(off);
                { id<MTLBlitCommandEncoder> bl = [cb.metal blitCommandEncoder]; [bl copyFromTexture:st toTexture:off.texture]; [bl endEncoding]; }
                assert(madeira_fg_hook_present((id)cb, (id)off, 0, 120) == 1);
                commitAndDrainCB(cb, 2.0);
                if (s->flowQueue) drainMTLQueue(s->flowQueue, 2.0, "flowQueue");
                if (f == 0) assert(waitAsyncIdle(s, 5.0));
            }
            int s1 = s->adaptLastWritten;
            if (variant == 0) {
                // The readyCb launched the request: slots pinned, ANE session in use.
                assert(atomic_load(&s->vtAsyncInFlight));
                pthread_mutex_lock(&s->vtMu);
                assert(s->vtInFlightCount == 1);
                pthread_mutex_unlock(&s->vtMu);
                assert(s->slotReaders[s1] >= 1);
            }
            madeira_fg_release_memory();
            assert(g_fg == nil);
            pthread_mutex_lock(&s->vtMu);
            BOOL endedEarly = s->vtSessionEnded;
            pthread_mutex_unlock(&s->vtMu);
            if (variant == 0) assert(!endedEarly); // must wait for the in-flight request
            dispatch_semaphore_signal(gate);
            assert(waitAsyncIdle(s, 5.0));
            drainStateQueues(s, 3.0);
            pthread_mutex_lock(&s->vtMu);
            assert(s->vtInFlightCount == 0 && s->vtSessionEnded && s->vtProc == nil);
            pthread_mutex_unlock(&s->vtMu);
            pthread_mutex_lock(&s->adaptMu);
            for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
            if (variant == 0) assert(!s->slotMidReady[s1]); // stale epoch never publishes
            pthread_mutex_unlock(&s->adaptMu);
            s = nil;
        }
        dispatch_sync(vtInitQueue(), ^{});
        dispatch_sync(vtAsyncQueue(), ^{});
        for (int k = 0; k < 200 && weakReady != nil; k++) usleep(5000);
        assert(weakReady == nil);
        printf("madeira_fg_release_memory() during READY + async ANE %s -> clean endSession + dealloc PASS\n",
               variant == 0 ? "queued (vtBeginUse held)" : "in flight");
    }
    // Repeated idle calls must remain safe
    madeira_fg_release_memory();
    madeira_fg_reset_session();
    madeira_fg_release_memory();
}

static void testMode5SmartAutoEndToEnd(void) {
    // End-to-end Mode 5 (Smart Auto 120Hz) hot-switching across all 4 engines
    // (MetalFX 2x -> GPU Optical Flow -> ANE AI -> Bypass) inside a SINGLE MadeiraFGState
    // with zero teardown, real MetalFX + optical flow + ANE execution, and clean dealloc.
    __weak MadeiraFGState *weakState = nil;
    @autoreleasepool {
        madeira_fg_reset_session();
        madeira_fg_set_live_enabled(5);
        const NSUInteger W = 512, H = 320;
        VTTestLayer *layer = makeLayer(MTLPixelFormatBGRA8Unorm, W, H);
        id<MTLTexture> st = sharedTex(MTLPixelFormatBGRA8Unorm, W, H);
        fillPattern(st, 0, 0, NO, NO);

        // Frame 1 initializes Mode 5 unified state + warms ANE asynchronously.
        VTTestCommandBuffer *cb0 = makeCB();
        VTTestDrawable *d0 = (id)[layer madeiraRealNextDrawable];
        fillPattern(d0.texture, 0, 0, NO, NO);
        assert(madeira_fg_hook_present((id)cb0, (id)d0, 0, 120) == 0);
        commitAndDrainCB(cb0, 2.0);
        MadeiraFGState *s = g_fg;
        weakState = s;
        assert(s && s->fgMode == 5);
        assert(waitForVTReady(s, 15.0) == FGVTStateReady);
        BOOL hasMfx = NO;
        if (@available(macOS 26.0, *)) hasMfx = (s->interpolator != nil && s->adaptMfxOut[0] != nil);
        assert(hasMfx);

        // Helper to push 3 frames with simulated raw FPS & GPU load and render DisplayLink midpoint tick.
        void (^drivePhase)(double targetFps, double targetGpuPct, int expectedSub, int frameBase) =
            ^(double targetFps, double targetGpuPct, int expectedSub, int frameBase) {
            double dt = 1.0 / targetFps;
            // Drive state machine past 1.0s dwell without wall-clock sleeping 1s per phase.
            s->ema = dt;
            s->autoGpuPctEma = targetGpuPct;
            s->autoGpuPollTs = CACurrentMediaTime() + 60.0; // freeze synthetic GPU % for deterministic test
            double tNow = CACurrentMediaTime();
            madeira_fg_auto_step(&s->autoState, targetFps, targetGpuPct, tNow - 1.5, 1, 1, 1.0);
            for (int f = 0; f < 3; f++) {
                usleep(8000);
                fillPattern(st, 6.0f * (frameBase + f), -3.0f * (frameBase + f), NO, NO);
                VTTestCommandBuffer *cb = makeCB();
                MadeiraFGOffscreenDrawable *off = (id)madeira_fg_acquire_offscreen_drawable(layer);
                assert(off);
                { id<MTLBlitCommandEncoder> bl = [cb.metal blitCommandEncoder]; [bl copyFromTexture:st toTexture:off.texture]; [bl endEncoding]; }
                s->ema = dt;
                s->lastInput = CACurrentMediaTime() - dt;
                s->autoGpuPctEma = targetGpuPct;
                assert(madeira_fg_hook_present((id)cb, (id)off, 0, 120) == 1);
                commitAndDrainCB(cb, 2.0);
                if (s->flowQueue) drainMTLQueue(s->flowQueue, 2.0, "flowQueue");
                assert(waitAsyncIdle(s, 5.0));
                assert(s == g_fg); // ZERO state teardown across switches!
                assert(madeira_fg_auto_active_submode() == expectedSub);
            }
            // Trigger DisplayLink render at the exact t=0.5 midpoint of the latest ready pair.
            pthread_mutex_lock(&s->adaptMu);
            int cur = s->adaptLastWritten;
            int prev = s->slotPrev[cur];
            assert(s->slotKind[cur] == expectedSub);
            if (expectedSub == MADEIRA_FG_AUTO_METALFX) assert(s->slotMfxReady[cur] == 1);
            if (expectedSub == MADEIRA_FG_AUTO_AI) assert(s->slotMidReady[cur] == 1);
            double midSample = (prev >= 0 && s->slotTs[cur] > s->slotTs[prev])
                ? (0.5 * (s->slotTs[prev] + s->slotTs[cur]) + 0.015)
                : (s->slotTs[cur] + 0.015);
            s->adaptLag = 0.015;
            s->adaptDispTime = 0.0;
            s->adaptLastPresentedMidSeq = 0;
            s->adaptLastPresentedRealSeq = 0;
            pthread_mutex_unlock(&s->adaptMu);
            renderAdaptiveTick(s, midSample);
            drainStateQueues(s, 3.0);
        };

        // Phase A: 50 FPS -> MetalFX 2x
        drivePhase(50.0, 40.0, MADEIRA_FG_AUTO_METALFX, 0);
        assert(atomic_load(&s->mfxMidShown) >= 1);

        // Phase B: 75 FPS, GPU 50% -> GPU Optical Flow
        drivePhase(75.0, 50.0, MADEIRA_FG_AUTO_OPTICAL_FLOW, 10);
        uint64_t shownAfterOF = atomic_load(&s->realPresented);
        assert(shownAfterOF >= 2);

        // Phase C: 75 FPS, GPU 90% -> ANE AI
        drivePhase(75.0, 90.0, MADEIRA_FG_AUTO_AI, 20);
        assert(atomic_load(&s->vtMidShown) >= 1);

        // Phase D: 120 FPS -> Bypass (Off)
        uint64_t fastBefore = s->fast;
        drivePhase(120.0, 30.0, MADEIRA_FG_AUTO_BYPASS, 30);
        assert(s->fast > fastBefore);
        assert(s->autoSwitches >= 3);
        assert(s == g_fg);

        madeira_fg_release_memory();
        assert(g_fg == nil);
        assert(madeira_fg_auto_active_submode() == -1);
        drainStateQueues(s, 3.0);
        s = nil;
    }
    dispatch_sync(vtInitQueue(), ^{});
    dispatch_sync(vtAsyncQueue(), ^{});
    for (int k = 0; k < 200 && weakState != nil; k++) usleep(5000);
    assert(weakState == nil);
    printf("Mode 5 Smart Auto 120Hz end-to-end (MFX -> OF -> AI -> Bypass, 0 teardowns, clean dealloc) PASS\n");
}

int main(void) { @autoreleasepool {
    setbuf(stdout, NULL);
    testDevice = MTLCreateSystemDefaultDevice();
    assert(testDevice);
    testQueue = [testDevice newCommandQueue];
    assert(testQueue);
    printf("VT GPU/ANE host test device: %s\n", testDevice.name.UTF8String);

    testModeParsingAndSupport();
    testVTWorkingSize();
    testBT709RoundTripColorAccuracy();
    testNV12DownscaleAndSceneCutUpscale();

    if (madeira_fg_is_vt_supported()) {
        testMode3EndToEnd(MTLPixelFormatBGRA8Unorm);
        testMode3EndToEnd(MTLPixelFormatBGRA8Unorm_sRGB);
        testMode3DeferredUpscale();
        testMode3DeferredUpscaleOnePass();
        testMode3ErrorSafetyNoDeadlock();
        testMode4EndToEnd(MTLPixelFormatBGRA8Unorm);
        testMode4EndToEnd(MTLPixelFormatBGRA8Unorm_sRGB);
        testMode4DeferredUpscaleOnePass();
        testMode5SmartAutoEndToEnd();
        testWorkingSizeFallbacks();
        testReleaseMemoryAndDeallocLifecycle();
    } else {
        printf("NOTE: VTLowLatencyFrameInterpolation unsupported on this host; skipping ANE execution tests\n");
    }
    madeira_fg_reset_session();
    printf("ALL VT ANE + BT.709 GPU TESTS PASS\n");
    return 0;
} }
