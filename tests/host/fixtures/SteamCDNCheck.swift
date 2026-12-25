// SPDX-License-Identifier: GPL-3.0-or-later
// Compiled by check-steam-library.py with scripted CM and production downloader.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if !REFERENCE
// Intercept every request at the session boundary, including a malformed
// origin. The production response delegate and byte cap still run.
final class RegionalProtocol: URLProtocol {
    #if os(Linux)
    private static let policyLock = NSLock()
    private static var direct = false
    static func permitsFixture(_ url: URL) -> Bool {
        policyLock.lock(); defer { policyLock.unlock() }
        return direct && SteamRegionalCDN.domains.contains(url.host ?? "")
    }
    static func setFixturePolicy(direct: Bool) {
        policyLock.lock(); defer { policyLock.unlock() }
        self.direct = direct
    }
    #endif
    private var work: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { work?.cancel(); work = nil }
    override func startLoading() {
        work = Task { @MainActor in
            let url = request.url!, host = url.host!, p = url.pathComponents
            if !FixtureNetwork.edges.contains(host) {
                FixtureNetwork.forbidden += 1
                let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
                client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client!.urlProtocolDidFinishLoading(self)
                return
            }
            let isChunk = p.count == 5 && p[1] == "depot" && p[3] == "chunk"
            let isManifest = (p.count == 6 || p.count == 7) && p[1] == "depot" && p[3] == "manifest" && p[5] == "5"
            precondition(isChunk || isManifest)
            precondition(url.user == nil && url.port == nil && url.fragment == nil)
            if !FixtureNetwork.regionalRequireToken {
                precondition(isChunk && url.query == nil)
            }
            precondition(request.httpMethod == "GET" && request.httpBody == nil)
            for field in ["Cookie", "Authorization", "Proxy-Authorization", "Referer"] {
                precondition(request.value(forHTTPHeaderField: field) == nil)
            }
            if let hook = FixtureNetwork.regionalHook {
                if let custom = try? await hook(url, host, isManifest, p) {
                    guard !Task.isCancelled else { return }
                    let response = HTTPURLResponse(url: custom.finalURL ?? url, statusCode: custom.status,
                                                   httpVersion: "HTTP/1.1", headerFields: custom.headers)!
                    client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    if !custom.body.isEmpty { client!.urlProtocol(self, didLoad: custom.body) }
                    client!.urlProtocolDidFinishLoading(self)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let id = p[2]
            if isManifest {
                FixtureNetwork.regionalManifests.append("\(url.scheme!) \(host)")
                let depotKey = p[4] == "7312" ? "731_v2" : id
                let bytes = hexData(FixtureNetwork.depots[depotKey]!["manifest"] as! String)
                let headers = ["Content-Length": String(bytes.count)]
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client!.urlProtocol(self, didLoad: bytes)
                client!.urlProtocolDidFinishLoading(self)
                return
            }
            let depotKey: String
            if let chunks = FixtureNetwork.depots[id]?["chunks"] as? [String: String], chunks[p[4]] != nil {
                depotKey = id
            } else {
                depotKey = "731_v2"
            }
            let chunks = FixtureNetwork.depots[depotKey]!["chunks"] as! [String: String]
            var bytes = hexData(chunks[p[4]]!)
            FixtureNetwork.regional.append("\(url.scheme!) \(host)")
            let mode = FixtureNetwork.mode
            var headers = ["Content-Length": String(bytes.count)]
            if mode == "sha", let altered = FixtureNetwork.depots[id]!["collision"] as? [String: String],
               let value = altered[p[4]] { bytes = hexData(value) }
            if mode == "short" { bytes.removeLast() }
            if mode == "long" { bytes.append(0) }
            if mode == "corrupt" { bytes[0] ^= 1 }
            if mode == "size" { headers["Content-Length"] = "999999999" }
            if mode == "encoding" { headers["Content-Encoding"] = "gzip" }
            let response = HTTPURLResponse(url: url, statusCode: Int(mode) ?? 200,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: bytes)
            client!.urlProtocolDidFinishLoading(self)
        }
    }
}
#endif

@MainActor enum FixtureNetwork {
    static var strictAudit = false, runtime = false, forbidden = 0
    static func direct(_ url: URL) async throws -> (URL, URLResponse) {
        forbidden += 1
        throw SteamError.invalidMessage
    }
    struct RegionalReply {
        let status: Int
        let headers: [String: String]
        let body: Data
        var finalURL: URL? = nil
    }
    static var onChunk: (() -> Void)?
    static var regional: [String] = []
    static var regionalManifests: [String] = []
    static var regionalRequireToken = false
    static var regionalHook: ((URL, String, Bool, [String]) async throws -> RegionalReply?)?
    static var mode = ""
    static let edges = ["st.dl.eccdnx.com", "xz.pphimalayanrt.com", "dl.steam.clngaa.com"]
    static let reserve = "steampipe.akamaized.net"
    static var depots: [String: [String: Any]] = [:]
    static var rows: [[String: Any]] = []
    static var account: UInt64 = 0
    static var owner: UInt32 = 730
    static var cells: [UInt32] = []
    static var directoryStep: (() async throws -> (Int, [String: String])?)?
    static var manifests: [String] = [], chunks: [String] = [], finished: [Int] = []
    static var active = 0, peak = 0, chunkActive = 0, chunkPeak = 0
    static var fail = Set<String>()
    static var slow = false
    static var refuseChunk = false
    static var optionalOutage = false
    static var pauseAfterFirst = false
    static var scoped = true
    static var received = 0

    static var peer: SteamPeerChunkSource?
    static var peerActive = 0, peerPeak = 0, peerRequests = 0
    static var manifestOnly = false
    static var peerBroken = false, outage = false, rejectAllChunks = false
    static var attempts: [String: Int] = [:]

    static func peerChunk(depot: UInt32, sha: String) async throws -> SteamLANPeer.ChunkResponse {
        peerActive += 1; peerPeak = max(peerPeak, peerActive); peerRequests += 1
        defer { peerActive -= 1 }
        try await Task.sleep(nanoseconds: 40_000_000)
        if peerBroken { throw SteamError.checksumMismatch }
        let content = hexData((depots[String(depot)]!["chunks"] as! [String: String])[sha]!)
        return .init(result: 1, depotID: depot, sha: hexData(sha), encrypted: true, data: content)
    }

    static func reset() {
        cells = []; manifests = []; chunks = []; finished = []; attempts = [:]
        regional = []; regionalManifests = []; mode = ""
        fail = []; peak = 0; chunkPeak = 0; slow = false; received = 0
        refuseChunk = false; pauseAfterFirst = false
    }

    static func load(_ session: URLSession, request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!, host = url.host!
        if strictAudit && host != "api.steampowered.com" && !edges.contains(host) { forbidden += 1 }
        if host == "127.0.0.1" { return try await session.data(for: request) }
        guard url.scheme == "https", url.port == nil, url.user == nil else { throw SteamError.invalidMessage }
        func respond(_ data: Data, _ status: Int = 200) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if host == "api.steampowered.com" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            guard query.count == 2, let value = query.first(where: { $0.name == "cell_id" })?.value,
                  let cell = UInt32(value) else { throw SteamError.invalidMessage }
            require(query.contains { $0.name == "max_servers" && $0.value == "20" } &&
                    url.path.contains("GetServersForSteamPipe") && request.value(forHTTPHeaderField: "Authorization") == nil,
                    "production directory uses max_servers=20 without credentials")
            cells.append(cell)
            if let step = directoryStep {
                require(request.timeoutInterval > 0 && request.timeoutInterval <= 10, "bounded directory request")
                if let (code, fields) = try await step() {
                    return (Data("private-server-text".utf8),
                            HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: fields)!)
                }
            }
            if outage { throw URLError(.timedOut) }
            return respond(try JSONSerialization.data(withJSONObject: ["response": ["servers": rows]]))
        }
        let path = url.pathComponents
        guard path.count >= 5, let depot = depots[path[2]], let id = Int(path[2]) else { throw SteamError.invalidMessage }
        let requestedOwner: UInt32 = (runtime || optionalOutage) && id == 2 ? 228980 : owner
        #if BUILD145
        if !strictAudit, edges.contains(host), path[3] == "manifest" {
            precondition(url.query == nil && path.last == "424242")
        } else if url.query != "auth=fixture-\(account)-\(host)-\(requestedOwner)-\(id)" {
            scoped = false; return respond(Data(), 403)
        }
        #else
        if url.query != "auth=fixture-\(account)-\(host)-\(requestedOwner)-\(id)" { scoped = false; return respond(Data(), 403) }
        #endif
        let isManifest = path[3] == "manifest"
        if isManifest { manifests.append(host) } else { chunks.append(host) }
        if strictAudit && isManifest {
            precondition(path.last == "424242" && url.scheme == "https")
            if mode == "renewManifest" && manifests.count == 1 { return respond(Data(), 401) }
        }
        if !isManifest {
            attempts[path[4], default: 0] += 1
            if rejectAllChunks { return respond(Data(), 503) }
        }
        if (fail.contains(host) && (isManifest || !manifestOnly)) || (optionalOutage && id == 2 && !isManifest) { return respond(Data(), 503) }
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
        if mode == "refusedTLS" { return respond(Data(), 403) }
        if pauseAfterFirst && chunks.count > 1 { try await Task.sleep(nanoseconds: 3_000_000_000) }
        try await Task.sleep(nanoseconds: id == 6 && host == "cache1.steamcontent.com" ? 120_000_000 : 25_000_000)
        let content = hexData((depot["chunks"] as! [String: String])[path[4]]!)
        onChunk?()
        if mode == "corruptTLS" { return respond(Data(repeating:0,count:content.count)) }
        if mode == "redirectTLS" { return respond(Data(),302) }
        received += content.count
        return respond(content)
    }
}

#if BUILD149
#if os(Linux)
import Glibc
import CommonCrypto
#else
import CryptoKit
import Darwin
#endif

/// Inject a short read or EINTR at the system call boundary, without
/// replacing the production read loop or any hashing.
enum FixtureRead {
    static var mode = ""
    static var calls = 0
    static func read(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
        if mode.isEmpty { return pread(fd, bytes, count, offset) }
        calls += 1
        if mode == "short" {
            if calls == 1 { errno = EINTR; return -1 }
            return pread(fd, bytes, min(count, 8191), offset)
        }
        if mode == "eof" { return 0 }
        errno = EIO
        return -1
    }
}

@MainActor private func verificationChecks(_ root: URL) throws {
    let file = root.appendingPathComponent("private-fixture-file")
    func digest(_ data: Data) -> Data {
#if os(Linux)
        var bytes = [UInt8](repeating: 0, count: 20)
        _ = data.withUnsafeBytes { CC_SHA1($0.baseAddress, CC_LONG(data.count), &bytes) }
        return Data(bytes)
#else
        return Data(Insecure.SHA1.hash(data: data))
#endif
    }
    let zero = Data(repeating:0, count:20)
    func verify(_ size: Int, _ chunks: [DepotManifest.ChunkEntry], _ hash: Data?, fault: String? = nil) throws {
        let request = DepotDownloader.Verification(depot: 91, file: 73, size: UInt64(size),
                                                   indices: chunks.indices.map { 12 + $0 })
        do {
            _ = try DepotDownloader.checkFile(file.path, chunks: chunks, whole: hash, verification: request)
            require(fault == nil, "149 local check accepted valid content")
        } catch {
            guard let fault else { throw error }
            let event = loggedEvents.last ?? ""
            require(event.contains("depot=91 file=73") && event.contains("failure=" + fault) &&
                    !event.contains("private-fixture-file"), "149 precise local error \(fault), no file name")
        }
    }
    try verify(0, [], zero, fault:"io-open")
    try Data().write(to:file)
    try verify(0, [], zero)
    try verify(0, [], digest(Data()))
    try verify(0, [], Data(repeating: 1, count:20), fault:"file-sha1")
    try verify(2, [], zero, fault:"size")
    var input = Data()
    var chunks: [DepotManifest.ChunkEntry] = []
    for i in 0..<5 {
        let data = Data(repeating:UInt8(40 + i), count: 4_500_001)
        chunks.append(.init(sha:digest(data),crc:1,offset:UInt64(input.count),compressedSize:64,uncompressedSize:UInt32(data.count)))
        input.append(data)
    }
    let sha = digest(input)
    try input.write(to:file)
    defer { FixtureRead.mode = "" }
    FixtureRead.mode = "short"
    try verify(input.count, chunks, sha)
    require(FixtureRead.calls > 1000, "149 unaligned 16 MiB buffer crossing and injected EINTR and partial reads")
    FixtureRead.mode = "eof"
    try verify(input.count, chunks, sha, fault:"io-short")
    FixtureRead.mode = "fail"
    try verify(input.count, chunks, sha, fault:"io-read")
    FixtureRead.mode = ""
    try verify(input.count, chunks, zero, fault:"file-sha1")
    try verify(input.count, Array(chunks.reversed()), sha, fault:"layout")
    input[16_777_217] ^= 1
    try input.write(to:file)
    try verify(input.count, chunks, sha, fault:"chunk-sha1")
    require(loggedEvents.last?.contains("chunk=15") == true, "149 original chunk index survives sorting")
}

@MainActor private func resumeChecks(_ game: SteamAppInfo, _ session: ScriptedSession, _ d: DepotDownloader,
                                     _ root: URL, _ bytes: Data) async throws {
    typealias N = FixtureNetwork
    var selected = game
    selected.depots = [.init(depotID:6, manifests:["public":6])]
    let fm = FileManager.default
    let journal = root.appendingPathComponent("downloading/730")
    let staged = journal.appendingPathComponent("depot_6_6.parts/0")
    let record = root.appendingPathComponent("appmanifest_730.acf")
    let installed = root.appendingPathComponent("common/Fixture/speed.bin")
    try fm.createDirectory(at:staged.deletingLastPathComponent(),withIntermediateDirectories:true)
    try bytes.write(to:staged)
    try Data("0\n1\n2\nbad\n".utf8).write(to:journal.appendingPathComponent("depot_6_6.verified.journal"))
    let cm = session.cmCalls.count, grants = session.authRequests.count
    N.reset()
    do {
        _ = try await d.install(selected,steamApps:root) { p in
            if p.phase == .finishing {
                var damaged = bytes
                damaged[7 * 4096] ^= 1
                try! damaged.write(to:staged)
            }
        }
        require(false, "post-transfer corruption must not commit")
    } catch SteamError.checksumMismatch {
        require(loggedEvents.suffix(4).contains { $0.contains("depot=6 file=0 chunk=7 failure=chunk-sha1") } &&
                !fm.fileExists(atPath:record.path) && fm.fileExists(atPath:staged.path) &&
                N.cells.isEmpty && session.cmCalls.count == cm && session.authRequests.count == grants &&
                N.chunks.isEmpty && N.manifests.isEmpty, "149 log132 final fault isolated to chunk 7, no publication, 148 parts preserved")
    }
    N.reset()
    var result = SteamDownloadProgress()
    _ = try await d.install(selected,steamApps:root) { result = $0 }
    require(N.chunks.count == 1 && N.manifests.isEmpty && result.reusedBytes > 0 &&
            (try? Data(contentsOf:installed)) == bytes && fm.fileExists(atPath:record.path),
            "149 log132 exactly one damaged staged chunk refetched, valid file committed")
    N.reset()
    let cmAfter = session.cmCalls.count
    try fm.createDirectory(at:staged.deletingLastPathComponent(),withIntermediateDirectories:true)
    try bytes.write(to:staged)
    _ = try await d.install(selected,steamApps:root) { result = $0 }
    require(N.chunks.isEmpty && N.manifests.isEmpty && session.cmCalls.count == cmAfter && N.cells.isEmpty &&
            result.reusedBytes == result.totalBytes, "149 complete 148 parts reverified with zero directory and content requests")
}
#endif

