# mdeck Build 140 · Steam 游戏库、许可和下载

**覆盖 139 后可以直接刷新、安装、更新或继续下载，无需清空配置或进度。** 游戏和工坊的仓库下载器已换回 Madeira 原文件。恢复了软件包中有效数据的读取。Steam 仍决定每个仓库能否下载。日志 117 的真实失败字段尚未查明，不能保证 730 在原账号、原网络上能装好。

## 交付

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build140.ipa](../dist/native-build140/mdeck-NewUI-FSR-Build140.ipa) | 226,832,653 | `93ed6115d8520c039a0ad00bd1fe78402c4a98cdd497dcba7d426447282b88e6` |
| [mdeck-NewUI-FSR-Build140.zip](../dist/native-build140/mdeck-NewUI-FSR-Build140.zip) | 224,351,606 | `1094f67d51438c7bf6286c76c8f8bc4ec7c0833fe05d8e943cac9b261f7b709a` |
| [verification.json](../dist/native-build140/verification.json) | 18,236 | `633bfb5c3a75c545dca76c2ac6ce7e40b59a59c32f5da549a7962fcff583b0d4` |

| 组件 | Build | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 140 | `5188684A-1C2B-308C-B95A-2B3C4DBAF5C3` | 17.0 |
| MadeiraJITHelper | 140 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 140 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

解包后三个组件分别通过 `codesign --verify --deep --strict`。UUID 均与最终 Xcode 输出相同。IPA、ZIP 的 CRC 通过。ZIP 仅有 Madeira.ipa，与单独 IPA 逐字节一致。均为本地 ad hoc 签名，无 embedded.mobileprovision。设备仍需要适用的重签、JIT、容器和内存权限。未安装到设备。

2026 年 12 月 12 日，原分支 `codex/droiddeck-ui`，HEAD 为 137 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。动手前保存了 139 的 32 份已修改文件和 4 份未跟踪文件，逐个核对内容和权限。快照位于 `.git/mdeck-build140/snapshot139.tar.gz`，SHA-256 为 `1a05d76321f7a3293763af7e78a220e0eb373a844fcd031b92e50724d56be32c`。恢复时以该 HEAD 的独立副本为基础解压即可。没有回退工作区、修改子模块、重写用户配置、覆盖旧包、提交、推送或发布。

## 原版对照

