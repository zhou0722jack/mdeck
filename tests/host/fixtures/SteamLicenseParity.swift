// SPDX-License-Identifier: GPL-3.0-or-later
// Appended to the host checks with the real ownedDepots closure from each build.

@MainActor final class TestLibrary {
    let fetcher: SteamLibraryFetcher
    init(_ session: ScriptedSession) { fetcher = SteamLibraryFetcher(session: session) }

    func install(_ downloader: DepotDownloader, _ game: SteamAppInfo, _ root: URL, dlcDepots: Set<UInt32>) async throws {
        _ = try await downloader.install(game, steamApps: root, /* OWNED_DEPOTS */) { _ in }
    }
}

@MainActor func parityChecks(_ fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let root = URL(fileURLWithPath: fx["tmp"] as! String)
    let game = #""appinfo" { "common" { "type" "Game" "name" "Fixture" "oslist" "windows" } }"#
    let dlc = #""appinfo" { "common" { "type" "DLC" "name" "Extra" } }"#
    for variant in ["normal", "unknown", "empty", "omitted", "mixed"] {
        let cm = ScriptedSession()
        cm.licenses = [1,2,3,4]
        cm.packageBuffers = [1: packageBuffer(apps: [730,800], depots: [731,732]),
                             2: packageBuffer(apps: [], depots: []), 3: packageBuffer(apps: [], depots: []),
                             4: packageBuffer(apps: [], depots: [])]
        cm.appInfo = [730: game, 800: dlc]
        if variant == "unknown" || variant == "mixed" { cm.unknown = [2] }
        if variant == "empty" || variant == "mixed" { cm.packageBuffers[3] = Data() }
        if variant == "omitted" || variant == "mixed" { cm.omitted = [4] }
        let f = SteamLibraryFetcher(session: cm)
        let games = try await f.fetchOwnedApps()
        let ids = try await f.ownedDepotIDs()
        require(games.map(\.appID) == [730] && f.ownedDLC.map(\.appID) == [800] && ids == [731,732],
                "parity \(variant) refresh game 730 DLC 800 owned 731 732")
        cm.appInfo[730] = nil
        let next = try await f.fetchOwnedApps()
        require(next.isEmpty && cm.packageRequests.count == 3, "parity \(variant) refreshed missing app omitted")
    }
    let many = ScriptedSession()
    many.licenses = Array(1...101)
    for i in many.licenses {
        many.packageBuffers[i] = packageBuffer(apps: [i], depots: [i])
        many.appInfo[i] = game
    }
    let batch = SteamLibraryFetcher(session: many)
    let all = try await batch.fetchOwnedApps()
    let depots = try await batch.ownedDepotIDs()
    require(all.count == 101 && depots.count == 101 && many.packageRequests.map(\.count) == [50,50,1,50,50,1] &&
            many.picsAppRequests.map(\.count) == [50,50,1], "parity 101 packages and apps batched 50 50 1")
    N.depots = fx["depots"] as! [String: [String: Any]]
    N.depots["731"] = N.depots["1"]; N.depots["732"] = N.depots["2"]
    N.rows = [["host":"cache1.steamcontent.com"]]
    for mode in ["mixed", "listed735", "listed2347777", "empty", "timeout", "localDLC", "off"] {
        let cm = ScriptedSession()
        cm.authToken = "scoped"; cm.cellID = 64; N.account = cm.steamID
        cm.keys = [731: hexData(fx["key"] as! String), 732: hexData(fx["key"] as! String)]
        cm.licenses = [1,2,3,4]; cm.unknown = [2]; cm.omitted = [4]
        var owned: [UInt32] = mode == "empty" ? [] : [731,732]
        if mode == "listed735" { owned.append(735) }
        if mode == "listed2347777" { owned.append(2347777) }
        cm.packageBuffers[1] = packageBuffer(apps: [730], depots: owned)
        cm.packageTimeout = mode == "timeout" || mode == "localDLC"
        let lib = TestLibrary(cm)
        let downloader = DepotDownloader(session: cm)
        let dir = root.appendingPathComponent(mode)
        downloader.manifestCacheFolder = dir.appendingPathComponent("cache")
        var app = SteamAppInfo(appID: 730, name: "Synthetic", installDir: "Synthetic")
        app.depots = [731,732,735,2347777].map { .init(depotID: UInt32($0), manifests:["public":UInt64($0)]) }
        app.depots.append(.init(depotID: 2347779, dlcAppID: 800, manifests:["public":8]))
        if mode == "off" { app.dlcOff = [800] }
        let local: Set<UInt32> = ["off", "localDLC"].contains(mode) ? [2347779] : []
        N.reset()
        var failure: UInt32?
        do { try await lib.install(downloader, app, dir, dlcDepots: local) }
        catch SteamError.depotKeyNotFound(let id) { failure = id }
        let expected: UInt32? = ["timeout","empty","listed735"].contains(mode) ? 735 : (mode == "listed2347777" ? 2347777 : nil)
        let requests = cm.keyRequests.map(\.depot)
        var keys: [UInt32] = [731,732,735]
        if expected != 735 { keys.append(2347777) }
        if mode == "localDLC" { keys.append(2347779) }
        let record = dir.appendingPathComponent("appmanifest_730.acf")
        require(requests == keys && failure == expected && Set(cm.codeRequests.map(\.depot)) == [731,732] &&
                N.chunks.isEmpty == (expected != nil) && FileManager.default.fileExists(atPath: record.path) == (expected == nil),
                "parity \(mode) key requests \(requests) failed \(failure ?? 0) chunks \(N.chunks.count)")
        if mode == "timeout" {
            do { _ = try await lib.fetcher.fetchOwnedApps(); require(false, "library timeout") }
            catch SteamError.connectionTimeout {
                require(cm.packageRequests.count == 3 && N.received == 0, "parity log117 three failed lookups 735 denied zero bytes")
            }
        }
    }
}
