// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
import CommonCrypto
#if canImport(CFNetwork)
import CFNetwork
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum RegionalRouteError: Error, Equatable {
    case proxyBlocked
    case redirectBlocked
    case invalidURL
}

enum SteamRegionalCDN {
    static let domains: Set<String> = ["dl.steam.clngaa.com", "st.dl.eccdnx.com", "xz.pphimalayanrt.com"]

    static func isValidQuery(_ query: String) -> Bool {
        !query.isEmpty && query.utf8.count <= 4096 &&
        query.utf8.allSatisfy { (33...126).contains($0) && $0 != 35 && $0 != 63 && $0 != 92 }
    }

    static func isValidQueryFragment(_ fragment: String) -> Bool {
        fragment.isEmpty || (fragment.hasPrefix("?") && isValidQuery(String(fragment.dropFirst())))
    }

    // Check before dispatch, including automatic proxy configuration. Do not
    // execute a PAC file or depend on post-transfer metrics for enforcement.
    static func checkDirect(_ url: URL) throws {
        guard let host = url.host, domains.contains(host), url.port == nil, url.user == nil,
              url.password == nil, url.fragment == nil,
              url.scheme == "https" || url.scheme == "http",
              url.query.map(isValidQuery) ?? true else { throw RegionalRouteError.invalidURL }
        #if canImport(CFNetwork)
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let policies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              !policies.isEmpty else { throw RegionalRouteError.proxyBlocked }
        guard policies.allSatisfy({ ($0[kCFProxyTypeKey as String] as? String) == kCFProxyTypeNone as String }) else {
            throw RegionalRouteError.proxyBlocked
        }
        #else
        throw RegionalRouteError.proxyBlocked
        #endif
    }

    static func direct(_ url: URL) -> Bool {
        (try? checkDirect(url)) != nil
    }

    static func directOnly(_ config: URLSessionConfiguration) {
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
    }

    static func makeTransportConfiguration(requestTimeout: TimeInterval, resourceTimeout: TimeInterval,
                                           maxConnections: Int) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        directOnly(config)
        config.urlCache = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpMaximumConnectionsPerHost = maxConnections
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    /// Bind the exact verified manifest payload to its depot and GID. A legacy
    /// cache entry can't authorize a regional transfer by itself.
    static func tag(_ payload: Data, depot: UInt32, gid: UInt64, key: Data) -> Data {
        var context = CCHmacContext()
        key.withUnsafeBytes { CCHmacInit(&context, CCHmacAlgorithm(kCCHmacAlgSHA256), $0.baseAddress, $0.count) }
        Data("steam-manifest-v1|\(depot)|\(gid)|".utf8).withUnsafeBytes { CCHmacUpdate(&context, $0.baseAddress, $0.count) }
        payload.withUnsafeBytes { CCHmacUpdate(&context, $0.baseAddress, $0.count) }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CCHmacFinal(&context, &digest)
        return Data(digest)
    }

    struct ManifestMetadata: Sendable {
        let depotID: UInt32
        let gid: UInt64
        let filenamesEncrypted: Bool
        let diskOriginal: UInt64?
        let diskCompressed: UInt64?
        let uniqueChunks: UInt32?
    }

