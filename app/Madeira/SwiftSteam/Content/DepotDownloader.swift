// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Jfishin, 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Derived from Jfishin's Madeira Steam client, used in Madeira with the
// author's permission (see docs/STEAM_SIGNIN.md, "Provenance"). Substantially
// rewritten by 125hz for the owned library and downloads (docs/STEAM_LIBRARY.md).

import Foundation
import zlib
import CommonCrypto
#if canImport(UIKit)
import UIKit
#endif

/// Progress for one application install, across all of its depots.
struct SteamDownloadProgress: Equatable, Sendable {
    enum Phase: String, Sendable { case preparing, checking, downloading, finishing }
    var phase: Phase = .preparing
    /// While preparing: what is being done, for the caption.
    var step: Step = .start
    enum Step: Sendable { case start, fileList, files }
    /// Compressed bytes to fetch for the whole install (all selected depots).
    var totalBytes: UInt64 = 0
    /// Compressed bytes already on disk, including chunks resumed from a
    /// previous attempt.
    var doneBytes: UInt64 = 0
    /// Part of `doneBytes` that was already on disk and checked by its SHA-1
    /// (a repair, an update, or a game moved between drives): not downloaded.
    var reusedBytes: UInt64 = 0
    /// While checking: bytes of files already on disk read so far, of all.
    var checkDone: UInt64 = 0
    var checkTotal: UInt64 = 0
    var bytesPerSecond: Double = 0
    /// Where chunks come from: the PC on this network (its host name) while
    /// it serves this download, nil for Steam's content servers only.
    var pcName: String?
    /// The PC stopped answering; the rest comes from Steam's servers.
    var pcDropped = false
    /// Bytes the PC has sent so far in this run.
    var pcBytes: UInt64 = 0

    var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
}

/// Orchestrates downloading an owned application's Windows depots from the
/// Steam content network into a Steam library folder.
///
/// Follows Steam's content protocol: the account's depot key and the
/// manifest request code come from the CM connection, which issues them only
/// to an account that owns the depot; manifests and chunks come from content
/// servers over HTTPS. Nothing here alters the downloaded files.
///
/// Behaviour:
/// - All manifests are fetched first, so progress covers the whole install.
/// - Resumes verify the actual staged bytes. Journals are diagnostic only.
/// - Files are sized to their manifest length, so an update that shrinks a
///   file cannot leave stale trailing bytes.
/// - Chunk writes happen on the download tasks with pwrite, never on the
///   main actor; a dedicated URLSession keeps chunks out of the URL cache.
/// - Manifest paths are validated to stay inside the install folder, and
///   directory names are folded case-insensitively (Windows semantics on a
///   case-sensitive iOS volume).
/// - Each chunk retries on other content servers before the install fails.
@MainActor
final class DepotDownloader {
    private let session: SteamCMSession
    private var depotKeys: [UInt32: Data] = [:]
    /// "depot|host" -> "?auth=…" fragment and when to ask again. The
    /// downloader lives for the app run: a token is reused only until Steam's
    /// expiry, and a failed request only briefly, so Try again asks afresh.
    private var cdnAuthTokens: [String: (fragment: String, until: Date)] = [:]
    private var busy = false
    private let maxConcurrentChunks = 8
    private let attemptsPerChunk = 5
    private let hostPoolSize = 6
    /// Whether a content server leaves the chunk rotation only after repeated
    /// failures (ContentHostHealth). Set by the owner from its switch.
    var rotatesContentServers = true

    private nonisolated static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    private nonisolated static let directHTTP: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        SteamRegionalCDN.directOnly(config)
        config.urlCache = nil
        config.timeoutIntervalForResource = 45
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    /// Replaces the content server directory (host tests only): the servers
    /// to fetch from, as `https://host` or `http://host:port` URLs.
    var contentHosts: ((_ appID: UInt32) async throws -> [String])?

    init(session: SteamCMSession) {
        self.session = session
    }

    // MARK: - Public API

