# mdeck Build 141 · Steam 下载地区与 CDN 日志

**覆盖 140 后，原来保存的有效地区会重新生效。** 如果希望保持 140 的自动行为，在下载地区里选“自动 · 跟随 Steam 登录地区”。改动在下一次安装、更新或暂停后继续时生效。正在运行的任务不会中途换区。选区只影响 Steam 目录请求，无法指定实际机房或保证下载提速。

## 交付和签名

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build141.ipa](../dist/native-build141/mdeck-NewUI-FSR-Build141.ipa) | 226,902,018 | `da89eb0b9beb7851e6b41cc4c28dc1a12fbeb72617c345e478db9a2a9f6e2fa2` |
| [mdeck-NewUI-FSR-Build141.zip](../dist/native-build141/mdeck-NewUI-FSR-Build141.zip) | 224,420,105 | `10afc9d3786ad900a5ee4ad2275a366f07760517396a45459c329c4715bd8502` |
| [verification.json](../dist/native-build141/verification.json) | 19,991 | `470f7ba616c083f01b4315eaa5cb1a95b80a599ce158fae113742e14e644f3b9` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 141 | `8C2758C5-B0B0-32AC-B898-FC6B9D83AA66` | 17.0 |
| MadeiraJITHelper | 141 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 141 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

IPA 解包后三组件各自通过 `codesign --verify --deep --strict`，UUID 均与本次 Xcode 产品一致。两个扩展的 UUID 与 140 相同。IPA、ZIP 均通过 CRC，ZIP 仅含 Madeira.ipa，和独立 IPA 逐字节一致。采用本地 ad hoc 签名，无 embedded.mobileprovision，设备需要适用的重签、JIT、容器和内存权限。

2026 年 12 月 12 日，在分支 `codex/droiddeck-ui` 的未提交 140 上开发，HEAD 仍为 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。修改前将 33 份已改文件和 6 份未跟踪文件保存到 `.git/mdeck-build141/snapshot140.tar.gz`，逐份核对内容和权限，SHA-256 为 `77124d6438ffbbd9dd736b24512bb2340787383b4a60f019a4c7795e48c88841`。恢复时请在独立的该 HEAD 副本上解压源文件，按包内 status140.z 的删除记录移除该副本的 `app/Madeira/SwiftSteam/Content/SteamCDN.swift`，HEAD140 与 status140.z 是快照元数据。未回滚工作区、修改真实配置和子模块、覆盖历史包、提交、推送或发布。

## 选择地区

