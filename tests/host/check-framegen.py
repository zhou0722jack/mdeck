#!/usr/bin/env python3
"""Compile production Metal 3.0 and run real GPU and pacing regressions."""
import ast
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ENV = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer")
SOURCE = ROOT / "app/Madeira/Winios/MadeiraFrameGen.m"
HEADER = ROOT / "app/Madeira/Winios/MadeiraFrameGen.h"


def run(*args, **kwargs):
    print("+", *map(str, args), flush=True)
    return subprocess.run(list(map(str, args)), env=ENV, check=True, **kwargs)


def main():
    header = HEADER.read_text()
    source = SOURCE.read_text()
    for token in ("madeira_fg_pacing_v2(", "madeira_fg_pacing(", "madeira_fg_decoupled_times(", "madeira_fg_adaptive_sample(", "madeira_fg_adaptive_high_fps_bypass(", "madeira_fg_adaptive_pace_mode(", "madeira_fg_adaptive_pace_active(", "madeira_fg_adaptive_skip_synth(", "madeira_fg_adaptive_refresh(", "madeira_fg_auto_step(", "madeira_fg_auto_submode_name(", "void madeira_fg_release_memory(void);", "int madeira_fg_is_vt_supported(void);", "void madeira_fg_set_overlay_gpu_meter(int enabled);", "int madeira_fg_auto_active_submode(void);"):
        assert token in header, f"missing {token} in MadeiraFrameGen.h"
    bridging = (ROOT / "app/Madeira/Madeira-Bridging-Header.h").read_text()
    for token in ("int madeira_fg_is_vt_supported(void);", "void madeira_fg_set_overlay_gpu_meter(int enabled);", "int madeira_fg_auto_active_submode(void);"):
        assert token in bridging, f"missing {token} in Bridging-Header"
    for token in (
        "#if TARGET_OS_IOS",
        "#import <UIKit/UIKit.h>",
        "UIApplicationDidReceiveMemoryWarningNotification",
        "void madeira_fg_release_memory(void)",
        "int madeira_fg_is_vt_supported(void)",
        "VTLowLatencyFrameInterpolationConfiguration",
        "VTFrameProcessor",
        "MadeiraFGDisplayLinkDriver",
        "MadeiraFGDisplayThread",
        "vt=1 vt_ms=",
        "vt=2 vt_ms=",
        "disp_hz=",
        "[framegen] released GPU textures (memory pressure / idle)",
        "lastExtraWait",
        "waitStreak",
        "lumaStep",
        "hudDilated",
        "madeira_fg_pacing_v2(",
        "madeira_fg_decoupled_times(",
        "madeira_fg_adaptive_sample(",
        "presentQueue",
        "decoupled=1",
        "adaptive=1",
        "wait=%.1f ms",
        "in=%lux%lu out=%lux%lu deferred_up=%d zerocopy=%llu hi_bypass=%llu dskip=%llu",
        "dispGpuInFlight",
        "adaptLastPresentedRealSeq",
        "kAdaptiveSlots = 5, kOffscreenSlots = 3",
        "[flowCb encodeWaitForEvent:",
        "[cb encodeSignalEvent:",
        "if (flowCb) [flowCb commit]",
        ".disableSharpen = needUpscale ? 1 : 0",
        "NSProcessInfoThermalStateDidChangeNotification",
        "thermal=%s pace=%d",
        # Build 126: ANE working-size cap, 1-pass AI present, async Mode 4 midpoint.
        "static BOOL vtComputeWorkingSize(",
        "kVTCapDim = 960, kVTCapPixels = 960 * 540",
        "kVTOutputSlotsMax = kAdaptiveSlots",
        "initWithFrameWidth:(NSInteger)s->vtWidth",
        "numberOfInterpolatedFrames:1]",
        "VT ANE session ready (%lux%lu mode=%d load=%.1f ms vt_res=%lux%lu)",
        "pace=%d vt_res=%lux%lu vt_mid=%llu/%llu",
        "mode=%d decoupled=1 vt_res=%lux%lu",
        "\"madeira.framegen.vtasync\"",
        "static void vtLaunchAsyncMidpoint(",
        "[proc processWithParameters:vtParams",
        "completionHandler:^(",
        "static void renderAdaptiveTickVT(",
        "slotMidReady[kAdaptiveSlots]",
        "slotMidSeq[kAdaptiveSlots]",
        "adaptLastPresentedMidSeq",
        "atomic_bool vtAsyncInFlight",
        "_Atomic uint64_t vtMidShown, vtAsyncBusy",
        "uint64_t prevSeq = (prevSlot >= 0) ? s->slotSeq[prevSlot] : 0;",
        "BOOL pixelArtTwoPass = needUpscale && madeira_fsr_is_pixel_art_backend && madeira_fsr_is_pixel_art_backend();",
        # Build 129: Smart Auto 120Hz (Mode 5) unified seamless hot-switching.
        "static inline BOOL isAutoMode(int m) { return m == 5; }",
        "void madeira_fg_set_overlay_gpu_meter(int enabled)",
        "int madeira_fg_auto_active_submode(void)",
        "static void renderAdaptiveTickMfx(",
        "madeira_fg_auto_step(&s->autoState,",
        "[framegen] auto switch %s -> %s (fps=%.1f gpu=%.0f%%)",
        "auto=1 sub=%s gpu_pct=%.0f sw=%llu mfx_mid=%llu",
    ):
        assert token in source, f"missing {token} in MadeiraFrameGen.m"
    # The 120 Hz DisplayLink must never encode ANE work into its command buffer again.
    for banned in ("processWithCommandBuffer:dispCb", "numberOfInterpolatedFrames:numInterp", "(fgMode == 4) ? 2 : 1"):
        assert banned not in source, f"stale {banned} in MadeiraFrameGen.m"
    # Mode 2 keeps its 1-pass synth; Mode 3 and Mode 4 AI frames now share the same rule.
    assert source.count("BOOL pixelArtTwoPass = needUpscale && madeira_fsr_is_pixel_art_backend && madeira_fsr_is_pixel_art_backend();") == 3
    # Lock separation: vtBeginUse (vtMu) is only reached after adaptMu is released.
    ready_cb = source.split("if (launchAsyncVT) {", 1)
    assert len(ready_cb) == 2 and "pthread_mutex_unlock(&state->adaptMu);\n        if (launchAsyncVT) {" in source
    # No new environment variables (ConfigCatalog.generated.swift must not drift).
    assert set(re.findall(r'getenv\("(\w+)"\)', source)) == {
        "MADEIRA_FRAMEGEN", "MADEIRA_FRAMEGEN_ADAPTIVE_PACE"}, re.findall(r'getenv\("(\w+)"\)', source)
    assert source.count("getenv(") == 4
    block = source.split("// === MADEIRA_FRAMEGEN_MSL_BEGIN ===")[1].split("// === MADEIRA_FRAMEGEN_MSL_END ===")[0]
    msl = "".join(ast.literal_eval(line.strip().removesuffix(";"))
                  for line in block.splitlines() if line.lstrip().startswith('"'))
    names = re.findall(r"(?:kernel|vertex|fragment)\s+\w+\s+(fg_\w+)\(", msl)
    assert len(names) == 14, names
    for expected in ("fg_luma_down", "fg_hud_dilate", "fg_motion_upsample", "fg_adaptive_synth",
                     "fg_bgra_to_nv12", "fg_nv12_present_frag"):
        assert expected in names, names
    assert "y+=2" in msl and "base+float2(x,y)" in msl
    assert "any(robust!=base) && best>0.035" in msl
    assert "u.disableSharpen==0" in msl
    adaptive = msl.split("fragment float4 fg_adaptive_synth", 1)[1]
    assert "float2 cands[2]={v0,vBwd}" in adaptive and "offs[4]" not in adaptive
    assert "texture2d<half,access::sample> prevCol" in adaptive
    assert "for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) { float2 v=robust+" in msl
    nv12 = msl.split("kernel void fg_bgra_to_nv12", 1)[1].split("constant bool kDstSrgb", 1)[0]
    assert "texture2d<float,access::sample> src" in nv12 and "access::read> src" not in nv12
    assert "src.sample(sLin,(float2(p)+0.5)*invY)" in nv12
    present = msl.split("fragment float4 fg_nv12_present_frag", 1)[1]
    assert "realCur.sample(sLin,in.uv)" in present and "sNear" not in present
    # Both source files must remain independently linkable with weak hooks.
    for hook in ("take_deferred", "has_deferred", "is_upscaling_active", "encode_to_output", "copy_flip_y", "is_pixel_art_backend"):
        assert re.search(r"extern int madeira_fsr_" + hook + r"\([^;]+__attribute__\(\(weak\)\)", source)
    with tempfile.TemporaryDirectory(prefix="madeira-framegen-") as tmp:
        tmp = Path(tmp)
        pacing = tmp / "adaptive-pacing.c"
        pacing.write_text(r'''
#include <assert.h>
#include "MadeiraFrameGen.h"
int main(void) {
    for (int fps = 30; fps <= 120; fps++) {
        double dt = 1.0/fps;
        assert(!madeira_fg_adaptive_skip_synth(0, dt, 1, 2, .85));
        assert(!madeira_fg_adaptive_skip_synth(1, dt, 1, 0, .85));
        assert(!madeira_fg_adaptive_skip_synth(1, dt, 1, 2, .95));
        assert(!madeira_fg_adaptive_skip_synth(1, dt, 1, 2, .05));
        assert(madeira_fg_adaptive_skip_synth(1, dt, .2, 1, .85) == (fps < 58));
        assert(madeira_fg_adaptive_skip_synth(1, dt, .6, 1, .5) == (fps < 58));
        assert(!madeira_fg_adaptive_skip_synth(1, dt, .2, 1, .5));
    }
    double since = 0;
    assert(madeira_fg_adaptive_refresh(1,120,120,1./45,10,&since)==120);
    assert(madeira_fg_adaptive_refresh(1,120,120,1./45,11.49,&since)==120);
    assert(madeira_fg_adaptive_refresh(1,120,120,1./45,11.51,&since)==80);
    assert(madeira_fg_adaptive_refresh(1,120,80,1./53,12,&since)==80 && since==0);
    assert(madeira_fg_adaptive_refresh(1,120,80,1./54,13,&since)==80);
    assert(madeira_fg_adaptive_refresh(1,120,80,1./54,14.51,&since)==120);
    assert(madeira_fg_adaptive_refresh(1,120,120,1./45,15,&since)==120);
    assert(madeira_fg_adaptive_refresh(1,120,120,1./46,16,&since)==120 && since==0);
    assert(madeira_fg_adaptive_refresh(0,120,80,1./40,17,&since)==120);
    assert(madeira_fg_adaptive_refresh(1,60,60,1./40,18,&since)==60);
    assert(madeira_fg_adaptive_refresh(1,120,120,0,19,&since)==120 && since==0);
    // Thermal-driven adaptive pace mode parsing & activation.
    assert(madeira_fg_adaptive_pace_mode(0) == MADEIRA_FG_PACE_THERMAL);
    assert(madeira_fg_adaptive_pace_mode("") == MADEIRA_FG_PACE_THERMAL);
    assert(madeira_fg_adaptive_pace_mode("auto") == MADEIRA_FG_PACE_THERMAL);
    assert(madeira_fg_adaptive_pace_mode("AUTO") == MADEIRA_FG_PACE_THERMAL);
    assert(madeira_fg_adaptive_pace_mode("thermal") == MADEIRA_FG_PACE_THERMAL);
    assert(madeira_fg_adaptive_pace_mode("0") == MADEIRA_FG_PACE_OFF);
    assert(madeira_fg_adaptive_pace_mode("off") == MADEIRA_FG_PACE_OFF);
    assert(madeira_fg_adaptive_pace_mode("false") == MADEIRA_FG_PACE_OFF);
    assert(madeira_fg_adaptive_pace_mode("1") == MADEIRA_FG_PACE_ON);
    assert(madeira_fg_adaptive_pace_mode("on") == MADEIRA_FG_PACE_ON);
    assert(madeira_fg_adaptive_pace_mode("true") == MADEIRA_FG_PACE_ON);
    for (int th = 0; th <= 3; th++) {
        assert(madeira_fg_adaptive_pace_active(MADEIRA_FG_PACE_OFF, th) == 0);
        assert(madeira_fg_adaptive_pace_active(MADEIRA_FG_PACE_ON, th) == 1);
        assert(madeira_fg_adaptive_pace_active(MADEIRA_FG_PACE_THERMAL, th) == (th >= 2));
    }
    // Build 129: Smart Auto 120Hz (Mode 5) FPS + GPU hysteresis & dwell confirmation.
    {
        MadeiraFGAutoState st = {0};
        // Cold start <= 60 Hz -> MetalFX 2x
        assert(madeira_fg_auto_step(&st, 58.0, 50.0, 10.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        // +/-5 FPS jitter around 60 Hz (55..65 Hz) MUST NOT switch out of MetalFX
        for (int i = 0; i < 30; i++) {
            double f = (i & 1) ? 65.0 : 55.0;
            assert(madeira_fg_auto_step(&st, f, 40.0, 10.2 + i * 0.2, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        }
        // Short 0.5s spike > 65 Hz cancels cleanly when dropping back to 62 Hz
        assert(madeira_fg_auto_step(&st, 72.0, 40.0, 20.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        assert(madeira_fg_auto_step(&st, 72.0, 40.0, 20.5, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        assert(madeira_fg_auto_step(&st, 62.0, 40.0, 20.7, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX && st.pending_since == 0.0);
        // Sustained > 65 Hz with GPU <= 80% for 1.0s -> Optical Flow
        assert(madeira_fg_auto_step(&st, 72.0, 60.0, 30.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        assert(madeira_fg_auto_step(&st, 72.0, 60.0, 30.99, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        assert(madeira_fg_auto_step(&st, 72.0, 60.0, 31.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        // In Optical Flow: 55..110 Hz and GPU <= 85% stays Optical Flow
        for (int i = 0; i < 20; i++) {
            assert(madeira_fg_auto_step(&st, (i & 1) ? 55.0 : 110.0, 85.0, 32.0 + i * 0.2, 1, 1, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        }
        // Sustained GPU > 85% -> AI (ANE)
        assert(madeira_fg_auto_step(&st, 75.0, 86.0, 40.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        assert(madeira_fg_auto_step(&st, 75.0, 86.0, 41.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_AI);
        // Anti-ping-pong: GPU drops to 75..85% after freeing GPU flow -> STAYS AI
        for (int i = 0; i < 20; i++) {
            assert(madeira_fg_auto_step(&st, 75.0, 75.0 + (i % 10), 42.0 + i * 0.2, 1, 1, 1.0) == MADEIRA_FG_AUTO_AI);
        }
        // GPU drops < 75% sustained -> back to Optical Flow
        assert(madeira_fg_auto_step(&st, 75.0, 74.0, 50.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_AI);
        assert(madeira_fg_auto_step(&st, 75.0, 74.0, 51.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        // Sustained > 110 Hz -> Bypass (Off)
        assert(madeira_fg_auto_step(&st, 111.0, 50.0, 60.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        assert(madeira_fg_auto_step(&st, 111.0, 50.0, 61.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_BYPASS);
        // In Bypass: 100.5..115 Hz stays Bypass (100..110 Hz deadband)
        for (int i = 0; i < 20; i++) {
            assert(madeira_fg_auto_step(&st, (i & 1) ? 100.5 : 115.0, 90.0, 62.0 + i * 0.2, 1, 1, 1.0) == MADEIRA_FG_AUTO_BYPASS);
        }
        // Drops <= 100 Hz with GPU > 80% -> directly enters AI
        assert(madeira_fg_auto_step(&st, 95.0, 88.0, 70.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_BYPASS);
        assert(madeira_fg_auto_step(&st, 95.0, 88.0, 71.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_AI);
        // Drops < 55 Hz -> back to MetalFX 2x even if GPU > 80% (exact user rule)
        assert(madeira_fg_auto_step(&st, 54.0, 92.0, 80.0, 1, 1, 1.0) == MADEIRA_FG_AUTO_AI);
        assert(madeira_fg_auto_step(&st, 54.0, 92.0, 81.01, 1, 1, 1.0) == MADEIRA_FG_AUTO_METALFX);
        // Capability fallback: no MetalFX -> Optical Flow; no AI -> Optical Flow
        MadeiraFGAutoState noCap = {0};
        assert(madeira_fg_auto_step(&noCap, 50.0, 90.0, 1.0, 0, 0, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        assert(madeira_fg_auto_step(&noCap, 80.0, 95.0, 3.0, 0, 0, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        assert(madeira_fg_auto_step(&noCap, 115.0, 50.0, 4.0, 0, 0, 1.0) == MADEIRA_FG_AUTO_OPTICAL_FLOW);
        assert(madeira_fg_auto_step(&noCap, 115.0, 50.0, 5.01, 0, 0, 1.0) == MADEIRA_FG_AUTO_BYPASS);
    }
    return 0;
}
''')
        run("xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-I", HEADER.parent,
            pacing, "-o", tmp / "adaptive-pacing")
        run(tmp / "adaptive-pacing")
        metal = tmp / "framegen.metal"
        metal.write_text(msl)
        run("xcrun", "-sdk", "iphoneos", "metal", "-std=metal3.0", "-Wall", "-Wextra", "-Werror", "-c", metal, "-o", tmp / "framegen.air")
        run("xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=18.0",
            "-fobjc-arc", "-fsyntax-only", "-Wall", "-Wextra", "-Werror", SOURCE)
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            SOURCE, ROOT / "tests/host/framegen-gpu.m", "-framework", "Foundation", "-framework", "Metal",
            "-framework", "MetalFX", "-framework", "QuartzCore",
            "-framework", "VideoToolbox", "-framework", "CoreVideo",
            # Darwin requires -U for weak imports absent from every linked image.
            # Keep an exact allow-list; ordinary undefined symbols remain errors.
            *[f"-Wl,-U,_madeira_fsr_{hook}" for hook in
              ("take_deferred", "has_deferred", "is_upscaling_active", "encode_to_output", "copy_flip_y", "is_pixel_art_backend")],
            "-o", tmp / "gpu")
        run(tmp / "gpu")
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            ROOT / "tests/host/framegen-handoff-gpu.m", ROOT / "app/Madeira/Winios/MadeiraFSR1.m",
            "-framework", "Foundation", "-framework", "Metal", "-framework", "MetalFX",
            "-framework", "QuartzCore", "-framework", "VideoToolbox", "-framework", "CoreVideo",
            "-o", tmp / "handoff-gpu")
        run(tmp / "handoff-gpu")
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            ROOT / "tests/host/framegen-vt-gpu.m", ROOT / "app/Madeira/Winios/MadeiraFSR1.m",
            "-framework", "Foundation", "-framework", "Metal", "-framework", "MetalFX",
            "-framework", "QuartzCore", "-framework", "VideoToolbox", "-framework", "CoreVideo",
            "-o", tmp / "vt-gpu")
        run(tmp / "vt-gpu")
        sandbox = tmp / "dxmt"
        sandbox.mkdir()
        archive = subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "archive", "HEAD"])
        run("tar", "-xf", "-", "-C", sandbox, input=archive)
        for patch in sorted((ROOT / "build/dxmt-patches").glob("*.patch")):
            run("git", "apply", "--check", patch, cwd=sandbox)
            run("git", "apply", patch, cwd=sandbox)
        patched = (sandbox / "src/winemetal/unix/winemetal_unix.c").read_text()
        for token in ("madeira_fg_should_skip_deferred_present_pass", "color0Only",
                      "!info->depth.texture", "!info->stencil.texture",
                      "!info->colors[0].resolve_texture", "MadeiraDeferredPresentEncoder",
                      "if (!wmtr_enabled() && [(id)params->encoder isKindOfClass:[MadeiraDeferredPresentEncoder class]])",
                      "if ([(id)enc isKindOfClass:[MadeiraDeferredPresentEncoder class]])"):
            assert token in patched, token
        symbols = subprocess.check_output(["xcrun", "nm", "-u", str(ROOT / "build/dxmt-ios/libdxmt_combined.a")], env=ENV, text=True)
        for hook in ("enabled", "layer_props", "present"):
            assert "_madeira_fg_hook_" + hook in symbols
        assert "_madeira_fg_should_skip_deferred_present_pass" in symbols
    assert not subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"], text=True)
    print("PASS: exact 14 production shaders, iOS ARC, native Metal GPU + ANE VT (Modes 3 & 4 + BT.709 sRGB/non-sRGB, 960x540 ANE cap, 1-pass AI present, async Mode 4 midpoint), high-FPS hysteresis, pacer, patch stack, archive hooks")


if __name__ == "__main__":
    main()
