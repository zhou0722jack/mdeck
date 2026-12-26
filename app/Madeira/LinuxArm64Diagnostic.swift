// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import Darwin
import Foundation
import SwiftUI
import UIKit

struct LinuxArm64DiagnosticLink: View {
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("NativeGuest · Linux ARM64", systemImage: "cpu")
        }
        .sheet(isPresented: $presented) {
            NavigationStack {
                LinuxArm64Diagnostic()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { presented = false }
                        }
                    }
            }
        }
    }
}

struct LinuxArm64Diagnostic: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var worker: Task<String, Never>?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                if let worker {
                    ProgressView()
                    Button("Cancel", role: .cancel) { worker.cancel() }
                } else {
                    Button("Run ARM64 sample") { run(seconds: 0) }
                    #if NATIVEGUEST_STANDALONE
                    Button("Run P3.6 interpreter workload", action: compareJIT)
                    #else
                    Button("Compare interpreter and JIT", action: compareJIT)
                    #endif
                    Button("Run 60-second CPU baseline") { run(seconds: 60) }
                }
            } footer: {
                Text("The ARM64 sample runs offline. P3.6 uses the same workload for both modes when JIT is available.")
            }
            if let result {
                Section("NativeGuest") {
                    Text(verbatim: result.components(separatedBy: "\nNG_BASELINE_JSON ").first ?? result)
                        .font(.callout.monospaced()).textSelection(.enabled)
                    ShareLink(item: result) { Label("Share result", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .navigationTitle("Linux ARM64")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { worker?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { worker?.cancel() }
        }
    }

    private func run(seconds: Int) {
        guard worker == nil else { return }
        result = nil
        let job = Task.detached(priority: .utility) { runLinuxArm64Sample(seconds: seconds) }
        worker = job
        Task {
            result = await job.value
            worker = nil
        }
    }

    @MainActor private func compareJIT() {
        guard worker == nil else { return }
        result = nil
        #if NATIVEGUEST_STANDALONE
        let job = Task.detached(priority: .utility) {
            runP36(cache: nil, method: "Standalone diagnostic has no JIT pool.")
        }
        #else
        let lease = LinuxArm64JIT.acquire()
        let method = lease?.method ?? LinuxArm64JIT.unavailableReason
        let job = Task.detached(priority: .utility) {
            let report = runP36(cache: lease?.cache, method: method)
            if let lease, !(await lease.close()) {
                return "P3.6 · FAIL · JIT pool restoration failed. Restart mdeck."
            }
            return report
        }
        #endif
        worker = job
        Task {
            result = await job.value
            worker = nil
        }
    }
}

private func runLinuxArm64Sample() -> String {
    runLinuxArm64Sample(seconds: 0)
}

private func runP36(cache: OpaquePointer?, method: String) -> String {
    let expected = "p36 jit workload ok\n"
    let steps: UInt64 = 1_000_034
    let start = DispatchTime.now().uptimeNanoseconds
    let pressure = NGPressureEvents()
    let thermalStart = ngThermal()
    var peak: UInt64 = 0
    var plain = [UInt64](), accelerated = [UInt64]()
    let rounds = cache == nil ? 1 : 3
    for i in 0..<rounds {
        for enabled in (cache == nil ? [false] : [i == 1, i != 1]) {
            var session: OpaquePointer?
            guard ng_load_sample(&session, NG_P36, steps + 1) == NG_RUNNING, let guest = session else {
                return "P3.6 · FAIL · ELF load"
            }
            defer {
                ng_jit_attach(guest, nil)
                ng_free(guest)
            }
            if enabled { ng_jit_attach(guest, cache) }
            let begin = DispatchTime.now().uptimeNanoseconds
            var status = NG_RUNNING
            repeat {
                let thermal = ngThermal()
                if Task.isCancelled || (pressure.memoryWarnings ?? 0) > 0 ||
                    thermal == "serious" || thermal == "critical" ||
                    DispatchTime.now().uptimeNanoseconds - start > 15_000_000_000 {
                    ng_cancel(guest)
                    return "P3.6 · STOP · Cancelled, timeout or system pressure"
                }
                status = ng_run(guest, 16_384)
            } while status == NG_RUNNING
            let ns = DispatchTime.now().uptimeNanoseconds - begin
            peak = max(peak, NGMemorySample().processPeakBytes ?? 0)
            guard let r = ng_report(guest), status == NG_EXITED, r.pointee.exit_code == 42,
                  r.pointee.steps == steps, r.pointee.stderr_size == 0,
                  r.pointee.output_size == expected.utf8.count,
                  UnsafeBufferPointer(start: ng_output(r), count: expected.utf8.count)
                    .elementsEqual(expected.utf8) else {
                return "P3.6 · FAIL · Workload mismatch (status \(status.rawValue))"
            }
            if enabled { accelerated.append(ns) } else { plain.append(ns) }
        }
    }
    let median = plain.sorted()[rounds / 2]
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "host"
    let headline = "P3.6 · \(steps) steps · exit 42\nInterpreter · \(median) ns\n\(method)" +
        "\nBuild \(build) · page \(getpagesize()) B · thermal \(thermalStart) → \(ngThermal())" +
        (peak == 0 ? "" : "\nProcess peak \(peak / 1024) KiB")
    guard let cache else { return headline + "\nJIT unavailable · interpreter only" }
    let s = ng_jit_stats(cache)
    guard s.instructions + s.memory_instructions + s.branches + s.syscalls + s.fallback
            == steps * UInt64(rounds), s.vector_instructions <= s.instructions else {
        return "P3.6 · FAIL · Inconsistent instruction counts"
    }
    let info = "\nCompiled \(s.compiled) · hits \(s.hits) · rejected \(s.rejected)" +
        "\nNative \(s.instructions) · NEON \(s.vector_instructions)" +
        "\nMemory \(s.memory_instructions) · branches \(s.branches) · links \(s.links)" +
        "\nSVC \(s.syscalls) · interpreter fallback \(s.fallback)"
    guard s.instructions > 0, s.compiled > 0 else {
        return headline + "\nJIT unavailable · no native blocks executed" + info
    }
    guard s.rejected == 0, s.vector_instructions > 0, s.hits > 0 else {
        return headline + "\nPartial JIT coverage · timing comparison skipped" + info
    }
    let fast = accelerated.sorted()[rounds / 2]
    let ratio = String(format: "%.2f", Double(median) / Double(max(fast, 1)))
    return headline + "\nJIT · \(fast) ns · \(ratio)× (median of 3)" + info +
        "\nInterpreter ns \(plain)\nJIT ns \(accelerated)"
}

private func runLinuxArm64Sample(seconds: Int) -> String {
    let events = NGPressureEvents()
    var metrics = NGBaseline()
    let start = DispatchTime.now().uptimeNanoseconds
    func elapsed() -> UInt64 { DispatchTime.now().uptimeNanoseconds - start }
    func summary(_ status: String, steps: UInt64 = 0) -> String {
        "NativeGuest ARM64 · \(status)\nSteps \(steps) · \(elapsed() / 1_000) µs\nHost page \(getpagesize()) bytes"
    }

    let expected = "hello from linux-arm64\n"
    typealias Probe = (name: String, id: NGSample, status: NGStatus, code: Int32)
    let checks: [Probe] = [
        ("TLS", NG_TLS, NG_EXITED, 42),
        ("write RX", NG_WRITE_RX, NG_DATA_FAULT, -1),
        ("execute RW", NG_EXEC_RW, NG_FETCH_FAULT, -1),
        ("EFAULT", NG_BAD_PTR, NG_EXITED, 242),
        ("ENOSYS", NG_UNKNOWN, NG_EXITED, 218),
        ("step limit", NG_LOOP, NG_STEP_LIMIT, -1),
        ("P3 pipe + wait", NG_P3_IPC, NG_EXITED, 0),
        ("P3.5 IPC + mmap + futex", NG_P35_IO, NG_EXITED, 0)
    ]
    let hello: Probe = ("hello", NG_HELLO, NG_EXITED, 42)
    var steps: UInt64 = 0
    for probe in Array(repeating: hello, count: 20) + checks {
        var session: OpaquePointer?
        let begin = elapsed()
        let load = ng_load_sample(&session, probe.id, probe.id == NG_LOOP ? 64 : 4096)
        guard load == NG_RUNNING, let guest = session else {
            return summary("FAIL · \(probe.name) load \(load.rawValue)", steps: steps)
        }
        let loaded = elapsed()
        let live = NGMemorySample()
        var executionNS: UInt64 = 0
        let executionStart = elapsed()
        defer {
            let beforeFree = elapsed()
            ng_free(guest)
            let freeNS = elapsed() - beforeFree
            if probe.id == NG_HELLO {
                metrics.launches.append(.init(loadNS: loaded - begin, runNS: executionNS,
                                              freeNS: freeNS, live: live, after: NGMemorySample()))
            }
        }
        var status = load
        while status == NG_RUNNING {
            if Task.isCancelled || elapsed() >= 2_000_000_000 {
                ng_cancel(guest)
                return summary(Task.isCancelled ? "CANCELLED" : "TIMEOUT", steps: steps)
            }
            status = ng_run(guest, 16)
        }
        executionNS = elapsed() - executionStart
        guard let report = ng_report(guest) else { return summary("FAIL · no report") }
        steps += report.pointee.steps
        let code = report.pointee.exit_code
        let output: String
        switch probe.id {
        case NG_HELLO: output = expected
        case NG_P3_IPC: output = "p3 ipc ok\n"
        case NG_P35_IO: output = "p35: fd transfer, mapped file and timeout ok\n"
        default: output = ""
        }
        let matches = report.pointee.output_size == output.utf8.count &&
            UnsafeBufferPointer(start: ng_output(report), count: output.utf8.count).elementsEqual(output.utf8)
        guard status == probe.status, code == probe.code, matches, report.pointee.stderr_size == 0,
              probe.id != NG_UNKNOWN || report.pointee.last_unknown_syscall == 999 else {
            return summary("FAIL · \(probe.name) status \(status.rawValue)", steps: steps)
                + "\nPC 0x\(String(report.pointee.pc, radix: 16)) · Exit \(code) · Output match \(matches)"
        }
    }
    let diagnostics = summary("PASS", steps: steps) + "\n20/20 · Exit 42 · " + expected
        + checks.map { $0.name + " ✓" }.joined(separator: " · ")
    metrics.diagnosticSteps = steps
    if seconds > 0 {
        metrics.runLoad(seconds: seconds, events: events)
    }
    metrics.end = NGMemorySample()
    metrics.thermalEnd = ngThermal()
    metrics.memoryWarnings = events.memoryWarnings
    metrics.thermalChanges = events.thermalChanges
    return diagnostics + "\n" + metrics.report()
}

private final class NGPressureEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var warnings = 0
    private var changes = 0
    private var tokens: [NSObjectProtocol] = []

    var memoryWarnings: Int? {
        #if os(iOS)
        lock.lock()
        defer { lock.unlock() }
        return warnings
        #else
        return nil
        #endif
    }

    var thermalChanges: Int? {
        #if canImport(Darwin)
        lock.lock()
        defer { lock.unlock() }
        return changes
        #else
        return nil
        #endif
    }

    init() {
        #if canImport(Darwin)
        tokens.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            lock.lock()
            changes += 1
            lock.unlock()
        })
        #endif
        #if os(iOS)
        tokens.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            lock.lock()
            warnings += 1
            lock.unlock()
        })
        #endif
    }

    deinit {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }
}

