# mdeck Build 137 交付报告

2026 年 12 月 12 日，原工作区 `codex/droiddeck-ui`，基线 `5acd4114` 加保留的 Build 135 和 136 工作区改动。没有切分支、提交、推送、发布或安装到设备。旧包、未跟踪文档、用户数据和四个子模块均保留。

**新增入口为「诊断 → 测试 Steam 下载连通性」。** 也可在「设置 → 高级 → 诊断」找到。它显示当前地区、官方目录返回的协议统计、备用线路、节点响应状态和耗时，支持取消。无需登录，不拉游戏清单或分块。实际下载时另有持续速度和回退日志。

## 安装包与验证

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build137.ipa](../dist/native-build137/mdeck-NewUI-FSR-Build137.ipa) | 226,968,089 | `a285e69ca11ab84b6dbc2219b3e4e74e14bb41fff1cc1d83c6b49556666cf66b` |
| [mdeck-NewUI-FSR-Build137.zip](../dist/native-build137/mdeck-NewUI-FSR-Build137.zip) | 224,489,211 | `882975d1d3862ed5cbd3c5ae6e0053c51d894b647b7b2588ad67b75b6651f0a0` |
| [verification.json](../dist/native-build137/verification.json) | 12,838 | `b2427a3a0c4a9d2b42b566a8315492d864483390569d320fd4befc8b473ffedb` |

| 组件 | Build | arm64 UUID | 最低系统 |
|---|---:|---|---|
| Madeira | 137 | `647BBECC-A47F-3544-85B8-B8D5AB1064FB` | 17.0 |
| MadeiraJITHelper | 137 | `FBA1D66C-F49E-344E-9D21-B13F8D71352B` | 26.0 |
| MadeiraMemoryHost | 137 | `9D2833C1-829E-3508-AE9F-1D99C570FB50` | 17.0 |

[打包脚本](../dist/native-build137/package137.py)复核 136 基包的 SHA-256、CRC、签名、三个构建号和主程序摘要，保留其余资源。用 Xcode-beta、iPhoneOS 27 SDK、Debug 加 `-O`、关闭 debug dylib，独立 DerivedData 构建主程序和两个扩展，更新中文资源、地区表、Win64 包索引、CEF 规则和主程序的网络策略。产物中复核了控制栏、显示回调、连通性测试、分块会话和选点符号，检查配置、原生客户端 18 组固定包名及哈希、窗口标题、CEF、VRR、插帧和 GPU 计时等标记。完整 Steam 客户端及其 ZIP 未随包分发。

[原生构建脚本](../dist/native-build137/native137.py)在临时副本应用补丁，复用 136 配方相同哈希的 FreeType 2.13.3 归档，重编 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix，核对合并库中的对象字节。四个归档与仓库旧库不同。[链接映射](../dist/native-build137/link-map.txt)确认使用新树里的四个库。初次检查遇到 macOS 的 `/tmp` 与 `/private/tmp` 别名，改为比对解析后的所有归档路径，使用另一全新 DerivedData 重建并通过。Xcode 仍报告部分 DXMT 对象目标 iOS 18 高于主程序链接目标 17，另有原有 Swift 并发等警告。

解包后逐项校验三份 Info.plist、二进制哈希和 UUID。UUID 全部与最终 Xcode 产物一致。三个包均通过 `codesign --verify --deep --strict`，签名为 `Signature=adhoc`，没有嵌入设备描述文件。**本地签名仅供完整性检查，装机需合适的重签和 JIT、内存等权限。** IPA 和 ZIP 的 CRC 均通过，ZIP 仅含 `Madeira.ipa`，与独立 IPA 的 SHA-256 及逐字节比较均一致。[验证记录](../dist/native-build137/verification.json)包含源文件、原生库、资源、Info.plist 和可执行文件哈希。

## 首装后找不到右上角菜单

用户在 136 上确认，Win64 首装能进 Steam 主界面，菜单第一次消失，第二次正常。日志 113 没有那次会话，无法据此断定设备上的唯一原因。代码检查确认了一种时序问题，手动查看原先只切换阶段，0.45 秒的揭屏动画可能早于 0.5 秒的下一次轮询结束，遗留启动状态。

