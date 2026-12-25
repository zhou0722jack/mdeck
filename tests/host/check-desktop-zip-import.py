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
src = (APP / "DesktopZipImporter.swift").read_text(encoding="utf-8")
assert ".fileImporter(" not in src, "DesktopZipImporterSheet must use UIDocumentPickerViewController instead of .fileImporter inside a sheet"
assert "UIDocumentPickerViewController(" in src and "allowedPickerContentTypes" in src and "asCopy: true" in src, "Expected single-file UIDocumentPickerViewController with allowedPickerContentTypes and asCopy: true"
assert "DesktopZipFolderPicker" not in src and "forOpeningContentTypes: [.folder]" not in src, "External folder picker must be removed in favor of reading mdeck folder ZIPs directly"
assert '"Read ZIPs in mdeck folder"' in src and "listMdeckDocumentsZips(" in src and "listZipArchives(in:" in src, "Expected zero-copy mdeck Documents ZIP reader UI and scanner"
assert "startAccessingSecurityScopedResource()" in src and "stopAccessingSecurityScopedResource()" in src, "Expected security-scoped resource lifecycle for zero-copy reads"
assert "options: .withoutChanges" in src, "Expected NSFileCoordinator .withoutChanges option for in-place 30 GB reads"
assert "isIdleTimerDisabled" in src, "Expected screen wake-lock guard during long extractions"
assert "cleanupOrphanedArtifacts(" in src, "Expected automatic orphaned staging/Inbox cleanup"
assert "withTaskCancellationHandler" in src, "Expected structured cancellation forwarding to detached unpack worker"
assert "documentPickerWasCancelled(" in src and "removeTemporaryPickedFileIfNeeded(" in src, "Expected cancel handling and temporary copy cleanup"

info_plist = (APP / "Info.plist").read_text(encoding="utf-8")
assert "public.zip-archive" in info_plist and "com.pkware.zip-archive" in info_plist, "Info.plist missing ZIP Viewer CFBundleDocumentTypes"
if sys.platform == "darwin":
    subprocess.run(["plutil", "-lint", str(APP / "Info.plist")], check=True)
print("PASS: project.pbxproj, mdeck-folder Desktop ZIP UI wiring, Info.plist ZIP type, wake lock, and orphan cleanup checks")

# 2. Localization check (require zh-Hans on all keys, validate format specifiers across all translated locales)
catalog = json.loads(XCSTRINGS.read_text(encoding="utf-8"))["strings"]
lit = r'"((?:[^"\\]|\\.)*)"'
keys = {"Import ZIP", "Unpack ZIP & pin to Desktop"}
for m in re.finditer(r'\bL(?:F)?\(\s*' + lit, src):
    keys.add(json.loads('"' + m.group(1) + '"'))
for m in re.finditer(r'\b(?:Text|Button|Label|Section|Picker|Toggle|TextField|navigationTitle|LabeledContent)\(\s*' + lit, src):
    if r'\(' not in m.group(1):
        keys.add(json.loads('"' + m.group(1) + '"'))

fmt_re = re.compile(r'%(?:(\d+)\$)?[-+#0]*(?:\d+|\*)?(?:\.\d+)?(ll|hh|[hlzjtL])?([@diuoxXfFeEgGaAcsp])')


def fmt_args(s):
    return [(int(m[1]) if m[1] else None, (m[2] or "") + m[3])
            for m in fmt_re.finditer(s.replace("%%", ""))]


for key in sorted(keys):
    assert key in catalog, f"Missing Localizable.xcstrings key: {key!r}"
    locs = catalog[key].get("localizations", {})
    orig = fmt_args(key)
    zh_unit = locs.get("zh-Hans", {}).get("stringUnit", {})
    assert zh_unit.get("state") == "translated" and zh_unit.get("value"), f"Missing zh-Hans translation for {key!r}"
    for lang, entry in locs.items():
        unit = entry.get("stringUnit", {})
        if unit.get("state") != "translated" or not unit.get("value"):
            continue
        loc = fmt_args(unit["value"])
        if any(p is not None for p, _ in loc):
            assert all(p is not None for p, _ in loc), (key, lang, unit["value"])
            for p, kind in loc:
                assert 0 < p <= len(orig) and kind == orig[p - 1][1], (key, lang, unit["value"])
        else:
            assert [k for _, k in loc] == [k for _, k in orig], (key, lang, unit["value"])
