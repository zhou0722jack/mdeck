# CS2 崩溃诊断与实机复测

这项诊断用于对照两类偶发退出。它保留游戏原来的异常处理、退出、画面和内存策略。已安装的旧版本不会因增加配置项而获得新功能。

## FEX 内存顺序与复测

默认仅对 `tier0.dll` 和 `rendersystemdx11.dll` 清除映射内的 PE `VolatileMetadataPointer`，让 FEX 对整个模块使用当前 TSO 设置。此策略独立于崩溃诊断开关，适用于同名 x64 映像，不依赖游戏版本、RVA 或是否启用 `MADEIRA_X64_IMAGE_NOCOPY`。不会改写磁盘文件或强制开启 TSO。

在「所有设置」搜索 `ignore-volatile-metadata`，或编辑 `Documents/madeira.cfg` 的全局段。游戏启动配置优先。完全结束当前 Wine 会话并重新启动即可刷新。仅在同一 Steam 会话内重开游戏会继续使用已缓存的策略。

| 配置值 | 影响范围 | 日志 |
| --- | --- | --- |
| 默认、删除键或空值 | 仅上述两个模块 | `policy=default` |
| 开启、`1`、`all`、`true`、`*`、`yes`、`on` | 所有 x64 映像，可能增加 CPU 开销 | `policy=all` |
| 关闭、`0`、`off`、`false`、`none`、`no` | 全部保留，供回退对照 | `policy=off` |
| `tier0.dll, rendersystemdx11.dll;foo.dll` | 自定义名单替换默认名单。逗号或分号分隔，忽略两侧空白，按完整文件名匹配，英文大小写不敏感 | `policy=list` |

之前用 `1` 排查的设备需切回「默认」并新建 Wine 会话，才能评估两个模块的策略。保持 TSO、图形和内存设置不变，检查主日志中的 `[fex-vmeta]`。带元数据的两个目标模块应显示 `cleared`，`client.dll`、`engine2.dll` 应显示 `kept`。`tier0_s64.dll` 不匹配默认名单。没有元数据的映像无此记录。对照同场景的帧时间和稳定性。

## 如何打开

在包含本次改动的版本中，打开「所有设置」搜索「CS2 崩溃诊断」。也可以在 `Documents/madeira.cfg` 第一个分区之前写入全局项。

```ini
env.MADEIRA_CS2_CRASH_DIAG = 1
```

完全退出本次会话，再从游戏库经 Steam 客户端启动 CS2（AppID 730）。在 `Documents/madeira-log.txt` 搜索 `[cs2-crash]`。看到 `enabled=1` 才说明已经绑定 Wine 子进程。改成 0 或删除该行，重新开始会话即可关闭。无需开启 `MADEIRA_CS2_DIAG`，两者可以共存。没有修改游戏分区、内存、插帧、TSO 或 Wine 日志开关。主日志已有完整摘要和窗口，不再额外保存副本。

全局值须恰好为 1。仅设置环境变量、加到游戏分区、单开 Steam、直启游戏或启动其他 AppID 都不会开启。新装默认 0，旧配置到构建 154 才补缺项，已有赋值、空值和注释均保留。

## 先看摘要，再看窗口

下列两段为离线合成样本节选。时间、版本、线程和访问方向只演示字段，不能当作历史实机数据。

```text
[cs2-crash] enabled=1 app=730 session=6 pid=2d0 source=wine-child t=0.000
[cs2-crash] history t=33.000 pid=2d0 state=submitting owner_tid=2cc visible=1 minimized=0 focus=1 capture=1
[cs2-crash] resources t=33.000 pid=2d0 gpu_commit=2 gpu_done=1 queue=1 peak=2 gpu_max_us=782 dxgi_queries=1 budget_mib=1500 usage_mib=1200
[cs2-crash] summary t=34.292 app=730 pid=2d0 result=av-exit status=0xC0000005 exit_source=wine-child exit_t=33.292 signature=render-candidate module=rendersystemdx11.dll rva=0x4A74E pe_stamp_size=0000ABCD-600000 historical_version=unknown fault_source=wine-unhandled exception_tid=2ec access=read owner_tid=2cc
[cs2-crash] last_failure pid=2d0 kind=no_memory total=1 last_t=0.000

[cs2-crash] summary t=1.000 app=730 pid=2d0 result=av-exit status=0xC0000005 signature=tier0-candidate module=tier0.dll rva=0x5693F pe_stamp_size=0000ABCE-600000 historical_version=unknown fault_source=wine-unhandled exception_tid=2ec access=write owner_tid=2cc
```

