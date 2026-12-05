// One GPU pipeline shared by all presentation APIs. No CPU waits on GPU work.
#import "MadeiraFrameGen.h"
#import "MadeiraFSR1.h"
#import <MetalFX/MetalFX.h>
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
extern int madeira_fsr_take_deferred(id<MTLCommandBuffer>, MadeiraFSRDeferredUpscale *) __attribute__((weak));
extern int madeira_fsr_has_deferred(id<MTLCommandBuffer>) __attribute__((weak));
extern int madeira_fsr_is_upscaling_active(void) __attribute__((weak));
extern int madeira_fsr_encode_to_output(id<MTLDevice>, id<MTLCommandBuffer>,
    id<MTLTexture>, id<MTLTexture>, NSUInteger, NSUInteger, NSUInteger, NSUInteger,
    int, id<MTLFence>, id __strong *) __attribute__((weak));
extern int madeira_fsr_copy_flip_y(id<MTLDevice>, id<MTLCommandBuffer>,
    id<MTLTexture>, id<MTLTexture>, id<MTLFence>) __attribute__((weak));
extern int madeira_fsr_is_pixel_art_backend(void) __attribute__((weak));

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
"  int r2=(r/2)*2;\n"
"  for(int y=-r2;y<=r2;y+=2) for(int x=-r2;x<=r2;x+=2) { float2 v=float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0015*float(abs(x)+abs(y)); if(e<best) { best=e; mv=v; } }\n"
"  // Check immediate 1-px neighbors of origin so odd small motion never loses to an aliased stride-2 match.\n"
"  for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { if(x==0 && y==0) continue; float2 v=float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0015*float(abs(x)+abs(y)); if(e<best) { best=e; mv=v; } }\n"
"  float2 base=mv;\n"
"  for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { if(x==0 && y==0) continue; float2 v=clamp(base+float2(x,y),float2(-r),float2(r)); float e=sad(cur,prev,float2(p),v)+0.0015*(abs(v.x)+abs(v.y)); if(e<best) { best=e; mv=v; } } out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"kernel void fg_flow_refine_8(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> coarse [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], constant FGParams &cfg [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 base=round(float2(coarse.sample(linearPixel,(float2(p)+0.5)*0.5).rg)*cfg.coarseScale), mv=0; float best=sad(cur,prev,float2(p),mv);\n"
"  // Neighbor hypotheses rescue a locally ambiguous coarse patch before refinement.\n"
"  float seedCost=sad(cur,prev,float2(p),base);\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) { float2 seed=round(float2(coarse.sample(linearPixel,floor((float2(p)+0.5)*0.5)+0.5+float2(sx,sy)).rg)*cfg.coarseScale); float cost=sad(cur,prev,float2(p),seed); if(cost<seedCost) { seedCost=cost; base=seed; } }\n"
"  for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=base+float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0005*length(v); if(e<best) { best=e; mv=v; } }\n"
"  // Only run origin 5x5 recovery when a distant coarse seed failed to find a clean match.\n"
"  if(any(abs(base)>2.0) && best>0.025) {\n"
"    for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0005*length(v); if(e<best) { best=e; mv=v; } }\n"
"  }\n"
"  out.write(half4(half2(mv),0,0),p);\n"
"}\n"
"float parabola(float a,float b,float c) { float d=a-2*b+c; return d>1e-6 ? clamp(0.5*(a-c)/d,-0.5,0.5) : 0; }\n"
"kernel void fg_flow_refine_4_subpx(texture2d<half,access::sample> cur [[texture(0)]], texture2d<half,access::sample> prev [[texture(1)]], texture2d<half,access::sample> flow8 [[texture(2)]], texture2d<half,access::write> out [[texture(3)]], uint2 p [[thread_position_in_grid]]) {\n"
"  if(any(p>=uint2(out.get_width(),out.get_height()))) return;\n"
"  float2 base=round(float2(flow8.sample(linearPixel,(float2(p)+0.5)*0.5).rg)*2), mv=0; float best=sad(cur,prev,float2(p),mv); int2 b=int2(9);\n"
"  float seedCost=sad(cur,prev,float2(p),base);\n"
"  for(int sy=-1;sy<=1;sy++) for(int sx=-1;sx<=1;sx++) { float2 seed=round(float2(flow8.sample(linearPixel,floor((float2(p)+0.5)*0.5)+0.5+float2(sx,sy)).rg)*2); float cost=sad(cur,prev,float2(p),seed); if(cost<seedCost) { seedCost=cost; base=seed; } }\n"
"  for(int y=-2;y<=2;y++) for(int x=-2;x<=2;x++) { float2 v=base+float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0005*length(v); if(e<best) { best=e; mv=v; b=int2(x,y); } }\n"
"  // Keep a small 3x3 refinement around the local flow median. Repeated or\n"
"  // low-contrast patches can prefer a distant seed even on a uniform pan.\n"
"  half xs[9],ys[9]; uint k=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { half2 v=flow8.sample(linearPixel,(float2(p)+0.5)*0.5+float2(x,y)).rg*half(2); xs[k]=v.x; ys[k++]=v.y; }\n"
"  for(uint pass=0;pass<9;pass++) for(uint j=pass%2;j+1<9;j+=2) { half a=xs[j],c=xs[j+1]; xs[j]=min(a,c); xs[j+1]=max(a,c); a=ys[j]; c=ys[j+1]; ys[j]=min(a,c); ys[j+1]=max(a,c); }\n"
"  float2 robust=round(float2(xs[4],ys[4]));\n"
"  if(any(robust!=base) && best>0.035) {\n"
"    for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { float2 v=robust+float2(x,y); float e=sad(cur,prev,float2(p),v)+0.0005*length(v); if(e<best) { best=e; mv=v; b=int2(x,y); } }\n"
"  }\n"
"  if(all(abs(b)<=int2(1))) { float2 q=float2(p); float center=sad(cur,prev,q,mv); float sx=parabola(sad(cur,prev,q,mv-float2(1,0)),center,sad(cur,prev,q,mv+float2(1,0))); float sy=parabola(sad(cur,prev,q,mv-float2(0,1)),center,sad(cur,prev,q,mv+float2(0,1))); mv+=float2(sx,sy); } out.write(half4(half2(mv),0,0),p);\n"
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
"  float2 invSz=1.0/sz; float2 p=in.uv*sz;\n"
"  float invStep=1.0/float(max(u.lumaStep,1)); float2 q=p*invStep;\n"
"  half conf=hudMask.sample(linPx,q).r;\n"
"  half hMask=smoothstep(half(0.38),half(0.72),conf)*half(u.hudStrength);\n"
"  half4 curCenter=curCol.sample(linNorm,in.uv);\n"
"  half4 prevCenter=prevCol.sample(linNorm,in.uv);\n"
"  if(hMask>half(0.25)) { half3 cd=abs(curCenter.rgb-prevCenter.rgb); if(max(cd.r,max(cd.g,cd.b))<half(0.025)) return float4(curCenter); }\n"
"  float2 v0=float2(fwdFlow.sample(linPx,q).rg)*u.mvScale;\n"
"  float2 vAdv=float2(fwdFlow.sample(linPx,(p-(1.0-u.t)*v0)*invStep).rg)*u.mvScale;\n"
"  float2 bestV=vAdv;\n"
"  half4 bestC0=prevCol.sample(linNorm,(p+u.t*vAdv)*invSz);\n"
"  half4 bestC1=curCol.sample(linNorm,(p-(1.0-u.t)*vAdv)*invSz);\n"
"  float bestErr=float(dot(abs(bestC0.rgb-bestC1.rgb),half3(0.299,0.587,0.114)));\n"
"  if(length(vAdv-v0)>1.5 || bestErr>0.045) {\n"
"    float2 vBwd=-float2(bwdFlow.sample(linPx,(p+u.t*v0)*(invStep*0.5)).rg)*u.bwdScale;\n"
"    // vAdv's center samples are already in bestC0/bestC1.\n"
"    float2 cands[2]={v0,vBwd};\n"
"    float bias[2]={0.005,0.010};\n"
"    for(int i=0;i<2;i++) {\n"
"      float2 v=cands[i];\n"
"      float2 base0=p+u.t*v, base1=p-(1.0-u.t)*v;\n"
"      half4 c0=prevCol.sample(linNorm,base0*invSz);\n"
"      half4 c1=curCol.sample(linNorm,base1*invSz);\n"
"      float err=float(dot(abs(c0.rgb-c1.rgb),half3(0.299,0.587,0.114)))+bias[i];\n"
"      if(err<bestErr) { bestErr=err; bestC0=c0; bestC1=c1; bestV=v; }\n"
"    }\n"
"  }\n"
"  float2 p0=p+u.t*bestV, p1=p-(1.0-u.t)*bestV;\n"
"  float fb0=length(bestV+float2(bwdFlow.sample(linPx,p0*(invStep*0.5)).rg)*u.bwdScale);\n"
"  float fb1=length(float2(fwdFlow.sample(linPx,p1*invStep).rg)*u.mvScale+float2(bwdFlow.sample(linPx,(p1+bestV)*(invStep*0.5)).rg)*u.bwdScale);\n"
"  float sharpT=mix(u.t,smoothstep(0.18,0.82,u.t),smoothstep(0.025,0.12,bestErr));\n"
"  float occ=smoothstep(0.05,0.18,bestErr);\n"
"  float fbDiff=clamp((fb0-fb1)*0.30,-1.0,1.0);\n"
"  float pref=clamp(0.5+0.5*fbDiff,0.0,1.0);\n"
"  float disoccPref=mix(smoothstep(0.32,0.68,u.t),pref,smoothstep(0.5,2.2,abs(fb0-fb1)));\n"
"  float w=mix(sharpT,disoccPref,occ);\n"
"  half4 outCol=mix(bestC0,bestC1,half(w));\n"
"  float fail=smoothstep(0.22,0.40,bestErr);\n"
"  half4 nearestReal=mix(prevCenter,curCenter,half(smoothstep(0.42,0.58,u.t)));\n"
"  outCol=mix(outCol,nearestReal,half(fail*0.70));\n"
"  float sharpAmt=(1.0-float(hMask))*(1.0-fail)*0.32;\n"
"  if(u.disableSharpen==0 && sharpAmt>0.02) {\n"
"    half3 avgN, sc;\n"
"    if(w>=0.5) {\n"
"      sc=bestC1.rgb;\n"
"      avgN=half(0.25)*(curCol.sample(linNorm,(p1+float2(-1,0))*invSz).rgb+curCol.sample(linNorm,(p1+float2(1,0))*invSz).rgb+curCol.sample(linNorm,(p1+float2(0,-1))*invSz).rgb+curCol.sample(linNorm,(p1+float2(0,1))*invSz).rgb);\n"
"    } else {\n"
"      sc=bestC0.rgb;\n"
"      avgN=half(0.25)*(prevCol.sample(linNorm,(p0+float2(-1,0))*invSz).rgb+prevCol.sample(linNorm,(p0+float2(1,0))*invSz).rgb+prevCol.sample(linNorm,(p0+float2(0,-1))*invSz).rgb+prevCol.sample(linNorm,(p0+float2(0,1))*invSz).rgb);\n"
"    }\n"
"    outCol.rgb=clamp(outCol.rgb+clamp(sc-avgN,half(-0.07),half(0.07))*half(sharpAmt),half(0.0),half(1.0));\n"
"  }\n"
"  outCol=mix(outCol,curCenter,hMask*half(0.85));\n"
"  return float4(float3(outCol.rgb),1.0);\n"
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
        [blit copyFromTexture:srcTex toTexture:real.texture];
        [blit endEncoding];
    }
    return real;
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

@interface MadeiraFGState : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLCommandQueue> displayQueue;
    id<MTLCommandQueue> flowQueue;
    id<MTLSharedEvent> adaptIngestEvent;
    uint64_t adaptIngestSeq;
    id<MTLLibrary> library;
    id<MTLFXFrameInterpolator> interpolator API_AVAILABLE(ios(26.0), macos(26.0));
    id<MTLComputePipelineState> luma, down, scene, coarse, refine8, refine4, filter, hudDilate, upsample;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *presentPipelines;
    NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *adaptivePipelines;
    id<MTLTexture> hist[3], pyramid[2][3], hud[2], hudDilated, flow16, fwd8, bwd8, raw4, clean4, motion, depth, out;
    id<MTLBuffer> sceneBuf[3];
    atomic_bool busy[3];
    // Adaptive 120 Hz ring (5 slots with explicit GPU write/read/pin locks)
    id<MTLTexture> adaptColor[kAdaptiveSlots];
    id<MTLTexture> adaptClean4[kAdaptiveSlots];
    id<MTLTexture> adaptBwd8[kAdaptiveSlots];
    id<MTLTexture> adaptHud[kAdaptiveSlots];
    id<MTLBuffer> adaptSceneBuf[kAdaptiveSlots];
    double slotTs[kAdaptiveSlots];
    int slotPrev[kAdaptiveSlots];
    int slotReady[kAdaptiveSlots];
    int slotWriting[kAdaptiveSlots];
    int slotReaders[kAdaptiveSlots];
    uint64_t slotSeq[kAdaptiveSlots];
    pthread_mutex_t adaptMu;
    int adaptLastWritten, adaptPrevWritten;
    int adaptPinnedPrev, adaptPinnedCur;
    uint64_t adaptSeqCounter, adaptLastPresentedSeq, adaptLastPresentedRealSeq, adaptLastReadySeq;
    double adaptEmaDt, adaptLag, adaptDispTime, adaptLastReadyTs, adaptLastPresentedTs;
    float adaptMvScale, adaptBwdScale, adaptHudStrength;
    int adaptHighFpsBypass, adaptHighFpsStreak;
    int adaptivePaceMode, adaptPanelHz;
    _Atomic int adaptDisplayHz;
    double adaptRefreshSince; // main/display-link thread only
    double adaptThermalPollTs; // main/display-link thread only
    uint64_t adaptSynthSeq;
    unsigned adaptSynthCountForSeq;
    unsigned long long zerocopy;
    // Scalers and scratch outputs are confined to their encoding queues:
    // displayScaler/realScaler/adaptSynthOut: presentQueue; genScaler/genResolved: game CB.
    id displayScaler, genScaler, realScaler;
    id<MTLTexture> adaptSynthOut, genResolved;
    int fgMode, requestedMode; // active mode may fall back from MetalFX 2x to Adaptive
    unsigned epoch;
    dispatch_queue_t presentQueue;
    _Atomic uint64_t realToken, realPresented, realDropped, adaptiveClamped, lastRealWaitUs, gpuTimeUsEma, lastGpuEndBits, dispSkipped;
    _Atomic int dispGpuInFlight;
    _Atomic uint64_t dispGpuUsEma, paceSkipped;
    _Atomic bool adaptResetRequested;
    _Atomic bool tickInFlight, displayLinkArmed;
#if TARGET_OS_IOS
    CADisplayLink *displayLink;
#endif
    __weak CAMetalLayer *layer;
    NSUInteger width, height, inWidth, inHeight, outWidth, outHeight, lumaStep;
    BOOL deferredUpscale;
    MTLPixelFormat format;
    int index, histIndex, havePrev, resetHud, depthReady, waitStreak;
    double lastInput, ema, lastReal, lastActive, lastExtraWait, lastGen, estGpuEnd;
    unsigned long long frames, generated, fast, slow, cap, nodraw;
}
@end
@implementation MadeiraFGState
- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&adaptMu, NULL);
        for (int i = 0; i < kAdaptiveSlots; i++) slotPrev[i] = -1;
        adaptLastWritten = -1;
        adaptPrevWritten = -1;
        adaptPinnedPrev = -1;
        adaptPinnedCur = -1;
    }
    return self;
}
- (void)dealloc {
    pthread_mutex_destroy(&adaptMu);
}
@end

