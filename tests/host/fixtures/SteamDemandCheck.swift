// SPDX-License-Identifier: GPL-3.0-or-later
// Production startup, refresh, queue and install in an isolated fixture sandbox.
// This harness has no Steam socket or sign-in implementation.
import Foundation
#if canImport(Combine)
import Combine
import CryptoKit
#else
import FoundationNetworking
import CommonCrypto
// The fixture exercises the model directly. No view subscribes on Linux.
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
enum SHA256 {
    static func hash(data: Data) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { _ = SHA256_digest($0.baseAddress, $0.count, &bytes) }
        return bytes
    }
}
#endif

private let sandbox = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
    .appendingPathComponent("demand-sandbox", isDirectory: true)
private let isolatedDefaults = UserDefaults(suiteName: "test.madeira." + UUID().uuidString)!
typealias SteamSession = ScriptedSession
extension ScriptedSession {
    func suspend() async { steamID = 0 }
    func resume() {}
    func logoff() { steamID = 0 }
}
enum SteamAccounts {
    static var enabled = false
    static var savedNames = [String]()
}
extension SteamSignIn {
    static func switchAccount(to name: String) -> Bool {
        guard SteamAccounts.enabled, SteamAccounts.savedNames.contains(name) else { return false }
        accountName = name
        return true
    }
    static let didChange = Notification.Name("fake-account")
    static let isEnabled = true
    static var accountName: String? = "fixture-account-one"
    static var isSignedIn: Bool { accountName != nil }
    @MainActor static func message(_ error: Error) -> String { SteamDemandModel.reason(error) }
}
extension ExternalDrives {
    static let shared = Model()
    struct Model { func refreshSteam() {} }
    static var steamInstallLibrary: String? { nil }
    static var steamInstallMissing: String? { nil }
    static func driveName(library: String) -> String? { nil }
    static func isConnected(_ name: String) -> Bool { true }
    static func nativeURL(_ path: String, write: Bool = false) throws -> URL {
        sandbox.appendingPathComponent("drive_c/" + path, isDirectory: true)
    }
}
enum SteamClient { static func registerLibraries() throws {} }
func wine_process_is_running() -> Int32 { 0 }
func wineserver_is_running() -> Int32 { 0 }
@MainActor final class SteamGamesModel {
    static let shared = SteamGamesModel()
    var games = [DockGame]()
    func refresh() { games = MadeiraDock.games(drive: sandbox.appendingPathComponent("drive_c")) }
}
@MainActor final class LibraryModel {
    static let shared = LibraryModel()
    static var sessionsThisRun = 0
    var restartNotice: String?
    var current: Int?
    func upsertSteam(_ game: DockGame, title: String) {}
}
@MainActor final class GameMover { static let shared = GameMover(); var moving: Int? }
@MainActor final class SteamWorkshopModel {
    static let shared = SteamWorkshopModel()
    func stopForSession() {}
    func clearAccount() {}
}
@MainActor final class LibraryCoverCache {
    static let shared = LibraryCoverCache()
    var online = 0
    func refreshMissingArtwork() { online += 1 }
}
@MainActor final class SteamDownloadBackground {
    static let shared = SteamDownloadBackground()
    enum Outcome { case paused, failed(String), completed }
    func attach(_ library: SteamDemandModel) {}
    func downloadStarted(appID: Int, name: String) {}
    func progress(_ value: SteamDownloadProgress) {}
    func downloadEnded(appID: Int, name: String, outcome: Outcome, queueEmpty: Bool) {}
}

/* PRODUCTION */

