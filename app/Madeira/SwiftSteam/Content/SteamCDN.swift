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
struct SteamCDNSettings: Equatable {
    static let cellKey = "madeira.steam.cellID"
    static let chunksKey = "madeira.steam.concurrentChunks"
    static let publicKey = "madeira.steam.regionalPublicChunks"
    static let range = 1...8
    static let defaultChunks = 8
    let cell: UInt32?
    let chunks: Int
    let publicChunks: Bool
    var manifests: Int { min(4, chunks) }

    static func number(_ text: String) -> UInt32? {
        guard let n = UInt32(text), n > 0, String(n) == text else { return nil }
        return n
    }

    init(_ store: SettingsFile = .shared) {
        let ui = store.values("ui")
        publicChunks = ui[Self.publicKey].map { $0 == "true" } ?? true
        cell = ui[Self.cellKey].flatMap(Self.number)
        let value = ui[Self.chunksKey].flatMap(Self.number).map(Int.init) ?? Self.defaultChunks
        chunks = Self.range.contains(value) ? value : Self.defaultChunks
    }

    var regionLabel: String {
        guard let cell else { return "自动" }
        let name = SteamDownloadRegion.all.first { $0.id == cell }?.zh ?? "自定义"
        return "\(name) · \(cell)"
    }

    static func save(cell: String, to store: SettingsFile = .shared) -> Bool {
        guard cell.isEmpty || number(cell) != nil else { return false }
        return store.update("ui", [(cellKey, cell.isEmpty ? nil : cell)])
    }

    static func save(chunks: Int, to store: SettingsFile = .shared) -> Bool {
        guard range.contains(chunks) else { return false }
        return store.update("ui", [(chunksKey, chunks == defaultChunks ? nil : String(chunks))])
    }

    static func save(publicChunks: Bool, to store: SettingsFile = .shared) -> Bool {
        store.update("ui", [(publicKey, publicChunks ? nil : "false")])
    }
}

/// No forwarding of a request code, query or cookies, even between two trusted edges.
final class SteamCDNRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum SteamCDN {
    static let fallback = "https://steampipe.akamaized.net"
    static let regional: Set<String> = ["st.dl.eccdnx.com", "xz.pphimalayanrt.com", "dl.steam.clngaa.com"]
    static let candidateLimit = 5 // one pass per chunk, including the reserve

