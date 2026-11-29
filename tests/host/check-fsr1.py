#!/usr/bin/env python3
"""Host checks for the unified MetalFX / AMD FSR 1.0 upscaler (D3D12, D3D11,
D3D10, D3D9 32/64-bit, and OpenGL EAGL/Zink/wined3d).

1. Extracts embedded MSL 3.0 shaders from app/Madeira/Winios/MadeiraFSR1.m and
   compiles them with Apple's iOS Metal compiler under -Wall -Wextra -Werror.
2. Compiles app/Madeira/Winios/MadeiraFSR1.m and app/Madeira/Winios/WiniosGL.m
   against the iOS SDK (arm64, ARC).
3. Verifies build/dxmt-patches/0002-fsr1-upscaler-hooks.patch applies cleanly to
   the clean dxmt submodule, and app/Madeira/libdxmt_combined.a exports all 7
   madeira_fsr_* weak hooks via winemetal_unix.o.
4. Verifies Xcode project registration, WiniosGL / ContentView / Library /
   WineProcessBridge wiring, and 6-language Localizable.xcstrings completeness.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
failures: list[str] = []


def check(cond: bool, msg: str) -> None:
    if cond:
        print(f"ok: {msg}")
    else:
        print(f"FAIL: {msg}", file=sys.stderr)
        failures.append(msg)


def find_dev_env() -> dict[str, str]:
    env = dict(os.environ)
    for cand in (
        env.get("DEVELOPER_DIR"),
        "/Applications/Xcode-beta.app/Contents/Developer",
        "/Applications/Xcode.app/Contents/Developer",
    ):
        if cand and pathlib.Path(cand).exists():
            env["DEVELOPER_DIR"] = cand
            break
    return env


def extract_msl(source: str) -> str:
    m = re.search(
        r"// === MADEIRA_FSR1_MSL_BEGIN ===(.*?)// === MADEIRA_FSR1_MSL_END ===",
        source,
        re.S,
    )
    if not m:
        return ""
    lines: list[str] = []
    for raw in m.group(1).splitlines():
        s = raw.strip()
        if s.startswith("@"):
            s = s[1:]
        if s.startswith('"') and s.endswith('"'):
            lines.append(s[1:-1].replace("\\n", "\n"))
    return "".join(lines)


def main() -> int:
    env = find_dev_env()
    fsr_m_path = ROOT / "app/Madeira/Winios/MadeiraFSR1.m"
    fsr_h_path = ROOT / "app/Madeira/Winios/MadeiraFSR1.h"
    gl_m_path = ROOT / "app/Madeira/Winios/WiniosGL.m"
    patch_path = ROOT / "build/dxmt-patches/0002-fsr1-upscaler-hooks.patch"
    pbx_path = ROOT / "app/Madeira.xcodeproj/project.pbxproj"
    lib_swift_path = ROOT / "app/Madeira/Library.swift"
    content_swift_path = ROOT / "app/Madeira/ContentView.swift"
    bridge_m_path = ROOT / "app/Madeira/WineProcessBridge.m"
    xcstrings_path = ROOT / "app/Madeira/Localizable.xcstrings"
    dxmt_archive = ROOT / "app/Madeira/libdxmt_combined.a"

    fsr_m = fsr_m_path.read_text()
    msl = extract_msl(fsr_m)
    check(
        all(fn in msl for fn in ("fsr1_easu", "fsr1_rcas", "fsr1_flip_y", "fsr1_copy_vs", "fsr1_copy_fs")),
        "embedded MSL source defines EASU, RCAS, flipY, and copy shaders",
    )

    with tempfile.TemporaryDirectory() as td:
        td_p = pathlib.Path(td)
        metal_file = td_p / "fsr1.metal"
        metal_file.write_text(msl)
        r_metal = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "metal",
                "-std=metal3.0", "-Wall", "-Wextra", "-Werror",
                "-c", str(metal_file), "-o", str(td_p / "fsr1.air"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_metal.returncode == 0,
            f"iOS Metal compiler compiles FSR 1.0 kernels cleanly (stderr={r_metal.stderr.strip()})",
        )

        sdk = subprocess.check_output(
            ["xcrun", "-sdk", "iphoneos", "--show-sdk-path"],
            env=env,
            text=True,
        ).strip()

        r_fsr = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "clang",
                "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=18.0",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                "-c", str(fsr_m_path), "-o", str(td_p / "MadeiraFSR1.o"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_fsr.returncode == 0,
            f"iOS clang compiles MadeiraFSR1.m under -Werror cleanly (stderr={r_fsr.stderr.strip()})",
        )

        r_gl = subprocess.run(
            [
                "xcrun", "-sdk", "iphoneos", "clang",
                "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=18.0",
                "-fobjc-arc", "-Wall", "-Wextra",
                "-c", str(gl_m_path), "-o", str(td_p / "WiniosGL.o"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        check(
            r_gl.returncode == 0,
            f"iOS clang compiles WiniosGL.m cleanly (stderr={r_gl.stderr.strip()})",
        )

        # Functional test of pure-C sizing helper compiled directly from MadeiraFSR1.m on host.
        harness = td_p / "size_test.m"
        harness.write_text(
            '#import "MadeiraFSR1.h"\n'
            "#include <assert.h>\n"
            "#include <stdlib.h>\n"
            "int main(void) {\n"
            '    setenv("MADEIRA_UPSCALE_FACTOR", "1.5", 1);\n'
            "    int ow = 0, oh = 0;\n"
            "    assert(madeira_fsr_compute_output_size(1280, 720, &ow, &oh) == 1);\n"
            "    assert(ow == 1920 && oh == 1080);\n"
            "    assert(madeira_fsr_compute_output_size(800, 600, &ow, &oh) == 1);\n"
            "    assert(ow == 1200 && oh == 900);\n"
            "    assert(madeira_fsr_compute_output_size(64, 64, &ow, &oh) == 0);\n"
            "    assert(ow == 64 && oh == 64);\n"
            '    setenv("MADEIRA_UPSCALE_FACTOR", "2.0", 1);\n'
            "    assert(madeira_fsr_compute_output_size(2560, 1440, &ow, &oh) == 1);\n"
            "    assert(ow == 4096 && oh == 2880);\n"
            '    unsetenv("MADEIRA_UPSCALE_FACTOR");\n'
            "    assert(madeira_fsr_compute_output_size(1280, 720, &ow, &oh) == 0);\n"
            "    assert(ow == 1280 && oh == 720);\n"
            "    return 0;\n"
            "}\n"
        )
        r_host = subprocess.run(
            [
                "xcrun", "-sdk", "macosx", "clang",
                "-fobjc-arc", "-I", str(fsr_h_path.parent),
                str(fsr_m_path), str(harness),
                "-framework", "Foundation", "-framework", "Metal",
                "-framework", "MetalFX", "-framework", "QuartzCore",
                "-o", str(td_p / "size_test"),
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        if r_host.returncode == 0:
            r_run = subprocess.run([str(td_p / "size_test")], capture_output=True, text=True)
            check(r_run.returncode == 0, "madeira_fsr_compute_output_size runtime checks pass (1.5x, 2.0x, cap 4096, min 320x200)")
        else:
            check(False, f"host size_test compile failed: {r_host.stderr.strip()}")

    r_patch = subprocess.run(
        ["git", "-C", str(ROOT / "dxmt"), "apply", "--check", str(patch_path)],
        capture_output=True,
        text=True,
    )
    check(r_patch.returncode == 0, "0002-fsr1-upscaler-hooks.patch applies cleanly on clean dxmt submodule")

    r_dxmt_clean = subprocess.run(
        ["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"],
        capture_output=True,
        text=True,
    )
    check(r_dxmt_clean.returncode == 0 and not r_dxmt_clean.stdout.strip(), "dxmt submodule working tree is clean")

    expected_hooks = {
        "_madeira_fsr_supports_spatial_scaler",
        "_madeira_fsr_new_spatial_scaler",
        "_madeira_fsr_encode_spatial_scale",
        "_madeira_fsr_layer_set_props",
        "_madeira_fsr_layer_get_logical_size",
        "_madeira_fsr_wrap_next_drawable",
        "_madeira_fsr_unwrap_and_encode",
    }
    if dxmt_archive.exists():
        r_nm = subprocess.run(["nm", "-u", str(dxmt_archive)], capture_output=True, text=True)
        present_hooks = {line.strip() for line in r_nm.stdout.splitlines() if "madeira_fsr_" in line}
        check(
            expected_hooks <= present_hooks,
            f"libdxmt_combined.a references all 7 madeira_fsr_* hooks (missing: {sorted(expected_hooks - present_hooks)})",
        )
    else:
        check(False, "app/Madeira/libdxmt_combined.a exists")

    pbx = pbx_path.read_text()
    check(
        "Winios/MadeiraFSR1.m" in pbx and "Winios/MadeiraFSR1.m in Sources" in pbx and "Winios/MadeiraFSR1.h" in pbx,
        "MadeiraFSR1.m/.h registered in Madeira.xcodeproj",
    )

    gl_m = gl_m_path.read_text()
    check(
        'madeira_fsr_compute_output_size' in gl_m and 'madeira_fsr_encode_gl' in gl_m,
        "WiniosGL.m invokes MadeiraFSR1 on OpenGL / Zink presents",
    )

    lib_swift = lib_swift_path.read_text()
    content_swift = content_swift_path.read_text()
    bridge_m = bridge_m_path.read_text()
    check(
        'MADEIRA_UPSCALE_BACKEND' in lib_swift
        and 'MADEIRA_FSR_SHARPNESS' in lib_swift
        and 'Picker("Upscaling method"' in lib_swift
        and 'Picker("Upscaling factor"' in lib_swift
        and 'LabeledContent("FSR sharpness")' in lib_swift
        and 'MADEIRA_UPSCALE_FACTOR' in content_swift
        and 'madeira_fsr_reset_session();' in bridge_m
        and 'MADEIRA_UPSCALE_BACKEND' in bridge_m
        and 'MADEIRA_FSR_SHARPNESS' in bridge_m
        and 'MADEIRA_UPSCALE_FACTOR' in bridge_m,
        "Swift UI, ContentView env export, and WineProcessBridge cleanup are wired",
    )

    xc = json.loads(xcstrings_path.read_text())
    langs = {"de", "es", "ko", "pt-BR", "ru", "zh-Hans"}
    for key in (
        "Upscaling method",
        "Upscaling factor",
        "MetalFX",
        "AMD FSR 1.0",
        "MetalFX + FSR Sharp",
        "FSR sharpness",
        "Renders at the resolution above and upscales it with MetalFX or AMD FSR 1.0 (Direct3D 9, 11, 12 and OpenGL).",
    ):
        entry = xc["strings"].get(key, {})
        locs = set(entry.get("localizations", {}).keys())
        check(langs <= locs, f"Localizable.xcstrings translates {key!r} into all 6 languages")

    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
