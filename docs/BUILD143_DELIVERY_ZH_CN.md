# mdeck Build 143 · Steam 免费游戏标记修复

Build 143 识别 PICS 的 `extended.isfreeapp`。在离线测试中，普通仓库 2347770 经过模拟 Steam 授权，从国内候选取得分块并校验写盘。已拥有的 DLC 仓库 2347779 仍走常规 HTTPS。没有使用真实账号、下载真实游戏或测量真机速度。

## 交付文件

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build143.ipa](../dist/native-build143/mdeck-NewUI-FSR-Build143.ipa) | 226,946,526 | `bcdeb8316a72d930d061bd418a2177068595b06a5a176a285a0276a069de2d47` |
| [mdeck-NewUI-FSR-Build143.zip](../dist/native-build143/mdeck-NewUI-FSR-Build143.zip) | 224,466,908 | `8289fbf49b9f0550e36a9880d6fd9bb565e35751aea8ca05fb05085ff161aa8e` |
| [verification.json](../dist/native-build143/verification.json) | 21,239 | `70d4741e15f7b4a8a5a9adc3eb931cfa4b6452d79faa96851fe03b8ada8ba9f7` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 143 | `B4F6E284-36D2-3FF6-A634-4BDB6E367BC7` | 17.0 |
| MadeiraJITHelper | 143 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 143 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

三项均为本地 ad hoc 签名，无 embedded.mobileprovision。真机需按设备重签并配置容器、JIT 与内存权限。覆盖前备份容器，保留原签名身份和应用标识，核对游戏和配置。本次没有安装到设备。

## 原因和边界

