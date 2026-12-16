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

/// Four-stop performance tuning slider exposed on the Steam home screen.
enum SteamPerformanceLevel: Int, CaseIterable, Identifiable {
    case powerSaver = 0
    case balanced = 1
    case performance = 2
    case maximum = 3

    var id: Int { rawValue }

    /// Preferred Steam global `fpsMode` for this level (3 = 30 FPS, 4 = 40 FPS,
    /// 1 = 60 FPS, 0 = Display maximum).
    func preferredFPSMode(has30Cap: Bool, has40Cap: Bool) -> Int {
        switch self {
        case .powerSaver: return has30Cap ? 3 : 1
        case .balanced: return has40Cap ? 4 : 1
        case .performance, .maximum: return 0
        }
    }
}

/// Pure config model for the Steam home performance slider and its 1-frame low-latency toggle.
/// Keeps all keys read at session launch (never touching pool/swap/inproc-sync), so changes
/// apply immediately on the next Steam/game launch without restarting the app.
enum SteamPerformancePreset {
    static let managedKeys: Set<String> = [
        "eco",
        "env.MADEIRA_ECO_NATIVE",
        "env.MADEIRA_PROC_AUTO_ECO",
        "env.MADEIRA_PROBES",
        "env.MADEIRA_LEAN_DIAG",
        "env.MADEIRA_FRAME_STATS",
        "env.MADEIRA_SPIN_DIAG",
        "env.MADEIRA_CEF_VERBOSE",
        "env.MADEIRA_DISPLAY_SYNC",
        "env.MADEIRA_PROMOTE",
        "env.MADEIRA_D3D11_GETDATA_BACKOFF",
        "env.MADEIRA_D3D11_MAX_LATENCY",
        "env.MADEIRA_SRV_DIRECT",
        "env.MADEIRA_SRV_FGETPATH",
        "env.MADEIRA_FASTSYNC",
        "env.DXMT_CLEAR_DISCARD_STORE",
        "env.DXMT_DYN_KEEP",
        "env.DXMT_WAIT_ON_ADDRESS",
        "env.DXMT_RING_OVERSIZE_REUSE",
        "env.DXMT_ZERO_BUFFER_POW2",
        "env.MADEIRA_REG_CACHE",
        "quiet-log",
        "ind-probe",
        "perf-log",
        "pso-archive",
        "fence-early",
        "indirect-fast",
        "ring-share",
    ]

    static func detectLevel(global: [String: String], profile: String, fpsMode: Int) -> SteamPerformanceLevel {
        let merged = global.merging(MadeiraConfig.parse(profile)) { _, own in own }
        let ecoValue = (merged["eco"] ?? "").lowercased()
        if ["1", "on", "true", "yes"].contains(ecoValue) {
            return .powerSaver
        }
        if merged["env.MADEIRA_SRV_DIRECT"] == "1" ||
            merged["env.MADEIRA_SRV_DIRECT"] == "2" ||
            merged["fence-early"] == "1" {
            return .maximum
        }
        if fpsMode == 0 || fpsMode == 2 ||
            merged["pso-archive"] == "1" ||
            merged["env.MADEIRA_FASTSYNC"] == "1" {
            return .performance
        }
        return .balanced
    }

    static func isLowLatency(global: [String: String], profile: String) -> Bool {
        let merged = global.merging(MadeiraConfig.parse(profile)) { _, own in own }
        return merged["env.MADEIRA_D3D11_MAX_LATENCY"] == "1"
    }

