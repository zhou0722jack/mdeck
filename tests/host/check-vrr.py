#!/usr/bin/env python3
"""Host verification for Metal Hardware VRR (Build 130, MTLRasterizationRateMap).

Checks:
1. Pure-C unit tests for madeira_vrr_parse_mode, madeira_vrr_thermal_cap, and
   madeira_vrr_auto_step (hysteresis deadbands, 1.5 s dwell, thermal caps, 60-frame idle sleep).
2. Embedded Metal 3.0 MSL resolve shader compilation (-Wall -Wextra -Werror),
   iOS 18 arm64 ARC compilation of MadeiraVRR.m (-Wall -Wextra -Werror),
   and relocatable link with MadeiraFrameGen.o verifying shared GPU meter refcount.
3. Real Apple Silicon GPU verification & 40-frame benchmark (tests/host/vrr-gpu.m)
   covering Case A (RGBA16Float, depth==nil), Case B (BGRA8Unorm_sRGB + Depth32Float_Stencil8
   DontCare memoryless), 2-MRT, D32S8, HDR Load pre-seeds, 600-texture diagnostic dedup,
   and 1.00x vs 0.85x vs 0.75x net GPU frame-time speedup.
4. Darwin stderr error recovery after descriptor redirection and VRR logging with the error set.
5. Patch stack (0001..0010 apply + reverse on clean dxmt archive), clean dxmt submodule,
   libdxmt_combined.a weak hook references, Xcode project, bridging header, UI/Benchmark/LogAnalyzer
   wiring, and 6-language Localizable.xcstrings completeness.
"""
from __future__ import annotations

import ast
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ENV = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer")
HEADER = ROOT / "app/Madeira/Winios/MadeiraVRR.h"
SOURCE = ROOT / "app/Madeira/Winios/MadeiraVRR.m"
FG_SOURCE = ROOT / "app/Madeira/Winios/MadeiraFrameGen.m"
GPU_TEST = ROOT / "tests/host/vrr-gpu.m"
PATCH_DIR = ROOT / "build/dxmt-patches"
ARCHIVE = ROOT / "app/Madeira/libdxmt_combined.a"


def run(*args, extra_env=None, **kwargs):
    env = dict(ENV)
    if extra_env:
        env.update(extra_env)
    print("+", *map(str, args), flush=True)
    return subprocess.run(list(map(str, args)), env=env, check=True, **kwargs)


