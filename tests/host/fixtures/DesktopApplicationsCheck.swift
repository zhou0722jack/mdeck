import Foundation

struct LibraryEntry {
    var arguments = ""
    var workingDirectory: String?

    static func fromMetadata(_ raw: [String: Any]) throws -> LibraryEntry {
        guard raw["title"] is String, raw["relativePath"] is String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return LibraryEntry(
            arguments: raw["arguments"] as? String ?? "",
            workingDirectory: raw["workingDirectory"] as? String
        )
    }
}

@main struct DesktopApplicationsCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let prefix = root.appendingPathComponent("wine"), drive = prefix.appendingPathComponent("drive_c")
        let desktop = drive.appendingPathComponent("users/Public/Desktop")
        let userDesktop = drive.appendingPathComponent("users/madeira/Desktop")
        let programs = drive.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs")
        let userPrograms = drive.appendingPathComponent("users/madeira/AppData/Roaming/Microsoft/Windows/Start Menu/Programs")
        func write(_ data: Data, _ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        func exe(_ relative: String) throws { try write(Data([0x4d, 0x5a]), drive.appendingPathComponent(relative)) }
        func link(_ name: String, _ target: String, arguments: String = "") -> Data {
            DesktopApplications.shellLink(.init(name: name, target: target, arguments: arguments))
        }
        func links() throws -> [DesktopApplications.App] {
            try fm.contentsOfDirectory(at: desktop, includingPropertiesForKeys: nil).filter { $0.pathExtension == "lnk" }.compactMap {
                DesktopApplications.readLink(try Data(contentsOf: $0), name: $0.deletingPathExtension().lastPathComponent)
            }
        }
        func named(_ name: String) throws -> [DesktopApplications.App] { try links().filter { $0.name == name || $0.name.hasPrefix(name + " (") } }
        func check(_ condition: Bool, _ message: String = "desktop application fixture failed") { precondition(condition, message) }

        try exe("Program Files/Steam Client/Steam.exe")
        let steam = link("Steam", "C:\\Program Files\\Steam Client\\Steam.exe")
        try write(steam, userDesktop.appendingPathComponent("Steam.lnk"))
        try write(steam, programs.appendingPathComponent("Steam/Steam.lnk"))
        try exe("Apps/Tool.exe")
        let tool = link("Tool", "C:\\Apps\\Tool.exe", arguments: #"--project "C:\项目\项目一""#)
        try write(tool, userPrograms.appendingPathComponent("Tools/Tool.lnk"))
        try write(tool, programs.appendingPathComponent("Tool duplicate.lnk"))
        try write(link("Uninstall Tool", "C:\\Apps\\uninstall.exe"), programs.appendingPathComponent("Uninstall Tool.lnk"))
        try exe("windows/system32/notepad.exe")
        try write(link("Notepad", "C:\\windows\\system32\\notepad.exe"), programs.appendingPathComponent("Notepad.lnk"))

        for path in ["Apps/已有.exe", "Apps/注册应用.exe", "Apps/Second.exe", "Apps/Single/run.exe", "Apps/Ambiguous/a.exe",
                     "Apps/Ambiguous/b.exe", "Apps/Hidden.exe", "Games/便携游戏/运行.exe"] { try exe(path) }
        let original = link("已有应用", "C:\\Apps\\已有.exe")
        try write(original, desktop.appendingPathComponent("已有应用.lnk"))
        let registry = #"""
        WINE REGISTRY Version 2
        ;; All registry and installer source files must remain read-only.
        [Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\registered.exe]
        @="C:\\Apps\\注册应用.exe"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\registered]
        "DisplayName"="注册应用"
        "DisplayIcon"="\"C:\\Apps\\注册应用.exe\",0"
        [Software\\Wow6432Node\\Microsoft\\Windows\\CurrentVersion\\App Paths\\second.exe]
        @="C:\\Apps\\Second.exe"
        [Software\\Wow6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\second]
        "DisplayName"="注册应用"
        "DisplayIcon"="C:\\Apps\\Second.exe,0"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\existing]
        "DisplayName"="已有应用"
        "DisplayIcon"="C:\\Apps\\已有.exe"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\single]
        "DisplayName"="Single"
        "InstallLocation"=str(2):"C:\\Apps\\Single"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\ambiguous]
        "DisplayName"="Ambiguous"
        "InstallLocation"="C:\\Apps\\Ambiguous"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\hidden]
        "DisplayName"="Runtime component"
        "DisplayIcon"="C:\\Apps\\Hidden.exe"
        "SystemComponent"=dword:00000001
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\installer]
        "DisplayName"="Only an uninstall command"
        "UninstallString"="C:\\Apps\\uninstall.exe"
        "DisplayIcon"="C:\\Apps\\not-an-executable.ico,0"
        """#
        let registryURL = prefix.appendingPathComponent("system.reg")
        try write(Data(registry.utf8), registryURL)
        let library: [String: Any] = ["version": 1, "entries": [
            ["title": "便携游戏", "relativePath": "Games/便携游戏/运行.exe", "arguments": #"--name "测试 名称""#, "workingDirectory": "C:\\Games\\便携游戏"],
            ["title": "Unsafe", "relativePath": "../outside.exe"],
            ["title": "Desktop", "relativePath": "windows/explorer.exe", "desktop": true],
            ["title": "Steam settings", "relativePath": "Program Files/Steam Client/Steam.exe", "arguments": "-console"],
            ["title": "Installer", "relativePath": "Madeira/Installers/SteamSetup.exe"]
        ]]
        try exe("Madeira/Installers/SteamSetup.exe")
        let libraryData = try JSONSerialization.data(withJSONObject: library)
        let libraryURL = root.appendingPathComponent("madeira-library.json")
        try write(libraryData, libraryURL)

        let steamApps = drive.appendingPathComponent("Program Files/Steam Client/steamapps")
        let externalApps = drive.appendingPathComponent("Games/Other Library/steamapps")
        try write(Data(#""libraryfolders" { "1" { "path" "C:\\Games\\Other Library" } }"#.utf8), steamApps.appendingPathComponent("libraryfolders.vdf"))
        func manifest(_ id: UInt32, _ name: String, _ flags: UInt32, _ root: URL) throws {
            try fm.createDirectory(at: root.appendingPathComponent("common/" + name), withIntermediateDirectories: true)
            let value = "\"AppState\" { \"appid\" \"\(id)\" \"name\" \"\(name)\" \"StateFlags\" \"\(flags)\" \"installdir\" \"\(name)\" }"
            try write(Data(value.utf8), root.appendingPathComponent("appmanifest_\(id).acf"))
        }
        try manifest(570, "Dota 2", 4, steamApps)
        try manifest(730, "下载中", 2, steamApps)
        try manifest(4242, "外部游戏", 4, externalApps)

        let singleRecord = DesktopApplications.registry(registry)["software\\microsoft\\windows\\currentversion\\uninstall\\single"]
        precondition(singleRecord?["installlocation"] == "C:\\Apps\\Single", "\(String(describing: singleRecord))")

        let first = try DesktopApplications.refresh(prefix: prefix)
        let discoveredNames = try links().map { $0.name + ":" + $0.target }
        precondition(first.added == 7 && first.removed == 0, "\(first) \(discoveredNames)")
        try check(named("Steam").isEmpty, "existing user-desktop Steam must not be duplicated")
        let copied = try Data(contentsOf: desktop.appendingPathComponent("Tool.lnk"))
        precondition(copied == tool, "Start Menu links must preserve their original bytes and arguments")
        try check(named("注册应用").count == 2, "two apps with the same display name need distinct filenames")
        try check(named("Ambiguous").isEmpty && named("Runtime component").isEmpty)
        try check(named("Notepad").isEmpty && named("Only an uninstall command").isEmpty)
        try check(named("下载中").isEmpty && named("Unsafe").isEmpty && named("Installer").isEmpty)
        try check(named("Dota 2").first?.arguments == "-applaunch 570")
        try check(named("外部游戏").first?.arguments == "-applaunch 4242")
        let portable = try named("便携游戏").first!
        precondition(portable.target == "C:\\Games\\便携游戏\\运行.exe" && portable.arguments == #"--name "测试 名称""#)
        precondition(portable.workingDirectory == "C:\\Games\\便携游戏")
        try check(Data(contentsOf: desktop.appendingPathComponent("已有应用.lnk")) == original)
        try check(Data(contentsOf: userDesktop.appendingPathComponent("Steam.lnk")) == steam)
        try check(Data(contentsOf: registryURL) == Data(registry.utf8))
        let second = try DesktopApplications.refresh(prefix: prefix)
        precondition(second.added == 0 && second.removed == 0, "refresh must be idempotent")
        print("PASS: existing desktop files, nested Start Menu, registry, Unicode, collisions, portable apps and installed Steam games")

        // Independent readers below consume these bytes, not readLink's result.
        let exported = root.appendingPathComponent("links")
        try fm.createDirectory(at: exported, withIntermediateDirectories: true)
        var expected: [[String: String]] = []
        for (index, app) in try links().enumerated() where app.shortcut != nil {
            let filename = "\(index).lnk"
            try write(app.shortcut!, exported.appendingPathComponent(filename))
            expected.append(["file": filename, "target": app.target, "arguments": app.arguments, "workingDirectory": app.workingDirectory])
        }
        try write(JSONSerialization.data(withJSONObject: expected), exported.appendingPathComponent("expected.json"))

        // Changed user shortcuts lose ownership and survive source removal.
        let modified = desktop.appendingPathComponent("Single.lnk")
        let userEdit = link("Single", "C:\\Apps\\Single\\run.exe", arguments: "--keep-my-edit")
        try write(userEdit, modified)
        try fm.removeItem(at: drive.appendingPathComponent("Apps/Single/run.exe"))
        try fm.removeItem(at: userPrograms.appendingPathComponent("Tools/Tool.lnk"))
        try fm.removeItem(at: programs.appendingPathComponent("Tool duplicate.lnk"))
        try write(Data("temporarily unreadable registry".utf8), registryURL)
        let incomplete = try DesktopApplications.refresh(prefix: prefix)
        precondition(incomplete.removed == 0 && fm.fileExists(atPath: desktop.appendingPathComponent("Tool.lnk").path))
        try write(Data(registry.utf8), registryURL)
        let afterRemoval = try DesktopApplications.refresh(prefix: prefix)
        precondition(afterRemoval.removed == 1 && !fm.fileExists(atPath: desktop.appendingPathComponent("Tool.lnk").path))
        try check(Data(contentsOf: modified) == userEdit)
        try write(Data("{".utf8), libraryURL)
        let badLibrary = try DesktopApplications.refresh(prefix: prefix)
        precondition(badLibrary.removed == 0 && fm.fileExists(atPath: desktop.appendingPathComponent("便携游戏.lnk").path))
        try write(try JSONSerialization.data(withJSONObject: ["version": 1, "entries": []]), libraryURL)
        let removedPortable = try DesktopApplications.refresh(prefix: prefix)
        precondition(removedPortable.removed == 1)
        try check(Data(contentsOf: modified) == userEdit)
        print("PASS: uninstall cleanup affects owned files only; user edits and interrupted source reads are preserved")
        for bad in [Data(), Data(repeating: 0, count: 76), steam.prefix(78), steam.prefix(120)] {
            precondition(DesktopApplications.readLink(Data(bad), name: "bad") == nil)
        }
        precondition(DesktopApplications.resolve("C:\\..\\escape.exe", drive: drive) == nil)
        precondition(DesktopApplications.resolve("D:\\outside.exe", drive: drive) == nil)
        precondition(DesktopApplications.resolve("c:\\program files\\steam client\\steam.EXE", drive: drive) != nil)
        print("PASS: malformed shortcuts, traversal and non-C-drive targets are rejected; case-insensitive files resolve")

        // Duplicate steam.exe suppression when canonical Steam Client is launchable.
        func makePrefix(_ folder: String) -> (prefix: URL, drive: URL, desktop: URL, programs: URL) {
            let p = root.appendingPathComponent(folder)
            let d = p.appendingPathComponent("drive_c")
            return (p, d, d.appendingPathComponent("users/Public/Desktop"),
                    d.appendingPathComponent("ProgramData/Microsoft/Windows/Start Menu/Programs"))
        }
        func linksIn(_ folder: URL) throws -> [DesktopApplications.App] {
            try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "lnk" }.compactMap {
                DesktopApplications.readLink(try Data(contentsOf: $0), name: $0.deletingPathExtension().lastPathComponent)
            }.sorted { $0.name < $1.name }
        }
        let clientSteam = "C:\\Program Files\\Steam Client\\Steam.exe"
        let x86Steam = "C:\\Program Files (x86)\\Steam\\steam.exe"

        // 1. Both steam.exe present + Start Menu, App Paths & Uninstall entries for x86 steam.exe:
        //    only the canonical plain Steam launcher is published; steam.exe with args and -applaunch games remain.
        let both = makePrefix("steam-both")
        try write(Data([0x4d, 0x5a]), both.drive.appendingPathComponent("Program Files/Steam Client/Steam.exe"))
        try write(Data([0x4d, 0x5a]), both.drive.appendingPathComponent("Program Files (x86)/Steam/steam.exe"))
        try write(Data([0x4d, 0x5a]), both.drive.appendingPathComponent("Games/Other/STEAM.EXE"))
        try write(link("Steam", x86Steam), both.programs.appendingPathComponent("Steam/Steam.lnk"))
        try write(link("Steam Big Picture", x86Steam, arguments: "-bigpicture"),
                  both.programs.appendingPathComponent("Steam/Steam Big Picture.lnk"))
        try write(link("Whitespace Steam", "C:\\Games\\Other\\STEAM.EXE", arguments: "   \t "),
                  both.programs.appendingPathComponent("Steam/Whitespace Steam.lnk"))
        let x86Registry = #"""
        WINE REGISTRY Version 2
        [Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\steam.exe]
        @="C:\\Program Files (x86)\\Steam\\steam.exe"
        [Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\Steam]
        "DisplayName"="Steam"
        "DisplayIcon"="C:\\Program Files (x86)\\Steam\\steam.exe,0"
        """#
        try write(Data(x86Registry.utf8), both.prefix.appendingPathComponent("system.reg"))
        try manifest(570, "Dota 2", 4, both.drive.appendingPathComponent("Program Files (x86)/Steam/steamapps"))
        let bothFirst = try DesktopApplications.refresh(prefix: both.prefix)
        let bothLinks = try linksIn(both.desktop)
        let plainSteam = bothLinks.filter {
            ($0.target.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent.lowercased() == "steam.exe"
                && $0.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        precondition(bothFirst.added == 3 && bothFirst.removed == 0, "\(bothFirst) \(bothLinks.map { $0.name + ":" + $0.target })")
        precondition(plainSteam.count == 1 && plainSteam[0].name == "Steam" && plainSteam[0].target == clientSteam,
                     "expected single canonical plain Steam, got \(plainSteam)")
        precondition(bothLinks.contains { $0.name == "Steam Big Picture" && $0.target == x86Steam && $0.arguments == "-bigpicture" },
                     "steam.exe entry with arguments must remain published")
        precondition(bothLinks.contains { $0.name == "Dota 2" && $0.target == clientSteam && $0.arguments == "-applaunch 570" },
                     "-applaunch game shortcut must remain published")
        precondition(!bothLinks.contains { $0.name.hasPrefix("Steam (") || $0.name == "Whitespace Steam" })
        let bothSecond = try DesktopApplications.refresh(prefix: both.prefix)
        precondition(bothSecond.added == 0 && bothSecond.removed == 0)

        // 2a. Upgrade with existing receipt where x86 was "Steam.lnk" and canonical was "Steam (2).lnk":
        //     canonical moves into "Steam.lnk" and receipt cleanup removes "Steam (2).lnk".
        let upgradeSwapped = makePrefix("steam-upgrade-swapped")
        try write(Data([0x4d, 0x5a]), upgradeSwapped.drive.appendingPathComponent("Program Files/Steam Client/Steam.exe"))
        try write(Data([0x4d, 0x5a]), upgradeSwapped.drive.appendingPathComponent("Program Files (x86)/Steam/steam.exe"))
        let x86Shortcut = link("Steam", x86Steam)
        let clientShortcut = link("Steam", clientSteam)
        try write(x86Shortcut, upgradeSwapped.programs.appendingPathComponent("Steam/Steam.lnk"))
        try write(x86Shortcut, upgradeSwapped.desktop.appendingPathComponent("Steam.lnk"))
        try write(clientShortcut, upgradeSwapped.desktop.appendingPathComponent("Steam (2).lnk"))
        let swappedReceipt = DesktopApplications.Receipt(files: [
            "Steam.lnk": DesktopApplications.digest(x86Shortcut),
            "Steam (2).lnk": DesktopApplications.digest(clientShortcut),
        ])
        try write(try JSONEncoder().encode(swappedReceipt), upgradeSwapped.desktop.appendingPathComponent(".mdeck-applications.json"))
        let swappedResult = try DesktopApplications.refresh(prefix: upgradeSwapped.prefix)
        let swappedLinks = try linksIn(upgradeSwapped.desktop)
        precondition(swappedResult.added == 1 && swappedResult.removed == 1, "\(swappedResult)")
        precondition(swappedLinks.count == 1 && swappedLinks[0].name == "Steam" && swappedLinks[0].target == clientSteam,
                     "expected canonical Steam.lnk only, got \(swappedLinks)")
        precondition(!fm.fileExists(atPath: upgradeSwapped.desktop.appendingPathComponent("Steam (2).lnk").path))
        let swappedRepeat = try DesktopApplications.refresh(prefix: upgradeSwapped.prefix)
        precondition(swappedRepeat.added == 0 && swappedRepeat.removed == 0)

        // 2b. Upgrade with existing receipt where canonical was "Steam.lnk" and x86 was "Steam (2).lnk":
        //     "Steam.lnk" stays untouched and receipt cleanup removes "Steam (2).lnk".
        let upgradeSecond = makePrefix("steam-upgrade-second")
        try write(Data([0x4d, 0x5a]), upgradeSecond.drive.appendingPathComponent("Program Files/Steam Client/Steam.exe"))
        try write(Data([0x4d, 0x5a]), upgradeSecond.drive.appendingPathComponent("Program Files (x86)/Steam/steam.exe"))
        try write(x86Shortcut, upgradeSecond.programs.appendingPathComponent("Steam/Steam.lnk"))
        try write(clientShortcut, upgradeSecond.desktop.appendingPathComponent("Steam.lnk"))
        try write(x86Shortcut, upgradeSecond.desktop.appendingPathComponent("Steam (2).lnk"))
        let secondReceipt = DesktopApplications.Receipt(files: [
            "Steam.lnk": DesktopApplications.digest(clientShortcut),
            "Steam (2).lnk": DesktopApplications.digest(x86Shortcut),
        ])
        try write(try JSONEncoder().encode(secondReceipt), upgradeSecond.desktop.appendingPathComponent(".mdeck-applications.json"))
        let secondResult = try DesktopApplications.refresh(prefix: upgradeSecond.prefix)
        let secondLinks = try linksIn(upgradeSecond.desktop)
        precondition(secondResult.added == 0 && secondResult.removed == 1, "\(secondResult)")
        precondition(secondLinks.count == 1 && secondLinks[0].name == "Steam" && secondLinks[0].target == clientSteam)

        // 2c. Original non-receipt desktop Steam.lnk is never modified or deleted; canonical uses "Steam (2).lnk".
        let originalPreserved = makePrefix("steam-original-preserved")
        try write(Data([0x4d, 0x5a]), originalPreserved.drive.appendingPathComponent("Program Files/Steam Client/Steam.exe"))
        try write(Data([0x4d, 0x5a]), originalPreserved.drive.appendingPathComponent("Program Files (x86)/Steam/steam.exe"))
        try write(x86Shortcut, originalPreserved.desktop.appendingPathComponent("Steam.lnk"))
        try write(clientShortcut, originalPreserved.desktop.appendingPathComponent("Steam (2).lnk"))
        let extraOther = link("Steam", "C:\\Games\\Other\\steam.exe")
        try write(extraOther, originalPreserved.desktop.appendingPathComponent("Steam (3).lnk"))
        let preservedReceipt = DesktopApplications.Receipt(files: [
            "Steam (2).lnk": DesktopApplications.digest(clientShortcut),
            "Steam (3).lnk": DesktopApplications.digest(extraOther),
        ])
        try write(try JSONEncoder().encode(preservedReceipt), originalPreserved.desktop.appendingPathComponent(".mdeck-applications.json"))
        let preservedResult = try DesktopApplications.refresh(prefix: originalPreserved.prefix)
        precondition(preservedResult.added == 0 && preservedResult.removed == 1, "\(preservedResult)")
        try check(Data(contentsOf: originalPreserved.desktop.appendingPathComponent("Steam.lnk")) == x86Shortcut)
        precondition(!fm.fileExists(atPath: originalPreserved.desktop.appendingPathComponent("Steam (3).lnk").path))
        let preservedLinks = try linksIn(originalPreserved.desktop)
        precondition(preservedLinks.map { $0.name + ":" + $0.target } == ["Steam:" + x86Steam, "Steam (2):" + clientSteam],
                     "\(preservedLinks.map { $0.name + ":" + $0.target })")

        // 3. Canonical steamPath absent: other steam.exe entries keep current behavior.
        let noCanonical = makePrefix("steam-no-canonical")
        try write(Data([0x4d, 0x5a]), noCanonical.drive.appendingPathComponent("Program Files (x86)/Steam/steam.exe"))
        try write(x86Shortcut, noCanonical.programs.appendingPathComponent("Steam/Steam.lnk"))
        try write(Data(x86Registry.utf8), noCanonical.prefix.appendingPathComponent("system.reg"))
        let noCanonicalResult = try DesktopApplications.refresh(prefix: noCanonical.prefix)
        let noCanonicalLinks = try linksIn(noCanonical.desktop)
        precondition(noCanonicalResult.added == 1 && noCanonicalResult.removed == 0, "\(noCanonicalResult)")
        precondition(noCanonicalLinks.count == 1 && noCanonicalLinks[0].name == "Steam" && noCanonicalLinks[0].target == x86Steam)
        print("PASS: duplicate plain steam.exe suppressed when canonical Steam Client exists; receipt cleanup, original links, args, -applaunch and absent-canonical fallback verified")
    }
}
