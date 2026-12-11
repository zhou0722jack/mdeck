#!/usr/bin/env python3
"""Build 131 redesigned in-game Performance HUD verification suite.

Verifies:
  1. Pure-C raw vs post-FG output FPS math (`madeira_fg_compute_hud_rates`).
  2. Real native Obj-C telemetry getters (`madeira_fsr_hud_resolution`,
     `madeira_fg_hud_stats`, `madeira_vrr_hud_status`) compiled on host with -Werror.
  3. Real Swift `OverlayStyle` (legacy zh-Hans normalization + one-time v2 field migration)
     and `PerformanceHUDFormat` (resolution/upscaler, dual FPS, FG engine, VRR state).
  4. `LibraryMetrics` source wiring + 6-language `Localizable.xcstrings` completeness.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
failures = []


def check(cond, msg):
    print(("PASS: " if cond else "FAIL: ") + msg)
    if not cond:
        failures.append(msg)


def extract_block(source: str, header: str) -> str:
    start = source.index(header)
    brace = source.index("{", start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


lib_src = (ROOT / "app/Madeira/Library.swift").read_text(encoding="utf-8")
bridge_src = (ROOT / "app/Madeira/Madeira-Bridging-Header.h").read_text(encoding="utf-8")
winios_src = (ROOT / "app/Madeira/Winios/Winios.m").read_text(encoding="utf-8")
strings_json = json.loads((ROOT / "app/Madeira/Localizable.xcstrings").read_text(encoding="utf-8"))

# 1. Source wiring checks
for sym in ("madeira_fg_hud_stats", "madeira_vrr_hud_status", "madeira_fsr_hud_resolution"):
    check(sym in bridge_src, f"Bridging header declares {sym}")
    check(sym in lib_src, f"Library.swift reads {sym}")
check("madeira_fsr_note_present_size" in winios_src, "Winios.m reports visible drawable size to MadeiraFSR1 HUD telemetry")
check("onChange(of: model.frameGenerationModeLive)" in lib_src
      and "onChange(of: model.vrrModeLive)" in lib_src,
      "LibraryMetrics refreshes immediately on live FrameGen/VRR mode toggles")
check("OverlayStyle.resolvedFields(entry.overlayFields, migrateV2: shouldMigrateHUD)" in lib_src,
      "LibraryModel.begin applies legacy key normalization and one-time v2 HUD field migration")

# 2. 6-language localization parity check
hud_keys = [
    "FPS (Raw & FG)", "Resolution & upscaling", "VRR status",
    "RAW → FG FPS", "FG METHOD", "FG", "RES", "NATIVE RES", "UPSCALED", "Native", "N/A",
    "MFX 2× · Bypass", "OptFlow 120Hz", "OptFlow · Bypass", "AI 2× · Bypass", "AI ANE · Bypass",
    "Auto · OptFlow", "Auto · Bypass", "Auto · Idle",
    "Auto · 100%", "Auto · 85%", "Auto · 75%", "Balanced · %d%%", "Perf · %d%%",
    "Grid", "One row", "Column", "Glass", "Dark", "Battery", "Cool", "Warm", "Hot",
]
langs = {"de", "es", "ko", "pt-BR", "ru", "zh-Hans"}
strings = strings_json["strings"]
for key in hud_keys:
    locs = set(strings.get(key, {}).get("localizations", {}).keys())
    check(langs <= locs, f"Localizable.xcstrings translates {key!r} into all 6 languages (missing: {sorted(langs - locs)})")

with tempfile.TemporaryDirectory(prefix="madeira-perf-hud-") as tmpdir:
    tmp = Path(tmpdir)

    # 3. Pure-C FPS math test
    c_src = tmp / "hud_rates.c"
    c_bin = tmp / "hud_rates"
    c_src.write_text(r'''
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include "MadeiraFrameGen.h"

static int near(double a, double b) { return fabs(a - b) < 1e-6; }

int main(void) {
    // FG off: raw == output == 60, generated == 0
    MadeiraFGHUDRates r0 = madeira_fg_compute_hud_rates(60, 0, 0, 0, 1.0);
    assert(near(r0.raw_fps, 60.0) && near(r0.output_fps, 60.0) && near(r0.generated_fps, 0.0));

    // Mode 1 / 3 2x steady-state: 60 raw -> 120 output (60 generated)
    MadeiraFGHUDRates r1 = madeira_fg_compute_hud_rates(60, 60, 120, 60, 1.0);
    assert(near(r1.raw_fps, 60.0) && near(r1.output_fps, 120.0) && near(r1.generated_fps, 60.0));

    // Mode 1 / 3 with 2 dropped real frames: honest 118 output FPS
    MadeiraFGHUDRates r2 = madeira_fg_compute_hud_rates(60, 60, 118, 60, 1.0);
    assert(near(r2.raw_fps, 60.0) && near(r2.output_fps, 118.0) && near(r2.generated_fps, 60.0));

    // Adaptive 120Hz: 47 raw -> 118 output (71 generated)
    MadeiraFGHUDRates r3 = madeira_fg_compute_hud_rates(47, 47, 118, 71, 1.0);
    assert(near(r3.raw_fps, 47.0) && near(r3.output_fps, 118.0) && near(r3.generated_fps, 71.0));

    // Live toggle halfway through interval: 30 direct + 60 FG = 90 output
    MadeiraFGHUDRates r4 = madeira_fg_compute_hud_rates(60, 30, 60, 30, 1.0);
    assert(near(r4.raw_fps, 60.0) && near(r4.output_fps, 90.0) && near(r4.generated_fps, 30.0));

    // Boundary race where hijacked > raw by 1: saturates cleanly, zero underflow
    MadeiraFGHUDRates r5 = madeira_fg_compute_hud_rates(30, 31, 60, 30, 1.0);
    assert(near(r5.raw_fps, 30.0) && near(r5.output_fps, 60.0) && near(r5.generated_fps, 30.0));

    // Invalid dt returns zeros
    MadeiraFGHUDRates r6 = madeira_fg_compute_hud_rates(60, 0, 0, 0, 0.0);
    assert(near(r6.raw_fps, 0.0) && near(r6.output_fps, 0.0) && near(r6.generated_fps, 0.0));
    MadeiraFGHUDRates r7 = madeira_fg_compute_hud_rates(60, 0, 0, 0, NAN);
    assert(near(r7.raw_fps, 0.0) && near(r7.output_fps, 0.0) && near(r7.generated_fps, 0.0));

    printf("PASS pure-C HUD FPS rate computation\n");
    return 0;
}
''', encoding="utf-8")
    subprocess.run(
        ["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-I", str(ROOT / "app/Madeira/Winios"), str(c_src), "-o", str(c_bin)],
        check=True,
    )
    res_c = subprocess.run([str(c_bin)], capture_output=True, text=True)
    check(res_c.returncode == 0, f"Pure-C HUD FPS math checks ({res_c.stdout.strip() or res_c.stderr.strip()})")

    # 4. Native Obj-C telemetry runtime test (MadeiraFSR1.m + MadeiraVRR.m + MadeiraFrameGen.m)
    m_src = tmp / "hud_native.m"
    m_bin = tmp / "hud_native"
    m_src.write_text(r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdio.h>
#include "MadeiraFSR1.h"
#include "MadeiraVRR.h"
#include "MadeiraFrameGen.h"

int main(void) {
    @autoreleasepool {
        // 1. Resolution telemetry (native present + reset)
        madeira_fsr_reset_session();
        uint32_t iw = 99, ih = 99, ow = 99, oh = 99;
        int backend = 99;
        assert(madeira_fsr_hud_resolution(&iw, &ih, &ow, &oh, &backend) == 0);
        assert(iw == 0 && ih == 0 && ow == 0 && oh == 0 && backend == 0);

        madeira_fsr_note_present_size(1280, 720);
        assert(madeira_fsr_hud_resolution(&iw, &ih, &ow, &oh, &backend) == 0);
        assert(iw == 1280 && ih == 720 && ow == 1280 && oh == 720 && backend == 0);

        // Tiny helper windows (<64px) are ignored
        madeira_fsr_note_present_size(16, 16);
        assert(madeira_fsr_hud_resolution(&iw, &ih, &ow, &oh, &backend) == 0);
        assert(iw == 1280 && ih == 720);

        madeira_fsr_reset_session();
        assert(madeira_fsr_hud_resolution(&iw, &ih, &ow, &oh, &backend) == 0);
        assert(iw == 0 && ih == 0);

        // 2. VRR HUD status across all 4 modes
        madeira_vrr_reset_session();
        MadeiraVRRHUDStatus vrr = {0};
        madeira_vrr_set_live_mode(0);
        madeira_vrr_hud_status(&vrr);
        assert(vrr.mode == MADEIRA_VRR_MODE_OFF && vrr.rate_pct == 100 && vrr.sleeping == 0);

        madeira_vrr_set_live_mode(2);
        madeira_vrr_hud_status(&vrr);
        assert(vrr.mode == MADEIRA_VRR_MODE_BALANCED && vrr.rate_pct == 85 && vrr.sleeping == 0);

        madeira_vrr_set_live_mode(3);
        madeira_vrr_hud_status(&vrr);
        assert(vrr.mode == MADEIRA_VRR_MODE_PERFORMANCE && vrr.rate_pct == 75 && vrr.sleeping == 0);

        madeira_vrr_set_live_mode(1);
        madeira_vrr_hud_status(&vrr);
        assert(vrr.mode == MADEIRA_VRR_MODE_AUTO && vrr.rate_pct == 100 && vrr.sleeping == 0);

        madeira_vrr_reset_session();

        // 3. FrameGen HUD stats across mode transitions
        madeira_fg_reset_session();
        MadeiraFGHUDStats fg = {0};
        madeira_fg_set_live_enabled(0);
        madeira_fg_hud_stats(&fg);
        assert(fg.requested_mode == 0 && fg.active_engine == MADEIRA_FG_ENGINE_OFF && fg.auto_submode == -1);
        assert(fg.hijacked_raw == 0 && fg.presented == 0 && fg.generated == 0);

        madeira_fg_set_live_enabled(5);
        madeira_fg_hud_stats(&fg);
        assert(fg.requested_mode == 5);

        madeira_fg_set_live_enabled(0);
        madeira_fg_hud_stats(&fg);
        assert(fg.requested_mode == 0 && fg.active_engine == MADEIRA_FG_ENGINE_OFF && fg.auto_submode == -1);

        printf("PASS native Obj-C HUD telemetry (FSR1 + VRR + FrameGen)\n");
    }
    return 0;
}
''', encoding="utf-8")
    subprocess.run(
        [
            "xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            "-I", str(ROOT / "app/Madeira/Winios"),
            str(ROOT / "app/Madeira/Winios/MadeiraFSR1.m"),
            str(ROOT / "app/Madeira/Winios/MadeiraVRR.m"),
            str(ROOT / "app/Madeira/Winios/MadeiraFrameGen.m"),
            str(m_src),
            "-framework", "Foundation",
            "-framework", "Metal",
            "-framework", "MetalFX",
            "-framework", "QuartzCore",
            "-framework", "VideoToolbox",
            "-framework", "CoreVideo",
            "-Wl,-U,_madeira_get_vsync_locked",
            "-o", str(m_bin),
        ],
        check=True,
    )
    res_m = subprocess.run([str(m_bin)], capture_output=True, text=True)
    check(res_m.returncode == 0, f"Native Obj-C HUD telemetry ({res_m.stdout.strip() or res_m.stderr.strip()})")

    # 5. Swift unit tests for OverlayStyle & PerformanceHUDFormat extracted from real Library.swift
    overlay_block = extract_block(lib_src, "enum OverlayStyle {")
    format_block = extract_block(lib_src, "enum PerformanceHUDFormat {")
    hud_translations = {
        field: strings[field]["localizations"]["zh-Hans"]["stringUnit"]["value"]
        for field in ("Frame time", "Frame graph", "JIT memory")
    }
    translations_file = tmp / "hud-zh-Hans.json"
    translations_file.write_text(json.dumps(hud_translations, ensure_ascii=False), encoding="utf-8")
    swift_src = tmp / "hud_format_test.swift"
    swift_src.write_text(
        """import Foundation
