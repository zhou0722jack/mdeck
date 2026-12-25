# mdeck Build 148 · 大陆 HTTP-only CDN 完整授权支持（Manifest + 全仓库分块）

**日志 128 的上海 47 场景现在可直接在线获取清单并续传/冷装。** 当 Steam 目录仅返回中国大陆 HTTP-only 节点（`st.dl.eccdnx.com`、`dl.steam.clngaa.com`、`xz.pphimalayanrt.com`）且 CM 为它们返回非空短期 CDN Auth Token（`?expiration_time=...&token=...`、`?t=...&k=...`、`?auth_key=...`）时，Build 148 在保持账号凭据、Refresh Token 与 32 字节 Depot Key 全程仅走加密 CM 通道的前提下，允许严格大陆模式（`mainland`）与单块验证模式（`probe`）携带短期 CDN Auth Token 通过上述三个中国大陆 HTTP 节点获取清单与加密分块，并在本地完成 AES-256-CBC 解密、容器解压、Adler-32、分块及整文件 SHA-1 校验后再原子提交。关闭「允许大陆节点使用 HTTP 授权下载」即可一键回退为 Build 147 的仅允许 HTTPS 授权策略。普通模式（`ordinary`）保持原有行为不变。

## 与 Build 147 的行为对比

| 能力 | Build 147 | Build 148（默认开启 `mainlandAllowHTTPToken`） | Build 148（关闭开关回退） |
|---|---|---|---|
| 上海 47 HTTP-only + 非空 Token | 停在 `http-auth`（0 内容请求） | 放行三节点 HTTP+Token，优先 HTTPS，无 HTTPS 时走 HTTP | 与 Build 147 一致（停在 `http-auth`） |
| 无缓存冷装（仅 HTTP 节点） | 停在 `manifest` | 通过有界 `RegionalManifestTransport` 在线拉取、强校验并写入 HMAC 缓存 | 与 Build 147 一致（停在 `manifest`） |
| 付费游戏 / DLC / 分支 / Custom Exec / 共享运行库（`228988`/`228990`）/ 工坊仓库 | 仅免费公开主仓库可试免令牌 HTTP，其余仅 HTTPS | 所有经 CM 授权并下发 32 字节 Depot Key 的仓库均可走大陆 HTTP+Token；老式工坊直链仍停 `direct-file` | 与 Build 147 一致 |
| 60 GB 长下载 Token 续签 | 一次性 `refreshed` 集合，续签一次后永久不再刷新 | `MainlandGrants` 改为 30 秒冷却窗口限流；既防 403 死循环又支持数小时后再次续签；非零过期提前 60 秒主动续签 | 共享同一限流改进 |
| 三节点短暂 503 网络抖动 | 全部进退避后直接中断暂停 | `MainlandPool.nextAvailableDelay` + 有界等待预算（最多 3 轮、累计 ≤ 15 秒，并发失败不叠加指数退避）自动等待冷却恢复；成功后 `pool.succeeded` 衰减失败计数 | 共享同一恢复改进 |
| 单块验证模式（`probe`） | 上海 47 返回 `auth-blocked` | 用 1 个大陆 HTTP 清单 + 1 个大陆 HTTP 分块完成端到端冒烟验证（解密、SHA-1、临时写盘回读后暂停，不写安装记录） | 与 Build 147 一致（`auth-blocked`） |
| 清单完整性校验 | 4 魔数 + `depot_id`/`gid` + 布局校验；加密文件名失败时静默回退原始密文 | 严格解析 `ContentManifestMetadata`：`filenames_encrypted == true` 时每个非空文件名必须用 32 字节 `depotKey` 解密成功，失败即抛 `integrity`；核对正数 `cb_disk_original`、`cb_disk_compressed`（含共享块去重）与 `unique_chunks` | 同样生效 |
| HTTP/1.1 分块传输兼容 | 要求固定 `Content-Length == compressedSize` | 允许 `Transfer-Encoding: chunked`（`expectedContentLength == -1`），流式硬上限与完成字节数校验不变；超时调至 15s / 30s | 同样生效 |
| 代理/重定向错误区分 | 代理拦截与路径非法混入 `invalidMessage`（`integrity`） | 新增 `RegionalRouteError` 区分 `proxy` / `redirect` 与 `integrity`，302 继续报 `http-302` 且绝不向跳转目标转发 Token | 同样生效 |

