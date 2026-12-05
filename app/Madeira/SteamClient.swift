import SwiftUI
import CryptoKit

/// The interactive Windows client has its own directory. Never start or update
/// the pinned client in SteamRuntimeFiles.relativeRoot used by Madeira Dock.
enum SteamClient {
    enum Architecture: String, CaseIterable { case x86 = "32", x64 = "64" }
    static let architectureKey = "mdeck.steam.architecture"
    static var architecture: Architecture {
        Architecture(rawValue: UserDefaults.standard.string(forKey: architectureKey) ?? "") ?? .x86
    }
    static let installerID = UUID(uuidString: "E11F2D61-367D-46D3-8521-AE5B97C36E14")!
    static let clientID = UUID(uuidString: "51DFB51A-09B1-4A41-9B55-613A652F7796")!
    static let installerPath = "Madeira/Installers/SteamSetup.exe"
    static let bootstrapPath = "Madeira/Installers/SteamBootstrap.exe"
    static var clientDirectory: String { architecture == .x86 ? SteamClient32Bootstrap.directory : "Program Files/Steam Client" }
    static var clientPath: String { clientDirectory + "/steam.exe" }
    static var windowsDirectory: String { "C:\\" + clientDirectory.replacingOccurrences(of: "/", with: "\\") }
    static var windowsExecutable: String { windowsDirectory + "\\Steam.exe" }
    // Both architectures and library games use the same global runtime profile.
    static let settingsWindowsExecutable = "C:\\Program Files\\Steam Client\\Steam.exe"
    static let clientArguments = "-no-cef-sandbox -cef-disable-gpu -console -nocrashmonitor -cef-disable-features=SegmentationPlatform,OptimizationTargetPrediction,OptimizationHints -language schinese"
    static let installerSHA256 = "7d3654531c32d941b8cae81c4137fc542172bfa9635f169cb392f245a0a12bcb"

    static func owns(_ entry: LibraryEntry) -> Bool {
        entry.id == installerID || entry.id == clientID
    }

    private static let installCacheLock = NSLock()
    private static var cachedFolderPath: String?
    private static var cachedFolderIno: UInt64 = 0
    private static var cachedFolderMtimeSec: Int = 0
    private static var cachedFolderMtimeNsec: Int = 0
    private static var cachedExecutableURL: URL?

    static func invalidateInstallCache() {
        installCacheLock.lock()
        cachedFolderPath = nil
        installCacheLock.unlock()
    }

    static var installed: Bool {
        executableURL != nil
    }

    /// Wine is case-insensitive, while the host drive may not be. NSIS writes
    /// Steam.exe and an updater can replace it with steam.exe.
    static var executableURL: URL? {
        guard let folder = try? destination(clientDirectory) else { return nil }
        let path = folder.path
        var st = stat()
        let hasStat = stat(path, &st) == 0
        if hasStat {
            installCacheLock.lock()
            if cachedFolderPath == path &&
                cachedFolderIno == st.st_ino &&
                cachedFolderMtimeSec == st.st_mtimespec.tv_sec &&
                cachedFolderMtimeNsec == st.st_mtimespec.tv_nsec {
                let hit = cachedExecutableURL
                installCacheLock.unlock()
                return hit
            }
            installCacheLock.unlock()
        }

        let resolved: URL? = {
            guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
            let folderPrefix = folder.resolvingSymlinksInPath().path + "/"
            return files.first { url in
                url.lastPathComponent.caseInsensitiveCompare("Steam.exe") == .orderedSame &&
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
                    url.resolvingSymlinksInPath().path.hasPrefix(folderPrefix)
            }
        }()

        if hasStat {
            installCacheLock.lock()
            cachedFolderPath = path
            cachedFolderIno = st.st_ino
            cachedFolderMtimeSec = st.st_mtimespec.tv_sec
            cachedFolderMtimeNsec = st.st_mtimespec.tv_nsec
            cachedExecutableURL = resolved
            installCacheLock.unlock()
        }
        return resolved
    }

