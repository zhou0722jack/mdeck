// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Microsoft's Visual C++ runtime for games, taken out of Microsoft's own installers on the
// device (docs/LIBRARY.md). Setup and Settings offer it; nothing is bundled and no Windows
// session runs.
//
// Many games need the Visual C++ 2015-2022 runtime. The app downloads the two installers
// (x64 and x86) from their versioned Microsoft URLs, checks them against pinned sizes and
// SHA-256 sums, and reads the runtime DLLs straight out of them: each installer is a WiX Burn
// bundle whose attached cabinet holds the packages, and the packages' own cabinets hold the
// DLLs as `<name>.dll_amd64` / `<name>.dll_x86` entries (CabinetReader.c, MSZIP). Every DLL is
// checked (PE machine, a signature directory, the pinned version) and kept byte for byte as
// Microsoft shipped it, in Documents/vcruntime (x64; the folder WineProcessBridge already
// consults before the bundled set, so a user-supplied copy keeps winning) and
// Documents/vcruntime32 (x86). At every session start the bridge links them into system32 and
// syswow64 over Wine's builtins; the x64 exemptions (vcruntime140.dll and msvcp140.dll stay
// ARM64EC builtins for the SEH and C++ EH paths) stay in force. Nothing restarts.
// Switches: env.MADEIRA_VCREDIST = 0 hides the feature; env.MADEIRA_VCREDIST_X86 = 0 keeps
// 32-bit programs on Wine's builtins (the bridge). Log tag: [vcredist].

import Foundation
import SwiftUI
import CryptoKit
import Network
import UIKit
import UniformTypeIdentifiers

// MARK: - Pin

/// The installers, by the versioned URLs the aka.ms links redirect to and their SHA-256
/// sums. The hash in each URL is the file's SHA-256 as Microsoft publishes it. A new
/// runtime version is a new pin, not a moving link.
enum VCRedistPin {
    static let version = "14.44.35211.0"
    static let host = "download.visualstudio.microsoft.com"

    struct Package: Equatable, Sendable {
        let arch: String              // "x64" or "x86"
        let title: String
        let url: URL
        let sha256: String
        let bytes: Int64
        /// The suffix the installer's cabinets give this architecture's DLL entries.
        let entrySuffix: String
        var fileName: String { "VC_redist.\(arch).exe" }
    }

    static let x64 = Package(
        arch: "x64", title: "Visual C++ 2015-2022 x64",
        url: URL(string: "https://download.visualstudio.microsoft.com/download/pr/990c720a-46ce-4dc7-87b9-c2eb615d34b9/CC0FF0EB1DC3F5188AE6300FAEF32BF5BEEBA4BDD6E8E445A9184072096B713B/VC_redist.x64.exe")!,
        sha256: "cc0ff0eb1dc3f5188ae6300faef32bf5beeba4bdd6e8e445a9184072096b713b", bytes: 25_635_768, entrySuffix: ".dll_amd64")
    static let x86 = Package(
        arch: "x86", title: "Visual C++ 2015-2022 x86",
        url: URL(string: "https://download.visualstudio.microsoft.com/download/pr/990c720a-46ce-4dc7-87b9-c2eb615d34b9/0C09F2611660441084CE0DF425C51C11E147E6447963C3690F97E0B25C55ED64/VC_redist.x86.exe")!,
        sha256: "0c09f2611660441084ce0df425c51c11e147e6447963c3690f97e0b25c55ed64", bytes: 13_953_392, entrySuffix: ".dll_x86")
    static let packages = [x64, x86]
    static let totalBytes: Int64 = packages.reduce(0) { $0 + $1.bytes }
    static var totalMegabytes: Int { Int((Double(totalBytes) / 1_048_576).rounded()) }

    /// The runtime: the C++ runtime proper and MFC, the set tools/fetch-vcruntime.sh bundles.
    /// MFC's language DLLs and the managed mfcm140 are not taken.
    static let dllNames = ["concrt140.dll", "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll", "msvcp140_atomic_wait.dll",
                           "msvcp140_codecvt_ids.dll", "vcamp140.dll", "vccorlib140.dll", "vcomp140.dll", "vcruntime140.dll",
                           "vcruntime140_1.dll", "vcruntime140_threads.dll", "mfc140.dll", "mfc140u.dll"]
    /// Microsoft ships no vcruntime140_1.dll for x86 (it exists for x64 and ARM64 only).
    static func expectedNames(_ arch: String) -> [String] {
        arch == "x86" ? dllNames.filter { $0 != "vcruntime140_1.dll" } : dllNames
    }
}

// MARK: - PE facts, the cabinets, the folders

