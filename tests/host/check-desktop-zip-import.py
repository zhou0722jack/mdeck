#!/usr/bin/env python3
"""Host verification for app/Madeira/DesktopZipImporter.swift.

Checks:
1. Xcode project membership and Library.swift Desktop entry points.
2. Six-language Localizable.xcstrings completeness, format specifier parity, and xcstringstool compile.
3. iOS SwiftUI/UIKit typecheck against iphoneos SDK (arm64-apple-ios18.0).
4. Native macOS execution of DesktopZipImport + DesktopApplications covering:
   - Single-root unwrap, Deflate/Stored entries, __MACOSX/.DS_Store skipping, suggested exe filtering
   - Loose-root archives and non-clobbering duplicate import numbering
   - Chinese Windows GB18030 (CP936) non-UTF8 ZIP filenames
   - Executable, Folder (/e,"C:\..."), and generic file .lnk generation + DesktopApplications.readLink & refresh persistence
   - Duplicate shortcut name deduplication vs idempotent rewrite
   - Security rejection: path traversal, symlink, encrypted entry, bad CRC cleanup, outside-drive target
"""
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
PBX = ROOT / "app/Madeira.xcodeproj/project.pbxproj"
XCSTRINGS = APP / "Localizable.xcstrings"

# 1. Project & Desktop UI wiring
pbx = PBX.read_text(encoding="utf-8")
assert pbx.count("/* DesktopZipImporter.swift in Sources */") == 2, "DesktopZipImporter.swift missing from Sources"
assert pbx.count("/* DesktopZipImporter.swift */") == 3, "DesktopZipImporter.swift missing from file refs/group"

lib = (APP / "Library.swift").read_text(encoding="utf-8")
assert "DesktopZipImporterSheet(" in lib, "DesktopZipImporterSheet missing from Library.swift"
assert lib.count("zipImporter = true") >= 2, "Expected Desktop UI entry points in both NewUI and Classic UI"
print("PASS: project.pbxproj and Desktop UI wire DesktopZipImporterSheet")

# 2. Localization check
src = (APP / "DesktopZipImporter.swift").read_text(encoding="utf-8")
catalog = json.loads(XCSTRINGS.read_text(encoding="utf-8"))["strings"]
lit = r'"((?:[^"\\]|\\.)*)"'
keys = {"Import ZIP", "Unpack ZIP & pin to Desktop"}
for m in re.finditer(r'\bL(?:F)?\(\s*' + lit, src):
    keys.add(json.loads('"' + m.group(1) + '"'))
for m in re.finditer(r'\b(?:Text|Button|Label|Section|Picker|Toggle|TextField|navigationTitle|LabeledContent)\(\s*' + lit, src):
    if r'\(' not in m.group(1):
        keys.add(json.loads('"' + m.group(1) + '"'))

langs = ["de", "es", "ko", "pt-BR", "ru", "zh-Hans"]
fmt_re = re.compile(r'%(?:(\d+)\$)?[-+#0]*(?:\d+|\*)?(?:\.\d+)?(ll|hh|[hlzjtL])?([@diuoxXfFeEgGaAcsp])')


def fmt_args(s):
    return [(int(m[1]) if m[1] else None, (m[2] or "") + m[3])
            for m in fmt_re.finditer(s.replace("%%", ""))]


for key in sorted(keys):
    assert key in catalog, f"Missing Localizable.xcstrings key: {key!r}"
    locs = catalog[key].get("localizations", {})
    orig = fmt_args(key)
    for lang in langs:
        unit = locs.get(lang, {}).get("stringUnit", {})
        assert unit.get("state") == "translated" and unit.get("value"), f"Missing {lang} translation for {key!r}"
        loc = fmt_args(unit["value"])
        if any(p is not None for p, _ in loc):
            assert all(p is not None for p, _ in loc), (key, lang, unit["value"])
            for p, kind in loc:
                assert 0 < p <= len(orig) and kind == orig[p - 1][1], (key, lang, unit["value"])
        else:
            assert [k for _, k in loc] == [k for _, k in orig], (key, lang, unit["value"])
print(f"PASS: all {len(keys)} DesktopZipImporter UI keys translated across 6 languages")

if sys.platform != "darwin":
    print("SKIP: Xcode / Swift checks require macOS")
    sys.exit(0)

env = dict(os.environ)
if Path("/Applications/Xcode-beta.app/Contents/Developer").exists() and "DEVELOPER_DIR" not in env:
    env["DEVELOPER_DIR"] = "/Applications/Xcode-beta.app/Contents/Developer"


