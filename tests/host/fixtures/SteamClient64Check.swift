import Foundation
import Darwin

var running: Int32 = 0
enum SteamLog {
    static func event(_ message: String) { precondition(message.hasPrefix("[dock-client-reseed]")) }
}
func wine_process_is_running() -> Int32 { running }
func wineserver_is_running() -> Int32 { 0 }
func madeira_seed_prefix_if_needed(_ path: String) { fatalError() }

@main struct Check {
    enum Injected: Error { case failed }
    typealias Client = SteamClient64Bootstrap
    static func main() async throws {
        let fm = FileManager.default
        let args = CommandLine.arguments
        let base = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()
        let resources = URL(fileURLWithPath: args[2])
        let drive = base.appendingPathComponent("drive_c")
        try fm.createDirectory(at: drive, withIntermediateDirectories: true)
        let root = try Client.clientFolder(drive)
        let pins = try Client.index(resources.appendingPathComponent("SteamWin64.tsv"))
        let progress: Client.Progress = { text, value in
            precondition((0...1).contains(value))
            if value >= 0.12 { print(text, value); fflush(stdout) }
        }
        let bad = base.appendingPathComponent("bad.zip")
        try Data([0]).write(to: bad)
        for length in [1, 2] {
            do {
                try Client.verify(bad, package: .init(file: "fake", bytes: length, sha256: String(repeating: "0", count: 64)))
                fatalError()
            } catch SteamRuntimeFiles.Failure.invalidPackage {}
        }
        running = 1
        do {
            _ = try await Client.prepare(drive: drive, resources: resources, progress: progress)
            fatalError()
        } catch SteamRuntimeFiles.Failure.activeSession {}
        running = 0
        if args.last != "--interrupt" {
            try fm.createSymbolicLink(at: drive.appendingPathComponent("Program Files"), withDestinationURL: base)
            do { _ = try Client.clientFolder(drive); fatalError() } catch SteamRuntimeFiles.Failure.conflict {}
            try fm.removeItem(at: drive.appendingPathComponent("Program Files"))
        }
        let cancelled = Task {
            try await Client.prepare(drive: drive, resources: resources, progress: progress, download: { _,_,_ in fatalError() })
        }
        cancelled.cancel()
        do { _ = try await cancelled.value; fatalError() } catch is CancellationError {}
        if args.last != "--interrupt" {
            var failed = 0
            do {
                _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: { _,_,_ in
                    failed += 1
                    throw Injected.failed
                })
                fatalError()
        } catch Injected.failed {}
        precondition(failed == 2 && !fm.fileExists(atPath: root.path))
        print("PASS length, digest, active session, link, cancellation, failed download and retry")
        }
        guard args.count > 3 else { return }
        let live = args.contains("--download-official")
        let archives = URL(fileURLWithPath: args[3])
        var downloads = [String]()
        func download(_ package: Client.Package, _ session: URLSession, _ to: URL) async throws {
            downloads.append(package.file)
            if live { try await Client.fetch(package, session: session, to: to) }
            else { try fm.copyItem(at: archives.appendingPathComponent(package.file), to: to) }
        }
        if args.last == "--interrupt" {
            _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download,
                                         afterWrite: { if $0 == 1 { _exit(77) } })
            fatalError("expected interrupted publication")
        }
        let start = Date()
        let state = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        precondition(Set(downloads).count == 18 && state.matches(drive))
        let elapsed = Date().timeIntervalSince(start)
        for (key, pin) in pins {
            let hash = try SteamCEFPoolPatch.digest(root.appendingPathComponent(key))
            precondition(pin.digest == hash, key)
        }
        print("PASS all 6630 pins installed, paired patched CEF and x64 images, seconds", elapsed)
        if live { return }
        downloads.removeAll()
        let again = Date()
        _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        precondition(downloads.isEmpty)
        print("PASS repeat launch, no downloads, seconds", Date().timeIntervalSince(again))
        let keep = ["steamapps/common/sample/save", "steamapps/libraryfolders.vdf", "userdata/1/save",
                    "config/loginusers.vdf", "ssfn42", "steam.cfg", "custom/prefs", "package/beta"]
        for name in keep {
            let url = root.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: url)
        }
        let old = root.appendingPathComponent("Steam.exe")
        try fm.removeItem(at: root.appendingPathComponent("steam.exe"))
        try fm.copyItem(at: root.appendingPathComponent("steamclient.dll"), to: old)
        let oldHash = try SteamCEFPoolPatch.digest(old)
        let ui = root.appendingPathComponent("steamui/index.html")
        try Data([1,2,3]).write(to: ui)
        precondition(!state.matches(drive))
        do {
            _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download,
                                         afterWrite: { if $0 == 2 { throw Injected.failed } })
            fatalError()
        } catch Injected.failed {}
        let restored = try Data(contentsOf: ui), restoredHash = try SteamCEFPoolPatch.digest(old)
        precondition(restored == Data([1,2,3]) && oldHash == restoredHash && downloads.count == 2)
        _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        let newHash = try SteamCEFPoolPatch.digest(old)
        precondition(downloads.count == 2 && newHash == pins["steam.exe"]!.digest)
        print("PASS mixed-case x86 upgrade, corrupt resource, rollback and cache reuse")
        try Data([1,2]).write(to: ui)
        try Data([3]).write(to: old)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: args[0])
        child.arguments = Array(args.dropFirst()) + ["--interrupt"]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 77)
        let recovered = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        precondition(recovered.matches(drive) && downloads.count == 2)
        let work = drive.appendingPathComponent("Madeira/Installers/Win64-" + Client.version)
        let debris = try fm.contentsOfDirectory(atPath: work.path).filter { $0.hasPrefix("stage-") || $0.contains(".zip.") }
        precondition(debris.isEmpty)
        print("PASS process-kill recovery, no repeated downloads, stale stage removed")
        let dll = root.appendingPathComponent(Client.pair[0])
        try fm.removeItem(at: dll)
        try fm.copyItem(at: archives.appendingPathComponent("libcef.dll"), to: dll)
        _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        precondition(downloads.count == 2)
        try Data([0,1]).write(to: dll)
        try fm.removeItem(at: root.appendingPathComponent(Client.cef + "steamwebhelper.exe"))
        _ = try await Client.prepare(drive: drive, resources: resources, progress: progress, download: download)
        precondition(downloads.count == 4)
        for name in keep {
            let data = try Data(contentsOf: root.appendingPathComponent(name))
            precondition(data == Data(name.utf8))
        }
        print("PASS original restored, incompatible CEF and missing helper repaired, libraries and user files preserved")
    }
}