enum VCRedistError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Reading the installers and placing the DLLs. Pure functions over bytes and paths, so the
/// host checks can compile them (CabinetReader.c alongside).
enum VCRedistInstaller {
    /// Documents/vcruntime: the x64 folder the bridge already overlays (madeira-vcruntime-sources:
    /// Documents first, then the bundle). Documents/vcruntime32: the x86 folder it overlays into
    /// syswow64 (madeira_overlay_vcruntime32).
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "vcruntime32" : "vcruntime", isDirectory: true)
    }

    /// "14.44.35211.0" -> [14, 44, 35211, 0]; nil for anything else.
    static func versionParts(_ text: String) -> [Int]? {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("v") || value.hasPrefix("V") { value.removeFirst() }
        let parts = value.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.count <= 4, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.map { $0! }
    }
    /// Whether a version is at least the pinned one (fields missing count as 0).
    static func atLeastPinned(_ version: String, pin: String = VCRedistPin.version) -> Bool {
        guard let have = versionParts(version), let want = versionParts(pin) else { return false }
        for index in 0..<max(have.count, want.count) {
            let h = index < have.count ? have[index] : 0, w = index < want.count ? want[index] : 0
            if h != w { return h > w }
        }
        return true
    }

    /// What a DLL's bytes say: the PE machine (0x8664 x64, 0x14c x86), whether the optional
    /// header has a security (Authenticode) directory, and the file version from
    /// VS_FIXEDFILEINFO. nil when the bytes are not a PE image.
    struct PEFacts: Equatable { var machine: UInt16; var signed: Bool; var version: String }
    static func peFacts(_ data: Data) -> PEFacts? {
        func u16(_ at: Int) -> UInt16? { at + 2 <= data.count ? UInt16(data[data.startIndex + at]) | UInt16(data[data.startIndex + at + 1]) << 8 : nil }
        func u32(_ at: Int) -> UInt32? {
            guard at + 4 <= data.count else { return nil }
            var v: UInt32 = 0
            for i in 0..<4 { v |= UInt32(data[data.startIndex + at + i]) << (8 * UInt32(i)) }
            return v
        }
        guard data.count > 0x40, data[data.startIndex] == 0x4D, data[data.startIndex + 1] == 0x5A,
              let pe = u32(0x3c).map(Int.init), u32(pe) == 0x4550, let machine = u16(pe + 4), let magic = u16(pe + 24) else { return nil }
        let directories = pe + 24 + (magic == 0x20b ? 112 : 96)
        let securitySize = u32(directories + 4 * 8 + 4) ?? 0
        // VS_FIXEDFILEINFO: signature 0xFEEF04BD, then strucVersion, dwFileVersionMS, dwFileVersionLS.
        let signature: [UInt8] = [0xBD, 0x04, 0xEF, 0xFE]
        var version = ""
        if let range = data.range(of: Data(signature)) {
            let at = data.distance(from: data.startIndex, to: range.lowerBound)
            if let ms = u32(at + 8), let ls = u32(at + 12) {
                version = "\(ms >> 16).\(ms & 0xffff).\(ls >> 16).\(ls & 0xffff)"
            }
        }
        return PEFacts(machine: machine, signed: securitySize > 0, version: version)
    }

    /// The DLL a cabinet entry stands for ("msvcp140.dll_amd64" -> "msvcp140.dll") when it is
    /// one of the wanted names of this architecture; nil otherwise.
    static func dllName(entry: String, package: VCRedistPin.Package) -> String? {
        let lower = entry.lowercased()
        guard lower.hasSuffix(package.entrySuffix.lowercased()) else { return nil }
        let name = String(lower.dropLast(package.entrySuffix.count - ".dll".count))
        return VCRedistPin.expectedNames(package.arch).contains(name) ? name : nil
    }

    /// Checks one DLL from the installer against its name and architecture.
    static func check(_ data: Data, name: String, package: VCRedistPin.Package) throws {
        guard let facts = peFacts(data) else { throw VCRedistError.message(LF("%@ in the installer is not a Windows DLL.", String(describing: (name)))) }
        let machine: UInt16 = package.arch == "x86" ? 0x14c : 0x8664
        guard facts.machine == machine else { throw VCRedistError.message(LF("%@ in the installer is for another architecture.", String(describing: (name)))) }
        guard facts.signed else { throw VCRedistError.message(LF("%@ in the installer carries no signature.", String(describing: (name)))) }
        guard atLeastPinned(facts.version) else { throw VCRedistError.message(LF("%@ in the installer is version %@, older than the pinned %@.", String(describing: (name)), String(describing: (facts.version)), String(describing: (VCRedistPin.version)))) }
    }

    /// The installer's DLLs for one architecture: every cabinet in the file is opened, every
    /// payload of it that is itself a cabinet is opened, and the wanted entries are taken (the
    /// first copy of each). Throws unless every expected name was found and passed `check`.
    static func extract(installer: URL, package: VCRedistPin.Package, progress: (Double) -> Void = { _ in }) throws -> [String: Data] {
        let exe = try Data(contentsOf: installer, options: .alwaysMapped)
        guard exe.count > 0x40, exe[exe.startIndex] == 0x4D, exe[exe.startIndex + 1] == 0x5A else {
            throw VCRedistError.message(LF("%@ is not a Windows program.", String(describing: (package.fileName))))
        }
        var found: [String: Data] = [:]
        let wanted = Set(VCRedistPin.expectedNames(package.arch))
        try exe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let marker = Data("MSCF".utf8)
            var from = 0
            while found.count < wanted.count, from < raw.count {
                guard let hit = exe.range(of: marker, in: exe.startIndex.advanced(by: from)..<exe.endIndex) else { break }
                let at = exe.distance(from: exe.startIndex, to: hit.lowerBound)
                var handle: OpaquePointer?
                guard madeira_cab_open(base + at, raw.count - at, &handle) == Int32(MADEIRA_CAB_OK), let outer = handle else {
                    from = at + 1           // "MSCF" inside some other data
                    continue
                }
                defer { madeira_cab_close(outer) }
                let length = Int(madeira_cab_length(outer))
                for index in 0..<madeira_cab_file_count(outer) where found.count < wanted.count {
                    let size = Int(madeira_cab_file_size(outer, index))
                    guard size >= 36, size <= 256 << 20 else { continue }
                    var payload = Data(count: size)
                    let rc = payload.withUnsafeMutableBytes { madeira_cab_extract(outer, index, $0.baseAddress, $0.count) }
                    guard rc == Int32(MADEIRA_CAB_OK) else {
                        throw VCRedistError.message(LF("%@ is damaged (%@).", String(describing: (package.fileName)), String(describing: (String(cString: madeira_cab_strerror(rc))))))
                    }
                    guard payload.starts(with: marker) else { continue }
                    try payload.withUnsafeBytes { (inner: UnsafeRawBufferPointer) in
                        var innerHandle: OpaquePointer?
                        guard madeira_cab_open(inner.baseAddress, inner.count, &innerHandle) == Int32(MADEIRA_CAB_OK), let cab = innerHandle else { return }
                        defer { madeira_cab_close(cab) }
                        for entry in 0..<madeira_cab_file_count(cab) {
                            guard let stored = madeira_cab_file_name(cab, entry),
                                  let name = dllName(entry: String(cString: stored), package: package), found[name] == nil else { continue }
                            let bytes = Int(madeira_cab_file_size(cab, entry))
                            guard bytes > 0, bytes <= 64 << 20 else { throw VCRedistError.message(LF("%@ in the installer has an impossible size.", String(describing: (name)))) }
                            var dll = Data(count: bytes)
                            let rc = dll.withUnsafeMutableBytes { madeira_cab_extract(cab, entry, $0.baseAddress, $0.count) }
                            guard rc == Int32(MADEIRA_CAB_OK) else {
                                throw VCRedistError.message(LF("%@ could not be unpacked (%@).", String(describing: (name)), String(describing: (String(cString: madeira_cab_strerror(rc))))))
                            }
                            try check(dll, name: name, package: package)
                            found[name] = dll
                            progress(Double(found.count) / Double(wanted.count))
                        }
                    }
                }
                from = at + max(length, 1)
            }
        }
        let missing = wanted.subtracting(found.keys).sorted()
        guard missing.isEmpty else {
            throw VCRedistError.message(LF("%@ did not hold %@. Microsoft may have changed the installer; this build pins %@.", String(describing: (package.fileName)), String(describing: (missing.joined(separator: ", "))), String(describing: (VCRedistPin.version))))
        }
        return found
    }

    /// Writes the DLLs into a staging folder next to `folder`, then swaps it into place: the
    /// old folder steps aside, the new one moves in, the old one goes. The folder is kept out
    /// of backups.
    static func install(_ files: [String: Data], into folder: URL) throws {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(folder.lastPathComponent + ".new", isDirectory: true)
        let retired = parent.appendingPathComponent(folder.lastPathComponent + ".old", isDirectory: true)
        try? fm.removeItem(at: staging)
        try? fm.removeItem(at: retired)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for (name, data) in files { try data.write(to: staging.appendingPathComponent(name), options: .atomic) }
        #if canImport(Darwin)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var marked = staging; try? marked.setResourceValues(values)
        #endif
        let had = fm.fileExists(atPath: folder.path)
        if had { try fm.moveItem(at: folder, to: retired) }
        do {
            try fm.moveItem(at: staging, to: folder)
        } catch {
            if had { try? fm.moveItem(at: retired, to: folder) }   // put the old folder back
            throw error
        }
        try? fm.removeItem(at: retired)
    }

    /// The version installed in a folder: every expected name present as a regular PE file of
    /// the architecture, all of one version; nil otherwise (missing files, a mix, no folder).
    static func installedVersion(in folder: URL, package: VCRedistPin.Package) -> String? {
        var versions = Set<String>()
        for name in VCRedistPin.expectedNames(package.arch) {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name), options: .alwaysMapped),
                  let facts = peFacts(data), facts.machine == (package.arch == "x86" ? 0x14c : 0x8664), !facts.version.isEmpty else { return nil }
            versions.insert(facts.version)
        }
        return versions.count == 1 ? versions.first : nil
    }
}

// MARK: - Model

/// Setup's page and Settings › Visual C++ runtimes: download, unpack, check, place, report.
/// One install at a time, and none while a session runs (the bridge links the files at
/// session start; a running game may have them open).
@MainActor final class VCRedistModel: ObservableObject {
    static let shared = VCRedistModel()

    enum Phase: Equatable {
        case idle
        case downloading(Double)          // fraction of all bytes
        case installing(Double)           // fraction of the DLLs taken out and checked
    }

    @Published private(set) var phase: Phase = .idle
    /// Architecture -> installed version (VCRedistInstaller.installedVersion).
    @Published private(set) var installed: [String: String] = [:]
    @Published var error: String?

