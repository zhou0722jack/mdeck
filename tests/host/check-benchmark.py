#!/usr/bin/env python3
"""Host verification for the Build 128 performance benchmark.

1. tools/mdeck-bench/build.sh builds MDeckBench.exe with -Wall -Wextra -Werror; the
   result is a plain x86-64 PE32+ GUI executable (no Wine builtin marker), identical
   (SHA-256) to app/Madeira/MDeckBench.exe, importing only system DLLs
   (KERNEL32, USER32, GDI32, WINMM, d3d11, dxgi, ucrtbase / api-ms-win-crt-*);
   d3dcompiler_47.dll is loaded at run time. The HLSL stays in the vkd3d-shader
   SM 4.0 subset and the report keys match what the app decodes.
2. project.pbxproj registers MadeiraBenchmark.swift (Sources) and MDeckBench.exe
   (Resources); Library.swift wires the NewUI tile and the Classic UI button, the
   sheet and the controller guard; no new getenv( and no config-catalog drift.
3. Every new UI string has a zh-Hans translation with matching format specifiers;
   xcstringstool compiles the catalog.
4. MadeiraBenchmark.swift type-checks for iOS (arm64-apple-ios18.0) with
   -warnings-as-errors.
5. The engine runs for real on this Mac: Metal draw calls, FP32/FP16 ALU, bandwidth,
   ANE 960x540 + 1280x720 (session ended, no leak, cancellation), plus the
   report parser, diagnosis, deployment and history store.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
BENCH = ROOT / "tools/mdeck-bench"
PBX = ROOT / "app/Madeira.xcodeproj/project.pbxproj"
XCSTRINGS = APP / "Localizable.xcstrings"
SWIFT = APP / "MadeiraBenchmark.swift"

env = dict(os.environ)
if Path("/Applications/Xcode-beta.app/Contents/Developer").exists() and "DEVELOPER_DIR" not in env:
    env["DEVELOPER_DIR"] = "/Applications/Xcode-beta.app/Contents/Developer"

# ---------------------------------------------------------------- 1. MDeckBench.exe
toolchain = ROOT / "toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/x86_64-w64-mingw32-clang++"
build_sh = (BENCH / "build.sh").read_text(encoding="utf-8")
for flag in ("-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror", "-static", "-static-libgcc", "-static-libstdc++",
             "-ld3d11", "-ldxgi", "-luuid", "-lwinmm", "-lgdi32", "-luser32", "x86_64-w64-mingw32-clang++"):
    assert flag in build_sh, f"build.sh is missing {flag}"
assert "winebuild" not in build_sh.replace("no winebuild", ""), "build.sh must not mark the program as a Wine builtin"

exe = BENCH / "MDeckBench.exe"
app_exe = APP / "MDeckBench.exe"
if toolchain.exists():
    subprocess.run(["sh", str(BENCH / "build.sh")], check=True, env=env)
    print("PASS: build.sh compiled MDeckBench.exe with -Wall -Wextra -Werror")
else:
    print("SKIP: llvm-mingw toolchain not unpacked; checking the committed MDeckBench.exe")
assert app_exe.exists(), "app/Madeira/MDeckBench.exe missing"
if exe.exists():
    assert hashlib.sha256(exe.read_bytes()).hexdigest() == hashlib.sha256(app_exe.read_bytes()).hexdigest(), \
        "tools/mdeck-bench/MDeckBench.exe and app/Madeira/MDeckBench.exe differ"

pe = app_exe.read_bytes()


def u16(o):
    return struct.unpack_from("<H", pe, o)[0]


def u32(o):
    return struct.unpack_from("<I", pe, o)[0]


assert pe[:2] == b"MZ", "not an MZ executable"
lfanew = u32(0x3C)
assert pe[lfanew:lfanew + 4] == b"PE\0\0", "missing PE signature"
coff = lfanew + 4
machine, nsections = u16(coff), u16(coff + 2)
opt_size, characteristics = u16(coff + 16), u16(coff + 18)
opt = coff + 20
assert machine == 0x8664, f"machine 0x{machine:x} is not x86-64"
assert u16(opt) == 0x20B, "optional header is not PE32+"
assert characteristics & 0x2000 == 0, "MDeckBench.exe must be an executable, not a DLL"
subsystem = u16(opt + 68)
assert subsystem in (2, 3), f"unexpected subsystem {subsystem}"
sections = []
sec = opt + opt_size
for i in range(nsections):
    o = sec + i * 40
    vsize, va, rawsize, rawptr = u32(o + 8), u32(o + 12), u32(o + 16), u32(o + 20)
    sections.append((va, max(vsize, rawsize), rawptr))


def rva_to_off(rva):
    for va, size, raw in sections:
        if va <= rva < va + size:
            return raw + rva - va
    raise AssertionError(f"RVA 0x{rva:x} outside sections")


import_rva = u32(opt + 112 + 8)
assert import_rva, "no import table"
dlls = []
o = rva_to_off(import_rva)
while True:
    name_rva = u32(o + 12)
    if name_rva == 0:
        break
    n = rva_to_off(name_rva)
    dlls.append(pe[n:pe.index(b"\0", n)].decode("ascii"))
    o += 20
allowed = {"kernel32.dll", "user32.dll", "gdi32.dll", "winmm.dll", "d3d11.dll", "dxgi.dll", "ucrtbase.dll"}
bad = [d for d in dlls if d.lower() not in allowed and not d.lower().startswith("api-ms-win-crt-")]
assert not bad, f"MDeckBench.exe imports non-system DLLs: {bad}"
assert "d3d11.dll" in {d.lower() for d in dlls}, f"d3d11.dll not imported: {dlls}"
assert not any("d3dcompiler" in d.lower() for d in dlls), "d3dcompiler must be loaded at run time, not imported"
assert b"d3dcompiler_47.dll" in pe and b"D3DCompile" in pe, "run-time d3dcompiler_47.dll / D3DCompile lookup missing"
assert b"Wine builtin DLL" not in pe and b"Wine placeholder DLL" not in pe, "MDeckBench.exe carries a Wine builtin marker"
if sys.platform == "darwin":
    out = subprocess.run(["file", str(app_exe)], capture_output=True, text=True).stdout
    assert "PE32+ executable" in out and "x86-64" in out, out
print(f"PASS: MDeckBench.exe is PE32+ x86-64 ({'GUI' if subsystem == 2 else 'console'}), {len(pe)} bytes, "
      f"imports {', '.join(dlls)}")

# HLSL subset and report contract
cpp = (BENCH / "mdeck_bench.cpp").read_text(encoding="utf-8")
hlsl_h = (BENCH / "mdeck_shaders.h").read_text(encoding="utf-8")
shaders = re.findall(r'R"HLSL\((.*?)\)HLSL"', hlsl_h, re.S)
assert len(shaders) == 10, f"expected 10 HLSL sources, found {len(shaders)}"
for src in shaders:
    for banned in ("switch", "RWTexture", "StructuredBuffer", "groupshared", "numthreads", "SV_DispatchThreadID",
                   "float4x4", "matrix", "#include", "[unroll", "[loop", "?"):
        assert banned not in src, f"HLSL uses {banned!r}, outside the vkd3d SM 4.0 subset"
    for block in re.findall(r"cbuffer\s+\w+\s*:\s*register\(b\d\)\s*\{(.*?)\};", src, re.S):
        for line in [l.strip() for l in block.strip().splitlines() if l.strip()]:
            assert re.fullmatch(r"float4 \w+;", line), f"cbuffer member {line!r} is not a flat float4"
profiles = set(re.findall(r'"([vp]s_\d_\d)"', cpp))
assert profiles == {"vs_4_0", "ps_4_0"}, f"unexpected shader profiles {profiles}"
assert 'LoadLibraryA(n)' in cpp and '"D3DCompile"' in cpp, "run-time D3DCompile lookup missing"
assert "errors->GetBufferPointer()" in cpp and "failStage(" in cpp, "shader errors must be reported, not crash"
assert "Present(0, 0)" in cpp, "SwapChain must present without vsync"
assert "QueryPerformanceCounter" in cpp and "DXGI_FORMAT_D24_UNORM_S8_UINT" in cpp
for stage in ("cpu_fex", "draw_same_state", "draw_state_churn", "gpu_alu_heavy", "gpu_bandwidth", "scene_3d_mixed"):
    assert f'"{stage}"' in cpp, f"stage {stage} missing from MDeckBench"
for n in ("kSameStateDraws = 4000", "kChurnDraws = 3000", "kSceneObjects = 2000", "kBandwidthLayers = 8",
          "--quick", "--auto-exit", "MDeckBench_report.json", "MDeckBench_report.txt", "[mdeck-bench] "):
    assert n in cpp, f"{n} missing from mdeck_bench.cpp"
swift = SWIFT.read_text(encoding="utf-8")
json_keys = set(re.findall(r'=\s*"([a-z0-9_]+)"', swift.split("struct FullStackReport", 1)[1].split("// MARK: - Launch", 1)[0]))
for key in json_keys:
    assert f'\\"{key}\\"' in cpp, f"FullStackReport decodes {key!r} but MDeckBench never writes it"
for metric in ("rmw_ns", "chase_ns", "stream_gbs", "prep_4k_ms", "mt_threads", "mt_scaling", "gbps"):
    assert f'"{metric}"' in cpp and f'"{metric}"' in swift, f"metric {metric} not shared by writer and reader"
print(f"PASS: 10 HLSL sources stay in the SM 4.0 subset (vs_4_0/ps_4_0); {len(json_keys)} report keys shared with Swift")

# ---------------------------------------------------------------- 2. project + Library wiring
pbx = PBX.read_text(encoding="utf-8")
assert pbx.count("/* MadeiraBenchmark.swift in Sources */") == 2, "MadeiraBenchmark.swift missing from Sources"
assert pbx.count("/* MadeiraBenchmark.swift */") == 3, "MadeiraBenchmark.swift missing from file refs / group"
assert pbx.count("/* MDeckBench.exe in Resources */") == 2, "MDeckBench.exe missing from Resources"
assert pbx.count("/* MDeckBench.exe */") == 3, "MDeckBench.exe missing from file refs / group"
lib = (APP / "Library.swift").read_text(encoding="utf-8")
assert lib.count("benchmarkSheet = true") >= 2, "expected NewUI tile and Classic UI button"
assert 'deckToolTile(title: L("Performance benchmark"), desc: L("CPU, GPU, DXMT & ANE stress test"), symbol: "gauge.with.dots.needle.67percent") { benchmarkSheet = true }' in lib
tile_block = lib[lib.index('deckToolTile(title: L("Import ZIP")'):][:400]
assert "Performance benchmark" in tile_block, "benchmark tile must sit next to Import ZIP"
classic = lib[lib.index('Label("Import ZIP", systemImage: "doc.zipper")'):][:700]
assert "benchmarkSheet = true" in classic, "Classic UI benchmark button must sit next to Import ZIP"
assert ".sheet(isPresented: $benchmarkSheet" in lib and "MadeiraBenchmarkSheet {" in lib
assert re.search(r"pendingBenchmarkLaunch = nil\s*\n\s*play\(entry\)", lib), "onDismiss must start the entry with play(entry)"
assert re.search(r"guard selected == nil, !browser, !zipImporter, !benchmarkSheet,", lib), "controller guard misses benchmarkSheet"
assert "getenv(" not in swift, "MadeiraBenchmark.swift must not read the environment"
added_lib = subprocess.run(["git", "diff", "--", "app/Madeira/Library.swift"], cwd=ROOT, capture_output=True, text=True).stdout
assert not any(l.startswith("+") and "getenv(" in l for l in added_lib.splitlines()), "Library.swift gained a getenv("
rc = subprocess.run([sys.executable, str(ROOT / "build/tools/gen-config-catalog.py"), "--check"], capture_output=True, text=True)
assert rc.returncode == 0, "ConfigCatalog.generated.swift drift:\n" + rc.stdout + rc.stderr
bridge = (APP / "WineProcessBridge.m").read_text(encoding="utf-8")
ended_section = bridge[bridge.index("g_wine_running = 0;"):bridge.index("stopping wineserver")]
for env_var in ("MADEIRA_DXMT_FASTMATH", "FEX_TSOENABLED", "MADEIRA_D3D11_MAX_LATENCY", "MADEIRA_PROBES", "MADEIRA_FRAME_STATS"):
    assert f'unsetenv("{env_var}")' in ended_section, f"WineProcessBridge.m must unsetenv({env_var}) at session end"
print("PASS: pbxproj Sources/Resources, Library.swift tile + button + sheet + guard, session env cleanup, no getenv( or catalog drift")

# ---------------------------------------------------------------- 3. localization
catalog = json.loads(XCSTRINGS.read_text(encoding="utf-8"))["strings"]
lit = r'"((?:[^"\\]|\\.)*)"'
keys = {"Performance benchmark", "CPU, GPU, DXMT & ANE stress test"}
for m in re.finditer(r'\bL(?:F)?\(\s*' + lit, swift):
    keys.add(json.loads('"' + m.group(1) + '"'))
for m in re.finditer(r'\b(?:Text|Button|Label|Section|Picker|Toggle|TextField|navigationTitle|LabeledContent)\(\s*' + lit, swift):
    if r'\(' not in m.group(1):
        keys.add(json.loads('"' + m.group(1) + '"'))
fmt_re = re.compile(r'%(?:(\d+)\$)?[-+#0 ]*(?:\d+|\*)?(?:\.\d+)?(ll|hh|[hlzjtL])?([@diuoxXfFeEgGaAcsp])')


def fmt_args(s):
    return [(m[1], (m[2] or "") + m[3]) for m in fmt_re.finditer(s.replace("%%", ""))]


for key in sorted(keys):
    assert key in catalog, f"Missing Localizable.xcstrings key: {key!r}"
    unit = catalog[key].get("localizations", {}).get("zh-Hans", {}).get("stringUnit", {})
    assert unit.get("state") == "translated" and unit.get("value"), f"Missing zh-Hans translation for {key!r}"
    assert [k for _, k in fmt_args(unit["value"])] == [k for _, k in fmt_args(key)], (key, unit["value"])
    assert unit["value"].count("%%") == key.count("%%"), (key, unit["value"])
print(f"PASS: all {len(keys)} benchmark UI strings have zh-Hans translations with matching format specifiers")

if sys.platform != "darwin":
    print("SKIP: Xcode / Swift checks require macOS")
    sys.exit(0)

STUBS = """import Foundation
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()
    func log(_ s: String) {}
}
struct LibraryEntry {
    var id = UUID()
    var title: String
    var relativePath: String
    var bits: Int
    var arguments = ""
    var resolution = "1280x720"
    var fpsMode = 1
    var launchMode: String?
    var performance = false
    var graphicsAPI: String?
    var metalFXUpscale: Double?
    var upscaleBackend: String?
    var frameGeneration: Bool?
    var frameGenerationMode: String?
    var vrrMode: String?
    var config: String?
    static var hostDrive: URL { URL(fileURLWithPath: "/tmp/wine/drive_c") }
}
"""

HARNESS = r"""import Darwin
import Foundation
import Metal

