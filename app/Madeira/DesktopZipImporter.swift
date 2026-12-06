// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Darwin
import Foundation
import zlib
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Streams a user-selected `.zip` archive into `drive_c/Imported/`, lets the
/// user browse the extracted folders and files, and writes real Windows `.lnk`
/// shortcuts directly onto `drive_c/users/Public/Desktop/`.
enum DesktopZipImport {

    // MARK: - Error & Result Models

    enum ImportError: LocalizedError, Equatable {
        case notZip
        case emptyArchive
        case damaged(String)
        case unsupported(String)
        case unsafeName(String)
        case outsideDrive
        case targetMissing
        case insufficientSpace(needed: UInt64, available: UInt64)
        case ioFailed(String)

        var errorDescription: String? {
            switch self {
            case .notZip:
                return L("The selected file is not a valid .zip archive.")
            case .emptyArchive:
                return L("The ZIP archive does not contain any files.")
            case .damaged(let detail):
                return LF("The ZIP archive appears damaged (%@).", detail)
            case .unsupported(let detail):
                return LF("This ZIP archive uses an unsupported feature (%@).", detail)
            case .unsafeName(let name):
                return LF("The ZIP archive contains an unsafe path (%@).", name)
            case .outsideDrive:
                return L("The selected item is outside Wine's C: drive.")
            case .targetMissing:
                return L("The selected file or folder no longer exists.")
            case .insufficientSpace(let needed, let available):
                return LF(
                    "File operation failed (%@).",
                    "not enough free space: \(DesktopZipImport.formatBytes(needed)) needed, \(DesktopZipImport.formatBytes(available)) available"
                )
            case .ioFailed(let detail):
                return LF("File operation failed (%@).", detail)
            }
        }
    }

    struct CleanupReport: Equatable, Sendable {
        let removedItems: Int
        let reclaimedBytes: UInt64
    }

    struct ZipEntry: Equatable, Sendable {
        let name: String          // "/" separators, no leading or trailing "/"
        let directory: Bool
        let method: Int
        let crc: UInt32
        let compressed: UInt64
        let size: UInt64
        let localOffset: UInt64
    }

    struct UnpackResult: Equatable, Sendable {
        let rootFolder: URL
        let fileCount: Int
        let folderCount: Int
        let totalBytes: UInt64
        let suggestedExecutables: [URL]
    }

    struct BrowseItem: Identifiable, Hashable, Sendable {
        let url: URL
        let name: String
        let isDirectory: Bool
        let isExecutable: Bool
        let sizeBytes: UInt64

        var id: String { url.path }
    }

    struct ZipArchiveItem: Identifiable, Equatable, Sendable {
        let url: URL
        let name: String
        let sizeBytes: UInt64
        let modifiedAt: Date

        var id: String { url.path }
    }

    struct ShortcutResult: Identifiable, Equatable, Sendable {
        var id: String { shortcutURL.path }
        let shortcutURL: URL
        let fileName: String
        let displayName: String
        let windowsTarget: String
        let isDirectory: Bool
    }

    // MARK: - Constants & Path Helpers

    static let importFolderName = "Imported"
    static let executableExtensions: Set<String> = ["exe", "com", "bat", "cmd"]
    static let streamBufferSize = 2 << 20              // 2 MB reusable read/write buffers (4 MB flat RAM)
    static let diskSpaceSafetyMargin: UInt64 = 256 << 20 // 256 MB headroom required before extraction
    static let defaultProgressInterval: TimeInterval = 0.15

    private final class ActiveStagingRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var paths = Set<String>()

        func insert(_ path: String) {
            lock.lock()
            paths.insert(path)
            lock.unlock()
        }

        func remove(_ path: String) {
            lock.lock()
            paths.remove(path)
            lock.unlock()
        }

