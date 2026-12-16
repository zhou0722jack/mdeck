// Include the production presenter to inspect ownership under its real locks.
// Only drawable presentation is intercepted: every encoder runs on real Metal.
#pragma clang diagnostic push
// Clang treats an included .m as a public header for completeness diagnostics.
// Production .m files are also compiled separately under full -Werror.
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "../../app/Madeira/Winios/MadeiraFrameGen.m"
#pragma clang diagnostic pop
#include <assert.h>

static int testVsync;
int madeira_get_vsync_locked(void) { return testVsync; }

@interface HandoffDrawable : NSObject
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, weak) CAMetalLayer *layer;
@end
@implementation HandoffDrawable
@end

@interface HandoffLayer : CAMetalLayer
@property (nonatomic, strong) HandoffDrawable *output;
@end
@implementation HandoffLayer
- (id<CAMetalDrawable>)madeiraRealNextDrawable { return (id)self.output; }
@end

@interface HandoffCommandBuffer : NSObject
@property (nonatomic, strong) id<MTLCommandBuffer> metal;
@property (nonatomic, strong) id<MTLDrawable> presented;
@property (nonatomic) int blits;
@property (nonatomic) int computes;
@property (nonatomic) BOOL failCompute;
@end
@implementation HandoffCommandBuffer
- (id)forwardingTargetForSelector:(SEL)selector { (void)selector; return self.metal; }
- (void)presentDrawable:(id<MTLDrawable>)drawable { self.presented = drawable; }
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time {
    (void)time; self.presented = drawable;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    self.blits++;
    return [self.metal blitCommandEncoder];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
    self.computes++;
    if (self.failCompute) return nil;
    return [self.metal computeCommandEncoder];
}
@end

// Model a producer error that prevented its GPU event signal from executing.
// The production CPU completion fallback must unblock flow without publishing
// a partially ingested frame.
@interface HandoffFailedBuffer : HandoffCommandBuffer
@end
@implementation HandoffFailedBuffer
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value { (void)event; (void)value; }
- (MTLCommandBufferStatus)status { return MTLCommandBufferStatusError; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    __weak HandoffFailedBuffer *weakSelf = self;
    [self.metal addCompletedHandler:^(__unused id<MTLCommandBuffer> cb) { handler((id)weakSelf); }];
}
@end

static id<MTLDevice> testDevice;
static id<MTLCommandQueue> testQueue;
static uint8_t inputPixels[4 * 4 * 4];

