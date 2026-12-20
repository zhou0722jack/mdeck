#!/usr/bin/env python3
"""Exercise the production tar reader, installation transaction and optional private IPA."""
import hashlib
import zipfile
import io
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
subprocess.run([sys.executable, Path(__file__).with_name("check-obelisk-payload.py")], check=True)
pin = json.loads((root / "runtime/linux-runtime.json").read_text())
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    # Compare the C header, exported symbols and the real Swift call types.
    # Keep the dylib unloaded. Swift imports the C prototypes through the
    # bridge and checks assignment to the exact @convention(c) aliases.
    native = root / "integration/ObeliskCore"
    loader = (app / "ObeliskLinux.swift").read_text()
    game = loader[loader.index("func startGame("):]
    preflight = loader[loader.index("static func missing(for game:"):loader.index("func startGame(")]
    assert "if let gameUnavailable { return gameUnavailable }" in preflight
    assert game.index("Self.missing(for: game)") < game.index("try Core()") < game.index("loaded.renderStart(")
    assert "dlopen(path, RTLD_NOW | RTLD_LOCAL)" in loader
    block = loader[loader.index("    private typealias Done"):loader.index("    func start(mode:")]
    names = re.findall(r'symbol\("(md_obelisk_\w+)", (\w+)\.self\)', block)
    exports = {s.removeprefix("_") for s in (native / "exports.txt").read_text().split()}
    assert len(names) == 27 and exports - {n for n, _ in names} == {
        "md_obelisk_arena_used", "md_obelisk_metal_counters"}
    assert "guard version() == 5" in block
    loader_check = tmp / "Loader.swift"
    bindings = "".join(f"let _: Core.{alias} = {name}\n" for name, alias in names)
    loader_check.write_text("import Foundation\nprivate enum Loader {\n" + block
                            + "static func checkBindings() {\n" + bindings + "}\n}\n")
    subprocess.run(["swiftc", "-j1", "-typecheck", "-import-objc-header", native / "ObeliskCore.h",
                    loader_check], check=True)
    print("PASS: Swift loader and 27 C call signatures, ABI 5 and export set")
    for bad in (False, True):
        with tarfile.open(tmp / ("bad" if bad else "good"), "w") as tar:
            for path in ["runtime.json", "linux/root/usr/bin/dash", "linux/windows/dxgi.dll",
                         "linux/windows/d3d11.dll", "linux/windows/d3d12.dll",
                         "linux/wine/bin/wine", "linux/wine/bin/wineserver",
                         "linux/wine/lib/wine/x86_64-unix/ntdll.so",
                         "linux/wine/lib/wine/x86_64-unix/nptunix.so"]:
                info = tarfile.TarInfo(f"voile-{pin['version']}/{path}")
                data = json.dumps({
                    "version": pin["version"], "contract": 1,
                    "voile": "929f119b2b39f44b7ac58ead53e6ca16b1c55db1",
                    "linux": {"neptune": "08eb732ed8f77a7675455a86d79d8a24a5c6c928",
                              "dxmt": "b7d97ee715fdfa8dc7ccd8c0ddbad7a22ac125f3"},
                }).encode()
                info.size = len(data)
                if bad and path.endswith("bin/wine"):
                    info.name = info.name.rsplit("/", 1)[0]
                    info.type, info.linkname, info.size = tarfile.SYMTYPE, str(tmp), 0
                tar.addfile(info, io.BytesIO(data))
    main = tmp / "main.swift"
    mode = loader[loader.index("    enum Mode:"):loader.index("    static let shared =")]
    main.write_text(mode + r'''
import Foundation
func verified(_ mode: Mode, frames: UInt64 = 0, status: Int32 = 0, markers: Bool = false) -> Bool {
    mode.verified(exitCode: status, commandMarkers: markers, windows: 1, presentations: 1, rendered: frames)
}
assert(!verified(.game) && verified(.game, frames: 1) && !verified(.game, frames: 1, status: 1))
assert(verified(.notepad) && !verified(.diagnostic) && verified(.diagnostic, markers: true))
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
let marker = store.runtime.appendingPathComponent("root.etat")
let complete = try String(contentsOf: marker, encoding: .utf8)
assert(complete == "complète \(pin.sha256) \(LinuxCompatibility.guestID) \(pin.version)\n")
for token in [pin.sha256, LinuxCompatibility.guestID, pin.version] {
    try complete.replacingOccurrences(of: token, with: "other").write(to: marker, atomically: true, encoding: .utf8)
    let mismatch = try store.recover()
    assert(!mismatch)
}
try complete.write(to: marker, atomically: true, encoding: .utf8)
try unpack("good")
let manifest = store.staging.appendingPathComponent("runtime.json")
let before = try Data(contentsOf: manifest)
for key in ["version", "contract", "voile", "neptune", "dxmt"] {
    var json = try JSONSerialization.jsonObject(with: before) as! [String: Any]
    if key == "dxmt" || key == "neptune" {
        var linux = json["linux"] as! [String: String]
        linux[key] = "other"
        json["linux"] = linux
    } else { json[key] = "other" }
    try JSONSerialization.data(withJSONObject: json).write(to: manifest)
    do { try store.activate(pin); fatalError("wrong identity: \(key)") } catch {}
    let valid = try store.recover()
    assert(valid)
}
try before.write(to: manifest)
var wrong = pin
wrong.sha256 = String(repeating: "0", count: 64)
do { try store.activate(wrong); fatalError("wrong release") } catch {}
try FileManager.default.removeItem(at: store.staging.appendingPathComponent("windows/d3d11.dll"))
do { try store.activate(pin); fatalError("missing frontend") } catch {}
let intact = try store.recover()
assert(intact)
let loader = store.runtime.appendingPathComponent("wine/bin/wine")
try FileManager.default.removeItem(at: loader)
try FileManager.default.createDirectory(at: loader, withIntermediateDirectories: false)
let badLoader = try store.recover()
assert(!badLoader)
try FileManager.default.removeItem(at: store.runtime.appendingPathComponent("wine"))
let partial = try store.recover()
assert(!partial)
func available(_ major: Int, _ minor: Int, _ id: String, renderer: Bool = true) -> Bool {
    LinuxCompatibility.unavailable(core: true, guest: id, renderer: renderer,
        os: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)) == nil
}
let id = LinuxCompatibility.guestID
for major in 18...26 { assert(!available(major, 9, id)) }
assert(!available(27,0,id) && !available(27,1,id))
assert(available(27,2,id) && available(27,3,id) && available(28,0,id))
let supported = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)
assert(LinuxCompatibility.unavailable(core: false, guest: id, renderer: true, os: supported) != nil)
assert(LinuxCompatibility.unavailable(core: true, guest: nil, renderer: true, os: supported) != nil)
assert(!available(28,0,"other") && !available(28,0,id,renderer:false))
print("PASS: Linux policy, pin, streaming tar, missing files, link containment, rollback and recovery")
''')
    subprocess.run(["swiftc", app / "LinuxRuntimeInstaller.swift", app / "LinuxRuntimeStore.swift",
                    main, "-o", tmp / "run"], check=True)
    subprocess.run([tmp / "run", tmp, root / "runtime/linux-runtime.json"], check=True)
    tool = [sys.executable, root / "tools/obelisk/payload.py", "--root", tmp / "payload"]
    assert subprocess.run(tool + ["--ipa", tmp / "bad"], capture_output=True).returncode
    # No payload means a universal build must lose any outputs left by a previous build.
    bundle = tmp / "Test.app"
    old = [bundle / "Frameworks" / (name + ".framework") for name in ("ObeliskCore", "DXMTNative")]
    old.append(bundle / "obelisk-guestfiles")
    for path in old:
        path.mkdir(parents=True)
    unrelated = bundle / "Frameworks/Keep.framework"
    unrelated.mkdir()
    phase = ["bash", root / "tools/obelisk/bundle-core.sh"]
    env = dict(os.environ, CODESIGNING_FOLDER_PATH=str(bundle), MADEIRA_OBELISK_PAYLOAD="")
    subprocess.run(phase, env=env, check=True)
    assert not any(p.exists() for p in old) and unrelated.is_dir()
    env["MADEIRA_OBELISK_PAYLOAD"] = str(tmp / "missing")
    assert subprocess.run(phase, env=env, capture_output=True).returncode
    assert unrelated.is_dir()
    print("PASS: default build cleans stale optional resources, missing explicit input fails")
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
        payload = tmp / "payload"
        guest = payload / "obelisk-guestfiles"
        image = payload / "Frameworks/ObeliskCore.framework/ObeliskCore"
        image.chmod(0o644)
        assert subprocess.run(tool, capture_output=True).returncode
        image.chmod(0o755)
        extra = payload / "Frameworks/Unrelated.framework"
        extra.mkdir()
        assert subprocess.run(tool, capture_output=True).returncode
        extra.rmdir()
        env["MADEIRA_OBELISK_PAYLOAD"] = str(payload)
        if os.uname().sysname == "Darwin":
            env["CODE_SIGNING_ALLOWED"] = "NO"
            subprocess.run(phase, env=env, check=True)
            assert all(p.is_dir() for p in old)
            for p in old[:2]:
                subprocess.run(["codesign", "--verify", "--strict", p], check=True)
            assert (old[-1] / "runtime-id.txt").read_bytes() == (guest / "runtime-id.txt").read_bytes()
        else:
            # Linux must fail at the real signing step. No replacement codesign.
            no_sign = subprocess.run(phase, env=env, capture_output=True, text=True)
            assert no_sign.returncode != 0 and "codesign" in no_sign.stderr
            assert (old[0] / "ObeliskCore").is_file()
            print("SKIP: signing and complete embed require macOS, Linux verified refusal without codesign")
        assert unrelated.is_dir()
        subprocess.run(phase, env=dict(env, MADEIRA_OBELISK_PAYLOAD=""), check=True)
        assert not any(p.exists() for p in old) and unrelated.is_dir()
        print("PASS: optional input rejection, signed-build requirements and universal cleanup")
        for name in ("runtime-id.txt", "wine/bin/wine"):
            file = guest / name
            data = file.read_bytes()
            file.write_bytes(b"wrong")
            assert subprocess.run(tool, capture_output=True).returncode
            file.write_bytes(data)
        (tmp / "payload/Frameworks/DXMTNative.framework/DXMTNative").unlink()
        assert subprocess.run(tool, capture_output=True).returncode
        print("PASS: offline extraction, wrong ID, changed guest bytes, missing DXMT")
