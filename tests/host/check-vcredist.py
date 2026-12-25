#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Microsoft's Visual C++ runtime, taken out of Microsoft's installers on the device
(app/Madeira/VCRedist.swift, app/Madeira/CabinetReader.c, docs/LIBRARY.md).

Checks:
  * the pins: two packages (x64, x86) on download.visualstudio.microsoft.com over https,
    each URL carrying its own SHA-256, sizes and version set;
  * the wiring: first-launch component preparation, the Settings section behind
    the switch, the bridge's x86 overlay and its switch, the bridging header, the Xcode
    project entries for the three new files, the catalog entries, no Wine session anywhere;
  * compiled with the host C compiler and swiftc (CabinetReader.c, zlib, and the
    Foundation-only part of VCRedist.swift): version parsing and comparison, the entry-name
    rule, PE facts on synthetic bytes, the staging install, and, when the pinned installers
    are in the cache or can be downloaded (MADEIRA_VCREDIST_CACHE, default
    ~/.cache/madeira-tests), the real extraction: every expected DLL, the right machine, a
    signature directory, the pinned version, installedVersion() over the result.
Skips the compiled part without swiftc or a C compiler unless --require-swift.
"""
from pathlib import Path
import hashlib, os, re, shutil, subprocess, sys, tempfile, urllib.request

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
failures = 0

def require(cond, what):
    global failures
    print(("ok   " if cond else "FAIL ") + what)
    if not cond: failures += 1

def block(src, start, end="\n}\n"):
    i = src.index(start)
    return src[i:src.index(end, i) + len(end)]

redist = (APP / "VCRedist.swift").read_text(encoding="utf-8")
onboarding = (APP / "Onboarding.swift").read_text(encoding="utf-8")
library = (APP / "Library.swift").read_text(encoding="utf-8")
bridge = (APP / "WineProcessBridge.m").read_text(encoding="utf-8")
header = (APP / "Madeira-Bridging-Header.h").read_text(encoding="utf-8")
project = (ROOT / "app/Madeira.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
catalog = (APP / "ConfigCatalog.generated.swift").read_text(encoding="utf-8")

# ------------------------------------------------------------------ static: the pins
pins = block(redist, "enum VCRedistPin {")
packages = re.findall(r'arch: "(x64|x86)", title: "([^"]+)",\s*url: URL\(string: "([^"]+)"\)!,\s*sha256: "([0-9a-f]{64})", bytes: ([0-9_]+), entrySuffix: "([^"]+)"\)', pins)
require(len(packages) == 2 and {p[0] for p in packages} == {"x64", "x86"}, "two packages, x64 and x86")
pinned = {}
for arch, title, url, sha, size, suffix in packages:
    pinned[arch] = (url, sha, int(size.replace("_", "")), suffix)
    require(url.startswith("https://download.visualstudio.microsoft.com/download/pr/") and url.endswith(f"/VC_redist.{arch}.exe"),
            f"{arch}: a versioned https URL on download.visualstudio.microsoft.com")
    require(sha.upper() in url, f"{arch}: the URL carries the pinned SHA-256")
    require(int(size.replace("_", "")) > 10_000_000, f"{arch}: a plausible size")
    require(suffix == (".dll_amd64" if arch == "x64" else ".dll_x86"), f"{arch}: the cabinet entry suffix")
version = re.search(r'static let version = "(14\.\d+\.\d+\.\d+)"', pins)
require(version is not None and 'static let host = "download.visualstudio.microsoft.com"' in pins, "the host and the version are pinned")
require(redist.count('"vcruntime140_1.dll"') >= 2 and 'arch == "x86" ? dllNames.filter { $0 != "vcruntime140_1.dll" }' in redist,
        "x86 expects no vcruntime140_1.dll (Microsoft ships none)")

# ------------------------------------------------------------------ static: wiring
startup = (APP / "DeckStartup.swift").read_text()
require('case .visualCPP: VCRedistModel.shared.install()' in startup,
        "first launch prepares Visual C++ through the verified installer")
require('VCRedistModel.shared.refresh()' in startup and 'return VCRedistModel.shared.complete' in startup,
        "first launch verifies the installed runtime and skips existing files")
require("VCRedistSettingsSection()" in library and "VCRedistModel.enabled" in library, "Settings: the section, behind the switch")
require('MadeiraConfig.flag("MADEIRA_VCREDIST")' in redist, "the feature switch is read through MadeiraConfig.flag")
for forbidden in ["runWineFullSequence", "launchRequest", "wine_process_start", "MADEIRA_EXE", "install.cmd", "startSetupSession"]:
    require(forbidden not in redist, f"VCRedist.swift: no {forbidden} (no Wine session)")
require("wine_process_is_running() == 0" in block(redist, "    func install() {") and "wine_process_is_running() == 0" in block(redist, "    func remove() {"),
        "install and remove refuse while a session runs")
require('#include "CabinetReader.h"' in header, "the bridging header exposes the cabinet reader")
require('getenv("MADEIRA_VCREDIST_X86")' in bridge and "madeira_overlay_vcruntime32(fm, prefix);" in bridge, "the bridge overlays Documents/vcruntime32 into syswow64, behind its switch")
overlay = block(bridge, "static void madeira_overlay_vcruntime32(NSFileManager *fm, NSString *prefix)")
require('@"vcruntime32"' in overlay and "drive_c/windows/syswow64" in overlay and "createSymbolicLinkAtPath" in overlay, "the x86 overlay links into syswow64")
require(bridge.index("madeira_link_syswow64(fm, prefix, bundlePath);") < bridge.index("madeira_overlay_vcruntime32(fm, prefix);"),
        "the x86 overlay runs after the syswow64 farm links, so removing the folder restores the builtins")
require('stringByAppendingPathComponent:@"vcruntime"];' in bridge, "the x64 folder is the bridge's existing Documents/vcruntime source")
for ident, count in (("A1000712 /* VCRedist.swift in Sources */", 2), ("A2000712 /* VCRedist.swift */", 3),
                     ("A1000713 /* CabinetReader.c in Sources */", 2), ("A2000713 /* CabinetReader.c */", 3), ("A2000714 /* CabinetReader.h */", 2)):
    require(project.count(ident) == count, f"Xcode project: {ident.split('/*')[1].split('*/')[0].strip()} ({count} mentions)")
require('key: "env.MADEIRA_VCREDIST"' in catalog and 'key: "env.MADEIRA_VCREDIST_X86"' in catalog, "catalog: both switches")
require(not re.search(r'LogStore.shared.log\([^\n]*\\\((account|token|signIn|url|path)', redist), "no account, token or path in a log line")

# ------------------------------------------------------------------ compiled
if "--static-only" in sys.argv:
    print("SKIP: compiled installer checks (--static-only)")
    sys.exit(1 if failures else 0)

SWIFTC = os.environ.get("SWIFTC") or shutil.which("swiftc") or str(Path.home() / ".local/share/swiftly/bin/swiftc")
CC = os.environ.get("CC") or shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")
if not Path(SWIFTC).exists() or not CC:
    if "--require-swift" in sys.argv:
        require(False, "swiftc and a C compiler available")
    else:
        print("SKIP compiled checks: no swiftc or C compiler")
else:
    cache = Path(os.environ.get("MADEIRA_VCREDIST_CACHE") or Path.home() / ".cache/madeira-tests")
    cache.mkdir(parents=True, exist_ok=True)
    installers = {}
    for arch, (url, sha, size, _) in pinned.items():
        target = cache / f"VC_redist.{arch}.exe"
        if not target.exists() or target.stat().st_size != size:
            try:
                print(f"downloading {url}")
                with urllib.request.urlopen(url, timeout=120) as r, open(target, "wb") as f:
                    shutil.copyfileobj(r, f)
            except Exception as e:  # noqa: BLE001
                print(f"SKIP real installer {arch}: {e}")
                continue
        digest = hashlib.sha256(target.read_bytes()).hexdigest()
        if target.stat().st_size == size and digest == sha:
            installers[arch] = target
        else:
            require(False, f"{arch}: the cached installer matches the pin ({target.stat().st_size} bytes, sha256 {digest[:16]}...)")

    # This optional real-archive exercise never runs guest code.
    if "MADEIRA_DX_REDIST" in os.environ:
        package = Path(os.environ["MADEIRA_DX_REDIST"])
        assert package.stat().st_size == 100_275_120
        assert hashlib.sha256(package.read_bytes()).hexdigest() == "053f76dcbb28802e23341b6a787e3b0791c0fa5c8d4d011b1044172dbf89c73b"
    slice_ = redist[redist.index("// MARK: - Pin"):redist.index("// MARK: - Model")]
    # Compile the real nested-CAB reader plus the side-effect free runtime selectors.
    slice_ += redist[redist.index("enum XAudio2Pin {"):redist.index("    /// The batch lines that install")] + "}\n"
    profiles = (APP / "GameProfiles.swift").read_text()
    if sys.platform == "darwin":
        # Compile the real Files importer and its hash reader without invoking a game or installer.
        stage = redist[redist.index("    /// Verify the staged bytes"):redist.index("    /// The installer inside drive_c:")]
        mono = (APP / "WineMono.swift").read_text()
        sha = mono[mono.index("    static func sha256("):mono.index("    /// The path under the runtime folder")]
        slice_ += "import CryptoKit\n" + "enum WineMonoInstaller {\n" + sha + "}\n"
        slice_ += "extension PhysXInstaller {\n" + stage + "}\n"

    slice_ += "enum GameProfile {\n" + profiles[profiles.index("    static func parse("):profiles.index("    /// True when")] + "}\n"
    auto = redist[redist.index("@MainActor enum RuntimesAuto {"):]
    slice_ += "enum RuntimesAuto {\n" + auto[auto.index("    enum Part:"):auto.index("    /// env.MADEIRA_RUNTIMES_AUTO")]
    slice_ += auto[auto.index("    static let retrySeconds"):auto.index("    private static var started")]
    slice_ += auto[auto.index("    static func wanted("):auto.index("    /// Called once")] + "}\n"
    launch = (APP / "LibraryBCD.swift").read_text()
    slice_ += launch[launch.index("enum RuntimeLaunch {"):launch.index("    static func folders(for entry:")]
    slice_ += launch[launch.index("    static func isUnreal("):launch.index("    static func prepare(_ dirs:")] + "}\n"
    checks = r'''
import Foundation
var failures = 0
func expect(_ c: Bool, _ what: String) { print((c ? "ok   " : "FAIL ") + what); if !c { failures += 1 } }
@main struct Checks {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        let packages = VCRedistPin.packages
        expect(packages.map(\.arch) == ["x64", "x86"] && VCRedistPin.totalBytes == packages.map(\.bytes).reduce(0, +)
               && VCRedistPin.totalMegabytes > 30, "packages and sizes")
        expect(VCRedistPin.dllNames.count == 14 && VCRedistPin.expectedNames("x64").count == 14 && VCRedistPin.expectedNames("x86").count == 13,
               "14 names for x64, 13 for x86")
        expect(VCRedistInstaller.versionParts("v14.44.35211.00") == [14, 44, 35211, 0] && VCRedistInstaller.versionParts("installed") == nil, "version parsing")
        expect(VCRedistInstaller.atLeastPinned("14.44.35211.0") && VCRedistInstaller.atLeastPinned("14.50.1.0")
               && !VCRedistInstaller.atLeastPinned("14.42.34433.0") && !VCRedistInstaller.atLeastPinned("x"), "at least the pinned version")
        expect(VCRedistInstaller.dllName(entry: "MSVCP140.dll_amd64", package: packages[0]) == "msvcp140.dll"
               && VCRedistInstaller.dllName(entry: "msvcp140.dll_amd64", package: packages[1]) == nil
               && VCRedistInstaller.dllName(entry: "mfc140chs.dll_amd64", package: packages[0]) == nil
               && VCRedistInstaller.dllName(entry: "vcruntime140_1.dll_x86", package: packages[1]) == nil
               && VCRedistInstaller.dllName(entry: "vcomp140.dll_x86", package: packages[1]) == "vcomp140.dll", "entry names: suffix, architecture, wanted set")

        // Synthetic PE: MZ header, PE signature, x64 machine, PE32+ optional header with a security directory, VS_FIXEDFILEINFO.
        var pe = Data(count: 0x400)
        pe[0] = 0x4D; pe[1] = 0x5A; pe[0x3c] = 0x80
        pe[0x80] = 0x50; pe[0x81] = 0x45; pe[0x84] = 0x64; pe[0x85] = 0x86
        pe[0x98] = 0x0b; pe[0x99] = 0x02
        let security = 0x80 + 24 + 112 + 4 * 8
        pe[security + 4] = 0x10
        pe[0x200] = 0xBD; pe[0x201] = 0x04; pe[0x202] = 0xEF; pe[0x203] = 0xFE
        pe[0x208] = 0x2C; pe[0x209] = 0x00; pe[0x20A] = 0x0E; pe[0x20B] = 0x00   // 14.44
        pe[0x20C] = 0x00; pe[0x20D] = 0x00; pe[0x20E] = 0x8B; pe[0x20F] = 0x89   // 35211.0
        let facts = VCRedistInstaller.peFacts(pe)
        if let input = env["MADEIRA_DX_REDIST"] {
            let source = URL(fileURLWithPath: input)
            for audio in [false, true] {
                let dlls = try DXNativesInstaller.extract(installer: source, bases: DXNativesPin.defaults, audio: audio)
                let names = audio ? XAudio2Pin.names : DXNativesPin.defaults.map { $0 + ".dll" }
                for arch in ["x86", "x64"] {
                    expect(Set(dlls[arch]!.keys) == Set(names), "\(arch) LZX payload: \(names)")
                }
            }
        }
        expect(facts == VCRedistInstaller.PEFacts(machine: 0x8664, signed: true, version: "14.44.35211.0"), "PE facts: machine, signature directory, version")
        expect(VCRedistInstaller.peFacts(Data("not a program".utf8)) == nil, "not a PE")
        expect((try? VCRedistInstaller.check(pe, name: "x.dll", package: packages[0])) != nil
               && (try? VCRedistInstaller.check(pe, name: "x.dll", package: packages[1])) == nil, "check: the architecture must match")

        // Staging install into a temporary folder, then the version read back.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vcredist-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        expect(XAudio2Installer.arch(ofCabinet: "Jun2010_XAudio_x64.cab") == "x64"
               && XAudio2Installer.arch(ofCabinet: "Aug2009_XAudio_x64.cab") == nil, "XAudio2 cabinet version")
        let bases = DXNativesPin.bases(extra: "d3dx9_36.DLL, d3dx9_36; kernel32 d3dx10_bad")
        expect(bases == DXNativesPin.defaults + ["d3dx9_36"], "extra DirectX names are restricted to the expected families")
        expect(DXNativesInstaller.wanted(cabinet: "Jun2010_d3dx9_43_x86.cab", bases: bases)?.arch == "x86", "DirectX cabinet architecture")
        expect((try? XAudio2Installer.check(pe, name: "xaudio2_7.dll", arch: "x86")) == nil, "audio PE rejects wrong machine")
        for package in PhysXPin.all {
            expect(PhysXPin.identify(bytes: package.bytes, sha256: package.sha256)?.id == package.id,
                   "local installer identification uses both pinned fields")
            expect(PhysXPin.identify(bytes: package.bytes + 1, sha256: package.sha256) == nil &&
                   PhysXPin.identify(bytes: package.bytes, sha256: String(repeating: "0", count: 64)) == nil,
                   "wrong size or digest does not select an installer")
        }
        #if canImport(Darwin)
        let invalid = tmp.appendingPathComponent("PhysX.exe")
        let temporary = tmp.appendingPathComponent("staged")
        try Data("not an installer".utf8).write(to: invalid)
        expect((try? PhysXInstaller.stageImport(from: invalid, to: temporary)) == nil
               && !FileManager.default.fileExists(atPath: temporary.path), "Files import rejects wrong size before copying")
        let handle = try FileHandle(forWritingTo: invalid)
        try handle.truncate(atOffset: UInt64(PhysXPin.legacy.bytes))
        try handle.close()
        expect((try? PhysXInstaller.stageImport(from: invalid, to: temporary)) == nil,
               "Files import rejects the right length with the wrong SHA-256")
        #endif
        let wanted = PhysXInstaller.wanted(gameConfig: "env.MADEIRA_PHYSX = 1\nenv.MADEIRA_PHYSX_LEGACY = 1\nenv.MADEIRA_PHYSX = 0")
        expect(wanted.count == 1 && wanted[0].isPackage, "PhysX Legacy choice survives a separate system opt-out")
        expect(RuntimesAuto.wanted(missing: Set(RuntimesAuto.Part.allCases), removed: [.wineMono],
                                   tried: [.visualCpp: 5], now: 86405, xaudio2: false, visualCpp: true) == [.visualCpp],
               "auto download respects removal, optional audio and per-part retry date")
        expect(RuntimesAuto.wanted(missing: [.wineMono], removed: [], tried: [.wineMono: 10],
                                   now: 86405, xaudio2: true, visualCpp: true).isEmpty, "no retry within a day")
        let dirs = RuntimeLaunch.folders(root: tmp, program: "MyGame\\Binaries\\Win64\\Game.exe")
        expect(!RuntimeLaunch.isUnreal(dirs), "a shipping path alone does not request VC markers")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("MyGame/Engine/Extras"), withIntermediateDirectories: true)
        expect(RuntimeLaunch.isUnreal(dirs), "Unreal Engine detected between Steam install root and selected program")
        expect(RuntimeLaunch.folders(root: tmp, program: "../Other/game.exe").count == 1, "no proxy search above game root")
        let folder = tmp.appendingPathComponent("vcruntime", isDirectory: true)
        var files: [String: Data] = [:]
        for name in VCRedistPin.expectedNames("x64") { files[name] = pe }
        try VCRedistInstaller.install(files, into: folder)
        try VCRedistInstaller.install(files, into: folder)   // replaces an existing folder in one step
        expect(VCRedistInstaller.installedVersion(in: folder, package: packages[0]) == "14.44.35211.0"
               && VCRedistInstaller.installedVersion(in: folder, package: packages[1]) == nil
               && !FileManager.default.fileExists(atPath: folder.path + ".new"), "staged install, read back by architecture")

        // The real installers, when the host has them.
        for package in packages {
            guard let path = env["MADEIRA_VCREDIST_" + package.arch.uppercased()] else { print("SKIP real extraction " + package.arch); continue }
            var seen = 0.0
            let found = try VCRedistInstaller.extract(installer: URL(fileURLWithPath: path), package: package) { seen = $0 }
            let names = Set(VCRedistPin.expectedNames(package.arch))
            expect(Set(found.keys) == names && seen == 1, "\(package.arch): every expected DLL came out of the installer")
            let machine: UInt16 = package.arch == "x86" ? 0x14c : 0x8664
            expect(found.values.allSatisfy { data in
                let f = VCRedistInstaller.peFacts(data); return f?.machine == machine && f?.signed == true && f?.version == VCRedistPin.version
            }, "\(package.arch): machine, signature directory and the pinned version on every DLL")
            let out = tmp.appendingPathComponent("real-" + package.arch, isDirectory: true)
            try VCRedistInstaller.install(found, into: out)
            if package.arch == "x64", let stage = env["MADEIRA_VC_BUNDLE_FIXTURE"] {
                try FileManager.default.copyItem(at: out, to: URL(fileURLWithPath: stage))
            }
            expect(VCRedistInstaller.installedVersion(in: out, package: package) == VCRedistPin.version, "\(package.arch): the installed folder reads back the pinned version")
        }
        try? FileManager.default.removeItem(at: tmp)
        if failures > 0 { print("FAILURES: \(failures)"); exit(1) }
        print("PASS: all Visual C++ runtime Swift checks")
    }
}
'''
    with tempfile.TemporaryDirectory(prefix="madeira-vcredist-") as tmp:
        tmp = Path(tmp)
        (tmp / "redist.swift").write_text("import Foundation\n" + slice_)
        (tmp / "checks.swift").write_text(checks)
        cc = subprocess.run([CC, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-I", str(APP), "-c", str(APP / "CabinetReader.c"), "-o", str(tmp / "cab.o")],
                            capture_output=True, text=True)
        if cc.returncode != 0:
            print(cc.stderr[-3000:])
            require(False, "CabinetReader.c compiles with -Wall -Wextra -Werror")
        else:
            build = subprocess.run([SWIFTC, "-parse-as-library", "-swift-version", "5", "-import-objc-header", str(APP / "CabinetReader.h"),
                                    "-o", str(tmp / "check"), str(APP / "Localization.swift"), str(tmp / "redist.swift"), str(tmp / "checks.swift"), str(tmp / "cab.o"), "-lz"],
                                   capture_output=True, text=True)
            if build.returncode != 0:
                print(build.stderr[-4000:])
                require(False, "the pin, PE, cabinet and install code compiles with the cabinet reader")
            else:
                env = {**os.environ, **{f"MADEIRA_VCREDIST_{a.upper()}": str(p) for a, p in installers.items()}}
                extracted = tmp / "extracted"
                env["MADEIRA_VC_BUNDLE_FIXTURE"] = str(extracted)
                run = subprocess.run([str(tmp / "check")], capture_output=True, text=True, env=env)
                print(run.stdout.rstrip())
                if run.stderr.strip(): print(run.stderr[-2000:])
                require(run.returncode == 0, "compiled checks pass")
                if run.returncode == 0 and "x64" in installers:
                    dest = tmp / "app/Madeira/x86_64-vcruntime"
                    select = [sys.executable, ROOT / "tools/build/vcruntime.py", dest, "--select-from", extracted]
                    for name, cab in [("mfc140.dll", "mfc140.dll_amd64"), ("mfc140u.dll", "F_CENTRAL_mfc140u_x64")]:
                        (extracted / name).rename(extracted / cab)
                    subprocess.run(select, check=True)
                    require(len(list(dest.glob("*.dll"))) == 14, "all CRT and MFC files selected from pinned Microsoft x64 payload")
                    subprocess.run(["bash", ROOT / "tools/build/prepare-vcruntime.sh"], check=True, env=dict(env, ROOT=str(tmp)))
                    dll = extracted / "mfc140.dll_amd64"
                    good = dll.read_bytes()
                    arm = bytearray(good)
                    offset = int.from_bytes(arm[60:64], "little") + 4
                    arm[offset:offset+2] = bytes.fromhex("64aa")
                    for reason, data in [("missing", None), ("wrong machine", arm), ("truncated", good[:1024])]:
                        if data is None: dll.unlink()
                        else: dll.write_bytes(data)
                        bad = subprocess.run(select, capture_output=True, text=True)
                        require(bad.returncode != 0 and "mfc140.dll" in bad.stderr and (dest / "mfc140.dll").read_bytes() == good,
                                f"{reason} MFC rejected without overwriting the previous DLL")

if failures:
    print(f"FAIL: check-vcredist ({failures} failure(s))")
    sys.exit(1)
print("PASS: check-vcredist; device execution still required")
