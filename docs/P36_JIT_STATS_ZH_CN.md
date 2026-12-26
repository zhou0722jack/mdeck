# P3.6 执行统计的读法

`ng_jit_stats(cache)` 返回该缓存的累计计数。比较一次运行时，在运行前后读取同一缓存的两份快照，逐字段取差值。复用缓存会保留此前编译的块和统计值。未附加缓存时只有 `ng_report(guest)->steps` 继续记录客户步数。

| 字段 | 单位与含义 |
|---|---|
| `compiled` | 成功发布、首次使用的原生算术或向量块数。重新编译同一地址也会计数 |
| `hits` | 校验通过后复用已发布原生块的执行次数 |
| `rejected` | 原生块未能发射或发布的次数。失败的块进入缓存。重新附加缓存会清空失败标记，下一次允许重试 |
| `instructions` | 由原生块完成的客户指令数，包含下列向量子集 |
| `vector_instructions` | 原生块完成的向量指令数，仅供拆分 `instructions` |
| `memory_instructions` | 经预解码路径处理的访存指令数，仍检查客户页权限 |
| `branches`、`syscalls` | 分别由专门路径处理的客户分支和系统调用指令数 |
| `fallback` | 缓存附加时交由通用解释路径处理的客户指令数 |
| `links` | 块链接使用次数，属于调度信息，不额外消耗客户步数 |

## 复核方法

在单线程、没有子进程、全程附加同一个独占缓存的固定负载上，应满足以下等式。多进程调度、未附加区间与跨 `execve` 的步数需分开统计。

```text
steps = instructions + memory_instructions + branches + syscalls + fallback
scalar_instructions = instructions - vector_instructions
native_block_runs = compiled + hits
```

原生指令占比为 `instructions / steps`。成功执行的原生块中，重用比例为 `hits / (compiled + hits)`。分母为零时显示“无样本”。这两个比例都不代表提速倍数。测量提速时需对同一份 ELF 核对退出状态、输出和客户步数，再比较执行时间。

[统计回归用例](../tests/linux-arm64/check-jit-stats.c) 使用固定返回函数，将发布回调次数、释放次数、客户寄存器和运行步数与计数器交叉核对。它不需要创建可执行内存。[原生块测试](../tests/linux-arm64/check-jit.c) 单独验证实际生成的机器码。