static id<MTLTexture> sharedTexture(NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    return [testDevice newTextureWithDescriptor:d];
}
static HandoffCommandBuffer *commandBuffer(void) {
    HandoffCommandBuffer *cb = [HandoffCommandBuffer new];
    cb.metal = [testQueue commandBuffer];
    return cb;
}
static HandoffLayer *testLayer(NSUInteger w, NSUInteger h) {
    HandoffLayer *layer = [HandoffLayer layer];
    layer.device = testDevice;
    layer.framebufferOnly = NO;
    layer.drawableSize = CGSizeMake(w, h);
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.output = [HandoffDrawable new];
    layer.output.texture = sharedTexture(w, h);
    layer.output.layer = layer;
    return layer;
}
static void finishTest(HandoffCommandBuffer *cb) {
    // waitUntilCompleted need not wait for application completion handlers.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [cb.metal addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
        dispatch_semaphore_signal(done);
    }];
    [cb.metal commit];
    [cb.metal waitUntilCompleted];
    assert(cb.metal.status == MTLCommandBufferStatusCompleted);
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    // Adaptive readiness belongs to the independent flow CB, not game CB.
    MadeiraFGState *s = g_fg;
    if (s && s->flowQueue) {
        id<MTLCommandBuffer> drain = [s->flowQueue commandBuffer];
        dispatch_semaphore_t flowDone = dispatch_semaphore_create(0);
        [drain addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(flowDone); }];
        [drain commit]; [drain waitUntilCompleted];
        assert(dispatch_semaphore_wait(flowDone, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    }
}
static void verifyUpscaled(id<MTLTexture> tex, BOOL flipY) {
    uint8_t got[8 * 8 * 4];
    [tex getBytes:got bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
    for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++)
        assert(!memcmp(got + (y * 8 + x) * 4,
                       inputPixels + ((flipY ? 3 - y / 2 : y / 2) * 4 + x / 2) * 4, 4));
}
static void fallbackTest(id<MTLTexture> src, int branch, BOOL offscreen) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(branch == 0 ? 0 : 2);
    HandoffLayer *layer = testLayer(8, 8);
    HandoffCommandBuffer *cb = commandBuffer();
    MadeiraFGOffscreenDrawable *off = nil;
    id drawable = layer.output;
    if (offscreen) {
        off = [MadeiraFGOffscreenDrawable new];
        off->_layer = layer;
        off->_tex = sharedTexture(8, 8); // Intentionally never filled.
        drawable = off;
    }
    id<MTLFence> fence = [testDevice newFence];
    id<MTLBlitCommandEncoder> signal = [cb.metal blitCommandEncoder];
    [signal updateFence:fence]; [signal endEncoding];
    madeira_fsr_defer_for_cb((id)cb, src, fence, 4, 4, 8, 8, 1);
    if (branch == 2) pthread_mutex_lock(&g_fg_mu); // Failed trylock must still fill the output.
    int result = madeira_fg_hook_present((id)cb, drawable, branch == 1 ? 2 : 0, 120);
    if (branch == 2) pthread_mutex_unlock(&g_fg_mu);
    assert(result == (offscreen ? 1 : 0));
    if (offscreen) assert(cb.presented == (id)layer.output);
    finishTest(cb);
    verifyUpscaled(layer.output.texture, YES);
    MadeiraFSRDeferredUpscale missing = {0};
    assert(!madeira_fsr_take_deferred((id)cb, &missing));
}
static void failedFallbackTest(id<MTLTexture> src) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(0);
    HandoffLayer *layer = testLayer(8, 8);
    for (int i = 0; i < 3; i++) {
        HandoffCommandBuffer *cb = commandBuffer();
        cb.failCompute = YES;
        madeira_fsr_defer_for_cb((id)cb, src, nil, 4, 4, 8, 8, 0);
        if (!i) {
            assert(!madeira_fsr_unwrap_and_encode((id)cb, layer.output));
        } else {
            MadeiraFGOffscreenDrawable *off = [MadeiraFGOffscreenDrawable new];
            off->_layer = layer;
            off->_tex = sharedTexture(8, 8);
            if (i == 2) layer.output = nil;
            assert(madeira_fg_hook_present((id)cb, (id)off, 2, 120) < 0);
        }
        assert(!cb.presented && !madeira_fsr_has_deferred((id)cb));
        assert(!atomic_load(&g_hud_fg_hijacked) && !atomic_load(&g_hud_fg_presented));
        finishTest(cb);
    }
}

