// SPDX-License-Identifier: GPL-3.0-or-later
// Evaluate bundled rules against one local session. No network operations.
import Foundation

enum LocalAutoTune {
    typealias Rule = AutoTuneCore.Rule
    typealias State = AutoTuneCore.State

    private static let extended = AutoTuneCore.logRules(
        from: Data(AutoTuneCore.logRulesJSON.utf8), taken: Set(AutoTuneCore.builtIn.rules.map(\.id)))
    static var rules: [Rule] {
        AutoTuneCore.builtIn.rules + (MadeiraConfig.flag("MADEIRA_AUTO_FIX_LOG_RULES") ? extended.rules : [])
    }
    static func rule(_ id: String?) -> Rule? {
        (AutoTuneCore.builtIn.rules + extended.rules).first { $0.id == id }
    }

    // A single settings transaction keeps the trial and the game profile consistent.
    // Only trusted, compiled-in rule IDs are actionable. Never use a stored path or
    // configuration line as an instruction to edit another section.
    private static func decode(_ text: String) -> State {
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }
    static func state(_ path: String) -> State {
        decode(SettingsFile.shared.text(GameProfile(windowsPath: path).scope + ".autotune"))
    }

    @discardableResult
    private static func change(_ path: String, _ body: (inout State, inout SettingsDocument, String) throws -> Void) -> Bool {
        let scope = GameProfile(windowsPath: path).scope
        guard scope.hasPrefix("game.") else { return false }
        let metadata = scope + ".autotune"
        return SettingsFile.shared.edit { doc in
            var state = decode(doc.text(metadata))
            let before = state
            try body(&state, &doc, scope)
            if before != state {
                let encoded = try JSONEncoder().encode(state).base64EncodedString()
                try doc.replace(metadata, encoded)
            }
        }
    }

    private static func current(_ doc: SettingsDocument, _ scope: String) -> [String: String] {
        MadeiraConfig.parse(doc.text("global")).merging(MadeiraConfig.parse(doc.text(scope))) { _, game in game }
    }
    private static func start(_ rule: Rule, _ state: inout State, _ doc: inout SettingsDocument, _ scope: String) throws {
        let settings = current(doc, scope)
        guard state.trial == nil, !state.tried.contains(rule.id),
              !rule.lines.contains(where: { settings[$0.key] != nil }) else { throw CocoaError(.fileWriteUnknown) }
        try doc.update(scope, rule.lines.map { ($0.key, Optional($0.value)) })
        state.trial = State.Trial(rule: rule.id, appliedAt: Date())
        state.seen = nil
        state.offer = nil
        state.offerAt = nil
    }
    private static func remove(_ rule: Rule, _ state: inout State, _ doc: inout SettingsDocument, _ scope: String) throws {
        try removeLines(rule, keys: state.trial?.appliedKeys, &doc, scope)
        state.trial = nil
        if !state.tried.contains(rule.id) { state.tried.append(rule.id) }
    }
    private static func removeLines(_ rule: Rule, keys: [String]?, _ doc: inout SettingsDocument, _ scope: String) throws {
        // Only the JIT rule may have written part of a rule. If ownership
        // metadata is missing, leave the ambiguous lines intact.
        var lines = doc.text(scope).components(separatedBy: "\n")
        for line in rule.lines where keys?.contains(line.key) ?? (rule.id != "jit-pool-auto") {
            let exact = "\(line.key) = \(line.value)"
            let matches = lines.indices.filter { GameProfile.parse(lines[$0])[line.key] != nil }
            if matches.count == 1, let i = matches.first, lines[i] == exact { lines.remove(at: i) }
        }
        try doc.replace(scope, lines.joined(separator: "\n"))
    }

