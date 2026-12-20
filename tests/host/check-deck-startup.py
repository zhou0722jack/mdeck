#!/usr/bin/env python3
"""Exercise native startup with fake downloads; never contacts a server or builds an IPA."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--static-only', action='store_true')
parser.add_argument('--typecheck-ios', action='store_true')
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
startup = (app / 'DeckStartup.swift').read_text()
library = (app / 'Library.swift').read_text()
jit = (app / 'JITSetup.swift').read_text()
project = (root / 'app/Madeira.xcodeproj/project.pbxproj').read_text()
onboarding = (app / 'Onboarding.swift').read_text()

assert not any(name in onboarding + library + jit for name in ['OnboardingModel', 'OnboardingRules', 'OnboardingView', 'Run setup again'])
assert 'struct SteamSettingsSection: View' in onboarding and 'static func dockSession(' in onboarding
assert 'static let launcherChoices: [JITMethod] = [.externalScript, .builtIn]' in jit
assert 'DeckStartupRoot { ContentView() }' in (app / 'MadeiraApp.swift').read_text()
assert 'installAutomatically()' not in (app / 'MadeiraApp.swift').read_text()
assert 'DeckStartup.swift in Sources' in project and 'BootAnimation in Resources' in project
assert '!DeckStartupModel.shared.blocking' in (app / 'SigningRefresh.swift').read_text()
assert '!DeckSteamLaunchPreparation.shared.presented' in (app / 'SigningRefresh.swift').read_text()
home = library[library.index('    var deckSteamHome:'):library.index('    var deckDesktop:')]
assert home.count('Button {') == 3 and 'install: !SteamClient.installed' in home
assert 'steamArchitectureButton(.x86' in home and 'steamArchitectureButton(.x64' in home
assert 'Text("Experimental feature")' in home and 'steamArchitecture = architecture.rawValue' in home
assert 'Label("Steam settings"' in home and 'DeckSettingsRoute(page: .steam)' in home
assert 'LibraryStatus()' not in home and 'enableJIT' not in home and 'Run Steam installer' not in home
assert 'deckDestination != .library && deckDestination != .steam' in library
assert 'DeckBootSettings()' in library and 'DeckComponentSetupView()' in library
assert '@State private var movieFinished = false' in startup
assert 'else if DeckStartupRules.shouldPlayMovie(enabled: movieEnabled, reduced: reduced, finished: movieFinished)' in startup
assert 'DeckBootMovie(sound: soundEnabled) { movieFinished = true }' in startup
assert 'content().onAppear { movieFinished = true }' in startup
assert 'DeckBootMovie(sound: sound) { preview = false }' in startup
assert 'Button("Skip animation")' not in startup
assert '.onTapGesture(count: 2) { movieFinished = true }' in startup
assert '.accessibilityAction(named: Text("Skip animation"))' in startup
assert 'case .graphics:' in (app / 'SettingsPages.swift').read_text()
print('PASS: old onboarding removed, two JIT choices, Steam launch and global settings on home')

for call in ['WineMonoModel.shared.install()', 'VCRedistModel.shared.install()',
             'WineGeckoModel.shared.install()']:
    assert call in startup
assert 'MadeiraDock' not in startup and 'case mono, visualCPP, gecko' in startup
for forbidden in ['runWineFullSequence', 'URLSession', 'setenv(', 'poolSize', 'send_command(']:
    assert forbidden not in startup, forbidden
assert 'isReady(component)' in startup and 'defaults.set(complete, forKey:' in startup
content = (app / 'ContentView.swift').read_text()
gate = content[content.index('    private func launchLibraryEntry('):content.index('    private func launchPreparedLibraryEntry(')]
assert 'SteamClient.owns(entry)' in gate and 'steamPreparation.request(target: SteamClient.windowsExecutable' in gate
assert 'let resolved = SteamClient.entry(install: false, appID: entry.steamClientAppID)' in gate
assert 'SteamClient.prepareSelectedClient(selectedArchitecture)' in gate and 'sessionsThisRun > 0' in gate
assert 'launchPreparedLibraryEntry(resolved, steamRequest: request)' in gate and 'TouchControlsHost.attach()' in gate
assert 'steamPreparation.permitsLaunch(steamRequest)' in content
assert '.fullScreenCover(isPresented: Binding(get: { steamPreparation.presented }' not in content
assert 'DeckSteamPreparationView()' in content
assert 'launch.beginPreparation()' in startup and 'DeckSteamLocalCovers.images()' in startup
assert 'player?.pause()' in startup and 'watchdog?.cancel()' in startup
assert 'view.movieLayer.player = nil' in startup and 'scenePhase == .active' in startup
print('PASS: real verified installers reused; startup has no new Wine, JIT protocol or pool behavior')

manifest = json.loads((root / 'docs/droiddeck-startup-asset.json').read_text())
movie = (app / 'BootAnimation/droiddeck-startup.mp4').read_bytes()
assert hashlib.sha256(movie).hexdigest() == manifest['outputSHA256']
assert b'avc1' in movie and b'mp4a' in movie
assert movie.index(b'moov') < movie.index(b'mdat')
assert (app / 'BootAnimation/LICENSE-DroidDeck.txt').read_bytes() == (app / 'DroidDeckUI/LICENSE-DroidDeck.txt').read_bytes()
assert '6.35' in (app / 'BootAnimation/NOTICE.txt').read_text()
print('PASS: pinned DroidDeck movie, H.264/AAC fast-start container and packaged attribution')
if args.static_only:
    print('SKIP: Swift model execution and iOS typechecking (--static-only)')
    raise SystemExit(0)

model = startup[startup.index('// MARK: - Startup policy'):startup.index('// MARK: - Startup views')]
methods = jit[jit.index('enum JITMethod:'):jit.index('/// Where Built-in')]
fixture = root / 'tests/host/fixtures/DeckStartupStubs.swift'
main = r'''
import Foundation

@main struct Check {
    @MainActor static func wait(_ preparation: DeckComponentPreparation) async {
        for _ in 0..<200 {
            if !preparation.running { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        preconditionFailure("component queue did not finish")
    }
    @MainActor static func main() async {
        for enabled in [false, true] {
            for reduced in [false, true] {
                for finished in [false, true] {
                    precondition(DeckStartupRules.shouldPlayMovie(enabled: enabled, reduced: reduced, finished: finished)
                        == (enabled && !reduced && !finished))
                }
            }
        }
        print("PASS: startup movie only plays when enabled, motion allowed and unfinished")
        let name = "mdeck-startup-fixture-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        func fresh() -> DeckComponentPreparation {
            StartupFixture.reset()
            defaults.removePersistentDomain(forName: name)
            return DeckComponentPreparation(defaults: defaults)
        }
        let target = "C:\\Program Files\\Steam Client\\steam.exe"
        func frame(_ image: String? = nil, visible: Bool = true, drawn: Bool = true,
                   width: Int = 640, height: Int = 480) -> DeckSteamFrame {
            DeckSteamFrame(image: image ?? target, width: width, height: height, visible: visible, drawn: drawn)
        }
        var preparation = fresh()
        let startup = DeckStartupModel()
        precondition(startup.phase == .chooseJIT)
        startup.choose(.automatic)
        precondition(startup.phase == .chooseJIT)
        MadeiraBuiltInJIT.isAvailable = false
        startup.choose(.builtIn)
        precondition(startup.phase == .chooseJIT)
        startup.choose(.externalScript)
        precondition(startup.phase == .ready && StartupFixture.calls.isEmpty)
        precondition(DeckStartupModel().phase == .ready)
        print("PASS: first JIT choice and returning app opens do not download components")

        var launch = DeckSteamLaunchPreparation(preparation: preparation)
        var requests: [UUID] = []
        launch.request(target: target, installer: false) { requests.append($0) }
        launch.request(target: target, installer: false) { requests.append($0) }
        precondition(launch.presented && launch.phase == .components && StartupFixture.calls.isEmpty)
        launch.beginPreparation(); launch.beginPreparation()
        precondition(StartupFixture.calls == DeckSetupComponent.allCases)
        precondition(StartupFixture.active.count == 3 && StartupFixture.peakDownloads == 3)
        launch.returnToLibrary()
        precondition(launch.presented)
        await wait(preparation)
        precondition(preparation.complete && launch.presented && launch.phase == .starting && requests.count == 1)
        let token = requests[0]
        precondition(launch.permitsLaunch(token))
        let began = Date()
        precondition(launch.sessionStarted(UUID(), at: began))
        precondition(launch.awaitingClientImage)
        precondition(launch.phase == .waitingForFrame && launch.presented && !launch.permitsLaunch(token))
        launch.waitingStageShown(at: began)
        for invalid in [
            frame("C:\\windows\\explorer.exe"), frame("C:\\windows\\system32\\conhost.exe"),
            frame("C:\\Program Files (x86)\\Steam\\steam.exe"), frame("C:\\other\\steam.exe"),
            frame(""), frame(visible: false), frame(drawn: false),
            frame(width: 1, height: 1), frame("C:\\Program Files\\Steam Client\\steamapps\\common\\x\\steamwebhelper.exe")
        ] {
            launch.observe([invalid], at: began)
            precondition(launch.presented && launch.phase == .waitingForFrame)
        }
        launch.observe([], at: began.addingTimeInterval(121))
        precondition(launch.presented && launch.phase == .waitingForFrame && launch.slow)
        launch.observe([frame()], at: began.addingTimeInterval(130))
        precondition(launch.presented && launch.phase == .waitingForFrame)
        launch.observe([frame()], at: began.addingTimeInterval(131))
        precondition(launch.presented && launch.phase == .revealing)
        precondition(!launch.awaitingClientImage)
        launch.observe([], at: began.addingTimeInterval(200))
        precondition(launch.presented && launch.phase == .revealing)
        launch.completeReveal(UUID())
        precondition(launch.presented)
        launch.completeReveal(launch.revealID!)
        precondition(!launch.presented && launch.phase == .idle)
        print("PASS: the layer survives long waits, reveals the actual target, and closes only after its fade completes")
        print("PASS: desktop, console, Dock's other Steam, unknown/hidden/undrawn/tiny and game windows cannot close it")

        precondition(DeckSteamFrameRules.accepts(frame("\\??\\C:\\PROGRAM FILES\\STEAM CLIENT\\STEAM.EXE"),
                                               target: target, installer: false))
        precondition(DeckSteamFrameRules.accepts(frame("C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe"),
                                               target: target, installer: false))
        let setup = "C:\\Madeira\\Installers\\SteamSetup.exe"
        precondition(!DeckSteamFrameRules.accepts(frame(setup), target: setup, installer: true))
        precondition(!DeckSteamFrameRules.accepts(frame(), target: setup, installer: true))
        print("PASS: NT/case normalization, same-client CEF ownership and installer exclusion")

        preparation = fresh()
        StartupFixture.failures = [.gecko]
        defaults.set(true, forKey: DeckStartupRules.completeKey)
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        requests = []
        launch.request(target: target, installer: false) { requests.append($0) }
        launch.beginPreparation()
        await wait(preparation)
        precondition(launch.presented && launch.phase == .failed && requests.isEmpty)
        precondition(preparation.readyCount == 2 && !defaults.bool(forKey: DeckStartupRules.completeKey))
        StartupFixture.failures = []; StartupFixture.calls = []
        launch.retry()
        await wait(preparation)
        precondition(StartupFixture.calls == [.gecko] && launch.phase == .starting && requests.count == 1)
        let abandoned = requests[0]
        launch.returnToLibrary()
        precondition(!launch.presented && !launch.permitsLaunch(abandoned))
        requests = []
        launch.request(target: target, installer: false) { requests.append($0) }
        launch.beginPreparation()
        await wait(preparation)
        precondition(requests.count == 1 && requests[0] != abandoned && !launch.permitsLaunch(abandoned))
        precondition(launch.permitsLaunch(requests[0]))
        launch.fail("JIT cancelled")
        precondition(launch.presented && launch.phase == .failed && !launch.permitsLaunch(requests[0]))
        print("PASS: failed component retry, duplicate request suppression and abandoned/failed JIT continuations")

        launch.returnToLibrary()
        preparation = fresh()
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        requests = []
        var clientAttempts = 0
        launch.request(target: target, installer: false, prepareClient: {
            clientAttempts += 1
            if clientAttempts == 1 { throw NSError(domain:"synthetic-client64",code:1) }
        }) { requests.append($0) }
        launch.beginPreparation(); await wait(preparation)
        try? await Task.sleep(nanoseconds: 40_000_000)
        precondition(launch.phase == .failed && requests.isEmpty && clientAttempts == 1)
        launch.retry(); await wait(preparation)
        try? await Task.sleep(nanoseconds: 40_000_000)
        precondition(launch.phase == .starting && requests.count == 1 && clientAttempts == 2)
        launch.returnToLibrary()
        var heldClient: CheckedContinuation<Void,Never>?
        requests = []
        launch.request(target: target, installer: false, prepareClient: {
            await withCheckedContinuation { heldClient = $0 }
            try Task.checkCancellation()
        }) { requests.append($0) }
        launch.beginPreparation(); await wait(preparation)
        try? await Task.sleep(nanoseconds: 40_000_000)
        precondition(launch.phase == .components && launch.setupMessage != nil && requests.isEmpty && heldClient != nil)
        launch.returnToLibrary()
        launch.request(target: target, installer: false) { requests.append($0) }
        launch.beginPreparation(); await wait(preparation)
        precondition(requests.count == 1)
        heldClient?.resume(); heldClient = nil
        try? await Task.sleep(nanoseconds: 40_000_000)
        precondition(requests.count == 1 && launch.phase == .starting)
        launch.returnToLibrary()
        print("PASS: Win64 client preparation stays under the download overlay; failure retries and cancelled/stale downloads cannot launch Wine")

        preparation = fresh()
        WineMonoModel.available = true; WineGeckoModel.available = true
        var joined = 0
        preparation.prepare { if $0 { joined += 1 } }
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        requests = []
        launch.request(target: target, installer: false) { requests.append($0) }
        launch.beginPreparation()
        await wait(preparation)
        precondition(StartupFixture.calls == [.visualCPP] && joined == 1 && requests.count == 1)
        precondition(launch.sessionStarted(UUID()))
        launch.sessionEnded("Wine stopped before frame")
        precondition(launch.presented && launch.phase == .failed && launch.error == "Wine stopped before frame")
        launch.returnToLibrary()
        precondition(!launch.presented)
        print("PASS: shared existing downloads and a session ending before the first frame stay distinct from success")

        preparation = fresh()
        StartupFixture.sessionRunning = true
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        launch.request(target: target, installer: false) { _ in preconditionFailure("active Wine launched") }
        launch.beginPreparation()
        precondition(!preparation.running && launch.phase == .failed && StartupFixture.calls.isEmpty)
        preparation = fresh()
        MadeiraDock.bundled = false; MadeiraDock.clientInstalled = true
        preparation.prepare()
        await wait(preparation)
        precondition(preparation.complete && preparation.readyCount == 3 && StartupFixture.calls == [.mono, .visualCPP, .gecko])
        print("PASS: active Wine sessions cannot prepare; missing Dock never blocks the three required components")

        preparation = fresh()
        WineMonoModel.available = true; WineGeckoModel.available = true
        VCRedistModel.shared.complete = true; MadeiraDock.clientInstalled = true
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        launch.request(target: target, installer: false) { _ in }
        launch.beginPreparation()
        await wait(preparation)
        precondition(StartupFixture.calls.isEmpty && launch.phase == .starting && launch.presented)
        precondition(launch.sessionStarted(UUID()))
        launch.closeRequested()
        precondition(launch.closing && launch.presented && launch.phase == .failed)
        launch.sessionEnded(nil)
        precondition(!launch.presented)
        WineGeckoModel.available = false
        launch.request(target: target, installer: false) { _ in }
        launch.beginPreparation()
        await wait(preparation)
        precondition(StartupFixture.calls == [.gecko])
        print("PASS: cached components still use the animation, explicit close completes safely, and missing files recheck")

        let fast = Date()
        precondition(launch.sessionStarted(UUID(), at: fast))
        launch.observe([frame()], at: fast.addingTimeInterval(10))
        precondition(launch.phase == .waitingForFrame)
        // JIT suspended rendering for ten seconds; count visible waiting time
        // from the view's arrival, not from sessionStarted.
        launch.waitingStageShown(at: fast.addingTimeInterval(10))
        launch.observe([frame()], at: fast.addingTimeInterval(10.1))
        precondition(launch.phase == .waitingForFrame)
        launch.waitingStageShown(at: fast.addingTimeInterval(10.5))
        launch.observe([frame(drawn: false)], at: fast.addingTimeInterval(11))
        precondition(launch.phase == .waitingForFrame)
        launch.observe([frame()], at: fast.addingTimeInterval(11))
        precondition(launch.phase == .waitingForFrame)
        launch.observe([frame()], at: fast.addingTimeInterval(12))
        precondition(launch.phase == .revealing && launch.presented)
        let staleReveal = launch.revealID!
        launch.sessionEnded("Steam exited during fade")
        launch.completeReveal(staleReveal)
        precondition(launch.presented && launch.phase == .failed)
        launch.returnToLibrary()
        launch.request(target: target, installer: false) { _ in }
        launch.completeReveal(staleReveal)
        precondition(launch.presented && launch.phase == .components)
        print("PASS: fast frames cannot skip the visible waiting stage; interrupted and stale fades cannot dismiss another state")

        preparation = fresh()
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        launch.request(target: target, installer: false) { _ in }
        launch.beginPreparation(); await wait(preparation)
        launch.resolvedRoute(installer: true)
        precondition(launch.sessionStarted(UUID(), at: fast) && launch.phase == .installing)
        launch.observe([frame(setup)], at: fast.addingTimeInterval(20))
        launch.observe([frame()], at: fast.addingTimeInterval(21))
        precondition(launch.presented && launch.phase == .installing)
        func status(_ stage: String, code: UInt32 = 0, step: Int = 4, percent: Int = -1, blocked: Int = 0) -> DeckSteamSetupStatus {
            DeckSteamSetupStatus.decode("v1\nstage=\(stage)\nerror=\(code)\n", step:step, percent:percent, blocked:blocked)!
        }
        launch.observeSetup(status("installer",percent:42))
        precondition(launch.setupFraction == 0.42 && launch.phase == .installing)
        launch.observeSetup(status("checking"))
        precondition(launch.presented && launch.phase == .installing && launch.setupFraction == nil)
        launch.observeSetup(status("starting"))
        precondition(launch.phase == .installing)
        launch.observeSetup(status("waiting"),at:fast.addingTimeInterval(25))
        precondition(launch.phase == .waitingForFrame && !launch.installer)
        launch.waitingStageShown(at:fast.addingTimeInterval(25))
        launch.observe([frame(setup)],at:fast.addingTimeInterval(26))
        precondition(launch.phase == .waitingForFrame)
        launch.observe([frame()],at:fast.addingTimeInterval(27))
        launch.observe([frame()],at:fast.addingTimeInterval(28))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)
        precondition(!launch.presented)
        for corrupt in ["", "v1\nstage=checking\nerror=2\n", "v1\nstage=other\nerror=0\n", "v1\nstage=waiting\nerror=0"] {
            precondition(DeckSteamSetupStatus.decode(corrupt,step:0,percent:0,blocked:0) == nil)
        }
        launch.request(target:target,installer:true){_ in};launch.beginPreparation();await wait(preparation)
        precondition(launch.sessionStarted(UUID()))
        launch.observeSetup(status("failed",code:2))
        precondition(launch.phase == .failed && launch.presented)
        launch.observeSetup(status("waiting"))
        precondition(launch.phase == .failed)
        launch.sessionEnded(nil); launch.returnToLibrary()
        launch.request(target:target,installer:true){_ in};launch.beginPreparation();await wait(preparation)
        precondition(launch.sessionStarted(UUID()))
        launch.observeSetup(status("installer",blocked:2))
        precondition(launch.phase == .failed && launch.presented)
        launch.sessionEnded(nil); launch.returnToLibrary()
        launch.request(target:target,installer:true){_ in};launch.beginPreparation();await wait(preparation)
        precondition(launch.sessionStarted(UUID()))
        launch.observeSetup(status("installer",blocked:4))
        precondition(launch.phase == .failed && launch.presented && launch.error?.contains("dialog") == true)
        print("PASS: setup/desktop/early client frames stay covered; only post-exit launch plus Steam's actual image completes; failures do not reveal")
        launch.sessionEnded(nil); launch.returnToLibrary()
        let browserSession = UUID()
        launch.runtimeFailure("synthetic CEF address failure", session: browserSession)
        precondition(launch.presented && launch.phase == .failed && launch.error == "synthetic CEF address failure")
        precondition(!launch.canRetry)
        launch.observe([frame()], at: fast.addingTimeInterval(1000))
        precondition(launch.phase == .failed)
        launch.runtimeFailure("old-session message", session: UUID())
        precondition(launch.error == "synthetic CEF address failure")
        launch.closeRequested()
        launch.runtimeFailure("late failure", session: browserSession)
        precondition(launch.closing && launch.error == "Closing the Steam session…")
        launch.sessionEnded(nil)
        precondition(!launch.presented)
        print("PASS: a post-reveal CEF failure opens an error layer, ignores other sessions/late frames and preserves explicit close")

        // 1. Direct game launch (skipComponents: true)
        preparation = fresh()
        launch = DeckSteamLaunchPreparation(preparation: preparation)
        requests = []
        launch.request(target: "C:\\Games\\Direct\\game.exe", installer: false, kind: .game, title: "Direct Game", skipComponents: true) {
            requests.append($0)
        }
        precondition(launch.presented && launch.kind == .game && launch.skipComponents && launch.title == "Direct Game")
        launch.beginPreparation()
        precondition(StartupFixture.calls.isEmpty && !preparation.running && launch.phase == .starting && requests.count == 1)
        precondition(launch.permitsLaunch(requests[0]) && launch.sessionStarted(UUID(), at: fast))
        precondition(launch.phase == .waitingForFrame)
        launch.waitingStageShown(at: fast)
        launch.observeDirectFrame(ready: true, at: fast.addingTimeInterval(0.2))
        precondition(launch.phase == .waitingForFrame)
        launch.observeDirectFrame(ready: true, at: fast.addingTimeInterval(0.95))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)
        precondition(!launch.presented && launch.phase == .idle)

        // 2. Direct desktop launch & failure before frame
        launch.request(target: "C:\\windows\\explorer.exe", installer: false, kind: .desktop, title: "Desktop", skipComponents: true) { _ in }
        launch.beginPreparation()
        precondition(launch.phase == .starting && launch.sessionStarted(UUID(), at: fast))
        launch.waitingStageShown(at: fast)
        launch.observeDirectFrame(ready: true, at: fast)
        launch.observeDirectFrame(ready: true, at: fast.addingTimeInterval(0.75))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)
        precondition(!launch.presented)
        launch.request(target: "C:\\windows\\explorer.exe", installer: false, kind: .desktop, title: "Desktop", skipComponents: true) { _ in }
        launch.beginPreparation()
        precondition(launch.sessionStarted(UUID(), at: fast))
        launch.sessionEnded(nil)
        precondition(launch.presented && launch.phase == .failed && launch.error != "Steam closed before its first frame appeared. Check the session log.")
        launch.returnToLibrary()

        // Updaters and small progress popups must never complete a Steam start.
        var updating = frame(width: 900, height: 600)
        updating.title = "正在更新 Steam"
        precondition(!DeckSteamFrameRules.accepts(updating, target: target, installer: false))
        var prompt = frame(width: 320, height: 130)
        prompt.title = "Steam Guard"
        precondition(DeckSteamFrameRules.accepts(prompt, target: target, installer: false))
        prompt.title = "Steam 更新失败"
        precondition(DeckSteamFrameRules.accepts(prompt, target: target, installer: false))
        WineMonoModel.available = true; WineGeckoModel.available = true; VCRedistModel.shared.complete = true
        launch.request(target: target, installer: false, kind: .steamGame, title: "Silent Steam Game") { _ in }
        launch.beginPreparation(); await wait(preparation)
        precondition(launch.phase == .starting && launch.sessionStarted(UUID(), at: fast))
        launch.waitingStageShown(at: fast)
        let smallSteam = frame(target, width: 360, height: 140)
        launch.observe([smallSteam], at: fast.addingTimeInterval(1.0))
        launch.observe([smallSteam], at: fast.addingTimeInterval(3.5))
        precondition(launch.phase == .waitingForFrame)
        // Clearing resets the grace window so a brief transient splash does not trigger later.
        launch.observe([], at: fast.addingTimeInterval(3.6))
        launch.observe([smallSteam], at: fast.addingTimeInterval(4.5))
        precondition(launch.phase == .waitingForFrame)
        // Even a persistent progress window stays covered. Timeout permits manual inspection.
        launch.observe([smallSteam], at: fast.addingTimeInterval(8.6))
        launch.observe([smallSteam], at: fast.addingTimeInterval(121))
        precondition(launch.phase == .waitingForFrame && launch.slow)
        launch.showSession(request: launch.requestID)
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)

        // Interactive large CEF dialog (Steam Guard / Sign-in) reveals after minimumVisibleWait.
        launch.request(target: target, installer: false, kind: .steamGame, title: "Silent Steam Game") { _ in }
        launch.beginPreparation(); await wait(preparation)
        precondition(launch.sessionStarted(UUID(), at: fast))
        launch.waitingStageShown(at: fast)
        let largeDialog = frame("C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe", width: 720, height: 500)
        launch.observe([largeDialog], at: fast)
        launch.observe([largeDialog], at: fast.addingTimeInterval(0.75))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)

        // Unowned presents cannot reveal. The visible game must own the Metal surface.
        launch.request(target: target, installer: false, kind: .steamGame, title: "Silent Steam Game") { _ in }
        launch.beginPreparation(); await wait(preparation)
        precondition(launch.sessionStarted(UUID(), at: fast))
        launch.waitingStageShown(at: fast)
        launch.observeDirectFrame(ready: true, at: fast)
        launch.observeDirectFrame(ready: true, at: fast.addingTimeInterval(0.75))
        precondition(launch.phase == .waitingForFrame)
        var metal = frame("C:\\Games\\actual.exe")
        metal.metal = true
        launch.observe([metal], at: fast.addingTimeInterval(1))
        launch.observe([metal], at: fast.addingTimeInterval(2))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)

        // External game GDI frame reveals while Steam helpers/explorer remain ignored.
        precondition(!DeckSteamFrameRules.acceptsExternalGameFrame(frame("C:\\windows\\explorer.exe"), steamTarget: target))
        precondition(!DeckSteamFrameRules.acceptsExternalGameFrame(frame(target), steamTarget: target))
        let extGame = frame("C:\\Program Files\\Steam Client\\steamapps\\common\\Game\\game.exe")
        precondition(DeckSteamFrameRules.acceptsExternalGameFrame(extGame, steamTarget: target))
        launch.request(target: target, installer: false, kind: .steamGame, title: "Silent Steam Game") { _ in }
        launch.beginPreparation(); await wait(preparation)
        precondition(launch.sessionStarted(UUID(), at: fast))
        launch.waitingStageShown(at: fast)
        launch.observe([extGame], at: fast)
        launch.observe([extGame], at: fast.addingTimeInterval(0.75))
        precondition(launch.phase == .revealing)
        launch.completeReveal(launch.revealID!)
        print("PASS: direct game/desktop launches and silent Steam game reveal rules work")
        let live = UUID()
        var expected = UUID(), handoffs = [Bool]()
        launch = DeckSteamLaunchPreparation(preparation: preparation) { request, session, manual in
            guard request == expected && session == live else { return false }
            handoffs.append(manual)
            return true
        }
        for index in 0..<3 {
            let old = expected
            launch.request(target: target, installer: false, skipComponents: true) { expected = $0 }
            launch.clientPreparationProgress("old", fraction: 0.95, request: old)
            precondition(launch.setupMessage == nil)
            launch.beginPreparation()
            precondition(!launch.sessionStarted(live, request: old))
            precondition(launch.sessionStarted(live, request: expected, at: fast))
            launch.sessionEnded("stale", for: UUID())
            launch.waitingStageShown(at: fast)
            if index == 0 {
                launch.observe([updating], at: fast.addingTimeInterval(140))
                launch.showSession(request: old)
                precondition(launch.phase == .waitingForFrame)
                launch.showSession(request: expected)
            } else if index == 1 {
                launch.fail("browser")
                launch.showSession(request: expected)
            } else {
                prompt.title = "Sign in to Steam"
                launch.observe([prompt], at: fast)
                launch.observe([updating], at: fast.addingTimeInterval(1))
                launch.observe([prompt], at: fast.addingTimeInterval(2))
                precondition(launch.phase == .waitingForFrame)
                launch.observe([prompt], at: fast.addingTimeInterval(3))
            }
            precondition(launch.phase == .revealing && handoffs.last == (index != 2))
            let oldFade = launch.revealID!
            launch.runtimeFailure("interrupted", session: live)
            launch.showSession(request: expected)
            launch.completeReveal(oldFade)
            precondition(launch.presented && launch.revealID != oldFade)
            launch.completeReveal(launch.revealID!)
            precondition(!launch.presented)
        }
        precondition(handoffs == [true, true, true, true, false, true])
        for manual in [false, true] {
            let previous = expected
            launch.request(target: target, installer: false, kind: .steamGame, skipComponents: true) { expected = $0 }
            launch.beginPreparation()
            precondition(launch.sessionStarted(live, request: expected, at: fast))
            launch.waitingStageShown(at: fast)
            launch.observeCS2(request: previous, token: 9, state: 2, at: fast)
            launch.observeCS2(request: expected, token: 7, state: 1, at: fast)
            launch.observeCS2(request: expected, token: 7, state: 1, at: fast.addingTimeInterval(9))
            precondition(launch.canRestoreGame && launch.slow && launch.phase == .waitingForFrame)
            launch.showSession(request: previous)
            precondition(launch.phase == .waitingForFrame)
            if manual {
                launch.showSession(request: expected)
            } else {
                for (t, id, state) in [(10,7,2), (11,8,2), (12,8,1), (13,8,2)] {
                    launch.observeCS2(request: expected, token: UInt64(id), state: state,
                                      at: fast.addingTimeInterval(Double(t)))
                    precondition(launch.phase == .waitingForFrame)
                }
                launch.observeCS2(request: expected, token: 8, state: 2, at: fast.addingTimeInterval(14))
            }
            precondition(launch.phase == .revealing && handoffs.last == manual)
            launch.completeReveal(launch.revealID!)
        }
        print("PASS: CS2 manual and automatic handoff, replaced windows, stale request and interrupted frame")
        var watch = CS2ExitWatch()
        let gamePath = "D:\\Game\\bin\\win64\\CS2.exe"
        let running = "R\t0\t120.0\t" + gamePath
        let ended = "E\t0\tc0000005\t0.3\t132.1\t" + gamePath
        precondition(watch.check(ended, now: 100) == nil)
        precondition(watch.check(running, now: 101) == nil)
        precondition(watch.check("E\t0\tc0000005\t46.0\t1.0\t" + gamePath, now: 102) == nil)
        precondition(watch.check(ended + "\nT", now: 103) == nil)
        precondition(watch.check(ended + "\n" + running, now: 104) == nil)
        precondition(watch.check(ended + "\nR\t0\t140.0\tSteam.exe", now: 105) == 0xc0000005)
        print("PASS: 136 exit distinguished from a stalled or incomplete live session")
        for length: CGFloat in [150, 320, 744, 1024, 1366] {
            for fraction: Double in [-9, 0.92, 1.9, .nan, .infinity] {
                let center = HUDLayout.axis(length, 48, 18, 6, fraction, -6)
                precondition(center >= 50 && center <= length - 38)
            }
        }
        print("PASS: manual timeout, failure and login clear synchronously before fade, stale retries and callbacks isolated, HUD clamped on resize")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='mdeck-startup-check-') as directory:
    folder = Path(directory)
    production = folder / 'Production.swift'
    config = (app / 'MadeiraConfig.swift').read_text().replace('FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first',
        'URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()')
    compiler = ['xcrun', 'swiftc'] if sys.platform == 'darwin' else ['swiftc']
    imports = 'import SwiftUI\n' if sys.platform == 'darwin' else 'import Foundation\n'
    production.write_text(imports + config + '\n' + methods + '\n' + model)
    dependencies = folder / 'Dependencies.swift'
    stubs = fixture.read_text()
    if sys.platform != 'darwin':
        # Only the model runs here. Its fixture needs no rendering or Combine publishers.
        stubs = stubs.replace('import SwiftUI', '''import Foundation
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
struct Image {}''').replace('struct JITSetupView: View { var body: some View { EmptyView() } }', '')
    dependencies.write_text(stubs.replace('enum MadeiraConfig { static func all() -> [String: String] { [:] } }', '')
        .replace('var method: JITMethod = .externalScript', 'var method: JITMethod = .externalScript { didSet { ConfigPreferences.standard.set(method.rawValue, forKey: DeckStartupRules.choiceKey) } }'))
    harness = folder / 'Check.swift'
    harness.write_text(main)
    binary = folder / 'check'
    subprocess.run(compiler + ['-parse-as-library', str(production), str(dependencies), str(harness), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
    if args.typecheck_ios:
        method_file = folder / 'JITMethod.swift'
        method_file.write_text('import SwiftUI\n' + methods)
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        sampler = library[library.index('@MainActor enum DeckSteamLocalCovers {'):library.index('\nstruct LibraryView: View {')]
        snapshot = (app / 'LogStore.swift').read_text()
        share = folder / 'PrivateLogShare.swift'
        share.write_text('import SwiftUI\n' + snapshot[snapshot.index('struct PrivateLogShare: View'):])
        sampler_file = folder / 'NativeFrames.swift'
        sampler_file.write_text('import SwiftUI\nimport UIKit\nimport ImageIO\n' + sampler)
        ios_fixture = folder / 'IOSDependencies.swift'
        ui = (app / 'MadeiraApp.swift').read_text().split('@main\nstruct MadeiraApp')[0]
        ios_fixture.write_text(dependencies.read_text().replace('enum DeckSteamLocalCovers { @MainActor static func images() -> [Image] { [] } }', '') + '\n' + ui + '\n' + config)
        bridge = folder / 'NativeBridge.h'
        bridge.write_text('#include "'+str(app / 'Winios/Winios.h')+'"\n#include "'+str(app / 'JITAllocator.h')+'"\n')
        subprocess.run(['xcrun', 'swiftc', '-typecheck', '-sdk', sdk, '-target', 'arm64-apple-ios18.0',
                        '-import-objc-header', str(bridge),
                        str(app / 'DeckStartup.swift'), str(app / 'DeckDesign.swift'), str(app / 'DeckNight.swift'), str(method_file), str(ios_fixture),
                        str(app / 'DeckSteamLoading.swift'), str(app / 'AppEntryJIT.swift'), str(sampler_file),
                        str(share), str(app / 'PrivacyScrub.swift'), str(app / 'LogSlim.swift'), str(app / 'CrashReportsCore.swift')], check=True)
        print('PASS: native loading views, actual window-census C bridge, startup and AVPlayer typechecked against iOS SDK')
print('No IPA build, network download, signing, installation or physical-device test performed.')