def write_raw_zip(path: Path, raw_entries):
    """Build a minimal raw ZIP with explicit raw filename bytes, flags, method, external_attr, crc override."""
    local_parts = []
    cd_parts = []
    offset = 0
    for item in raw_entries:
        name_bytes = item["name"]
        payload = item.get("data", b"")
        method = item.get("method", 0)
        flags = item.get("flags", 0)
        made_by = item.get("made_by", 0)
        ext_attr = item.get("ext_attr", 0)
        crc = item.get("crc", zlib.crc32(payload) & 0xFFFFFFFF)
        if method == 8:
            comp = zlib.compressobj(6, zlib.DEFLATED, -15)
            packed = comp.compress(payload) + comp.flush()
        else:
            packed = payload
        lh = struct.pack(
            "<IHHHHHIIIHH",
            0x04034B50, 20, flags, method, 0, 0, crc, len(packed), len(payload), len(name_bytes), 0,
        ) + name_bytes + packed
        cd = struct.pack(
            "<IHHHHHHIIIHHHHHII",
            0x02014B50, (made_by << 8) | 20, 20, flags, method, 0, 0, crc,
            len(packed), len(payload), len(name_bytes), 0, 0, 0, 0, ext_attr, offset,
        ) + name_bytes
        local_parts.append(lh)
        cd_parts.append(cd)
        offset += len(lh)
    cd_blob = b"".join(cd_parts)
    eocd = struct.pack(
        "<IHHHHIIH",
        0x06054B50, 0, 0, len(raw_entries), len(raw_entries), len(cd_blob), offset, 0,
    )
    path.write_bytes(b"".join(local_parts) + cd_blob + eocd)


IOS_STUBS = """import Foundation
enum MadeiraDock {
    static var prefix: URL { URL(fileURLWithPath: "/tmp/wine") }
    static var drive: URL { prefix.appendingPathComponent("drive_c") }
}
final class LogStore {
    static let shared = LogStore()
    func log(_ s: String) {}
}
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
"""

