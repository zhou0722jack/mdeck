// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Run after applyGame and any installs-only filtering. This reads the same
/// merged profile as Wine, including the transient Steam client's settings.
enum GamePrefixSettings {
    static func prepare(prefix: URL, log: (String) -> Void) {
        guard wineserver_is_running() == 0, wine_process_is_running() == 0 else { return }
        let fm = FileManager.default
        if let attributes = try? fm.attributesOfItem(atPath: prefix.path),
           attributes[.type] as? FileAttributeType != .typeDirectory { return }
        let timeout = MadeiraConfig.gameValue("env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT").map { $0 == "1" }
            ?? MadeiraConfig.flag("MADEIRA_ROCKSTAR_PIPE_TIMEOUT", fallback: false)
        let raw = MadeiraConfig.gameValue("env.MADEIRA_UE_INI_SEED")
        let seed = raw.flatMap(UnrealIniSeed.init)
        if let raw, raw != "0", seed == nil { log("[ue-ini-seed] unsupported project or invalid settings") }
        if (timeout || seed != nil), !fm.fileExists(atPath: prefix.appendingPathComponent(".update-timestamp").path) {
            // A first launch can precede the normal seed in wineserver_start.
            madeira_seed_prefix_if_needed(prefix.path)
        }
        do {
            if try RockstarPipeTimeout.apply(enabled: timeout, prefix: prefix) {
                log("[rockstar-pipe] " + (timeout ? "ServicesPipeTimeout=60000" : "removed session override"))
            }
        } catch { log("[rockstar-pipe] \(error.localizedDescription)") }
        seed?.install(prefix: prefix, log: log)
    }
}

enum RockstarPipeTimeout {
    private static let key = "System\\ControlSet001\\Control"
    private static let name = "ServicesPipeTimeout"
    private static let marker = "MadeiraPreviousServicesPipeTimeout"
    private static let wait: UInt32 = 60_000

    /// Keep the original DWORD (or its absence) in the same atomic registry
    /// update. A crash between games needs no special recovery. A pre-existing
    /// longer wait is left alone, as are edits made after our override.
    static func update(_ text: String, enabled: Bool) -> (String, Int) {
        let header = "[" + SteamInstallRegistry.text(key, quote: "[]") + "]"
        var lines = text.components(separatedBy: "\n")
        let start = lines.firstIndex { $0.lowercased().hasPrefix(header.lowercased()) }.map { $0 + 1 } ?? lines.count
        let section = lines[start...].prefix { !$0.hasPrefix("[") }
        func index(_ name: String) -> Int? {
            let prefix = "\"\(name.lowercased())\"="
            return section.firstIndex { $0.lowercased().hasPrefix(prefix) }
        }
        let current = index(name)
        let dword = "\"\(name)\"=dword:"
        let previous = current.flatMap { i -> UInt32? in
            guard lines[i].lowercased().hasPrefix(dword.lowercased()) else { return nil }
            return UInt32(lines[i].dropFirst(dword.count), radix: 16)
        }
        if let saved = index(marker) {
            if previous == wait {
                guard !enabled, let current else { return (text, 0) }
                let original = lines[saved].dropFirst(marker.count + 3)
                if original == "\"absent\"" {
                    lines.remove(at: max(current, saved))
                    lines.remove(at: min(current, saved))
                    return (lines.joined(separator: "\n"), 1)
                } else if original.hasPrefix("dword:"), let value = UInt32(original.dropFirst(6), radix: 16) {
                    lines[current] = dword + String(format: "%08x", value)
                } else { return (text, 0) }
            }
            lines.remove(at: saved)
            return (lines.joined(separator: "\n"), 1)
        }
        guard enabled, current == nil || (previous ?? .max) < wait else { return (text, 0) }
        let values = [
            SteamInstallValue(hive: .machine, key: key, name: name, data: .dword(wait), followsInstall: true),
            SteamInstallValue(hive: .machine, key: key, name: marker,
                              data: previous.map { .dword($0) } ?? .string("absent"), followsInstall: false)
        ]
        let result = SteamInstallRegistry.write(values, in: text, now: Int(Date().timeIntervalSince1970))
        return (result.text, result.changed)
    }

    static func apply(enabled: Bool, prefix: URL) throws -> Bool {
        let file = prefix.appendingPathComponent("system.reg")
        guard FileManager.default.fileExists(atPath: file.path),
              try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else { return false }
        // Avoid parsing a multi-megabyte registry on unrelated launches.
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard enabled || bytes.range(of: Data(marker.utf8)) != nil else { return false }
        guard bytes.starts(with: "WINE REGISTRY Version 2".utf8), String(data: bytes, encoding: .utf8) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try SteamInstallScripts.rewrite(hives: [.machine], prefix: prefix) { _, text in
            update(text, enabled: enabled)
        } > 0
    }
}

