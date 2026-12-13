# CS2 运行诊断

需要排查两种 `0xC0000005` 异常退出时，见[CS2 崩溃诊断与实机复测](CS2_CRASH_DIAGNOSTICS_ZH_CN.md)。新开关可单独使用。下文介绍原来的运行诊断。

在 `Documents/madeira.cfg` 的第一个分区（通常为 `[steam]`）之前设置全局项。也可在「所有设置」搜索「CS2 运行诊断」。

```ini
env.MADEIRA_CS2_DIAG = 1
```

下一次通过 Steam 客户端启动 App 730 时读取。改成 `0` 或删除这一行，退出并重开会话即可关闭。缺省为 0，只有全局值恰好为 1 才启用。游戏分区、进程环境、普通 Steam、直启和其他游戏不能打开它。新装模板列出默认值。旧配置从构建 151 开始只增补缺项，保留已有赋值、空值及被注释的赋值。回退再升级不会重复添加。

Build 151 每秒最多增加一条 `[cs2-diag] input`。看 `reason` 和 `capture`，`center-clip` 表示中心小范围限制，`recenter` 表示反复回中，`raw-capture` 和 `raw-clip` 表示独占式原始输入或原始输入配合显式限制。`hidden-only` 表示仅隐藏，`no-focus` 表示尚未确认当前目标，`paused` 表示界面或应用失焦，`manual`、`released` 表示手动选择。`gc` 只说明收到过 GCMouse 移动，实际锁定还需查看 iPad 系统指针。新增采样不记录键值、坐标、标题、路径或账号。无需开诊断即可使用捕获。

## 怎样看日志

在原来的 `Documents/madeira-log.txt` 搜索 `[cs2-diag]`。沿用 150 的 Wine 路径、顶层窗口归属和子进程退出判断。看到目标窗口或确认目标退出后输出启用标记。加载页消失后继续观察，自动还原逻辑仍按原时机停止。下面是主机模拟的节选，数值只用于测试。

```text
[cs2-diag] t=0.000 enabled=1 app=730
[cs2-diag] t=1.250 submitted pid=2d0 owner_tid=2cc hwnd=0x200d4 client=0,0,1280x720 visible=1 min=0 closed=0 changes=2 destroyed=0 window_t=0.000 drawable=1920x1080 submits=10000 gap_s=0.250 presented_seen=0
[cs2-diag] t=1.250 host_available_mib=700 footprint_mib=38 metal_alloc_mib=-1 metal_recommended_mib=-1 pressure=0 warnings=1 warn=1 critical=1 pressure_t=1.000 fg_mode=2 epoch=3 setup=2 setup_fail=0 setup_t=1.250 release_memory=1 idle=0 mode_change=0 replaced=0 release_t=1.000 texture_nil=0 cb_errors=1 last_mtl_code=8 class=out_of_memory error_t=1.250
[cs2-diag] t=5.100 exit status=0xC0000005 exit_tid=unknown
```

- `t` 和各项 `_t` 都是从本次启动起的单调时钟秒数。常规状态约每 5 秒一组，有变化时最多每秒一组，确认退出或停止时再补一组。事件按会话累计，同一周期内只显示最近状态。主线程忙或应用挂起可延迟输出。
- 窗口列表最多 16 个，优先显示最近提交的窗口。PID、窗口所有者 TID 和 HWND 用十六进制。看 `client`、`visible`、`min`、`closed`，再对照 `[cs2-window]`。只有已验证的 CS2 窗口层计入提交。`presented_seen` 只表示启动期收到过目标真实展示回调。无法判断画面是否全黑。
- 对照 136、140、141 的显示后退出问题，先看 `submits` 和距最后提交的 `gap_s`。有提交后连续 3 秒无新提交记为 `stall`，恢复记为 `resumed`。后台或主动最小化也可能停顿。只有观察到目标进程存活并匹配近期退出记录才打印退出码。手动请求退出或宿主先结束时可能只有 `end status=unknown`。极短命进程、子进程表缺失或宿主被系统终止可能漏报。
- 对照 137 的资源压力，查看宿主进程剩余可用量、物理占用及目标层设备的 Metal 当前分配和建议工作集（MiB）。取不到的值用 -1。游戏实际收到的 DXGI 动态预算可另查原日志已有的 `[wmt] ml1075 video budget now`，没有该记录时无法由 Metal 建议值换算。
- `pressure` 复用已有内存压力通知，-1 未收到，0 正常，1 警告，2 严重。`warn`、`critical` 累计警告和严重通知，`warnings` 单独累计插帧监听到的 UIKit 内存警告。对应的系统监听器未运行时会缺数据。
- 插帧的 `setup`、`epoch`、`fg_mode` 表示成功创建次数、最近成功的代数和模式。对照内存释放请求、空闲释放、切换模式、替换和重建时刻。释放表示旧状态解绑，GPU 可能仍在使用资源。`setup_fail` 只表示初始化失败。`texture_nil` 记录自适应离屏纹理分配返回空。`cb_errors` 覆盖现有插帧提交和显示回调能看到的错误，列出最近的 Metal 代码和分类，包含超时、页错误、内存不足、无效资源及其他。未覆盖所有 DXMT 分配或所有 GPU 队列。
- 子进程报告没有退出线程 ID。窗口所有者不能代替异常线程，`named by NOT self` 不能用来认定目标名。不解析线程名，不记录内存内容、像素、路径、账号或错误描述。事件先后不能证明崩溃原因。

## 验收记录

主机用临时目录执行 `tests/host/check-*.py`。通过 unified-settings、config-catalog、cs2-diagnostics、cs2-startup、deck-startup（含 iOS 类型检查）、session-hud、steam-client-routing、steam-surface-stats、overlay-frame-times、framegen、donor-pool、dock-start-screen。新测试执行真实配置安装、启动开关和原生采样代码，模拟 Wine 窗口、时钟、压力和 Metal 错误，覆盖一秒一万次提交、退出、旧回调、同句柄重入和开关回滚。

157 个 Swift 文件的 iOS 类型检查通过，有既有警告。Winios 和 MadeiraFrameGen 通过 iOS 17 目标严格语法检查。DonorPool 有五个原有回调参数未用，排除这类警告后通过。新增两条中文资源经 xcstringstool 编译并核对。全量 localization 检查因原有启动界面说明缺译未通过，direct-client 的模拟环境缺八个声明，与 HEAD 相同。未更改这两项检查。

真机还需保持原设置，先关闭再开启诊断，核对自动和手动显示后的持续提交、压力恢复和插帧重建、退出码、重新启动及其他游戏无新增输出。打包与复测步骤见 [Build 151 交付](BUILD151_DELIVERY_ZH_CN.md)。
