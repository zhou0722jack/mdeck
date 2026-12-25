//
//  LibraryBCD.swift
//  Madeira
//
//  madeira-bcd: this fork's per-game options inside upstream's library.
//
//  A game's madeira-bcd options are keyed by its Windows path: the switches in
//  LibraryPrefs (AVX, Wine's C++ runtime, NVIDIA) and the game's own config
//  file (GameProfiles.swift: any madeira.cfg key or env.NAME line).
//

import Foundation
import Metal

/// What a launch exports on top of the exe, its arguments and its screen.
enum BCDLaunch {
    /// The switches every launch of a game applies. Everything is set or unset, so a
    /// previous launch's choice never leaks into this one.
    static func applyExtras(avx: Bool, wineVCRT: Bool, nvidia: Bool, olderNvidia: Bool = false, card: GPUCard? = nil,
                            profile: GameProfile?) {
        if avx { setenv("MADEIRA_FEX_AVX", "1", 1) } else { unsetenv("MADEIRA_FEX_AVX") }
        applyJapanese(false)   // applyLibrary turns it on for a game that has it
        if wineVCRT { setenv("MADEIRA_WINE_VCRT", "1", 1) } else { unsetenv("MADEIRA_WINE_VCRT") }
        var dxmtExtra: [String] = []
        if nvidia {
            setenv("DXMT_ENABLE_NVEXT", "1", 1)
            // The same GeForce RTX 3060 (10DE:2544) win32u registers as the
            // display adapter (sysparams_ios.c, ios_virtual_gpu_ids); merged
            // into DXMT_CONFIG by ContentView.
            dxmtExtra.append("dxgi.customDeviceId=2544")
            // DXGI's output carries user32's monitor handle and user32's mode
            // list, so a game can find its monitor on the adapter. Default-on
            // in this fork until the build 222 switch to upstream, where both
            // became 32-bit-only switches; Ghost of Tsushima has said "No
            // installed graphics card ... monitor connected to it" on every
            // launch since (logs 2026-10-01 16:15 / 16:16 / 17:04; 2026-09-28
            // ran with both). A game file's env.NAME = 0 still wins.
            setenv("DXMT_WSI_MONITOR_IDENTITY", "1", 1)
            setenv("DXMT_WSI_MODE_TABLE", "1", 1)
        } else {
            unsetenv("DXMT_ENABLE_NVEXT")
            unsetenv("DXMT_WSI_MONITOR_IDENTITY")
            unsetenv("DXMT_WSI_MODE_TABLE")
        }
        // "Older NVIDIA card (Direct3D 9)": after the NVIDIA ids, so its D3D9 ids win.
        if olderNvidia { dxmtExtra += D3D9Identity.olderNvidia.options }
        // "Graphics card the game sees" (GPUCards.swift): the same card in DXGI,
        // Direct3D 9, NVAPI and Windows' adapter. applyLibrary turns both NVIDIA
        // switches off when one is chosen, so nothing above names another card.
        if let card {
            let metalName = MTLCreateSystemDefaultDevice()?.name
            dxmtExtra += GPUCards.dxmtOptions(card, metalName: metalName)
            for (name, value) in GPUCards.environment(card, metalName: metalName) {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        } else {
            for name in GPUCards.identityNames { unsetenv(name) }
        }
        // The game's own settings (GameProfiles.swift).
        MadeiraConfig.stage(profile: profile?.text ?? "")
        if dxmtExtra.isEmpty { unsetenv("MADEIRA_DXMT_EXTRA") }
        else { setenv("MADEIRA_DXMT_EXTRA", dxmtExtra.joined(separator: ";"), 1)   /* DXMT splits on ";" */ }
    }

    /// "Japanese locale" (Game details › Compatibility): MADEIRA_JAPANESE, read by
    /// WineProcessBridge.m before the wineserver starts (the font and the Japanese font
    /// names go into the prefix) and when Wine starts (LC_ALL = ja_JP.UTF-8, so code page
    /// 932, and the extra code page tables). Off: a Japanese locale an earlier launch
    /// exported is taken back; madeira.cfg's and the game file's own env lines are
    /// exported again after this, so a line there still applies.
    static func applyJapanese(_ on: Bool) {
        if on {
            setenv("MADEIRA_JAPANESE", "1", 1)
        } else {
            unsetenv("MADEIRA_JAPANESE")
            if let lc = getenv("LC_ALL"), String(cString: lc).hasPrefix("ja") {
                unsetenv("LC_ALL"); unsetenv("LANG"); unsetenv("MADEIRA_NLS_EXTRA")
            }
        }
    }

    struct ResolvedGPU: Equatable {
        let card: GPUCard?
        let nvidia: Bool
        let olderNvidia: Bool
        let inheritedSteamGPU: Bool
    }

    /// Resolves the effective GPU switches (`gpuCard`, `nvidia`, `olderNvidia`)
    /// for a library launch.
    ///
    /// Build 132: when launching a customized Steam game through Steam.exe
    /// (`steamClientAppID != nil`, `steamUseGlobalSettings == false`,
    /// `settingsWindowsPath != SteamClient.settingsWindowsExecutable`), inherit
    /// Steam's `nvidia` (and safely `olderNvidia` / `gpuCard`) whenever the game
    /// entry left that choice unset (`nil`). Any explicit choice on the game
    /// entry — including explicitly turning `nvidia` off (`false`) or picking a
    /// `gpuCard` — always wins.
    static func resolvedGPU(for entry: LibraryEntry) -> ResolvedGPU {
        let path = entry.settingsWindowsPath
        if let ownCard = GPUCards.card(LibraryPrefs.gpuCard(path)) {
            return ResolvedGPU(card: ownCard, nvidia: false, olderNvidia: false, inheritedSteamGPU: false)
        }
        let steamPath = SteamClient.settingsWindowsExecutable
        let canInheritSteam = entry.desktop != true
            && ((entry.steamClientAppID != nil && entry.steamUseGlobalSettings == false) || entry.steamAppID != nil)
            && path.caseInsensitiveCompare(steamPath) != .orderedSame
        guard canInheritSteam else {
            return ResolvedGPU(
                card: nil,
                nvidia: LibraryPrefs.nvidia(path),
                olderNvidia: LibraryPrefs.olderNvidia(path),
                inheritedSteamGPU: false
            )
        }
        let ownNvidia = LibraryPrefs.nvidiaExplicit(path) ?? entry.reportNVIDIA
        let ownOlderNvidia = LibraryPrefs.olderNvidiaExplicit(path)
        let steamCard = GPUCards.card(LibraryPrefs.gpuCard(steamPath))
        if let steamCard, ownNvidia == nil, ownOlderNvidia == nil {
            return ResolvedGPU(card: steamCard, nvidia: false, olderNvidia: false, inheritedSteamGPU: true)
        }
        let steamNvidia = steamCard == nil && LibraryPrefs.nvidia(steamPath)
        let steamOlderNvidia = steamCard == nil && LibraryPrefs.olderNvidia(steamPath)
        let nvidia = ownNvidia ?? steamNvidia
        let olderNvidia = ownOlderNvidia ?? steamOlderNvidia
        let inherited = (ownNvidia == nil && steamNvidia) || (ownOlderNvidia == nil && steamOlderNvidia)
        return ResolvedGPU(card: nil, nvidia: nvidia, olderNvidia: olderNvidia, inheritedSteamGPU: inherited)
    }

    /// A start from upstream's library: this game's madeira-bcd options. The
    /// FPS limit is the entry's (upstream's FPS picker, which offers 40 FPS too).
    static func applyLibrary(_ entry: LibraryEntry) {
        MadeiraConfig.stage()
        if entry.desktop == true {
            applyExtras(avx: false, wineVCRT: false, nvidia: false, profile: nil)
            return
        }
        let path = entry.settingsWindowsPath
        let profile = GameProfile(windowsPath: path)
        // Build 130: when a customized Steam library game runs through Steam.exe
        // (steamUseGlobalSettings == false), layer Steam's own base GameProfile
        // underneath the game's settings so CEF/memory/FEX base lines are kept
        // while any key set by the game still wins.
        let hasSteamBase = (entry.steamClientAppID != nil || entry.steamAppID != nil) && profile.scope != "steam"
        // A chosen card replaces both NVIDIA switches; customized Steam games
        // inherit unset Steam GPU switches through resolvedGPU(for:).
        let gpu = resolvedGPU(for: entry)
        let card = gpu.card
        let nvidia = gpu.nvidia
        let olderNvidia = gpu.olderNvidia
        applyExtras(avx: LibraryPrefs.avx(path, steam: hasSteamBase), wineVCRT: LibraryPrefs.wineVCRT(path, steam: hasSteamBase),
                    nvidia: nvidia, olderNvidia: olderNvidia, card: card, profile: profile)
        if hasSteamBase { MadeiraConfig.stage(profile: profile.text, steam: SettingsFile.shared.text("steam")) }
        applyJapanese(LibraryPrefs.japanese(path, steam: hasSteamBase))
        if let appID = entry.steamAppID ?? entry.steamClientAppID {
            if let card { D3D9Identity.syncGamePrefs(appID: appID, card: card) }
            else { D3D9Identity.syncGamePrefs(appID: appID, olderNvidia: olderNvidia) }
        }
        let program = path.split(separator: "\\").last.map(String.init) ?? path
        let cardLog = card.map { $0.id + " " + $0.vendorHex + ":" + $0.deviceHex } ?? "-"
        LogStore.shared.log("[bcd] library launch \(program): avx=\(LibraryPrefs.avx(path) ? 1 : 0) "
                            + "wine-vcrt=\(LibraryPrefs.wineVCRT(path) ? 1 : 0) nvidia=\(nvidia ? 1 : 0) "
                            + "older-nvidia=\(olderNvidia ? 1 : 0) gpu-card=\(cardLog) "
                            + "japanese=\(LibraryPrefs.japanese(path) ? 1 : 0) "
                            + "game-config=\(profile.hasSettings ? 1 : 0) steam-base=\(hasSteamBase ? 1 : 0)"
                            + (gpu.inheritedSteamGPU ? " steam-gpu=1" : ""))
    }

    /// "Pause threads fully" (Game details › Compatibility): MADEIRA_REAL_SUSPEND for
    /// this session, or nil to leave it unset. Without it a Wine SuspendThread only
    /// snapshots the target's registers while the thread keeps running (ml730,
    /// build/wineserver/mach_ios.c). A Unity IL2CPP game's garbage collector suspends
    /// every thread and scans its stack: with the threads still running it freed
    /// objects in use, and Megabonk crashed while loading (c0000005 at a scrambled
    /// address in two of the threads it had suspended). With real suspension it runs.
    /// The game's own On or Off wins; Automatic follows madeira.cfg's real-suspend
    /// when that is set, and otherwise turns it on for a Unity IL2CPP game only:
    /// real suspension can deadlock a game that suspends a thread holding a lock
    /// Madeira's own code needs, so it stays off for everything else.
    static func realSuspend(_ entry: LibraryEntry?) -> (value: String, source: String)? {
        if let entry, entry.desktop != true, let on = LibraryPrefs.realSuspend(entry.settingsWindowsPath, steam: entry.steamClientAppID != nil || entry.steamAppID != nil) {
            return (on ? "1" : "0", "this game's switch")
        }
        if let v = MadeiraConfig.get("real-suspend")?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return (v, "madeira.cfg real-suspend")
        }
        if let entry, entry.desktop != true, isUnityIL2CPP(entry) { return ("1", "Unity IL2CPP game (GameAssembly.dll)") }
        return nil
    }