    static func configUpdates(
        for level: SteamPerformanceLevel,
        lowLatency: Bool,
        existingGlobal: [String: String]
    ) -> [(String, String?)] {
        var updates: [(String, String?)] = [
            // Zero-overhead diagnostics and Build 106 D3D11/core scheduling defaults.
            ("env.MADEIRA_PROBES", "0"),
            ("env.MADEIRA_LEAN_DIAG", "1"),
            ("env.MADEIRA_FRAME_STATS", "0"),
            ("env.MADEIRA_SPIN_DIAG", "0"),
            ("env.MADEIRA_CEF_VERBOSE", "0"),
            ("env.MADEIRA_ECO_NATIVE", "1"),
            ("env.MADEIRA_PROC_AUTO_ECO", "1"),
            ("env.MADEIRA_DISPLAY_SYNC", "0"),
            ("env.MADEIRA_D3D11_GETDATA_BACKOFF", "1"),
            ("env.MADEIRA_D3D11_MAX_LATENCY", lowLatency ? "1" : "2"),
            // Build 109 DXMT TBDR/buffer fast paths and lock-free registry read cache.
            ("env.DXMT_CLEAR_DISCARD_STORE", "1"),
            ("env.DXMT_DYN_KEEP", "256"),
            ("env.DXMT_WAIT_ON_ADDRESS", "1"),
            ("env.DXMT_RING_OVERSIZE_REUSE", "1"),
            ("env.DXMT_ZERO_BUFFER_POW2", "1"),
            ("env.MADEIRA_REG_CACHE", "1"),
        ]
        // Only tune MADEIRA_FASTSYNC when the user has not explicitly picked Madsync or Wine standard sync.
        let usesDefaultFastsync = existingGlobal["inproc-sync"] == nil
        switch level {
        case .powerSaver:
            updates += [
                ("eco", "1"),
                ("env.MADEIRA_PROMOTE", nil),
                ("env.MADEIRA_SRV_DIRECT", nil),
                ("env.MADEIRA_SRV_FGETPATH", nil),
                ("quiet-log", nil),
                ("ind-probe", nil),
                ("perf-log", nil),
                ("pso-archive", nil),
                ("fence-early", nil),
                ("indirect-fast", nil),
                ("ring-share", nil),
            ]
            if usesDefaultFastsync { updates.append(("env.MADEIRA_FASTSYNC", nil)) }
        case .balanced:
            updates += [
                ("eco", nil),
                ("env.MADEIRA_PROMOTE", "1"),
                ("env.MADEIRA_SRV_DIRECT", nil),
                ("env.MADEIRA_SRV_FGETPATH", "1"),
                ("quiet-log", "1"),
                ("ind-probe", "0"),
                ("perf-log", "0"),
                ("pso-archive", nil),
                ("fence-early", nil),
                ("indirect-fast", nil),
                ("ring-share", nil),
            ]
            if usesDefaultFastsync { updates.append(("env.MADEIRA_FASTSYNC", nil)) }
        case .performance:
            updates += [
                ("eco", nil),
                ("env.MADEIRA_PROMOTE", "1"),
                ("env.MADEIRA_SRV_DIRECT", nil),
                ("env.MADEIRA_SRV_FGETPATH", "1"),
                ("quiet-log", "1"),
                ("ind-probe", "0"),
                ("perf-log", "0"),
                ("pso-archive", "1"),
                ("fence-early", nil),
                ("indirect-fast", nil),
                ("ring-share", nil),
            ]
            if usesDefaultFastsync { updates.append(("env.MADEIRA_FASTSYNC", "1")) }
        case .maximum:
            updates += [
                ("eco", nil),
                ("env.MADEIRA_PROMOTE", "1"),
                ("env.MADEIRA_SRV_DIRECT", "2"),
                ("env.MADEIRA_SRV_FGETPATH", "1"),
                ("env.MADEIRA_CS_X64", "1"),
                ("env.MADEIRA_TLS_X64", "1"),
                ("quiet-log", "1"),
                ("ind-probe", "0"),
                ("perf-log", "0"),
                ("pso-archive", "1"),
                ("fence-early", "1"),
                ("indirect-fast", "1"),
                ("ring-share", "1"),
            ]
            if usesDefaultFastsync { updates.append(("env.MADEIRA_FASTSYNC", "1")) }
        }
        return updates
    }

    /// Removes conflicting slider-managed keys from Steam's per-profile config file so stale
    /// overrides (e.g. MADEIRA_PROBES=light or MADEIRA_FRAME_STATS=1) cannot silently defeat
    /// the slider choice, while keeping comments and all unrelated keys intact.
    static func cleanedProfileText(_ previous: String) -> String {
        var lines = previous.components(separatedBy: .newlines).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
            return !managedKeys.contains(trimmed[..<equals].trimmingCharacters(in: .whitespaces))
        }
        while lines.last == "" { lines.removeLast() }
        while lines.first == "" { lines.removeFirst() }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    static func applySelection(level: SteamPerformanceLevel, lowLatency: Bool, fps: Int) -> Bool {
        SettingsFile.shared.edit { document in
            let global = MadeiraConfig.parse(document.text("global"))
            try document.update("global", configUpdates(for: level, lowLatency: lowLatency, existingGlobal: global))
            try document.replace("steam", cleanedProfileText(document.text("steam")))
            try document.update("steam.entry", [("fpsMode", String(fps)), ("autoCompanionEco", "true")])
        }
    }

