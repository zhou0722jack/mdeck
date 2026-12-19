// One GPU pipeline shared by all presentation APIs. No CPU waits on GPU work.
#import "MadeiraFrameGen.h"
#import "MadeiraFSR1.h"
#import "CS2Diagnostics.h"
#import <CoreVideo/CoreVideo.h>
#import <MetalFX/MetalFX.h>
#import <VideoToolbox/VideoToolbox.h>
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

// Both source files also link as standalone host executables.
#if !TARGET_OS_IOS
#define cs2_diag_token(layer) 0
#define cs2_diag_fg(token, event, epoch, detail) ((void)(event), (void)(detail))
#endif
extern int madeira_fsr_take_deferred(id<MTLCommandBuffer>, MadeiraFSRDeferredUpscale *) __attribute__((weak));
extern int madeira_fsr_has_deferred(id<MTLCommandBuffer>) __attribute__((weak));
extern int madeira_fsr_is_upscaling_active(void) __attribute__((weak));
extern int madeira_fsr_encode_to_output(id<MTLDevice>, id<MTLCommandBuffer>,
    id<MTLTexture>, id<MTLTexture>, NSUInteger, NSUInteger, NSUInteger, NSUInteger,
    int, id<MTLFence>, id __strong *) __attribute__((weak));
extern int madeira_fsr_copy_flip_y(id<MTLDevice>, id<MTLCommandBuffer>,
    id<MTLTexture>, id<MTLTexture>, id<MTLFence>) __attribute__((weak));
extern int madeira_fsr_is_pixel_art_backend(void) __attribute__((weak));
#if TARGET_OS_IOS
extern int madeira_memory_monitor_owns_ui_warning(void);
extern int madeira_mem_policy_auto_enabled(void);
extern int madeira_mem_policy_gpu_rearm_blocked(void);
extern int madeira_mem_policy_should_reclaim_gpu(int subsystem, int has_resources);
static inline int fgMemOwnsUIWarning(void) { return madeira_memory_monitor_owns_ui_warning(); }
static inline int fgMemAutoEnabled(void) { return madeira_mem_policy_auto_enabled(); }
static inline int fgMemGpuRearmBlocked(void) { return madeira_mem_policy_gpu_rearm_blocked(); }
static inline int fgMemShouldReclaim(int hasResources) { return madeira_mem_policy_should_reclaim_gpu(0, hasResources); }
#else
static int fgMemAutoEnabled(void) {
    typedef int (*Fn)(void);
    static Fn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (Fn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_auto_enabled"); });
    return fn ? fn() : 0;
}
static int fgMemGpuRearmBlocked(void) {
    typedef int (*Fn)(void);
    static Fn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (Fn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_gpu_rearm_blocked"); });
    return fn ? fn() : 0;
}
static int fgMemShouldReclaim(int hasResources) {
    typedef int (*Fn)(int, int);
    static Fn fn; static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (Fn)dlsym(RTLD_DEFAULT, "madeira_mem_policy_should_reclaim_gpu"); });
    return fn ? fn(0, hasResources) : 1;
}
#endif
static _Atomic int g_fg_paused_by_mem = 0;
/* Coordinated with MetalBackgroundGate.m: stop DisplayLink ticks and skip
 * display commits while inactive so FrameGen never holds a drawable or
 * g_display_commit_mu inside the background gate while the main thread runs. */
static _Atomic int g_fg_bg_inactive = 0;

// The host regression compiles this exact string under Metal 3.0.
// === MADEIRA_FRAMEGEN_MSL_BEGIN ===
static const char g_fg_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct FGSceneStats { float sceneCut, mad, changedFrac, pad; };\n"
"struct FGParams { int radius; float coarseScale, mvScale, hudStrength; float sceneMad, sceneFrac; uint resetHud; int lumaStep; };\n"
"constexpr sampler linearPixel(coord::pixel, address::clamp_to_edge, filter::linear);\n"
"static inline void load3x3(texture2d<half, access::sample> t, float2 p, thread half (&cp)[9]) {\n"
"  float2 q=p+0.5;\n"
"  cp[0]=t.sample(linearPixel,q+float2(-1,-1)).r; cp[1]=t.sample(linearPixel,q+float2(0,-1)).r; cp[2]=t.sample(linearPixel,q+float2(1,-1)).r;\n"
"  cp[3]=t.sample(linearPixel,q+float2(-1, 0)).r; cp[4]=t.sample(linearPixel,q).r;              cp[5]=t.sample(linearPixel,q+float2(1, 0)).r;\n"
"  cp[6]=t.sample(linearPixel,q+float2(-1, 1)).r; cp[7]=t.sample(linearPixel,q+float2(0, 1)).r; cp[8]=t.sample(linearPixel,q+float2(1, 1)).r;\n"
"}\n"
"static inline float sad3(thread const half (&cp)[9], texture2d<half, access::sample> b, float2 p, float2 v) {\n"
"  float2 q=p+v+0.5;\n"
"  half e=0;\n"
"  e+=abs(cp[0]-b.sample(linearPixel,q+float2(-1,-1)).r); e+=abs(cp[1]-b.sample(linearPixel,q+float2(0,-1)).r); e+=abs(cp[2]-b.sample(linearPixel,q+float2(1,-1)).r);\n"
"  e+=abs(cp[3]-b.sample(linearPixel,q+float2(-1, 0)).r); e+=abs(cp[4]-b.sample(linearPixel,q).r);              e+=abs(cp[5]-b.sample(linearPixel,q+float2(1, 0)).r);\n"
"  e+=abs(cp[6]-b.sample(linearPixel,q+float2(-1, 1)).r); e+=abs(cp[7]-b.sample(linearPixel,q+float2(0, 1)).r); e+=abs(cp[8]-b.sample(linearPixel,q+float2(1, 1)).r);\n"
"  return float(e)*(1.0/9.0);\n"
"}\n"
"static inline void sort3(thread half2 &a, thread half2 &b, thread half2 &c) {\n"
"  half2 mn=min(a,b), mx=max(a,b); a=min(mn,c); c=max(mn,c); b=min(mx,c); c=max(mx,c);\n"
"}\n"
"// Exact 19-comparator median of 9 elements (half the ALU of 9-pass odd-even sort).\n"
"static inline half2 median9(thread half2 (&v)[9]) {\n"
"  sort3(v[0],v[1],v[2]); sort3(v[3],v[4],v[5]); sort3(v[6],v[7],v[8]);\n"
"  half2 lo=max(max(v[0],v[3]),v[6]), hi=min(min(v[2],v[5]),v[8]);\n"
"  sort3(v[1],v[4],v[7]); half2 md=v[4]; sort3(lo,md,hi); return md;\n"
"}\n"
"// 5x5 SAD search using a 3-row sliding 7-wide prev window (49 fetches vs 225).\n"
"static inline void search5x5(thread const half (&cp)[9], texture2d<half, access::sample> prev, float2 fp, float2 base, thread float &best, thread float2 &mv, thread int2 &bestB, thread half *sads) {\n"
"  float2 org=fp+base+0.5; half r0[7], r1[7], r2[7];\n"
"  for(int i=0;i<7;i++) { r0[i]=prev.sample(linearPixel,org+float2(i-3,-3)).r; r1[i]=prev.sample(linearPixel,org+float2(i-3,-2)).r; }\n"
"  for(int y=-2;y<=2;y++) {\n"
"    for(int i=0;i<7;i++) r2[i]=prev.sample(linearPixel,org+float2(i-3,y+1)).r;\n"
"    for(int x=-2;x<=2;x++) {\n"
"      int k=x+2;\n"
"      half s=0;\n"
"      s+=abs(cp[0]-r0[k]); s+=abs(cp[1]-r0[k+1]); s+=abs(cp[2]-r0[k+2]);\n"
"      s+=abs(cp[3]-r1[k]); s+=abs(cp[4]-r1[k+1]); s+=abs(cp[5]-r1[k+2]);\n"
"      s+=abs(cp[6]-r2[k]); s+=abs(cp[7]-r2[k+1]); s+=abs(cp[8]-r2[k+2]);\n"
"      if(sads) sads[(y+2)*5+k]=s;\n"
"      float2 v=base+float2(x,y);\n"
"      float e=float(s)*(1.0/9.0)+0.0005*length(v);\n"
"      if(e<best) { best=e; mv=v; bestB=int2(x,y); }\n"
"    }\n"
"    for(int i=0;i<7;i++) { r0[i]=r1[i]; r1[i]=r2[i]; }\n"
"  }\n"
"}\n"
"kernel void fg_luma_down(texture2d<half,access::sample> src [[texture(0)]], texture2d<half,access::write> dst [[texture(1)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(dst.get_width(),dst.get_height()))) return;\n"
"  float3 c=0;\n"
"  if(cfg.lumaStep>=8) { float2 q=float2(p)*8.0; for(int y=0;y<4;y++) for(int x=0;x<4;x++) c+=float3(src.sample(linearPixel,q+float2(1+2*x,1+2*y)).rgb); c*=(1.0/16.0); }\n"
"  else { float2 q=float2(p)*4.0; for(int y=0;y<2;y++) for(int x=0;x<2;x++) c+=float3(src.sample(linearPixel,q+float2(1+2*x,1+2*y)).rgb); c*=0.25; }\n"
"  dst.write(half4(half(dot(c,float3(0.2126,0.7152,0.0722)))),p);\n"
"}\n"
"kernel void fg_downsample_2x(texture2d<half,access::sample> src [[texture(0)]], texture2d<half,access::write> dst [[texture(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(dst.get_width(),dst.get_height()))) return;\n"
"  float2 q=float2(p)*2.0+0.5;\n"
"  half v=src.sample(linearPixel,q).r+src.sample(linearPixel,q+float2(1,0)).r+src.sample(linearPixel,q+float2(0,1)).r+src.sample(linearPixel,q+float2(1,1)).r;\n"
"  dst.write(half4(v*half(0.25)),p);\n"
"}\n"
"kernel void fg_scene_reduce(texture2d<half,access::read> cur [[texture(0)]], texture2d<half,access::read> prev [[texture(1)]], device FGSceneStats *stats [[buffer(0)]], constant FGParams &cfg [[buffer(1)]], uint tid [[thread_index_in_threadgroup]]) {\n"
"  threadgroup float diffs[256]; threadgroup uint changed[256]; float d=0; uint c=0; uint w=cur.get_width(), n=w*cur.get_height();\n"
"  for(uint i=tid;i<n;i+=256) { uint2 p=uint2(i%w,i/w); half v=abs(cur.read(p).r-prev.read(p).r); d+=float(v); c+=uint(v>half(0.12)); }\n"
"  diffs[tid]=d; changed[tid]=c; threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  for(uint stride=128;stride;stride>>=1) { if(tid<stride) { diffs[tid]+=diffs[tid+stride]; changed[tid]+=changed[tid+stride]; } threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
"  if(tid==0) { float mad=diffs[0]/float(n), frac=float(changed[0])/float(n); stats->mad=mad; stats->changedFrac=frac; stats->sceneCut=float(mad>cfg.sceneMad || frac>cfg.sceneFrac); stats->pad=0; }\n"
"}\n"
"kernel void fg_flow_coarse(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::write> out [[texture(2)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 fp=float2(p); half cp[9]; load3x3(cur,fp,cp);\n"
"  float best=1e9; float2 mv=0; int r=clamp(cfg.radius,1,8);\n"
"  int r2=(r/2)*2;\n"
"  for(int y=-r2;y<=r2;y+=2) for(int x=-r2;x<=r2;x+=2) { float2 v=float2(x,y); float e=sad3(cp,prev,fp,v)+0.0015*float(abs(x)+abs(y)); if(e<best) { best=e; mv=v; } }\n"
"  // Check immediate 1-px neighbors of origin so odd small motion never loses to an aliased stride-2 match.\n"
"  for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { if(x==0 && y==0) continue; float2 v=float2(x,y); float e=sad3(cp,prev,fp,v)+0.0015*float(abs(x)+abs(y)); if(e<best) { best=e; mv=v; } }\n"
"  float2 base=mv;\n"
"  if(any(base!=0)) {\n"
"    for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { if(x==0 && y==0) continue; float2 v=clamp(base+float2(x,y),float2(-r),float2(r)); float e=sad3(cp,prev,fp,v)+0.0015*(abs(v.x)+abs(v.y)); if(e<best) { best=e; mv=v; } }\n"
"  }\n"
"  out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"kernel void fg_flow_refine_8(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> coarse [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 fp=float2(p); half cp[9]; load3x3(cur,fp,cp);\n"
"  float2 hp=(fp+0.5)*0.5; float2 base=round(float2(coarse.sample(linearPixel,hp).rg)*cfg.coarseScale), mv=0;\n"
"  float zeroCost=sad3(cp,prev,fp,mv); float best=zeroCost;\n"
"  // Neighbor hypotheses rescue a locally ambiguous coarse patch before refinement.\n"
"  float seedCost=all(base==0) ? zeroCost : sad3(cp,prev,fp,base);\n"
"  float2 lastSeed=base; float2 fhp=floor(hp)+0.5;\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) {\n"
"    float2 seed=round(float2(coarse.sample(linearPixel,fhp+float2(sx,sy)).rg)*cfg.coarseScale);\n"
"    if(all(seed==base) || all(seed==lastSeed)) continue;\n"
"    lastSeed=seed;\n"
"    float cost=all(seed==0) ? zeroCost : sad3(cp,prev,fp,seed);\n"
"    if(cost<seedCost) { seedCost=cost; base=seed; }\n"
"  }\n"
"  int2 dummyB=0;\n"
"  search5x5(cp,prev,fp,base,best,mv,dummyB,nullptr);\n"
"  // Only run origin 5x5 recovery when a distant coarse seed failed to find a clean match.\n"
"  if(any(abs(base)>2.0) && best>0.025) {\n"
"    search5x5(cp,prev,fp,float2(0),best,mv,dummyB,nullptr);\n"
"  }\n"
"  out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"float parabola(float a,float b,float c) { float d=a-2*b+c; return d>1e-6 ? clamp(0.5*(a-c)/d,-0.5,0.5) : 0; }\n"
"kernel void fg_flow_refine_4_subpx(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> flow8 [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 fp=float2(p); half cp[9]; load3x3(cur,fp,cp);\n"
"  float2 hp=(fp+0.5)*0.5; float2 base=round(float2(flow8.sample(linearPixel,hp).rg)*2), mv=0;\n"
"  float zeroCost=sad3(cp,prev,fp,mv); float best=zeroCost; int2 b=int2(9);\n"
"  float seedCost=all(base==0) ? zeroCost : sad3(cp,prev,fp,base);\n"
"  float2 lastSeed=base; float2 fhp=floor(hp)+0.5;\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) {\n"
"    float2 seed=round(float2(flow8.sample(linearPixel,fhp+float2(sx,sy)).rg)*2);\n"
"    if(all(seed==base) || all(seed==lastSeed)) continue;\n"
"    lastSeed=seed;\n"
"    float cost=all(seed==0) ? zeroCost : sad3(cp,prev,fp,seed);\n"
"    if(cost<seedCost) { seedCost=cost; base=seed; }\n"
"  }\n"
"  half sads[25];\n"
"  search5x5(cp,prev,fp,base,best,mv,b,sads);\n"
"  bool fromGrid=true;\n"
"  // Guard the 9 flow8 fetches + median network behind best>0.035 (~90% of patches skip it).\n"
"  if(best>0.035) {\n"
"    half2 vs[9]; uint k=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { vs[k++]=flow8.sample(linearPixel,hp+float2(x,y)).rg*half(2); }\n"
"    float2 robust=round(float2(median9(vs)));\n"
"    if(any(robust!=base) && best>0.035) {\n"
"      for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { float2 v=robust+float2(x,y); float e=sad3(cp,prev,fp,v)+0.0005*length(v); if(e<best) { best=e; mv=v; b=int2(x,y); fromGrid=false; } }\n"
"    }\n"
"  }\n"
"  if(all(abs(b)<=int2(1))) {\n"
"    float center, l, r, u, d;\n"
"    if(fromGrid) {\n"
"      int idx=(b.y+2)*5+(b.x+2);\n"
"      center=float(sads[idx])*(1.0/9.0); l=float(sads[idx-1])*(1.0/9.0); r=float(sads[idx+1])*(1.0/9.0); u=float(sads[idx-5])*(1.0/9.0); d=float(sads[idx+5])*(1.0/9.0);\n"
"    } else {\n"
"      center=sad3(cp,prev,fp,mv); l=sad3(cp,prev,fp,mv-float2(1,0)); r=sad3(cp,prev,fp,mv+float2(1,0)); u=sad3(cp,prev,fp,mv-float2(0,1)); d=sad3(cp,prev,fp,mv+float2(0,1));\n"
"    }\n"
"    mv+=float2(parabola(l,center,r),parabola(u,center,d));\n"
"  }\n"
"  out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"kernel void fg_hud_and_filter(texture2d<half,access::sample> raw [[texture(0)]], texture2d<half,access::sample> back [[texture(1)]], texture2d<half,access::sample> cur [[texture(2)]], texture2d<half,access::sample> prev [[texture(3)]], texture2d<half,access::sample> oldHud [[texture(4)]], texture2d<half,access::write> hud [[texture(5)]], texture2d<half,access::write> out [[texture(6)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 fp=float2(p), fc=fp+0.5;\n"
"  half2 vs[9]; half diff=0; uint i=0;\n"
"  half cL=0, cR=0, cU=0, cD=0, centerDiff=0;\n"
"  for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) {\n"
"    float2 qc=fc+float2(x,y);\n"
"    vs[i++]=raw.sample(linearPixel,qc).rg;\n"
"    half cl=cur.sample(linearPixel,qc).r, pl=prev.sample(linearPixel,qc).r;\n"
"    half ad=abs(cl-pl); diff+=ad;\n"
"    if(y==0 && x==-1) cL=cl; else if(y==0 && x==1) cR=cl;\n"
"    else if(x==0 && y==-1) cU=cl; else if(x==0 && y==1) cD=cl;\n"
"    else if(x==0 && y==0) centerDiff=ad;\n"
"  }\n"
"  half2 minv=vs[4]; float minv2=dot(float2(minv),float2(minv));\n"
"  for(int k=0;k<9;k++) { float v2=dot(float2(vs[k]),float2(vs[k])); if(v2<minv2) { minv2=v2; minv=vs[k]; } }\n"
"  half2 v=median9(vs); half2 bw=back.sample(linearPixel,(fp+float2(v)+0.5)*0.5).rg*half(2);\n"
"  float2 vf=float2(v), vbw=float2(v+bw);\n"
"  if(dot(vbw,vbw)>max(2.25f,0.1225f*dot(vf,vf))) v=mix(v,minv,half(0.8));\n"
"  half grad=max(abs(cR-cL),abs(cD-cU))*half(0.5);\n"
"  half conf=cfg.resetHud ? half(0) : oldHud.sample(linearPixel,fc).r; diff*=half(1.0/9.0);\n"
"  bool thinEdge=(cfg.lumaStep>=8)?(centerDiff<half(0.055) && (diff<half(0.24) || centerDiff<diff*half(0.55))):(centerDiff<half(0.004) && diff<half(0.08));\n"
"  bool bgFast=false;\n"
"  if((diff<half(0.015) || thinEdge) && grad>half(0.02)) {\n"
"    for(int y=-1;y<=1 && !bgFast;y++) for(int x=-1;x<=1;x++) if(x||y) {\n"
"      float2 rv=float2(raw.sample(linearPixel,fc+float2(x,y)*3.0).rg);\n"
"      if(dot(rv,rv)>0.16f) { bgFast=true; break; }\n"
"    }\n"
"  }\n"
"  if(bgFast) conf=min(half(1.0),conf+half(0.30)); else if(diff<half(0.018)) conf*=half(0.96); else if(diff>half(0.045)) conf=max(half(0.0),conf-half(0.50)); else conf*=half(0.85);\n"
"  half mask=smoothstep(half(0.38),half(0.72),conf)*half(cfg.hudStrength); hud.write(half4(conf),p); out.write(half4(v*(half(1.0)-mask),0,0),p);\n"
"}\n"
"kernel void fg_hud_dilate(texture2d<half,access::sample> hud [[texture(0)]], texture2d<half,access::write> out [[texture(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 fc=float2(p)+0.5;\n"
"  half conf=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) conf=max(conf,hud.sample(linearPixel,fc+float2(x,y)).r);\n"
"  out.write(half4(conf),p);\n"
"}\n"
"kernel void fg_motion_upsample(texture2d<half,access::sample> flow [[texture(0)]], texture2d<half,access::sample> hud [[texture(1)]], texture2d<float,access::read> cur [[texture(2)]], texture2d<float,access::read> prev [[texture(3)]], texture2d<half,access::write> out [[texture(4)]], device const FGSceneStats *stats [[buffer(0)]], constant FGParams &cfg [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  if(stats->sceneCut>0.5) { out.write(half4(0),p); return; }\n"
"  float2 scale=float2(cur.get_width(),cur.get_height())/float2(out.get_width(),out.get_height());\n"
"  uint2 cp=min(uint2((float2(p)+0.5)*scale),uint2(cur.get_width()-1,cur.get_height()-1));\n"
"  float2 q=(float2(cp)+0.5)/float(max(cfg.lumaStep,1));\n"
"  half conf=hud.sample(linearPixel,q).r; half mask=smoothstep(half(0.38),half(0.72),conf)*half(cfg.hudStrength);\n"
"  float2 v=float2(flow.sample(linearPixel,q).rg)*cfg.mvScale;\n"
"  if(mask>half(0.25)) { float3 d=abs(cur.read(cp).rgb-prev.read(cp).rgb); if(max(d.r,max(d.g,d.b))<0.012) v=0; }\n"
"  out.write(half4(half2(v),0,0),p);\n"
"}\n"
"struct FGVertex { float4 position [[position]]; float2 uv; };\n"
"vertex FGVertex fg_present_vert(uint id [[vertex_id]]) { float2 uv=float2((id<<1)&2,id&2); FGVertex o; o.position=float4(uv*float2(2,-2)+float2(-1,1),0,1); o.uv=uv; return o; }\n"
"fragment float4 fg_present_frag(FGVertex in [[stage_in]], texture2d<float,access::sample> interpolated [[texture(0)]], texture2d<float,access::sample> realCur [[texture(1)]], device const FGSceneStats *stats [[buffer(0)]]) { constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::nearest); return stats->sceneCut>0.5 ? realCur.sample(s,in.uv) : interpolated.sample(s,in.uv); }\n"
"struct FGAdaptiveUniforms { float t, mvScale, bwdScale, hudStrength; int lumaStep, disableSharpen, pad1, pad2; };\n"
"fragment float4 fg_adaptive_synth(FGVertex in [[stage_in]], texture2d<half,access::sample> prevCol [[texture(0)]], texture2d<half,access::sample> curCol [[texture(1)]], texture2d<half,access::sample> fwdFlow [[texture(2)]], texture2d<half,access::sample> bwdFlow [[texture(3)]], texture2d<half,access::sample> hudMask [[texture(4)]], device const FGSceneStats *stats [[buffer(0)]], constant FGAdaptiveUniforms &u [[buffer(1)]]) {\n"
"  constexpr sampler linNorm(coord::normalized,address::clamp_to_edge,filter::linear);\n"
"  constexpr sampler linPx(coord::pixel,address::clamp_to_edge,filter::linear);\n"
"  if(stats->sceneCut>0.5 || u.t>=0.94) return float4(curCol.sample(linNorm,in.uv));\n"
"  if(u.t<=0.06) return float4(prevCol.sample(linNorm,in.uv));\n"
"  float2 sz=float2(curCol.get_width(),curCol.get_height());\n"
"  float2 invSz=1.0/sz; float invStep=1.0/float(max(u.lumaStep,1));\n"
"  float2 q=in.uv*(sz*invStep);\n"
"  half conf=hudMask.sample(linPx,q).r;\n"
"  float2 v0=float2(fwdFlow.sample(linPx,q).rg)*u.mvScale;\n"
"  half hMask=smoothstep(half(0.38),half(0.72),conf)*half(u.hudStrength);\n"
"  if(hMask>half(0.25)) {\n"
"    half3 cc=curCol.sample(linNorm,in.uv).rgb, pc=prevCol.sample(linNorm,in.uv).rgb;\n"
"    half3 cd=abs(cc-pc);\n"
"    if(max(cd.r,max(cd.g,cd.b))<half(0.025)) return float4(float3(cc),1.0);\n"
"  }\n"
"  float omt=1.0-u.t;\n"
"  float2 tInvSz=u.t*invSz, omtInvSz=omt*invSz;\n"
"  float2 vAdv=float2(fwdFlow.sample(linPx,q-(omt*invStep)*v0).rg)*u.mvScale;\n"
"  float2 bestV=vAdv;\n"
"  half3 bestC0=prevCol.sample(linNorm,in.uv+tInvSz*vAdv).rgb;\n"
"  half3 bestC1=curCol.sample(linNorm,in.uv-omtInvSz*vAdv).rgb;\n"
"  half bestErr=dot(abs(bestC0-bestC1),half3(0.299,0.587,0.114));\n"
"  float2 dv=vAdv-v0;\n"
"  if(dot(dv,dv)>2.25 || bestErr>half(0.045)) {\n"
"    float2 vBwd=-float2(bwdFlow.sample(linPx,(q+(u.t*invStep)*v0)*0.5).rg)*u.bwdScale;\n"
"    // vAdv's center samples are already in bestC0/bestC1.\n"
"    float2 cands[2]={v0,vBwd};\n"
"    half bias[2]={half(0.005),half(0.010)};\n"
"    for(int i=0;i<2;i++) {\n"
"      float2 v=cands[i];\n"
"      half3 c0=prevCol.sample(linNorm,in.uv+tInvSz*v).rgb;\n"
"      half3 c1=curCol.sample(linNorm,in.uv-omtInvSz*v).rgb;\n"
"      half err=dot(abs(c0-c1),half3(0.299,0.587,0.114))+bias[i];\n"
"      if(err<bestErr) { bestErr=err; bestC0=c0; bestC1=c1; bestV=v; }\n"
"    }\n"
"  }\n"
"  half sharpT=mix(half(u.t),half(smoothstep(0.18,0.82,u.t)),smoothstep(half(0.025),half(0.12),bestErr));\n"
"  half occ=smoothstep(half(0.05),half(0.18),bestErr);\n"
"  half w=sharpT;\n"
"  // Skip the 3 forward-backward flow lookups when occ==0 (~85-90% of pixels).\n"
"  if(occ>half(0.0)) {\n"
"    float2 q0=q+(u.t*invStep)*bestV, q1=q-(omt*invStep)*bestV;\n"
"    float fb0=length(bestV+float2(bwdFlow.sample(linPx,q0*0.5).rg)*u.bwdScale);\n"
"    float fb1=length(float2(fwdFlow.sample(linPx,q1).rg)*u.mvScale+float2(bwdFlow.sample(linPx,(q1+bestV*invStep)*0.5).rg)*u.bwdScale);\n"
"    float fbDiff=clamp((fb0-fb1)*0.30,-1.0,1.0);\n"
"    float pref=clamp(0.5+0.5*fbDiff,0.0,1.0);\n"
"    float disoccPref=mix(smoothstep(0.32,0.68,u.t),pref,smoothstep(0.5,2.2,abs(fb0-fb1)));\n"
"    w=mix(sharpT,half(disoccPref),occ);\n"
"  }\n"
"  half3 outCol=mix(bestC0,bestC1,w);\n"
"  half fail=smoothstep(half(0.22),half(0.40),bestErr);\n"
"  if(fail>half(0.0)) {\n"
"    half3 nearestReal=mix(prevCol.sample(linNorm,in.uv).rgb,curCol.sample(linNorm,in.uv).rgb,half(smoothstep(0.42,0.58,u.t)));\n"
"    outCol=mix(outCol,nearestReal,fail*half(0.70));\n"
"  }\n"
"  if(u.disableSharpen==0) {\n"
"    half sharpAmt=(half(1.0)-hMask)*(half(1.0)-fail)*half(0.32);\n"
"    if(sharpAmt>half(0.02)) {\n"
"      half3 avgN, sc;\n"
"      if(w>=half(0.5)) {\n"
"        float2 uv1=in.uv-omtInvSz*bestV; sc=bestC1;\n"
"        avgN=half(0.25)*(curCol.sample(linNorm,uv1-float2(invSz.x,0)).rgb+curCol.sample(linNorm,uv1+float2(invSz.x,0)).rgb+curCol.sample(linNorm,uv1-float2(0,invSz.y)).rgb+curCol.sample(linNorm,uv1+float2(0,invSz.y)).rgb);\n"
"      } else {\n"
"        float2 uv0=in.uv+tInvSz*bestV; sc=bestC0;\n"
"        avgN=half(0.25)*(prevCol.sample(linNorm,uv0-float2(invSz.x,0)).rgb+prevCol.sample(linNorm,uv0+float2(invSz.x,0)).rgb+prevCol.sample(linNorm,uv0-float2(0,invSz.y)).rgb+prevCol.sample(linNorm,uv0+float2(0,invSz.y)).rgb);\n"
"      }\n"
"      outCol=clamp(outCol+clamp(sc-avgN,half(-0.07),half(0.07))*sharpAmt,half(0.0),half(1.0));\n"
"    }\n"
"  }\n"
"  if(hMask>half(0.0)) outCol=mix(outCol,curCol.sample(linNorm,in.uv).rgb,hMask*half(0.85));\n"
"  return float4(float3(outCol),1.0);\n"
"}\n"
"// Samples src at exact Y-plane pixel centers: 1:1 hits texel centers (bit-exact), while a smaller\n"
"// ANE working size gets free hardware bilinear downscaling inside this same compute pass.\n"
"kernel void fg_bgra_to_nv12(texture2d<float,access::sample> src [[texture(0)]], texture2d<float,access::write> yDst [[texture(1)]], texture2d<float,access::write> uvDst [[texture(2)]], uint2 g [[thread_position_in_grid]]) {\n"
"  if(any(g>=uint2(uvDst.get_width(),uvDst.get_height()))) return;\n"
"  constexpr sampler sLin(coord::normalized,address::clamp_to_edge,filter::linear);\n"
"  uint2 ySz=uint2(yDst.get_width(),yDst.get_height());\n"
"  float2 invY=1.0/float2(ySz);\n"
"  uint2 base=g*2;\n"
"  float3 sumRgb=0; float cnt=0;\n"
"  for(uint dy=0;dy<2;dy++) for(uint dx=0;dx<2;dx++) {\n"
"    uint2 p=base+uint2(dx,dy);\n"
"    if(all(p<ySz)) {\n"
"      float3 c=src.sample(sLin,(float2(p)+0.5)*invY).rgb;\n"
"      float y=(16.0+219.0*dot(c,float3(0.2126,0.7152,0.0722)))*(1.0/255.0);\n"
"      yDst.write(float4(y,0,0,1),p);\n"
"      sumRgb+=c; cnt+=1.0;\n"
"    }\n"
"  }\n"
"  float3 avg=sumRgb/max(cnt,1.0);\n"
"  float yC=dot(avg,float3(0.2126,0.7152,0.0722));\n"
"  float cb=(128.0+224.0*((avg.b-yC)*(1.0/1.8556)))*(1.0/255.0);\n"
"  float cr=(128.0+224.0*((avg.r-yC)*(1.0/1.5748)))*(1.0/255.0);\n"
"  uvDst.write(float4(cb,cr,0,1),g);\n"
"}\n"
"constant bool kDstSrgb [[function_constant(0)]];\n"
"constant bool kUseDstSrgb = is_function_constant_defined(kDstSrgb) ? kDstSrgb : false;\n"
"float3 fgSrgbToLinear(float3 c) {\n"
"  float3 lo=c*(1.0/12.92);\n"
"  float3 hi=pow((c+0.055)*(1.0/1.055),float3(2.4));\n"
"  return select(hi,lo,c<=0.04045);\n"
"}\n"
"fragment float4 fg_nv12_present_frag(FGVertex in [[stage_in]], texture2d<float,access::sample> yTex [[texture(0)]], texture2d<float,access::sample> uvTex [[texture(1)]], texture2d<float,access::sample> realCur [[texture(2)]], device const FGSceneStats *stats [[buffer(0)]]) {\n"
"  constexpr sampler sLin(coord::normalized,address::clamp_to_edge,filter::linear);\n"
"  if(stats->sceneCut>0.5) {\n"
"    float4 r=realCur.sample(sLin,in.uv);\n"
"    return kUseDstSrgb ? float4(fgSrgbToLinear(clamp(r.rgb,0.0,1.0)),r.a) : r;\n"
"  }\n"
"  float y=(yTex.sample(sLin,in.uv).r*255.0-16.0)*(1.0/219.0);\n"
"  float2 uv=(uvTex.sample(sLin,in.uv).rg*255.0-128.0)*(1.0/224.0);\n"
"  float3 rgb=clamp(float3(y+1.5748*uv.y, y-0.18732427*uv.x-0.46812427*uv.y, y+1.8556*uv.x),0.0,1.0);\n"
"  if(kUseDstSrgb) rgb=fgSrgbToLinear(rgb);\n"
"  return float4(rgb,1.0);\n"
"}\n";
// === MADEIRA_FRAMEGEN_MSL_END ===

const char *madeira_fg_msl_source(void) { return g_fg_msl; }

typedef struct {
    int radius;
    float coarseScale, mvScale, hudStrength, sceneMad, sceneFrac;
    unsigned resetHud;
    int lumaStep;
} FGParams;
typedef struct { float sceneCut, mad, changedFrac, pad; } FGSceneStats;
typedef struct { float t, mvScale, bwdScale, hudStrength; int lumaStep, disableSharpen, pad1, pad2; } FGAdaptiveUniforms;
_Static_assert(sizeof(FGAdaptiveUniforms) == 32, "Metal uniform layout");

enum { kAdaptiveSlots = 5, kOffscreenSlots = 3 };
// Mode 3 rotates a 2-entry output ring; Mode 4 owns one midpoint output per adaptive slot.
enum { kVTInputSlotsMax = kAdaptiveSlots, kVTOutputSlots = 2, kVTOutputSlotsMax = kAdaptiveSlots };
// ANE working-size cap (960x540-equivalent pixels): keeps ANE latency low under 3D GPU bandwidth load.
enum { kVTCapDim = 960, kVTCapPixels = 960 * 540 };

typedef enum {
    FGVTStateNone = 0,
    FGVTStateIniting = 1,
    FGVTStateReady = 2,
    FGVTStateFailed = 3,
} FGVTState;

static inline BOOL isAdaptiveMode(int m) { return m == 2 || m == 4 || m == 5; }
static inline BOOL isVTMode(int m) { return m == 3 || m == 4; }
static inline BOOL isAutoMode(int m) { return m == 5; }

static inline CMTime fgMakeCMTime(int64_t value, int32_t timescale) {
    CMTime t;
    t.value = value;
    t.timescale = timescale;
    t.flags = kCMTimeFlags_Valid;
    t.epoch = 0;
    return t;
}

static dispatch_queue_t vtAsyncQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        q = dispatch_queue_create("madeira.framegen.vtasync", attr);
    });
    return q;
}

static dispatch_queue_t vtInitQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("madeira.framegen.vtinit", attr);
    });
    return q;
}