    /// A Unity IL2CPP build keeps GameAssembly.dll next to its exe. A direct Steam
    /// launch can select an exe below its install folder; Dock keeps the root check.
    static func isUnityIL2CPP(_ entry: LibraryEntry) -> Bool {
        guard let url = LibraryEntry.hostURL(ofWindowsPath: entry.windowsPath) else { return false }
        var isDir: ObjCBool = false
        let fm = FileManager.default
        let folder = fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue ? url : url.deletingLastPathComponent()
        if let launched = LibraryEntry.hostURL(ofWindowsPath: entry.launchWindowsPath) {
            let program = launched.resolvingSymlinksInPath().standardizedFileURL
            let root = folder.resolvingSymlinksInPath().standardizedFileURL
            if program.path.hasPrefix(root.path + "/"),
               fm.fileExists(atPath: program.deletingLastPathComponent().appendingPathComponent("GameAssembly.dll").path) {
                return true
            }
        }
        return fm.fileExists(atPath: folder.appendingPathComponent("GameAssembly.dll").path)
    }
}

/// "Older NVIDIA card (Direct3D 9)" (Game details › Compatibility): Direct3D 9
/// names a GeForce 7900 GS with NVIDIA's driver file, as the d3d9.dll wrapper
/// New Vegas players install does. Fallout 3 and New Vegas pick their render
/// path from the card's name and the driver: with Madeira's own ("Apple ...",
/// "DXMT (Metal)") they take the basic one (Shader Package 2), and New Vegas
/// crashes loading a save at 00B57AA9 right after building faces; the
/// wrapper's identity gives NVIDIA's (Shader Package 13). The ids alone did not
/// help (2026-10-26 logs): the driver name is the part that counts
/// (d3d9.customDriver, willfaust/dxmt d3d9_interface.cpp).
enum D3D9Identity {
    static let olderNvidiaName = "NVIDIA GeForce 7900 GS"

