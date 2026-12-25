import SwiftUI
import CryptoKit

/// The interactive Windows client has its own directory. Never start or update
/// the pinned client in SteamRuntimeFiles.relativeRoot used by Madeira Dock.
enum SteamClient {
    enum Architecture: String, CaseIterable { case x86 = "32", x64 = "64" }
    static let architectureKey = "mdeck.steam.architecture"
    static var architecture: Architecture {
        Architecture(rawValue: ConfigPreferences.standard.string(forKey: architectureKey) ?? "") ?? .x86
    }
    static let installerID = UUID(uuidString: "E11F2D61-367D-46D3-8521-AE5B97C36E14")!
    static let clientID = UUID(uuidString: "51DFB51A-09B1-4A41-9B55-613A652F7796")!
    private static var verified64: SteamClient64Bootstrap.Verified?
    static var clientDirectory: String { architecture == .x86 ? SteamClient32Bootstrap.directory : "Program Files/Steam Client" }
    static var clientPath: String { clientDirectory + "/steam.exe" }
    static var windowsDirectory: String { "C:\\" + clientDirectory.replacingOccurrences(of: "/", with: "\\") }
    static var windowsExecutable: String { windowsDirectory + "\\Steam.exe" }
    // Both architectures and library games use the same global runtime profile.
    static let settingsWindowsExecutable = "C:\\Program Files\\Steam Client\\Steam.exe"
    static let clientArguments = "-no-cef-sandbox -cef-disable-gpu -console -nocrashmonitor -cef-disable-features=SegmentationPlatform,OptimizationTargetPrediction,OptimizationHints -language schinese"

    static func owns(_ entry: LibraryEntry) -> Bool {
        if entry.id == installerID || entry.id == clientID { return true }
        // A legacy shortcut can have its own UUID. Never hand its old setup
        // executable or the managed interactive client to the generic launcher.
        guard entry.steamAppID == nil, entry.desktop != true else { return false }
        let path = entry.relativePath.replacingOccurrences(of: "\\", with: "/").lowercased()
        return ["madeira/installers/steamsetup.exe", "madeira/installers/steambootstrap.exe",
                "madeira/installers/steam64.exe", "program files/steam client/steam.exe",
                "program files/steam client32/steam.exe"].contains(path)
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
        let id = clientID
        let path = (executableURL.map { $0.pathComponents.suffix(3).joined(separator: "/") }) ?? clientDirectory + "/Steam.exe"
        let saved = LibraryModel.shared.entries.first { $0.id == id }
        let global = LibraryModel.shared.entries.first { $0.id == clientID }
        let gameProfile = appID.flatMap { id in LibraryModel.shared.entries.first { $0.steamAppID == id } }
            .map { (try? $0.reloaded()) ?? $0 }
        let customized = gameProfile?.steamUseGlobalSettings == false ? gameProfile : nil
        var entry = customized ?? gameProfile ?? global ?? saved
            ?? LibraryEntry(title: "Steam", relativePath: path, bits: 32)
        if customized == nil, gameProfile != nil, let global { entry.inheritRuntimeSettings(from: global) }
        entry.id = id
        if customized == nil { entry.inheritRuntimeSettings(from: settingsEntry) }
        entry.relativePath = path
        entry.launchMode = "desktop"
        entry.startServices = true
        entry.steamClientAppID = appID
        entry.title = gameProfile?.title ?? "Steam"
        entry.steamUseGlobalSettings = gameProfile?.steamUseGlobalSettings
        entry.steamSettingsPath = customized?.windowsPath ?? settingsWindowsExecutable
        // The global Steam runtime editor owns GameProfile's file. Legacy
        // inline lines must not reintroduce its old broad/4 GB overrides.
        if customized == nil { entry.config = nil }
        entry.steamAppID = nil
        entry.bigPicture = nil
        entry.workingDirectory = nil
        entry.bits = architecture == .x64 ? 64 : 32
        entry.arguments = launchArguments(appID: appID)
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
        profile = (try? profile.reloaded()) ?? profile
        profile.arguments = extraArguments
        return profile
    }

    static let bigPictureKey = "mdeck.steam.bigPicture"
    static let argumentsKey = "mdeck.steam.arguments"

    static var bigPicture: Bool {
        ConfigPreferences.standard.object(forKey: bigPictureKey) as? Bool ?? true
    }

