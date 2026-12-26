#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Rebuild or check the embedded P3.6 guest ELF with LLVM Clang and LLD."""
import argparse
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
TARGET = HERE.parents[1] / "integration/LinuxArm64/NGJITSample.inc"


def sample(tmp):
    obj, elf = tmp / "p36.o", tmp / "p36"
    subprocess.run(["clang", "--target=aarch64-linux-gnu", "-c", HERE / "p36.S",
                    "-o", obj], check=True, timeout=30)
    subprocess.run([shutil.which("ld.lld") or "ld.lld", "-static", "-z", "max-page-size=4096", "--build-id=none",
                    "-e", "_start", obj, "-o", elf], check=True, timeout=30)
    image = bytearray(elf.read_bytes())
    if image[:7] != b"\x7fELF\x02\x01\x01" or struct.unpack_from("<HH", image, 16) != (2, 183):
        raise SystemExit("Expected an AArch64 little-endian ET_EXEC file")
    entry, phoff = struct.unpack_from("<QQ", image, 24)
    stride, count = struct.unpack_from("<HH", image, 54)
    end = phoff + count * stride
    executable = False
    for i in range(count):
        kind, flags, start, address, _, filesz = struct.unpack_from("<II4Q", image, phoff + stride * i)
        if kind == 1:
            if flags not in [4, 5]:
                raise SystemExit("Unexpected LOAD permissions")
            end = max(end, start + filesz)
            executable |= flags == 5 and address <= entry < address + filesz
    if not executable or end > len(image):
        raise SystemExit("Invalid executable range")
    # Drop compiler version comments, symbol names, and section headers.
    del image[end:]
    image[40:48] = bytes(8)
    image[58:64] = bytes(6)
    lines = ["// SPDX-License-Identifier: GPL-3.0-or-later",
             "// Generated from p36.S by tests/linux-arm64/build-p36.py --update-sample.",
             "static const uint8_t jit_sample[] = {"]
    for i in range(0, len(image), 16):
        lines.append("    " + ", ".join(f"0x{v:02x}" for v in image[i:i+16]) + ",")
    return "\n".join(lines) + "\n};\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update-sample", action="store_true")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="ng-p36-") as directory:
        text = sample(Path(directory))
    if options.update_sample:
        TARGET.write_bytes(text.encode("ascii"))
    if not TARGET.is_file() or TARGET.read_text(encoding="ascii") != text:
        raise SystemExit("Embedded P3.6 ELF differs. Review p36.S and run build-p36.py --update-sample.")
    print("PASS: P3.6 embedded sample matches p36.S")


if __name__ == "__main__":
    main()