    struct Card { let options: [String] }
    static let olderNvidia = Card(options: [
        "d3d9.customVendorId=10de", "d3d9.customDeviceId=0292",
        "d3d9.customDeviceDesc=\"\(olderNvidiaName)\"", "d3d9.customDriver=nv4_disp.dll",
    ])

    /// Games that keep the card's name in their prefs (sD3DDevice) and open their
    /// launcher when it changes: a second 32-bit program, which ends the session.
    /// App ID -> the file under Documents/My Games.
    static let prefsFiles: [Int: String] = [
        22380: "FalloutNV/FalloutPrefs.ini",                                   // Fallout: New Vegas
        22300: "Fallout3/FalloutPrefs.ini", 22370: "Fallout3/FalloutPrefs.ini", // Fallout 3, GOTY
    ]

    /// Keeps the game's sD3DDevice on the card it will see, before a launch (no session runs).
    /// Switched off, a name any GPUCards card wrote goes back to the Metal name too.
    static func syncGamePrefs(appID: Int, olderNvidia: Bool) {
        rewritePrefs(appID: appID) { text, metalName in
            olderNvidia ? prefsText(text, olderNvidia: true, metalName: metalName)
                        : GPUCards.prefsText(text, wanted: nil, metalName: metalName)
        }
    }