    static func entry(install: Bool, appID: Int? = nil) -> LibraryEntry {
        let id = install ? installerID : clientID
        let path = install ? bootstrapPath : clientDirectory + "/" + (executableURL?.lastPathComponent ?? "Steam.exe")
        let saved = LibraryModel.shared.entries.first { $0.id == id }
        let global = LibraryModel.shared.entries.first { $0.id == clientID }
        let gameProfile = appID.flatMap { id in LibraryModel.shared.entries.first { $0.steamAppID == id } }
        let customized = gameProfile?.steamUseGlobalSettings == false ? gameProfile : nil
        var entry = customized ?? gameProfile ?? global ?? saved
            ?? LibraryEntry(title: install ? L("Steam installer") : "Steam", relativePath: path, bits: 32)
        if customized == nil, gameProfile != nil, let global { entry.inheritRuntimeSettings(from: global) }
        entry.id = id
        entry.relativePath = path
        entry.launchMode = "desktop"
        entry.startServices = true
        entry.steamClientAppID = appID
        entry.title = gameProfile?.title ?? (install ? L("Steam installer") : "Steam")
        entry.steamUseGlobalSettings = gameProfile?.steamUseGlobalSettings
        entry.steamSettingsPath = customized?.windowsPath ?? settingsWindowsExecutable
        // The global Steam runtime editor owns GameProfile's file. Legacy
        // inline lines must not reintroduce its old broad/4 GB overrides.
        if customized == nil { entry.config = nil }
        entry.steamAppID = nil
        entry.bigPicture = nil
        entry.workingDirectory = nil
        // The controller supplies NSIS's final /D argument internally.
        if install { entry.arguments = "" }
        else {
            entry.arguments = launchArguments(appID: appID)
            if let url = executableURL, let inspected = try? LibraryModel.inspect(url) {
                entry.bits = inspected.bits
            }
        }
        normalizeLaunch(&entry)
        return entry
    }

    /// The same editor/profile as a library game's settings, with Steam-wide scope.
    static var settingsEntry: LibraryEntry {
        var profile = LibraryModel.shared.entries.first { $0.id == clientID }
            ?? LibraryModel.shared.entries.first { $0.id == installerID }
            ?? LibraryEntry(title: "Steam", relativePath: clientDirectory + "/Steam.exe", bits: 32)
        profile.id = clientID; profile.relativePath = "Program Files/Steam Client/Steam.exe"
        profile.title = L("Steam settings")
        profile.steamAppID = nil; profile.steamClientAppID = nil; profile.steamSettingsPath = nil
        profile.steamUseGlobalSettings = nil
        profile.config = nil
        profile.arguments = extraArguments
        return profile
    }

    static let bigPictureKey = "mdeck.steam.bigPicture"
    static let argumentsKey = "mdeck.steam.arguments"

    static var bigPicture: Bool {
        UserDefaults.standard.object(forKey: bigPictureKey) as? Bool ?? true
    }

    static var extraArguments: String {
        UserDefaults.standard.string(forKey: argumentsKey)
            ?? LibraryModel.shared.entries.first { $0.id == clientID && $0.steamClientAppID == nil }?.arguments
            ?? clientArguments
    }

    static let x64SkipUpdateFlags = ["-noverifyfiles", "-norepairfiles", "-nobootstrapperupdate", "-skipinitialbootstrap"]

