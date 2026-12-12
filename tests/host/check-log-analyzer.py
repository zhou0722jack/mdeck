#!/usr/bin/env python3
"""Host verification for app/Madeira/LogAnalyzer.swift.

Checks:
1. Xcode project membership and Diagnostics UI entry points (Deck + Classic + Settings).
2. Six-language Localizable.xcstrings completeness, format specifier parity, and xcstringstool compile.
3. iOS SwiftUI/UIKit typecheck against iphoneos SDK (arm64-apple-ios18.0).
4. Native macOS execution of the real LogAnalyzer + LogSummary streaming parser across
   edge-case sessions (empty, healthy Build 122 adaptive FG, thermal/memory/hitch/readback,
   inferred thermal drift vs draw-complexity false-positive guard, CPU-bound + hard-error +
   emulation storm + crash, swapchain counter reset, and multi-MB chunk boundary streaming).
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
PBX = ROOT / "app/Madeira.xcodeproj/project.pbxproj"
XCSTRINGS = APP / "Localizable.xcstrings"

# 1. Project & Diagnostics entry points
pbx = PBX.read_text(encoding="utf-8")
assert pbx.count("/* LogAnalyzer.swift in Sources */") == 2, "LogAnalyzer.swift missing from PBXSourcesBuildPhase"
assert pbx.count("/* LogAnalyzer.swift */") == 3, "LogAnalyzer.swift missing from PBXFileReference/group"

lib = (APP / "Library.swift").read_text(encoding="utf-8")
assert lib.count("LogAnalyzerLink()") == 2, f"Expected 2 LogAnalyzerLink() calls in Library.swift, got {lib.count('LogAnalyzerLink()')}"
settings = (APP / "SettingsPages.swift").read_text(encoding="utf-8")
assert settings.count("LogAnalyzerLink()") == 1, "Expected 1 LogAnalyzerLink() call in SettingsPages.swift"
print("PASS: project.pbxproj and all 3 Diagnostics views wire LogAnalyzerLink()")

# 2. Localization completeness & format specifier check
analyzer_src = (APP / "LogAnalyzer.swift").read_text(encoding="utf-8")
catalog = json.loads(XCSTRINGS.read_text(encoding="utf-8"))["strings"]
lit = r'"((?:[^"\\]|\\.)*)"'
keys = set()
for m in re.finditer(r'\bL(?:F)?\(\s*' + lit, analyzer_src):
    keys.add(json.loads('"' + m.group(1) + '"'))
for m in re.finditer(r'\b(?:Text|Button|Label|Section|Picker|navigationTitle|LabeledContent)\(\s*' + lit, analyzer_src):
    if r'\(' not in m.group(1):
        keys.add(json.loads('"' + m.group(1) + '"'))

langs = ["de", "es", "ko", "pt-BR", "ru", "zh-Hans"]
fmt_re = re.compile(r'%(?:(\d+)\$)?[-+#0]*(?:\d+|\*)?(?:\.\d+)?(ll|hh|[hlzjtL])?([@diuoxXfFeEgGaAcsp])')


def fmt_args(s):
    return [(int(m[1]) if m[1] else None, (m[2] or "") + m[3])
            for m in fmt_re.finditer(s.replace("%%", ""))]


for key in sorted(keys):
    assert key in catalog, f"Missing Localizable.xcstrings key: {key!r}"
    locs = catalog[key].get("localizations", {})
    orig = fmt_args(key)
    for lang in langs:
        unit = locs.get(lang, {}).get("stringUnit", {})
        assert unit.get("state") == "translated" and unit.get("value"), f"Missing {lang} translation for {key!r}"
        loc = fmt_args(unit["value"])
        if any(p is not None for p, _ in loc):
            assert all(p is not None for p, _ in loc), (key, lang, unit["value"])
            for p, kind in loc:
                assert 0 < p <= len(orig) and kind == orig[p - 1][1], (key, lang, unit["value"])
        else:
            assert [k for _, k in loc] == [k for _, k in orig], (key, lang, unit["value"])
print(f"PASS: all {len(keys)} LogAnalyzer UI/report keys translated across 6 languages with valid format specifiers")

if sys.platform != "darwin":
    print("SKIP: Xcode / Swift checks require macOS")
    sys.exit(0)

env = dict(os.environ)
if Path("/Applications/Xcode-beta.app/Contents/Developer").exists() and "DEVELOPER_DIR" not in env:
    env["DEVELOPER_DIR"] = "/Applications/Xcode-beta.app/Contents/Developer"

STUB_SWIFT = """import Foundation
enum MadeiraDock {
    struct Report {
        let fields: [String: String]
        var failure: String? {
            if let r = fields["probe-result"], r != "0" { return "probe failed (\\(r))" }
            return nil
        }
        static func launchRefusal(_ error: Int, waited: Bool) -> String {
            "Steam refused launch (\\(error))"
        }
    }
}
"""

HARNESS_SWIFT = r"""import Foundation

