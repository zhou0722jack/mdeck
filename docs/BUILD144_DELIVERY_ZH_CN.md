# mdeck Build 144 · Steam 国内候选授权诊断与目录重试

日志 125 中，上海 47 已正确识别免费游戏。八个仓库各有三次匹配的授权回复，最后统一回退到 HTTPS。旧日志无法区分拒绝、缺字段、令牌要求和编码差异。**144 在常规日志记录这些区别，保留 143 的放行条件。** 日志 124 中的目录查询在 30,221 毫秒后以 url-1001 超时，144 给同一目录查询增加有限重试。本次只做本地合成验证，没有用真实账号、发送实际授权请求、下载游戏或安装到设备。现场回复内容和速度仍需真机确认。

## 交付文件

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build144.ipa](../dist/native-build144/mdeck-NewUI-FSR-Build144.ipa) | 226,967,945 | `4cd50b5e07b45272bd986eaa67b6169ca4ee124bea71e4a2ad7f28473eb3798b` |
| [mdeck-NewUI-FSR-Build144.zip](../dist/native-build144/mdeck-NewUI-FSR-Build144.zip) | 224,486,838 | `1a74f0c90b23025d0fc972687e64212f5a54e34d578c5fdcdf77f63c20d0f398` |
| [verification.json](../dist/native-build144/verification.json) | 21,661 | `6bdbcca2c89a26f5abbec0d949a0bf27c5e42bf62f1eefb216fb7a7253985f4a` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 144 | `9093CCA7-EAA8-349B-8CB6-E79C5FF4C6E6` | 17.0 |
| MadeiraJITHelper | 144 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 144 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

三项均为本地 ad hoc 签名，无 embedded.mobileprovision。两项扩展的可执行文件 UUID 与 143 相同，包内版本均已更新。真机使用前备份容器，沿用原签名身份、应用标识、容器、JIT 与内存权限重签，核对原配置和已装游戏。

## 真机复测

1. 在设置 › Steam › 下载选择上海，开启国内节点，暂时关闭 LAN。对合法拥有的免费游戏公开分支，正常安装或继续。无需打开 TRACE。按 `[steam-cdn] app=730 task=… kind=game` 分组，检查 `effective-cell=47` 和 `directory attempt=`。目录失败时先看是否重试成功，最终 `fallback=akamai` 时可能没有国内候选。
2. 查 `reason=regional-candidate` 和 `regional metadata`，确认三台候选、`branch=public free=free` 及 `extended.isfreeapp=1`。候选行的 `vhost` 区分 same、different、absent、host-missing。沿用原有 vhost 优先顺序。候选未通过资格检查时按原日志查看仓库排除原因。
3. 查同一任务的 `regional-auth depot=2347770 origin=`，再按仓库和主机归类。若与 125 的候选和仓库相同，应有 24 行。仅摘取相关诊断行，先检查其他内容是否涉及隐私。不要分享完整 TRACE、账号信息或授权数据。
4. 看到 `approved=1` 仅表示该次回复符合 143 条件。切号或取消仍可使整批无效。判断是否实际使用国内主机，看 `chunk success` 的 host、scheme、remote 和 `hosts[B/Bps/total]` 中该主机校验写盘字节增长。代理可能隐藏 remote。对比速度时在相同网络开关国内节点，暂停再继续，分别取至少三个约 10 秒窗口，排除 LAN 和缓存。

### 如何读授权诊断

| 字段 | 含义 |
|---|---|
| `ms`、`account-match` | 包含确保连接的耗时，以及回复或异常时会话是否与本批开始时一致，1 为一致 |
| `eresult` | CM 消息头返回的整数，1 为成功。missing 表示没有该字段，0 是显式零。unavailable 表示未取得回复 |
| `body`、`token`、`expiry` | 响应体 empty 或 nonempty。令牌字段 missing、empty 或 present。期限字段 missing、zero 或 nonzero |
| `parse`、`unknown`、`duplicate` | 独立 Protobuf 观察结果，未知字段和重复字段用 0、1 表示。只有 ok 才能把全体字段当作完整解析，异常时字段可能只反映已读部分。超过 64 KiB 或 128 种字段记为 limit |
| `proto-shape`、`exact143`、`comparison` | 分别表示解码形态、是否逐字节匹配原三种形式、两种分类是否一致。explicit-empty 表示明确空令牌且期限缺失或为零，无重复或未知字段。different 只提示编码差异，不授予权限 |
| `approved`、`fallback`、`reason` | 143 的单次判断。缺失 EResult、空响应、缺失令牌、非空令牌、非零期限、未知或重复字段、解析差异继续走 HTTPS。请求异常看 `request-error` 和 `authorization-failed` |

[会话](../app/Madeira/SwiftSteam/Core/SteamSession.swift)沿用原 job 匹配，一次请求只取它自己的回复，保留头字段出现标志。[下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)继续按相同的仓库、主机、应用和 4 秒超时发起原调用，仅当 EResult 为 1、账号相同、字节精确匹配原三种形式时才可尝试。独立的[诊断解析](../app/Madeira/SwiftSteam/Content/SteamRegionalCDN.swift)在判断之后执行，不发新请求，不参与权限判断。沿用 HTTPS 清单、绑定缓存、身份和归属检查、分块限长、解密解压、长度、Adler-32（有值时）及区域路径的明文 SHA-1 校验、HTTPS 回退和原调度。清单信任仍依赖 CM 和 HTTPS。

