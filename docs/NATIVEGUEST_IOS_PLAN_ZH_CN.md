# mdeck 在 iPad 上运行 ARM64 Linux 的技术方案

2026-12-26 · P3.6 主机复核 · 开发分支 `codex/linux-arm64`

**当前进度**　Build #5 已有 iPad 解释器报告。P3.6 已接入主应用 Debug 的可选 JIT 对照，宿主测试和 10 份 ARM64 Linux ELF 对照通过。新版 iPad 动态执行、缓存交接及性能待验收。见 [P3.6 复核结果](P36_JIT_PLAN_ZH_CN.md)。下表保留 P3.5 时点记录。

<a id="p35"></a>
## P3.5 十四项复核

Windows x86_64 已联编运行 31 组 C 测试、5 个根镜像导入用例、Swift 非界面诊断、Debian、Ubuntu 和 Alpine 的命令行样本。下列范围按已运行的用例记录。后文保留原阶段目标。P4 图形、P5 Steam 和 P6 Proton 仍待开发。

| 项目 | 已复核行为 | 边界与待验收内容 |
|---|---|---|
| 1. ARM64 JIT | [算术块](../integration/LinuxArm64/GuestJIT.md)在 x64 宿主上实际编译执行。ARM64 发射器输出另行编入 ELF，在 ARM64 Linux 上运行通过 | 只覆盖寄存器 MOVZ 和立即数 ADD/SUB。其余回退到解释器。iPad 未接入代码发布器 |
| 2. 地址空间 | 512 MiB，验证了 447 MiB 连续映射、跨页读写、首次写入分配及 fork 隔离 | 映像与堆仍限低 32 MiB，尚未验证大型应用 |
| 3. 可写 RootFS | Debian shell 写文件、重命名、删除、导出后跨会话恢复，拒绝覆盖已有宿主快照 | /tmp 与 /home 的新增内容，64 MiB、512 项，基础镜像只读 |
| 4. Unix 域套接字 | 路径和抽象名称，bind、listen、connect、accept4、解绑和进程继承 | 会话内流式套接字，无持久化节点 |
| 5. poll 和 epoll | AArch64 ppoll、epoll_create1、ctl、pwait、pwait2、单次通知、超时与 EOF | 64 个监听项，未支持边沿触发、嵌套 epoll 及临时信号掩码切换 |
| 6. TCP、UDP 和 DNS | 回环 TCP、UDP、DNS A/AAAA 及不存在名称、网络读等待和事件超时 | 默认关闭。仅 IPv4 套接字，出站需宿主开启，系统解析同步执行，公网未测 |
| 7. 嵌套 fork | 直接父任务回收、父退托孤、嵌套 shell 管道和 PID 分配 | 每个会话共 4 个未回收后代 |
| 8. 多线程 fork | 主线程和工作线程均可派生，子任务只继承调用线程，验证 TLS、寄存器和回收 | 多线程 vfork 和 execve 仍有限制 |
| 9. Linux 信号 | glibc 自定义处理、嵌套投递、信号帧与掩码恢复、SIGCHLD、等待中断 | 无备用信号栈、实时队列或完整作业控制，线程定向发送限当前线程 |
| 10. 文件共享映射 | MAP_SHARED 与可写文件、fork、映射别名、关闭、删除及 msync 的一致性 | 调整文件长度后应重新映射。msync 只保证会话内一致，快照另存 |
| 11. 描述符传递 | SCM_RIGHTS、CLOEXEC、截断、PEEK、共享偏移和接收前关闭源 fd | 限客户描述符，拒绝套接字自身传递，每端最多 64 个在途描述符 |
| 12. Futex 超时 | WAIT 相对、WAIT_BITSET 绝对期限、跨线程和进程唤醒、中断、同地址重映射 | 微秒级虚拟时钟，无 PI 和 requeue |
| 13. 标准 Linux 对照 | [9/9 份相同 ELF](../tests/linux-arm64/reference.md) 的 stdout、退出码一致，含内存摘要，另测 ARM64 发射器输出 | Linux 6.12.115-0-virt aarch64，QEMU 系统模拟，未使用实体 ARM 设备 |
| 14. 性能、内存与发热 | [5 个宿主进程、100 次微基准](../tests/linux-arm64/BASELINE.md)，增加 60 秒可取消负载、内存及热状态记录 | Windows 无 Apple 热状态数据。仍需 iPad 编译、冷启动、持续负载及现有 Wine 回归 |

[本机复测步骤](../integration/LinuxArm64/README.md)包含离线样本及可选发行版镜像。新增的 [p35-io.c](../tests/linux-arm64/p35-io.c) 在一个 ELF 中依次验证已删除文件的描述符传递、epoll、共享写回和 futex 超时，已纳入 Debug 内置检查。

