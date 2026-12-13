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
    @State private var settings = SteamRegionSetting()
    @State private var choosing = false
    @State private var saveFailed = false

    var body: some View {
        Button { choosing = true } label: {
            LabeledContent("下载地区", value: settings.regionLabel)
        }
        .onAppear { settings = SteamRegionSetting() }
        .sheet(isPresented: $choosing, onDismiss: { settings = SteamRegionSetting() }) {
            SteamRegionPicker(selection: settings.cell)
        }
        Text("仅影响 mdeck 下载。下一次安装、更新或暂停后继续时生效。实际服务器由 Steam 分配。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        Picker("内容下载模式", selection: Binding(
            get: { settings.mode },
            set: { mode in
                saveFailed = !SteamRegionSetting.save(mode: mode)
                settings = SteamRegionSetting()
            })) {
            Text("仅使用中国大陆内容节点").tag(SteamRegionSetting.Mode.mainland)
            Text("仅验证中国大陆内容节点").tag(SteamRegionSetting.Mode.probe)
            Text("普通下载（允许境外和局域网）").tag(SteamRegionSetting.Mode.ordinary)
        }
        if settings.restricted {
            Text(settings.probe
                 ? (settings.mainlandAllowHTTP
                    ? "只验证一个已授权仓库的清单和一个分块（优先 HTTPS，允许大陆 HTTP 授权节点），随后暂停，不写入安装记录。工坊暂停。要实际安装，请切回仅使用中国大陆内容节点。"
                    : "只验证一个免费公开仓库的清单和一个分块，随后暂停。工坊暂停。要实际安装，请切回仅使用中国大陆内容节点。")
                 : "默认实际安装和更新，包括付费游戏、DLC、共享运行库和工坊仓库。没有可信清单或合规分块时暂停并保留进度。工坊直链无法核实来源，将暂停。")
                .font(.footnote)
            Toggle("允许大陆节点使用 HTTP 授权下载", isOn: Binding(
                get: { settings.mainlandAllowHTTP },
                set: { enabled in
                    saveFailed = !SteamRegionSetting.save(mainlandAllowHTTP: enabled)
                    settings = SteamRegionSetting()
                }))
            Text(settings.mainlandAllowHTTP
                 ? "账号登录凭据、Refresh Token 与 32 字节仓库解密密钥全程仅走加密 CM 通道，绝不通过 HTTP 发送。HTTP 仅向三个中国大陆节点发送短期 CDN 下载令牌、清单请求码并接收加密内容，所有文件落盘前均做本地 AES 解密与 SHA-1 校验。关闭后回退为仅允许 HTTPS 授权模式。"
                 : "已关闭 HTTP 授权下载：仅允许大陆 HTTPS 节点接收授权令牌与清单请求码，HTTP 仅传明确免令牌的免费公开加密块。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("按 Steam 目录、大陆地区表和指定域名筛选，无法独立确认物理机房。请选上海等大陆地区。不使用境外备用节点、代理或局域网。登录和控制服务不受限制。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("普通下载可能访问境外内容节点和局域网。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Toggle("优先使用 Steam 国内节点", isOn: Binding(
                get: { settings.regional },
                set: { enabled in
                    saveFailed = !SteamRegionSetting.save(regional: enabled)
                    settings = SteamRegionSetting()
                }))
            Text("仅用于 Steam 允许免令牌下载的免费游戏公开分块。国内节点优先用 HTTPS。仅支持 HTTP 时只传加密分块，网络可见域名、仓库编号和分块哈希。校验失败或不符合条件时自动改用常规 HTTPS。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if saveFailed { Text("设置未保存，请检查可用空间。").foregroundStyle(.red) }
        Text("Madeira 原版下载使用 8 路并发，只有普通模式可使用 16 路局域网传输。")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
        if SteamRegionSetting.save(cell: value) { dismiss() } else { failed = true }
    }

    var body: some View {
        let results = SteamDownloadRegion.search(query)
        NavigationStack {
            List {
                Section {
                    Button { save("") } label: {
                        HStack {
                            Text("自动 · 跟随 Steam 登录地区")
                            Spacer()
                            if selection == nil { Image(systemName: "checkmark") }
                        }
                    }
                    DisclosureGroup("自定义 CellID", isExpanded: $custom) {
                        HStack {
                            TextField("1 至 4294967295", text: $draft).keyboardType(.numberPad)
                            Button("保存") { save(draft) }.buttonStyle(.borderless)
                                .disabled(SteamRegionSetting.number(draft) == nil)
                        }
                        if !draft.isEmpty && SteamRegionSetting.number(draft) == nil {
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
