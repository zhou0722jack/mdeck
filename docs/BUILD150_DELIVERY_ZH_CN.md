# mdeck Build 150 · 从 Steam 启动 CS2 的窗口恢复

2026 年 12 月 13 日。基线为 `codex/droiddeck-ui` 的 `38bb0d0c36fe7ea12791f75e988b7ca913f9f497`。**已完成主机验证和本地打包，尚未在 iPad 运行。** 这次处理了启动时窗口最小化、游戏有声音但加载页一直不消失的问题。日志 136 里游戏随后异常退出，原因仍待确认。

## 交付和独立复核

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build150.ipa](../dist/native-build150/mdeck-NewUI-FSR-Build150.ipa) | 227,373,594 | `4183cf6191519ccf4d0a5edf5a62c7fc87224e763d34be57d86fffa67a3afaad` |
| [mdeck-NewUI-FSR-Build150.zip](../dist/native-build150/mdeck-NewUI-FSR-Build150.zip) | 224,887,919 | `2a07361c3f5bdefd62fa8c94e19fb74e4625dbb4b140111918e4b1dc805528b9` |
| [verification.json](../dist/native-build150/verification.json) | 28,510 | `852db32f0c66c3aee4fed674aa21b2ea573c3d1f1c3431c315013b5981f6ddc7` |

| 组件 | 版本 | arm64 UUID | 最低 iOS | 严格验签 |
|---|---:|---|---:|---|
| Madeira | 150 | `42D8CFA6-5FDF-378E-926D-EA30764D4541` | 17.0 | 通过 |
| MadeiraJITHelper | 150 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 | 通过 |
| MadeiraMemoryHost | 150 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 | 通过 |

[独立复核脚本](../dist/native-build150/recheck150.py)从交付文件重新解包，逐个执行 `codesign --verify --deep --strict`，核对 UUID、可执行文件摘要、资源、中文按钮、窗口恢复和退出标记、Steam、FSR、插帧和 VRR 相关标记或符号。两层 CRC 均通过，外层 ZIP 仅含 `Madeira.ipa`，与交付 IPA 逐字节一致。[结果](../dist/native-build150/recheck.log)为本地 ad hoc 验签，未嵌入设备描述文件。

## 三份 Build 149 日志说明了什么

- **134** 第 115、20689–20691、26292、26311–26315、26402 行显示等待目标、启动 CS2、窗口 `0x200cc` 最小化、创建屏外 Metal 层和请求 drawable。到 90 秒会话仍只有 1 次提交。不能要求先连续提交很多帧才尝试还原。
- **135** 第 112 行等待目标，2723 行是 `-applaunch 730`，20361、20780 行启动并登记 CS2。线程 02cc 操作 `0x200d4`，23936–23941 行先有 1280×720 的 GDI 更新，采样全黑，随后 `cmd=6`。24015 行父层在屏幕外的 (-30825,-30770)，大小 154×30 **pt**。24093 行记录 Metal 请求的 1920×1080 **像素**。26718 行停顿 10.9 秒后恢复提交，26944 行活跃进程为 CS2，28129 行有非静音音频，28263 行每帧 938 次绘制，28300 行会话累计 549 次呈现。没有同窗还原和自动揭屏记录。会话计数不能证明这个窗口可见，首次 drawable 日志也早于实际获取结果。旧日志缺少完整的 HWND 和 PID 绑定，150 在运行时重新查验。
- **136** 第 28483–28513 行用户点显示并撤罩。28622–28633 行同一 HWND 清除最小化标志，`cmd=9`，前台，Wine 客户区 1280×720，Metal 层 1408×792 pt，drawable 1920×1080 px。系统接受同分辨率 60 Hz 请求。之后仍有数轮 GPU 统计，第 28669 行插帧记录 shown=10329、offscreen=8400、nodraw=0。offscreen 是取得中间缓冲的累计次数。内存警告在 26387 行，28044 行已恢复正常。未见证据表明还原、显示模式请求、内存警告或插帧直接导致异常。
- 第 28688–28695、28801–28826 行线程 02ec 在 `rendersystemdx11.dll+0x4a74e` 读取地址 `0x8`。28881 行活跃 CS2 进程退出，随后 `0xc0000005` 终止，28959 行退出码为 -1073741819。29669 行会话呈现停在 8457，后续仍有宿主日志。这次停帧已有游戏退出证据。没有修改游戏、吞掉异常或宣称已解决这次崩溃。

