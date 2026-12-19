#!/usr/bin/env python3
"""Exercise the actual Steam partial-install relocation against a local fixture."""
from pathlib import Path
import subprocess
import tempfile

app = Path(__file__).resolve().parents[2] / "app/Madeira"
with tempfile.TemporaryDirectory(prefix="mdeck-retarget-") as folder:
    d = Path(folder)
    (d / "main.swift").write_text(r'''
import Foundation

let fm = FileManager.default
let old = URL(fileURLWithPath: "old")
let target = URL(fileURLWithPath: "target")
let part = "downloading/730/depot_12_42.parts/0"
let journal = "downloading/730/depot_12_42.verified.journal"
let data = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0) })
let common = old.appendingPathComponent("common/Shared/save.sav")
try fm.createDirectory(at: common.deletingLastPathComponent(), withIntermediateDirectories: true)
try data.write(to: common)
func copy() throws -> URL? { try SteamInstallFiles.copyPartial(appID: 730, from: old, to: target) }
func refused() {
    do { _ = try copy(); fatalError("unsafe copy succeeded") } catch {}
    precondition(fm.contents(atPath: common.path) == data)
}
let empty = try copy()
precondition(empty == nil)
try fm.createDirectory(at: old.appendingPathComponent(part).deletingLastPathComponent(), withIntermediateDirectories: true)
try data.write(to: old.appendingPathComponent(part))
try Data("0\n".utf8).write(to: old.appendingPathComponent(journal))
let rollback = old.appendingPathComponent("downloading/730/rollback-" + UUID().uuidString)
try fm.createDirectory(at: rollback, withIntermediateDirectories: false)
refused()
try fm.removeItem(at: rollback)
let link = old.appendingPathComponent(part + "1")
try fm.createSymbolicLink(at: link, withDestinationURL: common)
refused()
precondition(!fm.fileExists(atPath: target.appendingPathComponent(part).path))
try fm.removeItem(at: link)
let original = try copy()
precondition(original?.path == old.appendingPathComponent("downloading/730").path)
precondition(fm.contents(atPath: target.appendingPathComponent(part).path) == data)
precondition(fm.contents(atPath: old.appendingPathComponent(part).path) == data)
precondition(fm.contents(atPath: target.appendingPathComponent(journal).path) == Data("0\n".utf8))
precondition(!fm.fileExists(atPath: target.appendingPathComponent("common").path))
let newer = Data("do not replace".utf8)
try newer.write(to: target.appendingPathComponent(part))
refused()
precondition(fm.contents(atPath: target.appendingPathComponent(part).path) == newer)
try fm.removeItem(at: target)
try fm.createDirectory(at: target, withIntermediateDirectories: true)
try fm.createSymbolicLink(at: target.appendingPathComponent("downloading"), withDestinationURL: old)
refused()
precondition(fm.contents(atPath: old.appendingPathComponent(part).path) == data)
print("PASS: Steam partial transfer, rollback, symlinks, collisions and unrelated files")
''')
    binary = d / "retarget"
    subprocess.run(["swiftc", "-j1", d / "main.swift", app / "SteamInstall.swift", app / "SteamKeyValues.swift",
                    app / "ExternalStorage.swift", app / "Localization.swift", "-o", binary], cwd=d, check=True)
    subprocess.run([binary], cwd=d, check=True)