static BOOL vtDimensionsSupported(NSUInteger w, NSUInteger h, NSInteger *outMaxDim, NSInteger *outMaxPix) {
    NSInteger maxDim = 1920;
    NSInteger maxPix = 2073600;
    // SDK 26 lacks the limit queries even inside a runtime availability check.
#if !TARGET_OS_SIMULATOR && ((TARGET_OS_IOS && __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000) || \
                             (TARGET_OS_OSX && __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000))
    if (@available(iOS 27.0, macOS 27.0, *)) {
        NSInteger d = [VTLowLatencyFrameInterpolationConfiguration maximumDimensionForSpatialScaleFactor:1];
        NSInteger p = [VTLowLatencyFrameInterpolationConfiguration maximumPixelCountForSpatialScaleFactor:1];
        if (d > 0) maxDim = d;
        if (p > 0) maxPix = p;
    }
#endif
    if (outMaxDim) *outMaxDim = maxDim;
    if (outMaxPix) *outMaxPix = maxPix;
    if (w < 64 || h < 64) return NO;
    if ((w & 1) != 0 || (h & 1) != 0) return NO;
    if ((NSInteger)w > maxDim || (NSInteger)h > maxDim) return NO;
    if ((uint64_t)w * (uint64_t)h > (uint64_t)maxPix) return NO;
    return YES;
}

// Picks the ANE working size: <= 960x540-equivalent pixels (and <= hardware limits),
// aspect-preserving, even-aligned. Even sources inside the cap stay exactly 1:1.
static BOOL vtComputeWorkingSize(NSUInteger srcW, NSUInteger srcH, NSUInteger *outW, NSUInteger *outH,
                                 NSInteger *outMaxDim, NSInteger *outMaxPix) {
    NSInteger hwMaxDim = 1920, hwMaxPix = 2073600;
    vtDimensionsSupported(0, 0, &hwMaxDim, &hwMaxPix);
    if (outMaxDim) *outMaxDim = hwMaxDim;
    if (outMaxPix) *outMaxPix = hwMaxPix;
    if (outW) *outW = 0;
    if (outH) *outH = 0;
    if (srcW < 64 || srcH < 64 || srcW > 16384 || srcH > 16384) return NO;
    NSUInteger capDim = (NSUInteger)MIN(hwMaxDim, (NSInteger)kVTCapDim);
    uint64_t capPix = (uint64_t)MIN(hwMaxPix, (NSInteger)kVTCapPixels);
    NSUInteger vtW, vtH;
    if (srcW <= capDim && srcH <= capDim && (uint64_t)srcW * (uint64_t)srcH <= capPix) {
        vtW = srcW & ~(NSUInteger)1;
        vtH = srcH & ~(NSUInteger)1;
    } else {
        double scale = fmin((double)capDim / fmax((double)srcW, (double)srcH),
                            sqrt((double)capPix / ((double)srcW * (double)srcH)));
        vtW = ((NSUInteger)floor((double)srcW * scale + 1e-9)) & ~(NSUInteger)1;
        vtH = ((NSUInteger)floor((double)srcH * scale + 1e-9)) & ~(NSUInteger)1;
        NSUInteger evenCapDim = capDim & ~(NSUInteger)1;
        if (vtW > evenCapDim) vtW = evenCapDim;
        if (vtH > evenCapDim) vtH = evenCapDim;
        while ((uint64_t)vtW * (uint64_t)vtH > capPix && (vtW > 64 || vtH > 64)) {
            if (vtW >= vtH && vtW > 64) vtW -= 2;
            else if (vtH > 64) vtH -= 2;
            else break;
        }
    }
    if (!vtDimensionsSupported(vtW, vtH, NULL, NULL)) return NO;
    if (outW) *outW = vtW;
    if (outH) *outH = vtH;
    return YES;
}

static BOOL allocNV12Slot(CVMetalTextureCacheRef cache, NSDictionary *vtAttrs,
                          NSUInteger w, NSUInteger h, BOOL writable,
                          CVPixelBufferRef *outPB,
                          CVMetalTextureRef *outCVY, CVMetalTextureRef *outCVUV,
                          id<MTLTexture> __strong *outTexY, id<MTLTexture> __strong *outTexUV) {
    if (!cache || (w & 1) || (h & 1) || w < 2 || h < 2) return NO;
    NSDictionary *extra = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CFDictionaryRef resolved = NULL;
    NSArray *list = vtAttrs ? @[vtAttrs, extra] : @[extra];
    CVReturn cr = CVPixelBufferCreateResolvedAttributesDictionary(
        kCFAllocatorDefault, (__bridge CFArrayRef)list, &resolved);
    if (cr != kCVReturnSuccess || !resolved) return NO;
    CVPixelBufferRef pb = NULL;
    cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, resolved, &pb);
    CFRelease(resolved);
    if (cr != kCVReturnSuccess || !pb) return NO;
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    MTLTextureUsage usage = writable
        ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
        : MTLTextureUsageShaderRead;
    NSDictionary *texAttrs = @{ (id)kCVMetalTextureUsage: @(usage) };
    CVMetalTextureRef cvY = NULL, cvUV = NULL;
    cr = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, cache, pb, (__bridge CFDictionaryRef)texAttrs,
        MTLPixelFormatR8Unorm, w, h, 0, &cvY);
    if (cr != kCVReturnSuccess || !cvY) {
        CVPixelBufferRelease(pb);
        return NO;
    }
    cr = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, cache, pb, (__bridge CFDictionaryRef)texAttrs,
        MTLPixelFormatRG8Unorm, w / 2, h / 2, 1, &cvUV);
    if (cr != kCVReturnSuccess || !cvUV) {
        CFRelease(cvY);
        CVPixelBufferRelease(pb);
        return NO;
    }
    id<MTLTexture> texY = CVMetalTextureGetTexture(cvY);
    id<MTLTexture> texUV = CVMetalTextureGetTexture(cvUV);
    if (!texY || !texUV) {
        CFRelease(cvUV);
        CFRelease(cvY);
        CVPixelBufferRelease(pb);
        return NO;
    }
    *outPB = pb;
    *outCVY = cvY;
    *outCVUV = cvUV;
    *outTexY = texY;
    *outTexUV = texUV;
    return YES;
}

static int currentVsyncMode(void) {
    typedef int (*VsyncFn)(void);
    static VsyncFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (VsyncFn)dlsym(RTLD_DEFAULT, "madeira_get_vsync_locked");
    });
    return fn ? fn() : 0;
}

@protocol MadeiraRealDrawableLayer <NSObject>
@optional
- (nullable id<CAMetalDrawable>)madeiraRealNextDrawable;
@end

static id<CAMetalDrawable> realNextDrawable(CAMetalLayer *layer) {
    if (!layer) return nil;
    if ([layer respondsToSelector:@selector(madeiraRealNextDrawable)]) {
        return [(id<MadeiraRealDrawableLayer>)layer madeiraRealNextDrawable];
    }
    return [layer nextDrawable];
}

// Per-layer offscreen virtual drawable ring for Adaptive 120 Hz mode.
// Decouples DXMT / OpenGL rendering from CAMetalLayer's 3-drawable pool so
// the 120 Hz CADisplayLink exclusively owns real nextDrawable() calls (zero
// 258 ms pool starvation and zero dual-queue present races).
static pthread_mutex_t g_offscreen_mu = PTHREAD_MUTEX_INITIALIZER;
static __weak CAMetalLayer *g_adaptive_active_layer = nil;
static __weak CAMetalLayer *g_offscreen_layer = nil;
static id<MTLTexture> g_offscreen_tex[kOffscreenSlots];
static bool g_offscreen_busy[kOffscreenSlots];
static uint64_t g_offscreen_seq[kOffscreenSlots];
static uint64_t g_offscreen_cursor = 0;
static NSUInteger g_offscreen_w = 0, g_offscreen_h = 0;
static MTLPixelFormat g_offscreen_fmt = MTLPixelFormatInvalid;
static unsigned g_offscreen_gen = 0;
static float envf(const char *name, float fallback) {
    const char *s = getenv(name);
    float v = s ? strtof(s, NULL) : fallback;
    return isfinite(v) ? v : fallback;
}

static _Atomic int g_panel = 60;
static double g_offscreen_last_ts = 0.0;
static _Atomic unsigned long long g_offscreen_acquired = 0;

int madeira_fg_should_skip_deferred_present_pass(id<MTLCommandBuffer> cb, id<MTLTexture> color0Tex) {
    if (!cb || !color0Tex || madeira_fg_hook_enabled() <= 0 ||
        !madeira_fsr_has_deferred || !madeira_fsr_has_deferred(cb)) return 0;
    int owned = 0;
    pthread_mutex_lock(&g_offscreen_mu);
    if (g_adaptive_active_layer && g_offscreen_layer == g_adaptive_active_layer) {
        for (int i = 0; i < kOffscreenSlots; i++)
            if (g_offscreen_busy[i] && color0Tex == g_offscreen_tex[i]) { owned = 1; break; }
    }
    pthread_mutex_unlock(&g_offscreen_mu);
    return owned;
}

@class MadeiraFGState, MadeiraFGOffscreenDrawable;
static void releaseAdaptiveReservation(MadeiraFGState *state, int slot, unsigned epoch, uint64_t seq);
static MadeiraFGOffscreenDrawable *reserveAdaptiveDrawable(CAMetalLayer *layer, NSUInteger w,
                                                          NSUInteger h, MTLPixelFormat fmt);

static void releaseOffscreenSlot(int slot, unsigned gen) {
    if (slot < 0 || slot >= kOffscreenSlots) return;
    pthread_mutex_lock(&g_offscreen_mu);
    if (g_offscreen_gen == gen) {
        g_offscreen_busy[slot] = false;
    }
    pthread_mutex_unlock(&g_offscreen_mu);
}

static void clearOffscreenPool(BOOL releaseTextures) {
    pthread_mutex_lock(&g_offscreen_mu);
    g_adaptive_active_layer = nil;
    g_offscreen_last_ts = 0.0;
    if (releaseTextures) {
        g_offscreen_gen++;
        g_offscreen_layer = nil;
        g_offscreen_w = 0;
        g_offscreen_h = 0;
        g_offscreen_fmt = MTLPixelFormatInvalid;
        for (int i = 0; i < kOffscreenSlots; i++) {
            g_offscreen_tex[i] = nil;
            g_offscreen_busy[i] = false;
            g_offscreen_seq[i] = 0;
        }
    }
    pthread_mutex_unlock(&g_offscreen_mu);
}

@interface MadeiraFGOffscreenDrawable : NSObject <CAMetalDrawable> {
@public
    id<MTLTexture> _tex;
    __weak CAMetalLayer *_layer;
    int _slot;
    unsigned _gen;
    atomic_bool _released;
    MadeiraFGState *_adaptState;
    int _adaptSlot;
    unsigned _adaptEpoch;
    uint64_t _adaptSeq;
    atomic_bool _consumed;
}
@end
@implementation MadeiraFGOffscreenDrawable
- (instancetype)init {
    self = [super init];
    if (self) {
        _slot = _adaptSlot = -1;
        atomic_init(&_released, false);
        atomic_init(&_consumed, false);
    }
    return self;
}
- (id<MTLTexture>)texture { return _tex; }
- (CAMetalLayer *)layer { return _layer; }
- (NSUInteger)drawableID { return (NSUInteger)(_slot + 1); }
- (CFTimeInterval)presentedTime { return 0.0; }
- (void)present {}
- (void)presentAtTime:(__unused CFTimeInterval)presentationTime {}
- (void)presentAfterMinimumDuration:(__unused CFTimeInterval)duration {}
- (void)addPresentedHandler:(__unused MTLDrawablePresentedHandler)block {}
- (void)dealloc {
    if (!atomic_exchange(&_released, true)) {
        releaseOffscreenSlot(_slot, _gen);
        if (!atomic_load(&_consumed))
            releaseAdaptiveReservation(_adaptState, _adaptSlot, _adaptEpoch, _adaptSeq);
    }
}
@end

static void attachOffscreenRelease(id<MTLCommandBuffer> cb, MadeiraFGOffscreenDrawable *off) {
    if (!off) return;
    if (atomic_exchange(&off->_released, true)) return;
    int slot = off->_slot;
    unsigned gen = off->_gen;
    if (cb) {
        [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
            releaseOffscreenSlot(slot, gen);
            if (!atomic_load(&off->_consumed))
                releaseAdaptiveReservation(off->_adaptState, off->_adaptSlot, off->_adaptEpoch, off->_adaptSeq);
        }];
    } else {
        releaseOffscreenSlot(slot, gen);
        if (!atomic_load(&off->_consumed))
            releaseAdaptiveReservation(off->_adaptState, off->_adaptSlot, off->_adaptEpoch, off->_adaptSeq);
    }
}

static id<CAMetalDrawable> materializeOffscreenToReal(id<MTLCommandBuffer> cb, MadeiraFGOffscreenDrawable *off) {
    if (!off) return nil;
    CAMetalLayer *layer = off->_layer;
    id<MTLTexture> srcTex = off->_tex;
    attachOffscreenRelease(cb, off);
    id<CAMetalDrawable> real = realNextDrawable(layer);
    if (!real) return nil;
    if (cb && srcTex && real.texture &&
        real.texture.width == srcTex.width && real.texture.height == srcTex.height &&
        real.texture.pixelFormat == srcTex.pixelFormat) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return nil;
        [blit copyFromTexture:srcTex toTexture:real.texture];
        [blit endEncoding];
        return real;
    }
    return nil;
}

id<CAMetalDrawable> madeira_fg_acquire_offscreen_drawable(CAMetalLayer *layer) {
    if (!layer || madeira_fg_hook_enabled() <= 0) return nil;
    if (currentVsyncMode() == 2) return nil;
    pthread_mutex_lock(&g_offscreen_mu);
    if (layer != g_adaptive_active_layer) {
        pthread_mutex_unlock(&g_offscreen_mu);
        return nil;
    }
    // Menu / low-load thermal guard: when raw FPS exceeds panelHz + 5 (e.g.
    // 300-800 FPS in menus), pace lightly so GPU stays cool and avoids early
    // thermal=serious throttling. Below 125 FPS: 0 sleep, zero gameplay impact.
    double nowCap = CACurrentMediaTime();
    int panelHz = atomic_load(&g_panel);
    int capFps = (int)envf("MADEIRA_FRAMEGEN_ADAPTIVE_CAP_FPS", (float)(panelHz >= 60 ? panelHz + 5 : 125));
    if (capFps > 0 && g_offscreen_last_ts > 0.0) {
        double minDt = 1.0 / (double)capFps;
        double waitSec = (g_offscreen_last_ts + minDt) - nowCap;
        if (waitSec > 0.0003 && waitSec < 0.020) {
            pthread_mutex_unlock(&g_offscreen_mu);
            usleep((useconds_t)(waitSec * 1e6));
            pthread_mutex_lock(&g_offscreen_mu);
            if (layer != g_adaptive_active_layer) {
                pthread_mutex_unlock(&g_offscreen_mu);
                return nil;
            }
            nowCap = CACurrentMediaTime();
        }
    }
    g_offscreen_last_ts = nowCap;
    id<MTLDevice> dev = layer.device;
    CGSize ds = layer.drawableSize;
    MTLPixelFormat fmt = layer.pixelFormat;
    if (!dev || ds.width < 64.0 || ds.height < 64.0 || fmt == MTLPixelFormatInvalid) {
        pthread_mutex_unlock(&g_offscreen_mu);
        return nil;
    }
    NSUInteger w = (NSUInteger)llround(ds.width);
    NSUInteger h = (NSUInteger)llround(ds.height);
    // Lock order: g_fg_mu -> adaptMu or g_fg_mu -> g_offscreen_mu.
    // Drop g_offscreen_mu BEFORE entering reserveAdaptiveDrawable (g_fg_mu).
    pthread_mutex_unlock(&g_offscreen_mu);
    BOOL upscaling = madeira_fsr_is_upscaling_active && madeira_fsr_is_upscaling_active();
    if (!upscaling) {
        MadeiraFGOffscreenDrawable *direct = reserveAdaptiveDrawable(layer, w, h, fmt);
        if (direct) return direct;
    }
    pthread_mutex_lock(&g_offscreen_mu);
    if (layer != g_adaptive_active_layer) {
        pthread_mutex_unlock(&g_offscreen_mu);
        return nil;
    }
    if (g_offscreen_layer != layer || g_offscreen_w != w || g_offscreen_h != h || g_offscreen_fmt != fmt) {
        g_offscreen_gen++;
        g_offscreen_layer = layer;
        g_offscreen_w = w;
        g_offscreen_h = h;
        g_offscreen_fmt = fmt;
        for (int i = 0; i < kOffscreenSlots; i++) {
            g_offscreen_tex[i] = nil;
            g_offscreen_busy[i] = false;
            g_offscreen_seq[i] = 0;
        }
    }
    int pick = -1;
    uint64_t bestSeq = UINT64_MAX;
    for (int i = 0; i < kOffscreenSlots; i++) {
        if (!g_offscreen_busy[i] && g_offscreen_seq[i] < bestSeq) {
            bestSeq = g_offscreen_seq[i];
            pick = i;
        }
    }
    // Never reuse a busy texture: its game CB may still be writing it.
    if (pick < 0) { pthread_mutex_unlock(&g_offscreen_mu); return nil; }
    id<MTLTexture> tex = g_offscreen_tex[pick];
    if (!tex) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        d.storageMode = MTLStorageModePrivate;
        tex = [dev newTextureWithDescriptor:d];
        g_offscreen_tex[pick] = tex;
    }
    if (!tex) {
        pthread_mutex_unlock(&g_offscreen_mu);
        uint64_t token = cs2_diag_token(layer);
        if (token) cs2_diag_fg(token, CS2_TEXTURE_NIL, 0, 0);
        return nil;
    }
    g_offscreen_busy[pick] = true;
    g_offscreen_seq[pick] = ++g_offscreen_cursor;
    unsigned gen = g_offscreen_gen;
    pthread_mutex_unlock(&g_offscreen_mu);

    MadeiraFGOffscreenDrawable *out = [MadeiraFGOffscreenDrawable new];
    out->_tex = tex;
    out->_layer = layer;
    out->_slot = pick;
    out->_gen = gen;
    atomic_init(&out->_released, false);
    atomic_fetch_add_explicit(&g_offscreen_acquired, 1, memory_order_relaxed);
    return out;
}

id<CAMetalDrawable> madeira_fg_unwrap_offscreen_if_needed(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable) {
    if (!drawable || ![drawable isKindOfClass:[MadeiraFGOffscreenDrawable class]]) return drawable;
    if (madeira_fg_hook_enabled() > 0 && currentVsyncMode() != 2) {
        return drawable;
    }
    return materializeOffscreenToReal(cb, (MadeiraFGOffscreenDrawable *)drawable);
}

static inline double fg_atomic_load_double(const _Atomic uint64_t *p) {
    uint64_t bits = atomic_load_explicit(p, memory_order_relaxed);
    double v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    return v;
}
static inline void fg_atomic_store_double(_Atomic uint64_t *p, double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    atomic_store_explicit(p, bits, memory_order_relaxed);
}

#if TARGET_OS_IOS
@interface MadeiraFGDisplayLinkDriver : NSObject {
@public
    pthread_mutex_t _mu;
    _Atomic bool _stopped;
    CFRunLoopRef _runLoop;
    NSThread *_thread;
    CADisplayLink *_link;
    __weak MadeiraFGState *_state;
    int _maxHz;
}
- (void)startWithState:(MadeiraFGState *)state maxHz:(int)maxHz;
- (void)stop;
@end
#endif

@interface MadeiraFGState : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLCommandQueue> displayQueue;
    id<MTLCommandQueue> flowQueue;
    id<MTLCommandQueue> vtQueue;
    id<MTLSharedEvent> adaptIngestEvent;
    id<MTLSharedEvent> vtIngestEvent;
    id<MTLSharedEvent> vtDoneEvent;
    uint64_t adaptIngestSeq, vtIngestSeq, vtDoneSeq, vtPtsCounter;
    id<MTLLibrary> library;
    id<MTLFXFrameInterpolator> interpolator API_AVAILABLE(ios(26.0), macos(26.0));
    id<MTLComputePipelineState> luma, down, scene, coarse, refine8, refine4, filter, hudDilate, upsample, bgraToNv12;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *presentPipelines;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *adaptivePipelines;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *nv12PresentPipelines;
    id<MTLTexture> hist[3], pyramid[2][3], hud[2], hudDilated, flow16, fwd8, bwd8, raw4, clean4, motion, depth, out;
    id<MTLBuffer> sceneBuf[3];
    atomic_bool busy[3];
    _Atomic int vtSlotUse[3];
    atomic_bool vtOutBusy[kVTOutputSlots];
    // Adaptive 120 Hz ring (5 slots with explicit GPU write/read/pin locks)
    id<MTLTexture> adaptColor[kAdaptiveSlots];
    id<MTLTexture> adaptClean4[kAdaptiveSlots];
    id<MTLTexture> adaptBwd8[kAdaptiveSlots];
    id<MTLTexture> adaptHud[kAdaptiveSlots];
    id<MTLTexture> adaptMfxOut[kAdaptiveSlots]; // Mode 5: MetalFX 2x pre-synthesized midpoint
    id<MTLBuffer> adaptSceneBuf[kAdaptiveSlots];
    double slotTs[kAdaptiveSlots];
    int slotPrev[kAdaptiveSlots];
    int slotReady[kAdaptiveSlots];
    int slotWriting[kAdaptiveSlots];
    int slotReaders[kAdaptiveSlots];
    int slotHasNV12[kAdaptiveSlots];
    int slotKind[kAdaptiveSlots]; // Mode 5: MADEIRA_FG_AUTO_* that populated this slot
    // Mode 4 & Mode 5 AI: async ANE t=0.5 midpoint (vtOutPB[slot]) between slotPrev[slot] and slot.
    int slotMidReady[kAdaptiveSlots];
    uint64_t slotMidSeq[kAdaptiveSlots];
    // Mode 5 MetalFX: GPU-encoded t=0.5 midpoint (adaptMfxOut[slot]) between slotPrev[slot] and slot.
    int slotMfxReady[kAdaptiveSlots];
    uint64_t slotMfxSeq[kAdaptiveSlots];
    uint64_t slotSeq[kAdaptiveSlots];
    pthread_mutex_t adaptMu;
    int adaptLastWritten, adaptPrevWritten;
    int adaptPinnedPrev, adaptPinnedCur;
    uint64_t adaptSeqCounter, adaptLastPresentedSeq, adaptLastPresentedRealSeq, adaptLastReadySeq;
    uint64_t adaptLastPresentedMidSeq;
    double adaptEmaDt, adaptLag, adaptDispTime, adaptLastReadyTs, adaptLastPresentedTs;
    float adaptMvScale, adaptBwdScale, adaptHudStrength;
    int adaptHighFpsBypass, adaptHighFpsStreak;
    int adaptivePaceMode, adaptPanelHz;
    // Mode 5 (Smart Auto 120Hz): FPS + GPU-load state machine with hysteresis.
    MadeiraFGAutoState autoState;
    int autoMfxReset;
    double autoGpuPctEma, autoGpuPollTs, autoLastMeterBusy;
    uint64_t autoLastMeterBufs;
    unsigned long long autoSwitches;
    _Atomic uint64_t mfxMidShown, autoGameGpuUsEma;
    _Atomic int adaptDisplayHz;
    double adaptRefreshSince; // display-link thread only
    double adaptThermalPollTs; // display-link thread only
    double dispHzWinStart; // display-link thread only
    unsigned dispHzWinTicks; // display-link thread only
    uint64_t adaptSynthSeq;
    unsigned adaptSynthCountForSeq;
    unsigned long long zerocopy;
    // VideoToolbox ANE (modes 3 & 4) zero-copy NV12 pool and session state
    CVMetalTextureCacheRef vtTexCache;
    CVPixelBufferRef vtInPB[kVTInputSlotsMax];
    CVMetalTextureRef vtInCVY[kVTInputSlotsMax];
    CVMetalTextureRef vtInCVUV[kVTInputSlotsMax];
    id<MTLTexture> vtInY[kVTInputSlotsMax];
    id<MTLTexture> vtInUV[kVTInputSlotsMax];
    CVPixelBufferRef vtOutPB[kVTOutputSlotsMax];
    CVMetalTextureRef vtOutCVY[kVTOutputSlotsMax];
    CVMetalTextureRef vtOutCVUV[kVTOutputSlotsMax];
    id<MTLTexture> vtOutY[kVTOutputSlotsMax];
    id<MTLTexture> vtOutUV[kVTOutputSlotsMax];
    int vtInSlotCount, vtOutSlotCount, vtOutSlotIdx;
    NSUInteger vtWidth, vtHeight; // ANE working size (<= 960x540-equivalent)
    pthread_mutex_t vtMu;
