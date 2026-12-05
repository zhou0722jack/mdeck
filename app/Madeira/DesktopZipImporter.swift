// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import zlib
#if canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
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
            case .ioFailed(let detail):
                return LF("File operation failed (%@).", detail)
            }
        }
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

    // MARK: - ZIP Central Directory & Streaming Extraction

    private static func readExact(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw ImportError.damaged("short-read") }
        return data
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
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 22 else { throw ImportError.notZip }

        let tailSize = Int(min(length, 65_557))
        let tail = try readExact(handle, at: length - UInt64(tailSize), count: tailSize)
        guard let eocd = stride(from: tailSize - 22, through: 0, by: -1)
            .first(where: { u32(tail, $0) == 0x0605_4b50 }) else {
            throw ImportError.notZip
        }
        guard u16(tail, eocd + 4) == 0, u16(tail, eocd + 6) == 0 else {
            throw ImportError.unsupported("split archive")
        }

        var count = u16(tail, eocd + 10)
        var dirSize = u32(tail, eocd + 12)
        var dirOffset = u32(tail, eocd + 16)
        let eocdOffset = length - UInt64(tailSize) + UInt64(eocd)
        if count == 0xffff || dirSize == 0xffff_ffff || dirOffset == 0xffff_ffff, eocdOffset >= 20 {
            let locator = try readExact(handle, at: eocdOffset - 20, count: 20)
            guard u32(locator, 0) == 0x0706_4b50 else { throw ImportError.damaged("zip64-locator") }
            let record = try readExact(handle, at: u64(locator, 8), count: 56)
            guard u32(record, 0) == 0x0606_4b50 else { throw ImportError.damaged("zip64-end") }
            count = u64(record, 32)
            dirSize = u64(record, 40)
            dirOffset = u64(record, 48)
        }
        guard count <= 500_000, dirSize <= 256 << 20, dirOffset + dirSize <= length else {
            throw ImportError.damaged("directory")
        }

        let directory = try readExact(handle, at: dirOffset, count: Int(dirSize))
        var cursor = 0
        var out: [ZipEntry] = []
        var seenFiles = Set<String>()
        var seenDirs = Set<String>()

        for _ in 0..<count {
            guard cursor + 46 <= directory.count, u32(directory, cursor) == 0x0201_4b50 else {
                throw ImportError.damaged("entry")
            }
            let madeBy = u16(directory, cursor + 4) >> 8
            let flags = u16(directory, cursor + 8)
            let method = Int(u16(directory, cursor + 10))
            let crc = UInt32(u32(directory, cursor + 16))
            var compressed = u32(directory, cursor + 20)
            var size = u32(directory, cursor + 24)
            let nameLength = Int(u16(directory, cursor + 28))
            let extraLength = Int(u16(directory, cursor + 30))
            let commentLength = Int(u16(directory, cursor + 32))
            let external = u32(directory, cursor + 38)
            var localOffset = u32(directory, cursor + 42)
            let next = cursor + 46 + nameLength + extraLength + commentLength
            guard next <= directory.count else { throw ImportError.damaged("entry") }

            let nameData = directory.subdata(
                in: directory.startIndex + cursor + 46 ..< directory.startIndex + cursor + 46 + nameLength
            )
            let rawName = decodeEntryName(nameData, utf8Flag: (flags & 0x800) != 0)

            var extra = cursor + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = u16(directory, extra)
                let len = Int(u16(directory, extra + 2))
                guard extra + 4 + len <= extraEnd else { break }
                if id == 0x0001 {
                    var p = extra + 4
                    if size == 0xffff_ffff, p + 8 <= extra + 4 + len { size = u64(directory, p); p += 8 }
                    if compressed == 0xffff_ffff, p + 8 <= extra + 4 + len { compressed = u64(directory, p); p += 8 }
                    if localOffset == 0xffff_ffff, p + 8 <= extra + 4 + len { localOffset = u64(directory, p); p += 8 }
                }
                extra += 4 + len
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
        return out
    }

    /// Streams `archive` into `drive/Imported/<folder>` with atomic staging and single-root unwrap.
    static func unpack(
        _ archive: URL,
        into drive: URL,
        preferredFolderName: String? = nil,
        progress: (UInt64, UInt64) -> Void = { _, _ in }
    ) throws -> UnpackResult {
        let list = try entries(in: archive)
        guard !list.isEmpty else { throw ImportError.emptyArchive }

        let totalBytes = list.reduce(UInt64(0)) { $0 + ($1.directory ? 0 : $1.size) }
        let fm = FileManager.default
        let importRoot = drive.appendingPathComponent(importFolderName, isDirectory: true)
        try fm.createDirectory(at: importRoot, withIntermediateDirectories: true)

        let rawStem = preferredFolderName ?? archive.deletingPathExtension().lastPathComponent
        let cleanStem = sanitizeName(rawStem, fallback: "Imported")
        let staging = importRoot.appendingPathComponent(".\(cleanStem).unpacking-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }

        var writtenTotal: UInt64 = 0
        var fileCount = 0
        var folderSet = Set<String>()

        do {
            for entry in list {
                try Task.checkCancellation()
                let target = staging.appendingPathComponent(entry.name, isDirectory: entry.directory)
                if entry.directory {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    folderSet.insert(entry.name.lowercased())
                    continue
                }
                let parent = target.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                if parent.path != staging.path {
                    folderSet.insert(parent.path.lowercased())
                }

                let localHeader = try readExact(handle, at: entry.localOffset, count: 30)
                guard u32(localHeader, 0) == 0x0403_4b50 else {
                    throw ImportError.damaged("local-header")
                }
                let dataStart = entry.localOffset + 30 + u16(localHeader, 26) + u16(localHeader, 28)
                guard fm.createFile(atPath: target.path, contents: nil) else {
                    throw ImportError.ioFailed("create \(entry.name)")
                }
                let output = try FileHandle(forWritingTo: target)
                defer { try? output.close() }
                try handle.seek(toOffset: dataStart)

                let crc = try copyEntry(entry, from: handle, to: output) { entryDone in
                    progress(writtenTotal + entryDone, totalBytes)
                }
                guard crc == entry.crc else { throw ImportError.damaged("crc") }
                writtenTotal += entry.size
                fileCount += 1
                progress(writtenTotal, totalBytes)
            }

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
        from input: FileHandle,
        to output: FileHandle,
        progress: (UInt64) -> Void
    ) throws -> UInt32 {
        let chunkSize = 1 << 20
        var crc = crc32(0, nil, 0)
        var left = entry.compressed
        var written: UInt64 = 0

        if entry.method == 0 {
            guard entry.compressed == entry.size else { throw ImportError.damaged("stored-size") }
            while left > 0 {
                try Task.checkCancellation()
                let data = try input.read(upToCount: Int(min(UInt64(chunkSize), left))) ?? Data()
                guard !data.isEmpty else { throw ImportError.damaged("short-read") }
                crc = data.withUnsafeBytes {
                    crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))
                }
                try output.write(contentsOf: data)
                left -= UInt64(data.count)
                written += UInt64(data.count)
                progress(written)
            }
            return UInt32(crc)
        }

        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ImportError.damaged("inflate-init")
        }
        defer { inflateEnd(&stream) }

        var outBuf = [UInt8](repeating: 0, count: chunkSize)
        var finished = false
        while !finished {
            try Task.checkCancellation()
            let packed = left > 0 ? (try input.read(upToCount: Int(min(UInt64(chunkSize), left))) ?? Data()) : Data()
            if left > 0 && packed.isEmpty { throw ImportError.damaged("short-read") }
            left -= UInt64(packed.count)
            let before = written
            try packed.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(src.count)
                repeat {
                    let status: Int32 = outBuf.withUnsafeMutableBytes { dst in
                        stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(chunkSize)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    guard status == Z_OK || status == Z_STREAM_END || (status == Z_BUF_ERROR && stream.avail_in == 0) else {
                        throw ImportError.damaged("inflate")
                    }
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        let piece = Data(outBuf[0..<produced])
                        crc = piece.withUnsafeBytes {
                            crc32(crc, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))
                        }
                        try output.write(contentsOf: piece)
                        written += UInt64(produced)
                        guard written <= entry.size else { throw ImportError.damaged("size") }
                    }
                    if status == Z_STREAM_END { finished = true; break }
                    if status == Z_BUF_ERROR { break }
                } while stream.avail_out == 0 || stream.avail_in > 0
            }
            progress(written)
            if !finished && packed.isEmpty && written == before {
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

struct DesktopZipImporterSheet: View {
    var onAddToLibrary: ((URL) -> Void)?
    var onOpenDesktop: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var showFilePicker = false
    @State private var unpackTask: Task<Void, Never>?
    @State private var unpacking = false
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

    @State private var pendingSelection: PendingShortcutSelection?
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
                    if !createdShortcuts.isEmpty {
                        createdShortcutsSection
                    }
                    if current.standardizedFileURL == root.standardizedFileURL && !suggestedExecutables.isEmpty {
                        suggestedExecutablesSection(root: root)
                    }
                    directoryItemsSection(root: root, current: current)
                } else {
                    importEntrySection
                    if !createdShortcuts.isEmpty {
                        createdShortcutsSection
                    }
                    if !existingImports.isEmpty {
                        existingImportsSection
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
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
                        dismiss()
                    }
                }
            }
            .fileImporter(
                isPresented: $showFilePicker,
                allowedContentTypes: [.zip],
                allowsMultipleSelection: false
            ) { result in
                handlePickedFile(result)
            }
            .sheet(item: $pendingSelection) { selection in
                shortcutConfirmSheet(selection)
            }
            .onAppear {
                refreshExistingImports()
            }
            .onDisappear {
                unpackTask?.cancel()
            }
        }
    }

    // MARK: - Sections

    private var importEntrySection: some View {
        Section {
            Button {
                errorMessage = nil
                showFilePicker = true
            } label: {
                Label("Choose ZIP file", systemImage: "doc.zipper")
                    .font(.headline)
            }
        } footer: {
            Text("Unpacks the selected .zip into C:\\Imported, then lets you pick any folder or file inside to place a shortcut on the Windows desktop.")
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
                showFilePicker = true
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
            if currentItems.isEmpty {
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
                    Button("Cancel") { pendingSelection = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Actions

    private func refreshExistingImports() {
        existingImports = DesktopZipImport.importedFolders(in: driveURL)
    }

    private func browseExisting(_ folder: URL) {
        errorMessage = nil
        unpackResult = nil
        rootFolder = folder
        suggestedExecutables = DesktopZipImport.findSuggestedExecutables(in: folder)
        openFolder(folder)
    }

    private func openFolder(_ folder: URL) {
        currentFolder = folder
        currentItems = DesktopZipImport.listDirectory(folder)
    }

    private func selectForShortcut(url: URL, isDirectory: Bool, isExecutable: Bool) {
        shortcutNameInput = DesktopZipImport.defaultShortcutName(for: url, isDirectory: isDirectory)
        alsoAddToLibrary = false
        pendingSelection = PendingShortcutSelection(url: url, isDirectory: isDirectory, isExecutable: isExecutable)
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
            pendingSelection = nil
            errorMessage = nil
        } catch {
            pendingSelection = nil
            errorMessage = error.localizedDescription
        }
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            startUnpack(url)
        }
    }

    private func startUnpack(_ sourceURL: URL) {
        unpackTask?.cancel()
        errorMessage = nil
        unpacking = true
        unpackArchiveName = sourceURL.lastPathComponent
        unpackDoneBytes = 0
        unpackTotalBytes = 0

        let drive = driveURL
        unpackTask = Task {
            do {
                let unpacked = try await Task.detached(priority: .userInitiated) { () throws -> DesktopZipImport.UnpackResult in
                    let accessed = sourceURL.startAccessingSecurityScopedResource()
                    defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
                    var lastReport = Date.distantPast
                    return try DesktopZipImport.unpack(sourceURL, into: drive) { done, total in
                        let now = Date()
                        if done >= total || now.timeIntervalSince(lastReport) >= 0.08 {
                            lastReport = now
                            Task { @MainActor in
                                unpackDoneBytes = done
                                unpackTotalBytes = total
                            }
                        }
                    }
                }.value
                unpacking = false
                unpackResult = unpacked
                rootFolder = unpacked.rootFolder
                suggestedExecutables = unpacked.suggestedExecutables
                openFolder(unpacked.rootFolder)
                refreshExistingImports()
                LogStore.shared.log("[zip-import] unpacked \(sourceURL.lastPathComponent) -> \(unpacked.rootFolder.lastPathComponent) (\(unpacked.fileCount) files, \(unpacked.totalBytes) bytes)")
            } catch is CancellationError {
                unpacking = false
            } catch {
                unpacking = false
                errorMessage = error.localizedDescription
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