    /// The same for a game with "Graphics card the game sees" chosen: that card's name.
    static func syncGamePrefs(appID: Int, card: GPUCard) {
        rewritePrefs(appID: appID) { text, metalName in
            GPUCards.prefsText(text, wanted: GPUCards.name(card, metalName: metalName), metalName: metalName)
        }
    }

    private static func rewritePrefs(appID: Int, _ update: (String, String?) -> String?) {
        guard let relative = prefsFiles[appID] else { return }
        let users = LibraryModel.drive.appendingPathComponent("users", isDirectory: true)
        let metalName = MTLCreateSystemDefaultDevice()?.name
        for user in (try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? [] {
            let file = users.appendingPathComponent(user).appendingPathComponent("Documents/My Games/" + relative)
            guard let data = try? Data(contentsOf: file) else { continue }
            let utf8 = String(data: data, encoding: .utf8)
            guard let text = utf8 ?? String(data: data, encoding: .isoLatin1),
                  let updated = update(text, metalName),
                  let out = updated.data(using: utf8 != nil ? .utf8 : .isoLatin1) else { continue }
            do {
                try out.write(to: file, options: .atomic)
                LogStore.shared.log("[d3d9-identity] app=\(appID) \(relative): sD3DDevice set to the card the game sees")
            } catch {
                LogStore.shared.log("[d3d9-identity] app=\(appID) \(relative): not written: \(error.localizedDescription)", level: .error)
            }
        }
    }

    /// The prefs with sD3DDevice naming the card the game will see, or nil when nothing
    /// changes. Switching off puts back the Metal name only over the name this setting
    /// wrote, never over a name the game or the user chose.
    static func prefsText(_ text: String, olderNvidia: Bool, metalName: String?) -> String? {
        var lines = text.components(separatedBy: "\n")
        var changed = false
        for (i, raw) in lines.enumerated() {
            let cr = raw.hasSuffix("\r")
            let line = cr ? String(raw.dropLast()) : raw
            guard line.lowercased().hasPrefix("sd3ddevice=") else { continue }
            let key = line.prefix { $0 != "=" }
            let current = line.dropFirst(key.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
            let wanted: String?
            if olderNvidia { wanted = current == olderNvidiaName ? nil : olderNvidiaName }
            else { wanted = current == olderNvidiaName ? metalName : nil }
            guard let wanted else { continue }
            lines[i] = "\(key)=\"\(wanted)\"" + (cr ? "\r" : "")
            changed = true
        }
        return changed ? lines.joined(separator: "\n") : nil
    }
}

/// Detect the game behind explorer.exe, cmd.exe and Steam before Wine starts.
/// Only inspect the game root and its selected program, never unrelated games.
enum RuntimeLaunch {
    static func folders(root: URL, program: String?) -> [URL] {
        let root = root.standardizedFileURL
        guard let program else { return [root] }
        let parts = program.replacingOccurrences(of: "\\", with: "/").split(separator: "/").dropLast()
        guard !parts.isEmpty, !parts.contains("..") else { return [root] }
        let dir = root.appendingPathComponent(parts.joined(separator: "/")).standardizedFileURL
        return dir.path.hasPrefix(root.path + "/") ? [dir, root] : [root]
    }

    static func folders(for entry: LibraryEntry) -> [URL] {
        guard entry.desktop != true, let file = LibraryEntry.hostURL(ofWindowsPath: entry.windowsPath) else { return [] }
        if entry.steamAppID != nil { return folders(root: file, program: entry.steamProgram) }
        let dir = file.deletingLastPathComponent()
        // A directly imported Unreal shipping binary can live two levels below the bootstrap.
        if dir.lastPathComponent.lowercased().hasPrefix("win"),
           dir.deletingLastPathComponent().lastPathComponent.lowercased() == "binaries" {
            return [dir, dir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        }
        return [dir]
    }

    static func isUnreal(_ folders: [URL]) -> Bool {
        var dirs = folders
        if let root = folders.last, var dir = folders.first {
            while dir.path.hasPrefix(root.path + "/") {
                dir = dir.deletingLastPathComponent()
                if dir == root { break }
                dirs.append(dir)
            }
        }
        return dirs.contains { dir in
            ["Engine/Binaries", "Engine/Extras"].contains { relative in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: dir.appendingPathComponent(relative).path,
                                                      isDirectory: &isDir) && isDir.boolValue
            }
        }
    }

    static func prepare(_ dirs: [URL]) {
        // The session's profile is exported after this, so explicit choices (including 0) win.
        let paths = dirs.map(\.path).filter { !$0.contains(where: \.isNewline) }
        madeira_config_export("MADEIRA_BEPINEX_DIRS", paths.joined(separator: "\n"))
        let unreal = MadeiraConfig.flag("MADEIRA_VCRT_ARM64_AUTO") && isUnreal(dirs)
        for (name, enabled) in [("MADEIRA_VCRT_ARM64_KEY", unreal),
                                ("MADEIRA_VCRT_X64_KEY", unreal && MadeiraConfig.flag("MADEIRA_VCRT_X64_AUTO"))] {
            if enabled && MadeiraConfig.get("env." + name) == nil && getenv(name) == nil {
                madeira_config_export(name, "1")
                LogStore.shared.log("[vcrt] Unreal game: \(name)=1")
            }
        }
    }
}

/// Session notices read the staged game or Steam base before global defaults.
enum JITPoolAuto {
    static func enabled(_ key: String, fallback: Bool = true) -> Bool {
        MadeiraConfig.gameValue("env." + key).map { $0 != "0" } ?? MadeiraConfig.flag(key, fallback: fallback)
    }

    // One explicit tap queues only a library UUID, never a command or executable.
    private static let retryKey = "mdeck.jit.retry"
    static func rememberRetry(_ id: UUID) {
        ConfigPreferences.standard.set(["id": id.uuidString, "at": Date().timeIntervalSince1970], forKey: retryKey)
    }
    static func takeRetry() -> UUID? {
        guard let saved = ConfigPreferences.standard.dictionary(forKey: retryKey) else { return nil }
        guard SettingsFile.shared.update(ConfigPreferences.standard.scope, [(retryKey, nil)]),
              let value = saved["id"] as? String, let time = saved["at"] as? Double else { return nil }
        let age = Date().timeIntervalSince1970 - time
        guard age >= 0, age < 1800 else { return nil }
        return UUID(uuidString: value)
    }
}

enum ShortMap {
    static func shortenedGB(_ high: UInt64) -> UInt64? {
        high > 0x7000000000 && high < 0x8000000000 ? high >> 30 : nil
    }
    static var gigabytes: UInt64? {
        var low: UInt64 = 0, high: UInt64 = 0
        return jit_task_map_range(&low, &high) ? shortenedGB(high) : nil
    }
}

enum RespawnGuard {
    static func finish(_ entry: LibraryEntry) -> String? {
        guard !entry.runsOnWineLinux, JITPoolAuto.enabled("MADEIRA_RESPAWN_GUARD") else { return nil }
        var buffer = [CChar](repeating: 0, count: 512)
        guard madeira_respawn_guard_image(&buffer, Int32(buffer.count)) > 0,
              let name = String(cString: buffer).split(whereSeparator: { $0 == "\\" || $0 == "/" }).last else { return nil }
        LogStore.shared.log("[respawn-guard] stopped repeated restarts of \(name)")
        return LF("%@ kept restarting itself (%@), so mdeck stopped it.", entry.title, String(name))
    }
}
// End JIT session notices.
