# ARM64 Linux 对照测试

[reference.py](reference.py) 用 Clang 和 LLD 交叉编译十个不依赖 libc 的 Linux ARM64 ELF，再把同一批文件分别交给 Linux 和 NativeGuest。每个样本的退出码和标准输出字节必须同时符合预期且两端一致。脚本只使用本机工具，不联网，不安装软件。

## 运行

在使用 4 KiB 页的 AArch64 Linux 主机上可直接运行。需要 Python 3、Clang、ld.lld 和本机 C 开发环境。

```sh
python3 tests/linux-arm64/reference.py
```

在其他架构的主机上，提供本机的 QEMU 系统模拟器和已解压的 ARM64 Linux 内核 Image。内核应内置 initramfs、PL011 串口和 Unix 域套接字支持。脚本生成一次性 initramfs，在没有网络接口和宿主磁盘的虚拟机内运行 [PID 1](reference-init.c)。PID 1 逐项启动测试，收集管道字节和 wait4 状态，通过串口输出记录并关机。

```sh
python3 tests/linux-arm64/reference.py --qemu /path/to/qemu-system-aarch64 --kernel /path/to/Image --jit
```

两种模式都可追加 `--jit`。宿主编译 [reference-jit.c](reference-jit.c)，用当前的发射器生成一个 16 条输入指令的整数块和一个 13 条输入指令的 NEON 块。[jit-native.S](jit-native.S) 把原始指令和翻译结果静态链接到同一个 ELF，分别使用相同的初始状态执行，核对全部 31 个通用寄存器、32 个向量寄存器和中间的保护字。测试涵盖寄存器分配、算术移位、32 位截断、向量别名和低 64 位结果的高位清零。

QEMU 采用单线程 TCG 和 32 MiB 翻译缓存。本次使用的 Windows 32 位 QEMU 7.2 宿主进程曾在第一个向量测试时以 `0xC0000005` 退出。脚本仅在该宿主异常时记录警告并重启虚拟机，最多重试四次。客户程序结果不符时立即判定失败。QEMU 模式可用 `--native-probe /path/to/extra.elf` 附加一个受信任的静态 ARM64 程序，单独验证它在 Linux 上退出 0。这些单端测试不会计入双端结果。

## 2026-12-26 复测记录

在 Windows x86_64 上使用 [QEMU 7.2.0 Windows 32 位宿主版](https://qemu.weilnetz.de/w32/qemu-w32-setup-20221230.exe)，下载后按[发行方 SHA-512](https://qemu.weilnetz.de/w32/qemu-w32-setup-20221230.sha512) 校验。客户机为 Cortex-A72，内核自报 `Linux 6.12.115-0-virt aarch64`。使用 [Alpine 3.21 netboot 内核](https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/netboot/vmlinuz-virt) 的 gzip 载荷，解压后 Image 的 SHA-256 为 `6d90e70a5125223624417f3a3c5b3a3f2e4a9d4c5d2d67ab8eaaeafd946a0eae`。发行目录可能更新，复测时以程序输出的哈希和 uname 为准。

| 样本 | 两端均通过的检查 |
|---|---|
| `_start`、`tls` | 输出、退出 42、线程指针 |
| `bad_ptr`、`unknown` | EFAULT 和 ENOSYS 对应退出码 242、218 |
| `p3_ipc`、`p3-hello`、`p3-futex` | 管道、进程回收、匿名共享页、本地双向通信及跨进程等待与唤醒 |
| `reference-memory` | 8 KiB 私有映射的零初始化及间隔写入，FNV-1a 摘要小端字节为 `34 1f 34 f2` |
| `p35-io` | 本地套接字、epoll、传递文件描述符、已删除文件的共享映射及 futex 超时 |
| [p36](p36.S) | 62,500 轮整数、内存、NEON 和循环分支，标准输出 `p36 jit workload ok` 并退出 42 |

双端结果为 **10/10**。附加的整数和 NEON 译码块寄存器核对也通过。双端测试中 NativeGuest 采用解释执行，附加对照只检查发射后的 ARM64 代码语义。CPU 由 QEMU 模拟，测试不涉及 iPad 的动态代码发布、性能、发热或 JIT 权限。
