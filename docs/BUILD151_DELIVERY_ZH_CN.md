# mdeck Build 151 · CS2 视角与指针

2026 年 12 月 13 日，分支 `codex/droiddeck-ui`，HEAD `38bb0d0c`。已完成本机构建、隔离模拟及独立解包核验。**未在 iPad 或真实 CS2 对局运行**。保留 [150 窗口恢复](BUILD150_DELIVERY_ZH_CN.md)及 [151 诊断开关](CS2_DIAGNOSTICS_ZH_CN.md)。没有修改游戏、下载逻辑、图形内存策略、真实配置和子模块，没有使用账号、安装、提交、推送或发布。

## 怎样复测

1. 按原签名、容器、JIT 和权限重签覆盖，保留原画质和触控布局。用 Win64 Steam 客户端启动 CS2。确认自动恢复与揭屏，菜单内光标能点击。
2. 进入可转视角的场景，单指向右滑、抬指、从左边重新向右滑，至少重复六次。观察箭头隐藏、视角持续同向转动，抬指无反跳、不会误按。再接实体鼠标或妙控键盘，持续移动越过原屏幕边界，检查方向、灵敏度、按键、滚轮、手柄和触控按键。
3. **若仍见箭头或转到边缘就停**，轻触右上角会话菜单 → 鼠标与指针 → 捕获视角。手动捕获要求游戏窗口有焦点。按 Esc 或选择“释放指针”回到菜单，Ctrl+Alt+P 也可切换。需要时选择“自动判断”。捕获选择仅本次会话有效，灵敏度滑块仍是原有持久设置。
4. 切到 Steam、打开会话菜单、拔掉鼠标、切后台、退出重开，确认能释放与重新捕获，普通 Steam 登录和其他游戏行为不变。异常时可在“所有设置”打开 CS2 运行诊断并重开会话，对照 `[cs2-diag] input` 和系统锁定状态。该开关默认关闭，每秒最多一条输入状态，不增加键值或坐标记录。

## 依据、实现与边界

- 日志 143 第 24455–24463 行为 1280×720 窗口恢复、获得焦点，27843 行触摸鼠标开启，28352 行没有实体鼠标。32729、32786 行 `flags=0x8001` 分别到达 x=1279 和 x=0。141 第 29442 行有 GCMouse 增量，后续按钮仍显示未锁。140 第 29853 行接入妙控键盘。日志不能证明当时游戏调用了哪些捕获接口。
- [Wine 驱动](../build/win32u-unix/driver_ios.c)在消息轮询时约每 50 毫秒读取前台、焦点、有效顶层窗、进程路径末段、可见性、客户区、光标显示计数、句柄及 ClipCursor。只有 Steam 客户端 730 桌面会话启用，独立于加载页和诊断。排除最小化、工具窗、弹窗、系统菜单和其他进程。[服务端](../build/wineserver/queue_ios.c)按前台 PID 和 HWND 传递回中和原始输入证据，区分 Wine 自建全屏限制。
- [判定](../app/Madeira/Winios/CS2Look.h)要求隐藏至少 120 毫秒，并且存在中心小范围限制、350 毫秒内两次回中、独占式原始鼠标输入或注册原始鼠标且显式限制。窗口恢复、呈现、移动、仅隐藏都不足以自动捕获。回中证据在连续隐藏期间保持，避免静止时反复切换。能读取的信号有限，游戏自绘菜单若保持同一隐藏和输入状态可能误判。游戏未发出这些信号则需手动捕获。Esc、释放和断开会抑制再次捕获，直到光标重新显示、焦点重新确认或手动恢复自动判断。普通指针模式下按原触摸设置或绝对触控板使用。
- [Winios](../app/Madeira/Winios/Winios.m)控制合成箭头并按捕获编号隔离旧事件，超过半秒无有效采样即失效，投递时复核前台。队列拥挤时合并相邻增量，给按键释放留空间，长时间停顿仍可能丢样。[触屏](../app/Madeira/ContentView.swift)按单指逐次计算位移，切换时清理旧手势，抬指重置小数余量。[实体鼠标](../app/Madeira/HardwareInput.swift)保留增益与 Y 轴换向，确认 GCMouse 后请求系统锁定，避免重复发送 UIKit 位置和桌面同步移动。Wine 在裁剪前生成原始相对增量，移动包使用 `0x0001`。仅有 UIKit 位置事件或 iPadOS 拒绝锁定时，系统边缘仍可能限制外设。主线程繁忙时状态切换也会延迟。未验证游戏内自绘光标或异常退出问题。