    private static func caseInsensitiveChild(_ name: String, in directory: URL) -> URL? {
        guard let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return nil }
        return children.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func readyX64Client(drive: URL) -> Bool {
        let driveRoot = drive.standardizedFileURL.resolvingSymlinksInPath()
        var current = driveRoot
        for component in ["Program Files", "Steam Client"] {
            guard let child = caseInsensitiveChild(component, in: current),
                  let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return false }
            current = child
        }
        let clientRoot = current.standardizedFileURL
        let requiredFiles = ["steamui.dll", "steamclient64.dll", "bin/cef/cef.win64/steamwebhelper.exe", "bin/cef/cef.win64/libcef.dll", "bin/cef/cef.win64/chrome_elf.dll"]
        for relativePath in requiredFiles {
            let components = relativePath.split(separator: "/").map(String.init)
            var file = clientRoot
            for (index, component) in components.enumerated() {
                guard let child = caseInsensitiveChild(component, in: file),
                      let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true else { return false }
                file = child
                if index < components.count - 1 && values.isDirectory != true { return false }
            }
            guard file.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(clientRoot.path + "/"),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
            if relativePath.caseInsensitiveCompare("bin/cef/cef.win64/steamwebhelper.exe") == .orderedSame {
                guard (try? SteamClient64Bootstrap.is64BitExecutable(at: file)) == true else { return false }
            }
        }
        return true
    }

    static func launchArguments(appID: Int? = nil, allowInstalledClientSkips: Bool = true) -> String {
        var arguments = compatibilityArguments(extraArguments)
        // The explicit preference owns the mode; the editable field cannot
        // silently override it or carry a stale game's launch request.
        arguments = removingLaunchRequests(arguments)
        let tokens = argumentTokens(arguments).map { $0.replacingOccurrences(of: "\"", with: "").lowercased() }
        if !tokens.contains("-language") && !tokens.contains(where: { $0.hasPrefix("-language=") }) {
            arguments += " -language schinese"
        }
        if appID != nil {
            arguments += " -silent"
        } else if bigPicture {
            arguments += " -gamepadui"
        }
        if architecture == .x86 {
            // The full matching Win32 client/CEF is already staged. Keep its
            // bootstrapper from migrating to Win64 during this launch.
            arguments += " -cef-force-32bit -nobootstrapperupdate -skipinitialbootstrap"
        } else if allowInstalledClientSkips && readyX64Client(drive: LibraryModel.drive) {
            let tokens = argumentTokens(arguments).map { $0.replacingOccurrences(of: "\"", with: "").lowercased() }
            let forcesUpdate = tokens.contains("-verifyfiles") || tokens.contains("-forcesteamupdate")
            if !forcesUpdate {
                for flag in x64SkipUpdateFlags where !tokens.contains(flag) { arguments += " " + flag }
            }
        }
        if let appID, appID > 0, UInt64(appID) < UInt64(UInt32.max) {
            arguments += " -applaunch \(appID)"
            if let game = LibraryModel.shared.entries.first(where: { $0.steamAppID == appID }), !game.arguments.isEmpty {
                arguments += " " + game.arguments
            }
        }
        return arguments
    }

    private static func argumentTokens(_ value: String) -> [String] {
        // Keep each token's original quotes and escapes. A quoted path with
        // spaces must survive, while stale launch selectors must not leak
        // from the previous game into a fresh client launch.
        var tokens: [String] = [], token = "", quoted = false, slashes = 0
        for character in value {
            if character == "\"", slashes % 2 == 0 { quoted.toggle() }
            if character.isWhitespace && !quoted {
                if !token.isEmpty { tokens.append(token); token = "" }
            } else { token.append(character) }
            slashes = character == "\\" ? slashes + 1 : 0
        }
        if !token.isEmpty { tokens.append(token) }
        return tokens
    }

    private static func removingLaunchRequests(_ value: String) -> String {
        let tokens = argumentTokens(value)
        var kept: [String] = [], skip = false
        for token in tokens {
            if skip { skip = false; continue }
            let key = token.replacingOccurrences(of: "\"", with: "").lowercased()
            if key == "-applaunch" { skip = true; continue }
            if key == "-cef-force-32bit" { continue }
            if ["-bigpicture", "-gamepadui", "-silent"].contains(key) || key.hasPrefix("steam://") { continue }
            kept.append(token)
        }
        return kept.joined(separator: " ")
    }

    /// One controller owns the setup process and its successor. It preserves
    /// the server/JIT session instead of trying to initialize a second one.
    static func normalizeLaunch(_ entry: inout LibraryEntry) {
        guard entry.id == installerID else { return }
        entry.relativePath = bootstrapPath
        entry.arguments = ""
        entry.launchMode = "direct"
        entry.startServices = false
    }

    /// Native child spawning already supports an image-specific argument rule.
    /// Installers and Steam's updater otherwise launch steam.exe without the
    /// compatibility flags used by the home button. Preserve Steam-specific
    /// extra options while always supplying the required compatibility flags.
    static func configureSession(_ entry: LibraryEntry) {
        unsetenv("MADEIRA_CHILD_ARGS_FIRST")
        unsetenv("MADEIRA_CEF_HEADLESS")
        guard owns(entry) || entry.desktop == true else { return }
        SteamClientRuntimeFailure.beginRun()
        // The initial controller remains a direct process, but this session
        // will present Steam through explorer's desktop after setup completes.
        setenv("MADEIRA_DESKTOP", "1", 1)
        // Rebuild from persistent global/game preferences each time. Reusing
        // the previous child rule can leak that game's flags to another game.
        let childArguments = launchArguments(
            appID: owns(entry) ? entry.steamClientAppID : nil,
            allowInstalledClientSkips: entry.id != installerID
        )
        setenv("MADEIRA_CHILD_ARGS", "steam.exe " + childArguments, 1)
        if owns(entry), entry.steamClientAppID != nil, entry.id != installerID, architecture == .x64 {
            setenv("MADEIRA_CEF_HEADLESS", "1", 1)
            LogStore.shared.log("[cef-mem-gate] headless Win64 Steam -applaunch active (MADEIRA_CEF_HEADLESS=1)")
        }
        // Desktop shortcuts may already contain -applaunch and game flags.
        // Steam options belong before that selector, not among game options.
        if entry.desktop == true { setenv("MADEIRA_CHILD_ARGS_FIRST", "1", 1) }
        LogStore.shared.log("[steam-installer] Steam child/restart compatibility arguments enabled")
        setenv("MADEIRA_STEAM_AUTOINSTALL", entry.id == installerID ? "1" : "0", 1)
        if entry.id == installerID {
            setenv("MADEIRA_STEAM_CONTROLLED_SETUP", "1", 1)
            setenv("MADEIRA_WAIT_CHILDREN", "1", 1)
        } else { unsetenv("MADEIRA_STEAM_CONTROLLED_SETUP") }
        let automation = getenv("MADEIRA_STEAM_AUTOINSTALL").map { String(cString: $0) } ?? "unset"
        LogStore.shared.log("[steam-autoinstall] configured=" + automation)
    }

    static func compatibilityArguments(_ value: String) -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return clientArguments }
        var result = value
        var tokens: [String] = [], token = "", quoted = false
        for character in value {
            if character == "\"" { quoted.toggle() }
            else if character.isWhitespace && !quoted {
                if !token.isEmpty { tokens.append(token); token = "" }
            } else { token.append(character) }
        }
        if !token.isEmpty { tokens.append(token) }
        for flag in ["-no-cef-sandbox", "-cef-disable-gpu"] {
            if !tokens.contains(where: { $0.caseInsensitiveCompare(flag) == .orderedSame }) { result += " " + flag }
        }
        return result
    }

    static func cancelPreparation() {
        guard let url = try? destination("Madeira/Installers/SteamBootstrap.cancel") else { return }
        try? Data("cancel\n".utf8).write(to: url, options: .atomic)
    }

    @MainActor static func prepareSelectedClient(_ selected: Architecture) async throws {
        guard selected == architecture, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw LibraryError.message(L("A session is already running."))
        }
        // Client preparation now installs a complete Win32 snapshot before a
        // Wine session. A fresh drive_c can exist without any registry yet.
        try prepareWindowsPrefix()
        if selected == .x64 { try await prepare64BitBootstrap() }
        else {
            try await SteamClient32Bootstrap.prepare(drive: LibraryModel.drive) { index, count in
                await MainActor.run {
                    DeckSteamLaunchPreparation.shared.clientPreparationProgress(
                        LF("Downloading 32-bit Steam (%@ of %@)…", String(index), String(count)),
                        fraction: Double(index - 1) / Double(count))
                }
            }
            LogStore.shared.log("[steam-client32] matching i386 Steam and CEF verified; updates pinned for this launch")
        }
        guard selected == architecture else {
            throw LibraryError.message(L("Steam architecture changed. Start Steam again."))
        }
        if installed { try registerClientPath() }
    }

    static func prepareWindowsPrefix() throws {
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw SteamRuntimeFiles.Failure.activeSession
        }
        let fm = FileManager.default, prefix = LibraryModel.prefix
        let names = ["system.reg", "user.reg"]
        let stamped = fm.fileExists(atPath: prefix.appendingPathComponent(".update-timestamp").path)
        let present = names.map { fm.fileExists(atPath: prefix.appendingPathComponent($0).path) }
        LogStore.shared.log("[steam-prefix] preflight stamped=\(stamped) system=\(present[0]) user=\(present[1]) source=wine-prefix")
        if !stamped {
            // The seeder extracts a whole template. Never run it over an
            // existing unstamped registry/account to make this check pass.
            guard !present.contains(true) else {
                LogStore.shared.log("[steam-prefix] existing unstamped registry preserved; template extraction refused")
                throw SteamRuntimeFiles.Failure.conflict
            }
            LogStore.shared.log("[steam-prefix] initializing fresh Windows environment before client preparation")
            madeira_seed_prefix_if_needed(prefix.path)
        }
        for name in names {
            let file = prefix.appendingPathComponent(name)
            guard fm.fileExists(atPath: file.path) else {
                LogStore.shared.log("[steam-prefix] registry missing after initialization: " + name)
                throw SteamRuntimeFiles.Failure.prefixMissing
            }
            let header = try FileHandle(forReadingFrom: file)
            defer { try? header.close() }
            let bytes = try header.read(upToCount: 64) ?? Data()
            guard String(decoding: bytes, as: UTF8.self).hasPrefix("WINE REGISTRY Version 2") else {
                LogStore.shared.log("[steam-prefix] registry header invalid; existing file preserved: " + name)
                throw SteamRuntimeFiles.Failure.prefixMissing
            }
        }
    }

    /// Discovery keys follow the selected client before a session starts.
    /// Preserve the previous hives; never alter login/cache/license values.
    static func registerClientPath() throws {
        try prepareWindowsPrefix()
        let fm = FileManager.default, prefix = LibraryModel.prefix
        let backup = UUID().uuidString
        var changes: [(URL, String, String)] = []
        for (name, machine) in [("system.reg", true), ("user.reg", false)] {
            let file = prefix.appendingPathComponent(name)
            guard fm.fileExists(atPath: file.path) else { throw SteamRuntimeFiles.Failure.prefixMissing }
            let old = try String(contentsOf: file, encoding: .utf8)
            let updated = try SteamRuntimeFiles.registry(old, machine: machine, rootWindowsPath: windowsDirectory, stale: { _ in true })
            if old != updated { changes.append((file, old, updated)) }
        }
        // Both hives parse before any mutation; roll back a partial write.
        for (file, _, _) in changes { try fm.copyItem(at: file, to: file.appendingPathExtension("steam-client-" + backup + ".bak")) }
        do {
            for (file, _, updated) in changes { try updated.write(to: file, atomically: true, encoding: .utf8) }
        } catch {
            for (file, old, _) in changes { try? old.write(to: file, atomically: true, encoding: .utf8) }
            throw error
        }
        LogStore.shared.log("[steam-prefix] Steam discovery paths registered for " + architecture.rawValue + "-bit client")
    }

    @MainActor static func prepare64BitBootstrap() async throws {
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw LibraryError.message(L("A session is already running."))
        }
        if let executable = executableURL, try SteamClient64Bootstrap.is64BitExecutable(at: executable) {
            LogStore.shared.log("[steam-client64] installed bootstrap verified as x86_64")
            return
        }
        LogStore.shared.log("[steam-client64] preparing verified Valve win64 bootstrap")
        try await SteamClient64Bootstrap.stage(drive: LibraryModel.drive)
        try Task.checkCancellation()
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw LibraryError.message(L("A session is already running."))
        }
        if let executable = executableURL {
            try SteamClient64Bootstrap.activate(drive: LibraryModel.drive, executable: executable)
            LogStore.shared.log("[steam-client64] migrated bootstrap to x86_64; existing account and game files preserved")
        } else {
            LogStore.shared.log("[steam-client64] win64 bootstrap staged for installer handoff")
        }
    }

    static func preparationStatus() -> DeckSteamSetupStatus? {
        guard architecture == .x64 else { return nil }
        guard let url = try? destination("Madeira/Installers/SteamBootstrap.state"),
              let data = try? Data(contentsOf: url), data.count < 1024,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var raw = winios_steam_setup_progress()
        winios_steam_setup_snapshot(&raw)
        return DeckSteamSetupStatus.decode(text, step: Int(raw.step), percent: Int(raw.percent), blocked: Int(raw.blocked))
    }

    /// Called after the ordinary session/JIT checks, before executable validation.
    static func prepare(_ entry: LibraryEntry) throws {
        guard owns(entry) else { return }
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw LibraryError.message(L("A session is already running."))
        }
        if entry.id == clientID {
            guard entry.relativePath.caseInsensitiveCompare(clientPath) == .orderedSame, installed else {
                throw LibraryError.message(L("Install Steam first, then use Start Steam."))
            }
            if architecture == .x64 {
                guard let executable = executableURL, try SteamClient64Bootstrap.is64BitExecutable(at: executable) else {
                    throw LibraryError.message(L("The Steam client is still 32-bit. Retry preparing the 64-bit client."))
                }
            } else if !SteamClient32Bootstrap.ready(drive: LibraryModel.drive) {
                throw LibraryError.message(L("The 32-bit Steam client could not be verified. Retry the download."))
            }
            try registerLibraries()
            return
        }
        guard architecture == .x64, entry.relativePath == bootstrapPath,
              let resource = Bundle.main.url(forResource: "SteamSetup", withExtension: "exe", subdirectory: "BundledInstallers") else {
            throw LibraryError.message(L("The bundled Steam installer is missing or damaged."))
        }
        _ = try SteamClient64Bootstrap.stagedImage(drive: LibraryModel.drive)
        let data = try Data(contentsOf: resource)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == installerSHA256 else {
            throw LibraryError.message(L("The bundled Steam installer is missing or damaged."))
        }
        let target = try destination(installerPath)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        guard let helper = Bundle.main.url(forResource: "SteamBootstrap", withExtension: "exe", subdirectory: "BundledInstallers") else {
            throw LibraryError.message(L("The Steam preparation controller is missing. Install a complete IPA."))
        }
        try Data(contentsOf: helper).write(to: destination(bootstrapPath), options: .atomic)
        try stageClientLaunch(entry)
        try stageInstallationLibraries()
        try prepareInstallationDirectory()
        for name in ["SteamBootstrap.state", "SteamBootstrap.state.tmp", "SteamBootstrap.cancel"] {
            let file = try destination("Madeira/Installers/" + name)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        winios_steam_setup_reset()
        LogStore.shared.log("[steam-installer] verified bundled setup; route=session-controller; installer UI covered; bits=32")
    }

    static func stagedLibrariesPath(_ section: String) -> String {
        "Madeira/Installers/SteamLibraries." + section + ".vdf"
    }

    /// Reuse the regular client's desktop/services command, not a bare Steam
    /// child of the non-GUI setup controller. All files stay outside NSIS's target.
    static func stageClientLaunch(_ installing: LibraryEntry) throws {
        var client = entry(install: false, appID: installing.steamClientAppID)
        client.relativePath = clientDirectory + "/Steam.exe"
        client.bits = 64 // the controller activates the verified Win64 image first
        guard let script = client.servicesScript else {
            throw LibraryError.message(L("The Steam desktop launch could not be prepared."))
        }
        let relative = String(client.servicesScriptPath.dropFirst(3)).replacingOccurrences(of: "\\", with: "/")
        let scriptFile = try destination(relative)
        try FileManager.default.createDirectory(at: scriptFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: scriptFile, options: .atomic)
        let command = "\"C:\\windows\\system32\\explorer.exe\" " + client.launchArguments
        guard command.utf16.count < 1023, !command.contains("\0"),
              let data = (command + "\0").data(using: .utf16LittleEndian) else {
            throw LibraryError.message(L("The Steam desktop launch could not be prepared."))
        }
        let staged = try destination("Madeira/Installers/SteamDesktop.command")
        try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: staged, options: .atomic)
    }

    private static var libraryRoots: [String] {
        MadeiraDock.steamLibraries(drive: LibraryModel.drive).compactMap { library in
            guard library.hasSuffix("/steamapps") else { return nil }
            return String(library.dropLast("/steamapps".count))
        }
    }

    /// NSIS requires an empty target. The controller installs these snapshots
    /// only after SteamSetup exits, before starting Steam in the same session.
    static func stageInstallationLibraries() throws {
        let paths = libraryRoots
        for section in ["config", "steamapps"] {
            let source = try destination(clientDirectory + "/" + section + "/libraryfolders.vdf")
            let existing = FileManager.default.fileExists(atPath: source.path) ? try Data(contentsOf: source) : nil
            let data = try ExternalSteamLibraries.add(paths: paths, to: existing)
            let staged = try destination(stagedLibrariesPath(section))
            try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: staged, options: .atomic)
        }
    }

    /// Recover Build 20's metadata-only target without deleting anything.
    /// Any actual installation/game content remains untouched and blocks setup.
    static func prepareInstallationDirectory() throws {
        let fm = FileManager.default
        let folder = try destination(clientDirectory)
        if fm.fileExists(atPath: folder.path) {
            let entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if !entries.isEmpty {
                for directory in entries {
                    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard ["config", "steamapps"].contains(directory.lastPathComponent.lowercased()),
                          values.isDirectory == true, values.isSymbolicLink != true else {
                        throw LibraryError.message(L("The Steam folder contains existing files but Steam.exe is missing. Preserve or move that folder before installing Steam."))
                    }
                    for file in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard file.lastPathComponent.lowercased() == "libraryfolders.vdf",
                              values.isRegularFile == true, values.isSymbolicLink != true else {
                            throw LibraryError.message(L("The Steam folder contains existing files but Steam.exe is missing. Preserve or move that folder before installing Steam."))
                        }
                    }
                }
                let backup = try destination("Madeira/Installers/SteamClient-metadata-" + UUID().uuidString + ".backup")
                try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: folder, to: backup)
                LogStore.shared.log("[steam-installer] preserved metadata-only target as " + backup.lastPathComponent)
            }
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Let Valve's interactive client see games downloaded by mdeck and the
    /// connected libraries too. Preserve its existing VDF entries.
    static func registerLibraries() throws {
        // A running client owns these files. A launch preflight registers again
        // after the session ends if a native download was finishing as it began.
        guard installed, wine_process_is_running() == 0, wineserver_is_running() == 0 else { return }
        let paths = libraryRoots
        for sub in ["config", "steamapps"] {
            let file = try destination(clientDirectory + "/" + sub + "/libraryfolders.vdf")
            let existing = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
            let data = try ExternalSteamLibraries.add(paths: paths, to: existing)
            if data != existing {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            }
        }
    }

    private static func destination(_ relative: String) throws -> URL {
        let root = LibraryModel.drive.resolvingSymlinksInPath().standardizedFileURL
        let target = root.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        guard target.path.hasPrefix(root.path + "/") else {
            throw LibraryError.message(L("The Steam installer folder must stay inside Madeira's drive_c."))
        }
        return target
    }
}