    static var extraArguments: String {
        ConfigPreferences.standard.string(forKey: argumentsKey)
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

    /// Old saved installer cards are requests for the same native route.
    static func normalizeLaunch(_ entry: inout LibraryEntry) {
        guard entry.id == installerID else { return }
        entry = self.entry(install: false, appID: entry.steamClientAppID)
    }

    struct LauncherSwapSession: Equatable {
        let appID: UInt32
        let clientWindowsDir: String
    }

    /// Explicit typed route predicate for Build 153 Steam background-client swap priority.
    /// Active ONLY when launching a game from the mdeck library through SteamClient.entry
    /// carrying a valid steamClientAppID (never inferred from command-line strings).
    static func launcherSwapSession(for entry: LibraryEntry?) -> LauncherSwapSession? {
        guard let entry else { return nil }
        guard owns(entry),
              entry.id == clientID,
              entry.desktop != true,
              entry.steamAppID == nil,
              let rawAppID = entry.steamClientAppID,
              rawAppID > 0,
              UInt64(rawAppID) < UInt64(UInt32.max) else { return nil }
        let normRel = entry.relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .lowercased()
        if normRel == "program files/steam client/steam.exe" {
            return LauncherSwapSession(appID: UInt32(rawAppID), clientWindowsDir: "C:\\Program Files\\Steam Client")
        }
        if normRel == "program files/steam client32/steam.exe" {
            return LauncherSwapSession(appID: UInt32(rawAppID), clientWindowsDir: "C:\\Program Files\\Steam Client32")
        }
        return nil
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
        setenv("MADEIRA_DESKTOP", "1", 1)
        // Rebuild from persistent global/game preferences each time. Reusing
        // the previous child rule can leak that game's flags to another game.
        let childArguments = launchArguments(
            appID: owns(entry) ? entry.steamClientAppID : nil,
            allowInstalledClientSkips: entry.id != installerID
        )
        setenv("MADEIRA_CHILD_ARGS", "steam.exe " + childArguments, 1)
        // Desktop shortcuts may already contain -applaunch and game flags.
        // Steam options belong before that selector, not among game options.
        if entry.desktop == true { setenv("MADEIRA_CHILD_ARGS_FIRST", "1", 1) }
        LogStore.shared.log("[steam-installer] Steam child/restart compatibility arguments enabled")
        setenv("MADEIRA_STEAM_AUTOINSTALL", "0", 1)
        unsetenv("MADEIRA_STEAM_CONTROLLED_SETUP")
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

    @MainActor static func prepareSelectedClient(_ selected: Architecture) async throws {
        let request = DeckSteamLaunchPreparation.shared.requestID
        guard selected == architecture, wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw LibraryError.message(L("A session is already running."))
        }
        // A fresh drive_c can exist without a registry on either architecture.
        try prepareWindowsPrefix()
        verified64 = nil
        if selected == .x64 {
            guard let resources = Bundle.main.resourceURL?.appendingPathComponent("BundledInstallers") else {
                throw SteamRuntimeFiles.Failure.invalidPackage
            }
            LogStore.shared.log("[steam-client64] native verification 1794536281 before Wine")
            let verified = try await SteamClient64Bootstrap.prepare(drive: LibraryModel.drive, resources: resources) { message, value in
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    DeckSteamLaunchPreparation.shared.clientPreparationProgress(message, fraction: value, request: request)
                }
            }
            try Task.checkCancellation()
            guard request == DeckSteamLaunchPreparation.shared.requestID else { throw CancellationError() }
            verified64 = verified
            LogStore.shared.log("[steam-client64] verified x64 client, WebHelper and patched CEF")
        } else {
            try await SteamClient32Bootstrap.prepare(drive: LibraryModel.drive) { index, count in
                await MainActor.run {
                    DeckSteamLaunchPreparation.shared.clientPreparationProgress(
                        LF("Downloading 32-bit Steam (%@ of %@)…", String(index), String(count)),
                        fraction: Double(index - 1) / Double(count), request: request)
                }
            }
            LogStore.shared.log("[steam-client32] matching i386 Steam and CEF verified; updates pinned for this launch")
        }
        try Task.checkCancellation()
        invalidateInstallCache()
        guard selected == architecture else {
            throw LibraryError.message(L("Steam architecture changed. Start Steam again."))
        }
        guard installed else { throw SteamRuntimeFiles.Failure.invalidPackage }
        try registerClientPath()
        try registerLibraries()
    }

    static func prepareWindowsPrefix() throws {
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw SteamRuntimeFiles.Failure.activeSession
        }
        let fm = FileManager.default, prefix = LibraryModel.prefix
        let names = ["system.reg", "user.reg"]
        let stamped = fm.fileExists(atPath: prefix.appendingPathComponent(".update-timestamp").path)
        for name in names + [".update-timestamp"] {
            var info = stat()
            if lstat(prefix.appendingPathComponent(name).path, &info) == 0, info.st_mode & S_IFMT != S_IFREG {
                throw SteamRuntimeFiles.Failure.conflict
            }
        }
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
                guard entry.bits == 64, verified64?.matches(LibraryModel.drive) == true else {
                    throw SteamRuntimeFiles.Failure.invalidPackage
                }
            } else if !SteamClient32Bootstrap.ready(drive: LibraryModel.drive) {
                throw LibraryError.message(L("The 32-bit Steam client could not be verified. Retry the download."))
            }
            try registerLibraries()
            return
        }
        throw SteamRuntimeFiles.Failure.invalidPackage
    }

    private static var libraryRoots: [String] {
        MadeiraDock.steamLibraries(drive: LibraryModel.drive).compactMap { library in
            guard library.hasSuffix("/steamapps") else { return nil }
            return String(library.dropLast("/steamapps".count))
        }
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
        if architecture == .x64 {
            var paths = SteamClient64Bootstrap.Paths()
            return try paths.resolve(relative, under: LibraryModel.drive.resolvingSymlinksInPath(), folder: relative == clientDirectory)
        }
        let root = LibraryModel.drive.resolvingSymlinksInPath().standardizedFileURL
        let target = root.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        guard target.path.hasPrefix(root.path + "/") else {
            throw LibraryError.message(L("The Steam installer folder must stay inside Madeira's drive_c."))
        }
        return target
    }
}

