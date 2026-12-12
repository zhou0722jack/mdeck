import Foundation
import CryptoKit
import Darwin

/// Immutable Valve steam_client_win64 release. Only the regular "file" entries,
/// not zipvz or the two regional variants. SteamWin64.tsv pins extracted files.
enum SteamClient64Bootstrap {
    typealias Package = SteamRuntimeFiles.Package
    typealias Progress = @Sendable (String, Double) async -> Void
    static let directory = "Program Files/Steam Client"
    static let version = "1794536281"
    static let packages = [
        Package(file: "tenfoot_images_all.zip.86419c7a56c12dd107b5e0d46f50c8a9b121f3cc", bytes: 6582204, sha256: "990676bc29d01736477c6b571b5048258a6156284ef242503112fc68567cbf01"),
        Package(file: "steamui_websrc_all.zip.6b12af2378a42fe50e9fc3d8b636c5679e917581", bytes: 35981544, sha256: "c4ef0ef15369de9076657e67af5b218d95d71402ed3f92a1b3d096fb06a7b69b"),
        Package(file: "resources_misc_all.zip.99ed79ed868d732d8e9e9a45444b8f003191e3dd", bytes: 4317962, sha256: "187e562403c7544af7162e08baf7677d030ad6f60947c2cdc7dcbcbf0a7a7fe6"),
        Package(file: "resources_hidpi_all.zip.a110d78e994c028dc1c412951e87a0c4e9c819f7", bytes: 98371, sha256: "5bdb97ec734f035c1d06a59b62980028b1b05b920c544ae3673b1a515d3d507e"),
        Package(file: "resources_all.zip.641e9eb30f1b8d771a28818779c8cbcc79e4f04b", bytes: 4302726, sha256: "711185e036f0b82efb2aa83341cfea3b2dfed511c532ae75b061b5e6d0a3d9c7"),
        Package(file: "strings_en_all.zip.feda688b91f12c45b6e576c6ca63705793617543", bytes: 114068, sha256: "920283d1b37cd256b9f9bb48a81dea72da0cf7cca86cfefcb2313d9433713146"),
        Package(file: "strings_all.zip.93ea36a0c61c152f06f19f63d24b61ff80bcae40", bytes: 3995770, sha256: "b0d2e3d669df3df77a005c2fad2f4e4e9f564d1b1a44ae15c3b5a0193330874e"),
        Package(file: "public_all.zip.d42bb278ed29446f3636f529f7f779a9bfa83a97", bytes: 32358864, sha256: "0a2e5641b37e30084a457bd4e0d740f1e6c477ca779190fd6365b8f97041cb00"),
        Package(file: "bins_hardware_all.zip.e65a97a5ff9cc871c6eb6ce53f1b7d334ad534b6", bytes: 386536, sha256: "972b1c47706efcd9dc3bb668e9a17599d1b4300481e83697128defb97b0f5f54"),
        Package(file: "steamui_websrc_sounds_all.zip.74727ca40ef88c5012bb631488fd285418dce825", bytes: 4676203, sha256: "c823bd39d234e7d9a5fdb5ec6605eae3f175e52bb847725e8826ff526a61641c"),
        Package(file: "steamui_websrc_movies_all.zip.40e78cdda48e9a8a74baf614e0cdc7a6b96d26d1", bytes: 10900690, sha256: "885a32533327f0fd5ea98e6c6f13552e965cab4852dad7ce9ccf3d929d726b5b"),
        Package(file: "bins_codecs_win64.zip.8216c755efbb8503887f2fff15f958cf4b05157d", bytes: 13244990, sha256: "532799cfdfba17fc60a19b86e5d1ded28b9bef01bf9c50bb21f9fac73caa8204"),
        Package(file: "bins_misc_win64.zip.4c1d0b49bd099b4f2cc0830903cdc78f9a5ecb9f", bytes: 16947706, sha256: "5f19b284da85622418e4bfc1a5cc8e76684633b1f12ec06c7a8c82676edbf7b6"),
        Package(file: "bins_hardware_win64.zip.827a01a60b8b7fd6c3df0f00c938f6c97b03276b", bytes: 8537645, sha256: "0c6dbf35a61502b59da0477e09aa212b0acf0ef542815eb5f357feb264dadc62"),
        Package(file: "bins_win64.zip.119a215939f1426cff28bdf03a5c55fcd865720c", bytes: 64658652, sha256: "5c9337cc6712adc696db81d483cc63663559bcf8604539f6b745883f505526d6"),
        Package(file: "bins_cef_win64.zip.c5d42279d6cd6d180eafa9297eddcf77badc871a", bytes: 148409167, sha256: "2e6056fc7f8f23b7703b2e5dd4fd4cfdaf17942349afc58094e1c00f250ddcee"),
        Package(file: "bins_webhelpers_win64.zip.68246d7b67427fae6b7dc9d6aafb56c2f89b4add", bytes: 3680781, sha256: "d4343a78e7807b0044fc1ceca69b13f5d934eb4f82e4f0d4068c9833651e6b08"),
        Package(file: "steam_win64.zip.42bca491d43dcfea62720044b1b8abdbb185b3fc", bytes: 2696423, sha256: "3f23dea515f9ef1470fd69283603f6852a823598de0b11f743f97592e27bf49f"),
    ]
    static let cef = "bin/cef/cef.win64/"
    static let pair = [cef + "libcef.dll", cef + "chrome_elf.dll"]
    static let images = ["steam.exe", "steamclient64.dll", "steamui.dll", cef + "steamwebhelper.exe"] + pair
    static let critical = images + ["steamclient.dll", "steam.signatures", "steamui/index.html",
                                    cef + "resources.pak", cef + "icudtl.dat"]
    private static let fm = FileManager.default
    private static let invalid = SteamRuntimeFiles.Failure.invalidPackage

