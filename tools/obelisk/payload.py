#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline preparation of the optional 215/216 payload. Never executes guest or Mach-O code."""
import argparse
import hashlib
import os
import plistlib
import shutil
import stat
import struct
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LOCAL = ROOT / ".local/obelisk"
IPA_VERSIONS = {
    "0c28b68f889e8f3dc49d098f7707d34a21ada40534a26e73604d85efc638514c": "215",
    "94fb42f3d963f11bfcbd7321116606f049396e9c925fdcb0eddd757db7d24d2f": "216",
}
# SHA-256 of newline-separated executable guest paths, sorted as POSIX strings.
EXECUTABLES_SHA = "d0fccc71dac26eb0f0784b8fb090c9ce0faccc3a1128961f7902bbcb2defa752"
GUEST = "obelisk-guestfiles"
RUNTIME_ID = "79ca95e5fd4ca6f833fb9368118ba5302c7fb31048c34d25e744cad353082c2f"
# stage-guest ID precedes IPA symlink materialization. Pin the shipped tree independently.
TREE_SHA = "c80316d3368bff5920eb4307dd12325cd75c267720442be68548f8ad1fd2b68c"
FRAMEWORKS = {
    "ObeliskCore": ("17.4", "83a88eaa8f00e98040c342984c87d6b7fecb9f64d7e8c1219ee505d99635aa10",
                    "519b615d56d5c25812da37b323417b5e373f5678307c2dc1c2f5b52caedb468c"),
    "DXMTNative": ("27.2", "b70c3bb2b34ac8cc6c9b80901be3f1183286601b8af3fce171719dd13080a9ff",
                   "4599319a41f12db827a36ffea1122c0dcbe5464450f9a56ec8f7f289251bc1f6"),
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def inspect_macho(name, data, version):
    magic, cpu, _, kind, count = struct.unpack_from("<5I", data)
    require((magic, cpu, kind) == (0xfeedfacf, 0x100000c, 6), "expected arm64 dylib")
    offset = 32
    exports, imports = {}, set()
    minimum = install_name = None
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, offset)
        if command == 50:  # LC_BUILD_VERSION
            platform, os_version = struct.unpack_from("<II", data, offset + 8)
            require(platform == 2, "not iPhoneOS")
            minimum = f"{os_version >> 16}.{(os_version >> 8) & 255}"
        if command in (12, 13, 0x80000018, 0x8000001f):
            path = data[offset + 24:offset + size].rstrip(b"\0").decode()
            if command == 13:
                install_name = path
            else:
                require(path.startswith(("/usr/lib/", "/System/Library/Frameworks/")), path)
        if command == 2:  # LC_SYMTAB
            start, number, strings, _ = struct.unpack_from("<4I", data, offset + 8)
            for i in range(number):
                index, flags, _, _, value = struct.unpack_from("<IBBHQ", data, start + i * 16)
                if flags & 1:
                    symbol = data[strings + index:data.index(0, strings + index)].decode()
                    if flags & 14:
                        exports[symbol] = value
                    else:
                        imports.add(symbol)
        offset += size
    require(minimum == version and install_name == f"@rpath/{name}.framework/{name}", name)
    if name == "ObeliskCore":
        expected = (ROOT / "integration/ObeliskCore/exports.txt").read_text().split()
        require(set(exports) == set(expected) and "__mh_execute_header" in imports, "core ABI exports/imports")
        pos = exports["_md_obelisk_abi_version"]
        # Verified 215/216 image has __TEXT vmaddr=fileoff=0. mov w0,#5; ret.
        require(data[pos:pos + 8].hex() == "a0008052c0035fd6", "expected ABI 5")
    else:
        require({"_D3D11CreateDevice", "_CreateDXGIFactory"} <= exports.keys(), "DXMT ABI")
    print(name, "arm64 iOS", minimum, len(exports), "exports")


def check_entry(path):
    # Windows junctions are reparse points, but are not is_symlink().
    entry = path.lstat()
    if os.name == "nt":
        require(not entry.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT, "unexpected reparse point")
    require(stat.S_ISREG(entry.st_mode) or stat.S_ISDIR(entry.st_mode), "unexpected payload link or special file")


def verify(root, embedded=False):
    check_entry(root)
    check_entry(root / "Frameworks")
    if not embedded:
        require({p.name for p in root.iterdir()} == {"Frameworks", GUEST}, "unexpected payload contents")
        require({p.name for p in (root / "Frameworks").iterdir()} == {n + ".framework" for n in FRAMEWORKS},
                "unexpected framework directory")
    for name, (minimum, binary, info) in FRAMEWORKS.items():
        directory = root / "Frameworks" / (name + ".framework")
        check_entry(directory)
        for child in directory.iterdir():
            check_entry(child)
        require({p.name for p in directory.iterdir()} == {name, "Info.plist"}, "unexpected framework contents")
        image = directory / name
        require((os.name == "nt" or image.stat().st_mode & 0o111) and image.stat().st_size <= 32 << 20,
                "invalid executable size or mode: " + name)
        require((directory / "Info.plist").stat().st_size < 65536, "oversized framework plist")
        data = image.read_bytes()
        plist = (directory / "Info.plist").read_bytes()
        require(hashlib.sha256(data).hexdigest() == binary and hashlib.sha256(plist).hexdigest() == info,
                "unexpected bytes in " + name)
        require(plistlib.loads(plist)["MinimumOSVersion"] == minimum, name)
        inspect_macho(name, data, minimum)
    verify_guest(root)


