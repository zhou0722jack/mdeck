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
#if canImport(CryptoKit)
import CryptoKit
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
/// to an account that owns the depot. Manifests use HTTPS. Public encrypted
/// chunks may also use restricted regional HTTP after separate CM consent.
///
/// Behaviour:
/// - All manifests are fetched first, so progress covers the whole install.
/// - Completed chunks are journaled per depot manifest; a cancelled, failed or
///   interrupted install resumes without re-fetching them.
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
    private var depotKeys: [String: Data] = [:]
    /// "account|app|depot|origin" -> "?auth=…" fragment and when to ask again. The
    /// downloader lives for the app run: a token is reused only until Steam's
    /// expiry, and a failed request only briefly, so Try again asks afresh.
    private var cdnAuthTokens: [String: (fragment: String, until: Date)] = [:]
    private let attemptsPerChunk = SteamCDN.candidateLimit

    private nonisolated static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config, delegate: SteamCDNRedirectPolicy(), delegateQueue: nil)
    }()

    #if !os(iOS)
    /// Scripted host tests only. No production override of the Steam directory.
    var contentHosts: ((_ appID: UInt32) async throws -> [String])?
    #endif

    init(session: SteamCMSession) {
        self.session = session
    }

    // MARK: - Public API

    /// Download an app into `steamApps/common/<installdir>` and write its
    /// appmanifest. Returns the install folder. Throws CancellationError when
    /// the calling task is cancelled; completed chunks stay journaled.
    func install(_ app: SteamAppInfo, steamApps: URL,
                 ownedDepots: @escaping () async -> Set<UInt32>? = { nil },
                 progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> URL {
        // DLC depots come along when the account's licenses include them.
        var ownedDLC: Set<UInt32> = []
        if app.depots.contains(where: { $0.dlcAppID != nil }) { ownedDLC = await ownedDepots() ?? [] }
        let depots = app.installDepots(ownedDLC: ownedDLC)
        guard !depots.isEmpty else { throw SteamError.depotNotFound(app.appID) }
        // Before the key requests, so a refused depot still has its selection logged.
        SteamLog.event("[steam-depot] selection app=\(app.appID) build=\(app.branchBuildID) branch=\(app.branch) language=\(app.depotLanguage)/\(app.gameLanguage) \(app.depotSelectionSummary(ownedDLC: ownedDLC))")

        let folderName = SteamInstallFiles.safeFolderName(app.installDir.isEmpty ? "app_\(app.appID)" : app.installDir)
        let installURL = steamApps.appendingPathComponent("common", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        let journalDir = steamApps.appendingPathComponent("downloading", isDirectory: true)
            .appendingPathComponent("\(app.appID)", isDirectory: true)
        try FileManager.default.createDirectory(at: installURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)

        var state = SteamDownloadProgress()
        report(state)

        let settings = SteamCDNSettings()
        let run = ManifestRun(depotCache: steamApps.appendingPathComponent("depotcache", isDirectory: true), limit: settings.manifests)
        defer { run.finish(app: app.appID) }
        let redists = app.redistDepots()
        let ownersToCheck = Set(depots.map { app.freeToDownload ? app.appID : ($0.fromApp ?? app.appID) } + redists.compactMap(\.fromApp))
        async let directory = contentServers(apps: ownersToCheck, settings: settings)

        // 1. Keys, manifests and per-host authorization for every depot.
        state.step = .fileList
        report(state)
        let prepStarted = Date()
        var requests: [ManifestRequest] = []
        var seen = Set<UInt32>()
        var licenseSkipped: [UInt32] = []
        // The logged-on account, for the install record. Read while the session
        // is connected: it idles out during a long download.
        var accountID: UInt64 = 0
        for depot in depots {
            try Task.checkCancellation()
            guard let gid = depot.manifestID(app.branch), seen.insert(depot.depotID).inserted else { continue }
            let key: Data
            do {
                key = try await depotKey(depotID: depot.depotID, appID: app.appID)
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
                throw SteamError.depotKeyNotFound(refused)
            }
            if session.steamID != 0 { accountID = session.steamID }
            let contentAppID = !app.freeToDownload ? (depot.fromApp ?? app.appID) : app.appID
            // A beta's own manifest is requested under its branch name.
            requests.append(ManifestRequest(depot: depot, appID: contentAppID, gid: gid, key: key,
                                            branch: depot.hasOwnManifest(app.branch) ? app.branch : nil,
                                            installURL: installURL,
                                            publicGame: settings.publicChunks && app.type == .game &&
                                                (app.freeToDownload || app.isFreeApp) && app.branch == SteamAppInfo.publicBranch &&
                                                depot.dlcAppID == nil && depot.fromApp == nil && gid == depot.publicManifestID))
        }
        let pools = try await directory
        var plans = try await planManifests(requests, pools: pools, run: run, limit: settings.manifests)
        // Redistributables the game names (Steamworks Common Redistributables):
        // into the owner's own folder, as Valve's client installs them. Optional:
        // a depot that cannot be planned is logged and left out.
        var redistDepots: [SteamAppInfo.DepotInfo] = []
        for depot in redists {
            try Task.checkCancellation()
            guard let gid = depot.publicManifestID, let ownerID = depot.fromApp,
                  let owner = app.sharedOwners[ownerID], seen.insert(depot.depotID).inserted else { continue }
            let ownerFolder = SteamInstallFiles.safeFolderName(owner.installDir)
            guard !ownerFolder.isEmpty else { continue }
            let ownerURL = steamApps.appendingPathComponent("common", isDirectory: true)
                .appendingPathComponent(ownerFolder, isDirectory: true)
            do {
                let key: Data
                do { key = try await depotKey(depotID: depot.depotID, appID: ownerID) }
                catch SteamError.depotKeyNotFound(_) { key = try await depotKey(depotID: depot.depotID, appID: app.appID) }
                let request = ManifestRequest(depot: depot, appID: ownerID, gid: gid, key: key, branch: nil, installURL: ownerURL)
                let plan = try await planManifest(request, pools: pools, run: run)
                try FileManager.default.createDirectory(at: ownerURL, withIntermediateDirectories: true)
                plans.append(plan)
                redistDepots.append(depot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                SteamLog.event("[steam-redist] skipped app=\(app.appID) depot=\(depot.depotID) owner=\(ownerID) reason=\(type(of: error))")
            }
        }
        try Task.checkCancellation()
        run.prepared(app: app.appID)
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
            if let refused = licenseSkipped.first { throw SteamError.depotKeyNotFound(refused) }
            throw SteamError.depotNotFound(app.appID)
        }

        // 2. Prepare files and load journals off the main actor.
        state.step = .files
        report(state)
        let filesStarted = Date()
        let prepared = try await Self.prepare(plans: plans, journalDir: journalDir)
        // Where the wait before a check or download goes (a repair of a large
        // game spent 20 s here with no sign on screen).
        let stats = run.stats
        func ms(_ seconds: TimeInterval) -> Int { Int(seconds * 1000) }
        SteamLog.event("[steam-depot] prepared app=\(app.appID) depots=\(plans.count) total-ms=\(ms(Date().timeIntervalSince(prepStarted))) "
            + "manifests-ms=\(ms(stats.fetchSeconds)) manifest-cached=\(stats.cached)/\(stats.cached + stats.fetched) manifest-kb=\(stats.bytes >> 10) "
            + "parse-ms=\(ms(stats.parseSeconds)) files-ms=\(ms(Date().timeIntervalSince(filesStarted))) files=\(prepared.fileCount)")
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-depot] install begin app=\(app.appID) depots=\(plans.count) files=\(prepared.fileCount) resume=\(prepared.doneBytes > 0 ? 1 : 0)")

        let remaining = prepared.remainingUncompressed
        if remaining > 0 {
            // Unknown free space does not block the download.
            if let free = installURL.freeSpace, case let available = UInt64(free) {
                if available < remaining { throw SteamError.insufficientDiskSpace(needed: remaining, available: available) }
                let headroom = available - remaining
                if headroom < 1_073_741_824 {
                    let freeMB = headroom / (1024 * 1024)
                    SteamLog.event("[steam-depot] low disk space warning: \(freeMB) MB free after install")
                }
            }
        }

        // 3a. Files already on disk (a repair, an update, a moved game): each is
        // read once, front to back in large blocks, a few files at a time, and
        // only the chunks that do not match are downloaded below.
        var work = prepared.pending
        try await checkExisting(plans: plans, prepared: prepared, work: &work, state: &state, report: report)

        // 3. Chunks: from a PC on this network first when one answers
        // (SteamLANPeer), from the content servers for the rest. Speed counts
        // only what is fetched from here on: bytes resumed or kept by the
        // check are already in doneBytes.
        // Nothing left to fetch (a repair that found every chunk): no PC is asked.
        let installedBuild = Self.installedBuild(appID: app.appID, steamApps: steamApps)
        let peer: SteamPeerChunkSource?
        if work.allSatisfy(\.isEmpty) {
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
        run.health.beginTransfer()
        let resumedBytes = state.doneBytes
        var lastReport = Date.distantPast
        for (index, plan) in plans.enumerated() {
            let journal = try JournalWriter(url: prepared.journals[index])
            defer { journal.close() }
            let work = work[index]
            let paths = prepared.paths[index]
            // A PC answers many requests on one connection at once.
            let maximum = settings.chunks, attempts = attemptsPerChunk
            try await withThrowingTaskGroup(of: (UInt64, UInt64, Bool).self) { group in
                var next = 0
                func enqueue() {
                    guard !Task.isCancelled, next < work.count else { return }
                    let item = work[next]; next += 1
                    let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                    let path = paths[item.file]
                    group.addTask {
                        try await Self.fetchChunk(chunk, plan: plan, peer: peer, path: path, attempts: attempts, seed: item.file &+ item.chunk)
                        return (item.key, UInt64(chunk.compressedSize), false)
                    }
                }
                for _ in 0..<min(maximum, work.count) { enqueue() }
                for try await (key, bytes, reused) in group {
                    journal.append(key)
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
                    enqueue()
                }
            }
        }

        try Task.checkCancellation()
        if state.reusedBytes > 0 {
            SteamLog.event("[steam-depot] checked app=\(app.appID) reused-bytes=\(state.reusedBytes) fetched-bytes=\(state.doneBytes &- resumedBytes)")
        }

        // 4. Install record. Sizes come from the manifests; no tree walk.
        state.phase = .finishing
        report(state)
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
        let custom = plans.flatMap { plan in
            plan.manifest.files.filter { $0.flags & DepotManifest.customExecutableFlag != 0 && !$0.isDirectory }
                .map { $0.filename.replacingOccurrences(of: "/", with: "\\") }
        }
        if !custom.isEmpty { SteamLog.event("[steam-record] custom-executables app=\(app.appID) custom=\(custom.count)") }
        try AppManifestWriter.writeManifest(
            appID: app.appID, name: app.name, installDir: folderName, buildID: app.branchBuildID,
            steamID: accountID, sizeOnDisk: prepared.totalUncompressed,
            steamAppsPath: steamApps.path, installedDepots: own,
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
                try AppManifestWriter.mergeOwnerManifest(ownerAppID: ownerID, ownerName: owner.name, ownerBuildID: owner.buildID,
                                                         installDir: ownerFolder.isEmpty ? folderName : ownerFolder,
                                                         steamID: accountID, steamAppsPath: steamApps.path,
                                                         depots: depots, language: app.gameLanguage)
                written += 1
            }
            SteamLog.event("[steam-shared-record] app=\(app.appID) shared=\(shared.count) owners-written=\(written) owners-skipped=\(skipped)")
        }
        try? FileManager.default.removeItem(at: journalDir)
        run.completed = true
        SteamLog.event("[steam-depot] install complete app=\(app.appID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        return installURL
    }

    /// Whether a previous attempt left resumable progress for this app.
    static func hasPartialDownload(appID: UInt32, steamApps: URL) -> Bool {
        let dir = steamApps.appendingPathComponent("downloading/\(appID)", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".journal") }
    }

    // MARK: - Plan

    private struct ManifestRequest {
        let depot: SteamAppInfo.DepotInfo
        let appID: UInt32
        let gid: UInt64
        let key: Data
        let branch: String?
        let installURL: URL
        var publicGame = false
    }

    private func planManifest(_ request: ManifestRequest, pools: [UInt32: SteamCDN.Pool], run: ManifestRun) async throws -> DepotPlan {
        try Task.checkCancellation()
        guard let pool = pools[request.appID], !pool.hosts.isEmpty else {
            throw SteamError.chunkDownloadFailed(L("No content servers are available."))
        }
        let hosts = pool.hosts
        let id = request.depot.depotID
        let manifest = try await fetchManifest(depotID: id, appID: request.appID, manifestGID: request.gid,
                                               key: request.key, hosts: hosts, run: run, branch: request.branch,
                                               alternate: pool.retryCell != nil)
        try Task.checkCancellation()
        let allow = request.publicGame && manifest.trustedForPublicChunks &&
            !manifest.files.contains { $0.flags & DepotManifest.customExecutableFlag != 0 }
        if !pool.edges.isEmpty && !allow {
            run.health.fallback(request.publicGame ? "manifest-unverified" : "disabled-or-private")
        }
        let auth = await cdnAuthFragments(depotID: id, appID: request.appID, hosts: hosts,
                                          candidates: allow ? pool.edges : [], health: run.health)
        try Task.checkCancellation()
        return DepotPlan(depotID: id, manifestGID: request.gid, key: request.key, manifest: manifest,
                         hosts: hosts, auth: auth, declaredSize: request.depot.publicSizeBytes,
                         health: run.health, installURL: request.installURL, appID: request.appID,
                         alternate: pool.retryCell != nil)
    }

    /// Limit outstanding HTTP/CM work. Mount order (including overlapping paths)
    /// is the input order, never the order in which servers finish.
    private func planManifests(_ requests: [ManifestRequest], pools: [UInt32: SteamCDN.Pool], run: ManifestRun,
                               limit: Int) async throws -> [DepotPlan] {
        try await withThrowingTaskGroup(of: (Int, DepotPlan).self) { group in
            var results = [DepotPlan?](repeating: nil, count: requests.count)
            var next = 0
            func enqueue() {
                guard next < requests.count, !Task.isCancelled else { return }
                let index = next
                next += 1
                group.addTask { @MainActor in
                    (index, try await self.planManifest(requests[index], pools: pools, run: run))
                }
            }
            for _ in 0..<limit { enqueue() }
            for try await (index, plan) in group {
                results[index] = plan
                enqueue()
            }
            try Task.checkCancellation()
            return results.compactMap { $0 }
        }
    }

    /// A depot's short-lived permissions can expire mid-install. A burst of
    /// simultaneous refusals must not generate one CM job per chunk.
    final class ChunkAuthorization: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String]
        private var requested: [String: Double] = [:]
        private var publicEdges: [String: SteamCDN.PublicEdge]
        private var sampledHTTPS = false
        let refresh: @MainActor @Sendable (String) async throws -> String

        init(_ initial: [String: String], edges: [SteamCDN.PublicEdge] = [],
             refresh: @escaping @MainActor @Sendable (String) async throws -> String) {
            values = initial
            publicEdges = Dictionary(uniqueKeysWithValues: edges.map { ($0.origin, $0) })
            self.refresh = refresh
        }

        func candidates() -> (secureFirst: Bool, edges: [String]) {
            lock.lock(); defer { lock.unlock() }
            // Give the secure route the first actual transfer, then compare
            // eligible regional routes on real work, without duplicating bytes.
            defer { sampledHTTPS = true }
            return (!sampledHTTPS, publicEdges.keys.sorted())
        }

        func edge(_ origin: String) -> SteamCDN.PublicEdge? {
            lock.lock(); defer { lock.unlock() }
            return publicEdges[origin]
        }

        func disable(_ origin: String) {
            lock.lock(); defer { lock.unlock() }
            publicEdges.removeValue(forKey: origin)
        }

        subscript(host: String) -> String {
            get { lock.lock(); defer { lock.unlock() }; return values[host] ?? "" }
            set { lock.lock(); values[host] = newValue; lock.unlock() }
        }

        func claim(_ host: String, rejected: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let now = ProcessInfo.processInfo.systemUptime
            guard values[host] == rejected, now >= requested[host, default: -60] + 60 else { return false }
            requested[host] = now
            return true
        }
    }

    struct DepotPlan: Sendable {
        let depotID: UInt32
        let manifestGID: UInt64
        let key: Data
        let manifest: DepotManifest
        let hosts: [String]
        let auth: ChunkAuthorization
        let declaredSize: UInt64
        let health: ContentHostHealth
        /// The folder the depot's files go to: the game's, or for a
        /// redistributable its owner app's.
        let installURL: URL
        var appID: UInt32 = 0
        var alternate = false
    }

    struct WorkItem: Sendable {
        let file: Int
        let chunk: Int
        var key: UInt64 { UInt64(file) << 32 | UInt64(chunk) }
    }

    struct Prepared: Sendable {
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

    private nonisolated static func prepare(plans: [DepotPlan], journalDir: URL) async throws -> Prepared {
        try Task.checkCancellation()
        let fm = FileManager.default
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
        for name in (try? fm.contentsOfDirectory(atPath: journalDir.path)) ?? [] where !journalNames.contains(name) {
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
            let journalURL = journalDir.appendingPathComponent("depot_\(plan.depotID)_\(plan.manifestGID).journal")
            let done = JournalWriter.load(journalURL)
            var paths: [String] = []
            var existing: [Bool] = []
            var pending: [WorkItem] = []
            paths.reserveCapacity(plan.manifest.files.count)
            for (fileIndex, file) in plan.manifest.files.enumerated() {
                if fileIndex % 128 == 0 { try Task.checkCancellation() }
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
                let url = plan.installURL.appendingPathComponent(relative)
                if file.isDirectory {
                    try makeFolder(url)
                    paths.append(""); existing.append(false); continue
                }
                try makeFolder(url.deletingLastPathComponent())
                var before = stat()
                let found = stat(url.path, &before) == 0
                let hadContent = found && before.st_size > 0
                existing.append(hadContent)
                // A regular file already at its manifest length (every file of
                // a repair) needs no open; anything else is created or resized.
                if !(found && (before.st_mode & S_IFMT) == S_IFREG && UInt64(before.st_size) == file.size) {
                    try sizeFile(url.path, to: file.size)
                }
                paths.append(url.path)
                result.fileCount += 1
                result.totalUncompressed += file.size
                var pendingBytes: UInt64 = 0
                for (chunkIndex, chunk) in file.chunks.enumerated() {
                    let item = WorkItem(file: fileIndex, chunk: chunkIndex)
                    result.totalBytes += UInt64(chunk.compressedSize)
                    if done.contains(item.key) {
                        result.doneBytes += UInt64(chunk.compressedSize)
                    } else {
                        pending.append(item)
                        pendingBytes += UInt64(chunk.uncompressedSize)
                    }
                }
                // Space already allocated to an existing file is reused; only
                // its growth needs new space (sparse new files need all of it).
                let beforeSize = hadContent ? UInt64(before.st_size) : 0
                result.remainingUncompressed += hadContent
                    ? (file.size > beforeSize ? file.size - beforeSize : 0) : pendingBytes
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
        folder.path + "\n" + filename.replacingOccurrences(of: "\\", with: "/").lowercased()
    }

    /// Create or resize a file to its manifest length. Existing bytes below
    /// that length are kept so resumed and updated installs reuse them.
    private nonisolated static func sizeFile(_ path: String, to size: UInt64) throws {
        let fd = open(path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed(LF("Cannot create a game file (errno %@).", String(describing: (errno)))) }
        defer { close(fd) }
        var info = stat()
        if fstat(fd, &info) == 0, UInt64(info.st_size) == size { return }
        guard ftruncate(fd, off_t(size)) == 0 else {
            throw SteamError.chunkDownloadFailed(LF("Cannot size a game file (errno %@).", String(describing: (errno))))
        }
    }

    // MARK: - Checking files on disk

    /// Checks every pending chunk of the files that had content before this
    /// install. Matching chunks are journaled and counted as done; `work`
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
        let width = external ? 4 : 8
        let journals = try plans.indices.map { try JournalWriter(url: prepared.journals[$0]) }
        defer { journals.forEach { $0.close() } }
        var bad: [[WorkItem]] = plans.map { _ in [] }
        var keepItems = work
        let started = Date()
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (FileCheck, [Bool]).self) { group in
            var next = 0
            func enqueue() {
                guard next < checks.count else { return }
                let check = checks[next]; next += 1
                group.addTask { (check, try Self.checkFile(check.path, chunks: check.chunks)) }
            }
            for _ in 0..<min(width, checks.count) { enqueue() }
            for try await (check, results) in group {
                for (i, ok) in results.enumerated() {
                    let item = check.items[i], chunk = check.chunks[i]
                    state.checkDone += UInt64(chunk.uncompressedSize)
                    if ok {
                        journals[check.depot].append(item.key)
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

    /// Reads one file once, front to back in 16 MB blocks, and compares each
    /// chunk (sorted by offset) with its SHA-1. A missing or short file fails
    /// the chunks it cannot supply.
    private nonisolated static func checkFile(_ path: String, chunks: [DepotManifest.ChunkEntry]) throws -> [Bool] {
        var results = [Bool](repeating: false, count: chunks.count)
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return results }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = fcntl(fd, F_RDAHEAD, 1)
        let blockSize = 16 << 20
        var block = [UInt8](repeating: 0, count: blockSize)
        var blockStart: UInt64 = 0, blockLength = 0
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        for (i, chunk) in chunks.enumerated() {
            if i % 16 == 0 { try Task.checkCancellation() }
            let length = Int(chunk.uncompressedSize)
            guard chunk.sha.count == Int(CC_SHA1_DIGEST_LENGTH), length > 0, length <= blockSize else { continue }
            // Refill when this chunk is not wholly inside the block.
            if chunk.offset < blockStart || chunk.offset + UInt64(length) > blockStart + UInt64(blockLength) {
                blockStart = chunk.offset
                blockLength = block.withUnsafeMutableBytes { max(0, pread(fd, $0.baseAddress, blockSize, off_t(chunk.offset))) }
                if blockLength < length { continue }
            }
            let start = Int(chunk.offset - blockStart)
            block.withUnsafeBytes { raw in _ = CC_SHA1(raw.baseAddress! + start, CC_LONG(length), &digest) }
            results[i] = Data(digest) == chunk.sha
        }
        return results
    }

    // MARK: - Chunks

    private nonisolated static func fetchChunk(_ chunk: DepotManifest.ChunkEntry, plan: DepotPlan, peer: SteamPeerChunkSource? = nil,
                                               path: String, attempts: Int, seed: Int) async throws {
        if let peer, peer.serves(plan.depotID) {
            do {
                try await fetchChunkFromPeer(chunk, plan: plan, peer: peer, path: path)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if peer.failures < 3 { SteamLog.event("[steam-lan] chunk failed: \(Self.peerFailure(error))") }
                if peer.recordFailure() {
                    SteamLog.event("[steam-lan] off host=\(peer.host) after \(peer.failures) failures; content servers only")
                }
            }
        }
        var lastError: Error = SteamError.chunkDownloadFailed("No content server responded.")
        let candidates = plan.auth.candidates()
        let edges = plan.manifest.trustedForPublicChunks && chunk.crc != 0 ? candidates.edges : []
        var remaining = plan.health.order(plan.hosts + edges, seed: seed)
        if candidates.secureFirst, !edges.isEmpty, let index = remaining.firstIndex(where: plan.hosts.contains) {
            remaining.insert(remaining.remove(at: index), at: 0)
        }
        // Keep an HTTPS escape even if every public service refuses a request.
        let limit = max(1, attempts)
        if remaining.count > limit {
            let secure = plan.hosts.contains(SteamCDN.fallback) ? SteamCDN.fallback : remaining.first(where: plan.hosts.contains)
            remaining = Array(remaining.prefix(limit))
            if let secure, !remaining.contains(secure) { remaining[limit - 1] = secure }
        }
        var refreshed = false
        for attempt in 0..<limit {
            try Task.checkCancellation()
            if remaining.isEmpty {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 300_000_000)
                remaining = plan.health.order(plan.hosts, seed: seed)
            }
            guard !remaining.isEmpty else { break }
            let host = remaining.removeFirst()
            let isPublic = !plan.hosts.contains(host)
            let data: Data
            var started = ProcessInfo.processInfo.systemUptime
            let seconds: Double, bytes: Int
            do {
                let encrypted: Data
                if isPublic {
                    guard let edge = plan.auth.edge(host), plan.manifest.trustedForPublicChunks,
                          plan.manifest.depotID == plan.depotID, plan.manifest.manifestGID == plan.manifestGID else { continue }
                    encrypted = try await PublicChunkTransport.shared.fetch(edge, app: plan.appID, depot: plan.depotID, chunk: chunk)
                    plan.health.received(encrypted.count)
                } else {
                    let pathPrefix = "\(host)/depot/\(plan.depotID)/chunk/\(chunk.shaHex)"
                    let permission = plan.auth[host]
                    do {
                        encrypted = try await download(pathPrefix + permission, health: plan.health)
                    } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && !refreshed {
                        refreshed = true
                        if plan.auth.claim(host, rejected: permission) {
                            plan.auth[host] = try await plan.auth.refresh(host)
                        } else if plan.auth[host] == permission {
                            throw SteamError.contentHTTP(status)
                        }
                        started = ProcessInfo.processInfo.systemUptime
                        encrypted = try await download(pathPrefix + plan.auth[host], health: plan.health)
                    }
                }
                seconds = ProcessInfo.processInfo.systemUptime - started
                bytes = encrypted.count
                try Task.checkCancellation()
                guard chunk.sha.count == 20, bytes == Int(chunk.compressedSize), chunk.uncompressedSize > 0,
                      chunk.uncompressedSize <= ContentDecryptor.maximumChunkBytes else { throw SteamError.checksumMismatch }
                data = try ContentDecryptor.processChunk(encryptedData: encrypted, depotKey: plan.key,
                                                         expectedCRC: chunk.crc, expectedSize: Int(chunk.uncompressedSize))
                guard data.count == Int(chunk.uncompressedSize), sha1(data) == chunk.sha else { throw SteamError.checksumMismatch }
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                if isPublic {
                    plan.auth.disable(host)
                    remaining = remaining.filter(plan.hosts.contains)
                    plan.health.fallback(Self.failureReason(error), host: host)
                }
                plan.health.recordFailure(host, reason: failureReason(error))
                SteamLog.trace("chunk attempt \(attempt + 1) failed: \(failureReason(error))")
                continue
            }
            // A verified chunk proves the CDN worked. Local I/O failures must
            // propagate without re-downloading it or penalizing the server.
            try write(data, to: path, offset: chunk.offset)
            plan.health.recordSuccess(host, bytes: bytes, seconds: seconds, manifest: false, alternate: !isPublic && plan.alternate)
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
        guard response.result == 1 else { throw SteamError.chunkDownloadFailed(LF("The PC answered %@.", String(describing: (response.result)))) }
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

    private nonisolated static func peerFailure(_ error: Error) -> String {
        if case SteamError.chunkDownloadFailed(let message) = error { return message }
        return failureReason(error)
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
                SteamLog.event("[steam-lan] skip: no PC of this account on this network (\(lanText))")
                return nil
            }
            SteamLog.event("[steam-lan] candidates: " + candidates.map { "\($0.name)=\($0.hosts.joined(separator: ","))" }.joined(separator: " "))

            for candidate in candidates {
                for host in candidate.hosts {
                    let report = await Task.detached(priority: .userInitiated) {
                        SteamLANPeer.discover(host: host, clientID: localID, status: ownStatus)
                    }.value
                    guard let status = report.status else {
                        SteamLog.event("[steam-lan] no answer from \(candidate.name) at \(host) (\(report.note))")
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
                        SteamLog.event("[steam-lan] \(status.hostname) did not open app=\(appID) (bytes=\(reply.count) depots=\(served.count))")
                        break
                    }
                    SteamLANSetting.peerClientID = status.clientID
                    let address = report.from.isEmpty ? host : report.from
                    SteamLANSetting.lastHost = address
                    SteamLog.event("[steam-lan] open app=\(appID) pc=\(status.hostname) at \(address):\(server.port) depots=\(served.sorted().map(String.init).joined(separator: ","))")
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
        if case SteamError.transportFailed(_, let code) = error { return "transport\(code)" }
        if let url = error as? URLError { return "url\(url.code.rawValue)" }
        if case SteamError.chunkDecodeFailed = error { return "decode" }
        if case SteamError.decryptionFailed = error { return "decrypt" }
        if case SteamError.checksumMismatch = error { return "checksum" }
        if case SteamError.contentHTTP(let status) = error { return "http\(status)" }
        return "other"
    }

    private nonisolated static func write(_ data: Data, to path: String, offset: UInt64) throws {
        let fd = open(path, O_WRONLY)
        guard fd >= 0 else { throw SteamError.chunkDownloadFailed(LF("Cannot open a game file (errno %@).", String(describing: (errno)))) }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, raw.baseAddress! + written, raw.count - written, off_t(offset) + off_t(written))
                guard n > 0 else { throw SteamError.chunkDownloadFailed(LF("Cannot write a game file (errno %@).", String(describing: (errno)))) }
                written += n
            }
        }
    }

    private nonisolated static func download(_ urlString: String, health: ContentHostHealth? = nil,
                                             directory: Bool = false) async throws -> Data {
        guard let url = URL(string: urlString) else { throw SteamError.chunkDownloadFailed(L("Invalid content URL.")) }
        var trusted = url.scheme == "https" && url.port == nil && url.host.map { host in
            directory ? host == "api.steampowered.com" : SteamCDN.canonical(host) == host
        } == true
        #if !os(iOS)
        if url.scheme == "http" && url.host == "127.0.0.1" && !directory { trusted = true }
        #endif
        guard trusted, url.user == nil, url.password == nil, url.fragment == nil else { throw SteamError.invalidMessage }
        try Task.checkCancellation()
        let data: Data, response: URLResponse
        do {
            (data, response) = try await http.data(for: URLRequest(url: url, timeoutInterval: directory ? 5 : 12))
        } catch {
            try Task.checkCancellation()
            throw SteamCMTransportPolicy.sanitized(error)
        }
        health?.received(data.count)
        try Task.checkCancellation()
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw SteamError.contentHTTP((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return data
    }

    // MARK: - Manifest

    /// Time and bytes spent getting manifests during one install, for the log.
    struct ManifestStats { var cached = 0, fetched = 0, bytes = 0, fetchSeconds: TimeInterval = 0, parseSeconds: TimeInterval = 0 }
    @MainActor private final class ManifestRun {
        let depotCache: URL?
        let health = ContentHostHealth()
        let start = ProcessInfo.processInfo.systemUptime
        var stats = ManifestStats()
        var completed = false
        var preparedLogged = false

        let limit: Int
        init(depotCache: URL?, limit: Int) { self.depotCache = depotCache; self.limit = limit }

        func prepared(app: UInt32) {
            preparedLogged = true
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            SteamLog.event("[steam-cdn] manifests app=\(app) wall-ms=\(elapsed) limit=\(limit) fetched=\(stats.fetched) cached=\(stats.cached) bytes=\(stats.bytes) fetch-sum-ms=\(Int(stats.fetchSeconds * 1000)) parse-sum-ms=\(Int(stats.parseSeconds * 1000))")
        }

        func finish(app: UInt32) {
            let status = completed ? "complete" : (Task.isCancelled ? "paused" : "failed")
            if !preparedLogged { prepared(app: app) }
            SteamLog.event("[steam-cdn] transfer app=\(app) status=\(status) \(health.summary())")
        }
    }

    /// Parsing can inflate a large archive. Only overlap its network wait with
    /// another depot; serialize the allocation and cache rotation across installs.
    private actor ManifestParser {
        // Bind a cached TLS response to the key supplied by the CM. Old,
        // unsealed caches remain usable over HTTPS only.
        private func seal(_ data: Data, key: Data) -> Data? {
            #if canImport(CryptoKit)
            return Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
            #else
            return nil
            #endif
        }

        func read(_ file: URL, depotID: UInt32, gid: UInt64, key: Data, depotCache: URL?) throws -> DepotManifest? {
            try Task.checkCancellation()
            guard let cached = try? Data(contentsOf: file) else { return nil }
            let tag = try? Data(contentsOf: file.appendingPathExtension("mac"))
            if let tag, seal(cached, key: key) != tag { return nil }
            guard var manifest = try? DepotManifest.parse(depotID: depotID, manifestGID: gid, data: cached, depotKey: key),
                  !manifest.files.isEmpty else { return nil }
            manifest.trustedForPublicChunks = tag != nil && (try? DepotManifest.matchesIdentity(cached, depot: depotID, gid: gid)) == true
            try Task.checkCancellation()
            DepotDownloader.keepForValve(manifest, payload: cached, depotID: depotID, manifestGID: gid, depotCache: depotCache)
            return manifest
        }

        func parse(_ raw: Data, depotID: UInt32, gid: UInt64, key: Data, depotCache: URL?, file: URL?) throws -> DepotManifest {
            try Task.checkCancellation()
            let (parsed, payload) = try DepotDownloader.parseManifestKeepingPayload(raw, depotID: depotID, manifestGID: gid, key: key)
            var manifest = parsed
            guard !manifest.files.isEmpty else { throw SteamError.invalidMessage }
            manifest.trustedForPublicChunks = (try? DepotManifest.matchesIdentity(payload, depot: depotID, gid: gid)) == true
            try Task.checkCancellation()
            DepotDownloader.keepForValve(manifest, payload: payload, depotID: depotID, manifestGID: gid, depotCache: depotCache)
            if let file {
                let folder = file.deletingLastPathComponent(), fm = FileManager.default
                try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
                if (try? payload.write(to: file, options: .atomic)) != nil {
                    if let tag = seal(payload, key: key) { try? tag.write(to: file.appendingPathExtension("mac"), options: .atomic) }
                    for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
                    where name.hasPrefix("\(depotID)_") && name != file.lastPathComponent && name.hasSuffix(".manifest") {
                        try? fm.removeItem(at: folder.appendingPathComponent(name).appendingPathExtension("mac"))
                        try? fm.removeItem(at: folder.appendingPathComponent(name))
                    }
                }
            }
            return manifest
        }
    }
    private static let parser = ManifestParser()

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

    private func fetchManifest(depotID: UInt32, appID: UInt32, manifestGID: UInt64,
                               key: Data, hosts: [String], run: ManifestRun, branch: String? = nil,
                               alternate: Bool = false) async throws -> DepotManifest {
        try Task.checkCancellation()
        let cacheFolder = manifestCacheFolder
        let cacheFile = cacheFolder?.appendingPathComponent(Self.manifestCacheName(depotID: depotID, manifestGID: manifestGID, key: key))
        if let cacheFile, FileManager.default.fileExists(atPath: cacheFile.path) {
            let parseStarted = Date()
            let manifest = try await Self.parser.read(cacheFile, depotID: depotID, gid: manifestGID, key: key, depotCache: run.depotCache)
            if let manifest {
                run.stats.cached += 1
                run.stats.parseSeconds += Date().timeIntervalSince(parseStarted)
                return manifest
            }
        }
        let fetchStarted = Date()
        var requestCode = try await manifestRequestCode(depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch)
        var lastError: Error = SteamError.manifestFetchFailed("No content server returned the manifest.")
        let servers = run.health.order(hosts, seed: Int(depotID), manifest: true)
        // "host:status" for each refusal, for the log line when every server refuses.
        var refusals: [String] = []
        var refusedStatus = 0
        // A server that refuses (401/403) is asked again once with a fresh
        // authorization; when no server answers and some refused, the round is
        // repeated once with a fresh request code (it is short-lived and Steam
        // may have answered without one).
        for round in 0..<2 {
            if round == 1 {
                guard !refusals.isEmpty else { break }
                SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) refusals=\(refusals.joined(separator: ",")) retry=fresh-code")
                requestCode = try await manifestRequestCode(depotID: depotID, appID: appID, manifestGID: manifestGID, branch: branch)
                refusals = []
            }
            for host in servers {
                try Task.checkCancellation()
                var auth = await cdnAuthFragment(depotID: depotID, appID: appID, host: host, refresh: round == 1)
                let code = requestCode == 0 ? "" : "/\(requestCode)"
                do {
                    let raw: Data
                    var started = ProcessInfo.processInfo.systemUptime
                    do {
                        raw = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)")
                    } catch SteamError.contentHTTP(let status) where (status == 401 || status == 403) && round == 0 {
                        auth = await cdnAuthFragment(depotID: depotID, appID: appID, host: host, refresh: true)
                        started = ProcessInfo.processInfo.systemUptime
                        raw = try await Self.download("\(host)/depot/\(depotID)/manifest/\(manifestGID)/5\(code)\(auth)")
                    }
                    let seconds = ProcessInfo.processInfo.systemUptime - started
                    let parseStarted = Date()
                    let manifest = try await Self.parser.parse(raw, depotID: depotID, gid: manifestGID, key: key,
                                                               depotCache: run.depotCache, file: cacheFile)
                    try Task.checkCancellation()
                    run.stats.fetched += 1
                    run.stats.bytes += raw.count
                    run.stats.fetchSeconds += parseStarted.timeIntervalSince(fetchStarted)
                    run.stats.parseSeconds += Date().timeIntervalSince(parseStarted)
                    run.health.recordSuccess(host, bytes: raw.count, seconds: seconds, manifest: true, alternate: alternate)
                    return manifest
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    lastError = error
                    if case SteamError.contentHTTP(let status) = error, status == 401 || status == 403 {
                        refusals.append("\(SteamCDN.label(host)):\(status)")
                        refusedStatus = status
                    }
                    run.health.recordFailure(host, reason: Self.failureReason(error))
                }
            }
        }
        if !refusals.isEmpty {
            SteamLog.event("[steam-depot] manifest refused app=\(appID) depot=\(depotID) refusals=\(refusals.joined(separator: ",")) retry=none")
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

    /// Extract the single deflated entry from a manifest ZIP. No zip lib needed —
    /// parse the local file header and inflate the raw deflate stream.
    nonisolated static func unzipSingleFile(_ data: Data) throws -> Data {
        let data = Data(data)  // zero-based indices
        guard data.count > 30,
              data[0] == 0x50, data[1] == 0x4B, data[2] == 0x03, data[3] == 0x04 else {
            throw SteamError.manifestFetchFailed(L("Not a zip"))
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
            throw SteamError.manifestFetchFailed(LF("Bad zip entry (method %@)", String(describing: (method))))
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

    private func depotKey(depotID: UInt32, appID: UInt32) async throws -> Data {
        try Task.checkCancellation()
        try await session.ensureConnected()
        let scope = "\(session.steamID)|\(appID)|\(depotID)"
        if let cached = depotKeys[scope] { return cached }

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
        guard EResult(rawValue: UInt32(keyResponse.eresult))?.isSuccess == true,
              keyResponse.depotID == depotID, keyResponse.depotEncryptionKey.count == 32 else {
            SteamLog.event("[steam-depot] depot-key refused app=\(appID) depot=\(depotID) eresult=\(keyResponse.eresult)")
            throw SteamError.depotKeyNotFound(depotID)
        }

        depotKeys[scope] = keyResponse.depotEncryptionKey
        return keyResponse.depotEncryptionKey
    }

    // MARK: - Manifest Request Code

    private func manifestRequestCode(depotID: UInt32, appID: UInt32, manifestGID: UInt64, branch: String? = nil) async throws -> UInt64 {
        try Task.checkCancellation()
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
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000) }
            let answer = try await session.callServiceMethodWithResult(
                method: .getManifestRequestCode,
                body: encoder.data,
                timeout: 15
            )
            eresult = answer.eresult
            var decoder = ProtobufDecoder(answer.body)
            while let tag = try decoder.readTag() {
                if tag.fieldNumber == 1 {
                    // manifest_request_code is fixed64 on the wire
                    let code = tag.wireType == .fixed64 ? try decoder.readFixed64() : try decoder.readVarint()
                    if eresult == 1, code != 0 { return code }
                    continue
                }
                try decoder.skip(wireType: tag.wireType)
            }
            if eresult == 1 { break }  // No request code needed (older depots)
        }
        if eresult != 1 {
            SteamLog.event("[steam-depot] manifest-code refused app=\(appID) depot=\(depotID) eresult=\(eresult) tries=3")
            throw SteamError.contentRefused(403)
        }
        return 0
    }

    // MARK: - CDN Discovery + Auth

    /// Content server discovery via the public Web API
    /// (IContentServerDirectoryService/GetServersForSteamPipe). No account
    /// token is attached; the directory does not require one.
    enum ServerEligibility: Equatable { case usable, noHTTPS, other }

    /// Directory fields as served by GetServersForSteamPipe: https_support
    /// ("mandatory", "optional", "unavailable"), use_as_proxy, and an optional
    /// allowed_app_ids restriction.
    nonisolated static func serverEligibility(_ server: [String: Any], appID: UInt32) -> ServerEligibility {
        switch SteamCDN.rejection(server, appID: appID) {
        case nil: return .usable
        case .httpOnly: return .noHTTPS
        default: return .other
        }
    }

    private func contentServers(apps: Set<UInt32>, settings: SteamCDNSettings) async throws -> [UInt32: SteamCDN.Pool] {
        try Task.checkCancellation()
        try await session.ensureConnected()
        #if !os(iOS)
        if let contentHosts {
            var pools: [UInt32: SteamCDN.Pool] = [:]
            for app in apps { pools[app] = SteamCDN.Pool(hosts: try await contentHosts(app)) }
            return pools
        }
        #endif
        SteamLog.event("[steam-cdn] mode=\(settings.cell == nil ? "auto" : "manual") chunks=\(settings.chunks) manifests=\(settings.manifests) public=\(settings.publicChunks)")
        return try await SteamCDN.discover(apps: apps, automatic: session.cellID, manual: settings.cell) { cell in
            try await Self.download(SteamCDN.directoryURL(cell), directory: true)
        }
    }

    nonisolated static func usableContentHost(_ host: String) -> Bool {
        SteamCDN.canonical(host) != nil
    }

    /// The authorization fragments for every host of a depot's pool, asked
    /// for at once rather than one round trip after another.
    private func cdnAuthFragments(depotID: UInt32, appID: UInt32, hosts: [String],
                                  candidates: [SteamCDN.PublicEdge] = [], health: ContentHostHealth? = nil) async -> ChunkAuthorization {
        let account = session.steamID
        let initial = await withTaskGroup(of: (String, String?).self) { group in
            for host in hosts {
                group.addTask { @MainActor in (host, await self.cdnAuthFragment(depotID: depotID, appID: appID, host: host)) }
            }
            for edge in candidates where edge.app == appID {
                group.addTask { @MainActor in
                    let allowed = await self.publicPermission(edge, depot: depotID, account: account)
                    return (edge.origin, allowed ? "" : nil)
                }
            }
            var auth: [String: String] = [:]
            for await (host, fragment) in group {
                if let fragment { auth[host] = fragment }
                else { health?.fallback("token-required-or-unconfirmed", host: host) }
            }
            return auth
        }
        let edges = candidates.filter { initial[$0.origin] == "" && account == session.steamID }
        return ChunkAuthorization(initial.filter { hosts.contains($0.key) }, edges: edges) { host in
            try Task.checkCancellation()
            guard hosts.contains(host) else { throw SteamError.invalidMessage }
            try await self.session.ensureConnected()
            guard self.session.steamID == account else { throw SteamError.disconnected }
            return await self.cdnAuthFragment(depotID: depotID, appID: appID, host: host, refresh: true)
        }
    }

    // A failed, refused or malformed CM reply is never a public grant. Do
    // not send a token, even if removing the query might happen to work.
    private func publicPermission(_ edge: SteamCDN.PublicEdge, depot: UInt32, account: UInt64) async -> Bool {
        guard account != 0, account == session.steamID, !Task.isCancelled else { return false }
        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: depot)
        encoder.writeString(fieldNumber: 2, value: edge.host)
        encoder.writeUInt32(fieldNumber: 3, value: edge.app)
        do {
            let answer = try await session.callServiceMethodWithResult(method: .getCDNAuthToken, body: encoder.data, timeout: 4)
            guard answer.eresult == 1, account == session.steamID, !Task.isCancelled else { return false }
            var decoder = ProtobufDecoder(answer.body)
            var empty = false
            while let tag = try decoder.readTag() {
                switch tag.fieldNumber {
                case 1:
                    guard !empty, tag.wireType == .lengthDelimited, try decoder.readBytes().isEmpty else { return false }
                    empty = true
                case 2:
                    guard tag.wireType == .varint, try decoder.readVarint() == 0 else { return false }
                default: return false
                }
            }
            return empty
        } catch { return false }
    }

    /// Drops every kept content-server authorization, so the next install
    /// asks Steam again (after the servers refused a download).
    func forgetAuthorization() {
        cdnAuthTokens.removeAll()
        depotKeys.removeAll()
    }

    /// Unified-service GetCDNAuthToken → "?auth=…" query fragment for this
    /// depot on this host. An empty token is normal outside regional edge
    /// networks. Cached per depot and host until Steam's expiry (a failed
    /// request for a minute); `refresh` asks again whatever is cached.
    private func cdnAuthFragment(depotID: UInt32, appID: UInt32, host: String, refresh: Bool = false) async -> String {
        guard !Task.isCancelled else { return "" }
        let cacheKey = "\(session.steamID)|\(appID)|\(depotID)|\(host)"
        if !refresh, let cached = cdnAuthTokens[cacheKey], cached.until > Date() { return cached.fragment }

        // host_name must be the bare hostname, not the https:// URL
        let bareHost = URL(string: host)?.host ?? host

        var encoder = ProtobufEncoder()
        encoder.writeUInt32(fieldNumber: 1, value: depotID)  // depot_id = 1
        encoder.writeString(fieldNumber: 2, value: bareHost) // host_name = 2
        encoder.writeUInt32(fieldNumber: 3, value: appID)    // app_id = 3

        do {
            try await session.ensureConnected()
            try Task.checkCancellation()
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
            try Task.checkCancellation()
            if answer.eresult != 1 { token = "" }
            let fragment = token.isEmpty ? "" : (token.hasPrefix("?") ? token : token.hasPrefix("&") ? "?" + String(token.dropFirst()) : "?auth=\(token)")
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
            if answer.eresult != 1 { SteamLog.trace("content authorization eresult=\(answer.eresult)") }
            cdnAuthTokens[cacheKey] = (fragment, until)
            return fragment
        } catch {
            if Task.isCancelled { return "" }
            SteamLog.trace("content authorization request failed; continuing without a token")
            cdnAuthTokens[cacheKey] = ("", Date().addingTimeInterval(60))
            return ""
        }
    }
}

/// Per-install samples, never persisted. Only validated content trains the
/// estimator. No probe traffic: try unsampled directory entries on real work.
final class ContentHostHealth: @unchecked Sendable {
    private struct Sample {
        var latency: Double
        var rate: Double
        var count = 1
        var cost: Double { latency + 524288 / max(1, rate) }
    }

    private let lock = NSLock()
    private var failures: [String: Int] = [:]
    private var samples: [String: Sample] = [:]
    private var manifests: [String: Sample] = [:]
    private var reported = 0
    private var totalFailures = 0
    private var transferred: UInt64 = 0
    private var verified: UInt64 = 0
    private var start: Double?
    private var sequence = 0
    private var lastReport: Double = 0
    private var lastBytes: UInt64 = 0
    private var byteTotals: [String: UInt64] = [:]
    private var rejections: Set<String> = []
    private static func scheme(_ host: String) -> String {
        host.hasPrefix("http://") ? "http" : "https"
    }

    func fallback(_ reason: String, host: String? = nil) {
        let label = host.map(SteamCDN.label) ?? "none"
        lock.lock()
        let report = rejections.count < 8 && rejections.insert(label + reason).inserted
        lock.unlock()
        if report { SteamLog.event("[steam-cdn] fallback=https host=\(label) reason=\(reason)") }
    }

    func beginTransfer(at now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock(); defer { lock.unlock() }
        start = now
        lastReport = now
    }

    func received(_ count: Int) {
        lock.lock(); defer { lock.unlock() }
        transferred += UInt64(count)
    }

    func summary() -> String {
        lock.lock(); defer { lock.unlock() }
        let seconds = max(0.001, start.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
        let hosts = byteTotals.keys.sorted().map { "\(Self.scheme($0))/\(SteamCDN.label($0)):\(byteTotals[$0]!)" }.joined(separator: ",")
        let rate = verified >= 262144 && seconds >= 1 ? String(Int(Double(verified) / seconds)) : "warming"
        return "received-bytes=\(transferred) verified-bytes=\(verified) ms=\(Int(seconds * 1000)) verified-bytes/s=\(rate) failures=\(totalFailures) bytes-by-host=\(hosts)"
    }

    func order(_ hosts: [String], seed: Int, manifest: Bool = false) -> [String] {
        guard !hosts.isEmpty else { return hosts }
        lock.lock()
        sequence &+= 1
        let counts = failures, stats = manifest ? manifests : samples, explore = sequence % 32 == 0
        lock.unlock()
        let rotated = (0..<hosts.count).map { hosts[($0 + seed) % hosts.count] }
        func score(_ host: String) -> (Int, Int, Double) {
            let reserve = host == SteamCDN.fallback && stats[host] == nil && hosts.contains { $0 != SteamCDN.fallback && $0.hasPrefix("https://") }
            let cost = stats[host].map { $0.cost * (Self.scheme(host) == "http" ? 1.15 : 1.0) } ?? 0
            return (counts[host, default: 0], reserve ? 1 : 0, explore ? 0 : cost)
        }
        return rotated.enumerated()
            .sorted { lhs, rhs in
                let a = score(lhs.element), b = score(rhs.element)
                return a == b ? lhs.offset < rhs.offset : a < b
            }
            .map(\.element)
    }

    func recordFailure(_ host: String, reason: String) {
        lock.lock()
        failures[host, default: 0] += 1
        totalFailures += 1
        let report = reported < 8
        if report { reported += 1 }
        lock.unlock()
        if report {
            SteamLog.event("[steam-cdn] fallback=next host=\(SteamCDN.label(host)) protocol=\(Self.scheme(host)) reason=\(reason)")
        }
    }

    func recordSuccess(_ host: String, bytes: Int, seconds: Double, manifest: Bool, alternate: Bool = false,
                       at now: Double = ProcessInfo.processInfo.systemUptime) {
        let duration = max(0.001, seconds), rate = Double(bytes) / duration
        lock.lock()
        let previous = manifest ? manifests[host] : samples[host]
        let first = manifest ? previous == nil : byteTotals[host] == nil
        var sample = Sample(latency: duration, rate: rate)
        if let previous {
            sample.latency = 0.75 * previous.latency + 0.25 * duration
            sample.rate = 0.75 * previous.rate + 0.25 * rate
            sample.count = previous.count + 1
        }
        var interval: String?
        if manifest { manifests[host] = sample }
        else {
            if bytes >= 1024 { samples[host] = sample }
            verified += UInt64(bytes)
            byteTotals[host, default: 0] += UInt64(bytes)
            let elapsed = now - lastReport
            if start != nil && elapsed >= 10 {
                let delta = verified - lastBytes
                let speed = delta >= 262144 ? String(Int(Double(delta) / elapsed)) : "warming"
                interval = "window-ms=\(Int(elapsed * 1000)) window-bytes=\(delta) window-bytes/s=\(speed)"
                lastReport = now
                lastBytes = verified
            }
        }
        if let count = failures[host], count > 0 { failures[host] = count - 1 }
        lock.unlock()
        if first {
            let route = host == SteamCDN.fallback ? "akamai" : (alternate ? "directory" : "no")
            SteamLog.event("[steam-cdn] selected=\(SteamCDN.label(host)) protocol=\(Self.scheme(host)) stage=\(manifest ? "manifest" : "chunk") fallback=\(route) bytes=\(bytes) ms=\(Int(duration * 1000))")
        }
        if let interval { SteamLog.event("[steam-cdn] transfer status=active \(interval) \(summary())") }
    }
}

/// Append-only record of completed chunks for one depot manifest. Lines are
/// hexadecimal work-item keys. A lost tail only causes those chunks to be
/// fetched again.
final class JournalWriter {
    private let handle: FileHandle
    private var buffer = ""
    private var pending = 0

    init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try FileHandle(forUpdating: url)
        // A previous attempt killed mid-write can leave a partial last line;
        // start on a fresh line so the first new key is not glued onto it.
        let end = handle.seekToEndOfFile()
        if end > 0 {
            handle.seek(toFileOffset: end - 1)
            if handle.readData(ofLength: 1) != Data([0x0A]) { buffer = "\n" }
            handle.seekToEndOfFile()
        }
    }

    func append(_ key: UInt64) {
        buffer += String(key, radix: 16) + "\n"
        pending += 1
        if pending >= 64 { flush() }
    }

    func flush() {
        guard !buffer.isEmpty else { return }
        handle.write(Data(buffer.utf8))
        buffer = ""; pending = 0
    }

    func close() {
        flush()
        try? handle.close()
    }

    static func load(_ url: URL) -> Set<UInt64> {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var keys = Set<UInt64>()
        for line in text.split(separator: "\n") { if let key = UInt64(line, radix: 16) { keys.insert(key) } }
        return keys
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
                             journalDir: URL,
                             progress report: @escaping (SteamDownloadProgress) -> Void) async throws -> UInt64 {
        var state = SteamDownloadProgress()
        report(state)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let settings = SteamCDNSettings()
        let run = ManifestRun(depotCache: nil, limit: 1)
        defer { run.finish(app: appID) }
        let routes = try await contentServers(apps: [appID], settings: settings)[appID]
        let hosts = routes?.hosts ?? []
        guard !hosts.isEmpty else { throw SteamError.chunkDownloadFailed(L("No content servers are available.")) }
        let key = try await depotKey(depotID: appID, appID: appID)
        let manifest = try await fetchManifest(depotID: appID, appID: appID, manifestGID: manifestGID, key: key,
                                               hosts: hosts, run: run, alternate: routes?.retryCell != nil)
        let pool = hosts
        let auth = await cdnAuthFragments(depotID: appID, appID: appID, hosts: pool)
        try Task.checkCancellation()
        run.prepared(app: appID)
        let plan = DepotPlan(depotID: appID, manifestGID: manifestGID, key: key, manifest: manifest, hosts: pool, auth: auth,
                             declaredSize: manifest.totalUncompressedSize, health: run.health, installURL: folder,
                             appID: appID, alternate: routes?.retryCell != nil)
        let prepared = try await Self.prepare(plans: [plan], journalDir: journalDir)
        state.totalBytes = prepared.totalBytes
        state.doneBytes = prepared.doneBytes
        state.phase = .downloading
        report(state)
        SteamLog.event("[steam-workshop] download begin app=\(appID) item=\(itemID) files=\(prepared.fileCount) bytes=\(prepared.totalUncompressed)")
        if let free = folder.freeSpace, UInt64(free) < prepared.remainingUncompressed {
            throw SteamError.insufficientDiskSpace(needed: prepared.remainingUncompressed, available: UInt64(free))
        }
        var work = prepared.pending
        try await checkExisting(plans: [plan], prepared: prepared, work: &work, state: &state, report: report)
        let journal = try JournalWriter(url: prepared.journals[0])
        defer { journal.close() }
        let items = work[0], paths = prepared.paths[0], attempts = attemptsPerChunk
        let started = Date(), resumedBytes = state.doneBytes
        run.health.beginTransfer()
        var lastReport = Date.distantPast
        try await withThrowingTaskGroup(of: (UInt64, UInt64).self) { group in
            var next = 0
            func enqueue() {
                guard !Task.isCancelled, next < items.count else { return }
                let item = items[next]; next += 1
                let chunk = plan.manifest.files[item.file].chunks[item.chunk]
                let path = paths[item.file]
                group.addTask {
                    try await Self.fetchChunk(chunk, plan: plan, path: path, attempts: attempts, seed: item.file &+ item.chunk)
                    return (item.key, UInt64(chunk.compressedSize))
                }
            }
            for _ in 0..<min(settings.chunks, items.count) { enqueue() }
            for try await (key, bytes) in group {
                journal.append(key)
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
        try Task.checkCancellation()
        state.phase = .finishing
        report(state)
        try? FileManager.default.removeItem(at: journalDir)
        run.completed = true
        SteamLog.event("[steam-workshop] download complete app=\(appID) item=\(itemID) bytes=\(prepared.totalUncompressed) seconds=\(Int(Date().timeIntervalSince(started)))")
        return prepared.totalUncompressed
    }
}