    /// Download an app into `steamApps/common/<installdir>` and write its
    /// appmanifest. Returns the install folder. Throws CancellationError when
    /// the calling task is cancelled. Verified chunks stay in staging.
    func install(_ app: SteamAppInfo, steamApps: URL,
                 ownedDepots: @escaping () async -> Set<UInt32>? = { nil },
                 progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> URL {
        guard !busy else { throw MainlandPause(nil, "busy") }
        busy = true
        defer { busy = false }
        let log = SteamCDNLog(app: app.appID)
        let region = SteamRegionSetting()
        var completed = false
        defer { log.sample(end: completed ? "complete" : Task.isCancelled || region.restricted ? "paused" : "failed") }
        try Task.checkCancellation()
        let initialAccount = session.steamID
        let selectedLanguage = app.gameLanguage
        let desiredLanguage = SteamLanguage.download(for: app.appID)
        let selectedBranch = SteamBranch.chosen(Int(app.appID))
        let disabledDLC = SteamDLC.offApps(Int(app.appID))
        depotKeys.removeAll()
        if region.restricted { forgetAuthorization() }
        // DLC depots come along when the account's licenses include them.
        var ownedDLC: Set<UInt32> = []
        if app.depots.contains(where: { $0.dlcAppID != nil }) { ownedDLC = await ownedDepots() ?? [] }
        let depots = app.installDepots(ownedDLC: ownedDLC)
        guard !depots.isEmpty else { throw SteamError.depotNotFound(app.appID) }
        // Before the key requests, so a refused depot still has its selection logged.
        let branchLabel = app.branch == SteamAppInfo.publicBranch ? "public" : "custom"
        SteamLog.event("[steam-depot] selection app=\(app.appID) build=\(app.branchBuildID) branch=\(branchLabel) language=\(app.depotLanguage)/\(app.gameLanguage) \(app.depotSelectionSummary(ownedDLC: ownedDLC))")

        let folderName = SteamInstallFiles.safeFolderName(app.installDir.isEmpty ? "app_\(app.appID)" : app.installDir)
        let installURL = steamApps.appendingPathComponent("common", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        let journalDir = steamApps.appendingPathComponent("downloading", isDirectory: true)
            .appendingPathComponent("\(app.appID)", isDirectory: true)
        if !region.restricted {
            try FileManager.default.createDirectory(at: installURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        }

        var state = SteamDownloadProgress()
        report(state)

        depotCache = steamApps.appendingPathComponent("depotcache", isDirectory: true)
        var resolvedDirectory: Directory?
        let flags = app.freeMetadata
        func routes(_ reason: String) async throws -> Directory {
            if let resolvedDirectory {
                // Local checks may outlive the CM idle timer.
                try Task.checkCancellation()
                if session.steamID == 0 { try await session.ensureConnected() }
                return resolvedDirectory
            }
            log.event("network=directory reason=\(reason)")
            let directory: Directory
            if let provider = contentHosts, !region.restricted {
                directory = Directory(hosts: try await provider(app.appID))
            } else {
                directory = try await contentServers(appID: app.appID, region: region, log: log)
            }
            if region.probe {
                log.event("mainland probe candidates=\(directory.regional.count) tls=\(directory.hosts.count) fallback=none lan=off location=unverified")
                guard !directory.regional.isEmpty else {
                    throw MainlandProbeResult(log, "no-route", "未找到符合条件的大陆候选。清单和分块都未请求。")
                }
            } else if region.strict {
                guard !directory.regional.isEmpty else { throw MainlandPause(log, "no-route") }
            } else if directory.hosts.isEmpty { throw SteamError.chunkDownloadFailed("No content servers are available.") }
            if !directory.regional.isEmpty {
                let type = app.type == .unknown ? "unknown" : app.type.rawValue
                log.detail("regional metadata type=\(type) branch=\(branchLabel) free=\(flags.status.rawValue) common.isfreeapp=\(flags.common.rawValue) extended.isfreeapp=\(flags.extended.rawValue) common.freetodownload=\(flags.download.rawValue)")
            }
            resolvedDirectory = directory
            return directory
        }
        // Obtain live permission even for a completely local repair. No
        // directory, grant or content request until a manifest or chunk needs it.
        try await session.ensureConnected()
        let probeAccount = session.steamID
        guard probeAccount != 0, initialAccount == 0 || initialAccount == probeAccount else { throw CancellationError() }
        if region.probe { _ = try await routes("probe") }
        state.step = .fileList
        report(state)
        let prepStarted = Date()
        manifestStats = ManifestStats()
        let health = ContentHostHealth(rotates: rotatesContentServers)

        func planDepot(_ depot: SteamAppInfo.DepotInfo, owner: UInt32, gid: UInt64, key: Data,
                       branch: String?, exclusion: String?, target: URL) async throws -> DepotPlan {
            let depotID = depot.depotID
            let allowHTTP = region.mainlandAllowHTTP || exclusion == nil
            if let (manifest, payload) = await trustedManifest(depot: depotID, gid: gid, key: key) {
                try checkSession(probeAccount)
                manifestStats.cached += 1
                log.detail("manifest prepare depot=\(depotID) cache=hit")
                if region.strict {
                    try keepCustom(manifest, payload: payload)
                } else {
                    Self.keepForValve(manifest, payload: payload, depotID: depotID, manifestGID: gid, depotCache: depotCache)
                }
                // This plan contains no usable content origin or grant. Bind
                // them below only for depots with missing bytes.
                return DepotPlan(depotID: depotID, manifestGID: gid, key: key, manifest: manifest,
                    hosts: [], auth: [:], strict: region.strict, deferredOwner: owner, exclusion: exclusion,
                    declaredSize: region.strict ? manifest.totalUncompressedSize : depot.publicSizeBytes,
                    health: health, installURL: target)
            }
            let directory = try await routes("missing-manifest")
            try checkSession(probeAccount)
            if region.strict {
                return try await mainlandPlan(directory, account: probeAccount, app: owner, depot: depotID,
                    gid: gid, key: key, branch: branch, allowHTTP: allowHTTP, allowHTTPToken: region.mainlandAllowHTTP,
                    target: target, log: log, health: health)
            }
            let checkRegional = exclusion == nil && !directory.regional.isEmpty
            let (manifest, identified) = try await fetchManifest(log: log, depotID: depotID, appID: owner,
                manifestGID: gid, key: key, hosts: directory.hosts, branch: branch, checkRegional: checkRegional)
            return await ordinaryPlan(directory, manifest: manifest, key: key, owner: owner, app: app.appID,
                exclusion: exclusion ?? (identified ? nil : "manifest-identity"), target: target,
                size: depot.publicSizeBytes, log: log, health: health)
        }
        var plans: [DepotPlan] = []
        var licenseSkipped: [UInt32] = []
        // The logged-on account, for the install record. Read while the session
        // is connected: it idles out during a long download.
        var accountID: UInt64 = 0
        for depot in depots {
            try Task.checkCancellation()
            if region.restricted { try checkSession(probeAccount) }
            guard let gid = depot.manifestID(app.branch) else { continue }
            let key: Data
            do {
                key = try await depotKey(log: log, depotID: depot.depotID, appID: app.appID)
            } catch SteamError.depotKeyNotFound(let refused) where depot.dlcAppID != nil {
                // Owned DLC Steam still refuses a key for is left out; the game installs without it.
                licenseSkipped.append(refused)
                continue
            } catch SteamError.depotKeyNotFound(let refused) {
                // A depot Steam refuses AND the account's licenses do not
                // include is content this account does not own (another
                // edition, extra content): it is left out. Any other refusal
                // still fails.
                if let owned = await ownedDepots(), !owned.isEmpty, !owned.contains(refused) {
                    licenseSkipped.append(refused)
                    continue
                }
                if region.strict { throw MainlandPause(log, "denied") }
                throw SteamError.depotKeyNotFound(refused)
            }
            if session.steamID != 0 { accountID = session.steamID }
            let contentAppID = !app.freeToDownload ? (depot.fromApp ?? app.appID) : app.appID
            let exclusion: String? = {
                if depot.dlcAppID != nil { return "dlc" }
                if depot.isSharedInstall { return "shared-install" }
                if depot.fromApp != nil { return "borrowed-depot" }
                if depot.ambiguousOwnership { return "ownership-ambiguous" }
                if app.type != .game { return "app-type" }
                if app.branch != SteamAppInfo.publicBranch { return "non-public-branch" }
                if flags.status != .free { return "free-\(flags.status.rawValue)" }
                if gid == 0 || gid != depot.publicManifestID { return "manifest-not-public" }
                if key.count != 32 { return "key-invalid" }
                return nil
            }()
            if region.probe {
                try checkSession(probeAccount)
                if !region.mainlandAllowHTTP, let exclusion {
                    log.event("mainland probe skipped depot=\(depot.depotID) reason=\(exclusion)")
                    continue
                }
                if region.mainlandAllowHTTP, (gid == 0 || key.count != 32) {
                    log.event("mainland probe skipped depot=\(depot.depotID) reason=\(gid == 0 ? "manifest-missing" : "key-invalid")")
                    continue
                }
                let directory = try await routes("probe")
                throw try await probeMainland(directory, account: probeAccount, app: contentAppID,
                                              depot: depot.depotID, gid: gid, key: key,
                                              branch: depot.hasOwnManifest(app.branch) ? app.branch : nil,
                                              allowHTTPToken: region.mainlandAllowHTTP, log: log)
            }
            plans.append(try await planDepot(depot, owner: contentAppID, gid: gid, key: key,
                branch: depot.hasOwnManifest(app.branch) ? app.branch : nil, exclusion: exclusion, target: installURL))
        }
        if region.probe {
            throw MainlandProbeResult(log, "no-public-depot",
                region.mainlandAllowHTTP ? "没有符合许可要求的仓库。清单和分块都未请求。" : "没有符合许可和免费公开分支要求的仓库。清单和分块都未请求。")
        }
        // Redistributables the game names (Steamworks Common Redistributables):
        // into the owner's own folder, as Valve's client installs them. Optional:
        // a depot that cannot be planned is logged and left out.
        var redistDepots: [SteamAppInfo.DepotInfo] = []
        for depot in app.redistDepots() {
            try Task.checkCancellation()
            if region.strict { try checkSession(probeAccount) }
            guard let gid = depot.publicManifestID, let ownerID = depot.fromApp,
                  let owner = app.sharedOwners[ownerID] else {
                if region.strict { throw MainlandPause(log, "shared-metadata") }
                continue
            }
            let ownerFolder = SteamInstallFiles.safeFolderName(owner.installDir)
            guard !ownerFolder.isEmpty else { continue }
            let ownerURL = steamApps.appendingPathComponent("common", isDirectory: true)
                .appendingPathComponent(ownerFolder, isDirectory: true)
            do {
                let key: Data
                do { key = try await depotKey(log: log, depotID: depot.depotID, appID: ownerID) }
                catch SteamError.depotKeyNotFound(_) { key = try await depotKey(log: log, depotID: depot.depotID, appID: app.appID) }
                let plan = try await planDepot(depot, owner: ownerID, gid: gid, key: key, branch: nil,
                                               exclusion: "shared-install", target: ownerURL)
                if !region.strict { try FileManager.default.createDirectory(at: ownerURL, withIntermediateDirectories: true) }
                plans.append(plan)
                redistDepots.append(depot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if region.strict {
                    if case SteamError.depotKeyNotFound = error { throw MainlandPause(log, "denied") }
                    throw error
                }
                SteamLog.event("[steam-redist] skipped app=\(app.appID) depot=\(depot.depotID) owner=\(ownerID) reason=\(type(of: error))")
            }
        }
        if !redistDepots.isEmpty {
            SteamLog.event("[steam-redist] install app=\(app.appID) depots=\(redistDepots.map { String($0.depotID) }.joined(separator: ","))")
        }
        let dlcDepots = Set(depots.filter { $0.dlcAppID != nil }.map(\.depotID))
        if !app.dlcOff.isEmpty || !dlcDepots.isEmpty {
            SteamLog.event("[steam-dlc] install app=\(app.appID) off=\(app.dlcOff.count) dlc-depots=\(plans.filter { dlcDepots.contains($0.depotID) }.count)")
        }
        if !licenseSkipped.isEmpty {
            SteamLog.event("[steam-depot] license app=\(app.appID) skipped=\(licenseSkipped.map(String.init).joined(separator: ",")) kept=\(plans.map { String($0.depotID) }.joined(separator: ","))")
        }
        guard plans.contains(where: { $0.installURL == installURL }) else {
            if let refused = licenseSkipped.first {
                if region.strict { throw MainlandPause(log, "denied") }
                throw SteamError.depotKeyNotFound(refused)
            }
            throw SteamError.depotNotFound(app.appID)
        }

        if region.strict {
            try checkSession(probeAccount)
            accountID = probeAccount
            guard depots.allSatisfy({ $0.fromApp == nil || $0.fromApp == app.appID || app.sharedOwners[$0.fromApp!] != nil }) else {
                throw MainlandPause(log, "shared-metadata")
            }
            try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        }
        try? FileManager.default.removeItem(at: journalDir.appendingPathComponent(".madeira-complete"))
        // 2. Recover pending publication and prepare files off the main actor.
        state.step = .files
        report(state)
        let filesStarted = Date()
        let prepared = try await Self.prepareFiles(plans: plans, journalDir: journalDir)
        // Where the wait before a check or download goes (a repair of a large
        // game spent 20 s here with no sign on screen).
        let stats = manifestStats
        func ms(_ seconds: TimeInterval) -> Int { Int(seconds * 1000) }
        SteamLog.event("[steam-depot] prepared app=\(app.appID) depots=\(plans.count) total-ms=\(ms(Date().timeIntervalSince(prepStarted))) "
            + "manifests-ms=\(ms(stats.fetchSeconds)) manifest-cached=\(stats.cached)/\(stats.cached + stats.fetched) manifest-kb=\(stats.bytes >> 10) "
            + "parse-ms=\(ms(stats.parseSeconds)) files-ms=\(ms(Date().timeIntervalSince(filesStarted))) files=\(prepared.fileCount)")
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.reusedBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-depot] install begin app=\(app.appID) depots=\(plans.count) files=\(prepared.fileCount) resume=\(prepared.doneBytes > 0 ? 1 : 0)")

        // 3a. Check staged or seeded files. Intact installed files were verified in place.
        var work = prepared.pending
        let verifyStarted = SteamCDNLog.now
        try await checkExisting(plans: plans, prepared: prepared, work: &work, state: &state, report: report)
        try await recoverPreviousBuild(plans: plans, prepared: prepared, work: &work, state: &state, report: report)
        log.event("verify-existing-ms=\(SteamCDNLog.ms(verifyStarted)) reused-B=\(state.reusedBytes) resume-and-reused-B=\(state.doneBytes)")

        for index in plans.indices where !work[index].isEmpty {
            let plan = plans[index]
            guard let owner = plan.deferredOwner else { continue }
            let directory = try await routes("missing-chunks")
            try checkSession(probeAccount)
            if region.strict {
                plans[index] = try await mainlandPlan(directory, account: probeAccount, app: owner,
                    depot: plan.depotID, gid: plan.manifestGID, key: plan.key, branch: nil,
                    allowHTTP: region.mainlandAllowHTTP || plan.exclusion == nil,
                    allowHTTPToken: region.mainlandAllowHTTP, target: plan.installURL,
                    log: log, health: health, verified: plan.manifest)
            } else {
                plans[index] = await ordinaryPlan(directory, manifest: plan.manifest, key: plan.key,
                    owner: owner, app: app.appID, exclusion: plan.exclusion, target: plan.installURL,
                    size: plan.declaredSize, log: log, health: health)
            }
        }
        if resolvedDirectory == nil { log.event("directory=skipped reason=verified-local") }

        // 3. Chunks: from a PC on this network first when one answers
        // (SteamLANPeer), from the content servers for the rest. Speed counts
        // only what is fetched from here on: bytes resumed or kept by the
        // check are already in doneBytes.
        // Nothing left to fetch (a repair that found every chunk): no PC is asked.
        let installedBuild = Self.installedBuild(appID: app.appID, steamApps: steamApps)
        let peer: SteamPeerChunkSource?
        if region.restricted || work.allSatisfy(\.isEmpty) {
            peer = nil
        } else {
            peer = await lanPeerSource(appID: app.appID, currentBuild: installedBuild == app.buildID ? 0 : installedBuild,
                                       depots: Set(plans.map(\.depotID)))
        }
        let peerStarted = Date()
        state.pcName = peer?.name
        defer {
            if let peer {
                peer.close()
                let seconds = max(Date().timeIntervalSince(peerStarted), 0.001)
                SteamLog.event("[steam-lan] done app=\(app.appID) chunks=\(peer.chunks) bytes=\(peer.bytes) seconds=\(Int(seconds)) mbit/s=\(Int(Double(peer.bytes) * 8 / seconds / 1_000_000)) failures=\(peer.failures) used=\(peer.usable ? 1 : 0)")
            }
        }
        let started = Date()
        let resumedBytes = state.doneBytes
        log.beginChunks()
        var lastReport = Date.distantPast
        // One [steam-depot] speed line every 10 s, with whether Madeira was in
        // the background, so a log shows a background slowdown.
        var speedMark = (time: Date(), bytes: state.doneBytes)
        for (index, plan) in plans.enumerated() {
            let journal = JournalWriter(url: prepared.journals[index])
            let work = work[index]
            let paths = prepared.paths[index]
            // A PC answers many requests on one connection at once.
            let maximum = peer?.usable == true ? 16 : maxConcurrentChunks, attempts = attemptsPerChunk
            try await withThrowingTaskGroup(of: (UInt64, UInt64, Bool).self) { group in
                var next = 0
                func enqueue() {
                    guard next < work.count else { return }
                    let item = work[next]; next += 1
                    let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                    let path = paths[item.file]
                    group.addTask {
                        try await Self.fetchChunk(chunk, plan: plan, log: log, peer: peer, path: path, attempts: attempts, seed: item.file &+ item.chunk)
                        journal.append(item.key)
                        return (item.key, UInt64(chunk.compressedSize), false)
                    }
                }
                for _ in 0..<min(maximum, work.count) { enqueue() }
                for try await (_, bytes, reused) in group {
                    state.doneBytes += bytes
                    if reused { state.reusedBytes += bytes }
                    let now = Date()
                    if now.timeIntervalSince(lastReport) >= 0.25 {
                        lastReport = now
                        let elapsed = now.timeIntervalSince(started)
                        if elapsed > 1 { state.bytesPerSecond = Double(state.doneBytes &- resumedBytes) / elapsed }
                        if let peer {
                            state.pcBytes = peer.bytes
                            state.pcDropped = !peer.usable
                        }
                        report(state)
                    }
                    if now.timeIntervalSince(speedMark.time) >= 10 {
                        let window = now.timeIntervalSince(speedMark.time)
                        let kbPerS = Int(Double(state.doneBytes &- speedMark.bytes) / window / 1024)
                        speedMark = (now, state.doneBytes)
                        SteamLog.event("[steam-depot] speed app=\(app.appID) kb-per-s=\(kbPerS) background=\(Self.inBackground ? 1 : 0) done-mb=\(state.doneBytes >> 20)")
                    }
                    enqueue()
                }
            }
        }

        if state.reusedBytes > 0 {
            SteamLog.event("[steam-depot] checked app=\(app.appID) reused-bytes=\(state.reusedBytes) fetched-bytes=\(state.doneBytes &- resumedBytes)")
        }

        // 4. Install record. Sizes come from the manifests; no tree walk.
        state.phase = .finishing
        report(state)
        try Task.checkCancellation()
        guard selectedLanguage == app.gameLanguage, session.steamID == 0 || session.steamID == probeAccount else {
            throw CancellationError()
        }
        let recordRoot = journalDir.appendingPathComponent("records-\(UUID().uuidString)")
        var publication = prepared.publication
        if region.strict {
            let ready = plans
            let checking = Task.detached(priority: .userInitiated) { try Self.verifyStaged(ready, prepared) }
            try await withTaskCancellationHandler(operation: { try await checking.value }, onCancel: { checking.cancel() })
            try Task.checkCancellation()
            if session.steamID == 0 { try await session.ensureConnected() }
            try checkSession(probeAccount)
        }
        try FileManager.default.createDirectory(at: recordRoot, withIntermediateDirectories: true)
        guard selectedLanguage == app.gameLanguage, desiredLanguage == SteamLanguage.download(for: app.appID),
              selectedBranch == SteamBranch.chosen(Int(app.appID)),
              disabledDLC == SteamDLC.offApps(Int(app.appID)) else { throw CancellationError() }
        // A DLC depot's record entry names its DLC app, as Valve's client writes it.
        var dlcApps: [UInt32: Int] = [:]
        for depot in depots { if let dlc = depot.dlcAppID { dlcApps[depot.depotID] = Int(dlc) } }
        let installed = plans.map { plan in
            AppManifestWriter.InstalledDepot(depotID: Int(plan.depotID), manifestGID: plan.manifestGID,
                                             size: Int64(plan.manifest.totalUncompressedSize), dlcAppID: dlcApps[plan.depotID])
        }
        // Depots taken from another app are that app's content. Valve's client
        // refuses a launch until the owner app has its own record, so both
        // records are written the way the client writes them.
        var owners: [UInt32: UInt32] = [:]
        for depot in depots + redistDepots { if let from = depot.fromApp, from != app.appID { owners[depot.depotID] = from } }
        let own = installed.filter { owners[UInt32($0.depotID)] == nil }
        let shared = installed.filter { owners[UInt32($0.depotID)] != nil }
        // Files Valve's client must customize per user before they run, as
        // Windows-style install-relative paths for the record's CheckGuid block.
        let custom = plans.indices.flatMap { index in
            plans[index].manifest.files.enumerated().compactMap { file, entry -> String? in
                guard !prepared.paths[index][file].isEmpty, entry.flags & DepotManifest.customExecutableFlag != 0 else { return nil }
                return entry.filename.replacingOccurrences(of: "/", with: "\\")
            }
        }
        if !custom.isEmpty { SteamLog.event("[steam-record] custom-executables app=\(app.appID) custom=\(custom.count)") }
        try AppManifestWriter.writeManifest(
            appID: app.appID, name: app.name, installDir: folderName, buildID: app.branchBuildID,
            steamID: accountID, sizeOnDisk: prepared.totalUncompressed,
            steamAppsPath: recordRoot.path, installedDepots: own,
            sharedDepots: shared.map { ($0.depotID, Int(owners[UInt32($0.depotID)]!)) },
            customExecutables: custom, language: app.gameLanguage, betaKey: app.branch)
        if !shared.isEmpty {
            var written = 0, skipped = 0
            for ownerID in Set(owners.values).sorted() {
                let depots = shared.filter { owners[UInt32($0.depotID)] == ownerID }
                guard !depots.isEmpty else { continue }
                // The owner keeps its own installdir, as in the record Valve's
                // client writes for it ("Shared Only"); the files stay in this
                // app's folder. Skipping owners with another folder left GTA V
                // Enhanced's owner 1899670 (installdir RGLSC) without the depot,
                // and every launch failed with "required app 1899670 not ready".
                guard let owner = app.sharedOwners[ownerID] else {
                    skipped += 1; continue
                }
                let ownerFolder = SteamInstallFiles.safeFolderName(owner.installDir)
                let name = "appmanifest_\(ownerID).acf"
                let old = steamApps.appendingPathComponent(name), next = recordRoot.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: old.path) { try FileManager.default.copyItem(at: old, to: next) }
                publication.files.append((next, old))
                try AppManifestWriter.mergeOwnerManifest(ownerAppID: ownerID, ownerName: owner.name, ownerBuildID: owner.buildID,
                                                         installDir: ownerFolder.isEmpty ? folderName : ownerFolder,
                                                         steamID: accountID, steamAppsPath: recordRoot.path,
                                                         depots: depots, language: app.gameLanguage)
                written += 1
            }
            SteamLog.event("[steam-shared-record] app=\(app.appID) shared=\(shared.count) owners-written=\(written) owners-skipped=\(skipped)")
        }
        let name = "appmanifest_\(app.appID).acf"
        publication.files.append((recordRoot.appendingPathComponent(name), steamApps.appendingPathComponent(name)))
        if region.strict { try checkSession(probeAccount) }
        try await Self.publish(publication, in: journalDir, plans: plans)
        Self.markComplete(appID: app.appID, steamApps: steamApps)
        SteamLog.event("[steam-depot] install complete app=\(app.appID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        completed = true
        return installURL
    }

    /// A sibling GID may remain after a completed update. Keep the bytes
    /// available for later repairs, without showing a phantom paused install.
    private static func markComplete(appID: UInt32, steamApps: URL) {
        let dir = steamApps.appendingPathComponent("downloading/\(appID)", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? Data().write(to: dir.appendingPathComponent(".madeira-complete"), options: .atomic)
    }

    /// Whether a previous attempt left resumable progress for this app.
    nonisolated static func hasPartialDownload(appID: UInt32, steamApps: URL) -> Bool {
        let dir = steamApps.appendingPathComponent("downloading/\(appID)", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".madeira-complete").path),
           SteamInstallFiles.buildID(appID: Int(appID), steamApps: steamApps) != nil { return false }
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains {
            $0.hasSuffix(".journal") || ($0.hasPrefix("depot_") && $0.hasSuffix(".parts"))
        }
    }

    // MARK: - Plan

    struct DepotPlan: Sendable {
        let depotID: UInt32
        let manifestGID: UInt64
        let key: Data
        let manifest: DepotManifest
        let hosts: [String]
        let auth: [String: String]
        var regional: [String] = []
        var mainland: MainlandPool?
        var allowHTTPToken = false
        var checkAccount: (@MainActor @Sendable () async throws -> Void)?
        var grants: MainlandGrants?
        var strict = false
        var deferredOwner: UInt32?
        var exclusion: String?
        let declaredSize: UInt64
        let health: ContentHostHealth
        /// The folder the depot's files go to: the game's, or for a
        /// redistributable its owner app's.
        let installURL: URL
    }

    struct WorkItem: Sendable {
        let file: Int
        let chunk: Int
        var key: UInt64 { UInt64(file) << 32 | UInt64(chunk) }
    }

    /// Files are staged on the same volume as the final install. Keep the
    /// previous files until every replacement and the last record have landed.
    struct Publication: Sendable {
        var files: [(URL, URL)] = []
        var directories = Set<URL>()

        // Don't rehash a verified installation, but fail closed if anything
        // replaced or edited it during a long download.
        struct Stamp: Equatable, Sendable {
            let inode: UInt64, size: Int64, seconds: Int, nanos: Int
            init(_ info: stat) {
                inode = UInt64(info.st_ino)
                size = Int64(info.st_size)
                #if canImport(Darwin)
                let modified = info.st_mtimespec
                #else
                let modified = info.st_mtim
                #endif
                seconds = modified.tv_sec
                nanos = modified.tv_nsec
            }
        }
        var verified: [String: Stamp] = [:]

        // Paths are relative to steamapps so recovery survives remounts and
        // container moves. The stage disappearing records a completed rename.
        private struct Move: Codable {
            let stage: String
            let target: String
            let existed: Bool
        }

        private static func root(_ journal: URL) -> URL {
            var base = journal.deletingLastPathComponent().deletingLastPathComponent()
            if journal.deletingLastPathComponent().lastPathComponent == "madeira", base.lastPathComponent == "downloads" { base.deleteLastPathComponent(); base.deleteLastPathComponent() }
            return base
        }

        // Workshop updates a shared ACF via its main-actor callback. Snapshot
        // it immediately before the callback, after moving the item's files.
        private static func workshopRecord(_ journal: URL) throws -> URL? {
            guard journal.deletingLastPathComponent().lastPathComponent == "madeira",
                  let id = journal.lastPathComponent.split(separator: "_").first.flatMap({ UInt32($0) }) else { return nil }
            return try resolve("workshop/appworkshop_\(id).acf", below: root(journal))
        }

        private static func resolve(_ name: String, below root: URL) throws -> URL {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !name.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
            let url = root.appendingPathComponent(name)
            guard url.resolvingSymlinksInPath().standardizedFileURL.path ==
                    root.resolvingSymlinksInPath().appendingPathComponent(name).standardizedFileURL.path else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return url
        }

        private static func discard(_ backup: URL) throws {
            // Rename first: a kill during recursive removal must never cause
            // the next resume to roll back a successfully committed install.
            let trash = backup.deletingLastPathComponent().appendingPathComponent("discard-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: backup, to: trash)
            try? FileManager.default.removeItem(at: trash)
        }

        private static func rollback(_ backup: URL, journal: URL, original: [(URL, URL)]? = nil) throws {
            let fm = FileManager.default
            let file = backup.appendingPathComponent("moves.json")
            guard fm.fileExists(atPath: file.path) else {
                // Older versions left unmapped numbered backups. Never destroy them.
                if try fm.contentsOfDirectory(atPath: backup.path).isEmpty { try fm.removeItem(at: backup) }
                return
            }
            let moves = try JSONDecoder().decode([Move].self, from: Data(contentsOf: file))
            guard original == nil || original?.count == moves.count else { throw CocoaError(.fileReadCorruptFile) }
            let base = root(journal)
            if let record = try workshopRecord(journal) {
                let saved = backup.appendingPathComponent("workshop.acf")
                if fm.fileExists(atPath: saved.path) {
                    try Data(contentsOf: saved).write(to: record, options: .atomic)
                } else if fm.fileExists(atPath: backup.appendingPathComponent("workshop.absent").path),
                          fm.fileExists(atPath: record.path) {
                    try fm.removeItem(at: record)
                }
            }
            for (index, move) in moves.enumerated().reversed() {
                let old = backup.appendingPathComponent(String(index))
                if move.existed && !fm.fileExists(atPath: old.path) { continue }
                let stage: URL, target: URL
                if let original {
                    (stage, target) = original[index]
                } else {
                    (stage, target) = try recoveryPaths(move, journal: journal, base: base)
                }
                if !fm.fileExists(atPath: stage.path), fm.fileExists(atPath: target.path) {
                    try fm.createDirectory(at: stage.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: target, to: stage)
                }
                if move.existed { try fm.moveItem(at: old, to: target) }
            }
            try discard(backup)
        }

        private static func recoveryPaths(_ move: Move, journal: URL, base: URL) throws -> (URL, URL) {
            let parts = move.stage.split(separator: "/")
            let record = move.target.hasPrefix("appmanifest_") && move.target.hasSuffix(".acf") && !move.target.contains("/")
            guard parts.count == 2, (parts[0].hasPrefix("depot_") && parts[0].hasSuffix(".parts") && Int(parts[1]) != nil
                    || parts[0].hasPrefix("records-") && record && parts[1] == move.target),
                  record || move.target.hasPrefix("common/") || move.target.hasPrefix("workshop/content/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return (try resolve(move.stage, below: journal), try resolve(move.target, below: base))
        }

        // Startup probes can race a user-initiated resume. Claim a journal
        // for the entire transaction, including the Workshop record callback.
        private final class Claims: @unchecked Sendable {
            private let lock = NSLock()
            private var paths = Set<String>()
            func claim(_ path: String) throws {
                lock.lock()
                defer { lock.unlock() }
                guard paths.insert(path).inserted else { throw CocoaError(.fileWriteUnknown) }
            }
            func release(_ path: String) {
                lock.lock()
                paths.remove(path)
                lock.unlock()
            }
        }
        private static let claims = Claims()

        static func recover(in journal: URL) throws {
            let fm = FileManager.default
            guard fm.fileExists(atPath: journal.path) else { return }
            let key = journal.resolvingSymlinksInPath().path
            try claims.claim(key)
            defer { claims.release(key) }
            for name in try fm.contentsOfDirectory(atPath: journal.path) {
                guard UUID(uuidString: String(name.dropFirst(9))) != nil else { continue }
                if name.hasPrefix("rollback-") {
                    try rollback(resolve(name, below: journal), journal: journal)
                } else if name.hasPrefix("discard-") {
                    try? fm.removeItem(at: journal.appendingPathComponent(name))
                }
            }
        }

        func commit(in journal: URL, record: @MainActor @Sendable () throws -> Void) async throws {
            let fm = FileManager.default
            let key = journal.resolvingSymlinksInPath().path
            try Self.claims.claim(key)
            defer { Self.claims.release(key) }
            let backup = journal.appendingPathComponent("rollback-\(UUID().uuidString)")
            let prefix = Self.root(journal).path + "/"
            for (path, stamp) in verified {
                try Task.checkCancellation()
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      Stamp(info) == stamp else { throw SteamError.checksumMismatch }
            }
            let moves = try files.map { stage, target -> Move in
                try Task.checkCancellation()
                guard stage.path.hasPrefix(journal.path + "/"), target.path.hasPrefix(prefix),
                      fm.fileExists(atPath: stage.path) else { throw CocoaError(.fileWriteInvalidFileName) }
                let exists = fm.fileExists(atPath: target.path)
                if exists {
                    let type = try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType
                    guard type == .typeRegular else { throw CocoaError(.fileWriteInvalidFileName) }
                }
                return Move(stage: String(stage.path.dropFirst(journal.path.count + 1)),
                            target: String(target.path.dropFirst(prefix.count)), existed: exists)
            }
            try fm.createDirectory(at: backup, withIntermediateDirectories: true)
            try JSONEncoder().encode(moves).write(to: backup.appendingPathComponent("moves.json"), options: .atomic)
            do {
                for dir in directories {
                    try Task.checkCancellation()
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                for (index, pair) in files.enumerated() {
                    try Task.checkCancellation()
                    let (stage, target) = pair
                    if moves[index].existed {
                        try fm.moveItem(at: target, to: backup.appendingPathComponent(String(index)))
                    }
                    try fm.moveItem(at: stage, to: target)
                }
                try Task.checkCancellation()
                if let acf = try Self.workshopRecord(journal) {
                    if fm.fileExists(atPath: acf.path) {
                        try Data(contentsOf: acf).write(to: backup.appendingPathComponent("workshop.acf"), options: .atomic)
                    } else {
                        try Data().write(to: backup.appendingPathComponent("workshop.absent"), options: .atomic)
                    }
                }
                try await record()
                try Self.discard(backup)
            } catch {
                try Self.rollback(backup, journal: journal, original: files)
                throw error
            }
        }
    }

    private nonisolated static func publish(_ publication: Publication, in journal: URL, plans: [DepotPlan],
                                            record: @escaping @MainActor @Sendable () throws -> Void = {}) async throws {
        let task = Task.detached(priority: .userInitiated) {
            try await publication.commit(in: journal, record: record)
            cleanJournal(journal, plans: plans)
        }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private nonisolated static func verifyStaged(_ plans: [DepotPlan], _ prepared: Prepared) throws {
        SteamLog.event("[steam-verify] stage=begin depots=\(plans.count)")
        let began = SteamCDNLog.now
        for (index, plan) in plans.enumerated() {
            var verified = 0
            for (i, path) in prepared.paths[index].enumerated() where !path.isEmpty && prepared.publication.verified[path] == nil {
                try Task.checkCancellation()
                let file = plan.manifest.files[i]
                let sorted = file.chunks.indices.sorted { file.chunks[$0].offset < file.chunks[$1].offset }
                let scope = Verification(depot: plan.depotID, file: i, size: file.size, indices: sorted)
                _ = try checkFile(path, chunks: sorted.map { file.chunks[$0] }, whole: file.contentSHA, verification: scope)
                verified += 1
            }
            SteamLog.event("[steam-verify] depot=\(plan.depotID) files=\(verified) result=ok ms=\(SteamCDNLog.ms(began))")
        }
    }

    struct Verification {
        let depot: UInt32
        let file: Int
        let size: UInt64
        let indices: [Int]

        func failure(_ reason: String, _ chunk: Int? = nil) -> SteamError {
            let position = chunk.flatMap { indices.indices.contains($0) ? indices[$0] : nil } ?? -1
            SteamLog.event("[steam-verify] depot=\(depot) file=\(file) chunk=\(position) failure=\(reason)")
            return .checksumMismatch
        }
    }

    private nonisolated static func cleanJournal(_ journal: URL, plans: [DepotPlan]) {
        let fm = FileManager.default
        for plan in plans {
            let stem = "depot_\(plan.depotID)_\(plan.manifestGID)"
            for suffix in [".journal", ".verified.journal", ".parts"] {
                try? fm.removeItem(at: journal.appendingPathComponent(stem + suffix))
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: journal.path)) ?? []
            where name.hasPrefix("records-") && UUID(uuidString: String(name.dropFirst(8))) != nil {
            try? fm.removeItem(at: journal.appendingPathComponent(name))
        }
        if (try? fm.contentsOfDirectory(atPath: journal.path))?.isEmpty == true { try? fm.removeItem(at: journal) }
    }

    struct Prepared: Sendable {
        var publication = Publication()
        var seeds: [(source: URL, stage: URL, length: UInt64)] = []
        var paths: [[String]] = []       // per depot, per file: absolute path ("" = skipped)
        var existing: [[Bool]] = []      // per depot, per file: had content before this install
        var pending: [[WorkItem]] = []   // per depot: chunks still to fetch
        var journals: [URL] = []
        var totalBytes: UInt64 = 0
        var doneBytes: UInt64 = 0
        var totalUncompressed: UInt64 = 0
        var remainingUncompressed: UInt64 = 0
        var fileCount = 0
    }

    private nonisolated static func prepareFiles(plans: [DepotPlan], journalDir: URL) async throws -> Prepared {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            var result = try prepare(plans: plans, journalDir: journalDir)
            if let free = journalDir.freeSpace, free >= 0, UInt64(free) < result.remainingUncompressed {
                throw SteamError.insufficientDiskSpace(needed: result.remainingUncompressed, available: UInt64(free))
            }
            // Seed only changed files, after checking space. A shrinking
            // update never needs room for the old file's discarded tail.
            for seed in result.seeds {
                try Task.checkCancellation()
                let source = try FileHandle(forReadingFrom: seed.source)
                defer { try? source.close() }
                let output = try FileHandle(forWritingTo: seed.stage)
                defer { try? output.close() }
                var remaining = seed.length
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let bytes = try source.read(upToCount: Int(min(remaining, 1 << 20))), !bytes.isEmpty else { break }
                    try output.write(contentsOf: bytes)
                    remaining -= UInt64(bytes.count)
                }
            }
            result.seeds.removeAll()
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private nonisolated static func prepare(plans: [DepotPlan], journalDir: URL) throws -> Prepared {
        let fm = FileManager.default
        try Publication.recover(in: journalDir)
        var result = Prepared()
        var folded: [URL: [String: String]] = [:]   // per folder: lowercased relative dir -> first spelling
        // Folders made (or found) during this pass: a game with 50,000 files
        // shares a few thousand folders, and each check is a file system call.
        var madeFolders: Set<String> = []
        func makeFolder(_ url: URL) throws {
            guard madeFolders.insert(url.path).inserted else { return }
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let journalNames = Set(plans.map { "depot_\($0.depotID)_\($0.manifestGID).journal" })
        // A journal for an older manifest describes different file contents.
        for name in (try? fm.contentsOfDirectory(atPath: journalDir.path)) ?? [] where plans.first?.strict == false && name.hasSuffix(".journal") && !name.hasSuffix(".verified.journal") && !journalNames.contains(name) {
            try? fm.removeItem(at: journalDir.appendingPathComponent(name))
        }
        // Two depots can list the same file (a DLC or update depot replacing a
        // base file). Valve's client keeps the copy from the depot mounted
        // later. Without that rule both copies were written to one path; a
        // repair then checked each against the other's bytes and re-fetched
        // the earlier depot's chunks over the later one's, flipping the file
        // on every repair (Borderlands 2: the same 552 MB on each Repair, and
        // Steam's CEG step ending with 53, DataCorruption). Only the last
        // depot that lists a path writes it. A redistributable goes to its
        // owner's folder, so the same name there is another file.
        var lastOwner: [String: Int] = [:]
        for (index, plan) in plans.enumerated() {
            for file in plan.manifest.files where !file.isDirectory && file.flags & 0x200 == 0 {
                lastOwner[Self.overlapKey(file.filename, in: plan.installURL)] = index
            }
        }
        var overridden = 0
        for (planIndex, plan) in plans.enumerated() {
            try Task.checkCancellation()
            let strict = plan.strict
            let stem = "depot_\(plan.depotID)_\(plan.manifestGID)"
            let parts = journalDir.appendingPathComponent(stem + ".parts", isDirectory: true)
            let journalURL = journalDir.appendingPathComponent(stem + (strict ? ".verified.journal" : ".journal"))
            // Actual bytes decide resume. Start a bounded, per-attempt log
            // for newly downloaded chunks only, off the main actor.
            try? fm.removeItem(at: journalURL)
            do {
                try makeFolder(parts)
                var st = stat()
                guard lstat(parts.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
            }
            var paths: [String] = []
            var existing: [Bool] = []
            var pending: [WorkItem] = []
            paths.reserveCapacity(plan.manifest.files.count)
            for (fileIndex, file) in plan.manifest.files.enumerated() {
                try Task.checkCancellation()
                // A later depot lists this file too: its copy is the one installed.
                if !file.isDirectory, file.flags & 0x200 == 0,
                   let owner = lastOwner[Self.overlapKey(file.filename, in: plan.installURL)], owner != planIndex {
                    overridden += 1
                    paths.append(""); existing.append(false); continue
                }
                // Symlinks (flag 0x200) have no Windows meaning here; skip them.
                guard file.flags & 0x200 == 0,
                      let relative = SteamInstallFiles.safeRelativePath(file.filename, folded: &folded[plan.installURL, default: [:]]) else {
                    if file.flags & 0x200 == 0 { SteamLog.trace("rejected manifest path in depot \(plan.depotID)") }
                    paths.append(""); existing.append(false); continue
                }
                let target = plan.installURL.appendingPathComponent(relative)
                let canonical = target.resolvingSymlinksInPath().standardizedFileURL.path
                let parent = plan.installURL.deletingLastPathComponent().resolvingSymlinksInPath()
                let expected = parent.appendingPathComponent(plan.installURL.lastPathComponent).appendingPathComponent(relative)
                guard canonical == expected.standardizedFileURL.path else { throw CocoaError(.fileWriteInvalidFileName) }
                if file.isDirectory {
                    result.publication.directories.insert(target)
                    paths.append(""); existing.append(false); continue
                }
                result.fileCount += 1
                result.totalUncompressed += file.size
                let compressed = file.chunks.reduce(UInt64(0)) { $0 + UInt64($1.compressedSize) }
                result.totalBytes += compressed

                // Verify an installed candidate in place, including layout,
                // length and optional whole-file digest. Only changed files
                // need staging space, a second check and publication.
                var installed = stat()
                let present = lstat(target.path, &installed) == 0
                if present {
                    guard installed.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileWriteInvalidFileName) }
                    if UInt64(installed.st_size) == file.size, installed.st_nlink == 1 {
                        let sorted = file.chunks.indices.sorted { file.chunks[$0].offset < file.chunks[$1].offset }
                        let scope = Verification(depot: plan.depotID, file: fileIndex, size: file.size, indices: sorted)
                        do {
                            _ = try checkFile(target.path, chunks: sorted.map { file.chunks[$0] },
                                              whole: file.contentSHA, verification: scope)
                            result.publication.verified[target.path] = Publication.Stamp(installed)
                            result.doneBytes += compressed
                            paths.append(target.path); existing.append(false)
                            continue
                        } catch SteamError.checksumMismatch { /* repair below */ }
                    }
                }
                result.publication.directories.insert(target.deletingLastPathComponent())
                let url = parts.appendingPathComponent(String(fileIndex))
                var before = stat()
                let found = lstat(url.path, &before) == 0
                if found {
                    guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else {
                        throw CocoaError(.fileWriteInvalidFileName)
                    }
                }
                if !found || UInt64(before.st_size) != file.size { try sizeFile(url.path, to: file.size) }
                let seed = !found && present && installed.st_size > 0 && file.size > 0
                if seed {
                    result.seeds.append((target, url, min(file.size, UInt64(installed.st_size))))
                }
                result.publication.files.append((url, target))
                existing.append(seed || (found && before.st_size > 0))
                paths.append(url.path)
                for chunkIndex in file.chunks.indices {
                    pending.append(WorkItem(file: fileIndex, chunk: chunkIndex))
                }
                // ftruncate sets logical length without allocating the holes.
                var allocated = stat()
                guard lstat(url.path, &allocated) == 0 else { throw CocoaError(.fileReadUnknown) }
                let physical = UInt64(max(0, allocated.st_blocks)) * 512
                result.remainingUncompressed += file.size - min(file.size, UInt64(allocated.st_size), physical)
            }
            result.paths.append(paths)
            result.existing.append(existing)
            result.pending.append(pending)
            result.journals.append(journalURL)
        }
        if overridden > 0 {
            SteamLog.event("[steam-depot] overlap files=\(overridden) (a later depot's copy is installed, as Valve's client does)")
        }
        return result
    }

    /// One install path in one folder, compared as Windows compares names: any case, either slash.
    private nonisolated static func overlapKey(_ filename: String, in folder: URL) -> String {
        let path = filename.replacingOccurrences(of: "\\", with: "/").split(separator: "/").joined(separator: "/")
        return folder.standardizedFileURL.path.lowercased() + "\n" + path.lowercased()
    }

    /// Create or resize a file to its manifest length. Existing bytes below
    /// that length are kept so resumed and updated installs reuse them.
    private nonisolated static func sizeFile(_ path: String, to size: UInt64) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed("Cannot create a game file (errno \(errno)).") }
        defer { close(fd) }
        var info = stat()
        if fstat(fd, &info) == 0, UInt64(info.st_size) == size { return }
        guard ftruncate(fd, off_t(size)) == 0 else {
            throw SteamError.chunkDownloadFailed("Cannot size a game file (errno \(errno)).")
        }
    }

    // MARK: - Checking files on disk

    /// Checks every pending chunk of the files that had content before this
    /// install. Matching chunks are counted as done; `work`
    /// keeps only the chunks still to download.
    private func checkExisting(plans: [DepotPlan], prepared: Prepared, work: inout [[WorkItem]],
                               state: inout SteamDownloadProgress, report: (SteamDownloadProgress) -> Void) async throws {
        struct FileCheck: Sendable { let depot: Int; let file: Int; let path: String; let items: [WorkItem]; let chunks: [DepotManifest.ChunkEntry] }
        var checks: [FileCheck] = []
        for (index, plan) in plans.enumerated() {
            var byFile: [Int: [WorkItem]] = [:]
            for item in work[index] where prepared.existing[index][item.file] { byFile[item.file, default: []].append(item) }
            for (file, items) in byFile {
                let chunks = plan.manifest.files[file].chunks
                let sorted = items.sorted { chunks[$0.chunk].offset < chunks[$1.chunk].offset }
                checks.append(FileCheck(depot: index, file: file, path: prepared.paths[index][file], items: sorted,
                                        chunks: sorted.map { chunks[$0.chunk] }))
            }
        }
        guard !checks.isEmpty else { return }
        let total = checks.reduce(UInt64(0)) { $0 + $1.chunks.reduce(0) { $0 + UInt64($1.uncompressedSize) } }
        state.phase = .checking; state.checkTotal = total; state.checkDone = 0
        report(state)
        // A drive reached through iOS's user-space file system gains little from
        // more readers at once; this device's own storage takes more.
        let external = prepared.paths.joined().first { !$0.isEmpty }.map { $0.contains("/LiveFiles/") || $0.contains("/External/") } ?? false
        let width = external ? 2 : 4
        var bad: [[WorkItem]] = plans.map { _ in [] }
        var keepItems = work
        let started = Date()
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (FileCheck, [Bool]).self) { group in
            var next = 0
            func enqueue() {
                guard next < checks.count else { return }
                let check = checks[next]; next += 1
                group.addTask(priority: .userInitiated) { (check, try Self.checkFile(check.path, chunks: check.chunks)) }
            }
            for _ in 0..<min(width, checks.count) { enqueue() }
            for try await (check, results) in group {
                for (i, ok) in results.enumerated() {
                    let item = check.items[i], chunk = check.chunks[i]
                    state.checkDone += UInt64(chunk.uncompressedSize)
                    if ok {
                        state.doneBytes += UInt64(chunk.compressedSize)
                        state.reusedBytes += UInt64(chunk.compressedSize)
                    } else { bad[check.depot].append(item) }
                }
                if Date().timeIntervalSince(lastReport) >= 0.25 { lastReport = Date(); report(state) }
                enqueue()
            }
        }
        // Chunks not checked (new files) stay; checked ones stay only if they failed.
        for index in plans.indices {
            let checked = Set(checks.filter { $0.depot == index }.flatMap { $0.items.map(\.key) })
            let failed = Set(bad[index].map(\.key))
            keepItems[index] = work[index].filter { !checked.contains($0.key) || failed.contains($0.key) }
        }
        work = keepItems
        let seconds = max(Date().timeIntervalSince(started), 0.001)
        SteamLog.event("[steam-depot] check files=\(checks.count) read-mb=\(total >> 20) mb-per-s=\(Int(Double(total >> 20) / seconds)) readers=\(width) kept-bytes=\(state.reusedBytes) to-fetch-chunks=\(bad.reduce(0) { $0 + $1.count })")
        state.phase = .downloading
        report(state)
    }

    /// Whether Madeira is in the background (for the speed line).
    private static var inBackground: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }

    /// A previous build may have stopped before publication. Reuse only
    /// chunks proved by the new manifest, never old filenames or journal bits.
    private nonisolated static func recoverStaged(_ plan: DepotPlan, journal: URL, cache: URL,
                                                  paths: [String], pending: [WorkItem]) throws -> Set<UInt64> {
        let fm = FileManager.default
        let prefix = "depot_\(plan.depotID)_"
        let siblings = ((try? fm.contentsOfDirectory(atPath: journal.path)) ?? []).compactMap { name -> UInt64? in
            guard name.hasPrefix(prefix), name.hasSuffix(".parts"),
                  let gid = UInt64(name.dropFirst(prefix.count).dropLast(6)),
                  gid != plan.manifestGID, gid > 0, name == "\(prefix)\(gid).parts" else { return nil }
            return gid
        }
        guard !siblings.isEmpty else { return [] }
        struct Location {
            let index: Int
            let offset: UInt64
            let count: UInt32
        }
        var recovered = Set<UInt64>()
        for gid in siblings.sorted().reversed().prefix(4) {
            try Task.checkCancellation()
            let parts = journal.appendingPathComponent("\(prefix)\(gid).parts")
            var st = stat()
            guard lstat(parts.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  let (old, _) = verifiedManifest(in: cache, depot: plan.depotID, gid: gid, key: plan.key) else { continue }
            var locations = [Data: Location]()
            for (index, entry) in old.files.enumerated() where !entry.isDirectory && entry.flags & 0x200 == 0 {
                for chunk in entry.chunks {
                    locations[chunk.sha] = Location(index: index, offset: chunk.offset, count: chunk.uncompressedSize)
                }
            }
            for item in pending where !recovered.contains(item.key) {
                try Task.checkCancellation()
                let expected = plan.manifest.files[item.file].chunks[item.chunk]
                guard let source = locations[expected.sha], source.count == expected.uncompressedSize else { continue }
                let oldFile = parts.appendingPathComponent(String(source.index))
                let fd = open(oldFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { continue }
                defer { close(fd) }
                guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { continue }
                let count = Int(source.count)
                var data = Data(count: count)
                let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(source.offset)) }
                guard n == count, sha1(data) == expected.sha else { continue }
                try write(data, to: paths[item.file], offset: expected.offset)
                recovered.insert(item.key)
            }
            if recovered.count == pending.count { break }
        }
        return recovered
    }

    private func recoverPreviousBuild(plans: [DepotPlan], prepared: Prepared, work: inout [[WorkItem]],
                                      state: inout SteamDownloadProgress, report: (SteamDownloadProgress) -> Void) async throws {
        guard let cache = manifestCacheFolder else { return }
        for index in plans.indices where plans[index].strict && !work[index].isEmpty {
            let plan = plans[index], pending = work[index], paths = prepared.paths[index]
            let journal = prepared.journals[index].deletingLastPathComponent()
            let task = Task.detached(priority: .userInitiated) {
                try Self.recoverStaged(plan, journal: journal, cache: cache, paths: paths, pending: pending)
            }
            let recovered = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            guard !recovered.isEmpty else { continue }
            for item in pending where recovered.contains(item.key) {
                let bytes = UInt64(plan.manifest.files[item.file].chunks[item.chunk].compressedSize)
                state.doneBytes += bytes
                state.reusedBytes += bytes
            }
            work[index].removeAll { recovered.contains($0.key) }
            SteamLog.event("[steam-verify] depot=\(plan.depotID) recovered-previous=\(recovered.count)")
            report(state)
        }
    }

    /// Reads one file once, front to back in 16 MB blocks, and compares each
    /// chunk (sorted by offset) with its SHA-1. A missing or short file fails
    /// the chunks it cannot supply.
    private nonisolated static func checkFile(_ path: String, chunks: [DepotManifest.ChunkEntry],
                                               whole: Data? = nil, verification: Verification? = nil) throws -> [Bool] {
        var results = [Bool](repeating: false, count: chunks.count)
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if let verification { throw verification.failure("io-open") }
            if errno == ENOENT { return results }
            throw CocoaError(.fileReadUnknown)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            throw verification?.failure("io-stat") ?? SteamError.checksumMismatch
        }
        if let verification {
            guard UInt64(info.st_size) == verification.size else { throw verification.failure("size") }
            guard info.st_nlink == 1 else { throw verification.failure("io-link") }
        }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)
        var context = CC_SHA1_CTX()
        if whole != nil { CC_SHA1_Init(&context) }
        let blockSize = Int(min(UInt64(16 << 20), max(1, UInt64(info.st_size))))
        var block = [UInt8](repeating: 0, count: blockSize)
        var blockStart: UInt64 = 0, blockLength = 0
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        var position: UInt64 = 0
        for (i, chunk) in chunks.enumerated() {
            if i % 16 == 0 { try Task.checkCancellation() }
            let length = Int(chunk.uncompressedSize)
            guard chunk.sha.count == digest.count, length > 0, length <= blockSize,
                  chunk.offset <= UInt64(info.st_size), UInt64(length) <= UInt64(info.st_size) - chunk.offset else {
                if let verification { throw verification.failure("size", i) }
                continue
            }
            if let verification, chunk.offset != position { throw verification.failure("layout", i) }
            position = chunk.offset + UInt64(length)
            if chunk.offset < blockStart || position > blockStart + UInt64(blockLength) {
                blockStart = chunk.offset
                blockLength = 0
                let wanted = min(blockSize, Int(UInt64(info.st_size) - blockStart))
                // POSIX permits a short successful read. Keep filling from the
                // actual offset. Never feed missing bytes or stale data to SHA.
                while blockLength < wanted {
                    try Task.checkCancellation()
                    let n = block.withUnsafeMutableBytes {
                        pread(fd, $0.baseAddress! + blockLength, wanted - blockLength,
                              off_t(blockStart) + off_t(blockLength))
                    }
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else {
                        if let verification { throw verification.failure(n < 0 ? "io-read" : "io-short", i) }
                        throw CocoaError(.fileReadUnknown)
                    }
                    blockLength += n
                }
            }
            let start = Int(chunk.offset - blockStart)
            block.withUnsafeBytes { raw in
                _ = CC_SHA1(raw.baseAddress! + start, CC_LONG(length), &digest)
                if whole != nil { CC_SHA1_Update(&context, raw.baseAddress! + start, CC_LONG(length)) }
            }
            results[i] = Data(digest) == chunk.sha
            if let verification, !results[i] { throw verification.failure("chunk-sha1", i) }
        }
        if let verification, position != verification.size { throw verification.failure("layout") }
        if let whole {
            CC_SHA1_Final(&digest, &context)
            // A zero-length regular file with no chunks has exactly one
            // possible content. Canonicalize only its 20-byte zero sentinel
            // to SHA1(empty). A nonempty file must match the supplied digest.
            let empty = chunks.isEmpty && info.st_size == 0 && verification?.size == 0
            let expected = empty && whole == Data(repeating: 0, count: 20) ? sha1(Data()) : whole
            guard Data(digest) == expected else { throw verification?.failure("file-sha1") ?? SteamError.checksumMismatch }
        }
        return results
    }

    // MARK: - Chunks

    private nonisolated static func fetchChunk(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan, log: SteamCDNLog, peer: SteamPeerChunkSource? = nil,
                                               path: String, attempts: Int, seed: Int) async throws {
        if let pool = plan.mainland {
            return try await mainlandChunk(chunk, plan: plan, pool: pool, log: log, path: path)
        }
        if let peer, peer.serves(plan.depotID) {
            do {
                try await fetchChunkFromPeer(chunk, plan: plan, peer: peer, path: path)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if peer.failures < 3 { SteamLog.event("[steam-lan] chunk failed: \(Self.failureReason(error))") }
                if peer.recordFailure() {
                    SteamLog.event("[steam-lan] off after \(peer.failures) failures; content servers only")
                }
            }
        }
        log.inFlight(1)
        defer { log.inFlight(-1) }
        var lastError: Error = SteamError.chunkDownloadFailed("No content server responded.")
        // One preferred attempt. Always reserve the remaining tries for the
        // original HTTPS rotation. Stop probing broken edges for this install.
        let preferred = plan.health.preferred(plan.regional, seed: seed)
        for attempt in 0..<max(1, attempts) {
            try Task.checkCancellation()
            let order = plan.health.order(plan.hosts, seed: seed)
            let regional = attempt == 0 ? preferred : nil
            let index = max(0, attempt - (preferred == nil ? 0 : 1))
            let host = regional ?? order[index % order.count]
            let data: Data
            let received: (Data, CDNEndpoint)
            let began = SteamCDNLog.now
            do {
                if let regional {
                    received = try await RegionalChunkTransport.shared.fetch(origin: regional, depot: plan.depotID, chunk: chunk)
                } else {
                    let url = "\(host)/depot/\(plan.depotID)/chunk/\(chunk.shaHex)\(plan.auth[host] ?? "")"
                    received = try await download(url)
                }
                let encrypted = received.0
                data = try ContentDecryptor.processChunk(encryptedData: encrypted, depotKey: plan.key,
                                                             expectedCRC: chunk.crc,
                                                             expectedSize: Int(chunk.uncompressedSize))
                guard data.count == Int(chunk.uncompressedSize),
                      regional == nil || encrypted.count == Int(chunk.compressedSize),
                      sha1(data) == chunk.sha
                else { throw SteamError.checksumMismatch }
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                plan.health.recordFailure(host, reason: failureReason(error))
                if regional != nil {
                    log.failure("regional failed depot=\(plan.depotID) origin=\(CDNEndpoint.server(host)) fallback=https reason=\(failureReason(error))")
                    continue
                }
                log.failure("chunk failed depot=\(plan.depotID) origin=\(CDNEndpoint.server(host)) reason=\(failureReason(error)) attempt=\(attempt + 1) retry=\(attempt + 1 < attempts ? 1 : 0) ms=\(SteamCDNLog.ms(began))")
                if attempt + 1 < attempts { try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 400_000_000) }
                continue
            }
            // A verified chunk proves the CDN worked. Local I/O failures must
            // propagate without re-downloading it or penalizing the server.
            plan.health.recordSuccess(host)
            do { try write(data, to: path, offset: chunk.offset) }
            catch {
                log.failure("chunk failed depot=\(plan.depotID) reason=local-write retry=0")
                throw error
            }
            log.written(received.1, bytes: received.0.count, elapsedMS: SteamCDNLog.ms(began))
            return
        }
        throw lastError
    }