func expect(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() { fputs("FAIL: \(msg)\n", stderr); exit(1) }
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

func f(_ v: Double) -> String { String(format: "%.3f", v) }

@main
struct BenchmarkHostCheck {
    static func main() async {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default

        // ---- A. real native run (Metal + ANE)
        guard let engine = MadeiraNativeBenchmark() else { fputs("FAIL: no Metal device\n", stderr); exit(1) }
        final class Steps: @unchecked Sendable {
            let lock = NSLock()
            var items: [String] = []
            func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        }
        let progress = Steps()
        let t0 = Date()
        let native: NativeBenchmarkReport
        do {
            native = try await engine.run { p in progress.add(p.step) }
        } catch {
            fputs("FAIL: native run threw \(error)\n", stderr); exit(1)
        }
        let elapsed = Date().timeIntervalSince(t0)
        expect(native.errors.isEmpty, "native errors: \(native.errors)")
        expect(progress.items.count == 8, "progress steps: \(progress.items)")
        expect(native.sameStateCPUms > 0 && native.sameStateCPUms < 500, "same-state CPU \(native.sameStateCPUms)")
        expect(native.sameStateGPUms > 0 && native.churnGPUms > 0, "draw GPU times")
        expect(native.churnCPUms > 0 && native.churnCPUms < 500, "churn CPU \(native.churnCPUms)")
        expect(native.aluFP32ms > 0.05 && native.aluFP32ms < 2000, "FP32 ALU \(native.aluFP32ms)")
        expect(native.aluFP16ms > 0.05 && native.aluFP16ms < 2000, "FP16 ALU \(native.aluFP16ms)")
        expect(native.fp16Speedup > 0.3 && native.fp16Speedup < 5, "FP16 speed-up \(native.fp16Speedup)")
        expect(native.bandwidthMs > 0 && native.bandwidthGBs > 1, "bandwidth \(native.bandwidthGBs)")
        expect(native.ane.map(\.id) == ["960x540", "1280x720"], "ANE sizes \(native.ane.map(\.id))")
        print("NATIVE device=\(native.device) elapsed=\(f(elapsed))s")
        print("NATIVE draws4000_same cpu=\(f(native.sameStateCPUms))ms gpu=\(f(native.sameStateGPUms))ms (\(f(native.sameStateUsPerDraw))us/draw)")
        print("NATIVE draws3000_churn cpu=\(f(native.churnCPUms))ms gpu=\(f(native.churnGPUms))ms (\(f(native.churnUsPerDraw))us/draw)")
        print("NATIVE alu1280x720 fp32=\(f(native.aluFP32ms))ms fp16=\(f(native.aluFP16ms))ms speedup=\(f(native.fp16Speedup))x")
        print("NATIVE bandwidth \(f(native.bandwidthMs))ms \(f(native.bandwidthGBs))GB/s")
        var aneAvailable = false
        if #available(macOS 26.0, *) {
            aneAvailable = VTLowLatencyFrameInterpolationConfigurationIsSupported()
        }
        for a in native.ane {
            print("NATIVE ane \(a.id) supported=\(a.supported) load=\(f(a.loadMs))ms avg=\(f(a.avgMs))ms p95=\(f(a.p95Ms))ms runs=\(a.runs) error=\(a.error ?? "-")")
            if aneAvailable {
                expect(a.supported && a.error == nil && a.runs == MadeiraNativeBenchmark.aneRuns, "ANE \(a.id) did not complete: \(a)")
                expect(a.avgMs > 0 && a.p95Ms >= a.avgMs * 0.5 && a.loadMs > 0, "ANE \(a.id) timings \(a)")
            }
        }

        // ---- B. ANE sessions end: repeated sessions, no growth, cancellation ends the session too
        if aneAvailable {
            let before = footprintMB()
            for _ in 0..<4 {
                let r = await engine.aneTest(width: 960, height: 540, runs: 3)
                expect(r.error == nil && r.runs == 3, "repeated ANE session \(r)")
            }
            let after = footprintMB()
            print("NATIVE ane repeated sessions footprint \(f(before))MB -> \(f(after))MB")
            expect(after - before < 96, "ANE sessions leak: \(before) -> \(after) MB")
            let cancelled = Task { await engine.aneTest(width: 960, height: 540, runs: 50) }
            cancelled.cancel()
            let cr = await cancelled.value
            expect(cr.error == "cancelled" || cr.runs < 50, "cancelled ANE test still ran \(cr.runs)")
            let again = await engine.aneTest(width: 1280, height: 720, runs: 2)
            expect(again.error == nil && again.runs == 2, "ANE usable after a cancelled session: \(again)")
        }

        // ---- C. full-run cancellation
        let runTask = Task { try await engine.run { _ in } }
        try? await Task.sleep(nanoseconds: 30_000_000)
        runTask.cancel()
        let cancelStart = Date()
        do {
            _ = try await runTask.value
            print("note: native run finished before cancellation took effect")
        } catch is CancellationError {
            expect(Date().timeIntervalSince(cancelStart) < 10, "cancellation too slow")
        } catch {
            expect(false, "cancel threw \(error)")
        }

        // ---- D. report parsing
        let reportData = try! Data(contentsOf: dir.appendingPathComponent("report.json"))
        guard let report = BenchmarkReportStore.parseReport(reportData) else { expect(false, "valid report rejected"); return }
        expect(report.stages.count == 6 && report.tool == "MDeckBench", "stages \(report.stages.count)")
        expect(report.resolution?.width == 1280 && report.env?.fastmath == true && report.env?.tso == "0" && report.env?.maxLatency == 3, "header/env")
        let scene = report.stage("scene_3d_mixed")!
        expect(scene.avgFps == 52.5 && scene.low1Fps == 38.25 && scene.p95Ms == 24.5 && scene.submitMs == 14.0 && scene.bottleneck == "balanced", "scene stage")
        expect(report.stage("cpu_fex")?.metric("prep_4k_ms") == 1.75, "cpu metrics")
        expect(report.stage("gpu_bandwidth")?.metric("gbps") == 40.0, "bandwidth metric")
        expect(BenchmarkReportStore.parseReport(reportData.prefix(reportData.count / 2)) == nil, "truncated report must be rejected")
        expect(BenchmarkReportStore.parseReport(Data("[1,2,3]".utf8)) == nil, "array is not a report")
        expect(BenchmarkReportStore.parseReport(Data("garbage".utf8)) == nil, "garbage is not a report")
        expect(BenchmarkReportStore.parseReport(Data()) == nil, "empty is not a report")
        let odd = try! Data(contentsOf: dir.appendingPathComponent("odd.json"))
        guard let lenient = BenchmarkReportStore.parseReport(odd) else { expect(false, "lenient report rejected"); return }
        expect(lenient.stages.count == 2, "odd stages \(lenient.stages.count)")
        expect(lenient.stages[0].avgFps == 61.5 && lenient.stages[0].drawsPerFrame == 4000, "string numbers decode")
        expect(lenient.stages[1].avgFps == nil && lenient.stages[1].id == "unknown", "missing fields stay nil")
        expect(lenient.resolution == nil && lenient.env?.maxLatency == nil, "wrong-typed header fields stay nil")
        let empty = BenchmarkDiagnosis.analyze(native: nil, full: lenient)
        expect(!empty.verdict.isEmpty, "diagnosis of a broken report")

        // ---- E. diagnosis (hand-made native numbers -> exact expectations)
        var n = native
        n.sameStateCPUms = 2.0; n.churnCPUms = 1.5; n.aluFP32ms = 8.0; n.aluFP16ms = 5.0; n.bandwidthGBs = 120
        n.ane = [NativeANEResult(width: 960, height: 540, supported: true, loadMs: 50, avgMs: 4, p95Ms: 5, runs: 15, error: nil),
                 NativeANEResult(width: 1280, height: 720, supported: true, loadMs: 50, avgMs: 6, p95Ms: 7, runs: 15, error: nil)]
        let d = BenchmarkDiagnosis.analyze(native: n, full: report)
        expect(abs((d.drawOverheadMs ?? 0) - 18.0) < 1e-9 && abs((d.drawOverheadFactor ?? 0) - 10.0) < 1e-9, "draw overhead \(String(describing: d.drawOverheadMs))")
        expect(abs((d.churnOverheadMs ?? 0) - 22.5) < 1e-9 && abs((d.churnOverheadFactor ?? 0) - 16.0) < 1e-9, "churn overhead")
        expect(abs((d.redundantStateRatio ?? 0) - 0.625) < 1e-9, "redundant ratio \(String(describing: d.redundantStateRatio))")
        expect(abs((d.dedupSavingMs ?? 0) - 15.0) < 1e-9, "dedup saving \(String(describing: d.dedupSavingMs))")
        expect(abs((d.fp16Speedup ?? 0) - 1.6) < 1e-9 && abs((d.fp16GainPercent ?? 0) - 37.5) < 1e-9, "fp16")
        expect(abs((d.aluTranslationFactor ?? 0) - 1.5) < 1e-9, "alu factor \(String(describing: d.aluTranslationFactor))")
        expect(abs((d.bandwidthRatio ?? 0) - 3.0) < 1e-9, "bandwidth ratio")
        expect(abs((d.sceneCPUShare ?? 0) - 14.0 / 19.0476) < 1e-3, "scene CPU share \(String(describing: d.sceneCPUShare))")
        expect(d.sceneBottleneck == "balanced" && d.sceneLow1Fps == 38.25 && d.sceneP95Ms == 24.5, "scene numbers")
        expect(d.comparisons.count == 4 && d.comparisons[0].factor == 10.0 && d.comparisons[3].factor == 3.0, "comparison rows")
        expect(d.verdict.hasPrefix("Bottleneck: balanced") && d.verdict.contains("% of the frame"), "verdict \(d.verdict)")
        expect(d.advice.count >= 4, "advice \(d.advice)")
        var cpuReport = report
        cpuReport.stages = cpuReport.stages.map { s in var s = s; if s.id == "scene_3d_mixed" { s.bottleneck = "cpu" }; return s }
        cpuReport.env = FullStackReport.Env(fastmath: false, tso: "1", maxLatency: 2)
        let dc = BenchmarkDiagnosis.analyze(native: n, full: cpuReport)
        expect(dc.verdict.hasPrefix("Bottleneck: CPU") && dc.advice.contains { $0.contains("TSO=0") }
               && dc.advice.contains { $0.contains("3-frame") } && !dc.advice.contains { $0.contains("MetalFX") }, "CPU-bound advice \(dc.advice)")
        let none = BenchmarkDiagnosis.analyze(native: nil, full: nil)
        expect(!none.verdict.isEmpty && none.drawOverheadMs == nil && none.comparisons.allSatisfy { $0.factor == nil }, "empty diagnosis")
        print("DIAG verdict: \(d.verdict)")
        for a in d.advice { print("DIAG advice: \(a)") }

        // ---- F. launch config
        var cfg = BenchmarkLaunchConfig()
        cfg.resolution = "1280x720"; cfg.upscale = .metalfx; cfg.frameGen = .aiAdaptive; cfg.fastMath = true; cfg.tsoOff = true
        cfg.maxLatency = 3; cfg.probes = true; cfg.quick = true
        expect(cfg.label == "720p · MetalFX 1.5× · ANE FG · FastMath · TSO=0 · Lat3 · Probes · Quick", "label \(cfg.label)")
        expect(cfg.exeLabel.allSatisfy { $0.isASCII } && !cfg.exeLabel.contains(" "), "exe label \(cfg.exeLabel)")
        expect(cfg.arguments == "--auto-exit --quick --label \(cfg.exeLabel)", "arguments \(cfg.arguments)")
        expect(cfg.configLines == ["env.MADEIRA_DXMT_FASTMATH = 1", "env.FEX_TSOENABLED = 0", "env.MADEIRA_D3D11_MAX_LATENCY = 3",
                                   "env.MADEIRA_PROBES = light", "env.MADEIRA_FRAME_STATS = 1"], "config lines \(cfg.configLines)")
        expect(cfg.frameGenerationModeKey == "vt_adaptive" && BenchmarkLaunchConfig().frameGenerationModeKey == nil, "framegen key")
        expect(BenchmarkLaunchConfig().vrrModeKey == nil, "default vrr off")
        var vrrCfg = BenchmarkLaunchConfig()
        vrrCfg.vrr = .balanced
        expect(vrrCfg.vrrModeKey == "balanced" && vrrCfg.label.contains("VRR 85%"), "vrr balanced config \(vrrCfg.label)")
        vrrCfg.vrr = .performance
        expect(vrrCfg.vrrModeKey == "performance" && vrrCfg.label.contains("VRR 75%"), "vrr perf config \(vrrCfg.label)")
        vrrCfg.vrr = .auto
        expect(vrrCfg.vrrModeKey == "auto" && vrrCfg.label.contains("VRR Auto"), "vrr auto config \(vrrCfg.label)")
        expect(BenchmarkLaunchConfig().configLines.contains("env.FEX_TSOENABLED = 1"), "TSO default on")

        // ---- G. deployment
        let drive = dir.appendingPathComponent("wine/drive_c", isDirectory: true)
        try! fm.createDirectory(at: drive, withIntermediateDirectories: true)
        let exeSource = URL(fileURLWithPath: CommandLine.arguments[2])
        let deployed = try! BenchmarkDeployment.deploy(from: exeSource, drive: drive)
        expect(deployed.path.hasSuffix("wine/drive_c/Tools/MDeckBench.exe"), "deploy path \(deployed.path)")
        expect(fm.contentsEqual(atPath: deployed.path, andPath: exeSource.path), "deployed copy differs")
        let stamp = try! fm.attributesOfItem(atPath: deployed.path)[.modificationDate] as! Date
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        _ = try! BenchmarkDeployment.deploy(from: exeSource, drive: drive)
        let stamp2 = try! fm.attributesOfItem(atPath: deployed.path)[.modificationDate] as! Date
        expect(stamp == stamp2, "identical deploy must not rewrite the file")
        try! Data("stale".utf8).write(to: deployed)
        _ = try! BenchmarkDeployment.deploy(from: exeSource, drive: drive)
        expect(fm.contentsEqual(atPath: deployed.path, andPath: exeSource.path), "stale copy replaced")
        expect((try? BenchmarkDeployment.deploy(from: nil, drive: drive)) == nil, "missing bundle resource throws")
        let leftovers = try! fm.contentsOfDirectory(atPath: drive.appendingPathComponent("Tools").path).filter { $0.hasPrefix(".") }
        expect(leftovers.isEmpty, "staging files left: \(leftovers)")

        // ---- H. history store
        let historyURL = dir.appendingPathComponent("Documents/mdeck-benchmark-history.json")
        var store = BenchmarkReportStore(historyURL: historyURL, drive: drive)
        expect(store.runs.isEmpty && store.latestNative == nil && store.pending == nil, "fresh store")
        expect(store.ingestPendingIfReady() == nil, "nothing pending")
        store.recordNative(native)
        store.markPending(cfg, at: Date())
        expect(store.ingestPendingIfReady() == nil, "no report written yet")
        try! reportData.write(to: BenchmarkDeployment.reportURL(drive: drive))
        guard let run = store.ingestPendingIfReady() else { expect(false, "pending run not ingested"); return }
        expect(run.label == cfg.label && run.config == cfg && run.report == report, "ingested run")
        expect(store.pending == nil && store.ingestPendingIfReady() == nil, "ingested once")
        store = BenchmarkReportStore(historyURL: historyURL, drive: drive)
        expect(store.runs.count == 1 && store.runs[0].report == report && store.lastConfig == cfg, "history persisted")
        expect(store.latestNative?.aluFP32ms == native.aluFP32ms && store.latestNative?.ane.count == 2, "native persisted")
        // a report older than the pending mark is not attributed to the new run
        store.markPending(BenchmarkLaunchConfig(), at: Date().addingTimeInterval(3600))
        expect(store.ingestPendingIfReady() == nil, "old report must not be ingested")
        // an immediate aborted re-run (within 2s of previous report) must not re-ingest the unchanged report
        store.markPending(BenchmarkLaunchConfig(), at: Date())
        expect(store.ingestPendingIfReady() == nil, "unchanged report must not be re-ingested after an aborted run")
        for i in 0..<12 { store.append(report, config: nil, date: Date().addingTimeInterval(Double(i))) }
        expect(store.runs.count == BenchmarkReportStore.maxRuns, "history capped at 10: \(store.runs.count)")
        store = BenchmarkReportStore(historyURL: historyURL, drive: drive)
        expect(store.runs.count == 10, "cap persisted")
        store.clearHistory()
        expect(BenchmarkReportStore(historyURL: historyURL, drive: drive).runs.isEmpty, "cleared")
        try! Data("{not json".utf8).write(to: historyURL)
        store = BenchmarkReportStore(historyURL: historyURL, drive: drive)
        expect(store.runs.isEmpty && store.latestNative == nil, "corrupt history resets")
        try! Data("{broken".utf8).write(to: BenchmarkDeployment.reportURL(drive: drive))
        expect(store.latestReport() == nil, "corrupt report file is ignored")
        print("PASS: native Metal + ANE run, ANE session cleanup, cancellation, report parsing, diagnosis, deployment and history store")
    }
}

