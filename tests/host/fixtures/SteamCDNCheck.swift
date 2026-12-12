// SPDX-License-Identifier: GPL-3.0-or-later
// Compiled by check-steam-library.py with scripted CM and production downloader.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only the transport is replaced. URLSession still calls the production
/// delegate to enforce status, identity, byte caps and cancellation.
final class PublicFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var dataBySHA: [String: Data] = [:]
    private static var mode = "ok"
    private static var sent: [URLRequest] = []
    static func reset(_ state: String, chunks: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        dataBySHA = chunks.mapValues(hexData)
        mode = state; sent = []
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return sent }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.sent.append(request)
        let mode = Self.mode
        var data = Self.dataBySHA[url.lastPathComponent] ?? Data()
        Self.lock.unlock()
        if mode == "hang" { return }
        let length = data.count
        if mode == "corrupt" { data[17] ^= 0xff }
        if mode == "long" { data.append(0xff) }
        if mode == "short" { data.removeLast() }
        let actual = mode == "wrong-url" ? URL(string: "https://bad.invalid/")! : url
        let header = ["Content-Length": String(length + (mode == "oversize" ? 1 : 0)),
                      "Content-Encoding": mode == "encoded" ? "gzip" : "identity"]
        let response = HTTPURLResponse(url: actual, statusCode: Int(mode) ?? 200,
                                       httpVersion: "HTTP/1.1", headerFields: header)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor enum FixtureNetwork {
    static let edges = ["st.dl.eccdnx.com", "xz.pphimalayanrt.com", "dl.steam.clngaa.com"]
    static let reserve = "steampipe.akamaized.net"
    static var depots: [String: [String: Any]] = [:]
    static var rows: [[String: Any]] = []
    static var alternative: [[String: Any]]?
    static var account: UInt64 = 0
    static var owner: UInt32 = 730
    static var cells: [UInt32] = []
    static var manifests: [String] = [], chunks: [String] = [], finished: [Int] = []
    static var active = 0, peak = 0, chunkActive = 0, chunkPeak = 0
    static var fail = Set<String>()
    static var slow = false
    static var refuseChunk = false
    static var pauseAfterFirst = false
    static var scoped = true
    static var received = 0

    static func reset() {
        cells = []; manifests = []; chunks = []; finished = []; alternative = nil
        fail = []; peak = 0; chunkPeak = 0; slow = false; received = 0
        refuseChunk = false; pauseAfterFirst = false
    }

    static func load(_ session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!, host = url.host!
        if host == "127.0.0.1" { return try await session.data(for: request) }
        guard url.scheme == "https", url.port == nil, url.user == nil else { throw SteamError.invalidMessage }
        func respond(_ data: Data, _ status: Int = 200) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if host == "api.steampowered.com" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            guard query.count == 2, let value = query.first(where: { $0.name == "cell_id" })?.value,
                  let cell = UInt32(value) else { throw SteamError.invalidMessage }
            cells.append(cell)
            return respond(try JSONSerialization.data(withJSONObject: ["response": ["servers": cell == 33 ? alternative ?? rows : rows]]))
        }
        let path = url.pathComponents
        guard path.count >= 5, let depot = depots[path[2]], let id = Int(path[2]) else { throw SteamError.invalidMessage }
        if url.query != "auth=fixture-\(account)-\(host)-\(owner)-\(id)" { scoped = false; return respond(Data(), 403) }
        let isManifest = path[3] == "manifest"
        if isManifest { manifests.append(host) } else { chunks.append(host) }
        if fail.contains(host) { return respond(Data(), 503) }
        if isManifest {
            active += 1; peak = max(active, peak)
            defer { active -= 1 }
            try await Task.sleep(nanoseconds: slow ? 3_000_000_000 : (id == 1 ? 70_000_000 : 10_000_000))
            finished.append(id)
            return respond(hexData(depot["manifest"] as! String))
        }
        chunkActive += 1; chunkPeak = max(chunkPeak, chunkActive)
        defer { chunkActive -= 1 }
        if refuseChunk { refuseChunk = false; return respond(Data(), 403) }
        if pauseAfterFirst && received > 0 { try await Task.sleep(nanoseconds: 3_000_000_000) }
        try await Task.sleep(nanoseconds: id == 6 && host == edges[0] ? 60_000_000 : 3_000_000)
        let content = hexData((depot["chunks"] as! [String: String])[path[4]]!)
        received += content.count
        return respond(content)
    }
}

