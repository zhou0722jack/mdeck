# CS2 崩溃诊断与实机复测

这项诊断用于对照两类偶发退出。它保留游戏原来的异常处理、退出、画面和内存策略。当前源码基线为 Build 153（`cfcc107b`）。已安装的旧版本不会因增加配置项而获得新功能。

## 如何打开

在包含本次改动的版本中，打开「所有设置」搜索「CS2 崩溃诊断」。也可以在 `Documents/madeira.cfg` 第一个分区之前写入全局项。

```ini
env.MADEIRA_CS2_CRASH_DIAG = 1
```

完全退出本次会话，再从游戏库经 Steam 客户端启动 CS2（AppID 730）。在 `Documents/madeira-log.txt` 搜索 `[cs2-crash]`。看到 `enabled=1` 才说明已经绑定 Wine 子进程。改成 0 或删除该行，重新开始会话即可关闭。无需开启 `MADEIRA_CS2_DIAG`，两者可以共存。没有修改游戏分区、内存、插帧、TSO 或 Wine 日志开关。主日志已有完整摘要和窗口，不再额外保存副本。

全局值须恰好为 1。仅设置环境变量、加到游戏分区、单开 Steam、直启游戏或启动其他 AppID 都不会开启。新装默认 0，旧配置到构建 154 才补缺项，已有赋值、空值和注释均保留。构建号仍为 153。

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

仅在同会话有唯一未处理访问冲突、异常线程随后 15 秒内请求自身以相同异常码终止、子进程也以该码结束且时间顺序吻合时匹配。优先使用原 Wine 未处理异常消息、FEX 重建后的用户态准备路径（prepare_exception_arm64ec 在 ResetToConsistentState 返回之后，fault_source=user-dispatch）、Mach/call_user 辅助挂钩，或 Wine 第二次机会。Build 154 真机路径为 segv_handler → setup_exception/setup_raise_exception（宿主 JIT PC）→ KiUserExceptionDispatcher → prepare_exception_arm64ec；FEX Reconstructing/Rethrowing 后再次进入 prepare，此时 ExceptionAddress 才是客户机 RIP（如 rendersystemdx11.dll+0x4A74E）。第一次宿主 PC 若无法解析为已登记模块则不入账，避免 fault_count 被加成 2；重建后的客户机位置原地更新或首次发布。重复的同线程同位置两阶段记录合并。异常时以定长解析、映射表与原子计数为主；仅当故障已判定为 CS2、rendersystemdx11.dll+0x4A74E、读地址 0x8 时，才用 mach_vm_region 先查页面再条件读取节点链接，只落盘判断结果（null_link / null_link_eq_queue / null_node_page 与 access_addr=low|other），不保留绝对地址、寄存器值、指令字节或内存原文。未命中该签名不做探针。仅在加载时复用 Wine 已有的映像名称、时间戳和映射大小。Build 154 开启了 `MADEIRA_X64_IMAGE_NOCOPY`，`rendersystemdx11.dll` 没有 JIT 池副本，也就不在 `ios_jit_mappings` 里。加载时若该映像没有池映射，诊断侧表记下 PE 基址、大小、种类和时间戳；`cs2_wine_site` 在池映射未命中后再查这张侧表。侧表只在详细崩溃开关打开且当前线程已绑定 CS2 时写入，映像卸载时清除。节点探针只在客户机位置已解析为 `rendersystemdx11.dll+0x4A74E` 且为读地址 `0x8` 时读取 r8 所指节点的首个指针，只保存链接是否为 0、是否等于 r10、以及该页是已提交、保留、空闲还是无法判断。

`pe_stamp_size` 是 PE 时间戳与映射大小的十六进制组合，并非唯一版本号。原始样本无可核实的同类标识，`historical_version=unknown`。同宿主可比较 `previous_host_id`，重启后需人工对照两份摘要。即使标识、偏移都相同，也只能说明现象相近。`boot_tid`、`owner_tid`、`exception_tid` 和 `terminate_tid` 各自来自 Wine 初始线程、窗口归属、未处理异常、终止请求。只区分初始线程和已核实的其他 Wine 线程，不采信 NOT self 或猜测线程职责。缺失字段为 unknown，数值采样不可用用 -1。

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
