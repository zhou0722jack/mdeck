import Foundation
import SwiftUI

final class LogStore: ObservableObject {
    static let shared = LogStore()

    /// One row per unique signature — semantically identical events bucket here.
    @Published var entries: [LogEntry] = []

    private let logFileURL: URL
    private let appendLock = NSLock()
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    // Tail-file reader (background)
    private var tail: LogTail?
    // madeira-bcd: thermal transitions, logged whether or not the HUD is shown
    private var thermalObserver: NSObjectProtocol?
    private var lastThermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    // Indices are local to one pending batch. Only the main thread accesses entries.
    private let stateLock = NSLock()
    // Pending batched diffs to apply on main thread
    private var pending: [LogEntry] = []
    private var pendingIndex: [String: Int] = [:]
    private var flushTimer: Timer?
    private var displaySuppressed = false

    func setDisplayActive(_ active: Bool) {
        let disabled = !MadeiraConfig.flag("MADEIRA_UI_LOG_IDLE")
        let suppress = !active && !disabled
        stateLock.lock(); displaySuppressed = suppress; stateLock.unlock()
        tail?.setDisplayPaused(suppress)
        fputs("[ui-log-idle] display parsing suspended=\(suppress ? 1 : 0); file capture unchanged\n", stderr)
    }

    /// When true, UI flushes slowly (1.5s) instead of normally (200ms). Used
    /// during Wine runtime so SwiftUI list churn doesn't drag frame pacing.
    /// Tail reader keeps running either way — pending entries just batch up
    /// longer before reaching @Published. Setting this restarts the timer.
    var uiPaused = false {
        didSet { if oldValue != uiPaused { rescheduleFlush() } }
    }

    // Flush intervals (seconds)
    private let fastFlushInterval: TimeInterval = 0.2
    private let slowFlushInterval: TimeInterval = 1.5

    // Cap on distinct entries kept in memory
    private let maxEntries = 200

    struct LogEntry: Identifiable {
        let id = UUID()
        var firstTimestamp: Date
        var lastTimestamp: Date
        var signature: String
        var lastRaw: String
        var count: Int
        var level: Level

        enum Level: String {
            case info = "INFO"
            case success = "OK"
            case error = "ERR"
            case debug = "DBG"
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        logFileURL = docs.appendingPathComponent("madeira-log.txt")

        // ml601: ROTATE, don't destroy.
        //
        // This used to truncate unconditionally, so relaunching the app before
        // pulling wiped the previous run. That cost us the first run in which
        // Steam's Library view actually rendered content (2026-08-09) — a result
        // we had never seen before and could not get back. Runs here are
        // expensive and often not reproducible on demand, so the previous log is
        // worth one file's worth of disk.
        //
        // Pull the previous run with the usual devicectl command, substituting
        // Documents/madeira-log.prev.txt for Documents/madeira-log.txt.
        let prevLogURL = docs.appendingPathComponent("madeira-log.prev.txt")
        if FileManager.default.fileExists(atPath: logFileURL.path) {
            try? FileManager.default.removeItem(at: prevLogURL)
            try? FileManager.default.moveItem(at: logFileURL, to: prevLogURL)
        }
        let recovering = LogTrail.recover(previous: prevLogURL)
        try? LogRuns.initialHeader().write(to: logFileURL, atomically: true, encoding: .utf8)   // madeira-log-summary: the block at the top
        // A session that never returned to the library (a crash, Force close) wrote
        // no madeira-summary.txt; summarize it now. A launch without a session
        // leaves the last summary in place (LogSummary.write).
        if !recovering, FileManager.default.fileExists(atPath: prevLogURL.path) {
            LogSummary.writeLater(from: prevLogURL, source: "madeira-log.prev.txt (the previous run)")
        }
        // Madeira swiped away from the app switcher ends without returning to the
        // library: summarize the session so far whenever Madeira goes to the background.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { [logFileURL] _ in
            var task = UIBackgroundTaskIdentifier.invalid
            task = UIApplication.shared.beginBackgroundTask(withName: "madeira-summary") {
                guard task != .invalid else { return }
                let finished = task; task = .invalid
                UIApplication.shared.endBackgroundTask(finished)
            }
            LogStore.shared.flushRepeats()
            DispatchQueue.global(qos: .utility).async {
                LogSummary.write(from: logFileURL, source: "madeira-log.txt (this session, up to when Madeira went to the background)")
                DispatchQueue.main.async {
                    guard task != .invalid else { return }
                    let finished = task; task = .invalid
                    UIApplication.shared.endBackgroundTask(finished)
                }
            }
        }