struct UnrealIniSeed {
    let project: String
    let pairs: [(String, String)]

    init?(_ raw: String) {
        guard raw.utf8.count <= 16_384, !raw.contains(where: { $0.isNewline }),
              let colon = raw.firstIndex(of: ":") else { return nil }
        let name = raw[..<colon].trimmingCharacters(in: .whitespaces)
        func validKey(_ token: String) -> Bool {
            !token.isEmpty && token.utf8.count <= 128 && !token.hasPrefix(".") && !token.hasSuffix(".")
                && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
        }
        // The only verified Saved/Config layout. Do not let an imported
        // profile create arbitrary projects under every Wine user's AppData.
        guard name == "Subnautica2" else { return nil }
        var seen = Set<String>()
        var settings: [(String, String)] = []
        for part in raw[raw.index(after: colon)...].split(separator: ",", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { return nil }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces)
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard validKey(key), seen.insert(key.lowercased()).inserted, !value.isEmpty,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            settings.append((key, value))
        }
        guard !settings.isEmpty else { return nil }
        project = name
        pairs = settings
    }

    /// Fill only absent keys. Insert a single block without reserializing any
    /// existing lines, including comments, duplicates and mixed line endings.
    func filling(_ data: Data) throws -> Data {
        guard let file = IniFileText(data: data), file.data(file.text) == data,
              !file.text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) })
        else { throw CocoaError(.fileReadCorruptFile) }
        let section = "SystemSettings"
        var inside = false
        var insert: String.Index?
        var existing = Set<String>()
        for line in file.text.split(whereSeparator: { $0.isNewline }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix(";") || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            if let header = IniDocument.header(trimmed) {
                inside = header.caseInsensitiveCompare(section) == .orderedSame
                if inside { insert = line.endIndex }
            } else if let eq = line.firstIndex(of: "=") {
                if inside { existing.insert(line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()) }
            } else {
                // Unknown formats and broken section headers are unsafe to amend.
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let missing = pairs.filter { !existing.contains($0.0.lowercased()) }.map { "\($0.0)=\($0.1)" }
        guard !missing.isEmpty else { return data }
        let newline = file.text.contains("\r\n") ? "\r\n" : "\n"
        let block = missing.joined(separator: newline)
        var text = file.text
        if let insert {
            text.insert(contentsOf: newline + block, at: insert)
        } else {
            if !text.isEmpty, text.last?.isNewline != true { text += newline }
            text += "[\(section)]" + newline + block + newline
        }
        guard let encoded = file.data(text) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        return encoded
    }

    /// Reject symlinks at every level, including dangling ones, before reading
    /// or creating anything below the prefix. Only a genuinely absent file is new.
    private func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    private func directory(_ url: URL, create: Bool = false) throws -> URL {
        if create, try attributes(url) == nil {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        guard try attributes(url)?[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return url
    }

    func install(prefix: URL, log: (String) -> Void) {
        let fm = FileManager.default
        do {
            let drive = try directory(directory(prefix).appendingPathComponent("drive_c"))
            let users = try directory(drive.appendingPathComponent("users"))
            for user in try fm.contentsOfDirectory(at: users, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                where user.lastPathComponent.lowercased() != "public" {
                do {
                    let appData = try directory(user).appendingPathComponent("AppData")
                    guard try attributes(appData) != nil else { continue }
                    var folder = try directory(appData)
                    for component in ["Local", project, "Saved", "Config", "Windows"] {
                        folder = try directory(folder.appendingPathComponent(component), create: true)
                    }
                    let file = folder.appendingPathComponent("Engine.ini")
                    if let info = try attributes(file) {
                        guard info[.type] as? FileAttributeType == .typeRegular,
                              let size = info[.size] as? NSNumber, size.intValue <= 4 * 1024 * 1024,
                              fm.isWritableFile(atPath: file.path) else { throw CocoaError(.fileWriteNoPermission) }
                        let old = try Data(contentsOf: file)
                        let updated = try filling(old)
                        guard updated != old else { continue }
                        try updated.write(to: file, options: .atomic)
                    } else {
                        try filling(Data()).write(to: file, options: .withoutOverwriting)
                    }
                    log("[ue-ini-seed] filled missing \(project) settings")
                } catch { log("[ue-ini-seed] \(project) skipped: \(error.localizedDescription)") }
            }
        } catch { log("[ue-ini-seed] \(project) skipped: \(error.localizedDescription)") }
    }
}
