#!/usr/bin/env python3
"""Exercise production Swift/C routines with temporary files, offline on Linux and macOS."""
import io
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
swift = os.environ.get("SWIFTC", "swiftc")


def part(source, start, end="\n    }"):
    i = source.index(start)
    return source[i:source.index(end, i) + len(end)] + "\n"


def execute(*cmd):
    subprocess.run(cmd, check=True, cwd=tmp)


def stores():
    steam = (app / "SwiftSteam/Content/DepotDownloader.swift").read_text()
    epic = (app / "SwiftEpic/EpicDownloader.swift").read_text()
    ea = (app / "SwiftEA/EADownloader.swift").read_text()
    gog = (app / "SwiftGOG/GOGDownloader.swift").read_text()
    assert "Self.checkFile(check.path, chunks: check.chunks)" in steam and "whole: file.contentSHA" in steam
    assert epic.index("EpicCodec.sha1(of: url") < epic.index("if digest == item.file.sha1") < epic.index("journal.record(item.file)")
    assert "if try Self.matches(url, entry" in ea and "if try Self.matches(url, item.file" in gog
    assert all("journal.contains(" not in s for s in (epic, ea, gog))
    bridge = tmp / "checks.h"
    # Only the hash provider and Darwin's caching hints differ on Linux.
    bridge.write_text("""
#ifdef __APPLE__
#include <CommonCrypto/CommonDigest.h>
#else
#include <openssl/sha.h>
#include <openssl/md5.h>
typedef SHA_CTX CC_SHA1_CTX;
typedef unsigned int CC_LONG;
enum { CC_SHA1_DIGEST_LENGTH = 20 }; static const int F_NOCACHE = -1, F_RDAHEAD = -1;
static inline void CC_SHA1_Init(SHA_CTX *p) { SHA1_Init(p); }
static inline void CC_SHA1_Update(SHA_CTX *p, const void *b, unsigned n) { SHA1_Update(p,b,n); }
static inline void CC_SHA1_Final(unsigned char *b, SHA_CTX *p) { SHA1_Final(b,p); }
static inline unsigned char *CC_SHA1(const void *p, unsigned n, unsigned char *b) { return SHA1(p,n,b); }
#endif
""")
    src = r'''import Foundation
#if os(Linux)
func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T { try body() }
enum Insecure {
    struct SHA1 {
        var data = Data()
        mutating func update(data: Data) { self.data.append(data) }
        func finalize() -> Data { compute(data) }
    }
    enum MD5 {
        static func hash(data: Data) -> [UInt8] {
            var digest = [UInt8](repeating: 0, count: 16)
            _ = data.withUnsafeBytes { checksMD5($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &digest) }
            return digest
        }
    }
}
let checksMD5 = MD5
#else
import CryptoKit
#endif
func compute(_ data: Data) -> Data {
    var b = [UInt8](repeating: 0, count: 20)
    _ = data.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(data.count), &b) }
    return Data(b)
}
enum SteamError: Error { case checksumMismatch }
enum SteamLog { static func event(_ line: String) {} }
enum DepotManifest { struct ChunkEntry { let offset: UInt64, uncompressedSize: UInt32, sha: Data } }
struct EAZipEntry { let uncompressedSize: Int64, crc32: UInt32 }
struct GOGFile { struct Chunk { let size: Int, md5: String }; let chunks: [Chunk] }
''' + part((app / "SwiftEA/EAFormats.swift").read_text(), 'struct EACRC32 {', '\n}') + '''
enum GOGCodec {
''' + part(gog, "static func md5(", "\n") + '''
}
enum Files {
    static func sha1(_ data: Data) -> Data { compute(data) }
''' + part(steam, "struct Verification {") + part(steam, "nonisolated static func checkFile(")
    src += part(ea, "static func matches(") + part(gog, "static func matches(")
    src += part((app / "SwiftEpic/EpicFormats.swift").read_text(), "static func sha1(of") + '''
}
let target = URL(fileURLWithPath: "game.bin")
let good = Data("abc".utf8)
let chunk = DepotManifest.ChunkEntry(offset: 0, uncompressedSize: 3, sha: compute(good))
let verification = Files.Verification(depot: 1, file: 0, size: 3, indices: [0])
for body in ["abc", "abd", "ab", "abcX", ""] {
    try Data(body.utf8).write(to: target)
    let expected = body == "abc"
    let steam = try? Files.checkFile(target.path, chunks: [chunk], whole: compute(good), verification: verification)
    let pieces = try Files.checkFile(target.path, chunks: [chunk])
    precondition(pieces == [body.hasPrefix("abc")] && (steam == [true]) == expected)
    let epic = try Files.sha1(of: target)
    let gog = try Files.matches(target, GOGFile(chunks: [.init(size: 3, md5: "900150983cd24fb0d6963f7d28e17f72")]))
    let ea = try Files.matches(target, EAZipEntry(uncompressedSize: 3, crc32: 0x352441c2))
    precondition((epic == compute(good)) == expected && gog == expected && ea == expected)
}
try FileManager.default.createSymbolicLink(atPath: "linked.bin", withDestinationPath: target.path)
precondition((try? Files.checkFile("linked.bin", chunks: [chunk])) == nil)
print("PASS: Steam chunk and whole, Epic SHA-1, GOG chunk MD5, EA CRC-32 re-read same-size, short, long and empty files")
'''
    (tmp / "main.swift").write_text(src)
    libs = ["-lcrypto"] if sys.platform == "linux" else []
    execute(swift, "-import-objc-header", bridge, "main.swift", *libs, "-o", "stores")
    execute("./stores")


