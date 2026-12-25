// Real Apple Silicon Metal GPU verification & benchmark for MadeiraVRR.m.
// Tests:
//   1. Case A (RGBA16Float, depth == nil): 1.00x vs 0.85x vs 0.75x alignment, HDR & pixel accuracy
//   2. Case B Tier-1 (BGRA8Unorm_sRGB, depth+stencil Depth32Float_Stencil8 DontCare memoryless): depth test & sRGB accuracy
//   3. Case B Tier-2 (BGRA8Unorm_sRGB + stored Depth32Float): nearest depth resolve accuracy (sampling + Load occlusion) & DontCare skip
//   4. 2-MRT identical-format shadow isolation + late storeAction DontCare resolve skip
//   5. Full Tier-1/Tier-2 eligibility whitelist rejection suite + per-reason skip telemetry counters
//   6. Zero-lock fastpaths: cached MADEIRA_VRR env, saw_present commit fastpath, 1-in-16 sleep probe & immediate wake
//   7. 40-frame real Apple M2 GPU benchmarks (Case A + Tier-2 Color+Depth32Float Store including both resolve passes)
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
#include <time.h>
#include <unistd.h>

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
    "}\n"
    "\n"
    "fragment float test_depth_sample_fs(\n"
    "    VOut in [[stage_in]],\n"
    "    depth2d<float, access::sample> depthTex [[texture(0)]]) {\n"
    "    constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
    "    return depthTex.sample(sNear, in.uv);\n"
    "}\n"
    "\n"
    "fragment float4 test_solid_fs(VOut in [[stage_in]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    (void)in;\n"
    "    return u.depthVal == 0.5f ? float4(0, 2, 0, 1) : float4(2, 0, u.depthVal, 1);\n"
    "}\n"
    "fragment float4 test_overlay_fs(VOut in [[stage_in]], constant TestUniforms &u [[buffer(0)]]) {\n"
    "    (void)in;\n"
    "    (void)u;\n"
    "    return float4(0.10f, 0.95f, 0.15f, 1.0f);\n"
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

static id<MTLTexture> makeSampleableDepthTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h, MTLPixelFormat fmt) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (fmt == MTLPixelFormatDepth32Float_Stencil8) td.usage |= MTLTextureUsagePixelFormatView;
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

static void sampleDepthToFloatBuf(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                  id<MTLRenderPipelineState> depthSamplePso,
                                  id<MTLTexture> depthTex, float *dst) {
    NSUInteger w = depthTex.width, h = depthTex.height;
    id<MTLTexture> r32 = makeColorTex(dev, w, h, MTLPixelFormatR32Float, 1, 1);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = r32;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    TestUniforms u = { {(float)w, (float)h}, 0.0f, 0, {0, 0, 1, 1}, 0, {0, 0, 0} };
    [enc setRenderPipelineState:depthSamplePso];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentTexture:depthTex atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    readbackTexture(dev, q, r32, sizeof(float), dst);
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
    id<MTLTexture> depth32Tex = makeSampleableDepthTex(dev, 1280, 720, MTLPixelFormatDepth32Float);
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
    // 4. Load must not intercept sRGB UI.
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA8Unorm_sRGB, 1, 1);
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 5. Unsupported stored format (Depth16)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = makeDepthTex(dev, 1280, 720, MTLPixelFormatDepth16Unorm);
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 6. Unknown also needs a supported stored format.
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = makeDepthTex(dev, 1280, 720, MTLPixelFormatDepth16Unorm);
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
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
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
    // 13. Separate stencil storage cannot be redirected to a combined shadow.
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        rp.stencilAttachment.texture = makeDepthTex(dev, 1280, 720, MTLPixelFormatStencil8);
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 14. The combined stencil must refer to the same subresource.
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = depthTex;
        rp.stencilAttachment.slice = 1;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 15. Depth32Float with loadAction == Load + storeAction == Store MUST be rejected (dp_load)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depth32Tex;
        rp.depthAttachment.loadAction = MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }
    // 16. Depth32Float with Store + separate stencil attachment MUST be rejected (stencil)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ldr1280;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.depthAttachment.texture = depth32Tex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.stencilAttachment.texture = depthTex;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        assert(rp.rasterizationRateMap == nil);
    }

    // Verify all 10 atomic skip-reason buckets populated accurately
    MadeiraVRRStats st;
    madeira_vrr_get_stats(&st);
    uint64_t bucketSum = 0;
    for (int i = 0; i < MADEIRA_VRR_SKIP_COUNT; i++) {
        assert(st.skip_counts[i] > 0);
        bucketSum += st.skip_counts[i];
    }
    assert(bucketSum == st.total_skipped && st.total_skipped == 17);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_MRT] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_SMALL] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_IOSURF] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_LOAD] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_SDR_NODP] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_DP_STORE] == 2); // tests 5 & 6 (Depth16 Store/Unknown)
    assert(st.skip_counts[MADEIRA_VRR_SKIP_DP_LOAD] == 1);
    assert(st.skip_counts[MADEIRA_VRR_SKIP_STENCIL] == 3);  // tests 13, 14, 16
    assert(st.skip_counts[MADEIRA_VRR_SKIP_MSAA] == 2);     // tests 1 & 2
    assert(st.skip_counts[MADEIRA_VRR_SKIP_OTHER] == 4);    // tests 3(x2), 8, 12
    printf("PASS: all 16 Tier-1/Tier-2 whitelist rejections + all 10 atomic skip-reason buckets verified\n");
}

static double fakeBusy;
static uint64_t fakeBuffers;
static BOOL fakeSymbols = YES;
static int fakeRequest;

BOOL madeira_vrr_test_read_meter(double *busy, uint64_t *buffers) {
    *busy = fakeBusy;
    *buffers = fakeBuffers;
    return fakeSymbols;
}

void madeira_fg_set_vrr_gpu_meter(int enabled) {
    fakeRequest = enabled;
}

static void testStderrError(id<MTLDevice> device) {
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.renderTargetWidth = 800;
    rp.renderTargetHeight = 600;

    // The parent sends stderr to a log file. Keep that descriptor open while
    // making the stderr FILE record a genuine Darwin write error.
    int logfd = dup(STDERR_FILENO);
    assert(logfd >= 0);
    setbuf(stderr, NULL);
    assert(close(STDERR_FILENO) == 0);
    assert(fputs("write to closed stderr\n", stderr) == EOF);
    assert(ferror(stderr));
    assert(dup2(logfd, STDERR_FILENO) == STDERR_FILENO);
    assert(close(logfd) == 0);
    assert(setvbuf(stderr, NULL, _IOLBF, 0) == 0);
    assert(ferror(stderr));
    // The bytes can reach disk with line buffering even when fprintf reports
    // the outstanding error. The parent checks the bytes for every stage.
    fprintf(stderr, "[stderr-test] line-buffered %d\n", 133);
    setbuf(stderr, NULL);
    assert(ferror(stderr));
    assert(fprintf(stderr, "[stderr-test] lost %d\n", 133) == -1);

    // Call the real VRR log paths with stderr's error still set.
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    setenv("MADEIRA_VRR_DIAG", "1", 1);
    madeira_vrr_begin_diagnostics();
    uint8_t token[256];
    assert(!madeira_vrr_prepare_render_pass(cb, rp, token, sizeof(token)));
    madeira_vrr_on_present(cb);
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    MadeiraVRRMeterTest meter;
    madeira_vrr_test_step(now.tv_sec + now.tv_nsec * 1e-9 + 6.0, &meter);
    madeira_vrr_reset_session();
    unsetenv("MADEIRA_VRR_DIAG");
    assert(ferror(stderr));

    clearerr(stderr);
    assert(!ferror(stderr));
    assert(fprintf(stderr, "[stderr-test] recovered %d\n", 133) > 0);
}

