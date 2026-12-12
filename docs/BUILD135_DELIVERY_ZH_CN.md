# Build 135 交付报告

2026 年 12 月 12 日，`codex/droiddeck-ui`，基线 `5acd4114` 加工作区原有统一配置、国内 CDN 改动和本次地区表。保留旧包、原有改动及未跟踪文件。四个子模块工作树干净，指针未变。未提交、推送、发布、登录或安装到设备。

**共可选 186 个下载地区，另有自动和自定义。47 对应中国上海，64 对应美国洛杉矶。** [按编号查看完整清单](BUILD135_STEAM_REGIONS_ZH_CN.md)，[查看 App 使用的 JSON](../app/Madeira/SteamDownloadRegions.json)。

## 交付文件

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [Build 135 IPA](../dist/native-build135/mdeck-NewUI-FSR-Build135.ipa) | 226536573 | `3aaf04154b0e31fcb017f2618a734af40d5086ed2548e24a20a2852fde9175f4` |
| [Build 135 ZIP](../dist/native-build135/mdeck-NewUI-FSR-Build135.zip) | 224054828 | `283faa5890b7ab84b7c04e6af4c49085150a348ec7f56833323d1de7b6632e2e` |
| `Payload/Madeira.app/Madeira` | 95809776 | `ef57fca81dc31bbe21fe58e464543daeaebc48541da11a491acc6b2713978b87` |
| `Payload/Madeira.app/SteamDownloadRegions.json` | 20207 | `c34cb0874773b48894a4eea3c52f0b96e1516c57902774391bde536cabcb62fe` |

[机器验证记录](../dist/native-build135/verification.json)包含各二进制、静态库和配置头文件的哈希，以及关键符号与打包检查结果。ZIP 只含 `Madeira.ipa`，与单独的 IPA 逐字节一致。两个压缩包的 CRC 均通过。解包后逐个复核了版本、UUID、二进制哈希和 `codesign --verify --deep --strict`。

| Bundle | CFBundleVersion | arm64 UUID | MinimumOSVersion |
|---|---:|---|---|
| Madeira | 135 | `7E4F6A82-5CD3-3854-987D-A47F426DC80E` | 17.0 |
| MadeiraJITHelper | 135 | `98F705C3-0E72-35D5-8EEA-D4BD8568902E` | 26.0 |
| MadeiraMemoryHost | 135 | `24F4DE5A-9A82-3DE4-994B-9E04777646A9` | 17.0 |

沿用本地临时签名 `codesign --sign -`，严格验签能确认本地包完整性。安装仍需要合适的重签、权限和系统环境。Build 134 与本次链接都有 DXMT 目标 18.0 高于应用链接目标 17.0 的警告，JIT Helper 最低版本另见上表。没有据此承诺兼容某个 iPadOS 版本。

## 设置和使用

开启原生 Steam 下载后，以下入口共用 `SteamCDNSettingsRows` 和同一个地区选择页。

1. Deck 首页 → Steam 设置 → 默认首屏（显示）→ 下载 → 下载地区。
2. 普通设置 → Steam 设置 → 下载 → 下载地区。
3. 库或目录 → Steam 账户与下载 → 下载地区。

默认自动，沿用 CM 分配的编号。列表优先显示带 `steamchina` 标记的 23 项，支持中文、英文、`loc_name` 和精确编号检索。选择即保存，设置行显示名称与编号。切回自动删除覆盖项。旧配置中的合法未知值显示为“自定义 · 编号”，手填接受 1 至 4294967295 的十进制整数，禁止前导零。分块并发可选 1 至 8，默认 8。清单并发最多 2。

只有 `Documents/madeira.cfg` 的 `[ui]` 段保存地区与并发。示例如下。

```ini
[ui]
madeira.steam.cellID = 47
madeira.steam.concurrentChunks = 4
```

下载开始或暂停后继续时读取新值，正在执行的下载保留原快照。沿用 HTTPS、拒绝重定向、节点限制、目录回退、校验和按游戏及仓库隔离的逻辑。手选地区只影响目录查询，最终服务节点和实测速度仍取决于 Steam 及网络。

包内含统一配置读写、安装检查及默认值逻辑，不附送个人 cfg。首次从 134 覆盖到 135 时，按[统一设置说明](BUILD135_SETTINGS_ZH_CN.md)备份并重置，旧文件不会自动复活。相同构建且安装标记保留时，普通重启及同构建覆盖均保留配置。

## 编号如何核实

