// Real Apple Silicon Metal GPU verification & benchmark for MadeiraVRR.m.
// Tests:
//   1. Case A (RGBA16Float, depth == nil): 1.00x vs 0.85x vs 0.75x alignment, HDR & pixel accuracy
//   2. Case B (BGRA8Unorm_sRGB, depth+stencil Depth32Float_Stencil8 DontCare memoryless): depth test & sRGB accuracy
//   3. 2-MRT identical-format shadow isolation + late storeAction DontCare resolve skip
//   4. Full Tier-1 eligibility whitelist rejection suite (including IOSurface)
//   5. 40-frame real Apple M2 GPU benchmark (1.00x vs 0.85x vs 0.75x including Resolve pass)
#import "../../app/Madeira/Winios/MadeiraVRR.h"
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *const kTestShaders =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "struct TestUniforms {\n"
    "    float2 logicalSize;\n"
    "    float depthVal;\n"
    "    int aluIters;\n"
    "    float4 rectNorm; // xy = min, zw = max\n"
    "    int mode; // 0 = smooth+pattern HDR, 1 = solid depth quad, 2 = 2-MRT\n"
    "};\n"
    "\n"
    "struct VOut {\n"
    "    float4 pos [[position]];\n"
    "    float2 uv;\n"
    "};\n"
    "\n"
    "vertex VOut test_vs(uint vid [[vertex_id]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    float2 uv;\n"
    "    if (u.mode == 1) {\n"
    "        const float2 corners[6] = {\n"
    "            float2(0,0), float2(1,0), float2(0,1),\n"
    "            float2(1,0), float2(1,1), float2(0,1)\n"
    "        };\n"
    "        float2 c = corners[vid];\n"
    "        uv = mix(u.rectNorm.xy, u.rectNorm.zw, c);\n"
    "    } else {\n"
    "        uv = float2((vid << 1) & 2, vid & 2);\n"
    "    }\n"
    "    VOut o;\n"
    "    o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, u.depthVal, 1.0f);\n"
    "    o.uv = uv;\n"
    "    return o;\n"
    "}\n"
    "\n"
    "static float heavyAlu(float2 uv, int iters) {\n"
    "    float a = uv.x * 3.14159f + 0.37f;\n"
    "    float b = uv.y * 2.71828f + 0.71f;\n"
    "    for (int i = 0; i < iters; i++) {\n"
    "        float s = sin(a * 1.13f + b * 0.73f);\n"
    "        float c = cos(b * 1.29f - a * 0.61f);\n"
    "        a = fma(s, 0.51f, c * 0.49f + float(i) * 0.001f);\n"
    "        b = fma(c, 0.53f, -s * 0.47f + uv.x * 0.01f);\n"
    "    }\n"
    "    return (a + b) * 1e-4f;\n"
    "}\n"
    "\n"
    "fragment float4 test_hdr_fs(VOut in [[stage_in]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    float2 uv = in.uv;\n"
    "    float2 logicalPos = uv * u.logicalSize;\n"
    "    float tiny = heavyAlu(uv, u.aluIters);\n"
    "    // Smooth gradient across full logical screen + bright HDR circle in center\n"
    "    float r = uv.x;\n"
    "    float g = uv.y;\n"
    "    float b = 0.25f + 0.50f * (0.5f + 0.5f * sin(uv.x * 6.28318f) * cos(uv.y * 6.28318f));\n"
    "    float2 d = (uv - float2(0.5f, 0.5f)) * float2(u.logicalSize.x / u.logicalSize.y, 1.0f);\n"
    "    if (length(d) < 0.18f) {\n"
    "        // HDR value > 1.0 to verify RGBA16Float preservation without clamping\n"
    "        r = 1.65f; g = 0.90f; b = 0.35f;\n"
    "    }\n"
    "    // Wide low-frequency crosshair box (20px) to verify logical spatial alignment\n"
    "    if (fabs(logicalPos.x - u.logicalSize.x * 0.25f) < 10.0f && fabs(logicalPos.y - u.logicalSize.y * 0.75f) < 10.0f) {\n"
    "        r = 0.95f; g = 0.15f; b = 0.85f;\n"
    "    }\n"
    "    return float4(r + tiny, g, b, 1.0f);\n"
    "}\n"
    "\n"
    "fragment float4 test_quad_fs(VOut in [[stage_in]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    float2 uv = in.uv;\n"
    "    float tiny = heavyAlu(uv, u.aluIters);\n"
    "    if (u.depthVal < 0.5f) {\n"
    "        // Near quad: warm orange-red gradient\n"
    "        return float4(0.85f + tiny, 0.35f + 0.25f * uv.y, 0.15f, 1.0f);\n"
    "    }\n"
    "    // Far quad: cool blue-cyan gradient\n"
    "    return float4(0.10f + tiny, 0.45f + 0.25f * uv.x, 0.90f, 1.0f);\n"
    "}\n"
    "\n"
    "struct MRTOut {\n"
    "    float4 c0 [[color(0)]];\n"
    "    float4 c1 [[color(1)]];\n"
    "};\n"
    "\n"
    "fragment MRTOut test_mrt_fs(VOut in [[stage_in]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    (void)u;\n"
    "    float2 uv = in.uv;\n"
    "    MRTOut o;\n"
    "    o.c0 = float4(0.20f + 0.60f * uv.x, 0.75f, 0.30f, 1.0f);\n"
    "    o.c1 = float4(0.90f, 0.10f, 0.80f, 1.0f);\n"
    "    return o;\n"
    "}\n";

