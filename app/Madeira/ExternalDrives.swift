import SwiftUI
import UniformTypeIdentifiers
import BackgroundTasks

/// Folders the user picked outside the app, usually on a USB or SSD drive.
///
/// iOS only lets the app reach them through the folder picker. The picked URL
/// is kept as a bookmark in Documents/madeira-external.json, and on every launch
/// (before the wineserver starts) each one is opened again and linked into the
/// prefix twice: as drive_c/External/<name>, so the library and the executable
/// browser work unchanged, and as dosdevices/<letter>:, so Windows lists it as a
/// drive. A folder whose drive is not plugged in is left out until next time.
struct ExternalFolder: Codable, Identifiable {
    var id = UUID()
    var name: String
    var letter: String
    var bookmark: Data
    /// Madeira's Steam downloads go to <folder>/SteamLibrary on this drive.
    var steamInstalls: Bool? = nil
    var libraryID: String? = nil
}

final class ExternalDrives: ObservableObject {
    static let shared = ExternalDrives()
    @Published private(set) var folders: [ExternalFolder] = []
    /// Folders opened this launch, by id, with the path they resolved to.
    @Published private(set) var mounted: [UUID: URL] = [:]

    private static var store: URL { LibraryModel.documents.appendingPathComponent("madeira-external.json") }
    static var linkRoot: URL { MadeiraDock.drive.appendingPathComponent("External", isDirectory: true) }
    private static var dosdevices: URL { MadeiraDock.prefix.appendingPathComponent("dosdevices", isDirectory: true) }

    /// Steam libraries (drive_c-relative steamapps folders) on the drives opened
    /// this launch, and the one Steam downloads go to. Read from any thread
    /// (MadeiraDock.games runs off the main thread), so kept behind a lock.
    private static let lock = NSLock()
    private static var libraries: [String] = []
    private static var installTarget: String?
    private static var installMissing: String?
    private static var opened: [String: (root: URL, identity: String?)] = [:]
    private var loadFailure: Error?
    static var steamLibraries: [String] { lock.lock(); defer { lock.unlock() }; return libraries }
    /// The library Madeira's Steam downloads go to, or nil for drive_c's own.
    static var steamInstallLibrary: String? { lock.lock(); defer { lock.unlock() }; return installTarget }
    /// The name of the drive Steam downloads go to when it is not connected.
    static var steamInstallMissing: String? { lock.lock(); defer { lock.unlock() }; return installMissing }
    /// Where Steam libraries are looked for inside a picked folder.
    private static let libraryFolders = ["", "SteamLibrary", "Steam", "Program Files (x86)/Steam", "Program Files/Steam"]