## 交付与独立复核

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| [IPA](../dist/native-build151/mdeck-NewUI-FSR-Build151.ipa) | 227,397,518 | `c5777cdc5a333cfd88130ea047bb5d39d4517ea9ca94f28f6b1bb08d732e0c12` |
| [ZIP](../dist/native-build151/mdeck-NewUI-FSR-Build151.zip) | 224,911,669 | `c43a47ea8ab38e7ae17e8916e9bd0a6c95a95ee52f4ba0a984f2241c9513d19e` |
| [verification.json](../dist/native-build151/verification.json) | 30,127 | `d15caa032159ce6cd0bb1efcb6f58ae1f93979abaf8ff9c6c313452bdb430bf6` |

| 组件 | 构建 | arm64 UUID | 最低 iOS |
|---|---:|---|---:|
| Madeira | 151 | `2D728A77-7EF5-3E93-830A-3CC727F79974` | 17.0 |
| MadeiraJITHelper | 151 | `21AA0905-6F24-38B7-B6A3-AABD92416A67` | 26.0 |
| MadeiraMemoryHost | 151 | `FFEBE38A-FDD6-3D5E-8840-FF5CE933D232` | 17.0 |

[独立复核](../dist/native-build151/recheck.log)通过。两层 CRC 正常，ZIP 仅含 Madeira.ipa，逐字节一致。三份本地 ad hoc 签名均通过 `codesign --verify --deep --strict`，无设备描述文件。复核 UUID、可执行文件、中文按钮、诊断和窗口恢复、Steam 资源与 186 区域、FSR、插帧、VRR 标记与符号。首次包检未搜到短日志字面量，改为检查 Swift 会话、手动选择、滑动函数符号及 C 原因字符串后重新打包，保留旧检查。

[原生脚本](../dist/native-build151/native151.py)在临时副本重建四库，最终服务端改动后单独再建 wineserver。[打包脚本](../dist/native-build151/package151.py)延用 150 的 149 已验资源，独立 DerivedData、Xcode-beta、Debug 加 -O、关闭 debug dylib。[完整构建](../dist/native-build151/xcodebuild-clean.log)和复用同一构建树的再次构建均成功。[链接映射](../dist/native-build151/link-map.txt)确认 driver.o 提供前台检查、queue.o 提供光标请求、Winios.o 提供采样与信号。driver.o 与重建对象逐字节一致，SHA-256 为 `8ed3bc88195816ab579067d0aa89fdae4f1d64b930e296a71e45d357e80d9632`。queue.o 按原构建规则重命名符号后与归档逐字节一致，摘要为 `e3597606d9844ee2f0ef01bf270c56d71913d10966c5568441805d405d09dfe3`。构建树对照依赖本机 /tmp/mdeck151/tree。

## 回归与回滚

- [新增模拟](../tests/host/check-cs2-look.py)用 ASan、UBSan 执行真实驱动采样、桥接和队列，模拟 Wine 与时钟。Swift 编译真实滑动和 GCMouse 处理函数。[结果](../dist/native-build151/cs2-look.log)复现两个绝对边界，六次重滑累计 1800，鼠标横向累计 1500，另有 500 次突发移动累计 3500。覆盖前台归属、隐藏、回中、原始输入、手动切换、Esc、失焦、超时、旧回调和诊断限频。没有使用真实 HID 或运行游戏。
- [最终批量](../dist/native-build151/host-final.log) 40/43，加上 [11 阶段下载回归](../dist/native-build151/steam-library-full.log) 共 41/44，许可对照 20 行、授权 4 行通过。Dock 程序选择、网格缩放、分区三个旧失败与 150 输出一致。[额外回归](../dist/native-build151/extra-final.log) 11/13，硬件、指针捕获、几何、触控手柄、队列、剪贴板、窗口恢复、诊断和内存池通过。模拟补齐本地化、屏幕、接口和提取边界，未删断言。全量本地化仍缺旧启动界面译文，direct-client 仍缺八项模拟声明，与修改前相同。以 final 日志为准。
- [渲染五项](../dist/native-build151/render-results.log)通过，包含内存释放后首帧与重建。[配置增量](../dist/native-build151/unified-settings.log)、启动、HUD 和 [157 份 Swift 类型检查](../dist/native-build151/typecheck.log)通过，19 条警告与 150 一致。工程、三个 plist、git diff --check 和子模块检查通过。仍有既有并发、方向、DXMT 对象目标版本和扩展短版本 1.0 与主程序 0.2.0 不同的构建警告。
- 可先用“释放指针”。要回退版本，退出后以相同签名和容器覆盖[原 150](../dist/native-build150/mdeck-NewUI-FSR-Build150.ipa)，摘要见[原记录](BUILD150_DELIVERY_ZH_CN.md)，不卸载、不删目录。源码按需在独立目录解开 dist/native-build151 下 before.tgz 和 extra-before.tgz，对照原修改与 git 基线，保留工作区后续变更。