@MainActor func cdnChecks(_ fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let root = URL(fileURLWithPath: fx["tmp"] as! String)
    #if os(Linux) && !REFERENCE
    let fixtureURL = URL(string: "https://dl.steam.clngaa.com/depot/1/manifest/1/5")!
    require(!SteamRegionalCDN.direct(fixtureURL), "unknown proxy policy refuses direct requests")
    RegionalProtocol.setFixturePolicy(direct: true)
    defer { RegionalProtocol.setFixturePolicy(direct: false) }
    require(SteamRegionalCDN.direct(fixtureURL) &&
            !SteamRegionalCDN.direct(URL(string: "https://invalid.example/depot/1")!),
            "fixture transport allows only configured regional origins")
    #endif
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #if BUILD149
    try verificationChecks(root)
    #endif
    #if canImport(Darwin)
    let sparse = root.appendingPathComponent("early-stop.bin")
    let unit = 1 << 20
    let chunkData = Data(repeating: 23, count: unit)
    try chunkData.write(to: sparse)
    let handle = try FileHandle(forUpdating: sparse)
    try handle.truncate(atOffset: UInt64(128 * unit))
    try handle.seek(toOffset: UInt64(91 * unit))
    try handle.write(contentsOf: chunkData)
    try handle.close()
    let chunks = (0..<128).map { index in
        DepotManifest.ChunkEntry(sha: hexData("cafb406864a516d360aa5b3c033d5f905c07619e"), crc: 1,
            offset: UInt64(index * unit), compressedSize: 64, uncompressedSize: UInt32(unit))
    }
    let matches = try DepotDownloader.checkFile(sparse.path, chunks: chunks)
    require(matches.indices.filter { matches[$0] } == [0, 91],
            "interrupted sparse resume verified noncontiguous chunks, using upstream full-file scan")
    #endif
    let cfg = MadeiraConfig.url!
    let store = SettingsFile.shared
    try FileManager.default.createDirectory(at: cfg.deletingLastPathComponent(), withIntermediateDirectories: true)
    #if BUILD146
    require(store.update("ui", [(SteamRegionSetting.modeKey,nil),(SteamRegionSetting.regionalKey,nil),(SteamRegionSetting.mainlandAllowHTTPKey,nil)]) &&
            SteamRegionSetting().strict && SteamRegionSetting().regional && SteamRegionSetting().mainlandAllowHTTP, "fresh installs use mainland mode with HTTP token enabled")
    for old in ["true", "false"] {
        require(store.update("ui", [("madeira.steam.mainlandProbe",old), ("madeira.steam.regionalPublicChunks","false")]) &&
                SteamRegionSetting().strict, "145 upgrade uses real strict downloads, probe=\(old)")
    }
    #endif
    var legacy = "[ui]\nkeep = 3\nmadeira.steam.cellID = 47\nmadeira.steam.concurrentChunks = 1\nmadeira.steam.regionalPublicChunks = true\n"
    #if !REFERENCE && !BUILD146
    require(SteamRegionSetting().regional, "default regional switch on")
    #endif
    #if BUILD146
    legacy += "madeira.steam.contentMode = ordinary\n"
    #endif
    try legacy.write(to: cfg, atomically: true, encoding: .utf8)
    require(store.values("ui")["madeira.steam.cellID"] == "47", "fixture loads old Shanghai configuration")
    let hosts = (1...7).map { "cache\($0).steamcontent.com" }
    let alt = hosts[0]
    let mixed: [[String: Any]] = [
        ["host": "proxy.steamcontent.com", "use_as_proxy": 1],
        ["host": "blocked.steamcontent.com", "allowed_app_ids": [731]],
        ["host": "lancache.steamcontent.com"],
        ["host": "http.steamcontent.com", "https_support": "unavailable"],
        ["host": "untrusted.invalid", "vhost": alt, "https_support": "Optional", "allowed_app_ids": ["730"]],
        ["host": alt], ["host": hosts[1], "https_support": "mandatory"]
    ] + hosts.dropFirst(2).map { ["host": $0] }
    require((try? DepotManifest.parse(depotID: 1, manifestGID: 1, data: Data(repeating: 0, count: 5))) == nil, "short malformed manifest fails safely")

    N.depots = fx["depots"] as! [String: [String: Any]]
    let session = ScriptedSession()
    session.authToken = "scoped"; session.requestCode = 424242
    session.keys = Dictionary(uniqueKeysWithValues: (1...6).map { (UInt32($0), hexData(fx["key"] as! String)) })
    N.account = session.steamID
    var downloader = DepotDownloader(session: session)
    var app = SteamAppInfo(appID: 730, name: "Fixture", installDir: "Fixture")
    app.depots = [1, 2, 3, 4, 5].map { .init(depotID: UInt32($0), manifests: ["public": UInt64($0)]) }
    @MainActor func run(_ name: String, _ game: SteamAppInfo) async throws -> URL {
        let dir = root.appendingPathComponent(name)
        downloader.manifestCacheFolder = dir.appendingPathComponent("cache")
        return try await downloader.install(game, steamApps: dir) { _ in }
    }
    var single = app; single.depots = [app.depots[0]]
    N.reset()
    #if REFERENCE
    let initialCell: UInt32 = 7
    #else
    let initialCell: UInt32 = 47
    require(SteamDownloadRegion.search("").count == 186 && SteamRegionSetting().regionLabel.contains("上海"), "all cells and previous setting visible")
    for (term, cell) in [("Shanghai",47), ("香港",33), ("东京",32), ("Singapore",35), ("Los Angeles",64)] {
        require(SteamDownloadRegion.search(term).map(\.id) == [UInt32(cell)] &&
                SteamDownloadRegion.search(String(cell)).count == 1, "search \(term) and CellID \(cell)")
    }
    for invalid in ["0", "01", "4294967296", "-1", "+3", "3\n", "8.8.8.8"] {
        require(!SteamRegionSetting.save(cell: invalid) && SteamRegionSetting().cell == 47, "invalid custom cell rejected")
    }
    #endif
    N.rows = N.edges.map { ["host": $0, "https_support": "unavailable"] }
    let dir = try await run("legacy", app)
    let bytes = try Data(contentsOf: dir.appendingPathComponent("overlap.bin"))
    require(N.cells == [initialCell] && N.manifests == Array(repeating: N.reserve, count: 5) &&
            !N.chunks.isEmpty && N.regional.isEmpty && Set(N.chunks) == [N.reserve], "non-free game stays on Akamai")
    require(N.peak == 1 && N.finished == [1,2,3,4,5] && bytes == hexData(fx["expected"] as! String),
            "ordered serial manifests with last mount winning")
    let codeCount = session.codeRequests.count
    N.reset(); _ = try await run("legacy", app)
    #if BUILD149
    require(N.cells.isEmpty && N.manifests.isEmpty && N.chunks.isEmpty && session.codeRequests.count == codeCount && N.received == 0,
            "149 ordinary repair checks all bytes without a content directory")
    #else
    require(N.cells == [initialCell] && N.manifests.isEmpty && N.chunks.isEmpty && session.codeRequests.count == codeCount && N.received == 0, "cache hit skips request codes and content, still checks directory once")
    #endif
    require((try? String(contentsOf: cfg, encoding: .utf8)) == legacy, "no rewrite of legacy configuration")
    #if !REFERENCE
    let lines = loggedEvents.joined(separator: "\n")
    require(N.edges.allSatisfy { lines.contains("host=\($0) reason=regional-candidate") } &&
            lines.contains("akamai-only=1") && lines.contains("login-cell=7 manual-cell=47 effective-cell=47 region=中国 - 上海") &&
            lines.contains("cache=hit") && lines.contains("manifest success") && lines.contains("chunk success") &&
            lines.contains("remote=unavailable") && lines.contains("authorization depot="), "log 119 fallback, chosen cell, cache, authorization, actual manifest and chunk hosts")
    try await regionalCases(fx, root: root, session: session, downloader: downloader, single: single,
                            mixed: mixed, alt: alt, run: run)
    #endif
    try await recoveryCases(fx, root: root, session: session, app: app, single: single, hosts: hosts,
                            mixed: mixed, alt: alt, run: run)
    N.reset()
    session.requestCode = 0
    let before = session.codeRequests.count
    _ = try await run("no-code-needed", single)
    require(session.codeRequests.count == before + 1 && N.manifests == [alt], "Steam success without a code permits older manifests")
    N.reset()
    session.codeResult = 15
    N.fail = [alt, N.reserve]
    do { _ = try await run("code-denied", single); require(false, "mock content refusal") }
    catch {
        require(N.manifests == [alt, N.reserve] && N.chunks.isEmpty && session.codeRequests.count == before + 4,
                "upstream retries missing code three times, attempts code-free manifest and honors content refusal")
    }
    session.codeResult = 1
    session.requestCode = 424242
    N.rows = [["host": alt]]
    N.reset()
    downloader = DepotDownloader(session: session)
    N.optionalOutage = true
    N.rows = mixed + N.edges.map { ["host": $0, "https_support": "unavailable"] }
    session.publicHosts = Set(N.edges)
    session.appInfo[730] = """
        "appinfo" { "common" { "name" "Fixture" "type" "Game" } "extended" { "isfreeapp" "1" }
          "depots" { "1" { "manifests" { "public" "1" } } "2" { "sharedinstall" "1" "depotfromapp" "228980" } }
        }
        """
    session.appInfo[228980] = """
        "appinfo" { "common" { "name" "Runtime" "type" "Tool" } "config" { "installdir" "Runtime" }
          "depots" { "2" { "manifests" { "public" "2" } } }
        }
        """
    let withRuntime = try await SteamLibraryFetcher(session: session).fetchInstallInfo(appID: 730)!
    let runtimeAuthStart = session.authRequests.count
    do { _ = try await run("optional-outage", withRuntime); require(false, "upstream fails on a planned runtime chunk error") } catch {}
    let runtimeAuth = session.authRequests.dropFirst(runtimeAuthStart).filter { N.edges.contains($0.host) }
    require(runtimeAuth.count == 3 && runtimeAuth.allSatisfy { $0.depot == 1 } &&
            loggedEvents.contains { $0.contains("depot=2 fallback=https reason=shared-install") } &&
            session.codeRequests.last?.app == 228980 && N.scoped, "shared runtime keeps its owner and gets no regional authorization")
    N.rows = [["host": alt]]
    session.publicHosts = []
    let optionalRoot = root.appendingPathComponent("optional-outage")
    require(!FileManager.default.fileExists(atPath: optionalRoot.appendingPathComponent("appmanifest_730.acf").path) &&
            !FileManager.default.fileExists(atPath: optionalRoot.appendingPathComponent("appmanifest_228980.acf").path),
            "a failed planned runtime chunk aborts the install before recording it")
    N.optionalOutage = false
    N.reset(); N.owner = 731; single.depots[0].fromApp = 731
    downloader = DepotDownloader(session: session)
    _ = try await run("owner", single)
    session.steamID += 1; N.account = session.steamID
    downloader = DepotDownloader(session: session) // signInChanged creates a fresh downloader
    _ = try await run("account", single)
    require(N.scoped, "new account uses a new downloader and fresh content authorization")
    downloader.contentHosts = { _ in [fx["redirect"] as! String] }
    do { _ = try await run("redirect", single); require(false, "redirect destination denied the fixture request") }
    catch { require(error as? SteamError == .contentRefused(403), "default redirect followed and destination refusal honored") }
    #if !REFERENCE
    #if PORT215
    let dual = CDNEndpoint(dualNetworkURL: URL(string: "https://cache1.steamcontent.com/chunk/secret?token=private")!)
    require(dual.fields == "origin=dual host=cache1.steamcontent.com scheme=https protocol=dual remote=hidden",
            "dual-network telemetry excludes the request path, query and remote address")
    #endif
    #if canImport(Darwin)
    let metrics = CDNRequestMetrics()
    let redirect = URL(string: fx["redirect"] as! String)!
    let (_, reply) = try await URLSession.shared.data(from: redirect, delegate: metrics)
    let measured = metrics.result(request: redirect, final: reply.url)
    require((reply as? HTTPURLResponse)?.statusCode == 302 && measured.remote == "hidden" && measured.host == "redacted" &&
            measured.scheme == "http", "production delegate blocks loopback redirect and hides peer and port")
    #endif
    let requestURL = URL(string: "https://user:secret@cache1.steamcontent.com:9876/token?auth=secret")!
    let final = URL(string: "https://other.akamaized.net/test")!
    let edge = CDNEndpoint(request: requestURL, final: final, measured: final, ip: "8.8.8.8", proto: "h2")
    require(edge.host == "other.akamaized.net" && edge.remote == "8.8.8.8" && edge.origin == alt && edge.transport == "h2" &&
            CDNEndpoint(request: requestURL, final: final, measured: requestURL, ip: "8.8.8.8").remote == "unavailable" &&
            CDNEndpoint(request: requestURL, final: final, measured: final, ip: "8.8.8.8", proxy: true).remote == "proxy", "redirect final endpoint only and proxy")
    for ip in ["127.0.0.1","192.168.1.2","10.0.0.2","172.31.0.1","100.64.0.1","100.127.255.255","169.254.1.2","::1","fc00::1","fe80::1","::ffff:10.0.0.1","8.8.8.8:80","8.8.8.8\nsecret","2001:db8::1"] {
        require(CDNEndpoint.publicIP(ip, local: nil, proxy: false) == "hidden", "nonpublic or unsafe address hidden")
    }
    require(CDNEndpoint.publicIP("2606:4700:4700::1111", local: nil, proxy: false) == "2606:4700:4700::1111" &&
            CDNEndpoint.publicIP("8.8.8.8", local: "8.8.8.8", proxy: false) == "hidden", "public IPv6 and own IP filter")
    for host in ["evil\nsecret.steamcontent.com", "x:123", "127.0.0.1", "pc.local", "secret@cache.example", "a/b.org", "x?auth=test.com", "192.168.1.2.example.com", "76561197960265729.example.com"] {
        require(CDNEndpoint.safeHost(host) == "redacted", "malicious host hidden")
    }
    final class Clock: @unchecked Sendable { var time: Double = 0 }
    let clock = Clock()
    let meter = SteamCDNLog(app: 141, clock: { clock.time })
    meter.inFlight(1)
    DispatchQueue.concurrentPerform(iterations: 100) { _ in meter.written(edge, bytes: 20, elapsedMS: 1) }
    meter.written(CDNEndpoint(request: requestURL, final: requestURL), bytes: 1000, elapsedMS: 2)
    for _ in 0..<50 { meter.failure("test") }
    clock.time = 10
    meter.sample()
    require(loggedEvents.last!.contains("bytes=3000 Bps=300 total=3000") && loggedEvents.last!.contains("other.akamaized.net=2000/200/2000") &&
            loggedEvents.last!.contains("suppressed=38"), "thread-safe two-host ten second rates and throttled failures")
    clock.time = 20
    meter.sample()
    require(loggedEvents.last!.contains("stalled=1") && loggedEvents.last!.contains("bytes=0 Bps=0 total=3000"), "zero progress while in flight")
    clock.time = 22
    meter.written(edge, bytes: 30, elapsedMS: 2)
    meter.sample(end: "complete")
    require(loggedEvents.last!.contains("bytes=30 Bps=15 total=3030") &&
            loggedEvents.filter { $0.contains("app=141 ") && $0.contains("chunk success") }.count == 2, "partial tail and bounded per endpoint detail")
    let evidence = loggedEvents.filter { $0.hasPrefix("[steam-cdn]") }.joined(separator: "\n")
    for marker in ["rate=paused", "rate=failed", "rate=complete", "chunk failed", "manifest failed", "reason=duplicate", "reason=proxy", "reason=app-restricted", "reason=no-https", "reason=lan-cache", "akamai-only=0", "verify-existing-ms="] {
        require(evidence.contains(marker), "diagnostic \(marker)")
    }
    require(!evidence.contains("secret") && !evidence.contains(":9876") && !evidence.contains("127.0.0.1") && !evidence.contains(root.path), "no raw path, port, LAN IP or URL secrets")
    #endif
    let log = loggedEvents.joined(separator: "\n")
    require(!log.contains("424242") && !log.contains("auth=") && !log.contains("fixture-") && !log.contains("://"), "logs contain no credentials, codes or URLs")
}

