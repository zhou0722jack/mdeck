// One GPU pipeline shared by all presentation APIs. No CPU waits on GPU work.
#import "MadeiraFrameGen.h"
#import <MetalFX/MetalFX.h>
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

// The host regression compiles this exact string under Metal 3.0.
// === MADEIRA_FRAMEGEN_MSL_BEGIN ===
static const char g_fg_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct FGSceneStats { float sceneCut, mad, changedFrac, pad; };\n"
"struct FGParams { int radius; float coarseScale, mvScale, hudStrength; float sceneMad, sceneFrac; uint resetHud; int lumaStep; };\n"
"constexpr sampler linearPixel(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"half lum(texture2d<half, access::sample> t, float2 p) { return t.sample(linearPixel,p+0.5).r; }\n"
"float sad(texture2d<half, access::sample> a, texture2d<half, access::sample> b, float2 p, float2 v) {\n"
"  half e=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) e+=abs(lum(a,p+float2(x,y))-lum(b,p+v+float2(x,y))); return float(e)*(1.0/9.0);\n"
"}\n"
"kernel void fg_luma_down(texture2d<float,access::sample> src [[texture(0)]], texture2d<half,access::write> dst [[texture(1)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(dst.get_width(),dst.get_height()))) return;\n"
"  float3 c=0;\n"
"  if(cfg.lumaStep>=8) { float2 q=float2(p)*8.0; for(int y=0;y<4;y++) for(int x=0;x<4;x++) c+=src.sample(linearPixel,q+float2(1+2*x,1+2*y)).rgb; c*=(1.0/16.0); }\n"
"  else { float2 q=float2(p)*4.0; for(int y=0;y<2;y++) for(int x=0;x<2;x++) c+=src.sample(linearPixel,q+float2(1+2*x,1+2*y)).rgb; c*=0.25; }\n"
"  dst.write(half4(half(dot(c,float3(0.2126,0.7152,0.0722)))),p);\n"
"}\n"
"kernel void fg_downsample_2x(texture2d<half,access::sample> src [[texture(0)]], texture2d<half,access::write> dst [[texture(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(dst.get_width(),dst.get_height()))) return;\n"
"  half v=0; for(int y=0;y<2;y++) for(int x=0;x<2;x++) v+=src.sample(linearPixel,float2(p)*2+float2(x,y)+0.5).r; dst.write(half4(v*half(0.25)),p);\n"
"}\n"
"kernel void fg_scene_reduce(texture2d<half,access::read> cur [[texture(0)]], texture2d<half,access::read> prev [[texture(1)]], device FGSceneStats *stats [[buffer(0)]], constant FGParams &cfg [[buffer(1)]], uint tid [[thread_index_in_threadgroup]]) {\n"
"  threadgroup float diffs[256]; threadgroup uint changed[256]; float d=0; uint c=0; uint n=cur.get_width()*cur.get_height();\n"
"  for(uint i=tid;i<n;i+=256) { uint2 p=uint2(i%cur.get_width(),i/cur.get_width()); half v=abs(cur.read(p).r-prev.read(p).r); d+=float(v); c+=uint(v>half(0.12)); }\n"
"  diffs[tid]=d; changed[tid]=c; threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  for(uint stride=128;stride;stride>>=1) { if(tid<stride) { diffs[tid]+=diffs[tid+stride]; changed[tid]+=changed[tid+stride]; } threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
"  if(tid==0) { float mad=diffs[0]/float(n), frac=float(changed[0])/float(n); stats->mad=mad; stats->changedFrac=frac; stats->sceneCut=float(mad>cfg.sceneMad || frac>cfg.sceneFrac); stats->pad=0; }\n"
"}\n"
"kernel void fg_flow_coarse(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::write> out [[texture(2)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float best=1e9; float2 mv=0; int r=clamp(cfg.radius,1,8);\n"
"  for(int y=-r;y<=r;y++) for(int x=-r;x<=r;x++) { float2 v=float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0015*float(abs(x)+abs(y)); if(e<best) { best=e; mv=v; } } out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"kernel void fg_flow_refine_8(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> coarse [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 base=round(float2(coarse.sample(linearPixel,(float2(p)+0.5)*0.5).rg)*cfg.coarseScale), mv=0; float best=sad(cur,prev,float2(p),mv);\n"
"  // Neighbor hypotheses rescue a locally ambiguous coarse patch before refinement.\n"
"  float seedCost=sad(cur,prev,float2(p),base);\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) { float2 seed=round(float2(coarse.sample(linearPixel,floor((float2(p)+0.5)*0.5)+0.5+float2(sx,sy)).rg)*cfg.coarseScale); float cost=sad(cur,prev,float2(p),seed); if(cost<seedCost) { seedCost=cost; base=seed; } }\n"
"  for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=base+float2(x,y); float e=sad(cur,prev,float2(p),v); if(e<best) { best=e; mv=v; } } out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"float parabola(float a,float b,float c) { float d=a-2*b+c; return d>1e-6 ? clamp(0.5*(a-c)/d,-0.5,0.5) : 0; }\n"
"kernel void fg_flow_refine_4_subpx(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> flow8 [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 base=round(float2(flow8.sample(linearPixel,(float2(p)+0.5)*0.5).rg)*2), mv=0; float best=sad(cur,prev,float2(p),mv); int2 b=int2(9);\n"
"  float seedCost=sad(cur,prev,float2(p),base);\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) { float2 seed=round(float2(flow8.sample(linearPixel,floor((float2(p)+0.5)*0.5)+0.5+float2(sx,sy)).rg)*2); float cost=sad(cur,prev,float2(p),seed); if(cost<seedCost) { seedCost=cost; base=seed; } }\n"
"  for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=base+float2(x,y); float e=sad(cur,prev,float2(p),v); if(e<best) { best=e; mv=v; b=int2(x,y); } }\n"
"  // Keep a second 5x5 refinement around the local flow median. Repeated or\n"
"  // low-contrast patches can prefer a distant seed even on a uniform pan.\n"
"  half xs[9],ys[9]; uint k=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { half2 v=flow8.sample(linearPixel,(float2(p)+0.5)*0.5+float2(x,y)).rg*half(2); xs[k]=v.x; ys[k++]=v.y; }\n"
"  for(uint pass=0;pass<9;pass++) for(uint j=pass%2;j+1<9;j+=2) { half a=xs[j],c=xs[j+1]; xs[j]=min(a,c); xs[j+1]=max(a,c); a=ys[j]; c=ys[j+1]; ys[j]=min(a,c); ys[j+1]=max(a,c); }\n"
"  float2 robust=round(float2(xs[4],ys[4]));\n"
"  if(any(robust!=base)) {\n"
"    for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=robust+float2(x,y); float e=sad(cur,prev,float2(p),v); if(e<best) { best=e; mv=v; b=int2(x,y); } }\n"
"  }\n"
"  if(all(abs(b)<=int2(1))) { float2 q=float2(p); float sx=parabola(sad(cur,prev,q,mv-float2(1,0)),best,sad(cur,prev,q,mv+float2(1,0))); float sy=parabola(sad(cur,prev,q,mv-float2(0,1)),best,sad(cur,prev,q,mv+float2(0,1))); mv+=float2(sx,sy); } out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"kernel void fg_hud_and_filter(texture2d<half,access::sample> raw [[texture(0)]], texture2d<half,access::sample> back [[texture(1)]], texture2d<half,access::sample> cur [[texture(2)]], texture2d<half,access::sample> prev [[texture(3)]], texture2d<half,access::sample> oldHud [[texture(4)]], texture2d<half,access::write> hud [[texture(5)]], texture2d<half,access::write> out [[texture(6)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  half xs[9],ys[9]; half2 minv=raw.sample(linearPixel,float2(p)+0.5).rg; half diff=0; uint i=0;\n"
"  for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { float2 q=float2(p)+float2(x,y); half2 v=raw.sample(linearPixel,q+0.5).rg; xs[i]=v.x; ys[i]=v.y; i++; if(dot(float2(v),float2(v))<dot(float2(minv),float2(minv))) minv=v; diff+=abs(lum(cur,q)-lum(prev,q)); }\n"
"  // Fixed-size odd-even sorting network: all compare-exchanges stay in registers.\n"
"  for(uint pass=0;pass<9;pass++) for(uint j=pass%2;j+1<9;j+=2) { half a=xs[j],b=xs[j+1]; xs[j]=min(a,b); xs[j+1]=max(a,b); a=ys[j]; b=ys[j+1]; ys[j]=min(a,b); ys[j+1]=max(a,b); }\n"
"  half2 v=half2(xs[4],ys[4]); half2 bw=back.sample(linearPixel,(float2(p)+float2(v)+0.5)*0.5).rg*half(2);\n"
"  if(length(float2(v+bw))>max(1.5f,0.35f*length(float2(v)))) v=mix(v,minv,half(0.8));\n"
"  half grad=max(abs(lum(cur,float2(p)+float2(1,0))-lum(cur,float2(p)-float2(1,0))),abs(lum(cur,float2(p)+float2(0,1))-lum(cur,float2(p)-float2(0,1))))*half(0.5);\n"
"  half bg=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) if(x||y) bg=max(bg,half(length(float2(raw.sample(linearPixel,float2(p)+float2(x,y)*3+0.5).rg))));\n"
"  half conf=cfg.resetHud ? half(0) : lum(oldHud,float2(p)); diff*=half(1.0/9.0);\n"
"  half centerDiff=abs(lum(cur,float2(p))-lum(prev,float2(p)));\n"
"  bool thinEdge=(cfg.lumaStep>=8)?(centerDiff<half(0.055) && (diff<half(0.24) || centerDiff<diff*half(0.55))):(centerDiff<half(0.004) && diff<half(0.08));\n"
"  if((diff<half(0.015) || thinEdge) && grad>half(0.02) && bg>half(0.4)) conf=min(half(1.0),conf+half(0.30)); else if(diff<half(0.018)) conf*=half(0.96); else if(diff>half(0.045)) conf=max(half(0.0),conf-half(0.50)); else conf*=half(0.85);\n"
"  half mask=smoothstep(half(0.38),half(0.72),conf)*half(cfg.hudStrength); hud.write(half4(conf),p); out.write(half4(v*(half(1.0)-mask),0,0),p);\n"
"}\n"
"kernel void fg_hud_dilate(texture2d<half,access::sample> hud [[texture(0)]], texture2d<half,access::write> out [[texture(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  half conf=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) conf=max(conf,hud.sample(linearPixel,float2(p)+float2(x,y)+0.5).r);\n"
"  out.write(half4(conf),p);\n"
"}\n"
"kernel void fg_motion_upsample(texture2d<half,access::sample> flow [[texture(0)]], texture2d<half,access::sample> hud [[texture(1)]], texture2d<float,access::read> cur [[texture(2)]], texture2d<float,access::read> prev [[texture(3)]], texture2d<half,access::write> out [[texture(4)]], device const FGSceneStats *stats [[buffer(0)]], constant FGParams &cfg [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  if(stats->sceneCut>0.5) { out.write(half4(0),p); return; }\n"
"  float2 q=(float2(p)+0.5)/float(max(cfg.lumaStep,1));\n"
"  half conf=hud.sample(linearPixel,q).r; half mask=smoothstep(half(0.38),half(0.72),conf)*half(cfg.hudStrength);\n"
"  float2 v=float2(flow.sample(linearPixel,q).rg)*cfg.mvScale;\n"
"  if(mask>half(0.25)) { float3 d=abs(cur.read(p).rgb-prev.read(p).rgb); if(max(d.r,max(d.g,d.b))<0.012) v=0; }\n"
"  out.write(half4(half2(v),0,0),p);\n"
"}\n"
"struct FGVertex { float4 position [[position]]; float2 uv; };\n"
"vertex FGVertex fg_present_vert(uint id [[vertex_id]]) { float2 uv=float2((id<<1)&2,id&2); FGVertex o; o.position=float4(uv*float2(2,-2)+float2(-1,1),0,1); o.uv=uv; return o; }\n"
"fragment float4 fg_present_frag(FGVertex in [[stage_in]], texture2d<float,access::sample> interpolated [[texture(0)]], texture2d<float,access::sample> realCur [[texture(1)]], device const FGSceneStats *stats [[buffer(0)]]) { constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::nearest); return stats->sceneCut>0.5 ? realCur.sample(s,in.uv) : interpolated.sample(s,in.uv); }\n";
// === MADEIRA_FRAMEGEN_MSL_END ===

const char *madeira_fg_msl_source(void) { return g_fg_msl; }

typedef struct {
    int radius;
    float coarseScale, mvScale, hudStrength, sceneMad, sceneFrac;
    unsigned resetHud;
    int lumaStep;
} FGParams;
typedef struct { float sceneCut, mad, changedFrac, pad; } FGSceneStats;

@interface MadeiraFGState : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLLibrary> library;
    id<MTLFXFrameInterpolator> interpolator API_AVAILABLE(ios(26.0), macos(26.0));
    id<MTLComputePipelineState> luma, down, scene, coarse, refine8, refine4, filter, hudDilate, upsample;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *presentPipelines;
    id<MTLTexture> hist[2], pyramid[2][3], hud[2], hudDilated, flow16, fwd8, bwd8, raw4, clean4, motion, depth, out;
    id<MTLBuffer> sceneBuf[3];
    atomic_bool busy[3];
    __weak CAMetalLayer *layer;
    NSUInteger width, height, lumaStep;
    MTLPixelFormat format;
    int index, havePrev, resetHud, depthReady, waitStreak;
    double lastInput, ema, lastReal, lastActive, lastExtraWait, lastGen;
    unsigned long long frames, generated, fast, slow, cap, nodraw;
}
@end
@implementation MadeiraFGState
@end

static pthread_mutex_t g_fg_mu = PTHREAD_MUTEX_INITIALIZER;
static MadeiraFGState *g_fg;
static NSHashTable<CAMetalLayer *> *g_layers;
static double g_last_present_time;
static _Atomic int g_live = -1, g_panel = 60, g_pending_reset_history;
static _Atomic unsigned g_epoch;
static _Atomic unsigned long long g_fg_scene_cuts;

static float envf(const char *name, float fallback) {
    const char *s = getenv(name);
    float v = s ? strtof(s, NULL) : fallback;
    return isfinite(v) ? v : fallback;
}
int madeira_fg_hook_enabled(void) {
    int live = atomic_load(&g_live);
    if (live >= 0) return live;
    const char *s = getenv("MADEIRA_FRAMEGEN");
    return s && *s && *s != '0';
}
int madeira_fg_is_supported(void) {
    if (@available(iOS 26.0, macOS 26.0, *))
        return [MTLFXFrameInterpolatorDescriptor supportsDevice:MTLCreateSystemDefaultDevice()];
    return 0;
}
void madeira_fg_set_panel_hz(int hz) {
    atomic_store(&g_panel, hz >= 30 && hz <= 240 ? hz : 60);
}
void madeira_fg_release_memory(void) {
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    old = g_fg;
    g_fg = nil;
    atomic_fetch_add(&g_epoch, 1);
    atomic_store(&g_pending_reset_history, 0);
    pthread_mutex_unlock(&g_fg_mu);
    if (old)
        fprintf(stderr, "[framegen] released GPU textures (memory pressure / idle)\n");
}
static void ensureMemoryWarningObserver(void) {
#if TARGET_OS_IOS
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            madeira_fg_release_memory();
        }];
    });
#endif
}
void madeira_fg_reset_session(void) {
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    old = g_fg;
    g_fg = nil;
    g_layers = nil;
    g_last_present_time = 0;
    atomic_fetch_add(&g_epoch, 1);
    atomic_store(&g_pending_reset_history, 0);
    atomic_store(&g_fg_scene_cuts, 0);
    atomic_store(&g_live, -1);
    pthread_mutex_unlock(&g_fg_mu);
    (void)old;
}
void madeira_fg_set_live_enabled(int enabled) {
    atomic_store(&g_live, enabled < 0 ? -1 : !!enabled);
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    // Submitted command buffers retain their textures until their GPU work ends.
    old = g_fg;
    g_fg = nil;
    atomic_fetch_add(&g_epoch, 1);
    atomic_store(&g_pending_reset_history, 0);
    NSArray<CAMetalLayer *> *layers = g_layers.allObjects;
    pthread_mutex_unlock(&g_fg_mu);
    if (old && !madeira_fg_hook_enabled())
        fprintf(stderr, "[framegen] released GPU textures (memory pressure / idle)\n");
    if (madeira_fg_hook_enabled()) dispatch_async(dispatch_get_main_queue(), ^{
        for (CAMetalLayer *layer in layers) layer.framebufferOnly = NO;
    });
}
void madeira_fg_hook_layer_props(CAMetalLayer *layer, BOOL *fb) {
    if (!layer || !fb) return;
    pthread_mutex_lock(&g_fg_mu);
    if (!g_layers) g_layers = [NSHashTable weakObjectsHashTable];
    [g_layers addObject:layer];
    pthread_mutex_unlock(&g_fg_mu);
    if (madeira_fg_hook_enabled()) *fb = NO;
}

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w,
                             NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.usage = usage;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLComputePipelineState> kernel(MadeiraFGState *s, NSString *name) {
    return [s->device newComputePipelineStateWithFunction:[s->library newFunctionWithName:name] error:nil];
}
static MadeiraFGState *setup(id<MTLCommandBuffer> cb, CAMetalLayer *layer, id<MTLTexture> src) {
    if (@available(iOS 26.0, macOS 26.0, *)) {
        MadeiraFGState *s = [MadeiraFGState new];
        s->device = cb.device; s->queue = cb.commandQueue; s->layer = layer;
        s->width = src.width; s->height = src.height; s->format = src.pixelFormat;
        s->resetHud = 1;
        s->lastActive = s->lastGen = CACurrentMediaTime();
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:s->device]) return nil;
        MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
        d.inputWidth = d.outputWidth = s->width;
        d.inputHeight = d.outputHeight = s->height;
        d.colorTextureFormat = d.outputTextureFormat = s->format;
        d.depthTextureFormat = MTLPixelFormatDepth32Float;
        d.motionTextureFormat = MTLPixelFormatRG16Float;
        s->interpolator = [d newFrameInterpolatorWithDevice:s->device];
        if (!s->interpolator) { d.uiTextureFormat = s->format; s->interpolator = [d newFrameInterpolatorWithDevice:s->device]; }
        if (!s->interpolator) return nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.languageVersion = MTLLanguageVersion3_0;
        NSError *error = nil;
        s->library = [s->device newLibraryWithSource:@(g_fg_msl) options:opts error:&error];
        if (!s->library) { NSLog(@"[framegen] shader compile: %@", error); return nil; }
        s->lumaStep = (s->width > 1440 || s->height > 1440) ? 8 : 4;
        s->luma = kernel(s, @"fg_luma_down"); s->down = kernel(s, @"fg_downsample_2x");
        s->scene = kernel(s, @"fg_scene_reduce"); s->coarse = kernel(s, @"fg_flow_coarse");
        s->refine8 = kernel(s, @"fg_flow_refine_8"); s->refine4 = kernel(s, @"fg_flow_refine_4_subpx");
        s->filter = kernel(s, @"fg_hud_and_filter"); s->hudDilate = kernel(s, @"fg_hud_dilate");
        s->upsample = kernel(s, @"fg_motion_upsample");
        if (!s->luma || !s->down || !s->scene || !s->coarse || !s->refine8 || !s->refine4 || !s->filter || !s->hudDilate || !s->upsample) return nil;
        s->presentPipelines = [NSMutableDictionary dictionary];
        MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        for (int i = 0; i < 2; i++) {
            s->hist[i] = texture(s->device, s->format, s->width, s->height, s->interpolator.colorTextureUsage | MTLTextureUsageShaderRead);
            for (int level = 0; level < 3; level++) {
                NSUInteger step = s->lumaStep << level;
                s->pyramid[i][level] = texture(s->device, MTLPixelFormatR16Float, MAX(1, (s->width+step-1)/step), MAX(1, (s->height+step-1)/step), rw);
                if (!s->pyramid[i][level]) return nil;
            }
            s->hud[i] = texture(s->device, MTLPixelFormatR8Unorm, s->pyramid[i][0].width, s->pyramid[i][0].height, rw);
            if (!s->hist[i] || !s->hud[i]) return nil;
        }
        s->hudDilated = texture(s->device, MTLPixelFormatR8Unorm, s->pyramid[0][0].width, s->pyramid[0][0].height, rw);
        s->flow16 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][2].width, s->pyramid[0][2].height, rw);
        s->fwd8 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][1].width, s->pyramid[0][1].height, rw);
        s->bwd8 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][1].width, s->pyramid[0][1].height, rw);
        s->raw4 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][0].width, s->pyramid[0][0].height, rw);
        s->clean4 = texture(s->device, MTLPixelFormatRG16Float, s->raw4.width, s->raw4.height, rw);
        s->motion = texture(s->device, MTLPixelFormatRG16Float, s->width, s->height, s->interpolator.motionTextureUsage | MTLTextureUsageShaderWrite);
        s->depth = texture(s->device, MTLPixelFormatDepth32Float, s->width, s->height, s->interpolator.depthTextureUsage | MTLTextureUsageRenderTarget);
        // Output is only sampled by a render pass; no drawable needs ShaderWrite.
        s->out = texture(s->device, s->format, s->width, s->height, s->interpolator.outputTextureUsage | MTLTextureUsageShaderRead);
        for (int i = 0; i < 3; i++) {
            s->sceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
            atomic_init(&s->busy[i], false);
            if (!s->sceneBuf[i]) return nil;
        }
        if (!s->hudDilated || !s->flow16 || !s->fwd8 || !s->bwd8 || !s->raw4 || !s->clean4 || !s->motion || !s->depth || !s->out) return nil;
        return s;
    }
    return nil;
}
static void dispatch(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, id<MTLTexture> out) {
    [e setComputePipelineState:p];
    [e dispatchThreads:MTLSizeMake(out.width, out.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}
static id<MTLRenderPipelineState> presentPipeline(MadeiraFGState *s, MTLPixelFormat fmt) {
    id<MTLRenderPipelineState> p = s->presentPipelines[@(fmt)];
    if (p) return p;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [s->library newFunctionWithName:@"fg_present_vert"];
    d.fragmentFunction = [s->library newFunctionWithName:@"fg_present_frag"];
    d.colorAttachments[0].pixelFormat = fmt;
    p = [s->device newRenderPipelineStateWithDescriptor:d error:nil];
    if (p) s->presentPipelines[@(fmt)] = p;
    return p;
}

static int presentLocked(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable, int mode, int panel) {
    if (@available(iOS 26.0, macOS 26.0, *)) {
        CAMetalLayer *layer = drawable.layer;
        id<MTLTexture> src = drawable.texture;
        double now = CACurrentMediaTime();
        // A drawable obtained just before a live toggle still has the old usage.
        if (layer.framebufferOnly || !(src.usage & MTLTextureUsageShaderRead)) {
            static double lastRequest;
            if (now-lastRequest > 0.25) {
                lastRequest = now;
                dispatch_async(dispatch_get_main_queue(), ^{ layer.framebufferOnly = NO; });
            }
            return 0;
        }
        BOOL oneLayer = envf("MADEIRA_FRAMEGEN_ONE_LAYER", 1) != 0;
        if (g_fg && g_fg->layer != layer && oneLayer && now-g_fg->lastActive < 2 &&
            src.width*src.height <= g_fg->width*g_fg->height) return 0;
        double prevPresent = g_last_present_time;
        g_last_present_time = now;
        if (!g_fg) {
            double cap = mode == 3 ? 1.0 / 30 : mode == 4 ? 1.0 / 40 : mode == 1 ? 1.0 / 60 : 0;
            if (cap > 0 && cap * 0.5 < 1.0 / (panel * 1.08)) return 0;
            if (prevPresent > 0) {
                double dt = now - prevPresent;
                if (dt > 1.0 / 15.0) return 0;
                if (cap == 0 && dt < 1.0 / (panel * 0.78)) return 0;
            }
        }
        if (!g_fg || g_fg->layer != layer || g_fg->queue != cb.commandQueue ||
            g_fg->width != src.width || g_fg->height != src.height || g_fg->format != src.pixelFormat) {
            atomic_fetch_add(&g_epoch, 1);
            g_fg = setup(cb, layer, src);
        }
        MadeiraFGState *s = g_fg;
        if (!s) return 0;
        s->lastActive = now; s->frames++;
        BOOL reset = atomic_exchange(&g_pending_reset_history, 0) != 0;
        if (reset) { s->havePrev = 0; s->resetHud = 1; s->lastReal = 0; s->lastExtraWait = 0; s->waitStreak = 0; }
        double gap = s->lastInput > 0 ? now-s->lastInput : 0;
        s->lastInput = now;
        double prevExtraWait = s->lastExtraWait;
        s->lastExtraWait = 0;
        MadeiraFGPacing pacing = madeira_fg_pacing_v2(gap, prevExtraWait, s->ema, now, s->lastReal, mode, panel);
        s->ema = pacing.ema_dt;
        if (pacing.bypass == 2 || s->waitStreak >= 3) {
            s->slow++; s->havePrev = 0; s->resetHud = 1; s->ema = 0; s->lastReal = 0; s->waitStreak = 0; return 0;
        }
        // Never recycle shared stats while a previous submission uses them.
        int slot = -1;
        for (int i = 0; i < 3; i++) if (!atomic_exchange(&s->busy[i], true)) { slot = i; break; }
        if (slot < 0) { s->nodraw++; s->havePrev = 0; s->resetHud = 1; s->lastReal = 0; return 0; }
        id<MTLBuffer> stats = s->sceneBuf[slot];
        memset(stats.contents, 0, sizeof(FGSceneStats));
        unsigned epoch = atomic_load(&g_epoch);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            if (finished.status == MTLCommandBufferStatusCompleted &&
                ((FGSceneStats *)stats.contents)->sceneCut > 0.5 && epoch == atomic_load(&g_epoch)) {
                atomic_store(&g_pending_reset_history, 1);
                atomic_fetch_add(&g_fg_scene_cuts, 1);
            }
            atomic_store(&s->busy[slot], false);
        }];
        FGParams cfg = {
            .radius = (int)fminf(8, fmaxf(1, envf("MADEIRA_FRAMEGEN_RADIUS", 5))),
            .coarseScale = 2,
            .mvScale = (float)s->lumaStep * envf("MADEIRA_FRAMEGEN_MVSIGN", 1) * envf("MADEIRA_FRAMEGEN_MVSCALE", 1),
            .hudStrength = fminf(1, fmaxf(0, envf("MADEIRA_FRAMEGEN_HUD_MASK", 1))),
            .sceneMad = envf("MADEIRA_FRAMEGEN_SCENECUT_MAD", 0.14),
            .sceneFrac = envf("MADEIRA_FRAMEGEN_SCENECUT_FRAC", 0.60),
            .resetHud = s->resetHud,
            .lumaStep = (int)s->lumaStep
        };
        int pi = s->index, ni = 1-pi;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:src toTexture:s->hist[ni]];
        [blit endEncoding];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setTexture:s->hist[ni] atIndex:0]; [e setTexture:s->pyramid[ni][0] atIndex:1];
        [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->luma, s->pyramid[ni][0]);
        for (int level = 1; level < 3; level++) {
            [e setTexture:s->pyramid[ni][level-1] atIndex:0]; [e setTexture:s->pyramid[ni][level] atIndex:1];
            dispatch(e, s->down, s->pyramid[ni][level]);
        }
        s->index = ni;
        if (!s->havePrev || pacing.bypass) {
            [e endEncoding]; s->havePrev = 1; s->resetHud = 1; s->lastReal = 0;
            if (pacing.bypass == 1) s->fast++;
            if (pacing.bypass == 3) s->cap++;
            return 0;
        }
        [e setTexture:s->pyramid[ni][2] atIndex:0]; [e setTexture:s->pyramid[pi][2] atIndex:1];
        [e setBuffer:stats offset:0 atIndex:0]; [e setBytes:&cfg length:sizeof(cfg) atIndex:1];
        [e setComputePipelineState:s->scene];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [e setTexture:s->flow16 atIndex:2]; [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->coarse, s->flow16);
        for (int backward = 0; backward < 2; backward++) {
            cfg.coarseScale = backward ? -2 : 2;
            [e setTexture:s->pyramid[backward ? pi : ni][1] atIndex:0];
            [e setTexture:s->pyramid[backward ? ni : pi][1] atIndex:1];
            [e setTexture:s->flow16 atIndex:2]; [e setTexture:backward ? s->bwd8 : s->fwd8 atIndex:3];
            [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
            dispatch(e, s->refine8, backward ? s->bwd8 : s->fwd8);
        }
        [e setTexture:s->pyramid[ni][0] atIndex:0]; [e setTexture:s->pyramid[pi][0] atIndex:1];
        [e setTexture:s->fwd8 atIndex:2]; [e setTexture:s->raw4 atIndex:3];
        dispatch(e, s->refine4, s->raw4);
        [e setTexture:s->raw4 atIndex:0]; [e setTexture:s->bwd8 atIndex:1];
        [e setTexture:s->pyramid[ni][0] atIndex:2]; [e setTexture:s->pyramid[pi][0] atIndex:3];
        [e setTexture:s->hud[pi] atIndex:4]; [e setTexture:s->hud[ni] atIndex:5]; [e setTexture:s->clean4 atIndex:6];
        [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->filter, s->clean4);
        [e setTexture:s->hud[ni] atIndex:0]; [e setTexture:s->hudDilated atIndex:1];
        dispatch(e, s->hudDilate, s->hudDilated);
        [e setTexture:s->clean4 atIndex:0]; [e setTexture:s->hudDilated atIndex:1];
        [e setTexture:s->hist[ni] atIndex:2]; [e setTexture:s->hist[pi] atIndex:3]; [e setTexture:s->motion atIndex:4];
        [e setBuffer:stats offset:0 atIndex:0]; [e setBytes:&cfg length:sizeof(cfg) atIndex:1];
        dispatch(e, s->upsample, s->motion);
        [e endEncoding];
        if (!s->depthReady) {
            // Flat mid-plane depth (MTLFXFrameInterpolator defaults to depthReversed=YES,
            // so 1.0 would sit on nearPlane; 0.5 is neutral either way). Cleared once per size.
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.depthAttachment.texture = s->depth; rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.storeAction = MTLStoreActionStore; rp.depthAttachment.clearDepth = 0.5;
            id<MTLRenderCommandEncoder> depthEncoder = [cb renderCommandEncoderWithDescriptor:rp];
            [depthEncoder endEncoding];
            s->depthReady = 1;
        }
        id<MTLFXFrameInterpolator> fi = s->interpolator;
        fi.colorTexture = s->hist[ni]; fi.prevColorTexture = s->hist[pi]; fi.motionTexture = s->motion;
        fi.depthTexture = s->depth; fi.outputTexture = s->out;
        fi.motionVectorScaleX = fi.motionVectorScaleY = 1;
        fi.deltaTime = (float)pacing.target_dt; fi.nearPlane = 0.1; fi.farPlane = 1000;
        fi.fieldOfView = 60; fi.aspectRatio = (float)s->width/(float)s->height;
        fi.jitterOffsetX = fi.jitterOffsetY = 0; fi.shouldResetHistory = s->resetHud;
        [fi encodeToCommandBuffer:cb];
        s->resetHud = 0;
        double tWait0 = CACurrentMediaTime();
        id<CAMetalDrawable> extra = [layer nextDrawable];
        double extraWait = CACurrentMediaTime() - tWait0;
        s->lastExtraWait = extraWait;
        if (extraWait > 0.010) s->waitStreak++;
        else if (extraWait <= 0.004) s->waitStreak = 0;
        else if (s->waitStreak > 0) s->waitStreak--;
        if (!extra || extra.texture.width != s->width || extra.texture.height != s->height) {
            s->nodraw++; s->lastReal = 0; return 0;
        }
        id<MTLRenderPipelineState> pipeline = presentPipeline(s, extra.texture.pixelFormat);
        if (!pipeline) { s->nodraw++; s->lastReal = 0; return 0; }
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = extra.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:rp];
        [render setRenderPipelineState:pipeline];
        [render setFragmentTexture:s->out atIndex:0]; [render setFragmentTexture:s->hist[ni] atIndex:1];
        [render setFragmentBuffer:stats offset:0 atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [render endEncoding];
        now = CACurrentMediaTime();
        pacing = madeira_fg_pacing_v2(0, extraWait, s->ema, now, s->lastReal, mode, panel);
        if (extraWait > 0.002 || pacing.t_gen <= now + 0.001) [cb presentDrawable:extra];
        else [cb presentDrawable:extra atTime:pacing.t_gen];
        if (extraWait > 0.002 || pacing.t_real <= now + 0.001) [cb presentDrawable:drawable];
        else [cb presentDrawable:drawable atTime:pacing.t_real];
        s->lastReal = (extraWait > 0.002) ? now : pacing.t_real; s->lastGen = now; s->generated++;
        if (s->generated == 1 || s->frames % 600 == 0)
            fprintf(stderr, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms panel=%dHz mode=%d\n",
                    s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, pacing.target_dt*1000, extraWait*1000, panel, mode);
        return 1;
    }
    return 0;
}
int madeira_fg_hook_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable, int mode, int panel) {
    if (!cb || !drawable) return 0;
    ensureMemoryWarningObserver();
    if (pthread_mutex_trylock(&g_fg_mu)) return 0;
    int result = 0;
    MadeiraFGState *released = nil;
    if (!madeira_fg_hook_enabled()) {
        if (g_fg) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    } else if (mode == 2) {
        if (g_fg && CACurrentMediaTime() - g_fg->lastGen > 10.0) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    } else @autoreleasepool {
        result = presentLocked(cb, drawable, mode, panel >= 30 && panel <= 240 ? panel : atomic_load(&g_panel));
        if (!result && g_fg && CACurrentMediaTime() - g_fg->lastGen > 10.0) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    }
    pthread_mutex_unlock(&g_fg_mu);
    if (released)
        fprintf(stderr, "[framegen] released GPU textures (memory pressure / idle)\n");
    return result;
}
