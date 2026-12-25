// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// One observation. Keep both records when CM and Web describe the same origin.
/// Optional scalars preserve presence. The SteamPipe protobuf has no port field.
struct SteamPipeServer: Sendable {
    enum Source: String { case cm, web }
    let source: Source
    var host: String?, vhost: String?, type: String?, https: String?
    var cellID: Int32?, sourceID: Int32?, load: Int32?, numEntries: Int32?
    var weightedLoad: Float?, priority: UInt32?, port: UInt16?
    var steamChinaOnly: Bool?, proxy: Bool?, template: String?, group: String?
    var allowedApps: [UInt32]?, bypassProxies: [String]?
    var malformed = false

    var address: String { (vhost ?? host ?? "").lowercased() }
    var mode: String? { https?.lowercased() }
    var standardPort: UInt16? {
        switch mode {
        case "unavailable": return 80
        case "mandatory", "optional": return 443
        default: return nil
        }
    }

    func rejection(app: UInt32) -> String? {
        if malformed { return "invalid-row" }
        if proxy == true || !(template ?? "").isEmpty { return "proxy" }
        if steamChinaOnly == true { return "restricted-client" }
        if let ids = allowedApps, !ids.isEmpty, !ids.contains(app) { return "app-restricted" }
        if let type, !["steamcache", "cdn"].contains(type.lowercased()) { return "server-type" }
        if let port, port != standardPort { return "unsupported-port" }
        if let n = numEntries, n <= 0 { return "no-entries" }
        return nil
    }

    // This classifies an advertised route, never the physical location of an IP.
    func matchesMainland(_ cell: UInt32) -> Bool {
        guard SteamRegionalCDN.domains.contains(address), standardPort != nil,
              SteamDownloadRegion.all.contains(where: { $0.id == cell && $0.steamChina }),
              host == nil || host?.lowercased() == address else { return false }
        return cellID == nil || Int64(cellID!) == Int64(cell)
    }

    var fields: String {
        func scalar<T>(_ v: T?) -> String { v.map { String(describing: $0) } ?? "missing" }
        let kind = type.map { ["cdn","steamcache"].contains($0.lowercased()) ? $0.lowercased() : "other" }
        let capability = mode.map { standardPort == nil ? "unknown" : $0 }
        return "source=\(source.rawValue) server-cell=\(scalar(cellID)) source-id=\(scalar(sourceID)) type=\(scalar(kind)) tls=\(scalar(capability)) port=\(scalar(port)) default-port=\(scalar(standardPort)) load=\(scalar(load)) weighted=\(scalar(weightedLoad)) entries=\(scalar(numEntries)) china-only=\(scalar(steamChinaOnly)) proxy=\(scalar(proxy)) apps=\(scalar(allowedApps?.count))"
    }

    static func web(_ row: [String: Any]) -> Self {
        var invalid = false
        func string(_ key: String) -> String? {
            guard let value = row[key] else { return nil }
            guard let s = value as? String else { invalid = true; return nil }
            return s
        }
        func number(_ raw: Any) -> String? {
            if let s = raw as? String { return s }
            if let n = raw as? NSNumber, String(cString: n.objCType) != "c" { return n.stringValue }
            return nil
        }
        func integer<T: FixedWidthInteger>(_ raw: Any?) -> T? {
            guard let raw else { return nil }
            guard let s = number(raw), let n = T(s), String(n) == s else { invalid = true; return nil }
            return n
        }
        func flag(_ key: String) -> Bool? {
            guard let raw = row[key] else { return nil }
            switch String(describing: raw).lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: invalid = true; return nil
            }
        }
        var r = Self(source: .web)
        r.host = string("host"); r.vhost = string("vhost"); r.type = string("type")
        r.https = string("https_support"); r.template = string("proxy_request_path_template")
        r.group = string("group"); r.port = integer(row["port"])
        r.cellID = integer(row["cell_id"]); r.sourceID = integer(row["source_id"])
        r.load = integer(row["load"]); r.numEntries = integer(row["num_entries_in_client_list"])
        r.priority = integer(row["priority_class"])
        r.steamChinaOnly = flag("steam_china_only"); r.proxy = flag("use_as_proxy")
        if let value = row["weighted_load"] {
            r.weightedLoad = number(value).flatMap(Float.init)
            if r.weightedLoad?.isFinite != true { invalid = true }
        }
        if let value = row["allowed_app_ids"] {
            r.allowedApps = (value as? [Any])?.compactMap { integer($0) }
            if r.allowedApps == nil { invalid = true }
        }
        if let value = row["bypass_proxies_of_type"] {
            r.bypassProxies = value as? [String]
            if r.bypassProxies == nil { invalid = true }
        }
        r.malformed = invalid
        return r
    }

    static func request(cell: UInt32) -> Data {
        var e = ProtobufEncoder()
        e.writeTag(fieldNumber: 1, wireType: .varint)
        e.writeVarint(UInt64(cell))
        e.writeUInt32(fieldNumber: 2, value: 20)
        return e.data
    }

    static func cm(_ data: Data) throws -> [Self] {
        guard data.count <= 1_048_576 else { throw SteamError.invalidMessage }
        var d = ProtobufDecoder(Data(data)), rows = [Self]()
        while let tag = try d.readTag() {
            guard tag.fieldNumber > 0 else { throw SteamError.invalidMessage }
            if tag.fieldNumber == 1 {
                guard tag.wireType == .lengthDelimited, rows.count < 256 else { throw SteamError.invalidMessage }
                rows.append(try decode(d.readBytes()))
            } else {
                try d.skip(wireType: tag.wireType)
            }
        }
        return rows
    }

    private static func decode(_ data: Data) throws -> Self {
        var r = Self(source: .cm), d = ProtobufDecoder(data), seen = Set<UInt32>()
        func uint(_ d: inout ProtobufDecoder) throws -> UInt32 {
            guard let n = UInt32(exactly: try d.readVarint()) else { throw SteamError.invalidMessage }
            return n
        }
        func int(_ d: inout ProtobufDecoder) throws -> Int32 {
            let n = try d.readVarint()
            guard let v = Int32(exactly: Int64(bitPattern: n)) else { throw SteamError.invalidMessage }
            return v
        }
        func bool(_ d: inout ProtobufDecoder) throws -> Bool {
            let n = try uint(&d)
            guard n <= 1 else { throw SteamError.invalidMessage }
            return n == 1
        }
        var ids = [UInt32](), bypass = [String]()
        while let t = try d.readTag() {
            let f = t.fieldNumber
            guard f > 0, seen.insert(f).inserted || f == 13 || f == 16 else { throw SteamError.invalidMessage }
            switch (f, t.wireType) {
            case (1, .lengthDelimited): r.type = try d.readString()
            case (2, .varint): r.sourceID = try int(&d)
            case (3, .varint): r.cellID = try int(&d)
            case (4, .varint): r.load = try int(&d)
            case (5, .fixed32):
                r.weightedLoad = Float(bitPattern: try d.readFixed32())
                guard r.weightedLoad?.isFinite == true else { throw SteamError.invalidMessage }
            case (6, .varint): r.numEntries = try int(&d)
            case (7, .varint): r.steamChinaOnly = try bool(&d)
            case (8, .lengthDelimited): r.host = try d.readString()
            case (9, .lengthDelimited): r.vhost = try d.readString()
            case (10, .varint): r.proxy = try bool(&d)
            case (11, .lengthDelimited): r.template = try d.readString()
            case (12, .lengthDelimited): r.https = try d.readString()
            case (13, .varint): ids.append(try uint(&d))
            case (13, .lengthDelimited):
                var packed = ProtobufDecoder(try d.readBytes())
                while !packed.isAtEnd { ids.append(try uint(&packed)) }
            case (15, .varint): r.priority = try uint(&d)
            case (16, .lengthDelimited): bypass.append(try d.readString())
            case (17, .lengthDelimited): r.group = try d.readString()
            case (1...13, _), (15...17, _): throw SteamError.invalidMessage
            default: try d.skip(wireType: t.wireType)
            }
        }
        if seen.contains(13) { r.allowedApps = ids }
        if seen.contains(16) { r.bypassProxies = bypass }
        return r
    }
}