## 逐文件改动摘要

- [SteamDownloadRegion.swift](../app/Madeira/SwiftSteam/Content/SteamDownloadRegion.swift)：在 `[ui]` 新增 `madeira.steam.mainlandAllowHTTPToken` 配置键（默认 `true`，完全兼容 Build 147 已有配置）及 `SteamRegionSetting.save(mainlandAllowHTTP:)`。
- [SteamRegionalCDN.swift](../app/Madeira/SwiftSteam/Content/SteamRegionalCDN.swift)：
  - 新增 `RegionalRouteError`（`.proxyBlocked` / `.redirectBlocked` / `.invalidURL`）与 `isValidQuery` / `isValidQueryFragment` / `checkDirect(_:)`，允许三白名单域名上的 `http://` 携带经安全校验的查询串（ASCII `33...126`，不含 `#`、`\`、多余 `?`、userinfo、fragment 或非标准端口），保留 `directOnly` 与系统代理拦截。
  - 新增 `ManifestMetadata` 与 `parseMetadata(_:depot:gid:)`，解析 4 魔数信封及 `ContentManifestMetadata` 的 `depot_id`、`gid_manifest`、`filenames_encrypted`、`cb_disk_original`、`cb_disk_compressed`、`unique_chunks`。
  - 升级 `RegionalChunkTransport`：支持附加校验后的 `query`，允许 `expectedContentLength == -1`（chunked），流式硬限接收字节并在完成时严格校验总长度；超时调整为请求 15s / 资源 30s。
  - 新增 `RegionalManifestTransport`：独立 `ephemeral` + `directOnly` 会话，禁 Cookie/凭据/重定向，超时 15s / 45s，响应体硬上限 64 MiB，校验 URL 一致性与 `statusCode == 200`。
- [DepotManifest.swift](../app/Madeira/SwiftSteam/Content/DepotManifest.swift)：`parse(..., strictFilenames: Bool = false)` 支持严格模式；当 `strictFilenames == true`（由 `filenames_encrypted == true` 驱动）时，任一非空文件名 base64/AES-256-CBC/UTF-8/控制字符校验失败立即抛出 `SteamError.decryptionFailed`（分类为 `integrity`），不再静默回退为原始密文。
- [SteamPipeServer.swift](../app/Madeira/SwiftSteam/Content/SteamPipeServer.swift)：`MainlandPool` 新增 `succeeded(_:)`（成功写入后衰减失败计数并清除冷却）与 `nextAvailableDelay(_:scope:)`（返回未永久拒绝节点的最早冷却等待时间）；`failed(_:scope:reason:)` 避免 8 路并发同时失败时重复叠加指数退避。
- [DepotDownloader.swift](../app/Madeira/SwiftSteam/Content/DepotDownloader.swift)：
  - `mainlandGrant`：统一 CM `getCDNAuthToken` 超时为 `10` 秒；允许大陆 HTTP 授权时不再因非空 Token 抛 `http-auth`；对非零 `expiration_time` 应用提前 60 秒安全余量（`min(rawExpiry, max(now + 10, rawExpiry - 60))`，已过期仍抛 `expired`）；校验并规范化 3 家节点真实 Token 格式。
  - `MainlandGrants`：将永久一次性 `refreshed` 改为 30 秒时间窗口 `lastRefreshed` 限流（支持注入时钟做确定性回归）。
  - `mainlandPlan`：优先尝试大陆 HTTPS 节点，若无 HTTPS 且开启 HTTP 授权则经 `RegionalManifestTransport` 在线拉取清单；支持 401/403 刷新 `grant + requestCode` 一次并故障切换；调用 `parseStrictManifest`（含严格加密文件名与元数据大小核对）后写入 HMAC 缓存；覆盖全部已授权仓库（付费/DLC/分支/Custom Exec/共享运行库 `228988`/`228990`）。
  - `mainlandChunk`：统一 HTTPS/HTTP 的 `grants.get` 与 401/403 刷新重试，优先 HTTPS 后回退 HTTP；对瞬态错误（`network`、`http-408/429/500/502/503/504`）在有界预算（最多 3 轮、累计 ≤ 15 秒，实时检查取消与切号）内等待冷却恢复；写入成功后调用 `pool.succeeded(origin)`。
  - `probeMainland` / `probeMainlandWithToken`：启用 HTTP 授权时支持 1 个大陆 HTTP 清单 + 1 个大陆 HTTP 分块端到端验证、解密、SHA-1、临时写盘回读后暂停，不写缓存与安装记录。
  - `installWorkshopItem`：严格模式检查 `!directory.regional.isEmpty` 并接入 `region.mainlandAllowHTTP`，老式工坊直链保持 `direct-file` 暂停。
  - `MainlandPause` / `classify` / `failureReason`：补齐 `proxy` / `redirect` 分类及简体中文提示，并将 `manifestFetchFailed` 归类为 `integrity`。
- [Onboarding.swift](../app/Madeira/Onboarding.swift)：在严格大陆与单块验证设置区增加「允许大陆节点使用 HTTP 授权下载」开关及准确清晰的简体中文安全边界说明。
- [docs/mdeck-runtime-defaults.md](../docs/mdeck-runtime-defaults.md)：补充 Build 148 `madeira.steam.mainlandAllowHTTPToken` 默认行为说明。
- [app/Madeira.xcodeproj/project.pbxproj](../app/Madeira.xcodeproj/project.pbxproj)：将全部三个组件（`Madeira`、`MadeiraJITHelper`、`MadeiraMemoryHost`）的 `CURRENT_PROJECT_VERSION` 递增为 `148`。
- [tests/host/fixtures/SteamCDNCheck.swift](../tests/host/fixtures/SteamCDNCheck.swift) & [tests/host/check-steam-library.py](../tests/host/check-steam-library.py)：扩展 `RegionalProtocol` 支持 HTTP 清单与分块及 3 种上海 47 真实 Token 格式，补齐 Build 148 全场景 ASan 离线回归。

## 离线全量回归结果

所有自动化测试均采用合成夹具、模拟 CM 会话、URLProtocol 与本地回环，未触碰公网 CDN 或真实账号凭据：

- [check-steam-library.py（AddressSanitizer 10 阶段完整回归）](../dist/native-build148/steam-library-full.log)：**PASS（0 失败）**。新增覆盖全部 8 类 Build 148 场景：
  1. 无缓存冷装：付费游戏 + 自定义分支 + Custom Executable（仓库 `7`）+ 含空目录/空文件/共享去重块的仓库 `900` + 24 块并发仓库 `6` + Owned DLC（`901`）+ 共享运行库（`228988` / `228990`）+ SteamPipe 工坊仓库（`902`），全部命中上海 47 三家真实 Token 格式（`?expiration_time=...&token=...`、`?t=...&k=...`、`?auth_key=...`），0 HTTPS/境外请求，写盘校验并提交 `appmanifest` 与 `depotcache`。
  2. 日志 128 场景回放：可信 HMAC 清单缓存命中 + 上海 3 个 HTTP-only 节点 + 非空 Token → 成功续传并落盘提交（不再停在 `http-auth`）。
  3. 跨 GID 更新（`731` → `7312`，仅拉取变更的 1 块）、暂停/取消重启续传（重验暂存文件并复用已下分块 `reusedBytes > 0`）、下载中途切换账号保护（`CancellationError`，不写记录）。
  4. HTTP Manifest 401 刷新 `grant + requestCode`、HTTP Chunk 403 并发共享刷新、`MainlandGrants` 30 秒冷却窗口确定性测试（窗口内熔断、30 秒后允许长下载二次续签）、持续 403 有界熔断。
  5. 单节点 503 故障切换、三节点同时短暂 503 抖动经退避冷却后自动恢复完成 24 块、`Transfer-Encoding: chunked`（`expectedContentLength == -1`）正常通过与 +1 字节超长流式截断拦截（`integrity`）。
  6. HTTP 302 重定向拦截（清单与分块均报 `http-302`，`evil-redirect.example` 收到 0 请求，Token 绝不转发）、篡改 HTTP 清单 / 损坏加密文件名（`filenames_encrypted=1`） / `cb_disk_original` 失配 / 损坏分块均被 `integrity` 拦截。
  7. 关闭 `madeira.steam.mainlandAllowHTTPToken` 后完整复现 Build 147 的冷装 `manifest` 暂停、缓存命中 `http-auth` 暂停及 `probe` 的 `auth-blocked`（0 HTTP 内容请求）。
  8. 单块验证模式（`probe`）HTTP+Token 端到端通过（1 HTTP 清单 + 1 HTTP 分块 + 解密/SHA-1/临时写盘回读 → `sample-ok`），不写安装记录与缓存，原进度保留。
  - 边界与零泄露断言：`forbidden=0`、`lan=0`，`loggedEvents` 中不含任何合成 Token（`SYNTH_ECC_TOK` / `SYNTH_CLN_TOK` / `SYNTH_PPH_TOK`）、`expiration_time=`、`auth_key=`、请求码（`989898`/`989899`/`424242`）、跳转域名或 `://`。
