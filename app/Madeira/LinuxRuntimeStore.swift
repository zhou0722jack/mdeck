// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum LinuxCompatibility {
    static let guestID = "79ca95e5fd4ca6f833fb9368118ba5302c7fb31048c34d25e744cad353082c2f"

    static func unavailable(core: Bool, guest: String?, renderer: Bool, os: OperatingSystemVersion) -> String? {
        guard core else { return "ObeliskCore is missing. Wine iOS is available." }
        guard guest == guestID else { return "The bundled Wine Linux guest is missing or incompatible. Use Wine iOS." }
        guard renderer else { return "DXMTNative is missing. Only Linux diagnostics and Wine iOS are available." }
        guard os.majorVersion > 27 || (os.majorVersion == 27 && os.minorVersion >= 2) else {
            return "DXMTNative requires iOS 27.2 or later. Use Wine iOS on this device."
        }
        return nil
    }
}

/// The marker and its tree move together. Only an installation of the exact pinned archive
/// may be activated. A guest for diagnostics is never accepted as a game runtime.
struct LinuxRuntimeStore {
    let support: URL
    private let fm = FileManager.default
    var runtime: URL { support.appendingPathComponent("runtime") }
    var staging: URL { support.appendingPathComponent("runtime.partial") }
    var previous: URL { support.appendingPathComponent("runtime.previous") }

    private static var completionStamp: String {
        let pin = LinuxRuntimeRelease.pinned
        return "complète \(pin.sha256) \(LinuxCompatibility.guestID) \(pin.version)\n"
    }

    static func hasGameWine(in root: URL) -> Bool {
        let base = root.appendingPathComponent("wine")
        return ["bin/wine", "bin/wineserver", "lib/wine/x86_64-unix/ntdll.so", "lib/wine/x86_64-unix/nptunix.so"].allSatisfy {
            let file = base.appendingPathComponent($0).resolvingSymlinksInPath()
            guard file.path.hasPrefix(base.resolvingSymlinksInPath().path + "/"),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 0
        }
    }

    private func valid(_ tree: URL, stamped: Bool = true) -> Bool {
        let pin = LinuxRuntimeRelease.pinned
        if stamped {
            guard let stamp = try? String(contentsOf: tree.appendingPathComponent("root.etat"), encoding: .utf8),
                  stamp == Self.completionStamp else { return false }
        }
        guard let data = try? Data(contentsOf: tree.appendingPathComponent("runtime.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["version"] as? String == pin.version, manifest["contract"] as? Int == 1,
              manifest["voile"] as? String == "929f119b2b39f44b7ac58ead53e6ca16b1c55db1",
              let linux = manifest["linux"] as? [String: Any],
              linux["neptune"] as? String == "08eb732ed8f77a7675455a86d79d8a24a5c6c928",
              linux["dxmt"] as? String == "b7d97ee715fdfa8dc7ccd8c0ddbad7a22ac125f3" else { return false }
        for name in ["root/usr/bin/dash", "windows/dxgi.dll", "windows/d3d11.dll", "windows/d3d12.dll"] {
            let file = tree.appendingPathComponent(name)
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return false }
        }
        return Self.hasGameWine(in: tree)
    }

    /// Read-only availability for the automatic engine picker. Recovery moves
    /// directories and must not run while SwiftUI is rendering a game card.
    var ready: Bool { valid(runtime) }

    @discardableResult func recover() throws -> Bool {
        if valid(runtime) { return true }
        guard valid(previous) else { return false }
        if fm.fileExists(atPath: runtime.path) { try fm.removeItem(at: runtime) }
        try fm.moveItem(at: previous, to: runtime)
        return true
    }

    func activate(_ release: LinuxRuntimeRelease) throws {
        guard release == .pinned, valid(staging, stamped: false) else {
            throw LinuxRuntimeError.message("The Voile version, root filesystem or Neptune DLLs do not match this engine.")
        }
        try Self.completionStamp.write(to: staging.appendingPathComponent("root.etat"), atomically: true, encoding: .utf8)
        try recover()
        if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
        if fm.fileExists(atPath: runtime.path) { try fm.moveItem(at: runtime, to: previous) }
        do {
            try fm.moveItem(at: staging, to: runtime)
        } catch {
            _ = try? recover()
            throw error
        }
        try? fm.removeItem(at: previous)
    }
}
