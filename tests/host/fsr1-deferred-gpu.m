// Real Metal checks of the deferred handoff and shared display scaler helpers.
#import "../../app/Madeira/Winios/MadeiraFSR1.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static id<MTLTexture> makeTexture(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    assert(t);
    return t;
}

static void finish(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
}

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    assert(dev);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLTexture> src = makeTexture(dev, 4, 4), flip = makeTexture(dev, 4, 4);
    id<MTLTexture> dst = makeTexture(dev, 8, 8);
    uint8_t pixels[64], got[256];
    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) {
        int i = (y * 4 + x) * 4;
        pixels[i] = (uint8_t)(16 + x * 32);
        pixels[i+1] = (uint8_t)(32 + y * 48);
        pixels[i+2] = (uint8_t)(x * 16 + y * 32);
        pixels[i+3] = 255;
    }
    [src replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:pixels bytesPerRow:16];

    id<MTLCommandBuffer> a = [q commandBuffer], b = [q commandBuffer];
    id<MTLFence> fence = [dev newFence];
    MadeiraFSRDeferredUpscale def = {0};
    madeira_fsr_defer_for_cb(a, src, fence, 4, 4, 8, 8, 1);
    assert(!madeira_fsr_take_deferred(b, &def));
    assert(madeira_fsr_take_deferred(a, &def));
    assert(def.srcTex == src && def.waitFence == fence && def.inW == 4 && def.inH == 4 &&
           def.outW == 8 && def.outH == 8 && def.flipY == 1);
    assert(!madeira_fsr_take_deferred(a, &def));
    madeira_fsr_defer_for_cb(a, src, nil, 4, 4, 8, 8, 0);
    madeira_fsr_reset_session();
    assert(!madeira_fsr_take_deferred(a, &def));
    // Bounded strong entries release textures on eviction and reset.
    NSMutableArray<id<MTLCommandBuffer>> *buffers = [NSMutableArray array];
    __weak id<MTLTexture> evicted = nil;
    @autoreleasepool {
        id<MTLTexture> first = makeTexture(dev, 4, 4);
        evicted = first;
        for (int i = 0; i < 33; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [buffers addObject:cb];
            madeira_fsr_defer_for_cb(cb, i == 0 ? first : src, nil, 4, 4, 8, 8, 0);
        }
    }
    assert(evicted == nil);
    assert(!madeira_fsr_take_deferred(buffers[0], &def));
    assert(madeira_fsr_take_deferred(buffers[32], &def));
    madeira_fsr_reset_session();
    printf("deferred handoff: key match, single consume, reset, 32-slot eviction PASS\n");

    setenv("MADEIRA_UPSCALE_FACTOR", "1.5", 1);
    assert(madeira_fsr_is_upscaling_active());
    unsetenv("MADEIRA_UPSCALE_FACTOR");
    assert(!madeira_fsr_is_upscaling_active());
    unsetenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE");
    assert(madeira_fsr_deferred_upscale_enabled());
    setenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE", "0", 1);
    assert(!madeira_fsr_deferred_upscale_enabled());
    unsetenv("MADEIRA_FRAMEGEN_DEFERRED_UPSCALE");
    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);
    assert(madeira_fsr_is_pixel_art_backend() == 1);
    setenv("MADEIRA_UPSCALE_BACKEND", "area", 1);
    assert(madeira_fsr_is_pixel_art_backend() == 1);
    setenv("MADEIRA_UPSCALE_BACKEND", "metalfx", 1);
    assert(madeira_fsr_is_pixel_art_backend() == 0);
    setenv("MADEIRA_UPSCALE_BACKEND", "nis", 1);
    assert(madeira_fsr_is_pixel_art_backend() == 0);

    id cache = nil;
    setenv("MADEIRA_UPSCALE_BACKEND", "nearest", 1);
    for (int flipY = 0; flipY <= 1; flipY++) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> signal = [cb blitCommandEncoder];
        [signal updateFence:fence];
        [signal endEncoding];
        assert(madeira_fsr_encode_to_output(dev, cb, src, dst, 4, 4, 8, 8, flipY, fence, &cache));
        id savedCache = cache;
        finish(cb);
        [dst getBytes:got bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
        for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) {
            int sy = flipY ? 3 - y / 2 : y / 2;
            assert(!memcmp(got + (y * 8 + x) * 4, pixels + (sy * 4 + x / 2) * 4, 4));
        }
        cb = [q commandBuffer];
        assert(madeira_fsr_encode_to_output(dev, cb, src, dst, 4, 4, 8, 8, flipY, nil, &cache));
        assert(cache == savedCache);
        finish(cb);
    }
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> signal = [cb blitCommandEncoder];
    [signal updateFence:fence];
    [signal endEncoding];
    assert(madeira_fsr_copy_flip_y(dev, cb, src, flip, fence));
    finish(cb);
    [flip getBytes:got bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
    for (int y = 0; y < 4; y++)
        assert(!memcmp(got + y * 16, pixels + (3 - y) * 16, 16));
    printf("display scaler + flipY: exact 2x color pixels, orientation, cache reuse, fences PASS\n");

    // Exercise every backend through the public shared cache, including live
    // backend changes. Constant color has an exact expected byte value.
    memset(pixels, 0, sizeof(pixels));
    for (int i = 3; i < 64; i += 4) pixels[i] = 255;
    [src replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:pixels bytesPerRow:16];
    const char *backends[] = {"metalfx", "fsr1", "metalfx+rcas", "nis", "lanczos", "bicubic", "area", "bilinear", "nearest"};
    for (int i = 0; i < 9; i++) {
        setenv("MADEIRA_UPSCALE_BACKEND", backends[i], 1);
        cb = [q commandBuffer];
        assert(madeira_fsr_encode_to_output(dev, cb, src, dst, 4, 4, 8, 8, i % 2, nil, &cache));
        finish(cb);
        [dst getBytes:got bytesPerRow:32 fromRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0];
        for (int j = 0; j < 256; j++) assert(got[j] == (j % 4 == 3 ? 255 : 0));
        printf("display scaler backend=%s exact-pixels PASS\n", backends[i]);
    }
    return 0;
} }