static void testMeterWindows(void) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_AUTO);
    MadeiraVRRMeterTest meter;
    double now = 100.0;
    for (unsigned frame = 0; frame < 120; frame++) {
        now += 0.05;
        fakeBusy += frame < 60 ? 0.008 : 0.045;
        fakeBuffers++;
        madeira_vrr_test_step(now, &meter);
        assert(fakeRequest == 1);
    }
    assert(meter.sleeping && meter.valid && meter.ema > 85.0);
    const int modes[] = {3, 2, 1};
    for (unsigned i = 0; i < sizeof(modes) / sizeof(modes[0]); i++) {
        madeira_vrr_set_live_mode(modes[i]);
        madeira_vrr_test_step(now += 0.1, &meter);
        assert(!meter.valid && meter.ema < 0.0 && meter.request);
        if (modes[i] == MADEIRA_VRR_MODE_AUTO) assert(!meter.sleeping);
        fakeBusy += 0.08;
        fakeBuffers++;
        madeira_vrr_test_step(now += 0.25, &meter);
        assert(meter.valid && fabs(meter.ema - 32.0) < 0.02 && meter.ema == meter.raw);
    }
    madeira_vrr_test_step(now += 2.25, &meter);
    assert(!meter.valid && !strcmp(meter.reason, "stale"));
    fakeBusy = 0;
    fakeBuffers = 0;
    madeira_vrr_test_step(now += 0.25, &meter);
    assert(!meter.valid && !strcmp(meter.reason, "counter_reset"));
    fakeBusy = 0.2;
    fakeBuffers = 1;
    madeira_vrr_test_step(now += 0.25, &meter);
    assert(meter.valid && fabs(meter.ema - 80.0) < 0.02);
    madeira_vrr_test_step(now -= 1.0, &meter);
    assert(!meter.valid && !strcmp(meter.reason, "clock_reset"));
    fakeSymbols = NO;
    madeira_vrr_test_step(now += 0.25, &meter);
    assert(!meter.valid && !meter.symbols && !strcmp(meter.reason, "symbols"));
    madeira_vrr_reset_session();
    assert(fakeRequest == 0);
    madeira_vrr_test_step(now += 0.25, &meter);
    assert(!meter.request && !meter.valid && meter.ema < 0.0);
    fakeSymbols = YES;
    printf("PASS: GPU meter through sleep, live transitions, stale/reset/missing symbols, and session reset\n");
}

static void testDiagnosticCapture(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_OFF);
    setenv("MADEIRA_VRR_DIAG", "1", 1);
    madeira_vrr_begin_diagnostics();
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> ldr = makeColorTex(dev, 128, 128, MTLPixelFormatBGRA8Unorm, 1, 1);
    rp.colorAttachments[0].texture = ldr;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
    uint8_t token[256];
    // Repeat exactly the same descriptor within the same frame.
    for (unsigned i = 0; i < 39; i++)
        assert(!madeira_vrr_prepare_render_pass(cb, rp, token, sizeof(token)));
    madeira_vrr_on_present(cb);
    assert(rp.colorAttachments[0].texture == ldr);
    assert(rp.colorAttachments[0].loadAction == MTLLoadActionLoad);
    assert(rp.colorAttachments[0].storeAction == MTLStoreActionDontCare);
    for (unsigned i = 0; i < 1025; i++)
        assert(!madeira_vrr_prepare_render_pass(cb, rp, token, sizeof(token)));
    madeira_vrr_on_present(cb);
    rp.colorAttachments[0].texture = nil;
    rp.renderTargetWidth = 800;
    rp.renderTargetHeight = 600;
    assert(!madeira_vrr_prepare_render_pass(cb, rp, token, sizeof(token)));
    madeira_vrr_on_present(cb);
    MadeiraVRRStats stats;
    madeira_vrr_get_stats(&stats);
    assert(stats.total_skipped == 0 && stats.total_passes == 0);
    unsetenv("MADEIRA_VRR_DIAG");
    madeira_vrr_reset_session();
}

static void testDiagnosticDuration(id<MTLCommandQueue> q) {
    const char *settings[] = {NULL, "", "0", "-5", "180s", "999999999999x", "180", "2", "999999999999999999999"};
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.renderTargetHeight = 600;
    uint8_t token[256];
    for (unsigned i = 0; i < sizeof(settings) / sizeof(settings[0]); i++) {
        madeira_vrr_reset_session();
        if (settings[i]) setenv("MADEIRA_VRR_DIAG", settings[i], 1);
        else unsetenv("MADEIRA_VRR_DIAG");
        madeira_vrr_begin_diagnostics();
        // Distinct sequences exercise the larger bounded table over a simulated startup.
        unsigned frames = settings[i] && !strcmp(settings[i], "180") ? 128 : 1;
        for (unsigned frame = 0; frame < frames; frame++) {
            rp.renderTargetWidth = 800 + frame;
            assert(!madeira_vrr_prepare_render_pass(cb, rp, token, sizeof(token)));
            madeira_vrr_on_present(cb);
        }
    }
    unsetenv("MADEIRA_VRR_DIAG");
    madeira_vrr_reset_session();
}

static void testDiagnosticDedup(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_OFF);
    setenv("MADEIRA_VRR_DIAG", "1", 1);
    madeira_vrr_begin_diagnostics();
    id<MTLCommandBuffer> cb = [q commandBuffer];
    NSMutableSet *alive = [NSMutableSet set];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].level = 1;
    uint8_t tok[256];
    for (unsigned i = 0; i < 600; ++i) {
        id<MTLTexture> tex = makeColorTex(dev, 32, 32, MTLPixelFormatRGBA8Unorm, 1, 2);
        [alive addObject:tex];
        rp.colorAttachments[0].texture = tex;
        assert(!madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)));
    }
    assert(alive.count == 600);
    madeira_vrr_on_present(cb);
    unsetenv("MADEIRA_VRR_DIAG");
    madeira_vrr_reset_session();
}

static MTLRenderPassDescriptor *phase2Pass(id<MTLTexture> color, id<MTLTexture> depth, MTLLoadAction load) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = load;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(2, 0, 0.75, 1);
    if (depth) {
        rp.depthAttachment.texture = depth;
        rp.depthAttachment.loadAction = load;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = 1;
        if (depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            rp.stencilAttachment.texture = depth;
            rp.stencilAttachment.loadAction = load;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.clearStencil = 0;
        }
    }
    return rp;
}

