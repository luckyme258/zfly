# zfly — 写给编码 agent 的说明

**中文** | [English](AGENTS.md)

这份文件是给 AI agent 看的（也给人复核用）。刻意写得干：精确的命令、精确的路径、
精确的字符串。为什么这么设计看 [`README.zh-CN.md`](README.zh-CN.md)，这里只讲
"什么是对的"。

两种处境，各看一半：

- **A. 用 zfly 写应用** → 第 2 节。
- **B. 改 zfly 本身** → 第 3 节。

## 1. 动手前必须先知道的事实

| 事实 | 对你的后果 |
| --- | --- |
| 只有 Windows 10/11 x86_64 | 代码里不存在 Linux/macOS 路径；不要为了"可移植"加 `if (builtin.os.tag)` 分支 |
| **Zig 必须 0.17.1** | 先跑 `zig version`；别的版本会报一堆看起来毫不相关的 `std` 错误 |
| 只有 D3D11 后端 | 没有软件渲染；无 GPU 的虚拟机跑不了测试 |
| 公开 API = `src/zfly.zig` 里 re-export 的东西 | 从 `@import("zfly")` 摸不到的符号就是内部实现，应用不许调 |
| AGPL-3.0-or-later，0.x | 小版本可能破坏 API；真项目里锁 tag |

不确定某个 API 存不存在时，**去 `src/` 里搜定义**。不要凭空造函数名，也不要假设
这里有一个你熟悉的 UI 框架的 API（没有 `Widget` 基类、没有异步运行时、没有
"每个节点一个分配器"）。

## 2. 用 zfly 写应用

### 依赖

`build.zig.zon` 里写路径依赖（指向本仓 checkout，这是 CI 实际编译的形态）：

```zig
.dependencies = .{
    .zfly = .{ .path = "../zfly" },
},
```

`build.zig` 里，在为 exe 建的那个 module 上加：

```zig
const zfly = b.dependency("zfly", .{});
exe.root_module.addImport("zfly", zfly.module("zfly-ui"));
```

模块名是 `zfly-ui`。手动 import 系统库是错的：依赖里已经声明了系统库和 C 源。

### 最小的正确程序

`examples/hello/src/main.zig` 是权威版本，每次 push 都由 CI 编译，照它的形状抄——
Zig 0.17 里 `main` 接 `std.process.Init`，帧循环归 app 自己管：

```zig
const app = try zfly.App.create(backing, init.io);
defer app.destroy(backing);
try app.run();
```

产品需要自己的默认值（窗口尺寸、最小尺寸、配色、度量）时用
`App.createWith(backing, init.io, base)`。优先级是 `base` → `zfly.ini`（逐键）→
`[Window]` 位置，所以 `createWith` 是"基准值"，不是"覆盖"。

### 画界面

框架每帧调一次你的 view，参数是 `ViewApi`。注册方式：

```zig
app.setViewHook(.{ .takeover = myView });
```

在里面往 `api.scene` 加节点；布局、裁剪、diff、命中表、标题栏按钮、IME 都是框架的活。
`src/app.zig` 是一份只用公开 API 写出来的完整视图，照它抄。

几条能让应用不出事的规矩：

- 不要自己调 `user32` / `d3d11`。需要某个 Win32 能力时先看 `src/win32/` 有没有现成的。
- 不要自己建消息循环、不要调 `DestroyWindow`；最后一个窗口关掉后 `app.run()` 自己返回。
- 尺寸是**客户区逻辑像素**，永远不要自己乘 DPI。
- 自己替换掉的区域用 `ViewApi.markDirtyRect` 报给框架，别把每帧都变成整屏重绘。

## 3. 改 zfly 本身

### 命令与期望输出

| 命令 | 含义 | 期望 |
| --- | --- | --- |
| `zig build` | debug 构建 | 退出码 0 |
| `zig build run` | 打开示例面板（要有可见桌面） | 出现窗口 |
| `zig build test` | 无窗口渲染测试 | 全部通过 |
| `zig build check` | 测试 + 链接自证 + ReleaseSmall + 打印体积 | `17/17 steps succeeded; 247/247 tests passed` |

`zig build check` 是闸门：如果 step 数或测试数变了，说明你有增删——在改动说明里写清楚，
不要默默接受新数字。

### 不变量

1. **版本号在三处**，必须一致：`build.zig.zon`（`.version`）、`src/zfly.zig`
   （`pub const version`）、git tag。
2. **文档英文优先。** `README.md`、`QUICKSTART.md`、`AGENTS.md` 是英文，`*.zh-CN.md`
   是结构一致的中文版；改一边必须改另一边。
3. **新增和改动的注释写英文**，讲代码是干什么用的。`src/` 里大量旧注释还是中文，按文件
   逐个迁移——你在哪个文件里就跟着那个文件的语言走，但不要再新增中文注释。不写内部条目
   编号、不写内部项目名、不写开发机绝对路径。
