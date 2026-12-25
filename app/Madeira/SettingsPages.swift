// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// Settings in pages, as Game details is: the Settings tab lists a few groups of rows,
// and each row opens a page with the sections that were on the one long page. Each
// section is the same view it was there. While the search field holds text, the tab
// shows the one long page filtered, as before, so a match is found wherever it lives.
// env.MADEIRA_SETTINGS_PAGES = 0 keeps the one long page.

enum SettingsPages {
    /// On by default: the Settings tab lists its pages, each opening the sections it holds.
    /// 0: the one long page with every section, as before.
    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_SETTINGS_PAGES") }

    enum Page: Hashable, CaseIterable {
        case steam, gog, itch, epic, ea, runtimes, graphics, display, memory, pointer, jit, signing, saves, drives,
             appearance, advanced, credits

        var title: String {
            switch self {
            case .steam: return L("Steam settings")
            case .gog: return L("GOG")
            case .itch: return L("itch.io")
            case .epic: return L("Epic Games")
            case .ea: return L("EA app")
            case .runtimes: return L("Runtimes")
            case .graphics: return L("Graphics")
            case .display: return L("Display")
            case .memory: return L("Memory and sync")
            case .pointer: return L("Pointer and touch")
            case .jit: return L("JIT")
            case .signing: return L("Signing")
            case .saves: return L("Saves and backups")
            case .drives: return L("External drives")
            case .appearance: return L("Appearance")
            case .advanced: return L("Advanced")
            case .credits: return L("Credits")
            }
        }

        var symbol: String {
            switch self {
            case .steam: return "shippingbox"
            case .gog: return "bag"
            case .itch: return "arrow.down.app"
            case .epic: return "gamecontroller"
            case .ea: return "arrow.down.circle"
            case .runtimes: return "puzzlepiece.extension"
            case .graphics: return "cpu"
            case .display: return "display"
            case .memory: return "memorychip"
            case .pointer: return "cursorarrow"
            case .jit: return "bolt"
            case .signing: return "signature"
            case .saves: return "externaldrive.badge.timemachine"
            case .drives: return "externaldrive"
            case .appearance: return "paintpalette"
            case .advanced: return "wrench.and.screwdriver"
            case .credits: return "heart"
            }
        }

        // A page shows when the long page would show its sections: the same switches.
        @MainActor var shown: Bool {
            switch self {
            case .steam: return true
            case .gog, .itch, .epic, .ea: return false
            case .signing: return SigningRefresh.enabled
            case .graphics: return GraphicsSettings.shown
            case .display, .memory: return LibraryView.runtimeSettingsShown
            default: return true
            }
        }
    }

    /// The rows of the Settings tab, in groups.
    static let groups: [(String?, [Page])] = [
        (L("Getting games"), [.runtimes]),
        (L("Running games"), [.graphics, .display, .memory, .pointer]),
        ("Device", [.jit, .signing, .saves, .drives]),
        (nil, [.appearance, .advanced, .credits]),
    ]
}

/// The Settings tab's first page: the status, then a row for each page.
struct SettingsPagesList: View {
    var startDock: (DockGame, Bool) -> Void
    @ObservedObject private var jitState = LibraryJITState.shared
    @ObservedObject private var liquidMetal = LiquidMetalSetting.shared

    var body: some View {
        Form {
            Section { LibraryStatus().listRowBackground(Color.clear) }
            ForEach(Array(SettingsPages.groups.enumerated()), id: \.offset) { _, group in
                let pages = group.1.filter(\.shown)
                if !pages.isEmpty {
                    Section {
                        ForEach(pages, id: \.self) { page in
                            NavigationLink { SettingsPageView(page: page, startDock: startDock) } label: { row(page) }
                        }
                    } header: { if let title = group.0 { Text(title) } }
                        .listRowBackground(DeckAppearance.shared.palette().surface)
                }
            }
        }
        .modifier(DeckFormSkin())
    }

    @ViewBuilder private func row(_ page: SettingsPages.Page) -> some View {
        if let value = summary(page) {
            LabeledContent { Text(value).lineLimit(1) } label: { Label(page.title, systemImage: page.symbol) }
        } else {
            Label(page.title, systemImage: page.symbol)
        }
    }

    private func summary(_ page: SettingsPages.Page) -> String? {
        switch page {
        case .jit: return jitState.enabled ? "On" : "Off"
        case .appearance: return liquidMetal.on ? "Liquid metal" : L("Liquid Glass")
        default: return nil
        }
    }
}

