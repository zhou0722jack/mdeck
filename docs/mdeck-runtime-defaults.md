# mdeck 默认内存设置与 Steam 运行配置

仅在新装或彻底退出后移走 `Documents/madeira.cfg` 时，应用才会创建完整默认配置。
空文件也算已有配置。新建文件使用以下全局“内存与同步”默认值。

| 选项 | 默认值 |
| --- | --- |
| JIT 内存池 | 1152 MB（申请目标，实际分配以日志为准） |
| 显存 | 自动 |
| 交换层 | 4 GB |
| 交换覆盖范围 | 大块分配，默认 8 MB 以上 |
| 共享内存池 | 6 GB（目标容量） |
| 32 位程序 | 仅共享 RAM |
| 同步引擎 | Fastsync |
| 节能模式 | 关闭 |
| 自适应内存管理（`memory-auto`） | 关闭（`0`） |
| 后台 Steam 客户端优先使用虚拟内存（`steam-launcher-swap`） | 开启（`1`，仅限从 mdeck 游戏库通过 Steam 外层启动游戏；门槛默认 `1 MB`） |

## 覆盖安装与恢复

`SettingsFile.install` 在界面与运行库启动前检查配置。Build 135、136、137、138、139 共用同一基线，
当前没有新增项。升级、同版覆盖、降级或缺少旧标记时，已有文件都保持原样，连换行和注释
也会保留。Steam 64 位、局域网传输、游戏独立设置和界面选择继续有效。
Build 141 恢复读取 `[ui]` 的 `madeira.steam.cellID`，缺失时跟随登录地区。
Build 142 恢复读取 `madeira.steam.regionalPublicChunks`，缺失或为 `true` 时优先尝试符合条件的国内节点。
显式 `false` 和其他无效值保持关闭。读取时不改写配置，旧并发值保留，下载器仍用原版并发。
Build 146 读取 `[ui]` 的 `madeira.steam.contentMode`。缺失、无效或 `mainland` 都表示严格大陆实际下载。
`probe` 为单块验证，`ordinary` 才启用允许境外和局域网的普通模式及上述地区优先选项。
145 的 `madeira.steam.mainlandProbe` 不参与选择。用户主动保存模式时才移除旧键，其余设置不变。
Build 148 新增读取 `[ui]` 的 `madeira.steam.mainlandAllowHTTPToken`，缺失或为 `true` 时允许严格大陆模式与单块验证模式对三个中国大陆 HTTP 节点携带短期 Steam CDN 授权令牌获取清单与加密分块；显式 `false` 时回退为 Build 147 的仅允许 HTTPS 授权策略。读取时不改写已有配置。
Build 152 新增全局默认项 `memory-auto = 0`（默认关闭自适应内存管理，尊重已有值与注释）。
Build 153 新增全局默认项 `steam-launcher-swap = 1`（尊重已有值、显式 `0` 禁用与注释），仅在从 mdeck 游戏库携带有效 `steamClientAppID` 通过 Steam 外层启动游戏时生效，让后台 Steam 客户端进程从启动起优先使用 `madeira-swap.bin` 虚拟内存；单独阈值 `steam-launcher-swap-min-mb` 默认 `1` MB（限幅 `1..64` MB），不改变全局游戏 `swap-min-mb`、显式 `swap-x64`（对游戏）及 32 位安全边界。
旧版二进制仍会运行当时的重置逻辑，回装旧包前请另存配置。

有实际增量时，应用先把原 cfg 和旧配置来源备份到
`Library/Application Support/SettingsBackups/<UUID>/`，核对原文件没有变化后再原子替换。
`settings-pending` 记录待写入文件的编号和构建号。中断后按文件编号判断是否已替换，旧版
留下的重置标记不会触发恢复默认。备份失败、配置无法读取、UTF-8 损坏、含 NUL 或分区头
不完整时会停止初始化。先另存原文件，修复文件或存储问题后再启动。未知行会保留，安装时
不校验每个设置的业务含义。手动恢复备份时，退出应用后只替换 cfg，保留游戏库和安装标记。
旧开关文件、GameConfigs、旧库内联设置和旧偏好不会自动导入。

## 以后怎样新增默认项

在 [MadeiraConfig.swift](../app/Madeira/MadeiraConfig.swift) 的 `MadeiraConfig.defaultAdditions`
登记一次，提供首次发布的数字构建号、分区、键和值，例如以下测试用例。

```swift
.init(introducedIn: 138, scope: .global, key: "example-option", value: "1")
```

同一清单供新装和跨版本升级使用。只登记全新键。旧键改默认值、用户删除后应恢复继承的选项
和游戏专属覆盖项都不登记。全局项放在首个分区前，Steam 与 UI 等分区按各自的键名查重。
同一分区有手写值、空值、显式关闭或用 `#` 注释的赋值时跳过，重复键仍由最后一行决定。
JSON 分区的值使用单行 JSON。自动加载手柄默认布局和读取局域网开关也不会写回 cfg。

`Library/Application Support/settings-defaults-through` 记录已处理的最高构建号，降级不会回退。
已跳过或后来删除的增量不会在下一次启动时补回。若它与 `settings-build` 同时丢失，
只能从 137 基线重新判断，无法识别此后曾补入又被彻底删除的键。单独丢失旧标记不影响此记录。

## Steam 运行配置

“Steam 设置 → 高级 → Steam 运行配置”使用
`madeira.cfg` 的 `[steam]` 分区。推荐模板版本为 7，共 20 项参数，头部预留为 48 MB，移除
模板中的 `swap-mb`、`swap-min-mb`、`env.MADEIRA_SWAP_COVERAGE` 和
`donor-pool-mb`，从而继承全局内存选项。

需要整套推荐参数时，可在对应详情页手动选择“恢复推荐设置”。删除某个覆盖键可恢复继承。

相关验证包括 `check-unified-settings.py`、`check-runtime-settings.py`、
`check-control-presets.py`、`check-steam-client-routing.py` 和 `check-steam-regions.py`。
主机执行和 iOS 类型检查不代表真机内存分配或性能结果。
