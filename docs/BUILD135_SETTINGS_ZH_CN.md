# Build 135：统一设置与覆盖安装回归

> 下文为设置改造阶段的记录。后续已重编原生依赖并打包，最终产物、验证结果和限制见[交付报告](BUILD135_DELIVERY_ZH_CN.md)。

基线：`codex/droiddeck-ui`，`5acd4114`。仅改源码、工程版本和测试；没有打包、签名、归档、生成 IPA/ZIP、安装到设备或提交推送。未修改子模块、旧交接文档或真实用户目录。

## 读写路径与范围

运行中的应用以 `Documents/madeira.cfg` 为设置来源。`MadeiraConfig.swift` 里的 `SettingsFile` 串行处理应用内读改写，写前重读并检查文件变化，原子替换。缓存检查 inode、ctime 和大小。全局配置、Steam 配置、游戏配置、界面数据互不混读；按键修改保留无关行、注释和未知键，重复键最后一行生效，值按第一个 `=` 分割。写入会统一换行并合并重复段，不保证文件逐字节不变。手改前建议关闭游戏和应用，尤其是同时有外部编辑器时；普通文件锁不能阻止不配合的外部程序在最后一次检查后抢写。

| 原来源或功能 | Build 135 处理 |
| --- | --- |
| 全局 `madeira.cfg`、旧 `madeira-*.txt` | 文件头继续使用平铺语法。涵盖内存、同步、CPU/FEX、图形后端、DXMT、诊断、前端开关等。旧文件不再自动迁移、删除或兜底。 |
| Steam 客户端与游戏 | `[steam]` 为 Steam 运行参数；`[steam.entry]` 为 FPS、图形、控制等；`[steam.<AppID>.entry]` 为独立项。性能滑块一次写入全局预设、清理 Steam 冲突项并同步 FPS 和伴随进程选项。架构、启动参数、大屏模式与 LAN 开关/固定主机在 `[ui]`，语言、DLC、分支按 `[steam.<AppID>.store]` 保存。 |
| GameConfigs、LibraryPrefs | `GameProfile` 将 Steam 客户端的统一 Windows 路径映射到 `[steam]`，其他运行项为 `[game.<hash>]`，兼容开关为对应 `.compat` 段，含 AVX、NVIDIA/旧卡、GPU、Wine VCRT、日语、线程暂停。哈希是原 Windows 路径小写 UTF-8 的 FNV-1a 64 位、16 位十六进制；移动或改名会改变路径哈希。 |
| `madeira-library.json` | 读旧库时先剥离旧设置，不把旧参数、VRR、插帧等激活。后续只保存库元数据。`LibraryEntry.settingFields` 列出了启动参数、工作目录、显示、分辨率、帧率、VRR、插帧、升频、进程 QoS、控制、手柄绑定、HUD 等。非 Steam 游戏在 `[game.<hash>.entry]`。桌面快捷方式按 cfg 解析。保存以编辑前快照为基准，只写变化项。 |
| 原 AppStorage、UserDefaults、独立 JSON | `ConfigStorage` 和 `ConfigPreferences` 读取 `[ui]`，包括主题/颜色/动画、开机动画与声音、JIT 方法、游戏库布局与过滤、商店可见性、HUD 位置和样式、Dock 启动选择、INI 列表等。`input`、`controls`、`zones` 是 JSON 行，取代原指针、触控与手势 JSON。设置页、开发者界面、原生 Deck 界面共用配置。 |
| 分享、推荐和诊断 | 游戏设置分享只读写所选游戏的配置和可分享字段，不导出内部快照；禁止通过配置文本注入其他段。推荐配置由用户主动重置，不在加载旧库、元数据刷新或打开详情时覆盖。帮助附件只取全局段，不附带整个多游戏文件。 |
| 原生与临时文件 | `build/madeira_cfg.h` 逐行读取，首次遇到 `[` 截止，取消 64 KiB 整文件上限。`WineProcessBridge.m` 同样只导出全局前缀和当前游戏的扁平文件，退出时恢复所导出的变量。`MADEIRA_CFG_GAME` 只指向临时目录下派生文件，下一次启动不读旧 GameConfigs。Metal 验证与 Wine 早读移至安装检查成功之后。 |

**不作为设置迁移：** 标题、路径、封面、安装信息、游玩历史、Steam 安装位置记录、游戏文件和实际 INI、用户创建的触控预设库 `madeira-control-presets.json`、外部驱动器书签、存档、云同步基线、登录信息、Keychain、签名与配对资料、测试分支访问码和授权、LAN 客户端身份与最近节点、组件安装状态、快捷方式请求、指纹、诊断或基准历史、缓存等保留原处。独立 `DroidDeckUI/app.js` 原型的浏览器存储未改，当前工程和 Swift 入口没有引用它。请不要把密码或令牌写进明文自定义参数或 `env.*`。

## 手改示例

全局键必须放在第一个分区之前，不要另加 `[global]`。运行项沿用原始值；`.entry`、`.compat`、`.store` 和 `[ui]` 的值用单行 JSON，字符串带双引号。可先在界面更改一项，再按生成的段名编辑。