- [DeckStartup.swift](../app/Madeira/DeckStartup.swift) 和 [Library.swift](../app/Madeira/Library.swift) 让自动、超时后手动和失败后手动显示都先核对当前请求、会话和条目，立即清除匹配的准备、JIT、启动、慢启动、启动日志和 Starting 提示，再淡出。每次动画独立标识，失败和旧回调不能结束下一次揭屏。目标窗口消失后重新计算连续等待时间。保留登录、Steam Guard、错误提示和主窗口识别，自动路径继续过滤更新、小进度窗和错误归属的窗口。手动查看是用户确认后查看原始会话，仍可能看到更新窗。
- [ContentView.swift](../app/Madeira/ContentView.swift) 和 [SteamClient.swift](../app/Madeira/SteamClient.swift) 将进度、JIT 完成和启动请求关联。长下载时绑定实际内容窗口，进入游戏后跟随 Metal 宿主。场景变更时撤掉旧窗口，旋转、大小变化、JIT 设置页关闭、前台激活和运行中复核窗口。控件窗口高于游戏及摇杆，不能取得键盘焦点。JIT 设置时放行触控，正常会话中仅菜单、性能浮窗和已启用的控制区域接收对应点按。
- 菜单按实际控件大小和安全区限界，使用实测位置更新命中区域，旧视图退出不能清掉新按钮。首次全亮 15 秒，此后亮度 60%，交互或前台恢复后重新亮起 8 秒。每次进程最多 24 条 `[session-hud]` 记录，仅含事件及可见、启动、命中、遮盖、JIT 状态，不记录窗口标题、账号或坐标。
- 保留 Win32 默认、Win64 原生准备和一次 Wine 会话限制。未在 iPad 上实际启动或登录 Steam，无法以主机测试断言首次画面已实机恢复。

## 下载线路和安全边界

`madeira-log 113.txt` 第 31–51 行显示，App 730 和共享内容所有者 228980 在上海 47 和默认 0 都得到 `offered=3 usable=0 httpOnly=3 invalidHost=0`。实际回退到 HTTPS Akamai，清单墙钟约 37.34 秒，首块仅 64 字节。官方客户端的 `content_log 2.txt` 第 977–1044 行记录了三个国内主机和 HTTP 80 的清单响应及分块活动。未复用任何用户下载请求、账号或凭据。113 没有原始目录字段值，模拟用标准 `unavailable` 重建这种计数。官方客户端的成功记录无法证明匿名请求一定可用。

| 入口或条件 | Build 137 行为 |
|---|---|
| 下载地区 | 保留自动和手选，186 个地区、23 个 Steam China 标记。CM 自动值未知时为 0。目录按实际内容所有者分别过滤。 |
| 正常 HTTPS | 优先所选区的 HTTPS，缺省协议只尝试 HTTPS。明确 `unavailable` 与无效协议分开统计。代理、限制应用、镜像名不合规等不能成为公开 HTTP 路径。 |
| HTTPS 重选 | 首选区没有合格节点时改查不同的自动区，或默认 0。仅 HTTP 情况再从 33、32、35 中选首个未查的地区取 HTTPS 候选，总共最多三次目录查询。仅在允许时保留 HTTPS Akamai，日志标明 `fallback=directory` 或 `fallback=akamai`，均不算国内 HTTP 直连。 |
| 国内节点兼容下载 | 「设置 → Steam → 下载」默认开启。关闭后只用 HTTPS 下载 CDN 内容，局域网独立设置不变。统一配置 `madeira.cfg` 的 `[ui]` 下写 `madeira.steam.regionalPublicChunks = false`，再开启时移除此项。手选上海用 `madeira.steam.cellID = 47`，分块并发 `madeira.steam.concurrentChunks` 为 1–8，默认 8。下次下载或续传生效。 |
| 连通性测试 | 手动触发，按 730 过滤目录，最多三个 HTTPS 候选加备用，对根路径发 HEAD，不跟随跳转。区分访问受限、根路径不支持、连接失败和响应。仅 HTTP 节点只列候选，实际资格在下载时核验。 |
| 136 覆盖升级 | 沿用现有升级流程，先备份配置再重置默认，包括地区、兼容开关和架构。若此前手选了 64 位或上海，升级后须重新选择。 |

