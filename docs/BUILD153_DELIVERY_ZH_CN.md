# mdeck Build 153 · Steam 外层启动后台客户端优先使用虚拟内存

2026 年 12 月 13 日，分支 `codex/droiddeck-ui`，基线 `9b24e717`（Build 152）。已完成源码修改、全量离线回归、隔离树原生依赖重建、Xcode-beta 完整构建、本地 ad hoc 打包重签与独立解包复核。**未在 iPad 实机或真实 Steam/CS2 对局中运行**。完整保留 [150 窗口恢复](BUILD150_DELIVERY_ZH_CN.md)、[151 视角与指针](BUILD151_DELIVERY_ZH_CN.md)、[152 内存通知与自适应管理及 `#58` 跨屏修复](BUILD152_DELIVERY_ZH_CN.md) 以及全部历史产物（`dist/native-build152` 等）。未接触真实账号、设备、真实配置或游戏文件，未更改 Steam 许可/下载逻辑，未脏改任何子模块，未提交、推送、发布或装机。

> [!IMPORTANT]
> 本次构建**不声称所有 Steam 客户端数据都能落盘，也不保证实机一定达到特定幅度的物理内存节省或性能提升**。日志与快照中统计的是**映射字节（`file_mapped_kb` / `donor_fallback_kb` / `anon_fallback_kb`）**，明确标记 `(mapped_only_not_resident_savings)`，与 iPadOS 内核真实驻留页（RSS / `phys_footprint`）或实际节省量不同。下文严格区分「主机离线已验证项」与「仍需 iPad 实机验证项」。

## 启用入口、配置与默认值

- **图形界面入口**：**设置 → Steam 设置 → Steam 游戏设置 → 启动 → 后台 Steam 虚拟内存**
  - **后台 Steam 客户端优先使用虚拟内存**（对应全局 `steam-launcher-swap`，默认开启 `1`）。
  - **后台 Steam 虚拟内存块门槛**（对应全局 `steam-launcher-swap-min-mb`，默认 `1 MB`，界面提供 `1 / 2 / 4 / 8 / 16 / 32 / 64 MB`，配置文件自动限幅 `1..64 MB`）。
- **配置文件入口**（`madeira.cfg` 全局段）：
  - `steam-launcher-swap = 1`（仅在从 mdeck 游戏库携带有效 `steamClientAppID` 通过 Steam 外层启动游戏时生效；设为 `0` 即时回滚到 Build 152 行为）。
  - `steam-launcher-swap-min-mb = 1`（仅限上述后台 Steam 客户端私有可写数据块的文件后备门槛，**不改变**全局游戏 `swap-min-mb` 默认 `8 MB`）。
- **152 → 153 增量迁移**：仅在 [MadeiraConfig.swift](../app/Madeira/MadeiraConfig.swift) 的 `defaultAdditions` 追加 `introducedIn: 153` 全局默认项 `steam-launcher-swap = 1`。保留旧配置、BOM/CRLF、注释、显式 `0` 禁用、已有自定义阈值、显式 `swap-x64`、画质选项与分游戏配置；同版重复启动与降级重升均保持幂等。

## 生效范围、进程边界与安全回退

### 1. 严格显式会话路由（不依赖命令行字符串或前台窗口）

- [SteamClient.swift](../app/Madeira/SteamClient.swift) 新增类型化判定 `SteamClient.launcherSwapSession(for:)`：
  - **仅当** `entry != nil`、`SteamClient.owns(entry)`、`entry.id == SteamClient.clientID`、`entry.desktop != true`、`entry.steamAppID == nil`、携带有效 `steamClientAppID`（`1..<UInt32.max`）且 `relativePath` 精确匹配标准安装路径 `Program Files/Steam Client/steam.exe` 或 `Program Files/Steam Client32/steam.exe` 时返回会话路由 `(appID, clientWindowsDir)`。
  - **绝不**通过 `-silent` / `-applaunch` 字符串或当前前台窗口猜测。
  - 单独打开 Steam、从 Steam 客户端内点击游戏、直接启动 EXE、安装器、桌面模式、Madeira Dock、非 Steam 游戏以及开发者界面（`profile == nil`）一律保持 `inactive`（原行为不变）。