static id<MTLDepthStencilState> phase2State(id<MTLDevice> dev, BOOL write) {
    MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
    ds.depthCompareFunction = MTLCompareFunctionLess;
    ds.depthWriteEnabled = write;
    MTLStencilDescriptor *st = [MTLStencilDescriptor new];
    st.stencilCompareFunction = write ? MTLCompareFunctionAlways : MTLCompareFunctionEqual;
    st.depthStencilPassOperation = write ? MTLStencilOperationReplace : MTLStencilOperationKeep;
    ds.frontFaceStencil = ds.backFaceStencil = st;
    return [dev newDepthStencilStateWithDescriptor:ds];
}

static void phase2Rect(id<MTLRenderCommandEncoder> enc, float left, float right, float depth, unsigned ref) {
    TestUniforms u = {.depthVal = depth, .mode = 1, .rectNorm = {left, 0, right, 1}};
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
    [enc setStencilReferenceValue:ref];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
}

// Check every interior pixel. Ignore only the narrow transition bands where a
// linear color resolve legitimately mixes the two sides of a geometry edge.
static void phase2Pixels(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> color, BOOL ds) {
    BOOL packed = color.pixelFormat == MTLPixelFormatRG11B10Float;
    unsigned w = (unsigned)color.width, h = (unsigned)color.height;
    unsigned bpp = packed ? 4 : 8;
    void *pixels = malloc(w * h * bpp);
    readbackTexture(dev, q, color, bpp, pixels);
    for (unsigned y = 0; y < h; y++) for (unsigned x = 0; x < w; x++) {
        if (x % (w/4) < 4 || x % (w/4) >= w/4 - 4) continue;
        unsigned i = y * w + x;
        unsigned strip = x / (w/4);
        BOOL green = ds ? strip == 1 : strip < 3;
        float blue = green ? 0 : ((ds && strip == 0) ? 0.25f : 0.75f);
        if (packed) {
            // R/G have 6 mantissa bits, B has 5; same exponent bias as half.
            uint32_t c = ((uint32_t *)pixels)[i];
            assert(halfToFloat((c & 2047) << 4) == (green ? 0 : 2));
            assert(halfToFloat(((c >> 11) & 2047) << 4) == (green ? 2 : 0));
            assert(halfToFloat((c >> 22) << 5) == blue);
        } else {
            uint16_t *c = (uint16_t *)pixels + i * 4;
            assert(halfToFloat(c[0]) == (green ? 0 : 2) && halfToFloat(c[1]) == (green ? 2 : 0));
            assert(halfToFloat(c[2]) == blue && halfToFloat(c[3]) == 1);
        }
    }
    free(pixels);
}

static void checkDepthStencil(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> ds,
                              const float expectedD[4], const uint8_t expectedS[4]) {
    NSUInteger w = ds.width, h = ds.height;
    id<MTLBuffer> depth = [dev newBufferWithLength:w*h*4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> stencil = [dev newBufferWithLength:w*h options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (unsigned i = 0; i < 2; ++i) {
        NSUInteger stride = i ? w : w*4;
        [blit copyFromTexture:ds sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1) toBuffer:i ? stencil : depth destinationOffset:0
        destinationBytesPerRow:stride destinationBytesPerImage:stride*h
                      options:i ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
    }
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    for (unsigned i = 0; i < 4; ++i) {
        NSUInteger p = h/2*w + w*(2*i+1)/8;
        assert(((float *)depth.contents)[p] == expectedD[i]);
        assert(((uint8_t *)stencil.contents)[p] == expectedS[i]);
    }
}

// Fail the depth seed after the color seed was really encoded on the GPU.
@interface FailSecondSeed : NSObject
@property (nonatomic, strong) id<MTLCommandBuffer> cb;
@property (nonatomic, strong) id<MTLTexture> color, depth;
@end

@implementation FailSecondSeed
- (id<MTLDevice>)device { return self.cb.device; }
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)rp {
    if (rp.depthAttachment.texture) {
        self.depth = rp.depthAttachment.texture;
        return nil;
    }
    self.color = rp.colorAttachments[0].texture;
    return [self.cb renderCommandEncoderWithDescriptor:rp];
}
@end

static void testSeedFallback(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    id<MTLTexture> color = makeColorTex(dev, 640, 360, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLTexture> depth = makeSampleableDepthTex(dev, 640, 360, MTLPixelFormatDepth32Float);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    uint8_t tok[256];
    MTLRenderPassDescriptor *mixed = phase2Pass(color, depth, MTLLoadActionLoad);
    mixed.colorAttachments[1].texture = makeColorTex(dev, 640, 360, MTLPixelFormatRGBA8Unorm, 1, 1);
    mixed.colorAttachments[1].loadAction = MTLLoadActionClear;
    mixed.colorAttachments[1].storeAction = MTLStoreActionStore;
    assert(!madeira_vrr_prepare_render_pass(cb, mixed, tok, sizeof(tok)));
    MTLRenderPassDescriptor *unreadable = phase2Pass(makeDepthTex(dev, 640, 360, MTLPixelFormatRGBA16Float),
                                                   nil, MTLLoadActionLoad);
    assert(!madeira_vrr_prepare_render_pass(cb, unreadable, tok, sizeof(tok)));
    id<MTLTexture> noView = makeColorTex(dev, 640, 360, MTLPixelFormatDepth32Float_Stencil8, 1, 1);
    assert(!madeira_vrr_prepare_render_pass(cb, phase2Pass(color, noView, MTLLoadActionLoad), tok, sizeof(tok)));
    MTLRenderPassDescriptor *base = phase2Pass(color, depth, MTLLoadActionClear);
    base.depthAttachment.clearDepth = 0.25;
    [[cb renderCommandEncoderWithDescriptor:base] endEncoding];
    MTLRenderPassDescriptor *rp = phase2Pass(color, depth, MTLLoadActionLoad);
    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    FailSecondSeed *failure = [FailSecondSeed new];
    failure.cb = cb;
    assert(!madeira_vrr_prepare_render_pass((id)failure, rp, tok, sizeof(tok)));
    assert(!rp.rasterizationRateMap && !rp.renderTargetWidth && !rp.renderTargetHeight);
    assert(rp.colorAttachments[0].texture == color && rp.depthAttachment.texture == depth);
    assert(rp.colorAttachments[0].loadAction == MTLLoadActionLoad && rp.depthAttachment.loadAction == MTLLoadActionLoad);
    for (unsigned i = 0; i < 2; ++i) {
        if (i) {
            rp = phase2Pass(color, depth, MTLLoadActionLoad);
            rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        }
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)));
        assert(failure.depth == rp.depthAttachment.texture && failure.depth.storageMode == MTLStorageModePrivate);
        assert(failure.color == rp.colorAttachments[0].texture);
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        assert(enc);
        madeira_vrr_register_encoder(enc, cb, tok);
        [enc endEncoding];
        madeira_vrr_after_end_encoding(enc);
    }
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    MadeiraVRRStats stats;
    madeira_vrr_get_stats(&stats);
    assert(stats.total_passes == 2 && stats.total_depth_resolves == 0);
    printf("PASS: mixed MRT, no ShaderRead, no PixelFormatView, failed second seed rollback, D32 Load/DontCare slot reuse\n");
}

