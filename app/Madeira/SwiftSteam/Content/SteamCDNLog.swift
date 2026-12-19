// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only derived fields leave a request. Never keep its URL, headers or raw error.
struct CDNEndpoint: Hashable, Sendable {
    let origin: String
    let host: String
    let scheme: String
    let transport: String
    let remote: String

    static func safeHost(_ value: String?) -> String {
        guard let value, value.utf8.count <= 253 else { return "redacted" }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last, suffix.count >= 2,
              suffix.allSatisfy({ $0.isASCII && $0.isLetter }),
              !["lan", "local", "internal", "home", "localhost", "arpa"].contains(suffix.lowercased()),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return "redacted" }
        // Never echo an embedded dotted IP or a Steam account number as DNS labels.
        if labels.count >= 5 {
            for i in 0...(labels.count - 5) where labels[i...i + 3].allSatisfy({ UInt8($0) != nil }) {
                return "redacted"
            }
        }
        guard !labels.contains(where: { $0.count >= 15 && $0.allSatisfy(\.isNumber) }) else { return "redacted" }
        return value.lowercased()
    }

    static func server(_ base: String) -> String { safeHost(URL(string: base)?.host) }

    // Accept only ordinary public unicast addresses. Do not resolve the host.
    static func publicIP(_ raw: String?, local: String?, proxy: Bool) -> String {
        if proxy { return "proxy" }
        guard let raw, !raw.isEmpty else { return "unavailable" }
        guard raw.utf8.count < 46, raw.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) ||
            (97...102).contains($0) || $0 == 46 || $0 == 58 }) else { return "hidden" }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, raw, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            switch ip >> 24 {
            case 0, 10, 127, 224...255: return "hidden"
            default: break
            }
            if raw == local || (0x64400000...0x647fffff).contains(ip) || ip >> 20 == 0xac1 ||
                [0xa9fe, 0xc0a8, 0xc612, 0xc613].contains(ip >> 16) ||
                [0xc00000, 0xc00002, 0xc05863, 0xc63364, 0xcb0071].contains(ip >> 8) { return "hidden" }
            return raw
        }
        guard inet_pton(AF_INET6, raw, &v6) == 1 else { return "hidden" }
        var own = in6_addr()
        if let local, inet_pton(AF_INET6, local, &own) == 1,
           memcmp(&own, &v6, MemoryLayout<in6_addr>.size) == 0 { return "hidden" }
        let prefix = withUnsafeBytes(of: v6) { $0.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        guard prefix >> 29 == 1, prefix >> 16 != 0x2002, prefix >> 12 != 0x3fff0,
              !(0x20010000...0x200101ff).contains(prefix), prefix != 0x20010db8 else { return "hidden" }
        return raw.lowercased()
    }

    /// A chunk fetched over a selected interface has no URLSession metrics.
    /// Do not claim a remote address or expose the signed request.
    init(dualNetworkURL url: URL) {
        origin = "dual"
        host = Self.safeHost(url.host)
        scheme = url.scheme == "https" ? "https" : "unknown"
        transport = "dual"
        remote = "hidden"
    }

    init(request: URL, final: URL?, measured: URL? = nil, ip: String? = nil,
         local: String? = nil, proxy: Bool = false, proto: String? = nil) {
        origin = Self.safeHost(request.host)
        host = Self.safeHost(final?.host)
        scheme = final?.scheme == "https" ? "https" : final?.scheme == "http" ? "http" : "unknown"
        // The last transaction must actually match the final response, including its port.
        let matches = final?.host != nil && measured?.host == final?.host &&
            measured?.scheme == final?.scheme && measured?.port == final?.port
        remote = matches ? Self.publicIP(ip, local: local, proxy: proxy) : "unavailable"
        if matches, let proto, ["h2", "h3", "http/1.1", "http/1.0"].contains(proto) {
            transport = proto
        } else { transport = "unknown" }
    }

    var fields: String {
        "origin=\(origin) host=\(host) scheme=\(scheme) protocol=\(transport) remote=\(remote)"
    }
}

/// Only scalar timings from the last matching directory transaction.
struct DirectoryTimings {
    var reused: Bool?
    var dns: String = "na", connect: String = "na", tls: String = "na"
    var firstByte: String = "na", response: String = "na"

    static func interval(_ from: Date?, _ to: Date?) -> String {
        guard let from, let to else { return "na" }
        let value = to.timeIntervalSince(from) * 1000
        guard (0...86400000).contains(value) else { return "na" }
        return String(Int(value.rounded()))
    }

    var fields: String {
        let reuse = reused.map { $0 ? "yes" : "no" } ?? "na"
        return "metrics=\(reused == nil ? "missing" : "available") reused=\(reuse) dns-ms=\(dns) connect-ms=\(connect) tls-ms=\(tls) first-byte-ms=\(firstByte) response-ms=\(response)"
    }
}