- [ContentView.swift](../app/Madeira/ContentView.swift)、[Library.swift](../app/Madeira/Library.swift) 与 [WineProcessBridge.h](../app/Madeira/WineProcessBridge.h) / [WineProcessBridge.m](../app/Madeira/WineProcessBridge.m) 通过显式原生桥接函数 `wine_steam_launcher_session_configure()` / `wine_steam_launcher_session_clear()` 在启动 Wine 前传递会话状态，并在退出、JIT 未就绪、JIT 池失败、`wineserver` 未就绪、`socketpair`/`pthread_create` 失败、`MADEIRA_ARGS` 异常、`LibraryModel.finish()` 和会话重入时完整清理。

### 2. 精确进程归属、ABA 防复用与既有保护边界

- **最早身份确认即生效**：[loader_ios.c](../build/ntdll-unix/loader_ios.c) 在主进程 `start_main_thread` 与子进程 `wine_ios_child_main` 完成 `unix_init_startup_info()` 和 `ios_dead_reclaim_register_peb()` 后、**尚未加载 `ntdll` 与 guest 执行前**即注册 `(peb, peb_gen, ImagePathName)`，使主客户端 `steam.exe` 从最早可确认身份起即可优先使用 `madeira-swap.bin`，不等待游戏启动完成。
- **规范路径白名单与防误伤**：[memory_policy_ios.c](../build/ntdll-unix/memory_policy_ios.c) 拒绝相对路径、UNC/设备路径、`..`/`.`、尾部点/空格、NTFS ADS 冒号、非 ASCII 同形字、目录前缀碰撞（如 `Steam Client2`）、Madeira Dock 路径（`Program Files (x86)\Steam`）及 `steamapps\` 内任何游戏/同名 `steam.exe`：
  - `main`：`steam.exe`
  - `service`：`bin\steamservice.exe`、`steamservice.exe` 及 Common Files 标准 `steamservice.exe`
  - `webhelper`：`bin\cef\cef.win64\steamwebhelper.exe`、`cef.win7`、`cef.win7x64`（同时完整保留现有 `ios_swap_browser()` `file_only` 与 CEF 启动/回收机制）
  - `aux`：已核对的 Steam 客户端辅助工具（`steamerrorreporter*.exe`、`gameoverlayui*.exe`、`steamsysinfo.exe`、`writeminidump.exe`、`bin\steam_monitor.exe`、`bin\*driverquery*.exe`、`bin\hardwareupdater\hardwareupdater.exe`、`bin\secure_desktop_capture.exe`、`bin\steamxboxutil*.exe`、`bin\fossilize-replay*.exe`）。
  - 子进程游戏（如 `cs2.exe`）与系统进程均归类为 `none`，**不会继承**父进程策略。
- **所有权与 ABA 校验**：[virtual_ios.c](../build/ntdll-unix/virtual_ios.c) 新增 `ios_dead_reclaim_peb_gen()`，在每次提交/保留判断时同时核对当前线程 PEB、`peb_gen` 与 `view->owner_peb == cur_peb && view->owner_gen == cur_gen`，避免跨进程视图、外来线程或 PEB 虚拟地址复用（ABA）误判；进程退出时在 `loader_ios.c`（`ios_proc_ident_release`）、`server_ios.c`（`process_exit_wrapper` / `ios_end_child_process_sync`）与 `process_ios.c`（CEF 退休与 `NtTerminateProcess`）多点立即注销。
- **覆盖边界与安全保护**：
  - 即使显式设置 `swap-x64 = 1`，也**仅**对上述活跃会话内经验证的后台 Steam 客户端 64 位合格数据块覆写为文件后备优先；全局 `swap-x64`、游戏自身策略、Build 152 `memory-auto`、Windows 内存通知与 `#58` 鼠标跨屏完全保留。
  - **不改变 32 位安全边界**：命中 `ios_wow_window_covering()`（WoW64 32 位窗口）的分配一律维持原有 `swap-wow64` 策略，不送往交换文件。
  - **保留关键映射保护、不强搬活跃页**：仅覆盖新的私有可写提交/保留，跳过 `VPROT_EXEC`、`VPROT_GUARD`、`VPROT_WRITECOPY`、`VPROT_WRITEWATCH`、只读页、`SEC_IMAGE`、`SEC_FILE`、`SEC_RESERVE`、`VPROT_SYSTEM`、`VPROT_PLACEHOLDER`、`VPROT_ARM64EC`、FEX/JIT 区域、`IOS_VIEW_TEB` / `IOS_VIEW_THREAD_STACK` / `IOS_VIEW_JIT_ALIASED` / `IOS_VIEW_WOW_CPU` / `IOS_VIEW_QUARANTINED` / `IOS_VIEW_DEAD_ADVISED` 以及已重叠活跃 extent。
  - **磁盘/额度保护与安全回退**：`fstat` 与 `fstatvfs` 结果按 500 ms TTL 缓存（避免高频系统调用）；保留 `min(swap_cap/8, 256 MB)` 交换文件额度余量与 `max(len + 512 MB, 1024 MB)` 磁盘可用空间余量。无交换文件（`swap-mb = 0`）时绝不强开；仅内存池（`donor-only`）、空间/额度不足、文件已满、映射失败或身份不确定时安全回退——其中低于全局 `swap-min-mb` 的 Steam 小块（`1..8 MB`）在文件拒收时留在匿名内存，绝不反抢前台游戏的 Donor RAM；`>= 8 MB` 块在非浏览器角色下可安全回退到 Donor RAM 或匿名内存，`steamwebhelper.exe` 始终维持浏览器 `file_only` 规则。

