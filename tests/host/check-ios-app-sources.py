#!/usr/bin/env python3
"""Type-check the complete iPhoneOS Swift target against the production C bridge.

The host tests deliberately extract and stub individual app routines. This pass
also compiles their real callers, before a runtime build or an IPA is requested.
"""
import plistlib
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
project = root / "app/Madeira.xcodeproj/project.pbxproj"
objects = plistlib.loads(subprocess.check_output(
    ["plutil", "-convert", "xml1", "-o", "-", str(project)]))["objects"]
target = objects["A5000001"]
phase, = (objects[k] for k in target["buildPhases"]
          if objects[k]["isa"] == "PBXSourcesBuildPhase")
paths = [app / objects[objects[key]["fileRef"]]["path"] for key in phase["files"]]
assert len(paths) == len(set(paths)), "duplicate source in Madeira target"
for source in paths:
    assert source.is_file(), source
swift = [path for path in paths if path.suffix == ".swift"]
tracked = subprocess.check_output(
    ["git", "ls-files", "-z", "--", "app/Madeira/*.swift"], cwd=root).decode().split("\0")
missing = {root / name for name in tracked if name} - set(swift)
assert not missing, f"Swift files missing from Madeira target: {sorted(missing)}"

sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
common = ["-target", "arm64-apple-ios18.0"]
# FEXBridge.mm depends on generated FEX headers. The native build compiles
# that implementation and the Metal sources after their inputs are available.
for suffix, flags in [(".m", ["-fobjc-arc"]), (".c", [])]:
    sources = [path for path in paths if path.suffix == suffix]
    assert sources
    subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-fsyntax-only",
                    *common, "-isysroot", sdk, "-fmodules", "-fblocks", "-DDEBUG=1",
                    *flags, *sources], check=True, cwd=root)
    print(f"PASS iPhoneOS syntax: {len(sources)} {suffix} files", flush=True)

subprocess.run(["xcrun", "--sdk", "iphoneos", "swiftc", "-typecheck",
                "-module-name", "Madeira", "-parse-as-library", "-swift-version", "5",
                "-DDEBUG", "-Xcc", "-DDEBUG=1", "-enable-bare-slash-regex",
                "-sdk", sdk, *common, "-import-objc-header", app / "Madeira-Bridging-Header.h",
                *swift], cwd=root, check=True)
print(f"PASS iPhoneOS arm64: all {len(swift)} Madeira Swift sources and the production bridge")
