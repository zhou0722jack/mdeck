// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  (test-defaults) Cameron's rule 3, Dec 9 2026 (job T; replaces Dec 6 "every fix ON"): in INTERNAL TEST builds a risky
//  or game-specific fix is OFF and starts ON only for its games; only pure logging / inert features are ON for every
//  game. Public builds keep the normal defaults.
//
//  The public-ID IPA is a restamp of the SAME binary (bundle id only), so the choice keys off a build stamp, not the
//  code: Info.plist `MadeiraTestBuild` = 1 in the internal iPhone/iPad IPAs, 0 (or absent) in the public restamp
//  (build/tools/set-test-build-stamp.sh, like MadeiraSharedConfigsKey). Absent = public = nothing changes.
//
//  Which switches: catalog options with a `testDefault` (build/tools/gen-config-catalog.py OVERLAY, rendered into
//  ConfigCatalog.generated.swift). Only `env.NAME` options with MADEIRA_*/FEX_*/DXMT_* names, and only short plain
//  values (1, 3, stub, a byte count): no spaces, no quotes, at most 16 characters.
//
//  How: at app start, right after KillList.apply and before anything reads a switch, each one is put in the process
//  environment with setenv(NAME, value, overwrite = 0). That is the lowest priority there is:
//    - a line in madeira.cfg (`env.NAME = 0`) wins: such a name is skipped here, and the cfg export overwrites anyway;
//    - a line in a game's own config wins (exported with overwrite at launch);
//    - the team's kill list wins (it ran first and set "0"; overwrite = 0 keeps it);
//    - names the launch sets per game (WineProcessBridge per_launch) are never touched.
//  Per game: such an option has
//  testGames ("exe:re9.exe steam:311210"); it is not set at app start but at each launch (applyForGame, from
//  LibraryEntry.applyEnvironment): set for a matching game, removed again for the next game if this set it. A config
//  line, the game's own lines and the kill list still win.
//  Off: env.MADEIRA_TEST_DEFAULTS = 0 (madeira.cfg) makes a test build read the public defaults.
//  Logs: [test-defaults] ...

import Foundation

enum TestDefaults {
    /// Info.plist MadeiraTestBuild: 1 (string, number or bool) = internal test build. Anything else = public.
    static func isTestStamp(_ info: [String: Any]?) -> Bool {
        switch info?["MadeiraTestBuild"] {
        case let s as String: return s.trimmingCharacters(in: .whitespaces) == "1"
        case let n as NSNumber: return n.intValue == 1
        case let b as Bool: return b
        default: return false
        }
    }
    static let isTestBuild = isTestStamp(Bundle.main.infoDictionary)
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_TEST_DEFAULTS") }

    /// Names the launch exports per game and WineProcessBridge.m treats "already set" as the game's own choice
    /// (per_launch): a test default there would hide madeira.cfg's line. Never touched.
    static let perLaunch: Set<String> = ["MADEIRA_DESKTOP", "MADEIRA_FASTSYNC", "MADEIRA_FASTSYNC_SEM", "MADEIRA_CPU_COUNT",
        "DXMT_D9_ANISO_LIMIT", "FEX_X87REDUCEDPRECISION", "MADEIRA_VDCFG_PATH", "MADEIRA_DINPUT_PAD", "MADEIRA_FEX_AVX",
        "MADEIRA_FRAMEGEN", "DXMT_ENABLE_NVEXT", "DXMT_WSI_MONITOR_IDENTITY", "DXMT_WSI_MODE_TABLE",
        "MADEIRA_GPU_VENDOR", "MADEIRA_GPU_DEVICE", "MADEIRA_GPU_NAME"]
    /// Plumbing a test default must never flip (same idea as KillList.neverKill).
    static let never: Set<String> = ["MADEIRA_TEST_DEFAULTS", "MADEIRA_KILLLIST", "MADEIRA_ENV_LOCKED", "MADEIRA_CFG_GAME"]

