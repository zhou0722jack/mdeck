// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Two things players of other Windows game launchers expect:
//
// * Save backups. A game's progress lives in the Wine prefix (C:\users\...),
//   which a prefix reset, an experiment or a reinstall under another bundle
//   id takes with it. Settings › Saves writes every Windows user's Documents,
//   Saved Games and AppData (caches, and Valve's client and web caches, left
//   out) into one zip to keep in Files or iCloud Drive, and puts one back.
// * Home Screen shortcuts. madeira://play?exe=<Windows path> starts that game
//   if it is in the library (after JIT, like Play on its details page). Game
//   details copies the link; the Shortcuts app turns it into a Home Screen icon.

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import zlib

// MARK: - Shortcut links

final class ShortcutRouter: ObservableObject {
    static let shared = ShortcutRouter()

    /// A Windows path waiting for the library to launch it.
    @Published var pendingExe: String?

    static func link(for windowsPath: String) -> String {
        var c = URLComponents()
        c.scheme = "madeira"
        c.host = "play"
        c.queryItems = [URLQueryItem(name: "exe", value: windowsPath)]
        return c.string ?? "madeira://play"
    }

    func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "madeira", url.host?.lowercased() == "play",
              let exe = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "exe" })?.value, !exe.isEmpty else { return }
        LogStore.shared.log("[shortcut] asked to start \(exe)")
        pendingExe = exe
    }
}

/// The Steam game a game in the last Dock session asked to start (LibraryModel.steamRunRequest).
/// The next app run starts it once, if that run begins within 30 minutes.
enum NextSteamApp {
    private static let key = "madeira.nextSteamApp"
    static func set(_ appID: Int) {
        UserDefaults.standard.set(["app": appID, "at": Date().timeIntervalSince1970], forKey: key)
    }
    static func take() -> Int? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        guard let app = saved["app"] as? Int, app > 0, app <= Int(UInt32.max),
              let at = saved["at"] as? Double else { return nil }
        let age = Date().timeIntervalSince1970 - at
        guard age >= 0, age < 30 * 60 else { return nil }
        return app
    }
}

// MARK: - Zip writing (stored)

/// Stored files, bounded to 3.5 GB. At 65,535 files only the count needs ZIP64.
final class SaveZipWriter {
    static let maxEntries = 0xFFFF
    private let handle: FileHandle
    private var central = Data()
    private(set) var count = 0
    private(set) var offset: UInt64 = 0

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
    }

    private static func le16(_ v: Int) -> Data { var x = UInt16(truncatingIfNeeded: v).littleEndian; return Data(bytes: &x, count: 2) }
    private static func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }

    private static func le64(_ v: UInt64) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 8) }

    func add(name: String, data: Data) throws {
        guard count < Self.maxEntries, name.utf8.count <= 0xFFFF,
              offset + UInt64(data.count + name.utf8.count + 30) < UInt32.max else {
            throw LibraryError.message(L("The zip is too large."))
        }
        let n = Data(name.utf8)
        let crc = data.withUnsafeBytes { raw -> UInt32 in
            UInt32(crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count)))
        }
        let size = UInt32(data.count)
        // Version 2.0, UTF-8 names (bit 11), stored, 1980-01-01 00:00.
        var local = Data()
        local += Self.le32(0x0403_4b50); local += Self.le16(20); local += Self.le16(0x0800)
        local += Self.le16(0); local += Self.le16(0); local += Self.le16(0x21)
        local += Self.le32(crc); local += Self.le32(size); local += Self.le32(size)
        local += Self.le16(n.count); local += Self.le16(0); local += n
        var cd = Data()
        cd += Self.le32(0x0201_4b50); cd += Self.le16(20); cd += Self.le16(20); cd += Self.le16(0x0800)
        cd += Self.le16(0); cd += Self.le16(0); cd += Self.le16(0x21)
        cd += Self.le32(crc); cd += Self.le32(size); cd += Self.le32(size)
        cd += Self.le16(n.count); cd += Self.le16(0); cd += Self.le16(0)
        cd += Self.le16(0); cd += Self.le16(0); cd += Self.le32(0)
        cd += Self.le32(UInt32(offset)); cd += n
        try handle.write(contentsOf: local)
        try handle.write(contentsOf: data)
        offset += UInt64(local.count + data.count)
        central += cd
        count += 1
    }

    func finish() throws {
        var end = Data()
        if count == Self.maxEntries {
            end += Self.le32(0x0606_4b50); end += Self.le64(44)
            end += Self.le16(45); end += Self.le16(45)
            end += Self.le32(0); end += Self.le32(0)
            end += Self.le64(UInt64(count)); end += Self.le64(UInt64(count))
            end += Self.le64(UInt64(central.count)); end += Self.le64(offset)
            end += Self.le32(0x0706_4b50); end += Self.le32(0)
            end += Self.le64(offset + UInt64(central.count)); end += Self.le32(1)
        }
        end += Self.le32(0x0605_4b50); end += Self.le16(0); end += Self.le16(0)
        end += Self.le16(count); end += Self.le16(count)
        end += Self.le32(UInt32(central.count)); end += Self.le32(UInt32(offset)); end += Self.le16(0)
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: end)
        try handle.close()
    }
}