    static func canonical(_ raw: String) -> String? {
        guard raw.utf8.count <= 253, raw.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let host = raw.lowercased()
        if regional.contains(host) { return host }
        guard !host.contains("lancache"),
              host.hasSuffix(".steamcontent.com") || host.hasSuffix(".akamaized.net") || host.hasSuffix(".steamstatic.com") else { return nil }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { return nil }
        }
        return host
    }

    static func label(_ origin: String) -> String {
        guard let host = URL(string: origin)?.host, let clean = canonical(host) else { return "local" }
        return clean
    }

    enum Rejection: String, CaseIterable { case proxy, restricted, httpOnly, invalidProtocol, invalidHost, duplicate }

    static func rejection(_ row: [String: Any], appID: UInt32) -> Rejection? {
        if let proxy = row["use_as_proxy"], !["0", "false"].contains(String(describing: proxy).lowercased()) { return .proxy }
        if let template = row["proxy_request_path_template"], (template as? String) != "" { return .proxy }
        if let china = row["steam_china_only"], !["0", "false"].contains(String(describing: china).lowercased()) { return .restricted }
        if let restriction = row["allowed_app_ids"] {
            guard let ids = restriction as? [Any], ids.isEmpty || ids.contains(where: {
                if let id = $0 as? String { return id == String(appID) }
                guard let n = $0 as? NSNumber, String(cString: n.objCType) != "c" else { return false }
                return n.stringValue == String(appID)
            }) else { return .restricted }
        }
        if let support = row["https_support"] {
            guard let mode = (support as? String)?.lowercased() else { return .invalidProtocol }
            if mode == "unavailable" { return .httpOnly }
            if !["mandatory", "optional"].contains(mode) { return .invalidProtocol }
        }
        return nil
    }

    struct Selection {
        var hosts: [String] = []
        var publicEdges: [PublicEdge] = []
        var skipped: [Rejection: Int] = [:]
        var reserveBlocked = false
        var reasons: String {
            Rejection.allCases.map { "\($0.rawValue)=\(skipped[$0, default: 0])" }.joined(separator: " ")
        }

        var pool: [String] {
            // Keep the directory's order within each group, without losing a regional
            // edge to truncation or using up the last slot before the reserve.
            let choices = hosts.filter { $0 != fallback }
            let local = choices.filter { regional.contains(label($0)) }
            let reserve = reserveBlocked ? [] : [fallback]
            return Array((local + choices.filter { !local.contains($0) }).prefix(candidateLimit - reserve.count)) + reserve
        }
    }

    static func select(_ rows: [[String: Any]], appID: UInt32) -> Selection {
        var result = Selection()
        for row in rows {
            // Only the selected name is used for DNS, TLS, HTTP and Steam authorization.
            // Never override Host or connect to an address supplied alongside it.
            let names = [row["vhost"], row["host"]].compactMap { ($0 as? String).flatMap(canonical) }
            if let reason = rejection(row, appID: appID) {
                if reason == .httpOnly, let edge = PublicEdge(row: row, app: appID),
                   !result.publicEdges.contains(edge) { result.publicEdges.append(edge) }
                if names.contains(where: { "https://" + $0 == fallback }) { result.reserveBlocked = true }
                result.skipped[reason, default: 0] += 1
                continue
            }
            guard let host = names.first else { result.skipped[.invalidHost, default: 0] += 1; continue }
            let origin = "https://" + host
            guard !result.hosts.contains(origin) else { result.skipped[.duplicate, default: 0] += 1; continue }
            result.hosts.append(origin)
        }
        return result
    }

    /// Only directory records of this exact form can mint a public route.
    /// No caller-supplied URL, port, virtual Host, query or headers.
    struct PublicEdge: Hashable, Sendable {
        let app: UInt32
        let host: String
        var origin: String { "http://" + host }
        fileprivate init?(row: [String: Any], app: UInt32) {
            guard let host = (row["host"] as? String).flatMap(canonical), regional.contains(host),
                  (row["type"] as? String)?.lowercased() == "cdn",
                  row["port"] == nil || (row["port"] as? NSNumber)?.stringValue == "80",
                  row["vhost"] == nil || (row["vhost"] as? String) == "" ||
                     (row["vhost"] as? String)?.lowercased() == host else { return nil }
            self.app = app
            self.host = host
        }

        func request(app: UInt32, depot: UInt32, chunk: DepotManifest.ChunkEntry) throws -> URLRequest {
            guard app == self.app, depot > 0, chunk.sha.count == 20, chunk.crc != 0,
                  (32...2_097_152).contains(chunk.compressedSize), chunk.compressedSize % 16 == 0,
                  (1...1_048_576).contains(chunk.uncompressedSize),
                  let url = URL(string: "\(origin)/depot/\(depot)/chunk/\(chunk.shaHex)"),
                  url.scheme == "http", url.host == host, url.port == nil,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
                throw SteamError.invalidMessage
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            request.httpShouldHandleCookies = false
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return request
        }
    }

    struct Pool: Sendable {
        var hosts: [String] = []   // manifests and authenticated downloads, HTTPS only
        var edges: [PublicEdge] = []
        var retryCell: UInt32?
        var report: [String] = []
    }

    static func directoryURL(_ cell: UInt32) -> String {
        "https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=\(cell)&max_servers=20"
    }

    /// Share each directory request across depots but keep eligibility per owner.
    /// Only an explicitly HTTP-only region warrants the third, HTTPS-only lookup.
    static func discover(apps: Set<UInt32>, automatic: UInt32, manual: UInt32?,
                         load: (UInt32) async throws -> Data) async throws -> [UInt32: Pool] {
        let first = manual ?? automatic
        let second: UInt32 = first == automatic ? 0 : automatic
        var cells = first == second ? [first] : [first, second]
        let alternate: UInt32 = [33, 32, 35].first { !cells.contains($0) }!
        cells.append(alternate)
        var pools = Dictionary(uniqueKeysWithValues: apps.map { ($0, Pool()) })
        var blocked = Set<UInt32>()
        var regionalOnly = Set<UInt32>()
        for cell in cells {
            let pending = apps.filter { pools[$0]?.hosts.isEmpty == true && (cell != alternate || regionalOnly.contains($0)) }
            if pending.isEmpty { break }
            try Task.checkCancellation()
            let source = cell == first ? (manual == nil ? "auto" : "manual") :
                (cell == alternate ? "https-reselect" : cell == automatic ? "auto-retry" : "default-retry")
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let data = try await load(cell)
                try Task.checkCancellation()
                guard data.count <= 1_048_576, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let response = json["response"] as? [String: Any], let rows = response["servers"] as? [Any] else {
                    throw SteamError.invalidMessage
                }
                let servers = rows.prefix(20).map { $0 as? [String: Any] ?? [:] }
                for app in pending.sorted() {
                    var result = select(servers, appID: app)
                    if result.reserveBlocked { blocked.insert(app) }
                    if blocked.contains(app) { result.reserveBlocked = true }
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    let httpOnly = result.skipped[.httpOnly, default: 0]
                    SteamLog.event("[steam-cdn] directory=webapi source=\(source) cell=\(cell) app=\(app) protocol=https offered=\(servers.count) usable=\(result.hosts.count) public-candidates=\(result.publicEdges.count) \(result.reasons) ms=\(elapsed)")
                    pools[app]?.report.append("Cell \(cell) · \(elapsed) ms · HTTPS \(result.hosts.count) · 仅 HTTP \(httpOnly) · 协议无效 \(result.skipped[.invalidProtocol, default: 0])")
                    if result.hosts.isEmpty && httpOnly > 0 && cell != alternate {
                        regionalOnly.insert(app)
                        if pools[app]?.edges.isEmpty == true { pools[app]?.edges = result.publicEdges }
                    }
                    if !result.hosts.isEmpty && !result.pool.isEmpty {
                        pools[app]?.hosts = result.pool
                        pools[app]?.edges.removeAll { result.hosts.contains("https://" + $0.host) }
                        if cell != first {
                            pools[app]?.retryCell = cell
                            SteamLog.event("[steam-cdn] app=\(app) fallback=directory cell=\(cell) protocol=https reason=no-primary-https")
                        }
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                for app in pending { pools[app]?.report.append("Cell \(cell) · 目录请求失败") }
                SteamLog.event("[steam-cdn] directory=webapi source=\(source) cell=\(cell) protocol=https failed=\((error as NSError).code)")
            }
        }
        for app in apps where pools[app]?.hosts.isEmpty == true {
            if blocked.contains(app) {
                SteamLog.event("[steam-cdn] app=\(app) fallback=none reason=reserve-ineligible")
            } else {
                SteamLog.event("[steam-cdn] app=\(app) fallback=akamai protocol=https reason=no-eligible-edge")
                pools[app]?.hosts = [fallback]
            }
        }
        return pools
    }
}

