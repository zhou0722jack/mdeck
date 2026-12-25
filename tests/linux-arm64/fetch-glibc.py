#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch a minimal Debian arm64 directory for NativeGuest tests, without installing packages."""
import argparse
import hashlib
import io
import os
from pathlib import Path
import tarfile
import urllib.request


# Sizes and SHA-256 from Debian bookworm/main/binary-arm64/Packages.xz.
LIB = "lib/aarch64-linux-gnu/"
LOADER = "ld-linux-aarch64.so.1"
PACKAGES = [
    ("g/glibc/libc6_2.36-9+deb12u14_arm64.deb", 2324660,
     "01f4330719fd4f65580e16ea5a0527f372fca750e8f588d26deaf09f2d3b1cf4",
     [LIB + name for name in (LOADER, "libc.so.6", "libm.so.6", "libpthread.so.0")]),
    ("g/glibc/libc6-dev_2.36-9+deb12u14_arm64.deb", 1435692,
     "8bc395bf2ee9939f1a6ae395f974cffdcf541d98f99adfe89ce7e4bef36d159e",
     ["usr/" + LIB + name for name in ("Scrt1.o", "crti.o", "crtn.o")]),
    ("d/dash/dash_0.5.12-2_arm64.deb", 88808,
     "c1358e2a8054eb93efd460adf480224a16ea9e0b4d7b4c6cbcf8c8c91902a1d7",
     ["bin/dash"]),
    ("c/coreutils/coreutils_9.1-1_arm64.deb", 2815252,
     "ec8f090a14c684879dce251254d8d9ed0876d4480f750d5807ef04e5435e1c4d",
     ["bin/true", "bin/false", "bin/echo"]),
    ("b/busybox/busybox-static_1.35.0-4+deb12u1+b1_arm64.deb", 822236,
     "732c9135564fc71337e0e05fb4da4d11e6c28c1834bce3e405e575afef2a52f5",
     ["bin/busybox"]),
]


def data_archive(deb):
    # Debian ar headers are 60 bytes, with even-padded member data.
    offset = 8
    while offset + 60 <= len(deb):
        header = deb[offset:offset + 60]
        offset += 60
        size = int(header[48:58])
        if header[:16].rstrip(b" /") == b"data.tar.xz":
            return io.BytesIO(deb[offset:offset + size])
        offset += size + size % 2
    raise SystemExit("Missing data.tar.xz in Debian package")


def fetch():
    files = {}
    for name, size, digest, members in PACKAGES:
        url = "https://deb.debian.org/debian/pool/main/" + name
        with urllib.request.urlopen(url, timeout=45) as response:
            deb = response.read(size + 1)
        if len(deb) != size or hashlib.sha256(deb).hexdigest() != digest:
            raise SystemExit(f"Debian package size or SHA-256 mismatch: {name}")
        with tarfile.open(fileobj=data_archive(deb), mode="r:xz") as tar:
            for path in members:
                info = tar.getmember("./" + path)
                if not info.isfile():
                    raise SystemExit(f"Expected regular file: {path}")
                files[path] = tar.extractfile(info).read(), info.mode & 0o777
        print(f"Verified {name}")
    # Copy aliases so creating the fixture does not require Windows symlink privileges.
    files["lib/" + LOADER] = files[LIB + LOADER]
    files["bin/sh"] = files["bin/dash"]
    files["etc/os-release"] = (
        b'NAME="NativeGuest"\nID=nativeguest\nPRETTY_NAME="NativeGuest ARM64"\n', 0o644)
    return files


def install_fixture(root, files):
    if root.is_symlink() or root.resolve().parent == root.resolve():
        raise SystemExit(f"Choose a dedicated guest directory: {root}")
    root = root.resolve()
    pending = []
    for name, (data, mode) in files.items():
        path = root / name
        if path.resolve() != path or path.is_symlink():
            raise SystemExit(f"Refusing redirected output: {path}")
        if path.exists():
            if not path.is_file() or path.stat().st_size != len(data) or path.read_bytes() != data:
                raise SystemExit(f"Refusing to overwrite existing file: {path}")
        else:
            pending.append((path, data, mode))
    for path, data, mode in pending:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(data)
        if os.name != "nt":
            path.chmod(mode)
    print(f"Ready: {len(files)} files in {root}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="dedicated guest root outside the source tree")
    args = parser.parse_args()
    install_fixture(args.directory, fetch())


if __name__ == "__main__":
    main()
