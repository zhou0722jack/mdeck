// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVFoundation
import UIKit

// MARK: - Startup policy

enum HUDLayout {
    static func axis(_ length: CGFloat, _ size: CGFloat, _ start: CGFloat, _ end: CGFloat,
                     _ fraction: Double, _ drag: CGFloat) -> CGFloat {
        guard length > size else { return max(0, length / 2) }
        let margin = size / 2 + 8
        let low = start + margin, high = length - end - margin
        guard low <= high, fraction.isFinite, drag.isFinite else { return length / 2 }
        return min(high, max(low, length * CGFloat(fraction) + drag))
    }
}

enum DeckSetupComponent: String, CaseIterable, Identifiable {
    case mono, visualCPP, gecko
    var id: String { rawValue }
}

enum DeckStartupRules {
    static let choiceKey = "madeiraJITMethod"
    static let completeKey = "deck.startup.componentsReady"
    static let movieKey = "deck.startup.movie"
    static let soundKey = "deck.startup.sound"

    static func validChoice(_ value: String?) -> Bool {
        value == "externalScript" || value == "builtIn"
    }

    static func complete(_ ready: Set<DeckSetupComponent>) -> Bool {
        Set(DeckSetupComponent.allCases).isSubset(of: ready)
    }
}

// MARK: - Component preparation

@MainActor final class DeckComponentPreparation: ObservableObject {
    static let shared = DeckComponentPreparation()

    enum State: Equatable {
        case waiting
        case working(String, Double?)
        case ready
        case failed(String)
    }

    @Published private(set) var states: [DeckSetupComponent: State] = [:]
    @Published private(set) var running = false
    private let defaults: UserDefaults
    private var completions: [(Bool) -> Void] = []
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var readyCount: Int { states.values.filter { $0 == .ready }.count }
    var complete: Bool { DeckStartupRules.complete(Set(states.compactMap { $0.value == .ready ? $0.key : nil })) }
    var available: Bool { DeckSetupComponent.allCases.allSatisfy { isReady($0) } }
    var loadingFraction: Double? {
        var total = 0.0
        for component in DeckSetupComponent.allCases {
            switch states[component] ?? .waiting {
            case .ready: total += 1
            case .working(_, let fraction):
                guard let fraction else { return nil }
                total += min(1, max(0, fraction))
            case .waiting: return nil
            case .failed: break
            }
        }
        return total / Double(DeckSetupComponent.allCases.count)
    }

    func prepare(completion: @escaping (Bool) -> Void = { _ in }) {
        if running { completions.append(completion); return }
        guard LibraryModel.shared.current == nil, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            for component in DeckSetupComponent.allCases {
                states[component] = .failed(L("End the current session before preparing components."))
            }
            completion(false)
            return
        }
        running = true
        completions.append(completion)
        states = Dictionary(uniqueKeysWithValues: DeckSetupComponent.allCases.map { ($0, .waiting) })
        LogStore.shared.log("[deck-components] concurrent preparation started")
        // Each installer owns a separate destination. Start every missing
        // component before awaiting any download; existing work is joined.
        for component in DeckSetupComponent.allCases {
            if isReady(component) { states[component] = .ready; continue }
            if !isBusy(component) { start(component) }
        }
        Task {
            var pending = Set(DeckSetupComponent.allCases.filter { states[$0] != .ready })
            while !pending.isEmpty {
                for component in pending {
                    if isBusy(component) {
                        states[component] = progress(component)
                    } else {
                        states[component] = isReady(component) ? .ready
                            : .failed(failure(component) ?? L("Component preparation did not finish. Try again."))
                        pending.remove(component)
                    }
                }
                if !pending.isEmpty {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            running = false
            defaults.set(complete, forKey: DeckStartupRules.completeKey)
            LogStore.shared.log("[deck-components] preparation ready=\(readyCount)/\(DeckSetupComponent.allCases.count)")
            let callbacks = completions
            completions.removeAll()
            let success = complete
            for callback in callbacks { callback(success) }
        }
    }

    private func isReady(_ component: DeckSetupComponent) -> Bool {
        switch component {
        case .mono: return WineMonoModel.available
        case .visualCPP:
            VCRedistModel.shared.refresh()
            return VCRedistModel.shared.complete
        case .gecko: return WineGeckoModel.available
        }
    }

    private func start(_ component: DeckSetupComponent) {
        switch component {
        case .mono: WineMonoModel.shared.install()
        case .visualCPP: VCRedistModel.shared.install()
        case .gecko: WineGeckoModel.shared.install()
        }
    }

    private func isBusy(_ component: DeckSetupComponent) -> Bool {
        switch component {
        case .mono: return WineMonoModel.shared.busy
        case .visualCPP: return VCRedistModel.shared.busy
        case .gecko: return WineGeckoModel.shared.busy
        }
    }

    private func progress(_ component: DeckSetupComponent) -> State {
        switch component {
        case .mono:
            switch WineMonoModel.shared.phase {
            case .downloading(let value): return .working(L("Downloading Wine Mono…"), value)
            case .installing(let value): return .working(L("Unpacking and verifying…"), value)
            case .idle: return .waiting
            }
        case .visualCPP:
            switch VCRedistModel.shared.phase {
            case .downloading(let value): return .working(L("Downloading Visual C++…"), value)
            case .installing(let value): return .working(L("Unpacking and verifying…"), value)
            case .idle: return .waiting
            }
        case .gecko: return .working(L("Downloading Wine Gecko…"), WineGeckoModel.shared.progress)
        }
    }

    private func failure(_ component: DeckSetupComponent) -> String? {
        switch component {
        case .mono: return WineMonoModel.shared.error
        case .visualCPP: return VCRedistModel.shared.error
        case .gecko: return WineGeckoModel.shared.error
        }
    }
}

@MainActor final class DeckStartupModel: ObservableObject {
    static let shared = DeckStartupModel()
    enum Phase { case chooseJIT, ready }
    @Published private(set) var phase: Phase
    private let defaults: ConfigPreferences
    var blocking: Bool { phase != .ready }

    init(defaults: ConfigPreferences = .standard) {
        self.defaults = defaults
        phase = DeckStartupRules.validChoice(defaults.string(forKey: DeckStartupRules.choiceKey)) ? .ready : .chooseJIT
    }

