# mdeck Build 152 · Windows 内存通知、自适应内存管理与 CS2 手动捕获跨屏修复

2026 年 12 月 13 日，分支 `codex/droiddeck-ui`，基线 `9be5312c`（Build 151）。已完成隔离原生库重建、Xcode-beta 完整构建、本地 ad hoc 打包重签、独立解包核验与主机离线回归。**未在 iPad 实机或真实 CS2 对局中运行**。保留 [150 窗口恢复](BUILD150_DELIVERY_ZH_CN.md)、[151 视角与指针](BUILD151_DELIVERY_ZH_CN.md)及 [CS2 诊断开关](CS2_DIAGNOSTICS_ZH_CN.md)，同时将已在工作区的 `#58` CS2 手动捕获跨屏修复一并构建入包。没有修改游戏文件、没有接触真实账号或设备、没有脏改任何子模块，也没有安装或发布。

> [!IMPORTANT]
> 本次构建**不声称能治愈 `0x4A74E` 崩溃，也不保证在实机上一定节省特定容量的内存**；同样**不假定 CS2 或其他 Windows 应用必然查询或订阅 Windows 内存通知**。以下区分「主机离线已验证项」与「仍需 iPad 实机验证的未知项」。

## 启用入口与默认策略

- **图形界面入口**：**设置 → 内存与同步 → 自适应内存管理**（默认关闭 `0`）。
  - 配套参数：**目标可用内存余量**（`memory-target-free-mb`，默认 `1024 MB`，界面可选 `512`–`2048 MB`，配置文件支持 `256`–`4096 MB`）与 **恢复冷却时间**（`memory-recovery-seconds`，默认 `20 秒`，界面可选 `10`–`60 秒`，配置文件支持 `5`–`120 秒`）。
- **配置文件入口**（`madeira.cfg`）：
  - `memory-auto = 0`（设为 `1` 开启自适应内存管理；默认关闭以保持保守与可回滚）
  - `memory-target-free-mb = 1024`
  - `memory-recovery-seconds = 20`
- **151 → 152 增量迁移**：仅在 `MadeiraConfig.swift` 新增 `introducedIn: 152` 的全局默认项 `memory-auto = 0`，**不重置任何旧配置、画质选项、显式 `avail-phys` 或 `swap-x64` 策略**，升级保持幂等。
- **关闭状态行为**：`memory-auto = 0` 时，不自动改写 `avail-phys`、不做 64 位自适应交换引导、不收紧 DXMT 额外预算、不启用自适应 GPU 缓存冷却改写；但 wineserver 的标准 Windows 内存通知事件仍保持独立工作（不依赖共享内存池是否开启）。

## 依据、实现与边界

### 1. 标准 Windows 内存通知（独立于共享内存池）

- **单点压力监控**：[DonorPool.m](../app/Madeira/DonorPool.m) 新增 `MadeiraMemoryPressureMonitorStart()`（`dispatch_once` 单例），统一监听 `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`（normal/warn/critical）、`UIApplicationDidReceiveMemoryWarningNotification` 及 1 Hz `os_proc_available_memory()` 周期采样，并由 [WineProcessBridge.m](../app/Madeira/WineProcessBridge.m) 在会话启动时无条件初始化，**独立于共享内存池启用与否**，避免重复注册系统警告监听。
- **wineserver 线程归属与互斥恢复**：[memory_notify_ios.c](../build/wineserver/memory_notify_ios.c) 在 [main_ios.c](../build/wineserver/main_ios.c) 的 `init_directories()` 之后获取 `wine/server/directory.c` 创建的常驻内核事件 `\KernelObjects\LowMemoryCondition` 与 `\KernelObjects\HighMemoryCondition`；异步压力回调仅更新无锁策略状态并通过 `ios_wineserver_wake()` 唤醒 [fd_ios.c](../build/wineserver/fd_ios.c) 的主循环，**所有 `set_event()` / `reset_event()` 仅在 wineserver 线程内执行**。切换时严格先重置另一事件再置位目标事件，保证低/中性/充足三态语义互斥且可恢复；会话重启时通过 [WineServerBridge.m](../app/Madeira/WineServerBridge.m) 重置停止标志并安全退出重入。
- **可观测应用查询/订阅证据与局限**：通过本地包装 [event_ios.c](../build/wineserver/event_ios.c)（零改动 `wine` 子模块）统计并限频记录 Windows 侧对 `LowMemoryCondition` / `HighMemoryCondition` 的 `open`、`query`、`inproc-bind` 和服务端 `wait` 次数。**明确局限**：若应用改经 `madsync`/fastsync 用户态路径轮询或等待已绑定的事件单元，wineserver 仅能记录首次打开与绑定（`open`/`bind`），后续纯用户态等待次数不可直接从服务端观察；已在日志首条明确输出该局限。