    /// Reset recorded changes without reviving failed or manually undone trials.
    static func reset(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return change(path) { state, doc, scope in
            if let pending = state.trial, let selected = rule(pending.rule) {
                try remove(selected, &state, &doc, scope)
            }
            for id in state.kept {
                guard let selected = rule(id) else { continue }
                try removeLines(selected, keys: id == "jit-pool-auto" ? state.keptJITKeys : nil, &doc, scope)
                if !state.tried.contains(id) { state.tried.append(id) }
            }
            state.kept = []
            state.keptJITKeys = nil
            state.offer = nil
            state.offerAt = nil
            state.seen = nil
        }
    }
    /// JITPoolAuto uses the existing compiled-in rule. Re-read all settings
    /// inside the edit so a concurrent manual change is never overwritten.
    static func applyJITPool(path: String, program: String, steam: Bool, inline: String = "") -> Bool {
        guard let rule = rule("jit-pool-auto"), !path.isEmpty else { return false }
        let auto = MadeiraConfig.flag("MADEIRA_JIT_POOL_AUTO")
        let protectLauncher = MadeiraConfig.flag("MADEIRA_JIT_POOL_AUTO_LAUNCHER")
        let record = MadeiraConfig.flag("MADEIRA_JIT_POOL_AUTO_RECORD")
        var added = [String]()
        let ok = change(path) { state, doc, scope in
            guard state.trial == nil, !state.tried.contains(rule.id), !state.kept.contains(rule.id) else { return }
            var config = MadeiraConfig.parse(doc.text("global"))
            if steam { config.merge(MadeiraConfig.parse(doc.text("steam"))) { _, new in new } }
            config.merge(MadeiraConfig.parse(inline)) { _, new in new }
            config.merge(MadeiraConfig.parse(doc.text(scope))) { _, new in new }
            guard config["env.MADEIRA_JIT_POOL_AUTO"].map({ $0 != "0" }) ?? auto else { return }
            let name = program.split { $0 == "/" || $0 == "\\" }.last?.lowercased() ?? ""
            let launcher = (name.contains("launcher") || name == "playgtav.exe")
                && (config["env.MADEIRA_JIT_POOL_AUTO_LAUNCHER"].map { $0 != "0" } ?? protectLauncher)
            let missing = rule.lines.filter {
                config[$0.key] == nil && !(launcher && $0.key == "env.MADEIRA_X64_IMAGE_NOCOPY")
            }
            guard !missing.isEmpty else { return }
            try doc.update(scope, missing.map { ($0.key, Optional($0.value)) })
            added = missing.map(\.key)
            if config["env.MADEIRA_JIT_POOL_AUTO_RECORD"].map({ $0 != "0" }) ?? record {
                var trial = State.Trial(rule: rule.id, appliedAt: Date())
                trial.appliedKeys = added
                state.trial = trial
                state.seen = nil
                state.offer = nil
                state.offerAt = nil
            }
        }
        guard ok, !added.isEmpty else { return false }
        LogStore.shared.log("[jit-pool-auto] added " + added.joined(separator: ", "))
        return true
    }

    static func apply(_ id: String, path: String) -> Bool {
        guard let selected = rules.first(where: { $0.id == id }), MadeiraConfig.flag("MADEIRA_AUTO_TUNE") else { return false }
        return change(path) { state, doc, scope in
            guard state.offer == id else { throw CocoaError(.fileWriteUnknown) }
            try start(selected, &state, &doc, scope)
        }
    }
    static func undo(_ id: String, path: String) -> Bool {
        guard let selected = rule(id) else { return false }
        return change(path) { state, doc, scope in
            guard state.trial?.rule == id else { throw CocoaError(.fileWriteUnknown) }
            try remove(selected, &state, &doc, scope)
        }
    }

