#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the production window, hit test and launch handoff against simulated UIKit state."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
content = (root / 'app/Madeira/ContentView.swift').read_text()
library = (root / 'app/Madeira/Library.swift').read_text()
window = content[content.index('final class ControlsWindow:'):content.index('/// Follow the actual content window')]
host = content[content.index('@MainActor enum TouchControlsHost'):content.index('struct TouchControlsOverlay:')]
reveal = library[library.index('    @MainActor func revealSession('):library.index('    func toggleLaunchLogs(')]
assert 'makeKey' not in window + host and 'connectedScenes' not in host
assert 'UIApplication.didBecomeActiveNotification' in content and 'UIScene.didActivateNotification' in content
assert 'if let window { TouchControlsHost.bind(window) }' in content
assert 'if !model.startingScreen { LibraryFloatingItem(isMenu: true' in library
assert 'model.menuOwner == owner' in library and 'frame(in: .global)' in library
assert 'touched == 0 ? 15 : 8' in library and '0.6 : 1' in library
assert 'guard jitAttempt == attempt' in content and '!steamPreparation.permitsLaunch(request)' in content
stub = r'''
import Foundation
import CoreGraphics
struct UIEvent {}
struct UIEdgeInsets { static let zero = Self() }
enum Color { case clear }
extension Double { static var normal: Double { 0 } }
class UIView {
    var backgroundColor = Color.clear
    func isDescendant(of root: UIView) -> Bool { self === root }
}
class UIHostingController {
    let view: UIView! = UIView()
    init(rootView: TouchControlsOverlay) {}
}
enum PointerLock { static func register(_ host: UIHostingController) {} }
struct TouchControlsOverlay {}
class UIDevice {
    static let current = UIDevice()
    var isGeneratingDeviceOrientationNotifications = false
    func beginGeneratingDeviceOrientationNotifications() { isGeneratingDeviceOrientationNotifications = true }
}
final class UIWindowScene {
    enum State { case foregroundActive, background, unattached }
    var activationState = State.foregroundActive
    var bounds = CGRect(x: 0, y: 0, width: 1024, height: 744)
    var coordinateSpace: UIWindowScene { self }
    var statusBarManager: UIWindowScene? { self }
    var statusBarFrame: CGRect { .zero }
    var windows = [UIWindow]()
}
@MainActor class UIWindow: UIView {
    var frame = CGRect.zero, windowLevel: Double = 0
    var windowScene: UIWindowScene?
    var rootViewController: UIHostingController?
    var canBecomeKey: Bool { true }
    var isHidden = true, isUserInteractionEnabled = true, alpha = 1.0
    var bounds: CGRect { frame }
    var safeAreaInsets = UIEdgeInsets.zero
    init(windowScene: UIWindowScene) {
        self.windowScene = windowScene
        super.init()
        windowScene.windows.append(self)
    }
    func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isHidden || alpha == 0 || !isUserInteractionEnabled || !bounds.contains(point) { return nil }
        return rootViewController?.view
    }
}
@MainActor class MetalBackedView {
    static var keyboardTarget: MetalBackedView?
    var window: UIWindow?
}
enum ControlPresetsModel { static let enabled = true }
final class TouchControlsModel {
    static let shared = TouchControlsModel()
    var editing = false
    func hitsInteractive(_ p: CGPoint, in bounds: CGRect, topBar: Bool = true) -> Bool { p.x < 50 }
}
class JITCoordinator { static let shared = JITCoordinator(); var showSetup = false }
class DeckSteamLaunchPreparation { static let shared = DeckSteamLaunchPreparation(); var presented = false; var requestID: UUID? }
class LogStore {
    static let shared = LogStore()
    var notes = [String]()
    func log(_ text: String) { notes.append(text) }
    func setDisplayActive(_ value: Bool) {}
}
struct LibraryEntry { let id: UUID; var desktop: Bool?; var steamClientAppID: Int? }
enum DeckSteamNativeFrames {
    static var ends = 0
    static func end() { ends += 1 }
}
struct Transaction { var disablesAnimations = false }
func withTransaction(_ transaction: Transaction, _ body: () -> Void) { body() }
enum SteamClient { static func owns(_ entry: LibraryEntry) -> Bool { true } }
final class LibraryModel {
    static let shared = LibraryModel()
    var current: UUID?, launchRequest: UUID?, startingJIT: UUID?
    var preparing: LibraryEntry?, activeEntry: LibraryEntry?
    var enabled = true, launching = false, menu = false, performance = false
    var launchDismissLogged = false, launchLogs = true, liveLogs = false, launchSlow = true
    var sessionMessage = "Starting…"
    var startingScreen: Bool { launching || preparing != nil }
    var menuButtonRect = CGRect.zero, performanceRect = CGRect.zero
''' + reveal + '\n}\n' + window + host + r'''
@main struct Check {
    @MainActor static func main() {
        let model = LibraryModel.shared, loading = DeckSteamLaunchPreparation.shared
        let web = CGPoint(x: 300, y: 310), menu = CGPoint(x: 940, y: 72)
        let downloading = UIWindowScene(), game = UIWindowScene()
        let content = UIWindow(windowScene: downloading)
        content.isHidden = false
        TouchControlsHost.bind(content)
        precondition(downloading.windows.count == 1)
        loading.presented = true
        TouchControlsHost.attach()
        let first = downloading.windows.last as! ControlsWindow
        precondition(!first.canBecomeKey && first.hitTest(web, with: nil) != nil)
        JITCoordinator.shared.showSetup = true
        precondition(first.hitTest(web, with: nil) == nil)
        first.alpha = 0; first.isHidden = true; first.isUserInteractionEnabled = false
        TouchControlsHost.restore()
        JITCoordinator.shared.showSetup = false
        precondition(first.hitTest(web, with: nil) != nil && first.windowLevel == 101)
        print("PASS simulated first install, JIT sheet passthrough, foreground repair, non-key overlay")
        let surface = UIWindow(windowScene: game)
        surface.isHidden = false
        MetalBackedView.keyboardTarget = MetalBackedView()
        MetalBackedView.keyboardTarget?.window = surface
        TouchControlsHost.restore()
        let live = game.windows.last as! ControlsWindow
        precondition(live !== first && first.isHidden && first.rootViewController == nil && !live.canBecomeKey)
        let session = UUID(), request = UUID()
        loading.requestID = request
        model.activeEntry = LibraryEntry(id: session, steamClientAppID: 730)
        model.current = session; model.launchRequest = request; model.startingJIT = session
        model.preparing = model.activeEntry; model.launching = true
        precondition(!model.revealSession(request: UUID(), session: session, manual: true))
        precondition(!model.revealSession(request: request, session: UUID(), manual: false))
        precondition(model.startingScreen)
        precondition(DeckSteamNativeFrames.ends == 0)
        precondition(model.revealSession(request: request, session: session, manual: true))
        precondition(DeckSteamNativeFrames.ends == 1)
        precondition(!model.startingScreen && !model.launchSlow && !model.launchLogs && model.startingJIT == nil)
        precondition(live.hitTest(web, with: nil) != nil)
        loading.presented = false
        model.menuButtonRect = CGRect(x: 916, y: 48, width: 48, height: 48)
        precondition(live.hitTest(web, with: nil) == nil && live.hitTest(menu, with: nil) != nil)
        precondition(live.hitTest(CGPoint(x: 10, y: 170), with: nil) != nil)
        model.menu = true
        precondition(live.hitTest(web, with: nil) != nil)
        model.menu = false
        game.bounds = CGRect(x: 0, y: 0, width: 744, height: 1024)
        TouchControlsHost.restore()
        precondition(live.frame == game.bounds && live.hitTest(menu, with: nil) == nil)
        model.menuButtonRect = CGRect(x: 660, y: 100, width: 48, height: 48)
        precondition(live.hitTest(CGPoint(x: 675, y: 119), with: nil) != nil)
        print("PASS simulated scene switch, stale requests, manual handoff, login hit test, menu and rotation")
        game.activationState = .background
        TouchControlsHost.bind(content)
        precondition(live.isHidden)
        game.activationState = .foregroundActive
        TouchControlsHost.restore()
        let back = game.windows.last as! ControlsWindow
        precondition(!back.isHidden && !back.canBecomeKey && back.hitTest(web, with: nil) == nil)
        model.launching = true
        precondition(model.revealSession(request: request, session: session, manual: false) && !model.startingScreen)
        for _ in 0..<100 { TouchControlsHost.note("restore") }
        precondition(LogStore.shared.notes.count == 24 && !LogStore.shared.notes.joined().contains(session.uuidString))
        print("PASS simulated background / re-entry, automatic handoff and limited state-only diagnostics")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='mdeck-hud-') as folder:
    src = Path(folder) / 'Harness.swift'
    src.write_text(stub)
    exe = Path(folder) / 'check'
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', str(src), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