    func choose(_ method: JITMethod) {
        guard phase == .chooseJIT, JITMethod.launcherChoices.contains(method) else { return }
        guard method != .builtIn || MadeiraBuiltInJIT.isAvailable else { return }
        JITCoordinator.shared.method = method
        phase = .ready
    }
}

struct DeckSteamFrame: Equatable {
    var image: String
    var width: Int
    var height: Int
    var visible: Bool
    var drawn: Bool
    var title = ""
    var metal = false
}

// Wine keeps ended children across launches. Require the current run's
// observed live image and an exit later than that observation.
struct CS2ExitWatch {
    private var livePath: String?
    private var observed: TimeInterval?
    mutating func check(_ report: String, now: TimeInterval) -> UInt32? {
        var exit: UInt32?
        for row in report.split(separator: "\n") {
            let fields = row.split(separator: "\t")
            guard fields.first != "T", fields.first != "U" else { return nil }
            guard let image = fields.last else { continue }
            let path = DeckSteamFrameRules.path(String(image))
            guard path.hasSuffix("\\game\\bin\\win64\\cs2.exe") else { continue }
            if fields.count == 4 && fields[0] == "R" {
                observed = now
                livePath = path
                return nil
            }
            if fields.count == 6 && fields[0] == "E", path == livePath,
               let observed, let age = Double(fields[3]), age >= 0, age <= now - observed + 0.1 {
                exit = UInt32(fields[2], radix: 16)
            }
        }
        return exit
    }
}

enum DeckSteamFrameRules {
    private static let steamAndSystemHelpers: Set<String> = [
        "steam.exe", "steamwebhelper.exe",
        "explorer.exe", "conhost.exe", "cmd.exe", "services.exe", "svchost.exe",
        "wineboot.exe", "winedevice.exe", "plugplay.exe", "rpcss.exe", "tabtip.exe",
        "steamerrorreporter.exe", "steambootstrap.exe", "steamsetup.exe",
        "gldriverquery.exe", "gldriverquery64.exe", "vulkandriverquery.exe", "vulkandriverquery64.exe"
    ]

    static func path(_ value: String) -> String {
        var result = value.lowercased().replacingOccurrences(of: "/", with: "\\")
        if result.hasPrefix("\\??\\") || result.hasPrefix("\\\\?\\") { result.removeFirst(4) }
        return result
    }

    static func accepts(_ frame: DeckSteamFrame, target: String, installer: Bool) -> Bool {
        guard frame.visible, frame.drawn, frame.width >= 160, frame.height >= 90 else { return false }
        let image = path(frame.image), expected = path(target)
        guard !image.isEmpty, !expected.isEmpty, !installer, let slash = expected.lastIndex(of: "\\") else { return false }
        let directory = String(expected[...slash])
        let folder = directory.hasSuffix("steam client32\\") ? "cef.win7" : "cef.win64"
        let helper = image == directory + "bin\\cef\\" + folder + "\\steamwebhelper.exe"
        guard helper || image == expected else { return false }
        let text = frame.title.lowercased()
        // Errors and verification prompts can be smaller than the login UI.
        if ["error", "failed", "fatal", "sign in", "log in", "login", "steam guard", "confirmation",
            "错误", "失败", "登录", "令牌", "确认", "验证码", "需要验证"].contains(where: text.contains) { return true }
        if ["updat", "installing", "checking", "verifying", "downloading", "extracting", "bootstrap",
            "更新", "安装", "检查", "正在验证", "下载", "解压", "%"].contains(where: text.contains) { return false }
        return helper ? frame.width >= 440 && frame.height >= 280 : frame.width >= 600 && frame.height >= 400
    }

    static func acceptsExternalGameFrame(_ frame: DeckSteamFrame, steamTarget: String) -> Bool {
        guard frame.visible, frame.drawn || frame.metal, frame.width >= 160, frame.height >= 100 else { return false }
        let image = path(frame.image)
        guard !image.isEmpty, let last = image.split(separator: "\\").last else { return false }
        let exe = String(last)
        guard !exe.isEmpty, !steamAndSystemHelpers.contains(exe), !image.contains("\\windows\\"),
              !image.contains("\\madeira\\installers\\") else { return false }
        let client = path(steamTarget)
        if let slash = client.lastIndex(of: "\\") {
            let folder = String(client[...slash])
            if image.hasPrefix(folder) && !image.hasPrefix(folder + "steamapps\\") { return false }
        }
        return true
    }
}

struct DeckSteamSetupStatus {
    enum Stage: String { case installer, checking, starting, waiting, failed }
    var stage: Stage
    var code: UInt32
    var step: Int
    var percent: Int
    var blocked: Int
    static func decode(_ text: String, step: Int, percent: Int, blocked: Int) -> Self? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 4, lines[0] == "v1", lines[3].isEmpty,
              lines[1].hasPrefix("stage="), lines[2].hasPrefix("error="),
              let stage = Stage(rawValue: String(lines[1].dropFirst(6))),
              let code = UInt32(lines[2].dropFirst(6)), stage == .failed || code == 0 else { return nil }
        return Self(stage: stage, code: code, step: step, percent: percent, blocked: blocked)
    }
    var failure: String? {
        if stage == .failed { return LF("Steam preparation failed (%@). Check the log.", String(code)) }
        guard stage == .installer else { return nil }
        switch blocked {
        case 1: return L("Steam setup reached an unknown page. Check the log.")
        case 2: return L("Steam setup is not using the expected installation folder. Check the log.")
        case 3: return L("Steam setup controls could not be updated. Check the log.")
        case 4: return L("Steam setup is waiting on a confirmation or error dialog. Export the log to read the message.")
        default: return nil
        }
    }
    var message: String {
        switch stage {
        case .installer:
            if step >= 5 { return L("Finishing Steam setup…") }
            if step == 4 { return L("Installing Steam files…") }
            return L("Preparing the Steam installation…")
        case .checking: return L("Steam setup closed. Checking the client…")
        case .starting: return L("Starting Steam with compatibility options…")
        case .waiting: return L("Waiting for Steam's first frame…")
        case .failed: return failure ?? L("Steam could not start. Check the log.")
        }
    }
}

/// One continuous loading layer: components -> Steam/JIT startup -> a real
/// visible frame from this client's window. No movie-duration or global-frame
/// counter can complete a request, and stale JIT completions cannot launch it.
@MainActor final class DeckSteamLaunchPreparation: ObservableObject {
    static let shared = DeckSteamLaunchPreparation { request, session, manual in
        LibraryModel.shared.revealSession(request: request, session: session, manual: manual)
    }
    enum Phase: Equatable { case idle, components, starting, installing, waitingForFrame, revealing, failed }
    enum LaunchKind: Equatable { case steam, steamGame, game, desktop }
    @Published private(set) var presented = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var kind: LaunchKind = .steam
    @Published private(set) var title: String?
    @Published private(set) var coverFile: String?
    @Published private(set) var skipComponents = false
    @Published private(set) var error: String?
    @Published private(set) var installer = false
    @Published private(set) var startedAt = Date()
    @Published private(set) var closing = false
    @Published private(set) var slow = false
    @Published private(set) var setupMessage: String?
    @Published private(set) var setupFraction: Double?
    private(set) var launchOrigin: CGRect = .zero
    private var launchOriginUpdatedAt: Date?
    private let preparation: DeckComponentPreparation
    private var launch: ((UUID) -> Void)?
    private var prepareClient: (@MainActor () async throws -> Void)?
    private var clientPreparationTask: Task<Void, Never>?
    private(set) var requestID: UUID?
    private let revealSession: (UUID, UUID, Bool) -> Bool
    private var preparationStarted = false
    private var target = ""
    private var session: UUID?
    private var waitingSince = Date()
    private var waitingVisibleSince: Date?
    private var firstFrameSeenAt: Date?
    private var gameWindow: UInt64?
    private var gameSubmittedAt: Date?
    @Published private(set) var canRestoreGame = false
    private(set) var revealID: UUID?
    var canRetry: Bool { launch != nil && session == nil }
    var awaitingClientImage: Bool {
        presented && !closing && (phase == .starting || phase == .waitingForFrame)
    }
    // Keep the waiting stage visible after both its view and a real target
    // frame arrive. The main JIT pool can suspend the whole process, so elapsed
    // time since session startup cannot establish that this stage was painted.
    static let minimumVisibleWait: TimeInterval = 0.7
    static let revealDuration: TimeInterval = 0.45
    static let frameSlowAfter: TimeInterval = 120