// MARK: - Zip reading (stored and deflate, zip64 aware)

/// Reads the backup back, or a zip of the same files made elsewhere (the
/// Files app's Compress writes deflate). The file is memory-mapped, not read.
struct SaveZipReader {
    struct Entry { let name: String; let method: Int; let compressedSize: Int; let size: Int; let localOffset: Int; let crc: UInt32 }

    private let data: Data
    let entries: [Entry]

    init(url: URL) throws {
        let b = try Data(contentsOf: url, options: .alwaysMapped)
        data = b
        func fail(_ m: String) -> Error { LibraryError.message(m) }
        func u16(_ o: Int) throws -> Int {
            guard o >= 0, o + 2 <= b.count else { throw fail(L("The zip is truncated.")) }
            return Int(b[b.startIndex + o]) | Int(b[b.startIndex + o + 1]) << 8
        }
        func u32(_ o: Int) throws -> Int { let lo = try u16(o), hi = try u16(o + 2); return lo | hi << 16 }
        func u64(_ o: Int) throws -> Int {
            let lo = try u32(o), hi = try u32(o + 4)
            guard hi < 0x10000 else { throw fail(L("The zip is too large.")) }
            return lo | hi << 32
        }
        guard b.count >= 22 else { throw fail(L("Not a zip file.")) }
        var eocd = -1
        var p = b.count - 22
        let lowest = max(0, b.count - 22 - 65_535)
        while p >= lowest {
            if try u32(p) == 0x0605_4b50 { eocd = p; break }
            p -= 1
        }
        guard eocd >= 0 else { throw fail(L("Not a zip file.")) }
        var count = try u16(eocd + 10)
        var cdOffset = try u32(eocd + 16)
        // Older Madeira backups used a literal 65,535 with no ZIP64 locator.
        let loc = eocd - 20
        let locator = loc >= 0 ? try u32(loc) : 0
        var cdSize = try u32(eocd + 12)
        if (count == 0xFFFF && locator == 0x0706_4b50) || cdOffset == 0xFFFF_FFFF || cdSize == 0xFFFF_FFFF {
            guard try u32(loc) == 0x0706_4b50 else { throw fail(L("Broken zip64 record.")) }
            let z = try u64(loc + 8)
            guard try u32(z) == 0x0606_4b50 else { throw fail(L("Broken zip64 record.")) }
            count = try u64(z + 32)
            cdSize = try u64(z + 40)
            cdOffset = try u64(z + 48)
        }
        var list: [Entry] = []
        var q = cdOffset
        for _ in 0..<count {
            guard try u32(q) == 0x0201_4b50 else { throw fail(L("Broken zip directory.")) }
            let method = try u16(q + 10)
            var csize = try u32(q + 20)
            var usize = try u32(q + 24)
            let nlen = try u16(q + 28), elen = try u16(q + 30), clen = try u16(q + 32)
            var loff = try u32(q + 42)
            guard q + 46 + nlen <= b.count else { throw fail(L("The zip is truncated.")) }
            let start = b.startIndex + q + 46
            let name = String(decoding: b[start..<(start + nlen)], as: UTF8.self)
            // zip64 extra field: the 0xFFFFFFFF fields, in this order.
            var x = q + 46 + nlen
            let xend = x + elen
            while x + 4 <= xend {
                let id = try u16(x), len = try u16(x + 2)
                if id == 0x0001 {
                    var f = x + 4
                    if usize == 0xFFFF_FFFF { usize = try u64(f); f += 8 }
                    if csize == 0xFFFF_FFFF { csize = try u64(f); f += 8 }
                    if loff == 0xFFFF_FFFF { loff = try u64(f) }
                }
                x += 4 + len
            }
            list.append(Entry(name: name, method: method, compressedSize: csize, size: usize, localOffset: loff, crc: UInt32(try u32(q + 16))))
            q += 46 + nlen + elen + clen
        }
        guard q == cdOffset + cdSize, q <= eocd else { throw fail(L("Broken zip directory.")) }
        entries = list
    }

