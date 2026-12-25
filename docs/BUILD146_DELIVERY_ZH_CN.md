# mdeck Build 146 · 原生 Steam 大陆内容下载

**设置 › Steam › 下载 › 内容下载模式** 默认选「仅使用中国大陆内容节点」。在 mdeck 原生游戏库点安装、更新或继续即可开始实际下载，无需启动 Wine 或 Windows Steam。**上海 47 若仍是日志 127 的条件，146 会暂停。** 三个候选只提供 HTTP，仓库 731 的三份授权都有令牌和期限。缓存命中只能提供文件清单，无法安全传递令牌。本次没有真实账号、Steam 授权或游戏内容请求，没有安装到设备，未确认现场能完成安装或达到何种速度。

## 真机验收

1. 先备份应用容器。本地 ad hoc 包不含 embedded.mobileprovision。按原标识、签名身份、容器、JIT 和内存权限重签。覆盖后检查已有游戏、配置及 Win64 选项。
2. 选上海 47 等大陆地区。自动跟随登录分配的 CellID，若分到未确认地区，严格模式会暂停。新装、145 验证开或关、旧地区优先关闭都默认严格。旧抽测键不生效，选择模式后保存到 `[ui]` 的 `madeira.steam.contentMode`，同时移除旧 `madeira.steam.mainlandProbe`。其他配置不变。模式按任务启动时读取，改设置前先暂停正在运行的普通任务，再继续。重启确认选择保留。
3. 用已拥有的小型游戏冷安装，观察清单、文件检查和下载。传输中暂停、重启、继续，再修复、更新并检查已拥有的 DLC 和共享运行库。确认实际文件、安装记录和原生游戏库条目一致。另试工坊仓库和直链，直链应暂停。需保留首次下载进度时选「暂停」，主动取消首次安装沿用原界面清理部分文件的语义。
4. 日志只分享同一任务脱敏后的 `[steam-cdn]` 行。核对 `directory source=cm/web`、`candidate`、`mainland plan depot=` 的缓存和授权数量、`manifest success`、`chunk success`、`hosts[B/Bps/total]`、`rate=complete` 及最终安装记录。重现 127 时应看到 `cache=hit https=0 http-approved=0` 和 `mainland pause reason=http-auth`，没有该任务的内容请求或有效字节。切号后不应发布原任务。不要分享令牌、带参数的 URL 或完整 TRACE。
5. 只在需要诊断时选「仅验证中国大陆内容节点」。它仅验证符合条件的免费公开仓库和一个块，临时写入后暂停，工坊也暂停。选择「普通下载（允许境外和局域网）」才允许旧备用路径。只要大陆节点时请保持默认模式。

## 实现与限制