#if !REFERENCE
@MainActor private func regionalCases(_ fx: [String: Any], root: URL, session: ScriptedSession,
                                      downloader: DepotDownloader, single: SteamAppInfo,
                                      mixed: [[String: Any]], alt: String,
                                      run: @MainActor (String, SteamAppInfo) async throws -> URL) async throws {
    typealias N = FixtureNetwork
    let store = SettingsFile.shared
    N.reset()
    let offered = N.rows
    session.publicHosts = Set(N.edges)
    for id: UInt32 in [7, 2347770, 2347779] { session.keys[id] = session.keys[1] }
    // Public fields only. Manifests, keys, GIDs, contents and CM replies are synthetic.
    session.appInfo[730] = """
    "appinfo" {
      "appid" "730"
      "common" { "name" "Fixture" "type" "Game" }
      "extended" { "isfreeapp" "1" "listofdlc" "2279721" }
      "config" { "installdir" "Fixture" }
      "depots" {
        "branches" { "public" { "buildid" "27215354" } }
        "2347770" { "config" { "osarch" "64" } "manifests" { "public" { "gid" "2347770" } } }
        "2347779" { "dlcappid" "2279721" "manifests" { "public" { "gid" "2347779" } } }
      }
    }\0
    """
    let pics = try await SteamLibraryFetcher(session: session).fetchInstallInfo(appID: 730)!
    require(!pics.freeToDownload && pics.buildID == 27215354 && pics.installDepots().map(\.depotID) == [2347770] &&
            pics.dlcDepots(2279721).map(\.depotID) == [2347779], "PICS ownership and public build from text bytes")
    let logStart = loggedEvents.count, authStart = session.authRequests.count
    let folder = root.appendingPathComponent("log121")
    downloader.manifestCacheFolder = folder.appendingPathComponent("cache")
    let installed121 = try await downloader.install(pics, steamApps: folder, ownedDepots: { [2347779] }) { _ in }
    let details121 = loggedEvents.dropFirst(logStart).joined(separator: "\n")
    let approvals = session.authRequests.dropFirst(authStart).filter { N.edges.contains($0.host) }
    require(N.cells == [47] && N.manifests == [N.reserve, N.reserve] && Set(N.chunks) == [N.reserve] &&
            (try? Data(contentsOf: installed121.appendingPathComponent("part-2347770.bin"))) == hexData(fx["basePart"] as! String) &&
            (try? Data(contentsOf: installed121.appendingPathComponent("part-2347779.bin"))) == hexData(fx["dlcPart"] as! String),
            "log 121 both depots verified on disk, only HTTPS manifests")
    #if BUILD142
    require(!pics.isFreeApp && approvals.isEmpty && N.regional.isEmpty && N.chunks.count == 3 &&
            details121.contains("depot=2347770 fallback=https reason=not-public-game"),
            "142 extended-only missed, ordinary depot and DLC use HTTPS")
    return
    #else
    require(pics.isFreeApp && approvals.count == 3 && Set(approvals.map(\.host)) == Set(N.edges) &&
            approvals.allSatisfy { $0.app == 730 && $0.depot == 2347770 } &&
            N.regional.count == 1 && N.chunks.count == 2 &&
            details121.contains("free=free common.isfreeapp=missing extended.isfreeapp=1 common.freetodownload=missing") &&
            details121.contains("depot=2347779 fallback=https reason=dlc") &&
            details121.contains("depot=2347770 origin=") && details121.contains("approved=1"),
            "143 extended-only requests three approvals for 2347770, owned DLC 2347779 stays HTTPS")
    #endif
    #if BUILD144 || BUILD143
    try await authChecks(pics, root: root, session: session)
    #endif
    #if BUILD144
    try await directoryChecks(single, root: root, session: session)
    #endif
    func parsed(_ common: String = "", _ extended: String = "", type: String = "Game",
                id: Int = 1, restrictions: String = "") -> SteamAppInfo {
        let data = appVDF("""
            "common" { "name" "Fixture" "type" "\(type)" \(common) }
            \(extended)
            "config" { "installdir" "Fixture" }
            "depots" { "\(id)" { \(restrictions) "manifests" { "public" "\(id)" } } }
            """)
        return SteamAppInfo.parse(appID: 730, from: data)!
    }
    let ext = #""extended" { "IsFreeApp" "1" }"#
    let free = parsed(#""IsFreeApp" "1""#)
    let large = parsed("", ext, id: 6)
    #if BUILD145
    try await mainlandChecks(free, root: root, session: session)
    try await strictInstalls(free, session: session, root: root, fx: fx)
    #if BUILD148
    try await httpTokenMainlandChecks(free, session: session, root: root, fx: fx)
    #endif
    #endif
    #if !BUILD142
    let download = #""freetodownload" "1""#
    let numeric = Data(#""999" { "common" { "name" "Other" "type" "game" } "Extended" { "ISFREEAPP" "1" } }"#.utf8)
    require(SteamAppInfo.parse(appID: 999, from: numeric)?.isFreeApp == true && free.isFreeApp &&
            !free.freeToDownload && large.isFreeApp && !large.freeToDownload &&
            parsed(download).freeToDownload && !parsed(download).isFreeApp &&
            parsed(download, ext).freeMetadata.status == .free, "case variants, numeric wrapper, legacy field and consistent flags")
    for invalid: Any in [1, true, UInt32(1), NSNull(), ["nested": "1"]] {
        let input: [String: Any] = ["common": ["type": "Game", "name": "Fixture"], "extended": ["isfreeapp": invalid]]
        require(SteamAppInfo.parse(appID: 999, from: input)?.freeMetadata.status == .invalid, "no coercion of non-text flags")
    }
    let rejected: [(SteamAppInfo, String)] = [
        (parsed(), "free-missing"),
        (parsed("", #""other" { "isfreeapp" "1" }"#), "free-missing"),
        (parsed("", #""extended" { "isfreeapp" "0" }"#), "free-negative"),
        (parsed(#""isfreeapp" "0""#, ext), "free-conflict"),
        (parsed(download, #""extended" { "isfreeapp" "0" }"#), "free-conflict"),
        (parsed(#""isfreeapp" "secret""#, ext), "free-invalid"),
        (parsed("", #""extended" { "isfreeapp" "true" }"#), "free-invalid"),
        (parsed("", #""extended" { "isfreeapp" "1" "IsFreeApp" "1" }"#), "free-ambiguous"),
        (parsed("", #""extended" { "isfreeapp" "0" "isfreeapp" "1" }"#), "free-ambiguous"),
        (parsed("", ext + ext), "free-ambiguous"),
        (parsed("", ext, type: "Tool"), "app-type"),
        (parsed("", ext, restrictions: #""dlcappid" "bad""#), "ownership-ambiguous"),
        (parsed("", ext, id: 7), "custom-executable")
    ]
    for (i, pair) in rejected.enumerated() {
        N.reset()
        let mark = loggedEvents.count, auth = session.authRequests.count
        _ = try await run("reject-\(i)", pair.0)
        require(N.regional.isEmpty && N.chunks == [N.reserve, N.reserve] &&
                !session.authRequests.dropFirst(auth).contains { N.edges.contains($0.host) } &&
                loggedEvents.dropFirst(mark).contains { $0.contains("fallback=https reason=\(pair.1)") },
                "no public approval or transfer for \(pair.1)")
    }
    for legacy in [false, true] {
        N.reset()
        let game = parsed(legacy ? download : "", legacy ? "" : ext, restrictions: #""depotfromapp" "731""#)
        N.owner = legacy ? 730 : 731
        _ = try await run("borrowed-\(legacy)", game)
        require(N.regional.isEmpty && session.keyRequests.last?.app == 730 &&
                loggedEvents.contains { $0.contains("reason=borrowed-depot") } &&
                session.codeRequests.last?.app == N.owner && N.chunks.count == 2 && N.scoped,
                "borrowed depot key and manifest owner unchanged, legacy=\(legacy)")
    }
    N.owner = 730
    N.reset()
    _ = try await run("legacy-free", parsed(download))
    require(N.regional.count == 2 && N.chunks.isEmpty, "original common.freetodownload still eligible")
    let malformed = Data(#""appinfo" { "common" { "name" "Fixture" "type" "Game" } "extended" { "isfreeapp" "1" }"#.utf8)
    require(SteamAppInfo.parse(appID: 730, from: malformed)?.freeMetadata.status == .ambiguous,
            "truncated VDF cannot confirm free status")
    #endif
    N.reset()
    let start = loggedEvents.count
    let destination = try await run("shanghai", large)
    let actual = try Data(contentsOf: destination.appendingPathComponent("speed.bin"))
    let localLog = loggedEvents.dropFirst(start).joined(separator: "\n")
    require(N.cells == [47] && N.manifests == [N.reserve] && N.chunks.isEmpty && N.regional.count == 24 &&
            actual == hexData(fx["speed"] as! String), "log 120 Shanghai real install, HTTPS manifest, 24 verified public HTTP chunks")
    for host in N.edges {
        require(N.regional.filter { $0 == "http \(host)" }.count == 8 &&
                localLog.contains("chunk success origin=\(host) host=\(host) scheme=http") && localLog.contains("\(host)="),
                "successful write and bytes attributed to \(host)")
    }
    N.reset()
    N.mode = "sha"
    let hashMark = loggedEvents.count
    let repaired = try await run("hash-fallback", large)
    let shaLog = loggedEvents.dropFirst(hashMark).joined(separator: "\n")
    require(!N.regional.isEmpty && N.chunks.count == 24 && shaLog.contains("fallback=https reason=checksum") &&
            (try? Data(contentsOf: repaired.appendingPathComponent("speed.bin"))) == actual,
            "equal length, valid AES and Adler but wrong SHA-1 rejected before write and recovered via HTTPS")
    let cacheDir = root.appendingPathComponent("shanghai/cache")
    let entries = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
    let mac = entries.first { $0.pathExtension == "hmac" }!
    try FileManager.default.removeItem(at: mac)
    let speedPath = destination.appendingPathComponent("speed.bin")
    let reopen = try FileHandle(forUpdating: speedPath)
    try reopen.write(contentsOf: Data(repeating: 0, count: 4096))
    try reopen.close()
    N.reset()
    _ = try await run("shanghai", large)
    require(N.manifests == [N.reserve] && N.regional.count == 1 && N.chunks.isEmpty &&
            (try? Data(contentsOf: speedPath)) == actual, "141 untagged cache refreshed, only damaged block redownloaded")
    N.reset()
    _ = try await run("shanghai", large)
    require(N.manifests.isEmpty && N.chunks.isEmpty && N.regional.isEmpty, "tagged cache and intact progress reused")
    try Data(count: 32).write(to: mac)
    N.reset()
    _ = try await run("shanghai", large)
    require(N.manifests == [N.reserve] && N.regional.isEmpty, "tampered cache tag triggers HTTPS refresh")
    N.reset()
    N.rows = offered + mixed + [["host": N.edges[2], "https_support": "optional"]]
    _ = try await run("mixed-tls", free)
    require(N.manifests == [alt] && N.chunks.isEmpty && N.regional == Array(repeating: "https \(N.edges[2])", count: 2),
            "mixed directory prefers encrypted regional chunks and keeps normal HTTPS manifest")
    N.reset()
    N.rows = [["host": N.edges[0], "use_as_proxy": 1, "https_support": "unavailable"],
              ["host": N.edges[1], "allowed_app_ids": [731], "https_support": "unavailable"],
              ["host": N.edges[2]], ["host": "x." + N.edges[2], "https_support": "unavailable"]]
    _ = try await run("forbidden", free)
    require(N.regional.isEmpty && N.chunks.count == 2, "proxy, restrictions, unknown protocol and suffix rejected")
    N.rows = offered
    N.reset()
    var beta = free
    beta.branch = "preview"
    _ = try await run("regional-beta", beta)
    require(N.regional.isEmpty && N.chunks.count == 2 && loggedEvents.contains { $0.contains("reason=non-public-branch") },
            "no regional transfer for non-public branch")
    N.reset()
    let savedManifest = N.depots["1"]!["manifest"]!
    var wrong = hexData(savedManifest as! String)
    wrong[wrong.count - 16] ^= 1
    N.depots["1"]!["manifest"] = wrong.map { String(format: "%02x", $0) }.joined()
    _ = try await run("regional-metadata", free)
    require(N.regional.isEmpty && N.chunks.count == 2 && loggedEvents.contains { $0.contains("reason=manifest-identity") },
            "unconfirmed manifest identity stays on ordinary HTTPS")
    N.depots["1"]!["manifest"] = savedManifest
    for mode in ["disabled","token","empty","refused","duplicate","short","long","size","corrupt","302","403","503","encoding"] {
        N.reset()
        N.mode = mode
        session.publicHosts = mode == "token" ? [] : Set(N.edges)
        session.refusePublic = mode == "refused"
        session.emptyAnswer = mode == "empty"
        session.duplicateExpiry = mode == "duplicate"
        require(SteamRegionSetting.save(regional: mode != "disabled") && SteamRegionSetting().cell == 47, "independent switch")
        let mark = loggedEvents.count
        let folder = try await run("fallback-\(mode)", free)
        let details = loggedEvents.dropFirst(mark).joined(separator: "\n")
        let skipped = ["disabled","token","empty","refused","duplicate"].contains(mode)
        require(N.regional.isEmpty == skipped && N.chunks.count == 2 && Set(N.chunks) == [N.reserve] &&
                !N.edges.contains(where: { details.contains("chunk success origin=\($0)") || details.contains("\($0)=") }) &&
                (mode == "disabled" || details.contains("fallback=https")) &&
                (try? Data(contentsOf: folder.appendingPathComponent("part-1.bin"))) == hexData(fx["part"] as! String),
                "HTTPS recovery with no false regional credit \(mode)")
    }
    N.reset()
    session.publicHosts = []
    N.owner = 1
    let workshop = DepotDownloader(session: session)
    workshop.manifestCacheFolder = root.appendingPathComponent("workshop/cache")
    var changed = false
    let itemBytes = try await workshop.installWorkshopItem(appID: 1, itemID: 2, manifestGID: 1,
        into: root.appendingPathComponent("workshop/content"), journalDir: root.appendingPathComponent("workshop/journal")) { _ in
            if !changed { changed = SteamRegionSetting.save(cell: "35") }
        }
    require(changed && N.cells == [47] && itemBytes == 7000 && N.chunks.count == 2 &&
            loggedEvents.last!.contains("kind=workshop rate=complete"), "workshop retains its snapshot when the selection changes before directory lookup")
    N.owner = 730
    N.reset()
    _ = try await run("switched", single)
    require(N.cells == [35], "next game sees new Singapore setting")
    require(SteamRegionSetting.save(cell: "4294967295") && SteamRegionSetting().regionLabel.contains("自定义"), "custom UInt32 persists")
    N.reset()
    _ = try await run("custom", single)
    require(N.cells == [UInt32.max], "custom cell sent")
    require(store.update("ui", [(SteamRegionSetting.cellKey, "0007")]) && SteamRegionSetting().cell == nil, "invalid stored value defaults to automatic")
    N.reset()
    _ = try await run("invalid", single)
    require(N.cells == [7], "invalid cell follows login")
    require(SteamRegionSetting.save(cell: "") && store.values("ui")[SteamRegionSetting.cellKey] == nil &&
            store.values("ui")["keep"] == "3", "return to automatic without changing unrelated preferences")
}
#endif

@MainActor private func recoveryCases(_ fx: [String: Any], root: URL, session: ScriptedSession,
                                      app: SteamAppInfo, single: SteamAppInfo, hosts: [String],
                                      mixed: [[String: Any]], alt: String,
                                      run: @escaping @MainActor (String, SteamAppInfo) async throws -> URL) async throws {
    typealias N = FixtureNetwork
    N.reset(); N.outage = true; session.cellID = 0
    _ = try await run("directory-error", single)
    #if BUILD144
    require(N.cells == [0,0,0] && N.manifests == [N.reserve] && Set(N.chunks) == [N.reserve] &&
            loggedEvents.contains { $0.contains("attempt=3/3") && $0.contains("result=fallback reason=timeout") },
            "directory timeouts exhausted on original cell then reserve")
    #else
    require(N.cells == [0] && N.manifests == [N.reserve] && Set(N.chunks) == [N.reserve], "directory timeout uses reserve without region retries")
    #endif
    N.reset(); N.outage = false; session.cellID = 64; N.rows = mixed; N.fail = Set(hosts)
    N.manifestOnly = true
    _ = try await run("manifest-order", single)
    N.manifestOnly = false
    require(N.cells == [64] && N.manifests == Array(hosts.prefix(6)) + [N.reserve], "HTTPS filtering and order, first six then Akamai for file list")
    N.reset(); N.rows = [["host": alt]]; N.fail = [alt]
    _ = try await run("reserve", single)
    require(N.manifests == [alt, N.reserve] && Set(N.chunks).contains(N.reserve), "failed primary falls back to reserve in pool")
    N.reset(); N.fail = [alt, N.reserve]
    do { _ = try await run("outage", single); require(false, "complete outage fails") }
    catch { require(N.manifests == [alt, N.reserve] && N.chunks.isEmpty, "one bounded manifest pass without refusals") }
    var speed = app
    speed.depots = [.init(depotID: 6, manifests: ["public": 6])]
    N.reset(); N.rows = mixed
    _ = try await run("rotation", speed)
    require(N.cells == [64] && N.manifests == [alt] && N.chunkPeak == 8 && N.chunks.count == 24 &&
            hosts.prefix(6).allSatisfy { host in N.chunks.filter { $0 == host }.count == 4 },
            "24 real encrypted fixture chunks rotate equally across first six despite unequal delays and legacy concurrency 1, peak 8")
    let fair = ContentHostHealth()
    for seed in 0..<64 {
        require(fair.order(hosts, seed: seed).first == hosts[seed % hosts.count], "round robin seed \(seed)")
    }
    #if BUILD149 && PORT215
    let legacyHealth = ContentHostHealth(rotates: false)
    legacyHealth.recordFailure(alt, reason: "fixture")
    require(legacyHealth.order(hosts, seed: 0) == Array(hosts.dropFirst()) + [alt], "legacy mode demotes on one failure")
    require(ContentHostHealth.demoteAfter == 3, "215 demotes at a net penalty of three")
    for _ in 0..<2 {
        fair.recordFailure(alt, reason: "fixture")
        require(fair.order(hosts, seed: 0) == hosts, "two failures preserve rotation")
    }
    fair.recordSuccess(alt)
    fair.recordFailure(alt, reason: "fixture")
    require(fair.order(hosts, seed: 0) == hosts, "a success reduces the penalty from two to one")
    #endif
    fair.recordFailure(alt, reason: "fixture")
    require(fair.order(hosts, seed: 0) == Array(hosts.dropFirst()) + [alt], "failure demotes")
    fair.recordSuccess(alt)
    require(fair.order(hosts, seed: 0) == hosts, "success removes a penalty")
    N.reset(); N.rejectAllChunks = true
    do { _ = try await run("five", single); require(false, "all chunks fail") }
    catch { require(N.attempts.values.max() == 5 && N.attempts.values.allSatisfy { $0 <= 5 }, "five attempts per failed chunk") }
    N.rejectAllChunks = false
    for broken in [false, true] {
        N.reset(); N.peerPeak = 0; N.peerRequests = 0; N.peerBroken = broken
        N.peer = SteamPeerChunkSource(host: "127.0.0.1", port: 1, appID: 730, depots: [6], accessToken: 1)
        _ = try await run(broken ? "peer-drop" : "peer", speed)
        require(N.peerPeak == 16 && (broken ? N.chunks.count == 24 && N.peer!.failures >= 4 : N.peerRequests == 24 && N.chunks.isEmpty),
                "production LAN peak 16, integrity and HTTPS fallback, broken=\(broken)")
        N.peer = nil
    }
    #if !REFERENCE
    require(loggedEvents.filter { $0.contains("rate=complete") }.suffix(2).first?.contains(" total=0 ") == true &&
            loggedEvents.last?.contains(" total=\(N.received) ") == true, "LAN contributes zero and CDN recovery counts successful body bytes exactly once")
    #endif
    N.reset(); N.rows = [["host": alt]]; N.slow = true
    let task = Task { try await run("cancelled", app) }
    for _ in 0..<100 where N.active < 1 { try await Task.sleep(nanoseconds: 2_000_000) }
    task.cancel()
    do { _ = try await task.value; require(false, "cancelled install did not finish") }
    catch is CancellationError {
        require(N.manifests.count == 1 && N.active == 0 && N.chunks.isEmpty, "structured cancellation drains workers without scheduling more")
    }
    N.reset(); N.refuseChunk = true
    _ = try await run("refusal", single)
    require(N.chunks.count == 3, "chunk refusal retries via bounded rotation")
    N.reset(); N.pauseAfterFirst = true
    let interrupted = Task { try await run("public-pause", single) }
    for _ in 0..<300 where N.received == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
    try await Task.sleep(nanoseconds: 60_000_000)
    interrupted.cancel()
    do { _ = try await interrupted.value; require(false, "cannot complete during pause") }
    catch is CancellationError {
        require(N.received > 0 && N.chunkPeak == 2, "pause after one validated chunk")
    }
    N.reset()
    _ = try await run("public-pause", single)
    require(N.manifests.isEmpty && N.chunks.count == 1, "resume reads parsed manifest cache, transfers one remaining chunk")
    let cache = root.appendingPathComponent("public-pause/cache")
    let stored = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
    let file = stored.first { $0.pathExtension == "manifest" }!
    try Data([0,1,2]).write(to: file, options: .atomic)
    N.reset()
    _ = try await run("public-pause", single)
    require(N.manifests == [alt] && N.chunks.isEmpty, "unparseable cache is replaced over HTTPS, intact game files retained")
    let installed = try await run("public-pause", single)
    let part = installed.appendingPathComponent("part-1.bin")
    let original = try Data(contentsOf: part)
    for mode in ["missing", "truncated", "replaced", "corrupt", "unrecorded"] {
        N.reset()
        let journal = root.appendingPathComponent("public-pause/downloading/730/depot_1_1.journal")
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("0\n100000000\nbroken\n".utf8).write(to: journal)
        switch mode {
        case "missing": try FileManager.default.removeItem(at: part)
        case "truncated": try original.prefix(original.count / 2).write(to: part)
        case "replaced": try Data(repeating: 5, count: original.count).write(to: part, options: .atomic)
        case "corrupt":
            let h = try FileHandle(forUpdating: part)
            try h.write(contentsOf: Data([original[0] ^ 1]))
            try h.close()
        default: break
        }
        _ = try await run("public-pause", single)
        let repaired = try Data(contentsOf: part)
        let requests = N.chunks.count
        require(repaired == original && (mode == "unrecorded" ? requests == 0 : requests > 0),
                "\(mode) despite stale completion entries is checked against the manifest")
    }
}

#if BUILD144 || BUILD143
@MainActor private func authChecks(_ pics: SteamAppInfo, root: URL, session: ScriptedSession) async throws {
    typealias N = FixtureNetwork
    let ids: [UInt32] = [731,732,736,737,738,2347770,2347771,2347774]
    let saved = session.keys, rows = N.rows, original = session.steamID
    defer { session.keys = saved; session.scriptedAuth = nil; session.steamID = original; N.rows = rows; N.reset() }
    for id in ids { session.keys[id] = saved[1] }
    var game = pics
    game.depots = ids.map { .init(depotID: $0, manifests: ["public": UInt64($0)]) }
    var secret = ProtobufEncoder()
    secret.writeString(fieldNumber: 1, value: "?auth=never-print-me")
    secret.writeUInt32(fieldNumber: 2, value: 987654321)
    let cases: [(Int32?, Data, String)] = [
        (nil, Data([10,0]), "eresult=missing"),
        (0, Data([10,0]), "eresult=0"),
        (15, Data([10,0]), "eresult=15"),
        (1, Data(), "body=empty token=missing expiry=missing"),
        (1, Data([16,0]), "token=missing expiry=zero"),
        (1, Data([10,0,16,5]), "token=empty expiry=nonzero"),
        (1, secret.data, "token=present expiry=nonzero"),
        (1, Data([10,0,10,0]), "duplicate=1"),
        (1, Data([10,0,24,1]), "unknown=1"),
        (1, Data([10,0,16,0,16,0]), "duplicate=1"),
        (1, Data([8,0]), "parse=wrong-wire"),
        (1, Data([10,1,255]), "parse=invalid-utf8"),
        (1, Data([0]), "parse=invalid-tag"),
        (1, Data([10,4,1]), "parse=malformed"),
        (1, Data([16,128]), "parse=malformed"),
        (1, Data([10,128,0]), "proto-shape=explicit-empty exact143=0 comparison=different"),
        (1, Data([10,0,16,128,0]), "comparison=different"),
        (1, Data([16,255,255,255,255,31]), "parse=overflow"),
        (1, Data([10] + Array(repeating: 255, count: 9) + [2]), "parse=malformed"),
        (1, Data([29,1]), "parse=malformed"),
        (1, Data(repeating: 1, count: 65537), "parse=limit"),
        (1, Data([10,0,26,1,65,26,0]), "unknown=1 duplicate=1"),
        (nil, Data(), "request-error=timeout"),
        (nil, Data(), "request-error=other")
    ]
    let downloader = DepotDownloader(session: session)
    @MainActor func run(_ name: String) async throws -> [String] {
        N.reset()
        let start = loggedEvents.count, folder = root.appendingPathComponent(name)
        downloader.manifestCacheFolder = folder.appendingPathComponent("cache")
        _ = try await downloader.install(game, steamApps: folder) { _ in }
        return Array(loggedEvents.dropFirst(start))
    }
    session.scriptedAuth = { _, _ in (1, Data()) }
    let uniform = try await run("uniform125")
    require(uniform.filter { $0.contains("fallback=https reason=token-required-or-unconfirmed") }.count == 24 &&
            N.regional.isEmpty && N.cells == [47] && Set(N.chunks) == [N.reserve],
            "auth parity 125 all 24 matched replies unconfirmed and HTTPS only")
    #if BUILD144
    require(uniform.filter { $0.contains("regional-auth") && $0.contains("eresult=1 body=empty token=missing") }.count == 24,
            "all 24 matched replies carry diagnostics without TRACE")
    #endif
    session.scriptedAuth = { depot, host in
        let edge = N.edges.firstIndex(of: host)!
        let index = ids.firstIndex(of: depot)! * 3 + edge
        try await Task.sleep(nanoseconds: UInt64(3 - edge) * 2_000_000)
        if index == 22 { throw SteamError.connectionTimeout }
        if index == 23 { throw SteamError.connectionFailed("private-server-text") }
        return (cases[index].0, cases[index].1)
    }
    let mark = session.authRequests.count
    let events = try await run("log125")
    let requests = session.authRequests.dropFirst(mark).filter { N.edges.contains($0.host) }
    require(requests.count == 24 && N.regional.isEmpty && N.manifests.count == 8 && Set(N.chunks) == [N.reserve] &&
            N.cells == [47], "auth parity 125 eight depots three hosts 24 unconfirmed replies HTTPS only")
    #if BUILD144
    let lines = events.filter { $0.contains("regional-auth depot=") }
    require(lines.count == 24 && Set(lines.map { $0.split(separator: " ")[2] }).count == 1 &&
            lines.allSatisfy { $0.hasPrefix("[steam-cdn] app=730 task=") && $0.contains("approved=0 fallback=https") },
            "24 normal events in one task")
    for (i, sample) in cases.enumerated() {
        let rows = lines.filter { $0.contains("depot=\(ids[i/3]) origin=\(N.edges[i%3]) ") }
        require(rows.count == 1 && rows[0].contains(sample.2), "reverse completion case \(i) \(sample.2)")
    }
    let meter = SteamCDNLog(app: 999)
    for _ in 0..<100 { meter.detail("full") }
    for _ in 0..<101 { meter.regionalAuth(depot: 1, host: N.edges[0], fields: "bounded") }
    meter.regionalAuth(depot: 1, host: "private-server-text.invalid", fields: "private-server-text")
    require(loggedEvents.filter { $0.contains("app=999 ") && $0.contains("bounded") }.count == 96,
            "dedicated budget survives saturated details and is bounded")
    #endif
    game.depots = game.depots.filter { $0.depotID == 2347770 }
    session.scriptedAuth = { _, host in
        (1, [Data([10,0]), Data([10,0,16,0]), Data([16,0,10,0])][N.edges.firstIndex(of: host)!])
    }
    let yes = try await run("canonical")
    require(yes.filter { $0.contains("approved=1") }.count == 3 && N.regional.count == 2 && N.chunks.isEmpty,
            "auth parity 2347770 three exact encodings still approved")
    session.scriptedAuth = { _, _ in session.steamID = original + 1; return (1, Data([10,0])) }
    #if BUILD149
    let switchedStart = loggedEvents.count
    do { _ = try await run("changed-account"); require(false, "changed account must stop publication") }
    catch is CancellationError {
        require(!FileManager.default.fileExists(atPath: root.appendingPathComponent("changed-account/appmanifest_730.acf").path),
                "149 ordinary account mismatch stopped before writing install record")
    }
    let switched = Array(loggedEvents.dropFirst(switchedStart))
    #else
    let switched = try await run("changed-account")
    #endif
    require(N.regional.isEmpty && !N.chunks.isEmpty && !switched.contains { $0.contains("approved=1") },
            "auth parity 2347770 switched session invalidates approval")
    #if BUILD144
    require(switched.contains { $0.contains("account-match=0") }, "session mismatch visible")
    let output = loggedEvents.joined(separator: "\n")
    require(!["never-print-me","987654321","private-server-text",String(original),"auth=","fixture-","://"].contains(where: output.contains),
            "event and trace omit account, credential, timestamp, arbitrary text and URL")
    #endif
}
#endif

#if BUILD145
@MainActor private func mainlandChecks(_ game: SteamAppInfo, root: URL, session: ScriptedSession) async throws {
    typealias N = FixtureNetwork
    let saved = N.rows, account = session.steamID, settings = SettingsFile.shared
    let folder = root.appendingPathComponent("mainland")
    let marker = folder.appendingPathComponent("downloading/730/progress.journal")
    let cache = folder.appendingPathComponent("cache")
    let fm = FileManager.default
    try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1,2,3]).write(to: marker)
    defer {
        session.steamID = account; session.cmReply = nil; session.scriptedAuth = nil
        _ = SteamRegionSetting.save(mainlandAllowHTTP: true)
        _ = SteamRegionSetting.save(mode: .ordinary)
        N.rows = saved; N.reset()
    }
    func response(_ host: String, _ mode: String = "mandatory", cell: UInt32 = 47) -> Data {
        var e = ProtobufEncoder(), body = ProtobufEncoder()
        e.writeString(fieldNumber: 1, value: "CDN")
        e.writeUInt32(fieldNumber: 3, value: cell)
        e.writeFixed32(fieldNumber: 5, value: Float(2.5).bitPattern)
        e.writeUInt32(fieldNumber: 6, value: 3)
        e.writeString(fieldNumber: 8, value: host)
        e.writeString(fieldNumber: 9, value: host)
        e.writeString(fieldNumber: 12, value: mode)
        e.writeBytes(fieldNumber: 13, value: Data([218,5]))
        e.writeUInt32(fieldNumber: 13, value: 999)
        body.writeSubmessage(fieldNumber: 1, value: e.data + Data([16,0,56,0]))
        return body.data
    }
    let edge = N.edges[0], tls = response(edge), global = "other.steamcontent.com"
    let parsed = try SteamPipeServer.cm(tls)[0]
    let web = SteamPipeServer.web(["port":0,"load":0,"weighted_load":0,"steam_china_only":false,"allowed_app_ids":[]])
    require(parsed.sourceID == 0 && parsed.load == nil && parsed.weightedLoad == 2.5 && parsed.numEntries == 3 &&
            parsed.steamChinaOnly == false && parsed.port == nil && parsed.standardPort == 443 &&
            parsed.allowedApps == [730,999] && web.port == 0 && web.load == 0 && web.weightedLoad == 0 &&
            web.allowedApps == [] && web.sourceID == nil && web.rejection(app: 730) != nil, "typed CM and Web presence, packed and unpacked IDs, port and weight")
    require(SteamPipeServer.request(cell: 0) == Data([8,0,16,20]) &&
            (try? SteamPipeServer.cm(Data([10,2,56,2]))) == nil, "CM zero cell and malformed restrictions")
    @MainActor func run(_ label: String, _ result: String?, mode: String = "") async throws -> String {
        N.reset(); N.mode = mode
        let start = loggedEvents.count
        let downloader = DepotDownloader(session: session)
        downloader.manifestCacheFolder = result == nil ? nil : cache
        do {
            _ = try await downloader.install(game, steamApps: result == nil ? folder.appendingPathComponent(label) : folder) { _ in }
            require(result == nil, "probe never finishes an install")
        } catch let answer as DepotDownloader.MainlandProbeResult {
            require(result == answer.reason && answer.message.contains("原进度保留"), "probe \(label) \(answer.reason)")
        }
        let events = loggedEvents.dropFirst(start).joined(separator: "\n")
        if result != nil {
            require(N.manifests.allSatisfy(N.edges.contains) && N.chunks.isEmpty && !events.contains("fallback=akamai") &&
                    !events.contains("fallback=https") && !events.contains("fixture-") && !events.contains("auth=") &&
                    (try? Data(contentsOf: marker)) == Data([1,2,3]) &&
                    !fm.fileExists(atPath: folder.appendingPathComponent("common").path), "no outside content, secret or install write \(label)")
        }
        return events
    }
    let cmHost = "primary.steamcontent.com"
    N.rows = [["host": global]]
    session.cmReply = { (1,true,response(cmHost)) }
    let events = try await run("primary", nil)
    require(session.cmCalls.last == Data([8,47,16,20]) && N.cells.isEmpty && N.manifests == [cmHost] &&
            events.contains("result=skipped reason=cm-usable") && !events.contains("directory attempt="),
            "usable CM directory sends zero Web requests")
    session.cmReply = { throw CancellationError() }
    do { _ = try await run("cm-cancel", nil); require(false, "cancelled CM") }
    catch is CancellationError { require(N.cells.isEmpty && N.manifests.isEmpty, "CM cancellation never falls back to Web") }
    session.cmReply = { (1,true,response(cmHost)) }
    require(SteamRegionSetting.save(cell: ""), "automatic CM test begins")
    N.directoryStep = { (403, [:]) }
    _ = try await run("cm-only",nil)
    require(N.cells.isEmpty && session.cmCalls.last == Data([8,7,16,20]) && N.manifests == [cmHost],
            "automatic CellID and no Web when CM is usable")
    N.directoryStep = nil
    require(SteamRegionSetting.save(cell: "47"), "manual CM restored")
    for label in ["timeout","malformed","empty","missing"] {
        session.cmReply = {
            if label == "timeout" { throw SteamError.connectionTimeout }
            return (1,label != "missing",label == "malformed" ? Data([10,99]) : label == "empty" ? Data() : response(cmHost))
        }
        _ = try await run(label,nil)
        require(N.cells == [47] && N.manifests == [global], "same-cell Web recovery \(label)")
    }
    session.cmReply = { session.steamID = account + 1; return (1,true,tls) }
    do { _ = try await run("account",nil); require(false,"CM account change") }
    catch is CancellationError { require(N.manifests.isEmpty && N.cells.isEmpty,"changed account before Web or content") }
    session.steamID = account
    require(SteamRegionSetting.save(mode: .probe) && SteamRegionSetting.save(mainlandAllowHTTP: false), "enable physical-device probe entry (147 HTTPS-only mode)")
    N.rows = []
    session.cmReply = { (1,true,Data()) }
    _ = try await run("both-empty","no-route")
    N.directoryStep = { (200,[:]) }
    session.cmReply = { (1,true,Data([10,99])) }
    _ = try await run("both-malformed","no-route")
    N.directoryStep = nil
    N.rows = [["host":global]]
    session.cmReply = { (1,true,response(global,cell: 35)) }
    _ = try await run("123", "no-route")
    session.cmReply = { (1,true,Data()) }
    for restriction: [String:Any] in [["use_as_proxy":true],["proxy_request_path_template":"private-server-text"],
            ["port":8443],["allowed_app_ids":[731]],["steam_china_only":true],["allowed_app_ids":[true]],["cell_id":35]] {
        N.rows = [restriction.merging(["host":edge,"https_support":"mandatory"]) { a,_ in a }]
        _ = try await run("veto", "no-route")
        require(N.cells == [47] && N.manifests.isEmpty && N.regional.isEmpty,"Web restriction blocks fallback")
    }
    N.rows = [["host":edge,"https_support":"mandatory"], ["host":N.edges[1],"https_support":"mandatory"]]
    for denied in [response(edge, cell: 35), tls + response(edge, "unavailable")] {
        session.cmReply = { (1,true,denied) }
        let fallback = try await run("cm-veto","sample-ok")
        require(N.cells == [47] && N.manifests == [N.edges[1]] && fallback.contains("web=fallback reason=filtered"),
                "CM veto survives same-cell Web recovery")
    }
    var deny = ProtobufEncoder(), body = ProtobufEncoder()
    deny.writeString(fieldNumber: 8, value: edge)
    deny.writeString(fieldNumber: 12, value: "mandatory")
    deny.writeUInt32(fieldNumber: 13, value: 731)
    body.writeSubmessage(fieldNumber: 1, value: deny.data)
    session.cmReply = { (1,true,body.data + tls) }
    _ = try await run("cm-app-veto","sample-ok")
    require(N.cells == [47] && N.manifests == [N.edges[1]], "explicit app denial survives both duplicate and Web fallback")
    let shanghai = N.edges.reduce(Data()) { $0 + response($1,"unavailable") }
    N.rows = saved
    session.cmReply = { (1,true,shanghai) }
    session.scriptedAuth = { _,_ in (1,Data([10,1,88,16,9])) }
    let blocked = try await run("126","auth-blocked")
    require(blocked.components(separatedBy: "token=present").count == 4 && blocked.contains("fresh=no-https") &&
            N.manifests.isEmpty && N.regional.isEmpty,"126 Shanghai three HTTP-only origins requiring tokens stop before any content")
    session.scriptedAuth = nil
    _ = try await run("no-cache","no-trusted-chunk")
    N.rows = [["host":edge,"https_support":"mandatory"], ["host":global]]
    session.cmReply = { (1,true,Data()) }
    _ = try await run("web-sample","sample-ok")
    require(N.manifests == [edge] && N.regional == ["https \(edge)"],"same-region Web-only recovery never selects outside origin")
    session.cmReply = { (1,true,tls + tls) }
    let success = try await run("verified","sample-ok")
    require(N.manifests == [edge] && N.regional == ["https \(edge)"] && success.contains("fresh=verified cache=bypassed") &&
            success.contains("mainland chunk verified-written temporary=1") && !fm.fileExists(atPath:cache.path), "fresh HTTPS manifest plus verified sample with duplicates collapsed")
    for mode in ["corrupt","302","short","long","encoding"] {
        let failure = try await run(mode,"chunk-failed",mode:mode)
        require(!failure.contains("verified-written temporary") && !failure.contains("chunk success"),"no false write \(mode)")
    }
    session.cmReply = { (1,true,shanghai) }; N.rows = saved
    let bound = root.appendingPathComponent("legacy-free-cache")
    let ordinary = DepotDownloader(session:session)
    ordinary.manifestCacheFolder = cache
    _ = SteamRegionSetting.save(mode: .ordinary)
    _ = try await ordinary.install(game, steamApps: bound) { _ in }
    _ = SteamRegionSetting.save(mode: .probe)
    let cached = try await run("resume","chunk-only")
    require(N.manifests.isEmpty && N.regional.count == 1 && cached.contains("fresh=no-https cache=hit"), "bound cache proves chunk only")
    session.cmReply = { (1,true,tls) }; N.rows = []
    _ = try await run("fresh-again","sample-ok")
    require(N.manifests == [edge],"resume still tests a fresh manifest")
}
#endif

#if BUILD144
@MainActor private func directoryChecks(_ game: SteamAppInfo, root: URL, session: ScriptedSession) async throws {
    typealias N = FixtureNetwork
    let saved = N.rows, account = session.steamID
    defer { N.directoryStep = nil; session.steamID = account; N.rows = saved; N.reset() }
    N.rows = [["host": "private-server-text.invalid", "vhost": N.edges[0], "https_support": "unavailable"],
              ["host": "private-server-text.invalid"], ["host": "chosen.steamcontent.com"]]
    @MainActor func run(_ name: String) async throws -> [String] {
        let d = DepotDownloader(session: session), folder = root.appendingPathComponent("directory-" + name)
        d.manifestCacheFolder = folder.appendingPathComponent("cache")
        let start = loggedEvents.count
        _ = try await d.install(game, steamApps: folder) { _ in }
        return Array(loggedEvents.dropFirst(start))
    }
    N.reset()
    N.directoryStep = { if N.cells.count == 1 { throw URLError(.timedOut) }; return nil }
    let logs = try await run("124")
    let attempts = logs.filter { $0.contains("directory attempt=") }
    require(N.cells == [47,47] && N.manifests == ["chosen.steamcontent.com"] && attempts.count == 2 &&
            attempts[0].contains("result=retry reason=timeout") && attempts[1].contains("result=success reason=ok") &&
            attempts.allSatisfy { $0.contains("metrics=missing reused=na dns-ms=na connect-ms=na tls-ms=na first-byte-ms=na response-ms=na") } &&
            logs.contains { $0.contains("vhost=different") }, "124 timeout then same-cell success and absent metrics")
    let start = Date(timeIntervalSince1970: 1)
    require(DirectoryTimings.interval(start, start.addingTimeInterval(0.125)) == "125" &&
            DirectoryTimings.interval(start, nil) == "na" && DirectoryTimings.interval(start, .distantPast) == "na" &&
            DirectoryTimings(reused: true).fields.contains("reused=yes dns-ms=na"), "timings, reuse, reversed or missing timestamps")
    for code in [200,302,403,429,503] {
        N.reset()
        N.directoryStep = { (code, code == 503 ? ["Retry-After":"90"] : [:]) }
        let events = try await run("http\(code)")
        require(N.cells == [47] && N.manifests == [N.reserve] && events.contains { $0.contains("result=fallback") },
                "no retries for bad JSON, redirect, denial or throttling \(code)")
    }
    N.reset()
    N.directoryStep = { N.cells.count < 3 ? (502, [:]) : nil }
    _ = try await run("transient")
    require(N.cells == [47,47,47] && N.manifests == ["chosen.steamcontent.com"], "third attempt recovers from 502")
    for mode in ["switch","cancel","backoff"] {
        N.reset()
        N.directoryStep = {
            if mode == "switch" { session.steamID = 0; return nil }
            if mode == "backoff" { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 4_000_000_000)
            return nil
        }
        let task = Task { try await run(mode) }
        while N.cells.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        if mode != "switch" { try await Task.sleep(nanoseconds: 20_000_000); task.cancel() }
        do { _ = try await task.value; require(false, "cancel directory") }
        catch is CancellationError {
            require(N.cells == [47] && N.manifests.isEmpty && N.chunks.isEmpty, "directory stops without fallback \(mode)")
        }
        session.steamID = account
    }
    require(!loggedEvents.contains { $0.contains("private-server-text") }, "server body and rejected candidate hidden")
}
#endif

#if BUILD146
@MainActor private func strictInstalls(_ game: SteamAppInfo, session: ScriptedSession, root: URL, fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let previous = N.rows, oldHosts = session.publicHosts, saved = session.keys, account = session.steamID
    let fm = FileManager.default, base = root.appendingPathComponent("strict")
    let d = DepotDownloader(session: session)
    d.manifestCacheFolder = base.appendingPathComponent("cache")
    let record = base.appendingPathComponent("appmanifest_730.acf")
    let folder = base.appendingPathComponent("common/Fixture")
    let part = folder.appendingPathComponent("part-1.bin")
    let speed = folder.appendingPathComponent("speed.bin")
    let initial = loggedEvents.count
    N.strictAudit = true; N.forbidden = 0; N.peerRequests = 0
    N.peer = SteamPeerChunkSource(host: "127.0.0.1", port: 1, appID: 730, depots: [1,6], accessToken: 1)
    d.contentHosts = { _ in N.forbidden += 1; return ["https://" + N.reserve] }
    defer {
        _ = SteamRegionSetting.save(mainlandAllowHTTP: true)
        _ = SteamRegionSetting.save(mode: .ordinary)
        session.keys = saved; session.publicHosts = oldHosts; session.steamID = account
        session.scriptedAuth = nil; session.cmReply = nil
        N.peer = nil; N.strictAudit = false; N.owner = 730; N.rows = previous; N.reset()
    }
    require(SteamRegionSetting.save(mode: .mainland) && SteamRegionSetting.save(mainlandAllowHTTP: false) &&
            SteamRegionSetting().strict && !SteamRegionSetting().mainlandAllowHTTP, "strict selection persists and Build 147 toggle off works")
    do {
        _ = try await WorkshopDirect.downloadFile(SteamWorkshopItem(id: 1, fileURL:"https://cloud.steamusercontent.com/file"), into: base)
        require(false, "direct workshop transfer should pause")
    } catch let stop as DepotDownloader.MainlandPause {
        require(stop.reason == "direct-file" && N.forbidden == 0, "strict actual workshop direct path makes zero requests")
    }
    let tls = N.edges.map { ["host": $0, "https_support": "mandatory", "type":"CDN"] }
    let plain = N.edges.map { ["host": $0, "https_support": "unavailable", "type":"CDN"] }
    let weighted = MainlandPool([SteamPipeServer.web(["host":N.edges[0],"weighted_load":10,"num_entries_in_client_list":2]),
                                  SteamPipeServer.web(["host":N.edges[1],"weighted_load":90])])
    let order = (0..<110).compactMap { _ in weighted.select(N.edges.map { "https://" + $0 }, scope:"test", skipping:[]) }
    require(order.filter { $0.hasSuffix(N.edges[0]) }.count == 100 && order.count == 110, "strict load and entries weighted 10 to 1")
    session.publicHosts = []
    var full = game
    full.depots.append(.init(depotID: 6, manifests: ["public":6]))
    full.buildID = 100
    func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }
    @MainActor func blocked(_ app: SteamAppInfo, _ reason: String) async throws {
        do { _ = try await d.install(app, steamApps: base) { _ in }; require(false,"expected mainland pause \(reason)") }
        catch let stop as DepotDownloader.MainlandPause {
            require(stop.reason == reason, "mainland pause expected \(reason), received \(stop.reason)")
        }
    }
    N.reset(); N.rows = [["host":N.reserve],["host":"cache1.steamcontent.com"]]
    try await blocked(full,"no-route")
    require(N.chunks.isEmpty && N.manifests.isEmpty, "strict log 123 zero content requests")
    N.rows = plain
    session.publicHosts = Set(N.edges)
    let coldAuth = session.authRequests.count, coldCodes = session.codeRequests.count
    try await blocked(full,"manifest")
    require(N.chunks.isEmpty && N.regional.isEmpty && N.manifests.isEmpty &&
            session.authRequests.count == coldAuth && session.codeRequests.count == coldCodes,
            "cold HTTP cannot supply a manifest and asks for no grants or codes")
    session.publicHosts = []; N.rows = tls
    N.fail = [N.edges[0]]
    var final = SteamDownloadProgress()
    _ = try await d.install(full, steamApps: base) { final = $0 }
    require(N.manifests.count == 3 && N.manifests.first == N.edges[0] && !N.chunks.contains(N.edges[0]) &&
            N.chunks.count == 26 && N.chunkPeak == 8 && N.scoped && N.received == final.doneBytes &&
            final.totalBytes == final.doneBytes && final.phase == .finishing &&
            bytes(record) != nil && bytes(part)?.count == 3000 && bytes(speed) == hexData(fx["strictSpeed"] as! String),
            "strict cold install two depots, 26 chunks, peak 8, weighted failover, exact payload and completion")
    var prior = bytes(record)
    let priorSpeed = bytes(speed), priorPart = bytes(part)
    require(loggedEvents.last?.contains(" total=\(N.received) ") == true, "strict useful bytes match verified writes")
    N.reset()
    #if BUILD149
    try await resumeChecks(game, session, d, root.appendingPathComponent("log132"), priorSpeed!)
    #endif
    let repairAuth = session.authRequests.count
    let repairCM = session.cmCalls.count
    _ = try await d.install(full, steamApps: base) { final = $0 }
    require(N.chunks.isEmpty && N.manifests.isEmpty && final.reusedBytes == final.totalBytes &&
            N.cells.isEmpty && session.cmCalls.count == repairCM && session.authRequests.count == repairAuth,
            "149 strict repair cache and disk reuse without any grants, CM directory or Web")
    try Data([0]).write(to: part)
    N.reset(); N.rows = plain; session.publicHosts = Set(N.edges)
    _ = try await d.install(full, steamApps: base) { _ in }
    require(N.regional.count == 1 && N.manifests.isEmpty && N.chunks.isEmpty && bytes(part) == priorPart &&
            session.authRequests.count == repairAuth + 1, "strict explicit empty HTTP repair from HMAC cache, one grant")
    let journal = base.appendingPathComponent("downloading/730/progress.journal")
    try fm.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1,2,3]).write(to: journal)
    var protected = ProtobufEncoder()
    protected.writeString(fieldNumber: 1, value: "private-128")
    protected.writeUInt32(fieldNumber: 2, value: UInt32.max)
    N.reset()
    var loggedGame = game
    session.keys[731] = session.keys[1]
    loggedGame.depots = [.init(depotID:731, manifests:["public":731])]
    session.publicHosts = []; N.rows = tls
    let logBase = root.appendingPathComponent("log127")
    _ = try await d.install(loggedGame, steamApps: logBase) { _ in }
    session.scriptedAuth = { _,_ in (1, protected.data) }
    N.reset(); N.rows = plain
    let shanghai = N.edges.reduce(Data()) { data, host in
        var row = ProtobufEncoder(), reply = ProtobufEncoder()
        row.writeString(fieldNumber:1,value:"CDN")
        row.writeString(fieldNumber:8,value:host)
        row.writeString(fieldNumber:9,value:host)
        row.writeString(fieldNumber:12,value:"unavailable")
        reply.writeSubmessage(fieldNumber:1,value:row.data)
        return data + reply.data
    }
    session.cmReply = { (1,true,shanghai) }
    let replay128 = root.appendingPathComponent("resume-128")
    let journal128 = replay128.appendingPathComponent("downloading/730/progress.journal")
    try fm.createDirectory(at: journal128.deletingLastPathComponent(), withIntermediateDirectories:true)
    try Data([4,5,6]).write(to:journal128)
    let before = session.authRequests.count
    let logs128 = loggedEvents.count
    try await blockedAt(d, loggedGame, replay128,"http-auth")
    require(session.authRequests.count == before+3 && N.regional.isEmpty && N.manifests.isEmpty && N.chunks.isEmpty &&
            loggedEvents.dropFirst(logs128).contains { $0.contains("depot=731 cache=hit https=0 auth-policy=on-demand") } &&
            loggedEvents.dropFirst(logs128).filter { $0.contains("token=present expiry=nonzero") }.count == 3 &&
            bytes(speed) == priorSpeed && bytes(journal128) == Data([4,5,6]), "strict logs 127 and 128 three token-required HTTP hosts zero content, progress preserved")
    let replayStart = session.authRequests.count
    for id: UInt32 in [731,732,736,737,738,2347770,2347771,2347774] {
        session.keys[id] = session.keys[1]
        loggedGame.depots = [.init(depotID:id, manifests:["public":UInt64(id)])]
        try await blocked(loggedGame, id == 731 ? "http-auth" : "manifest")
    }
    require(session.authRequests.count == replayStart + 3 && N.chunks.isEmpty && N.manifests.isEmpty && N.regional.isEmpty,
            "strict 126 replay eight independent depot starts, seven cache misses skip authorization, zero content")
    session.cmReply = nil
    session.scriptedAuth = nil
    loggedGame.depots = [.init(depotID:731, manifests:["public":731])]
    N.reset(); N.rows = [plain[0],tls[1]]
    let resumed128 = session.authRequests.count
    _ = try await d.install(loggedGame, steamApps: replay128) { _ in }
    require(N.manifests.isEmpty && N.regional.isEmpty && N.chunks == [N.edges[1],N.edges[1]] &&
            session.authRequests.count == resumed128 + 1 && bytes(journal128) == Data([4,5,6]) &&
            bytes(replay128.appendingPathComponent("common/Fixture/part-731.bin"))?.count == 3000,
            "strict 128 resume prefers protected mainland HTTPS alternative, zero HTTP and no lost journal")
    session.scriptedAuth = nil
    N.reset(); N.rows = tls
    let tags = try fm.contentsOfDirectory(at: d.manifestCacheFolder!, includingPropertiesForKeys:nil)
    for tag in tags where tag.lastPathComponent.hasPrefix("1_") && tag.pathExtension == "hmac" { try Data([2]).write(to:tag) }
    _ = try await d.install(full, steamApps: base) { _ in }
    require(N.manifests.count == 1 && N.chunks.isEmpty, "strict corrupt cache refreshes only over mainland HTTPS")
    prior = bytes(record)
    var update = full
    update.buildID = 101
    update.depots.append(.init(depotID:3, manifests:["public":3]))
    N.reset(); N.rejectAllChunks = true
    try await blocked(update,"http-503")
    N.rejectAllChunks = false
    require(bytes(speed) == priorSpeed && bytes(record) == prior && bytes(journal) == Data([1,2,3]) &&
            N.chunks.count <= 24 && !fm.fileExists(atPath:folder.appendingPathComponent("part-3.bin").path),
            "strict bounded outage preserves installed bytes, record and unrelated progress")
    N.reset()
    _ = try await d.install(update, steamApps: base) { _ in }
    require(N.chunks.count == 2 && bytes(folder.appendingPathComponent("part-3.bin"))?.count == 3000 &&
            (try? String(contentsOf:record))?.contains("\"buildid\"\t\t\"101\"") == true, "strict update writes changed files and new record")
    try await strictChanges(game, session: session, root: root, d: d, full: full, tls: tls, plain: plain,
                            account: account, priorPart: priorPart, initial: initial, blocked: blocked)
}
#endif

#if BUILD146
@MainActor private func strictChanges(_ game: SteamAppInfo, session: ScriptedSession, root: URL, d: DepotDownloader,
                                      full: SteamAppInfo, tls: [[String: String]], plain: [[String: String]],
                                      account: UInt64, priorPart: Data?, initial: Int,
                                      blocked: @MainActor (SteamAppInfo, String) async throws -> Void) async throws {
    typealias N = FixtureNetwork
    let fm = FileManager.default
    var final = SteamDownloadProgress()
    func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }
    let resumed = root.appendingPathComponent("resume-strict")
    N.reset(); N.pauseAfterFirst = true
    let job = Task { try await d.install(full, steamApps: resumed) { _ in } }
    for _ in 0..<600 where N.received == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
    try await Task.sleep(nanoseconds: 50_000_000)
    try await blocked(full, "busy")
    job.cancel()
    do { _ = try await job.value; require(false,"strict cancellation") }
    catch is CancellationError { require(bytes(resumed.appendingPathComponent("appmanifest_730.acf")) == nil, "strict cancel leaves no record") }
    N.reset()
    _ = try await d.install(full, steamApps: resumed) { final = $0 }
    require(N.chunks.count == 25 && final.reusedBytes > 0, "strict resume rehashes partial files before skipping a chunk")
    N.reset()
    let changed = root.appendingPathComponent("switched")
    N.onChunk = { session.steamID = account + 1 }
    do { _ = try await d.install(full, steamApps: changed) { _ in }; require(false,"strict account switch") }
    catch is CancellationError { require(bytes(changed.appendingPathComponent("appmanifest_730.acf")) == nil && loggedEvents.last?.contains(" total=0 ") == true, "strict account change prevents credit and publication") }
    session.steamID = account; N.onChunk = nil
    N.reset(); N.rows = [tls[0]]
    N.refuseChunk = true
    let renewal = session.authRequests.count
    _ = try await d.install(game, steamApps: root.appendingPathComponent("renewChunk")) { _ in }
    require(session.authRequests.count == renewal + 2 && N.chunks.count == 3, "strict one chunk 403 refresh and recovery")
    N.reset(); N.mode = "refusedTLS"
    let refused = session.authRequests.count
    try await blockedAt(d, game, root.appendingPathComponent("permission"), "http-403")
    require(session.authRequests.count == refused + 2 && N.chunks.count <= 4, "strict persistent 403 bounded shared refresh")
    N.reset(); N.mode = "corruptTLS"
    try await blockedAt(d, game, root.appendingPathComponent("checksum"), "integrity")
    N.reset(); N.mode = "redirectTLS"
    try await blockedAt(d, game, root.appendingPathComponent("redirect"), "http-302")
    N.reset(); N.mode = "renewManifest"
    let cold = DepotDownloader(session:session)
    cold.manifestCacheFolder = nil
    let manifestAuth = session.authRequests.count, manifestCodes = session.codeRequests.count
    _ = try await cold.install(game, steamApps:root.appendingPathComponent("renewManifest")) { _ in }
    require(N.manifests.count == 2 && N.chunks.count == 2 && session.authRequests.count == manifestAuth + 2 &&
            session.codeRequests.count == manifestCodes + 2, "strict manifest 401 renews grant and code once, then shares grant with chunks")
    N.reset(); N.rows = tls
    session.codeResult = 15
    let refusedCode = session.codeRequests.count
    try await blockedAt(cold, game, root.appendingPathComponent("codeRefused"), "denied")
    session.codeResult = 1
    require(N.manifests.isEmpty && N.chunks.isEmpty && session.codeRequests.count == refusedCode + 1,
            "strict CM code denial makes zero content requests and stops across all hosts")
    N.reset(); N.rows = [tls[0]]
    var many = game
    many.depots = [.init(depotID:6, manifests:["public":6])]
    var calls = 0
    session.scriptedTLS = { depot, host in
        calls += 1
        try await Task.sleep(nanoseconds:30_000_000)
        var reply = ProtobufEncoder()
        reply.writeString(fieldNumber:1,value:"fixture-\(account)-\(host)-730-\(depot)")
        reply.writeUInt32(fieldNumber:2,value:calls == 1 ? 1 : UInt32.max)
        return (1, reply.data)
    }
    _ = try await d.install(many, steamApps:root.appendingPathComponent("expired")) { _ in }
    require(calls == 2 && N.chunks.count == 24 && N.chunkPeak == 8 && N.manifests.isEmpty,
            "strict 8 concurrent requests share expired grant replacement, 24 protected chunks")
    N.reset()
    for (result,reason,count) in [(Int32(15),"denied",1),(10,"network",2),(1,"unconfirmed",1)] {
        calls = 0
        session.scriptedTLS = { _,_ in calls += 1; return (result,Data()) }
        try await blockedAt(d, many, root.appendingPathComponent("cm-\(result)"), reason)
        require(calls == count && N.chunks.isEmpty && N.manifests.isEmpty, "strict CM \(reason) bounded, no content")
    }
    calls = 0
    session.scriptedTLS = { _,_ in calls += 1; throw URLError(.timedOut) }
    try await blockedAt(d, many, root.appendingPathComponent("timeout"), "network")
    require(calls == 2 && N.chunks.isEmpty, "strict timeout retries once across all workers")
    session.scriptedTLS = { _,_ in session.steamID = account + 1; return (1,Data([10,0])) }
    do { _ = try await d.install(many, steamApps:root.appendingPathComponent("switchGrant")) { _ in }; require(false,"grant switch") }
    catch is CancellationError { require(N.chunks.isEmpty, "strict switch while granting makes zero requests") }
    session.steamID = account
    calls = 0
    session.scriptedTLS = { _,_ in calls += 1; try await Task.sleep(nanoseconds:5_000_000_000); return (1,Data([10,0])) }
    let pending = Task { try await d.install(many, steamApps:root.appendingPathComponent("cancelGrant")) { _ in } }
    for _ in 0..<500 where calls == 0 { try await Task.sleep(nanoseconds:2_000_000) }
    pending.cancel()
    do { _ = try await pending.value; require(false,"cancel during auth") }
    catch is CancellationError { require(calls == 1 && N.chunks.isEmpty, "strict cancellation stops shared CM authorization") }
    session.scriptedTLS = nil
    N.reset(); N.rows = [plain[0]]
    session.publicHosts = [N.edges[0]]
    N.mode = "403"
    try await blockedAt(d, game, root.appendingPathComponent("httpRefused"), "http-403")
    require(!N.regional.isEmpty && N.chunks.isEmpty, "strict public HTTP refusal reports actual node status")
    N.reset()
    session.scriptedAuth = { _,_ in (1, Data()) }
    try await blockedAt(d, game, root.appendingPathComponent("httpMissing"), "unconfirmed")
    session.scriptedAuth = { _,_ in (15, Data([10,0])) }
    try await blockedAt(d, game, root.appendingPathComponent("httpDenied"), "denied")
    session.scriptedAuth = nil
    require(N.regional.isEmpty && N.chunks.isEmpty && N.manifests.isEmpty, "strict missing or refused CM grants never reach HTTP")
    session.publicHosts = []
    N.reset(); N.rows = tls
    var expanded = game
    expanded.depots += [.init(depotID: 2, manifests:["public":2], isSharedInstall: true, fromApp: 228980),
                        .init(depotID: 4, dlcAppID: 800, manifests:["public":4])]
    expanded.sharedOwners = [228980:.init(name:"Runtime", installDir:"Runtime", buildID:12)]
    let extra = root.appendingPathComponent("strictExtras")
    N.runtime = true
    _ = try await d.install(expanded, steamApps: extra, ownedDepots: { [1,2,4] }) { _ in }
    N.runtime = false
    require(bytes(extra.appendingPathComponent("common/Runtime/part-2.bin"))?.count == 3000 &&
            bytes(extra.appendingPathComponent("common/Fixture/part-4.bin"))?.count == 3000 &&
            bytes(extra.appendingPathComponent("appmanifest_228980.acf")) != nil && N.scoped, "strict DLC and shared runtime use scoped HTTPS and owner record")
    N.reset(); N.owner = 1
    let workshop = root.appendingPathComponent("strictWorkshop")
    do {
        _ = try await d.installWorkshopItem(appID:1,itemID:9,manifestGID:1,into:workshop,journalDir:root.appendingPathComponent("ws-fail"),
            record: { _ in throw CocoaError(.fileWriteOutOfSpace) }) { _ in }
        require(false,"workshop record failure")
    } catch { require(bytes(workshop.appendingPathComponent("part-1.bin")) == nil, "strict workshop record failure rolls back") }
    N.reset()
    let size = try await d.installWorkshopItem(appID:1,itemID:9,manifestGID:1,into:workshop,journalDir:root.appendingPathComponent("ws-journal")) { _ in }
    require(size == 7000 && N.chunks.count == 2 && bytes(workshop.appendingPathComponent("part-1.bin")) == priorPart, "strict workshop writes verified files")
    N.reset()
    let oldCalls = session.cmCalls.count
    _ = try await d.installWorkshopItem(appID:1,itemID:9,manifestGID:1,into:workshop,journalDir:root.appendingPathComponent("ws-journal")) { _ in }
    require(oldCalls == session.cmCalls.count && N.cells.isEmpty && N.chunks.isEmpty && N.manifests.isEmpty,
            "149 complete workshop content reverified without directory queries")
    N.reset(); N.owner = 730
    let badWrite = root.appendingPathComponent("bad-write")
    N.onChunk = {
        let stage = badWrite.appendingPathComponent("downloading/730/depot_1_1.parts")
        try? fm.removeItem(at:stage)
    }
    do { _ = try await d.install(game, steamApps:badWrite) { _ in }; require(false,"strict write failure") }
    catch {
        require(loggedEvents.last?.contains(" total=0 ") == true && N.chunks.count == 2 &&
                bytes(badWrite.appendingPathComponent("appmanifest_730.acf")) == nil, "strict local write failure no credit, retry or install record")
    }
    N.onChunk = nil
    N.reset()
    let fault = root.appendingPathComponent("write-fault")
    try fm.createDirectory(at: fault.appendingPathComponent("appmanifest_730.acf"), withIntermediateDirectories:true)
    do { _ = try await d.install(game,steamApps:fault) { _ in }; require(false,"record failure") }
    catch { require(bytes(fault.appendingPathComponent("common/Fixture/part-1.bin")) == nil &&
                    DepotDownloader.hasPartialDownload(appID:730,steamApps:fault), "strict local record failure rolls back and preserves progress") }
    let events = loggedEvents.dropFirst(initial).joined(separator:"\n")
    require(N.forbidden == 0 && N.peerRequests == 0 && !events.contains("fixture-") && !events.contains("424242") &&
            !events.contains("private-128") && !events.contains("fallback=akamai"), "strict network boundary forbidden=0 LAN=0, no credentials or request codes")
}
@MainActor private func blockedAt(_ d: DepotDownloader, _ game: SteamAppInfo, _ root: URL, _ reason: String) async throws {
    do { _ = try await d.install(game, steamApps:root) { _ in }; require(false,"expected \(reason)") }
    catch let stop as DepotDownloader.MainlandPause { require(stop.reason == reason,"strict \(reason) got \(stop.reason)") }
}
#endif

#if BUILD148
@MainActor private func httpTokenMainlandChecks(_ game: SteamAppInfo, session: ScriptedSession, root: URL, fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let savedRows = N.rows, savedKeys = session.keys, savedPublic = session.publicHosts, account = session.steamID
    let savedCode = session.requestCode
    let fm = FileManager.default
    let base = root.appendingPathComponent("build148")
    let logStart = loggedEvents.count
    N.strictAudit = true; N.forbidden = 0; N.peerRequests = 0; N.regionalRequireToken = true
    N.peer = SteamPeerChunkSource(host: "127.0.0.1", port: 1, appID: 730, depots: [6, 731, 900], accessToken: 1)
    defer {
        _ = SteamRegionSetting.save(mode: .ordinary)
        _ = SteamRegionSetting.save(mainlandAllowHTTP: true)
        session.keys = savedKeys; session.publicHosts = savedPublic; session.steamID = account
        session.requestCode = savedCode; session.scriptedAuth = nil; session.scriptedTLS = nil; session.cmReply = nil
        N.peer = nil; N.strictAudit = false; N.regionalRequireToken = false; N.regionalHook = nil
        N.owner = 730; N.rows = savedRows; N.reset()
    }

    // 0. Direct URL query safety validation (all 3 Shanghai 47 token formats + malicious inputs)
    for valid in [
        "http://st.dl.eccdnx.com/depot/731/manifest/731/5/424242?expiration_time=1999999999&token=0d12cc042c479e3c",
        "http://dl.steam.clngaa.com/depot/738/chunk/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?t=1999999999&k=7a2b7750ebfb7140",
        "http://xz.pphimalayanrt.com/depot/2347770/manifest/2347770/5/424242?auth_key=1999999999-1203541073469650354-0-5f73ff4f"
    ] {
        require(SteamRegionalCDN.isValidQuery(URL(string: valid)!.query!), "148 valid Shanghai query accepted")
    }
    for badQuery in ["foo=1?bar=2", "foo=1#frag", "foo=1\\bar", "foo=1 bar", ""] {
        require(!SteamRegionalCDN.isValidQuery(badQuery), "148 unsafe query rejected: \(badQuery)")
    }
    for invalid in [
        "http://st.dl.eccdnx.com/depot/731/chunk/aa?foo=1?bar=2",
        "http://st.dl.eccdnx.com/depot/731/chunk/aa?foo=1#frag",
        "http://st.dl.eccdnx.com:8080/depot/731/chunk/aa?t=1",
        "http://user:pass@st.dl.eccdnx.com/depot/731/chunk/aa?t=1",
        "http://evil.example.com/depot/731/chunk/aa?t=1",
        "http://st.dl.eccdnx.com/depot/731/chunk/aa?"
    ] {
        if let url = URL(string: invalid) {
            require(!SteamRegionalCDN.direct(url), "148 unsafe HTTP URL rejected: \(invalid)")
        }
    }

    // Helper: real Shanghai 47 per-host token formats with rotatable generation counter
    var tokenGen = 1
    let futureExpiry = UInt32(Date().timeIntervalSince1970) + 7200
    func makeToken(_ host: String, _ depot: UInt32, gen: Int) -> String {
        switch host {
        case "st.dl.eccdnx.com": return "?expiration_time=\(futureExpiry)&token=SYNTH_ECC_TOK_\(depot)_\(gen)"
        case "dl.steam.clngaa.com": return "?t=\(futureExpiry)&k=SYNTH_CLN_TOK_\(depot)_\(gen)"
        case "xz.pphimalayanrt.com": return "?auth_key=\(futureExpiry)-1203541-\(depot)-SYNTH_PPH_TOK_\(gen)"
        default: return "?auth=SYNTH_OTHER_\(depot)_\(gen)"
        }
    }
    func installShanghaiCMAuth() {
        session.scriptedAuth = { depot, host in
            var p = ProtobufEncoder()
            p.writeString(fieldNumber: 1, value: makeToken(host, depot, gen: tokenGen))
            p.writeUInt32(fieldNumber: 2, value: futureExpiry)
            return (1, p.data)
        }
    }
    func expectedQuery(_ host: String, _ depot: UInt32, gen: Int) -> String {
        String(makeToken(host, depot, gen: gen).dropFirst())
    }
    let shanghaiRows: [[String: Any]] = N.edges.map { ["host": $0, "https_support": "unavailable", "type": "CDN"] }
    let shanghaiCM = N.edges.reduce(Data()) { data, host in
        var row = ProtobufEncoder(), reply = ProtobufEncoder()
        row.writeString(fieldNumber: 1, value: "CDN")
        row.writeString(fieldNumber: 8, value: host)
        row.writeString(fieldNumber: 9, value: host)
        row.writeString(fieldNumber: 12, value: "unavailable")
        reply.writeSubmessage(fieldNumber: 1, value: row.data)
        return data + reply.data
    }
    for id: UInt32 in [6, 7, 731, 900, 901, 902, 228988, 228990] {
        session.keys[id] = hexData(fx["key"] as! String)
    }

    require(SteamRegionSetting.save(mode: .mainland) && SteamRegionSetting.save(mainlandAllowHTTP: true) &&
            SteamRegionSetting().strict && SteamRegionSetting().mainlandAllowHTTP,
            "148 mainland mode + HTTP token toggle enabled")

    // 1. Cold install (no cache): paid game + custom branch + custom exec (7) + deduplicated/empty depot (900) + DLC (901) + shared runtimes (228988, 228990) + workshop (902)
    N.reset(); N.rows = shanghaiRows
    session.cmReply = {
        try await Task.sleep(nanoseconds: 328_000_000)
        return (1, true, shanghaiCM)
    }
    N.directoryStep = {
        try await Task.sleep(nanoseconds: 3_000_000_000)
        throw URLError(.timedOut)
    }
    session.publicHosts = []; session.requestCode = 989898; tokenGen = 1
    installShanghaiCMAuth()
    var seenFormats = Set<String>()
    N.regionalHook = { url, host, isManifest, p in
        let depot = UInt32(p[2])!
        precondition(url.scheme == "http")
        precondition(url.query == expectedQuery(host, depot, gen: tokenGen))
        if url.query!.hasPrefix("expiration_time=") { seenFormats.insert("eccdnx") }
        if url.query!.hasPrefix("t=") { seenFormats.insert("clngaa") }
        if url.query!.hasPrefix("auth_key=") { seenFormats.insert("pphimalayanrt") }
        if isManifest { precondition(p.count == 7 && p[6] == "989898") }
        return nil
    }
    var paidApp = SteamAppInfo(appID: 9000, name: "PaidGame", installDir: "PaidGame")
    paidApp.branch = "beta148"
    paidApp.buildID = 200
    paidApp.branches = [.init(name: "public", buildID: 199, description: "", passwordRequired: false, updated: 0),
                        .init(name: "beta148", buildID: 200, description: "Beta", passwordRequired: false, updated: 0)]
    paidApp.depots = [
        .init(depotID: 900, manifests: ["public": 899, "beta148": 900]),
        .init(depotID: 6, manifests: ["public": 6]),
        .init(depotID: 7, manifests: ["public": 7]),
        .init(depotID: 901, dlcAppID: 9901, manifests: ["public": 901]),
        .init(depotID: 228988, manifests: ["public": 228988], isSharedInstall: true, fromApp: 228980),
        .init(depotID: 228990, manifests: ["public": 228990], isSharedInstall: true, fromApp: 228980)
    ]
    paidApp.sharedOwners = [228980: .init(name: "Steamworks Common Redistributables", installDir: "Steamworks Shared", buildID: 55)]
    let coldDir = base.appendingPathComponent("cold-http")
    let d = DepotDownloader(session: session)
    d.manifestCacheFolder = coldDir.appendingPathComponent("cache")
    let began131 = SteamCDNLog.now
    _ = try await d.install(paidApp, steamApps: coldDir, ownedDepots: { [900, 6, 7, 901, 228988, 228990] }) { _ in }
    let elapsed131 = SteamCDNLog.ms(began131)
    let directory131 = loggedEvents.dropFirst(logStart).first { $0.contains("directory-ms=") } ?? ""
    require(N.cells.isEmpty && elapsed131 < 2500 && directory131.contains("status=skipped") &&
            directory131.contains("regional-candidates=3"), "149 log131 CM Shanghai 47 328ms Web=0 cold install ms=\(elapsed131)")
    print("Log131 directory: \(directory131)")
    N.directoryStep = nil
    session.cmReply = { (1,true,shanghaiCM) }
    require(N.manifests.isEmpty && N.chunks.isEmpty && N.regionalManifests.count == 6 && N.regional.count == 32 &&
            seenFormats == ["eccdnx", "clngaa", "pphimalayanrt"] &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/PaidGame/part-900.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/PaidGame/zero.txt").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/PaidGame/dup_overlap.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/PaidGame/part-7.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/PaidGame/part-901.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/Steamworks Shared/part-228988.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("common/Steamworks Shared/part-228990.bin").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("depotcache/7_7.manifest").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("appmanifest_9000.acf").path) &&
            fm.fileExists(atPath: coldDir.appendingPathComponent("appmanifest_228980.acf").path),
            "148 cold HTTP+Token install: paid game, custom branch, custom exec, dedup/empty depot, DLC, 228988/228990 runtimes, all 3 Shanghai token formats")

    // Workshop SteamPipe depot over HTTP+Token (and legacy direct-file still pauses)
    N.reset()
    let wsFolder = base.appendingPathComponent("ws-http/content")
    let wsBytes = try await d.installWorkshopItem(appID: 902, itemID: 88, manifestGID: 902, into: wsFolder,
                                                  journalDir: base.appendingPathComponent("ws-http/journal")) { _ in }
    require(N.cells.isEmpty && wsBytes == 7000 && N.regionalManifests.count == 1 && N.regional.count == 2 && N.manifests.isEmpty && N.chunks.isEmpty &&
            fm.fileExists(atPath: wsFolder.appendingPathComponent("part-902.bin").path),
            "148 workshop SteamPipe depot installs over mainland HTTP+Token")

    // 2. Log 128 replay: cached manifest + Shanghai 47 HTTP-only + non-empty token -> succeeds & commits!
    N.reset()
    var cs731 = game; cs731.depots = [.init(depotID: 731, manifests: ["public": 731])]
    let dir128 = base.appendingPathComponent("log128-succeed")
    let cache128 = dir128.appendingPathComponent("cache")
    try fm.createDirectory(at: cache128, withIntermediateDirectories: true)
    // Populate trusted HMAC manifest cache first by installing once into staging
    d.manifestCacheFolder = cache128
    _ = try await d.install(cs731, steamApps: dir128.appendingPathComponent("seed")) { _ in }
    N.reset()
    let run128Dir = dir128.appendingPathComponent("resume")
    let run128Log = loggedEvents.count
    _ = try await d.install(cs731, steamApps: run128Dir) { _ in }
    let log128Text = loggedEvents.dropFirst(run128Log).joined(separator: "\n")
    require(N.regionalManifests.isEmpty && N.regional.count == 2 && N.manifests.isEmpty && N.chunks.isEmpty &&
            log128Text.contains("depot=731 cache=hit https=0 auth-policy=on-demand fallback=none lan=off http=3 http-token=1") &&
            fm.fileExists(atPath: run128Dir.appendingPathComponent("common/Fixture/part-731.bin").path) &&
            fm.fileExists(atPath: run128Dir.appendingPathComponent("appmanifest_730.acf").path),
            "148 log 128 replay: cached manifest + 3 Shanghai HTTP nodes + non-empty token succeeds and commits")

    // 3a. Cross-GID update over HTTP+Token (reuses unchanged overlap.bin, fetches new manifest & only changed chunk)
    N.reset()
    var cs731v2 = cs731; cs731v2.buildID = 102
    cs731v2.depots = [.init(depotID: 731, manifests: ["public": 7312])]
    _ = try await d.install(cs731v2, steamApps: run128Dir) { _ in }
    require(N.regionalManifests.count == 1 && N.regional.count == 1 &&
            (try? String(contentsOf: run128Dir.appendingPathComponent("appmanifest_730.acf"), encoding: .utf8))?.contains("\"buildid\"\t\t\"102\"") == true,
            "148 cross-GID update over HTTP+Token fetches new manifest and only 1 changed chunk")

    // A version change before commit leaves old parts, not installed files.
    let partialBuild = dir128.appendingPathComponent("cross-gid-parts")
    let oldParts = partialBuild.appendingPathComponent("downloading/730/depot_731_731.parts")
    try fm.createDirectory(at: oldParts, withIntermediateDirectories: true)
    let seedFolder = dir128.appendingPathComponent("seed/common/Fixture")
    for (index, name) in ["overlap.bin","part-731.bin"].enumerated() {
        try fm.copyItem(at: seedFolder.appendingPathComponent(name), to: oldParts.appendingPathComponent(String(index)))
    }
    N.reset()
    let recoveryStart = loggedEvents.count
    _ = try await d.install(cs731v2, steamApps: partialBuild) { _ in }
    require(N.regionalManifests.isEmpty && N.regional.count == 1 &&
            loggedEvents.dropFirst(recoveryStart).contains { $0.contains("recovered-previous=1") } &&
            fm.fileExists(atPath: oldParts.appendingPathComponent("0").path) &&
            !DepotDownloader.hasPartialDownload(appID:730,steamApps:partialBuild),
            "149 changed GID reuses verified prior staged chunk, fetches only changed chunk, leaves old parts intact")

    // 3b. Pause/cancel after first chunk -> resume rehashes staged file & reuses chunks
    N.reset()
    var depot6 = game; depot6.depots = [.init(depotID: 6, manifests: ["public": 6])]
    let pauseDir = base.appendingPathComponent("pause-http")
    d.manifestCacheFolder = pauseDir.appendingPathComponent("cache")
    var servedChunks = 0
    N.regionalHook = { url, host, isManifest, p in
        let depot = UInt32(p[2])!
        precondition(url.query == expectedQuery(host, depot, gen: tokenGen))
        if !isManifest {
            servedChunks += 1
            if servedChunks > 2 { try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        return nil
    }
    let pauseTask = Task { try await d.install(depot6, steamApps: pauseDir) { _ in } }
    for _ in 0..<400 where N.regional.count < 1 { try await Task.sleep(nanoseconds: 5_000_000) }
    try await Task.sleep(nanoseconds: 60_000_000)
    pauseTask.cancel()
    do { _ = try await pauseTask.value; require(false, "148 pause task must cancel") }
    catch is CancellationError {
        require(!fm.fileExists(atPath: pauseDir.appendingPathComponent("appmanifest_730.acf").path), "148 cancelled HTTP download leaves no record")
    }
    N.reset(); N.regionalHook = nil
    var resumeProgress = SteamDownloadProgress()
    _ = try await d.install(depot6, steamApps: pauseDir) { resumeProgress = $0 }
    require(N.regionalManifests.isEmpty && N.regional.count < 24 && resumeProgress.reusedBytes > 0 &&
            (try? Data(contentsOf: pauseDir.appendingPathComponent("common/Fixture/speed.bin"))) == hexData(fx["strictSpeed"] as! String),
            "148 HTTP resume rehashes staged file, reuses downloaded chunks and completes")

    // 3c. Account switch mid-HTTP-download
    N.reset()
    let switchDir = base.appendingPathComponent("switch-http")
    d.manifestCacheFolder = switchDir.appendingPathComponent("cache")
    N.regionalHook = { _, _, isManifest, _ in
        if !isManifest { session.steamID = account + 1 }
        return nil
    }
    do { _ = try await d.install(cs731, steamApps: switchDir) { _ in }; require(false, "148 account switch must cancel") }
    catch is CancellationError {
        require(!fm.fileExists(atPath: switchDir.appendingPathComponent("appmanifest_730.acf").path), "148 account switch aborts before record")
    }
    session.steamID = account; N.regionalHook = nil

    // 4a. HTTP Manifest 401 refresh (grant + requestCode) & HTTP Chunk 403 refresh
    N.reset(); N.rows = [shanghaiRows[0]]
    session.cmReply = nil
    tokenGen = 10
    var manifestRefusedOnce = false, chunkRefusedOnce = false
    let authBefore401 = session.authRequests.count, codeBefore401 = session.codeRequests.count
    N.regionalHook = { url, host, isManifest, p in
        let depot = UInt32(p[2])!
        if isManifest && !manifestRefusedOnce {
            manifestRefusedOnce = true
            tokenGen = 11
            session.requestCode = 989899
            return .init(status: 401, headers: [:], body: Data())
        }
        if !isManifest && url.query != expectedQuery(host, depot, gen: 12) {
            chunkRefusedOnce = true
            tokenGen = 12
            return .init(status: 403, headers: [:], body: Data())
        }
        precondition(url.query == expectedQuery(host, depot, gen: tokenGen))
        return nil
    }
    let refreshDir = base.appendingPathComponent("refresh-http")
    d.manifestCacheFolder = nil
    _ = try await d.install(cs731, steamApps: refreshDir) { _ in }
    require(manifestRefusedOnce && chunkRefusedOnce &&
            session.codeRequests.count == codeBefore401 + 2 &&
            session.authRequests.count == authBefore401 + 3 &&
            fm.fileExists(atPath: refreshDir.appendingPathComponent("common/Fixture/part-731.bin").path),
            "148 HTTP manifest 401 refreshes grant+code and HTTP chunk 403 refreshes grant")
    session.requestCode = 989898

    try await failoverCases(game, session: session, base: base, d: d, cs731: cs731, depot6: depot6,
                            paidApp: paidApp, shanghaiRows: shanghaiRows, cache128: cache128, fx: fx)
    // Zero foreign, zero LAN, zero log leakage assertions across all Build 148 scenarios
    let all148Logs = loggedEvents.dropFirst(logStart).joined(separator: "\n")
    let leaked = ["SYNTH_ECC_TOK", "SYNTH_CLN_TOK", "SYNTH_PPH_TOK", "expiration_time=", "auth_key=", "989898", "989899", "424242", "evil-redirect.example", "://"]
        .filter { all148Logs.contains($0) }
    require(N.forbidden == 0 && N.peerRequests == 0 && leaked.isEmpty,
            "148 strict boundary: forbidden=\(N.forbidden) lan=\(N.peerRequests) leaked=\(leaked)")
}
#endif

#if BUILD148
@MainActor private func failoverCases(_ game: SteamAppInfo, session: ScriptedSession, base: URL,
                                      d: DepotDownloader, cs731: SteamAppInfo, depot6: SteamAppInfo,
                                      paidApp: SteamAppInfo, shanghaiRows: [[String: Any]], cache128: URL, fx: [String: Any]) async throws {
    typealias N = FixtureNetwork
    let fm = FileManager.default
    // 4b. MainlandGrants cooldown renewal unit test (30s window allows second renewal after cooldown)
    final class GrantClock: @unchecked Sendable { var now: TimeInterval = 100 }
    let grantClock = GrantClock()
    var grantCalls = 0
    let timedGrants = DepotDownloader.MainlandGrants(refreshCooldown: 30, clock: { grantClock.now }) { _ in
        grantCalls += 1
        return .init(query: "?t=1&k=gen\(grantCalls)", until: Date().addingTimeInterval(3600))
    }
    let g1 = try await timedGrants.get("http://dl.steam.clngaa.com", stage: "chunk-1")
    let g2 = try await timedGrants.get("http://dl.steam.clngaa.com", rejecting: (g1, 403), stage: "chunk-1")
    grantClock.now = 115 // inside 30s cooldown -> must circuit-break
    do {
        _ = try await timedGrants.get("http://dl.steam.clngaa.com", rejecting: (g2, 403), stage: "chunk-1")
        require(false, "148 second 403 inside cooldown should fail")
    } catch SteamError.contentHTTP(403) {
        require(grantCalls == 2, "148 403 inside 30s cooldown stops loop")
    }
    grantClock.now = 131 // past 30s cooldown -> long download renewal allowed!
    let g3 = try await timedGrants.get("http://dl.steam.clngaa.com", rejecting: (g2, 403), stage: "chunk-1")
    require(grantCalls == 3 && g3.query == "?t=1&k=gen3", "148 403 after 30s cooldown renews token for long downloads")

    // 4c. Persistent 403 bounded circuit-breaker on HTTP
    N.reset(); N.rows = [shanghaiRows[0]]
    let persistAuth = session.authRequests.count
    var persistHits = 0
    N.regionalHook = { _, _, isManifest, _ in
        if !isManifest { persistHits += 1; return .init(status: 403, headers: [:], body: Data()) }
        return nil
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("persist-403-http"), "http-403")
    require(session.authRequests.count == persistAuth + 2 && persistHits <= 4,
            "148 persistent HTTP 403 bounded shared refresh")

    // 5a. Single-node 503 failover
    N.reset(); N.rows = shanghaiRows
    let failedHost = N.edges[0]
    var seen503 = false
    N.regionalHook = { _, host, _, _ in
        if host == failedHost { seen503 = true; return .init(status: 503, headers: [:], body: Data()) }
        return nil
    }
    let failoverDir = base.appendingPathComponent("failover-503")
    _ = try await d.install(cs731, steamApps: failoverDir) { _ in }
    require(seen503 && !N.regional.contains("http \(failedHost)") &&
            fm.fileExists(atPath: failoverDir.appendingPathComponent("common/Fixture/part-731.bin").path),
            "148 single-node HTTP 503 fails over to healthy mainland nodes")

    // 5b. All 3 nodes transient 503 blip -> backoff wait -> recovers and finishes 24 chunks!
    N.reset(); N.rows = shanghaiRows
    let blipStart = SteamCDNLog.now
    var blip503Count = 0
    N.regionalHook = { _, _, isManifest, _ in
        if !isManifest && SteamCDNLog.now - blipStart < 0.8 {
            blip503Count += 1
            return .init(status: 503, headers: [:], body: Data())
        }
        return nil
    }
    let blipDir = base.appendingPathComponent("blip-503")
    _ = try await d.install(depot6, steamApps: blipDir) { _ in }
    require(blip503Count >= 3 && N.regional.count == 24 &&
            (try? Data(contentsOf: blipDir.appendingPathComponent("common/Fixture/speed.bin"))) == hexData(fx["strictSpeed"] as! String),
            "148 all-3-nodes transient 503 recovers after backoff cooldown without pausing")

    // 5c. Transfer-Encoding: chunked (no Content-Length -> expectedContentLength == -1): valid & oversized rejection
    N.reset(); N.rows = [shanghaiRows[0]]
    N.regionalHook = { _, _, isManifest, p in
        if isManifest {
            let bytes = hexData(N.depots[p[2]]!["manifest"] as! String)
            return .init(status: 200, headers: ["Transfer-Encoding": "chunked"], body: bytes)
        }
        let chunks = N.depots[p[2]]!["chunks"] as! [String: String]
        let bytes = hexData(chunks[p[4]]!)
        return .init(status: 200, headers: ["Transfer-Encoding": "chunked"], body: bytes)
    }
    let chunkedDir = base.appendingPathComponent("chunked-ok")
    _ = try await d.install(cs731, steamApps: chunkedDir) { _ in }
    require(fm.fileExists(atPath: chunkedDir.appendingPathComponent("common/Fixture/part-731.bin").path),
            "148 Transfer-Encoding chunked (expectedContentLength == -1) accepted when exact length matches")
    N.regionalHook = { _, _, isManifest, p in
        if isManifest { return nil }
        let chunks = N.depots[p[2]]!["chunks"] as! [String: String]
        let bytes = hexData(chunks[p[4]]!) + Data([0xAA])
        return .init(status: 200, headers: ["Transfer-Encoding": "chunked"], body: bytes)
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("chunked-overflow"), "integrity")

    // 6. Security & integrity: HTTP 302 redirect (token never forwarded), tampered manifest, bad encrypted filename, bad cb_disk_original, corrupt chunk
    N.reset(); N.rows = [shanghaiRows[0]]
    N.regionalHook = { _, _, _, _ in
        .init(status: 302, headers: ["Location": "https://evil-redirect.example/steal"], body: Data())
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("redirect-http-manifest"), "http-302")
    N.regionalHook = { _, _, isManifest, _ in
        if !isManifest { return .init(status: 302, headers: ["Location": "https://evil-redirect.example/steal"], body: Data()) }
        return nil
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("redirect-http-chunk"), "http-302")

    // Tampered manifest bytes -> integrity
    N.regionalHook = { _, _, isManifest, _ in
        if isManifest { return .init(status: 200, headers: ["Content-Length": "16"], body: Data(repeating: 0x55, count: 16)) }
        return nil
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("tampered-manifest"), "integrity")

    // Corrupted encrypted filename (filenames_encrypted=1, plaintext/non-AES filename) -> integrity!
    var depot900 = game; depot900.depots = [.init(depotID: 900, manifests: ["public": 900])]
    N.regionalHook = { _, _, isManifest, _ in
        if isManifest {
            let bad = hexData(N.depots["bad_filename"]!["manifest"] as! String)
            return .init(status: 200, headers: ["Content-Length": String(bad.count)], body: bad)
        }
        return nil
    }
    try await blockedAt(d, depot900, base.appendingPathComponent("bad-enc-filename"), "integrity")

    // Mismatched cb_disk_original -> integrity!
    N.regionalHook = { _, _, isManifest, _ in
        if isManifest {
            let bad = hexData(N.depots["bad_size"]!["manifest"] as! String)
            return .init(status: 200, headers: ["Content-Length": String(bad.count)], body: bad)
        }
        return nil
    }
    try await blockedAt(d, depot900, base.appendingPathComponent("bad-disk-size"), "integrity")

    // Corrupted HTTP chunk -> integrity!
    N.regionalHook = { _, _, isManifest, p in
        if !isManifest {
            let chunks = N.depots[p[2]]!["chunks"] as! [String: String]
            var bytes = hexData(chunks[p[4]]!)
            bytes[0] ^= 0xFF
            return .init(status: 200, headers: ["Content-Length": String(bytes.count)], body: bytes)
        }
        return nil
    }
    try await blockedAt(d, cs731, base.appendingPathComponent("corrupt-http-chunk"), "integrity")
    N.regionalHook = nil

    // 7. Disabling mainlandAllowHTTPToken reverts to Build 147 manifest/http-auth pause
    require(SteamRegionSetting.save(mainlandAllowHTTP: false) && !SteamRegionSetting().mainlandAllowHTTP, "148 toggle off persists")
    N.reset(); N.rows = shanghaiRows
    d.manifestCacheFolder = nil
    try await blockedAt(d, cs731, base.appendingPathComponent("toggle-off-cold"), "manifest")
    d.manifestCacheFolder = cache128
    try await blockedAt(d, cs731, base.appendingPathComponent("toggle-off-cached"), "http-auth")
    require(N.regionalManifests.isEmpty && N.regional.isEmpty, "148 toggle off sends zero HTTP manifest/chunk requests")

    // 8. Probe mode with HTTP+Token enabled: end-to-end 1 HTTP manifest + 1 HTTP chunk, temp write/readback, pauses without install record
    require(SteamRegionSetting.save(mode: .probe) && SteamRegionSetting.save(mainlandAllowHTTP: true), "148 probe mode + HTTP token on")
    N.reset(); N.rows = shanghaiRows
    let probeDir = base.appendingPathComponent("probe-http")
    let probeMarker = probeDir.appendingPathComponent("downloading/9000/progress.journal")
    try fm.createDirectory(at: probeMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([9, 8, 7]).write(to: probeMarker)
    d.manifestCacheFolder = probeDir.appendingPathComponent("cache")
    let probeLogStart = loggedEvents.count
    do {
        _ = try await d.install(paidApp, steamApps: probeDir) { _ in }
        require(false, "148 probe must pause and never return install URL")
    } catch let answer as DepotDownloader.MainlandProbeResult {
        let probeEvents = loggedEvents.dropFirst(probeLogStart).joined(separator: "\n")
        require(answer.reason == "sample-ok" &&
                N.regionalManifests.count == 1 && N.regional.count == 1 &&
                N.manifests.isEmpty && N.chunks.isEmpty &&
                probeEvents.contains("mainland chunk verified-written temporary=1") &&
                !fm.fileExists(atPath: probeDir.appendingPathComponent("common").path) &&
                !fm.fileExists(atPath: probeDir.appendingPathComponent("appmanifest_9000.acf").path) &&
                !fm.fileExists(atPath: probeDir.appendingPathComponent("cache").path) &&
                (try? Data(contentsOf: probeMarker)) == Data([9, 8, 7]),
                "148 probe mode HTTP+Token end-to-end sample-ok, no install write or cache write, progress preserved")
    }

}
#endif