1. 公开镜像 [SteamCMD App 7](https://api.steamcmd.net/v1/info/7) 中的 `data.7.config.client_cell_list` 提供数值键和 `loc_name`。本次响应 `_change_number=40529685`，`_sha=e65111d40b4a80983a7a341d12a51a83ff3c1d4f`，原始响应 SHA-256 为 `4941a548fe2271aeb72670371b9748dfc57a6c618a08ed77121965ad2fcc6ba6`。另查 [SteamDB 的 Steam Client 配置](https://steamdb.info/app/7/config/) 交叉核对 47、64 及中国各项。两者转录同一上游 AppInfo。未使用账号或私有配置，也未直接登录 Valve 获取实时菜单。
2. Valve 的 [Win64 客户端清单](https://client-update.akamai.steamstatic.com/steam_client_win64) 本次返回 `version=1794536281`，按 Unix 时间换算为 2026-11-13 02:18:01 UTC。清单 SHA-256 为 `d5aa8724a30324cc3247bce8c6a983264926fbd34858f71f554a9a9e96570b0f`。在同一主机下载下表中的文件，已匹配清单 `sha2`。客户端 `SteamUI.dll` 中可核对 `vecValidDownloadRegions`、`#DownloadRegion_%s`、`nRegionID` 与 `strRegionName` 字段。
3. 用 `DownloadRegion_` 加上每条 `loc_name` 精确连接两份官方语言表。中英文各 187 条，其中 `default` 为无编号的“未知”，排除后各 186 条，全部与 App 7 的键匹配。186 个 CellID、186 个原始键和两种语言各 186 个完整名称均唯一。没有缺名、重复 ID 或需合并的同键别名。美国圣地亚哥 74 和智利圣地亚哥 117 按完整名称和编号分开。原始键如 `ua_kiev`、`maritius` 保留以供检索，显示名沿用官方标签。

| Valve 文件与内部路径 | SHA-256（外层 ZIP） |
|---|---|
| `strings_en_all.zip.feda688b91f12c45b6e576c6ca63705793617543` → `public/steamui_english.txt` | `920283d1b37cd256b9f9bb48a81dea72da0cf7cca86cfefcb2313d9433713146` |
| `strings_all.zip.93ea36a0c61c152f06f19f63d24b61ff80bcae40` → `public/steamui_schinese.txt` | `b0d2e3d669df3df77a005c2fad2f4e4e9f564d1b1a44ae15c3b5a0193330874e` |
| `bins_win64.zip.119a215939f1426cff28bdf03a5c55fcd865720c` → `SteamUI.dll` | `5c9337cc6712adc696db81d483cc63663559bcf8604539f6b745883f505526d6` |

23 个 `steamchina=1` 项是北京 46、上海 47、成都 48、广州 148、武汉 159、西安 160、哈尔滨 166、昆明 167、青岛 168、乌鲁木齐 169、郑州 170、长沙 171、苏州 197、杭州 198、宁波 199、南京 200、深圳 201、东莞 202、天津 203、重庆 204、沈阳 205、大连 206、南宁 211。香港 33 和台湾 9 沿用各自的官方显示名，均无该标记。洛杉矶 64 的原始键是 `us_la`。

范围限于以上快照。1 至 226 间空缺 40 个编号（3、6、13、17–19、21、23–24、27–28、56–61、98–114、120–123、137–138），不推断它们是否废弃，也不补入其他编号。用户日志仅能证明曾使用 47 和 64。没有用节点接口、域名、IP、SDR 机房、语言或列表顺序推断编号。无法保证以后版本、不同客户端或不同账号看到相同菜单。

### 离线复核和更新

在仓库根执行 `python3 tests/host/check-steam-regions.py`，会从 JSON 还原上游编号字典及两份语言字典，按独立计算的 SHA-256 逐份校验，并比对中文清单。获取原始文件时，在独立目录将 App 7 响应、客户端清单、英文包和多语言包依次保存为 `info7.json`、`steam_client_win64`、`strings.zip`、`all.zip`。用 `python3 tests/host/check-steam-regions.py --source 目录` 重建映射并逐行比较。本次两种检查均已执行。公开地址可更新，旧版本未必仍可下载。

更新时从新清单读取文件名，先复查 AppInfo 变更号及语言包哈希。`--source 目录 --emit` 输出候选 JSON，审查变更的编号、键、名称、标记、删项或冲突后再更新资源、清单及夹具中的固定哈希和数量。重跑 Steam 测试并核对解包后的资源。应用运行时离线读取表，不额外请求第三方服务。

## 构建和回归

沿用 `dist/native-build134/package134.py` 的本地流程，基包 SHA-256 为 `5b7f9fb1110e0529ad7ce32532ca6997d5663823d6eec38a3b2d5a02ecfefb72`。已验证基包 CRC、严格签名、三个版本和主程序哈希。构建脚本在 `dist/native-build135/native135.py` 与 `package135.py`。使用 Xcode-beta、iPhoneOS 27 SDK、Debug 加 `-O`、禁用 debug dylib。主程序和 JSON 来自本次 Xcode 构建，复用基包其他资源和两个扩展可执行文件，更新三个版本并重签。

在临时目录复制 Wine、DXMT 和构建输入，使用仓库自带 `windows-runtime`、`ntdll-unix` 和 `dxmt-patches` 脚本。补齐构建副本所需的手柄头文件、远程 Metal 协议头以及项目指定 FreeType `VER-2-13-3` 的头文件。FreeType [源码归档](https://codeload.github.com/freetype/freetype/tar.gz/refs/tags/VER-2-13-3) SHA-256 为 `bc5c898e4756d373e0d991bab053036c5eb2aa7c0d5c67e8662ddc6da40c4103`。未在原子模块中应用补丁。Wineserver 从源重建，ntdll 46 项、win32u 47 项编译成功，DXMT 用 `MADEIRA_ONLY=winemetal_unix` 重编受影响对象并刷新合并库。四库哈希均有变化，工作区原缓存未覆盖。复构时须用新临时目录和 `native135.py` 生成的四库，不能直接链接原缓存。

`link-map.txt` 确认链接了新库中的 `fd_ios`、`mach_ios`、`mapping`、`storage_device_ios`、`madsync`、`sync`、`system`、`virtual`、`d3dkmt`、`opengl_ios`、`winemetal_unix`。合并库内的 DXMT 对象与重编对象逐字节相同。核对主程序内的 `SettingsFile` 安装、读写，地区解码和搜索函数，配置就绪、CDN、VRR、插帧及 GPU 计时符号和标记。优化后两处短路径字符串没有连续保留，改核验实际函数、事务标记及离线备份行为。

共跑 29 个 `tests/host/check-*.py` 脚本，28 个通过，1 个保留基线失败。日志在 `dist/native-build135/`。这次没有运行全部历史脚本。

- Steam 通过 `steam-regions`、`steam-library`、`steam-owned-dlc`、`steam-lan-peer`、`steam-session-jobs`、`steam-cm-transport`、`steam-workshop`、`steam-performance-slider`、`steam-signin-native`、`steam-signin-sync`、`steam-games`、`steam-client-routing`、`steam-catalog`。`steam-library` 的 9 个 AddressSanitizer 阶段全部通过，实测夹具里的目录请求含 47、64、未知 123、自动 CM 值和暂停后切换的深圳 201。验证 186 个编号搜索、同名、双语和原始键、非法值和 UInt32 上限、重复、手改回读、跨游戏隔离、节点过滤、HTTPS 回退、拒绝跳转、缓存和续传。模拟快节点拿到 24 次中的 23 次。三入口核对了源码连接，未实际点击设备界面。
- 统一设置与主机通过 `unified-settings`、`cfg-early-docs`、`cfg-game`、`runtime-settings`、`game-setup-share`、`ini-editor`、`deck-startup`。覆盖新装、134 升级备份重置、同构建重启、失败重试、中断恢复、损坏文件、游戏隔离及大文件。两条故意制造的写失败日志符合预期。
- 图形与界面通过 `vrr`、`framegen`、`fsr1`、`perf-hud`、`log-analyzer`、`config-catalog`、`frontend`、`metallayer-abi`。已修复独立编译夹具遗漏的设置依赖，更新旧存储、自动改写配置相关断言。目录生成器新增 `runtime` 读法，生成的 2 行前端说明同步更新。
- `dock-start-program --require-swift` 的两条源码断言仍失败。已核对基线 `5acd4114` 的 `SteamGames.swift` 缺少旧 `Steam starts` 选择器和 `dockProgram` 回填。路径、模拟文件及 App ID 持久化通过。没有删掉失败断言或恢复旧界面。
- 全部 App Swift 源码带真实桥接头、`arm64-apple-ios17.0`、Swift 5 类型检查通过，仍有现存并发警告。工程 `plutil -lint`、`git diff --check` 和完整 Xcode 构建通过。

## iPad 待验

按[统一设置说明](BUILD135_SETTINGS_ZH_CN.md)先备份，在保留容器的覆盖安装中检查首次默认值及备份，普通冷启动确认设置保留。逐个入口搜索并切换自动、上海、洛杉矶、深圳及自定义，检查前后台同步和并发回读。用同一已拥有的游戏按[下载测试步骤](BUILD135_STEAM_CDN_ZH_CN.md)对比自动、手动、暂停继续与 LAN 掉线，查看脱敏日志中的实际编号、节点和失败回退。另测重签后的 JIT、扩展、不同游戏切换、VRR、插帧、温度与内存。主机夹具无法证明真实线路速度或 iPad 安装、运行效果。