def saves():
    for name, second in [("good", "second"), ("bad", "second"), ("dup", "FIRST"), ("link", "linked/second"),
                         ("unsafe", "../escape")]:
        file = tmp / (name + ".zip")
        with zipfile.ZipFile(file, "w") as z:
            if name != "unsafe":
                z.writestr("users/mobile/first", b"new", compress_type=zipfile.ZIP_DEFLATED)
            z.writestr("users/mobile/" + second, b"last-payload")
        if name == "bad":
            file.write_bytes(file.read_bytes().replace(b"last-payload", b"bad!-payload"))
    source = (app / "SavesAndShortcuts.swift").read_text()
    (tmp / "z.h").write_text("#include <zlib.h>\n")
    (tmp / "main.swift").write_text(r'''import Foundation
func L(_ s: String) -> String { s }
func LF(_ s: String, _ a: CVarArg...) -> String { String(format: s, arguments: a) }
enum LibraryError: Error { case message(String) }
enum LibraryModel { static let drive = URL(fileURLWithPath: "drive", isDirectory: true) }
final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
#if os(Linux)
extension URL {
    func startAccessingSecurityScopedResource() -> Bool { false }
    func stopAccessingSecurityScopedResource() {}
}
#endif
''' + part(source, 'struct SaveZipReader', '\n}') + part(source, 'enum SaveBackup {', 'static let maxTotal: UInt64 = 3_500 << 20')
        + part(source, 'static func restore(from url:') + r'''
}
let fm = FileManager.default
let user = LibraryModel.drive.appendingPathComponent("users/mobile")
try fm.createDirectory(at: user, withIntermediateDirectories: true)
let first = user.appendingPathComponent("first")
try Data("old".utf8).write(to: first)
try fm.createSymbolicLink(at: user.appendingPathComponent("linked"), withDestinationURL: user.deletingLastPathComponent())
for name in ["bad", "unsafe", "link", "dup"] {
    precondition((try? SaveBackup.restore(from: URL(fileURLWithPath: name + ".zip"))) == nil)
    precondition((try! Data(contentsOf: first)) == Data("old".utf8))
}
let count = try SaveBackup.restore(from: URL(fileURLWithPath: "good.zip"))
precondition(count == 2 && (try! Data(contentsOf: first)) == Data("new".utf8))
precondition(!fm.fileExists(atPath: "drive/users/escape") && !fm.fileExists(atPath: "drive/users/second"))
precondition(!(try! fm.contentsOfDirectory(atPath: "drive")).contains { $0.hasPrefix(".restore-") })
print("PASS: staged ZIP restore, CRC, duplicate, traversal and linked directory")
''')
    execute(swift, "-import-objc-header", "z.h", "main.swift", "-lz", "-o", "saves")
    execute("./saves")


