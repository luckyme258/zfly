# zfly 五分钟上手

**中文** | [English](QUICKSTART.md)

你要一个 Windows 原生窗口，界面由自己的代码画，没有 WebView、没有运行时，
一条 `zig build` 就能出包。这一页的目标是：从什么都没有，到一个你自己改过的窗口。

## 0. 动手之前

| 你需要 | 为什么 |
| --- | --- |
| **Windows 10 / 11，x86_64** | 唯一的平台，没有 Linux / macOS 后端 |
| **Zig 0.17.1，必须精确** | 其他版本构建会直接崩，先跑 `zig version` 确认 |
| **有 D3D11 驱动的显卡** | 核显够用；没有驱动的无头虚拟机不行 |

别的都不要。不用 Visual Studio、不用 Windows SDK、不用 vcpkg、不用包管理器：
系统库和 C 源都挂在依赖上，由构建自己链接。

## 1. 先看它跑起来

```sh
zig version            # 必须输出 0.17.1
git clone https://github.com/luckyme258/zfly.git
cd zfly
zig build run          # 构建并打开组件示例
```

应该弹出一个 1366 宽的 `zfly` 窗口：左边是可滚动的组件清单，右边是内容卡片，
底部一行实时帧耗时。滚一下、点一点控件、在输入框里打字——那一屏全是框架画的，
包括标题栏按钮。

`ZFLY_DEMO_LANG=en` 会用英文文案跑同一个示例，README 里那张英文截图就是这么做出来的。

## 2. 你自己的窗口

`examples/hello` 是"能开一个 zfly 窗口"的最小工程。整个程序就这么点——没有注册、
没有初始化仪式，除了分配器和 `io` 什么都不用传：

```zig
const std = @import("std");
const zfly = @import("zfly");

pub fn main(init: std.process.Init) !void {
    const backing = std.heap.page_allocator;
    const app = try zfly.App.create(backing, init.io);
    defer app.destroy(backing);
    try app.run();
}
```

接进你自己的项目，在 `build.zig.zon` 里加依赖——指向本仓 checkout 的路径依赖是
实测过的形态：

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

然后在 `build.zig` 里加三行：

```zig
const zfly = b.dependency("zfly", .{});
// …放进你为 exe 建的那个 module：
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
```

`examples/hello` 每次 push 都由 CI 编译，所以它不会过期；如果照抄它构建不过，
问题在你这边的边界上。

## 3. 改一件事

**窗口尺寸写在自己源码里**（不要放 exe 旁边的配置文件）：

```zig
const app = try zfly.App.createWith(backing, init.io, .{
    .metrics = .{ .win_w = 1184, .win_h = 661, .min_w = 900, .min_h = 520 },
});
```

这几个数字是**客户区逻辑像素**：DPI 缩放由框架处理，窗框差额也会补上，
所以排版真的拿到 `1184×661`。

**画自己的界面**，不要示例面板——app 每帧给你一个 scene，布局、裁剪、diff、
命中表、标题栏按钮和 IME 都由框架负责：

```zig
app.setViewHook(.{ .takeover = myView });   // myView(api) 往 api.scene 里加节点
```

`src/app.zig` 就是一份只用公开 API 写出来的完整视图，照它抄。

**跟随系统主题**，或者强制一个：

```zig
app.setDarkMode(true);        // 立刻切深色
app.followSystemTheme();      // 读一次注册表，之后跟着系统变
```

## 4. 接下来看哪

| 你想干什么 | 看哪里 |
| --- | --- |
| 全部功能清单 | [`README.zh-CN.md`](README.zh-CN.md) |
| 托盘、任务栏进度、热键、缩略图按钮 | README.md 的 *System integration* 一节 |
| 多显示器夹取、设备丢失恢复 | README 的 *Multiple monitors* / *Recovering from a lost graphics device* |
| 图片、视频、libmpv | README 的 *Images* / *Video playback* |
| 这一版改了什么 | [`CHANGELOG.md`](CHANGELOG.md) |
| 让 AI agent 帮你写 | [`AGENTS.zh-CN.md`](AGENTS.zh-CN.md) |

示例页（`zig build run`）就是活教程：每个验收页只针对一块 API，而且只用公开接口写。

## 5. 跑不起来的时候

| 现象 | 原因 | 怎么办 |
| --- | --- | --- |
| 构建报 `std` 成员不存在、`src/` 里的 comptime 错误 | Zig 版本不是 0.17.1 | 装 0.17.1，其他版本不支持 |
| `zig build run` 没窗口，或进程直接退出 | 拿不到 D3D11 设备（无 GPU 的虚拟机、只有 D3D9 的驱动） | 换真机，或换有 GPU 的虚拟机 |
| 文字比系统其他界面发虚 | 字形走 GDI 灰度，不是 ClearType | 设计如此，见 *Known limitations* |
| `error: unable to open libmpv-2.dll` | libmpv 扩展要你自己给 DLL | 把 [`libmpv-2.dll`](https://sourceforge.net/projects/mpv-player-windows/files/libmpv/) 放 exe 旁边，或者不用这个功能 |
| 视频区一片黑 | 老显卡驱动 | 试 `ZFLY_MPV_RENDERER=gpu` |

## 6. 版本约定

0.x 阶段：小版本可能不给废弃期就改 API，要上线就锁 tag。AGPL-3.0-or-later 许可。