def verify_executables(executables):
    digest = hashlib.sha256("\n".join(sorted(executables)).encode()).hexdigest()
    require(digest == EXECUTABLES_SHA, "guest executable set mismatch")


def guest_entries(directory):
    # Preorder with case-sensitive name ordering reproduces sorting POSIX
    # component tuples on every host. Check junctions before descending.
    for path in sorted(directory.iterdir(), key=lambda p: p.name):
        check_entry(path)
        yield path
        if path.is_dir():
            yield from guest_entries(path)


def verify_guest(root):
    guest = root / GUEST
    check_entry(guest)
    digest = hashlib.sha256()
    count = 0
    executables = []
    for path in guest_entries(guest):
        key = path.relative_to(guest).as_posix()
        if os.name != "nt" and path.is_file() and path.stat().st_mode & 0o111:
            executables.append(key)
        if key == "runtime-id.txt":
            continue
        digest.update(key.encode() + b"\0")
        if path.is_file():
            with path.open("rb") as source:
                for block in iter(lambda: source.read(1 << 20), b""):
                    digest.update(block)
            count += 1
    runtime_id = guest / "runtime-id.txt"
    require(runtime_id.is_file() and runtime_id.stat().st_size <= 128 and
            runtime_id.read_bytes() == (RUNTIME_ID + "\n").encode(),
            "wrong runtime-id")
    require(count == 956 and digest.hexdigest() == TREE_SHA, "guest digest mismatch")
    if os.name != "nt":
        verify_executables(executables)
    print(GUEST, count + 1, "files verified")


def extract(source, root):
    files = {f"Frameworks/{name}.framework/{leaf}" for name in FRAMEWORKS for leaf in (name, "Info.plist")}
    with zipfile.ZipFile(source) as archive:
        expanded = 0
        executables = []
        for item in archive.infolist():
            if not item.filename.startswith("Payload/Madeira.app/") or item.is_dir():
                continue
            key = item.filename[len("Payload/Madeira.app/"):]
            if key not in files and not key.startswith(GUEST + "/"):
                continue
            mode = item.external_attr >> 16
            require(stat.S_ISREG(mode) and not {"", ".", ".."}.intersection(key.split("/"))
                    and "\\" not in key and ":" not in key, "invalid optional payload member")
            if key in files:
                require(bool(mode & 0o111) == (not key.endswith("/Info.plist")), "wrong framework mode")
            elif mode & 0o111:
                executables.append(key[len(GUEST) + 1:])
            expanded += item.file_size
            require(item.file_size <= 32 << 20 and expanded <= 300 << 20, "oversized optional payload")
            dest = root / key
            dest.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(item) as src, dest.open("xb") as out:
                shutil.copyfileobj(src, out)
            if os.name != "nt":
                dest.chmod(0o755 if mode & 0o111 else 0o644)
        verify_executables(executables)


def prepare(ipa, destination):
    # Authenticate and extract through the same handle, even if the path changes.
    with ipa.open("rb") as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1 << 20), b""):
            digest.update(block)
        version = IPA_VERSIONS.get(digest.hexdigest())
        require(version, "expected an unmodified 215 or 216 public-id IPA")
        root = destination or LOCAL / version
        root.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        require(not os.path.lexists(root), "destination exists; omit --ipa to verify it")
        with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
            stage = Path(tmp) / "payload"
            extract(source, stage)
            verify(stage)
            stage.rename(root)
        print("Verified Madeira", version, "optional payload")
        if os.name == "nt":
            print("Windows verified ZIP modes only. Extract again on macOS for signing.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--ipa", type=Path, help="authenticate and extract to a new directory")
    group.add_argument("--embedded", action="store_true", help="verify copied app resources before signing")
    parser.add_argument("--root", type=Path, help="payload directory (default .local/obelisk/<version>)")
    args = parser.parse_args()
    if os.environ.get("GITHUB_ACTIONS"):
        parser.error("private Obelisk resources are local only")
    if args.ipa:
        prepare(args.ipa, args.root)
    elif args.embedded:
        require(args.root and args.root.suffix == ".app", "expected --root pointing to the app")
        verify(args.root, embedded=True)
    else:
        default = LOCAL / "216"
        if not os.path.lexists(default) and (LOCAL / "215").exists():
            default = LOCAL / "215"
        verify(args.root or default)


if __name__ == "__main__":
    main()
