import Foundation
import SwiftUI

@MainActor private final class PreferenceChanges: ObservableObject {
    // Views using the same key share one publisher and decoded value. Defaults
    // remain local to each wrapper, including when a key is removed.
    private static var observed = [String: PreferenceChanges]()
    private static let token = NotificationCenter.default.addObserver(
        forName: SettingsFile.changed, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated {
            let values = SettingsFile.shared.uiValues()
            for (key, changes) in observed { changes.reload(values[key]) }
        }
    }

    static func forKey(_ key: String) -> PreferenceChanges {
        if let changes = observed[key] { return changes }
        _ = token
        let changes = PreferenceChanges()
        changes.reload(SettingsFile.shared.uiValues()[key])
        observed[key] = changes
        return changes
    }

    private var raw: String?
    @Published private(set) var value: Any?

    func reload(_ next: String?) {
        guard next != raw else { return }
        raw = next
        value = next.map(ConfigPreferences.decode)
    }
}

@MainActor @propertyWrapper struct ConfigStorage<Value>: DynamicProperty {
    @ObservedObject private var changes: PreferenceChanges
    private let fallback: Value
    private let key: String
    init(wrappedValue: Value, _ key: String) {
        fallback = wrappedValue
        self.key = key
        changes = PreferenceChanges.forKey(key)
    }
    var wrappedValue: Value {
        get { changes.value as? Value ?? fallback }
        nonmutating set {
            ConfigPreferences.standard.set(newValue, forKey: key)
            // A binding can be read back before the queued file notification.
            changes.reload(SettingsFile.shared.uiValues()[key])
        }
    }
    var projectedValue: Binding<Value> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }) }
}

@main
struct MadeiraApp: App {
    private var failure: String?
    init() {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let prefixes = ["deck.", "mdeck.steam.", "madeiraLibrary", "madeiraOverlay", "madeira.library."]
            let names: Set<String> = ["madeiraControlsStyle", "madeiraFrontend", "madeiraJITMethod", "MadeiraDockStartProgram",
                "steam-game-languages", "steam-dlc-off", "steam-branches", "madeira.steam.lanEnabled", "madeira.steam.lanPeerHost"]
            let legacy = UserDefaults.standard.dictionaryRepresentation().filter { key, _ in
                names.contains(key) || prefixes.contains(where: key.hasPrefix) || key.hasSuffix("ShowUninstalled")
            }
            // Keep the existing marker format. Only the numeric suffix selects additions.
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "137"
            try SettingsFile.shared.install(build: "135/" + build, support: support,
                defaults: MadeiraConfig.defaults(steam: GameRecommendations.steamBigPicture.fileText), legacy: legacy)
        } catch {
            failure = "Unable to initialize madeira.cfg. Check storage and restart. \(error.localizedDescription)"
            return
        }
        madeira_config_ready()
        KillList.apply()
        TestDefaults.apply()
        TestDefaults.logFixes()
        ObeliskLinuxSession.removeGameArguments()
        // Request attachment immediately, alongside startup initialization and
        // the movie. Do not wait for a scene, component downloads or a Play tap.
        AppEntryJIT.shared.requestAtAppEntry()
        // Pool setup is queued on the next main turn, after this baseline.
        StikJITHelper.logBigMappings("app start")
        LogTrail.install()
        // Opt-in iPhone pointer experiments (PhonePointer.m): before any scene exists.
        madeira_phone_pointer_setup()
        winios_hotspot_prepare()
        // madeira-bcd: the Metal Performance HUD's performance insights (the
        // notes that stack up left of its panel: shader compiles, similar render
        // passes, blit encoders) cover the game. Off unless madeira.cfg says
        // env.MTL_HUD_INSIGHTS_ENABLED = 1, which is exported later and wins.
        setenv("MTL_HUD_INSIGHTS_ENABLED", "0", 0)
        // Host pads as Windows.Gaming.Input gamepads (upstream's opt-in provider, willfaust/wine #40):
        // on by default here; madeira.cfg env.MADEIRA_WGI_HOST_PADS = 0 is exported later and wins.
        setenv("MADEIRA_WGI_HOST_PADS", "1", 0)
        // ml1172: read the screen on the main thread; library entries, whose
        // default Resolution comes from it, are also made on other threads.
        _ = ResolutionChoices.screen
        // A sign-in an installer left goes into the Keychain before anything else runs
        // (SigningRefresh.swift), only while the refresh is switched on.
        if SigningRefresh.enabled { SigningAccountStore.takeIn() }
        // Use one profile before Wine or Steam Cloud reads the prefix.
        ProfileUnification.run()
        SteamClientSignInSync.shared.start()
        // Games and downloads keep going when Madeira leaves the screen (BackgroundRun.swift).
        BackgroundRun.shared.start()
        // Register sign-in changes now. Cache reads and storage probes run in the background.
        if SteamOwnedLibrary.enabled { SteamOwnedLibrary.shared.start() }
    }

    var body: some Scene {
        WindowGroup {
            if let failure { Text(failure) } else {
            DeckThemeHost { DeckStartupRoot { ContentView() } }
                .environment(\.locale, AppLanguage.locale)
                .background(InteractionFrameRateInstaller())   // touch frame-rate request (New library grid)
                .modifier(ClaimGamepadEvents())
                .onAppear {
                    let device = UIDevice.current
                    LogRuns.device = "\(device.model) \(device.systemName) \(device.systemVersion)"
                    ExternalDrives.shared.mountAllAtLaunch()
                    SharedConfigs.refresh()
                    RemoteRecs.refresh()
                    RemoteRunStatus.refresh()
                    KillList.refresh()
                    RuntimesAuto.start()
                    GamepadInput.shared.start()
                    HardwareInput.shared.start()
                    JITNetworkShortcut.shared.restoreLeftover()   // also starts its network path monitor
                    AchievementWatcher.shared.start()             // unlock banners from Steam's stats files (SteamAchievements.swift)
                    ClaudeHelp.install()                          // the fixes guide beside madeira-log.txt (ClaudeHelp.swift)
                }
                // madeira://jit-network/... (the Madeira JIT shortcut returning, JITNetwork.swift),
                // else a shared game setup (a .madeirasetup file or madeira://setup?d=..., GameSetupShare.swift),
                // else madeira://play?exe=... (Home Screen shortcuts, SavesAndShortcuts.swift).
                .onOpenURL { url in
                    if JITNetworkShortcut.shared.handle(url) || GameSetupInbox.shared.handle(url) { return }
                    ShortcutRouter.shared.handle(url)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    SettingsFile.shared.invalidate()
                    NotificationCenter.default.post(name: SettingsFile.changed, object: nil)
                    if LibraryModel.shared.current == nil {
                        LibraryModel.shared.reloadSettings()
                        InputSettings.shared.reload()
                        TouchControlsModel.shared.reload()
                        GestureZonesModel.shared.reload()
                        DeckAppearance.shared.reload()
                    }
                }
            }
        }
    }
}

extension UIApplication {
    /// The phone's own scenes: an external-display scene is not a place for
    /// the controls, banners or overlays that look for "the" scene.
    var phoneScenes: [UIScene] {
        connectedScenes.filter { $0.session.role != .windowExternalDisplayNonInteractive }
    }
}
