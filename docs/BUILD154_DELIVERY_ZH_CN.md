# mdeck Build 154 · 集成 `#64` CS2 崩溃诊断（仅诊断、不改运行策略）

2026 年 12 月 13 日，分支 `codex/droiddeck-ui`，基线 `cfcc107b`（Build 153）并纳入 `#64` CS2 崩溃诊断未提交改动（22 个修改文件 + 6 个未跟踪文件，预打包前已完整备份）。已完成主程序与两个扩展版本号升至 `154`、补丁 `0012` 依赖路径核查、隔离树全量原生库与 Windows 侧 DXMT DLL 重建、Xcode-beta 完整构建与链接、本地 ad hoc 重签打包、独立解包复核及全量离线回归。**未在 iPad 实机或真实 Steam/CS2 对局中安装运行**。完整保留 [Build 150](BUILD150_DELIVERY_ZH_CN.md)、[Build 151](BUILD151_DELIVERY_ZH_CN.md)、[Build 152](BUILD152_DELIVERY_ZH_CN.md)、[Build 153](BUILD153_DELIVERY_ZH_CN.md) 全部既有功能、签名标识、权限与历史产物（`dist/native-build153` 等）。未接触用户真实账号、设备、真实配置或游戏数据，未脏改任何子模块，未提交、推送、发布或装机。

> [!IMPORTANT]
> 本次 Build 154 **仅集成并打包 `#64` CS2 崩溃诊断**，**不改变**游戏运行、画面、内存、TSO、插帧或后台 Steam 虚拟内存策略，也**不修复、抑制或掩盖**任何 `0xC0000005` 异常退出。默认开关关闭（`env.MADEIRA_CS2_CRASH_DIAG = 0`）；真机运行时行为、实际帧率/功耗开销及真实崩溃签名匹配均需在 iPad 实机复测确认。

## 新增开关、增量迁移与启用方式

- **默认关闭**：`env.MADEIRA_CS2_CRASH_DIAG` 在新装与升级配置中默认值为 `0`；未开启时主日志不产生 `[cs2-crash]` 记录。
- **图形界面入口**：在「所有设置」中搜索 **「CS2 崩溃诊断」**（英文原文 `CS2 crash diagnostics`，中文说明：`仅全局配置有效。通过 Steam 启动 CS2（730）前设为 1，在主日志中搜索 [cs2-crash] 查看最近约 24 秒的状态和退出摘要。`）。
- **配置文件入口**（`Documents/madeira.cfg` 首个 `[...]` 分区之前，仅全局段生效）：
  ```ini
  env.MADEIRA_CS2_CRASH_DIAG = 1
  ```
- **独立启用与共存**：
  - 全局值须精确为 `1` 且须经由 Steam 客户端启动 CS2（AppID `730`）才激活；仅设置进程环境变量、写在 `[game.730]` 分区、单开 Steam、直启游戏或启动其他 AppID 均不触发。
  - 与既有旧开关 `env.MADEIRA_CS2_DIAG`（`[cs2-diag]`）完全解耦：单独开启 `env.MADEIRA_CS2_CRASH_DIAG = 1` 时传递位标志 `2`（仅输出 `[cs2-crash]`），单独开启旧开关传递 `1`，两者同时开启传递 `3` 并存互不干扰。