    /// Check the modern 4-magic envelope and ContentManifestMetadata against PICS identity.
    static func parseMetadata(_ data: Data, depot: UInt32, gid: UInt64) throws -> ManifestMetadata? {
        func word(_ offset: Int) throws -> Int {
            guard offset + 4 <= data.count else { throw SteamError.invalidMessage }
            return data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        guard try word(0) == 0x71F617D0 else { return nil }
        let metadata = try 8 + word(4)
        guard metadata > 8, try word(metadata) == 0x1F4812BE else { return nil }
        let signature = try metadata + 8 + word(metadata + 4)
        guard try word(signature) == 0x1B81B817 else { return nil }
        let end = try signature + 8 + word(signature + 4)
        guard end > signature + 8, end + 4 == data.count, try word(end) == 0x32C415AB else { return nil }
        var decoder = ProtobufDecoder(data.subdata(in: metadata + 8..<signature))
        var owner: UInt64?, version: UInt64?, encrypted: Bool?
        var original: UInt64?, compressed: UInt64?, unique: UInt32?
        while let tag = try decoder.readTag() {
            switch tag.fieldNumber {
            case 1 where tag.wireType == .varint && owner == nil: owner = try decoder.readVarint()
            case 2 where tag.wireType == .varint && version == nil: version = try decoder.readVarint()
            case 4 where tag.wireType == .varint && encrypted == nil:
                let flag = try decoder.readVarint()
                guard flag <= 1 else { return nil }
                encrypted = flag == 1
            case 5 where tag.wireType == .varint && original == nil: original = try decoder.readVarint()
            case 6 where tag.wireType == .varint && compressed == nil: compressed = try decoder.readVarint()
            case 7 where tag.wireType == .varint && unique == nil:
                guard let count = UInt32(exactly: try decoder.readVarint()) else { return nil }
                unique = count
            case 1, 2, 4, 5, 6, 7: return nil
            default: try decoder.skip(wireType: tag.wireType)
            }
        }
        guard owner == UInt64(depot), version == gid, gid > 0 else { return nil }
        return ManifestMetadata(depotID: depot, gid: gid, filenamesEncrypted: encrypted ?? false,
                                diskOriginal: original, diskCompressed: compressed, uniqueChunks: unique)
    }

    static func matchesIdentity(_ data: Data, depot: UInt32, gid: UInt64) throws -> Bool {
        try parseMetadata(data, depot: depot, gid: gid) != nil
    }

}

/// Observes GetCDNAuthToken_Response only. Never returns data or a permission.
/// Keep this separate from the exact byte comparison in approvedOrigins.
struct RegionalAuthObservation {
    private var token = "missing"
    private var expiry = "missing"
    private var parse = "ok"
    private var duplicate = false
    private var unknown = false
    private let empty: Bool

    init(_ body: Data) {
        empty = body.isEmpty
        guard body.count <= 65536 else { parse = "limit"; return }
        var seen = Set<UInt32>()
        // Normalize a possible Data slice before using the zero-based reader.
        var decoder = ProtobufDecoder(Data(body))
        do {
            while !decoder.isAtEnd {
                let tag = try Self.varint(&decoder)
                guard tag >= 8, tag <= UInt32.max,
                      let wire = ProtoWireType(rawValue: UInt8(tag & 7)) else {
                    parse = "invalid-tag"; return
                }
                let field = UInt32(tag >> 3)
                if !seen.insert(field).inserted { duplicate = true }
                guard seen.count <= 128 else { parse = "limit"; return }
                switch (field, wire) {
                case (1, .lengthDelimited):
                    let range = try Self.bytes(&decoder)
                    guard String(bytes: decoder.data[range], encoding: .utf8) != nil else {
                        parse = "invalid-utf8"; return
                    }
                    token = range.isEmpty ? "empty" : "present"
                case (2, .varint):
                    let value = try Self.varint(&decoder)
                    guard value <= UInt32.max else { parse = "overflow"; return }
                    expiry = value == 0 ? "zero" : "nonzero"
                case (1, _), (2, _):
                    parse = "wrong-wire"; return
                default:
                    unknown = true
                    switch wire {
                    case .varint: _ = try Self.varint(&decoder)
                    case .lengthDelimited: _ = try Self.bytes(&decoder)
                    case .fixed32, .fixed64: try decoder.skip(wireType: wire)
                    }
                }
            }
        } catch { parse = "malformed" }
    }

    private static func varint(_ decoder: inout ProtobufDecoder) throws -> UInt64 {
        let start = decoder.offset
        let value = try decoder.readVarint()
        if decoder.offset - start == 10 && decoder.data[decoder.offset - 1] > 1 {
            throw SteamError.invalidMessage
        }
        return value
    }

    private static func bytes(_ decoder: inout ProtobufDecoder) throws -> Range<Int> {
        let count = try varint(&decoder)
        guard count <= UInt64(decoder.data.count - decoder.offset) else { throw SteamError.invalidMessage }
        let start = decoder.offset
        try decoder.advanceChecked(Int(count))
        return start..<decoder.offset
    }