- [批量主机回归](../dist/native-build148/host-results.log)：**37/38**，加上 [check-log-redaction.py](../dist/native-build148/log-redaction.log)（PASS）和 `check-steam-library.py`（PASS）共 **39/40**，与 Build 147 完全一致。唯一非零退出为历史用例 [dock-start-program.log](../dist/native-build148/dock-start-program.log)，输出与 Build 146/147 逐字节相同（SHA-256：`7712cee309b0ddeb77fc01c5c60e1a9d0f6e06562d88299a44cd0bad9e3ef2c0`）。
- 许可与授权对照：[上游参考](../dist/native-build148/steam-reference.log)、Build 144 基线与本版 20 行许可对照一致，4 行授权对照一致。
- 静态与类型检查：[157 份 Swift 全量 iPhoneOS 类型检查](../dist/native-build148/typecheck.log) 0 错误（6 份改动文件 0 警告）、工程与三份 `Info.plist` `plutil -lint` 通过、`git diff --check` 清洁。

## 构建产物、三组件与严格验签

使用 Xcode-beta（iPhoneOS 27 SDK）、独立 DerivedData、Debug 加 `-O`、关闭 `ENABLE_DEBUG_DYLIB`，在临时副本中重建 4 份原生静态库（[native148.py](../dist/native-build148/native148.py)），再通过 [package148.py](../dist/native-build148/package148.py) 在 Build 147 基包上构建并打包，最后由 [recheck148.py](../dist/native-build148/recheck148.py) 独立解包复核全部版本、UUID、`codesign --verify --deep --strict`、ATS 精确例外（仅主应用 3 个精确大陆域名，扩展无例外）、186 个下载地区、Win64/中文资源、Build 148 符号/标记以及两层 ZIP/IPA CRC 与逐字节一致性，全部通过。