print(f"PASS: all {len(keys)} DesktopZipImporter UI keys translated in zh-Hans (format parity verified)")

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


def write_sparse_zip64(path: Path, payload: bytes, offset_gt_4gb: int = 0x1_0000_0100):
    """Build a real sparse >4 GB ZIP64 archive on APFS with entry & CD above 4 GiB.
    Consumes only a few KB on disk while exercising full 64-bit pread/ZIP64 parsing."""
    name_bytes = b"BigArchive/payload.bin"
    comp = zlib.compressobj(6, zlib.DEFLATED, -15)
    packed = comp.compress(payload) + comp.flush()
    crc = zlib.crc32(payload) & 0xFFFFFFFF

    # Local header at >4 GB offset with ZIP64 extra field
    lh_extra = struct.pack("<HHQQ", 0x0001, 16, len(payload), len(packed))
    lh = struct.pack(
        "<IHHHHHIIIHH",
        0x04034B50, 45, 0x800, 8, 0, 0, crc, 0xFFFFFFFF, 0xFFFFFFFF, len(name_bytes), len(lh_extra),
    ) + name_bytes + lh_extra + packed

    cd_offset = offset_gt_4gb + len(lh)
    # Central Directory entry using 0xFFFFFFFF sentinels for size, compressed, localOffset, and 0xFFFF for diskStart
    cd_extra = struct.pack("<HHQQQI", 0x0001, 28, len(payload), len(packed), offset_gt_4gb, 0)
    cd = struct.pack(
        "<IHHHHHHIIIHHHHHII",
        0x02014B50, (3 << 8) | 45, 45, 0x800, 8, 0, 0, crc,
        0xFFFFFFFF, 0xFFFFFFFF, len(name_bytes), len(cd_extra), 0, 0xFFFF, 0, 0, 0xFFFFFFFF,
    ) + name_bytes + cd_extra

    z64_eocd_offset = cd_offset + len(cd)
    z64_eocd = struct.pack(
        "<IQHHIIQQQQ",
        0x06064B50, 44, 45, 45, 0, 0, 1, 1, len(cd), cd_offset,
    )
    z64_locator = struct.pack("<IIQI", 0x07064B50, 0, z64_eocd_offset, 1)
    # Classic EOCD with 0xFFFF / 0xFFFFFFFF sentinels (including disk numbers = 0xFFFF)
    eocd = struct.pack(
        "<IHHHHIIH",
        0x06054B50, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0,
    )
    with open(path, "wb") as f:
        f.seek(offset_gt_4gb)
        f.write(lh)
        f.write(cd)
        f.write(z64_eocd)
        f.write(z64_locator)
        f.write(eocd)


def write_truncated_zip64_extra(path: Path):
    """Archive with 0xFFFFFFFF size sentinel in CD but missing ZIP64 extra field."""
    name_bytes = b"broken.bin"
    lh = struct.pack("<IHHHHHIIIHH", 0x04034B50, 45, 0, 0, 0, 0, 0, 0, 0, len(name_bytes), 0) + name_bytes
    cd = struct.pack(
        "<IHHHHHHIIIHHHHHII",
        0x02014B50, 45, 45, 0, 0, 0, 0, 0, 0, 0xFFFFFFFF, len(name_bytes), 0, 0, 0, 0, 0, 0,
    ) + name_bytes
    eocd = struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 1, 1, len(cd), len(lh), 0)
    path.write_bytes(lh + cd + eocd)


