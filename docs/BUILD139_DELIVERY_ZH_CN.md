# mdeck Build 139 · 恢复 Madeira 游戏下载

**覆盖 138 后直接在外层 Steam 游戏库点下载、更新或继续即可。** 不需要清空配置、删掉进度或切换引擎。地区跟随 Steam 登录，原来的手选地区、国内节点开关和并发数保留在文件里，下载器不再读取。局域网设置仍有效。

2026 年 12 月 12 日，原工作区 `codex/droiddeck-ui`，HEAD 仍为 Build 137 `c5c995a8`。修改前已将 138 的 27 个改动文件及 3 个未跟踪文件存入本机 `.git/mdeck-build139/work/snapshot.tar.gz`，逐文件比对通过，SHA-256 为 `dee1fcc677237f5a4c539ad433e5fcb3af882918565589ea9b437a7ebf58d892`。如需比对，请解压到空目录并以该 HEAD 为基础。没有重置工作区、改子模块、覆盖旧包、提交、推送、发布或安装。

## 交付和验签

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build139.ipa](../dist/native-build139/mdeck-NewUI-FSR-Build139.ipa) | 226,923,704 | `0adbd6a05e62db9a3cd7d74eca8e768ec5634ac0b5575f121de19ad6c5ba56e9` |
| [mdeck-NewUI-FSR-Build139.zip](../dist/native-build139/mdeck-NewUI-FSR-Build139.zip) | 224,443,427 | `2ec4305e50f24f946900d82eeaf5ba9a99aa3bfd1c8b2ae37dc5b110fed131d0` |
| [verification.json](../dist/native-build139/verification.json) | 15,310 | `8073b550a81c51ebd026aad5eb39cb497e28d4515af5c4ef322a3abe2b2e65ed` |

| 组件 | Build | arm64 UUID | 最低系统 |
|---|---:|---|---|
| Madeira | 139 | `67A6000C-3F56-3863-9658-050908DB8CDA` | 17.0 |
| MadeiraJITHelper | 139 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 139 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

三份 UUID 均与 Xcode 输出一致，两个扩展的 UUID 延续 138。解包后对主程序和两个扩展分别执行 `codesign --verify --deep --strict`，全部通过。三个包均为本地 ad hoc 签名，无 embedded.mobileprovision。装机需适用的重签、容器访问和 JIT、内存等权限。IPA 和 ZIP 的 CRC 通过，ZIP 仅含一个 `Madeira.ipa`，与单独的 IPA 逐字节一致。

## 来源和 134 对照

