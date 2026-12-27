# zfly

**中文** | [English](README.md)

[![CI](https://github.com/luckyme258/zfly/actions/workflows/ci.yml/badge.svg)](https://github.com/luckyme258/zfly/actions/workflows/ci.yml)

**用 Zig 写的 Windows 原生界面。** 一个 1.09 MiB 的 exe，没有运行时，没有 WebView，
旁边不用放任何 DLL——zfly 直接调 `user32` / `d3d11` / `dxgi` / `dwrite` /
`d3dcompiler_47`，每个像素自己画。

- **1.10 MiB**（1,152,000 B）的 ReleaseSmall 单文件，静态链接，安装时什么都不用带
- **275 条无窗口测试**，每次 push 全绿
- 脏区重绘、SDF 圆角、中日韩文字、IME 输入、托盘图标、任务栏进度
- 只为 Windows 设计，MPL-2.0，Zig 0.17.1

**适合谁：**只在 Windows 上跑的小工具、启动器、客户端——要一个文件就能发出去，
能在老机器上跑起来，每个像素自己画。

**不适合谁：**还要同时上 macOS / Linux 的产品、界面是每周改版的 HTML 内容页、
或者宁愿让系统来画控件省事的团队。

不想先装 Zig？同一个 exe 挂在[最新发布](https://github.com/luckyme258/zfly/releases/latest)
里，双击运行，看到的就是上面那张示例。界面文案跟随系统语言，
`ZFLY_DEMO_LANG=en|zh` 可以强制切换。

> **第一次来？** [`QUICKSTART.zh-CN.md`](QUICKSTART.zh-CN.md) 带你从什么都没有到
> 五分钟改出一个自己的窗口。要跟 AI agent 一起写代码，先让它读
> [`AGENTS.zh-CN.md`](AGENTS.zh-CN.md)——不变量、精确命令、坑都在里面。

```zig
const app = try zfly.App.create(std.heap.page_allocator, init.io);
defer app.destroy(std.heap.page_allocator);
try app.run();
```

窗口、消息泵、交换链、文字管线和脏矩形渲染器随这三行起来，除此之外不用注册、
不用初始化、不用配置任何东西。

> **状态：0.x，1.0 之前。** 版本之间 API 还会变，有时不给废弃期。要稳定就锁一个 commit。
> 只支持 Windows。

![zfly 自带示例：左侧组件清单，右侧内容卡片，底部实时帧统计](docs/images/demo.png)

上面这张就是 `zig build run` 出来的东西，没有加特效、没有贴图 —— 圆角、阴影、文字、滚动条
全是框架自己画的。英文 README 用的是同一份示例切到英文界面（`ZFLY_DEMO_LANG=en`）的截图，
和中文这份是两套图。

## 环境要求

| | |
| --- | --- |
| 系统 | Windows 10 / 11，x86_64。深色标题栏要 build **17763**（1809）以上；自定义标题栏颜色要 build **22621**（Win11 22H2）以上。更低版本照样能跑，只是标题栏保持浅色。 |
| Zig | **0.17.1**（其他版本没测过） |
| 显卡 | D3D11 且 feature level **10_0 / 11_0**；核显 / 共享内存（UMA）都行。硬件设备创建失败时会重试 WARP 软件光栅化；该回落路径已实现但**未在无显卡机器上实测**，即便能跑也别指望滚动流畅。 |
| libmpv | 可选。只有视频扩展形态需要，`libmpv-2.dll` 自备。 |

## 快速开始

```sh
git clone https://github.com/luckyme258/zfly.git
cd zfly
zig build run        # 编译并打开示例面板
```

其他命令：

| 命令 | 作用 |
| --- | --- |
| `zig build` | Debug 构建 → `zig-out/bin/zfly.exe` |
| `zig build -Drelease=true` | ReleaseSmall 构建 |
| `zig build test` | 无窗口渲染测试（不建窗） |
| `zig build check` | 测试 + 链接自证 + Release 出包 + 打印体积 |

`zig build run` 打开的是一个控件陈列页：左侧滚动列表，右侧带输入框的卡片，底部实时帧统计。
它只用公开 API 写成 —— 想看真实视图怎么搭，读 `src/app.zig`。

## 在自己项目里用

### 依赖怎么引

并排放源码时用 path：

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

只想要一个锁定的版本时，指向 tag 的 tarball（`zig fetch` 会自己算好 `.hash` 填进去）：

```powershell
cd 你的项目
zig fetch --save https://github.com/luckyme258/zfly/archive/refs/tags/v0.1.4.tar.gz
```

写进去是这样。这个 hash 是 v0.1.4 的真值，换 tag 就跟着换：

```zig
.dependencies = .{
    .zfly = .{
        .url = "https://github.com/luckyme258/zfly/archive/refs/tags/v0.1.4.tar.gz",
        .hash = "zfly-0.1.4-TeP9Bg_RKwCovk0Z294KzElyuTxA4QRAfEhKwndn3Qcn",
    },
},
```

### build.zig 怎么接

`build.zig`：

```zig
const zfly = b.dependency("zfly", .{});
const exe = b.addExecutable(.{ .name = "hello", .root_module = b.createModule(.{
    .root_source_file = b.path("src/main.zig"),
    .target = target,
    .optimize = optimize,
}) });
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
b.installArtifact(exe);
```

`zfly-ui` 是门面模块（`src/zfly.zig`，只做再导出）。系统库（`user32`、`gdi32`、`d3d11`、
`dxgi`、`dwmapi`、`d3dcompiler_47`、`imm32`、`winhttp`…）和 C 源（stb image、qrcodegen）
都已经挂在它身上，你不需要再挂一遍。

完整的 8 行示例在 [`examples/hello`](examples/hello)。

### 产品默认值 vs 用户配置

`App.create` 从内建 `theme.Config` 默认值起步。产品有自己的窗口尺寸、最小尺寸或配色时，
把这些当**基准值**传进去，别再往 exe 旁边铺一份 `zfly.ini`：

```zig
const app = try zfly.App.createWith(alloc, init.io, .{
    .metrics = .{ .win_w = 1184, .win_h = 661, .min_w = 900, .min_h = 520 },
});
```

优先级从低到高：`base`（产品源码里的常量）→ `zfly.ini`（用户改的那几项）→
`[Window]`（窗口上次的尺寸/位置）。ini 里没出现的键保持产品的值——`theme.loadInto`
是逐键叠加，不是整份文件覆盖。

`win_w` / `win_h` / `min_w` / `min_h` 是**客户区逻辑像素**：建窗时乘 DPI 缩放，
建完窗再量一次真实客户区、把窗框差额补上，所以写 `1184×661` 就真的按 `1184×661`
排版，原生标题栏下也不会少一圈。`create(alloc, io)` 等价于 `createWith(alloc, io, .{})`，
现有调用零改动。


## 箱子里有什么

| 方向 | 你能拿到什么 |
| --- | --- |
| 窗口 | D3D11 交换链、自绘标题栏、一个消息泵管多窗、DPI 自适应 |
| 渲染 | 单一顶点池、SDF 圆角矩形、顶点级裁剪（`discard`）、三缓冲账本的脏矩形局部重绘、sRGB 目标 |
| 文字 | GDI 灰度字形 1× 网格适配（`GGO_GRAY8`，笔画落像素格）、CJK 与拉丁共用一张图集、覆盖率 gamma、需要亚像素相位时可切 4× 轮廓档；**量宽不烘位图**，绘制期按每帧预算摊开烘焙（冷内容进视口不再掉一帧） |
| 布局 | flex（横竖/间距/内距/grow/对齐）+ grid（轨道、跨列、自动流）+ 流内绝对定位 inset + 自动外边距 |
| 交互 | 焦点链、Tab / 方向键 / Home / End / PageUp / PageDown、滚轮、拖拽、命中表（O(1) 查）、输入法组字、光标闪烁 |
| 控件 | 按钮、分段、复选、单选、开关、滑块、进度、标签页、列表导航、菜单、气泡、模态、下拉、输入框、多行输入、提示、滚动条、虚拟列表（定高 / 不定高） |
| 图片 | PNG/JPEG 解码（stb）、工作线程异步解码、解码即缩放（先缩再上传）、纹理池 128 槽可调 + 池状态可见、cover/contain 适配 |
| 网络与媒体 | WinHTTP 客户端、JSON 路径取值、外部 mpv 托管（Job 对象托管，不留孤儿进程）；**libmpv 扩展**：视频渲进一张 D3D11 纹理，可圆角、可叠控件、可暂停/拖进度 |
| 诊断 | 每帧耗时钩子（`ZFLY_BENCH`）、命中表转储（`ZFLY_HITDUMP`）、帧录播与离线复现（`ZFLY_RECORD`） |
| 主题 | 完整调色板与度量，从 `zfly.ini` 热重载，运行时可通过 `ViewApi.cfgMut()` 换 |
| 系统集成 | 原生文件对话框（新式 `IFileDialog`：打开/保存/选目录，可跟深色）、剪贴板文本、拖放收文件、`ShellExecute` 打开链接/文件/在资源管理器里定位、窗口图标（`.ico` 或系统默认）、单实例（互斥体判重 + 把已有窗口提到前台） |

## 和同类比

Zig 做界面还有三个选项，选之前值得比一比。三个都比 zfly 老、比它大，多数
项目用它们更稳妥。

| | zfly | [dvui](https://github.com/david-vanderson/dvui) | [capy](https://github.com/capy-ui/capy) | [mach](https://github.com/hexops/mach) |
|---|---|---|---|---|
| 模型 | 保留式控件叠在即时模式场景上 | 纯即时模式 | 包住系统原生控件 | 游戏引擎 + 图形工具 |
| 谁画 | zfly 自己画进 D3D11 目标 | 后端画 | 系统画 | 引擎画，多套 GPU 后端 |
| 平台 | Windows 10/11 x64 | Windows、macOS、Linux、Web | Windows、Linux、Web | Windows、macOS、Linux、Web |
| 体积 | 一个静态链接 exe，无运行时 | Zig + 一个窗口后端 | Zig + 系统工具包 | 一整套引擎 |
| 成熟度 | 0.1.0，2026 年，单人维护 | 约 1.8k star，2022 年起 | 约 2.7k star，2021 年起 | 约 4.9k star，2021 年起 |

按“哪一条不能妥协”来选：

- **要 Linux、macOS 或 Web。** zfly 跑不了，用 dvui 或 capy。
- **想让系统画控件**，应用外观自动跟系统一致、自己少干活。那是 capy；
  zfly 每个控件都自己实现。
- **做游戏，或需要 3D。** 那是 mach；zfly 没有 3D 通路。
- **只做 Windows、要一个极小的 exe、中文文字要能逐像素调。** 这正是 zfly
  被造出来的场景：无运行时、无 DLL、1.09 MiB，DirectWrite 整形与输入法组字
  都在仓内。

如果在乎 star 数、第二个维护者或更长的履历，上面三个是更稳的选择。zfly
的赌注是窄的：一个平台、一套 GPU API、零依赖。

## 系统集成：自绘之外那部分交给系统

界面是自绘的，但文件对话框、剪贴板、拖放、默认程序打开这些必须由系统来做。
它们都在门面上，`@import("zfly")` 直接拿：

```zig
const zfly = @import("zfly");

// 原生打开/保存对话框：路径写进你自己的 buf，取消返回 null
var buf: [512]u8 = undefined;
const got = a.askFile(&buf, .open, "选个文件", &.{.{ .name = "文本", .pattern = "*.txt" }},
    "", "txt", .{});
if (got) |path| {
    // path 是 UTF-8，指向 buf
}

// 第四个参数是开关：选目录、跟随深色、强制退回经典 comdlg32
var dir_buf: [512]u8 = undefined;
_ = a.askFile(&dir_buf, .open, "选个目录", &.{}, "", "", .{ .folder = true, .dark = true });

_ = zfly.shell.openUrl("https://example.com");   // 默认浏览器
_ = zfly.shell.revealInExplorer(path);           // 资源管理器里选中

// 单实例：拿不到就是「已经有一个在跑」，返回 false 自己决定退出还是干活
if (!a.claimSingleInstance("myapp")) return;
a.setWindowIconPath("E:\\app\\app.ico");        // 不给就用系统默认图标
```

对话框是**同步模态但不停帧**：调用会一直阻塞到你选完（或取消），但对话框开着自己的
模态消息循环，框架借这条循环里的 `WM_TIMER` 继续出帧——视频、补间动画、异步回调在
对话框盖着的时候照样往前走。仍然是"只在按钮回调里调一次"，别在每帧里调。

静置时不多花一分钱：只有当对话框真开着的那段时间才开一个 16 ms 节拍器，关掉就注销。

门面上还有几个 Win32 层的小件，产品侧不用再自己写一遍：`fs`（读/写整个文件、存在性判断）、
`proc`（起子进程并挂 Job，父死子死）、`uia`（MSAA 无障碍桥）、`ime`（输入法上下文）、
`window`（DPI、各屏工作区、UTF-8↔UTF-16、`nowNs`）。

### 配色跟随系统

框架自带两套预设板，运行时能换，换的时候正文、卡片、标题栏一起换：

```zig
a.setDarkMode(true);      // 立刻切到深色板
a.followSystemTheme();    // 先读一次注册表套上当前值，之后系统改就自动跟
```

系统改深浅、字体或非客户区度量时，窗口会收到 `WM_SETTINGCHANGE`、
`WM_THEMECHANGED`、`WM_SYSCOLORCHANGE`、`WM_FONTCHANGE`。这些框架自己处理：
换板、按新极性重折文字覆盖率、整批作废字形缓存重烘。产品想跟着做事就挂
`ViewHook.on_system`，事件是：

```zig
pub const SystemEvent = union(enum) { theme_dark: bool, font_changed: void, colors_changed: void };
```

两个坑：`WM_SETTINGCHANGE` 只能同步发（`ERROR_MESSAGE_SYNC_ONLY`），测试脚本里
`PostMessage` 发不进去，要用 `SendMessage` 或
`SendMessageTimeout(HWND_BROADCAST, ...)`；字号变了行高就变，框架的度量缓存会一起作废，
但**你自己的布局缓存**（算好的表格行高之类）要在 `on_system` 里跟着清。

### `takeover` 下标题栏要自己画

挂上 `ViewHook.takeover` 就是整棵树你自己建。框架**只有一样不干：不画标题栏**——
`buildView` 在你的回调之后直接 return。其余的照旧：命中（顶部 `titlebar_h` 那条仍判
`HTCAPTION`，三按钮热区仍判 `HTCLIENT`）、`windowCmd`、IME、脏区账本、定时器。

所以不画就留下一条死区：顶部那条看着是你的内容，点下去却是拖标题。两条正确用法——
自己画（从 `y = 0` 铺满、按钮自己摆、自己调 `windowCmd`），或者设 `win.self_draw = false`
用系统标题栏。两样都不做，框架会在第一帧打一次 `[takeover]` 警告。

### 托盘图标

```zig
const items = [_]zfly.tray.Item{
    .{ .label = "显示主窗口", .cmd = 1 },
    .{ .label = "退出", .cmd = 9 },
};
_ = a.addTray(.{ .tip = "myapp", .items = &items });
a.trayBalloon("myapp", "已最小化到托盘", zfly.tray.NIIF_INFO);
```

左键单击默认把窗口提回前台（`on_event` 里认领 `.tray.click` 就不做）；右键菜单由框架用
系统 `TrackPopupMenu` 弹，选中项以 `Event.tray.command` 报上来，产品拿不到 `HMENU`。
`destroy` 会自动摘掉图标；Explorer 重启时框架认 `TaskbarCreated` 自己重挂，产品不用管。

托盘图标属于 Explorer 而不属于窗口，所以两件事框架已经替你兜住：**进程退出前摘掉**
（否则残留死图标）、**Explorer 重启后重挂**。实测通知区按钮数 0 → 1 → 0，即挂上、
存在、摘净。

### 任务栏进度与全局热键

```zig
a.setTaskbarProgress(64, 100);                       // 任务栏按钮上 64% 的进度条
a.setTaskbarProgressState(zfly.taskbar.ProgressState.error_red);   // 出错（红）/ paused / indeterminate
a.clearTaskbarProgress();                            // 收工

_ = a.registerHotkey(77, zfly.hotkey.MOD_CONTROL | zfly.hotkey.MOD_ALT, 0x78); // Ctrl+Alt+F9
```

任务栏那部分是 COM 的 `ITaskbarList3`（`setTaskbarOverlay` 还能贴角标），接口第一次
用才创建，系统不支持就静默跳过。热键命中以 `Event.hotkey`（带 id）报上来，`MOD_NOREPEAT`
框架替你加上，退出时统一注销；登记返回 false 一般是组合被别的程序占了。

### 任务栏缩略图按钮

把鼠标悬在任务栏按钮上弹出的那个小预览里，可以挂一排按钮（Win7+，最多 7 个），
播放器的上一首/下一首、下载器的暂停就挂这儿：

```zig
const ico = zfly.icon.systemDefault();          // 或者 icon.fromIcoFile("play.ico")
var btns = [_]zfly.taskbar.ThumbButton{ .{}, .{} };
btns[0].i_id = 1;                                // 点击时回给你的编号
btns[0].h_icon = if (ico) |s| (s.small orelse s.big) else null;
btns[0].dw_mask = zfly.taskbar.THB_ICON;
zfly.taskbar.setTip(&btns[0], "上一首");         // 顺手置上 THB_TOOLTIP
btns[1] = btns[0];
btns[1].i_id = 2;
zfly.taskbar.setTip(&btns[1], "下一首");

a.setThumbButtons(&btns);                        // 整排挂上（换图标/换提示也用它）
a.updateThumbButtons(&btns);                     // 只改状态/图标，不重建整排
```

**什么时候调**：等窗口显示之后再挂（`win.show()` 之后 / 首帧之后）。窗口还藏着时
`ThumbBarAddButtons` 照样回 `S_OK`，但按钮永远不会出现——这是真机踩过的坑，
`App` 里那套"`frames == 1` 再 show"的顺序不要提前。

点击**不走 `Event.click`**：系统发的是 `WM_COMMAND`（`HIWORD = THBN_CLICKED`），
框架转成 `Event.thumb_click`，值是按钮的 `i_id`。

> **升级注意**：`Event` 是穷举 union，加了 `thumb_click` 之后，所有消费方的
> `switch (ev)` 必须补一条分支，否则编译不过（这是有意的：事件不会被悄悄吞掉）。
> 真机验收（`ZFLY_DEMO_THUMB=1`）：`[taskbar] 缩略图按钮 2 个 hr=0x0`，
> `PostMessage(hwnd, WM_COMMAND, MAKELONG(id, THBN_CLICKED), 0)` 后
> `[demo] 缩略图按钮 1 被点` / `2 被点` 分别命中，关窗后 `left=0`。

`i_bitmap` 那条路（给 `HBITMAP` 而不是 `HICON`）也在结构体里，`dw_mask` 传 `THB_BITMAP` 即可；
`THBF_DISABLED` / `THBF_HIDDEN` 改按钮可用性（`updateThumbButtons` 只改状态时用）。

### 多显示器与窗口位置

窗口位置记在 `zfly.ini` 的 `[Window]` 里（`window.x/y/w/h`），下次启动还原。多屏下有两件事
框架自己处理好了，产品不用写：

- **按"窗口自己那块屏"夹**。启动时读到的位置如果落在屏外（拔了副屏、改了分辨率、
  换过缩放），框架按窗口中心点所在的那块显示器算出它的工作区，把窗口拉回来：位置至少留
  120×40 的标题栏在屏内，尺寸夹在最小尺寸和工作区之间。真机日志形如
  `[win] 上次位置 9000,7000 1100x720 不在屏内，夹到 1246,680 1100x720`。
- **位置记忆不认主屏**。`zfly.ini` 那层只做尺寸的粗筛，位置原样交给 `App.create`，
  所以"上次开在副屏"的窗口不会在下次启动被硬拽回主屏。

要自己控制位置，门面上有：

```zig
const wa = a.workArea();                 // 当前窗口所在那块屏的工作区（RECT）
a.centerOnMonitorAt(cursor_x, cursor_y); // 居中到指定点所在那块屏
```

`window` 里还有纯函数版本的 `workAreaAt(x, y)`、`workAreaFor(hwnd)` 和
`clampToWorkArea(...)`，自己算位置时直接用，不必再碰 `MonitorFromWindow`。

已知限制：跨不同 DPI 的屏拖动时，框架按拖动结束后那次 `WM_DPICHANGED` 的建议矩形重排，
不做逐像素的跨屏过渡；多屏行为目前只在单屏机器上验过位置夹紧这条路径。

### 显卡设备丢失恢复

驱动重置（TDR）、切换独显、远程桌面断连都会让 D3D 设备失效，此时 `Present` 一直返回
`DXGI_ERROR_DEVICE_REMOVED`。框架**自己重建整条管线**，不需要产品做任何事：

- 只认 `DEVICE_REMOVED` / `DEVICE_RESET` / `DEVICE_HUNG` / `DRIVER_INTERNAL_ERROR` 这四个码，
  普通调用失败不重建设备（否则白拆一次、图集白传一遍）；
- 重建后图集**整张重传**，字形缓存不作废 —— 字形位图在 CPU 那张图集上，GPU 上只是镜像，
  省掉几百个字形重新 hinting；重建后第一帧整屏重画；
- 重建失败则停止绘制并打印日志（窗口还在，内容不再更新），由用户重启。

产品唯一要管的是**自己上传的纹理**：旧 `TexId` 全部失效，重传后调用 `requestFrame()`：

```zig
fn onLost(ctx: ?*anyopaque, api: *zfly.ViewApi, rebuilds: u32) void {
    _ = rebuilds;
    const me: *MyApp = @ptrCast(@alignCast(ctx.?));
    api.releaseTexture(me.tex);   // 幂等：槽位已空就当无事
    me.tex = api.createTexture(me.w, me.h, me.pixels) catch return;  // 重新上传
    api.requestFrame();
}
```

`libmpv` 那条路框架已经接好：设备重建后视频纹理自动作废，下一帧按 `dwidth/dheight`
重新建一张并交回 mpv 当 FBO。

真机验收用的开关是 `ZFLY_DEMO_DEVICE_REBUILD=<帧号>`：在指定帧伪造一次设备丢失，
把这条恢复路径原样跑一遍（日志以 `[demo] 模拟设备丢失` 开头，和真丢设备区分得开）。
实测重建后帧与"没丢过设备"的对照组逐点比对差异 0.00%。

## 文本编辑：撤销 / 重做

输入框内核 `text_edit.Editor` 自带历史，定长差量存储（32 步，单步最多记 24 字节的
插入/删除），不碰分配器，跟着 `Editor` 一起存：

```zig
if (ed.canUndo()) _ = ed.undo();
if (ed.canRedo()) _ = ed.redo();
ed.clearUndo();      // 换文档时手动清；setText 会自己清
```

- 内建输入框已接好快捷键：`Ctrl+Z` 撤销，`Ctrl+Shift+Z` 或 `Ctrl+Y` 重做（Windows 两套并存）。
  外部绑定输入框（`editBind`）走同一条 `activeEditor()`，快捷键同样生效。
- 合并成一步的规则：连续打字、连续退格、连续 Delete 各自合并；**光标一动就断**
  （方向键、点选、`setCursor` 到别处、`setSelection`、`selectAll`）。
- 单步超过 24 字节的编辑（例如粘一大段）记不住，此时**整段历史清空**，
  `canUndo()` 立刻变 false——不保留假历史，撤销永远不会把文档改成第三种内容。
- `undo` / `redo` 动手前会核对现场字节是否和记录一致，对不上就清空历史并返回 false。

## 图片：纹理池与"解码即缩放"

卡片墙这类界面一屏几十张图，框架在这条路上给了三个东西：

**1. 纹理池**。外部全彩纹理的槽位默认 128 个（物理上限 256），`TexId` 是 `u16`。
槽位释放是**延迟 2 帧**的（三缓冲下刚提交的 batch 可能还在 GPU 队列里引用它），
所以同一帧里"先释放再建"必然拿不到槽——这正是池子小的产品最容易踩的坑。
上限可以在运行中调：

```zig
a.setImageLimit(192); // 1..256，缩小不会抢走在用的槽
```

**2. 池状态可见**。不要等 `createTexture` 报 `TexturePoolFull` 再回滚：

```zig
if (a.texturePool()) |st| {
    // st.limit / st.used / st.pending_free / st.free_ready
    if (st.free_ready == 0) return; // 这一帧先别塞，等释放队列走完
}
```

`pending_free` 是"已请求释放、还在等那 2 帧"的槽数，`free_ready` 是这一帧立刻能分配的槽数。

**3. 解码即缩放**（性能上最要紧的一条）。`createTexture` 为每一级 mip 做一次 CPU 逐像素
2×2 box 并各发一次 `UpdateSubresource`，1920×1080 原尺寸上传是几十毫秒的量级；
而它在卡片里最终只显示 300×168。缩到显示尺寸再上传，量级完全不同：

```zig
// 工作线程里解 + 缩，主线程只接结果
_ = decoder.submitScaled(png_bytes, cell_w, cell_h); // 等比、只缩不放
// 或者同步路径
const d = try zfly.decodeScaledRGBA8(png_bytes, 300, 168);
```

缩放是 alpha 加权 box：半透明边缘直接平均 RGB 会朝透明像素里的黑/白渗色，
看起来像一圈脏边；按 alpha 加权后边缘仍是原色。`max_w/max_h` 传 0 或比原图大 = 不缩放。

真机实测（ReleaseSmall，A4-5300 / HD7480D，`ZFLY_DEMO_TEXBENCH=1`）：

| 路径 | 1920×1080 → 298×168 |
| --- | --- |
| 原尺寸上传（8 级 mip） | **135.71 ms**（全在主线程） |
| 先缩再上传 | 上传 **0.79 ms**（主线程）+ 缩图 59.39 ms（工作线程） |

主线程那一次上传的耗时降了 99%，缩图的那部分搬到工作线程、可以和别的解码并行。
`ZFLY_TEX_MIPS` 仍可进一步收窄 mip 层数（缩略图 4 级就够）。

**4. 图片管线**（`zfly.Pipe`）。上面三条解决"上传贵"和"池子小"，剩下的是调度：
一屏几十张、滑得比网快，重复的别取两遍、视口内的先取、失败别死循环重试、每帧只上几张。
`src/image/pipe.zig` 就只管这一段，**不碰网络策略也不做磁盘缓存**——怎么拿到字节（cookie / Referer / UA）
由产品自己注入：

```zig
var pipe: zfly.Pipe = undefined;
try pipe.init(alloc, zfly.imagePipe.suggestedThreads()); // 线程数 = 核数，别超
defer pipe.deinit();
pipe.setFetcher(ctx, myFetch);        // fn(ctx, alloc, key) anyerror![]u8

// 视口内的 prio 传 0，预取传 1；max_w/max_h 就是卡片尺寸
_ = try pipe.request(.{ .key = url, .prio = 0, .max_w = 320, .max_h = 180 });

// 每帧最多取 2 张：`out.len` 就是"这一帧准上几张"的闸门
var out: [2]zfly.imagePipe.Done = undefined;
const n = pipe.poll(&out);
for (out[0..n]) |d| {
    defer d.deinit();                 // 引用计数：同 key 的多个 Done 共用一份像素
    switch (d.value()) {
        .pixels => |px| upload(px.width, px.height, px.pixels), // 已经缩好了
        .bytes => |b| { /* decode=false 时才走这条 */ },
        .failed => |e| { /* 冷却期内同 key 直接 CoolingDown，不会再打网络 */ },
    }
}
pipe.release(handle);                 // 滑走：在途结果丢弃，不占纹理槽
```

`request` 的错误都是明确的：`EmptyKey` / `KeyTooLong` / `TableFull`（256 条在册满）/ `Closed` /
`CoolingDown`（失败冷却中，别立刻重试）/ `NoFetcher`。失败退避是 2s→4s→8s→16s→30s 封顶，
只记 key 的哈希不记 key 本体。`pipe.stat()` 给 `{entries, queued, fetching, ready}`。

**像素归谁（容易踩）**：`d.value()` 里的 `.pixels` 是 `decode.Decoded`，
`scaled == true` 那份是 std 分配器的，`scaled == false`（原图就不超上限、没触发缩放）
那份是 **stb 的 —— 不能用 `page_allocator.free` 还**。想把像素留在自己的槽位里（滑走的卡片、
要复用的头像），用 `d.copyPixels(alloc)` 复制到自己分配器，再照常 `d.deinit()`；
直接抄那个指针迟早 `free of invalid memory`。之所以是"复制"而不是转手所有权：同一个 key 的
多个 `Done` 共用一份像素（引用计数），转手给其中一个，另一个就变成野指针。

`release` 之后**同 key 再来会重新取**（在途的老条目被标成丢弃、线程收完自己退休，新请求另起一条）。
所以"滑出去又滑回来"是安全的，不会拿到一个永远不返回的句柄。

真机实测（同上，`ZFLY_DEMO_PIPEBENCH=1`；128 个 key 各提交两遍、每张 8×8 PNG 解并缩到 4×4）：

| 取图线程 | 实际取图 | 交出 Done | 单次 `poll` 最长 |
| --- | --- | --- | --- |
| 1 | 128（提交 256 次，合并掉一半） | 256 | 39 µs |
| 2（= 核数） | 128 | 256 | 29~52 µs |
| 4 | 128 | 256 | 29~75 µs，但偶发一次 118 ms |

**别把线程数开到核数以上**：2 核上开 4 条时主线程会被挤掉一整个时间片。
`suggestedThreads()` 按核数给（夹 1..4），照抄就行。

## 长列表与文本测量

聊天、日志、消息流这类"几千行、每行高不一样"的界面，框架把三件事配齐了：**量高的入口**、**不定高虚拟列表**、**本帧就能拿到的视口高**。

### 量高：`Scene.measureText`

```zig
const m = api.scene.?.measureText(msg, 13 * api.scale, 400, max_w); // m.h 是像素
```

- 和 `scene.label` 走同一条测量路径：量出来多少，画出来就是多少
- `size_px` / `max_w` 都是**像素**，自己乘 `api.scale`
- `max_w = 0` 表示不折行
- 命中内部缓存，同一段文本重复量是亚微秒级；**内容一变就必然重测**（缓存键含内容），2000 字重测约 2.2 ms，见 [`docs/排错手册.md`](docs/排错手册.md)

### 不定高：`vlist.offsets`

行高一致时继续用 `row_h`。行高不一致时给 `offsets`：

```zig
var offsets: [n + 1]f32 = undefined;
offsets[0] = 0;
for (items, 0..) |msg, i| {
    const m = api.scene.?.measureText(msg, 13 * api.scale, 400, w_px - pad * 2 * api.scale);
    offsets[i + 1] = offsets[i] + m.h / api.scale + gap; // offsets 是 DIP，measureText 返回像素
}

const vl = vlist.VirtualList{
    .id_base = 9000,
    .count = n,
    .offsets = &offsets,
    .style = .{ .view_h = view_h_dip },
};
```

- 长度必须是 `count + 1`：`offsets[i]` 是第 i 行顶边，`offsets[count]` 是内容总高
- 非空时 `range()` 二分定位首行，`reveal()` 按真实边界贴顶/贴底，上下占位也按真实差值摆
- 尾追加只改一个元素，O(1) 摊销——消息只往后长，不用重排整表
- 长度对不上时退回定高全建：宁可慢，不越界

### 视口高：`ViewApi.client_h`

建树时布局还没解，所以**不要**回读上一帧的 solve 结果——那会平白多一帧，窗口 resize 那一帧还会露白。

`ViewApi` 直接给本帧客户区尺寸（像素，`WM_SIZE` 之后就是新的）：

```zig
const view_h_px = api.client_h - toolbar_h_px - input_h_px; // 你自己已知的固定 chrome 高
const view_h_dip = view_h_px / api.scale;
```

聊天列表高 = 客户区 − 固定 chrome，一次就够，不需要"两趟建树"。真遇到"容器高依赖兄弟节点布局结果"的形态，说具体场景，再考虑给一个可选的预 pass。

## 视频播放：两种形态

框架本身不带播放器，也不打包任何播放器二进制。

1. **外部进程（零依赖）** —— `player/mpv.zig` 起一个 `mpv.exe` 并托管它的窗口，独立窗口、
   不能合成进你的界面。设 `ZFLY_MPV` 指到 mpv 路径即可。
2. **扩展形态（推荐）** —— `player/libmpv_player.zig` 通过 libmpv 的 **D3D11 render API**
   把视频渲进一张纹理，于是它对你来说就是一张普通图片：圆角、遮罩、叠按钮、暂停、拖进度全走既有管线。

   这一路要你自备 `libmpv-2.dll`（约 120MB，**不进仓库也不进发布包**）。运行时按
   `ZFLY_LIBMPV_DLL` → exe 同目录 → `PATH` 的顺序找，找不到就自动退回外部进程形态，
   不会崩。

## 环境变量

都不是必需的。它们存在是为了让你不用调试器也能诊断一个正在跑的程序。

| 变量 | 作用 |
| --- | --- |
| `ZFLY_BENCH=1` | 打印每帧建树 / 渲染 / 呈现耗时 |
| `ZFLY_HITDUMP=1` | 把每个可命中矩形转储到 stderr（几何变了才重打，不会吐上一版的旧值） |
| `ZFLY_HITDUMP=2` | 同上，但**每帧都打**，带帧号和中心点回读校验（`verify=ok` / `MISS`）——滚动、展开收起期间要逐帧对账时用 |
| `ZFLY_DIRTY=1` | 每帧把脏区账本打到 stderr：`changed` / `added` / `removed` / 外部自报块数 / 脏区块数 / 面积 / 占屏比，以及**每块矩形**。判"该脏的那块脏了没有"用这个，别靠比截图 |
| `ZFLY_DIRTY_CHECK=1` | *实验。* A/B 自检：先放几帧局部重绘，存下画布，再强制一帧整屏重绘逐像素比。落在脏区**外面**的差异就是局部帧从没重画过的像素。`=2` 换成整屏帧 vs 整屏帧，量的是驱动/格式链路的噪声底。输出格式不稳定 |
| `ZFLY_TEXTDUMP=1` | *实验。* 每个字形第一次被画出来时打一行：光栅 `w×h`、quad `w×h`、落点、采样档。`raster` 与 `quad` **必须**相等（不等说明画的时候在缩放，缩放只能更软），落点**必须**是整数（半像素落点会把整张位图重采样一遍）。末尾给 `落点非整数 N / quad≠光栅 M`，两个都必须是 0。它把"字变糊了没有"从比截图变成一行断言 |
| `ZFLY_PAINT_PROBE=1\|2\|3` | *实验。* `1` 把脏块涂成品红且不装图元，`2` 保留布局但把每张纹理压成纯色，`3` 只清底再逐块回读（`off=0` 表示这块确实被清到了）。三条分别把"清底漏了""图元漏了""纹理漏了"拆开 |
| `ZFLY_TEX_MIPS=n` | 上传纹理的 mip 层数上限（默认 8） |
| `ZFLY_TEX_POOL=n` | 纹理池槽位上限（默认 128，上限 256；等同启动时调 `setImageLimit`） |
| `ZFLY_DEMO_TEXBENCH=1` | 示例程序启动时量一次"原尺寸上传 vs 先缩再传"，打一行数字 |
| `ZFLY_DEMO_PIPEBENCH=1` | 示例程序启动时量一次图片管线（合并去重 / 主线程 `poll` 延迟），按线程数扫一遍 |
| `ZFLY_DEMO_THUMB=1` | 示例程序给自己的任务栏缩略图挂两个按钮（上一个/下一个），点击打到 stderr |
| `ZFLY_RECORD=1` | 写一份帧录播 |
| `ZFLY_CFG_WATCH=0` | 关掉 `zfly.ini` 热重载 |
| `ZFLY_MSGDUMP=1` | 把窗口收到的消息号打到 stderr（移动/计时/绘制/命中测试不打） |
| `ZFLY_MPV` / `ZFLY_MPV_LOG` | 外部播放器路径 / 日志路径 |
| `ZFLY_LIBMPV_DLL=<路径>` | libmpv 扩展：`libmpv-2.dll` 的位置 |
| `ZFLY_MPV_RENDERER=gpu` | libmpv 扩展：渲染后端，默认 `gpu-next`；老显卡（如 HD7480D + 2015 驱动）切 `gpu` 更稳 |
| `ZFLY_MPV_URL=<url>` | libmpv 扩展：示例程序的片源（也可直接作为第一个命令行参数传入） |

## 仓库结构

```
src/
  zfly.zig          门面 —— 只再导出，不含逻辑
  app.zig           窗口、事件循环、视图钩子、脏矩形账本
  scene/            显示列表：节点、快照差分
  layout/           flex + grid 求解器
  dwrite_text/      字形光栅、图集、测量
  d3d11_backend/    设备、交换链、批处理
  widgets/          可复用控件
  image/            解码、异步解码、适配、二维码
  player/           外部 mpv 托管 + libmpv 扩展（纹理合成）
  net.zig, util/    WinHTTP 客户端、JSON helper
  win32/            薄绑定（不带 C 头文件，不用第三方 binding crate）
tools/              帧录播报告读取器
examples/hello/     最小消费方
```

## 设计取向

- **没有东西藏在运行时后面。** 没有 GC，帧路径里没有分配器，没有隐藏线程。视图每帧重建进
  一个 arena，重置即回收；差分决定重绘什么。
- **框架不认识你的产品。** 没有站点逻辑，没有"剧集"，没有鉴权。它只给你流和标题，从哪来由你定。
- **数字优先于直觉。** 启动、首帧、每帧成本、命中成本都能从外部量出来 —— 见上面那组环境变量。

## 已知限制

写在这里的都是**当前就存在**的取舍，不是待修 bug。选型之前先看一眼。

| 限制 | 说明 |
| --- | --- |
| 只有 Windows | 直接绑 `user32` / `d3d11` / `dwrite`，没有可移植层。Windows 10 / 11 x86_64；ARM64 没测过 |
| 只认 Zig 0.17.1 | 用了 `std.Io` 新接口，别的版本编不过；升级会跟版本一起动 |
| 0.x 无废弃期 | 小版本之间可能有签名变更，要稳定就锁 commit 或 tag |
| 视频纹理每帧整屏 blit | libmpv 扩展把视频渲进一张纹理再合成，代价是每帧一次整屏拷贝。720p 实测 3.17 MB/帧、播放时进程 CPU 约 20%；1080p 约 8.3 MB/帧，4K 会更贵 |
| ClearType 是可选档，而且只做了最小档 | 默认仍是 GDI 灰度 1× 网格适配：笔画钉在像素格上，没有彩边也没有 4× 降采样留的灰圈，需要亚像素相位时切 4× 轮廓档。`ZFLY_TEXT_RASTER=ct` 另开 ClearType 3×1 三通道（双源混合），但这一档只覆盖不透明底、字形吸附整像素（无亚像素相位），且 GPU 不认双源混合时会静默退回默认光栅。图集默认上限 1024 KB，字重/字号跨度很大时会淘汰重建 |
| 视频扩展要自备 `libmpv-2.dll` | 约 120 MB，不进仓库也不进发布包；只测过 mpv 官方 Windows 构建 |
| 渲染后端只有 D3D11 | 没有 Vulkan / D3D12 / OpenGL 后端；老显卡（如 HD 7480D + 2015 年驱动）需要在 libmpv 侧切 `ZFLY_MPV_RENDERER=gpu` |
| 缩略图按钮要有"预览浮层"才看得见 | 这排按钮长在"悬停任务栏按钮弹出的预览浮层"里。`setThumbButtons` 会回 `hr=0x0`（系统收下了），但若机器/会话不弹这个浮层（某些远程会话、被策略精简过的任务栏都见过），装了也看不见——现象就是悬停任务栏按钮毫无反应 |
| 不定高列表要你自己量 | `offsets` 得由业务侧逐行 `measureText` 累加填进去。首屏是 n 次测量，行多、每行又长时会占掉一帧的一部分；尾追加只加一次，与总行数无关 |

## 用截图判断字形锐度

`PrintWindow`（`PW_RENDERFULLCONTENT`）是单窗口抓取的正确姿势，能守住"不把壁纸、任务栏、别的应用带进仓库"
这条底线，看布局、几何、颜色都可信。但它**不足以判断字形质量**：同一帧、同一份字形缓存，11–15 px 中文走
`PrintWindow` 会呈现断笔和一圈灰边，而真实屏幕没有；窗口静止六秒后再抓，结果一样。

要判断"这个字锐不锐"，就在窗口可见时抓真屏幕（`BitBlt` / `Graphics.FromScreen` → `CopyFromScreen`）再裁剪。
`PrintWindow` 在这件事上没有判定权——这已经害我们白查过一轮光栅，而且它看起来跟真的光栅缺陷一模一样。

## 许可证

zfly 是自由软件，采用 **Mozilla 公共许可证第 2 版（MPL-2.0）**，
全文见 [LICENSE](LICENSE)。

    Copyright (C) 2026 luckyme258

    This Source Code Form is subject to the terms of the Mozilla Public
    License, v. 2.0. If a copy of the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/.




**MPL 是什么档：** 文件级 copyleft。**你拿 zfly 做的软件可以闭源**，想卖就卖；
但**你改了 zfly 自己的文件，那些文件就得开源**。这条约束只落在框架身上，不传染你的应用。
它不像 AGPL / GPL 那样要求整个程序开源，也不像 MIT 那样允许有人把框架本身改成私有产品。
**没有启用 Exhibit B：** 不加「Incompatible With Secondary Licenses」声明，下游保持与 GPL / AGPL 二级许可兼容——要防的是私有化，不是防 GPL。

**v0.1.1 及更早**的版本是 MIT 许可，那些副本仍按 MIT 使用——MIT 的授权不可撤销，
`git show v0.1.1:LICENSE` 还能取到原文。从 v0.1.2 起全部是 MPL-2.0。
