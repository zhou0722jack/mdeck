# Madeira's FEX patches

Changes to FEX that Madeira needs and that live in this repository, not in
the FEX submodule's repository. `apply.sh` applies them, in file-name order,
to the FEX working tree before `build/fex-arm64ec/build.sh` and
`build/fex-wow64/build.sh` build `xtajit64.dll` and `xtajit.dll`; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
FEX submodule pin does not change.

These patches are for Madeira only and are not to be sent to FEX-Emu.

| Patch | What it fixes |
|---|---|
| `0001-windows-ios-smc-traps-per-16k-host-page.patch` | Self-modifying-code write traps per 16 KB iOS host page, both modules (The Escapists 2, Project Zomboid) |
| `0002-ios-wow64-region-c.patch` | Register C separately from the main JIT pool for WoW64 executable allocations; use the same bounded C RX-to-RW handling for atomics in both FEX PE paths. |
| `0003-steam-hotspot-stages.patch` | Opt-in CEF translation/cache stage timing in both PE paths. `apply.sh` also installs the shared `SteamProbe.h` and `steam_probe_abi.h` headers. No FEX submodule pin change. |
| `0004-ios-l1-cache-index.patch` | Opt-in L1 address mixing in every C++ and emitted ARM64 reader, writer and invalidation path. Uses the existing cache capacity; the immutable per-PE selection is made before InitCore. See `docs/steam-cache-lookup.md`. |
| `0005-steam-compile-reasons.patch` | Independent opt-in compilation observations using decoder byte snapshots, process/manager identity and the actual output buffer serial. Bounded host-owned history, no guest reads. Also contains the non-overlapping dual-segment allocation/emission and PE initialization hunks. `apply.sh` installs `DualCodeSegments.h`; see [Steam CEF dual code segments](../../docs/steam-dual-code-segments.md). See `docs/steam-compile-reasons.md`. |
| `0006-dfe-scratch-ra-sampling.patch` | Independently switchable per-pass DFE scratch reuse (MADEIRA_FEX_DFE_REUSE, default on; PE initialization in 0005), with bounded vector retention and unchanged CFG/propagation guards; opt-in 1/64 RA invocation timing for setup/check/reverse/forward/cleanup. `apply.sh` installs `DFEScratch.h`. See `docs/steam-dfe-ra.md`. |
| `0007-previous-code-generation.patch` | Experimental default-off CEF previous-generation reuse through dispatcher-only owner migration; one retained buffer up to 128 MiB, existing invalidation and execution references, no new cross-generation persistent links. In dual-segment mode the L3 tags and link check allow direct/indirect links between the two segments of the same code buffer. `apply.sh` installs `PreviousCode.h`; PE initialization is in 0005. See `docs/steam-previous-code.md`. |
| `0008-compile-front-end-fast-paths.patch` | Bounded flat storage reuse for decoder visited-address membership; reuse an already-found IR direct-jump target. The companion ordinary RA merge early rejection is consolidated in 0006 to avoid overlapping entry hunks. Special rewrites, decode ordering and SMC semantics remain intact. See `docs/steam-compile-fastpaths.md`. |
| `0010-dual-segment-reference-diagnostics.patch` | Emits per-owner current-code and signal-frame reference counts during the existing code-buffer sweep, and correlates append-budget denial and release with the owning dual segment. Diagnostic only; it does not change the release or migration policy. |
| `0010a-cef-sweep-retry-throttle.patch` | Reduces same-generation retry sweeps for all processes from every 16 compilations to every 64 while retaining the existing retry limit and skip conditions. |
| `0012-lock-diagnostic-return-address.patch` | Records the compiler-owned immediate return address for lock diagnostics. ARM64EC may carry a guest RBP in the parent frame link, so diagnostic code must not walk that link. The other three diagnostic address slots are zero. |
| `0013-dual-segment-initial-max-size.patch` | CEF dual-segment process: the first code buffer is allocated at the maximum (128 MiB, still halving under pool pressure) so core and runtime code share one direct-branch region; the second segment is only appended once it fills. |
| `0014-write-priority-mutex-lean-read.patch` | Removes the 16-slot CASAL scan from every shared acquire/release of `WritePriorityMutex` (top CPU hotspot in Steam and games). The per-thread TEB 0x16f0/0x16f8 stamps stay; the global read-holder ring is opt-in via `MADEIRA_FEX_LOCK_READ_RING=1`. The lock word gets its own 128-byte cache line (padding, alignment unchanged). |
| `0016-ios-lean-diag-logs.patch` | Rate-limits noisy startup/invalidation diagnostic log lines when `MADEIRA_LEAN_DIAG` is set. |
| `0017-ios-invalidation-exec-guard.patch` | Guards `InvalidationTracker::InvalidateContainingSection` against `MEM_FREE`/null `AllocationBase`, gates `[iOS-xrem]` removal/logging on `XIntervals.Intersect(...)`, and logs guest page MBI state via `NtQueryVirtualMemory` on `[iOS-xquery] MISS`. |
| `0018-ios-l1-2way-512k-and-simd-smc.patch` | Adds 2-way buddy L1 lookup/insert/invalidation (same 32-byte half-cacheline) across C++, `Dispatcher.cpp`, and `BranchOps.cpp`, raises ARM64EC dynamic L1 ceiling to 512K entries (8 MB VA, demand-faulted), gates `CompileBlock` `[CB_SUMMARY]`/`HOTRIP` atomic counters under `MADEIRA_LEAN_DIAG`, and extends `IosSmcStoreFastPath` to 128-bit SIMD/FP stores (`STR`/`STUR`/`STP` `V=1`) to eliminate `Unhandled JIT SIGBUS` spinlock storms. |
| `0019-ios-m4-frintts-ecv-rpres.patch` | Wires Apple Silicon hardware features reported `=1` by `FEX_MADEIRA_HOSTPROBE` into `CPUFeatures::FetchHostFeatures` on both ARM64EC and WOW64: `SupportsFRINTTS` (hardware `FRINT32Z/64Z` float-to-int conversions), `SupportsECV` (`CNTVCTSS_EL0` self-synchronizing RDTSC without `ISB` pipeline flush; `MADEIRA_FEX_ECV=0` disables), and AFP-gated `SupportsRPRES`. |

A patch must apply on the current FEX pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
