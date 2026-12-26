// SPDX-License-Identifier: GPL-3.0-or-later
#if DEBUG && !NATIVEGUEST_STANDALONE
import Darwin
import Foundation

// Only the detached diagnostic worker uses cache. The main actor owns the
// loan, and may return it only after that worker has detached every guest.
final class LinuxArm64JIT: @unchecked Sendable {
    private typealias Window = (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)
    @MainActor private(set) static var unavailableReason = ""

    private final class Loan: @unchecked Sendable {
        let cache: OpaquePointer
        let window: Window
        @MainActor private var restored: Bool?

        init(_ cache: OpaquePointer, _ window: Window) {
            self.cache = cache
            self.window = window
        }

        @MainActor @discardableResult func finish() -> Bool {
            if let restored { return restored }
            ng_jit_free(cache)
            let success = LinuxArm64JIT.empty(window)
            restored = success
            AppEntryJIT.shared.endNativeGuest(restored: success)
            return success
        }
    }

    private let loan: Loan
    var cache: OpaquePointer { loan.cache }
    let method: String

    private init(_ loan: Loan, method: String) {
        self.loan = loan
        self.method = method
    }

    // Read through Mach so a missing mapping fails the check without a load
    // fault. The publisher clears each used slot when the cache is destroyed.
    private static func empty(_ window: Window) -> Bool {
        var buffer = [UInt8](repeating: 0, count: window.size)
        for alias in [window.rx, window.rw] {
            var copied: vm_size_t = 0
            let result = buffer.withUnsafeMutableBytes { bytes in
                vm_read_overwrite(mach_task_self_, UInt(bitPattern: alias), UInt(window.size),
                                  UInt(bitPattern: bytes.baseAddress!), &copied)
            }
            guard result == KERN_SUCCESS, copied == UInt(window.size),
                  buffer.allSatisfy({ $0 == 0 }) else { return false }
        }
        return true
    }

    @MainActor static func acquire() -> LinuxArm64JIT? {
        unavailableReason = "Wine or another launch owns the JIT pool."
        guard !LibraryModel.shared.startingScreen, LibraryModel.shared.current == nil,
              LibraryModel.sessionsThisRun == 0, !ObeliskLinuxSession.shared.running,
              !ObeliskLinuxSession.shared.requiresRestart, wine_process_is_running() == 0,
              wineserver_is_running() == 0 else { return nil }
        unavailableReason = "Waiting for a recent successful region A probe and an idle JIT pool."
        let entry = AppEntryJIT.shared
        guard entry.beginNativeGuest() else { return nil }
        unavailableReason = "No unused contiguous 64 KiB window in the prepared pool."
        guard let window = StikJITHelper.nativeGuestWindow(), empty(window) else {
            entry.endNativeGuest(restored: true)
            return nil
        }
        guard let cache = ng_jit_create_arena(window.rx, window.rw, window.size) else {
            unavailableReason = "The JIT publisher rejected the prepared memory views."
            entry.endNativeGuest(restored: empty(window))
            return nil
        }
        unavailableReason = ""
        return LinuxArm64JIT(Loan(cache, window), method: JITCoordinator.shared.resolvedMethod.rawValue)
    }

    @MainActor @discardableResult func close() -> Bool { loan.finish() }

    deinit {
        let pending = loan
        Task { @MainActor in pending.finish() }
    }
}
#endif
