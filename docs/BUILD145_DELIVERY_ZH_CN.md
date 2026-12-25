# mdeck Build 145 · Steam 双目录和大陆内容验证

**145 提供可暂停的验证流程。普通下载仍可能访问境外内容。** 只想测试大陆内容时，请先按下面步骤开验证，测试结束后让任务保持暂停。全局强制大陆、全部仓库调度和整款游戏的大陆安装尚未实现。本次没有使用真实账号、向 Steam 发送真实授权请求、下载游戏、安装到设备或测量 iPad 速度。

## 真机操作

1. 本地 ad hoc 包没有 embedded.mobileprovision。先备份容器，按原应用标识、签名身份、容器、JIT 和内存权限重签。检查原有游戏和设置。暂停已在运行的普通任务，避免其他任务干扰。
2. 设置 › Steam › 下载，选上海 47 或其他大陆地区，打开「优先使用 Steam 国内节点」和**「仅验证中国大陆内容节点」**。新开关默认关闭，保存在同一份配置的 `[ui]` 下，键名为 `madeira.steam.mainlandProbe`。自动模式跟随登录分配的 CellID。修改只在下一次开始任务时生效。
3. 在 mdeck 原生游戏库，对已拥有的免费游戏公开分支点安装、更新或继续。验证取首个满足条件且获密钥的仓库，尝试获取在线清单，选一个有效分块校验并临时写入回读。结果在 Steam 提示中显示，任务暂停，已有进度保留。开关持续生效，继续会再次验证。关闭验证再继续会走普通下载。
4. 常规日志按 `[steam-cdn] app=… task=… kind=game` 分组。只分享需要的诊断行，避免上传完整日志或 TRACE。目录候选、授权、缓存、实际传输和文件写入是五件不同的事。

| 日志 | 含义 |
|---|---|
| `directory login-cell`、`manual-cell`、`effective-cell` | 登录分配、手动选择、两边实际查询的地区。登录和 CM 属于控制服务，Web API 也只查询目录。均不能证明内容机房位置 |
| `directory source=cm`、`directory source=web`、`directory compare` | 结果、耗时、两份列表数量和重合主机数。Web 的每次尝试看 `directory attempt`。CM 的 EResult 有 missing、显式值和 unavailable 之分 |
| `candidate`、`server-cell`、`source-id`、`reason` | 目录声明及采用或排除原因。missing 表示未提供。端口 port 是显式值，default-port 按 HTTPS 能力推断。vhost 只记录与 host 的关系。被拒绝的陌生域名、模板、自由文本不输出 |
| `regional-auth` | 每个仓库、候选的原免令牌判定。即使 eresult=1，token=present 仍不能走该免令牌分块路径。HTTPS 清单沿用单独的正常请求码及授权流程 |
| `mainland manifest` | fresh=verified 表示本次 HTTPS 清单已取回并核对仓库及 GID。no-https 或 failed 都没有证明在线清单可用。cache=hit 表示可用绑定缓存验证分块，bypassed 表示没有使用缓存 |
| `mainland chunk verified-written temporary=1` | 从日志所列主机取到一个分块，校验、临时写入和回读成功，临时文件随后清理。不会把它记入游戏进度。实际端点看 host、scheme、remote，代理或指标缺失时信息有限 |
| `mainland probe end` | sample-ok 为在线清单加一块通过，chunk-only 为只证明分块。no-route、no-public-depot、auth-blocked、no-trusted-chunk、chunk-failed、local-write 分别表示缺合规候选、无符合条件的仓库、授权不满足、无可信分块、传输或校验失败、临时写入或回读失败 |

日志 126 脱敏计数为上海 47，三个 HTTP-only 候选且 vhost 相同，24 条 EResult=1、token=present、approved=0。验证没有可用 HTTPS 候选时不会用 HTTP 发清单、请求码或令牌。无可信清单或未获明确免令牌授权时不取块。验证只抽一个仓库，因而不应期待再次出现全部 24 条。

## 实现和边界

