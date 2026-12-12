//
//  GameProfiles.swift
//  Madeira
//
//  Runtime sections in Documents/madeira.cfg. Never read legacy GameConfigs.
//

import Foundation

struct GameProfile {
    let windowsPath: String

    var scope: String {
        if windowsPath.caseInsensitiveCompare(SteamClient.settingsWindowsExecutable) == .orderedSame { return "steam" }
        return String(format: "game.%016llx", LibraryPrefs.stableHash(windowsPath.lowercased()))
    }

    @discardableResult func write(_ value: String, replacing expected: String? = nil) -> Bool {
        SettingsFile.shared.edit { doc in
            if let expected, expected != doc.text(scope) { throw CocoaError(.fileWriteUnknown) }
            try doc.replace(scope, value)
        }
    }

    var text: String {
        get { SettingsFile.shared.text(scope) }
        nonmutating set { write(newValue) }
    }

    /// key -> value, the last line winning, as the native reader does.
    var values: [String: String] { MadeiraConfig.parse(text) }

    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces) }
        }
        return out
    }

    /// True when the file sets anything at all.
    var hasSettings: Bool { !values.isEmpty }
}
