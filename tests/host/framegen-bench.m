// Real Metal timings; import production code so the flow benchmark cannot drift.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#ifndef FG_IMPLEMENTATION
#define FG_IMPLEMENTATION "../../app/Madeira/Winios/MadeiraFrameGen.m"
#define FG_DECOUPLED 1
#endif
#import FG_IMPLEMENTATION
#pragma clang diagnostic pop
#include <assert.h>
int madeira_get_vsync_locked(void) { return 0; }

@interface BenchCommandBuffer : NSObject
@property(nonatomic, strong) id<MTLCommandBuffer> metal;
@property(nonatomic, strong) dispatch_semaphore_t done;
@end
@implementation BenchCommandBuffer
- (id)forwardingTargetForSelector:(SEL)selector { (void)selector; return self.metal; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    dispatch_semaphore_t done = self.done;
    [self.metal addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        handler(cb);
        dispatch_semaphore_signal(done);
    }];
}
@end
@interface BenchQueue : NSObject
@property(nonatomic, strong) id<MTLCommandQueue> queue;
@property(nonatomic, strong) id<MTLCommandBuffer> last;
@property(nonatomic, strong) dispatch_semaphore_t done;
@end
@implementation BenchQueue
- (id<MTLCommandBuffer>)commandBuffer {
    self.last = [self.queue commandBuffer];
    self.done = dispatch_semaphore_create(0);
    BenchCommandBuffer *proxy = [BenchCommandBuffer new];
    proxy.metal = self.last; proxy.done = self.done;
    return (id)proxy;
}
@end

