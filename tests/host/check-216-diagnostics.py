#!/usr/bin/env python3
"""Offline session rotation, exit attribution and local ZIP regression cases."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from zipfile import ZipFile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'


def read(name):
    return (app / f'{name}.swift').read_text(encoding='utf-8')


trail = read('LogTrail')
store = read('LogStore')
diagnostics = read('LocalDiagnostics')
privacy = read('PrivacyScrub')
assert store.index('moveItem(at: logFileURL') < store.index('LogTrail.recover(previous: prevLogURL)')
assert 'LogTrail.install()' in read('MadeiraApp') and 'LogTrail.logCleared()' in store
assert 'dockPath: dock?.windowsInstallPath' in read('Library')
assert 'LogTrail' in trail and 'run.allowChanges' in trail
assert 'LocalDiagnostics.swift in Sources' in (app.parent / 'Madeira.xcodeproj/project.pbxproj').read_text()
assert not any(key in diagnostics + trail for key in ('URLSession', 'uploadTask', 'LogOutbox', 'UIPasteboard'))
assert 'archive: true' in diagnostics and 'Data(contentsOf: copy' in diagnostics
assert 'Data(contentsOf: source' not in diagnostics
tap = trail[trail.index('class TrailTapWatch'):trail.index('enum LogRuns')]
assert 'remaining = 5' in tap and 'remaining -= 1' in tap
assert 'is UITextInput' in tap and 'canPrevent' in tap and 'canBePrevented' in tap
assert not re.search(r'\[tap-diag\].*(?:\.x|\.y|location|label|description|text)', tap)
pattern = re.search(r'pattern: #"(.*)"#\)', privacy.split('struct ArchiveFilter {')[1])[1]
sensitive = re.compile(pattern)
for private in ['Authorization: Basic SHORT', '-AUTH_PASSWORD="hidden two words"', 'X-Madeira-Key: short',
                'Cookie: one=1; two=2', 'pairing file', 'https://a.invalid/?code=1', 'token=abc',
                'its config: foo=private', 'cmdline = value', 'session_key=77', 'secret=12']:
    assert sensitive.search(private), private
for public in ['[tap-diag] #1 target=surface', '[game-end] Windows error 0xC0000005',
               '[mem-split] donor=20/256', '[jit-pool] EXHAUSTED', '[run-start] #1 Test']:
    assert not sensitive.search(public), public
print('PASS: launch wiring, tap privacy, archive filters and offline-only UI')
if not shutil.which('swiftc'):
    print('SKIP: Swift behavior fixtures require a Swift host compiler')
    raise SystemExit(0)

# Exercise the shipping archive code with local fixtures and the actual stored
# ZIP writer. Both the logs and the extracted output are checked outside Swift.
saves = read('SavesAndShortcuts')
zip_writer = saves[saves.index('final class SaveZipWriter'):saves.index('// MARK: - Zip reading')]
profile = read('GameProfiles')
config = read('MadeiraConfig')
parse = config[config.index('    static func parse(_ text: String)'):config.index('    static func get(_ key: String)')]
game_parse = profile[profile.index('    static func parse('):profile.index('    /// True when the file')]
checkpoint = trail[trail.index('struct RunCheckpoint'):trail.index('enum LogTrail')]
child = trail[trail.index('    static func gameChildEnd(report:'):trail.index('    static func see(')]
review = diagnostics[:diagnostics.index('#if os(iOS)')]
archive = diagnostics[diagnostics.index('enum DiagnosticArchive'):diagnostics.index('@MainActor struct LocalDiagnosticsButton')]
with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    (d / 'shim.h').write_text('#include <zlib.h>\n')
    src = """