#if !TARGET_OS_SIMULATOR
    VTFrameProcessor *vtProc API_AVAILABLE(ios(26.0), macos(26.0));
#endif
    _Atomic int vtState;
    int vtInFlightCount;
    BOOL vtEndRequested, vtSessionEnded, vtUnsupported;
    _Atomic uint64_t vtLoadMsX10, vtTimeUsEma;
    atomic_bool vtAsyncInFlight; // Mode 4: at most one async ANE midpoint request
    _Atomic uint64_t vtMidShown, vtAsyncBusy;
    // Scalers and scratch outputs are confined to their encoding queues:
    // displayScaler/realScaler/adaptSynthOut: presentQueue; genScaler: game CB;
    // vtGenScaler/genResolved: vtQueue (mode 3) or game CB (mode 1).
    id displayScaler, genScaler, vtGenScaler, realScaler;
    id<MTLTexture> adaptSynthOut, genResolved;
    int fgMode, requestedMode; // active mode may fall back from MetalFX 2x to Adaptive
    unsigned epoch;
    dispatch_queue_t presentQueue;
    _Atomic uint64_t realToken, realPresented, realDropped, adaptiveClamped, lastRealWaitUs, gpuTimeUsEma, lastGpuEndBits, dispSkipped;
    _Atomic int dispGpuInFlight;
    int maxDispInFlight;
    _Atomic uint64_t dispGpuUsEma, paceSkipped, dispResampled;
    _Atomic uint64_t dispHzX10, dispDropInFlight, dispDropBusy, dispDropNoDraw, dispDropEncode;
    _Atomic bool adaptResetRequested;
    _Atomic bool tickInFlight, displayLinkArmed;
    pthread_mutex_t tickMu;
    MadeiraFGTickSched tickSched;
#if TARGET_OS_IOS
    MadeiraFGDisplayLinkDriver *displayDriver;
#endif
    __weak CAMetalLayer *layer;
    uint64_t diagnosticSession;
    NSUInteger width, height, inWidth, inHeight, outWidth, outHeight, lumaStep;
    BOOL deferredUpscale;
    MTLPixelFormat format;
    int index, histIndex, havePrev, resetHud, depthReady, waitStreak;
    double lastInput, ema, lastReal, lastActive, lastExtraWait, lastGen, estGpuEnd;
    unsigned long long frames, generated, fast, slow, cap, nodraw;
}
@end

static void noteFG(MadeiraFGState *s, enum cs2_fg_event event) {
    if (s && s->diagnosticSession) cs2_diag_fg(s->diagnosticSession, event, s->epoch, s->fgMode);
}

static inline void noteCommandError(MadeiraFGState *s, id<MTLCommandBuffer> cb) {
    if (!s->diagnosticSession || cb.status != MTLCommandBufferStatusError) return;
    NSError *error = cb.error;
    int code = [error.domain isEqualToString:MTLCommandBufferErrorDomain] ? (int)error.code : -1;
    cs2_diag_fg(s->diagnosticSession, CS2_METAL_ERROR, s->epoch, code);
}

static void freeNV12Pool(MadeiraFGState *s) {
    if (!s) return;
    for (int i = 0; i < kVTInputSlotsMax; i++) {
        s->vtInY[i] = nil;
        s->vtInUV[i] = nil;
        if (s->vtInCVY[i]) { CFRelease(s->vtInCVY[i]); s->vtInCVY[i] = NULL; }
        if (s->vtInCVUV[i]) { CFRelease(s->vtInCVUV[i]); s->vtInCVUV[i] = NULL; }
        if (s->vtInPB[i]) { CVPixelBufferRelease(s->vtInPB[i]); s->vtInPB[i] = NULL; }
    }
    for (int i = 0; i < kVTOutputSlotsMax; i++) {
        s->vtOutY[i] = nil;
        s->vtOutUV[i] = nil;
        if (s->vtOutCVY[i]) { CFRelease(s->vtOutCVY[i]); s->vtOutCVY[i] = NULL; }
        if (s->vtOutCVUV[i]) { CFRelease(s->vtOutCVUV[i]); s->vtOutCVUV[i] = NULL; }
        if (s->vtOutPB[i]) { CVPixelBufferRelease(s->vtOutPB[i]); s->vtOutPB[i] = NULL; }
    }
    if (s->vtTexCache) {
        CVMetalTextureCacheFlush(s->vtTexCache, 0);
        CFRelease(s->vtTexCache);
        s->vtTexCache = NULL;
    }
    s->vtInSlotCount = 0;
    s->vtOutSlotCount = 0;
}

@implementation MadeiraFGState
- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&adaptMu, NULL);
        pthread_mutex_init(&vtMu, NULL);
        pthread_mutex_init(&tickMu, NULL);
        maxDispInFlight = MADEIRA_FG_DISP_INFLIGHT_DEFAULT;
        for (int i = 0; i < kAdaptiveSlots; i++) {
            slotPrev[i] = -1;
            slotKind[i] = MADEIRA_FG_AUTO_OPTICAL_FLOW;
        }
        for (int i = 0; i < 3; i++) atomic_init(&vtSlotUse[i], 0);
        for (int i = 0; i < kVTOutputSlots; i++) atomic_init(&vtOutBusy[i], false);
        atomic_init(&vtState, FGVTStateNone);
        atomic_init(&vtLoadMsX10, 0);
        atomic_init(&vtTimeUsEma, 0);
        atomic_init(&vtAsyncInFlight, false);
        atomic_init(&vtMidShown, 0);
        atomic_init(&vtAsyncBusy, 0);
        atomic_init(&mfxMidShown, 0);
        atomic_init(&autoGameGpuUsEma, 0);
        autoGpuPctEma = -1.0;
        autoMfxReset = 1;
        atomic_init(&dispHzX10, 0);
        atomic_init(&dispDropInFlight, 0);
        atomic_init(&dispDropBusy, 0);
        atomic_init(&dispDropNoDraw, 0);
        atomic_init(&dispDropEncode, 0);
        atomic_init(&dispResampled, 0);
        adaptLastWritten = -1;
        adaptPrevWritten = -1;
        adaptPinnedPrev = -1;
        adaptPinnedCur = -1;
    }
    return self;
}
- (void)dealloc {
#if TARGET_OS_IOS
    if (displayDriver) {
        [displayDriver stop];
        displayDriver = nil;
    }
#endif
#if !TARGET_OS_SIMULATOR
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (vtProc && !vtSessionEnded) {
            VTFrameProcessor *procToEnd = vtProc;
            vtProc = nil;
            vtSessionEnded = YES;
            dispatch_async(vtInitQueue(), ^{
                [procToEnd endSession];
            });
        }
    }
#endif
    freeNV12Pool(self);
    pthread_mutex_destroy(&tickMu);
    pthread_mutex_destroy(&vtMu);
    pthread_mutex_destroy(&adaptMu);
}
@end

#if !TARGET_OS_SIMULATOR
static VTFrameProcessor *vtBeginUse(MadeiraFGState *s) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!s) return nil;
    VTFrameProcessor *proc = nil;
    pthread_mutex_lock(&s->vtMu);
    if (!s->vtEndRequested &&
        atomic_load_explicit(&s->vtState, memory_order_acquire) == FGVTStateReady &&
        s->vtProc) {
        proc = s->vtProc;
        s->vtInFlightCount++;
    }
    pthread_mutex_unlock(&s->vtMu);
    return proc;
}

static void vtEndUse(MadeiraFGState *s) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!s) return;
    VTFrameProcessor *procToEnd = nil;
    pthread_mutex_lock(&s->vtMu);
    if (s->vtInFlightCount > 0) s->vtInFlightCount--;
    if (s->vtEndRequested && s->vtInFlightCount == 0 && s->vtProc && !s->vtSessionEnded) {
        s->vtSessionEnded = YES;
        procToEnd = s->vtProc;
        s->vtProc = nil;
    }
    pthread_mutex_unlock(&s->vtMu);
    if (procToEnd) {
        dispatch_async(vtInitQueue(), ^{
            [procToEnd endSession];
        });
    }
}
#endif

static void releaseVTResources(MadeiraFGState *s) {
    if (!s) return;
#if !TARGET_OS_SIMULATOR
    if (@available(iOS 26.0, macOS 26.0, *)) {
        VTFrameProcessor *procToEnd = nil;
        pthread_mutex_lock(&s->vtMu);
        s->vtEndRequested = YES;
        if (atomic_load_explicit(&s->vtState, memory_order_acquire) == FGVTStateReady)
            atomic_store_explicit(&s->vtState, FGVTStateFailed, memory_order_release);
        if (s->vtInFlightCount == 0 && s->vtProc && !s->vtSessionEnded) {
            s->vtSessionEnded = YES;
            procToEnd = s->vtProc;
            s->vtProc = nil;
        }
        pthread_mutex_unlock(&s->vtMu);
        if (procToEnd) {
            dispatch_async(vtInitQueue(), ^{
                [procToEnd endSession];
            });
        }
    }
#endif
}

static void stopDisplayLink(MadeiraFGState *s) {
#if TARGET_OS_IOS
    if (!s) return;
    MadeiraFGDisplayLinkDriver *driver = nil;
    pthread_mutex_lock(&s->adaptMu);
    driver = s->displayDriver;
    s->displayDriver = nil;
    pthread_mutex_unlock(&s->adaptMu);
    if (driver) [driver stop];
    atomic_store(&s->displayLinkArmed, false);
#else
    (void)s;
#endif
}

// Call only after removing the state from g_fg under g_fg_mu. Submitted CBs
// retain their own resources; presenter caches are released on presentQueue.
static void releaseScalerResources(MadeiraFGState *s) {
    if (!s) return;
    s->genScaler = nil;
    s->vtGenScaler = nil;
    s->genResolved = nil;
    if (s->presentQueue) {
        dispatch_async(s->presentQueue, ^{
            s->displayScaler = nil;
            s->realScaler = nil;
            s->adaptSynthOut = nil;
        });
    }
}

static pthread_mutex_t g_fg_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_display_commit_mu = PTHREAD_MUTEX_INITIALIZER;
static atomic_bool g_uncapped;
static MadeiraFGState *g_fg;
// Fallbacks can run after a failed g_fg_mu trylock; use their own cache lock.
static pthread_mutex_t g_fallback_mu = PTHREAD_MUTEX_INITIALIZER;
static id fallbackScaler;
static __weak id<MTLCommandQueue> fallbackQueue;
static NSHashTable<CAMetalLayer *> *g_layers;
static double g_last_present_time;
static _Atomic int g_live = -1, g_pending_reset_history;
static _Atomic unsigned g_epoch;
static _Atomic unsigned long long g_fg_scene_cuts;
static _Atomic int g_gpu_meter_overlay = 0;
static _Atomic int g_gpu_meter_auto_fg = 0;
static _Atomic int g_gpu_meter_auto_vrr = 0;
static _Atomic int g_auto_active_submode = -1;
static _Atomic uint64_t g_hud_fg_hijacked = 0;
static _Atomic uint64_t g_hud_fg_presented = 0;
static _Atomic uint64_t g_hud_fg_generated = 0;
static _Atomic int g_hud_fg_engine = MADEIRA_FG_ENGINE_OFF;

static void syncGpuMeterEnabled(void) {
    typedef void (*EnableFn)(int);
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static EnableFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (EnableFn)dlsym(RTLD_DEFAULT, "madeira_gpu_meter_enable");
    });
    if (!fn) return;
    pthread_mutex_lock(&lock);
    int want = (atomic_load_explicit(&g_gpu_meter_overlay, memory_order_relaxed) > 0 ||
                atomic_load_explicit(&g_gpu_meter_auto_fg, memory_order_relaxed) > 0 ||
                atomic_load_explicit(&g_gpu_meter_auto_vrr, memory_order_relaxed) > 0) ? 1 : 0;
    fn(want);
    pthread_mutex_unlock(&lock);
}

static BOOL sampleWinemetalGpuMeter(double *outBusySec, uint64_t *outCmdbufs) {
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

void madeira_fg_set_overlay_gpu_meter(int enabled) {
    atomic_store_explicit(&g_gpu_meter_overlay, enabled ? 1 : 0, memory_order_relaxed);
    syncGpuMeterEnabled();
}

void madeira_fg_set_vrr_gpu_meter(int enabled) {
    atomic_store_explicit(&g_gpu_meter_auto_vrr, enabled ? 1 : 0, memory_order_relaxed);
    syncGpuMeterEnabled();
}

int madeira_fg_auto_active_submode(void) {
    if (madeira_fg_hook_enabled() != 5) return -1;
    return atomic_load_explicit(&g_auto_active_submode, memory_order_relaxed);
}

void madeira_fg_hud_stats(MadeiraFGHUDStats *out) {
    if (!out) return;
    int req = madeira_fg_hook_enabled();
    out->hijacked_raw = atomic_load_explicit(&g_hud_fg_hijacked, memory_order_relaxed);
    out->presented = atomic_load_explicit(&g_hud_fg_presented, memory_order_relaxed);
    out->generated = atomic_load_explicit(&g_hud_fg_generated, memory_order_relaxed);
    out->requested_mode = req;
    out->active_engine = req <= 0 ? MADEIRA_FG_ENGINE_OFF
        : atomic_load_explicit(&g_hud_fg_engine, memory_order_relaxed);
    out->auto_submode = (req == 5)
        ? atomic_load_explicit(&g_auto_active_submode, memory_order_relaxed) : -1;
}

static void releaseAdaptiveReservation(MadeiraFGState *state, int slot, unsigned epoch, uint64_t seq) {
    if (!state || slot < 0 || slot >= kAdaptiveSlots || state->epoch != epoch) return;
    pthread_mutex_lock(&state->adaptMu);
    if (state->slotSeq[slot] == seq) state->slotWriting[slot] = 0;
    pthread_mutex_unlock(&state->adaptMu);
}

static MadeiraFGOffscreenDrawable *reserveAdaptiveDrawable(CAMetalLayer *layer, NSUInteger w,
                                                          NSUInteger h, MTLPixelFormat fmt) {
    MadeiraFGOffscreenDrawable *off = nil;
    pthread_mutex_lock(&g_fg_mu);
    MadeiraFGState *s = g_fg;
    if (madeira_fg_hook_enabled() > 0 && currentVsyncMode() != 2 &&
        s && isAdaptiveMode(s->fgMode) && !s->vtUnsupported && !s->deferredUpscale &&
        s->layer == layer && s->width == w && s->height == h && s->format == fmt) {
        pthread_mutex_lock(&s->adaptMu);
        int slot = -1;
        uint64_t oldest = UINT64_MAX;
        for (int pass = 0; pass < 2 && slot < 0; pass++) {
            for (int i = 0; i < kAdaptiveSlots; i++) {
                if (s->slotWriting[i] || s->slotReaders[i] || i == s->adaptLastWritten ||
                    i == s->adaptPinnedPrev || i == s->adaptPinnedCur ||
                    (pass == 0 && i == s->adaptPrevWritten)) continue;
                if (s->slotSeq[i] < oldest) { oldest = s->slotSeq[i]; slot = i; }
            }
        }
        if (slot >= 0) {
            for (int j = 0; j < kAdaptiveSlots; j++)
                if (s->slotPrev[j] == slot) s->slotPrev[j] = -1;
            s->slotWriting[slot] = 1;
            s->slotReady[slot] = 0;
            s->slotPrev[slot] = -1;
            s->slotMidReady[slot] = 0;
            s->slotMidSeq[slot] = 0;
            s->slotMfxReady[slot] = 0;
            s->slotMfxSeq[slot] = 0;
            s->slotKind[slot] = MADEIRA_FG_AUTO_OPTICAL_FLOW;
            uint64_t seq = s->slotSeq[slot] = ++s->adaptSeqCounter;
            off = [MadeiraFGOffscreenDrawable new];
            off->_tex = s->adaptColor[slot];
            off->_layer = layer;
            off->_adaptState = s;
            off->_adaptSlot = slot;
            off->_adaptEpoch = s->epoch;
            off->_adaptSeq = seq;
            atomic_fetch_add_explicit(&g_offscreen_acquired, 1, memory_order_relaxed);
        }
        pthread_mutex_unlock(&s->adaptMu);
    }
    pthread_mutex_unlock(&g_fg_mu);
    return off;
}

static void clearFallbackScaler(void) {
    pthread_mutex_lock(&g_fallback_mu);
    fallbackScaler = nil;
    fallbackQueue = nil;
    pthread_mutex_unlock(&g_fallback_mu);
}

int madeira_fg_hook_enabled(void) {
    int live = atomic_load(&g_live);
    if (live >= 0) return live;
    const char *s = getenv("MADEIRA_FRAMEGEN");
    if (!s || !*s || *s == '0' || strcasecmp(s, "off") == 0 || strcasecmp(s, "false") == 0) return 0;
    if (strcmp(s, "2") == 0 || strcasecmp(s, "adaptive") == 0) return 2;
    if (strcmp(s, "3") == 0 || strcasecmp(s, "vt") == 0 || strcasecmp(s, "ai") == 0) return 3;
    if (strcmp(s, "4") == 0 || strcasecmp(s, "vt_adaptive") == 0 || strcasecmp(s, "ai_adaptive") == 0) return 4;
    if (strcmp(s, "5") == 0 || strcasecmp(s, "auto") == 0) return 5;
    return 1;
}
int madeira_fg_refresh_launch_mode(void) {
    pthread_mutex_lock(&g_fg_mu);
    int mode = madeira_fg_hook_enabled();
    atomic_store_explicit(&g_gpu_meter_auto_fg, mode == 5, memory_order_relaxed);
    pthread_mutex_unlock(&g_fg_mu);
    syncGpuMeterEnabled();
    return mode;
}
int madeira_fg_is_supported(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return 0;
    if (@available(iOS 26.0, macOS 26.0, *))
        if ([MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) return 1;
    return 1;
}
int madeira_fg_is_vt_supported(void) {
#if !TARGET_OS_SIMULATOR
    if (@available(iOS 26.0, macOS 26.0, *)) {
        return [VTLowLatencyFrameInterpolationConfiguration isSupported] ? 1 : 0;
    }
#endif
    return 0;
}
void madeira_fg_set_panel_hz(int hz) {
    atomic_store(&g_panel, hz >= 30 && hz <= 240 ? hz : 60);
}
static void releaseFrameGen(enum cs2_fg_event reason) {
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    old = g_fg;
    noteFG(old, reason);
    g_fg = nil;
    atomic_fetch_add(&g_epoch, 1);
    atomic_store(&g_pending_reset_history, 0);
    atomic_store_explicit(&g_gpu_meter_auto_fg, 0, memory_order_relaxed);
    atomic_store_explicit(&g_auto_active_submode, -1, memory_order_relaxed);
    atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_OFF, memory_order_relaxed);
    // Serialize disarm with setup. Otherwise a new state's first Present
    // can re-arm the layer between unlock and clear and lose its binding.
    clearOffscreenPool(YES);
    pthread_mutex_unlock(&g_fg_mu);
    syncGpuMeterEnabled();
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseVTResources(old);
    releaseScalerResources(old);
    if (old)
        dprintf(STDERR_FILENO, "[framegen] released GPU textures (memory pressure / idle)\n");
}
void madeira_fg_release_memory(void) {
    releaseFrameGen(CS2_RELEASE_MEMORY);
}

// DXMT calls this before publishing a new mode. Serialize only the final
// display submission, never nextDrawable or encoding, with this transition.
void madeira_fg_set_vsync_mode(int mode) {
    pthread_mutex_lock(&g_display_commit_mu);
    bool wasUncapped = atomic_exchange(&g_uncapped, mode == 2);
    pthread_mutex_unlock(&g_display_commit_mu);
    if (mode == 2 && !wasUncapped) releaseFrameGen(CS2_RELEASE_MODE);
}

static _Atomic int g_fg_thermal_state = 0;

static const char *fgThermalName(int state) {
    switch (state) {
    case 0: return "nominal";
    case 1: return "fair";
    case 2: return "serious";
    case 3: return "critical";
    default: return "unknown";
    }
}

static int fgRefreshThermalState(void) {
    int st = (int)[NSProcessInfo processInfo].thermalState;
    atomic_store_explicit(&g_fg_thermal_state, st, memory_order_relaxed);
    return st;
}

static void ensureThermalObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fgRefreshThermalState();
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            fgRefreshThermalState();
        }];
    });
}

static inline int adaptivePaceActive(MadeiraFGState *s) {
    return madeira_fg_adaptive_pace_active(
        s->adaptivePaceMode, atomic_load_explicit(&g_fg_thermal_state, memory_order_relaxed));
}

// MADEIRA_FRAMEGEN_DISP_INFLIGHT: max in-flight DisplayLink command buffers on
// displayQueue (1..2, default 2). CAMetalLayer provides 3 drawables (1 on screen,
// up to 2 in flight), so 2 lets tick N+1 encode while tick N finishes behind an
// 11-15 ms game CB without queueing 3 CBs or starving the game queue.
static int fgDispInFlightLimit(void) {
    return madeira_fg_disp_inflight_limit(getenv("MADEIRA_FRAMEGEN_DISP_INFLIGHT"));
}

void madeira_fg_on_memory_warning(void) {
    if (fgMemAutoEnabled()) {
        int hasResources = 0;
        pthread_mutex_lock(&g_fg_mu);
        if (g_fg) hasResources = 1;
        pthread_mutex_unlock(&g_fg_mu);
        if (!hasResources) {
            pthread_mutex_lock(&g_offscreen_mu);
            for (int i = 0; i < kOffscreenSlots; i++) {
                if (g_offscreen_tex[i]) { hasResources = 1; break; }
            }
            pthread_mutex_unlock(&g_offscreen_mu);
        }
        if (!hasResources) {
            pthread_mutex_lock(&g_fallback_mu);
            if (fallbackScaler) hasResources = 1;
            pthread_mutex_unlock(&g_fallback_mu);
        }
        if (!fgMemShouldReclaim(hasResources)) {
            atomic_store_explicit(&g_fg_paused_by_mem, 1, memory_order_relaxed);
            return;
        }
        atomic_store_explicit(&g_fg_paused_by_mem, 1, memory_order_relaxed);
    }
    madeira_fg_release_memory();
}

static void ensureMemoryWarningObserver(void) {
#if TARGET_OS_IOS
    static dispatch_once_t bgOnce;
    dispatch_once(&bgOnce, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            atomic_store_explicit(&g_fg_bg_inactive, 1, memory_order_release);
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            atomic_store_explicit(&g_fg_bg_inactive, 0, memory_order_release);
        }];
    });
    if (fgMemOwnsUIWarning())
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            cs2_diag_pressure(3);
            madeira_fg_on_memory_warning();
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
    atomic_store_explicit(&g_fg_paused_by_mem, 0, memory_order_relaxed);
    atomic_store(&g_fg_scene_cuts, 0);
    atomic_store(&g_live, -1);
    atomic_store(&g_offscreen_acquired, 0);
    atomic_store_explicit(&g_gpu_meter_auto_fg, 0, memory_order_relaxed);
    atomic_store_explicit(&g_auto_active_submode, -1, memory_order_relaxed);
    atomic_store_explicit(&g_hud_fg_hijacked, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_fg_presented, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_fg_generated, 0, memory_order_relaxed);
    atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_OFF, memory_order_relaxed);
    clearOffscreenPool(YES);
    pthread_mutex_unlock(&g_fg_mu);
    syncGpuMeterEnabled();
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseVTResources(old);
    releaseScalerResources(old);
}
void madeira_fg_set_live_enabled(int enabled) {
    int modeVal = enabled < 0 ? -1 : (enabled > 5 ? 5 : enabled);
    atomic_store(&g_live, modeVal);
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    // Submitted command buffers retain their textures until their GPU work ends.
    old = g_fg;
    g_fg = nil;
    atomic_fetch_add(&g_epoch, 1);
    noteFG(old, CS2_RELEASE_MODE);
    atomic_store(&g_pending_reset_history, 0);
    atomic_store_explicit(&g_gpu_meter_auto_fg, (modeVal == 5) ? 1 : 0, memory_order_relaxed);
    if (modeVal != 5) atomic_store_explicit(&g_auto_active_submode, -1, memory_order_relaxed);
    if (modeVal <= 0) atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_OFF, memory_order_relaxed);
    NSArray<CAMetalLayer *> *layers = g_layers.allObjects;
    clearOffscreenPool(!isAdaptiveMode(modeVal));
    pthread_mutex_unlock(&g_fg_mu);
    syncGpuMeterEnabled();
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseVTResources(old);
    releaseScalerResources(old);
    if (old && !madeira_fg_hook_enabled())
        dprintf(STDERR_FILENO, "[framegen] released GPU textures (memory pressure / idle)\n");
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

static inline MTLPixelFormat fgNonSrgbFormat(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
    case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
    default: return fmt;
    }
}
static inline BOOL fgIsSrgbFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB;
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
static id<MTLRenderPipelineState> adaptivePipeline(MadeiraFGState *s, MTLPixelFormat fmt) {
    id<MTLRenderPipelineState> p = s->adaptivePipelines[@(fmt)];
    if (p) return p;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [s->library newFunctionWithName:@"fg_present_vert"];
    d.fragmentFunction = [s->library newFunctionWithName:@"fg_adaptive_synth"];
    d.colorAttachments[0].pixelFormat = fmt;
    p = [s->device newRenderPipelineStateWithDescriptor:d error:nil];
    if (p) s->adaptivePipelines[@(fmt)] = p;
    return p;
}
static id<MTLRenderPipelineState> nv12PresentPipeline(MadeiraFGState *s, MTLPixelFormat fmt) {
    id<MTLRenderPipelineState> p = s->nv12PresentPipelines[@(fmt)];
    if (p) return p;
    MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
    BOOL dstSrgb = fgIsSrgbFormat(fmt);
    [fc setConstantValue:&dstSrgb type:MTLDataTypeBool atIndex:0];
    id<MTLFunction> frag = [s->library newFunctionWithName:@"fg_nv12_present_frag" constantValues:fc error:nil];
    if (!frag) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [s->library newFunctionWithName:@"fg_present_vert"];
    d.fragmentFunction = frag;
    d.colorAttachments[0].pixelFormat = fmt;
    p = [s->device newRenderPipelineStateWithDescriptor:d error:nil];
    if (p) s->nv12PresentPipelines[@(fmt)] = p;
    return p;
}

