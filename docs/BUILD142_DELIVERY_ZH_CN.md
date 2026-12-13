# mdeck Build 142 · Steam 国内节点下载

**设置 › Steam › 下载 › 优先使用 Steam 国内节点** 默认开启，旧配置里明确关闭的继续关闭。沿用 141 的 186 个地区，自动跟随登录地区或手选上海 47 等。开关和地区在下一次安装、更新、暂停后继续时生效。不改 Win64 Steam 客户端内的下载设置。

日志 120 第 34–39 行的上海目录返回三个仅 HTTP 的主机，141 全部按域名排除。第 86–88 行只有 Akamai 写入和速率。142 已在离线模拟中让这三个主机传送游戏分块，校验后写入。是否能在线使用，取决于 Steam 的目录、许可、授权答复和网络。没有测量真实上海线路或提速。

## 文件与签名

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build142.ipa](../dist/native-build142/mdeck-NewUI-FSR-Build142.ipa) | 226,937,540 | `80cb3bd8708f541446746aed5dd50c6dfedd0bd16f2d82c0cd8e75a8bbb8a876` |
| [mdeck-NewUI-FSR-Build142.zip](../dist/native-build142/mdeck-NewUI-FSR-Build142.zip) | 224,455,641 | `4717316f211c840cf6f684df3c4bc1af6d4c6d1434fdf58895323a880d8e85ce` |
| [verification.json](../dist/native-build142/verification.json) | 21,037 | `ac72bf2732263c2fa74793967b21809ab2a5b33a52dab83208dfc24b44eae213` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 142 | `3E9E8D74-2E03-3206-BA08-7D1ED70491E6` | 17.0 |
| MadeiraJITHelper | 142 | `4B5CB0E6-D2C4-3D0F-BFE0-0E3BA2C073FF` | 26.0 |
| MadeiraMemoryHost | 142 | `4EFAEF1B-2F84-3E35-8064-9BAAAB8FDDD7` | 17.0 |

本地 ad hoc 签名，无 embedded.mobileprovision。设备上使用需按设备重签，配置合适的 JIT、容器和内存权限。解包后分别对主应用和两个扩展执行 `codesign --verify --deep --strict`，核对 UUID 与本次 Xcode 产品一致。两层压缩包 CRC 正常，外层 ZIP 仅有 Madeira.ipa，与独立 IPA 逐字节相同。

## 下载与授权

- [设置](../app/Madeira/Onboarding.swift)和[地区配置](../app/Madeira/SwiftSteam/Content/SteamDownloadRegion.swift)使用 `Documents/madeira.cfg` 的 `[ui]`，沿用 `madeira.steam.cellID` 和 `madeira.steam.regionalPublicChunks`。后者缺省或为 `true` 时开启，`false` 或其他值关闭。读取不写回，改开关不改地区和其他项。旧并发设置继续保留，普通下载并发 8，有可用 LAN 时仍为 16。
- [下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)保留 140 的许可、PICS 请求、仓库选择与密钥获取。额外读取 PICS 的 isfreeapp 标记，仅用于判定公开分块。一次任务按所选 CellID 请求一次 Steam 官方 HTTPS 目录，仍请求 20 个候选。严格筛选代理、应用限制、协议声明和主机。只有目录中合规的 `dl.steam.clngaa.com`、`st.dl.eccdnx.com`、`xz.pphimalayanrt.com` 会进入国内候选。主程序 ATS 只对这三个精确域名允许 HTTP，没有子域或全局例外，扩展没有例外。
- 只对免费游戏公开主分支、非 DLC、非借用或共享仓库、无定制可执行文件的合规内容尝试。付费或不确定、工坊、其他分支和可再发行组件走常规路径。登录、密钥、授权、清单请求码走原安全连接，清单仅经 HTTPS 获取。每个仓库、应用、候选主机重新向 Steam CM 请求授权，必须成功且明确返回单个空令牌，无有效期或有效期为零。要求令牌、空消息、字段重复、拒绝、异常时排除对应节点。普通 HTTPS 的空授权缓存无法启用国内节点。
- [独立传输](../app/Madeira/SwiftSteam/Content/SteamRegionalCDN.swift)优先轮询可用的国内 HTTPS 节点。仅明确声明 unavailable 时才用 HTTP。固定路径只带仓库号和 SHA-1，禁用 Cookie、凭据存储和缓存，不跟随跳转。**HTTP 仍会暴露域名、仓库号、分块哈希、体积和时间特征**。可关闭开关。仅接收 200、无内容编码或 identity、无范围响应、长度符合清单的分块。加密体和解压结果各限 8 MiB，接收过程中限长，资源超时 12 秒。按原 AES 密钥解密、解压，核对原有 Adler-32（清单提供时）、长度和明文 SHA-1 后才写盘。
- LAN 仍在 CDN 前。每块最多五次尝试，首选国内失败后该块直接转常规 HTTPS，出错节点在本任务中降级。HTTPS 保留前六轮询与健康排序，清单另尝试末项。显式被目录禁止的 Akamai 不会被重新补入。目录、清单和分块请求拒绝重定向。没有新增整批许可限制或跨区重试。
- 清单身份比对仓库号、GID 和现代清单结构。可信来源依赖 HTTPS 与 CM，未独立验证 Valve 数字签名。已识别的 HTTPS 清单缓存附加与仓库、GID、密钥和内容绑定的 HMAC-SHA256。遇 141 无标签缓存或标签不符，需要国内下载时先经 HTTPS 重新取清单。无法确认清单身份时不开放国内分块。普通 HTTPS 仍能读取旧缓存。沿用旧进度文件、文件复查和完整块复用。

