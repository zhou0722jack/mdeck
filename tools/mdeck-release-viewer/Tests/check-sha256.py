#!/usr/bin/env python3
"""Run the viewer's streaming and refresh code without launching a macOS app."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

src = Path(__file__).resolve().parents[1] / "Sources/MDeckReleaseViewer"
scanner = (src / "ArtifactScanner.swift").read_text()
model = (src / "AppViewModel.swift").read_text()


def section(text, start, end):
    offset = text.index(start)
    return text[offset:text.index(end, offset)]


fixture = r'''
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
// Linux uses OpenSSL for the digest only.
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
struct SHA256 {
    var bytes = Data()
    mutating func update(data: Data) { bytes.append(data) }
    func finalize() -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 32)
        bytes.withUnsafeBytes { testDigest($0.baseAddress, bytes.count, &output) }
        return output
    }
}
#endif
struct BuildArtifact {
    let url: URL
    var id: String { url.path }
    var precomputedSHA256: String? = nil
}
struct RepoSnapshot { var selectedBranch: String? }
enum ArtifactScanner {
    static func buildSnapshot(repoURL: URL, targetBranch: String?) throws -> RepoSnapshot { RepoSnapshot() }
''' + section(scanner, "    static func computeSHA256(for", "    private static func orderedUnique") + r'''
}
@MainActor final class AppViewModel {
    var repoURL = URL(fileURLWithPath: CommandLine.arguments[1])
    var snapshot: RepoSnapshot?
    var isLoading = false
    var errorMessage: String?
    var commitStatsCache = [String: String]()
    var toast: String?
    func showToast(_ text: String) { toast = text }
    func reconcileSelection(with snapshot: RepoSnapshot) {}
''' + section(model, "    private var scanID", "    // Toast").replace("@Published ", "") + \
    section(model, "    func load(targetBranch:", "    func switchBranch") + \
    section(model, "    func sha256(for", "    // MARK: - Native") + r'''
}
@main struct Check {
    @MainActor static func main() async throws {
        let vm = AppViewModel()
        let file = vm.repoURL.appendingPathComponent("test.ipa")
        let item = BuildArtifact(url: file)
        func settle() async throws {
            for _ in 0..<500 {
                if !vm.isLoading && vm.computingSHA256IDs.isEmpty { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            fatalError("timed out")
        }
        var first = true
        do {
            _ = try ArtifactScanner.computeSHA256 {
                guard first else { throw CocoaError(.fileReadUnknown) }
                first = false
                return Data("prefix".utf8)
            }
            fatalError("published a partial digest")
        } catch CocoaError.fileReadUnknown {}
        vm.computeSHA256(for: item)
        try await settle()
        precondition(vm.sha256(for: item) == nil && vm.toast != nil)
        for byte in [UInt8(1), UInt8(2)] {
            try Data(repeating: byte, count: 1048577).write(to: file, options: .atomic)
            vm.refresh()
            try await settle()
            precondition(vm.sha256(for: item) == nil)
            vm.computeSHA256(for: item)
            try await settle()
            precondition(vm.sha256(for: item) == CommandLine.arguments[Int(byte) + 1])
        }
        vm.refresh()
        try await settle()
        vm.computeSHA256(for: item)
        vm.refresh() // Invalidate before the detached task can publish on the main actor.
        try await settle()
        try await Task.sleep(nanoseconds: 100_000_000)
        precondition(vm.sha256(for: item) == nil)
        print("PASS: same-path rebuild, stale completion, failed read, retry and multi-chunk SHA-256")
    }
}
'''
with tempfile.TemporaryDirectory() as directory:
    folder = Path(directory)
    source, binary = folder / "Check.swift", folder / "check"
    source.write_text(fixture)
    flags = []
    if sys.platform == "linux":
        header = folder / "Digest.h"
        header.write_text("""#include <openssl/sha.h>
static inline void testDigest(const void *data, size_t n, unsigned char *out) { SHA256(data, n, out); }
""")
        flags = ["-import-objc-header", str(header), "-lcrypto"]
    subprocess.run(["swiftc", "-parse-as-library", *flags, str(source), "-o", str(binary)], check=True)
    expected = [hashlib.sha256(bytes([byte]) * 1048577).hexdigest() for byte in (1, 2)]
    subprocess.run([str(binary), directory, *expected], check=True)
