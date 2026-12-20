// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import CryptoKit
import UIKit
import os

// The marker stays in private app storage. A matching inode survives log rotation,
// while a replaced, truncated or unrelated file cannot supply trial evidence.
struct RunCheckpoint: Codable {
    let title: String
    let path: String
    let started: Date
    let inode: UInt64
    let offset: UInt64
    let allowChanges: Bool
    var background: Date?
    var shown = false
    var lastStep: String?
    var warnings = 0
    var ending: AutoTuneCore.Ending?
    var seconds: Double?
    var end: UInt64?

    static func file(_ url: URL) -> (inode: UInt64, size: UInt64, modified: Date)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let inode = attrs[.systemFileNumber] as? NSNumber, let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return (inode.uint64Value, size.uint64Value, modified)
    }

    func evidence(in log: URL) -> (ending: AutoTuneCore.Ending, seconds: Double, end: UInt64)? {
        guard let file = Self.file(log), inode == file.inode,
              !path.isEmpty, offset <= (end ?? file.size), (end ?? file.size) <= file.size,
              ending != nil || background == nil else { return nil }
        return (ending ?? .killed, max(0, seconds ?? file.modified.timeIntervalSince(started)), end ?? file.size)
    }
}

enum LogTrail {
    static let enabled = MadeiraConfig.flag("MADEIRA_LOG_TRAIL")
    private static let lock = NSLock()
    private struct Session {
        var title: String?
        var windowsPath: String?
        var checkpoint: RunCheckpoint?
        var childPath: String?
        var native = false
        var started = Date()
        var steps: [(String, Double)] = []
        var crash: String?
        var lastError: String?
        var dockResult: String?
    }
    private static var session = Session()
    private static let tuning = DispatchQueue(label: "mdeck.local-tuning", qos: .utility)
    static func clip(_ text: String, _ length: Int = 48) -> String { String(PrivacyScrub.line(text).prefix(length)) }
    static func clock(_ date: Date) -> String { PlainTime.text(date, utc: false, withDate: false) }

    @MainActor private static var installed = false
    @MainActor private static var tapWatch: TrailTapWatch?

