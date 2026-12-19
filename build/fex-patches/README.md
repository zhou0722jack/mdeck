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
| `0002-windows-skip-own-memory-notifications-during-invalidation.patch` | FEX's own frees during a code invalidation no longer re-enter the invalidation and deadlock on CodeBufferListLock, both modules (.NET games: Stardew Valley, Slay the Spire 2) |
| `0003-windows-skip-own-code-flushes-under-the-invalidation-lock.patch` | FEX's own code flushes while it holds the code invalidation lock no longer wait for ThreadCreationMutex, which deadlocked against a write fault on another thread, ARM64EC module (PvZ Fusion with MelonLoader: black screen) |

A patch must apply on the current FEX pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
| `0005-windows-ios-section-views.patch` | Overwatch 2: several views of one file mapping are tracked so a write through one view invalidates translated code in the others, and the changed-code block sits right after the current block (`MADEIRA_EC_SECTION_VIEWS=0` off). Contains code from MetalSharp (AGPL-3.0); see THIRD-PARTY-NOTICES.md |
| `0006-windows-ios-fo4-alias-miss-probe.patch` | Fallout 4: log only. Names why an image was never pushed to the alias table (`MADEIRA_ALIAS_PUSH_PROBE=0` off) |
| `0016-fexcore-crashmailer-dump.patch` | Overwatch 2, log only: when the game starts CrashMailer, dumps the program state, stack, exception history and the last blocks it ran (the block history is on for Overwatch.exe only). `MADEIRA_EC_CRASHMAILER_DUMP=0` off; `MADEIRA_BLOCK_RING=0` turns only the block history off. |
| `0017-fexcore-kuser-rebase.patch` | Reads of the shared system data page (KUSER_SHARED_DATA) are rebased when the code is compiled instead of failing each time. After BOR1NG's MetalSharp FEX patch 0001 (MIT). `MADEIRA_FEX_KUSER_REBASE=0` off. |
| `0018-fexcore-cpu-identity.patch` | CPU brand text shows a speed ("@ x.xxGHz") and the CPU reports its own details. After BOR1NG's MetalSharp FEX patch 0028 (MIT). `MADEIRA_CPU_IDENTITY=0` off; `MADEIRA_FEX_CPUID_FREQ=1` turns the speed leaf on. |
| `0019-fexcore-code-buffer-big.patch` | Overwatch 2, opt-in: `MADEIRA_FEX_CODE_BUFFER_MB=256` lets one ARM64EC FEX code buffer grow past 128 MB from the JIT-pool region (needs the matching change in build/ntdll-unix/virtual_ios.c). Idea after BOR1NG's MetalSharp FEX patch 0045 (MIT). |
| `0020-fexcore-multiblock-fault-rip.patch` | Overwatch 2: when a fault happens inside a multiblock translation, the guest RIP reported is the right one. `MADEIRA_FEX_MB_FAULT_RIP=0` off. |
| `0021-fexcore-cpu-identity-2.patch` | Overwatch 2: the CPU count the emulator reports matches Wine and the registry (leaf 0xB, hyper-threading, APIC id size); x64 identity (Intel Core i3-N305, AMD64) where programs read it. `MADEIRA_CPU_IDENTITY=0` off; parts `MADEIRA_CPU_IDENTITY_BRAND`, `MADEIRA_FEX_CPU_COUNT`, `MADEIRA_CPU_X64_IDENTITY` = 0; opt-in `MADEIRA_CPU_X64_NATIVE=1`. |
| `0022-fexcore-getctx-guest.patch` | Overwatch 2: reading another thread's context while it runs emulated code returns its x64 state. `MADEIRA_GETCTX_GUEST=0` off (and `MADEIRA_CTX_FRAME=0` for the system-call-frame part). |
| `0023-fexcore-crashmailer-exit-probe-2.patch` | Overwatch 2, log only: a 65536-block history for Overwatch.exe, logged at process end, at the known crash addresses and at the first unrecoverable raise. `MADEIRA_EC_EXIT_PROBE=0` off. |
| `0024-fexcore-pfaf-int3-2.patch` | Overwatch 2: the alignment flag reaches the handler for int3, invalid-instruction and single-step traps. `MADEIRA_EC_PFAF_INT3=0` off. |
| `0037-fexcore-aot-diskcache.patch` | Translated-code disk cache, rev 2 (aot-diskcache). Off by default (FEX's own `DiskCache` = false); off line `FEX_DISKCACHE = 0`. 64-bit only |
| `0038-windows-wow-syscall-zext.patch` | 32-bit programs: syscall results are cut to 32 bits when written back to the guest (port of upstream FEX 07a51e7f6, MIT). OFF unless `MADEIRA_WOW_SYSCALL_ZEXT=1`. xtajit.dll only. |
| `0039-windows-fex-skip-reserve.patch` | Address space that is only reserved is no longer tracked for code invalidation (port of upstream FEX ba800514b, MIT). OFF unless `MADEIRA_FEX_SKIP_RESERVE=1`. Both FEX modules. |
| `0040-fexcore-aot-diskcache-rev3.patch` | Disk cache rev 3 on top of 0037. Off by default as 0037; off line `FEX_DISKCACHE = 0` |

0041 fex-free-before (build 205; off by default; source and credit: pending-prs/fex-free-before/README.md)

0042 fex-codebuf-lockfix (build 205; off by default; source and credit: pending-prs/fex-codebuf-lockfix/README.md)

0043 fex-smc-crosspage (build 205; off by default; source and credit: pending-prs/fex-smc-crosspage/README.md)

0044 fex-term-suspend (build 205; off by default; source and credit: pending-prs/fex-term-suspend/README.md)

0045 fex-wow64-int81 (build 205; off by default; source and credit: pending-prs/fex-wow64-int81/README.md)

| `0058-ios-wow64-region-c.patch` | Registers optional low JIT Region C (`WINE_IOS_JIT_TAIL_REGION`) separately from the main pool in WOW64 executable allocations and harmonizes `IosAtomicWritableAlias` with `0031-fexcore-pool-hole-alias.patch` (`WINE_IOS_JIT_HOLE`/`HOLE2`). Checked by `tests/host/check-wow64-region-c.py`. |
| `0059-ios-m4-frintts-ecv-rpres.patch` | Enables explicit-probe Apple Silicon `FEAT_FRINTTS`, `FEAT_ECV` (`MADEIRA_FEX_ECV=0` opt-out), and `FEAT_RPRES` (gated on `SupportsAFP`) in `CPUFeatures.cpp`. |
| `0060-write-priority-mutex-safe-ra-and-lean-read.patch` | Keeps only the compiler-owned return address in `WritePriorityMutex::IosFrameReturnAddresses` (never walking ARM64EC guest RBP), isolates `Futex` on a 128-byte cache line, and gates the diagnostic 16-slot read-holder CASAL ring on `MADEIRA_FEX_LOCK_READ_RING=1` while keeping TEB `0x16f0`/`0x16f8` stamps unconditional. |

Note: `steam_probe_abi.h` and `steam_compile_reason_abi.h` remain in this directory as host-side ABI headers included by `build/ntdll-unix/steam_hotspot.c` and `build/ntdll-unix/steam_compile_log.c`; they are not patched into `FEX/`.
