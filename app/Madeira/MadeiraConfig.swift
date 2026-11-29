import Foundation

/// Compilation reasons are independent of PC sampling and other diagnostics.
enum SteamCompileReasonSettings {
    static let key = "env.MADEIRA_STEAM_COMPILE_REASONS"

    static func enabled(global: [String: String], profile: String) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] == "1"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Experimental L1 indexing is selected before FEX emits its dispatcher.
/// It is independent of diagnostics and never changes during a Wine session.
enum SteamCacheLookupSettings {
    static let key = "env.MADEIRA_FEX_L1_HASH"

    static func enabled(global: [String: String], profile: String) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] == "1"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Experimental CEF generation reuse is opt-in and frozen for the next launch.
enum SteamPreviousCodeSettings {
    static let key = "env.MADEIRA_FEX_PREVIOUS_CODE"

    static func enabled(global: [String: String], profile: String) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] == "1"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

enum SteamDualCodeSegmentsSettings {
    static let key = "env.MADEIRA_FEX_DUAL_CODE_SEGMENTS"
    static let ownerMigrationKey = "env.MADEIRA_FEX_DUAL_OWNER_MIGRATION"

    static func enabled(global: [String: String], profile: String, key: String = key) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] == "1"
    }

    static func text(_ previous: String, enabled: Bool, key: String = key) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// DFE scratch reuse defaults on and is independent of diagnostic capture.
enum SteamDFEScratchSettings {
    static let key = "env.MADEIRA_FEX_DFE_REUSE"

    static func enabled(global: [String: String], profile: String) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] != "0"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Persistent per-module FEX JIT code cache (default on, stored in Wine AppData).
enum FEXBlockCacheSettings {
    static let key = "env.MADEIRA_FEX_BLOCK_CACHE"

    static func enabled(global: [String: String], profile: String) -> Bool {
        global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] != "0"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        SteamDualCodeSegmentsSettings.text(previous, enabled: enabled, key: key)
    }
}

enum FEXBlockCacheStorage {
    static let relativePath = "drive_c/users/madeira/AppData/Local/Madeira/FEXBlockCache"

    static func directory(prefix: URL? = MadeiraConfig.documents?.appendingPathComponent("wine", isDirectory: true)) -> URL? {
        prefix?.appendingPathComponent(relativePath, isDirectory: true)
    }

    static func stats(prefix: URL? = MadeiraConfig.documents?.appendingPathComponent("wine", isDirectory: true)) -> (bytes: UInt64, files: Int) {
        guard let dir = directory(prefix: prefix) else { return (0, 0) }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                        options: .skipsHiddenFiles) else {
            return (0, 0)
        }
        var totalBytes: UInt64 = 0
        var count = 0
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasSuffix(".mbc") || name.hasSuffix(".tmp") else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { continue }
            totalBytes += UInt64(max(0, vals.fileSize ?? 0))
            count += 1
        }
        return (totalBytes, count)
    }

    static func clear(prefix: URL? = MadeiraConfig.documents?.appendingPathComponent("wine", isDirectory: true)) throws {
        guard let dir = directory(prefix: prefix) else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        let entries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey],
                                                 options: .skipsHiddenFiles)
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasSuffix(".mbc") || name.hasSuffix(".tmp") else { continue }
            try fm.removeItem(at: url)
        }
    }
}

/// Steam's software window path has a separate opt-in from CPU/DXMT sampling.
enum SteamSurfaceLogSettings {
    static let key = "env.MADEIRA_STEAM_SURFACE_STATS"

    static func enabled(global: [String: String], profile: String) -> Bool {
        let value = global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] ?? "0"
        return !value.isEmpty && value != "0"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Allocation timing is opt-in independently of window and CPU sampling.
enum SteamAllocationLogSettings {
    static let key = "env.MADEIRA_STEAM_ALLOC_STATS"

    static func enabled(global: [String: String], profile: String) -> Bool {
        let value = global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] ?? "0"
        return !value.isEmpty && value != "0"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Finite thread-PC capture, independent of all continuous diagnostics.
enum SteamHotspotSettings {
    static let key = "env.MADEIRA_STEAM_HOTSPOT"

