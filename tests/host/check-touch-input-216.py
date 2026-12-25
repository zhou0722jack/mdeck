#!/usr/bin/env python3
"""Exercise the production input paths with a fake clock and captured Linux routes.

Run with --source-only for the wiring checks on hosts without a Swift compiler.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

app = Path(__file__).resolve().parents[2] / "app/Madeira"


def read(name):
    return (app / name).read_text(encoding="utf8")


def between(src, first, last):
    i = src.index(first)
    return src[i:src.index(last, i)]


cv = read("ContentView.swift")
hw = read("HardwareInput.swift")
gz = read("GestureZones.swift")
pad = read("PadOutput.m")
gp = read("GamepadInput.swift")
lib = read("Library.swift")
linux = read("ObeliskLinux.swift")
prefs = read("TouchControlPresets.swift")

assert 'env.MADEIRA_RAW_ABS_DELTA = 1' in read('GameRecommendations.swift')
assert 'installPencilMouse()' in between(cv, "override func didMoveToWindow()", "override func layoutSubviews()")
assert "g.zOffset > 0" in cv and "squeeze.phase == .ended" in cv
assert cv.count("tapClick(pre:") == 5  # declaration, Touch left, absolute right/middle/Pencil, two trackpad taps
for phase in ["Began", "Moved", "Ended", "Cancelled"]:
    body = cv[cv.index("override func touches" + phase):].split("\n    }", 1)[0]
    assert body.index("routeLook(") < body.index("directRelTouch")
assert "if dragPremoveDown != nil { dragPremoveLast" in cv
assert "guard f.lookEpoch == HardwareInput.shared.lookEpoch" in gz
assert 'GamepadInput.sessionEnding' in gz and cv.count('GamepadInput.sessionEnding') >= 2
assert "if let keys = (previous ?? control.action).stickKeys" in cv
assert "GyroTouchGate.shared.set(control.id, down)" in cv
assert "MouseTuning.useLinuxProfile(inputSettings)" in linux
assert linux.index("GamepadInput.endSessionInput()") < linux.index("SessionInput.install(key: nil")

end = pad[pad.index("void madeira_pad_output_session_end(void)"):]
assert "void madeira_pad_output_session_end(void);" in read("PadOutput.h")
assert 'MadeiraConfig.flag("MADEIRA_PAD_OUTPUT_END")' in gp and "madeira_pad_output_session_end()" in gp
assert end.index("g_xinput = g_hid = g_applied_valid = 0") < end.index("winios_hidpad_set_output(&silent)")
assert "winios_pad_output_set_notify(NULL)" in end and "triggers_off(g_slot[0])" in end
assert "i < PAD_SLOTS" in end and "winios_gamepad_set_vibration(i, 0, 0)" in end and "[g_rumble[i] stop]" in end
assert "_want[i] = 0" in pad
finish = lib[lib.index("    private func finish()"):]
assert finish.index("GamepadInput.endSessionInput()") < finish.index("madeira_config_end()")
for src in (lib, linux, cv, read("SteamGames.swift")):
    for match in re.finditer(r"(?m)^ +exit\(0\)", src):
        assert src[:match.start()].rstrip().endswith("GamepadInput.endSessionInput()")

strings = json.loads(read("Localizable.xcstrings"))["strings"]
for label in ["Mouse speed", "Stick as mouse", "Stick speed", "Swap left and right buttons", "Invert X",
              "Invert Y", "Latch (tap on, tap off)", "Also press", "Push point", "When pushed far", "Stick acts as"]:
    assert strings[label]["localizations"]["zh-Hans"]["stringUnit"]["value"]
print("PASS input routing, look and drag precedence, Pencil gates, session exits and translations")

# Build the actual production methods with a deterministic main queue. The assertions
# below check emitted events rather than a second implementation of the state machines.
swift = r'''
import Foundation
typealias CFTimeInterval = Double
#if canImport(CoreGraphics)
import CoreGraphics
#endif
func L(_ s: String) -> String { s }
var nowSeconds: Double = 0
func CACurrentMediaTime() -> Double { nowSeconds }
extension Double { static func now() -> Double { nowSeconds } }
final class DispatchQueue {
    static let main = DispatchQueue()
    var tasks: [(Double, () -> Void)] = []
    func asyncAfter(deadline: Double, execute: @escaping () -> Void) { tasks.append((deadline, execute)) }
    func advance(_ dt: Double) {
        let end = nowSeconds + dt
        while let i = tasks.indices.min(by: { tasks[$0].0 < tasks[$1].0 }), tasks[i].0 <= end {
            let job = tasks.remove(at: i)
            nowSeconds = job.0
            job.1()
        }
        nowSeconds = end
    }
}
enum MadeiraConfig {
    static var values = [String: String]()
    static func gameValue(_ k: String) -> String? { values[k] }
    static func get(_ k: String) -> String? { nil }
    static func flag(_ k: String, fallback: Bool = true) -> Bool { values["env." + k].map { $0 != "0" } ?? fallback }
}
struct InputSettings {
    static var shared = InputSettings()
    var sensRel = 0.25
}
final class HardwareInput {
    static let shared = HardwareInput()
    var readsRawMouse = true, hardwareOwnsRelativeMotion = false, surfaceRelative = true
    func surfacePointerEvent(x: Int32, y: Int32, flags: UInt32, data: UInt32) -> SurfacePointerEvent? {
        SurfacePointerEvent.map(x: x, y: y, flags: flags, data: data, hardwareRelative: hardwareOwnsRelativeMotion)
    }
    func postRelative(_ x: Int32, _ y: Int32) { SessionInput.pointer(x, y, 1, 0) }
}
func winios_post_key(_ v: Int32, _ down: Int32) { fatalError() }
func winios_pointer(_ x: Int32, _ y: Int32, _ flags: UInt32, _ data: UInt32) { fatalError() }
func winios_post_touch_down(_ x: Int32, _ y: Int32) { fatalError() }
func winios_post_touch_move(_ x: Int32, _ y: Int32) { fatalError() }
func winios_post_touch_up(_ x: Int32, _ y: Int32) { fatalError() }
func winios_try_post_text(_ u: UInt32, _ vk: Int32, _ shift: Int32, _ delay: Int32) -> Int32 { fatalError() }
func winios_cancel_text() { fatalError() }

var events = [String]()
func expect(_ wanted: [String], _ line: Int = #line) {
    precondition(events == wanted, "line \(line): \(events) != \(wanted)")
    events.removeAll()
}
SessionInput.install(key: { events.append("k\($0):\($1)") },
                     pointer: { x,y,f,_ in events.append("\(x),\(y):\(f)") },
                     text: nil, cancel: nil)
''' + read("SessionInput.swift") + between(hw, "enum MouseButton:", "/// Callbacks and sampled") + \
    between(hw, "struct MouseTuning:", "final class HardwareInput:") + \
    between(cv, "enum ControlAction: Codable", "final class TouchControlsModel") + \
    between(prefs, "enum GestureZoneKind:", "/// The screen a built-in layout") + r'''
final class MetalBackedView {
    static func toggleKeyboard() {}
    static var cursor = CGPoint(x: 15, y: 25)
''' + between(cv, "    private var pendingTapDown:", "    // Apple Pencil as a mouse") + \
    between(cv, "    private var relCarryX:", "    private var desktopMode:") + \
    between(cv, "    private static func trackpadClickSync()", "    private var directRelLast:") + \
    between(cv, "    private func relativeMove(", "    private func avgPoint(") + r'''
    func test() {
        let clock = DispatchQueue.main
        precondition(Self.tapPremove() == 0.08 && Self.tapClickHold() == 0.06)
        let tap = { self.tapClick(pre: { $0.postSurfaceTouchMove(3,4) },
                                  down: { $0.postSurfaceTouchDown(3,4) }, up: { $0.postSurfaceTouchUp(3,4) }) }
        tap()
        clock.advance(0.079); expect(["3,4:32769"])
        clock.advance(0.002); expect(["3,4:32771"])
        clock.advance(0.060); expect(["3,4:32772"])
        tap(); flushTapUp(cancel: true); clock.advance(1); expect(["3,4:32769"])
        tap(); clock.advance(0.09); tap(); clock.advance(0.09)
        flushTapUp(cancel: true); clock.advance(1)
        expect(["3,4:32769","3,4:32771","3,4:32772","3,4:32769","3,4:32771","3,4:32772"])
        MadeiraConfig.values = ["env.MADEIRA_TAP_PREMOVE_MS":"0", "env.MADEIRA_TAP_CLICK_HOLD":"0",
                                "env.MADEIRA_POINTER_PREMOVE":"0"]
        tap(); expect(["3,4:32771","3,4:32772"])
        precondition(premoveAt(1,2) == nil)
        MadeiraConfig.values = ["env.MADEIRA_TAP_PREMOVE_MS":"NaN", "env.MADEIRA_TOUCH_KEY_MIN_HOLD_MS":"1000"]
        precondition(Self.tapPremove() == 0.08 && Self.tapClickHold() == 0.5)
        postPointer(F_LDOWN); postPointer(F_LUP)
        expect(["15,25:32769", "15,25:2", "15,25:4"])
        MadeiraConfig.values = ["env.MADEIRA_RAW_ABS_DELTA":"1"]
        postPointer(F_RDOWN); postPointer(F_RUP)
        expect(["15,25:32769","-30000,-30000:1","15,25:1","15,25:32769","15,25:8","15,25:16"])
        HardwareInput.shared.readsRawMouse = false
        postPointer(F_LDOWN); expect(["15,25:32769","15,25:2"])
        HardwareInput.shared.readsRawMouse = true
        HardwareInput.shared.hardwareOwnsRelativeMotion = true
        postPointer(F_LDOWN); expect(["0,0:2"])
        HardwareInput.shared.hardwareOwnsRelativeMotion = false
        MadeiraConfig.values["env.MADEIRA_TRACKPAD_CLICK_SYNC"] = "0"
        postPointer(F_LDOWN); expect(["15,25:2"])
        MadeiraConfig.values = [:]
        precondition(directRelativeTouch())
        MouseTuning.useLinuxProfile(["env.MADEIRA_MOUSE_SPEED":"2", "env.MADEIRA_MOUSE_INVERT_Y":"1",
                                     "env.MADEIRA_MOUSE_SWAP_BUTTONS":"1", "env.MADEIRA_DIRECT_RELATIVE_TOUCH":"0"])
        precondition(!directRelativeTouch())
        relativeMove(dx: 1, dy: 1); expect([])
        relativeMove(dx: 1, dy: 1); expect(["1,-1:1"])
        postPointer(F_LDOWN); expect(["15,25:32769","15,25:8"])
        tap(); clock.advance(0.2)
        expect(["3,4:32769","3,4:32777","3,4:32784"])
        MouseTuning.useLinuxProfile(nil)
    }
}
@propertyWrapper final class State<T> {
    var wrappedValue: T
    init(wrappedValue: T) { self.wrappedValue = wrappedValue }
    init() where T: ExpressibleByNilLiteral { wrappedValue = nil }
}
struct GyroTouchGate { static let shared = GyroTouchGate(); func set(_ id: UUID, _ d: Bool) {} }
struct TouchControlsModel { static let shared = TouchControlsModel(); let hapticsEnabled = false }
struct UIImpactFeedbackGenerator {
    enum Style { case light }
    init(style: Style) {}
    func impactOccurred() {}
}
struct TouchControlButton {
    let control: TouchControl
    init(control: TouchControl) { self.control = control }
    func applyStick(_ n: Int, _ q: [Int32]) {}
''' + between(cv[cv.index("struct TouchControlButton: View"):], "    @State private var isDown = false", "    private var solid: Bool") + \
    between(cv, "    private func press(_ down: Bool)", "/// ml645 — the mapping panel.") + r'''
extension TouchControlButton {
    func test() {
        let clock = DispatchQueue.main
        MadeiraConfig.values = [:]
        press(true); press(false)
        if control.latch == true {
            clock.advance(1); expect(["k16:1","0,0:2"])
            press(true); press(false); expect(["0,0:4","k16:0"])
            press(true); cancelPress(); expect(["k16:1","0,0:2","0,0:4","k16:0"])
            MadeiraConfig.values = ["env.MADEIRA_BUTTON_LATCH":"0","env.MADEIRA_TOUCH_KEY_MIN_HOLD_MS":"0"]
            press(true); press(false); expect(["0,0:2","0,0:4"])
        } else {
            clock.advance(0.04); expect(["k16:1","0,0:2"])
            press(true); press(false); clock.advance(0.03)
            expect(["0,0:4","k16:0","k16:1","0,0:2"])
            clock.advance(0.04); expect(["0,0:4","k16:0"])
        }
    }
}
MetalBackedView().test()
var c = TouchControl()
c.extra = .key(0x10)
TouchControlButton(control: c).test()
c.latch = true
TouchControlButton(control: c).test()
print("PASS tap timing and cancellation, raw cursor resync, relative motion, latch, second action and minimum hold")
'''

swift += r'''
enum TouchPadAction { static func sample(_ n: String) -> String { n } }
final class GamepadInput {
    static let shared = GamepadInput()
    var owners = [UUID]()
    func touch(owner: UUID, control: UUID, value: String?) {
        owners.append(owner)
        events.append(value ?? "release")
    }
}
final class GestureZoneView {
    var zone = GestureZone()
    private var carryX = 0.0, carryY = 0.0
    private func pulse(_ action: ControlAction) { fatalError() }
''' + between(gz, "    private struct Finger {", "    private var fingers:") + \
    between(gz, "    // ---- threshold action ----", "    // ---- look ----").replace(
        "ProcessInfo.processInfo.systemUptime", "nowSeconds") + r'''
    func test() {
        MadeiraConfig.values = [:]
        var f = Finger(origin: .zero, last: .zero, began: 0, lookEpoch: 0)
        zone.thresholdAction = .pad("RT")
        updateThreshold(&f, 0.89); expect([])
        updateThreshold(&f, 0.9); expect(["RT"])
        updateThreshold(&f, 0.86); expect([])
        updateThreshold(&f, 0.84); expect(["release"])
        precondition(GamepadInput.shared.owners == [f.thresholdOwner, f.thresholdOwner] && f.owner != f.thresholdOwner)
        MadeiraConfig.values["env.MADEIRA_STICK_THRESHOLD"] = "0"
        updateThreshold(&f, 1.2); expect([])
        nowSeconds = 0
        startMouseStick(0.1, 0)
        precondition(stickTimer == nil)
        zone.mouseInvertX = true
        zone.mouseStickSpeed = 2
        startMouseStick(2, 0)
        precondition(stickTimer != nil)
        nowSeconds += 0.05
        mouseStickTick(); expect(["-90,0:1"])
        nowSeconds += 3  // elapsed time is capped, even after a long stall
        mouseStickTick(); expect(["-90,0:1"])
        stopMouseStick()
        mouseStickTick(); expect([])
        precondition(stickTimer == nil)
    }
}
GestureZoneView().test()
print("PASS threshold hysteresis, independent pad owner, dead zone, speed, inversion and timer cancellation")
'''
assert "import UIKit" not in swift and "import SwiftUI" not in swift
assert swift.count("{") == swift.count("}")
parser = argparse.ArgumentParser()
parser.add_argument("--source-only", action="store_true")
if not parser.parse_args().source_only:
    with tempfile.TemporaryDirectory(prefix="madeira-touch-") as tmp:
        source, exe = Path(tmp) / "main.swift", Path(tmp) / "test"
        source.write_text(swift, encoding="utf8")
        subprocess.run([os.environ.get("SWIFTC", "swiftc"), str(source), "-o", str(exe)], check=True)
        env = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
        subprocess.run([str(exe)], check=True, env=env)