/// A separate, credential-free, memory-only session. Stop at the manifest's
/// byte count, before either a long body or a decompression bomb can land.
final class PublicChunkTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = PublicChunkTransport()
    private final class Transfer {
        let url: URL
        let length: Int
        let continuation: CheckedContinuation<Data, Error>
        var bytes = Data()
        var failure: SteamError?
        init(url: URL, length: Int, continuation: CheckedContinuation<Data, Error>) {
            self.url = url; self.length = length; self.continuation = continuation
        }
    }
    private let lock = NSLock()
    private var active: [Int: Transfer] = [:]
    private var session: URLSession!

    private override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 12
        config.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func fetch(_ edge: SteamCDN.PublicEdge, app: UInt32, depot: UInt32,
               chunk: DepotManifest.ChunkEntry) async throws -> Data {
        let request = try edge.request(app: app, depot: depot, chunk: chunk)
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let transfer = Transfer(url: request.url!, length: Int(chunk.compressedSize), continuation: continuation)
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                active[task.taskIdentifier] = transfer
                task.resume()
                lock.unlock()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        var disposition: URLSession.ResponseDisposition = .cancel
        defer { lock.unlock(); completionHandler(disposition) }
        guard let transfer = active[dataTask.taskIdentifier] else { return }
        guard let http = response as? HTTPURLResponse, http.url == transfer.url else {
            transfer.failure = .invalidMessage; return
        }
        guard http.statusCode == 200 else { transfer.failure = .contentHTTP(http.statusCode); return }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity", http.expectedContentLength == transfer.length,
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            transfer.failure = .checksumMismatch; return
        }
        disposition = .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard let transfer = active[dataTask.taskIdentifier], transfer.failure == nil else { return }
        guard data.count <= transfer.length - transfer.bytes.count else {
            transfer.failure = .checksumMismatch
            dataTask.cancel()
            return
        }
        transfer.bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let transfer = active.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let transfer else { return }
        if let failure = transfer.failure { transfer.continuation.resume(throwing: failure) }
        else if let error { transfer.continuation.resume(throwing: SteamCMTransportPolicy.sanitized(error)) }
        else if transfer.bytes.count != transfer.length { transfer.continuation.resume(throwing: SteamError.checksumMismatch) }
        else { transfer.continuation.resume(returning: transfer.bytes) }
    }
}

