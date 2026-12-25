#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"Check the game settings handoff, then run production Swift against an isolated Wine prefix."
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--require-swift", action="store_true")
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"


def source(name):
    return (app / (name + ".swift")).read_text(encoding="utf-8")


def ordered(text, *steps):
    start = 0
    for step in steps:
        start = text.index(step, start) + len(step)


project = (app.parent / "Madeira.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
assert project.count("/* GamePrefixSettings.swift in Sources */") == 2
view = source("ContentView")
ordered(view, "private func startLibraryEntry(", "try entry.validate()", "BCDLaunch.applyLibrary(entry)",
        "runWineFullSequence(profile: entry)")
ordered(source("SteamClient"), "let customized = gameProfile?.steamUseGlobalSettings == false",
        "entry.steamSettingsPath = customized?.windowsPath ?? settingsWindowsExecutable")
ordered(source("LibraryBCD"), "static func applyLibrary(", "let path = entry.settingsWindowsPath",
        "GameProfile(windowsPath: path)", 'MadeiraConfig.stage(profile: profile.text, steam: SettingsFile.shared.text("steam"))')
ordered(view, "private func startDock(", "let dockEntry = profile ?? library.steamEntry(game)",
        "let dockConfig = GameProfile(windowsPath: dockEntry.settingsWindowsPath).text",
        "DockInstallers.prepare(", "gameConfig: dockConfig", "if DockInstallers.installsOnly",
        "DockGameSession.decide(", "gameConfig: dockConfig", "runWineFullSequence(profile: profile, dockConfig: dockConfig)")
ordered(view, "private func runWineFullSequence(", "deferLaunchUntilProbeFinishes(",
        "runWineFullSequence(profile: profile, dockConfig: dockConfig)", "deferWindowsLaunch(",
        "runWineFullSequence(profile: profile, dockConfig: dockConfig)",
        "MadeiraConfig.stage(profile: dockConfig", "profile.applyEnvironment()",
        "MadeiraConfig.applyGame(nil)", "DockInstallers.applyInstallSessionConfig()", "self.startWineserver()",
        "private func startWineserver()", "wineserver_is_running() == 0", "GamePrefixSettings.prepare(",
        "wineserver_start(winePrefixPath)")
assert "if LibraryEntry.epicAntiCheatOffProgram[app] != nil, !entry.runsOnWineLinux" in source("EpicGames")
assert 'entry.engine = $0 == "auto" ? nil : $0' in source("Library")
assert 'ObeliskLinuxSession.gameRuntimeReady' in source("Library")
assert '"sessionEngine"' in source("GameSetupShare")
ordered(view, "private func launchPreparedLibraryEntry(", "entry.sessionEngine = entry.defaultEngine",
        "if entry.runsOnWineLinux", "startWineLinuxEntry(target)")
strings = json.loads((app / "Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
generator = (root / "build/tools/gen-config-catalog.py").read_text(encoding="utf-8")
for key in ["MADEIRA_LINUX_DEFAULT", "MADEIRA_ROCKSTAR_PIPE_TIMEOUT"]:
    row = generator.split('"env.' + key + '": {', 1)[1].split("}", 1)[0]
    for field in ["title", "note"]:
        english = re.search('"' + field + '": "([^"]+)"', row).group(1)
        assert strings[english]["localizations"]["zh-Hans"]["stringUnit"]["value"] != english
print("PASS: library and Dock handoff, Steam shared settings, Epic engine selection and translations")

seed = re.search(r"env\.MADEIRA_UE_INI_SEED = (Subnautica2:[^\n]+)", source("GameRecommendations")).group(1)
installers = source("DockInstallers")
registry = installers.split("// MARK: - Planning, the batch and its results", 1)[0]
# Registry string entries expand %INSTALLDIR% through the same code as a Dock install.
start = installers.index("    static func expand(", installers.index("enum DockInstallScripts {"))
registry += "\nenum DockInstallScripts {\n" + installers[start:installers.index("\n    }", start) + 6] + "\n}\n"
ini = source("GameIniFiles")
ini = ini[ini.index("struct IniDocument:"):ini.index("enum GameIniFiles {")]
fixture = r'''import Foundation
enum MadeiraConfig {
    static var values = [String: String]()
    static var global = false
    static func gameValue(_ key: String) -> String? { values[key] }
    static func flag(_ name: String, fallback: Bool) -> Bool {
        precondition(name == "MADEIRA_ROCKSTAR_PIPE_TIMEOUT" && !fallback)
        return global
    }
}
var running = false, server = false, seeded = 0
func wine_process_is_running() -> Int { running ? 1 : 0 }
func wineserver_is_running() -> Int { server ? 1 : 0 }
func madeira_seed_prefix_if_needed(_ path: String) {
    seeded += 1
    try! Data().write(to: URL(fileURLWithPath: path).appendingPathComponent(".update-timestamp"))
}
let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let prefix = root.appendingPathComponent("wine")
let users = prefix.appendingPathComponent("drive_c/users")
let appData = users.appendingPathComponent("player/AppData")
let path = "Local/Subnautica2/Saved/Config/Windows/Engine.ini"
let ini = appData.appendingPathComponent(path)
let publicData = users.appendingPathComponent("Public/AppData")
let external = root.appendingPathComponent("elsewhere")
for dir in [appData, publicData, external] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
try fm.createSymbolicLink(at: users.appendingPathComponent("redirect"), withDestinationURL: external)
try fm.createDirectory(at: external.appendingPathComponent("AppData"), withIntermediateDirectories: true)
let registry = prefix.appendingPathComponent("system.reg")
let header = "WINE REGISTRY Version 2\n[System\\\\ControlSet001\\\\Control] 42\n"
let original = header + "\"ServicesPipeTimeout\"=dword:00002710\n\"Other\"=dword:00000003\n"
try Data(original.utf8).write(to: registry)
let timeout = "env.MADEIRA_ROCKSTAR_PIPE_TIMEOUT", unreal = "env.MADEIRA_UE_INI_SEED"
let recommendation = CommandLine.arguments[2]
func apply() { GamePrefixSettings.prepare(prefix: prefix) { print($0) } }
func reg() -> String { try! String(contentsOf: registry, encoding: .utf8) }
func bytes() -> Data { try! Data(contentsOf: ini) }
MadeiraConfig.values = [timeout: "1", unreal: recommendation]
running = true; apply(); running = false; server = true; apply(); server = false
precondition(seeded == 0 && reg() == original && !fm.fileExists(atPath: ini.path))
apply()
let initial = bytes(), activated = reg()
precondition(seeded == 1 && activated.contains("\"ServicesPipeTimeout\"=dword:0000ea60"))
precondition(activated.contains("\"Other\"=dword:00000003"))
precondition(String(decoding: initial, as: UTF8.self).contains("RHI.TransientAllocator.MinimumHeapSize=256"))
precondition(!fm.fileExists(atPath: publicData.appendingPathComponent(path).path))
precondition(!fm.fileExists(atPath: external.appendingPathComponent("AppData/Local").path))
let past = Date(timeIntervalSince1970: 500_000)
try fm.setAttributes([.modificationDate: past], ofItemAtPath: ini.path)
apply()
let after = try fm.attributesOfItem(atPath: ini.path)
precondition(bytes() == initial && reg() == activated && after[.modificationDate] as? Date == past)
MadeiraConfig.values = [:]; apply()
precondition(reg() == original)
MadeiraConfig.global = true; apply(); precondition(reg() == activated)
MadeiraConfig.values = [timeout: "0", unreal: "0"]; apply(); precondition(reg() == original)
MadeiraConfig.global = false
let absent = RockstarPipeTimeout.update(header, enabled: true).0
precondition(RockstarPipeTimeout.update(absent, enabled: false).0 == header)
let longer = original.replacingOccurrences(of: "00002710", with: "00020000")
precondition(RockstarPipeTimeout.update(longer, enabled: true).0 == longer)
let edited = activated.replacingOccurrences(of: "0000ea60", with: "00020000")
precondition(RockstarPipeTimeout.update(edited, enabled: false).0 == longer)

for bad in ["", "0", "../x:a=1", "a/b:k=1", "..:k=1", "UnknownProject:a=1",
            "Subnautica2:k=1,K=2", "Subnautica2:[bad]=1", "Subnautica2:k=1\n[Other]", "Subnautica2:k="] {
    precondition(UnrealIniSeed(bad) == nil)
}
let simple = "Subnautica2: a=42,b=7"
let body = "; hello\r\n[systemsettings]\r\nA = 123 ; keep\r\na=99\r\n[Other]\r\nb=0\r\n"
let expected = body.replacingOccurrences(of: "[systemsettings]\r\n", with: "[systemsettings]\r\nb=7\r\n")
for (encoding, bom) in [(String.Encoding.utf8, Data([0xef, 0xbb, 0xbf])),
                        (.utf16LittleEndian, Data([0xff, 0xfe])), (.utf16BigEndian, Data([0xfe, 0xff]))] {
    let before = bom + body.data(using: encoding)!
    try before.write(to: ini)
    MadeiraConfig.values = [unreal: "0"]; apply(); precondition(bytes() == before)
    MadeiraConfig.values = [unreal: simple]; apply(); apply()
    precondition(bytes() == bom + expected.data(using: encoding)!)
}
for malformed in [Data([0xff, 0xfe, 0x61]), Data("[Broken".utf8), Data([1, 2, 3])] {
    try malformed.write(to: ini); apply(); precondition(bytes() == malformed)
}
try fm.removeItem(at: ini); apply()
precondition(bytes() == Data("[SystemSettings]\na=42\nb=7\n".utf8))
let outside = external.appendingPathComponent("outside.ini")
try Data("unchanged".utf8).write(to: outside)
try fm.removeItem(at: ini)
try fm.createSymbolicLink(at: ini, withDestinationURL: outside)
apply(); precondition(bytes() == Data("unchanged".utf8))
try fm.removeItem(at: ini)
try fm.createSymbolicLink(at: ini, withDestinationURL: external.appendingPathComponent("missing"))
apply(); precondition((try? fm.destinationOfSymbolicLink(atPath: ini.path)) != nil)
try fm.removeItem(at: appData.appendingPathComponent("Local"))
try fm.createSymbolicLink(at: appData.appendingPathComponent("Local"), withDestinationURL: external)
apply(); precondition(!fm.fileExists(atPath: external.appendingPathComponent("Subnautica2").path))
print("PASS: Rockstar registry restoration and Unreal settings, encodings, session and path guards")
'''
compiler = os.environ.get("SWIFTC") or shutil.which("swiftc")
if compiler:
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        (directory / "Support.swift").write_text(registry + "\n" + ini, encoding="utf-8")
        (directory / "main.swift").write_text(fixture, encoding="utf-8")
        binary = directory / "games"
        subprocess.run([compiler, directory / "Support.swift", app / "GamePrefixSettings.swift",
                        directory / "main.swift", "-o", binary], check=True)
        subprocess.run([binary, directory, seed], check=True)
elif args.require_swift:
    raise SystemExit("Swift compiler required for the game prefix fixture")
else:
    print("SKIP: swiftc unavailable. Run with --require-swift on a Swift host.")