    @MainActor static func install() {
        guard enabled, !installed else { return }
        installed = true
        _ = LogStore.shared // rotate and recover even if the JIT helper is disabled
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            background(Date())
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            background(nil)
        }
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            lock.lock()
            session.checkpoint?.warnings += 1
            if let checkpoint = session.checkpoint { save(checkpoint) }
            lock.unlock()
            LogStore.shared.log("[app] iOS memory warning" + memorySplit() + during())
        }
        guard MadeiraConfig.flag("MADEIRA_TAP_DIAG") else { return }
        let watch = TrailTapWatch(target: nil, action: nil)
        watch.cancelsTouchesInView = false
        watch.delaysTouchesBegan = false
        watch.delaysTouchesEnded = false
        watch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tapWatch = watch
        center.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let window = note.object as? UIWindow, window.windowLevel == .normal,
                      let watch = tapWatch, watch.view !== window else { return }
                window.addGestureRecognizer(watch)
            }
        }
    }

    static func memorySplit() -> String {
        guard enabled, MadeiraConfig.flag("MADEIRA_MEM_SPLIT") else { return "" }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var text = " [mem-split] available=\(os_proc_available_memory() >> 20) MB"
        if result == KERN_SUCCESS {
            text += " footprint=\(info.phys_footprint >> 20) peak=\(info.ledger_phys_footprint_peak >> 20)"
            text += " compressed=\(info.compressed >> 20) internal=\(info.internal >> 20) external=\(info.external >> 20)"
        }
        var file: UInt64 = 0, donated: UInt64 = 0, pool: UInt64 = 0, guarded: UInt64 = 0
        madeira_swap_overlay_stats(&file, &donated, &pool, &guarded)
        text += " donor=\(donated)/\(pool) guarded=\(guarded) swap=\(file)"
        let jit = JITPoolMeter.current
        if let usage = JITPoolMeter.text(jit) { text += " \(usage) exhausted=\(jit.exhausted)" }
        return text
    }

    private static let marker: URL? = {
        let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return support?.appendingPathComponent("madeira-trail-open.json")
    }()

    // Always called under lock, including terminal writes and clear. A late
    // tail callback must never resurrect a session that has already ended.
    private static func save(_ checkpoint: RunCheckpoint?) {
        guard let marker else { return }
        guard let checkpoint else { try? FileManager.default.removeItem(at: marker); return }
        do {
            try JSONEncoder().encode(checkpoint).write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            try? FileManager.default.removeItem(at: marker)
        }
    }

    static func background(_ date: Date?) {
        lock.lock(); defer { lock.unlock() }
        guard session.checkpoint != nil else { return }
        session.checkpoint?.background = date
        save(session.checkpoint)
    }

    // exit(0) from a user action while Wine is still alive has no normal end
    // callback. It must not look like a foreground kill or erase a queued verdict.
    static func userClosing() {
        lock.lock(); defer { lock.unlock() }
        guard session.title != nil else { return }
        session = Session()
        save(nil)
    }

    static func logCleared() {
        lock.lock(); defer { lock.unlock() }
        // Losing part of the evidence must not silently turn a trial into a success.
        session.checkpoint = nil
        save(nil)
    }

    // Called once during rotation, before another game can overwrite the recorder.
    static func recover(previous log: URL) -> Bool {
        guard let marker, let data = try? Data(contentsOf: marker) else { return false }
        defer { try? FileManager.default.removeItem(at: marker) }
        guard enabled, let run = try? JSONDecoder().decode(RunCheckpoint.self, from: data),
              let file = RunCheckpoint.file(log), file.inode == run.inode else { return false }
        let evidence = run.evidence(in: log)
        tuning.async {
            if run.ending == nil {
                let state = run.background == nil ? "foreground interruption" : "closed in background"
                let words = clip("\(run.title) · \(state) · started \(clock(run.started)) · \(run.lastStep ?? "-") · memory warnings \(run.warnings)", 400)
                LogStore.shared.log("[last-run] " + words)
                LogRuns.previousRun(words)
                RunLedger.unknownEnd(game: run.title, words: words)
                FlightRecorder.lastRunDied(started: run.started, log: log)
                LogSummary.writeLater(from: log, source: "madeira-log.prev.txt (recovered)")
                if run.background == nil { RunBadge.lastRun(windowsPath: run.path, stopped: true) }
            }
            guard run.allowChanges, let evidence else { return }
            LocalAutoTune.ended(path: run.path, title: run.title, start: run.started,
                                seconds: evidence.seconds, shown: run.shown, ending: evidence.ending,
                                log: log, offset: run.offset, end: evidence.end, allowChanges: true)
        }
        return run.ending == nil // summary follows the recovered flight recorder
    }

    static func began(_ entry: LibraryEntry, dock: Bool, dockPath: String? = nil) {
        guard enabled else { return }
        let log = LogStore.shared.logURL
        tuning.sync {} // finish recovery or the preceding run before reusing the marker
        let started = Date()
        let path = entry.windowsPath
        let eligible = !dock && !entry.runsOnWineLinux && !SteamClient.owns(entry)
            && GameProfile(windowsPath: path).scope.hasPrefix("game.")
            && (entry.steamAppID == nil || entry.startsSteamGameDirectly || entry.steamUseGlobalSettings == false)
        let checkpoint = RunCheckpoint.file(log).map {
            RunCheckpoint(title: entry.title, path: path, started: started, inode: $0.inode,
                          offset: $0.size, allowChanges: eligible)
        }
        lock.lock()
        session = Session(title: entry.title, windowsPath: path, checkpoint: checkpoint,
                          childPath: dockPath ?? path, native: !entry.runsOnWineLinux, started: started)
        save(checkpoint)
        lock.unlock()
        LogRuns.start(title: entry.title, store: dock ? "Madeira Dock" : "", windowsPath: path,
                      settings: RunLedger.settingsText(entry))
        LogRuns.began(title: entry.title)
    }
    static func step(_ name: String, at date: Date = Date()) {
        lock.lock()
        guard session.title != nil, session.steps.count < 160, session.steps.last?.0 != name else { lock.unlock(); return }
        let seconds = max(0, date.timeIntervalSince(session.started))
        session.steps.append((name, seconds))
        session.checkpoint?.lastStep = "\(clip(name, 100)) +\(Int(seconds)) s"
        if name.hasPrefix("game shown (") || name == "Steam screen ended (game-window)" {
            session.checkpoint?.shown = true
        }
        save(session.checkpoint)
        lock.unlock()
        LogRuns.stepped(name, seconds: seconds)
    }
    static func end(_ reason: String, requested: Bool, failed: Bool = false, shown: Bool = false) {
        lock.lock()
        let previous = session
        session = Session()
        lock.unlock()
        guard let title = previous.title else { return }
        let seconds = max(0, Date().timeIntervalSince(previous.started))
        let exit = previous.native ? processExit(path: previous.childPath, within: seconds) : nil
        let words = [reason, exit?.text, previous.crash, previous.dockResult, previous.lastError].compactMap { $0 }.joined(separator: " · ")
        let stopped = !requested && (failed || previous.crash != nil || exit?.failed == true)
        let quit = requested ? (shown ? "user" : "before-window") : (stopped ? "crash" : "normal")
        let log = LogStore.shared.logURL
        let summary = clip(words, 300)
        LogStore.shared.log("[game-end] \(clip(title)) · \(summary) · \(quit) · \(Int(seconds)) s" + memorySplit())
        LogRuns.ended(summary, seconds: seconds, quit: quit)
        RunBadge.lastRun(windowsPath: previous.windowsPath, stopped: stopped ? true : (shown ? false : nil))
        lock.lock(); defer { lock.unlock() }
        guard var run = previous.checkpoint, run.allowChanges,
              let file = RunCheckpoint.file(log), file.inode == run.inode, file.size >= run.offset else {
            save(nil)
            return
        }
        run.ending = stopped ? .crashed : .played
        run.shown = shown
        run.seconds = seconds
        run.end = file.size
        // A restart while the async scan is pending replays this exact range and outcome.
        save(run)
        tuning.async { [run] in
            LocalAutoTune.ended(path: run.path, title: title, start: previous.started, seconds: seconds, shown: shown,
                                ending: stopped ? .crashed : .played, log: log, offset: run.offset, end: file.size,
                                allowChanges: run.allowChanges)
            lock.lock(); save(nil); lock.unlock()
        }
    }

    private static func processExit(path: String?, within seconds: TimeInterval) -> (text: String, failed: Bool)? {
        var status: UInt32 = 0
        if wine_crash_exit_status(&status) != 0 { return (String(format: "Windows error 0x%08X", status), true) }
        if MadeiraConfig.flag("MADEIRA_GAME_CHILD_EXIT"), let path {
            var buf = [CChar](repeating: 0, count: 32768)
            if madeira_child_report(&buf, Int32(buf.count)) > 0,
               let child = gameChildEnd(report: String(cString: buf), windowsPath: path, within: seconds) {
                return (child, true)
            }
        }
        guard wine_launched_exit_code(&status) != 0 else { return nil }
        return ("exit code \(Int32(bitPattern: status))", status != 0)
    }

    // Only completed, non-helper processes in this game's tree, within this run.
    static func gameChildEnd(report: String, windowsPath: String, within seconds: TimeInterval) -> String? {
        func normalize(_ raw: String) -> String {
            var path = raw.replacingOccurrences(of: "/", with: "\\").lowercased()
            for prefix in ["\\??\\", "\\\\?\\"] where path.hasPrefix(prefix) { path.removeFirst(prefix.count) }
            while path.hasSuffix("\\") { path.removeLast() }
            return path
        }
        var folder = normalize(windowsPath)
        if folder.hasSuffix(".exe"), let cut = folder.lastIndex(of: "\\") { folder = String(folder[..<cut]) }
        guard !folder.isEmpty, !folder.hasSuffix(":") else { return nil }
        var best: (age: Double, text: String)?
        for row in report.split(separator: "\n") {
            let fields = row.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count == 6, fields[0] == "E", fields[1] == "0",
                  let code = UInt32(fields[2], radix: 16), code != 0,
                  let age = Double(fields[3]), age >= 0, age <= seconds, age <= (best?.age ?? .infinity) else { continue }
            let path = normalize(String(fields[5]))
            guard path.hasPrefix(folder + "\\"), !path.contains("\\..\\"),
                  let name = path.split(separator: "\\").last,
                  !LogSummary.helperPrograms.contains(String(name)) else { continue }
            let status = code >= 0xC0000000 && code != UInt32.max
                ? String(format: "Windows error 0x%08X", code) : "exit code \(Int32(bitPattern: code))"
            best = (age, "\(status) (child \(name))")
        }
        return best?.text
    }

    static func see(_ line: String) {
        guard enabled else { return }
        lock.lock(); let running = session.title != nil; lock.unlock()
        guard running else { return }
        // The trail's own lines quote the patterns below.
        if line.contains("[step] ") || line.contains("[game-") || line.contains("[log-trail]") || line.contains("[last-run]") { return }
        if let r = line.range(of: "] [ERR] ") {
            let text = clip(String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces), 160)
            lock.lock(); session.lastError = text; lock.unlock()
        }
        if let r = line.range(of: "wine: Unhandled ") {
            lock.lock(); if session.crash == nil { session.crash = clip("Unhandled " + line[r.upperBound...], 140) }; lock.unlock()
        }
        if let r = line.range(of: "[dock-status] host-ended result=") {
            let result = String(line[r.upperBound...].prefix { $0 != " " })
            lock.lock(); session.dockResult = result; lock.unlock()
        }
        for (pattern, name) in steps where line.contains(pattern) {
            var label = name
            if name.hasSuffix("(") {   // the reason follows "reason=" in the line
                let reason = line.range(of: "reason=").map { String(line[$0.upperBound...].prefix { $0 != " " }) } ?? "?"
                label = name + reason + ")"
            }
            step(label, at: time(of: line) ?? Date())
        }
    }

    /// Lines that mark a step (the code that writes them: tests/host/check-log-trail.py).
    static let steps: [(String, String)] = [
        ("[jit-on-play] JIT is on", "JIT on"),
        ("[madeira-dock] starting the host", "Dock host"),
        ("Running full Wine sequence", "Wine sequence"),
        ("JIT pool ready", "JIT pool ready"),
        ("JIT pool allocation FAILED", "JIT pool FAILED"),
        ("[launch] wineserver ready", "wineserver ready"),
        ("Wine process thread launched", "Wine started"),
        ("[launch-view] dismissed reason=", "game shown ("),
        ("[steam-launch-view] end reason=", "Steam screen ended ("),
        ("[frontend] graceful close requested", "close asked (Alt+F4)"),
        ("[dock-status] host-ended", "Dock ended"),
        ("Wine finished after", "Wine finished"),
    ]

    /// "[00:10:48.331] ..." as a date today (yesterday, for a line from before midnight).
    static func time(of line: String) -> Date? {
        guard line.hasPrefix("["), line.count > 13 else { return nil }
        let t = line.dropFirst().prefix(12)
        let parts = t.split(whereSeparator: { $0 == ":" || $0 == "." }).compactMap { Int($0) }
        guard parts.count == 4 else { return nil }
        let now = Date()
        var c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        c.hour = parts[0]; c.minute = parts[1]; c.second = parts[2]; c.nanosecond = parts[3] * 1_000_000
        guard var date = Calendar.current.date(from: c) else { return nil }
        if date.timeIntervalSince(now) > 3600 { date.addTimeInterval(-86400) }
        return date
    }

    // MARK: Context for errors

    /// " (during: Stardew Valley, after JIT pool ready +4.3 s)", or the screen in the library.
    static func during() -> String {
        lock.lock(); defer { lock.unlock() }
        if let title = session.title {
            if let last = session.steps.last {
                return " (during: \(title), after \(last.0) +\(String(format: "%.1f", last.1)) s)"
            }
            return " (during: \(title))"
        }
        return ""
    }
}

