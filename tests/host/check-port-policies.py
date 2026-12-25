#!/usr/bin/env python3
"""Offline 215 configuration, history and local diagnostics. No account or service input."""
from pathlib import Path
import subprocess
import tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
run = (app / 'RunStatus.swift').read_text()
model = (app / 'ConfigCatalog.swift').read_text()
trail = (app / 'LogTrail.swift').read_text()
assert 'FlightRecorder.queue.async { FlightRecorder.runEnded' not in trail
assert trail.count('FlightRecorder.runEnded(started:') == 1
assert 'RunBadge.lastRun(windowsPath:' in trail
linux = (app / 'ObeliskLinux.swift').read_text()
assert linux.count('MadeiraMemoryPressureMonitorStart()') == linux.count('madeira_mem_policy_session_reset()') == 2
assert 'guard ObeliskLinuxSession.installed else' in (app / 'ContentView.swift').read_text()
assert 'errors.see($0)' in (app / 'LogStore.swift').read_text()
assert 'beginUninstall(key)' in (app / 'StorageManager.swift').read_text()
for store in ('Epic', 'GOG', 'EA', 'Itch'):
    removal = (app / (store + 'Library.swift')).read_text().split('func beginUninstall(', 1)[1].split('private func pump', 1)[0]
    assert removal.index('requireExclusive(') < removal.index('try await StoreFiles.remove') < removal.index('try persistInstalled()') < removal.index('return true')
    assert 'return false' in removal and 'return nil' in removal