[SteamCDN.swift](../app/Madeira/SwiftSteam/Content/SteamCDN.swift)、[DepotDownloader.swift](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift) 和 [DepotManifest.swift](../app/Madeira/SwiftSteam/Content/DepotManifest.swift) 将兼容传输限于下列条件。

1. 仅采信官方 HTTPS 目录中类型 CDN、无代理、应用匹配、主机与虚拟主机一致或虚拟主机为空的精确域名 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com`。从最终 IPA 读取的 ATS 仅主程序为这三项启用 `NSExceptionAllowsInsecureHTTPLoads`，不含子域和全局放行，扩展无例外。未修改 TLS 信任规则。ATS 是静态的，运行时开关控制请求。
2. 仅限 Steam 产品信息标为免费游戏的公开分支，排除工坊、DLC、跨应用共享和含用户定制可执行文件的仓库。保留账号、许可、Depot Key 和清单请求码流程。登录和授权仍走安全连接，清单只走 HTTPS。要求清单格式、仓库和 GID 匹配，缓存用密钥 HMAC-SHA256 校验。旧缓存无校验标签时只用 HTTPS，标签有误则重新获取。这里依赖 TLS、Steam 会话和产品清单身份，未新增独立 Valve 数字签名验证。
3. 每个候选都必须获得相应账号、应用、仓库、主机的 CM 成功答复，并明确给出空令牌且无有效期。需要令牌、超时、拒绝、字段缺失或含糊均排除。首个分块优先 HTTPS。兼容请求只构造默认 80 端口的分块 GET，无查询、Cookie、令牌、凭据或重定向，专用临时会话拒绝认证挑战。网络可以看到目标域名、仓库、分块哈希、长度及时间。
4. 只接收原地址 200 的无附加编码、无分段响应，要求内容长度与清单一致，限制密文 2 MiB、原文 1 MiB，校验 AES、解压尺寸、Adler-32 和 SHA-1 后才写入文件及续传记录。错误会停用相应仓库的该 HTTP 节点并尝试 HTTPS。分块最多五次候选尝试，保留 HTTPS 授权拒绝后的限频刷新。若国内节点实际要求私密授权，**该节点不能走兼容直连**。
5. 官方目录与仓库密钥准备重叠，清单并发默认上限 4 并服从更低的分块设置，串行解析并保持安装顺序。用经过验证且写入成功的数据选择节点，失败降级，吞吐相近时偏好 HTTPS。小于 1 KiB 的分块不参与速度排名。传输过程中每隔至少 10 秒随成功写入汇总一次实际协议、主机累计有效字节及窗口速率，结束、失败或暂停时再汇总。样本不足 256 KiB 或总时长不足 1 秒显示 `warming`。分块的有效字节按已校验密文大小统计，续传跳过和局域网字节不计为 CDN 下载量。无成功写入时不产生周期汇总。

## 回归与证据

43 个不同的主机脚本中 42 个通过。唯一失败为 [dock-start-program.log](../dist/native-build137/dock-start-program.log) 的旧 Steam starts 选择器和 dockProgram 回填两项，逐字节等同 136，均为 `7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`。没有删掉断言。未运行全部历史脚本。

- [启动状态](../dist/native-build137/deck-startup.log)、[窗口与触控](../dist/native-build137/session-hud.log)、[JIT](../dist/native-build137/app-entry-jit.log)、jit-method、steam-loading-artwork 检查长下载、取消、失败重试、过期回调、登录及错误、更新遮盖、前后台、旋转和手动揭屏。窗口测试编译生产逻辑配合模拟 UIKit。另有[启动视图和 C 桥接检查](../dist/native-build137/startup-ios.log)以及[全应用 Swift 5、arm64 iOS 17 类型检查](../dist/native-build137/typecheck.log)。工程及 Info.plist 的 plutil、git diff --check 均通过。
- [Steam 库和传输](../dist/native-build137/steam-library.log)的 9 个 AddressSanitizer 阶段通过。隔离 CM、目录、HTTPS 响应和 URLProtocol 代替外网，实际执行生产 HTTP 会话委托、解密、解压、校验、写盘和续传。覆盖 47 → 0 → 33、HTTP 成功、403、302、404、503、短包、超长、附加编码、错误响应 URL、密文损坏、缓存损坏、错误 GID、非空令牌、空白答复、拒绝授权、关闭选项、付费内容、测试分支、账号及内容所有者隔离。确认请求与日志无敏感信息。模拟快节点 23/24，模拟 21 秒产生两次汇总。**未验证真实国内节点能否匿名分发 CS2，未测真实游戏下载提速。**
- [实际连通性样本](../dist/native-build137/diagnostic-https.log)由 Mac 编译运行同一 Swift 诊断逻辑，使用隔离的上海配置和公开目录。此次 47 返回 20 个 HTTPS 候选，目录 959 毫秒，三台 HKG 节点根路径分别 285、642、235 毫秒，备用 Akamai 320 毫秒，均为 200。网络和时间不同会得到不同结果，未访问用户的游戏请求地址。
- [Win64 原生准备](../dist/native-build137/steam-client64-https.log)在 Mac 临时目录通过公开 HTTPS 安装 18 个固定官方包，核对 6,630 个文件、WebHelper、CEF 和 x64，约 52.2 秒。未执行下载的 Windows 程序。另通过 bundled-steam 和 steam- 前缀的 autoinstall、catalog、cef-guard、cef-patch、cef-pools、client-routing、client32、client64、cm-transport、games、lan-peer、owned-dlc、performance-slider、preparation、regions、session-jobs、signin-native、signin-sync、surface-stats、workshop。
- 其余通过 cfg-early-docs、cfg-game、config-catalog、dock-start-screen、framegen、frontend、fsr1、game-setup-share、ini-editor、log-analyzer、metallayer-abi、perf-hud、runtime-settings、[unified-settings](../dist/native-build137/unified-settings.log)、[vrr](../dist/native-build137/vrr.log)。配置测试包括 `135/136` 升 `135/137` 的备份、重置、异常中断及保留库、控件和存档。Metal 测试使用本机 M2。

## iPad 复测建议

1. 备份容器和配置，用适合设备的权限重签。新容器选择 64 位 Steam，在长下载中旋转、回桌面再返回，完成 JIT。检查更新窗仍受遮盖，登录、Guard 或主界面出现时能直接点右上角菜单，关闭后登录、扫码、键盘和游戏区域触控正常。拖动按钮到边缘并旋转，再进入前台，确认仍可点。
2. 慢启动到 120 秒后手动查看，在可复现的启动错误页手动查看或关闭。确认旧动效不能吞掉错误页或下一次启动。退出并冷启动再测复进。按单 Wine 会话限制完整重开应用，分别检查 32 位、64 位、Steam 游戏和 VRR。
3. 升级副本确认配置备份和默认重置。进入「诊断 → 测试 Steam 下载连通性」，对自动、上海 47 分别测试。记录 HTTPS 候选、仅 HTTP 数、备用地区、状态及耗时，测试取消和离开页面。根路径 200 仅能说明连通，403 仅说明该请求受限。
4. 在用户自己的授权环境中下载已拥有的游戏。为方便比较，先关闭局域网下载，保持并发和网络相同，切换兼容开关后暂停续传。比较至少三个 10 秒窗口的 `window-bytes/s`，检查 `selected`、`protocol`、`stage=chunk`、`fallback` 和 `bytes-by-host`。只有指定域名实际出现已校验 HTTP 分块才算兼容直连。再开启局域网，检查工坊、续传和安装结果。若需反馈，仅保留脱敏的 `[session-hud]`、`[steam-loading]` 和 `[steam-cdn]` 状态行。