    @discardableResult
    static func applyGlobal(
        level: SteamPerformanceLevel,
        lowLatency: Bool,
        at destination: URL? = MadeiraConfig.url
    ) -> Bool {
        let existing: [String: String]
        if destination == MadeiraConfig.url {
            existing = MadeiraConfig.all()
        } else if let destination, let text = try? String(contentsOf: destination, encoding: .utf8) {
            existing = MadeiraConfig.parse(text)
        } else {
            existing = [:]
        }
        return MadeiraConfig.setMany(
            configUpdates(for: level, lowLatency: lowLatency, existingGlobal: existing),
            at: destination
        )
    }
}

enum MadeiraConfig {
    static let fileName = "madeira.cfg"

    /// Append only genuinely new defaults after 137. Used by both new installs
    /// and upgrades. Never materialize inherited values in individual games.
    struct DefaultAddition {
        enum Scope: String { case global, steam, entry, ui, compat, steamEntry = "steam.entry", steamCompat = "steam.compat" }
        let introducedIn: Int
        let scope: Scope
        let key: String
        let value: String
    }
    static let defaultAdditions: [DefaultAddition] = [
        .init(introducedIn: 151, scope: .global, key: "env.MADEIRA_CS2_DIAG", value: "0"),
        .init(introducedIn: 152, scope: .global, key: "memory-auto", value: "0"),
        .init(introducedIn: 153, scope: .global, key: "steam-launcher-swap", value: "1"),
        .init(introducedIn: 154, scope: .global, key: "env.MADEIRA_CS2_CRASH_DIAG", value: "0"),
    ]

    static func cs2Diagnostics(steamClientAppID: Int?) -> Bool {
        steamClientAppID == 730 && MadeiraConfig.get("env.MADEIRA_CS2_DIAG") == "1"
    }

    static func cs2DiagnosticFlags(steamClientAppID id: Int?) -> Int32 {
        guard id == 730 else { return 0 }
        return (cs2Diagnostics(steamClientAppID: id) ? 1 : 0)
            | (MadeiraConfig.get("env.MADEIRA_CS2_CRASH_DIAG") == "1" ? 2 : 0)
    }

    #if !os(iOS) // Historical standalone fixtures only; the app installs one complete document.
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

    #endif
    private static let runtimeDefaultsMarker = "# mdeck runtime defaults v1"
    private static let runtimeDefaults: [(String, String?)] = [
        ("pool", "1152"), ("vram-mb", nil), ("swap-mb", "4096"),
        ("env.MADEIRA_SWAP_COVERAGE", "classic"), ("donor-pool-mb", "6144"),
        ("swap-wow64", nil), ("inproc-sync", nil), ("env.MADEIRA_FASTSYNC", nil), ("eco", nil),
        // Older broad/1 MB settings must not silently change the 8 MB choice.
        ("swap-mode", nil), ("swap-min-mb", nil), ("swap-min-kb", nil), ("env.MADEIRA_SWAP_MIN_KB", nil),
    ]