static void testSeparatePlanes(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    id<MTLTexture> color = makeColorTex(dev, 1280, 720, MTLPixelFormatRG11B10Float, 1, 1);
    id<MTLTexture> depth = makeSampleableDepthTex(dev, 1280, 720, MTLPixelFormatDepth32Float_Stencil8);
    for (unsigned i = 0; i < 3; ++i) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *base = phase2Pass(color, depth, MTLLoadActionClear);
        base.depthAttachment.clearDepth = 0.75;
        base.stencilAttachment.clearStencil = 0xA5;
        [[cb renderCommandEncoderWithDescriptor:base] endEncoding];
        MTLRenderPassDescriptor *rp = phase2Pass(color, depth, MTLLoadActionClear);
        rp.depthAttachment.clearDepth = 0.25;
        rp.stencilAttachment.clearStencil = 0x5A;
        if (i == 0) rp.stencilAttachment.texture = nil;
        if (i == 1) rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        if (i == 2) rp.depthAttachment.storeAction = rp.stencilAttachment.storeAction = MTLStoreActionUnknown;
        uint8_t tok[256];
        assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)));
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        assert(enc);
        madeira_vrr_register_encoder(enc, cb, tok);
        if (i == 2) {
            [enc setDepthStoreAction:MTLStoreActionDontCare];
            [enc setStencilStoreAction:MTLStoreActionStore];
            madeira_vrr_note_store_actions(enc, NULL, MTLStoreActionDontCare);
        }
        [enc endEncoding];
        madeira_vrr_after_end_encoding(enc);
        madeira_vrr_on_commit(cb);
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        float d = i == 2 ? 0.75f : 0.25f;
        uint8_t s = i == 2 ? 0x5A : 0xA5;
        checkDepthStencil(dev, q, depth, (float[]){d,d,d,d}, (uint8_t[]){s,s,s,s});
    }
    MadeiraVRRStats stats;
    madeira_vrr_get_stats(&stats);
    assert(stats.total_depth_resolves == 2);
    printf("PASS: D32S8 depth-only (nil or discarded stencil), late depth DontCare preserves stencil resolve\n");
}

static void testPhase2Pixels(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLLibrary> lib,
                             MTLPixelFormat fmt, BOOL ds, BOOL seed, BOOL discard) {
    madeira_vrr_reset_session();
    setenv("MADEIRA_VRR_LOAD_PASS", "0", 1);
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    unsigned w = fmt == MTLPixelFormatRG11B10Float ? 1280 : 640, h = w * 9 / 16;
    id<MTLTexture> color = makeColorTex(dev, w, h, fmt, 1, 1);
    id<MTLTexture> depth = ds ? makeSampleableDepthTex(dev, w, h, MTLPixelFormatDepth32Float_Stencil8) : nil;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"test_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"test_solid_fs"];
    pd.colorAttachments[0].pixelFormat = fmt;
    if (ds) pd.depthAttachmentPixelFormat = pd.stencilAttachmentPixelFormat = depth.pixelFormat;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:nil];
    assert(pso);
    uint8_t tok[256];
    MTLRenderPassDescriptor *load = phase2Pass(color, depth, MTLLoadActionLoad);
    assert(!madeira_vrr_prepare_render_pass(cb, load, tok, sizeof(tok)));
    assert(load.colorAttachments[0].texture == color && load.depthAttachment.texture == depth && !load.rasterizationRateMap);
    for (unsigned i = 0; i < 2; ++i) {
        BOOL scale = (i == 1) == seed;
        MTLRenderPassDescriptor *rp = i ? load : phase2Pass(color, depth, MTLLoadActionClear);
        if (i && seed) {
            unsetenv("MADEIRA_VRR_LOAD_PASS");
            madeira_vrr_refresh_launch_mode();
        }
        if (i && discard) rp.depthAttachment.storeAction = rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        if (scale) {
            assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)));
            assert(rp.rasterizationRateMap && rp.colorAttachments[0].texture.width < w && madeira_vrr_active_rate_pct() == 75);
            if (ds) {
                assert(rp.depthAttachment.texture == rp.stencilAttachment.texture && rp.depthAttachment.texture != depth);
                assert(rp.depthAttachment.texture.storageMode == MTLStorageModePrivate);
                assert(rp.depthAttachment.texture.usage & MTLTextureUsagePixelFormatView);
            }
        }
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        assert(enc);
        if (scale) madeira_vrr_register_encoder(enc, cb, tok);
        [enc setRenderPipelineState:pso];
        [enc setViewport:(MTLViewport){0, 0, w, h, 0, 1}];
        if (ds) [enc setDepthStencilState:phase2State(dev, i == 0)];
        if (i == 0 && ds) {
            phase2Rect(enc, 0, 0.25f, 0.25f, 0x5A);  // depth fails
            phase2Rect(enc, 0.25f, 0.5f, 0.75f, 0x5A); // both pass
            phase2Rect(enc, 0.5f, 0.75f, 0.75f, 0xA5); // stencil fails
            phase2Rect(enc, 0.75f, 1, 0.75f, 0x5A); // outside overlay
        } else if (i) phase2Rect(enc, 0, 0.75f, 0.5f, 0x5A);
        [enc endEncoding];
        if (scale) madeira_vrr_after_end_encoding(enc);
    }
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    MadeiraVRRStats stats;
    madeira_vrr_get_stats(&stats);
    assert(stats.total_passes == 1 && stats.total_depth_resolves == (ds && !discard));
    phase2Pixels(dev, q, color, ds);
    if (ds && !discard) checkDepthStencil(dev, q, depth, (float[]){0.25f,0.75f,0.75f,0.75f},
                                         (uint8_t[]){0x5A,0x5A,0xA5,0x5A});
    struct timespec now;
    assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    MadeiraVRRMeterTest meter;
    madeira_vrr_test_step(now.tv_sec + 7, &meter);
    printf("PASS: 75%% VRR %ux%u fmt=%lu D32S8=%d seed=%d discard=%d HDR pixels + overlay mask\n",
           w, h, (unsigned long)fmt, ds, seed, discard);
    unsetenv("MADEIRA_VRR_LOAD_PASS");
    madeira_vrr_reset_session();
}