- **153 → 154 增量迁移**：[MadeiraConfig.swift](../app/Madeira/MadeiraConfig.swift) 在 `defaultAdditions` 追加 `introducedIn: 154` 的全局默认项 `env.MADEIRA_CS2_CRASH_DIAG = 0`。旧配置从 153 升至 154 时仅在缺失该键时补齐，完整保留既有赋值、空值、注释、BOM/CRLF、游戏分区及 Build 153 后台 Steam 虚拟内存配置；重复启动及降级重升均保持幂等。
- **核心诊断内容**（详见 [CS2_CRASH_DIAGNOSTICS_ZH_CN.md](CS2_CRASH_DIAGNOSTICS_ZH_CN.md)）：
  - 有界约 24 秒（最多 25 组）`[cs2-crash]` 历史回放、`resources`、`last_failure` 与 `summary`，正常退出仅输出末组与摘要。
  - 两种目标候选签名：`render-candidate`（`rendersystemdx11.dll` + `0x4A74E`）与 `tier0-candidate`（`tier0.dll` + `0x5693F`），其余按 `render-other-rva`、`tier0-other-rva`、`other-module`、`different-version`、`unknown` 严格区分，不输出绝对地址、路径、账号、凭据、坐标或栈内容。

## 补丁 `0012` 依赖路径分析与隔离重建范围

针对 [0012-cs2-crash.patch](../build/dxmt-patches/0012-cs2-crash.patch) 与 `#64` 源码改动逐项核查全部依赖路径，在隔离树 `/tmp/mdeck154/tree`（由 [native154.py](../dist/native-build154/native154.py) 构建，带入全部 `#64` 未提交/未跟踪文件与独立 `dxmt` 本地克隆，确保 `DXMT_VERSION = "3d62913"` 且主仓 4 个子模块 0 脏改）完整应用 Wine 运行时 4 个补丁与 DXMT 全部 12 个补丁（`0001`–`0012`）：

| 组件 | 依赖路径影响 | 重建与入包处理 |
| --- | --- | --- |
| `libntdll_unix.a` | 新增 `cs2_crash.c` / `cs2_crash.h`，更新 `loader_ios.c`、`process_ios.c`、`thread_ios.c`、`virtual_ios.c` 与 `build.sh` | 隔离树全量重编并链接，确认纳入 `cs2_crash.o` 等 7 个受影响对象 |
| `libdxmt_combined.a`（DXMT iOS） | 补丁 `0012` 修改 `src/winemetal/unix/winemetal_unix.c`（挂接 Metal buffer/texture/heap 分配失败、command buffer 提交/完成回调及 `_madeira_ctl` op `40`–`43`） | 隔离树删除旧 `winemetal_unix.o` 后重编并刷新 `libdxmt_unix.a` 与 `libdxmt_combined.a` |
| `libwineserver.a`、`libwin32u_unix.a` | `#64` 未直接改动，但工作区预提交 `.a` 旧于 Build 151/152/153 源码 | 同步在隔离树重编，确保 `#58` 视角/指针、Build 152 内存通知与 Build 153 功能完整保留 |
| `arm64ec-windows/d3d11.dll`、`dxgi.dll` | 补丁 `0012` 修改 `d3d11_context_imm.cpp`、`d3d11_context_def.cpp`、`dxgi_adapter.cpp` 与 `winemetal.h`（`madeira_cs2_note` 仅在 `__cplusplus && DXMT_IOS && _WIN64` 启用）；**x86_64 CS2 运行时实际加载 `arm64ec-windows/`** | 隔离树经 `build/windows-runtime/parts/dxmt.sh` 全量 Meson 重编、执行 `winebuild --builtin` 并 `--strip-debug`，替换入包 |
| `aarch64-windows/d3d11.dll`、`dxgi.dll` | 同上（`_WIN64` 与 `DXMT_IOS=1` 均生效） | 隔离树同步重编、`winebuild --builtin` 并 `--strip-debug`，替换入包 |
| `d3d10core.dll`、`winemetal.dll`、`d3d9.dll`、`nvapi64.dll`、`madeira_d3d12.dll`、`i386-windows/*` | `winemetal.h` 仅新增 `static inline madeira_cs2_note(...)`，复用既有 `MadeiraCtl` 导出，无 ABI 或导出表变化；32 位 `i386-windows` 未定义 `_WIN64` 编译为空操作；实测隔离树重编上述 5 个其余 DXMT DLL 除 6–15 字节 PE 时间戳/build-id 外代码数据与 Build 153 完全一致 | 保持 Build 153 既有未变化 DLL，零非预期漂移 |