static MadeiraFGState *setup(id<MTLCommandBuffer> cb, CAMetalLayer *layer, id<MTLTexture> src, int fgMode, unsigned epoch) {
    MadeiraFGState *s = [MadeiraFGState new];
    s->device = cb.device; s->queue = cb.commandQueue; s->layer = layer;
    s->diagnosticSession = cs2_diag_token(layer);
    s->width = src.width; s->height = src.height; s->format = fgNonSrgbFormat(src.pixelFormat);
    s->outWidth = src.width; s->outHeight = src.height;
    s->inWidth = src.width; s->inHeight = src.height;
    s->fgMode = fgMode;
    s->requestedMode = fgMode;
    s->epoch = epoch;
    s->resetHud = 1;
    s->lastActive = s->lastGen = CACurrentMediaTime();

    if (isVTMode(fgMode)) {
        NSInteger maxDim = 1920, maxPix = 2073600;
        if (!madeira_fg_is_vt_supported()) {
            dprintf(STDERR_FILENO, "[framegen] VT ANE frame generation unsupported on this device/OS; passing through\n");
            s->vtUnsupported = YES;
            atomic_store(&s->vtState, FGVTStateFailed);
            return s;
        }
        if (!vtComputeWorkingSize(s->width, s->height, &s->vtWidth, &s->vtHeight, &maxDim, &maxPix)) {
            dprintf(STDERR_FILENO, "[framegen] VT ANE unsupported resolution %lux%lu (require dims >=64 with an even working size >=64, <=%ld, <=%ld px); falling back to pass-through\n",
                    (unsigned long)s->width, (unsigned long)s->height, (long)maxDim, (long)maxPix);
            s->vtUnsupported = YES;
            atomic_store(&s->vtState, FGVTStateFailed);
            return s;
        }
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.languageVersion = MTLLanguageVersion3_0;
        NSError *error = nil;
        s->library = [s->device newLibraryWithSource:@(g_fg_msl) options:opts error:&error];
        if (!s->library) { NSLog(@"[framegen] shader compile: %@", error); return nil; }
        int stepEnv = (int)envf("MADEIRA_FRAMEGEN_LUMA_STEP", 0);
        s->lumaStep = (stepEnv == 4 || stepEnv == 8) ? (NSUInteger)stepEnv : ((s->width > 1200 || s->height > 1200) ? 8 : 4);
        s->luma = kernel(s, @"fg_luma_down");
        s->down = kernel(s, @"fg_downsample_2x");
        s->scene = kernel(s, @"fg_scene_reduce");
        s->bgraToNv12 = kernel(s, @"fg_bgra_to_nv12");
        if (!s->luma || !s->down || !s->scene || !s->bgraToNv12) return nil;
        s->presentPipelines = [NSMutableDictionary dictionary];
        s->nv12PresentPipelines = [NSMutableDictionary dictionary];
        dispatch_queue_attr_t qAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        s->presentQueue = dispatch_queue_create("madeira.framegen.present", qAttr);
        atomic_init(&s->realToken, 0);
        atomic_init(&s->realPresented, 0);
        atomic_init(&s->realDropped, 0);
        atomic_init(&s->adaptiveClamped, 0);
        atomic_init(&s->lastRealWaitUs, 0);
        atomic_init(&s->gpuTimeUsEma, 4000);
        atomic_init(&s->lastGpuEndBits, 0);
        atomic_init(&s->dispSkipped, 0);
        atomic_init(&s->dispGpuInFlight, 0);
        s->maxDispInFlight = fgDispInFlightLimit();
        atomic_init(&s->dispGpuUsEma, 0);
        atomic_init(&s->paceSkipped, 0);
        atomic_init(&s->dispResampled, 0);
        atomic_init(&s->adaptResetRequested, false);
        atomic_init(&s->adaptDisplayHz, 0);
        s->adaptivePaceMode = madeira_fg_adaptive_pace_mode(getenv("MADEIRA_FRAMEGEN_ADAPTIVE_PACE"));
        ensureThermalObserver();
        atomic_init(&s->tickInFlight, false);
        atomic_init(&s->displayLinkArmed, false);
        MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        for (int i = 0; i < 2; i++) {
            for (int level = 0; level < 3; level++) {
                NSUInteger step = s->lumaStep << level;
                s->pyramid[i][level] = texture(s->device, MTLPixelFormatR16Float,
                    MAX(1, (s->width + step - 1) / step), MAX(1, (s->height + step - 1) / step), rw);
                if (!s->pyramid[i][level]) return nil;
            }
        }
#if !TARGET_OS_SIMULATOR
        if (@available(iOS 26.0, macOS 26.0, *)) {
            // Both AI modes only ever request the t=0.5 midpoint: one interpolated frame.
            VTLowLatencyFrameInterpolationConfiguration *vtCfg =
                [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:(NSInteger)s->vtWidth
                                                                            frameHeight:(NSInteger)s->vtHeight
                                                             numberOfInterpolatedFrames:1];
            if (!vtCfg) {
                dprintf(STDERR_FILENO, "[framegen] VT ANE configuration rejected %lux%lu (vt_res=%lux%lu); falling back to pass-through\n",
                        (unsigned long)s->width, (unsigned long)s->height,
                        (unsigned long)s->vtWidth, (unsigned long)s->vtHeight);
                s->vtUnsupported = YES;
                atomic_store(&s->vtState, FGVTStateFailed);
                return s;
            }
            CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, s->device, NULL, &s->vtTexCache);
            if (cr != kCVReturnSuccess || !s->vtTexCache) {
                s->vtUnsupported = YES;
                atomic_store(&s->vtState, FGVTStateFailed);
                return s;
            }
            int inSlots = (fgMode == 4) ? kAdaptiveSlots : 3;
            s->vtInSlotCount = inSlots;
            for (int i = 0; i < inSlots; i++) {
                if (!allocNV12Slot(s->vtTexCache, vtCfg.sourcePixelBufferAttributes, s->vtWidth, s->vtHeight, YES,
                                   &s->vtInPB[i], &s->vtInCVY[i], &s->vtInCVUV[i], &s->vtInY[i], &s->vtInUV[i])) {
                    freeNV12Pool(s);
                    s->vtUnsupported = YES;
                    atomic_store(&s->vtState, FGVTStateFailed);
                    return s;
                }
            }
            int outSlots = (fgMode == 4) ? kAdaptiveSlots : kVTOutputSlots;
            s->vtOutSlotCount = outSlots;
            for (int i = 0; i < outSlots; i++) {
                if (!allocNV12Slot(s->vtTexCache, vtCfg.destinationPixelBufferAttributes, s->vtWidth, s->vtHeight, NO,
                                   &s->vtOutPB[i], &s->vtOutCVY[i], &s->vtOutCVUV[i], &s->vtOutY[i], &s->vtOutUV[i])) {
                    freeNV12Pool(s);
                    s->vtUnsupported = YES;
                    atomic_store(&s->vtState, FGVTStateFailed);
                    return s;
                }
            }
            if (!nv12PresentPipeline(s, s->format)) {
                freeNV12Pool(s);
                return nil;
            }
            if (fgMode == 4) {
                s->displayQueue = [s->device newCommandQueue];
                s->flowQueue = [s->device newCommandQueue];
                s->adaptIngestEvent = [s->device newSharedEvent];
                if (!s->displayQueue || !s->flowQueue || !s->adaptIngestEvent) return nil;
                s->displayQueue.label = @"Madeira FG display";
                s->flowQueue.label = @"Madeira VT ingest";
                s->adaptIngestEvent.label = @"Madeira ingest ready";
                for (int i = 0; i < kAdaptiveSlots; i++) {
                    s->adaptColor[i] = texture(s->device, s->format, s->width, s->height,
                        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView);
                    s->adaptSceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
                    if (!s->adaptColor[i] || !s->adaptSceneBuf[i]) return nil;
                }
                pthread_mutex_lock(&g_offscreen_mu);
                g_adaptive_active_layer = layer;
                pthread_mutex_unlock(&g_offscreen_mu);
            } else {
                s->vtQueue = [s->device newCommandQueue];
                s->displayQueue = [s->device newCommandQueue];
                s->vtIngestEvent = [s->device newSharedEvent];
                s->vtDoneEvent = [s->device newSharedEvent];
                if (!s->vtQueue || !s->displayQueue || !s->vtIngestEvent || !s->vtDoneEvent) return nil;
                s->vtQueue.label = @"Madeira VT ANE";
                s->displayQueue.label = @"Madeira VT present";
                s->vtIngestEvent.label = @"Madeira VT ingest ready";
                s->vtDoneEvent.label = @"Madeira VT gen ready";
                for (int i = 0; i < 3; i++) {
                    s->hist[i] = texture(s->device, s->format, s->width, s->height,
                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
                    s->sceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
                    atomic_init(&s->busy[i], false);
                    if (!s->hist[i] || !s->sceneBuf[i]) return nil;
                }
            }
            // Warm up ANE model asynchronously so render/main thread never stalls.
            atomic_store_explicit(&s->vtState, FGVTStateIniting, memory_order_release);
            MadeiraFGState *initState = s;
            unsigned initEpoch = epoch;
            dispatch_async(vtInitQueue(), ^{ @autoreleasepool {
                if (initEpoch != atomic_load(&g_epoch)) {
                    atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                    return;
                }
                pthread_mutex_lock(&initState->vtMu);
                BOOL alreadyEnded = initState->vtEndRequested;
                pthread_mutex_unlock(&initState->vtMu);
                if (alreadyEnded) {
                    atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                    return;
                }
                double t0 = CACurrentMediaTime();
                VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
                NSError *vtErr = nil;
                BOOL ok = [proc startSessionWithConfiguration:vtCfg error:&vtErr];
                double loadMs = (CACurrentMediaTime() - t0) * 1000.0;
                if (!ok) {
                    dprintf(STDERR_FILENO, "[framegen] VT ANE startSession failed (%lux%lu vt_res=%lux%lu mode=%d %.1f ms): %s\n",
                            (unsigned long)initState->width, (unsigned long)initState->height,
                            (unsigned long)initState->vtWidth, (unsigned long)initState->vtHeight, initState->fgMode,
                            loadMs, vtErr ? vtErr.localizedDescription.UTF8String : "unknown");
                    atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                    return;
                }
                pthread_mutex_lock(&initState->vtMu);
                if (initEpoch != atomic_load(&g_epoch) || initState->vtEndRequested) {
                    initState->vtSessionEnded = YES;
                    pthread_mutex_unlock(&initState->vtMu);
                    [proc endSession];
                    atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                    return;
                }
                initState->vtProc = proc;
                atomic_store_explicit(&initState->vtLoadMsX10, (uint64_t)llround(fmax(0.0, loadMs) * 10.0), memory_order_relaxed);
                atomic_store_explicit(&initState->vtState, FGVTStateReady, memory_order_release);
                pthread_mutex_unlock(&initState->vtMu);
                dprintf(STDERR_FILENO, "[framegen] VT ANE session ready (%lux%lu mode=%d load=%.1f ms vt_res=%lux%lu)\n",
                        (unsigned long)initState->width, (unsigned long)initState->height, initState->fgMode, loadMs,
                        (unsigned long)initState->vtWidth, (unsigned long)initState->vtHeight);
            }});
            return s;
        }
#endif
        s->vtUnsupported = YES;
        atomic_store(&s->vtState, FGVTStateFailed);
        return s;
    }

    if (fgMode == 1 || fgMode == 5) {
        BOOL mfxOk = NO;
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if ([MTLFXFrameInterpolatorDescriptor supportsDevice:s->device]) {
                MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
                BOOL halfMotion = (s->width >= 800 && s->height >= 480) && envf("MADEIRA_FRAMEGEN_HALF_MOTION", 1) != 0;
                s->inWidth = halfMotion ? (s->width + 1) / 2 : s->width;
                s->inHeight = halfMotion ? (s->height + 1) / 2 : s->height;
                d.inputWidth = s->inWidth; d.inputHeight = s->inHeight;
                d.outputWidth = s->width; d.outputHeight = s->height;
                d.colorTextureFormat = d.outputTextureFormat = s->format;
                d.depthTextureFormat = MTLPixelFormatDepth32Float;
                d.motionTextureFormat = MTLPixelFormatRG16Float;
                s->interpolator = [d newFrameInterpolatorWithDevice:s->device];
                if (!s->interpolator && halfMotion) {
                    s->inWidth = s->width; s->inHeight = s->height;
                    d.inputWidth = s->width; d.inputHeight = s->height;
                    s->interpolator = [d newFrameInterpolatorWithDevice:s->device];
                }
                if (!s->interpolator) { d.uiTextureFormat = s->format; s->interpolator = [d newFrameInterpolatorWithDevice:s->device]; }
                mfxOk = (s->interpolator != nil);
            }
        }
        if (fgMode == 1 && !mfxOk) s->fgMode = 2; // graceful fallback to Adaptive Metal 3.0 shaders
    }

    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    NSError *error = nil;
    s->library = [s->device newLibraryWithSource:@(g_fg_msl) options:opts error:&error];
    if (!s->library) { NSLog(@"[framegen] shader compile: %@", error); return nil; }
    int stepEnv = (int)envf("MADEIRA_FRAMEGEN_LUMA_STEP", 0);
    s->lumaStep = (stepEnv == 4 || stepEnv == 8) ? (NSUInteger)stepEnv : ((s->width > 1200 || s->height > 1200) ? 8 : 4);
    s->luma = kernel(s, @"fg_luma_down"); s->down = kernel(s, @"fg_downsample_2x");
    s->scene = kernel(s, @"fg_scene_reduce"); s->coarse = kernel(s, @"fg_flow_coarse");
    s->refine8 = kernel(s, @"fg_flow_refine_8"); s->refine4 = kernel(s, @"fg_flow_refine_4_subpx");
    s->filter = kernel(s, @"fg_hud_and_filter"); s->hudDilate = kernel(s, @"fg_hud_dilate");
    s->upsample = kernel(s, @"fg_motion_upsample");
    if (s->fgMode == 5) s->bgraToNv12 = kernel(s, @"fg_bgra_to_nv12");
    if (!s->luma || !s->down || !s->scene || !s->coarse || !s->refine8 || !s->refine4 || !s->filter || !s->hudDilate || !s->upsample) return nil;
    s->presentPipelines = [NSMutableDictionary dictionary];
    s->adaptivePipelines = [NSMutableDictionary dictionary];
    if (s->fgMode == 5) s->nv12PresentPipelines = [NSMutableDictionary dictionary];
    dispatch_queue_attr_t qAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    s->presentQueue = dispatch_queue_create("madeira.framegen.present", qAttr);
    atomic_init(&s->realToken, 0);
    atomic_init(&s->realPresented, 0);
    atomic_init(&s->realDropped, 0);
    atomic_init(&s->adaptiveClamped, 0);
    atomic_init(&s->lastRealWaitUs, 0);
    atomic_init(&s->gpuTimeUsEma, 8000);
    atomic_init(&s->lastGpuEndBits, 0);
    atomic_init(&s->dispSkipped, 0);
    atomic_init(&s->dispGpuInFlight, 0);
    s->maxDispInFlight = fgDispInFlightLimit();
    atomic_init(&s->dispGpuUsEma, 0);
    atomic_init(&s->paceSkipped, 0);
    atomic_init(&s->dispResampled, 0);
    atomic_init(&s->adaptResetRequested, false);
    atomic_init(&s->adaptDisplayHz, 0);
    // MADEIRA_FRAMEGEN_ADAPTIVE_PACE: auto (default) enables redundant-synth
    // skipping and 120/80 Hz stepping only when iOS thermal state is serious or
    // critical (nominal/fair keep full interpolation); 0 forces always off; 1
    // forces always on.
    s->adaptivePaceMode = madeira_fg_adaptive_pace_mode(getenv("MADEIRA_FRAMEGEN_ADAPTIVE_PACE"));
    ensureThermalObserver();
    atomic_init(&s->tickInFlight, false);
    atomic_init(&s->displayLinkArmed, false);
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

    for (int i = 0; i < 2; i++) {
        for (int level = 0; level < 3; level++) {
            NSUInteger step = s->lumaStep << level;
            s->pyramid[i][level] = texture(s->device, MTLPixelFormatR16Float, MAX(1, (s->width+step-1)/step), MAX(1, (s->height+step-1)/step), rw);
            if (!s->pyramid[i][level]) return nil;
        }
        s->hud[i] = texture(s->device, MTLPixelFormatR8Unorm, s->pyramid[i][0].width, s->pyramid[i][0].height, rw);
        if (!s->hud[i]) return nil;
    }
    s->flow16 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][2].width, s->pyramid[0][2].height, rw);
    s->fwd8 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][1].width, s->pyramid[0][1].height, rw);
    s->raw4 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][0].width, s->pyramid[0][0].height, rw);
    if (!s->flow16 || !s->fwd8 || !s->raw4) return nil;

    if (s->fgMode == 2 || s->fgMode == 5) {
        s->displayQueue = [s->device newCommandQueue];
        s->flowQueue = [s->device newCommandQueue];
        s->adaptIngestEvent = [s->device newSharedEvent];
        if (!s->displayQueue || !s->flowQueue || !s->adaptIngestEvent) return nil;
        s->displayQueue.label = @"Madeira FG display";
        s->flowQueue.label = (s->fgMode == 5) ? @"Madeira auto framegen" : @"Madeira optical flow";
        s->adaptIngestEvent.label = @"Madeira ingest ready";
        MTLTextureUsage colorUsage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
            MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        if (s->fgMode == 5) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (s->interpolator) colorUsage |= s->interpolator.colorTextureUsage;
            }
        }
        for (int i = 0; i < kAdaptiveSlots; i++) {
            s->adaptColor[i] = texture(s->device, s->format, s->width, s->height, colorUsage);
            s->adaptClean4[i] = texture(s->device, MTLPixelFormatRG16Float, s->raw4.width, s->raw4.height, rw);
            s->adaptBwd8[i] = texture(s->device, MTLPixelFormatRG16Float, s->fwd8.width, s->fwd8.height, rw);
            s->adaptHud[i] = texture(s->device, MTLPixelFormatR8Unorm, s->raw4.width, s->raw4.height, rw);
            s->adaptSceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
            if (!s->adaptColor[i] || !s->adaptClean4[i] || !s->adaptBwd8[i] || !s->adaptHud[i] || !s->adaptSceneBuf[i]) return nil;
        }
        if (!adaptivePipeline(s, s->format)) return nil;
        if (s->fgMode == 5) {
            // Optional MetalFX 2x midpoint resources (<= 60 Hz path).
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (s->interpolator) {
                    s->motion = texture(s->device, MTLPixelFormatRG16Float, s->inWidth, s->inHeight,
                        s->interpolator.motionTextureUsage | MTLTextureUsageShaderWrite);
                    s->depth = texture(s->device, MTLPixelFormatDepth32Float, s->inWidth, s->inHeight,
                        s->interpolator.depthTextureUsage | MTLTextureUsageRenderTarget);
                    BOOL mfxAllOk = (s->motion != nil && s->depth != nil);
                    for (int i = 0; i < kAdaptiveSlots && mfxAllOk; i++) {
                        s->adaptMfxOut[i] = texture(s->device, s->format, s->width, s->height,
                            s->interpolator.outputTextureUsage | MTLTextureUsageShaderRead);
                        if (!s->adaptMfxOut[i]) mfxAllOk = NO;
                    }
                    if (!mfxAllOk) {
                        s->interpolator = nil;
                        s->motion = nil;
                        s->depth = nil;
                        for (int i = 0; i < kAdaptiveSlots; i++) s->adaptMfxOut[i] = nil;
                    }
                }
            }
            // Enable live GPU utilization metering (shared safely with PerformanceOverlay).
            atomic_store_explicit(&g_gpu_meter_auto_fg, 1, memory_order_relaxed);
            syncGpuMeterEnabled();
            sampleWinemetalGpuMeter(&s->autoLastMeterBusy, &s->autoLastMeterBufs);
            s->autoGpuPollTs = CACurrentMediaTime();
            // Optional ANE AI midpoint resources (60..100 Hz, GPU > 80% path).
            // Non-fatal: while ANE warms up (or if unsupported), Auto runs Optical Flow seamlessly.
#if !TARGET_OS_SIMULATOR
            if (@available(iOS 26.0, macOS 26.0, *)) {
                NSInteger maxDim = 1920, maxPix = 2073600;
                if (s->bgraToNv12 && madeira_fg_is_vt_supported() &&
                    vtComputeWorkingSize(s->width, s->height, &s->vtWidth, &s->vtHeight, &maxDim, &maxPix)) {
                    VTLowLatencyFrameInterpolationConfiguration *vtCfg =
                        [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:(NSInteger)s->vtWidth
                                                                                    frameHeight:(NSInteger)s->vtHeight
                                                                     numberOfInterpolatedFrames:1];
                    CVReturn cr = vtCfg
                        ? CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, s->device, NULL, &s->vtTexCache)
                        : kCVReturnError;
                    BOOL nv12Ok = (vtCfg != nil && cr == kCVReturnSuccess && s->vtTexCache != NULL &&
                                   nv12PresentPipeline(s, s->format) != nil);
                    if (nv12Ok) {
                        s->vtInSlotCount = kAdaptiveSlots;
                        for (int i = 0; i < kAdaptiveSlots && nv12Ok; i++) {
                            nv12Ok = allocNV12Slot(s->vtTexCache, vtCfg.sourcePixelBufferAttributes, s->vtWidth, s->vtHeight, YES,
                                                   &s->vtInPB[i], &s->vtInCVY[i], &s->vtInCVUV[i], &s->vtInY[i], &s->vtInUV[i]);
                        }
                        s->vtOutSlotCount = kAdaptiveSlots;
                        for (int i = 0; i < kAdaptiveSlots && nv12Ok; i++) {
                            nv12Ok = allocNV12Slot(s->vtTexCache, vtCfg.destinationPixelBufferAttributes, s->vtWidth, s->vtHeight, NO,
                                                   &s->vtOutPB[i], &s->vtOutCVY[i], &s->vtOutCVUV[i], &s->vtOutY[i], &s->vtOutUV[i]);
                        }
                    }
                    if (nv12Ok) {
                        atomic_store_explicit(&s->vtState, FGVTStateIniting, memory_order_release);
                        MadeiraFGState *initState = s;
                        unsigned initEpoch = epoch;
                        dispatch_async(vtInitQueue(), ^{ @autoreleasepool {
                            if (initEpoch != atomic_load(&g_epoch)) {
                                atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                                return;
                            }
                            pthread_mutex_lock(&initState->vtMu);
                            BOOL alreadyEnded = initState->vtEndRequested;
                            pthread_mutex_unlock(&initState->vtMu);
                            if (alreadyEnded) {
                                atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                                return;
                            }
                            double t0 = CACurrentMediaTime();
                            VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
                            NSError *vtErr = nil;
                            BOOL ok = [proc startSessionWithConfiguration:vtCfg error:&vtErr];
                            double loadMs = (CACurrentMediaTime() - t0) * 1000.0;
                            if (!ok) {
                                dprintf(STDERR_FILENO, "[framegen] VT ANE startSession failed (%lux%lu vt_res=%lux%lu mode=%d %.1f ms): %s\n",
                                        (unsigned long)initState->width, (unsigned long)initState->height,
                                        (unsigned long)initState->vtWidth, (unsigned long)initState->vtHeight, initState->fgMode,
                                        loadMs, vtErr ? vtErr.localizedDescription.UTF8String : "unknown");
                                atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                                return;
                            }
                            pthread_mutex_lock(&initState->vtMu);
                            if (initEpoch != atomic_load(&g_epoch) || initState->vtEndRequested) {
                                initState->vtSessionEnded = YES;
                                pthread_mutex_unlock(&initState->vtMu);
                                [proc endSession];
                                atomic_store_explicit(&initState->vtState, FGVTStateFailed, memory_order_release);
                                return;
                            }
                            initState->vtProc = proc;
                            atomic_store_explicit(&initState->vtLoadMsX10, (uint64_t)llround(fmax(0.0, loadMs) * 10.0), memory_order_relaxed);
                            atomic_store_explicit(&initState->vtState, FGVTStateReady, memory_order_release);
                            pthread_mutex_unlock(&initState->vtMu);
                            dprintf(STDERR_FILENO, "[framegen] VT ANE session ready (%lux%lu mode=%d load=%.1f ms vt_res=%lux%lu)\n",
                                    (unsigned long)initState->width, (unsigned long)initState->height, initState->fgMode, loadMs,
                                    (unsigned long)initState->vtWidth, (unsigned long)initState->vtHeight);
                        }});
                    } else {
                        freeNV12Pool(s);
                        atomic_store_explicit(&s->vtState, FGVTStateFailed, memory_order_release);
                    }
                } else {
                    atomic_store_explicit(&s->vtState, FGVTStateFailed, memory_order_release);
                }
            } else {
                atomic_store_explicit(&s->vtState, FGVTStateFailed, memory_order_release);
            }
#else
            atomic_store_explicit(&s->vtState, FGVTStateFailed, memory_order_release);