    #if !os(iOS)
    @discardableResult
    static func installMdeckRuntimeDefaults(at destination: URL? = MadeiraConfig.url) -> Bool {
        guard let destination else { return false }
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

    #endif
    /// Build 109–130 safe CPU + FEX + DXMT GPU fast-path defaults seeded once into madeira.cfg.
    /// Keeps FEX TSO enabled by default (disabling TSO deadlocked Unity/Mono
    /// worker threads in device testing) and migrates any v1 `FEX_TSOENABLED = 0`
    /// line away once while leaving later manual edits untouched.
    private static let cpuDefaultsLegacyMarkers: Set<String> = [
        "# mdeck cpu defaults v1",
        "# mdeck cpu defaults v2",
        "# mdeck cpu defaults v3",
    ]
    private static let cpuDefaultsV1Marker = "# mdeck cpu defaults v1"
    private static let cpuDefaultsMarker = "# mdeck cpu defaults v4"
    private static let cpuDefaults: [(String, String)] = [
        ("env.MADEIRA_SRV_DIRECT", "2"),
        ("env.MADEIRA_CS_X64", "1"),
        ("env.MADEIRA_TLS_X64", "1"),
        ("env.DXMT_CLEAR_DISCARD_STORE", "1"),
        ("env.DXMT_DYN_KEEP", "256"),
        ("env.DXMT_WAIT_ON_ADDRESS", "1"),
        ("env.DXMT_RING_OVERSIZE_REUSE", "1"),
        ("env.DXMT_ZERO_BUFFER_POW2", "1"),
        ("env.MADEIRA_REG_CACHE", "1"),
    ]
    /// Build 130: FEX L1 hash / dual code segments / previous-code / x64 snapshot defaults
    /// seeded once into global madeira.cfg when the user has not explicitly set them, so
    /// direct-launched and customized game entries keep the same FEX acceleration as Steam.
    private static let cpuDefaultsSeedIfAbsent: [(String, String)] = [
        ("env.MADEIRA_FEX_L1_HASH", "1"),
        ("env.MADEIRA_FEX_DUAL_CODE_SEGMENTS", "1"),
        ("env.MADEIRA_FEX_DUAL_OWNER_MIGRATION", "1"),
        ("env.MADEIRA_FEX_PREVIOUS_CODE", "1"),
        ("env.MADEIRA_CTX_CPU_AREA", "2"),
    ]

    #if !os(iOS)
    @discardableResult
    static func installMdeckCpuDefaults(at destination: URL? = MadeiraConfig.url) -> Bool {
        guard let destination else { return false }
        let fm = FileManager.default
        do {
            let previous = fm.fileExists(atPath: destination.path)
                ? try String(contentsOf: destination, encoding: .utf8) : ""
            let rawLines = previous.components(separatedBy: .newlines)
            guard !rawLines.contains(cpuDefaultsMarker) else { return false }
            let upgradingFromV1 = rawLines.contains(cpuDefaultsV1Marker)
            let existingParsed = parse(previous)
            let keys = Set(cpuDefaults.map(\.0))
            var lines = rawLines.filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if cpuDefaultsLegacyMarkers.contains(trimmed) { return false }
                guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return true }
                let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
                let val = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if upgradingFromV1 && key == "env.FEX_TSOENABLED" && val == "0" { return false }
                return !keys.contains(key)
            }
            while lines.last == "" { lines.removeLast() }
            if !lines.isEmpty { lines.append("") }
            lines.append(cpuDefaultsMarker)
            for (key, value) in cpuDefaults { lines.append("\(key) = \(value)") }
            for (key, value) in cpuDefaultsSeedIfAbsent where existingParsed[key] == nil {
                lines.append("\(key) = \(value)")
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: destination, atomically: true, encoding: .utf8)
            invalidate()
            fputs("[cpu-defaults] installed v4: SRV_DIRECT=2 CS_X64=1 TLS_X64=1 DXMT GPU/dynkeep + REG_CACHE=1 + FEX L1/dual/prev/ctx\n", stderr)
            return true
        } catch {
            fputs("[cpu-defaults] could not update config: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    #endif
    /// Every switch that used to live in its own Documents/madeira-<key>.txt.
    static let legacyKeys = [
        "swap-mb", "swap-canary", "vram-mb", "pool", "totalphys", "inproc-sync", "wx",
        "mono-bridge", "ctx-frame", "tf-trace", "usd-time", "real-suspend", "mono-suspend",
        "arena", "arena-mb", "arena-test", "fexfail", "remote", "remote-batch", "d3d12",
        "apicensus", "shadow", "census", "wxprobe", "args", "valley-args",
        "jumbo-mb", "jumbo-keep-mb", "iat-noexec", "vmwatch", "no-local-read", "vsps-fill", "stdout", "console",
    ]

    static var documents: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }
    static var url: URL? { documents?.appendingPathComponent(fileName) }
    static var present: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func all() -> [String: String] { SettingsFile.shared.values("global") }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var profile = ""
        var steamBase = ""
        var graphicsProfileSources = [String: GraphicsProfileSource]()
    }
    private static let cache = Cache()
    private static func invalidate() { SettingsFile.shared.invalidate() }