## 改动与边界

1. [ContentView](../app/Madeira/ContentView.swift) 和 [Library](../app/Madeira/Library.swift) 只为 Steam 客户端的 App 730 请求启用新路径。加载期间关闭通用首次最小化恢复，避免误动 Steam。直启、其他游戏、普通 Steam 和 Dock 仍走各自原路径。
2. [Winios](../app/Madeira/Winios/Winios.m) 使用独立的 16 个候选槽，核对 Wine 所有者、进程路径末段 `\game\bin\win64\cs2.exe`、顶层窗口和同窗 Metal 提交。DXMT 在解包缩放 drawable 后调用 `madeira_frame_mark`。真实 drawable 的展示回调单独记录，覆盖自适应插帧的实际输出。全局呈现量、分配交换链或 GDI 黑帧都不能触发 CS2 自动揭屏。
3. [启动条件](../app/Madeira/Winios/CS2Startup.h)要求窗口最小化、停在左上屏外或客户区过小。启动后 120 秒内，首次目标提交至少 0.5 秒后，每个候选最多自动请求一次，排队有效期 4 秒。仅在前台加载期间执行。已确认可见、已撤罩、取消、窗口销毁、退出或重开时停止或作废旧操作。手动还原最多再请求一次。窗口线程没再轮询时请求会过期。
4. [Wine 驱动](../build/win32u-unix/driver_ios.c)在所有者线程消息轮询时重新验证 PID、线程、窗口、可见性和请求，排除子窗、有宿主的弹窗、禁用窗口、工具窗及禁止激活的窗口。按日志 136 调用一次 `SW_RESTORE`，仅在客户区仍无至少 320×200 有效交集时按 Wine 虚拟屏幕修正位置和大小。检查前台、键盘焦点，正常位置保留。使用既有窗口位置回调、Metal 子层布局、光标和触控坐标映射，不重建交换链。恢复路径不在主线程同步等待 Wine。
5. [DeckStartup](../app/Madeira/DeckStartup.swift)要求同一候选有实际展示回调、Wine 客户区可用、Metal 和父层已挂载可见且宽高各至少一半在画面内，延续原有 0.7 秒等待与 0.45 秒渐隐。已呈现的缓冲可以随窗口移回屏内，不要求还原后再画一帧。无法保证缓冲内容一定非黑。渐隐回调缺失时仅在已开始揭屏且标识一致时补结束。目标提交后约 8 秒仍异常提供手动显示，仍停放时另有“恢复游戏窗口”。没有目标时约 30 秒提供“显示游戏画面”，供处理登录或提示。提前显示会结束自动恢复。
6. 对当前请求后台采样 Wine 子进程表，只在本次看到目标存活后又匹配到其近期退出记录时提示退出码。没有匹配、表截断或存在未追踪进程时保守处理。极短命进程可能漏报。保留原错误日志，不自动关闭 Steam，不把会话帧率低直接判为崩溃。新增日志仅写阶段、窗口、PID、尺寸、状态及退出码，不输出路径、账号、标题或像素。
7. [MadeiraFrameGen](../app/Madeira/Winios/MadeiraFrameGen.m) 把解绑旧自适应图层和清理缓冲池移到与新状态初始化相同的锁内，沿用既有锁顺序，防止内存警告或模式切换刚释放旧状态时清掉新绑定。显示线程停止和旧资源后处理仍在锁外。保留原插帧与 MetalFX 设置。该竞态由代码检查发现，尚无证据说明它在三次设备运行中触发。

## 回归和构建