#endif
        }
        pthread_mutex_lock(&g_offscreen_mu);
        g_adaptive_active_layer = layer;
        pthread_mutex_unlock(&g_offscreen_mu);
        return s;
    }

    if (@available(iOS 26.0, macOS 26.0, *)) {
        for (int i = 0; i < 3; i++) {
            s->hist[i] = texture(s->device, s->format, s->width, s->height,
                s->interpolator.colorTextureUsage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
            if (!s->hist[i]) return nil;
        }
        s->hudDilated = texture(s->device, MTLPixelFormatR8Unorm, s->pyramid[0][0].width, s->pyramid[0][0].height, rw);
        s->bwd8 = texture(s->device, MTLPixelFormatRG16Float, s->pyramid[0][1].width, s->pyramid[0][1].height, rw);
        s->clean4 = texture(s->device, MTLPixelFormatRG16Float, s->raw4.width, s->raw4.height, rw);
        s->motion = texture(s->device, MTLPixelFormatRG16Float, s->inWidth, s->inHeight, s->interpolator.motionTextureUsage | MTLTextureUsageShaderWrite);
        s->depth = texture(s->device, MTLPixelFormatDepth32Float, s->inWidth, s->inHeight, s->interpolator.depthTextureUsage | MTLTextureUsageRenderTarget);
        // Output is only sampled by a render pass; no drawable needs ShaderWrite.
        s->out = texture(s->device, s->format, s->width, s->height, s->interpolator.outputTextureUsage | MTLTextureUsageShaderRead);
        for (int i = 0; i < 3; i++) {
            s->sceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
            atomic_init(&s->busy[i], false);
            if (!s->sceneBuf[i]) return nil;
        }
        if (!s->hudDilated || !s->bwd8 || !s->clean4 || !s->motion || !s->depth || !s->out) return nil;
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

static BOOL encodeGeneratedFrame(MadeiraFGState *s, id<MTLCommandBuffer> cb,
                                  id<MTLTexture> dst, id<MTLTexture> real,
                                  id<MTLBuffer> stats) {
    id<MTLTexture> target = dst;
    if (s->deferredUpscale) {
        if (!s->genResolved)
            s->genResolved = texture(s->device, s->format, s->width, s->height,
                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
        target = s->genResolved;
    }
    id<MTLRenderPipelineState> pipeline = target ? presentPipeline(s, target.pixelFormat) : nil;
    if (!pipeline) return NO;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:rp];
    if (!render) return NO;
    [render setRenderPipelineState:pipeline];
    [render setFragmentTexture:s->out atIndex:0];
    [render setFragmentTexture:real atIndex:1];
    [render setFragmentBuffer:stats offset:0 atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    return !s->deferredUpscale || (madeira_fsr_encode_to_output &&
        madeira_fsr_encode_to_output(s->device, cb, target, dst, s->width, s->height,
            s->outWidth, s->outHeight, 0, nil, &s->genScaler));
}

// Renders the ANE NV12 frame (any working size) straight into the final drawable in one
// pass. Only pixel-art upscalers (nearest/area) keep the 2-pass resolve + upscale path.
static BOOL encodeNV12GeneratedFrame(MadeiraFGState *s, id<MTLCommandBuffer> cb,
                                      id<MTLTexture> dst, id<MTLTexture> yTex,
                                      id<MTLTexture> uvTex, id<MTLTexture> real,
                                      id<MTLBuffer> stats, id __strong *scalerSlot) {
    BOOL needUpscale = s->deferredUpscale;
    BOOL pixelArtTwoPass = needUpscale && madeira_fsr_is_pixel_art_backend && madeira_fsr_is_pixel_art_backend();
    id<MTLTexture> target = dst;
    if (pixelArtTwoPass) {
        if (!s->genResolved)
            s->genResolved = texture(s->device, s->format, s->width, s->height,
                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
        target = s->genResolved;
    }
    pthread_mutex_lock(&s->adaptMu);
    id<MTLRenderPipelineState> pipeline = target ? nv12PresentPipeline(s, target.pixelFormat) : nil;
    pthread_mutex_unlock(&s->adaptMu);
    if (!pipeline) return NO;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:rp];
    if (!render) return NO;
    [render setRenderPipelineState:pipeline];
    [render setFragmentTexture:yTex atIndex:0];
    [render setFragmentTexture:uvTex atIndex:1];
    [render setFragmentTexture:real atIndex:2];
    [render setFragmentBuffer:stats offset:0 atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    return !pixelArtTwoPass || (madeira_fsr_encode_to_output &&
        madeira_fsr_encode_to_output(s->device, cb, target, dst, s->width, s->height,
            s->outWidth, s->outHeight, 0, nil, scalerSlot));
}

#if !TARGET_OS_SIMULATOR
static void vtAsyncFinish(MadeiraFGState *state, int prevSlot, int curSlot, BOOL endUse) API_AVAILABLE(ios(26.0), macos(26.0)) {
    pthread_mutex_lock(&state->adaptMu);
    if (state->slotReaders[prevSlot] > 0) state->slotReaders[prevSlot]--;
    if (state->slotReaders[curSlot] > 0) state->slotReaders[curSlot]--;
    pthread_mutex_unlock(&state->adaptMu);
    atomic_store_explicit(&state->vtAsyncInFlight, false, memory_order_release);
    if (endUse) vtEndUse(state);
}

// Mode 4: pre-synthesizes the t=0.5 midpoint of (prevSlot -> curSlot) on the ANE right after
// the newest real frame becomes ready. Pure VT async processing: no Metal command buffer, so
// the 120 Hz DisplayLink never waits on ANE latency. Caller already pinned both slots
// (slotReaders) and won vtAsyncInFlight; every exit path below returns both.
static void vtLaunchAsyncMidpoint(MadeiraFGState *state, unsigned epoch, int prevSlot, int curSlot,
                                  uint64_t mySeq, CVPixelBufferRef prevPB, CVPixelBufferRef curPB,
                                  CVPixelBufferRef dstPB, int64_t ptsBase) API_AVAILABLE(ios(26.0), macos(26.0)) {
    // vtMu is only taken here, after adaptMu was released (never nested).
    VTFrameProcessor *proc = vtBeginUse(state);
    if (!proc || !prevPB || !curPB || !dstPB) {
        vtAsyncFinish(state, prevSlot, curSlot, proc != nil);
        return;
    }
    dispatch_async(vtAsyncQueue(), ^{ @autoreleasepool {
        if (epoch != atomic_load(&g_epoch)) {
            vtAsyncFinish(state, prevSlot, curSlot, YES);
            return;
        }
        VTFrameProcessorFrame *fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:prevPB
                                                               presentationTimeStamp:fgMakeCMTime(ptsBase, 600)];
        VTFrameProcessorFrame *fCur = [[VTFrameProcessorFrame alloc] initWithBuffer:curPB
                                                              presentationTimeStamp:fgMakeCMTime(ptsBase + 2, 600)];
        VTFrameProcessorFrame *fDst = [[VTFrameProcessorFrame alloc] initWithBuffer:dstPB
                                                              presentationTimeStamp:fgMakeCMTime(ptsBase + 1, 600)];
        VTLowLatencyFrameInterpolationParameters *vtParams = (fPrev && fCur && fDst)
            ? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCur
                                                                      previousFrame:fPrev
                                                                 interpolationPhase:@[@0.5f]
                                                                  destinationFrames:@[fDst]]
            : nil;
        if (!vtParams) {
            vtAsyncFinish(state, prevSlot, curSlot, YES);
            return;
        }
        double vtStartWall = CACurrentMediaTime();
        [proc processWithParameters:vtParams
                  completionHandler:^(__unused id<VTFrameProcessorParameters> doneParams, NSError *vtErr) {
            if (!vtErr) {
                double vtUs = (CACurrentMediaTime() - vtStartWall) * 1e6;
                if (vtUs > 0 && vtUs < 200000) {
                    uint64_t oldVt = atomic_load_explicit(&state->vtTimeUsEma, memory_order_relaxed);
                    atomic_store_explicit(&state->vtTimeUsEma, oldVt ? (uint64_t)(oldVt * .85 + vtUs * .15) : (uint64_t)vtUs,
                                          memory_order_relaxed);
                }
            }
            pthread_mutex_lock(&state->adaptMu);
            if (!vtErr && epoch == atomic_load(&g_epoch) &&
                state->slotSeq[curSlot] == mySeq && state->slotReady[curSlot]) {
                state->slotMidReady[curSlot] = 1;
                state->slotMidSeq[curSlot] = mySeq;
            }
            if (state->slotReaders[prevSlot] > 0) state->slotReaders[prevSlot]--;
            if (state->slotReaders[curSlot] > 0) state->slotReaders[curSlot]--;
            pthread_mutex_unlock(&state->adaptMu);
            atomic_store_explicit(&state->vtAsyncInFlight, false, memory_order_release);
            vtEndUse(state);
        }];
    }});
}
#endif

static id<MTLTexture> fgBlitViewForTarget(id<MTLTexture> src, MTLPixelFormat dstFmt) {
    if (!src || src.pixelFormat == dstFmt) return src;
    if (src.usage & MTLTextureUsagePixelFormatView) {
        id<MTLTexture> view = [src newTextureViewWithPixelFormat:dstFmt];
        if (view) return view;
    }
    return src;
}

// Acquires a real CAMetalDrawable without holding adaptMu or slotReaders so
// game submissions can recycle slots freely if CoreAnimation blocks across a
// VSync boundary. Tracks in_next_drawable under tickMu so arriving 120 Hz ticks
// coalesce cleanly and returns a fresh re-sample timestamp whenever waiting
// exceeds 2 ms or a newer DisplayLink tick arrived during the wait.
static id<CAMetalDrawable> acquireAdaptiveDrawable(MadeiraFGState *state, double sampleNow,
                                                   double *outEffectiveNow) {
    if (outEffectiveNow) *outEffectiveNow = sampleNow;
    if (atomic_load_explicit(&g_fg_bg_inactive, memory_order_acquire)) return nil;
    CAMetalLayer *capturedLayer = state->layer;
    if (!capturedLayer) return nil;

    pthread_mutex_lock(&state->tickMu);
    madeira_fg_tick_sched_enter_next_drawable(&state->tickSched);
    pthread_mutex_unlock(&state->tickMu);

    double w0 = CACurrentMediaTime();
    id<CAMetalDrawable> dispDrawable = realNextDrawable(capturedLayer);
    double rWait = CACurrentMediaTime() - w0;

    pthread_mutex_lock(&state->tickMu);
    double latestTickTs = madeira_fg_tick_sched_leave_next_drawable(&state->tickSched);
    pthread_mutex_unlock(&state->tickMu);

    atomic_store_explicit(&state->lastRealWaitUs, (uint64_t)(fmax(0.0, rWait) * 1e6), memory_order_relaxed);
    BOOL matchingSize = dispDrawable &&
        ((dispDrawable.texture.width == state->width && dispDrawable.texture.height == state->height) ||
         (state->deferredUpscale && dispDrawable.texture.width == state->outWidth && dispDrawable.texture.height == state->outHeight));
    if (!dispDrawable || state->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0 || !matchingSize) {
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropNoDraw, 1, memory_order_relaxed);
        return nil;
    }
    double effNow = madeira_fg_adaptive_resample_time(sampleNow, rWait, latestTickTs);
    if (effNow > sampleNow + 1e-9) {
        atomic_fetch_add_explicit(&state->dispResampled, 1, memory_order_relaxed);
    }
    if (outEffectiveNow) *outEffectiveNow = effNow;
    return dispDrawable;
}

static BOOL commitDisplay(MadeiraFGState *state, id<MTLCommandBuffer> cb,
                          id<CAMetalDrawable> drawable, double targetTime) {
    pthread_mutex_lock(&g_display_commit_mu);
    BOOL active = !atomic_load(&g_uncapped) &&
                  !atomic_load_explicit(&g_fg_bg_inactive, memory_order_acquire) &&
                  state->epoch == atomic_load(&g_epoch);
    if (active) {
        if (targetTime > 0 && targetTime > CACurrentMediaTime() + 0.001)
            [cb presentDrawable:drawable atTime:targetTime];
        else
            [cb presentDrawable:drawable];
        [cb commit];
    }
    pthread_mutex_unlock(&g_display_commit_mu);
    return active;
}

// Mode 4 DisplayLink tick: never touches the ANE. Shows the pre-synthesized ANE midpoint
// when it is ready for the sampled pair, otherwise the nearest real frame. Each distinct
// frame is encoded once (repeat ticks are skipped, so MetalFX never re-runs on a held frame).
static void renderAdaptiveTickVT(MadeiraFGState *state, double sampleNow) {
    id<MTLTexture> prevCol = nil, curCol = nil, directSrc = nil, midY = nil, midUV = nil;
    id<MTLBuffer> sceneBuf = nil;
    int s0 = -1, s1 = -1;
    uint64_t curSeq = 0, targetRealSeq = 0;
    BOOL useMid = NO;

    // Phase 1: Read-only peek under adaptMu so held/paced ticks skip BEFORE
    // acquiring a CAMetalDrawable (never acquire & abandon a drawable).
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample peek = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        sampleNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (peek.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double nowPeek = CACurrentMediaTime();
    // slotReady[peek.cur_slot] is true, so GPU completion guarantees coherent stats.
    BOOL peekCut = (((FGSceneStats *)state->adaptSceneBuf[peek.cur_slot].contents)->sceneCut > 0.5f);
    uint64_t peekSeq = state->slotSeq[peek.cur_slot];
    BOOL peekPairUsable = (peek.prev_slot != peek.cur_slot && !peekCut);
    BOOL peekUseMid = (peekPairUsable && peek.t > 0.25 && peek.t < 0.75 &&
                       state->slotMidReady[peek.cur_slot] && state->slotMidSeq[peek.cur_slot] == peekSeq &&
                       state->vtOutY[peek.cur_slot] != nil && state->vtOutUV[peek.cur_slot] != nil);
    if (peekUseMid) {
        if (state->adaptLastPresentedMidSeq == peekSeq &&
            state->adaptLastPresentedTs > 0 && (nowPeek - state->adaptLastPresentedTs) < 0.5) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
            return;
        }
        unsigned synthCount = state->adaptSynthSeq == peekSeq ? state->adaptSynthCountForSeq : 0;
        if (madeira_fg_adaptive_skip_synth(
                adaptivePaceActive(state), state->adaptEmaDt,
                (double)atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed) / 1000.0,
                synthCount, peek.t)) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->paceSkipped, 1, memory_order_relaxed);
            return;
        }
    } else {
        BOOL peekUsePrev = (peekPairUsable && peek.t < 0.5);
        uint64_t peekTargetRealSeq = peekUsePrev ? state->slotSeq[peek.prev_slot] : peekSeq;
        // Avoid re-running 120Hz upscaling on an unchanged real frame. Refresh every 0.5s when idle.
        if (state->adaptLastPresentedRealSeq == peekTargetRealSeq &&
            state->adaptLastPresentedTs > 0 && (nowPeek - state->adaptLastPresentedTs) < 0.5) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
            return;
        }
    }
    pthread_mutex_unlock(&state->adaptMu);

    // Phase 2: Acquire drawable without holding adaptMu or pinning slotReaders.
    double effectiveNow = sampleNow;
    id<CAMetalDrawable> dispDrawable = acquireAdaptiveDrawable(state, sampleNow, &effectiveNow);
    if (!dispDrawable) return;

    // Phase 3: Re-sample with fresh post-wait timestamp, commit pacing, and pin readers.
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample sample = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        effectiveNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (sample.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double now = CACurrentMediaTime();
    BOOL isCutEarly = (((FGSceneStats *)state->adaptSceneBuf[sample.cur_slot].contents)->sceneCut > 0.5f);
    uint64_t sampleSeq = state->slotSeq[sample.cur_slot];
    BOOL pairUsable = (sample.prev_slot != sample.cur_slot && !isCutEarly);
    useMid = (pairUsable && sample.t > 0.25 && sample.t < 0.75 &&
              state->slotMidReady[sample.cur_slot] && state->slotMidSeq[sample.cur_slot] == sampleSeq &&
              state->vtOutY[sample.cur_slot] != nil && state->vtOutUV[sample.cur_slot] != nil);
    BOOL usePrev = (!useMid && pairUsable && sample.t < 0.5);
    targetRealSeq = useMid ? 0 : (usePrev ? state->slotSeq[sample.prev_slot] : sampleSeq);
    state->adaptLag = sample.lag;
    state->adaptDispTime = sample.disp_time;
    s0 = sample.prev_slot;
    s1 = sample.cur_slot;
    state->adaptPinnedPrev = s0;
    state->adaptPinnedCur = s1;
    // Readers keep both slots (and vtOutPB[s1]) from being recycled until dispCb completes.
    state->slotReaders[s0]++;
    if (s1 != s0) state->slotReaders[s1]++;
    prevCol = state->adaptColor[s0];
    curCol = state->adaptColor[s1];
    directSrc = usePrev ? prevCol : curCol;
    sceneBuf = state->adaptSceneBuf[s1];
    curSeq = sampleSeq;
    if (useMid) {
        midY = state->vtOutY[s1];
        midUV = state->vtOutUV[s1];
    }
    pthread_mutex_unlock(&state->adaptMu);
    if (sample.clamped) atomic_fetch_add_explicit(&state->adaptiveClamped, 1, memory_order_relaxed);

    void (^releaseReaders)(void) = ^{
        pthread_mutex_lock(&state->adaptMu);
        if (state->slotReaders[s0] > 0) state->slotReaders[s0]--;
        if (s1 != s0 && state->slotReaders[s1] > 0) state->slotReaders[s1]--;
        pthread_mutex_unlock(&state->adaptMu);
    };

    if ((useMid && (!midY || !midUV)) || (!useMid && !directSrc)) { releaseReaders(); return; }
    id<MTLCommandBuffer> dispCb = [state->displayQueue commandBuffer];
    if (!dispCb) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    id<MTLTexture> dstTex = dispDrawable.texture;
    BOOL needUpscale = (dstTex.width != state->width || dstTex.height != state->height);
    BOOL encoded = NO;
    if (useMid) {
        // 1-pass: NV12 midpoint (ANE working size) -> final drawable resolution. Only
        // pixel-art upscalers keep the resolve + upscale 2-pass path.
        BOOL pixelArtTwoPass = needUpscale && madeira_fsr_is_pixel_art_backend && madeira_fsr_is_pixel_art_backend();
        id<MTLTexture> target = dstTex;
        if (pixelArtTwoPass) {
            if (!state->adaptSynthOut)
                state->adaptSynthOut = texture(state->device, state->format, state->width, state->height,
                    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
            target = state->adaptSynthOut;
        }
        pthread_mutex_lock(&state->adaptMu);
        id<MTLRenderPipelineState> pipe = target ? nv12PresentPipeline(state, target.pixelFormat) : nil;
        pthread_mutex_unlock(&state->adaptMu);
        if (pipe) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = target;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [dispCb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pipe];
            [enc setFragmentTexture:midY atIndex:0];
            [enc setFragmentTexture:midUV atIndex:1];
            [enc setFragmentTexture:curCol atIndex:2];
            [enc setFragmentBuffer:sceneBuf offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            encoded = (enc != nil);
            if (pixelArtTwoPass) {
                encoded = encoded && madeira_fsr_encode_to_output &&
                    madeira_fsr_encode_to_output(state->device, dispCb, target, dstTex,
                        state->width, state->height, dstTex.width, dstTex.height,
                        0, nil, &state->displayScaler);
            }
        }
    } else if (needUpscale) {
        // Real frames always keep the full upscaler (e.g. MetalFX 1.5x) quality.
        encoded = madeira_fsr_encode_to_output &&
            madeira_fsr_encode_to_output(state->device, dispCb, directSrc, dstTex,
                state->width, state->height, dstTex.width, dstTex.height,
                0, nil, &state->displayScaler);
    } else if (fgNonSrgbFormat(directSrc.pixelFormat) == fgNonSrgbFormat(dstTex.pixelFormat)) {
        id<MTLBlitCommandEncoder> blit = [dispCb blitCommandEncoder];
        [blit copyFromTexture:fgBlitViewForTarget(directSrc, dstTex.pixelFormat) toTexture:dstTex];
        [blit endEncoding];
        encoded = (blit != nil);
    } else {
        pthread_mutex_lock(&state->adaptMu);
        id<MTLRenderPipelineState> pipe = presentPipeline(state, dstTex.pixelFormat);
        pthread_mutex_unlock(&state->adaptMu);
        if (pipe) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [dispCb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pipe];
            [enc setFragmentTexture:directSrc atIndex:0];
            [enc setFragmentTexture:directSrc atIndex:1];
            [enc setFragmentBuffer:sceneBuf offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            encoded = (enc != nil);
        }
    }
    if (!encoded) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
    [dispCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        noteCommandError(state, finished);
        double us = (finished.GPUEndTime - finished.GPUStartTime) * 1e6;
        if (finished.status == MTLCommandBufferStatusCompleted && us > 0 && us < 100000) {
            uint64_t old = atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed);
            atomic_store_explicit(&state->dispGpuUsEma, old ? (uint64_t)(old * .85 + us * .15) : (uint64_t)us,
                                  memory_order_relaxed);
        }
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
    }];
    if (!commitDisplay(state, dispCb, dispDrawable, 0)) {
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
        return;
    }
    atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
    if (useMid) {
        atomic_fetch_add_explicit(&state->vtMidShown, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
    }
    pthread_mutex_lock(&state->adaptMu);
    state->adaptLastPresentedSeq = curSeq;
    state->adaptLastPresentedTs = now;
    if (state->adaptSynthSeq != curSeq) {
        state->adaptSynthSeq = curSeq;
        state->adaptSynthCountForSeq = 0;
    }
    if (useMid) {
        state->adaptSynthCountForSeq++;
        state->adaptLastPresentedMidSeq = curSeq;
        state->adaptLastPresentedRealSeq = 0;
    } else {
        state->adaptLastPresentedRealSeq = targetRealSeq;
        state->adaptLastPresentedMidSeq = 0;
    }
    pthread_mutex_unlock(&state->adaptMu);
    atomic_fetch_add(&state->realPresented, 1);
}

// Mode 5 (Smart Auto) DisplayLink tick when the sampled slot was produced by MetalFX 2x:
// shows the pre-synthesized full-res MetalFX midpoint (adaptMfxOut[s1]) when ready, else
// the nearest real frame, deduplicating held frames cleanly.
static void renderAdaptiveTickMfx(MadeiraFGState *state, double sampleNow) {
    id<MTLTexture> prevCol = nil, curCol = nil, directSrc = nil, mfxOut = nil;
    id<MTLBuffer> sceneBuf = nil;
    int s0 = -1, s1 = -1;
    uint64_t curSeq = 0, targetRealSeq = 0;
    BOOL useMid = NO;

    // Phase 1: Read-only peek under adaptMu (skip held/paced frames before acquiring a drawable).
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample peek = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        sampleNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (peek.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double nowPeek = CACurrentMediaTime();
    BOOL peekCut = (((FGSceneStats *)state->adaptSceneBuf[peek.cur_slot].contents)->sceneCut > 0.5f);
    uint64_t peekSeq = state->slotSeq[peek.cur_slot];
    BOOL peekPairUsable = (peek.prev_slot != peek.cur_slot && !peekCut);
    BOOL peekUseMid = (peekPairUsable && peek.t > 0.25 && peek.t < 0.75 &&
                       state->slotMfxReady[peek.cur_slot] && state->slotMfxSeq[peek.cur_slot] == peekSeq &&
                       state->adaptMfxOut[peek.cur_slot] != nil);
    if (peekUseMid) {
        if (state->adaptLastPresentedMidSeq == peekSeq &&
            state->adaptLastPresentedTs > 0 && (nowPeek - state->adaptLastPresentedTs) < 0.5) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
            return;
        }
        unsigned synthCount = state->adaptSynthSeq == peekSeq ? state->adaptSynthCountForSeq : 0;
        if (madeira_fg_adaptive_skip_synth(
                adaptivePaceActive(state), state->adaptEmaDt,
                (double)atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed) / 1000.0,
                synthCount, peek.t)) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->paceSkipped, 1, memory_order_relaxed);
            return;
        }
    } else {
        BOOL peekUsePrev = (peekPairUsable && peek.t < 0.5);
        uint64_t peekTargetRealSeq = peekUsePrev ? state->slotSeq[peek.prev_slot] : peekSeq;
        if (state->adaptLastPresentedRealSeq == peekTargetRealSeq &&
            state->adaptLastPresentedTs > 0 && (nowPeek - state->adaptLastPresentedTs) < 0.5) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
            return;
        }
    }
    pthread_mutex_unlock(&state->adaptMu);

    // Phase 2: Acquire drawable without holding adaptMu or pinning slotReaders.
    double effectiveNow = sampleNow;
    id<CAMetalDrawable> dispDrawable = acquireAdaptiveDrawable(state, sampleNow, &effectiveNow);
    if (!dispDrawable) return;

    // Phase 3: Re-sample with fresh post-wait timestamp, commit pacing, and pin readers.
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample sample = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        effectiveNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (sample.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double now = CACurrentMediaTime();
    BOOL isCutEarly = (((FGSceneStats *)state->adaptSceneBuf[sample.cur_slot].contents)->sceneCut > 0.5f);
    uint64_t sampleSeq = state->slotSeq[sample.cur_slot];
    BOOL pairUsable = (sample.prev_slot != sample.cur_slot && !isCutEarly);
    useMid = (pairUsable && sample.t > 0.25 && sample.t < 0.75 &&
              state->slotMfxReady[sample.cur_slot] && state->slotMfxSeq[sample.cur_slot] == sampleSeq &&
              state->adaptMfxOut[sample.cur_slot] != nil);
    BOOL usePrev = (!useMid && pairUsable && sample.t < 0.5);
    targetRealSeq = useMid ? 0 : (usePrev ? state->slotSeq[sample.prev_slot] : sampleSeq);
    state->adaptLag = sample.lag;
    state->adaptDispTime = sample.disp_time;
    s0 = sample.prev_slot;
    s1 = sample.cur_slot;
    state->adaptPinnedPrev = s0;
    state->adaptPinnedCur = s1;
    state->slotReaders[s0]++;
    if (s1 != s0) state->slotReaders[s1]++;
    prevCol = state->adaptColor[s0];
    curCol = state->adaptColor[s1];
    directSrc = usePrev ? prevCol : curCol;
    sceneBuf = state->adaptSceneBuf[s1];
    curSeq = sampleSeq;
    if (useMid) mfxOut = state->adaptMfxOut[s1];
    pthread_mutex_unlock(&state->adaptMu);
    if (sample.clamped) atomic_fetch_add_explicit(&state->adaptiveClamped, 1, memory_order_relaxed);

    void (^releaseReaders)(void) = ^{
        pthread_mutex_lock(&state->adaptMu);
        if (state->slotReaders[s0] > 0) state->slotReaders[s0]--;
        if (s1 != s0 && state->slotReaders[s1] > 0) state->slotReaders[s1]--;
        pthread_mutex_unlock(&state->adaptMu);
    };

    id<MTLTexture> srcTex = useMid ? mfxOut : directSrc;
    if (!srcTex) { releaseReaders(); return; }
    id<MTLCommandBuffer> dispCb = [state->displayQueue commandBuffer];
    if (!dispCb) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    id<MTLTexture> dstTex = dispDrawable.texture;
    BOOL needUpscale = (dstTex.width != state->width || dstTex.height != state->height);
    BOOL encoded = NO;
    if (needUpscale && madeira_fsr_encode_to_output) {
        encoded = madeira_fsr_encode_to_output(state->device, dispCb, srcTex, dstTex,
            state->width, state->height, dstTex.width, dstTex.height,
            0, nil, &state->displayScaler);
    } else if (!needUpscale && fgNonSrgbFormat(srcTex.pixelFormat) == fgNonSrgbFormat(dstTex.pixelFormat)) {
        id<MTLBlitCommandEncoder> blit = [dispCb blitCommandEncoder];
        [blit copyFromTexture:fgBlitViewForTarget(srcTex, dstTex.pixelFormat) toTexture:dstTex];
        [blit endEncoding];
        encoded = (blit != nil);
    } else {
        pthread_mutex_lock(&state->adaptMu);
        id<MTLRenderPipelineState> pipe = presentPipeline(state, dstTex.pixelFormat);
        pthread_mutex_unlock(&state->adaptMu);
        if (pipe) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [dispCb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pipe];
            [enc setFragmentTexture:srcTex atIndex:0];
            [enc setFragmentTexture:curCol atIndex:1];
            [enc setFragmentBuffer:sceneBuf offset:0 atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            encoded = (enc != nil);
        }
    }
    if (!encoded) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
    [dispCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        noteCommandError(state, finished);
        double us = (finished.GPUEndTime - finished.GPUStartTime) * 1e6;
        if (finished.status == MTLCommandBufferStatusCompleted && us > 0 && us < 100000) {
            uint64_t old = atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed);
            atomic_store_explicit(&state->dispGpuUsEma, old ? (uint64_t)(old * .85 + us * .15) : (uint64_t)us,
                                  memory_order_relaxed);
        }
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
    }];
    if (!commitDisplay(state, dispCb, dispDrawable, 0)) {
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
        return;
    }
    atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
    if (useMid) {
        atomic_fetch_add_explicit(&state->mfxMidShown, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
    }
    pthread_mutex_lock(&state->adaptMu);
    state->adaptLastPresentedSeq = curSeq;
    state->adaptLastPresentedTs = now;
    if (state->adaptSynthSeq != curSeq) {
        state->adaptSynthSeq = curSeq;
        state->adaptSynthCountForSeq = 0;
    }
    if (useMid) {
        state->adaptSynthCountForSeq++;
        state->adaptLastPresentedMidSeq = curSeq;
        state->adaptLastPresentedRealSeq = 0;
    } else {
        state->adaptLastPresentedRealSeq = targetRealSeq;
        state->adaptLastPresentedMidSeq = 0;
    }
    pthread_mutex_unlock(&state->adaptMu);
    atomic_fetch_add(&state->realPresented, 1);
}