| 记录 | 判断方法 |
| --- | --- |
| `render-candidate` | 对照 136、140、141、144、146 的 rendersystemdx11.dll 和 0x4A74E。 |
| `tier0-candidate` | 对照 147 的 tier0.dll 和 0x5693F。 |
| `render-other-rva`、`tier0-other-rva` | 目标模块相同，偏移已变化。保留实际偏移，不并入原签名。 |
| `other-module`、`unknown` | 其他模块统一匿名。缺证据、线程或状态不匹配、多个未处理异常、记录截断或超时都不能确定签名。 |
| `different-version` | 本次与同一宿主内上一次可比的同名模块标识不同。新版本须单独对照。 |
| `stall`、`resumed` | 目标层曾提交，随后至少 3 秒无新提交，或之后恢复。失焦和最小化也可能出现这种情况。 |
| `normal`、`av-exit`、`nonzero-exit`、`end-unknown` | 分别表示 Wine 子进程退出码为零、退出码为访问冲突、其他非零退出、会话结束时缺少子进程退出记录。单独的退出码不能定位模块。 |

**匹配依据**。只接受启动后新建、路径末段符合 CS2 规则、已登记进程身份和 PID 的第一个子进程。线程由 Wine 启动回调核对进程身份与 PID，异步 GPU 回调携带原会话标识。窗口另核对进程映像和所有者。退出来自 Wine 子进程表，`watch` 是应用轮询若已取得退出码时的交叉核对，轮询稍晚会为 unknown。子进程状态已确认时，主线程可提前输出一次。应用原有退出判断独立运行。

仅在同会话有唯一未处理访问冲突、异常线程随后 15 秒内请求自身以相同异常码终止、子进程也以该码结束且时间顺序吻合时匹配。优先使用原 Wine 未处理异常消息、FEX 重建后的用户态准备路径（`prepare_exception_arm64ec` 在 `ResetToConsistentState` 返回之后，`fault_source=user-dispatch`）、`segv_handler` T0 即时探针与 Mach/`call_user` 辅助挂钩，或 Wine 第二次机会。所有线程内挂钩严格核对 `cs2_thread_token()`（Mach 异常服务端核对 `pid` 与 `owner PEB`），避免 Steam/webhelper 串进程污染；一阶 `CS_USER_DISPATCH` 按线程独立暂存，仅当对应线程以 `0xC0000005` 终止或升级为未处理异常时才提升/合并到唯一崩溃槽位，避免其他线程历史上被 SEH/VEH 恢复的 AV 占槽或同异常重入导致 `fault_count>=2` 及清掉探针结果。`MADEIRA_X64_IMAGE_NOCOPY` 诊断侧表支持跨会话回收过期槽位、卸载时按 PEB 清理，并在槽满时为 `rendersystemdx11.dll` / `tier0.dll` 优先腾槽（另计 `nocopy_overflow`）。

`tier0.dll` 的空链探针不依赖固定 RVA。对读 `0x8` 的故障取 R9 为节点、R8 为队列头、RDX 为头序号。其他低于 64 KiB 的读还要求节点和队列地址不在低地址区且 R10 指向队列尾（R8 + 16）。渲染模块仍用 R8、R10 表示节点和队列。仅渲染模块检查固定栈槽与调用方。下文涉及的寄存器和绝对 RVA 均以渲染模块为例。