    /// A name this may set: MADEIRA_/FEX_/DXMT_ then capitals, digits and underscores; not plumbing, not per launch.
    static func safeName(_ name: String) -> Bool {
        guard ["MADEIRA_", "FEX_", "DXMT_"].contains(where: { name.hasPrefix($0) }), name.count <= 70,
              !never.contains(name), !perLaunch.contains(name) else { return false }
        return name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    }

    /// A value this may set: 1-16 of A-Z a-z 0-9 . _ -
    static func safeValue(_ v: String) -> Bool {
        (1...16).contains(v.count) && v.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || ".-_".unicodeScalars.contains($0)
        }
    }

    /// (NAME, value) for every catalog option with a test default; perGame picks the per-game traces instead.
    static func wanted(_ options: [ConfigOption], perGame: Bool = false) -> [(name: String, value: String)] {
        options.compactMap { o in
            guard !o.testDefault.isEmpty, o.key.hasPrefix("env."), o.testGames.isEmpty != perGame else { return nil }
            let name = String(o.key.dropFirst(4))
            guard safeName(name), safeValue(o.testDefault) else { return nil }
            return (name, o.testDefault)
        }
    }

    /// Start of the app, after KillList.apply, before any switch is read. Writes to stderr (LogStore is not up yet).
    static func apply(isTest: Bool = isTestBuild, enabled: @autoclosure () -> Bool = enabled,
                      options: [ConfigOption] = ConfigCatalog.generated,
                      cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                      set: (String, String) -> Void = { setenv($0, $1, 0) }) {
        guard isTest else {
            applyPublicOff(cfgLine: cfgLine, set: set)
            say("[test-defaults] public build (MadeiraTestBuild is not 1): normal defaults; untested fixes off: "
                + publicOff.joined(separator: " "))
            return
        }
        guard enabled() else { say("[test-defaults] test build, but env.MADEIRA_TEST_DEFAULTS = 0: normal defaults"); return }
        var on: [String] = []
        for (name, value) in wanted(options) {
            // The player's line in madeira.cfg wins; leave the environment alone so native readers see only it.
            guard cfgLine("env." + name) == nil else { continue }
            set(name, value)
            on.append("\(name)=\(value)")
        }
        say("[test-defaults] test build: \(on.count) queued fix\(on.count == 1 ? "" : "es") ON unless a config line says otherwise: "
            + on.joined(separator: " "))
    }

    /// (208, 209) Fixes with no recorded device test, and switches added after build 184, start OFF in public builds. `env.NAME = 1` in madeira.cfg or in a
    /// game's own config turns one on. Internal test builds are unchanged.
    static let publicOff = ["MADEIRA_AARCH64_D3DCOMPILER", "MADEIRA_GETCTX_NULL", "MADEIRA_CS2_VOLATILE_STRIP",
                            "MADEIRA_PAGE_FRESH_ENTRY",
                            // (209) added after build 184
                            "MADEIRA_POINTER_PREMOVE",
                            "MADEIRA_QUEUE_KEEP_UPS",
                            "MADEIRA_ALLOW_ARM64_ENTRIES",
                            "MADEIRA_EXTERNAL_STAT_VALIDATE",
                            "MADEIRA_DOCK_GAME_ALIVE_GRACE",
                            "MADEIRA_DOCK_INSTALL_DIR_SAMEFILE"]
    static func applyPublicOff(cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                               set: (String, String) -> Void = { setenv($0, $1, 0) }) {
        for name in publicOff where cfgLine("env." + name) == nil { set(name, "0") }
    }

    // MARK: per-game traces (job L change)

    /// True when a testGames list ("exe:a.exe exe:b.exe steam:123") names this game: exe by file name, case-insensitive.
    static func matches(_ games: String, exe: String, steamAppID: Int?) -> Bool {
        let name = (exe as NSString).lastPathComponent.lowercased()
        for token in games.split(whereSeparator: { $0 == " " || $0 == "," }) {
            if token.hasPrefix("exe:"), !name.isEmpty, token.dropFirst(4).lowercased() == name { return true }
            if token.hasPrefix("steam:"), let id = steamAppID, Int(token.dropFirst(6)) == id { return true }
        }
        return false
    }

    /// Names applyForGame set for the current game (removed again before the next one).
    private static var setForGame = Set<String>()
    private static let gameLock = NSLock()

    /// At each launch (LibraryEntry.applyEnvironment, before the config export): turn this game's traces on, and take
    /// the previous game's back off. Never over a value this did not set (madeira.cfg, the kill list, a session's own).
    static func applyForGame(exe: String, steamAppID: Int?, isTest: Bool = isTestBuild, enabled: @autoclosure () -> Bool = enabled,
                             options: [ConfigOption] = ConfigCatalog.generated,
                             cfgLine: (String) -> String? = { MadeiraConfig.get($0) },
                             current: (String) -> String? = { getenv($0).map { String(cString: $0) } },
                             set: (String, String) -> Void = { setenv($0, $1, 1) }, unset: (String) -> Void = { unsetenv($0) }) {
        gameLock.lock(); defer { gameLock.unlock() }
        for name in setForGame { unset(name) }
        setForGame.removeAll()
        // A config line's env value from the last launch may have been taken back off: put the public off value back.
        if !isTest { applyPublicOff(cfgLine: cfgLine, set: { if current($0) == nil { set($0, $1) } }) }
        guard isTest, enabled() else { return }
        var on: [String] = []
        for o in options where !o.testGames.isEmpty {
            guard let w = wanted([o], perGame: true).first, matches(o.testGames, exe: exe, steamAppID: steamAppID),
                  cfgLine("env." + w.name) == nil, current(w.name) == nil else { continue }
            set(w.name, w.value)
            setForGame.insert(w.name)
            on.append("\(w.name)=\(w.value)")
        }
        if !on.isEmpty { say("[test-defaults] test build: for this game ON: " + on.joined(separator: " ")) }
    }

    // MARK: [fixes] startup line (job N, part B)

    /// `[fixes] build <N> stamp=<0|1>: <X> on, <Y> off; off: <list>` over the catalog's fix switches (the options with a
    /// test default). A per-game trace counts as on in a test build (it starts for its games) and is listed after.
    /// atLaunch: a game is starting, applyForGame has run, so a per-game switch counts only if it is really set.
    static func fixesLine(build: String, isTest: Bool, enabled: Bool, options: [ConfigOption],
                          cfgLine: (String) -> String?, current: (String) -> String?, atLaunch: Bool = false) -> String {
        var on = 0, off: [String] = [], perGame = 0
        for o in options where !o.testDefault.isEmpty && o.key.hasPrefix("env.") {
            let name = String(o.key.dropFirst(4))
            if let v = cfgLine(o.key) ?? current(name) {
                if ["", "0", "off", "no", "false"].contains(v.lowercased()) { off.append(name) } else { on += 1 }
            } else if !atLaunch && isTest && enabled && !o.testGames.isEmpty {
                perGame += 1; on += 1
            } else if !["", "0", "off", "no", "false"].contains(o.defaultValue.lowercased()) {
                on += 1
            } else {
                off.append(name)
            }
        }
        return "[fixes] build \(build) stamp=\(isTest ? 1 : 0): \(on) on, \(off.count) off; off: "
            + (off.isEmpty ? "none" : off.sorted().joined(separator: ", ")) + (perGame > 0 ? " (\(perGame) of the on are per-game traces)" : "")
    }

    /// Once at app start, after apply(): the build's fix switches as they stand.
    static func logFixes() {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        say(fixesLine(build: build, isTest: isTestBuild, enabled: enabled, options: ConfigCatalog.generated,
                      cfgLine: { MadeiraConfig.get($0) }, current: { getenv($0).map { String(cString: $0) } }))
    }

    /// In every game's log (the app-start line is written before the log file is open): the switches as this launch has
    /// them. gameLines = the game's own config, which wins over everything.
    static func logFixesForGame(_ gameLines: [String: String]) {
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        say(fixesLine(build: build, isTest: isTestBuild, enabled: enabled, options: ConfigCatalog.generated,
                                      cfgLine: { gameLines[$0] ?? MadeiraConfig.get($0) },
                                      current: { getenv($0).map { String(cString: $0) } }, atLaunch: true))
    }

    private static func say(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
}