    enum GraphicsProfileSource: Int32 {
        // Values match MadeiraGraphicsProfileSource in WineProcessBridge.h.
        case none, steamBase, game
    }

    static func graphicsProfileSource(_ key: String) -> GraphicsProfileSource {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.graphicsProfileSources[key] ?? .none
    }

    /// The key/value pairs of text in madeira.cfg's syntax, the last line winning.
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            let v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = v }
        }
        return out
    }

    static func get(_ key: String) -> String? { all()[key] }
    static func runtime(_ key: String) -> String? { gameValue(key) ?? get(key) }

    static func defaults(steam: String) -> String {
        var lines = ["# Madeira | key = value; last value wins. Global keys precede the first section.", runtimeDefaultsMarker]
        for (key, value) in runtimeDefaults { if let value { lines.append("\(key) = \(value)") } }
        lines.append(cpuDefaultsMarker)
        for (key, value) in cpuDefaults + cpuDefaultsSeedIfAbsent { lines.append("\(key) = \(value)") }
        for item in defaultAdditions where item.scope == .global { lines.append("\(item.key) = \(item.value)") }
        return PerformanceLogSettings.text(lines.joined(separator: "\n"), enabled: false)
            + "\n[steam]\n" + steam + "\n[entry]\n# JSON values, e.g. fpsMode = 1\n[ui]\n"
    }

    static func stage(profile: String = "", steam: String = "") {
        unsetenv("MADEIRA_CFG_GAME")
        cache.lock.lock(); defer { cache.lock.unlock() }
        cache.profile = profile; cache.steamBase = steam
        cache.graphicsProfileSources = [:]
    }

    static var gameURL: URL? {
        FileManager.default.temporaryDirectory.appendingPathComponent("madeira-\(ProcessInfo.processInfo.processIdentifier).cfg")
    }

    static func gameValue(_ key: String) -> String? {
        cache.lock.lock(); defer { cache.lock.unlock() }
        guard let p = getenv("MADEIRA_CFG_GAME") else {
            return parse(cache.profile)[key] ?? parse(cache.steamBase)[key]
        }
        guard let text = try? String(contentsOfFile: String(cString: p), encoding: .utf8) else { return nil }
        return parse(text)[key]
    }

    @discardableResult
    static func applyGame(_ text: String?) throws -> [String: String] {
        cache.lock.lock(); defer { cache.lock.unlock() }
        unsetenv("MADEIRA_CFG_GAME")
        defer { cache.profile = ""; cache.steamBase = "" }
        let game = parse(text ?? "").merging(parse(cache.profile)) { $1 }
        let steam = parse(cache.steamBase)
        let pairs = steam.merging(game) { $1 }
        cache.graphicsProfileSources = [:]
        guard let u = gameURL else { return [:] }
        if pairs.isEmpty { try? FileManager.default.removeItem(at: u); return [:] }
        let flat = pairs.keys.sorted().map { "\($0) = \(pairs[$0]!)\n" }.joined()
        try flat.write(to: u, atomically: true, encoding: .utf8)
        setenv("MADEIRA_CFG_GAME", u.path, 1)
        for key in pairs.keys { cache.graphicsProfileSources[key] = game[key] == nil ? .steamBase : .game }
        return pairs
    }

    static func bool(_ key: String, default dflt: Bool = false) -> Bool {
        guard let v = get(key) else { return dflt }
        return ["1", "on", "true", "yes"].contains(v)
    }

    @discardableResult
    static func set(_ key: String, _ value: String?) -> Bool {
        setMany([(key, value)], at: url)
    }

    /// Atomically set or remove multiple keys in madeira.cfg in a single write.
    /// Comments and unrelated lines are preserved; earlier occurrences of each
    /// updated key are removed and non-nil values are appended in order.
    @discardableResult
    static func setMany(_ updates: [(String, String?)], at destination: URL? = MadeiraConfig.url) -> Bool {
        guard let u = destination else { return false }
        let file = u == url ? SettingsFile.shared : SettingsFile(u)
        return file.update("global", updates)
    }

    /// An app-side switch spelled like the native ones: `env.NAME = value` in
    /// madeira.cfg, else the process environment, else `fallback`. Any value
    /// other than "0" means on.
    static func flag(_ name: String, fallback: Bool = true) -> Bool {
        if let v = all()["env." + name] { return v != "0" }
        return getenv(name).map { String(cString: $0) != "0" } ?? fallback
    }

}