static void renderAdaptiveTick(MadeiraFGState *state, double sampleNow) __attribute__((unused));
static void renderAdaptiveTick(MadeiraFGState *state, double sampleNow) {
    if (!state || state->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0) return;
    if (state->fgMode == 4) {
        renderAdaptiveTickVT(state, sampleNow);
        return;
    }
    if (isAutoMode(state->fgMode)) {
        int kind = MADEIRA_FG_AUTO_OPTICAL_FLOW;
        BOOL hasSlot = NO;
        pthread_mutex_lock(&state->adaptMu);
        MadeiraFGAdaptiveSample peek = madeira_fg_adaptive_sample(
            state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
            sampleNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
        if (peek.cur_slot >= 0) {
            kind = state->slotKind[peek.cur_slot];
            hasSlot = YES;
        }
        pthread_mutex_unlock(&state->adaptMu);
        if (!hasSlot) return;
        if (kind == MADEIRA_FG_AUTO_AI) {
            renderAdaptiveTickVT(state, sampleNow);
            return;
        }
        if (kind == MADEIRA_FG_AUTO_METALFX) {
            renderAdaptiveTickMfx(state, sampleNow);
            return;
        }
    }
    id<MTLTexture> prevCol = nil, curCol = nil, fwdFlow = nil, bwdFlow = nil, hudMask = nil;
    id<MTLBuffer> sceneBuf = nil;
    int s0 = -1, s1 = -1;
    uint64_t prevSeq = 0, curSeq = 0;
    double tVal = 1.0;
    float mvScale = 1.0f, bwdScale = 2.0f, hudStrength = 1.0f;
    int lumaStep = (int)state->lumaStep;
    BOOL slotIsOpticalFlow = YES;

    // Phase 1: Read-only peek under adaptMu so held/paced ticks skip BEFORE
    // acquiring a CAMetalDrawable (never acquire & abandon a drawable).
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample peek = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        sampleNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (peek.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double nowPeek = CACurrentMediaTime();
    // slotReady[peek.cur_slot] is true, so GPU completion guarantees coherent stats.
    BOOL peekSlotIsOF = (state->fgMode != 5 || state->slotKind[peek.cur_slot] == MADEIRA_FG_AUTO_OPTICAL_FLOW);
    BOOL peekCut = !peekSlotIsOF || (((FGSceneStats *)state->adaptSceneBuf[peek.cur_slot].contents)->sceneCut > 0.5f);
    BOOL peekWillRealCur = (peek.prev_slot == peek.cur_slot || peekCut || peek.t >= 0.94);
    BOOL peekWillRealPrev = (!peekWillRealCur && peek.t <= 0.06);
    uint64_t peekSeq = state->slotSeq[peek.cur_slot];
    unsigned synthCount = state->adaptSynthSeq == peekSeq ? state->adaptSynthCountForSeq : 0;
    if (!peekWillRealCur && !peekWillRealPrev && madeira_fg_adaptive_skip_synth(
        adaptivePaceActive(state), state->adaptEmaDt,
        (double)atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed) / 1000.0,
        synthCount, peek.t)) {
        pthread_mutex_unlock(&state->adaptMu);
        atomic_fetch_add_explicit(&state->paceSkipped, 1, memory_order_relaxed);
        return;
    }
    // Avoid re-running 120Hz upscaling on an unchanged real frame (clamped stalls or
    // hi_bypass ticks between game presents). Refresh every 0.5s when fully idle.
    if ((peekWillRealCur || peekWillRealPrev) &&
        state->adaptLastPresentedTs > 0 && (nowPeek - state->adaptLastPresentedTs) < 0.5) {
        uint64_t peekRealSeq = peekWillRealPrev ? state->slotSeq[peek.prev_slot] : peekSeq;
        if (state->adaptLastPresentedRealSeq == peekRealSeq) {
            pthread_mutex_unlock(&state->adaptMu);
            atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
            return;
        }
    }
    pthread_mutex_unlock(&state->adaptMu);

    // Phase 2: Acquire drawable without holding adaptMu or pinning slotReaders.
    double effectiveNow = sampleNow;
    id<CAMetalDrawable> dispDrawable = acquireAdaptiveDrawable(state, sampleNow, &effectiveNow);
    if (!dispDrawable) return;

    // Phase 3: Re-sample with fresh post-wait timestamp, commit pacing, and pin readers.
    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample sample = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        effectiveNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (sample.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double now = CACurrentMediaTime();
    slotIsOpticalFlow = (state->fgMode != 5 || state->slotKind[sample.cur_slot] == MADEIRA_FG_AUTO_OPTICAL_FLOW);
    state->adaptLag = sample.lag;
    state->adaptDispTime = sample.disp_time;
    s0 = sample.prev_slot;
    s1 = sample.cur_slot;
    tVal = sample.t;
    state->adaptPinnedPrev = s0;
    state->adaptPinnedCur = s1;
    state->slotReaders[s0]++;
    if (s1 != s0) state->slotReaders[s1]++;
    prevCol = state->adaptColor[s0];
    curCol = state->adaptColor[s1];
    fwdFlow = state->adaptClean4[s1];
    bwdFlow = state->adaptBwd8[s1];
    hudMask = state->adaptHud[s1];
    sceneBuf = state->adaptSceneBuf[s1];
    prevSeq = state->slotSeq[s0];
    curSeq = state->slotSeq[s1];
    mvScale = state->adaptMvScale;
    bwdScale = state->adaptBwdScale;
    hudStrength = state->adaptHudStrength;
    pthread_mutex_unlock(&state->adaptMu);
    if (sample.clamped) atomic_fetch_add_explicit(&state->adaptiveClamped, 1, memory_order_relaxed);

    void (^releaseReaders)(void) = ^{
        pthread_mutex_lock(&state->adaptMu);
        if (state->slotReaders[s0] > 0) state->slotReaders[s0]--;
        if (s1 != s0 && state->slotReaders[s1] > 0) state->slotReaders[s1]--;
        pthread_mutex_unlock(&state->adaptMu);
    };

    id<MTLCommandBuffer> dispCb = [state->displayQueue commandBuffer];
    if (!dispCb) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    BOOL needUpscale = (dispDrawable.texture.width != state->width || dispDrawable.texture.height != state->height);
    // slotReady[s1] only becomes true after GPU completion: shared stats are coherent.
    BOOL isCut = !slotIsOpticalFlow || (((FGSceneStats *)sceneBuf.contents)->sceneCut > 0.5f);
    BOOL direct = (s0 == s1 || isCut || tVal >= 0.94 || tVal <= 0.06);
    id<MTLTexture> directSrc = (s0 != s1 && !isCut && tVal <= 0.06) ? prevCol : curCol;
    BOOL encoded = NO;
    if (needUpscale && direct && madeira_fsr_encode_to_output) {
        encoded = madeira_fsr_encode_to_output(state->device, dispCb, directSrc, dispDrawable.texture,
            state->width, state->height, dispDrawable.texture.width, dispDrawable.texture.height,
            0, nil, &state->displayScaler);
    } else if (!needUpscale && direct &&
               fgNonSrgbFormat(directSrc.pixelFormat) == fgNonSrgbFormat(dispDrawable.texture.pixelFormat)) {
        id<MTLBlitCommandEncoder> blit = [dispCb blitCommandEncoder];
        [blit copyFromTexture:fgBlitViewForTarget(directSrc, dispDrawable.texture.pixelFormat) toTexture:dispDrawable.texture];
        [blit endEncoding];
        encoded = (blit != nil);
    } else {
        // For non-pixel-art backends, render fg_adaptive_synth directly into the display
        // drawable at output resolution in one single pass (sub-pixel temporal upscale +
        // source sampling), avoiding 120Hz 3-pass synth->MetalFX->copy GPU starvation.
        BOOL pixelArtTwoPass = needUpscale && madeira_fsr_is_pixel_art_backend && madeira_fsr_is_pixel_art_backend();
        id<MTLTexture> target = dispDrawable.texture;
        if (pixelArtTwoPass) {
            if (!state->adaptSynthOut)
                state->adaptSynthOut = texture(state->device, state->format, state->width, state->height,
                    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
            target = state->adaptSynthOut;
        }
        pthread_mutex_lock(&state->adaptMu);
        id<MTLRenderPipelineState> pipe = target ? adaptivePipeline(state, target.pixelFormat) : nil;
        pthread_mutex_unlock(&state->adaptMu);
        if (!pipe) {
            releaseReaders();
            atomic_fetch_add(&state->realDropped, 1);
            atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
            return;
        }
        FGAdaptiveUniforms u = {
            .t = (s0 == s1) ? 1.0f : (float)tVal,
            .mvScale = mvScale,
            .bwdScale = bwdScale,
            .hudStrength = hudStrength,
            .lumaStep = lumaStep,
            .disableSharpen = needUpscale ? 1 : 0, .pad1 = 0, .pad2 = 0
        };
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = target;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [dispCb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pipe];
        [enc setFragmentTexture:prevCol atIndex:0];
        [enc setFragmentTexture:curCol atIndex:1];
        [enc setFragmentTexture:fwdFlow atIndex:2];
        [enc setFragmentTexture:bwdFlow atIndex:3];
        [enc setFragmentTexture:hudMask atIndex:4];
        [enc setFragmentBuffer:sceneBuf offset:0 atIndex:0];
        [enc setFragmentBytes:&u length:sizeof(u) atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        encoded = enc != nil;
        if (pixelArtTwoPass) {
            encoded = encoded && madeira_fsr_encode_to_output &&
                madeira_fsr_encode_to_output(state->device, dispCb, target, dispDrawable.texture,
                    state->width, state->height, dispDrawable.texture.width, dispDrawable.texture.height,
                    0, nil, &state->displayScaler);
        }
    }
    if (!encoded) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        atomic_fetch_add_explicit(&state->dispDropEncode, 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
    [dispCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        noteCommandError(state, finished);
        double us = (finished.GPUEndTime - finished.GPUStartTime) * 1e6;
        if (finished.status == MTLCommandBufferStatusCompleted && us > 0 && us < 100000) {
            uint64_t old = atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed);
            atomic_store_explicit(&state->dispGpuUsEma, old ? (uint64_t)(old * .85 + us * .15) : (uint64_t)us,
                                  memory_order_relaxed);
        }
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
    }];
    if (!commitDisplay(state, dispCb, dispDrawable, 0)) {
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
        return;
    }
    atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
    if (!direct) atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
    pthread_mutex_lock(&state->adaptMu);
    state->adaptLastPresentedSeq = curSeq;
    state->adaptLastPresentedTs = now;
    if (state->adaptSynthSeq != curSeq) {
        state->adaptSynthSeq = curSeq;
        state->adaptSynthCountForSeq = 0;
    }
    if (!direct) {
        state->adaptSynthCountForSeq++;
        state->adaptLastPresentedRealSeq = 0;
    } else {
        state->adaptLastPresentedRealSeq = (directSrc == prevCol) ? prevSeq : curSeq;
    }
    pthread_mutex_unlock(&state->adaptMu);
    atomic_fetch_add(&state->realPresented, 1);
}

// Schedules a 120 Hz DisplayLink tick onto serial presentQueue with:
//  - configurable GPU in-flight ceiling (default 2, matching 3-drawable pool),
//  - 1-slot coalescing pending tick when an active tick is finishing encoding,
//  - live timestamp refresh when an active tick is blocked in realNextDrawable().
static void scheduleAdaptiveTick(MadeiraFGState *s, double sampleNow) __attribute__((unused));
static void scheduleAdaptiveTick(MadeiraFGState *s, double sampleNow) {
    if (!s || !s->presentQueue) return;
    int maxInFlight = s->maxDispInFlight;
    if (maxInFlight < MADEIRA_FG_DISP_INFLIGHT_MIN) maxInFlight = MADEIRA_FG_DISP_INFLIGHT_MIN;
    if (maxInFlight > MADEIRA_FG_DISP_INFLIGHT_MAX) maxInFlight = MADEIRA_FG_DISP_INFLIGHT_MAX;
    int gpuInFlight = atomic_load_explicit(&s->dispGpuInFlight, memory_order_acquire);
    pthread_mutex_lock(&s->tickMu);
    int action = madeira_fg_tick_sched_arrive(&s->tickSched, sampleNow, gpuInFlight, maxInFlight);
    if (action == MADEIRA_FG_TICK_DISPATCH) {
        atomic_store_explicit(&s->tickInFlight, true, memory_order_release);
    }
    pthread_mutex_unlock(&s->tickMu);
    if (action == MADEIRA_FG_TICK_DROP_INFLIGHT) {
        atomic_fetch_add_explicit(&s->dispSkipped, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&s->dispDropInFlight, 1, memory_order_relaxed);
        return;
    }
    if (action == MADEIRA_FG_TICK_WAIT_REFRESH || action == MADEIRA_FG_TICK_OVERWRITTEN) {
        atomic_fetch_add_explicit(&s->dispDropBusy, 1, memory_order_relaxed);
        return;
    }
    if (action != MADEIRA_FG_TICK_DISPATCH) {
        return;
    }
    dispatch_async(s->presentQueue, ^{ @autoreleasepool {
        double curSample = sampleNow;
        for (;;) {
            renderAdaptiveTick(s, curSample);
            int active = (s->epoch == atomic_load(&g_epoch) && madeira_fg_hook_enabled() > 0) ? 1 : 0;
            int inFlightNow = atomic_load_explicit(&s->dispGpuInFlight, memory_order_acquire);
            pthread_mutex_lock(&s->tickMu);
            int nextAct = madeira_fg_tick_sched_next(&s->tickSched, active, inFlightNow, maxInFlight, &curSample);
            if (nextAct <= 0) {
                atomic_store_explicit(&s->tickInFlight, false, memory_order_release);
            }
            pthread_mutex_unlock(&s->tickMu);
            if (nextAct < 0) {
                atomic_fetch_add_explicit(&s->dispSkipped, 1, memory_order_relaxed);
                atomic_fetch_add_explicit(&s->dispDropInFlight, 1, memory_order_relaxed);
                break;
            }
            if (nextAct == 0) break;
        }
    }});
}

#if TARGET_OS_IOS
@implementation MadeiraFGDisplayLinkDriver
- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_mu, NULL);
        atomic_init(&_stopped, false);
    }
    return self;
}
- (void)dealloc {
    if (_runLoop) {
        CFRelease(_runLoop);
        _runLoop = NULL;
    }
    pthread_mutex_destroy(&_mu);
}
- (void)startWithState:(MadeiraFGState *)state maxHz:(int)maxHz {
    pthread_mutex_lock(&_mu);
    if (atomic_load(&_stopped) || _thread) {
        pthread_mutex_unlock(&_mu);
        return;
    }
    _state = state;
    _maxHz = maxHz;
    NSThread *th = [[NSThread alloc] initWithTarget:self selector:@selector(threadMain) object:nil];
    th.name = @"MadeiraFGDisplayThread";
    th.qualityOfService = NSQualityOfServiceUserInteractive;
    _thread = th;
    pthread_mutex_unlock(&_mu);
    [th start];
}
- (void)invalidateOnThread {
    if (_link) {
        [_link invalidate];
        _link = nil;
    }
    CFRunLoopStop(CFRunLoopGetCurrent());
}
- (void)stop {
    CFRunLoopRef rl = NULL;
    NSThread *th = nil;
    pthread_mutex_lock(&_mu);
    atomic_store(&_stopped, true);
    rl = _runLoop;
    if (rl) CFRetain(rl);
    th = _thread;
    pthread_mutex_unlock(&_mu);
    if (th && rl && [NSThread currentThread] != th) {
        if (!th.isFinished) {
            [self performSelector:@selector(invalidateOnThread)
                         onThread:th
                       withObject:nil
                    waitUntilDone:NO];
        }
        CFRunLoopStop(rl);
    } else if ([NSThread currentThread] == th) {
        [self invalidateOnThread];
    }
    if (rl) CFRelease(rl);
}
- (void)threadMain {
    @autoreleasepool {
        pthread_setname_np("MadeiraFGDisplayThread");
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRetain(rl);
        pthread_mutex_lock(&_mu);
        if (atomic_load(&_stopped)) {
            _thread = nil;
            pthread_mutex_unlock(&_mu);
            CFRelease(rl);
            return;
        }
        _runLoop = rl;
        MadeiraFGState *s = _state;
        int maxHz = _maxHz;
        pthread_mutex_unlock(&_mu);

        BOOL shouldRun = (s && s->epoch == atomic_load(&g_epoch) && madeira_fg_hook_enabled() > 0 && !atomic_load(&_stopped));
        s = nil; // Release before entering runloop so threadMain never pins MadeiraFGState.
        if (shouldRun) {
            CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
            if (@available(iOS 15.0, *)) {
                link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(60.0f, (float)maxHz), (float)maxHz, (float)maxHz);
            }
            [link addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSRunLoopCommonModes];
            _link = link;
            while (!atomic_load(&_stopped)) {
                @autoreleasepool {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
                }
            }
            if (_link) {
                [_link invalidate];
                _link = nil;
            }
        }
        pthread_mutex_lock(&_mu);
        atomic_store(&_stopped, true);
        _runLoop = NULL;
        _thread = nil;
        pthread_mutex_unlock(&_mu);
        CFRelease(rl);
        MadeiraFGState *sEnd = _state;
        if (sEnd) atomic_store(&sEnd->displayLinkArmed, false);
    }
}
- (void)tick:(CADisplayLink *)link {
    @autoreleasepool {
        if (atomic_load_explicit(&g_fg_bg_inactive, memory_order_acquire)) return;
        MadeiraFGState *s = _state;
        if (!s || s->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0 || atomic_load(&_stopped)) {
            atomic_store(&_stopped, true);
            [self invalidateOnThread];
            return;
        }
        double tickNow = CACurrentMediaTime();
        if (s->dispHzWinStart <= 0.0) {
            s->dispHzWinStart = tickNow;
            s->dispHzWinTicks = 0;
        } else {
            s->dispHzWinTicks++;
            double span = tickNow - s->dispHzWinStart;
            if (span >= 0.5) {
                double measuredHz = (double)s->dispHzWinTicks / span;
                atomic_store_explicit(&s->dispHzX10, (uint64_t)llround(fmax(0.0, measuredHz) * 10.0), memory_order_relaxed);
                s->dispHzWinStart = tickNow;
                s->dispHzWinTicks = 0;
            }
        }
        if (tickNow - s->adaptThermalPollTs >= 1.0) {
            s->adaptThermalPollTs = tickNow;
            fgRefreshThermalState();
        }
        pthread_mutex_lock(&s->adaptMu);
        double emaDt = s->adaptEmaDt;
        pthread_mutex_unlock(&s->adaptMu);
        int hz = madeira_fg_adaptive_refresh(adaptivePaceActive(s), s->adaptPanelHz,
            atomic_load(&s->adaptDisplayHz), emaDt, tickNow, &s->adaptRefreshSince);
        if (hz != atomic_load(&s->adaptDisplayHz)) {
            if (@available(iOS 15.0, *))
                link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(60, hz), hz, hz);
            atomic_store(&s->adaptDisplayHz, hz);
        }
        double sampleNow = link.timestamp > 0 ? link.timestamp : tickNow;
        scheduleAdaptiveTick(s, sampleNow);
    }
}
@end

static void ensureDisplayLink(MadeiraFGState *s, int panel) {
    if (atomic_exchange(&s->displayLinkArmed, true)) return;
    int maxHz = panel >= 30 && panel <= 240 ? panel : 120;
    s->adaptPanelHz = maxHz;
    atomic_store(&s->adaptDisplayHz, maxHz);
    MadeiraFGDisplayLinkDriver *driver = [MadeiraFGDisplayLinkDriver new];
    pthread_mutex_lock(&s->adaptMu);
    BOOL active = (s->epoch == atomic_load(&g_epoch) && madeira_fg_hook_enabled() > 0);
    if (active) s->displayDriver = driver;
    pthread_mutex_unlock(&s->adaptMu);
    if (active) {
        [driver startWithState:s maxHz:maxHz];
    } else {
        atomic_store(&s->displayLinkArmed, false);
    }
}
#endif

