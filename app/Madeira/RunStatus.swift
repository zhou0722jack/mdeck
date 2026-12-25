// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI
import UIKit
import Combine

// "Does it run?": a status label per game and per device (iPhone / iPad), and the console
// look's Library as a grid of covers (Cameron's go, Nov 21 2026; mockups run-badge-grid).
//
//   env.MADEIRA_RUN_BADGE = 0       no status label, no corner marks, no "Why this rating"
//   env.MADEIRA_GRID_LIBRARY = 0    the Library is the rail and stage again (FluxLook.swift),
//                                   and the tab is called "Stores" again
//   env.MADEIRA_PRESS_TO_PLAY = 0   a tap on a cover picks it (a second tap opens its page),
//                                   Y is Search, X plays: the rail's buttons
//
// The ratings come from run-status.json, bundled with the app and written on the PC by
// scripts/make-run-status.py from our own records. Only proven results are in it; a game
// with none is "Not tested yet". Each tier has its own symbol and word, never colour alone
// (Apple rulebook 4.2). Apple's "badge" is the red count bubble, so the code calls this a
// status label.

// MARK: - Switches and settings

enum RunBadge {
    static let enabled = MadeiraConfig.flag("MADEIRA_RUN_BADGE")
    /// Settings › Appearance › Run marks on covers.
    static let marksKey = "madeiraRunMarks"
    /// Settings › Appearance › Run mark size: 0 small, 1 medium, 2 large.
    static let markSizeKey = "madeiraRunMarkSize"
    /// The game page should open "Why this rating" once it is up (a cover's context menu).
    static var autoWhy: UUID?
    /// The game page should open Get Help once it is up (a cover's context menu).
    static var autoHelp: UUID?

    /// (badge-after-stop) The rating comes from test runs, not from this device's last run, so right
    /// after a crash the pill still said "Runs well". A game that stopped by itself on its last run
    /// says "Stopped last time" until it runs well here again (a window showed, and no crash).
    /// env.MADEIRA_BADGE_AFTER_STOP = 0 always shows the rating.
    static let afterStopEnabled = MadeiraConfig.flag("MADEIRA_BADGE_AFTER_STOP")
    private static let stoppedKey = "madeiraLastRunStopped"

    /// From LogTrail's [game-end]: true when the run stopped by itself, false when it ran well,
    /// nil when it says nothing (the player quit before a window showed).
    static func lastRun(windowsPath: String?, stopped: Bool?) {
        guard afterStopEnabled, let windowsPath, !windowsPath.isEmpty, let stopped else { return }
        let key = windowsPath.lowercased()
        var map = UserDefaults.standard.dictionary(forKey: stoppedKey) as? [String: Double] ?? [:]
        if stopped { map[key] = Date().timeIntervalSince1970 } else { map[key] = nil }
        UserDefaults.standard.set(map, forKey: stoppedKey)
    }

    static func stoppedLastTime(_ entry: LibraryEntry) -> Bool {
        guard afterStopEnabled, !entry.windowsPath.isEmpty else { return false }
        let map = UserDefaults.standard.dictionary(forKey: stoppedKey) as? [String: Double] ?? [:]
        return map[entry.windowsPath.lowercased()] != nil
    }
}

enum RunTier: String, Codable, CaseIterable {
    case runsWell, runsWithFixes, runsWithProblems, startsOnly, doesntRun, notTested

    var word: String {
        switch self {
        case .runsWell: return L("Runs well")
        case .runsWithFixes: return L("Runs with fixes")
        case .runsWithProblems: return L("Runs with problems")
        case .startsOnly: return L("Starts only")
        case .doesntRun: return L("Doesn't run")
        case .notTested: return L("Not tested yet")
        }
    }
    var meaning: String {
        switch self {
        case .runsWell: return L("Worked when tested.")
        case .runsWithFixes: return L("Worked when tested, with fix lines (Known fix lines, below, says which Madeira adds and which you add by hand).")
        case .runsWithProblems: return L("Got in game when tested, but crashed, had slow parts or missing sound or video.")
        case .startsOnly: return L("Opened when tested, but stopped before you could really play.")
        case .doesntRun: return L("Did not open when tested.")
        case .notTested: return L("No proven result yet. Madeira never guesses a rating.")
        }
    }
    var symbol: String {
        switch self {
        case .runsWell: return "checkmark.circle.fill"
        case .runsWithFixes: return "wrench.and.screwdriver.fill"
        case .runsWithProblems: return "exclamationmark.triangle.fill"
        case .startsOnly: return "pause.circle.fill"
        case .doesntRun: return "xmark.octagon.fill"
        case .notTested: return "questionmark.circle.dashed"
        }
    }
    var color: Color {
        switch self {
        case .runsWell: return .green
        case .runsWithFixes: return .cyan
        case .runsWithProblems: return .yellow
        case .startsOnly: return .orange
        case .doesntRun: return .red
        case .notTested: return .gray
        }
    }
    static let retestSymbol = "arrow.triangle.2.circlepath"
}

// MARK: - Data (run-status.json)