```ini
# 全局
pool = 1152
dxmt = a=b;c=d
env.MADEIRA_FRONTEND = 1
[steam]
env.MADEIRA_VRR = 2
[entry]
fpsMode = 1
[steam.entry]
frameGeneration = true
[steam.42.entry]
steamUseGlobalSettings = false
arguments = "--option=a=b"
frameGeneration = false
vrrMode = "off"
[steam.42.store]
steam-game-languages = "schinese"
[game.0123456789abcdef]
pool = 768
[game.0123456789abcdef.compat]
madeira.library.avx = false
[ui]
deck.theme = "porcelain"
deck.animations = true
```

游戏显式设置优先，其次 Steam、全局、程序默认。Steam 客户端路由的 `steamUseGlobalSettings` 为 `true` 或缺省时沿用 Steam 运行设置，保留游戏覆盖项，独立启动参数与程序选择不随之删除；直接启动走游戏自己的配置。关闭与未设置不同：`false`、`"off"` 或运行项 `0` 显式关闭，删除键恢复继承。手工运行行与同一层图形选择冲突时，手工运行行优先。回到前台会刷新配置和空闲时的界面模型；启动时固定的选项需完全退出再打开，正在运行的 Wine 不热切换。

## 重置与还原

1. `MadeiraApp.init` 在 JIT、登录同步、游戏库和原生配置读取前检查 `Library/Application Support/settings-build`。首次使用该机制（含从 134 覆盖）或标记与 `135/<CFBundleVersion>` 不同时触发。新安装无旧来源时直接生成默认。普通同构建冷启动、回前台、切换游戏和辅助进程不触发。
2. 写入前复制已有 cfg、旧开关文件、输入/控制/手势 JSON、含旧设置的库文件、GameConfigs、筛选过的旧偏好到 `Library/Application Support/SettingsBackups/<UUID>/`。不清理旧来源。备份失败时停在错误页，修复空间/权限再启动。默认文件包含内存、CPU、性能日志及 Steam 推荐运行段，其余缺省键使用代码默认。用 `settings-pending` 与新 cfg 首行的事务号判断替换是否已完成，避免替换后、标记落盘前中断导致重复重置。
3. **同构建覆盖且容器与标记保留时，无法可靠区分普通冷启动，因此不重置。** 若要手动恢复默认，彻底退出后另存当前 cfg，再移走该文件，重新启动。标记单独丢失会触发备份重置。损坏文件先备份再修正 UTF-8、分区或 JSON；无效 UTF-8 或分区不会被普通设置保存覆盖。
4. 还原时先退出应用，使用可访问应用容器的备份工具取出对应 UUID 目录。先保留当前 cfg，再用备份的统一 cfg 替换；从 134 恢复时只取旧平铺配置和确需的设置，按上面的段名手动合并。不要替换整个游戏库、偏好域或安装标记。应用内没有一键恢复旧版备份的按钮。

## 验证与限制

主机使用 Xcode-beta、iPhoneOS 27 SDK、arm64 iOS 17 目标。以下为隔离目录或测试夹具结果，不是 iPad 实测。

- `tests/host/check-unified-settings.py` 通过。覆盖新装、134 到 135、同构建重复启动/保守保留、备份失败重试、替换后中断恢复、无效 UTF-8/分区、旧数据不复活、库和个人文件保留、手改、界面读写层、过期编辑拒绝、30 路并发、性能滑块、Steam 继承和显式关闭、会话未改项不固化、切游戏、BOM/CRLF、超过 64 KiB 与含等号的值。
- `check-cfg-early-docs.py`、`check-cfg-game.py`、`check-runtime-settings.py`、`check-steam-performance-slider.py`、`check-game-setup-share.py --require-swift`、`check-ini-editor.py --require-swift`、`check-deck-startup.py --typecheck-ios` 通过。
- `check-dock-start-program.py --require-swift` 的路径、模拟文件操作及按 App ID 持久化通过，整项仍失败：两条源码断言要求旧的 “Steam starts” 选择器和 `dockProgram` 回填，`5acd4114` 的 `SteamGames.swift` 已无该入口。未恢复已停用的旧路由，也没有删除这两条断言。
- 对 `app/Madeira/**/*.swift` 加真实桥接头执行 `swiftc -typecheck`，对 `WineProcessBridge.m` 和 `JITAllocator.c` 执行 `clang -fsyntax-only`。原生检查仅见原有注释警告。未做完整链接或重新生成预编译依赖；后续正式构建需重编依赖 `madeira_cfg.h` 的原生库。
- 待设备验证：实际覆盖安装与容器访问、低磁盘空间和文件保护、首次 JIT/Metal 初始化、Steam 两种架构与不同游戏轮换、VRR/插帧实际生效、手柄和 HUD、外部编辑器与前后台时序、超大库性能。没有运行全部历史主机脚本；依赖旧源码字符串、独立 UserDefaults 或 GameConfigs 的其他夹具可能仍需更新。
