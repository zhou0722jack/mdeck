#!/usr/bin/env python3
"""Offline Wine Linux input/teardown checks with capture sinks at the C ABI boundary."""
from pathlib import Path
import subprocess
import tempfile

app = Path(__file__).resolve().parents[2] / "app/Madeira"
linux = (app / "ObeliskLinux.swift").read_text()
pad = (app / "GamepadInput.swift").read_text()
lib = (app / "Library.swift").read_text()
ea = (app / "EALibrary.swift").read_text()
keymap = (app / "ObeliskLinuxDisplay.swift").read_text().split("enum ObeliskKeyMap {", 1)[1]
routes = linux[linux.index("    @MainActor private func installSessionInput"):linux.index("    private static func prepareSocketDirectory")]
output = pad[pad.index("    private var linuxOutput:"):pad.index("    private func sample()")]
ended = lib[lib.index("    func finishLinuxSession("):lib.index("    private func finish()", lib.index("    func finishLinuxSession("))]
stage = ea[ea.index("        Self.clearEnvironment()", ea.index("    func prepareLaunch(")):ea.index("        startTimer()", ea.index("    func prepareLaunch("))]
cleanup = ea[ea.index("    private func launchEnded()"):ea.index("    // MARK: Sessions", ea.index("    private func launchEnded()"))]
clear = ea[ea.index("    nonisolated static func clearEnvironment()"):ea.index("    /// Everything an EA game needs")]
# The Linux routing teardown also calls the distinct shared gamepad reset.
assert linux.count("GamepadInput.endSessionInput()") == 2
assert linux.replace("GamepadInput.endSessionInput()", "").count("endSessionInput()") == 4
assert linux.count("EALibrary.shared.reconcileSession()") == 3
content = (app / "ContentView.swift").read_text()
assert "defer { EALibrary.shared.reconcileSession() }" in content
start = content[content.index("    private func startWineLinuxEntry("):]
preflight = start[:start.index("        if entry.isAddedByHand")]
assert "LibraryModel.sessionsThisRun == 0" in preflight and "!StikJITHelper.poolTaken" in preflight

summary = (app / 'SessionSummary.swift').read_text()
intervals = summary[summary.index('    static func readIntervals('):summary.index('    private func sample()')]
frames = linux[linux.index('    static func sessionShownFrames()'):linux.index('    private var linuxPointer')]
pacing = lib[lib.index('        if entry.runsOnWineLinux {', lib.index('    func begin(_ entry: LibraryEntry,')):]
pacing = pacing[:pacing.index('        if remember {')]
assert summary.count('ObeliskLinuxSession.sessionShownFrames()') == 3
assert 'SessionSummary.shared.begin(title: entry.title)' in lib

