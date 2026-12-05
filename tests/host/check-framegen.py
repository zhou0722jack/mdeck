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
    for token in ("madeira_fg_pacing_v2(", "madeira_fg_pacing(", "madeira_fg_decoupled_times(", "madeira_fg_adaptive_sample(", "void madeira_fg_release_memory(void);"):
        assert token in header, f"missing {token} in MadeiraFrameGen.h"
    for token in (
        "#if TARGET_OS_IOS",
        "#import <UIKit/UIKit.h>",
        "UIApplicationDidReceiveMemoryWarningNotification",
        "void madeira_fg_release_memory(void)",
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
    ):
        assert token in source, f"missing {token} in MadeiraFrameGen.m"
    block = source.split("// === MADEIRA_FRAMEGEN_MSL_BEGIN ===")[1].split("// === MADEIRA_FRAMEGEN_MSL_END ===")[0]
    msl = "".join(ast.literal_eval(line.strip().removesuffix(";"))
                  for line in block.splitlines() if line.lstrip().startswith('"'))
    names = re.findall(r"(?:kernel|vertex|fragment)\s+\w+\s+(fg_\w+)\(", msl)
    assert len(names) == 12, names
    for expected in ("fg_luma_down", "fg_hud_dilate", "fg_motion_upsample", "fg_adaptive_synth"):
        assert expected in names, names
    with tempfile.TemporaryDirectory(prefix="madeira-framegen-") as tmp:
        tmp = Path(tmp)
        metal = tmp / "framegen.metal"
        metal.write_text(msl)
        run("xcrun", "-sdk", "iphoneos", "metal", "-std=metal3.0", "-Wall", "-Wextra", "-Werror", "-c", metal, "-o", tmp / "framegen.air")
        run("xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=18.0",
            "-fobjc-arc", "-fsyntax-only", "-Wall", "-Wextra", "-Werror", SOURCE)
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            SOURCE, ROOT / "tests/host/framegen-gpu.m", "-framework", "Foundation", "-framework", "Metal",
            "-framework", "MetalFX", "-framework", "QuartzCore", "-o", tmp / "gpu")
        run(tmp / "gpu")
        sandbox = tmp / "dxmt"
        sandbox.mkdir()
        archive = subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "archive", "HEAD"])
        run("tar", "-xf", "-", "-C", sandbox, input=archive)
        for patch in sorted((ROOT / "build/dxmt-patches").glob("*.patch")):
            run("git", "apply", "--check", patch, cwd=sandbox)
            run("git", "apply", patch, cwd=sandbox)
        symbols = subprocess.check_output(["xcrun", "nm", "-u", str(ROOT / "build/dxmt-ios/libdxmt_combined.a")], env=ENV, text=True)
        for hook in ("enabled", "layer_props", "present"):
            assert "_madeira_fg_hook_" + hook in symbols
    assert not subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"], text=True)
    print("PASS: exact production shaders, iOS ARC, native Metal GPU, pacer, patch stack, archive hooks")


if __name__ == "__main__":
    main()
