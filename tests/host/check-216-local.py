#!/usr/bin/env python3
"""Offline regression tests for the 216 backend. Uses only temporary files."""
from pathlib import Path
import json
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
core = (app / 'AutoTuneCore.swift').read_text()
table = json.loads(core.split('static let logRulesJSON = ##"""')[1].split('"""##')[0])['rules']
assert len(table) == len({r['id'] for r in table}) == 24
assert sum(r['proof'] == 'fix' for r in table) == 6
assert all(r.get('min_build') is not None and r['min_build'] <= 216 for r in table)
catalog = (app / 'ConfigCatalog.generated.swift').read_text()
for key in ['d3d12-latency-on-present', 'typed-view-exact', 'jumbo-first', 'pool-pair-below-wins',
            'env.MADEIRA_D3D9_DESKTOP_MODE', 'env.MADEIRA_D3D11_GETDATA_PARK',
            'env.MADEIRA_D3D11_OCCLUSION_NO_FLUSH', 'env.MADEIRA_DXMT_LINEAR_PITCH_CLAMP',
            'env.MADEIRA_D3D12_RG32_APPLE9', 'env.MADEIRA_D3D12_WAVESIZE_FIX',
            'env.MADEIRA_CPU_COUNT_RANDOM', 'env.MADEIRA_FUTEX_FASTPATH', 'env.MADEIRA_SHORT_MAP_WOW_SLOT',
            'env.MADEIRA_EXE_WINDOW_CARVE', 'env.MADEIRA_DRAG_PREMOVE_MS', 'env.MADEIRA_AUTO_FIX_LOG_RULES',
            'env.MADEIRA_BO3_LIST']:
    assert catalog.count(f'ConfigOption(key: "{key}"') == 1, key
