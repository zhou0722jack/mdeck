# Build 136 交付报告

2026 年 12 月 12 日，分支 `codex/droiddeck-ui`，基线 `5acd4114` 加工作区的完整 Build 135 改动。已在本机完成构建与解包验证，未提交、推送、安装到设备或发布。原有文件、旧包和四个子模块均保留。没有使用真实账号或运行下载的 Windows 程序。

**选择 64 位后，mdeck 在进入 Wine 前直接准备完整 Steam。首次下载约 345.1 MiB，后续启动会复查本地文件。** 32 位仍是默认选项。真机登录、WebHelper 稳定性和游戏实跑待验。

## 交付物

交付文件位于仓库根目录下的 `dist/native-build136/`。

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [mdeck-NewUI-FSR-Build136.ipa](../dist/native-build136/mdeck-NewUI-FSR-Build136.ipa) | 226863504 | `91baabbe609c65fa4d0b3297ed6c66d88c862e6aa0427efdef20ab90a7c24665` |
| [mdeck-NewUI-FSR-Build136.zip](../dist/native-build136/mdeck-NewUI-FSR-Build136.zip) | 224381979 | `c8d22ce68d509a9c144b9e89ec308706bf3c5fa88ba6876f808cece91a2d60ae` |
| [verification.json](../dist/native-build136/verification.json) | 见文件 | `41c07c4ab1239e68d359eb989996377761cf3843975d2bddf10f58a8bf1dec79` |

| 组件 | 构建号 | arm64 UUID | 最低系统 |
|---|---:|---|---|
| Madeira | 136 | `19C8AB76-A1AE-3849-805D-547710438976` | 17.0 |
| MadeiraJITHelper | 136 | `60E5DDCD-702D-3643-9365-14A43C1BF312` | 26.0 |
| MadeiraMemoryHost | 136 | `BA6C2F8A-4A9C-3654-B58D-5488FF64B4D6` | 17.0 |

ZIP 只含 `Madeira.ipa`，与独立 IPA 逐字节一致。两个压缩包 CRC 通过。解包后分别复核三个版本、可执行文件 SHA-256 和 UUID，三份 UUID 均与本次 Xcode 构建一致。逐个通过 `codesign --verify --deep --strict`。使用本机临时签名 `codesign --sign -`，只证明本地完整性。装机仍需要合适的重签、权限和系统环境。DXMT 部分对象目标 iOS 18 高于应用链接目标 17 的警告仍在。

## 客户端准备与修复

