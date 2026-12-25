// Real Metal regression harness. Shader source comes from the production .m.
#import "../../app/Madeira/Winios/MadeiraFrameGen.h"
#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct { int radius; float coarseScale, mvScale, hudStrength, sceneMad, sceneFrac; unsigned resetHud; int lumaStep; } Params;
typedef struct { float sceneCut, mad, changedFrac, pad; } Stats;
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> lib;
static NSMutableDictionary *pipelines;
enum { W = 512, H = 320 };
static id<MTLTexture> texFmt(MTLPixelFormat fmt, int w, int h, MTLStorageMode mode) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    d.storageMode = mode;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | (mode == MTLStorageModeShared ? MTLTextureUsageRenderTarget : 0);
    id<MTLTexture> t = [dev newTextureWithDescriptor:d]; assert(t); return t;
}
static id<MTLTexture> tex(MTLPixelFormat fmt, int w, int h) {
    return texFmt(fmt, w, h, MTLStorageModeShared);
}
static void execute(id<MTLComputeCommandEncoder> e, NSString *name, NSArray *textures, Params *p, id<MTLBuffer> stats) {
    id<MTLComputePipelineState> pipeline = pipelines[name];
    if (!pipeline) {
        NSError *err = nil;
        pipeline = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
        if (!pipeline) { NSLog(@"%@", err); abort(); }
        pipelines[name] = pipeline;
    }
    [e setComputePipelineState:pipeline];
    for (NSUInteger i=0;i<textures.count;i++) [e setTexture:textures[i] atIndex:i];
    BOOL scene = [name isEqual:@"fg_scene_reduce"];
    BOOL up = [name isEqual:@"fg_motion_upsample"];
    if (scene || up) { [e setBuffer:stats offset:0 atIndex:0]; [e setBytes:p length:sizeof(*p) atIndex:1]; }
    else [e setBytes:p length:sizeof(*p) atIndex:0];
    id<MTLTexture> out = textures.lastObject;
    if (scene) [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
    else {
        if ([name isEqual:@"fg_hud_and_filter"]) out = textures[6];
        [e dispatchThreads:MTLSizeMake(out.width,out.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    }
}
static float pattern(float x, float y) {
    // Deterministic textured field with features spanning all three pyramid levels.
    // Unlike a repeating checkerboard, it has a unique correspondence per patch.
    float v=0;
    for(int octave=0;octave<4;octave++) {
        float scale=8*(1<<octave), gx=x/scale, gy=y/scale;
        int ix=(int)floorf(gx), iy=(int)floorf(gy);
        float fx=gx-ix, fy=gy-iy; fx=fx*fx*(3-2*fx); fy=fy*fy*(3-2*fy);
        float a[4];
        for(int j=0;j<2;j++) for(int i=0;i<2;i++) {
            uint32_t h=(uint32_t)(ix+i)*374761393u+(uint32_t)(iy+j)*668265263u+octave*982451653u;
            h=(h^(h>>13))*1274126177u; h^=h>>16;
            a[j*2+i]=(h&65535)/65535.f;
        }
        float n=(a[0]*(1-fx)+a[1]*fx)*(1-fy)+(a[2]*(1-fx)+a[3]*fx)*fy;
        v+=n*.22;
    }
    return .06+v;
}
static BOOL isHudRect(int w, int h, int x, int y) {
    int cx = w / 2, cy = h / 2;
    return (x >= cx - 36 && x < cx + 36 && y >= cy - 4 && y < cy + 4) ||
           (x >= cx - 4 && x < cx + 4 && y >= cy - 36 && y < cy + 36);
}
static id<MTLTexture> imageSize(int w, int h, float dx, float dy, BOOL hud, BOOL cut, BOOL bgra8) {
    id<MTLTexture> t = tex(bgra8 ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA32Float, w, h);
    if (bgra8) {
        uint8_t *pixels = calloc((size_t)w * h * 4, 1);
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
            float v = cut ? .95f : pattern(x + dx, y + dy);
            if (hud && isHudRect(w, h, x, y)) v = .99f;
            uint8_t c = (uint8_t)fminf(255.f, fmaxf(0.f, v * 255.f + 0.5f));
            size_t i = ((size_t)y * w + x) * 4;
            pixels[i] = pixels[i+1] = pixels[i+2] = c; pixels[i+3] = 255;
        }
        [t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:pixels bytesPerRow:(NSUInteger)w*4];
        free(pixels);
    } else {
        float *pixels = calloc((size_t)w * h * 4, sizeof(float));
        for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
            float v = cut ? .95f : pattern(x+dx,y+dy);
            if (hud && isHudRect(w,h,x,y)) v=.99f;
            size_t i=((size_t)y*w+x)*4; pixels[i]=pixels[i+1]=pixels[i+2]=v; pixels[i+3]=1;
        }
        [t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0 withBytes:pixels bytesPerRow:(NSUInteger)w*16];
        free(pixels);
    }
    return t;
}
static void finishGPU(id<MTLCommandBuffer> cb) {
    [cb commit]; [cb waitUntilCompleted];
    if(cb.status!=MTLCommandBufferStatusCompleted) { NSLog(@"GPU failed: %@",cb.error); abort(); }
}
static void fallback(Stats stats) {
    assert(stats.sceneCut==1);
    for (NSNumber *format in @[@(MTLPixelFormatBGRA8Unorm),@(MTLPixelFormatBGRA8Unorm_sRGB)]) {
        id<MTLTexture> real=tex(format.unsignedIntegerValue,16,16);
        id<MTLTexture> fake=tex(format.unsignedIntegerValue,16,16);
        id<MTLTexture> out=tex(format.unsignedIntegerValue,16,16);
        uint8_t expected[16*16*4], wrong[16*16*4], result[16*16*4];
        for(int i=0;i<16*16*4;i++) { expected[i]=(i%4==3)?255:(32+(i%3)*64); wrong[i]=(i%4==3)?255:0; }
        [real replaceRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0 withBytes:expected bytesPerRow:64];
        [fake replaceRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0 withBytes:wrong bytesPerRow:64];
        id<MTLBuffer> buffer=[dev newBufferWithBytes:&stats length:sizeof(stats) options:MTLResourceStorageModeShared];
        MTLRenderPipelineDescriptor *pd=[MTLRenderPipelineDescriptor new];
        pd.vertexFunction=[lib newFunctionWithName:@"fg_present_vert"];
        pd.fragmentFunction=[lib newFunctionWithName:@"fg_present_frag"];
        pd.colorAttachments[0].pixelFormat=format.unsignedIntegerValue;
        NSError *err=nil;
        id<MTLRenderPipelineState> ps=[dev newRenderPipelineStateWithDescriptor:pd error:&err];
        assert(ps);
        MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture=out;
        rp.colorAttachments[0].loadAction=MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLCommandBuffer> cb=[queue commandBuffer];
        id<MTLRenderCommandEncoder> re=[cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:ps]; [re setFragmentTexture:fake atIndex:0]; [re setFragmentTexture:real atIndex:1];
        [re setFragmentBuffer:buffer offset:0 atIndex:0]; [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [re endEncoding];
        finishGPU(cb);
        [out getBytes:result bytesPerRow:64 fromRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0];
        assert(memcmp(result,expected,sizeof(result))==0);
        printf("scene fallback format=%lu exact-byte-match=YES\n",(unsigned long)format.unsignedIntegerValue);
    }
}
static void motionRes(int w, int h, float dx, float dy, BOOL hudTest, BOOL cut, BOOL bgra8) {
    int lumaStep = (w > 1200 || h > 1200) ? 8 : 4;
    id<MTLTexture> levels[2][3], history[2], masks[2];
    for(int i=0;i<2;i++) {
        for(int l=0;l<3;l++) {
            int s = lumaStep << l;
            levels[i][l]=tex(MTLPixelFormatR16Float,(w+s-1)/s,(h+s-1)/s);
        }
        masks[i]=tex(MTLPixelFormatR8Unorm,(w+lumaStep-1)/lumaStep,(h+lumaStep-1)/lumaStep);
    }
    id<MTLTexture> hudDilated=tex(MTLPixelFormatR8Unorm,masks[0].width,masks[0].height);
    id<MTLTexture> coarse=tex(MTLPixelFormatRG16Float,levels[0][2].width,levels[0][2].height);
    id<MTLTexture> fwd=tex(MTLPixelFormatRG16Float,levels[0][1].width,levels[0][1].height), bwd=tex(MTLPixelFormatRG16Float,levels[0][1].width,levels[0][1].height);
    id<MTLTexture> raw=tex(MTLPixelFormatRG16Float,levels[0][0].width,levels[0][0].height), clean=tex(MTLPixelFormatRG16Float,levels[0][0].width,levels[0][0].height);
    id<MTLTexture> full=tex(MTLPixelFormatRG16Float,w,h);
    id<MTLBuffer> buffer=[dev newBufferWithLength:sizeof(Stats) options:MTLResourceStorageModeShared];
    Params cfg={5,2,(float)lumaStep,1,.14,.60,1,lumaStep};
    int count=hudTest?7:2;
    double lastGpuMs=0;
    for(int frame=0;frame<count;frame++) {
        int ni=frame%2, pi=1-ni;
        history[ni]=imageSize(w,h,dx*frame,dy*frame,hudTest,cut&&frame==1,bgra8);
        id<MTLCommandBuffer> cb=[queue commandBuffer];
        id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
        execute(e,@"fg_luma_down",@[history[ni],levels[ni][0]],&cfg,buffer);
        for(int l=1;l<3;l++) execute(e,@"fg_downsample_2x",@[levels[ni][l-1],levels[ni][l]],&cfg,buffer);
        if(frame>0) {
            execute(e,@"fg_scene_reduce",@[levels[ni][2],levels[pi][2]],&cfg,buffer);
            execute(e,@"fg_flow_coarse",@[levels[ni][2],levels[pi][2],coarse],&cfg,buffer);
            cfg.coarseScale=2; execute(e,@"fg_flow_refine_8",@[levels[ni][1],levels[pi][1],coarse,fwd],&cfg,buffer);
            cfg.coarseScale=-2; execute(e,@"fg_flow_refine_8",@[levels[pi][1],levels[ni][1],coarse,bwd],&cfg,buffer);
            execute(e,@"fg_flow_refine_4_subpx",@[levels[ni][0],levels[pi][0],fwd,raw],&cfg,buffer);
            cfg.resetHud=frame==1;
            execute(e,@"fg_hud_and_filter",@[raw,bwd,levels[ni][0],levels[pi][0],masks[pi],masks[ni],clean],&cfg,buffer);
            execute(e,@"fg_hud_dilate",@[masks[ni],hudDilated],&cfg,buffer);
            execute(e,@"fg_motion_upsample",@[clean,hudDilated,history[ni],history[pi],full],&cfg,buffer);
        }
        [e endEncoding]; finishGPU(cb);
        if (cb.GPUEndTime > cb.GPUStartTime) lastGpuMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    _Float16 *values=calloc((size_t)w*h*2,sizeof(_Float16));
    [full getBytes:values bytesPerRow:(NSUInteger)w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
    Stats stats=*(Stats *)buffer.contents;
    if (cut) for (size_t i=0;i<(size_t)w*h*2;i++) assert(values[i]==0);
    int rw=(int)raw.width, rh=(int)raw.height;
    _Float16 *debugRaw=calloc((size_t)rw*rh*2,sizeof(_Float16));
    [raw getBytes:debugRaw bytesPerRow:(NSUInteger)rw*4 fromRegion:MTLRegionMake2D(0,0,rw,rh) mipmapLevel:0];
    double rawError=0; int rn=0;
    for(int y=20;y<rh-20;y++) for(int x=24;x<rw-24;x++) {
        rawError+=hypot((float)debugRaw[(y*rw+x)*2]*lumaStep-dx,(float)debugRaw[(y*rw+x)*2+1]*lumaStep-dy);rn++;
    }
    free(debugRaw);
    printf("[%dx%d step=%d gpu=%.3fms] raw interior error=%.6f\n",w,h,lumaStep,lastGpuMs,rawError/rn);
    double error=0,hudMag=0,bgMag=0,sx=0,sy=0; int n=0,nh=0,nb=0, bad=0;
    for(int y=80;y<h-80;y++) for(int x=96;x<w-96;x++) {
        float vx=values[((size_t)y*w+x)*2], vy=values[((size_t)y*w+x)*2+1];
        if(cut) { assert(vx==0 && vy==0); continue; }
        if(hudTest && isHudRect(w,h,x,y)) { hudMag+=hypot(vx,vy); nh++; }
        else if(!hudTest || abs(x-w/2)>64 || abs(y-h/2)>64) {
            error+=hypot(vx-dx,vy-dy); bgMag+=hypot(vx,vy); n++; nb++;
            sx+=vx;sy+=vy;bad+=hypot(vx-dx,vy-dy)>4;
        }
    }
    free(values);
    if(cut) { printf("scene cut=%.0f mad=%.6f frac=%.6f full-motion=zero\n",stats.sceneCut,stats.mad,stats.changedFrac); fallback(stats); }
    else if(hudTest) {
        printf("HUD mean=%.6f px background=%.6f fraction=%.6f scene=%.0f\n",hudMag/nh,bgMag/nb,(bgMag/nb)/hypot(dx,dy),stats.sceneCut);
        assert(hudMag/nh<.75); assert(bgMag/nb>hypot(dx,dy)*.60);
    } else {
        printf("translation=(%.2f,%.2f) mean-error=%.6f px scene=%.0f mean=(%.3f,%.3f) bad=%d/%d\n",dx,dy,error/n,stats.sceneCut,sx/n,sy/n,bad,n);
        assert(stats.sceneCut==0); assert(error/n<((lumaStep>=8||dx>50)?2.5:1.5));
    }
    fflush(stdout);
    assert(lastGpuMs > 0 && lastGpuMs < 1000);
}
static void motion(float dx,float dy, BOOL hudTest, BOOL cut) {
    motionRes(W,H,dx,dy,hudTest,cut,NO);
}
static void pacing(void) {
    // 60 Hz keeps 54/48 fps; 120 Hz and above enter at 100 and exit below 94.
    assert(madeira_fg_adaptive_bypass_enter_fps(60) == 54.0 && madeira_fg_adaptive_bypass_exit_fps(60) == 48.0);
    assert(madeira_fg_adaptive_bypass_enter_fps(120) == 100.0 && madeira_fg_adaptive_bypass_exit_fps(120) == 94.0);
    assert(madeira_fg_adaptive_bypass_enter_fps(240) == 100.0 && madeira_fg_adaptive_bypass_exit_fps(240) == 94.0);
    for (int panel = 60; panel <= 240; panel += 60) {
        double enter = madeira_fg_adaptive_bypass_enter_fps(panel);
        double leave = madeira_fg_adaptive_bypass_exit_fps(panel);
        double fast = enter * 1.05, dead = (enter + leave) / 2, slow = leave * 0.98;
        int bypass = 0, streak = 0;
        for (int frame = 1; frame <= 30; frame++) {
            bypass = madeira_fg_adaptive_high_fps_bypass(1.0 / fast, panel, bypass, &streak);
            assert(bypass == (frame == 30));
        }
        for (int frame = 0; frame < 60; frame++)
            assert(madeira_fg_adaptive_high_fps_bypass(1.0 / dead, panel, bypass, &streak) == 1);
        assert(madeira_fg_adaptive_high_fps_bypass(1.0 / slow, panel, bypass, &streak) == 0);
        assert(streak == 0);
        for (int frame = 0; frame < 29; frame++)
            assert(madeira_fg_adaptive_high_fps_bypass(1.0 / fast, panel, 0, &streak) == 0);
        assert(madeira_fg_adaptive_high_fps_bypass(1.0 / dead, panel, 0, &streak) == 0 && streak == 0);
        assert(madeira_fg_adaptive_high_fps_bypass(0, panel, 1, &streak) == 0 && streak == 0);
    }
    {   // 120 Hz: 104 fps now bypasses (it did not with the old 108 fps entry); 95 keeps flow.
        int bypass = 0, streak = 0;
        for (int frame = 0; frame < 30; frame++)
            bypass = madeira_fg_adaptive_high_fps_bypass(1.0 / 104.0, 120, bypass, &streak);
        assert(bypass == 1);
        assert(madeira_fg_adaptive_high_fps_bypass(1.0 / 92.0, 120, bypass, &streak) == 0);
        streak = 0;
        for (int frame = 0; frame < 60; frame++)
            assert(madeira_fg_adaptive_high_fps_bypass(1.0 / 95.0, 120, 0, &streak) == 0);
    }
    int streak = 29;
    assert(madeira_fg_adaptive_high_fps_bypass(1.0 / 58.0, 0, 0, &streak) == 1);
    printf("high-FPS bypass: 100/94 fps cap, 30-frame entry, deadband hold/reset, immediate exit, invalid-panel fallback PASS\n");
    // Steady-state 30->60, 40->80, 60->120: exact half = cap / 2 with zero drift.
    for(int mode=1;mode<=4;mode++) if(mode!=2) {
        double dt=mode==1?1./60:mode==3?1./30:1./40;
        MadeiraFGPacing p=madeira_fg_pacing(dt,dt,10,10-dt/2,mode,120);
        assert(p.bypass==0 && fabs(p.t_real-p.t_gen-dt/2)<1e-9);
        assert(p.t_gen>=10 && p.t_real>p.t_gen);
        double ema=dt, now=100.0, last_real=now-dt/2;
        for(int f=0;f<60;f++) {
            MadeiraFGPacing s=madeira_fg_pacing_v2(dt,0.0,ema,now,last_real,mode,120);
            assert(s.bypass==0);
            assert(fabs(s.ema_dt-dt)<1e-9);
            assert(fabs((s.t_real-s.t_gen)-dt*0.5)<1e-9);
            assert(s.t_gen>=now-1e-12 && s.t_gen<=now+dt*0.5+1e-9);
            ema=s.ema_dt; last_real=s.t_real; now+=dt;
        }
    }
    assert(madeira_fg_pacing(1./60,1./60,10,9,1,60).bypass==3);
    assert(madeira_fg_pacing(1./110,1./110,10,9,0,120).bypass==1);
    assert(madeira_fg_pacing(.2,1./30,10,9,3,120).bypass==2);
    assert(madeira_fg_pacing(1./30,1./30,10,100,3,120).t_gen<10.04);
    assert(madeira_fg_pacing(1./30,1./30,10,9,3,0).bypass==0);

    // Anti-spiral negative-feedback pacing under 45 ms spike + 20 ms extra_wait (mode=1, 120 Hz).
    const double cap60=1.0/60.0;
    double now=200.0;
    MadeiraFGPacing spike=madeira_fg_pacing_v2(0.045,0.0,cap60,now,now-cap60*0.5,1,120);
    assert(spike.bypass==0);
    assert(fabs(spike.ema_dt-(cap60*0.88+0.045*0.12))<1e-9);
    assert((spike.t_real-spike.t_gen)<=cap60*0.52+1e-9);
    assert((spike.t_real-now)<=cap60*1.04+1e-9);

    // Worst-case latched 45 ms EMA followed by 5 frames of 20 ms backpressure (work_gap=24 ms).
    double ema=0.045, last_real=now+0.020;
    for(int f=0;f<5;f++) {
        MadeiraFGPacing p=madeira_fg_pacing_v2(0.044,0.020,ema,now,last_real,1,120);
        double half=p.t_real-p.t_gen;
        assert(p.bypass==0);
        assert(p.t_gen==now);
        assert(half>0 && half<=cap60*0.52+1e-9);
        assert(half<cap60*0.5);
        assert((p.t_real-now)<=cap60*0.52+1e-9);
        assert(p.ema_dt<ema && p.ema_dt>=0.024);
        // Post-nextDrawable call with gap=0 and extra_wait=20 ms preserves ema_dt and drains immediately.
        MadeiraFGPacing post=madeira_fg_pacing_v2(0.0,0.020,p.ema_dt,now+0.002,last_real,1,120);
        assert(post.t_gen==now+0.002);
        assert(fabs(post.ema_dt-p.ema_dt)<1e-9);
        assert((post.t_real-post.t_gen)<=cap60*0.52+1e-9);
        assert((post.t_real-(now+0.002))<=cap60*0.52+1e-9);
        ema=p.ema_dt; last_real=p.t_real; now+=0.044;
    }
    assert(ema<0.036 && ema>0.024);

    // mode=1 (60 FPS cap) at native 30-40 FPS under 8-16 ms nextDrawable wait must NOT pull ema_dt to 16.7 ms.
    double ema30=0.030, t30=250.0, lr30=t30;
    for(int f=0;f<20;f++) {
        double wait=0.008+(f%3)*0.004; // 8, 12, 16 ms
        double work=0.030;
        MadeiraFGPacing p=madeira_fg_pacing_v2(work+wait,wait,ema30,t30,lr30,1,120);
        assert(p.bypass==0);
        assert(p.ema_dt>=0.028 && p.ema_dt<=0.032);
        assert(p.target_dt>=0.028);
        ema30=p.ema_dt; lr30=t30; t30+=work+wait;
    }
    double ema40=cap60, t40=280.0, lr40=t40;
    for(int f=0;f<25;f++) {
        double wait=0.012;
        double work=0.025; // 40 FPS native
        MadeiraFGPacing p=madeira_fg_pacing_v2(work+wait,wait,ema40,t40,lr40,1,120);
        assert(p.bypass==0);
        ema40=p.ema_dt; lr40=t40; t40+=work+wait;
    }
    assert(ema40>=0.0235 && ema40<=0.026);

    // Low-FPS (<~22 FPS) auto-bypass: immediate at ema_dt > 0.045 or work_gap > 0.055, and after ramp from 30 FPS to 20 FPS.
    assert(madeira_fg_pacing_v2(0.050,0.0,0.0,290.0,289.99,1,120).bypass==2);
    double emaDrop=1.0/30.0, tDrop=295.0, lrDrop=tDrop;
    int hitBypass=0;
    for(int f=0;f<15;f++) {
        MadeiraFGPacing p=madeira_fg_pacing_v2(0.050,0.0,emaDrop,tDrop,lrDrop,1,120);
        if(p.bypass==2) { hitBypass=1; break; }
        emaDrop=p.ema_dt; lrDrop=p.t_real; tDrop+=0.050;
    }
    assert(hitBypass==1);

    // Fast downward recovery (alpha=0.30) when work_gap < ema.
    MadeiraFGPacing rec=madeira_fg_pacing_v2(cap60,0.0,0.030,300.0,299.99,1,120);
    assert(fabs(rec.ema_dt-(0.030*0.70+cap60*0.30))<1e-9);

    // Bounded half clamp across all modes (60, 40, 30, uncapped) even at ema=60 ms.
    assert((madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,1,120).t_real -
            madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,1,120).t_gen) <= (1.0/60.0)*0.52+1e-9);
    assert((madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,4,120).t_real -
            madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,4,120).t_gen) <= (1.0/40.0)*0.52+1e-9);
    assert((madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,3,120).t_real -
            madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,3,120).t_gen) <= (1.0/30.0)*0.52+1e-9);
    MadeiraFGPacing uncap=madeira_fg_pacing_v2(0.060,0.0,0.060,400.0,399.99,0,120);
    assert((uncap.t_real-uncap.t_gen)<=0.018+1e-9);

    // Stall boundaries: extra_wait stripped from work_gap, but work_gap > 0.055 or raw gap > 0.12 still stalls.
    assert(madeira_fg_pacing_v2(0.07,0.02,cap60,500.0,499.99,1,120).bypass==0);
    assert(madeira_fg_pacing_v2(0.13,0.08,cap60,500.0,499.99,1,120).bypass==2);
    assert(madeira_fg_pacing_v2(0.06,0.00,cap60,500.0,499.99,1,120).bypass==2);

    // Memory release safety: callable anytime regardless of session/live state.
    madeira_fg_release_memory();
    madeira_fg_reset_session();
    madeira_fg_release_memory();
    madeira_fg_set_live_enabled(1);
    madeira_fg_release_memory();
    madeira_fg_set_live_enabled(0);
    madeira_fg_release_memory();
    madeira_fg_reset_session();

    // Decoupled 1-drawable-per-CB monotonic 120 Hz timing (breaks 3-drawable 80 Hz cap).
    double dNow = 600.0, dLastReal = 0.0, dEstEnd = 0.0, dActEnd = 0.0;
    const double vsync120 = 1.0 / 120.0;
    for (int f = 0; f < 60; f++) {
        MadeiraFGPacing base = madeira_fg_pacing_v2(1.0 / 60.0, 0.0, 1.0 / 60.0, dNow, dLastReal, 0, 120);
        MadeiraFGDecoupledTimes dt = madeira_fg_decoupled_times(
            dNow, base.target_dt, base.t_gen, base.t_real,
            0.011, dActEnd, dEstEnd, dLastReal, 0, 120);
        assert(dt.t_gen >= dNow);
        if (dLastReal > 0.0) assert(dt.t_gen >= dLastReal + vsync120 * 0.88 - 1e-9);
        assert(dt.t_real >= dt.t_gen + vsync120 * 0.88 - 1e-9);
        assert(dt.t_real - dt.t_gen <= 0.018 + 1e-9);
        assert(dt.t_gen <= dNow + 0.036 + 1e-9);
        dActEnd = dNow + 0.011;
        dEstEnd = dt.est_gpu_end;
        dLastReal = dt.t_real;
        dNow += 1.0 / 60.0;
    }
    // Drift bound: even with stale far-future prev_real_sched, t_gen stays bounded.
    MadeiraFGDecoupledTimes clamped = madeira_fg_decoupled_times(
        700.0, 1.0 / 60.0, 700.0, 700.0 + vsync120,
        0.010, 700.0, 705.0, 705.0, 0, 120);
    assert(clamped.t_gen <= 700.0 + 0.036 + 1e-9);
    assert(clamped.t_real > clamped.t_gen);

    // Adaptive 120 Hz sampling math: 90 FPS -> 80 FPS smooth transition, strictly monotonic disp_time, no extrapolation.
    {
        double ts[8] = {0}, lag = 0.0, disp = 0.0;
        int prev[8] = {-1,-1,-1,-1,-1,-1,-1,-1}, ready[8] = {0};
        double gameT = 100.0;
        int lastSlot = -1, fracCount = 0, clampCount = 0;
        // Feed 15 frames at 90 FPS then 15 frames at 80 FPS while sampling at 120 Hz
        int produced = 0;
        double emaDt = 1.0 / 90.0;
        for (int tick = 0; tick < 45; tick++) {
            double vNow = 100.0 + tick * (1.0 / 120.0);
            while (gameT <= vNow && produced < 35) {
                double stepDt = (produced < 15) ? (1.0 / 90.0) : (1.0 / 80.0);
                int slot = produced % 8;
                for (int j = 0; j < 8; j++) if (prev[j] == slot) prev[j] = -1;
                ts[slot] = gameT;
                prev[slot] = lastSlot;
                ready[slot] = 1;
                lastSlot = slot;
                emaDt = emaDt * 0.85 + stepDt * 0.15;
                gameT += stepDt;
                produced++;
            }
            MadeiraFGAdaptiveSample sm = madeira_fg_adaptive_sample(ts, prev, ready, 8, vNow, emaDt, lag, disp);
            if (tick >= 4) {
                assert(sm.cur_slot >= 0 && sm.prev_slot >= 0);
                assert(sm.t >= 0.0 && sm.t <= 1.0);
                if (disp > 0.0) assert(sm.disp_time >= disp - 1e-9);
                if (sm.t > 0.05 && sm.t < 0.95) fracCount++;
                if (sm.clamped) clampCount++;
            }
            lag = sm.lag;
            disp = sm.disp_time;
        }
        assert(fracCount >= 25); // Must genuinely interpolate fractional t across 90->80 FPS
        assert(clampCount == 0); // link.timestamp anchor + 1.25x lag -> zero hitch clamping
        // Gap / missing intermediate slot must NEVER jump backwards in disp_time
        double gapTs[8] = {200.000, 200.011, 200.022, 200.180, 200.192, 0, 0, 0};
        int gapPrev[8] = {-1, 0, 1, -1, 3, -1, -1, -1};
        int gapReady[8] = {1, 1, 1, 1, 1, 0, 0, 0};
        MadeiraFGAdaptiveSample g0 = madeira_fg_adaptive_sample(gapTs, gapPrev, gapReady, 8, 200.045, 0.012, 0.015, 200.022);
        assert(g0.disp_time >= 200.022 - 1e-9);
        assert(g0.cur_slot == 3 && g0.t == 1.0); // Advances cleanly to post-gap frame, never jumps back to slot 0
        // Stall / hitch clamp: sample_now far ahead of latest must clamp cleanly to t=1.0
        MadeiraFGAdaptiveSample stalled = madeira_fg_adaptive_sample(ts, prev, ready, 8, gameT + 0.5, emaDt, lag, disp);
        assert(stalled.t == 1.0 && stalled.clamped == 1 && stalled.disp_time >= disp - 1e-9);
    }

    printf("adaptive pacer: 30/40/60 steady-state, anti-spiral backpressure (ema=%.2f ms), decoupled 120Hz monotonic, adaptive 90->80->120Hz sampler, half clamps, stalls, memory release PASS\n", ema*1000.0);
}
static void halfResMotionCheck(int w, int h, float dx, float dy) {
    int lumaStep = (w > 1200 || h > 1200) ? 8 : 4;
    int mw = (w + 1) / 2, mh = (h + 1) / 2;
    id<MTLTexture> levels[2][3], history[2], masks[2];
    for (int i = 0; i < 2; i++) {
        for (int l = 0; l < 3; l++) {
            int s = lumaStep << l;
            levels[i][l] = tex(MTLPixelFormatR16Float, (w + s - 1) / s, (h + s - 1) / s);
        }
        masks[i] = tex(MTLPixelFormatR8Unorm, (w + lumaStep - 1) / lumaStep, (h + lumaStep - 1) / lumaStep);
    }
    id<MTLTexture> hudDilated = tex(MTLPixelFormatR8Unorm, (int)masks[0].width, (int)masks[0].height);
    id<MTLTexture> coarse = tex(MTLPixelFormatRG16Float, (int)levels[0][2].width, (int)levels[0][2].height);
    id<MTLTexture> fwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> bwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> raw = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> clean = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> halfMotion = tex(MTLPixelFormatRG16Float, mw, mh);
    id<MTLBuffer> buffer = [dev newBufferWithLength:sizeof(Stats) options:MTLResourceStorageModeShared];
    Params cfg = {5, 2, (float)lumaStep, 1, .14f, .60f, 1, lumaStep};
    double lastGpuMs = 0;
    for (int frame = 0; frame < 2; frame++) {
        int ni = frame % 2, pi = 1 - ni;
        history[ni] = imageSize(w, h, dx * frame, dy * frame, NO, NO, YES);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        execute(e, @"fg_luma_down", @[history[ni], levels[ni][0]], &cfg, buffer);
        for (int l = 1; l < 3; l++) execute(e, @"fg_downsample_2x", @[levels[ni][l-1], levels[ni][l]], &cfg, buffer);
        if (frame > 0) {
            execute(e, @"fg_scene_reduce", @[levels[ni][2], levels[pi][2]], &cfg, buffer);
            execute(e, @"fg_flow_coarse", @[levels[ni][2], levels[pi][2], coarse], &cfg, buffer);
            cfg.coarseScale = 2; execute(e, @"fg_flow_refine_8", @[levels[ni][1], levels[pi][1], coarse, fwd], &cfg, buffer);
            cfg.coarseScale = -2; execute(e, @"fg_flow_refine_8", @[levels[pi][1], levels[ni][1], coarse, bwd], &cfg, buffer);
            execute(e, @"fg_flow_refine_4_subpx", @[levels[ni][0], levels[pi][0], fwd, raw], &cfg, buffer);
            cfg.resetHud = 1;
            execute(e, @"fg_hud_and_filter", @[raw, bwd, levels[ni][0], levels[pi][0], masks[pi], masks[ni], clean], &cfg, buffer);
            execute(e, @"fg_hud_dilate", @[masks[ni], hudDilated], &cfg, buffer);
            execute(e, @"fg_motion_upsample", @[clean, hudDilated, history[ni], history[pi], halfMotion], &cfg, buffer);
        }
        [e endEncoding]; finishGPU(cb);
        if (cb.GPUEndTime > cb.GPUStartTime) lastGpuMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    _Float16 *values = calloc((size_t)mw * mh * 2, sizeof(_Float16));
    [halfMotion getBytes:values bytesPerRow:(NSUInteger)mw * 4 fromRegion:MTLRegionMake2D(0, 0, mw, mh) mipmapLevel:0];
    double error = 0; int n = 0;
    for (int y = 40; y < mh - 40; y++) for (int x = 48; x < mw - 48; x++) {
        float vx = values[((size_t)y * mw + x) * 2], vy = values[((size_t)y * mw + x) * 2 + 1];
        error += hypot(vx - dx, vy - dy); n++;
    }
    free(values);
    printf("[%dx%d -> half-motion %dx%d step=%d gpu=%.3fms] mean-error=%.6f px\n", w, h, mw, mh, lumaStep, lastGpuMs, error / n);
    assert(error / n < 2.5);
}
typedef struct { float t, mvScale, bwdScale, hudStrength; int lumaStep, disableSharpen, pad1, pad2; } AdaptiveUniforms;
_Static_assert(sizeof(AdaptiveUniforms) == 32, "Metal uniform layout");
static void adaptiveSynthCheck(int w, int h, float dx, float dy) {
    int lumaStep = (w > 1200 || h > 1200) ? 8 : 4;
    id<MTLTexture> levels[2][3], history[2], masks[2];
    for (int i = 0; i < 2; i++) {
        for (int l = 0; l < 3; l++) {
            int s = lumaStep << l;
            levels[i][l] = tex(MTLPixelFormatR16Float, (w + s - 1) / s, (h + s - 1) / s);
        }
        masks[i] = tex(MTLPixelFormatR8Unorm, (w + lumaStep - 1) / lumaStep, (h + lumaStep - 1) / lumaStep);
    }
    id<MTLTexture> hudDilated = tex(MTLPixelFormatR8Unorm, (int)masks[0].width, (int)masks[0].height);
    id<MTLTexture> coarse = tex(MTLPixelFormatRG16Float, (int)levels[0][2].width, (int)levels[0][2].height);
    id<MTLTexture> fwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> bwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> raw = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> clean = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> outTex = tex(MTLPixelFormatBGRA8Unorm, w, h);
    id<MTLBuffer> buffer = [dev newBufferWithLength:sizeof(Stats) options:MTLResourceStorageModeShared];
    Params cfg = {5, 2, (float)lumaStep, 1, .14f, .60f, 1, lumaStep};
    for (int frame = 0; frame < 2; frame++) {
        int ni = frame % 2, pi = 1 - ni;
        history[ni] = imageSize(w, h, dx * frame, dy * frame, NO, NO, YES);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        execute(e, @"fg_luma_down", @[history[ni], levels[ni][0]], &cfg, buffer);
        for (int l = 1; l < 3; l++) execute(e, @"fg_downsample_2x", @[levels[ni][l-1], levels[ni][l]], &cfg, buffer);
        if (frame > 0) {
            execute(e, @"fg_scene_reduce", @[levels[ni][2], levels[pi][2]], &cfg, buffer);
            execute(e, @"fg_flow_coarse", @[levels[ni][2], levels[pi][2], coarse], &cfg, buffer);
            cfg.coarseScale = 2; execute(e, @"fg_flow_refine_8", @[levels[ni][1], levels[pi][1], coarse, fwd], &cfg, buffer);
            cfg.coarseScale = -2; execute(e, @"fg_flow_refine_8", @[levels[pi][1], levels[ni][1], coarse, bwd], &cfg, buffer);
            execute(e, @"fg_flow_refine_4_subpx", @[levels[ni][0], levels[pi][0], fwd, raw], &cfg, buffer);
            cfg.resetHud = 1;
            execute(e, @"fg_hud_and_filter", @[raw, bwd, levels[ni][0], levels[pi][0], masks[pi], masks[ni], clean], &cfg, buffer);
            execute(e, @"fg_hud_dilate", @[masks[ni], hudDilated], &cfg, buffer);
        }
        [e endEncoding]; finishGPU(cb);
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"fg_present_vert"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fg_adaptive_synth"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    NSError *err = nil;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(ps);

    const float ts[] = {0.25f, 0.33f, 0.50f, 0.67f, 0.75f};
    uint8_t *got = calloc((size_t)w * h * 4, 1);
    for (int disableSharpen = 0; disableSharpen <= 1; disableSharpen++)
    for (int ti = 0; ti < 5; ti++) {
        float tv = ts[ti];
        AdaptiveUniforms u = {tv, (float)lumaStep, (float)(lumaStep * 2), 1.0f, lumaStep, disableSharpen, 0, 0};
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = outTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:ps];
        [re setFragmentTexture:history[0] atIndex:0];
        [re setFragmentTexture:history[1] atIndex:1];
        [re setFragmentTexture:clean atIndex:2];
        [re setFragmentTexture:bwd atIndex:3];
        [re setFragmentTexture:hudDilated atIndex:4];
        [re setFragmentBuffer:buffer offset:0 atIndex:0];
        [re setFragmentBytes:&u length:sizeof(u) atIndex:1];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        finishGPU(cb);
        double synthMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        [outTex getBytes:got bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        double errMid = 0, errPrev = 0, errCur = 0; int n = 0;
        for (int y = 60; y < h - 60; y++) for (int x = 60; x < w - 60; x++) {
            float gv = got[((size_t)y * w + x) * 4] / 255.0f;
            errMid  += fabs(gv - pattern(x + dx * tv, y + dy * tv));
            errPrev += fabs(gv - pattern(x, y));
            errCur  += fabs(gv - pattern(x + dx, y + dy));
            n++;
        }
        errMid /= n; errPrev /= n; errCur /= n;
        printf("[adaptive %dx%d t=%.2f disableSharpen=%d synth=%.3fms] mae(t)=%.4f vs prev=%.4f cur=%.4f\n", w, h, tv, disableSharpen, synthMs, errMid, errPrev, errCur);
        assert(synthMs > 0 && synthMs < 1000);
        assert(errMid < 0.035 && errMid < errPrev * 0.5 && errMid < errCur * 0.5);
    }
    free(got);
}
static void adaptiveSynthUpscaleCheck(int inW, int inH, int outW, int outH, float dx, float dy, BOOL withHud) {
    int lumaStep = (inW > 1200 || inH > 1200) ? 8 : 4;
    id<MTLTexture> levels[2][3], history[2], masks[2];
    for (int i = 0; i < 2; i++) {
        for (int l = 0; l < 3; l++) {
            int s = lumaStep << l;
            levels[i][l] = tex(MTLPixelFormatR16Float, (inW + s - 1) / s, (inH + s - 1) / s);
        }
        masks[i] = tex(MTLPixelFormatR8Unorm, (inW + lumaStep - 1) / lumaStep, (inH + lumaStep - 1) / lumaStep);
    }
    id<MTLTexture> hudDilated = tex(MTLPixelFormatR8Unorm, (int)masks[0].width, (int)masks[0].height);
    id<MTLTexture> coarse = tex(MTLPixelFormatRG16Float, (int)levels[0][2].width, (int)levels[0][2].height);
    id<MTLTexture> fwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> bwd = tex(MTLPixelFormatRG16Float, (int)levels[0][1].width, (int)levels[0][1].height);
    id<MTLTexture> raw = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> clean = tex(MTLPixelFormatRG16Float, (int)levels[0][0].width, (int)levels[0][0].height);
    id<MTLTexture> outTex = tex(MTLPixelFormatBGRA8Unorm, outW, outH);
    id<MTLBuffer> buffer = [dev newBufferWithLength:sizeof(Stats) options:MTLResourceStorageModeShared];
    Params cfg = {5, 2, (float)lumaStep, 1, .14f, .60f, 1, lumaStep};
    int frames = withHud ? 6 : 2;
    double flowMs = 0;
    for (int frame = 0; frame < frames; frame++) {
        int ni = frame % 2, pi = 1 - ni;
        history[ni] = imageSize(inW, inH, dx * frame, dy * frame, withHud, NO, YES);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        execute(e, @"fg_luma_down", @[history[ni], levels[ni][0]], &cfg, buffer);
        for (int l = 1; l < 3; l++) execute(e, @"fg_downsample_2x", @[levels[ni][l-1], levels[ni][l]], &cfg, buffer);
        if (frame > 0) {
            execute(e, @"fg_scene_reduce", @[levels[ni][2], levels[pi][2]], &cfg, buffer);
            execute(e, @"fg_flow_coarse", @[levels[ni][2], levels[pi][2], coarse], &cfg, buffer);
            cfg.coarseScale = 2; execute(e, @"fg_flow_refine_8", @[levels[ni][1], levels[pi][1], coarse, fwd], &cfg, buffer);
            cfg.coarseScale = -2; execute(e, @"fg_flow_refine_8", @[levels[pi][1], levels[ni][1], coarse, bwd], &cfg, buffer);
            execute(e, @"fg_flow_refine_4_subpx", @[levels[ni][0], levels[pi][0], fwd, raw], &cfg, buffer);
            cfg.resetHud = (frame == 1);
            execute(e, @"fg_hud_and_filter", @[raw, bwd, levels[ni][0], levels[pi][0], masks[pi], masks[ni], clean], &cfg, buffer);
            execute(e, @"fg_hud_dilate", @[masks[ni], hudDilated], &cfg, buffer);
        }
        [e endEncoding]; finishGPU(cb);
        if (cb.GPUEndTime > cb.GPUStartTime) flowMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"fg_present_vert"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fg_adaptive_synth"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    NSError *err = nil;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(ps);

    int prevIdx = (frames - 2) % 2, curIdx = (frames - 1) % 2;
    float baseFrame = (float)(frames - 2);
    const float ts[] = {0.25f, 0.50f, 0.75f};
    uint8_t *got = calloc((size_t)outW * outH * 4, 1);
    for (int ti = 0; ti < 3; ti++) {
        float tv = ts[ti];
        AdaptiveUniforms u = {tv, (float)lumaStep, (float)(lumaStep * 2), 1.0f, lumaStep, 1, 0, 0};
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = outTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:ps];
        [re setFragmentTexture:history[prevIdx] atIndex:0];
        [re setFragmentTexture:history[curIdx] atIndex:1];
        [re setFragmentTexture:clean atIndex:2];
        [re setFragmentTexture:bwd atIndex:3];
        [re setFragmentTexture:hudDilated atIndex:4];
        [re setFragmentBuffer:buffer offset:0 atIndex:0];
        [re setFragmentBytes:&u length:sizeof(u) atIndex:1];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        finishGPU(cb);
        double synthMs = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        [outTex getBytes:got bytesPerRow:(NSUInteger)outW * 4 fromRegion:MTLRegionMake2D(0, 0, outW, outH) mipmapLevel:0];
        double errMid = 0, errPrev = 0, errCur = 0, hudErr = 0;
        int n = 0, nh = 0;
        for (int y = 90; y < outH - 90; y++) for (int x = 90; x < outW - 90; x++) {
            float sx = ((float)x + 0.5f) * (float)inW / (float)outW - 0.5f;
            float sy = ((float)y + 0.5f) * (float)inH / (float)outH - 0.5f;
            float gv = got[((size_t)y * outW + x) * 4] / 255.0f;
            int ix = (int)lroundf(sx), iy = (int)lroundf(sy);
            if (withHud && abs(ix - inW / 2) <= 2 && abs(iy - inH / 2) <= 2) {
                hudErr += fabs(gv - 0.99f); nh++;
            } else if (!withHud || abs(ix - inW / 2) > 64 || abs(iy - inH / 2) > 64) {
                errMid  += fabs(gv - pattern(sx + dx * (baseFrame + tv), sy + dy * (baseFrame + tv)));
                errPrev += fabs(gv - pattern(sx + dx * baseFrame, sy + dy * baseFrame));
                errCur  += fabs(gv - pattern(sx + dx * (baseFrame + 1.0f), sy + dy * (baseFrame + 1.0f)));
                n++;
            }
        }
        errMid /= n; errPrev /= n; errCur /= n;
        if (withHud) {
            hudErr /= nh;
            printf("[adaptive upscale+HUD %dx%d->%dx%d t=%.2f flow=%.3fms synth=%.3fms] hudErr=%.4f bgMae=%.4f\n",
                   inW, inH, outW, outH, tv, flowMs, synthMs, hudErr, errMid);
            assert(synthMs > 0 && synthMs < 1000);
            assert(hudErr < 0.02);
        } else {
            printf("[adaptive upscale %dx%d->%dx%d t=%.2f flow=%.3fms synth=%.3fms] mae(t)=%.4f vs prev=%.4f cur=%.4f\n",
                   inW, inH, outW, outH, tv, flowMs, synthMs, errMid, errPrev, errCur);
            assert(synthMs > 0 && synthMs < 1000);
            assert(errMid < 0.035 && errMid < errPrev * 0.5 && errMid < errCur * 0.5);
        }
    }
    free(got);
}
static _Atomic int nativeMeterEnabled;

void madeira_gpu_meter_enable(int enabled) {
    atomic_store(&nativeMeterEnabled, enabled);
}

static void meterRequests(void) {
    madeira_fg_reset_session();
    setenv("MADEIRA_FRAMEGEN", "5", 1);
    assert(madeira_fg_refresh_launch_mode() == 5 && atomic_load(&nativeMeterEnabled));
    madeira_fg_set_overlay_gpu_meter(1);
    madeira_fg_set_vrr_gpu_meter(1);
    madeira_fg_set_vrr_gpu_meter(0);
    assert(atomic_load(&nativeMeterEnabled));
    madeira_fg_set_live_enabled(0);
    assert(madeira_fg_refresh_launch_mode() == 0 && atomic_load(&nativeMeterEnabled));
    dispatch_apply(500, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
        madeira_fg_set_vrr_gpu_meter(i % 2);
    });
    madeira_fg_set_vrr_gpu_meter(0);
    assert(atomic_load(&nativeMeterEnabled));
    madeira_fg_set_overlay_gpu_meter(0);
    assert(!atomic_load(&nativeMeterEnabled));
    madeira_fg_reset_session();
    assert(madeira_fg_refresh_launch_mode() == 5 && atomic_load(&nativeMeterEnabled));
    unsetenv("MADEIRA_FRAMEGEN");
    madeira_fg_reset_session();
    printf("PASS: GPU meter OR across overlay, VRR, inherited Auto FG and live Off\n");
}

static void modeParsingAndNV12Check(void) {
    // 1. Mode parsing (MADEIRA_FRAMEGEN env + live override 0..4) and VT support query.
    madeira_fg_reset_session();
    unsetenv("MADEIRA_FRAMEGEN");
    assert(madeira_fg_hook_enabled() == 0);
    struct { const char *val; int mode; } envCases[] = {
        {"0", 0}, {"off", 0}, {"false", 0},
        {"1", 1}, {"metalfx", 1},
        {"2", 2}, {"adaptive", 2},
        {"3", 3}, {"vt", 3}, {"ai", 3},
        {"4", 4}, {"vt_adaptive", 4}, {"ai_adaptive", 4},
        {"5", 5}, {"auto", 5},
    };
    for (size_t i = 0; i < sizeof(envCases) / sizeof(envCases[0]); i++) {
        setenv("MADEIRA_FRAMEGEN", envCases[i].val, 1);
        assert(madeira_fg_hook_enabled() == envCases[i].mode);
    }
    for (int m = 0; m <= 5; m++) {
        madeira_fg_set_live_enabled(m);
        assert(madeira_fg_hook_enabled() == m);
    }
    madeira_fg_set_overlay_gpu_meter(1);
    madeira_fg_set_overlay_gpu_meter(0);
    assert(madeira_fg_auto_active_submode() == -1);
    madeira_fg_set_live_enabled(-1);
    assert(madeira_fg_hook_enabled() == 5);
    unsetenv("MADEIRA_FRAMEGEN");
    assert(madeira_fg_hook_enabled() == 0);
    int vtSup = madeira_fg_is_vt_supported();
    if (@available(macOS 26.0, *)) assert(vtSup == 1);
    printf("mode parsing (0..5, vt/ai/vt_adaptive/ai_adaptive/auto) + madeira_fg_is_vt_supported()=%d PASS\n", vtSup);

    // 2. Real Metal GPU BT.709 BGRA -> NV12 -> BGRA color accuracy (<= 2/255 error)
    //    across neutral grays, primaries/secondaries, and smooth gradients for both
    //    BGRA8Unorm and BGRA8Unorm_sRGB render targets.
    const int w = 512, h = 256;
    id<MTLTexture> src = tex(MTLPixelFormatBGRA8Unorm, w, h);
    id<MTLTexture> yTex = tex(MTLPixelFormatR8Unorm, w, h);
    id<MTLTexture> uvTex = tex(MTLPixelFormatRG8Unorm, w / 2, h / 2);
    id<MTLTexture> realCur = tex(MTLPixelFormatBGRA8Unorm, w, h);
    uint8_t *srcPx = calloc((size_t)w * h * 4, 1);
    uint8_t *cutPx = calloc((size_t)w * h * 4, 1);
    uint8_t *gotPx = calloc((size_t)w * h * 4, 1);
    assert(srcPx && cutPx && gotPx);
    // Rows 0..15: all 256 neutral grays (2x16 strips)
    for (int y = 0; y < 16; y++) for (int g = 0; g < 256; g++) for (int dx = 0; dx < 2; dx++) {
        size_t i = ((size_t)y * w + (size_t)(g * 2 + dx)) * 4;
        srcPx[i] = srcPx[i+1] = srcPx[i+2] = (uint8_t)g; srcPx[i+3] = 255;
    }
    // Rows 16..111: 16x16 swatches (black, white, primaries, secondaries, midtones)
    const uint8_t sw[16][3] = {
        {0,0,0},{255,255,255},{0,0,255},{0,255,0},{255,0,0},{0,255,255},{255,255,0},{255,0,255},
        {128,128,128},{64,128,192},{192,64,128},{128,192,64},{32,96,224},{224,96,32},{16,16,16},{235,235,235}
    };
    for (int y = 16; y < 112; y++) for (int x = 0; x < w; x++) {
        int s = (x / 16) % 16;
        size_t i = ((size_t)y * w + (size_t)x) * 4;
        srcPx[i] = sw[s][0]; srcPx[i+1] = sw[s][1]; srcPx[i+2] = sw[s][2]; srcPx[i+3] = 255;
    }
    // Rows 112..255: smooth 2x2-aligned gradients (no wrap discontinuity)
    for (int y = 112; y < h; y++) for (int x = 0; x < w; x++) {
        int gx = x & ~1, gy = (y - 112) & ~1;
        size_t i = ((size_t)y * w + (size_t)x) * 4;
        srcPx[i] = (uint8_t)((gx * 255) / (w - 2));
        srcPx[i+1] = (uint8_t)((gy * 255) / (h - 112 - 2));
        srcPx[i+2] = (uint8_t)((gx * 127) / (w - 2) + (gy * 128) / (h - 112 - 2));
        srcPx[i+3] = 255;
    }
    for (int i = 0; i < w * h; i++) {
        cutPx[i*4] = 52; cutPx[i*4+1] = 128; cutPx[i*4+2] = 204; cutPx[i*4+3] = 255;
    }
    [src replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:srcPx bytesPerRow:(NSUInteger)w * 4];
    [realCur replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:cutPx bytesPerRow:(NSUInteger)w * 4];

    NSError *err = nil;
    id<MTLComputePipelineState> cp = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fg_bgra_to_nv12"] error:&err];
    assert(cp && !err);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:cp];
    [ce setTexture:src atIndex:0]; [ce setTexture:yTex atIndex:1]; [ce setTexture:uvTex atIndex:2];
    [ce dispatchThreads:MTLSizeMake(uvTex.width, uvTex.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding];
    finishGPU(cb);

    Stats stNoCut = {0, 0, 0, 0}, stCut = {1, 0.5f, 1, 0};
    id<MTLBuffer> bufNoCut = [dev newBufferWithBytes:&stNoCut length:sizeof(stNoCut) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bufCut = [dev newBufferWithBytes:&stCut length:sizeof(stCut) options:MTLResourceStorageModeShared];

    MTLPixelFormat fmts[2] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB };
    for (int fi = 0; fi < 2; fi++) {
        MTLPixelFormat fmt = fmts[fi];
        BOOL isSrgb = (fmt == MTLPixelFormatBGRA8Unorm_sRGB);
        MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
        [fc setConstantValue:&isSrgb type:MTLDataTypeBool atIndex:0];
        id<MTLFunction> frag = [lib newFunctionWithName:@"fg_nv12_present_frag" constantValues:fc error:&err];
        assert(frag && !err);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"fg_present_vert"];
        pd.fragmentFunction = frag;
        pd.colorAttachments[0].pixelFormat = fmt;
        id<MTLRenderPipelineState> rpState = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        assert(rpState && !err);
        id<MTLTexture> outTex = tex(fmt, w, h);

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = outTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:rpState];
        [re setFragmentTexture:yTex atIndex:0]; [re setFragmentTexture:uvTex atIndex:1]; [re setFragmentTexture:realCur atIndex:2];
        [re setFragmentBuffer:bufNoCut offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        finishGPU(cb);
        [outTex getBytes:gotPx bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        int maxGray = 0, maxSwatch = 0, maxGrad = 0;
        for (int y = 2; y < 14; y++) for (int x = 0; x < w; x++) for (int c = 0; c < 3; c++) {
            int e = abs((int)gotPx[((size_t)y * w + (size_t)x) * 4 + c] - (int)srcPx[((size_t)y * w + (size_t)x) * 4 + c]);
            if (e > maxGray) maxGray = e;
        }
        for (int y = 18; y < 110; y++) for (int t = 0; t < w / 16; t++) for (int dx = 2; dx < 14; dx++) for (int c = 0; c < 3; c++) {
            int x = t * 16 + dx;
            int e = abs((int)gotPx[((size_t)y * w + (size_t)x) * 4 + c] - (int)srcPx[((size_t)y * w + (size_t)x) * 4 + c]);
            if (e > maxSwatch) maxSwatch = e;
        }
        for (int y = 116; y < h - 4; y++) for (int x = 4; x < w - 4; x++) {
            size_t i = ((size_t)y * w + (size_t)x) * 4;
            for (int c = 0; c < 3; c++) {
                int e = abs((int)gotPx[i + c] - (int)srcPx[i + c]);
                if (e > maxGrad) maxGrad = e;
            }
        }
        printf("BT.709 NV12 shader round-trip fmt=%lu maxErr(gray=%d, swatch=%d, grad=%d)/255\n",
               (unsigned long)fmt, maxGray, maxSwatch, maxGrad);
        assert(maxGray <= 2 && maxSwatch <= 2 && maxGrad <= 2);

        cb = [queue commandBuffer];
        re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:rpState];
        [re setFragmentTexture:yTex atIndex:0]; [re setFragmentTexture:uvTex atIndex:1]; [re setFragmentTexture:realCur atIndex:2];
        [re setFragmentBuffer:bufCut offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        finishGPU(cb);
        [outTex getBytes:gotPx bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        int maxCutErr = 0;
        for (int i = 0; i < w * h * 4; i++) {
            int e = abs((int)gotPx[i] - (int)cutPx[i]);
            if (e > maxCutErr) maxCutErr = e;
        }
        assert(maxCutErr <= 1);
    }
    free(srcPx); free(cutPx); free(gotPx);
}
int main(void) { @autoreleasepool {
    setbuf(stdout,NULL);
    dev=MTLCreateSystemDefaultDevice(); assert(dev); queue=[dev newCommandQueue];
    MTLCompileOptions *opts=[MTLCompileOptions new]; opts.languageVersion=MTLLanguageVersion3_0;
    NSError *err=nil; lib=[dev newLibraryWithSource:@(madeira_fg_msl_source()) options:opts error:&err];
    if(!lib) { NSLog(@"%@",err); return 1; } pipelines=[NSMutableDictionary dictionary];
    printf("GPU: %s\n",dev.name.UTF8String);
    pacing(); meterRequests(); modeParsingAndNV12Check(); motion(14.5,-9.25,NO,NO); motion(56,0,NO,NO); motion(14.5,-9.25,YES,NO); motion(0,0,NO,YES);
    motionRes(1920,1080,28.5,-17.25,NO,NO,YES);
    motionRes(1920,1080,28.5,-17.25,YES,NO,YES);
    motionRes(1920,1080,0,0,NO,YES,YES);
    motionRes(2420,1668,28.5,-17.25,NO,NO,YES);
    motionRes(2420,1668,28.5,-17.25,YES,NO,YES);
    motionRes(2420,1668,0,0,NO,YES,YES);
    halfResMotionCheck(1428,984,22.0,-14.0);
    halfResMotionCheck(1160,800,18.0,-10.0);
    adaptiveSynthCheck(1160,800,16.0f,-10.0f);
    adaptiveSynthCheck(1428,984,22.0f,-14.0f);
    adaptiveSynthUpscaleCheck(1280,720,1920,1080,20.0f,-12.0f,NO);
    adaptiveSynthUpscaleCheck(1280,720,1920,1080,28.5f,-17.25f,YES);
    return 0;
} }