## 1. 建议先做什么

**先验证 iPad 能否稳定执行一个有代表性的 ARM64 Linux 程序，再决定是否开发 Steam 后端。** 借鉴 DroidDeck NativeGuest 的根文件系统、启动参数和路径映射设计。在 mdeck 内新增独立的实验执行器，由它承担 Linux 与 iPadOS 之间的差异。保留 Wine iOS、Wine Linux 和原有 Steam 启动流程。

原计划首轮只投入 P0 和 P1。交付一个离线诊断程序、可重复的测试样本及真机结果。它必须同时证明三件事：

1. ARM64 Linux 程序能从 ELF 入口运行，通过 Linux 的 `write` 输出指定文本并以预期状态退出。
2. 程序使用 Linux 的 `x18`、线程指针和 4 KiB 页面布局时，宿主仍能正确运行并保持内存权限隔离。
3. 在同一台 8 GB iPad 上，能量出执行开销和内存占用，判断继续开发的价值。

首轮不引入完整发行版、图形桌面、Steam 登录或 Proton，也不修改默认引擎。若近期优先目标是显示 Steam 界面，可单独验证现有 x86_64 Linux 路径，见第 6 节。

## 2. 移植边界与已知证据

| 已确认的事实 | 对设计的影响 |
|---|---|
| DroidDeck 通过根文件系统的 `ld-linux-aarch64.so.1` 和预加载库启动程序，普通 Linux 系统调用由 Android 内核提供 | iPadOS 的 XNU 不提供同一套 Linux 接口。只移植预加载库无法启动这个加载器 |
| mdeck 参考版本的 LKD 和 fexdarwin 分别检查 ELF 架构，均要求 x86_64 | 新增 ARM64 加载入口，保留旧检查。系统调用号、结构体布局、信号帧和线程上下文均需适配 |
| mdeck 的 Swift 加载端要求 Obelisk ABI 5，构建启用了 `LKD_MONO_PROCESS=1` | 实验接口独立版本化。先验证单个应用进程内的客户任务隔离，再决定 Steam 多进程方案 |
| Valve 的 ARM64 版 `steamwebhelper` 直接依赖 `libcef.so`、X11 和 OpenGL 等库 | 命令行通过后仍需独立验证浏览器子进程、显示和输入。现有 Metal 图层不能直接代替 X11 服务 |

### Valve 样本的静态检查