import Foundation
enum MadeiraConfig {
""" + parse + r"""
    static func all() -> [String:String] { ["pool":"640", "env.ARBITRARY":"HIDDEN"] }
}
struct GameProfile {
""" + game_parse + r"""
    let windowsPath: String
    let values = ["pool":"512", "text":"HIDDEN", "env.CLIENT_SECRET":"HIDDEN"]
}
enum SigningStatus { static let notDebuggableMessage = "no debugger" }
enum BuildStamp { static let text = "216" }
enum LibraryError: Error { case message(String) }
struct LibraryEntry { var windowsPath = "C:/Folder/start.exe"; var bits = 64; var title = "Test" }
enum LogRuns { static let device = "test" }
enum LogSummary {
    static let helperPrograms = Set(["crashpad_handler.exe"])
    static let fileName = "madeira-summary.txt"
    static let gameLogName = "madeira-last-game-log.txt"
}
enum LogTrail {
""" + child + r"""
    static func memorySplit() -> String { "[mem-split] fixture" }
}
enum LogStore {
    static let shared = Fixture()
    struct Fixture { var logURL: URL { URL(fileURLWithPath: "madeira-log.txt") } }
}
struct ConfigOption {
    enum Kind { case bool, int, choice, text }
    let key: String
    let kind: Kind
    struct Choice { let value: String }
    let choices = [Choice]()
}
enum ConfigCatalog {
    static let generated = [ConfigOption(key:"pool",kind:.int), ConfigOption(key:"text",kind:.text)]
}
enum GameRecommendations {
    struct Rec { let fileText = "pool = 512\n" }
    static func recommendation(for entry: LibraryEntry) -> Rec? { Rec() }
}
enum RunLedger {
    static func settingsText(_ entry: LibraryEntry) -> String { "64-bit" }
    static func tailText(game: String?) -> String? { "history\npassword=HIDDEN" }
    static func gameRuns(title: String?) -> String { "good\nCookie: HIDDEN" }
}
enum HelpReport {
    static func read(_ url: URL) -> String { try! String(contentsOf: url, encoding: .utf8) }
    static func text(build: String, device: String, log: String, game: String?, cfg: String, title: String?) -> String {
        log + (game ?? "") + cfg
    }
}
""" + checkpoint + review + zip_writer + archive + r"""
let log = LogStore.shared.logURL
let prev = log.deletingLastPathComponent().appendingPathComponent("madeira-log.prev.txt")
let fm = FileManager.default
let old = "earlier run with unrelated evidence\n"
let body = "[ERR] game failed\n"
let later = "not part of this run\n"
let entry = LibraryEntry()
let marker = URL(fileURLWithPath: "checkpoint.json")
if CommandLine.arguments.contains("begin") {
    try Data((old + body).utf8).write(to: log)
    let file = RunCheckpoint.file(log)!
    let run = RunCheckpoint(title: entry.title, path: entry.windowsPath, started: file.modified.addingTimeInterval(-82),
                            inode: file.inode, offset: UInt64(old.utf8.count), allowChanges: true)
    try JSONEncoder().encode(run).write(to: marker)
    exit(0)
}
try fm.moveItem(at: log, to: prev)
let file = RunCheckpoint.file(prev)!
let start = file.modified.addingTimeInterval(-82)
var restored = try JSONDecoder().decode(RunCheckpoint.self, from: Data(contentsOf: marker))
let result = restored.evidence(in: prev)!
precondition(result.ending == .killed && abs(result.seconds - 82) < 0.01)
precondition(restored.started == start && restored.path == entry.windowsPath)
let rule = AutoTuneCore.builtIn.rules.first!
let trial = AutoTuneCore.State.Trial(rule: rule.id, appliedAt: start.addingTimeInterval(-10))
guard case .takeOut = AutoTuneCore.verdict(trial, rule: rule, ending: result.ending,
                                             seconds: result.seconds, windowShown: true, scan: nil) else {
    fatalError("a foreground interruption should reject an older trial")
}
precondition(result.end == file.size && restored.offset == old.utf8.count)
restored.background = Date()
precondition(restored.evidence(in: prev) == nil)
restored.ending = .played
restored.end = file.size
restored.seconds = 64
let handle = try FileHandle(forWritingTo: prev)
try handle.seekToEnd()
try handle.write(contentsOf: Data(later.utf8))
try handle.close()
let finished = restored.evidence(in: prev)!
precondition(finished.ending == .played && finished.seconds == 64 && finished.end == file.size)
try Data((old + body).utf8).write(to: log)
precondition(restored.evidence(in: log) == nil)
try Data("bad".utf8).write(to: prev)
precondition(restored.evidence(in: prev) == nil)
let rows = [
    "E\t1\tc0000005\t1\t20\tC:/Folder/crashhandler.exe",
    "E\t0\tc0000005\t1\t20\tC:/Folder-other/game.exe",
    "E\t0\tc0000005\t120\t20\tC:/Folder/old.exe",
    "E\t0\t0\t1\t20\tC:/Folder/normal.exe",
    "E\t0\tc0000005\t-1\t20\tC:/Folder/negative.exe",
    "R\t0\t1\tC:/Folder/game.exe",
    "E\t0\tc0000005\t1\t20\tC:/Folder/crashpad_handler.exe",
].joined(separator: "\n")
func exitReason(_ extra: String) -> String? {
    LogTrail.gameChildEnd(report: rows + "\n" + extra, windowsPath: entry.windowsPath, within: 82)
}
precondition(exitReason("") == nil)
let crash = "E\t0\tc0000005\t4\t20\t\\??\\C:\\FOLDER\\bin\\game.exe"
precondition(exitReason(crash)?.contains("0xC0000005") == true)
precondition(exitReason(crash + "\nE\t0\tffffffff\t2\t1\tC:/Folder/latest.exe") == "exit code -1 (child latest.exe)")
let review = ProfileReview(text: "# keep\npool = 2\n# pool = 5\nother = x\npool=3\n",
                           recommendation: "pool=3\nmissing=1\n", global: ["pool":"9"])