    func extract(_ e: Entry) throws -> Data {
        let b = data
        let o = e.localOffset
        guard o >= 0, o + 30 <= b.count,
              b[b.startIndex + o] == 0x50, b[b.startIndex + o + 1] == 0x4b,
              b[b.startIndex + o + 2] == 0x03, b[b.startIndex + o + 3] == 0x04 else {
            throw LibraryError.message(LF("Broken zip entry %@.", String(describing: (e.name))))
        }
        let nlen = Int(b[b.startIndex + o + 26]) | Int(b[b.startIndex + o + 27]) << 8
        let elen = Int(b[b.startIndex + o + 28]) | Int(b[b.startIndex + o + 29]) << 8
        let start = o + 30 + nlen + elen
        guard e.compressedSize >= 0, start + e.compressedSize <= b.count else { throw LibraryError.message(L("The zip is truncated.")) }
        guard e.size <= SaveBackup.maxFile, e.compressedSize <= SaveBackup.maxFile * 2 else {
            throw LibraryError.message(L("The zip is too large."))
        }
        let flags = Int(b[o + 6]) | Int(b[o + 7]) << 8
        let localCRC = (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[o + 14 + $1]) << ($1 * 8) }
        guard flags & 1 == 0, flags & 8 != 0 || localCRC == e.crc,
              Int(b[o + 8]) | Int(b[o + 9]) << 8 == e.method,
              b[(o + 30)..<(o + 30 + nlen)].elementsEqual(e.name.utf8) else {
            throw LibraryError.message(LF("Broken zip entry %@.", e.name))
        }
        let src = b.subdata(in: (b.startIndex + start)..<(b.startIndex + start + e.compressedSize))
        let plain: Data
        switch e.method {
        case 0:
            plain = src
        case 8:
            // Require the end of the raw DEFLATE stream, including for an empty file.
            var stream = z_stream()
            guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw LibraryError.message(LF("%@ could not be decompressed.", e.name))
            }
            defer { inflateEnd(&stream) }
            var out = Data(count: e.size + 1)
            let status = out.withUnsafeMutableBytes { dst in
                src.withUnsafeBytes { input in
                    stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(input.count)
                    stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(dst.count)
                    return inflate(&stream, Z_FINISH)
                }
            }
            guard status == Z_STREAM_END, stream.total_out == e.size, stream.avail_in == 0 else {
                throw LibraryError.message(LF("%@ could not be decompressed.", e.name))
            }
            out.removeLast()
            plain = out
        default:
            throw LibraryError.message(LF("%@ uses zip method %@, which is not supported.", String(describing: (e.name)), String(describing: (e.method))))
        }
        let crc = plain.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
        guard plain.count == e.size, crc == e.crc else {
            throw LibraryError.message(LF("Broken zip entry %@.", e.name))
        }
        return plain
    }
}

// MARK: - Save backups

