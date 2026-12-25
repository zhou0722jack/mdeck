#!/usr/bin/env python3
"""Select complete x64 CRT/MFC sets. PE checks cover structure, not signer trust."""
import argparse
from pathlib import Path
import os
import shutil
import struct
import tempfile

MAX_DLL_SIZE = 32 << 20

FILES = [
    "concrt140.dll",
    "msvcp140.dll",
    "msvcp140_1.dll",
    "msvcp140_2.dll",
    "msvcp140_atomic_wait.dll",
    "msvcp140_codecvt_ids.dll",
    "vcamp140.dll",
    "vccorlib140.dll",
    "vcomp140.dll",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "vcruntime140_threads.dll",
    "mfc140.dll",
    "mfc140u.dll"
]


def check_sig(d):
    if len(d) < 0x40 or d[:2] != b"MZ":
        return False
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    if pe + 24 + 112 + 40 > len(d) or d[pe:pe + 4] != b"PE\0\0":
        return False
    if struct.unpack_from("<H", d, pe + 4)[0] != 0x8664:  # AMD64, never ARM64 or ARM64EC
        return False
    if struct.unpack_from("<H", d, pe + 20)[0] < 152 or struct.unpack_from("<H", d, pe + 24)[0] != 0x20B:
        return False
    if struct.unpack_from("<I", d, pe + 24 + 108)[0] < 5:
        return False
    off, size = struct.unpack_from("<II", d, pe + 24 + 112 + 4 * 8)
    if off < pe + 24 + 152 or size < 8 or off + size > len(d):
        return False
    length, revision, kind = struct.unpack_from("<IHH", d, off)
    return 8 < length <= size and revision == 0x200 and kind == 2


def valid(path):
    return (not path.is_symlink() and path.is_file() and path.stat().st_size <= MAX_DLL_SIZE
            and check_sig(path.read_bytes()))


def verify(directory):
    bad = [name for name in FILES if not valid(directory / name)]
    if bad:
        raise ValueError("Missing or invalid AMD64 runtime DLLs (including certificate table): " + ", ".join(bad))


def matches(key, name):
    if key == name or key.startswith(name + "_"):
        return True
    # F_CENTRAL_vcruntime140_1_x64 must never stand in for vcruntime140.
    if not key.startswith("f_central_"):
        return False
    base = key[len("f_central_"):]
    return name == max((dll for dll in FILES if base.startswith(dll[:-4] + "_")),
                       default=None, key=len)


def install(source, dest):
    # A modern x64 redist may also ship ARM64. Resolve the whole set before
    # touching a cached bundle, including the separate MFC cabinet.
    candidates = sorted(source.rglob("*"))
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp)
        for name in FILES:
            for file in candidates:
                key = file.name.lower()
                if matches(key, name) and valid(file):
                    shutil.copyfile(file, stage / name)
                    break
        verify(stage)
        dest.mkdir(exist_ok=True)
        for name in FILES:
            os.replace(stage / name, dest / name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--select-from", type=Path)
    args = parser.parse_args()
    try:
        if args.select_from:
            install(args.select_from, args.directory)
        verify(args.directory)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(f"Validated {len(FILES)} AMD64 runtime DLLs including MFC and certificate directories")
