// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Takes personal details out of text before Madeira hands it to someone
//  else: Get Help from Claude's report (ClaudeHelp.swift) and the logs a
//  player shares from Settings. Players post these files in public Discord
//  channels, and the logs carry more than they look like they do: Epic's
//  one-time sign-in code and account name on the game's command line
//  (-AUTH_PASSWORD=, -epicusername=), Steam IDs inside save paths, the
//  Windows user folder of a prefix copied from a Mac, and the app's
//  container path, which is unique to one install.
//
//  Each rule is a pattern and what replaces it. A rule runs on a line only
//  when the line holds one of its hints (lower-cased), so most lines of a
//  30 MB log cost one lower-casing and a few substring checks.
//  tests/host/check-privacy-scrub.py runs every pattern on sample lines.
//
//  What is kept on purpose: loopback, LAN and VPN addresses (127.x, 10.x,
//  172.16-31.x, 192.168.x: they say nothing about who someone is and
//  LocalDevVPN's 10.7.x.x matters for JIT), version numbers that look
//  like addresses (v1.9.7.17, 6.0.0.0, EOSSDK-Win64-Shipping-1.17.1.3.dll),
//  Wine's generic user names (mobile, steamuser), COM GUIDs, memory
//  addresses, shader and symbol names, and values Madeira already wrote as
//  <redacted>.
//

import Foundation

enum PrivacyScrub {
    struct Rule {
        let name: String
        /// The rule runs only on a line that holds one of these (lower-cased);
        /// empty runs it on every line.
        let hints: [String]
        let regex: NSRegularExpression
        let template: String
        /// The shortest text the pattern can match (UTF-8 bytes): a shorter line skips it.
        let minLength: Int

        init(_ name: String, hints: [String], _ pattern: String, _ template: String, caseInsensitive: Bool = false,
             minLength: Int = 0) {
            self.name = name
            self.hints = hints
            self.minLength = minLength
            // The patterns are fixed and checked by the host test, so a bad one is a bug.
            self.regex = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
            self.template = template
        }
    }

    /// Windows user names that belong to Wine, not to a person.
    static let genericUsers = "mobile|steamuser|crossover|wineuser|public|default|default user|all users"