| 文件 | 字节数 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build148.ipa](../dist/native-build148/mdeck-NewUI-FSR-Build148.ipa) | 227,204,009 | `6f4991ff74c2e4f1958e9d5906a7008f981f80025731f948c6650d898376162e` |
| [mdeck-NewUI-FSR-Build148.zip](../dist/native-build148/mdeck-NewUI-FSR-Build148.zip) | 224,721,893 | `676154674856d29974fbb217cd8c2e838e0e2a8fa996c8554873916477657d48` |
| [verification.json](../dist/native-build148/verification.json) | 23,420 | `845c537fe94fb5bfe9c52cc69eabcf3edce7833b3502b33846b2316cf5863044` |

| 组件 | CFBundleVersion | arm64 UUID | 最低 iOS | 严格验签 |
|---|---:|---|---|---|
| Madeira | 148 | `74F119D7-C3CA-3DC8-9ED3-A5DEC22BAFE6` | 17.0 | `codesign --verify --deep --strict` PASS（ad hoc） |
| MadeiraJITHelper | 148 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 | `codesign --verify --deep --strict` PASS（ad hoc） |
| MadeiraMemoryHost | 148 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 | `codesign --verify --deep --strict` PASS（ad hoc） |

## 真机验收建议（M4 iPad Pro · 上海 CellID 47）