    init(preparation: DeckComponentPreparation? = nil,
         revealSession: @escaping (UUID, UUID, Bool) -> Bool = { _, _, _ in true }) {
        self.preparation = preparation ?? .shared
        self.revealSession = revealSession
    }

    func request(target: String, installer: Bool,
                 kind: LaunchKind = .steam,
                 title: String? = nil,
                 coverFile: String? = nil,
                 skipComponents: Bool = false,
                 prepareClient: (@MainActor () async throws -> Void)? = nil,
                 launch: @escaping (UUID) -> Void) {
        guard !presented else { return }
        requestID = UUID()
        self.target = target
        self.installer = installer
        self.kind = kind
        self.title = title
        self.coverFile = coverFile
        self.skipComponents = skipComponents
        self.launch = launch
        self.prepareClient = prepareClient
        error = nil
        closing = false
        slow = false
        setupMessage = nil; setupFraction = nil
        startedAt = Date()
        session = nil
        waitingVisibleSince = nil
        firstFrameSeenAt = nil
        preparationStarted = false
        phase = .components
        presented = true
    }

    func recordLaunchOrigin(_ rect: CGRect) {
        guard !rect.isEmpty else { return }
        launchOrigin = rect
        launchOriginUpdatedAt = Date()
    }

    func clearLaunchOrigin() {
        launchOrigin = .zero
        launchOriginUpdatedAt = nil
    }

    func activeLaunchOrigin(maxAge: TimeInterval = 4.0) -> CGRect {
        guard !launchOrigin.isEmpty, let updatedAt = launchOriginUpdatedAt,
              Date().timeIntervalSince(updatedAt) <= maxAge else { return .zero }
        return launchOrigin
    }

    func beginPreparation() {
        guard presented, phase == .components, !preparationStarted else { return }
        preparationStarted = true
        prepare()
    }

    func retry() {
        guard presented, phase == .failed, session == nil, !preparation.running else { return }
        requestID = UUID()
        error = nil
        slow = false
        closing = false
        setupMessage = nil; setupFraction = nil
        phase = .components
        prepare()
    }

    private func prepare() {
        let id = requestID
        if skipComponents {
            startAfterPreparation(id)
            return
        }
        preparation.prepare { [weak self] success in
            guard let self, self.presented, self.phase == .components, self.requestID == id else { return }
            if success {
                if let prepareClient = self.prepareClient {
                    self.setupMessage = L("Downloading and verifying Steam…")
                    self.clientPreparationTask = Task { @MainActor [weak self] in
                        guard let self else { return }
                        defer { if self.requestID == id { self.clientPreparationTask = nil } }
                        do {
                            try await prepareClient()
                            try Task.checkCancellation()
                            guard self.presented, self.phase == .components, self.requestID == id else { return }
                            self.setupMessage = nil; self.setupFraction = nil
                            self.startAfterPreparation(id)
                        } catch {
                            guard self.presented, self.phase == .components, self.requestID == id else { return }
                            LogStore.shared.log("[steam-loading] client preparation failed: " + error.localizedDescription)
                            self.fail(error.localizedDescription)
                        }
                    }
                } else { self.startAfterPreparation(id) }
            } else {
                self.fail(L("Some components could not be prepared. Retry the missing downloads."))
            }
        }
    }

    func clientPreparationProgress(_ message: String, fraction: Double, request: UUID?) {
        guard presented, requestID == request, phase == .components, !closing else { return }
        setupMessage = message
        setupFraction = min(1, max(0, fraction))
    }

    private func startAfterPreparation(_ id: UUID?) {
        phase = .starting
        LogStore.shared.log("[steam-loading] components ready; starting session")
        if let id { launch?(id) }
    }

    func permitsLaunch(_ id: UUID) -> Bool {
        presented && phase == .starting && requestID == id
    }

    func resolvedRoute(installer: Bool) {
        guard presented, phase == .starting else { return }
        self.installer = installer
    }

    @discardableResult func sessionStarted(_ id: UUID, request: UUID? = nil, at date: Date = .now) -> Bool {
        guard presented, phase == .starting, request == nil || request == requestID else { return false }
        session = id
        waitingSince = date
        gameWindow = nil
        gameSubmittedAt = nil
        canRestoreGame = false
        waitingVisibleSince = nil
        firstFrameSeenAt = nil
        phase = installer ? .installing : .waitingForFrame
        LogStore.shared.log(installer ? "[steam-loading] setup controller started; installer remains covered" : "[steam-loading] waiting for target window first frame")
        return true
    }

    func observeSetup(_ status: DeckSteamSetupStatus?, at date: Date = .now) {
        guard presented, phase == .installing, let status else { return }
        if let failure = status.failure { fail(failure); return }
        setupMessage = status.message
        setupFraction = status.stage == .installer && status.step == 4 && (0...100).contains(status.percent)
            ? Double(status.percent) / 100 : nil
        if status.stage == .waiting {
            installer = false
            setupMessage = nil; setupFraction = nil
            waitingSince = date; waitingVisibleSince = nil; firstFrameSeenAt = nil
            phase = .waitingForFrame
            LogStore.shared.log("[steam-loading] installer exited; client launched; waiting for Steam image")
        }
    }

    func waitingStageShown(at date: Date = .now) {
        guard presented, phase == .waitingForFrame, waitingVisibleSince == nil else { return }
        waitingVisibleSince = date
    }

    private var slowMessage: String {
        kind == .steam
            ? L("Steam is taking longer than expected. Still waiting for its first frame…")
            : L("The session is taking longer than expected. Still waiting for its first frame…")
    }

    private func noteFrameSeenAndRevealIfReady(at date: Date, logMessage: String) {
        if firstFrameSeenAt == nil { firstFrameSeenAt = date }
        guard let waitingVisibleSince, let firstFrameSeenAt,
              date.timeIntervalSince(max(waitingVisibleSince, firstFrameSeenAt)) >= Self.minimumVisibleWait else { return }
        beginReveal(manual: false, message: logMessage)
    }

    func observeDirectFrame(ready: Bool, at date: Date = .now) {
        guard presented, phase == .waitingForFrame else { return }
        guard kind == .game || kind == .desktop else { return }
        if ready {
            noteFrameSeenAndRevealIfReady(at: date, logMessage: "[steam-loading] target first frame received; revealing session beneath loading layer")
        } else {
            firstFrameSeenAt = nil
            guard !slow, date.timeIntervalSince(waitingSince) >= Self.frameSlowAfter else { return }
            slow = true
            error = slowMessage
        }
    }