        func snapshot() -> Set<String> {
            lock.lock()
            let copy = paths
            lock.unlock()
            return copy
        }
    }

    private static let activeStaging = ActiveStagingRegistry()

    #if canImport(UniformTypeIdentifiers)
    /// Content types accepted by the iOS document picker for ZIP import.
    ///
    /// `UTType.zip` (`public.zip-archive`) alone grays out `.zip` files on iOS
    /// whenever Files / Downloads / WeChat / cloud File Providers / external
    /// drives report `com.pkware.zip-archive` (a supertype of `.zip`, so it does
    /// not conform to `.zip`), `public.archive`, `public.data`, or dynamic `dyn.*`
    /// UTIs. Including `.archive` and `.data` keeps every `.zip` selectable while
    /// leaving folders browsable (folders conform to `.item`/`.directory`, not
    /// `.data`), and `entries(in:)` validates the ZIP structure with a clear error
    /// if a non-ZIP file is picked.
    static var allowedPickerContentTypes: [UTType] {
        var seen = Set<String>()
        let candidates: [UTType?] = [
            .zip,
            UTType("com.pkware.zip-archive"),
            UTType(filenameExtension: "zip"),
            .archive,
            .data,
        ]
        return candidates.compactMap { $0 }.filter { seen.insert($0.identifier).inserted }
    }
    #endif

    /// Lists `.zip` archives directly inside `folder` (non-recursive, skipping hidden files
    /// and directories) sorted newest first, then largest first, then by name.
    static func listZipArchives(in folder: URL) -> [ZipArchiveItem] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [ZipArchiveItem] = []
        for url in urls {
            guard url.pathExtension.lowercased() == "zip" else { continue }
            guard let rv = try? url.resourceValues(forKeys: keys) else { continue }
            if rv.isDirectory == true || rv.isSymbolicLink == true { continue }
            let size = UInt64(max(0, rv.fileSize ?? 0))
            let modified = rv.contentModificationDate ?? .distantPast
            out.append(ZipArchiveItem(url: url, name: url.lastPathComponent, sizeBytes: size, modifiedAt: modified))
        }
        return out.sorted { a, b in
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            if a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Lists visible subdirectories directly inside `folder` (skipping hidden folders and `wineprefix`),
    /// so a user who granted folder access can drill into nested folders without copying archives.
    static func listSubdirectories(in folder: URL) -> [URL] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let urls = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { url in
            guard let rv = try? url.resourceValues(forKeys: keys) else { return false }
            return rv.isDirectory == true && rv.isSymbolicLink != true
        }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    /// Scans `Documents` ("On My iPad → mdeck") and `Documents/Inbox` for `.zip` archives
    /// that can be stream-extracted directly in place with zero extra copy.
    static func listMdeckDocumentsZips(documentsDirectory: URL? = nil) -> [ZipArchiveItem] {
        guard let docs = documentsDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }
        var seen = Set<String>()
        var all: [ZipArchiveItem] = []
        let candidates = [docs, docs.appendingPathComponent("Inbox", isDirectory: true)]
        for dir in candidates {
            for item in listZipArchives(in: dir) {
                let key = item.url.standardizedFileURL.path
                if seen.insert(key).inserted {
                    all.append(item)
                }
            }
        }
        return all.sorted { a, b in
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            if a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Removes a picker-created temporary copy only when it resides inside this
    /// app's temporary directory (used for `asCopy: true` single-file picks;
    /// NEVER deletes user archives in `Documents` or a security-scoped folder).
    static func removeTemporaryPickedFileIfNeeded(_ url: URL) {
        let tempRoot = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath().standardizedFileURL.path
        let pickedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = tempRoot.hasSuffix("/") ? tempRoot : tempRoot + "/"
        if pickedPath.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Computes approximate on-disk size of a file or directory without following symlinks.
    private static func itemDiskUsage(at url: URL) -> UInt64 {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let rv = try? url.resourceValues(forKeys: keys) else { return 0 }
        if rv.isSymbolicLink == true { return 0 }
        if rv.isDirectory != true {
            return UInt64(max(0, rv.totalFileAllocatedSize ?? rv.fileSize ?? 0))
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let child as URL in enumerator {
            guard let crv = try? child.resourceValues(forKeys: keys) else { continue }
            if crv.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if crv.isDirectory != true {
                total &+= UInt64(max(0, crv.totalFileAllocatedSize ?? crv.fileSize ?? 0))
            }
        }
        return total
    }

    /// Reclaims orphaned hidden staging directories (`drive_c/Imported/.*.unpacking-*`)
    /// left behind by a force-close or crash mid-extract, plus leftover `*-Inbox`
    /// temporary copies inside `temporaryDirectory`. Skips any currently active staging
    /// directory and never follows symlinks outside `temporaryDirectory`.
    @discardableResult
    static func cleanupOrphanedArtifacts(
        in drive: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> CleanupReport {
        let fm = FileManager.default
        let active = activeStaging.snapshot()
        var removedItems = 0
        var reclaimedBytes: UInt64 = 0

        // 1. Orphaned hidden staging directories under drive_c/Imported/
        let importRoot = drive.appendingPathComponent(importFolderName, isDirectory: true)
        if let children = try? fm.contentsOfDirectory(
            at: importRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [] // Do NOT skip hidden files: staging folders start with "."
        ) {
            for item in children {
                let name = item.lastPathComponent
                guard name.hasPrefix("."), name.contains(".unpacking-") else { continue }
                let normalized = item.resolvingSymlinksInPath().standardizedFileURL.path
                if active.contains(normalized) { continue }
                let bytes = itemDiskUsage(at: item)
                if (try? fm.removeItem(at: item)) != nil {
                    removedItems += 1
                    reclaimedBytes &+= bytes
                }
            }
        }

        // 2. Leftover *-Inbox folders/files strictly inside temporaryDirectory
        if active.isEmpty {
            let resolvedTemp = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            let tempPrefix = resolvedTemp.path.hasSuffix("/") ? resolvedTemp.path : resolvedTemp.path + "/"
            if let tmpItems = try? fm.contentsOfDirectory(
                at: resolvedTemp,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: []
            ) {
                for item in tmpItems {
                    let name = item.lastPathComponent
                    guard name.hasSuffix("-Inbox") else { continue }
                    if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
                    let resolvedPath = item.resolvingSymlinksInPath().standardizedFileURL.path
                    guard resolvedPath.hasPrefix(tempPrefix) else { continue }
                    let bytes = itemDiskUsage(at: item)
                    if (try? fm.removeItem(at: item)) != nil {
                        removedItems += 1
                        reclaimedBytes &+= bytes
                    }
                }
            }
        }

        return CleanupReport(removedItems: removedItems, reclaimedBytes: reclaimedBytes)
    }

    /// Returns available space on the destination volume (preferring iOS/APFS
    /// `volumeAvailableCapacityForImportantUsageKey`, falling back to `statvfs`).
    static func availableDiskSpace(at directory: URL) -> UInt64? {
        if let rv = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = rv.volumeAvailableCapacityForImportantUsage,
           important >= 0 {
            return UInt64(important)
        }
        if let rv = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let cap = rv.volumeAvailableCapacity,
           cap >= 0 {
            return UInt64(cap)
        }
        var st = statvfs()
        if statvfs(directory.path, &st) == 0 {
            let (bytes, overflow) = UInt64(st.f_bavail).multipliedReportingOverflow(by: UInt64(st.f_frsize))
            return overflow ? UInt64.max : bytes
        }
        return nil
    }

    private static let ignoredExecutables: [String] = [
        "unins", "uninstall", "crashhandler", "unitycrashhandler",
        "ue4prereq", "ueprereq", "vc_redist", "vcredist", "dxsetup",
        "directx", "dotNetFx".lowercased(), "ndp4", "repair", "卸载", "修复",
    ]

    /// Decodes a ZIP entry filename: honors UTF-8 flag (bit 11), otherwise tries
    /// UTF-8 -> GB18030 (Chinese Windows ZIPs) -> Shift-JIS -> ISO-Latin-1.
    static func decodeEntryName(_ data: Data, utf8Flag: Bool) -> String {
        if utf8Flag, let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb18030)) { return s }
        if let s = String(data: data, encoding: .shiftJIS) { return s }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Returns a normalized relative path using `/`, or nil if it attempts path traversal.
    static func safeRelativeName(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), !normalized.contains(":"), !normalized.contains("\u{0}") else { return nil }
        let rawParts = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let trimmed = rawParts.last == "" ? Array(rawParts.dropLast()) : rawParts
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return trimmed.joined(separator: "/")
    }

    /// macOS Finder metadata entries that should not clutter extracted folders.
    static func isMetadataJunk(_ normalizedName: String) -> Bool {
        let parts = normalizedName.split(separator: "/")
        guard let first = parts.first, let last = parts.last else { return true }
        if first == "__MACOSX" { return true }
        if last == ".DS_Store" || last.hasPrefix("._") { return true }
        return false
    }

    static func sanitizeName(_ raw: String, fallback: String) -> String {
        let cleaned = String(raw.map {
            "\\/:*?\"<>|\0".contains($0) || $0.isNewline ? "_" : $0
        }.prefix(100)).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Computes a `C:\...` Windows path for a file or folder inside `drive`.
    static func windowsPath(for url: URL, in drive: URL) -> String? {
        let root = drive.resolvingSymlinksInPath().standardizedFileURL.path
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard target.hasPrefix(prefix) else { return nil }
        let relative = String(target.dropFirst(prefix.count))
        guard !relative.isEmpty else { return nil }
        return "C:\\" + relative.replacingOccurrences(of: "/", with: "\\")
    }

    static func uniqueChildURL(in directory: URL, preferredName: String, isDirectory: Bool) -> URL {
        let fm = FileManager.default
        let stem = sanitizeName(preferredName, fallback: isDirectory ? "Imported" : "File")
        var candidate = directory.appendingPathComponent(stem, isDirectory: isDirectory)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem) (\(suffix))", isDirectory: isDirectory)
            suffix += 1
        }
        return candidate
    }

    // MARK: - POSIX I/O & ZIP64 Central Directory / Streaming Extraction

    private static func openForReading(_ archive: URL) throws -> (fd: Int32, length: UInt64) {
        let fd = archive.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            while true {
                let res = Darwin.open(path, O_RDONLY)
                if res >= 0 { return res }
                if errno == EINTR { continue }
                return -1
            }
        }
        if fd < 0 {
            let err = errno
            if err == EISDIR { throw ImportError.notZip }
            throw ImportError.ioFailed(String(cString: strerror(err)))
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ImportError.ioFailed(String(cString: strerror(err)))
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            Darwin.close(fd)
            throw ImportError.notZip
        }
        let length = UInt64(max(0, st.st_size))
        if length >= (32 << 20) {
            _ = fcntl(fd, F_NOCACHE, 1)
        }
        return (fd, length)
    }

    private static func openForWriting(_ target: URL, expectedSize: UInt64) throws -> Int32 {
        let fd = target.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            while true {
                let res = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
                if res >= 0 { return res }
                if errno == EINTR { continue }
                return -1
            }
        }
        if fd < 0 {
            let err = errno
            if err == ENOSPC {
                throw ImportError.insufficientSpace(needed: expectedSize, available: 0)
            }
            throw ImportError.ioFailed("create \(target.lastPathComponent): \(String(cString: strerror(err)))")
        }
        if expectedSize >= (8 << 20) {
            _ = fcntl(fd, F_NOCACHE, 1)
        }
        return fd
    }

    private static func preadExact(fd: Int32, at offset: UInt64, into buf: UnsafeMutableRawPointer, count: Int) throws {
        guard count >= 0 else { throw ImportError.damaged("short-read") }
        if count == 0 { return }
        guard offset <= UInt64(Int64.max),
              offset <= UInt64(Int64.max) - UInt64(count) else {
            throw ImportError.damaged("offset-overflow")
        }
        var done = 0
        while done < count {
            let n = Darwin.pread(fd, buf.advanced(by: done), count - done, off_t(offset + UInt64(done)))
            if n > 0 {
                done += n
            } else if n == 0 {
                throw ImportError.damaged("short-read")
            } else if errno == EINTR {
                continue
            } else {
                throw ImportError.ioFailed(String(cString: strerror(errno)))
            }
        }
    }

    private static func preadExactData(fd: Int32, at offset: UInt64, count: Int) throws -> Data {
        guard count >= 0 else { throw ImportError.damaged("short-read") }
        if count == 0 { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw ImportError.damaged("short-read") }
            try preadExact(fd: fd, at: offset, into: base, count: count)
        }
        return data
    }

    private static func writeAll(fd: Int32, from buf: UnsafeRawPointer, count: Int, neededHint: UInt64) throws {
        var done = 0
        while done < count {
            let n = Darwin.write(fd, buf.advanced(by: done), count - done)
            if n > 0 {
                done += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                let err = errno
                if err == ENOSPC {
                    throw ImportError.insufficientSpace(needed: neededHint, available: 0)
                }
                throw ImportError.ioFailed(String(cString: strerror(err)))
            }
        }
    }

    private static func u16(_ base: UnsafePointer<UInt8>, _ p: Int) -> UInt64 {
        UInt64(base[p]) | UInt64(base[p + 1]) << 8
    }

    private static func u32(_ base: UnsafePointer<UInt8>, _ p: Int) -> UInt64 {
        u16(base, p) | u16(base, p + 2) << 16
    }

    private static func u64(_ base: UnsafePointer<UInt8>, _ p: Int) -> UInt64 {
        u32(base, p) | u32(base, p + 4) << 32
    }

    private static func u16(_ d: Data, _ p: Int) -> UInt64 {
        UInt64(d[d.startIndex + p]) | UInt64(d[d.startIndex + p + 1]) << 8
    }

    private static func u32(_ d: Data, _ p: Int) -> UInt64 {
        u16(d, p) | u16(d, p + 2) << 16
    }

    private static func u64(_ d: Data, _ p: Int) -> UInt64 {
        u32(d, p) | u32(d, p + 4) << 32
    }

    static func entries(in archive: URL) throws -> [ZipEntry] {
        let (fd, length) = try openForReading(archive)
        defer { Darwin.close(fd) }
        return try entries(from: fd, length: length)
    }

    private static func entries(from fd: Int32, length: UInt64) throws -> [ZipEntry] {
        guard length >= 22 else { throw ImportError.notZip }

        // Read ONLY the EOCD tail (<= 65,557 bytes) — never scan a 30 GB archive.
        let tailSize = Int(min(length, 65_557))
        let tail = try preadExactData(fd: fd, at: length - UInt64(tailSize), count: tailSize)
        let exactEocd = stride(from: tailSize - 22, through: 0, by: -1).first { pos in
            u32(tail, pos) == 0x0605_4b50 && pos + 22 + Int(u16(tail, pos + 20)) == tailSize
        }
        guard let eocd = exactEocd ?? stride(from: tailSize - 22, through: 0, by: -1)
            .first(where: { u32(tail, $0) == 0x0605_4b50 }) else {
            throw ImportError.notZip
        }
        let eocdDisk = u16(tail, eocd + 4)
        let eocdCDDisk = u16(tail, eocd + 6)
        guard (eocdDisk == 0 || eocdDisk == 0xffff), (eocdCDDisk == 0 || eocdCDDisk == 0xffff) else {
            throw ImportError.unsupported("split archive")
        }

        let diskCount16 = u16(tail, eocd + 8)
        var count = u16(tail, eocd + 10)
        var dirSize = u32(tail, eocd + 12)
        var dirOffset = u32(tail, eocd + 16)
        let eocdOffset = length - UInt64(tailSize) + UInt64(eocd)
        let needZip64 = eocdDisk == 0xffff || eocdCDDisk == 0xffff ||
            diskCount16 == 0xffff || count == 0xffff ||
            dirSize == 0xffff_ffff || dirOffset == 0xffff_ffff
        if needZip64 {
            guard eocdOffset >= 20 else { throw ImportError.damaged("zip64-locator") }
            let locator = try preadExactData(fd: fd, at: eocdOffset - 20, count: 20)
            guard u32(locator, 0) == 0x0706_4b50 else { throw ImportError.damaged("zip64-locator") }
            guard u32(locator, 4) == 0, u32(locator, 16) <= 1 else {
                throw ImportError.unsupported("split archive")
            }
            let z64Offset = u64(locator, 8)
            guard z64Offset <= length, length - z64Offset >= 56 else {
                throw ImportError.damaged("zip64-end")
            }
            let record = try preadExactData(fd: fd, at: z64Offset, count: 56)
            guard u32(record, 0) == 0x0606_4b50 else { throw ImportError.damaged("zip64-end") }
            guard u32(record, 16) == 0, u32(record, 20) == 0 else {
                throw ImportError.unsupported("split archive")
            }
            count = u64(record, 32)
            dirSize = u64(record, 40)
            dirOffset = u64(record, 48)
        }
        guard count <= 500_000, dirSize <= 256 << 20,
              dirOffset <= length, dirSize <= length - dirOffset else {
            throw ImportError.damaged("directory")
        }

        let directory = try preadExactData(fd: fd, at: dirOffset, count: Int(dirSize))
        var out: [ZipEntry] = []
        out.reserveCapacity(Int(min(count, 65_536)))
        var seenFiles = Set<String>()
        var seenDirs = Set<String>()

        try directory.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                if count > 0 { throw ImportError.damaged("entry") }
                return
            }
            let totalLen = rawBuf.count
            var cursor = 0

            for _ in 0..<count {
                try Task.checkCancellation()
                guard cursor + 46 <= totalLen, u32(basePtr, cursor) == 0x0201_4b50 else {
                    throw ImportError.damaged("entry")
                }
                let madeBy = u16(basePtr, cursor + 4) >> 8
                let flags = u16(basePtr, cursor + 8)
                let method = Int(u16(basePtr, cursor + 10))
                let crc = UInt32(u32(basePtr, cursor + 16))
                var compressed = u32(basePtr, cursor + 20)
                var size = u32(basePtr, cursor + 24)
                let nameLength = Int(u16(basePtr, cursor + 28))
                let extraLength = Int(u16(basePtr, cursor + 30))
                let commentLength = Int(u16(basePtr, cursor + 32))
                var diskStart = u16(basePtr, cursor + 34)
                let external = u32(basePtr, cursor + 38)
                var localOffset = u32(basePtr, cursor + 42)
                let next = cursor + 46 + nameLength + extraLength + commentLength
                guard next <= totalLen else { throw ImportError.damaged("entry") }

                let namePtr = UnsafeBufferPointer(start: basePtr.advanced(by: cursor + 46), count: nameLength)
                let rawName: String
                if let utf8 = String(bytes: namePtr, encoding: .utf8) {
                    rawName = utf8
                } else {
                    rawName = decodeEntryName(Data(namePtr), utf8Flag: (flags & 0x800) != 0)
                }

                // APPNOTE 4.5.3: ZIP64 extra field (0x0001) contains ONLY fields whose
                // 32-bit/16-bit header values are 0xFFFFFFFF / 0xFFFF, in strict order:
                // uncompressed size (8), compressed size (8), local header offset (8), disk start (4).
                let needUncomp64 = (size == 0xffff_ffff)
                let needComp64 = (compressed == 0xffff_ffff)
                let needOffset64 = (localOffset == 0xffff_ffff)
                let needDisk64 = (diskStart == 0xffff)
                var resolvedUncomp = !needUncomp64
                var resolvedComp = !needComp64
                var resolvedOffset = !needOffset64
                var resolvedDisk = !needDisk64

                var extra = cursor + 46 + nameLength
                let extraEnd = extra + extraLength
                while extra + 4 <= extraEnd {
                    let id = u16(basePtr, extra)
                    let len = Int(u16(basePtr, extra + 2))
                    let fieldEnd = extra + 4 + len
                    guard fieldEnd <= extraEnd else { break }
                    if id == 0x0001 {
                        var p = extra + 4
                        if needUncomp64, p + 8 <= fieldEnd { size = u64(basePtr, p); p += 8; resolvedUncomp = true }
                        if needComp64, p + 8 <= fieldEnd { compressed = u64(basePtr, p); p += 8; resolvedComp = true }
                        if needOffset64, p + 8 <= fieldEnd { localOffset = u64(basePtr, p); p += 8; resolvedOffset = true }
                        if needDisk64, p + 4 <= fieldEnd { diskStart = u32(basePtr, p); p += 4; resolvedDisk = true }
                    }
                    extra = fieldEnd
                }
                guard resolvedUncomp && resolvedComp && resolvedOffset && resolvedDisk else {
                    throw ImportError.damaged("zip64-extra")
                }
                guard diskStart == 0 else {
                    throw ImportError.unsupported("split archive")
                }
                cursor = next

                let isDirectory = rawName.hasSuffix("/") || rawName.hasSuffix("\\")
                guard let safeName = safeRelativeName(rawName) else {
                    // Ignore bare "/" root directory markers
                    if isDirectory && rawName.trimmingCharacters(in: CharacterSet(charactersIn: "/\\")).isEmpty { continue }
                    throw ImportError.unsafeName(rawName)
                }
                if isMetadataJunk(safeName) { continue }
                guard (flags & 1) == 0 else { throw ImportError.unsupported("encrypted files") }
                if madeBy == 3 && ((external >> 16) & 0xf000) == 0xa000 {
                    throw ImportError.unsafeName(safeName)
                }

                let lowered = safeName.lowercased()
                if isDirectory {
                    if !seenDirs.insert(lowered).inserted { continue }
                } else {
                    guard seenFiles.insert(lowered).inserted else {
                        throw ImportError.unsafeName(safeName)
                    }
                    guard method == 0 || method == 8 else {
                        throw ImportError.unsupported("compression method \(method)")
                    }
                }
                out.append(ZipEntry(
                    name: safeName,
                    directory: isDirectory,
                    method: method,
                    crc: crc,
                    compressed: compressed,
                    size: size,
                    localOffset: localOffset
                ))
            }
        }
        return out
    }

    /// Coordinates reading `archive` in-place (`.withoutChanges`, no 30 GB copy)
    /// and streams it into `drive/Imported/<folder>`.
    static func coordinatedUnpack(
        _ archive: URL,
        into drive: URL,
        preferredFolderName: String? = nil,
        minProgressInterval: TimeInterval = defaultProgressInterval,
        availableSpaceOverride: UInt64? = nil,
        progress: (UInt64, UInt64) -> Void = { _, _ in }
    ) throws -> UnpackResult {
        var coordError: NSError?
        var result: Result<UnpackResult, Error>?
        let coordinator = NSFileCoordinator()
        let fallbackName = preferredFolderName ?? archive.deletingPathExtension().lastPathComponent
        coordinator.coordinate(readingItemAt: archive, options: .withoutChanges, error: &coordError) { coordinatedURL in
            result = Result {
                try unpack(
                    coordinatedURL,
                    into: drive,
                    preferredFolderName: fallbackName,
                    minProgressInterval: minProgressInterval,
                    availableSpaceOverride: availableSpaceOverride,
                    progress: progress
                )
            }
        }
        if let coordError { throw coordError }
        guard let result else { throw ImportError.ioFailed("file coordination") }
        return try result.get()
    }

    /// Streams `archive` into `drive/Imported/<folder>` with POSIX fixed-buffer I/O,
    /// disk-space preflight, wall-clock throttled progress, atomic staging, and single-root unwrap.
    static func unpack(
        _ archive: URL,
        into drive: URL,
        preferredFolderName: String? = nil,
        minProgressInterval: TimeInterval = defaultProgressInterval,
        availableSpaceOverride: UInt64? = nil,
        progress: (UInt64, UInt64) -> Void = { _, _ in }
    ) throws -> UnpackResult {
        let (inFd, archiveLength) = try openForReading(archive)
        defer { Darwin.close(inFd) }

        let list = try entries(from: inFd, length: archiveLength)
        guard !list.isEmpty else { throw ImportError.emptyArchive }

        var totalBytes: UInt64 = 0
        for entry in list where !entry.directory {
            let (nextTotal, overflow) = totalBytes.addingReportingOverflow(entry.size)
            guard !overflow else { throw ImportError.damaged("size-overflow") }
            totalBytes = nextTotal
        }

        let fm = FileManager.default
        let importRoot = drive.appendingPathComponent(importFolderName, isDirectory: true)
        try fm.createDirectory(at: importRoot, withIntermediateDirectories: true)

        // Reclaim any orphaned hidden staging folders before checking free space so
        // retrying after a previous crash/kill recovers wasted gigabytes first.
        _ = cleanupOrphanedArtifacts(in: drive)

        let (requiredBytes, reqOverflow) = totalBytes.addingReportingOverflow(diskSpaceSafetyMargin)
        let neededBytes = reqOverflow ? UInt64.max : requiredBytes
        if let avail = availableSpaceOverride ?? availableDiskSpace(at: importRoot),
           avail < neededBytes {
            throw ImportError.insufficientSpace(needed: neededBytes, available: avail)
        }

        let rawStem = preferredFolderName ?? archive.deletingPathExtension().lastPathComponent
        let cleanStem = sanitizeName(rawStem, fallback: "Imported")
        let staging = importRoot.appendingPathComponent(".\(cleanStem).unpacking-\(UUID().uuidString)", isDirectory: true)
        let stagingCanonical = staging.resolvingSymlinksInPath().standardizedFileURL.path
        activeStaging.insert(stagingCanonical)
        defer { activeStaging.remove(stagingCanonical) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        // Allocate reusable 2 MB input/output buffers once — flat ~4 MB RAM across 30 GB / 50k+ files.
        let bufSize = streamBufferSize
        let inBuf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        let outBuf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        let localHdrBuf = UnsafeMutableRawPointer.allocate(byteCount: 30, alignment: 8)
        defer {
            inBuf.deallocate()
            outBuf.deallocate()
            localHdrBuf.deallocate()
        }

        var zstream = z_stream()
        var zstreamInitialized = false
        defer {
            if zstreamInitialized { inflateEnd(&zstream) }
        }

        let intervalNs: UInt64 = minProgressInterval > 0 ? UInt64(minProgressInterval * 1_000_000_000.0) : 0
        var lastProgressNs: UInt64 = 0
        func emitProgress(_ done: UInt64, force: Bool = false) {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if force || lastProgressNs == 0 || (nowNs &- lastProgressNs) >= intervalNs {
                lastProgressNs = nowNs
                progress(done, totalBytes)
            }
        }
        if totalBytes > 0 {
            emitProgress(0)
        }

        var writtenTotal: UInt64 = 0
        var fileCount = 0
        var folderSet = Set<String>()
        var createdDirs = Set<String>([staging.path])

        do {
            for entry in list {
                try Task.checkCancellation()
                try autoreleasepool {
                    let target = staging.appendingPathComponent(entry.name, isDirectory: entry.directory)
                    if entry.directory {
                        if createdDirs.insert(target.path).inserted {
                            try fm.createDirectory(at: target, withIntermediateDirectories: true)
                        }
                        folderSet.insert(entry.name.lowercased())
                        return
                    }
                    let parent = target.deletingLastPathComponent()
                    if createdDirs.insert(parent.path).inserted {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    if parent.path != staging.path {
                        folderSet.insert(parent.path.lowercased())
                    }

                    guard entry.localOffset <= archiveLength, archiveLength - entry.localOffset >= 30 else {
                        throw ImportError.damaged("local-header")
                    }
                    try preadExact(fd: inFd, at: entry.localOffset, into: localHdrBuf, count: 30)
                    let hdrBytes = localHdrBuf.assumingMemoryBound(to: UInt8.self)
                    guard u32(hdrBytes, 0) == 0x0403_4b50 else {
                        throw ImportError.damaged("local-header")
                    }
                    let hdrLen = 30 + u16(hdrBytes, 26) + u16(hdrBytes, 28)
                    let (dataStart, ovStart) = entry.localOffset.addingReportingOverflow(hdrLen)
                    guard !ovStart, dataStart <= archiveLength, entry.compressed <= archiveLength - dataStart else {
                        throw ImportError.damaged("local-header")
                    }

                    let outFd = try openForWriting(target, expectedSize: entry.size)
                    defer { Darwin.close(outFd) }

                    let crc = try copyEntry(
                        entry,
                        inFd: inFd,
                        dataStart: dataStart,
                        outFd: outFd,
                        inBuf: inBuf,
                        outBuf: outBuf,
                        bufferSize: bufSize,
                        zstream: &zstream,
                        zstreamInitialized: &zstreamInitialized
                    ) { entryDone in
                        emitProgress(writtenTotal + entryDone)
                    }
                    guard crc == entry.crc else { throw ImportError.damaged("crc") }
                    writtenTotal += entry.size
                    fileCount += 1
                    emitProgress(writtenTotal)
                }
            }
            emitProgress(writtenTotal, force: true)

            // If archive wrapped everything inside a single top-level directory, unwrap it
            // cleanly so `MyGame.zip -> MyGame/Game.exe` lands at `C:\Imported\MyGame\Game.exe`.
            let topItems = try fm.contentsOfDirectory(
                at: staging,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            let finalURL: URL
            if topItems.count == 1,
               (try? topItems[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let singleDir = topItems[0]
                finalURL = uniqueChildURL(in: importRoot, preferredName: singleDir.lastPathComponent, isDirectory: true)
                try fm.moveItem(at: singleDir, to: finalURL)
                try? fm.removeItem(at: staging)
            } else {
                finalURL = uniqueChildURL(in: importRoot, preferredName: cleanStem, isDirectory: true)
                try fm.moveItem(at: staging, to: finalURL)
            }

            let suggested = findSuggestedExecutables(in: finalURL)
            return UnpackResult(
                rootFolder: finalURL,
                fileCount: fileCount,
                folderCount: folderSet.count,
                totalBytes: totalBytes,
                suggestedExecutables: suggested
            )
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    private static func copyEntry(
        _ entry: ZipEntry,
        inFd: Int32,
        dataStart: UInt64,
        outFd: Int32,
        inBuf: UnsafeMutableRawPointer,
        outBuf: UnsafeMutableRawPointer,
        bufferSize: Int,
        zstream: UnsafeMutablePointer<z_stream>,
        zstreamInitialized: inout Bool,
        progress: (UInt64) -> Void
    ) throws -> UInt32 {
        var crc = crc32(0, nil, 0)
        var left = entry.compressed
        var readOffset = dataStart
        var written: UInt64 = 0
        let inBytes = inBuf.assumingMemoryBound(to: Bytef.self)
        let outBytes = outBuf.assumingMemoryBound(to: Bytef.self)

        if entry.method == 0 {
            guard entry.compressed == entry.size else { throw ImportError.damaged("stored-size") }
            while left > 0 {
                try Task.checkCancellation()
                let n = Int(min(UInt64(bufferSize), left))
                try preadExact(fd: inFd, at: readOffset, into: inBuf, count: n)
                crc = crc32(crc, inBytes, uInt(n))
                try writeAll(fd: outFd, from: inBuf, count: n, neededHint: entry.size - written)
                readOffset += UInt64(n)
                left -= UInt64(n)
                written += UInt64(n)
                progress(written)
            }
            return UInt32(crc)
        }

        if !zstreamInitialized {
            zstream.pointee = z_stream()
            guard inflateInit2_(zstream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw ImportError.damaged("inflate-init")
            }
            zstreamInitialized = true
        } else {
            guard inflateReset(zstream) == Z_OK else {
                inflateEnd(zstream)
                zstreamInitialized = false
                throw ImportError.damaged("inflate-reset")
            }
        }

        var finished = false
        while !finished {
            try Task.checkCancellation()
            let inCount = left > 0 ? Int(min(UInt64(bufferSize), left)) : 0
            if inCount > 0 {
                try preadExact(fd: inFd, at: readOffset, into: inBuf, count: inCount)
                readOffset += UInt64(inCount)
                left -= UInt64(inCount)
            }
            let before = written
            zstream.pointee.next_in = inCount > 0 ? inBytes : nil
            zstream.pointee.avail_in = uInt(inCount)
            repeat {
                try Task.checkCancellation()
                zstream.pointee.next_out = outBytes
                zstream.pointee.avail_out = uInt(bufferSize)
                let status = inflate(zstream, Z_NO_FLUSH)
                guard status == Z_OK || status == Z_STREAM_END || (status == Z_BUF_ERROR && zstream.pointee.avail_in == 0) else {
                    throw ImportError.damaged("inflate")
                }
                let produced = bufferSize - Int(zstream.pointee.avail_out)
                if produced > 0 {
                    crc = crc32(crc, outBytes, uInt(produced))
                    try writeAll(fd: outFd, from: outBuf, count: produced, neededHint: entry.size - written)
                    let (nextWritten, ov) = written.addingReportingOverflow(UInt64(produced))
                    guard !ov, nextWritten <= entry.size else { throw ImportError.damaged("size") }
                    written = nextWritten
                    progress(written)
                }
                if status == Z_STREAM_END { finished = true; break }
                if status == Z_BUF_ERROR { break }
            } while zstream.pointee.avail_out == 0 || zstream.pointee.avail_in > 0

            if !finished && inCount == 0 && written == before {
                throw ImportError.damaged("truncated")
            }
        }
        guard written == entry.size else { throw ImportError.damaged("size") }
        return UInt32(crc)
    }

    // MARK: - Browsing & Executable Discovery

    static func listDirectory(_ folder: URL) -> [BrowseItem] {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.map { url in
            let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = rv?.isDirectory == true
            let ext = url.pathExtension.lowercased()
            let size = isDir ? 0 : UInt64(max(0, rv?.fileSize ?? 0))
            return BrowseItem(
                url: url,
                name: url.lastPathComponent,
                isDirectory: isDir,
                isExecutable: !isDir && executableExtensions.contains(ext),
                sizeBytes: size
            )
        }.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            if a.isExecutable != b.isExecutable { return a.isExecutable }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func importedFolders(in drive: URL) -> [URL] {
        let fm = FileManager.default
        let importRoot = drive.appendingPathComponent(importFolderName, isDirectory: true)
        guard fm.fileExists(atPath: importRoot.path) else { return [] }
        let items = (try? fm.contentsOfDirectory(
            at: importRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return items.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    static func findSuggestedExecutables(in rootFolder: URL, limit: Int = 8) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootFolder,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let rootLower = rootFolder.lastPathComponent.lowercased()
        var candidates: [(url: URL, depth: Int, matchesRoot: Bool, size: Int)] = []
        var scanned = 0
        for case let url as URL in enumerator {
            if enumerator.level > 6 { enumerator.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                enumerator.skipDescendants()
                continue
            }
            scanned += 1
            if scanned > 4096 { break }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let ext = url.pathExtension.lowercased()
            guard executableExtensions.contains(ext) else { continue }
            let lowerName = url.lastPathComponent.lowercased()
            if ignoredExecutables.contains(where: { lowerName.contains($0) }) { continue }
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            candidates.append((url, enumerator.level, stem == rootLower || rootLower.contains(stem), size))
        }
        return candidates.sorted { a, b in
            if a.depth != b.depth { return a.depth < b.depth }
            if a.matchesRoot != b.matchesRoot { return a.matchesRoot }
            if a.size != b.size { return a.size > b.size }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }.prefix(limit).map(\.url)
    }

    // MARK: - Windows Desktop Shortcut Creation

    /// Creates a real Windows `.lnk` file on `drive_c/users/Public/Desktop/`.
    ///
    /// - Folders target `C:\windows\explorer.exe` with `/e,"C:\..."` so double-clicking
    ///   opens Wine File Explorer directly inside that folder with the Explorer icon.
    /// - Files (`.exe`, `.bat`, `.cmd`, documents, etc.) target the file's Windows path
    ///   directly with its parent folder as the working directory.
    /// - Because the `.lnk` is not recorded in `DesktopApplications`'s receipt file,
    ///   automatic desktop shortcut refreshes treat it as user-owned and preserve it.
    static func createDesktopShortcut(
        for targetURL: URL,
        shortcutName: String,
        prefix: URL
    ) throws -> ShortcutResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else { throw ImportError.targetMissing }
        let drive = prefix.appendingPathComponent("drive_c", isDirectory: true)
        guard let winPath = windowsPath(for: targetURL, in: drive) else {
            throw ImportError.outsideDrive
        }

        let isDir = (try? targetURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let defaultName = isDir
            ? targetURL.lastPathComponent
            : targetURL.deletingPathExtension().lastPathComponent
        let cleanName = sanitizeName(shortcutName.isEmpty ? defaultName : shortcutName, fallback: "Shortcut")

        let app: DesktopApplications.App
        if isDir {
            app = DesktopApplications.App(
                name: cleanName,
                target: "C:\\windows\\explorer.exe",
                arguments: "/e,\"\(winPath)\"",
                workingDirectory: winPath
            )
        } else {
            let parentWin = (winPath.replacingOccurrences(of: "\\", with: "/") as NSString)
                .deletingLastPathComponent
                .replacingOccurrences(of: "/", with: "\\")
            app = DesktopApplications.App(
                name: cleanName,
                target: winPath,
                arguments: "",
                workingDirectory: parentWin.isEmpty ? "C:\\" : parentWin
            )
        }

        let payload = DesktopApplications.shellLink(app)
        let desktop = drive.appendingPathComponent("users/Public/Desktop", isDirectory: true)
        try fm.createDirectory(at: desktop, withIntermediateDirectories: true)

        var fileName = cleanName + ".lnk"
        var linkURL = desktop.appendingPathComponent(fileName)
        var suffix = 2
        while fm.fileExists(atPath: linkURL.path) {
            if (try? Data(contentsOf: linkURL)) == payload {
                break
            }
            fileName = "\(cleanName) (\(suffix)).lnk"
            linkURL = desktop.appendingPathComponent(fileName)
            suffix += 1
        }
        try payload.write(to: linkURL, options: .atomic)
        return ShortcutResult(
            shortcutURL: linkURL,
            fileName: fileName,
            displayName: cleanName,
            windowsTarget: winPath,
            isDirectory: isDir
        )
    }

    static func defaultShortcutName(for url: URL, isDirectory: Bool) -> String {
        let base = isDirectory ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        return sanitizeName(base, fallback: "Shortcut")
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 { return String(format: "%.2f GB", Double(bytes) / 1_073_741_824.0) }
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576.0) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024.0) }
        return "\(bytes) B"
    }
}

#if canImport(UIKit)

// MARK: - SwiftUI Desktop ZIP Importer Sheet

private struct PendingShortcutSelection: Identifiable {
    let id = UUID()
    let url: URL
    let isDirectory: Bool
    let isExecutable: Bool
}

private enum DesktopZipModal: Identifiable {
    case filePicker
    case folderPicker
    case shortcut(PendingShortcutSelection)

    var id: String {
        switch self {
        case .filePicker: return "filePicker"
        case .folderPicker: return "folderPicker"
        case .shortcut(let selection): return "shortcut-\(selection.id.uuidString)"
        }
    }
}

/// Native `UIDocumentPickerViewController` wrapper for picking a single `.zip` archive.
///
/// Uses `asCopy: true` so `.zip` files remain tappable across every iPadOS File Provider
/// (where `asCopy: false` grays out archives in Downloads / third-party providers).
/// The temporary copy in `tmp/` is deleted automatically after extraction or cancellation.
/// For large multi-GB archives (e.g. 30 GB), use `DesktopZipFolderPicker` or place the
/// archive in the `mdeck` Documents folder for zero-copy streaming.
private struct DesktopZipDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: DesktopZipImport.allowedPickerContentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (URL) -> Void
        var onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// Native folder picker (`[.folder]`) for zero-copy streaming of large (e.g. 30 GB) `.zip`
/// archives. Folders always grant in-place security-scoped access on iOS without copying
/// files into `tmp/`.
private struct DesktopZipFolderPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (URL) -> Void
        var onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

private final class DesktopZipProgressCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var latestDone: UInt64 = 0
    private var latestTotal: UInt64 = 0
    private var scheduled = false
    private let deliver: @MainActor (UInt64, UInt64) -> Void

    init(deliver: @escaping @MainActor (UInt64, UInt64) -> Void) {
        self.deliver = deliver
    }

    func push(done: UInt64, total: UInt64) {
        lock.lock()
        latestDone = done
        latestTotal = total
        if scheduled {
            lock.unlock()
            return
        }
        scheduled = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let d = self.latestDone
            let t = self.latestTotal
            self.scheduled = false
            self.lock.unlock()
            MainActor.assumeIsolated {
                self.deliver(d, t)
            }
        }
    }
}

struct DesktopZipImporterSheet: View {
    var onAddToLibrary: ((URL) -> Void)?
    var onOpenDesktop: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var activeModal: DesktopZipModal?
    @State private var unpackTask: Task<Void, Never>?
    @State private var browseTask: Task<Void, Never>?
    @State private var unpackGeneration = 0
    @State private var savedIdleTimerDisabled: Bool?
    @State private var unpacking = false
    @State private var loadingFolder = false
    @State private var unpackArchiveName = ""
    @State private var unpackDoneBytes: UInt64 = 0
    @State private var unpackTotalBytes: UInt64 = 0
    @State private var errorMessage: String?

    @State private var unpackResult: DesktopZipImport.UnpackResult?
    @State private var rootFolder: URL?
    @State private var currentFolder: URL?
    @State private var currentItems: [DesktopZipImport.BrowseItem] = []
    @State private var suggestedExecutables: [URL] = []
    @State private var existingImports: [URL] = []
    @State private var mdeckFolderZips: [DesktopZipImport.ZipArchiveItem] = []

    @State private var pickedFolderRoot: URL?
    @State private var pickedFolderAccessed = false
    @State private var pickedFolderCurrent: URL?
    @State private var pickedFolderZips: [DesktopZipImport.ZipArchiveItem] = []
    @State private var pickedFolderSubdirs: [URL] = []
    @State private var loadingPickedFolder = false
    @State private var pickedFolderScanTask: Task<Void, Never>?

    @State private var shortcutNameInput = ""
    @State private var alsoAddToLibrary = false
    @State private var createdShortcuts: [DesktopZipImport.ShortcutResult] = []

    private var driveURL: URL { MadeiraDock.drive }
    private var prefixURL: URL { MadeiraDock.prefix }

    var body: some View {
        NavigationStack {
            Form {
                if unpacking {
                    unpackingSection
                } else if let root = rootFolder, let current = currentFolder {
                    browsingHeaderSection(root: root, current: current)
                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                        }
                    }
                    if !createdShortcuts.isEmpty {
                        createdShortcutsSection
                    }
                    if current.standardizedFileURL == root.standardizedFileURL && !suggestedExecutables.isEmpty {
                        suggestedExecutablesSection(root: root)
                    }
                    directoryItemsSection(root: root, current: current)
                } else {
                    importEntrySection
                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                        }
                    }
                    if let folderRoot = pickedFolderRoot, let folderCur = pickedFolderCurrent {
                        pickedFolderSection(root: folderRoot, current: folderCur)
                    }
                    if !mdeckFolderZips.isEmpty {
                        mdeckFolderZipsSection
                    }
                    if !createdShortcuts.isEmpty {
                        createdShortcutsSection
                    }
                    if !existingImports.isEmpty {
                        existingImportsSection
                    }
                }
            }
            .navigationTitle("Import ZIP to Desktop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if rootFolder != nil && !unpacking {
                        Button("Back") {
                            if let current = currentFolder, let root = rootFolder,
                               current.standardizedFileURL != root.standardizedFileURL {
                                openFolder(current.deletingLastPathComponent())
                            } else {
                                rootFolder = nil
                                currentFolder = nil
                                unpackResult = nil
                                refreshExistingImports()
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        unpackTask?.cancel()
                        browseTask?.cancel()
                        pickedFolderScanTask?.cancel()
                        releasePickedFolderAccess()
                        restoreIdleTimer()
                        dismiss()
                    }
                }
            }
        }
        .sheet(item: $activeModal) { modal in
            switch modal {
            case .filePicker:
                DesktopZipDocumentPicker(
                    onPick: { url in
                        activeModal = nil
                        startUnpack(url, removeTempCopy: true, scopeFolder: nil)
                    },
                    onCancel: {
                        activeModal = nil
                    }
                )
                .ignoresSafeArea()
            case .folderPicker:
                DesktopZipFolderPicker(
                    onPick: { folderURL in
                        activeModal = nil
                        selectSourceFolder(folderURL)
                    },
                    onCancel: {
                        activeModal = nil
                    }
                )
                .ignoresSafeArea()
            case .shortcut(let selection):
                shortcutConfirmSheet(selection)
            }
        }
        .onAppear {
            if !unpacking {
                runOrphanCleanupInBackground()
            }
            refreshExistingImports()
            refreshMdeckFolderZips()
        }
        .onDisappear {
            unpackTask?.cancel()
            browseTask?.cancel()
            pickedFolderScanTask?.cancel()
            releasePickedFolderAccess()
            restoreIdleTimer()
        }
    }

    // MARK: - Sections

    private var importEntrySection: some View {
        Section {
            Button {
                errorMessage = nil
                activeModal = .folderPicker
            } label: {
                Label("Choose folder with ZIP (zero-copy)", systemImage: "folder.badge.plus")
                    .font(.headline)
            }

            Button {
                errorMessage = nil
                activeModal = .filePicker
            } label: {
                Label("Choose ZIP file", systemImage: "doc.zipper")
            }
        } footer: {
            Text("For large ZIP archives (e.g. 10–30 GB), choose the folder containing the ZIP or move the .zip into On My iPad → mdeck for zero-copy extraction. Single-file selection creates a temporary copy and works best for smaller archives.")
        }
    }

    private func pickedFolderSection(root: URL, current: URL) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.blue)
                Text(current.lastPathComponent)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if current.standardizedFileURL != root.standardizedFileURL {
                    Button("Parent folder") {
                        scanPickedFolder(current.deletingLastPathComponent())
                    }
                    .font(.caption)
                }
                Button("Close") {
                    releasePickedFolderAccess()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if loadingPickedFolder {
                ProgressView()
            } else if pickedFolderZips.isEmpty && pickedFolderSubdirs.isEmpty {
                Text("No .zip files found in this folder.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(pickedFolderZips) { item in
                    Button {
                        startUnpack(item.url, removeTempCopy: false, scopeFolder: root)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.zipper")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(DesktopZipImport.formatBytes(item.sizeBytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("Unpack")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                        }
                    }
                }
                ForEach(pickedFolderSubdirs, id: \.path) { subdir in
                    Button {
                        scanPickedFolder(subdir)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                            Text(subdir.lastPathComponent)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        } header: {
            Text("ZIP files in selected folder (zero-copy)")
        }
    }

    private var mdeckFolderZipsSection: some View {
        Section("ZIP files in mdeck folder (zero-copy)") {
            ForEach(mdeckFolderZips) { item in
                Button {
                    startUnpack(item.url, removeTempCopy: false, scopeFolder: nil)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.zipper")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(DesktopZipImport.formatBytes(item.sizeBytes))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("Unpack")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                }
            }
        }
    }

    private var unpackingSection: some View {
        Section("Extracting ZIP") {
            VStack(alignment: .leading, spacing: 10) {
                Text(unpackArchiveName)
                    .font(.subheadline.weight(.semibold))
                if unpackTotalBytes > 0 {
                    ProgressView(value: Double(min(unpackDoneBytes, unpackTotalBytes)), total: Double(unpackTotalBytes))
                    Text("\(DesktopZipImport.formatBytes(unpackDoneBytes)) / \(DesktopZipImport.formatBytes(unpackTotalBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Preparing extraction…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)

            Button(role: .destructive) {
                unpackTask?.cancel()
                unpacking = false
                restoreIdleTimer()
            } label: {
                Text("Cancel")
            }
        }
    }

    private func browsingHeaderSection(root: URL, current: URL) -> some View {
        Section("Extracted content") {
            VStack(alignment: .leading, spacing: 4) {
                Text(current.lastPathComponent)
                    .font(.headline)
                if let win = DesktopZipImport.windowsPath(for: current, in: driveURL) {
                    Text(win)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                if let res = unpackResult, current.standardizedFileURL == root.standardizedFileURL {
                    Text(LF("%@ files · %@ folders · %@",
                            "\(res.fileCount)", "\(res.folderCount)", DesktopZipImport.formatBytes(res.totalBytes)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            Button {
                selectForShortcut(url: current, isDirectory: true, isExecutable: false)
            } label: {
                Label("Create shortcut for this folder", systemImage: "folder.badge.plus")
            }

            if current.standardizedFileURL != root.standardizedFileURL {
                Button {
                    openFolder(current.deletingLastPathComponent())
                } label: {
                    Label("Parent folder", systemImage: "arrow.up.left")
                }
            }

            Button {
                errorMessage = nil
                rootFolder = nil
                currentFolder = nil
                unpackResult = nil
                refreshExistingImports()
                refreshMdeckFolderZips()
            } label: {
                Label("Import another ZIP", systemImage: "doc.zipper")
            }
        }
    }

    private func suggestedExecutablesSection(root: URL) -> some View {
        Section("Suggested executables") {
            ForEach(suggestedExecutables, id: \.path) { url in
                Button {
                    selectForShortcut(url: url, isDirectory: false, isExecutable: true)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: url.pathExtension.lowercased() == "exe" ? "app.dashed" : "terminal")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent)
                                .foregroundStyle(.primary)
                            Text(relativeSubpath(of: url, under: root))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("Pin")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                }
            }
        }
    }

    private func directoryItemsSection(root: URL, current: URL) -> some View {
        Section("Folders & files") {
            if loadingFolder {
                ProgressView()
            } else if currentItems.isEmpty {
                Text("This folder is empty.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(currentItems) { item in
                    if item.isDirectory {
                        HStack(spacing: 10) {
                            Button {
                                openFolder(item.url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(.blue)
                                    Text(item.name)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                selectForShortcut(url: item.url, isDirectory: true, isExecutable: false)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(LF("Create shortcut for %@", item.name))
                        }
                    } else {
                        Button {
                            selectForShortcut(url: item.url, isDirectory: false, isExecutable: item.isExecutable)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: fileSymbol(for: item))
                                    .foregroundStyle(item.isExecutable ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(DesktopZipImport.formatBytes(item.sizeBytes))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
        }
    }

    private var existingImportsSection: some View {
        Section("Previously unpacked folders") {
            ForEach(existingImports, id: \.path) { folder in
                HStack(spacing: 10) {
                    Button {
                        browseExisting(folder)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.lastPathComponent)
                                    .foregroundStyle(.primary)
                                if let win = DesktopZipImport.windowsPath(for: folder, in: driveURL) {
                                    Text(win)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        selectForShortcut(url: folder, isDirectory: true, isExecutable: false)
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private var createdShortcutsSection: some View {
        Section("Created desktop shortcuts") {
            ForEach(createdShortcuts) { item in
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                        Text(item.windowsTarget)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            if let onOpenDesktop {
                Button {
                    dismiss()
                    onOpenDesktop()
                } label: {
                    Label("Open desktop", systemImage: "play.fill")
                }
            }
        }
    }

    private func shortcutConfirmSheet(_ selection: PendingShortcutSelection) -> some View {
        NavigationStack {
            Form {
                Section("Selected target") {
                    LabeledContent("Type", value: selection.isDirectory ? L("Folder") : (selection.isExecutable ? L("Executable") : L("File")))
                    if let win = DesktopZipImport.windowsPath(for: selection.url, in: driveURL) {
                        LabeledContent("Path") {
                            Text(win)
                                .font(.caption.monospaced())
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
                Section {
                    TextField("Shortcut name", text: $shortcutNameInput)
                        .autocorrectionDisabled()
                    if selection.isExecutable && onAddToLibrary != nil {
                        Toggle("Also add to Library", isOn: $alsoAddToLibrary)
                    }
                } header: {
                    Text("Desktop shortcut")
                } footer: {
                    Text("Places a Windows .lnk shortcut on C:\\users\\Public\\Desktop so it appears directly on the Windows desktop.")
                }
                Section {
                    Button {
                        confirmShortcut(selection)
                    } label: {
                        HStack {
                            Spacer()
                            Label("Create desktop shortcut", systemImage: "plus.app.fill")
                                .font(.headline)
                            Spacer()
                        }
                    }
                }
            }
            .navigationTitle("New desktop shortcut")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { activeModal = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Actions

    private func acquireIdleTimer() {
        if savedIdleTimerDisabled == nil {
            savedIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func restoreIdleTimer() {
        if let saved = savedIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = saved
            savedIdleTimerDisabled = nil
        }
    }

    private func runOrphanCleanupInBackground() {
        let drive = driveURL
        Task.detached(priority: .utility) {
            let report = DesktopZipImport.cleanupOrphanedArtifacts(in: drive)
            if report.removedItems > 0 || report.reclaimedBytes > 0 {
                LogStore.shared.log(
                    "[zip-import] reclaimed \(DesktopZipImport.formatBytes(report.reclaimedBytes)) of orphaned staging/temp files (\(report.removedItems) items)"
                )
            }
        }
    }

    private func refreshMdeckFolderZips() {
        Task {
            let zips = await Task.detached(priority: .userInitiated) {
                DesktopZipImport.listMdeckDocumentsZips()
            }.value
            mdeckFolderZips = zips
        }
    }

    private func selectSourceFolder(_ folderURL: URL) {
        releasePickedFolderAccess()
        errorMessage = nil
        pickedFolderAccessed = folderURL.startAccessingSecurityScopedResource()
        pickedFolderRoot = folderURL
        scanPickedFolder(folderURL)
    }

    private func scanPickedFolder(_ folderURL: URL) {
        pickedFolderScanTask?.cancel()
        pickedFolderCurrent = folderURL
        pickedFolderZips = []
        pickedFolderSubdirs = []
        loadingPickedFolder = true
        let rootForScope = pickedFolderRoot
        pickedFolderScanTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                let accessed = rootForScope?.startAccessingSecurityScopedResource() ?? false
                defer { if accessed { rootForScope?.stopAccessingSecurityScopedResource() } }
                let zips = DesktopZipImport.listZipArchives(in: folderURL)
                let dirs = DesktopZipImport.listSubdirectories(in: folderURL)
                return (zips, dirs)
            }
            let (zips, dirs) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, pickedFolderCurrent == folderURL else { return }
            pickedFolderZips = zips
            pickedFolderSubdirs = dirs
            loadingPickedFolder = false
        }
    }

    private func releasePickedFolderAccess() {
        pickedFolderScanTask?.cancel()
        if pickedFolderAccessed, let root = pickedFolderRoot {
            root.stopAccessingSecurityScopedResource()
        }
        pickedFolderAccessed = false
        pickedFolderRoot = nil
        pickedFolderCurrent = nil
        pickedFolderZips = []
        pickedFolderSubdirs = []
        loadingPickedFolder = false
    }

    private func refreshExistingImports() {
        let drive = driveURL
        Task {
            let folders = await Task.detached(priority: .userInitiated) {
                DesktopZipImport.importedFolders(in: drive)
            }.value
            existingImports = folders
        }
    }

    private func browseExisting(_ folder: URL) {
        browseTask?.cancel()
        errorMessage = nil
        unpackResult = nil
        rootFolder = folder
        currentFolder = folder
        currentItems = []
        suggestedExecutables = []
        loadingFolder = true
        browseTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                let items = DesktopZipImport.listDirectory(folder)
                let exes = DesktopZipImport.findSuggestedExecutables(in: folder)
                return (items, exes)
            }
            let (items, exes) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, currentFolder == folder else { return }
            currentItems = items
            suggestedExecutables = exes
            loadingFolder = false
        }
    }

    private func openFolder(_ folder: URL) {
        browseTask?.cancel()
        currentFolder = folder
        currentItems = []
        loadingFolder = true
        browseTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                DesktopZipImport.listDirectory(folder)
            }
            let items = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, currentFolder == folder else { return }
            currentItems = items
            loadingFolder = false
        }
    }

    private func selectForShortcut(url: URL, isDirectory: Bool, isExecutable: Bool) {
        shortcutNameInput = DesktopZipImport.defaultShortcutName(for: url, isDirectory: isDirectory)
        alsoAddToLibrary = false
        activeModal = .shortcut(PendingShortcutSelection(url: url, isDirectory: isDirectory, isExecutable: isExecutable))
    }

    private func confirmShortcut(_ selection: PendingShortcutSelection) {
        do {
            let result = try DesktopZipImport.createDesktopShortcut(
                for: selection.url,
                shortcutName: shortcutNameInput,
                prefix: prefixURL
            )
            createdShortcuts.insert(result, at: 0)
            LogStore.shared.log("[zip-import] created desktop shortcut \(result.fileName) -> \(result.windowsTarget)")
            if alsoAddToLibrary && selection.isExecutable {
                onAddToLibrary?(selection.url)
            }
            activeModal = nil
            errorMessage = nil
        } catch {
            activeModal = nil
            errorMessage = error.localizedDescription
        }
    }

    private func startUnpack(_ sourceURL: URL, removeTempCopy: Bool, scopeFolder: URL?) {
        unpackTask?.cancel()
        unpackGeneration += 1
        let myGen = unpackGeneration
        errorMessage = nil
        unpacking = true
        unpackArchiveName = sourceURL.lastPathComponent
        unpackDoneBytes = 0
        unpackTotalBytes = 0
        acquireIdleTimer()

        let drive = driveURL
        let coalescer = DesktopZipProgressCoalescer { done, total in
            guard unpackGeneration == myGen, unpacking else { return }
            unpackDoneBytes = done
            unpackTotalBytes = total
        }
        unpackTask = Task {
            defer {
                if unpackGeneration == myGen {
                    restoreIdleTimer()
                }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) { () throws -> DesktopZipImport.UnpackResult in
                    let folderAccessed = scopeFolder?.startAccessingSecurityScopedResource() ?? false
                    let fileAccessed = sourceURL.startAccessingSecurityScopedResource()
                    defer {
                        if fileAccessed { sourceURL.stopAccessingSecurityScopedResource() }
                        if folderAccessed { scopeFolder?.stopAccessingSecurityScopedResource() }
                        if removeTempCopy {
                            DesktopZipImport.removeTemporaryPickedFileIfNeeded(sourceURL)
                        }
                    }
                    return try DesktopZipImport.coordinatedUnpack(sourceURL, into: drive) { done, total in
                        coalescer.push(done: done, total: total)
                    }
                }
                let unpacked = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard unpackGeneration == myGen else { return }
                unpacking = false
                unpackResult = unpacked
                rootFolder = unpacked.rootFolder
                suggestedExecutables = unpacked.suggestedExecutables
                openFolder(unpacked.rootFolder)
                refreshExistingImports()
                refreshMdeckFolderZips()
                LogStore.shared.log("[zip-import] unpacked \(sourceURL.lastPathComponent) -> \(unpacked.rootFolder.lastPathComponent) (\(unpacked.fileCount) files, \(unpacked.totalBytes) bytes)")
            } catch is CancellationError {
                if unpackGeneration == myGen { unpacking = false }
            } catch {
                if unpackGeneration == myGen {
                    unpacking = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func relativeSubpath(of url: URL, under root: URL) -> String {
        let base = root.standardizedFileURL.path
        let full = url.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        if full.hasPrefix(prefix) { return String(full.dropFirst(prefix.count)) }
        return url.lastPathComponent
    }

    private func fileSymbol(for item: DesktopZipImport.BrowseItem) -> String {
        switch item.url.pathExtension.lowercased() {
        case "exe", "com": return "app.dashed"
        case "bat", "cmd": return "terminal"
        case "txt", "md", "ini", "cfg", "json", "xml": return "doc.text"
        default: return "doc"
        }
    }
}

#endif
