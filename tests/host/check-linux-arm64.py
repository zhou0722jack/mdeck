#!/usr/bin/env python3
"""Build real static AArch64 fixtures and exercise the same C core as Debug iOS."""
import argparse
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "integration/LinuxArm64"
TESTS = ROOT / "tests/linux-arm64"
ENTRIES = "_start loop write_rx exec_rw bad_ptr unknown tls".split()


def tool(name):
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"Missing {name} (install LLVM Clang and LLD)")
    return path


def run(*args):
    subprocess.run(args, check=True, timeout=45)


def check_swift(tmp, clang):
    # Run the app's non-UI diagnostic with the host page-size API.
    source = (ROOT / "app/Madeira/LinuxArm64Diagnostic.swift").read_text(encoding="utf-8")
    runner = source[source.index("private func runLinuxArm64Sample()"):source.rindex("#endif")]
    imports = "import Foundation\n"
    cflags = []
    if os.name == "nt":
        imports += ("import WinSDK\nfunc getpagesize() -> DWORD { var i = SYSTEM_INFO(); "
                    "GetSystemInfo(&i); return i.dwPageSize }\n")
        cflags.append("-fms-runtime-lib=dll")
    else:
        imports += "#if canImport(Darwin)\nimport Darwin\n#else\nimport Glibc\n#endif\n"
    main = tmp / "main.swift"
    main.write_text(imports + runner + '\nlet report = runLinuxArm64Sample()\nprint(report)\n'
                    'precondition(report.contains("PASS") && report.contains("20/20"))\n',
                    encoding="utf-8")
    objects = []
    for src in sorted(CORE.glob("*.c")):
        obj = tmp / (src.stem + ".o")
        run(clang, "-std=c11", *cflags, "-c", src, "-o", obj)
        objects.append(obj)
    exe = tmp / ("swift-check.exe" if os.name == "nt" else "swift-check")
    run(tool("swiftc"), "-swift-version", "5", "-import-objc-header", CORE / "NativeGuest.h",
        main, *objects, "-o", exe)
    run(exe)


def embedded_sample(fixtures):
    # Keep just the program headers and their file-backed bytes. Drop toolchain
    # comments, section metadata and symbols to make the Debug input reproducible.
    image = fixtures[0].read_bytes()
    assert image[:7] == b"\x7fELF\x02\x01\x01"
    assert struct.unpack_from("<HH", image, 16) == (2, 183)
    assert struct.unpack_from("<QQ", image, 24) == (0x960000, 64)
    assert struct.unpack_from("<HH", image, 54) == (56, 2)
    data = bytearray(image[:176])
    data[40:48] = bytes(8)
    data[58:64] = bytes(6)
    for ph, addr, flags, mem in [(64, 0x960000, 5, 0x9e8), (120, 0x962540, 6, 24)]:
        kind, perms, off, va, _, size, memsz, align = struct.unpack_from("<II6Q", image, ph)
        assert (kind, perms, va, memsz, align) == (1, flags, addr, mem, 4096)
        assert off >= len(data) and off + size <= len(image)
        data.extend(bytes(off - len(data)))
        data.extend(image[off:off + size])
    lines = [
        "// SPDX-License-Identifier: GPL-3.0-or-later",
        "// Generated from tests/linux-arm64/guest.S by check-linux-arm64.py --update-sample.",
        "",
        f"static const uint8_t sample[{len(data)}] = {{",
    ]
    for i in range(0, len(data), 12):
        part = data[i:i+12]
        if any(part):
            lines.append(f"    [{i}] = " + ", ".join(f"0x{x:02x}" for x in part) + ",")
    lines += ["};", "", "static const uint64_t entries[] = {"]
    for fixture in fixtures:
        other = fixture.read_bytes()
        if other[:24] != image[:24] or other[32:] != image[32:]:
            raise SystemExit(f"Unexpected ELF differences in {fixture.name}")
        entry, = struct.unpack_from("<Q", other, 24)
        key = "HELLO" if fixture.stem == "_start" else fixture.stem.upper()
        lines.append(f"    [NG_{key}] = 0x{entry:x},")
    lines += ["};", ""]
    return "\n".join(lines)


def main():
    if not __debug__:
        raise SystemExit("Run without python -O so fixture checks are enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update-sample", action="store_true", help="refresh the embedded Debug sample")
    parser.add_argument("--swift", action="store_true", help="exercise the Swift diagnostic without SwiftUI")
    options = parser.parse_args()
    clang, linker = tool("clang"), tool("ld.lld")
    with tempfile.TemporaryDirectory(prefix="nativeguest-") as tmp:
        tmp = Path(tmp)
        obj = tmp / "guest.o"
        run(clang, "--target=aarch64-linux-gnu", "-c", TESTS / "guest.S", "-o", obj)
        fixtures = [tmp / (name + ".elf") for name in ENTRIES]
        for path in fixtures:
            run(linker, "-z", "max-page-size=4096", "-T", TESTS / "fixture.ld",
                "-e", path.stem, "--build-id=none", "--no-relax", obj, "-o", path)
        target = CORE / "NGSampleData.inc"
        generated = embedded_sample(fixtures)
        if options.update_sample:
            target.write_bytes(generated.encode("utf-8"))
        if target.read_text(encoding="utf-8") != generated:
            raise SystemExit("Debug sample differs from guest.S. Review and run --update-sample.")
        for name in ("check-memory", "check-cpu", "check-session"):
            exe = tmp / (name + (".exe" if os.name == "nt" else ""))
            run(clang, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                "-I", CORE, TESTS / (name + ".c"), *sorted(CORE.glob("*.c")), "-o", exe)
            run(exe, *(fixtures if name == "check-session" else []))
        if options.swift:
            check_swift(tmp, clang)


if __name__ == "__main__":
    main()