    /// `env.MADEIRA_VCREDIST = 0` (madeira.cfg or the environment) leaves the Visual C++ runtime
    /// installer out of setup and Settings. On by default.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_VCREDIST") }
    static let packages = VCRedistPin.packages

    /// The running download's progress observation (kept while it runs).
    private var observations: [NSKeyValueObservation] = []

    private init() {}

    var busy: Bool { phase != .idle }
    /// Every architecture's folder holds the whole set, at the pinned version or newer.
    var complete: Bool { Self.packages.allSatisfy { installed[$0.arch].map { VCRedistInstaller.atLeastPinned($0) } ?? false } }
    var status: String {
        switch phase {
        case .downloading(let f): return LF("Downloading… %@%%", String(describing: (Int((f * 100).rounded()))))
        case .installing(let f): return LF("Unpacking and checking… %@%%", String(describing: (Int((f * 100).rounded()))))
        case .idle:
            if complete {
                let versions = Set(installed.values)
                return L("Installed") + (versions.count == 1 ? " (\(versions.first!))" : "")
            }
            if installed.isEmpty { return L("Not installed") }
            return L("Installed for ") + installed.keys.sorted().joined(separator: ", ") + " only"
        }
    }

    private func log(_ line: String) { LogStore.shared.log("[vcredist] " + line) }

    func refresh() {
        var result: [String: String] = [:]
        for package in Self.packages {
            if let version = VCRedistInstaller.installedVersion(in: VCRedistInstaller.folder(package.arch), package: package) {
                result[package.arch] = version
            }
        }
        installed = result
    }

    /// Download both installers, take the DLLs out, check them, put them in place. Refused
    /// while a session runs.
    func install() {
        guard !busy else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil else {
            error = L("A session is running. Try again when it has ended."); return
        }
        error = nil
        phase = .downloading(0)
        log("install: \(Self.packages.map(\.title).joined(separator: ", ")) \(VCRedistPin.version), \(VCRedistPin.totalMegabytes) MB from Microsoft")
        Task { [weak self] in
            guard let self else { return }
            do {
                var downloaded: [(VCRedistPin.Package, URL)] = []
                var done: Int64 = 0
                for package in Self.packages {
                    let base = done
                    let file = try await self.download(package) { received in
                        self.phase = .downloading(Double(base + received) / Double(VCRedistPin.totalBytes))
                    }
                    downloaded.append((package, file))
                    done += package.bytes
                }
                self.phase = .installing(0)
                var placed: [String: Int] = [:]
                let count = Double(downloaded.count)
                for (offset, (package, file)) in downloaded.enumerated() {
                    let part = Double(offset) / count
                    let files = try await Task.detached(priority: .userInitiated) {
                        try VCRedistInstaller.extract(installer: file, package: package) { fraction in
                            Task { @MainActor in self.phase = .installing(part + fraction / count) }
                        }
                    }.value
                    guard RuntimeInstall.idle else { throw VCRedistError.message(RuntimeInstall.sessionError) }
                    try VCRedistInstaller.install(files, into: VCRedistInstaller.folder(package.arch))
                    placed[package.arch] = files.count
                    self.log("\(package.title): \(files.count) DLLs placed in \(VCRedistInstaller.folder(package.arch).lastPathComponent)")
                    try? FileManager.default.removeItem(at: file)
                }
                self.refresh()
                if self.complete {
                    self.phase = .idle
                    self.log("installed: \(self.installed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")); the next session links them")
                } else {
                    self.fail(L("The DLLs were placed, but reading them back failed. Export the log."))
                }
            } catch {
                self.fail(error.localizedDescription)
            }
        }
    }

    /// One installer, to the temporary folder: checked by size and SHA-256.
    private func download(_ package: VCRedistPin.Package, progress: @escaping @MainActor (Int64) -> Void) async throws -> URL {
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + package.fileName)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: kept.path), (attrs[.size] as? Int64) == package.bytes,
           (try? WineMonoInstaller.sha256(of: kept)) == package.sha256 {
            log("\(package.fileName): already downloaded and verified")
            return kept
        }
        let temp: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: package.url) { temp, response, failure in
                if let failure { continuation.resume(throwing: failure); return }
                guard let temp, let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: VCRedistError.message(L("No response from Microsoft's download server."))); return
                }
                guard http.statusCode == 200 else {
                    continuation.resume(throwing: VCRedistError.message(LF("Microsoft's download server answered %@ for %@.", String(describing: (http.statusCode)), String(describing: (package.fileName))))); return
                }
                guard response?.url?.host == VCRedistPin.host, response?.url?.scheme == "https" else {
                    continuation.resume(throwing: VCRedistError.message(LF("%@ was served from an unexpected address.", String(describing: (package.fileName))))); return
                }
                // The temporary file is removed when this closure returns: keep it.
                try? FileManager.default.removeItem(at: kept)
                do { try FileManager.default.moveItem(at: temp, to: kept); continuation.resume(returning: kept) }
                catch { continuation.resume(throwing: error) }
            }
            observations.append(task.observe(\.countOfBytesReceived) { task, _ in
                let received = task.countOfBytesReceived
                Task { @MainActor in progress(min(received, package.bytes)) }
            })
            task.resume()
        }
        observations.removeAll()
        let attrs = try FileManager.default.attributesOfItem(atPath: temp.path)
        guard (attrs[.size] as? Int64) == package.bytes else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message(LF("%@ has an unexpected size (%@ bytes). Microsoft may have published a new version; this build pins %@.", String(describing: (package.fileName)), String(describing: (attrs[.size] ?? 0)), String(describing: (VCRedistPin.version))))
        }
        guard try WineMonoInstaller.sha256(of: temp) == package.sha256 else {
            try? FileManager.default.removeItem(at: temp)
            throw VCRedistError.message(LF("%@ does not match its pinned SHA-256. Nothing was installed.", String(describing: (package.fileName))))
        }
        log("\(package.fileName): \(package.bytes) bytes, SHA-256 verified")
        return temp
    }

    /// Removes both folders. The next session links Wine's builtins (and the bundled set) again.
    func remove() {
        guard !busy, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        for package in Self.packages { try? FileManager.default.removeItem(at: VCRedistInstaller.folder(package.arch)) }
        refresh()
        error = nil
        RuntimesAuto.noteRemoved(.visualCpp)
        log("removed")
    }

    private func fail(_ message: String) {
        phase = .idle
        error = message
        log("failed: " + message)
    }
}

// MARK: - Settings › Visual C++ runtimes

struct VCRedistSettingsSection: View {
    @ObservedObject private var redist = VCRedistModel.shared
    @State private var confirmRemove = false

    var body: some View {
        Section {
            LabeledContent("Visual C++ 2015-2022", value: redist.status)
            if case .downloading(let f) = redist.phase { ProgressView(value: f) }
            if case .installing(let f) = redist.phase { ProgressView(value: f) }
            if let error = redist.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if !redist.busy {
                Button { redist.install() } label: {
                    Label(redist.complete ? L("Install again") : (redist.error == nil ? L("Download and install") : L("Try again")),
                          systemImage: "arrow.down.circle")
                }
                if !redist.installed.isEmpty {
                    Button("Remove the runtime", role: .destructive) { confirmRemove = true }
                }
            }
        } header: {
            Text("Visual C++ runtimes")
        } footer: {
            Text(LF("Many Windows games need Microsoft's Visual C++ 2015-2022 runtime. Madeira downloads Microsoft's installers (about %@ MB, version %@) and takes the runtime DLLs out of them on this device, as Microsoft shipped them, for 64-bit and 32-bit games. No Windows session runs and nothing restarts: the next game start uses them. Microsoft's licence terms for the redistributable apply to the files.", String(describing: (VCRedistPin.totalMegabytes)), String(describing: (VCRedistPin.version))))
        }
        .confirmationDialog("Remove the Visual C++ runtime?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { redist.remove() }
        } message: {
            Text("Games go back to Wine's own C++ runtime (and the copy bundled with this build, if any) at their next start.")
        }
        .onAppear { redist.refresh() }
    }
}