static void zeroCopyTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    HandoffLayer *layer = testLayer(64, 64);
    HandoffCommandBuffer *cb = commandBuffer();
    pthread_mutex_lock(&g_fg_mu);
    unsigned epoch = atomic_fetch_add(&g_epoch, 1) + 1;
    g_fg = setup((id)cb, layer, layer.output.texture, 2, epoch);
    MadeiraFGState *s = g_fg;
    pthread_mutex_unlock(&g_fg_mu);
    assert(s);
    MadeiraFGOffscreenDrawable *off = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off && off->_adaptSlot >= 0 && off.texture == s->adaptColor[off->_adaptSlot]);
    int slot = off->_adaptSlot;
    assert(s->slotWriting[slot] && !s->slotReady[slot]);
    // Fill the game's render target before its present hook.
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = off.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1);
    [[cb.metal renderCommandEncoderWithDescriptor:rp] endEncoding];
    assert(madeira_fg_hook_present((id)cb, (id)off, 0, 120) == 1);
    assert(atomic_load(&off->_consumed) && s->zerocopy == 1 && cb.blits == 0);
    finishTest(cb);
    pthread_mutex_lock(&s->adaptMu);
    assert(s->slotReady[slot] && !s->slotWriting[slot]);
    pthread_mutex_unlock(&s->adaptMu);
    // A dropped, unsubmitted drawable releases its own reservation.
    int abandonedSlot = -1;
    @autoreleasepool {
        MadeiraFGOffscreenDrawable *abandoned = (id)madeira_fg_acquire_offscreen_drawable(layer);
        assert(abandoned && abandoned->_adaptSlot >= 0);
        abandonedSlot = abandoned->_adaptSlot;
    }
    assert(!s->slotWriting[abandonedSlot]);
    cb = commandBuffer();
    off = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off && off->_adaptSlot >= 0);
    slot = off->_adaptSlot;
    s->ema = 1.0 / 120.0;
    s->lastInput = 0;
    s->adaptHighFpsStreak = 29;
    assert(madeira_fg_hook_present((id)cb, (id)off, 0, 120) == 1);
    assert(s->adaptHighFpsBypass && s->fast == 1 && !s->havePrev && s->resetHud == 1 &&
           cb.computes == 0 && cb.blits == 0);
    finishTest(cb);
    assert(s->slotReady[slot] && !s->slotWriting[slot] &&
           ((FGSceneStats *)s->adaptSceneBuf[slot].contents)->sceneCut == 1.0f);
    printf("adaptive high-FPS bypass: zero flow encoders, same presenter, real slot ready after GPU completion PASS\n");
    // Model setup's supported fallback: requested MetalFX, active Adaptive.
    // It must reuse the state and keep the same offscreen/display ownership.
    atomic_store(&g_live, 1);
    s->requestedMode = 1;
    cb = commandBuffer();
    off = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off && off->_adaptSlot >= 0);
    assert(madeira_fg_hook_present((id)cb, (id)off, 1, 120) == 1 && g_fg == s);
    finishTest(cb);
    atomic_store(&g_live, 2);
    s->requestedMode = 2;
    printf("MetalFX-to-Adaptive fallback: retained state and offscreen ownership PASS\n");
    // Attached reservations remain busy until CB completion, including after a toggle.
    cb = commandBuffer();
    off = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off && off->_adaptSlot >= 0);
    slot = off->_adaptSlot;
    attachOffscreenRelease((id)cb, off);
    assert(s->slotWriting[slot]);
    madeira_fg_set_live_enabled(0);
    finishTest(cb);
    assert(!s->slotWriting[slot] && !atomic_load(&off->_consumed));
    printf("zero-copy: direct adaptive target, zero ingest blits, ready-on-completion, abandon/toggle release PASS\n");
}

static void nativeInterceptTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    HandoffLayer *layer = testLayer(640, 400);
    id<MTLTexture> src = sharedTexture(320, 200);
    uint8_t *pixels = calloc(320 * 200, 4);
    for (int i = 0; i < 320 * 200; i++) {
        pixels[i*4] = 32; pixels[i*4+1] = 64;
        pixels[i*4+2] = 128; pixels[i*4+3] = 255;
    }
    [src replaceRegion:MTLRegionMake2D(0, 0, 320, 200) mipmapLevel:0 withBytes:pixels bytesPerRow:320*4];
    free(pixels);
    HandoffCommandBuffer *cb = commandBuffer();
    // An object outside MadeiraFSR1Scaler takes the native MetalFX path.
    NSObject *native = [NSObject new];
    assert(madeira_fsr_encode_spatial_scale((id)cb, native, src, layer.output.texture, nil) == 1);
    assert(cb.computes == 0 && cb.blits == 0);
    MadeiraFSRDeferredUpscale def = {0};
    assert(madeira_fsr_take_deferred((id)cb, &def));
    assert(def.srcTex == src && def.inW == 320 && def.inH == 200 && def.outW == 640 && def.outH == 400);
    madeira_fsr_defer_for_cb((id)cb, def.srcTex, nil, 320, 200, 640, 400, 0);
    // DXMT skips hook_present after disabling FG: unwrap must finish the upscale.
    madeira_fg_set_live_enabled(0);
    assert(madeira_fsr_unwrap_and_encode((id)cb, layer.output) == (id)layer.output);
    finishTest(cb);
    uint8_t pixel[4];
    [layer.output.texture getBytes:pixel bytesPerRow:4 fromRegion:MTLRegionMake2D(639, 399, 1, 1) mipmapLevel:0];
    const uint8_t expected[] = {32, 64, 128, 255};
    assert(!memcmp(pixel, expected, 4) && !madeira_fsr_take_deferred((id)cb, &def));
    madeira_fg_set_live_enabled(2);
    cb = commandBuffer();
    setenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE", "0", 1);
    assert(madeira_fsr_encode_spatial_scale((id)cb, native, src, layer.output.texture, nil) == 0);
    assert(!madeira_fsr_take_deferred((id)cb, &def));
    unsetenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE");
    printf("native DX11 intercept: skip upfront scaler, low-res handoff, kill switch, live-toggle unwrap exact-pixels PASS\n");
}