- **B5** [Swift 下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)沿用 PICS 选择、许可、分支、密钥及共享仓库归属。先为所选仓库建立计划。清单来自核对仓库和 GID 的 HTTPS 响应，或密钥、仓库、GID 和载荷绑定的 HMAC 缓存。缓存来源可能是旧版 HTTPS，不证明当前在线可用。未实现独立的 Valve 签名验证。检查连续布局、密文长度、解密解压、明文长度、提供的 Adler-32 和分块 SHA-1。发布前回读暂存文件，核对大小、块和提供的文件 SHA-1。按后挂载仓库覆盖同路径，记录 DLC 与共享所有者。更新和修复将旧文件复制到同卷暂存区，续传重新校验，全部通过后再替换并最后写入主记录。写入或记录失败时尝试回滚，工坊仓库也在记录成功后才清理当次进度。暂存需要额外空间及读写时间，外置盘尤其明显。多文件替换无法保证突然断电或拔盘时整体原子性。已过期的授权需要重新继续以申请新授权。同一下载器重入暂停。
- **B4** [SteamPipeServer 和 MainlandPool](../app/Madeira/SwiftSteam/Content/SteamPipeServer.swift)保留 CM 优先、Web 同区对照及否决条件，CM 空或失败才采用 Web。按应用、仓库、清单或分块筛选。加权轮转结合 weighted_load（缺失时用 load）、NumEntries、优先级与失败次数，限制权重幅度。每次最多遍历三个不同主机，换主机前等待 150 或 300 毫秒。网络和校验错误触发 2 至 32 秒退避，权限拒绝按仓库和用途隔离，文件错误不重试网络。最多 8 路并行，按实际主机统计已校验并成功写入暂存区的响应体字节，排除清单、准备、复用及失败尝试。写入统计不能证明整款游戏已交付，最终以安装记录和任务结果为准。
- **B6** [设置](../app/Madeira/Onboarding.swift)和[传输限制](../app/Madeira/SwiftSteam/Content/SteamRegionalCDN.swift)适用于原生 Steam 游戏、更新、DLC、共享运行库、[工坊](../app/Madeira/SteamWorkshop.swift)仓库和直链。严格模式仅接受地区表中标为大陆的有效地区、Steam 目录匹配及三个精确主机 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com`。服务器 CellID 缺失可保留，明确冲突拒绝。检查 host/vhost、协议、端口和目录限制。拒绝代理条目、系统代理策略、重定向、LAN 和境外兜底。直链无相应目录证明，发请求前暂停。HTTPS 走正常 CM 授权，HTTP 仅允许明确免令牌的免费公开加密块，仍暴露域名、仓库、哈希、大小、时序。未扩展 ATS。登录、CM、Web 目录等控制服务不受地区限制。域名、地区和网络指标不能独立确认 DNS 路由、透明代理、VPN 或物理机房。Windows Steam 自身的流量不由此设置管理。

## 离线实测

- [测试驱动](../tests/host/check-steam-library.py)及[夹具](../tests/host/fixtures/SteamCDNCheck.swift)用脚本 CM、内存网络、URLProtocol 和回环运行生产安装代码。临时配置与用户目录隔离。[完整游戏库日志](../dist/native-build146/steam-library-full.log)的 10 个 AddressSanitizer 阶段通过。严格冷安装两仓三文件共 26 块，峰值 8，暂停一块后再取 25 块。更新增加仓库只取 2 块，修复用绑定缓存和明确免令牌 HTTP 取 1 块。合成权重 10 比 1 分得 100 和 10 次。另测切换节点、坏缓存、错误内容、权限、重定向、共享运行库、DLC、工坊记录失败回滚、取消、切号、重入、本地写失败零计数和安装记录失败回滚。
- 模拟 123 境外候选、126 上海三台 HTTP（八仓分别启动共 24 次要求令牌）、127 双目录三台 HTTP 且 731 命中缓存。严格模式合成请求边界计数禁止来源 0、LAN 0，工坊直链 0。单个任务遇到首个必需仓库不可用即停。另保留 145 单块验证和普通模式对照。[会话](../dist/native-build146/steam-session-jobs.log)覆盖 CM 超时、取消和晚到响应。[上游](../dist/native-build146/steam-reference.log)、[144](../dist/native-build146/steam-baseline144.log)与本版 20 行许可对照一致，144 与本版 4 行授权对照一致。
- [批量回归](../dist/native-build146/host-results.log) 37/38，加[脱敏](../dist/native-build146/log-redaction.log)与完整游戏库共 **39/40**。[旧 Dock 失败](../dist/native-build146/dock-start-program.log)仍是 Game details › Steam 的选项保存、页面回填两项，与 145 逐字节相同，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。本次未修此项。

## 打包和复核

[原生构建](../dist/native-build146/native146.py)在临时副本校验本地 FreeType，重建 wineserver、ntdll、win32u 和 DXMT winemetal_unix。[打包脚本](../dist/native-build146/package146.py)核对 145 基包和主程序，复用其余资源。Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 -O，关闭 debug dylib。[158 份 Swift 类型检查](../dist/native-build146/typecheck.log)、工程与三个 plist 的 plutil、git diff --check、[Xcode 构建](../dist/native-build146/xcodebuild.log)及[链接映射](../dist/native-build146/link-map.txt)通过。保留既有并发、界面方向、部分 DXMT 对象 iOS 18 高于链接目标 17、扩展短版本 1.0 与主应用 0.2.0 不同等警告。

[验包](../dist/native-build146/package.log)和[独立复核](../dist/native-build146/recheck.log)核对三个组件的版本、UUID、解包 codesign --verify --deep --strict、主应用三个精确 ATS 例外、扩展无例外、186 个地区、Win64 资源及功能符号。两层 CRC 通过，ZIP 只含 Madeira.ipa，与独立 IPA 逐字节相同。

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build146.ipa](../dist/native-build146/mdeck-NewUI-FSR-Build146.ipa) | 227,119,783 | `5fd4e98e89948b3985c34183430fb6bcbd56f15a602657ff63588e81bc7812c0` |
| [mdeck-NewUI-FSR-Build146.zip](../dist/native-build146/mdeck-NewUI-FSR-Build146.zip) | 224,636,831 | `4f194d935f7e96e4d9ddb4038d26d177730a522f4bf72726fda2f80b2bb47df0` |
| [verification.json](../dist/native-build146/verification.json) | 22,849 | `1366ffe3d3e5d54a9ec951d685628dec99cbe902269a2851d4f7f1048de8fc18` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 146 | `F3DA29BF-5EE3-338B-A7D2-1C0B1D157AE4` | 17.0 |
| MadeiraJITHelper | 146 | `4B5CB0E6-D2C4-3D0F-BFE0-0E3BA2C073FF` | 26.0 |
| MadeiraMemoryHost | 146 | `4EFAEF1B-2F84-3E35-8064-9BAAAB8FDDD7` | 17.0 |

2026 年 12 月 12 日，分支 `codex/droiddeck-ui` 的 HEAD 保持 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。修改前已保存并解包核对 `.git/mdeck-build146/snapshot145.tar.gz`，SHA-256 为 `8086f160ad605fc10b1c264127f008fc44a3bc50bdccaefb12fccb091d2b6b89`。38 份修改文件和 15 份未跟踪文件的内容和权限均匹配。同目录 HEAD145、submodules145、status145.z 记录基线及删除项。在独立 HEAD 副本解压并按删除记录移除 app/Madeira/SwiftSteam/Content/SteamCDN.swift 即可还原 145。未修改历史包、子模块或用户设置，未提交、推送或发布。
