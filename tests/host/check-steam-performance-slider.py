#!/usr/bin/env python3
"""Verify the Steam home performance slider model, config persistence and UI wiring."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
config_src = (root / "app/Madeira/MadeiraConfig.swift").read_text(encoding="utf-8")
library_src = (root / "app/Madeira/Library.swift").read_text(encoding="utf-8")
bcd_src = (root / "app/Madeira/LibraryBCD.swift").read_text(encoding="utf-8")
prefs_src = (root / "app/Madeira/LibraryPrefs.swift").read_text(encoding="utf-8")
cards_src = (root / "app/Madeira/GPUCards.swift").read_text(encoding="utf-8")
content_src = (root / "app/Madeira/ContentView.swift").read_text(encoding="utf-8")
strings_json = json.loads((root / "app/Madeira/Localizable.xcstrings").read_text(encoding="utf-8"))

failures = []


def check(cond, msg):
    print(("PASS: " if cond else "FAIL: ") + msg)
    if not cond:
        failures.append(msg)


def extract_block(source: str, header: str) -> str:
    start = source.index(header)
    brace = source.index("{", start)
    end, depth = brace + 1, 1
    while depth:
        ch = source[end]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        end += 1
    return source[start:end]


# 1. Source & localization wiring checks.
home_slice = library_src[library_src.index("    var deckSteamHome:"):library_src.index("    var deckDesktop:")]
check("DeckSteamPerformanceCard(refresh: settingsRefresh)" in home_slice,
      "deckSteamCompanionPanel renders DeckSteamPerformanceCard")
check("private struct DeckSteamPerformanceCard: View" in library_src,
      "DeckSteamPerformanceCard is defined in Library.swift")
check("DeckLiquidGlassSlider(value: sliderBinding, in: 0...3, step: 1)" in library_src,
      "DeckSteamPerformanceCard uses DeckLiquidGlassSlider with 4 stops (0...3)")
check('accessibilityIdentifier("steam-home-performance-slider")' in library_src,
      "slider exposes accessibilityIdentifier")
check('accessibilityIdentifier("steam-home-low-latency-toggle")' in library_src,
      "low-latency toggle exposes accessibilityIdentifier")
check("MadeiraConfig.stage()" in bcd_src
      and "entry.steamClientAppID != nil" in bcd_src
      and "SteamClient.settingsWindowsExecutable" in bcd_src
      and 'MadeiraConfig.stage(profile: profile.text, steam: SettingsFile.shared.text("steam"))' in bcd_src,
      "BCDLaunch.applyLibrary layers Steam client base profile beneath customized Steam games")
check("if dockConfig == nil { MadeiraConfig.stage() }\n                _ = try? MadeiraConfig.applyGame(nil)" in content_src,
      "ContentView clears the Steam base on a launch without a library or Dock profile")
check("static func resolvedGPU(for entry: LibraryEntry) -> ResolvedGPU" in bcd_src
      and "entry.steamUseGlobalSettings == false" in bcd_src
      and "LibraryPrefs.nvidiaExplicit(path)" in bcd_src,
      "BCDLaunch.resolvedGPU inherits Steam client GPU switches for customized Steam games when unset")
check("let gpu = BCDLaunch.resolvedGPU(for: entry)" in content_src,
      "ContentView.reassertBCDSwitches uses BCDLaunch.resolvedGPU so inherited nvidia survives applyEnvironment")

required_keys = [
    "Performance mode",
    "Power saver",
    "Balanced",
    "High performance",
    "Maximum",
    "Low latency 1F",
    "30 FPS · Eco cores · Coolest",
    "40 FPS · P-cores · Steady thermals",
    "60 FPS · P-cores · Steady thermals",
    "MAX · P-cores · Zero-probe overhead",
    "MAX · Direct server · D3D12 fast paths",
    "Applies on next Steam launch",
    "1-frame queue",
    "2-frame queue",
]
strings = strings_json["strings"]
for key in required_keys:
    zh = strings.get(key, {}).get("localizations", {}).get("zh-Hans", {}).get("stringUnit", {}).get("value")
    check(bool(zh), f"Localizable.xcstrings has zh-Hans translation for {key!r}")

# 2. Compile & execute the real MadeiraConfig.swift model on host.
swift_test = config_src + r'''
var failed = 0
func expect(_ cond: Bool, _ what: String) {
    print((cond ? "PASS: " : "FAIL: ") + what)
    if !cond { failed += 1 }
}

let docs = MadeiraConfig.documents!
try! FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
let cfg = docs.appendingPathComponent("madeira.cfg")

// Seed user runtime defaults + custom comment.
let initial = """
# User custom note
pool = 1152
donor-pool-mb = 6144
swap-mb = 4096
env.MADEIRA_SWAP_COVERAGE = classic
env.MADEIRA_PROBES = light
env.MADEIRA_PROBES = 1
"""
try! initial.write(to: cfg, atomically: true, encoding: .utf8)

// Round-trip all 4 stops with both lowLatency states.
for level in SteamPerformanceLevel.allCases {
    for lowLatency in [false, true] {
        expect(SteamPerformancePreset.applyGlobal(level: level, lowLatency: lowLatency, at: cfg),
               "applyGlobal succeeds for level=\(level.rawValue) lowLatency=\(lowLatency)")
        let text1 = try! String(contentsOf: cfg, encoding: .utf8)
        let parsed = MadeiraConfig.parse(text1)
        let fps = level.preferredFPSMode(has30Cap: true, has40Cap: true)
        expect(SteamPerformancePreset.detectLevel(global: parsed, profile: "", fpsMode: fps) == level,
               "detectLevel round-trips level=\(level.rawValue) lowLatency=\(lowLatency)")
        expect(SteamPerformancePreset.isLowLatency(global: parsed, profile: "") == lowLatency,
               "isLowLatency round-trips level=\(level.rawValue) lowLatency=\(lowLatency)")
        expect(parsed["pool"] == "1152" && parsed["donor-pool-mb"] == "6144" && parsed["swap-mb"] == "4096"
               && parsed["env.MADEIRA_SWAP_COVERAGE"] == "classic" && text1.contains("# User custom note"),
               "preserves memory/swap settings and comments for level=\(level.rawValue)")
        expect(parsed["env.MADEIRA_PROBES"] == "0" && parsed["env.MADEIRA_FRAME_STATS"] == "0"
               && parsed["env.MADEIRA_LEAN_DIAG"] == "1" && parsed["env.MADEIRA_CEF_VERBOSE"] == "0",
               "disables diagnostic probes for level=\(level.rawValue)")
        expect(parsed["env.MADEIRA_D3D11_GETDATA_BACKOFF"] == "1"
               && parsed["env.MADEIRA_D3D11_MAX_LATENCY"] == (lowLatency ? "1" : "2"),
               "writes Build 106 D3D11 backoff and latency=\(lowLatency ? 1 : 2)")
        expect(text1.components(separatedBy: "env.MADEIRA_PROBES").count == 2,
               "deduplicates repeated keys for level=\(level.rawValue)")

        // Repeated apply is idempotent.
        expect(SteamPerformancePreset.applyGlobal(level: level, lowLatency: lowLatency, at: cfg),
               "second applyGlobal succeeds for level=\(level.rawValue)")
        let text2 = try! String(contentsOf: cfg, encoding: .utf8)
        expect(text2 == text1, "applyGlobal is idempotent for level=\(level.rawValue) lowLatency=\(lowLatency)")
    }
}

// Verify 60 Hz device (has40Cap == false) balanced detection & FPS mapping.
expect(SteamPerformanceLevel.powerSaver.preferredFPSMode(has30Cap: true, has40Cap: false) == 3, "powerSaver 30 FPS when supported")
expect(SteamPerformanceLevel.powerSaver.preferredFPSMode(has30Cap: false, has40Cap: false) == 1, "powerSaver falls back to 60 FPS without 30 cap")
expect(SteamPerformanceLevel.balanced.preferredFPSMode(has30Cap: true, has40Cap: true) == 4, "balanced picks 40 FPS on 120 Hz")
expect(SteamPerformanceLevel.balanced.preferredFPSMode(has30Cap: true, has40Cap: false) == 1, "balanced picks 60 FPS on 60 Hz")
expect(SteamPerformanceLevel.performance.preferredFPSMode(has30Cap: true, has40Cap: true) == 0, "performance picks Display MAX")
expect(SteamPerformanceLevel.maximum.preferredFPSMode(has30Cap: true, has40Cap: true) == 0, "maximum picks Display MAX")

// Verify explicit Madsync (inproc-sync = 1) is never clobbered by MADEIRA_FASTSYNC.
let madsyncCfg = docs.appendingPathComponent("madsync.cfg")
try! "inproc-sync = 1\npool = 1152\n".write(to: madsyncCfg, atomically: true, encoding: .utf8)
expect(SteamPerformancePreset.applyGlobal(level: .maximum, lowLatency: true, at: madsyncCfg), "applyGlobal on Madsync cfg")
let madsyncParsed = MadeiraConfig.parse(try! String(contentsOf: madsyncCfg, encoding: .utf8))
expect(madsyncParsed["inproc-sync"] == "1" && madsyncParsed["env.MADEIRA_FASTSYNC"] == nil,
       "explicit Madsync is preserved without injecting MADEIRA_FASTSYNC")

// Verify Steam profile override cleanup strips stale diagnostic/latency overrides while preserving unrelated FEX keys.
let dirtyProfile = """
# Steam custom profile
env.MADEIRA_FEX_L1_HASH = 1
env.MADEIRA_PROBES = light
env.MADEIRA_FRAME_STATS = 1
env.MADEIRA_D3D11_MAX_LATENCY = 3
env.MADEIRA_FEX_DFE_REUSE = 1
"""
let cleaned = SteamPerformancePreset.cleanedProfileText(dirtyProfile)
let cleanedMap = MadeiraConfig.parse(cleaned)
expect(cleaned.contains("# Steam custom profile")
       && cleanedMap["env.MADEIRA_FEX_L1_HASH"] == "1"
       && cleanedMap["env.MADEIRA_FEX_DFE_REUSE"] == "1",
       "cleanedProfileText preserves comments and unrelated Steam FEX settings")
expect(cleanedMap["env.MADEIRA_PROBES"] == nil
       && cleanedMap["env.MADEIRA_FRAME_STATS"] == nil
       && cleanedMap["env.MADEIRA_D3D11_MAX_LATENCY"] == nil,
       "cleanedProfileText strips stale diagnostic and latency overrides")

let onlyManaged = "env.MADEIRA_PROBES = light\nenv.MADEIRA_FRAME_STATS = 1\n"
expect(SteamPerformancePreset.cleanedProfileText(onlyManaged) == "",
       "cleanedProfileText returns empty string when only managed keys existed")

// Verify Build 108 safe CPU speedup defaults seed once into madeira.cfg, migrate v1 TSO=0 away, and maximum preset writes safe keys.
let cpuCfg = docs.appendingPathComponent("cpu-defaults.cfg")
try! "# mdeck runtime defaults v1\npool = 1152\n# mdeck cpu defaults v1\nenv.FEX_TSOENABLED = 0\nenv.MADEIRA_SRV_DIRECT = 1\n".write(to: cpuCfg, atomically: true, encoding: .utf8)
expect(MadeiraConfig.installMdeckCpuDefaults(at: cpuCfg), "installMdeckCpuDefaults upgrades existing v1 madeira.cfg once")
let cpuText1 = try! String(contentsOf: cpuCfg, encoding: .utf8)
let cpuMap1 = MadeiraConfig.parse(cpuText1)
expect(cpuMap1["pool"] == "1152"
       && cpuMap1["env.FEX_TSOENABLED"] == nil
       && cpuMap1["env.MADEIRA_SRV_DIRECT"] == "2"
       && cpuMap1["env.MADEIRA_CS_X64"] == "1"
       && cpuMap1["env.MADEIRA_TLS_X64"] == "1"
       && cpuMap1["env.DXMT_CLEAR_DISCARD_STORE"] == "1"
       && cpuMap1["env.DXMT_DYN_KEEP"] == "256"
       && cpuMap1["env.DXMT_WAIT_ON_ADDRESS"] == "1"
       && cpuMap1["env.DXMT_RING_OVERSIZE_REUSE"] == "1"
       && cpuMap1["env.DXMT_ZERO_BUFFER_POW2"] == "1"
       && cpuMap1["env.MADEIRA_REG_CACHE"] == "1"
       && cpuMap1["env.MADEIRA_FEX_L1_HASH"] == "1"
       && cpuMap1["env.MADEIRA_FEX_DUAL_CODE_SEGMENTS"] == "1"
       && cpuMap1["env.MADEIRA_FEX_DUAL_OWNER_MIGRATION"] == "1"
       && cpuMap1["env.MADEIRA_FEX_PREVIOUS_CODE"] == "1"
       && cpuMap1["env.MADEIRA_CTX_CPU_AREA"] == "2"
       && cpuText1.components(separatedBy: "env.MADEIRA_SRV_DIRECT").count == 2,
       "installMdeckCpuDefaults writes Build 109–130 safe CPU+FEX+DXMT+reg-cache keys, drops legacy v1 FEX_TSOENABLED=0, and deduplicates SRV_DIRECT")
expect(!MadeiraConfig.installMdeckCpuDefaults(at: cpuCfg), "installMdeckCpuDefaults is idempotent")
// User opt-in after v4 marker stays untouched.
expect(MadeiraConfig.setMany([("env.FEX_TSOENABLED", "0")], at: cpuCfg), "user can still manually opt into FEX_TSOENABLED=0")
expect(!MadeiraConfig.installMdeckCpuDefaults(at: cpuCfg), "subsequent launch does not overwrite user edit")
expect(MadeiraConfig.parse(try! String(contentsOf: cpuCfg, encoding: .utf8))["env.FEX_TSOENABLED"] == "0",
       "user override of FEX_TSOENABLED survives subsequent launches")

// Verify v2 -> v4 upgrade preserves manual FEX_TSOENABLED=0 while seeding Build 109–130 keys.
let v2Cfg = docs.appendingPathComponent("v2-defaults.cfg")
try! "# mdeck cpu defaults v2\nenv.MADEIRA_SRV_DIRECT = 2\nenv.FEX_TSOENABLED = 0\n".write(to: v2Cfg, atomically: true, encoding: .utf8)
expect(MadeiraConfig.installMdeckCpuDefaults(at: v2Cfg), "installMdeckCpuDefaults upgrades v2 to v4 once")
let v2Map = MadeiraConfig.parse(try! String(contentsOf: v2Cfg, encoding: .utf8))
expect(v2Map["env.FEX_TSOENABLED"] == "0"
       && v2Map["env.DXMT_DYN_KEEP"] == "256"
       && v2Map["env.MADEIRA_REG_CACHE"] == "1"
       && v2Map["env.MADEIRA_FEX_L1_HASH"] == "1"
       && v2Map["env.MADEIRA_FEX_DUAL_CODE_SEGMENTS"] == "1"
       && v2Map["env.MADEIRA_FEX_DUAL_OWNER_MIGRATION"] == "1"
       && v2Map["env.MADEIRA_FEX_PREVIOUS_CODE"] == "1"
       && v2Map["env.MADEIRA_CTX_CPU_AREA"] == "2",
       "v2 -> v4 upgrade keeps post-v2 manual FEX_TSOENABLED=0 and seeds Build 109–130 keys")

// Verify v3 -> v4 upgrade preserves explicit user overrides for FEX/CTX keys while seeding only absent ones.
let v3Cfg = docs.appendingPathComponent("v3-defaults.cfg")
try! "# mdeck cpu defaults v3\nenv.MADEIRA_SRV_DIRECT = 2\nenv.MADEIRA_FEX_L1_HASH = 0\nenv.MADEIRA_CTX_CPU_AREA = 1\n".write(to: v3Cfg, atomically: true, encoding: .utf8)
expect(MadeiraConfig.installMdeckCpuDefaults(at: v3Cfg), "installMdeckCpuDefaults upgrades v3 to v4 once")
let v3Text = try! String(contentsOf: v3Cfg, encoding: .utf8)
let v3Map = MadeiraConfig.parse(v3Text)
expect(v3Text.contains("# mdeck cpu defaults v4") && !v3Text.contains("# mdeck cpu defaults v3"),
       "v3 -> v4 replaces v3 marker with v4 marker")
expect(v3Map["env.MADEIRA_FEX_L1_HASH"] == "0"
       && v3Map["env.MADEIRA_CTX_CPU_AREA"] == "1"
       && v3Map["env.MADEIRA_FEX_DUAL_CODE_SEGMENTS"] == "1"
       && v3Map["env.MADEIRA_FEX_DUAL_OWNER_MIGRATION"] == "1"
       && v3Map["env.MADEIRA_FEX_PREVIOUS_CODE"] == "1",
       "v3 -> v4 preserves explicit user overrides and seeds only absent FEX keys")
expect(!MadeiraConfig.installMdeckCpuDefaults(at: v3Cfg), "v3 -> v4 upgrade is idempotent")

// Verify Build 130 Steam base profile inheritance & precedence in MadeiraConfig.applyGame(_:).
let appSupport = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!)
let gameConfigsDir = appSupport.appendingPathComponent("GameConfigs", isDirectory: true)
try! FileManager.default.createDirectory(at: gameConfigsDir, withIntermediateDirectories: true)
let steamBaseFile = gameConfigsDir.appendingPathComponent("steam-base.cfg")
let gameOwnFile = gameConfigsDir.appendingPathComponent("custom-game.cfg")
try! """
pool-low = 1
page-fit = 1
env.MADEIRA_POOL_HEAD_RESERVE_MB = 48
env.MADEIRA_SRW_HANG_KILL_S = 40
env.MADEIRA_FEX_L1_HASH = 1
env.MADEIRA_VRR = 2
env.MADEIRA_FRAMEGEN = 5
""".write(to: steamBaseFile, atomically: true, encoding: .utf8)
try! """
env.MADEIRA_FEX_L1_HASH = 0
env.MADEIRA_GAME_ONLY = 1
env.MADEIRA_VRR = 3
""".write(to: gameOwnFile, atomically: true, encoding: .utf8)

// Case A: Steam base + game entry lines + game's own GameProfile file -> GameProfile > entry lines > Steam base.
MadeiraConfig.stage(profile: try! String(contentsOf: gameOwnFile, encoding: .utf8), steam: try! String(contentsOf: steamBaseFile, encoding: .utf8))
let layeredA = try! MadeiraConfig.applyGame("metalfx-upscale = 1.5\nenv.MADEIRA_SRW_HANG_KILL_S = 60\n")
expect(layeredA["pool-low"] == "1"
       && layeredA["page-fit"] == "1"
       && layeredA["env.MADEIRA_POOL_HEAD_RESERVE_MB"] == "48"
       && layeredA["env.MADEIRA_SRW_HANG_KILL_S"] == "60"
       && layeredA["env.MADEIRA_FEX_L1_HASH"] == "0"
       && layeredA["env.MADEIRA_GAME_ONLY"] == "1"
       && layeredA["metalfx-upscale"] == "1.5",
       "applyGame layers Steam base < entry lines < game GameProfile file")
expect(MadeiraConfig.gameValue("pool-low") == "1"
       && MadeiraConfig.gameValue("env.MADEIRA_SRW_HANG_KILL_S") == "60"
       && MadeiraConfig.gameValue("env.MADEIRA_FEX_L1_HASH") == "0",
       "merged MADEIRA_CFG_GAME file reflects layered precedence on disk")
expect(layeredA["env.MADEIRA_VRR"] == "3" && layeredA["env.MADEIRA_FRAMEGEN"] == "5"
       && MadeiraConfig.graphicsProfileSource("env.MADEIRA_VRR") == .game
       && MadeiraConfig.graphicsProfileSource("env.MADEIRA_FRAMEGEN") == .steamBase,
       "game and Steam graphics settings carry the source of each winning value")

// Case B: One-shot consumption prevents Steam base from leaking to the next launch.
unsetenv("MADEIRA_CFG_GAME")
let cleanNext = try! MadeiraConfig.applyGame(nil)
expect(cleanNext.isEmpty && getenv("MADEIRA_CFG_GAME") == nil,
       "Steam base profile is consumed once and does not leak to subsequent launches")
expect(MadeiraConfig.graphicsProfileSource("env.MADEIRA_VRR") == .none
       && MadeiraConfig.graphicsProfileSource("env.MADEIRA_FRAMEGEN") == .none,
       "graphics profile sources clear at the next launch")

// Case C: Steam base alone (customized game has only picker lines, no GameProfile file).
unsetenv("MADEIRA_CFG_GAME")
MadeiraConfig.stage(steam: try! String(contentsOf: steamBaseFile, encoding: .utf8))
let layeredC = try! MadeiraConfig.applyGame("metalfx-upscale = 1.25\n")
expect(layeredC["pool-low"] == "1"
       && layeredC["env.MADEIRA_POOL_HEAD_RESERVE_MB"] == "48"
       && layeredC["metalfx-upscale"] == "1.25"
       && MadeiraConfig.gameValue("pool-low") == "1",
       "applyGame inherits Steam base even when game has no own GameProfile file")

// Case D: Same URL as MADEIRA_CFG_GAME (Steam.exe itself) takes fast path without duplicating file.
MadeiraConfig.stage(profile: try! String(contentsOf: steamBaseFile, encoding: .utf8))
let selfLaunch = try! MadeiraConfig.applyGame(nil)
expect(selfLaunch["pool-low"] == "1"
       && getenv("MADEIRA_CFG_GAME").map({ String(cString: $0) }) == MadeiraConfig.gameURL?.path,
       "Steam uses a temporary flattened profile")
unsetenv("MADEIRA_CFG_GAME")

// Verify maximum slider preset writes Build 109 safe CPU+DXMT speedup keys without injecting FEX_TSOENABLED=0.
let maxCfg = docs.appendingPathComponent("max-preset.cfg")
try! "pool = 1152\n".write(to: maxCfg, atomically: true, encoding: .utf8)
expect(SteamPerformancePreset.applyGlobal(level: .maximum, lowLatency: true, at: maxCfg), "applyGlobal(.maximum) succeeds")
let maxMap = MadeiraConfig.parse(try! String(contentsOf: maxCfg, encoding: .utf8))
expect(maxMap["env.MADEIRA_SRV_DIRECT"] == "2"
       && maxMap["env.MADEIRA_CS_X64"] == "1"
       && maxMap["env.DXMT_CLEAR_DISCARD_STORE"] == "1"
       && maxMap["env.DXMT_DYN_KEEP"] == "256"
       && maxMap["env.MADEIRA_REG_CACHE"] == "1"
       && maxMap["env.MADEIRA_TLS_X64"] == "1"
       && maxMap["env.FEX_TSOENABLED"] == nil,
       "maximum preset enforces SRV_DIRECT=2, CS_X64=1, TLS_X64=1 while leaving FEX TSO on its safe default")

exit(failed == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "test.swift"
    src.write_text(swift_test.replace('FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first',
                                      'URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]! + "/Documents")'), encoding="utf-8")
    env = os.environ.copy()
    env["HOME"] = tmp
    env["TMPDIR"] = tmp
    env.pop("MADEIRA_DOCS_DIR", None)
    env.pop("CFFIXED_USER_HOME", None)
    res = subprocess.run(["swift", str(src)], env=env)
    check(res.returncode == 0, "Swift runtime checks for SteamPerformancePreset")

# 3. Compile & execute the real LibraryPrefs + GPUCards + BCDLaunch.resolvedGPU / applyExtras logic on host.
prefs_block = extract_block(prefs_src, "enum LibraryPrefs {")
cfg_block = config_src.replace('FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first',
                               'URL(fileURLWithPath: ProcessInfo.processInfo.environment["MDECK_TEST_HOME"]! + "/Documents")')
profile_block = (root / "app/Madeira/GameProfiles.swift").read_text()
cards_body = cards_src.replace("import Foundation", "")
resolved_struct = extract_block(bcd_src, "    struct ResolvedGPU: Equatable {")
resolved_fn = extract_block(bcd_src, "    static func resolvedGPU(for entry: LibraryEntry) -> ResolvedGPU {")
apply_extras_fn = extract_block(bcd_src, "    static func applyExtras(")
apply_japanese_fn = extract_block(bcd_src, "    static func applyJapanese(")
d3d9_card_struct = extract_block(bcd_src, "    struct Card {")
d3d9_older = bcd_src[bcd_src.index("    static let olderNvidia = Card("):bcd_src.index("    ])", bcd_src.index("    static let olderNvidia = Card(")) + 6]

gpu_inherit_test = f'''
import Foundation
import Metal

func L(_ s: String) -> String {{ s }}

{cfg_block}
{profile_block}

struct LibraryEntry {{
    var windowsPath: String
    var desktop: Bool? = nil
    var steamClientAppID: Int? = nil
    var steamAppID: Int? = nil
    var steamUseGlobalSettings: Bool? = nil
    var steamSettingsPath: String? = nil
    var reportNVIDIA: Bool? = nil
    var settingsWindowsPath: String {{ steamSettingsPath ?? windowsPath }}
}}

enum SteamClient {{
    static let settingsWindowsExecutable = "C:\\\\Program Files\\\\Steam Client\\\\Steam.exe"
}}

enum D3D9Identity {{
    static let olderNvidiaName = "NVIDIA GeForce 7900 GS"
{d3d9_card_struct}
{d3d9_older}
}}

{prefs_block}
{cards_body}

enum BCDLaunch {{
{apply_extras_fn}
{apply_japanese_fn}
{resolved_struct}
{resolved_fn}
}}

var failed = 0
func expect(_ cond: Bool, _ what: String) {{
    print((cond ? "PASS: " : "FAIL: ") + what)
    if !cond {{ failed += 1 }}
}}

let steamPath = SteamClient.settingsWindowsExecutable
let gamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Shift At Midnight"
let otherSteamGamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Other Steam Game"
let nonSteamPath = "C:\\\\Games\\\\Standalone\\\\game.exe"

func envStr(_ name: String) -> String? {{
    getenv(name).map {{ String(cString: $0) }}
}}

// Enable NVIDIA on the Steam client entry.
LibraryPrefs.setNvidia(true, for: steamPath)
expect(LibraryPrefs.nvidiaExplicit(steamPath) == true && LibraryPrefs.nvidia(steamPath),
       "Steam client entry has nvidia=true")

// Case 1: Customized Steam game with nvidia == nil inherits Steam nvidia == true and exports DXMT/NVEXT env.
let customizedUnset = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 3722690,
    steamUseGlobalSettings: false,
    steamSettingsPath: gamePath
)
expect(LibraryPrefs.nvidiaExplicit(gamePath) == nil,
       "customized Steam game starts with nvidia unset (nil)")
let gpu1 = BCDLaunch.resolvedGPU(for: customizedUnset)
expect(gpu1.card == nil && gpu1.nvidia && !gpu1.olderNvidia && gpu1.inheritedSteamGPU,
       "customized Steam game with nil nvidia inherits Steam client nvidia=true")
BCDLaunch.applyExtras(avx: false, wineVCRT: false, nvidia: gpu1.nvidia, olderNvidia: gpu1.olderNvidia, card: gpu1.card, profile: nil)
expect(envStr("DXMT_ENABLE_NVEXT") == "1"
       && envStr("DXMT_WSI_MONITOR_IDENTITY") == "1"
       && envStr("DXMT_WSI_MODE_TABLE") == "1"
       && envStr("MADEIRA_DXMT_EXTRA") == "dxgi.customDeviceId=2544",
       "inherited Steam nvidia exports DXMT_ENABLE_NVEXT=1 and dxgi.customDeviceId=2544")

// Case 2: Explicit nvidia == false on customized Steam game stays false (does NOT inherit Steam true).
LibraryPrefs.setNvidia(false, for: gamePath)
expect(LibraryPrefs.nvidiaExplicit(gamePath) == false && !LibraryPrefs.nvidia(gamePath),
       "LibraryPrefs.setNvidia(false) persists explicit false distinct from nil")
let gpu2 = BCDLaunch.resolvedGPU(for: customizedUnset)
expect(gpu2.card == nil && !gpu2.nvidia && !gpu2.olderNvidia && !gpu2.inheritedSteamGPU,
       "customized Steam game with explicit nvidia=false stays false despite Steam nvidia=true")
BCDLaunch.applyExtras(avx: false, wineVCRT: false, nvidia: gpu2.nvidia, olderNvidia: gpu2.olderNvidia, card: gpu2.card, profile: nil)
expect(envStr("DXMT_ENABLE_NVEXT") == nil && envStr("MADEIRA_DXMT_EXTRA") == nil,
       "explicit nvidia=false unsets DXMT_ENABLE_NVEXT and MADEIRA_DXMT_EXTRA")

// Case 3: Legacy entry.reportNVIDIA == false also prevents inheriting Steam nvidia=true.
var legacyOptOut = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 3722690,
    steamUseGlobalSettings: false,
    steamSettingsPath: otherSteamGamePath
)
legacyOptOut.reportNVIDIA = false
let gpu3 = BCDLaunch.resolvedGPU(for: legacyOptOut)
expect(!gpu3.nvidia && !gpu3.inheritedSteamGPU,
       "legacy entry.reportNVIDIA == false does not inherit Steam nvidia=true")

// Case 4: Non-Steam launch (steamClientAppID == nil) is completely unaffected by Steam nvidia=true.
let nonSteam = LibraryEntry(windowsPath: nonSteamPath, steamClientAppID: nil, steamUseGlobalSettings: nil)
let gpu4 = BCDLaunch.resolvedGPU(for: nonSteam)
expect(gpu4.card == nil && !gpu4.nvidia && !gpu4.olderNvidia && !gpu4.inheritedSteamGPU,
       "non-Steam game with unset nvidia is unaffected by Steam nvidia=true")

// Case 5: Desktop entry is unaffected even if steamClientAppID/steamUseGlobalSettings are set.
let desktop = LibraryEntry(
    windowsPath: "C:\\\\windows\\\\explorer.exe",
    desktop: true,
    steamClientAppID: 3722690,
    steamUseGlobalSettings: false,
    steamSettingsPath: otherSteamGamePath
)
let gpu5 = BCDLaunch.resolvedGPU(for: desktop)
expect(gpu5.card == nil && !gpu5.nvidia && !gpu5.inheritedSteamGPU,
       "Desktop entry never inherits Steam nvidia")

// Case 6: Global Steam game card (steamUseGlobalSettings != false, settingsWindowsPath == steamPath) reads Steam directly.
let globalSteam = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 3722690,
    steamUseGlobalSettings: true,
    steamSettingsPath: steamPath
)
let gpu6 = BCDLaunch.resolvedGPU(for: globalSteam)
expect(gpu6.card == nil && gpu6.nvidia && !gpu6.inheritedSteamGPU,
       "global Steam game card uses Steam settings path directly")

// Case 7: Explicit game gpuCard ("apple") overrides Steam nvidia=true.
let cardGamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Apple Card Game"
LibraryPrefs.setGPUCard("apple", for: cardGamePath)
let cardGame = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 9999,
    steamUseGlobalSettings: false,
    steamSettingsPath: cardGamePath
)
let gpu7 = BCDLaunch.resolvedGPU(for: cardGame)
expect(gpu7.card?.id == "apple" && !gpu7.nvidia && !gpu7.olderNvidia && !gpu7.inheritedSteamGPU,
       "explicit game gpuCard wins over Steam nvidia=true")

// Case 8: Steam olderNvidia=true is inherited when game olderNvidia is nil, and blocked by explicit false.
LibraryPrefs.setOlderNvidia(true, for: steamPath)
let olderGamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Older D3D9 Game"
let olderGame = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 22380,
    steamUseGlobalSettings: false,
    steamSettingsPath: olderGamePath
)
let gpu8a = BCDLaunch.resolvedGPU(for: olderGame)
expect(gpu8a.nvidia && gpu8a.olderNvidia && gpu8a.inheritedSteamGPU,
       "customized Steam game with nil olderNvidia inherits Steam olderNvidia=true")
LibraryPrefs.setOlderNvidia(false, for: olderGamePath)
let gpu8b = BCDLaunch.resolvedGPU(for: olderGame)
expect(gpu8b.nvidia && !gpu8b.olderNvidia && gpu8b.inheritedSteamGPU,
       "explicit game olderNvidia=false stays false while unset nvidia still inherits Steam true")

// Case 9: Steam gpuCard is inherited only when game left gpuCard/nvidia/olderNvidia all unset.
LibraryPrefs.setGPUCard("nvidia-rtx3060", for: steamPath)
let unsetCardGamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Unset GPU Card Game"
let unsetCardGame = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 10001,
    steamUseGlobalSettings: false,
    steamSettingsPath: unsetCardGamePath
)
let gpu9a = BCDLaunch.resolvedGPU(for: unsetCardGame)
expect(gpu9a.card?.id == "nvidia-rtx3060" && !gpu9a.nvidia && gpu9a.inheritedSteamGPU,
       "customized Steam game with all GPU prefs nil inherits Steam gpuCard")
LibraryPrefs.setNvidia(false, for: unsetCardGamePath)
let gpu9b = BCDLaunch.resolvedGPU(for: unsetCardGame)
expect(gpu9b.card == nil && !gpu9b.nvidia && !gpu9b.inheritedSteamGPU,
       "explicit game nvidia=false prevents inheriting Steam gpuCard")

// Case 10: When Steam has nvidia=false and no gpuCard, unset customized game stays false.
LibraryPrefs.setGPUCard(nil, for: steamPath)
LibraryPrefs.setNvidia(false, for: steamPath)
LibraryPrefs.setOlderNvidia(false, for: steamPath)
let cleanGamePath = "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\Clean Game"
let cleanGame = LibraryEntry(
    windowsPath: steamPath,
    steamClientAppID: 10002,
    steamUseGlobalSettings: false,
    steamSettingsPath: cleanGamePath
)
let gpu10 = BCDLaunch.resolvedGPU(for: cleanGame)
expect(gpu10.card == nil && !gpu10.nvidia && !gpu10.olderNvidia && !gpu10.inheritedSteamGPU,
       "customized Steam game stays nvidia=false when Steam nvidia=false")

exit(failed == 0 ? 0 : 1)
'''

with tempfile.TemporaryDirectory(prefix="mdeck-steam-nvidia-") as tmp:
    src = Path(tmp) / "test_gpu_inherit.swift"
    src.write_text(gpu_inherit_test, encoding="utf-8")
    res = subprocess.run(["swift", str(src)], env=dict(os.environ, MDECK_TEST_HOME=tmp))
    check(res.returncode == 0, "Swift runtime checks for Steam nvidia/GPU inheritance")

sys.exit(0 if not failures else 1)