已从 [willfaust/Madeira 固定提交](https://github.com/willfaust/Madeira/tree/fbad430410b4075192166172447c859714726de9) 实际拉取并核对。上游 [DepotDownloader.swift](https://github.com/willfaust/Madeira/blob/fbad430410b4075192166172447c859714726de9/app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 与本地 `8b52c181` 的文件对象相同，均为 `937c3e5dafd17a57e2a97993151574b2fd7b747f`。对照 `git diff 8b52c181 5acd4114 -- app/Madeira/SwiftSteam/Content/DepotDownloader.swift`，Build 134 只换了 13 处本地化文案。139 直接复用上游目录、顺序规划、清单拒绝重试和轮询代码，保留 Jfishin、125hz 署名、GPL-3.0-or-later 及 [Madeira Converter Exception](../LICENSE-EXCEPTION.md)。

**历史日志 111** 的第 15、35、45、48 行分别显示 Build 134、目录提供 3 个节点且全部归入 skipped-other、11 个仓库准备 66.358 秒（清单 55 秒、缓存 0/11）、后台执行到期暂停。无法据此认定 3 个节点都只支持 HTTP，也没有持续分块速率证据。恢复旧策略后仍可能只剩 Akamai，清单等待和后台暂停可能重现。

上游和本地的 [SteamGames](../app/Madeira/SteamGames.swift) 都从下载、续传、更新按钮调用 `steam.install`。[SteamOwnedLibrary](../app/Madeira/SteamOwnedLibrary.swift) 将任务入队，经 `pump → run → fetchInstallInfo` 处理账号、游戏资料、DLC、分支和目标目录，再调用同一个 [DepotDownloader.install](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)。139 没有第二套引擎。与 134 相比，主库保留了切号清理授权、资料读取进度、取消与账号轮次检查、许可读取失败保护和路径脱敏。

## 实际下载行为

1. 每次安装按登录 CellID 查询一次 GetServersForSteamPipe，最多请求 20 个候选。先看 vhost，缺失时用 host。按上游域名范围、HTTPS 字段、代理和应用限制过滤，按目录顺序去重。缺少 HTTPS 字段时沿用上游判断，明确不可用的节点跳过。目录失败或全部被过滤时用 `https://steampipe.akamaized.net`。不另查上海、0 或 33，不为共享所有者重查。
2. 按仓库顺序取密钥，先读按仓库、清单号和密钥摘要命名的缓存。有效命中跳过请求码及清单下载。未命中时取码，按前 6 个主机及列表末尾备用尝试，401/403 首轮刷新授权，有拒绝且整轮未成功时再换一次请求码。解析后轮换缓存，保留 Valve 定制程序所需的 depotcache。再并行获取该仓库主机池的授权。
3. 分块池取前 6 个，若已有 6 个其他主机，Akamai 不会挤进池里。按文件与块序号轮转起点，失败次数少的优先，成功消减一次惩罚。每次重试重新排序再按尝试序号取余，最多 5 次，等待依次为 0.4、0.8、1.2、1.6 秒。网络并发 8，每个仓库开始时若 LAN 可用则为 16，PC 失败可回到 HTTPS。网络会话请求与资源超时分别为 30 和 300 秒。测速仅展示，不参与排序。
4. 设置页和两处账号入口共用只读说明，移除地区选择器、并发调节、国内兼容和旧线路诊断。主程序和两扩展都无 ATS 例外。旧地区 JSON 作为既有资源保留，不用于选点。工坊共用同一下载器的 HTTPS 策略。Windows Steam 自身的安装和下载流程没有切换。

### 保留的本地差异及理由

- 为保护许可和断线恢复，保留登录完成门槛、账号轮次与应用范围隔离、切号取消、密钥校验及只读 CM 请求有限重试。明确拒绝的请求码不会用于下载，仅对指定临时服务状态重试。保留重复仓库去重和可选运行库失败时排除未完成记录，防止错误登记。可选组件缺失时可能仍需 Steam 补装。
- 为保护授权和文件，保留更严格的 DNS 标签检查、禁止重定向、禁用凭据和 Cookie 存储、内容响应须为 200、缓存 HMAC、块长度、解密解压、适用的校验和及 SHA-1 检查。旧缓存缺标签或损坏会重新从 HTTPS 取清单。HMAC 不能代替独立的 Valve 签名验证。
- 为保护续传，保留稀疏区间检查、逐块核验、写入完成后记账及最终文件身份和长度检查。旧日志不单独作为完成凭据。外接盘不支持稀疏区间时可能需要全读。保留中文提示、阶段耗时、实际写入主机和速率窗口，以及[配置升级保护](mdeck-runtime-defaults.md)、Win64 安装和悬浮控制栏。

## 构建和离线验证

按 [138 交付流程](BUILD138_DELIVERY_ZH_CN.md) 执行。[原生脚本](../dist/native-build139/native139.py) 在临时副本应用补丁，核验 FreeType 2.13.3，重编 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix。[打包脚本](../dist/native-build139/package139.py) 校验 138 基包摘要、版本、CRC 和签名，沿用其余资源。使用 Xcode-beta、iPhoneOS 27 SDK、独立 DerivedData、Debug 加 `-O`、关闭 debug dylib。[154 个 Swift 文件的 arm64 iOS 17 类型检查](../dist/native-build139/typecheck.log)、工程和三个 Info.plist 的 plutil、`git diff --check`、[完整构建](../dist/native-build139/xcodebuild-full.log)及[最终构建](../dist/native-build139/xcodebuild.log)通过。[链接映射](../dist/native-build139/link-map.txt)核实四个归档路径与对象，合并库内 winemetal_unix 与重编对象逐字节相同。仍有 Swift 并发警告和部分 DXMT 对象按 iOS 18 构建、高于链接目标 17 的警告。

首次类型检查发现三个旧诊断入口，移除后通过。首次验包因 138 脚本仍要求已移除的地区解码符号而停止。更新后重新构建打包，检查解包二进制中的安装、目录、清单、分块、轮询、重定向保护及配置、Win64、控制栏符号，反向检查旧地区选择器、HTTP 传输、旧配置键和三域名均不存在。核对 18 个 Win64 包名和摘要、中文资源及权限，无完整 Steam 客户端。[最终验包日志](../dist/native-build139/package.log)和 verification.json 保存了结果。

**38 项主机检查中 37 项通过。** 唯一失败是 [dock-start-program](../dist/native-build139/dock-start-program.log) 中旧 Steam starts 选择器及 dockProgram 回填两条断言。未改这两条断言，日志与 137、138 逐字节相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。

- [Steam 库](../dist/native-build139/steam-library.log) 的 9 个 AddressSanitizer 阶段通过。检查主库接线，使用模拟 CM、拦截目录与内容请求、回环服务器、合成加密分块执行生产安装函数。旧上海 47、并发 1、HTTP 开启时只查登录 Cell 7 一次，只有 HTTP 时清单和块都走 Akamai。登录 Cell 0 目录超时只查一次。登录 Cell 64 验证 HTTPS 顺序、前 6 个及清单备用。24 块在故意延迟不同的 6 个主机间各分 4 块，并发峰值 8。失败测试确认每块最多 5 次、降级及恢复。模拟 PC 峰值 16，断开后回到 HTTPS。[独立 LAN 测试](../dist/native-build139/steam-lan-peer.log)覆盖回环 TCP 和消息格式。
- 同一夹具覆盖分支、共享所有者、许可拒绝、授权刷新、切号隔离、取消、清单缓存命中与损坏、重叠文件、暂停续传、更新缩短、卸载及可选组件失败。128 MiB 稀疏样本只读 2 MiB 并找到两段有效数据。缺失、截断、同长替换、单字节损坏和错误记录均重新核验。[登录断线](../dist/native-build139/steam-session-jobs.log)、[CM 传输](../dist/native-build139/steam-cm-transport.log)、Steam 登录同步、云、DLC、工坊和游戏列表通过。
- [配置回归](../dist/native-build139/unified-settings.log)在隔离目录运行 137 → 138 → 139 及重复覆盖。文件字节、编号和备份数不变，保留上海、旧开关、并发、LAN、游戏和 Win64 设置。另测缺项、跳版、恢复和损坏保护。其余通过项包括[Win64](../dist/native-build139/steam-client64.log)、Win32、CEF、启动、前端、运行设置、控制预设和[悬浮栏](../dist/native-build139/session-hud.log)。

## 真机复测

没有使用真实账号、游戏请求、用户配置或设备。**离线结果不能证明 CS2 提速，也不能证明旧超时消失。**

1. 先备份测试容器，记录 138 配置摘要和未完成游戏。用适用签名覆盖 139，冷启动核对 Win64、控制布局、游戏覆盖值及 LAN，确认无需改地区即可继续。再次覆盖同版复查。
2. 关闭 LAN，在同一网络和同一授权游戏分别测试新装、更新和续传。检查 `mode=madeira cell=`、`offered` 和 `akamai-only`。用 `prepared total-ms`、`manifests-ms`、`manifest-cached` 对照日志 111，准备计时从目录之后开始。用 `selected` 区分清单与实际写入分块，连续记录至少三个 10 秒窗口的 `window-bytes/s` 和 `bytes-by-host`。不能用首块或清单耗时推算持续速率。
3. 在准备、预分配和传输中分别暂停、断网恢复、切号及触发后台到期。确认旧任务停止，重新打开时只补坏块或缺块。打开 LAN 测同账号 PC 传输和掉线回退，检查外接盘、安装记录、Win64 启动及控制栏。反馈只需脱敏阶段行和计数。