- 普通界面的设置 › Steam › 下载、Deck 的 Steam 全局设置 › 显示 › 下载、Steam 账号和下载设置都使用 [SteamCDNSettingsRows](../app/Madeira/Onboarding.swift)。沿用原有 Steam 库启用条件。可按中文、英文、地区键或 CellID 搜索 [186 项内置地区](../app/Madeira/SteamDownloadRegions.json)，例如上海 47、香港 33、东京 32、新加坡 35、洛杉矶 64。
- [SteamRegionSetting](../app/Madeira/SwiftSteam/Content/SteamDownloadRegion.swift) 读写 `Documents/madeira.cfg` 的 `[ui]` 下的 `madeira.steam.cellID`。沿用 137 的十进制整数校验，范围 1 至 4294967295，无正负号、前导零或小数。有效旧值会显示名称和编号，表外值显示自定义。缺失或无效值按自动处理，读取时不改文件，选自动只清除该键。表外编号无法离线确认 Steam 是否接受。旧并发和 HTTP 选项保持原样，下载器不读取它们。
- [DepotDownloader](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 在游戏或工坊仓库任务入口取一次用户设置。自动模式在发请求时读取登录会话 CellID，含 0。每个任务只调用一次 GetServersForSteamPipe，`max_servers=20`。Win64 客户端自身下载设置和工坊普通网页文件入口不变。
- 沿用 140 的许可、PICS、仓库选择、授权、清单请求码、缓存、文件复查和续传策略。保留原域名和 HTTPS 判断、代理与应用限制筛选、去重、补入 Akamai、前六轮询、失败降级、每块最多五次尝试，CDN 并发 8、可用 LAN 并发 16。清单用前六加原列表最后一项（若未包含）。没有旧动态测速、跨地区重试、国内 HTTP 例外或 139 的许可限制。原有 ATS、Cookie 和默认重定向行为不变。

## 如何看 madeira-log.txt

[SteamCDNLog](../app/Madeira/SwiftSteam/Content/SteamCDNLog.swift) 使用常开的 SteamLog.event，沿用 [LogStore](../app/Madeira/LogStore.swift) 写文件，给并行追加加锁，无需启用 TRACE。按 `[steam-cdn]`、应用编号 `app`、临时任务号 `task` 和 `kind=game/workshop` 查找。保留原 `[steam-depot]`、`[steam-cdn] offered` 和 `[steam-lan]` 摘要。

| 字段 | 读法 |
|---|---|
| login-cell / manual-cell / effective-cell / region | 登录值、手选值或 auto、送入本次请求的编号及内置名称。表外为 unknown。 |
| directory-ms / status / candidate / reason / https | 目录往返时间、HTTP 状态、候选顺序、判定和 HTTPS 声明。域名不在原名单为 domain，另有 missing、invalid-host、lan-cache、no-https、proxy、app-restricted、duplicate、accepted。使用目录的 vhost 优先，缺失时读 host。目录请求失败保留状态或错误类别。 |
| chunk-pool / manifest-pool / akamai-only | 实际分块池、清单尝试列表、是否仅剩 steampipe.akamaized.net。候选被接受只表示符合筛选条件，实际使用看 success。 |
| depot-key / manifest-code / authorization / manifest prepare | 密钥、清单请求码、逐主机授权及清单准备耗时。授权的 cached、failed、结果码及空值标志、刷新状态不包含凭据。清单缓存标明 hit、miss 或 invalid，另有清单抓取、解析、文件准备及 verify-existing-ms 复查耗时。耗时有包含关系，请勿相加。 |
| manifest success / chunk success | 分别在清单解析成功和有效块写入成功后记录来源。origin 为初始主机，host 为最终响应主机，scheme 为 URL 协议，protocol 为协商的 HTTP 协议或 unknown。fetch-verify-write-ms 包含获取、解密、解压、校验和写入。 |
| remote | 仅从 URLSessionTaskMetrics 的最后一次匹配交易读取远端公网地址。系统标识代理时为 proxy，缺少指标或不匹配为 unavailable，私网、回环、本机等地址为 hidden。不查 DNS，不推断物理位置。代理识别依赖系统。 |
| failed / retry / failures | 失败类别、轮次或尝试次数、是否换主机或刷新授权，及累计失败次数。目录和清单、分块的情况分别记录。 |
| rate / window-ms / bytes / Bps / total | 从分块阶段起约每 10 秒一条 window，完成、取消暂停或失败时补 complete、paused 或 failed 尾段。按实际窗口时长算每秒字节数，total 为本次累计。准备阶段就退出会有零字节尾段。 |
| hosts[B/Bps/total] / inflight / stalled | 各最终主机的窗口字节、每秒速率、累计字节。在有进行中的 CDN 分块且该窗口无有效写入时 stalled 为 1，可能包含重试等待或本地处理。后台挂起会影响定时。 |

**计量口径**只计 CDN 响应体中通过 140 原版解密、解压、清单提供时的 Adler-32、大小检查并成功写入文件的块，按收到的加密压缩体字节数计。没有新增 SHA-1 或改变取块策略。排除 HTTP 头、清单、失败重试、写入失败、LAN、缓存命中、续传复用和本地检查，可能与进度条和系统流量不同。

同一任务中，清单和分块各对首次出现的端点组合最多记录 24 条，准备细节最多 80 条，失败细节每窗口最多 12 条，超额准备和失败详情计入 suppressed。按主机统计最多单列 16 个最终主机，额外归入 others。目录请求 20 项，异常超长响应最多逐项记录 64 条并报告截断。新日志不打印完整 URL、端口、签名、密钥、账号和文件路径。非安全主机名标为 redacted。下载器也去掉原有 LAN 地址和电脑名日志。

## 验证

**沿用 140 的 38 项主机检查，37 项通过。** [批跑结果](../dist/native-build141/host-results.log) 的前 37 项与单跑的[游戏库](../dist/native-build141/steam-library-full.log)组成原检查集。[Dock 旧断言](../dist/native-build141/dock-start-program.log)仍有 Steam starts 选择器和 dockProgram 回填两项失败，日志与 140 逐字节相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。未修改这两项。另加 [quiet-log](../dist/native-build141/quiet-log.log) 通过，命令行脱敏的 sweep 在双向管道卡住，终止该测试子进程后仅将输入改由临时文件传递，原断言和数据[重跑通过](../dist/native-build141/log-redaction-retry.log)。

- [主机夹具](../tests/host/fixtures/SteamCDNCheck.swift)使用临时 Documents、合成 CM 和加密块。三入口为源码接线检查。186 项地区表及双语指纹、搜索、旧 47、自定义上限、非法值回退、自动 7、0、64 和手动请求通过。拦截的是生产代码实际构造的 URL。工坊在首次进度回调把 47 改为 35，当前工坊仍发 47，下一次游戏发 35。[升级测试](../dist/native-build141/unified-settings.log)覆盖 137 → 138 → 139 → 140 → 141 和重复覆盖，文件内容、编号和备份数量不变。
- 游戏库 10 个 AddressSanitizer 阶段通过。用三个模拟域名重现日志 119 的全弃和 Akamai 备用。正常池 24 个加密块分给前六台各四个，峰值 8，LAN 峰值 16。覆盖降级重试、清单拒绝与授权刷新、缓存损坏、暂停恢复、更新、卸载、切号。用回环重定向实测 URLSessionTaskMetrics 隐藏本地地址和端口，用合成字段验证公网 IPv4/IPv6、最终主机、缺失和代理。初测发现共享地址段掩码有误，修正后覆盖 100.64.0.0/10 两端。并发计数、10 秒模拟时钟、零进展、尾段、LAN 排除及脱敏通过。
- [上游参考](../dist/native-build141/steam-reference.log)、140、141 的 20 行 parity 一致。[会话测试](../dist/native-build141/steam-session-jobs.log)和[上游会话](../dist/native-build141/session-reference.log)相同。非空许可不含被拒仓库时跳过 735、2347777，明确包含或许可空时相应拒绝仍失败，日志 117 的模拟超时在 735 停止且零块。包分批、PICS 分片、DLC、工坊、LAN、Win64 和登录同步通过。登录文件白名单已登记两份新增源码，旧的只读地区断言更新为选择器接线及原有网络限制。
- [原生脚本](../dist/native-build141/native141.py)在临时树核对 FreeType 并重编 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix。[打包脚本](../dist/native-build141/package141.py)核验 140 基包后沿用其余资源。Xcode-beta、iPhoneOS 27 SDK、独立 DerivedData、Debug 加 -O、关闭 debug dylib。[155 份 Swift 类型检查](../dist/native-build141/typecheck.log)、工程及三个 Info.plist 的 plutil、git diff --check、[完整构建](../dist/native-build141/xcodebuild.log)、[四库链接映射](../dist/native-build141/link-map.txt)和[验包](../dist/native-build141/package.log)通过。核对 18 个 Win64 客户端包名和摘要、地区资源、选择器、日志、指标与许可符号。原有 Swift 并发、部分 DXMT 对象目标 iOS 18 高于链接目标 17、扩展短版本 1.0 与主程序 0.2.0 不同及界面方向等警告仍在。

## 真机复测

1. 备份测试容器，按设备权限重签后覆盖 140。先看原地区、游戏和 Win64 设置是否保留。在三个入口互相核对一次，试搜上海、香港及数字 32，检查无效自定义值不能保存。
2. 用有权限的账号刷新游戏库，在自动模式安装或继续 730，记下 login-cell、effective-cell、候选和实际池。对照日志 119 的三项全弃、735 和 2347777 被拒后跳过、清单准备和下载开始。119 只给出 offered=3、usable=0、skipped-other=3，无法确认原三个主机及真实淘汰原因。
3. 同一网络手选一个地区，暂停后继续，核对新任务的 CellID、清单与分块的实际成功主机、remote、至少两个窗口及尾段。若命中缓存，清单可以没有网络成功行。再切回自动，检查下一次更新和工坊任务。对比 LAN、掉线重试、前后台和恢复，不把服务器地址或地区选项当作机房证明。
4. 未使用真实账号，未下载真实游戏，未安装到设备。主机模拟不能证明线上 Steam 响应、真机 UI 交互、网络速度、签名权限或游戏能启动。