### 2. 保守、可回滚的自适应内存管理

- **状态机与防抖/防陈旧锁死**：[madeira_mem_policy.h](../build/madeira_mem_policy.h) 与 [memory_policy_ios.c](../build/ntdll-unix/memory_policy_ios.c) 综合 iPadOS 压力等级、`os_proc_available_memory()` 有效余量与 `memory-recovery-seconds` 冷却窗口：
  - 参照脱敏日志 145（余量约 `1586 MiB` 时连续 34 次 CRITICAL，之后长时间无新通知）：采用滞回水位（低水位默认取目标余量下界、高水位默认取充足上界）、压力/余量冲突处理与陈旧 CRITICAL 衰减机制，避免高频抖动或一次旧通知把状态永久锁死在 `LOW`。
  - 无效读数（如 `os_proc_available_memory() == 0`）或极低余量（≤ `256 MB`）均有安全边界保护，不会错误判定为充足。
- **可用内存联动（`avail-phys` / `GlobalMemoryStatusEx`）**：[virtual_ios.c](../build/ntdll-unix/virtual_ios.c) 在 `memory-auto = 1` 且用户未显式配置 `avail-phys` 时，联动实时有效进程可用量（在常规物理内存边界内，不误报物理内存）；若用户显式设置了 `avail-phys`，始终完全保留用户值。
- **64 位新增分配有界调节**：在 `memory-auto = 1` 且用户未显式锁死 `swap-x64` 时，正常状态保持原路径以保留启动速度和热数据；压力升高时仅对适合的新增 64 位分配在 Donor RAM 与交换文件间按字节预算与比例做有界引导（默认 `64 MB` 软预算步进、1 GiB 磁盘剩余空间 `fstatvfs` 保护、不强搬活跃页、保留 32 位兼容、无 donor/磁盘不足/单独文件或池模式自动回退）。
- **DXMT 动态预算协调**：新增 [0011-adaptive-memory-budget.patch](../build/dxmt-patches/0011-adaptive-memory-budget.patch)（零改动 `dxmt` 子模块），在 `vram-trim-mb > 0` 时调用 `madeira_mem_policy_dxmt_coordinate()`，采用 `max` 合并已有 footprint/donor 超额与自适应余量缺口，避免重复叠加扣减，保留 `768 MB` 下限与基础预算上限，不修改物理内存上报。
- **GPU 可重建缓存与插帧/超分冷却节流**：[MadeiraFrameGen.m](../app/Madeira/Winios/MadeiraFrameGen.m)、[MadeiraVRR.m](../app/Madeira/Winios/MadeiraVRR.m)、[MadeiraFSR1.m](../app/Madeira/Winios/MadeiraFSR1.m) 在统一监控接管 UIKit 内存警告时不再重复注册观察者；参照脱敏日志 137（反复内存警告导致持续释放插帧资源并伴随 Metal 错误），开启 `memory-auto = 1` 后对重复警告回收按恢复冷却节流，保护 VRR 活跃 pass（`activePasses.count == 0`）与 FSR 在用资源不被提前释放，低内存恢复冷却结束前暂缓立即重建插帧缓存，且**不持久更改任何图形或画质设置**。

### 3. `#58` CS2 手动捕获跨屏修复（一并入包）