// MARK: - Optional runtimes (Madeira 0.2.216)

@MainActor enum RuntimeInstall {
    static var idle: Bool {
        wine_process_is_running() == 0 && wineserver_is_running() == 0 && LibraryModel.shared.current == nil
    }
    static var sessionError: String { L("A session is running. Try again when it has ended.") }

    // Commit a checked tree only while idle. Keep the previous runtime if the final move fails.
    static func replace(_ staging: URL, at runtime: URL) throws {
        guard idle else { throw VCRedistError.message(sessionError) }
        let fm = FileManager.default
        let parent = runtime.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let retired = parent.appendingPathComponent(UUID().uuidString)
        let had = fm.fileExists(atPath: runtime.path)
        if had { try fm.moveItem(at: runtime, to: retired) }
        do { try fm.moveItem(at: staging, to: runtime) }
        catch {
            if had { try? fm.moveItem(at: retired, to: runtime) }
            throw error
        }
        if had { try? fm.removeItem(at: retired) }
    }
}

// Each request has its own temporary file. XAudio2 and DirectX can be fetched concurrently.
private enum RuntimeDownload {
    static func checked(_ url: URL, bytes: Int64, sha256: String) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: url)
        do {
            guard response.url?.scheme == "https", (response as? HTTPURLResponse)?.statusCode == 200,
                  try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 == bytes,
                  try WineMonoInstaller.sha256(of: file) == sha256 else {
                throw VCRedistError.message(LF("%@ does not match its pinned SHA-256. Nothing was installed.", url.lastPathComponent))
            }
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

enum XAudio2Pin {
    static let url = URL(string: "https://download.microsoft.com/download/8/4/A/84A35BF1-DAFE-4AE8-82AF-AD2AE20B6B14/directx_Jun2010_redist.exe")!
    static let fileName = "directx_Jun2010_redist.exe"
    static let sha256 = "053f76dcbb28802e23341b6a787e3b0791c0fa5c8d4d011b1044172dbf89c73b"
    static let bytes: Int64 = 100_275_120
    static var megabytes: Int { Int((Double(bytes) / 1_048_576).rounded()) }
    static let required = "xaudio2_7.dll"
    static let companions = ["xapofx1_5.dll"]
    /// The package carries every DirectX release back to 2007; this is the newest XAudio cabinet pair (2.7, 9.29.1962.0).
    static let cabinets = ["x64": "jun2010_xaudio_x64.cab", "x86": "jun2010_xaudio_x86.cab"]
    static var names: [String] { [required] + companions }
}

enum XAudio2Installer {
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "xaudio2-32" : "xaudio2", isDirectory: true)
    }

    /// Which architecture a cabinet of the package belongs to ("Jun2010_XAudio_x64.cab" -> "x64");
    /// nil for every other cabinet (the package holds the XAudio cabinets of every release).
    static func arch(ofCabinet name: String) -> String? {
        let lower = name.lowercased()
        return XAudio2Pin.cabinets.first { $0.value == lower }?.key
    }

    /// Checks one DLL against its name and architecture (PE machine, a signature directory).
    static func check(_ data: Data, name: String, arch: String) throws {
        guard let facts = VCRedistInstaller.peFacts(data) else { throw VCRedistError.message(LF("%@ in the installer is not a Windows DLL.", name)) }
        guard facts.machine == (arch == "x86" ? 0x14c : 0x8664) else { throw VCRedistError.message(LF("%@ in the installer is for another architecture.", name)) }
        guard facts.signed else { throw VCRedistError.message(LF("%@ in the installer carries no signature.", name)) }
    }

    /// Whether a folder holds xaudio2_7.dll as a PE file of the architecture.
    static func installed(_ arch: String) -> Bool {
        guard let data = try? Data(contentsOf: folder(arch).appendingPathComponent(XAudio2Pin.required), options: .alwaysMapped),
              let facts = VCRedistInstaller.peFacts(data) else { return false }
        return facts.machine == (arch == "x86" ? 0x14c : 0x8664)
    }
}

enum DXNativesPin {
    /// The newest DLL of each family (June 2010), about 10 MB for both architectures.
    static let defaults = ["d3dx9_43", "d3dx10_43", "d3dx11_43", "d3dcompiler_43"]
    static let required = "d3dx9_43.dll"
    static let families = ["d3dx9_", "d3dx10_", "d3dx11_", "d3dcompiler_"]

    /// `defaults` plus the names in env.MADEIRA_DX_NATIVES_SET (madeira.cfg), e.g. "d3dx9_36,d3dx9_42": the
    /// package also holds every older release. A name outside the four families is dropped.
    static func bases(extra: String?) -> [String] {
        var out = defaults
        for raw in (extra ?? "").split(whereSeparator: { ",; ".contains($0) }) {
            var name = raw.lowercased()
            if name.hasSuffix(".dll") { name.removeLast(4) }
            guard families.contains(where: { name.hasPrefix($0) && Int(name.dropFirst($0.count)) != nil }),
                  !out.contains(name) else { continue }
            out.append(name)
        }
        return out
    }
}