样本来自 Valve 的 [Linux ARM64 测试渠道](https://client-update.steamstatic.com/steam_client_steamdeck_publicbeta_linuxarm64)，分包为 `bins_linuxarm64_linuxarm64.zip.31f9392f66ce63e6b291b34e445e9fe0ec37ef31`。以下地址均为 ELF 虚拟地址，按加载基址对齐至 16 KiB 计算。

| 文件 | 可执行段结束地址（不含） | 可写段起点 | 两段共同覆盖的 16 KiB 页起点 |
|---|---:|---:|---:|
| `steam` | `0x9609e8` | `0x962540` | `0x960000` |
| `steamwebhelper` | `0x95d998` | `0x95f040` | `0x95c000` |
| `steamclient.so` | `0x2bd5160` | `0x2bd6680` | `0x2bd4000` |

三者的加载段均按 4 KiB 对齐，反汇编也都能看到 `x18/w18` 和 `TPIDR_EL0`。Apple 保留 `x18`。这些静态证据足以要求处理寄存器和页权限差异，不能据此估计运行频率或帧率。启动时读取实际宿主页大小，不能只按机型推断。

## 3. 目标架构

```text
mdeck 实验诊断入口（默认关闭）
  ├─ 现有 Wine iOS / Wine Linux 继续使用原入口
  └─ ARM64 Linux 会话
       ├─ ELF 加载器、客户地址空间、线程状态
       ├─ ARM64 执行器（先解释执行，再评估同架构动态翻译）
       ├─ Linux ARM64 系统调用适配
       │    ├─ 首轮仅支持受控输出和退出
       │    └─ 后续按模块接入 LKD 的文件、时间、同步与任务服务
       └─ 后续显示与输入桥接 → iPadOS / Metal
```

| 模块 | 首选实现 | 关键约束 |
|---|---|---|
| ELF 与内存 | 从程序头构造客户地址空间，独立记录每个 4 KiB 客户页的读写执行权限 | 检查偏移、长度、溢出、入口和 BSS。跨页访问逐页校验。客户代码保存在数据区，禁止把冲突页整体设成可写且可执行 |
| ARM64 执行 | 用最小解释器建立正确性基准。后续在设备允许 JIT 时，再验证基本块翻译与缓存 | 客户 PC、通用寄存器、标志和线程指针独立保存。不得把客户 `x18`、线程指针或系统调用直接交给宿主 |
| 系统调用 | 按 ARM64 Linux ABI 解码，转换为内部操作，再调用经过核对的 LKD 服务 | 显式转换参数、指针、返回值和错误码。未知调用返回 `-ENOSYS` 并记录编号，禁止直接透传给 XNU |
| 文件与会话 | 独立只读根目录、可写会话目录和临时目录，按白名单提供挂载 | 校验符号链接、绝对路径和目录边界。隔离现有 Wine 前缀、Steam 数据及账号信息 |
| 任务与图形 | 先验证两个客户进程通过管道和共享内存通信，再做 X11 测试窗口 | 每个进程拥有独立地址空间、文件描述符表和退出状态。先用软件绘制验证显示，再评估 GPU 路径 |

解释器只承担早期正确性验证。若动态翻译阶段必须逐条进行高成本检查，应先测量瓶颈，再决定是否继续。ARM64 与苹果芯片指令集相同并不保证比 FEX 更快。

## 4. 首轮原型与验收

### P0 · 建立可复现的基线

- 记录设备型号、iPadOS 版本、宿主页大小、应用构建号、可用 JIT 状态和内存压力。分别冷启动现有 Wine iOS、Wine Linux 诊断，保存结果。缺少可选运行库时单独标记。
- 清点 [Obelisk 构建依赖](../integration/ObeliskCore/CMakeLists.txt) 中的外部 `Engine.cpp`、FEX、fexdarwin 和 LKD 归档，记录版本、缺失项与补丁。源码不齐时先独立构建测试器，不修改预编译框架。
- 用自编译、无 libc 的 AArch64 静态 ELF 建立测试集。在标准 ARM64 Linux 上生成预期输出、退出码和内存摘要，随测试保存源码和构建命令。测试仓库不收录 Valve 二进制。

### P1 · 在 iPad 上完成最小执行闭环

当前原型文件如下。测试器与现有引擎独立，使用解释执行，无需申请 JIT 内存。

| 位置 | 内容 |
|---|---|
| `integration/LinuxArm64/` | 可独立编译的 ELF 解析器、客户内存、执行器、系统调用适配与停止接口 |
| `tests/linux-arm64/` | 汇编样本、链接脚本、边界条件测试。标准 Linux 对照 9/9 通过 |
| `tests/host/check-linux-arm64.py` | 校验样本架构、段布局、预期输出及诊断报告 |
| `app/Madeira/LinuxArm64Diagnostic.swift` | 仅开发构建可见的诊断入口，后台运行、取消、导出脱敏结果 |

第一版只接受随测试构建打包的静态 `ET_EXEC` 样本。拒绝动态解释器、未知指令或不支持的 ELF 类型，返回具体原因。设置指令数上限和超时，退出时只结束客户任务。延续 mdeck 每次应用进程只运行一种后端的约束。

| 用例 | 通过条件 |
|---|---|
| 输出与退出 | 捕获逐字节一致的 `hello from linux-arm64\n`，退出码为 42，iPad 应用仍可操作 |
| 寄存器与线程指针 | 两个交替执行的客户上下文保存各自的 `x18`、线程指针和标志，结果与对照一致 |
| 4 KiB / 16 KiB 混合布局 | 用自制 ELF 复现上表首行布局。可写段可修改，向可执行段写入及从数据段取指均被拒绝 |
| 非法输入 | 截断文件、越界段、无效输出指针、未知系统调用和死循环分别产生预期错误或超时，宿主不崩溃 |
| 生命周期 | 建议连续运行 20 次诊断并完成 3 次应用冷启动。记录每次耗时和内存，检查退出后资源是否持续增长 |
| 回归 | 重启应用并关闭实验开关后，现有引擎的诊断结果与 P0 一致，原配置和前缀保持不变 |

**决策点**：上表全部通过后才接入动态加载器。若页权限、上下文隔离或停止机制失败，优先修复执行器。没有 JIT 时可完成解释器验证，但不得据此判定 Steam 的性能可接受。

## 5. 后续里程碑

| 阶段 | 开发任务 | 进入下一阶段的证据 |
|---|---|---|
| P2 · 运行库 | 扩充指令、内存映射、文件和时间调用。先运行静态小工具，再接入 glibc 加载器、辅助向量、TLS 和共享库 | 动态链接样本能读取文件、创建线程并退出。诊断报告列出未实现调用及其影响 |
| P3 · 多进程 | 验证任务创建、执行替换、等待回收、信号、futex、管道、共享内存和本地套接字 | 父子任务可在相同虚拟地址保存不同数据，共享区内容一致。子任务异常退出后父任务继续运行 |
| P4 · 显示与输入 | 先接入最小 X11 显示服务及软件帧输出，验证文字、键鼠、触摸、缩放、前后台切换 | 测试应用持续刷新且能正确接收输入，再用独立 CEF 样本验证渲染子进程 |
| P5 · ARM64 Steam | 在隔离目录按架构核对加载器、依赖和更新后的文件。先验证客户端，再验证 WebHelper、网络和持久化 | 冷启动到可交互的登录页，重启后无需重新安装。实际登录和游戏下载分别验收 |
| P6 · Proton | 独立验证 ARM64 Wine、FEX、ARM64EC/WoW64、图形转译和每游戏前缀。检查嵌套代码生成与内存压力 | 先跑自制 Windows 控制台和图形样本，再测试一款已拥有且可离线运行的游戏，记录兼容性和帧时间 |

P5 和 P6 分别验收。若主要目标是 Proton，可在 P3、P4 通过后独立启动 P6 的离线样本。若 FEX 在客户环境内生成的 ARM64 代码还需被外层再次翻译，应单独测量开销，不能假定现有 Wine iOS 的图形与 FEX 组件可直接加载进 Linux。

## 6. 比较方案、投入条件与回退

**短期对照路线**：沿现有 x86_64 Linux 后端，先用独立样本验证通用 ELF 入口，再测试 Valve 的 `steamrt64/steam`。该入口可避开旧的 32 位启动器，仍需验证运行库、子进程和图形服务。不要通过替换现有 Wine 可执行文件来测试。

同一设备、相同电量及温度区间、相同程序版本和输入下，对比 ARM64 与 x86_64 两种构建。每组建议至少 5 次冷启动，报告中位数、范围、峰值内存、代码缓存、超时和系统内存警告。图形阶段固定分辨率与画质，记录真实呈现帧的 P50/P95 帧时间、持续运行 15 分钟后的温度状态及异常退出。仅在两条路径都能完成同一工作负载时比较。

| 观察结果 | 处理决定 |
|---|---|
| ARM64 执行正确，动态翻译在目标设备可用，且有内存、性能或兼容性收益 | 继续投入 ARM64 后端，保留 x86_64 对照 |
| ARM64 只能解释执行，或开销抵消收益 | 保留离线诊断，优先验证 x86_64 Steam。暂缓 ARM64 游戏适配 |
| 两条路径都卡在进程隔离、CEF 或图形 | 先解决共同依赖，暂停扩展发行版和桌面组件 |
| 出现宿主崩溃、数据串用、内存压力终止或原有引擎回归 | 停止实验发布，关闭入口并重启应用。只清理独立实验目录，不触碰已有运行库和存档 |

8 GB 是设备物理内存，不能当作应用可用额度。以真机的进程内存和系统压力记录决定缓存及并发上限。首轮不承诺 Steam 可登录、游戏可启动或帧率提升。

## 7. 实现依据

- DroidDeck 的 [NativeGuest 启动代码](https://github.com/Droid-Deck/DroidDeck/blob/c76af664a7fe5e358459f1d23cbdfdd2806506db/app/src/main/java/com/droiddeck/launcher/runtime/NativeGuest.kt#L99-L165)与[预加载层说明](https://github.com/Droid-Deck/DroidDeck/blob/c76af664a7fe5e358459f1d23cbdfdd2806506db/tools/nativeguest/README.md)。
- 上游 [LKD 的 ELF 检查](https://github.com/Zagrios/voile-lkd/blob/9a210e623bc38a67904b36a040304d0ae9ff72f2/lkd/src/task/exec.c#L55-L58)与 [fexdarwin 加载器](https://github.com/Zagrios/voile-lkd/blob/9a210e623bc38a67904b36a040304d0ae9ff72f2/fexdarwin/src/ElfLoader.cpp#L57)。
- mdeck 的 [Swift 启动端](../app/Madeira/ObeliskLinux.swift)、[Obelisk 接口](../integration/ObeliskCore/ObeliskCore.h)、[源码版本](../integration/ObeliskCore/SOURCES.md)和[可选资源说明](../tools/obelisk/README.md)。
- Apple 的 [ARM64 ABI 约定](https://developer.apple.com/documentation/xcode/writing-arm64-code-for-apple-platforms)与 [iPadOS 运行时安全机制](https://support.apple.com/guide/security/sec15bfe098e/web)，以及 [Linux 系统调用约定](https://man7.org/linux/man-pages/man2/syscall.2.html)。
