import UIKit

/// Helper to enable JIT via StikDebug/StikJIT URL scheme.
/// Opens StikDebug with Madeira's bundled script, polls for CS_DEBUGGED,
/// then allocates JIT memory and detaches the debugger.
enum StikJITHelper {

    // Called by the allocator under allocationLock. A snapshot supplied at
    // entry supersedes any game that happens to be staged while JIT attaches.
    private static func poolFlag(_ name: String, default fallback: Bool = true) -> Bool {
        (configurationValue("env." + name) ?? ProcessInfo.processInfo.environment[name])
            .map { $0 != "0" } ?? fallback
    }

    /// Read-only, bounded walks. Return false on an incomplete scan so the
    /// final unexamined range cannot be counted as a free gap.
    private static func mappings(_ lo: vm_address_t, _ hi: vm_address_t,
                                 visit: (vm_address_t, vm_size_t, vm_region_submap_info_data_64_t) -> Bool) -> Bool {
        var cursor = lo
        for _ in 0..<20_000 {
            if cursor >= hi { return true }
            var address = cursor
            var size: vm_size_t = 0
            var depth: natural_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<Int32>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            if result == KERN_INVALID_ADDRESS { return true }
            guard result == KERN_SUCCESS, size > 0, size <= vm_address_t.max - address,
                  address + size > cursor else { return false }
            if address >= hi { return true }
            guard visit(address, size, info) else { return false }
            cursor = address + size
        }
        return cursor >= hi
    }

    private static func logMappings(_ label: String, from low: vm_address_t, minimumMB: Int, limit: Int) {
        var count = 0
        _ = mappings(low, 0x180000000) { addr, size, info in
            guard size >> 20 >= minimumMB else { return true }
            LogStore.shared.log(String(format: "%@ 0x%lx+%luMB tag=%u prot=%d/%d share=%d resident=%u pages obj=0x%llx",
                                       label, addr, size >> 20, info.user_tag, info.protection, info.max_protection,
                                       Int32(info.share_mode), info.pages_resident, UInt64(info.object_id)))
            count += 1
            return count < limit
        }
    }

    static func logBigMappings(_ when: String, atRequest: Bool = false) {
        func enabled(_ key: String) -> Bool { atRequest ? poolFlag(key) : MadeiraConfig.flag(key) }
        if enabled("MADEIRA_BIG_MAP") {
            logMappings("[big-map] \(when):", from: 0x100000000, minimumMB: 64, limit: 16)
        }
        guard enabled("MADEIRA_MID_MAP") else { return }
        let low: vm_address_t = 0x300000000, high: vm_address_t = 0x1000000000
        var cursor = low, largest: vm_size_t = 0, largestAt: vm_address_t = 0
        var mapped: vm_size_t = 0, free: vm_size_t = 0
        var emitted = 0, regions = 0, runs = 0
        var runStart = low, attributes = "", pages: UInt64 = 0, parts = 0
        func emit(_ text: String) {
            guard emitted < 40 else { return }
            LogStore.shared.log("[mid-map] \(when): " + text)
            emitted += 1
        }
        func flush() {
            guard parts > 0 else { return }
            runs += 1
            if cursor - runStart >= 64 << 20 {
                emit(String(format: "0x%lx+%luMB %@ regions=%ld resident=%llu pages", runStart,
                            (cursor - runStart) >> 20, attributes, parts, pages))
            }
            parts = 0
            pages = 0
        }
        func gap(to end: vm_address_t) {
            guard end > cursor else { return }
            let size = end - cursor
            free += size
            if size > largest { largest = size; largestAt = cursor }
            if size >= 64 << 20 { emit(String(format: "FREE 0x%lx+%luMB", cursor, size >> 20)) }
        }
        let complete = mappings(low, high) { addr, size, info in
            let start = max(addr, cursor), end = min(addr + size, high)
            let description = "tag=\(info.user_tag) prot=\(info.protection)/\(info.max_protection) share=\(info.share_mode)"
            if cursor != start || attributes != description {
                flush()
                gap(to: start)
                attributes = description
                runStart = start
            }
            regions += 1
            mapped += end - start
            pages += UInt64(info.pages_resident)
            parts += 1
            cursor = end
            return true
        }
        flush()
        if complete { gap(to: high) }
        LogStore.shared.log(String(format: "[mid-map] %@: summary 12-64GB mapped=%luMB free=%luMB largest-free=0x%lx+%luMB regions=%ld runs=%ld%@",
                                   when, mapped >> 20, free >> 20, largestAt, largest >> 20, regions, runs, complete ? "" : " TRUNCATED"))
    }

    // madeira-jit.js in Copy Bundle Resources is the only script source.

    enum RequestError: LocalizedError {
        case scriptMissing
        case invalidRequest
        case unavailable
        case timedOut

        var errorDescription: String? {
            switch self {
            case .scriptMissing:
                return L("Madeira's JIT script is missing from this installation. Reinstall Madeira.")
            case .invalidRequest:
                return L("Madeira could not create the StikDebug request.")
            case .unavailable:
                return L("StikDebug is not installed. Install it, or configure Built-in StikJIT.")
            case .timedOut:
                return L("StikDebug did not attach to Madeira within 90 seconds. Check its pairing file and LocalDevVPN, then try again.")
            }
        }
    }

    /// The script in Copy Bundle Resources is the single source used by both
    /// StikDebug and Built-in StikJIT.
    static var scriptURL: URL? {
        Bundle.main.url(forResource: "madeira-jit", withExtension: "js")
    }

    static var scriptData: Data? {
        guard let url = scriptURL else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Check whether StikDebug is installed. `stikdebug` is its canonical scheme;
    /// the older `stikjit` alias remains declared for compatibility.
    static var isAvailable: Bool {
        guard let url = URL(string: "stikdebug://enable-jit") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// Open StikDebug with our JIT script embedded in the URL.
    /// PID targets this running process rather than asking StikDebug to launch a
    /// replacement instance by bundle ID.
    static func enableJIT(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let scriptData else {
            completion(.failure(RequestError.scriptMissing))
            return
        }
        var components = URLComponents()
        components.scheme = "stikdebug"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleID),
            URLQueryItem(name: "pid", value: String(getpid())),
            URLQueryItem(name: "script-data", value: scriptData.base64EncodedString()),
        ]
        guard let url = components.url else {
            LogStore.shared.log("Failed to build StikJIT URL", level: .error)
            completion(.failure(RequestError.invalidRequest))
            return
        }

        LogStore.shared.log("Opening StikDebug to enable JIT...")

        UIApplication.shared.open(url, options: [:]) { success in
            if !success {
                LogStore.shared.log("Failed to open StikDebug. Is it installed?", level: .error)
                completion(.failure(RequestError.unavailable))
                return
            }
            waitForDebugger(completion: completion)
        }
    }

