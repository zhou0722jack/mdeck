#!/usr/bin/env python3
"""Exercise the Debug pool handoff with injected mappings and a mock publisher."""
from pathlib import Path
import os
import subprocess
import tempfile

app = Path(__file__).resolve().parents[2] / "app/Madeira"
entry = (app / "AppEntryJIT.swift").read_text(encoding="utf-8")
policy = entry[entry.index("// MARK: - Entry JIT policy"):entry.index("// MARK: - Production adapter")]
helper = (app / "StikJITHelper.swift").read_text(encoding="utf-8")
start = helper.index("@MainActor static func nativeGuestWindow()")
window = helper[start:helper.index("#endif", start)]
lease = (app / "LinuxArm64JIT.swift").read_text(encoding="utf-8").replace("import Darwin", "")
for forbidden in ("allocatePool(", "jit26_", "jit_region_create(", "detachDebugger("):
    assert forbidden not in lease + window

fixture = r"""
import Foundation
protocol ObservableObject {}
@propertyWrapper struct Published<T> { var wrappedValue: T }
func L(_ text: String) -> String { text }
func LF(_ text: String, _ v: CVarArg...) -> String { String(format: text, arguments: v) }
final class LogStore { static let shared = LogStore(); func log(_ text: String) {} }
enum LibraryModel {
    struct Model { var startingScreen = false; var current: Int? }
    static var shared = Model()
    static var sessionsThisRun = 0
}
enum ObeliskLinuxSession {
    struct Model { var running = false; var requiresRestart = false }
    static var shared = Model()
}
func wine_process_is_running() -> Int { 0 }
func wineserver_is_running() -> Int { 0 }
enum JITCoordinator {
    enum Method: String { case externalScript, builtIn }
    struct Model { var resolvedMethod = Method.externalScript }
    static var shared = Model()
}
enum StikJITHelper {
    static let allocationLock = NSRecursiveLock()
    static var poolTaken = true, entryProbeBound = true
    static var poolHole: (off: Int, end: Int)?, poolHole2: (off: Int, end: Int)?
    static var probeBBase: UInt?, poolMid: (base: UInt, size: UInt)?
    static var boundProbeA: (rx: UInt, rw: UInt, size: Int)? = (0x140004000, 0x7000004000, 0x4000)
    static var preparedPool: (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? =
        (UnsafeMutableRawPointer(bitPattern: 0x140000000)!, UnsafeMutableRawPointer(bitPattern: 0x7000000000)!, 0x40000)
    WINDOW
}
typealias vm_size_t = UInt
let KERN_SUCCESS = 0
let mach_task_self_ = 0
var dirty = false, failRestore = false, reject = false, frees = 0
func vm_read_overwrite(_ task: Int, _ address: UInt, _ length: UInt,
                       _ out: UInt, _ copied: inout UInt) -> Int {
    precondition(address == 0x140008000 || address == 0x7000008000)
    precondition(length == 65536)
    if dirty { UnsafeMutableRawPointer(bitPattern: out)!.storeBytes(of: UInt8(1), as: UInt8.self) }
    copied = length
    return KERN_SUCCESS
}
func ng_jit_create_arena(_ rx: UnsafeMutableRawPointer, _ rw: UnsafeMutableRawPointer, _ size: Int) -> OpaquePointer? {
    precondition(size == 65536 && !dirty)
    if reject { return nil }
    dirty = true
    return OpaquePointer(bitPattern: 1)
}
func ng_jit_free(_ cache: OpaquePointer) {
    precondition(dirty)
    dirty = failRestore
    frees += 1
}
extension AppEntryJIT.Services {
    static var live: Self { Fake.shared.services() }
}
final class Fake {
    static let shared = Fake()
    var enables = 0, releases = 0, probes = 0
    var finish: ((Int64)->Void)?
    var passed = true
    func services() -> AppEntryJIT.Services {
        .init(enable: { self.enables += 1; $0(.success(())) },
              ready: { true }, canProbe: { true },
              probe: { self.probes += 1; self.finish = $0 },
              report: { [.init(name: "A", available: true, tested: true, result: self.passed ? 42 : -1)] },
              release: { precondition(!dirty); self.releases += 1; $0(0) },
              schedule: { _, _ in { } })
    }
}
@main struct Test {
    @MainActor static func main() async {
        let f = Fake.shared
        let entry = AppEntryJIT.shared
        precondition(LinuxArm64JIT.acquire() == nil)
        entry.sceneChanged(active: true, allowed: true)
        precondition(f.probes == 1 && LinuxArm64JIT.acquire() == nil)
        f.passed = false; f.finish?(1)
        precondition(LinuxArm64JIT.acquire() == nil)
        f.passed = true; entry.tick(); f.finish?(1)
        StikJITHelper.poolHole = (0x10000, 0x20000)
        precondition(LinuxArm64JIT.acquire() == nil)
        StikJITHelper.poolHole = nil; f.finish?(42)
        StikJITHelper.probeBBase = 0x14000c000
        precondition(LinuxArm64JIT.acquire() == nil)
        StikJITHelper.probeBBase = nil; f.finish?(42)
        StikJITHelper.boundProbeA?.rw = 0x7000010000
        precondition(LinuxArm64JIT.acquire() == nil)
        StikJITHelper.boundProbeA?.rw = 0x7000004000; f.finish?(42)
        dirty = true
        precondition(LinuxArm64JIT.acquire() == nil)
        dirty = false; f.finish?(42)
        reject = true
        precondition(LinuxArm64JIT.acquire() == nil)
        reject = false; f.finish?(42)
        LibraryModel.shared.startingScreen = true
        precondition(LinuxArm64JIT.acquire() == nil)
        LibraryModel.shared.startingScreen = false
        ObeliskLinuxSession.shared.requiresRestart = true
        precondition(LinuxArm64JIT.acquire() == nil)
        ObeliskLinuxSession.shared.requiresRestart = false
        let first = LinuxArm64JIT.acquire()!
        precondition(first.method == "externalScript" && LinuxArm64JIT.acquire() == nil)
        let before = f.probes
        entry.sceneChanged(active: false, allowed: true)
        entry.sceneChanged(active: true, allowed: true)
        entry.tick(); entry.enable()
        precondition(f.enables == 1 && f.probes == before)
        await Task.detached {
            precondition(first.cache == OpaquePointer(bitPattern: 1))
            await first.close()
        }.value
        precondition(first.close())
        precondition(frees == 1 && !dirty && f.probes == before + 1)
        f.finish?(42)
        JITCoordinator.shared.resolvedMethod = .builtIn
        let second = LinuxArm64JIT.acquire()!
        precondition(second.method == "builtIn")
        failRestore = CommandLine.arguments.contains("fail-restore")
        var launched = false, refused = false
        precondition(entry.deferLaunchUntilProbeFinishes({ launched = true }, failed: { _ in refused = true }))
        precondition(!launched && !refused && f.releases == 0)
        precondition(second.close() == !failRestore)
        precondition(second.close() == !failRestore)
        precondition(launched == !failRestore && refused == failRestore)
        precondition(f.releases == (failRestore ? 0 : 1) && frees == 2 && LinuxArm64JIT.acquire() == nil)
        print("PASS: NativeGuest lease, probe exclusion, restore and Wine handoff; failed restore = \(failRestore)")
    }
}
"""
with tempfile.TemporaryDirectory(prefix="ng-lease-") as tmp:
    path = Path(tmp)
    src = path / "Lease.swift"
    src.write_text(fixture.replace("WINDOW", window) + policy + lease, encoding="utf-8")
    exe = path / ("lease.exe" if os.name == "nt" else "lease")
    subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library", "-D", "DEBUG",
                    src, "-o", exe], check=True, timeout=90)
    subprocess.run([exe], check=True, timeout=15)
    subprocess.run([exe, "fail-restore"], check=True, timeout=15)