def privacy_and_settings():
    text = (app / "RecommendedMerge.swift").read_text()
    (tmp / "main.swift").write_text('import Foundation\nenum RecommendedMerge {\n' +
        text[text.index("    static let marker"):text.index("    // MARK: - What Madeira")] + r'''
}
let own = "a = mine\n# b = off\n"
let missing = RecommendedMerge.missing(existing: own, ownLines: "d = custom", recommended: "a = 1\nb = 2\nc = 3\nd = 4\ne = 5\nc = 6", declined: ["e"])
precondition(missing.count == 1 && missing.first?.line == "c = 6")
let added = RecommendedMerge.appending(["c = 6"], to: own, version: "1")
precondition(RecommendedMerge.removing(["c = 6"], from: added) == own)
precondition(RecommendedMerge.removing(["c = 6"], from: added.replacingOccurrences(of: "c = 6", with: "c = edit")).contains("c = edit"))
let original = URL(fileURLWithPath: "raw.txt")
let output = URL(fileURLWithPath: "clean.txt")
let text = "EAAuthCode=fakeCode\nrefresh_token=fakeRefresh\nAuthorization: Bearer fakeBearer\n/home/person/path a@example.invalid 192.0.2.42\n[ERR] renderer unavailable\n" + String(repeating: "gfx 0x00112233\n", count: 400)
try text.write(to: original, atomically: true, encoding: .utf8)
for slim in [false, true] {
    let edits = try PrivacyScrub.copy(from: original, to: output, slim: slim)
    let clean = try String(contentsOf: output, encoding: .utf8)
    precondition(edits >= 4 && clean.contains("[ERR] renderer unavailable"))
    for secret in ["fakeCode","fakeRefresh","fakeBearer","person","a@example.invalid","192.0.2.42"] { precondition(!clean.contains(secret)) }
    precondition((clean.utf8.count < 3000) == slim)
}
precondition((try! String(contentsOf: original, encoding: .utf8)) == text)
precondition((try? PrivacyScrub.copy(from: original, to: original)) == nil)
print("PASS: configuration precedence, declined keys, undo and edits, private and slim exports")
''')
    execute(swift, "main.swift", app / "PrivacyScrub.swift", app / "LogSlim.swift", "-o", "privacy")
    execute("./privacy")


def packages():
    execute(swift, app / "ModsCore.swift", root / "tests/host/mods/main.swift", "-o", "mods")
    execute("./mods")
    (tmp / "wcp.c").write_text('''#include "wcp_untar.h"
int main(int argc, char **argv) {
    return argc == 3 ? wcp_untar_xz(argv[1], argv[2], 5, 64) : 99;
}
''')
    execute("clang", "-Wall", "-Wextra", "-Werror", "-I", app / "SwiftWCP", "wcp.c",
            app / "SwiftWCP/wcp_untar.c", "-llzma", "-o", "wcp")
    for case, name, size in [("ok", "bin/file", 3), ("up", "../outside", 1), ("large", "bin/a", 65),
                             ("symlink", "bin/L", 0), ("parent", "bin/file", 3), ("bad", "broken", 0)]:
        dest = tmp / case
        dest.mkdir()
        if case == "parent":
            (dest / "bin").symlink_to(tmp)
        with tarfile.open(tmp / "a.wcp", "w:xz") as tar:
            entry = tarfile.TarInfo(name)
            entry.size = size
            if case == "symlink":
                entry.type = tarfile.SYMTYPE
                entry.linkname = "../outside"
            tar.addfile(entry, io.BytesIO(b"x" * size))
        if case == "bad":
            (tmp / "a.wcp").write_bytes(b"not an archive")
        rc = subprocess.run(["./wcp", "a.wcp", dest], cwd=tmp).returncode
        assert (rc == 0 if case == "ok" else 0 < rc <= 6), (case, rc)
    assert (tmp / "ok/bin/file").read_bytes() == b"xxx"
    assert not (tmp / "outside").exists() and not (tmp / "file").exists()
    print("PASS: WCP expansion, invalid data, size and path restrictions")


with tempfile.TemporaryDirectory(prefix="madeira-business-") as folder:
    tmp = Path(folder)
    stores()
    saves()
    privacy_and_settings()
    packages()