/// Global preferences shared by the home button, setup handoff and game cards.
struct SteamClientLaunchSettings: View {
    @AppStorage(SteamClient.bigPictureKey) private var bigPicture = true
    @State private var arguments = SteamClient.extraArguments
    @State private var invalidArguments = false

    var body: some View {
        Section {
            Toggle("Start Steam in Big Picture mode", isOn: $bigPicture)
            TextField("Steam launch arguments", text: $arguments, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onChange(of: arguments) { _, value in
                    invalidArguments = !LaunchArgumentText.valid(value)
                    if !invalidArguments { UserDefaults.standard.set(value, forKey: SteamClient.argumentsKey) }
                }
            if invalidArguments {
                Text("Use balanced double quotes, no control characters, and at most 64 launch arguments in 4 KB.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button("Reset Steam launch arguments") {
                arguments = SteamClient.clientArguments
                UserDefaults.standard.set(arguments, forKey: SteamClient.argumentsKey)
            }
        } header: { Text("Steam startup") } footer: {
            Text("These global options apply to Start Steam and games launched from the library. Required compatibility options are always included. Changes apply to the next session.")
            Text("The Steam interface defaults to Simplified Chinese. Game download language is configured separately under Account and Downloads.")
        }
    }
}

struct SteamClientView: View {
    var launch: (LibraryEntry) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        Button { launch(SteamClient.entry(install: false)) } label: {
                            Label("Start Steam", systemImage: "play.fill")
                        }
                        .disabled(!SteamClient.installed)
                        Button { launch(SteamClient.entry(install: true)) } label: {
                            Label("Run Steam installer", systemImage: "shippingbox")
                        }
                    } footer: {
                        Text("Missing components are prepared first. If Steam.exe exists in the client folder, it starts with compatibility options. Otherwise setup runs behind the progress screen, closes, and Steam starts in the same session.")
                    }
                    Section {
                        Text(SteamClient.windowsDirectory).font(.footnote.monospaced()).textSelection(.enabled)
                    } header: {
                        Text("Steam client folder")
                    } footer: {
                        Text("This folder is separate from Madeira Dock's pinned Steam components. Do not select Madeira Dock's Steam folder in the installer.")
                    }
                    Section {
                        Text("Starting the installer or Steam uses the same JIT setup as a game. In external script mode, run Madeira's script in StikDebug first. Steam compatibility on this device still needs testing.")
                    }
                }.listRowBackground(DeckAppearance.shared.palette().surface)
            }
            .modifier(DeckFormSkin())
            .navigationTitle("Steam")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}