    private init() {
        do {
            let data = try Data(contentsOf: Self.store)
            guard data.count <= 32 << 20 else { throw ExternalStorageError.invalidRecord }
            let list = try JSONDecoder().decode([ExternalFolder].self, from: data)
            try Self.validate(list)
            folders = list
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { }
        catch { loadFailure = error; LogStore.shared.log("[external] saved registrations could not be read; files kept") }
    }

    private static func validate(_ list: [ExternalFolder]) throws {
        guard list.count <= 22, Set(list.map(\.id)).count == list.count,
              list.filter({ $0.steamInstalls == true }).count <= 1,
              Set(list.map { $0.name.lowercased() }).count == list.count,
              Set(list.map(\.letter)).count == list.count else { throw ExternalStorageError.invalidRecord }
        for folder in list {
            guard try ExternalStoragePath.components(folder.name) == [folder.name],
                  folder.letter.count == 1, "defghijklmnopqrstuvwxy".contains(folder.letter),
                  !folder.bookmark.isEmpty, folder.bookmark.count <= 1 << 20,
                  folder.libraryID == nil || UUID(uuidString: folder.libraryID!) != nil else { throw ExternalStorageError.invalidRecord }
        }
    }

    private func save(_ list: [ExternalFolder]) throws {
        if let loadFailure { throw loadFailure }
        try Self.validate(list)
        try JSONEncoder().encode(list).write(to: Self.store, options: .atomic)
        folders = list
    }

    private func publishOpened() {
        let next = Dictionary(uniqueKeysWithValues: folders.compactMap { folder in
            mounted[folder.id].map { (folder.name, (root: $0, identity: folder.libraryID)) }
        })
        Self.lock.lock(); Self.opened = next; Self.lock.unlock()
    }

    static func externalRoot(for relative: String) throws -> (root: URL, identity: String?)? {
        guard let name = driveName(library: relative) else { return nil }
        lock.lock(); let folder = opened[name]; lock.unlock()
        guard let folder else { throw ExternalStorageError.unavailable }
        try validateRoot(folder.root, identity: folder.identity)
        return folder
    }

    // The stat path avoids the process-wide CoreServices mount lock.
    static var statValidate: Bool { MadeiraConfig.flag("MADEIRA_EXTERNAL_STAT_VALIDATE") }

    static func validateRoot(_ root: URL, identity: String?) throws {
        let useStat = statValidate
        if useStat {
            var info = stat()
            guard stat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw ExternalStorageError.unavailable
            }
        } else {
            guard try root.checkResourceIsReachable(),
                  try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw ExternalStorageError.unavailable }
        }
        if let identity { try ExternalStorageIdentity.verify(identity, root: root, useStat: useStat) }
    }

    static func nativeURL(_ relative: String, write: Bool = false) throws -> URL {
        _ = try ExternalStoragePath.components(relative)
        guard let external = try externalRoot(for: relative) else { return MadeiraDock.drive.appendingPathComponent(relative) }
        if write, try external.root.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly == true {
            throw CocoaError(.fileWriteVolumeReadOnly)
        }
        let parts = try ExternalStoragePath.components(relative)
        return parts.count == 2 ? external.root : try ExternalStoragePath.native(parts.dropFirst(2).joined(separator: "/"), root: external.root)
    }

    /// Opens every saved folder and refreshes the links. Safe to call again; it
    /// must run before the wineserver starts for Windows to list the drives.
    @MainActor func mountAll() {
        guard loadFailure == nil, wine_process_is_running() == 0 else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.linkRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.dosdevices, withIntermediateDirectories: true)
        var next = folders
        for i in folders.indices {
            let folder = folders[i]
            if let root = mounted[folder.id], (try? Self.validateRoot(root, identity: folder.libraryID)) != nil { continue }
            mounted.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: folder.bookmark, bookmarkDataIsStale: &stale)
                guard url.startAccessingSecurityScopedResource() else { throw ExternalStorageError.unavailable }
                do {
                    try Self.validateRoot(url, identity: folder.libraryID)
                    try link(folder, to: url, owned: true)
                    if stale { next[i].bookmark = try url.bookmarkData() }
                    mounted[folder.id] = url
                } catch { url.stopAccessingSecurityScopedResource(); throw error }
            } catch {
                LogStore.shared.log("[external] \(folder.name) unavailable: \(error.localizedDescription)")
                unlink(folder)
            }
        }
        do { try save(next) } catch { LogStore.shared.log("[external] bookmark refresh could not be saved") }
        publishOpened()
        refreshSteam()
        SteamOwnedLibrary.shared.externalStorageReconnected()
    }

    /// Finds the Steam libraries on the opened drives, makes the chosen download
    /// folder, and lists them all in the Steam client's libraryfolders.vdf so
    /// Valve's client (started by Madeira Dock) can start their games.
    func refreshSteam() {
        let fm = FileManager.default
        var found: [String] = [], target: String?, missing: String?
        for folder in folders {
            if folder.steamInstalls == true { target = "External/\(folder.name)/SteamLibrary/steamapps" }
            guard mounted[folder.id] != nil, Self.isConnected(folder.name) else {
                if folder.steamInstalls == true { missing = folder.name }
                continue
            }
            if folder.steamInstalls == true {
                do {
                    let common = try Self.nativeURL("External/\(folder.name)/SteamLibrary/steamapps/common", write: true)
                    try fm.createDirectory(at: common, withIntermediateDirectories: true)
                } catch { missing = folder.name }
            }
            for sub in Self.libraryFolders {
                let apps = sub.isEmpty ? "steamapps" : sub + "/steamapps"
                var isDir: ObjCBool = false
                if let appsURL = try? Self.nativeURL("External/\(folder.name)/" + apps),
                   fm.fileExists(atPath: appsURL.path, isDirectory: &isDir), isDir.boolValue {
                    found.append("External/\(folder.name)/" + apps)
                }
            }
        }
        // What each drive library holds, to tell a moved game's state from the log.
        for library in found {
            let apps = MadeiraDock.drive.appendingPathComponent(library)
            let records = ((try? fm.contentsOfDirectory(atPath: apps.path)) ?? []).filter { $0.hasPrefix("appmanifest_") }
            let folders = (try? fm.contentsOfDirectory(atPath: apps.appendingPathComponent("common").path)) ?? []
            LogStore.shared.log("[external] \(library) records=\(records.count) folders=\(folders.sorted().joined(separator: "|"))")
        }
        Self.lock.lock(); Self.libraries = found; Self.installTarget = target; Self.installMissing = missing; Self.lock.unlock()
        Self.listInSteamClient(found.map { String($0.dropLast("/steamapps".count)) })
        LogStore.shared.log("[external] steam libraries=\(found.count) install=\(target ?? "drive_c")")
    }

    /// Adds `C:\<folder>` entries for the libraries Valve's client does not list yet.
    private static func listInSteamClient(_ relative: [String]) {
        guard !relative.isEmpty else { return }
        let vdf = MadeiraDock.drive.appendingPathComponent(SteamRuntimeFiles.relativeRoot + "/steamapps/libraryfolders.vdf")
        do {
            let existing: Data?
            do { existing = try Data(contentsOf: vdf) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { existing = nil }
            let paths = [SteamRuntimeFiles.relativeRoot] + relative
            let data = try ExternalSteamLibraries.add(paths: paths, to: existing)
            guard data != existing else { return }
            try FileManager.default.createDirectory(at: vdf.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: vdf, options: .atomic)
        } catch { LogStore.shared.log("[external] Steam library metadata was kept: \(error.localizedDescription)") }
    }

    /// "External/<name>/..." -> "<name>", or nil for drive_c.
    static func driveName(library: String) -> String? {
        let parts = library.split(separator: "/", maxSplits: 2).map(String.init)
        return parts.count >= 2 && parts[0] == "External" ? parts[1] : nil
    }
    static func isConnected(_ name: String) -> Bool {
        (try? externalRoot(for: "External/" + name)) != nil
    }
    /// Places a Steam game can be installed or moved to: this device's own
    /// library and <folder>/SteamLibrary on each connected drive.
    static let thisDevice = "This iPhone"
    var steamTargets: [(name: String, library: String)] {
        [("This iPhone", SteamInstallPaths.libraryRelative)] + folders.filter { mounted[$0.id] != nil }
            .map { ($0.name, "External/\($0.name)/SteamLibrary/steamapps") }
    }
    /// Places a non-Steam game can be moved to: drive_c/Games, or <folder>/Games.
    var gameTargets: [(name: String, root: String)] {
        [("This iPhone", "Games")] + folders.filter { mounted[$0.id] != nil }.map { ($0.name, "External/\($0.name)/Games") }
    }

    /// Sends Madeira's Steam downloads to this folder (nil: back to drive_c).
    func setSteamInstalls(_ id: UUID?) {
        var next = folders
        for i in next.indices { next[i].steamInstalls = next[i].id == id ? true : nil }
        do { try save(next); refreshSteam() }
        catch { LogStore.shared.log("[external] install target was not changed: \(error.localizedDescription)") }
    }

    /// Adds a folder picked with the folder picker and links it right away.
    func add(_ url: URL) throws {
        if let loadFailure { throw loadFailure }
        guard wine_process_is_running() == 0 else { throw LibraryError.message(L("Close the running game before adding a drive.")) }
        guard url.startAccessingSecurityScopedResource() else { throw LibraryError.message(L("Madeira could not open that folder.")) }
        let bookmark: Data
        do { bookmark = try url.bookmarkData() } catch { url.stopAccessingSecurityScopedResource(); throw error }
        let used = Set(folders.map(\.letter))
        guard let letter = "defghijklmnopqrstuvwxy".map(String.init).first(where: {
            !used.contains($0) && (try? FileManager.default.attributesOfItem(atPath: Self.dosdevices.appendingPathComponent($0 + ":").path)) == nil
        }) else {
            url.stopAccessingSecurityScopedResource()
            throw LibraryError.message(L("No free drive letters."))
        }
        var name = url.lastPathComponent.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined()
        if name.isEmpty { name = "Drive" }
        let base = name; var n = 2
        while folders.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { name = "\(base) \(n)"; n += 1 }
        var folder = ExternalFolder(name: name, letter: letter, bookmark: bookmark)
        do {
            guard !mounted.values.contains(where: { $0.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) else {
                throw LibraryError.message(L("That folder is already registered."))
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .volumeIsLocalKey, .volumeIsReadOnlyKey])
            guard values.isDirectory == true, values.isUbiquitousItem != true, values.volumeIsLocal == true else {
                throw LibraryError.message(L("Choose a folder on a local USB or SSD drive."))
            }
            if values.volumeIsReadOnly != true { folder.libraryID = try ExternalStorageIdentity.register(root: url) }
            try Self.validate(folders + [folder])
            try link(folder, to: url, owned: false)
            do { try save(folders + [folder]) } catch { unlink(folder); throw error }
            mounted[folder.id] = url
        } catch { url.stopAccessingSecurityScopedResource(); throw error }
        publishOpened()
        refreshSteam()
        LogStore.shared.log("[external] added \(letter.uppercased()): \(name) -> \(url.path)")
    }

    /// Forgets a folder. Its files stay on the drive; the library entries that
    /// start programs on it (and its Steam games' entries) are removed.
    @MainActor func remove(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        guard wine_process_is_running() == 0, GameMover.shared.moving == nil,
              !SteamOwnedLibrary.shared.hasStorageWork, !GameMover.storeBusy else {
            LogStore.shared.log("[external] drive kept while a game, download or cloud operation uses storage")
            return
        }
        do { try save(folders.filter { $0.id != id }) }
        catch { LogStore.shared.log("[external] drive registration could not be removed"); return }
        let prefix = "External/\(folder.name)/"
        let library = LibraryModel.shared
        for entry in library.entries where entry.relativePath.hasPrefix(prefix) {
            if let appID = entry.steamAppID { library.removeSteam(appID: appID) } else { library.remove(entry.id) }
        }
        unlink(folder)
        mounted.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        publishOpened()
        refreshSteam()
        Task { @MainActor in SteamGamesModel.shared.refresh() }
        LogStore.shared.log("[external] removed \(folder.name)")
    }

    private func link(_ folder: ExternalFolder, to url: URL, owned: Bool) throws {
        let fm = FileManager.default
        for container in [Self.linkRoot, Self.dosdevices] {
            try fm.createDirectory(at: container, withIntermediateDirectories: true)
            guard try fm.attributesOfItem(atPath: container.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw ExternalStorageError.mappingConflict
            }
        }
        let links = [Self.linkRoot.appendingPathComponent(folder.name), Self.dosdevices.appendingPathComponent(folder.letter + ":")]
        for path in links { try ExternalStorageMapping.validate(path, root: url, owned: owned) }
        for path in links { try ExternalStorageMapping.replace(path, root: url, owned: owned) }
    }

    private func unlink(_ folder: ExternalFolder) {
        // Only links are removed, never what they point at.
        for path in [Self.linkRoot.appendingPathComponent(folder.name).path,
                     Self.dosdevices.appendingPathComponent(folder.letter + ":").path] {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// The real roots of the folders opened this launch.
    var roots: [(name: String, path: String)] {
        folders.compactMap { f in mounted[f.id].map { (f.name, $0.resolvingSymlinksInPath().path) } }
    }
}

/// Games already on an external folder: the programs that look like a game's
/// own executable, a few folders deep. Steam libraries are left to Steam.
enum ExternalGameScan {
    private static let skipNames = ["unins", "setup", "install", "redist", "vcredist", "vc_redist", "dxsetup", "directx",
                                    "dotnet", "crash", "report", "update", "patch", "launcherhelper", "helper", "cef",
                                    "touchup", "easyanticheat", "battleye", "ue4prereq", "prereq", "config", "settings"]
    private static let skipFolders: Set<String> = ["steamapps", "_commonredist", "commonredist", "redist",
                                                   "redistributables", "directx", "dotnet", "vcredist", "__installer", "windows", "system32",
                                                   "$recycle.bin", "system volume information", "engine", "node_modules"]

    /// Every subfolder is searched, within a budget of folders and time so a
    /// huge drive still returns.
    static func scan(_ root: URL) -> [URL] {
        var found: [URL] = [], budget = Budget()
        walk(root, depth: 40, into: &found, budget: &budget)
        return found
    }

    private struct Budget { var folders = 0; let deadline = Date().addingTimeInterval(20) }

    private static func walk(_ folder: URL, depth: Int, into found: inout [URL], budget: inout Budget) {
        budget.folders += 1
        guard found.count < 1000, budget.folders < 50_000, Date() < budget.deadline, let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) else { return }
        for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = item.lastPathComponent.lowercased()
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if depth > 0, !skipFolders.contains(name), !item.isSymlink { walk(item, depth: depth - 1, into: &found, budget: &budget) }
            } else if item.pathExtension.lowercased() == "exe", !skipNames.contains(where: { name.hasPrefix($0) || name.contains("_" + $0) || name.contains("-" + $0) }) {
                found.append(item)
            }
        }
    }
}