enum DXNativesInstaller {
    static func folder(_ arch: String) -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(arch == "x86" ? "dxnative-32" : "dxnative", isDirectory: true)
    }

    /// The architecture and DLL base name a cabinet of the package holds ("Jun2010_d3dx9_43_x64.cab" ->
    /// ("x64", "d3dx9_43")); nil for a cabinet that is not one of the wanted ones.
    static func wanted(cabinet name: String, bases: [String]) -> (arch: String, base: String)? {
        let lower = name.lowercased()
        guard lower.hasSuffix(".cab") else { return nil }
        let stem = lower.dropLast(4)
        for arch in ["x64", "x86"] where stem.hasSuffix("_" + arch) {
            let body = stem.dropLast(arch.count + 1)
            if let base = bases.first(where: { body.hasSuffix("_" + $0) }) { return (arch, base) }
        }
        return nil
    }

    /// Require both architectures and the full default set before writing either folder.
    static func extract(installer: URL, bases: [String], audio: Bool) throws -> [String: [String: Data]] {
        let exe = try Data(contentsOf: installer, options: .alwaysMapped)
        guard exe.count > 0x40, exe[exe.startIndex] == 0x4D, exe[exe.startIndex + 1] == 0x5A else {
            throw VCRedistError.message(LF("%@ is not a Windows program.", XAudio2Pin.fileName))
        }
        var found: [String: [String: Data]] = ["x64": [:], "x86": [:]]
        let required = audio ? XAudio2Pin.names : DXNativesPin.defaults.map { $0 + ".dll" }
        func complete() -> Bool { found.values.allSatisfy { $0.count >= (audio ? required.count : bases.count) } }
        try exe.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let marker = Data("MSCF".utf8)
            var from = 0
            while !complete(), from < raw.count {
                guard let hit = exe.range(of: marker, in: exe.startIndex.advanced(by: from)..<exe.endIndex) else { break }
                let at = exe.distance(from: exe.startIndex, to: hit.lowerBound)
                var handle: OpaquePointer?
                guard madeira_cab_open(base + at, raw.count - at, &handle) == Int32(MADEIRA_CAB_OK), let outer = handle else {
                    from = at + 1
                    continue
                }
                defer { madeira_cab_close(outer) }
                let length = Int(madeira_cab_length(outer))
                for index in 0..<madeira_cab_file_count(outer) where !complete() {
                    guard let outerName = madeira_cab_file_name(outer, index) else { continue }
                    let cabinet = String(cString: outerName)
                    let arch: String, names: [String]
                    if audio, let match = XAudio2Installer.arch(ofCabinet: cabinet) {
                        arch = match
                        names = XAudio2Pin.names
                    } else if !audio, let match = wanted(cabinet: cabinet, bases: bases) {
                        arch = match.arch
                        names = [match.base + ".dll"]
                    } else { continue }
                    let size = Int(madeira_cab_file_size(outer, index))
                    guard size >= 36, size <= 64 << 20 else { continue }
                    var payload = Data(count: size)
                    let rc = payload.withUnsafeMutableBytes { madeira_cab_extract(outer, index, $0.baseAddress, $0.count) }
                    guard rc == Int32(MADEIRA_CAB_OK) else {
                        throw VCRedistError.message(LF("%@ is damaged (%@).", XAudio2Pin.fileName, String(cString: madeira_cab_strerror(rc))))
                    }
                    guard payload.starts(with: marker) else { continue }
                    try payload.withUnsafeBytes { (inner: UnsafeRawBufferPointer) in
                        var innerHandle: OpaquePointer?
                        guard madeira_cab_open(inner.baseAddress, inner.count, &innerHandle) == Int32(MADEIRA_CAB_OK), let cab = innerHandle else { return }
                        defer { madeira_cab_close(cab) }
                        for entry in 0..<madeira_cab_file_count(cab) {
                            guard let stored = madeira_cab_file_name(cab, entry) else { continue }
                            let dllName = String(cString: stored).lowercased()
                            guard names.contains(dllName), found[arch]?[dllName] == nil else { continue }
                            let bytes = Int(madeira_cab_file_size(cab, entry))
                            guard bytes > 0, bytes <= 16 << 20 else { throw VCRedistError.message(LF("%@ in the installer has an impossible size.", dllName)) }
                            var dll = Data(count: bytes)
                            let rc = dll.withUnsafeMutableBytes { madeira_cab_extract(cab, entry, $0.baseAddress, $0.count) }
                            guard rc == Int32(MADEIRA_CAB_OK) else {
                                throw VCRedistError.message(LF("%@ could not be unpacked (%@).", dllName, String(cString: madeira_cab_strerror(rc))))
                            }
                            try XAudio2Installer.check(dll, name: dllName, arch: arch)   // PE machine + a signature directory
                            found[arch]?[dllName] = dll
                        }
                    }
                }
                from = at + max(length, 1)
            }
        }
        for arch in ["x64", "x86"] {
            for name in required where found[arch]?[name] == nil {
                throw VCRedistError.message(LF("Missing %@ (%@).", name, arch))
            }
        }
        return found
    }

    /// The DLL names a folder holds as PE files of its architecture.
    static func installedNames(_ arch: String) -> [String] {
        let dir = folder(arch)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.lowercased().hasSuffix(".dll") }.filter {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent($0), options: .alwaysMapped),
                  let facts = VCRedistInstaller.peFacts(data) else { return false }
            return facts.machine == (arch == "x86" ? 0x14c : 0x8664)
        }.sorted()
    }
}

enum DotNet10Pin {
    static let version = "10.0.9"
    static let host = "builds.dotnet.microsoft.com"
    struct Package: Sendable {
        let title: String, url: URL, sha512: String, bytes: Int64
        var fileName: String { url.lastPathComponent }
    }
    static let runtime = Package(
        title: ".NET Runtime 10.0.9 x64",
        url: URL(string: "https://builds.dotnet.microsoft.com/dotnet/Runtime/10.0.9/dotnet-runtime-10.0.9-win-x64.zip")!,
        sha512: "f690e9d14a93f38482cc5d3fd825efa9b422385f907587cbe3b53f5265f8a116e97a5ef0d906b8a905b5e164b20874468f461a437a9fcd9554073d36174be70f",
        bytes: 36_831_955)
    static let desktop = Package(
        title: ".NET Windows Desktop Runtime 10.0.9 x64",
        url: URL(string: "https://builds.dotnet.microsoft.com/dotnet/WindowsDesktop/10.0.9/windowsdesktop-runtime-10.0.9-win-x64.zip")!,
        sha512: "d87a22592f9bd231721dfff5ea01d45d9da67ace9caf690c5b3c6be0d66bdb86034bada364b36ec74f0abcd6b308856bff3736e6ba6c770fdfa2fde46bf042bb",
        bytes: 39_132_437)
    static let packages = [runtime, desktop]
    static var totalMegabytes: Int { Int((Double(packages.reduce(0) { $0 + $1.bytes }) / 1_048_576).rounded()) }
}

enum PhysXPin {
    struct Package: Sendable {
        let id: String          // the result file's name (GOGSetup.resultPath)
        let name: String
        let fileName: String
        let url: URL
        let sha256: String
        let bytes: Int64
        let arguments: String   // silent install
        let switchName: String  // the game's config line that asks for it
        var isPackage: Bool { fileName.lowercased().hasSuffix(".msi") }
    }
    /// NVIDIA PhysX System Software 9.21.0713 (2021): a 7-Zip self-extractor that runs NVIDIA's setup.exe.
    static let system = Package(
        id: "madeira-physx-system", name: "NVIDIA PhysX System Software 9.21.0713",
        fileName: "PhysX_9.21.0713_SystemSoftware.exe",
        url: URL(string: "https://us.download.nvidia.com/Windows/9.21.0713/PhysX_9.21.0713_SystemSoftware.exe")!,
        sha256: "26d62c5c347c15cb27c3be92bf10706113511b48b28aecc09f61ee58b3b62778", bytes: 27_152_680,
        arguments: "/s", switchName: "env.MADEIRA_PHYSX")
    /// NVIDIA PhysX Legacy System Software 9.13.0604 (2013): a Windows Installer package.
    static let legacy = Package(
        id: "madeira-physx-legacy", name: "NVIDIA PhysX Legacy System Software 9.13.0604",
        fileName: "PhysX-9.13.0604-SystemSoftware-Legacy.msi",
        url: URL(string: "https://us.download.nvidia.com/Windows/9.13.0604/PhysX-9.13.0604-SystemSoftware-Legacy.msi")!,
        sha256: "2b78df4a9004f5c4220d62c363709e5ac5e2e58df9f2284df0254cbfa4970d91", bytes: 20_154_368,
        arguments: "/qn", switchName: "env.MADEIRA_PHYSX_LEGACY")
    static let all = [system, legacy]

    /// A Files import can be renamed. Only the two known size and digest pairs
    /// identify a package. Never let a document choose the destination name.
    static func identify(bytes: Int64, sha256: String) -> Package? {
        all.first { $0.bytes == bytes && $0.sha256 == sha256 }
    }
    static var megabytes: Int { Int((all.reduce(Int64(0)) { $0 + $1.bytes } + 500_000) / 1_000_000) }
}