static double gpuMs(id<MTLCommandBuffer> cb) {
    assert(cb.status == MTLCommandBufferStatusCompleted);
    return (cb.GPUEndTime - cb.GPUStartTime) * 1000;
}
static int compareDouble(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}
static void report(const char *label, double *times, int n) {
    double sum = 0;
    for (int i = 0; i < n; i++) sum += times[i];
    qsort(times, n, sizeof(*times), compareDouble);
    printf("%s: mean=%.4f median=%.4f p95=%.4f ms (%d samples)\n",
           label, sum / n, times[n/2], times[n*95/100], n);
}
static id<MTLTexture> colors(id<MTLDevice> dev, int seed) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:1280 height:720 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    uint8_t *pixels = malloc(1280 * 720 * 4);
    // A constant color offset guarantees bestErr > .045 everywhere while
    // retaining sharpening (failure suppression would hide its cost).
    for (int y = 0; y < 720; y++) for (int x = 0; x < 1280; x++) {
        int p = (y * 1280 + x) * 4;
        for (int c = 0; c < 3; c++)
            pixels[p+c] = (uint8_t)(seed + ((x * 17 + y * 31 + c * 11) & 63));
        pixels[p+3] = 255;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1280, 720) mipmapLevel:0 withBytes:pixels bytesPerRow:1280*4];
    free(pixels);
    return tex;
}
static void synthBench(MadeiraFGState *s, id<MTLTexture> a, id<MTLTexture> b, int sharpen) {
    id<MTLTexture> target = texture(s->device, s->format, 1920, 1080, MTLTextureUsageRenderTarget);
    id<MTLRenderPipelineState> pipe = adaptivePipeline(s, s->format);
    id<MTLCommandBuffer> init = [s->queue commandBuffer];
    id<MTLBlitCommandEncoder> zero = [init blitCommandEncoder];
    [zero fillBuffer:s->adaptSceneBuf[0] range:NSMakeRange(0, sizeof(FGSceneStats)) value:0];
    [zero endEncoding];
    [init commit]; [init waitUntilCompleted];
    // Clear flow/HUD so only the color mismatch forces the expensive branch.
    for (id<MTLTexture> t in @[s->adaptClean4[0], s->adaptBwd8[0], s->adaptHud[0]]) {
        NSUInteger row = t.width * (t.pixelFormat == MTLPixelFormatR8Unorm ? 1 : 4);
        void *z = calloc(row, t.height);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat
            width:t.width height:t.height mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> staging = [s->device newTextureWithDescriptor:d];
        [staging replaceRegion:MTLRegionMake2D(0,0,t.width,t.height) mipmapLevel:0 withBytes:z bytesPerRow:row];
        free(z);
        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:staging toTexture:t]; [blit endEncoding];
        [cb commit]; [cb waitUntilCompleted];
    }
    enum { passes = 8 };
    double times[120];
    for (int i = -20; i < 120; i++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        for (int pass = 0; pass < passes; pass++) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = target;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        FGAdaptiveUniforms u = {.t=.5, .mvScale=8, .bwdScale=16, .hudStrength=1,
            .lumaStep=8, .disableSharpen=sharpen};
        [e setRenderPipelineState:pipe];
        [e setFragmentTexture:a atIndex:0]; [e setFragmentTexture:b atIndex:1];
        [e setFragmentTexture:s->adaptClean4[0] atIndex:2];
        [e setFragmentTexture:s->adaptBwd8[0] atIndex:3];
        [e setFragmentTexture:s->adaptHud[0] atIndex:4];
        [e setFragmentBuffer:s->adaptSceneBuf[0] offset:0 atIndex:0];
        [e setFragmentBytes:&u length:sizeof(u) atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        }
        [cb commit]; [cb waitUntilCompleted];
        if (i >= 0) times[i] = gpuMs(cb) / passes;
    }
    report(sharpen ? "synth 1080p CAS off worst branch" : "synth 1080p CAS on worst branch", times, 120);
}
static void flowBench(MadeiraFGState *s, id<MTLTexture> a, id<MTLTexture> b) {
    BenchQueue *capture = [BenchQueue new];
#ifdef FG_DECOUPLED
    capture.queue = s->flowQueue;
    s->flowQueue = (id)capture;
#endif
    double game[120], flow[120];
    for (int i = -20; i < 120; i++) @autoreleasepool {
        s->ema = 1.0 / 50.0; s->lastInput = 0; s->frames++;
        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        presentAdaptiveLocked(s, cb, (i & 1) ? a : b, nil, NULL, 120);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        id<MTLCommandBuffer> flowCb = capture.last ?: cb;
#ifdef FG_DECOUPLED
        done = capture.done;
#else
        [flowCb addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
#endif
        [cb commit]; [cb waitUntilCompleted];
        assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)) == 0);
        if (i >= 0) { game[i] = gpuMs(cb); flow[i] = gpuMs(flowCb); }
    }
    report("game CB ingest", game, 120);
    report("flow CB including event wait", flow, 120);
    // Two game submissions in flight model MAX_LATENCY=2; flow completion frees slots.
    double start = CACurrentMediaTime();
    dispatch_semaphore_t pending[2] = {nil, nil};
    for (int i = 0; i < 120; i++) @autoreleasepool {
        if (pending[i % 2])
            assert(dispatch_semaphore_wait(pending[i % 2], dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)) == 0);
        s->ema = 1.0 / 50.0; s->lastInput = 0; s->frames++;
        id<MTLCommandBuffer> cb = [s->queue commandBuffer];
        presentAdaptiveLocked(s, cb, (i & 1) ? a : b, nil, NULL, 120);
        id<MTLCommandBuffer> last = capture.last ?: cb;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
#ifdef FG_DECOUPLED
        (void)last;
        done = capture.done;
#else
        [last addCompletedHandler:^(__unused id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
#endif
        pending[i % 2] = done;
        [cb commit];
    }
    for (int i = 0; i < 2; i++)
        assert(dispatch_semaphore_wait(pending[i], dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)) == 0);
    printf("pipeline throughput: %.2f frames/s (120 frames, CPU submit + GPU completion)\n",
           120 / (CACurrentMediaTime() - start));
}
int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    assert(dev);
    printf("Metal device: %s\n", dev.name.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLTexture> a = colors(dev, 0), b = colors(dev, 32);
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev; layer.drawableSize = CGSizeMake(1280,720);
    MadeiraFGState *s = setup([queue commandBuffer], layer, a, 2, atomic_load(&g_epoch));
    assert(s && s->lumaStep == 8);
    synthBench(s, a, b, 0);
    synthBench(s, a, b, 1);
    flowBench(s, a, b);
    return 0;
} }