## 限频脱敏日志判据

所有 `[steam-swap]` 日志均限频、脱敏（不输出用户目录、账号、登录令牌、游戏路径或命令行）：

- `[steam-swap] session route=library-client app_id=<id> enabled=0|1 min_mb=<N>`：确认由 mdeck 游戏库显式路由激活及当前开关/阈值。
- `[steam-swap] backing route=library-client app_id=<id> mode=file-ready|donor-only|no-file swap_cap_mb=<N> donor_pool_mb=<N>`：确认交换文件就绪或回退原因。
- `[steam-swap] proc-register role=main|service|webhelper|aux route=library-client app_id=<id> ...`：确认后台 Steam 进程身份注册。
- `[steam-swap] event ... role=<role> outcome=file-backed|donor-fallback|anon-fallback reason=<reason> req_kb=... file_mapped_kb=... donor_fallback_kb=... anon_fallback_kb=... (mapped_only_not_resident_savings) roles_file_kb=main:...,svc:...,web:...,aux:...`：限频统计各角色映射/回退字节与原因（显式区分映射统计与真实驻留/节省量）。
- `[steam-swap] session-end ... (mapped_only_not_resident_savings)`：会话清理时输出最终汇总。

## 交付产物与独立复核

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [IPA](../dist/native-build153/mdeck-NewUI-FSR-Build153.ipa) | 227,442,307 | `9a2337649bb9ac82d01fcf3c97866d4b09ac32cdb8d2aa5392fc381e669515b0` |
| [ZIP](../dist/native-build153/mdeck-NewUI-FSR-Build153.zip) | 224,960,285 | `99daca61f3f06c163703533166eedc971150e5bcc999c6581572a7b5be4fc092` |
| [verification.json](../dist/native-build153/verification.json) | 41,709 | `9f74abeb5685e456e4e8f990d8bfbf39b72022b9b1ea9f7e84895776f781f8bc` |

| 组件 | 构建 | arm64 UUID | 最低 iOS |
|---|---:|---|---:|
| Madeira | 153 | `7906D88D-8F88-3177-B96D-3AC516979AB1` | 17.0 |
| MadeiraJITHelper | 153 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 153 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

- **隔离原生库重建**（[native153.py](../dist/native-build153/native153.py) 于 `/tmp/mdeck153/tree` 执行，主仓库 4 个子模块保持 0 脏改）：
  - `libntdll_unix.a`（5,655,696 字节，`a2b71b5616ee3e03...`）：确认链接更新后的 `memory_policy_ios.o`（`90647b8f...`）、`virtual.o`（`7bad1f1d...`）、`loader.o`（`4b701fdb...`）、`server.o`（`de5acdbc...`）、`process.o`（`de2dba95...`）。
  - `libwineserver.a`（1,378,208 字节，`1781647d67ee276f...`）：确认链接 `queue.o`、`event.o`、`memory_notify_ios.o`。
  - `libwin32u_unix.a`（3,974,840 字节，`c0befe2fa18e444d...`）：确认链接 `driver.o`、`input.o`、`rawinput.o`、`message.o`。
  - `libdxmt_combined.a`（88,403,552 字节，`d1fe05eb6ac8f1f5...`）：确认链接 `winemetal_unix.o`（`2e57d7bd...`）。
