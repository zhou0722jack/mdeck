# NativeGuest · ARM64 Linux 离线诊断

这个原型在宿主进程内解释执行自编译的 AArch64 Linux 程序。只用普通数据内存，无需 JIT、Wine、Obelisk、Linux 根文件系统或网络。它用于验证指令和内存语义，不能用来衡量游戏性能。完整路线见[移植方案](../../docs/NATIVEGUEST_IOS_PLAN_ZH_CN.md)。

## 本机复测

从仓库根目录运行。依赖 Python 3、带 AArch64 支持的 Clang、LLVM 的 `ld.lld` 和宿主 C 工具链。第二条命令还需要 Swift 编译器。

```sh
python3 tests/host/check-linux-arm64.py
python3 tests/host/check-linux-arm64.py --swift
```

脚本在临时目录交叉编译 [guest.S](../../tests/linux-arm64/guest.S)，用[链接脚本](../../tests/linux-arm64/fixture.ld)分别生成七个入口不同的静态 ELF。它检查各入口的加载段与内置样本是否一致，并编译运行内存、CPU 和会话测试。更改样本后用 `--update-sample` 重建 `NGSampleData.inc`，检查生成的差异。正常测试不会改写仓库。

`--swift` 会提取应用中不依赖 SwiftUI 的诊断函数，使用本机的页大小查询接口并链接同一套 C 源码。此项不验证 SwiftUI、签名或真机内存行为。

## iPad 调试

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

- 仅接受受信任的静态、小端、64 位 AArch64 `ET_EXEC` 样本。没有外部文件导入、动态加载器、标准 Linux 进程栈、线程调度或通用程序兼容性。
- 64 MiB 客户地址范围，按 4 KiB 分配普通数据页。取指、读、写分别检查权限。样本的 RX 和 RW 段落在同一 16 KiB 对齐区间内的不同客户页。该测试不创建宿主可执行映射。
- 支持 MOVZ、MOV 寄存器别名、ADR、立即数加减和标志、部分分支、64 位无符号偏移访存、TPIDR_EL0、NZCV、NOP 和 SVC #0。只实现捕获标准输出的 write、exit、exit_group。每次会话最多捕获 4096 字节。未知指令停止，未知系统调用返回 Linux ENOSYS。
- 每个会话由单一调用者管理。只在执行片之间取消。退出和错误不会终止宿主。诊断界面每 16 步检查取消和两秒总超时。
- 验证记录为 Windows x86_64、4 KiB 宿主页，C 与 Swift 诊断均通过。iPad 真机、标准 ARM64 Linux 对照和完整 Xcode 类型检查尚未完成。
