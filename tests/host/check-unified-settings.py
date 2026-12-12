#!/usr/bin/env python3
"""Build 135. Compile production Swift and C readers; no app or device needed."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
library = (app / 'Library.swift').read_text()
entry = library[library.index('struct LibraryEntry:'):library.index('    var gameConfigText:')]
entry = entry[:entry.index('    var settingsWindowsPath:')] + entry[entry.index('    var controlOpacity:'):]
entry += r'''
    var windowsPath: String { "C:\\" + relativePath.replacingOccurrences(of: "/", with: "\\") }
}
'''
entry += library[library.index('extension LibraryEntry {\n    static let settingFields'):library.index('/// Writes madeira-library.json')]
swift = r'''
import Foundation
typealias GestureZone = String
typealias TouchControl = String
typealias ControlAction = String
typealias PadAssistSettings = String
enum ResolutionChoices { static let defaultValue = "1280x720" }
enum SteamClient {
    static let settingsWindowsExecutable = "C:\\Steam.exe"
    static func owns(_ entry: LibraryEntry) -> Bool { entry.windowsPath == settingsWindowsExecutable }
}
''' + entry + r'''
let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let docs = root.appendingPathComponent("Documents"), support = root.appendingPathComponent("Support")
let cfg = docs.appendingPathComponent("madeira.cfg"), marker = support.appendingPathComponent("settings-build")
precondition(MadeiraConfig.url!.standardizedFileURL.path == cfg.path)
let store = SettingsFile.shared
let defaults = MadeiraConfig.defaults(steam: "env.MADEIRA_VRR = 2\n")
func install(_ build: String = "135", _ legacy: [String: Any] = [:]) throws {
    try store.install(build: build, support: support, defaults: defaults, legacy: legacy)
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
let preserved = ["madeira-input.json", "madeira-library.json", "game.sav", "madeira-pool.txt", "madeira-control-presets.json"]
for name in preserved { try write(name, docs.appendingPathComponent(name)) }
try write("blocked", backups)
do { try install(); fatalError("expected failed backup") } catch {}
precondition(read(cfg) == old && read(marker) == "134" && !MadeiraConfig.set("pool", "1"))
try fm.removeItem(at: backups)
try install("135", ["deck.theme":"old"])
let backup = try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).first!
precondition(read(backup.appendingPathComponent("madeira.cfg")) == old)
precondition(read(backup.appendingPathComponent("GameConfigs/old.cfg")) == old)
precondition(fm.fileExists(atPath: backup.appendingPathComponent("preferences.plist").path))
for name in preserved { precondition(read(docs.appendingPathComponent(name)) == name) }
precondition(MadeiraConfig.get("pool") == "1152" && MadeiraConfig.get("env.MADEIRA_VRR") == nil)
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
try write("[broken\npool = 77\n", cfg)
precondition(!MadeiraConfig.set("pool", "88") && read(cfg) == "[broken\npool = 77\n")
let pending = support.appendingPathComponent("settings-pending")
try write("136:test", pending); try write("# install 136:test\npool = 123\n", cfg)
try install("136"); precondition(read(marker) == "136" && MadeiraConfig.get("pool") == "123")
try Data([0xff,0xff]).write(to: cfg)
do { try install("136"); fatalError("expected corrupt input") } catch {}
precondition(!store.update("ui", [("bad", "1")]) && (try! Data(contentsOf: cfg)) == Data([0xff,0xff]))
try install("137"); precondition(MadeiraConfig.get("pool") == "1152")
try install("135/136")
precondition(store.update("ui", [("madeira.steam.cellID", "47"), ("madeira.steam.regionalPublicChunks", "false")]))
let previous = read(cfg)
try install("135/137")
let priorBackups = try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
precondition(priorBackups.contains { (try? String(contentsOf: $0.appendingPathComponent("madeira.cfg"), encoding: .utf8)) == previous })
precondition(read(marker) == "135/137" && store.values("ui")["madeira.steam.cellID"] == nil)
precondition(store.values("ui")["madeira.steam.regionalPublicChunks"] == nil)
for name in preserved { precondition(read(docs.appendingPathComponent(name)) == name) }
print("PASS 135/136 to 135/137 preserves old download settings in backup, resets ui and keeps library, controls and saves")
print("PASS install, backup failure/retry, recovery, corruption, metadata isolation, edits, concurrency, Steam, game sessions")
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
