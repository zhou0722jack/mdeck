// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import SwiftUI

// MARK: - Settings › Steam

/// The library's Steam settings: the signed-in account, Sign in / Sign out
/// (SteamSignIn; the token stays in its Keychain store), language, cloud and
/// download settings. Presented from the store's account button.
struct SteamSettingsSection: View {
    /// Opens Steam sign-in. LibraryView presents the sheet from the
    /// Settings Form: a sheet attached to this section closed again as soon as it
    /// slid up whenever the Form rebuilt its rows.
    let open: (SettingsSheet) -> Void
    @ObservedObject private var signIn = SteamSignInModel.shared
    @ObservedObject private var cloud = SteamCloudSetting.shared
    @State private var confirmSignOut = false
    /// Settings › Steam › Game language (SteamLanguage); "" follows the device.
    @State private var language = SteamLanguage.chosen ?? ""
    /// Settings › Steam › Downloads from PCs on this network (SteamLANSetting).
    @State private var lanOn = SteamLANSetting.enabled
    /// A fixed PC address; "" finds the PC through Steam.
    @State private var lanHost = SteamLANSetting.host

    /// Shown when the native Steam account connection is available.
    static var shown: Bool { SteamSignIn.isEnabled }

    var body: some View {
        Section {
            if let name = signIn.accountName {
                LabeledContent("Signed in as", value: name)
                Button("Sign out of Steam", role: .destructive) { confirmSignOut = true }
            } else {
                Button { open(.steamSignIn) } label: { Label("Sign in to Steam", systemImage: "person.crop.circle.badge.plus") }
            }
            Picker("Game language", selection: $language) {
                Text(LF("Device language (%@)", String(describing: (SteamLanguage.name(SteamLanguage.device))))).tag("")
                ForEach(SteamLanguage.all, id: \.code) { Text($0.name).tag($0.code) }
            }
            .pickerStyle(.navigationLink)
            .onChange(of: language) { _, value in SteamLanguage.choose(value.isEmpty ? nil : value) }
            // Off: no Steam Cloud checks, transfers or prompts before Play (docs/STEAM_CLOUD.md).
            if SteamOwnedLibrary.enabled {
                Toggle("Steam Cloud saves", isOn: $cloud.on)
                SteamCDNSettingsRows()
                Toggle("Downloads from PCs on this network", isOn: $lanOn)
                    .onChange(of: lanOn) { _, value in SteamLANSetting.enabled = value }
                if lanOn {
                    LabeledContent("PC address") {
                        TextField("Automatic", text: $lanHost)
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(lanHost.isEmpty || SteamLANSetting.isValidAddress(lanHost) ? Color.primary : Color.red)
                    }
                    .onChange(of: lanHost) { _, value in
                        let trimmed = value.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty || SteamLANSetting.isValidAddress(trimmed) { SteamLANSetting.host = trimmed }
                    }
                }
            }
        } header: {
            Text("Steam")
        } footer: {
            Text("Game language: the language Steam downloads install, and the one Steam tells the game to use. A game without it gets English. Installed games keep their language until you choose Download in their page.\n\nDownloads from PCs on this network: a game's download comes first from a PC on the same network whose Steam has it installed and up to date, through Steam's local network game transfers (Steam on the PC: same account, Settings › Downloads › Game file transfer over local network on, no download or game running). Anything the PC does not have comes from Steam's servers. Madeira finds the PC through Steam and shows up in the account's devices as \"Madeira\". PC address: only when the PC is not found; its IP address on this network.\n\nMadeira keeps a Steam sign-in token in this device's Keychain, for this device only. Signing out removes it.")
        }
        .confirmationDialog("Sign out of Steam?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { signIn.signOut() }
        }
        .onAppear { signIn.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SteamSignIn.didChange)) { _ in signIn.refresh() }
    }
}

struct SteamCDNSettingsRows: View {
    @State private var settings = SteamCDNSettings()
    @State private var choosingRegion = false
    @State private var failed = false

    var body: some View {
        LabeledContent("下载地区") {
            Button { choosingRegion = true } label: {
                HStack {
                    Text(settings.regionLabel).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.right").font(.caption)
                }
            }.buttonStyle(.borderless)
        }
        .sheet(isPresented: $choosingRegion, onDismiss: { settings = SteamCDNSettings() }) {
            SteamRegionPicker(selection: settings.cell)
        }
        .onAppear { settings = SteamCDNSettings() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsFile.changed)) { _ in settings = SteamCDNSettings() }
        Stepper("分块并发：\(settings.chunks)", value: Binding(
            get: { settings.chunks }, set: {
                failed = !SteamCDNSettings.save(chunks: $0)
                settings = SteamCDNSettings()
            }
        ), in: SteamCDNSettings.range)
        Toggle("国内节点兼容下载", isOn: Binding(
            get: { settings.publicChunks }, set: {
                failed = !SteamCDNSettings.save(publicChunks: $0)
                settings = SteamCDNSettings()
            }
        ))
        Text("优先 HTTPS。仅当所在地区没有 HTTPS 节点时，允许指定国内节点用 HTTP 传输无需凭证的公开游戏分块。分块会校验，网络可见分块标识。关闭后仅用 HTTPS。下次下载或续传生效。")
            .font(.footnote).foregroundStyle(.secondary)
        if failed { Text("无法写入 madeira.cfg，请重试。").foregroundStyle(.red) }
    }
}