- [Valve 正式 Win64 清单](https://client-update.akamai.steamstatic.com/steam_client_win64)版本 `1794536281`，本次响应 SHA-256 为 `d5aa8724a30324cc3247bce8c6a983264926fbd34858f71f554a9a9e96570b0f`。取 18 个常规 ZIP，总长 361,890,302 字节，排除 zipvz、steamrow 和 steamchina 变体。每包文件名、长度和 SHA-256 在 [SteamClient64Bootstrap.swift](../app/Madeira/SteamClient64Bootstrap.swift)。[SteamWin64.tsv](../app/Madeira/BundledInstallers/SteamWin64.tsv)记录 6,630 个文件的包序号、安装后哈希和路径，重复的 `resource/sourceinit.dat` 内容相同。索引 SHA-256 为 `c80c66485153416aa7f14e2ad3b6dbf9cda26e87afd1c27721c91dcbb545deaf`。运行时按固定哈希验证，未新增独立的 Valve 清单签名验证。
- 先准备 Windows 环境并检查注册表，对已有损坏或不完整注册表拒绝覆盖。普通入口、Deck、旧安装卡片、开发界面 Steam Testing、通过 Steam 启动游戏均走原生准备。注册客户端路径并合并游戏库后，在原有桌面和服务环境中直接运行 `C:\Program Files\Steam Client\steam.exe`，保留语言、手柄界面、游戏参数和单会话限制。停用旧安装器交接。基包的两个旧小安装资源仍在，实际启动路径不使用它们。Win32 和 Madeira Dock 各自目录保持独立。
- 使用临时 URLSession、同主机 HTTPS、长度、SHA-256、解压路径、大小上限、CRC 和逐文件哈希。检查 x64 Steam、SteamUI、SteamClient64、WebHelper 和两枚 CEF DLL。包内另有面向 32 位游戏的 steamclient.dll。应用内置的 SteamCEF4GiB 规则只修改匹配的 DLL，在暂存区验证输出。已匹配的版本直接复用，更新器恢复原件时可本地重补，未知内容从固定官方包修复。运行中遇到不兼容 CEF 会停止创建该 WebHelper 并提示重新启动修复。未修改账号、授权或游戏许可校验。
- 新装整体发布到空缺目标，已有目录只处理索引中的差异文件。保留目录外和索引外内容，包括 steamapps、userdata、config、ssfn、steam.cfg 和自定义文件。改动过的发行包内预设也会换成官方版本，旧副本保存在 `C:\Madeira\Installers\Win64-1794536281\previous-*`。升级前仍建议备份。失败回滚已写文件，进程被杀后重新扫描并使用已验证的整包缓存，不支持单包内断点续传。网络错误自动重试一次，之后可从界面重试或退出。备份和临时解压需要额外空间。
- 日志 `madeira-log 112.txt` 记录旧流程先运行 SteamBootstrap 和 SteamSetup，13:22:26 揭屏，首次 WebHelper 出现在后面，随后还出现重复启动和 c0000005。新流程过滤更新标题、小进度窗、其他客户端与无关桌面窗口。使用当前窗口的归属、可见画面、标题和尺寸识别登录、Steam Guard、错误或主界面。游戏可按自身窗口识别。等待 120 秒后可手动查看会话或取消。窗口标题只在内存中使用。识别仍有语言、尺寸和绘制时序误差，绕开安装器不能证明 WebHelper 崩溃已消失。

## 构建与回归证据

沿用 Build 135 基包，先核验哈希、CRC、版本、主程序和签名。用 [native136.py](../dist/native-build136/native136.py) 在临时树按 135 的同一 FreeType 归档和配方重编 wineserver、ntdll、win32u 和 DXMT 的 winemetal_unix，核对合并对象、符号和链接映射。win32u 新增窗口标题读取。没有直接使用仓库旧四库。使用 Xcode-beta、iPhoneOS 27 SDK、Debug 加 -O，关闭 debug dylib。[package136.py](../dist/native-build136/package136.py) 复用 135 其余资源，替换主程序、两个扩展二进制、中文文案、地区表、客户端索引及 CEF 规则。首次检查发现 MemoryHost 缺少工程构建号，已补齐 Debug 和 Release 后重建。核对可执行文件中 18 组包名和哈希、原生准备和索引函数、CEF 钩子、窗口标题函数、配置、CDN、VRR 和插帧标记。IPA 内没有完整 Steam 客户端或 ZIP 包。已清理本次临时树和 Valve 组件副本。

**40 个主机脚本中 39 个通过，1 个保留 Build 135 的两条旧失败。** 日志按脚本名存放在产物目录。以下是本次范围，未运行全部历史脚本。

- [真实 Win64 测试](../dist/native-build136/steam-client64.log)用本机已下载包新装约 9.2 秒，第二次约 2.5 秒，零下载。另用[生产 Swift HTTPS 下载](../dist/native-build136/steam-client64-https.log)完成 18 包安装约 38.5 秒，均为 Mac 样本。覆盖长度、哈希、链接拒绝、网络失败、取消、旧 x86 混合大小写升级、资源损坏、替换回滚、进程强制退出和重入、CEF 原件恢复、缺失 WebHelper、备份和用户资料。实际 DLL 的 [CEF 回归](../dist/native-build136/steam-cef-patch.log)覆盖已应用、部分更新、未知版本、坏备份、中断及并发。复查可用 `check-steam-client64.py --official-packages 目录`，目录内需含名为 manifest 的同一版本清单、常规 ZIP 和原始 libcef.dll。另可用 `--download-official`。
- Steam 相关通过 bundled-steam，以及 steam- 前缀的 autoinstall、catalog、cef-guard、cef-patch、cef-pools、client-routing、client32、client64、cm-transport、games、lan-peer、library、loading-artwork、owned-dlc、performance-slider、preparation、regions、session-jobs、signin-native、signin-sync、surface-stats、workshop。包括模拟登录与授权、两种架构注册表切换、游戏参数、旧入口、安全路径、重复启动拦截。Steam 库 9 个 ASan 阶段通过，国内 CDN 模拟快节点 23/24，186 个地区与 23 个国内标记核验通过。旧控制器测试只使用模拟进程。
- 其他通过 cfg-early-docs、cfg-game、config-catalog、deck-startup、dock-start-screen、framegen、frontend、fsr1、game-setup-share、ini-editor、log-analyzer、metallayer-abi、perf-hud、runtime-settings、unified-settings、vrr。同步过期测试对窗口事件函数和配置导出的匹配。统一设置覆盖新装、升级备份重置、中断恢复和写失败。全应用带真实桥接头的 Swift 5、arm64 iOS 17 类型检查、工程 plutil、git diff --check 通过，已有并发等警告仍在。
- [dock-start-program](../dist/native-build136/dock-start-program.log) 的旧 Steam starts 选择器和 dockProgram 回填两项断言失败。与 135 日志逐字节相同，路径、模拟文件、按 App ID 保存测试通过，未删除失败断言。

## iPad 验收步骤

1. 先备份容器和配置，完成适合设备的重签。新容器打开 Deck 选 64 位，确认准备、下载、校验和安装阶段可见。中途断网、取消、重试，确认未提前运行 Wine。日志应先有 `[steam-client64] verified x64 client`，再启动一次会话，不运行 SteamSetup 或 SteamBootstrap。
2. 观察更新小窗是否继续被遮挡，确认登录、扫码、Steam Guard、错误提示和主界面可操作。检查取消、慢启动手动查看、关闭会话及重新启动限制。如果仍有 WebHelper 重启或异常，保留脱敏日志。没有在真机上验证 CEF 渲染、内存峰值、JIT 或真实账号。
3. 保留 135 容器覆盖安装，按[设置说明](BUILD135_SETTINGS_ZH_CN.md)确认配置升级备份与重置，重新选择 64 位。核对登录资料、游戏库、存档、自定义配置和 32 位目录。再冷启动应复用完整安装。仅在测试副本中移走一个发行文件，确认仅补相应包。切换回 32 位，检查各自路径和库。
4. 分别从普通界面、Deck、已拥有的游戏启动，检查游戏参数、手柄与退出。测试地区、并发、国内 CDN、VRR 和插帧。不同会话之间按原有限制重开应用。官方 CDN 若撤下固定包，需重新审查整套清单与 CEF 兼容性后更新版本。