- 保留并完整链接已在工作区的 `#58` 修复：[cs2_motion.h](../build/cs2_motion.h)、[input_ios.c](../build/win32u-unix/input_ios.c)、[rawinput_ios.c](../build/win32u-unix/rawinput_ios.c)、[message_ios.c](../build/win32u-unix/message_ios.c)、[driver_ios.c](../build/win32u-unix/driver_ios.c)、[queue_ios.c](../build/wineserver/queue_ios.c)、[Winios.m](../app/Madeira/Winios/Winios.m)、[HardwareInput.swift](../app/Madeira/HardwareInput.swift)、[ContentView.swift](../app/Madeira/ContentView.swift)、[GestureZones.swift](../app/Madeira/GestureZones.swift)。
- 仅对有效的 CS2 手动捕获请求附捕获编号；传统 `WM_MOUSEMOVE`/`GetCursorPos` 从捕获前位置累计位移且不因桌面边缘截断，原始输入沿用前台进程注册与目标，`NOLEGACY` 与普通鼠标/菜单语义保持不变，并补齐 `[cs2-diag] input` 链路累计计数。

## 日志判据

所有新增日志均限频、脱敏（不记录账号、路径敏感段、坐标或键值）：

- `[win-mem-notify]`:
  - `init ...` / `limits: server tracks open/query/inproc-bind/server-wait; ...`：确认 wineserver 已接管 `LowMemoryCondition`/`HighMemoryCondition` 并说明观测边界。
  - `state=HIGH|NEUTRAL|LOW->... low=0|1 high=0|1 source=... pressure=... avail_mb=... obs=open(...)/query(...)/bind(...)/wait(...)`：确认三态切换、互斥与恢复；观察 `obs=` 中应用是否实际打开/查询/绑定/等待通知。
  - `app-subscribe event=LowMemoryCondition|HighMemoryCondition count=...`：记录应用首次或周期性订阅证据。
- `[mem-auto]`:
  - `session auto=0|1 target_free_mb=... recovery_s=... state=... avail_mb=... avail_phys_explicit=0|1 swap_x64_explicit=0|1`：确认本次会话实际生效的配置与显式覆盖保留情况。
  - `action=state-change ...`：状态机依据压力与余量切换。
  - `action=x64-steer ...` / `action=x64-steer-fallback ...`：64 位分配有界引导生效，或因磁盘空间/模式/显式配置回退。
  - `action=dxmt-budget ...`：DXMT 动态预算协调触发及调整后预算（对照原有 `[wmt] ml1075 video budget now ...`）。
  - `action=gpu-reclaim ...` / `action=gpu-reclaim-throttled ...` / `action=gpu-rearm ...`：确认重复内存警告下缓存回收已被节流、冷却后才重新启用。
- `[cs2-diag] input`（开启 CS2 运行诊断时）：检查 `touch`/`mouse`/`uikit`/`merged`/`dropped`/`sent`/`server`/`rawQueued`/`wmInput`/`rawRead`/`buffered`/`moveQueued`/`wmMove`/`posRead`/`warp` 增量，判断手动捕获跨屏链路。

## 同设置 iPad 复测与回滚方法

1. **备份与覆盖安装**：按与 Build 151 相同的签名、容器、JIT 和权限重签覆盖安装 Build 152，不卸载、不删目录，保留原有画质、分辨率、触控布局与 `madeira.cfg`。
2. **第一轮对照（默认 `memory-auto = 0`）**：
   - 先验证 `#58` 手动捕获跨屏：打开 CS2 运行诊断并重开会话，在可转视角场景手动捕获；单指同向划满屏并抬起重滑至少 6 次再反向 6 次，外接实体鼠标或妙控键盘确认系统锁定后双向连续跨边转动，检查不卡边、抬指不回弹、Esc 释放后菜单和 Steam 点击正常。
   - 同步确认默认配置下旧设置未变动，查看日志中 `[win-mem-notify]` 状态变化及 `obs=` 计数（判断目标游戏是否查询/订阅了 Windows 内存通知）。
3. **第二轮同设置开启对比（`memory-auto = 1`）**：
   - 保持画质、分辨率、`swap-x64`、插帧/超分设置完全不变，进入 **设置 → 内存与同步 → 自适应内存管理** 打开开关（先保持默认 `1024 MB` / `20 秒`），重开会话执行相同对局/加载流程。
   - 保留完整会话日志，对比两轮的 `[win-mem-notify]`、`[mem-auto]`、`[wmt] ml1075`、`[framegen]` 与退出码/压力告警频次；重点核对在连续高压力后恢复平静是否脱离 `LOW`、以及重复内存警告下是否停止反复释放并立即重建插帧资源。