[日志](../app/Madeira/SwiftSteam/Content/SteamCDNLog.swift)为每个任务预留独立的 96 条授权诊断，不占用原 80 条详情。超额计入 suppressed。只接受三台精确候选域名。诊断不记录或持久化原始回复、令牌值、账号、密钥、完整 URL、授权参数、具体期限、错误描述或服务器自由文本。TRACE 的响应方法名限制为已知枚举，握手协议只记录是否匹配。既有 HTTPS 授权内存缓存和登录凭据机制保持不变。原速率日志仍含主机、经筛选的公网端点、字节和时序。HTTP 仍有域名、仓库、分块哈希、大小及时序可见的风险，可关闭国内节点。

## 目录策略与耗时

- 仅 GetServersForSteamPipe 查询重试，游戏和创意工坊沿用各自本次设置快照。最多共 3 次，单次最多 10 秒，退避 0.5 秒、1 秒，总计 30 秒预算，最后一次按剩余时间缩短。超时后取消网络任务，系统调度和收尾可能带来少量额外耗时。成功立即返回。不换区、不持久缓存目录、不改变清单或分块重试。
- 可重试情况为超时、连接中断、DNS 查询失败、找不到或连不上主机，以及 HTTP 408、500、502、503、504。HTTP 429 或错误响应带 Retry-After 时停止重试。重定向、证书错误、拒绝、结构异常等不盲试。失败沿用原 Akamai 回退。取消和检测到切号时中止，发起前及收到结果后核对会话。
- 每次记录 `attempt`、`ms`、`status`、`result`、`reason`。只使用本次 URLSessionTaskMetrics 最后一笔匹配事务的时间。DNS、连接、TLS、请求开始到首字节、首字节到响应结束分别为 `dns-ms`、`connect-ms`、`tls-ms`、`first-byte-ms`、`response-ms`。连接时间可能包含 TLS，不能简单相加。复用看 `reused=yes`，缺失看 `metrics=missing` 或 `na`。status=0 表示未取得可用 HTTP 状态。不能凭缺失的指标推断故障阶段。

## 隔离验证与构建

- [主机批量](../dist/native-build144/host-results.log) 37/38，加上[命令行脱敏](../dist/native-build144/log-redaction.log)和[完整游戏库](../dist/native-build144/steam-library-full.log)共 **39/40**。[Dock 旧失败](../dist/native-build144/dock-start-program.log)仍为 Game details 的 Steam starts 选项保存和页面回填两条，141 至 144 日志 SHA-256 均为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。
- [测试驱动](../tests/host/check-steam-library.py)和[夹具](../tests/host/fixtures/SteamCDNCheck.swift)使用脚本化 CM、内存网络、回环、临时配置和合成加密块。10 个 AddressSanitizer 阶段通过。覆盖 124 同区超时再成功、第三次成功、耗尽、限流、永久失败、指标缺失、取消、退避中取消和切号。时间戳计算用合成值，未测真机 DNS 或 TLS。
- 模拟 125 的 731、732、736、737、738、2347770、2347771、2347774 各三台。第一组统一构造 24 条空响应，第二组乱序混合 24 种字段状态、异常和请求错误。均只走 HTTPS。另测 2347770 的三种原精确回复、切号、非标准编码差异、日志额度、脱敏、DLC、篡改后回退、校验、缓存、暂停恢复、更新和卸载。空响应是测试输入，旧日志无法证明设备收到了空响应。
- [上游](../dist/native-build144/steam-reference.log)、[143 快照](../dist/native-build144/steam-baseline143.log)及 144 的许可对照 20 行一致，143 与 144 的授权对照 4 行一致。735、2347777 被拒且非空许可未列出时跳过，列入或空许可仍失败。日志 117 超时用例停在 735 且零块。[会话测试](../dist/native-build144/steam-session-jobs.log)保留上游 18 行结果，另验证 EResult 缺失、显式零、成功和 TRACE 脱敏。
- [原生脚本](../dist/native-build144/native144.py)在隔离目录校验本地 FreeType，重建 wineserver、ntdll、win32u、DXMT 的 winemetal_unix。[打包脚本](../dist/native-build144/package144.py)验证 143 基包和主程序摘要，沿用其余资源。Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 -O、关闭 debug dylib。[156 份 Swift 类型检查](../dist/native-build144/typecheck.log)、工程和三个 Info.plist 的 plutil、git diff --check、[完整构建](../dist/native-build144/xcodebuild.log)、[链接映射](../dist/native-build144/link-map.txt)通过。保留 Swift 并发、部分 DXMT 对象构建目标 iOS 18 高于链接目标 17、扩展短版本 1.0 与主程序 0.2.0 不同及界面方向等历史警告。
- [验包](../dist/native-build144/package.log)与[独立复核](../dist/native-build144/recheck.log)核对三个组件的版本、UUID 和解包后的 `codesign --verify --deep --strict`。仅主应用对 st.dl.eccdnx.com、xz.pphimalayanrt.com、dl.steam.clngaa.com 三个精确域名有 ATS 例外。核对 186 个地区、18 个 Win64 包名及摘要、RegionalAuthObservation 和 DirectoryTimings 等符号、授权和目录日志标志。两层 CRC 通过，ZIP 仅含 Madeira.ipa，与独立 IPA 逐字节一致。

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，HEAD `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。改动前创建 `.git/mdeck-build144/snapshot143.tar.gz`，SHA-256 为 `6e0a7a326c11213e8675665b6c98c90cfdc562419c94b79f1c784cd6f25117cd`。已核对 36 份改动和 12 份未跟踪文件的内容及权限、1 条删除记录。恢复时在独立 HEAD 副本解压，按同目录 status143.z 从副本移除 app/Madeira/SwiftSteam/Content/SteamCDN.swift，HEAD143 和 submodules143 记录基线。快照对照使用 `MADEIRA_BUILD143=.git/mdeck-build144/baseline143 python3 tests/host/check-steam-library.py`。历史包、子模块和用户配置保留，未重置、提交、推送或发布。
