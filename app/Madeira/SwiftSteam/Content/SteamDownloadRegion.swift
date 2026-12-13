// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// App 7 client_cell_list joined to Valve's DownloadRegion_* labels, not server locations.
struct SteamDownloadRegion: Decodable, Identifiable {
    let id: UInt32
    let key: String
    let zh: String
    let en: String
    let steamChina: Bool

    static let all: [Self] = {
        guard let url = Bundle.main.url(forResource: "SteamDownloadRegions", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return decode(data).sorted {
            if $0.steamChina != $1.steamChina { return $0.steamChina }
            return $0.en < $1.en
        }
    }()

    static func decode(_ data: Data) -> [Self] {
        guard let rows = try? JSONDecoder().decode([Self].self, from: data),
              rows.allSatisfy({ $0.id > 0 && !$0.zh.isEmpty && !$0.en.isEmpty && !$0.key.isEmpty }),
              Set(rows.map(\.id)).count == rows.count else { return [] }
        return rows
    }

    static func search(_ query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return all }
        return all.filter { row in
            let names = "\(row.zh) \(row.en) \(row.key)"
            return terms.allSatisfy { term in
                if term.allSatisfy(\.isNumber) { return term == String(row.id) }
                return names.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }
}

/// Snapshot the shared [ui] section once per install or resume.
struct SteamRegionSetting: Equatable {
    static let cellKey = "madeira.steam.cellID"
    static let regionalKey = "madeira.steam.regionalPublicChunks"
    static let mainlandAllowHTTPKey = "madeira.steam.mainlandAllowHTTPToken"
    enum Mode: String { case mainland, probe, ordinary }
    static let modeKey = "madeira.steam.contentMode"
    let mode: Mode
    var probe: Bool { mode == .probe }
    var restricted: Bool { mode != .ordinary }
    var strict: Bool { mode == .mainland }
    let regional: Bool
    let mainlandAllowHTTP: Bool
    let cell: UInt32?

    static func number(_ text: String) -> UInt32? {
        guard let n = UInt32(text), n > 0, String(n) == text else { return nil }
        return n
    }

    init(_ store: SettingsFile = .shared) {
        let ui = store.values("ui")
        // Build 145's mainlandProbe never expressed consent to ordinary downloads.
        mode = ui[Self.modeKey].flatMap(Mode.init(rawValue:)) ?? .mainland
        regional = ui[Self.regionalKey].map { $0 == "true" } ?? true
        mainlandAllowHTTP = ui[Self.mainlandAllowHTTPKey].map { $0 == "true" } ?? true
        cell = ui[Self.cellKey].flatMap(Self.number)
    }

    static func save(mode: Mode, to store: SettingsFile = .shared) -> Bool {
        store.update("ui", [(modeKey, mode.rawValue), ("madeira.steam.mainlandProbe", nil)])
    }

    static func save(regional: Bool, to store: SettingsFile = .shared) -> Bool {
        store.update("ui", [(regionalKey, regional ? "true" : "false")])
    }

    static func save(mainlandAllowHTTP: Bool, to store: SettingsFile = .shared) -> Bool {
        store.update("ui", [(mainlandAllowHTTPKey, mainlandAllowHTTP ? "true" : "false")])
    }

    var regionLabel: String {
        guard let cell else { return "自动 · 跟随 Steam 登录地区" }
        let name = SteamDownloadRegion.all.first { $0.id == cell }?.zh ?? "自定义"
        return "\(name) · \(cell)"
    }

    static func save(cell: String, to store: SettingsFile = .shared) -> Bool {
        guard cell.isEmpty || number(cell) != nil else { return false }
        return store.update("ui", [(cellKey, cell.isEmpty ? nil : cell)])
    }
}