/// One page. Its sheets hang off its own Form, as the long page's did, never off a
/// page the navigation has covered.
struct SettingsPageView: View {
    let page: SettingsPages.Page
    var startDock: (DockGame, Bool) -> Void
    @State private var sheet: SettingsSheet?
    @State private var refresh = 0
    @ObservedObject private var liquidMetal = LiquidMetalSetting.shared
    @ConfigStorage(LibraryGridArm.key) private var zoomableGrid = false
    @ConfigStorage(GridZoomHapticPlayer.key) private var zoomHaptics = true
    @ConfigStorage(TouchControlStyle.key) private var controlStyle = "glass"
    @State private var developerUI = !FrontendChoice.preferNew
    @State private var restartNotice = false
    @State private var steamStatus = SteamOnlineStatus.current
    @State private var freeApp = ""
    @State private var addingFreeApp = false
    @State private var freeResult = ""

    var body: some View {
        Form { content.listRowBackground(DeckAppearance.shared.palette().surface) }
            .modifier(DeckFormSkin())
            .toolbar(.visible, for: .navigationBar)
            .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
            .alert("Restart Madeira", isPresented: $restartNotice) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Close Madeira from the app switcher and open it again to switch interfaces.")
            }
            .sheet(item: $sheet, onDismiss: { refresh += 1 }) { sheet in
                switch sheet {
                case .allSettings: AllSettingsView()
                case .steamSignIn: SteamSignInView()
                case .gogSignIn: GOGSignInView()
                case .epicSignIn: EpicSignInView()
                case .eaSignIn: EASignInView()
                case .storageDelete: StorageConfirmSheet()
                case .dock: MadeiraDockView(start: startDock)
                }
            }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .steam:
            if SteamOwnedLibrary.enabled {
                Section("下载") {
                    SteamCDNSettingsRows()
                    Toggle("同时使用 Wi-Fi 和蜂窝网络", isOn: Binding(
                        get: { DualNetworkDownload.enabled },
                        set: { value in
                            if MadeiraConfig.set("env.MADEIRA_DUAL_NETWORK_DOWNLOAD", value ? "1" : "0") { refresh += 1 }
                        }))
                    Text("仅用于 Steam 游戏分块下载。开启后可能产生蜂窝流量费用。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if BatchUninstall.enabled { NavigationLink("批量卸载 Steam 游戏") { SteamBatchRemoval() } }
                }
                Section("Steam 账户") {
                    Picker("Dock 在线状态", selection: $steamStatus) {
                        ForEach(SteamOnlineStatus.allCases) { Text($0.title).tag($0) }
                    }.onChange(of: steamStatus) { _, value in SteamOnlineStatus.current = value }
                    Toggle("保存多个 Steam 账户", isOn: Binding(
                        get: { SteamAccounts.enabled },
                        set: { value in
                            if MadeiraConfig.set("env.MADEIRA_STEAM_MULTI_ACCOUNT", value ? "1" : "0") { refresh += 1 }
                        }))
                    Button("管理 Steam 账户") { sheet = .steamSignIn }
                    TextField("免费游戏的 Steam 应用 ID 或商店链接", text: $freeApp)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("添加免费游戏") {
                        addingFreeApp = true
                        let id = freeApp
                        Task {
                            freeResult = await SteamOwnedLibrary.shared.addFreeGame(id)
                            addingFreeApp = false
                        }
                    }.disabled(addingFreeApp || SteamOwnedLibrary.freeGameAppID(freeApp) == nil)
                    if !freeResult.isEmpty { Text(freeResult) }
                }
            }
            Section {
                NavigationLink("Steam game settings") {
                    LibraryDetail(entry: SteamClient.settingsEntry, play: { _ in }, scope: .steamGlobal)
                }
            }
        case .gog: GOGSettingsSection(open: { sheet = $0 })
        case .itch: ItchSettingsSection()
        case .epic: EpicSettingsSection(open: { sheet = $0 })
        case .ea: EASettingsSection(open: { sheet = $0 })
        case .runtimes:
            Section("其他商店") {
                if EpicLibrary.enabled { NavigationLink("Epic Games") { AnyView(SettingsPageView(page: .epic, startDock: startDock)) } }
                if GOGLibrary.enabled { NavigationLink("GOG") { AnyView(SettingsPageView(page: .gog, startDock: startDock)) } }
                if EALibrary.enabled { NavigationLink("EA") { AnyView(SettingsPageView(page: .ea, startDock: startDock)) } }
                if ItchLibrary.enabled { NavigationLink("itch.io") { AnyView(SettingsPageView(page: .itch, startDock: startDock)) } }
            }
            if GameJoltLibrary.enabled { GameJoltSettingsSection() }
            WineMonoSettingsSection()
            RuntimeOptionsSection()
            ObeliskLinuxSettingsSection()
            if VCRedistModel.enabled { VCRedistSettingsSection() }
            WineGeckoSettingsSection()
        case .graphics: GraphicsSettings(refresh: refresh)
        case .display: DisplayRateSettings()
        case .memory: RuntimeMemorySyncSettings(open: { sheet = $0 }, refresh: refresh)
        case .pointer: Section("Pointer") { LibraryPointerSettings() }
        case .jit: JITSettingsSection(inlineNavigation: true)
        case .signing: SigningSettingsSection()
        case .saves: SavesSection()
        case .drives:
            ExternalDrivesSection()
            BatchMoveSection().batchMoveDialogs()
            BulkGameActionsSection()
            if StorageUsage.enabled {
                Section {
                    NavigationLink("管理存储空间") {
                        Form { StorageSection(open: { sheet = $0 }) }.modifier(DeckFormSkin())
                            .navigationTitle("管理存储空间")
                    }
                }
            }
        case .appearance: appearance
        case .advanced:
            Section {
                LogAnalyzerLink()
                AddressSpaceScanLink()
                LocalDiagnosticsButton()
                // ClaudeHelp.swift: the fixes guide, logs and madeira.cfg to a chat.
                ClaudeHelpButton(entry: nil)
            } header: { Text("Diagnostics") } footer: {
                Text("Get Help from Claude shares a guide to known fixes, the last logs and madeira.cfg. For one game's config too, use the button on its Game details page.")
            }
            Section {
                Button("All settings") { sheet = .allSettings }
            } footer: {
                Text("Every option Madeira reads from madeira.cfg, by subsystem.")
            }
        case .credits: SettingsCreditsSection()
        }
    }

    @ViewBuilder private var appearance: some View {
        DeckAppearanceControls()
        Section {
            Toggle("Liquid metal", isOn: $liquidMetal.on)
        } footer: {
            Text("Flowing chrome on the bars and the Desktop button. Off, they use the system's Liquid Glass.")
        }
        Section {
            Picker("Touch control buttons", selection: $controlStyle) {
                ForEach(TouchControlStyle.styles, id: \.id) { Text($0.name).tag($0.id) }
            }
        } footer: {
            Text("Glass is the system's Liquid Glass. Solid draws each button as a plain opaque disc; a game's Opacity slider still fades them.")
        }
        DeckSteamCatalogDisplaySettings()
        Section {
            Toggle("Use developer interface", isOn: Binding(get: { developerUI }, set: { on in
                developerUI = on; FrontendChoice.choose(new: !on); restartNotice = true
            }))
        } header: { Text("Interface") } footer: {
            Text("The developer interface is Madeira's original diagnostic screen. The change applies after Madeira restarts.")
        }
    }
}