static void deferredSkipTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    HandoffLayer *layer = testLayer(640, 400);
    id<MTLTexture> src = sharedTexture(320, 200);
    HandoffCommandBuffer *cb = commandBuffer();
    unsigned epoch = atomic_fetch_add(&g_epoch, 1) + 1;
    g_fg = setup((id)cb, layer, src, 2, epoch);
    assert(g_fg);
    g_fg->deferredUpscale = YES;
    g_fg->outWidth = 640; g_fg->outHeight = 400;
    MadeiraFGOffscreenDrawable *off = (id)madeira_fg_acquire_offscreen_drawable(layer);
    assert(off && off->_slot >= 0 && off->_adaptSlot < 0);
    assert(!madeira_fsr_has_deferred((id)cb));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    madeira_fsr_defer_for_cb((id)cb, src, nil, 320, 200, 640, 400, 0);
    for (int i = 0; i < 3; i++) {
        assert(madeira_fsr_has_deferred((id)cb)); // Peek must not consume.
        assert(madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    }
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, layer.output.texture));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, src));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, g_fg->adaptColor[0]));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)commandBuffer(), off.texture));
    assert(!madeira_fg_should_skip_deferred_present_pass(nil, off.texture));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, nil));
    atomic_store(&g_live, 0);
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    atomic_store(&g_live, 2);
    MadeiraFSRDeferredUpscale def = {0};
    assert(madeira_fsr_take_deferred((id)cb, &def) && def.srcTex == src);
    assert(!madeira_fsr_has_deferred((id)cb));
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    madeira_fsr_defer_for_cb((id)cb, src, nil, 320, 200, 640, 400, 0);
    releaseOffscreenSlot(off->_slot, off->_gen);
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    madeira_fg_reset_session();
    assert(!madeira_fg_should_skip_deferred_present_pass((id)cb, off.texture));
    madeira_fsr_reset_session();
    puts("deferred skip: non-consuming, active pool only, real/game/adaptive targets excluded PASS");
}

static void flowFailureTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    HandoffLayer *layer = testLayer(64, 64);
    HandoffFailedBuffer *cb = [HandoffFailedBuffer new];
    cb.metal = [testQueue commandBuffer];
    unsigned epoch = atomic_fetch_add(&g_epoch, 1) + 1;
    g_fg = setup((id)cb, layer, layer.output.texture, 2, epoch);
    MadeiraFGState *s = g_fg;
    assert(s && s->flowQueue && s->adaptIngestEvent);
    presentAdaptiveLocked(s, (id)cb, layer.output.texture, nil, NULL, 120);
    assert(s->slotWriting[0] && !s->slotReady[0]);
    assert(cb.blits == 1 && cb.computes == 0);
    finishTest(cb);
    assert(!s->slotWriting[0] && !s->slotReady[0]);
    assert(atomic_load(&s->adaptResetRequested));
    assert(s->adaptIngestEvent.signaledValue == s->adaptIngestSeq);
    HandoffCommandBuffer *valid = commandBuffer();
    presentAdaptiveLocked(s, (id)valid, layer.output.texture, nil, NULL, 120);
    int slot = s->adaptLastWritten;
    finishTest(valid);
    assert(s->slotReady[slot] && s->slotPrev[slot] == -1);
    // Old state remains alive until all GPU callbacks release it after reset.
    valid = commandBuffer();
    presentAdaptiveLocked(s, (id)valid, layer.output.texture, nil, NULL, 120);
    slot = s->adaptLastWritten;
    madeira_fg_reset_session();
    finishTest(valid);
    id<MTLCommandBuffer> drain = [s->flowQueue commandBuffer];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [drain addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
    [drain commit]; [drain waitUntilCompleted];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(!s->slotWriting[slot] && !s->slotReady[slot]);
    puts("decoupled flow: game encoder count, failed-signal unblock, recovery and in-flight reset PASS");
}

