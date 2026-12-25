# ARM64 Linux 对照测试

[reference.py](reference.py) 用 Clang 和 LLD 交叉编译九个不依赖 libc 的 Linux ARM64 ELF，再把同一批文件分别交给 Linux 和 NativeGuest。每个样本的退出码和标准输出字节必须同时符合预期且两端一致。脚本只使用本机工具，不联网，不安装软件。

## 运行

在使用 4 KiB 页的 AArch64 Linux 主机上可直接运行。需要 Python 3、Clang、ld.lld 和本机 C 开发环境。

```sh
python3 tests/linux-arm64/reference.py
```

在其他架构的主机上，提供本机的 QEMU 系统模拟器和已解压的 ARM64 Linux 内核 Image。内核应内置 initramfs、PL011 串口和 Unix 域套接字支持。脚本生成一次性 initramfs，在没有网络接口和宿主磁盘的虚拟机内运行 [PID 1](reference-init.c)。PID 1 逐项启动测试，收集管道字节和 wait4 状态，通过串口输出记录并关机。

```sh
python3 tests/linux-arm64/reference.py --qemu /path/to/qemu-system-aarch64 --kernel /path/to/Image
```

在 QEMU 模式下追加 `--jit` 可单独检查 JIT 发射器生成的 ARM64 指令。也可用 `--native-probe /path/to/extra.elf` 附加一个受信任的静态 ARM64 程序，单独验证它在 Linux 上退出 0。这些单端测试不会计入双端结果。

## 2026-12-26 复测记录

在 Windows x86_64 上使用 [QEMU 7.2.0 Windows 32 位宿主版](https://qemu.weilnetz.de/w32/qemu-w32-setup-20221230.exe)，下载后按[发行方 SHA-512](https://qemu.weilnetz.de/w32/qemu-w32-setup-20221230.sha512) 校验。客户机为 Cortex-A72，内核自报 `Linux 6.12.115-0-virt aarch64`。使用 [Alpine 3.21 netboot 内核](https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/netboot/vmlinuz-virt) 的 gzip 载荷，解压后 Image 的 SHA-256 为 `6d90e70a5125223624417f3a3c5b3a3f2e4a9d4c5d2d67ab8eaaeafd946a0eae`。发行目录可能更新，复测时以程序输出的哈希和 uname 为准。

| 样本 | 两端均通过的检查 |
|---|---|
| `_start`、`tls` | 输出、退出 42、线程指针 |
| `bad_ptr`、`unknown` | EFAULT 和 ENOSYS 对应退出码 242、218 |
| `p3_ipc`、`p3-hello`、`p3-futex` | 管道、进程回收、匿名共享页、本地双向通信及跨进程等待与唤醒 |
| `reference-memory` | 8 KiB 私有映射的零初始化及间隔写入，FNV-1a 摘要小端字节为 `34 1f 34 f2` |
| `p35-io` | 本地套接字、epoll、传递文件描述符、已删除文件的共享映射及 futex 超时 |

结果为 **9/9**。这里验证了标准 ARM64 Linux 内核行为。CPU 由 QEMU 模拟，结果不能用于推断 iPad 的性能、发热或 JIT 权限。