@MainActor func cdnChecks(_ fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let root = URL(fileURLWithPath: fx["tmp"] as! String)
    let cfg = MadeiraConfig.url!
    let store = SettingsFile.shared
    require(SteamCDNSettings().cell == nil && SteamCDNSettings().chunks == 8, "defaults follow the CM")
    typealias Region = SteamDownloadRegion
    require(SteamCDNSettings().regionLabel == "自动", "automatic selection label")
    require(Region.search(" ").count == 186 && Region.all.filter(\.steamChina).count == 23, "snapshot coverage")
    require(Region.search("47").map(\.zh) == ["中国 - 上海"] && Region.search("64").map(\.en) == ["US - Los Angeles"], "exact ID, not a substring")
    require(Region.search("圣地亚哥").map(\.id).sorted() == [74, 117], "same city label in distinct regions")
    require(Region.search("sAo PAULO").map(\.id) == [25] && Region.search("CN_XIAN").map(\.id) == [160], "diacritic and original key")
    require(Region.search("中国 深圳").map(\.id) == [201] && Region.search("123").isEmpty, "search Chinese and exclude gaps")
    for region in Region.all {
        require(Region.search(String(region.id)).map(\.id) == [region.id], "every cell searchable")
    }
    let sample = #"{"id":47,"key":"cn_shanghai","zh":"上海","en":"Shanghai","steamChina":true}"#
    for bad in ["[\(sample),\(sample)]", "no data", "[\(sample.replacingOccurrences(of: "47", with: "0"))]"] {
        require(Region.decode(Data(bad.utf8)).isEmpty, "reject malformed, zero or duplicated cell")
    }
    require(SteamCDNSettings.save(cell: "4294967295") && SteamCDNSettings().regionLabel == "自定义 · 4294967295", "unknown UInt32 maximum round trip")
    for bad in ["0", "-1", "+1", " 1", "02", "47.0", "4294967296", "1\n[steam]"] {
        require(!SteamCDNSettings.save(cell: bad), "reject invalid CellID")
    }
    require(!SteamCDNSettings.save(chunks: 0) && !SteamCDNSettings.save(chunks: 9), "bounded concurrency")
    try "[steam]\nmadeira.steam.cellID = 47\n[ui]\nkeep = 3\nmadeira.steam.cellID = true\nmadeira.steam.concurrentChunks = 99\n".write(to: cfg, atomically: true, encoding: .utf8)
    require(SteamCDNSettings().cell == nil && SteamCDNSettings().chunks == 8, "malformed values and unrelated sections ignored")
    try "[ui]\nkeep = 3\nmadeira.steam.cellID = 64\nmadeira.steam.concurrentChunks = 2\n".write(to: cfg, atomically: true, encoding: .utf8)
    require(SteamCDNSettings().cell == 64 && SteamCDNSettings().chunks == 2, "external edit reloads")

    let mixed: [[String: Any]] = [
        ["host": N.edges[0].uppercased(), "vhost": "", "https_support": "Optional"],
        ["host": "untrusted.invalid", "vhost": N.edges[1], "allowed_app_ids": ["730"]],
        ["host": N.edges[2], "vhost": "x.invalid", "https_support": "mandatory"],
        ["host": "cache1.steamcontent.com"], ["host": "a.b.akamaized.net"], ["host": "cdn.steamstatic.com"],
        ["host": N.edges[0]], ["host": N.edges[1], "https_support": "unavailable"],
        ["host": N.edges[0], "use_as_proxy": "true"], ["host": N.edges[2], "allowed_app_ids": [731]],
        ["host": "bad.steamcontent.com", "allowed_app_ids": "730"], ["host": "proxy.steamcontent.com", "use_as_proxy": 1]
    ]
    let selected = SteamCDN.select(mixed, appID: 730)
    require(selected.hosts.count == 6 && selected.pool.map(SteamCDN.label) == N.edges + ["cache1.steamcontent.com", N.reserve], "mixed directory, canonical vhost / host and reserved fallback slot")
    require(selected.skipped == [.duplicate: 1, .restricted: 2, .proxy: 2, .httpOnly: 1], "distinct filter reasons")
    for edge in N.edges {
        for bad in [edge + ".evil.test", "x." + edge, edge + ":80", edge + "@evil.test", edge + "/", edge + ".", "https://" + edge] {
            require(SteamCDN.canonical(bad) == nil, "reject lookalike and non-DNS input")
        }
    }
    for bad in ["a..steamcontent.com", "@a.steamcontent.com", "-a.steamcontent.com", "a?.steamcontent.com", "a%.steamcontent.com", "127.0.0.1"] {
        require(SteamCDN.canonical(bad) == nil, "invalid host syntax")
    }
    let denied = try JSONSerialization.data(withJSONObject: ["response": ["servers": [["host": N.edges[0], "https_support": "unavailable"]]]])
    let global = try JSONSerialization.data(withJSONObject: ["response": ["servers": [["host": "cache1.steamcontent.com", "allowed_app_ids": [730]]]]])
    var queried: [UInt32] = []
    let pools = try await SteamCDN.discover(apps: [730, 731], automatic: 64, manual: 47) { cell in
        queried.append(cell); return cell == 47 ? denied : global
    }
    require(queried == [47, 64, 33] && pools[730]?.hosts.count == 2 && pools[731]?.hosts == [SteamCDN.fallback], "HTTP-only -> automatic directory, owner restrictions respected")
    queried = []
    let outage = try await SteamCDN.discover(apps: [730], automatic: 47, manual: nil) { cell in
        queried.append(cell); throw URLError(.timedOut)
    }
    require(queried == [47, 0] && outage[730]?.hosts == [SteamCDN.fallback], "bounded directory outage -> HTTPS reserve")
    let blocked = try JSONSerialization.data(withJSONObject: ["response": ["servers": [["host": N.reserve, "allowed_app_ids": [731]]]]])
    let restricted = try await SteamCDN.discover(apps: [730], automatic: 0, manual: nil) { _ in blocked }
    require(restricted[730]?.hosts == [], "no synthetic fallback to an explicitly forbidden reserve")
    let health = ContentHostHealth()
    health.recordSuccess("slow", bytes: 10000, seconds: 0.12, manifest: false)
    health.recordSuccess("fast", bytes: 800000, seconds: 0.15, manifest: false)
    require(health.order(["slow", "fast"], seed: 0).first == "fast", "effective throughput beats a tiny response")
    health.recordFailure("fast", reason: "fixture")
    require(health.order(["slow", "fast"], seed: 1).first == "slow", "failure demotes fastest edge")
    require((try? DepotManifest.parse(depotID: 1, manifestGID: 1, data: Data(repeating: 0, count: 5))) == nil, "short malformed manifest fails safely")

    N.depots = fx["depots"] as! [String: [String: Any]]
    let session = ScriptedSession()
    session.authToken = "scoped"; session.requestCode = 424242
    session.keys = Dictionary(uniqueKeysWithValues: (1...6).map { (UInt32($0), hexData(fx["key"] as! String)) })
    N.account = session.steamID
    let downloader = DepotDownloader(session: session)
    var app = SteamAppInfo(appID: 730, name: "Fixture", installDir: "Fixture")
    app.depots = [1, 2, 2, 3, 4, 5].map { .init(depotID: UInt32($0), manifests: ["public": UInt64($0)]) }
    @MainActor func run(_ name: String, _ game: SteamAppInfo) async throws -> URL {
        let dir = root.appendingPathComponent(name)
        downloader.manifestCacheFolder = dir.appendingPathComponent("cache")
        return try await downloader.install(game, steamApps: dir) { _ in }
    }
    for (i, edge) in N.edges.enumerated() {
        N.reset(); N.rows = [["host": edge, "https_support": "optional"]]
        let cell = [47, 64, 123][i]
        require(SteamCDNSettings.save(cell: String(cell)) && SteamCDNSettings().cell == UInt32(cell), "menu and custom CellID persist")
        require(SteamCDNSettings().regionLabel == ["中国 - 上海 · 47", "美国 - 洛杉矶 · 64", "自定义 · 123"][i], "selection label reflects file")
        let dir = try await run(edge, app)
        let bytes = try Data(contentsOf: dir.appendingPathComponent("overlap.bin"))
        require(N.cells == [UInt32(cell)] && Set(N.manifests) == [edge] && Set(N.chunks) == [edge], "selected directory cell, manifest and chunks on \(edge)")
        require(N.peak == 2 && N.chunkPeak <= 2 && N.finished.first == 2 && N.finished.count == 5 && bytes == hexData(fx["expected"] as! String), "bounded out-of-order requests, deduplication and last mount wins")
        require(loggedEvents.last?.contains("verified-bytes=\(N.received) ") == true, "verified encrypted bytes counted exactly")
        N.reset(); _ = try await run(edge, app)
        require(N.manifests.isEmpty && N.chunks.isEmpty && loggedEvents.last?.contains("received-bytes=0 ") == true, "cache and repair do not inflate transfer bytes")
    }
    require(SteamCDNSettings.save(cell: "") && store.values("ui")[SteamCDNSettings.cellKey] == nil && store.values("ui")["keep"] == "3", "one tap automatic preserves other settings")
    N.reset(); N.rows = mixed; N.fail = Set(N.edges + ["cache1.steamcontent.com"])
    var single = app; single.depots = [app.depots[0]]
    _ = try await run("reserve", single)
    require(N.cells == [session.cellID] && N.manifests.count == 5 && N.manifests.last == N.reserve && N.chunks.contains(N.reserve), "all primaries fail, reserve reached for both stages")
    N.reset(); N.fail = Set(N.edges + ["cache1.steamcontent.com", N.reserve])
    do { _ = try await run("outage", single); require(false, "complete outage fails") }
    catch { require(N.manifests.count == 5 && Set(N.manifests).count == 5, "one bounded pass through failed hosts") }
    N.reset(); N.rows = [["host": N.edges[0]]]; N.slow = true
    let task = Task { try await run("cancelled", app) }
    for _ in 0..<100 where N.active < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
    task.cancel()
    do { _ = try await task.value; require(false, "cancelled install did not finish") }
    catch is CancellationError {
        require(N.manifests.count == 2 && N.active == 0 && N.chunks.isEmpty && loggedEvents.last?.contains("status=paused") == true, "structured cancellation drains workers without scheduling more")
    }
    require(SteamCDNSettings.save(chunks: 1), "manual one-worker limit")
    N.reset(); N.refuseChunk = true
    let calls = session.authRequests.count
    _ = try await run("refresh", single)
    require(session.authRequests.count == calls + 1 && N.chunks.count == 3, "chunk refusal refreshes scoped permission once")
    N.reset(); N.pauseAfterFirst = true
    let interrupted = Task { try await run("pause", single) }
    for _ in 0..<200 where N.chunks.count < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
    interrupted.cancel()
    do { _ = try await interrupted.value; require(false, "cannot complete during pause") }
    catch is CancellationError {
        require(N.received > 0 && N.chunkPeak == 1 && loggedEvents.last?.contains("status=paused") == true &&
                loggedEvents.last?.contains("verified-bytes=\(N.received) ") == true, "pause reports actual transferred bytes and respects one worker")
    }
    require(SteamCDNSettings.save(cell: "201"), "switch to Shenzhen while paused")
    N.reset(); _ = try await run("pause", single)
    require(N.cells == [201] && N.manifests.isEmpty && N.chunks.count == 1, "resume requests new cell and only missing chunk")
    require(SteamCDNSettings.save(cell: ""), "restore automatic after resume")
    N.reset(); N.rows = [["host": N.edges[0]], ["host": N.edges[1]]]
    var speed = app; speed.depots = [.init(depotID: 6, manifests: ["public": 6])]
    _ = try await run("speed", speed)
    let fast = N.chunks.filter { $0 == N.edges[1] }.count
    require(N.chunks.count == 24 && fast >= 21 && N.chunks.contains(N.edges[0]), "real verified fixture transfers prefer faster edge: \(fast)/24 without probes")
    let directory = N.edges.map { ["host": $0, "vhost": $0, "https_support": "unavailable", "type": "CDN"] }
    let alt = "cache1-hkg1.steamcontent.com"
    let primary = SteamCDN.select(directory, appID: 730)
    require(primary.hosts.isEmpty && primary.publicEdges.count == 3 && primary.skipped[.httpOnly] == 3,
            "113 reconstruction offered=3 usable=0 httpOnly=3 invalidHost=0, exact public candidates only")
    for mode in ["", "http", "false", "https", "corrupt", "0"] {
        let rejection = SteamCDN.select([["type":"CDN", "host":N.edges[0], "https_support": mode]], appID: 730)
        require(rejection.publicEdges.isEmpty && rejection.skipped[.invalidProtocol] == 1, "invalid protocol \(mode) cannot opt into HTTP")
    }
    for denied: [String: Any] in [["vhost":"bad.invalid"], ["type":"proxy"], ["port":8080], ["host":"x." + N.edges[0]],
                                  ["host":"abc.steamcontent.com"], ["use_as_proxy":true], ["steam_china_only":true],
                                  ["allowed_app_ids":[731]], ["https_support":false], ["https_support":NSNull()]] {
        var row: [String: Any] = directory[0]
        row.merge(denied) { _, bad in bad }
        require(SteamCDN.select([row], appID: 730).publicEdges.isEmpty, "public route rejects malformed or ineligible directory row")
    }
    require(SteamCDNSettings.save(cell: "47") && SteamCDNSettings().publicChunks, "Shanghai and default compatibility")
    let previousCell = session.cellID
    session.cellID = 47
    typealias Transport = PublicFixtureProtocol
    let contents = N.depots["1"]!["chunks"] as! [String:String]
    func standard(_ mode: String) {
        N.reset(); N.rows = directory
        N.alternative = [["host": alt, "https_support": "mandatory"]]
        session.publicHosts = Set(N.edges)
        session.emptyAnswer = false
        session.refusePublic = false
        Transport.reset(mode, chunks: contents)
    }
    var free = single
    free.isFreeApp = true
    for mode in ["ok", "403", "302", "404", "503", "oversize", "short", "long", "encoded", "wrong-url", "corrupt"] {
        standard(mode)
        let dir = try await run("public-" + mode, free)
        let bytes = try Data(contentsOf: dir.appendingPathComponent("part-1.bin"))
        require(bytes == hexData(fx["part"] as! String), "\(mode) verified file matches known plaintext")
        require(N.cells == [47, 0, 33] && N.manifests == [alt] && N.chunks == Array(repeating: alt, count: mode == "ok" ? 1 : 2),
                "\(mode) bounded HTTPS re-selection, manifest and first transfer always secure, HTTPS retry when needed")
        let requests = Transport.requests
        require(requests.count == 1 && requests.allSatisfy { r in
            guard let url = r.url, let host = url.host else { return false }
            return N.edges.contains(host) && url.scheme == "http" && url.port == nil && url.user == nil &&
                url.password == nil && url.query == nil && url.fragment == nil && r.httpBody == nil && r.httpMethod == "GET" &&
                url.path == "/depot/1/chunk/" + url.lastPathComponent && contents[url.lastPathComponent] != nil &&
                ["Cookie", "Authorization", "Proxy-Authorization", "Referer"].allSatisfy { r.value(forHTTPHeaderField: $0) == nil }
        }, "\(mode) one credential-free HTTP chunk, no redirects or reauthorization")
    }
    for reason in ["disabled", "token", "unknown", "refused", "paid", "beta", "old-manifest"] {
        standard("ok")
        var game = free
        if reason == "disabled" { require(SteamCDNSettings.save(publicChunks: false), "disable compatibility") }
        if reason == "token" { session.publicHosts = [] }
        if reason == "unknown" { session.emptyAnswer = true }
        if reason == "refused" { session.refusePublic = true }
        if reason == "paid" { game.isFreeApp = false }
        if reason == "beta" { game.branch = "test" }
        if reason == "old-manifest" { game.depots = speed.depots }
        _ = try await run("private-" + reason, game)
        require(Transport.requests.isEmpty && !N.chunks.isEmpty && Set(N.chunks) == [alt] && N.manifests == [alt],
                "\(reason) excludes regional HTTP and uses eligible HTTPS retry only")
        require(SteamCDNSettings.save(publicChunks: true) && store.values("ui")[SteamCDNSettings.publicKey] == nil,
                "compatibility restores default in unified config")
    }
    standard("hang")
    let pause = Task { try await run("public-pause", free) }
    for _ in 0..<200 where Transport.requests.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
    pause.cancel()
    do { _ = try await pause.value; require(false, "cancel public transfer") }
    catch is CancellationError { require(Transport.requests.count == 1 && N.chunks.count == 1, "public cancellation is terminal for this attempt") }
    standard("ok")
    _ = try await run("public-pause", free)
    require(N.manifests.isEmpty && N.chunks.count == 1, "resume reads authenticated cache, transfers one remaining chunk")
    let cache = root.appendingPathComponent("public-pause/cache")
    let stored = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
    let file = stored.first { $0.pathExtension == "manifest" }!
    #if canImport(CryptoKit)
    let mac = file.appendingPathExtension("mac")
    require(FileManager.default.fileExists(atPath: mac.path), "TLS manifest has a local authentication tag")
    var tampered = try Data(contentsOf: file)
    tampered[tampered.count - 6] ^= 1
    try tampered.write(to: file, options: .atomic)
    standard("ok")
    _ = try await run("public-pause", free)
    require(N.manifests == [alt] && N.chunks.isEmpty && Transport.requests.isEmpty, "corrupt cache is replaced over HTTPS, intact game files retained")
    #endif
    let wrongID = try DepotManifest.matchesIdentity(Data(contentsOf: file), depot: 2, gid: 1)
    let wrongVersion = try DepotManifest.matchesIdentity(Data(contentsOf: file), depot: 1, gid: 2)
    require(!wrongID && !wrongVersion, "wrong depot or manifest version cannot confer public eligibility")
    standard("ok")
    let diagnostics = try await SteamDownloadDiagnostic.run(settings: SteamCDNSettings(), automatic: 47) { request in
        let url = request.url!
        guard url.scheme == "https", request.httpBody == nil, request.value(forHTTPHeaderField: "Authorization") == nil else { throw SteamError.invalidMessage }
        if url.host == "api.steampowered.com" { return try await N.load(.shared, request: request) }
        guard request.httpMethod == "HEAD", url.path == "/", url.query == nil else { throw SteamError.invalidMessage }
        let code = url.host == alt ? 403 : 302
        return (Data(), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
    let report = diagnostics.joined(separator: " ")
    require(N.cells == [47, 0, 33] && report.contains("仅 HTTP 3") && report.contains("回退到 Cell 33") &&
            report.contains("拒绝跳转 302") && report.contains("访问受限 403") && Transport.requests.isEmpty,
            "manual diagnostic reports directory, HTTPS fallback, refused and redirected without Steam logon or body")
    let tiny = ContentHostHealth()
    tiny.beginTransfer()
    tiny.recordSuccess("https://" + alt, bytes: 64, seconds: 0.499, manifest: false)
    require(tiny.summary().contains("verified-bytes/s=warming") && !loggedEvents.last!.contains("bytes/s="),
            "a 64 byte success is never a stable rate")
    let metrics = ContentHostHealth(), now = ProcessInfo.processInfo.systemUptime
    let start = loggedEvents.count
    metrics.beginTransfer(at: now - 21)
    for tick in 1...21 {
        metrics.recordSuccess("https://" + alt, bytes: 65536, seconds: 1, manifest: false, at: now - 21 + Double(tick))
    }
    let reports = loggedEvents.dropFirst(start).filter { $0.contains("transfer status=active") }
    require(reports.count == 2 && reports.allSatisfy { $0.contains("window-bytes/s=65536 ") && $0.contains("https/" + alt) },
            "continuous verified reports are throttled to ten-second intervals and show effective throughput")
    require(loggedEvents.contains { $0.contains("protocol=http stage=chunk fallback=no") } &&
            loggedEvents.contains { $0.contains("protocol=https stage=chunk fallback=directory") } &&
            !loggedEvents.contains { $0.contains("protocol=http stage=manifest") }, "regional transfers distinguished from secure fallback")
    session.cellID = previousCell
    session.publicHosts.removeAll()
    require(SteamCDNSettings.save(cell: ""), "restore automatic for account test")
    N.rows = [["host": N.edges[0]]]
    N.reset(); N.owner = 731; single.depots[0].fromApp = 731
    _ = try await run("owner", single)
    session.steamID += 1; N.account = session.steamID
    _ = try await run("account", single)
    require(N.scoped, "tokens isolated by account, content owner, depot and exact endpoint")
    require(SteamCDNSettings.save(chunks: 8) && store.values("ui")[SteamCDNSettings.chunksKey] == nil, "default concurrency restored")
    downloader.contentHosts = { _ in [fx["redirect"] as! String] }
    do { _ = try await run("redirect", single); require(false, "must reject redirect") }
    catch { require(error as? SteamError == .contentHTTP(302), "URLSession did not follow redirect") }
    let log = loggedEvents.joined(separator: "\n")
    require(!log.contains("424242") && !log.contains("auth=") && !log.contains("fixture-") && !log.contains("://"), "logs contain no credentials, codes or URLs")
}
