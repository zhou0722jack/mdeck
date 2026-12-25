//
//  LibraryPrefs.swift
//  Madeira
//
//  madeira-bcd: a game's own launch switches, kept by its Windows path (AVX,
//  Report an NVIDIA GPU, Wine's C++ runtime), which every launch of the game
//  exports (BCDLaunch, LibraryBCD.swift).
//

import Foundation

/// Per-title launch switches that are not command-line arguments, keyed by
/// the game's Windows path.
enum LibraryPrefs {
    private static let avxKey = "madeira.library.avx"
    private static let vcrtKey = "madeira.library.wineVCRT"
    private static let nvidiaKey = "madeira.library.nvidia"
    private static let olderNvidiaKey = "madeira.library.olderNvidia"
    private static let realSuspendKey = "madeira.library.realSuspend"
    private static let gpuCardKey = "madeira.library.gpuCard"
    private static let japaneseKey = "madeira.library.japanese"

    private static func prefs(_ path: String) -> ConfigPreferences {
        ConfigPreferences(scope: GameProfile(windowsPath: path).scope + ".compat")
    }

    private static func store<T>(_ value: T?, _ key: String, _ field: String) {
        if let value { prefs(field).set(value, forKey: key) }
        else { prefs(field).removeObject(forKey: key) }
    }

    private static func choice(_ key: String, _ path: String, _ steam: Bool) -> Bool? {
        if let value = prefs(path).object(forKey: key) as? Bool { return value }
        if steam, let value = prefs(SteamClient.settingsWindowsExecutable).object(forKey: key) as? Bool { return value }
        return ConfigPreferences(scope: "compat").object(forKey: key) as? Bool
    }

    static func avx(_ windowsPath: String, steam: Bool = false) -> Bool { choice(avxKey, windowsPath, steam) ?? false }
    static func setAVX(_ on: Bool, for windowsPath: String) { store(on, avxKey, windowsPath) }

    static func wineVCRT(_ windowsPath: String, steam: Bool = false) -> Bool { choice(vcrtKey, windowsPath, steam) ?? false }
    static func setWineVCRT(_ on: Bool, for windowsPath: String) { store(on, vcrtKey, windowsPath) }

    /// Explicit per-game choice (`nil` when unset, `true`/`false` when explicitly set).
    static func nvidiaExplicit(_ windowsPath: String) -> Bool? { prefs(windowsPath).object(forKey: nvidiaKey) as? Bool }
    static func nvidia(_ windowsPath: String) -> Bool { choice(nvidiaKey, windowsPath, false) ?? false }
    static func setNvidia(_ on: Bool, for windowsPath: String) { store(on, nvidiaKey, windowsPath) }

    /// "Older NVIDIA card (Direct3D 9)": D3D9 names a GeForce 7900 GS (D3D9Identity).
    static func olderNvidiaExplicit(_ windowsPath: String) -> Bool? { prefs(windowsPath).object(forKey: olderNvidiaKey) as? Bool }
    static func olderNvidia(_ windowsPath: String) -> Bool { choice(olderNvidiaKey, windowsPath, false) ?? false }
    static func setOlderNvidia(_ on: Bool, for windowsPath: String) { store(on, olderNvidiaKey, windowsPath) }

    /// "Japanese locale": Wine runs the game with a Japanese system locale (code page 932)
    /// and a Japanese font (MADEIRA_JAPANESE, WineProcessBridge.m madeira_japanese_prefix).
    static func japanese(_ windowsPath: String, steam: Bool = false) -> Bool { choice(japaneseKey, windowsPath, steam) ?? false }
    static func setJapanese(_ on: Bool, for windowsPath: String) { store(on, japaneseKey, windowsPath) }

    /// "Graphics card the game sees": a GPUCards id, nil for no choice.
    static func gpuCard(_ windowsPath: String) -> String? { prefs(windowsPath).string(forKey: gpuCardKey) }
    static func setGPUCard(_ id: String?, for windowsPath: String) { store(id.flatMap { $0.isEmpty ? nil : $0 }, gpuCardKey, windowsPath) }

    /// "Pause threads fully" (BCDLaunch.realSuspend): nil is Automatic, true On, false Off.
    static func realSuspend(_ windowsPath: String, steam: Bool = false) -> Bool? { choice(realSuspendKey, windowsPath, steam) }
    static func setRealSuspend(_ on: Bool?, for windowsPath: String) { store(on, realSuspendKey, windowsPath) }

    /// The switches a shared setup carries (GameSetupShare.swift), by name; a switch
    /// that is off or unset is left out.
    static func sharedSwitches(_ windowsPath: String) -> [String: Any] {
        var out: [String: Any] = [:]
        if avx(windowsPath) { out["avx"] = true }
        if wineVCRT(windowsPath) { out["wineVCRT"] = true }
        if nvidia(windowsPath) { out["nvidia"] = true }
        if olderNvidia(windowsPath) { out["olderNvidia"] = true }
        if japanese(windowsPath) { out["japanese"] = true }
        if let card = gpuCard(windowsPath) { out["gpuCard"] = card }
        if let suspend = realSuspend(windowsPath) { out["realSuspend"] = suspend }
        return out
    }

    /// A shared setup's switches replace the game's: one the setup leaves out is off.
    static func applySharedSwitches(_ switches: [String: Any], for windowsPath: String) {
        setAVX(switches["avx"] as? Bool ?? false, for: windowsPath)
        setWineVCRT(switches["wineVCRT"] as? Bool ?? false, for: windowsPath)
        setNvidia(switches["nvidia"] as? Bool ?? false, for: windowsPath)
        setOlderNvidia(switches["olderNvidia"] as? Bool ?? false, for: windowsPath)
        setJapanese(switches["japanese"] as? Bool ?? false, for: windowsPath)
        setGPUCard(switches["gpuCard"] as? String, for: windowsPath)
        setRealSuspend(switches["realSuspend"] as? Bool, for: windowsPath)
    }

    /// FNV-1a over a string: stable across launches, unlike String.hashValue.
    /// Names a game's config file (GameProfiles.swift) and fingerprints the
    /// recommended settings Madeira wrote (GameRecommendationsApply.swift).
    static func stableHash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}