/// Global preferences shared by the home button and game cards.
struct SteamClientLaunchSettings: View {
    private static let launcherSwapMinChoices = [1, 2, 4, 8, 16, 32, 64]

    private static func currentLauncherSwapMinMB() -> Int {
        guard let raw = MadeiraConfig.get("steam-launcher-swap-min-mb"),
              let parsed = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsed > 0 else { return 1 }
        return min(max(parsed, 1), 64)
    }

    @ConfigStorage(SteamClient.bigPictureKey) private var bigPicture = true
    @State private var arguments = SteamClient.extraArguments
    @State private var invalidArguments = false
    @State private var launcherSwap = MadeiraConfig.bool("steam-launcher-swap", default: true)
    @State private var launcherSwapMinMB = Self.currentLauncherSwapMinMB()

    var body: some View {
        Section {
            Toggle("Start Steam in Big Picture mode", isOn: $bigPicture)
            TextField("Steam launch arguments", text: $arguments, axis: .vertical)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onChange(of: arguments) { _, value in
                    invalidArguments = !LaunchArgumentText.valid(value)
                    if !invalidArguments { ConfigPreferences.standard.set(value, forKey: SteamClient.argumentsKey) }
                }
            if invalidArguments {
                Text("Use balanced double quotes, no control characters, and at most 64 launch arguments in 4 KB.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button("Reset Steam launch arguments") {
                arguments = SteamClient.clientArguments
                ConfigPreferences.standard.set(arguments, forKey: SteamClient.argumentsKey)
            }
        } header: { Text("Steam startup") } footer: {
            Text("These global options apply to Start Steam and games launched from the library. Required compatibility options are always included. Changes apply to the next session.")
            Text("The Steam interface defaults to Simplified Chinese. Game download language is configured separately under Account and Downloads.")
        }
        Section {
            Toggle(L("Prefer virtual memory for background Steam client"), isOn: Binding(get: { launcherSwap }, set: { on in
                launcherSwap = on
                MadeiraConfig.set("steam-launcher-swap", on ? "1" : "0")
                fputs("[steam-settings] steam-launcher-swap=\(on ? 1 : 0)\n", stderr)
            }))
            Picker(L("Background Steam swap floor"), selection: Binding(get: { launcherSwapMinMB }, set: { mb in
                let clamped = min(max(mb, 1), 64)
                launcherSwapMinMB = clamped
                MadeiraConfig.set("steam-launcher-swap-min-mb", String(clamped))
                fputs("[steam-settings] steam-launcher-swap-min-mb=\(clamped)\n", stderr)
            })) {
                ForEach(Self.launcherSwapMinChoices, id: \.self) { mb in
                    Text(mb == 1 ? L("Default (1 MB)") : "\(mb) MB").tag(mb)
                }
                if !Self.launcherSwapMinChoices.contains(launcherSwapMinMB) {
                    Text("\(launcherSwapMinMB) MB").tag(launcherSwapMinMB)
                }
            }
            .disabled(!launcherSwap)
        } header: { Text(L("Background Steam memory")) } footer: {
            Text(L("Applies only when launching a game from the mdeck library through the Steam client. Background Steam client processes prefer the existing swap file (madeira-swap.bin) to preserve Donor RAM for the foreground game; standalone Steam, direct launches, 32-bit safety rules, and game memory settings stay unchanged. Changes apply to the next session."))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            arguments = SteamClient.extraArguments
            launcherSwap = MadeiraConfig.bool("steam-launcher-swap", default: true)
            launcherSwapMinMB = Self.currentLauncherSwapMinMB()
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsFile.changed)) { _ in
            launcherSwap = MadeiraConfig.bool("steam-launcher-swap", default: true)
            launcherSwapMinMB = Self.currentLauncherSwapMinMB()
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
                            Label("Install or repair Steam", systemImage: "shippingbox")
                        }
                    } footer: {
                        Text("Steam is verified before launch. Missing 64-bit components are downloaded from Valve.")
                    }
                    Section {
                        Text(SteamClient.windowsDirectory).font(.footnote.monospaced()).textSelection(.enabled)
                    } header: {
                        Text("Steam client folder")
                    } footer: {
                        Text("This folder is separate from Madeira Dock's pinned Steam components.")
                    }
                    Section {
                        Text("Starting Steam uses the same JIT setup as a game. In external script mode, run Madeira's script in StikDebug first. Steam compatibility on this device still needs testing.")
                    }
                }.listRowBackground(DeckAppearance.shared.palette().surface)
            }
            .modifier(DeckFormSkin())
            .navigationTitle("Steam")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}