static void testFastpathsAndSleepProbe(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    // 1. Cached MADEIRA_VRR env parsing (re-read on reset_session / set_live_mode)
    setenv("MADEIRA_VRR", "2", 1);
    madeira_vrr_reset_session();
    MadeiraVRRHUDStatus hud = {0};
    madeira_vrr_hud_status(&hud);
    assert(hud.mode == MADEIRA_VRR_MODE_BALANCED);

    // Mutating env mid-session must NOT re-parse until reset_session / set_live_mode
    setenv("MADEIRA_VRR", "3", 1);
    madeira_vrr_hud_status(&hud);
    assert(hud.mode == MADEIRA_VRR_MODE_BALANCED);

    // set_live_mode(-1) invalidates env cache and re-reads MADEIRA_VRR
    madeira_vrr_set_live_mode(-1);
    madeira_vrr_hud_status(&hud);
    assert(hud.mode == MADEIRA_VRR_MODE_PERFORMANCE);

    madeira_vrr_set_live_mode(0);
    assert(madeira_vrr_refresh_launch_mode() == MADEIRA_VRR_MODE_OFF);
    madeira_vrr_reset_session();
    assert(madeira_vrr_refresh_launch_mode() == MADEIRA_VRR_MODE_PERFORMANCE);

    unsetenv("MADEIRA_VRR");
    madeira_vrr_reset_session();
    madeira_vrr_hud_status(&hud);
    assert(hud.mode == MADEIRA_VRR_MODE_OFF);

    // 2. Smart Auto 1-in-16 sleep probe fastpath & immediate wake + saw_present on_commit fastpath
    id<MTLTexture> ldr = makeColorTex(dev, 1280, 720, MTLPixelFormatBGRA8Unorm, 1, 1);
    id<MTLTexture> hdr = makeColorTex(dev, 1280, 720, MTLPixelFormatRGBA16Float, 1, 1);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    uint8_t tok[256];

    madeira_vrr_reset_session();
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_AUTO);
    for (int f = 0; f < MADEIRA_VRR_IDLE_FRAMES; f++) {
        madeira_vrr_on_present(cb);
    }
    MadeiraVRRStats st;
    madeira_vrr_get_stats(&st);
    assert(st.sleeping == 1 && st.saw_present == 1 && st.present_frames == MADEIRA_VRR_IDLE_FRAMES);

    setenv("MADEIRA_VRR_DIAG", "1", 1);
    madeira_vrr_begin_diagnostics();
    unsetenv("MADEIRA_VRR_DIAG");

    // Zero-lock on_commit fastpath with active==0 && saw_present==1
    madeira_vrr_on_commit(cb);

    // Across 16 consecutive sleeping frames, EXACTLY 1 frame probes descriptors and 15 skip immediately
    int probedFrames = 0;
    for (int f = 0; f < MADEIRA_VRR_SLEEP_PROBE_INTERVAL; f++) {
        MadeiraVRRStats before, after;
        madeira_vrr_get_stats(&before);
        for (int p = 0; p < 4; p++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = ldr;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            assert(madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok)) == 0);
        }
        madeira_vrr_get_stats(&after);
        uint64_t delta = after.total_skipped - before.total_skipped;
        if (delta > 0) {
            assert(delta == 4);
            assert(after.skip_counts[MADEIRA_VRR_SKIP_SDR_NODP] - before.skip_counts[MADEIRA_VRR_SKIP_SDR_NODP] == 4);
            probedFrames++;
        }
        madeira_vrr_on_present(cb);
    }
    assert(probedFrames == 1);
    madeira_vrr_get_stats(&st);
    assert(st.sleeping == 1);

    // Advance to the next probe frame and present an eligible HDR pass -> must wake immediately!
    while ((st.present_frames & (uint64_t)(MADEIRA_VRR_SLEEP_PROBE_INTERVAL - 1)) != 0) {
        madeira_vrr_on_present(cb);
        madeira_vrr_get_stats(&st);
    }
    MTLRenderPassDescriptor *wakeRp = [MTLRenderPassDescriptor renderPassDescriptor];
    wakeRp.colorAttachments[0].texture = hdr;
    wakeRp.colorAttachments[0].loadAction = MTLLoadActionClear;
    wakeRp.colorAttachments[0].storeAction = MTLStoreActionStore;
    // Wakes immediately (rate is 100% on wake frame so prepare returns 0, but sleeping clears to 0!)
    assert(madeira_vrr_prepare_render_pass(cb, wakeRp, tok, sizeof(tok)) == 0);
    madeira_vrr_get_stats(&st);
    assert(st.sleeping == 0);
    madeira_vrr_on_present(cb);
    madeira_vrr_get_stats(&st);
    assert(st.sleeping == 0);

    madeira_vrr_reset_session();
    printf("PASS: env cache, saw_present zero-lock on_commit, 1-in-16 sleep probe & immediate wake verified\n");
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