    func observe(_ frames: [DeckSteamFrame], at date: Date = .now) {
        guard presented, phase == .waitingForFrame else { return }
        let matched = frames.contains {
            DeckSteamFrameRules.accepts($0, target: target, installer: installer)
                || (kind == .steamGame && DeckSteamFrameRules.acceptsExternalGameFrame($0, steamTarget: target))
        }
        if matched {
            noteFrameSeenAndRevealIfReady(at: date, logMessage: "[steam-loading] target first frame received; revealing Steam beneath loading layer")
        } else {
            firstFrameSeenAt = nil
            guard !slow, date.timeIntervalSince(waitingSince) >= Self.frameSlowAfter else { return }
            slow = true
            error = slowMessage
        }
    }

    func observeCS2(request: UUID, token: UInt64, state: Int, at date: Date = .now) {
        guard presented, !closing, requestID == request, phase == .waitingForFrame,
              kind == .steamGame, session != nil else { return }
        if gameWindow != token {
            gameWindow = token
            gameSubmittedAt = nil
            firstFrameSeenAt = nil
            canRestoreGame = false
        }
        if state != 1 && canRestoreGame { canRestoreGame = false }
        if state == 2 && token != 0 {
            noteFrameSeenAndRevealIfReady(at: date, logMessage: "[steam-loading] CS2 target visible and presented")
            return
        }
        firstFrameSeenAt = nil
        if (state == 1 || state == 3) && token != 0 {
            if gameSubmittedAt == nil { gameSubmittedAt = date }
            if let gameSubmittedAt, date.timeIntervalSince(gameSubmittedAt) >= 8, !slow {
                canRestoreGame = state == 1
                slow = true
                LogStore.shared.log("[steam-loading] CS2 submitted, waiting for visible output")
            }
            if state == 1 && slow && !canRestoreGame { canRestoreGame = true }
        }
        // Steam sign-in and other prompts remain reachable even without a game HWND.
        if !slow && date.timeIntervalSince(waitingSince) >= 30 {
            slow = true
            LogStore.shared.log("[steam-loading] CS2 manual view available")
        }
    }

    func showSession(request: UUID?) {
        guard request == requestID, phase == .failed || (phase == .waitingForFrame && slow) else { return }
        beginReveal(manual: true, message: "[steam-loading] user requested session view")
    }

    // The fade can finish before the next library poll. Settle the matching
    // session synchronously, while the loading window still owns the screen.
    private func beginReveal(manual: Bool, message: String) {
        guard presented, !closing, let requestID, let session,
              revealSession(requestID, session, manual) else { return }
        error = nil
        slow = false
        revealID = UUID() // each fade, including a retry after an in-flight failure
        phase = .revealing
        LogStore.shared.log(message)
    }

    func completeReveal(_ id: UUID) {
        guard presented, phase == .revealing, revealID == id, !closing else { return }
        LogStore.shared.log("[steam-loading] reveal fade completed; loading layer closed")
        finish()
    }

    func fail(_ message: String) {
        guard presented else { return }
        revealID = nil
        clientPreparationTask?.cancel(); clientPreparationTask = nil
        error = message
        phase = .failed
    }

    /// A browser can fail after Steam's updater supplied the first frame and
    /// the startup overlay faded. Reopen an error layer for this running
    /// session; this path neither launches Wine nor claims a rendered frame.
    func runtimeFailure(_ message: String, session id: UUID) {
        if presented {
            guard session == id, !closing else { return }
            fail(message)
            return
        }
        requestID = UUID()
        session = id
        target = SteamClient.windowsExecutable
        installer = false
        kind = .steam
        title = nil
        coverFile = nil
        skipComponents = false
        closing = false
        slow = false
        setupMessage = nil; setupFraction = nil
        error = message
        phase = .failed
        presented = true
    }

    func sessionEnded(_ message: String?, for id: UUID? = nil) {
        guard presented, session != nil, id == nil || session == id else { return }
        if closing { finish(); return }
        session = nil
        let fallback = kind == .steam
            ? L("Steam closed before its first frame appeared. Check the session log.")
            : L("The session closed before its first frame appeared. Check the session log.")
        fail(message ?? fallback)
    }

    func closeRequested() {
        closing = true
        fail(kind == .steam ? L("Closing the Steam session…") : L("Closing the session…"))
    }

    func returnToLibrary() {
        guard !preparation.running, session == nil else { return }
        finish()
    }

    private func finish() {
        clientPreparationTask?.cancel(); clientPreparationTask = nil
        prepareClient = nil
        requestID = nil
        revealID = nil
        launch = nil
        preparationStarted = false
        session = nil
        waitingVisibleSince = nil
        firstFrameSeenAt = nil
        phase = .idle
        kind = .steam
        title = nil
        coverFile = nil
        skipComponents = false
        setupMessage = nil; setupFraction = nil
        presented = false
    }
}

// MARK: - Startup views

struct DeckStartupRoot<Content: View>: View {
    @ObservedObject private var startup = DeckStartupModel.shared
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var entryScenePhase
    @ConfigStorage(DeckStartupRules.movieKey) private var movieEnabled = false
    @ConfigStorage(DeckStartupRules.soundKey) private var soundEnabled = true
    @State private var movieFinished = true
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            if startup.phase == .chooseJIT {
                DeckJITChoiceView(choose: startup.choose)
            } else if startup.phase == .ready && (movieFinished || !movieEnabled || reduced) {
                content()
            } else {
                ZStack {
                    Color.black.ignoresSafeArea()
                    if !movieFinished && movieEnabled && !reduced {
                        DeckBootMovie(sound: soundEnabled) { movieFinished = true }
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { movieFinished = true }
                            .accessibilityLabel(Text("Startup animation"))
                            .accessibilityHint(Text("Double-tap to skip the animation."))
                            .accessibilityAction(named: Text("Skip animation")) { movieFinished = true }
                    } else {
                        VStack(spacing: 16) {
                            DeckMark().frame(width: 80, height: 80)
                            Text("mdeck").font(.system(size: 36, weight: .bold, design: .rounded))
                        }.frame(maxHeight: .infinity, alignment: .top).padding(.top, 44)
                    }
                }.foregroundStyle(.white)
            }
        }
        .onAppear { AppEntryJIT.shared.sceneChanged(active: entryScenePhase == .active, allowed: startup.phase == .ready) }
        .onChange(of: entryScenePhase) { _, phase in
            AppEntryJIT.shared.sceneChanged(active: phase == .active, allowed: startup.phase == .ready)
        }
        .onChange(of: startup.phase) { _, phase in
            AppEntryJIT.shared.sceneChanged(active: entryScenePhase == .active, allowed: phase == .ready)
            // The immediate entry request uses the saved/default method. A
            // first-run choice may cancel that route and select another one.
            if phase == .ready { AppEntryJIT.shared.enable() }
        }
    }
}