/// A section is never handed to Wine directly. Repeated sections concatenate;
/// unknown lines survive an edit, including comments inside the edited section.
struct SettingsDocument {
    private var order = ["global"]
    private var sections = [String: [String]]()
    init(_ text: String) {
        var name = "global"
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                name = String(line.dropFirst().dropLast(line.hasSuffix("]") ? 1 : 0))
                if name == "global" { name = "reserved.global" }
                if !order.contains(name) { order.append(name) }
            } else { sections[name, default: []].append(raw) }
        }
    }
    func text(_ scope: String) -> String {
        guard let lines = sections[scope], !lines.isEmpty else { return "" }
        return lines.joined(separator: "\n") + "\n"
    }
    var serialized: String { order.map { ($0 == "global" ? "" : "[\($0)]\n") + text($0) }.joined() }
    mutating func replace(_ scope: String, _ text: String) throws {
        guard !text.contains("\0"), !text.split(whereSeparator: \.isNewline).contains(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("[")
        }) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        if !order.contains(scope) { order.append(scope) }
        sections[scope] = SettingsDocument(text).sections["global"]
    }
    mutating func update(_ scope: String, _ updates: [(String, String?)]) throws {
        let keys = Set(updates.map(\.0))
        guard keys.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("#") && !$0.contains("=") && !$0.contains(where: \.isNewline) }) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        var lines = (sections[scope] ?? []).filter { line in
            guard let eq = line.firstIndex(of: "=") else { return true }
            return !keys.contains(line[..<eq].trimmingCharacters(in: .whitespaces))
        }
        var seen = Set<String>()
        for (key, value) in updates.reversed().filter({ seen.insert($0.0).inserted }).reversed() {
            guard let value else { continue }
            guard !value.contains(where: \.isNewline) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
            lines.append("\(key) = \(value)")
        }
        try replace(scope, lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n")
    }
}

struct ConfigPreferences {
    static let standard = ConfigPreferences(scope: "ui")
    let scope: String
    static func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    func data(_ key: String) -> Data? { SettingsFile.shared.values(scope)[key].map { Data($0.utf8) } }
    static func decode(_ raw: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)) ?? raw
    }
    func object(forKey key: String) -> Any? {
        SettingsFile.shared.values(scope)[key].map(Self.decode)
    }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    func set(_ value: Any, forKey key: String) {
        if let raw = Self.json(value) { SettingsFile.shared.update(scope, [(key, raw)]) }
    }
    func removeObject(forKey key: String) { SettingsFile.shared.update(scope, [(key, nil)]) }
}