static void stopDisplayLink(MadeiraFGState *s) {
#if TARGET_OS_IOS
    if (!s) return;
    MadeiraFGState *state = s;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state->displayLink) {
            [state->displayLink invalidate];
            state->displayLink = nil;
        }
        atomic_store(&state->displayLinkArmed, false);
    });
#else
    (void)s;
#endif
}

// Call only after removing the state from g_fg under g_fg_mu. Submitted CBs
// retain their own resources; presenter caches are released on presentQueue.
static void releaseScalerResources(MadeiraFGState *s) {
    if (!s) return;
    s->genScaler = nil;
    s->genResolved = nil;
    dispatch_async(s->presentQueue, ^{
        s->displayScaler = nil;
        s->realScaler = nil;
        s->adaptSynthOut = nil;
    });
}

static pthread_mutex_t g_fg_mu = PTHREAD_MUTEX_INITIALIZER;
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
        s && s->fgMode == 2 && !s->deferredUpscale && s->layer == layer &&
        s->width == w && s->height == h && s->format == fmt) {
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
    if (!s || !*s || *s == '0') return 0;
    if (strcmp(s, "2") == 0 || strcasecmp(s, "adaptive") == 0) return 2;
    return 1;
}
int madeira_fg_is_supported(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return 0;
    if (@available(iOS 26.0, macOS 26.0, *))
        if ([MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) return 1;
    return 1;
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
    clearOffscreenPool(YES);
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseScalerResources(old);
    if (old)
        fprintf(stderr, "[framegen] released GPU textures (memory pressure / idle)\n");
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
    atomic_store(&g_offscreen_acquired, 0);
    pthread_mutex_unlock(&g_fg_mu);
    clearOffscreenPool(YES);
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseScalerResources(old);
}
void madeira_fg_set_live_enabled(int enabled) {
    int modeVal = enabled < 0 ? -1 : (enabled >= 2 ? 2 : (enabled ? 1 : 0));
    atomic_store(&g_live, modeVal);
    MadeiraFGState *old = nil;
    pthread_mutex_lock(&g_fg_mu);
    // Submitted command buffers retain their textures until their GPU work ends.
    old = g_fg;
    g_fg = nil;
    atomic_fetch_add(&g_epoch, 1);
    atomic_store(&g_pending_reset_history, 0);
    NSArray<CAMetalLayer *> *layers = g_layers.allObjects;
    pthread_mutex_unlock(&g_fg_mu);
    clearOffscreenPool(modeVal != 2);
    clearFallbackScaler();
    stopDisplayLink(old);
    releaseScalerResources(old);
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

static inline MTLPixelFormat fgNonSrgbFormat(MTLPixelFormat fmt) {
    switch (fmt) {
    case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
    case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
    default: return fmt;
    }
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

static MadeiraFGState *setup(id<MTLCommandBuffer> cb, CAMetalLayer *layer, id<MTLTexture> src, int fgMode, unsigned epoch) {
    MadeiraFGState *s = [MadeiraFGState new];
    s->device = cb.device; s->queue = cb.commandQueue; s->layer = layer;
    s->width = src.width; s->height = src.height; s->format = fgNonSrgbFormat(src.pixelFormat);
    s->outWidth = src.width; s->outHeight = src.height;
    s->fgMode = fgMode;
    s->requestedMode = fgMode;
    s->epoch = epoch;
    s->resetHud = 1;
    s->lastActive = s->lastGen = CACurrentMediaTime();

    if (fgMode == 1) {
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
        if (!mfxOk) s->fgMode = 2; // graceful fallback to Adaptive Metal 3.0 shaders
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
    if (!s->luma || !s->down || !s->scene || !s->coarse || !s->refine8 || !s->refine4 || !s->filter || !s->hudDilate || !s->upsample) return nil;
    s->presentPipelines = [NSMutableDictionary dictionary];
    s->adaptivePipelines = [NSMutableDictionary dictionary];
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
    atomic_init(&s->dispGpuUsEma, 0);
    atomic_init(&s->paceSkipped, 0);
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

    if (s->fgMode == 2) {
        s->displayQueue = [s->device newCommandQueue];
        s->flowQueue = [s->device newCommandQueue];
        s->adaptIngestEvent = [s->device newSharedEvent];
        if (!s->displayQueue || !s->flowQueue || !s->adaptIngestEvent) return nil;
        s->flowQueue.label = @"Madeira optical flow";
        s->adaptIngestEvent.label = @"Madeira ingest ready";
        for (int i = 0; i < kAdaptiveSlots; i++) {
            s->adaptColor[i] = texture(s->device, s->format, s->width, s->height,
                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView);
            s->adaptClean4[i] = texture(s->device, MTLPixelFormatRG16Float, s->raw4.width, s->raw4.height, rw);
            s->adaptBwd8[i] = texture(s->device, MTLPixelFormatRG16Float, s->fwd8.width, s->fwd8.height, rw);
            s->adaptHud[i] = texture(s->device, MTLPixelFormatR8Unorm, s->raw4.width, s->raw4.height, rw);
            s->adaptSceneBuf[i] = [s->device newBufferWithLength:sizeof(FGSceneStats) options:MTLResourceStorageModeShared];
            if (!s->adaptColor[i] || !s->adaptClean4[i] || !s->adaptBwd8[i] || !s->adaptHud[i] || !s->adaptSceneBuf[i]) return nil;
        }
        if (!adaptivePipeline(s, s->format)) return nil;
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

#if TARGET_OS_IOS
static void renderAdaptiveTick(MadeiraFGState *state, double sampleNow) {
    if (!state || state->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0) return;
    id<MTLTexture> prevCol = nil, curCol = nil, fwdFlow = nil, bwdFlow = nil, hudMask = nil;
    id<MTLBuffer> sceneBuf = nil;
    int s0 = -1, s1 = -1;
    uint64_t curSeq = 0;
    double tVal = 1.0;
    float mvScale = 1.0f, bwdScale = 2.0f, hudStrength = 1.0f;
    int lumaStep = (int)state->lumaStep;

    pthread_mutex_lock(&state->adaptMu);
    MadeiraFGAdaptiveSample sample = madeira_fg_adaptive_sample(
        state->slotTs, state->slotPrev, state->slotReady, kAdaptiveSlots,
        sampleNow, state->adaptEmaDt, state->adaptLag, state->adaptDispTime);
    if (sample.cur_slot < 0) {
        pthread_mutex_unlock(&state->adaptMu);
        return;
    }
    double now = CACurrentMediaTime();
    // slotReady[sample.cur_slot] is true, so GPU completion guarantees coherent stats.
    BOOL isCutEarly = (((FGSceneStats *)state->adaptSceneBuf[sample.cur_slot].contents)->sceneCut > 0.5f);
    BOOL willPresentRealCur = (sample.prev_slot == sample.cur_slot || isCutEarly || sample.t >= 0.94);
    uint64_t sampleSeq = state->slotSeq[sample.cur_slot];
    unsigned synthCount = state->adaptSynthSeq == sampleSeq ? state->adaptSynthCountForSeq : 0;
    if (!willPresentRealCur && madeira_fg_adaptive_skip_synth(
        adaptivePaceActive(state), state->adaptEmaDt,
        (double)atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed) / 1000.0,
        synthCount, sample.t)) {
        pthread_mutex_unlock(&state->adaptMu);
        atomic_fetch_add_explicit(&state->paceSkipped, 1, memory_order_relaxed);
        return;
    }
    // Avoid re-running 120Hz upscaling on an unchanged real frame (clamped stalls or
    // hi_bypass ticks between game presents). Refresh every 0.5s when fully idle.
    if (willPresentRealCur &&
        state->adaptLastPresentedRealSeq == state->slotSeq[sample.cur_slot] &&
        state->adaptLastPresentedTs > 0 && (now - state->adaptLastPresentedTs) < 0.5) {
        pthread_mutex_unlock(&state->adaptMu);
        atomic_fetch_add_explicit(&state->dispSkipped, 1, memory_order_relaxed);
        return;
    }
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

    CAMetalLayer *capturedLayer = state->layer;
    if (!capturedLayer) { releaseReaders(); return; }
    double w0 = CACurrentMediaTime();
    id<CAMetalDrawable> dispDrawable = realNextDrawable(capturedLayer);
    double rWait = CACurrentMediaTime() - w0;
    atomic_store_explicit(&state->lastRealWaitUs, (uint64_t)(fmax(0.0, rWait) * 1e6), memory_order_relaxed);
    BOOL matchingSize = (dispDrawable.texture.width == state->width && dispDrawable.texture.height == state->height) ||
        (state->deferredUpscale && dispDrawable.texture.width == state->outWidth && dispDrawable.texture.height == state->outHeight);
    if (!dispDrawable || state->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0 || !matchingSize) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        return;
    }
    id<MTLCommandBuffer> dispCb = [state->displayQueue commandBuffer];
    if (!dispCb) {
        releaseReaders();
        atomic_fetch_add(&state->realDropped, 1);
        return;
    }
    BOOL needUpscale = (dispDrawable.texture.width != state->width || dispDrawable.texture.height != state->height);
    // slotReady[s1] only becomes true after GPU completion: shared stats are coherent.
    BOOL isCut = (((FGSceneStats *)sceneBuf.contents)->sceneCut > 0.5f);
    BOOL direct = (s0 == s1 || isCut || tVal >= 0.94 || tVal <= 0.06);
    id<MTLTexture> directSrc = (s0 != s1 && !isCut && tVal <= 0.06) ? prevCol : curCol;
    BOOL encoded = NO;
    if (needUpscale && direct && madeira_fsr_encode_to_output) {
        encoded = madeira_fsr_encode_to_output(state->device, dispCb, directSrc, dispDrawable.texture,
            state->width, state->height, dispDrawable.texture.width, dispDrawable.texture.height,
            0, nil, &state->displayScaler);
    } else if (!needUpscale && direct && directSrc.pixelFormat == dispDrawable.texture.pixelFormat) {
        id<MTLBlitCommandEncoder> blit = [dispCb blitCommandEncoder];
        [blit copyFromTexture:directSrc toTexture:dispDrawable.texture];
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
        if (!pipe) { releaseReaders(); atomic_fetch_add(&state->realDropped, 1); return; }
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
    if (!encoded) { releaseReaders(); atomic_fetch_add(&state->realDropped, 1); return; }
    atomic_fetch_add_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
    [dispCb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        double us = (finished.GPUEndTime - finished.GPUStartTime) * 1e6;
        if (finished.status == MTLCommandBufferStatusCompleted && us > 0 && us < 100000) {
            uint64_t old = atomic_load_explicit(&state->dispGpuUsEma, memory_order_relaxed);
            atomic_store_explicit(&state->dispGpuUsEma, old ? (uint64_t)(old * .85 + us * .15) : (uint64_t)us,
                                  memory_order_relaxed);
        }
        atomic_fetch_sub_explicit(&state->dispGpuInFlight, 1, memory_order_acq_rel);
        releaseReaders();
    }];
    [dispCb presentDrawable:dispDrawable];
    [dispCb commit];
    pthread_mutex_lock(&state->adaptMu);
    state->adaptLastPresentedSeq = curSeq;
    state->adaptLastPresentedTs = now;
    if (state->adaptSynthSeq != curSeq) {
        state->adaptSynthSeq = curSeq;
        state->adaptSynthCountForSeq = 0;
    }
    if (!direct) state->adaptSynthCountForSeq++;
    if (direct && directSrc == curCol) state->adaptLastPresentedRealSeq = curSeq;
    pthread_mutex_unlock(&state->adaptMu);
    atomic_fetch_add(&state->realPresented, 1);
}

@interface MadeiraFGDisplayLinkTarget : NSObject {
@public
    __weak MadeiraFGState *state;
}
- (void)tick:(CADisplayLink *)link;
@end
@implementation MadeiraFGDisplayLinkTarget
- (void)tick:(CADisplayLink *)link {
    MadeiraFGState *s = state;
    if (!s || s->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0) {
        [link invalidate];
        return;
    }
    double tickNow = CACurrentMediaTime();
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
    // Keep at most 1 display CB in flight on the GPU so 120Hz DisplayLink never
    // builds a 3-drawable backlog that starves the game's render queue.
    if (atomic_load_explicit(&s->dispGpuInFlight, memory_order_acquire) >= 1) {
        atomic_fetch_add_explicit(&s->dispSkipped, 1, memory_order_relaxed);
        return;
    }
    if (atomic_exchange(&s->tickInFlight, true)) return;
    double sampleNow = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime();
    dispatch_async(s->presentQueue, ^{ @autoreleasepool {
        renderAdaptiveTick(s, sampleNow);
        atomic_store(&s->tickInFlight, false);
    }});
}
@end

static void ensureDisplayLink(MadeiraFGState *s, int panel) {
    if (atomic_exchange(&s->displayLinkArmed, true)) return;
    MadeiraFGState *state = s;
    int maxHz = panel >= 30 && panel <= 240 ? panel : 120;
    s->adaptPanelHz = maxHz;
    atomic_store(&s->adaptDisplayHz, maxHz);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state->epoch != atomic_load(&g_epoch) || madeira_fg_hook_enabled() <= 0) {
            atomic_store(&state->displayLinkArmed, false);
            return;
        }
        MadeiraFGDisplayLinkTarget *target = [MadeiraFGDisplayLinkTarget new];
        target->state = state;
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:target selector:@selector(tick:)];
        if (@available(iOS 15.0, *)) {
            link.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, (float)maxHz, (float)maxHz);
        }
        [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        state->displayLink = link;
    });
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
    if (atomic_exchange_explicit(&s->adaptResetRequested, false, memory_order_acq_rel)) {
        s->havePrev = 0;
        s->resetHud = 1;
    }
    double now = CACurrentMediaTime();
    double gap = s->lastInput > 0 ? now - s->lastInput : 0;
    s->lastInput = now;
    if (gap > 0.15) {
        s->havePrev = 0;
        s->resetHud = 1;
    }
    if (gap > 0.002 && gap < 0.080) {
        s->ema = s->ema > 0 ? (s->ema * 0.85 + gap * 0.15) : gap;
    }
    s->adaptHighFpsBypass = madeira_fg_adaptive_high_fps_bypass(
        s->ema, panel, s->adaptHighFpsBypass, &s->adaptHighFpsStreak);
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
    for (int j = 0; j < kAdaptiveSlots; j++) {
        if (s->slotPrev[j] == wSlot) s->slotPrev[j] = -1;
    }
    s->slotWriting[wSlot] = 1;
    s->slotReady[wSlot] = 0;
    s->slotPrev[wSlot] = -1;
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
    id<MTLCommandBuffer> flowCb = nil;
    if (s->adaptHighFpsBypass) {
        ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
        s->resetHud = 1;
        s->havePrev = 0;
        s->fast++;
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
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            if (finished.status == MTLCommandBufferStatusError && ingestEvent.signaledValue < ingestVal)
                ingestEvent.signaledValue = ingestVal;
        }];
        [flowCb encodeWaitForEvent:ingestEvent value:ingestVal];
        id<MTLComputeCommandEncoder> e = [flowCb computeCommandEncoder];
        if (!e) {
            releaseAdaptiveReservation(s, wSlot, s->epoch, mySeq);
            s->havePrev = 0;
            s->resetHud = 1;
            return 0;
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
            s->resetHud = 0;
        } else {
            ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
        }
        [e endEncoding];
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
        // The GPU event orders ingest before flow; the producer's CPU completion
        // notification may lag behind this queue's notification.
        BOOL ok = (finished.status == MTLCommandBufferStatusCompleted &&
            cb.status != MTLCommandBufferStatusError && epoch == atomic_load(&g_epoch));
        if (!ok) atomic_store_explicit(&state->adaptResetRequested, true, memory_order_release);
        double readyTs = 0.0;
        if (ok) {
            readyTs = finished.GPUEndTime > 0 ? finished.GPUEndTime : CACurrentMediaTime();
            double gDur = finished.GPUEndTime - finished.GPUStartTime;
            if (gDur > 0.0 && gDur < 0.100) {
                uint64_t prevUs = atomic_load_explicit(&state->gpuTimeUsEma, memory_order_relaxed);
                double prevSec = prevUs ? (double)prevUs / 1e6 : gDur;
                atomic_store_explicit(&state->gpuTimeUsEma, (uint64_t)((prevSec * 0.80 + gDur * 0.20) * 1e6), memory_order_relaxed);
            }
            BOOL isCut = havePair && (((FGSceneStats *)stats.contents)->sceneCut > 0.5f);
            if (isCut) atomic_fetch_add(&g_fg_scene_cuts, 1);
        }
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
                if (!validPair) ((FGSceneStats *)stats.contents)->sceneCut = 1.0f;
                state->slotReady[wSlot] = 1;
            }
        }
        pthread_mutex_unlock(&state->adaptMu);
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
        fprintf(stderr, "[framegen] %llu real / %llu frames (shown=%llu clamp=%llu drop=%llu offscreen=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms lag=%.1f ms wait=%.1f ms gpu=%.1f ms step=%lu panel=%dHz adaptive=1 in=%lux%lu out=%lux%lu deferred_up=%d zerocopy=%llu hi_bypass=%llu dskip=%llu dgpu=%.1f ms pskip=%llu hz=%d thermal=%s pace=%d\n",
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
                fgThermalName(th), paceOn);
    }
    return 1; // Sole presenter: 120 Hz CADisplayLink owns CAMetalLayer presentation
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
    if (!g_fg || g_fg->requestedMode != fgMode || g_fg->layer != layer || g_fg->queue != cb.commandQueue ||
        g_fg->width != src.width || g_fg->height != src.height || g_fg->format != normFmt ||
        g_fg->deferredUpscale != (def != NULL) || g_fg->outWidth != outW || g_fg->outHeight != outH) {
        if (outOld) *outOld = g_fg;
        clearOffscreenPool(NO); // setup re-arms only an actual Adaptive state.
        unsigned newEpoch = atomic_fetch_add(&g_epoch, 1) + 1;
        g_fg = setup(cb, layer, src, fgMode, newEpoch);
        if (g_fg) {
            g_fg->outWidth = outW;
            g_fg->outHeight = outH;
            g_fg->deferredUpscale = def != NULL;
        }
        if (!g_fg && fgMode == 2) clearOffscreenPool(NO);
    }
    MadeiraFGState *s = g_fg;
    if (!s) return 0;
    s->lastActive = now; s->frames++;
    if (s->fgMode == 2) {
        return presentAdaptiveLocked(s, cb, src, offscreen, def, panel);
    }
    if (offscreen) return 0;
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
            if (dt.t_gen <= now + 0.001) [cb presentDrawable:drawable];
            else [cb presentDrawable:drawable atTime:dt.t_gen];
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
                    double nowR = CACurrentMediaTime();
                    if (tReal <= nowR + 0.001) [realCb presentDrawable:realDrawable];
                    else [realCb presentDrawable:realDrawable atTime:tReal];
                    [realCb commit];
                    atomic_fetch_add(&state->realPresented, 1);
                }});
            }];
            if (s->generated == 1 || s->frames % 600 == 0) {
                double realWaitMs = (double)atomic_load_explicit(&s->lastRealWaitUs, memory_order_relaxed) / 1000.0;
                double gpuEmaMs = (double)atomic_load_explicit(&s->gpuTimeUsEma, memory_order_relaxed) / 1000.0;
                fprintf(stderr, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu real=%llu drop=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms gpu=%.1f ms in=%lux%lu out=%lux%lu deferred_up=%d step=%lu panel=%dHz mode=%d decoupled=1\n",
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
        s->lastReal = (extraWait > 0.002) ? now : pacing.t_real; s->lastGen = now; s->generated++;
        if (s->generated == 1 || s->frames % 600 == 0)
            fprintf(stderr, "[framegen] %llu generated / %llu frames (bypass fast=%llu slow=%llu cap=%llu scenecut=%llu nodraw=%llu), dt=%.1f ms target=%.1f ms wait=%.1f ms panel=%dHz mode=%d\n",
                    s->generated, s->frames, s->fast, s->slow, s->cap, atomic_load(&g_fg_scene_cuts), s->nodraw,
                    s->ema*1000, pacing.target_dt*1000, extraWait*1000, panel, mode);
        return 1;
    }
    return 0;
}
static int finishDeferredFallback(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable,
                                   MadeiraFGOffscreenDrawable *offscreen,
                                   const MadeiraFSRDeferredUpscale *def) {
    if (def && madeira_fsr_encode_to_output) {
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
            if (encoded && offscreen) [cb presentDrawable:real];
        }
        return offscreen ? 1 : 0;
    }
    if (offscreen) {
        id<CAMetalDrawable> real = materializeOffscreenToReal(cb, offscreen);
        if (real) [cb presentDrawable:real];
        return 1;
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
    if (offscreen) {
        attachOffscreenRelease(cb, offscreen);
        pthread_mutex_lock(&g_fg_mu);
    } else if (pthread_mutex_trylock(&g_fg_mu)) {
        return finishDeferredFallback(cb, drawable, offscreen, hasDeferred ? &def : NULL);
    }
    int result = 0;
    MadeiraFGState *released = nil;
    MadeiraFGState *replaced = nil;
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
        result = presentLocked(cb, drawable, offscreen, hasDeferred ? &def : NULL,
            mode, panel >= 30 && panel <= 240 ? panel : atomic_load(&g_panel), &replaced);
        if (!result && g_fg && CACurrentMediaTime() - g_fg->lastGen > 10.0) {
            released = g_fg;
            g_fg = nil;
            atomic_fetch_add(&g_epoch, 1);
            atomic_store(&g_pending_reset_history, 0);
        }
    }
    pthread_mutex_unlock(&g_fg_mu);
    if (released) clearOffscreenPool(YES);
    stopDisplayLink(replaced);
    stopDisplayLink(released);
    releaseScalerResources(replaced);
    releaseScalerResources(released);
    if (released)
        fprintf(stderr, "[framegen] released GPU textures (memory pressure / idle)\n");
    // Safety invariant: a virtual MadeiraFGOffscreenDrawable must NEVER escape
    // to caller's [cb presentDrawable:drawable]. Materialize and present if
    // Adaptive couldn't consume it (e.g. concurrent live toggle / mode change).
    if (!result)
        result = finishDeferredFallback(cb, drawable, offscreen, hasDeferred ? &def : NULL);
    return result;
}