HARNESS_SWIFT = r"""import Foundation

func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct ZipImportHostCheck {
    static func main() {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let prefix = dir.appendingPathComponent("wine", isDirectory: true)
        let drive = prefix.appendingPathComponent("drive_c", isDirectory: true)
        let fm = FileManager.default
        try! fm.createDirectory(at: drive.appendingPathComponent("windows/system32"), withIntermediateDirectories: true)
        try! fm.createDirectory(at: drive.appendingPathComponent("users/Public/Desktop"), withIntermediateDirectories: true)

        // 1. Single-root game ZIP with Deflate + Stored + __MACOSX junk + unins000.exe
        let gameZip = dir.appendingPathComponent("MyGame.zip")
        var progressCalls = 0
        let res1 = try! DesktopZipImport.unpack(gameZip, into: drive) { _, _ in progressCalls += 1 }
        expect(res1.rootFolder.lastPathComponent == "MyGame", "single-root unwrap: \(res1.rootFolder.path)")
        expect(res1.fileCount == 3, "expected 3 real files (junk skipped), got \(res1.fileCount)")
        expect(progressCalls > 0, "progress callback invoked")
        expect(!fm.fileExists(atPath: res1.rootFolder.appendingPathComponent("__MACOSX").path), "__MACOSX skipped")
        expect(!fm.fileExists(atPath: res1.rootFolder.appendingPathComponent(".DS_Store").path), ".DS_Store skipped")
        expect(res1.suggestedExecutables.map(\.lastPathComponent) == ["Game.exe"],
               "expected only Game.exe suggested, got \(res1.suggestedExecutables.map(\.lastPathComponent))")
        let extractedData = try! String(contentsOf: res1.rootFolder.appendingPathComponent("Mods/readme.txt"), encoding: .utf8)
        expect(extractedData == "hello mods!", "deflated file content matches")

        // 2. Loose-root archive + duplicate import non-clobbering numbering
        let looseZip = dir.appendingPathComponent("Tools.zip")
        let res2a = try! DesktopZipImport.unpack(looseZip, into: drive)
        let res2b = try! DesktopZipImport.unpack(looseZip, into: drive)
        expect(res2a.rootFolder.lastPathComponent == "Tools", "first loose unpack -> Tools")
        expect(res2b.rootFolder.lastPathComponent == "Tools (2)", "second loose unpack -> Tools (2)")
        expect(DesktopZipImport.importedFolders(in: drive).count == 3, "3 imported folders listed")

        // 3. Chinese Windows GB18030 (CP936) ZIP without UTF-8 flag
        let gbkZip = dir.appendingPathComponent("gbk.zip")
        let resGbk = try! DesktopZipImport.unpack(gbkZip, into: drive)
        expect(resGbk.rootFolder.lastPathComponent == "中文游戏", "GB18030 folder decoded: \(resGbk.rootFolder.lastPathComponent)")
        let gbkExe = resGbk.rootFolder.appendingPathComponent("启动游戏.exe")
        expect(fm.fileExists(atPath: gbkExe.path), "GB18030 exe exists")

        // 4. Executable .lnk creation (with Unicode Chinese path) + DesktopApplications.readLink & refresh persistence
        let exeLink = try! DesktopZipImport.createDesktopShortcut(for: gbkExe, shortcutName: "启动游戏", prefix: prefix)
        expect(exeLink.fileName == "启动游戏.lnk" && !exeLink.isDirectory, "exe shortcut created")
        let exeData = try! Data(contentsOf: exeLink.shortcutURL)
        let parsedExe = DesktopApplications.readLink(exeData, name: "启动游戏")
        expect(parsedExe?.target == "C:\\Imported\\中文游戏\\启动游戏.exe", "exe lnk target: \(parsedExe?.target ?? "nil")")
        expect(parsedExe?.workingDirectory == "C:\\Imported\\中文游戏", "exe lnk workdir: \(parsedExe?.workingDirectory ?? "nil")")
        expect(parsedExe?.arguments == "", "exe lnk empty args")

        // 5. Folder .lnk creation -> explorer.exe /e,"C:\..."
        let modsDir = res1.rootFolder.appendingPathComponent("Mods")
        let folderLink = try! DesktopZipImport.createDesktopShortcut(for: modsDir, shortcutName: "Mods", prefix: prefix)
        expect(folderLink.isDirectory && folderLink.fileName == "Mods.lnk", "folder shortcut created")
        let folderData = try! Data(contentsOf: folderLink.shortcutURL)
        let parsedFolder = DesktopApplications.readLink(folderData, name: "Mods")
        expect(parsedFolder?.target == "C:\\windows\\explorer.exe", "folder lnk targets explorer.exe")
        expect(parsedFolder?.arguments == "/e,\"C:\\Imported\\MyGame\\Mods\"", "folder lnk args: \(parsedFolder?.arguments ?? "nil")")
        expect(parsedFolder?.workingDirectory == "C:\\Imported\\MyGame\\Mods", "folder lnk workdir")

        // 6. Generic file .lnk + duplicate collision vs idempotent reuse
        let readme1 = res1.rootFolder.appendingPathComponent("Mods/readme.txt")
        let readme2 = res2a.rootFolder.appendingPathComponent("notes.txt")
        let linkA = try! DesktopZipImport.createDesktopShortcut(for: readme1, shortcutName: "Readme", prefix: prefix)
        let linkASame = try! DesktopZipImport.createDesktopShortcut(for: readme1, shortcutName: "Readme", prefix: prefix)
        let linkB = try! DesktopZipImport.createDesktopShortcut(for: readme2, shortcutName: "Readme", prefix: prefix)
        expect(linkA.fileName == "Readme.lnk" && linkASame.fileName == "Readme.lnk", "identical shortcut reused")
        expect(linkB.fileName == "Readme (2).lnk", "different target with same name gets (2) suffix")

        // 7. DesktopApplications.refresh MUST preserve all user-created shortcuts permanently
        _ = try! DesktopApplications.refresh(prefix: prefix)
        expect(fm.fileExists(atPath: exeLink.shortcutURL.path), "exe .lnk survived refresh")
        expect(fm.fileExists(atPath: folderLink.shortcutURL.path), "folder .lnk survived refresh")
        expect(fm.fileExists(atPath: linkA.shortcutURL.path), "file .lnk survived refresh")
        expect(fm.fileExists(atPath: linkB.shortcutURL.path), "second .lnk survived refresh")

        // 8. Directory browser sorting (folders first, executables next, files last)
        let items = DesktopZipImport.listDirectory(res1.rootFolder)
        expect(items.first?.name == "Mods" && items.first?.isDirectory == true, "folders listed first")
        expect(items[1].isExecutable && items[1].name == "Game.exe", "executables sorted before plain files")

        // 9. Security & error checks (traversal, symlink, encrypted, bad CRC staging cleanup, outside drive)
        func expectThrows(_ label: String, _ block: () throws -> Void) {
            do {
                try block()
                expect(false, "\(label) should have thrown")
            } catch {}
        }
        expectThrows("traversal") { _ = try DesktopZipImport.unpack(dir.appendingPathComponent("evil-traversal.zip"), into: drive) }
        expectThrows("symlink") { _ = try DesktopZipImport.unpack(dir.appendingPathComponent("evil-symlink.zip"), into: drive) }
        expectThrows("encrypted") { _ = try DesktopZipImport.unpack(dir.appendingPathComponent("evil-encrypted.zip"), into: drive) }
        expectThrows("bad-crc") { _ = try DesktopZipImport.unpack(dir.appendingPathComponent("evil-crc.zip"), into: drive) }
        let leftoverStaging = ((try? fm.contentsOfDirectory(atPath: drive.appendingPathComponent("Imported").path)) ?? [])
            .filter { $0.contains(".unpacking-") }
        expect(leftoverStaging.isEmpty, "no staging folder left after error: \(leftoverStaging)")
        let outsideFile = dir.appendingPathComponent("outside.txt")
        try! "hi".write(to: outsideFile, atomically: true, encoding: .utf8)
        expectThrows("outside-drive") { _ = try DesktopZipImport.createDesktopShortcut(for: outsideFile, shortcutName: "Nope", prefix: prefix) }

        print("PASS: all 9 DesktopZipImport streaming, encoding, .lnk and security test suites passed")
    }
}
"""