struct DeckJITChoiceView: View {
    var choose: (JITMethod) -> Void
    @State private var selection: JITMethod = .externalScript
    @State private var showSetup = false
    @Environment(\.deckPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                DeckMark().frame(width: 56, height: 56)
                Text("Choose how to start JIT").font(.largeTitle.bold())
                Text("Choose once. You can change it later in Settings → JIT.").foregroundStyle(palette.muted)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 16)], spacing: 16) {
                    choice(.externalScript, title: "Script JIT", symbol: "curlybraces",
                           detail: "Run madeira-jit.js in StikDebug, then return here and start Steam.")
                    choice(.builtIn, title: "Built-in JIT", symbol: "bolt.shield",
                           detail: "Madeira starts its own JIT helper. Pair this device and connect LocalDevVPN first.")
                }
                if selection == .externalScript {
                    if let url = StikJITHelper.scriptURL {
                        ShareLink(item: url) { Label("Export Madeira JIT script", systemImage: "square.and.arrow.up") }
                            .buttonStyle(DeckButtonStyle())
                    }
                } else {
                    Button("Configure built-in JIT") {
                        JITCoordinator.shared.method = .builtIn
                        showSetup = true
                    }.buttonStyle(DeckButtonStyle())
                }
                Button("Continue") { choose(selection) }
                    .buttonStyle(DeckButtonStyle(primary: true))
                Text("Wine Mono, Visual C++ and Wine Gecko are checked and downloaded together when you start Steam.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }.padding(28).frame(maxWidth: 760).frame(maxWidth: .infinity, minHeight: 520)
        }
        .background(palette.background.ignoresSafeArea()).foregroundStyle(palette.text)
        .sheet(isPresented: $showSetup) { JITSetupView() }
    }

    private func choice(_ method: JITMethod, title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey) -> some View {
        let available = method != .builtIn || MadeiraBuiltInJIT.isAvailable
        return Button { selection = method } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: symbol).font(.title2)
                    Spacer()
                    Image(systemName: selection == method ? "checkmark.circle.fill" : "circle")
                }.foregroundStyle(selection == method ? palette.accent : palette.muted)
                Text(title).font(.title3.bold())
                Text(detail).font(.subheadline).foregroundStyle(palette.muted)
                if !available, let reason = MadeiraBuiltInJIT.unavailableReason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
            }.padding(20).frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
                .background(selection == method ? palette.accent.opacity(0.1) : palette.surface, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(selection == method ? palette.accent : palette.line, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(.plain).disabled(!available)
            .accessibilityAddTraits(selection == method ? .isSelected : [])
    }
}

struct DeckComponentProgress: View {
    @ObservedObject private var preparation = DeckComponentPreparation.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Preparing components").font(.title3.bold())
                Spacer()
                Text("\(preparation.readyCount) / \(DeckSetupComponent.allCases.count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            ForEach(DeckSetupComponent.allCases) { component in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: preparation.states[component] == .ready ? "checkmark.circle.fill" : "shippingbox")
                        .foregroundStyle(preparation.states[component] == .ready ? Color.green : Color.secondary)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title(component)).font(.subheadline.weight(.semibold))
                        switch preparation.states[component] ?? .waiting {
                        case .waiting: Text("Waiting").font(.caption).foregroundStyle(.secondary)
                        case .ready: Text("Ready").font(.caption).foregroundStyle(.secondary)
                        case .working(let detail, let fraction):
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                            if let fraction { ProgressView(value: min(1, max(0, fraction))) }
                            else { ProgressView().controlSize(.small) }
                        case .failed(let message): Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func title(_ component: DeckSetupComponent) -> String {
        switch component {
        case .mono: return "Wine Mono"
        case .visualCPP: return "Microsoft Visual C++"
        case .gecko: return "Wine Gecko"
        }
    }
}

/// Animatable rounded portal clip interpolating from the trigger button/card frame to full screen.
private struct DeckLaunchExpandShape: Shape {
    var progress: CGFloat
    var origin: CGRect
    var startRadius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let t = min(1, max(0, progress))
        let current = CGRect(
            x: origin.minX + (rect.minX - origin.minX) * t,
            y: origin.minY + (rect.minY - origin.minY) * t,
            width: origin.width + (rect.width - origin.width) * t,
            height: origin.height + (rect.height - origin.height) * t
        )
        let rawCorner: CGFloat
        if t < 0.30 {
            rawCorner = startRadius + (42 - startRadius) * (t / 0.30)
        } else if t < 0.78 {
            rawCorner = 42 + (34 - 42) * ((t - 0.30) / 0.48)
        } else {
            rawCorner = 34 * (1 - (t - 0.78) / 0.22)
        }
        let maxRadius = min(current.width, current.height) * 0.5
        let corner = min(maxRadius, max(0, rawCorner))
        return Path(roundedRect: current, cornerRadius: corner, style: .continuous)
    }
}

