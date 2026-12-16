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
    for token in ("madeira_fg_pacing_v2(", "madeira_fg_pacing(", "madeira_fg_decoupled_times(", "madeira_fg_adaptive_sample(", "madeira_fg_adaptive_high_fps_bypass(", "madeira_fg_adaptive_pace_mode(", "madeira_fg_adaptive_pace_active(", "madeira_fg_adaptive_skip_synth(", "madeira_fg_adaptive_refresh(", "madeira_fg_disp_inflight_limit(", "madeira_fg_adaptive_resample_time(", "madeira_fg_tick_sched_arrive(", "madeira_fg_tick_sched_next(", "madeira_fg_auto_step(", "madeira_fg_auto_submode_name(", "void madeira_fg_release_memory(void);", "int madeira_fg_is_vt_supported(void);", "void madeira_fg_set_overlay_gpu_meter(int enabled);", "int madeira_fg_auto_active_submode(void);"):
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
        # Build 132: 120Hz DisplayLink double-drop & realNextDrawable stall fix.
        "MADEIRA_FRAMEGEN_DISP_INFLIGHT",
        "madeira_fg_disp_inflight_limit(",
        "madeira_fg_adaptive_resample_time(",
        "madeira_fg_tick_sched_arrive(",
        "madeira_fg_tick_sched_next(",
        "acquireAdaptiveDrawable(",
        "scheduleAdaptiveTick(",
        "maxDispInFlight",
        "dispResampled",
        "inflight=%d resamp=%llu",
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
    # Only allow explicitly catalogued getenv() keys.
    assert set(re.findall(r'getenv\("(\w+)"\)', source)) == {
        "MADEIRA_FRAMEGEN", "MADEIRA_FRAMEGEN_ADAPTIVE_PACE", "MADEIRA_FRAMEGEN_DISP_INFLIGHT"}, re.findall(r'getenv\("(\w+)"\)', source)
    assert source.count("getenv(") == 5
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
    // Build 132: MADEIRA_FRAMEGEN_DISP_INFLIGHT parsing & bounds (1..2, default 2).
    {
        assert(madeira_fg_disp_inflight_limit(0) == 2);
        assert(madeira_fg_disp_inflight_limit("") == 2);
        assert(madeira_fg_disp_inflight_limit("   ") == 2);
        assert(madeira_fg_disp_inflight_limit("abc") == 2);
        assert(madeira_fg_disp_inflight_limit("1abc") == 2);
        assert(madeira_fg_disp_inflight_limit("2.5") == 2);
        assert(madeira_fg_disp_inflight_limit("1") == 1);
        assert(madeira_fg_disp_inflight_limit(" 1 ") == 1);
        assert(madeira_fg_disp_inflight_limit("+1") == 1);
        assert(madeira_fg_disp_inflight_limit("2") == 2);
        assert(madeira_fg_disp_inflight_limit(" 2\t") == 2);
        assert(madeira_fg_disp_inflight_limit("+2") == 2);
        assert(madeira_fg_disp_inflight_limit("0") == 1);
        assert(madeira_fg_disp_inflight_limit("-1") == 1);
        assert(madeira_fg_disp_inflight_limit("-999") == 1);
        assert(madeira_fg_disp_inflight_limit("3") == 2);
        assert(madeira_fg_disp_inflight_limit("8") == 2);
        assert(madeira_fg_disp_inflight_limit("999999999") == 2);
    }
    // Build 132: Post-realNextDrawable re-sampling timestamp logic.
    {
        // Fast acquire (<= 2 ms) with no newer tick keeps exact VSync anchor.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0001, 100.0) - 100.0) < 1e-9);
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0020, 0.0) - 100.0) < 1e-9);
        // Blocked acquire (> 2 ms) with no newer tick advances by exact wait.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0045, 100.0) - 100.0045) < 1e-9);
        // Blocked 8.4 ms across 120 Hz VSync snaps cleanly to arriving tick timestamp.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0084, 100.00833) - 100.00833) < 1e-9);
        // Short wait (1.5 ms) crossing VSync where tick N+1 arrived still picks up tick N+1!
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0015, 100.00833) - 100.00833) < 1e-9);
        // Very long wait (12 ms) past tick N+1 stays fresh at sample_now + 12 ms.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 0.0120, 100.00833) - 100.0120) < 1e-9);
        // Background pause wait clamps to 50 ms.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, 2.0, 0.0) - 100.050) < 1e-9);
        // Synthetic test clocks far from latest_tick_ts stay isolated.
        assert(fabs(madeira_fg_adaptive_resample_time(5000.0, 0.005, 100.0) - 5000.005) < 1e-9);
        assert(fabs(madeira_fg_adaptive_resample_time(10.0, 0.0001, 5000.0) - 10.0) < 1e-9);
        // Negative/NaN wait safety.
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, -0.01, 0.0) - 100.0) < 1e-9);
        assert(fabs(madeira_fg_adaptive_resample_time(100.0, NAN, 0.0) - 100.0) < 1e-9);
    }
    // Build 132: DisplayLink -> presentQueue tick scheduler state machine.
    {
        MadeiraFGTickSched sc = {0};
        double nextTs = 0.0;
        // max_inflight=2 allows dispatch at gpu_in_flight=0 and 1, drops at 2.
        assert(madeira_fg_tick_sched_arrive(&sc, 10.000, 0, 2) == MADEIRA_FG_TICK_DISPATCH);
        assert(sc.running == 1 && sc.has_pending == 0);
        // While encoding (in_next_drawable == 0), next tick coalesces into pending slot (no drop!).
        assert(madeira_fg_tick_sched_arrive(&sc, 10.00833, 1, 2) == MADEIRA_FG_TICK_COALESCED);
        assert(sc.has_pending == 1);
        // A second arrival before drain overwrites pending slot (bounded 1-slot backlog).
        assert(madeira_fg_tick_sched_arrive(&sc, 10.01667, 1, 2) == MADEIRA_FG_TICK_OVERWRITTEN);
        assert(madeira_fg_tick_sched_next(&sc, 1, 1, 2, &nextTs) == 1);
        assert(fabs(nextTs - 10.01667) < 1e-9 && sc.running == 1 && sc.has_pending == 0);
        // Draining when no pending exits cleanly.
        assert(madeira_fg_tick_sched_next(&sc, 1, 1, 2, &nextTs) == 0 && sc.running == 0);

        // At gpu_in_flight == 2 (>= max_inflight), arrival drops cleanly.
        assert(madeira_fg_tick_sched_arrive(&sc, 10.025, 2, 2) == MADEIRA_FG_TICK_DROP_INFLIGHT);
        assert(sc.running == 0);
        // max_inflight == 1 gates at gpu_in_flight == 1.
        assert(madeira_fg_tick_sched_arrive(&sc, 10.033, 1, 1) == MADEIRA_FG_TICK_DROP_INFLIGHT);
        // Out-of-bounds max_inflight clamps safely to [1, 2].
        assert(madeira_fg_tick_sched_arrive(&sc, 10.041, 1, 0) == MADEIRA_FG_TICK_DROP_INFLIGHT);
        assert(madeira_fg_tick_sched_arrive(&sc, 10.050, 2, 99) == MADEIRA_FG_TICK_DROP_INFLIGHT);

        // Blocked inside realNextDrawable: arriving tick refreshes last_tick_ts without queuing redundant waiter.
        assert(madeira_fg_tick_sched_arrive(&sc, 20.000, 0, 2) == MADEIRA_FG_TICK_DISPATCH);
        madeira_fg_tick_sched_enter_next_drawable(&sc);
        assert(sc.in_next_drawable == 1);
        assert(madeira_fg_tick_sched_arrive(&sc, 20.00833, 0, 2) == MADEIRA_FG_TICK_WAIT_REFRESH);
        assert(sc.has_pending == 0);
        double latest = madeira_fg_tick_sched_leave_next_drawable(&sc);
        assert(sc.in_next_drawable == 0 && fabs(latest - 20.00833) < 1e-9);
        assert(madeira_fg_tick_sched_next(&sc, 1, 1, 2, &nextTs) == 0 && sc.running == 0);

        // Pending tick dropped on drain if GPU hit max_inflight or session deactivated.
        assert(madeira_fg_tick_sched_arrive(&sc, 30.000, 1, 2) == MADEIRA_FG_TICK_DISPATCH);
        assert(madeira_fg_tick_sched_arrive(&sc, 30.00833, 1, 2) == MADEIRA_FG_TICK_COALESCED);
        assert(madeira_fg_tick_sched_next(&sc, 1, 2, 2, &nextTs) == -1 && sc.running == 0 && sc.has_pending == 0);
        assert(madeira_fg_tick_sched_arrive(&sc, 30.01667, 0, 2) == MADEIRA_FG_TICK_DISPATCH);
        assert(madeira_fg_tick_sched_arrive(&sc, 30.025, 0, 2) == MADEIRA_FG_TICK_COALESCED);
        assert(madeira_fg_tick_sched_next(&sc, 0, 0, 2, &nextTs) == 0 && sc.running == 0 && sc.has_pending == 0);
    }
    // Build 132: 120 Hz pacing simulation under 13 ms GPU game CBs (max_inflight 1 vs 2)
    // plus post-wait re-sampling monotonic disp_time invariant.
    {
        // Under 13 ms game CBs, each display CB takes ~13.5 ms wall time to retire on GPU.
        // With max_inflight=1, every 2nd 8.33 ms tick hits DropIF; with max_inflight=2, 0 DropIF!
        for (int limit = 1; limit <= 2; limit++) {
            double cbDone[4] = {0};
            int cbCount = 0, drops = 0, presented = 0;
            for (int tick = 0; tick < 120; tick++) {
                double nowT = tick * (1.0 / 120.0);
                int live = 0;
                for (int i = 0; i < cbCount; i++) {
                    if (cbDone[i] > nowT) cbDone[live++] = cbDone[i];
                }
                cbCount = live;
                if (cbCount >= limit) {
                    drops++;
                } else {
                    // Display CB completes at end of current 13 ms game frame + 0.5 ms
                    double gameEnd = ceil((nowT + 0.0001) / 0.013) * 0.013;
                    cbDone[cbCount] = gameEnd + 0.0005 * (cbCount + 1);
                    cbCount++;
                    presented++;
                }
            }
            if (limit == 1) assert(drops >= 20);
            else assert(drops == 0 && presented == 120);
        }
        // Re-sampling after an 8.4 ms drawable wait keeps disp_time strictly monotonic and fresh.
        double ts[5] = {0}, lag = 0.0, disp = 0.0;
        int prev[5] = {-1, -1, -1, -1, -1}, ready[5] = {0};
        int lastSlot = -1, produced = 0;
        double gameT = 100.0, emaDt = 0.014;
        for (int tick = 0; tick < 40; tick++) {
            double vNow = 100.0 + tick * (1.0 / 120.0);
            while (gameT <= vNow + 0.014 && produced < 40) {
                int slot = produced % 5;
                for (int j = 0; j < 5; j++) if (prev[j] == slot) prev[j] = -1;
                ts[slot] = gameT; prev[slot] = lastSlot; ready[slot] = 1;
                lastSlot = slot; gameT += 0.014; produced++;
            }
            // Inject an 8.4 ms drawable stall on tick 15 with tick 16 arriving during wait.
            double eff = (tick == 15)
                ? madeira_fg_adaptive_resample_time(vNow, 0.0084, vNow + (1.0 / 120.0))
                : vNow;
            MadeiraFGAdaptiveSample sm = madeira_fg_adaptive_sample(ts, prev, ready, 5, eff, emaDt, lag, disp);
            if (tick >= 4) {
                assert(sm.cur_slot >= 0 && sm.t >= 0.0 && sm.t <= 1.0);
                assert(sm.disp_time >= disp - 1e-9);
                if (tick == 15) {
                    // Freshly advanced by ~8.33 ms instead of stale pre-wait timestamp.
                    assert(sm.disp_time > disp + 0.012);
                }
            }
            lag = sm.lag; disp = sm.disp_time;
        }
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
            "-Wl,-export_dynamic", SOURCE, ROOT / "tests/host/framegen-gpu.m", "-framework", "Foundation", "-framework", "Metal",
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
        # Build 132: Real Metal GPU verification of 2-CB displayQueue pipelining,
        # MADEIRA_FRAMEGEN_DISP_INFLIGHT=1 override, zero slotReaders pin during
        # realNextDrawable wait, post-wait fresh re-sampling, and held-frame peek skip.
        disp_sched_gpu = tmp / "disp-sched-gpu.m"
        disp_sched_gpu.write_text(f'''
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "{SOURCE}"
#pragma clang diagnostic pop
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int madeira_get_vsync_locked(void) {{ return 0; }}

@interface SchedDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, weak) CAMetalLayer *layer;
@property (nonatomic) NSUInteger drawableID;
@property (nonatomic) CFTimeInterval presentedTime;
@property (nonatomic, strong) NSMutableArray *scheduledHandlers;
@end
@implementation SchedDrawable
- (instancetype)init {{
    self = [super init];
    if (self) _scheduledHandlers = [NSMutableArray array];
    return self;
}}
- (void)firePresentScheduled {{
    NSArray *copy = nil;
    @synchronized(self) {{
        copy = [self.scheduledHandlers copy];
        [self.scheduledHandlers removeAllObjects];
    }}
    for (void (^h)(id<MTLDrawable>) in copy) h(self);
}}
- (void)present {{ [self firePresentScheduled]; }}
- (void)presentAtTime:(__unused CFTimeInterval)presentationTime {{ [self firePresentScheduled]; }}
- (void)presentAfterMinimumDuration:(__unused CFTimeInterval)duration {{ [self firePresentScheduled]; }}
- (void)addPresentedHandler:(__unused MTLDrawablePresentedHandler)block {{}}
- (void)addPresentScheduledHandler:(void (^)(id<MTLDrawable>))block {{
    if (!block) return;
    @synchronized(self) {{ [self.scheduledHandlers addObject:[block copy]]; }}
}}
@end

@interface SchedLayer : CAMetalLayer
@property (nonatomic, strong) NSMutableArray<SchedDrawable *> *pool;
@property (nonatomic) NSUInteger cursor;
@property (nonatomic) NSUInteger acquireCount;
@property (nonatomic, strong) dispatch_semaphore_t enteredSem;
@property (nonatomic, strong) dispatch_semaphore_t blockSem;
@end
@implementation SchedLayer
- (id<CAMetalDrawable>)madeiraRealNextDrawable {{
    self.acquireCount++;
    if (self.enteredSem) dispatch_semaphore_signal(self.enteredSem);
    if (self.blockSem) dispatch_semaphore_wait(self.blockSem, DISPATCH_TIME_FOREVER);
    SchedDrawable *d = self.pool[self.cursor % self.pool.count];
    self.cursor++;
    return d;
}}
@end

static id<MTLTexture> makeSharedTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    assert(t);
    return t;
}}

static SchedLayer *makeSchedLayer(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {{
    SchedLayer *layer = [SchedLayer layer];
    layer.device = dev;
    layer.framebufferOnly = NO;
    layer.drawableSize = CGSizeMake(w, h);
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.pool = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {{
        SchedDrawable *d = [SchedDrawable new];
        d.texture = makeSharedTex(dev, w, h);
        d.layer = layer;
        d.drawableID = (NSUInteger)(i + 1);
        [layer.pool addObject:d];
    }}
    return layer;
}}

static void drainQueue(id<MTLCommandQueue> q) {{
    id<MTLCommandBuffer> cb = [q commandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> c) {{ dispatch_semaphore_signal(sem); }}];
    [cb commit];
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
}}

static MadeiraFGState *setupAdaptivePair(id<MTLCommandQueue> q, SchedLayer *layer,
                                         double baseT, int *outS0, int *outS1) {{
    madeira_fg_reset_session();
    madeira_fg_set_live_enabled(2);
    id<MTLCommandBuffer> initCb = [q commandBuffer];
    unsigned epoch = atomic_fetch_add(&g_epoch, 1) + 1;
    MadeiraFGState *s = setup(initCb, layer, layer.pool[0].texture, 2, epoch);
    assert(s && s->displayQueue && s->presentQueue);
    pthread_mutex_lock(&g_fg_mu);
    g_fg = s;
    pthread_mutex_unlock(&g_fg_mu);
    [initCb commit];
    [initCb waitUntilCompleted];

    // Seed two consecutive ready optical-flow slots with deterministic timestamps.
    pthread_mutex_lock(&s->adaptMu);
    s->slotReady[0] = 1; s->slotPrev[0] = -1; s->slotTs[0] = baseT;         s->slotSeq[0] = 1;
    s->slotReady[1] = 1; s->slotPrev[1] = 0;  s->slotTs[1] = baseT + 0.020; s->slotSeq[1] = 2;
    ((FGSceneStats *)s->adaptSceneBuf[0].contents)->sceneCut = 0.0f;
    ((FGSceneStats *)s->adaptSceneBuf[1].contents)->sceneCut = 0.0f;
    s->adaptEmaDt = 0.020;
    s->adaptLag = 0.025;
    s->adaptDispTime = 0.0;
    s->adaptLastWritten = 1;
    s->adaptPrevWritten = 0;
    s->adaptivePaceMode = MADEIRA_FG_PACE_OFF;
    pthread_mutex_unlock(&s->adaptMu);
    if (outS0) *outS0 = 0;
    if (outS1) *outS1 = 1;
    return s;
}}

int main(void) {{ @autoreleasepool {{
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    assert(dev);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    assert(q);
    const NSUInteger W = 128, H = 128;

    // 1. Default maxDispInFlight == 2: pipeline 2 CBs behind a stalled GPU event, gate 3rd.
    unsetenv("MADEIRA_FRAMEGEN_DISP_INFLIGHT");
    SchedLayer *layer = makeSchedLayer(dev, W, H);
    double baseT = CACurrentMediaTime() + 100.0;
    MadeiraFGState *s = setupAdaptivePair(q, layer, baseT, NULL, NULL);
    assert(s->maxDispInFlight == 2);

    id<MTLSharedEvent> gpuGate = [dev newSharedEvent];
    id<MTLCommandBuffer> stallCb = [s->displayQueue commandBuffer];
    [stallCb encodeWaitForEvent:gpuGate value:1];
    [stallCb commit];

    uint64_t hudPres0 = atomic_load(&g_hud_fg_presented);
    uint64_t hudGen0 = atomic_load(&g_hud_fg_generated);
    // Tick 0 (t=0.30) -> dispGpuInFlight becomes 1, zero DropIF.
    scheduleAdaptiveTick(s, baseT + 0.30 * 0.020 + 0.025);
    dispatch_sync(s->presentQueue, ^{{}});
    assert(atomic_load(&s->dispGpuInFlight) == 1);
    assert(atomic_load(&s->dispDropInFlight) == 0);
    // Tick 1 (t=0.60) while Tick 0 is STILL in flight on GPU -> accepted (dispGpuInFlight == 2)!
    scheduleAdaptiveTick(s, baseT + 0.60 * 0.020 + 0.025);
    dispatch_sync(s->presentQueue, ^{{}});
    assert(atomic_load(&s->dispGpuInFlight) == 2);
    assert(atomic_load(&s->dispDropInFlight) == 0);
    // Tick 2 (t=0.85) while dispGpuInFlight == 2 -> gated cleanly!
    scheduleAdaptiveTick(s, baseT + 0.85 * 0.020 + 0.025);
    assert(atomic_load(&s->dispDropInFlight) == 1);
    assert(atomic_load(&s->dispGpuInFlight) == 2);

    // Unblock GPU gate -> both pipelined CBs retire cleanly, zero leaked readers!
    gpuGate.signaledValue = 1;
    drainQueue(s->displayQueue);
    assert(atomic_load(&s->dispGpuInFlight) == 0);
    assert(atomic_load(&s->realPresented) == 2);
    assert(atomic_load(&g_hud_fg_presented) == hudPres0 + 2);
    assert(atomic_load(&g_hud_fg_generated) == hudGen0 + 2);
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
    pthread_mutex_unlock(&s->adaptMu);
    printf("disp-sched GPU test 1 (2-CB pipelining behind stalled GPU + 3rd gated + clean retire) PASS\\n");

    // 2. MADEIRA_FRAMEGEN_DISP_INFLIGHT=1 override restores 1-CB gate.
    setenv("MADEIRA_FRAMEGEN_DISP_INFLIGHT", "1", 1);
    s = setupAdaptivePair(q, layer, baseT + 50.0, NULL, NULL);
    assert(s->maxDispInFlight == 1);
    gpuGate = [dev newSharedEvent];
    stallCb = [s->displayQueue commandBuffer];
    [stallCb encodeWaitForEvent:gpuGate value:1];
    [stallCb commit];
    scheduleAdaptiveTick(s, baseT + 50.0 + 0.30 * 0.020 + 0.025);
    dispatch_sync(s->presentQueue, ^{{}});
    assert(atomic_load(&s->dispGpuInFlight) == 1);
    scheduleAdaptiveTick(s, baseT + 50.0 + 0.60 * 0.020 + 0.025);
    assert(atomic_load(&s->dispDropInFlight) == 1);
    gpuGate.signaledValue = 1;
    drainQueue(s->displayQueue);
    unsetenv("MADEIRA_FRAMEGEN_DISP_INFLIGHT");
    printf("disp-sched GPU test 2 (MADEIRA_FRAMEGEN_DISP_INFLIGHT=1 override) PASS\\n");

    // 3. Blocking realNextDrawable: zero slotReaders pinned during wait + WAIT_REFRESH + fresh re-sample!
    SchedLayer *blockLayer = makeSchedLayer(dev, W, H);
    double bBase = CACurrentMediaTime() + 200.0;
    s = setupAdaptivePair(q, blockLayer, bBase, NULL, NULL);
    blockLayer.enteredSem = dispatch_semaphore_create(0);
    blockLayer.blockSem = dispatch_semaphore_create(0);

    double t0 = bBase + 0.20 * 0.020 + 0.025; // disp_t = bBase + 0.004
    double t1 = t0 + 0.00833;                 // next 120 Hz tick (+8.33 ms -> disp_t = bBase + 0.01233)
    scheduleAdaptiveTick(s, t0);
    assert(dispatch_semaphore_wait(blockLayer.enteredSem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    // While blocked inside realNextDrawable: ZERO slotReaders pinned, in_next_drawable == 1!
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
    pthread_mutex_unlock(&s->adaptMu);
    pthread_mutex_lock(&s->tickMu);
    assert(s->tickSched.in_next_drawable == 1 && s->tickSched.running == 1);
    pthread_mutex_unlock(&s->tickMu);
    // Next 120 Hz tick arrives during wait -> updates last_tick_ts, does NOT queue redundant waiter.
    scheduleAdaptiveTick(s, t1);
    assert(atomic_load(&s->dispDropBusy) == 1);
    usleep(6000); // > 2 ms real wait
    dispatch_semaphore_signal(blockLayer.blockSem);
    dispatch_sync(s->presentQueue, ^{{}});
    drainQueue(s->displayQueue);
    assert(atomic_load(&s->dispResampled) == 1);
    assert(atomic_load(&s->realPresented) == 1);
    assert(!atomic_load(&s->tickInFlight));
    pthread_mutex_lock(&s->adaptMu);
    // adaptDispTime must reflect fresh t1 (bBase + 0.01233), NOT stale t0 (bBase + 0.004)!
    assert(fabs(s->adaptDispTime - (bBase + 0.004 + 0.00833)) < 0.001);
    for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
    pthread_mutex_unlock(&s->adaptMu);
    blockLayer.enteredSem = nil;
    blockLayer.blockSem = nil;
    printf("disp-sched GPU test 3 (blocking realNextDrawable: 0 pinned readers + fresh re-sample) PASS\\n");

    // 4. Held-frame skip in Optical Flow mode does NOT call realNextDrawable!
    renderAdaptiveTick(s, bBase + 0.98 * 0.020 + 0.025);
    drainQueue(s->displayQueue);
    NSUInteger acqBefore = blockLayer.acquireCount;
    uint64_t skipBefore = atomic_load(&s->dispSkipped);
    renderAdaptiveTick(s, bBase + 0.99 * 0.020 + 0.025);
    assert(blockLayer.acquireCount == acqBefore);
    assert(atomic_load(&s->dispSkipped) == skipBefore + 1);
    printf("disp-sched GPU test 4 (held-frame peek skips before realNextDrawable) PASS\\n");

    // 5. Encoding-boundary coalescing: tick arriving after realNextDrawable returns
    //    (in_next_drawable == 0, running == 1) queues into pending slot with 0 DropBusy
    //    and runs immediately after the active tick commits!
    double cBase = CACurrentMediaTime() + 300.0;
    s = setupAdaptivePair(q, layer, cBase, NULL, NULL);
    dispatch_semaphore_t encGate = dispatch_semaphore_create(0);
    dispatch_semaphore_t encStarted = dispatch_semaphore_create(0);
    dispatch_async(s->presentQueue, ^{{
        dispatch_semaphore_signal(encStarted);
        dispatch_semaphore_wait(encGate, DISPATCH_TIME_FOREVER);
    }});
    assert(dispatch_semaphore_wait(encStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    scheduleAdaptiveTick(s, cBase + 0.30 * 0.020 + 0.025);
    // presentQueue is paused before Tick 0 enters realNextDrawable -> in_next_drawable == 0, running == 1.
    scheduleAdaptiveTick(s, cBase + 0.70 * 0.020 + 0.025);
    assert(atomic_load(&s->dispDropBusy) == 0);
    dispatch_semaphore_signal(encGate);
    dispatch_sync(s->presentQueue, ^{{}});
    drainQueue(s->displayQueue);
    assert(atomic_load(&s->realPresented) == 2);
    assert(atomic_load(&s->dispDropBusy) == 0);
    assert(atomic_load(&s->dispDropInFlight) == 0);
    assert(!atomic_load(&s->tickInFlight));
    pthread_mutex_lock(&s->adaptMu);
    for (int i = 0; i < kAdaptiveSlots; i++) assert(s->slotReaders[i] == 0);
    pthread_mutex_unlock(&s->adaptMu);
    printf("disp-sched GPU test 5 (encoding-boundary coalescing: 2 ticks, 0 DropBusy) PASS\\n");

    // 6. sRGB drawable direct blit uses matching pixelFormat view (clean under MTL_DEBUG_LAYER=1).
    SchedLayer *srgbLayer = [SchedLayer layer];
    srgbLayer.device = dev;
    srgbLayer.framebufferOnly = NO;
    srgbLayer.drawableSize = CGSizeMake(W, H);
    srgbLayer.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    srgbLayer.pool = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {{
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                      width:W height:H mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        SchedDrawable *d = [SchedDrawable new];
        d.texture = [dev newTextureWithDescriptor:td];
        d.layer = srgbLayer;
        d.drawableID = (NSUInteger)(i + 1);
        [srgbLayer.pool addObject:d];
    }}
    double sBase = CACurrentMediaTime() + 400.0;
    s = setupAdaptivePair(q, srgbLayer, sBase, NULL, NULL);
    renderAdaptiveTick(s, sBase + 0.98 * 0.020 + 0.025);
    drainQueue(s->displayQueue);
    assert(atomic_load(&s->realPresented) == 1);
    printf("disp-sched GPU test 6 (sRGB drawable blit view MTL_DEBUG_LAYER=1 clean) PASS\\n");

    // Uncapped disarms the old display state immediately and resuming
    // cannot make a previously encoded frame eligible for presentation.
    unsigned staleEpoch = s->epoch;
    madeira_fg_set_vsync_mode(2);
    assert(!g_fg && staleEpoch != atomic_load(&g_epoch));
    assert(!commitDisplay(s, [q commandBuffer], (id)srgbLayer.pool[0], 0));
    madeira_fg_set_vsync_mode(0);
    assert(!commitDisplay(s, [q commandBuffer], (id)srgbLayer.pool[0], 0));

    madeira_fg_reset_session();
    return 0;
}} }}
''')
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            disp_sched_gpu, ROOT / "app/Madeira/Winios/MadeiraFSR1.m",
            "-framework", "Foundation", "-framework", "Metal", "-framework", "MetalFX",
            "-framework", "QuartzCore", "-framework", "VideoToolbox", "-framework", "CoreVideo",
            "-o", tmp / "disp-sched-gpu")
        print("+", "MTL_DEBUG_LAYER=1", tmp / "disp-sched-gpu", flush=True)
        subprocess.run([str(tmp / "disp-sched-gpu")], env=dict(ENV, MTL_DEBUG_LAYER="1"), check=True)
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
        dxmt_archive = ROOT / "build/dxmt-ios/libdxmt_combined.a"
        if not dxmt_archive.exists():
            common_dir = Path(subprocess.check_output(
                ["git", "-C", str(ROOT), "rev-parse", "--git-common-dir"], text=True).strip())
            if not common_dir.is_absolute():
                common_dir = (ROOT / common_dir).resolve()
            candidate = common_dir.parent / "build/dxmt-ios/libdxmt_combined.a"
            if candidate.exists():
                dxmt_archive = candidate
        symbols = subprocess.check_output(["xcrun", "nm", "-u", str(dxmt_archive)], env=ENV, text=True)
        for hook in ("enabled", "layer_props", "present"):
            assert "_madeira_fg_hook_" + hook in symbols
        assert "_madeira_fg_should_skip_deferred_present_pass" in symbols
    assert not subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"], text=True)
    print("PASS: exact 14 production shaders, iOS ARC, native Metal GPU + ANE VT (Modes 3 & 4 + BT.709 sRGB/non-sRGB, 960x540 ANE cap, 1-pass AI present, async Mode 4 midpoint), high-FPS hysteresis, pacer, patch stack, archive hooks")


if __name__ == "__main__":
    main()