1. **安装前准备**：保留原 Bundle ID、容器、签名身份及 JIT/大内存权限重签覆盖安装（本地 ad hoc 包不含 `embedded.mobileprovision`）。
2. **检查设置页**：打开「设置 › Steam › 下载」，确认下载地区仍为「中国 - 上海 · 47」，模式为「仅使用中国大陆内容节点」，新增开关「允许大陆节点使用 HTTP 授权下载」默认开启且文案清晰。
3. **先用 `probe` 秒级冒烟**：
   - 将模式切换为「仅验证中国大陆内容节点」，对 CS2（AppID 730）或任意已购游戏点击安装/继续。
   - 预期数秒内暂停并提示「在线清单通过。一个分块已校验并临时写入回读」，且 `[steam-cdn]` 日志中可见 `mainland manifest`、`mainland chunk verified-written temporary=1`、`scheme=http`，且绝无任何 Token 或请求码明文。
4. **切回 `mainland` 实测续传与冷装**：
   - 将模式切回「仅使用中国大陆内容节点」，先验证已有 CS2 进度的续传（应直接命中 HMAC 清单缓存或在线拉取缺失仓库清单，包括共享运行库 `228988`/`228990`，不再停在 `http-auth` 或 `manifest`）。
   - 验证中途暂停/重启应用后续传能重验并复用已下分块；再找一款较小的付费游戏/DLC/工坊物品验证无缓存冷装与完整落盘。
5. **回退开关验证**：临时关闭「允许大陆节点使用 HTTP 授权下载」，确认上海 47 HTTP-only 下立即回退为 Build 147 行为（暂停并提示关闭开关导致的 `manifest`/`http-auth`，0 内容请求），验证后再重新打开。

## 已知边界与安全说明

- HTTP 传输仍会向本地网络/运营商暴露目标主机名、仓库 ID、清单 GID、分块哈希、短期 CDN Token、清单请求码与传输大小/时序；账号登录凭据、Refresh Token 与 32 字节 Depot 解密密钥绝不走 HTTP。
- 未新增 Valve 独立 RSA 清单签名验证；清单完整性依赖 CM 下发的 32 字节 `depotKey` 解密全部加密文件名、4 魔数信封、`depot_id`/`gid_manifest`、大小与布局校验，以及分块解密/Adler-32/SHA-1 与提交前整文件 SHA-1。
- 域名与地区筛选无法独立证明物理机房位置或对抗透明劫持；系统代理或私有 IP 解析仍会被 `RegionalRouteError.proxyBlocked` 拦截。
- 尚未安装到真机，未做公网三家上海 CDN 的长时（数小时）实测与速度压测。

## 基线快照与恢复

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，Git `HEAD` 保持 `c5c995a8bfd72ff1813d02a4109b5c8cc88dd0b4`（未 commit、未 push、未发布）。修改任何源码前已保存 Build 147 完整工作区快照到 `.git/mdeck-build148/snapshot147.tar.gz`（598,709 字节，SHA-256：`ad732014b02ccfe1555c693136aa687691ff9eecb963fb04c63776bc1efe2b6c`，共 56 份文件并记录 1 份删除项于 `status147.z`，已解压逐字节及权限核验一致）。历史安装包（含 `dist/native-build147/`）与 4 个 Git 子模块均未改动。