def main() -> int:
    header = HEADER.read_text(encoding="utf-8")
    source = SOURCE.read_text(encoding="utf-8")
    bridging = (ROOT / "app/Madeira/Madeira-Bridging-Header.h").read_text(encoding="utf-8")
    pbx = (ROOT / "app/Madeira.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
    lib_swift = (ROOT / "app/Madeira/Library.swift").read_text(encoding="utf-8")
    bench_swift = (ROOT / "app/Madeira/MadeiraBenchmark.swift").read_text(encoding="utf-8")
    log_swift = (ROOT / "app/Madeira/LogAnalyzer.swift").read_text(encoding="utf-8")
    bridge_m = (ROOT / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
    server_bridge_m = (ROOT / "app/Madeira/WineServerBridge.m").read_text(encoding="utf-8")
    for bridge in (server_bridge_m, bridge_m):
        assert re.search(r"dup2\([^,\n]+,\s*STDERR_FILENO\)\s*>=\s*0\)\s*clearerr\(stderr\);", bridge)
    stdout_redirects = re.findall(r"dup2\([^,\n]+,\s*STDOUT_FILENO\)", bridge_m)
    assert stdout_redirects and all(
        f"{redirect} >= 0) clearerr(stdout);" in bridge_m for redirect in stdout_redirects
    ), stdout_redirects
    for graphics_source in (source, FG_SOURCE.read_text(encoding="utf-8")):
        assert not re.search(r"\bfprintf\s*\(\s*stderr\s*,", graphics_source)

    for token in (
        "madeira_vrr_parse_mode(",
        "madeira_vrr_thermal_cap(",
        "madeira_vrr_auto_step(",
        "void madeira_vrr_set_live_mode(int mode);",
        "int madeira_vrr_active_rate_pct(void);",
        "int madeira_vrr_is_supported(void);",
        "void madeira_vrr_reset_session(void);",
        "madeira_vrr_prepare_render_pass(",
        "madeira_vrr_register_encoder(",
        "madeira_vrr_note_store_actions(",
        "madeira_vrr_after_end_encoding(",
        "madeira_vrr_on_commit(",
        "madeira_vrr_on_present(",
        "MADEIRA_VRR_SLEEP_PROBE_INTERVAL",
        "MADEIRA_VRR_SKIP_COUNT",
        "madeira_vrr_get_stats(",
        "madeira_vrr_skip_reason_name(",
    ):
        assert token in header, f"missing {token} in MadeiraVRR.h"

    for token in (
        "void madeira_vrr_set_live_mode(int mode);",
        "int madeira_vrr_active_rate_pct(void);",
        "int madeira_vrr_is_supported(void);",
        "void madeira_vrr_reset_session(void);",
    ):
        assert token in bridging, f"missing {token} in Madeira-Bridging-Header.h"

    for token in (
        "supportsRasterizationRateMapWithLayerCount:1",
        "MTLRasterizationRateLayerDescriptor",
        "MTLRasterizationRateMapDescriptor",
        "copyParameterDataToBuffer:",
        "MTLStorageModeMemoryless",
        "UIApplicationDidReceiveMemoryWarningNotification",
        "NSProcessInfoThermalStateDidChangeNotification",
        "madeira_fg_set_vrr_gpu_meter",
        "[vrr] auto switch %d%% -> %d%% (gpu=%.0f%% thermal=%s)",
        "[vrr] mode=%d rate=%d%% passes=%llu skipped=%llu resolve_ms=%.2f gpu_pct=%.0f sw=%llu",
        "MadeiraVRRResolve",
        "MadeiraVRRResolveDepth",
        "vrr_resolve_depth_fs",
        "skip_top=%s:%llu",
        "g_vrr_saw_present",
        "g_vrr_env_mode_cache",
        "privateDepthPool",
    ):
        assert token in source, f"missing {token} in MadeiraVRR.m"

    assert "Winios/MadeiraVRR.m in Sources" in pbx and "Winios/MadeiraVRR.h" in pbx
    assert 'Picker("Dynamic rendering rate (VRR)"' in lib_swift and 'graphics_export_entry(vrr_key' in bridge_m
    assert 'madeira_vrr_set_live_mode' in lib_swift and 'madeira_vrr_active_rate_pct' in lib_swift
    assert 'madeira_vrr_reset_session()' in lib_swift and 'madeira_vrr_reset_session();' in bridge_m
    assert '"MADEIRA_VRR"' in bridge_m and 'unsetenv("MADEIRA_VRR")' in bridge_m
    assert 'Dynamic rendering rate (VRR)' in bench_swift and 'vrrModeKey' in bench_swift
    assert 'struct VRRSummary' in log_swift and 'parseVRR(' in log_swift

    # 6-language Localizable.xcstrings check
    xc = json.loads((ROOT / "app/Madeira/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    langs = {"de", "es", "ko", "pt-BR", "ru", "zh-Hans"}
    for key in (
        "Dynamic rendering rate (VRR)",
        "Smart Auto",
        "Balanced (85%)",
        "Performance (75%)",
        "Active rate",
        "VRR passes",
        "Resolve time",
        "Auto switches",
        "Hardware VRR active",
        "%@ scaled %@ 3D passes (active rate %@%%, min %@%%, avg resolve %@ ms).",
    ):
        locs = set(xc.get(key, {}).get("localizations", {}).keys())
        assert langs <= locs, f"missing languages {sorted(langs - locs)} for {key!r}"

    # Extract embedded Metal 3.0 MSL
    block = source.split("// === MADEIRA_VRR_MSL_BEGIN ===")[1].split("// === MADEIRA_VRR_MSL_END ===")[0]
    msl = "".join(
        ast.literal_eval(line.strip().removesuffix(";"))
        for line in block.splitlines()
        if line.lstrip().startswith('"')
    )
    assert "vrr_resolve_vs" in msl and "vrr_resolve_fs" in msl and "vrr_resolve_depth_fs" in msl
    assert "rasterization_rate_map_decoder" in msl and "map_screen_to_physical_coordinates" in msl
    assert "depth2d<float, access::sample>" in msl and "filter::nearest" in msl and "[[depth(any)]]" in msl
    for name in ("vrr_resolve_depth_stencil_fs", "vrr_seed_fs", "vrr_seed_depth_fs", "vrr_seed_depth_stencil_fs",
                 "map_physical_to_screen_coordinates", "[[stencil]]", "stencil.read("):
        assert name in msl, name
    assert 'graphics_export_entry("MADEIRA_VRR_LOAD_PASS", -1)' in bridge_m
    assert 'unsetenv("MADEIRA_VRR_LOAD_PASS")' in bridge_m

    with tempfile.TemporaryDirectory(prefix="madeira-vrr-") as tmp_str:
        tmp = Path(tmp_str)

        # 1. Pure-C hysteresis / dwell / thermal / idle unit tests
        c_test = tmp / "vrr_auto_test.c"
        c_test.write_text(r'''
#include <assert.h>
#include <stdio.h>
#include "MadeiraVRR.h"

int main(void) {
    // Mode parser
    assert(madeira_vrr_parse_mode(NULL) == MADEIRA_VRR_MODE_OFF);
    assert(madeira_vrr_parse_mode("") == MADEIRA_VRR_MODE_OFF);
    assert(madeira_vrr_parse_mode("0") == MADEIRA_VRR_MODE_OFF);
    assert(madeira_vrr_parse_mode("off") == MADEIRA_VRR_MODE_OFF);
    assert(madeira_vrr_parse_mode("1") == MADEIRA_VRR_MODE_AUTO);
    assert(madeira_vrr_parse_mode("auto") == MADEIRA_VRR_MODE_AUTO);
    assert(madeira_vrr_parse_mode("AUTO") == MADEIRA_VRR_MODE_AUTO);
    assert(madeira_vrr_parse_mode("2") == MADEIRA_VRR_MODE_BALANCED);
    assert(madeira_vrr_parse_mode("balanced") == MADEIRA_VRR_MODE_BALANCED);
    assert(madeira_vrr_parse_mode("85") == MADEIRA_VRR_MODE_BALANCED);
    assert(madeira_vrr_parse_mode("3") == MADEIRA_VRR_MODE_PERFORMANCE);
    assert(madeira_vrr_parse_mode("performance") == MADEIRA_VRR_MODE_PERFORMANCE);
    assert(madeira_vrr_parse_mode("perf") == MADEIRA_VRR_MODE_PERFORMANCE);
    assert(madeira_vrr_parse_mode("75") == MADEIRA_VRR_MODE_PERFORMANCE);

    // Thermal caps
    assert(madeira_vrr_thermal_cap(0) == 100);
    assert(madeira_vrr_thermal_cap(1) == 100);
    assert(madeira_vrr_thermal_cap(2) == 85);
    assert(madeira_vrr_thermal_cap(3) == 75);

    // Cold start <= 75% -> 100%
    MadeiraVRRAutoState st = {0};
    assert(madeira_vrr_auto_step(&st, 68.0, 0, 1, 10.0, 1.5) == 100);
    // Jitter up to 75% stays 100%
    for (int i = 0; i < 20; i++) {
        assert(madeira_vrr_auto_step(&st, 75.0, 0, 1, 10.2 + i * 0.2, 1.5) == 100);
    }
    // Brief 0.8s spike to 82% cancels cleanly
    assert(madeira_vrr_auto_step(&st, 82.0, 0, 1, 20.0, 1.5) == 100);
    assert(madeira_vrr_auto_step(&st, 82.0, 0, 1, 20.8, 1.5) == 100);
    assert(madeira_vrr_auto_step(&st, 74.0, 0, 1, 21.0, 1.5) == 100 && st.pending_since == 0.0);

    // Sustained > 75% for 1.5s -> 85%
    assert(madeira_vrr_auto_step(&st, 80.0, 0, 1, 30.0, 1.5) == 100);
    assert(madeira_vrr_auto_step(&st, 80.0, 0, 1, 31.49, 1.5) == 100);
    assert(madeira_vrr_auto_step(&st, 80.0, 0, 1, 31.51, 1.5) == 85);

    // Hysteresis deadband in 85%: 70..88% MUST stay 85% (no ping-pong!)
    for (int i = 0; i < 25; i++) {
        double g = (i & 1) ? 70.0 : 88.0;
        assert(madeira_vrr_auto_step(&st, g, 0, 1, 32.0 + i * 0.2, 1.5) == 85);
    }

    // Sustained > 88% for 1.5s -> 75%
    assert(madeira_vrr_auto_step(&st, 90.0, 0, 1, 40.0, 1.5) == 85);
    assert(madeira_vrr_auto_step(&st, 90.0, 0, 1, 41.49, 1.5) == 85);
    assert(madeira_vrr_auto_step(&st, 90.0, 0, 1, 41.51, 1.5) == 75);

    // Hysteresis deadband in 75%: 80..95% MUST stay 75%
    for (int i = 0; i < 20; i++) {
        double g = (i & 1) ? 80.0 : 95.0;
        assert(madeira_vrr_auto_step(&st, g, 0, 1, 42.0 + i * 0.2, 1.5) == 75);
    }

    // GPU drops to 78% (< 80%, >= 70%) sustained 1.5s -> steps back to 85%
    assert(madeira_vrr_auto_step(&st, 78.0, 0, 1, 50.0, 1.5) == 75);
    assert(madeira_vrr_auto_step(&st, 78.0, 0, 1, 51.51, 1.5) == 85);

    // GPU drops to 65% (< 70%) sustained 1.5s -> steps back to 100%
    assert(madeira_vrr_auto_step(&st, 65.0, 0, 1, 60.0, 1.5) == 85);
    assert(madeira_vrr_auto_step(&st, 65.0, 0, 1, 61.51, 1.5) == 100);

    // Thermal serious (2) caps max rate to 85% even at low GPU load
    assert(madeira_vrr_auto_step(&st, 50.0, 2, 1, 70.0, 1.5) == 85);
    assert(madeira_vrr_auto_step(&st, 50.0, 2, 1, 75.0, 1.5) == 85);

    // Thermal critical (3) caps max rate to 75%
    assert(madeira_vrr_auto_step(&st, 50.0, 3, 1, 80.0, 1.5) == 75);
    assert(madeira_vrr_auto_step(&st, 50.0, 3, 1, 85.0, 1.5) == 75);

    // Thermal recovers to fair (1) at low GPU load -> returns to 100% after 1.5s dwell
    assert(madeira_vrr_auto_step(&st, 50.0, 1, 1, 90.0, 1.5) == 75);
    assert(madeira_vrr_auto_step(&st, 50.0, 1, 1, 91.51, 1.5) == 100);

    // Idle detection: 59 idle frames keep active; 60th enters sleep at 100%
    MadeiraVRRAutoState idle = {0};
    assert(madeira_vrr_auto_step(&idle, 92.0, 0, 1, 1.0, 1.5) == 75);
    for (int f = 1; f < MADEIRA_VRR_IDLE_FRAMES; f++) {
        int r = madeira_vrr_auto_step(&idle, 92.0, 0, 0, 1.0 + f * 0.016, 1.5);
        assert(r == 75 && idle.sleeping == 0);
    }
    int r60 = madeira_vrr_auto_step(&idle, 92.0, 0, 0, 2.5, 1.5);
    assert(r60 == 100 && idle.sleeping == 1);
    // Wakes cleanly on next eligible 3D pass
    int rWake = madeira_vrr_auto_step(&idle, 92.0, 0, 1, 3.0, 1.5);
    assert(idle.sleeping == 0 && idle.idle_frames == 0 && rWake == 100);
    assert(madeira_vrr_auto_step(&idle, 92.0, 0, 1, 4.51, 1.5) == 75);

    printf("PASS: pure-C VRR mode parser, hysteresis, dwell, thermal caps & 60-frame idle sleep\n");
    return 0;
}
''', encoding="utf-8")
        run("xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-I", HEADER.parent,
            c_test, "-o", tmp / "vrr_auto_test")
        run(tmp / "vrr_auto_test")

        # 2. Metal 3.0 MSL compile + iOS 18 arm64 ARC compile + relocatable link with FrameGen
        metal_file = tmp / "vrr.metal"
        metal_file.write_text(msl, encoding="utf-8")
        run("xcrun", "-sdk", "iphoneos", "metal", "-std=metal3.0", "-Wall", "-Wextra", "-Werror",
            "-c", metal_file, "-o", tmp / "vrr.air")
        run("xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=18.0",
            "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-c", SOURCE, "-o", tmp / "MadeiraVRR.o")
        run("xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=18.0",
            "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-c", FG_SOURCE, "-o", tmp / "MadeiraFrameGen.o")
        run("xcrun", "-sdk", "iphoneos", "ld", "-r", "-arch", "arm64",
            "-o", tmp / "vrr_fg.o", tmp / "MadeiraVRR.o", tmp / "MadeiraFrameGen.o")
        undefs = subprocess.check_output(["xcrun", "nm", "-u", str(tmp / "vrr_fg.o")], env=ENV, text=True)
        assert "_madeira_fg_set_vrr_gpu_meter" not in undefs, undefs
        print("PASS: Metal 3.0 MSL, iOS 18 arm64 ARC compile, and VRR+FrameGen relocatable link")

        # 3. Real Apple Silicon GPU verification & benchmark (first with MTL_DEBUG_LAYER=1, then clean)
        gpu_bin = tmp / "vrr-gpu"
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            "-DMADEIRA_VRR_HOST_TEST",
            SOURCE, GPU_TEST, "-framework", "Foundation", "-framework", "Metal",
            "-framework", "IOSurface",
            "-o", gpu_bin)
        debug = subprocess.run([str(gpu_bin)], env=dict(ENV, MTL_DEBUG_LAYER="1"),
                               stderr=subprocess.PIPE, text=True)
        print(debug.stderr, end="")
        assert debug.returncode == 0, debug.returncode
        assert "reject_mask=small|load|sdr_nodp|other other=color_store WxH=128x128" in debug.stderr
        assert "other=no_color WxH=800x600 mrt=0" in debug.stderr
        match = re.search(r"passes=39 count=\d+ sequence=([^\n]+)", debug.stderr)
        assert match and match[1].split(",") == [f"{i}:1@0" for i in range(1, 40)]
        assert re.search(r"diag_overflow=[1-9]\d* final=1", debug.stderr)
        captures = re.findall(r"^\[vrr-frame\] capture_seconds=(\d+) .*frame_capacity=(\d+)", debug.stderr, re.M)
        assert captures == [(seconds, "128") for seconds in ("30", "180", "5", "600", "30", "30")], captures
        assert re.search(r"sig=1 frame=1 cb=1 ordinal=1 first=1 count=600 .*id=[1-9a-f][0-9a-f]*,", debug.stderr)
        assert "diag_frames=1 signatures=1 representative_frames=1 diag_overflow=0 final=1" in debug.stderr
        counters = re.findall(r"rt_fail=0 skip_delta=\S+ ds_resolves=(\d+) load_seeds=(\d+)\n", debug.stderr)
        for pair in (("1", "0"), ("1", "2"), ("0", "1"), ("0", "2")):
            assert pair in counters, counters
        print("PASS: 600 distinct mip targets in one frame -> one signature, zero overflow")
        assert "diag_frames=128 signatures=128 representative_frames=128 diag_overflow=0 final=1" in debug.stderr
        run(gpu_bin)

        # 4. Exercise the Wine stdio buffer transitions on Darwin, using a real log descriptor.
        stderr_log = tmp / "darwin-stderr.log"
        with stderr_log.open("wb") as log:
            result = subprocess.run([str(gpu_bin), "--stderr-regression"], env=ENV, stderr=log)
        logged = stderr_log.read_text(encoding="utf-8")
        assert result.returncode == 0, logged
        assert "[stderr-test] line-buffered 133\n" in logged, logged
        assert "[stderr-test] lost" not in logged, logged
        before_clear, marker, _ = logged.partition("[stderr-test] recovered 133\n")
        assert marker, logged
        for expected in ("[vrr] mode=3 ", "[vrr-frame] capture_seconds=30 ", "[vrr-pass] sig=1 "):
            assert expected in before_clear, logged
        print("PASS: Darwin stderr ferror persists across dup2 and Wine buffer changes, drops unbuffered fprintf, "
              "and clears with clearerr; [vrr], [vrr-frame], [vrr-pass] all logged while ferror was set")

        # 5. Patch stack apply & reverse on clean dxmt archive
        sandbox = tmp / "dxmt"
        sandbox.mkdir()
        archive_bytes = subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "archive", "HEAD"])
        run("tar", "-xf", "-", "-C", sandbox, input=archive_bytes)
        patches = sorted(PATCH_DIR.glob("*.patch"))
        assert any(p.name == "0009-metal-vrr-hooks.patch" for p in patches)
        assert any(p.name == "0010-ios-frame-gpu-span.patch" for p in patches)
        for p in patches:
            run("git", "apply", "--check", p, cwd=sandbox)
            run("git", "apply", p, cwd=sandbox)
        patched = (sandbox / "src/winemetal/unix/winemetal_unix.c").read_text(encoding="utf-8")
        completion = re.search(r"if \(madeira_frame_hooks_on\(\)\) \{\n"
                               r"    atomic_fetch_add_explicit\(&g_madeira_cmdbuf_inflight.*?\n  \}",
                               patched, re.S)[0]
        assert completion.count("addCompletedHandler:") == 1
        assert completion.count("ios_frame_gpu_span(start_s, end_s)") == 1
        assert "if (valid) ios_frame_gpu_span" in completion
        for sym in (
            "madeira_vrr_prepare_render_pass",
            "madeira_vrr_register_encoder",
            "madeira_vrr_note_store_actions",
            "madeira_vrr_after_end_encoding",
            "madeira_vrr_on_commit",
            "madeira_vrr_on_present",
        ):
            assert sym in patched, f"missing {sym} in patched winemetal_unix.c"
        for p in reversed(patches):
            run("git", "apply", "--reverse", "--check", p, cwd=sandbox)
            run("git", "apply", "--reverse", p, cwd=sandbox)

    # Verify dxmt submodule is clean and libdxmt_combined.a references all VRR hooks
    dxmt_dirty = subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"], text=True).strip()
    assert not dxmt_dirty, f"dxmt submodule is dirty: {dxmt_dirty}"

    archive_path = ARCHIVE
    if not archive_path.exists():
        # In an isolated git worktree, gitignored build artifacts live in the common checkout.
        common_git = subprocess.check_output(
            ["git", "-C", str(ROOT), "rev-parse", "--git-common-dir"], text=True
        ).strip()
        cand = Path(common_git).resolve().parent / "app/Madeira/libdxmt_combined.a"
        if cand.exists():
            archive_path = cand

    nm_out = subprocess.check_output(["xcrun", "nm", "-u", str(archive_path)], env=ENV, text=True)
    for sym in (
        "_madeira_vrr_prepare_render_pass",
        "_madeira_vrr_register_encoder",
        "_madeira_vrr_note_store_actions",
        "_madeira_vrr_after_end_encoding",
        "_madeira_vrr_on_commit",
        "_madeira_vrr_on_present",
        "_ios_frame_gpu_span",
    ):
        assert sym in nm_out, f"missing {sym} in {archive_path}"

    print("PASS: VRR controller, meter, configurable diagnostics, Metal GPU, patch stack 0001–0010, archive hooks, UI and localization")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