- **独立解包核验**（[recheck153.py](../dist/native-build153/recheck153.py) / [recheck.log](../dist/native-build153/recheck.log)）：两层 ZIP/IPA CRC 通过，ZIP 仅含 `Madeira.ipa` 且与外层 IPA 逐字节一致；三份 bundle 均为 `CFBundleVersion = 153`、本地 ad hoc 签名且全部通过 `codesign --verify --deep --strict`，无 `embedded.mobileprovision`；核对 UUID、ATS、186 区域、Steam 资源、全部新增 Build 153 中文译文与符号、`#58` 与 Build 152 符号及链接映射（[link-map.txt](../dist/native-build153/link-map.txt)）全部一致。

## 离线验证与待真机验证边界

### 主机离线已验证

- **Build 153 Steam 后台虚拟内存专项**（[check-steam-launcher-swap.py](../tests/host/check-steam-launcher-swap.py) / [steam-launcher-swap.log](../dist/native-build153/steam-launcher-swap.log)）：
  - **A 组（ASan + UBSan 真实 `memory_policy_ios.c`）**：验证 UTF-8/UTF-16 规范路径分类、防伪造/前缀碰撞/遍历/Dock/同形字/游戏目录拦截、PEB 注册/注销/ABA 复用、`steam-launcher-swap = 0` 回滚、`steam-launcher-swap-min-mb`（`1..64 MB`）限幅、磁盘/额度/32 位/无文件/仅内存池守卫与脱敏限频日志。
  - **B 组（ASan + UBSan 真实生产 `virtual_ios.c` swap-tier core `-DWINE_IOS` + 真实 `mmap` / 稀疏文件 / `F_PUNCHHOLE` + 模拟 Donor 池）**：验证命中（`steam.exe`、`steamservice.exe`、`steamwebhelper.exe`、`aux` 从 t=0 优先走交换文件）、显式 `swap-x64 = 1` 仅对后台 Steam 覆写而子进程 `cs2.exe` 不继承且仍优先 Donor RAM + 保持 8 MB 全局门槛、`memory-auto = 1` 协同、32 位 WoW64 边界不变、浏览器 `file_only` 保留、受保护视图（EXEC/GUARD/SEC_IMAGE/SEC_FILE/TEB/栈/FEX/JIT/跨进程/活跃重叠）不被触碰、磁盘/额度/文件满/仅内存池/无文件/`mmap` 失败安全回退、会话重置与多轮分配/写入/读回/打洞释放数据完整性校验。
  - **C 组（生产 Swift 路由与 152 → 153 迁移）**：验证 `SteamClient.launcherSwapSession(for:)` 全部正反路由矩阵、新装与 152 → 153 增量迁移（BOM/CRLF/注释/显式 `0`/自定义阈值/分游戏段保留）、重复升级幂等、降级重升不重注入、回滚及全链路源码接线。