// Passive observer only. Never emit coordinates, text, accessibility labels,
// typed keys or view descriptions, even with verbose logging enabled.
private final class TrailTapWatch: UIGestureRecognizer {
    private var start: CGPoint?
    private var time: TimeInterval = 0
    private var remaining = 5

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard remaining > 0, start == nil, touches.count == 1, let touch = touches.first else {
            state = .failed
            return
        }
        start = touch.location(in: view)
        time = touch.timestamp
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let start, let point = touches.first?.location(in: view),
              abs(point.x - start.x) < 12, abs(point.y - start.y) < 12 else { state = .failed; return }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        defer { state = .failed }
        guard start != nil, remaining > 0, let touch = touches.first, touch.timestamp - time < 1 else { return }
        var target = "surface"
        var interactive = true
        var scroll = false
        var node = touch.view
        while let view = node {
            if view is UITextInput { return }
            if view is UIScrollView { scroll = true }
            if let control = view as? UIControl {
                target = "control"
                interactive = interactive && control.isEnabled
            }
            interactive = interactive && view.isUserInteractionEnabled
            node = view.superview
        }
        remaining -= 1
        LogStore.shared.log("[tap-diag] #\(5 - remaining) target=\(target) interactive=\(interactive) scroll=\(scroll)")
        if remaining == 0 { DispatchQueue.main.async { [weak self] in self?.isEnabled = false } }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func reset() { super.reset(); start = nil }
}

enum LogRuns {
    static let enabled = LogTrail.enabled && MadeiraConfig.flag("MADEIRA_LOG_SUMMARY")
    static let headerBytes = 4096
    static let firstLine = "=== Madeira log summary: what happened, then the full log below ==="
    static let lastLine = "=== end of summary ==="

    struct Run {
        var number: Int
        var title: String
        var store: String
        var config: String
        /// (log-settings) "32-bit · controller keys · display 1408x648 fit ...": the Game details settings that decide how the game runs.
        var settings = ""
        /// (debug-logging) "Debug logging Medium · game config 3fa81c2e (14 lines)", test bundle with a level only.
        var debug: String?
        var started: Date
        var began = false
        var lastStep: String?
        var ended: String?
        var seconds: Double?
    }
    private static let lock = NSLock()
    private static var runs: [Run] = []
    private static var previous: String?
    private static var count = 0
    private static let started = Date()
    /// "iPad iPadOS 27.0.1", set on the main thread at the app's first appearance (LogTrail.install).
    static var device = "device not read yet"

    /// "pool = 896; env.DOTNET_X = 0" from the game's own config file, or "none".
    static func configText(_ windowsPath: String) -> String {
        let values = GameProfile(windowsPath: windowsPath).values
        return values.isEmpty ? "none" : values.keys.sorted().map { "\($0) = \(values[$0] ?? "")" }.joined(separator: "; ")
    }

    /// A run starts (Play, or a session that began without Play). Returns its number.
    static func start(title: String, store: String, windowsPath: String, settings: String = "") {
        guard enabled else { return }
        let config = configText(windowsPath)
        lock.lock()
        // A Play that never began a session (held for a restart, an error before the start).
        if let last = runs.indices.last, runs[last].ended == nil, !runs[last].began {
            runs[last].ended = "did not start (held, or stopped before the session)"
        }
        count += 1
        let number = count
        let debug = GameProfile(windowsPath: windowsPath).values["env.WINEDEBUG"]
        runs.append(Run(number: number, title: title, store: store, config: config, settings: settings, debug: debug, started: Date()))
        lock.unlock()
        LogStore.shared.log("[run-start] #\(number) \(title)")
        if let debug { LogStore.shared.log("[debug-log] #\(number) \(debug)") }
        writeHeader()
    }

    /// The session itself began for the newest run of `title`; true when there was one.
    @discardableResult static func began(title: String) -> Bool {
        guard enabled else { return false }
        lock.lock()
        guard let i = runs.lastIndex(where: { $0.title == title && $0.ended == nil }) else { lock.unlock(); return false }
        runs[i].began = true
        lock.unlock()
        writeHeader()
        return true
    }