extension SteamDemandModel {
    @MainActor static func runChecks(_ fx: [String: Any]) async throws {
        typealias N = FixtureNetwork
        let fm = FileManager.default
        try fm.createDirectory(at: supportFolder, withIntermediateDirectories: true)
        let target = SteamInstallPaths.libraryRelative
        let root = try ExternalDrives.nativeURL(target)
        let cache = sandbox.appendingPathComponent("manifests", isDirectory: true)
        let id = 730
        N.depots = fx["depots"] as! [String: [String: Any]]
        N.rows = [["host":"cache1.steamcontent.com"]]
        let vdf = #""appinfo" { "common" { "type" "Game" "name" "Fixture" "oslist" "windows" } "config" { "installdir" "Fixture" } "depots" { "branches" { "public" { "buildid" "101" } } "6" { "manifests" { "public" { "gid" "6" } } } } }"#
        let game = SteamOwnedGame(SteamAppInfo.parse(appID: 730, from: Data(vdf.utf8))!)
        func seed(_ date: Date) throws {
            let cache = Cache(version: 2, updated: date, account: accountKey(SteamSignIn.accountName)!, games: [game])
            try JSONEncoder().encode(cache).write(to: cacheURL)
            try JSONEncoder().encode([id:SteamPlaytime(minutes: 37, lastPlayed: 25)]).write(to: playtimeURL)
        }
        func startup() -> SteamDemandModel {
            let model = SteamDemandModel()
            model.session.steamID = 0
            model.session.licenses = [1]
            model.session.packageBuffers = [1: packageBuffer(apps: [730], depots: [6])]
            model.session.appInfo[730] = vdf
            model.session.keys[6] = hexData(fx["key"] as! String)
            model.session.authToken = "scoped"
            model.session.requestCode = 424242
            model.downloader.manifestCacheFolder = cache
            model.start()
            return model
        }
        func browse(_ model: SteamDemandModel) async throws {
            for _ in 0..<3 {
                model.start()
                model.reconcileSession()
                model.resumeAfterBackground()
                _ = await model.launchOptions(appID: id)
                _ = model.cachedDLCNames([900], gameAppID: id)
            }
            try await Task.sleep(nanoseconds: 30_000_000)
            require(model.session.connects == 0 && model.session.picsAppRequests.isEmpty &&
                    model.session.packageRequests.isEmpty && model.session.playtimeRequests == 0 &&
                    model.session.cmCalls.isEmpty && N.cells.isEmpty && !model.hasActiveDownload,
                    "149 startup, repeated foreground and detail reads connect=0 PICS=0 CM=0 Web=0")
        }
        func waitForQueue(_ model: SteamDemandModel) async {
            await model.active?.task.value
        }
        // Synthetic account lists must remain isolated. Reading the saved
        // owner's list must not invalidate the detached active-cache read.
        SteamAccounts.enabled = true
        SteamAccounts.savedNames = ["fixture-account-two"]
        try seed(Date())
        let savedGame = SteamOwnedGame(SteamAppInfo.parse(appID: 731, from: Data(vdf.utf8))!)
        let savedKey = accountKey("fixture-account-two")!
        let savedURL = accountCacheURL(savedKey)
        try fm.createDirectory(at: savedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let savedCache = Cache(version: 2, updated: Date(), account: savedKey, games: [game, savedGame])
        try JSONEncoder().encode(savedCache).write(to: savedURL)
        let multi = startup()
        try await browse(multi)
        require(multi.owned.map(\.id) == [730] && multi.otherGames.map(\.id) == [731] &&
                multi.otherOwner(of: 731) == "fixture-account-two", "active and saved library lists merge once, active wins duplicates")
        multi.cloudBusy.insert(730)
        require(multi.useOwner(of: 731) != nil && SteamSignIn.accountName == "fixture-account-one",
                "cloud work prevents an owner switch")
        multi.clearCaches(preservingAccounts: true)
        require(fm.fileExists(atPath: savedURL.path), "account switch keeps the offline owner cache")
        multi.clearCaches()
        require(!fm.fileExists(atPath: savedURL.path), "full sign-out removes offline owner caches")
        SteamAccounts.enabled = false
        SteamAccounts.savedNames = []
        let empty = startup()
        try await browse(empty)
        require(empty.owned.isEmpty && empty.playtime.isEmpty, "empty cache remains idle")
        try seed(.distantPast)
        let expired = startup()
        try await browse(expired)
        require(expired.game(id)?.name == "Fixture" && expired.playtime[id]?.minutes == 37,
                "expired library and matching legacy playtime are immediately visible")
        SteamSignIn.accountName = "fixture-account-two"
        let other = startup()
        try await browse(other)
        require(other.owned.isEmpty && other.playtime.isEmpty && other.downloads.isEmpty,
                "other account receives no cached games or time")
        SteamSignIn.accountName = "fixture-account-one"
        try seed(Date())
        let fresh = startup()
        try await browse(fresh)
        require(LibraryCoverCache.shared.online == 0, "no automatic cover fetch")
        fresh.session.offline = true
        await fresh.refreshLibrary()
        require(fresh.game(id) != nil && fresh.session.connects == 1, "offline manual refresh retains library")
        fresh.session.offline = false
        await fresh.refreshLibrary()
        require(fresh.session.effectiveConnections == 1 && fresh.session.picsAppRequests == [[730]] &&
                fresh.session.packageRequests == [[1]] && fresh.session.playtimeRequests == 1 &&
                LibraryCoverCache.shared.online == 1, "149 explicit refresh one connection, one library read, one playtime read")
        fresh.session.offline = true
        fresh.install(id)
        await waitForQueue(fresh)
        require(fresh.session.picsAppRequests.count == 1 && fresh.downloads[id] != nil &&
                loggedEvents.contains { $0.contains("metadata=library") }, "manual PICS result reused, offline licence required")
        let infoURL = fresh.installFile(id)!
        let stored = try Data(contentsOf: infoURL)
        require(!String(decoding:stored,as:UTF8.self).contains("fixture-account") &&
                !stored.contains(hexData(fx["key"] as! String)), "cache excludes account names and key material")
        try fm.removeItem(at: infoURL)
        N.reset()
        let cold = startup()
        N.account = 76561197960265728 + 4242
        N.slow = false
        N.pauseAfterFirst = true
        let cacheRead = cold.initialCacheLoad
        let delayedCache = Task { @MainActor in
            await cacheRead?.value
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        cold.initialCacheLoad = delayedCache
        cold.install(id)
        try await Task.sleep(nanoseconds: 20_000_000)
        require(cold.session.connects == 0 && cold.session.picsAppRequests.isEmpty,
                "cold start waits for the initial cache before committing to an install selection")
        for _ in 0..<1000 where (cold.downloads[id]?.progress.doneBytes ?? 0) == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        cold.pause(id)
        await waitForQueue(cold)
        N.pauseAfterFirst = false
        print("Cold counts connections=\(cold.session.effectiveConnections) PICS=\(cold.session.picsAppRequests.count) package=\(cold.session.packageRequests.count) partial=\(cold.hasPartialDownload(id))")
        require(cold.session.effectiveConnections == 1 && cold.session.picsAppRequests == [[730]] &&
                cold.session.packageRequests.isEmpty && cold.downloads[id]?.state == .paused &&
                cold.hasPartialDownload(id), "149 cold immediate download one target PICS one connection no library, pause keeps journal")
        N.reset()
        let paused = startup()
        try await browse(paused)
        require(paused.downloads[id]?.state == .paused && (paused.downloads[id]?.progress.doneBytes ?? 0) > 0,
                "149 restart restores progress before connecting")
        let previous = paused.downloads[id]?.progress.doneBytes
        paused.session.offline = true
        paused.install(id)
        await waitForQueue(paused)
        print("Offline counts attempts=\(paused.session.connects) PICS=\(paused.session.picsAppRequests.count) progress=\(paused.downloads[id]?.progress.doneBytes ?? 0) previous=\(previous ?? 0) partial=\(paused.hasPartialDownload(id))")
        require(paused.session.picsAppRequests.isEmpty && paused.session.connects == 1 &&
                paused.downloads[id]?.progress.doneBytes == previous && paused.hasPartialDownload(id),
                "149 offline warm resume no PICS, one required authorization attempt, existing progress preserved")
        paused.session.offline = false
        paused.install(id)
        await waitForQueue(paused)
        require(paused.downloads[id] == nil && paused.session.picsAppRequests.isEmpty &&
                paused.session.keyRequests.count == 1 && paused.session.effectiveConnections == 1 &&
                N.manifests.isEmpty && N.chunks.count < 24 && SteamInstallFiles.buildID(appID:id, steamApps:root) == 101,
                "149 warm retry PICS=0 manifests=0 reauthorized and reused verified chunks fetched=\(N.chunks.count)")
        let hit = try Data(contentsOf: infoURL)
        let oldRecord = SteamInstallCache.read(SteamInstallCache.self, from:infoURL)!
        let entry = oldRecord.selection
        let baselineApp = SteamAppInfo.parse(appID:730, from:Data(vdf.utf8))!
        let valid = SteamInstallCache(entry, info:baselineApp, fetched:Date(), installed:101)!
        SteamInstallCache.write(valid, to:infoURL)
        func isHit(_ selection: SteamInstallCache.Selection) -> Bool {
            SteamInstallCache.inventory(selection,file:infoURL,root:root,manifests:cache).hit != nil
        }
        require(isHit(entry), "matching inventory hits")
        for key in ["account","app","path","branch","language","owned","disabled","advertised","libraryDate","dlcEnabled"] {
            var json = try JSONSerialization.jsonObject(with:JSONEncoder().encode(entry)) as! [String:Any]
            switch key {
            case "account","branch","language": json[key] = "changed"
            case "owned","disabled": json[key] = [900]
            case "path": json[key] = Data([1,2,3]).base64EncodedString()
            case "dlcEnabled": json[key] = false
            default: json[key] = 332
            }
            let changed = try JSONDecoder().decode(SteamInstallCache.Selection.self, from:JSONSerialization.data(withJSONObject:json))
            require(!isHit(changed), "metadata mismatch invalidated \(key)")
        }
        try hit.write(to:infoURL)
        require(!isHit(entry), "changed installed build invalidates previous metadata")
        SteamInstallCache.write(SteamInstallCache(entry, info:baselineApp, fetched:.distantPast, installed:101)!, to:infoURL)
        require(!isHit(entry), "expired metadata rejected")
        try Data(stored.dropLast()).write(to:infoURL)
        require(!isHit(entry), "damaged metadata rejected")
        SteamInstallCache.write(valid, to:infoURL)
        N.reset()
        paused.session.appInfo[730] = vdf.replacingOccurrences(of:"101",with:"102")
        paused.install(id,latest:true)
        await waitForQueue(paused)
        require(paused.session.picsAppRequests == [[730]] && paused.session.effectiveConnections == 1 &&
                SteamInstallFiles.buildID(appID:id,steamApps:root) == 102 && N.manifests.isEmpty && N.chunks.isEmpty &&
                N.cells.isEmpty, "149 explicit update refreshes target, reuses live session, same GID has no directory or content traffic")
        N.reset()
        paused.install(id)
        paused.pause(id)
        paused.install(id)
        for _ in 0..<1000 where paused.active != nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        require(paused.downloads[id] == nil && paused.active == nil && N.chunks.isEmpty,
                "149 immediate resume while cancelled task is still exiting finishes from local bytes")
        require(!loggedEvents.contains { $0.contains("fixture-account") || $0.contains("demand-sandbox") },
                "demand logs exclude accounts and paths")
    }
}