    static func ended(path: String, title: String, start: Date, seconds: Double, shown: Bool,
                      ending: AutoTuneCore.Ending, log: URL, offset: UInt64, end: UInt64, allowChanges: Bool) {
        let available = rules
        let twice = MadeiraConfig.flag("MADEIRA_AUTO_FIX_TWICE")
        let gameConfig = GameProfile(windowsPath: path).values
        let gameAuto = gameConfig["env.MADEIRA_AUTO_FIX_SELF"].map { $0 == "1" }
        let auto = allowChanges && (gameAuto ?? MadeiraConfig.flag("MADEIRA_AUTO_FIX_SELF", fallback: false))
        let enabled = MadeiraConfig.flag("MADEIRA_AUTO_TUNE")
        let trial = state(path).trial
        guard enabled || trial != nil else { return }
        var scans = available
        if let item = rule(trial?.rule), !scans.contains(item) { scans.append(item) }
        guard var scan = AutoTuneCore.scan(fileAt: log, from: offset, rules: scans, through: end) else { return }
        scan.feed("Game in this report: " + LogTrail.clip(title, 160))
        var result: String?
        let ok = change(path) { state, doc, scope in
            if var pending = state.trial {
                guard pending.appliedAt <= start, let tested = rule(pending.rule) else { return }
                switch AutoTuneCore.verdict(pending, rule: tested, ending: ending, seconds: seconds, windowShown: shown, scan: scan) {
                case .wait:
                    pending.unclear += 1
                    state.trial = pending
                case .keep:
                    state.kept.append(tested.id)
                    if tested.id == "jit-pool-auto" { state.keptJITKeys = pending.appliedKeys }
                    state.trial = nil
                    result = "kept " + tested.id
                case .takeOut:
                    try remove(tested, &state, &doc, scope)
                    result = "rolled back " + tested.id
                }
                return
            }
            guard enabled else { return }
            if ending == .played && !shown { return }
            guard let hit = AutoTuneCore.pick(available, scan: scan, ending: ending,
                    build: AutoTuneCore.backendVersion, config: current(doc, scope),
                    getHelpKeys: [], tried: Set(state.tried + state.kept), title: title) else {
                state.seen = nil
                state.offer = nil
                state.offerAt = nil
                return
            }
            let repeated = state.seen == hit.id
            state.seen = hit.id
            state.offer = nil
            state.offerAt = nil
            result = "matched " + hit.id
            guard repeated || !twice else { return }
            if auto && !hit.tapOnly && state.tried.count < 3 {
                try Self.start(hit, &state, &doc, scope)
                result = "trial " + hit.id
            } else {
                state.offer = hit.id
                state.offerAt = Date()
                result = "suggestion " + hit.id
            }
        }
        if ok, let result { LogStore.shared.log("[auto-tune] " + result) }
    }
}

#if canImport(SwiftUI) && os(iOS)
import SwiftUI

struct LocalFixSection: View {
    let path: String
    let disabled: Bool
    let changed: () -> Void
    @State private var state = AutoTuneCore.State()

    init(path: String, disabled: Bool, changed: @escaping () -> Void) {
        self.path = path
        self.disabled = disabled
        self.changed = changed
        _state = State(initialValue: LocalAutoTune.state(path))
    }
    @State private var failed = false

    var body: some View {
        Group {
            if let rule = LocalAutoTune.rule(state.trial?.rule ?? state.offer) {
                Section("Game compatibility fix") {
                    Text(L(rule.reason)).font(.subheadline)
                    ForEach(rule.lines.filter { state.trial?.appliedKeys?.contains($0.key) ?? true }, id: \.key) { line in
                        Text(verbatim: "\(line.key) = \(line.value)").font(.footnote.monospaced())
                    }
                    if state.trial != nil {
                        Button("Undo trial") { finish(LocalAutoTune.undo(rule.id, path: path)) }
                            .disabled(disabled)
                    } else {
                        Button("Try on next launch") { finish(LocalAutoTune.apply(rule.id, path: path)) }
                            .disabled(disabled)
                    }
                    if failed { Text("Settings changed. Review the game profile and try again.").foregroundStyle(.orange) }
                }
            }
            // Keep the observer alive while a run is still being analysed.
            EmptyView()
        }
        .onAppear { state = LocalAutoTune.state(path) }
        .onReceive(NotificationCenter.default.publisher(for: SettingsFile.changed)) { _ in
            state = LocalAutoTune.state(path)
        }
    }

    private func finish(_ ok: Bool) {
        failed = !ok
        state = LocalAutoTune.state(path)
        if ok { changed() }
    }
}
#endif
