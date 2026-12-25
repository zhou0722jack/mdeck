# Build 135：Steam 下载地区与 CDN 验证报告

> 下文记录打包授权前的第一轮实现。最终版本已将两个数字预设替换为 186 个可搜索地区，并已打包。请看[完整清单](BUILD135_STEAM_REGIONS_ZH_CN.md)和[最终交付报告](BUILD135_DELIVERY_ZH_CN.md)。

工作区 `codex/droiddeck-ui`，基线 `5acd4114` 加原有未提交的统一设置改造。保留了原有修改和未跟踪文件；没有改子模块、提交、推送、打包、签名、归档、生成 IPA/ZIP 文件或安装到设备。未使用用户账号，未访问在线下载服务。

## 证据与范围

- `content_log 2.txt` 第 977–1044 行：2026-12-12，App 730，CellID 47，PC Steam 目录返回三个节点，清单使用 HTTP 80。第 616、852 行还出现 CellID 64。CellID 是线路编号，不能据此认定城市，也不能据此推断节点支持 HTTPS。
- `madeira-log 111.txt`：同一游戏，目录 `offered=3 usable=0 skipped-other=3`，11 个清单无缓存，原日志 `manifests-ms=55000`、`total-ms=66358`。日志没写这三个主机，无法断言与 PC 的主机相同。旧代码优先取 vhost、再匹配有限后缀，部分无效地址和限制原因混在同一计数里，清单逐个等待。
- 本次验证的是客户端筛选、并发、切换和统计逻辑。没有验证国内实网速度、目录当前返回内容、TLS 握手、真实账号授权、iPad 控件交互和设备内存。没有用明文复刻 PC 的 HTTP 下载。

## 入口与配置

原生下载可用时，Deck 首页 **Steam 设置 → 默认首屏（显示）→ 下载 → 下载地区**、普通 **设置 → Steam 设置 → 下载**、库或目录 **Steam 账户与下载 → 下载地区** 共用同一个菜单。当前值直接显示为“自动”或“线路 N”。可选自动、线路 47、线路 64、自定义 CellID。预设即点即存，自定义校验后点“保存”；选自动删除覆盖。手改后重新打开或回前台刷新；**下一次下载或暂停后继续**读取快照，不改变正在运行的任务。

`Documents/madeira.cfg` 已有 `[ui]` 时在该段内编辑，示例：

```ini
[ui]
madeira.steam.cellID = 47
madeira.steam.concurrentChunks = 4
```

数值不加引号。CellID 只接受 1 至 4294967295 的十进制整数，不带前导零；无效或缺省跟随 Steam 登录分配。分块并发 1 至 8，默认 8；非法值回默认，调至 8 会删除覆盖。删除两行恢复默认。未引入额外配置文件或偏好源。

## 本次修改

| 文件 | 内容 |
| --- | --- |
| `app/Madeira.xcodeproj/project.pbxproj` | 仅新增 SteamCDN.swift 编译引用，原有版本 135 保留。 |
| `app/Madeira/SwiftSteam/Content/SteamCDN.swift` | 统一设置、目录筛选与重查、禁止重定向策略。 |
| `app/Madeira/SwiftSteam/Content/DepotDownloader.swift` | 游戏和工坊下载流程、并发清单、缓存串行解析、鉴权、选点、校验、统计。 |
| `app/Madeira/SwiftSteam/Content/DepotManifest.swift` | 拒绝不足 8 字节的非 protobuf 短头，避免切片越界。 |
| `app/Madeira/Onboarding.swift`、`app/Madeira/SettingsPages.swift`、`app/Madeira/Library.swift` | 共用地区菜单与并发步进器，覆盖账户页、普通设置及 Deck 直接打开的全局设置。 |
| `tests/host/check-steam-library.py`、`tests/host/fixtures/SteamCDNCheck.swift` | 真实生产下载链路搭配隔离配置、模拟 CM、内存 HTTPS 响应和回环服务器。 |
| `tests/host/check-steam-lan-peer.py`、`tests/host/check-steam-session-jobs.py`、`tests/host/check-steam-workshop.py` | 补齐独立编译需要的本地化或统一配置依赖。 |
| `docs/BUILD135_STEAM_CDN_ZH_CN.md` | 本报告。 |

目录按实际内容所有者过滤，至多两次 Web API 查询。手动线路若无合格节点，改查不同的自动线路；自动线路无合格节点，改查不同的默认值 0。除原有国际后缀外，仅接受目录给出的三个精确域名 `st.dl.eccdnx.com`、`xz.pphimalayanrt.com`、`dl.steam.clngaa.com`。按有效 vhost、host 顺序选择同一 DNS/TLS/授权主机，不使用目录 IP。拒绝畸形域名、代理、其他 App 限制、明确不支持 HTTPS 或未知 HTTPS 模式；缺省能力仅尝试 HTTPS。没有改 ATS、证书信任或登录策略。禁止所有跳转，不把授权或请求码带到别的地址。

