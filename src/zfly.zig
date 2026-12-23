//! zfly 的唯一公共门面。
//!
//! 这里**只做 re-export，不写任何逻辑**。消费方 `@import("zfly")` 拿到的是
//! 框架的全部公共类型；门面里不放初始化副作用，免得绑定模块的时候顺带跑起来什么。
//!
//! 为什么要门面：`scene` / `layout` / `theme` / `text_edit` 原本都是 `app.zig` 内部的
//! 私有 `const`（早先的私有 const），消费方只能 `cwd_relative` 硬指 `src/app.zig`，而且拿不到
//! `Scene` / `Style` 这些要出现在接口签名里的类型 —— 拿不到就只能自己复制一份声明，
//! 两份声明在 Zig 里是不同类型，编译期直接不匹配。

const app_mod = @import("app.zig");
const scene_mod = @import("scene/scene.zig");
const layout_mod = @import("layout/layout.zig");
const theme_mod = @import("theme.zig");
const text_edit_mod = @import("text_edit.zig");
const backend_mod = @import("d3d11_backend/backend.zig");

/// 窗口 + 事件循环 + 后端 + 脏矩形账本。对外是 `create / destroy / run / createTexture /
/// releaseTexture / setViewHook / requestFrame`。
pub const App = app_mod.App;

/// 显示列表：`Scene` 是每帧构建的节点树，`Node` 是它的节点，`Kind` 是节点类型枚举。
pub const Scene = scene_mod.Scene;
pub const Node = scene_mod.Node;
pub const Kind = scene_mod.Kind;

/// flex 布局的样式表（尺寸 / padding / gap / 对齐 / 圆角 / 描边都在这里）。
pub const Style = layout_mod.Style;

/// 主题外观（配色、字号、行高、内边距）。
pub const Theme = theme_mod.Theme;

/// 单行文本编辑内核（会扩成多行）。
pub const Editor = text_edit_mod.Editor;

/// 图片解码：PNG / JPEG 内存字节 → RGBA8，只在这一层，不碰 D3D11。
/// 解出来的像素交给 `App.createTexture` 上传，上传完 `Decoded.deinit()`。
pub const decode = @import("image/decode.zig");
/// 解码结果（宽 / 高 / RGBA8 像素，`deinit` 归还给 stb 的分配器）。
pub const Decoded = decode.Decoded;
/// 解码失败的错误集：空输入 / 过大 / stb 拒绝 / 尺寸超限。
pub const DecodeError = decode.DecodeError;
/// `decodeRGBA8(bytes)` 的快捷入口（与 `decode.decodeRGBA8` 同一个函数）。
pub const decodeRGBA8 = decode.decodeRGBA8;
/// 解成 RGBA8 并等比缩到不超过 max_w × max_h（只缩不放，alpha 加权 box）。
/// 卡片墙/缩略图的正解：先缩再上传，`createTexture` 的 mip 开销按面积塌下来。
pub const decodeScaledRGBA8 = decode.decodeScaledRGBA8;
/// 已有 RGBA8 缓冲的等比缩放内核（纯 CPU，可在工作线程用）。
pub const scaleRGBA8 = decode.scaleRGBA8;
/// 只读图片头拿尺寸，不解码像素。
pub const peekImageSize = decode.peekSize;

/// 后台解码：工作线程解像素 → 主线程 `poll()` 取回再上传（D3D11 device 非线程安全）。
pub const decodeAsync = @import("image/async.zig");
/// 图片管线：key → 字节 →（可选）解码+缩放 → 主线程每帧限量取走。
/// 管去重、优先级、失败退避、release 丢弃在途；**不做网络策略、不做磁盘缓存**。
pub const imagePipe = @import("image/pipe.zig");
/// 管线的句柄与结果类型（`Pipe.request` → `Handle`，`Pipe.poll` → `Done`）。
pub const Pipe = imagePipe.Pipe;
/// 视图注入点：`ViewHook` 装两个每帧回调（布局前 / 浮层前），
/// `ViewApi` 是回调拿到的这一帧句柄（含 `*Scene`、DPI 缩放、`requestFrame`）。
pub const ViewHook = app_mod.App.ViewHook;
pub const ViewApi = app_mod.App.ViewApi;
/// 事件回流：`ViewHook.on_event` 收到的就是它（含 click/key/timer/wheel/drag/move/wake）。
/// 三种变体 → 命中 sid / 虚拟键码 / 定时器句柄。
pub const Event = app_mod.App.Event;
/// 外部全彩纹理的槽位号（1..image_limit，0 表示"没有外部纹理"），由 `App.createTexture` 返回。
/// 池默认 128 槽（物理上限 256），用 `App.setImageLimit` 调、`App.texturePool` 看余量。
pub const TexId = backend_mod.TexId;