enum PhysXInstaller {
    /// Where the two installers are kept on the device.
    static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("physx", isDirectory: true)
    }
    /// Where a session sees them: C:\madeira-games\physx.
    static let windowsFolder = "C:\\madeira-games\\physx"

    static func keptURL(_ package: PhysXPin.Package) -> URL { folder.appendingPathComponent(package.fileName) }

    /// The kept file has the pinned size (its SHA-256 was checked when it was downloaded).
    static func kept(_ package: PhysXPin.Package) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: keptURL(package).path)
        return attrs?[.type] as? FileAttributeType == .typeRegular && (attrs?[.size] as? Int64) == package.bytes
    }

    /// "1" and nothing else asks for a package (the game's own config text, GameProfile.text).
    static func wanted(gameConfig: String) -> [PhysXPin.Package] {
        let own = GameProfile.parse(gameConfig)
        return PhysXPin.all.filter { own[$0.switchName]?.trimmingCharacters(in: .whitespaces) == "1" }
    }

    /// The batch lines that install what the game's config asks for and this prefix does not have yet, or nil.
    /// The lines are GOGSetup's, with their labels renamed so a GOG game's own lines can stand beside them.
    /// `log` gets one line for each thing left out, so a missing download is said, not silent.
    static func setupBatch(gameConfig: String, drive: URL, hasMsiexec: Bool, log: (String) -> Void) -> String? {
        let asked = wanted(gameConfig: gameConfig)
        guard !asked.isEmpty else { return nil }
        var programs: [GOGSetupProgram] = []
        for package in asked {
            guard GOGSetup.state(package.id, drive: drive) == .pending else { continue }   // done, or failed once: not again
            guard kept(package), (try? WineMonoInstaller.sha256(of: keptURL(package))) == package.sha256 else {
                log("\(package.switchName) requested but \(package.fileName) is missing or invalid (Settings > Runtimes > PhysX)")
                continue
            }
            if package.isPackage && !hasMsiexec { log("\(package.fileName) needs Windows Installer (msiexec.exe), which this build does not carry"); continue }
            guard place(package, drive: drive) else { log("could not place \(package.fileName) in \(windowsFolder)"); continue }
            programs.append(GOGSetupProgram(id: package.id, name: package.name, executable: package.fileName, arguments: package.arguments))
        }
        let lines = GOGSetup.batchLines(programs, folder: windowsFolder, drive: drive)
        guard !lines.isEmpty else { return nil }
        log("this start runs \(programs.map(\.executable).joined(separator: ", "))")
        return lines.map { $0.replacingOccurrences(of: "gogsetup", with: "physxsetup") }.joined(separator: "\r\n")
    }

    /// Verify the staged bytes, never the picker URL after it has been released.
    /// Bound the read even for a document provider reporting an incorrect size.
    static func stageImport(from source: URL, to file: URL) throws -> PhysXPin.Package {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let failure = VCRedistError.message(L("Choose the unmodified NVIDIA PhysX 9.21.0713 EXE or Legacy 9.13.0604 MSI."))
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let count = info.fileSize,
              PhysXPin.all.contains(where: { $0.bytes == Int64(count) }) else { throw failure }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: file, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var copied = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            copied += chunk.count
            guard copied <= count else { throw failure }
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        guard copied == count, let package = PhysXPin.identify(bytes: Int64(count), sha256: try WineMonoInstaller.sha256(of: file))
        else { throw failure }
        return package
    }

    /// The installer inside drive_c: a hard link to the kept file where the volume allows it, else a copy.
    static func place(_ package: PhysXPin.Package, drive: URL) -> Bool {
        let fm = FileManager.default
        let dir = drive.appendingPathComponent("madeira-games/physx", isDirectory: true)
        let target = dir.appendingPathComponent(package.fileName)
        if (try? fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType) == .typeRegular,
           (try? WineMonoInstaller.sha256(of: target)) == package.sha256 { return true }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                guard try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeRegular else { return false }
                try fm.removeItem(at: target)
            }
            do { try fm.linkItem(at: keptURL(package), to: target) } catch { try fm.copyItem(at: keptURL(package), to: target) }
            return true
        } catch { return false }
    }
}