with tempfile.TemporaryDirectory() as folder:
    d = Path(folder)
    def check(sources, code):
        (d / 'main.swift').write_text('import Foundation\n' + code)
        subprocess.run(['swiftc', '-j', '1', '-swift-version', '5', 'main.swift',
                        *(app / (name + '.swift') for name in sources), '-o', 'case'], cwd=d, check=True)
        subprocess.run([d / 'case', app / 'run-status.json'], cwd=d, check=True)
    support = model[model.index('struct ConfigOption:'):model.index('/// Settings › All settings:')]
    support += run[run.index('enum RunTier'):run.index('    var word:')] + '}\n'
    support += run[run.index('struct RunStatusFile:'):run.index('struct RunStatus {')]
    support += r'''
enum SteamSignIn { static func flag(_ name: String, default fallback: Bool) -> Bool { fallback } }
enum MadeiraConfig {
    static func get(_ key: String) -> String? { nil }
    static func flag(_ key: String, fallback: Bool = true) -> Bool { fallback }
}
enum BuildStamp { static let text = "v0.2.0 (154)" }
final class LogStore {
    enum Level { case info, error }
    static let shared = LogStore()
    func log(_ m: String, level: Level = .info) {}
}
'''
    check(['TestDefaults', 'SharedConfigs', 'RemoteRecs', 'RemoteRunStatus', 'KillList',
           'GameRecommendations', 'Localization', 'ConfigCatalog.generated'], support + r'''
let history = try JSONDecoder().decode(RunStatusFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
assert(history.newestBuild == "0.2.90" && !history.games.isEmpty)
assert(SharedConfigs.server == nil && SharedConfigs.serviceKey == nil && SharedConfigs.publicKey.isEmpty)
assert(!SharedConfigs.verify(Data("untrusted".utf8), signature: "bad"))
assert(RemoteRunStatus.newerThan(history) == nil && RemoteRecs.entries() == nil && SharedConfigs.configs() == nil)
let range = SharedConfigs.Line(key: "pool", value: "512", min_build: 154, max_build: 154)
assert(SharedConfigs.fits(range, build: 154) && !SharedConfigs.fits(range, build: 155))
assert(!SharedConfigs.fits(range, build: 153))
assert(!SharedConfigs.safe(.init(key: "pool", value: "512\nother = 2")))
assert(!SharedConfigs.safe(.init(key: "pool", value: "512", min_build: 2, max_build: 1)))
let good = #"{"format":1,"made":"2026-11-17","configs":[{"game":"Foo","game_key":"foo","lines":[{"key":"pool","value":"512"}]}]}"#
let shared = SharedConfigs.parse(Data(good.utf8))
let base = GameRecommendation(id: "standard", title: "Test", version: 1, config: "a = 1")
let override = SharedConfigs.recommendation(title: "Foo", configs: shared, standard: base)
assert(SharedConfigs.isShared(override) && override!.config.hasSuffix("pool = 512"))
assert(SharedConfigs.recommendation(title: "Bar", configs: shared, standard: base) == nil)
let rec = #"{"id":"fnv","title":"Fallout NV","version":9,"lines":[{"key":"pool","value":"512"}],"reason":"test","fps_mode":3,"avx":false}"#
func file(_ entries: String) -> Data {
    Data(#"{"format":1,"kind":"recs","made":"2026-11-17T17:00:00.000Z","recs":[\#(entries)]}"#.utf8)
}
assert(RemoteRecs.parse(file(rec + "," + rec)) == nil)
assert(RemoteRecs.parse(file(rec.replacingOccurrences(of: "512", with: "5\\n12"))) == nil)
let list = RemoteRecs.parse(file(rec))!.recs
var old = GameRecommendation(id: "fnv", title: "Old", version: 5, config: "")
old.programArguments = "-nointro"
let new = RemoteRecs.replacement(base: old, steamAppID: nil, in: list, standardID: base.id)!
assert(new.config == "pool = 512" && new.version == 9 && new.fpsMode == 3 && new.programArguments == "-nointro")
assert(RemoteRecs.replacement(base: new, steamAppID: nil, in: list, standardID: base.id) == nil)
assert(KillList.safeName("MADEIRA_MOUSE_LOCK") && !KillList.safeName("MADEIRA_SIGNING_REFRESH"))
assert(KillList.matches("Madeira 0.2.215", "0.2.215") && !KillList.matches("Madeira 0.2.215", "0.2.21"))
print("PASS: historical ratings, unsigned data refusal, build ranges, shared, remote and bundled precedence")
assert(TestDefaults.isTestStamp(["MadeiraTestBuild": "1"]) && !TestDefaults.isTestStamp(nil))
func option(_ key: String, games: String = "") -> ConfigOption {
    .init(key: "env." + key, title: "", kind: .bool, defaultValue: "0", category: "", note: "",
          choices: [], sources: [], testDefault: "1", testGames: games)
}
let options = [option("MADEIRA_GLOBAL"), option("MADEIRA_PLAYER"), option("MADEIRA_FRAMEGEN"),
               option("MADEIRA_PER_GAME", games: "steam:730 exe:a.exe"), option("MADEIRA_LOCKED", games: "steam:730")]
var env = ["MADEIRA_LOCKED":"0"]
TestDefaults.apply(isTest: true, enabled: true, options: options, cfgLine: { $0 == "env.MADEIRA_PLAYER" ? "0" : nil }, set: { env[$0] = $1 })
assert(env == ["MADEIRA_LOCKED":"0", "MADEIRA_GLOBAL":"1"])
func launch(_ app: Int) {
    TestDefaults.applyForGame(exe: "b.exe", steamAppID: app, isTest: true, enabled: true, options: options,
                              current: { env[$0] }, set: { env[$0] = $1 }, unset: { env[$0] = nil })
}
launch(730)
assert(env["MADEIRA_PER_GAME"] == "1" && env["MADEIRA_LOCKED"] == "0")
launch(42)
assert(env["MADEIRA_PER_GAME"] == nil)
env.removeAll()
TestDefaults.apply(isTest: false, options: options, cfgLine: { $0 == "env.MADEIRA_QUEUE_KEEP_UPS" ? "1" : nil }, set: { env[$0] = $1 })
assert(env["MADEIRA_QUEUE_KEEP_UPS"] == nil && env["MADEIRA_GLOBAL"] == nil && env.values.allSatisfy { $0 == "0" })
assert(ConfigCatalog.generated.count == ConfigCatalog.keys.count)
print("PASS: public and test defaults, explicit preferences, reserved keys, per-game reset and unique catalog keys")
''')
    check(['AutoTuneCore', 'CrashReportsCore', 'PrivacyScrub', 'LogSlim'], r'''
let src = URL(fileURLWithPath: "test.log")
let dest = URL(fileURLWithPath: "clean.log")
let previous = "MADEIRA_FEX_AVX=1\n"
let current = "wine: Unhandled illegal instruction\n[guest-code] bytes (at): c4 01\n"
let later = "MADEIRA_FEX_AVX=1\n[13:12:20.701] [ERR] -AUTH_PASSWORD=SECRET\n"
try Data((previous + current + later).utf8).write(to: src)
let rules = AutoTuneCore.builtIn.rules
let offset = UInt64(previous.utf8.count)
let end = offset + UInt64(current.utf8.count)
let scan = AutoTuneCore.scan(fileAt: src, from: offset, rules: rules, through: end)!
func pick(_ evidence: AutoTuneCore.Scan, _ config: [String:String] = [:]) -> String? {
    AutoTuneCore.pick(rules, scan: evidence, ending: .crashed, build: "v0.2.0 (154)", config: config, getHelpKeys: [], tried: [])?.id
}
assert(pick(scan) == "avx-vex-illegal")
assert(pick(scan, ["env.MADEIRA_FEX_AVX":"0"]) == nil)
assert(pick(AutoTuneCore.scan(fileAt: src, from: 0, rules: rules)!) == nil)
assert(AutoTuneCore.scan(fileAt: src, from: offset, rules: rules, through: UInt64.max) == nil)
var scanner = CrashReportsCore.Scanner()
try PrivacyScrub.copy(from: src, to: dest, slim: true) { scanner.see($0) }
assert(scanner.errors.count == 1 && !scanner.errors[0].text.contains("SECRET"))
let text = try String(contentsOf: dest, encoding: .utf8)
assert(!text.contains("SECRET"))
let slim = LogSlim()
let long = String(repeating: "x", count: 2048)
for _ in 0..<60 { assert(slim.take(long) == [long]) }
print("PASS: bounded per-session diagnostics, user config exclusion and redacted error summary")
''')

    # The file format and binding decoder are independent of UIKit.
    layouts = (app / 'LayoutShare.swift').read_text()
    actions = (app / 'ContentView.swift').read_text()
    models = layouts[layouts.index('struct ControlLayout {'):layouts.index('enum CommunityLayouts {')]
    models += actions[actions.index('enum ControlAction:'):actions.index('    /// The four keys a stick drives')] + '}\n'
    check(['SteamLayoutImport'], models + r'''
enum MadeiraConfig { static func flag(_ key: String) -> Bool { true } }
let source = ControlLayout(title: "Game", steamAppID: 1, device: "phone", appVersion: "v1",
                           fields: ["touchControls":true,"controllerMode":"keys","relativePath":"outside","arguments":"unrelated"])
let roundtrip = try ControlLayout(text: source.text())
let merged = ControlLayout.merge(roundtrip.fields, into: ["relativePath":"inside","controllerMode":"pad","resolution":"1080p"])
assert(merged["relativePath"] as? String == "inside" && merged["arguments"] == nil)
assert(merged["controllerMode"] as? String == "keys" && merged["resolution"] as? String == "1080p")
assert((try? ControlLayout(text: "madeira-layout:1:junk")) == nil)
assert(SteamLayoutImport.action("mouse_button MIDDLE") == .mouseMiddle)
assert(SteamLayoutImport.action("mouse_wheel SCROLL_UP") == .scrollUp)
assert(SteamLayoutImport.action("mouse_wheel SCROLL_DOWN") == .scrollDown)
assert(SteamLayoutImport.action("unknown binding") == nil)
print("PASS: layout round trip, controller-only merge, corrupt import and mouse bindings")
''')