private func ngThermal() -> String {
    #if canImport(Darwin)
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
    #else
    return "unavailable"
    #endif
}

private struct NGMemorySample: Encodable {
    var bytes: UInt64?
    var processPeakBytes: UInt64?

    init() {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            bytes = UInt64(info.phys_footprint)
            processPeakBytes = UInt64(info.ledger_phys_footprint_peak)
        }
        #elseif os(Windows)
        var counters = PROCESS_MEMORY_COUNTERS()
        let size = DWORD(MemoryLayout<PROCESS_MEMORY_COUNTERS>.size)
        counters.cb = size
        if K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, size) {
            bytes = UInt64(counters.WorkingSetSize)
            processPeakBytes = UInt64(counters.PeakWorkingSetSize)
        }
        #elseif os(Linux)
        for line in (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8))?.split(separator: "\n") ?? [] {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 3, let kib = UInt64(parts[1]) else { continue }
            if parts[0] == "VmRSS:" { bytes = kib * 1024 }
            if parts[0] == "VmHWM:" { processPeakBytes = kib * 1024 }
        }
        #endif
    }
}

private struct NGBaseline: Encodable {
    struct Launch: Encodable {
        let loadNS, runNS, freeNS: UInt64
        let live, after: NGMemorySample
        var totalNS: UInt64 { loadNS + runNS + freeNS }
    }
    struct LoadSample: Encodable {
        let elapsedNS, steps: UInt64
        let memory: NGMemorySample
        let thermal: String
    }
    let schema = 1
    let unixTime = Date().timeIntervalSince1970
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    let pageBytes = Int(getpagesize())
    let engine = "NativeGuest interpreter"
    #if os(iOS) && !targetEnvironment(simulator)
    let platform = "iOS device"
    #elseif targetEnvironment(simulator)
    let platform = "simulator"
    #else
    let platform = "host"
    #endif
    #if canImport(Darwin)
    let memoryMetric = "physical footprint"
    let hardware: String? = {
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        return withUnsafeBytes(of: info.machine) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }()
    #elseif os(Windows)
    let memoryMetric = "working set"
    #else
    let memoryMetric = "RSS"
    #endif
    let thermalStart = ngThermal()
    let start = NGMemorySample()
    var launches: [Launch] = []
    var diagnosticSteps: UInt64 = 0
    var requestedSeconds = 0
    var loadStatus = "skipped"
    var load: [LoadSample] = []
    var end: NGMemorySample?
    var thermalEnd = "unavailable"
    var memoryWarnings, thermalChanges: Int?