通常最多四个目录节点加一个 HTTPS Akamai 备用；若目录明确禁止该备用则不强行加入。分块最多五轮请求尝试，先遍历再重复，另允许一次拒绝后的刷新重发，同一仓库同一主机一分钟内限制刷新。清单保留 401/403 刷新授权和一轮新请求码。授权按账号、内容 App、仓库和源站隔离。按通过解析或解密、长度、校验和、SHA-1 检查的真实工作记录耗时和吞吐，失败降级，定期轮换，无探测下载。

密钥与许可判断保留顺序，独立清单最多 `min(并发, 2)` 路，解析和缓存替换串行，计划按输入顺序合并，重复仓库只处理一次。可选共享运行库仍按原顺序安装到所有者目录。局域网仍优先，分块工作并发统一受配置约束，原先 LAN 路径最多 16 路，现最多 8 路，以免掉线后同时转成 16 个 CDN 请求；局域网峰值吞吐可能受影响。

## 回归结果

使用 `DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer`，在仓库根运行 `python3 tests/host/<脚本>`。下列最终检查全部通过：

- `check-steam-library.py`：AddressSanitizer 下 9 个阶段通过。三台模拟国内主机分别完成清单和分块，实际目录请求包含所选 47、64、123 或 CM 默认值。验证国际及混合节点、仅 HTTP、相似域、代理、App 限制、备用被禁、全部主节点故障和全失败、跨端口 302 拒绝、账号/所有者/仓库/主机隔离、令牌和请求码刷新、日志脱敏、手改同步和默认恢复。入口为源码路由断言，非 UI 自动点击。
- 五个仓库加一个重复项，首个清单故意延迟，实测同时最多 2 个，第二个先完成，最终重叠文件取第五个。单路下载 24 个相同大小的有效分块，模拟响应延迟 60 和 3 毫秒，快节点获得 23/24 次请求，总计 24 次。清单取消后无后续分块，分块暂停后实际字节正确，恢复只补缺失块；缓存修复零新增字节。中断、更新、卸载、许可拒绝和全拒绝按预期处理。
- `check-steam-owned-dlc.py`、`check-steam-lan-peer.py`、`check-steam-session-jobs.py`、`check-steam-cm-transport.py`、`check-steam-workshop.py`、`check-steam-performance-slider.py` 通过。
- `check-unified-settings.py`、`check-cfg-early-docs.py`、`check-cfg-game.py`、`check-runtime-settings.py` 通过。统一设置夹具中模拟写失败的两条报错属于预期。
- `xcrun --sdk iphoneos swiftc -typecheck -swift-version 5 -target arm64-apple-ios17.0 -import-objc-header app/Madeira/Madeira-Bridging-Header.h app/Madeira/**/*.swift`（zsh，iPhoneOS 27 SDK）通过，其他模块仍有现存并发、未修改变量等警告；`plutil -lint app/Madeira.xcodeproj/project.pbxproj`、`git diff --check` 通过。未做全量链接。

初次失败来源：系统 Python 缺少 `compression.zstd`，系统 OpenSSL 夹具阻塞，部分原有独立编译夹具漏掉 `Localization.swift` 和 `MadeiraConfig.swift`。补入本地依赖，用 CommonCrypto 和合法 Zstandard 原始块生成模拟内容。新并发使原拒绝用例的首个失败仓库不确定，故将该用例设为单路，另以乱序多路夹具覆盖并发。中途一次类型检查因同期改文件中断，最终已完整重跑。未运行无关历史全套测试。

## iPad 对照步骤（待执行）

1. 使用后续获准提供的构建，确认同一 Wi-Fi、同一账号、游戏版本、语言和 DLC；关闭局域网下载，避免 PC 缓存干扰。先保留设置与存档备份。
2. 从 Steam 设置选择自动、并发 8，启动已拥有的 App 730 下载。记录 `[steam-cdn]` 的 `source`、`cell`、过滤计数、`selected`、`protocol`、`fallback`，以及 `manifests` 的 `wall-ms`、`cached`。并发后的 `fetch-sum-ms` 是累加时间，不能当作墙钟时间。
3. 下载稳定后用相同长度的时间窗口（例如 60 秒）暂停。记录 `status=paused`、`received-bytes`、`verified-bytes/s`、失败数与 `chunks-by-host`。前者统计完整返回的分块响应体，含失败返回，不含包头、取消时未交付的半包、局域网、缓存和复用；后者只计本轮校验成功的 CDN 分块。清单成功体积另记。
4. 依次改线路 47、64，暂停后继续，检查目录请求和最终实际选点，交替重复至少三轮。尽量比较同一仓库，缓存命中不能直接与冷清单对比。再固定线路比较并发 4 与 8；留意设备温度、内存和前后台切换。若仅有 HTTP 或 TLS 失败，记录备用路径，不把备用速度归给国内节点。
5. 切回自动、并发 8，确认其他入口同步、下次下载使用 CM 分配值。另开局域网下载复测 PC 掉线接续，并检查工坊、共享运行库和断点续传。不要分享含完整请求地址、授权或账号信息的原始日志。