/// 控件集：Button 等复用件。只依赖 Scene，颜色尺寸由调用方传。
pub const widgets = @import("widgets/root.zig");
/// 框架能力：HTTP 客户端（WinHTTP 封装）。建连、取字节、错误码转人话都在里面。
/// 同步语义 —— 调用线程会阻塞，后台化请照 `image/async.zig` 的模式自己开线程。
pub const net = @import("net.zig");

/// DPAPI：token 加密落盘（绑当前用户，后台线程可安全调用）
pub const dpapi = @import("dpapi.zig");

/// 后台 HTTP 工作线程：UI 线程投递任务、每帧取结果，不在主线程等网络
pub const netWorker = @import("net_worker.zig");
/// 框架能力：JSON 取值工具（点路径取值、数组下标、数字/字符串兼容）。
pub const json = @import("util/json.zig");
/// 框架能力：图片填充计算（cover / contain 的 UV 与裁切尺寸）。
pub const imageFit = @import("image/fit.zig");
/// 框架能力：文字测量与字形图集（GDI GGO_GRAY8 灰度 + 分相位缓存）。
/// 视图层自己摆文本时用它量宽（按字节截断中文会切出半个字，必须走它）。
pub const Text = @import("dwrite_text/text.zig").Text;
/// 框架能力：外置播放器托管（独立进程 + Job 兜底，父进程死则播放器跟着死）。
/// 不含任何站点逻辑：给两条直链和一个标题就能播，选流规则归产品层。
pub const player = @import("player/mpv.zig");
/// 框架能力：libmpv **扩展形态**的加载层。libmpv-2.dll 是可选外挂，
/// 不随框架分发；dll 不在时 `libmpv.open()` 返回 null，退回上面的 `player`。
pub const libmpv = @import("player/libmpv.zig");
/// 框架能力：把 libmpv 的视频渲染成框架里的一张纹理（可圆角、可叠控件、可暂停/拖进度）。
/// 需要 `libmpv.open()` 成功；用法见 `src/mpv_demo.zig`。
pub const libmpvPlayer = @import("player/libmpv_player.zig");
/// 给外挂渲染源用的后端句柄（建纹理 / 拿 D3D11 设备）。一般不用直接碰。
pub const backend = @import("d3d11_backend/backend.zig");
/// 框架能力：二维码编码（byte 模式，L/M/Q/H 纠错档位）。只出模块位图，
/// 上色/静区/上传纹理都是调用方的事——扫的是「码」还是「链接」它不关心。
pub const qr = @import("image/qr.zig");

/// 窗口三按钮的**保留号段**（全局约定，不是 demo 私有）：
/// `btn_base + 0/1/2` 依次是最小化 / 最大化 / 关闭。
/// 框架的点击分派对这三个 id 走 `windowCmd`，跟视图是谁建的无关；
/// 所以 `takeover` 模式自己画标题栏时，给按钮节点打这三个 `hit_id` 就能用。
pub const chrome = struct {
    pub const btn_base: u32 = @import("ids.zig").tb_btn_base;
};

// ---- 原生系统能力（Win32 直通）----
// 这些是「框架自绘 UI 之外，必须交给系统去干」的那部分：文件对话框、剪贴板、
// 拖放收文件、默认程序打开、窗口图标、单实例。
// 之前它们都在 `src/win32/` 里，但因为没出门面，消费方等于拿不到。

/// 原生文件对话框（`comdlg32` 的 `GetOpenFileNameW` / `GetSaveFileNameW`）。
/// 同步模态但不停帧：调用线程会阻塞到用户选完，但 `App.askFile` 会在对话框开着时
/// 开 16ms 节拍器借模态循环里的 `WM_TIMER` 继续出帧，动画/视频/异步回调都不停。
pub const dialog = @import("win32/dialog.zig");
/// 剪贴板文本读写（`CF_UNICODETEXT`）。
pub const clipboard = @import("win32/clipboard.zig");
/// 拖放收文件：`accept(hwnd)` 登记，`WM_DROPFILES` 到了用 `count` / `path` / `finish`。
pub const drop = @import("win32/drop.zig");
/// 交给系统打开：URL、文件、目录、资源管理器定位。
pub const shell = @import("win32/shell.zig");
/// 窗口图标：`.ico` 文件加载 / 系统默认图标 / 挂到窗口上。
pub const icon = @import("win32/icon.zig");
/// 单实例：同名互斥体 + 把已有窗口提到前台。
pub const single = @import("win32/single.zig");
/// 通知区图标（托盘）：`Shell_NotifyIconW` + 系统右键菜单 + `TaskbarCreated` 重挂。
pub const tray = @import("win32/tray.zig");
/// 任务栏进度条 / 角标：`ITaskbarList3`。
pub const taskbar = @import("win32/taskbar.zig");
/// 全局热键：`RegisterHotKey` / `UnregisterHotKey` + `MOD_*`。
pub const hotkey = @import("win32/hotkey.zig");
/// 文件小工具（UTF-8 路径进出）：读整个文件、写、存在性、目录枚举。
pub const fs = @import("win32/fs.zig");
/// 子进程：起一个并挂到 Job 上（父进程死，子进程跟着死，不留孤儿）。
pub const proc = @import("win32/proc.zig");
/// 无障碍：`WM_GETOBJECT` + MSAA 桥，焦点/值变更通知。`ZFLY_A11Y_OFF=1` 可关。
pub const uia = @import("win32/uia.zig");
/// 输入法：IME 上下文、组字串与候选窗位置。
pub const ime = @import("win32/ime.zig");
/// 窗口底层：`Window`、DPI、主屏工作区、UTF-8↔UTF-16、`nowNs`。
pub const window = @import("win32/window.zig");