        // Start batch flush timer on main thread. Interval depends on uiPaused.
        DispatchQueue.main.async {
            self.rescheduleFlush()
        }

        // Tail the log file. Reads everything Wine + DXMT + FEX write via
        // dprintf(STDERR_FILENO, ...), wine_log_write, etc.
        tail = LogTail(path: logFileURL.path) { [weak self] line in
            LogTrail.see(line)   // a game's start steps, its errors and its end (LogTrail.swift)
            self?.tick(after: line)
            self?.handleRawLine(line)
        }
        tail?.start()

        // Also accept programmatic logs from Swift/ObjC code via existing
        // C callbacks (kept for compatibility with code that doesn't write
        // to the log file).
        wine_set_ui_log_callback { cStr in
            guard let cStr = cStr else { return }
            let message = String(cString: cStr)
            LogStore.shared.handleRawLine(message)
        }
        jit_set_log_callback { cStr in
            guard let cStr = cStr else { return }
            let message = String(cString: cStr)
            LogStore.shared.handleRawLine(message)
            // ml359: also persist — jit_log lines (incl. the [no-footprint]
            // verdict) previously reached only the UI view, which dies with
            // the app; pulled logs never contained them.
            LogStore.shared.appendToFile(message, level: .info)
        }

        // madeira-bcd: the HUD logged thermal transitions only while it was on
        // screen, so build 442's GTA V gameplay at ~34 fps with the P cores at
        // 1.5-1.7 GHz ([xp] GHz P=, 3.8-4.1 at the start) could not say whether
        // the phone was throttling. Log every transition, with the time, via
        // both notification and the periodic main-thread flush check.
        lastThermalState = ProcessInfo.processInfo.thermalState
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.recordThermalStateIfChanged(source: "notify")
        }
    }

    /// Documents/madeira-log.txt, this run's log.
    var logURL: URL { logFileURL }

    /// Keeps this session's log under the program's name as well:
    /// Documents/logs/<exe>-<yyyy-MM-dd_HH-mm-ss>.txt, e.g.
    /// Crysis64.exe-2026-09-26_12-05-00.txt, so a run can be found and sent
    /// without renaming madeira-log.txt by hand.
    ///
    /// A hard link, not a copy: Wine, wineserver and the app all append to
    /// madeira-log.txt through their own descriptors right up to a crash, and
    /// both names see every line. The next app launch rotates madeira-log.txt
    /// to a new file, which leaves this name holding the finished run. Keeps
    /// the newest `keep` runs. A Steam game started through Madeira Dock is
    /// named by ntdll instead (process_ios.c, madeira_steam_session_log).
    func startSessionLog(program: String, keep: Int = 40) {
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent().appendingPathComponent("logs")
        try? fm.createDirectory(atPath: dir.path, withIntermediateDirectories: true, attributes: nil)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let safe = program.map { "/\\:*?\"<>|".contains($0) ? "_" : $0 }
        let url = dir.appendingPathComponent(String(safe) + "-" + stamp.string(from: Date()) + ".txt")
        do {
            try fm.linkItem(at: logFileURL, to: url)
            log("Session log: logs/\(url.lastPathComponent)")
        } catch {
            log("Session log: could not link logs/\(url.lastPathComponent) (\(error.localizedDescription))", level: .error)
        }
        let process = ProcessInfo.processInfo
        log("[thermal] session start: \(DeviceLoadDiagnostics.thermalName(process.thermalState)) "
            + "(low-power=\(process.isLowPowerModeEnabled ? 1 : 0))")
        let runs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "txt" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        for old in runs.dropFirst(keep) { try? fm.removeItem(at: old) }
    }

    /// Once Wine points stderr at madeira-log.txt, the app's own log lines are
    /// written through stderr too (appendToFile); 0 keeps a per-call file handle.
    private static let viaStderr = MadeiraConfig.flag("MADEIRA_LOG_VIA_STDERR")

    /// Is fd 2 the log file itself (same device and inode)?
    private static func stderrIsFile(_ path: String) -> Bool {
        var err = stat(), file = stat()
        guard fstat(STDERR_FILENO, &err) == 0, stat(path, &file) == 0 else { return false }
        return err.st_dev == file.st_dev && err.st_ino == file.st_ino
    }

    /// Public entry point for Swift-side logging (kept for ContentView calls)
    func log(_ message: String, level: LogEntry.Level = .info) {
        // madeira-log-trail: an error says what was going on (the game and its last start step).
        let message = level == .error && LogTrail.enabled && !message.contains(" (during: ") ? message + LogTrail.during() : message
        handleRawLine(message)
        // Also append to the file so it shows up in pulled logs alongside Wine output
        guard Self.collapseRepeats else { appendToFile(message, level: level); return }
        // madeira-log-trail: the same line again within a minute is counted, not written; the
        // count is written before the next different line (or when Madeira goes to the background).
        repeatLock.lock()
        let now = Date()
        if message == lastWritten, now.timeIntervalSince(lastWrittenAt) < 60 {
            repeats += 1; lastWrittenAt = now
            repeatLock.unlock()
            return
        }
        let skipped = repeats, previous = lastWritten
        lastWritten = message; lastWrittenAt = now; repeats = 0
        repeatLock.unlock()
        if skipped > 0 { appendToFile(Self.repeatLine(skipped, previous), level: .info) }
        appendToFile(message, level: level)
    }

    /// (log-fixes) Wine, FEX and DXMT write into this file without a time. In each second that
    /// such lines arrive, one "[time]" line is written, so every one of them sits within about a
    /// second of a time (Sentry check Nov 9: 87-99% of a game's log had none).
    /// env.MADEIRA_LOG_TICK = 0 turns it off.
    private static let tickLines = MadeiraConfig.flag("MADEIRA_LOG_TICK")
    private var lastTick = 0
    func tick(after line: String) {
        guard Self.tickLines, !Self.hasTime(line) else { return }
        let second = Int(Date().timeIntervalSince1970)
        repeatLock.lock()
        let due = second != lastTick
        if due { lastTick = second }
        repeatLock.unlock()
        if due { appendToFile("[time]", level: .info) }
    }
    /// "[13:12:20.701] ..." (this file's own lines).
    static func hasTime(_ line: String) -> Bool {
        let u = line.utf8
        guard u.count > 3, u.first == UInt8(ascii: "[") else { return false }
        let second = u[u.index(after: u.startIndex)]
        return second >= UInt8(ascii: "0") && second <= UInt8(ascii: "9")
    }

    /// env.MADEIRA_LOG_COLLAPSE = 0 writes every repeated line again.
    private static let collapseRepeats = MadeiraConfig.flag("MADEIRA_LOG_COLLAPSE")
    private let repeatLock = NSLock()
    private var lastWritten = ""
    private var lastWrittenAt = Date.distantPast
    private var repeats = 0
    static func repeatLine(_ count: Int, _ line: String) -> String {
        "[log-repeat] repeated \(count) more time\(count == 1 ? "" : "s"): " + (line.count > 80 ? String(line.prefix(80)) + "…" : line)
    }
    /// Writes the count of lines held back as repeats.
    func flushRepeats() {
        repeatLock.lock()
        let skipped = repeats, previous = lastWritten
        repeats = 0; lastWritten = ""
        repeatLock.unlock()
        if skipped > 0 { appendToFile(Self.repeatLine(skipped, previous), level: .info) }
    }

    func drainSessionLog() { tail?.drain() }

    /// Called from tail-file callback (background queue) or C callback.
    private func handleRawLine(_ raw: String) {
        JITPoolMeter.note(raw)   // the overlay's JIT memory, also while the live log is hidden
        stateLock.lock(); let suppressed = displaySuppressed; stateLock.unlock()
        if suppressed { return }
        // Filter out lines we never want in UI (excessive byte spam, etc.)
        if shouldDropLine(raw) { return }

        let (sig, level) = LogPattern.canonicalize(raw)
        if sig.isEmpty { return }

        stateLock.lock()
        let now = Date()
        if let index = pendingIndex[sig] {
            pending[index].count += 1
            pending[index].lastRaw = raw
            pending[index].lastTimestamp = now
        } else {
            pendingIndex[sig] = pending.count
            pending.append(LogEntry(firstTimestamp: now, lastTimestamp: now, signature: sig,
                                    lastRaw: raw, count: 1, level: level))
        }
        stateLock.unlock()
    }

    /// (flight-recorder 2, must-fix 2) MADEIRA_FLIGHT_GPU on: the bridge expects DXMT debug lines in the flight ring.
    static var gpuOn: Bool {   // read when a DXMT line shows up (a game line sets it after launch), not cached
        guard let v = getenv("MADEIRA_FLIGHT_GPU") else { return false }
        return ["1", "on", "true", "yes"].contains(String(cString: v).lowercased())
    }
    final class DropCounter {
        private let lock = NSLock(); private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        func exchange() -> Int { lock.lock(); defer { lock.unlock() }; let v = n; n = 0; return v }
    }
    static let dxmtDropped = DropCounter()

    /// Filter rules for raw lines. Anything that returns true is dropped
    /// before signature canonicalization.
    private func shouldDropLine(_ raw: String) -> Bool {
        // Drop Wine's `trace:file:WriteFile` / `NtWriteFile` / `SysCall` chatter
        // — these are amplified by our own logging path (every dprintf is
        // dup2'd to the log fd, which then goes through Wine's file trace).
        // The signal lives in the original log lines, not these wrappers.
        if raw.contains("] [flight] ") { return true }   // (flight-recorder) the copied block: read it in the file (literal = FlightRecorder.tag, so host tests need no LogTrail.swift)
        // (flight-recorder 2, must-fix 2) With MADEIRA_FLIGHT_GPU on, DXMT debug lines belong in the ring. One that
        // reaches the log means the ring is not recording: do not parse a line per draw (the 1.35 s/frame class).
        // Counted here (no LogTrail.swift needed by host tests), reported by FlightRecorder.runEnded.
        if raw.contains("trace:dxmt: ") && Self.gpuOn { Self.dxmtDropped.add(); return true }
        if raw.contains("trace:file:WriteFile") { return true }
        if raw.contains("trace:file:NtWriteFile") { return true }
        if raw.contains("SysCall  NtWriteFile") { return true }
        if raw.contains("SysCall  NtQueryPerformanceCounter") { return true }
        if raw.contains("SysRet   NtWriteFile") { return true }
        if raw.contains("SysRet   NtQueryPerformanceCounter") { return true }
        // Drop verbose IR dispatch (already silenced in FEX, but defensive)
        if raw.contains("[iOS] Arm64JIT: Dispatching Op") { return true }
        if raw.contains("[iOS] Decoder:") { return true }
        return false
    }

    /// Reschedule flush timer with the appropriate interval for the current
    /// uiPaused state. Always runs on main RunLoop.
    private func rescheduleFlush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.flushTimer?.invalidate()
            let interval = self.uiPaused ? self.slowFlushInterval : self.fastFlushInterval
            self.flushTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.flushPending()
            }
        }
    }

    /// Main-thread thermal transition check, shared by notification and timer.
    private func recordThermalStateIfChanged(source: String) {
        let process = ProcessInfo.processInfo
        let current = process.thermalState
        guard current != lastThermalState else { return }
        let previous = lastThermalState
        lastThermalState = current
        log("[thermal] \(DeviceLoadDiagnostics.thermalName(previous)) -> \(DeviceLoadDiagnostics.thermalName(current)) "
            + "(low-power=\(process.isLowPowerModeEnabled ? 1 : 0), via=\(source))")
    }

    /// Apply pending changes to @Published entries (main thread).
    /// Runs on main thread, interval determined by uiPaused.
    private func flushPending() {
        recordThermalStateIfChanged(source: "poll")

        stateLock.lock()
        let batch = pending
        pending = []
        pendingIndex.removeAll(keepingCapacity: true)
        stateLock.unlock()
        guard !batch.isEmpty else { return }

        var rows = entries
        let indices = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.signature, $0.offset) })
        for entry in batch {
            if let index = indices[entry.signature] {
                rows[index].count += entry.count
                rows[index].lastTimestamp = entry.lastTimestamp
                rows[index].lastRaw = entry.lastRaw
            } else {
                rows.append(entry)
            }
        }
        if rows.count > maxEntries {
            rows.sort { $0.lastTimestamp < $1.lastTimestamp }
            rows.removeFirst(rows.count - maxEntries)
            rows.sort { $0.firstTimestamp < $1.firstTimestamp }
        }
        entries = rows
    }

    /// Keep Wine's O_APPEND descriptors and session hard links on the same inode.
    func clear() {
        do {
            try tail?.clear { [self] in
                appendLock.lock(); defer { appendLock.unlock() }
                let handle = try FileHandle(forWritingTo: logFileURL)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                LogTrail.logCleared()
                stateLock.lock()
                pending.removeAll()
                pendingIndex.removeAll()
                stateLock.unlock()
            }
            entries.removeAll()
        } catch {
            log("[log] clear failed: \(error.localizedDescription)", level: .error)
        }
    }

    /// Write to file (called from `log()` for Swift-side messages so they
    /// land in the file alongside Wine/FEX output, picked up by the tail
    /// reader).
    private func appendToFile(_ message: String, level: LogEntry.Level = .info) {
        // CDN workers, the sampling timer and main-thread messages can overlap.
        appendLock.lock(); defer { appendLock.unlock() }
        let line = "[\(dateFormatter.string(from: Date()))] [\(level.rawValue)] \(message)\n"
        // Once Wine has pointed stderr at this same file (O_APPEND,
        // WineProcessBridge), write through it. Device logs kept not
        // one line from here after Wine started, while every stderr line
        // arrived; the per-call handle below is the only difference, so the
        // one writer that demonstrably works is used. The tail reader already
        // shows stderr lines in the UI, exactly as it showed this file before.
        // MADEIRA_LOG_VIA_STDERR=0 keeps the per-call handle.
        if Self.viaStderr && Self.stderrIsFile(logFileURL.path) {
            fputs(line, stderr)
            return
        }
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logFileURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        }
    }
}