    /// One chunk from the PC's Steam client. Valve's client sends it decrypted
    /// and still compressed (`encrypted` false); the bytes are checked against
    /// the manifest's checksum and the chunk's SHA-1 before they are written.
    private nonisolated static func fetchChunkFromPeer(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan,
                                                       peer: SteamPeerChunkSource, path: String) async throws {
        let response = try await peer.fetch(depotID: plan.depotID, sha: chunk.sha)
        guard response.result == 1 else { throw SteamError.chunkDownloadFailed("The PC answered \(response.result).") }
        let expected = Int(chunk.uncompressedSize)
        let data: Data
        if response.encrypted {
            data = try ContentDecryptor.processChunk(encryptedData: response.data, depotKey: plan.key,
                                                     expectedCRC: chunk.crc, expectedSize: expected)
        } else {
            let raw = response.compressed || response.data.count != expected
                ? try ContentDecryptor.decompressChunk(compressedData: response.data, expectedSize: expected)
                : response.data
            if chunk.crc != 0, ContentDecryptor.adler32(raw) != chunk.crc { throw SteamError.checksumMismatch }
            data = raw
        }
        guard data.count == expected, sha1(data) == chunk.sha else { throw SteamError.checksumMismatch }
        try write(data, to: path, offset: chunk.offset)
        peer.recordSuccess(bytes: response.data.count)
    }

