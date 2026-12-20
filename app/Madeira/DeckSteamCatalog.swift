// SPDX-License-Identifier: GPL-3.0-or-later
// Native port of DroidDeck LibraryPage/LibraryTile/ArtCard, narrowed to Steam.
// Provenance and download contract: docs/steam-only-catalog.md.
import SwiftUI

enum DeckSteamCatalogRules {
    static let scales: [Double] = [0.75, 0.875, 1, 1.2, 1.45]
    enum Filter: String, CaseIterable { case all, installed, notInstalled, downloads }

    static func visible(_ items: [SteamGamesRules.Item], downloads: Set<Int>, filter: Filter,
                        search: String, sort: String, recorded: [Int: SteamGamesRules.Recorded]) -> [SteamGamesRules.Item] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = items.filter { item in
            guard query.isEmpty || item.name.localizedCaseInsensitiveContains(query) else { return false }
            switch filter {
            case .all: return true
            case .installed: return item.installed != nil
            case .notInstalled: return item.installed?.installed != true && !downloads.contains(item.id)
            case .downloads: return downloads.contains(item.id)
            }
        }
        let ordered = SteamGamesRules.sorted(matching, by: sort, recorded: recorded)
        // DroidDeck's installedFirst: keep the selected ordering in each half.
        let onDevice = ordered.filter { $0.installed != nil || downloads.contains($0.id) }
        let other = ordered.filter { $0.installed == nil && !downloads.contains($0.id) }
        return onDevice + other
    }

    static func width(layout: String, level: Int) -> Double {
        (layout == "capsules" ? 120 : 150) * scales[min(scales.count - 1, max(0, level))]
    }
}

