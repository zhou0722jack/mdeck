# NativeGuest JIT 调用约定复核

从仓库根目录运行 `python3 tests/host/check-jit-abi.py`。需要支持 AArch64 和 x86-64 目标的 Clang 以及宿主 C 运行库。脚本在临时目录编译 [GuestJIT.h](GuestJIT.h) 的调用样本和真实的代码发射器。

| Clang 目标 | 首参数 | 尾调用样本中的函数指针 | 当前用途 |
|---|---|---|---|
| arm64-apple-ios18.0 | x0 | x1，BR | 普通 ARM64 应用 ABI |
| arm64e-apple-ios18.0 | x0 | x1，BRAAZ | 函数指针认证，内置发布器返回空指针 |
| aarch64-linux-gnu | x0 | x1，BR | ARM64 Linux ABI |
| x86_64-pc-windows-msvc | RCX | RDX，JMP | Windows 宿主验证 |
| x86_64-linux-gnu | RDI | RSI，JMP | System V 调用约定 |

这里的首参数指向客户寄存器数组。表中的函数指针位置仅针对复核脚本的二参数调用样本。脚本使用独立 C 头文件并生成汇编，不依赖 iOS SDK。此步骤无法证明应用可签名、可安装或能在设备上获得 JIT 权限。

## 代码块与内存

脚本检查 32 个标量和 32 个向量满长度 ADD 块。每块从 BTI C 开始，以 RET 返回。标量临时寄存器范围为 x1 至 x15，访存基址为 x0。客户 x18 只对应寄存器数组中的数据。向量块只使用 q0、q1 作为临时寄存器。样本覆盖全部客户整数与向量寄存器索引，含寄存器重用和高位偏移。

代码池按宿主分配粒度授予，槽位按 64 字节对齐。当前 64 个缓存项和一个替换用备用槽，每槽 576 字节，共需 37,440 字节。64 KiB 独占范围可容纳整个缓存，在 16 KiB 宿主页设备上相当于四页。不要按客户的 4 KiB 页修改宿主的执行权限。

在 Apple 平台，独立写入和执行视图分别同步数据缓存与指令缓存。Windows 使用 FlushInstructionCache，Linux 使用编译器的缓存同步接口。脚本对这些路径和 arm64e 的回退条件做源码检查。宿主实测另见 [check-publisher.c](../../tests/linux-arm64/check-publisher.c) 和 [check-jit.c](../../tests/linux-arm64/check-jit.c)。

普通 arm64 与 arm64e 是不同的目标 ABI。Apple 硬件支持指针认证，并不代表普通 arm64 编译目标自动变成 arm64e。当前不支持 arm64e 代码发布。任何平台无法获得已授权的独占执行缓存时，都应保留解释执行。