static void bypassOvertakeTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    HandoffLayer *layer = testLayer(64, 64);
    HandoffCommandBuffer *slow = commandBuffer();
    unsigned epoch = atomic_fetch_add(&g_epoch, 1) + 1;
    g_fg = setup((id)slow, layer, layer.output.texture, 2, epoch);
    MadeiraFGState *s = g_fg;
    id<MTLSharedEvent> gate = [testDevice newSharedEvent];
    id<MTLCommandBuffer> block = [s->flowQueue commandBuffer];
    [block encodeWaitForEvent:gate value:1];
    [block commit];
    presentAdaptiveLocked(s, (id)slow, layer.output.texture, nil, NULL, 120);
    int oldSlot = s->adaptLastWritten;
    [slow.metal commit];
    HandoffCommandBuffer *fast = commandBuffer();
    s->ema = 1.0 / 120.0; s->lastInput = 0; s->adaptHighFpsStreak = 29;
    presentAdaptiveLocked(s, (id)fast, layer.output.texture, nil, NULL, 120);
    int fastSlot = s->adaptLastWritten;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [fast.metal addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
    [fast.metal commit];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(s->slotReady[fastSlot] && s->slotWriting[oldSlot]);
    uint64_t newest = s->adaptLastReadySeq;
    gate.signaledValue = 1;
    id<MTLCommandBuffer> drain = [s->flowQueue commandBuffer];
    [drain addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
    [drain commit];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    assert(!s->slotReady[oldSlot] && !s->slotWriting[oldSlot] && s->adaptLastReadySeq == newest);
    madeira_fg_reset_session();
    puts("bypass overtake: delayed old flow cannot replace newer ready frame PASS");
}

static void dx11FormatsAndRoundingTest(void) {
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    // Simulate a real DX11 sRGB backbuffer: BGRA8Unorm_sRGB with ONLY RenderTarget usage
    // (no ShaderRead, no PixelFormatView), plus odd upscaled size rounding (639x399 vs 640x400).
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                  width:320 height:200 mipmapped:NO];
    sd.storageMode = MTLStorageModePrivate;
    sd.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> srgbBackbuffer = [testDevice newTextureWithDescriptor:sd];
    assert(srgbBackbuffer);
    // Stage known sRGB byte pattern (64, 128, 192, 255) into srgbBackbuffer via raw blit.
    id<MTLTexture> staging = sharedTexture(320, 200);
    uint8_t *px = calloc(320 * 200, 4);
    for (int i = 0; i < 320 * 200; i++) {
        px[i*4] = 64; px[i*4+1] = 128; px[i*4+2] = 192; px[i*4+3] = 255;
    }
    [staging replaceRegion:MTLRegionMake2D(0, 0, 320, 200) mipmapLevel:0 withBytes:px bytesPerRow:320*4];
    free(px);
    {
        HandoffCommandBuffer *initCb = commandBuffer();
        id<MTLBlitCommandEncoder> blit = [initCb.metal blitCommandEncoder];
        [blit copyFromTexture:staging toTexture:srgbBackbuffer];
        [blit endEncoding];
        finishTest(initCb);
    }

    HandoffLayer *layer = testLayer(640, 400);
    id<MTLTexture> oddUpscaled = sharedTexture(639, 399);
    NSObject *native = [NSObject new];
    // 1) sRGB RT-only backbuffer is deferred and FrameGen normalizes format to non-sRGB BGRA8Unorm,
    //    succeeding on Frame 1 without aborting on missing ShaderRead or failing ShaderWrite on _sRGB.
    const char *backends[] = {"nearest", "fsr1", "metalfx", "metalfx+rcas"};
    for (int bi = 0; bi < 4; bi++) {
        madeira_fg_reset_session();
        madeira_fg_set_live_enabled(2);
        setenv("MADEIRA_UPSCALE_BACKEND", backends[bi], 1);
        HandoffCommandBuffer *cb = commandBuffer();
        assert(madeira_fsr_encode_spatial_scale((id)cb, native, srgbBackbuffer, oddUpscaled, nil) == 1);
        // Frame 1 Adaptive (real drawable, DisplayLink not yet armed) ingests into non-sRGB adaptColor
        // and falls back to finishDeferredFallback upscaling to layer.output (640x400, non-sRGB BGRA8Unorm).
        assert(madeira_fg_hook_present((id)cb, (id)layer.output, 0, 120) == 0);
        assert(g_fg != nil && g_fg->fgMode == 2 && g_fg->format == MTLPixelFormatBGRA8Unorm);
        assert(g_fg->deferredUpscale && g_fg->outWidth == 640 && g_fg->outHeight == 400);
        finishTest(cb);
        uint8_t got[4] = {0};
        [layer.output.texture getBytes:got bytesPerRow:4 fromRegion:MTLRegionMake2D(320, 200, 1, 1) mipmapLevel:0];
        // Constant sRGB bytes (64, 128, 192) must NOT suffer double-gamma darkening (which would drop 64->13, 128->55).
        assert(abs((int)got[0] - 64) <= 2 && abs((int)got[1] - 128) <= 2 &&
               abs((int)got[2] - 192) <= 2 && got[3] == 255);
        // Verify adaptColor[0] also received exact raw sRGB bytes via blit.
        id<MTLTexture> readback = sharedTexture(320, 200);
        HandoffCommandBuffer *rb = commandBuffer();
        id<MTLBlitCommandEncoder> blit = [rb.metal blitCommandEncoder];
        [blit copyFromTexture:g_fg->adaptColor[0] toTexture:readback];
        [blit endEncoding];
        finishTest(rb);
        [readback getBytes:got bytesPerRow:4 fromRegion:MTLRegionMake2D(160, 100, 1, 1) mipmapLevel:0];
        assert(got[0] == 64 && got[1] == 128 && got[2] == 192 && got[3] == 255);
        if (bi == 2) {
            unsigned prior = g_fg->epoch;
            madeira_fg_release_memory();
            assert(!g_fg && !madeira_fg_acquire_offscreen_drawable(layer));
            uint8_t black[4] = {0};
            [layer.output.texture replaceRegion:MTLRegionMake2D(320, 200, 1, 1)
                                    mipmapLevel:0 withBytes:black bytesPerRow:4];
            cb = commandBuffer();
            assert(madeira_fsr_encode_spatial_scale((id)cb, native, srgbBackbuffer, oddUpscaled, nil) == 1);
            assert(madeira_fg_hook_present((id)cb, (id)layer.output, 0, 120) == 0);
            finishTest(cb);
            assert(g_fg && g_fg->epoch != prior && g_fg->deferredUpscale && g_fg->fgMode == 2);
            assert(madeira_fg_acquire_offscreen_drawable(layer));
            [layer.output.texture getBytes:got bytesPerRow:4 fromRegion:MTLRegionMake2D(320, 200, 1, 1) mipmapLevel:0];
            assert(abs((int)got[0] - 64) <= 2 && abs((int)got[1] - 128) <= 2 &&
                   abs((int)got[2] - 192) <= 2 && got[3] == 255);
            printf("Adaptive MetalFX after memory release: first frame pixel and rearm PASS\n");
        }
    }
    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);

    // 2) HDR backbuffer (RGBA16Float) must NOT be deferred so DXMT's present shader keeps HDR tone mapping.
    MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                  width:320 height:200 mipmapped:NO];
    hd.storageMode = MTLStorageModePrivate;
    hd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> hdrSrc = [testDevice newTextureWithDescriptor:hd];
    hd.width = 640; hd.height = 400;
    id<MTLTexture> hdrDst = [testDevice newTextureWithDescriptor:hd];
    assert(hdrSrc && hdrDst);
    HandoffCommandBuffer *hdrCb = commandBuffer();
    assert(madeira_fsr_encode_spatial_scale((id)hdrCb, native, hdrSrc, hdrDst, nil) == 0);
    MadeiraFSRDeferredUpscale def = {0};
    assert(!madeira_fsr_take_deferred((id)hdrCb, &def));
    printf("DX11 RT-only sRGB + odd rounding + HDR guard: exact sRGB bytes across 4 backends PASS\n");
}

int main(void) { @autoreleasepool {
    testDevice = MTLCreateSystemDefaultDevice();
    assert(testDevice); testQueue = [testDevice newCommandQueue];
    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);
    unsetenv("MADEIRA_UPSCALE_FACTOR");
    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) {
        int i = (y * 4 + x) * 4;
        inputPixels[i] = (uint8_t)(x * 48);
        inputPixels[i+1] = (uint8_t)(y * 48);
        inputPixels[i+2] = 128; inputPixels[i+3] = 255;
    }
    id<MTLTexture> src = sharedTexture(4, 4);
    [src replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:inputPixels bytesPerRow:16];
    for (int branch = 0; branch < 4; branch++) fallbackTest(src, branch, NO);
    fallbackTest(src, 0, YES);
    fallbackTest(src, 1, YES);
    printf("deferred fallback: disabled, uncapped, trylock, frame 1, offscreen direct upscale exact-pixels PASS\n");
    failedFallbackTest(src);
    zeroCopyTest();
    deferredSkipTest();
    flowFailureTest();
    bypassOvertakeTest();
    nativeInterceptTest();
    dx11FormatsAndRoundingTest();
    madeira_fg_reset_session();
    return 0;
} }
