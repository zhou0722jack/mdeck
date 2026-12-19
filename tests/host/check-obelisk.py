#!/usr/bin/env python3
"""Exercise the production tar reader, installation transaction and optional private IPA."""
import hashlib
import zipfile
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
pin = json.loads((root / "runtime/linux-runtime.json").read_text())
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    for bad in (False, True):
        with tarfile.open(tmp / ("bad" if bad else "good"), "w") as tar:
            for path in ["runtime.json", "linux/root/usr/bin/dash", "linux/windows/dxgi.dll",
                         "linux/windows/d3d11.dll", "linux/windows/d3d12.dll",
                         "linux/wine/bin/wine", "linux/wine/bin/wineserver",
                         "linux/wine/lib/wine/x86_64-unix/ntdll.so",
                         "linux/wine/lib/wine/x86_64-unix/nptunix.so"]:
                info = tarfile.TarInfo(f"voile-{pin['version']}/{path}")
                data = json.dumps(pin).encode()
                info.size = len(data)
                if bad and path.endswith("bin/wine"):
                    info.name = info.name.rsplit("/", 1)[0]
                    info.type, info.linkname, info.size = tarfile.SYMTYPE, str(tmp), 0
                tar.addfile(info, io.BytesIO(data))
    main = tmp / "main.swift"
    main.write_text(r'''
import Foundation
let support = URL(fileURLWithPath: CommandLine.arguments[1])
let pin = try JSONDecoder().decode(LinuxRuntimeRelease.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
assert(pin == .pinned)
let store = LinuxRuntimeStore(support: support)
func unpack(_ name: String) throws {
    try? FileManager.default.removeItem(at: store.staging)
    let data = try Data(contentsOf: support.appendingPathComponent(name))
    var tar = LinuxRuntimeTarReader(destination: store.staging)
    for start in stride(from: 0, to: data.count, by: 93) {
        try data[start..<min(start+93, data.count)].withUnsafeBytes { try tar.consume($0.bindMemory(to: UInt8.self)) }
    }
    try tar.finish()
}
do { try unpack("bad"); fatalError("symlink escape") } catch {}
assert(!FileManager.default.fileExists(atPath: support.appendingPathComponent("wineserver").path))
assert(LinuxRuntimeInstaller.relativePath("voile-v26.3.0-24/linux/root/usr") == nil)
assert(LinuxRuntimeInstaller.relativePath("voile-v26.3.0-25/linux/root/../secret") == nil)
try unpack("good")
try store.activate(pin)
try FileManager.default.moveItem(at: store.runtime, to: store.previous)
let recovered = try store.recover()
assert(recovered)
try unpack("good")
var wrong = pin
wrong.sha256 = String(repeating: "0", count: 64)
do { try store.activate(wrong); fatalError("wrong release") } catch {}
try FileManager.default.removeItem(at: store.staging.appendingPathComponent("windows/d3d11.dll"))
do { try store.activate(pin); fatalError("missing frontend") } catch {}
let intact = try store.recover()
assert(intact)
try FileManager.default.removeItem(at: store.runtime.appendingPathComponent("wine"))
let partial = try store.recover()
assert(!partial)
func available(_ major: Int, _ minor: Int, _ id: String, renderer: Bool = true) -> Bool {
    LinuxCompatibility.unavailable(core: true, guest: id, renderer: renderer,
        os: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)) == nil
}
let id = LinuxCompatibility.guestID
assert(available(27,2,id) && !available(27,1,id) && !available(18,0,id))
assert(!available(28,0,"other") && !available(28,0,id,renderer:false))
print("PASS: Linux policy, pin, streaming tar, missing files, link containment, rollback and recovery")
''')
    subprocess.run(["swiftc", app / "LinuxRuntimeInstaller.swift", app / "LinuxRuntimeStore.swift",
                    main, "-o", tmp / "run"], check=True)
    subprocess.run([tmp / "run", tmp, root / "runtime/linux-runtime.json"], check=True)
    tool = ["python3", root / "tools/obelisk/payload.py", "--root", tmp / "payload"]
    assert subprocess.run(tool + ["--ipa", tmp / "bad"], capture_output=True).returncode
    if "MADEIRA_TEST_IPA" in os.environ:
        subprocess.run(tool + ["--ipa", os.environ["MADEIRA_TEST_IPA"]], check=True)
        with zipfile.ZipFile(os.environ["MADEIRA_TEST_IPA"]) as ipa:
            base = "Payload/Madeira.app/"
            for name in ("game-config-folders.txt", "run-status.json"):
                assert ipa.read(base + name) == (app / name).read_bytes(), name
            manifest = json.loads(ipa.read(base + "runtime-build.json"))
            counts = {}
            for component, record in manifest["components"].items():
                counts[component] = len(record["files"])
                for name, expected in record["files"].items():
                    digest = hashlib.sha256()
                    with ipa.open(base + name) as stream:
                        while block := stream.read(256 * 1024):
                            digest.update(block)
                    assert digest.hexdigest() == expected, name
            assert counts == {"dock": 2, "kosmickrisp": 3, "mesa-d3d12": 6, "moltenvk": 6,
                              "vulkan-pe": 10, "windows": 880, "zink": 3}
            print("PASS: historical run status, game folders and 910 IPA component hashes")
        guest = tmp / "payload/obelisk-guestfiles"
        for name in ("runtime-id.txt", "wine/bin/wine"):
            file = guest / name
            data = file.read_bytes()
            file.write_bytes(b"wrong")
            assert subprocess.run(tool, capture_output=True).returncode
            file.write_bytes(data)
        (tmp / "payload/Frameworks/DXMTNative.framework/DXMTNative").unlink()
        assert subprocess.run(tool, capture_output=True).returncode
        print("PASS: offline extraction, wrong ID, changed guest bytes, missing DXMT")
