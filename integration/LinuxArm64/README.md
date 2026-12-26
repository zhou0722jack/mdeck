# NativeGuest · ARM64 Linux 离线诊断

**P3.6**　mdeck 主应用 Debug 增加了解释器与 JIT 同负载对比。独立 IPA 只运行解释器。见[复核报告和设备操作](../../docs/P36_JIT_PLAN_ZH_CN.md)、[发布器](GuestPublisher.md)和[统计字段](../../docs/P36_JIT_STATS_ZH_CN.md)。

NativeGuest 在宿主进程内运行 AArch64 Linux 程序。Debug 默认离线，使用解释器，不需要 Wine、Obelisk 或 JIT。P3.5 已加入可写目录、进程通信和可选网络与算术块翻译。范围与实测结果见[十四项复核](../../docs/NATIVEGUEST_IOS_PLAN_ZH_CN.md#p35)。

## 本机复测

从仓库根目录运行。依赖 Python 3、带 AArch64 支持的 Clang、LLVM 的 `ld.lld` 和宿主 C 工具链。第二条命令还需要 Swift 编译器。

```sh
python3 tests/host/check-linux-arm64.py
python3 tests/host/check-linux-arm64.py --swift
```

脚本在临时目录交叉编译 [guest.S](../../tests/linux-arm64/guest.S)，用[链接脚本](../../tests/linux-arm64/fixture.ld)分别生成八个入口不同的静态 ELF。第九个内置样本来自 [p35-io.c](../../tests/linux-arm64/p35-io.c)，由同一脚本生成 `NGIOSample.inc`。它检查各入口的加载段与内置样本是否一致，并编译运行内存、CPU 和会话测试。更改样本后用 `--update-sample` 重建 `NGSampleData.inc`，检查生成的差异。正常测试不会改写仓库。

`--swift` 会提取应用中不依赖 SwiftUI 的诊断函数，使用本机的页大小查询接口并链接同一套 C 源码。此项不验证 SwiftUI、签名或真机内存行为。

## P2 真实 Linux 程序测试

基础测试全程离线。可选测试使用 Debian bookworm 的 ARM64 BusyBox 1.35.0 和 musl 1.2.3。第一条命令按固定版本下载并校验软件包和 ELF，只提取两个文件至指定的本机临时目录。第二条命令离线运行。测试文件不用加入 Git 或应用包。

```sh
python3 tests/linux-arm64/fetch-busybox.py /tmp/mdeck-ng --musl
python3 tests/host/check-linux-arm64.py --fixtures /tmp/mdeck-ng --swift
```

Windows PowerShell 下可将两处目录换为 `"$env:TEMP\mdeck-ng-busybox"`，使用本机 Python 3 的可执行文件。提供的目录应只包含已验证的测试文件。运行器仅用于受信任的 ELF。

- **静态程序**　调用 `ng_load_program` 设置 16 字节对齐的启动栈、参数、固定环境和辅助向量。BusyBox 由 glibc 静态链接。17 组用例逐字节比较标准输出、标准错误和退出码，覆盖 `uname -m`、`ls /`、`cat /etc/os-release`、浮点数格式化、Shell 内建命令及失败路径。
- **显式 musl**　将 [musl-hello.c](../../tests/linux-arm64/musl-hello.c) 交叉编译为 PIE。裸加载时应拒绝该文件。调用 `ng_load_musl` 时，程序的 PT_INTERP 必须是 `/lib/ld-musl-aarch64.so.1`，由调用者显式传入兼作加载器和 libc 的 ARM64 musl。客户加载器完成重定位及 TLS 初始化。样本分配内存、读取虚拟文件、打印线程局部变量 42 并退出。
- **命令行调试**　[run-elf.c](../../tests/linux-arm64/run-elf.c) 支持 `[--musl libc.so] ELF 客户argv0 [参数...]` 和 `--root root.ngfs /bin/sh -c 'echo hello'`。设置 `NG_TRACE=1` 时输出系统调用结果和停止位置。每次运行上限为一千万条解释指令，父子进程共享预算。

## 从 RootFS 运行程序

从干净的临时目录开始。以下测试使用 [Debian 12 固定版本软件包](../../tests/linux-arm64/fetch-glibc.py) 的最小文件集合。脚本核对 SHA-256，只在指定目录写入测试文件。主测试脚本复制该目录后再添加探针。

```sh
python3 tests/linux-arm64/fetch-glibc.py /tmp/ng-debian
python3 tests/host/check-linux-arm64.py --debian /tmp/ng-debian --fixtures /tmp/mdeck-ng --swift
```

| 样本 | 核对内容 |
|---|---|
| Debian glibc 2.36 | 从镜像查找 PT_INTERP、libc.so.6，执行 echo、dash，缺解释器时拒绝启动 |
| [dlopen](../../tests/linux-arm64/dlopen-hello.c) | 启动后由客户加载器打开 libm.so.6，解析 sqrt，计算 1764 的平方根并关闭库 |
| [pthread](../../tests/linux-arm64/pthread-hello.c) | glibc 和 musl 各创建、回收一个线程后再创建两个，验证共享写入、独立 TID、TLS 和逆序 join |
| [fork](../../tests/linux-arm64/fork-hello.c) | 子进程改写数据后退出 42，父进程读到原值 17 和等待状态 10752 |
| Shell | 相对路径执行、连续启动外部程序、继承环境变量与父进程继续运行 |

另可传入已校验的官方 ARM64 压缩包。以下两个参数均可单独使用。测试从归档构建临时只读镜像，运行对应发行版的 shell、uname、外部命令以及 os-release 检查。

```sh
python3 tests/host/check-linux-arm64.py --ubuntu ubuntu-base-24.04.5-base-arm64.tar.gz --alpine alpine-minirootfs-3.21.3-aarch64.tar.gz
```

| 验证过的归档 | SHA-256 |
|---|---|
| [Ubuntu Base 24.04.5](https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/ubuntu-base-24.04.5-base-arm64.tar.gz) | `a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2` |
| [Alpine 3.21.3](https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-minirootfs-3.21.3-aarch64.tar.gz) | `ead8a4b37867bd19e7417dd078748e2312c0aea364403d96758d63ea8ff261ea` |

单独使用 `python3 tests/linux-arm64/import-rootfs.py SOURCE OUTPUT.ngfs` 可将目录或 tar、tar.gz、tar.xz 转换为 NGFS0001。Windows 下优先使用原始 tar，以保留 Linux 的权限和符号链接。上限为 100000 个条目、单文件 128 MiB、总镜像 512 MiB。设备节点等特殊文件会被略过。导入器不在宿主文件系统解包归档。

调用方用 `ng_root_open` 建立索引，再用 `ng_load_root` 从绝对路径启动程序。路径和链接只能解析到镜像内部。镜像字节保持只读且有效，依次调用 `ng_free`、`ng_root_close` 后才能释放。

## P3 多进程和通信

默认宿主测试会交叉编译两个不依赖 libc 的 AArch64 Linux 程序，在解释器中执行并核对输出和退出码。所有任务均在宿主进程内运行。客户 PID、信号、共享内存、管道和本地套接字都由解释器管理。

| 测试 | 验收内容 |
|---|---|
| [p3-hello.c](../../tests/linux-arm64/p3-hello.c) | 父进程写管道，子进程修改共享页并通过 Unix 流套接字回复，父进程核对状态和 EOF |
| [p3-futex.c](../../tests/linux-arm64/p3-futex.c) | 两个共享字上双向等待与唤醒，校验唤醒数和共享数据 |
| [check-multiprocess.c](../../tests/linux-arm64/check-multiprocess.c) | 同一虚拟地址的私有数据相互隔离，四个子进程逆序回收，异常退出、槽位复用和阻塞检测 |
| [check-exec-ipc.c](../../tests/linux-arm64/check-exec-ipc.c) | 父子任务替换进程映像，验证失败回滚、CLOEXEC、继承和输出不重放 |
| 可选 `--debian` | 在 dash 中串联 BusyBox 的 seq、cat 和 wc，预期输出 2500。另测读取端提前退出，父 Shell 能继续执行 |

调度器每个时间片最多执行 64 条指令。阻塞的读写和 wait4 保留 SVC 及参数，切换到其他任务。所有任务均等待且无法继续时报告 `NG_THREAD_DEADLOCK`。子进程终止时释放页和管道端点，保留状态供 wait4 读取。根任务退出即结束整个会话。

## iPad 调试（内置样本）

1. 使用 Madeira 应用的 Debug 配置。进入设置的“诊断”区，打开 **NativeGuest · Linux ARM64**，点击“运行 ARM64 样本”。Release 构建排除了诊断入口和执行器。
2. 查看结果。当前版本期望 `PASS`、20/20、退出码 42 和文本 `hello from linux-arm64`。单次正常样本执行 8 条指令。下表八项均符合预期才通过。
3. 分享诊断文本，记录设备、系统版本、构建号和实际页大小。独立进行三次应用冷启动，比较退出前后内存占用，再复测现有引擎。Windows 本机测试不计入真机验收。

| 入口 | 预期行为 |
|---|---|
| `tls` | x18 和客户线程指针传递 42，客户可写页往返读写，退出 42。宿主测试另核对 NZCV 和双上下文隔离 |
| `write_rx` | 写入代码页，执行器返回数据访问错误 |
| `exec_rw` | 跳入数据页，执行器返回取指错误 |
| `bad_ptr` | 无效客户地址令 write 返回 −14，作为 Linux 退出状态取低 8 位得到 242 |
| `unknown` | 系统调用 999 返回 −38，退出 218 |
| `loop` | 达到 64 步上限后停止，宿主保持运行 |
| `p3_ipc` | 子进程写入字节 0x88 并退出 42。父进程从管道读回该字节，验证 wait4 状态，输出 `p3 ipc ok` 并退出 0 |
| `p35-io` | 传递文件描述符、等待 epoll、共享映射并检查限时 futex。只有输出和退出码同时匹配才通过 |

## 保存客户文件

对 [run-elf.c](../../tests/linux-arm64/run-elf.c) 编译出的测试工具使用以下选项。宿主指定输入和输出快照路径。请使用同一份只读根镜像。输出文件必须是新文件，客户程序无法选择宿主路径。

```sh
run-elf --overlay-out save.ngov --root debian.ngfs /bin/dash -c 'echo ok > /tmp/state'
run-elf --overlay-in save.ngov --root debian.ngfs /bin/busybox cat /tmp/state
```

应用嵌入方可调用 [GuestOverlay.h](GuestOverlay.h) 的导出和导入函数。网络默认关闭，测试程序按需选择 [回环或显式出站模式](GuestNetwork.h)。JIT 由宿主显式提供发布器，详见[算术块 JIT](GuestJIT.md)。

## 实现范围

- 仅支持小端宿主和受信任的 Linux AArch64 ELF。支持静态 `ET_EXEC`、自行重定位的静态 PIE 和上述动态程序。Debug 界面仅运行内置样本，不提供外部文件导入。宿主测试的解释器不构成安全沙箱。
- 每个进程有 512 MiB 客户地址空间。程序映像和堆保留 0–32 MiB，mmap 使用 32–60 MiB 与 64–511 MiB，解释器和保护区占用 60–64 MiB，最后 1 MiB 为初始栈。私有零页首写时分配。单次连续映射上限 447 MiB。
- 同一进程最多 16 个线程。每个会话共享 4 个后代进程槽位，可嵌套派生。根任务退出时整个会话结束。虚拟时间按每条指令 1 µs 推进，在所有任务等待时可推进到下一个期限。
- 只读根镜像与可写层分离。可写层仅允许在 /tmp 和 /home 下生成私有数据，最多 512 项、64 MiB。没有自动保存。标准输出和错误输出各限 4096 字节。
- 仅解释器覆盖的客户指令及已适配的系统调用可运行。受限功能与未实现项见[逐项复核](../../docs/NATIVEGUEST_IOS_PLAN_ZH_CN.md#p35)。
- [ARM64 Linux 对照](../../tests/linux-arm64/reference.md)使用 QEMU 系统模拟。另有 [Windows 宿主基线和 iPad 测量流程](../../tests/linux-arm64/BASELINE.md)。尚无 Apple SDK 完整编译与 iPad 实测结果。