enum SaveBackup {
    /// Folders under each C:\users\<name> that hold saves and settings.
    static let roots = ["Documents", "Saved Games", "AppData/Roaming", "AppData/LocalLow", "AppData/Local"]
    /// Folder names that are caches or Windows' own files, never saves.
    /// "steam" and "htmlcache": the Steam client Madeira Dock runs keeps its sign-in
    /// state (local.vdf) and web cookies under AppData\Local\Steam; never in a backup.
    static let skipped: Set<String> = ["madeira", "temp", "shadercache", "d3dscache", "nvidia", "microsoft",
                                       "cache", "caches", "crashdumps", "logs", "webcache", "steam", "htmlcache"]
    static let maxFile = 256 << 20
    static let maxTotal: UInt64 = 3_500 << 20

    struct BackupResult { let url: URL; let files: Int; let bytes: UInt64; let leftOut: Int }

    /// Writes the zip into the temporary directory; entries are named from
    /// drive_c ("users/<name>/Documents/..."), which is where restore puts them.
    static func backup() throws -> BackupResult {
        let fm = FileManager.default
        let drive = LibraryModel.drive
        let users = drive.appendingPathComponent("users", isDirectory: true)
        guard fm.fileExists(atPath: users.path) else { throw LibraryError.message(L("There is no Windows drive yet.")) }
        let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm"
        let out = fm.temporaryDirectory.appendingPathComponent("Madeira-saves-\(stamp.string(from: Date())).zip")
        try? fm.removeItem(at: out)
        var completed = false
        defer { if !completed { try? fm.removeItem(at: out) } }
        let zip = try SaveZipWriter(url: out)
        var leftOut = 0
        for user in try fm.contentsOfDirectory(atPath: users.path) {
            let profile = users.appendingPathComponent(user)
            guard try fm.attributesOfItem(atPath: profile.path)[.type] as? FileAttributeType == .typeDirectory else { continue }
            for root in roots {
                let base = "users/\(user)/\(root)"
                let dir = drive.appendingPathComponent(base, isDirectory: true)
                // A missing optional save root is normal. Other failures must be visible.
                do {
                    guard try fm.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory else { continue }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    continue
                }
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]
                var readError: Error?
                guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                    readError = error
                    return false
                }) else { throw CocoaError(.fileReadUnknown) }
                let depth = dir.standardizedFileURL.pathComponents.count
                while let file = walker.nextObject() as? URL {
                    let values = try file.resourceValues(forKeys: keys)
                    if values.isSymbolicLink == true { continue }
                    if values.isDirectory == true {
                        if skipped.contains(file.lastPathComponent.lowercased()) { walker.skipDescendants() }
                        continue
                    }
                    guard values.isRegularFile == true else { continue }
                    guard let size = values.fileSize else { throw CocoaError(.fileReadUnknown) }
                    guard size <= maxFile, zip.offset + UInt64(size) <= maxTotal,
                          zip.count < SaveZipWriter.maxEntries else { leftOut += 1; continue }
                    let data = try Data(contentsOf: file)
                    guard data.count == size else { throw LibraryError.message(LF("Could not read %@.", file.lastPathComponent)) }
                    let rel = file.standardizedFileURL.pathComponents.dropFirst(depth).joined(separator: "/")
                    try zip.add(name: base + "/" + rel, data: data)
                }
                if let readError { throw readError }
            }
        }
        try zip.finish()
        completed = true
        LogStore.shared.log("[saves] backup: \(zip.count) files, \(zip.offset) bytes, \(leftOut) left out")
        return BackupResult(url: out, files: zip.count, bytes: zip.offset, leftOut: leftOut)
    }

    /// Puts a backup's files back (overwriting). Only entries under users/.
    static func restore(from url: URL) throws -> Int {
        let drive = LibraryModel.drive
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let zip = try SaveZipReader(url: url)
        let fm = FileManager.default
        let staging = drive.appendingPathComponent(".restore-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        var pending: [(file: URL, destination: URL)] = []
        var total: UInt64 = 0
        var destinations = Set<String>()
        for e in zip.entries where !e.name.hasSuffix("/") {
            let parts = e.name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3, parts[0].lowercased() == "users",
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { continue }
            guard !e.name.contains("\0"), !e.name.contains("\\"), destinations.insert(e.name.lowercased()).inserted else {
                throw LibraryError.message(LF("Broken zip entry %@.", e.name))
            }
            var dst = drive
            for (index, component) in parts.enumerated() {
                dst.appendPathComponent(component)
                // Do not traverse a Wine symlink, including a dangling link. Check
                // every destination before committing any of the staged saves.
                var info = stat()
                if lstat(dst.path, &info) == 0 {
                    let expected = index == parts.count - 1 ? S_IFREG : S_IFDIR
                    guard info.st_mode & S_IFMT == expected else {
                        throw LibraryError.message(LF("Broken zip entry %@.", e.name))
                    }
                } else if errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            total += UInt64(e.size)
            guard total <= maxTotal else { throw LibraryError.message(L("The zip is too large.")) }
            let file = staging.appendingPathComponent(String(pending.count))
            try zip.extract(e).write(to: file)
            pending.append((file, dst))
        }
        let n = pending.count
        if n == 0 { throw LibraryError.message(L("That zip holds no saves (nothing under users/).")) }
        // Validate and stage every save before the first same-volume atomic replacement.
        for (_, dst) in pending {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        for (file, dst) in pending {
            guard rename(file.path, dst.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        LogStore.shared.log("[saves] restored \(n) files from \(url.lastPathComponent)")
        return n
    }
}

struct ActivitySheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// Settings › Saves.
struct SavesSection: View {
    @State private var busy = false
    @State private var message: String?
    @State private var shareURL: URL?
    @State private var importing = false
    @State private var pendingRestore: URL?

    var body: some View {
        Section {
            Button {
                busy = true
                message = nil
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Swift.Result { try SaveBackup.backup() }
                    DispatchQueue.main.async {
                        busy = false
                        switch r {
                        case .success(let b):
                            message = "\(b.files) files, \(ByteCountFormatter.string(fromByteCount: Int64(b.bytes), countStyle: .file))"
                                + (b.leftOut > 0 ? LF("; %@ very large files left out", String(describing: (b.leftOut))) : "")
                            shareURL = b.url
                        case .failure(let e):
                            message = e.localizedDescription
                        }
                    }
                }
            } label: {
                HStack {
                    Label("Back up saves", systemImage: "externaldrive.badge.icloud")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy)
            Button { importing = true } label: {
                Label("Restore saves from a backup…", systemImage: "arrow.uturn.backward.circle")
            }
            .disabled(busy)
            if let m = message { Text(m).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Saves")
        } footer: {
            Text("A backup is one zip of every Windows user's Documents, Saved Games and AppData (caches left out), "
                 + L("to keep in Files or iCloud Drive. Restoring puts those files back and overwrites saves with ")
                 + L("the same names."))
        }
        // The zip is a copy made for sharing: removed once the share sheet closes.
        .sheet(item: Binding(get: { shareURL.map { SharedFile(url: $0) } }, set: {
            if $0 == nil {
                if let url = shareURL { try? FileManager.default.removeItem(at: url) }
                shareURL = nil
            }
        })) { f in
            ActivitySheet(items: [f.url])
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { r in
            if case .success(let url) = r { pendingRestore = url }
        }
        .confirmationDialog(LF("Restore saves from %@?", String(describing: (pendingRestore?.lastPathComponent ?? "the backup"))),
                            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } }),
                            titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                guard let url = pendingRestore else { return }
                pendingRestore = nil
                busy = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Swift.Result { try SaveBackup.restore(from: url) }
                    DispatchQueue.main.async {
                        busy = false
                        switch r {
                        case .success(let n): message = LF("%@ files restored.", String(describing: (n)))
                        case .failure(let e): message = e.localizedDescription
                        }
                    }
                }
            }
        } message: {
            Text("Files with the same names in C:\\users are overwritten.")
        }
    }
}
