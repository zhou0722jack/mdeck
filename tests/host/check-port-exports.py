#!/usr/bin/env python3
"""Compile the production WCP importer against its C shim and test private export in a temporary directory."""
from pathlib import Path
import os
import subprocess
import tempfile
import tarfile
import io
import json
import struct

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    wcp = app / 'SwiftWCP'
    library = (app / 'WCPStore.swift').read_text()
    library = library.replace('FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]',
                              'URL(fileURLWithPath: FileManager.default.currentDirectoryPath)')
    (root / 'WCPStore.swift').write_text(library)
    export = (app / "ClaudeHelp.swift").read_text().split("struct ClaudeHelpFiles:")[0]
    export = export.replace('import SwiftUI', '').replace('FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first', 'URL(fileURLWithPath: "Documents")')
    (root / "ClaudeHelp.swift").write_text(export)
    dock = (app / "MadeiraDock.swift").read_text()
    report = dock[dock.index('    struct Report {'):dock.index('    @MainActor private static var lastReport =')]
    (root / 'Report.swift').write_text('import Foundation\nenum MadeiraDock {\n' + report + '\n}\n')
    (root / 'main.swift').write_text(r'''
import Foundation
#if os(Linux)
extension URL {
    func startAccessingSecurityScopedResource() -> Bool { false }
    func stopAccessingSecurityScopedResource() {}
}
#endif
enum MadeiraConfig { static func flag(_ key: String) -> Bool { true } }
final class LogStore {
    static let shared = LogStore()
    enum Level { case info, error }
    func log(_ message: String, level: Level = .info) {}
}
enum LogRuns { static let device = "offline fixture" }
enum BuildStamp { static let text = "0.2.0 (154)" }
struct LibraryEntry: Codable {
    var title = "Fixture", windowsPath = "C:\\Games\\app.exe", arguments = "UNFILTERED_ARGS"
    var steamAppID: Int? = 730, bits = 64
    var settingsBase = ["unrelated":"PRIVATE_BASE"]
}
enum LibraryPrefs { static func sharedSwitches(_ path: String) -> [String: Bool] { [:] } }
struct GameProfile { let windowsPath: String; let text = "env.AUTH_PASSWORD = 'PRIVATE GAME VALUE'" }
struct SettingsFile {
    static let shared = SettingsFile()
    func text(_ scope: String) -> String { "env.CLIENT_SECRET = \"PRIVATE GLOBAL VALUE\"\npool = 512" }
}
let fm = FileManager.default
let docs = ClaudeHelp.documents!
try fm.createDirectory(at: docs, withIntermediateDirectories: true)
let raw = "Cookie: id=MYCOOKIE; more=PRIVATE\nAuthorization: Basic PRIVATE\npassword=1234\n-AUTH_PASSWORD=\"PRIVATE LOGIN\"\nX-Madeira-Key: PRIVATE\nmessage=visible"
for name in ["madeira-log.txt",LogSummary.fileName,LogSummary.gameLogName] {
    try raw.write(to: docs.appendingPathComponent(name), atomically: true, encoding: .utf8)
}
let frames = docs.appendingPathComponent("modules.log")
let first = "Load module d3d9.dll (old)\n"
let middle = "Load module d3d11.dll (A)\nLoad module D3D12.DLL (B)\nLoad module dxgi.dll (C)\n"
let last = "Load module ddraw.dll (new)\n"
try (first + middle + last).write(to: frames, atomically: true, encoding: .utf8)
let offset = UInt64(first.utf8.count), end = offset + UInt64(middle.utf8.count)
precondition(DirectXPill.scan(frames, from: offset, through: end) == "DX11 + DX12")
precondition(DirectXPill.scan(frames, from: end, through: offset) == nil)
precondition(DirectXPill.scan(frames, from: offset, through: UInt64.max) == nil)
let urls = ClaudeHelp.files(for: LibraryEntry())
let next = ClaudeHelp.files(for: nil)
precondition(urls.count == 6 && next.count == 5 && Set(urls).isDisjoint(with: next))
for url in urls + next {
    let text = try String(contentsOf: url, encoding: .utf8)
    precondition(!url.path.hasPrefix(docs.path + "/"))
    for secret in ["PRIVATE","MYCOOKIE","1234","UNFILTERED_ARGS","LOGIN","GAME VALUE","GLOBAL VALUE"] {
        precondition(!text.contains(secret), "export leaked a fixture value")
    }
    if url.lastPathComponent == "session-report.txt" {
        precondition(text.contains("PLAYER'S REPORT") && text.contains("pool = 512") && text.contains("message=visible"))
    }
    if url.lastPathComponent == "madeira-log.txt" { precondition(text.contains("message=visible")) }
    if url.lastPathComponent == "madeira.cfg.txt" { precondition(text.contains("pool = 512")) }
}
for folder in Set((urls + next).map { $0.deletingLastPathComponent() }) {
    precondition(folder.lastPathComponent.hasPrefix("ClaudeHelp-"))
    try fm.removeItem(at: folder)
}
print("PASS: separate scrubbed snapshots exclude credentials, private arguments and raw files")
let profile = try WCPProfile.parse(Data(contentsOf: URL(fileURLWithPath: "profile.json")))
precondition(WCPStore.folderName(profile) == "dxvk-1")
precondition(!WCPProfile.safe("../folder") && !WCPProfile.safe("C:/temp") && !WCPProfile.safe("./path"))
let settings = "d3d11-package-extra = old\nd3d11-package\t= dxvk-11\n"
let changed = WCPStore.setLine(settings, key: "d3d11-package", to: "dxvk-1")
precondition(changed == "d3d11-package-extra = old\nd3d11-package = dxvk-1\n")
let input = URL(fileURLWithPath: "test.wcp")
let name = try WCPStore.importPackage(input)
precondition(name == "dxvk-1" && WCPStore.installed().map(\.name) == [name])
let dest = WCPStore.root.appendingPathComponent(name)
let valid = dest.appendingPathComponent("dxvk-d3d11.dll")
let old = try Data(contentsOf: valid)
precondition(wcp_pe_kind(valid.path) == 2)
do { try WCPStore.publish(URL(fileURLWithPath: "absent"), to: dest); fatalError("failed replacement") } catch {}
do { _ = try WCPStore.importPackage(URL(fileURLWithPath: "bad.wcp")); fatalError("wrong architecture") } catch {}
precondition(fm.contents(atPath: valid.path) == old)
WCPStore.remove(name)
precondition(WCPStore.installed().isEmpty)
print("PASS: WCP path rejection, exact setting keys, ARM64EC selection, rollback and removal")
''')
    dlls = ['d3d11.dll', 'd3d10core.dll', 'dxgi.dll']
    profile = json.dumps(dict(type='dxvk', versionName='1', files=[
        dict(source=name, target='${system32}/' + name) for name in dlls])).encode()
    (root/'profile.json').write_bytes(profile)
    # Minimal PE metadata only. These bytes are read as files, never loaded.
    for good in (True, False):
        image = bytearray(2048)
        image[:2] = b'MZ'
        struct.pack_into('<I', image, 60, 128)
        struct.pack_into('<4sHH', image, 128, b'PE\0\0', 0x8664, 1)
        struct.pack_into('<HH', image, 148, 240, 0)
        struct.pack_into('<H', image, 152, 0x20b)
        struct.pack_into('<II', image, 152+112+80, 4096, 256)
        struct.pack_into('<IIII', image, 152+240+8, 512, 4096, 512, 512)
        struct.pack_into('<I', image, 512, 256)
        struct.pack_into('<Q', image, 512+200, int(good))
        with tarfile.open(root / ('test.wcp' if good else 'bad.wcp'), 'w:xz') as output:
            for name in ['profile.json', *dlls]:
                blob = profile if name.endswith('.json') else image
                info = tarfile.TarInfo(name)
                info.size = len(blob)
                output.addfile(info, io.BytesIO(blob))
    subprocess.run(['clang', '-Wall', '-Wextra', '-Werror', '-c', wcp/'wcp_untar.c', '-o', 'untar.o'], cwd=root, check=True)
    subprocess.run(['swiftc', '-j1', '-import-objc-header', wcp/'wcp_untar.h', 'main.swift', 'WCPStore.swift',
                    'ClaudeHelp.swift', 'Report.swift', app/'Localization.swift', app/'HelpReport.swift', app/'DirectXPill.swift', app/'LogSummary.swift', app/'WCPProfile.swift', app/'PrivacyScrub.swift', app/'LogSlim.swift',
                    'untar.o', '-llzma', '-o', 'case'], cwd=root, check=True)
    subprocess.run([root/'case'], cwd=root, env=dict(os.environ, TMPDIR=tmp), check=True)
