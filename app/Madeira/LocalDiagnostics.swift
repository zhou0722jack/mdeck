// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// One game section only. The last assignment wins, exactly as in MadeiraConfig.
struct ProfileReview {
    let original: String
    let current: [String: String]
    let recommended: [String: String]
    let global: [String: String]
    let cleaned: String
    let duplicates: Int

    init(text: String, recommendation: String, global: [String: String]) {
        original = text
        current = MadeiraConfig.parse(text)
        recommended = MadeiraConfig.parse(recommendation)
        self.global = global
        let lines = text.components(separatedBy: "\n")
        var seen = Set<String>()
        let kept = lines.reversed().filter { line in
            guard let key = GameProfile.parse(line).keys.first else { return true }
            return seen.insert(key).inserted
        }
        cleaned = kept.reversed().joined(separator: "\n")
        duplicates = lines.count - kept.count
    }

    var differences: [String] {
        Set(current.keys).union(recommended.keys).filter { current[$0] != recommended[$0] }.sorted()
    }

    // Include only known numeric switches or fixed catalog choices. The raw
    // config may hold arbitrary environment variables and command arguments.
    static func export(_ values: [String: String]) -> String {
        ConfigCatalog.generated.compactMap { option -> String? in
            guard let raw = values[option.key], !raw.isEmpty else { return nil }
            let safe: Bool
            switch option.kind {
            case .bool: safe = raw == "0" || raw == "1"
            case .int: safe = Int32(raw) != nil
            case .choice: safe = option.choices.contains { $0.value == raw }
            case .text: safe = false
            }
            return "\(option.key) = \(safe ? raw : "<omitted>")"
        }.sorted().joined(separator: "\n") + "\n"
    }
}

struct LocalJITReport {
    let signingKnown: Bool
    let debuggable: Bool
    let debugged: Bool
    let ready: Bool
    let memory: Bool
    let extendedVA: Bool
    let probeFailed: Bool
    let pool: JITPoolMeter.State

    var advice: String {
        if !signingKnown { return L("Signing status is unavailable. Reopen the app and check JIT again.") }
        if !debuggable && !debugged { return SigningStatus.notDebuggableMessage }
        if probeFailed { return L("The entry probe failed. Close mdeck, reopen it and enable JIT before launching a game.") }
        if !ready {
            if debugged { return L("The debugger disconnected before the pool was ready. Reopen mdeck and enable JIT again.") }
            return L("Check the selected JIT method. In external mode, run the matching script in StikDebug, then return and refresh.")
        }
        if pool.exhausted > 0 { return L("The JIT pool ran out. Close mdeck and retry, then check the game's pool settings and the memory log.") }
        if pool.shrunk { return L("Less contiguous memory was available. Restart mdeck and compare the pool size before playing.") }
        return L("JIT is ready. If the game still stops, check the previous log for Windows errors or memory warnings.")
    }

    var text: String {
        let flags = "JIT ready=\(ready) signingKnown=\(signingKnown) debuggable=\(debuggable) debugged=\(debugged) probeFailed=\(probeFailed)"
        let resources = "memoryPlus=\(memory) extendedVA=\(extendedVA) pool=\(JITPoolMeter.text(pool) ?? "-") exhausted=\(pool.exhausted)"
        return [flags, resources, advice].joined(separator: "\n")
    }
}

#if os(iOS)
import SwiftUI

extension LocalJITReport {
    @MainActor static func capture() -> Self {
        let signing = SigningStatus.current
        let entitlements = EntitlementStatus.cached
        let entry = AppEntryJIT.shared
        return Self(signingKnown: signing.known, debuggable: signing.debuggable, debugged: signing.debugged,
                    ready: StikJITHelper.ready, memory: entitlements.increasedMemory, extendedVA: entitlements.extendedVA,
                    probeFailed: entry.state == .failed && entry.lastProbeResult != nil, pool: JITPoolMeter.current)
    }
}