日志 121 第 33–95 行里，上海 47 找到了三个候选，九个仓库均记录 `not-public-game`。此前查到的[公开元数据](https://api.steamcmd.net/v1/info/730)对应构建 27215354，类型为 Game，common 下没有免费字段，extended 下的 isfreeapp 是字符串 `1`。142 只检查 common，离线可复现漏判。设备日志缺少当时的 PICS 原始字段，仍需看 143 的现场日志确认。

- [SteamAppInfo](../app/Madeira/SwiftSteam/Library/SteamAppInfo.swift) 在应用层读取 common.isfreeapp、extended.isfreeapp 和 common.freetodownload，标记键忽略大小写。只接受文本叶值 `1`、`0`，至少一个明确为 `1` 且没有冲突、非法或歧义才继续。标记全部缺失或明确为零时沿用常规 HTTPS。没有按应用号放行。原来的 freeToDownload 仍只由 common 下原拼写的 freetodownload 决定。
- [文本 VDF 解析器](../app/Madeira/SwiftSteam/Library/SteamLibraryFetcher.swift) 识别末尾空字符，在同名键覆盖或区段截断时额外报告歧义。保留普通解析字典和原版许可、PICS 请求。为稳妥起见，即使重复键出现在其他区段，这一份元数据也只走常规 HTTPS。
- [下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 保留密钥请求、清单归属、安装调度、原配置和覆盖保护。只有公开分支普通游戏仓库、身份可确认且无定制可执行文件的清单才可能尝试国内分块。每个主机仍须获得 Steam 明确的空令牌许可。继续使用 HTTPS 清单、绑定缓存、限长、解密解压、长度、Adler-32（有值时）和明文 SHA-1 校验。国内分块失败转常规 HTTPS，LAN 优先级与并发沿用 142。清单信任仍依赖 CM 和 HTTPS，未新增 Valve 数字签名验证。
- 仅主应用对 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com` 三个精确域名保留 ATS 例外，两个扩展均无例外。HTTP 会暴露域名、仓库号、分块哈希、大小和时序。可在设置 › Steam › 下载关闭国内节点，下一次安装、更新或继续生效。

## 真机怎么看

1. 暂时关闭 LAN，选择上海，开启国内节点，用合法拥有的免费游戏公开分支安装或继续。按 `[steam-cdn]` 的 app 和 task 对照，确认 `effective-cell=47` 和 `reason=regional-candidate`。
2. 有候选时检查任务中的 `regional metadata`。本次模拟输入对应 `type=Game branch=public free=free common.isfreeapp=missing extended.isfreeapp=1 common.freetodownload=missing`。状态只记录有限枚举，不输出原始值、私有分支名、密钥或令牌。共用每任务最多 80 条详情的限额。
3. 按仓库看 `approved=1` 或 `fallback=https reason=...`。授权成功只表示可尝试。下表给出常见原因。

| 原因 | 含义 |
|---|---|
| free-missing、free-negative、free-conflict、free-invalid、free-ambiguous | 无免费标记、明确为零、相互矛盾、非法值、重复或结构不明确 |
| app-type、non-public-branch | 应用类型或分支不符合条件 |
| dlc、shared-install、borrowed-depot、ownership-ambiguous | DLC、共享运行库、借用仓库、归属字段不明确 |
| manifest-not-public、key-invalid、manifest-identity、custom-executable | 公开清单编号、密钥长度、清单身份或定制文件限制 |
| no-session、token-required-or-unconfirmed、authorization-failed、checksum | 无有效会话、令牌要求或授权不明、授权失败、分块校验失败 |

4. **认准 `chunk success` 的 host、scheme、remote，以及 `hosts[B/Bps/total]` 里对应主机增长的字节数。** remote 可能因代理或隐私隐藏。只出现候选、授权、清单或 Akamai 成功写入，都无法证明国内节点已传送有效分块。对比速度时，在相同网络分别开关国内节点，暂停再继续，各看至少三个约 10 秒窗口，排除 LAN 与缓存。

## 回归与构建

- [主机批量](../dist/native-build143/host-results.log) 37/38，加上[命令行脱敏](../dist/native-build143/log-redaction.log)和[完整游戏库回归](../dist/native-build143/steam-library-full.log)共 39/40。[Dock 旧失败](../dist/native-build143/dock-start-program.log)为 Game details 的 Steam starts 选择器保存和页面回填两条，141、142、143 日志逐字节相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。
- [测试驱动](../tests/host/check-steam-library.py)和[夹具](../tests/host/fixtures/SteamCDNCheck.swift)通过模拟 CM 发送文本 VDF 字节，经过生产 fetchInstallInfo、仓库选择、请求密钥、授权、清单、加密块传输、解密校验和临时目录写盘。[142 快照对照](../dist/native-build143/steam-baseline142.log)用相同输入没有国内授权请求。143 为 2347770 向三台模拟主机申请授权，写入一个国内块。DLC 2347779（2279721）的两个块均走 HTTPS。两仓库重名文件按原挂载顺序覆盖，独有文件逐字节核对。另一个 24 块夹具每台写入 8 块。
- 10 个 AddressSanitizer 阶段通过。覆盖大小写、数字外层、旧 common、缺失、付费、冲突、重复、非法类型、截断、共享和借用、非公开分支、定制文件、清单身份异常、令牌要求和不明授权、篡改、同长度同 Adler-32 但 SHA-1 不同的 HTTPS 回退，以及缓存复查、暂停恢复、更新、卸载和普通 HTTPS。只用模拟数据、回环和临时配置。
- [上游](../dist/native-build143/steam-reference.log)、141、142、142 快照和 143 的许可对照 20 行相同。[会话测试](../dist/native-build143/steam-session-jobs.log)与上游一致。对 735 和 2347777，拒绝且非空许可未列入时跳过，列入或空许可时仍失败。日志 117 超时用例停在 735，零块。
- [原生脚本](../dist/native-build143/native143.py)在隔离目录校验 FreeType 并重建 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix。[打包脚本](../dist/native-build143/package143.py)验证 142 基包和主程序摘要，沿用其余资源。Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 -O、关闭 debug dylib。156 份 Swift [类型检查](../dist/native-build143/typecheck.log)、工程和三个 Info.plist 的 plutil、git diff --check、[完整构建](../dist/native-build143/xcodebuild.log)、[链接映射](../dist/native-build143/link-map.txt)与[验包](../dist/native-build143/package.log)通过。保留 Swift 并发、部分 DXMT 对象 iOS 18 高于链接目标 17、扩展短版本 1.0 与主程序 0.2.0 不同、界面方向等历史警告。
- 解包后对三项分别执行 `codesign --verify --deep --strict`，UUID 均与本次 Xcode 产物相同。核对 ATS、186 个地区资源、18 个 Win64 包名和摘要、日志及传输符号、新诊断字段和旧笼统原因移除。两层 CRC 通过，ZIP 仅含 Madeira.ipa，与独立 IPA 逐字节相同。

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，HEAD `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。修改前创建 `.git/mdeck-build143/snapshot142.tar.gz`，SHA-256 为 `2b68377d1783075a8489c9b9a37aec2e4143304a2b9c30d69bac25bf841f0711`，核对 36 份已改、11 份未跟踪文件的内容和权限及 1 条删除记录。恢复时在独立 HEAD 副本解压，按 status142.z 移除副本中的 `app/Madeira/SwiftSteam/Content/SteamCDN.swift`，HEAD142、status142.z、submodules142 是快照元数据。对照测试将解压目录作为 `MADEIRA_BUILD142` 运行 `python3 tests/host/check-steam-library.py`。未重置工作区、改动历史包、真实配置或子模块，未提交、推送或发布。
