# P3.6 · NativeGuest ARM64 JIT 设计与复核矩阵

2026-12-26 · `codex/linux-arm64` · iPad 动态执行与性能待验收

## 复核结果

Windows x86_64、Clang 21.1.6、优化级别 `-O2`，5 对独立宿主进程交替运行。两条路径都执行 1,000,034 步，输出一致，退出码都是 42。[原始计时和计数](../tests/linux-arm64/p36-windows.json)包含每次测量及编译输入摘要。

| 同一份 P3.6 ELF | 解释器中位耗时 | JIT 模式中位耗时 | 逐对倍率中位数 |
|---|---:|---:|---:|
| 首次执行，含编译 | 64.68 ms | 6.12 ms | 10.53× |
| 新会话复用缓存 | 64.63 ms | 6.04 ms | 10.69× |

首次执行中，749,462 步由原生块执行，其中 187,500 步为向量运算。另有 187,502 步预解码访存、62,505 次分支、2 次客户系统调用、563 步解释回退。原生块覆盖率约 74.94%。5 对进程两轮中的最高工作集分别为解释器 6,762,496 字节和 JIT 6,516,736 字节。这个差值不足以判断实际应用的内存收益。

用 QEMU 启动 Linux 6.12.115-0-virt aarch64 后，10 份 ELF 的输出和退出状态与 NativeGuest 一致。另把发射器生成的 ARM64 指令放入独立 ELF，逐一核对 31 个通用寄存器和 32 个向量寄存器。[对照说明](../tests/linux-arm64/reference.md)记录了 QEMU 的限制。

## 在 iPad 上复测

1. 使用 mdeck 主应用 Debug 构建，按原流程选择脚本或内置 JIT。等 A 区探测成功，在启动 Wine 前进入「设置 → 诊断 → NativeGuest · Linux ARM64 → 对比解释器和 JIT」。
2. 每种模式执行三轮，第二轮反转执行顺序，复用同一个缓存。界面倍率按两组中位耗时相除，与桌面五对独立进程的计算口径分开记录。报告中的执行计数合计三轮。使用分享按钮保存结果。
3. 如果内存池不可用，只运行解释器并显示原因。未真正执行机器码、发布失败、结果不一致或取消时不报告加速比。独立 NG Debug 版只提供「运行 P3.6 解释器测试」。
4. 分别验证两种授权模式、取消和前后台切换，确认结束后原有 Wine 启动可用。尚无本版本实机记录。

## 这轮要回答的问题

同一份 ARM64 Linux ELF 交给解释器和可选 JIT 后，两个执行路径是否产生一致的结果？在结果一致的前提下，首次翻译成本、热缓存收益和内存开销各有多大？

Build #5 的 iPad 报告提供了解释器基线。20 次启动和 8 项检查通过，宿主页为 16 KiB，60 秒负载期间系统热状态保持 nominal，内存警告为零。该负载只重复一条跳转，约 6,635 万步/秒。P3.6 使用混合指令负载，速度对比必须在同一版程序内重跑两种模式。

## 对照负载

[测试程序 p36.S](../tests/linux-arm64/p36.S) 每轮执行 9 条整数指令、3 条标量访存、3 条向量指令和 1 条条件跳转。62,500 轮共执行 1,000,000 条循环体指令。另计准备、校验和退出指令。程序检查累加值 750,000 及向量各字节 0x6d，成功时输出 `p36 jit workload ok` 和换行，退出码为 42。

先核对标准输出、标准错误、退出码、终止状态和总步数，再比较时间。任何一项结果不同，都要记录失败并暂停报告性能倍率。若发布器未获授权或测试被取消，保留原因。只有实际进入过本机代码块，才能把这一轮计作 JIT 实测。

## 执行路径

| 环节 | 设计与检查点 |
|---|---|
| 选择执行器 | 未绑定缓存时走解释器。缓存只绑定到本会话，子进程和新执行映像从未绑定状态开始。保留原有调度、取消和时间片预算。 |
| 整数块 | [整数发射器](../integration/LinuxArm64/GuestJIT.inc)识别常量构造、非设标志加减和逻辑移位等子集。ARM64 分配器使用 x1–x15 保存中间值，客户 x18 的内容保存在客户状态中。 |
| 向量块 | [向量发射器](../integration/LinuxArm64/GuestJITVector.inc)处理选定的整数 NEON 运算，包含测试负载里的 EOR 和 ADD。x64 使用等效 SSE2 指令。浮点语义与异常需单独验证。 |
| 访存 | [访存预解码](../integration/LinuxArm64/GuestJITMemory.inc)缓存寄存器号、宽度和偏移。每次访问仍经 `ng_read` 或 `ng_write` 检查。失败时 PC 指向出错指令，不能提前提交基址写回。 |
| 分支和系统调用 | 逐项确认跳转目标、PC 更新、步数和异常行为。系统调用仍须经 NativeGuest 的 Linux 接口。分支、调度及系统调用的计数单列。 |
| 缓存与失效 | 每个块最多 16 条指令。命中前确认原始指令与当前取指权限，覆盖同地址改写、解除权限、重映射、缓存替换等场景。 |
| 内存发布 | [发布器](../integration/LinuxArm64/GuestPublisher.inc)由宿主管理。桌面测试可经 `ng_jit_create_host` 申请缓存。iPad 必须由宿主提供合法、空闲、独占的代码区，再经 `ng_jit_create_arena` 检查双视图。 |