enum DiagnosticArchive {
    static func make(entry: LibraryEntry?, jit: LocalJITReport) throws -> URL {
        let fm = FileManager.default
        let source = LogStore.shared.logURL
        let docs = source.deletingLastPathComponent()
        let folder = fm.temporaryDirectory.appendingPathComponent("Diagnostics-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let target = folder.appendingPathComponent("mdeck-diagnostics.zip")
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }

        let zip = try SaveZipWriter(url: target)
        func add(_ name: String, _ text: String) throws {
            try zip.add(name: name, data: Data(PrivacyScrub.archiveText(text).utf8))
        }
        let config = ProfileReview.export(MadeiraConfig.all())
        try add("madeira.cfg.txt", config)
        try add("device.txt", "\(BuildStamp.text)\n\(LogRuns.device)\nRAM MB=\(ProcessInfo.processInfo.physicalMemory >> 20)\n"
                + jit.text + "\n" + LogTrail.memorySplit())
        var game: String?
        if let entry {
            let profile = GameProfile(windowsPath: entry.windowsPath)
            let settings = ProfileReview.export(profile.values)
            let selected = "\(entry.bits)-bit\n" + RunLedger.settingsText(entry) + "\n" + settings
            game = selected
            try add("game-config.txt", selected)
            if let rec = GameRecommendations.recommendation(for: entry) {
                try add("recommended.txt", ProfileReview.export(MadeiraConfig.parse(rec.fileText)))
            }
            let runs = RunLedger.gameRuns(title: entry.title)
            if !runs.isEmpty { try add("game-history.txt", runs) }
        }
        if let ledger = RunLedger.tailText(game: entry?.title) { try add("run-ledger.txt", ledger) }
        var errors = CrashReportsCore.Scanner()
        // The file list is fixed. Never enumerate Documents, package raw files
        // or use an unfiltered source as a fallback after any failure.
        // Keep the actual source URL. Reconstructing it from the parent can
        // change URL base/relative semantics even for the same on-disk file.
        let names = ["madeira-log.txt", "madeira-log.prev.txt", LogSummary.gameLogName, LogSummary.fileName]
        for (index, name) in names.enumerated() {
            let current = index == 0
            let url = current ? source : docs.appendingPathComponent(name)
            if !current && !fm.fileExists(atPath: url.path) { continue }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let copy = folder.appendingPathComponent(name)
            defer { try? fm.removeItem(at: copy) }
            try PrivacyScrub.copy(from: url, to: copy, archive: true) { errors.see($0) }
            try zip.add(name: name, data: Data(contentsOf: copy, options: .alwaysMapped))
            if current {
                let report = HelpReport.text(build: BuildStamp.text, device: LogRuns.device, log: HelpReport.read(copy),
                                             game: game, cfg: config, title: entry?.title)
                try add("session-report.txt", report)
            }
        }
        try add("errors.txt", errors.errors.map { "\($0.count) × \($0.text)" }.joined(separator: "\n"))
        try zip.finish()
        complete = true
        return target
    }
}

@MainActor struct LocalDiagnosticsButton: View {
    var entry: LibraryEntry? = nil
    var editable = false
    var changed: () -> Void = {}
    @State private var showing = false

    var body: some View {
        Button(entry == nil ? L("JIT check and diagnostic ZIP") : L("Compare settings and export diagnostics"),
               systemImage: "stethoscope") { showing = true }
            .sheet(isPresented: $showing) {
                LocalDiagnosticsView(entry: entry, editable: editable, changed: changed)
            }
    }
}

@MainActor private struct LocalDiagnosticsView: View {
    let entry: LibraryEntry?
    let editable: Bool
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var jit = LocalJITReport.capture()
    @State private var review: ProfileReview?
    @State private var pending: Action?
    @State private var failed = false
    @State private var busy = false
    @State private var files: ClaudeHelpFiles?

