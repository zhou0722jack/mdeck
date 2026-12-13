# Madeira's DXMT patches

Changes to DXMT (the `dxmt` submodule) that live in this repository until
they are in DXMT's own repository. `apply.sh` applies them, in file-name
order, to the `dxmt` working tree before `build/dxmt-ios/build.sh` (the
native Direct3D 9 frontend in `libdxmt_combined.a`),
`build/wine-i386/build.sh` (the 32-bit DLLs) and
`build/windows-runtime/build.sh` (the 64-bit DLLs) build DXMT; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
`dxmt` submodule pin does not change.

| Patch | What it fixes |
|---|---|
| `0001-d3d9-index-range-per-draw.patch` | A 32-bit Direct3D 9 indexed draw copies only the index bytes it reads, instead of the whole index buffer before every draw after a lock (Call of Duty: Black Ops drew at 2 to 20 FPS). `env.MADEIRA_D3D9_INDEX_RANGE = 0` goes back to the whole copy. Checked by `tests/host/check-d3d9-index-range.py` |
| `0002-fsr1-upscaler-hooks.patch` | Weak-symbol iOS hooks in `winemetal_unix.c` routing D3D12/D3D11/D3D10 spatial scaler calls and D3D9 32/64-bit `CAMetalLayer` presents to `MadeiraFSR1.m` (supporting MetalFX, AMD FSR 1.0 EASU+RCAS, and MetalFX + RCAS). Checked by `tests/host/check-fsr1.py` |
| `0003-framegen-hooks.patch` | Weak iOS hooks route all DXMT presents and layer properties to the shared `MadeiraFrameGen.m` pipeline. The legacy implementation remains the fallback for clients without the hooks. Checked by `tests/host/check-framegen.py`. |
| `0004-d3d11-getdata-backoff-and-latency.patch` | Adds cooperative sub-millisecond `NtDelayExecution` backoff to `MTLD3D11ImmediateContext::GetData()` after sustained `S_FALSE` spin-polling (`MADEIRA_D3D11_GETDATA_BACKOFF`, default on) and caps D3D11 command-queue / swapchain frame latency (`MADEIRA_D3D11_MAX_LATENCY`, default 2; `0` disables) to cut CPU spin power and GPU-bound input latency. Checked by `tests/host/check-dxmt-d3d11-latency.py`. |
| `0005-d3d11-gate-frame-stats-log.patch` | Honors `MADEIRA_FRAME_STATS=0` in `MTLDXGISwapChain` so `[PRESENT_GAP]` and `[FRAME_STATS]` timing and log writes are skipped when frame stats are disabled. |
| `0006-ios-gpu-renderpass-dynkeep-fastmath.patch` | Enables `DXMT_CLEAR_DISCARD_STORE` on 64-bit plus folded-clear Render→Render dead store elimination (`WMTStoreActionDontCare`), allows cross-argbuf RenderPass merging via `wmtcmd_render_setbuffer`, defaults 64-bit `DXMT_DYN_KEEP=256` (`0` restores diagnostic walk), suppresses periodic `mem_census_report` under `MADEIRA_LEAN_DIAG=1`, adds `MADEIRA_D3D11_COMMIT_BEFORE_PRESENT` override, and adds opt-in `MADEIRA_DXMT_FASTMATH=1` (PS/CS `noNaNs`/`noInfs` with dedicated `_fastmath.db` shader cache). |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).

`0007-deferred-present-pass.patch` skips only a single-color, non-MSAA,
non-layered local iOS pass when the weak FrameGen hook identifies an active
offscreen pool texture and a non-consumed deferred upscale on that same CB.
The normal NSObject +0 encoder ownership matches `WMT::Reference` retention.
Render streams (including fence operations) are dropped before decoding;
`endEncoding`, `setLabel`, generic retain/release/description and the separate
late store-action call are safe. The 32-bit descriptor wrapper routes through
the same guard, and its command wrapper through the same stream handler.
`Presenter::encodeCommands` receives an empty fence from `dxmt_context.cpp`;
the producer fence is consumed by the real deferred ingest blit. Real
drawables, game targets and Adaptive color slots never match the pool check.
Tests: `tests/host/check-framegen.py` and `framegen-handoff-gpu.m`.

`0008-metal-public-atomic.patch` uses Metal's public `atomic_fetch_add_explicit`
in the tessellation allocator. Xcode 27's private intrinsic gained a fifth
argument; the public API preserves the same threadgroup relaxed atomic add
and permits a clean full rebuild with the installed toolchain.

`0009-metal-vrr-hooks.patch` adds weak iOS hooks in `winemetal_unix.c`
(`madeira_vrr_prepare_render_pass`, `madeira_vrr_register_encoder`,
`madeira_vrr_note_store_actions`, `madeira_vrr_after_end_encoding`,
`madeira_vrr_on_commit`, `madeira_vrr_on_present`) routing eligible Metal
render passes to `MadeiraVRR.m` for hardware `MTLRasterizationRateMap`
full-screen uniform scaling and immediate fragment-shader resolve, with zero
PE ABI or `airconv` changes. Checked by `tests/host/check-vrr.py`.

`0010-ios-frame-gpu-span.patch` feeds valid GPU intervals into the `[frame]`
busy accumulator from the existing frame-stats completion handler. Checked by
`tests/host/check-vrr.py`.

`0011-adaptive-memory-budget.patch` calls the weak hook
`madeira_mem_policy_dxmt_coordinate` inside `madeira_ml1075_dynamic_budget`
when `vram-trim-mb > 0`, coordinating adaptive memory trim with the existing
footprint/donor budget via `max` (never double-counting or altering physical
RAM reporting) and preserving the 768 MB floor and `base` cap. Checked by
`tests/host/check-memory-management.py` and `tests/host/check-framegen.py`.

`0012-cs2-crash.patch` observes local Metal allocations and command buffer
retirement, D3D11 Map failures and DXGI budget queries. MadeiraCtl ops 40–43
carry the per-image enable check, nil Map, failed Map and budget/usage in
bytes. Host attribution is checked again for each event. The ordinary frame
statistics switch is independent. Run `tests/host/check-cs2-graphics.py`
for the two Map wrappers, control bridge and repeated patch application.