static BOOL ingestFrame(MadeiraFGState *s, id<MTLCommandBuffer> cb, id<MTLTexture> src,
                        id<MTLTexture> dst, const MadeiraFSRDeferredUpscale *def) {
    if (def && def->flipY) {
        return madeira_fsr_copy_flip_y && madeira_fsr_copy_flip_y(s->device, cb, src, dst, def->waitFence);
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return NO;
    if (def && def->waitFence) [blit waitForFence:def->waitFence];
    [blit copyFromTexture:src toTexture:dst];
    if (def && def->waitFence) [blit updateFence:def->waitFence];
    [blit endEncoding];
    return YES;
}

static int presentAdaptiveLocked(MadeiraFGState *s, id<MTLCommandBuffer> cb, id<MTLTexture> src,
                                  MadeiraFGOffscreenDrawable *offscreen,
                                  const MadeiraFSRDeferredUpscale *def, int panel) {
    BOOL isOffscreen = offscreen != nil;
    BOOL isVTAdapt = (s->fgMode == 4);
    BOOL isAuto = isAutoMode(s->fgMode);
    if (isVTAdapt && s->vtUnsupported) {
        s->lastGen = CACurrentMediaTime();
        return 0;
    }
    if (atomic_exchange_explicit(&s->adaptResetRequested, false, memory_order_acq_rel)) {
        s->havePrev = 0;
        s->resetHud = 1;
        s->autoMfxReset = 1;
    }
    double now = CACurrentMediaTime();
    double gap = s->lastInput > 0 ? now - s->lastInput : 0;
    s->lastInput = now;
    if (gap > 0.15) {
        s->havePrev = 0;
        s->resetHud = 1;
        s->autoMfxReset = 1;
    }
    double minGap = isAuto ? 0.0005 : 0.002;
    double maxGap = isAuto ? 0.100 : 0.080;
    if (gap > minGap && gap < maxGap) {
        s->ema = s->ema > 0 ? (s->ema * 0.85 + gap * 0.15) : gap;
    }
    int autoSub = MADEIRA_FG_AUTO_OPTICAL_FLOW;
    if (isAuto) {
        double dtPoll = now - s->autoGpuPollTs;
        if (dtPoll >= 0.25) {
            double busy = 0.0;
            uint64_t bufs = 0;
            double samplePct = -1.0;
            if (sampleWinemetalGpuMeter(&busy, &bufs) && bufs > s->autoLastMeterBufs) {
                double used = fmax(0.0, busy - s->autoLastMeterBusy);
                samplePct = fmin(100.0, fmax(0.0, (used / dtPoll) * 100.0));
                s->autoLastMeterBusy = busy;
                s->autoLastMeterBufs = bufs;
            } else {
                // Non-DXMT fallback (e.g. OpenGL): estimate GPU busy % from game CB GPU time / frame dt.
                double gUs = (double)atomic_load_explicit(&s->autoGameGpuUsEma, memory_order_relaxed);
                if (gUs > 0.0 && s->ema > 0.001) {
                    samplePct = fmin(100.0, fmax(0.0, (gUs / 1e6) / s->ema * 100.0));
                }
            }
            if (samplePct >= 0.0) {
                s->autoGpuPctEma = (s->autoGpuPctEma >= 0.0)
                    ? (s->autoGpuPctEma * 0.65 + samplePct * 0.35) : samplePct;
            }
            s->autoGpuPollTs = now;
        }
        BOOL hasMfx = NO;
        if (@available(iOS 26.0, macOS 26.0, *)) {
            hasMfx = (s->interpolator != nil && s->motion != nil && s->depth != nil);
        }
        BOOL hasAi = (atomic_load_explicit(&s->vtState, memory_order_acquire) == FGVTStateReady);
        double rawFps = (s->ema > 0.0005) ? (1.0 / s->ema) : 0.0;
        int prevSub = s->autoState.initialized ? s->autoState.submode : -1;
        autoSub = madeira_fg_auto_step(&s->autoState, rawFps, s->autoGpuPctEma, now,
                                       hasMfx ? 1 : 0, hasAi ? 1 : 0, 1.0);
        atomic_store_explicit(&g_auto_active_submode, autoSub, memory_order_relaxed);
        if (prevSub >= 0 && prevSub != autoSub) {
            s->autoSwitches++;
            if (autoSub == MADEIRA_FG_AUTO_METALFX) s->autoMfxReset = 1;
            if (prevSub == MADEIRA_FG_AUTO_AI || prevSub == MADEIRA_FG_AUTO_BYPASS) s->resetHud = 1;
            dprintf(STDERR_FILENO, "[framegen] auto switch %s -> %s (fps=%.1f gpu=%.0f%%)\n",
                    madeira_fg_auto_submode_name(prevSub), madeira_fg_auto_submode_name(autoSub),
                    rawFps, s->autoGpuPctEma >= 0.0 ? s->autoGpuPctEma : 0.0);
        }
        s->adaptHighFpsBypass = (autoSub == MADEIRA_FG_AUTO_BYPASS) ? 1 : 0;
    } else {
        s->adaptHighFpsBypass = madeira_fg_adaptive_high_fps_bypass(
            s->ema, panel, s->adaptHighFpsBypass, &s->adaptHighFpsStreak);
    }
    BOOL useVT = isVTAdapt || (isAuto && autoSub == MADEIRA_FG_AUTO_AI);
    BOOL useMfx = isAuto && (autoSub == MADEIRA_FG_AUTO_METALFX);
    BOOL useBypass = s->adaptHighFpsBypass != 0;
    {
        int hudEng = MADEIRA_FG_ENGINE_OPTICAL_FLOW;
        if (useBypass) hudEng = MADEIRA_FG_ENGINE_BYPASS;
        else if (useVT) {
            hudEng = (atomic_load_explicit(&s->vtState, memory_order_acquire) == FGVTStateReady)
                ? MADEIRA_FG_ENGINE_AI_ADAPTIVE : MADEIRA_FG_ENGINE_BYPASS;
        } else if (useMfx) hudEng = MADEIRA_FG_ENGINE_METALFX_2X;
        atomic_store_explicit(&g_hud_fg_engine, hudEng, memory_order_relaxed);
    }
    // Pick the oldest completely free slot: never overwrite a slot currently
    // being written by an in-flight CB, read by DisplayLink, pinned as the
    // active interpolation pair, or holding the previous two written frames.
    int wSlot = -1;
    uint64_t bestSeq = UINT64_MAX;
    pthread_mutex_lock(&s->adaptMu);
    BOOL zerocopy = offscreen && offscreen->_adaptSlot >= 0 &&
        offscreen->_adaptSlot < kAdaptiveSlots && offscreen->_adaptState == s &&
        offscreen->_adaptEpoch == s->epoch && !def &&
        s->slotSeq[offscreen->_adaptSlot] == offscreen->_adaptSeq &&
        !atomic_exchange(&offscreen->_consumed, true);
    if (zerocopy) {
        wSlot = offscreen->_adaptSlot;
        s->zerocopy++;
    }
    for (int pass = 0; pass < 2 && wSlot < 0; pass++) {
        for (int i = 0; i < kAdaptiveSlots; i++) {
            if (s->slotWriting[i] != 0 || s->slotReaders[i] != 0) continue;
            if (i == s->adaptLastWritten) continue;
            if (pass == 0 && i == s->adaptPrevWritten) continue;
            if (i == s->adaptPinnedPrev || i == s->adaptPinnedCur) continue;
            if (s->slotSeq[i] < bestSeq) {
                bestSeq = s->slotSeq[i];
                wSlot = i;
            }
        }
    }
    if (wSlot < 0) {
        pthread_mutex_unlock(&s->adaptMu);
        s->nodraw++;
        return (isOffscreen || atomic_load(&s->displayLinkArmed)) ? 1 : 0;
    }
    int prevSlot = s->adaptLastWritten;
    uint64_t prevSeq = (prevSlot >= 0) ? s->slotSeq[prevSlot] : 0;
    for (int j = 0; j < kAdaptiveSlots; j++) {
        if (s->slotPrev[j] == wSlot) s->slotPrev[j] = -1;
    }
    s->slotWriting[wSlot] = 1;
    s->slotReady[wSlot] = 0;
    s->slotPrev[wSlot] = -1;
    s->slotHasNV12[wSlot] = 0;
    s->slotMidReady[wSlot] = 0;
    s->slotMidSeq[wSlot] = 0;
    s->slotMfxReady[wSlot] = 0;
    s->slotMfxSeq[wSlot] = 0;
    s->slotKind[wSlot] = isAuto ? autoSub : (isVTAdapt ? MADEIRA_FG_AUTO_AI : MADEIRA_FG_AUTO_OPTICAL_FLOW);
    uint64_t mySeq = zerocopy ? offscreen->_adaptSeq : ++s->adaptSeqCounter;
    s->slotSeq[wSlot] = mySeq;
    float mvSign = envf("MADEIRA_FRAMEGEN_MVSIGN", 1) * envf("MADEIRA_FRAMEGEN_MVSCALE", 1);
    float hudStr = fminf(1, fmaxf(0, envf("MADEIRA_FRAMEGEN_HUD_MASK", 1)));
    s->adaptMvScale = (float)s->lumaStep * mvSign;
    s->adaptBwdScale = (float)(s->lumaStep * 2) * mvSign;
    s->adaptHudStrength = hudStr;
    pthread_mutex_unlock(&s->adaptMu);

    int pi = s->index, ni = 1 - pi;
    id<MTLBuffer> stats = s->adaptSceneBuf[wSlot];
    memset(stats.contents, 0, sizeof(FGSceneStats));
    FGParams cfg = {
        .radius = (int)fminf(8, fmaxf(1, envf("MADEIRA_FRAMEGEN_RADIUS", 5))),
        .coarseScale = 2,
        .mvScale = (float)s->lumaStep * mvSign,
        .hudStrength = hudStr,
        .sceneMad = envf("MADEIRA_FRAMEGEN_SCENECUT_MAD", 0.14),
        .sceneFrac = envf("MADEIRA_FRAMEGEN_SCENECUT_FRAC", 0.60),
        .resetHud = (unsigned)s->resetHud,
        .lumaStep = (int)s->lumaStep
    };

    if (!zerocopy && !ingestFrame(s, cb, src, s->adaptColor[wSlot], def)) {
        releaseAdaptiveReservation(s, wSlot, s->epoch, mySeq);
        return 0;
    }
    BOOL havePair = NO;
    BOOL wroteNV12 = NO;
    BOOL encodedMfx = NO;
    id<MTLCommandBuffer> flowCb = nil;
    BOOL vtFailed = isVTAdapt &&
        (atomic_load_explicit(&s->vtState, memory_order_acquire) == FGVTStateFailed);
    if (useBypass || vtFailed) {
        ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
        s->resetHud = 1;
        s->autoMfxReset = 1;
        s->havePrev = 0;
        if (useBypass) s->fast++;
    } else {
        flowCb = [s->flowQueue commandBuffer];
        if (!flowCb) {
            releaseAdaptiveReservation(s, wSlot, s->epoch, mySeq);
            s->havePrev = 0;
            s->resetHud = 1;
            return 0;
        }
        uint64_t ingestVal = ++s->adaptIngestSeq;
        id<MTLSharedEvent> ingestEvent = s->adaptIngestEvent;
        [cb encodeSignalEvent:ingestEvent value:ingestVal];
        // Some GPU errors abort commands before the event signal. A CPU signal
        // on completion prevents a permanently blocked flow queue in that case.
        MadeiraFGState *gameCbState = isAuto ? s : nil;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            if (finished.status == MTLCommandBufferStatusError && ingestEvent.signaledValue < ingestVal)
                ingestEvent.signaledValue = ingestVal;
            if (gameCbState && finished.status == MTLCommandBufferStatusCompleted) {
                double gUs = (finished.GPUEndTime - finished.GPUStartTime) * 1e6;
                if (gUs > 0.0 && gUs < 100000.0) {
                    uint64_t old = atomic_load_explicit(&gameCbState->autoGameGpuUsEma, memory_order_relaxed);
                    atomic_store_explicit(&gameCbState->autoGameGpuUsEma,
                                          old ? (uint64_t)(old * 0.80 + gUs * 0.20) : (uint64_t)gUs,
                                          memory_order_relaxed);
                }
            }
        }];
        [flowCb encodeWaitForEvent:ingestEvent value:ingestVal];
        id<MTLComputeCommandEncoder> e = [flowCb computeCommandEncoder];
        if (!e) {
            releaseAdaptiveReservation(s, wSlot, s->epoch, mySeq);
            s->havePrev = 0;
            s->resetHud = 1;
            return 0;
        }
        if (useVT) {
            [e setTexture:s->adaptColor[wSlot] atIndex:0];
            [e setTexture:s->vtInY[wSlot] atIndex:1];
            [e setTexture:s->vtInUV[wSlot] atIndex:2];
            dispatch(e, s->bgraToNv12, s->vtInUV[wSlot]);
            wroteNV12 = YES;
        }
        [e setTexture:s->adaptColor[wSlot] atIndex:0]; [e setTexture:s->pyramid[ni][0] atIndex:1];
        [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->luma, s->pyramid[ni][0]);
        for (int level = 1; level < 3; level++) {
            [e setTexture:s->pyramid[ni][level-1] atIndex:0]; [e setTexture:s->pyramid[ni][level] atIndex:1];
            dispatch(e, s->down, s->pyramid[ni][level]);
        }
        s->index = ni;
        havePair = (s->havePrev && prevSlot >= 0);
        if (havePair) {
            [e setTexture:s->pyramid[ni][2] atIndex:0]; [e setTexture:s->pyramid[pi][2] atIndex:1];
            [e setBuffer:stats offset:0 atIndex:0]; [e setBytes:&cfg length:sizeof(cfg) atIndex:1];
            [e setComputePipelineState:s->scene];
            [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            if (!useVT) {
                [e setTexture:s->flow16 atIndex:2]; [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
                dispatch(e, s->coarse, s->flow16);
                for (int backward = 0; backward < 2; backward++) {
                    cfg.coarseScale = backward ? -2 : 2;
                    [e setTexture:s->pyramid[backward ? pi : ni][1] atIndex:0];
                    [e setTexture:s->pyramid[backward ? ni : pi][1] atIndex:1];
                    [e setTexture:s->flow16 atIndex:2];
                    [e setTexture:backward ? s->adaptBwd8[wSlot] : s->fwd8 atIndex:3];
                    [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
                    dispatch(e, s->refine8, backward ? s->adaptBwd8[wSlot] : s->fwd8);
                }
                [e setTexture:s->pyramid[ni][0] atIndex:0]; [e setTexture:s->pyramid[pi][0] atIndex:1];
                [e setTexture:s->fwd8 atIndex:2]; [e setTexture:s->raw4 atIndex:3];
                dispatch(e, s->refine4, s->raw4);
                [e setTexture:s->raw4 atIndex:0]; [e setTexture:s->adaptBwd8[wSlot] atIndex:1];
                [e setTexture:s->pyramid[ni][0] atIndex:2]; [e setTexture:s->pyramid[pi][0] atIndex:3];
                [e setTexture:s->hud[pi] atIndex:4]; [e setTexture:s->hud[ni] atIndex:5];
                [e setTexture:s->adaptClean4[wSlot] atIndex:6];
                [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
                dispatch(e, s->filter, s->adaptClean4[wSlot]);
                [e setTexture:s->hud[ni] atIndex:0]; [e setTexture:s->adaptHud[wSlot] atIndex:1];
                dispatch(e, s->hudDilate, s->adaptHud[wSlot]);
                if (useMfx && s->motion) {
                    [e setTexture:s->adaptClean4[wSlot] atIndex:0];
                    [e setTexture:s->adaptHud[wSlot] atIndex:1];
                    [e setTexture:s->adaptColor[wSlot] atIndex:2];
                    [e setTexture:s->adaptColor[prevSlot] atIndex:3];
                    [e setTexture:s->motion atIndex:4];
                    [e setBuffer:stats offset:0 atIndex:0];
                    [e setBytes:&cfg length:sizeof(cfg) atIndex:1];
                    dispatch(e, s->upsample, s->motion);
                }
                s->resetHud = 0;
            }
        } else {
            ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
        }
        [e endEncoding];
        if (useMfx && havePair && prevSlot >= 0 && prevSlot != wSlot) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (s->interpolator && s->motion && s->depth && s->adaptMfxOut[wSlot]) {
                    if (!s->depthReady) {
                        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                        rp.depthAttachment.texture = s->depth;
                        rp.depthAttachment.loadAction = MTLLoadActionClear;
                        rp.depthAttachment.storeAction = MTLStoreActionStore;
                        rp.depthAttachment.clearDepth = 0.5;
                        id<MTLRenderCommandEncoder> depthEnc = [flowCb renderCommandEncoderWithDescriptor:rp];
                        [depthEnc endEncoding];
                        s->depthReady = 1;
                    }
                    id<MTLFXFrameInterpolator> fi = s->interpolator;
                    fi.colorTexture = s->adaptColor[wSlot];
                    fi.prevColorTexture = s->adaptColor[prevSlot];
                    fi.motionTexture = s->motion;
                    fi.depthTexture = s->depth;
                    fi.outputTexture = s->adaptMfxOut[wSlot];
                    fi.motionVectorScaleX = (float)s->inWidth / (float)s->width;
                    fi.motionVectorScaleY = (float)s->inHeight / (float)s->height;
                    fi.deltaTime = (float)((s->ema > 0.004 && s->ema < 0.080) ? s->ema : (1.0 / 60.0));
                    fi.nearPlane = 0.1; fi.farPlane = 1000;
                    fi.fieldOfView = 60; fi.aspectRatio = (float)s->width / (float)s->height;
                    fi.jitterOffsetX = fi.jitterOffsetY = 0;
                    fi.shouldResetHistory = (s->autoMfxReset != 0);
                    [fi encodeToCommandBuffer:flowCb];
                    s->autoMfxReset = 0;
                    encodedMfx = YES;
                }
            }
        }
        s->havePrev = 1;
    }
    pthread_mutex_lock(&s->adaptMu);
    s->adaptPrevWritten = prevSlot;
    s->adaptLastWritten = wSlot;
    if (havePair) s->slotReaders[prevSlot]++;
    pthread_mutex_unlock(&s->adaptMu);

    MadeiraFGState *state = s;
    unsigned epoch = s->epoch;
    id<MTLCommandBuffer> readyCb = flowCb ?: cb;
    [readyCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        noteCommandError(state, finished);
        if (cb != finished) noteCommandError(state, cb);
        // The GPU event orders ingest before flow; the producer's CPU completion
        // notification may lag behind this queue's notification.
        BOOL ok = (finished.status == MTLCommandBufferStatusCompleted &&
            cb.status != MTLCommandBufferStatusError && epoch == atomic_load(&g_epoch));
        if (!ok) atomic_store_explicit(&state->adaptResetRequested, true, memory_order_release);
        double readyTs = 0.0;
        BOOL isCut = NO;
        if (ok) {
            readyTs = finished.GPUEndTime > 0 ? finished.GPUEndTime : CACurrentMediaTime();
            double gDur = finished.GPUEndTime - finished.GPUStartTime;
            if (gDur > 0.0 && gDur < 0.100) {
                uint64_t prevUs = atomic_load_explicit(&state->gpuTimeUsEma, memory_order_relaxed);
                double prevSec = prevUs ? (double)prevUs / 1e6 : gDur;
                atomic_store_explicit(&state->gpuTimeUsEma, (uint64_t)((prevSec * 0.80 + gDur * 0.20) * 1e6), memory_order_relaxed);
            }
            isCut = havePair && (((FGSceneStats *)stats.contents)->sceneCut > 0.5f);
            if (isCut) atomic_fetch_add(&g_fg_scene_cuts, 1);
        }
        BOOL launchAsyncVT = NO;
        CVPixelBufferRef asyncPrevPB = NULL, asyncCurPB = NULL, asyncDstPB = NULL;
        int64_t asyncPts = 0;
        pthread_mutex_lock(&state->adaptMu);
        if (havePair && state->slotReaders[prevSlot] > 0) state->slotReaders[prevSlot]--;
        if (state->slotSeq[wSlot] == mySeq) {
            state->slotWriting[wSlot] = 0;
            // Bypass completes on gameQueue and can overtake older flow work.
            // Never republish that older frame with a newer completion timestamp.
            if (ok && mySeq > state->adaptLastReadySeq) {
                state->adaptLastReadySeq = mySeq;
                if (state->adaptLastReadyTs > 0) {
                    double realGap = readyTs - state->adaptLastReadyTs;
                    if (realGap > 0.003 && realGap < 0.080) {
                        state->adaptEmaDt = state->adaptEmaDt > 0 ? (state->adaptEmaDt * 0.85 + realGap * 0.15) : realGap;
                    }
                }
                state->adaptLastReadyTs = readyTs;
                state->slotTs[wSlot] = readyTs;
                BOOL validPair = havePair && state->slotReady[prevSlot];
                state->slotPrev[wSlot] = validPair ? prevSlot : -1;
                state->slotHasNV12[wSlot] = wroteNV12 ? 1 : 0;
                if (encodedMfx && validPair && !isCut) {
                    state->slotMfxReady[wSlot] = 1;
                    state->slotMfxSeq[wSlot] = mySeq;
                }
                if (!validPair) ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
                state->slotReady[wSlot] = 1;
                // Mode 4 & Mode 5 AI: pre-synthesize this pair's t=0.5 midpoint on the ANE now, off the
                // DisplayLink path. Never queue: if the ANE is still busy, count and drop.
                if (useVT && ok && validPair && !isCut && wroteNV12 &&
                    prevSlot >= 0 && prevSlot != wSlot && state->slotSeq[prevSlot] == prevSeq &&
                    state->slotWriting[prevSlot] == 0 &&
                    state->slotHasNV12[prevSlot] && state->slotHasNV12[wSlot] &&
                    atomic_load_explicit(&state->vtState, memory_order_acquire) == FGVTStateReady) {
                    if (!atomic_exchange_explicit(&state->vtAsyncInFlight, true, memory_order_acq_rel)) {
                        state->slotReaders[prevSlot]++;
                        state->slotReaders[wSlot]++;
                        asyncPrevPB = state->vtInPB[prevSlot];
                        asyncCurPB = state->vtInPB[wSlot];
                        asyncDstPB = state->vtOutPB[wSlot];
                        asyncPts = (int64_t)(++state->vtPtsCounter) * 2;
                        launchAsyncVT = YES;
                    } else {
                        atomic_fetch_add_explicit(&state->vtAsyncBusy, 1, memory_order_relaxed);
                    }
                }
            }
        }
        pthread_mutex_unlock(&state->adaptMu);
        if (launchAsyncVT) {
#if !TARGET_OS_SIMULATOR
            if (@available(iOS 26.0, macOS 26.0, *)) {
                vtLaunchAsyncMidpoint(state, epoch, prevSlot, wSlot, mySeq,
                                      asyncPrevPB, asyncCurPB, asyncDstPB, asyncPts);
            } else
#endif
            {
                pthread_mutex_lock(&state->adaptMu);
                if (state->slotReaders[prevSlot] > 0) state->slotReaders[prevSlot]--;
                if (state->slotReaders[wSlot] > 0) state->slotReaders[wSlot]--;
                pthread_mutex_unlock(&state->adaptMu);
                atomic_store_explicit(&state->vtAsyncInFlight, false, memory_order_release);
            }
        }
    }];
    // DXMT and WiniosGL always commit cb after the present hook. The event
    // makes this safe even though flowCb is committed before that return.
    if (flowCb) [flowCb commit];

    // Frame 1 only (real drawable, DisplayLink not yet started): let DXMT
    // present it directly with zero race, while g_adaptive_active_layer is
    // now armed so Frame 2+ use offscreen drawables exclusively.
    if (!havePair && !isOffscreen && !atomic_load(&s->displayLinkArmed)) return 0;
    s->lastGen = now;
    s->generated++;
#if TARGET_OS_IOS
    ensureDisplayLink(s, panel);
#else
    (void)panel;
#endif
    if (s->generated == 1 || s->frames % 600 == 0) {
        double realWaitMs = (double)atomic_load_explicit(&s->lastRealWaitUs, memory_order_relaxed) / 1000.0;
        double gpuEmaMs = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1000.0;
        double lagMs = 0.0;
        pthread_mutex_lock(&s->adaptMu);
        lagMs = s->adaptLag * 1000.0;
        pthread_mutex_unlock(&s->adaptMu);
        int th = fgRefreshThermalState();
        int paceOn = adaptivePaceActive(s);
        double dispHz = (double)atomic_load_explicit(&s->dispHzX10, memory_order_relaxed) / 10.0;
        unsigned long long dInFlight = (unsigned long long)atomic_load_explicit(&s->dispDropInFlight, memory_order_relaxed);
        unsigned long long dBusy = (unsigned long long)atomic_load_explicit(&s->dispDropBusy, memory_order_relaxed);
        unsigned long long dNoDraw = (unsigned long long)atomic_load_explicit(&s->dispDropNoDraw, memory_order_relaxed);
        unsigned long long dEncode = (unsigned long long)atomic_load_explicit(&s->dispDropEncode, memory_order_relaxed);
        unsigned long long dResamp = (unsigned long long)atomic_load_explicit(&s->dispResampled, memory_order_relaxed);
        if (isAuto) {
            double vtMs = (double)atomic_load_explicit(&s->vtTimeUsEma, memory_order_relaxed) / 1000.0;
            double vtLoadMs = (double)atomic_load_explicit(&s->vtLoadMsX10, memory_order_relaxed) / 10.0;
            dprintf(STDERR_FILENO, "[framegen] %llu real / %llu frames (shown=%llu clamp=%llu drop=%llu offscreen=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms lag=%.1f ms wait=%.1f ms gpu=%.1f ms auto=1 sub=%s gpu_pct=%.0f sw=%llu mfx_mid=%llu vt_ms=%.2f vt_load_ms=%.1f step=%lu panel=%dHz adaptive=1 in=%lux%lu out=%lux%lu deferred_up=%d zerocopy=%llu hi_bypass=%llu dskip=%llu dgpu=%.1f ms pskip=%llu hz=%d disp_hz=%.1f ddrop=%llu/%llu/%llu/%llu thermal=%s pace=%d vt_res=%lux%lu vt_mid=%llu/%llu inflight=%d resamp=%llu\n",
                    s->generated, s->frames, (unsigned long long)atomic_load(&s->realPresented),
                    (unsigned long long)atomic_load(&s->adaptiveClamped),
                    (unsigned long long)atomic_load(&s->realDropped),
                    (unsigned long long)atomic_load(&g_offscreen_acquired),
                    atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, lagMs, realWaitMs, gpuEmaMs,
                    madeira_fg_auto_submode_name(autoSub),
                    s->autoGpuPctEma >= 0.0 ? s->autoGpuPctEma : 0.0,
                    s->autoSwitches,
                    (unsigned long long)atomic_load_explicit(&s->mfxMidShown, memory_order_relaxed),
                    vtMs, vtLoadMs, (unsigned long)s->lumaStep, panel,
                    (unsigned long)s->width, (unsigned long)s->height,
                    (unsigned long)s->outWidth, (unsigned long)s->outHeight,
                    s->deferredUpscale, s->zerocopy, s->fast,
                    (unsigned long long)atomic_load(&s->dispSkipped),
                    (double)atomic_load(&s->dispGpuUsEma) / 1000.0,
                    (unsigned long long)atomic_load(&s->paceSkipped), atomic_load(&s->adaptDisplayHz),
                    dispHz, dInFlight, dBusy, dNoDraw, dEncode,
                    fgThermalName(th), paceOn,
                    (unsigned long)s->vtWidth, (unsigned long)s->vtHeight,
                    (unsigned long long)atomic_load_explicit(&s->vtMidShown, memory_order_relaxed),
                    (unsigned long long)atomic_load_explicit(&s->vtAsyncBusy, memory_order_relaxed),
                    s->maxDispInFlight, dResamp);
        } else if (isVTAdapt) {
            double vtMs = (double)atomic_load_explicit(&s->vtTimeUsEma, memory_order_relaxed) / 1000.0;
            double vtLoadMs = (double)atomic_load_explicit(&s->vtLoadMsX10, memory_order_relaxed) / 10.0;
            dprintf(STDERR_FILENO, "[framegen] %llu real / %llu frames (shown=%llu clamp=%llu drop=%llu offscreen=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms lag=%.1f ms wait=%.1f ms gpu=%.1f ms vt=2 vt_ms=%.2f vt_load_ms=%.1f step=%lu panel=%dHz adaptive=1 in=%lux%lu out=%lux%lu deferred_up=%d zerocopy=%llu hi_bypass=%llu dskip=%llu dgpu=%.1f ms pskip=%llu hz=%d disp_hz=%.1f ddrop=%llu/%llu/%llu/%llu thermal=%s pace=%d vt_res=%lux%lu vt_mid=%llu/%llu inflight=%d resamp=%llu\n",
                    s->generated, s->frames, (unsigned long long)atomic_load(&s->realPresented),
                    (unsigned long long)atomic_load(&s->adaptiveClamped),
                    (unsigned long long)atomic_load(&s->realDropped),
                    (unsigned long long)atomic_load(&g_offscreen_acquired),
                    atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, lagMs, realWaitMs, gpuEmaMs, vtMs, vtLoadMs, (unsigned long)s->lumaStep, panel,
                    (unsigned long)s->width, (unsigned long)s->height,
                    (unsigned long)s->outWidth, (unsigned long)s->outHeight,
                    s->deferredUpscale, s->zerocopy, s->fast,
                    (unsigned long long)atomic_load(&s->dispSkipped),
                    (double)atomic_load(&s->dispGpuUsEma) / 1000.0,
                    (unsigned long long)atomic_load(&s->paceSkipped), atomic_load(&s->adaptDisplayHz),
                    dispHz, dInFlight, dBusy, dNoDraw, dEncode,
                    fgThermalName(th), paceOn,
                    (unsigned long)s->vtWidth, (unsigned long)s->vtHeight,
                    (unsigned long long)atomic_load_explicit(&s->vtMidShown, memory_order_relaxed),
                    (unsigned long long)atomic_load_explicit(&s->vtAsyncBusy, memory_order_relaxed),
                    s->maxDispInFlight, dResamp);
        } else {
            dprintf(STDERR_FILENO, "[framegen] %llu real / %llu frames (shown=%llu clamp=%llu drop=%llu offscreen=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms lag=%.1f ms wait=%.1f ms gpu=%.1f ms step=%lu panel=%dHz adaptive=1 in=%lux%lu out=%lux%lu deferred_up=%d zerocopy=%llu hi_bypass=%llu dskip=%llu dgpu=%.1f ms pskip=%llu hz=%d disp_hz=%.1f ddrop=%llu/%llu/%llu/%llu thermal=%s pace=%d inflight=%d resamp=%llu\n",
                    s->generated, s->frames, (unsigned long long)atomic_load(&s->realPresented),
                    (unsigned long long)atomic_load(&s->adaptiveClamped),
                    (unsigned long long)atomic_load(&s->realDropped),
                    (unsigned long long)atomic_load(&g_offscreen_acquired),
                    atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, lagMs, realWaitMs, gpuEmaMs, (unsigned long)s->lumaStep, panel,
                    (unsigned long)s->width, (unsigned long)s->height,
                    (unsigned long)s->outWidth, (unsigned long)s->outHeight,
                    s->deferredUpscale, s->zerocopy, s->fast,
                    (unsigned long long)atomic_load(&s->dispSkipped),
                    (double)atomic_load(&s->dispGpuUsEma) / 1000.0,
                    (unsigned long long)atomic_load(&s->paceSkipped), atomic_load(&s->adaptDisplayHz),
                    dispHz, dInFlight, dBusy, dNoDraw, dEncode,
                    fgThermalName(th), paceOn,
                    s->maxDispInFlight, dResamp);
        }
    }
    return 1; // Sole presenter: 120 Hz CADisplayLink owns CAMetalLayer presentation
}

static int presentVT2xLocked(MadeiraFGState *s, id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                             id<MTLTexture> src, const MadeiraFSRDeferredUpscale *def,
                             int mode, int panel) {
    double now = CACurrentMediaTime();
    if (s->vtUnsupported) {
        s->lastGen = now;
        return 0;
    }
#if !TARGET_OS_SIMULATOR
    if (@available(iOS 26.0, macOS 26.0, *)) {
        BOOL decoupled = envf("MADEIRA_FRAMEGEN_DECOUPLED", 1) != 0;
        BOOL reset = atomic_exchange(&g_pending_reset_history, 0) != 0;
        if (reset) {
            atomic_fetch_add(&s->realToken, 2);
            s->havePrev = 0; s->lastReal = 0; s->lastExtraWait = 0; s->waitStreak = 0; s->estGpuEnd = 0;
        }
        int vtSt = atomic_load_explicit(&s->vtState, memory_order_acquire);
        if (vtSt != FGVTStateReady) {
            // While ANE model warms up (or if init failed), pass real frames straight through.
            atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
            s->lastGen = now;
            s->lastInput = 0; s->ema = 0; s->havePrev = 0; s->lastReal = 0; s->estGpuEnd = 0;
            return 0;
        }
        double gap = s->lastInput > 0 ? now - s->lastInput : 0;
        s->lastInput = now;
        double prevExtraWait = decoupled ? 0.0 : s->lastExtraWait;
        s->lastExtraWait = 0;
        MadeiraFGPacing pacing = madeira_fg_pacing_v2(gap, prevExtraWait, s->ema, now, s->lastReal, mode, panel);
        s->ema = pacing.ema_dt;
        if (pacing.bypass == 2 || (!decoupled && s->waitStreak >= 3)) {
            atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
            atomic_fetch_add(&s->realToken, 2);
            s->slow++; s->havePrev = 0; s->ema = 0; s->lastReal = 0; s->waitStreak = 0; s->estGpuEnd = 0;
            return 0;
        }
        int pi = s->index, ni = 1 - pi;
        int hpi = s->histIndex, hni = (hpi + 1) % 3;
        if (atomic_load_explicit(&s->vtSlotUse[hni], memory_order_acquire) != 0) {
            atomic_fetch_add(&s->realToken, 2);
            s->nodraw++; s->havePrev = 0; s->lastReal = 0; s->estGpuEnd = 0;
            return 0;
        }
        atomic_fetch_add_explicit(&s->vtSlotUse[hni], 1, memory_order_acq_rel);
        if (!ingestFrame(s, cb, src, s->hist[hni], def)) {
            atomic_fetch_sub_explicit(&s->vtSlotUse[hni], 1, memory_order_acq_rel);
            return 0;
        }
        MadeiraFGState *completedState = s;
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        if (!e) {
            [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
            }];
            return 0;
        }
        FGParams cfg = {
            .radius = 0,
            .coarseScale = 2,
            .mvScale = (float)s->lumaStep,
            .hudStrength = 0,
            .sceneMad = envf("MADEIRA_FRAMEGEN_SCENECUT_MAD", 0.14),
            .sceneFrac = envf("MADEIRA_FRAMEGEN_SCENECUT_FRAC", 0.60),
            .resetHud = 0,
            .lumaStep = (int)s->lumaStep
        };
        [e setTexture:s->hist[hni] atIndex:0];
        [e setTexture:s->vtInY[hni] atIndex:1];
        [e setTexture:s->vtInUV[hni] atIndex:2];
        dispatch(e, s->bgraToNv12, s->vtInUV[hni]);
        [e setTexture:s->hist[hni] atIndex:0]; [e setTexture:s->pyramid[ni][0] atIndex:1];
        [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->luma, s->pyramid[ni][0]);
        for (int level = 1; level < 3; level++) {
            [e setTexture:s->pyramid[ni][level-1] atIndex:0]; [e setTexture:s->pyramid[ni][level] atIndex:1];
            dispatch(e, s->down, s->pyramid[ni][level]);
        }
        id<MTLBuffer> stats = s->sceneBuf[hni];
        memset(stats.contents, 0, sizeof(FGSceneStats));
        BOOL canGen = (s->havePrev && !pacing.bypass);
        if (canGen) {
            [e setTexture:s->pyramid[ni][2] atIndex:0]; [e setTexture:s->pyramid[pi][2] atIndex:1];
            [e setBuffer:stats offset:0 atIndex:0]; [e setBytes:&cfg length:sizeof(cfg) atIndex:1];
            [e setComputePipelineState:s->scene];
            [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
        [e endEncoding];
        s->index = ni;
        s->histIndex = hni;
        if (!canGen) {
            if (pacing.bypass) atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
            [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
            }];
            atomic_fetch_add(&s->realToken, 2);
            s->havePrev = 1; s->lastReal = 0; s->estGpuEnd = 0;
            if (pacing.bypass == 1) s->fast++;
            if (pacing.bypass == 3) s->cap++;
            return 0;
        }
        VTFrameProcessor *proc = vtBeginUse(s);
        int outIdx = -1;
        if (proc) {
            for (int k = 0; k < kVTOutputSlots; k++) {
                int cand = (s->vtOutSlotIdx + k) & 1;
                if (!atomic_exchange(&s->vtOutBusy[cand], true)) {
                    outIdx = cand;
                    s->vtOutSlotIdx = (cand + 1) & 1;
                    break;
                }
            }
        }
        if (!proc || outIdx < 0) {
            if (proc) vtEndUse(s);
            [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
            }];
            atomic_fetch_add(&s->realToken, 2);
            s->nodraw++; s->lastReal = 0;
            return 0;
        }
        int64_t ptsBase = (int64_t)(++s->vtPtsCounter) * 2;
        VTFrameProcessorFrame *fPrev = [[VTFrameProcessorFrame alloc] initWithBuffer:s->vtInPB[hpi]
                                                               presentationTimeStamp:fgMakeCMTime(ptsBase, 600)];
        VTFrameProcessorFrame *fCur = [[VTFrameProcessorFrame alloc] initWithBuffer:s->vtInPB[hni]
                                                              presentationTimeStamp:fgMakeCMTime(ptsBase + 2, 600)];
        VTFrameProcessorFrame *fDst = [[VTFrameProcessorFrame alloc] initWithBuffer:s->vtOutPB[outIdx]
                                                              presentationTimeStamp:fgMakeCMTime(ptsBase + 1, 600)];
        VTLowLatencyFrameInterpolationParameters *vtParams = (fPrev && fCur && fDst)
            ? [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:fCur
                                                                      previousFrame:fPrev
                                                                 interpolationPhase:@[@0.5f]
                                                                  destinationFrames:@[fDst]]
            : nil;
        id<MTLCommandBuffer> vtCb = vtParams ? [s->vtQueue commandBuffer] : nil;
        if (!vtCb) {
            atomic_store(&s->vtOutBusy[outIdx], false);
            vtEndUse(s);
            [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
            }];
            s->nodraw++; s->lastReal = 0;
            return 0;
        }
        CAMetalLayer *layer = drawable.layer;
        id<CAMetalDrawable> genDrawable = drawable;
        id<CAMetalDrawable> extra = nil;
        double extraWait = 0.0;
        if (!decoupled) {
            double tWait0 = CACurrentMediaTime();
            extra = realNextDrawable(layer);
            extraWait = CACurrentMediaTime() - tWait0;
            s->lastExtraWait = extraWait;
            if (extraWait > 0.010) s->waitStreak++;
            else if (extraWait <= 0.004) s->waitStreak = 0;
            else if (s->waitStreak > 0) s->waitStreak--;
            if (!extra || extra.texture.width != s->outWidth || extra.texture.height != s->outHeight) {
                atomic_store(&s->vtOutBusy[outIdx], false);
                vtEndUse(s);
                [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                    atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
                }];
                s->nodraw++; s->lastReal = 0;
                return 0;
            }
            if (s->deferredUpscale && (!madeira_fsr_encode_to_output ||
                !madeira_fsr_encode_to_output(s->device, cb, s->hist[hni], drawable.texture,
                    s->width, s->height, s->outWidth, s->outHeight, 0, nil, &s->genScaler))) {
                atomic_store(&s->vtOutBusy[outIdx], false);
                vtEndUse(s);
                [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                    atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
                }];
                s->nodraw++; s->lastReal = 0;
                return 0;
            }
            genDrawable = extra;
        }
        uint64_t ingestVal = ++s->vtIngestSeq;
        id<MTLSharedEvent> ingestEvent = s->vtIngestEvent;
        [cb encodeSignalEvent:ingestEvent value:ingestVal];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            noteCommandError(completedState, finished);
            // CPU error-safety signal prevents vtQueue from ever deadlocking on vtIngestEvent.
            if (finished.status == MTLCommandBufferStatusError && ingestEvent.signaledValue < ingestVal)
                ingestEvent.signaledValue = ingestVal;
            if (finished.status == MTLCommandBufferStatusCompleted) {
                double gStart = finished.GPUStartTime, gEnd = finished.GPUEndTime;
                double gDur = gEnd - gStart;
                if (gDur > 0.0001 && gDur < 0.100) {
                    uint64_t prevUs = atomic_load_explicit(&completedState->gpuTimeUsEma, memory_order_relaxed);
                    double prevSec = prevUs ? (double)prevUs / 1e6 : gDur;
                    atomic_store_explicit(&completedState->gpuTimeUsEma,
                                          (uint64_t)((prevSec * 0.80 + gDur * 0.20) * 1e6), memory_order_relaxed);
                    fg_atomic_store_double(&completedState->lastGpuEndBits, gEnd);
                }
            }
            atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
        }];
        [vtCb encodeWaitForEvent:ingestEvent value:ingestVal];
        [proc processWithCommandBuffer:vtCb parameters:vtParams];
        if (!encodeNV12GeneratedFrame(s, vtCb, genDrawable.texture, s->vtOutY[outIdx], s->vtOutUV[outIdx],
                                      s->hist[hni], stats, &s->vtGenScaler)) {
            atomic_store(&s->vtOutBusy[outIdx], false);
            vtEndUse(s);
            if (decoupled) atomic_fetch_add(&s->realToken, 1);
            s->nodraw++; s->lastReal = 0;
            return 0;
        }
        atomic_fetch_add_explicit(&s->vtSlotUse[hpi], 1, memory_order_acq_rel);
        atomic_fetch_add_explicit(&s->vtSlotUse[hni], 1, memory_order_acq_rel);
        uint64_t doneVal = ++s->vtDoneSeq;
        id<MTLSharedEvent> doneEvent = s->vtDoneEvent;
        if (decoupled) [vtCb encodeSignalEvent:doneEvent value:doneVal];
        unsigned epoch = s->epoch;
        double vtSubmitWall = CACurrentMediaTime();
        [vtCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            noteCommandError(completedState, finished);
            if (decoupled && finished.status == MTLCommandBufferStatusError && doneEvent.signaledValue < doneVal)
                doneEvent.signaledValue = doneVal;
            if (finished.status == MTLCommandBufferStatusCompleted) {
                double gEnd = finished.GPUEndTime, gStart = finished.GPUStartTime;
                double cbEnd = fg_atomic_load_double(&completedState->lastGpuEndBits);
                double gpuUs = (gEnd - gStart) * 1e6;
                double fromCbUs = (gEnd > 0 && cbEnd > 0 && gEnd > cbEnd) ? (gEnd - cbEnd) * 1e6 : 0.0;
                double wallUs = (CACurrentMediaTime() - vtSubmitWall) * 1e6;
                double vtUs = fromCbUs > 50.0 && fromCbUs < 100000.0 ? fromCbUs
                            : ((gpuUs > 50.0 && gpuUs < 100000.0) ? gpuUs : wallUs);
                if (vtUs > 0.0 && vtUs < 100000.0) {
                    uint64_t oldVt = atomic_load_explicit(&completedState->vtTimeUsEma, memory_order_relaxed);
                    atomic_store_explicit(&completedState->vtTimeUsEma,
                                          oldVt ? (uint64_t)(oldVt * 0.85 + vtUs * 0.15) : (uint64_t)vtUs,
                                          memory_order_relaxed);
                }
                if (gEnd > 0) fg_atomic_store_double(&completedState->lastGpuEndBits, gEnd);
                if (((FGSceneStats *)stats.contents)->sceneCut > 0.5f && epoch == atomic_load(&g_epoch)) {
                    atomic_store(&g_pending_reset_history, 1);
                    atomic_fetch_add(&g_fg_scene_cuts, 1);
                }
            }
            atomic_store(&completedState->vtOutBusy[outIdx], false);
            atomic_fetch_sub_explicit(&completedState->vtSlotUse[hpi], 1, memory_order_acq_rel);
            atomic_fetch_sub_explicit(&completedState->vtSlotUse[hni], 1, memory_order_acq_rel);
            vtEndUse(completedState);
        }];
        if (decoupled) {
            now = CACurrentMediaTime();
            double gpuEma = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1e6;
            double vtEma = (double)atomic_load_explicit(&s->vtTimeUsEma, memory_order_relaxed) / 1e6;
            double totalEst = gpuEma + (vtEma > 0.0 ? vtEma : 0.004);
            double actualGpuEnd = fg_atomic_load_double(&s->lastGpuEndBits);
            MadeiraFGDecoupledTimes dt = madeira_fg_decoupled_times(
                now, pacing.target_dt, pacing.t_gen, pacing.t_real,
                totalEst, actualGpuEnd, s->estGpuEnd, s->lastReal, mode, panel);
            s->estGpuEnd = dt.est_gpu_end;
            s->lastReal = dt.t_real;
            s->lastGen = now;
            s->waitStreak = 0;
            s->generated++;
            atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_AI_2X, memory_order_relaxed);
            if (dt.t_gen <= now + 0.001) [vtCb presentDrawable:drawable];
            else [vtCb presentDrawable:drawable atTime:dt.t_gen];
            [vtCb commit];
            atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);

            uint64_t token = atomic_fetch_add(&s->realToken, 1) + 1;
            atomic_fetch_add_explicit(&s->vtSlotUse[hni], 1, memory_order_acq_rel);
            MadeiraFGState *state = s;
            CAMetalLayer *capturedLayer = layer;
            id<MTLCommandQueue> capturedDisplayQueue = s->displayQueue;
            id<MTLTexture> realTex = s->hist[hni];
            NSUInteger expW = s->outWidth, expH = s->outHeight;
            MTLPixelFormat expFmt = drawable.texture.pixelFormat;
            BOOL deferredUpscale = s->deferredUpscale;
            double tReal = dt.t_real;
            [cb addScheduledHandler:^(id<MTLCommandBuffer> scheduledCb) {
                if (scheduledCb.status == MTLCommandBufferStatusError ||
                    epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                    atomic_load(&state->realToken) - token > 1) {
                    atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                    atomic_fetch_add(&state->realDropped, 1);
                    return;
                }
                dispatch_async(state->presentQueue, ^{ @autoreleasepool {
                    if (epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                        atomic_load(&state->realToken) - token > 1) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    double w0 = CACurrentMediaTime();
                    id<CAMetalDrawable> realDrawable = realNextDrawable(capturedLayer);
                    double rWait = CACurrentMediaTime() - w0;
                    atomic_store_explicit(&state->lastRealWaitUs, (uint64_t)(fmax(0.0, rWait) * 1e6), memory_order_relaxed);
                    if (epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                        atomic_load(&state->realToken) - token > 1) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    if (!realDrawable || realDrawable.texture.width != expW ||
                        realDrawable.texture.height != expH || realDrawable.texture.pixelFormat != expFmt) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    id<MTLCommandBuffer> realCb = [capturedDisplayQueue commandBuffer];
                    if (!realCb) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    [realCb encodeWaitForEvent:doneEvent value:doneVal];
                    if (deferredUpscale) {
                        if (!madeira_fsr_encode_to_output ||
                            !madeira_fsr_encode_to_output(state->device, realCb, realTex, realDrawable.texture,
                                realTex.width, realTex.height, expW, expH, 0, nil, &state->realScaler)) {
                            atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                            atomic_fetch_add(&state->realDropped, 1);
                            return;
                        }
                    } else {
                        id<MTLBlitCommandEncoder> rBlit = [realCb blitCommandEncoder];
                        [rBlit copyFromTexture:realTex toTexture:realDrawable.texture];
                        [rBlit endEncoding];
                    }
                    [realCb addCompletedHandler:^(__unused id<MTLCommandBuffer> finished) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                    }];
                    if (!commitDisplay(state, realCb, realDrawable, tReal)) {
                        atomic_fetch_sub_explicit(&state->vtSlotUse[hni], 1, memory_order_acq_rel);
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    atomic_fetch_add(&state->realPresented, 1);
                    atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
                }});
            }];
            if (s->generated == 1 || s->frames % 600 == 0) {
                double realWaitMs = (double)atomic_load_explicit(&s->lastRealWaitUs, memory_order_relaxed) / 1000.0;
                double gpuEmaMs = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1000.0;
                double vtMs = (double)atomic_load_explicit(&s->vtTimeUsEma, memory_order_relaxed) / 1000.0;
                double vtLoadMs = (double)atomic_load_explicit(&s->vtLoadMsX10, memory_order_relaxed) / 10.0;
                dprintf(STDERR_FILENO, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu real=%llu drop=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms gpu=%.1f ms vt=1 vt_ms=%.2f vt_load_ms=%.1f in=%lux%lu out=%lux%lu deferred_up=%d step=%lu panel=%dHz mode=%d decoupled=1 vt_res=%lux%lu\n",
                        s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                        (unsigned long long)atomic_load(&s->realPresented), (unsigned long long)atomic_load(&s->realDropped),
                        s->ema*1000, pacing.target_dt*1000, realWaitMs, gpuEmaMs, vtMs, vtLoadMs,
                        (unsigned long)s->inWidth, (unsigned long)s->inHeight,
                        (unsigned long)s->outWidth, (unsigned long)s->outHeight, s->deferredUpscale,
                        (unsigned long)s->lumaStep, panel, mode,
                        (unsigned long)s->vtWidth, (unsigned long)s->vtHeight);
            }
            return 1;
        }
        now = CACurrentMediaTime();
        pacing = madeira_fg_pacing_v2(0, extraWait, s->ema, now, s->lastReal, mode, panel);
        if (extraWait > 0.002 || pacing.t_gen <= now + 0.001) [vtCb presentDrawable:extra];
        else [vtCb presentDrawable:extra atTime:pacing.t_gen];
        [vtCb commit];
        if (pacing.t_real <= now + 0.001) [cb presentDrawable:drawable];
        else [cb presentDrawable:drawable atTime:pacing.t_real];
        atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_AI_2X, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_presented, 2, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
        s->lastReal = pacing.t_real;
        s->lastGen = now;
        s->generated++;
        if (s->generated == 1 || s->frames % 600 == 0) {
            double vtMs = (double)atomic_load_explicit(&s->vtTimeUsEma, memory_order_relaxed) / 1000.0;
            double vtLoadMs = (double)atomic_load_explicit(&s->vtLoadMsX10, memory_order_relaxed) / 10.0;
            dprintf(STDERR_FILENO, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms vt=1 vt_ms=%.2f vt_load_ms=%.1f panel=%dHz mode=%d vt_res=%lux%lu\n",
                    s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, pacing.target_dt*1000, extraWait*1000, vtMs, vtLoadMs, panel, mode,
                    (unsigned long)s->vtWidth, (unsigned long)s->vtHeight);
        }
        return 1;
    }