/// Vector Steam crank-gear emblem rendered cleanly for the dark dot-wave launch HUD.
private struct DeckLaunchSteamGlyph: View {
    var color: Color = .white

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height) / 24.0
            let ox = (size.width - 24 * s) * 0.5
            let oy = (size.height - 24 * s) * 0.5
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            let stroke = StrokeStyle(lineWidth: max(1.6, 2.0 * s), lineCap: .round, lineJoin: .round)
            var arm = Path()
            arm.move(to: pt(15.2, 8.8))
            arm.addLine(to: pt(10.8, 13.7))
            arm.addLine(to: pt(4.8, 16.0))
            context.stroke(arm, with: .color(color), style: stroke)

            let hubs: [(CGFloat, CGFloat, CGFloat, Bool)] = [
                (15.4, 8.6, 3.6, false),
                (10.6, 13.8, 2.4, true),
                (5.2, 16.2, 1.9, true),
            ]
            for (cx, cy, r, filled) in hubs {
                let rect = CGRect(x: ox + (cx - r) * s, y: oy + (cy - r) * s, width: r * 2 * s, height: r * 2 * s)
                let ring = Path(ellipseIn: rect)
                if filled {
                    context.fill(ring, with: .color(color))
                } else {
                    context.stroke(ring, with: .color(color), style: stroke)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Interactive 4-corner sweeping dual-hue dot-wave backdrop and frosted Liquid Glass HUD matching the HTML prototype.
private struct DeckDotWaveLaunchView<Details: View>: View {
    let phase: DeckSteamLaunchPreparation.Phase
    let kind: DeckSteamLaunchPreparation.LaunchKind
    let title: String?
    let installer: Bool
    let error: String?
    let startedAt: Date?
    let fraction: Double?
    let setupMessage: String?
    let motionEnabled: Bool
    let originNormalized: CGPoint
    let covers: [Image]
    @ViewBuilder let details: () -> Details

    @Environment(\.accessibilityReduceMotion) private var reduced
    @ObservedObject private var motion = DeckMotionActivity.shared
    @State private var indeterminateShift = false

    private var animate: Bool { motionEnabled && !reduced && motion.active && phase != .failed }

    private var badgeText: String {
        switch kind {
        case .steam: return L("STEAM CLIENT · WINDOWS")
        case .steamGame: return L("STEAM · DIRECT LAUNCH")
        case .game: return L("WINDOWS · DIRECT LAUNCH")
        case .desktop: return L("WINDOWS DESKTOP")
        }
    }

    private var headlineText: String {
        switch kind {
        case .steam:
            switch phase {
            case .failed: return L("Steam could not start")
            case .installing: return L("Installing Steam")
            default: return L("Starting Steam")
            }
        case .steamGame:
            if phase == .failed { return L("Game could not start") }
            if phase == .installing { return L("Installing Steam") }
            if let title, !title.isEmpty { return String(format: L("Starting %@"), locale: .current, title) }
            return L("Starting game")
        case .game:
            if phase == .failed { return L("Game could not start") }
            if let title, !title.isEmpty { return String(format: L("Starting %@"), locale: .current, title) }
            return L("Starting game")
        case .desktop:
            return phase == .failed ? L("Desktop could not start") : L("Starting Windows Desktop")
        }
    }

    private var subtitleText: String {
        if phase == .failed {
            return error ?? (kind == .steam
                ? L("Steam could not start. Check the log.")
                : L("The session could not start. Check the log."))
        }
        if let error, !error.isEmpty { return error }
        if let setupMessage, !setupMessage.isEmpty {
            return setupMessage
        }
        switch kind {
        case .steam:
            switch phase {
            case .components:
                return L("Downloading and verifying components…")
            case .starting:
                return L("Preparing JIT and starting Steam…")
            case .installing:
                return L("Preparing the Steam installation…")
            case .waitingForFrame:
                return installer ? L("Waiting for the Steam installer's first frame…") : L("Waiting for Steam's first frame…")
            case .revealing:
                return L("Waiting for Steam's first frame…")
            case .idle, .failed:
                return error ?? L("Steam could not start. Check the log.")
            }
        case .steamGame:
            switch phase {
            case .components:
                return L("Downloading and verifying components…")
            case .starting:
                return L("Preparing JIT and starting game…")
            case .installing:
                return L("Preparing the Steam installation…")
            case .waitingForFrame, .revealing:
                return installer ? L("Waiting for the Steam installer's first frame…") : L("Waiting for the game's first frame…")
            case .idle, .failed:
                return error ?? L("The session could not start. Check the log.")
            }
        case .game:
            switch phase {
            case .components, .starting:
                return L("Preparing JIT and starting game…")
            case .waitingForFrame, .revealing:
                return L("Waiting for the game's first frame…")
            case .installing, .idle, .failed:
                return error ?? L("The session could not start. Check the log.")
            }
        case .desktop:
            switch phase {
            case .components, .starting:
                return L("Preparing JIT and starting desktop…")
            case .waitingForFrame, .revealing:
                return L("Waiting for the desktop's first frame…")
            case .installing, .idle, .failed:
                return error ?? L("The session could not start. Check the log.")
            }
        }
    }

    var body: some View {
        ZStack {
            Color(red: 6 / 255, green: 8 / 255, blue: 13 / 255)
                .allowsHitTesting(false)

            if let backdropCover = covers.first {
                backdropCover
                    .resizable()
                    .scaledToFill()
                    .opacity(0.06)
                    .blur(radius: 16)
                    .allowsHitTesting(false)
            }

            // Ambient obsidian-cobalt zenith and emerald/azure bottom glow
            RadialGradient(
                colors: [
                    Color(red: 26 / 255, green: 159 / 255, blue: 1).opacity(0.18),
                    Color(red: 123 / 255, green: 92 / 255, blue: 1).opacity(0.08),
                    Color.clear
                ],
                center: .init(x: originNormalized.x, y: originNormalized.y),
                startRadius: 12,
                endRadius: 520
            )
            .allowsHitTesting(false)

            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animate)) { timeline in
                let now = timeline.date
                let elapsed = max(0, now.timeIntervalSince(startedAt ?? now))
                dotWaveCanvas(time: animate ? elapsed : 0.9)
            }

            hudCard
                .padding(.horizontal, 24)
        }
        .ignoresSafeArea()
    }

    private func dotWaveCanvas(time: Double) -> some View {
        Canvas { context, size in
            let step: CGFloat = 30
            let cols = max(1, Int(ceil(size.width / step)) + 1)
            let rows = max(1, Int(ceil(size.height / step)) + 1)
            let ox = originNormalized.x * size.width
            let oy = originNormalized.y * size.height
            let maxDim = max(1, hypot(size.width, size.height))
            let invMaxDim = 1.0 / maxDim
            let cornerBlend = min(1.0, max(0.0, (time - 0.15) * 0.72))

            let cx = size.width * 0.5
            let cy = size.height * 0.5
            let invCardW = 1.0 / max(1, size.width * 0.36)
            let invCardH = 1.0 / max(1, size.height * 0.30)

            for r in 0..<rows {
                let py = CGFloat(r) * step + step * 0.5
                let dyCard = (py - cy) * invCardH
                for c in 0..<cols {
                    let px = CGFloat(c) * step + step * 0.5

                    // Distance to all 4 corners + tap origin ripple
                    let dTL = hypot(px, py)
                    let dTR = hypot(size.width - px, py)
                    let dBL = hypot(px, size.height - py)
                    let dBR = hypot(size.width - px, size.height - py)
                    let dCorner = min(min(dTL, dTR), min(dBL, dBR)) * invMaxDim
                    let dOrigin = hypot(px - ox, py - oy) * invMaxDim

                    let cornerWave = 0.5 + 0.5 * sin(dCorner * 18.0 - time * 2.55)
                    let originWave = 0.5 + 0.5 * sin(dOrigin * 16.5 - time * 3.15)
                    let rawCrest = cornerWave * cornerBlend + originWave * (1.0 - cornerBlend)
                    let easedCrest = rawCrest * rawCrest * (3.0 - 2.0 * rawCrest)

                    // Fade smoothly near center behind HUD for effortless legibility
                    let hudDist = hypot((px - cx) * invCardW, dyCard)
                    let cardAtten = min(1.0, max(0.28, hudDist))

                    let radius = (1.15 + 2.35 * easedCrest) * cardAtten
                    let alpha = (0.14 + 0.68 * easedCrest) * cardAtten

                    let color: Color
                    if phase == .failed {
                        color = Color(red: 1, green: 118 / 255, blue: 92 / 255).opacity(alpha * 0.55)
                    } else {
                        let hueMix = 0.5 + 0.5 * sin(dCorner * 9.0 + time * 0.85)
                        let cr = (26.0 * (1.0 - hueMix) + 123.0 * hueMix) / 255.0
                        let cg = (159.0 * (1.0 - hueMix) + 92.0 * hueMix) / 255.0
                        let pearl = max(0.0, (easedCrest - 0.68) / 0.32) * 0.55
                        color = Color(
                            red: cr + (1 - cr) * pearl,
                            green: cg + (1 - cg) * pearl,
                            blue: 1.0
                        ).opacity(alpha)
                    }

                    if easedCrest > 0.74 && phase != .failed {
                        let haloR = radius * 2.2
                        let haloRect = CGRect(x: px - haloR, y: py - haloR, width: haloR * 2, height: haloR * 2)
                        context.fill(Path(ellipseIn: haloRect), with: .color(color.opacity(0.16)))
                    }

                    let dotRect = CGRect(x: px - radius, y: py - radius, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: dotRect), with: .color(color))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var hudCard: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: phase == .failed
                                ? [Color(red: 196 / 255, green: 56 / 255, blue: 44 / 255), Color(red: 120 / 255, green: 30 / 255, blue: 28 / 255)]
                                : [Color(red: 26 / 255, green: 159 / 255, blue: 1).opacity(0.88), Color(red: 90 / 255, green: 72 / 255, blue: 224 / 255).opacity(0.90)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .shadow(
                        color: (phase == .failed ? Color.red : Color(red: 26 / 255, green: 159 / 255, blue: 1)).opacity(0.40),
                        radius: 16,
                        y: 5
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
                    )
                Group {
                    switch kind {
                    case .steam, .steamGame:
                        DeckLaunchSteamGlyph(color: .white)
                            .frame(width: 28, height: 28)
                    case .game:
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                    case .desktop:
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: 56, height: 56)

            VStack(spacing: 6) {
                Text(badgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.6)
                    .foregroundStyle(
                        phase == .failed
                            ? Color(red: 1, green: 148 / 255, blue: 124 / 255)
                            : Color(red: 124 / 255, green: 200 / 255, blue: 1)
                    )

                Text(headlineText)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text(subtitleText)
                    .font(.footnote)
                    .foregroundStyle(Color.white.opacity(0.76))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }

            // Luminous pill progress track
            VStack(spacing: 8) {
                GeometryReader { barGeo in
                    let w = barGeo.size.width
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.12))

                        if phase == .failed {
                            Capsule()
                                .fill(Color(red: 1, green: 96 / 255, blue: 82 / 255))
                                .frame(width: w)
                        } else if let fraction {
                            let clamped = min(1, max(0.06, fraction))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 26 / 255, green: 159 / 255, blue: 1),
                                            Color(red: 123 / 255, green: 92 / 255, blue: 1),
                                            Color(red: 224 / 255, green: 245 / 255, blue: 1)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: w * clamped)
                                .shadow(color: Color(red: 26 / 255, green: 159 / 255, blue: 1).opacity(0.55), radius: 8)
                        } else {
                            let pillW = max(56, w * 0.34)
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 26 / 255, green: 159 / 255, blue: 1).opacity(0.45),
                                            Color(red: 148 / 255, green: 218 / 255, blue: 1),
                                            Color(red: 123 / 255, green: 92 / 255, blue: 1).opacity(0.55)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: pillW)
                                .offset(x: animate ? (indeterminateShift ? w : -pillW) : w * 0.25)
                                .animation(
                                    animate ? .linear(duration: 1.45).repeatForever(autoreverses: false) : .default,
                                    value: indeterminateShift
                                )
                                .onAppear {
                                    if animate && !indeterminateShift { indeterminateShift = true }
                                }
                                .onChange(of: animate) { _, active in
                                    indeterminateShift = active
                                }
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)

                HStack {
                    if let fraction {
                        Text("\(Int((min(1, max(0, fraction)) * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.68))
                    } else {
                        Text(" ")
                            .font(.caption)
                    }
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1.0)) { tick in
                        let elapsed = max(0, tick.date.timeIntervalSince(startedAt ?? tick.date))
                        let mins = Int(elapsed) / 60
                        let secs = Int(elapsed) % 60
                        Text(String(format: "%02d:%02d", mins, secs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.62))
                    }
                }
            }

            details()
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 24)
        .frame(maxWidth: 420)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.42), radius: 24, y: 12)
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(red: 12 / 255, green: 15 / 255, blue: 22 / 255).opacity(0.76))
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.08),
                            Color(red: 26 / 255, green: 159 / 255, blue: 1).opacity(0.22)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
    }
}