`tier0.dll` 的 `vmeta_fn_range` 检查实际故障 RVA。`vmeta_fault_minus_60`、`vmeta_fault_minus_5c`、`vmeta_fault` 分别查询故障之前 0x60、0x5C 字节和故障位置的标注。在 `0x56A0F` 样本中对应 `0x569AF`、`0x569B3`、`0x56A0F`。新版本可能改变寄存器和相对偏移，需结合 `reg_ok` 和实际反汇编判断。元数据已清除时仅能看到指针缺失，需用映射日志核实原因。

当故障已判定为 CS2 且命中上述 tier0 读或 `rendersystemdx11.dll+0x4A74E` 读 `0x8` 时，除 `fault_detail`（含 `null_link` / `null_link_eq_queue` / `null_node_page` / `evidence_class`，不再因 `node_link=unknown` 吞掉 `reserved`/`free`/`unknown` 页面状态）外，还会落盘以下有界、匿名的空链溯源记录（绝不输出原始地址、寄存器值、内存原文、指令字节或任意线程/路径字符串）：

- **`[cs2-crash] null_node`**：对比 `segv_handler` 即时快照（T0）与 `prepare_exception_arm64ec`（T1）的 `[r8]` 与队列头状态，区分瞬态可见性竞态、并发出队与原地清零；记录 `r8` 周围零化粒度（`zero_scope=link-nonzero|field-only|line-64b|page-4k|page-16k|unreadable`、`line_nz`、`p4k_nz`）、地址带与距队列距离桶、Wine 视图背书（`anon`/`donor`/`swap-file`/`image`）、Wine `vprot`（可识别 iOS `MEM_DECOMMIT` 后仍可读写且全零的未提交页）、`dead_advised`（`IOS_VIEW_DEAD_ADVISED`）以及 `reclaim-recover` 精确 16KB 页命中与 guest/FEX 分带计数。
- **`[cs2-crash] null_queue`**：记录队列 `r10` 当前页状态、`head_eq_node` / `tail_eq_node` / `head_eq_tail`、相对故障时刻 `rdx` 的 `head_cnt` 增量（区分是否已被并发出队或 ABA 复用）、`tail_cnt` 关系、队列计数、8 跳有界遍历（`walk_found_node` 检出 ABA 再入队、`walk_found_null` 检出多点空链、`walk_reached_q`）、调用方模块+RVA（`[rsp+0x48]`）、帧/寄存器一致性（`frame_intact`、`reg_ok`）以及只读解析 `rendersystemdx11.dll` PE `VolatileMetadata` 表（`vmeta`、`vmeta_fn_range`、`vmeta_loads`、`vmeta_4a6e4`、`vmeta_4a6e8`，判断 FEX 是否因缺少 volatile 标注对 `+0x4A6E4`/`+0x4A6E8` 省去了 acquire 屏障）。
- **`[cs2-crash] vm_history` / `vm_match`**：在 `MADEIRA_CS2_CRASH_DIAG=1` 下维护有界 2048 槽无锁 VM 生命周期环（记录 `decommit`、`release`、`mem-reset`、`view-del`、`swap-back`/`swap-rel`/`swap-punch`、`dead-reclaim`、`reclaim-zero`），崩溃时仅在内存与 `r8`/`r10` 匹配并最多输出 4 条匿名命中（目标、事件类别、子类型、进程域、操作线程 ID 与白名单角色、距崩溃毫秒数与 KB 大小）。
- **`[cs2-crash] peers` / `peer_thread`**：崩溃瞬间只读抽检同进程其他 CS2 线程（不挂起），统计运行态、停留在 `rendersystemdx11.dll` 或 `+0x4A690` 函数内、以及寄存器持有 `r8` 或 `r10` 的同伙线程数，并最多输出 4 条匿名匹配（TID、白名单角色、运行态、命中位掩码、允许的模块+RVA）。