assert 'MADEIRA_LOG_EVERY_RUN' not in catalog
graphics = (root / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text()
for marker in ('mad_lat_on_present()', 'mad_rg32_atomic_allowed(', 'mad_tv_exact_on()',
               'mad_queue_drain(q)', 'q->order_lock', 'd->fence_head', 'device_lost'):
    assert marker in graphics, marker
host = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
assert 'ios_jumbo_first_on() && arena_headroom < IOS_JUMBO_ARENA_MIN' in host
assert 'ios_wow_short_map_hold_take( want )' in host
assert 'ios_short_map_hold_intact( base )' in host
swift = (app / 'StikJITHelper.swift').read_text()
assert 'pairA == nil || pairBelowWins' in swift
assert 'gapMayHoldWindow: pairBelow' in swift
assert swift.count('&& dropShortMapWowHold(') == 3
assert 'if !contiguousOnly { takeShortMapWowHold() }' in swift
assert 'URLSession' not in (app / 'LocalAutoTune.swift').read_text()
pad = (app / 'GamepadInput.swift').read_text()
touch = (app / 'ContentView.swift').read_text()
assert touch.index('GamepadInput.sessionGameFolder =') < touch.index('GamepadInput.shared.beginPadSession()')
assert 'if dragPremoveDown != nil { dragPremoveLast = (x, y); return }' in touch
assert 'guard let self, self.dragPremoveToken == token' in touch
assert 'guard a != b, controllers.indices.contains(a), controllers.indices.contains(b)' in pad
assert 'controllers.swapAt(a, b); profiles.swapAt(a, b); joinedAt.swapAt(a, b)' in pad
print('PASS: 216 catalog, 24 offline rules, touch ordering and controller slots')

if not shutil.which('swiftc'):
    print('SKIP Swift on this host')
    raise SystemExit(0)
with tempfile.TemporaryDirectory() as temp:
    d = Path(temp)
    def test(source, *filenames):
        main = d / 'main.swift'
        main.write_text(source)
        subprocess.run(['swiftc', '-j1', '-swift-version', '5', str(main),
                        *(str(app / f) for f in filenames), '-o', str(d / 'check')], cwd=d, check=True)
        subprocess.run([str(d / 'check')], cwd=d, check=True)

    test((root / 'tests/host/autotune-log-rules-test.swift').read_text(), 'AutoTuneCore.swift')
    settings = (app / 'MadeiraConfig.swift').read_text()
    document = settings[settings.index('struct SettingsDocument {'):settings.index('final class SettingsFile:')]
    file = settings[settings.index('final class SettingsFile:'):settings.index('    /// Keep all original bytes,')]
    parse = settings[settings.index('    static func parse(_ text: String)'):settings.index('    static func get(_ key: String)')]
    test('import Foundation\n' + document + file + '\n}\nenum MadeiraConfig {\n' + parse + r'''
    static var url: URL? { URL(fileURLWithPath: "local.cfg") }
    static var flags = [String: Bool]()
    static func flag(_ key: String, fallback: Bool = true) -> Bool { flags[key] ?? fallback }
}
enum SteamClient { static let settingsWindowsExecutable = "steam" }
enum LibraryPrefs { static func stableHash(_ s: String) -> UInt64 { s == "game" ? 1 : 2 } }
enum LogTrail { static func clip(_ text: String, _ n: Int) -> String { String(text.prefix(n)) } }
final class LogStore { static let shared = LogStore(); func log(_ s: String) {} }
let profile = GameProfile(windowsPath: "game")
let log = URL(fileURLWithPath: "session.log")
func run(_ t: String, _ ending: AutoTuneCore.Ending = .crashed) throws {
    try Data(t.utf8).write(to: log)
    LocalAutoTune.ended(path: "game", title: "Game", start: Date(), seconds: 100,
                        shown: true, ending: ending, log: log, offset: 0, end: UInt64(t.utf8.count), allowChanges: true)
}
let failure = "Process terminated. GC heap initialization failed with error 0x8007000E\n"
let original = "# kept\nother = value\n"
assert(profile.write(original))
try run(failure)
assert(LocalAutoTune.state("game").offer == nil)
try run(failure)
assert(LocalAutoTune.state("game").offer == "dotnet-gc-region" && profile.text == original)
assert(LocalAutoTune.apply("dotnet-gc-region", path: "game"))
assert(profile.values["env.DOTNET_GCRegionRange"] == "400000000")
assert(profile.write(profile.text.replacingOccurrences(of: "400000000", with: "12345")))
try run(failure)
assert(profile.text == original + "env.DOTNET_GCRegionRange = 12345\n")
assert(LocalAutoTune.state("game").trial == nil)
assert(LocalAutoTune.state("game").tried.contains("dotnet-gc-region"))
assert(!LocalAutoTune.apply("dotnet-gc-region", path: "steam"))
MadeiraConfig.flags["MADEIRA_AUTO_FIX_SELF"] = true
let bo3 = "Load module blackops3.exe\n  CALL blackops3.exe+0x212d84c -> 0\n"
try run(bo3)
try run(bo3)
assert(LocalAutoTune.state("game").trial?.rule == "bo3-kernelbase-null-call")
try run("First frame\n", .played)
assert(LocalAutoTune.state("game").kept.contains("bo3-kernelbase-null-call"))
assert(profile.values["env.MADEIRA_KB_STUBS"] == "1")
assert(GameProfile(windowsPath: "other").text.isEmpty)
print("PASS: settings transaction, preserve manual edits, trial rollback, successful trial and isolation")
''', 'AutoTuneCore.swift', 'LocalAutoTune.swift', 'GameProfiles.swift')
    scan = pad[pad.index('    static func gameFolder('):pad.index('    /// ml2106:')]
    button = pad[pad.index('    static func swapFaceButtons('):]
    button = button[:button.index('\n    }') + 6]
    test('import Foundation\nenum Pad {\n' + scan + button + r'''
}
let folder = URL(fileURLWithPath: "game", isDirectory: true)
let fm = FileManager.default
try fm.createDirectory(at: folder, withIntermediateDirectories: true)
assert(Pad.gameFolder(relativePath: "Games", startsDirectly: false, drive: folder) == nil)
assert(Pad.autoPadReason(folder: folder) == nil)
try Data().write(to: folder.appendingPathComponent("SDL3.dll"))
assert(Pad.autoPadReason(folder: folder)?.hasPrefix("SDL3.dll") == true)
try Data().write(to: folder.appendingPathComponent("FNA.dll"))
assert(Pad.autoPadReason(folder: folder)?.hasPrefix("!") == true)
assert(Pad.swapFaceButtons(0x1040) == 0x2040)
assert(Pad.swapFaceButtons(0x8001) == 0x4001)
print("PASS: input selection, SDL, FNA, Nintendo positional buttons")
''')