swift = r'''
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
var native = [String]()
func winios_post_key(_ v: Int32, _ down: Int32) { native.append("key") }
func winios_pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) { native.append("pointer") }
func winios_post_touch_down(_ x: Int32, _ y: Int32) { native.append("down") }
func winios_post_touch_move(_ x: Int32, _ y: Int32) { native.append("move") }
func winios_post_touch_up(_ x: Int32, _ y: Int32) { native.append("up") }
func winios_try_post_text(_ u: UInt32, _ vk: Int32, _ shift: Int32, _ delay: Int32) -> Int32 {
    native.append("text"); return 7
}
func winios_cancel_text() { native.append("cancel") }
@_cdecl("winios_gamepad_set_state")
func captureGamepad(_ slot: Int32, _ pad: UnsafePointer<winios_gamepad>?) { native.append("pad") }
enum ObeliskKeyMap {
''' + keymap + r'''
enum MouseTuning {
    static var cleared = false
    static func useLinuxProfile(_ values: [String: String]?) { cleared = values == nil }
}
final class GamepadInput {
    static var resets = 0
    static func endSessionInput() { resets += 1 }
    static let shared = GamepadInput()
    let queue = DispatchQueue(label: "pad")
    var hidActive = true, hidKeepsXInput = true
    func sample() {}
    func send() {
        queue.sync {
            var pad = winios_gamepad()
            pad.connected = 1; pad.buttons = 16385; pad.left_trigger = 7; pad.ry = -28000
            publish(2, &pad)
        }
    }
''' + output + r'''
}
final class Core {
    var pointerEvents = [(Int, Int, UInt32, UInt32)]()
    var changes = [Int32]()
    func hostState(_ i: Int32, _ on: Int32, _ b: UInt16, _ l: UInt8, _ r: UInt8,
                   _ lx: Int16, _ ly: Int16, _ rx: Int16, _ ry: Int16) {
        if on == 1 { precondition(i == 2 && b == 16385 && l == 7 && ry == -28000) }
        changes.append(on == 1 ? 9 : i)
    }
    func pointer(_ x: Double, _ y: Double, _ f: UInt32, _ d: UInt32) {
        pointerEvents.append((Int(x), Int(y), f, d))
    }
}
enum LogTrail {
    static var endings = [String]()
    static func end(_ reason: String, requested: Bool, failed: Bool, shown: Bool) {
        endings.append("\(reason) \(requested) \(failed) \(shown)")
    }
}
func madeira_shown_frame_count() -> UInt64 { 37 }
func madeira_frame_times_us(_ buffer: inout [UInt32], _ cap: Int32, _ window: Int32, _ since: inout UInt32) -> Int32 {
    precondition(cap == 4 && window == 3000)
    buffer[0] = 123; since = 45; return 1
}
final class ProMotionIntent {
    static let shared = ProMotionIntent()
    static var mode: Int32 = -1
    static func apply(mode: Int32) { self.mode = mode }
    func setActive(_ active: Bool) { precondition(active); Self.mode = -2 }
}
final class ThermalPacing {
    static let shared = ThermalPacing()
    var starts = 0
    func begin() { starts += 1 }
}
final class ObeliskLinuxSession {
    var isGameSession = false
    var gameFrames: UInt64 = 73
    func frameTimes(windowMs: UInt32, capacity: Int) -> (intervals: [Double], sinceLast: Double) {
        precondition(windowMs == 3000 && capacity == 4)
        return ([16.625,100.5,-1,Double.nan,44], 9.32)
    }
    func applyPacing(_ entry: Entry) {
''' + pacing + r'''
    }
''' + intervals + frames + r'''
    static let shared = ObeliskLinuxSession()
    var status = "done", restartNotice = ""
    struct Entry { var runsOnWineLinux: Bool; var effectiveFPSMode: Int32 = 3 }
    var activeEntry: Entry?, quitRequested = false, finishes = 0
    func finish() { finishes += 1 }
    var running = false, linuxPointer = CGPoint.zero, linuxKeys = Set<Int32>()
    let desktopSize = CGSize(width: 800, height: 600)
    var core: Core?
    var keys = [String](), text = [String]()
    func key(code: UInt32, down: Bool, modifiers: UInt32) { keys.append("\(code):\(down):\(modifiers)") }
    func typeText(code: UInt32, shift: Bool, text value: String) { text.append(value) }
    func releaseKeys() { keys.append("release") }
    @MainActor func begin(_ loaded: Core) { core = loaded; running = true; installSessionInput(loaded) }
    @MainActor func end() { running = false; endSessionInput() }
''' + routes + ended + r'''
}
struct EAServiceContext {
    let offerID, contentID, title, version, multiplayerID, userID, personaID, displayName, profile, hashVersion: String
}
final class EAService {
    static let shared = EAService()
    var fail = true, running = false
    func start(_ context: EAServiceContext) throws {
        if fail { throw CocoaError(.fileReadUnknown) }
        running = true
    }
    func stop() { running = false }
}
final class EA {
    var launched: String?
    static let environmentNames = ["MADEIRA_TEST_EA_VALUE"]
    func prepare() throws {
        let environment = [Self.environmentNames[0]: "sample"]
        let record = (contentID:"", title:"", version:"", multiplayerID:"")
        let session = (userID:"", personaID:"", displayName:"")
        let id = "test", profile = "", activation = (hashVersion:"", required:false)
''' + stage + "    }\n" + clear + cleanup.replace("private func", "func") + r'''
}
@main enum Check {
    static func drain() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }
    static func standard() {
        SessionInput.key(65, 1); SessionInput.pointer(2, 3, 1, 0)
        SessionInput.touchDown(1,1); SessionInput.touchMove(2,2); SessionInput.touchUp(3,3)
        precondition(SessionInput.text(98,66,0,1) == 7)
        SessionInput.cancelText(); GamepadInput.shared.send()
        precondition(native == ["key","pointer","down","move","up","text","cancel","pad"])
        native.removeAll()
    }
    @MainActor static func main() async throws {
        let core = Core(), session = ObeliskLinuxSession.shared
        standard()
        var buffer = [UInt32](repeating: 0, count: 4), since: UInt32 = 0
        session.applyPacing(.init(runsOnWineLinux: true))
        precondition(ProMotionIntent.mode == -2 && ThermalPacing.shared.starts == 0)
        session.isGameSession = true
        precondition(ObeliskLinuxSession.sessionShownFrames() == 73)
        precondition(ObeliskLinuxSession.readIntervals(&buffer, sinceLastUS: &since) == 4)
        precondition(buffer == [16625,100500,0,0] && since == 9320)
        session.isGameSession = false
        session.applyPacing(.init(runsOnWineLinux: false))
        precondition(ProMotionIntent.mode == 3 && ThermalPacing.shared.starts == 1)
        precondition(ObeliskLinuxSession.sessionShownFrames() == 37)
        precondition(ObeliskLinuxSession.readIntervals(&buffer, sinceLastUS: &since) == 1 && buffer[0] == 123 && since == 45)
        print("PASS Linux and iOS pacing, thermal cap isolation, frame counter and summary units")
        session.begin(core)
        GamepadInput.shared.send()
        SessionInput.key(0x10, 1); SessionInput.key(65, 1)
        SessionInput.cancelText(); SessionInput.key(0x70, 1)
        SessionInput.touchDown(-5,4); SessionInput.touchMove(2,900); SessionInput.touchUp(10,11)
        SessionInput.pointer(-30, 4, 1, 0); SessionInput.pointer(0, 0, 0x800, 120)
        precondition(SessionInput.text(0x4e2d,0,0,1) == 1)
        await drain()
        precondition(session.keys == ["56:true:2", "0:true:2", "release", "122:true:0"])
        precondition(session.text == ["中"] && native.isEmpty && core.changes == [9])
        let p = core.pointerEvents
        precondition(p.count == 5 && p[0] == (0,4,0x8003,0) && p[1] == (2,599,0x8001,0))
        precondition(p[2] == (10,11,0x8004,0) && p[3] == (0,15,1,0) && p[4] == (0,15,0x800,120))
        SessionInput.key(66,1); SessionInput.touchDown(15,15); SessionInput.cancelText()
        _ = SessionInput.text(99,67,0,1)
        session.end()
        precondition(GamepadInput.resets == 1 && MouseTuning.cleared)
        await drain()
        standard()
        precondition(core.pointerEvents.count == 5 && session.text.count == 1 && session.keys.count == 5)
        precondition(session.linuxKeys.isEmpty && core.changes == [9,0,1,2,3])
        print("PASS native → Linux → native, modifiers, Unicode, touch, wheel, four pad disconnects, pending events dropped")
        session.finishLinuxSession(exitCode: 1, shown: false)
        session.activeEntry = .init(runsOnWineLinux: true)
        session.finishLinuxSession(exitCode: 1, shown: false)
        session.quitRequested = true
        session.finishLinuxSession(exitCode: 0, shown: true)
        precondition(session.finishes == 2 && session.restartNotice == "done")
        precondition(LogTrail.endings == ["Wine Linux exit 1 false true false","Wine Linux exit 0 true false true"])
        print("PASS Linux exit status, shown and requested independent of Wine iOS counters")
        let ea = EA(), name = EA.environmentNames[0]
        setenv(name, "previous", 1)
        do { try ea.prepare(); fatalError() } catch {}
        precondition(getenv(name) == nil && ea.launched == nil)
        EAService.shared.fail = false
        try ea.prepare()
        precondition(getenv(name) != nil && EAService.shared.running)
        ea.launchEnded()
        precondition(getenv(name) == nil && !EAService.shared.running)
        print("PASS no EA environment after a failed listener or after session end")
    }
}
'''
with tempfile.TemporaryDirectory() as directory:
    tmp = Path(directory)
    path = tmp / "test.swift"
    path.write_text(swift)
    subprocess.run(["swiftc", "-j1", "-swift-version", "5", "-parse-as-library", "-import-objc-header",
                    app / "Winios/WiniosGamepad.h", app / "SessionInput.swift", path, "-o", tmp / "test"], check=True)
    subprocess.run([tmp / "test"], check=True, timeout=20)