/// Do not forward signed requests or allow a directory redirect.
final class CDNRequestMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var endpoint: CDNEndpoint?
    private var directoryTimings: DirectoryTimings?

    init(directory: Bool = false) {
        if directory { directoryTimings = DirectoryTimings() }
        super.init()
    }

    var directoryFields: String {
        lock.lock(); defer { lock.unlock() }
        return (directoryTimings ?? DirectoryTimings()).fields
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last, let request = task.originalRequest?.url else { return }
        lock.lock(); defer { lock.unlock() }
        if directoryTimings != nil {
            guard last.request.url == request else { return }
            let ms = DirectoryTimings.interval
            directoryTimings = DirectoryTimings(
                reused: last.isReusedConnection,
                dns: ms(last.domainLookupStartDate, last.domainLookupEndDate),
                connect: ms(last.connectStartDate, last.connectEndDate),
                tls: ms(last.secureConnectionStartDate, last.secureConnectionEndDate),
                firstByte: ms(last.requestStartDate, last.responseStartDate),
                response: ms(last.responseStartDate, last.responseEndDate))
            return
        }
        let value = CDNEndpoint(request: request, final: task.response?.url ?? last.response?.url,
                                measured: last.request.url, ip: last.remoteAddress, local: last.localAddress,
                                proxy: last.isProxyConnection, proto: last.networkProtocolName)
        endpoint = value
    }
    #endif

    func result(request: URL, final: URL?) -> CDNEndpoint {
        let fallback = CDNEndpoint(request: request, final: final)
        lock.lock(); defer { lock.unlock() }
        guard let endpoint, endpoint.host == fallback.host, endpoint.scheme == fallback.scheme else { return fallback }
        return endpoint
    }
}

/// One instance per game or workshop transfer. The timer also runs when no chunk completes.
final class SteamCDNLog: @unchecked Sendable {
    private let prefix: String
    private let lock = NSLock()
    private let clock: @Sendable () -> TimeInterval
    private let started: TimeInterval
    private var timer: DispatchSourceTimer?
    private var since: TimeInterval
    private var total = [String: Int64]()
    private var window = [String: Int64]()
    private var active = 0
    private var seen = Set<CDNEndpoint>()
    private var errors = 0, attemptsFailed = 0, suppressed = 0
    private var detailCount = 0
    private var regionalCount = 0
    private var manifestHosts = Set<CDNEndpoint>()
    private var finished = false

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static func ms(_ start: TimeInterval) -> Int { Int(max(0, now - start) * 1000) }

    init(app: UInt32, workshop: Bool = false, clock: @escaping @Sendable () -> TimeInterval = { SteamCDNLog.now }) {
        prefix = "[steam-cdn] app=\(app) task=\(UUID().uuidString.prefix(8)) kind=\(workshop ? "workshop" : "game") "
        self.clock = clock
        started = clock()
        since = started
    }

    func event(_ fields: String) { SteamLog.event(prefix + fields) }

    func detail(_ fields: String) {
        lock.lock(); defer { lock.unlock() }
        if detailCount < 80 { event(fields); detailCount += 1 } else { suppressed += 1 }
    }

    // One per candidate reply, independent of manifest and HTTPS detail traffic.
    func regionalAuth(depot: UInt32, host: String, fields: @autoclosure () -> String) {
        guard SteamRegionalCDN.domains.contains(host) else { return }
        lock.lock(); defer { lock.unlock() }
        guard regionalCount < 96 else { suppressed += 1; return }
        regionalCount += 1
        event("regional-auth depot=\(depot) origin=\(host) " + fields())
    }

    func manifest(_ endpoint: CDNEndpoint, depot: UInt32, bytes: Int, fetchMS: Int, parseMS: Int) {
        lock.lock(); defer { lock.unlock() }
        guard manifestHosts.count < 24 && manifestHosts.insert(endpoint).inserted else { return }
        event("manifest success depot=\(depot) \(endpoint.fields) bytes=\(bytes) fetch-ms=\(fetchMS) parse-ms=\(parseMS)")
    }

    func failure(_ fields: String) {
        lock.lock(); defer { lock.unlock() }
        attemptsFailed += 1
        if errors < 12 { event(fields); errors += 1 } else { suppressed += 1 }
    }

    func beginChunks() {
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        source.schedule(deadline: .now() + 10, repeating: 10)
        source.setEventHandler { [weak self] in self?.sample() }
        lock.lock(); defer { lock.unlock() }
        since = clock()
        timer = source
        source.resume()
    }

    func inFlight(_ delta: Int) {
        lock.lock(); active += delta; lock.unlock()
    }

    // Only called after the original decrypt, checksum (when supplied), size and pwrite checks.
    func written(_ endpoint: CDNEndpoint, bytes: Int, elapsedMS: Int) {
        lock.lock(); defer { lock.unlock() }
        let host = total[endpoint.host] != nil || total.count < 16 ? endpoint.host : "others"
        total[host, default: 0] += Int64(bytes)
        window[host, default: 0] += Int64(bytes)
        if seen.count < 24 && seen.insert(endpoint).inserted {
            event("chunk success \(endpoint.fields) fetch-verify-write-ms=\(elapsedMS)")
        }
    }

    func sample(end: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        let now = clock(), seconds = max(now - since, 0.001)
        if end != nil {
            finished = true
            timer?.cancel()
            timer = nil
        }
        let bytes = window.values.reduce(0, +)
        func rate(_ n: Int64) -> Int64 { Int64(Double(n) / seconds) }
        let hosts = total.keys.sorted().map { host in
            let n = window[host] ?? 0
            return "\(host)=\(n)/\(rate(n))/\(total[host] ?? 0)"
        }.joined(separator: ",")
        event("rate=\(end ?? "window") unit=verified-written-cdn-body-B window-ms=\(Int(seconds * 1000)) bytes=\(bytes) Bps=\(rate(bytes)) total=\(total.values.reduce(0, +)) inflight=\(active) stalled=\(bytes == 0 && active > 0 ? 1 : 0) failures=\(attemptsFailed) suppressed=\(suppressed) task-ms=\(Int((now - started) * 1000)) hosts[B/Bps/total]=\(hosts.isEmpty ? "-" : hosts)")
        since = now
        window.removeAll(keepingCapacity: true)
        errors = 0
    }
}