struct DeckSteamPreparationView: View {
    @ObservedObject private var preparation = DeckComponentPreparation.shared
    @ObservedObject private var launch = DeckSteamLaunchPreparation.shared
    @ObservedObject private var library = LibraryModel.shared
    @ObservedObject private var appearance = DeckAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var covers: [Image] = []
    @State private var layerOpacity = 1.0
    @State private var expandProgress: CGFloat = 0
    @State private var capturedOrigin: CGRect = .zero
    var body: some View {
        let actionRequest = launch.requestID
        GeometryReader { geo in
            let bounds = CGRect(origin: .zero, size: geo.size)
            let globalFrame = geo.frame(in: .global)
            let localCaptured = capturedOrigin.offsetBy(dx: -globalFrame.minX, dy: -globalFrame.minY)
            let resolvedOrigin: CGRect = {
                if !capturedOrigin.isEmpty && bounds.intersects(localCaptured) {
                    let clamped = localCaptured.intersection(bounds)
                    if clamped.width >= 20 && clamped.height >= 20 { return clamped }
                }
                return CGRect(
                    x: 24,
                    y: max(24, geo.size.height - 96),
                    width: min(280, max(160, geo.size.width * 0.34)),
                    height: 64
                )
            }()
            let originNorm = CGPoint(
                x: min(1, max(0, resolvedOrigin.midX / max(1, geo.size.width))),
                y: min(1, max(0, resolvedOrigin.midY / max(1, geo.size.height)))
            )
            let unfold: CGFloat = (reducedMotion || !appearance.animations) ? 1 : expandProgress
            let rimOpacity = unfold < 0.995 ? Double(max(0, sin(unfold * .pi))) * 0.65 : 0.0
            let shape = DeckLaunchExpandShape(progress: unfold, origin: resolvedOrigin, startRadius: 22)

            let progressFraction: Double? = launch.skipComponents ? nil : (
                launch.phase == .installing ? launch.setupFraction :
                    (launch.phase == .components && launch.setupMessage != nil ? launch.setupFraction : preparation.loadingFraction)
            )
            DeckDotWaveLaunchView(phase: launch.phase, kind: launch.kind, title: launch.title,
                                  installer: launch.installer, error: launch.error,
                                  startedAt: launch.startedAt, fraction: progressFraction,
                                  setupMessage: launch.setupMessage,
                                  motionEnabled: appearance.animations, originNormalized: originNorm, covers: covers) {
                if !launch.skipComponents && (launch.phase == .components || (launch.phase == .failed && !preparation.complete)) {
                    DisclosureGroup("Component details") { DeckComponentProgress().padding(.top, 12) }
                        .font(.footnote).frame(maxWidth: 520).padding(.top, 20)
                }
                if launch.phase == .failed {
                    let failedActions = HStack(spacing: 14) {
                        if launch.canRetry && library.current == nil && !preparation.running {
                            Button((launch.skipComponents || preparation.complete) ? L("Try again") : L("Retry downloads")) {
                                clearLaunchAlerts(); launch.retry()
                            }.buttonStyle(DeckButtonStyle(primary: true))
                        }
                        ShareLink(item: LogStore.shared.logURL) { Label("Share log", systemImage: "square.and.arrow.up") }
                            .buttonStyle(DeckButtonStyle())
                        if library.current != nil {
                            Button("Show game view") { launch.showSession(request: actionRequest) }
                                .buttonStyle(DeckButtonStyle()).disabled(launch.closing)
                            Button("Close session") { launch.closeRequested(); library.requestQuit() }
                                .buttonStyle(DeckButtonStyle()).disabled(launch.closing)
                        } else if !preparation.running {
                            Button("Return to library") { clearLaunchAlerts(); launch.returnToLibrary() }.buttonStyle(DeckButtonStyle())
                        }
                    }
                    if #available(iOS 26.0, *) {
                        GlassEffectContainer(spacing: 14) { failedActions }.padding(.top, 22)
                    } else {
                        failedActions.padding(.top, 22)
                    }
                } else if launch.phase != .components || launch.skipComponents || !preparation.running {
                    let runningActions = HStack(spacing: 14) {
                        if launch.canRestoreGame && launch.phase == .waitingForFrame {
                            Button("Restore game window") {
                                guard actionRequest == launch.requestID else { return }
                                DeckSteamNativeFrames.pollCS2(launch, manual: true)
                            }.buttonStyle(DeckButtonStyle(primary: true))
                        }
                        if launch.slow {
                            Button("Show game view") { launch.showSession(request: actionRequest) }.buttonStyle(DeckButtonStyle())
                        }
                        ShareLink(item: LogStore.shared.logURL) { Label("Share log", systemImage: "square.and.arrow.up") }
                            .buttonStyle(DeckButtonStyle())
                        Button("Cancel") {
                            if library.current != nil {
                                launch.closeRequested()
                                DeckSteamNativeFrames.end()
                                library.requestQuit()
                            }
                            else { launch.returnToLibrary() }
                        }.buttonStyle(DeckButtonStyle())
                    }
                    if #available(iOS 26.0, *) {
                        GlassEffectContainer(spacing: 14) { runningActions }.padding(.top, 22)
                    } else {
                        runningActions.padding(.top, 22)
                    }
                }
            }
            .scaleEffect(0.93 + 0.07 * unfold)
            .clipShape(shape)
            .overlay(
                shape.stroke(Color.white.opacity(rimOpacity), lineWidth: 1.5)
                    .allowsHitTesting(false)
            )
            .scaleEffect(layerOpacity < 1 && !reducedMotion && appearance.animations ? 1.03 : 1.0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .opacity(layerOpacity)
        .onAppear {
            capturedOrigin = launch.activeLaunchOrigin()
            if reducedMotion || !appearance.animations {
                expandProgress = 1
            } else {
                expandProgress = 0
                withAnimation(.spring(response: 0.50, dampingFraction: 0.86)) {
                    expandProgress = 1
                }
            }
        }
        .onChange(of: launch.revealID, initial: true) { _, token in
            guard let id = token else {
                layerOpacity = 1
                return
            }
            withAnimation(.easeOut(duration: DeckSteamLaunchPreparation.revealDuration), completionCriteria: .removed) {
                layerOpacity = 0
            } completion: {
                // A late animation callback must not dismiss a failed/retried launch.
                launch.completeReveal(id)
            }
        }
        .task(id: launch.phase) {
            if launch.phase == .waitingForFrame { launch.waitingStageShown() }
            if launch.phase == .revealing, let id = launch.revealID {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { launch.completeReveal(id) }
            }
        }
        .task {
            var loaded = DeckSteamLocalCovers.images()
            if let entryCover = DeckSteamLocalCovers.image(named: launch.coverFile) {
                loaded.insert(entryCover, at: 0)
            }
            covers = loaded
            LogStore.shared.log("[steam-loading] artwork motion=\(appearance.animations) application-active=\(DeckMotionActivity.shared.active)")
            launch.beginPreparation()
        }
    }

