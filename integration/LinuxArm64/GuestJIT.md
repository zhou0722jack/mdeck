# NativeGuest 的可选算术块 JIT

[GuestJIT.h](GuestJIT.h) 提供按会话启用的代码缓存。未附加缓存时，`ng_run` 沿用解释器。iOS 调试程序没有默认代码发布器，离线运行不需要 JIT 权限。

## 接入

由宿主提供 `NGJITHooks`。发布函数收到的字节仅在调用期间有效。它需将字节复制到独立的宿主代码缓存，按平台要求同步指令缓存，返回可执行且不可写的入口。若宿主不允许动态代码，返回空指针即可。释放函数负责归还对应入口。回调期间不得重入或修改正在运行的客户会话。

```c
NGJITCache *cache = ng_jit_create(hooks);
ng_jit_attach(guest, cache);
NGStatus status = ng_run(guest, slice);
NGJITStats stats = ng_jit_stats(cache);
ng_jit_attach(guest, NULL);
ng_jit_free(cache);
```

上例演示生命周期。实际使用时建议在多个执行片之间保留同一个缓存。缓存由调用方管理，释放前应先解除绑定。子进程及新执行映像默认不附加缓存。

## 边界

- 每个缓存有 64 个槽位。每个基本块含 2–16 条连续的 MOVZ 或不更新标志的立即数 ADD、SUB。宿主可为 ARM64 或 x86-64。客户寄存器从会话数组读取，包括 x18，客户指令不会直接作为宿主代码执行。
- 每次命中都校验执行权限和原始指令内容。代码不跨客户页。若基本块超出剩余步数或时间片，当前指令走解释路径。存在子任务、线程、待处理信号或重试时停用快路径。
- 分支、载入存储、浮点、SVC 和 SP 等仍由解释器处理。未测量整体性能收益。此处不改变宿主的代码签名、权限或应用沙箱。

## 复测

`python3 tests/host/check-linux-arm64.py` 会自动运行 [check-jit.c](../../tests/linux-arm64/check-jit.c)。关注结果中的 PASS 或 SKIP。测试发布器仅用于宿主测试。它检查缓存命中、代码替换、权限收回、发布被拒、执行片边界和 1024 条算术指令的解释器对照。

在仓库根目录使用单独编译的 `check-jit` 可生成 ARM64 编码对照样本。以下命令适用于 POSIX shell。

```sh
tmp=$(mktemp -d)
./check-jit --emit-arm64 > "$tmp/jit-code.inc"
clang --target=aarch64-linux-gnu -I "$tmp" -c tests/linux-arm64/jit-native.S -o "$tmp/native.o"
ld.lld -static -e _start "$tmp/native.o" -o "$tmp/jit-native.elf"
```

在 ARM64 Linux 上执行该 ELF，预期输出 `arm64 jit code ok` 并退出 0。这个样本把发射器生成的指令静态链接进 ELF，用于核对 ARM64 运算，无法验证目标设备的动态代码权限或发布器。