    private nonisolated static func sha1(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
        return Data(digest)
    }

    /// This run's instance ID in this device's remote-client status.
    private static let lanInstanceID = UInt64.random(in: 1...UInt64.max)

    /// A PC of this account on this network whose Steam client has the app,
    /// opened by Steam for it (SteamLANPeer). nil (content servers only) when
    /// the feature is off, no such PC answers, or Steam refuses.
    /// The build an earlier install recorded in `appmanifest_<appid>.acf`, 0 when none.
    private nonisolated static func installedBuild(appID: UInt32, steamApps: URL) -> UInt32 {
        let url = steamApps.appendingPathComponent("appmanifest_\(appID).acf")
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let range = text.range(of: #""buildid"\s+"([0-9]+)""#, options: .regularExpression) else { return 0 }
        return UInt32(String(text[range].filter(\.isNumber))) ?? 0
    }

    private func lanPeerSource(appID: UInt32, currentBuild: UInt32, depots: Set<UInt32>) async -> SteamPeerChunkSource? {
        guard SteamLANSetting.enabled else {
            SteamLog.event("[steam-lan] off (Settings › Steam › Downloads from PCs on this network)")
            return nil
        }
        let localID = SteamLANSetting.localClientID
        let lan = CMsgClientLogon.localIPv4()
        guard lan.ip != 0 else {
            SteamLog.event("[steam-lan] skip: no local network address")
            return nil
        }
        let lanText = Self.dotted(lan.ip)
        do {
            try await session.ensureConnected()
            let steamID = session.steamID
            let ownStatus = SteamLANPeer.statusPacket(clientID: localID, instanceID: Self.lanInstanceID, steamID: steamID,
                                                      hostname: "Madeira", lanIP: lanText)
            let relay = SteamLANRelay.shared
            relay.setOwn(clientID: localID, status: ownStatus)
            // Join the account's remote clients, as Valve's client does at sign-in;
            // the others answer through Steam with their statuses (SteamSession).
            try await session.sendServiceNotification(
                method: .remoteClientNotifyOnline,
                body: SteamLANPeer.onlineNotification(steamID: steamID, localClientID: localID, name: "Madeira"))
            try await session.sendServiceNotification(
                method: .remoteClientSendSteamBroadcastPacket,
                body: SteamLANPeer.steamBroadcast(steamID: steamID, clientID: localID, payload: ownStatus))
            // A discovery through Steam: the account's PCs answer with their
            // statuses the same way, addresses included.
            try await session.sendServiceNotification(
                method: .remoteClientSendSteamBroadcastPacket,
                body: SteamLANPeer.steamBroadcast(steamID: steamID, clientID: localID,
                                                  payload: SteamLANPeer.discoveryPacket(clientID: localID, sequence: 1)))

            // Candidates: the address set in Settings, then the account's PCs on
            // this network (the last one used first).
            var candidates: [(name: String, hosts: [String])] = []
            let fixed = SteamLANSetting.host
            if !fixed.isEmpty { candidates.append(("set in Settings", [fixed])) }
            for _ in 0..<6 {
                let found = relay.recent(excluding: localID).filter { $0.users.isEmpty || $0.users.contains(steamID) }
                if found.contains(where: { $0.addresses.contains { Self.sameNetwork($0, lan.ip) } }) || !fixed.isEmpty {
                    let last = SteamLANSetting.peerClientID
                    for status in found.filter({ $0.clientID == last }) + found.filter({ $0.clientID != last }) {
                        let hosts = status.addresses.filter { Self.sameNetwork($0, lan.ip) }
                        if !hosts.isEmpty { candidates.append((status.hostname, hosts)) }
                    }
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let lastHost = SteamLANSetting.lastHost
            if !lastHost.isEmpty, lastHost != fixed, Self.sameNetwork(lastHost, lan.ip),
               !candidates.contains(where: { $0.hosts.contains(lastHost) }) {
                candidates.append(("last used", [lastHost]))
            }
            guard !candidates.isEmpty else {
                SteamLog.event("[steam-lan] skip: no PC of this account on this network")
                return nil
            }
            SteamLog.event("[steam-lan] candidates=\(candidates.count)")

            for candidate in candidates {
                for host in candidate.hosts {
                    let report = await Task.detached(priority: .userInitiated) {
                        SteamLANPeer.discover(host: host, clientID: localID, status: ownStatus)
                    }.value
                    guard let status = report.status else {
                        SteamLog.event("[steam-lan] no answer")
                        continue
                    }
                    // current_build_id is the build this device has (0: none, or
                    // a resumed install of the same build). The PC denies its own
                    // build ("Content Version").
                    let body = SteamLANPeer.peerServerRequest(localClientID: localID, steamID: steamID, serverClientID: status.clientID,
                                                              appID: appID, buildID: currentBuild)
                    let reply = try await session.callServiceMethod(method: .requestPeerContentServer, body: body, timeout: 15)
                    let server = try SteamLANPeer.parsePeerServerResponse(reply)
                    let served = server.depots.isEmpty ? depots : server.depots.intersection(depots)
                    guard server.port != 0, server.accessToken != 0, !served.isEmpty else {
                        SteamLog.event("[steam-lan] peer did not open app=\(appID) (bytes=\(reply.count) depots=\(served.count))")
                        break
                    }
                    SteamLANSetting.peerClientID = status.clientID
                    let address = report.from.isEmpty ? host : report.from
                    SteamLANSetting.lastHost = address
                    SteamLog.event("[steam-lan] open app=\(appID) depots=\(served.sorted().map(String.init).joined(separator: ","))")
                    return SteamPeerChunkSource(host: address, port: server.port, appID: appID, depots: served, accessToken: server.accessToken,
                                                name: status.hostname)
                }
            }
            SteamLog.event("[steam-lan] skip: no PC on this network opened app=\(appID)")
            return nil
        } catch {
            SteamLog.event("[steam-lan] skip: request failed (\(Self.failureReason(error)))")
            return nil
        }
    }

    private nonisolated static func dotted(_ ip: UInt32) -> String {
        "\(ip >> 24).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    /// `address` is in this device's /24 (home networks): the PC's LAN address
    /// among its VPN and virtual adapters.
    private nonisolated static func sameNetwork(_ address: String, _ local: UInt32) -> Bool {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else { return false }
        return UInt32(bigEndian: parsed.s_addr) >> 8 == local >> 8
    }

    private nonisolated static func failureReason(_ error: Error) -> String {
        if let url = error as? URLError { return "url\(url.code.rawValue)" }
        if case RegionalRouteError.proxyBlocked = error { return "proxy" }
        if case RegionalRouteError.redirectBlocked = error { return "redirect" }
        if case RegionalRouteError.invalidURL = error { return "invalid-url" }
        if case SteamError.chunkDecodeFailed = error { return "decode" }
        if case SteamError.checksumMismatch = error { return "checksum" }
        if case SteamError.contentHTTP(let status) = error { return "http\(status)" }
        return "other"
    }

    private nonisolated static func write(_ data: Data, to path: String, offset: UInt64) throws {
        let fd = open(path, O_WRONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed("Cannot open a game file (errno \(errno)).") }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, raw.baseAddress! + written, raw.count - written, off_t(offset) + off_t(written))
                guard n > 0 else { throw SteamError.chunkDownloadFailed("Cannot write a game file (errno \(errno)).") }
                written += n
            }
        }
    }

    private nonisolated static func download(_ urlString: String, direct: Bool = false) async throws -> (Data, CDNEndpoint) {
        guard let url = URL(string: urlString) else { throw SteamError.chunkDownloadFailed("Invalid content URL.") }
        if !direct, url.scheme == "https", url.path.contains("/chunk/"), DualNetworkDownload.enabled {
            do {
                let data = try await DualNetworkDownload.fetch(url)
                return (data, CDNEndpoint(origin: "dual", host: CDNEndpoint.safeHost(url.host), scheme: "https", transport: "dual", remote: "hidden"))
            } catch { try Task.checkCancellation() }
        }
        let metrics = CDNRequestMetrics()
        if direct {
            guard url.scheme == "https" else { throw RegionalRouteError.invalidURL }
            try SteamRegionalCDN.checkDirect(url)
        }
        let http = direct ? directHTTP : Self.http
        let (data, response) = try await http.data(from: url, delegate: metrics)
        if direct {
            guard response.url == url else { throw RegionalRouteError.redirectBlocked }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw SteamError.contentHTTP((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            let endpoint = metrics.result(request: url, final: response.url)
            guard endpoint.remote != "proxy", endpoint.remote != "hidden" else { throw RegionalRouteError.proxyBlocked }
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
            throw SteamError.contentHTTP((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return (data, metrics.result(request: url, final: response.url))
    }

    struct MainlandPause: LocalizedError {
        let reason: String
        var errorDescription: String? {
            let message: String
            switch reason {
            case "busy": message = "另一项原生下载正在运行，请稍后继续。"
            case "no-route": message = "未找到符合条件的大陆节点，请检查下载地区和代理设置。"
            case "manifest": message = "没有可信清单缓存或可用的大陆清单节点。若仅返回 HTTP 节点，请确认已开启“允许大陆节点使用 HTTP 授权下载”。"
            case "http-auth": message = "此仓库需要受保护的传输。当前已关闭“允许大陆节点使用 HTTP 授权下载”，HTTP 节点不能接收授权令牌。"
            case "proxy": message = "检测到系统代理或非直连路径，已拦截大陆节点请求，请关闭代理后继续。"
            case "redirect": message = "大陆内容节点返回了异常跳转，已拦截，请检查网络环境后继续。"
            case "denied": message = "Steam 拒绝了内容授权，请检查许可。"
            case "expired": message = "Steam 返回的授权已过期，请检查系统时间后继续。"
            case "unconfirmed": message = "Steam 未明确确认此节点的授权。"
            case "network": message = "网络或 Steam 服务暂时不可用，请稍后继续。"
            case let value where value.hasPrefix("http-"):
                message = "大陆内容节点返回 HTTP \(value.dropFirst(5))，请稍后继续。"
            case "shared-metadata": message = "缺少共享仓库的安装信息。"
            case "direct-file": message = "工坊直链缺少可核实的大陆内容来源。"
            case "probe": message = "单块验证仅适用于游戏。请切回大陆下载模式后继续工坊下载。"
            case "integrity": message = "清单或内容校验未通过。"
            default: message = "大陆节点传输失败，请检查网络和代理后继续。"
            }
            return "下载已暂停。\(message) 原进度保留。"
        }
        init(_ log: SteamCDNLog?, _ reason: String) {
            self.reason = reason
            log?.event("mainland pause reason=\(reason) fallback=none progress=preserved")
        }
    }

    private enum GrantFailure: String, Error {
        case denied, expired, unconfirmed, network
        case protected = "http-auth"

        static func check(_ result: Int32, present: Bool) throws {
            guard present else { throw unconfirmed }
            switch result {
            case 1: return
            case 3, 10, 16, 20, 22, 48, 84: throw network
            case 15, 24, 27: throw denied
            default: throw unconfirmed
            }
        }
    }

    /// One instance per plan. The closure binds the account, owning app, depot
    /// and installation. Never share even a negative result with another plan.
    @MainActor final class MainlandGrants {
        struct Grant: Sendable {
            let id = UUID()
            let query: String
            let until: Date
        }
        private let request: (String) async throws -> Grant
        private let refreshCooldown: TimeInterval
        private let clock: @Sendable () -> TimeInterval
        private var current = [String: Grant]()
        private var pending = [String: Task<Grant, Error>]()
        private var failed = [String: GrantFailure]()
        private var lastRefreshed = [String: TimeInterval]()

        init(refreshCooldown: TimeInterval = 30,
             clock: @escaping @Sendable () -> TimeInterval = { SteamCDNLog.now },
             request: @escaping (String) async throws -> Grant) {
            self.refreshCooldown = refreshCooldown
            self.clock = clock
            self.request = request
        }

        func get(_ origin: String, rejecting prior: (Grant, Int)? = nil, stage: String) async throws -> Grant {
            try Task.checkCancellation()
            if let failure = failed[origin] { throw failure }
            if let grant = current[origin] {
                if let (previous, status) = prior, previous.id == grant.id {
                    // A delayed 403 for an old generation must not evict its replacement.
                    let now = clock()
                    if let last = lastRefreshed[stage + origin], now - last < refreshCooldown {
                        throw SteamError.contentHTTP(status)
                    }
                    lastRefreshed[stage + origin] = now
                } else if grant.until > Date() { return grant }
                current[origin] = nil
            }
            let job: Task<Grant, Error>
            if let inflight = pending[origin] {
                job = inflight
            } else {
                job = Task { @MainActor in
                    defer { self.pending[origin] = nil }
                    for attempt in 0...1 {
                        do {
                            let grant = try await self.request(origin)
                            try Task.checkCancellation()
                            guard grant.until > Date() else { throw GrantFailure.expired }
                            self.current[origin] = grant
                            return grant
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            let failure = error as? GrantFailure ?? .network
                            if attempt == 0 && (failure == .expired || failure == .network) {
                                try await Task.sleep(nanoseconds: 200_000_000)
                                continue
                            }
                            self.failed[origin] = failure
                            throw failure
                        }
                    }
                    throw GrantFailure.network
                }
                pending[origin] = job
            }
            // All waiters belong to the same structured transfer group.
            let grant = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            guard grant.until > Date() else { throw GrantFailure.expired }
            return grant
        }
    }

    private func mainlandGrant(account: UInt64, app: UInt32, depot: UInt32, origin: String,
                               allowHTTPToken: Bool = false, log: SteamCDNLog) async throws -> MainlandGrants.Grant {
        let host = CDNEndpoint.server(origin)
        let tls = origin == "https://\(host)"
        guard SteamRegionalCDN.domains.contains(host), tls || origin == "http://\(host)" else {
            throw GrantFailure.unconfirmed
        }
        var e = ProtobufEncoder()
        e.writeUInt32(fieldNumber: 1, value: depot)
        e.writeString(fieldNumber: 2, value: host)
        e.writeUInt32(fieldNumber: 3, value: app)
        try checkSession(account)
        let reply = try await session.callServiceMethodWithPresence(method: .getCDNAuthToken, body: e.data, timeout: 10)
        try checkSession(account)
        let exact = Self.explicitEmpty(reply.body)
        let result = reply.hasEResult ? String(reply.eresult) : "missing"
        log.regionalAuth(depot: depot, host: host, fields:
            "on-demand=1 tls=\(tls ? 1 : 0) http-token=\(allowHTTPToken ? 1 : 0) eresult=\(result) \(RegionalAuthObservation(reply.body).fields(exact: exact))")
        try GrantFailure.check(reply.eresult, present: reply.hasEResult)
        guard reply.body.count <= 65536 else { throw GrantFailure.unconfirmed }
        if exact { return .init(query: "", until: Date().addingTimeInterval(60)) }
        var d = ProtobufDecoder(Data(reply.body)), token: String?, expiry: UInt32?
        do {
            while let t = try d.readTag() {
                switch (t.fieldNumber, t.wireType) {
                case (1, .lengthDelimited) where token == nil: token = try d.readString()
                case (2, .varint) where expiry == nil:
                    guard let n = UInt32(exactly: try d.readVarint()) else { throw GrantFailure.unconfirmed }
                    expiry = n
                default: throw GrantFailure.unconfirmed
                }
            }
        } catch { throw GrantFailure.unconfirmed }
        guard let token, !token.isEmpty else { throw GrantFailure.unconfirmed }
        guard tls || allowHTTPToken else { throw GrantFailure.protected }
        guard token.utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 && $0 != 92 }) else {
            throw GrantFailure.unconfirmed
        }
        let now = Date()
        let until: Date
        if let expiry, expiry > 0 {
            let rawExpiry = Date(timeIntervalSince1970: Double(expiry))
            guard rawExpiry > now else { throw GrantFailure.expired }
            until = min(rawExpiry, max(now.addingTimeInterval(10), rawExpiry.addingTimeInterval(-60)))
        } else {
            until = now.addingTimeInterval(60)
        }
        let query = token.hasPrefix("?") ? token :
            token.hasPrefix("&") ? "?" + token.dropFirst() : token.contains("=") ? "?" + token : "?auth=" + token
        guard query.count > 1, SteamRegionalCDN.isValidQueryFragment(query) else { throw GrantFailure.unconfirmed }
        return .init(query: query, until: until)
    }

    private nonisolated static func explicitEmpty(_ body: Data) -> Bool {
        [Data([10,0]), Data([10,0,16,0]), Data([16,0,10,0])].contains(body)
    }

    private nonisolated static func validateLayout(_ manifest: DepotManifest,
                                                   metadata: SteamRegionalCDN.ManifestMetadata? = nil) throws {
        var names = Set<String>(), folded = [String: String]()
        var nonSymlinkOriginal: UInt64 = 0
        var totalCompressed: UInt64 = 0
        var uniqueCompressed: UInt64 = 0
        var uniqueShas = Set<Data>()
        guard !manifest.files.isEmpty else { throw SteamError.invalidMessage }
        for file in manifest.files where file.flags & 0x200 == 0 {
            guard let path = SteamInstallFiles.safeRelativePath(file.filename, folded: &folded),
                  !file.filename.hasPrefix("/"), names.insert(path.lowercased()).inserted else { throw SteamError.invalidMessage }
            nonSymlinkOriginal &+= file.size
            if file.isDirectory { continue }
            var position: UInt64 = 0
            for chunk in file.chunks.sorted(by: { $0.offset < $1.offset }) {
                guard chunk.offset == position, chunk.sha.count == 20, chunk.compressedSize % 16 == 0,
                      (32...8388608).contains(chunk.compressedSize), (1...8388608).contains(chunk.uncompressedSize)
                else { throw SteamError.checksumMismatch }
                position += UInt64(chunk.uncompressedSize)
                totalCompressed &+= UInt64(chunk.compressedSize)
                if uniqueShas.insert(chunk.sha).inserted {
                    uniqueCompressed &+= UInt64(chunk.compressedSize)
                }
            }
            guard position == file.size else { throw SteamError.checksumMismatch }
        }
        if let meta = metadata {
            if let orig = meta.diskOriginal, orig > 0 {
                guard orig == manifest.totalUncompressedSize || orig == nonSymlinkOriginal else {
                    throw SteamError.checksumMismatch
                }
            }
            if let comp = meta.diskCompressed, comp > 0 {
                guard comp == uniqueCompressed || comp == totalCompressed else {
                    throw SteamError.checksumMismatch
                }
            }
            if let unique = meta.uniqueChunks, unique > 0 {
                guard unique == UInt32(uniqueShas.count) else {
                    throw SteamError.checksumMismatch
                }
            }
        }
    }

    private nonisolated static func parseStrictManifest(_ raw: Data, depotID: UInt32, manifestGID: UInt64,
                                                        key: Data) throws -> (DepotManifest, Data) {
        let payload = raw.starts(with: [0x50, 0x4B]) ? try unzipSingleFile(raw) : raw
        guard let meta = try SteamRegionalCDN.parseMetadata(payload, depot: depotID, gid: manifestGID) else {
            throw SteamError.checksumMismatch
        }
        let manifest = try DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: payload,
                                               depotKey: key, strictFilenames: meta.filenamesEncrypted)
        try validateLayout(manifest, metadata: meta)
        return (manifest, payload)
    }

    private func ordinaryPlan(_ directory: Directory, manifest: DepotManifest, key: Data, owner: UInt32,
                              app: UInt32, exclusion: String?, target: URL, size: UInt64,
                              log: SteamCDNLog, health: ContentHostHealth) async -> DepotPlan {
        let depot = manifest.depotID
        let pool = Array(directory.hosts.prefix(hostPoolSize))
        var regional: [String] = []
        if !directory.regional.isEmpty {
            if exclusion == nil && !manifest.files.contains(where: { $0.flags & DepotManifest.customExecutableFlag != 0 }) {
                regional = await approvedOrigins(directory.regional, appID: app, depot: depot, log: log)
            } else {
                log.detail("regional depot=\(depot) fallback=https reason=\(exclusion ?? "custom-executable")")
            }
        }
        let auth = await cdnAuthFragments(log: log, depotID: depot, appID: owner, hosts: pool)
        return DepotPlan(depotID: depot, manifestGID: manifest.manifestGID, key: key, manifest: manifest,
                         hosts: pool, auth: auth, regional: regional, declaredSize: size, health: health, installURL: target)
    }

    private func keepCustom(_ manifest: DepotManifest, payload: Data) throws {
        if let depotCache, manifest.files.contains(where: { $0.flags & DepotManifest.customExecutableFlag != 0 }) {
            try FileManager.default.createDirectory(at: depotCache, withIntermediateDirectories: true)
            try payload.write(to: depotCache.appendingPathComponent("\(manifest.depotID)_\(manifest.manifestGID).manifest"), options: .atomic)
        }
    }

    /// Only a verified modern manifest can suppress directory discovery.
    /// The raw Valve copy by itself provides no authentication.
    private func trustedManifest(depot: UInt32, gid: UInt64, key: Data) async -> (DepotManifest, Data)? {
        guard let cache = manifestCacheFolder else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.verifiedManifest(in: cache, depot: depot, gid: gid, key: key)
        }.value
    }

    private nonisolated static func verifiedManifest(in cache: URL, depot: UInt32, gid: UInt64,
                                                     key: Data) -> (DepotManifest, Data)? {
        let file = cache.appendingPathComponent(manifestCacheName(depotID: depot, manifestGID: gid, key: key))
        guard let tag = try? Data(contentsOf: file.appendingPathExtension("hmac")), tag.count == 32,
              let payload = try? Data(contentsOf: file, options: .mappedIfSafe),
              tag == SteamRegionalCDN.tag(payload, depot: depot, gid: gid, key: key),
              let meta = try? SteamRegionalCDN.parseMetadata(payload, depot: depot, gid: gid),
              let manifest = try? DepotManifest.parse(depotID: depot, manifestGID: gid, data: payload,
                                                       depotKey: key, strictFilenames: meta.filenamesEncrypted),
              (try? validateLayout(manifest, metadata: meta)) != nil else { return nil }
        return (manifest, payload)
    }

    private func mainlandPlan(_ directory: Directory, account: UInt64, app: UInt32, depot: UInt32,
                              gid: UInt64, key: Data, branch: String?, allowHTTP: Bool,
                              allowHTTPToken: Bool, target: URL,
                              log: SteamCDNLog, health: ContentHostHealth,
                              verified: DepotManifest? = nil) async throws -> DepotPlan {
        try checkSession(account)
        guard account != 0, app > 0, depot > 0, gid > 0, key.count == 32, let pool = directory.mainland else {
            throw MainlandPause(log, "integrity")
        }
        let origins = directory.regional.filter { origin in
            let host = CDNEndpoint.server(origin)
            return directory.rows.filter { $0.address == host }.allSatisfy { $0.rejection(app: app) == nil }
        }
        guard !origins.isEmpty else { throw MainlandPause(log, "no-route") }
        let tls = origins.filter { $0.hasPrefix("https://") }
        let plain = origins.filter { $0.hasPrefix("http://") }
        let grants = MainlandGrants { [self] origin in
            guard origins.contains(origin), allowHTTPToken || allowHTTP || tls.contains(origin) else { throw GrantFailure.unconfirmed }
            return try await mainlandGrant(account: account, app: app, depot: depot, origin: origin,
                                           allowHTTPToken: allowHTTPToken, log: log)
        }
        let file = manifestCacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depot, manifestGID: gid, key: key))
        let cached = verified == nil ? await trustedManifest(depot: depot, gid: gid, key: key) : nil
        try checkSession(account)
        log.event("mainland plan depot=\(depot) cache=\(cached == nil && verified == nil ? "miss-or-invalid" : "hit") https=\(tls.count) auth-policy=on-demand fallback=none lan=off http=\(plain.count) http-token=\(allowHTTPToken ? 1 : 0)")
        var result = cached
        if cached != nil { manifestStats.cached += 1 }
        else if verified == nil {
            guard !tls.isEmpty || (allowHTTPToken && !plain.isEmpty) else { throw MainlandPause(log, "manifest") }
            var tried = Set<String>(), reason = "network"
            let scope = "manifest-\(app)-\(depot)-"
            var cachedCode: (value: UInt64, deadline: TimeInterval)?
            var refreshedCode = false
            func nextManifestOrigin() -> String? {
                if !tls.isEmpty, let origin = pool.select(tls, scope: scope, skipping: tried) { return origin }
                if allowHTTPToken, !plain.isEmpty, let origin = pool.select(plain, scope: scope, skipping: tried) { return origin }
                return nil
            }
            while let origin = nextManifestOrigin() {
                tried.insert(origin)
                if tried.count > 1 { try await Task.sleep(nanoseconds: UInt64(tried.count - 1) * 150_000_000) }
                try checkSession(account)
                let start = SteamCDNLog.now
                do {
                    var grant = try await grants.get(origin, stage: scope)
                    let raw: Data, endpoint: CDNEndpoint
                    while true {
                        let code: UInt64
                        if let saved = cachedCode, saved.deadline > SteamCDNLog.now {
                            code = saved.value
                        } else {
                            // A request code is issued for a manifest, independent of the CDN.
                            // A different edge cannot fix a CM refusal.
                            do {
                                code = try await manifestRequestCode(log: log, depotID: depot, appID: app,
                                    manifestGID: gid, branch: branch, account: account)
                            } catch {
                                try checkSession(account)
                                if error is CancellationError { throw error }
                                throw MainlandPause(log, Self.classify(error))
                            }
                            cachedCode = (code, SteamCDNLog.now + 240)
                        }
                        let suffix = code == 0 ? "" : "/\(code)"
                        if grant.until <= Date() { grant = try await grants.get(origin, stage: scope) }
                        try checkSession(account)
                        do {
                            let fetched: (Data, CDNEndpoint)
                            if origin.hasPrefix("https://") {
                                fetched = try await Self.download("\(origin)/depot/\(depot)/manifest/\(gid)/5\(suffix)\(grant.query)", direct: true)
                                guard fetched.0.count <= RegionalManifestTransport.maxBytes else { throw SteamError.checksumMismatch }
                            } else {
                                fetched = try await RegionalManifestTransport.shared.fetch(
                                    origin: origin, depot: depot, gid: gid, requestCode: code, query: grant.query)
                            }
                            guard fetched.1.host == CDNEndpoint.server(origin) else { throw RegionalRouteError.redirectBlocked }
                            guard !["proxy", "hidden"].contains(fetched.1.remote) else { throw RegionalRouteError.proxyBlocked }
                            (raw, endpoint) = fetched
                            break
                        } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && !refreshedCode {
                            try checkSession(account)
                            refreshedCode = true
                            cachedCode = nil
                            log.detail("mainland manifest refresh depot=\(depot) status=\(status)")
                            grant = try await grants.get(origin, rejecting: (grant, status), stage: scope)
                        }
                    }
                    let parse = SteamCDNLog.now
                    result = try await Task.detached(priority: .userInitiated) {
                        try Self.parseStrictManifest(raw, depotID: depot, manifestGID: gid, key: key)
                    }.value
                    pool.succeeded(origin)
                    manifestStats.fetched += 1
                    manifestStats.bytes += raw.count
                    manifestStats.fetchSeconds += parse - start
                    manifestStats.parseSeconds += SteamCDNLog.now - parse
                    log.manifest(endpoint, depot: depot, bytes: raw.count, fetchMS: Int((parse-start)*1000), parseMS: SteamCDNLog.ms(parse))
                    break
                } catch {
                    try checkSession(account)
                    if error is CancellationError { throw CancellationError() }
                    if let stop = error as? MainlandPause { throw stop }
                    reason = Self.classify(error)
                    pool.failed(origin, scope: scope, reason: reason)
                    log.failure("mainland manifest failed depot=\(depot) host=\(CDNEndpoint.server(origin)) reason=\(reason)")
                }
            }
            if result == nil { throw MainlandPause(log, reason) }
        }
        try checkSession(account)
        guard let manifest = verified ?? result?.0 else { throw MainlandPause(log, "manifest") }
        let custom = manifest.files.contains { $0.flags & DepotManifest.customExecutableFlag != 0 }
        if cached == nil, let file, let payload = result?.1 {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.write(to: file, options: .atomic)
                try SteamRegionalCDN.tag(payload, depot: depot, gid: gid, key: key).write(to: file.appendingPathExtension("hmac"), options: .atomic)
            } catch { log.detail("mainland cache-write failed depot=\(depot)") }
        }
        if let payload = result?.1 { try keepCustom(manifest, payload: payload) }
        let routes = (allowHTTPToken || (allowHTTP && !custom)) ? origins : tls
        return DepotPlan(depotID: depot, manifestGID: gid, key: key, manifest: manifest, hosts: routes, auth: [:],
                         mainland: pool, allowHTTPToken: allowHTTPToken, checkAccount: { [self] in
                             try Task.checkCancellation()
                             if session.steamID == 0 { try await session.ensureConnected() }
                             try checkSession(account)
                         }, grants: grants, strict: true, declaredSize: manifest.totalUncompressedSize, health: health, installURL: target)
    }

    private nonisolated static func classify(_ error: Error) -> String {
        switch error {
        case let failure as GrantFailure: return failure.rawValue
        case RegionalRouteError.proxyBlocked: return "proxy"
        case RegionalRouteError.redirectBlocked: return "redirect"
        case RegionalRouteError.invalidURL: return "integrity"
        case SteamError.contentHTTP(let status) where (100...599).contains(status): return "http-\(status)"
        case SteamError.checksumMismatch, SteamError.chunkDecodeFailed, SteamError.decryptionFailed,
             SteamError.decompressionFailed, SteamError.invalidMessage, SteamError.manifestFetchFailed: return "integrity"
        default: return "network"
        }
    }

    private nonisolated static func isTransientMainlandFailure(_ reason: String?) -> Bool {
        guard let reason else { return false }
        return ["network", "http-408", "http-429", "http-500", "http-502", "http-503", "http-504"].contains(reason)
    }

    private nonisolated static func mainlandChunk(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan,
                                                   pool: MainlandPool, log: SteamCDNLog, path: String) async throws {
        log.inFlight(1)
        defer { log.inFlight(-1) }
        guard let grants = plan.grants, !plan.hosts.isEmpty else { throw MainlandPause(log, "http-auth") }
        let scope = "chunk-\(plan.depotID)-\(plan.manifestGID)-"
        let tlsOrigins = plan.hosts.filter { $0.hasPrefix("https://") }
        let plainOrigins = plan.hosts.filter { $0.hasPrefix("http://") }
        func nextOrigin(skipping tried: Set<String>) -> String? {
            if !tlsOrigins.isEmpty, let origin = pool.select(tlsOrigins, scope: scope, skipping: tried) { return origin }
            if !plainOrigins.isEmpty, let origin = pool.select(plainOrigins, scope: scope, skipping: tried) { return origin }
            return nil
        }
        let maxWaitRounds = 3
        let maxWaitBudget: TimeInterval = 15
        var waitRounds = 0
        var waited: TimeInterval = 0
        var reason: String?
        while true {
            var tried = Set<String>()
            while let origin = nextOrigin(skipping: tried) {
                tried.insert(origin)
                if tried.count > 1 { try await Task.sleep(nanoseconds: UInt64(tried.count - 1) * 150_000_000) }
                try await plan.checkAccount?()
                let start = SteamCDNLog.now
                let received: (Data, CDNEndpoint), plain: Data
                do {
                    let grant = try await grants.get(origin, stage: scope)
                    try await plan.checkAccount?()
                    guard grant.until > Date() else { throw GrantFailure.expired }
                    func fetchOnce(_ active: MainlandGrants.Grant) async throws -> (Data, CDNEndpoint) {
                        if origin.hasPrefix("https://") {
                            return try await download("\(origin)/depot/\(plan.depotID)/chunk/\(chunk.shaHex)\(active.query)", direct: true)
                        } else {
                            if !plan.allowHTTPToken && !active.query.isEmpty { throw GrantFailure.protected }
                            return try await RegionalChunkTransport.shared.fetch(origin: origin, depot: plan.depotID,
                                                                                 chunk: chunk, query: active.query)
                        }
                    }
                    do {
                        received = try await fetchOnce(grant)
                    } catch SteamError.contentHTTP(let status) where status == 401 || status == 403 {
                        try await plan.checkAccount?()
                        log.detail("mainland chunk refresh depot=\(plan.depotID) status=\(status)")
                        let fresh = try await grants.get(origin, rejecting: (grant, status), stage: scope)
                        try await plan.checkAccount?()
                        guard fresh.until > Date() else { throw GrantFailure.expired }
                        received = try await fetchOnce(fresh)
                    }
                    guard received.1.host == CDNEndpoint.server(origin) else { throw RegionalRouteError.redirectBlocked }
                    guard !["proxy", "hidden"].contains(received.1.remote) else { throw RegionalRouteError.proxyBlocked }
                    guard received.0.count == Int(chunk.compressedSize) else { throw SteamError.checksumMismatch }
                    plain = try ContentDecryptor.processChunk(encryptedData: received.0, depotKey: plan.key,
                        expectedCRC: chunk.crc, expectedSize: Int(chunk.uncompressedSize))
                    guard plain.count == Int(chunk.uncompressedSize), sha1(plain) == chunk.sha else { throw SteamError.checksumMismatch }
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw CancellationError() }
                    try await plan.checkAccount?()
                    let failure = classify(error)
                    reason = failure
                    pool.failed(origin, scope: scope, reason: failure)
                    log.failure("mainland chunk failed depot=\(plan.depotID) host=\(CDNEndpoint.server(origin)) reason=\(failure) attempt=\(tried.count)")
                    continue
                }
                try await plan.checkAccount?()
                do { try write(plain, to: path, offset: chunk.offset) }
                catch {
                    log.failure("chunk failed depot=\(plan.depotID) reason=local-write retry=0")
                    throw error
                }
                pool.succeeded(origin)
                log.written(received.1, bytes: received.0.count, elapsedMS: SteamCDNLog.ms(start))
                return
            }
            let lastReason = reason ?? pool.lastFailure(scope)
            guard waitRounds < maxWaitRounds,
                  Self.isTransientMainlandFailure(lastReason),
                  let delay = pool.nextAvailableDelay(plan.hosts, scope: scope) else {
                break
            }
            let sleepSeconds = max(0.05, delay)
            guard waited + sleepSeconds <= maxWaitBudget else { break }
            waitRounds += 1
            waited += sleepSeconds
            try await plan.checkAccount?()
            try await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
            try await plan.checkAccount?()
        }
        // A sibling can retire the last candidate during selection. Read its
        // recorded reason after exhausting the pool, never before selection.
        throw MainlandPause(log, reason ?? pool.lastFailure(scope) ?? "network")
    }

    /// A completed diagnostic always pauses the queue item. Never return an install URL.
    struct MainlandProbeResult: Error {
        let message: String
        let reason: String
        init(_ log: SteamCDNLog, _ reason: String, _ summary: String) {
            self.reason = reason
            message = "大陆节点验证已暂停下载。\(summary) 原进度保留，未确认机房位置。"
            log.event("mainland probe end=\(reason) fallback=none progress=preserved")
        }
    }

    /// A fresh mainland response and a bound cache can both supply a trusted hash.
    /// Only the former is evidence for manifest delivery on this network.
    private func probeMainland(_ directory: Directory, account: UInt64, app: UInt32,
                               depot: UInt32, gid: UInt64, key: Data, branch: String?,
                               allowHTTPToken: Bool, log: SteamCDNLog) async throws -> MainlandProbeResult {
        if allowHTTPToken {
            return try await probeMainlandWithToken(directory, account: account, app: app, depot: depot,
                                                    gid: gid, key: key, branch: branch, log: log)
        }
        let approved = await approvedOrigins(directory.regional, appID: app, depot: depot, log: log, probe: true)
        try checkSession(account)
        let cache = manifestCacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depot, manifestGID: gid, key: key))
        var manifest: DepotManifest?
        var summary = directory.hosts.isEmpty ? "没有 HTTPS 清单节点。" : "在线清单未通过验证。"
        if !directory.hosts.isEmpty {
            do {
                let result = try await fetchManifest(log: log, depotID: depot, appID: app, manifestGID: gid,
                                                     key: key, hosts: directory.hosts, checkRegional: true, probeAccount: account)
                if result.1 { manifest = result.0; summary = "在线清单通过。" }
            } catch {
                try checkSession(account)
                log.event("mainland manifest failed reason=\(Self.failureReason(error))")
            }
        }
        try checkSession(account)
        let online = manifest != nil
        if !online, let cache {
            manifest = await Task.detached {
                guard let payload = try? Data(contentsOf: cache),
                      let tag = try? Data(contentsOf: cache.appendingPathExtension("hmac")),
                      tag == SteamRegionalCDN.tag(payload, depot: depot, gid: gid, key: key),
                      let meta = try? SteamRegionalCDN.parseMetadata(payload, depot: depot, gid: gid),
                      let parsed = try? DepotManifest.parse(depotID: depot, manifestGID: gid, data: payload,
                                                            depotKey: key, strictFilenames: meta.filenamesEncrypted),
                      (try? Self.validateLayout(parsed, metadata: meta)) != nil else { return nil as DepotManifest? }
                return parsed
            }.value
            if manifest != nil { summary += "仅用已验证缓存检查分块。" }
        }
        try checkSession(account)
        log.event("mainland manifest depot=\(depot) fresh=\(online ? "verified" : directory.hosts.isEmpty ? "no-https" : "failed") cache=\(online ? "bypassed" : manifest == nil ? "miss-or-invalid" : "hit") approved=\(approved.count)")
        guard !approved.isEmpty else {
            return MainlandProbeResult(log, "auth-blocked", summary + "未获明确免令牌授权，未请求分块。")
        }
        var sample: DepotManifest.ChunkEntry?
        if let manifest, !manifest.files.contains(where: { $0.flags & DepotManifest.customExecutableFlag != 0 }) {
            for file in manifest.files where !file.isDirectory {
                sample = file.chunks.first { part in
                    guard part.sha.count == 20, part.compressedSize % 16 == 0 else { return false }
                    return (32...8388608).contains(part.compressedSize) && (1...8388608).contains(part.uncompressedSize)
                }
                if sample != nil { break }
            }
        }
        guard let chunk = sample else {
            return MainlandProbeResult(log, "no-trusted-chunk", summary + "没有可安全验证的分块。")
        }
        for origin in approved {
            try checkSession(account)
            let began = SteamCDNLog.now
            let verified: (Data, CDNEndpoint, Int)
            do {
                let (encrypted, endpoint) = try await RegionalChunkTransport.shared.fetch(origin: origin, depot: depot, chunk: chunk)
                guard endpoint.host == CDNEndpoint.server(origin) else { throw RegionalRouteError.redirectBlocked }
                guard !["proxy", "hidden"].contains(endpoint.remote) else { throw RegionalRouteError.proxyBlocked }
                let bytes = try ContentDecryptor.processChunk(encryptedData: encrypted, depotKey: key,
                                                              expectedCRC: chunk.crc, expectedSize: Int(chunk.uncompressedSize))
                guard bytes.count == Int(chunk.uncompressedSize), Self.sha1(bytes) == chunk.sha else { throw SteamError.checksumMismatch }
                verified = (bytes, endpoint, encrypted.count)
            } catch {
                try checkSession(account)
                log.failure("mainland chunk failed origin=\(CDNEndpoint.server(origin)) reason=\(Self.failureReason(error))")
                continue
            }
            try checkSession(account)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try verified.0.write(to: file, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: file) }
                guard try Data(contentsOf: file) == verified.0 else { throw SteamError.checksumMismatch }
            } catch {
                return MainlandProbeResult(log, "local-write", summary + "分块校验通过，临时写入或回读失败。")
            }
            log.written(verified.1, bytes: verified.2, elapsedMS: SteamCDNLog.ms(began))
            log.event("mainland chunk verified-written temporary=1 \(verified.1.fields)")
            return MainlandProbeResult(log, online ? "sample-ok" : "chunk-only", summary + "一个分块已校验并临时写入回读。")
        }
        return MainlandProbeResult(log, "chunk-failed", summary + "分块传输或校验失败。")
    }

    private func probeMainlandWithToken(_ directory: Directory, account: UInt64, app: UInt32,
                                        depot: UInt32, gid: UInt64, key: Data, branch: String?,
                                        log: SteamCDNLog) async throws -> MainlandProbeResult {
        let origins = directory.regional.filter { origin in
            let host = CDNEndpoint.server(origin)
            return directory.rows.filter { $0.address == host }.allSatisfy { $0.rejection(app: app) == nil }
        }
        guard !origins.isEmpty else {
            return MainlandProbeResult(log, "no-route", "未找到符合条件的大陆候选。清单和分块都未请求。")
        }
        let ordered = origins.filter { $0.hasPrefix("https://") } + origins.filter { $0.hasPrefix("http://") }
        let grants = MainlandGrants { [self] origin in
            try await mainlandGrant(account: account, app: app, depot: depot, origin: origin, allowHTTPToken: true, log: log)
        }
        let cache = manifestCacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depot, manifestGID: gid, key: key))
        var manifest: DepotManifest?
        var summary = "在线清单未通过验证。"
        let manifestScope = "probe-manifest-\(app)-\(depot)-"
        var cachedCode: UInt64?
        var refreshedCode = false
        for origin in ordered {
            try checkSession(account)
            let began = SteamCDNLog.now
            var stopManifest = false
            do {
                var grant = try await grants.get(origin, stage: manifestScope)
                let raw: Data, endpoint: CDNEndpoint
                while true {
                    let code: UInt64
                    if let saved = cachedCode {
                        code = saved
                    } else {
                        do {
                            code = try await manifestRequestCode(log: log, depotID: depot, appID: app,
                                                                 manifestGID: gid, branch: branch, account: account)
                        } catch {
                            stopManifest = true
                            throw error
                        }
                        cachedCode = code
                    }
                    let suffix = code == 0 ? "" : "/\(code)"
                    if grant.until <= Date() { grant = try await grants.get(origin, stage: manifestScope) }
                    try checkSession(account)
                    do {
                        let fetched: (Data, CDNEndpoint)
                        if origin.hasPrefix("https://") {
                            fetched = try await Self.download("\(origin)/depot/\(depot)/manifest/\(gid)/5\(suffix)\(grant.query)", direct: true)
                            guard fetched.0.count <= RegionalManifestTransport.maxBytes else { throw SteamError.checksumMismatch }
                        } else {
                            fetched = try await RegionalManifestTransport.shared.fetch(
                                origin: origin, depot: depot, gid: gid, requestCode: code, query: grant.query)
                        }
                        guard fetched.1.host == CDNEndpoint.server(origin) else { throw RegionalRouteError.redirectBlocked }
                        guard !["proxy", "hidden"].contains(fetched.1.remote) else { throw RegionalRouteError.proxyBlocked }
                        (raw, endpoint) = fetched
                        break
                    } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && !refreshedCode {
                        try checkSession(account)
                        refreshedCode = true
                        cachedCode = nil
                        log.detail("mainland manifest refresh depot=\(depot) status=\(status)")
                        grant = try await grants.get(origin, rejecting: (grant, status), stage: manifestScope)
                    }
                }
                let parseStart = SteamCDNLog.now
                let pair = try await Task.detached(priority: .userInitiated) {
                    try Self.parseStrictManifest(raw, depotID: depot, manifestGID: gid, key: key)
                }.value
                manifest = pair.0
                summary = "在线清单通过。"
                log.manifest(endpoint, depot: depot, bytes: raw.count, fetchMS: Int((parseStart - began) * 1000), parseMS: SteamCDNLog.ms(parseStart))
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try checkSession(account)
                log.event("mainland manifest failed origin=\(CDNEndpoint.server(origin)) reason=\(Self.classify(error))")
                if stopManifest { break }
            }
        }
        try checkSession(account)
        let online = manifest != nil
        if !online, let cache {
            manifest = await Task.detached {
                guard let payload = try? Data(contentsOf: cache),
                      let tag = try? Data(contentsOf: cache.appendingPathExtension("hmac")),
                      tag == SteamRegionalCDN.tag(payload, depot: depot, gid: gid, key: key),
                      let meta = try? SteamRegionalCDN.parseMetadata(payload, depot: depot, gid: gid),
                      let parsed = try? DepotManifest.parse(depotID: depot, manifestGID: gid, data: payload,
                                                            depotKey: key, strictFilenames: meta.filenamesEncrypted),
                      (try? Self.validateLayout(parsed, metadata: meta)) != nil else { return nil as DepotManifest? }
                return parsed
            }.value
            if manifest != nil { summary += "仅用已验证缓存检查分块。" }
        }
        try checkSession(account)
        log.event("mainland manifest depot=\(depot) fresh=\(online ? "verified" : "failed") cache=\(online ? "bypassed" : manifest == nil ? "miss-or-invalid" : "hit") http-token=1")
        var sample: DepotManifest.ChunkEntry?
        if let manifest {
            for file in manifest.files where !file.isDirectory && file.flags & 0x200 == 0 {
                sample = file.chunks.first { part in
                    guard part.sha.count == 20, part.compressedSize % 16 == 0 else { return false }
                    return (32...8388608).contains(part.compressedSize) && (1...8388608).contains(part.uncompressedSize)
                }
                if sample != nil { break }
            }
        }
        guard let chunk = sample else {
            return MainlandProbeResult(log, "no-trusted-chunk", summary + "没有可安全验证的分块。")
        }
        let chunkScope = "probe-chunk-\(depot)-\(gid)-"
        for origin in ordered {
            try checkSession(account)
            let began = SteamCDNLog.now
            let verified: (Data, CDNEndpoint, Int)
            do {
                let grant = try await grants.get(origin, stage: chunkScope)
                try checkSession(account)
                guard grant.until > Date() else { throw GrantFailure.expired }
                func fetchOnce(_ active: MainlandGrants.Grant) async throws -> (Data, CDNEndpoint) {
                    if origin.hasPrefix("https://") {
                        return try await Self.download("\(origin)/depot/\(depot)/chunk/\(chunk.shaHex)\(active.query)", direct: true)
                    } else {
                        return try await RegionalChunkTransport.shared.fetch(origin: origin, depot: depot, chunk: chunk, query: active.query)
                    }
                }
                let received: (Data, CDNEndpoint)
                do {
                    received = try await fetchOnce(grant)
                } catch SteamError.contentHTTP(let status) where status == 401 || status == 403 {
                    try checkSession(account)
                    log.detail("mainland chunk refresh depot=\(depot) status=\(status)")
                    let fresh = try await grants.get(origin, rejecting: (grant, status), stage: chunkScope)
                    try checkSession(account)
                    guard fresh.until > Date() else { throw GrantFailure.expired }
                    received = try await fetchOnce(fresh)
                }
                guard received.1.host == CDNEndpoint.server(origin) else { throw RegionalRouteError.redirectBlocked }
                guard !["proxy", "hidden"].contains(received.1.remote) else { throw RegionalRouteError.proxyBlocked }
                guard received.0.count == Int(chunk.compressedSize) else { throw SteamError.checksumMismatch }
                let bytes = try ContentDecryptor.processChunk(encryptedData: received.0, depotKey: key,
                                                              expectedCRC: chunk.crc, expectedSize: Int(chunk.uncompressedSize))
                guard bytes.count == Int(chunk.uncompressedSize), Self.sha1(bytes) == chunk.sha else { throw SteamError.checksumMismatch }
                verified = (bytes, received.1, received.0.count)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try checkSession(account)
                log.failure("mainland chunk failed origin=\(CDNEndpoint.server(origin)) reason=\(Self.classify(error))")
                continue
            }
            try checkSession(account)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                try verified.0.write(to: file, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: file) }
                guard try Data(contentsOf: file) == verified.0 else { throw SteamError.checksumMismatch }
            } catch {
                return MainlandProbeResult(log, "local-write", summary + "分块校验通过，临时写入或回读失败。")
            }
            log.written(verified.1, bytes: verified.2, elapsedMS: SteamCDNLog.ms(began))
            log.event("mainland chunk verified-written temporary=1 \(verified.1.fields)")
            return MainlandProbeResult(log, online ? "sample-ok" : "chunk-only", summary + "一个分块已校验并临时写入回读。")
        }
        return MainlandProbeResult(log, "chunk-failed", summary + "分块传输或校验失败。")
    }

    // MARK: - Manifest

    /// Time and bytes spent getting manifests during one install, for the log.
    struct ManifestStats { var cached = 0, fetched = 0, bytes = 0, fetchSeconds: TimeInterval = 0, parseSeconds: TimeInterval = 0 }
    private var manifestStats = ManifestStats()

    /// Manifests already fetched, by depot, manifest and depot key: a repair,
    /// a resumed install or a second check of the same build reads the file
    /// list from here instead of asking Steam and a content server again. A
    /// manifest ID names one immutable file list, so a hit is never stale.
    /// Madeira's own cache folder, not Valve's depotcache (see below).
    var manifestCacheFolder: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("SteamManifests", isDirectory: true)

    private nonisolated static func manifestCacheName(depotID: UInt32, manifestGID: UInt64, key: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        key.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(key.count), &digest) }
        return "\(depotID)_\(manifestGID)_\(digest.prefix(4).map { String(format: "%02x", $0) }.joined()).manifest"
    }

    private func fetchManifest(log: SteamCDNLog, depotID: UInt32, appID: UInt32, manifestGID: UInt64,
                               key: Data, hosts: [String], branch: String? = nil,
                               checkRegional: Bool = false, probeAccount: UInt64? = nil) async throws -> (DepotManifest, Bool) {
        let began = SteamCDNLog.now
        var cache = "miss"
        defer { log.detail("manifest prepare depot=\(depotID) cache=\(cache) ms=\(SteamCDNLog.ms(began))") }
        let cacheFolder = probeAccount == nil ? manifestCacheFolder : nil
        if probeAccount != nil { cache = "bypassed" }
        let cacheFile = cacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depotID, manifestGID: manifestGID, key: key))
        if let cacheFile, FileManager.default.fileExists(atPath: cacheFile.path) {
            let parseStarted = Date()
            let depotCache = depotCache
            let manifest = await Task.detached(priority: .userInitiated) { () -> DepotManifest? in
                guard let cached = try? Data(contentsOf: cacheFile) else { return nil }
                if checkRegional || FileManager.default.fileExists(atPath: cacheFile.appendingPathExtension("hmac").path) {
                    guard let tag = try? Data(contentsOf: cacheFile.appendingPathExtension("hmac")),
                          tag == SteamRegionalCDN.tag(cached, depot: depotID, gid: manifestGID, key: key),
                          (try? SteamRegionalCDN.matchesIdentity(cached, depot: depotID, gid: manifestGID)) == true
                    else { return nil }
                }
                guard let manifest = try? DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: cached, depotKey: key),
                      !manifest.files.isEmpty else { return nil }
                Self.keepForValve(manifest, payload: cached, depotID: depotID, manifestGID: manifestGID, depotCache: depotCache)
                return manifest
            }.value
            if let manifest {
                cache = "hit"
                manifestStats.cached += 1
                manifestStats.parseSeconds += Date().timeIntervalSince(parseStarted)
                return (manifest, checkRegional)
            }
            cache = checkRegional ? "unverified" : "invalid"
        }
        let fetchStarted = Date()
        var requestCode = try await manifestRequestCode(log: log, depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch, account: probeAccount)
        var lastError: Error = SteamError.manifestFetchFailed("No content server returned the manifest.")
        // The first servers, and Valve's fallback when it is not among them.
        var servers = Array(hosts.prefix(6))
        if let fallback = hosts.last, !servers.contains(fallback) { servers.append(fallback) }
        // "host:status" for each refusal, for the log line when every server refuses.
        var refusals: [String] = []
        var authorized = 0
        var refusedStatus = 0
        // A server that refuses (401/403) is asked again once with a fresh
        // authorization; when no server answers and some refused, the round is
        // repeated once with a fresh request code (it is short-lived and Steam
        // may have answered without one).
        for round in 0..<2 {
            if round == 1 {
                guard !refusals.isEmpty else { break }
                SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) code=\(requestCode == 0 ? "none" : "yes") tokens=\(authorized)/\(servers.count) refusals=\(refusals.joined(separator: ",")) retry=fresh-code")
                requestCode = try await manifestRequestCode(log: log, depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch, account: probeAccount)
                refusals = []; authorized = 0
            }
            for host in servers {
                try Task.checkCancellation()
                if let probeAccount { try checkSession(probeAccount) }
                var auth: String
                if let probeAccount {
                    guard host.hasPrefix("https://"),
                          let grant = try? await mainlandGrant(account: probeAccount, app: appID, depot: depotID,
                                                               origin: host, log: log), grant.until > Date() else { continue }
                    auth = grant.query
                } else {
                    auth = await cdnAuthFragment(log: log, depotID: depotID, appID: appID, host: host, refresh: round == 1)
                }
                if let probeAccount { try checkSession(probeAccount) }
                let attemptBegan = SteamCDNLog.now
                let code = requestCode == 0 ? "" : "/\(requestCode)"
                do {
                    let response: (Data, CDNEndpoint)
                    do {
                        response = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)", direct: probeAccount != nil)
                    } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && round == 0 && probeAccount == nil {
                        log.failure("manifest failed depot=\(depotID) origin=\(CDNEndpoint.server(host)) reason=http\(status) retry=refresh-auth")
                        auth = await cdnAuthFragment(log: log, depotID: depotID, appID: appID, host: host, refresh: true)
                        if let probeAccount { try checkSession(probeAccount) }
                        response = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)", direct: probeAccount != nil)
                    }
                    let (raw, endpoint) = response
                    let fetchMS = SteamCDNLog.ms(attemptBegan)
                    manifestStats.fetched += 1
                    manifestStats.bytes += raw.count
                    manifestStats.fetchSeconds += Date().timeIntervalSince(fetchStarted)
                    let parseStarted = Date()
                    let depotCache = probeAccount == nil ? depotCache : nil
                    let result = try await Task.detached(priority: .userInitiated) {
                        let (manifest, payload) = try Self.parseManifestKeepingPayload(raw, depotID: depotID, manifestGID: manifestGID, key: key)
                        let identified = endpoint.scheme == "https" &&
                            (try? SteamRegionalCDN.matchesIdentity(payload, depot: depotID, gid: manifestGID)) == true
                        if probeAccount != nil {
                            guard identified, endpoint.remote != "proxy", endpoint.host == CDNEndpoint.server(host) else {
                                throw SteamError.invalidMessage
                            }
                        }
                        Self.keepForValve(manifest, payload: payload, depotID: depotID, manifestGID: manifestGID, depotCache: depotCache)
                        if let cacheFolder, let cacheFile {
                            // One manifest per depot is kept: an older build's list is replaced.
                            let fm = FileManager.default
                            try? fm.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
                            for name in (try? fm.contentsOfDirectory(atPath: cacheFolder.path)) ?? [] where name.hasPrefix("\(depotID)_") {
                                try? fm.removeItem(at: cacheFolder.appendingPathComponent(name))
                            }
                            try? payload.write(to: cacheFile, options: .atomic)
                            if identified {
                                let tag = SteamRegionalCDN.tag(payload, depot: depotID, gid: manifestGID, key: key)
                                try? tag.write(to: cacheFile.appendingPathExtension("hmac"), options: .atomic)
                            }
                        }
                        return (manifest, identified)
                    }.value
                    manifestStats.parseSeconds += Date().timeIntervalSince(parseStarted)
                    log.manifest(endpoint, depot: depotID, bytes: raw.count, fetchMS: fetchMS,
                                 parseMS: Int(1000 * Date().timeIntervalSince(parseStarted)))
                    return result
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    if case SteamError.contentHTTP(let status) = error, status == 401 || status == 403 {
                        refusals.append("\(CDNEndpoint.server(host)):\(status)")
                        refusedStatus = status
                        if !auth.isEmpty { authorized += 1 }
                    }
                    log.failure("manifest failed depot=\(depotID) origin=\(CDNEndpoint.server(host)) round=\(round + 1) ms=\(SteamCDNLog.ms(attemptBegan)) reason=\(Self.failureReason(error)) retry=\(host != servers.last ? "next" : round == 0 && !refusals.isEmpty ? "fresh-code" : "none")")
                }
            }
        }
        if !refusals.isEmpty {
            SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) code=\(requestCode == 0 ? "none" : "yes") tokens=\(authorized)/\(servers.count) refusals=\(refusals.joined(separator: ",")) retry=none")
            // Most servers refusing is a refusal, not a server outage.
            if refusals.count * 2 >= servers.count { throw SteamError.contentRefused(refusedStatus) }
        }
        throw lastError
    }

    /// Valve's client reads a depot's manifest from steamapps/depotcache when
    /// it prepares a per-user custom executable. Keep it for such depots only.
    private nonisolated static func keepForValve(_ manifest: DepotManifest, payload: Data, depotID: UInt32,
                                                 manifestGID: UInt64, depotCache: URL?) {
        guard let depotCache, manifest.files.contains(where: { $0.flags & DepotManifest.customExecutableFlag != 0 }) else { return }
        try? FileManager.default.createDirectory(at: depotCache, withIntermediateDirectories: true)
        let file = depotCache.appendingPathComponent("\(depotID)_\(manifestGID).manifest")
        let existing = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        if existing != payload.count { try? payload.write(to: file, options: .atomic) }
    }

    private nonisolated static func parseManifest(_ raw: Data, depotID: UInt32, manifestGID: UInt64, key: Data) throws -> DepotManifest {
        try parseManifestKeepingPayload(raw, depotID: depotID, manifestGID: manifestGID, key: key).0
    }

    /// The manifest and the binary manifest bytes it was parsed from (unzipped, decrypted).
    private nonisolated static func parseManifestKeepingPayload(_ raw: Data, depotID: UInt32, manifestGID: UInt64,
                                                                key: Data) throws -> (DepotManifest, Data) {
        // Content servers deliver the manifest as a single-entry ZIP.
        let payload = raw.starts(with: [0x50, 0x4B]) ? try unzipSingleFile(raw) : raw
        if let plain = try? DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: payload, depotKey: key),
           !plain.files.isEmpty {
            return (plain, payload)
        }
        // Older depots encrypt the whole manifest with the depot key.
        let decrypted = try ContentDecryptor.decryptChunk(encryptedData: payload, depotKey: key)
        let inflated = (try? ContentDecryptor.decompressChunk(compressedData: decrypted, expectedSize: 0)) ?? decrypted
        return (try DepotManifest.parse(depotID: depotID, manifestGID: manifestGID, data: inflated, depotKey: key), inflated)
    }

    /// steamapps/depotcache while an install runs.
    private var depotCache: URL?

    /// Extract the single deflated entry from a manifest ZIP. No zip lib needed —
    /// parse the local file header and inflate the raw deflate stream.
    nonisolated static func unzipSingleFile(_ data: Data) throws -> Data {
        let data = Data(data)  // zero-based indices
        guard data.count > 30,
              data[0] == 0x50, data[1] == 0x4B, data[2] == 0x03, data[3] == 0x04 else {
            throw SteamError.manifestFetchFailed("Not a zip")
        }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { Int(data[o]) | Int(data[o+1]) << 8 | Int(data[o+2]) << 16 | Int(data[o+3]) << 24 }
        let method = u16(8)
        let compSize = u32(18)
        let uncompSize = u32(22)
        let nameLen = u16(26), extraLen = u16(28)
        let start = 30 + nameLen + extraLen
        guard start + compSize <= data.count, method == 0 || method == 8,
              uncompSize <= ContentDecryptor.maximumChunkBytes * 4 else {
            throw SteamError.manifestFetchFailed("Bad zip entry (method \(method))")
        }
        let entry = data.subdata(in: start..<(start + compSize))
        if method == 0 { return entry }

        // Zip stores raw deflate — inflate with zlib, negative windowBits
        var strm = z_stream()
        let cap = max(uncompSize, 1024)
        var out = Data(count: cap)
        var n = -1
        entry.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                strm.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: UInt8.self).baseAddress)
                strm.avail_in = UInt32(entry.count)
                strm.next_out = dst.bindMemory(to: UInt8.self).baseAddress
                strm.avail_out = UInt32(cap)
                guard inflateInit2_(&strm, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return }
                let r = inflate(&strm, Z_FINISH)
                inflateEnd(&strm)
                if r == Z_STREAM_END { n = Int(strm.total_out) }
            }
        }
        guard n >= 0 else { throw SteamError.decompressionFailed }
        out.count = n
        return out
    }

    // MARK: - Depot Key

    private func depotKey(log: SteamCDNLog, depotID: UInt32, appID: UInt32) async throws -> Data {
        let began = SteamCDNLog.now
        let cachedKey = depotKeys[depotID] != nil
        defer { log.detail("depot-key depot=\(depotID) cached=\(cachedKey ? 1 : 0) ms=\(SteamCDNLog.ms(began))") }
        if let cached = depotKeys[depotID] { return cached }
        try await session.ensureConnected()

        var request = CMsgClientGetDepotDecryptionKey()
        request.depotID = depotID
        request.appID = appID

        let response = try await session.sendAndWait(
            eMsg: .clientGetDepotDecryptionKey,
            body: request.serialize(),
            responseEMsg: .clientGetDepotDecryptionKeyResponse,
            timeout: 15
        )

        let keyResponse = try CMsgClientGetDepotDecryptionKeyResponse.deserialize(from: response.body)
        // Steam only issues keys for depots this account owns.
        guard keyResponse.depotID == depotID, keyResponse.eresult == 1,
              keyResponse.depotEncryptionKey.count == 32 else {
            SteamLog.event("[steam-depot] depot-key refused app=\(appID) depot=\(depotID) eresult=\(keyResponse.eresult)")
            throw SteamError.depotKeyNotFound(depotID)
        }

        depotKeys[depotID] = keyResponse.depotEncryptionKey
        return keyResponse.depotEncryptionKey
    }

    // MARK: - Manifest Request Code

    private func manifestRequestCode(log: SteamCDNLog, depotID: UInt32, appID: UInt32, manifestGID: UInt64, branch: String? = nil, account: UInt64? = nil) async throws -> UInt64 {
        let began = SteamCDNLog.now
        defer { log.detail("manifest-code depot=\(depotID) ms=\(SteamCDNLog.ms(began))") }
        try await session.ensureConnected()
        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: appID)
        encoder.writeUInt32(fieldNumber: 2, value: depotID)
        encoder.writeUInt64(fieldNumber: 3, value: manifestGID)
        // app_branch: a beta's manifest is issued under its branch.
        if let branch, branch != SteamAppInfo.publicBranch { encoder.writeString(fieldNumber: 4, value: branch) }

        // Steam can refuse for a moment (busy, rate limit): asked up to three
        // times. Without a code the content servers refuse the manifest (401).
        var eresult: Int32 = 0
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            if let account { try checkSession(account) }
            let answer: (eresult: Int32, hasEResult: Bool, body: Data)
            do {
                answer = try await session.callServiceMethodWithPresence(
                    method: .getManifestRequestCode, body: encoder.data, timeout: 15)
                if let account {
                    try checkSession(account)
                    try GrantFailure.check(answer.eresult, present: answer.hasEResult)
                }
            } catch {
                guard let account else { throw error }
                try checkSession(account)
                if error is CancellationError { throw error }
                let failure = error as? GrantFailure ?? .network
                if attempt == 0 && failure == .network { continue }
                throw failure
            }
            eresult = answer.eresult
            var decoder = ProtobufDecoder(answer.body)
            while let tag = try decoder.readTag() {
                if tag.fieldNumber == 1 {
                    // manifest_request_code is fixed64 on the wire
                    let code = tag.wireType == .fixed64 ? try decoder.readFixed64() : try decoder.readVarint()
                    if code != 0 { return code }
                    continue
                }
                try decoder.skip(wireType: tag.wireType)
            }
            if eresult == 1 { break }  // No request code needed (older depots)
        }
        if eresult != 1 {
            SteamLog.event("[steam-depot] manifest-code refused app=\(appID) depot=\(depotID) eresult=\(eresult) tries=3")
        }
        return 0
    }

    // MARK: - CDN Discovery + Auth

    enum ServerEligibility: Equatable { case usable, noHTTPS, other }

    nonisolated static func serverEligibility(_ server: [String: Any], appID: UInt32) -> ServerEligibility {
        let row = SteamPipeServer.web(server)
        if row.rejection(app: appID) != nil { return .other }
        return row.mode == nil || row.standardPort == 443 ? .usable : .noHTTPS
    }

    private struct Directory {
        var hosts: [String]
        var regional: [String] = []
        var rows = [SteamPipeServer]()
        var mainland: MainlandPool?
    }

    // URLRequest.timeoutInterval only limits inactivity. Also bound a slow
    // trickle, cancelling the sibling task on both success and failure.
    private nonisolated static func directoryRequest(_ url: URL, limit: TimeInterval,
                                                     metrics: CDNRequestMetrics) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try Task.checkCancellation()
                let request = URLRequest(url: url, timeoutInterval: limit)
                return try await Self.http.data(for: request, delegate: metrics)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                throw URLError(.timedOut)
            }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func directoryRows(_ url: URL, log: SteamCDNLog, status: inout Int) async throws -> [SteamPipeServer] {
        let account = session.steamID
        let deadline = SteamCDNLog.now + 30
        for attempt in 1...3 {
            try Task.checkCancellation()
            guard session.steamID == account else { throw CancellationError() }
            let start = SteamCDNLog.now
            let limit = min(10, deadline - start)
            guard limit > 0 else { throw URLError(.timedOut) }
            let metrics = CDNRequestMetrics(directory: true)
            status = 0
            var retryAfter = false
            func report(_ result: String, _ reason: String) {
                log.event("directory attempt=\(attempt)/3 ms=\(SteamCDNLog.ms(start)) status=\(status) result=\(result) reason=\(reason) \(metrics.directoryFields)")
            }
            do {
                let (data, response) = try await Self.directoryRequest(url, limit: limit, metrics: metrics)
                try Task.checkCancellation()
                guard session.steamID == account else { throw CancellationError() }
                guard response.url == url, data.count <= 1048576, let http = response as? HTTPURLResponse else {
                    throw SteamError.invalidMessage
                }
                status = http.statusCode
                retryAfter = http.value(forHTTPHeaderField: "Retry-After") != nil
                guard (200...299).contains(status) else { throw SteamError.contentHTTP(status) }
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let resp = json["response"] as? [String: Any],
                      let servers = resp["servers"] as? [[String: Any]] else { throw SteamError.invalidMessage }
                guard servers.count <= 256 else { throw SteamError.invalidMessage }
                report("success", "ok")
                return servers.map(SteamPipeServer.web)
            } catch {
                let code = (error as? URLError)?.code
                if Task.isCancelled || error is CancellationError || code == .cancelled || session.steamID != account {
                    report("stop", session.steamID == account ? "cancelled" : "account-changed")
                    throw CancellationError()
                }
                let transient: Bool
                switch code {
                case .timedOut, .networkConnectionLost, .dnsLookupFailed, .cannotFindHost, .cannotConnectToHost:
                    transient = true
                default:
                    transient = [408, 500, 502, 503, 504].contains(status)
                }
                let reason = retryAfter || status == 429 ? "rate-limited" :
                    code == .timedOut ? "timeout" : code == nil && (200...299).contains(status) ? "invalid-data" :
                    Self.failureReason(error)
                let delay: TimeInterval = attempt == 1 ? 0.5 : 1
                guard transient, !retryAfter, attempt < 3, SteamCDNLog.now + delay < deadline else {
                    report("fallback", reason)
                    throw error
                }
                report("retry", reason)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw URLError(.timedOut)
    }

    private func checkSession(_ account: UInt64) throws {
        try Task.checkCancellation()
        guard session.steamID == account else { throw CancellationError() }
    }

    private func cmDirectory(cell: UInt32, account: UInt64, log: SteamCDNLog) async throws -> (rows: [SteamPipeServer], reason: String) {
        let start = SteamCDNLog.now
        var result = "failed", status = "unavailable"
        defer { log.event("directory source=cm cell=\(cell) ms=\(SteamCDNLog.ms(start)) eresult=\(status) result=\(result)") }
        do {
            try checkSession(account)
            let answer = try await session.callServiceMethodWithPresence(
                method: .steamPipeServers, body: SteamPipeServer.request(cell: cell), timeout: 6)
            try checkSession(account)
            status = answer.hasEResult ? String(answer.eresult) : "missing"
            guard answer.hasEResult, answer.eresult == 1 else { result = "refused"; return ([], result) }
            let rows = try SteamPipeServer.cm(answer.body)
            result = rows.isEmpty ? "empty" : "success"
            return (rows, result)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled || session.steamID != account {
                result = "cancelled"
                throw CancellationError()
            }
            result = (error as? SteamError) == .connectionTimeout ? "timeout" : Self.failureReason(error)
            return ([], result)
        }
    }

    /// Apply the same route and veto checks before deciding whether Web is
    /// needed and again to the combined observations after fallback. The
    /// built-in reserve is never counted as a successful directory response.
    private func selectDirectory(_ servers: [SteamPipeServer], appID: UInt32, region: SteamRegionSetting,
                                 cell effective: UInt32, workshop: Bool, log: SteamCDNLog?) -> (Directory, Bool) {
        let probe = region.restricted
        // A denied row cannot re-enter via a duplicate, the comparison list or the reserve.
        var blocked = [String: String]()
        var ports = [String: UInt16]()
        for row in servers {
            let host = row.address
            if probe, let port = row.standardPort, let previous = ports.updateValue(port, forKey: host), previous != port {
                blocked[host] = "conflicting-protocol"
            }
            if probe, let base = row.host?.lowercased(), base != host { blocked[base] = "host-conflict" }
            if let why = row.rejection(app: appID) {
                blocked[host] = why
                if let base = row.host { blocked[base.lowercased()] = why }
            } else if SteamRegionalCDN.domains.contains(host) {
                if row.standardPort == nil { blocked[host] = "unknown-protocol" }
                else if probe && !row.matchesMainland(effective) { blocked[host] = "unconfirmed-route" }
            } else if row.mode != nil && row.standardPort != 443 {
                blocked[host] = "no-https"
            }
        }
        var hosts: [String] = [], regional: [String] = []
        var skippedHTTP = 0, skippedOther = 0
        for (i, row) in servers.enumerated() {
            let host = row.address, local = SteamRegionalCDN.domains.contains(host)
            let allowed = local || Self.usableContentHost(host)
            let reason: String
            let entry = "https://\(host)"
            if !allowed {
                reason = host.isEmpty ? "missing" : host.contains("lancache") ? "lan-cache" : "domain"
            } else if let why = blocked[host] {
                reason = why
            } else if local {
                if !probe && (workshop || !region.regional) {
                    reason = workshop ? "workshop" : "disabled"
                } else {
                    let plain = "http://\(host)"
                    let origin = row.mode == "unavailable" ? plain : entry
                    if regional.contains(origin) || regional.contains(entry) {
                        reason = "duplicate"
                    } else {
                        regional.removeAll { $0 == plain }
                        regional.append(origin)
                        reason = "regional-candidate"
                    }
                }
            } else if probe {
                reason = "outside-mainland-list"
            } else if hosts.contains(entry) {
                reason = "duplicate"
            } else {
                hosts.append(entry)
                reason = "accepted"
            }
            if reason == "no-https" { skippedHTTP += 1 }
            else if !["accepted", "regional-candidate"].contains(reason) { skippedOther += 1 }
            if let log, i < 64 {
                let relation = row.vhost == nil ? "absent" : row.host == nil ? "host-missing" :
                    row.host?.lowercased() == host ? "same" : "different"
                log.event("candidate=\(i + 1) host=\(allowed ? host : "redacted") reason=\(reason) vhost=\(relation) \(row.fields)")
            }
        }
        if log != nil { SteamLog.event("[steam-cdn] offered=\(servers.count) usable=\(hosts.count) regional-candidates=\(regional.count) skipped-no-https=\(skippedHTTP) skipped-other=\(skippedOther)") }
        if probe { hosts = regional.filter { $0.hasPrefix("https://") } }
        return (Directory(hosts: hosts, regional: regional, rows: servers, mainland: probe ? MainlandPool(servers) : nil),
                blocked["steampipe.akamaized.net"] == nil)
    }

    private func contentServers(appID: UInt32, region: SteamRegionSetting, log: SteamCDNLog,
                                workshop: Bool = false) async throws -> Directory {
        let prior = session.steamID
        try Task.checkCancellation()
        if !workshop || region.restricted { try await session.ensureConnected() }
        let account = session.steamID
        guard (workshop && !region.restricted) || (account != 0 && (prior == 0 || prior == account)) else { throw CancellationError() }
        let login = session.cellID, effective = region.cell ?? login
        let name = SteamDownloadRegion.all.first { $0.id == effective }?.zh ?? "unknown"
        log.event("directory login-cell=\(login) manual-cell=\(region.cell.map(String.init) ?? "auto") effective-cell=\(effective) region=\(name) location=unverified")
        let began = SteamCDNLog.now
        let probe = region.restricted
        let webOnly = workshop && !probe
        let cm = webOnly ? (rows: [SteamPipeServer](), reason: "web-only")
            : try await cmDirectory(cell: effective, account: account, log: log)
        try checkSession(account)
        let (routes, _) = selectDirectory(cm.rows, appID: appID, region: region, cell: effective,
                                          workshop: workshop, log: nil)
        // Ordinary downloads need an HTTPS manifest host. Restricted tasks
        // can also use a mainland HTTP candidate under their existing policy.
        let usable = probe ? !routes.regional.isEmpty : !routes.hosts.isEmpty
        var status = 0
        var web = [SteamPipeServer]()
        if usable {
            log.event("directory source=web cell=\(effective) result=skipped reason=cm-usable")
        } else {
            let reason = cm.rows.isEmpty ? cm.reason : "filtered"
            log.event("directory web=\(webOnly ? "only" : "fallback") reason=\(reason)")
            let webStart = SteamCDNLog.now
            do {
                guard let url = URL(string: "https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=\(effective)&max_servers=20") else {
                    throw SteamError.invalidMessage
                }
                web = try await directoryRows(url, log: log, status: &status)
                log.event("directory source=web cell=\(effective) ms=\(SteamCDNLog.ms(webStart)) result=\(web.isEmpty ? "empty" : "success")")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.event("directory source=web cell=\(effective) status=\(status) result=failed reason=\(Self.failureReason(error))")
            }
        }
        try checkSession(account)
        let (selected, allowReserve) = selectDirectory(cm.rows + web, appID: appID, region: region,
                                                        cell: effective, workshop: workshop, log: log)
        var directory = selected
        let fallback = "https://steampipe.akamaized.net"
        if !probe && allowReserve && !directory.hosts.contains(fallback) {
            if directory.hosts.isEmpty { log.event("directory fallback=akamai mode=ordinary") }
            directory.hosts.append(fallback)
        }
        let hosts = directory.hosts
        var manifest = Array(hosts.prefix(hostPoolSize))
        if let last = hosts.last, !manifest.contains(last) { manifest.append(last) }
        let webStatus = usable ? "skipped" : String(status)
        log.event("directory-ms=\(SteamCDNLog.ms(began)) status=\(webStatus) regional-candidates=\(directory.regional.count) https-akamai-only=\(hosts == [fallback] ? 1 : 0) https-chunk-pool=\(hosts.prefix(hostPoolSize).map(CDNEndpoint.server).joined(separator: ",")) manifest-pool=\(manifest.map(CDNEndpoint.server).joined(separator: ","))")
        return directory
    }

    // Never infer public access from an empty cached HTTPS auth fragment.
    // Require a successful CM reply containing exactly one explicit empty
    // token and at most one zero expiration. Reject unknown fields too.
    private func approvedOrigins(_ candidates: [String], appID: UInt32, depot: UInt32, log: SteamCDNLog, probe: Bool = false) async -> [String] {
        let account = session.steamID
        guard account != 0, appID > 0 else {
            log.detail("regional depot=\(depot) fallback=https reason=no-session")
            return []
        }
        let allowed = await withTaskGroup(of: String?.self) { group in
            for origin in candidates {
                group.addTask { @MainActor in
                    let host = CDNEndpoint.server(origin)
                    let began = SteamCDNLog.now
                    var encoder = ProtobufEncoder()
                    encoder.writeUInt32(fieldNumber: 1, value: depot)
                    encoder.writeString(fieldNumber: 2, value: host)
                    encoder.writeUInt32(fieldNumber: 3, value: appID)
                    do {
                        try Task.checkCancellation()
                        try await self.session.ensureConnected()
                        guard self.session.steamID == account else { throw SteamError.invalidMessage }
                        let reply = try await self.session.callServiceMethodWithPresence(
                            method: .getCDNAuthToken, body: encoder.data, timeout: 4)
                        let same = self.session.steamID == account
                        let exact = Self.explicitEmpty(reply.body)
                        let approved = reply.hasEResult && reply.eresult == 1 && same && exact
                        let decision = approved ? "approved=1" : probe ? "approved=0 fallback=none reason=token-required-or-unconfirmed" : "approved=0 fallback=https reason=token-required-or-unconfirmed"
                        let result = reply.hasEResult ? String(reply.eresult) : "missing"
                        log.regionalAuth(depot: depot, host: host, fields:
                            "ms=\(SteamCDNLog.ms(began)) account-match=\(same ? 1 : 0) eresult=\(result) \(RegionalAuthObservation(reply.body).fields(exact: exact)) \(decision)")
                        return approved ? origin : nil
                    } catch {
                        let same = self.session.steamID == account
                        let failure = !same ? "account-changed" : error is CancellationError || Task.isCancelled ? "cancelled" :
                            (error as? SteamError) == .connectionTimeout ? "timeout" : Self.failureReason(error)
                        let decision = probe ? "approved=0 fallback=none reason=authorization-failed" : "approved=0 fallback=https reason=authorization-failed"
                        log.regionalAuth(depot: depot, host: host, fields:
                            "ms=\(SteamCDNLog.ms(began)) account-match=\(same ? 1 : 0) eresult=unavailable body=unavailable parse=unavailable request-error=\(failure) \(decision)")
                    }
                    return nil
                }
            }
            var result = Set<String>()
            for await origin in group { if let origin { result.insert(origin) } }
            return result
        }
        guard session.steamID == account, !Task.isCancelled else { return [] }
        return candidates.filter(allowed.contains)
    }

    nonisolated static func usableContentHost(_ host: String) -> Bool {
        guard CDNEndpoint.safeHost(host) != "redacted" else { return false }
        guard host.contains("."), !host.contains(" "), !host.contains("/"), !host.contains("*"),
              !host.contains("lancache"), !host.contains(":") else { return false }
        return host.hasSuffix(".steamcontent.com") || host.hasSuffix(".akamaized.net") ||
            host.hasSuffix(".steampipe.steamcontent.com") || host.hasSuffix(".steamstatic.com")
    }

    /// The authorization fragments for every host of a depot's pool, asked
    /// for at once rather than one round trip after another.
    private func cdnAuthFragments(log: SteamCDNLog, depotID: UInt32, appID: UInt32, hosts: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String).self) { group in
            for host in hosts {
                group.addTask { @MainActor in (host, await self.cdnAuthFragment(log: log, depotID: depotID, appID: appID, host: host)) }
            }
            var auth: [String: String] = [:]
            for await (host, fragment) in group { auth[host] = fragment }
            return auth
        }
    }

    /// Drops every kept content-server authorization, so the next install
    /// asks Steam again (after the servers refused a download).
    func forgetAuthorization() {
        cdnAuthTokens.removeAll()
    }

    /// Unified-service GetCDNAuthToken → "?auth=…" query fragment for this
    /// depot on this host. An empty token is normal outside regional edge
    /// networks. Cached per depot and host until Steam's expiry (a failed
    /// request for a minute); `refresh` asks again whatever is cached.
    private func cdnAuthFragment(log: SteamCDNLog, depotID: UInt32, appID: UInt32, host: String, refresh: Bool = false) async -> String {
        let began = SteamCDNLog.now
        var result = "cached"
        defer { log.detail("authorization depot=\(depotID) origin=\(CDNEndpoint.server(host)) result=\(result) refresh=\(refresh ? 1 : 0) ms=\(SteamCDNLog.ms(began))") }
        let cacheKey = "\(appID)|\(depotID)|\(host)"
        if !refresh, let cached = cdnAuthTokens[cacheKey], cached.until > Date() { return cached.fragment }

        // host_name must be the bare hostname, not the https:// URL
        let bareHost = URL(string: host)?.host ?? host

        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: depotID)  // depot_id = 1
        encoder.writeString(fieldNumber: 2, value: bareHost) // host_name = 2
        encoder.writeUInt32(fieldNumber: 3, value: appID)    // app_id = 3

        do {
            try await session.ensureConnected()
            let answer = try await session.callServiceMethodWithResult(
                method: .getCDNAuthToken,
                body: encoder.data,
                timeout: 10
            )
            var decoder = ProtobufDecoder(answer.body)
            var token = ""
            var expires: UInt64 = 0
            while let tag = try decoder.readTag() {
                switch tag.fieldNumber {
                case 1: token = try decoder.readString()            // token = 1
                case 2: expires = try decoder.readVarint()          // expiration_time = 2 (unix seconds)
                default: try decoder.skip(wireType: tag.wireType)
                }
            }
            let fragment = token.isEmpty ? "" : (token.hasPrefix("?") || token.hasPrefix("&") ? token : "?auth=\(token)")
            // A minute's margin before Steam's expiry; an hour when none is given;
            // a refused request (no token) is asked again after a minute.
            let now = Date()
            let until: Date
            if answer.eresult != 1 || token.isEmpty {
                until = now.addingTimeInterval(60)
            } else if expires > 0 {
                until = max(now, Date(timeIntervalSince1970: TimeInterval(expires)).addingTimeInterval(-60))
            } else {
                until = now.addingTimeInterval(3600)
            }
            result = "eresult-\(answer.eresult)-\(token.isEmpty ? "empty" : "present")"
            if answer.eresult != 1 { SteamLog.trace("content authorization eresult=\(answer.eresult)") }
            cdnAuthTokens[cacheKey] = (fragment, until)
            return fragment
        } catch {
            result = "failed"
            SteamLog.trace("content authorization request failed; continuing without a token")
            cdnAuthTokens[cacheKey] = ("", Date().addingTimeInterval(60))
            return ""
        }
    }
}