`pe_stamp_size` 是 PE 时间戳与映射大小的十六进制组合，并非唯一版本号。原始样本无可核实的同类标识，`historical_version=unknown`。同宿主可比较 `previous_host_id`，重启后需人工对照两份摘要。即使标识、偏移都相同，也只能说明现象相近。`boot_tid`、`owner_tid`、`exception_tid` 和 `terminate_tid` 各自来自 Wine 初始线程、窗口归属、未处理异常、终止请求。线程角色仅通过 `set_native_thread_name` 核实目标 TID 后映射到固定白名单枚举（`boot`、`globpool/N`、`render`、`shader/N`、`async-io/N`、`wine-worker`、`other-proc`、`host`、`unknown`），不保存任意线程名原文。缺失字段为 unknown，数值采样不可用用 -1。

## 对照前后变化

- 单调时钟秒数从启动算起。主线程约每秒采样一次，最多保留 25 组，正常约 24 秒。每 5 秒及停顿状态变化时写简报。非零退出回放最近 25 秒内的样本，按时间升序输出，再给一次摘要和各类失败的最后时间。退出后采到的最后一组可能已包含清理动作，对照 `fault_t`、`terminate_t`、`exit_t` 区分。正常退出只写末组和摘要。没有逐帧写盘。
- `overwritten` 是环覆盖量，`missed` 是轮询间隔估计漏掉的整秒，`quiet` 是只入环而未当场输出的样本数，`dropped` 是额外异常或终止请求，`window_overflow` 是 16 个窗口槽满时未接收的更新次数。短暂变化可能只留下累计量。并发快照中的相邻计数可能相差一个回调。
- `first_t` 是首次提交，`presented_t` 是启动阶段首次确认展示。焦点及捕获反映现有输入识别结果。帧间隔 `bins` 依次统计不超过 16.67、33.34、50、100 毫秒的互斥区间和超过 100 毫秒的次数，`max_ms` 为当期最大间隔，`gap_s` 是当前距最后提交的秒数。提交不保证像素可见。
- `starts/stops` 及最近线程 ID 和时刻仅覆盖已登记的 Wine 启动和结束回调。强制结束可能缺少 stops。`raised/handled` 只计 NtRaiseException 观察到的首次访问冲突和调试器明确继续，游戏内部自行恢复的异常可能完全不可见。只有恢复或无退出不会打出匹配签名。`fex_tso/halfbar/vector/memcpyset` 取自该线程所属进程的 FEX 实际配置行，格式变化或缺行时保留 unknown。
- `gpu_commit/gpu_done/queue/peak/gpu_max_us` 是目标 WineMetal 命令缓冲提交、完成、在途、估算峰值与最大有效 GPU 执行时长。复用帧统计完成回调，原回调关闭时仅对目标提交附加轻量完成回调。队列没有覆盖宿主全部 GPU 工作。按 `dxgi_queries` 对照成功的 QueryVideoMemoryInfo 返回预算和使用量，零次时预算未知。宿主可用量、占用、Metal 设备分配、建议值均为 MiB，包含共享开销。插帧和压力计数取自已有监听器。
- `buffer_nil/texture_nil` 覆盖本地设备、堆及 buffer 纹理视图的指定创建路径。`map_null/map_error` 覆盖 D3D11 即时和延迟上下文 Map 成功却无数据及失败返回，排除预期的 WAS_STILL_DRAWING。API 内尚未返回就发生的崩溃不会计数。远程后端、未登记线程、跳过兼容层的调用可能漏报。未命中事件不证明资源充足。
- `conflict/no_memory/commit_limit/resources/other` 分别统计本进程两种 Wine 虚拟分配 API 最终返回的地址冲突、内存不足、提交上限、资源不足和其他错误。计数按类别独立，`last_status` 保留最近非冲突错误，0 表示未观察到。先找 `last_failure`，再回看对应秒的变化。时序相关不能证明因果。