    func fields(exact: Bool) -> String {
        let shape: String
        if parse != "ok" { shape = "unavailable" }
        else if unknown || duplicate { shape = "extra" }
        else if token == "empty" && expiry != "nonzero" { shape = "explicit-empty" }
        else { shape = "other" }
        let comparison = parse != "ok" ? "unavailable" : (shape == "explicit-empty") == exact ? "same" : "different"
        return "body=\(empty ? "empty" : "nonempty") token=\(token) expiry=\(expiry) parse=\(parse) unknown=\(unknown ? 1 : 0) duplicate=\(duplicate ? 1 : 0) proto-shape=\(shape) exact143=\(exact ? 1 : 0) comparison=\(comparison)"
    }
}

/// A separate, credential-free, memory-only session. Stop at the manifest's
/// byte count, before either a long body or a decompression bomb can land.
final class RegionalChunkTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = RegionalChunkTransport()
    private final class Transfer {
        let url: URL
        let length: Int
        let metrics = CDNRequestMetrics()
        let continuation: CheckedContinuation<(Data, CDNEndpoint), Error>
        var bytes = Data()
        var failure: Error?
        init(url: URL, length: Int, continuation: CheckedContinuation<(Data, CDNEndpoint), Error>) {
            self.url = url; self.length = length; self.continuation = continuation
        }
    }
    private let lock = NSLock()
    private var active: [Int: Transfer] = [:]
    private var session: URLSession!

    private override init() {
        super.init()
        let config = SteamRegionalCDN.makeTransportConfiguration(requestTimeout: 15, resourceTimeout: 30, maxConnections: 8)
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func fetch(origin: String, depot: UInt32, chunk: DepotManifest.ChunkEntry, query: String = "") async throws -> (Data, CDNEndpoint) {
        guard let host = URL(string: origin)?.host, SteamRegionalCDN.domains.contains(host),
              origin == "http://\(host)" || origin == "https://\(host)", depot > 0,
              SteamRegionalCDN.isValidQueryFragment(query),
              chunk.sha.count == 20, (32...8388608).contains(chunk.compressedSize),
              chunk.compressedSize % 16 == 0, (1...8388608).contains(chunk.uncompressedSize),
              let url = URL(string: "\(origin)/depot/\(depot)/chunk/\(chunk.shaHex)\(query)") else {
            throw RegionalRouteError.invalidURL
        }
        try SteamRegionalCDN.checkDirect(url)
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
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
        #if canImport(Darwin)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        var disposition: URLSession.ResponseDisposition = .cancel
        defer { lock.unlock(); completionHandler(disposition) }
        guard let transfer = active[dataTask.taskIdentifier] else { return }
        guard let http = response as? HTTPURLResponse else {
            transfer.failure = SteamError.invalidMessage; return
        }
        guard http.url == transfer.url else {
            transfer.failure = RegionalRouteError.redirectBlocked; return
        }
        guard http.statusCode == 200 else { transfer.failure = SteamError.contentHTTP(http.statusCode); return }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity",
              http.expectedContentLength == -1 || http.expectedContentLength == Int64(transfer.length),
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            transfer.failure = SteamError.checksumMismatch; return
        }
        disposition = .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard let transfer = active[dataTask.taskIdentifier], transfer.failure == nil else { return }
        guard data.count <= transfer.length - transfer.bytes.count else {
            transfer.failure = SteamError.checksumMismatch
            dataTask.cancel()
            return
        }
        transfer.bytes.append(data)
    }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock()
        let transfer = active[task.taskIdentifier]
        lock.unlock()
        transfer?.metrics.urlSession(session, task: task, didFinishCollecting: metrics)
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let transfer = active.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let transfer else { return }
        if let failure = transfer.failure { transfer.continuation.resume(throwing: failure) }
        else if let error { transfer.continuation.resume(throwing: URLError((error as? URLError)?.code ?? .badServerResponse)) }
        else if transfer.bytes.count != transfer.length { transfer.continuation.resume(throwing: SteamError.checksumMismatch) }
        else {
            let endpoint = transfer.metrics.result(request: transfer.url, final: task.response?.url)
            transfer.continuation.resume(returning: (transfer.bytes, endpoint))
        }
    }
}