    static func enabled(global: [String: String], profile: String) -> Bool {
        let value = global.merging(MadeiraConfig.parse(profile)) { _, own in own }[key] ?? "0"
        return !value.isEmpty && value != "0"
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return trimmed[..<equals].trimmingCharacters(in: .whitespaces) != key
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append("\(key) = \(enabled ? "1" : "0")")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// The lightweight performance preset, independent of heavy diagnostics and UI logs.
enum PerformanceLogSettings {
    static let keys = ["env.MADEIRA_PROBES", "env.MADEIRA_LEAN_DIAG", "env.MADEIRA_FRAME_STATS"]

    static func enabled(global: [String: String], profile: String) -> Bool {
        let values = global.merging(MadeiraConfig.parse(profile)) { _, own in own }
        // The native sampler defaults to all probes when the key is absent.
        // Show an existing manual/full preset as on so the user can disable it.
        let probes = values[keys[0]] ?? "1"
        let frames = values[keys[2]] ?? "0"
        return probes != "0" || (!frames.isEmpty && frames != "0")
    }

    static func text(_ previous: String, enabled: Bool) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return !keys.contains(trimmed[..<equals].trimmingCharacters(in: .whitespaces))
        }
        while lines.last == "" { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        let values = [enabled ? "light" : "0", "1", enabled ? "1" : "0"]
        lines += zip(keys, values).map { "\($0.0) = \($0.1)" }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// ml1095: ONE configuration file for every runtime switch: Documents/madeira.cfg
///
///     # comments start with #
///     key = value        (whitespace trimmed; the value runs to the end of the
///                         line, so it may contain '='; the last line wins)
///
/// Keys are the old per-file names without "madeira-" and ".txt"
/// (swap-mb, vram-mb, pool, totalphys, wx, ...). Environment exports are
/// "env.NAME = value". DXMT options are one line, "dxmt = a=b;c=d".
///
/// The native side reads the same file through build/madeira_cfg.h with the
/// same rules. When madeira.cfg is ABSENT the legacy one-value-per-file layout
/// still works; when it is PRESENT the legacy files are ignored, so the one
/// file is the single source of truth. `migrateLegacy()` writes madeira.cfg
/// from whatever legacy files exist, once, so they can then be deleted.
enum MadeiraConfig {
    static let fileName = "madeira.cfg"

    /// Explicit user sampling choices remain untouched on upgrades.
    @discardableResult
    static func installPerformanceLogDefaults(at destination: URL? = MadeiraConfig.url) -> Bool {
        guard let destination else { return false }
        do {
            let previous = FileManager.default.fileExists(atPath: destination.path)
                ? try String(contentsOf: destination, encoding: .utf8) : ""
            let values = parse(previous)
            guard !PerformanceLogSettings.keys.contains(where: { values[$0] != nil }) else { return false }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PerformanceLogSettings.text(previous, enabled: false).write(to: destination, atomically: true, encoding: .utf8)
            invalidate()
            return true
        } catch {
            fputs("[performance-log] could not initialize defaults: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    /// The user's selected mdeck defaults. A marker in the config makes the
    /// upgrade run once; later changes in Settings remain the user's choices.
    private static let runtimeDefaultsMarker = "# mdeck runtime defaults v1"
    private static let runtimeDefaults: [(String, String?)] = [
        ("pool", "1152"), ("vram-mb", nil), ("swap-mb", "4096"),
        ("env.MADEIRA_SWAP_COVERAGE", "classic"), ("donor-pool-mb", "6144"),
        ("swap-wow64", nil), ("inproc-sync", nil), ("env.MADEIRA_FASTSYNC", nil), ("eco", nil),
        // Older broad/1 MB settings must not silently change the 8 MB choice.
        ("swap-mode", nil), ("swap-min-mb", nil), ("swap-min-kb", nil), ("env.MADEIRA_SWAP_MIN_KB", nil),
    ]

    @discardableResult
    static func installMdeckRuntimeDefaults(at destination: URL? = MadeiraConfig.url) -> Bool {
        guard let destination else { return false }
        if destination == url, !present { migrateLegacy(log: { fputs("[runtime-defaults] \($0)\n", stderr) }) }
        let fm = FileManager.default
        do {
            let previous = fm.fileExists(atPath: destination.path)
                ? try String(contentsOf: destination, encoding: .utf8) : ""
            guard !previous.components(separatedBy: .newlines).contains(runtimeDefaultsMarker) else { return false }
            let keys = Set(runtimeDefaults.map(\.0))
            var lines = previous.components(separatedBy: .newlines).filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
                return !keys.contains(trimmed[..<equals].trimmingCharacters(in: .whitespaces))
            }
            while lines.last == "" { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines.append(runtimeDefaultsMarker)
            for (key, value) in runtimeDefaults { if let value { lines.append("\(key) = \(value)") } }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !previous.isEmpty {
                let backup = destination.appendingPathExtension("before-mdeck-defaults-v1.bak")
                if !fm.fileExists(atPath: backup.path) { try Data(previous.utf8).write(to: backup, options: .atomic) }
            }
            try (lines.joined(separator: "\n") + "\n").write(to: destination, atomically: true, encoding: .utf8)
            invalidate()
            fputs("[runtime-defaults] installed v1: pool=1152 swap=4096 coverage=classic donor=6144 wow64=donor sync=fastsync eco=off\n", stderr)
            return true
        } catch {
            fputs("[runtime-defaults] could not update config: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    /// Every switch that used to live in its own Documents/madeira-<key>.txt.
    static let legacyKeys = [
        "swap-mb", "swap-canary", "vram-mb", "pool", "totalphys", "inproc-sync", "wx",
        "mono-bridge", "ctx-frame", "tf-trace", "usd-time", "real-suspend", "mono-suspend",
        "arena", "arena-mb", "arena-test", "fexfail", "remote", "remote-batch", "d3d12",
        "apicensus", "shadow", "census", "wxprobe", "args", "valley-args",
        "jumbo-mb", "jumbo-keep-mb", "iat-noexec", "vmwatch", "no-local-read", "vsps-fill",
    ]

    static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }
    static var url: URL? { documents?.appendingPathComponent(fileName) }
    static var present: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// All key/value pairs of madeira.cfg (empty when the file is absent).
    ///
    /// Cached: the library reads switches while it builds a page, which is the main thread in the middle
    /// of a scroll, and reading and parsing the file each time cost frames. Each call stats the file (a change by
    /// anyone is seen at once) and parses it again only when its modification time or size moved.
    static func all() -> [String: String] {
        guard let u = url else { return [:] }
        var info = stat()
        #if os(Linux)   // the host checks compile this file on Linux, where stat has st_mtim
        let stamp: String = stat(u.path, &info) == 0 ? "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec).\(info.st_size)" : ""
        #else
        let stamp: String = stat(u.path, &info) == 0 ? "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec).\(info.st_size)" : ""
        #endif
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let hit = cache.value, cache.stamp == stamp { return hit }
        let parsed = stamp.isEmpty ? [:] : ((try? String(contentsOf: u, encoding: .utf8)).map(parse) ?? [:])
        cache.value = parsed; cache.stamp = stamp; cache.exists = !stamp.isEmpty
        return parsed
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var value: [String: String]?
        var stamp = ""
        var exists = false
    }
    private static let cache = Cache()
    /// `present`, from the same cache as `all()`: no file system call per read.
    private static var presentCached: Bool { _ = all(); cache.lock.lock(); defer { cache.lock.unlock() }; return cache.exists }
    private static func invalidate() { cache.lock.lock(); cache.value = nil; cache.lock.unlock() }

    /// The key/value pairs of text in madeira.cfg's syntax, the last line winning.
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    /// The value for `key`, trimmed, or nil when unset. Falls back to the legacy
    /// file ONLY when madeira.cfg does not exist.
    static func get(_ key: String) -> String? {
        if presentCached { return all()[key] }
        guard let d = documents,
              let txt = try? String(contentsOf: d.appendingPathComponent("madeira-\(key).txt"), encoding: .utf8)
        else { return nil }
        return txt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A library game's own lines (Game details › This game's config): written to
    /// Application Support for each launch and named by MADEIRA_CFG_GAME, which
    /// build/madeira_cfg.h reads after madeira.cfg so a key there wins, and whose
    /// env.NAME lines WineProcessBridge.m exports after madeira.cfg's.
    static var gameURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("madeira-game.cfg")
    }

    /// `key` from the running game's own lines, or nil (also when empty). The
    /// native reader lets it win on its own; Swift readers that merge (dxmt) ask.
    /// madeira-bcd: whichever file MADEIRA_CFG_GAME names -- a game's own
    /// GameProfiles.swift file, or the merged madeira-game.cfg (applyGame) --
    /// with the same parser GameProfile uses.
    static func gameValue(_ key: String) -> String? {
        guard let p = getenv("MADEIRA_CFG_GAME"), case let path = String(cString: p), !path.isEmpty,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return parse(text)[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Makes `text` the running game's lines: written and exported as
    /// MADEIRA_CFG_GAME when it sets anything, otherwise the variable is unset
    /// and the file removed, so a previous game's lines never apply. Returns the
    /// pairs it applied; throws (with the variable unset) when the file cannot
    /// be written.
    ///
    /// madeira-bcd: a game's own GameProfiles.swift file (Application
    /// Support/GameConfigs/<hash>.cfg) is exported as MADEIRA_CFG_GAME by
    /// BCDLaunch.applyExtras on the main thread before this runs on the launch
    /// worker. That file stays the game's file: with no lines of the entry's own
    /// it is left exported exactly as it was (the owner's per-game profiles run
    /// unchanged); with some, both are written to madeira-game.cfg, the entry's
    /// lines first and the game's file after them, so a key the game's file sets
    /// wins. A launch without a game file (applyExtras unset the variable) is
    /// upstream's behaviour unchanged.
    @discardableResult
    static func applyGame(_ text: String?) throws -> [String: String] {
        let profileURL = bcdProfileURL()
        unsetenv("MADEIRA_CFG_GAME")
        let pairs = parse(text ?? "")
        guard let u = gameURL else { return [:] }
        if let profileURL {
            let profileText = (try? String(contentsOf: profileURL, encoding: .utf8)) ?? ""
            let profilePairs = parse(profileText)
            if pairs.isEmpty || text == nil {
                try? FileManager.default.removeItem(at: u)
                if !profilePairs.isEmpty { setenv("MADEIRA_CFG_GAME", profileURL.path, 1) }
                return profilePairs
            }
            if let text {
                let merged = (text.hasSuffix("\n") ? text : text + "\n")
                    + "# madeira-bcd: the game's own file (\(profileURL.lastPathComponent)), after the lines above so it wins\n"
                    + profileText
                try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (merged.hasSuffix("\n") ? merged : merged + "\n").write(to: u, atomically: true, encoding: .utf8)
                setenv("MADEIRA_CFG_GAME", u.path, 1)
                return pairs.merging(profilePairs) { $1 }
            }
        }
        guard !pairs.isEmpty, let text else {
            try? FileManager.default.removeItem(at: u)
            return [:]
        }
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (text.hasSuffix("\n") ? text : text + "\n").write(to: u, atomically: true, encoding: .utf8)
        setenv("MADEIRA_CFG_GAME", u.path, 1)
        return pairs
    }

    /// madeira-bcd: the GameProfiles.swift file MADEIRA_CFG_GAME names right now
    /// (a file directly inside Application Support/GameConfigs), else nil --
    /// also for upstream's own madeira-game.cfg.
    private static func bcdProfileURL() -> URL? {
        // GameProfile.directory's folder, named here so this file compiles on its own
        // (the onboarding, runtime-settings and early-config host checks build it alone).
        guard let p = getenv("MADEIRA_CFG_GAME"), case let path = String(cString: p), !path.isEmpty,
              let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("GameConfigs", isDirectory: true)
        let url = URL(fileURLWithPath: path)
        guard url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func bool(_ key: String, default dflt: Bool = false) -> Bool {
        guard let v = get(key) else { return dflt }
        return ["1", "on", "true", "yes"].contains(v)
    }

    /// Set or remove one key in madeira.cfg (Settings). Comments and every
    /// other line are kept; earlier lines for the key are dropped and the new
    /// value is appended; a nil value removes the key. Without madeira.cfg the
    /// legacy files are migrated first, so writing one key never hides the
    /// switches that still live in madeira-*.txt files.
    @discardableResult
    static func set(_ key: String, _ value: String?) -> Bool {
        guard let u = url else { return false }
        if !present { migrateLegacy(log: { _ in }) }
        let text = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map(String.init)
        if lines.last == "" { lines.removeLast() }
        lines.removeAll { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return false }
            return t[..<eq].trimmingCharacters(in: .whitespaces) == key
        }
        if let value { lines.append("\(key) = \(value)") }
        let out = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        defer { invalidate() }
        do { try out.write(to: u, atomically: true, encoding: .utf8); return true } catch { return false }
    }

    /// An app-side switch spelled like the native ones: `env.NAME = value` in
    /// madeira.cfg, else the process environment, else `fallback`. Any value
    /// other than "0" means on.
    static func flag(_ name: String, fallback: Bool = true) -> Bool {
        if presentCached, let v = all()["env." + name] { return v != "0" }
        return getenv(name).map { String(cString: $0) != "0" } ?? fallback
    }

    /// One-time migration: with no madeira.cfg and at least one legacy file,
    /// write madeira.cfg from them. Legacy files are left in place (ignored from
    /// now on) so nothing is destroyed; the log names them so they can be deleted.
    /// Returns the keys that were migrated.
    @discardableResult
    static func migrateLegacy(log: (String) -> Void) -> [String] {
        guard let d = documents, let u = url, !present else { return [] }
        var lines = ["# Madeira configuration (ml1095): one file for every switch.",
                     "# key = value; lines starting with # are comments; the last line wins.",
                     "# Keys are the old file names without 'madeira-' and '.txt'.",
                     "# Environment exports: env.NAME = value. DXMT options: dxmt = a=b;c=d.",
                     ""]
        var migrated: [String] = []
        for key in legacyKeys {
            guard let txt = try? String(contentsOf: d.appendingPathComponent("madeira-\(key).txt"), encoding: .utf8) else { continue }
            let v = txt.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("\(key) = \(v)")
            migrated.append(key)
        }
        if let txt = try? String(contentsOf: d.appendingPathComponent("madeira-dxmt.txt"), encoding: .utf8) {
            let parts = txt.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" })
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            if !parts.isEmpty { lines.append("dxmt = " + parts.joined(separator: ";")); migrated.append("dxmt") }
        }
        if let txt = try? String(contentsOf: d.appendingPathComponent("madeira-env.txt"), encoding: .utf8) {
            for raw in txt.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
                lines.append("env.\(line[..<eq]) = \(line[line.index(after: eq)...])")
            }
            migrated.append("env")
        }
        guard !migrated.isEmpty else { return [] }
        defer { invalidate() }
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: u, atomically: true, encoding: .utf8)
            log("madeira.cfg written from legacy files (\(migrated.joined(separator: ", "))); the madeira-*.txt files are now ignored and can be deleted")
        } catch {
            log("madeira.cfg could not be written: \(error)")
            return []
        }
        return migrated
    }

    /// Once madeira.cfg exists the legacy files are dead weight: remove every
    /// known switch file (never logs, traces or the input map). Idempotent.
    /// Returns the names removed.
    @discardableResult
    static func deleteLegacyFiles(log: (String) -> Void) -> [String] {
        guard present, let d = documents else { return [] }
        var removed: [String] = []
        for name in legacyKeys.map({ "madeira-\($0).txt" }) + ["madeira-env.txt", "madeira-dxmt.txt"] {
            let u = d.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: u.path) else { continue }
            do { try FileManager.default.removeItem(at: u); removed.append(name) }
            catch { log("could not remove \(name): \(error)") }
        }
        if !removed.isEmpty { log("removed legacy config files (madeira.cfg is the one file now): " + removed.joined(separator: ", ")) }
        return removed
    }
}