/// Per-install content-server health. Chunks start on different servers
/// (spreading load); a server that keeps failing moves to the back of every
/// chunk's rotation, instead of each chunk rediscovering a bad server. A server
/// with only an occasional failure stays in the rotation: moving it back after
/// one failure would send every first attempt to the servers with none, and
/// since only a server that is tried can recover, the install would end up
/// on one server.
final class ContentHostHealth: @unchecked Sendable {
    /// Failures after which a server is demoted: it goes behind every server
    /// that has fewer, and the log says so.
    static let demoteAfter = 3

    private let lock = NSLock()
    private var failures: [String: Int] = [:]
    private var reported = 0
    private let rotates: Bool

    /// `rotates: false` orders by failure count first, as before: one failure
    /// sends a server behind every server with none.
    init(rotates: Bool = true) {
        self.rotates = rotates
    }

    func order(_ hosts: [String], seed: Int) -> [String] {
        guard !hosts.isEmpty else { return hosts }
        let rotated = (0..<hosts.count).map { hosts[($0 + seed) % hosts.count] }
        lock.lock(); let counts = failures; lock.unlock()
        let demoteAfter = Self.demoteAfter
        // Sort key: servers below the demotion point keep the seed rotation;
        // demoted ones follow, fewest failures first, then in rotation order.
        func key(_ entry: (offset: Int, element: String)) -> (Int, Int, Int) {
            let count = counts[entry.element] ?? 0
            if !rotates { return (count, entry.offset, 0) }
            return count >= demoteAfter ? (1, count, entry.offset) : (0, 0, entry.offset)
        }
        return rotated.enumerated()
            .sorted { key($0) < key($1) }
            .map(\.element)
    }

