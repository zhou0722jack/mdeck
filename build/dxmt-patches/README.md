# Madeira's DXMT patches

Changes to DXMT (the `dxmt` submodule, pinned to `7435a905`) that live in this
repository until they are in DXMT's own repository. `apply.sh` applies them, in
file-name order, to the `dxmt` working tree before `build/dxmt-ios/build.sh`
(the native Direct3D 9 frontend in `libdxmt_combined.a`),
`build/wine-i386/build.sh` (the 32-bit DLLs) and
`build/windows-runtime/build.sh` (the 64-bit DLLs) build DXMT; it skips a patch
that is already applied, and `apply.sh --revert` takes them out. The `dxmt`
submodule pin does not change.

Note: former local patches `0001-d3d9-index-range-per-draw.patch` and
`0008-metal-public-atomic.patch` are now built directly into `dxmt@7435a905`
(checked by `tests/host/check-d3d9-index-range.py`).

## Upstream Madeira 0.2.215 patches (`0001`, `0009`–`0019`)

| Patch | What it fixes |
|---|---|
| `0001-aau-draw-cost-trace.patch` | Opt-in per-draw/map cost tracing (`MADEIRA_DRAW_COST_TRACE`). |
| `0009-aau-draw-cost-split.patch` | Splits draw-cost trace buckets across draw/map categories. |
| `0010-pass-merge-argbuf.patch` | Opt-in cross-argument-buffer render pass merging (`MADEIRA_PASS_MERGE_ARGBUF=1`) and `[FRAME_STATS]` `argbuf-split`/`argbuf-merged` counters. |
| `0011-pass-time-trace.patch` | Opt-in Metal stage-boundary GPU pass time tracing (`MADEIRA_PASS_TIME_TRACE=1`). |
| `0012-pass-time-trace-samplebuf.patch` | Caps pass-time counter sample buffer to 1024 slots (4096 samples / 32768 B hardware limit). |
| `0013-aau-compute-pass-trace.patch` | Opt-in compute pass split/dependency tracing. |
| `0014-aau-compute-pass-merge.patch` | Opt-in adjacent compute pass merging (`MADEIRA_PASS_MERGE_COMPUTE=1`) and `[FRAME_STATS]` `compute=` counters. |
| `0015-dxgi-vmi-trace.patch` | Opt-in DXGI `QueryVideoMemoryInfo` logging (`MADEIRA_DXGI_VMI_TRACE=1`). |
| `0016-dxmt-rg32-atomic-apple9.patch` | Apple9+ RG32 atomic support. |
| `0017-dxmt-layer-bgr10a2.patch` | Opt-in `BGR10A2Unorm` swapchain layer format (`MADEIRA_DXMT_LAYER_BGR10=1`). |
| `0018-dxmt-max-frame-latency.patch` | Opt-in forced command-queue frame latency (`MADEIRA_DXMT_MAX_FRAME_LATENCY=1..16`). |
| `0019-d3d9-support-df-formats.patch` | Direct3D 9 DF16/DF24 depth format support. |

## Rebased Madeira iOS extension patches (`0020`–`0029`)

| Patch | What it fixes |
|---|---|
| `0020-fsr1-upscaler-hooks.patch` | Weak-symbol iOS hooks in `winemetal_unix.c` routing spatial scaler calls and `CAMetalLayer` presents/props to `MadeiraFSR1.m` (MetalFX, AMD FSR 1.0 EASU+RCAS, and MetalFX + RCAS). |
| `0021-framegen-hooks.patch` | Weak iOS hooks (`madeira_fg_hook_*`, `madeira_fg_set_vsync_mode`) routing DXMT presents and layer properties to `MadeiraFrameGen.m`, preserving 215 `dxmt_presenter.cpp` clear-black fallback and `dxmt_command_queue.cpp` Code 7 background drop safety. |
| `0022-deferred-present-pass.patch` | Skips only a single-color, non-clear, non-MSAA, non-layered local iOS pass when `madeira_fg_should_skip_deferred_present_pass` identifies an active offscreen pool texture with a non-consumed deferred upscale on that CB; preserves 215 `ml-erE052` clear-black fallback passes. |
| `0023-metal-vrr-hooks.patch` | Weak iOS hooks (`madeira_vrr_*`) in `winemetal_unix.c` routing eligible Metal render passes to `MadeiraVRR.m` for hardware `MTLRasterizationRateMap` scaling and immediate resolve. |
| `0024-ios-frame-gpu-span.patch` | Feeds valid GPU `[start, end]` intervals into `ios_frame_gpu_span` from the existing frame-stats completion handler. |
| `0025-adaptive-memory-budget.patch` | Calls weak `madeira_mem_policy_dxmt_coordinate` inside `madeira_ml1075_dynamic_budget` when `vram-trim-mb > 0`, coordinating adaptive trim with the 768 MB floor and `base` cap. |
| `0026-cs2-crash.patch` | Observes local Metal allocations and command buffer retirement, D3D11 Map failures (`Map`/`MapImpl`), and DXGI budget queries via MadeiraCtl ops 40–43. Checked by `tests/host/check-cs2-graphics.py`. |
| `0027-d3d11-getdata-backoff-and-latency.patch` | Cooperative sub-ms `NtDelayExecution` backoff in `MTLD3D11ImmediateContext::GetData()` (`MADEIRA_D3D11_GETDATA_BACKOFF`, default on; `kEventStallThreshold = 8`), preserving 215 `MTLD3D11TimestampQuery` and `D3D11_QUERY_SO_STATISTICS*`, plus `MADEIRA_D3D11_MAX_LATENCY` cap (default 2, yields to explicit `MADEIRA_DXMT_MAX_FRAME_LATENCY`). Checked by `tests/host/check-dxmt-d3d11-latency.py`. |
| `0028-d3d11-gate-frame-stats-log.patch` | Honors `MADEIRA_FRAME_STATS=0` in `MTLDXGISwapChain` so `[PRESENT_GAP]` and `[FRAME_STATS]` timing and log writes are skipped when disabled. |
| `0029-ios-gpu-renderpass-dynkeep-fastmath.patch` | Enables 64-bit `DXMT_CLEAR_DISCARD_STORE` default and preserves `DontCare` depth/stencil store actions across Render→Render merges (leaving cross-argbuf merge to `0010-pass-merge-argbuf.patch`), defaults 64-bit `DXMT_DYN_KEEP=256`, suppresses periodic `mem_census_report` under `MADEIRA_LEAN_DIAG=1`, adds `MADEIRA_D3D11_COMMIT_BEFORE_PRESENT`, and adds opt-in `MADEIRA_DXMT_FASTMATH=1` with isolated `_fastmath.db` shader cache. |

A patch must apply on the current `dxmt` pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).

## Madeira 216

- 0030 accepts the current virtual desktop mode for D3D9 fullscreen when requested.
- 0031 integrates the 216 occlusion and event query changes with 0027. A pending
  event with a known chunk uses one bounded wait policy when selected. Other
  queries retain the existing backoff. The CS2 Map diagnostics remain in place.
- 0032 bounds the linear texture upload by the destination row length on opt-in.