enum DotNet10Installer {
    static let marker = ".madeira-dotnet10"
    static func installed(at base: URL) -> Bool {
        let version = DotNet10Pin.version
        return ["dotnet.exe", "host/fxr/\(version)/hostfxr.dll",
                "shared/Microsoft.NETCore.App/\(version)/coreclr.dll",
                "shared/Microsoft.WindowsDesktop.App/\(version)/System.Windows.Forms.dll"].allSatisfy {
            FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path)
        }
    }

    static func prepare(in scratch: URL) async throws -> URL {
        let fm = FileManager.default
        let base = scratch.appendingPathComponent("runtime")
        let desktop = scratch.appendingPathComponent("desktop")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        for package in DotNet10Pin.packages {
            let (temp, response) = try await URLSession.shared.download(from: package.url)
            defer { try? fm.removeItem(at: temp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.url?.scheme == "https", response.url?.host == DotNet10Pin.host,
                  try fm.attributesOfItem(atPath: temp.path)[.size] as? Int64 == package.bytes,
                  try sha512(temp) == package.sha512 else {
                throw VCRedistError.message(LF("%@ does not match its pinned SHA-512. Nothing was installed.", package.fileName))
            }
            let target = package.url == DotNet10Pin.runtime.url ? base : desktop
            guard try ItchArchive.unpackAny(temp, to: target) != nil else {
                throw VCRedistError.message(L("A .NET download was not a zip file."))
            }
        }
        let path = "shared/Microsoft.WindowsDesktop.App"
        try fm.moveItem(at: desktop.appendingPathComponent(path), to: base.appendingPathComponent(path))
        guard installed(at: base) else { throw VCRedistError.message(L("Incomplete .NET Desktop runtime.")) }
        try Data(DotNet10Pin.version.utf8).write(to: base.appendingPathComponent(marker))
        return base
    }

    private static func sha512(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA512()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor final class OptionalRuntime: ObservableObject {
    enum Kind { case audio, directX, dotnet, physx }
    static let audio = OptionalRuntime(.audio)
    static let directX = OptionalRuntime(.directX)
    static let dotnet = OptionalRuntime(.dotnet)
    static let physx = OptionalRuntime(.physx)
    static var dotnetFolder: URL { LibraryModel.drive.appendingPathComponent("Program Files/dotnet/x64") }

    let kind: Kind
    @Published private(set) var complete = false
    @Published private(set) var removable = false
    @Published private(set) var busy = false
    @Published var error: String?
    private let fm = FileManager.default
    private let arches = ["x64", "x86"]

    private init(_ kind: Kind) { self.kind = kind }
    private func dllFolder(_ arch: String) -> URL {
        kind == .audio ? XAudio2Installer.folder(arch) : DXNativesInstaller.folder(arch)
    }

    var title: String {
        switch kind {
        case .audio: return "XAudio2 2.7"
        case .directX: return L("DirectX extras (per game)")
        case .dotnet: return ".NET 10 Desktop x64 (\(DotNet10Pin.version))"
        case .physx: return "NVIDIA PhysX + Legacy"
        }
    }

    var detail: String {
        switch kind {
        case .audio: return LF("Extract XAudio2 2.7 from Microsoft DirectX June 2010 (%@ MB). All games use it from the next launch. Microsoft’s terms apply.", String(XAudio2Pin.megabytes))
        case .directX: return LF("Extract D3DX 9–11 and D3DCompiler 43 from Microsoft DirectX June 2010 (%@ MB). Enable env.MADEIRA_DX_NATIVES = 1 in a game’s config. Microsoft’s terms apply.", String(XAudio2Pin.megabytes))
        case .dotnet: return LF("Download and verify Microsoft’s .NET and Windows Desktop runtimes (%@ MB) for x64 apps. Microsoft’s terms apply.", String(DotNet10Pin.totalMegabytes))
        case .physx: return LF("Download both NVIDIA installers (%@ MB). In the game’s config, set env.MADEIRA_PHYSX = 1 or env.MADEIRA_PHYSX_LEGACY = 1 for older games. Each runs once per prefix. Removing downloads keeps installed files. NVIDIA’s terms apply.", String(PhysXPin.megabytes))
        }
    }

    func refresh() {
        switch kind {
        case .audio, .directX:
            complete = arches.allSatisfy { arch in
                if kind == .audio { return XAudio2Installer.installed(arch) }
                let names = DXNativesInstaller.installedNames(arch)
                return DXNativesPin.defaults.allSatisfy { names.contains($0 + ".dll") }
            }
            removable = arches.contains { fm.fileExists(atPath: dllFolder($0).path) }
        case .dotnet:
            complete = DotNet10Installer.installed(at: Self.dotnetFolder)
            removable = fm.fileExists(atPath: Self.dotnetFolder.appendingPathComponent(DotNet10Installer.marker).path)
        case .physx:
            complete = PhysXPin.all.allSatisfy { PhysXInstaller.kept($0) }
            removable = PhysXPin.all.contains { fm.fileExists(atPath: PhysXInstaller.keptURL($0).path) }
        }
    }

    func install() {
        guard !busy else { return }
        guard RuntimeInstall.idle else { error = RuntimeInstall.sessionError; return }
        error = nil
        busy = true
        Task {
            defer { busy = false; refresh() }
            do {
                switch kind {
                case .audio, .directX:
                    let audio = kind == .audio
                    let bases = DXNativesPin.bases(extra: MadeiraConfig.get("env.MADEIRA_DX_NATIVES_SET"))
                    let files = try await Task.detached(priority: .userInitiated) {
                        let file = try await RuntimeDownload.checked(XAudio2Pin.url, bytes: XAudio2Pin.bytes, sha256: XAudio2Pin.sha256)
                        defer { try? FileManager.default.removeItem(at: file) }
                        return try DXNativesInstaller.extract(installer: file, bases: bases, audio: audio)
                    }.value
                    guard RuntimeInstall.idle else { throw VCRedistError.message(RuntimeInstall.sessionError) }
                    for (arch, dlls) in files { try VCRedistInstaller.install(dlls, into: dllFolder(arch)) }
                case .dotnet:
                    let target = Self.dotnetFolder
                    try checkDotNetTarget(target)
                    let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: scratch) }
                    let base = try await DotNet10Installer.prepare(in: scratch)
                    try checkDotNetTarget(target)
                    try RuntimeInstall.replace(base, at: target)
                case .physx:
                    for package in PhysXPin.all {
                        guard RuntimeInstall.idle else { throw VCRedistError.message(RuntimeInstall.sessionError) }
                        if PhysXInstaller.kept(package),
                           (try? WineMonoInstaller.sha256(of: PhysXInstaller.keptURL(package))) == package.sha256 { continue }
                        let file = try await RuntimeDownload.checked(package.url, bytes: package.bytes, sha256: package.sha256)
                        defer { try? fm.removeItem(at: file) }
                        try keepPhysX(package, file: file)
                    }
                }
                refresh()
                if !complete { throw VCRedistError.message(L("The DLLs were placed, but reading them back failed. Export the log.")) }
                LogStore.shared.log("[runtimes] \(title) ready")
            } catch {
                self.error = error.localizedDescription
                LogStore.shared.log("[runtimes] \(title) failed: \(error.localizedDescription)")
            }
        }
    }

    private func keepPhysX(_ package: PhysXPin.Package, file: URL) throws {
        guard RuntimeInstall.idle else { throw VCRedistError.message(RuntimeInstall.sessionError) }
        let folder = PhysXInstaller.folder
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let target = PhysXInstaller.keptURL(package)
        if fm.fileExists(atPath: target.path) {
            guard try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileWriteNoPermission)
            }
            _ = try fm.replaceItemAt(target, withItemAt: file)
        } else { try fm.moveItem(at: file, to: target) }
    }

    func importPhysX(_ url: URL) {
        guard kind == .physx, !busy else { return }
        guard RuntimeInstall.idle else { error = RuntimeInstall.sessionError; return }
        error = nil
        busy = true
        let staged = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        Task {
            defer { try? fm.removeItem(at: staged); busy = false; refresh() }
            do {
                let package = try await Task.detached(priority: .userInitiated) {
                    try PhysXInstaller.stageImport(from: url, to: staged)
                }.value
                try keepPhysX(package, file: staged)
                LogStore.shared.log("[runtimes] imported " + package.fileName)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func checkDotNetTarget(_ folder: URL) throws {
        if fm.fileExists(atPath: folder.path), !fm.fileExists(atPath: folder.appendingPathComponent(DotNet10Installer.marker).path) {
            throw VCRedistError.message(L("An existing .NET folder is managed outside DroidDeck. It was left unchanged."))
        }
    }

    func runAgain() {
        guard RuntimeInstall.idle else { error = RuntimeInstall.sessionError; return }
        GOGSetup.forget(PhysXPin.all.map(\.id), drive: LibraryModel.drive)
        error = nil
    }

    func remove() {
        guard !busy, RuntimeInstall.idle else { error = RuntimeInstall.sessionError; return }
        error = nil
        do {
            let urls: [URL]
            switch kind {
            case .audio, .directX:
                urls = arches.map { dllFolder($0) }
                if kind == .audio { RuntimesAuto.noteRemoved(.xaudio2) }
            case .dotnet:
                try checkDotNetTarget(Self.dotnetFolder)
                urls = [Self.dotnetFolder]
            case .physx:
                let dir = LibraryModel.drive.appendingPathComponent("madeira-games/physx")
                urls = PhysXPin.all.flatMap { [PhysXInstaller.keptURL($0), dir.appendingPathComponent($0.fileName)] }
            }
            for url in urls where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        } catch { self.error = error.localizedDescription }
        refresh()
    }
}

struct OptionalRuntimeSection: View {
    @ObservedObject var model: OptionalRuntime
    @State private var confirmRemove = false
    @State private var choosingInstaller = false
    var body: some View {
        Section {
            LabeledContent(model.title, value: model.kind == .physx
                ? (model.complete ? L("Downloaded") : L("Not downloaded"))
                : (model.complete ? L("Installed") : L("Not installed")))
            if model.kind == .physx {
                ForEach(PhysXPin.all, id: \.id) { package in
                    LabeledContent(package.isPackage ? "Legacy 9.13.0604" : "PhysX 9.21.0713",
                                   value: PhysXInstaller.kept(package) ? L("Downloaded") : L("Not downloaded"))
                }
                Button(L("Import an NVIDIA installer from Files")) { choosingInstaller = true }
                    .disabled(model.busy)
                    .fileImporter(isPresented: $choosingInstaller, allowedContentTypes: [.data]) { result in
                        switch result {
                        case .success(let url): model.importPhysX(url)
                        case .failure(let error): model.error = error.localizedDescription
                        }
                    }
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            if model.busy { ProgressView(L("Downloading and verifying components…")) }
            else {
                if model.kind != .dotnet || !model.complete || model.removable {
                    Button { model.install() } label: {
                        Label(model.kind == .physx ? L("Download") : model.complete ? L("Install again") : L("Download and install"),
                              systemImage: "arrow.down.circle")
                    }
                }
                if model.kind == .physx && model.removable {
                    Button(L("Run again at the next start")) { model.runAgain() }
                }
                if model.removable {
                    Button(L("Remove"), role: .destructive) { confirmRemove = true }
                }
            }
        } footer: { Text(model.detail) }
        .confirmationDialog(LF("Remove %@?", model.title), isPresented: $confirmRemove, titleVisibility: .visible) {
            Button(L("Remove"), role: .destructive) { model.remove() }
        }
        .onAppear { model.refresh() }
    }
}

@MainActor enum RuntimesAuto {
    enum Part: String, CaseIterable { case visualCpp = "vcredist", wineMono = "wine-mono", xaudio2 = "xaudio2" }

    /// env.MADEIRA_RUNTIMES_AUTO = 1 turns the automatic fetch on. Off by default.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_RUNTIMES_AUTO", fallback: false) }
    /// env.MADEIRA_RUNTIMES_AUTO_XAUDIO2 = 1 adds XAudio2 2.7 to the automatic fetch. Off by default.
    static var xaudio2Enabled: Bool { MadeiraConfig.flag("MADEIRA_RUNTIMES_AUTO_XAUDIO2", fallback: false) }

    /// One try a day for each part (a failed download is tried again the next day).
    static let retrySeconds: TimeInterval = 86_400

    private static var started = false
    private static var checking = false
    private static func removedKey(_ part: Part) -> String { "runtimes-auto-removed-" + part.rawValue }
    private static func triedKey(_ part: Part) -> String { "runtimes-auto-tried-" + part.rawValue }
    private static func log(_ line: String) { LogStore.shared.log("[runtimes-auto] " + line) }

    /// Settings › Runtimes › Remove: the player took the part out, so it is left out.
    static func noteRemoved(_ part: Part) { UserDefaults.standard.set(true, forKey: removedKey(part)) }

    /// Which parts to fetch now. Pure, so it can be reasoned about (and checked) apart from the app:
    /// `missing` are the parts not installed, `removed` the ones the player removed, `tried` when each
    /// was last tried.
    static func wanted(missing: Set<Part>, removed: Set<Part>, tried: [Part: TimeInterval], now: TimeInterval,
                       xaudio2: Bool, visualCpp: Bool) -> [Part] {
        Part.allCases.filter { part in
            guard missing.contains(part), !removed.contains(part) else { return false }
            if part == .xaudio2 && !xaudio2 { return false }
            if part == .visualCpp && !visualCpp { return false }
            return tried[part].map { now - $0 >= retrySeconds } ?? true
        }
    }

    /// Called once at app start (MadeiraApp). Does nothing but listen while the switch is off.
    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in check(reason: "active") }
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)   // after setup had its chance to open
            check(reason: "start")
        }
    }

    static func check(reason: String) {
        guard enabled, !checking, UIApplication.shared.applicationState == .active else { return }
        // Never under a session, and never behind setup's own Get Game Parts page.
        guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil,
              !DeckStartupModel.shared.blocking, !DeckComponentPreparation.shared.running else { return }
        let vc = VCRedistModel.shared, mono = WineMonoModel.shared, xaudio = OptionalRuntime.audio
        guard !vc.busy, !mono.busy, !xaudio.busy else { return }
        vc.refresh(); mono.refresh(); xaudio.refresh()

        var missing = Set<Part>()
        if !vc.complete { missing.insert(.visualCpp) }
        if !WineMonoModel.available { missing.insert(.wineMono) }
        if !xaudio.complete { missing.insert(.xaudio2) }
        let defaults = UserDefaults.standard
        // A part that is installed again (by hand) is no longer "removed".
        for part in Part.allCases where !missing.contains(part) { defaults.removeObject(forKey: removedKey(part)) }
        let removed = Set(Part.allCases.filter { defaults.bool(forKey: removedKey($0)) })
        var tried: [Part: TimeInterval] = [:]
        for part in Part.allCases { tried[part] = defaults.object(forKey: triedKey(part)) as? Double }
        let now = Date().timeIntervalSince1970
        let parts = wanted(missing: missing, removed: removed, tried: tried, now: now,
                           xaudio2: xaudio2Enabled, visualCpp: VCRedistModel.enabled)
        guard !parts.isEmpty else { return }

        // One look at the network path: only on a connection that is neither expensive nor constrained.
        checking = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            monitor.cancel()
            let usable = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in
                checking = false
                guard enabled, UIApplication.shared.applicationState == .active, usable else { log("\(reason): waiting for Wi-Fi (missing \(parts.map(\.rawValue).joined(separator: ",")))"); return }
                // The session and setup may have started while the path was read.
                guard wine_process_is_running() == 0, wineserver_is_running() == 0, LibraryModel.shared.current == nil,
                      !DeckStartupModel.shared.blocking, !DeckComponentPreparation.shared.running else { return }
                log("\(reason): fetching \(parts.map(\.rawValue).joined(separator: ","))")
                for part in parts where !UserDefaults.standard.bool(forKey: removedKey(part)) {
                    UserDefaults.standard.set(now, forKey: triedKey(part))
                    switch part {
                    case .visualCpp: if VCRedistModel.enabled && !vc.complete { vc.install() }
                    case .wineMono: if !WineMonoModel.available { mono.install() }
                    case .xaudio2: if xaudio2Enabled && !xaudio.complete { xaudio.install() }
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }
}

struct RuntimeOptionsSection: View {
    @State private var auto = RuntimesAuto.enabled
    @State private var audio = RuntimesAuto.xaudio2Enabled
    @State private var directX = MadeiraConfig.flag("MADEIRA_DX_NATIVES_ROW", fallback: false)
    @State private var physx = MadeiraConfig.flag("MADEIRA_PHYSX_ROW", fallback: false)
    @State private var arial = MadeiraConfig.flag("MADEIRA_ARIAL_FONT", fallback: false)
    @State private var fonts = MadeiraConfig.get("env.MADEIRA_CORE_FONTS") ?? "0"
    @State private var failed = false

    private func toggle(_ key: String, _ value: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue }, set: { selected in
            failed = !MadeiraConfig.set("env." + key, selected ? "1" : "0")
            if !failed { value.wrappedValue = selected }
        })
    }

    var body: some View {
        Section {
            Toggle(L("Automatically fetch missing Wine Mono and Visual C++"), isOn: toggle("MADEIRA_RUNTIMES_AUTO", $auto))
            Toggle(L("Also fetch XAudio2 2.7"), isOn: toggle("MADEIRA_RUNTIMES_AUTO_XAUDIO2", $audio)).disabled(!auto)
            Toggle(L("Show Microsoft DirectX extras"), isOn: toggle("MADEIRA_DX_NATIVES_ROW", $directX))
            Toggle(L("Show NVIDIA PhysX installers"), isOn: toggle("MADEIRA_PHYSX_ROW", $physx))
            if failed { Text(L("Could not save settings.")).foregroundStyle(.red) }
        } footer: {
            Text(L("Automatic downloads skip metered connections, Low Data Mode and manually removed components."))
        }
        if MadeiraConfig.flag("MADEIRA_DOTNET10") { OptionalRuntimeSection(model: .dotnet) }
        OptionalRuntimeSection(model: .audio)
        if directX { OptionalRuntimeSection(model: .directX) }
        if physx { OptionalRuntimeSection(model: .physx) }
        Section {
            Toggle(L("Arial-compatible font"), isOn: toggle("MADEIRA_ARIAL_FONT", $arial))
            Picker(L("Windows font substitutes"), selection: Binding(get: { fonts }, set: { selected in
                failed = !MadeiraConfig.set("env.MADEIRA_CORE_FONTS", selected)
                if !failed { fonts = selected }
            })) {
                Text(L("Off")).tag("0")
                Text("Arial, Courier New, Times New Roman").tag("1")
                Text(L("Also Segoe UI and Georgia")).tag("2")
            }
        } footer: {
            Text(L("Open fonts use Windows family names for compatibility. Existing fonts are preserved. Both packs include Arial. Standalone Arial remains installed when disabled."))
        }
        Section {
            Text(L("For a game that needs Microsoft D3DCompiler 47, set env.MADEIRA_D3DCOMPILER_47 = 1. Use a licensed d3dcompiler_47.dll in Documents/d3dcompiler47/x64 or x86, set env.MADEIRA_D3DCOMPILER_47_FROM to a game folder on C, or use Steam’s copy."))
            Text(L("Doorstop proxies are detected automatically. Set env.MADEIRA_BEPINEX_AUTO = 0 in a game’s config to disable this."))
        } header: { Text(L("Per-game libraries")) }
    }
}