typedef struct {
    float logicalSize[2];
    float depthVal;
    int32_t aluIters;
    float rectNorm[4];
    int32_t mode;
    int32_t pad[3];
} TestUniforms;

static float halfToFloat(uint16_t h) {
    uint32_t sign = ((uint32_t)(h & 0x8000u)) << 16;
    uint32_t exp = (h >> 10) & 0x1Fu;
    uint32_t mant = h & 0x03FFu;
    uint32_t f;
    if (exp == 0) {
        if (mant == 0) {
            f = sign;
        } else {
            exp = 127 - 14;
            while ((mant & 0x0400u) == 0) {
                mant <<= 1;
                exp--;
            }
            mant &= 0x03FFu;
            f = sign | (exp << 23) | (mant << 13);
        }
    } else if (exp == 31) {
        f = sign | 0x7F800000u | (mant << 13);
    } else {
        f = sign | ((exp + (127 - 15)) << 23) | (mant << 13);
    }
    float out;
    memcpy(&out, &f, sizeof(out));
    return out;
}

static id<MTLTexture> makeColorTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h,
                                   MTLPixelFormat fmt, NSUInteger samples, NSUInteger mipCount) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:(mipCount > 1)];
    if (mipCount > 1) td.mipmapLevelCount = mipCount;
    if (samples > 1) {
        td.textureType = MTLTextureType2DMultisample;
        td.sampleCount = samples;
    }
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td];
}

static id<MTLTexture> makeDepthTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h, MTLPixelFormat fmt) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:td];
}

static void readbackTexture(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> tex,
                            NSUInteger bpp, void *dst) {
    NSUInteger rowBytes = tex.width * bpp;
    NSUInteger total = rowBytes * tex.height;
    id<MTLBuffer> buf = [dev newBufferWithLength:total options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(tex.width, tex.height, 1)
                 toBuffer:buf
        destinationOffset:0
   destinationBytesPerRow:rowBytes
 destinationBytesPerImage:total];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    memcpy(dst, buf.contents, total);
}

static int cmpDouble(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da < db) ? -1 : (da > db ? 1 : 0);
}