import SwiftUI
var translations: [String: String] = [:]
func L(_ s: String) -> String { translations[s] ?? s }
func LF(_ format: String, _ args: CVarArg...) -> String { String(format: format, arguments: args) }
""" + overlay_block + "\n" + format_block + r'''
var failed = 0
func expect(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS: " : "FAIL: ") + msg)
    if !cond { failed += 1 }
}

// OverlayStyle defaults & migration
expect(OverlayStyle.resolvedFields(nil) == OverlayStyle.defaultFields, "nil overlayFields uses Build 131 defaultFields")
expect(OverlayStyle.defaultFields.contains("FPS")
       && OverlayStyle.defaultFields.contains("Resolution")
       && OverlayStyle.defaultFields.contains("Frame generation")
       && OverlayStyle.defaultFields.contains("VRR"),
       "defaultFields enables all 4 Build 131 HUD pipeline fields")

let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let chinese = try JSONDecoder().decode([String: String].self, from: data)
for (language, table) in [("en", [:]), ("zh-Hans", chinese)] {
    translations = table
    for migrate in [false, true] {
        let resolved = { (saved: [String]?) in OverlayStyle.resolvedFields(saved, migrateV2: migrate) }
        let added = migrate ? ["Resolution", "Frame generation", "VRR"] : []
        let context = "\(language), migrate=\(migrate)"
        expect(resolved(nil) == OverlayStyle.defaultFields, "nil returns defaults: \(context)")
        expect(resolved([]) == added, "empty selection: \(context)")
        expect(resolved(["FPS"]) == ["FPS"] + added, "FPS-only selection: \(context)")
        let saved = ["RAM", "FPS", "帧耗时", "Frame time", L("Frame graph"), "帧耗时图表",
                     "JIT memory", "JIT 内存", "Future field", "Future field", "Battery"]
        let expected = ["RAM", "FPS"] + added + ["Frame time", "Frame graph", "JIT memory", "Future field", "Battery"]
        let result = resolved(saved)
        expect(result == expected, "ordered, deduplicated aliases and unknown fields: \(context)")
        expect(resolved(result) == expected, "repeated migration preserves selection: \(context)")
    }
}
translations = [:]

// Resolution formatting
let rEmpty = PerformanceHUDFormat.resolution(inW: 0, inH: 0, outW: 0, outH: 0, backendCode: 0)
expect(!rEmpty.hasSize && rEmpty.nativeText == "–" && rEmpty.outputText == "–", "empty resolution renders placeholder dashes")

let rNat = PerformanceHUDFormat.resolution(inW: 1280, inH: 720, outW: 1280, outH: 720, backendCode: 0)
expect(rNat.hasSize && !rNat.isUpscaled && rNat.nativeText == "1280×720" && rNat.outputText == "1280×720" && rNat.badgeText == "Native",
       "native 1:1 resolution formats as 1280x720 -> 1280x720 Native")

let rMfx = PerformanceHUDFormat.resolution(inW: 1280, inH: 720, outW: 1920, outH: 1080, backendCode: 1)
expect(rMfx.isUpscaled && rMfx.nativeText == "1280×720" && rMfx.outputText == "1920×1080" && rMfx.badgeText == "MetalFX 1.5×",
       "1.5x MetalFX upscale formats with scale factor")

let rFsr = PerformanceHUDFormat.resolution(inW: 960, inH: 540, outW: 1920, outH: 1080, backendCode: 2)
expect(rFsr.isUpscaled && rFsr.badgeText == "FSR 1 2×", "2x FSR 1 upscale formats with integer scale factor")

let rRcas = PerformanceHUDFormat.resolution(inW: 1280, inH: 720, outW: 1920, outH: 1080, backendCode: 3)
expect(rRcas.badgeText == "MFX+RCAS 1.5×", "MetalFX+RCAS backend name formats cleanly")

// Dual FPS formatting
let fOff = PerformanceHUDFormat.fps(raw: 59.8, output: 59.8, generated: 0, requestedMode: 0, activeEngine: 0)
expect(!fOff.showsDual && !fOff.isInterpolating && fOff.rawText == "60", "FG off shows single raw FPS")

let fGen = PerformanceHUDFormat.fps(raw: 58.2, output: 116.4, generated: 58.2, requestedMode: 5, activeEngine: 4)
expect(fGen.showsDual && fGen.isInterpolating && fGen.rawText == "58" && fGen.outputText == "116",
       "FG active shows dual raw -> output FPS")

let fBypass = PerformanceHUDFormat.fps(raw: 115.0, output: 115.0, generated: 0.0, requestedMode: 5, activeEngine: 5)
expect(fBypass.showsDual && !fBypass.isInterpolating && fBypass.rawText == "115" && fBypass.outputText == "115",
       "FG bypass keeps dual readout honest at 115 -> 115 without highlighting interpolation")

// FrameGen method formatting
expect(PerformanceHUDFormat.frameGen(requestedMode: 0, activeEngine: 0, autoSubmode: -1).label == "Off", "FG mode 0 -> Off")
expect(PerformanceHUDFormat.frameGen(requestedMode: 1, activeEngine: 1, autoSubmode: -1).label == "MetalFX 2×", "FG mode 1 -> MetalFX 2x")
expect(PerformanceHUDFormat.frameGen(requestedMode: 1, activeEngine: 5, autoSubmode: -1).label == "MFX 2× · Bypass", "FG mode 1 bypass")
expect(PerformanceHUDFormat.frameGen(requestedMode: 2, activeEngine: 2, autoSubmode: -1).label == "OptFlow 120Hz", "FG mode 2 -> OptFlow 120Hz")
expect(PerformanceHUDFormat.frameGen(requestedMode: 3, activeEngine: 3, autoSubmode: -1).label == "AI 2× ANE", "FG mode 3 -> AI 2x ANE")
expect(PerformanceHUDFormat.frameGen(requestedMode: 4, activeEngine: 4, autoSubmode: -1).label == "AI ANE 120Hz", "FG mode 4 -> AI ANE 120Hz")
expect(PerformanceHUDFormat.frameGen(requestedMode: 5, activeEngine: 1, autoSubmode: 0).label == "Auto · MFX 2×", "FG auto submode 0 -> Auto MFX")
expect(PerformanceHUDFormat.frameGen(requestedMode: 5, activeEngine: 2, autoSubmode: 1).label == "Auto · OptFlow", "FG auto submode 1 -> Auto OptFlow")
expect(PerformanceHUDFormat.frameGen(requestedMode: 5, activeEngine: 4, autoSubmode: 2).label == "Auto · AI ANE", "FG auto submode 2 -> Auto AI ANE")
expect(PerformanceHUDFormat.frameGen(requestedMode: 5, activeEngine: 5, autoSubmode: 3).label == "Auto · Bypass", "FG auto submode 3 -> Auto Bypass")

// VRR live state formatting
expect(PerformanceHUDFormat.vrr(mode: 0, ratePct: 100, sleeping: false, supported: false).label == "N/A", "VRR unsupported")
expect(PerformanceHUDFormat.vrr(mode: 0, ratePct: 100, sleeping: false, supported: true).label == "Off", "VRR off")
expect(PerformanceHUDFormat.vrr(mode: 1, ratePct: 100, sleeping: true, supported: true).label == "Auto · Idle", "VRR auto sleeping")
expect(PerformanceHUDFormat.vrr(mode: 1, ratePct: 100, sleeping: false, supported: true).label == "Auto · 100%", "VRR auto 100%")
expect(PerformanceHUDFormat.vrr(mode: 1, ratePct: 85, sleeping: false, supported: true).label == "Auto · 85%", "VRR auto 85%")
expect(PerformanceHUDFormat.vrr(mode: 1, ratePct: 75, sleeping: false, supported: true).label == "Auto · 75%", "VRR auto 75%")
expect(PerformanceHUDFormat.vrr(mode: 2, ratePct: 85, sleeping: false, supported: true).label == "Balanced · 85%", "VRR balanced 85%")
expect(PerformanceHUDFormat.vrr(mode: 3, ratePct: 75, sleeping: false, supported: true).label == "Perf · 75%", "VRR perf 75%")

exit(failed == 0 ? 0 : 1)
''',
        encoding="utf-8",
    )
    res_s = subprocess.run(["xcrun", "swift", str(swift_src), str(translations_file)], capture_output=True, text=True)
    if res_s.stdout:
        print(res_s.stdout.strip())
    if res_s.stderr:
        print(res_s.stderr.strip(), file=sys.stderr)
    check(res_s.returncode == 0, "Swift OverlayStyle + PerformanceHUDFormat unit tests")

print("check-perf-hud: " + ("PASS" if not failures else f"{len(failures)} FAILED"))
sys.exit(0 if not failures else 1)