struct RunStatusFile: Decodable {
    struct Result: Decodable {
        /// "iPhone", "iPad" or "unknown" (the record did not say).
        let device: String
        let tier: RunTier
        /// The build it was tested on ("0.2.78", "Wave 5", "build 67").
        let build: String
        let summary: String
        /// Where the proof is (a record and line), for the PC side; not shown.
        var source: String? = nil
    }
    struct Game: Decodable {
        /// "steam:<app id>", "exe:<file name, lower case>", "title:<title, lower case>".
        let keys: [String]
        let title: String
        let results: [Result]
        var lastGood: String? = nil
        var firstGood: String? = nil
        var retest: Bool? = nil
        /// With retest: the build its newest result is from. The words (and "latest", this app's
        /// own build) are put together at run time (RunStatusStore.retestReason).
        var retestBuild: String? = nil
        /// Fix lines the player adds to the game's own config by hand (Madeira does not add them).
        var handLines: [String]? = nil
        /// Sentry crash counts in words, when the generator had them.
        var sentry: String? = nil
        /// Get Help reports from all players in words, when the generator had them.
        var reports: String? = nil
    }
    let version: Int
    let generated: String
    let newestBuild: String
    let games: [Game]
}

/// The rating Madeira shows for one game on this device.
struct RunStatus {
    let tier: RunTier
    /// The result it comes from (nil: Not tested yet).
    let result: RunStatusFile.Result?
    let game: RunStatusFile.Game?
    /// The result is from the other kind of device (none for this one).
    let otherDevice: Bool
    var retest: Bool { tier != .notTested && game?.retest == true }

    static let notTested = RunStatus(tier: .notTested, result: nil, game: nil, otherDevice: false)
}

enum RunStatusStore {
    /// Read once, at first use. A missing or broken file: every game is Not tested yet.
    static let file: RunStatusFile? = {
        let bundled = bundledFile()
        // (remote-run-status) signed newer ratings from the Get Help server, when kept and not older (RemoteRunStatus.swift)
        return RemoteRunStatus.newerThan(bundled) ?? bundled
    }()

    private static func bundledFile() -> RunStatusFile? {
        guard let url = Bundle.main.url(forResource: "run-status", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            LogStore.shared.log("[run-badge] run-status.json missing: every game is Not tested yet")
            return nil
        }
        do {
            let file = try JSONDecoder().decode(RunStatusFile.self, from: data)
            LogStore.shared.log("[run-badge] \(file.games.count) games rated (data \(file.generated), newest build \(file.newestBuild))")
            return file
        } catch {
            LogStore.shared.log("[run-badge] run-status.json unreadable: \(error)")
            return nil
        }
    }

    private static let index: [String: RunStatusFile.Game] = {
        var map: [String: RunStatusFile.Game] = [:]
        for game in file?.games ?? [] { for key in game.keys { map[key.lowercased()] = game } }
        return map
    }()

    static var thisDevice: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// This app's own build, read at run time: "0.2.84" from the stamp "Madeira Nightly 0.2.84 · 11-22 00:30"
    /// (or "v0.2.0 (5)"); a stamp with no version number is shown as it is, without its time.
    static let runningBuild: String = {
        let stamp = BuildStamp.text
        if let range = stamp.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) { return String(stamp[range]) }
        return stamp.components(separatedBy: " · ").first ?? stamp
    }()

    /// Why Retest shows: the tested build from the data, "latest" from this app.
    static func retestReason(_ status: RunStatus) -> String {
        String(format: L("Tested on %@. Newer builds changed Wine or FEX, which every game uses (latest: %@). Retest suggested."),
               status.game?.retestBuild ?? status.result?.build ?? "?", runningBuild)
    }

    /// The fix lines behind a rating: how many Madeira's own list for the game adds
    /// (GameRecommendations.swift), and the lines the player adds by hand (run-status.json).
    static func fixLines(_ entry: LibraryEntry, _ status: RunStatus) -> (added: Int, byHand: [String]) {
        var added = 0
        // The standard list and the engine presets only carry the standard line: not a fix for this game.
        if let rec = GameRecommendations.recommendation(for: entry), rec.id != GameRecommendations.standard.id,
           !rec.id.hasPrefix("engine-") {
            added = rec.config.split(separator: "\n").filter {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return !line.isEmpty && !line.hasPrefix("#")
            }.count
        }
        return (added, status.game?.handLines ?? [])
    }

    /// The game's keys, most exact first: its Steam app id, its program's file name, its title.
    static func keys(_ entry: LibraryEntry) -> [String] {
        var keys: [String] = []
        // Only the Steam app the game is installed from: steamID is also set when "Find on Steam"
        // picked cover art for a game from another store.
        if let id = entry.steamAppID { keys.append("steam:\(id)") }
        let exe = (entry.relativePath as NSString).lastPathComponent.lowercased()
        if exe.hasSuffix(".exe") { keys.append("exe:" + exe) }
        // Titles only for games from outside Steam: a Steam copy is rated by its app id alone
        // (a title record is another store's copy, such as Satisfactory from Epic).
        if entry.steamAppID == nil {
            keys.append("title:" + entry.title.lowercased().trimmingCharacters(in: .whitespaces))
        }
        return keys
    }

    static func status(_ entry: LibraryEntry) -> RunStatus {
        guard RunBadge.enabled, entry.desktop != true,
              let game = keys(entry).lazy.compactMap({ index[$0] }).first else { return .notTested }
        // This device's newest result; else a result whose device was not recorded; else the other device's.
        if let mine = game.results.last(where: { $0.device == thisDevice }) {
            return RunStatus(tier: mine.tier, result: mine, game: game, otherDevice: false)
        }
        if let any = game.results.last(where: { $0.device == "unknown" }) {
            return RunStatus(tier: any.tier, result: any, game: game, otherDevice: false)
        }
        if let other = game.results.last {
            return RunStatus(tier: other.tier, result: other, game: game, otherDevice: true)
        }
        return .notTested
    }
}