IOS_STUBS = """import Foundation
enum MadeiraDock {
    static var prefix: URL { URL(fileURLWithPath: "/tmp/wine") }
    static var drive: URL { prefix.appendingPathComponent("drive_c") }
}
final class LogStore {
    static let shared = LogStore()
    func log(_ s: String) {}
}
struct LibraryEntry {
    var arguments = ""
    var workingDirectory: String?
    static func fromMetadata(_ raw: [String: Any]) throws -> LibraryEntry {
        guard raw["title"] is String, raw["relativePath"] is String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return LibraryEntry(
            arguments: raw["arguments"] as? String ?? "",
            workingDirectory: raw["workingDirectory"] as? String
        )
    }
}
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
"""

HARNESS_SWIFT = r"""import Foundation
import UniformTypeIdentifiers

struct LibraryEntry {
    var arguments = ""
    var workingDirectory: String?
    static func fromMetadata(_ raw: [String: Any]) throws -> LibraryEntry {
        guard raw["title"] is String, raw["relativePath"] is String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return LibraryEntry(
            arguments: raw["arguments"] as? String ?? "",
            workingDirectory: raw["workingDirectory"] as? String
        )
    }
}

func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

@main
struct ZipImportHostCheck {
    static func main() async {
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

        // 10. Picker UTType coverage (fixes grayed-out .zip files on iOS) & non-ZIP rejection & temp cleanup
        let pickerTypes = DesktopZipImport.allowedPickerContentTypes
        func pickerAccepts(_ t: UTType) -> Bool {
            pickerTypes.contains { t.conforms(to: $0) }
        }
        expect(pickerAccepts(.zip), "picker must accept public.zip-archive (.zip)")
        if let pkware = UTType("com.pkware.zip-archive") {
            expect(!pkware.conforms(to: .zip), "com.pkware.zip-archive does not conform to .zip alone (regression guard)")
            expect(pickerAccepts(pkware), "picker must accept com.pkware.zip-archive")
        }
        expect(pickerAccepts(.archive), "picker must accept public.archive")
        expect(pickerAccepts(.data), "picker must accept public.data")
        if let dyn = UTType(filenameExtension: "madeirazipunknown") {
            expect(pickerAccepts(dyn), "picker must accept dynamic dyn.* UTIs")
        }
        expect(!pickerAccepts(.folder), "picker must NOT treat folders as selectable files")
        expect(!pickerAccepts(.directory), "picker must NOT treat directories as selectable files")

        func expectNotZip(_ label: String, _ url: URL) {
            do {
                _ = try DesktopZipImport.coordinatedUnpack(url, into: drive)
                expect(false, "\(label) should have thrown .notZip")
            } catch let err as DesktopZipImport.ImportError {
                expect(err == .notZip, "\(label) expected .notZip, got \(err)")
            } catch {
                expect(false, "\(label) expected ImportError.notZip, got \(error)")
            }
        }
        expectNotZip("plain-text", outsideFile)
        let fakeBin = dir.appendingPathComponent("not-a-zip.rar")
        try! Data(repeating: 0x52, count: 128).write(to: fakeBin)
        expectNotZip("non-zip-binary", fakeBin)
        expectNotZip("directory", modsDir)

        // Coordinated unpack succeeds on a valid ZIP and preserves archive stem
        let coordZip = dir.appendingPathComponent("CoordinatedPack.zip")
        try! fm.copyItem(at: looseZip, to: coordZip)
        let coordRes = try! DesktopZipImport.coordinatedUnpack(coordZip, into: drive)
        expect(coordRes.rootFolder.lastPathComponent == "CoordinatedPack",
               "coordinatedUnpack preserves archive stem: \(coordRes.rootFolder.lastPathComponent)")

        // Temporary copy cleanup only removes files under the configured temporaryDirectory (hermetic to $TMPDIR)
        let isolatedTmp = dir.appendingPathComponent("isolated-tmp", isDirectory: true)
        try! fm.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
        let tempPicked = isolatedTmp.appendingPathComponent("madeira-zip-picker-test-\(UUID().uuidString).zip")
        try! Data("tmp".utf8).write(to: tempPicked)
        DesktopZipImport.removeTemporaryPickedFileIfNeeded(tempPicked, temporaryDirectory: isolatedTmp)
        expect(!fm.fileExists(atPath: tempPicked.path), "temporary picker copy removed after unpack")
        let nonTempFile = drive.appendingPathComponent("keep-me.txt")
        try! Data("keep".utf8).write(to: nonTempFile)
        DesktopZipImport.removeTemporaryPickedFileIfNeeded(nonTempFile, temporaryDirectory: isolatedTmp)
        expect(fm.fileExists(atPath: nonTempFile.path), "non-temporary user file must never be removed")

        // 11. ZIP64 >4 GiB sparse archive parsing & extraction + truncated ZIP64 extra rejection
        let zip64URL = dir.appendingPathComponent("SparseZip64.zip")
        let z64Entries = try! DesktopZipImport.entries(in: zip64URL)
        expect(z64Entries.count == 1, "ZIP64 expected 1 entry, got \(z64Entries.count)")
        expect(z64Entries[0].localOffset == 0x1_0000_0100, "ZIP64 localOffset > 4 GiB: \(z64Entries[0].localOffset)")
        expect(z64Entries[0].size == 65_536, "ZIP64 size decoded: \(z64Entries[0].size)")
        let z64Res = try! DesktopZipImport.unpack(zip64URL, into: drive)
        let z64Out = z64Res.rootFolder.appendingPathComponent("payload.bin")
        let z64Bytes = try! Data(contentsOf: z64Out)
        expect(z64Bytes.count == 65_536 && z64Bytes.first == 0x5A && z64Bytes.last == 0xA5,
               "ZIP64 >4 GiB extracted content exact match")
        do {
            _ = try DesktopZipImport.entries(in: dir.appendingPathComponent("bad-zip64-extra.zip"))
            expect(false, "truncated ZIP64 extra should throw")
        } catch let err as DesktopZipImport.ImportError {
            expect(err == .damaged("zip64-extra"), "expected .damaged(zip64-extra), got \(err)")
        } catch {
            expect(false, "unexpected error for truncated ZIP64 extra: \(error)")
        }

        // 12. Progress throttling & multi-chunk reusable-buffer streaming (many files + >6 MB payload)
        let manyZip = dir.appendingPathComponent("ManyAndMultiChunk.zip")
        var throttledCalls = 0
        var lastDone: UInt64 = 0
        var lastTotal: UInt64 = 0
        let manyRes = try! DesktopZipImport.unpack(manyZip, into: drive, minProgressInterval: 0.15) { done, total in
            throttledCalls += 1
            expect(done >= lastDone, "progress done must be monotonic")
            lastDone = done
            lastTotal = total
        }
        expect(manyRes.fileCount == 202, "expected 202 files, got \(manyRes.fileCount)")
        expect(lastDone == manyRes.totalBytes && lastTotal == manyRes.totalBytes, "final progress matches totalBytes")
        // 202 files + multi-MB chunks must be throttled far below per-file/per-chunk rate
        expect(throttledCalls >= 1 && throttledCalls <= 20, "throttled progress bounded: got \(throttledCalls)")

        // 13. Low-disk-space preflight rejection (fails fast before writing staging files)
        expect(DesktopZipImport.availableDiskSpace(at: drive) != nil, "availableDiskSpace returns volume free bytes")
        do {
            _ = try DesktopZipImport.unpack(gameZip, into: drive, availableSpaceOverride: 1024)
            expect(false, "low disk space should throw .insufficientSpace")
        } catch let err as DesktopZipImport.ImportError {
            if case .insufficientSpace(let needed, let avail) = err {
                expect(avail == 1024 && needed >= DesktopZipImport.diskSpaceSafetyMargin,
                       "insufficientSpace carries needed=\(needed) avail=\(avail)")
            } else {
                expect(false, "expected .insufficientSpace, got \(err)")
            }
        } catch {
            expect(false, "expected ImportError.insufficientSpace, got \(error)")
        }
        let stagingAfterPreflight = ((try? fm.contentsOfDirectory(atPath: drive.appendingPathComponent("Imported").path)) ?? [])
            .filter { $0.contains(".unpacking-") }
        expect(stagingAfterPreflight.isEmpty, "no staging created on low-disk-space preflight failure")

        // 14. Mid-entry cancellation responsiveness & staging cleanup
        let bigStreamZip = dir.appendingPathComponent("BigCancel.zip")
        let cancelStart = DispatchTime.now().uptimeNanoseconds
        let cancelWorker = Task.detached(priority: .userInitiated) { () throws -> DesktopZipImport.UnpackResult in
            try DesktopZipImport.unpack(bigStreamZip, into: drive, minProgressInterval: 0.0) { done, _ in
                if done > 0 {
                    // Yield point verified by outer cancel below
                }
            }
        }
        // Cancel promptly while extraction is active
        let cancelHandle = Task {
            let worker = Task.detached(priority: .userInitiated) { () throws -> DesktopZipImport.UnpackResult in
                try DesktopZipImport.unpack(bigStreamZip, into: drive, minProgressInterval: 0.0) { done, _ in
                    if done >= (2 << 20) {
                        // Allow outer cancellation to take effect mid-file
                        usleep(50_000)
                    }
                }
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        }
        cancelWorker.cancel()
        _ = try? await cancelWorker.value
        try? await Task.sleep(nanoseconds: 20_000_000)
        cancelHandle.cancel()
        do {
            _ = try await cancelHandle.value
            // If extraction completed faster than 20ms on fast SSD, verify cancellation directly with pre-cancelled task
        } catch is CancellationError {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - cancelStart) / 1_000_000.0
            expect(elapsedMs < 3000.0, "cancel responded quickly: \(elapsedMs) ms")
        } catch {
            expect(false, "unexpected error on cancel: \(error)")
        }
        // Deterministic mid-entry cancellation check: cancel inside first chunk callback via shared Task holder
        final class TaskBox: @unchecked Sendable { var task: Task<Void, Never>? }
        let box = TaskBox()
        var didCancel = false
        let tDet = Task.detached(priority: .userInitiated) {
            do {
                _ = try DesktopZipImport.unpack(bigStreamZip, into: drive, minProgressInterval: 0.0) { done, _ in
                    if done > 0 { box.task?.cancel() }
                }
            } catch is CancellationError {
                didCancel = true
            } catch {}
        }
        box.task = tDet
        await tDet.value
        expect(didCancel, "mid-entry cancellation must throw CancellationError inside chunk loop")
        let stagingAfterCancel = ((try? fm.contentsOfDirectory(atPath: drive.appendingPathComponent("Imported").path)) ?? [])
            .filter { $0.contains(".unpacking-") }
        expect(stagingAfterCancel.isEmpty, "staging cleaned up immediately after cancel: \(stagingAfterCancel)")

        // 15. Automatic orphan cleanup (hidden .*.unpacking-* & tmp/*-Inbox, protecting active staging & symlinks)
        let importRoot = drive.appendingPathComponent("Imported", isDirectory: true)
        let orphanStaging = importRoot.appendingPathComponent(".Crashed30GB.unpacking-deadbeef", isDirectory: true)
        try! fm.createDirectory(at: orphanStaging, withIntermediateDirectories: true)
        try! Data(repeating: 0xAB, count: 16_384).write(to: orphanStaging.appendingPathComponent("partial.pak"))

        let fakeTmp = dir.appendingPathComponent("fake-tmp", isDirectory: true)
        try! fm.createDirectory(at: fakeTmp, withIntermediateDirectories: true)
        let orphanInbox = fakeTmp.appendingPathComponent("com.madeira.app-Inbox", isDirectory: true)
        try! fm.createDirectory(at: orphanInbox, withIntermediateDirectories: true)
        try! Data(repeating: 0xCD, count: 32_768).write(to: orphanInbox.appendingPathComponent("Huge30GB.zip"))
        let keepTmpFile = fakeTmp.appendingPathComponent("unrelated.log")
        try! Data("keep".utf8).write(to: keepTmpFile)
        let outsideTarget = dir.appendingPathComponent("outside-keep", isDirectory: true)
        try! fm.createDirectory(at: outsideTarget, withIntermediateDirectories: true)
        let outsideSentinel = outsideTarget.appendingPathComponent("precious.txt")
        try! Data("precious".utf8).write(to: outsideSentinel)
        let symlinkInbox = fakeTmp.appendingPathComponent("evil-Inbox")
        try! fm.createSymbolicLink(at: symlinkInbox, withDestinationURL: outsideTarget)

        let cleanReport = DesktopZipImport.cleanupOrphanedArtifacts(in: drive, temporaryDirectory: fakeTmp)
        expect(cleanReport.removedItems == 2, "expected 2 orphaned artifacts removed, got \(cleanReport.removedItems)")
        expect(cleanReport.reclaimedBytes > 0, "expected reclaimedBytes > 0, got \(cleanReport.reclaimedBytes)")
        expect(!fm.fileExists(atPath: orphanStaging.path), "hidden .*.unpacking-* orphan removed")
        expect(!fm.fileExists(atPath: orphanInbox.path), "tmp/*-Inbox orphan removed")
        expect(fm.fileExists(atPath: res1.rootFolder.path), "legitimate extracted folder preserved")
        expect(fm.fileExists(atPath: keepTmpFile.path), "unrelated tmp file preserved")
        expect(fm.fileExists(atPath: outsideSentinel.path), "symlink target outside tmp must never be touched")

        // Verify active staging protection: calling cleanupOrphanedArtifacts mid-unpack must NOT delete active staging
        var activeCleanupRan = false
        let activeRes = try! DesktopZipImport.unpack(manyZip, into: drive, minProgressInterval: 0.0) { done, _ in
            if !activeCleanupRan && done > 0 {
                activeCleanupRan = true
                let midReport = DesktopZipImport.cleanupOrphanedArtifacts(in: drive, temporaryDirectory: fakeTmp)
                expect(midReport.removedItems == 0, "must not remove active staging folder mid-unpack")
            }
        }
        expect(activeCleanupRan && activeRes.fileCount == 202, "active staging survived concurrent cleanup")

        // 16. Zero-copy mdeck Documents ZIP scanner (root, Inbox, user subfolders; skips Wine drive_c/hidden) + strict non-deletion guard
        let fakeDocs = dir.appendingPathComponent("fake-docs", isDirectory: true)
        let fakeInbox = fakeDocs.appendingPathComponent("Inbox", isDirectory: true)
        let fakeSub = fakeDocs.appendingPathComponent("Games", isDirectory: true)
        let fakeSubNested = fakeSub.appendingPathComponent("RPG", isDirectory: true)
        let fakeDriveC = fakeDocs.appendingPathComponent("drive_c/Imported", isDirectory: true)
        try! fm.createDirectory(at: fakeInbox, withIntermediateDirectories: true)
        try! fm.createDirectory(at: fakeSubNested, withIntermediateDirectories: true)
        try! fm.createDirectory(at: fakeDriveC, withIntermediateDirectories: true)
        let docZip1 = fakeDocs.appendingPathComponent("BigGame.zip")
        let inboxZip = fakeInbox.appendingPathComponent("SharedPack.ZIP")
        let subZip = fakeSub.appendingPathComponent("SubGame.zip")
        let nestedZip = fakeSubNested.appendingPathComponent("DeepGame.zip")
        let driveCZip = fakeDriveC.appendingPathComponent("IgnoreWineInternal.zip")
        let hiddenZip = fakeDocs.appendingPathComponent(".hidden.zip")
        let nonZip = fakeDocs.appendingPathComponent("readme.txt")
        let zipNamedDir = fakeDocs.appendingPathComponent("Folder.zip", isDirectory: true)
        try! fm.copyItem(at: looseZip, to: docZip1)
        try! fm.copyItem(at: looseZip, to: inboxZip)
        try! fm.copyItem(at: looseZip, to: subZip)
        try! fm.copyItem(at: looseZip, to: nestedZip)
        try! fm.copyItem(at: looseZip, to: driveCZip)
        try! fm.copyItem(at: looseZip, to: hiddenZip)
        try! Data("txt".utf8).write(to: nonZip)
        try! fm.createDirectory(at: zipNamedDir, withIntermediateDirectories: true)

        let docsZips = DesktopZipImport.listMdeckDocumentsZips(documentsDirectory: fakeDocs)
        expect(Set(docsZips.map(\.name)) == Set(["BigGame.zip", "SharedPack.ZIP", "SubGame.zip", "DeepGame.zip"]),
               "listMdeckDocumentsZips must find Documents + Inbox + user subfolders while skipping drive_c/hidden, got \(docsZips.map(\.name))")
        let byName = Dictionary(uniqueKeysWithValues: docsZips.map { ($0.name, $0.relativeFolder) })
        expect(byName["BigGame.zip"] == "" && byName["SharedPack.ZIP"] == "Inbox" && byName["SubGame.zip"] == "Games" && byName["DeepGame.zip"] == "Games/RPG",
               "unexpected relativeFolder mapping: \(byName)")
        // Verify removeTemporaryPickedFileIfNeeded NEVER deletes user archives in Documents
        DesktopZipImport.removeTemporaryPickedFileIfNeeded(docZip1, temporaryDirectory: isolatedTmp)
        DesktopZipImport.removeTemporaryPickedFileIfNeeded(inboxZip, temporaryDirectory: isolatedTmp)
        DesktopZipImport.removeTemporaryPickedFileIfNeeded(subZip, temporaryDirectory: isolatedTmp)
        expect(fm.fileExists(atPath: docZip1.path) && fm.fileExists(atPath: inboxZip.path) && fm.fileExists(atPath: subZip.path),
               "user .zip files outside temporaryDirectory must never be deleted")

        print("PASS: all 16 DesktopZipImport mdeck-folder, ZIP64 >4GiB, throttling, cancel, disk-preflight, orphan-cleanup, encoding, .lnk and security suites passed")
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

    # ZIP64 >4 GiB sparse archive (APFS sparse file, ~4 KB real disk) + truncated ZIP64 extra
    z64_payload = bytes([0x5A]) + bytes([(i * 31) & 0xFF for i in range(65_534)]) + bytes([0xA5])
    write_sparse_zip64(temp / "SparseZip64.zip", z64_payload)
    write_truncated_zip64_extra(temp / "bad-zip64-extra.zip")

    # Many files + multi-chunk (>6 MB) archive for throttling & reusable-buffer streaming
    with zipfile.ZipFile(temp / "ManyAndMultiChunk.zip", "w") as zf:
        zf.writestr("Pack/big_stored.bin", os.urandom(3 * 1024 * 1024), compress_type=zipfile.ZIP_STORED)
        zf.writestr("Pack/big_deflated.bin", (b"MadeiraZipStream!" * 200_000), compress_type=zipfile.ZIP_DEFLATED)
        for i in range(200):
            zf.writestr(f"Pack/files/f_{i:03d}.txt", f"file {i}\n", compress_type=zipfile.ZIP_DEFLATED)

    # Multi-chunk deflated archive for mid-entry cancellation test (12 MB uncompressed across 6x 2 MB chunks)
    with zipfile.ZipFile(temp / "BigCancel.zip", "w") as zf:
        zf.writestr("CancelTest/huge.bin", (b"0123456789ABCDEF" * (768 * 1024)), compress_type=zipfile.ZIP_DEFLATED)

    stubs = temp / "Stubs.swift"
    stubs.write_text(IOS_STUBS, encoding="utf-8")
    harness = temp / "Harness.swift"
    harness.write_text(HARNESS_SWIFT, encoding="utf-8")

    # 3. iOS SwiftUI + UIKit typecheck (-warnings-as-errors)
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], env=env, text=True).strip()
    subprocess.run(
        [
            "xcrun", "swiftc", "-typecheck", "-warnings-as-errors",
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
    print("PASS: iOS SwiftUI/UIKit typecheck -warnings-as-errors (arm64-apple-ios18.0)")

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