    mutating func runLoad(seconds: Int, events: NGPressureEvents) {
        requestedSeconds = seconds
        var session: OpaquePointer?
        guard ng_load_sample(&session, NG_LOOP, UInt64.max) == NG_RUNNING, let guest = session else {
            loadStatus = "failed to load"
            return
        }
        defer { ng_cancel(guest); ng_free(guest) }
        let startNS = DispatchTime.now().uptimeNanoseconds
        let second: UInt64 = 1_000_000_000
        var next: UInt64 = 0
        while true {
            let duration = DispatchTime.now().uptimeNanoseconds - startNS
            if duration >= next || Task.isCancelled {
                let thermal = ngThermal()
                load.append(.init(elapsedNS: duration, steps: ng_report(guest).pointee.steps,
                                  memory: NGMemorySample(), thermal: thermal))
                if Task.isCancelled { loadStatus = "cancelled"; return }
                if let warnings = events.memoryWarnings, warnings > 0 { loadStatus = "memory warning"; return }
                if thermal == "serious" || thermal == "critical" { loadStatus = "thermal stop"; return }
                if duration >= UInt64(seconds) * second { loadStatus = "completed"; return }
                next = (duration / second + 1) * second
            }
            guard ng_run(guest, 16_384) == NG_RUNNING else { loadStatus = "unexpected exit"; return }
        }
    }