with tempfile.TemporaryDirectory(prefix="madeira-zip-import-") as folder:
    temp = Path(folder)
    res_dir = temp / "res"
    res_dir.mkdir()
    subprocess.run(
        ["xcrun", "xcstringstool", "compile", str(XCSTRINGS), "--output-directory", str(res_dir)],
        env=env, check=True,
    )
    print("PASS: xcstringstool compiled Localizable.xcstrings cleanly")

    # Build test ZIP fixtures
    with zipfile.ZipFile(temp / "MyGame.zip", "w") as zf:
        zf.writestr("MyGame/Game.exe", b"MZ" + b"\x00" * 2048, compress_type=zipfile.ZIP_STORED)
        zf.writestr("MyGame/unins000.exe", b"MZ" + b"\x00" * 512, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("MyGame/Mods/readme.txt", b"hello mods!", compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("__MACOSX/MyGame/._Game.exe", b"junk", compress_type=zipfile.ZIP_STORED)
        zf.writestr("MyGame/.DS_Store", b"junk", compress_type=zipfile.ZIP_STORED)

    with zipfile.ZipFile(temp / "Tools.zip", "w") as zf:
        zf.writestr("tool.bat", b"@echo hi\r\n", compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("notes.txt", b"notes", compress_type=zipfile.ZIP_STORED)

    write_raw_zip(temp / "gbk.zip", [
        {"name": "中文游戏/启动游戏.exe".encode("gb18030"), "data": b"MZ1234", "method": 8, "flags": 0},
    ])
    write_raw_zip(temp / "evil-traversal.zip", [
        {"name": b"../escape.exe", "data": b"bad", "method": 0},
    ])
    write_raw_zip(temp / "evil-symlink.zip", [
        {"name": b"link", "data": b"/etc/passwd", "method": 0, "made_by": 3, "ext_attr": (0o120777 << 16)},
    ])
    write_raw_zip(temp / "evil-encrypted.zip", [
        {"name": b"secret.txt", "data": b"abc", "method": 0, "flags": 1},
    ])
    write_raw_zip(temp / "evil-crc.zip", [
        {"name": b"broken.txt", "data": b"actual bytes", "method": 8, "crc": 0xDEADBEEF},
    ])

    stubs = temp / "Stubs.swift"
    stubs.write_text(IOS_STUBS, encoding="utf-8")
    harness = temp / "Harness.swift"
    harness.write_text(HARNESS_SWIFT, encoding="utf-8")

    # 3. iOS SwiftUI + UIKit typecheck
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], env=env, text=True).strip()
    subprocess.run(
        [
            "xcrun", "swiftc", "-typecheck",
            "-sdk", sdk,
            "-target", "arm64-apple-ios18.0",
            str(APP / "DesktopZipImporter.swift"),
            str(APP / "DesktopApplications.swift"),
            str(APP / "SteamKeyValues.swift"),
            str(APP / "Localization.swift"),
            str(stubs),
        ],
        env=env, check=True,
    )
    print("PASS: iOS SwiftUI/UIKit typecheck (arm64-apple-ios18.0)")

    # 4. Native macOS execution
    binary = temp / "zip-import-check"
    subprocess.run(
        [
            "xcrun", "swiftc", "-parse-as-library", "-lz",
            str(APP / "DesktopZipImporter.swift"),
            str(APP / "DesktopApplications.swift"),
            str(APP / "SteamKeyValues.swift"),
            str(APP / "Localization.swift"),
            str(harness),
            "-o", str(binary),
        ],
        env=env, check=True,
    )
    subprocess.run([str(binary), str(temp)], env=env, check=True)