static void testWhitelistRejections(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE); // 75%

    id<MTLTexture> hdr1280 = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> hdr1280_b = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> hdr1280_c = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> ldr1280 = makeColorTex(dev, 1280, 720, MTLPixelFormatBGRA8Unorm, 1, 1);
    id<MTLTexture> msaaTex = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 4, 1);
    id<MTLTexture> uintTex = makeColorTex(dev, 1280, 720, MTLPixelFormatR32Uint, 1, 1);
    id<MTLTexture> sintTex = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Sint, 1, 1);
    id<MTLTexture> smallTex = makeColorTex(dev, 256, 256, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> mipTex = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 1, 4);
    id<MTLTexture> depthTex = makeDepthTex(dev, 1280, 720, MTLPixelFormatDepth32Float_Stencil8);
    id<MTLBuffer> visBuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];

    // IOSurface-backed texture (drawable / swapchain protection)
    NSDictionary *surfProps = @{
        (id)kIOSurfaceWidth: @(1280),
        (id)kIOSurfaceHeight: @(720),
        (id)kIOSurfaceBytesPerElement: @(4),
        (id)kIOSurfaceBytesPerRow: @(1280 * 4),
        (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241u), // 'BGRA'
    };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)surfProps);
    assert(surf != NULL);
    MTLTextureDescriptor *ioDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:1280 height:720 mipmapped:NO];
    ioDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> ioTex = [dev newTextureWithDescriptor:ioDesc iosurface:surf plane:0];
    CFRelease(surf);
    assert(ioTex != nil && ioTex.iosurface != NULL);

    uint8_t tok[256];
    id<MTLCommandBuffer> cb = [q commandBuffer];

    // 1. MSAA sampleCount > 1
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = msaaTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 2. defaultRasterSampleCount > 1
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = hdr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.defaultRasterSampleCount = 4;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 3. R32Uint and RGBA16Sint
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = uintTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);

        rp.colorAttachments[0].texture = sintTex;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 4. loadAction == Load
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = hdr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 5. depth.storeAction == Store
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 6. depth.storeAction == Unknown (must be strictly DontCare!)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionUnknown;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 7. Small 256x256 RT
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = smallTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 8. visibilityResultBuffer != nil
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = hdr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.visibilityResultBuffer = visBuf;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 9. MRT >= 3 (G-Buffer protection)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = hdr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[1].texture = hdr1280_b;
        rp.colorAttachments[1].loadAction = MTLLoadActionClear;
        rp.colorAttachments[1].storeAction = MTLStoreActionStore;
        rp.colorAttachments[2].texture = hdr1280_c;
        rp.colorAttachments[2].loadAction = MTLLoadActionClear;
        rp.colorAttachments[2].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 10. LDR BGRA8Unorm with depth == nil (2D UI protection!)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 11. IOSurface-backed texture even with ephemeral depth
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ioTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 12. Non-zero mip level
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = mipTex;
        rp.colorAttachments[0].level = 1;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 13. Stencil storeAction == Store
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        rp.stencilAttachment.texture = depthTex;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    printf("PASS: all 13 Tier-1 eligibility whitelist rejections left rasterizationRateMap == nil\n");
}

static void renderCaseA(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLRenderPipelineState> pso,
                        NSUInteger w, NSUInteger h, int vrrMode, int aluIters, uint16_t *outRGBA16) {
    madeira_vrr_set_live_mode(vrrMode);
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatRGBA16Float, 1, 1);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    uint8_t tok[256];
    int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
    if (vrrMode == MADEIRA_VRR_MODE_OFF) {
        assert(active == 0 && rp.rasterizationRateMap == nil);
    } else {
        assert(active == 1 && rp.rasterizationRateMap != nil);
    }

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    if (active) madeira_vrr_register_encoder(enc, cb, tok);

    TestUniforms u = { {(float)w, (float)h}, 0.5f, aluIters, {0, 0, 1, 1}, 0, {0, 0, 0} };
    [enc setRenderPipelineState:pso];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    madeira_vrr_after_end_encoding(enc);
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    readbackTexture(dev, q, target, 8, outRGBA16);
}