precondition(review.cleaned == "# keep\n# pool = 5\nother = x\npool=3\n" && review.duplicates == 1)
precondition(review.differences == ["missing", "other"] && review.current == MadeiraConfig.parse(review.cleaned))
let jit = LocalJITReport(signingKnown: true, debuggable: false, debugged: false, ready: false,
                         memory: false, extendedVA: false, probeFailed: false, pool: JITPoolMeter.State())
precondition(jit.advice == "no debugger")
let raw = "Cookie: HIDDEN\ncmdline = HIDDEN\nX-Madeira-Key: HIDDEN\nAuthorization: Bearer HIDDEN\n"
        + "-----BEGIN PRIVATE KEY-----\nHIDDEN\n-----END PRIVATE KEY-----\n"
        + "https://example.invalid/?code=HIDDEN\n/home/HIDDEN/game\nHIDDEN@example.org\n"
        + "[13:12:20.701] [ERR] visible failure\n[mem-split] donor=20/256\n"
for name in ["madeira-log.txt","madeira-log.prev.txt", LogSummary.fileName,LogSummary.gameLogName] {
    try Data(raw.utf8).write(to: URL(fileURLWithPath: name))
}
let path = try DiagnosticArchive.make(entry: entry, jit: jit)
try fm.moveItem(at: path, to: URL(fileURLWithPath: "test.zip"))
precondition((try! String(contentsOf: log, encoding: .utf8)) == raw)
try fm.removeItem(at: prev)
try fm.createSymbolicLink(at: prev, withDestinationURL: log)
precondition((try? DiagnosticArchive.make(entry: entry, jit: jit)) == nil)
print("PASS: rotated inode, preserved timing and bounds, child process filtering, cleanup and JIT findings")
"""
    (d / 'main.swift').write_text(src, encoding='utf-8')
    swift_files = ['AutoTuneCore', 'PrivacyScrub', 'LogSlim', 'Localization', 'CrashReportsCore', 'JITPoolMeter']
    subprocess.run(['swiftc', '-swift-version', '5', '-j1', '-import-objc-header', 'shim.h', '-lz',
                    'main.swift', *(app / f'{name}.swift' for name in swift_files), '-o', 'case'], cwd=d, check=True)
    subprocess.run([d / 'case', 'begin'], cwd=d, check=True, env=dict(os.environ, TMPDIR=tmp))
    subprocess.run([d / 'case'], cwd=d, check=True, env=dict(os.environ, TMPDIR=tmp))
    with ZipFile(d / 'test.zip') as archive:
        assert archive.testzip() is None
        assert set(archive.namelist()) == {
            'madeira.cfg.txt', 'device.txt', 'game-config.txt', 'recommended.txt', 'game-history.txt',
            'run-ledger.txt', 'madeira-log.txt', 'madeira-log.prev.txt', 'madeira-last-game-log.txt',
            'madeira-summary.txt', 'session-report.txt', 'errors.txt'}, archive.namelist()
        for name in archive.namelist():
            assert b'HIDDEN' not in archive.read(name), name
        assert b'visible failure' in archive.read('errors.txt')
        assert b'pool = 512' in archive.read('game-config.txt')
        assert b'pool = 640' in archive.read('madeira.cfg.txt')
        assert b'[mem-split]' in archive.read('madeira-log.txt')
    print('PASS: real ZIP integrity, file allowlist and redaction in every entry')
