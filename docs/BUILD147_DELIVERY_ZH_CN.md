# mdeck Build 147 · 大陆内容节点按需授权

**日志 128 的上海 47 仍会暂停。** 当仓库 731 的可信清单缓存命中、三个节点仅支持 HTTP 且 Steam 为它们返回非空临时令牌时，Build 147 保留进度，显示需要受保护的传输。合成回放中，三台主机各申请一次授权，实际内容请求为零。没有发现这组条件下受支持的安全传输路径。不会明文发送令牌、猜测 HTTPS 支持、试探性取块，也不会转到境外或局域网。若继续时 Steam 目录提供合规大陆 HTTPS 节点，下载器可重新申请授权并接着下载。

## 使用和诊断

保留用户当前模式。要限制原生下载来源，确认「设置 › Steam › 下载 › 内容下载模式」为「仅使用中国大陆内容节点」。在原生游戏库点安装或继续即可，已有文件会先校验。需要保留进度时使用暂停，主动取消首次安装仍沿用原界面清理逻辑。单块验证模式不安装游戏。普通模式原有行为不变。

同一任务的脱敏 `[steam-cdn]` 记录可按下表解读。不要分享完整 TRACE、带参数的地址或账号信息。

| 记录 | 含义 |
|---|---|
| `mainland plan`、`cache=hit`、`auth-policy=on-demand` | 已有可信清单。https 数字是目录筛选后的候选数，尚未给每个候选申请授权。 |
| `regional-auth`、`on-demand=1` | 按需向 Steam 申请。记录主机、协议能力、结果和字段是否存在，不记录授权值。 |
| `manifest` | 缺可信缓存且没有合规 HTTPS 清单来源，跳过申请和内容请求。 |
| `http-auth` | 当前 HTTP 路径需要受保护传输。没有收到节点的 HTTP 错误码。 |
| `unconfirmed`、`denied`、`expired`、`network` | 分别表示未获明确确认、Steam 拒绝、授权已过期、网络或服务暂时不可用。 |
| `http-403`、`http-503` 等 | 内容节点实际返回的 HTTP 状态。清单和分块的刷新记录另带状态码。 |
| `integrity` | 清单、内容或传输校验未通过。以安装完成和最终安装记录核实交付。 |

## 本版实现