#else
    (void)cb; (void)drawable; (void)src; (void)def; (void)mode; (void)panel;
#endif
    return 0;
}

static int presentLocked(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                         MadeiraFGOffscreenDrawable *offscreen, const MadeiraFSRDeferredUpscale *def,
                         int mode, int panel, MadeiraFGState **outOld) {
    BOOL isOffscreen = offscreen != nil;
    CAMetalLayer *layer = drawable.layer;
    id<MTLTexture> dstTex = drawable.texture;
    id<MTLTexture> src = def ? def->srcTex : dstTex;
    if (!src) return 0;
    NSUInteger outW = def ? (dstTex ? dstTex.width : def->outW) : src.width;
    NSUInteger outH = def ? (dstTex ? dstTex.height : def->outH) : src.height;
    double now = CACurrentMediaTime();
    int fgMode = madeira_fg_hook_enabled();
    if (fgMode <= 0) return 0;
    // A drawable obtained just before a live toggle still has the old usage.
    // Deferred non-flipY inputs (DX11/D3D9 backbuffers) are ingested via MTLBlitCommandEncoder,
    // which does NOT require MTLTextureUsageShaderRead on src (DX11 backbuffers often only have RenderTarget).
    BOOL needSrcShaderRead = (!def || def->flipY != 0);
    if (!isOffscreen && layer.framebufferOnly) {
        static double lastRequest;
        if (now-lastRequest > 0.25) {
            lastRequest = now;
            dispatch_async(dispatch_get_main_queue(), ^{ layer.framebufferOnly = NO; });
        }
        if (!def) return 0;
    }
    if (!isOffscreen && needSrcShaderRead && !(src.usage & MTLTextureUsageShaderRead)) {
        return 0;
    }
    BOOL oneLayer = envf("MADEIRA_FRAMEGEN_ONE_LAYER", 1) != 0;
    if (g_fg && g_fg->layer != layer && oneLayer && now-g_fg->lastActive < 2 &&
        src.width*src.height <= g_fg->width*g_fg->height) return 0;
    double prevPresent = g_last_present_time;
    g_last_present_time = now;
    if (!g_fg && fgMode == 1) {
        double cap = mode == 3 ? 1.0 / 30 : mode == 4 ? 1.0 / 40 : mode == 1 ? 1.0 / 60 : 0;
        if (cap > 0 && cap * 0.5 < 1.0 / (panel * 1.08)) return 0;
        if (prevPresent > 0) {
            double dt = now - prevPresent;
            if (dt > 1.0 / 15.0) return 0;
            if (cap == 0 && dt < 1.0 / (panel * 0.78)) return 0;
        }
    }
    MTLPixelFormat normFmt = fgNonSrgbFormat(src.pixelFormat);
    if (!g_fg && fgMemGpuRearmBlocked()) {
        /* Build 152: hold FrameGen rebuild during active memory pressure / recovery cooldown
         * without mutating g_live or persisted graphics settings; caller presents natively. */
        atomic_store_explicit(&g_fg_paused_by_mem, 1, memory_order_relaxed);
        atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
        return 0;
    }
    if (!g_fg || g_fg->requestedMode != fgMode || g_fg->layer != layer || g_fg->queue != cb.commandQueue ||
        g_fg->width != src.width || g_fg->height != src.height || g_fg->format != normFmt ||
        g_fg->deferredUpscale != (def != NULL) || g_fg->outWidth != outW || g_fg->outHeight != outH) {
        if (outOld) *outOld = g_fg;
        noteFG(g_fg, CS2_REPLACE);
        clearOffscreenPool(NO); // setup re-arms only an actual Adaptive state.
        unsigned newEpoch = atomic_fetch_add(&g_epoch, 1) + 1;
        g_fg = setup(cb, layer, src, fgMode, newEpoch);
        if (g_fg) {
            noteFG(g_fg, CS2_SETUP);
            if (atomic_exchange_explicit(&g_fg_paused_by_mem, 0, memory_order_relaxed))
                dprintf(STDERR_FILENO, "[mem-auto] action=gpu-rearm subsys=framegen epoch=%u mode=%d\n", newEpoch, fgMode);
        }
        else {
            uint64_t token = cs2_diag_token(layer);
            if (token) cs2_diag_fg(token, CS2_SETUP_FAILED, newEpoch, fgMode);
        }
        if (g_fg) {
            g_fg->outWidth = outW;
            g_fg->outHeight = outH;
            g_fg->deferredUpscale = def != NULL;
        }
        if (!g_fg && isAdaptiveMode(fgMode)) clearOffscreenPool(NO);
    }
    MadeiraFGState *s = g_fg;
    if (!s) return 0;
    s->lastActive = now; s->frames++;
    if (isAdaptiveMode(s->fgMode)) {
        return presentAdaptiveLocked(s, cb, src, offscreen, def, panel);
    }
    if (offscreen) return 0;
    if (s->fgMode == 3) {
        return presentVT2xLocked(s, cb, drawable, src, def, mode, panel);
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        BOOL decoupled = envf("MADEIRA_FRAMEGEN_DECOUPLED", 1) != 0;
        BOOL reset = atomic_exchange(&g_pending_reset_history, 0) != 0;
        if (reset) {
            atomic_fetch_add(&s->realToken, 2);
            s->havePrev = 0; s->resetHud = 1; s->lastReal = 0; s->lastExtraWait = 0; s->waitStreak = 0; s->estGpuEnd = 0;
        }
        double gap = s->lastInput > 0 ? now-s->lastInput : 0;
        s->lastInput = now;
        double prevExtraWait = decoupled ? 0.0 : s->lastExtraWait;
        s->lastExtraWait = 0;
        MadeiraFGPacing pacing = madeira_fg_pacing_v2(gap, prevExtraWait, s->ema, now, s->lastReal, mode, panel);
        s->ema = pacing.ema_dt;
        if (pacing.bypass == 2 || (!decoupled && s->waitStreak >= 3)) {
            atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
            atomic_fetch_add(&s->realToken, 2);
            s->slow++; s->havePrev = 0; s->resetHud = 1; s->ema = 0; s->lastReal = 0; s->waitStreak = 0; s->estGpuEnd = 0; return 0;
        }
        // Never recycle shared stats while a previous submission uses them.
        int slot = -1;
        for (int i = 0; i < 3; i++) if (!atomic_exchange(&s->busy[i], true)) { slot = i; break; }
        if (slot < 0) {
            atomic_fetch_add(&s->realToken, 2);
            s->nodraw++; s->havePrev = 0; s->resetHud = 1; s->lastReal = 0; s->estGpuEnd = 0; return 0;
        }
        id<MTLBuffer> stats = s->sceneBuf[slot];
        memset(stats.contents, 0, sizeof(FGSceneStats));
        unsigned epoch = atomic_load(&g_epoch);
        MadeiraFGState *completedState = s;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            noteCommandError(completedState, finished);
            if (finished.status == MTLCommandBufferStatusCompleted) {
                double gStart = finished.GPUStartTime, gEnd = finished.GPUEndTime;
                double gDur = gEnd - gStart;
                if (gDur > 0.0002 && gDur < 0.100) {
                    uint64_t prevUs = atomic_load_explicit(&completedState->gpuTimeUsEma, memory_order_relaxed);
                    double prevSec = prevUs ? (double)prevUs / 1e6 : gDur;
                    double nextSec = prevSec * 0.80 + gDur * 0.20;
                    atomic_store_explicit(&completedState->gpuTimeUsEma, (uint64_t)(nextSec * 1e6), memory_order_relaxed);
                    fg_atomic_store_double(&completedState->lastGpuEndBits, gEnd);
                }
                if (((FGSceneStats *)stats.contents)->sceneCut > 0.5 && epoch == atomic_load(&g_epoch)) {
                    atomic_store(&g_pending_reset_history, 1);
                    atomic_fetch_add(&g_fg_scene_cuts, 1);
                }
            }
            atomic_store(&completedState->busy[slot], false);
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
        int pi = s->index, ni = 1 - pi;
        int hpi = s->histIndex, hni = (hpi + 1) % 3;
        if (!ingestFrame(s, cb, src, s->hist[hni], def)) return 0;
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setTexture:s->hist[hni] atIndex:0]; [e setTexture:s->pyramid[ni][0] atIndex:1];
        [e setBytes:&cfg length:sizeof(cfg) atIndex:0];
        dispatch(e, s->luma, s->pyramid[ni][0]);
        for (int level = 1; level < 3; level++) {
            [e setTexture:s->pyramid[ni][level-1] atIndex:0]; [e setTexture:s->pyramid[ni][level] atIndex:1];
            dispatch(e, s->down, s->pyramid[ni][level]);
        }
        s->index = ni;
        s->histIndex = hni;
        if (!s->havePrev || pacing.bypass) {
            if (pacing.bypass) atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
            atomic_fetch_add(&s->realToken, 2);
            [e endEncoding]; s->havePrev = 1; s->resetHud = 1; s->lastReal = 0; s->estGpuEnd = 0;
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
        [e setTexture:s->hist[hni] atIndex:2]; [e setTexture:s->hist[hpi] atIndex:3]; [e setTexture:s->motion atIndex:4];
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
        fi.colorTexture = s->hist[hni]; fi.prevColorTexture = s->hist[hpi]; fi.motionTexture = s->motion;
        fi.depthTexture = s->depth; fi.outputTexture = s->out;
        fi.motionVectorScaleX = (float)s->inWidth / (float)s->width;
        fi.motionVectorScaleY = (float)s->inHeight / (float)s->height;
        fi.deltaTime = (float)pacing.target_dt; fi.nearPlane = 0.1; fi.farPlane = 1000;
        fi.fieldOfView = 60; fi.aspectRatio = (float)s->width/(float)s->height;
        fi.jitterOffsetX = fi.jitterOffsetY = 0; fi.shouldResetHistory = s->resetHud;
        [fi encodeToCommandBuffer:cb];
        s->resetHud = 0;
        if (decoupled) {
            // Decoupled 1-drawable-per-CB path: overwrite caller's `drawable` in-place
            // with the generated frame so `cb` holds only 1 drawable (breaking iOS's
            // 3-drawable 80 Hz cap), then present the saved real frame from `hist[hni]`
            // on a separate command buffer once `cb` is scheduled.
            if (!encodeGeneratedFrame(s, cb, drawable.texture, s->hist[hni], stats)) {
                atomic_fetch_add(&s->realToken, 1); s->nodraw++; s->lastReal = 0; return 0;
            }
            now = CACurrentMediaTime();
            double gpuEma = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1e6;
            double actualGpuEnd = fg_atomic_load_double(&s->lastGpuEndBits);
            MadeiraFGDecoupledTimes dt = madeira_fg_decoupled_times(
                now, pacing.target_dt, pacing.t_gen, pacing.t_real,
                gpuEma, actualGpuEnd, s->estGpuEnd, s->lastReal, mode, panel);
            s->estGpuEnd = dt.est_gpu_end;
            s->lastReal = dt.t_real;
            s->lastGen = now;
            s->waitStreak = 0;
            s->generated++;
            atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_METALFX_2X, memory_order_relaxed);
            if (dt.t_gen <= now + 0.001) [cb presentDrawable:drawable];
            else [cb presentDrawable:drawable atTime:dt.t_gen];
            atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
            uint64_t token = atomic_fetch_add(&s->realToken, 1) + 1;
            MadeiraFGState *state = s;
            CAMetalLayer *capturedLayer = layer;
            id<MTLCommandQueue> capturedQueue = s->queue;
            id<MTLTexture> realTex = s->hist[hni];
            NSUInteger expW = s->outWidth, expH = s->outHeight;
            MTLPixelFormat expFmt = drawable.texture.pixelFormat;
            BOOL deferredUpscale = s->deferredUpscale;
            double tReal = dt.t_real;
            [cb addScheduledHandler:^(__unused id<MTLCommandBuffer> scheduledCb) {
                if (epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                    atomic_load(&state->realToken) - token > 1) {
                    atomic_fetch_add(&state->realDropped, 1);
                    return;
                }
                dispatch_async(state->presentQueue, ^{ @autoreleasepool {
                    if (epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                        atomic_load(&state->realToken) - token > 1) {
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    double w0 = CACurrentMediaTime();
                    id<CAMetalDrawable> realDrawable = realNextDrawable(capturedLayer);
                    double rWait = CACurrentMediaTime() - w0;
                    atomic_store_explicit(&state->lastRealWaitUs, (uint64_t)(fmax(0.0, rWait) * 1e6), memory_order_relaxed);
                    if (epoch != atomic_load(&g_epoch) || !madeira_fg_hook_enabled() ||
                        atomic_load(&state->realToken) - token > 1) {
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    if (!realDrawable || realDrawable.texture.width != expW ||
                        realDrawable.texture.height != expH || realDrawable.texture.pixelFormat != expFmt) {
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    id<MTLCommandBuffer> realCb = [capturedQueue commandBuffer];
                    if (!realCb) { atomic_fetch_add(&state->realDropped, 1); return; }
                    if (deferredUpscale) {
                        if (!madeira_fsr_encode_to_output ||
                            !madeira_fsr_encode_to_output(state->device, realCb, realTex, realDrawable.texture,
                                realTex.width, realTex.height, expW, expH, 0, nil, &state->realScaler)) {
                            atomic_fetch_add(&state->realDropped, 1); return;
                        }
                    } else {
                        id<MTLBlitCommandEncoder> rBlit = [realCb blitCommandEncoder];
                        [rBlit copyFromTexture:realTex toTexture:realDrawable.texture];
                        [rBlit endEncoding];
                    }
                    if (!commitDisplay(state, realCb, realDrawable, tReal)) {
                        atomic_fetch_add(&state->realDropped, 1);
                        return;
                    }
                    atomic_fetch_add(&state->realPresented, 1);
                    atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
                }});
            }];
            if (s->generated == 1 || s->frames % 600 == 0) {
                double realWaitMs = (double)atomic_load_explicit(&s->lastRealWaitUs, memory_order_relaxed) / 1000.0;
                double gpuEmaMs = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1000.0;
                dprintf(STDERR_FILENO, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu real=%llu drop=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms gpu=%.1f ms in=%lux%lu out=%lux%lu deferred_up=%d step=%lu panel=%dHz mode=%d decoupled=1\n",
                        s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                        (unsigned long long)atomic_load(&s->realPresented), (unsigned long long)atomic_load(&s->realDropped),
                        s->ema*1000, pacing.target_dt*1000, realWaitMs, gpuEmaMs,
                        (unsigned long)s->inWidth, (unsigned long)s->inHeight,
                        (unsigned long)s->outWidth, (unsigned long)s->outHeight, s->deferredUpscale,
                        (unsigned long)s->lumaStep, panel, mode);
            }
            return 1;
        }
        double tWait0 = CACurrentMediaTime();
        id<CAMetalDrawable> extra = realNextDrawable(layer);
        double extraWait = CACurrentMediaTime() - tWait0;
        s->lastExtraWait = extraWait;
        if (extraWait > 0.010) s->waitStreak++;
        else if (extraWait <= 0.004) s->waitStreak = 0;
        else if (s->waitStreak > 0) s->waitStreak--;
        if (!extra || extra.texture.width != s->outWidth || extra.texture.height != s->outHeight) {
            s->nodraw++; s->lastReal = 0; return 0;
        }
        if (!encodeGeneratedFrame(s, cb, extra.texture, s->hist[hni], stats)) {
            s->nodraw++; s->lastReal = 0; return 0;
        }
        if (s->deferredUpscale && (!madeira_fsr_encode_to_output ||
            !madeira_fsr_encode_to_output(s->device, cb, s->hist[hni], drawable.texture,
                s->width, s->height, s->outWidth, s->outHeight, 0, nil, &s->genScaler))) {
            s->nodraw++; s->lastReal = 0; return 0;
        }
        now = CACurrentMediaTime();
        pacing = madeira_fg_pacing_v2(0, extraWait, s->ema, now, s->lastReal, mode, panel);
        if (extraWait > 0.002 || pacing.t_gen <= now + 0.001) [cb presentDrawable:extra];
        else [cb presentDrawable:extra atTime:pacing.t_gen];
        if (extraWait > 0.002 || pacing.t_real <= now + 0.001) [cb presentDrawable:drawable];
        else [cb presentDrawable:drawable atTime:pacing.t_real];
        atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_METALFX_2X, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_presented, 2, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_hud_fg_generated, 1, memory_order_relaxed);
        s->lastReal = (extraWait > 0.002) ? now : pacing.t_real; s->lastGen = now; s->generated++;
        if (s->generated == 1 || s->frames % 600 == 0)
            dprintf(STDERR_FILENO, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms panel=%dHz mode=%d\n",
                    s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, pacing.target_dt*1000, extraWait*1000, panel, mode);
        return 1;
    }
    return 0;
}
static int finishDeferredFallback(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                                   MadeiraFGOffscreenDrawable *offscreen,
                                   const MadeiraFSRDeferredUpscale *def) {
    if (def) {
        if (!madeira_fsr_encode_to_output) return -1;
        // Upscale the guest image directly. The offscreen output was deliberately
        // left empty by the deferred handoff, so copying it would show black.
        id<CAMetalDrawable> real = offscreen ? realNextDrawable(offscreen->_layer) : drawable;
        attachOffscreenRelease(cb, offscreen);
        if (real) {
            pthread_mutex_lock(&g_fallback_mu);
            // A scaler owns reusable scratch textures. Recreate it when the
            // command queue changes so independent GPU queues cannot race.
            if (fallbackQueue != cb.commandQueue) {
                fallbackScaler = nil;
                fallbackQueue = cb.commandQueue;
            }
            NSUInteger dstW = real.texture ? real.texture.width : def->outW;
            NSUInteger dstH = real.texture ? real.texture.height : def->outH;
            int encoded = madeira_fsr_encode_to_output(cb.device, cb, def->srcTex, real.texture,
                def->inW, def->inH, dstW, dstH, def->flipY, def->waitFence, &fallbackScaler);
            pthread_mutex_unlock(&g_fallback_mu);
            if (!encoded) return -1;
            if (offscreen) {
                [cb presentDrawable:real];
                atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
            }
        } else return -1;
        return offscreen ? 1 : 0;
    }
    if (offscreen) {
        id<CAMetalDrawable> real = materializeOffscreenToReal(cb, offscreen);
        if (real) {
            [cb presentDrawable:real];
            atomic_fetch_add_explicit(&g_hud_fg_presented, 1, memory_order_relaxed);
            return 1;
        }
        return -1;
    }
    return 0;
}

int madeira_fg_hook_present(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable, int mode, int panel) {
    if (!cb || !drawable) return 0;
    ensureMemoryWarningObserver();
    MadeiraFGOffscreenDrawable *offscreen =
        [drawable isKindOfClass:[MadeiraFGOffscreenDrawable class]] ? (MadeiraFGOffscreenDrawable *)drawable : nil;
    MadeiraFSRDeferredUpscale def = {0};
    BOOL hasDeferred = madeira_fsr_take_deferred && madeira_fsr_take_deferred(cb, &def);
    if (!offscreen && !hasDeferred && (atomic_load(&g_uncapped) || !madeira_fg_hook_enabled())) return 0;
    if (offscreen) {
        attachOffscreenRelease(cb, offscreen);
        pthread_mutex_lock(&g_fg_mu);
    } else if (pthread_mutex_trylock(&g_fg_mu)) {
        return finishDeferredFallback(cb, drawable, offscreen, hasDeferred ? &def : NULL);
    }
    int result = 0;
    MadeiraFGState *released = nil;
    MadeiraFGState *replaced = nil;
    enum cs2_fg_event releaseEvent = CS2_RELEASE_IDLE;
    if (!madeira_fg_hook_enabled()) {
        releaseEvent = CS2_RELEASE_MODE;
        atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_OFF, memory_order_relaxed);
        if (g_fg) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    } else if (mode == 2 || atomic_load(&g_uncapped)) {
        releaseEvent = CS2_RELEASE_MODE;
        atomic_store_explicit(&g_hud_fg_engine, MADEIRA_FG_ENGINE_BYPASS, memory_order_relaxed);
        if (g_fg) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    } else @autoreleasepool {
        result = presentLocked(cb, drawable, offscreen, hasDeferred ? &def : NULL,
            mode, panel >= 30 && panel <= 240 ? panel : atomic_load(&g_panel), &replaced);
        if (!result && g_fg && CACurrentMediaTime() - g_fg->lastGen > 10.0) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    }
    if (released) {
        noteFG(released, releaseEvent);
        if (released->fgMode == 5) {
            atomic_store_explicit(&g_gpu_meter_auto_fg, 0, memory_order_relaxed);
            atomic_store_explicit(&g_auto_active_submode, -1, memory_order_relaxed);
        }
        clearOffscreenPool(YES);
    }
    pthread_mutex_unlock(&g_fg_mu);
    if (released && released->fgMode == 5) syncGpuMeterEnabled();
    stopDisplayLink(replaced);
    stopDisplayLink(released);
    releaseVTResources(replaced);
    releaseVTResources(released);
    releaseScalerResources(replaced);
    releaseScalerResources(released);
    if (released)
        dprintf(STDERR_FILENO, "[framegen] released GPU textures (memory pressure / idle)\n");
    // Safety invariant: a virtual MadeiraFGOffscreenDrawable must NEVER escape
    // to caller's [cb presentDrawable:drawable]. Materialize and present if
    // Adaptive couldn't consume it (e.g. concurrent live toggle / mode change).
    if (!result)
        result = finishDeferredFallback(cb, drawable, offscreen, hasDeferred ? &def : NULL);
    if (result > 0)
        atomic_fetch_add_explicit(&g_hud_fg_hijacked, 1, memory_order_relaxed);
    return result;
}