private extension URL {
    var isSymlink: Bool { (try? resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true }
}

/// Lists the games found on one external folder and adds the chosen ones.
struct ExternalGamesSheet: View {
    let folder: ExternalFolder
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = LibraryModel.shared
    @State private var found: [URL]?
    @State private var chosen: Set<URL> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Group {
                    if let found {
                        if found.isEmpty { Text("No games found. Steam games on this drive show up in the Steam section.").foregroundStyle(.secondary) }
                        ForEach(found, id: \.self) { url in
                            let added = isAdded(url)
                            Button { if chosen.contains(url) { chosen.remove(url) } else { chosen.insert(url) } } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(url.deletingPathExtension().lastPathComponent)
                                        Text(String(url.path.dropFirst(root.path.count + 1))).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if added { Text("Added").foregroundStyle(.secondary) }
                                    else if chosen.contains(url) { Image(systemName: "checkmark") }
                                }
                            }
                            .disabled(added)
                        }
                    } else {
                        HStack { ProgressView(); Text("Looking for games") }
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }.listRowBackground(DeckAppearance.shared.palette().surface)
            }
            .modifier(DeckFormSkin())
            .navigationTitle(folder.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(LF("Add %@", String(describing: (chosen.count)))) { add() }.disabled(chosen.isEmpty) }
            }
        }
        .task {
            let root = root
            found = await Task.detached(priority: .userInitiated) { ExternalGameScan.scan(root) }.value
        }
    }

    private func isAdded(_ url: URL) -> Bool {
        guard let relative = LibraryModel.relativeToDrive(url) else { return false }
        return library.entries.contains { $0.relativePath.caseInsensitiveCompare(relative) == .orderedSame }
    }

    private func add() {
        var failed: [String] = []
        for url in chosen.sorted(by: { $0.path < $1.path }) {
            do {
                var entry = try LibraryModel.inspect(url)
                // A program's own name is often generic: use its folder's.
                let parent = url.deletingLastPathComponent()
                if parent.path != root.path { entry.title = parent.lastPathComponent }
                library.save(entry)
            } catch { failed.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        LogStore.shared.log("[external] added games=\(chosen.count - failed.count) from \(folder.name)")
        if failed.isEmpty { dismiss() } else { error = failed.joined(separator: "\n"); chosen = [] }
    }
}

/// Settings › External drives.
struct ExternalDrivesSection: View {
    @ObservedObject private var drives = ExternalDrives.shared
    @State private var picking = false
    @State private var error: String?
    @State private var scanning: ExternalFolder?
    @State private var removing: ExternalFolder?

    var body: some View {
        Section {
            ForEach(drives.folders) { folder in
                HStack {
                    Text(folder.letter.uppercased() + ":").font(.body.monospaced())
                    Text(folder.name)
                    Spacer()
                    Text(drives.mounted[folder.id] == nil ? L("Not connected") : L("Connected")).foregroundStyle(.secondary)
                }
                .swipeActions { Button("Remove", role: .destructive) { removing = folder } }
                if drives.mounted[folder.id] != nil {
                    Button("Find games on \(folder.name)") { scanning = folder }
                }
            }
            Button("Add drive or folder") { picking = true }
            if !drives.folders.isEmpty {
                Picker("Install Steam games on", selection: Binding(
                    get: { drives.folders.first { $0.steamInstalls == true }?.id },
                    set: { drives.setSteamInstalls($0) })) {
                    Text("This iPhone").tag(UUID?.none)
                    ForEach(drives.folders) { Text($0.name).tag(UUID?.some($0.id)) }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        } header: { Text("External drives") } footer: {
            Text("Pick a folder on a USB or SSD drive, or a whole drive that already has games on it. Windows sees it as a drive letter and as C:\\External\\<name>. Find games adds the games on it to the library; Steam libraries on it (steamapps or SteamLibrary) show up in the Steam section. Install Steam games on picks where new Steam downloads go by default (each install can still pick another place); on a drive they go into <name>\\SteamLibrary. Unplugging the drive while a game runs will close it. Restart Madeira after adding a folder for Windows to list the new drive.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                try drives.add(try result.get()); error = nil
                SteamGamesModel.shared.refresh()
                // Offer the games already on it.
                scanning = drives.folders.last
            } catch { self.error = error.localizedDescription }
        }
        .confirmationDialog(LF("Remove %@?", String(describing: (removing?.name ?? ""))), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { folder in
            Button("Remove", role: .destructive) { drives.remove(folder.id) }
        } message: { _ in
            Text("Madeira forgets this drive and removes its games from the library. The files on the drive are kept.")
        }
        .sheet(item: $scanning) { folder in
            if let root = drives.mounted[folder.id] { ExternalGamesSheet(folder: folder, root: root.resolvingSymlinksInPath()) }
        }
    }
}

/// Shared by moves, updates and uninstalls. A disconnected external drive
/// must never be mistaken for an empty install in the local Wine prefix.
enum StoreFiles {
    static let containers: Set<String> = [
        "games", "gog games", "epic games", "ea games", "origin games", "itch", "itch.io",
        "program files", "program files (x86)", "common files", "programdata", "windows", "users",
        "external", "madeira-games", "madeira downloads", "steam", "steam client", "steam client32",
        "steamlibrary", "steamapps", "common", "downloading", "library", "programs", "appdata", "local"
    ]

    static func isGameFolder(_ folder: String) -> Bool {
        guard !folder.contains("\\"), let parts = try? ExternalStoragePath.components(folder),
              let leaf = parts.last, !containers.contains(leaf.lowercased()) else { return false }
        let external = parts[0].lowercased() == "external"
        if external && (parts[0] != "External" || parts.count < 3) { return false }
        let path = parts.dropFirst(external ? 2 : 0).map { $0.lowercased() }
        guard !path.contains("steamapps"), path.first != "windows" else { return false }
        if path.first == "users" {
            return path.count >= 6 && Array(path[2...4]) == ["appdata", "local", "programs"]
        }
        return true
    }

    static func url(_ folder: String) throws -> URL {
        guard isGameFolder(folder) else { throw ExternalStorageError.unsafePath }
        if folder.hasPrefix("External/") { return try ExternalDrives.nativeURL(folder, write: true) }
        return try ExternalStoragePath.native(folder, root: MadeiraDock.drive)
    }

    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased() + "/", y = b.lowercased() + "/"
        return x.hasPrefix(y) || y.hasPrefix(x)
    }

    @MainActor static func requireExclusive(_ folder: String, owner: LibraryEntry) throws {
        let other = LibraryModel.shared.entries.contains { entry in
            entry.id != owner.id && overlaps(folder, entry.relativePath)
        }
        let epic = EpicLibrary.shared.installed.contains { $0.key != owner.epicAppName && overlaps(folder, $0.value.folder) }
        let gog = GOGLibrary.shared.installed.contains { $0.key != owner.gogProductID && overlaps(folder, $0.value.folder) }
        let ea = EALibrary.shared.installed.contains { $0.key != owner.eaOfferID && overlaps(folder, $0.value.folder) }
        let itch = ItchLibrary.shared.installed.contains { $0.key != owner.itchGameID && overlaps(folder, $0.value.folder) }
        guard !other, !epic, !gog, !ea, !itch else { throw ExternalStorageError.unsafePath }
    }

    static func remove(_ urls: [URL]) async throws {
        try await Task.detached(priority: .utility) {
            for url in urls {
                do { try FileManager.default.removeItem(at: url) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            }
        }.value
    }
}

/// Moves an installed game between this device and external drives: copies
/// it, checks the copy, then deletes the original. A failed or cancelled move
/// removes the partial copy and leaves the original as it was.
@MainActor final class GameMover: ObservableObject {
    static let shared = GameMover()
    /// The entry being moved, and how far along (0...1).
    @Published private(set) var moving: UUID?
    static var speedShown: Bool { MadeiraConfig.flag("MADEIRA_MOVE_SPEED") }
    private var startedAt: Date?
    var detailText: String? {
        guard let startedAt, progress > 0, progress < 1 else { return nil }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed > 1 else { return nil }
        return String(format: "预计还需 %.0f 秒", elapsed * (1 - progress) / progress)
    }
    @Published private(set) var progress = 0.0

    struct Failure: LocalizedError { let errorDescription: String? }

    /// What a non-Steam entry's move takes along: the program's folder, or the
    /// folder above it when the program sits in a bin/Win64-style subfolder.
    static func gameFolder(_ relativePath: String) -> String {
        var parts = relativePath.split(separator: "/").map(String.init).dropLast()
        let inner: Set<String> = ["bin", "bin32", "bin64", "binaries", "win32", "win64", "x86", "x64", "x86_64", "system", "game", "release", "shipping"]
        while parts.count > 1, inner.contains(parts.last!.lowercased()),
              StoreFiles.isGameFolder(parts.dropLast().joined(separator: "/")) {
            parts = parts.dropLast()
        }
        let folder = parts.joined(separator: "/")
        return StoreFiles.isGameFolder(folder) ? folder : ""
    }

    /// Where a library entry is now (a drive name, or "This iPhone").
    static func place(_ relativePath: String) -> String {
        ExternalDrives.driveName(library: relativePath) ?? "This iPhone"
    }

    static var storeBusy: Bool {
        EpicLibrary.shared.storageBusy || GOGLibrary.shared.storageBusy || EALibrary.shared.storageBusy ||
            ItchLibrary.shared.storageBusy || EpicCloud.shared.isBusy
    }

    private func recordMove(_ entry: LibraryEntry, folder: String) throws {
        if let id = entry.epicAppName { try EpicLibrary.shared.installMoved(id, to: folder) }
        else if let id = entry.gogProductID { try GOGLibrary.shared.installMoved(id, to: folder) }
        else if let id = entry.eaOfferID { try EALibrary.shared.installMoved(id, to: folder) }
        else if let id = entry.itchGameID { try ItchLibrary.shared.installMoved(id, to: folder) }
    }

    func move(_ entry: LibraryEntry, toSteamLibrary target: String? = nil, toRoot root: String? = nil) async throws -> LibraryEntry {
        guard moving == nil else { throw Failure(errorDescription: L("Another game is being moved.")) }
        guard wine_process_is_running() == 0 else { throw Failure(errorDescription: L("Close the running game first.")) }
        guard !SteamOwnedLibrary.shared.hasStorageWork else { throw Failure(errorDescription: L("Wait for downloads and cloud operations to finish.")) }
        let original = entry
        var entry = entry
        var relocation: (from: String, to: String)?
        var steamSource: (appID: Int, folder: String, library: URL)?
        var items: [(from: URL, to: URL)] = []
        var newPath: String
        if let appID = entry.steamAppID {
            guard SteamOwnedLibrary.shared.downloads[appID] == nil else { throw Failure(errorDescription: L("Wait for the download to finish or cancel it first.")) }
            guard let target, let game = SteamGamesModel.shared.games.first(where: { $0.id == appID }) else {
                throw Failure(errorDescription: L("Steam does not list this game as installed."))
            }
            guard game.library.caseInsensitiveCompare(target) != .orderedSame else { return entry }
            guard SteamInstallPaths.isManaged(library: target) else { throw ExternalStorageError.invalidRecord }
            let source = try ExternalDrives.nativeURL(game.library, write: true)
            try SteamInstallFiles.validateMove(appID: appID, folderName: game.installDir, steamApps: source)
            steamSource = (appID, game.installDir, source)
            let fromGame = try ExternalStoragePath.native("common/" + game.installDir, root: source)
            let toGame = try ExternalDrives.nativeURL(target + "/common/" + game.installDir, write: true)
            items.append((fromGame, toGame))
            let manifest = "/appmanifest_\(appID).acf"
            items.append((try ExternalDrives.nativeURL(game.library + manifest, write: true),
                          try ExternalDrives.nativeURL(target + manifest, write: true)))
            let journal = "downloading/\(appID)"
            let fromJournal = try ExternalDrives.nativeURL(game.library + "/" + journal, write: true)
            if FileManager.default.fileExists(atPath: fromJournal.path) {
                items.append((fromJournal, try ExternalDrives.nativeURL(target + "/" + journal, write: true)))
            }
            newPath = target + "/common/" + game.installDir
        } else {
            guard let root else { throw Failure(errorDescription: L("Choose where to move the game.")) }
            guard ExternalDrives.shared.gameTargets.contains(where: { $0.root == root }) else { throw ExternalStorageError.invalidRecord }
            // A store knows the precise root, even when the exe is several levels down.
            let folder: String?
            if let id = entry.epicAppName { folder = EpicLibrary.shared.installed[id]?.folder }
            else if let id = entry.gogProductID { folder = GOGLibrary.shared.installed[id]?.folder }
            else if let id = entry.eaOfferID { folder = EALibrary.shared.installed[id]?.folder }
            else if let id = entry.itchGameID {
                // A pending installer script embeds the current Windows path.
                guard ItchLibrary.shared.installed[id]?.setup == nil else { throw Failure(errorDescription: L("This game's folder cannot be moved.")) }
                folder = ItchLibrary.shared.installed[id]?.folder
            } else { folder = Self.gameFolder(entry.relativePath) }
            guard let folder, StoreFiles.isGameFolder(folder),
                  entry.relativePath.lowercased().hasPrefix(folder.lowercased() + "/") else {
                throw Failure(errorDescription: L("This game's folder cannot be moved."))
            }
            guard !Self.storeBusy else { throw Failure(errorDescription: L("Wait for downloads and cloud operations to finish.")) }
            try StoreFiles.requireExclusive(folder, owner: entry)
            let dest = root + "/" + (folder as NSString).lastPathComponent
            guard dest.caseInsensitiveCompare(folder) != .orderedSame else { return entry }
            guard !StoreFiles.overlaps(folder, dest) else { throw ExternalStorageError.unsafePath }
            try StoreFiles.requireExclusive(dest, owner: entry)
            items.append((try StoreFiles.url(folder), try StoreFiles.url(dest)))
            relocation = (folder, dest)
            newPath = dest + entry.relativePath.dropFirst(folder.count)
            if let working = entry.workingDirectory {
                let old = ItchSetup.windowsPath(folder), new = ItchSetup.windowsPath(dest)
                if working.caseInsensitiveCompare(old) == .orderedSame || working.lowercased().hasPrefix(old.lowercased() + "\\") {
                    entry.workingDirectory = new + working.dropFirst(old.count)
                }
            }
        }
        if let name = ExternalDrives.driveName(library: newPath), !ExternalDrives.isConnected(name) {
            throw Failure(errorDescription: LF("%@ is not connected.", String(describing: (name))))
        }
        let copy = items.map { (from: $0.from.resolvingSymlinksInPath(), to: $0.to) }

        moving = entry.id; progress = 0
        startedAt = Date()
        MoveBackground.shared.started(entry.title)
        defer { moving = nil; MoveBackground.shared.ended() }
        LogStore.shared.log("[move] \(entry.title): \(entry.relativePath) -> \(newPath)")
        try await Task.detached(priority: .userInitiated) {
            try Self.copyAndVerify(copy) { fraction in
                Task { @MainActor in GameMover.shared.progress = fraction; MoveBackground.shared.progress(fraction) }
            }
        }.value
        entry.relativePath = newPath
        do {
            if let steamSource {
                try SteamInstallFiles.validateMove(appID: steamSource.appID, folderName: steamSource.folder, steamApps: steamSource.library)
            }
            if let relocation {
                try StoreFiles.requireExclusive(relocation.from, owner: original)
                try recordMove(entry, folder: relocation.to)
            }
            do {
                try LibraryModel.shared.saveMoved(entry, from: original.relativePath)
            } catch {
                if let relocation { try recordMove(original, folder: relocation.from) }
                throw error
            }
        } catch {
            // Both copies are intact if persisting the move fails.
            LogStore.shared.log("[move] paths could not be saved: \(error.localizedDescription)", level: .error)
            throw error
        }
        await Task.detached(priority: .utility) { Self.removeSources(copy) }.value
        if let appID = entry.steamAppID, let target {
            SteamOwnedLibrary.shared.installMoved(appID, to: target)
            if newPath.hasPrefix("External/") { ExternalDrives.shared.refreshSteam() }
            SteamGamesModel.shared.refresh()
        }
        LogStore.shared.log("[move] done \(entry.title)")
        return entry
    }

    /// Copies one file in 8 MB pieces, reporting each piece, so a large file
    /// moves the progress bar too.
    nonisolated private static func copyFile(_ from: URL, to: URL, copied: (Int64) -> Void) throws {
        guard FileManager.default.createFile(atPath: to.path, contents: nil) else {
            throw Failure(errorDescription: LF("Could not write %@.", String(describing: (to.lastPathComponent))))
        }
        let input = try FileHandle(forReadingFrom: from), output = try FileHandle(forWritingTo: to)
        defer { try? input.close(); try? output.close() }
        while true {
            let chunk = try autoreleasepool { try input.read(upToCount: 8 << 20) } ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            copied(Int64(chunk.count))
        }
        try output.synchronize()
    }

    nonisolated private static func copyAndVerify(_ items: [(from: URL, to: URL)], progress: @escaping (Double) -> Void) throws {
        let fm = FileManager.default
        func files(_ url: URL) -> [(URL, Int64)] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
            if !isDir.boolValue { return [(url, Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))] }
            // Any folder that cannot be read fails the move: a skipped folder
            // would be missing from the copy and then deleted with the original.
            var out: [(URL, Int64)] = [], unreadable: URL?
            let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) { failed, _ in
                unreadable = failed; return false
            }
            while let item = walker?.nextObject() as? URL {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                if values?.isRegularFile == true { out.append((item, Int64(values?.fileSize ?? 0))) }
                else if values?.isDirectory != true { unreadable = item; break }
            }
            if let unreadable { failure = LF("Could not read %@.", String(describing: (unreadable.lastPathComponent))) }
            return out
        }
        var failure: String?
        let sources = items.map { files($0.from) }
        if let failure { throw Failure(errorDescription: failure) }
        let total = sources.flatMap { $0 }.reduce(Int64(0)) { $0 + $1.1 }
        guard !sources.isEmpty, !(sources.first?.isEmpty ?? true) else { throw Failure(errorDescription: L("The game's files were not found.")) }
        for item in items where fm.fileExists(atPath: item.to.path) {
            throw Failure(errorDescription: LF("%@ already exists there.", String(describing: (item.to.lastPathComponent))))
        }
        if let parent = items.first?.to.deletingLastPathComponent() {
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
            // FAT32 holds no file of 4 GB or more.
            let largest = sources.flatMap { $0 }.map(\.1).max() ?? 0
            if let type = parent.fileSystemType?.lowercased(), ["msdos", "fat", "fat32", "vfat"].contains(type), largest >= 1 << 32 {
                throw Failure(errorDescription: L("This drive is formatted FAT32, which cannot hold this game's files over 4 GB. Use an exFAT or APFS drive."))
            }
            if let free = parent.freeSpace, free < total + 256 << 20 {
                throw Failure(errorDescription: LF("Not enough free space: %@ needed.", String(describing: (ByteCountFormatter.string(fromByteCount: total, countStyle: .file)))))
            }
        }
        var done: Int64 = 0, lastReport = Date.distantPast
        do {
            for (index, item) in items.enumerated() {
                let base = item.from.path
                for (file, size) in sources[index] {
                    let relative = file.path == base ? "" : String(file.path.dropFirst(base.count + 1))
                    let dest = relative.isEmpty ? item.to : item.to.appendingPathComponent(relative)
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try copyFile(file, to: dest) { bytes in
                        done += bytes
                        if Date().timeIntervalSince(lastReport) > 0.2 { lastReport = Date(); progress(total > 0 ? Double(done) / Double(total) : 1) }
                    }
                    let copied = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                    guard copied == size else { throw Failure(errorDescription: LF("The copy of %@ does not match.", String(describing: (file.lastPathComponent)))) }
                }
            }
            // Check the whole copy before anything is deleted.
            for (index, item) in items.enumerated() {
                func listing(_ list: [(URL, Int64)], base: URL) -> [String: Int64] {
                    Dictionary(list.map { (String($0.0.path.dropFirst(base.path.count)), $0.1) }, uniquingKeysWith: { a, _ in a })
                }
                let copied = listing(files(item.to), base: item.to)
                // The original is listed again, in case it changed or was only partly read.
                let original = listing(files(item.from), base: item.from)
                guard failure == nil, copied == original, original == listing(sources[index], base: item.from) else {
                    throw Failure(errorDescription: LF("The copy is incomplete (%@ of %@ files).", String(describing: (copied.count)), String(describing: (original.count))))
                }
            }
        } catch {
            for item in items { try? fm.removeItem(at: item.to) }
            throw error
        }
        progress(1)
        LogStore.shared.log("[move] copied and checked files=\(sources.reduce(0) { $0 + $1.count }) bytes=\(total)")
    }

    nonisolated private static func removeSources(_ items: [(from: URL, to: URL)]) {
        let fm = FileManager.default
        // The copy is already checked, so the move stands; a source that cannot be
        // removed (read-only or busy files) is logged rather than left unexplained,
        // because it keeps using the old drive's space.
        for item in items {
            do { try fm.removeItem(at: item.from) }
            catch { LogStore.shared.log("[move] copied, but the original \(item.from.lastPathComponent) could not be removed: \(error.localizedDescription)") }
        }
    }
}

/// Game details › Location: where the game is and Move to.
struct GameMoveSection: View {
    @Binding var entry: LibraryEntry
    @ObservedObject private var mover = GameMover.shared
    @ObservedObject private var drives = ExternalDrives.shared
    @State private var error: String?
    /// "120 GB free of 500 GB" for each place, by its library or root.
    @State private var sizes: [String: String] = [:]

    var body: some View {
        let here = GameMover.place(entry.relativePath)
        let steam = entry.steamAppID != nil
        let targets: [(name: String, value: String)] = steam ? drives.steamTargets.map { ($0.name, $0.library) } : drives.gameTargets.map { ($0.name, $0.root) }
        Section {
            LabeledContent("Installed on", value: here)
            if mover.moving == entry.id {
                ProgressView(value: mover.progress) { Text("Moving") } currentValueLabel: { Text("\(Int(mover.progress * 100))%") }
            } else if targets.count > 1 {
                Menu("Move to") {
                    ForEach(targets.filter { $0.name != here }, id: \.value) { target in
                        Button { start(target.value, steam: steam) } label: {
                            Text(target.name)
                            if let size = sizes[target.value] { Text(size) }
                        }
                    }
                }
                .disabled(mover.moving != nil)
            }
            if let error { Text(error).foregroundStyle(.red) }
        } header: { Text("Install Location") } footer: {
            Text("Moving copies the game, checks the copy, then deletes the original. Keep the drive connected until it finishes.")
        }
        .task(id: targets.map(\.value).joined()) {
            let drive = LibraryModel.drive
            var next: [String: String] = [:]
            for target in targets {
                let url = drive.appendingPathComponent(target.value)
                let free = url.freeSpace
                let total = url.volumeTotal
                let f = ByteCountFormatter.string(fromByteCount: free ?? 0, countStyle: .file)
                next[target.value] = switch (free, total) {
                case let (_?, total?): LF("%@ free of %@", String(describing: (f)), String(describing: (ByteCountFormatter.string(fromByteCount: total, countStyle: .file))))
                case (_?, nil): "\(f) free"
                default: nil
                }
            }
            sizes = next
        }
    }

    private func start(_ value: String, steam: Bool) {
        error = nil
        Task {
            do { entry = try await GameMover.shared.move(entry, toSteamLibrary: steam ? value : nil, toRoot: steam ? nil : value) }
            catch { self.error = error.localizedDescription }
        }
    }
}

extension URL {
    /// The volume's file system ("exfat", "msdos", "apfs", ...), or nil.
    var fileSystemType: String? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        return withUnsafeBytes(of: info.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
    /// Total bytes of the volume holding this path (statfs), or nil.
    var volumeTotal: Int64? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        if let total = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity, total > 0 { return Int64(total) }
        var info = statfs()
        if statfs(url.path, &info) == 0, info.f_blocks > 0 { return Int64(info.f_blocks) * Int64(info.f_bsize) }
        return nil
    }
}

/// A move shown by iOS like a Steam download (SteamDownloadBackground.swift):
/// on iOS 26 and later a continued-processing task with the move's progress,
/// which also keeps Madeira running if it leaves the foreground. Its
/// identifier "<bundle id>.download.move" is covered by Info.plist's
/// `.download.*` entry.
@MainActor final class MoveBackground {
    static let shared = MoveBackground(suffix: "move")
    /// The batch uninstall's task ("<bundle id>.download.uninstall"); the batch
    /// move uses `shared` too, held across its games with batchStarted.
    static let uninstall = MoveBackground(suffix: "uninstall")
    private let suffix: String
    private init(suffix: String) { self.suffix = suffix }
    private var task: AnyObject?
    private var registered = false
    private var title = ""
    private var fraction = 0.0
    /// A batch holds the task from its first game to its last: one game ending
    /// does not end it, so it is not lost when Madeira is in the background.
    private var batch = false
    private var batchDone = 0
    private var batchTotal = 1
    private var onExpire: (@MainActor () -> Void)?
    private var tag: String { suffix == "move" ? "move" : "batch-" + suffix }

    private var identifier: String? {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        return permitted.first { $0.hasSuffix(".download.*") }.map { String($0.dropLast()) + suffix }
    }

    func started(_ name: String) {
        guard !batch else { return }
        begin("Moving \(name)")
    }

    /// `onExpire` runs if iOS ends the task (or the user stops it from the system UI): the batch stops after its current game.
    func batchStarted(_ name: String, total: Int, onExpire: (@MainActor () -> Void)? = nil) {
        batch = true; batchDone = 0; batchTotal = max(1, total); self.onExpire = onExpire
        begin(name)
    }

    /// The batch moved on: `done` games are finished; `title` names the next.
    func batchStep(done: Int, title: String) {
        batchDone = done; self.title = title
        fraction = Double(done) / Double(batchTotal)
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(min(1, fraction) * 1000)
            task.updateTitle(title, subtitle: "Madeira")
        }
    }

    func batchEnded() {
        batch = false
        onExpire = nil
        finish()
    }

    private func begin(_ newTitle: String) {
        title = newTitle; fraction = 0
        guard #available(iOS 26.0, *), let identifier else { return }
        if !registered {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                MainActor.assumeIsolated { self?.attach(task) }
            }
            guard registered else { LogStore.shared.log("[\(tag)] background task refused"); return }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Madeira")
        request.strategy = .fail
        do { try BGTaskScheduler.shared.submit(request) } catch { LogStore.shared.log("[\(tag)] background task not submitted") }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard batch || GameMover.shared.moving != nil else { task.setTaskCompleted(success: true); return }
        self.task = task
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64(fraction * 1000)
        task.updateTitle(title, subtitle: "Madeira")
        let tag = self.tag, expire = onExpire
        task.expirationHandler = {
            LogStore.shared.log("[\(tag)] background time ended")
            Task { @MainActor in expire?() }
        }
    }

    func progress(_ value: Double) {
        fraction = batch ? (Double(batchDone) + min(1, value)) / Double(batchTotal) : value
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(min(1, fraction) * 1000)
            task.updateTitle(title, subtitle: "\(Int(min(1, fraction) * 100))% · Madeira")
        }
    }

    func ended() {
        guard !batch else { return }
        finish()
    }

    private func finish() {
        if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask { task.setTaskCompleted(success: true) }
        task = nil
    }
}