    func report() -> String {
        let ns = launches.map(\.totalNS).sorted()
        guard !ns.isEmpty else { return "No launch samples" }
        let median = (ns[(ns.count - 1) / 2] + ns[ns.count / 2]) / 2
        let p95 = ns[(ns.count * 95 - 1) / 100]
        var text = "\(platform) · \(engine)\n\(ns.count) launches · median \(median) ns · p95 \(p95) ns"
        let samples = [start.bytes, end?.bytes] + launches.flatMap { [$0.live.bytes, $0.after.bytes] }
            + load.map { $0.memory.bytes }
        if let first = start.bytes, let last = end?.bytes, let peak = samples.compactMap({ $0 }).max() {
            text += "\n\(memoryMetric) KiB · \(first / 1024) → \(last / 1024) · sampled max \(peak / 1024)"
        }
        text += "\nThermal · \(thermalStart) → \(thermalEnd)"
        if let thermalChanges { text += " · \(thermalChanges) changes" }
        if let memoryWarnings { text += "\nMemory warnings · \(memoryWarnings)" }
        if requestedSeconds > 0 {
            text += "\nCPU loop · \(loadStatus)"
            if let point = load.last, point.elapsedNS >= 1_000_000 {
                let rate = Double(point.steps) * 1_000_000_000 / Double(point.elapsedNS)
                text += " · \(point.elapsedNS / 1_000_000) ms · \(Int(rate)) steps/s"
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return text + "\nJSON export failed" }
        return text + "\nNG_BASELINE_JSON " + String(decoding: data, as: UTF8.self)
    }
}
#endif