4. **回滚方法**：
   - **即时功能回滚**：关闭 **设置 → 内存与同步 → 自适应内存管理**（或将 `madeira.cfg` 改回 `memory-auto = 0`）并重开会话，无需修改画质或重建容器。
   - **版本回滚**：退出应用后，以相同签名、容器和权限覆盖安装 [Build 151 IPA](../dist/native-build151/mdeck-NewUI-FSR-Build151.ipa)（SHA-256 `c5777cdc5a333cfd88130ea047bb5d39d4517ea9ca94f28f6b1bb08d732e0c12`），不卸载、不删目录。
   - **`#58` 源码备份**：原工作区未提交/未跟踪的 16 份 `#58` 文件已完整归档于 `dist/native-build152/before-58.tgz`（302,484 字节，SHA-256 `1d30d5aece21cedc00b7f0728461aff3eef2b2cb515f90bc8c73b4c234a04ec4`）并附清单 `before-58-manifest.json`。

## 交付产物与独立复核

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [IPA](../dist/native-build152/mdeck-NewUI-FSR-Build152.ipa) | 227,420,023 | `0844955e2cd4f9ee5f83720fcde045cba93d9657ecca4b7bd6bdd1c7567f0ed2` |
| [ZIP](../dist/native-build152/mdeck-NewUI-FSR-Build152.zip) | 224,936,002 | `18bbe13c586a61ea48d41c63f279f9468212a3fb0adc445417b3a8b68404589c` |
| [verification.json](../dist/native-build152/verification.json) | 38,392 | `370628c9404950f3d27461ab2c21c5c4715accdf58b6a0bbc544156ecacadbd1` |

| 组件 | 构建 | arm64 UUID | 最低 iOS |
|---|---:|---|---:|
| Madeira | 152 | `695DA8B7-1107-3C4B-86CE-C6F37A5400C6` | 17.0 |
| MadeiraJITHelper | 152 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 152 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

- **隔离原生库重建**（[native152.py](../dist/native-build152/native152.py) 于 `/tmp/mdeck152/tree` 执行，主仓库 4 个子模块保持 0 脏改）：
  - `libwineserver.a`（1,378,208 字节，`6844bf3722cfabed...`）：确认链接 `queue.o`（`02b7469c...`）、`event.o`（`6b34089d...`）、`memory_notify_ios.o`（`046957bf...`）。
  - `libntdll_unix.a`（5,629,856 字节，`a1f0b71e...`）：确认链接 `memory_policy_ios.o`（`fbb436d6...`）、`virtual.o`（`deb238e0...`）。
  - `libwin32u_unix.a`（3,974,840 字节，`8c2ab912...`）：确认链接 `input.o`（`fe0a23bb...`）、`rawinput.o`（`ec027c31...`）、`driver.o`（`d382d420...`）、`message.o`（`28c20862...`）。
  - `libdxmt_combined.a`（88,403,552 字节，`34e329a1...`）：应用 `0001`–`0011` 全部补丁，确认链接 `winemetal_unix.o`（`2e57d7bd...`，引用 `_madeira_mem_policy_dxmt_coordinate`）。
- **独立解包核验**（[recheck152.py](../dist/native-build152/recheck152.py) / [recheck.log](../dist/native-build152/recheck.log)）：两层 ZIP/IPA CRC 通过，ZIP 仅含 `Madeira.ipa` 且与外层 IPA 逐字节一致；三份 bundle 均为 `CFBundleVersion = 152`、本地 ad hoc 签名且全部通过 `codesign --verify --deep --strict`，无 `embedded.mobileprovision`；核对 UUID、ATS、186 区域、Steam 资源、全部新增中文译文、`#58` 与 Build 152 符号及链接映射（[link-map.txt](../dist/native-build152/link-map.txt)）全部一致。

## 离线验证与未知项边界

### 主机离线已验证