## 交付产物与入包证据

### 1. 交付文件与摘要

| 文件 | 字节 | SHA-256 |
| --- | ---: | --- |
| [mdeck-NewUI-FSR-Build154.ipa](../dist/native-build154/mdeck-NewUI-FSR-Build154.ipa) | 227,451,902 | `8e48532c2d7374d63e34234b7e839d76a96b95446d9fcf1b95a63ce8f9bb6f51` |
| [mdeck-NewUI-FSR-Build154.zip](../dist/native-build154/mdeck-NewUI-FSR-Build154.zip) | 224,969,195 | `8d28879155e7a7215a828deea2ca507862fb86107de259e9d326766525a12a5a` |
| [verification.json](../dist/native-build154/verification.json) | 49,506 | `09768974c86e3d38d7c39c94d0c0997e632ed7209797ecee241e5c7b72245c8a` |

### 2. 三份 Bundle 版本、UUID 与签名

| 组件 | Bundle ID | 构建 | arm64 UUID | 最低 iOS | 签名验证 |
| --- | --- | ---: | --- | ---: | --- |
| Madeira | `com.mdeck.chuan` | 154 | `D47DCD96-3590-3723-B7A5-19613038EF4A` | 17.0 | ad hoc，`--verify --deep --strict` 通过 |
| MadeiraJITHelper | `com.mdeck.chuan.JITHelper` | 154 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 | ad hoc，`--verify --deep --strict` 通过 |
| MadeiraMemoryHost | `com.mdeck.chuan.MemoryHost` | 154 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 | ad hoc，`--verify --deep --strict` 通过 |

- **权限与配置保留**：无 `embedded.mobileprovision`；主应用保留全部 4 项关键权限（`allow-jit`、`get-task-allow`、`extended-virtual-addressing`、`increased-memory-limit`）；ATS 仅对主应用保留精确 3 个大陆节点域名；186 条 `SteamDownloadRegions.json`、`BundledInstallers/*`、`Give-to-Claude-with-log-and-cfg.txt` 及全部 7 语言 `.lproj/Localizable.strings`（含简体中文新增 `CS2 崩溃诊断` 与说明译文）已核对入包。
- **双层 CRC 与一致性**：外层 ZIP 仅含 `Madeira.ipa`，ZIP 与 IPA 双层 CRC 校验通过，且 ZIP 内 `Madeira.ipa` 与独立 `mdeck-NewUI-FSR-Build154.ipa` 逐字节一致。

### 3. Windows 侧 DXMT 组件入包证据（独立解包核验）

从最终 `mdeck-NewUI-FSR-Build154.ipa` 独立解包核对（[recheck154.py](../dist/native-build154/recheck154.py) / [recheck.log](../dist/native-build154/recheck.log)）：

| IPA 内路径 | 字节 | Build 154 SHA-256 | Build 153 SHA-256（对照） | 关键入包证据 |
| --- | ---: | --- | --- | --- |
| `arm64ec-windows/d3d11.dll` | 5,234,688 | `c4ca175b7dfdad69...` | `bfb82abd5275984b...` | Wine builtin PE，保留 `DXMT_VERSION` `3d62913`，导入 `MadeiraCtl`，源对象 `d3d11_context_{imm,def}.cpp.obj` 含 `MapImpl` + `madeira_cs2_note` + `U __imp_MadeiraCtl` |
| `arm64ec-windows/dxgi.dll` | 1,634,304 | `bcfc3ccf041819f9...` | `f1471f0c64e17dc4...` | Wine builtin PE，**较 Build 153 新增 `winemetal.dll!MadeiraCtl` 导入**，源对象 `dxgi_adapter.cpp.obj` 含 `madeira_cs2_note` + `U __imp_MadeiraCtl` |
| `aarch64-windows/d3d11.dll` | 4,632,576 | `ea63b50aff948ee3...` | `da05de5b79bd2b0b...` | Wine builtin PE，保留 `DXMT_VERSION` `3d62913`，导入 `MadeiraCtl`，源对象含 `MapImpl` + `madeira_cs2_note` |
| `aarch64-windows/dxgi.dll` | 1,421,312 | `258cf6dcdf6e2b97...` | `e973748789b78706...` | Wine builtin PE，**较 Build 153 新增 `winemetal.dll!MadeiraCtl` 导入**，源对象含 `madeira_cs2_note` |