    static func stepped(_ name: String, seconds: Double) {
        guard enabled else { return }
        lock.lock()
        guard let i = runs.indices.last, runs[i].ended == nil else { lock.unlock(); return }
        runs[i].lastStep = "\(name) +\(String(format: "%.1f", seconds)) s"
        lock.unlock()
        writeHeader()
    }

    static func ended(_ words: String, seconds: Double, quit: String = "?") {
        guard enabled else { return }
        lock.lock()
        guard let i = runs.indices.last, runs[i].ended == nil else { lock.unlock(); return }
        runs[i].ended = words; runs[i].seconds = seconds
        let number = runs[i].number
        let run = runs[i]
        lock.unlock()
        if run.began { FlightRecorder.runEnded(started: run.started) }   // (flight-recorder) before [run-end], inside the run
        LogStore.shared.log("[run-end] #\(number)")
        writeHeader()
        RunLedger.ended(run: run, words: words, seconds: seconds, quit: quit)   // (run-ledger)
    }

    /// The previous app run ended in a game ([last-run]).
    static func previousRun(_ words: String) {
        guard enabled else { return }
        lock.lock(); previous = words; lock.unlock()
        writeHeader()
    }

    static func duration(_ seconds: Double) -> String {
        seconds < 90 ? "\(Int(seconds.rounded())) s" : seconds < 5400 ? "\(Int((seconds / 60).rounded())) min"
            : String(format: "%.1f h", seconds / 3600)
    }

    /// The block's text, padded to `headerBytes` (the oldest runs leave first when it is full).
    static func headerText() -> String {
        lock.lock()
        let runs = self.runs, previous = self.previous
        lock.unlock()
        let cfg = MadeiraConfig.all().sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: "; ")
        var top = [firstLine,
                   "Build: \(BuildStamp.text) · \(device) · Madeira opened \(LogTrail.clock(started))",
                   "madeira.cfg: " + LogTrail.clip(cfg.isEmpty ? "none" : cfg, 600)]
        if let previous { top.append("Previous run: " + LogTrail.clip(previous, 400)) }
        top.append(runs.isEmpty ? "Game runs: none yet" : "Game runs (\(runs.count)):")
        var groups: [[String]] = []   // (review 7) one group per run, trimmed whole
        for run in runs {
            var lines: [String] = []
            var line = "  \(run.number). \(run.title)" + (run.store.isEmpty ? "" : " (\(run.store))") + ", started \(LogTrail.clock(run.started)): "
            if let ended = run.ended {
                line += (run.seconds.map { "ran \(duration($0)), " } ?? "") + ended
            } else {
                line += "running" + (run.lastStep.map { ", last step \($0)" } ?? "")
            }
            lines.append(LogTrail.clip(line, 400))
            if !run.settings.isEmpty { lines.append("     settings: " + LogTrail.clip(run.settings, 200)) }   // (log-settings)
            lines.append("     its config: " + LogTrail.clip(run.config, 400))
            if let debug = run.debug { lines.append("     " + LogTrail.clip(debug, 200)) }
            groups.append(lines)
        }
        let end = [lastLine, "(The full log follows.)"]
        func joined(_ body: [String]) -> String { (top + body + end).joined(separator: "\n") + "\n" }
        while joined(groups.flatMap { $0 }).utf8.count > headerBytes - 2, groups.count >= 2 { groups.removeFirst() }
        var text = joined(groups.flatMap { $0 })
        while text.utf8.count > headerBytes - 2 { text.removeLast(); }
        let pad = headerBytes - 1 - text.utf8.count
        return text + String(repeating: " ", count: max(0, pad)) + "\n"
    }

    private static let fileLock = NSLock()
    /// The block alone, as the log file's first bytes (LogStore.init and clear()).
    static func initialHeader() -> String { enabled ? headerText() : "" }

    /// Rewrites the block in place, only while the file still starts with it (a cleared or
    /// replaced log is left alone, so no log line is ever written over).
    static func writeHeader() {
        guard enabled else { return }
        let text = headerText()
        guard let data = text.data(using: .utf8), data.count == headerBytes else { return }
        let url = LogStore.shared.logURL
        fileLock.lock(); defer { fileLock.unlock() }
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: firstLine.utf8.count),
              String(decoding: head, as: UTF8.self) == firstLine,
              ((try? handle.seekToEnd()) ?? 0) >= UInt64(headerBytes) else { return }
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: data)
    }

    // MARK: One run, for Get Help

    /// One game's last run, small enough to send: the summary block, then from that run's
    /// [run-start] to its [run-end] (or the end of the file): every line Madeira wrote, Wine's
    /// error lines (at most `wineErrors`), and the run's last `tailLines` lines; cut in the
    /// middle past `maxBytes`. `game` nil: the last run of any game. Looks in this run's log,
    /// then the previous app run's, then the last log that had a game. Reads files of tens
    /// of MB: call it off the main thread. nil when no run is found.
    static func lastRunText(game: String? = nil, maxBytes: Int = 200_000, tailLines: Int = 200, wineErrors: Int = 300) -> String? {
        let docs = LogStore.shared.logURL.deletingLastPathComponent()
        for name in ["madeira-log.txt", "madeira-log.prev.txt", LogSummary.gameLogName] {
            if let text = lastRun(in: docs.appendingPathComponent(name), game: game, maxBytes: maxBytes,
                                  tailLines: tailLines, wineErrors: wineErrors) {
                return text
            }
        }
        return nil
    }

    static func lastRun(in url: URL, game: String?, maxBytes: Int, tailLines: Int, wineErrors: Int) -> String? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return slice(text.split(separator: "\n", omittingEmptySubsequences: false), game: game,
                     maxBytes: maxBytes, tailLines: tailLines, wineErrors: wineErrors)
    }

    /// The cutting itself, on the log's lines (host-tested in Python: check-log-trail.py mirrors it).
    static func slice(_ lines: [Substring], game: String?, maxBytes: Int, tailLines: Int, wineErrors: Int) -> String? {
        // The summary block: the file's first lines up to its last line.
        var header: [Substring] = []
        if lines.first.map({ $0.hasPrefix(firstLine) }) == true, let end = lines.firstIndex(where: { $0.hasPrefix(lastLine) }) {
            header = Array(lines[...end])
        }
        // The last [run-start] (of `game`).
        var startIndex: Int?, number: String?
        for i in lines.indices.reversed() {
            guard let r = lines[i].range(of: "[run-start] #") else { continue }
            let rest = lines[i][r.upperBound...]
            let n = rest.prefix { $0.isNumber }
            let title = rest.dropFirst(n.count + 1)
            if let game, title.trimmingCharacters(in: .whitespaces) != game { continue }
            startIndex = i; number = String(n); break
        }
        guard let startIndex, let number else { return nil }
        let endMarker = "[run-end] #\(number)"
        var endIndex = lines.count - 1
        for i in startIndex..<lines.count where lines[i].contains(endMarker) { endIndex = i; break }
        let run = lines[startIndex...endIndex]
        let tailStart = max(startIndex, endIndex - tailLines + 1)
        var out: [Substring] = header
        if !header.isEmpty { out.append("") }
        out.append("--- One game run: Madeira's lines, Wine's errors, and its last \(tailLines) lines ---")
        var errors = 0
        var crashLines = 0
        // (crash-capture) Wine's "[crash-report]" block is kept line for line (80 lines at most); it has no
        // time stamp, so without this rule it would be cut with the other Wine lines.
        let keepCrash = MadeiraConfig.flag("MADEIRA_REPORT_CRASH_BLOCK")
        for i in run.indices {
            let line = lines[i]
            let madeira = line.hasPrefix("[") && line.dropFirst().prefix(12).filter({ $0 == ":" }).count == 2
            let wineError = line.contains(":err:") || line.contains("wine: ") || line.contains("Unhandled ")
            if keepCrash, crashLines < 80, line.contains("[crash-report]") { out.append(line); crashLines += 1; continue }
            if i >= tailStart || madeira { out.append(line) }
            else if wineError, errors < wineErrors { out.append(line); errors += 1 }
        }
        var result = out.joined(separator: "\n") + "\n"
        if result.utf8.count > maxBytes {
            let keep = maxBytes / 2
            let head = String(result.prefix(keep))
            let tail = String(result.suffix(keep))
            result = head + "\n--- (cut here: the run's lines were over \(maxBytes / 1000) KB) ---\n" + tail
        }
        return result
    }
}