/// Bounded, credential-free, redirect-blocking transport for mainland manifests.
final class RegionalManifestTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = RegionalManifestTransport()
    static let maxBytes = 64 * 1024 * 1024

    private final class Transfer {
        let url: URL
        let metrics = CDNRequestMetrics()
        let continuation: CheckedContinuation<(Data, CDNEndpoint), Error>
        var expectedLength: Int64 = -1
        var bytes = Data()
        var failure: Error?
        init(url: URL, continuation: CheckedContinuation<(Data, CDNEndpoint), Error>) {
            self.url = url; self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var active: [Int: Transfer] = [:]
    private var session: URLSession!

    private override init() {
        super.init()
        let config = SteamRegionalCDN.makeTransportConfiguration(requestTimeout: 15, resourceTimeout: 45, maxConnections: 4)
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func fetch(origin: String, depot: UInt32, gid: UInt64, requestCode: UInt64, query: String = "") async throws -> (Data, CDNEndpoint) {
        guard let host = URL(string: origin)?.host, SteamRegionalCDN.domains.contains(host),
              origin == "http://\(host)" || origin == "https://\(host)", depot > 0, gid > 0,
              SteamRegionalCDN.isValidQueryFragment(query) else {
            throw RegionalRouteError.invalidURL
        }
        let suffix = requestCode == 0 ? "" : "/\(requestCode)"
        guard let url = URL(string: "\(origin)/depot/\(depot)/manifest/\(gid)/5\(suffix)\(query)") else {
            throw RegionalRouteError.invalidURL
        }
        try SteamRegionalCDN.checkDirect(url)
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let transfer = Transfer(url: request.url!, continuation: continuation)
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
        #if canImport(Darwin)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        var disposition: URLSession.ResponseDisposition = .cancel
        defer { lock.unlock(); completionHandler(disposition) }
        guard let transfer = active[dataTask.taskIdentifier] else { return }
        guard let http = response as? HTTPURLResponse else {
            transfer.failure = SteamError.invalidMessage; return
        }
        guard http.url == transfer.url else {
            transfer.failure = RegionalRouteError.redirectBlocked; return
        }
        guard http.statusCode == 200 else { transfer.failure = SteamError.contentHTTP(http.statusCode); return }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity",
              http.expectedContentLength == -1 || (1...Int64(Self.maxBytes)).contains(http.expectedContentLength),
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            transfer.failure = SteamError.checksumMismatch; return
        }
        transfer.expectedLength = http.expectedContentLength
        disposition = .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); defer { lock.unlock() }
        guard let transfer = active[dataTask.taskIdentifier], transfer.failure == nil else { return }
        let cap = transfer.expectedLength > 0 ? min(Self.maxBytes, Int(transfer.expectedLength)) : Self.maxBytes
        guard data.count <= cap - transfer.bytes.count else {
            transfer.failure = SteamError.checksumMismatch
            dataTask.cancel()
            return
        }
        transfer.bytes.append(data)
    }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock()
        let transfer = active[task.taskIdentifier]
        lock.unlock()
        transfer?.metrics.urlSession(session, task: task, didFinishCollecting: metrics)
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let transfer = active.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let transfer else { return }
        if let failure = transfer.failure { transfer.continuation.resume(throwing: failure) }
        else if let error { transfer.continuation.resume(throwing: URLError((error as? URLError)?.code ?? .badServerResponse)) }
        else if transfer.bytes.isEmpty || (transfer.expectedLength > 0 && Int64(transfer.bytes.count) != transfer.expectedLength) {
            transfer.continuation.resume(throwing: SteamError.checksumMismatch)
        } else {
            let endpoint = transfer.metrics.result(request: transfer.url, final: task.response?.url)
            transfer.continuation.resume(returning: (transfer.bytes, endpoint))
        }
    }
}
