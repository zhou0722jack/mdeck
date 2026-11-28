#!/usr/bin/env python3
"""Verify production VM scanning on Mach, plus the real iOS Swift view."""
from pathlib import Path
import os
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
project = (root / "app/Madeira.xcodeproj/project.pbxproj").read_text()
identifiers = re.findall(r"^\s*([A-F0-9]+) /\*[^\n]*\*/ = \{", project, re.M)
assert len(identifiers) == len(set(identifiers)), "Duplicate Xcode object identifiers can silently omit sources"
for name in ("AddressSpaceScan.swift", "AddressSpaceScan.c"):
    assert project.count(f"/* {name} in Sources */") == 2, name
env = dict(os.environ)
env.setdefault("DEVELOPER_DIR", "/Applications/Xcode-beta.app/Contents/Developer")

def run(args):
    subprocess.run(args, env=env, check=True, cwd=root)

with tempfile.TemporaryDirectory(prefix="madeira-address-scan-") as directory:
    work = Path(directory)
    binary = work / "check"
    run(["xcrun", "--sdk", "macosx", "clang", "-Wall", "-Wextra", "-Werror", "-g",
         "-fsanitize=address,undefined", "tests/host/fixtures/AddressSpaceScanCheck.c", "-o", str(binary)])
    run([str(binary)])
    run(["xcrun", "--sdk", "iphoneos", "clang", "-arch", "arm64", "-miphoneos-version-min=18.0",
         "-Wall", "-Wextra", "-Werror", "-c", str(app / "AddressSpaceScan.c"), "-o", str(work / "scan.o")])
    # The log sink is the only app service this self-contained production view uses.
    stubs = work / "LogStore.swift"
    stubs.write_text("final class LogStore { static let shared = LogStore(); func log(_ text: String) {} }\n")
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], env=env, text=True).strip()
    run(["xcrun", "swiftc", "-typecheck", "-target", "arm64-apple-ios18.0", "-sdk", sdk,
         "-import-objc-header", str(app / "AddressSpaceScan.h"), str(app / "AddressSpaceScan.swift"),
         str(app / "Localization.swift"), str(stubs)])
print("PASS native scanner and production iOS view")