- 参考 [DepotDownloader d4a47ed1](https://github.com/SteamRE/DepotDownloader/blob/d4a47ed1/DepotDownloader/ContentDownloader.cs) 的需求触发及分阶段恢复思路，在 [Swift 下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 独立实现。先查清单，再查磁盘，只有需要联网取清单或缺块才为选中的节点向已登录 Steam 会话申请授权。未授权时不先发内容请求。继续、修复和工坊仓库共用生产下载路径。
- 每份计划仅在内存中按账号、所属应用、仓库、协议和精确主机复用授权。并发等待同一次申请。检查服务期限，无正期限的有效答复最多复用 60 秒。临时错误或已过期答复最多再申请一次。HTTPS 清单遇到 401 或 403 可更新一次授权和请求码，请求码仅在当前清单内最多复用 240 秒。明确拒绝请求码时停止。分块按主机限制一次 401 或 403 刷新，旧响应不能清除已更新的授权。失败后只在可用大陆候选中有限切换，保留[加权轮转和退避](../app/Madeira/SwiftSteam/Content/SteamPipeServer.swift)。
- 维持许可、DLC、共享归属、分支和仓库密钥校验。HTTP 仅限原来符合条件的免费公开游戏加密分块，要求成功答复中明确空令牌且有效期为空或零，缺字段、额外字段或非空令牌均不能放行。清单请求码和非空令牌只用于合规 HTTPS 内容请求。保留精确域名、地区、协议和端口核验、拒绝代理和重定向、禁用 LAN、禁止境外备用、工坊直链暂停等规则。
- 沿用 HTTPS 清单身份检查或与密钥、仓库、GID 和载荷绑定的 HMAC 缓存，未新增 Valve 独立签名验证。保留布局、密文长度、解密解压、明文长度、提供的 Adler-32、分块及文件 SHA-1、暂存回读、续传重验和发布失败回滚。暂存仍需额外空间，突然断电或拔盘时无法保证多文件替换的原子性。

## 离线验证

[主机测试](../tests/host/check-steam-library.py)使用[合成夹具](../tests/host/fixtures/SteamCDNCheck.swift)、模拟 Steam 会话、内存网络、URLProtocol 和回环，隔离临时目录。没有真实账号、真实授权或游戏内容请求。HTTPS 测试替换了网络边界，未实测公网 TLS、节点可用性或速度。

- [游戏库完整回归](../dist/native-build147/steam-library-full.log)的 10 个 AddressSanitizer 阶段通过。严格冷安装 2 仓 26 块，峰值并发 8。中断后重新校验，复用 1 块并续取 25 块。完整修复不申请授权，损坏 1 块时只申请一次明确免令牌授权并成功通过 HTTP 修复。覆盖更新、共享仓库、DLC、工坊、损坏缓存、重定向、内容错误及发布失败回滚。
- 合成 401 清单更新授权和请求码，403 分块刷新一次后成功，持续拒绝则暂停。8 路并发共用一次过期授权替换并完成 24 块。验证超时、取消、切号、缺字段、CM 明确拒绝、节点 302、403 和 503。日志 128 条件下暂停，目录随后增加合规 HTTPS 节点时续取两块，保留已有进度文件。日志 126 的 8 个独立仓库启动中，7 个缺可信清单，跳过授权，另 1 个向 3 台主机申请，均不请求内容。严格模式禁止来源和 LAN 请求均为 0。HTTP 夹具断言无查询串、用户信息、凭据头或请求体，日志断言无合成令牌及请求码。
- [批量回归](../dist/native-build147/host-results.log) 37/38，加[脱敏](../dist/native-build147/log-redaction.log)和游戏库共 **39/40**。唯一失败为 [Dock 历史用例](../dist/native-build147/dock-start-program.log)的 Game details › Steam 启动选项保存及页面回填。日志和 146 逐字节相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。未改 Dock。[上游](../dist/native-build147/steam-reference.log)、[144](../dist/native-build147/steam-baseline144.log)和本版 20 行许可对照一致，144 与本版 4 行授权对照一致。

## 构建和验包

[原生依赖](../dist/native-build147/native147.py)在临时副本校验本地 FreeType，重建 wineserver、ntdll、win32u 和 DXMT winemetal_unix。[打包脚本](../dist/native-build147/package147.py)校验 146 基包及主程序，复用未变资源。用 Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 -O，关闭 debug dylib。[158 份 Swift 类型检查](../dist/native-build147/typecheck.log)、工程与三个 plist 的 plutil、git diff --check、[完整构建](../dist/native-build147/xcodebuild-initial.log)和[修复并发错误提示后重建](../dist/native-build147/xcodebuild.log)通过。[链接映射](../dist/native-build147/link-map.txt)确认四个归档。仍有并发、界面方向、部分 DXMT 对象目标版本较高和扩展短版本 1.0 与主应用 0.2.0 不一致等警告。

[打包验证](../dist/native-build147/package.log)和[独立复核](../dist/native-build147/recheck.log)通过。解包后核对三个版本、UUID、各自的 `codesign --verify --deep --strict`、功能符号、186 个地区、Win64 资源和中文资源。主应用 ATS 仅有原三个精确例外 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com`，扩展无例外。两层 CRC 通过，ZIP 只含 Madeira.ipa，与独立 IPA 逐字节相同。

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build147.ipa](../dist/native-build147/mdeck-NewUI-FSR-Build147.ipa) | 227,153,753 | `b62b0813b6dd4e798b64022a10f686d85c259df46d11b62003cb25af74e078e0` |
| [mdeck-NewUI-FSR-Build147.zip](../dist/native-build147/mdeck-NewUI-FSR-Build147.zip) | 224,670,571 | `06b84c35a273a853302a592b60ff8ee3fcb4be8df2e19cbc8918658bb359cc76` |
| [verification.json](../dist/native-build147/verification.json) | 22,949 | `ae9e47752cbaa37ac58dca511092aca4fc7fba1e0ff109951c425189aebd4c92` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 147 | `304F5782-1C64-3FAF-A36A-F72F9F3D5223` | 17.0 |
| MadeiraJITHelper | 147 | `4B5CB0E6-D2C4-3D0F-BFE0-0E3BA2C073FF` | 26.0 |
| MadeiraMemoryHost | 147 | `4EFAEF1B-2F84-3E35-8064-9BAAAB8FDDD7` | 17.0 |

## 真机限制和恢复

本地 ad hoc 签名包不含 embedded.mobileprovision。未安装到设备，未提交、推送或发布。真机验收前先备份容器，保留原标识、容器、签名身份、JIT 和内存权限重签。建议核对已有游戏、配置、下载模式及 Win64 选项，再验证冷安装、暂停重启、续传和修复。域名和地区筛选无法证明 DNS 路由、透明代理、VPN 或机房物理位置。HTTP 仍会暴露主机、仓库号、块哈希、大小及时序。控制服务及 Windows Steam 自身流量不属于原生内容节点限制范围。

2026 年 12 月 12 日，原分支 `codex/droiddeck-ui`，HEAD 保持 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。修改前保存 `.git/mdeck-build147/snapshot146.tar.gz`，SHA-256 为 `820bff6616a9ffbe3ced442f1c502d0508993e6f4cd2116dd77eb0acdbe1e111`。解包核对 39 份修改文件和 16 份未跟踪文件内容及权限。恢复时在独立 HEAD 副本上解压，按同目录 status146.z 中的删除记录移除 app/Madeira/SwiftSteam/Content/SteamCDN.swift，参照 HEAD146 和 submodules146.recursive 核对基线。历史包、子模块和用户设置未变。