/// An explicit, read-only test. No CM logon, keys, content path or token.
enum SteamDownloadDiagnostic {
    static func run(settings: SteamCDNSettings, automatic: UInt32,
                    send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) async throws -> [String] {
        let directory = try await SteamCDN.discover(apps: [730], automatic: automatic, manual: settings.cell) { cell in
            let url = URL(string: SteamCDN.directoryURL(cell))!
            let (data, response) = try await send(URLRequest(url: url, timeoutInterval: 5))
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200 else { throw SteamError.invalidMessage }
            return data
        }
        try Task.checkCancellation()
        guard let pool = directory[730] else { return ["目录没有返回可用线路"] }
        var result = ["下载地区 · \(settings.regionLabel)"] + pool.report
        if !pool.edges.isEmpty {
            result.append("仅 HTTP · \(pool.edges.map(\.host).joined(separator: "、"))\n" +
                          (settings.publicChunks ? "只在下载时核验公开分块资格，本次未发送明文请求。" : "已关闭国内节点兼容下载。"))
        }
        if let cell = pool.retryCell { result.append("HTTPS 回退到 Cell \(cell)") }
        if pool.hosts.isEmpty { result.append("没有符合要求的 HTTPS 节点") }
        if pool.hosts == [SteamCDN.fallback] { result.append("仅有 Akamai 备用线路") }
        let targets = Array(pool.hosts.filter { $0 != SteamCDN.fallback }.prefix(3)) + pool.hosts.filter { $0 == SteamCDN.fallback }
        let replies = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (index, origin) in targets.enumerated() {
                group.addTask {
                    try Task.checkCancellation()
                    guard let url = URL(string: origin + "/"), url.scheme == "https", url.port == nil,
                          url.host == SteamCDN.label(origin) else { throw SteamError.invalidMessage }
                    var request = URLRequest(url: url, timeoutInterval: 5)
                    request.httpMethod = "HEAD"
                    request.httpShouldHandleCookies = false
                    let start = ProcessInfo.processInfo.systemUptime
                    let label = (origin == SteamCDN.fallback ? "备用 " : "") + SteamCDN.label(origin)
                    let description: String
                    do {
                        let (_, response) = try await send(request)
                        guard response.url == url, let http = response as? HTTPURLResponse else { throw SteamError.invalidMessage }
                        let code = http.statusCode
                        switch code {
                        case 200..<300: description = "已响应 \(code)"
                        case 300..<400: description = "拒绝跳转 \(code)"
                        case 401, 403: description = "已响应，访问受限 \(code)"
                        case 404, 405: description = "已连接，根路径不支持测试 \(code)"
                        default: description = "服务器返回 \(code)"
                        }
                    } catch {
                        try Task.checkCancellation()
                        description = "连接失败 \((error as NSError).code)"
                    }
                    let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    return (index, "\(label) · \(description) · \(ms) ms")
                }
            }
            var lines: [(Int, String)] = []
            for try await reply in group { lines.append(reply) }
            return lines.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        try Task.checkCancellation()
        SteamLog.event("[steam-connectivity] completed https-tests=\(replies.count) public-candidates=\(pool.edges.count)")
        return result + replies
    }

    static func test(automatic: UInt32) async throws -> [String] {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config, delegate: SteamCDNRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await run(settings: SteamCDNSettings(), automatic: automatic) { request in
            try await session.data(for: request)
        }
    }
}