static void renderCaseB(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLRenderPipelineState> pso,
                        id<MTLDepthStencilState> dss, NSUInteger w, NSUInteger h, int vrrMode,
                        uint8_t *outBGRA8) {
    madeira_vrr_set_live_mode(vrrMode);
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatBGRA8Unorm_sRGB, 1, 1);
    id<MTLTexture> depth = makeDepthTex(dev, w, h, MTLPixelFormatDepth32Float_Stencil8);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.08, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    rp.stencilAttachment.texture = depth;
    rp.stencilAttachment.loadAction = MTLLoadActionClear;
    rp.stencilAttachment.clearStencil = 0;
    rp.stencilAttachment.storeAction = MTLStoreActionDontCare;

    uint8_t tok[256];
    int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
    if (vrrMode == MADEIRA_VRR_MODE_OFF) {
        assert(active == 0 && rp.rasterizationRateMap == nil);
    } else {
        assert(active == 1 && rp.rasterizationRateMap != nil);
    }

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    if (active) madeira_vrr_register_encoder(enc, cb, tok);

    [enc setRenderPipelineState:pso];
    [enc setDepthStencilState:dss];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];

    // Draw NEAR quad first (z=0.3), then FAR quad (z=0.7) covering a larger overlapping region.
    // Correct depth testing MUST keep the near quad visible over the far quad.
    TestUniforms nearU = { {(float)w, (float)h}, 0.3f, 8, {0.30f, 0.30f, 0.70f, 0.70f}, 1, {0, 0, 0} };
    [enc setVertexBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc setFragmentBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

    TestUniforms farU = { {(float)w, (float)h}, 0.7f, 8, {0.10f, 0.10f, 0.90f, 0.90f}, 1, {0, 0, 0} };
    [enc setVertexBytes:&farU length:sizeof(farU) atIndex:0];
    [enc setFragmentBytes:&farU length:sizeof(farU) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

    [enc endEncoding];
    madeira_vrr_after_end_encoding(enc);
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    readbackTexture(dev, q, target, 4, outBGRA8);
}

static void testMRTAndLateDontCare(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                   id<MTLRenderPipelineState> mrtPso) {
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    const NSUInteger w = 1280, h = 720;
    id<MTLTexture> c0 = makeColorTex(dev, w, h, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> c1 = makeColorTex(dev, w, h, MTLPixelFormatRGBA16Float, 1, 1);

    // Pre-fill c1 with a known sentinel (0.125, 0.25, 0.5, 1.0) so we can prove DontCare skipped resolving c1.
    {
        id<MTLCommandBuffer> initCb = [q commandBuffer];
        MTLRenderPassDescriptor *clr = [MTLRenderPassDescriptor renderPassDescriptor];
        clr.colorAttachments[0].texture = c1;
        clr.colorAttachments[0].loadAction = MTLLoadActionClear;
        clr.colorAttachments[0].clearColor = MTLClearColorMake(0.125, 0.25, 0.5, 1.0);
        clr.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> ce = [initCb renderCommandEncoderWithDescriptor:clr];
        [ce endEncoding];
        [initCb commit];
        [initCb waitUntilCompleted];
    }

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = c0;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionUnknown;
    rp.colorAttachments[1].texture = c1;
    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
    rp.colorAttachments[1].storeAction = MTLStoreActionUnknown;

    uint8_t tok[256];
    int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
    assert(active == 1 && rp.rasterizationRateMap != nil);
    assert(rp.colorAttachments[0].texture != rp.colorAttachments[1].texture);

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    madeira_vrr_register_encoder(enc, cb, tok);

    TestUniforms u = { {(float)w, (float)h}, 0.5f, 4, {0, 0, 1, 1}, 2, {0, 0, 0} };
    [enc setRenderPipelineState:mrtPso];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    // Late store actions: slot 0 -> Store, slot 1 -> DontCare
    [enc setColorStoreAction:MTLStoreActionStore atIndex:0];
    [enc setColorStoreAction:MTLStoreActionDontCare atIndex:1];
    uint8_t lateColors[8] = {
        (uint8_t)MTLStoreActionStore, (uint8_t)MTLStoreActionDontCare,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    };
    madeira_vrr_note_store_actions(enc, lateColors, 0xff);

    [enc endEncoding];
    madeira_vrr_after_end_encoding(enc);
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    uint16_t *buf0 = malloc(w * h * 8);
    uint16_t *buf1 = malloc(w * h * 8);
    readbackTexture(dev, q, c0, 8, buf0);
    readbackTexture(dev, q, c1, 8, buf1);

    // Center pixel of c0 should be ~(0.50, 0.75, 0.30)
    size_t mid = (h / 2 * w + w / 2) * 4;
    float r0 = halfToFloat(buf0[mid + 0]), g0 = halfToFloat(buf0[mid + 1]), b0 = halfToFloat(buf0[mid + 2]);
    assert(fabsf(r0 - 0.50f) < 0.03f && fabsf(g0 - 0.75f) < 0.03f && fabsf(b0 - 0.30f) < 0.03f);

    // Center pixel of c1 MUST remain the pre-filled sentinel (0.125, 0.25, 0.50), NOT (0.90, 0.10, 0.80)!
    float r1 = halfToFloat(buf1[mid + 0]), g1 = halfToFloat(buf1[mid + 1]), b1 = halfToFloat(buf1[mid + 2]);
    assert(fabsf(r1 - 0.125f) < 0.01f && fabsf(g1 - 0.25f) < 0.01f && fabsf(b1 - 0.50f) < 0.01f);

    free(buf0);
    free(buf1);
    printf("PASS: 2-MRT distinct shadow textures + late MTLStoreActionDontCare resolve skip verified\n");
}

static double runGpuBenchmark(id<MTLDevice> dev, id<MTLCommandQueue> q,
                              id<MTLRenderPipelineState> pso, NSUInteger w, NSUInteger h,
                              int vrrMode, int aluIters, int passesPerFrame,
                              int warmup, int frames, double *outAvgMs) {
    madeira_vrr_set_live_mode(vrrMode);
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatRGBA16Float, 1, 1);
    TestUniforms u = { {(float)w, (float)h}, 0.5f, aluIters, {0, 0, 1, 1}, 0, {0, 0, 0} };
    double *samples = malloc((size_t)frames * sizeof(double));
    double sum = 0.0;

    for (int f = 0; f < warmup + frames; f++) {
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            for (int p = 0; p < passesPerFrame; p++) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = target;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;

                uint8_t tok[256];
                int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                assert(enc != nil);
                if (active) madeira_vrr_register_encoder(enc, cb, tok);
                [enc setRenderPipelineState:pso];
                [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
                [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
                madeira_vrr_after_end_encoding(enc);
            }
            madeira_vrr_on_commit(cb);
            [cb commit];
            [cb waitUntilCompleted];
            assert(cb.status == MTLCommandBufferStatusCompleted);
            if (f >= warmup) {
                double ms = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
                samples[f - warmup] = ms;
                sum += ms;
            }
        }
    }

    qsort(samples, (size_t)frames, sizeof(double), cmpDouble);
    double median = samples[frames / 2];
    if (outAvgMs) *outAvgMs = sum / (double)frames;
    free(samples);
    return median;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        assert(dev != nil);
        printf("GPU device: %s | VRR supported: %d\n",
               dev.name.UTF8String, madeira_vrr_is_supported());
        assert(madeira_vrr_is_supported() == 1);

        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(kTestShaders) options:nil error:&err];
        if (!lib) {
            fprintf(stderr, "shader compile failed: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        id<MTLFunction> vs = [lib newFunctionWithName:@"test_vs"];
        id<MTLFunction> hdrFs = [lib newFunctionWithName:@"test_hdr_fs"];
        id<MTLFunction> quadFs = [lib newFunctionWithName:@"test_quad_fs"];
        id<MTLFunction> mrtFs = [lib newFunctionWithName:@"test_mrt_fs"];

        MTLRenderPipelineDescriptor *hdrPd = [[MTLRenderPipelineDescriptor alloc] init];
        hdrPd.vertexFunction = vs;
        hdrPd.fragmentFunction = hdrFs;
        hdrPd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        id<MTLRenderPipelineState> hdrPso = [dev newRenderPipelineStateWithDescriptor:hdrPd error:&err];
        assert(hdrPso != nil);

        MTLRenderPipelineDescriptor *quadPd = [[MTLRenderPipelineDescriptor alloc] init];
        quadPd.vertexFunction = vs;
        quadPd.fragmentFunction = quadFs;
        quadPd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        quadPd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        quadPd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        id<MTLRenderPipelineState> quadPso = [dev newRenderPipelineStateWithDescriptor:quadPd error:&err];
        assert(quadPso != nil);

        MTLDepthStencilDescriptor *dsd = [[MTLDepthStencilDescriptor alloc] init];
        dsd.depthCompareFunction = MTLCompareFunctionLess;
        dsd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dsd];

        MTLRenderPipelineDescriptor *mrtPd = [[MTLRenderPipelineDescriptor alloc] init];
        mrtPd.vertexFunction = vs;
        mrtPd.fragmentFunction = mrtFs;
        mrtPd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        mrtPd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
        id<MTLRenderPipelineState> mrtPso = [dev newRenderPipelineStateWithDescriptor:mrtPd error:&err];
        assert(mrtPso != nil);

        // 1. Whitelist rejection suite
        testWhitelistRejections(dev, q);

        // 2. Case A (RGBA16Float, depth == nil) pixel accuracy & spatial alignment
        const NSUInteger w = 1280, h = 720;
        uint16_t *refA = malloc(w * h * 8);
        uint16_t *p85A = malloc(w * h * 8);
        uint16_t *p75A = malloc(w * h * 8);
        renderCaseA(dev, q, hdrPso, w, h, MADEIRA_VRR_MODE_OFF, 16, refA);
        renderCaseA(dev, q, hdrPso, w, h, MADEIRA_VRR_MODE_BALANCED, 16, p85A);
        renderCaseA(dev, q, hdrPso, w, h, MADEIRA_VRR_MODE_PERFORMANCE, 16, p75A);

        int modesA[2] = {85, 75};
        uint16_t *outsA[2] = {p85A, p75A};
        for (int m = 0; m < 2; m++) {
            double maeSum = 0.0, smoothMaeSum = 0.0;
            size_t smoothCount = 0;
            double cxSum = 0.0, cySum = 0.0;
            size_t hdrCount = 0;
            for (NSUInteger y = 0; y < h; y++) {
                for (NSUInteger x = 0; x < w; x++) {
                    size_t idx = (y * w + x) * 4;
                    float rr = halfToFloat(refA[idx + 0]);
                    float rg = halfToFloat(refA[idx + 1]);
                    float rb = halfToFloat(refA[idx + 2]);
                    float tr = halfToFloat(outsA[m][idx + 0]);
                    float tg = halfToFloat(outsA[m][idx + 1]);
                    float tb = halfToFloat(outsA[m][idx + 2]);
                    double errPx = (fabs(rr - tr) + fabs(rg - tg) + fabs(rb - tb)) / 3.0;
                    maeSum += errPx;
                    // Smooth interior background away from circle & crosshair edges
                    if (rr < 1.1f && !(fabs((double)x - w * 0.25) < 16.0 && fabs((double)y - h * 0.75) < 16.0)) {
                        double dx = ((double)x / w - 0.5) * ((double)w / h);
                        double dy = ((double)y / h - 0.5);
                        if (sqrt(dx * dx + dy * dy) > 0.21) {
                            smoothMaeSum += errPx;
                            smoothCount++;
                        }
                    }
                    if (tr > 1.3f) {
                        cxSum += (double)x;
                        cySum += (double)y;
                        hdrCount++;
                    }
                }
            }
            double mae = maeSum / (double)(w * h);
            double smoothMae = smoothMaeSum / (double)smoothCount;
            double cx = cxSum / (double)hdrCount;
            double cy = cySum / (double)hdrCount;
            // Verify HDR circle center stays aligned at (640, 360) within < 1.0 px and preserves HDR > 1.6
            size_t centerIdx = (h / 2 * w + w / 2) * 4;
            float centerR = halfToFloat(outsA[m][centerIdx + 0]);
            // Verify crosshair marker at (w*0.25, h*0.75) = (320, 540) stayed aligned (no shift/crop/stretch)
            size_t crossIdx = (540 * w + 320) * 4;
            float crossR = halfToFloat(outsA[m][crossIdx + 0]);
            float crossB = halfToFloat(outsA[m][crossIdx + 2]);
            // Verify bottom-right corner (1279, 719) is ~(1.0, 1.0) (zero edge corruption)
            size_t brIdx = ((h - 1) * w + (w - 1)) * 4;
            float brR = halfToFloat(outsA[m][brIdx + 0]);
            float brG = halfToFloat(outsA[m][brIdx + 1]);

            printf("Case A RGBA16Float %d%%: MAE=%.5f smoothMAE=%.5f centerHDR_R=%.3f centroid=(%.2f,%.2f) cross=(%.2f,%.2f) cornerBR=(%.3f,%.3f)\n",
                   modesA[m], mae, smoothMae, centerR, cx, cy, crossR, crossB, brR, brG);
            assert(mae < 0.015);
            assert(smoothMae < 0.005);
            assert(centerR > 1.55f && centerR < 1.75f);
            assert(fabs(cx - 639.5) < 1.0 && fabs(cy - 359.5) < 1.0);
            assert(crossR > 0.85f && crossB > 0.75f);
            assert(brR > 0.95f && brG > 0.95f);
        }
        free(refA); free(p85A); free(p75A);

        // 3. Case B (BGRA8Unorm_sRGB + Depth32Float_Stencil8 DontCare memoryless)
        uint8_t *refB = malloc(w * h * 4);
        uint8_t *p85B = malloc(w * h * 4);
        uint8_t *p75B = malloc(w * h * 4);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_OFF, refB);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_BALANCED, p85B);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_PERFORMANCE, p75B);

        uint8_t *outsB[2] = {p85B, p75B};
        for (int m = 0; m < 2; m++) {
            double maeSum = 0.0;
            for (size_t i = 0; i < w * h * 4; i++) {
                maeSum += fabs((double)refB[i] - (double)outsB[m][i]) / 255.0;
            }
            double mae = maeSum / (double)(w * h * 4);
            // Center (640, 360) must be NEAR orange quad (R > 220, B < 130 in sRGB BGRA)
            size_t mid = (360 * w + 640) * 4;
            uint8_t midB = outsB[m][mid + 0], midR = outsB[m][mid + 2];
            // Far-only region (250, 360) must be FAR blue quad (B > 220, R < 110 in sRGB BGRA)
            size_t farP = (360 * w + 250) * 4;
            uint8_t farB = outsB[m][farP + 0], farR = outsB[m][farP + 2];
            printf("Case B BGRA8_sRGB+Depth %d%%: MAE=%.5f nearCenter(R=%u,B=%u) farSide(R=%u,B=%u)\n",
                   modesA[m], mae, midR, midB, farR, farB);
            assert(mae < 0.01);
            assert(midR > 220 && midB < 130);
            assert(farB > 220 && farR < 110);
        }
        free(refB); free(p85B); free(p75B);

        // 4. 2-MRT + late DontCare resolve skip
        testMRTAndLateDontCare(dev, q, mrtPso);

        // 5. Real Apple M2 GPU Benchmark (40 frames each at 1920x1080 heavy fragment ALU)
        const NSUInteger bw = 1920, bh = 1080;
        const int aluIters = 128;
        const int passesPerFrame = 2;
        double avg100 = 0, avg85 = 0, avg75 = 0;
        double med100 = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_OFF, aluIters, passesPerFrame, 5, 40, &avg100);
        double med85  = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_BALANCED, aluIters, passesPerFrame, 5, 40, &avg85);
        double med75  = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_PERFORMANCE, aluIters, passesPerFrame, 5, 40, &avg75);

        // Measure Resolve-only GPU cost by running a 0-ALU clear+resolve pass at 0.85x and 0.75x vs 1.00x clear-only
        double avgClr100 = 0, avgClr85 = 0, avgClr75 = 0;
        double medClr100 = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_OFF, 0, 1, 5, 40, &avgClr100);
        double medClr85  = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_BALANCED, 0, 1, 5, 40, &avgClr85);
        double medClr75  = runGpuBenchmark(dev, q, hdrPso, bw, bh, MADEIRA_VRR_MODE_PERFORMANCE, 0, 1, 5, 40, &avgClr75);
        double estResolve85 = fmax(0.0, medClr85 - medClr100 * 0.72);
        double estResolve75 = fmax(0.0, medClr75 - medClr100 * 0.56);

        double spd85 = (med100 / med85 - 1.0) * 100.0;
        double spd75 = (med100 / med75 - 1.0) * 100.0;
        double red85 = (1.0 - med85 / med100) * 100.0;
        double red75 = (1.0 - med75 / med100) * 100.0;
        printf("BENCH 1920x1080 (2 passes/frame, 128 ALU iters, 40 frames):\n");
        printf("  1.00x (Off):  median=%.3f ms avg=%.3f ms\n", med100, avg100);
        printf("  0.85x (Bal):  median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_resolve=%.3f ms/pass\n",
               med85, avg85, red85, spd85, estResolve85);
        printf("  0.75x (Perf): median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_resolve=%.3f ms/pass\n",
               med75, avg75, red75, spd75, estResolve75);

        assert(med85 < med100 * 0.90);
        assert(med75 < med85 * 0.95);
        assert(med75 < med100 * 0.75);

        madeira_vrr_reset_session();
        printf("PASS: real Apple Silicon Metal VRR GPU accuracy, depth, MRT, whitelist & speedup benchmark\n");
    }
    return 0;
}