struct SteamConnectivityTest: View {
    @State private var running = false
    @State private var lines: [String] = []
    var body: some View {
        Button {
            if !running { lines = [] }
            running.toggle()
        } label: {
            HStack {
                Label(running ? "取消连通性测试" : "测试 Steam 下载连通性", systemImage: "network")
                if running { Spacer(); ProgressView() }
            }
        }
        .task(id: running) {
            guard running else { return }
            defer { if !Task.isCancelled { running = false } }
            do {
                let report = try await SteamDownloadDiagnostic.test(automatic: SteamOwnedLibrary.shared.downloadCell)
                try Task.checkCancellation()
                lines = report
            } catch {
                if !Task.isCancelled { lines = ["暂时无法完成测试，请检查网络后重试。"] }
            }
        }
        .onDisappear { running = false }
        if running || !lines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("按 CS2（730）的地区规则查询 Steam 目录，检查 HTTPS 节点响应。无需登录，不能据此判断授权或实际下载速度。")
                    .foregroundStyle(.secondary)
                ForEach(lines.indices, id: \.self) { index in
                    Text(verbatim: lines[index]).textSelection(.enabled)
                }
            }.font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SteamRegionPicker: View {
    let selection: UInt32?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var draft = ""
    @State private var custom = false
    @State private var failed = false

    private func save(_ value: String) {
        if SteamCDNSettings.save(cell: value) { dismiss() } else { failed = true }
    }

    var body: some View {
        let results = SteamDownloadRegion.search(query)
        NavigationStack {
            List {
                Section {
                    Button { save("") } label: {
                        HStack {
                            Text("自动")
                            Spacer()
                            if selection == nil { Image(systemName: "checkmark") }
                        }
                    }
                    DisclosureGroup("自定义 CellID", isExpanded: $custom) {
                        HStack {
                            TextField("1 至 4294967295", text: $draft).keyboardType(.numberPad)
                            Button("保存") { save(draft) }.buttonStyle(.borderless)
                                .disabled(SteamCDNSettings.number(draft) == nil)
                        }
                        if !draft.isEmpty && SteamCDNSettings.number(draft) == nil {
                            Text("请输入 1 至 4294967295 的整数，不带前导零。")
                                .foregroundStyle(.secondary).font(.footnote)
                        }
                    }
                }
                Section("下载地区（\(results.count)）") {
                    if results.isEmpty {
                        Text(SteamDownloadRegion.all.isEmpty ? "地区列表不可用" : "没有匹配的地区")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(results) { region in
                        Button { save(String(region.id)) } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(region.zh).foregroundStyle(.primary)
                                    Text(region.en).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selection == region.id { Image(systemName: "checkmark") }
                                Text(String(region.id)).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载地区")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "地区名、英文名或 CellID")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .alert("无法写入 madeira.cfg，请重试。", isPresented: $failed) { Button("好") {} }
            .onAppear { draft = selection.map(String.init) ?? "" }
        }
    }
}

struct SteamAccountSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var signIn = false
    var body: some View {
        NavigationStack {
            Form {
                SteamSettingsSection { route in
                    if case .steamSignIn = route { signIn = true }
                }
                .listRowBackground(DeckAppearance.shared.palette().surface)
            }
            .modifier(DeckFormSkin())
            .navigationTitle("Steam account and downloads")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .sheet(isPresented: $signIn) { SteamSignInView() }
    }
}

// MARK: - Madeira Dock in the library

extension LibraryEntry {
    static let dockSessionID = UUID(uuidString: "5D0C4A3E-2B7F-4C61-9E0A-6B1D2F3C4E5A")!

    /// A Dock start from the library runs as a library session (full-screen
    /// view, starting screen, in-game menu, one session per run) with this
    /// entry. It is a desktop session: explorer's virtual desktop runs the
    /// host. It is never saved to the library.
    static func dockSession(title: String, width: Int, height: Int) -> LibraryEntry {
        var entry = LibraryEntry(title: title.isEmpty ? "Madeira Dock" : title, relativePath: "windows/system32/explorer.exe", bits: 64)
        entry.id = dockSessionID; entry.desktop = true; entry.resolution = "\(width)x\(height)"
        entry.graphicsAPI = "Madeira Dock"
        return entry
    }
}
