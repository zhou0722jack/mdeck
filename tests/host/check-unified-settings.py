#!/usr/bin/env python3
"""Exercise the production installer and Swift/C readers in isolated directories."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
library = (app / 'Library.swift').read_text()
client = (app / 'SteamClient.swift').read_text()
lan = (app / 'SwiftSteam/Content/SteamLANPeer.swift').read_text()
architecture = client[client.index('    enum Architecture:'):client.index('    static let installerID')]
lan_setting = lan[lan.index('enum SteamLANSetting {'):lan.index('/// What a PC')]
launch = library[library.index('    private static var active = false', library.index('@MainActor enum DeckSteamNativeFrames')):
                 library.index('    static func pollCS2(')]
entry = library[library.index('struct LibraryEntry:'):library.index('    var gameConfigText:')]
entry = entry[:entry.index('    var settingsWindowsPath:')] + entry[entry.index('    var controlOpacity:'):]
# LibraryEntry's Linux routing also needs the production batch path and launch target.
entry += library[library.index('    var isBatch: Bool {'):library.index("    /// ml1163's launch options apply")]
entry += library[library.index('    var startsSteamGameDirectly: Bool {'):library.index('    var launchWindowsPath: String')]
entry += r'''
    var windowsPath: String { "C:\\" + relativePath.replacingOccurrences(of: "/", with: "\\") }
}
'''
entry += library[library.index('extension LibraryEntry {\n    static let settingFields'):library.index('/// Writes madeira-library.json')]
swift = r'''
import Foundation
enum ObeliskLinuxSession {
    static var gameUnavailable: String? = nil
    static var bundled = true
    static var gameRuntimeReady = false
}
typealias GestureZone = String
typealias TouchControl = String
typealias ControlAction = String
typealias PadAssistSettings = String
enum ResolutionChoices { static let defaultValue = "1280x720" }
enum SteamClient {
''' + architecture + r'''
    static let settingsWindowsExecutable = "C:\\Steam.exe"
    static func owns(_ entry: LibraryEntry) -> Bool { entry.windowsPath == settingsWindowsExecutable }
}
''' + entry + lan_setting + r'''
let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let docs = root.appendingPathComponent("Documents"), support = root.appendingPathComponent("Support")
let cfg = docs.appendingPathComponent("madeira.cfg"), marker = support.appendingPathComponent("settings-build")
precondition(MadeiraConfig.url!.standardizedFileURL.path == cfg.path)
let store = SettingsFile.shared
let defaults = MadeiraConfig.defaults(steam: "env.MADEIRA_VRR = 2\n")
func install(_ build: String = "135", _ legacy: [String: Any] = [:], _ additions: [MadeiraConfig.DefaultAddition] = MadeiraConfig.defaultAdditions) throws {
    try store.install(build: build, support: support, defaults: defaults, legacy: legacy, additions: additions)
}
func write(_ s: String, _ url: URL) throws { try s.write(to: url, atomically: true, encoding: .utf8) }
func read(_ url: URL) -> String { try! String(contentsOf: url, encoding: .utf8) }
let backups = support.appendingPathComponent("SettingsBackups")
try install("134")
precondition(!fm.fileExists(atPath: backups.path) && MadeiraConfig.get("pool") == "1152")
let old = "pool = 777\nenv.MADEIRA_VRR = 3\n"
try write(old, cfg)
let profiles = support.appendingPathComponent("GameConfigs")
try fm.createDirectory(at: profiles, withIntermediateDirectories: true)
try write(old, profiles.appendingPathComponent("old.cfg"))
let preserved = ["madeira-input.json", "madeira-library.json", "game.sav", "madeira-pool.txt", "madeira-control-presets.json", "login.dat"]
for name in preserved { try write(name, docs.appendingPathComponent(name)) }
try write("blocked", backups)
try install()
precondition(read(cfg) == old && read(marker) == "135" && read(backups) == "blocked")
try fm.removeItem(at: backups)
let preservedCfg = read(cfg)
try install("136", ["deck.theme":"old"])
precondition(read(cfg) == preservedCfg && !fm.fileExists(atPath: backups.path))
let addition = MadeiraConfig.DefaultAddition(introducedIn: 138, scope: .global, key: "new-key", value: "1")
try write("blocked", backups)
do { try install("138", [:], [addition]); fatalError("expected failed incremental backup") } catch {}
precondition(read(cfg) == preservedCfg && read(marker) == "136" && !MadeiraConfig.set("pool", "1"))
try fm.removeItem(at: backups)
try install("138", ["deck.theme": "old"], [addition])
let incrementalBackup = try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first!
precondition(read(incrementalBackup.appendingPathComponent("madeira.cfg")) == preservedCfg)
precondition(read(incrementalBackup.appendingPathComponent("GameConfigs/old.cfg")) == old)
precondition(fm.fileExists(atPath: incrementalBackup.appendingPathComponent("preferences.plist").path))
precondition(!fm.fileExists(atPath: incrementalBackup.appendingPathComponent("login.dat").path))
precondition(MadeiraConfig.get("new-key") == "1")
try install("138", [:], [addition]); precondition(MadeiraConfig.get("new-key") == "1")
for name in preserved { precondition(read(docs.appendingPathComponent(name)) == name) }
precondition(MadeiraConfig.get("pool") == "777" && MadeiraConfig.get("env.MADEIRA_VRR") == "3")
precondition(ConfigPreferences.standard.string(forKey: "deck.theme") == nil)
try write("# keep\r\nunknown = a=b=c\r\npool = 1\r\npool = 2\r\n[steam]\nenv.MADEIRA_VRR = 2\n[ui]\ndeck.theme = \"graphite\"\n", cfg)
let manual = read(cfg)
try install(); try install()
precondition(read(cfg) == manual && MadeiraConfig.get("pool") == "2")
precondition(ConfigPreferences.standard.string(forKey: "deck.theme") == "graphite")
ConfigPreferences.standard.set("warm", forKey: "deck.theme")
precondition(MadeiraConfig.set("pool", "3") && MadeiraConfig.get("unknown") == "a=b=c")
precondition(read(cfg).contains("# keep") && read(cfg).contains("deck.theme = \"warm\""))
DispatchQueue.concurrentPerform(iterations: 30) { i in precondition(store.update("ui", [("test.\(i)", "true")])) }
precondition(store.values("ui").count == 31)
store.update("steam", [("env.MADEIRA_FRAME_STATS", "1")])
precondition(SteamPerformancePreset.applySelection(level: .balanced, lowLatency: true, fps: 4))
precondition(store.values("steam.entry")["fpsMode"] == "4" && store.values("steam")["env.MADEIRA_FRAME_STATS"] == nil)
store.update("steam.entry", [("fpsMode", nil)])
let game = GameProfile(windowsPath: "C:\\x.exe")
LibraryPrefs.setAVX(true, for: SteamClient.settingsWindowsExecutable)
precondition(LibraryPrefs.avx(game.windowsPath, steam: true) && !LibraryPrefs.avx(game.windowsPath))
LibraryPrefs.setAVX(false, for: game.windowsPath)
precondition(!LibraryPrefs.avx(game.windowsPath, steam: true))
game.text = "env.MADEIRA_VRR = 0\nonlyA = yes\n"
precondition(!game.write("[ui]\nother = 1") && !game.write("bad=1", replacing: "stale"))
MadeiraConfig.stage(profile: game.text, steam: store.text("steam"))
let a = try MadeiraConfig.applyGame("x = a=b")
precondition(a["env.MADEIRA_VRR"] == "0" && MadeiraConfig.gameValue("x") == "a=b")
MadeiraConfig.stage(steam: store.text("steam"))
let b = try MadeiraConfig.applyGame(nil)
precondition(b["env.MADEIRA_VRR"] == "2" && MadeiraConfig.gameValue("onlyA") == nil)
_ = try MadeiraConfig.applyGame(nil)
precondition(getenv("MADEIRA_CFG_GAME") == nil)
let row: [String:Any] = ["id": UUID().uuidString, "relativePath":"x.exe", "bits":64, "title":"Title", "steamAppID":42, "fpsMode":4, "arguments":"OLD", "avx":true]
var linux = try LibraryEntry.fromMetadata(["id": UUID().uuidString, "relativePath":"Games/Foo/Play.exe",
                                            "bits":64, "title":"Linux fixture", "engine":"linux"])
precondition(linux.supportsLinux && linux.showsEngineChoice && linux.runsOnWineLinux)
for source in ["steam", "client", "gog", "itch", "desktop", "epic", "ea", "manual"] {
    var entry = linux
    switch source {
    case "steam": entry.steamAppID = 123
    case "client": entry.steamClientAppID = 123
    case "gog": entry.gogProductID = "42"
    case "itch": entry.itchGameID = 444
    case "desktop": entry.desktop = true
    case "epic": entry.epicAppName = "Sugar"
    case "ea": entry.eaOfferID = "test"
    default: break
    }
    let eligible = ["epic", "ea", "manual"].contains(source)
    precondition(entry.supportsLinux == eligible && entry.runsOnWineLinux == eligible)
    precondition(entry.showsEngineChoice == eligible)
    ObeliskLinuxSession.bundled = false
    ObeliskLinuxSession.gameUnavailable = "missing payload"
    precondition(!entry.runsOnWineLinux && entry.showsEngineChoice == eligible)
    entry.engine = nil
    precondition(!entry.showsEngineChoice && !entry.runsOnWineLinux)
    ObeliskLinuxSession.bundled = true
    ObeliskLinuxSession.gameUnavailable = nil
    precondition(!entry.runsOnWineLinux)
    ObeliskLinuxSession.gameRuntimeReady = true
    precondition(entry.runsOnWineLinux == (source == "epic"))
    if source == "epic" {
        precondition(entry.showsEngineChoice && entry.engine == nil && entry.effectiveEngine == "linux")
        entry.sessionEngine = entry.defaultEngine
        ObeliskLinuxSession.gameRuntimeReady = false
        precondition(entry.runsOnWineLinux)
        entry = try entry.saveSettings()
        precondition(entry.engine == nil && entry.sessionEngine == nil && !entry.runsOnWineLinux)
        ObeliskLinuxSession.gameRuntimeReady = true
        entry.engine = "ios"
        entry = try entry.saveSettings()
        precondition(entry.engine == "ios" && !entry.runsOnWineLinux)
        entry.engine = nil
        entry.epicAppName = "Other"
        precondition(!entry.runsOnWineLinux)
        entry.epicAppName = "Sugar"
        precondition(MadeiraConfig.set("env.MADEIRA_LINUX_DEFAULT", "0"))
        precondition(!entry.runsOnWineLinux)
        entry.engine = "linux"
        precondition(entry.runsOnWineLinux)
        precondition(MadeiraConfig.set("env.MADEIRA_LINUX_DEFAULT", nil))
    }
    ObeliskLinuxSession.gameRuntimeReady = false
}
precondition(linux.wineLinuxCustomFolderAndProgram?.folder == "Games/Foo")
precondition(linux.wineLinuxCustomFolderAndProgram?.program == "Play.exe")
var invalid = linux
invalid.relativePath = "Games/../Play.exe"
precondition(invalid.wineLinuxCustomFolderAndProgram == nil)
print("PASS Wine Linux origin, selection, missing payload and custom folder")
linux.graphicsPreset = "faster"
linux = try linux.saveSettings()
precondition(linux.graphicsPreset == "faster" && linux.engine == "linux")
ObeliskLinuxSession.gameUnavailable = "unsupported"
precondition(!linux.runsOnWineLinux && linux.showsEngineChoice)
ObeliskLinuxSession.gameUnavailable = nil
linux.relativePath = "Games/Foo/Start.cmd"
precondition(!linux.supportsLinux && !linux.runsOnWineLinux)
var e = try LibraryEntry.fromMetadata(row)
precondition(e.fpsMode == 1 && e.arguments.isEmpty && e.avx == nil && e.title == "Title")
store.update("entry", [("fpsMode", "3"), ("performance", "true")])
store.update("steam.entry", [("fpsMode", "2"), ("frameGeneration", "true")])
store.update("steam.42.entry", [("frameGeneration", "false"), ("vrrMode", "\"off\"")])
e = try e.reloaded(); precondition(e.fpsMode == 2 && e.frameGeneration == true && e.performance)
e.steamUseGlobalSettings = false; e = try e.saveSettings()
precondition(e.frameGeneration == false && e.vrrMode == "off" && e.fpsMode == 2)
store.update("steam.42.entry", [("fpsMode", "4")])
e.arguments = "--x=a=b"; e = try e.saveSettings()
precondition(e.fpsMode == 4 && e.arguments == "--x=a=b")
e.steamUseGlobalSettings = true; e = try e.saveSettings()
precondition(e.frameGeneration == true && e.fpsMode == 2)
e.overlayFields = ["fps"]; e.controls = ["inherited"]
e.settingsBase = try e.fields()
e.performance = false
_ = try e.saveSettings()
precondition(store.values("steam.42.entry")["controls"] == nil && store.values("steam.42.entry")["overlayFields"] == nil)
let through = support.appendingPathComponent("settings-defaults-through")
let pending = support.appendingPathComponent("settings-pending")
func inode() -> UInt64 { (try! fm.attributesOfItem(atPath: cfg.path)[.systemFileNumber] as! NSNumber).uint64Value }
func bytes() -> Data { try! Data(contentsOf: cfg) }
func backupCount() -> Int { try! fm.contentsOfDirectory(atPath: backups.path).count }
precondition(store.update("ui", [("mdeck.steam.architecture", "\"64\""), ("madeira.steam.cellID", "47"),
    ("madeira.steam.regionalPublicChunks", "false"), ("madeira.steam.contentMode", "ordinary"),
    ("madeira.steam.mainlandAllowHTTPToken", "false"), ("madeira.steam.concurrentChunks", "1"), ("madeira.steam.lanPeerHost", "\"pc\"")]))
let original = bytes(), originalID = inode(), originalCount = backupCount()
try write("135/137", marker)
try write("137", through)
try install("138")
try install("138")
precondition(bytes() == original && inode() == originalID && backupCount() == originalCount)
precondition(read(through) == "138" && SteamClient.architecture == .x64 && store.values("ui")["madeira.steam.cellID"] == "47")
print("PASS direct 137 to 138 and repeated 138 preserve manual file, inode, backups and preferences")
try install("139"); try install("139")
precondition(read(through) == "139" && bytes() == original && inode() == originalID && backupCount() == originalCount)
precondition(store.values("ui")["madeira.steam.concurrentChunks"] == "1" && SteamClient.architecture == .x64)
print("PASS 138 to 139 and repeated 139 preserve Shanghai, old concurrency, LAN, Win64 and game settings byte for byte")
try install("140"); try install("140")
precondition(read(through) == "140" && bytes() == original && inode() == originalID && backupCount() == originalCount)
precondition(store.values("ui")["madeira.steam.concurrentChunks"] == "1" && SteamClient.architecture == .x64)
print("PASS 139 to 140 and repeated 140 preserve Shanghai, old concurrency, LAN, Win64 and game settings byte for byte")
try install("141"); try install("141")
precondition(read(through) == "141" && bytes() == original && inode() == originalID && backupCount() == originalCount)
precondition(store.values("ui")["madeira.steam.cellID"] == "47" && SteamClient.architecture == .x64)
print("PASS 140 to 141 and repeated 141 preserve Shanghai, old concurrency, LAN, Win64 and game settings byte for byte")
try install("142"); try install("142")
precondition(read(through) == "142" && bytes() == original && inode() == originalID && backupCount() == originalCount)
precondition(store.values("ui")["madeira.steam.cellID"] == "47" && SteamClient.architecture == .x64)
print("PASS 141 to 142 and repeated 142 preserve Shanghai, old concurrency, LAN, Win64 and game settings byte for byte")
for version in 143...149 {
    try install(String(version)); try install(String(version))
    precondition(read(through) == String(version) && bytes() == original && inode() == originalID && backupCount() == originalCount)
    precondition(store.values("ui")["madeira.steam.cellID"] == "47" && SteamClient.architecture == .x64)
    precondition(store.values("ui")["madeira.steam.mainlandAllowHTTPToken"] == "false" &&
                 store.values("ui")["madeira.steam.contentMode"] == "ordinary")
}
print("PASS 142 through 149 including 148 to 149 and repeated 149 preserve configuration bytes, inode, backups, manual region and HTTP policy")
for prior in ["135", "135/135", "135/136", "135/137", "137", "invalid", ""] {
    try fm.removeItem(at: through)
    if prior.isEmpty { try fm.removeItem(at: marker) } else { try write(prior, marker) }
    try write("135/137:stale", pending)
    try install("137"); try install("137"); try install("136"); try install("138")
    precondition(SteamClient.architecture == .x64 && SteamLANSetting.enabled)
    precondition(store.values("ui")["madeira.steam.cellID"] == "47" && store.values("ui")["madeira.steam.regionalPublicChunks"] == "false")
    precondition(game.values["onlyA"] == "yes" && !LibraryPrefs.avx(game.windowsPath, steam: true))
    precondition(store.values("steam.42.entry")["arguments"] == "\"--x=a=b\"" && (try! e.reloaded()).fpsMode == 2)
    precondition(!fm.fileExists(atPath: pending.path) && bytes() == original && inode() == originalID && backupCount() == originalCount)
}
print("PASS 135–137 without new metadata, missing/stale markers, upgrade, downgrade, Win64, Shanghai, LAN, game inheritance, no rewrite")

let delta: [MadeiraConfig.DefaultAddition] = [
    .init(introducedIn: 138, scope: .global, key: "fresh", value: "on"),
    .init(introducedIn: 138, scope: .global, key: "manual", value: "default"),
    .init(introducedIn: 138, scope: .global, key: "comment", value: "default"),
    .init(introducedIn: 139, scope: .steam, key: "fresh", value: "steam"),
    .init(introducedIn: 139, scope: .steam, key: "manual", value: "default"),
    .init(introducedIn: 139, scope: .ui, key: "manual", value: "true"),
    .init(introducedIn: 139, scope: .ui, key: "newUI", value: "false"),
    .init(introducedIn: 140, scope: .entry, key: "newEntry", value: "42"),
]
let first = "pool = 777\r\n# swap-mb = 4096\r\n#comment=1\r\nmanual=\r\nunknown = a=b=c\n"
let middle = "  [steam]  \r\nmanual=1\n[game.123]\nfresh=custom\n[steam]\r\n"
let last = "manual=0\r\n[ui]\n"
let tail = "manual = false\n[steam.42.entry]\narguments = \"a=b\""
let bom = "\u{feff}"
try Data((bom + first + middle + last + tail).utf8).write(to: cfg)
try fm.removeItem(at: through); try fm.removeItem(at: marker)
try install("139", [:], delta)
let merged = bom + "fresh = on\r\n" + first + middle + "fresh = steam\r\n" + last + "newUI = false\r\n" + tail
precondition(bytes() == Data(merged.utf8) && backupCount() == originalCount + 1)
precondition(MadeiraConfig.get("manual") == "" && MadeiraConfig.get("fresh") == "on")
precondition(store.values("steam")["manual"] == "0" && store.values("steam")["fresh"] == "steam")
precondition(store.values("game.123")["fresh"] == "custom" && store.values("steam.42.entry").count == 1)
let mergedID = inode()
try install("139", [:], delta)
precondition(inode() == mergedID && bytes() == Data(merged.utf8))
// A genuinely new key already supplied by the user is consumed without a write.
try write("137", through); try write("135/137", marker)
try write("blocked", pending)
try install("139", [:], delta)
precondition(inode() == mergedID && backupCount() == originalCount + 1 && read(through) == "139")
try write("[steam]\r\n# fresh = steam\r\n[ui]", cfg)
try fm.removeItem(at: marker)
try install("137", [:], delta); try install("140", [:], delta)
precondition(read(cfg) == "[steam]\r\n# fresh = steam\r\n[ui]\r\n[entry]\r\nnewEntry = 42\r\n")
precondition(MadeiraConfig.get("fresh") == nil && store.values("ui")["newUI"] == nil)
print("PASS skipped builds, repeated sections, empty, commented and disabled values, BOM, CRLF, missing final newline, deleted keys stay absent")

// Simulate crashes before and after the atomic replacement.
try write("[ui]", cfg)
try write("138", through); try write("135/138", marker)
try write("add:0:139", pending)
try install("139", [:], delta)
precondition(store.values("ui")["newUI"] == "false" && store.values("steam")["fresh"] == "steam")
try write("138", through); try write("135/138", marker)
try write("add:\(inode()):139", pending)
let committed = inode()
try Data("[ui]\n# edited\n".utf8).write(to: cfg)
precondition(inode() == committed)
try install("139", [:], delta)
precondition(inode() == committed && read(cfg) == "[ui]\n# edited\n" && read(through) == "139")
// Force an actual marker write failure after rename, then restart and finish.
try fm.removeItem(at: marker)
try fm.createDirectory(at: marker, withIntermediateDirectories: false)
do { try install("140", [:], delta); fatalError("expected marker failure") } catch {}
let renamed = inode(), savedCount = backupCount()
precondition(read(pending) == "add:\(renamed):140" && read(cfg).hasSuffix("[entry]\nnewEntry = 42\n"))
precondition(!store.update("ui", [("bad", "1")]))
try fm.removeItem(at: marker)
try install("140", [:], delta)
precondition(inode() == renamed && backupCount() == savedCount && !fm.fileExists(atPath: pending.path))
try write("135/137:old", pending); try write("# install 135/137:old\npool = 123\n", cfg)
try install("137")
precondition(read(cfg) == "# install 135/137:old\npool = 123\n" && !fm.fileExists(atPath: pending.path))
try write("", cfg)
let emptyID = inode()
try install("139")
precondition(inode() == emptyID && bytes().isEmpty)
try write("[broken\npool = 77\n", cfg)
precondition(!MadeiraConfig.set("pool", "88") && read(cfg) == "[broken\npool = 77\n")
try write("135:old", pending)
do { try install("136"); fatalError("expected corrupt input") } catch {}
precondition(read(cfg) == "[broken\npool = 77\n")
try Data([0xff,0xff]).write(to: cfg)
do { try install("136"); fatalError("expected corrupt input") } catch {}
precondition(!store.update("ui", [("bad", "1")]) && (try! Data(contentsOf: cfg)) == Data([0xff,0xff]))
do { try install("141", [:], delta); fatalError("corrupt upgrade") } catch {}
precondition(bytes() == Data([0xff,0xff]) && read(through) == "140")
try fm.removeItem(at: cfg)
try fm.createSymbolicLink(at: cfg, withDestinationURL: docs.appendingPathComponent("missing"))
do { try install("140"); fatalError("dangling link was replaced") } catch {}
try fm.removeItem(at: cfg)
try install("139", ["deck.theme":"old"], delta)
precondition(MadeiraConfig.get("pool") == "1152" && MadeiraConfig.get("fresh") == "on")
precondition(store.values("steam")["fresh"] == "steam" && store.values("entry")["newEntry"] == nil)
precondition(SteamClient.architecture == .x86 && game.text.isEmpty && store.values("ui")["deck.theme"] == nil)
precondition(read(profiles.appendingPathComponent("old.cfg")) == old)
for name in preserved { precondition(read(docs.appendingPathComponent(name)) == name) }
print("PASS explicit file removal regenerates current defaults, legacy sources inactive, login/library/controls/saves preserved")
let diag = "env.MADEIRA_CS2_DIAG"
var bridgeCall = (-1, -1)
func winios_window_census_enable(_ on: Int) {}
func winios_cs2_begin(_ active: Int, _ diagnostics: Int32) { bridgeCall = (active, Int(diagnostics)) }
enum NativeFrames {
''' + launch + r'''
}
func enabled(_ id: Int? = 730) -> Bool {
    bridgeCall = (-1, -1)
    NativeFrames.begin(appID: id, request: UUID())
    precondition(bridgeCall.0 == (id == 730 ? 1 : 0) && [0, 1].contains(bridgeCall.1))
    return bridgeCall.1 == 1
}
precondition(MadeiraConfig.parse(defaults)[diag] == "0" && !enabled())
let other = "# keep\r\npool = 999\r\n[steam]\r\n\(diag) = 1\r\n[ui]\r\n# end"
for line in ["", "# \(diag) = 1\r\n", "\(diag) = 1\r\n", "\(diag) = 0\r\n", "\(diag) = true\r\n", "\(diag) = \r\n"] {
    try write("150", through)
    try write("150", marker)
    try write(line + other, cfg)
    try install("150")
    precondition(read(cfg) == line + other)
    setenv("MADEIRA_CS2_DIAG", "1", 1)
    MadeiraConfig.stage(profile: "\(diag) = 1")
    precondition(enabled() == (line == "\(diag) = 1\r\n") && !enabled(nil) && !enabled(570))
    try install("151")
    let expected = (line.isEmpty ? "\(diag) = 0\r\n" : line) + other
    precondition(read(cfg) == expected && enabled() == (line == "\(diag) = 1\r\n"))
    try install("150"); try install("151")
    precondition(read(cfg) == expected)
}
try write(other, cfg)
try install("150"); try install("151")
precondition(read(cfg) == other && !enabled())
try fm.removeItem(at: cfg)
try install("151")
precondition(read(cfg) == defaults && defaults.components(separatedBy: diag).count == 2 && !enabled())
precondition(MadeiraConfig.set(diag, "1") && enabled() && !enabled(731))
precondition(MadeiraConfig.set(diag, "0") && !enabled())
print("PASS CS2 global 0/1 only, client 730, clean install, 150/151 upgrade and rollback")
let crash = "env.MADEIRA_CS2_CRASH_DIAG"
precondition(MadeiraConfig.parse(defaults)[crash] == "0" && defaults.components(separatedBy: crash).count == 2)
setenv("MADEIRA_CS2_CRASH_DIAG", "1", 1)
MadeiraConfig.stage(profile: "\(crash) = 1")
for line in ["", "# \(crash) = 1\r\n", "\(crash) = 1\r\n", "\(crash) = 0\r\n", "\(crash) = true\r\n", "\(crash) = \r\n"] {
    let tail = "\(diag) = 0\r\n[game.730]\r\n\(crash) = 1\r\n"
    try write("153", through); try write("153", marker); try write(line + tail, cfg)
    try install("153")
    precondition(read(cfg) == line + tail)
    try install("154")
    let expected = (line.isEmpty ? "\(crash) = 0\r\n" : line) + tail
    precondition(read(cfg) == expected)
    try install("153"); try install("154")
    precondition(read(cfg) == expected)
    for id in [nil, 570, 730] as [Int?] {
        NativeFrames.begin(appID: id, request: UUID())
        precondition(bridgeCall.1 == (id == 730 && line == "\(crash) = 1\r\n" ? 2 : 0))
    }
}
precondition(MadeiraConfig.set(crash, "1") && MadeiraConfig.set(diag, "1"))
NativeFrames.begin(appID: 730, request: UUID())
precondition(bridgeCall.1 == 3)
print("PASS independent 730 crash switch and 153/154 migration")
print("PASS install, pending recovery, corruption protection, metadata isolation, edits, concurrency, Steam, game sessions")
'''
c = r'''
#include <assert.h>
#include "build/madeira_cfg.h"
int main(void) {
    char out[128];
    assert(madeira_cfg_get("pool",out,sizeof out) && !strcmp(out,"99"));
    assert(!madeira_cfg_get("private",out,sizeof out));
    assert(madeira_cfg_get("env.TEST",out,sizeof out) && !strcmp(out,"a=b=c"));
    setenv("MADEIRA_CFG_GAME","game.cfg",1);
    assert(madeira_cfg_get("pool",out,sizeof out) && !strcmp(out,"0"));
    unsetenv("MADEIRA_CFG_GAME");
    assert(madeira_cfg_int("pool",-1)==99);
    remove("madeira.cfg");
    assert(!madeira_cfg_get("pool",out,sizeof out));
    puts("PASS native BOM, CRLF, >64 KiB, section barrier, game override, no legacy fallback");
}
'''
with tempfile.TemporaryDirectory(prefix='mdeck135-') as tmp:
    d = Path(tmp).resolve()
    env = dict(os.environ, HOME=str(d), CFFIXED_USER_HOME=str(d), TMPDIR=str(d), MADEIRA_DOCS_DIR=str(d))
    env.pop('MADEIRA_CFG_GAME', None)
    (d/'main.swift').write_text(swift)
    cfg_source = (app/'MadeiraConfig.swift').read_text().replace(
        'FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first',
        'URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("Documents")')
    (d/'MadeiraConfig.swift').write_text(cfg_source)
    subprocess.run(['swiftc', d/'MadeiraConfig.swift', app/'GameProfiles.swift', app/'LibraryPrefs.swift', d/'main.swift', '-o', d/'test'], check=True)
    subprocess.run([d/'test', d], cwd=d, env=env, check=True)
    (d/'test.c').write_text(c)
    (d/'madeira.cfg').write_text('\ufeffpool=1\r\n#' + 'x'*80000 + '\r\npool = 99\nenv.TEST = a=b=c\n[steam]\npool = 2\nprivate=1\n')
    (d/'game.cfg').write_text('pool=0\n')
    (d/'madeira-pool.txt').write_text('999')
    subprocess.run(['cc', '-I', root, d/'test.c', '-o', d/'ctest'], check=True)
    subprocess.run([d/'ctest'], cwd=d, env=env, check=True)