### 所有权与回退

[缓存接口](../integration/LinuxArm64/GuestJIT.h)将发布、释放和执行分开。宿主须保证代码区在最后一次执行和释放前持续有效。按以下顺序结束会话。

1. 停止发起新的执行片，等待当前片返回。
2. 读取 `ng_jit_stats`，用 `ng_jit_attach(guest, NULL)` 解除绑定。
3. 如不再复用缓存，调用 `ng_jit_free` 释放其中的入口，再归还独占区域。

脚本 JIT 或内置 JIT 的就绪标记只描述应用已有能力。独立诊断 IPA、mdeck 主应用、桌面测试程序的资源和授权分别判断。若宿主无法借出专用区、内存视图校验失败或发布被拒，继续用解释器。不得与 Wine、FEX 或入口探针共享正在使用的代码区。详见 [iOS 接入边界](P36_JIT_IOS_BOUNDARY.md) 与 [ABI 检查](../tests/host/check-jit-abi.py)。

## 复核矩阵

下表列出验收要求。仅有测试文件或完成编译不能证明测试通过。运行记录应附上提交号、宿主架构、命令、结果和跳过原因。

| 复核项 | 可重复检查 | 通过依据 |
|---|---|---|
| 整数与缓存 | [check-jit.c](../tests/linux-arm64/check-jit.c) | 对照寄存器、PC 和步数。写入替换代码、撤销执行权限后不能重用旧结果。 |
| 代码区 | [check-publisher.c](../tests/linux-arm64/check-publisher.c) | 宿主拒绝无效的代码区。成功发布、替换和释放路径均无残留引用。 |
| 回退 | [check-jit-fallback.c](../tests/linux-arm64/check-jit-fallback.c) | 受限场景继续执行，退出结果和错误语义与解释器一致。 |
| 访存 | [check-jit-memory.c](../tests/linux-arm64/check-jit-memory.c) | 覆盖跨页、写保护、重映射与步数预算。预解码访问不计入机器码指令数量。 |
| 分支 | [分支差分](../tests/linux-arm64/check-jit-branch.c) | 核对正向、反向、条件标志、位测试、X30 返回地址和跨页取指。 |
| 向量 | [宿主向量差分](../tests/linux-arm64/check-jit-vector.c)与 ARM64 Linux 编码探针 | 逐字节核对结果，覆盖目标与源寄存器重叠以及向量高位清零。 |
| 整体回归 | [宿主测试入口](../tests/host/check-linux-arm64.py) | 复跑 CPU、内存、线程、信号、进程、文件系统、通信和原 Swift 诊断。单列 SKIP。 |
| ARM64 Linux | [系统对照](../tests/linux-arm64/reference.py) | 对照同一 ELF 的输出和退出状态。将发射器输出单独编入 ELF 验证 ARM64 机器码。 |
| 同负载性能 | [解释器与 JIT 交替对照](../tests/linux-arm64/jit-baseline.py) | 分开报告首次执行与缓存复用。若本机代码执行数为零，标为回退或不可用。 |
| iPad 真机 | 两种模式分别运行同一负载，记录构建号、页大小、缓存状态、峰值内存及系统热状态 | 需要新版本设备报告。另验证取消、前后台切换，以及随后启动 Wine 的回归。 |

## 复测步骤

在仓库根目录运行。依赖与镜像准备见 [NativeGuest 说明](../integration/LinuxArm64/README.md)。

```sh
python3 tests/linux-arm64/build-p36.py
python3 tests/host/check-jit-abi.py
python3 tests/host/check-jit-lease.py
python3 tests/host/check-linux-arm64.py --swift
python3 tests/linux-arm64/reference.py --qemu /path/to/qemu-system-aarch64 --kernel /path/to/Image --jit
python3 tests/linux-arm64/jit-baseline.py --runs 5 --output nativeguest-jit.json
```

沿用 [P3.5 基线工具](../tests/linux-arm64/BASELINE.md) 可检查原有解释器是否退化。上例的 P3.6 基准按 5 对独立进程交替运行。每个进程先执行一次，再新建会话复跑一次，JIT 组保留前一次缓存。只统计 `ng_run` 执行时间，首次执行包含翻译与发布，不包含加载 ELF 或释放会话。每对取解释器耗时除以 JIT 耗时，再对倍率取中位数。小于 1 表示该负载变慢。输出路径请使用新文件。

### 如何判断结果

- `compiled` 表示成功发布的块数，`rejected` 记录发布拒绝。缓存命中次数与执行的客户指令数是不同量纲。跨会话复用缓存时按[统计口径](P36_JIT_STATS_ZH_CN.md)取本轮增量。
- `instructions` 记录由机器码执行的客户指令。向量子计数 `vector_instructions` 不能重复相加。预解码访存单列为 `memory_instructions`。
- ARM64 Linux 系统模拟可核对生成代码的运算结果。iPad 权限、代码发布、缓存维护和发热需在实体设备上验证。
- 该负载不含 Chromium、Steam、Proton 或 GPU 工作量。游戏帧率仍需图形和游戏阶段的独立测试。