final class SettingsFile: @unchecked Sendable {
    static let shared = SettingsFile(MadeiraConfig.url!)
    static let changed = Notification.Name("MadeiraConfigChanged")
    private let url: URL
    private let lock = NSLock()
    private var cached = SettingsDocument("")
    private var parsed = [String: [String: String]]()
    private var stamp: String?
    private var blocked = false
    init(_ url: URL) { self.url = url }
    private var revision: String {
        var s = stat()
        guard stat(url.path, &s) == 0 else { return "" }
        #if os(Linux)
        let t = s.st_ctim
        #else
        let t = s.st_ctimespec
        #endif
        return "\(s.st_ino):\(t.tv_sec):\(t.tv_nsec):\(s.st_size)"
    }
    func invalidate() { lock.lock(); stamp = nil; lock.unlock() }
    private func refresh() {
        let rev = revision
        guard rev != stamp, !blocked else { return }
        cached = SettingsDocument((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        parsed.removeAll(); stamp = rev
    }
    func text(_ scope: String) -> String {
        lock.lock(); defer { lock.unlock() }; refresh(); return cached.text(scope)
    }
    func values(_ scope: String) -> [String: String] {
        lock.lock(); defer { lock.unlock() }; refresh()
        return parsedValues(scope)
    }
    // ConfigStorage observes writes and foreground invalidation. Share a single
    // revision check across the UI snapshot, keeping direct file readers fresh.
    func uiValues() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        if stamp == nil { refresh() }
        return parsedValues(ConfigPreferences.standard.scope)
    }
    private func parsedValues(_ scope: String) -> [String: String] {
        if let v = parsed[scope] { return v }
        let v = MadeiraConfig.parse(cached.text(scope)); parsed[scope] = v; return v
    }
    @discardableResult func update(_ scope: String, _ updates: [(String, String?)]) -> Bool {
        edit { try $0.update(scope, updates) }
    }
    @discardableResult func edit(_ body: (inout SettingsDocument) throws -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !blocked else { return false }
        do {
            let rev = revision
            let previous = rev.isEmpty ? "" : try String(contentsOf: url, encoding: .utf8)
            guard valid(previous) else { return false }
            var next = SettingsDocument(previous)
            try body(&next)
            let output = next.serialized
            guard revision == rev else { return false }
            if output == previous { return true }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try output.write(to: url, atomically: true, encoding: .utf8)
            stamp = nil
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
            return true
        } catch { fputs("[settings] write failed: \(error)\n", stderr); return false }
    }

    private func valid(_ text: String) -> Bool {
        !text.contains("\0") && text.split(whereSeparator: \.isNewline).allSatisfy { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            return !line.hasPrefix("[") || (line.hasSuffix("]") && line.count > 2 && line != "[global]")
        }
    }

    /// Keep all original bytes, including repeated headers, mixed line endings
    /// and a missing final newline. SettingsDocument.serialized normalizes them.
    private func adding(_ additions: [MadeiraConfig.DefaultAddition], to source: String) throws -> String {
        guard !additions.isEmpty else { return source }
        let newline = source.first(where: \.isNewline).map(String.init) ?? "\n"
        var scope = "global"
        var starts = [scope: source.startIndex]
        var occupied = [String: Set<String>]()
        for raw in source.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                scope = String(line.dropFirst().dropLast())
                starts[scope] = raw.endIndex == source.endIndex ? raw.endIndex : source.index(after: raw.endIndex)
                continue
            }
            // A commented assignment opts out too, even in a repeated section.
            if line.hasPrefix("#") { line = String(line.drop(while: { $0 == "#" || $0.isWhitespace })) }
            if let eq = line.firstIndex(of: "=") {
                occupied[scope, default: []].insert(line[..<eq].trimmingCharacters(in: .whitespaces))
            }
        }
        var batches = [String: String]()
        for item in additions {
            let name = item.scope.rawValue, key = item.key
            guard !key.isEmpty, !key.hasPrefix("#"), !key.hasPrefix("["), !key.contains("="),
                  key == key.trimmingCharacters(in: .whitespaces),
                  !key.contains(where: \.isNewline), !item.value.contains(where: \.isNewline)
            else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
            guard occupied[name, default: []].insert(key).inserted else { continue }
            batches[name, default: ""] += "\(key) = \(item.value)" + newline
        }
        guard !batches.isEmpty else { return source }
        var result = "", cursor = source.startIndex
        for (name, start) in starts.sorted(by: { $0.value < $1.value }) {
            guard let batch = batches.removeValue(forKey: name) else { continue }
            result += source[cursor..<start]
            if start == source.endIndex, !source.isEmpty, source.last?.isNewline != true { result += newline }
            result += batch
            cursor = start
        }
        result += source[cursor...]
        for name in batches.keys.sorted() {
            if !result.isEmpty, result.last?.isNewline != true { result += newline }
            result += "[\(name)]" + newline + batches[name]!
        }
        return result
    }

    /// Only the main app calls this, before constructing models. A missing
    /// build marker is never permission to regenerate an existing file.
    func install(build: String, support: URL, defaults: String, legacy: [String: Any],
                 additions: [MadeiraConfig.DefaultAddition] = MadeiraConfig.defaultAdditions) throws {
        lock.lock(); defer { stamp = nil; lock.unlock() }
        blocked = true
        let fm = FileManager.default, docs = url.deletingLastPathComponent()
        let marker = support.appendingPathComponent("settings-build")
        let through = support.appendingPathComponent("settings-defaults-through")
        let journal = support.appendingPathComponent("settings-pending")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        guard let current = Int(build.split(separator: "/").last ?? "") else { throw CocoaError(.fileReadCorruptFile) }
        let rev = revision
        var info = stat()
        let exists = lstat(url.path, &info) == 0
        if exists {
            guard info.st_mode & S_IFMT == S_IFREG, !rev.isEmpty else { throw CocoaError(.fileReadUnknown) }
        } else if errno != ENOENT || !rev.isEmpty { throw CocoaError(.fileReadUnknown) }
        let data = exists ? try Data(contentsOf: url) : Data(defaults.utf8)
        let bom = Data([0xef, 0xbb, 0xbf])
        let prefix = data.starts(with: bom) ? bom : Data()
        guard let source = String(bytes: data.dropFirst(prefix.count), encoding: .utf8), valid(source) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // 135–137 shared one baseline. Keep a high-water mark across
        // downgrades, including additions skipped because a user supplied them.
        let previous = try? String(contentsOf: marker, encoding: .utf8)
        let prior = previous?.split(separator: "/").last.flatMap { Int($0) } ?? 137
        var applied = max(137, prior)
        let savedThrough: String?
        do { savedThrough = try String(contentsOf: through, encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { savedThrough = nil }
        if let savedThrough {
            guard let saved = Int(savedThrough) else { throw CocoaError(.fileReadCorruptFile) }
            applied = max(applied, saved)
        }
        // Old "build:uuid" reset journals are inert. A new journal identifies
        // the staged inode, which survives rename even if marker writes fail.
        if exists, let pending = try? String(contentsOf: journal, encoding: .utf8) {
            let parts = pending.split(separator: ":")
            if parts.count == 3, parts[0] == "add", parts[1] == String(info.st_ino), let target = Int(parts[2]) {
                applied = max(applied, target)
            }
        }
        let due = additions.filter { $0.introducedIn > (exists ? applied : 137) && $0.introducedIn <= current }
        let output = try adding(due, to: source)
        if !exists || output != source {
            guard valid(output) else { throw CocoaError(.fileReadCorruptFile) }
            if exists { try backup(support: support, legacy: legacy) }
            let stage = support.appendingPathComponent(".madeira-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: stage) }
            try (prefix + Data(output.utf8)).write(to: stage, options: .withoutOverwriting)
            var staged = stat()
            guard stat(stage.path, &staged) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try "add:\(staged.st_ino):\(max(current, applied))".write(to: journal, atomically: true, encoding: .utf8)
            guard revision == rev else { throw CocoaError(.fileWriteUnknown) }
            #if canImport(Darwin)
            let flags = exists ? UInt32(0) : UInt32(RENAME_EXCL)
            guard renamex_np(stage.path, url.path, flags) == 0 else { throw CocoaError(.fileWriteUnknown) }
            #else
            if exists {
                guard rename(stage.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } else {
                // Exclusive creation also protects dangling links and files
                // created by another process after our absence check.
                try fm.linkItem(at: stage, to: url)
            }
            #endif
        }
        let high = String(max(current, applied))
        if savedThrough != high {
            try high.write(to: through, atomically: true, encoding: .utf8)
        }
        if previous != build { try build.write(to: marker, atomically: true, encoding: .utf8) }
        if (try? fm.attributesOfItem(atPath: journal.path)[.type] as? FileAttributeType) == .typeRegular {
            try fm.removeItem(at: journal)
        }
        blocked = false
    }

    private func backup(support: URL, legacy: [String: Any]) throws {
        let fm = FileManager.default, docs = url.deletingLastPathComponent()
        let dest = support.appendingPathComponent("SettingsBackups").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try fm.copyItem(at: url, to: dest.appendingPathComponent("madeira.cfg"))
        let names = ["madeira-input.json", "madeira-controls.json", "madeira-gesture-zones.json",
                     "madeira-library.json", "madeira-env.txt", "madeira-dxmt.txt"] + MadeiraConfig.legacyKeys.map { "madeira-\($0).txt" }
        let sources = names.map { docs.appendingPathComponent($0) } + [support.appendingPathComponent("GameConfigs")]
        for file in sources where fm.fileExists(atPath: file.path) {
            try fm.copyItem(at: file, to: dest.appendingPathComponent(file.lastPathComponent))
        }
        if !legacy.isEmpty {
            let data = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
            try data.write(to: dest.appendingPathComponent("preferences.plist"), options: .atomic)
        }
    }
}