    func preferred(_ origins: [String], seed: Int) -> String? {
        guard !origins.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        let healthy = origins.filter { failures[$0] == nil }
        let tls = healthy.filter { $0.hasPrefix("https://") }
        let pool = tls.isEmpty ? healthy : tls
        return pool.isEmpty ? nil : pool[seed % pool.count]
    }

    func recordFailure(_ host: String, reason: String) {
        lock.lock()
        failures[host, default: 0] += 1
        let report = failures[host] == Self.demoteAfter && reported < 8
        if report { reported += 1 }
        lock.unlock()
        if report {
            let server = CDNEndpoint.server(host)
            DispatchQueue.main.async { SteamLog.event("[steam-cdn] host demoted host=\(server) reason=\(reason)") }
        }
    }

    func recordSuccess(_ host: String) {
        lock.lock()
        if let count = failures[host], count > 0 { failures[host] = count - 1 }
        lock.unlock()
    }
}

/// Diagnostic hint only. Each pending item runs once per attempt. The
/// chunk workers serialize their own writes and never fail a download on log I/O.
final class JournalWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var handle: FileHandle?
    private var failed = false

    init(url: URL) { self.url = url }

    func append(_ key: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return }
        do {
            if handle == nil {
                try Data().write(to: url, options: .atomic)
                handle = try FileHandle(forWritingTo: url)
            }
            try handle?.write(contentsOf: Data((String(key, radix: 16) + "\n").utf8))
        } catch {
            failed = true
            SteamLog.event("[steam-depot] journal write failed")
        }
    }
}