## 日志与真机复测

1. 在测试设备备份容器，重签覆盖 141，核对原下载地区、国内开关、游戏、Win64 和 LAN 设置。试切换自动和上海，检查普通设置、账号设置和 Deck 入口一致。
2. 暂时关闭 LAN，用合法拥有的免费游戏公开分支测试安装或继续。按 `app` 和 `task` 查找 `[steam-cdn]`。先确认 `effective-cell=47`。看到 `reason=regional-candidate` 表示目录有候选，`approved=1` 表示该仓库获准。目录中的 `https-akamai-only` 和 `https-chunk-pool` 描述常规 HTTPS 后备池。清单、候选和授权均不能证明游戏分块已从该节点写入。
3. 以 `chunk success` 的 `host`、`scheme` 和 `remote` 确认实际成功写入的来源。公网地址只取系统指标，代理、私网、缺失时显示 proxy、hidden 或 unavailable。每约 10 秒查看 `hosts[B/Bps/total]` 的有效响应体字节、每秒速率和累计值。只计校验并写入成功的 CDN 分块，排除 LAN、缓存、续传、清单和失败流量。检查暂停、完成或失败尾段。
4. 出现 `fallback=https` 时看 `reason`，如 `token-required-or-unconfirmed`、`manifest-ineligible`、`checksum` 或 HTTP 状态。关闭开关后暂停再继续，同一网络对比至少三个窗口。再打开 LAN 测试复用和断开后的回退。若只见 Akamai 写入，不能宣称已使用国内节点。

## 验证与复现

- [批量主机回归](../dist/native-build142/host-results.log) 38 项中 37 项通过，另跑的[游戏库](../dist/native-build142/steam-library-full.log)和[命令行脱敏](../dist/native-build142/log-redaction.log)通过，合计 39/40。涵盖地区、设置升级、Win64、LAN、工坊、DLC、登录同步等。命令行脱敏测试将输入改走临时文件，避免 141 双向管道阻塞，保留原断言。[Dock 旧失败](../dist/native-build142/dock-start-program.log)仍为 Game details 的 Steam starts 选择器保存和 dockProgram 回填两条，日志与 141 逐字节一致，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。
- [游戏库夹具](../tests/host/fixtures/SteamCDNCheck.swift)使用临时配置、模拟 CM、模拟 HTTPS、回环服务及 URLProtocol，跑生产安装、解密、校验、写盘代码，10 个 AddressSanitizer 阶段通过。上海 47 三个模拟主机各写入 8 块，24 块文件逐字节一致。混合目录优先国内 HTTPS。另测代理、应用限制、相似域名、旧清单重取、篡改标签、已有文件仅重下损坏块、暂停恢复、更新、卸载、关闭开关、非公开分支、清单身份不明、授权缺失或拒绝、响应长短异常、编码、302/403/503、密文损坏、同长度同 Adler-32 但 SHA-1 不符时的 HTTPS 回退，检查日志无误计和敏感信息。没有使用真实账号、请求真实游戏或安装到设备。
- [上游参考](../dist/native-build142/steam-reference.log)、140、141 和 142 的 20 行 parity 一致。[会话回归](../dist/native-build142/steam-session-jobs.log)和上游结果相同。非空许可未列入的被拒仓库 735、2347777 继续跳过，明确列入或空许可时拒绝仍失败，日志 117 超时场景停在 735 且零块。
- [原生依赖](../dist/native-build142/native142.py)在独立目录校验 FreeType，重建 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix。[打包脚本](../dist/native-build142/package142.py)校验 141 基包并沿用其余资源，使用 Xcode-beta、iPhoneOS SDK、独立 DerivedData、Debug 加 -O、关闭 debug dylib。156 份 Swift 的[类型检查](../dist/native-build142/typecheck.log)、工程及三个 Info.plist 的 plutil、git diff --check、[完整编译](../dist/native-build142/xcodebuild.log)、[链接映射](../dist/native-build142/link-map.txt)与[验包](../dist/native-build142/package.log)通过。核对 18 个 Win64 包名和摘要、地区资源、许可、日志、指标和国内分块传输符号。仍有 Swift 并发、部分 DXMT 对象目标 iOS 18 高于链接目标 17、扩展短版本 1.0 与主程序 0.2.0 不同和界面方向等历史警告。

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，HEAD 为 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。改动前在 `.git/mdeck-build142/snapshot141.tar.gz` 保存 35 份已改和 9 份未跟踪文件，核对内容、权限及 1 条删除记录。快照 SHA-256 为 `733e1d317875a5f1e2020f05861ab11a370ff4451ca94b793b3bb362478a09e8`。恢复时在独立的上述 HEAD 副本中解压，按 status141.z 在副本移除 `app/Madeira/SwiftSteam/Content/SteamCDN.swift`，HEAD141、status141.z、submodules141 是元数据。未回滚工作区、改动真实配置或子模块、覆盖历史包、安装到设备、提交、推送或发布。
