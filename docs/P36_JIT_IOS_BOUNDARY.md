# P3.6 · iPad 上的 JIT 缓存归属与回退

2026-12-26 · 源码审查。本文讨论 mdeck 已有内存的使用边界。没有用 iPad 真机验证，也没有改变签名或授权方式。

## 哪些接口可以复用

| 接口 | 能确认的事实 | 对 NativeGuest 的约束 |
|---|---|---|
| [StikJITHelper.ready 和 allocatePool](../app/Madeira/StikJITHelper.swift) | `ready` 检查应用的调试状态及池或调试器是否就绪。已有 `preparedPool` 时，分配请求可返回同一对映射 | `poolTaken` 表示进程已准备内存池。这个布尔值无法证明当前持有人、空闲字节数或独占权。调用两次分配函数也不能保证获得两块独立内存 |
| [AppEntryJIT](../app/Madeira/AppEntryJIT.swift) 与 [入口探针](../app/Madeira/AppEntryJITProbe.c) | 探针只暂用已绑定窗口的少量字节，随后恢复。探针锁保护一次探测。Wine 启动交接会永久封停本进程的入口探测 | 可复用会话状态和探测结果。探测返回 42 只证明当时的测试成功。NativeGuest 还需要覆盖整个执行期的独占使用权 |
| [Wine 启动流程](../app/Madeira/ContentView.swift) | `runWineFullSequence` 先经 `deferLaunchUntilProbeFinishes`，随后才调用 `allocatePool` 并启动 Wine | NativeGuest 持有代码缓存时，Wine 必须等待。单次查询 Wine 进程是否存在无法覆盖已经排队的启动 |
| [ObeliskLinuxSession](../app/Madeira/ObeliskLinux.swift) 与 [ObeliskCore](../integration/ObeliskCore/ObeliskCore.cpp) | 两个 Linux 启动入口都检查 `poolTaken` 和运行中状态。Obelisk 自己打开 arena。其探针会覆盖指定位置的指令 | 仅参考检查和生命周期。不要调用 `md_obelisk_arena_open` 接管已分配的 arena，也不要用 `md_obelisk_jit_probe` 探测有内容的缓存。`md_obelisk_arena_used` 无法分配或锁定空闲区 |
| [NativeGuest 发布器](../integration/LinuxArm64/GuestPublisher.inc) 与 [缓存接口](../integration/LinuxArm64/GuestJIT.h) | `ng_jit_create_arena` 接受外部提供的可读执行视图 RX 和可读写视图 RW，检查地址、权限和别名。iOS 上 `ng_jit_create_host` 返回空指针 | 只向发布器提供同一专用区域的两个视图。发布器会临时写入标记检查别名，调用构造函数前就必须持有独占权 |

## 从准备到归还

主应用的 [LinuxArm64JIT](../app/Madeira/LinuxArm64JIT.swift) 只在 Debug 且未定义 `NATIVEGUEST_STANDALONE` 的构建中可用。入口状态机的 `beginNativeGuest()` 与 `endNativeGuest(restored:)` 在主线程串行处理借用和归还。`StikJITHelper.nativeGuestWindow()` 只查看预备池，不发起新的授权或分配请求。

1. **取得独占权。** 使用主应用选择的现有 JIT 模式。确认当前池已准备，探测没有失败，Wine、wineserver 和 Obelisk 没有运行或正在移交。分配器只在准备阶段加锁，不能将这把锁误当作执行期的持有凭证。
2. **检查范围。** 只借用池管理方明确交出的连续空白区域，排除首部跳板、探针位置、分段空洞及已经交给 Wine 或 FEX 的页面。64 KiB 是当前诊断可用的预留大小。发布器按 `NG_JIT_SLOTS + 1` 个槽计算所需容量，每槽按 64 字节向上对齐。多出的槽用于替换尚未释放的旧块。只检查零字节无法证明这块内存可供独占。
3. **绑定并运行。** 缓存归同一执行者管理。发布器将生成的代码复制到 RW 视图，完成缓存同步并核对 RX 视图。客户 ELF 只作为数据读取。缓存未建立或发布失败时使用解释器。仅有权限状态、探针通过或缓存对象都不能证明实际执行了 JIT 指令。
4. **处理竞争。** 持有期间不允许新的入口探测、重复启用或 Wine 交接抢占该区域。切后台、取消和关闭视图可能先于工作线程退出。工作任务必须强持有整个借用对象直至最后一次 C 调用完成，避免只保留缓存指针导致提前归还。解除绑定并释放所有块后，才能归还区域。若清理检查失败，阻止复用有问题的池并报告原因。
5. **恢复原流程。** 存在等待中的 Wine 启动时，继续原来的交接检查。否则按前台状态恢复入口监测。不要把 `jit_entry_probe_release` 用作临时暂停，因为它会封停后续探测。

独立的 [NG Debug 打包脚本](../tools/nativeguest/package.sh) 没有编译主应用的 StikJITHelper、Wine 或 Obelisk。独立诊断不能继承另一个应用进程的 JIT 内存。无法获得授权缓存时，报告要明确显示解释执行，并保留测试结果。

## 真机验收

| 场景 | 应观察到的结果 |
|---|---|
| 主应用没有可用授权缓存、探测失败或仍在准备 | 解释器可以完成诊断。报告说明回退原因，不输出虚假的加速比 |
| 脚本模式和内置模式分别运行同一个测试 | 分别记录编译块数、缓存命中数、原生执行的客户指令数及回退情况。先比较输出、退出码和客户步数，再比较耗时。预解码访存单独统计 |
| 诊断期间点击启动 Wine，随后取消诊断 | 工作线程退出、释放缓存并确认归还后，Wine 才能接管。清理失败时不继续启动 |
| 诊断期间切换前后台，重复打开诊断 | 不出现并发持有人或探针写入冲突。原始池内容保持完整，重复测试结果一致 |
| 已运行 Wine 或 Obelisk | 不从运行中的后端借用代码页。原有会话和重启要求保持不变 |

主机测试可验证代码发射、缓存行为和失败回退。QEMU 中执行已生成的 ARM64 指令可以验证计算结果。iPad 上的授权状态、进程交接及性能仍需单独记录。