- **导入闭包与嵌套资源**：对解包后 `arm64ec-windows/`（420 个 PE 文件）与 `aarch64-windows/`（147 个 PE 文件）逐一执行架构校验与完整导入闭包检查，均为 **0 个缺失导入**；`prefix-template.tar.gz`、`x86_64-vcruntime/vcruntime140.dll`、`i386-windows/ntdll.dll`、`arm64ec-windows/xtajit64.dll`、`fonts-zh/NotoSansSC-Regular.otf` 等嵌套资源完整保留并记录摘要于 [verification.json](../dist/native-build154/verification.json)。

### 4. iOS 原生库、链接映射与二进制符号证据

- **四份隔离重建静态库**（[link-map.txt](../dist/native-build154/link-map.txt) 确认全部独占链接自 `/tmp/mdeck154/tree/app/Madeira/`）：
  - `libntdll_unix.a`（5,670,288 字节，`90c62455643d46ac...`）：确认链接新编译的 `cs2_crash.o`（`a13ff052...`）、`loader.o`（`519f0f50...`）、`process.o`（`f8ef53dc...`）、`thread.o`（`91c40e43...`）、`virtual.o`（`c8c0c883...`）、`memory_policy_ios.o`（`90647b8f...`）、`server.o`（`de5acdbc...`）。
  - `libdxmt_combined.a`（88,405,072 字节，`45feb2b3fba45426...`）：确认链接新编译的 `winemetal_unix.o`（`4628d032...`），`nm` 验证未定义引用 `_cs2_armed`、`_cs2_gpu_commit`、`_cs2_gpu_complete`、`_cs2_graphics`、`_cs2_thread_token` 及 `_madeira_mem_policy_dxmt_coordinate` 全部由主程序最终解析。
  - `libwineserver.a`（1,378,208 字节，`687be766b3e0554c...`）：确认链接 `queue.o`、`event.o`、`memory_notify_ios.o`。
  - `libwin32u_unix.a`（3,974,840 字节，`2724f9c259ed7dea...`）：确认链接 `driver.o`、`input.o`、`rawinput.o`、`message.o`。
- **主程序 `Madeira` 符号与新增标记**：独立 `nm` 与二进制检索确认全部 18 个新增 C 符号（`cs2_armed`、`cs2_arm`、`cs2_bind`、`cs2_enter`、`cs2_leave`、`cs2_end_child`、`cs2_terminate`、`cs2_alloc_failed`、`cs2_debug`、`cs2_av`、`cs2_thread_token`、`cs2_target_pid`、`cs2_snapshot_counts`、`cs2_wine_site`、`cs2_gpu_commit`、`cs2_gpu_complete`、`cs2_graphics`、`ios_cs2_child_boot`）、Swift 符号 `cs2DiagnosticFlags`、新增 `[cs2-crash]` 全部模板与签名字符串（`env.MADEIRA_CS2_CRASH_DIAG`、`render-candidate`、`tier0-candidate`、`rendersystemdx11.dll`、`tier0.dll`、`wine-unhandled`、`wine-second-chance` 等）以及 Build 153/152/`#58`/150/149 全部既有符号与标记均已实际入包。

## 离线测试结果与验证边界

### 主机离线已验证（0 新增失败）