4. **不许为了让构建变绿而削弱测试。** 247 条测试就是契约；测试不稳定是测试或代码的 bug。
5. **本仓是发布镜像。** 源码改动落在开发仓，由工具同步过来（四道闸：禁词、CHANGELOG
   版本、对外环境变量、Release 构建）。在这里手改 `src/` 会被下一次同步冲掉，
   所以针对本仓的 patch 不能直接合——请开 issue。

### 文件地图

| 路径 | 职责 |
| --- | --- |
| `src/app.zig` | `App`：窗口、帧循环、view hook、主题、托盘/任务栏接线；同时也是参考视图 |
| `src/zfly.zig` | 公开门面（re-export、`version`、`nowNs`） |
| `src/win32/window.zig` | Win32 窗口、消息泵、DPI、位置记忆、设备丢失、`nowNs` |
| `src/win32/dialog.zig` | 文件对话框（`IFileDialog`，退回 `comdlg32`） |
| `src/win32/{tray,taskbar,hotkey,shell,icon,clipboard,drop,ime,uia,single,fs,proc}.zig` | 一文件一块系统集成 |
| `src/d3d11_backend/backend.zig` | 设备、交换链、管线、顶点池 |
| `src/d3d11_backend/atlas.zig` | 字形图集 |
| `src/dwrite_text/text.zig` | 文字排版、measure/ellipsize、advance 缓存、烘字预算 |
| `src/dwrite_text/raster.zig` | GDI 字形栅格化 |
| `src/layout/{layout,grid}.zig` | flex 与 grid |
| `src/scene/{scene,diff,rich}.zig` | 节点表、跨帧 diff、富文本 run |
| `src/dirty.zig` | 脏区账本、`markDirtyRect`、`ZFLY_DIRTY` |
| `src/widgets/*.zig` | 一个控件一个文件，外加焦点链与空间导航 |
| `src/image/*.zig` | 解码、异步管线、适配、纹理池、二维码 |
| `src/player/mpv.zig` | 外部 mpv 托管（Job 对象） |
| `src/player/libmpv*.zig` | 进程内视频，走 libmpv 的 D3D11 render API |
| `src/theme.zig` | 调色板、度量、`zfly.ini` 读取/叠加、预设 |
| `src/text_edit.zig` | 编辑缓冲、撤销/重做 |
| `src/net.zig`、`src/util/json.zig` | WinHTTP 客户端与 JSON 取值 |
| `src/debug/flight.zig` | `ZFLY_RECORD` 帧录播与离线回放 |
| `examples/hello/` | 最小消费方，由 CI 编译 |

## 4. 环境变量分三类

| 类别 | 例子 | 稳定性 |
| --- | --- | --- |
| **对外** | `ZFLY_BENCH`、`ZFLY_HITDUMP`、`ZFLY_DIRTY`、`ZFLY_TEX_POOL`、`ZFLY_TEX_MIPS`、`ZFLY_RECORD`、`ZFLY_CFG_WATCH`、`ZFLY_MSGDUMP`、`ZFLY_MPV`、`ZFLY_MPV_LOG`、`ZFLY_LIBMPV_DLL`、`ZFLY_MPV_RENDERER`、`ZFLY_MPV_URL` | README 里有表，可以放心写进脚本 |
| **内部** | 框架和示例自己用的行为开关（约 47 个，如 `ZFLY_TEXT_BUDGET`、`ZFLY_DEMO_*`） | 版本之间可能消失 |
| **实验** | `ZFLY_DIRTY_CHECK`、`ZFLY_PAINT_PROBE` | 输出格式会变——自动化里绝对不要解析它 |

新增一个对外变量必须补进 README 的表，否则发布闸口会故意失败。

## 5. 真正浪费时间的那几个坑

- Zig 0.17：`main(init: std.process.Init)`；`std.time.nanoTimestamp` 已经没了（用
  `zfly.nowNs`）；`io` 归 `std.process` 管，别把一个过期的 `Io` 到处传。
- `WM_SETTINGCHANGE` 是同步消息：`PostMessage` 会以 `ERROR_MESSAGE_SYNC_ONLY`（1159）
  失败，要用 `SendMessage` 或 `SendMessageTimeout(HWND_BROADCAST, ...)`。
- 测试走 D3D11 离屏渲染；没有 GPU 驱动的机器上多目标测试失败是设计如此，不是代码坏了。
- `zig build run` 需要可见桌面，无头会话里拿不到窗口。
- 不要提交 `zig-out/`、`.zig-cache/`、`libmpv-2.dll`（约 120 MB），也不要提交运行产生的 `zfly.ini`。

## 6. 回答"怎么做 X"时的查找顺序

先看 README 的章节索引（按意图排的：窗口、系统集成、文本编辑、图片、视频、环境变量、
设计说明），再看 `CHANGELOG.md`——每个不显然的决定和实测数字都记在那里。
"惯用法长什么样"看 `src/app.zig`。