func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct LogAnalyzerHostCheck {
    static func main() {
        let args = CommandLine.arguments
        if args.count >= 3 && args[1] == "--dump" {
            let url = URL(fileURLWithPath: args[2])
            guard let rep = LogAnalyzer.analyze(fileAt: url) else {
                fputs("Could not read \(url.path)\n", stderr)
                exit(2)
            }
            print(rep.exportText)
            return
        }

        // Case 1: Empty / non-session log
        let empty = LogAnalyzer.analyze(lines: [
            "[12:00:00.000] [INFO] [build] v0.2.0 (123)",
            "[12:00:00.010] [INFO] [device] model=iPad16,3 idiom=pad os=iPadOS Version 27.3 ram=7455MB available=8153MB cores=9",
        ])
        expect(empty.grade == .noSession, "empty log should be .noSession")
        expect(empty.buildVersion == "v0.2.0 (123)", "build version parsed")
        expect(empty.deviceModel == "iPad16,3" && empty.deviceRAMMB == 7455 && empty.deviceCores == 9, "device parsed")

        // Case 2: Healthy Build 122 session with adaptive FrameGen
        var healthyLines = [
            "[19:20:28.986] [INFO] [build] v0.2.0 (122)",
            "[19:20:28.987] [INFO] [device] model=iPad16,3 idiom=pad os=iPadOS Version 27.3 ram=7455MB available=8153MB cores=9",
            "[19:20:28.988] [INFO] [device] settings: low-power=0 thermal=nominal screen=1668x2420@2x max-fps=120",
            "[19:20:43.293] [INFO] [display-shape] resolution=1280x720 mode=fit",
            "[19:20:43.299] [INFO] Spatial upscaling: 1.5x via metalfx-upscale (backend=metalfx)",
            "[19:20:43.500] [INFO] [thermal] session start: nominal (low-power=0)",
            "[WineProc] Target exe: C:\\Games\\Nier\\NieRAutomata.exe (bundle=foo)",
            "[fsr1] scaler ready (metalfx): 1280x720 -> 1920x1080 (fmt 70->80)",
            "[footprint] rev=ml358 phys=3100 MB (peak 3250) internal=1900 MB compressed=420 MB external=350 MB reusable=12 MB",
            "[promote] link ran 1198 ticks in 10.0 s = 119.8 Hz (mean 8.3 ms, longest gap 14.2 ms, target 8 ms)",
            "[framegen] 1 real / 2 frames (shown=1 clamp=0 drop=0 offscreen=1 scenecut=0 nodraw=0), dt=15.5 ms lag=19.0 ms wait=0.0 ms gpu=6.2 ms step=8 panel=120Hz adaptive=1 in=1280x720 out=1920x1080 deferred_up=1 zerocopy=0 hi_bypass=0 dskip=0 dgpu=0.6 ms pskip=0 hz=120 thermal=nominal pace=0",
            "[framegen] 601 real / 602 frames (shown=1195 clamp=2 drop=0 offscreen=601 scenecut=0 nodraw=0), dt=16.0 ms lag=20.4 ms wait=0.1 ms gpu=6.8 ms step=8 panel=120Hz adaptive=1 in=1280x720 out=1920x1080 deferred_up=1 zerocopy=0 hi_bypass=10 dskip=100 dgpu=0.7 ms pskip=0 hz=120 thermal=nominal pace=0",
        ]
        for _ in 0..<8 {
            healthyLines.append("err:   [gpu-perf] ml1254 64 frames in 1020 ms (62.7 fps): GPU busy 580 ms = 57% (9.1 ms/frame), 2.0 cmdbufs/frame | readback Map waits 0.00/frame, 0.0 ms/frame | draws/frame 1450,")
        }
        let healthy = LogAnalyzer.analyze(lines: healthyLines)
        expect(healthy.grade == .healthy, "healthy session should be .healthy, got \(healthy.grade)")
        expect(healthy.gameName == "NieRAutomata.exe", "game name extracted")
        expect(healthy.thermal.peakState == .nominal, "peak thermal nominal")
        expect(healthy.frameGen?.mode == .adaptive, "adaptive mode")
        expect(healthy.frameGen?.lastPaceEnabled == false, "pace=0 parsed")
        if let mult = healthy.frameGen?.effectiveMultiplier {
            expect(abs(mult - 1.99) < 0.05, "expected ~1.99x multiplier, got \(mult)")
        } else {
            expect(false, "missing effectiveMultiplier")
        }
        expect(healthy.findings.contains(where: { $0.id == "perf-good" }), "perf-good finding")
        expect(healthy.findings.contains(where: { $0.id == "framegen-healthy" }), "framegen-healthy finding")
        expect(healthy.findings.contains(where: { $0.id == "thermal-ok" }), "thermal-ok finding")

        // Case 3: Serious thermal + low-power + critical memory + lookup cache + promote hitch + readback wait
        var hotLines = [
            "[14:00:00.000] [INFO] [device] model=iPad16,3 ram=7455MB available=8153MB cores=9",
            "[14:00:01.000] [INFO] [thermal] session start: nominal (low-power=0)",
            "[14:05:12.100] [INFO] [thermal] nominal -> serious (low-power=1, via=notify)",
            "[14:05:13.000] [INFO] [thermal-cap] serious: mode 0 -> 40 FPS cap",
            "[footprint] rev=ml358 phys=5920 MB (peak 5980) internal=3100 MB compressed=2350 MB external=520 MB",
            "E 90 [lookup-cache] ml606 mode=l1-only alloc=8MB live=61 cumulative=70 fleet_live=488MB",
            "[14:06:00.000] [INFO] [promote] link ran 1110 ticks in 10.0 s = 111.0 Hz (mean 9.0 ms, longest gap 369.2 ms, target 8 ms)",
            "[game-stall] presents stalled at 1200 for 4.3 s",
            "[framegen] 600 real / 601 frames (shown=1100 clamp=10 drop=3 offscreen=600 scenecut=0 nodraw=0), dt=24.0 ms lag=28.0 ms wait=7.5 ms gpu=14.0 ms panel=120Hz adaptive=1 in=1280x720 out=1920x1080 deferred_up=1 hi_bypass=0 dskip=100 dgpu=0.9 ms pskip=45 hz=120 thermal=serious pace=1",
        ]
        for _ in 0..<8 {
            hotLines.append("err:   [gpu-perf] ml1254 64 frames in 1600 ms (40.0 fps): GPU busy 1440 ms = 90% (22.5 ms/frame), 2.0 cmdbufs/frame | readback Map waits 1.20/frame, 3.8 ms/frame | draws/frame 2200,")
        }
        let hot = LogAnalyzer.analyze(lines: hotLines)
        expect(hot.grade == .critical, "hot+oom session should be .critical")
        expect(hot.thermal.peakState == .serious && hot.thermal.thermalCapTriggered && hot.thermal.lowPowerEverOn, "thermal flags")
        expect(hot.frameGen?.paceEverEnabled == true && hot.frameGen?.lastPaceEnabled == true, "pace=1 parsed")
        expect(hot.memory.peakPhysMB == 5980 && hot.memory.peakCompressedMB == 2350 && hot.memory.lookupCachePeakMB == 488, "memory parsed")
        expect(abs(hot.anomalies.maxPromoteGapMs - 369.2) < 0.01 && hot.anomalies.promoteGapsOver100ms == 1, "promote hitch parsed")
        expect(hot.anomalies.gameStallCount == 1 && abs(hot.anomalies.maxGameStallSec - 4.3) < 0.01, "game stall parsed")
        for expectedId in ["thermal-serious", "low-power-mode", "memory-critical", "gpu-bound", "readback-wait", "framegen-pressure", "promote-hitch", "game-stall"] {
            expect(hot.findings.contains(where: { $0.id == expectedId }), "missing finding \(expectedId)")
        }

        // Case 4a: Inferred thermal slowdown (constant draws, GPU ms doubles)
        var driftLines: [String] = []
        for i in 0..<16 {
            let gpuMs = i < 4 ? 6.0 : (i >= 12 ? 14.0 : 9.0)
            let fps = i < 4 ? 85.0 : (i >= 12 ? 50.0 : 70.0)
            driftLines.append(String(format: "err:   [gpu-perf] ml1254 64 frames in 900 ms (%.1f fps): GPU busy 600 ms = 65%% (%.1f ms/frame), 2.0 cmdbufs/frame | readback Map waits 0.00/frame, 0.0 ms/frame | draws/frame 1400,", fps, gpuMs))
        }
        let drift = LogAnalyzer.analyze(lines: driftLines)
        expect(drift.performance?.inferredThermalSlowdown == true, "inferred thermal slowdown should trigger")
        expect(drift.findings.contains(where: { $0.id == "thermal-inferred" }), "thermal-inferred finding")

        // Case 4b: Scene complexity jump (draws 3x higher, ms/kDraws flat) must NOT falsely flag thermal slowdown
        var sceneJumpLines: [String] = []
        for i in 0..<16 {
            let draws = i < 4 ? 600 : (i >= 12 ? 2400 : 1200)
            let gpuMs = i < 4 ? 4.0 : (i >= 12 ? 16.0 : 8.0)
            sceneJumpLines.append(String(format: "err:   [gpu-perf] ml1254 64 frames in 900 ms (65.0 fps): GPU busy 500 ms = 60%% (%.1f ms/frame), 2.0 cmdbufs/frame | readback Map waits 0.00/frame, 0.0 ms/frame | draws/frame %d,", gpuMs, draws))
        }
        let sceneJump = LogAnalyzer.analyze(lines: sceneJumpLines)
        expect(sceneJump.performance?.inferredThermalSlowdown == false, "draw-complexity jump must NOT trigger inferred thermal slowdown")

        // Case 5: CPU-bound + emulation storm + hard error (with nested quotes) + crash + JIT exhaustion + 2D light fallback
        var cpuLines = [
            "00a8:err:unwind:RtlVirtualUnwind2 [VU2_RATE] n=150000 pc=00000070EF522CB8 caller=00000001551DDA98",
            "0118:err:unwind:RtlVirtualUnwind2 [VU2_RATE] n=80000 pc=00000070F82538CC caller=0000000151081A98",
            "[fault-class] ml678 ==== 600000 emulated stores so far ====",
            "D 2D0 [smc] ml1055 11000 self-modifying writes handled so far (lines sampled 1 in 1000)",
            "[rtcs-cap] madeira-bcd v1: 16 '[rtcs] pre' lines left out since the last note (4074 seen, 3876 left out)",
            "[mach_exc] UNALIGNED-BACKPATCH #10900 pc=0x128f13818 insn=0x5940c023",
            "[hard-error] status=0x50000018 param0=\"Error at hooking API \"NtProtectVirtualMemory\"|Dumping first 32 bytes\"",
            "[hard-error] status=0x50000018 param1=\"UnityPlayer.dll\"",
            "[jit-pool] EXHAUSTED want=0x200000 used=0x1ff00000/0x20000000",
            "wine: Unhandled page fault on write access to 00000000 at address 00B57AA9 (thread 0108), starting debugger...",
        ]
        for _ in 0..<6 {
            cpuLines.append("err:   [gpu-perf] ml1254 64 frames in 1600 ms (40.0 fps): GPU busy 400 ms = 25% (6.2 ms/frame), 2.0 cmdbufs/frame | readback Map waits 0.00/frame, 0.0 ms/frame | draws/frame 120,")
        }
        let cpu = LogAnalyzer.analyze(lines: cpuLines)
        expect(cpu.performance?.usedLightFallback == true, "light 2D fallback should activate")
        expect(cpu.anomalies.vu2TotalSum == 230_000 && cpu.anomalies.vu2Threads == 2, "VU2 per-thread sum")
        expect(cpu.anomalies.emulatedStoresMax == 600_000 && cpu.anomalies.smcWritesMax == 11_000, "fault-class + smc")
        expect(cpu.anomalies.rtcsSeenMax == 4074 && cpu.anomalies.unalignedBackpatchMax == 10900, "rtcs + backpatch")
        expect(cpu.anomalies.hardErrors.count == 1 && cpu.anomalies.hardErrors[0].module == "UnityPlayer.dll", "hard-error module merged")
        expect(cpu.anomalies.hardErrors[0].message.contains("NtProtectVirtualMemory"), "nested quotes preserved in hard-error")
        expect(cpu.findings.contains(where: { $0.id == "cpu-bound" }), "cpu-bound finding")
        expect(cpu.findings.contains(where: { $0.id == "emu-storm" }), "emu-storm finding")
        expect(cpu.findings.contains(where: { $0.id == "hard-error" }), "hard-error finding")
        expect(cpu.findings.contains(where: { $0.id == "crash" }), "crash finding")
        expect(cpu.findings.contains(where: { $0.id == "jit-pool-exhausted" }), "jit-pool-exhausted finding")

        // Case 6: FrameGen swapchain counter reset mid-log
        let resetLines = [
            "[framegen] 1200 real / 1201 frames (shown=2400 clamp=4 drop=0 offscreen=1200 scenecut=0 nodraw=0), dt=16.0 ms lag=20.0 ms wait=0.0 ms gpu=7.0 ms panel=120Hz adaptive=1 hi_bypass=0 dskip=0 dgpu=0.6 ms pskip=0 hz=120 thermal=nominal pace=0",
            "[framegen] 600 real / 601 frames (shown=1200 clamp=2 drop=0 offscreen=600 scenecut=0 nodraw=0), dt=16.0 ms lag=20.0 ms wait=0.0 ms gpu=7.0 ms panel=120Hz adaptive=1 hi_bypass=0 dskip=0 dgpu=0.6 ms pskip=0 hz=120 thermal=nominal pace=0",
        ]
        let fgReset = LogAnalyzer.analyze(lines: resetLines)
        expect(fgReset.frameGen?.totalReal == 1800 && fgReset.frameGen?.totalShown == 3600 && fgReset.frameGen?.clamped == 6,
               "swapchain reset accumulation: real=\(fgReset.frameGen?.totalReal ?? 0) shown=\(fgReset.frameGen?.totalShown ?? 0)")

        // Case 7: Multi-MB streaming file boundary test (> 2.2 MB across 1 MB chunks)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-stream-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tmp) }
        var big = "[10:00:00.000] [INFO] [build] v0.2.0 (123)\n"
        let filler = String(repeating: "00ab:trace:d3d:noop_padding_line_for_chunk_boundary_check ", count: 2) + "\n"
        for i in 0..<22000 {
            big += filler
            if i == 11000 {
                big += "err:   [gpu-perf] ml1254 64 frames in 1000 ms (64.0 fps): GPU busy 500 ms = 50% (7.8 ms/frame), 2.0 cmdbufs/frame | readback Map waits 0.00/frame, 0.0 ms/frame | draws/frame 1200,\n"
            }
        }
        big += "[10:05:00.000] [INFO] [thermal] nominal -> fair (low-power=0, via=notify)\n"
        try! big.write(to: tmp, atomically: true, encoding: .utf8)
        guard let streamed = LogAnalyzer.analyze(fileAt: tmp) else {
            expect(false, "streaming analyze(fileAt:) returned nil")
            return
        }
        expect(streamed.fileSizeBytes > 2_000_000, "streamed file should exceed 2 MB")
        expect(streamed.lineCount == 22003, "expected 22003 lines, got \(streamed.lineCount)")
        expect(streamed.performance?.gameplayWindows == 1, "mid-file gpu-perf survived chunk boundary")
        expect(streamed.thermal.peakState == .fair, "end-of-file thermal survived chunk boundary")
        expect(streamed.exportText.contains("v0.2.0 (123)"), "exportText contains build")

        // Case 8: Helper crash (steamwebhelper.exe) should be .info, not .critical; boot-only thermal must not claim thermal-ok
        let helperCrashLines = [
            "[11:00:00.000] [INFO] [device] settings: low-power=0 thermal=nominal max-fps=120",
            "00a0:err:process:NtCreateUserProcess image=L\"C:\\\\steam\\\\steamwebhelper.exe\"",
            "[srv-own] new_thread tid=0200 pid=0190 requester=00a0",
            "wine: Unhandled page fault on read access to 00000010 at address 00007001 (thread 0200), starting debugger...",
        ]
        let helperReport = LogAnalyzer.analyze(lines: helperCrashLines)
        expect(helperReport.stability.crashes.isEmpty && helperReport.stability.helperCrashes.count == 1, "steamwebhelper crash classified as helper")
        expect(helperReport.findings.contains(where: { $0.id == "helper-crash" && $0.severity == .info }), "helper crash is info")
        expect(!helperReport.findings.contains(where: { $0.id == "thermal-ok" }), "boot-only thermal must not claim thermal-ok")
        expect(helperReport.grade == .healthy, "helper-only crash without other errors stays healthy, got \(helperReport.grade)")

        // Case 9: Smart Auto 120Hz (Build 129 Mode 5)
        let autoLines = [
            "[12:00:00.000] [INFO] [build] v0.2.0 (129)",
            "[framegen] 400 real / 401 frames (shown=790 clamp=1 drop=0 offscreen=400 scenecut=0 nodraw=0), dt=12.5 ms lag=16.0 ms wait=0.0 ms gpu=5.4 ms step=8 panel=120Hz adaptive=1 auto=1 sub=ai gpu_pct=86 sw=3 mfx_mid=120 in=1280x720 out=1920x1080 deferred_up=1 zerocopy=0 hi_bypass=0 dskip=0 dgpu=0.5 ms pskip=0 hz=120 thermal=nominal pace=0 vt_in=150 vt_mid=148 vt_fail=0 vt_ms=1.1",
        ]
        let autoReport = LogAnalyzer.analyze(lines: autoLines)
        expect(autoReport.frameGen?.mode == .auto, "auto=1 should parse as .auto, got \(String(describing: autoReport.frameGen?.mode))")
        expect(autoReport.frameGen?.mode.isAdaptive == true && autoReport.frameGen?.mode.isVT == true, "auto mode flags")

        // Case 10: Metal Hardware VRR (Build 130)
        let vrrLines = [
            "[12:10:00.000] [INFO] [build] v0.2.0 (130)",
            "[vrr] auto switch 100% -> 85% (gpu=82% thermal=nominal)",
            "[vrr] mode=1 rate=85% passes=1200 skipped=320 resolve_ms=0.14 gpu_pct=81 sw=1",
            "[vrr] auto switch 85% -> 75% (gpu=91% thermal=serious)",
            "[vrr] mode=1 rate=75% passes=2600 skipped=640 resolve_ms=0.15 gpu_pct=88 sw=2",
        ]
        let vrrReport = LogAnalyzer.analyze(lines: vrrLines)
        expect(vrrReport.vrr?.mode == .auto, "vrr mode=1 should parse as .auto")
        expect(vrrReport.vrr?.lastRatePct == 75 && vrrReport.vrr?.minRatePct == 75, "vrr rates parsed")
        expect(vrrReport.vrr?.totalPasses == 2600 && vrrReport.vrr?.totalSkipped == 640 && vrrReport.vrr?.switches == 2,
               "vrr counters parsed")
        expect(vrrReport.findings.contains(where: { $0.id == "vrr-active" }), "vrr-active finding emitted")
        expect(vrrReport.vrr?.topSkipReason == nil, "Build 130/131 VRR lines without skip_top stay nil")
        expect(vrrReport.exportText.contains("passes=2600 skipped=640 sw=2"), "vrr stats in exportText")

        // Case 11: Build 132 Metal Hardware VRR optional sleep=1 & skip_top=... telemetry
        let vrr132Lines = [
            "[12:15:00.000] [INFO] [build] v0.2.0 (132)",
            "[vrr] mode=1 rate=100% passes=0 skipped=1234 resolve_ms=0.00 gpu_pct=0 sw=0 sleep=1 skip_top=dp_store:1234",
            "[vrr] auto switch 100% -> 85% (gpu=84% thermal=nominal)",
            "[vrr] mode=1 rate=85% passes=900 skipped=1554 resolve_ms=0.18 gpu_pct=82 sw=1 skip_top=sdr_nodp:320",
        ]
        let vrr132Report = LogAnalyzer.analyze(lines: vrr132Lines)
        expect(vrr132Report.vrr?.mode == .auto && vrr132Report.vrr?.lastRatePct == 85 && vrr132Report.vrr?.minRatePct == 85,
               "Build 132 VRR rates parsed with sleep/skip_top suffixes")
        expect(vrr132Report.vrr?.totalPasses == 900 && vrr132Report.vrr?.totalSkipped == 1554 && vrr132Report.vrr?.switches == 1,
               "Build 132 VRR counters parsed")
        expect(vrr132Report.vrr?.topSkipReason == "sdr_nodp:320", "Build 132 skip_top parsed")
        if let avgR = vrr132Report.vrr?.avgResolveMs {
            expect(abs(avgR - 0.18) < 0.001, "sleeping 0-pass resolve_ms=0.00 must not dilute active avgResolveMs, got \(avgR)")
        } else {
            expect(false, "missing avgResolveMs")
        }
        expect(vrr132Report.exportText.contains("passes=900 skipped=1554 sw=1 skip_top=sdr_nodp:320"),
               "Build 132 exportText includes skip_top")

        let vrrSleepOnly = LogAnalyzer.analyze(lines: [
            "[vrr] mode=1 rate=100% passes=0 skipped=4500 resolve_ms=0.00 gpu_pct=0 sw=0 sleep=1 skip_top=dp_store:4500",
        ])
        expect(vrrSleepOnly.vrr?.totalPasses == 0 && vrrSleepOnly.vrr?.totalSkipped == 4500, "sleep-only VRR counters parsed")
        expect(vrrSleepOnly.vrr?.topSkipReason == "dp_store:4500", "sleep-only skip_top parsed")
        expect(vrrSleepOnly.vrr?.avgResolveMs == nil, "sleep-only 0-pass line leaves avgResolveMs nil")
        expect(!vrrSleepOnly.findings.contains(where: { $0.id == "vrr-active" }), "0-pass sleeping VRR must not emit vrr-active")

        let vrr133Report = LogAnalyzer.analyze(lines: [
            "[vrr] mode=3 rate=75% passes=24 skipped=10 resolve_ms=0.12 gpu_pct=0 sw=0 skip_top=load:1 gpu_raw=na gpu_valid=0 meter_reason=stale skip_dp_load=1 rt_fail=2",
            "[vrr-pass] sig=1 frame=1 count=24 reject=load reject_mask=load|dp_load WxH=1920x1080",
            "[vrr-frame] frame=1 passes=2 sequence=1:1@0,2:1@0",
        ])
        expect(vrr133Report.vrr?.mode == .performance && vrr133Report.vrr?.totalPasses == 24 &&
               vrr133Report.vrr?.totalSkipped == 10 && vrr133Report.vrr?.topSkipReason == "load:1",
               "Build 133 diagnostics coexist with the legacy VRR summary")

        print("PASS: all 12 LogAnalyzer streaming & diagnostic test suites passed")
    }
}
"""

with tempfile.TemporaryDirectory(prefix="madeira-log-analyzer-") as folder:
    temp = Path(folder)
    res_dir = temp / "res"
    res_dir.mkdir()
    # Compile string catalog to verify xcstringstool accepts all new entries
    subprocess.run(
        ["xcrun", "xcstringstool", "compile", str(XCSTRINGS), "--output-directory", str(res_dir)],
        env=env, check=True,
    )
    print("PASS: xcstringstool compiled Localizable.xcstrings cleanly")

    stub = temp / "Stub.swift"
    stub.write_text(STUB_SWIFT, encoding="utf-8")
    harness = temp / "Harness.swift"
    harness.write_text(HARNESS_SWIFT, encoding="utf-8")

    # 3. iOS SwiftUI + UIKit typecheck
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], env=env, text=True).strip()
    subprocess.run(
        [
            "xcrun", "swiftc", "-typecheck",
            "-sdk", sdk,
            "-target", "arm64-apple-ios18.0",
            str(APP / "LogAnalyzer.swift"),
            str(APP / "LogSummary.swift"),
            str(APP / "Localization.swift"),
            str(stub),
        ],
        env=env, check=True,
    )
    print("PASS: iOS SwiftUI/UIKit typecheck (arm64-apple-ios18.0)")

    # 4. Native macOS execution of LogAnalyzer + LogSummary
    binary = temp / "log-analyzer-check"
    subprocess.run(
        [
            "xcrun", "swiftc", "-parse-as-library",
            str(APP / "LogAnalyzer.swift"),
            str(APP / "LogSummary.swift"),
            str(APP / "Localization.swift"),
            str(stub),
            str(harness),
            "-o", str(binary),
        ],
        env=env, check=True,
    )
    subprocess.run([str(binary)], env=env, check=True)