- **`#64` 诊断、图形、迁移与目录专项（全部通过）**：
  - [cs2-diagnostics.log](../dist/native-build154/cs2-diagnostics.log)（`check-cs2-diagnostics.py`）：通过真实 `Winios.m` / `MadeiraFrameGen.m` / `cs2_crash.c` / `virtual_ios.c` / `process_ios.c` 生产代码，覆盖 `render-candidate` 与 `tier0-candidate` 两种合成签名、`other-module`、`render-other-rva`、`different-version`、非目标进程/同异常码隔离、正常退出与重入、停顿/恢复、隐私字段排除、10,000 次冲突与 25 秒有界时间线限频回放。
  - [cs2-graphics.log](../dist/native-build154/cs2-graphics.log)（`check-cs2-graphics.py`）：在临时副本连续两次应用完整 12 个补丁并逆序彻底还原（`diff -qr` 为空），ASan+UBSan 验证即时/延迟上下文 `Map` 返回值与 `pData` 保持、预期 `DXGI_ERROR_WAS_STILL_DRAWING` 排除、nil/失败计数、DXGI 预算字节透传及开/关态。
  - [host-unified-settings.log](../dist/native-build154/host-unified-settings.log)（`check-unified-settings.py`）：验证 `env.MADEIRA_CS2_CRASH_DIAG` 新装默认 `0`、153 → 154 增量迁移（空缺/注释/显式 `0`/`1`/非法值/空值/CRLF/游戏分区保留）、重升幂等、独立启用（flag `2`）及与 `env.MADEIRA_CS2_DIAG` 共存（flag `3`）。
  - [host-config-catalog.log](../dist/native-build154/host-config-catalog.log)（`check-config-catalog.py`）：验证 `ConfigCatalog.generated.swift` 与生成器一致。
- **既有专项全通（[targeted-results.log](../dist/native-build154/targeted-results.log) 16/16）**：除上述 2 项外，`steam-launcher-swap`、`memory-management`、`dead-reclaim`、`donor-pool`、`avail-phys`、`cs2-wine`、`cs2-look`、`desktop-button-click`、`steam-library-full`（11 阶段 ASan + 20 行许可对照 + 4 行授权对照与 Build 147/151 一致）、`steam-alloc-stats`、`image-reload`、`child-ntdll-alias`、`rtcs-cap`、`dxmt-d3d11-latency` 全部通过。
- **渲染五项（[render-results.log](../dist/native-build154/render-results.log) 5/5）**：`framegen`、`fsr1`、`vrr`、`overlay-frame-times`、`metallayer-abi` 全部通过，结果与 Build 151/153 逐字节一致。
- **主机批量与额外回归（全部失败项均为既有基线，零新增失败）**：
  - [host-final.log](../dist/native-build154/host-final.log) **40/43**（含 11 阶段 `steam-library-full` 为 **41/44**），与 Build 149/153 逐字节一致；3 项既有失败（`dock-start-program`、`library-zoom`、`library-sections`）日志与 Build 148/149 逐字节一致。（注：首次与 `xcodebuild` 并行执行时 `steam-loading-artwork` 偶发 `SwiftUIMacros` 插件加载冲突，独立复跑即通过，见 [host-steam-loading-artwork.log](../dist/native-build154/host-steam-loading-artwork.log)。）
  - [extra-final.log](../dist/native-build154/extra-final.log) **11/13**，与 Build 151/153 结果一致；2 项既有失败为 `localization`（全部 **3,749** 条格式检查通过，较 Build 153 的 3,747 条精确增加本次 2 条中文译文，仍仅缺历史旧启动文案 1 条）与 `direct-client`（缺 8 项历史测试桩声明）。
  - 另原样复核两项 macOS 既有脚本：[swap-coverage.log](../dist/native-build154/swap-coverage.log)（沿袭 Build 152/153 的 macOS `ios_donor_system_free` 重定义旧问题）与 [claude-help-guide.log](../dist/native-build154/claude-help-guide.log)（与 Build 153 逐字节一致）。