// ---- 模块级导出（搬出去的产品代码用 `scene.Node` / `theme.Config` 这种原写法）----
// 用模块而不是逐个类型：视图代码里 `scene.Node` 出现几十次，逐个导出让每个消费方
// 再写一遍别名表，等于把重构成本转嫁给下游。
pub const scene = scene_mod;
pub const layout = layout_mod;
pub const theme = theme_mod;
pub const text = @import("dwrite_text/text.zig");
pub const text_edit = text_edit_mod;

/// 版本号。与 `build.zig.zon` 的 `.version` 和 git tag 三处必须一致（起由测试守）。
pub const version = "0.1.2";

/// 单调时钟（纳秒）。给消费方自己量耗时用：框架内部打 `[prof]` 也是这个源，
/// 消费方的数字和框架的数字才可比。别用 `std.time`（0.17 已经没 nanoTimestamp 了）。
pub const nowNs = @import("win32/window.zig").nowNs;

comptime {
    // 门面的存在意义就是这些类型**都能从同一个模块拿到**。谁要是被改成私有的，
    // 这里立刻编译失败，而不是等消费方复制完声明才发现类型不匹配。
    _ = App;
    _ = Scene;
    _ = Node;
    _ = Kind;
    _ = Style;
    _ = Theme;
    _ = Editor;
    _ = text_edit;
    _ = TexId;
    _ = decode;
    _ = Decoded;
    _ = decodeRGBA8;
    _ = decodeScaledRGBA8;
    _ = scaleRGBA8;
    _ = imagePipe;
    _ = Pipe;
    _ = ViewHook;
    _ = ViewApi;
    _ = Event;
    _ = player;
    _ = qr;
    // 原生系统能力：门面里必须有，否则消费方只能深层 import，等于绕过公共 API
    _ = dialog;
    _ = clipboard;
    _ = drop;
    _ = shell;
    _ = icon;
    _ = single;
    _ = tray;
    _ = taskbar;
    _ = hotkey;
    _ = fs;
    _ = proc;
    _ = uia;
    _ = ime;
    _ = window;
}

test "门面：类型可见性" {
    // 只看编译期能不能引用，不构造实例（构造要窗口 / 分配器）
    try @import("std").testing.expect(@sizeOf(App) > 0);
    try @import("std").testing.expect(@sizeOf(Scene) > 0);
    try @import("std").testing.expect(@sizeOf(Node) > 0);
    try @import("std").testing.expect(@sizeOf(Style) > 0);
    try @import("std").testing.expect(@sizeOf(Theme) > 0);
    try @import("std").testing.expect(@sizeOf(Editor) > 0);
    try @import("std").testing.expect(@sizeOf(text_edit.Editor) == @sizeOf(Editor));
    try @import("std").testing.expect(@sizeOf(ViewHook) > 0);
    try @import("std").testing.expect(@sizeOf(ViewApi) > 0);
}

test "build.zig.zon 与门面版本号逐字一致" {
    const std = @import("std");
    // `build.zig` 用 `addAnonymousImport("build_zon", 指向 build.zig.zon)` 把它引进来。
    // zon 本身就是一个 `.{}` 表达式，所以这里拿到的是结构体，字段能在 comptime 直接取。
    //
    // 为什么不用 `@embedFile("../build.zig.zon")`：那会越出模块的包目录，Zig 报
    // `embed of file outside package path`（已撞）。匿名 import 走构建图，不越界。
    const zon = @import("build_zon");

    try std.testing.expectEqualStrings(version, zon.version);
    // 包名也得对。0.17 的 `.name` 是枚举字面量，同时决定包模块表里的自动注册名；
    // 改了它，build.zig 里 "zfly" 的命名策略与消费方写法都要复核一遍。
    try std.testing.expectEqualStrings("zfly", @tagName(zon.name));
}

test {
    // 控件集的测试要随门面一起跑（pub decl 不被引用时 Zig 不会分析它）
    _ = widgets;
}