/// [plain-time] Clock text without Foundation's DateFormatter (ICU), for LogTrail.clock and
/// CrashReports.stamp: "HH:mm:ss" or "yyyy-MM-dd HH:mm:ss", local time or UTC.
enum PlainTime {
    static func text(_ date: Date, utc: Bool, withDate: Bool) -> String {
        var t = time_t(date.timeIntervalSince1970.rounded(.down))
        var parts = tm()
        if utc { gmtime_r(&t, &parts) } else { localtime_r(&t, &parts) }
        let hms = String(format: "%02d:%02d:%02d", parts.tm_hour, parts.tm_min, parts.tm_sec)
        guard withDate else { return hms }
        return String(format: "%04d-%02d-%02d ", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday) + hms
    }
}

// MARK: (run-ledger, keep-lastgood, log-settings, log-lastrun) one change, four switches
//
// env.MADEIRA_RUN_LEDGER = 0      no run-ledger.txt (one tab-separated line per game launch)
// env.MADEIRA_KEEP_LASTGOOD = 0   no run-history/<game>/good.txt and fail.txt
// env.MADEIRA_LOG_SETTINGS = 0    no "settings:" line under each game run in the log's summary block
// env.MADEIRA_LOG_LASTRUN = 0     shared logs do not get the previous Madeira launch's last game run
//
// Files live in Documents/run-history/ (NOT Documents/logs: Get Help reads every .txt there as a
// game log). Everything written is scrubbed (PrivacyScrub). Nothing here changes the game's launch.
enum RunLedger {
    private static func configHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    static let ledgerOn = MadeiraConfig.flag("MADEIRA_RUN_LEDGER")
    static let keepOn = MadeiraConfig.flag("MADEIRA_KEEP_LASTGOOD")
    static let settingsOn = MadeiraConfig.flag("MADEIRA_LOG_SETTINGS")
    static let lastRunOn = MadeiraConfig.flag("MADEIRA_LOG_LASTRUN")
    static let ledgerName = "run-ledger.txt"
    static let maxLines = 300
    static let keepCap = 20 * 1024 * 1024
    static let runCap = 2 * 1024 * 1024
    static let shareCap = 600 * 1024
    private static let lock = NSLock()
    private static let queue = DispatchQueue(label: "madeira.run-ledger", qos: .utility)