/// Make a new, scrubbed file when sharing. Never offer the live log URL as a fallback.
struct PrivateLogShare: View {
    @State private var ready: URL?
    @State private var busy = false
    @State private var failed = false
    var body: some View {
        Group {
            if let ready {
                ShareLink(item: ready) { Label("Share log", systemImage: "square.and.arrow.up") }
            } else {
                Button {
                    busy = true
                    let source = LogStore.shared.logURL
                    Task {
                        let result = await Task.detached(priority: .utility) { () -> URL? in
                            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-\(UUID().uuidString).txt")
                            do {
                                var errors = CrashReportsCore.Scanner()
                                try PrivacyScrub.copy(from: source, to: dest, slim: true) { errors.see($0) }
                                if !errors.errors.isEmpty {
                                    let handle = try FileHandle(forWritingTo: dest)
                                    defer { try? handle.close() }
                                    try handle.seekToEnd()
                                    let lines = errors.errors.map { "\($0.count) × \($0.text)" }
                                    try handle.write(contentsOf: Data(("\n[error-summary]\n" + lines.joined(separator: "\n") + "\n").utf8))
                                }
                                return dest
                            } catch {
                                try? FileManager.default.removeItem(at: dest)
                                return nil
                            }
                        }.value
                        busy = false
                        failed = result == nil
                        ready = result
                    }
                } label: { Label("Prepare private log", systemImage: "hand.raised") }
                .disabled(busy)
                if failed { Text("Could not prepare the log.") }
            }
        }
    }
}