/// Per-install health is shared across repositories. Refusals apply only to
/// the requested depot and operation, never to other licenses on this host.
final class MainlandPool: @unchecked Sendable {
    private let lock = NSLock()
    private let rows: [SteamPipeServer]
    private var failures = [String: Int]()
    private var until = [String: TimeInterval]()
    private var refused = Set<String>()
    private var lastReasons = [String: String]()
    private var credits = [String: Double]()

    init(_ rows: [SteamPipeServer]) { self.rows = rows }

    func select(_ origins: [String], scope: String, skipping tried: Set<String>) -> String? {
        lock.lock(); defer { lock.unlock() }
        var winner: String?, best = -Double.infinity, sum = 0.0
        for origin in origins where !tried.contains(origin) && !refused.contains(scope + origin) {
            guard until[origin, default: 0] <= SteamCDNLog.now,
                  let row = rows.first(where: { $0.address == CDNEndpoint.server(origin) }) else { continue }
            let load = min(1000, max(0, Double(row.weightedLoad ?? Float(row.load ?? 50))))
            let entries = Double(min(8, max(1, row.numEntries ?? 1)))
            let priority = 1 + Double(min(8, row.priority ?? 0))
            let weight = entries / ((10 + load) * priority * (1 + Double(failures[origin, default: 0])))
            sum += weight
            credits[scope + origin, default: 0] += weight
            if let value = credits[scope + origin], value > best { best = value; winner = origin }
        }
        if let winner { credits[scope + winner, default: 0] -= sum }
        return winner
    }

    func lastFailure(_ scope: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return lastReasons[scope]
    }

    func succeeded(_ origin: String) {
        lock.lock(); defer { lock.unlock() }
        if let count = failures[origin], count > 1 {
            failures[origin] = count - 1
        } else {
            failures.removeValue(forKey: origin)
        }
        until.removeValue(forKey: origin)
    }

    func nextAvailableDelay(_ origins: [String], scope: String) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        let now = SteamCDNLog.now
        var earliest: TimeInterval?
        for origin in origins where !refused.contains(scope + origin) {
            guard rows.contains(where: { $0.address == CDNEndpoint.server(origin) }) else { continue }
            let wait = max(0, until[origin, default: 0] - now)
            if earliest == nil || wait < earliest! { earliest = wait }
        }
        return earliest
    }

    func failed(_ origin: String, scope: String, reason: String) {
        lock.lock(); defer { lock.unlock() }
        lastReasons[scope] = reason
        if ["denied", "unconfirmed", "expired", "http-auth", "http-401", "http-403"].contains(reason) {
            refused.insert(scope + origin)
            return
        }
        let now = SteamCDNLog.now
        if let readyAt = until[origin], readyAt > now {
            return
        }
        let count = min(5, failures[origin, default: 0] + 1)
        failures[origin] = count
        until[origin] = now + Double(1 << count)
    }
}