@available(macOS 26.0, *)
func VTLowLatencyFrameInterpolationConfigurationIsSupported() -> Bool {
    VTLowLatencyFrameInterpolationConfiguration.isSupported
}
"""

REPORT = {
    "tool": "MDeckBench", "version": "1.0.0", "build": 128, "schema": 1, "timestamp": "2026-12-06T12:00:00",
    "label": "720p_FastMath", "completed": True, "quick": False, "total_seconds": 31.2,
    "resolution": {"width": 1280, "height": 720}, "adapter": "Apple M4", "feature_level": "b000",
    "swap_effect": "flip_discard", "depth_format": "D24_UNORM_S8_UINT", "shader_compiler": "d3dcompiler_47.dll",
    "cpu_count": 8,
    "env": {"fastmath": True, "tso": "0", "max_latency": 3, "framegen": "", "probes": "", "frame_stats": "",
            "raw": {"MADEIRA_DXMT_FASTMATH": "1", "FEX_TSOENABLED": "0", "MADEIRA_D3D11_MAX_LATENCY": "3"}},
    "stages": [
        {"index": 1, "id": "cpu_fex", "title": "FEX CPU", "ran": True, "ok": True, "error": "", "frames": 0, "seconds": 4.6,
         "avg_fps": 0, "avg_ms": 0, "median_ms": 0, "p95_ms": 0, "low1_fps": 0, "submit_ms": 0, "draws_per_frame": 0,
         "kdraws_per_sec": 0, "us_per_draw": 0, "bottleneck": "cpu",
         "metrics": {"rmw_ns": 2.5, "chase_ns": 110.0, "stream_gbs": 6.5, "prep_4k_ms": 1.75, "st_mobj_s": 2.2,
                     "mt_mobj_s": 7.9, "mt_threads": 4.0, "mt_scaling": 3.59}},
        {"index": 2, "id": "draw_same_state", "title": "same", "ran": True, "ok": True, "error": "", "frames": 200, "seconds": 4.0,
         "avg_fps": 45.0, "avg_ms": 22.2222, "median_ms": 22.0, "p95_ms": 25.0, "low1_fps": 39.0, "submit_ms": 20.0,
         "draws_per_frame": 4000, "kdraws_per_sec": 180.0, "us_per_draw": 5.0, "bottleneck": "cpu", "metrics": {}},
        {"index": 3, "id": "draw_state_churn", "title": "churn", "ran": True, "ok": True, "error": "", "frames": 160, "seconds": 4.0,
         "avg_fps": 40.0, "avg_ms": 25.0, "median_ms": 24.5, "p95_ms": 28.0, "low1_fps": 33.0, "submit_ms": 24.0,
         "draws_per_frame": 3000, "kdraws_per_sec": 120.0, "us_per_draw": 8.0, "bottleneck": "cpu", "metrics": {}},
        {"index": 4, "id": "gpu_alu_heavy", "title": "alu", "ran": True, "ok": True, "error": "", "frames": 330, "seconds": 4.0,
         "avg_fps": 83.3333, "avg_ms": 12.0, "median_ms": 12.0, "p95_ms": 13.0, "low1_fps": 70.0, "submit_ms": 0.4,
         "draws_per_frame": 1, "kdraws_per_sec": 0.08, "us_per_draw": 400.0, "bottleneck": "gpu",
         "metrics": {"mpix_per_s": 76.8, "gpu_ms": 12.0}},
        {"index": 5, "id": "gpu_bandwidth", "title": "bw", "ran": True, "ok": True, "error": "", "frames": 400, "seconds": 4.0,
         "avg_fps": 100.0, "avg_ms": 10.0, "median_ms": 10.0, "p95_ms": 11.0, "low1_fps": 90.0, "submit_ms": 0.5,
         "draws_per_frame": 8, "kdraws_per_sec": 0.8, "us_per_draw": 62.5, "bottleneck": "gpu",
         "metrics": {"gbps": 40.0, "layers": 8.0}},
        {"index": 6, "id": "scene_3d_mixed", "title": "scene", "ran": True, "ok": True, "error": "", "frames": 210, "seconds": 4.0,
         "avg_fps": 52.5, "avg_ms": 19.0476, "median_ms": 18.5, "p95_ms": 24.5, "low1_fps": 38.25, "submit_ms": 14.0,
         "draws_per_frame": 2001, "kdraws_per_sec": 105.05, "us_per_draw": 6.996, "bottleneck": "balanced", "metrics": {}},
    ],
    "summary": {"bottleneck": "balanced", "score": 512.0, "notes": ["Scene: 52.5 fps"]},
}

ODD = ('{"tool": "MDeckBench", "resolution": "1280x720", "env": {"max_latency": "lots"}, '
       '"stages": [{"id": "draw_same_state", "ok": true, "avg_fps": "61.5", "draws_per_frame": "4000", "metrics": {"x": "y"}}, '
       '{"ok": "yes", "avg_fps": null}, 42], "summary": 7}')

with tempfile.TemporaryDirectory(prefix="madeira-benchmark-") as folder:
    temp = Path(folder)
    res_dir = temp / "res"
    res_dir.mkdir()
    subprocess.run(["xcrun", "xcstringstool", "compile", str(XCSTRINGS), "--output-directory", str(res_dir)], env=env, check=True)
    print("PASS: xcstringstool compiled Localizable.xcstrings cleanly")

    stubs = temp / "Stubs.swift"
    stubs.write_text(STUBS, encoding="utf-8")
    # ---------------------------------------------------------------- 4. iOS typecheck
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], env=env, text=True).strip()
    subprocess.run(["xcrun", "swiftc", "-typecheck", "-warnings-as-errors", "-sdk", sdk, "-target", "arm64-apple-ios18.0",
                    str(SWIFT), str(APP / "Localization.swift"), str(stubs)], env=env, check=True)
    print("PASS: MadeiraBenchmark.swift iOS typecheck -warnings-as-errors (arm64-apple-ios18.0)")

    # ---------------------------------------------------------------- 5. native run on this Mac
    (temp / "report.json").write_text(json.dumps(REPORT, indent=2), encoding="utf-8")
    (temp / "odd.json").write_text(ODD, encoding="utf-8")
    host_stubs = temp / "HostStubs.swift"
    host_stubs.write_text(STUBS.split("struct LibraryEntry")[0], encoding="utf-8")
    harness = temp / "Harness.swift"
    harness.write_text(HARNESS.replace("import Metal\n", "import Metal\nimport VideoToolbox\n", 1), encoding="utf-8")
    binary = temp / "benchmark-check"
    subprocess.run(["xcrun", "swiftc", "-O", "-parse-as-library", "-warnings-as-errors", str(SWIFT), str(APP / "Localization.swift"),
                    str(host_stubs), str(harness), "-o", str(binary)], env=env, check=True)
    proc = subprocess.run([str(binary), str(temp), str(app_exe)], env=env, capture_output=True, text=True, timeout=600)
    for line in proc.stdout.splitlines():
        print("  " + line)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr[-4000:])
        raise SystemExit(f"FAIL: benchmark host harness exited {proc.returncode}")

print("check-benchmark: PASS")