- **既有专项全通**（[targeted-results.log](../dist/native-build153/targeted-results.log) **9/9**）：`check-steam-launcher-swap.py`、`check-memory-management.py`、`check-dead-reclaim.py`（含 `virtual_ios.c` / `loader_ios.c` iOS arm64 编译核验）、`check-donor-pool.py`、`check-avail-phys.py`、`check-cs2-wine.py`、`check-cs2-look.py`、`check-desktop-button-click.py`、`check-steam-library.py`（11 阶段 ASan + 20 行许可对照 + 4 行授权对照）。
- **渲染五项**：[render-results.log](../dist/native-build153/render-results.log) **5/5** 全通过（`framegen`、`fsr1`、`vrr`、`overlay-frame-times`、`metallayer-abi`）。
- **主机批量与额外回归**（不放宽旧断言，失败项与 Build 152 基线完全一致，零新增失败）：
  - [主机批量](../dist/native-build153/host-final.log) **40/43** + 11 阶段 `check-steam-library.py` = **41/44**；3 项既有失败（`dock-start-program`、`library-zoom`、`library-sections`）输出与 Build 149 / 151 / 152 逐字节一致。
  - [额外回归](../dist/native-build153/extra-final.log) **11/13**；2 项既有失败（`localization` 缺历史旧启动文案 1 条，本次新增全部 8 条中文译文与全部 3,747 条格式检查均通过；`direct-client` 缺 8 项历史测试桩声明）与 Build 151 / 152 一致。
  - 另按原样记录两项 macOS 既有脚本状态：`check-swap-coverage.py`（[swap-coverage.log](../dist/native-build153/swap-coverage.log) 在 macOS 上沿袭 Build 152 的 `__APPLE__` `ios_donor_system_free` 重定义旧问题，真实生产 `virtual_ios.c` swap-tier core 已由本次新增的 `check-steam-launcher-swap.py` B 组实测覆盖）；`check-claude-help-guide.py`（[claude-help-guide.log](../dist/native-build153/claude-help-guide.log) 指南正文、ASCII、76 列与新配置键检查全部通过，仅剩 2 项与本次无关的历史 UI 分享入口断言）。
- **类型、原生语法与工程**：157 份 Swift 文件 iOS 类型检查（[typecheck.log](../dist/native-build153/typecheck.log)）通过且维持既有 19 条警告（0 新增）；`WineProcessBridge.m` iOS arm64 语法检查通过；`project.pbxproj` 6 处 `CURRENT_PROJECT_VERSION` 均为 `153`；`git diff --check` 为空，4 个子模块 0 脏改。

### 仍需 iPad 实机验证项

- 真机通过 mdeck 游戏库外层启动 Steam 游戏（如 CS2）时，真实 `steam.exe` / `steamservice.exe` / `steamwebhelper.exe` 在不同启动阶段可进入交换文件的私有块比例、实际 `phys_footprint` 变化与前台游戏 Donor RAM 实际剩余量。
- 后台 Steam 客户端私有块落盘后在 iPadOS APFS 上的真实换入/换出延迟，以及开启 `steam-launcher-swap-min-mb = 1` 对 Steam 静默拉起游戏速度与游戏内覆盖层响应的实际影响。
- 与 `memory-auto = 1`、高负载长对局及多轮退出重进在真机上的长时间稳定性与无回归验证。

## 最短真机 A/B 复测与回滚步骤

1. **同配置覆盖安装**：按与 Build 152 相同的签名、容器、JIT 与权限重签覆盖安装 Build 153，不卸载、不删目录，保持 `swap-mb`、`donor-pool-mb`、`swap-x64`、画质及游戏设置不变。
2. **A 组（开启，Build 153 默认 `steam-launcher-swap = 1`、`steam-launcher-swap-min-mb = 1`）**：
   - 从 **mdeck 游戏库** 点击一款 Steam 游戏（如 CS2）经 Steam 客户端启动并进入同一场景，保存会话日志 `madeira-log.txt`。
   - 检查日志中出现 `[steam-swap] session route=library-client ... enabled=1 min_mb=1`、`[steam-swap] backing ... mode=file-ready`、`[steam-swap] proc-register role=main|service|webhelper` 与 `[steam-swap] event ... file_mapped_kb=... (mapped_only_not_resident_savings)`，同时对照 `[swap] ml1150 donor pool` 与 `phys_footprint`；另单独打开一次“启动 Steam”确认**不**触发 `[steam-swap] session route=library-client`。
3. **B 组（关闭对照 / 即时回滚）**：
   - 在 **设置 → Steam 设置 → Steam 游戏设置 → 启动 → 后台 Steam 虚拟内存** 关闭开关（或在 `madeira.cfg` 设为 `steam-launcher-swap = 0`），彻底结束会话后按相同步骤重测同一游戏并对比日志。
   - **版本回滚**：如需回退应用版本，退出应用后以相同签名、容器和权限覆盖安装 [Build 152 IPA](../dist/native-build152/mdeck-NewUI-FSR-Build152.ipa)（SHA-256 `0844955e2cd4f9ee5f83720fcde045cba93d9657ecca4b7bd6bdd1c7567f0ed2`），不卸载、不删目录。