    /// ml1235 (local, 2026-10-02) is folded in here: upstream's waitForDebugger
    /// waits for `ready` (CS_DEBUGGED and a live debugger), which is what ml1235's
    /// pollForJIT did; the flag-only poll reported success at once in the
    /// flagged-without-debugger state. `ready` reads the flag silently (below).
    /// Opening a URL only proves iOS accepted it. Readiness requires both the
    /// sticky CS_DEBUGGED flag and a live debugger that can answer Madeira's BRK.
    @discardableResult
    static func waitForDebugger(timeout: TimeInterval = 90,
                                completion: @escaping (Result<Void, Error>) -> Void) -> Timer {
        let deadline = Date().addingTimeInterval(timeout)
        let timer = Timer(timeInterval: 0.5, repeats: true) { timer in
            if ready {
                timer.invalidate()
                LogStore.shared.log("JIT enabled and debugger attached.", level: .success)
                completion(.success(()))
            } else if Date() >= deadline {
                timer.invalidate()
                LogStore.shared.log(RequestError.timedOut.localizedDescription, level: .error)
                completion(.failure(RequestError.timedOut))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Allocate a JIT memory pool via BRK #0xf00d, then detach the debugger.
    /// Call this after CS_DEBUGGED is confirmed.
    /// Returns the allocated RX base address and RW mapping, or nil on failure.
    static func allocateAndDetach(poolSize: Int = 128 * 1024 * 1024) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        guard let result = allocatePool(poolSize: poolSize) else { return nil }
        // Don't detach yet — Wine needs the debugger to prepare PE DLL code pages.
        // Detach will happen later via detachDebugger().
        return result
    }

    /// Why the last allocatePool() returned nil, in words for the person playing
    /// (the library shows it); nil after a success.
    private(set) static var poolFailure: String?
    static var noDebuggerMessage: String {
        L("JIT is enabled, but the debugger is not attached and Madeira's JIT memory is not ready. Run madeira-jit.js for this app in StikDebug, or use an in-app JIT method, then try again.")
    }

    /// This app run's pool exists. It remains usable if the debugger leaves
    /// Home; the normal explicit detach happens before Wine starts.
    static var contiguousOnly = false
    private(set) static var poolTaken = false

    // The entry request and a fast Play tap can reach the allocator together.
    // One owner prepares the pool; every later caller reuses the same mappings.
    private static let allocationLock = NSRecursiveLock()
    private static var preparedPool: (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)?
    private static var preparedRequest = 0
    private static var preparedValues: [String: String] = [:]
    private static var preparedWindowMB = 128
    private static var preparedWindowGuard = false
    private static var terminalPoolFailure: String?
    private static var allocationValues: [String: String]?
    private static var probeBBase: vm_address_t?
    private static var entryProbeBound = false
    private static var detachSent = false

    #if DEBUG && !NATIVEGUEST_STANDALONE
    private static var boundProbeA: JITEntryProbeRegion?

    // The caller owns the pre-Wine lease. Never allocate, attach, move, or
    // reconfigure a pool for this diagnostic. Skip the trampoline and A probe.
    @MainActor static func nativeGuestWindow() -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        guard allocationLock.try() else { return nil }
        defer { allocationLock.unlock() }
        let page = 0x4000, size = 64 * 1024
        let offset = page * 2
        guard poolTaken, entryProbeBound, let pool = preparedPool, let probe = boundProbeA,
              pool.size >= offset + size + page,
              (poolHole?.off ?? pool.size) >= offset + size,
              (poolHole2?.off ?? pool.size) >= offset + size,
              UInt(bitPattern: pool.rx) <= 0x10_0000_0000 - UInt(offset + size),
              UInt(bitPattern: pool.rw) <= UInt.max - UInt(offset + size),
              probe.size == page, probe.rx == UInt(bitPattern: pool.rx) + UInt(page),
              probe.rw == UInt(bitPattern: pool.rw) + UInt(page) else { return nil }
        let end = UInt(bitPattern: pool.rx) + UInt(offset + size)
        if let b = probeBBase, b < end { return nil }
        if let m = poolMid, m.base < end { return nil }
        return (pool.rx.advanced(by: offset), pool.rw.advanced(by: offset), size)
    }
    #endif

    private static func configurationValue(_ key: String) -> String? {
        if let allocationValues { return allocationValues[key] }
        return MadeiraConfig.gameValue(key) ?? MadeiraConfig.get(key)
    }

    static func requestedPoolMB(in values: [String: String]) -> Int {
        guard let raw = values["pool"], let mb = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              (256...1152).contains(mb) else { return 896 }
        return mb
    }

    /// Describe existing pool memory; these windows allocate/reserve nothing.
    /// Only eight bytes per window are borrowed before the Wine handoff.
    static func bindEntryProbe() -> Int64 {
        allocationLock.lock()
        defer { allocationLock.unlock() }
        guard let pool = preparedPool else { return -6 }
        if entryProbeBound { return 0 } // Never race an active round just to bind the same immutable pool again.
        let page = 0x4000
        let firstRun = poolHole?.off ?? pool.size
        guard firstRun >= page * 2 else { return -6 }
        let rx = UInt(bitPattern: pool.rx), rw = UInt(bitPattern: pool.rw)
        var regions = [JITEntryProbeRegion](repeating: JITEntryProbeRegion(), count: 3)
        // Leave the pool's existing first-page trampoline untouched.
        regions[0] = JITEntryProbeRegion(rx: rx + UInt(page), rw: rw + UInt(page), size: page)
        if let bBase = probeBBase, bBase >= rx, bBase <= rx + UInt(pool.size - page) {
            let offset = UInt(pool.size - page)
            regions[1] = JITEntryProbeRegion(rx: rx + offset, rw: rw + offset, size: page)
        }
        if let low = poolLow, low.size >= page {
            let lowRX = UInt(low.rx + low.size - page)
            let lowRW = rw - (rx - UInt(low.rx)) + UInt(low.size - page)
            regions[2] = JITEntryProbeRegion(rx: lowRX, rw: lowRW, size: page)
        }
        let result = regions.withUnsafeBufferPointer { jit_entry_probe_bind($0.baseAddress, $0.count) }
        if result == 0 {
            #if DEBUG && !NATIVEGUEST_STANDALONE
            boundProbeA = regions[0]
            #endif
            entryProbeBound = true
            for (index, region) in regions.enumerated() {
                let label = ["A", "B", "C"][index]
                if region.size == 0 { LogStore.shared.log("[jit-entry-probe] \(label): not allocated") }
                else {
                    LogStore.shared.log(String(format: "[jit-entry-probe] %@ borrows existing RX=0x%lx RW=0x%lx, 8 bytes; no reservation",
                        label, region.rx + UInt(region.size) - 8, region.rw + UInt(region.size) - 8))
                }
            }
        }
        return result
    }

    private static func releaseEarlyRegion(_ region: Int32, reason: String) -> Bool {
        var base: UInt = 0, size: UInt = 0
        let result = madeira_early_region_release(region, &base, &size)
        if size != 0 {
            LogStore.shared.log(String(format: "[jit-entry-hold] %@ 0x%lx+%luKB release=%d (%@)",
                region == MADEIRA_EARLY_REGION_B ? "B" : "C", base, size >> 10, result, reason),
                level: result == KERN_SUCCESS ? .info : .error)
        }
        return result == KERN_SUCCESS
    }

    private static func logEarlyRegions() {
        for (region, label) in [(Int32(MADEIRA_EARLY_REGION_B), "B"), (Int32(MADEIRA_EARLY_REGION_C), "C")] {
            var base: UInt = 0, size: UInt = 0
            madeira_early_region_placeholder(region, &base, &size)
            guard size != 0 else {
                LogStore.shared.log("[jit-entry-hold] \(label) not reserved at image load: no suitable free range")
                continue
            }
            LogStore.shared.log(String(format: "[jit-entry-hold] %@ protected at image load: 0x%lx+%luKB (address reservation)",
                                       label, base, size >> 10))
        }
    }

    private static func logPreparedPool(_ pool: (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)) {
        let holes = (poolHole.map { $0.end - $0.off } ?? 0) + (poolHole2.map { $0.end - $0.off } ?? 0)
        let usable = max(0, pool.size - holes)
        let low = poolLow?.size ?? 0
        LogStore.shared.log("[jit-entry-pool] ready: requested A+B=\(preparedRequest >> 20)MB; "
            + "A+B span=\(pool.size >> 10)KB usable=\(usable >> 10)KB; C=\(low >> 10)KB; "
            + "total usable=\((usable + low) >> 10)KB", level: .success)
    }

    /// madeira-bcd split pool (`pool-split = 1`): the pool offsets [off, end) that
    /// lie between its two debugger regions (the main thread's stack and our
    /// PROT_NONE placeholders). ContentView exports it as WINE_IOS_JIT_HOLE; ntdll
    /// never hands it out. nil for a pool of one region.
    private(set) static var poolHole: (off: Int, end: Int)?

    /// madeira-bcd pool-mid (`pool-mid = 1` with pool-split; off by default, so GTA's
    /// pool is untouched): a free run of 64MB or more between the split pool's two regions, taken
    /// as a third debugger region M in the same span. RDR2 on build 470: a 71MB
    /// mapping sat in the band at image load, the pool came out as 285 + 319MB around
    /// a 291MB hole holding 213MB of free space, and the image copies ran it dry
    /// (d3dcompiler_47.dll, ERR_GFX_INIT). With M, poolHole is the part below M and
    /// poolHole2 the part above it (the stack); ContentView exports it as
    /// WINE_IOS_JIT_HOLE2. nil without M.
    private(set) static var poolHole2: (off: Int, end: Int)?
    private static var poolMid: (base: vm_address_t, size: vm_address_t)?

    /// madeira-bcd pool-low (`pool-low = 1`): region C, a third debugger region below
    /// the executable window whose RW alias sits at the pool's RX->RW distance. It is
    /// not part of the pool span; ntdll carves FEX's code buffers from it first.
    /// ContentView exports it as WINE_IOS_JIT_TAIL_REGION. nil without it.
    private(set) static var poolLow: (rx: Int, size: Int)?

    /// madeira-bcd Social Club layout 2 (`env.MADEIRA_SC_PA_POOLS = 2` in the game's
    /// file or madeira.cfg; virtual_ios.c, ios_sc2_boot_holds): the RW alias goes to
    /// 0x7900000000 and [0x7000000000, +4 GB) is held PROT_NONE before anything can
    /// land there, for libcef.dll's PartitionAlloc pools; ntdll takes the hold over.
    /// The alias holds no guest pointers, so its address is free (ml1037).
    static let scLayout2Alias: vm_address_t = 0x7900000000
    private static let scLayout2Hold: vm_address_t = 0x7000000000
    private static let scLayout2HoldSize: vm_size_t = 0x100000000
    private static var scHoldTaken = false

    /// The usual RW alias hint, 0x7000000000. On a short address map (max address above 0x7000000000 and
    /// below 0x7200000000, e.g. 0x7180000000 = 454 GB) the 4 GB-aligned slot [0x7000000000, 0x7100000000) is the
    /// only one a 32-bit program's guest window can take, and an alias placed there blocks it
    /// ("[wow-window] SHORT MAP ... free only when the JIT pool is elsewhere", then Dock code 45). The alias has no
    /// placement requirement of its own (ml1037), so on such a map the hint is 0x7100000000, the 2 GB above that slot.
    /// DEFAULT OFF (187): env.MADEIRA_SHORT_MAP_ALIAS = 1 turns it on; unset or 0 keeps 0x7000000000.
    private static func defaultRwAliasHint() -> vm_address_t {
        var low: UInt64 = 0, high: UInt64 = 0
        guard (configurationValue("env.MADEIRA_SHORT_MAP_ALIAS") == "1" || shortMapWowHoldTaken), jit_task_map_range(&low, &high),
              high > 0x7000000000, high < 0x7200000000 else { return 0x7000000000 }
        if !shortMapAliasLogged {
            shortMapAliasLogged = true
            LogStore.shared.log(String(format: "[short-map-alias] the map ends at 0x%llx: RW alias hint 0x7100000000, so the 4 GB slot at 0x7000000000 stays free for a 32-bit program's window", high))
        }
        return 0x7100000000
    }
    private static var shortMapAliasLogged = false

    /// short-map-wow-slot (fix folder pending-prs/short-map-wow-slot): `env.MADEIRA_SHORT_MAP_WOW_SLOT = 1`
    /// in a game's own config, OFF by default. On a map that ends below 0x7200000000 (0x7180000000 = 454 GB)
    /// a 32-bit program's guest window can only take [0x7000000000, +4 GB), and the RW alias landed there
    /// (Isaac 215: "JIT pool: RX=0x148000000, RW=0x7000000000", then "BOOT FAILED at stage
    /// 'guest-window-reserve'", Dock code 45). Hold that slot PROT_NONE BEFORE the pool is made, send the
    /// alias above it (defaultRwAliasHint, 0x7100000000), and tell ntdll (WINE_IOS_SHORT_MAP_WOW_HOLD),
    /// which turns the hold into the session's guest-window placeholder, or gives it back when no 32-bit
    /// program is expected. Never on a 512 GB or 63 GB map, never with Social Club layout 2.
    private static let shortMapWowHoldBase: vm_address_t = 0x7000000000
    private static let shortMapWowHoldSize: vm_size_t = 0x100000000
    private static var shortMapWowHoldTaken = false
    private static func takeShortMapWowHold() {
        guard !shortMapWowHoldTaken else { return }
        unsetenv("WINE_IOS_SHORT_MAP_WOW_HOLD")
        let v = (configurationValue("env.MADEIRA_SHORT_MAP_WOW_SLOT") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard v == "1", !scHoldTaken else { return }
        let sc = (configurationValue("env.MADEIRA_SC_PA_POOLS") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sc.hasPrefix("2") else { return }
        var low: UInt64 = 0, high: UInt64 = 0
        // The alias (up to ~1.1 GB) must fit above the slot: the map has to reach past 0x7140000000.
        guard jit_task_map_range(&low, &high), high > 0x7140000000, high < 0x7200000000 else { return }
        var a = shortMapWowHoldBase
        let kr = vm_allocate(mach_task_self_, &a, shortMapWowHoldSize, 0 /* VM_FLAGS_FIXED */)
        guard kr == KERN_SUCCESS, a == shortMapWowHoldBase else {
            if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, a, shortMapWowHoldSize) }
            LogStore.shared.log(String(format: "[short-map-wow] the map ends at 0x%llx but [0x%lx,+4GB) is not free (kr=%d) -- usual placement",
                                       high, Int(shortMapWowHoldBase), kr), level: .error)
            return
        }
        guard vm_protect(mach_task_self_, a, shortMapWowHoldSize, 0, VM_PROT_NONE) == KERN_SUCCESS else {
            vm_deallocate(mach_task_self_, a, shortMapWowHoldSize)
            return
        }
        shortMapWowHoldTaken = true
        setenv("WINE_IOS_SHORT_MAP_WOW_HOLD", String(format: "%lx", Int(shortMapWowHoldBase)), 1)
        LogStore.shared.log(String(format: "[short-map-wow] the map ends at 0x%llx: [0x%lx,+4GB) held for a 32-bit program's window; RW alias goes above it",
                                   high, Int(shortMapWowHoldBase)))
    }

    /// The alias did not fit above the held slot: give the slot back so the alias can be placed as
    /// before (the 32-bit program then fails as it did; a 64-bit game is unaffected). True if released.
    private static func dropShortMapWowHold(_ kr: kern_return_t) -> Bool {
        guard shortMapWowHoldTaken else { return false }
        guard vm_deallocate(mach_task_self_, shortMapWowHoldBase, shortMapWowHoldSize) == KERN_SUCCESS else { return false }
        shortMapWowHoldTaken = false
        unsetenv("WINE_IOS_SHORT_MAP_WOW_HOLD")
        LogStore.shared.log(String(format: "[short-map-wow] the RW alias did not fit above the held slot (kr=%d) -- hold released, usual placement", kr),
                            level: .error)
        return true
    }

    /// The RW alias hint: 0x7900000000 with the hold taken for layout 2, else the
    /// usual 0x7000000000.
    private static func rwAliasHint() -> vm_address_t {
        if scHoldTaken { return scLayout2Alias }
        let v = (configurationValue("env.MADEIRA_SC_PA_POOLS") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard v.hasPrefix("2") else { return defaultRwAliasHint() }
        var a = scLayout2Hold
        let kr = vm_allocate(mach_task_self_, &a, scLayout2HoldSize, 0 /* VM_FLAGS_FIXED */)
        guard kr == KERN_SUCCESS, a == scLayout2Hold else {
            if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, a, scLayout2HoldSize) }
            // Name the occupant: the first region at or above the hold.
            var ra = scLayout2Hold
            var rs: vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var obj: mach_port_t = 0
            let rkr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                    vm_region_64(mach_task_self_, &ra, &rs, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                }
            }
            LogStore.shared.log(String(format: "[sc-cef] layout 2: [0x%lx,+4GB) is not free (kr=%d; first region 0x%lx+0x%lx prot=%d/%d, region kr=%d) -- usual RW alias placement",
                                       Int(scLayout2Hold), kr, Int(ra), Int(rs), Int(info.protection), Int(info.max_protection), rkr),
                                level: .error)
            return defaultRwAliasHint()
        }
        _ = vm_protect(mach_task_self_, a, scLayout2HoldSize, 0, VM_PROT_NONE)
        scHoldTaken = true
        LogStore.shared.log(String(format: "[sc-cef] layout 2: [0x%lx,+4GB) held for libcef.dll's pools; RW alias hint 0x%lx",
                                   Int(scLayout2Hold), Int(scLayout2Alias)))
        return scLayout2Alias
    }

    /// Layout 2 only if the alias landed exactly at 0x7900000000; otherwise the hold
    /// goes back and the caller maps the alias the usual way (ntdll then uses layout 1).
    private static func rwAliasKeep(_ rw: vm_address_t) -> Bool {
        guard scHoldTaken, rw != scLayout2Alias else { return true }
        vm_deallocate(mach_task_self_, scLayout2Hold, scLayout2HoldSize)
        scHoldTaken = false
        LogStore.shared.log(String(format: "[sc-cef] layout 2: the RW alias landed at 0x%lx, not 0x%lx -- hold released, usual placement",
                                   Int(rw), Int(scLayout2Alias)), level: .error)
        return false
    }

    /// Layout 2's FIXED alias mapping failed: give the hold back (ntdll then uses layout 1).
    private static func rwAliasDrop(_ kr: kern_return_t) {
        guard scHoldTaken else { return }
        vm_deallocate(mach_task_self_, scLayout2Hold, scLayout2HoldSize)
        scHoldTaken = false
        LogStore.shared.log(String(format: "[sc-cef] layout 2: the RW alias could not be mapped at 0x%lx (kr=%d) -- hold released, usual placement",
                                   Int(scLayout2Alias), kr), level: .error)
    }

    // 0 treats JIT as ready whenever CS_DEBUGGED is set, as before, without asking whether a debugger is attached.
    private static let attachCheck = MadeiraConfig.flag("MADEIRA_JIT_ATTACH_CHECK")

    /// JIT can serve a launch: CS_DEBUGGED is set, and either a debugger is
    /// attached to answer the pool request or this run's pool exists already.
    /// CS_DEBUGGED alone is not enough: it stays set after a debugger leaves, which
    /// is the state StikDebug's own app list (attach, then detach) leaves behind.
    /// ml1235: the flag is read without jit_check_debugged's log line; the library
    /// polls this every 2 s for the whole app run (and waitForDebugger every 0.5 s).
    static var ready: Bool {
        guard SigningStatus.current.debugged else { return false }
        return !attachCheck || poolTaken || isDebuggerAttached()
    }

    /// CS_DEBUGGED is set but nothing can answer a pool request: JIT has to be
    /// enabled again, through Madeira, before a game can start.
    static var flaggedWithoutDebugger: Bool { SigningStatus.current.debugged && !ready }

    /// ml1234: the early pool placeholder is unmapped once per app run. A launch that
    /// fails without a debugger now leaves the app up, and a second pool request
    /// unmapped the placeholder's range again, under whatever had been mapped there
    /// since (malloc, Metal, IOSurface).
    private static var earlyPoolReleased = false

    /// madeira-bcd exe-window-mb, automatic: the window a game's own fixed-base
    /// exe needs, measured from its PE header before the session starts
    /// (fixedBaseWindowMB). 0: nothing larger than the 128MB window was found.
    /// Read once by the next allocatePool, then cleared, so it never carries over
    /// to another game.
    static var exeWindowAutoMB = 0

    /// madeira-bcd: the largest executable window (MB, 16MB steps) that an exe
    /// under `folder` needs: one whose relocations are stripped (or that has no
    /// relocation directory), based in [0x140000000, 0x180000000), ending above
    /// the 128MB window. Only the first 4KB of each exe are read. nil when none
    /// needs more than 128MB.
    static func fixedBaseWindowMB(in folder: URL) -> (mb: Int, exe: String)? {
        let winBase: UInt64 = 0x140000000, ceiling: UInt64 = 0x180000000
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var best: (end: UInt64, exe: String)? = nil
        var seen = 0
        for case let url as URL in walker {
            guard url.pathExtension.lowercased() == "exe" else { continue }
            seen += 1
            if seen > 256 { break }
            guard let fh = try? FileHandle(forReadingFrom: url) else { continue }
            let head = (try? fh.read(upToCount: 4096)) ?? Data()
            try? fh.close()
            let b = [UInt8](head)
            func u16(_ o: Int) -> UInt64 { o >= 0 && o + 2 <= b.count ? UInt64(b[o]) | UInt64(b[o + 1]) << 8 : 0 }
            func u32(_ o: Int) -> UInt64 { u16(o) | u16(o + 2) << 16 }
            func u64(_ o: Int) -> UInt64 { u32(o) | u32(o + 4) << 32 }
            guard b.count >= 0x40, b[0] == 0x4d, b[1] == 0x5a else { continue }
            let pe = Int(u32(0x3c))
            guard pe > 0, pe + 24 + 160 <= b.count, u32(pe) == 0x4550 else { continue }
            let characteristics = u16(pe + 22)
            let opt = pe + 24
            guard u16(opt) == 0x20b else { continue }              // PE32+ only
            let imageBase = u64(opt + 24)
            let sizeOfImage = u32(opt + 56)
            let relocSize = u32(opt + 112 + 5 * 8 + 4)
            guard characteristics & 0x1 != 0 || relocSize == 0 else { continue }
            guard imageBase >= winBase, imageBase < ceiling else { continue }
            let end = imageBase + sizeOfImage
            if end > winBase + (128 << 20) && end > (best?.end ?? 0) {
                best = (end: end, exe: url.lastPathComponent)
            }
        }
        guard let found = best else { return nil }
        let mb = Int((found.end - winBase + (16 << 20) - 1) >> 24) * 16
        return (mb: mb, exe: found.exe)
    }

    /// Allocate a JIT memory pool via BRK #0xf00d WITHOUT detaching the debugger.
    /// The debugger stays attached so Wine can use BRK to prepare PE code pages.
    static func allocatePool(poolSize requestedPoolSize: Int = 128 * 1024 * 1024,
                             configuration: [String: String]? = nil) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        allocationLock.lock()
        defer { allocationLock.unlock() }
        allocationValues = configuration
        defer { allocationValues = nil }
        if let pool = preparedPool {
            poolFailure = nil
            let text = (configurationValue("exe-window-mb") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let wanted = text.isEmpty ? exeWindowAutoMB : (Int(text) ?? 0)
            exeWindowAutoMB = 0
            let skipsWindow = poolFlag("MADEIRA_NO_EXE_WINDOW", default: false)
            // A guarded fallback excludes the default window from the pool
            // without owning the mappings there. Never advertise it as held,
            // or use it to satisfy an explicit fixed-image requirement.
            let guardedFallback = preparedWindowGuard && text.isEmpty && wanted == 0
            guard guardedFallback || (skipsWindow ? 0 : min(max(wanted, 128), 960)) <= preparedWindowMB else {
                poolFailure = LF("The JIT pool was prepared at app entry with a %@ MB executable window. Set the required exe-window-mb in Steam runtime config and reopen mdeck before starting this program.", String(preparedWindowMB))
                return nil
            }
            let keys = ["pool-split", "pool-page-fit", "pool-pair", "pool-mid", "pool-low", "pool-low-margin",
                    "pool-pair-below", "pool-pair-below-wins", "env.MADEIRA_SC_PA_POOLS", "env.MADEIRA_EXE_WINDOW_CARVE",
                    "env.MADEIRA_SHORT_MAP_ALIAS", "env.MADEIRA_SHORT_MAP_WOW_SLOT",
                    "env.MADEIRA_POOL_SPLIT_AUTO", "env.MADEIRA_POOL_WINDOW_GUARD", "env.MADEIRA_NO_EXE_WINDOW"]
            let changed = keys.filter { (configurationValue($0) ?? "") != (preparedValues[$0] ?? "") }
            if requestedPoolSize != preparedRequest || !changed.isEmpty {
                LogStore.shared.log("[jit-entry-pool] using the existing process pool; pool/layout changes apply after reopening mdeck (\(changed.joined(separator: ", ")))")
            }
            LogStore.shared.log("[jit-entry-pool] reusing A/B/C prepared at app entry; no debugger allocation")
            return pool
        }
        if let terminalPoolFailure {
            poolFailure = terminalPoolFailure
            return nil
        }
        guard isDebuggerAttached() else {
            poolFailure = noDebuggerMessage
            return nil
        }
        let keys = ["pool-split", "pool-page-fit", "pool-pair", "pool-mid", "pool-low", "pool-low-margin",
                    "pool-pair-below", "pool-pair-below-wins", "env.MADEIRA_SC_PA_POOLS", "env.MADEIRA_EXE_WINDOW_CARVE",
                    "env.MADEIRA_SHORT_MAP_ALIAS", "env.MADEIRA_SHORT_MAP_WOW_SLOT",
                    "env.MADEIRA_POOL_SPLIT_AUTO", "env.MADEIRA_POOL_WINDOW_GUARD", "env.MADEIRA_NO_EXE_WINDOW"]
        let values = Dictionary(uniqueKeysWithValues: keys.compactMap { key in configurationValue(key).map { (key, $0) } })
        let pool = allocateFreshPool(poolSize: requestedPoolSize)
        if let pool {
            preparedPool = pool
            preparedRequest = requestedPoolSize
            preparedValues = values
            logPreparedPool(pool)
        } else {
            terminalPoolFailure = poolFailure ?? L("The JIT memory pool could not be prepared. Close and reopen mdeck, then enable JIT again.")
            poolFailure = terminalPoolFailure
        }
        return pool
    }

    private static func allocateFreshPool(poolSize requestedPoolSize: Int) -> (rx: UnsafeMutableRawPointer, rw: UnsafeMutableRawPointer, size: Int)? {
        var poolSize = requestedPoolSize      // ml1036: may shrink to fit, see the hole census below
        poolFailure = nil
        probeBBase = nil
        logBigMappings("before pool request", atRequest: true)
        logEarlyRegions()
        defer {
            _ = releaseEarlyRegion(MADEIRA_EARLY_REGION_B, reason: "pool preparation ended")
            _ = releaseEarlyRegion(MADEIRA_EARLY_REGION_C, reason: "pool preparation ended")
        }
        LogStore.shared.log("Allocating \(poolSize / 1024 / 1024)MB JIT pool via debugger...")
        // madeira-bcd Social Club layout 2: take the [0x7000000000, +4 GB) hold
        // FIRST. Taken at alias time it lost the race on build 348 (GTA log
        // 2026-10-03 08:00: "is not free (kr=3)", the RW alias then landed at
        // 0x7014f68000 and libcef.dll's 32 GB pools had no slot -> int3): the
        // kernel hands out 0x7000000000 to the first large ANYWHERE request
        // (the debugger's pool regions, ml78/ml596). rwAliasHint() is
        // idempotent once the hold is taken; a no-op without layout 2.
        _ = rwAliasHint()
        // short-map-wow-slot: hold the 454 GB map's only guest-window slot first, for the same reason.
        if !contiguousOnly { takeShortMapWowHold() }

        let debuggerAttached = isDebuggerAttached()
        LogStore.shared.log("[jit-debugger] attached=\(debuggerAttached ? 1 : 0) at the pool request")
        // With no debugger attached, a JIT request fails the launch with a message; 0 lets it crash the app as before.
        // CS_DEBUGGED stays set after a debugger detaches (JIT enabled by a tool
        // that attaches and leaves, or without Madeira's script), and the pool
        // request below is a BRK only a debugger can answer: with nobody attached
        // it killed the app (EXC_BREAKPOINT in jit26_prepare_region). P_TRACED says
        // whether a debugger is attached now. The handler cannot take a BRK away
        // from an attached debugger, which sees the exception first, so a wrong
        // reading costs nothing.
        if !debuggerAttached && MadeiraConfig.flag("MADEIRA_JIT_TRAP_FALLBACK") {
            jit_arm_trap_fallback()
            LogStore.shared.log("[jit-debugger] no debugger is attached although CS_DEBUGGED is set: "
                + "an unanswered pool request now fails the launch instead of crashing the app", level: .error)
        }

        // iOS-Madeira: FEX's dispatcher emit has a position-dependent encoding
        // bug — only works when the JIT pool lands at a high enough address
        // (empirically ≥ 0x119000000, so dispatcher at +0x7ffc130 has top byte
        // 0x12). When iOS allocates 0x114-0x117xxx the dispatcher's literal-
        // pool fixups silently break and execution branches to zero memory
        // before the first compiled block runs. Pre-claim ~96MB of low address
        // space to push the next ANYWHERE allocation up.
        //
        // We keep these allocations alive for the lifetime of the process —
        // freeing them could let iOS reuse them and cause aliasing issues.
        var pinChunks: [vm_address_t] = []
        let chunkSize = 16 * 1024 * 1024  // 16 MB per chunk
        // Pin until the allocation frontier crosses the mode-A threshold
        // (0x119000000) instead of a fixed 96MB. A fixed count loses the
        // ASLR lottery whenever the base slide is low (observed 2026-07-03:
        // 6 chunks ended at 0x118790000, pool landed 8.4MB short of the
        // threshold and the run fast-failed). vm_allocate is zero-fill
        // reserve-only, so extra chunks don't add resident footprint.
        // The BAD POOL check below stays as the safety net for non-
        // sequential placements.
        let pinTarget: vm_address_t = 0x119000000
        let maxChunks = 32                 // safety cap (512 MB of reservation)
        for i in 0..<maxChunks {
            var addr: vm_address_t = 0
            let kr = vm_allocate(mach_task_self_, &addr, vm_size_t(chunkSize), VM_FLAGS_ANYWHERE)
            if kr == KERN_SUCCESS {
                // ml1036: if the frontier is ALREADY past the threshold this chunk
                // pins nothing useful and costs 16MB of the scarcest VA we have
                // (the low gap must hold the pool AND the 0x140000000 window).
                if addr >= pinTarget {
                    vm_deallocate(mach_task_self_, addr, vm_size_t(chunkSize))
                    LogStore.shared.log(String(format: "JIT-pool frontier already at 0x%lx — no pin needed", Int(addr)))
                    break
                }
                pinChunks.append(addr)
                LogStore.shared.log(String(format: "JIT-pool pin chunk %d at 0x%lx (16MB)", i, Int(addr)))
                if addr + vm_address_t(chunkSize) >= pinTarget { break }
            } else {
                LogStore.shared.log("JIT-pool pin chunk \(i) FAILED kr=\(kr)", level: .error)
                break
            }
        }

        // Ask debugger to allocate RX pages (x0=0 triggers _M allocation).
        // With pin chunks claimed, this should land at a higher address.
        //
        // Two placement constraints (violating either bricks the session):
        // - LOW BOUND: FEX has a position-dependent emit bug below
        //   0x119000000 (mode A: dispatcher branches to zero memory before
        //   block 0 runs; higher-address mode B is runtime-patched in
        //   signal_arm64_ios.c init_syscall_frame).
        // - GUEST WINDOW (ml78, 2026-07-13): with the 896MB pool the kernel
        //   often places the region at 0x7000000000 — inside the guest
        //   x86-64 64GB window [0x70,0x80)G where Wine packs PE images and
        //   the fault handlers classify PCs as guest addresses. Executing
        //   pool code there hangs the first pool call silently (black
        //   screen / wallpaper-only desktop).
        // Reject bad placements and re-roll: a bad region is freed when the
        // kernel allows, otherwise kept alive as a pin.
        // ⚠️ ml596: the old claim that the next pick "must land elsewhere" is FALSE.
        // ml595 freed and re-requested three times and the kernel handed back the
        // SAME 0x7000000000 hole each time, so the retry loop is not a strategy —
        // it is three identical attempts. Failure is therefore deterministic within
        // a launch and the caller must abort rather than run without a pool. A real
        // fix needs explicit placement (hinted allocation / reserve-and-carve),
        // not a re-roll; simply pinning the bad region to force a different address
        // costs another 896MB against the 4096MB jetsam ceiling.
        // ml1034: HOLD THE EXECUTABLE WINDOW BEFORE ALLOCATING RX.
        //
        // ml977 reserved [0x140000000,0x150000000) only AFTER the RX pool was
        // allocated, so on the iPhone 18 Pro the pool got there first and the
        // reservation could only report the loss:
        //
        //   ml977: could NOT reserve the executable window (kr=3)
        //   ml977: RX pool overlaps the executable window -- RX placement, not RW,
        //          would need changing
        //   ml977: RX=[0x122000000,0x142000000)          <- contains 0x140000000
        //   ml985: preferred base 0x140000000+0x70000 REFUSED status=0xc0000018
        //
        // RDR2.exe has BASERELOC rva=0 size=0, so it CANNOT be relocated: moved
        // to 0x146a90000, every absolute pointer in it stayed behind. Its TLS
        // AddressOfCallBacks still read 0x1432ba978 (relocated it would be
        // 0x14954a978), call_tls_callbacks walked that stale array and called
        // garbage:
        //
        //   CompileBlock: REFUSING low/invalid RIP=0x170
        //   [redeliv] 2000 identical redeliveries pc=0x0 -- unrecoverable host
        //             fault misdelivered to guest -> terminating
        //
        // The diagnosis was already in our own log; only the ORDER was wrong. So
        // reserve first: the debugger's allocator cannot hand back a range that
        // is already mapped, which removes the collision without naming an RX
        // address ourselves. Failure is still never fatal -- we log and continue
        // exactly as before, and MADEIRA_NO_EXE_WINDOW=1 skips it.
        let exeWinBase: vm_address_t = 0x140000000
        // ml1037: 128MB, not 256MB. The census on the iPhone 18 Pro read
        //   0x12067c000+505MB | [window 256MB] | 0x150000000+500MB | 0x16fa24000+261MB
        // i.e. the window itself was what split the low gap into pieces too small
        // for the pool, and the 496MB pool that did fit ran out mid-load
        // ("EXEC ALLOC FAILED ... JIT pool exhausted", exit 0xc000012d: 406MB of
        // image copies + 64MB of live code buffers). Halving the window gives the
        // hole above it ~628MB contiguous. The largest fixed-base image we ship
        // against ends at +117MB; ntdll hands the window to the first fixed map
        // of >=64MB that fits, and reads the size from WINE_IOS_EXE_WINDOW.
        var exeWinSize: vm_address_t = 0x8000000           // 128MB
        // madeira-bcd exe-window-mb: a fixed-base main image larger than the window
        // cannot load at all. The Adventures of Elliot's Elliot-Win64-Shipping.exe
        // is 473MB with its relocations stripped (characteristics 0x23): the 128MB
        // window could not hold it, the pool started at 0x148000000, and the loader
        // failed with "failed to create main module ... c0000018". MapleStory.exe
        // (183MB, issue #329) is the same case. `exe-window-mb = N` in the game's
        // own file (or madeira.cfg) widens the window to N MB once the early pool
        // placeholder above it is released (below), so the pool is placed above the
        // image instead.
        // Unset, the size measured from the game's own fixed-base exe before the session
        // (exeWindowAutoMB, Madeira Dock launches) is used; 128 or less turns that off.
        let exeWinWantedMB: Int = {
            let autoMB = exeWindowAutoMB
            exeWindowAutoMB = 0
            let text = (configurationValue("exe-window-mb") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let mb = text.isEmpty ? autoMB : (Int(text) ?? 0)
            guard mb > 128 else { return 0 }
            return min(mb, 960)                             // the window must end below 0x180000000
        }()
        func overlapsExeWindow(_ base: vm_address_t, _ len: vm_address_t) -> Bool {
            return base < exeWinBase + exeWinSize && base + len > exeWinBase
        }
        let skipWindow = poolFlag("MADEIRA_NO_EXE_WINDOW", default: false)
        var windowHeld = false
        if !skipWindow && madeira_early_window_base == UInt(exeWinBase) && madeira_early_window_size == UInt(exeWinSize) {
            // ml1040: already held since image load (JITAllocator.c constructor).
            windowHeld = true
            setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
            LogStore.shared.log("ml1040: executable window [0x140000000,+128MB) held since image load", level: .success)
        } else if !skipWindow {
            var winAddr: vm_address_t = exeWinBase
            let krWin = vm_allocate(mach_task_self_, &winAddr, vm_size_t(exeWinSize), 0 /* VM_FLAGS_FIXED */)
            if krWin == KERN_SUCCESS && winAddr == exeWinBase {
                windowHeld = true
                setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
                LogStore.shared.log("ml1034: reserved executable window [0x140000000,0x150000000) BEFORE "
                    + "RX allocation - a fixed-base main image can now load where it must; "
                    + "ntdll releases it on demand", level: .success)
            } else {
                if krWin == KERN_SUCCESS { vm_deallocate(mach_task_self_, winAddr, vm_size_t(exeWinSize)) }
                LogStore.shared.log("ml1034: could NOT reserve the executable window (kr=\(krWin)) BEFORE "
                    + "RX - something else already holds 0x140000000; a non-relocatable image will be "
                    + "displaced and its absolute pointers will be stale", level: .error)
                // ml1097: NAME the occupant. The ml1095 build hit this on every launch
                // (0x140000000+88MB taken before the image-load constructor ran)
                // and nothing said what it was.
                var pa = vm_address_t(exeWinBase)
                var ps: vm_size_t = 0
                var pinfo = vm_region_basic_info_data_64_t()
                var pcnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var pobj: mach_port_t = 0
                let pkr = withUnsafeMutablePointer(to: &pinfo) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(pcnt)) {
                        vm_region_64(mach_task_self_, &pa, &ps, VM_REGION_BASIC_INFO_64, $0, &pcnt, &pobj)
                    }
                }
                if pobj != 0 { mach_port_deallocate(mach_task_self_, pobj) }
                var depth: natural_t = 0
                var sinfo = vm_region_submap_info_data_64_t()
                var scnt = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<Int32>.size)
                var sa = vm_address_t(exeWinBase)
                var ss: vm_size_t = 0
                _ = withUnsafeMutablePointer(to: &sinfo) {
                    $0.withMemoryRebound(to: Int32.self, capacity: Int(scnt)) {
                        vm_region_recurse_64(mach_task_self_, &sa, &ss, &depth, $0, &scnt)
                    }
                }
                var dl = Dl_info()
                let named = dladdr(UnsafeRawPointer(bitPattern: UInt(exeWinBase)), &dl) != 0
                let image = named && dl.dli_fname != nil ? String(cString: dl.dli_fname) : "(no dyld image)"
                LogStore.shared.log(String(format: "ml1097: occupant of 0x140000000: region 0x%lx+%luMB prot=%d/%d (kr=%d) user_tag=%u share=%d resident=%u pages; %@",
                                           Int(pa), Int(ps >> 20), pinfo.protection, pinfo.max_protection, pkr,
                                           sinfo.user_tag, Int(sinfo.share_mode), sinfo.pages_resident, image), level: .error)
            }
        }

        let goodLow = 0x119000000
        let guestLo = 0x7000000000
        let guestHi = 0x8000000000

        // ml1036: HOLE CENSUS, then size the pool to what can actually be placed.
        //
        // ml1034 held the window first, and the very next launch could not place
        // the pool at all: three identical "BAD POOL placement 0x7000000000"
        // and an abort. The debugger's allocator is first-fit with no address
        // hint, and on this phone the usable low gap is small -- from the slide-
        // dependent frontier (0x11ed.. to 0x1258.. observed) up to the window.
        // With the frontier at 0x1223d0000 that is 460MB: a 512MB pool does not
        // fit, so the kernel falls through to the guest window, which we refuse.
        // Before ml1034 the same launch would have "worked" by swallowing
        // 0x140000000 and then killing any fixed-base game -- so the choice is
        // between a smaller pool and a run that cannot survive. Measure the
        // holes, log them, and take the largest pool that fits.
        // ml1040: the run directly above the window has been held since image load
        // so that nothing of ours could land in it. Release it now -- the very
        // next allocation of this size is the debugger's.
        var plugs: [(vm_address_t, vm_size_t)] = []
        // madeira-bcd split pool switch (see SPLIT POOL below); the census reads it too.
        let split = splitPolicy(contiguousOnly: contiguousOnly, setting: configurationValue("pool-split"),
                                automatic: poolFlag("MADEIRA_POOL_SPLIT_AUTO"))
        let splitValue = split.value
        if split.automatic {
            LogStore.shared.log("[pool-split-auto] no pool-split setting, allowing a split if needed")
        }
        // Opt-in: keep page-sized remainders in A/B instead of discarding up to
        // 16MB from each free run. The requested A+B budget and region C stay unchanged.
        let pageFit = ["1", "on", "true", "yes"].contains(splitValue)
            && ["1", "on", "true", "yes"].contains((configurationValue("pool-page-fit") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if pageFit {
            LogStore.shared.log("[pool-split] page-fit=1: A/B requests fit 16KB pages within the requested \(requestedPoolSize >> 20)MB budget; C retains pool-low-margin")
        }
        // madeira-bcd pool-pair (below): region A's run and the size the single-region
        // pool would have had, for the check after the request.
        var pairA: (base: vm_address_t, size: vm_address_t)? = nil
        var pairARunEnd: vm_address_t = 0
        var pairSingle = 0
        var pairBelow = false   // pool-pair-below: A below the window, B above it
        let pairBelowOn = ["1", "on", "true", "yes"].contains((configurationValue("pool-pair-below") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        // pool-pair-below-wins (opt-in, `pool-pair-below-wins = 1` with pool-pair-below = 1; default off): the below
        // pair is also tried when a pair ABOVE the window was found, and replaces it when it is larger. Demon Slayer
        // Hinokami Chronicles 215 (iPhone18,1, 2 player logs): "pair above the window: A=0x161000000+192MB
        // B=0x16e0a0000+272MB total=464MB (single best was 304MB at 0x12c118000, below the window ...)" then
        // "[jit-pool] EXHAUSTED"; the below pair (that 304-336 MB run + the ~288 MB run above) was never considered
        // because the pair above existed. Off: pool-pair-below-wins = 0 (or unset) = 215 behaviour.
        let pairBelowWins = pairBelowOn && ["1", "on", "true", "yes"].contains((configurationValue("pool-pair-below-wins") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        let earlyPoolBase = vm_address_t(madeira_early_pool_base)
        let earlyPoolSize = vm_address_t(madeira_early_pool_size)
        // exe-window-carve (LEGO Batman LotDK 215 log, Metaphor Dock run): the widening
        // below runs AFTER the placeholder is unmapped, so anything that maps first-fit in
        // between lands at 0x148000000 ("first blocker ... region 0x148000000+4096KB
        // user_tag=2", malloc). With env.MADEIRA_EXE_WINDOW_CARVE = 1 the part of the
        // placeholder the window needs is never unmapped: it becomes the extension.
        // Off by default. Never relinquish an extension that has already been reserved.
        let carveOn = (configurationValue("env.MADEIRA_EXE_WINDOW_CARVE") ?? ProcessInfo.processInfo.environment["MADEIRA_EXE_WINDOW_CARVE"]) == "1"
        let carveWanted: vm_address_t = (exeWinWantedMB > 0 && windowHeld && vm_address_t(exeWinWantedMB) << 20 > exeWinSize)
            ? (vm_address_t(exeWinWantedMB) << 20) - exeWinSize : 0
        var carvedExt: vm_address_t = 0
        if earlyPoolBase != 0 && earlyPoolReleased {
            LogStore.shared.log(String(format: "ml1234: the early pool placeholder 0x%lx+%luMB was released by an earlier pool request in this run; not unmapped again",
                                       Int(earlyPoolBase), Int(earlyPoolSize >> 20)))
        } else if earlyPoolBase != 0 {
            if carveOn && carveWanted > 0 && earlyPoolBase == exeWinBase + exeWinSize && earlyPoolSize > carveWanted,
               vm_deallocate(mach_task_self_, earlyPoolBase + carveWanted, vm_size_t(earlyPoolSize - carveWanted)) == KERN_SUCCESS {
                carvedExt = carveWanted
                LogStore.shared.log(String(format: "[exe-window-carve] rev=1 kept 0x%lx+%luMB of the early pool placeholder as the window's extension; released the rest 0x%lx+%luMB",
                                           Int(earlyPoolBase), Int(carveWanted >> 20), Int(earlyPoolBase + carveWanted),
                                           Int((earlyPoolSize - carveWanted) >> 20)), level: .success)
            } else {
                if carveOn && carveWanted > 0 {
                    LogStore.shared.log(String(format: "[exe-window-carve] rev=1 on, but not used: placeholder 0x%lx+%luMB does not start at the window's end 0x%lx or is not larger than the %luMB the window needs",
                                               Int(earlyPoolBase), Int(earlyPoolSize >> 20), Int(exeWinBase + exeWinSize),
                                               Int(carveWanted >> 20)), level: .error)
                }
                vm_deallocate(mach_task_self_, earlyPoolBase, vm_size_t(earlyPoolSize))
            }
            earlyPoolReleased = true
            LogStore.shared.log(String(format: "ml1040: released the early pool placeholder 0x%lx+%luMB for the debugger",
                                       Int(earlyPoolBase), Int(earlyPoolSize >> 20)))
            // madeira-bcd: what the placeholder ran into at image load. Normally the
            // main thread's stack (VM tag 30); anything else that low splits the pool.
            if madeira_early_intruder_base != 0 {
                if earlyPoolBase == exeWinBase + exeWinSize {
                    LogStore.shared.log(String(format: "ml1135: the placeholder ended at the mapping 0x%lx+%luMB (VM tag %u, prot %u), already there at image load",
                                               Int(madeira_early_intruder_base), Int(madeira_early_intruder_size >> 20),
                                               madeira_early_intruder_tag, madeira_early_intruder_prot))
                } else {
                    LogStore.shared.log(String(format: "ml1135: fixed 0x%lx was blocked at image load by 0x%lx+%luMB (VM tag %u, prot %u); fallback held 0x%lx+%luMB above it",
                                               Int(exeWinBase + exeWinSize),
                                               Int(madeira_early_intruder_base), Int(madeira_early_intruder_size >> 20),
                                               madeira_early_intruder_tag, madeira_early_intruder_prot,
                                               Int(earlyPoolBase), Int(earlyPoolSize >> 20)))
                }
            }
        } else {
            LogStore.shared.log("ml1040: no early pool placeholder was obtained — placement is left to chance", level: .error)
            // ml1135: what was already mapped above the window at image load (user_tag
            // is the VM_MEMORY_* allocation tag; 0 = untagged anonymous memory).
            if madeira_early_intruder_base != 0 {
                LogStore.shared.log(String(format: "ml1135: the placeholder was blocked at image load by a mapping at 0x%lx+%luMB (VM tag %u, prot %u) -- this is what shrinks the JIT pool",
                                           Int(madeira_early_intruder_base), Int(madeira_early_intruder_size >> 20),
                                           madeira_early_intruder_tag, madeira_early_intruder_prot), level: .error)
            }
        }
        // Release B only at the pool census. C remains protected through A/B's
        // debugger requests, unless this launch has disabled it.
        _ = releaseEarlyRegion(MADEIRA_EARLY_REGION_B, reason: "A/B allocation begins")
        let wantsLow = !contiguousOnly && ["1", "on", "true", "yes"].contains((configurationValue("pool-low") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if !wantsLow || !windowHeld {
            _ = releaseEarlyRegion(MADEIRA_EARLY_REGION_C, reason: "C disabled or executable window not held")
        }
        // madeira-bcd exe-window-mb (see above): the placeholder above the window was
        // just released, so the run directly above it is free; take the extension
        // before the census and the pool request see it. Fails visibly, never fatally:
        // the window then stays 128MB, as without the setting.
        if exeWinWantedMB > 0 && windowHeld && carvedExt > 0 {
            // exe-window-carve: the extension has been held since image load (PROT_NONE).
            exeWinSize += carvedExt
            setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
            LogStore.shared.log(String(format: "[exe-window] widened to [0x%lx,0x%lx) %luMB for a large fixed-base image "
                + "(exe-window-carve: kept from the placeholder); the pool is placed above it", Int(exeWinBase),
                Int(exeWinBase + exeWinSize), Int(exeWinSize >> 20)), level: .success)
        } else if exeWinWantedMB > 0 && windowHeld {
            let wanted = vm_address_t(exeWinWantedMB) << 20
            var ext = exeWinBase + exeWinSize
            let extSize = wanted - exeWinSize
            let kr = vm_allocate(mach_task_self_, &ext, vm_size_t(extSize), 0 /* VM_FLAGS_FIXED */)
            if kr == KERN_SUCCESS && ext == exeWinBase + exeWinSize {
                vm_protect(mach_task_self_, ext, vm_size_t(extSize), 0, VM_PROT_NONE)
                exeWinSize = wanted
                setenv("WINE_IOS_EXE_WINDOW", String(format: "%lx:%lx", Int(exeWinBase), Int(exeWinSize)), 1)
                LogStore.shared.log(String(format: "[exe-window] widened to [0x%lx,0x%lx) %luMB for a large fixed-base image "
                    + "(exe-window-mb); the pool is placed above it", Int(exeWinBase), Int(exeWinBase + exeWinSize),
                    Int(exeWinSize >> 20)), level: .success)
            } else {
                if kr == KERN_SUCCESS { vm_deallocate(mach_task_self_, ext, vm_size_t(extSize)) }
                LogStore.shared.log(String(format: "[exe-window] could NOT widen the window to %dMB (kr=%d): something already "
                    + "holds [0x%lx,0x%lx) -- it stays 128MB, and an image larger than that cannot load at its base",
                    exeWinWantedMB, kr, Int(exeWinBase + exeWinSize), Int(exeWinBase) + (exeWinWantedMB << 20)), level: .error)
            }
        } else if exeWinWantedMB > 0 {
            LogStore.shared.log("[exe-window] exe-window-mb = \(exeWinWantedMB) ignored: the executable window is not held", level: .error)
        }
        preparedWindowMB = windowHeld ? Int(exeWinSize >> 20) : 0
        let windowGuard = !windowHeld && !skipWindow && poolFlag("MADEIRA_POOL_WINDOW_GUARD")
        preparedWindowGuard = windowGuard
        let window = exeWinBase..<(exeWinBase + exeWinSize)
        if windowGuard {
            LogStore.shared.log("[pool-window-guard] excluding the partially occupied executable window")
        }
        do {
            func scanPoolHoles() -> [(base: vm_address_t, size: vm_address_t)] {
                var found: [(base: vm_address_t, size: vm_address_t)] = []
                var addr = vm_address_t(goodLow)
                var prevEnd = vm_address_t(goodLow)
                while addr < vm_address_t(guestLo) {
                    var rsize: vm_size_t = 0
                    var info = vm_region_basic_info_data_64_t()
                    var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
                    var obj: mach_port_t = 0
                    let kr = withUnsafeMutablePointer(to: &info) {
                        $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                            vm_region_64(mach_task_self_, &addr, &rsize, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                        }
                    }
                    if obj != 0 { mach_port_deallocate(mach_task_self_, obj) }
                    if kr != KERN_SUCCESS { break }
                    let start = min(addr, vm_address_t(guestLo))
                    if start > prevEnd {
                        for part in poolRanges(prevEnd..<start, excluding: windowGuard ? window : nil)
                            where part.upperBound - part.lowerBound >= 64 << 20 {
                            found.append((part.lowerBound, part.upperBound - part.lowerBound))
                        }
                    }
                    prevEnd = max(prevEnd, addr + vm_address_t(rsize))
                    addr = prevEnd
                }
                return found
            }
            var holes: [(base: vm_address_t, size: vm_address_t)] = scanPoolHoles()
            let desc = holes.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
            LogStore.shared.log("ml1036: free holes >=64MB in [0x119000000,0x7000000000) with the window held: "
                + (desc.isEmpty ? "NONE" : desc))
            if poolFlag("MADEIRA_POOL_OCCUPANTS") {
                logMappings("[pool-occupants]", from: vm_address_t(goodLow), minimumMB: 8, limit: 24)
            }
            var largest = holes.map { $0.size }.max() ?? 0
            // madeira-bcd pool-pair (pool-split only): two runs ABOVE the window, split
            // only by the main thread's stack, can beat the largest single run when that
            // one lies BELOW the window, where the pool cannot split ("the gap would
            // hold the executable window"). GTA V build 364, 21:00 and 23:47: 470MB below
            // vs 369+331MB / 436+327MB above -> a 464MB pool and "[jit-pool] EXHAUSTED";
            // the pair gives 688 / 752MB. Region A takes the run above the window (every
            // lower run that could hold it is plugged, so first-fit lands there) and
            // takeSecondRegion then takes B exactly as for any split pool. Used only when
            // the pair is larger than the single-region pool;
            // `pool-pair = 0` in the game's file or madeira.cfg turns it off.
            // madeira-bcd: also when the single pool lands ABOVE the window, in the
            // higher of two runs there. takeSecondRegion only looks above the pool, so
            // the lower run was lost: The Adventures of Elliot (480MB window) got a
            // 288MB pool at 0x16d848000+295MB while 0x15e000000+240MB sat unused below
            // it, and FEX rebuilt its code cache 2,329 times in five minutes. Region A
            // may now be any run of 128MB or more: B continues the same pool span.
            let pairOff = ["0", "off", "false", "no"].contains((configurationValue("pool-pair") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let ceiling: vm_address_t = 0x180000000           // SHARED_REGION_BASE_ARM64, as takeSecondRegion
            let pageFitHeadroom: vm_address_t = pageFit ? (8 << 20) : 0
            let singleAvail = largest > (264 << 20) + pageFitHeadroom ? largest - pageFitHeadroom : largest
            let singleFit = singleAvail < vm_address_t(poolSize)
                ? poolRunSize(available: singleAvail, wanted: vm_address_t(poolSize), pageFit: pageFit)
                : vm_address_t(poolSize)
            if ["1", "on", "true", "yes"].contains(splitValue) && windowHeld && !pairOff && singleFit < vm_address_t(poolSize) {
                // Where the single-region request lands: first-fit, past ml1040's plugs
                // (holes below the placeholder, only when a hole above it fits).
                let steered = earlyPoolBase != 0 && holes.contains { $0.base + $0.size > earlyPoolBase && $0.size >= singleFit }
                let singleAt = holes.first(where: { $0.size >= singleFit && !(steered && $0.base + $0.size <= earlyPoolBase) })
                if let s = singleAt {
                    var best = singleFit
                    var bestB: (base: vm_address_t, size: vm_address_t) = (base: 0, size: 0)
                    for run in holes where run.base >= exeWinBase + exeWinSize && run.base < ceiling {
                        let runCap = min(run.size, ceiling - run.base)
                        let aAvail = runCap > (136 << 20) + pageFitHeadroom ? runCap - pageFitHeadroom : runCap
                        let aFit = min(poolRunSize(available: aAvail,
                                                  wanted: vm_address_t(poolSize), pageFit: pageFit), vm_address_t(poolSize))
                        guard aFit >= 128 << 20, aFit < vm_address_t(poolSize) else { continue }
                        // B as takeSecondRegion picks it: the largest run in [A's end, ceiling),
                        // the rest of A's own run included.
                        let aEnd = run.base + aFit
                        var bRun: (base: vm_address_t, size: vm_address_t) = (base: aEnd, size: min(run.base + run.size, ceiling) - aEnd)
                        for h in holes where h.base > run.base && h.base < ceiling && min(h.base + h.size, ceiling) - h.base > bRun.size {
                            bRun = (base: h.base, size: min(h.base + h.size, ceiling) - h.base)
                        }
                        let bFit = poolRunSize(available: bRun.size, wanted: vm_address_t(poolSize) - aFit, pageFit: pageFit)
                        if bFit >= 64 << 20 && aFit + bFit > best {
                            best = aFit + bFit
                            pairA = (base: run.base, size: aFit)
                            pairARunEnd = run.base + runCap
                            bestB = (base: bRun.base, size: bFit)
                        }
                    }
                    // [pool-pair-below] OPT-IN (`pool-pair-below = 1` in the game's file or madeira.cfg; default off): when no
                    // pair above the window beats the single run, take region A BELOW the window and B above it, the window
                    // lying in the hole between them (RE Requiem 182: 364MB below + 286MB above = 650MB, against 352MB). Region A
                    // is a run below the window, B is as takeSecondRegion picks it (the largest run above A, which must lie
                    // above the window), and pool-mid = 1 may still add the run between them. The pair is used only when it
                    // beats the single run by 64MB or more; the placement checks and the fallback below are the pool-pair ones.
                    let abovePair = pairA.map { (base: $0.base, size: $0.size, total: best) }
                    if (pairA == nil || pairBelowWins) && pairBelowOn {
                        let winEnd = exeWinBase + exeWinSize
                        for run in holes where run.base >= vm_address_t(goodLow) && run.base + run.size <= exeWinBase {
                            let aFit = min(poolRunSize(available: run.size, wanted: vm_address_t(poolSize), pageFit: pageFit),
                                           vm_address_t(poolSize))
                            guard aFit >= 64 << 20, aFit < vm_address_t(poolSize) else { continue }
                            let aEnd = run.base + aFit
                            var bRun: (base: vm_address_t, size: vm_address_t) = (base: aEnd, size: run.base + run.size - aEnd)
                            for h in holes where h.base > run.base && h.base < ceiling && min(h.base + h.size, ceiling) - h.base > bRun.size {
                                bRun = (base: h.base, size: min(h.base + h.size, ceiling) - h.base)
                            }
                            guard bRun.base >= winEnd else { continue }
                            let bFit = poolRunSize(available: bRun.size, wanted: vm_address_t(poolSize) - aFit, pageFit: pageFit)
                            if bFit >= 64 << 20 && aFit + bFit >= singleFit + (64 << 20) && aFit + bFit > best {
                                best = aFit + bFit
                                pairA = (base: run.base, size: aFit)
                                bestB = (base: bRun.base, size: bFit)
                                pairARunEnd = run.base + run.size
                                pairBelow = true
                            }
                        }
                        if pairBelow, let ap = abovePair {
                            LogStore.shared.log(String(format: "[pool-pair-below] pool-pair-below-wins: the pair below (%luMB) beats "
                                + "the pair above the window (A=0x%lx+%luMB, %luMB in all)",
                                Int(best >> 20), Int(ap.base), Int(ap.size >> 20), Int(ap.total >> 20)), level: .success)
                        } else if pairBelowWins, let ap = abovePair {
                            LogStore.shared.log(String(format: "[pool-pair-below] pool-pair-below-wins: no pair below beats the pair above "
                                + "the window (%luMB, A=0x%lx); it stays", Int(ap.total >> 20), Int(ap.base)))
                        }
                        if pairBelow {
                            LogStore.shared.log(String(format: "[pool-pair-below] A=0x%lx+%luMB below the window, B=0x%lx+%luMB above it, "
                                + "total=%luMB (single best was %luMB at 0x%lx; pool-pair-below = 0 turns this off)",
                                Int(pairA!.base), Int(pairA!.size >> 20), Int(bestB.base), Int(bestB.size >> 20),
                                Int(best >> 20), Int(singleFit >> 20), Int(s.base)), level: .success)
                        }
                    }
                    if let pa = pairA {
                        pairSingle = Int(singleFit)
                        poolSize = Int(pa.size)
                        if !pairBelow { LogStore.shared.log(String(format: "[pool-split] ml1036 pair above the window: A=0x%lx+%luMB B=0x%lx+%luMB "
                            + "total=%luMB (single best was %luMB at 0x%lx, %@; "
                            + "pool-pair = 0 turns this off)",
                            Int(pa.base), Int(pa.size >> 20), Int(bestB.base), Int(bestB.size >> 20), Int(best >> 20),
                            Int(singleFit >> 20), Int(s.base),
                            s.base + s.size <= exeWinBase ? "below the window, where the pool cannot split"
                                                          : "above the window, with a run below it the split could not reach"),
                            level: .success) }
                        if best < 500 << 20 {
                            LogStore.shared.log("⚠️ SMALL JIT POOL (\(best >> 20)MB) on this launch: expect ~1 s freezes in heavy games. "
                                + "Quit and relaunch the app for a smooth session.", level: .error)
                        }
                        // The debugger allocates first-fit: plug every lower run that could
                        // hold region A (as takeSecondRegion does for B); released after the request.
                        for h in freeRuns(0x100000000, pa.base, minSize: pa.size) {
                            var a = h.base
                            if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                                if a == h.base {
                                    plugs.append((a, vm_size_t(h.size)))
                                    LogStore.shared.log(String(format: "[pool-split] ml1036 pair: plugged lower run 0x%lx+%luMB so first-fit lands at 0x%lx",
                                                               Int(h.base), Int(h.size >> 20), Int(pa.base)))
                                } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                            }
                        }
                    }
                }
            }
            if pairA == nil && wantsLow && windowHeld {
                let aboveLargest = holes.filter { $0.base >= exeWinBase + exeWinSize }.map { $0.size }.max() ?? 0
                let aboveFit = Int(poolRunSize(available: aboveLargest, wanted: vm_address_t(poolSize), pageFit: pageFit))
                if aboveFit < 256 << 20 {
                    if releaseEarlyRegion(MADEIRA_EARLY_REGION_C, reason: "no >=256MB run above the window; releasing C for below-window fallback") {
                        holes = scanPoolHoles()
                        largest = holes.map { $0.size }.max() ?? 0
                        let descAfterC = holes.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
                        LogStore.shared.log("ml1036: re-censused holes after releasing early C: " + (descAfterC.isEmpty ? "NONE" : descAfterC))
                    }
                }
            }
            if pairA == nil && largest < vm_address_t(poolSize) {
                let fitAvail = largest > (264 << 20) + pageFitHeadroom ? largest - pageFitHeadroom : largest
                let fit = Int(poolRunSize(available: fitAvail, wanted: vm_address_t(poolSize), pageFit: pageFit))
                if fit >= 256 << 20 {
                    LogStore.shared.log("ml1036: no hole fits a \(poolSize >> 20)MB pool — SHRINKING to \(fit >> 20)MB "
                        + "(the alternative is a pool in the guest window or on top of 0x140000000, "
                        + "both of which are fatal)", level: .error)
                    poolSize = fit
                    // ml1135: ~400MB of the pool is PE image copies, so below ~500MB FEX's
                    // code cache is starved and rolls over every few seconds in game
                    // (ph-rdr90: 432MB pool, 52 rollovers, a ~1 s freeze each).
                    if fit < 500 << 20 {
                        LogStore.shared.log("⚠️ SMALL JIT POOL (\(fit >> 20)MB) on this launch: expect ~1 s freezes in heavy games. "
                            + "Quit and relaunch the app for a smooth session.", level: .error)
                    }
                } else {
                    LogStore.shared.log("ml1036: largest hole is only \(largest >> 20)MB — cannot place a usable pool",
                                        level: .error)
                }
            }
            // ml1040: the debugger allocates first-fit. If a LOWER hole also fits
            // the final pool size it would win and strand the pool below the
            // window again, so plug those for the duration of the request.
            // ml1097: a hole that CONTAINS or ADJOINS the released placeholder is the
            // pool's own landing site, never a "lower hole" -- when the window was not
            // held, the placeholder's run merged with the free space below it and
            // the old test plugged the only hole that fit (every launch of ml1095
            // ended in the guest window). Plug only holes ending below the placeholder.
            // Plug only when a hole at or above the placeholder can take the pool.
            // On an iPhone 17 Pro Max the placeholder got 559MB, the pool was shrunk
            // to the 610MB hole BELOW the window, and that hole was then plugged as
            // a "lower hole" -- so nothing could hold 608MB, all three placements
            // fell into the guest window and the app killed itself. The hole below
            // ends under 0x140000000, so a pool there is safe; steering only helps
            // if the target fits.
            func plugLowerHoles(below ceilingAddr: vm_address_t) {
                for h in holes where h.base + h.size <= ceilingAddr && h.size >= vm_address_t(poolSize) {
                    var a = h.base
                    if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* FIXED */) == KERN_SUCCESS && a == h.base {
                        plugs.append((a, vm_size_t(h.size)))
                        LogStore.shared.log(String(format: "ml1040: plugged lower hole 0x%lx+%luMB so first-fit lands above the window",
                                                   Int(h.base), Int(h.size >> 20)))
                    } else if a != h.base { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                }
            }
            let aboveFits = holes.contains { $0.base + $0.size > earlyPoolBase && $0.size >= vm_address_t(poolSize) }
            if pairA == nil && earlyPoolBase != 0 && windowHeld && !aboveFits {
                LogStore.shared.log("ml1040: no hole above the window fits \(poolSize >> 20)MB — not plugging, the pool takes the hole below it")
            }
            if pairA == nil && earlyPoolBase != 0 && windowHeld && aboveFits {
                plugLowerHoles(below: earlyPoolBase)
            }
            if pairA == nil && earlyPoolBase == 0 && windowHeld && wantsLow {
                if holes.contains(where: { $0.base >= exeWinBase + exeWinSize && $0.size >= vm_address_t(poolSize) }) {
                    plugLowerHoles(below: exeWinBase)
                }
            }
        }

        // Ordinary steering plugs can be dropped and rebuilt on retries.
        // Keep these reservations separate through all A/B/C attempts.
        var windowPlugs: [(vm_address_t, vm_size_t)] = []
        defer {
            for (base, size) in windowPlugs { vm_deallocate(mach_task_self_, base, size) }
        }
        if windowGuard {
            for run in freeRuns(window.lowerBound, window.upperBound, minSize: 0x4000) {
                var addr = run.base
                guard vm_allocate(mach_task_self_, &addr, run.size, 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS else { continue }
                guard addr == run.base else {
                    vm_deallocate(mach_task_self_, addr, run.size)
                    continue
                }
                windowPlugs.append((addr, run.size))
                LogStore.shared.log(String(format: "[pool-window-guard] plugged 0x%lx+%luKB", addr, run.size >> 10))
            }
        }
        var rxPtrOpt: UnsafeMutableRawPointer? = nil
        var requestUnanswered = false
        for attempt in 0..<3 {
            guard let p = jit26_prepare_region(nil, poolSize), p != UnsafeMutableRawPointer(bitPattern: 0) else {
                LogStore.shared.log("Debugger failed to allocate RX memory (attempt \(attempt))", level: .error)
                requestUnanswered = true
                break
            }
            let a = Int(bitPattern: p)
            let inGuestWindow = a + poolSize > guestLo && a < guestHi
            // ml1034: a pool covering 0x140000000 displaces a non-relocatable
            // main image, which is fatal later and unrecoverable.
            let hitsExeWindow = overlapsExeWindow(vm_address_t(a), vm_address_t(poolSize))
            if a >= goodLow && !inGuestWindow && !hitsExeWindow {
                rxPtrOpt = p
                break
            }
            LogStore.shared.log(String(format: "BAD POOL placement 0x%lx (%@) — re-rolling (attempt %d)",
                                       a,
                                       a < goodLow ? "mode A low"
                                         : (hitsExeWindow ? "swallows the 0x140000000 executable window"
                                                          : "guest 64G window"),
                                       attempt), level: .error)
            let dkr = vm_deallocate(mach_task_self_, vm_address_t(a), vm_size_t(poolSize))
            LogStore.shared.log(dkr == KERN_SUCCESS
                ? "  bad region freed"
                : "  bad region kept as pin (vm_deallocate kr=\(dkr))")
            if inGuestWindow && attempt < 2 {
                for (pa, psz) in plugs { vm_deallocate(mach_task_self_, pa, psz) }
                plugs.removeAll()
                var liveRuns = freeRuns(exeWinBase + exeWinSize, 0x180000000, minSize: 128 << 20)
                if liveRuns.isEmpty {
                    liveRuns = freeRuns(vm_address_t(goodLow), exeWinBase, minSize: 128 << 20)
                }
                if let liveBest = liveRuns.max(by: { $0.size < $1.size }) {
                    let retryMargin = vm_address_t((attempt + 1) * 8) << 20
                    let retryAvail = liveBest.size > (128 << 20) + retryMargin ? liveBest.size - retryMargin : liveBest.size
                    let retrySize = Int(poolRunSize(available: retryAvail, wanted: vm_address_t(min(poolSize, Int(retryAvail))), pageFit: pageFit))
                    if retrySize >= 128 << 20 {
                        LogStore.shared.log(String(format: "ml1036: retry %d re-censused live run 0x%lx+%luMB — resizing pool request %luMB -> %luMB",
                                                   attempt + 1, Int(liveBest.base), Int(liveBest.size >> 20), poolSize >> 20, retrySize >> 20))
                        poolSize = retrySize
                        if pairA != nil {
                            if liveBest.base >= exeWinBase + exeWinSize {
                                pairA = (base: liveBest.base, size: vm_address_t(retrySize))
                                pairARunEnd = liveBest.base + liveBest.size
                                pairSingle = min(pairSingle, retrySize)
                            } else {
                                pairA = nil
                                pairARunEnd = 0
                            }
                        }
                        for h in freeRuns(0x100000000, liveBest.base, minSize: vm_address_t(retrySize)) {
                            var pa = h.base
                            if vm_allocate(mach_task_self_, &pa, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                                if pa == h.base { plugs.append((pa, vm_size_t(h.size))) }
                                else { vm_deallocate(mach_task_self_, pa, vm_size_t(h.size)) }
                            }
                        }
                    }
                }
            }
        }
        // ml1040: the plugs existed only to steer first-fit; give the VA back.
        for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
        // madeira-bcd pool-pair: region A must sit at the run chosen by the census and
        // region B must be taken now. Otherwise fall back to the single-region pool the
        // census would have made (pairSingle), as if pool-pair were off.
        poolMid = nil   // pool-mid: set only by takeSecondRegion (here for pool-pair, or below)
        var pairSecond: (base: vm_address_t, size: vm_address_t)? = nil
        if var pa = pairA, let p = rxPtrOpt {
            let got = vm_address_t(bitPattern: p)
            if got > pa.base && got + vm_address_t(poolSize) <= pairARunEnd {
                pa.base = got
            }
            if got == pa.base {
                pairSecond = takeSecondRegion(above: got + vm_address_t(poolSize), want: requestedPoolSize - poolSize, pageFit: pageFit,
                                              exeWindow: (exeWinBase, exeWinSize), gapMayHoldWindow: pairBelow)
            }
            if let second = pairSecond {
                let midNote = poolMid.map { String(format: ", region M 0x%lx+%luMB (pool-mid)", Int($0.base), Int($0.size >> 20)) } ?? ""
                LogStore.shared.log(String(format: "[pool-split] ml1036 pair placed: region A 0x%lx+%luMB, region B 0x%lx+%luMB%@, "
                    + "%luMB in all (the single-region pool would have been %luMB)",
                    Int(got), poolSize >> 20, Int(second.base), Int(second.size >> 20), midNote,
                    (poolSize + Int(second.size) + Int(poolMid?.size ?? 0)) >> 20, pairSingle >> 20), level: .success)
            } else {
                let why: String = got == pa.base
                    ? "region B was not taken"
                    : String(format: "region A landed at 0x%lx, not 0x%lx", Int(got), Int(pa.base))
                LogStore.shared.log("[pool-split] ml1036 pair FAILED: \(why) — falling back to the single-region "
                    + "\(pairSingle >> 20)MB pool", level: .error)
                if pairSingle > poolSize {
                    // A region that missed A's run may sit in the hole the single pool
                    // needs: give it back first. Region A at its run stays held until the
                    // replacement is good (it cannot be in the way: it is above the window).
                    if got != pa.base || pairBelow {
                        let dkr = vm_deallocate(mach_task_self_, got, vm_size_t(poolSize))
                        LogStore.shared.log("[pool-split] ml1036 pair: region released (kr=\(dkr))")
                        rxPtrOpt = nil
                    }
                    if wantsLow && windowHeld && freeRuns(exeWinBase + exeWinSize, 0x180000000, minSize: vm_address_t(pairSingle)).isEmpty {
                        _ = releaseEarlyRegion(MADEIRA_EARLY_REGION_C, reason: "pool-pair fallback needs below-window space")
                    }
                    var replaced = false
                    if let q = jit26_prepare_region(nil, pairSingle), q != UnsafeMutableRawPointer(bitPattern: 0) {
                        let qa = Int(bitPattern: q)
                        let qGuest = qa + pairSingle > guestLo && qa < guestHi
                        if qa >= goodLow && !qGuest && !overlapsExeWindow(vm_address_t(qa), vm_address_t(pairSingle)) {
                            if let old = rxPtrOpt { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: old), vm_size_t(poolSize)) }
                            rxPtrOpt = q
                            poolSize = pairSingle
                            replaced = true
                        } else {
                            let dkr = vm_deallocate(mach_task_self_, vm_address_t(qa), vm_size_t(pairSingle))
                            LogStore.shared.log(String(format: "BAD POOL placement 0x%lx for the %luMB fallback — released (kr=%d)",
                                                       qa, pairSingle >> 20, dkr), level: .error)
                        }
                    } else {
                        LogStore.shared.log("Debugger failed to allocate RX memory (pool-pair fallback, \(pairSingle >> 20)MB)", level: .error)
                    }
                    if replaced {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback: the pool is \(poolSize >> 20)MB in one region, "
                            + "as without pool-pair")
                    } else if rxPtrOpt != nil {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback failed: keeping region A alone (\(poolSize >> 20)MB)",
                                            level: .error)
                    } else {
                        LogStore.shared.log("[pool-split] ml1036 pair fallback failed: no pool region", level: .error)
                    }
                }
            }
        }
        guard let rxPtr = rxPtrOpt else {
            if requestUnanswered && !debuggerAttached {
                // Nothing answered the BRK: there is no pool and no placement to
                // re-roll, so the app stays up and says what to do.
                poolFailure = noDebuggerMessage
                LogStore.shared.log("[jit-debugger] the pool request was not answered: no debugger is attached. "
                    + "Enable JIT with Madeira's Enable JIT button, so that StikDebug attaches with Madeira's "
                    + "script and stays attached until the game starts.", level: .error)
                return nil
            }
            poolFailure = requestUnanswered
                ? "The debugger could not allocate the JIT memory. Restart Madeira, enable JIT and try again."
                : "The JIT memory landed at an address Madeira cannot use. Restart Madeira, enable JIT and try again."
            LogStore.shared.log("BAD POOL: no valid placement after retries. Killing in 10s — please relaunch.", level: .error)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 10) {
                LogStore.shared.log("BAD POOL — exiting now. Relaunch the app.", level: .error)
                exit(0)
            }
            return nil
        }
        let rxAddr = Int(bitPattern: rxPtr)
        LogStore.shared.log("RX pool at \(String(format: "%p", rxAddr))")

        // Create RW mapping via vm_remap
        var rwAddr: vm_address_t = 0
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0

        // task #35: place the RW alias BELOW the 64GB carveout floor.
        // With VM_FLAGS_ANYWHERE the kernel picks the first free address above
        // the GPU carveout [64G,448G) — which is 0x7000000000 exactly. That is
        // the base of a 16GB jumbo slot, so this 896MB data-only mapping was
        // sterilizing a whole slot that CEF's PartitionAlloc needs. The top
        // window [448G,512G) holds only four such slots and CEF wants at least
        // four pools, so we cannot afford to spend one on ourselves.
        // Data-only (never executed — exec always goes through the RX alias),
        // so placement is unconstrained; fall back to ANYWHERE if all candidates
        // are taken, which restores the previous behaviour exactly.
        // ml91: six hand-picked candidates (8/12/16/24/32/48G) ALL failed —
        // sub-64G is far more crowded than assumed. Sweep the whole region on a
        // 1GB stride instead of guessing. Each failed vm_remap(FIXED) is cheap,
        // so ~58 probes at startup costs nothing and finds any real hole.
        // ml92 measured the real map: there is NO sub-64G space at all. The only
        // "free" region down there (0..0x102454000) is __PAGEZERO, and 4G-64G is
        // fully reserved (malloc xzone) — 58 probes on a 1GB stride found nothing.
        // Usable VA is exactly one ~63GB window, 0x7038000000..0x7fffdf0000.
        //
        // That window holds four 16GB-aligned slots (448/464/480/496G) and CEF's
        // PartitionAlloc wants one pool per slot. Landing here at 0x7000000000
        // spends the 448G slot on an 896MB mapping. Slot 496G is ALREADY ruined
        // by Wine furniture (PE images at ~0x7e874c0000 = 505.8G), so parking at
        // the very top costs nothing that isn't already lost and hands 448G back
        // to PartitionAlloc intact.
        // ml91/ml92/ml93: relocating this alias was tried and REVERTED. The map
        // says usable VA is a single ~63GB window (0x7038000000..0x7fffdf0000);
        // sub-64G is __PAGEZERO plus a fully-reserved 4G-64G band, so 58 probes
        // on a 1GB stride found nothing (ml92). Parking at the top of space
        // instead (0x7fc8000000) DID place, but Wine allocates its furniture
        // top-down — the TEB landed 1.25MB below us at 0x7fc7ec0000, pool copies
        // came out zero-filled, and libarm64ecfex died on 8 exec faults before
        // CEF was even reached (ml93). There is nowhere to put an 896MB mapping
        // that does not cost either a 16GB PartitionAlloc slot or Wine's own
        // furniture. The kernel pick (0x7000000000, base of the window) is the
        // least harmful: it spends the 448G slot but leaves the top — where Wine
        // clusters — alone.
        // ml96 census: CEF needs THREE 16GB pools (48GB), not the 144GB a naive
        // sum suggested — #3/#4/#5 are one pool re-rolling its hint, and the two
        // 32GB requests are that same pool over-reserving for 16GB ALIGNMENT.
        // 48GB fits in the 63GB window, so the third pool fails only because no
        // 16GB-ALIGNED slot is left: 464G and 480G are taken, 496G is broken by
        // Wine furniture, and 448G is spent on this 896MB alias.
        //
        // Freeing 448G should let pool 3 land. ml93 tried that and failed by
        // parking at 0x7fc8000000 — the extreme top, exactly where Wine
        // allocates its furniture top-down (the TEB landed 1.25MB below us and
        // pool copies came back zeroed). The map says 0x7c00000000..0x7e874c0000
        // is free, so take the BOTTOM of the already-broken 496G slot instead
        // and leave the top for Wine.
        // DO NOT relocate this alias without new evidence. Three placements were
        // measured against the default kernel pick (0x7000000000, which the
        // kernel picks because it is the first free address above the GPU
        // carveout):
        //   0x7000000000 (default)  ml94=8, ml96=1  exec faults, reaches libcef
        //   0x7fc8000000 (top)      ml93=8          exec faults, dies before CEF
        //   0x7c00000000 (496G)     ml97=16, ml98=16 exec faults, dies before CEF
        // Same fault class in every case (pool page loses content/exec, on a
        // recycled range) — relocation makes an EXISTING intermittent bug worse
        // rather than introducing a new one. Two mechanisms were proposed and
        // BOTH disproven: Wine furniture collision (ml93) and the reclaim-recover
        // band claiming the alias (ml97; the band exclusion landed in
        // signal_arm64_ios.c and did NOT change the count). Whatever couples the
        // alias base to pool stability is still unidentified.
        //
        // Cost of staying here: the alias occupies the base of the 448G slot, so
        // PartitionAlloc gets only two of the three 16GB-aligned pools it needs
        // (see the ml96 [jumbo#N] census). Freeing that slot is worth doing —
        // but by moving WINE's furniture out of 496G, not by moving this.
        // ml977: RESERVE the x64 executable window, then let the kernel place RW.
        //
        // Every x64 Windows executable defaults to ImageBase 0x140000000, and an
        // image with no relocation directory MUST have it. RDR2.exe is exactly
        // that (ImageBase 0x140000000, BASERELOC rva=0 size=0, DYNAMIC_BASE
        // clear). In rdr40/rdr41 the kernel placed this RW alias adjacent to the
        // RX pool -- RX=0x119eb0000, RW=RX+512MB -- so the alias covered
        // 0x140000000, the loader's no-clobber fixed map failed, the exe was
        // placed elsewhere WITHOUT relocations, and its TLS AddressOfCallBacks
        // stayed 0x1432ba978: an address inside this alias. call_tls_callbacks
        // then read its callback list out of pool backing memory.
        //
        // ml976 tried a list of FIXED candidates (0x150000000 upward) and every
        // one returned KERN_NO_SPACE (=3): those ranges are occupied, so a
        // non-overwriting remap correctly refused. ml976 then returned nil,
        // which aborted pool allocation and stopped Wine from starting at all --
        // "JIT pool allocation FAILED". A placement experiment must never brick
        // the launch; that was the bug, not the refusal.
        //
        // So invert it: RESERVE [0x140000000, +256MB) up front, then ask for RW
        // with VM_FLAGS_ANYWHERE exactly as before. The kernel cannot choose a
        // range that overlaps a mapping we already hold, so adjacency is ruled
        // out without naming any address ourselves, and the reservation also
        // stops unrelated allocations and earlier relocatable images from taking
        // the window first. rwAddr is seeded with 0x150000000 as a floor hint so
        // the search starts just above the window rather than jumping far away
        // (a large alias offset is legal -- FEX derives DualMap::WriteOffset from
        // the real RW-RX distance -- but a near placement stays closest to the
        // measured-good configuration).
        //
        // Failure is never fatal here: if the window cannot be reserved we log it
        // and continue with the kernel's choice, which is the pre-ml976 behaviour.
        // MADEIRA_NO_EXE_WINDOW=1 skips the reservation entirely.
        // ml1034: the reservation and the RX overlap rejection both happen before
        // the pool is allocated now (see above). This is a post-hoc assertion: if
        // it fires, the debugger handed back a range covering a window we held,
        // which should be impossible.
        let rxAddrV = vm_address_t(bitPattern: rxPtr)
        if overlapsExeWindow(rxAddrV, vm_address_t(poolSize)) {
            LogStore.shared.log("ml1034: RX pool STILL overlaps the executable window despite reserving "
                + "it first (windowHeld=\(windowHeld)) — a non-relocatable main image will be displaced",
                level: .error)
        }

        // madeira-bcd POOL-LOW: `pool-low = 1` in the game's own file or in madeira.cfg.
        // Off by default; nothing below runs without it.
        //
        // Every GTA V log has a 416-476MB free run BELOW the executable window (the
        // ml1036 census above), while the pool above it ran its head dry (build 374,
        // 2026-10-04 09:25: 557 of 560MB below the hole, 112MB of the pool spent on
        // FEX code buffers). That run cannot join the pool's span -- the window would
        // then lie inside [RX, RX+size), which ntdll and FEX treat as pool memory --
        // so it becomes a third debugger region, region C, outside the span, with its
        // RW alias at the pool's RX->RW distance (one reservation for C and the pool,
        // mapLowAlias). ntdll carves FEX's code buffers from C first
        // (WINE_IOS_JIT_TAIL_REGION) and the whole pool span is left to the PE image
        // copies. `pool-low-margin` MB (128 by default) of the run stay free for the
        // children's relocatable main exes. Costs C's size in footprint, like region B.
        poolLow = nil
        let lowValue = (configurationValue("pool-low") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var lowRegion: (base: vm_address_t, size: vm_address_t)? = nil
        if ["1", "on", "true", "yes"].contains(lowValue) {
            lowRegion = takeLowRegion(poolRx: rxAddrV, exeWindow: (exeWinBase, exeWinSize), pageFit: pageFit)
        }
        // Region C is taken and its alias failed: give it back, the pool works as without it.
        func dropLowRegion(_ why: String) {
            guard let low = lowRegion else { return }
            let dkr = vm_deallocate(mach_task_self_, low.base, vm_size_t(low.size))
            LogStore.shared.log("[pool-low] \(why) -- region C released (kr=\(dkr)); code buffers stay in the pool",
                                level: .error)
            lowRegion = nil
        }
        // The pool and C are mapped: say so and keep C for ContentView.
        func lowReady(_ rwBase: vm_address_t, _ low: (base: vm_address_t, size: vm_address_t), _ rw: vm_address_t) {
            let exemptC = jit_make_region_no_footprint(UnsafeMutableRawPointer(bitPattern: rwBase)!, Int(low.size),
                                                       "pool-RW-alias-low")
            LogStore.shared.log(String(format: "[pool-low] region C RX [0x%lx,0x%lx) %luMB, RW [0x%lx,0x%lx) at the pool's "
                + "distance 0x%lx (one RW reservation from 0x%lx); FEX code buffers come from C first, the pool span is "
                + "left to the image copies (no-footprint %@)",
                Int(low.base), Int(low.base + low.size), Int(low.size >> 20), Int(rwBase), Int(rwBase + low.size),
                Int(rw) - Int(rxAddrV), Int(rwBase), exemptC ? "applied" : "REFUSED"),
                level: exemptC ? .success : .error)
            StikJITHelper.poolLow = (rx: Int(low.base), size: Int(low.size))
        }

        // madeira-bcd SPLIT POOL: `pool-split = 1` in the game's own file or in
        // madeira.cfg. Off by default; nothing below runs without it.
        //
        // Executable memory can only come from the debugger and can only live in
        // the low band under the dyld shared region (0x180000000): everything from
        // there to 0x7000000000 is the shared region, the kernel's reserved range
        // and the GPU carveout, and [0x7000000000, 0x8000000000) is the guest
        // window. Above the 128MB executable window that band holds
        // [0x148000000, 0x180000000) = 896MB, but iOS puts the main thread's stack
        // in it, so the largest run is 560-631MB (2026-10-02: GTA V Enhanced
        // 624/608/592MB, God of War 560MB) and the census above shrinks the pool
        // to it. GTA's Social Club then cannot get the 240MB copy of libcef.dll.
        // The run above the stack (258-325MB in the same logs) is taken here as a
        // second debugger region and both are aliased as ONE pool span with one
        // RX->RW distance, so ntdll and FEX keep a single [RX, RX+size) range;
        // WINE_IOS_JIT_HOLE tells ntdll never to hand out the part in between.
        // Costs the second region's size in footprint (debugger-blessed pages are
        // dirty from birth) -- the total stays within the requested pool size.
        // (splitValue is read before the hole census, which uses it for pool-pair.)
        poolHole = nil
        poolHole2 = nil
        if ["1", "on", "true", "yes"].contains(splitValue) {
            if poolSize >= requestedPoolSize {
                LogStore.shared.log("[pool-split] the pool got its full \(poolSize >> 20)MB in one region — no split needed")
            } else if let second = pairSecond ?? takeSecondRegion(above: rxAddrV + vm_address_t(poolSize), want: requestedPoolSize - poolSize, pageFit: pageFit,
                                                                  exeWindow: (exeWinBase, exeWinSize)) {
                if pageFit {
                    LogStore.shared.log("[pool-split] page-fit A=\(poolSize >> 10)KB B=\(second.size >> 10)KB usable=\((vm_address_t(poolSize) + second.size + (poolMid?.size ?? 0)) >> 10)KB budget=\(requestedPoolSize >> 10)KB; native mappings retained")
                }
                // madeira-bcd pool-low: C, A (pool-mid: M) and B in one RW reservation (C first)
                if let low = lowRegion {
                    var lowRegions: [(rx: vm_address_t, size: vm_address_t)] = [(rx: low.base, size: low.size),
                                                                                (rx: rxAddrV, size: vm_address_t(poolSize))]
                    if let mid = poolMid { lowRegions.append((rx: mid.base, size: mid.size)) }
                    lowRegions.append((rx: second.base, size: second.size))
                    if let rwLow = mapLowAlias(lowRegions) {
                        let span = Int(second.base + second.size - rxAddrV)
                        let holeEnd = Int(second.base - rxAddrV)
                        let rw = rwLow + (rxAddrV - low.base)
                        let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                        LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + span))) "
                            + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + span))) "
                            + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                            level: .success)
                        let exemptA = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                        let exemptB = jit_make_region_no_footprint(rwPtr + holeEnd, Int(second.size), "pool-RW-alias-2")
                        let exemptM = poolMid.map { jit_make_region_no_footprint(rwPtr + Int($0.base - rxAddrV), Int($0.size), "pool-RW-alias-mid") } ?? true
                        LogStore.shared.log("[no-footprint] pool applied=\(exemptA && exemptB && exemptM)", level: exemptA && exemptB && exemptM ? .success : .error)
                        splitHoles(aSize: poolSize, bOff: holeEnd, rxBase: rxAddrV)
                        if poolMid == nil {
                        LogStore.shared.log(String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB + [0x%lx,0x%lx) %luMB as one "
                            + "%luMB span; pool offsets [0x%lx,0x%lx) (%luMB, the main thread's stack) are never handed out",
                            Int(rxAddrV), Int(rxAddrV) + poolSize, poolSize >> 20,
                            Int(second.base), Int(second.base + second.size), Int(second.size >> 20),
                            (poolSize + Int(second.size)) >> 20, poolSize, holeEnd, (holeEnd - poolSize) >> 20),
                            level: .success)
                        } else {
                            LogStore.shared.log(midLayoutText(rxA: rxAddrV, sizeA: poolSize, second: second), level: .success)
                        }
                        lowReady(rwLow, low, rw)
                        LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                        poolTaken = true
                        return (rx: rxPtr, rw: rwPtr, size: span)
                    }
                    dropLowRegion("no RW alias for the split pool with region C")
                }
                // pool-mid: A, M and B in one RW reservation; without M (or if that
                // mapping fails, M then given back) the two-region alias as before
                var rwSplit: vm_address_t? = nil
                if let mid = poolMid {
                    rwSplit = mapLowAlias([(rx: rxAddrV, size: vm_address_t(poolSize)), (rx: mid.base, size: mid.size),
                                           (rx: second.base, size: second.size)], tag: "[pool-mid]")
                    if rwSplit == nil {
                        let dkr = vm_deallocate(mach_task_self_, mid.base, vm_size_t(mid.size))
                        poolMid = nil
                        LogStore.shared.log("[pool-split] pool-mid: no RW alias for three regions — third region released (kr=\(dkr))",
                                            level: .error)
                    }
                }
                if rwSplit == nil {
                    rwSplit = mapSplitAlias(rxA: rxAddrV, sizeA: vm_address_t(poolSize), rxB: second.base, sizeB: second.size)
                }
                if let rw = rwSplit {
                    let span = Int(second.base + second.size - rxAddrV)
                    let holeEnd = Int(second.base - rxAddrV)
                    let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                    LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + span))) "
                        + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + span))) "
                        + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                        level: .success)
                    // one exemption request per region: they are separate VM objects
                    let exemptA = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                    let exemptB = jit_make_region_no_footprint(rwPtr + holeEnd, Int(second.size), "pool-RW-alias-2")
                    let exemptM = poolMid.map { jit_make_region_no_footprint(rwPtr + Int($0.base - rxAddrV), Int($0.size), "pool-RW-alias-mid") } ?? true
                    LogStore.shared.log("[no-footprint] pool applied=\(exemptA && exemptB && exemptM)", level: exemptA && exemptB && exemptM ? .success : .error)
                    splitHoles(aSize: poolSize, bOff: holeEnd, rxBase: rxAddrV)
                    if poolMid == nil {
                    LogStore.shared.log(String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB + [0x%lx,0x%lx) %luMB as one "
                        + "%luMB span; pool offsets [0x%lx,0x%lx) (%luMB, the main thread's stack) are never handed out",
                        Int(rxAddrV), Int(rxAddrV) + poolSize, poolSize >> 20,
                        Int(second.base), Int(second.base + second.size), Int(second.size >> 20),
                        (poolSize + Int(second.size)) >> 20, poolSize, holeEnd, (holeEnd - poolSize) >> 20),
                        level: .success)
                    } else {
                        LogStore.shared.log(midLayoutText(rxA: rxAddrV, sizeA: poolSize, second: second), level: .success)
                    }
                    LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                    poolTaken = true
                    return (rx: rxPtr, rw: rwPtr, size: span)
                }
                let dkr = vm_deallocate(mach_task_self_, second.base, vm_size_t(second.size))
                probeBBase = nil
                LogStore.shared.log("[pool-split] no RW alias for the split pool — second region released (kr=\(dkr)); "
                    + "the pool stays \(poolSize >> 20)MB in one region", level: .error)
                if let mid = poolMid {   // pool-mid: the third region goes with it
                    _ = vm_deallocate(mach_task_self_, mid.base, vm_size_t(mid.size))
                    poolMid = nil
                }
            }
        }

        // madeira-bcd pool-low: C and the one-region pool in one RW reservation (C first)
        if let low = lowRegion {
            if let rwLow = mapLowAlias([(rx: low.base, size: low.size), (rx: rxAddrV, size: vm_address_t(poolSize))]) {
                let rw = rwLow + (rxAddrV - low.base)
                let rwPtr = UnsafeMutableRawPointer(bitPattern: rw)!
                LogStore.shared.log("ml977: RX=[\(String(format: "%p", Int(rxAddrV))),\(String(format: "%p", Int(rxAddrV) + poolSize))) "
                    + "RW=[\(String(format: "%p", Int(rw))),\(String(format: "%p", Int(rw) + poolSize))) "
                    + "offset=0x\(String(Int(rw) - Int(rxAddrV), radix: 16)) windowHeld=\(windowHeld) rwOverlap=false",
                    level: .success)
                let exempt = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
                LogStore.shared.log("[no-footprint] pool applied=\(exempt)", level: exempt ? .success : .error)
                lowReady(rwLow, low, rw)
                LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
                poolTaken = true
                return (rx: rxPtr, rw: rwPtr, size: poolSize)
            }
            dropLowRegion("no RW alias for the pool with region C")
        }
        // ml1037: the hint used to be 0x150000000 ("just above the window"), and
        // the alias duly took the 500MB hole there -- the very hole the RX pool
        // now needs. The alias has no placement requirement of its own (FEX
        // derives WriteOffset from the real distance), so send it high, where it
        // lived in every run before ml977, and keep the scarce low gap for RX.
        rwAddr = rwAliasHint()   // 0x7000000000, or 0x7900000000 for Social Club layout 2
        // Layout 2 maps the alias FIXED: an ANYWHERE hint at 0x7900000000 is not
        // honoured (build 338, 2026-10-02 19:33: it landed at 0x7100000000).
        let rwFixed = rwAddr == scLayout2Alias
        var kr1 = vm_remap(
            mach_task_self_,
            &rwAddr,
            vm_size_t(poolSize),
            0,
            rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE,
            mach_task_self_,
            vm_address_t(bitPattern: rxPtr),
            0, // copy = false
            &curProt,
            &maxProt,
            VM_INHERIT_NONE
        )
        if rwFixed && kr1 != KERN_SUCCESS {
            rwAliasDrop(kr1)
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        } else if kr1 == KERN_SUCCESS && !rwAliasKeep(rwAddr) {
            vm_deallocate(mach_task_self_, rwAddr, vm_size_t(poolSize))
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        }

        // A process without the extended-virtual-addressing entitlement has a map
        // that ends at 0xfc0000000 (63 GB). The 0x7000000000 hint is past its end,
        // and an ANYWHERE search that starts past the end of the map does not
        // wrap: every alias failed with KERN_NO_SPACE although ~50 GB was free.
        // Upstream (ba3ab26) then retries once with no hint. The kernel's choice
        // is the LOWEST hole that fits: with a pool small enough for the hole
        // below the executable window, ml1040's plug there is released just
        // before this remap, so a hint-less alias would take [0x11e800000,..),
        // where Wine later maps sub-floor x64 images. So ask just above the RX
        // pool first (0x300000000 on the device's 2026-10-02 census), and only
        // then take the kernel's choice. On a 512 GB map the first request
        // (above: the high hint, or layout 2's fixed alias) succeeds as before.
        // Places the JIT pool's RW alias lower when the 0x7000000000 hint is past the end of the address map (63 GB maps): just above the RX pool, then where the kernel chooses; 0 fails at the hint as before.
        if kr1 != KERN_SUCCESS && dropShortMapWowHold(kr1) {
            rwAddr = 0x7000000000
            kr1 = vm_remap(mach_task_self_, &rwAddr, vm_size_t(poolSize), 0, VM_FLAGS_ANYWHERE,
                           mach_task_self_, vm_address_t(bitPattern: rxPtr), 0, &curProt, &maxProt, VM_INHERIT_NONE)
        }
        let aliasRetry = MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY")
        if kr1 == KERN_NO_SPACE && aliasRetry {
            for hint in [rxAddrV + vm_address_t(poolSize), 0] {
                rwAddr = hint
                kr1 = vm_remap(
                    mach_task_self_,
                    &rwAddr,
                    vm_size_t(poolSize),
                    0,
                    VM_FLAGS_ANYWHERE,
                    mach_task_self_,
                    vm_address_t(bitPattern: rxPtr),
                    0, // copy = false
                    &curProt,
                    &maxProt,
                    VM_INHERIT_NONE
                )
                LogStore.shared.log(String(format: "[rw-alias] high hint out of reach; %@ kr=%d RW=0x%lx",
                                           hint == 0 ? "kernel placement" : String(format: "above the RX pool (hint 0x%lx)", Int(hint)),
                                           kr1, Int(rwAddr)), level: kr1 == KERN_SUCCESS ? .info : .error)
                if kr1 != KERN_NO_SPACE { break }
            }
        }

        guard kr1 == KERN_SUCCESS else {
            LogStore.shared.log("vm_remap failed: \(kr1)", level: .error)
            poolFailure = "Madeira could not map its JIT memory (vm_remap error \(kr1)). Restart Madeira and try again; "
                + "if it keeps happening, send the diagnostic log."
            return nil
        }

        let rwOverlaps = overlapsExeWindow(rwAddr, vm_address_t(poolSize))
        LogStore.shared.log("ml977: RX=[\(String(format:"%p",Int(rxAddrV))),"
            + "\(String(format:"%p",Int(rxAddrV + vm_address_t(poolSize))))) "
            + "RW=[\(String(format:"%p",Int(rwAddr))),"
            + "\(String(format:"%p",Int(rwAddr + vm_address_t(poolSize))))) "
            + "offset=0x\(String(Int(rwAddr) - Int(rxAddrV), radix: 16)) "
            + "windowHeld=\(windowHeld) rwOverlap=\(rwOverlaps)",
            level: rwOverlaps ? .error : .success)

        // Set RW protection
        let kr2 = vm_protect(mach_task_self_, rwAddr, vm_size_t(poolSize), 0, VM_PROT_READ | VM_PROT_WRITE)
        guard kr2 == KERN_SUCCESS else {
            LogStore.shared.log("vm_protect(RW) failed: \(kr2)", level: .error)
            vm_deallocate(mach_task_self_, rwAddr, vm_size_t(poolSize))
            poolFailure = "Madeira could not make its JIT memory writable (vm_protect error \(kr2)). Restart Madeira and try again; "
                + "if it keeps happening, send the diagnostic log."
            return nil
        }

        let rwPtr = UnsafeMutableRawPointer(bitPattern: rwAddr)!
        LogStore.shared.log("RW mapping at \(String(format: "%p", Int(bitPattern: rwPtr)))")

        // ml358: the pool has NEVER been jetsam-exempt. jit_region_create()
        // applies NO_FOOTPRINT, but this path takes its RX pages from the
        // debugger and vm_remaps the RW alias, so every written pool page has
        // counted against phys_footprint in full — which is what killed ml357
        // ("Terminated due to memory issue" with 848MB of pool written). Apply
        // the ledger exemption to the shared object now that both aliases
        // exist; the helper logs footprint either side, so the next log says
        // whether the kernel honoured it. Non-fatal if refused.
        // ml360: the entry must be made over the RW ALIAS, not the RX view —
        // ml360's run showed mach_make_memory_entry_64(READ|WRITE) over the
        // debugger's RX pages fails with KERN_PROTECTION_FAILURE. Same vm
        // object either way; the RW alias actually permits the access.
        let exempt = jit_make_region_no_footprint(rwPtr, poolSize, "pool-RW-alias")
        // ml359: log the verdict through LogStore.log (which appends to the
        // file) — the ml358 run lost it because the jit_log callback only fed
        // the UI view. Detail (kr / footprint delta) is in the jit_log lines.
        LogStore.shared.log("[no-footprint] pool applied=\(exempt)", level: exempt ? .success : .error)

        LogStore.shared.log("JIT pool ready (debugger still attached).", level: .success)
        poolTaken = true

        return (rx: rxPtr, rw: rwPtr, size: poolSize)
    }

    /// Default requests retain the 16MB rounding. The page-fit opt-in never
    /// rounds a request up; A/B stay within their budget and C keeps its margin.
    private static func poolRunSize(available: vm_address_t, wanted: vm_address_t,
                                    pageFit: Bool) -> vm_address_t {
        let granule: vm_address_t = pageFit ? 0x4000 : 16 << 20
        let request: vm_address_t
        if pageFit {
            request = wanted & ~(granule - 1)
        } else {
            guard wanted <= vm_address_t.max - (granule - 1) else { return 0 }
            request = (wanted + granule - 1) & ~(granule - 1)
        }
        return min(available & ~(granule - 1), request)
    }

    private static func splitPolicy(contiguousOnly: Bool, setting: String?, automatic: Bool) -> (value: String, automatic: Bool) {
        if contiguousOnly { return ("0", false) }
        let explicit = (setting ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !explicit.isEmpty { return (explicit, false) }
        return (automatic ? "1" : "0", automatic)
    }

    private static func poolRanges(_ gap: Range<vm_address_t>, excluding window: Range<vm_address_t>?) -> [Range<vm_address_t>] {
        guard let window, window.overlaps(gap) else { return [gap] }
        var parts: [Range<vm_address_t>] = []
        if gap.lowerBound < window.lowerBound { parts.append(gap.lowerBound..<window.lowerBound) }
        if window.upperBound < gap.upperBound { parts.append(window.upperBound..<gap.upperBound) }
        return parts
    }

    /// madeira-bcd split pool: the free runs of at least `minSize` in [lo, hi).
    private static func freeRuns(_ lo: vm_address_t, _ hi: vm_address_t,
                                 minSize: vm_address_t) -> [(base: vm_address_t, size: vm_address_t)] {
        var runs: [(base: vm_address_t, size: vm_address_t)] = []
        var prevEnd = lo
        while prevEnd < hi {
            var addr = prevEnd
            var rsize: vm_size_t = 0
            var info = vm_region_basic_info_data_64_t()
            var cnt = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
            var obj: mach_port_t = 0
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(cnt)) {
                    vm_region_64(mach_task_self_, &addr, &rsize, VM_REGION_BASIC_INFO_64, $0, &cnt, &obj)
                }
            }
            if obj != 0 { mach_port_deallocate(mach_task_self_, obj) }
            let start = kr == KERN_SUCCESS ? min(addr, hi) : hi
            if start > prevEnd && start - prevEnd >= minSize { runs.append((prevEnd, start - prevEnd)) }
            if kr != KERN_SUCCESS || addr >= hi || rsize == 0 { break }
            prevEnd = max(prevEnd, addr + vm_address_t(rsize))
        }
        return runs
    }

    /// madeira-bcd split pool: the pool offsets ntdll never hands out, from region A's
    /// size and region B's offset. One hole [A's end, B); with pool-mid's region M the
    /// part below M becomes poolHole and the part above it poolHole2 (an empty part is
    /// no hole: then the other one is poolHole alone).
    private static func splitHoles(aSize: Int, bOff: Int, rxBase: vm_address_t) {
        poolHole2 = nil
        guard let mid = poolMid else {
            poolHole = bOff > aSize ? (off: aSize, end: bOff) : nil
            return
        }
        let mOff = Int(mid.base - rxBase)
        let mEnd = mOff + Int(mid.size)
        let below: (off: Int, end: Int)? = mOff > aSize ? (off: aSize, end: mOff) : nil
        let above: (off: Int, end: Int)? = bOff > mEnd ? (off: mEnd, end: bOff) : nil
        poolHole = below ?? above
        poolHole2 = below == nil ? nil : above
    }

    /// madeira-bcd pool-mid: the "[pool-split] JIT pool = ..." line for three regions.
    private static func midLayoutText(rxA: vm_address_t, sizeA: Int,
                                      second: (base: vm_address_t, size: vm_address_t)) -> String {
        var text = String(format: "[pool-split] JIT pool = RX [0x%lx,0x%lx) %luMB", Int(rxA), Int(rxA) + sizeA, sizeA >> 20)
        var total = sizeA + Int(second.size)
        if let mid = poolMid {
            text += String(format: " + [0x%lx,0x%lx) %luMB (pool-mid)", Int(mid.base), Int(mid.base + mid.size), Int(mid.size >> 20))
            total += Int(mid.size)
        }
        text += String(format: " + [0x%lx,0x%lx) %luMB as one %luMB span; pool offsets", Int(second.base),
                       Int(second.base + second.size), Int(second.size >> 20), total >> 20)
        if let h = poolHole {
            text += String(format: " [0x%lx,0x%lx) (%luMB, the mapping below the third region)", h.off, h.end, (h.end - h.off) >> 20)
        }
        if let h = poolHole2 {
            text += String(format: " and [0x%lx,0x%lx) (%luMB, the main thread's stack)", h.off, h.end, (h.end - h.off) >> 20)
        }
        return text + " are never handed out"
    }

    /// madeira-bcd split pool: the second debugger region. It is the largest free
    /// run between the first region and the dyld shared region (0x180000000), at
    /// most `want` (rounded up to 16MB by default, down to 16KB with page-fit)
    /// and at least 64MB. The debugger allocates
    /// first-fit, so every lower run that could take it is plugged for the request,
    /// as ml1040 does for the first region. The part between the two regions (the
    /// main thread's stack) gets PROT_NONE placeholders in its free gaps, so
    /// nothing else lands inside the pool's span. Returns nil, holding nothing,
    /// when no run qualifies or the region landed anywhere else.
    private static func takeSecondRegion(above aEnd: vm_address_t, want: Int, pageFit: Bool,
                                         exeWindow: (base: vm_address_t, size: vm_address_t), gapMayHoldWindow: Bool = false)
        -> (base: vm_address_t, size: vm_address_t)? {
        guard want > 0 else { return nil }
        let ceiling: vm_address_t = 0x180000000           // SHARED_REGION_BASE_ARM64
        // The fixed-base executable can occupy the gap only for the explicit below-window pair.
        let floor = gapMayHoldWindow ? max(aEnd, exeWindow.base + exeWindow.size) : aEnd
        let runs = freeRuns(floor, ceiling, minSize: 64 << 20)
        let desc = runs.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
        guard let best = runs.max(by: { $0.size < $1.size }) else {
            LogStore.shared.log("[pool-split] no free run of 64MB or more between the pool and 0x180000000 — the pool stays "
                + "one region", level: .error)
            return nil
        }
        let size = poolRunSize(available: best.size, wanted: vm_address_t(want), pageFit: pageFit)
        // The part between the regions must never hold the executable window:
        // the fixed-base main image would then sit inside the pool's span.
        let gapHitsWindow = floor < exeWindow.base + exeWindow.size && best.base > exeWindow.base
        guard size >= 64 << 20, !gapHitsWindow else {
            LogStore.shared.log("[pool-split] free runs above the pool: \(desc) — "
                + (gapHitsWindow ? "the gap would hold the executable window" : "none fits 64MB")
                + "; the pool stays one region", level: .error)
            return nil
        }
        func requestSecondRegion(below runBase: vm_address_t, size reqSize: vm_address_t) -> UnsafeMutableRawPointer? {
            var plugs: [(vm_address_t, vm_size_t)] = []
            for h in freeRuns(0x100000000, runBase, minSize: reqSize) {
                var a = h.base
                if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                    if a == h.base { plugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                }
            }
            let ptr = jit26_prepare_region(nil, Int(reqSize))
            for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
            return ptr
        }
        let got = requestSecondRegion(below: best.base, size: size)
        guard let p = got, p != UnsafeMutableRawPointer(bitPattern: 0) else {
            LogStore.shared.log("[pool-split] the debugger did not allocate the second region (\(size >> 20)MB) — the pool "
                + "stays one region", level: .error)
            return nil
        }
        let b = vm_address_t(bitPattern: p)
        func finishSecond(b: vm_address_t, size: vm_address_t) -> (base: vm_address_t, size: vm_address_t) {
            probeBBase = b
            // madeira-bcd pool-mid: the largest free run between the regions, when the
            // budget leaves 64MB for it, as a third debugger region M (see poolHole2).
            // Placed first-fit like B, every lower run that could take it plugged.
            poolMid = nil
            let midText = (configurationValue("pool-mid") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let midBudget = want - Int(size)
            if ["1", "on", "true", "yes"].contains(midText) && midBudget >= 64 << 20,
               let run = freeRuns(aEnd, b, minSize: 64 << 20).max(by: { $0.size < $1.size }) {
                let msize = poolRunSize(available: run.size, wanted: vm_address_t(midBudget), pageFit: pageFit)
                if msize >= 64 << 20 {
                    var mplugs: [(vm_address_t, vm_size_t)] = []
                    for h in freeRuns(0x100000000, run.base, minSize: msize) {
                        var a = h.base
                        if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                            if a == h.base { mplugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                        }
                    }
                    let mgot = jit26_prepare_region(nil, Int(msize))
                    for (a, sz) in mplugs { vm_deallocate(mach_task_self_, a, sz) }
                    if let mp = mgot, mp != UnsafeMutableRawPointer(bitPattern: 0) {
                        let m = vm_address_t(bitPattern: mp)
                        if m >= run.base && m + msize <= run.base + run.size {
                            poolMid = (base: m, size: msize)
                            LogStore.shared.log(String(format: "[pool-split] pool-mid: third debugger region 0x%lx+%luMB in the free run "
                                + "0x%lx+%luMB between the regions (pool-mid = 1)",
                                Int(m), Int(msize >> 20), Int(run.base), Int(run.size >> 20)), level: .success)
                        } else {
                            let dkr = vm_deallocate(mach_task_self_, m, vm_size_t(msize))
                            LogStore.shared.log(String(format: "[pool-split] pool-mid: the third region landed at 0x%lx, not in the run "
                                + "at 0x%lx — released (kr=%d)", Int(m), Int(run.base), dkr), level: .error)
                        }
                    } else {
                        LogStore.shared.log("[pool-split] pool-mid: the debugger did not allocate the third region (\(msize >> 20)MB)",
                                            level: .error)
                    }
                }
            }
            // PROT_NONE placeholders over the free gaps between the regions.
            var held = 0
            for g in freeRuns(aEnd, b, minSize: 0x4000) {
                var a = g.base
                if vm_allocate(mach_task_self_, &a, vm_size_t(g.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                    if a == g.base {
                        _ = vm_protect(mach_task_self_, a, vm_size_t(g.size), 1, VM_PROT_NONE)
                        held += Int(g.size)
                    } else { vm_deallocate(mach_task_self_, a, vm_size_t(g.size)) }
                }
            }
            LogStore.shared.log(String(format: "[pool-split] second debugger region 0x%lx+%luMB (free runs above the pool: %@); "
                + "between the regions: %luKB, %luKB of it free and now held PROT_NONE",
                Int(b), Int(size >> 20), desc, Int(b - aEnd) >> 10, held >> 10))
            return (b, size)
        }
        if b < floor || b + size > ceiling || (floor < exeWindow.base + exeWindow.size && b > exeWindow.base) {
            let dkr = vm_deallocate(mach_task_self_, b, vm_size_t(size))
            LogStore.shared.log(String(format: "[pool-split] the second region landed at 0x%lx, not in the run at 0x%lx — "
                + "released (kr=%d); retrying once with re-censused size", Int(b), Int(best.base), dkr), level: .error)
            if let retryBest = freeRuns(floor, ceiling, minSize: 64 << 20).max(by: { $0.size < $1.size }) {
                let retryAvail = retryBest.size > (68 << 20) ? retryBest.size - (4 << 20) : retryBest.size
                let retrySize = poolRunSize(available: retryAvail, wanted: vm_address_t(want), pageFit: pageFit)
                let retryGapHitsWindow = floor < exeWindow.base + exeWindow.size && retryBest.base > exeWindow.base
                if retrySize >= 64 << 20 && !retryGapHitsWindow,
                   let p2 = requestSecondRegion(below: retryBest.base, size: retrySize),
                   p2 != UnsafeMutableRawPointer(bitPattern: 0) {
                    let b2 = vm_address_t(bitPattern: p2)
                    if b2 >= floor && b2 + retrySize <= ceiling && !(floor < exeWindow.base + exeWindow.size && b2 > exeWindow.base) {
                        return finishSecond(b: b2, size: retrySize)
                    }
                    let dkr2 = vm_deallocate(mach_task_self_, b2, vm_size_t(retrySize))
                    LogStore.shared.log(String(format: "[pool-split] second region retry landed at 0x%lx — released (kr=%d)",
                                               Int(b2), dkr2), level: .error)
                }
            }
            return nil
        }
        return finishSecond(b: b, size: size)
    }

    /// madeira-bcd pool-low: region C, the third debugger region. It is a free run in
    /// [0x119000000, the executable window) less `pool-low-margin` MB (128 by default)
    /// left free at the run's bottom, where Wine maps the children's relocatable main
    /// exes (PlayGTAV.exe 0x122c20000, Launcher.exe 0x129340000, RockstarService.exe
    /// 0x12ac20000 in the GTA V logs), in 16MB steps by default or 16KB with page-fit,
    /// and at least 64MB; it takes the run's TOP, next to the window. A run with a
    /// free run of the margin's size below it keeps no margin of its own: the children
    /// load bottom-up and find that run first (build 437: 134 + 184 MB, Launcher.exe at
    /// the bottom of the 134 MB run; with the margin counted inside each run neither
    /// qualified, the code buffers went to the pool tail and the image copies ran out).
    /// Of the runs, the one that leaves the largest C is taken. The debugger allocates
    /// first-fit, so the margin and every lower run that could take C are plugged for
    /// the request, as takeSecondRegion does. Only when the pool lies above the
    /// window: C must never be inside the pool's span. Returns nil, holding nothing,
    /// when no run qualifies or the region landed anywhere else.
    private static func takeLowRegion(poolRx: vm_address_t,
                                      exeWindow: (base: vm_address_t, size: vm_address_t),
                                      pageFit: Bool)
        -> (base: vm_address_t, size: vm_address_t)? {
        let lowFloor: vm_address_t = 0x119000000            // the pool's own low bound (mode A, see above)
        let marginText = (configurationValue("pool-low-margin") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let marginMB = max(0, min(Int(marginText) ?? 128, 4096))
        let margin = vm_address_t(marginMB) << 20
        guard releaseEarlyRegion(MADEIRA_EARLY_REGION_C, reason: "C allocation begins; recheck loading margin") else {
            LogStore.shared.log("[pool-low] early C hold could not be released; keeping it protected and using the main pool", level: .error)
            return nil
        }
        guard poolRx >= exeWindow.base + exeWindow.size else {
            LogStore.shared.log(String(format: "[pool-low] the pool starts at 0x%lx, not above the executable window -- "
                + "no region C (the free run below the window is the pool's own)", Int(poolRx)), level: .error)
            return nil
        }
        let runs = freeRuns(lowFloor, exeWindow.base, minSize: 64 << 20)
        let desc = runs.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
        // The margin a run keeps at its bottom: none when a lower run alone holds it.
        let ownMargin = { (r: (base: vm_address_t, size: vm_address_t)) -> vm_address_t in
            runs.contains(where: { $0.base < r.base && $0.size >= margin }) ? 0 : margin
        }
        let fits = runs.map { r -> (run: (base: vm_address_t, size: vm_address_t), keep: vm_address_t, size: vm_address_t) in
            let keep = ownMargin(r)
            let available = r.size > keep ? r.size - keep : 0
            return (r, keep, poolRunSize(available: available, wanted: available, pageFit: pageFit))
        }
        let pick = fits.max(by: { $0.size < $1.size })
        let best = pick?.run
        let size = pick?.size ?? 0
        guard let best = best, size >= 64 << 20 else {
            LogStore.shared.log("[pool-low] free runs below the window: \(desc.isEmpty ? "none of 64MB" : desc) -- none "
                + "leaves 64MB after the \(marginMB)MB margin (pool-low-margin); no region C", level: .error)
            return nil
        }
        let target = best.base + best.size - size        // the run's top; the margin stays at its bottom
        func requestLowRegion(best: (base: vm_address_t, size: vm_address_t),
                              target: vm_address_t,
                              size: vm_address_t) -> UnsafeMutableRawPointer? {
            var plugs: [(vm_address_t, vm_size_t)] = []
            var plugRuns = freeRuns(0x100000000, best.base, minSize: size)
            if target > best.base { plugRuns.append((base: best.base, size: target - best.base)) }
            for h in plugRuns {
                var a = h.base
                if vm_allocate(mach_task_self_, &a, vm_size_t(h.size), 0 /* VM_FLAGS_FIXED */) == KERN_SUCCESS {
                    if a == h.base { plugs.append((a, vm_size_t(h.size))) } else { vm_deallocate(mach_task_self_, a, vm_size_t(h.size)) }
                }
            }
            let ptr = jit26_prepare_region(nil, Int(size))
            for (a, sz) in plugs { vm_deallocate(mach_task_self_, a, sz) }
            return ptr
        }
        let got = requestLowRegion(best: best, target: target, size: size)
        guard let p = got, p != UnsafeMutableRawPointer(bitPattern: 0) else {
            LogStore.shared.log("[pool-low] the debugger did not allocate region C (\(size >> 20)MB) -- code buffers stay "
                + "in the pool", level: .error)
            return nil
        }
        let c = vm_address_t(bitPattern: p)
        var finalC = c
        var finalSize = size
        var finalBest = best
        var finalTarget = target
        var finalKeep = pick?.keep ?? margin
        var finalDesc = desc
        if c < lowFloor || c + size > exeWindow.base || c + size > poolRx {
            let dkr = vm_deallocate(mach_task_self_, c, vm_size_t(size))
            LogStore.shared.log(String(format: "[pool-low] region C landed at 0x%lx, not below the window in the run at 0x%lx -- "
                + "released (kr=%d); retrying once with re-censused size", Int(c), Int(best.base), dkr), level: .error)
            let retryRuns = freeRuns(lowFloor, exeWindow.base, minSize: 64 << 20)
            let retryFits = retryRuns.map { r -> (run: (base: vm_address_t, size: vm_address_t), keep: vm_address_t, size: vm_address_t) in
                let keep = retryRuns.contains(where: { $0.base < r.base && $0.size >= margin }) ? 0 : margin
                let avail = r.size > keep ? r.size - keep : 0
                let cushioned = avail > (68 << 20) ? avail - (4 << 20) : avail
                return (r, keep, poolRunSize(available: cushioned, wanted: cushioned, pageFit: pageFit))
            }
            guard let retryPick = retryFits.max(by: { $0.size < $1.size }),
                  retryPick.size >= 64 << 20 else {
                LogStore.shared.log("[pool-low] no >=64MB run remained for region C retry; code buffers stay in the pool", level: .error)
                return nil
            }
            let retryTarget = retryPick.run.base + retryPick.run.size - retryPick.size
            guard let p2 = requestLowRegion(best: retryPick.run, target: retryTarget, size: retryPick.size),
                  p2 != UnsafeMutableRawPointer(bitPattern: 0) else {
                LogStore.shared.log("[pool-low] debugger did not allocate region C on retry (\(retryPick.size >> 20)MB) -- code buffers stay in the pool",
                                    level: .error)
                return nil
            }
            let c2 = vm_address_t(bitPattern: p2)
            guard c2 >= lowFloor && c2 + retryPick.size <= exeWindow.base && c2 + retryPick.size <= poolRx else {
                let dkr2 = vm_deallocate(mach_task_self_, c2, vm_size_t(retryPick.size))
                LogStore.shared.log(String(format: "[pool-low] region C retry landed at 0x%lx -- released (kr=%d); code buffers stay in the pool",
                                           Int(c2), dkr2), level: .error)
                return nil
            }
            finalC = c2
            finalSize = retryPick.size
            finalBest = retryPick.run
            finalTarget = retryTarget
            finalKeep = retryPick.keep
            finalDesc = retryRuns.map { String(format: "0x%lx+%luMB", Int($0.base), Int($0.size >> 20)) }.joined(separator: " ")
        }
        LogStore.shared.log(String(format: "[pool-low] region C 0x%lx+%luMB (free runs below the window: %@; %luMB of the "
            + "run left free for the low images, pool-low-margin = %ld%@)%@",
            Int(finalC), Int(finalSize >> 20), finalDesc, Int((finalBest.size - finalSize) >> 20), marginMB,
            (finalKeep == 0 && margin > 0 ? ", held by a lower run" : "") as String,
            finalC == finalTarget ? "" : String(format: " -- not at the run's top 0x%lx, a plug failed", Int(finalTarget))))
        if pageFit {
            LogStore.shared.log("[pool-low] page-fit C=\(finalSize >> 10)KB; run remainder=\((finalBest.size - finalSize) >> 10)KB, pool-low-margin=\(margin >> 10)KB")
        }
        return (finalC, finalSize)
    }

    /// madeira-bcd pool-low: ONE RW reservation from region C's RX base to the pool's
    /// end, each region aliased at its own RX offset in it, so C and the pool share
    /// the pool's RX->RW distance (FEX has one DualMap::WriteOffset for every code
    /// buffer). `regions` ascend by RX address, C first; the parts between them (the
    /// executable window, the main thread's stack) stay reserved PROT_NONE. Placement
    /// as mapSplitAlias: 0x7000000000 ANYWHERE, or FIXED at 0x7900000000 for Social
    /// Club layout 2 (the reservation then starts there; ntdll reads its base from C).
    /// Returns the reservation's base, or nil with nothing left mapped.
    private static func mapLowAlias(_ regions: [(rx: vm_address_t, size: vm_address_t)],
                                    tag: String = "[pool-low]") -> vm_address_t? {
        guard let first = regions.first, let last = regions.last, regions.count >= 2 else { return nil }
        let span = last.rx + last.size - first.rx
        var rw: vm_address_t = rwAliasHint()
        let rwFixed = rw == scLayout2Alias
        var kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE)
        if rwFixed && kr != KERN_SUCCESS {
            rwAliasDrop(kr)
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        } else if kr == KERN_SUCCESS && !rwAliasKeep(rw) {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr != KERN_SUCCESS && dropShortMapWowHold(kr) {
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr == KERN_NO_SPACE && MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY") {
            rw = 0
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        guard kr == KERN_SUCCESS else {
            LogStore.shared.log("\(tag) could not reserve \(span >> 20)MB for the RW alias (kr=\(kr))", level: .error)
            return nil
        }
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0
        var failed: String? = nil
        for r in regions {
            let want = rw + (r.rx - first.rx)
            var a = want
            let krMap = vm_remap(mach_task_self_, &a, vm_size_t(r.size), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                                 mach_task_self_, r.rx, 0, &curProt, &maxProt, VM_INHERIT_NONE)
            let krRW = krMap == KERN_SUCCESS
                ? vm_protect(mach_task_self_, a, vm_size_t(r.size), 0, VM_PROT_READ | VM_PROT_WRITE)
                : krMap
            if krMap != KERN_SUCCESS || krRW != KERN_SUCCESS || a != want {
                failed = String(format: "region 0x%lx+%luMB: remap %d, protect %d, at 0x%lx not 0x%lx",
                                Int(r.rx), Int(r.size >> 20), krMap, krRW, Int(a), Int(want))
                break
            }
        }
        if let why = failed {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            LogStore.shared.log(String(format: "%@ RW alias at 0x%lx failed (%@)", tag, Int(rw), why), level: .error)
            return nil
        }
        // the parts between the regions are not pool memory: reserved, never accessible
        for i in 1..<regions.count {
            let gapLo = regions[i - 1].rx + regions[i - 1].size
            if regions[i].rx > gapLo {
                _ = vm_protect(mach_task_self_, rw + (gapLo - first.rx), vm_size_t(regions[i].rx - gapLo), 1, VM_PROT_NONE)
            }
        }
        return rw
    }

    /// madeira-bcd split pool: ONE RW alias for both regions at the same RX->RW
    /// distance, so the pool is a single span for ntdll and FEX. The alias of the
    /// part between them stays reserved and PROT_NONE. Returns the alias base, or
    /// nil with nothing left mapped.
    private static func mapSplitAlias(rxA: vm_address_t, sizeA: vm_address_t,
                                      rxB: vm_address_t, sizeB: vm_address_t) -> vm_address_t? {
        let span = rxB + sizeB - rxA
        // ml1037: the alias goes high, where it always lived (0x7000000000);
        // 0x7900000000 for Social Club layout 2 (rwAliasHint).
        var rw: vm_address_t = rwAliasHint()
        // Layout 2: FIXED at 0x7900000000 (an ANYWHERE hint there is not honoured).
        let rwFixed = rw == scLayout2Alias
        var kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), rwFixed ? 0 /* VM_FLAGS_FIXED */ : VM_FLAGS_ANYWHERE)
        if rwFixed && kr != KERN_SUCCESS {
            rwAliasDrop(kr)
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        } else if kr == KERN_SUCCESS && !rwAliasKeep(rw) {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr != KERN_SUCCESS && dropShortMapWowHold(kr) {
            rw = 0x7000000000
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        if kr == KERN_NO_SPACE && MadeiraConfig.flag("MADEIRA_RW_ALIAS_RETRY") {
            rw = 0
            kr = vm_allocate(mach_task_self_, &rw, vm_size_t(span), VM_FLAGS_ANYWHERE)
        }
        guard kr == KERN_SUCCESS else {
            LogStore.shared.log("[pool-split] could not reserve \(span >> 20)MB for the RW alias (kr=\(kr))", level: .error)
            return nil
        }
        var curProt: vm_prot_t = 0
        var maxProt: vm_prot_t = 0
        var a = rw
        let krA = vm_remap(mach_task_self_, &a, vm_size_t(sizeA), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                           mach_task_self_, rxA, 0, &curProt, &maxProt, VM_INHERIT_NONE)
        var b = rw + (rxB - rxA)
        let krB = krA == KERN_SUCCESS
            ? vm_remap(mach_task_self_, &b, vm_size_t(sizeB), 0, 0 /* VM_FLAGS_FIXED */ | VM_FLAGS_OVERWRITE,
                       mach_task_self_, rxB, 0, &curProt, &maxProt, VM_INHERIT_NONE)
            : krA
        let krHole = vm_protect(mach_task_self_, rw + sizeA, vm_size_t(rxB - rxA - sizeA), 1, VM_PROT_NONE)
        let krRW = krB == KERN_SUCCESS
            ? max(vm_protect(mach_task_self_, rw, vm_size_t(sizeA), 0, VM_PROT_READ | VM_PROT_WRITE),
                  vm_protect(mach_task_self_, b, vm_size_t(sizeB), 0, VM_PROT_READ | VM_PROT_WRITE))
            : krB
        guard krA == KERN_SUCCESS, krB == KERN_SUCCESS, krRW == KERN_SUCCESS, a == rw, b == rw + (rxB - rxA) else {
            vm_deallocate(mach_task_self_, rw, vm_size_t(span))
            LogStore.shared.log(String(format: "[pool-split] RW alias at 0x%lx failed (remap %d/%d, protect %d, hole %d)",
                                       Int(rw), krA, krB, krRW, krHole), level: .error)
            return nil
        }
        return rw
    }

    /// The prepared pool survives debugger departure. Never send a detach BRK
    /// once entry preparation (or an earlier call) has already detached, or when
    /// an external helper has already left while the user stayed on Home.
    @discardableResult
    static func detachDebugger() -> Bool {
        allocationLock.lock()
        defer { allocationLock.unlock() }
        guard !detachSent, isDebuggerAttached() else {
            setenv("MADEIRA_DETACHED", "1", 1)
            LogStore.shared.log("[jit-entry-pool] debugger already detached; keeping the prepared pool without a detach request")
            return false
        }
        LogStore.shared.log("Detaching debugger...")
        detachSent = true
        jit26_detach()
        // task #34: signal in-process waiters (share-probe poller). CS_DEBUGGED
        // is sticky post-detach, so an env flag is the reliable signal.
        setenv("MADEIRA_DETACHED", "1", 1)
        LogStore.shared.log("Debugger detached.", level: .success)
        return true
    }
}