static void renderTier2DepthStore(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                  id<MTLRenderPipelineState> depth32QuadPso,
                                  id<MTLDepthStencilState> dss,
                                  id<MTLRenderPipelineState> depthSamplePso,
                                  id<MTLRenderPipelineState> overlayPso,
                                  id<MTLDepthStencilState> overlayDss,
                                  NSUInteger w, NSUInteger h, int vrrMode,
                                  uint8_t *outColorBGRA,
                                  float *outSampledDepth,
                                  uint8_t *outOccludedBGRA) {
    madeira_vrr_set_live_mode(vrrMode);
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatBGRA8Unorm_sRGB, 1, 1);
    id<MTLTexture> depth = makeSampleableDepthTex(dev, w, h, MTLPixelFormatDepth32Float);

    MadeiraVRRStats beforeStats, afterStats;
    madeira_vrr_get_stats(&beforeStats);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.08, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;

    uint8_t tok[256];
    int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
    if (vrrMode == MADEIRA_VRR_MODE_OFF) {
        assert(active == 0 && rp.rasterizationRateMap == nil && rp.depthAttachment.texture == depth);
    } else {
        assert(active == 1 && rp.rasterizationRateMap != nil && rp.depthAttachment.texture != depth);
    }

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    if (active) madeira_vrr_register_encoder(enc, cb, tok);

    [enc setRenderPipelineState:depth32QuadPso];
    [enc setDepthStencilState:dss];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];

    TestUniforms nearU = { {(float)w, (float)h}, 0.30f, 12, {0.30f, 0.30f, 0.70f, 0.70f}, 1, {0, 0, 0} };
    [enc setVertexBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc setFragmentBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

    TestUniforms farU = { {(float)w, (float)h}, 0.70f, 12, {0.10f, 0.10f, 0.90f, 0.90f}, 1, {0, 0, 0} };
    [enc setVertexBytes:&farU length:sizeof(farU) atIndex:0];
    [enc setFragmentBytes:&farU length:sizeof(farU) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

    [enc endEncoding];
    madeira_vrr_after_end_encoding(enc);
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    madeira_vrr_get_stats(&afterStats);
    if (vrrMode == MADEIRA_VRR_MODE_OFF) {
        assert(afterStats.total_depth_resolves == beforeStats.total_depth_resolves);
    } else {
        assert(afterStats.total_depth_resolves == beforeStats.total_depth_resolves + 1);
    }

    readbackTexture(dev, q, target, 4, outColorBGRA);
    // (a) Sample resolved origDepth in a subsequent fragment pass (simulating Unity SSAO/fog)
    sampleDepthToFloatBuf(dev, q, depthSamplePso, depth, outSampledDepth);

    // (b) Bind resolved origDepth with MTLLoadActionLoad in a follow-up depth-tested pass
    //     (simulating transparent/HUD occlusion at z=0.50 between near=0.30 and far=0.70)
    id<MTLCommandBuffer> cb2 = [q commandBuffer];
    MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
    rp2.colorAttachments[0].texture = target;
    rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp2.depthAttachment.texture = depth;
    rp2.depthAttachment.loadAction = MTLLoadActionLoad;
    rp2.depthAttachment.storeAction = MTLStoreActionDontCare;

    uint8_t tok2[256];
    // Load pass MUST be skipped by VRR cleanly
    assert(madeira_vrr_prepare_render_pass(cb2, rp2, tok2, sizeof(tok2)) == 0);
    assert(rp2.rasterizationRateMap == nil);

    id<MTLRenderCommandEncoder> enc2 = [cb2 renderCommandEncoderWithDescriptor:rp2];
    assert(enc2 != nil);
    [enc2 setRenderPipelineState:overlayPso];
    [enc2 setDepthStencilState:overlayDss];
    [enc2 setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
    TestUniforms ovU = { {(float)w, (float)h}, 0.50f, 0, {0.20f, 0.20f, 0.80f, 0.80f}, 1, {0, 0, 0} };
    [enc2 setVertexBytes:&ovU length:sizeof(ovU) atIndex:0];
    [enc2 setFragmentBytes:&ovU length:sizeof(ovU) atIndex:0];
    [enc2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    [enc2 endEncoding];
    madeira_vrr_on_commit(cb2);
    [cb2 commit];
    [cb2 waitUntilCompleted];
    assert(cb2.status == MTLCommandBufferStatusCompleted);

    readbackTexture(dev, q, target, 4, outOccludedBGRA);
}

static void testTier2DepthDontCareSkipAndCommitFallback(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                                        id<MTLRenderPipelineState> depth32QuadPso,
                                                        id<MTLDepthStencilState> dss,
                                                        id<MTLRenderPipelineState> depthSamplePso) {
    madeira_vrr_set_live_mode(MADEIRA_VRR_MODE_PERFORMANCE);
    const NSUInteger w = 1280, h = 720;
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatBGRA8Unorm_sRGB, 1, 1);
    id<MTLTexture> sentinelDepth = makeSampleableDepthTex(dev, w, h, MTLPixelFormatDepth32Float);

    // Pre-fill sentinelDepth with 0.42 so we can prove DontCare skipped resolving depth.
    {
        id<MTLCommandBuffer> initCb = [q commandBuffer];
        MTLRenderPassDescriptor *clr = [MTLRenderPassDescriptor renderPassDescriptor];
        clr.depthAttachment.texture = sentinelDepth;
        clr.depthAttachment.loadAction = MTLLoadActionClear;
        clr.depthAttachment.clearDepth = 0.42;
        clr.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> ce = [initCb renderCommandEncoderWithDescriptor:clr];
        [ce endEncoding];
        [initCb commit];
        [initCb waitUntilCompleted];
        assert(initCb.status == MTLCommandBufferStatusCompleted);
    }

    MadeiraVRRStats beforeStats, afterStats;
    madeira_vrr_get_stats(&beforeStats);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.08, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionUnknown;
    rp.depthAttachment.texture = sentinelDepth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionUnknown;

    uint8_t tok[256];
    int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
    assert(active == 1 && rp.rasterizationRateMap != nil && rp.depthAttachment.texture != sentinelDepth);

    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    assert(enc != nil);
    madeira_vrr_register_encoder(enc, cb, tok);

    [enc setRenderPipelineState:depth32QuadPso];
    [enc setDepthStencilState:dss];
    [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
    TestUniforms nearU = { {(float)w, (float)h}, 0.30f, 4, {0.30f, 0.30f, 0.70f, 0.70f}, 1, {0, 0, 0} };
    [enc setVertexBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc setFragmentBytes:&nearU length:sizeof(nearU) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];

    [enc setColorStoreAction:MTLStoreActionStore atIndex:0];
    [enc setDepthStoreAction:MTLStoreActionDontCare];
    uint8_t lateColors[8] = { (uint8_t)MTLStoreActionStore, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    madeira_vrr_note_store_actions(enc, lateColors, (uint8_t)MTLStoreActionDontCare);

    [enc endEncoding];
    madeira_vrr_after_end_encoding(enc);
    madeira_vrr_on_commit(cb);
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    madeira_vrr_get_stats(&afterStats);
    assert(afterStats.total_depth_resolves == beforeStats.total_depth_resolves);

    float *depthBuf = malloc(w * h * sizeof(float));
    sampleDepthToFloatBuf(dev, q, depthSamplePso, sentinelDepth, depthBuf);
    float centerD = depthBuf[(h / 2) * w + (w / 2)];
    assert(fabsf(centerD - 0.42f) < 1e-4f);
    free(depthBuf);

    // Also test on_commit fallback slot release when after_end_encoding is skipped
    {
        id<MTLCommandBuffer> cb3 = [q commandBuffer];
        MTLRenderPassDescriptor *rp3 = [MTLRenderPassDescriptor renderPassDescriptor];
        rp3.colorAttachments[0].texture = target;
        rp3.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp3.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp3.depthAttachment.texture = sentinelDepth;
        rp3.depthAttachment.loadAction = MTLLoadActionClear;
        rp3.depthAttachment.storeAction = MTLStoreActionStore;
        uint8_t tok3[256];
        int act3 = madeira_vrr_prepare_render_pass(cb3, rp3, tok3, sizeof(tok3));
        assert(act3 == 1);
        id<MTLRenderCommandEncoder> enc3 = [cb3 renderCommandEncoderWithDescriptor:rp3];
        assert(enc3 != nil);
        madeira_vrr_register_encoder(enc3, cb3, tok3);
        [enc3 endEncoding];
        // Intentionally skip madeira_vrr_after_end_encoding(enc3); on_commit must release both slots
        madeira_vrr_on_commit(cb3);
        [cb3 commit];
        [cb3 waitUntilCompleted];
        assert(cb3.status == MTLCommandBufferStatusCompleted);
    }

    printf("PASS: Tier-2 late depth_action=DontCare skip + on_commit private-depth slot fallback verified\n");
}

static double runTier2GpuBenchmark(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                   id<MTLRenderPipelineState> depth32QuadPso,
                                   id<MTLDepthStencilState> dss,
                                   NSUInteger w, NSUInteger h,
                                   int vrrMode, int aluIters, int passesPerFrame,
                                   int warmup, int frames, double *outAvgMs) {
    madeira_vrr_set_live_mode(vrrMode);
    id<MTLTexture> target = makeColorTex(dev, w, h, MTLPixelFormatBGRA8Unorm_sRGB, 1, 1);
    id<MTLTexture> depth = makeSampleableDepthTex(dev, w, h, MTLPixelFormatDepth32Float);
    TestUniforms u = { {(float)w, (float)h}, 0.35f, aluIters, {0.0f, 0.0f, 1.0f, 1.0f}, 1, {0, 0, 0} };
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
                rp.depthAttachment.texture = depth;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = 1.0;
                rp.depthAttachment.storeAction = MTLStoreActionStore;

                uint8_t tok[256];
                int active = madeira_vrr_prepare_render_pass(cb, rp, tok, sizeof(tok));
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
                assert(enc != nil);
                if (active) madeira_vrr_register_encoder(enc, cb, tok);
                [enc setRenderPipelineState:depth32QuadPso];
                [enc setDepthStencilState:dss];
                [enc setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0.0, 1.0}];
                [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        assert(dev != nil);
        if (argc == 2 && !strcmp(argv[1], "--stderr-regression")) {
            testStderrError(dev);
            return 0;
        }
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
        id<MTLFunction> depthSampleFs = [lib newFunctionWithName:@"test_depth_sample_fs"];
        id<MTLFunction> overlayFs = [lib newFunctionWithName:@"test_overlay_fs"];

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

        MTLRenderPipelineDescriptor *depth32QuadPd = [[MTLRenderPipelineDescriptor alloc] init];
        depth32QuadPd.vertexFunction = vs;
        depth32QuadPd.fragmentFunction = quadFs;
        depth32QuadPd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        depth32QuadPd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> depth32QuadPso = [dev newRenderPipelineStateWithDescriptor:depth32QuadPd error:&err];
        assert(depth32QuadPso != nil);

        MTLRenderPipelineDescriptor *depthSamplePd = [[MTLRenderPipelineDescriptor alloc] init];
        depthSamplePd.vertexFunction = vs;
        depthSamplePd.fragmentFunction = depthSampleFs;
        depthSamplePd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        id<MTLRenderPipelineState> depthSamplePso = [dev newRenderPipelineStateWithDescriptor:depthSamplePd error:&err];
        assert(depthSamplePso != nil);

        MTLRenderPipelineDescriptor *overlayPd = [[MTLRenderPipelineDescriptor alloc] init];
        overlayPd.vertexFunction = vs;
        overlayPd.fragmentFunction = overlayFs;
        overlayPd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        overlayPd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> overlayPso = [dev newRenderPipelineStateWithDescriptor:overlayPd error:&err];
        assert(overlayPso != nil);

        MTLDepthStencilDescriptor *dsd = [[MTLDepthStencilDescriptor alloc] init];
        dsd.depthCompareFunction = MTLCompareFunctionLess;
        dsd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dsd];

        MTLDepthStencilDescriptor *ovDsd = [[MTLDepthStencilDescriptor alloc] init];
        ovDsd.depthCompareFunction = MTLCompareFunctionLess;
        ovDsd.depthWriteEnabled = NO;
        id<MTLDepthStencilState> overlayDss = [dev newDepthStencilStateWithDescriptor:ovDsd];

        MTLRenderPipelineDescriptor *mrtPd = [[MTLRenderPipelineDescriptor alloc] init];
        mrtPd.vertexFunction = vs;
        mrtPd.fragmentFunction = mrtFs;
        mrtPd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        mrtPd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
        id<MTLRenderPipelineState> mrtPso = [dev newRenderPipelineStateWithDescriptor:mrtPd error:&err];
        assert(mrtPso != nil);

        // 1. Whitelist rejection suite + skip-reason buckets + zero-lock fastpaths & 1-in-16 sleep probe
        testWhitelistRejections(dev, q);
        testMeterWindows();
        testDiagnosticCapture(dev, q);
        testDiagnosticDuration(q);
        testFastpathsAndSleepProbe(dev, q);
        testDiagnosticDedup(dev, q);
        testSeedFallback(dev, q);
        testSeparatePlanes(dev, q);
        testPhase2Pixels(dev, q, lib, MTLPixelFormatRG11B10Float, YES, NO, NO);
        for (unsigned ds = 0; ds < 2; ++ds) {
            testPhase2Pixels(dev, q, lib, MTLPixelFormatRG11B10Float, ds, YES, NO);
            testPhase2Pixels(dev, q, lib, MTLPixelFormatRGBA16Float, ds, YES, NO);
        }
        testPhase2Pixels(dev, q, lib, MTLPixelFormatRG11B10Float, YES, YES, YES);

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

        // 3. Case B Tier-1 (BGRA8Unorm_sRGB + Depth32Float_Stencil8 DontCare memoryless)
        madeira_vrr_reset_session();
        uint8_t *refB = malloc(w * h * 4);
        uint8_t *p85B = malloc(w * h * 4);
        uint8_t *p75B = malloc(w * h * 4);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_OFF, refB);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_BALANCED, p85B);
        renderCaseB(dev, q, quadPso, dss, w, h, MADEIRA_VRR_MODE_PERFORMANCE, p75B);
        MadeiraVRRStats stB;
        madeira_vrr_get_stats(&stB);
        assert(stB.total_depth_resolves == 0);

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
            printf("Case B Tier-1 BGRA8_sRGB+DepthDontCare %d%%: MAE=%.5f nearCenter(R=%u,B=%u) farSide(R=%u,B=%u)\n",
                   modesA[m], mae, midR, midB, farR, farB);
            assert(mae < 0.01);
            assert(midR > 220 && midB < 130);
            assert(farB > 220 && farR < 110);
        }
        free(refB); free(p85B); free(p75B);

        // 4. Case B Tier-2 (BGRA8Unorm_sRGB + stored Depth32Float: nearest depth resolve + sampling + Load occlusion)
        madeira_vrr_reset_session();
        uint8_t *refT2Col = malloc(w * h * 4), *p85T2Col = malloc(w * h * 4), *p75T2Col = malloc(w * h * 4);
        float *refT2Dep = malloc(w * h * sizeof(float)), *p85T2Dep = malloc(w * h * sizeof(float)), *p75T2Dep = malloc(w * h * sizeof(float));
        uint8_t *refT2Occ = malloc(w * h * 4), *p85T2Occ = malloc(w * h * 4), *p75T2Occ = malloc(w * h * 4);

        renderTier2DepthStore(dev, q, depth32QuadPso, dss, depthSamplePso, overlayPso, overlayDss,
                              w, h, MADEIRA_VRR_MODE_OFF, refT2Col, refT2Dep, refT2Occ);
        renderTier2DepthStore(dev, q, depth32QuadPso, dss, depthSamplePso, overlayPso, overlayDss,
                              w, h, MADEIRA_VRR_MODE_BALANCED, p85T2Col, p85T2Dep, p85T2Occ);
        renderTier2DepthStore(dev, q, depth32QuadPso, dss, depthSamplePso, overlayPso, overlayDss,
                              w, h, MADEIRA_VRR_MODE_PERFORMANCE, p75T2Col, p75T2Dep, p75T2Occ);

        uint8_t *t2Cols[2] = {p85T2Col, p75T2Col};
        float *t2Deps[2] = {p85T2Dep, p75T2Dep};
        uint8_t *t2Occs[2] = {p85T2Occ, p75T2Occ};
        for (int m = 0; m < 2; m++) {
            double colMaeSum = 0.0, depMaeSum = 0.0;
            size_t badDepthCount = 0;
            for (size_t i = 0; i < w * h * 4; i++) {
                colMaeSum += fabs((double)refT2Col[i] - (double)t2Cols[m][i]) / 255.0;
            }
            for (size_t i = 0; i < w * h; i++) {
                float d = t2Deps[m][i];
                assert(isfinite(d));
                // Nearest sampling MUST NEVER interpolate intermediate ghost depth values across edges
                if (!(fabsf(d - 0.30f) < 1e-4f || fabsf(d - 0.70f) < 1e-4f || fabsf(d - 1.00f) < 1e-4f)) {
                    badDepthCount++;
                }
                depMaeSum += fabs((double)refT2Dep[i] - (double)d);
            }
            double colMae = colMaeSum / (double)(w * h * 4);
            double depMae = depMaeSum / (double)(w * h);
            float dNear = t2Deps[m][360 * w + 640];
            float dFar  = t2Deps[m][360 * w + 250];
            float dClr  = t2Deps[m][40 * w + 40];

            // Verify follow-up depth-tested Load pass occlusion:
            //   (640,360): near=0.30 < overlay=0.50 -> stays NEAR orange
            //   (280,360): far=0.70 > overlay=0.50 -> green overlay visible
            //   (170,360): outside overlay [256..1024] -> stays FAR blue
            size_t occNear = (360 * w + 640) * 4;
            size_t occMid  = (360 * w + 280) * 4;
            size_t occFar  = (360 * w + 170) * 4;
            uint8_t onR = t2Occs[m][occNear + 2], onG = t2Occs[m][occNear + 1], onB = t2Occs[m][occNear + 0];
            uint8_t omR = t2Occs[m][occMid + 2],  omG = t2Occs[m][occMid + 1],  omB = t2Occs[m][occMid + 0];
            uint8_t ofR = t2Occs[m][occFar + 2],  ofB = t2Occs[m][occFar + 0];

            printf("Case B Tier-2 BGRA8_sRGB+Depth32FloatStore %d%%: colorMAE=%.5f depthMAE=%.5f ghostEdges=%zu depth=(%.2f,%.2f,%.2f) occMid=(R=%u,G=%u,B=%u)\n",
                   modesA[m], colMae, depMae, badDepthCount, dNear, dFar, dClr, omR, omG, omB);
            assert(badDepthCount == 0);
            assert(colMae < 0.01);
            assert(depMae < 0.005);
            assert(fabsf(dNear - 0.30f) < 1e-4f);
            assert(fabsf(dFar - 0.70f) < 1e-4f);
            assert(fabsf(dClr - 1.00f) < 1e-4f);
            assert(onR > 220 && onG < 210 && onB < 130);
            assert(omG > 235 && omR < 110 && omB < 120);
            assert(ofB > 220 && ofR < 110);
        }
        free(refT2Col); free(p85T2Col); free(p75T2Col);
        free(refT2Dep); free(p85T2Dep); free(p75T2Dep);
        free(refT2Occ); free(p85T2Occ); free(p75T2Occ);

        testTier2DepthDontCareSkipAndCommitFallback(dev, q, depth32QuadPso, dss, depthSamplePso);

        // 5. 2-MRT + late DontCare resolve skip
        testMRTAndLateDontCare(dev, q, mrtPso);

        // 6. Real Apple M2 GPU Benchmarks:
        // 6a. Case A (RGBA16Float, 1920x1080 heavy fragment ALU, 2 passes/frame, 40 frames)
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
        printf("BENCH Case A 1920x1080 RGBA16Float (2 passes/frame, 128 ALU iters, 40 frames):\n");
        printf("  1.00x (Off):  median=%.3f ms avg=%.3f ms\n", med100, avg100);
        printf("  0.85x (Bal):  median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_resolve=%.3f ms/pass\n",
               med85, avg85, red85, spd85, estResolve85);
        printf("  0.75x (Perf): median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_resolve=%.3f ms/pass\n",
               med75, avg75, red75, spd75, estResolve75);

        assert(med85 < med100 * 0.90);
        assert(med75 < med85 * 0.95);
        assert(med75 < med100 * 0.75);

        // 6b. Tier-2 Unity-style Color+Depth32Float Store Benchmark (1280x720 ~13ms/frame GPU-bound scene, INCLUDING both color & depth resolves!)
        const int t2AluIters = 256;
        double t2Avg100 = 0, t2Avg85 = 0, t2Avg75 = 0;
        double t2Med100 = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_OFF, t2AluIters, passesPerFrame, 5, 40, &t2Avg100);
        double t2Med85  = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_BALANCED, t2AluIters, passesPerFrame, 5, 40, &t2Avg85);
        double t2Med75  = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_PERFORMANCE, t2AluIters, passesPerFrame, 5, 40, &t2Avg75);

        double t2Clr100 = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_OFF, 0, 1, 5, 40, NULL);
        double t2Clr85  = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_BALANCED, 0, 1, 5, 40, NULL);
        double t2Clr75  = runTier2GpuBenchmark(dev, q, depth32QuadPso, dss, w, h, MADEIRA_VRR_MODE_PERFORMANCE, 0, 1, 5, 40, NULL);
        double t2Res85 = fmax(0.0, t2Clr85 - t2Clr100 * 0.72);
        double t2Res75 = fmax(0.0, t2Clr75 - t2Clr100 * 0.56);

        double t2Spd85 = (t2Med100 / t2Med85 - 1.0) * 100.0;
        double t2Spd75 = (t2Med100 / t2Med75 - 1.0) * 100.0;
        double t2Red85 = (1.0 - t2Med85 / t2Med100) * 100.0;
        double t2Red75 = (1.0 - t2Med75 / t2Med100) * 100.0;
        printf("BENCH Tier-2 1280x720 BGRA8_sRGB+Depth32Float Store (2 passes/frame, %d ALU iters, color+depth resolve, 40 frames):\n", t2AluIters);
        printf("  1.00x (Off):  median=%.3f ms avg=%.3f ms\n", t2Med100, t2Avg100);
        printf("  0.85x (Bal):  median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_col+dep_resolve=%.3f ms/pass\n",
               t2Med85, t2Avg85, t2Red85, t2Spd85, t2Res85);
        printf("  0.75x (Perf): median=%.3f ms avg=%.3f ms | frame_time -%.1f%% (+%.1f%% FPS) | est_col+dep_resolve=%.3f ms/pass\n",
               t2Med75, t2Avg75, t2Red75, t2Spd75, t2Res75);

        assert(t2Med85 < t2Med100 * 0.90);
        assert(t2Med75 < t2Med85 * 0.95);
        assert(t2Med75 < t2Med100 * 0.78);

        madeira_vrr_reset_session();
        printf("PASS: real Apple Silicon Metal VRR GPU accuracy, Tier-1/Tier-2 depth, MRT, whitelist, fastpaths & speedup benchmarks\n");
    }
    return 0;
}