    /// In order: a container path before the home-folder rule, a URL login
    /// before the e-mail rule (both have an @), field values before long ids.
    static let rules: [Rule] = [
        // Handle the complete quoted form before matching single-token arguments.
        // Redact credential values even when they consist only of a few digits.
        Rule("credential", hints: ["pass", "secret", "auth", "cookie", "access_key", "token", "session_key", "api_key", "signature="],
             #"((?:^|[^A-Za-z0-9])["']?[a-zA-Z0-9_-]*(?:password|passwd|token|secret|authcode|access_key|session_key|api_key|signature)["']?\s*[:=]\s*)(?:"(?:[^"\\]|\\.)*"|'[^']*'|[^\s"'&;,]+)"#,
             "$1<redacted>", caseInsensitive: true),
        Rule("private-header", hints: ["cookie", "authorization", "x-madeira-key"],
             #"((?:^|\s)(?:set-cookie|cookie|authorization|x-madeira-key)\s*:\s*).+"#,
             "$1<redacted>", caseInsensitive: true),
        Rule("service-auth", hints: ["eaauthcode", "signature=", "authcode", "access_key", "refresh_token", "auth_password", "session_key"],
             #"((?:EAAuthCode|authcode|access_key|refresh_token|session_key|AUTH_PASSWORD|signature)["']?\s*[:=]\s*["']?)[^\s"'&;,]+"#, "$1<redacted>", caseInsensitive: true),
        // RULE container
        Rule("container", hints: ["/containers/"],
             #"(?:/private)?/var/mobile/Containers/(?:Data|Shared/AppGroup|Bundle)/(?:Application/|PluginKitPlugin/)?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#,
             "<app>", caseInsensitive: true),
        // RULE unix-home
        Rule("unix-home", hints: ["/users/", "/home/"],
             #"(/(?:Users|home)/)(?!(?:mobile|steamuser|crossover|wineuser|Shared|Public|Default)(?=[/"'\s]|$))[^/\\\s"':]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE windows-user
        Rule("windows-user", hints: ["users\\"],
             #"([A-Za-z]:\\+users\\+)(?!(?:mobile|steamuser|crossover|wineuser|public|default user|default|all users)(?=[\\"'\s]|$))[^\\/\s"':]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE url-login
        Rule("url-login", hints: ["://"],
             #"(://)[^/\s:@"']+:[^/\s@"']+@"#,
             "$1<login>@"),
        // RULE email
        Rule("email", hints: ["@"],
             #"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9])"#,
             "<email>"),
        // RULE bearer
        Rule("bearer", hints: ["bearer"],
             #"(Bearer\s+)[A-Za-z0-9._~+/=-]+"#,
             "$1<token>", caseInsensitive: true),
        // RULE jwt
        Rule("jwt", hints: ["eyj"],
             #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+"#,
             "<token>"),
        // RULE secret-field: key=value, key: value, "key": "value", "key" "value" (Steam's .vdf files), -key=value
        Rule("secret-field", hints: ["pass", "token", "secret", "user", "account", "persona", "display", "steamid", "steam_id",
                                     "appleid", "apple_id", "email", "cookie", "session", "ticket", "apikey", "api_key",
                                     "authorization", "exchange", "refresh"],
             #"((?:^|[^A-Za-z0-9])"?[A-Za-z_-]*(?:password|passwd|token|secret|username|user_name|userid|user_id|accountid|account_id|accountname|account_name|personaname|persona_name|displayname|display_name|steamid|steam_id|appleid|apple_id|email|cookie|sessionid|session_id|ticket|apikey|api_key|authorization|exchangecode|exchange_code)"?(?:\s*[=:]\s*"?|"\s+"))(?!(?:\d{1,4}|true|false|yes|no|none|null|nil|ok|unused|empty|<[a-z-]+>)(?=[\s"&,;)]|$))(?:(?<=")[^"\r\n]+|[^\s"&,;)]+)"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE steam-login
        Rule("steam-login", hints: ["logging in user", "logged in as", "signed in as"],
             #"((?:Logging in user|logged in as|signed in as)\s+'?)[^'\s,;]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE steam-id64
        Rule("steam-id64", hints: ["7656119"],
             #"(?<![0-9])7656119[0-9]{10}(?![0-9])"#,
             "<steam-id>"),
        // RULE steam-id3
        Rule("steam-id3", hints: ["u:1:"],
             #"\[U:1:[0-9]+\]"#,
             "[U:1:<steam-id>]", caseInsensitive: true),
        // RULE steam-id2
        Rule("steam-id2", hints: ["steam_"],
             #"\bSTEAM_[0-5]:[01]:[0-9]+\b"#,
             "<steam-id>"),
        // RULE ipv4: public addresses only; not after a v or "version", not ending in .0
        Rule("ipv4", hints: ["."],
             #"(?<![0-9.A-Za-z_-])(?<!version )(?<!Version )(?!(?:0|10|127|169\.254|192\.168|172\.(?:1[6-9]|2[0-9]|3[01])|22[4-9]|2[3-5][0-9])\.)(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]?)(?!\.?[0-9]|\.[A-Za-z])"#,
             "<ip>", minLength: 7),
        // RULE ipv6-full
        Rule("ipv6-full", hints: [":"],
             #"(?<![0-9A-Za-z:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?![0-9A-Za-z:])"#,
             "<ip>", minLength: 15),
        // RULE ipv6-short: has "::", a digit, and is not loopback or link-local
        Rule("ipv6-short", hints: ["::"],
             #"(?<![0-9A-Za-z:])(?=[0-9A-Fa-f:]*[0-9])(?!fe80:)(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}:){0,5}[0-9A-Fa-f]{1,4}(?![0-9A-Za-z:])"#,
             "<ip>", caseInsensitive: true),
        // RULE mac
        Rule("mac", hints: [":", "-"],
             #"(?<![0-9A-Fa-f:-])(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:-])"#,
             "<mac>", minLength: 17),
        // RULE long-hex: 48+ random-looking hex digits (session tickets; addresses and
        // hashes are shorter, and memory dumps have runs of zeros)
        Rule("long-hex", hints: [],
             #"(?<![0-9A-Fa-f])(?![0-9A-Fa-f]*0000)[0-9A-Fa-f]{48,}(?![0-9A-Fa-f])"#,
             "<long-id>", minLength: 48),
    ]

    /// One line, scrubbed.
    static func line(_ text: String) -> String {
        var out = text
        var lower = text.lowercased()
        let length = text.utf8.count
        // The ipv4, ipv6, mac and long-hex hints (".", ":", "-", none) are on most lines,
        // so the length check is what spares a short line those patterns.
        for rule in rules where length >= rule.minLength
            && (rule.hints.isEmpty || rule.hints.contains(where: { lower.contains($0) })) {
            let range = NSRange(out.startIndex..., in: out)
            let replaced = rule.regex.stringByReplacingMatches(in: out, range: range, withTemplate: rule.template)
            if replaced != out { out = replaced; lower = out.lowercased() }
        }
        return out
    }

    /// Several lines, scrubbed one by one.
    static func text(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line(String($0)) }.joined(separator: "\n")
    }

    // An exported diagnostic archive can contain older builds' unfiltered log
    // headers and native command lines. Drop those records as a unit: splitting
    // on spaces or quotes can leave the rest of a password or a signed URL.
    struct ArchiveFilter {
        private var inPrivateBlock = false
        private static let sensitive = try! NSRegularExpression(
            pattern: #"(?i)password|passwd|auth(?:orization|code|entication|[_-]|\b)|bearer\s|cookie|token|api[_-]?key|x-madeira-key|secret|ticket|session[_-]?(?:id|key)|access[_-]?key|exchange[_-]?code|signature|sign[_-]?in[=:]|pairing|mobiledevice|private[ _-]?key|x-[a-z0-9-]{1,32}-key|steamlogin|steamguard|refresh[_-]?key|(?:^|\W)(?:key|pin|otp|passcode|login|credentials?|account|user(?:name)?|argv|args|arguments|cmdline|command[ _-]?line|env(?:ironment)?|clipboard|pasteboard)["']?\s*(?:=|:|\s)|://|madeira\.cfg:|its config:|\[debug-log\]|[a-z0-9+/_=-]{64,}"#)
        mutating func clean(_ raw: String) -> String {
            if raw.contains("-----BEGIN ") { inPrivateBlock = true }
            if inPrivateBlock {
                if raw.contains("-----END ") { inPrivateBlock = false }
                return "<redacted>"
            }
            if raw.utf8.count > 16_384 ||
                Self.sensitive.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
                return "<redacted>"
            }
            return PrivacyScrub.line(raw)
        }
    }

    static func archiveText(_ text: String) -> String {
        var filter = ArchiveFilter()
        return text.components(separatedBy: "\n").map { filter.clean($0) }.joined(separator: "\n")
    }

    /// Writes a scrubbed copy of `source` to `target`, line by line (a log can be tens of MB).
    /// `fromByte` skips the start of the file: the copy then begins at the next whole line.
    @discardableResult
    static func copy(from source: URL, to target: URL, fromByte: UInt64 = 0, slim: Bool = false,
                     archive: Bool = false, observe: ((String) -> Void)? = nil) throws -> Int {
        let fm = FileManager.default
        guard source != target, fm.isReadableFile(atPath: source.path) else { throw CocoaError(.fileReadUnknown) }
        try? fm.removeItem(at: target)
        guard fm.createFile(atPath: target.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var buffer = Data()
        var changed = 0
        let compressor = slim ? LogSlim() : nil
        var filter = ArchiveFilter()
        func append(_ clean: String) throws {
            buffer.append(contentsOf: clean.utf8)
            buffer.append(0x0A)
            if buffer.count >= 1 << 20 { try out.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
        }
        try LogLines.read(in: source, fromByte: fromByte) { raw in
            let clean = archive ? filter.clean(raw) : line(raw)
            observe?(clean)
            if clean != raw { changed += 1 }
            for row in compressor?.take(clean) ?? [clean] { try append(row) }
            return true
        }
        for row in compressor?.finish() ?? [] { try append(row) }
        if !buffer.isEmpty { try out.write(contentsOf: buffer) }
        return changed
    }
}

/// Reads a log a line at a time in 1 MB chunks, the way LogSummary does: logs
/// are too big to load whole, and a line longer than 1 MB is dropped.
enum LogLines {
    static func forEach(in url: URL, fromByte: UInt64 = 0, _ body: (String) -> Void) {
        scan(in: url, fromByte: fromByte) { body($0); return true }
    }

    /// Whether any line matches; stops reading at the first one.
    static func contains(in url: URL, where match: (String) -> Bool) -> Bool {
        var found = false
        scan(in: url) { line in
            if match(line) { found = true; return false }
            return true
        }
        return found
    }

    /// Calls `body` for each line until it returns false.
    static func scan(in url: URL, fromByte: UInt64 = 0, _ body: (String) -> Bool) {
        try? read(in: url, fromByte: fromByte, body)
    }

    // Snapshot the end first, so even a busy game can finish exporting its log.
    // Errors propagate to archive writers rather than yielding a partial ZIP.
    static func read(in url: URL, fromByte: UInt64, _ body: (String) throws -> Bool) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        guard end >= fromByte else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: fromByte)
        var remaining = end - fromByte
        var skipPartial = fromByte > 0
        var carry = Data()
        var droppingLongLine = false
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: Int(min(remaining, 1 << 20))), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            remaining -= UInt64(chunk.count)
            carry.append(chunk)
            var start = carry.startIndex
            while let nl = carry[start...].firstIndex(of: 0x0A) {
                if skipPartial {
                    skipPartial = false
                } else if !droppingLongLine {
                    var line = String(decoding: carry[start..<nl], as: UTF8.self)
                    if line.hasSuffix("\r") { line.removeLast() }
                    guard try body(line) else { return }
                }
                droppingLongLine = false
                start = carry.index(after: nl)
            }
            carry = Data(carry[start...])
            if carry.count > 1 << 20 { carry.removeAll(keepingCapacity: true); droppingLongLine = true; skipPartial = false }
        }
        if !skipPartial, !droppingLongLine, !carry.isEmpty { _ = try body(String(decoding: carry, as: UTF8.self)) }
    }
}