    private func clearLaunchAlerts() {
        library.error = nil
        library.jitNotice = nil
        library.restartNotice = nil
    }
}

struct DeckComponentSetupView: View {
    @ObservedObject private var preparation = DeckComponentPreparation.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deckPalette) private var palette
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    DeckComponentProgress()
                        .padding(20)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(palette.line, lineWidth: 1))
                        .shadow(color: palette.warmShadow.opacity(palette.isLight ? 0.06 : 0), radius: 3, y: 1)
                        .shadow(color: palette.warmShadow.opacity(palette.isLight ? 0.11 : 0), radius: 16, y: 8)
                    if !preparation.running {
                        Button("Prepare missing components") { preparation.prepare() }.buttonStyle(DeckButtonStyle(primary: true))
                    }
                }.padding(24).frame(maxWidth: 640).frame(maxWidth: .infinity)
            }
            .background(palette.background).foregroundStyle(palette.text)
            .navigationTitle("Components")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(preparation.running) } }
            .task { preparation.prepare() }
        }.interactiveDismissDisabled(preparation.running)
    }
}

struct DeckBootSettings: View {
    @ConfigStorage(DeckStartupRules.movieKey) private var enabled = false
    @ConfigStorage(DeckStartupRules.soundKey) private var sound = true
    @State private var preview = false
    var body: some View {
        Section("Boot animation") {
            Toggle("Play DroidDeck startup animation", isOn: $enabled)
            Toggle("Startup sound", isOn: $sound).disabled(!enabled)
            Button("Preview startup animation") { preview = true }
        }
        .fullScreenCover(isPresented: $preview) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                DeckBootMovie(sound: sound) { preview = false }.ignoresSafeArea()
                Button("Done") { preview = false }.buttonStyle(DeckButtonStyle()).padding(24)
            }
        }
    }
}

// MARK: - Native movie playback

struct DeckBootMovie: UIViewRepresentable {
    var sound: Bool
    var finished: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    func makeCoordinator() -> Coordinator { Coordinator(finished: finished) }
    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        surface.backgroundColor = .black
        surface.movieLayer.videoGravity = .resizeAspect
        context.coordinator.start(surface: surface, sound: sound, active: scenePhase == .active)
        return surface
    }
    func updateUIView(_ view: Surface, context: Context) {
        context.coordinator.player?.isMuted = !sound
        context.coordinator.setActive(scenePhase == .active)
    }
    static func dismantleUIView(_ view: Surface, coordinator: Coordinator) {
        coordinator.stop()
        view.movieLayer.player = nil
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var movieLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    @MainActor final class Coordinator {
        var player: AVPlayer?
        private var observation: NSKeyValueObservation?
        private var notifications: [NSObjectProtocol] = []
        private var watchdog: Task<Void, Never>?
        private var active = false
        private var ended = false
        private let finished: () -> Void
        init(finished: @escaping () -> Void) { self.finished = finished }

        func start(surface: Surface, sound: Bool, active: Bool) {
            guard let url = Bundle.main.url(forResource: "droiddeck-startup", withExtension: "mp4", subdirectory: "BootAnimation") else {
                Task { finish() }
                return
            }
            let item = AVPlayerItem(url: url)
            let player = AVPlayer(playerItem: item)
            self.player = player
            player.isMuted = !sound
            surface.movieLayer.player = player
            observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                if item.status == .failed { Task { @MainActor in self?.finish() } }
            }
            for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
                notifications.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.finish() }
                })
            }
            setActive(active)
            watchdog = Task { [weak self] in
                var activeTicks = 0
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                    guard let self, !self.ended else { return }
                    if self.active { activeTicks += 1 }
                    if activeTicks >= 64 { self.finish(); return }
                }
            }
        }

        func setActive(_ value: Bool) {
            guard active != value else { return }
            active = value
            if value && !ended { player?.play() } else { player?.pause() }
        }
        func finish() {
            guard !ended else { return }
            ended = true
            stop()
            finished()
        }
        func stop() {
            player?.pause()
            observation?.invalidate(); observation = nil
            notifications.forEach(NotificationCenter.default.removeObserver)
            notifications.removeAll()
            watchdog?.cancel(); watchdog = nil
        }
    }
}
