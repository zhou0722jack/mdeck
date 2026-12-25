// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit

private struct AddressScanRange: Sendable {
    let base: UInt64
    let size: UInt64
    var label: String { String(format: "0x%llx – 0x%llx", base, base + size) }
    var capacity: String { String(format: "%.3f GiB", Double(size) / 1_073_741_824) }
}

private struct AddressScanProbe: Sendable {
    let range: AddressScanRange
    let status: Int32
}

private struct AddressScanResult: Sendable {
    let timestamp: Date
    let elapsed: TimeInterval
    let minimum: UInt64
    let maximum: UInt64
    let regions: Int
    let holes: [AddressScanRange]
    let probes: [AddressScanProbe]
    let errors: [String]

    static func capture() -> Self {
        let start = Date()
        var native = MadeiraAddressScan()
        madeira_address_scan(&native)
        defer { madeira_address_scan_free(&native) }
        let holes = (0..<native.range_count).map { index in
            let range = native.ranges![index]
            return AddressScanRange(base: range.base, size: range.size)
        }
        let probes = (0..<native.probe_count).map { index in
            let probe = native.probes![index]
            return AddressScanProbe(range: AddressScanRange(base: probe.base, size: probe.size),
                                    status: probe.status)
        }
        var errors: [String] = []
        if native.busy {
            errors.append(L("An address scan is already running."))
        } else if native.query_status != KERN_SUCCESS {
            errors.append(L("Address query failed; results are incomplete.") + " " + status(native.query_status))
        }
        if native.probe_status != KERN_SUCCESS {
            errors.append(L("Reservation checks stopped; results are incomplete.") + " " + status(native.probe_status))
        }
        if native.release_status != KERN_SUCCESS {
            let range = AddressScanRange(base: native.unreleased_base, size: native.unreleased_size)
            errors.append(L("A temporary reservation could not be released. Close Madeira fully to release it.")
                          + " " + range.label + " " + status(native.release_status))
        }
        return Self(timestamp: start, elapsed: Date().timeIntervalSince(start),
                    minimum: native.min_address, maximum: native.max_address,
                    regions: native.region_count, holes: holes, probes: probes, errors: errors)
    }

    static func status(_ code: Int32) -> String {
        "kr=\(code) (\(String(cString: mach_error_string(code))))"
    }

    var text: String {
        var lines = [L("Contiguous address space"), timestamp.formatted(date: .numeric, time: .standard),
                     String(format: "map=[0x%llx, 0x%llx) regions=%d elapsed=%.3fs",
                            minimum, maximum, regions, elapsed), L("Shows virtual address space in this Madeira process. Each aligned block is briefly reserved without committing pages, then released. Results may overlap and reflect different instants. Addresses show an exclusive end. Scan before and after starting Steam to compare.")]
        lines += errors
        lines.append(L("Unmapped gaps of at least 4 GiB"))
        lines += holes.map { "\($0.label) [end exclusive] \($0.capacity)" }
        for gib in [4, 8, 16] {
            let checked = probes.filter { $0.range.size == UInt64(gib) << 30 }
            let available = checked.filter { $0.status == KERN_SUCCESS }
            lines.append("\(gib) GiB aligned OK=\(available.count) tested=\(checked.count)")
            lines += checked.map { "\($0.range.label) [end exclusive] \(Self.status($0.status))" }
        }
        return lines.joined(separator: "\n")
    }
}

struct AddressSpaceScanLink: View {
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("Contiguous address space", systemImage: "memorychip")
        }
        .sheet(isPresented: $presented) {
            NavigationStack {
                AddressSpaceScanView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { presented = false }
                        }
                    }
            }
        }
    }
}

private struct AddressSpaceScanView: View {
    @State private var scanning = false
    @State private var result: AddressScanResult?

    var body: some View {
        Form {
            Section {
                Button(action: scan) {
                    HStack {
                        Text(scanning ? L("Scanning address space…") : L("Scan 4 / 8 / 16 GiB ranges"))
                        Spacer()
                        if scanning { ProgressView() }
                    }
                }
                .disabled(scanning)
            } footer: {
                Text("Shows virtual address space in this Madeira process. Each aligned block is briefly reserved without committing pages, then released. Results may overlap and reflect different instants. Addresses show an exclusive end. Scan before and after starting Steam to compare.")
            }
            if let result {
                Section("Scan result") {
                    Text(result.timestamp.formatted(date: .numeric, time: .standard))
                    Text(String(format: "0x%llx – 0x%llx", result.minimum, result.maximum))
                        .font(.caption.monospaced()).textSelection(.enabled)
                    ForEach(result.errors, id: \.self) { Text($0).foregroundStyle(.red) }
                    Button { UIPasteboard.general.string = result.text } label: {
                        Label("Copy result", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: result.text) { Label("Share result", systemImage: "square.and.arrow.up") }
                }
                ForEach([4, 8, 16], id: \.self) { gib in
                    let available = result.probes.filter { $0.range.size == UInt64(gib) << 30 && $0.status == KERN_SUCCESS }
                    Section(LF("%d GiB aligned ranges (%d)", gib, available.count)) {
                        if available.isEmpty { Text("No verified range found.").foregroundStyle(.secondary) }
                        ForEach(available.indices, id: \.self) { index in
                            Text(available[index].range.label).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
                Section("Unmapped gaps of at least 4 GiB") {
                    if result.holes.isEmpty { Text("No gap of at least 4 GiB found.").foregroundStyle(.secondary) }
                    ForEach(result.holes.indices, id: \.self) { index in
                        VStack(alignment: .leading) {
                            Text(result.holes[index].label).font(.caption.monospaced())
                            Text(result.holes[index].capacity).font(.caption).foregroundStyle(.secondary)
                        }.textSelection(.enabled)
                    }
                }
                let failed = result.probes.filter { $0.status != KERN_SUCCESS }
                if !failed.isEmpty {
                    Section(LF("Failed reservation checks (%d)", failed.count)) {
                        ForEach(failed.indices, id: \.self) { index in
                            let probe = failed[index]
                            VStack(alignment: .leading) {
                                Text(probe.range.label).font(.caption.monospaced())
                                Text("\(probe.range.capacity) · \(AddressScanResult.status(probe.status))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .navigationTitle("Contiguous address space")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func scan() {
        scanning = true
        result = nil
        Task {
            let captured = await Task.detached(priority: .utility) { AddressScanResult.capture() }.value
            result = captured
            scanning = false
            for line in captured.text.components(separatedBy: "\n") {
                LogStore.shared.log("[va-diagnostic] \(line)")
            }
        }
    }
}