struct DeckSteamCatalog: View {
    enum Mode { case library, store }
    let mode: Mode
    let play: (LibraryEntry) -> Void
    let backToLibrary: () -> Void
    var openStores: (() -> Void)? = nil
    var openApps: (() -> Void)? = nil
    var openUpdates: (() -> Void)? = nil
    var openAddExecutable: (() -> Void)? = nil
    var openWorkshop: (() -> Void)? = nil
    var openSteamClient: (() -> Void)? = nil
    var active: Bool = true
    @ObservedObject private var steam = SteamOwnedLibrary.shared
    @ObservedObject private var clientSignIn = SteamClientSignInSync.shared
    @ObservedObject private var games = SteamGamesModel.shared
    @ObservedObject private var library = LibraryModel.shared
    @ObservedObject private var appearance = DeckAppearance.shared
    @ObservedObject private var controller = LibraryController.shared
    @Environment(\.deckPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ConfigStorage("mdeck.steam.catalog.layout") private var layout = "cards"
    @ConfigStorage("mdeck.steam.catalog.level") private var level = 2
    @ConfigStorage("mdeck.steam.catalog.title") private var showTitle = true
    @ConfigStorage("mdeck.steam.catalog.size") private var showSize = true
    @ConfigStorage("mdeck.steam.catalog.sort") private var sort = "played"
    @State private var filter: DeckSteamCatalogRules.Filter = .all
    @State private var search = ""
    @State private var selected: Int?
    @State private var heroID: Int?
    @State private var focused: Int?
    @State private var columns = 1
    @State private var showSignIn = false
    @State private var showAccountSettings = false
    @State private var downloadOptions: GameSelection?
    @State private var settingsEntry: LibraryEntry?
    @State private var deleteSelection: DockGame?
    @State private var deletedName: String?
    @State private var allItems: [SteamGamesRules.Item] = []
    @State private var visible: [SteamGamesRules.Item] = []
    @State private var recorded: [Int: SteamGamesRules.Recorded] = [:]
    @State private var downloading: Set<Int> = []
    @State private var filterFrames: [DeckSteamCatalogRules.Filter: CGRect] = [:]
    @State private var compactFilterFrames: [DeckSteamCatalogRules.Filter: CGRect] = [:]
    @Namespace private var artwork
    @Namespace private var filterGlass

    private struct GameSelection: Identifiable { let id: Int }
    private var motion: Animation? { reduced || !appearance.animations ? nil : .spring(response: 0.38, dampingFraction: 0.82) }
    private func records(_ entries: [LibraryEntry], owned: [SteamOwnedGame], playtime: [Int: SteamPlaytime]) -> [Int: SteamGamesRules.Recorded] {
        var records: [Int: SteamGamesRules.Recorded] = [:]
        for (position, entry) in entries.enumerated() {
            if let id = entry.steamAppID {
                records[id] = .init(lastPlayed: entry.lastPlayed, bytes: entry.folderBytes, position: position)
            }
        }
        for game in owned {
            var record = records[game.id] ?? .init(lastPlayed: nil, bytes: nil, position: Int.max)
            if record.bytes == nil { record.bytes = game.installBytes.map { Int64(clamping: $0) } }
            if let time = playtime[game.id], time.lastPlayed > 0 {
                let date = Date(timeIntervalSince1970: TimeInterval(time.lastPlayed))
                record.lastPlayed = max(record.lastPlayed ?? .distantPast, date)
            }
            records[game.id] = record
        }
        return records
    }
    private var isLight: Bool { colorScheme == .light }
    private var fieldBg: Color { isLight ? Color(red: 233 / 255, green: 225 / 255, blue: 211 / 255) : palette.surface }
    private var warmShadow: Color { Color(red: 58 / 255, green: 42 / 255, blue: 24 / 255) }
    private var creamBright: Color { Color(red: 255 / 255, green: 253 / 255, blue: 248 / 255) }
    @ViewBuilder private func glassFilterCapsule(selected: Bool) -> some View {
        if !selected {
            Color.clear
        } else {
            let fill = isLight ? creamBright : palette.accent.opacity(0.24)
            let stroke = reduceTransparency ? palette.line : Color.white.opacity(isLight ? 0.85 : 0.22)
            Capsule()
                .fill(fill)
                .overlay(Capsule().stroke(stroke, lineWidth: 1))
        }
    }
    private var heroItem: SteamGamesRules.Item? {
        visible.first { $0.id == heroID } ?? visible.first
    }
    private func arrange() {
        visible = DeckSteamCatalogRules.visible(allItems, downloads: downloading, filter: filter,
                                               search: search, sort: sort, recorded: recorded)
        if let heroID, visible.contains(where: { $0.id == heroID }) { return }
        self.heroID = visible.first?.id
    }

    var body: some View {
        Group {
            if let selected, let item = allItems.first(where: { $0.id == selected }) {
                detail(item).transition(.opacity)
            } else {
                grid.transition(.opacity)
            }
        }
        .background(palette.isStarry ? Color.clear : palette.background).foregroundStyle(palette.text)
        .sheet(isPresented: $showSignIn) { SteamSignInView() }
        .sheet(isPresented: $showAccountSettings) { SteamAccountSettingsView() }
        .sheet(item: $downloadOptions) { selection in
            SteamGameSheet(appID: selection.id) { entry in
                withAnimation(motion) { selected = entry.steamAppID }
            }
        }
        .sheet(item: $settingsEntry) { entry in LibraryDetail(entry: entry, play: play) }
        .confirmationDialog("Delete game?", isPresented: Binding(get: { deleteSelection != nil }, set: { if !$0 { deleteSelection = nil } }),
                            titleVisibility: .visible, presenting: deleteSelection) { game in
            Button("Delete game", role: .destructive) {
                steam.uninstall(game) {
                    withAnimation(motion) { selected = nil }
                    deletedName = game.name
                }
                deleteSelection = nil
            }
            Button("Cancel", role: .cancel) { deleteSelection = nil }
        } message: { game in
            Text(LF("Delete %@? Game files, mods and saves inside its install folder, and local game settings will be deleted. Saves stored elsewhere and Steam account ownership are kept.", game.name))
        }
        .alert("Game deleted", isPresented: Binding(get: { deletedName != nil }, set: { if !$0 { deletedName = nil } })) {
            Button("OK", role: .cancel) { deletedName = nil }
        } message: { Text(LF("%@ has been removed from this device. You can download it again from your Steam library.", deletedName ?? "")) }
        .alert("Steam", isPresented: Binding(get: { steam.error != nil }, set: { if !$0 { steam.error = nil } })) {
            Button("OK", role: .cancel) { steam.error = nil }
        } message: { Text(steam.error ?? "") }
        .task {
            steam.start(); steam.reconcileSession(); games.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { games.refresh(); steam.reconcileSession() }
        }
        .onChange(of: steam.signedIn) { _, _ in selected = nil }
        // Progress updates redraw visible cells, but do not re-merge or sort
        // thousands of owned games on every downloaded chunk.
        .onReceive(steam.$owned.combineLatest(games.$games, steam.$signedIn)) { owned, installed, signedIn in
            let items = SteamGamesRules.items(installed: installed, owned: signedIn ? owned : [], search: "")
            allItems = mode == .store ? items.filter { $0.owned != nil } : items
            arrange()
        }
        .onReceive(library.$entries.combineLatest(steam.$owned, steam.$playtime)) { entries, owned, playtime in
            let next = records(entries, owned: steam.signedIn ? owned : [], playtime: playtime)
            if recorded != next { recorded = next; arrange() }
        }
        .onReceive(steam.$downloads.map { Set($0.keys) }.removeDuplicates()) { ids in
            downloading = ids; arrange()
        }
        .onChange(of: focused) { _, id in if let id { heroID = id } }
        .onChange(of: search) { _, _ in arrange() }
        .onChange(of: filter) { _, _ in arrange() }
        .onChange(of: sort) { _, _ in arrange() }
        .onReceive(controller.commands) { command in
            guard active, !DeckSteamLaunchPreparation.shared.presented, !showSignIn, !showAccountSettings,
                  downloadOptions == nil, settingsEntry == nil, deleteSelection == nil, deletedName == nil,
                  steam.deleting.isEmpty else { return }
            navigate(command)
        }
    }

    private var grid: some View {
        GeometryReader { geometry in
            let wideLibrary = mode == .library && geometry.size.width > 820
            if wideLibrary {
                HStack(spacing: 16) {
                    heroStage(heroItem, wide: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    libraryPanel(geometry: geometry)
                        .frame(width: min(432, max(352, geometry.size.width * 0.39)))
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 18).padding(.bottom, 16).padding(.top, 4)
            } else {
                standardGrid(geometry: geometry, showCompactHero: mode == .library)
            }
        }
    }

    private func libraryPanel(geometry: GeometryProxy) -> some View {
        let list = layout == "list"
        let count = list ? 1 : 3
        return VStack(spacing: 0) {
            panelToolbar
            ScrollViewReader { reader in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        statusNotices
                        if visible.isEmpty && !steam.refreshing { empty }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count), spacing: 14) {
                            ForEach(visible) { item in
                                libraryTile(item, list: list).id(item.id)
                            }
                        }
                    }
                    .padding(14)
                }
                .refreshable { await refresh() }
                .onChange(of: focused) { _, id in if let id { withAnimation(motion) { reader.scrollTo(id, anchor: .center) } } }
                .onAppear { columns = count }
                .onChange(of: count) { _, value in columns = value }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(palette.surface)
                .shadow(color: warmShadow.opacity(isLight ? 0.10 : 0.20), radius: 12, y: 6)
        }
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(palette.line, lineWidth: 1))
    }

    private func standardGrid(geometry: GeometryProxy, showCompactHero: Bool) -> some View {
        let list = layout == "list"
        let minimum = DeckSteamCatalogRules.width(layout: layout, level: level)
        let count = list ? 1 : max(showCompactHero ? 3 : 1, Int((geometry.size.width - 34) / (minimum + 10)))
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if showCompactHero {
                        heroStage(heroItem, wide: false).frame(height: 236)
                    } else {
                        header.modifier(DeckHomeRise(index: 0, enabled: appearance.animations))
                    }
                    filters.modifier(DeckHomeRise(index: 1, enabled: appearance.animations))
                    if mode == .store {
                        Text("Download your owned Windows games here. Steam does not need to be running.")
                            .font(.footnote).foregroundStyle(palette.muted)
                    }
                    statusNotices
                    if visible.isEmpty && !steam.refreshing { empty }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: count), spacing: 12) {
                        ForEach(visible) { item in
                            VStack(spacing: 0) {
                                if showCompactHero {
                                    libraryTile(item, list: list)
                                } else {
                                    Button { open(item) } label: {
                                        if list { row(item) } else { tile(item) }
                                    }
                                    .buttonStyle(DeckSteamTileStyle(focused: focused == item.id))
                                    .accessibilityLabel(item.name)
                                    .contextMenu {
                                        if let game = item.installed, SteamInstallPaths.isManaged(library: game.library) {
                                            deleteButton(game)
                                        }
                                    }
                                }
                                if mode == .store {
                                    action(item, compact: true).padding(.top, 6)
                                }
                            }.id(item.id)
                        }
                    }
                    .modifier(DeckHomeRise(index: 2, enabled: appearance.animations))
                    if mode == .store {
                        Link("Open the official Steam Store", destination: URL(string: "https://store.steampowered.com/")!)
                        Text("After purchasing or adding a game to your Steam account, refresh here to download it.")
                            .font(.footnote).foregroundStyle(palette.muted)
                    }
                }.padding(geometry.size.width < 600 ? 14 : 20)
            }
            .refreshable { await refresh() }
            .onChange(of: focused) { _, id in if let id { withAnimation(motion) { reader.scrollTo(id, anchor: .center) } } }
            .onAppear { columns = count }
            .onChange(of: count) { _, value in columns = value }
        }
    }

    @ViewBuilder private var statusNotices: some View {
        if !steam.signedIn { signInCard }
        if steam.signedIn && steam.owned.isEmpty && !visible.isEmpty && !steam.refreshing {
            Button("联网加载 Steam 游戏库") { Task { await refresh() } }.buttonStyle(DeckButtonStyle())
        }
        if steam.signedIn, let text = clientSignIn.statusText {
            Label(text, systemImage: "arrow.triangle.2.circlepath")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        if steam.signedIn && steam.inSession {
            Label("Downloads resume after the Windows session ends.", systemImage: "pause.circle")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        if let waiting = steam.cloudWaitingFor {
            Label(LF("Preparing Steam Cloud for app %@…", String(waiting)), systemImage: "icloud")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        if steam.refreshing { ProgressView("Refreshing Steam library") }
    }

    private func heroStage(_ hero: SteamGamesRules.Item?, wide: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: wide ? 26 : 22, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            Color(red: 26 / 255, green: 22 / 255, blue: 19 / 255)
            if let hero {
                SteamGameArtwork(appID: hero.id, backdrop: true)
                    .id(hero.id)
                    .transition(.opacity)
                LinearGradient(
                    colors: [Color.black.opacity(0.08), Color.black.opacity(0.45), Color.black.opacity(0.88)],
                    startPoint: .top, endPoint: .bottom
                )
                LinearGradient(
                    colors: [Color.black.opacity(0.54), Color.clear],
                    startPoint: .leading, endPoint: .trailing
                )
                VStack(alignment: .leading, spacing: wide ? 14 : 10) {
                    heroTopRow(hero, wide: wide)
                    Spacer(minLength: 8)
                    VStack(alignment: .leading, spacing: 5) {
                        if let meta = heroMetaText(hero) {
                            Text(meta).font(.system(size: wide ? 13 : 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.86)).lineLimit(1)
                        }
                        Text(hero.name)
                            .font(.system(size: wide ? 34 : 24, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(wide ? 2 : 1)
                            .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
                    }
                    heroDock(hero, wide: wide)
                }
                .padding(wide ? 20 : 14)
            } else {
                ZStack {
                    if isLight {
                        LinearGradient(
                            colors: [creamBright, Color(red: 239 / 255, green: 231 / 255, blue: 216 / 255)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    } else {
                        Color(red: 26 / 255, green: 22 / 255, blue: 19 / 255)
                    }
                    VStack(spacing: 14) {
                        Image(systemName: "gamecontroller")
                            .font(.system(size: 46, weight: .ultraLight))
                            .foregroundStyle(isLight ? palette.text.opacity(0.65) : .white.opacity(0.65))
                        Text(search.isEmpty ? L("No Steam games in this view.") : L("No games match your search."))
                            .font(.title3.bold())
                            .foregroundStyle(isLight ? palette.text : .white)
                        HStack(spacing: 10) {
                            if !steam.signedIn {
                                Button { showSignIn = true } label: { Label("Sign in to Steam", systemImage: "person.crop.circle") }
                                    .buttonStyle(DeckButtonStyle(primary: true))
                            } else {
                                Button { Task { await refresh() } } label: { Label("Refresh Steam library", systemImage: "arrow.clockwise") }
                                    .buttonStyle(DeckButtonStyle(primary: true))
                            }
                            if let openAddExecutable {
                                Button { openAddExecutable() } label: { Label("Add executable", systemImage: "plus") }
                                    .buttonStyle(DeckButtonStyle())
                            }
                        }
                    }.padding(24)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(shape)
        .overlay(shape.stroke(palette.line, lineWidth: 1))
        .background {
            shape
                .fill(isLight ? creamBright : Color(red: 26 / 255, green: 22 / 255, blue: 19 / 255))
                .shadow(color: warmShadow.opacity(isLight ? 0.14 : 0.24), radius: 12, y: 6)
        }
    }

    private func heroTopRow(_ hero: SteamGamesRules.Item, wide: Bool) -> some View {
        let dotColor: Color = steam.downloads[hero.id] != nil ? Color.orange
            : hero.installed?.installed == true ? Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255)
            : Color.gray
        let label = itemStatusText(hero)
        let badge = HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            Text("Steam").font(.caption.weight(.semibold))
            if let label {
                Text("·").opacity(0.55)
                Text(label).font(.caption.weight(.medium))
            } else if let s = size(hero) {
                Text("·").opacity(0.55)
                Text(s).font(.caption.weight(.medium)).monospacedDigit()
            }
        }
        .padding(.horizontal, 12).frame(height: wide ? 30 : 26)
        return HStack(spacing: 8) {
            if #available(iOS 26.0, *), !reduceTransparency {
                badge
                    .foregroundStyle(.white)
                    .glassEffect(.clear, in: Capsule())
                    .environment(\.colorScheme, .dark)
            } else {
                badge
                    .foregroundStyle(palette.text)
                    .background(isLight ? creamBright.opacity(0.94) : palette.surface.opacity(0.90), in: Capsule())
                    .overlay(Capsule().stroke(palette.line, lineWidth: 1))
            }
            Spacer()
        }
    }

    @ViewBuilder private func heroDock(_ hero: SteamGamesRules.Item, wide: Bool) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: wide ? 10 : 8) {
                HStack(spacing: wide ? 10 : 8) {
                    action(hero, onDarkStage: true)
                    Button { open(hero) } label: {
                        Label(L("Details"), systemImage: "info.circle")
                    }.buttonStyle(DeckButtonStyle())
                    if wide {
                        Divider().frame(height: 24).overlay(Color.white.opacity(0.22)).padding(.horizontal, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Run specs")).font(.caption2).foregroundStyle(.white.opacity(0.74))
                            Text(steam.playtime[hero.id]?.summary ?? size(hero) ?? "Metal · DXMT")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 4)
                        if let installed = hero.installed {
                            Button { settingsEntry = library.steamEntry(installed, title: hero.name) } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Game settings")
                        } else {
                            Button { downloadOptions = GameSelection(id: hero.id) } label: {
                                Image(systemName: "arrow.down.circle")
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Download options")
                        }
                    }
                }
            }
            .environment(\.colorScheme, .dark)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let shape = RoundedRectangle(cornerRadius: wide ? 20 : 16, style: .continuous)
            HStack(spacing: wide ? 10 : 8) {
                action(hero)
                Button { open(hero) } label: {
                    Label(L("Details"), systemImage: "info.circle")
                }.buttonStyle(DeckButtonStyle())
                if wide {
                    Divider().frame(height: 24).overlay(palette.line).padding(.horizontal, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Run specs")).font(.caption2).foregroundStyle(palette.muted)
                        Text(steam.playtime[hero.id]?.summary ?? size(hero) ?? "Metal · DXMT")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 4)
                    if let installed = hero.installed {
                        Button { settingsEntry = library.steamEntry(installed, title: hero.name) } label: {
                            Image(systemName: "slider.horizontal.3")
                                .frame(width: 38, height: 38)
                                .background(fieldBg, in: Circle())
                                .overlay(Circle().stroke(palette.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.text)
                        .accessibilityLabel("Game settings")
                    } else {
                        Button { downloadOptions = GameSelection(id: hero.id) } label: {
                            Image(systemName: "arrow.down.circle")
                                .frame(width: 38, height: 38)
                                .background(fieldBg, in: Circle())
                                .overlay(Circle().stroke(palette.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.text)
                        .accessibilityLabel("Download options")
                    }
                }
            }
            .padding(wide ? 10 : 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape
                    .fill(isLight ? creamBright.opacity(0.96) : palette.surface.opacity(0.92))
                    .shadow(color: warmShadow.opacity(isLight ? 0.10 : 0.20), radius: 8, y: 4)
            }
            .overlay(shape.stroke(palette.line, lineWidth: 1))
        }
    }

    private func heroMetaText(_ item: SteamGamesRules.Item) -> String? {
        var parts: [String] = []
        if let pt = steam.playtime[item.id]?.summary { parts.append(pt) }
        else if item.installed?.installed == true { parts.append(L("Installed")) }
        else { parts.append(L("Not installed")) }
        if let s = size(item) { parts.append(s) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func itemStatusText(_ item: SteamGamesRules.Item) -> String? {
        let state = SteamGamesRules.status(
            installed: item.installed,
            transfer: steam.downloads[item.id]?.transfer,
            updateAvailable: steam.updateAvailable(appID: item.id, installedBuild: games.builds[item.id], installedBranch: games.branches[item.id])
        )
        return steam.deleting.contains(item.id) ? L("Deleting game…") : state.badge
    }

    private var panelToolbar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.footnote).foregroundStyle(palette.muted)
                    TextField("Search Steam games", text: $search).font(.subheadline).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").font(.footnote).foregroundStyle(palette.muted) }.accessibilityLabel("Clear search") }
                }
                .padding(.horizontal, 11).frame(height: 36)
                .background(fieldBg, in: Capsule())
                .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                if let openUpdates {
                    Button(action: openUpdates) {
                        let icon = Image(systemName: "arrow.down.circle")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: 34)
                        ZStack(alignment: .topTrailing) {
                            if #available(iOS 26.0, *), !reduceTransparency {
                                icon.glassEffect(.regular.interactive(), in: Circle())
                            } else {
                                icon
                                    .background(fieldBg, in: Circle())
                                    .overlay(Circle().stroke(palette.line, lineWidth: 1))
                            }
                            if !steam.downloads.isEmpty {
                                Text("\(steam.downloads.count)")
                                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                                    .background(palette.accent, in: Capsule())
                                    .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.text)
                    .accessibilityLabel("Download queue")
                }
                tools
            }
            HStack(spacing: 8) {
                let chipRow = HStack(spacing: 3) {
                    ForEach(DeckSteamCatalogRules.Filter.allCases, id: \.self) { value in
                        let selectedFilter = filter == value
                        Button { withAnimation(motion) { filter = value } } label: {
                            let label = Text(filterTitle(value))
                                .font(.system(size: 12, weight: selectedFilter ? .semibold : .medium))
                                .foregroundStyle(selectedFilter ? palette.text : palette.muted)
                                .padding(.horizontal, 10).frame(height: 28)
                            if #available(iOS 26.0, *), !reduceTransparency {
                                if selectedFilter {
                                    label
                                        .glassEffect(.regular.interactive(), in: Capsule())
                                        .glassEffectID("catalog-filter", in: filterGlass)
                                } else {
                                    label
                                }
                            } else {
                                label.background(glassFilterCapsule(selected: selectedFilter))
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(selectedFilter ? .isSelected : [])
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("catalog-filters")) } action: {
                            if filterFrames[value] != $0 { filterFrames[value] = $0 }
                        }
                    }
                }
                if #available(iOS 26.0, *), !reduceTransparency {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 4) { chipRow }
                            .padding(3)
                            .coordinateSpace(name: "catalog-filters")
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 8, coordinateSpace: .named("catalog-filters"))
                                    .onChanged { drag in
                                        guard let next = filterFrames.min(by: { abs($0.value.midX - drag.location.x) < abs($1.value.midX - drag.location.x) })?.key,
                                              next != filter else { return }
                                        withAnimation(motion) { filter = next }
                                    }
                            )
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        chipRow
                            .padding(3)
                            .coordinateSpace(name: "catalog-filters")
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 8, coordinateSpace: .named("catalog-filters"))
                                    .onChanged { drag in
                                        guard let next = filterFrames.min(by: { abs($0.value.midX - drag.location.x) < abs($1.value.midX - drag.location.x) })?.key,
                                              next != filter else { return }
                                        withAnimation(motion) { filter = next }
                                    }
                            )
                    }
                    .background(fieldBg, in: Capsule())
                    .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                }
                Text("\(visible.count)").font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 12)
        .background(isLight ? Color(red: 246 / 255, green: 240 / 255, blue: 230 / 255).opacity(0.75) : Color.clear)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.line).frame(height: 1) }
    }

    private func libraryTile(_ item: SteamGamesRules.Item, list: Bool) -> some View {
        let active = heroItem?.id == item.id
        return Button {
            if active { open(item) }
            else {
                withAnimation(motion) { heroID = item.id; focused = item.id }
            }
        } label: {
            if list {
                row(item)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .bottom) {
                        SteamGameArtwork(appID: item.id, backdrop: false)
                            .opacity(item.installed?.installed == true ? 1 : 0.68)
                        if let download = steam.downloads[item.id] {
                            ProgressView(value: download.progress.fraction)
                                .tint(.white)
                                .padding(6)
                        }
                    }
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) { badge(item).padding(5) }
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(palette.line, lineWidth: 1))
                    .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(active ? palette.accent : .clear, lineWidth: 2.5)
                    )
                    .offset(y: active && !reduced && appearance.animations ? -3 : 0)

                    if showTitle || active || focused == item.id {
                        Text(item.name)
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? palette.text : palette.muted)
                            .lineLimit(1)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityAddTraits(active ? .isSelected : [])
        .contextMenu {
            if let game = item.installed, SteamInstallPaths.isManaged(library: game.library) {
                deleteButton(game)
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                if mode == .store {
                    Button(action: backToLibrary) {
                        Label("Back", systemImage: "chevron.left")
                    }.buttonStyle(DeckButtonStyle())
                }
                title; Spacer(); tools
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    if mode == .store {
                        Button(action: backToLibrary) {
                            Label("Back", systemImage: "chevron.left")
                        }.buttonStyle(DeckButtonStyle())
                    }
                    title
                }
                tools
            }
        }
    }

    private var title: some View {
        HStack(spacing: 10) {
            Text(mode == .library ? L("Library") : L("Steam Store")).font(.title2.bold())
            Text("\(visible.count)").font(.caption.monospacedDigit()).foregroundStyle(palette.muted)
            if steam.signedIn { Image(systemName: "person.crop.circle.badge.checkmark").foregroundStyle(palette.accent).accessibilityLabel("Signed in to Steam") }
        }
    }

    private var tools: some View {
        HStack(spacing: 7) {
            if let openAddExecutable {
                Button(action: openAddExecutable) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(fieldBg, in: Circle())
                        .overlay(Circle().stroke(palette.line, lineWidth: 1))
                }.accessibilityLabel("Add executable")
            }
            Menu {
                Picker("Filter", selection: $filter) {
                    ForEach(DeckSteamCatalogRules.Filter.allCases, id: \.self) { value in Text(filterTitle(value)).tag(value) }
                }
                Picker("Library layout", selection: $layout) {
                    Text("Cards").tag("cards"); Text("Capsules").tag("capsules"); Text("List").tag("list")
                }
                Button("Larger cards") { level = min(4, level + 1) }.disabled(level >= 4)
                Button("Smaller cards") { level = max(0, level - 1) }.disabled(level <= 0)
                Toggle("Show game titles", isOn: $showTitle)
                Toggle("Show game sizes", isOn: $showSize)
                Picker("Sort by", selection: $sort) {
                    Text("Last played").tag("played"); Text("Name").tag("name"); Text("Folder size").tag("size")
                }
                Divider()
                Button { Task { await refresh() } } label: {
                    Label("Refresh Steam library", systemImage: "arrow.clockwise")
                }.disabled(steam.refreshing)
                Button { showAccountSettings = true } label: {
                    Label("Steam account and downloads", systemImage: "person.crop.circle")
                }
                Button { clientSignIn.rereadInstalledSignIn() } label: {
                    Label("Read Steam sign-in", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(clientSignIn.phase == .validating)
                .accessibilityIdentifier("steam-reread-installed-signin")
                if openUpdates != nil || openStores != nil || openApps != nil || openAddExecutable != nil || openWorkshop != nil || openSteamClient != nil {
                    Divider()
                    if let openUpdates { Button(L("Download queue")) { openUpdates() } }
                    if let openStores { Button(L("Steam Store")) { openStores() } }
                    if let openWorkshop { Button(L("Steam Workshop")) { openWorkshop() } }
                    if let openApps { Button(L("Local apps")) { openApps() } }
                    if let openAddExecutable { Button(L("Add executable")) { openAddExecutable() } }
                    if let openSteamClient { Button(L("Steam client")) { openSteamClient() } }
                }
            } label: {
                let icon = Image(systemName: layout == "list" ? "list.bullet" : "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 34)
                if #available(iOS 26.0, *), !reduceTransparency {
                    icon.glassEffect(.regular.interactive(), in: Circle())
                } else {
                    icon
                        .background(fieldBg, in: Circle())
                        .overlay(Circle().stroke(palette.line, lineWidth: 1))
                }
            }.accessibilityLabel("Library display")
        }.buttonStyle(.plain).foregroundStyle(palette.text)
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.muted)
                    TextField("Search Steam games", text: $search).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted) }.accessibilityLabel("Clear search") }
                }
                .padding(.horizontal, 12).frame(height: 38)
                .background(fieldBg, in: Capsule())
                .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                if mode == .library { tools }
            }
            let chipRow = HStack(spacing: 6) {
                ForEach(DeckSteamCatalogRules.Filter.allCases, id: \.self) { value in
                    let selectedFilter = filter == value
                    Button { withAnimation(motion) { filter = value } } label: {
                        let label = Text(filterTitle(value)).font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(selectedFilter ? palette.text : palette.muted)
                            .padding(.horizontal, 13).padding(.vertical, 8)
                        if #available(iOS 26.0, *), !reduceTransparency {
                            if selectedFilter {
                                label
                                    .glassEffect(.regular.interactive(), in: Capsule())
                                    .glassEffectID("catalog-filter", in: filterGlass)
                            } else {
                                label
                            }
                        } else {
                            label
                                .background { if selectedFilter { glassFilterCapsule(selected: true) } else { Capsule().fill(fieldBg) } }
                                .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                        }
                    }.buttonStyle(.plain).accessibilityAddTraits(selectedFilter ? .isSelected : [])
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("catalog-filters-compact")) } action: {
                        if compactFilterFrames[value] != $0 { compactFilterFrames[value] = $0 }
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if #available(iOS 26.0, *), !reduceTransparency {
                        GlassEffectContainer(spacing: 6) { chipRow }
                    } else {
                        chipRow
                    }
                }
                .coordinateSpace(name: "catalog-filters-compact")
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8, coordinateSpace: .named("catalog-filters-compact"))
                        .onChanged { drag in
                            guard let next = compactFilterFrames.min(by: { abs($0.value.midX - drag.location.x) < abs($1.value.midX - drag.location.x) })?.key,
                                  next != filter else { return }
                            withAnimation(motion) { filter = next }
                        }
                )
            }
        }
    }

    private var signInCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let text = clientSignIn.statusText {
                HStack(spacing: 10) {
                    if clientSignIn.phase == .validating { ProgressView() }
                    else { Image(systemName: clientSignIn.phase == .failed ? "exclamationmark.circle" : "info.circle") }
                    Text(text).font(.footnote)
                }
            }
            Button { showSignIn = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.plus").font(.title3).foregroundStyle(palette.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(clientSignIn.hasPendingAuthorization ? L("Use another sign-in method") : L("Sign in to Steam")).font(.subheadline.weight(.semibold))
                        Text("Sign in once in Windows Steam. Your account will sync here automatically.").font(.caption).foregroundStyle(palette.muted)
                    }
                    Spacer(); Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.muted)
                }
                .padding(12)
                .background(fieldBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.line, lineWidth: 1))
            }.buttonStyle(.plain)
        }
    }

    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack").font(.system(size: 42, weight: .ultraLight)).foregroundStyle(palette.muted)
            Text(search.isEmpty ? L("No Steam games in this view.") : L("No games match your search.")).font(.subheadline.weight(.semibold))
            if steam.signedIn { Button("Refresh Steam library") { Task { await refresh() } }.buttonStyle(DeckButtonStyle()) }
            if mode == .store {
                Link("Open the official Steam Store", destination: URL(string: "https://store.steampowered.com/")!)
                Text("After purchasing or adding a game to your Steam account, refresh here to download it.")
                    .font(.footnote).foregroundStyle(palette.muted).multilineTextAlignment(.center)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 28)
    }

    private func tile(_ item: SteamGamesRules.Item) -> some View {
        ZStack(alignment: .bottomLeading) {
            SteamGameArtwork(appID: item.id, backdrop: layout != "capsules")
                .matchedGeometryEffect(id: item.id, in: artwork)
            LinearGradient(colors: [.clear, .black.opacity(0.92)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                if showTitle || focused == item.id { Text(item.name).font(.system(size: 11, weight: .bold)).lineLimit(focused == item.id ? 2 : 1) }
                if showSize || focused == item.id, let size = size(item) { Text(size).font(.system(size: 10)).foregroundStyle(.white.opacity(0.75)) }
                if let download = steam.downloads[item.id] { ProgressView(value: download.progress.fraction).tint(palette.accent) }
            }.padding(8).foregroundStyle(.white)
        }
        .aspectRatio(layout == "capsules" ? 5.0 / 7 : 16.0 / 9, contentMode: .fit)
        .overlay(alignment: .topTrailing) { badge(item).padding(6) }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func row(_ item: SteamGamesRules.Item) -> some View {
        HStack(spacing: 12) {
            SteamGameArtwork(appID: item.id, backdrop: true).matchedGeometryEffect(id: item.id, in: artwork)
                .frame(width: 96, height: 54).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.subheadline.bold()).lineLimit(2)
                if let size = size(item) { Text(size).font(.caption).foregroundStyle(palette.muted) }
                if let download = steam.downloads[item.id] { ProgressView(value: download.progress.fraction) }
            }
            Spacer(); badge(item)
        }
        .padding(10)
        .background(fieldBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(palette.line, lineWidth: 1))
    }

    @ViewBuilder private func badge(_ item: SteamGamesRules.Item) -> some View {
        let state = SteamGamesRules.status(installed: item.installed, transfer: steam.downloads[item.id]?.transfer,
                                          updateAvailable: steam.updateAvailable(appID: item.id, installedBuild: games.builds[item.id], installedBranch: games.branches[item.id]))
        if let text = steam.deleting.contains(item.id) ? L("Deleting game…") : state.badge {
            Text(text).font(.system(size: 9.5, weight: .semibold)).padding(.horizontal, 7).padding(.vertical, 4)
                .foregroundStyle(.white).background(.black.opacity(0.72), in: Capsule())
        }
    }

    private func detail(_ item: SteamGamesRules.Item) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button { withAnimation(motion) { selected = nil } } label: {
                    Label(L("Back to library"), systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 14).frame(height: 36)
                        .background {
                            Capsule()
                                .fill(isLight ? creamBright : palette.surface)
                                .shadow(color: warmShadow.opacity(isLight ? 0.08 : 0), radius: 6, y: 2)
                        }
                        .overlay(Capsule().stroke(palette.line, lineWidth: 1))
                }.buttonStyle(.plain)

                ZStack(alignment: .bottomLeading) {
                    Color(red: 22 / 255, green: 18 / 255, blue: 15 / 255)
                    SteamGameArtwork(appID: item.id, backdrop: true)
                        .opacity(0.65)
                    LinearGradient(
                        colors: [Color.black.opacity(0.22), Color.black.opacity(0.55), Color.black.opacity(0.92)],
                        startPoint: .top, endPoint: .bottom
                    )
                    LinearGradient(
                        colors: [Color.black.opacity(0.60), Color.clear],
                        startPoint: .leading, endPoint: .trailing
                    )
                    HStack(alignment: .bottom, spacing: 20) {
                        SteamGameArtwork(appID: item.id, backdrop: false)
                            .frame(width: 112, height: 158)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.22), lineWidth: 1))
                            .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.name)
                                .font(.system(size: 30, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                            if let meta = heroMetaText(item) {
                                Text(meta).font(.subheadline).foregroundStyle(.white.opacity(0.80))
                            }
                            HStack(spacing: 10) {
                                detailPrimaryAction(item)
                                if let installed = item.installed {
                                    Button { settingsEntry = library.steamEntry(installed, title: item.name) } label: {
                                        Label("Game settings", systemImage: "slider.horizontal.3")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 15).frame(height: 44)
                                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.20), lineWidth: 1))
                                    }.buttonStyle(.plain).disabled(steam.deleting.contains(item.id))
                                } else {
                                    downloadOptionsButton(item)
                                }
                            }.padding(.top, 4)
                        }
                    }.padding(22)
                }
                .frame(minHeight: 244)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(palette.line, lineWidth: 1))
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color(red: 22 / 255, green: 18 / 255, blue: 15 / 255))
                        .shadow(color: warmShadow.opacity(isLight ? 0.18 : 0.30), radius: 20, y: 10)
                }

                let kpis: [(String, String)] = [
                    ("Steam", "App ID \(item.id)"),
                    (size(item) ?? "—", L("Installed size")),
                    (steam.playtime[item.id]?.summary ?? (item.installed?.installed == true ? L("Installed") : L("Not installed")), L("Playtime stats")),
                    (item.installed?.installed == true ? L("Ready") : L("Not installed"), L("Install status"))
                ]
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 156), spacing: 12)], spacing: 12) {
                    ForEach(Array(kpis.enumerated()), id: \.offset) { _, card in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(card.0).font(.system(size: 16, weight: .bold)).foregroundStyle(palette.text).lineLimit(1)
                            Text(card.1).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                        }
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isLight ? creamBright : palette.surface)
                                .shadow(color: warmShadow.opacity(isLight ? 0.06 : 0), radius: 10, y: 4)
                        }
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(palette.line, lineWidth: 1))
                    }
                }

                if let download = steam.downloads[item.id] { SteamDownloadStatus(download: download) }
                if let installed = item.installed {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            Button { settingsEntry = library.steamEntry(installed, title: item.name) } label: {
                                Label("Game settings", systemImage: "slider.horizontal.3")
                            }.buttonStyle(DeckButtonStyle())
                                .disabled(steam.deleting.contains(item.id))
                            downloadOptionsButton(item)
                            if SteamInstallPaths.isManaged(library: installed.library) {
                                deleteButton(installed).buttonStyle(DeckButtonStyle())
                            }
                        }
                        if SteamInstallPaths.isManaged(library: installed.library), deletionBlocked {
                            Text("End the Windows session before deleting a game.")
                                .font(.footnote).foregroundStyle(palette.muted)
                        }
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(isLight ? creamBright : palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(palette.line, lineWidth: 1))
                }
                VStack(alignment: .leading, spacing: 12) {
                    SteamGamePreviewContent(appID: item.id)
                    Link("View in the Steam Store", destination: URL(string: "https://store.steampowered.com/app/\(item.id)/")!)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(isLight ? creamBright : palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(palette.line, lineWidth: 1))
            }.padding(20).frame(maxWidth: 1100).frame(maxWidth: .infinity)
        }.refreshable { await refresh() }
    }

    @ViewBuilder private func detailPrimaryAction(_ item: SteamGamesRules.Item) -> some View {
        if steam.deleting.contains(item.id) {
            ProgressView("Deleting game…").tint(.white)
        } else if let download = steam.downloads[item.id] {
            switch download.state {
            case .active, .queued:
                if #available(iOS 26.0, *), !reduceTransparency {
                    Button { steam.pause(item.id) } label: { Label("Pause", systemImage: "pause.fill") }
                        .buttonStyle(DeckButtonStyle(primary: true, steamAccent: true))
                        .environment(\.colorScheme, .dark)
                } else {
                    Button { steam.pause(item.id) } label: {
                        Label("Pause", systemImage: "pause.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Color(red: 24 / 255, green: 20 / 255, blue: 17 / 255))
                            .padding(.horizontal, 18).frame(height: 44)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }.buttonStyle(.plain)
                }
            case .paused, .failed:
                if #available(iOS 26.0, *), !reduceTransparency {
                    Button { steam.install(item.id) } label: { Label("Resume download", systemImage: "arrow.down.circle") }
                        .buttonStyle(DeckButtonStyle(primary: true, steamAccent: true))
                        .disabled(!steam.signedIn)
                        .environment(\.colorScheme, .dark)
                } else {
                    Button { steam.install(item.id) } label: {
                        Label("Resume download", systemImage: "arrow.down.circle")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Color(red: 24 / 255, green: 20 / 255, blue: 17 / 255))
                            .padding(.horizontal, 18).frame(height: 44)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }.buttonStyle(.plain).disabled(!steam.signedIn)
                }
            }
        } else if let installed = item.installed, installed.installed {
            if #available(iOS 26.0, *), !reduceTransparency {
                DeckCatalogPlayButton(disabled: library.launching || !steam.deleting.isEmpty) {
                    play(library.steamEntry(installed, title: item.name))
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .buttonStyle(DeckButtonStyle(primary: true, steamAccent: true))
                .environment(\.colorScheme, .dark)
            } else {
                DeckCatalogPlayButton(disabled: library.launching || !steam.deleting.isEmpty) {
                    play(library.steamEntry(installed, title: item.name))
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color(red: 24 / 255, green: 20 / 255, blue: 17 / 255))
                        .padding(.horizontal, 20).frame(height: 44)
                        .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                }.buttonStyle(.plain)
            }
        } else if item.owned != nil {
            if #available(iOS 26.0, *), !reduceTransparency {
                Button { steam.install(item.id) } label: { Label("Download", systemImage: "arrow.down.circle") }
                    .buttonStyle(DeckButtonStyle(primary: true, steamAccent: true))
                    .disabled(!steam.signedIn)
                    .environment(\.colorScheme, .dark)
            } else {
                Button { steam.install(item.id) } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color(red: 24 / 255, green: 20 / 255, blue: 17 / 255))
                        .padding(.horizontal, 20).frame(height: 44)
                        .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }.buttonStyle(.plain).disabled(!steam.signedIn)
            }
        }
    }

    private func downloadOptionsButton(_ item: SteamGamesRules.Item) -> some View {
        Button { downloadOptions = GameSelection(id: item.id) } label: {
            Label("Download options", systemImage: "arrow.down.circle")
        }.buttonStyle(DeckButtonStyle()).disabled(steam.deleting.contains(item.id))
    }

    private var deletionBlocked: Bool {
        steam.inSession || library.current != nil || library.startingScreen || DeckSteamLaunchPreparation.shared.presented
    }

    private func deleteButton(_ game: DockGame) -> some View {
        Button(role: .destructive) { deleteSelection = game } label: {
            Label("Delete game", systemImage: "trash").foregroundStyle(.red)
        }
        .disabled(deletionBlocked || !steam.deleting.isEmpty)
        .accessibilityIdentifier("steam-delete-game-\(game.id)")
    }

    @ViewBuilder private func action(_ item: SteamGamesRules.Item, compact: Bool = false, onDarkStage: Bool = false) -> some View {
        if steam.deleting.contains(item.id) {
            ProgressView("Deleting game…")
        } else if let download = steam.downloads[item.id] {
            switch download.state {
            case .active, .queued:
                Button { steam.pause(item.id) } label: { Label("Pause", systemImage: "pause.fill") }.buttonStyle(DeckButtonStyle())
            case .paused, .failed:
                Button { steam.install(item.id) } label: { Label("Resume download", systemImage: "arrow.down.circle") }
                    .buttonStyle(DeckButtonStyle(primary: !compact, steamAccent: onDarkStage)).disabled(!steam.signedIn)
            }
        } else if let installed = item.installed, installed.installed {
            DeckCatalogPlayButton(disabled: library.launching || !steam.deleting.isEmpty) {
                play(library.steamEntry(installed, title: item.name))
            } label: { Label("Play", systemImage: "play.fill") }
                .buttonStyle(DeckButtonStyle(primary: !compact, steamAccent: onDarkStage))
        } else if item.owned != nil {
            Button { steam.install(item.id) } label: { Label("Download", systemImage: "arrow.down.circle") }
                .buttonStyle(DeckButtonStyle(primary: !compact, steamAccent: onDarkStage)).disabled(!steam.signedIn)
        }
    }

    private func size(_ item: SteamGamesRules.Item) -> String? {
        let bytes = recorded[item.id]?.bytes ?? item.owned?.installBytes.map { Int64(clamping: $0) }
        return bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    private func filterTitle(_ value: DeckSteamCatalogRules.Filter) -> String {
        switch value {
        case .all: return L("All games")
        case .installed: return L("Installed")
        case .notInstalled: return L("Not installed")
        case .downloads: return L("Downloads")
        }
    }

    private func open(_ item: SteamGamesRules.Item) {
        focused = item.id
        withAnimation(motion) { selected = item.id }
    }

    private func refresh() async {
        games.refresh()
        if steam.signedIn { await steam.refreshLibrary(interactive: true) }
    }

    private func navigate(_ command: String) {
        if command == "back" {
            if selected != nil { withAnimation(motion) { selected = nil } }
            else if mode == .store { backToLibrary() }
            return
        }
        guard selected == nil else {
            if command == "accept", let id = selected, let item = allItems.first(where: { $0.id == id }),
               let game = item.installed, game.installed, steam.downloads[id] == nil {
                play(library.steamEntry(game, title: item.name))
            }
            return
        }
        let items = visible
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == focused } ?? 0
        if command == "accept" { open(items[index]); return }
        let delta: Int
        switch command {
        case "left": delta = -1
        case "right": delta = 1
        case "up": delta = -columns
        case "down": delta = columns
        default: return
        }
        focused = items[min(items.count - 1, max(0, index + delta))].id
    }
}