    private enum Action {
        case clean, resetFixes, restore(String)
        var question: String {
            switch self {
            case .clean: return L("Remove earlier duplicate assignments? The final value and comments will stay.")
            case .resetFixes: return L("Reset local fixes for this game? Unchanged automatic fixes and suggestions will be removed. Manual edits and the list of tried fixes will stay.")
            case .restore(let key): return LF("Reset %@ to its recommended value, or remove its override if there is no recommendation?", key)
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("JIT troubleshooting") {
                    AppEntryJITStatus()
                    LabeledContent("JIT", value: jit.ready ? L("Enabled") : L("Unavailable"))
                    LabeledContent("Memory+", value: jit.memory ? L("Enabled") : L("Unavailable"))
                    if let description = JITPoolMeter.text(jit.pool) {
                        LabeledContent("JIT pool", value: description)
                    }
                    Text(jit.advice).font(.callout)
                    Button("Refresh", systemImage: "arrow.clockwise") { jit = .capture() }
                }
                Section {
                    Button("Export diagnostic ZIP", systemImage: "doc.zipper") { prepare() }
                    if busy { ProgressView() }
                } footer: {
                    Text("The ZIP includes current and earlier logs, a report, device details and filtered settings. Game names may appear. Review it before sharing. Nothing is sent automatically.")
                }
                if let review, let entry { comparison(review, entry: entry) }
            }
            .modifier(DeckFormSkin())
            .disabled(busy)
            .navigationTitle("Diagnostics")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .interactiveDismissDisabled(busy)
            .onAppear { reload() }
            .sheet(item: $files, onDismiss: discardExport) { ActivitySheet(items: $0.urls) }
            .confirmationDialog(pending?.question ?? "", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), titleVisibility: .visible, presenting: pending) { action in
                Button("OK", role: .destructive) { apply(action) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Could not finish. Check storage or refresh the settings and try again.", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    @ViewBuilder private func comparison(_ review: ProfileReview, entry: LibraryEntry) -> some View {
        let state = LocalAutoTune.state(entry.windowsPath)
        let differences = review.differences
        Section {
            Button(LF("Clean duplicate lines (%@)", String(review.duplicates))) { pending = .clean }
                .disabled(!editable || review.duplicates == 0 || state.trial != nil)
            Button("Reset local fixes", role: .destructive) { pending = .resetFixes }
                .disabled(!editable || (state.trial == nil && state.kept.isEmpty && state.offer == nil && state.seen == nil))
        } footer: {
            Text("Changes affect only this game. Finish any active trial before editing individual settings.")
        }
        Section("Configuration differences") {
            if differences.isEmpty { Text("This profile matches the recommendation.") }
            ForEach(differences, id: \.self) { key in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: key).font(.body.monospaced()).textSelection(.enabled)
                    LabeledContent("Game override", value: display(review.current[key]))
                    LabeledContent("Recommended", value: display(review.recommended[key]))
                    LabeledContent("Global", value: display(review.global[key]))
                    Button("Reset this setting") { pending = .restore(key) }
                        .disabled(!editable || state.trial != nil)
                }.font(.footnote)
            }
        }
    }

    private func display(_ value: String?) -> String {
        value.map { String($0.prefix(128)) } ?? L("Not set")
    }

    private func reload() {
        guard let entry else { return }
        review = ProfileReview(text: GameProfile(windowsPath: entry.windowsPath).text,
                               recommendation: GameRecommendations.recommendation(for: entry)?.fileText ?? "",
                               global: MadeiraConfig.all())
    }

    private func apply(_ action: Action) {
        guard let entry, let review, editable, LibraryModel.shared.current == nil,
              !LibraryModel.shared.launching else { failed = true; return }
        let file = GameProfile(windowsPath: entry.windowsPath)
        guard file.scope.hasPrefix("game.") else { failed = true; return }
        let ok: Bool
        if case .resetFixes = action {
            ok = LocalAutoTune.reset(path: entry.windowsPath)
        } else {
            let metadata = file.scope + ".autotune"
            let snapshot = SettingsFile.shared.text(metadata)
            guard LocalAutoTune.state(entry.windowsPath).trial == nil else { failed = true; return }
            ok = SettingsFile.shared.edit { doc in
                guard doc.text(file.scope) == review.original, doc.text(metadata) == snapshot else {
                    throw CocoaError(.fileWriteUnknown)
                }
                if case let .restore(key) = action {
                    try doc.update(file.scope, [(key, review.recommended[key])])
                } else {
                    try doc.replace(file.scope, review.cleaned)
                }
            }
        }
        failed = !ok
        if ok { changed() }
        reload()
    }

    @State private var exportFolder: URL?
    private func discardExport() {
        if let exportFolder { try? FileManager.default.removeItem(at: exportFolder) }
        exportFolder = nil
    }

    private func prepare() {
        guard !busy else { return }
        busy = true
        LogStore.shared.flushRepeats()
        let snapshot = entry, status = LocalJITReport.capture()
        Task {
            defer { busy = false }
            do {
                let url = try await Task.detached(priority: .utility) {
                    try DiagnosticArchive.make(entry: snapshot, jit: status)
                }.value
                exportFolder = url.deletingLastPathComponent()
                files = ClaudeHelpFiles(urls: [url])
            } catch { failed = true }
        }
    }
}
#endif