新标签不输出任意字符串、输入坐标或内容、路径、账号、网络、凭据、原始指令、寄存器或栈，也未开启全局追踪。原主日志仍可能含其他敏感内容，对外分享前应只摘取所需标签并检查。宿主直接被系统杀死、主线程一直阻塞或缺少子进程登记时，完整回放可能缺失，只能使用已经落盘的简报。一次启动只跟踪首个确认的 CS2 子进程。

## 接入和验证

下次构建需一并重建本仓库的 ntdll Unix 库、DXMT iOS 库和 Windows DXMT 组件，再编译应用。只替换 Swift 或沿用旧二进制会缺符号或计数。补丁由现有脚本按序加载，子模块版本不变。此次未打包、安装、连接设备、访问游戏账号或改动实际配置。

| 位置 | 文件 |
| --- | --- |
| app/Madeira | MadeiraConfig.swift、Library.swift、ConfigCatalog.generated.swift、Localizable.xcstrings、Winios/Winios.h、Winios/Winios.m、Winios/CS2CrashReport.h |
| build | tools/gen-config-catalog.py、ntdll-unix 下的 build.sh、cs2_crash.c、cs2_crash.h、loader_ios.c、process_ios.c、thread_ios.c、virtual_ios.c、signal_arm64_ios.c |
| wine/dlls/ntdll | signal_arm64ec.c（prepare 在 RtCS 返回后调用 unix_ios_cs2_av_note）、unixlib.h（追加 ordinal） |
| build/dxmt-patches | 0012-cs2-crash.patch、apply.sh、README.md |
| 测试 | tests/host 下的 check-cs2-diagnostics.py、cs2_refine_offline.c、check-cs2-graphics.py、check-cs2-look.py、check-cs2-wine.py、check-steam-alloc-stats.py、check-unified-settings.py，以及 tools/build/ci-check-groups.json |
| docs | madeira.cfg.example、CS2_DIAGNOSTICS_ZH_CN.md、本文 |

本机离线检查通过。主要复现命令如下，使用含 iPhoneOS SDK 的 Xcode。

```sh
python3 tests/host/check-cs2-diagnostics.py
python3 tests/host/check-cs2-graphics.py
python3 tests/host/check-unified-settings.py
python3 tests/host/check-config-catalog.py
python3 tests/host/check-deck-startup.py --typecheck-ios
git diff --check
```

合成回归运行了生产子进程筛选、映射归属、异常解析、窗口及报告代码，覆盖两类样本、异版本、其他模块、其他进程同码、重入、迟到回调、普通退出、停顿、截断、隐私、时间排序和 10,000 次冲突。图形回归在临时副本两次应用并逆序撤回完整补丁，检查 Map 返回值和 DXGI 数据传递。另通过 cs2-startup、cs2-look、cs2-wine、steam-client-routing、steam-surface-stats、steam-alloc-stats、memory-management、steam-launcher-swap、image-reload、child-ntdll-alias、rtcs-cap、dxmt-d3d11-latency。157 个 Swift 文件通过 iOS 类型检查，Winios、五个 Unix C 文件和补丁后的 WineMetal 通过 iOS 语法检查，两个 D3D11 上下文和 DXGI 通过 ARM64EC 语法检查。中文字符串已编译并核对。仍有既有编译警告。没有验证完整产品链接或实机效果。

## 下一次实机复测

1. 保持原来的画质、插帧、内存和 TSO 设置。先关闭新开关，分别启动 CS2 和其他游戏，确认没有新标签。只开旧诊断时确认原标签仍在。
2. 只开新开关，经 Steam 启动 730，检查一次启用记录、首帧、焦点切换、提交和队列变化。正常退出并再开一次，确认 PID 与会话、累计值分别重新开始。对比开启前后的帧率和耗电。
3. 等待自然复现。游戏退回后保留当前会话的摘要、同一 PID 的窗口和失败行，比较版本标识、线程、异常访问类型与最后几秒的帧间隔、资源压力、Map 和分配错误。无需故意制造异常。若宿主一起消失，重开后检查原有上一轮日志，记录最后看到的心跳。
4. 关闭开关并重启会话，确认不会再产生新标签。
