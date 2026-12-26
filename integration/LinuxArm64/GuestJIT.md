# NativeGuest P3.6 整数与向量 JIT

[GuestJIT.h](GuestJIT.h) 提供按会话启用的代码缓存。未附加缓存时，`ng_run` 沿用解释器。mdeck 主应用的 Debug 诊断可以借用已准备好的代码区。独立诊断 IPA 没有该内存池，只运行解释器。参见[发布器契约](GuestPublisher.md)与[归还流程](../../docs/P36_JIT_IOS_BOUNDARY.md)。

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

- 缓存有 64 个槽。原生块处理 2–16 条整数或向量指令。整数支持 MOVZ、MOVN、MOVK、部分加减、逻辑和移位运算。ARM64 使用 x1–x15 保留中间值，客户 x18 只存放在客户寄存器数组内。向量支持 44 种整数 NEON 变体，x64 使用等效 SSE2 指令。
- 每次命中都校验执行权限和原始指令内容。代码不跨客户页。若基本块超出剩余步数或时间片，当前指令走解释路径。存在子任务、线程、待处理信号或重试时停用快路径。
- 整数载入和存储采用预解码与原有页权限检查。B、BL、B.cond、CBZ/CBNZ、TBZ/TBNZ 经缓存的客户目标地址调度。块链接每次重新验证。部分身份查询、退出和控制台写入直接进入客户系统调用处理器。以上三类均单独统计。浮点、间接分支和其他未覆盖指令走通用解释路径。

## 复测

`python3 tests/host/check-linux-arm64.py` 会自动运行 [check-jit.c](../../tests/linux-arm64/check-jit.c) 及相关测试。关注结果中的 PASS 或 SKIP。测试覆盖缓存命中、代码替换、权限收回、发布被拒、执行片边界和 4096 条算术指令的解释器对照。更多复测命令见 [P3.6 复核矩阵](../../docs/P36_JIT_PLAN_ZH_CN.md)。

在仓库根目录使用单独编译的 `check-jit` 可生成 ARM64 编码对照样本。以下命令适用于 POSIX shell。

```sh
tmp=$(mktemp -d)
./check-jit --emit-arm64 > "$tmp/jit-code.inc"
clang --target=aarch64-linux-gnu -I "$tmp" -c tests/linux-arm64/jit-native.S -o "$tmp/native.o"
ld.lld -static -e _start "$tmp/native.o" -o "$tmp/jit-native.elf"
```

在 ARM64 Linux 上执行该 ELF，预期输出 `arm64 jit code ok` 并退出 0。这个样本把发射器生成的指令静态链接进 ELF，用于核对 ARM64 运算，无法验证目标设备的动态代码权限或发布器。
