// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG
import Darwin
import Foundation
import SwiftUI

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
    @State private var worker: Task<String, Never>?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                if let worker {
                    ProgressView()
                    Button("Cancel", role: .cancel) { worker.cancel() }
                } else {
                    Button("Run ARM64 sample", action: run)
                }
            } footer: {
                Text("Runs 20 offline launches and 7 Linux ARM64 checks, including a parent–child pipe test. No JIT or downloads required.")
            }
            if let result {
                Section("NativeGuest") {
                    Text(verbatim: result).font(.callout.monospaced()).textSelection(.enabled)
                    ShareLink(item: result) { Label("Share result", systemImage: "square.and.arrow.up") }
                }
            }
        }
        .navigationTitle("Linux ARM64")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { worker?.cancel() }
    }

    private func run() {
        guard worker == nil else { return }
        result = nil
        let job = Task.detached(priority: .utility) { runLinuxArm64Sample() }
        worker = job
        Task {
            result = await job.value
            worker = nil
        }
    }
}

private func runLinuxArm64Sample() -> String {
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
        ("P3 pipe + wait", NG_P3_IPC, NG_EXITED, 0)
    ]
    let hello: Probe = ("hello", NG_HELLO, NG_EXITED, 42)
    var steps: UInt64 = 0
    for probe in Array(repeating: hello, count: 20) + checks {
        var session: OpaquePointer?
        let load = ng_load_sample(&session, probe.id, probe.id == NG_P3_IPC ? 1024 : 64)
        guard load == NG_RUNNING, let guest = session else {
            return summary("FAIL · \(probe.name) load \(load.rawValue)", steps: steps)
        }
        defer { ng_free(guest) }
        var status = load
        while status == NG_RUNNING {
            if Task.isCancelled || elapsed() >= 2_000_000_000 {
                ng_cancel(guest)
                return summary(Task.isCancelled ? "CANCELLED" : "TIMEOUT", steps: steps)
            }
            status = ng_run(guest, 16)
        }
        guard let report = ng_report(guest) else { return summary("FAIL · no report") }
        steps += report.pointee.steps
        let code = report.pointee.exit_code
        let output = probe.id == NG_HELLO ? expected : (probe.id == NG_P3_IPC ? "p3 ipc ok\n" : "")
        let matches = report.pointee.output_size == output.utf8.count &&
            UnsafeBufferPointer(start: ng_output(report), count: output.utf8.count).elementsEqual(output.utf8)
        guard status == probe.status, code == probe.code, matches,
              probe.id != NG_UNKNOWN || report.pointee.last_unknown_syscall == 999 else {
            return summary("FAIL · \(probe.name) status \(status.rawValue)", steps: steps)
                + "\nPC 0x\(String(report.pointee.pc, radix: 16)) · Exit \(code) · Output match \(matches)"
        }
    }
    return summary("PASS", steps: steps) + "\n20/20 · Exit 42 · " + expected
        + checks.map { $0.name + " ✓" }.joined(separator: " · ")
}
#endif
