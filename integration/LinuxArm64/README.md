# NativeGuest · ARM64 Linux 离线诊断

这个原型在宿主进程内解释执行 AArch64 Linux 程序。P1 是可嵌入应用的离线诊断，P2 增加了本机命令测试、静态 BusyBox 和显式提供的 musl 动态加载器。程序只使用普通数据内存，无需 JIT、Wine 或 Obelisk。当前结果不能用于估计游戏性能。完整路线见[移植方案](../../docs/NATIVEGUEST_IOS_PLAN_ZH_CN.md)。

## 本机复测

从仓库根目录运行。依赖 Python 3、带 AArch64 支持的 Clang、LLVM 的 `ld.lld` 和宿主 C 工具链。第二条命令还需要 Swift 编译器。

```sh
python3 tests/host/check-linux-arm64.py
python3 tests/host/check-linux-arm64.py --swift
```

脚本在临时目录交叉编译 [guest.S](../../tests/linux-arm64/guest.S)，用[链接脚本](../../tests/linux-arm64/fixture.ld)分别生成七个入口不同的静态 ELF。它检查各入口的加载段与内置样本是否一致，并编译运行内存、CPU 和会话测试。更改样本后用 `--update-sample` 重建 `NGSampleData.inc`，检查生成的差异。正常测试不会改写仓库。

`--swift` 会提取应用中不依赖 SwiftUI 的诊断函数，使用本机的页大小查询接口并链接同一套 C 源码。此项不验证 SwiftUI、签名或真机内存行为。

## P2 真实 Linux 程序测试

基础测试全程离线。可选测试使用 Debian bookworm 的 ARM64 BusyBox 1.35.0 和 musl 1.2.3。第一条命令按固定版本下载并校验软件包和 ELF，只提取两个文件至指定的本机临时目录。第二条命令离线运行。测试文件不用加入 Git 或应用包。

```sh
python3 tests/linux-arm64/fetch-busybox.py /tmp/mdeck-ng --musl
python3 tests/host/check-linux-arm64.py --fixtures /tmp/mdeck-ng --swift
```

Windows PowerShell 下可将两处目录换为 `"$env:TEMP\mdeck-ng-busybox"`，使用本机 Python 3 的可执行文件。提供的目录应只包含已验证的测试文件。运行器仅用于受信任的 ELF。

- **静态程序**　调用 `ng_load_program` 设置 16 字节对齐的启动栈、参数、固定环境和辅助向量。BusyBox 由 glibc 静态链接。17 组用例逐字节比较标准输出、标准错误和退出码，覆盖 `uname -m`、`ls /`、`cat /etc/os-release`、浮点数格式化、Shell 内建命令及失败路径。
- **动态程序**　将 [musl-hello.c](../../tests/linux-arm64/musl-hello.c) 交叉编译为 PIE。裸加载时应拒绝该文件。调用 `ng_load_musl` 时，程序的 PT_INTERP 必须是 `/lib/ld-musl-aarch64.so.1`，由调用者显式传入兼作加载器和 libc 的 ARM64 musl。客户加载器完成重定位及 TLS 初始化。样本分配内存、读取虚拟文件、打印线程局部变量 42 并退出。没有加载其他共享库，未验证动态 glibc。
- **命令行调试**　[run-elf.c](../../tests/linux-arm64/run-elf.c) 仅在宿主测试中使用。参数是 `[--musl libc.so] ELF 客户argv0 [参数...]`。设置 `NG_TRACE=1` 时输出系统调用结果和停止位置。每次运行上限为一千万条解释指令。测试未实现交互终端、管道或外部子进程。

## iPad 调试（P1 内置样本）

1. 使用 Madeira 应用的 Debug 配置。进入设置的“诊断”区，打开 **NativeGuest · Linux ARM64**，点击“运行 ARM64 样本”。Release 构建排除了诊断入口和执行器。
2. 查看结果。当前版本期望 `PASS`、总计 255 步、20/20、退出码 42 和文本 `hello from linux-arm64`。单次正常样本执行 8 条指令。下表六项均符合预期才通过。
3. 分享诊断文本，记录设备、系统版本、构建号和实际页大小。独立进行三次应用冷启动，比较退出前后内存占用，再复测现有引擎。Windows 本机测试不计入真机验收。

| 入口 | 预期行为 |
|---|---|
| `tls` | x18 和客户线程指针传递 42，客户可写页往返读写，退出 42。宿主测试另核对 NZCV 和双上下文隔离 |
| `write_rx` | 写入代码页，执行器返回数据访问错误 |
| `exec_rw` | 跳入数据页，执行器返回取指错误 |
| `bad_ptr` | 无效客户地址令 write 返回 −14，作为 Linux 退出状态取低 8 位得到 242 |
| `unknown` | 系统调用 999 返回 −38，退出 218 |
| `loop` | 达到 64 步上限后停止，宿主保持运行 |

## 实现范围

- 仅支持小端宿主和受信任的 Linux AArch64 ELF。支持静态 `ET_EXEC`、自行重定位的静态 PIE 和上述 musl 程序。Debug 界面仅运行内置 P1 样本，不提供外部文件导入。宿主测试的解释器不构成安全沙箱。
- 64 MiB 客户地址范围，按 4 KiB 分配普通数据页。取指、读、写分别检查权限。样本的 RX 和 RW 段落在同一 16 KiB 对齐区间内的不同客户页。该测试不创建宿主可执行映射。
- 进程模式的映像和堆位于 0–32 MiB，匿名映射位于 32–60 MiB，解释器映像位于 60–63 MiB，栈位于最后 1 MiB。没有通用文件映射和共享内存。指令覆盖常用整数、访存、分支、部分 NEON 和标量浮点。原子指令限单线程语义，未完整模拟浮点异常。
- 只读虚拟目录与宿主磁盘隔离。`uname`、用户 ID、时钟及 `/etc/os-release` 描述的是模拟环境。时钟从 2024 年 1 月 1 日 UTC 起每条指令推进一微秒。标准输出、错误各限 4096 字节。未知指令停止，未实现的系统调用返回 Linux ENOSYS。BusyBox 启动中的 `set_robust_list`、`rseq`、`getrandom` 依赖客户程序自行降级。
- 每个会话由单一调用者管理。只在执行片之间取消。退出和错误不会终止宿主。诊断界面每 16 步检查取消和两秒总超时。
- 验证记录为 Windows x86_64、4 KiB 宿主页，C 与 Swift 诊断均通过。iPad 真机、标准 ARM64 Linux 对照和完整 Xcode 类型检查尚未完成。