- **类型、工程与仓库洁净度**：
  - 全量 157 份 Swift 文件 iOS arm64 类型检查（[typecheck.log](../dist/native-build154/typecheck.log)）通过，维持既有 19 条警告（与 Build 153 完全一致，0 新增）；[deck-startup-typecheck.log](../dist/native-build154/deck-startup-typecheck.log) 通过；`xcodebuild.log` 对全部 `#64` 文件 0 新增警告。
  - `plutil -lint` 检查 `project.pbxproj` 与 3 份 `Info.plist` 全部 `OK`；`git diff --check` 为空；`git submodule status --recursive` 与 `.git/mdeck-build149/submodules148.recursive` 逐字节一致（4 个子模块 0 脏改）。

### 限制与仍需 iPad 实机验证项

- 本次仅完成主机离线构建、合成回归与解包验证，**未在 iPad 真机安装、签名运行或进入真实 Steam/CS2 对局**。
- 实机上 `arm64ec-windows/d3d11.dll` 与 `dxgi.dll` 在真实 CS2 启动与长时间对局中调用 `MadeiraCtl`（op `40`–`43`）的真实开销、采样周期稳定性、帧率/功耗对比，以及真实偶发 `0xC0000005` 闪退时能否稳定捕获 `[cs2-crash] history`、`resources`、`last_failure` 与准确模块/RVA 签名，均须实机确认。
- 若宿主进程本身被 iPadOS Jetsam 直接终止、主线程长时间阻塞或缺少子进程登记，完整退出回放可能缺失，此时以已落盘的 5 秒心跳简报为准。

## 最短 iPad 验收与回滚步骤

1. **同配置覆盖安装**：按与 Build 153 相同的签名、容器、JIT 与权限重签覆盖安装 `mdeck-NewUI-FSR-Build154.ipa`（不卸载、不删目录），保持原有画质、插帧、内存、TSO 与后台 Steam 虚拟内存设置不变。
2. **默认关闭基线检查**：先确认 `env.MADEIRA_CS2_CRASH_DIAG = 0`（从 153 升级应自动补缺并保持 `0`），经 Steam 启动 CS2（730）或任意其他游戏并退出，检查 `Documents/madeira-log.txt` 确认**无** `[cs2-crash]` 标签；若只开旧开关 `env.MADEIRA_CS2_DIAG = 1`，确认 `[cs2-diag]` 仍正常。
3. **开启崩溃诊断与正常重入验证**：在「所有设置」搜索 **「CS2 崩溃诊断」** 开启（或在 `madeira.cfg` 全局段设为 `env.MADEIRA_CS2_CRASH_DIAG = 1`），彻底结束会话后经游戏库由 Steam 客户端启动 CS2（730）：
   - 在 `madeira-log.txt` 搜索 `[cs2-crash]`，确认出现 `enabled=1 app=730 ... source=wine-child`、5 秒 `heartbeat`、`resources`（含 `gpu_commit`、`dxgi_queries`、`budget_mib`）以及退出 `summary`（`result=normal`）。
   - 正常退出后再启动一次，确认 `session`、`pid` 与累计计数重新开始；如自然复现偶发闪退，保存该次会话 `[cs2-crash]` 的 `history`、`resources`、`summary` 和 `last_failure` 行供对照。
4. **关闭开关或版本回滚**：关闭「CS2 崩溃诊断」（或设为 `0` / 删除该行）并重启会话即可停止输出；如需版本回退，退出应用后以相同签名与容器覆盖安装 [Build 153 IPA](../dist/native-build153/mdeck-NewUI-FSR-Build153.ipa)（SHA-256 `9a2337649bb9ac82d01fcf3c97866d4b09ac32cdb8d2aa5392fc381e669515b0`），不卸载、不删目录。