    struct Pin {
        let package: Int
        let digest: String
    }
    static func index(_ file: URL) throws -> [String: Pin] {
        guard try SteamCEFPoolPatch.digest(file) == "c80c66485153416aa7f14e2ad3b6dbf9cda26e87afd1c27721c91dcbb545deaf" else { throw invalid }
        var result: [String: Pin] = [:]
        for row in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
            let parts = row.split(separator: "\t")
            guard parts.count == 3, let id = Int(parts[0]), packages.indices.contains(id),
                  parts[1].count == 64 else { throw invalid }
            let key = String(parts[2])
            guard SteamRuntimeFiles.validPath(key), result[key] == nil else { throw invalid }
            result[key] = Pin(package: id, digest: String(parts[1]))
        }
        guard result.count == 6630, critical.allSatisfy({ result[$0] != nil }) else { throw invalid }
        return result
    }

    // Resolve legacy mixed-case names once per directory. lstat also rejects
    // dangling links, FIFOs and aliases, even on a case-sensitive drive.
    struct Paths {
        var entries = [String: [String: [String]]]()
        mutating func resolve(_ relative: String, under root: URL, folder: Bool = false) throws -> URL {
            guard SteamRuntimeFiles.validPath(relative) else { throw SteamRuntimeFiles.Failure.conflict }
            var url = root
            let parts = relative.split(separator: "/").map(String.init)
            for (i, name) in parts.enumerated() {
                let path = url.path
                if entries[path] == nil {
                    let names = fm.fileExists(atPath: path) ? try fm.contentsOfDirectory(atPath: path) : []
                    entries[path] = Dictionary(grouping: names, by: { $0.lowercased() })
                }
                let matches = entries[path]?[name.lowercased()] ?? []
                guard matches.count <= 1 else { throw SteamRuntimeFiles.Failure.conflict }
                let dir = folder || i < parts.count - 1
                url.appendPathComponent(matches.first ?? name, isDirectory: dir)
                var info = stat()
                if lstat(url.path, &info) == 0 {
                    guard info.st_mode & S_IFMT == (dir ? S_IFDIR : S_IFREG) else { throw SteamRuntimeFiles.Failure.conflict }
                } else if errno != ENOENT || !matches.isEmpty { throw SteamRuntimeFiles.Failure.conflict }
            }
            return url
        }
    }

    static func clientFolder(_ drive: URL) throws -> URL {
        var paths = Paths()
        return try paths.resolve(directory, under: drive.resolvingSymlinksInPath(), folder: true)
    }

    // A JIT prompt may separate background verification from launch. Recheck
    // the identities of all critical files without hashing CEF on the UI thread.
    struct Verified {
        let files: [SteamCEFPoolPatch.FileIdentity]
        init(drive: URL) throws {
            let root = try clientFolder(drive)
            var paths = Paths()
            files = try critical.map { try SteamCEFPoolPatch.FileIdentity(paths.resolve($0, under: root)) }
        }
        func matches(_ drive: URL) -> Bool { (try? Verified(drive: drive).files) == files }
    }

    static func verify(_ url: URL, package: Package) throws {
        guard try SteamCEFPoolPatch.FileIdentity(url).size == package.bytes,
              try SteamCEFPoolPatch.digest(url) == package.sha256 else { throw invalid }
    }

    static func fetch(_ package: Package, session: URLSession, to target: URL) async throws {
        let url = URL(string: SteamRuntimeFiles.origin + package.file)!
        let (download, response) = try await session.download(from: url)
        defer { try? fm.removeItem(at: download) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url else { throw invalid }
        try verify(download, package: package)
        try Task.checkCancellation()
        try fm.moveItem(at: download, to: target)
    }

    private static func idle() throws {
        try Task.checkCancellation()
        guard wine_process_is_running() == 0, wineserver_is_running() == 0 else {
            throw SteamRuntimeFiles.Failure.activeSession
        }
    }

    private static func validate(_ files: [String: URL], pins: [String: Pin]) throws {
        for key in critical {
            guard let url = files[key], try SteamCEFPoolPatch.digest(url) == pins[key]?.digest else { throw invalid }
            if images.contains(key), try !is64BitExecutable(at: url) { throw invalid }
        }
    }

    /// The repair unit is a pinned file. Never move an existing client folder,
    /// even if its only contents are libraries, login data or saved games.
    static func prepare(drive: URL, resources: URL, progress: @escaping Progress,
                        download: (Package, URLSession, URL) async throws -> Void = fetch,
                        afterWrite: ((Int) throws -> Void)? = nil) async throws -> Verified {
        try idle()
        let pins = try index(resources.appendingPathComponent("SteamWin64.tsv"))
        let recipe = resources.appendingPathComponent("SteamCEF4GiB.json")
        let root = try clientFolder(drive)
        var paths = Paths()
        let work = try paths.resolve("Madeira/Installers/Win64-" + version, under: drive.resolvingSymlinksInPath(), folder: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let fd = open(work.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw SteamRuntimeFiles.Failure.conflict }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw SteamRuntimeFiles.Failure.activeSession }
        defer { flock(fd, LOCK_UN) }
        // A crash can leave a staging directory behind. Only reclaim our
        // UUID-named scratch trees while holding the per-release lock.
        for name in try fm.contentsOfDirectory(atPath: work.path)
            where name.hasPrefix("stage-") && UUID(uuidString: String(name.dropFirst(6))) != nil {
            let stale = try paths.resolve(name, under: work, folder: true)
            try fm.removeItem(at: stale)
        }
        let stage = work.appendingPathComponent("stage-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        var targets = [String: URL](), changed = Set<String>()
        let keys = pins.keys.sorted()
        for (i, key) in keys.enumerated() {
            try Task.checkCancellation()
            if i % 500 == 0 { await progress(L("Checking 64-bit Steam files…"), 0.12 * Double(i) / Double(keys.count)) }
            let file = try paths.resolve(key, under: root)
            targets[key] = file
            if !fm.fileExists(atPath: file.path) || (try? SteamCEFPoolPatch.digest(file)) != pins[key]?.digest {
                changed.insert(key)
            }
        }
        if changed.isEmpty {
            try idle()
            try validate(targets, pins: pins)
            let ready = try Verified(drive: drive)
            await progress(L("Steam components are ready."), 1)
            return ready
        }
        // A Steam update can restore either or both original DLLs. Work on
        // private copies only. Unknown versions are replaced from Valve, never
        // patched in place or accepted merely for having a valid PE header.
        let patch = !changed.isDisjoint(with: pair)
        let stagedCEF = stage.appendingPathComponent(cef)
        var localPair = false
        if patch {
            changed.formUnion(pair)
            try fm.createDirectory(at: stagedCEF, withIntermediateDirectories: true)
            if pair.allSatisfy({ fm.fileExists(atPath: targets[$0]!.path) }) {
                for key in pair { try fm.copyItem(at: targets[key]!, to: stage.appendingPathComponent(key)) }
                localPair = try SteamCEFPoolPatch.apply(in: stagedCEF, resource: recipe) != .unsupportedVersion
            }
        }
        let needed = changed.filter { !localPair || !pair.contains($0) }
        let ids = Set(needed.map { pins[$0]!.package }).sorted()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config, delegate: SteamRuntimeRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let total = ids.reduce(0) { $0 + packages[$1].bytes }
        var completed = 0
        for (position, id) in ids.enumerated() {
            try idle()
            let package = packages[id]
            let file = try paths.resolve(package.file, under: work)
            await progress(LF("Downloading 64-bit Steam (%@ of %@)…", String(position + 1), String(ids.count)),
                           0.12 + 0.68 * Double(completed) / Double(total))
            if (try? verify(file, package: package)) == nil {
                for attempt in 0...1 {
                    try idle()
                    if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                    do {
                        try await download(package, session, file)
                        try verify(file, package: package)
                        break
                    } catch {
                        if attempt == 1 { throw error }
                        try await Task.sleep(nanoseconds: 500_000_000)
                    }
                }
            }
            try idle()
            completed += package.bytes
            await progress(L("Verifying and unpacking Steam…"), 0.12 + 0.68 * Double(completed) / Double(total))
            let archive = try Data(contentsOf: file, options: .alwaysMapped)
            guard archive.count == package.bytes,
                  SHA256.hash(data: archive).map({ String(format: "%02x", $0) }).joined() == package.sha256 else { throw invalid }
            try SteamRuntimeFiles.unpack(archive, limits: .interactiveClient) { name, data in
                let key = name.lowercased()
                guard let pin = pins[key] else { throw invalid }
                if pin.package != id {
                    guard key == "resource/sourceinit.dat",
                          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == pin.digest else { throw invalid }
                    return
                }
                guard needed.contains(key) else { return }
                let out = stage.appendingPathComponent(key)
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: out, options: .atomic)
            }
        }
        try idle()
        await progress(L("Verifying Steam WebHelper and CEF…"), 0.83)
        if patch {
            guard try SteamCEFPoolPatch.apply(in: stagedCEF, resource: recipe) != .unsupportedVersion else { throw invalid }
            try fm.removeItem(at: stagedCEF.appendingPathComponent(".mdeck-cef-4gib"))
        }
        var candidate = targets
        for key in changed {
            try Task.checkCancellation()
            let file = stage.appendingPathComponent(key)
            guard try SteamCEFPoolPatch.digest(file) == pins[key]?.digest else { throw invalid }
            candidate[key] = file
        }
        try validate(candidate, pins: pins)
        try idle()
        await progress(L("Installing verified 64-bit Steam…"), 0.92)
        let backup = work.appendingPathComponent("previous-" + UUID().uuidString)
        var applied = [(URL, URL?)]()
        do {
            try idle()
            guard try clientFolder(drive) == root else { throw SteamRuntimeFiles.Failure.conflict }
            if !fm.fileExists(atPath: root.path) {
                try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: stage, to: root)
                // Once published, the complete tree stays available for retry.
            } else {
                // Publish steam.exe last. A killed process can resume by scanning
                // all pins again. Retain originals until post-install validation.
                var live = Paths()
                for key in changed.sorted(by: { a, b in a == "steam.exe" ? false : b == "steam.exe" || a < b }) {
                    try idle()
                    let dest = try live.resolve(key, under: root)
                    guard dest == targets[key] else { throw SteamRuntimeFiles.Failure.conflict }
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    var saved: URL?
                    if fm.fileExists(atPath: dest.path) {
                        let copy = backup.appendingPathComponent(key)
                        try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.copyItem(at: dest, to: copy)
                        saved = copy
                    }
                    guard rename(candidate[key]!.path, dest.path) == 0 else { throw SteamCEFPoolPatch.Failure.io(errno) }
                    applied.append((dest, saved))
                    try afterWrite?(applied.count)
                }
            }
            try validate(targets, pins: pins)
            try idle()
            let result = try Verified(drive: drive)
            // Keep previous files for upgrades (including customized shipped
            // presets). Remove verified ZIPs only after a successful commit.
            for package in packages {
                if let file = try? paths.resolve(package.file, under: work) { try? fm.removeItem(at: file) }
            }
            await progress(L("Steam components are ready."), 1)
            return result
        } catch {
            for (dest, saved) in applied.reversed() {
                if let saved {
                    guard rename(saved.path, dest.path) == 0 else { throw SteamCEFPoolPatch.Failure.io(errno) }
                } else { try fm.removeItem(at: dest) }
            }
            throw error
        }
    }

    static func is64BitExecutable(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let dos = try handle.read(upToCount: 64) ?? Data()
        guard dos.count == 64, dos[0] == 0x4d, dos[1] == 0x5a else { return false }
        let offset = (0..<4).reduce(UInt64(0)) { $0 | UInt64(dos[60 + $1]) << ($1 * 8) }
        guard offset >= 64, offset < 16 * 1024 * 1024 else { return false }
        try handle.seek(toOffset: offset)
        let pe = try handle.read(upToCount: 26) ?? Data()
        return pe.count == 26 && Array(pe.prefix(4)) == [0x50, 0x45, 0, 0] &&
            pe[4] == 0x64 && pe[5] == 0x86 && pe[24] == 0x0b && pe[25] == 0x02
    }
}
