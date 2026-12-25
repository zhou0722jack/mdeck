#!/usr/bin/env python3
"""Verify the pinned release with the actual tar reader and store. Does not execute guest files."""
import hashlib
import json
import lzma
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

def sha256(stream):
    # The Xcode command line Python on some runner images predates file_digest.
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1 << 20), b""):
        digest.update(block)
    return digest.hexdigest()


root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
pin = json.loads((root / "runtime/linux-runtime.json").read_text())
archive = Path(sys.argv[1] if len(sys.argv) > 1 else root / f".local/obelisk/voile-{pin['version']}.tar.xz").resolve()
assert archive.stat().st_size == pin["size"]
with archive.open("rb") as f:
    assert sha256(f) == pin["sha256"]
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    main = tmp / "main.swift"
    main.write_text(r'''import Foundation
let args = CommandLine.arguments
let store = LinuxRuntimeStore(support: URL(fileURLWithPath: args[1]))
let file = URL(fileURLWithPath: args[2])
#if canImport(Compression) && canImport(CryptoKit)
let hash = try LinuxRuntimeInstaller.sha256(of: file)
precondition(hash == LinuxRuntimeRelease.pinned.sha256)
let r = try LinuxRuntimeInstaller.unpack(tarXZ: file, into: store.staging)
#else
var tar = LinuxRuntimeTarReader(destination: store.staging)
try FileManager.default.createDirectory(at: store.staging, withIntermediateDirectories: true)
while let data = try FileHandle.standardInput.read(upToCount: 1 << 20), !data.isEmpty {
    try data.withUnsafeBytes { try tar.consume($0.bindMemory(to: UInt8.self)) }
}
try tar.finish()
let r = tar.result
#endif
print("files", r.files, "links", r.links, "directories", r.directories)
precondition(!store.ready)
try store.activate(.pinned)
precondition(store.ready)
let ready = try store.recover()
precondition(ready)
''')
    subprocess.run(["swiftc", "-O", "-o", tmp / "rt", app / "LinuxRuntimeInstaller.swift",
                    app / "LinuxRuntimeStore.swift", main], check=True)
    cmd = [tmp / "rt", tmp, archive]
    if sys.platform == "darwin":
        subprocess.run(cmd, check=True)
    else:
        with subprocess.Popen(cmd, stdin=subprocess.PIPE) as process, lzma.open(archive) as source:
            shutil.copyfileobj(source, process.stdin, 1 << 20)
            process.stdin.close()
            assert process.wait() == 0
    expected = {}
    prefix = "voile-" + pin["version"] + "/"
    with tarfile.open(archive, "r|xz") as tar:
        for entry in tar:
            rel = entry.name.removeprefix(prefix)
            if rel != "runtime.json" and not rel.startswith(("linux/root/", "linux/wine/", "linux/windows/")):
                continue
            rel = rel.removeprefix("linux/")
            if entry.issym():
                expected[rel] = ("l", entry.linkname)
            elif entry.isfile():
                digest = hashlib.sha256()
                with tar.extractfile(entry) as stream:
                    while block := stream.read(1 << 20):
                        digest.update(block)
                expected[rel] = ("f", entry.size, entry.mode & 0o777, digest.hexdigest())
            else:
                assert entry.isdir()
    actual = {}
    base = tmp / "runtime"
    for directory, dirs, files in os.walk(base):
        for name in files + [x for x in dirs if (Path(directory) / x).is_symlink()]:
            p = Path(directory) / name
            rel = str(p.relative_to(base))
            if rel == "root.etat":
                continue
            if p.is_symlink():
                actual[rel] = ("l", os.readlink(p))
            else:
                with p.open("rb") as f:
                    actual[rel] = ("f", p.stat().st_size, p.stat().st_mode & 0o777,
                                   sha256(f))
    assert expected == actual, [k for k in expected.keys() | actual.keys() if expected.get(k) != actual.get(k)][:20]
    print(f"PASS: Voile {pin['version']} activation, {len(actual)} files and links, modes, hashes and targets")