- B1 通过 [SteamSession](../app/Madeira/SwiftSteam/Core/SteamSession.swift) 的登录会话发送 `ContentServerDirectory.GetServersForSteamPipe#1`。游戏[下载器](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)同一次设置快照并行查询 CM 和 Web，cell_id 相同，max_servers 为 20。CM 等待上限 6 秒，按 job 匹配，取消和超时移除等待项，晚到响应不会满足新请求。切号或取消终止。Web 沿用 144 同区最多三次、30 秒预算。等两份结果完成后决策，Web 超时仍可能拖慢启动。CM 有非空列表时 Web 仅对照并检查限制，CM 失败或空时才采用 Web。创意工坊仍用 Web。
- B2 [SteamPipeServer](../app/Madeira/SwiftSteam/Content/SteamPipeServer.swift) 统一读取 CM Protobuf 和 Web JSON。每条观察保留来源、host/vhost、HTTPS 能力、端口、类型、CellID、source_id、load、weighted_load、NumEntries、SteamChinaOnly、代理及模板、应用限制、优先级、绕过代理类型和组。CM 协议未提供显式端口。保留缺失与零、packed 和非 packed 应用 ID。按实际主机去重，显式代理、应用限制、专属客户端、未知类型、不支持端口等拒绝条件不能靠重复条目重新加入。负载和条目数没有用来扩增并发。
- B3 只试已有三个精确域名 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com`，同时检查有效地区表标记、主机关系、协议、限制和已提供的服务器 CellID。服务器 CellID 缺失时保留符合其他条件的候选，明确冲突时拒绝。SteamChinaOnly 为真仍排除。域名和地区只能筛选候选，DNS、运营商路由、代理与物理位置未独立验证，日志标记 location=unverified。验证没有 Akamai、其他域名、LAN 或重定向回退。分块仍须满足原免费标记、公开分支、仓库归属、密钥、清单身份、非自定义可执行文件和明确空令牌条件。只用可信清单中的哈希，检查密文长度、解密解压、明文长度、有值的 Adler-32 和 SHA-1。HTTP 仅传免令牌加密分块，域名、仓库、哈希、大小和时序仍可见。
- 关闭验证时，144 的普通 HTTPS 清单、普通分块、地区优先、LAN、Akamai 备用和进度机制仍在。创意工坊、Windows Steam 等不受验证开关约束。B4 至 B7 未包含。单块成功不保证其他仓库、整款游戏安装、速度或物理机房位置。实现独立使用 Swift，参照 [SteamKit 4.0.0-Beta.2](https://github.com/SteamRE/SteamKit/tree/082594a0d52fb8b3db112a5ed2e1587b85bab963) 的公开协议字段和 [DepotDownloader](https://github.com/SteamRE/DepotDownloader/tree/d4a47ed109ac9ecbaac6d225492254761f67bb76) 的目录设计。原生下载不调用 .NET、Wine 或 Windows Steam。

## 离线验证与构建

- [主机批量](../dist/native-build145/host-results.log) 37/38，加上[命令行脱敏](../dist/native-build145/log-redaction.log)与[完整游戏库](../dist/native-build145/steam-library-full.log)共 **39/40**。[Dock 旧失败](../dist/native-build145/dock-start-program.log)是 Game details › Steam 的选项保存、页面回填两条，日志与 144 逐字节一致，SHA-256 为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。
- [主机驱动](../tests/host/check-steam-library.py)和[夹具](../tests/host/fixtures/SteamCDNCheck.swift)通过脚本会话、内存网络和回环跑生产安装路径，10 个 AddressSanitizer 阶段。覆盖双目录成功、冲突、空、异常、同区恢复、限流、代理、重定向、切号、123 式境外候选、126 式三台 HTTP 非空令牌、冷启动、绑定缓存续传、合规清单和块、内容损坏、长度异常、脱敏和进度保护。异常块不会记为已写入。[会话](../dist/native-build145/steam-session-jobs.log)另测真实 job 超时、取消和两条晚到响应。[上游](../dist/native-build145/steam-reference.log)、[144](../dist/native-build145/steam-baseline144.log)及本版的 20 行许可对照一致，144 与本版 4 行授权对照一致。未验证真实 CM 响应字段、网络、真机提示或速度。
- [原生依赖](../dist/native-build145/native145.py)在临时目录用经校验的本地 FreeType 重建 wineserver、ntdll、win32u、DXMT winemetal_unix。[打包](../dist/native-build145/package145.py)核对 144 基包和主程序，复用其他资源，Xcode-beta、iPhoneOS 27、独立 DerivedData、Debug 加 -O、关闭 debug dylib。[158 份 Swift 类型检查](../dist/native-build145/typecheck.log)、工程和三个 Info.plist 的 plutil、git diff --check、[构建](../dist/native-build145/xcodebuild.log)和[链接映射](../dist/native-build145/link-map.txt)通过。保留并发、界面方向、部分 DXMT 对象目标 iOS 18 高于链接目标 17、扩展短版本差异等既有警告。
- [验包](../dist/native-build145/package.log)及[独立复核](../dist/native-build145/recheck.log)核对三个组件版本和 UUID、解包后 codesign --verify --deep --strict、仅主应用原三个精确域名 ATS 例外、186 个地区、Win64 资源、Swift 符号和日志标志。两层 CRC 均通过，ZIP 只含 Madeira.ipa，与独立文件逐字节一致。

## 交付文件

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build145.ipa](../dist/native-build145/mdeck-NewUI-FSR-Build145.ipa) | 227,010,488 | `cdf575ea80a42677093be71002a29499668d730a3fc3c3221e67ae191e3dae36` |
| [mdeck-NewUI-FSR-Build145.zip](../dist/native-build145/mdeck-NewUI-FSR-Build145.zip) | 224,527,254 | `9fb4c8225df06d7d37baffcf67f75f23404e9162cdb75fd2435d9e5d5b009b72` |
| [verification.json](../dist/native-build145/verification.json) | 22,582 | `de02d05a2138824498ee855dce952a185a8e7d618b1c223d2b1da2d3d0d876e8` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS |
|---|---:|---|---|
| Madeira | 145 | `5920E3C9-5688-3FCB-A6A1-EDC184CBDE59` | 17.0 |
| MadeiraJITHelper | 145 | `4B5CB0E6-D2C4-3D0F-BFE0-0E3BA2C073FF` | 26.0 |
| MadeiraMemoryHost | 145 | `4EFAEF1B-2F84-3E35-8064-9BAAAB8FDDD7` | 17.0 |

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，HEAD `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`。修改前已保存并解包核对 `.git/mdeck-build145/snapshot144.tar.gz`，SHA-256 为 `a26649541aecf1f332dfe2270add32bc0ddf47409612f149345ff9d2f903e8e5`。快照包含 37 份已修改和 13 份未跟踪文件，权限已核对。同目录 HEAD144、submodules144、status144.z 记录基线与删除项。在独立 HEAD 副本解压并按删除记录移除 app/Madeira/SwiftSteam/Content/SteamCDN.swift 即可还原。对照命令为 `MADEIRA_BUILD144=.git/mdeck-build145/baseline144 python3 tests/host/check-steam-library.py`。未修改历史包、用户日志或子模块，未提交、推送或发布。