本地 `.git/mdeck-build139/work/upstream` 的 FETCH_HEAD 指向 [willfaust/Madeira 固定提交](https://github.com/willfaust/Madeira/tree/fbad430410b4075192166172447c859714726de9)，HEAD 为 `fbad430410b4075192166172447c859714726de9`，工作树干净，git fsck 通过。保留 Jfishin、125hz 署名、GPL-3.0-or-later 和 [Madeira Converter Exception](../LICENSE-EXCEPTION.md)。

[SteamGames](../app/Madeira/SteamGames.swift) 的刷新调用 refreshLibrary，安装、继续、重试和更新调用 steam.install。[SteamOwnedLibrary](../app/Madeira/SteamOwnedLibrary.swift) 经队列、pump、run、fetchInstallInfo、DLC 和分支选择调用 downloader.install。按原版恢复 ownedDepots 闭包。包查询失败但有当前游戏已拥有的 DLC 仓库时用该集合，否则返回 nil。该集合只参与选择，仍须从 Steam 取得密钥。[SteamWorkshop](../app/Madeira/SteamWorkshop.swift) 通过 downloadWorkshopItem 调用同一实例的 installWorkshopItem。普通网页文件仍走工坊自己的入口。

打包树的 153 份主程序 Swift 源码与工作区逐字节一致。verification.json 的 identical_upstream_swift_sha256 列出 13 份与上游相同的 Swift 文件，包括 [DepotDownloader](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 和 [SteamLibraryFetcher](../app/Madeira/SwiftSteam/Library/SteamLibraryFetcher.swift)，Git 对象分别为 `937c3e5dafd17a57e2a97993151574b2fd7b747f` 和 `fe5d4072a496d87e712f61c22aa11ea16037e286`。同时核对了最终二进制中的安装、目录、清单、分块、许可和 PICS 符号。

| 范围 | 140 的行为与边界 |
|---|---|
| 1. 登录、许可、切号 | SteamConnection、SteamCMSession、LicenseListBox、SteamProtoMessages、SteamLibraryFetcher 逐字相同。SteamSession 的连接等待、分片、超时、断线和下载登录流程按原版执行。已连上但还在登录时，另一调用可能先返回。仅保留 Win64 验证器的可选凭据入口及关闭自动重连选项，普通会话走原默认值。外层账号隔离差异见下。 |
| 2. 密钥与 CDN 授权 | 原文件按 depot 缓存密钥，按 depot 和主机缓存授权，不再按应用额外拆分。接受 Steam 成功返回的 32 字节密钥。被拒仓库没有密钥，不能下载。DLC 可以省略，普通仓库仅在非空许可集合明确不含它时才省略。没有针对 735 或其他游戏的生产特判。 |
| 3. 清单请求码 | 原版读取非零码，成功无需码的旧仓库可直接请求。没有码且服务结果非成功时最多三次，然后由内容服务器决定是否提供清单。没有添加本地放行或将仓库 ID 充作 HTTP 状态。401/403 的刷新、换码和最终失败处理均沿用上游。 |
| 4. 网络 | 原版按登录 CellID 一次请求最多 20 个候选，原域名判断、HTTPS、Akamai 备用、前六主机轮转、失败降级和 URLSession 临时会话默认重定向及 Cookie 行为。删除旧 SteamCDN.swift 与项目引用。无 ATS 例外。不会再强制拦截每个重定向。 |
| 5. 文件与续传 | 原清单解析、缓存、目录折叠、路径过滤、重叠文件处理、文件缩短、预分配、日志续传、检查、解密、写入和进度。DepotManifest、ContentDecryptor、AppManifestWriter 逐字相同。已登记块可直接续用，其他已有数据按 SHA-1 检查。恢复原版后没有 139 额外的缓存 HMAC、稀疏读取优化、每个 CDN 块的附加 SHA-1 或文件身份复核。外部修改日志或同名文件可能导致误用旧数据，大型稀疏文件复查可能更慢。仅使用可信的安装目录。 |

**保留的 mdeck 适配及影响**

- Win64 可直接替换登录账号。为防止旧账号的密钥、列表和迟到的刷新结果进入新账号，外层仍在切换时暂停旧任务、停止工坊队列、退出旧会话并给新账号创建独立的会话、读取器和下载器。保留账号轮次检查、游戏会话结束后的补刷新。切号会产生新请求，这一部分与原版单实例生命周期有差异。正常同账号下载没有额外等待或读取重试层。
- SteamAppInfo 的解析和选择按原版，游戏语言、DLC 开关、分支选择继续读写 mdeck 统一配置。SteamLANPeer 保留配置存储和中文，传输实现与原版一致。SteamInstall 的下载路径清理和记录解析与原版一致，额外认可 Win64、Win32 客户端库，保留卸载时对共用目录和记录的保护。安装完成后同步注册客户端库，该步骤失败会提示。
- 保留 mdeck 启用条件、中文界面、控制栏、图形功能、登录同步、卸载交互和日志脱敏。外层隐藏完整路径，SteamLog 过滤可能含签名 URL 或服务端文本的跟踪行。原版英文错误有些会原样显示。移除 139 额外的资料重试提示、主机测速和线路重试字段。旧地区、并发数、国内节点选项保留在配置中，下载器不读取。

## 日志 117 和离线对照

139 已登录。下载目录中的 `madeira-log 117.txt` 第 53–86 行显示三次 pics-package unavailable，第 59 行中 735 和 2347777 都被选中。第 68 行 735 的密钥请求收到 EResult 15，随后查询许可又失败，两个清单命中缓存，收取和校验的分块均为 0 字节，最后刷新也失败。日志没有证明具体是未知包、空包、字段缺失或其他原因，也没有显示 2347777 收到了拒绝。

[对照夹具](../tests/host/fixtures/SteamLicenseParity.swift) 在临时目录编译两份实现，使用合成 CM 响应、加密内容、拦截的目录和回环服务器。分别从两棵源码提取真实 ownedDepots 闭包。对照的是生产 Swift 逻辑，未运行完整 iOS 界面。可在仓库根目录分别运行以下两项检查，再去掉环境变量运行 140 版。

```sh
MADEIRA_REFERENCE=.git/mdeck-build139/work/upstream python3 tests/host/check-steam-library.py
MADEIRA_REFERENCE=.git/mdeck-build139/work/upstream python3 tests/host/check-steam-session-jobs.py
```

[上游](../dist/native-build140/steam-reference.log) 与 [140](../dist/native-build140/steam-library-full.log) 的 20 行 parity 结果相同。[上游会话](../dist/native-build140/session-reference.log) 与 [140 会话](../dist/native-build140/steam-session-jobs.log) 整份结果相同。

| 合成输入 | 两版实测 |
|---|---|
| 正常、未知包、空缓冲、缺包、上述混合 | 有效包中的游戏 730、DLC 800、仓库 731 和 732 仍可读。刷新缺失游戏资料时省略该项。101 个包和应用均分成 50、50、1。 |
| 多个 PICS 分片、部分超时、全超时 | 2、1、0 顺序收齐。超时前已有分片则返回已有内容，一个都没有则超时。 |
| 许可仅有 731、732，735 和 2347777 都被拒 | 两个都请求密钥，两个都省略。只下载获准内容。 |
| 许可包含被拒的 735 或 2347777 | 分别在该仓库失败，均无分块写入和完成记录。全空许可也在 735 停止。 |
| 类似日志 117，模拟三次包查询超时 | 735 被拒，0 字节退出，刷新失败。模拟超时用来产生相似症状，真实日志写的是 unavailable。 |
| 包查询失败但本地有当前账号的 DLC 信息 | 采用原版回退，尝试 DLC 2347779，密钥被拒后省略。关闭此 DLC 时不请求它。 |

## 构建与回归

按 [139 流程](BUILD139_DELIVERY_ZH_CN.md) 在临时副本核对 FreeType 2.13.3 并重编 [四项原生依赖](../dist/native-build140/native140.py)。[打包脚本](../dist/native-build140/package140.py) 核对 139 基包摘要、版本、CRC 和签名，沿用其余资源。Xcode-beta、iPhoneOS 27 SDK、独立 DerivedData、Debug 加 -O，关闭 debug dylib。工程及三份 Info.plist 的 plutil、git diff --check、[arm64 iOS 17 类型检查](../dist/native-build140/typecheck.log)、[完整构建](../dist/native-build140/xcodebuild.log)、[链接映射](../dist/native-build140/link-map.txt) 和 [验包](../dist/native-build140/package.log) 通过。四份归档路径一致，合并库中 winemetal_unix 与重编对象相同。核对了 18 个 Win64 客户端包名和摘要、中文资源及权限。仍有 Swift 并发警告和部分 DXMT 对象按 iOS 18 构建、高于链接目标 17 的警告。

早期尝试的清单拒绝错误类型曾导致类型检查失败。按后续要求改为完整原版下载器后，旧试包脚本引用已删除的 SteamCDN.swift 导致生成报告失败。旧试包已单独隔离在 .git 内，最终用新构建目录重新完成全套流程。切号测试的旧替身及一次变量重名也已修复并重跑。

**沿用 139 的 38 项检查，37 项通过。** [Dock 旧测试](../dist/native-build140/dock-start-program.log) 的 Steam starts 选择器和 dockProgram 回填两条断言仍失败，未修改。日志与 139 逐字相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。[35 项批跑](../dist/native-build140/host-results.log) 另加单独执行的游戏库、会话和[登录同步](../dist/native-build140/steam-signin-sync.log)三项。

- 游戏库 10 个 AddressSanitizer 阶段通过。覆盖拒绝、刷新授权、清单缓存和损坏、共享依赖、分支、暂停续传、缩短更新和卸载。24 个加密块在六台模拟主机上各分四个，网络峰值 8，LAN 峰值 16，PC 失败回 HTTPS。另有 [LAN 回环](../dist/native-build140/steam-lan-peer.log)、[工坊](../dist/native-build140/steam-workshop.log)、云、游戏列表及传输检查。
- 旧测试中针对 139 的额外等待、自动重读、超时丢弃已有分片、可选依赖出错继续、跨主机禁止重定向、缓存标签、稀疏读取上限、主机速率统计和日志损坏强制复核等预期已按原版调整或去除。保留缺失、损坏文件在没有有效完成记录时的校验，不能据此承诺有效旧日志与被改文件的组合也会修复。回环重定向后 403 仍失败。已计划的运行库块失败会中止安装。未给测试增加真实账号或真实游戏下载。
- [配置升级](../dist/native-build140/unified-settings.log) 覆盖 137 → 138 → 139 → 140 及重复覆盖。文件字节、文件编号和备份数不变，保留旧地区、并发、LAN、Win64 和游戏设置。切号模拟验证旧列表迟到不会写入新缓存。另测 Win32、[Win64](../dist/native-build140/steam-client64.log)、CEF、前端、控制预设、[悬浮栏](../dist/native-build140/session-hud.log)和运行设置。

## 真机验收建议

1. 备份测试容器，保留 139 未完成的下载，按设备权限重签覆盖。冷启动和重复覆盖，核对语言、游戏设置、Win64、LAN、控制栏和图形设置。
2. 用有权限的账号刷新游戏库和 DLC，在同一网络重试 730。对照 selection、depot-key refused、license、prepared 和 install complete。若仍停在 735，记录脱敏的顺序和结果码。140 没有 139 的 steam-read 诊断行。
3. 分别检查新装、暂停续传、更新、工坊、外接盘、前后台切换、断网和 LAN 掉线。验证切号后旧任务停止，新列表和权限只属于新账号。核对 Win64 客户端能看见已完成的安装。离线模拟无法验证真实 Steam 返回、速度、设备签名权限和实际游戏启动。