extension URL {
    /// Free bytes on the volume holding this path, or nil when unknown. The
    /// "important usage" figure is 0 or missing on external drives (exFAT and
    /// other user-space file systems), so the plain figure and statfs follow.
    /// Symlinks (drive_c/External/<name>) are resolved to the drive first.
    public var freeSpace: Int64? {
        var url = resolvingSymlinksInPath()
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = values?.volumeAvailableCapacity, plain > 0 { return Int64(plain) }
        var info = statfs()
        if statfs(url.path, &info) == 0, info.f_bavail > 0 { return Int64(info.f_bavail) * Int64(info.f_bsize) }
        return nil
    }
}

// MARK: - Steam Workshop items

extension DepotDownloader {
    /// Downloads one Steam Workshop item stored as content (its
    /// `hcontent_file`): Valve's client keeps an app's Workshop items in the
    /// app's own depot (depot ID = app ID), each item one manifest of it. The
    /// files go into `folder` (steamapps/workshop/content/<app>/<item>), with
    /// the same journal, check and chunk path as a game. Returns the item's
    /// size on disk. SteamWorkshop.swift writes the install record.
    func installWorkshopItem(appID: UInt32, itemID: UInt64, manifestGID: UInt64, into folder: URL,
                             journalDir: URL, record: @escaping @MainActor @Sendable (UInt64) throws -> Void = { _ in },
                             progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> UInt64 {
        guard !busy else { throw MainlandPause(nil, "busy") }
        busy = true
        defer { busy = false }
        let log = SteamCDNLog(app: appID, workshop: true)
        let region = SteamRegionSetting()
        var completed = false
        defer { log.sample(end: completed ? "complete" : Task.isCancelled || region.restricted ? "paused" : "failed") }
        if region.probe { throw MainlandPause(log, "probe") }
        var state = SteamDownloadProgress()
        report(state)
        depotKeys.removeAll()
        depotCache = nil
        let key: Data
        do { key = try await depotKey(log: log, depotID: appID, appID: appID) }
        catch SteamError.depotKeyNotFound where region.strict { throw MainlandPause(log, "denied") }
        let account = session.steamID
        func onlinePlan(_ verified: DepotManifest?) async throws -> DepotPlan {
            let directory: Directory
            try Task.checkCancellation()
            if session.steamID == 0 { try await session.ensureConnected() }
            if let provider = contentHosts, !region.restricted { directory = Directory(hosts: try await provider(appID)) }
            else { directory = try await contentServers(appID: appID, region: region, log: log, workshop: true) }
            try checkSession(account)
            let hosts = directory.hosts
            if region.strict {
                guard !directory.regional.isEmpty else { throw MainlandPause(log, "no-route") }
                forgetAuthorization()
                return try await mainlandPlan(directory, account: account, app: appID, depot: appID, gid: manifestGID,
                    key: key, branch: nil, allowHTTP: region.mainlandAllowHTTP,
                    allowHTTPToken: region.mainlandAllowHTTP, target: folder, log: log, health: ContentHostHealth(rotates: rotatesContentServers),
                    verified: verified)
            }
            guard !hosts.isEmpty else { throw SteamError.chunkDownloadFailed("No content servers are available.") }
            let manifest: DepotManifest
            if let verified { manifest = verified }
            else {
                (manifest, _) = try await fetchManifest(log: log, depotID: appID, appID: appID, manifestGID: manifestGID, key: key, hosts: hosts)
            }
            let pool = Array(hosts.prefix(hostPoolSize))
            let auth = await cdnAuthFragments(log: log, depotID: appID, appID: appID, hosts: pool)
            return DepotPlan(depotID: appID, manifestGID: manifestGID, key: key, manifest: manifest, hosts: pool, auth: auth,
                             declaredSize: manifest.totalUncompressedSize, health: ContentHostHealth(rotates: rotatesContentServers), installURL: folder)
        }
        let local: DepotPlan
        if let (manifest, _) = await trustedManifest(depot: appID, gid: manifestGID, key: key) {
            local = DepotPlan(depotID: appID, manifestGID: manifestGID, key: key, manifest: manifest,
                              hosts: [], auth: [:], strict: region.strict, deferredOwner: appID,
                              declaredSize: manifest.totalUncompressedSize, health: ContentHostHealth(rotates: rotatesContentServers), installURL: folder)
        } else { local = try await onlinePlan(nil) }
        try checkSession(account)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let prepared = try await Self.prepareFiles(plans: [local], journalDir: journalDir)
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.reusedBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-workshop] download begin app=\(appID) item=\(itemID) files=\(prepared.fileCount) bytes=\(prepared.totalUncompressed)")
        var work = prepared.pending
        let verifyStarted = SteamCDNLog.now
        try await checkExisting(plans: [local], prepared: prepared, work: &work, state: &state, report: report)
        let plan: DepotPlan
        if local.deferredOwner != nil && !work[0].isEmpty { plan = try await onlinePlan(local.manifest) }
        else { plan = local }
        log.event("verify-existing-ms=\(SteamCDNLog.ms(verifyStarted)) reused-B=\(state.reusedBytes) resume-and-reused-B=\(state.doneBytes)")
        let journal = JournalWriter(url: prepared.journals[0])
        let items = work[0], paths = prepared.paths[0], attempts = attemptsPerChunk
        log.beginChunks()
        let started = Date(), resumedBytes = state.doneBytes
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (UInt64, UInt64).self) { group in
            var next = 0
            func enqueue() {
                guard next < items.count else { return }
                let item = items[next]; next += 1
                let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                let path = paths[item.file]
                group.addTask {
                    try await Self.fetchChunk(chunk, plan: plan, log: log, path: path, attempts: attempts, seed: item.file &+ item.chunk)
                    journal.append(item.key)
                    return (item.key, UInt64(chunk.compressedSize))
                }
            }
            for _ in 0..<min(maxConcurrentChunks, items.count) { enqueue() }
            for try await (_, bytes) in group {
                state.doneBytes += bytes
                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.25 {
                    lastReport = now
                    let elapsed = now.timeIntervalSince(started)
                    if elapsed > 1 { state.bytesPerSecond = Double(state.doneBytes &- resumedBytes) / elapsed }
                    report(state)
                }
                enqueue()
            }
        }
        state.phase = .finishing
        report(state)
        try Task.checkCancellation()
        if region.strict {
            let checking = Task.detached(priority: .userInitiated) { try Self.verifyStaged([plan], prepared) }
            try await withTaskCancellationHandler(operation: { try await checking.value }, onCancel: { checking.cancel() })
            try Task.checkCancellation()
            if session.steamID == 0 { try await session.ensureConnected() }
            try checkSession(account)
        }
        try await Self.publish(prepared.publication, in: journalDir, plans: [plan]) {
            try Task.checkCancellation()
            try record(prepared.totalUncompressed)
        }
        SteamLog.event("[steam-workshop] download complete app=\(appID) item=\(itemID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        completed = true
        return prepared.totalUncompressed
    }
}