/// The credits, on their own page and last on the long one.
struct SettingsCreditsSection: View {
    var body: some View {
        Section {
            MadeiraCredit(name: "Will Faust", handle: "willfaust", role: L("Created Madeira"))
            MadeiraCredit(name: "Nick", handle: "125hz", role: L("32-bit game support, the game library and Madeira Dock"))
            MadeiraCredit(name: "Jfishin", handle: "Jfishin", role: L("The original native Steam sign-in, library and downloads"))
            MadeiraCredit(name: "Jesse", handle: "JesseLovelace", role: L("Steam Cloud saves, faster game launches, and fixes that let more games run"))
            MadeiraCredit(name: "Dan Perks", handle: "danperks", role: L("In-app JIT without StikDebug, and pairing without a computer"))
            MadeiraCredit(name: "bahacan16", handle: "bahacan16", role: L("Direct3D 12 and DXMT fixes, game launcher windows, per-game settings, PlayStation controllers, and save backups"))
            MadeiraCredit(name: "spitefulowl", handle: "spitefulowl", role: L("Wine and FEX runtime fixes, DXMT texture and memory fixes, audio, the swap tier, and library launch options"))
            MadeiraCredit(name: "meshoklv", handle: "meshoklv", role: L("Controller fixes for games that ship their own XInput or need focus, touch taps that stay off the mouse, and a crash-guard fix"))
            MadeiraCredit(name: "TheHadesc", handle: "TheHadesc", role: L("Madeira Dock starts for games whose Steam launch entries do not start at zero, and a touch gamepad that survives the in-game keyboard"))
        } header: { Text("Credits") } footer: {
            Text("Madeira is built on Wine, FEX-Emu, DXMT by Feifan He (3Shain) with the Direct3D 9 frontend by David Acevedo (dacevedo12), rpmalloc by Mattias Jansson, StikDebug, StikJIT and idevice. Thank you to everyone who contributes to these projects.")
        }
    }
}