private struct DeckCatalogPlayButton<Label: View>: View {
    let disabled: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var buttonFrame: CGRect = .zero

    var body: some View {
        Button {
            DeckSteamLaunchPreparation.shared.recordLaunchOrigin(buttonFrame)
            action()
        } label: {
            label()
        }
        .disabled(disabled)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            if buttonFrame != $0 { buttonFrame = $0 }
        }
    }
}

private struct DeckSteamTileStyle: ButtonStyle {
    let focused: Bool
    @State private var hovered = false
    @Environment(\.deckPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ObservedObject private var appearance = DeckAppearance.shared
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(focused || hovered ? palette.accent : palette.line, lineWidth: focused || hovered ? 2 : 1))
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(reduced || !appearance.animations ? nil : .spring(response: 0.28, dampingFraction: 0.5), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

struct DeckSteamCatalogDisplaySettings: View {
    @ConfigStorage("mdeck.steam.catalog.layout") private var layout = "cards"
    @ConfigStorage("mdeck.steam.catalog.level") private var level = 2
    @ConfigStorage("mdeck.steam.catalog.title") private var showTitle = true
    @ConfigStorage("mdeck.steam.catalog.size") private var showSize = true
    var body: some View {
        Section {
            Picker("Library layout", selection: $layout) {
                Text("Cards").tag("cards"); Text("Capsules").tag("capsules"); Text("List").tag("list")
            }
            Stepper(value: $level, in: 0...4) { LabeledContent("Card size", value: "\(min(4, max(0, level)) + 1) / 5") }
            Toggle("Show game titles", isOn: $showTitle)
            Toggle("Show game sizes", isOn: $showSize)
        } header: { Text("Library display") } footer: {
            Text("The Steam library and store share these display settings.")
        }
    }
}
