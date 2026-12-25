#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Cross-link an ARM64 runtime probe against local Debian musl or glibc."""
import argparse
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile


def tool(name):
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"Missing {name} (install LLVM Clang and LLD)")
    return path


def verify(image, interp, tls):
    if image[:7] != b"\x7fELF\x02\x01\x01" or struct.unpack_from("<HH", image, 16) != (3, 183):
        raise SystemExit("Expected an AArch64 PIE")
    offset, = struct.unpack_from("<Q", image, 32)
    stride, count = struct.unpack_from("<HH", image, 54)
    segments = {}
    for i in range(count):
        kind, _, pos, _, _, size, _, _ = struct.unpack_from("<II6Q", image, offset + stride * i)
        segments[kind] = image[pos:pos + size]
    if segments.get(3) != interp.encode() + b"\0" or (tls and not segments.get(7)) or not segments.get(2):
        raise SystemExit("Invalid guest interpreter, TLS or dynamic segment")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path, help="musl fixture directory or glibc root")
    parser.add_argument("output", type=Path, help="guest ELF destination")
    parser.add_argument("--glibc", action="store_true", help="use Debian glibc and its CRT")
    parser.add_argument("--probe", choices=["pthread", "fork", "dlopen", "signal"], default="pthread")
    args = parser.parse_args()
    if not args.glibc and args.probe != "pthread":
        parser.error("fork, dlopen and signal probes require --glibc")
    root = args.fixtures.resolve()
    source = Path(__file__).with_name(args.probe + "-hello.c")
    with tempfile.TemporaryDirectory(prefix="ng-pthread-") as tmp:
        obj, elf = Path(tmp) / "sample.o", Path(tmp) / "sample"
        flags = []
        if args.glibc:
            flags.append("-DNG_GLIBC=1")
            interp = "/lib/ld-linux-aarch64.so.1"
            crt = root / "usr/lib/aarch64-linux-gnu"
            libc = root / "lib/aarch64-linux-gnu/libc.so.6"
            inputs = [crt / "Scrt1.o", crt / "crti.o", obj, libc, crt / "crtn.o"]
        else:
            interp = "/lib/ld-musl-aarch64.so.1"
            inputs = [obj, "-L", root, "-lc"]
        subprocess.run([tool("clang"), "--target=aarch64-linux-gnu", "-fPIE", "-O2", "-std=c11",
                        "-Wall", "-Wextra", "-Werror", "-ffreestanding", *flags,
                        "-c", source, "-o", obj], check=True)
        subprocess.run([tool("ld.lld"), "-pie", "--dynamic-linker", interp,
                        *inputs, "-o", elf], check=True)
        image = elf.read_bytes()
        verify(image, interp, args.probe != "dlopen")
        if args.output.is_symlink():
            raise SystemExit("Expected a regular output file")
        args.output.write_bytes(image)
        if os.name != "nt":
            args.output.chmod(0o755)


if __name__ == "__main__":
    main()
