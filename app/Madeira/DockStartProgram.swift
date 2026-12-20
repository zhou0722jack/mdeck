// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// Madeira Dock: "Steam starts" (Game details › Steam). Madeira can start only one
/// 32-bit program per session, so a game whose 32-bit launcher starts the game
/// (Fallout: New Vegas's FalloutNVLauncher.exe) ends the session at the launcher's
/// Play: the game's code is never made executable. With a program chosen here, the
/// program Steam's launch entry names is kept beside it as "<name>.madeira-launcher"
/// and a copy of the chosen program takes its name, so Valve's client (which still
/// starts the game and checks ownership) starts the game itself. Without a choice
/// the kept launcher is put back. Both happen at a Dock start, while no session runs.
enum DockStartProgram {
    /// The launcher's file while a copy of the chosen program has its name. Not an
    /// .exe, so the Program picker does not list it.
    static let keptSuffix = ".madeira-launcher"
    private static let key = "MadeiraDockStartProgram"

    /// The program (relative to the install folder, "FalloutNV.exe") Steam's launch
    /// entry is swapped for; nil: Steam's own.
    static func chosen(_ appID: Int, defaults: ConfigPreferences = .standard) -> String? {
        let all = defaults.dictionary(forKey: key) as? [String: String]
        return all?[String(appID)]
    }

    static func setChosen(_ appID: Int, _ program: String?, defaults: ConfigPreferences = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        all[String(appID)] = program
        defaults.set(all, forKey: key)
    }

    enum Outcome: Equatable {
        /// Nothing to do: no choice and nothing kept, or the copy is already in place.
        case unchanged
        /// The launcher was kept and the chosen program copied in its place.
        case swapped
        /// The kept launcher was put back.
        case restored
        case failed(String)
    }

    /// Puts the chosen program (nil: none) in place of `launcher`, the program Steam's
    /// launch entry names; both are relative to `folder`, the game's install folder.
    static func apply(launcher: String, program: String?, folder: URL, dllLinks: Bool = false,
                      unityData: Bool = true, files: FileManager = .default) -> Outcome {
        guard safe(launcher) else { return .failed(LF("Steam's launch entry %@ is outside the game's folder", String(describing: (launcher)))) }
        let target = folder.appendingPathComponent(launcher)
        let kept = URL(fileURLWithPath: target.path + keptSuffix)
        let base = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        func regular(_ file: URL) -> Bool {
            (try? files.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
        }
        guard (parent.path + "/").hasPrefix(base),
              !files.fileExists(atPath: target.path) || regular(target),
              !files.fileExists(atPath: kept.path) || regular(kept) else {
            return .failed(LF("Steam's launch entry %@ is outside the game's folder", launcher))
        }
        let swapping = program.map { $0.lowercased() != launcher.lowercased() } ?? false
        do {
            guard swapping, let program else {
                // No choice (or Steam's own program): the kept launcher goes back.
                guard regular(kept) else { return .unchanged }
                guard rename(kept.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                try syncLinks(source: nil, target: target, dllLinks: false, unityData: false, files: files)
                return .restored
            }
            guard safe(program) else { return .failed(LF("%@ is outside the game's folder", String(describing: (program)))) }
            let source = folder.appendingPathComponent(program)
            guard regular(source), source.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(base) else { return .failed(LF("%@ is not in the game's folder", String(describing: (program)))) }
            let updating = regular(kept)
            let copy = !updating || !files.contentsEqual(atPath: target.path, andPath: source.path)
            if copy {
                // Stage the replacement before touching the original executable.
                let temp = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                try files.copyItem(at: source, to: temp)
                defer { try? files.removeItem(at: temp) }
                if !updating { try files.moveItem(at: target, to: kept) }
                guard rename(temp.path, target.path) == 0 else {
                    if !updating { try? files.moveItem(at: kept, to: target) }
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            do {
                try syncLinks(source: source, target: target, dllLinks: dllLinks, unityData: unityData, files: files)
            } catch {
                // Link creation may be unsupported on a removable drive.
                // Leave the original Steam launcher usable if setup fails.
                if rename(kept.path, target.path) == 0 {
                    try? syncLinks(source: nil, target: target, dllLinks: false, unityData: false, files: files)
                }
                throw error
            }
            return copy ? .swapped : .unchanged
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// A relative link survives a change of app container. Record both ends so a
    /// later start leaves a user-replaced file or link alone, including Unity data.
    private static func syncLinks(source: URL?, target: URL, dllLinks: Bool, unityData: Bool, files: FileManager) throws {
        let into = target.deletingLastPathComponent()
        let ledger = URL(fileURLWithPath: target.path + ".madeira-dlllinks")
        let dataName = target.deletingPathExtension().lastPathComponent + "_Data"
        func type(_ file: URL) -> FileAttributeType? {
            (try? files.attributesOfItem(atPath: file.path))?[.type] as? FileAttributeType
        }
        var previous: [String: String] = [:]
        if type(ledger) != nil {
            guard type(ledger) == .typeRegular else { throw CocoaError(.fileReadUnknown) }
            previous = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: ledger))
        }
        var wanted: [String: String] = [:]
        if let source {
            let from = source.deletingLastPathComponent()
            if dllLinks, from.standardizedFileURL.path != into.standardizedFileURL.path {
                for name in try files.contentsOfDirectory(atPath: from.path) where name.lowercased().hasSuffix(".dll") {
                    let dll = from.appendingPathComponent(name)
                    if type(dll) == .typeRegular { wanted[name] = relativePath(from: into, to: dll) }
                }
            }
            let data = from.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "_Data")
            if unityData, type(data) == .typeDirectory {
                wanted[dataName] = relativePath(from: into, to: data)
            }
        }
        var owned: [String: String] = [:]
        for (name, destination) in previous where !name.contains("/") && (name == dataName || name.lowercased().hasSuffix(".dll")) {
            let link = into.appendingPathComponent(name)
            guard (try? files.destinationOfSymbolicLink(atPath: link.path)) == destination else { continue }
            if wanted[name] == destination { owned[name] = destination }
            else { try files.removeItem(at: link) }
        }
        var added: [URL] = []
        do {
            for (name, destination) in wanted where owned[name] == nil {
                let link = into.appendingPathComponent(name)
                guard type(link) == nil else { continue }
                try files.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
                added.append(link)
                owned[name] = destination
            }
            if owned != previous {
                if owned.isEmpty { try files.removeItem(at: ledger) }
                else { try JSONEncoder().encode(owned).write(to: ledger, options: .atomic) }
            }
        } catch {
            for link in added { try? files.removeItem(at: link) }
            throw error
        }
    }

    static func relativePath(from: URL, to: URL) -> String {
        let a = from.standardizedFileURL.pathComponents
        let b = to.standardizedFileURL.pathComponents
        var shared = 0
        while shared < a.count, shared < b.count, a[shared] == b[shared] { shared += 1 }
        let ups = Array(repeating: "..", count: a.count - shared)
        return (ups + b[shared...]).joined(separator: "/")
    }

    /// A relative path that stays inside the folder.
    private static func safe(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".exe") && !path.hasPrefix("/") && !path.contains("\\")
            && !path.split(separator: "/").contains("..")
    }
}
