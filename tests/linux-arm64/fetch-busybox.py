#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Opt-in fixtures. Usage: python3 fetch-busybox.py DIRECTORY [--musl]"""
import argparse
import hashlib
import io
from pathlib import Path
import tarfile
import urllib.request


# Debian bookworm/main/binary-arm64/Packages.xz, busybox-static 1:1.35.0-4+deb12u1+b1.
URL = ("https://deb.debian.org/debian/pool/main/b/busybox/"
       "busybox-static_1.35.0-4+deb12u1+b1_arm64.deb")
DEB_SIZE = 822236
DEB_SHA256 = "732c9135564fc71337e0e05fb4da4d11e6c28c1834bce3e405e575afef2a52f5"
ELF_SHA256 = "61781806ad3650b0b9d2b3fc6971e2bffdca967af1a95375abd0578bafff14fb"


def extract_elf(deb, deb_size, deb_sha, member, elf_sha):
    if len(deb) != deb_size or hashlib.sha256(deb).hexdigest() != deb_sha:
        raise SystemExit("Debian package size or SHA-256 mismatch")
    # A .deb is an ar archive with even-padded entries and 60-byte headers.
    pos = 8
    while pos + 60 <= len(deb):
        header = deb[pos:pos + 60]
        pos += 60
        size = int(header[48:58])
        if header[:16].rstrip(b" /") == b"data.tar.xz":
            with tarfile.open(fileobj=io.BytesIO(deb[pos:pos + size]), mode="r:xz") as tar:
                data = tar.extractfile(member).read()
            if hashlib.sha256(data).hexdigest() != elf_sha:
                raise SystemExit("ELF SHA-256 mismatch")
            return data
        pos += size + size % 2
    raise SystemExit("Missing data.tar.xz in Debian archive")


def fetch(target, url, deb_size, deb_sha, member, elf_sha):
    if target.exists():
        if hashlib.sha256(target.read_bytes()).hexdigest() != elf_sha:
            raise SystemExit(f"Refusing to replace existing file: {target}")
    else:
        with urllib.request.urlopen(url, timeout=45) as response:
            data = extract_elf(response.read(deb_size + 1), deb_size, deb_sha, member, elf_sha)
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as output:
            output.write(data)
    print(f"{elf_sha}  {target}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="output directory outside the source tree")
    parser.add_argument("--musl", action="store_true", help="also fetch arm64 musl libc and loader")
    args = parser.parse_args()
    dest = args.directory.resolve()
    fetch(dest / "busybox", URL, DEB_SIZE, DEB_SHA256, "./bin/busybox", ELF_SHA256)
    if args.musl:
        fetch(dest / "libc.so", "https://deb.debian.org/debian/pool/main/m/musl/musl_1.2.3-1_arm64.deb",
              391916, "6ccf2bf0f479b00411cb8e1eeb048e648718170db5d63bbb4bf4a89350b81468",
              "./lib/aarch64-linux-musl/libc.so",
              "4fe353b2b485ffc2905b400ca8ab364b88d402ca11adec3553cb5f8928bb01b9")


if __name__ == "__main__":
    main()