    static var folder: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("run-history", isDirectory: true)
    }

    /// "32-bit · controller keys · display 1408x648 fit · launch desktop · fps 1": the Game details settings.
    static func settingsText(_ e: LibraryEntry) -> String {
        guard settingsOn else { return "" }
        return ["\(e.bits)-bit", "controller \(e.controllerMode ?? "game's own")", "display \(e.resolution) \(e.display ?? "fit")",
                "launch \(e.launchMode ?? "direct")", "fps mode \(e.fpsMode)"].joined(separator: " \u{B7} ")
    }

    static func field(_ s: String) -> String {
        PrivacyScrub.line(s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " "))
    }

    /// One ledger line (pure: check-run-ledger.py mirrors it).
    static func line(_ f: [String]) -> String { f.map(field).joined(separator: "\t") }

    static func stamp() -> String { PlainTime.text(Date(), utc: true, withDate: true) + "Z" }

    static let header = "# run ledger, one line per game launch, tab separated: time(UTC) | build | game | store | device | "
        + "madeira.cfg hash | game cfg hash | quit by | seconds | last step | end | ended"

    /// A run reached its [run-end].
    static func ended(run: LogRuns.Run, words: String, seconds: Double, quit: String) {
        if ledgerOn {
            let cfg = MadeiraConfig.all().sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: "; ")
            append(line([stamp(), BuildStamp.text, run.title, run.store, LogRuns.device, configHash(cfg),
                         configHash(run.config), quit, String(Int(seconds.rounded())), run.lastStep ?? "-", words, "yes"]))
        }
        if keepOn { keepRun(title: run.title, number: run.number, words: words, seconds: seconds, quit: quit) }
    }

    /// The previous app run ended in a game without a [run-end] ([last-run]).
    static func unknownEnd(game: String, words: String) {
        guard ledgerOn else { return }
        append(line([stamp(), BuildStamp.text, game, "-", "-", "-", "-", "unknown", "-", "-", words, "unknown"]))
    }

    private static func append(_ text: String) {
        queue.async {
            guard let dir = folder else { return }
            lock.lock(); defer { lock.unlock() }
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(ledgerName)
            var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
            lines.append(text)
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
            try? ([header] + lines).joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // The history folder is visible in Files. Never follow links or read
    // arbitrarily large replacements while preparing a shared diagnostic.
    private static func savedText(_ file: URL) -> String? {
        guard let folder else { return nil }
        let base = folder.deletingLastPathComponent().resolvingSymlinksInPath()
        let history = base.appendingPathComponent(folder.lastPathComponent)
        guard file.resolvingSymlinksInPath().path.hasPrefix(history.path + "/"),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 2 * runCap else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    /// The last `count` ledger lines, for shared logs and Get Help.
    static func tailText(_ count: Int = 40, game: String? = nil) -> String? {
        guard ledgerOn, let dir = folder, let text = savedText(dir.appendingPathComponent(ledgerName)) else { return nil }
        let lines = text.split(separator: "\n").map(String.init)
        // (review 6) A share for one game lists only that game's launches; Settings (no game named) lists all.
        let want = game.map(field)
        let body = lines.filter { !$0.hasPrefix("#") && (want == nil || $0.split(separator: "\t", omittingEmptySubsequences: false).dropFirst(2).first.map(String.init) == want) }.suffix(count)
        return body.isEmpty ? nil : "\n\n## Run ledger (last \(body.count) game launches, newest last; \(lines.first ?? ""))\n" + body.joined(separator: "\n") + "\n"
    }

    // MARK: last good and last fail run per game

    static func gameFolder(_ title: String) -> URL? {
        let name = ClaudeHelp.safeName(title)
        return folder?.appendingPathComponent(name.allSatisfy { $0 == "." } ? "Game" : name, isDirectory: true)   // (review 8) never "." or ".."
    }

    /// Cuts the run from madeira-log.txt a moment later (the [run-end] line is written by then), scrubs it and
    /// keeps it as good.txt (60 s or more, and a user quit or exit code 0) or fail.txt.
    static func keepRun(title: String, number: Int, words: String, seconds: Double, quit: String) {
        queue.asyncAfter(deadline: .now() + 3) {
            guard let docs = ClaudeHelp.documents, let dir = gameFolder(title) else { return }
            let log = docs.appendingPathComponent("madeira-log.txt")
            // (review 1, 3) The run is found by its number, and the log is streamed: only the kept head and
            // tail are held, and only those lines are scrubbed.
            let startMark = "[run-start] #\(number) \(title)", endMark = "[run-end] #\(number)"
            let half = runCap / 2
            var head: [String] = [], tail: [String] = [], tailStart = 0, headBytes = 0, tailBytes = 0
            var inRun = false, dropped = 0
            LogLines.scan(in: log) { l in
                if !inRun { if l.hasSuffix(startMark) { inRun = true; head = [l]; headBytes = l.utf8.count + 1 }; return true }
                if tail.isEmpty, headBytes + l.utf8.count + 1 <= half { head.append(l); headBytes += l.utf8.count + 1 }
                else {
                    tail.append(l); tailBytes += l.utf8.count + 1
                    while tailBytes > half, tailStart < tail.count { tailBytes -= tail[tailStart].utf8.count + 1; tailStart += 1; dropped += 1 }
                    if tailStart > 4096 { tail.removeFirst(tailStart); tailStart = 0 }
                }
                return !l.hasSuffix(endMark)
            }
            guard inRun else { return }
            // (review 2) Good = 60 s or more and the player quit with a window up, or it ended itself with exit code 0.
            let good = seconds >= 60 && (quit == "user" || (quit == "normal" && words.contains("exit code 0")))
            var out = [PrivacyScrub.line("# \(title), run #\(number), \(good ? "good" : "failed"): \(words), \(Int(seconds.rounded())) s, \(BuildStamp.text)")]   // (review 4) scrubbed
            out += head.map(PrivacyScrub.line)
            if dropped > 0 { out.append("--- (cut here: \(dropped) lines of the middle left out, the run was over \(runCap / 1_000_000) MB) ---") }
            out += tail[tailStart...].map(PrivacyScrub.line)
            let text = out.joined(separator: "\n") + "\n"
            lock.lock(); defer { lock.unlock() }
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? text.write(to: dir.appendingPathComponent(good ? "good.txt" : "fail.txt"), atomically: true, encoding: .utf8)
            prune()
        }
    }

    /// Oldest game folders go first until run-history is under keepCap.
    private static func prune() {
        guard let dir = folder else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        var games = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        func size(_ u: URL) -> Int {
            ((try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        }
        func when(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        var total = games.reduce(0) { $0 + size($1) }
        games.sort { when($0) < when($1) }
        while total > keepCap, let oldest = games.first {
            total -= size(oldest); try? fm.removeItem(at: oldest); games.removeFirst()
        }
    }

    // MARK: what a shared log gets added

    /// "## Last good run" / "## Last failed run" for `title`, each cut to shareCap (newest end kept).
    static func gameRuns(title: String?, skipping firstLine: String? = nil) -> String {
        guard keepOn, let title, !title.isEmpty, let dir = gameFolder(title) else { return "" }
        var out = ""
        for (name, head) in [("fail.txt", "Last failed run"), ("good.txt", "Last good run")] {
            guard let text = savedText(dir.appendingPathComponent(name)), !text.isEmpty else { continue }
            // (review 5) The shared log is this same run: do not add it twice.
            if let firstLine, text.split(separator: "\n", maxSplits: 2).dropFirst().first.map(String.init) == PrivacyScrub.line(firstLine) { continue }
            let cut = text.utf8.count > shareCap
            out += "\n\n## \(head) of \(title) (kept by Madeira" + (cut ? ", start cut to \(shareCap / 1000) KB" : "") + ")\n"
                + (cut ? String(text.suffix(shareCap)) : text)
        }
        return out
    }

    /// (log-lastrun) The previous Madeira launch's last game run, for a shared log that has none of it
    /// (this launch's log, or a share made after Madeira was opened again).
    static func previousLaunchRun() -> String {
        guard lastRunOn, let docs = ClaudeHelp.documents else { return "" }
        let prev = docs.appendingPathComponent("madeira-log.prev.txt")
        guard let text = LogRuns.lastRun(in: prev, game: nil, maxBytes: 300_000, tailLines: 200, wineErrors: 300) else { return "" }
        return "\n\n## Last game run of the previous Madeira launch (madeira-log.prev.txt)\n" + PrivacyScrub.text(text)
    }

    /// Bytes a share can add after the full log: reserve them so the file stays near its cap.
    static func extras(title: String?, log: URL? = nil) -> String {
        var first: String?
        if let log { LogLines.scan(in: log) { first = $0; return false } }
        return (tailText(game: title) ?? "") + gameRuns(title: title, skipping: first)
    }
}

// MARK: - (flight-recorder) Wine's ring of extra traces, copied into the log when a run ends
//
// Cameron, Nov 21: "is there like an ultimate perfect log that we can make every time? ... you always
// have to add stuff to it". Wine (dlls/ntdll/unix/debug.c, flight_take) formats a few extra trace
// channels (by default DLL loads and the loader's, process and thread code's warnings) into a fixed
// ring in Library/Caches/flight-recorder.bin instead of the log, so they cost no log writes and no
// LogStore parsing. The file outlives a crash or an iOS kill; it is not in Documents (no Files app,
// no backup). When a game run ends (Stop, quit, a crash, the game closing), its last 60 s go into
// madeira-log.txt just before [run-end], so every shared log and Get Help report carries them. After
// Madeira itself died mid-game ([last-run]), they go at the end of madeira-log.prev.txt.
//
// Lines are scrubbed (PrivacyScrub), repeats are counted, at most 256 KB (newest) go in. The log's
// own readers skip "] [flight] " lines (LogStore.shouldDropLine, HelpReport.noiseTags, LogSummary).
// Off switch: env.MADEIRA_FLIGHT = 0 (Wine adds no channels; nothing is copied).
// Also: env.MADEIRA_FLIGHT_CHANNELS = trace+seh,trace+module (only trace+/warn+ entries) for more,
//       env.MADEIRA_FLIGHT_MB = <1-64> for the ring's size (default 8). Wine reads these once per
//       Madeira launch.
// Layout (keep in step with debug.c): 4096-byte header {magic "MFR1", slot size, slots, version,
// next (UInt64 @16), opened_ms (UInt64 @24)}, then slots of 512 bytes {seq (0 = being written), ms,
// len (UInt16 @16), text @20}.
enum FlightRecorder {
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_FLIGHT") }
    static let window: TimeInterval = 60
    static let maxBytes = 256 * 1024
    /// (flight-recorder 2) The run's first seconds too, up to 96 KB of the 256 KB. Off: env.MADEIRA_FLIGHT_START = 0.
    static let startWindow: TimeInterval = 30
    static let startBytes = 96 * 1024
    static var startOn: Bool { MadeiraConfig.flag("MADEIRA_FLIGHT_START") }
    static let fileName = "flight-recorder.bin"
    static let tag = "] [flight] "

    static var url: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(fileName)
    }

    struct Line { let seq: UInt64; let ms: UInt64; let text: String }

    struct Scan {
        var lines: [Line] = []
        var written: UInt64 = 0, opened: UInt64 = 0, newest: UInt64 = 0
        var oldestAll = UInt64.max      // oldest finished line in the whole ring
        var oldestIn = UInt64.max       // oldest line from `fromMS` to `toMS`
        var countIn = 0                 // lines from `fromMS` to `toMS`
        var slots = 0
        var startSeen = 0, endSeen = 0     // candidate lines of each part, decoded or not (budget only)
    }

    /// (flight-recorder 2 review, must-fix 1) What `block` may decode: the oldest lines before `startTo`
    /// up to `startBytes` raw bytes, and the newest from `endFrom` up to `endBytes`. Raw bytes are read from
    /// the slot headers, so a ring full of lines costs no more than the 256 KB the block can show.
    struct Budget { let startTo: UInt64, endFrom: UInt64, startBytes: Int, endBytes: Int }

    /// The ring file, read once per block (a plain read, not mapped: Wine may replace the file at the next start).
    static func read() -> Data? {
        guard let url, let data = try? Data(contentsOf: url), data.count >= 4096 else { return nil }
        return data
    }

    /// One pass over the slots: header numbers for all, and only the lines from `fromMS` to `toMS` that
    /// `budget` allows are turned into text (oldest first). (flight-recorder 2 review 1: never decode
    /// the whole run.)
    static func scan(_ data: Data, fromMS: UInt64, toMS: UInt64, budget: Budget? = nil) -> Scan {
        data.withUnsafeBytes { raw in
            var s = Scan()
            func u32(_ at: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: at, as: UInt32.self) }
            func u64(_ at: Int) -> UInt64 { raw.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
            guard u32(0) == 0x3152464d, u32(4) == 512, u32(12) == 1 else { return s }
            let slots = Int(u32(8))
            s.written = u64(16); s.opened = u64(24); s.slots = slots
            guard slots > 0, 4096 + slots * 512 <= raw.count else { return s }
            struct Cand { let seq: UInt64; let ms: UInt64; let at: Int; let len: Int }
            var starts: [Cand] = [], ends: [Cand] = []
            for i in 0..<slots {
                let at = 4096 + i * 512
                let seq = u64(at)
                // A slot holds line seq-1 at index (seq-1) % slots; anything else is torn or stale.
                guard seq != 0, seq <= s.written, Int((seq - 1) % UInt64(slots)) == i else { continue }
                let ms = u64(at + 8)
                s.newest = max(s.newest, ms)
                s.oldestAll = min(s.oldestAll, ms)
                guard ms >= fromMS, ms <= toMS else { continue }   // time first: only these are decoded
                s.countIn += 1
                s.oldestIn = min(s.oldestIn, ms)
                guard let b = budget else { continue }   // nothing is decoded without a budget
                let len = min(Int(raw.loadUnaligned(fromByteOffset: at + 16, as: UInt16.self)), 492)
                if ms < b.startTo { starts.append(Cand(seq: seq, ms: ms, at: at, len: len)) }
                else if ms >= b.endFrom { ends.append(Cand(seq: seq, ms: ms, at: at, len: len)) }
            }
            guard let b = budget else { return s }
            s.startSeen = starts.count; s.endSeen = ends.count
            var chosen: [Cand] = []
            var used = 0
            for c in starts.sorted(by: { $0.seq < $1.seq }) { if used >= b.startBytes { break }; chosen.append(c); used += c.len }
            used = 0
            for c in ends.sorted(by: { $0.seq > $1.seq }) { if used >= b.endBytes { break }; chosen.append(c); used += c.len }
            for c in chosen {
                let bytes = UnsafeRawBufferPointer(rebasing: raw[(c.at + 20)..<(c.at + 20 + c.len)])
                s.lines.append(Line(seq: c.seq, ms: c.ms, text: String(decoding: bytes, as: UTF8.self)))
            }
            s.lines.sort { $0.seq < $1.seq }
            return s
        }
    }

    static func ms(_ date: Date) -> UInt64 { UInt64(max(0, date.timeIntervalSince1970 * 1000)) }

    /// Up to `cap` bytes of `picked` as log lines, scrubbed, repeats counted. `keepEnd`: the cap keeps the
    /// newest lines, else the oldest. Returns the lines, how many ring lines went in and how many were cut.
    static func render(_ picked: [Line], cap: Int, keepEnd: Bool) -> (lines: [String], shown: Int, cut: Int) {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss.SSS"
        var body: [String] = []
        var size = 0, shown = 0, cut = 0
        var last: String?
        var repeats = 0
        let note = keepEnd ? "below" : "above"
        func flushRepeat() {
            if repeats > 0 { body.append("    (the line \(note) \(repeats) more time\(repeats == 1 ? "" : "s"))"); repeats = 0 }
        }
        for line in keepEnd ? picked.reversed() : picked {
            if size >= cap { cut += 1; continue }
            let stamp = "[\(clock.string(from: Date(timeIntervalSince1970: Double(line.ms) / 1000)))" + tag
            // A slot can hold several lines of one trace: each gets the tag.
            let parts = line.text.split(separator: "\n", omittingEmptySubsequences: true)
            for part in keepEnd ? parts.reversed() : parts {
                let text = PrivacyScrub.line(String(part))
                if text == last { repeats += 1; continue }
                flushRepeat()
                last = text
                let out = stamp + text
                body.append(out)
                size += out.utf8.count + 1
            }
            shown += 1
        }
        flushRepeat()
        return (keepEnd ? body.reversed() : body, shown, cut)
    }

    /// The block for the log, "" when off or nothing is in the window. (flight-recorder 2) Two parts: the
    /// run's first `startWindow` s (adapter, device and driver setup, which a long run would push out of
    /// the last minute) and its last `window` s. `died`: the run's end is the ring's newest line, and
    /// nothing older than the launch that wrote it.
    static func block(from: Date?, to: Date = Date(), died: Bool = false, withStart: Bool = true, why: String) -> String {
        guard enabled, let data = read() else { return "" }
        var toMS = ms(to) + 2000
        var fromMS = from.map(ms) ?? 0
        if died {
            // Header numbers only: the newest line and the launch it came from.
            let probe = scan(data, fromMS: UInt64.max, toMS: UInt64.max)
            guard probe.newest > 0 else { return "" }
            toMS = probe.newest
            fromMS = max(fromMS, probe.opened)
        }
        let endFrom = max(fromMS, toMS > UInt64(window * 1000) ? toMS - UInt64(window * 1000) : 0)
        // Pass 1, nothing decoded: where the run's kept lines begin.
        let head = scan(data, fromMS: fromMS, toMS: toMS, budget: nil)
        guard head.countIn > 0 else { return "" }
        let first = head.oldestIn
        let wantStart = startOn && withStart
        let startTo = wantStart ? min(endFrom, first + UInt64(startWindow * 1000)) : first
        // Pass 2: only the two parts are decoded, and only as many lines as the cap can show (raw bytes, with
        // a quarter more for scrubbing and repeat folding).
        let two = scan(data, fromMS: fromMS, toMS: toMS,
                       budget: Budget(startTo: startTo, endFrom: endFrom, startBytes: wantStart ? startBytes * 5 / 4 : 0, endBytes: maxBytes * 5 / 4))
        let startPart = wantStart ? two.lines.filter { $0.ms < startTo } : []
        let endPart = two.lines.filter { $0.ms >= endFrom }
        let startLeft = wantStart ? two.startSeen - startPart.count : 0   // in the ring, not decoded (over the cap)
        let endLeft = two.endSeen - endPart.count
        guard !startPart.isEmpty || !endPart.isEmpty else { return "" }
        // The ring went round during the run: its oldest kept line is newer than the run's start.
        let wrapped = head.written > UInt64(head.slots) && head.oldestAll > fromMS && from != nil
        var out = ["=== Flight recorder (\(why)): Wine's extra traces; \(head.written) lines recorded since the ring was made ==="]
        var startUsed = 0
        if !startPart.isEmpty {
            let r = render(startPart, cap: startBytes, keepEnd: false)
            let label = wrapped ? "the oldest \(Int(startWindow)) s still kept (the ring went round; the run's very start is gone)"
                                : "the run's first \(Int(startWindow)) s"
            out.append("--- \(label): \(r.shown) lines" + (r.cut + startLeft > 0 ? ", \(r.cut + startLeft) later lines left out (cap)" : "") + " ---")
            out += r.lines
            startUsed = r.lines.reduce(0) { $0 + $1.utf8.count + 1 }
            let skipped = head.countIn - two.startSeen - two.endSeen
            if skipped > 0 { out.append("--- \(skipped) lines between the two parts left out ---") }
        }
        if !endPart.isEmpty {
            let r = render(endPart, cap: max(maxBytes - startUsed, maxBytes - startBytes), keepEnd: true)
            out.append("--- the last \(Int(window)) s: \(r.shown) lines" + (r.cut + endLeft > 0 ? ", \(r.cut + endLeft) older lines left out (cap)" : "") + " ---")
            out += r.lines
        }
        out.append("=== end of flight recorder ===")
        return out.joined(separator: "\n") + "\n"
    }

    /// (flight-recorder 2 review 4) Every write of a block into madeira-log.txt goes through this queue, so a
    /// hang dump still being made lands before the run's [run-end] line.
    static let queue = DispatchQueue(label: "madeira.flight-recorder", qos: .utility)
    private static var endedAt: Date?   // only touched on `queue`

    /// A game stopped drawing (SessionSummary's hang detector): the last 60 s of this session, now.
    static func hangDump(started: Date, seconds: Int) {
        queue.async {
            // (must-fix 4) The run this stall belongs to already ended: its block and [run-end] are written, so a
            // dump now would land under no run or the next one.
            if let e = endedAt, e >= started { return }
            let text = block(from: started.addingTimeInterval(-5), withStart: false, why: "no new frame for \(seconds) s")
            guard !text.isEmpty else { return }
            LogStore.shared.flushRepeats()
            append(text, to: LogStore.shared.logURL)
        }
    }

    /// Appends `text` to a log file with O_APPEND, so Wine's own appends are never overwritten.
    static func append(_ text: String, to url: URL) {
        guard !text.isEmpty else { return }
        let fd = open(url.path, O_WRONLY | O_APPEND)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let data = Data(text.utf8)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// A run ended: its last 60 s into madeira-log.txt (before its [run-end] line). Only the
    /// lines in the window are decoded and at most 256 KB scrubbed, so this stays short.
    static func runEnded(started: Date) {
        queue.sync { endedAt = Date() }   // a hang dump still being written goes first; later ones are dropped
        let text = block(from: started.addingTimeInterval(-5), why: "the end of this game run")
        guard !text.isEmpty else { LogStore.shared.log("[flight-recorder] nothing recorded for this run"); return }
        LogStore.shared.flushRepeats()   // a held-back repeat count belongs before the block
        append(text, to: LogStore.shared.logURL)
        LogStore.shared.log("[flight-recorder] \(text.utf8.count) bytes copied into the log")
        // (must-fix 2) MADEIRA_FLIGHT_GPU was on but the ring was not recording (Wine's flight_init failed after the
        // bridge's checks: write/mmap error), so DXMT's debug lines went to the log. They were dropped from the live
        // view (LogStore); the file still has them.
        let n = LogStore.dxmtDropped.exchange()
        if n > 0 { LogStore.shared.log("[flight-recorder] \(n) DXMT debug lines reached the log while the ring was not recording (MADEIRA_FLIGHT_GPU is on); they were left out of the live view. Turn env.MADEIRA_FLIGHT_GPU off.", level: .info) }
    }


    /// Madeira died while a game ran: the ring's last 60 s go to the end of madeira-log.prev.txt.
    static func lastRunDied(started: Date, log: URL) {
        guard enabled else { return }
        let text = block(from: started, died: true, why: "the last 60 s before Madeira closed")
        guard !text.isEmpty else { return }
        append("\n" + text, to: log)
        LogStore.shared.log("[flight-recorder] recovered \(text.utf8.count) bytes into madeira-log.prev.txt")
    }
}