- **内存通知与自适应管理专项**（[check-memory-management.py](../tests/host/check-memory-management.py) / [memory-management.log](../dist/native-build152/memory-management.log)）：
  - **A 组（ASan + UBSan 真实 wineserver 逻辑）**：验证 `LowMemoryCondition` 与 `HighMemoryCondition` 查询/等待可见、先重置后置位互斥语义、重复压力、充足恢复、跨线程拒写与异步唤醒安全、会话退出重入、`open`/`query`/`bind`/`wait` 统计与脱敏日志限频。
  - **B 组（ASan + UBSan 真实策略引擎）**：复现脱敏日志 145 条件（1586 MiB 下 34 次 CRITICAL 后长时间静默的恢复与防锁死）、压力/余量冲突、极低余量保护、无效 0 读数保护、无 donor/磁盘空间不足回退、32 位兼容、显式 `swap-x64` / `avail-phys` 保留、`memory-auto = 0` 关闭回退、DXMT 预算 `max` 协调不重复叠加。
  - **C 组（真实 Metal GPU 重复内存警告，参照日志 137）**：验证 20 次连续内存警告下 FrameGen/VRR/FSR 缓存回收节流（仅首次触发释放、其余节流）、冷却期间不反复重建、VRR 活跃 pass 保护、关闭自适应后正常恢复，且全程无 Metal 报错。
  - **D 组（Swift 151 → 152 迁移与监听检查）**：验证升级幂等、画质/`swap-x64`/`avail-phys` 保留、单点独立监控（无重复监听）。
- **CS2 `#58` 与既有专项**：[check-cs2-wine.py](../tests/host/check-cs2-wine.py)（48 组跨边/反向/注册/目标/诊断，ASan+UBSan）、[check-cs2-look.py](../tests/host/check-cs2-look.py)、[check-avail-phys.py](../tests/host/check-avail-phys.py)、[check-donor-pool.py](../tests/host/check-donor-pool.py)、[check-desktop-button-click.py](../tests/host/check-desktop-button-click.py)、[check-steam-regions.py](../tests/host/check-steam-regions.py) 全部通过。
- **主机批量与额外回归**（不放宽断言，失败项与 Build 151 一致）：
  - [主机批量](../dist/native-build152/host-final.log) **40/43** + [11 阶段 Steam 下载回归](../dist/native-build152/steam-library-full.log) = **41/44**（20 行许可对照与 4 行授权对照通过）；3 个既有失败（`dock-start-program`、`library-zoom`、`library-sections`）输出与 Build 151 / 149 逐字节一致。
  - [额外回归](../dist/native-build152/extra-final.log) **11/13**；2 个既有失败（`localization` 缺旧启动界面一条译文，全部 3739 条译文含本次新增 11 条均通过格式检查；`direct-client` 缺 8 项历史测试桩声明）原因与 Build 151 完全一致。
- **渲染五项**：[render-results.log](../dist/native-build152/render-results.log) **5/5** 全部通过，含 `framegen.log` 的 `Adaptive MetalFX after memory release: first frame pixel and rearm PASS`。
- **类型、原生语法与工程**：157 份 Swift iOS 类型检查（[typecheck.log](../dist/native-build152/typecheck.log)）通过且维持既有 19 条警告（0 新增）；全部修改的 Obj-C 文件 iOS arm64 语法检查通过；Xcode 工程 6 处版本号均为 `152`，3 份 `Info.plist` 校验通过，`git diff --check` 为空，4 个子模块零脏改且递归状态与基线一致。

### 仍需 iPad 实机确认的未知项

- 真实 iPadOS jetsam 水位曲线、系统内存压力通知实际触发频率与 `os_proc_available_memory()` 在实机负载下的波动特征。
- CS2（Source 2）实际是否调用 `CreateMemoryResourceNotification` / `QueryMemoryResourceNotification` 或等待 `LowMemoryCondition` / `HighMemoryCondition`，以及收到事件后的真实引擎反应。
- 开启 `memory-auto = 1` 在实机 CS2 长对局中对帧时间、贴图流送、64 位交换延迟以及 `0x4A74E` 现象的实际影响（离线测试无法证明能消除 `0x4A74E` 或保证特定内存节省量）。
- `#58` 跨屏手动捕获在真实 iPad 触屏、妙控键盘与实体鼠标上的实际手感，以及游戏自身低级鼠标钩子、自绘菜单或超过 16 位坐标边界时的引擎表现。