- [原生模拟](../tests/host/check-cs2-startup.py)在 ASan 和 UBSan 下编译生产逻辑及真实驱动的还原函数，使用模拟 Wine 窗口，覆盖 134、135、136 的关键事件顺序、无提交、单次恢复、位置兜底、用户再次最小化、手动、错误 PID/线程、工具窗、子窗、过期及重入销毁。[结果](../dist/native-build150/cs2-startup.log)通过。日志中的计数和时间用于构造场景，未执行真实游戏。
- [Swift 启动模拟](../dist/native-build150/deck-startup.log)覆盖延迟展示、候选切换、旧请求、自动和手动交接、136 退出与单纯停顿。[HUD](../dist/native-build150/session-hud.log) 的模拟对象补齐 AppID、请求和结束监听接口，新增旧请求不终止监听的断言。Dock、触控和加载动画通过。
- [渲染检查](../dist/native-build150/render-results.log)五项通过。另在 [GPU 测试](../dist/native-build150/framegen-memory.log) 的 MetalFX 配置下释放内存，清空一个输出像素后重新提交，核对首帧像素、状态代数及自适应缓冲重新可用。主机 Metal 和 ANE 测试使用合成输入，不能替代 iPad 实际窗口呈现。
- [批量主机](../dist/native-build150/host-results.log) 40/43，加上 [11 阶段完整下载回归](../dist/native-build150/steam-library-full.log) 共 **41/44**。20 行许可与 4 行授权对照通过。三项旧失败的输出与 149 逐字节相同，未放宽断言。[Dock 程序选择](../dist/native-build150/dock-start-program.log)两项、[缩放网格](../dist/native-build150/library-zoom.log)两项、[分区](../dist/native-build150/library-sections.log)六项和旧标题字面量查找失败仍保留。
- [157 份 Swift 类型检查](../dist/native-build150/typecheck.log)通过，19 条警告与 149 一致。工程、三份 Info.plist 通过 plutil，git diff --check 通过。四个子模块干净。[原生脚本](../dist/native-build150/native150.py)在临时副本重建四库，[打包脚本](../dist/native-build150/package150.py)校验旧包后复用 149 资源，使用 Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 `-O`，关闭调试动态库，[完整构建](../dist/native-build150/xcodebuild.log)成功。[链接映射](../dist/native-build150/link-map.txt)中恢复函数来自 `libwin32u_unix.a(driver.o)`，归档成员与重建对象字节一致，SHA-256 为 `8cc07c2b2484dc4cc15b5b0dfe0462b76126bcd80679fb73c02b644ff83e3fbe`。复核脚本的对象及 Xcode 对照依赖本机临时构建树。
- 未使用真实账号，未安装到设备，未修改 Steam 下载、许可、游戏文件和用户配置。无提交、推送或发布。

## 同设置 iPad 验收与回滚

1. 保留原容器、应用和扩展标识、签名身份、JIT 与大内存权限，按原方式重签覆盖。保持原 Win64 Steam 客户端启动 CS2、1280×720 适配、MetalFX 1.5 倍、自适应插帧和 120 Hz 面板设置。不要先改画质或关闭插帧。
2. 前台冷启动，先不点按钮。应看到 `[cs2-window] armed`、相同 HWND 的 wine-px、layer、单次 owner restore 和 attempt，正常已可见的窗口无需还原。确认 foreground 和 focus、客户区 1280×720、drawable 1920×1080、visible 与 shown、`CS2 target visible and presented`、渐隐结束。以实际出现游戏画面、触控位置正确、键盘或手柄可用为准。主动最小化后不应被抢回。
3. 未自动出现时先记录最后的目标窗口状态，试“恢复游戏窗口”。仍无画面再点“显示游戏画面”查看 Steam 登录或最小化图标。另测取消、重开、普通 Steam 登录和其他游戏。遇到内存警告后观察图像继续更新、帧率和触控。
4. 进入游戏后至少继续观察 3 分钟。若再停帧，保留脱敏后的 `[cs2-window]`、`[swap-win]`、`[framegen]`、显示模式、异常模块和退出码。出现 `target exited status=0xC0000005` 或同进程的终止记录时按游戏异常退出处理。只有 `game-stall` 时仍需核对子进程和窗口，不能确定宿主卡死。不要分享账号、完整路径或令牌。
5. 若需回滚，先退出会话，按相同签名和容器覆盖回[原 Build 149](../dist/native-build149/mdeck-NewUI-FSR-Build149.ipa)，核对[原摘要](BUILD149_DELIVERY_ZH_CN.md)。无需卸载、清目录、删除暂存或重下游戏。源码基线可在独立副本中检出上述提交，保留当前工作区。
